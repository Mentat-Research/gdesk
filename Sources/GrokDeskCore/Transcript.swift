import Foundation

public struct ToolCard: Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var input: String
    public var output: String
    public var status: String
    public var kind: String

    public init(
        id: String,
        title: String,
        input: String,
        output: String = "",
        status: String,
        kind: String = ""
    ) {
        self.id = id
        self.title = title
        self.input = input
        self.output = output
        self.status = status
        self.kind = kind
    }

    /// Short row label. The raw JSON stays behind the disclosure.
    public var summary: String {
        let file = jsonString(input, key: "target_file") ?? jsonString(input, key: "file_path")
        let command = jsonString(input, key: "command")
        let lowered = title.lowercased()
        if let file, lowered.contains("read") || lowered == "read_file" {
            return "Read \(URL(fileURLWithPath: file).lastPathComponent)"
        }
        if let command, lowered.contains("command") || lowered.contains("terminal") || kind == "execute" {
            let oneLine = command.replacingOccurrences(of: "\n", with: " ")
            let clipped = oneLine.count > 72 ? String(oneLine.prefix(72)) + "…" : oneLine
            return clipped
        }
        if title.contains("_") {
            return title.replacingOccurrences(of: "_", with: " ")
        }
        return title
    }
}

public struct TimelineEntry: Equatable, Identifiable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case user
        case assistant
        case thought
        case tool
        case plan
    }

    public var id: String
    public var kind: Kind
    public var text: String
    public var tool: ToolCard?
    /// Names of the files and images sent along with a user message.
    public var attachments: [String]
    /// Grok's number for a user message, counted from zero. It is what a rewind
    /// names, so a message without one cannot be edited.
    public var promptIndex: Int?

    public init(
        id: String,
        kind: Kind,
        text: String,
        tool: ToolCard? = nil,
        attachments: [String] = [],
        promptIndex: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.tool = tool
        self.attachments = attachments
        self.promptIndex = promptIndex
    }
}

public struct Transcript: Equatable, Sendable {
    public private(set) var entries: [TimelineEntry]
    /// How much of the model's context window the conversation fills, in tokens.
    /// Zero until Grok has reported it.
    public var contextTokens = 0
    /// Set when a turn has ended, so the next message starts its own entry
    /// even if it is of the same kind as the last one.
    private var turnEnded = false
    /// Where the turn now running begins: its message, or, for a turn Grok
    /// began itself, the first thing that turn showed.
    private var turnBegan = 0
    /// Files Grok changed in this conversation, in the order it first changed
    /// them, each once. Kept as tool calls come in, so nothing has to walk the
    /// whole conversation to know it.
    public private(set) var changedFiles: [String] = []
    /// The file each finished edit changed, by tool call.
    private var editedFiles: [String: String] = [:]

    public init(entries: [TimelineEntry] = []) {
        self.entries = entries
        for tool in entries.compactMap(\.tool) {
            editedFiles[tool.id] = Self.editedFile(tool)
        }
        listChangedFiles()
    }

    public init(updatesFile: URL) {
        self.init(history: (try? Data(contentsOf: updatesFile)) ?? Data())
    }

    /// Builds the conversation from the bytes of a history file. Each line
    /// is read on its own, so one that cannot be read (a stray byte, a line
    /// caught half written) costs only itself.
    public init(history: Data) {
        self.init()
        for line in history.split(separator: 0x0A) {
            guard let object = JSON.object(data: Data(line)) else { continue }
            apply(record: object)
        }
    }

    public var userText: String {
        entries.filter { $0.kind == .user }.map(\.text).joined(separator: "\n")
    }

    public var assistantText: String {
        entries.filter { $0.kind == .assistant }.map(\.text).joined(separator: "\n")
    }

    public var tools: [ToolCard] {
        entries.compactMap(\.tool)
    }

    public var planText: String {
        entries.filter { $0.kind == .plan }.map(\.text).joined(separator: "\n")
    }

    public var rendered: String {
        entries.map { entry in
            switch entry.kind {
            case .user:
                return "user: \(entry.text)"
            case .assistant:
                return "assistant: \(entry.text)"
            case .thought:
                return "thought: \(entry.text)"
            case .plan:
                return "plan: \(entry.text)"
            case .tool:
                let tool = entry.tool
                var lines = ["tool: \(tool?.title ?? entry.text)"]
                if let input = tool?.input, !input.isEmpty { lines.append(input) }
                return lines.joined(separator: "\n")
            }
        }.joined(separator: "\n")
    }

    /// Shows a message of the user's that is about to be sent. Returns the id
    /// of its entry, or nil when there was nothing to show.
    @discardableResult
    public mutating func appendUserTurn(_ text: String, attachments: [String] = []) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return nil }
        let id = "user-\(entries.count)-\(trimmed.hashValue)"
        turnBegan = entries.count
        entries.append(TimelineEntry(id: id, kind: .user, text: trimmed, attachments: attachments))
        turnEnded = false
        return id
    }

    /// Takes back a message that was shown as sent and is now known never to
    /// have reached Grok. Only the newest entry can be taken back: anything
    /// after it would be an answer, and a message with an answer was received.
    @discardableResult
    public mutating func takeBack(entry id: String) -> Bool {
        guard let last = entries.last, last.id == id, last.kind == .user else { return false }
        entries.removeLast()
        turnEnded = true
        return true
    }

    public mutating func apply(update: [String: Any]) {
        let kind = update["sessionUpdate"] as? String ?? ""
        // Grok stamps each streamed piece with the size of the context so far.
        if kind == "agent_message_chunk",
           let tokens = JSON.dictionary(update["_meta"])?["totalTokens"] as? Int, tokens > 0 {
            contextTokens = tokens
        }
        switch kind {
        case "turn_completed":
            turnEnded = true
        case "rewind_marker":
            // Grok never deletes from the history. It writes down where the
            // conversation was cut, and everything from that message on is gone.
            if let index = update["target_prompt_index"] as? Int { rewind(toPrompt: index) }
        case "auto_compact_completed":
            if let tokens = update["tokens_after"] as? Int, tokens > 0 { contextTokens = tokens }
        case "user_message_chunk":
            // A note Grok wrote to itself, when work it had left running
            // reported back, and marked as not for showing. It is not
            // something the reader said. It does begin a turn of Grok's own.
            if (JSON.dictionary(update["_meta"])?["hideFromScrollback"] as? Bool) == true {
                turnEnded = true
                turnBegan = entries.count
                return
            }
            // A different number means a different message, even when the turn
            // before it never recorded its end (Grok was killed mid-turn).
            let number = JSON.dictionary(update["_meta"])?["promptIndex"] as? Int
            if let number, let last = entries.last, last.kind == .user,
               let had = last.promptIndex, had != number {
                turnEnded = true
            }
            if let attachment = attachmentName(update["content"]) {
                appendAttachment(attachment)
            } else {
                appendChunk(kind: .user, text: textContent(update["content"]))
            }
            // Stored messages carry the number Grok gave them.
            if let index = JSON.dictionary(update["_meta"])?["promptIndex"] as? Int,
               let last = entries.indices.last, entries[last].kind == .user, entries[last].promptIndex == nil {
                entries[last].promptIndex = index
            }
        case "agent_message_chunk":
            appendChunk(kind: .assistant, text: textContent(update["content"]))
        case "agent_thought_chunk":
            appendChunk(kind: .thought, text: textContent(update["content"]))
        case "tool_call":
            upsertTool(update, fresh: true)
        case "tool_call_update":
            upsertTool(update, fresh: false)
        case "plan":
            let text = planText(from: update)
            guard !text.isEmpty else { return }
            // A plan is updated in place while its turn runs. A plan made in a
            // later turn is a new one and stays in that turn, so an earlier plan
            // keeps its place and its words, and rewinding takes the right ones away.
            // A turn Grok began itself has no message of the reader's at its
            // head, so the turn is known by where it began, not by the last
            // message.
            if turnEnded {
                turnBegan = entries.count
                turnEnded = false
            }
            if let index = entries.lastIndex(where: { $0.kind == .plan }), index >= turnBegan {
                entries[index].text = text
            } else {
                entries.append(TimelineEntry(id: "plan-\(entries.count)", kind: .plan, text: text))
            }
        default:
            break
        }
    }

    public mutating func apply(record: [String: Any]) {
        let method = record["method"] as? String
        // Turn boundaries and rewinds are stored as Grok's own kind of update
        // (`_x.ai/session/update` on disk, `_x.ai/session_notification` on the wire).
        if method == "session/update" || method == "_x.ai/session/update" || method == "_x.ai/session_notification" {
            let params = JSON.dictionary(record["params"])
            if var update = JSON.dictionary(params?["update"]) {
                if update["_meta"] == nil, let meta = params?["_meta"] { update["_meta"] = meta }
                apply(update: update)
            }
            return
        }
        if record["sessionUpdate"] != nil {
            apply(update: record)
        }
    }

    /// Cuts the conversation at the user message Grok numbers `index`: that
    /// message and everything after it go. Returns false when there is no such message.
    @discardableResult
    public mutating func rewind(toPrompt index: Int) -> Bool {
        guard let cut = entries.firstIndex(where: { $0.kind == .user && ($0.promptIndex ?? -1) >= index }) else {
            return false
        }
        entries.removeSubrange(cut...)
        // The size of what is left is not known until Grok next reports it.
        contextTokens = 0
        turnEnded = true
        turnBegan = entries.count
        let kept = Set(entries.compactMap { $0.tool?.id })
        editedFiles = editedFiles.filter { kept.contains($0.key) }
        listChangedFiles()
        return true
    }

    /// Gives the message whose turn has just ended the number Grok knows it
    /// by. A message sent from here has none until Grok is asked, because Grok
    /// does not send it back while the session is live.
    ///
    /// Nothing is worked out from the rest of the list. Grok's newest point is
    /// the newest message it took, and when this is asked straight after a
    /// turn, before anything else is sent, that can only be the message of
    /// that turn. So the newest point goes to that one message, and only when
    /// its words are the message's words and its number is higher than every
    /// number already on screen. A message that failed, or that Grok answered
    /// itself without recording (a slash command), is left without a number
    /// and cannot be edited, which is the safe way to be wrong.
    @discardableResult
    public mutating func number(entry id: String, with points: [RewindPoint]) -> Bool {
        guard let position = entries.firstIndex(where: { $0.id == id }),
              entries[position].kind == .user, entries[position].promptIndex == nil,
              !entries[(position + 1)...].contains(where: { $0.kind == .user }),
              let newest = points.max(by: { $0.index < $1.index }),
              newest.matches(entries[position].text),
              !entries.contains(where: { $0.kind == .user && ($0.promptIndex ?? -1) >= newest.index })
        else { return false }
        entries[position].promptIndex = newest.index
        return true
    }

    /// The file a tool call changed: set once the call has finished and was an edit.
    private static func editedFile(_ tool: ToolCard) -> String? {
        guard tool.outcome == .done, tool.presentation.category == .edit,
              let data = tool.input.data(using: .utf8),
              let object = JSON.object(data: data),
              let path = (object["file_path"] ?? object["path"] ?? object["target_file"]) as? String,
              !path.isEmpty else { return nil }
        return path
    }

    private mutating func noteEdit(_ tool: ToolCard) {
        let path = Self.editedFile(tool)
        guard editedFiles[tool.id] != path else { return }
        editedFiles[tool.id] = path
        listChangedFiles()
    }

    private mutating func listChangedFiles() {
        var seen = Set<String>()
        changedFiles = entries.compactMap { entry in
            guard let id = entry.tool?.id, let path = editedFiles[id], seen.insert(path).inserted else { return nil }
            return path
        }
    }

    private mutating func appendChunk(kind: TimelineEntry.Kind, text: String) {
        guard !text.isEmpty else { return }
        if !turnEnded, let last = entries.indices.last, entries[last].kind == kind, entries[last].tool == nil {
            entries[last].text += text
            return
        }
        if turnEnded || kind == .user { turnBegan = entries.count }
        turnEnded = false
        entries.append(TimelineEntry(id: "\(kind.rawValue)-\(entries.count)", kind: kind, text: text))
    }

    /// A file or image that came with the user's message joins that message.
    private mutating func appendAttachment(_ name: String) {
        if !turnEnded, let last = entries.indices.last, entries[last].kind == .user {
            entries[last].attachments.append(name)
            return
        }
        turnBegan = entries.count
        turnEnded = false
        entries.append(TimelineEntry(id: "user-\(entries.count)", kind: .user, text: "", attachments: [name]))
    }

    /// The display name of a non-text content block, or nil for text.
    private func attachmentName(_ content: Any?) -> String? {
        guard let content = JSON.dictionary(content), let type = content["type"] as? String else { return nil }
        switch type {
        case "image":
            return "Image"
        case "resource_link", "resource":
            if let name = content["name"] as? String, !name.isEmpty { return name }
            let uri = (content["uri"] as? String) ?? (JSON.dictionary(content["resource"])?["uri"] as? String) ?? ""
            let last = URL(string: uri)?.lastPathComponent ?? ""
            return last.isEmpty ? "File" : last
        default:
            return nil
        }
    }

    private mutating func upsertTool(_ update: [String: Any], fresh: Bool) {
        let id = (update["toolCallId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "tool-\(entries.count)"
        if let index = entries.firstIndex(where: { $0.tool?.id == id }) {
            var card = entries[index].tool ?? ToolCard(id: id, title: "tool", input: "", status: "")
            if let title = update["title"] as? String, !title.isEmpty { card.title = title }
            if update["rawInput"] != nil { card.input = JSON.string(update["rawInput"]) }
            if let status = update["status"] as? String { card.status = status }
            if let kind = update["kind"] as? String, !kind.isEmpty { card.kind = kind }
            let output = textContent(update["content"])
            if !output.isEmpty { card.output = output }
            if let rawOutput = update["rawOutput"] { card.output = JSON.string(rawOutput) }
            entries[index].tool = card
            entries[index].text = card.summary
            noteEdit(card)
            return
        }
        guard fresh || update["title"] != nil || update["rawInput"] != nil else { return }
        var card = ToolCard(
            id: id,
            title: (update["title"] as? String) ?? "tool",
            input: JSON.string(update["rawInput"]),
            status: (update["status"] as? String) ?? "",
            kind: (update["kind"] as? String) ?? ""
        )
        let output = textContent(update["content"])
        if !output.isEmpty { card.output = output }
        // The first thing a turn shows, when Grok began the turn itself.
        if turnEnded {
            turnBegan = entries.count
            turnEnded = false
        }
        entries.append(TimelineEntry(id: "tool-\(id)", kind: .tool, text: card.summary, tool: card))
        noteEdit(card)
    }

    private func planText(from update: [String: Any]) -> String {
        let entries = JSON.array(update["entries"])
        if entries.isEmpty {
            return textContent(update["content"])
        }
        return entries.compactMap { item -> String? in
            guard let entry = JSON.dictionary(item) else { return nil }
            let content = (entry["content"] as? String) ?? (entry["text"] as? String) ?? ""
            guard !content.isEmpty else { return nil }
            let status = (entry["status"] as? String) ?? ""
            return status.isEmpty ? content : "\(status): \(content)"
        }.joined(separator: "\n")
    }

    /// Text from a content block, or from the list of blocks a tool call carries.
    private func textContent(_ content: Any?) -> String {
        if let content = JSON.dictionary(content) {
            if (content["type"] as? String) == "text" {
                return content["text"] as? String ?? ""
            }
            // A tool-call item wraps its block: {"type": "content", "content": {…}}.
            if (content["type"] as? String) == "content" {
                return textContent(content["content"])
            }
            return ""
        }
        return JSON.array(content)
            .map { textContent($0) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

private func jsonString(_ raw: String, key: String) -> String? {
    guard let data = raw.data(using: .utf8),
          let object = JSON.object(data: data),
          let value = object[key] as? String,
          !value.isEmpty else { return nil }
    return value
}
