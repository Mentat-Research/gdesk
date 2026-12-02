import Foundation

public struct MarkdownListItem: Equatable, Sendable {
    /// "•" for a bullet, or the literal number ("3.") for an ordered item.
    public var marker: String
    public var depth: Int
    public var text: String
    /// Set for task-list items (`- [ ]` / `- [x]`).
    public var checked: Bool?

    public init(marker: String, depth: Int, text: String, checked: Bool? = nil) {
        self.marker = marker
        self.depth = depth
        self.text = text
        self.checked = checked
    }
}

public enum MarkdownBlock: Equatable, Sendable {
    case paragraph(String)
    case heading(level: Int, text: String)
    case code(language: String, text: String)
    case list([MarkdownListItem])
    case quote(String)
    case table(header: [String], rows: [[String]])
    case rule
}

/// Splits assistant text into blocks. Inline syntax (bold, code spans, links)
/// stays in the block text and is rendered by the view.
///
/// The parser is line-based so a half-streamed message still renders: an open
/// code fence runs to the end of the text instead of failing.
public enum Markdown {
    public static func blocks(_ source: String) -> [MarkdownBlock] {
        let lines = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var index = 0

        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph = []
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let fence = fence(trimmed) {
                flush()
                let indent = indentWidth(line)
                let info = trimmed.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                let language = info.split(separator: " ").first.map(String.init) ?? ""
                var body: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.count >= fence.count, candidate.allSatisfy({ $0 == fence.first }) { break }
                    body.append(dropIndent(lines[index], upTo: indent))
                    index += 1
                }
                index += 1
                blocks.append(.code(language: language, text: body.joined(separator: "\n")))
                continue
            }
            if trimmed.isEmpty {
                flush()
                index += 1
                continue
            }
            if let heading = heading(trimmed) {
                flush()
                blocks.append(heading)
                index += 1
                continue
            }
            if isRule(trimmed) {
                flush()
                blocks.append(.rule)
                index += 1
                continue
            }
            if trimmed.hasPrefix(">") {
                flush()
                var quoted: [String] = []
                while index < lines.count {
                    let current = lines[index].trimmingCharacters(in: .whitespaces)
                    guard current.hasPrefix(">") else { break }
                    var rest = current.dropFirst()
                    if rest.first == " " { rest = rest.dropFirst() }
                    quoted.append(String(rest))
                    index += 1
                }
                blocks.append(.quote(quoted.joined(separator: "\n")))
                continue
            }
            if trimmed.contains("|"), index + 1 < lines.count, isTableSeparator(lines[index + 1]) {
                flush()
                let header = cells(trimmed)
                index += 2
                var rows: [[String]] = []
                while index < lines.count {
                    let current = lines[index].trimmingCharacters(in: .whitespaces)
                    guard !current.isEmpty, current.contains("|") else { break }
                    var row = cells(current)
                    if row.count < header.count {
                        row += Array(repeating: "", count: header.count - row.count)
                    }
                    rows.append(Array(row.prefix(max(header.count, 1))))
                    index += 1
                }
                blocks.append(.table(header: header, rows: rows))
                continue
            }
            if listItem(line) != nil {
                flush()
                blocks.append(.list(list(lines, &index)))
                continue
            }
            paragraph.append(trimmed)
            index += 1
        }
        flush()
        return blocks
    }

    // MARK: Lists

    private struct RawItem {
        var indent: Int
        var marker: String
        var text: String
    }

    private static func list(_ lines: [String], _ index: inout Int) -> [MarkdownListItem] {
        var items: [MarkdownListItem] = []
        var indents: [Int] = []
        var afterBlank = false

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let raw = listItem(line) {
                while let last = indents.last, last > raw.indent { indents.removeLast() }
                if indents.last != raw.indent { indents.append(raw.indent) }
                var text = raw.text
                var checked: Bool?
                if text.hasPrefix("[ ] ") {
                    checked = false
                    text = String(text.dropFirst(4))
                } else if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") {
                    checked = true
                    text = String(text.dropFirst(4))
                }
                items.append(MarkdownListItem(
                    marker: raw.marker,
                    depth: min(indents.count - 1, 4),
                    text: text,
                    checked: checked
                ))
                afterBlank = false
                index += 1
                continue
            }
            if trimmed.isEmpty {
                // A blank line only continues the list when more of it follows.
                var look = index + 1
                while look < lines.count, lines[look].trimmingCharacters(in: .whitespaces).isEmpty { look += 1 }
                guard look < lines.count else { break }
                let next = lines[look]
                let continues = listItem(next) != nil
                    || (indentWidth(next) >= 2 && fence(next.trimmingCharacters(in: .whitespaces)) == nil)
                guard continues else { break }
                afterBlank = true
                index = look
                continue
            }
            if fence(trimmed) != nil || heading(trimmed) != nil || isRule(trimmed) || trimmed.hasPrefix(">") {
                break
            }
            // Wrapped text belongs to the item above it.
            guard !items.isEmpty, indentWidth(line) >= 2 || !afterBlank else { break }
            items[items.count - 1].text += (afterBlank ? "\n\n" : "\n") + trimmed
            afterBlank = false
            index += 1
        }
        return items
    }

    private static func listItem(_ line: String) -> RawItem? {
        let indent = indentWidth(line)
        let rest = line.drop { $0 == " " || $0 == "\t" }
        guard let first = rest.first else { return nil }

        if "-*+•".contains(first) {
            let after = rest.dropFirst()
            guard let gap = after.first, gap == " " || gap == "\t" else { return nil }
            let text = after.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            return RawItem(indent: indent, marker: "•", text: text)
        }

        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 9 else { return nil }
        let after = rest.dropFirst(digits.count)
        guard let delimiter = after.first, delimiter == "." || delimiter == ")" else { return nil }
        let body = after.dropFirst()
        guard body.first == " " else { return nil }
        let text = body.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return RawItem(indent: indent, marker: "\(digits).", text: text)
    }

    // MARK: Line classifiers

    private static func fence(_ trimmed: String) -> String? {
        for marker in ["`", "~"] {
            let run = trimmed.prefix { String($0) == marker }
            if run.count >= 3 { return String(run) }
        }
        return nil
    }

    private static func heading(_ trimmed: String) -> MarkdownBlock? {
        let hashes = trimmed.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return .heading(level: hashes.count, text: text)
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let marks = trimmed.filter { $0 != " " }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return false }
        let parts = cells(trimmed)
        guard !parts.isEmpty else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.contains("-") && part.allSatisfy { $0 == "-" || $0 == ":" }
        }
    }

    /// Splits a table row. Pipes inside code spans and escaped pipes stay in the cell.
    private static func cells(_ line: String) -> [String] {
        var body = Substring(line.trimmingCharacters(in: .whitespaces))
        if body.hasPrefix("|") { body = body.dropFirst() }
        if body.hasSuffix("|"), !body.hasSuffix("\\|") { body = body.dropLast() }

        var result: [String] = []
        var current = ""
        var inCode = false
        var escaped = false
        for character in body {
            if escaped {
                if character != "|" { current.append("\\") }
                current.append(character)
                escaped = false
                continue
            }
            switch character {
            case "\\":
                escaped = true
            case "`":
                inCode.toggle()
                current.append(character)
            case "|" where !inCode:
                result.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            default:
                current.append(character)
            }
        }
        if escaped { current.append("\\") }
        result.append(current.trimmingCharacters(in: .whitespaces))
        return result
    }

    private static func indentWidth(_ line: String) -> Int {
        var width = 0
        for character in line {
            if character == " " {
                width += 1
            } else if character == "\t" {
                width += 4
            } else {
                break
            }
        }
        return width
    }

    private static func dropIndent(_ line: String, upTo indent: Int) -> String {
        var remaining = indent
        var rest = Substring(line)
        while remaining > 0, rest.first == " " {
            rest = rest.dropFirst()
            remaining -= 1
        }
        return String(rest)
    }
}
