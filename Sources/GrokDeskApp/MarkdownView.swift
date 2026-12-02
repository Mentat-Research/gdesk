import AppKit
import GrokDeskCore
import SwiftUI

/// Parsed markdown and tool labels, kept so scrolling does not re-parse.
final class RenderCache: @unchecked Sendable {
    static let shared = RenderCache()

    private final class Box<Value>: NSObject {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private let markdown = NSCache<NSString, Box<[MarkdownBlock]>>()
    private let tools = NSCache<NSString, Box<ToolPresentation>>()

    private init() {
        markdown.countLimit = 600
        // By size as well as by count. An answer that is still being written
        // is parsed again at every length it passes through, and each of those
        // is kept under its own text: a long answer would otherwise leave
        // hundreds of nearly whole copies of itself behind.
        markdown.totalCostLimit = 24 * 1_048_576
        tools.countLimit = 4000
    }

    func blocks(_ text: String) -> [MarkdownBlock] {
        let key = text as NSString
        if let hit = markdown.object(forKey: key) { return hit.value }
        let parsed = Markdown.blocks(text)
        // The text is held twice, as the key and inside what was parsed.
        markdown.setObject(Box(parsed), forKey: key, cost: text.utf8.count * 2)
        return parsed
    }

    func presentation(_ tool: ToolCard) -> ToolPresentation {
        // By what the input says, not how long it is: two edits of equal length differ.
        let key = "\(tool.id)|\(tool.title)|\(tool.kind)|\(tool.input.hashValue)" as NSString
        if let hit = tools.object(forKey: key) { return hit.value }
        let made = tool.presentation
        tools.setObject(Box(made), forKey: key)
        return made
    }
}

/// Bold, italics, code spans and links inside one block of text.
enum Inline {
    /// `size` is the point size of the surrounding text when it is not the reading size.
    static func render(_ text: String, style: DeskStyle, size: CGFloat? = nil) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard var output = try? AttributedString(markdown: text, options: options) else {
            return AttributedString(text)
        }
        var codeRanges: [Range<AttributedString.Index>] = []
        var linkRanges: [Range<AttributedString.Index>] = []
        for run in output.runs {
            if run.inlinePresentationIntent?.contains(.code) == true { codeRanges.append(run.range) }
            if run.link != nil { linkRanges.append(run.range) }
        }
        for range in codeRanges {
            output[range].font = .system(size: ((size ?? style.fontSize) * 0.88).rounded(), design: .monospaced)
            output[range].backgroundColor = style.palette.codeInline
        }
        for range in linkRanges {
            output[range].foregroundColor = style.palette.accentText
            output[range].underlineStyle = .single
        }
        return output
    }
}

/// One of Grok's replies, laid out as paragraphs, headings, lists, code and tables.
struct MarkdownView: View, Equatable {
    let text: String
    let style: DeskStyle

    /// A message with more blocks than this is laid out a screenful at a
    /// time. Every paragraph on screen keeps its drawn pixels, and a message
    /// laid out whole keeps them for all of it: a reply of half a million
    /// characters held over a gigabyte that way. Ordinary messages are laid
    /// out whole, which keeps their height exact for scrolling.
    static let lazyAbove = 40

    var body: some View {
        let blocks = RenderCache.shared.blocks(text)
        let spacing = (style.fontSize * 0.85).rounded()
        Group {
            if blocks.count > Self.lazyAbove {
                LazyVStack(alignment: .leading, spacing: spacing) { rows(blocks) }
            } else {
                VStack(alignment: .leading, spacing: spacing) { rows(blocks) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rows(_ blocks: [MarkdownBlock]) -> some View {
        ForEach(blocks.indices, id: \.self) { index in
            block(blocks[index], first: index == 0)
        }
    }

    @ViewBuilder
    private func block(_ block: MarkdownBlock, first: Bool) -> some View {
        switch block {
        case .paragraph(let text):
            prose(text)
        case .heading(let level, let text):
            Text(Inline.render(text, style: style))
                .font(style.prose(headingScale(level), weight: .semibold))
                .foregroundStyle(style.palette.primary)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, first ? 0 : (level <= 2 ? 8 : 4))
        case .code(let language, let code):
            CodeBlockView(language: language, code: code, style: style)
        case .list(let items):
            list(items)
        case .quote(let text):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(style.palette.border)
                    .frame(width: 3)
                Text(Inline.render(text, style: style))
                    .font(style.prose())
                    .foregroundStyle(style.palette.secondary)
                    .lineSpacing(style.proseLineSpacing)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .table(let header, let rows):
            table(header: header, rows: rows)
        case .rule:
            Rectangle()
                .fill(style.palette.hairline)
                .frame(height: 1)
                .padding(.vertical, 4)
        }
    }

    private func prose(_ text: String) -> some View {
        Text(Inline.render(text, style: style))
            .font(style.prose())
            .foregroundStyle(style.palette.primary)
            .lineSpacing(style.proseLineSpacing)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingScale(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 1.5
        case 2: return 1.28
        case 3: return 1.12
        default: return 1
        }
    }

    private func list(_ items: [MarkdownListItem]) -> some View {
        VStack(alignment: .leading, spacing: (style.fontSize * 0.45).rounded()) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    marker(item)
                        .frame(minWidth: (style.fontSize * 1.05).rounded(), alignment: .trailing)
                    Text(Inline.render(item.text, style: style))
                        .font(style.prose())
                        .foregroundStyle(style.palette.primary)
                        .lineSpacing(style.proseLineSpacing)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, CGFloat(item.depth) * (style.fontSize * 1.5))
            }
        }
    }

    @ViewBuilder
    private func marker(_ item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: style.fontSize * 0.9))
                .foregroundStyle(checked ? style.palette.accent : style.palette.tertiary)
        } else if item.marker == "•" {
            Text(verbatim: item.depth == 0 ? "•" : "◦")
                .font(style.prose())
                .foregroundStyle(style.palette.tertiary)
                .accessibilityHidden(true)
        } else {
            Text(verbatim: item.marker)
                .font(style.prose().monospacedDigit())
                .foregroundStyle(style.palette.secondary)
        }
    }

    private func table(header: [String], rows: [[String]]) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 0) {
            GridRow {
                ForEach(header.indices, id: \.self) { column in
                    Text(Inline.render(header[column], style: style))
                        .font(style.prose(0.93, weight: .semibold))
                        .foregroundStyle(style.palette.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 8)
                }
            }
            ForEach(rows.indices, id: \.self) { row in
                Rectangle()
                    .fill(style.palette.hairline)
                    .frame(height: 1)
                    .gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(header.indices, id: \.self) { column in
                        Text(Inline.render(column < rows[row].count ? rows[row][column] : "", style: style))
                            .font(style.prose(0.93))
                            .foregroundStyle(style.palette.primary)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 8)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 2)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(style.palette.hairline, lineWidth: 1)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CodeBlockView: View {
    let language: String
    let code: String
    let style: DeskStyle

    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: language.isEmpty ? "text" : language.lowercased())
                    .font(.code(11))
                    .foregroundStyle(style.palette.tertiary)
                Spacer(minLength: 0)
                Button(action: copy) {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                        Text(copied ? "Copied" : "Copy")
                            .font(.ui(11, .medium))
                    }
                    .foregroundStyle(style.palette.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hovering || copied ? 1 : 0)
            }
            .padding(.horizontal, 14)
            .padding(.top, 9)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: code)
                    .font(style.mono(-1.5))
                    .foregroundStyle(style.palette.primary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 13)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(style.palette.code)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(style.palette.hairline, lineWidth: 1)
        )
        .onHover { hovering = $0 }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
    }
}
