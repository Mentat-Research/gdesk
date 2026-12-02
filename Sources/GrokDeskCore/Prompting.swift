import Foundation

/// How a turn ended.
public struct PromptResult: Equatable, Sendable {
    public var stopReason: String
    /// Tokens the conversation now takes up in the model's context window. Zero when unknown.
    public var contextTokens: Int
    /// The id Grok gave the turn, which it also writes into the turn's
    /// record. Empty when the agent gave none.
    public var promptID: String

    public init(stopReason: String, contextTokens: Int, promptID: String = "") {
        self.stopReason = stopReason
        self.contextTokens = contextTokens
        self.promptID = promptID
    }

    public var wasCancelled: Bool { stopReason == "cancelled" }

    /// True only when Grok says it finished what it was asked. A turn that
    /// was cut off by a limit, declined, or ended in some way this app has
    /// never heard of did not run to its end, and the next waiting message
    /// must not follow it out on its own.
    public var ranToItsEnd: Bool { stopReason == "end_turn" }

    /// What to tell the reader when a turn ended neither normally nor by
    /// their own Stop. Nil for those two.
    public var explanation: String? {
        switch stopReason {
        case "end_turn", "cancelled":
            return nil
        case "max_tokens":
            return "Grok stopped because it reached the most it can write in one turn."
        case "max_turn_requests":
            return "Grok stopped because it reached the most steps it may take in one turn."
        case "refusal":
            return "Grok declined to go on with this turn."
        default:
            return "Grok ended the turn in a way this app does not know (\(stopReason))."
        }
    }
}

/// One of the user's messages as Grok lists it for rewinding: its number and how it begins.
public struct RewindPoint: Equatable, Sendable {
    public var index: Int
    /// The start of the message. Grok cuts it short and ends it with "...".
    public var preview: String

    public init(index: Int, preview: String) {
        self.index = index
        self.preview = preview
    }

    public static func parse(_ value: Any?) -> [RewindPoint] {
        JSON.array(value).compactMap { item in
            guard let object = JSON.dictionary(item),
                  let index = (object["prompt_index"] ?? object["promptIndex"]) as? Int else { return nil }
            return RewindPoint(
                index: index,
                preview: ((object["prompt_preview"] ?? object["promptPreview"]) as? String) ?? ""
            )
        }
    }

    /// Whether a message could be the one this point was made for.
    public func matches(_ text: String) -> Bool {
        func squeezed(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        var start = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let cut = start.hasSuffix("...") || start.hasSuffix("…")
        if start.hasSuffix("...") { start.removeLast(3) }
        if start.hasSuffix("…") { start.removeLast() }
        let wanted = squeezed(start)
        let whole = squeezed(text)
        guard !wanted.isEmpty else { return false }
        return cut ? whole.hasPrefix(wanted) : whole == wanted
    }
}

/// Whether Grok's own list of messages still agrees with the conversation on
/// screen, looked at just before the conversation is cut.
///
/// The numbers on screen were learned earlier. Since then Grok's terminal may
/// have been at the session, or a number may have been learned wrongly. A cut
/// made on a stale number removes the wrong messages for good, so the cut is
/// only made when all of this holds:
///   - Grok has a message with the number being cut at, and its words are the
///     words on screen;
///   - every message Grok has after it is on screen too, in the same order;
///   - every numbered message on screen after it is one Grok still has.
public enum RewindCheck {
    public static func agrees(points: [RewindPoint], with entries: [TimelineEntry], from index: Int) -> Bool {
        let users = entries.filter { $0.kind == .user }
        guard let position = users.firstIndex(where: { $0.promptIndex == index }),
              let point = points.first(where: { $0.index == index }),
              point.matches(users[position].text) else { return false }
        let later = Array(users[(position + 1)...])
        let known = Set(points.map(\.index))
        // A numbered message on screen that Grok no longer lists was cut elsewhere.
        for entry in later {
            if let number = entry.promptIndex, !known.contains(number) { return false }
        }
        var cursor = 0
        for point in points.filter({ $0.index > index }).sorted(by: { $0.index < $1.index }) {
            if let place = later.firstIndex(where: { $0.promptIndex == point.index }) {
                guard place >= cursor, point.matches(later[place].text) else { return false }
                cursor = place + 1
                continue
            }
            // Not numbered here yet: it has to be one of the messages still
            // without a number, further on than the last one accounted for.
            guard let place = later.indices.first(where: {
                $0 >= cursor && later[$0].promptIndex == nil && point.matches(later[$0].text)
            }) else { return false }
            cursor = place + 1
        }
        return true
    }
}

/// What came of asking Grok to go back to an earlier message.
public struct RewindResult: Equatable, Sendable {
    public var success: Bool
    /// The message the conversation was cut at, so it can be edited and sent again.
    public var promptText: String
    /// Grok's own words when it refused.
    public var failure: String

    public init(success: Bool, promptText: String, failure: String = "") {
        self.success = success
        self.promptText = promptText
        self.failure = failure
    }
}

/// A command the agent understands when a message starts with "/".
public struct SlashCommand: Equatable, Identifiable, Sendable, Codable {
    public var name: String
    public var description: String
    /// What to type after the command, when it takes something.
    public var hint: String

    public var id: String { name }

    public init(name: String, description: String, hint: String = "") {
        self.name = name
        self.description = description
        self.hint = hint
    }

    public static func parse(_ value: Any?) -> [SlashCommand] {
        JSON.array(value).compactMap { item in
            guard let object = JSON.dictionary(item),
                  let name = object["name"] as? String, !name.isEmpty else { return nil }
            return SlashCommand(
                name: name,
                description: (object["description"] as? String) ?? "",
                hint: (JSON.dictionary(object["input"])?["hint"] as? String) ?? ""
            )
        }
    }

    /// The commands to offer for what has been typed so far, best match first.
    /// Nil when the text is not the start of a command.
    public static func matches(for text: String, in commands: [SlashCommand]) -> [SlashCommand]? {
        guard text.hasPrefix("/"), !text.contains(where: \.isWhitespace) else { return nil }
        let typed = text.dropFirst().lowercased()
        if typed.isEmpty { return commands }
        let starts = commands.filter { $0.name.lowercased().hasPrefix(typed) }
        let contains = commands.filter {
            !$0.name.lowercased().hasPrefix(typed) && $0.name.lowercased().contains(typed)
        }
        return starts + contains
    }
}

/// Something sent along with a message.
public enum PromptAttachment: Equatable, Sendable, Identifiable {
    case image(id: String, name: String, mimeType: String, data: Data)
    case file(URL)

    public var id: String {
        switch self {
        case .image(let id, _, _, _): return id
        case .file(let url): return url.path
        }
    }

    public var name: String {
        switch self {
        case .image(_, let name, _, _): return name
        case .file(let url): return url.lastPathComponent
        }
    }

    public var isImage: Bool {
        if case .image = self { return true }
        return false
    }

    /// The media type for an image file, by extension. Nil for anything Grok would not take as an image.
    public static func imageType(forExtension ext: String) -> String? {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        default: return nil
        }
    }
}

public enum PromptContent {
    /// The content blocks for a message: its text, then images, then file references.
    public static func blocks(text: String, attachments: [PromptAttachment]) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            blocks.append(["type": "text", "text": trimmed])
        }
        for attachment in attachments {
            switch attachment {
            case .image(_, _, let mimeType, let data):
                blocks.append(["type": "image", "mimeType": mimeType, "data": data.base64EncodedString()])
            case .file(let url):
                blocks.append(["type": "resource_link", "uri": url.absoluteString, "name": url.lastPathComponent])
            }
        }
        return blocks
    }
}

/// How often Grok stops to ask. The raw value is what `grok --permission-mode` takes.
public enum PermissionMode: String, CaseIterable, Identifiable, Sendable {
    /// Whatever Grok's own configuration says.
    case inherit = ""
    case ask = "default"
    case auto
    case plan
    case alwaysApprove = "bypassPermissions"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .inherit: return "Grok's setting"
        case .ask: return "Ask first"
        case .auto: return "Auto"
        case .plan: return "Plan"
        case .alwaysApprove: return "Always approve"
        }
    }

    public var detail: String {
        switch self {
        case .inherit: return "Use the permission mode set in Grok's configuration."
        case .ask: return "Grok asks before it edits a file or runs a command that changes something."
        case .auto: return "Grok runs what its safety check allows and asks about the rest."
        case .plan: return "Grok works out a plan first and asks before changing anything."
        case .alwaysApprove: return "Grok edits files and runs commands without asking."
        }
    }

    /// The mode Grok's config.toml sets (`permission_mode` under `[ui]`), if it sets one.
    public static func configured(inConfig text: String) -> PermissionMode? {
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("permission_mode") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = parts[1]
                .split(separator: "#", maxSplits: 1).first
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")) } ?? ""
            switch value {
            case "always-approve", "bypassPermissions", "yolo": return .alwaysApprove
            case "auto": return .auto
            case "plan": return .plan
            case "ask", "default": return .ask
            default: continue
            }
        }
        return nil
    }

    public static func configured(in grokHome: URL) -> PermissionMode? {
        let candidates = [
            grokHome.appendingPathComponent("config.toml"),
            URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".grok/config.toml"),
        ]
        for url in candidates {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if let mode = configured(inConfig: text) { return mode }
        }
        return nil
    }
}

/// Finding a session by a few typed letters.
public enum SessionSearch {
    public struct Hit: Equatable, Identifiable, Sendable {
        public var session: SessionInfo
        public var title: String
        public var project: String
        public var id: String { session.id }
    }

    /// Sessions whose title or project contains every word of the query, best first.
    /// An empty query returns everything, most recent first.
    public static func hits(query: String, in workspace: Workspace, limit: Int = 30) -> [Hit] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var scored: [(Int, String, Hit)] = []
        for project in workspace.projects {
            for session in project.sessions where !workspace.isArchived(session.id) {
                let title = workspace.title(of: session)
                let haystackTitle = title.lowercased()
                let haystackProject = project.name.lowercased()
                var score = 0
                var matched = true
                for word in words {
                    if haystackTitle.hasPrefix(word) {
                        score += 30
                    } else if haystackTitle.contains(" " + word) {
                        score += 20
                    } else if haystackTitle.contains(word) {
                        score += 10
                    } else if haystackProject.contains(word) {
                        score += 4
                    } else {
                        matched = false
                        break
                    }
                }
                guard matched else { continue }
                if workspace.isPinned(session.id) { score += 2 }
                scored.append((score, session.updatedAt, Hit(session: session, title: title, project: project.name)))
            }
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
                return lhs.1 > rhs.1
            }
            .prefix(limit)
            .map(\.2)
    }
}

extension Transcript {
    /// The conversation as Markdown, for copying or saving. Work between
    /// messages is one summary line; the messages themselves are kept whole.
    public func markdown(title: String) -> String {
        var parts: [String] = ["# \(title)"]
        for block in blocks {
            switch block {
            case .message(let entry):
                let speaker = entry.kind == .user ? "You" : "Grok"
                var body = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !entry.attachments.isEmpty {
                    let list = entry.attachments.map { "_(attached: \($0))_" }.joined(separator: "\n")
                    body = body.isEmpty ? list : body + "\n\n" + list
                }
                parts.append("**\(speaker)**\n\n\(body)")
            case .plan(let entry):
                let items = PlanItem.parse(entry.text).map { item in
                    "- [\(item.isDone ? "x" : " ")] \(item.text)"
                }
                parts.append("**Plan**\n\n" + items.joined(separator: "\n"))
            case .activity(_, let steps):
                let tools = steps.compactMap(\.tool)
                guard !tools.isEmpty else { continue }
                let digest = ActivitySummary.digest(
                    tools.map { (category: $0.presentation.category, outcome: $0.outcome) },
                    live: false
                )
                let notes = (digest.failed > 0 ? ["\(digest.failed) failed"] : []) + digest.notes
                parts.append("> " + ([digest.headline] + notes).joined(separator: " · "))
            }
        }
        return parts.joined(separator: "\n\n") + "\n"
    }
}

/// The files of a project, offered when "@" and part of a name are typed in the message box.
public enum ProjectFiles {
    /// Folders not worth offering: build output, dependencies and version-control data.
    static let skipped: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".build", "build", "dist", "target", "DerivedData",
        ".venv", "venv", "__pycache__", ".next", "Pods", ".gradle", ".idea", ".cache", ".swiftpm",
    ]

    /// Paths relative to `directory`, shallowest first. Stops at `limit` files so a
    /// huge folder cannot stall the search.
    public static func list(in directory: String, limit: Int = 4000) -> [String] {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        var files: [String] = []
        var queue: [(url: URL, prefix: String)] = [(root, "")]
        var visited = 0
        while !queue.isEmpty, files.count < limit, visited < 2500 {
            let (folder, prefix) = queue.removeFirst()
            visited += 1
            let children = (try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )) ?? []
            for child in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                let name = child.lastPathComponent
                guard name != ".DS_Store", !skipped.contains(name) else { continue }
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                // A link can point back up the tree, so links are listed but never followed.
                if values?.isDirectory == true, values?.isSymbolicLink != true {
                    queue.append((child, prefix + name + "/"))
                } else {
                    files.append(prefix + name)
                    if files.count >= limit { break }
                }
            }
        }
        return files
    }

    /// "@" and what follows it, when that is the last thing typed and the "@"
    /// starts a word. An address such as name@example.com is not a mention.
    public static func mention(in text: String) -> (query: String, range: Range<String.Index>)? {
        guard let at = text.lastIndex(of: "@") else { return nil }
        if at > text.startIndex, !text[text.index(before: at)].isWhitespace { return nil }
        let query = text[text.index(after: at)...]
        guard !query.contains(where: \.isWhitespace) else { return nil }
        return (String(query), at..<text.endIndex)
    }

    /// The files that fit what was typed, best first: a name that starts with it,
    /// then a name that contains it, then a path that contains it.
    public static func matches(for query: String, in files: [String], limit: Int = 40) -> [String] {
        let typed = query.lowercased()
        guard !typed.isEmpty else { return Array(files.prefix(limit)) }
        var ranked: [(rank: Int, path: String)] = []
        for path in files {
            let lower = path.lowercased()
            let name = lower.split(separator: "/").last.map(String.init) ?? lower
            if name.hasPrefix(typed) {
                ranked.append((0, path))
            } else if name.contains(typed) {
                ranked.append((1, path))
            } else if lower.contains(typed) {
                ranked.append((2, path))
            }
        }
        return ranked
            .sorted { $0.rank != $1.rank ? $0.rank < $1.rank : ($0.path.count != $1.path.count ? $0.path.count < $1.path.count : $0.path < $1.path) }
            .prefix(limit)
            .map(\.path)
    }
}

/// Finding text inside the open conversation.
public enum TranscriptSearch {
    /// The blocks that contain the text, in reading order. Case is ignored.
    /// A stretch of work matches on what its steps ran and what came back.
    public static func hits(_ query: String, in blocks: [TimelineBlock]) -> [String] {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return [] }
        func has(_ text: String) -> Bool {
            text.range(of: typed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        return blocks.compactMap { block in
            switch block {
            case .message(let entry), .plan(let entry):
                return has(entry.text) || entry.attachments.contains(where: has) ? block.id : nil
            case .activity(_, let steps):
                let found = steps.contains { step in
                    has(step.text) || (step.tool.map { has($0.title) || has($0.input) || has($0.output) } ?? false)
                }
                return found ? block.id : nil
            }
        }
    }
}

extension SessionStore {
    /// Where a session is kept on disk, or nil when that cannot be a folder inside
    /// Grok's sessions folder. Nothing outside it is ever handed back.
    public static func folder(grokHome: URL, session: SessionInfo, in project: Project) -> URL? {
        let group = session.folder.isEmpty ? project.encodedName : session.folder
        guard !group.isEmpty, !session.id.isEmpty,
              !group.contains("/"), !session.id.contains("/"),
              group != "..", session.id != "..", group != ".", session.id != "." else { return nil }
        let root = grokHome.appendingPathComponent("sessions", isDirectory: true)
        let url = root
            .appendingPathComponent(group, isDirectory: true)
            .appendingPathComponent(session.id, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue,
              FileManager.default.fileExists(atPath: url.appendingPathComponent("summary.json").path) else { return nil }
        // Names alone do not prove where a path leads: a link in the middle can
        // point anywhere. Follow every link and look at where it really is.
        let real = url.resolvingSymlinksInPath().standardizedFileURL.path
        let realRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard real.hasPrefix(realRoot.hasSuffix("/") ? realRoot : realRoot + "/") else { return nil }
        return url
    }

    /// True when something sits where the session's folder would be, whether or
    /// not `folder` is willing to hand it back.
    public static func hasFolder(grokHome: URL, session: SessionInfo, in project: Project) -> Bool {
        let group = session.folder.isEmpty ? project.encodedName : session.folder
        guard !group.isEmpty, !session.id.isEmpty else { return false }
        let url = grokHome
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(group, isDirectory: true)
            .appendingPathComponent(session.id, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// The file that holds a session's history.
    public static func historyFile(grokHome: URL, session: SessionInfo, in project: Project) -> URL {
        grokHome
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(session.folder.isEmpty ? project.encodedName : session.folder, isDirectory: true)
            .appendingPathComponent(session.id, isDirectory: true)
            .appendingPathComponent("updates.jsonl")
    }
}

/// The size and date of a file, enough to tell that it has changed.
public struct FileStamp: Equatable, Sendable {
    public var size: Int
    public var modified: Date

    public init?(of url: URL) {
        // A URL remembers what it was last told about its file. Asked twice,
        // it would answer the second time from memory.
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        self.size = size
        self.modified = modified
    }

    public init(size: Int, modified: Date) {
        self.size = size
        self.modified = modified
    }
}

/// What reading a session's history file came to.
public enum HistoryLook: Sendable {
    /// There is no file. A session just made has none yet.
    case missing
    /// The file is there and could not be read. This is not an empty
    /// conversation, and must not be taken for one.
    case unreadable
    /// The conversation, and how the file looked up to the end of its last
    /// whole line, which is where the next look starts from.
    case read(Transcript, FileStamp)
}

/// What has been added to a session's history file since it was last looked at.
public struct HistoryGrowth: Equatable, Sendable {
    /// One thing somebody asked: a message, or a command Grok handled itself.
    public struct Question: Equatable, Sendable {
        /// The number Grok gave it. A command Grok handles itself has none.
        public var number: Int?
        /// Its words, with runs of white space made one space.
        public var words: String
        /// What it carried besides words, in the order recorded: `image` for
        /// each picture, `file:<address>` for each file.
        public var parts: [String]
        /// The id of the turn it began, once anything in the file says what
        /// that is: the turn's pieces carry it, and so does the turn's end.
        public var promptID: String?
        /// Grok asked this itself: the note it writes to itself when work
        /// it left running reports back.
        public var synthetic: Bool
        /// The turn it began has ended.
        public var ended: Bool
        /// What follows it in the file belongs to more than one turn: two
        /// processes were at the session at once, and their records ran
        /// together.
        public var mixed: Bool
        /// Where in the file it begins.
        public var start: Int

        public init(
            number: Int?, words: String, parts: [String] = [], promptID: String? = nil,
            synthetic: Bool = false, ended: Bool = false, mixed: Bool = false, start: Int = 0
        ) {
            self.number = number
            self.words = words
            self.parts = parts
            self.promptID = promptID
            self.synthetic = synthetic
            self.ended = ended
            self.mixed = mixed
            self.start = start
        }
    }

    /// How far the file has now been looked at: the end of its last whole
    /// line. A line caught half written is looked at again next time.
    public var end: Int
    /// What was asked in what was added, in order.
    public var questions: [Question] = []
    /// The message each cut in what was added was made at, in order.
    public var rewindTargets: [Int] = []
    /// The ids of turns whose records were found with no question of their
    /// own before them: the rest of a turn that began before what was
    /// added, or the records of a turn whose question ran together with
    /// another's.
    public var strays: [String] = []
    /// True when the file is shorter than it was, or could not be opened:
    /// it is not the file that was looked at before.
    public var replaced = false

    public init(
        end: Int, questions: [Question] = [], rewindTargets: [Int] = [], strays: [String] = [],
        replaced: Bool = false
    ) {
        self.end = end
        self.questions = questions
        self.rewindTargets = rewindTargets
        self.strays = strays
        self.replaced = replaced
    }

    /// Cuts made in what was added.
    public var rewinds: Int { rewindTargets.count }

    /// How many things were asked in what was added.
    public var asked: Int { questions.count }

    /// True when nothing was asked and nothing was cut: only what Grok adds
    /// on its own for a while after a turn (the turn's end, a title, the
    /// tail of an answer).
    public var isQuiet: Bool { !replaced && questions.isEmpty && rewindTargets.isEmpty }
}

/// What this app's own agent has done to a session, against which what is
/// found in the session's history file is judged.
///
/// Grok gives every turn an id (checked against grok 1.0.77). The id comes
/// back in the answer to the message that started the turn; every piece
/// the agent streams carries it; and it is written into the history, on the
/// turn's pieces and on the turn's end. That holds for a message, for a
/// command Grok handles itself, for a turn that was stopped, and for the
/// turns Grok starts on its own when work it left running reports back
/// (`/loop`, a background agent), whose ids begin `subagent-completed-`.
/// So a turn in the file is this app's agent's own exactly when its id is
/// one that agent has said: nothing is inferred from a message's words, or
/// from the fact of having sent one.
///
/// Not everything is in the file when Grok answers: a command it handles
/// itself is recorded up to about 0.06 s later, and so is the marker of a
/// cut, which is never written if the process is killed in between.
public struct OwnWriting: Equatable, Sendable {
    /// A message sent to an agent that gave its turn no id. Such a message
    /// is known by everything that was sent: its words, what it carried,
    /// and its number when the agent has said what that is.
    public struct Asked: Equatable, Sendable {
        /// Its words, as `OwnWriting.words(of:)` gives them.
        public var words: String
        /// What went with it, as `HistoryGrowth.Question.parts` names them.
        public var parts: [String]
        /// The number the agent gave it, when it has said.
        public var number: Int?

        public init(words: String, parts: [String] = [], number: Int? = nil) {
            self.words = OwnWriting.words(of: words)
            self.parts = parts
            self.number = number
        }

        /// The message as it was sent.
        public init(text: String, attachments: [PromptAttachment], number: Int?) {
            self.init(
                words: text,
                parts: attachments.map { attachment in
                    switch attachment {
                    case .image: return "image"
                    case .file(let url): return "file:" + url.absoluteString
                    }
                },
                number: number
            )
        }

        /// Whether a recorded question is this one.
        func isRecorded(as question: HistoryGrowth.Question) -> Bool {
            guard question.words == words, question.parts.sorted() == parts.sorted() else { return false }
            // Its number, where it is known, has to be the one recorded.
            if let number { return question.number == number }
            return true
        }
    }

    /// How what was added to a history file stands against this.
    public enum Verdict: Equatable, Sendable {
        /// Everything in it is accounted for.
        case own
        /// Everything is accounted for up to this place in the file. From
        /// there Grok has begun a turn of its own, in some process, that
        /// has not yet ended or said its id. Whether that process is this
        /// app's is for the caller to find out; nothing in the file says.
        case pending(Int)
        /// Something in it was done by something else, or cannot be shown
        /// to have been done by this app's agent.
        case foreign
    }

    /// The ids of every turn this app's agent is known to have run.
    public var prompts: Set<String> = []
    /// Of those, the ones whose record has to be in the file by now.
    public var awaited: Set<String> = []
    /// Messages sent to an agent that gives its turns no id.
    public var questions: [Asked] = []
    /// The messages cuts were made at.
    public var rewinds: [Int] = []

    public init(prompts: Set<String> = [], awaited: Set<String> = [], questions: [Asked] = [], rewinds: [Int] = []) {
        self.prompts = prompts
        self.awaited = awaited
        self.questions = questions
        self.rewinds = rewinds
    }

    /// True when nothing is still looked for.
    public var isEmpty: Bool { awaited.isEmpty && questions.isEmpty && rewinds.isEmpty }

    /// A message's words as they are compared: trimmed, with every run of
    /// white space made one space.
    public static func words(of text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Judges what was added to the file, and takes what it finds off what
    /// is still looked for. On `foreign` nothing is taken off.
    ///
    /// A question whose turn has an id is this agent's own when the id is,
    /// and not otherwise, whatever its words. One whose records belong to
    /// more than one turn is nobody's to claim. One with no id yet is its
    /// own only if it is a message sent to an agent that gives no ids. The
    /// one case left open is a note Grok wrote to itself that is the last
    /// thing in the file, with its turn not ended and no id said: a turn
    /// of Grok's own that has just begun, in this app's process or another.
    public mutating func judge(_ growth: HistoryGrowth) -> Verdict {
        guard !growth.replaced else { return .foreign }
        var awaited = self.awaited
        var questions = self.questions
        var rewinds = self.rewinds
        var pending: Int?
        for (index, question) in growth.questions.enumerated() {
            if question.mixed { return .foreign }
            if let id = question.promptID {
                guard prompts.contains(id) || awaited.contains(id) else { return .foreign }
                awaited.remove(id)
            } else if let place = questions.firstIndex(where: { $0.isRecorded(as: question) }) {
                questions.remove(at: place)
            } else if question.synthetic, !question.ended, index == growth.questions.count - 1 {
                pending = question.start
            } else {
                return .foreign
            }
        }
        // Records of a turn with no question of its own in what was added
        // are the app's agent's doing only if that turn is.
        for id in growth.strays {
            guard prompts.contains(id) || awaited.contains(id) else { return .foreign }
        }
        for target in growth.rewindTargets {
            guard let place = rewinds.firstIndex(of: target) else { return .foreign }
            rewinds.remove(at: place)
        }
        self.awaited = awaited
        self.questions = questions
        self.rewinds = rewinds
        return pending.map(Verdict.pending) ?? .own
    }
}

extension SessionStore {
    /// True only when there is certainly nothing at `url`. A folder that
    /// cannot be looked at (one of the folders above it will not be
    /// entered) is not gone, and is not said to be.
    public static func isGone(_ url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return false }
        return errno == ENOENT || errno == ENOTDIR
    }

    /// True when there is something at `url`, or may be, that cannot be
    /// looked at just now: a folder above it will not be entered. Neither
    /// there for certain nor gone for certain.
    public static func isOutOfSight(_ url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return false }
        return errno != ENOENT && errno != ENOTDIR
    }

    /// Reads a session's history, and says so when it cannot.
    public static func history(grokHome: URL, session: SessionInfo, in project: Project) -> HistoryLook {
        history(at: historyFile(grokHome: grokHome, session: session, in: project))
    }

    public static func history(at file: URL) -> HistoryLook {
        guard FileManager.default.fileExists(atPath: file.path) else { return .missing }
        // The date first: a change made while reading then shows next time.
        guard let stamp = FileStamp(of: file), let data = try? Data(contentsOf: file) else { return .unreadable }
        // Only whole lines count as read. A line being written right now is
        // left for the next look, which starts where this one stopped.
        let whole = data.lastIndex(of: 0x0A).map { data[data.startIndex...$0] } ?? Data()
        return .read(Transcript(history: whole), FileStamp(size: whole.count, modified: stamp.modified))
    }

    /// Reads only what lies beyond `size` bytes and says what it holds. Every
    /// turn starts with the user's message and every rewind writes a marker,
    /// so anything done to the conversation shows as one of those two.
    public static func growth(of file: URL, since size: Int) -> HistoryGrowth {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return HistoryGrowth(end: 0, replaced: true)
        }
        defer { try? handle.close() }
        let length = Int((try? handle.seekToEnd()) ?? 0)
        guard length >= size else { return HistoryGrowth(end: 0, replaced: true) }
        guard length > size, (try? handle.seek(toOffset: UInt64(size))) != nil else {
            return HistoryGrowth(end: size)
        }
        let added = (try? handle.readToEnd()) ?? Data()
        guard let lastBreak = added.lastIndex(of: 0x0A) else { return HistoryGrowth(end: size) }
        let whole = added[added.startIndex...lastBreak]
        var growth = HistoryGrowth(end: size + whole.count)
        // A message sent with files is recorded as one piece for each part,
        // all under the message's number and one after another. Pieces that
        // share a number but have anything between them are two questions:
        // two processes at one session each give their next message the
        // same number.
        var collecting: (number: Int, index: Int)?
        // The question whose turn the records now being read belong to.
        var current: Int?
        // The id of the turn that ended last, when no turn is in hand.
        var ended: String?
        var offset = size
        for line in whole.split(separator: 0x0A, omittingEmptySubsequences: false) {
            let start = offset
            offset += line.count + 1
            guard let record = JSON.object(data: Data(line)) else { continue }
            let params = JSON.dictionary(record["params"])
            let update = JSON.dictionary(params?["update"]) ?? record
            let meta = JSON.dictionary(update["_meta"]) ?? JSON.dictionary(params?["_meta"])
            let kind = update["sessionUpdate"] as? String
            switch kind {
            case "user_message_chunk":
                let content = JSON.dictionary(update["content"])
                let type = (content?["type"] as? String) ?? ""
                let text = type == "text" ? ((content?["text"] as? String) ?? "") : ""
                // What a piece is when it is not words: a picture, or a file
                // by its address.
                var parts: [String] = []
                switch type {
                case "text": break
                case "resource_link", "resource": parts = ["file:" + ((content?["uri"] as? String) ?? "")]
                default: parts = [type.isEmpty ? "unknown" : type]
                }
                let synthetic = (meta?["syntheticPrompt"] as? Bool) == true
                if let number = meta?["promptIndex"] as? Int, let open = collecting, open.number == number {
                    let joined = [growth.questions[open.index].words, OwnWriting.words(of: text)]
                        .filter { !$0.isEmpty }.joined(separator: " ")
                    growth.questions[open.index].words = joined
                    growth.questions[open.index].parts += parts
                } else {
                    let number = meta?["promptIndex"] as? Int
                    collecting = number.map { ($0, growth.questions.count) }
                    current = growth.questions.count
                    growth.questions.append(.init(
                        number: number, words: OwnWriting.words(of: text), parts: parts,
                        synthetic: synthetic, start: start
                    ))
                }
            case "rewind_marker":
                growth.rewindTargets.append((update["target_prompt_index"] as? Int) ?? -1)
                collecting = nil
                current = nil
                ended = nil
            default:
                // Anything else ends the message's pieces, belongs to the
                // turn in hand, and may say which turn that is.
                collecting = nil
                let id = ((meta?["promptId"] as? String) ?? (update["prompt_id"] as? String)).flatMap { $0.isEmpty ? nil : $0 }
                guard let index = current else {
                    // No question in hand: these belong to a turn that has
                    // ended, or to one with no question here. When that is
                    // not the turn that ended last, somebody has to answer
                    // for it.
                    if let id, id != ended, !growth.strays.contains(id) { growth.strays.append(id) }
                    continue
                }
                if let id {
                    if let known = growth.questions[index].promptID {
                        // A second turn's records among the first's.
                        if known != id { growth.questions[index].mixed = true }
                    } else {
                        growth.questions[index].promptID = id
                    }
                }
                if kind == "turn_completed" {
                    growth.questions[index].ended = true
                    ended = growth.questions[index].promptID
                    current = nil
                }
            }
        }
        return growth
    }

    /// The title Grok has written for a session, looked up in that session's
    /// own folder rather than by its id alone.
    public static func generatedTitle(grokHome: URL, session: SessionInfo, in project: Project) -> String? {
        let url = historyFile(grokHome: grokHome, session: session, in: project)
            .deletingLastPathComponent()
            .appendingPathComponent("summary.json")
        guard let data = try? Data(contentsOf: url), let summary = JSON.object(data: data) else { return nil }
        for key in ["generated_title", "session_summary"] {
            if let title = summary[key] as? String,
               !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return title
            }
        }
        return nil
    }
}

extension SessionStore {
    /// The sessions on disk, in a form that can be compared from one look to
    /// the next: which sessions there are, where each is kept, and when each
    /// was last touched.
    public static func signature(of projects: [Project]) -> [String] {
        projects.flatMap { project in
            project.sessions.map { "\(project.directory)|\($0.folder)|\($0.id)|\($0.title)|\($0.updatedAt)" }
        }.sorted()
    }
}

/// Short notes about a session that are not part of the conversation.
public enum SessionNotice {
    /// The notifications of Grok's own that are worth telling the reader about.
    static let kinds: Set<String> = ["image_dropped", "auto_compact_completed"]

    /// Why Grok left an attached image out, in its own words.
    public static func imageDropped(_ update: [String: Any]) -> String {
        let notes = JSON.array(update["notes"]).compactMap { $0 as? String }.filter { !$0.isEmpty }
        return notes.isEmpty ? "Grok could not use an attached image." : notes.joined(separator: " ")
    }

    /// What a finished compaction did to the size of the conversation.
    public static func compacted(before: Int, after: Int) -> String {
        if before > 0, after > 0, after < before {
            return "Conversation compacted from \(short(before)) to \(short(after)) tokens."
        }
        // Grok reports the same size before and after when there was little to
        // squeeze, so nothing is claimed about how much was saved.
        return "Conversation compacted."
    }

    /// What to say when a slash command ended without sending anything to show.
    /// `/context` is answered from what the app already knows.
    public static func silent(command: String, contextTokens: Int, window: Int) -> String {
        let name = command.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? command
        if name == "/context", contextTokens > 0, window > 0 {
            let percent = Int((Double(contextTokens) / Double(window) * 100).rounded())
            return "This conversation fills \(short(contextTokens)) of \(short(window)) tokens (\(percent)%)."
        }
        return "Grok ran \(name) and sent nothing back to show here."
    }

    /// 16482 → "16.5k", 256000 → "256k", 1000000 → "1M".
    public static func short(_ tokens: Int) -> String {
        func trim(_ value: Double, _ unit: String) -> String {
            let text = value >= 100 || value == value.rounded() ? String(Int(value.rounded())) : String(format: "%.1f", value)
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + unit
        }
        if tokens >= 1_000_000 { return trim(Double(tokens) / 1_000_000, "M") }
        if tokens >= 1_000 { return trim(Double(tokens) / 1_000, "k") }
        return String(tokens)
    }
}

/// A project whose folder has gone: moved, renamed, deleted, or on a disk that is not attached.
/// Grok keeps the sessions but refuses to run anything there.
public enum MissingFolder {
    public static func isMissing(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return !FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) || !isDirectory.boolValue
    }

    /// The folders, out of these, that are not there.
    public static func among(_ paths: some Sequence<String>) -> Set<String> {
        Set(paths.filter(isMissing))
    }

    /// What to say instead of sending. `continuing` is true for a session that already exists.
    public static func message(path: String, continuing: Bool) -> String {
        continuing
            ? "This session's folder is no longer on this Mac, so it cannot be continued: \(path). Its history can still be read. If the folder was moved or renamed, add it with Add Project and start a session there."
            : "The folder \(path) is no longer on this Mac, so Grok cannot work in it. If it was moved or renamed, add it again with Add Project, or pick another project."
    }
}

/// What becomes of the messages waiting behind a turn when the turn ends.
///
/// "Queued" messages go to Grok on their own, one after each turn that runs
/// to its end. A turn that is stopped or fails must not send them: the reader
/// may no longer want them sent. They are not thrown away or run together
/// either. They become "held": kept as they were written, each with its own
/// files, until the reader sends or removes them.
public enum MessageQueue {
    public static func afterTurn<Message>(
        queued: [Message],
        held: [Message],
        ranToItsEnd: Bool
    ) -> (send: Message?, queued: [Message], held: [Message]) {
        guard ranToItsEnd else { return (nil, [], held + queued) }
        guard let first = queued.first else { return (nil, [], held) }
        return (first, Array(queued.dropFirst()), held)
    }

    /// The reader has asked for the held messages to go after all. They were
    /// written before anything queued since, so they go first. When Grok is
    /// idle the first one is sent now; otherwise they all wait their turn.
    public static func release<Message>(
        held: [Message],
        queued: [Message],
        idle: Bool
    ) -> (send: Message?, queued: [Message]) {
        let all = held + queued
        guard idle, let first = all.first else { return (nil, all) }
        return (first, Array(all.dropFirst()))
    }
}
