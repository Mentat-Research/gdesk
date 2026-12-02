import Foundation

public struct SessionInfo: Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var updatedAt: String
    /// The working directory the session runs in. For a worktree session this
    /// is the worktree, not the project the session is listed under.
    public var directory: String
    /// The folder under `sessions/` that holds the session. Empty until it is on disk.
    public var folder: String
    /// The model and reasoning effort Grok last recorded for the session.
    public var modelID: String
    public var effort: String
    /// The git branch the session last ran on, if it ran in a repository.
    public var branch: String

    public init(
        id: String,
        title: String,
        updatedAt: String,
        directory: String,
        folder: String = "",
        modelID: String = "",
        effort: String = "",
        branch: String = ""
    ) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.directory = directory
        self.folder = folder
        self.modelID = modelID
        self.effort = effort
        self.branch = branch
    }
}

public struct Project: Equatable, Identifiable, Sendable {
    public var directory: String
    public var encodedName: String
    public var sessions: [SessionInfo]

    public var id: String { directory }
    public var name: String {
        let part = URL(fileURLWithPath: directory).lastPathComponent
        return part.isEmpty ? directory : part
    }

    public init(directory: String, encodedName: String, sessions: [SessionInfo]) {
        self.directory = directory
        self.encodedName = encodedName
        self.sessions = sessions
    }
}

public enum SessionPaths {
    /// Percent-encode a working directory the way Grok names session groups.
    /// `/` becomes `%2F`. Unreserved characters stay as themselves.
    public static func encode(_ path: String) -> String {
        let trimmed = stripTrailingSlash(path)
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? trimmed
    }

    public static func decode(_ encoded: String) -> String? {
        encoded.removingPercentEncoding
    }

    public static func stripTrailingSlash(_ path: String) -> String {
        guard path.count > 1, path.hasSuffix("/") else { return path }
        return String(path.dropLast())
    }
}

public enum SessionStore {
    /// The sessions a person started, grouped by project.
    ///
    /// Grok also stores a session for every subagent it spawns, and another
    /// each time one of those is resumed or forked. They outnumber real
    /// sessions roughly ten to one and are left out unless `includeHelpers` is set.
    /// A session Grok ran in a worktree is listed under the project the worktree was cut from.
    public static func projects(in grokHome: URL, includeHelpers: Bool = false) -> [Project] {
        let root = grokHome.appendingPathComponent("sessions", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var order: [String] = []
        var sessionsByProject: [String: [SessionInfo]] = [:]
        var folderByProject: [String: String] = [:]
        var found: [(session: SessionInfo, home: String)] = []
        for folder in folders {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let encoded = folder.lastPathComponent
            let cwdFile = folder.appendingPathComponent(".cwd")
            let cwdOverride = (try? String(contentsOf: cwdFile, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let decoded = SessionPaths.decode(encoded).flatMap { $0.hasPrefix("/") ? $0 : nil }
            let directory = SessionPaths.stripTrailingSlash(
                (cwdOverride?.isEmpty == false ? cwdOverride! : nil) ?? decoded ?? encoded
            )
            for entry in loadSessions(in: folder, directory: directory, includeHelpers: includeHelpers) {
                found.append((entry.session, entry.project ?? directory))
            }
            folderByProject[directory] = encoded
        }
        // A session is known everywhere in this app by its id, and so is what
        // gets continued, edited and moved to the Trash. A session folder that
        // was copied into another project has the id of the one it was copied
        // from; listing both would let an action on one land on the other. One
        // is listed: the one touched most recently, which is the one in use.
        for entry in unique(found) {
            if sessionsByProject[entry.home] == nil { order.append(entry.home) }
            sessionsByProject[entry.home, default: []].append(entry.session)
        }
        return order
            .map { directory in
                Project(
                    directory: directory,
                    encodedName: folderByProject[directory] ?? SessionPaths.encode(directory),
                    sessions: (sessionsByProject[directory] ?? []).sorted { lhs, rhs in
                        if lhs.updatedAt == rhs.updatedAt { return lhs.id > rhs.id }
                        return lhs.updatedAt > rhs.updatedAt
                    }
                )
            }
            .sorted { $0.directory < $1.directory }
    }

    /// One entry for each session id. Of several with the same id the most
    /// recently updated is kept, and of equals the one whose folder sorts first,
    /// so the choice does not change from one look to the next.
    static func unique(_ found: [(session: SessionInfo, home: String)]) -> [(session: SessionInfo, home: String)] {
        var best: [String: Int] = [:]
        for (position, entry) in found.enumerated() {
            guard let held = best[entry.session.id] else {
                best[entry.session.id] = position
                continue
            }
            let other = found[held].session
            let newer = entry.session.updatedAt != other.updatedAt
                ? entry.session.updatedAt > other.updatedAt
                : entry.session.folder < other.folder
            if newer { best[entry.session.id] = position }
        }
        return found.enumerated().filter { best[$0.element.session.id] == $0.offset }.map(\.element)
    }

    /// The title Grok has written for a session, if it has written one yet.
    /// Grok names a session after its first turn, so a new session has none at first.
    public static func generatedTitle(grokHome: URL, sessionID: String) -> String? {
        let root = grokHome.appendingPathComponent("sessions", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for folder in folders {
            let url = folder
                .appendingPathComponent(sessionID, isDirectory: true)
                .appendingPathComponent("summary.json")
            guard let data = try? Data(contentsOf: url), let summary = JSON.object(data: data) else { continue }
            for key in ["generated_title", "session_summary"] {
                if let title = summary[key] as? String,
                   !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return title
                }
            }
            return nil
        }
        return nil
    }

    /// What to call a session until Grok names it: the start of the first message.
    public static func provisionalTitle(for prompt: String) -> String {
        let line = prompt
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        guard !line.isEmpty else { return "New session" }
        return line.count > 60 ? String(line.prefix(60)).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    /// The transcript of a listed session, read from wherever that session is stored.
    public static func transcript(grokHome: URL, session: SessionInfo, in project: Project) -> Transcript {
        transcript(
            grokHome: grokHome,
            encodedName: session.folder.isEmpty ? project.encodedName : session.folder,
            sessionID: session.id
        )
    }

    public static func transcript(grokHome: URL, encodedName: String, sessionID: String) -> Transcript {
        let file = grokHome
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(encodedName, isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
            .appendingPathComponent("updates.jsonl")
        return Transcript(updatesFile: file)
    }

    /// The first thing the user typed in a session, read from the start of its
    /// history without loading the rest.
    static func firstRequest(in file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 262_144)) ?? Data()
        for line in head.split(separator: UInt8(ascii: "\n")) {
            guard let record = JSON.object(data: Data(line)) else { continue }
            let update = JSON.dictionary(JSON.dictionary(record["params"])?["update"])
                ?? JSON.dictionary(record["update"]) ?? record
            guard (update["sessionUpdate"] as? String) == "user_message_chunk",
                  let content = JSON.dictionary(update["content"]),
                  (content["type"] as? String) == "text",
                  let text = (content["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            return text
        }
        return nil
    }

    /// `project` is set when the session belongs under a different project than its folder.
    private static func loadSessions(
        in folder: URL,
        directory: String,
        includeHelpers: Bool
    ) -> [(session: SessionInfo, project: String?)] {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var sessions: [(session: SessionInfo, project: String?)] = []
        for child in children {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let summaryURL = child.appendingPathComponent("summary.json")
            guard let data = try? Data(contentsOf: summaryURL),
                  let summary = JSON.object(data: data) else {
                continue
            }
            // Subagent sessions are Grok's own bookkeeping, not conversations to reopen.
            let kind = (summary["session_kind"] as? String) ?? ""
            if kind.hasPrefix("subagent"), !includeHelpers { continue }
            // A session that never got a message has nothing to show. Grok still
            // counts its system prompt as chat messages, so that count says nothing.
            if let messages = summary["num_messages"] as? Int, messages == 0,
               ((summary["generated_title"] as? String) ?? "").isEmpty,
               ((summary["session_summary"] as? String) ?? "").isEmpty {
                continue
            }
            let info = JSON.dictionary(summary["info"]) ?? [:]
            // Grok files a session in a folder named after its id, and finds it
            // again by that name. The folder is therefore the session: if the id
            // written inside disagrees (a copied or damaged file), the name of the
            // folder is what reading, continuing and trashing all have to use.
            let id = child.lastPathComponent
            let generated = summary["generated_title"] as? String
            let recap = summary["session_summary"] as? String
            // Grok names a session after its first turn. Until then, or if that turn
            // was cut short, the first thing asked is a better name than the id.
            let title = [generated, recap].compactMap { value -> String? in
                guard let value, !value.isEmpty else { return nil }
                return value
            }.first
                ?? firstRequest(in: child.appendingPathComponent("updates.jsonl")).map(provisionalTitle(for:))
                ?? "Untitled session"
            let updated = (summary["updated_at"] as? String) ?? (summary["created_at"] as? String) ?? ""
            let cwd = (info["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? directory
            let source = (summary["source_workspace_dir"] as? String)
                .flatMap { $0.isEmpty ? nil : SessionPaths.stripTrailingSlash($0) }
            sessions.append((
                session: SessionInfo(
                    id: id,
                    title: title,
                    updatedAt: updated,
                    directory: SessionPaths.stripTrailingSlash(cwd),
                    folder: folder.lastPathComponent,
                    modelID: (summary["current_model_id"] as? String) ?? "",
                    effort: (summary["reasoning_effort"] as? String) ?? "",
                    branch: (summary["head_branch"] as? String) ?? ""
                ),
                project: source
            ))
        }
        return sessions
    }
}
