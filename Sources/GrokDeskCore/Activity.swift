import Foundation

/// What a tool call did, in terms the transcript can group and count.
public enum ToolCategory: String, Equatable, Sendable {
    case execute
    case read
    case edit
    case search
    case fetch
    case plan
    case agent
    case other
}

/// The one-line reading of a tool call: "Ran  git status", "Read  README.md".
public struct ToolPresentation: Equatable, Sendable {
    public var category: ToolCategory
    /// Past tense, for a finished call.
    public var verb: String
    /// Present tense, for a call still running.
    public var activeVerb: String
    public var detail: String
    public var monospaced: Bool

    public init(
        category: ToolCategory,
        verb: String,
        activeVerb: String,
        detail: String = "",
        monospaced: Bool = false
    ) {
        self.category = category
        self.verb = verb
        self.activeVerb = activeVerb
        self.detail = detail
        self.monospaced = monospaced
    }

    public static func make(title: String, kind: String, input: String) -> ToolPresentation {
        let object = input.data(using: .utf8).flatMap { JSON.object(data: $0) } ?? [:]
        func value(_ key: String) -> String? {
            (object[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        let lowered = title.lowercased()

        if let command = value("command") {
            if let description = value("description") {
                return ToolPresentation(category: .execute, verb: "Ran", activeVerb: "Running", detail: description)
            }
            return ToolPresentation(
                category: .execute, verb: "Ran", activeVerb: "Running",
                detail: oneLine(command), monospaced: true
            )
        }
        if let file = value("target_file") {
            return ToolPresentation(category: .read, verb: "Read", activeVerb: "Reading", detail: lastComponent(file))
        }
        if let directory = value("target_directory") {
            return ToolPresentation(
                category: .search, verb: "Listed", activeVerb: "Listing", detail: lastComponent(directory)
            )
        }
        if let pattern = value("pattern") {
            return ToolPresentation(
                category: .search, verb: "Searched for", activeVerb: "Searching for",
                detail: oneLine(pattern), monospaced: true
            )
        }
        if let file = value("file_path") ?? value("path") {
            if object["old_string"] != nil || object["new_string"] != nil {
                return ToolPresentation(
                    category: .edit, verb: "Edited", activeVerb: "Editing", detail: lastComponent(file)
                )
            }
            if object["content"] != nil {
                return ToolPresentation(
                    category: .edit, verb: "Wrote", activeVerb: "Writing", detail: lastComponent(file)
                )
            }
            if lowered.hasPrefix("read") || kind == "read" {
                return ToolPresentation(
                    category: .read, verb: "Read", activeVerb: "Reading", detail: lastComponent(file)
                )
            }
        }
        if let url = value("url") {
            return ToolPresentation(category: .fetch, verb: "Fetched", activeVerb: "Fetching", detail: shortURL(url))
        }
        if object["todos"] != nil {
            return ToolPresentation(category: .plan, verb: "Updated the plan", activeVerb: "Updating the plan")
        }
        if (object["variant"] as? String) == "WebSearch" || lowered.hasPrefix("web search") {
            let query = title.split(separator: ":", maxSplits: 1).dropFirst().first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return ToolPresentation(
                category: .search, verb: "Searched the web", activeVerb: "Searching the web", detail: query
            )
        }
        if object["subagent_type"] != nil {
            return ToolPresentation(
                category: .agent, verb: "Started a subagent", activeVerb: "Starting a subagent",
                detail: value("description") ?? ""
            )
        }
        if object["task_ids"] != nil {
            return ToolPresentation(category: .other, verb: "Checked a background task", activeVerb: "Checking a background task")
        }
        if object["task_id"] != nil {
            return ToolPresentation(category: .other, verb: "Stopped a background task", activeVerb: "Stopping a background task")
        }
        if let query = value("query") {
            return ToolPresentation(category: .search, verb: "Searched", activeVerb: "Searching", detail: oneLine(query))
        }

        // No input to read. Later titles look like "Read `/path`" or "Fetch: https://…".
        let quoted = backticked(title)
        if kind == "execute" || lowered.hasPrefix("execute") {
            return ToolPresentation(
                category: .execute, verb: "Ran", activeVerb: "Running",
                detail: oneLine(quoted ?? title), monospaced: true
            )
        }
        if kind == "read" || lowered.hasPrefix("read") {
            return ToolPresentation(
                category: .read, verb: "Read", activeVerb: "Reading", detail: quoted.map(lastComponent) ?? ""
            )
        }
        if kind == "edit" || lowered.hasPrefix("edit") || lowered.hasPrefix("write") {
            return ToolPresentation(
                category: .edit, verb: "Edited", activeVerb: "Editing", detail: quoted.map(lastComponent) ?? ""
            )
        }
        if kind == "fetch" || lowered.hasPrefix("fetch") {
            let target = title.split(separator: ":", maxSplits: 1).dropFirst().first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return ToolPresentation(category: .fetch, verb: "Fetched", activeVerb: "Fetching", detail: shortURL(target))
        }
        if kind == "search" {
            return ToolPresentation(
                category: .search, verb: "Searched for", activeVerb: "Searching for",
                detail: oneLine(title), monospaced: true
            )
        }
        let name = readable(title)
        return ToolPresentation(category: .other, verb: name, activeVerb: name)
    }

    private static func oneLine(_ text: String) -> String {
        let flat = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return flat.count > 96 ? String(flat.prefix(96)) + "…" : flat
    }

    private static func lastComponent(_ path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? path : name
    }

    private static func shortURL(_ text: String) -> String {
        guard let url = URL(string: text), let host = url.host else { return oneLine(text) }
        let trimmedHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let path = url.path == "/" ? "" : url.path
        return oneLine(trimmedHost + path)
    }

    private static func backticked(_ title: String) -> String? {
        guard let open = title.firstIndex(of: "`") else { return nil }
        let rest = title[title.index(after: open)...]
        guard let close = rest.lastIndex(of: "`") else { return String(rest) }
        return String(rest[..<close])
    }

    private static func readable(_ title: String) -> String {
        let spaced = title.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        guard let first = spaced.first else { return "Tool" }
        return first.uppercased() + spaced.dropFirst()
    }
}

/// How a tool call ended.
public enum ToolOutcome: Equatable, Sendable {
    /// It ran.
    case done
    /// It ran and reported an error.
    case failed
    /// It asked for permission and was refused, so it never ran.
    case declined
    /// It has no final status: still going, or the turn ended before it ran.
    case unfinished
}

extension ToolCard {
    public var presentation: ToolPresentation {
        ToolPresentation.make(title: title, kind: kind, input: input)
    }

    public var outcome: ToolOutcome {
        switch status {
        case "completed":
            return .done
        case "failed":
            // Grok reports a refused request as a failure whose text says so.
            return output.range(of: "user rejected", options: .caseInsensitive) == nil ? .failed : .declined
        default:
            return .unfinished
        }
    }

    public var isRunning: Bool { status == "in_progress" || status == "pending" }
    public var didFail: Bool { outcome == .failed }
}

extension ToolPresentation {
    /// The plain form of the verb, for a call that did not happen: "Write notes.md".
    public var intent: String {
        let forms = [
            "Ran": "Run", "Listed": "List", "Searched for": "Search for", "Edited": "Edit",
            "Wrote": "Write", "Fetched": "Fetch", "Updated the plan": "Update the plan",
            "Searched the web": "Search the web", "Started a subagent": "Start a subagent",
            "Checked a background task": "Check a background task",
            "Stopped a background task": "Stop a background task", "Searched": "Search",
        ]
        return forms[verb] ?? verb
    }
}

/// What a stretch of work amounted to. Only calls that ran count as done;
/// the rest are reported for what they were.
public struct ActivityDigest: Equatable, Sendable {
    /// "Read a file, ran 2 commands", or empty when nothing ran.
    public var summary: String
    public var failed: Int
    public var declined: Int
    /// Calls the turn ended without running.
    public var notRun: Int

    /// The line to show: what ran, or failing that, what did not.
    public var headline: String {
        if !summary.isEmpty { return summary }
        var parts: [String] = []
        if declined > 0 { parts.append(declined == 1 ? "1 step declined" : "\(declined) steps declined") }
        if notRun > 0 { parts.append(notRun == 1 ? "1 step not run" : "\(notRun) steps not run") }
        return parts.isEmpty ? "Worked" : parts.joined(separator: ", ")
    }

    /// Notes to add after the headline, without repeating what it already says.
    public var notes: [String] {
        guard !summary.isEmpty else { return [] }
        var parts: [String] = []
        if declined > 0 { parts.append("\(declined) declined") }
        if notRun > 0 { parts.append("\(notRun) not run") }
        return parts
    }
}

/// "Ran 3 commands, read 2 files" for a run of tool calls.
public enum ActivitySummary {
    public static func text(for tools: [ToolCard]) -> String {
        text(categories: tools.map { $0.presentation.category })
    }

    /// `live` is true while the turn is still going, when an unfinished call is
    /// one in progress rather than one that never ran.
    public static func digest(_ steps: [(category: ToolCategory, outcome: ToolOutcome)], live: Bool) -> ActivityDigest {
        let ran = steps.filter { $0.outcome == .done || $0.outcome == .failed || (live && $0.outcome == .unfinished) }
        return ActivityDigest(
            summary: text(categories: ran.map(\.category)),
            failed: steps.filter { $0.outcome == .failed }.count,
            declined: steps.filter { $0.outcome == .declined }.count,
            notRun: live ? 0 : steps.filter { $0.outcome == .unfinished }.count
        )
    }

    public static func text(categories: [ToolCategory]) -> String {
        var counts: [ToolCategory: Int] = [:]
        var order: [ToolCategory] = []
        for category in categories {
            if counts[category] == nil { order.append(category) }
            counts[category, default: 0] += 1
        }
        // The plan and uncategorised calls are the least informative; say them last.
        let ranked = order.filter { $0 != .plan && $0 != .other } + order.filter { $0 == .plan || $0 == .other }
        let parts = ranked.prefix(4).map { phrase($0, counts[$0] ?? 0) }
        guard let first = parts.first else { return "" }
        let sentence = ([first.prefix(1).uppercased() + first.dropFirst()] + parts.dropFirst()).joined(separator: ", ")
        return sentence
    }

    private static func phrase(_ category: ToolCategory, _ count: Int) -> String {
        let one = count == 1
        switch category {
        case .execute: return one ? "ran a command" : "ran \(count) commands"
        case .read: return one ? "read a file" : "read \(count) files"
        case .edit: return one ? "edited a file" : "made \(count) edits"
        case .search: return one ? "ran a search" : "ran \(count) searches"
        case .fetch: return one ? "fetched a page" : "fetched \(count) pages"
        case .agent: return one ? "started a subagent" : "started \(count) subagents"
        case .plan: return "updated the plan"
        case .other: return one ? "used a tool" : "used \(count) tools"
        }
    }
}

/// The transcript as the window shows it. Thoughts and tool calls between two
/// messages fold into one activity block, so a long working stretch reads as
/// a single line until it is opened.
public enum TimelineBlock: Equatable, Identifiable, Sendable {
    case message(TimelineEntry)
    case plan(TimelineEntry)
    case activity(id: String, steps: [TimelineEntry])

    public var id: String {
        switch self {
        case .message(let entry), .plan(let entry):
            return entry.id
        case .activity(let id, _):
            return id
        }
    }
}

extension Transcript {
    public var blocks: [TimelineBlock] {
        var blocks: [TimelineBlock] = []
        var run: [TimelineEntry] = []

        func flush() {
            guard let first = run.first else { return }
            blocks.append(.activity(id: "activity-\(first.id)", steps: run))
            run = []
        }

        for entry in entries {
            switch entry.kind {
            case .thought, .tool:
                run.append(entry)
            case .plan:
                flush()
                blocks.append(.plan(entry))
            case .user, .assistant:
                flush()
                blocks.append(.message(entry))
            }
        }
        flush()
        return blocks
    }
}

/// One line of a plan entry. `Transcript` stores a plan as "status: content" lines.
public struct PlanItem: Equatable, Identifiable, Sendable {
    public var id: Int
    public var status: String
    public var text: String

    public init(id: Int, status: String, text: String) {
        self.id = id
        self.status = status
        self.text = text
    }

    public var isDone: Bool { status == "completed" }
    public var isActive: Bool { status == "in_progress" }

    public static func parse(_ text: String) -> [PlanItem] {
        let statuses = ["pending", "in_progress", "completed", "cancelled"]
        var items: [PlanItem] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let raw = line.trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else { continue }
            if let status = statuses.first(where: { raw.hasPrefix($0 + ": ") }) {
                items.append(PlanItem(
                    id: items.count,
                    status: status,
                    text: String(raw.dropFirst(status.count + 2))
                ))
            } else {
                items.append(PlanItem(id: items.count, status: "", text: raw))
            }
        }
        return items
    }
}
