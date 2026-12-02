import Foundation

public struct PermissionOption: Equatable, Sendable {
    public var optionId: String
    public var name: String
    public var kind: String

    public init(optionId: String, name: String, kind: String) {
        self.optionId = optionId
        self.name = name
        self.kind = kind
    }
}

public struct PermissionRequest: Equatable, Sendable {
    public var requestID: String
    public var sessionID: String
    public var toolCallID: String
    public var title: String
    public var input: String
    public var options: [PermissionOption]

    public init(
        requestID: String,
        sessionID: String,
        toolCallID: String,
        title: String,
        input: String,
        options: [PermissionOption]
    ) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.toolCallID = toolCallID
        self.title = title
        self.input = input
        self.options = options
    }

    /// About how many bytes this request holds while it waits.
    public var weight: Int {
        256 + requestID.utf8.count + sessionID.utf8.count + toolCallID.utf8.count + title.utf8.count + input.utf8.count
            + options.reduce(0) { $0 + 64 + $1.optionId.utf8.count + $1.name.utf8.count + $1.kind.utf8.count }
    }

    /// The answer a single key press may give: allow this one call, or reject it.
    /// Nil when the agent offered no such answer. What an option means is never
    /// guessed from where it sits in the list: Grok lists "allow for the whole
    /// session" first, and a list with no rejection must not turn Escape into
    /// the last approval on it.
    public func optionID(allow: Bool) -> String? {
        let kinds = allow ? ["allow_once"] : ["reject_once", "reject_always"]
        for kind in kinds {
            if let match = options.first(where: { $0.kind == kind }) { return match.optionId }
        }
        return nil
    }
}

extension PermissionOption {
    public var allows: Bool { kind.hasPrefix("allow") }
    /// True for an answer that covers more than the one call on screen.
    public var isStanding: Bool { kind.hasSuffix("_always") }
}

public enum ACPError: Error, Equatable, CustomStringConvertible {
    case notRunning
    case timeout
    /// The agent has stopped reading its input and too much is waiting to be written.
    case stalled
    case remote(String)
    case malformed(String)
    /// Grok will not go on until somebody has signed in: nobody has, or
    /// the sign-in it had saved is no longer accepted.
    case signInNeeded

    public var description: String {
        switch self {
        case .notRunning: return "The agent process is not running."
        case .timeout: return "The agent did not answer in time."
        case .stalled: return "The agent has stopped taking input."
        case .remote(let message): return message
        case .malformed(let message): return message
        case .signInNeeded: return "Grok is not signed in."
        }
    }
}

/// A way of signing in that the agent offers.
public struct SignInMethod: Equatable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Where a message stood with Stop when it was decided to send it. Taken
/// on the thread that decides (`ACPClient.promptTicket`) and handed in with
/// the message: a Stop pressed after that, however early, calls it off.
public struct PromptTicket: Equatable, Sendable {
    fileprivate let stops: Int
}

/// A message that is known not to have reached the agent: it was turned away,
/// or the connection ended, before a single byte of it had been written.
/// Whatever the message asked for did not happen, so its words can go back
/// to the reader. A message that had begun to be written is never called
/// this, even when it cannot have been finished: only "none of it left" is
/// a thing the writer knows for certain.
public struct Undelivered: Error, Equatable {
    public let reason: ACPError

    public init(reason: ACPError) {
        self.reason = reason
    }
}

/// Grok answered a change of setting by saying the setting is something else.
public struct SettingNotTaken: Error, Equatable {
    public let wanted: String
    public let stated: String
    /// Every setting as Grok says it now stands.
    public let options: [ConfigOption]
}

public final class ACPClient: @unchecked Sendable {
    public var onUpdate: (([String: Any]) -> Void)?
    /// Called with the id of a turn, and the session it was said in, when
    /// the agent says one that is not the one it said last: on something
    /// it streams, or on the notice that the turn has ended. Grok starts
    /// turns of its own, so these are not only the turns that were asked
    /// for. Called on the reading queue.
    public var onPromptID: ((_ id: String, _ sessionID: String) -> Void)?
    public var onPermission: ((PermissionRequest) -> Void)?
    /// Called once for each process this client gives up: because it
    /// exited, could no longer be understood or told anything, or was
    /// stopped. Not on any particular thread.
    public var onEnd: (() -> Void)?
    /// Called when the agent lists or changes the slash commands it understands.
    public var onCommands: (([SlashCommand]) -> Void)?
    /// Things Grok says about the session outside the conversation itself:
    /// an image it could not use, a compaction that finished.
    public var onNotice: (([String: Any]) -> Void)?

    /// How long an agent is given to exit when asked before it is killed.
    static let killAfter: TimeInterval = 2
    /// How long the agent's output is given to end after its process has. It
    /// normally ends at the same moment; it never does if something the agent
    /// started is still holding the pipe.
    static let outputGrace: TimeInterval = 1
    /// The longest single message the agent may send. Internal so a test can lower it.
    var frameLimit = 128 * 1_048_576
    /// How much may wait to be written to the agent before it is taken to have
    /// stopped reading. Set before `start`.
    public var writeLimit = PipeWriter.defaultLimit
    /// Handed to the writer when the agent is started. For tests.
    var writerHook: (@Sendable () -> Void)?
    #if DEBUG
    /// Called while a connection is being given up, after the process has
    /// stopped being this client's and before it has been asked to exit.
    var retireHook: (@Sendable () -> Void)?
    /// Called once a request is waiting for its answer and before it has
    /// been handed to the writer.
    var requestHook: (@Sendable () -> Void)?
    #endif

    /// The turn id last passed to `onPromptID`. Used on the reading queue only.
    private var lastPromptID = ""
    /// The key under which a piece that belongs to a turn the agent began
    /// itself carries that turn's id when it is handed to `onUpdate`.
    public static let ownTurnKey = "_ownTurn"

    private let stateLock = NSLock()
    /// Held while a message, or a request to stop, is handed to the writer,
    /// so that the two reach the agent in the order they were decided in.
    /// Never taken with `stateLock` held.
    private let submitLock = NSLock()
    // Read and written only with `stateLock` held, like everything below.
    /// The requests now waiting that are messages: turns that were asked for.
    private var promptRequests: Set<String> = []
    /// Of those, the ones not yet handed to the writer; and of those, the
    /// ones Stop was pressed on before they went.
    private var unsentPrompts: Set<String> = []
    private var revokedPrompts: Set<String> = []
    /// How many times the agent has been asked to stop.
    private var stops = 0
    /// The most permission requests that may wait for an answer at once,
    /// and the most they may hold between them.
    static let permissionLimit = 64
    static let permissionByteLimit = 4 * 1_048_576
    /// About how many bytes each waiting permission request holds.
    private var permissionWeights: [String: Int] = [:]
    /// What the agent said of itself when the connection was opened.
    private var signInMethods: [SignInMethod] = []
    private var loadsSessions = true
    /// When the process now running was started.
    private var began: Date?
    /// The ids of the turns that were asked for, newest last.
    private var askedTurns: [String] = []
    /// The ids of the turns the agent began itself, newest last.
    private var ownTurns: [String] = []
    /// The session this agent has been given: made by it, or loaded into it.
    private var boundSession: String?
    // Everything from here to the queues is read and written only with
    // `stateLock` held: requests arrive on any thread, replies on the reading
    // queue, and `stop` from wherever the app decides to stop.
    private var process: Process?
    private var writer: PipeWriter?
    /// Goes up each time a process is started or stopped, so that whatever is
    /// still running on behalf of an earlier process knows it is out of date.
    private var generation = 0
    private var nextID = 0
    private var waiters: [String: Waiter] = [:]
    private var rawPermissionIDs: [String: Any] = [:]
    /// Processes this client has given up and asked to exit, which may not
    /// have gone yet.
    private var departed: [Process] = []
    private var errorTail = Data()
    /// The process whose error output `errorTail` holds.
    private var errorOwner = 0
    // Each pipe gets its own queue. A read blocks until the agent exits, so
    // sharing one queue would leave the other pipe unread and stall the agent
    // as soon as that pipe filled.
    private let readQueue = DispatchQueue(label: "llc.mentatresearch.gdesk.acp.stdout")
    private let errorQueue = DispatchQueue(label: "llc.mentatresearch.gdesk.acp.stderr")

    public init() {}

    /// A client that is let go of without being stopped must not leave its
    /// agent running with nobody to talk to it.
    deinit {
        writer?.close()
        Departing.end(process)
    }

    /// When the process this client last talked to was started. Still known
    /// once that process has gone: what it said on its way out is judged by it.
    public var startedAt: Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return began
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return process?.isRunning == true
    }

    /// The agent's process id while it is running, for tests that need to see it go.
    var processID: Int32? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return process?.processIdentifier
    }

    /// The last lines the agent wrote to its error output, for explaining a failure.
    public var lastErrorOutput: String {
        stateLock.lock()
        let data = errorTail
        stateLock.unlock()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func start(_ command: ACPCommand) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        if !command.environment.isEmpty {
            var env = ProcessInfo.processInfo.environment
            for (key, value) in command.environment {
                env[key] = value
            }
            process.environment = env
        }
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stateLock.lock()
        generation += 1
        let generation = self.generation
        stateLock.unlock()
        // Set before the process runs, or an agent that exits at once is missed.
        // The end of the process is told apart from the end of its output: the
        // output never ends while something the agent started still holds the
        // pipe, and a request must not wait on that for ever.
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.outputGrace) {
                self?.ended(generation)
            }
        }
        try process.run()

        let writer = PipeWriter(stdinPipe.fileHandleForWriting, limit: writeLimit)
        writer.beforeReport = writerHook
        stateLock.lock()
        let current = generation == self.generation
        if current {
            self.process = process
            self.writer = writer
            began = Date()
            errorTail = Data()
            errorOwner = generation
        }
        stateLock.unlock()
        guard current else {
            // Stopped before it had finished starting.
            writer.close()
            process.terminate()
            throw ACPError.notRunning
        }

        let limit = frameLimit
        let stdout = stdoutPipe.fileHandleForReading
        readQueue.async { [weak self] in
            var lines = LineBuffer(limit: limit)
            var overrun = false
            PipeReader.drain(stdout, stopped: { overrun || self?.isCurrent(generation) != true }) { bytes in
                guard let self else { return }
                guard let complete = lines.take(bytes) else {
                    overrun = true
                    return
                }
                for line in complete {
                    if let object = JSON.object(data: line) { self.handle(object) }
                }
            }
            if overrun {
                self?.broken(generation, .malformed("The agent sent a message too long to read, so it was stopped."))
            } else {
                self?.ended(generation)
            }
        }
        let stderr = stderrPipe.fileHandleForReading
        errorQueue.async { [weak self] in
            var lapsed: Date?
            PipeReader.drain(stderr, stopped: {
                guard let self else { return true }
                if self.isCurrent(generation) { return false }
                // What an agent says on its way out is why it went, so its error
                // output is read for a moment longer than the agent is listened to.
                let since = lapsed ?? Date()
                lapsed = since
                return Date().timeIntervalSince(since) > 0.5
            }) { bytes in
                self?.keepErrorOutput(Data(bytes), from: generation)
            }
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation == self.generation
    }

    private func keepErrorOutput(_ chunk: Data, from generation: Int) {
        stateLock.lock()
        if generation == errorOwner {
            errorTail.append(chunk)
            if errorTail.count > 4096 { errorTail.removeFirst(errorTail.count - 4096) }
        }
        stateLock.unlock()
    }

    /// The agent has gone, or its output has ended. Nothing more will come, so
    /// everything still waiting on it is told so, once, and the connection is
    /// given up: an agent that has closed its output but stayed alive is no
    /// more use than one that has exited, and must not be taken for running.
    private func ended(_ generation: Int) {
        retire(generation, failing: .notRunning)
    }

    /// The agent is still there but can no longer be understood, or can no
    /// longer be told anything.
    private func broken(_ generation: Int, _ error: ACPError) {
        retire(generation, failing: error)
    }

    /// Ends the agent and everything waiting on it. Returns at once. The agent
    /// is asked to exit, its input is closed, and if it is still there after
    /// `killAfter` it is killed: an agent that has hung cannot be allowed to
    /// outlive the session, or the app.
    public func stop() {
        retire(nil, failing: .notRunning)
    }

    /// Gives up the connection. `expected` is the process the caller was
    /// speaking for; when another has taken its place since, nothing is done.
    private func retire(_ expected: Int?, failing error: ACPError) {
        stateLock.lock()
        if let expected, expected != generation {
            stateLock.unlock()
            return
        }
        let process = self.process
        let writer = self.writer
        self.process = nil
        self.writer = nil
        // Whatever is still reading for this process now knows to stop.
        generation += 1
        let pending = waiters
        waiters.removeAll()
        promptRequests.removeAll()
        unsentPrompts.removeAll()
        revokedPrompts.removeAll()
        rawPermissionIDs.removeAll()
        permissionWeights.removeAll()
        // Still this client's to answer for until it has really gone, and
        // known to everyone who may have to end it (quitting above all)
        // from before the moment this client stops calling it its own:
        // there is no instant at which it is running and nobody's.
        departed.removeAll { !$0.isRunning }
        if let process, process.isRunning {
            departed.append(process)
            Departing.note(process)
        }
        stateLock.unlock()
        #if DEBUG
        retireHook?()
        #endif
        if process != nil { onEnd?() }
        // A request that has been written in full fails now. One that has
        // not waits for the writer to say, a moment after it is closed,
        // whether any of it left.
        for waiter in pending.values {
            waiter.connectionEnded(error)
        }
        writer?.close()
        Departing.end(process)
    }

    /// Ends the agent and returns once its process has really gone, which is
    /// within a few seconds whatever the agent does. For when what the agent
    /// holds is no longer known: a dead process cannot act late on anything it
    /// was sent. It waits just the same for a process this client had already
    /// been told to stop.
    public func stopAndWait() async {
        stop()
        let processes = leaving
        guard !processes.isEmpty else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                let deadline = Date().addingTimeInterval(Self.killAfter + 1)
                while processes.contains(where: \.isRunning), Date() < deadline { usleep(20_000) }
                continuation.resume()
            }
        }
    }

    /// The processes this client has asked to exit that are still there.
    private var leaving: [Process] {
        stateLock.lock()
        defer { stateLock.unlock() }
        departed.removeAll { !$0.isRunning }
        return departed
    }

    private var currentProcess: Process? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return process
    }

    /// Ends these agents, and every process any client has asked to exit and
    /// not yet seen go, and does not return until they have gone: asked
    /// first, killed when `limit` has passed. For quitting: the app cannot
    /// kill anything after it has exited itself.
    public static func stopAll(_ clients: [ACPClient], within limit: TimeInterval = 1.5) {
        var processes = clients.compactMap(\.currentProcess)
        for client in clients { client.stop() }
        let others = clients.flatMap(\.leaving) + Departing.all
        for process in others where !processes.contains(where: { $0 === process }) {
            processes.append(process)
        }
        // Asked here as well: one that was being given up on another thread
        // at this very moment may not have been asked yet.
        for process in processes where process.isRunning { process.terminate() }
        let deadline = Date().addingTimeInterval(limit)
        while processes.contains(where: \.isRunning), Date() < deadline { usleep(20_000) }
        for process in processes where process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        // A kill cannot be refused, so this is only the moment it takes.
        let seen = Date().addingTimeInterval(0.5)
        while processes.contains(where: \.isRunning), Date() < seen { usleep(10_000) }
    }

    /// The version of the protocol this client speaks.
    static let protocolVersion = 1

    @discardableResult
    public func initialize(timeout: TimeInterval = 60) async throws -> [String: Any] {
        let result = try await request(method: RPC.initialize, params: [
            "protocolVersion": Self.protocolVersion,
            "clientInfo": ["name": Product.name, "version": "1.0.0"],
            "clientCapabilities": [
                "fs": ["readTextFile": false, "writeTextFile": false],
                "terminal": false,
            ],
        ], timeout: timeout)
        // An agent that speaks the version asked for says so. One that does
        // not answers with the version it does speak, and nothing sent to
        // it after that can be relied on to mean what it says here.
        guard let said = result["protocolVersion"] as? NSNumber, CFGetTypeID(said) != CFBooleanGetTypeID(),
              said.doubleValue == Double(said.intValue) else {
            throw ACPError.malformed("This Grok Build did not say which version of its protocol it speaks, so \(Product.name) cannot work with it. Update Grok Build: run `grok update` in Terminal.")
        }
        if said.intValue != Self.protocolVersion {
            throw ACPError.malformed(Self.versionProblem(said.intValue))
        }
        let capabilities = JSON.dictionary(result["agentCapabilities"]) ?? [:]
        let methods = JSON.array(result["authMethods"]).compactMap { entry -> SignInMethod? in
            guard let method = JSON.dictionary(entry), let id = method["id"] as? String, !id.isEmpty else { return nil }
            return SignInMethod(id: id, name: (method["name"] as? String) ?? id)
        }
        // An agent that does not say it can load a session cannot: that is
        // what the protocol makes of silence.
        note(signIn: methods, loadsSessions: (capabilities["loadSession"] as? Bool) ?? false)
        return result
    }

    private func note(signIn methods: [SignInMethod], loadsSessions able: Bool) {
        stateLock.lock()
        signInMethods = methods
        loadsSessions = able
        stateLock.unlock()
    }

    private var canLoadSessions: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return loadsSessions
    }

    static func versionProblem(_ spoken: Int) -> String {
        spoken > protocolVersion
            ? "This Grok Build speaks a newer version of its protocol (\(spoken)) than this version of \(Product.name) understands (\(protocolVersion)). Update \(Product.name)."
            : "This Grok Build speaks an older version of its protocol (\(spoken)) than \(Product.name) needs (\(protocolVersion)). Update Grok Build: run `grok update` in Terminal."
    }

    /// The ways of signing in the agent offered when the connection was opened.
    public var offeredSignIn: [SignInMethod] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return signInMethods
    }

    /// Asks the agent to sign somebody in, and returns when it has, or
    /// says it could not. It takes as long as the person takes in their
    /// browser, so there is no time limit here; `cancelSignIn` ends it.
    public func signIn(with method: SignInMethod) async throws {
        _ = try await request(method: RPC.authenticate, params: ["methodId": method.id], timeout: nil)
    }

    /// The page to open in a browser for the sign-in now under way, once
    /// the agent has one. Nil until then.
    public func signInAddress() async throws -> URL? {
        let result = try await request(method: RPC.authAddress, params: [:], timeout: 15)
        guard let text = (result["auth_url"] as? String) ?? (result["authUrl"] as? String),
              let url = URL(string: text), ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    /// Calls off a sign-in that is under way.
    public func cancelSignIn() async throws {
        _ = try await request(method: RPC.authCancel, params: [:], timeout: 15)
    }

    public func newSession(cwd: String) async throws -> SessionStart {
        let result = try await request(method: RPC.newSession, params: [
            "cwd": cwd,
            "mcpServers": [Any](),
        ], timeout: 60)
        guard let sessionID = result["sessionId"] as? String, !sessionID.isEmpty else {
            throw ACPError.malformed("\(RPC.newSession) did not return a session id")
        }
        bind(sessionID)
        return SessionStart(sessionID: sessionID, options: ConfigOption.parse(result["configOptions"]))
    }

    public func loadSession(id: String, cwd: String) async throws -> [ConfigOption] {
        guard canLoadSessions else {
            throw ACPError.malformed("This Grok Build cannot reopen a session for another program, so this session cannot be continued here. Update Grok Build: run `grok update` in Terminal.")
        }
        // Loading replays the whole session, which takes a while for a long one.
        bind(id)
        let result = try await request(method: RPC.load, params: [
            "sessionId": id,
            "cwd": cwd,
            "mcpServers": [Any](),
        ], timeout: 300)
        return ConfigOption.parse(result["configOptions"])
    }

    public func setConfigOption(sessionID: String, configID: String, value: String) async throws -> [ConfigOption] {
        // Grok takes the chosen value as a plain string and rejects anything else.
        let result = try await request(method: RPC.setConfig, params: [
            "sessionId": sessionID,
            "configId": configID,
            "value": value,
        ], timeout: 60)
        var options = ConfigOption.parse(result["configOptions"])
        if options.isEmpty { options = ConfigOption.parse(result["options"]) }
        // Grok answers a change with every setting as it now stands (checked
        // against grok 1.0.77), and refuses one it will not make with an
        // error. An answer that does not show the setting at the value asked
        // for is neither: whether the change was made is not known.
        let raw = JSON.array(result["configOptions"] ?? result["options"])
            .compactMap(JSON.dictionary)
            .first { (($0["id"] as? String) ?? ($0["configId"] as? String)) == configID }
        let stated = (raw?["currentValue"] as? String) ?? (JSON.dictionary(raw?["currentValue"])?["value"] as? String)
        guard let stated else {
            throw ACPError.malformed("Grok answered without saying what the setting is now.")
        }
        // It says the setting is something else: it did not take the change.
        guard stated == value else { throw SettingNotTaken(wanted: value, stated: stated, options: options) }
        return options
    }

    /// Returns when the turn ends, however long that takes. A turn can run for
    /// many minutes or wait on a permission answer, so it has no time limit.
    @discardableResult
    public func prompt(sessionID: String, text: String) async throws -> PromptResult {
        try await prompt(sessionID: sessionID, blocks: PromptContent.blocks(text: text, attachments: []))
    }

    /// Where things stand with Stop at this moment. Take it on the thread
    /// that decides to send a message, at the moment it decides, and hand
    /// it to `prompt`: getting from there to here crosses threads, and a
    /// Stop pressed on the way would otherwise go out ahead of a message
    /// this client had not yet heard of.
    public func promptTicket() -> PromptTicket {
        stateLock.lock()
        defer { stateLock.unlock() }
        return PromptTicket(stops: stops)
    }

    /// Sends a message made of content blocks: text, images and file references.
    @discardableResult
    public func prompt(sessionID: String, blocks: [[String: Any]], ticket: PromptTicket? = nil) async throws -> PromptResult {
        let result = try await request(method: RPC.prompt, params: [
            "sessionId": sessionID,
            "prompt": blocks,
        ], timeout: nil, saysWhenUndelivered: true, ticket: ticket)
        // A turn that does not say how it ended has not ended in any way this
        // app can act on, and must not release the next queued message.
        guard let reason = result["stopReason"] as? String, !reason.isEmpty else {
            throw ACPError.malformed("Grok ended the turn without saying how.")
        }
        return PromptResult(
            stopReason: reason,
            // The size of the context after the turn. `usage` in the same object
            // sums every model call of the turn and would overstate it.
            contextTokens: (JSON.dictionary(result["_meta"])?["totalTokens"] as? Int) ?? 0,
            promptID: (JSON.dictionary(result["_meta"])?["promptId"] as? String) ?? ""
        )
    }

    /// Asks the agent to stop the turn in progress. The pending `prompt` call
    /// returns once the agent has wound down. Like every message to the agent
    /// this is queued and returns at once, so it is safe on the main thread
    /// even when the agent has stopped reading.
    public func cancel(sessionID: String) throws {
        // A message that has not yet been handed to the writer is called
        // off here, under the lock it is handed over with: it either went
        // before this, and is stopped by it, or does not go at all.
        submitLock.lock()
        defer { submitLock.unlock() }
        // A permission request still on screen is answered as cancelled, as the protocol requires.
        stateLock.lock()
        let pending = rawPermissionIDs
        rawPermissionIDs.removeAll()
        permissionWeights.removeAll()
        revokedPrompts.formUnion(unsentPrompts)
        stops += 1
        stateLock.unlock()
        for rawID in pending.values {
            try? send([
                "jsonrpc": "2.0",
                "id": rawID,
                "result": ["outcome": ["outcome": "cancelled"]],
            ])
        }
        try send([
            "jsonrpc": "2.0",
            "method": RPC.cancel,
            "params": ["sessionId": sessionID],
        ])
    }

    /// True while a permission request has been neither answered nor
    /// called off: the agent is still waiting on it.
    public func awaitsAnswer(to permission: PermissionRequest) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return rawPermissionIDs[permission.requestID] != nil
    }

    /// Answer a permission request that is already on screen. Nothing is written before this call.
    public func respond(to permission: PermissionRequest, allow: Bool) throws {
        guard let optionID = permission.optionID(allow: allow) else {
            // No rejection on offer: decline the way the protocol provides for.
            if !allow { return try dismiss(permission) }
            throw ACPError.malformed("permission request has no one-time approval")
        }
        try respond(to: permission, optionID: optionID)
    }

    /// Declines a permission request without choosing any of its options.
    public func dismiss(_ permission: PermissionRequest) throws {
        stateLock.lock()
        let rawID = rawPermissionIDs.removeValue(forKey: permission.requestID)
        permissionWeights[permission.requestID] = nil
        stateLock.unlock()
        guard let rawID else {
            throw ACPError.malformed("no pending permission \(permission.requestID)")
        }
        try send([
            "jsonrpc": "2.0",
            "id": rawID,
            "result": ["outcome": ["outcome": "cancelled"]],
        ])
    }

    /// Answer with one of the options the agent offered.
    public func respond(to permission: PermissionRequest, optionID: String) throws {
        guard permission.options.contains(where: { $0.optionId == optionID }) else {
            throw ACPError.malformed("permission request has no option \(optionID)")
        }
        stateLock.lock()
        let rawID = rawPermissionIDs.removeValue(forKey: permission.requestID)
        permissionWeights[permission.requestID] = nil
        stateLock.unlock()
        guard let rawID else {
            throw ACPError.malformed("no pending permission \(permission.requestID)")
        }
        try send([
            "jsonrpc": "2.0",
            "id": rawID,
            "result": [
                "outcome": [
                    "outcome": "selected",
                    "optionId": optionID,
                ],
            ],
        ])
    }

    /// The user's messages as Grok numbers them, oldest first.
    public func rewindPoints(sessionID: String, timeout: TimeInterval = 30) async throws -> [RewindPoint] {
        let result = try await request(method: RPC.rewindPoints, params: ["sessionId": sessionID], timeout: timeout)
        return RewindPoint.parse(result["rewind_points"] ?? result["rewindPoints"])
    }

    /// Cuts the conversation at one of the user's messages: that message and
    /// everything after it leave Grok's history. Files on disk are left alone.
    /// `force` is what makes Grok do it; without it the call only reports what would happen.
    ///
    /// A failure other than Grok's own refusal leaves it unknown whether the
    /// cut was made: the request may still be on its way, or carried out with
    /// the answer lost. The caller must then end this agent and read the
    /// history again rather than carry on.
    public func rewind(sessionID: String, promptIndex: Int, timeout: TimeInterval = 120) async throws -> RewindResult {
        let result = try await request(method: RPC.rewind, params: [
            "sessionId": sessionID,
            "targetPromptIndex": promptIndex,
            "mode": "conversation_only",
            "force": true,
        ], timeout: timeout)
        // An answer that does not say whether the cut was made is not an
        // answer: the caller must find out some other way.
        guard let success = result["success"] as? Bool else {
            throw ACPError.malformed("Grok's answer about going back could not be read.")
        }
        return RewindResult(
            success: success,
            promptText: (result["prompt_text"] as? String) ?? (result["promptText"] as? String) ?? "",
            failure: (result["error"] as? String) ?? ""
        )
    }

    /// `saysWhenUndelivered` makes a failure that is known to have come before
    /// any of the message was written arrive as `Undelivered`.
    private func request(
        method: String,
        params: [String: Any],
        timeout: TimeInterval?,
        saysWhenUndelivered: Bool = false,
        ticket: PromptTicket? = nil
    ) async throws -> [String: Any] {
        let id = allocateID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                stateLock.lock()
                guard let writer, process?.isRunning == true else {
                    stateLock.unlock()
                    continuation.resume(throwing: saysWhenUndelivered
                        ? Undelivered(reason: .notRunning) as Error
                        : ACPError.notRunning)
                    return
                }
                // Stop was pressed between the decision to send this and
                // now. The request to stop has gone, or is going, ahead of
                // it; it would run regardless if it followed.
                if let ticket, ticket.stops != stops {
                    stateLock.unlock()
                    continuation.resume(throwing: saysWhenUndelivered
                        ? Undelivered(reason: .notRunning) as Error
                        : CancellationError())
                    return
                }
                let waiter = Waiter(continuation: continuation, saysWhenUndelivered: saysWhenUndelivered)
                waiters[id] = waiter
                if method == RPC.prompt {
                    promptRequests.insert(id)
                    unsentPrompts.insert(id)
                }
                let generation = self.generation
                stateLock.unlock()
                // The deadline runs from now, not from when the message has been
                // written: an agent that has stopped reading would otherwise
                // never let it start.
                if let timeout {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                        self?.finish(id: id, result: .failure(ACPError.timeout))
                    }
                }
                #if DEBUG
                requestHook?()
                #endif
                // Given up before anything was handed to the writer. The
                // connection may have ended in the meantime and taken the
                // waiter off the list, leaving it to the writer to settle;
                // and the writer will never hear of it. So it is settled
                // here, directly: it can only ever be resumed once.
                if Task.isCancelled {
                    forget(id)
                    waiter.resume(.failure(CancellationError()))
                    return
                }
                do {
                    let data = try Self.frame([
                        "jsonrpc": "2.0",
                        "id": Int(id) ?? id,
                        "method": method,
                        "params": params,
                    ])
                    // Stop may have been pressed while the message was being
                    // put together, which takes a while for one with
                    // pictures in it. The request to stop has then already
                    // gone; a message that followed it would run regardless.
                    // So it does not go: none of it has been written.
                    submitLock.lock()
                    defer { submitLock.unlock() }
                    stateLock.lock()
                    unsentPrompts.remove(id)
                    let revoked = revokedPrompts.remove(id) != nil
                    stateLock.unlock()
                    if revoked {
                        forget(id)
                        waiter.resume(.failure(saysWhenUndelivered
                            ? Undelivered(reason: .notRunning) as Error
                            : CancellationError()))
                        return
                    }
                    writer.send(data) { [weak self] failure, started in
                        guard let failure else {
                            waiter.written()
                            return
                        }
                        let reason = (failure as? ACPError) ?? .notRunning
                        self?.forget(id)
                        waiter.notWritten(reason, started: started)
                        // Too much waiting to be written says nothing against
                        // the connection. Anything else does: the agent's
                        // input is shut, and nothing can be said to it again.
                        if reason != .stalled { self?.broken(generation, reason) }
                    }
                } catch {
                    forget(id)
                    waiter.resume(.failure(error))
                }
            }
        } onCancel: {
            finish(id: id, result: .failure(CancellationError()))
        }
    }

    /// Passes on a turn's id when it is not the one last passed on. Called
    /// on the reading queue only.
    private func notePrompt(_ id: String?, in sessionID: String?) {
        guard let id, !id.isEmpty, id != lastPromptID, let sessionID, !sessionID.isEmpty else { return }
        lastPromptID = id
        onPromptID?(id, sessionID)
    }

    private func forget(_ id: String) {
        stateLock.lock()
        waiters[id] = nil
        promptRequests.remove(id)
        unsentPrompts.remove(id)
        revokedPrompts.remove(id)
        stateLock.unlock()
    }

    private func bind(_ sessionID: String) {
        stateLock.lock()
        boundSession = sessionID
        stateLock.unlock()
    }

    /// Whose turn a piece under this id belongs to: true when the agent
    /// began the turn itself. Decided here, on the reading queue, in the
    /// order things arrive: an id first said while a message is waiting for
    /// its answer is that message's turn; one first said when no message is
    /// waiting was not asked for. The answer to a message is read on this
    /// queue too, so what follows it is judged after it, however long the
    /// caller takes to hear of the answer. What a turn was first taken for
    /// it stays: a turn the agent began itself does not become one that
    /// was asked for because a message is sent while it is still running.
    private func isOwnTurn(_ id: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if askedTurns.contains(id) { return false }
        if ownTurns.contains(id) { return true }
        guard promptRequests.isEmpty else {
            noteAsked(id)
            return false
        }
        ownTurns.append(id)
        if ownTurns.count > 400 { ownTurns.removeFirst(ownTurns.count - 400) }
        return true
    }

    /// Called with `stateLock` held.
    private func noteAsked(_ id: String) {
        guard !id.isEmpty, !askedTurns.contains(id) else { return }
        askedTurns.append(id)
        if askedTurns.count > 400 { askedTurns.removeFirst(askedTurns.count - 400) }
    }

    /// True when a notification is about the session this agent was given.
    /// An agent has no business speaking of another.
    private func concerns(_ sessionID: String?) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let boundSession, let sessionID, !sessionID.isEmpty else { return true }
        return sessionID == boundSession
    }

    private func allocateID() -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        nextID += 1
        return String(nextID)
    }

    /// One message as the agent reads it: a line of JSON. Built whole, so two
    /// messages can never be written into each other.
    private static func frame(_ object: [String: Any]) throws -> Data {
        var data = try JSON.data(object: object)
        data.append(0x0A)
        return data
    }

    /// Queues a message that expects no reply. Returns at once; the writing
    /// happens on the writer's own queue.
    private func send(_ object: [String: Any]) throws {
        let data = try Self.frame(object)
        stateLock.lock()
        let writer = self.writer
        let generation = self.generation
        stateLock.unlock()
        guard let writer else { throw ACPError.notRunning }
        writer.send(data) { [weak self] failure, _ in
            // An answer that could not be written leaves the agent waiting on
            // it for good: a permission card would be gone from the screen with
            // Grok never told what was chosen. The turn is failed where the
            // reader can see it, rather than left to hang.
            guard let failure else { return }
            self?.broken(generation, (failure as? ACPError) ?? .notRunning)
        }
    }

    private func handle(_ object: [String: Any]) {
        if let method = object["method"] as? String {
            if method == RPC.update {
                let params = JSON.dictionary(object["params"])
                guard var update = JSON.dictionary(params?["update"]) else { return }
                if (update["sessionUpdate"] as? String) == "available_commands_update" {
                    onCommands?(SlashCommand.parse(update["availableCommands"]))
                    return
                }
                // Grok puts the running context size beside the update, not inside it.
                if update["_meta"] == nil, let meta = params?["_meta"] { update["_meta"] = meta }
                // Loading a session replays its history, each piece marked as
                // a replay and still carrying the id of the turn it came
                // from (checked against grok 1.0.77). Those turns were run
                // before this process existed, by anybody.
                if (JSON.dictionary(update["_meta"])?["isReplay"] as? Bool) != true,
                   concerns(params?["sessionId"] as? String),
                   let id = JSON.dictionary(update["_meta"])?["promptId"] as? String, !id.isEmpty {
                    notePrompt(id, in: params?["sessionId"] as? String)
                    if isOwnTurn(id) { update[Self.ownTurnKey] = id }
                }
                onUpdate?(update)
                return
            }
            if method == RPC.grokUpdate || method == RPC.grokNotification {
                let params = JSON.dictionary(object["params"])
                guard var update = JSON.dictionary(params?["update"]) else { return }
                let kind = (update["sessionUpdate"] as? String) ?? ""
                let replayed = (JSON.dictionary(update["_meta"] ?? params?["_meta"])?["isReplay"] as? Bool) == true
                if !replayed, concerns(params?["sessionId"] as? String),
                   let id = (update["prompt_id"] as? String)
                    ?? (JSON.dictionary(update["_meta"] ?? params?["_meta"])?["promptId"] as? String), !id.isEmpty {
                    notePrompt(id, in: params?["sessionId"] as? String)
                    if isOwnTurn(id) { update[Self.ownTurnKey] = id }
                }
                if SessionNotice.kinds.contains(kind) {
                    onNotice?(update)
                } else if kind == "turn_completed", !replayed {
                    // The end of a turn, which the conversation needs in
                    // order to keep one turn's answer apart from the next's:
                    // Grok starts turns of its own, with no message from
                    // here between them.
                    onUpdate?(update)
                }
                return
            }
            if method == RPC.permission {
                // Leave the request unanswered until the user allows or denies it.
                guard let request = permissionRequest(from: object) else {
                    refuse(object, code: -32602, message: "Invalid params")
                    return
                }
                let weight = request.weight
                stateLock.lock()
                // Asked again under the id of a question that is still
                // waiting: there is nothing new to ask anyone, and nothing
                // to answer that the first answer will not.
                let repeated = rawPermissionIDs[request.requestID] != nil
                let room = !repeated && rawPermissionIDs.count < Self.permissionLimit
                    && permissionWeights.values.reduce(weight, +) <= Self.permissionByteLimit
                if room {
                    rawPermissionIDs[request.requestID] = object["id"] ?? request.requestID
                    permissionWeights[request.requestID] = weight
                }
                stateLock.unlock()
                if repeated { return }
                guard room else {
                    // More questions than anyone could be asked at once: an
                    // agent gone wrong. Each further one is turned down
                    // rather than kept, so that what waits here has a limit.
                    refuse(object, code: -32000, message: "Too many permission requests are waiting for an answer.")
                    return
                }
                onPermission?(request)
                return
            }
            // A request this client has no answer for still needs a reply, or
            // the agent waits on it for the rest of the turn.
            refuse(object, code: -32601, message: "Method not found")
            return
        }
        guard let id = JSON.idString(object["id"]) else { return }
        if let error = JSON.dictionary(object["error"]) {
            finish(id: id, result: .failure(Self.asksForSignIn(error)
                ? ACPError.signInNeeded
                : ACPError.remote(Self.explanation(of: error))))
            return
        }
        // A reply has a result, which may be null. One with neither a result
        // nor an error is not a success.
        guard let raw = object["result"] else {
            finish(id: id, result: .failure(ACPError.malformed("The agent sent a reply with no result.")))
            return
        }
        if let result = JSON.dictionary(raw) {
            finish(id: id, result: .success(result))
        } else if raw is NSNull {
            finish(id: id, result: .success([:]))
        } else {
            finish(id: id, result: .failure(ACPError.malformed("The agent sent a reply this app cannot read.")))
        }
    }

    /// Answers a request from the agent with an error. Notifications carry no
    /// id and get no reply.
    private func refuse(_ request: [String: Any], code: Int, message: String) {
        guard let id = request["id"], !(id is NSNull) else { return }
        try? send([
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": code, "message": message],
        ])
    }

    /// True for the error an agent gives when it will not go on until
    /// somebody has signed in. Grok 1.0.77 says "Authentication required"
    /// (code -32000) to `session/new` both when nobody has ever signed in
    /// and when the sign-in it has saved is refused; the same words come
    /// back from a turn whose sign-in ran out on the way.
    static func asksForSignIn(_ error: [String: Any]) -> Bool {
        var said = (error["message"] as? String) ?? ""
        if let data = error["data"] as? String { said += " " + data }
        if let data = JSON.dictionary(error["data"]) {
            said += " " + ((data["message"] as? String) ?? "") + " " + ((data["details"] as? String) ?? "")
        }
        return said.range(of: "authentication required", options: .caseInsensitive) != nil
            || said.range(of: "not signed in", options: .caseInsensitive) != nil
            || said.range(of: "not authenticated", options: .caseInsensitive) != nil
    }

    /// What an error from the agent says, in its fullest form. The short
    /// `message` is often just the protocol's name for the error ("Invalid
    /// params"); the reason a person can act on is in `data`.
    static func explanation(of error: [String: Any]) -> String {
        let short = ((error["message"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var detail = ""
        if let data = JSON.dictionary(error["data"]) {
            detail = (data["message"] as? String) ?? (data["details"] as? String) ?? (data["error"] as? String) ?? ""
        } else if let data = error["data"] as? String {
            detail = data
        }
        detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.isEmpty { return short.isEmpty ? "The agent reported an error without saying what went wrong." : short }
        return detail
    }

    private func permissionRequest(from object: [String: Any]) -> PermissionRequest? {
        guard let id = JSON.idString(object["id"]),
              let params = JSON.dictionary(object["params"]) else {
            return nil
        }
        let tool = JSON.dictionary(params["toolCall"]) ?? [:]
        let options = JSON.array(params["options"]).compactMap { entry -> PermissionOption? in
            guard let option = JSON.dictionary(entry),
                  let optionID = option["optionId"] as? String else {
                return nil
            }
            return PermissionOption(
                optionId: optionID,
                name: (option["name"] as? String) ?? optionID,
                kind: (option["kind"] as? String) ?? ""
            )
        }
        return PermissionRequest(
            requestID: id,
            sessionID: (params["sessionId"] as? String) ?? "",
            toolCallID: (tool["toolCallId"] as? String) ?? "",
            title: (tool["title"] as? String) ?? "Permission",
            input: JSON.string(tool["rawInput"]),
            options: options
        )
    }

    private func finish(id: String, result: Result<[String: Any], Error>) {
        stateLock.lock()
        let waiter = waiters.removeValue(forKey: id)
        unsentPrompts.remove(id)
        revokedPrompts.remove(id)
        if promptRequests.remove(id) != nil, case .success(let answer) = result,
           let turn = JSON.dictionary(answer["_meta"])?["promptId"] as? String {
            // The answer names the turn, whether or not it streamed anything.
            noteAsked(turn)
        }
        stateLock.unlock()
        waiter?.resume(result)
    }
}

public enum Product {
    public static let name = RPC.text("GDesk")
    public static let title = RPC.text("GDesk - client for Grok Build")
    public static let company = RPC.text("Mentat Research LLC")
}

public enum RPC {
    static let initialize = text("initialize")
    static let newSession = text("session/new")
    static let load = text("session/load")
    static let prompt = text("session/prompt")
    static let setConfig = text("session/set_config_option")
    static let update = text("session/update")
    static let grokUpdate = text("_x.ai/session/update")
    static let rewind = text("_x.ai/rewind/execute")
    static let rewindPoints = text("_x.ai/rewind/points")
    static let grokNotification = text("_x.ai/session_notification")
    static let permission = text("session/request_permission")
    static let cancel = text("session/cancel")
    static let authenticate = text("authenticate")
    static let authAddress = text("_x.ai/auth/get_url")
    static let authCancel = text("_x.ai/auth/cancel")

    /// StaticString keeps the bytes in the binary. Short String literals are
    /// stored inline and do not show up as a contiguous C string.
    public static func text(_ literal: StaticString) -> String {
        literal.withUTF8Buffer { String(decoding: $0, as: UTF8.self) }
    }
}

private final class Waiter {
    private let lock = NSLock()
    private var resumed = false
    /// The whole request has been handed to the agent's input.
    private var wasWritten = false
    /// Why the connection ended, when it did so before the writer had said
    /// what became of the request.
    private var ended: ACPError?
    private let saysWhenUndelivered: Bool
    private let continuation: CheckedContinuation<[String: Any], Error>

    init(continuation: CheckedContinuation<[String: Any], Error>, saysWhenUndelivered: Bool = false) {
        self.continuation = continuation
        self.saysWhenUndelivered = saysWhenUndelivered
    }

    /// The writer has written the whole request.
    func written() {
        lock.lock()
        wasWritten = true
        let ended = self.ended
        lock.unlock()
        // The connection ended while it was being written: the agent has it
        // all, and what it did with it is not known.
        if let ended { resume(.failure(ended)) }
    }

    /// The writer gave up on the request. `started` is false when none of it
    /// was written, which is the one case where it is certain the agent has
    /// nothing of it.
    func notWritten(_ failure: ACPError, started: Bool) {
        lock.lock()
        let reason = ended ?? failure
        lock.unlock()
        resume(.failure(saysWhenUndelivered && !started ? Undelivered(reason: reason) : reason))
    }

    /// The connection has gone. A request written in full fails now. One the
    /// writer has not finished with is left for the writer to settle, which
    /// it does as soon as it has been closed: only it knows whether any of
    /// the request left.
    func connectionEnded(_ error: ACPError) {
        lock.lock()
        if wasWritten {
            lock.unlock()
            resume(.failure(error))
            return
        }
        ended = error
        lock.unlock()
    }

    func resume(_ result: Result<[String: Any], Error>) {
        lock.lock()
        if resumed {
            lock.unlock()
            return
        }
        resumed = true
        lock.unlock()
        continuation.resume(with: result)
    }
}

/// Processes that have been asked to exit and have not yet been seen to go.
/// They are kept here, apart from any one client, because the client that
/// started one may be gone before it is: quitting has to be able to find
/// them all.
enum Departing {
    private static let lock = NSLock()
    private static var processes: [Process] = []

    /// Asks a process to exit and kills it if it is still there after
    /// `ACPClient.killAfter`.
    static func end(_ process: Process?) {
        guard let process, process.isRunning else { return }
        note(process)
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + ACPClient.killAfter) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Makes a process known as one that is to go, before it has been asked.
    static func note(_ process: Process) {
        lock.lock()
        processes.removeAll { !$0.isRunning }
        if !processes.contains(where: { $0 === process }) { processes.append(process) }
        lock.unlock()
    }

    /// The ones that are still running.
    static var all: [Process] {
        lock.lock()
        defer { lock.unlock() }
        processes.removeAll { !$0.isRunning }
        return processes
    }
}
