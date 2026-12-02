import Foundation

public struct OpenSet: Equatable, Codable, Sendable {
    public var pinnedDirectories: [String]
    public var openSessionIDs: [String]
    /// Session ids in display order, keyed by project directory.
    public var sessionOrder: [String: [String]]
    /// The session that was on screen at quit, so the next launch returns to it.
    public var selectedSessionID: String?
    /// Sessions kept at the top of the sidebar.
    public var pinnedSessionIDs: [String]
    /// Sessions put away. They stay on disk and can be brought back.
    public var archivedSessionIDs: [String]
    /// Names given to sessions in this app. Grok's own title is untouched.
    public var customTitles: [String: String]
    /// The permission mode chosen for a session, as Grok's `--permission-mode` value.
    public var sessionModes: [String: String]

    public init(
        pinnedDirectories: [String] = [],
        openSessionIDs: [String] = [],
        sessionOrder: [String: [String]] = [:],
        selectedSessionID: String? = nil,
        pinnedSessionIDs: [String] = [],
        archivedSessionIDs: [String] = [],
        customTitles: [String: String] = [:],
        sessionModes: [String: String] = [:]
    ) {
        self.pinnedDirectories = pinnedDirectories
        self.openSessionIDs = openSessionIDs
        self.sessionOrder = sessionOrder
        self.selectedSessionID = selectedSessionID
        self.pinnedSessionIDs = pinnedSessionIDs
        self.archivedSessionIDs = archivedSessionIDs
        self.customTitles = customTitles
        self.sessionModes = sessionModes
    }

    private enum CodingKeys: String, CodingKey {
        case pinnedDirectories
        case openSessionIDs
        case sessionOrder
        case selectedSessionID
        case pinnedSessionIDs
        case archivedSessionIDs
        case customTitles
        case sessionModes
    }

    /// Each field is read on its own. One that is missing or of the wrong type
    /// falls back to empty and the rest are kept: a single bad value must not
    /// cost every pin, name and archive in the file.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func read<Value: Decodable>(_ type: Value.Type, _ key: CodingKeys) -> Value? {
            (try? container.decodeIfPresent(type, forKey: key)) ?? nil
        }
        pinnedDirectories = Self.unique(read([String].self, .pinnedDirectories) ?? [])
        openSessionIDs = Self.unique(read([String].self, .openSessionIDs) ?? [])
        sessionOrder = (read([String: [String]].self, .sessionOrder) ?? [:]).mapValues(Self.unique)
        selectedSessionID = read(String.self, .selectedSessionID)
        pinnedSessionIDs = Self.unique(read([String].self, .pinnedSessionIDs) ?? [])
        archivedSessionIDs = Self.unique(read([String].self, .archivedSessionIDs) ?? [])
        customTitles = read([String: String].self, .customTitles) ?? [:]
        sessionModes = read([String: String].self, .sessionModes) ?? [:]
    }

    /// The same values in the same order, each kept once.
    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

public struct Workspace: Equatable, Sendable {
    public var projects: [Project]
    public var pinnedDirectories: [String]
    public var openSessionIDs: [String]
    public var transcripts: [String: Transcript]
    public var selectedSessionID: String?
    public var sessionOrder: [String: [String]]
    public var pinnedSessionIDs: [String]
    public var archivedSessionIDs: [String]
    public var customTitles: [String: String]
    public var sessionModes: [String: String]
    /// What became of the saved state when it was read. While it is `.blocked`
    /// nothing is saved, so the file that could not be read is left as it is.
    public var savedState: SavedState = .fine

    public var isEmpty: Bool { projects.isEmpty }

    public init(
        projects: [Project] = [],
        pinnedDirectories: [String] = [],
        openSessionIDs: [String] = [],
        transcripts: [String: Transcript] = [:],
        selectedSessionID: String? = nil,
        sessionOrder: [String: [String]] = [:],
        pinnedSessionIDs: [String] = [],
        archivedSessionIDs: [String] = [],
        customTitles: [String: String] = [:],
        sessionModes: [String: String] = [:]
    ) {
        self.projects = projects
        self.pinnedDirectories = pinnedDirectories
        self.openSessionIDs = openSessionIDs
        self.transcripts = transcripts
        self.selectedSessionID = selectedSessionID
        self.sessionOrder = sessionOrder
        self.pinnedSessionIDs = pinnedSessionIDs
        self.archivedSessionIDs = archivedSessionIDs
        self.customTitles = customTitles
        self.sessionModes = sessionModes
    }

    public func isPinned(_ sessionID: String) -> Bool { pinnedSessionIDs.contains(sessionID) }
    public func isArchived(_ sessionID: String) -> Bool { archivedSessionIDs.contains(sessionID) }

    /// The name shown for a session: the one given here, else Grok's.
    public func title(of session: SessionInfo) -> String {
        customTitles[session.id].flatMap { $0.isEmpty ? nil : $0 } ?? session.title
    }

    /// The project a session is listed under.
    public func project(of sessionID: String) -> Project? {
        projects.first { $0.sessions.contains { $0.id == sessionID } }
    }

    public func session(id: String) -> SessionInfo? {
        projects.lazy.flatMap(\.sessions).first { $0.id == id }
    }

    public func project(directory: String) -> Project? {
        let key = SessionPaths.stripTrailingSlash(directory)
        return projects.first { $0.directory == key }
    }

    public mutating func applyLiveUpdate(_ update: [String: Any], sessionID: String) {
        applyLiveUpdates([update], sessionID: sessionID)
    }

    /// Applies what has arrived for a session since the last look, in order.
    /// The transcript is taken out of the table while it is changed, so the
    /// pieces are added to it in place rather than to a fresh copy each time.
    public mutating func applyLiveUpdates(_ updates: [[String: Any]], sessionID: String) {
        guard !updates.isEmpty else { return }
        var transcript = transcripts.removeValue(forKey: sessionID) ?? Transcript()
        for update in updates {
            transcript.apply(update: update)
        }
        transcripts[sessionID] = transcript
    }
}

public struct LaunchReport: Equatable, Sendable {
    public static let emptyTitle = "No projects yet"
    public static let emptyDetail = "Sessions already on this Mac show up here, grouped by folder. Add a folder to start one."

    public var empty: Bool
    public var projects: [String]
    public var openSessionIDs: [String]
    public var transcript: String
    public var text: String

    public static func make(from workspace: Workspace) -> LaunchReport {
        let projects = workspace.projects.map(\.directory)
        let openIDs = workspace.openSessionIDs.sorted()
        let transcript = openIDs.map { id in
            let body = workspace.transcripts[id]?.rendered ?? ""
            return "session \(id)\n\(body)"
        }.joined(separator: "\n")
        let lines = [
            "empty=\(workspace.isEmpty)",
            "projects=\(projects.joined(separator: ","))",
            "open=\(openIDs.joined(separator: ","))",
            "transcript=\(transcript)",
        ]
        return LaunchReport(
            empty: workspace.isEmpty,
            projects: projects,
            openSessionIDs: openIDs,
            transcript: transcript,
            text: lines.joined(separator: "\n")
        )
    }
}

/// How reading the saved pins, names and open sessions went.
public enum SavedState: Equatable, Sendable {
    /// Read, or not there yet.
    case fine
    /// There but not readable as saved state. A copy was set aside at `path`
    /// and the app starts from nothing; the next save replaces the file.
    case setAside(path: String)
    /// There, but it could not be read at all, or could not be read as saved
    /// state and could not be copied aside either. It is left alone: nothing
    /// is saved over it.
    case blocked
}

public enum DeskStore {
    public static func openSetURL(grokHome: URL) -> URL {
        grokHome
            .appendingPathComponent("grok-desk", isDirectory: true)
            .appendingPathComponent("open-set.json")
    }

    /// `loadTranscripts: false` reads the project and session list only. The
    /// caller then reads each transcript when it is needed; a long session is
    /// tens of megabytes and should not be parsed while the window waits.
    /// `projects` is the list of sessions on disk when the caller has already
    /// read it, as the app does off the main thread. Reading it is the slow
    /// part: one small file for every session Grok has ever stored.
    public static func load(
        grokHome: URL,
        loadTranscripts: Bool = true,
        includeHelpers: Bool = false,
        projects found: [Project]? = nil,
        state: OpenSet? = nil
    ) -> Workspace {
        let discovered = found ?? SessionStore.projects(in: grokHome, includeHelpers: includeHelpers)
        // `state` is the pins, names and order as the caller holds them in
        // memory, for a caller that is only taking the list of sessions again.
        let (openSet, savedState) = state.map { ($0, SavedState.fine) } ?? readSavedState(grokHome: grokHome)
        var projects = discovered.map { project in
            Project(
                directory: project.directory,
                encodedName: project.encodedName,
                sessions: ordered(project.sessions, by: openSet.sessionOrder[project.directory] ?? [])
            )
        }
        for pin in openSet.pinnedDirectories {
            let directory = SessionPaths.stripTrailingSlash(pin)
            if projects.contains(where: { $0.directory == directory }) { continue }
            projects.append(Project(
                directory: directory,
                encodedName: SessionPaths.encode(directory),
                sessions: []
            ))
        }
        projects.sort { $0.directory < $1.directory }

        let known = Set(projects.flatMap { $0.sessions.map(\.id) })
        var openIDs = openSet.openSessionIDs.filter { known.contains($0) }
        var didChange = openIDs != openSet.openSessionIDs
        if openIDs.isEmpty, let newest = projects.flatMap(\.sessions).max(by: { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt { return lhs.id < rhs.id }
            return lhs.updatedAt < rhs.updatedAt
        }) {
            openIDs = [newest.id]
            didChange = true
        }

        var transcripts: [String: Transcript] = [:]
        for id in loadTranscripts ? openIDs : [] {
            guard let project = projects.first(where: { $0.sessions.contains { $0.id == id } }),
                  let session = project.sessions.first(where: { $0.id == id }) else { continue }
            transcripts[id] = SessionStore.transcript(grokHome: grokHome, session: session, in: project)
        }

        var workspace = Workspace(
            projects: projects,
            pinnedDirectories: openSet.pinnedDirectories.map(SessionPaths.stripTrailingSlash),
            openSessionIDs: openIDs,
            transcripts: transcripts,
            // Return to the session that was on screen. Files written before
            // that was recorded fall back to the most recently opened one.
            selectedSessionID: openSet.selectedSessionID.flatMap { openIDs.contains($0) ? $0 : nil } ?? openIDs.last,
            sessionOrder: openSet.sessionOrder,
            // Kept as written even for sessions not listed right now: a helper
            // session that was pinned comes back pinned when helpers are shown again.
            pinnedSessionIDs: openSet.pinnedSessionIDs,
            archivedSessionIDs: openSet.archivedSessionIDs,
            customTitles: openSet.customTitles,
            sessionModes: openSet.sessionModes
        )
        workspace.savedState = savedState
        if state == nil, didChange || openSet.pinnedDirectories != workspace.pinnedDirectories {
            save(workspace, grokHome: grokHome)
        }
        return workspace
    }

    public static func pin(
        _ directory: String,
        grokHome: URL,
        loadTranscripts: Bool = true,
        includeHelpers: Bool = false
    ) -> Workspace {
        var workspace = load(grokHome: grokHome, loadTranscripts: loadTranscripts, includeHelpers: includeHelpers)
        let path = SessionPaths.stripTrailingSlash(directory)
        if !workspace.pinnedDirectories.contains(path) {
            workspace.pinnedDirectories.append(path)
        }
        if workspace.project(directory: path) == nil {
            workspace.projects.append(Project(
                directory: path,
                encodedName: SessionPaths.encode(path),
                sessions: []
            ))
            workspace.projects.sort { $0.directory < $1.directory }
        }
        save(workspace, grokHome: grokHome)
        return workspace
    }

    public static func select(sessionID: String, grokHome: URL) -> Workspace {
        var workspace = load(grokHome: grokHome)
        guard workspace.session(id: sessionID) != nil else { return workspace }
        if !workspace.openSessionIDs.contains(sessionID) {
            workspace.openSessionIDs.append(sessionID)
        }
        workspace.selectedSessionID = sessionID
        if workspace.transcripts[sessionID] == nil,
           let project = workspace.projects.first(where: { $0.sessions.contains { $0.id == sessionID } }),
           let session = project.sessions.first(where: { $0.id == sessionID }) {
            workspace.transcripts[sessionID] = SessionStore.transcript(grokHome: grokHome, session: session, in: project)
        }
        save(workspace, grokHome: grokHome)
        return workspace
    }

    /// Writes the pins, names and open sessions. False when they could not be
    /// written, or were deliberately not: a saved state that could not be read
    /// is never written over.
    @discardableResult
    public static func save(_ workspace: Workspace, grokHome: URL) -> Bool {
        guard workspace.savedState != .blocked else { return false }
        let url = openSetURL(grokHome: grokHome)
        // Looked at again at the moment of writing: the file may have become
        // unreadable since the app started, and what is in it is then not
        // known to be what is about to replace it.
        let (onDisk, state) = readSavedState(grokHome: grokHome)
        guard state != .blocked else { return false }
        let openSet = OpenSet(
            pinnedDirectories: workspace.pinnedDirectories,
            openSessionIDs: workspace.openSessionIDs,
            sessionOrder: workspace.sessionOrder,
            selectedSessionID: workspace.selectedSessionID ?? onDisk.selectedSessionID,
            pinnedSessionIDs: workspace.pinnedSessionIDs,
            archivedSessionIDs: workspace.archivedSessionIDs,
            customTitles: workspace.customTitles,
            sessionModes: workspace.sessionModes
        )
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(openSet).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Puts `sessionID` immediately before `before`. A nil `before` moves it to the end of its project.
    public static func reorder(sessionID: String, before: String?, grokHome: URL) -> Workspace {
        var workspace = load(grokHome: grokHome)
        workspace = reordered(workspace, sessionID: sessionID, before: before)
        save(workspace, grokHome: grokHome)
        return workspace
    }

    public static func reordered(_ workspace: Workspace, sessionID: String, before: String?) -> Workspace {
        var workspace = workspace
        guard let projectIndex = workspace.projects.firstIndex(where: { $0.sessions.contains { $0.id == sessionID } }) else {
            return workspace
        }
        var sessions = workspace.projects[projectIndex].sessions
        guard let from = sessions.firstIndex(where: { $0.id == sessionID }) else { return workspace }
        if let before, before == sessionID { return workspace }
        let moved = sessions.remove(at: from)
        let destination: Int
        if let before, let index = sessions.firstIndex(where: { $0.id == before }) {
            destination = index
        } else {
            destination = sessions.count
        }
        sessions.insert(moved, at: min(max(0, destination), sessions.count))
        workspace.projects[projectIndex].sessions = sessions
        workspace.sessionOrder[workspace.projects[projectIndex].directory] = sessions.map(\.id)
        return workspace
    }

    static func ordered(_ sessions: [SessionInfo], by order: [String]) -> [SessionInfo] {
        // A saved order can name a session twice (a hand edit, a bad merge). The first place wins.
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return sessions.sorted { lhs, rhs in
            let left = rank[lhs.id] ?? Int.max
            let right = rank[rhs.id] ?? Int.max
            if left != right { return left < right }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id < rhs.id
        }
    }

    public static func readOpenSet(grokHome: URL) -> OpenSet {
        readSavedState(grokHome: grokHome).openSet
    }

    /// Reads the saved state and says how that went. A file that is missing is
    /// an ordinary first launch. A file that is there and cannot be read is
    /// not: what it holds is still wanted, so it is either copied aside before
    /// anything replaces it, or it is left exactly where it is.
    public static func readSavedState(grokHome: URL) -> (openSet: OpenSet, state: SavedState) {
        let url = openSetURL(grokHome: grokHome)
        guard FileManager.default.fileExists(atPath: url.path) else { return (OpenSet(), .fine) }
        guard let data = try? Data(contentsOf: url) else { return (OpenSet(), .blocked) }
        if let openSet = try? JSONDecoder().decode(OpenSet.self, from: data) { return (openSet, .fine) }
        // An empty file holds nothing to keep.
        guard !data.isEmpty else { return (OpenSet(), .fine) }
        guard let copy = setAside(data, grokHome: grokHome) else { return (OpenSet(), .blocked) }
        return (OpenSet(), .setAside(path: copy.path))
    }

    /// Keeps a saved state that could not be read, where it can be repaired.
    /// Returns where it is kept, or nil when it could not be kept.
    private static func setAside(_ data: Data, grokHome: URL) -> URL? {
        RecoveryCopy.keep(data, as: unreadableOpenSetURL(grokHome: grokHome))
    }

    /// Where a saved state that could not be read is kept, rather than lost.
    public static func unreadableOpenSetURL(grokHome: URL) -> URL {
        openSetURL(grokHome: grokHome).deletingLastPathComponent().appendingPathComponent("open-set.unreadable.json")
    }
}

/// Copies of files this app could not read, kept so they can be repaired.
public enum RecoveryCopy {
    /// Keeps `data` at `first`, or beside it under a name of its own when
    /// `first` already holds something else. A copy is never written over:
    /// each file is made with a name nothing else has, and the write fails
    /// rather than replace anything. Returns where the copy is, or nil when
    /// it could not be made.
    public static func keep(_ data: Data, as first: URL) -> URL? {
        if (try? Data(contentsOf: first)) == data { return first }
        let folder = first.deletingLastPathComponent()
        let name = first.deletingPathExtension().lastPathComponent
        let ending = first.pathExtension
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let dated = "\(name)-\(stamp.string(from: Date()))"
        var candidates = [first, folder.appendingPathComponent("\(dated).\(ending)")]
        candidates += (2...50).map { folder.appendingPathComponent("\(dated)-\($0).\(ending)") }
        for target in candidates {
            if (try? Data(contentsOf: target)) == data { return target }
            do {
                try data.write(to: target, options: .withoutOverwriting)
                return target
            } catch CocoaError.fileWriteFileExists {
                continue
            } catch {
                return nil
            }
        }
        return nil
    }
}

public enum GrokHome {
    public static func resolve(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let raw = environment["GROK_HOME"], !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        let home = environment["HOME"] ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".grok", isDirectory: true)
    }
}

public enum GrokBinary {
    /// What xAI's guide says to paste into Terminal to install Grok Build,
    /// and the guide itself.
    public static let installCommand = "curl -fsSL https://x.ai/cli/install.sh | bash"
    public static let installGuide = "https://docs.x.ai/build/overview"

    /// Where the `grok` to run is. In order: the one a test names, the one
    /// chosen in Settings, the one xAI's installer puts under the home
    /// folder, the first on `PATH`, and then the places a command-line
    /// tool is commonly put. The last matters because an app opened from
    /// Finder or the Dock is given only the system's short `PATH`, which
    /// has none of them on it.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        chosen: String = "",
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String {
        if let override = environment["GROK_DESK_GROK"], isExecutable(override) {
            return override
        }
        let chosen = chosen.trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosen.isEmpty, isExecutable(chosen) { return chosen }
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 }
        if let home {
            let bundled = URL(fileURLWithPath: home).appendingPathComponent(".grok/bin/grok").path
            if isExecutable(bundled) { return bundled }
        }
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("grok").path
            if isExecutable(candidate) { return candidate }
        }
        var usual = ["/opt/homebrew/bin/grok", "/usr/local/bin/grok"]
        if let home {
            usual.insert(URL(fileURLWithPath: home).appendingPathComponent(".local/bin/grok").path, at: 0)
            usual.append(URL(fileURLWithPath: home).appendingPathComponent("bin/grok").path)
        }
        for candidate in usual where isExecutable(candidate) { return candidate }
        return "grok"
    }
}

extension GrokBinary {
    /// Whether the program at a path is a Grok Build this app can talk to.
    /// Other programs are called `grok` too, and a Grok Build from before
    /// it could be driven by another program is no use here either; the one
    /// that will do says so in `grok agent --help`, where it lists `stdio`.
    /// This runs the program and waits for it, so not on the main thread.
    ///
    /// Nil means it did not answer in time, which says nothing either way:
    /// a Mac can be busy. Only an answer that is not Grok's counts against it.
    public static func speaksToApps(_ path: String, within limit: TimeInterval = 5) -> Bool? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["agent", "--help"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        // Never wait on a program that does not answer.
        let late = TimedOut()
        let deadline = DispatchTime.now() + limit
        DispatchQueue.global().asyncAfter(deadline: deadline) {
            if process.isRunning {
                late.set()
                process.terminate()
            }
        }
        // Help is short. A program that pours out more is not read to the end.
        var said = Data()
        while said.count < 65_536, let piece = try? output.fileHandleForReading.read(upToCount: 8_192), !piece.isEmpty {
            said.append(piece)
        }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        if late.isSet { return nil }
        return answersAsGrok(String(decoding: said, as: UTF8.self), status: process.terminationStatus)
    }

    private final class TimedOut: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    static func answersAsGrok(_ help: String, status: Int32) -> Bool {
        guard status == 0 else { return false }
        return help.split(whereSeparator: \.isNewline).contains { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("stdio")
        }
    }
}

public struct ACPCommand: Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]

    public init(executable: String, arguments: [String], environment: [String: String] = [:]) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }

    public static func grokAgentStdio(
        grokHome: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        permissionMode: String = "",
        grokPath: String = "",
        exactly: String? = nil
    ) -> ACPCommand {
        var env = environment
        env["GROK_HOME"] = grokHome.path
        // The mode flag goes before the subcommand and applies to this process only.
        let mode = permissionMode.trimmingCharacters(in: .whitespaces)
        return ACPCommand(
            // `exactly` is the program the caller has already settled on.
            // It is run as it is or not at all: looking again here could
            // come up with one the caller had passed over.
            executable: exactly ?? GrokBinary.resolve(environment: environment, chosen: grokPath),
            arguments: (mode.isEmpty ? [] : ["--permission-mode", mode]) + ["agent", "stdio"],
            environment: env
        )
    }
}
