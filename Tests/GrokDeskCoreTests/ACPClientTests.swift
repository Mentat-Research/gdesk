import XCTest
@testable import GrokDeskCore

final class ACPClientTests: XCTestCase {
    func testInitializeDoesNotAdvertiseUnimplementedCapabilities() async throws {
        let (client, log) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let recorded = try String(contentsOf: log, encoding: .utf8)
        let capabilities = try initializeCapabilities(in: recorded)
        let fs = capabilities["fs"] as? [String: Any]
        XCTAssertEqual(fs?["readTextFile"] as? Bool, false)
        XCTAssertEqual(fs?["writeTextFile"] as? Bool, false)
        XCTAssertEqual(capabilities["terminal"] as? Bool, false)
        let info = try initializeClientInfo(in: recorded)
        XCTAssertEqual(info["name"] as? String, "GDesk")
    }

    func testGrokCommandIsAgentStdio() {
        let command = ACPCommand.grokAgentStdio(
            grokHome: URL(fileURLWithPath: "/tmp/grok-home"),
            environment: ["HOME": "/Users/nobody", "PATH": "/usr/bin"]
        )
        XCTAssertEqual(command.arguments, ["agent", "stdio"])
        XCTAssertEqual(command.environment["GROK_HOME"], "/tmp/grok-home")
    }

    func testPromptStreamsToolAndTextAndAllowPayload() async throws {
        let outcome = try await runPrompt(allow: true)
        XCTAssertEqual(outcome.optionID, "allow-once")
        XCTAssertEqual(outcome.assistantText, "Ship the GUI.")
        XCTAssertFalse(outcome.textBeforeReply.contains("Ship the GUI."))
        XCTAssertEqual(outcome.toolTitle, "run_terminal_command")
        XCTAssertTrue(outcome.toolInput.contains("\"command\":\"ls\"") || outcome.toolInput.contains("\"command\" : \"ls\""))
    }

    func testDenyIsThePayloadThePeerReceives() async throws {
        let outcome = try await runPrompt(allow: false)
        XCTAssertEqual(outcome.optionID, "reject-once")
        XCTAssertEqual(outcome.outcome, "selected")
        XCTAssertEqual(outcome.assistantText, "Permission denied.")
        XCTAssertFalse(outcome.textBeforeReply.contains("Permission denied."))
    }

    func testSetConfigOptionUpdatesModelEffortAndWindow() async throws {
        let (client, log) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let started = try await client.newSession(cwd: "/tmp")
        XCTAssertEqual(started.options.first { $0.id == "model" }?.currentValue, "grok-4.7")
        XCTAssertEqual(started.options.first { $0.id == "reasoning_effort" }?.currentValue, "high")
        XCTAssertEqual(started.options.first { $0.id == "context_window" }?.currentValue, "256000")
        let updated = try await client.setConfigOption(
            sessionID: started.sessionID,
            configID: "context_window",
            value: "500000"
        )
        XCTAssertEqual(updated.first { $0.id == "context_window" }?.currentValue, "500000")
        let recorded = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(recorded.contains("session/set_config_option"))
        // The value goes as a plain string, the only form Grok accepts.
        XCTAssertTrue(recorded.contains("\"value\": \"500000\""), recorded)
        XCTAssertFalse(recorded.contains("\"value\": {"), recorded)
        XCTAssertTrue(recorded.contains("500000"))
    }

    func testLoadSessionReplaysSavedText() async throws {
        let (client, log) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let loaded = expectation(description: "loaded text")
        client.onUpdate = { update in
            if (update["sessionUpdate"] as? String) == "agent_message_chunk" {
                let content = update["content"] as? [String: Any]
                if content?["text"] as? String == "restored line" {
                    loaded.fulfill()
                }
            }
        }
        try await client.loadSession(id: "sess-keep", cwd: "/tmp")
        await fulfillment(of: [loaded], timeout: 5)
        let recorded = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(recorded.contains("session/load"))
        XCTAssertTrue(recorded.contains("sess-keep"))
    }

    func testAllowMeansThisOneCallEvenWhenAStandingApprovalIsListedFirst() throws {
        // The order real Grok sends.
        let request = PermissionRequest(
            requestID: "0", sessionID: "s", toolCallID: "t", title: "Write `/tmp/a.txt`", input: "{}",
            options: [
                PermissionOption(optionId: "allow-edits-session", name: "Yes, allow all edits during this session", kind: "allow_always"),
                PermissionOption(optionId: "allow-once", name: "Yes", kind: "allow_once"),
                PermissionOption(optionId: "reject-once", name: "No, and tell Grok what to do differently", kind: "reject_once"),
            ]
        )
        XCTAssertEqual(request.optionID(allow: true), "allow-once")
        XCTAssertEqual(request.optionID(allow: false), "reject-once")
        XCTAssertEqual(request.options.map(\.isStanding), [true, false, false])
        XCTAssertEqual(request.options.map(\.allows), [true, true, false])

        // A standing approval is never what one key press means, and with no
        // rejection on offer Escape must not land on an approval.
        let approvalsOnly = PermissionRequest(
            requestID: "1", sessionID: "s", toolCallID: "t", title: "x", input: "{}",
            options: [
                PermissionOption(optionId: "once", name: "Yes", kind: "allow_once"),
                PermissionOption(optionId: "always", name: "Always", kind: "allow_always"),
            ]
        )
        XCTAssertEqual(approvalsOnly.optionID(allow: true), "once")
        XCTAssertNil(approvalsOnly.optionID(allow: false))
        let standingOnly = PermissionRequest(
            requestID: "1", sessionID: "s", toolCallID: "t", title: "x", input: "{}",
            options: [PermissionOption(optionId: "always", name: "Always", kind: "allow_always")]
        )
        XCTAssertNil(standingOnly.optionID(allow: true))
        // Kinds this app has never seen are not guessed at either.
        let unfamiliar = PermissionRequest(
            requestID: "1", sessionID: "s", toolCallID: "t", title: "x", input: "{}",
            options: [
                PermissionOption(optionId: "a", name: "Proceed", kind: "proceed"),
                PermissionOption(optionId: "b", name: "Halt", kind: "halt"),
            ]
        )
        XCTAssertNil(unfamiliar.optionID(allow: true))
        XCTAssertNil(unfamiliar.optionID(allow: false))
    }

    func testAnsweringWithAChosenOptionSendsThatOption() async throws {
        let (client, log) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let sessionID = try await client.newSession(cwd: "/tmp").sessionID
        let permissionArrived = expectation(description: "permission")
        let lock = NSLock()
        var pending: PermissionRequest?
        client.onPermission = { request in
            lock.lock(); pending = request; lock.unlock()
            permissionArrived.fulfill()
        }
        let prompt = Task { try await client.prompt(sessionID: sessionID, text: "hello") }
        await fulfillment(of: [permissionArrived], timeout: 5)
        lock.lock(); let request = try XCTUnwrap(pending); lock.unlock()
        XCTAssertEqual(request.options.count, 3)

        XCTAssertThrowsError(try client.respond(to: request, optionID: "not-offered"))
        try client.respond(to: request, optionID: "allow-edits-session")
        try await prompt.value
        XCTAssertEqual(try permissionDecision(in: log).optionID, "allow-edits-session")
    }

    func testGroksOwnNotificationsArriveAsNotices() async throws {
        let (client, _) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let notices = Box<[[String: Any]]>([])
        let updates = Box<Int>(0)
        client.onNotice = { notice in notices.mutate { $0.append(notice) } }
        // Grok echoes each message back, and says when each turn has ended;
        // anything else would be a reply.
        let ends = Box<Int>(0)
        client.onUpdate = { update in
            switch update["sessionUpdate"] as? String {
            case "user_message_chunk": break
            case "turn_completed": ends.mutate { $0 += 1 }
            default: updates.mutate { $0 += 1 }
            }
        }

        // /compact reports only through a notification, and the turn still ends.
        let compacted = try await client.prompt(
            sessionID: session.sessionID,
            blocks: PromptContent.blocks(text: "/compact", attachments: [])
        )
        XCTAssertEqual(compacted.stopReason, "end_turn")
        XCTAssertEqual(compacted.contextTokens, 0)
        XCTAssertEqual(notices.value.count, 1)
        XCTAssertEqual(notices.value.first?["sessionUpdate"] as? String, "auto_compact_completed")
        XCTAssertEqual(notices.value.first?["tokens_after"] as? Int, 9000)

        // /context sends nothing at all.
        _ = try await client.prompt(
            sessionID: session.sessionID,
            blocks: PromptContent.blocks(text: "/context", attachments: [])
        )
        XCTAssertEqual(notices.value.count, 1)
        XCTAssertEqual(updates.value, 0)
        // The end of each turn is passed on, so that the conversation can
        // keep one turn's answer apart from the next's.
        XCTAssertEqual(ends.value, 2)
    }

    func testRewindCutsAtAPromptAndHandsItsTextBack() async throws {
        let (client, log) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        // Two turns that end at once, so there are two prompts to go back over.
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer first")
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer second")
        let before = try await client.rewindPoints(sessionID: session.sessionID)
        XCTAssertEqual(before, [
            RewindPoint(index: 0, preview: "quick answer first"),
            RewindPoint(index: 1, preview: "quick answer second"),
        ])

        let result = try await client.rewind(sessionID: session.sessionID, promptIndex: 1)
        XCTAssertTrue(result.success)
        XCTAssertEqual(result.promptText, "quick answer second")
        let sent = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(sent.contains("\"force\": true"), "Grok only rewinds when told to force it")
        XCTAssertTrue(sent.contains("\"mode\": \"conversation_only\""), "files on disk must be left alone")

        // The next message takes the number of the one that was cut.
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer reworded")
        let after = try await client.rewindPoints(sessionID: session.sessionID)
        XCTAssertEqual(after.map(\.index), [0, 1])
        XCTAssertEqual(after.last?.preview, "quick answer reworded")

        do {
            _ = try await client.rewind(sessionID: session.sessionID, promptIndex: 7)
            XCTFail("a prompt that does not exist cannot be rewound to")
        } catch {}
    }

    func testAnErrorIsReportedWithTheAgentsOwnExplanation() {
        // What Grok sends when a session's folder has been moved or deleted.
        XCTAssertEqual(
            ACPClient.explanation(of: [
                "code": -32602,
                "message": "Invalid params",
                "data": [
                    "kind": "session_folder_removed",
                    "message": "This session's folder no longer exists, so nothing ran.",
                    "path": "/tmp/gone",
                ],
            ]),
            "This session's folder no longer exists, so nothing ran."
        )
        XCTAssertEqual(ACPClient.explanation(of: ["message": "Invalid params", "data": "bad model id"]), "bad model id")
        XCTAssertEqual(ACPClient.explanation(of: ["message": "Invalid params"]), "Invalid params")
        XCTAssertEqual(ACPClient.explanation(of: ["message": "Method not found", "data": ["kind": "x"]]), "Method not found")
        XCTAssertFalse(ACPClient.explanation(of: [:]).isEmpty)
    }

    func testARefusedPromptCarriesTheReasonToTheCaller() async throws {
        let (client, _) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        // The stand-in refuses a prompt for a folder that is not there, as Grok does.
        let session = try await client.newSession(cwd: "/definitely/not/a/folder-\(UUID().uuidString)")
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: "hello")
            XCTFail("a prompt for a missing folder must be refused")
        } catch let error as ACPError {
            guard case .remote(let message) = error else { return XCTFail("unexpected error \(error)") }
            XCTAssertTrue(message.contains("folder no longer exists"), message)
            XCTAssertFalse(message.contains("Invalid params"))
        }
    }

    func testARequestTheClientDoesNotKnowIsAnsweredNotIgnored() async throws {
        let (client, log) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let said = Box<String>("")
        client.onUpdate = { update in
            if (update["sessionUpdate"] as? String) == "agent_message_chunk",
               let text = (update["content"] as? [String: Any])?["text"] as? String {
                said.mutate { $0 += text }
            }
        }
        // The stand-in asks something this client has no answer for and only
        // finishes the turn once it hears back.
        let result = try await client.prompt(sessionID: session.sessionID, text: "unknown request")
        XCTAssertEqual(result.stopReason, "end_turn")
        XCTAssertEqual(said.value, "The client answered -32601.")
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("Method not found"))
    }

    func testAReplyWithNoResultIsAFailureNotAnEndedTurn() async throws {
        let (client, _) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: "bad reply")
            XCTFail("a reply with no result must not count as the turn ending")
        } catch let error as ACPError {
            guard case .malformed = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testTwoPermissionRequestsAtOnceAreBothAnswered() async throws {
        let (client, _) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let requests = Box<[PermissionRequest]>([])
        let both = expectation(description: "two requests")
        client.onPermission = { request in
            requests.mutate { $0.append(request) }
            if requests.value.count == 2 { both.fulfill() }
        }
        async let turn = client.prompt(sessionID: session.sessionID, text: "two permissions")
        await fulfillment(of: [both], timeout: 5)
        XCTAssertEqual(Set(requests.value.map(\.requestID)).count, 2)
        // Answer the later one first: each answer must reach its own request.
        try client.respond(to: requests.value[1], allow: true)
        try client.respond(to: requests.value[0], allow: true)
        let result = try await turn
        XCTAssertEqual(result.stopReason, "end_turn")
    }

    func testDecliningWithNoRejectionOnOfferCancelsRatherThanApproves() async throws {
        let (client, log) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let asked = expectation(description: "permission")
        let request = Box<PermissionRequest?>(nil)
        client.onPermission = { value in
            request.mutate { $0 = value }
            asked.fulfill()
        }
        async let turn = client.prompt(sessionID: session.sessionID, text: "no reject")
        await fulfillment(of: [asked], timeout: 5)
        let pending = try XCTUnwrap(request.value)
        XCTAssertEqual(pending.options.map(\.kind), ["allow_always", "allow_once"])
        XCTAssertNil(pending.optionID(allow: false))
        try client.respond(to: pending, allow: false)
        try client.cancel(sessionID: session.sessionID)
        let result = try await turn
        XCTAssertTrue(result.wasCancelled)
        let sent = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(sent.contains("\"outcome\": \"cancelled\""))
        XCTAssertFalse(sent.contains("\"optionId\": \"allow-edits-session\""), "Escape must never pick an approval")
        XCTAssertFalse(sent.contains("\"optionId\": \"allow-once\""))
    }

    func testCancelEndsTheTurnAndClearsThePermissionRequest() async throws {
        let (client, log) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let sessionID = try await client.newSession(cwd: "/tmp").sessionID
        let permissionArrived = expectation(description: "permission")
        client.onPermission = { _ in permissionArrived.fulfill() }
        let prompt = Task { try await client.prompt(sessionID: sessionID, text: "hello") }
        await fulfillment(of: [permissionArrived], timeout: 5)

        try client.cancel(sessionID: sessionID)
        try await prompt.value

        let recorded = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(recorded.contains("\"cancelled\": \"sess-peer\""), recorded)
        XCTAssertTrue(recorded.contains("\"outcome\": \"cancelled\""), recorded)
    }

    func testAgentThatWritesALotToStderrIsNotStalled() async throws {
        // More than a pipe holds. If stderr were not drained the agent would
        // block before it ever read the request.
        let script = """
        import sys, json
        sys.stderr.write("x" * 400000); sys.stderr.flush()
        for line in sys.stdin:
            print(json.dumps({"jsonrpc": "2.0", "id": json.loads(line)["id"], "result": {"protocolVersion": 1}}), flush=True)
        """
        let client = ACPClient()
        try client.start(ACPCommand(executable: "/usr/bin/env", arguments: ["python3", "-c", script]))
        defer { client.stop() }
        _ = try await client.initialize(timeout: 10)
        XCTAssertTrue(client.lastErrorOutput.hasSuffix("xxxx"))
        XCTAssertLessThanOrEqual(client.lastErrorOutput.utf8.count, 4096)
    }

    func testHandshakeTimesOutWhenTheAgentSaysNothing() async throws {
        let client = ACPClient()
        try client.start(ACPCommand(executable: "/bin/sleep", arguments: ["30"]))
        defer { client.stop() }
        do {
            _ = try await client.initialize(timeout: 0.3)
            XCTFail("expected a timeout")
        } catch let error as ACPError {
            XCTAssertEqual(error, .timeout)
        }
        XCTAssertTrue(client.isRunning)
    }

    func testDeadAgentReportsNotRunning() async throws {
        let client = ACPClient()
        try client.start(ACPCommand(executable: "/usr/bin/false", arguments: []))
        defer { client.stop() }
        do {
            _ = try await client.initialize(timeout: 5)
            XCTFail("expected a failure")
        } catch let error as ACPError {
            XCTAssertEqual(error, .notRunning)
        }
    }

    private struct PromptOutcome {
        var optionID: String
        var outcome: String
        var assistantText: String
        var textBeforeReply: String
        var toolTitle: String
        var toolInput: String
    }

    private func runPrompt(allow: Bool) async throws -> PromptOutcome {
        let (client, log) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let sessionID = try await client.newSession(cwd: "/tmp").sessionID
        XCTAssertEqual(sessionID, "sess-peer")

        let permissionArrived = expectation(description: "permission")
        let turnFinished = expectation(description: "turn")
        let lock = NSLock()
        var transcript = Transcript()
        var pending: PermissionRequest?
        var sawFinalText = false
        client.onUpdate = { update in
            lock.lock()
            transcript.apply(update: update)
            let assistant = transcript.assistantText
            lock.unlock()
            if assistant.contains("Ship the GUI.") || assistant.contains("Permission denied.") {
                if !sawFinalText {
                    sawFinalText = true
                    turnFinished.fulfill()
                }
            }
        }
        client.onPermission = { request in
            lock.lock()
            pending = request
            lock.unlock()
            permissionArrived.fulfill()
        }

        let prompt = Task { try await client.prompt(sessionID: sessionID, text: "hello") }
        await fulfillment(of: [permissionArrived], timeout: 5)

        lock.lock()
        let before = transcript
        let request = pending
        lock.unlock()
        let earlyLog = try String(contentsOf: log, encoding: .utf8)
        XCTAssertNotNil(request)
        XCTAssertFalse(earlyLog.contains("permission_result"))
        try client.respond(to: request!, allow: allow)

        await fulfillment(of: [turnFinished], timeout: 5)
        try await prompt.value

        lock.lock()
        let after = transcript
        lock.unlock()
        let decision = try permissionDecision(in: log)
        return PromptOutcome(
            optionID: decision.optionID,
            outcome: decision.outcome,
            assistantText: after.assistantText,
            textBeforeReply: before.assistantText,
            toolTitle: before.tools.first?.title ?? "",
            toolInput: before.tools.first?.input ?? ""
        )
    }

    private func initializeClientInfo(in recorded: String) throws -> [String: Any] {
        for line in recorded.split(whereSeparator: \.isNewline) {
            guard let object = JSON.object(line: String(line)),
                  let received = object["received"] as? [String: Any],
                  received["method"] as? String == "initialize",
                  let params = received["params"] as? [String: Any],
                  let info = params["clientInfo"] as? [String: Any] else {
                continue
            }
            return info
        }
        XCTFail("peer log has no initialize clientInfo: \(recorded)")
        return [:]
    }

    private func initializeCapabilities(in recorded: String) throws -> [String: Any] {
        for line in recorded.split(whereSeparator: \.isNewline) {
            guard let object = JSON.object(line: String(line)),
                  let received = object["received"] as? [String: Any],
                  received["method"] as? String == "initialize",
                  let params = received["params"] as? [String: Any],
                  let capabilities = params["clientCapabilities"] as? [String: Any] else {
                continue
            }
            return capabilities
        }
        XCTFail("peer log has no initialize payload: \(recorded)")
        return [:]
    }

    private func permissionDecision(in log: URL) throws -> (outcome: String, optionID: String) {
        let text = try String(contentsOf: log, encoding: .utf8)
        for line in text.split(whereSeparator: \.isNewline) {
            guard let object = JSON.object(line: String(line)),
                  let result = object["permission_result"] as? [String: Any],
                  let outcome = result["outcome"] as? [String: Any],
                  let kind = outcome["outcome"] as? String,
                  let optionID = outcome["optionId"] as? String else {
                continue
            }
            return (kind, optionID)
        }
        XCTFail("peer log has no permission result: \(text)")
        return ("", "")
    }

    private func startPeer(
        environment: [String: String] = [:],
        configure: (ACPClient) -> Void = { _ in }
    ) throws -> (ACPClient, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-desk-acp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("peer.log")
        FileManager.default.createFile(atPath: log.path, contents: Data())
        let peer = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("acp_peer.py")
        let client = ACPClient()
        configure(client)
        try client.start(ACPCommand(
            executable: "/usr/bin/env",
            arguments: ["python3", peer.path, log.path],
            environment: environment
        ))
        return (client, log)
    }

    /// True once no process has this id any more.
    private func isGone(_ pid: Int32) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }

    private func waitUntil(_ limit: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }
}

/// What happens when the agent misbehaves: hangs, dies oddly, or floods.
final class TransportTests: XCTestCase {
    private func startPeer(
        environment: [String: String] = [:],
        configure: (ACPClient) -> Void = { _ in }
    ) throws -> ACPClient {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-desk-acp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("peer.log")
        FileManager.default.createFile(atPath: log.path, contents: Data())
        let peer = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("acp_peer.py")
        let client = ACPClient()
        configure(client)
        try client.start(ACPCommand(
            executable: "/usr/bin/env",
            arguments: ["python3", peer.path, log.path],
            environment: environment
        ))
        return client
    }

    private func isGone(_ pid: Int32) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }

    private func waitUntil(_ limit: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    private func seconds(_ work: () throws -> Void) rethrows -> TimeInterval {
        let began = Date()
        try work()
        return Date().timeIntervalSince(began)
    }

    func testAnAgentThatHasStoppedReadingHoldsNobodyUp() async throws {
        let client = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let pid = try XCTUnwrap(client.processID)

        // The agent takes this message and then never reads another byte.
        let first = Task { try await client.prompt(sessionID: session.sessionID, text: "stop reading") }
        try await Task.sleep(nanoseconds: 400_000_000)
        // Far more than a pipe holds: writing this can never finish.
        let large = Task {
            try await client.prompt(sessionID: session.sessionID, text: String(repeating: "x", count: 3_000_000))
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        // Stop is asked for on whatever thread the app is on. It must come straight back.
        let asking = try seconds { try client.cancel(sessionID: session.sessionID) }
        XCTAssertLessThan(asking, 0.2, "asking the agent to stop waited on the pipe")

        // A deadline runs from when the request is made, though its bytes are stuck in the queue.
        let began = Date()
        do {
            _ = try await client.initialize(timeout: 0.5)
            XCTFail("a hung agent cannot have answered")
        } catch let error as ACPError {
            XCTAssertEqual(error, .timeout)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)

        // Ending the agent comes straight back too, and frees everything waiting on it.
        let ending = seconds { client.stop() }
        XCTAssertLessThan(ending, 0.2, "stopping waited on the pipe")
        do {
            _ = try await first.value
            XCTFail("nothing can have been answered")
        } catch let error as ACPError {
            // The agent took this one; what became of it is not known.
            XCTAssertEqual(error, .notRunning)
        }
        do {
            _ = try await large.value
            XCTFail("nothing can have been answered")
        } catch let error as ACPError {
            // Part of this one had been written. The agent cannot have had
            // all of it, but only "none of it left" is claimed as undelivered.
            XCTAssertEqual(error, .notRunning)
        }
        XCTAssertFalse(client.isRunning)
        let gone = await waitUntil(4) { self.isGone(pid) }
        XCTAssertTrue(gone, "the hung agent was left running")
    }

    func testAnAgentThatWillNotExitWhenAskedIsKilled() async throws {
        let client = try startPeer(environment: ["ACP_PEER_IGNORE_TERM": "1"])
        _ = try await client.initialize()
        let pid = try XCTUnwrap(client.processID)
        client.stop()
        // Asking nicely does nothing here. It must be gone soon after all the same.
        let gone = await waitUntil(ACPClient.killAfter + 3) { self.isGone(pid) }
        XCTAssertTrue(gone, "an agent that ignores the request to exit was left running")
    }

    func testAnAgentThatDiesWhileSomethingHoldsItsOutputOpenIsNoticed() async throws {
        let client = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        // The agent exits, but a process it started keeps the pipe open, so the
        // output never ends. The turn has no time limit; it must not wait on that.
        let began = Date()
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: "die leaving child")
            XCTFail("the agent is gone")
        } catch let error as ACPError {
            XCTAssertEqual(error, .notRunning)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), ACPClient.outputGrace + 4)
    }

    func testAMessageTooLongToReadEndsTheAgentRatherThanFillingMemory() async throws {
        let client = try startPeer(configure: { $0.frameLimit = 1_000_000 })
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let pid = try XCTUnwrap(client.processID)
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: "endless line")
            XCTFail("an endless message cannot be a reply")
        } catch let error as ACPError {
            guard case .malformed(let message) = error else { return XCTFail("unexpected error \(error)") }
            XCTAssertTrue(message.contains("too long"), message)
        }
        XCTAssertFalse(client.isRunning)
        let gone = await waitUntil(4) { self.isGone(pid) }
        XCTAssertTrue(gone)
    }

    func testCancellingTheTaskEndsTheRequest() async throws {
        let client = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let turn = Task { try await client.prompt(sessionID: session.sessionID, text: "stop reading") }
        try await Task.sleep(nanoseconds: 300_000_000)
        turn.cancel()
        let began = Date()
        do {
            _ = try await turn.value
            XCTFail("the request was cancelled")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 1)
        XCTAssertTrue(client.isRunning, "cancelling one request must not end the agent")
    }

    func testTheWriterRefusesMoreOnceTooMuchIsWaiting() throws {
        let pipe = Pipe()
        // Nobody reads this pipe, so the first message stays in the queue.
        let writer = PipeWriter(pipe.fileHandleForWriting, limit: 1_000_000)
        let outcomes = Box<[String]>([])
        let all = expectation(description: "both answered")
        all.expectedFulfillmentCount = 2
        func note(_ name: String) -> @Sendable (Error?, Bool) -> Void {
            { failure, _ in
                outcomes.mutate { $0.append("\(name): \(failure.map { "\($0)" } ?? "written")") }
                all.fulfill()
            }
        }
        writer.send(Data(repeating: 0x78, count: 600_000), done: note("first"))
        let asking = seconds { writer.send(Data(repeating: 0x78, count: 600_000), done: note("second")) }
        XCTAssertLessThan(asking, 0.1)
        // The second is refused at once, with a reason. Closing frees the first.
        writer.close()
        wait(for: [all], timeout: 2)
        XCTAssertTrue(outcomes.value.contains { $0.hasPrefix("second:") && $0.contains("stopped taking input") }, "\(outcomes.value)")
        XCTAssertTrue(outcomes.value.contains { $0.hasPrefix("first:") && $0.contains("not running") }, "\(outcomes.value)")
        _ = pipe.fileHandleForReading
    }

    func testLinesArePutBackTogetherFromPieces() {
        func feed(_ buffer: inout LineBuffer, _ text: String) -> [String]? {
            Array(text.utf8).withUnsafeBytes { bytes in
                buffer.take(bytes)?.map { String(decoding: $0, as: UTF8.self) }
            }
        }
        var buffer = LineBuffer(limit: 1000)
        XCTAssertEqual(feed(&buffer, "{\"a\":"), [])
        XCTAssertEqual(feed(&buffer, "1}\n{\"b\":2}\n\n{\"c\""), ["{\"a\":1}", "{\"b\":2}"])
        XCTAssertEqual(feed(&buffer, ":3}"), [])
        XCTAssertEqual(feed(&buffer, "\n"), ["{\"c\":3}"])
        // A line past the limit with no end is reported, not kept growing.
        XCTAssertEqual(feed(&buffer, String(repeating: "x", count: 600)), [])
        XCTAssertNil(feed(&buffer, String(repeating: "x", count: 600)))
        // A long line that does end is fine however many pieces it came in.
        var roomy = LineBuffer(limit: 100_000)
        for _ in 0..<50 { XCTAssertEqual(feed(&roomy, String(repeating: "y", count: 1000)), []) }
        XCTAssertEqual(feed(&roomy, "\nz\n")?.map(\.count), [50_000, 1])
    }
}

/// A value shared between the test and the client's callback queue.
final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func mutate(_ change: (inout Value) -> Void) {
        lock.lock()
        change(&stored)
        lock.unlock()
    }
}
