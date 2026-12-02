import XCTest
@testable import GrokDeskCore

/// What the fourth review found in the core, and what asking real Grok
/// turned up while those were being fixed.
final class RoundFourTests: XCTestCase {
    private func startPeer(environment: [String: String] = [:]) throws -> ACPClient {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-desk-acp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("peer.log")
        FileManager.default.createFile(atPath: log.path, contents: Data())
        let peer = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("acp_peer.py")
        let client = ACPClient()
        try client.start(ACPCommand(
            executable: "/usr/bin/env", arguments: ["python3", peer.path, log.path], environment: environment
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

    // A connection is given up on one thread while the app quits on
    // another. Between the process ceasing to be the client's and its being
    // asked to exit, quitting used to find it nowhere: not the client's
    // process any more, and not yet on the list of those told to go.
    func testQuittingFindsAProcessThatIsBeingGivenUpAtThatVeryMoment() async throws {
        let client = try startPeer(environment: ["ACP_PEER_IGNORE_TERM": "1"])
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let pid = try XCTUnwrap(client.processID)
        // Hung, and deaf to the request to exit: only a kill ends it.
        let hung = Task { try? await client.prompt(sessionID: session.sessionID, text: "stop reading") }
        try await Task.sleep(nanoseconds: 300_000_000)

        let entered = Box<Bool>(false)
        let release = DispatchSemaphore(value: 0)
        let armed = Box<Bool>(true)
        client.retireHook = {
            var first = false
            armed.mutate { first = $0; $0 = false }
            guard first else { return }
            entered.mutate { $0 = true }
            release.wait()
        }
        // Given up here, and held in the middle of it.
        let retiring = Task.detached { client.stop() }
        let held = await waitUntil(3) { entered.value }
        XCTAssertTrue(held)
        XCTAssertFalse(client.isRunning, "no longer the client's process")
        XCTAssertFalse(isGone(pid), "and not yet asked to exit")

        await Task.detached { ACPClient.stopAll([client], within: 0.5) }.value
        let gone = await waitUntil(0.5) { self.isGone(pid) }
        XCTAssertTrue(gone, "a process being given up as the app quit outlived the quit")
        release.signal()
        await retiring.value
        _ = await hung.value
    }

    // The connection ends just after a request has begun to wait for its
    // answer, and the request is cancelled before it reaches the writer.
    // The ending left it for the writer to settle; the writer never heard
    // of it; and nothing else was left that could.
    func testARequestGivenUpBeforeItIsWrittenStillComesBack() async throws {
        let client = try startPeer()
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let armed = Box<Bool>(false)
        client.requestHook = {
            var now = false
            armed.mutate { now = $0; $0 = false }
            guard now else { return }
            client.stop()
            withUnsafeCurrentTask { $0?.cancel() }
        }
        armed.mutate { $0 = true }
        let done = expectation(description: "the request came back")
        let outcome = Box<String>("")
        Task {
            do {
                _ = try await client.rewindPoints(sessionID: session.sessionID)
                outcome.mutate { $0 = "answered" }
            } catch {
                outcome.mutate { $0 = "failed" }
            }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(outcome.value, "failed")
        XCTAssertFalse(armed.value, "the connection was ended in that moment, as intended")
    }

    func testASettingIsTakenOnlyWhenGrokSaysItIsNowWhatWasAskedFor() async throws {
        let client = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let options = try await client.setConfigOption(sessionID: session.sessionID, configID: "model", value: "grok-4.6")
        XCTAssertEqual(options.first { $0.id == "model" }?.currentValue, "grok-4.6")
    }

    // An answer with no error that does not show the setting at all: whether
    // the change was made is not known, and that is what has to be said.
    func testAnAnswerThatDoesNotSayWhatTheSettingIsNowIsNotAConfirmation() async throws {
        let client = try startPeer(environment: ["ACP_PEER_CONFIG_EMPTY": "1"])
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        do {
            _ = try await client.setConfigOption(sessionID: session.sessionID, configID: "model", value: "grok-4.6")
            XCTFail("nothing in the answer says the model changed")
        } catch let error as ACPError {
            guard case .malformed = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    // An answer with no error that shows the setting as it was: Grok did
    // not take the change, and says what it kept.
    func testAnAnswerShowingTheOldValueIsARefusal() async throws {
        let client = try startPeer(environment: ["ACP_PEER_CONFIG_KEEPS": "1"])
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        do {
            _ = try await client.setConfigOption(sessionID: session.sessionID, configID: "reasoning_effort", value: "low")
            XCTFail("the answer shows the effort unchanged")
        } catch let error as SettingNotTaken {
            XCTAssertEqual(error.wanted, "low")
            XCTAssertEqual(error.stated, "high")
            XCTAssertEqual(error.options.first { $0.id == "reasoning_effort" }?.currentValue, "high")
        }
    }

    // Found by asking real Grok (1.0.77): a command Grok handles itself is
    // not a message that can be gone back to, and is written to the history
    // a moment after it is answered, without a number. The stand-in does
    // the same, so the app is tested against what Grok really does.
    func testTheStandInRecordsACommandOfItsOwnAsGrokDoes() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let client = try startPeer(environment: [
            "ACP_PEER_WRITE_HISTORY": "1", "GROK_HOME": home.path, "ACP_PEER_MARKER_DELAY": "0.4",
        ])
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer one")
        let file = home.appendingPathComponent("sessions/%2Ftmp/\(session.sessionID)/updates.jsonl")
        let size = try XCTUnwrap(FileStamp(of: file)).size
        _ = try await client.prompt(sessionID: session.sessionID, text: "/context")
        // Answered, and not yet written down.
        XCTAssertTrue(SessionStore.growth(of: file, since: size).isQuiet)
        let points = try await client.rewindPoints(sessionID: session.sessionID)
        XCTAssertEqual(points.map(\.index), [0], "a command of Grok's own is not a message to go back to")
        let arrived = await waitUntil(3) { !SessionStore.growth(of: file, since: size).isQuiet }
        XCTAssertTrue(arrived)
        let recorded = SessionStore.growth(of: file, since: size).questions
        XCTAssertEqual(recorded.map(\.words), ["/context"])
        XCTAssertEqual(recorded.map(\.number), [nil])
    }

    // Found by asking real Grok (1.0.77): loading a session replays its
    // history, each piece marked `isReplay` and still carrying the id of the
    // turn it came from. A turn that is replayed was run before this process
    // existed, by anybody, and its id must not pass for one this process ran.
    func testATurnThatIsReplayedOnLoadingIsNotOneThisProcessRan() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = ["ACP_PEER_WRITE_HISTORY": "1", "GROK_HOME": home.path, "ACP_PEER_REPLAY": "1"]
        let first = try startPeer(environment: environment)
        _ = try await first.initialize()
        let session = try await first.newSession(cwd: "/tmp")
        let said = Box<[String]>([])
        first.onPromptID = { id, _ in said.mutate { $0.append(id) } }
        let turn = try await first.prompt(sessionID: session.sessionID, text: "quick answer one")
        XCTAssertFalse(turn.promptID.isEmpty)
        XCTAssertEqual(said.value, [turn.promptID], "said once, as the turn streamed")
        await first.stopAndWait()

        let second = try startPeer(environment: environment)
        defer { second.stop() }
        let replayed = Box<[String]>([])
        let pieces = Box<Int>(0)
        second.onPromptID = { id, _ in replayed.mutate { $0.append(id) } }
        second.onUpdate = { update in
            if ((update["_meta"] as? [String: Any])?["isReplay"] as? Bool) == true { pieces.mutate { $0 += 1 } }
        }
        _ = try await second.initialize()
        _ = try await second.loadSession(id: session.sessionID, cwd: "/tmp")
        XCTAssertGreaterThan(pieces.value, 0, "the history was replayed")
        XCTAssertEqual(replayed.value, [], "and none of its turns was taken for this process's")
    }

    // MARK: The seventh review

    private func collect(_ client: ACPClient) -> Box<[(kind: String, own: String?)]> {
        let seen = Box<[(kind: String, own: String?)]>([])
        client.onUpdate = { update in
            let kind = (update["sessionUpdate"] as? String) ?? ""
            guard kind != "user_message_chunk" else { return }
            seen.mutate { $0.append((kind, update[ACPClient.ownTurnKey] as? String)) }
        }
        return seen
    }

    // Whose turn a piece belongs to is decided where it is read, in the
    // order things arrive. Seventh review: it was decided by a flag
    // the main thread lowered when it heard of the answer, so a turn Grok
    // began in the same breath as that answer passed for the one that was
    // asked for, and was never treated as work.
    func testATurnBegunInTheSameBreathAsAnAnswerIsStillGroksOwn() async throws {
        let client = try startPeer(environment: ["ACP_PEER_OWN_TURN_AT_ONCE": "1"])
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let seen = collect(client)
        let turn = try await client.prompt(sessionID: session.sessionID, text: "quick answer and loop once")
        let arrived = await waitUntil(5) { seen.value.filter { $0.kind == "turn_completed" }.count == 2 }
        XCTAssertTrue(arrived, "both turns ended")
        let pieces = seen.value
        // The turn that was asked for: its piece and its end, neither marked.
        XCTAssertEqual(pieces.prefix(2).map(\.kind), ["agent_message_chunk", "turn_completed"])
        XCTAssertEqual(pieces.prefix(2).map(\.own), [nil, nil])
        // The one Grok began: its piece and its end, both under its own id.
        let own = pieces.dropFirst(2)
        XCTAssertEqual(own.map(\.kind), ["agent_message_chunk", "turn_completed"])
        let id = try XCTUnwrap(own.first?.own)
        XCTAssertTrue(id.hasPrefix("subagent-completed-"))
        XCTAssertEqual(own.map(\.own), [id, id])
        XCTAssertNotEqual(id, turn.promptID)
    }

    // A turn that streams nothing is still the one that was asked for: its
    // answer names it.
    func testATurnThatWasAskedForIsNeverMarkedAsGroksOwn() async throws {
        let client = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let seen = collect(client)
        _ = try await client.prompt(sessionID: session.sessionID, text: "/context")
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer one")
        let arrived = await waitUntil(3) { seen.value.filter { $0.kind == "turn_completed" }.count == 2 }
        XCTAssertTrue(arrived)
        XCTAssertEqual(seen.value.compactMap(\.own), [])
    }

    // An agent speaks for the session it was given. Ids it makes up under
    // other sessions are not taken in, so they cannot pile up.
    func testAnAgentIsOnlyHeardOnTheSessionItWasGiven() async throws {
        let client = try startPeer(environment: ["ACP_PEER_FLOOD_SESSIONS": "1"])
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let said = Box<[String]>([])
        client.onPromptID = { id, sessionID in said.mutate { $0.append(sessionID + "|" + id) } }
        let turn = try await client.prompt(sessionID: session.sessionID, text: "id flood please")
        // The flood follows the answer. A second turn is answered only after it has all been read.
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer after it")
        let foreign = said.value.filter { !$0.hasPrefix(session.sessionID + "|") }
        XCTAssertEqual(foreign, [], "ids said under other sessions were taken in")
        XCTAssertTrue(said.value.contains(session.sessionID + "|" + turn.promptID))
        XCTAssertLessThan(said.value.count, 10)
    }

    // MARK: The eighth review

    // A turn Grok began itself is still running when a message is sent.
    // Eighth review: its later pieces, read while that message was
    // waiting for its answer, were taken for the message's turn, and its end
    // then went unnoticed, leaving the session showing as at work for good.
    func testATurnGrokBeganStaysItsOwnWhenAMessageIsSentDuringIt() async throws {
        let client = try startPeer(environment: ["ACP_PEER_OWN_TURN_AT_ONCE": "1"])
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let seen = collect(client)
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer and loop long")
        let begun = await waitUntil(5) { seen.value.contains { $0.own != nil } }
        XCTAssertTrue(begun, "the turn of its own has begun")
        let own = try XCTUnwrap(seen.value.compactMap(\.own).first)
        // A message goes out while it runs. The stand-in gets to it once its own turn is over.
        let second = Task { try await client.prompt(sessionID: session.sessionID, text: "quick answer two") }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        try client.cancel(sessionID: session.sessionID)
        let answer = try await second.value
        XCTAssertNotEqual(answer.promptID, own)
        let pieces = seen.value
        // Every piece of the turn Grok began, before and after the message was sent, and its end.
        let ofOwn = pieces.filter { $0.own == own }
        XCTAssertGreaterThan(ofOwn.filter { $0.kind == "agent_message_chunk" }.count, 3)
        XCTAssertEqual(ofOwn.last?.kind, "turn_completed", "its end is still known for its own")
        // And nothing of the message's turn is.
        XCTAssertEqual(pieces.suffix(2).map(\.kind), ["agent_message_chunk", "turn_completed"])
        XCTAssertEqual(pieces.suffix(2).map(\.own), [nil, nil], "the message's own answer and end are not marked")
    }

    // MARK: The ninth review

    // Stop is pressed while a message is still being put together, before
    // it has been handed to the writer. The request to stop went first; the
    // message used to follow it out and run regardless. Now it does not go.
    func testAMessageStoppedBeforeItLeftDoesNotLeave() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-desk-acp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("peer.log")
        FileManager.default.createFile(atPath: log.path, contents: Data())
        let peer = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("acp_peer.py")
        let client = ACPClient()
        try client.start(ACPCommand(executable: "/usr/bin/env", arguments: ["python3", peer.path, log.path], environment: [:]))
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let armed = Box<Bool>(false)
        client.requestHook = {
            var now = false
            armed.mutate { now = $0; $0 = false }
            guard now else { return }
            // Waiting for its answer, and not yet handed over: Stop, now.
            try? client.cancel(sessionID: session.sessionID)
        }
        armed.mutate { $0 = true }
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer that was stopped first")
            XCTFail("the message went out after the request to stop it")
        } catch let error as Undelivered {
            XCTAssertEqual(error.reason, .notRunning)
        }
        XCTAssertFalse(armed.value)
        // The agent is told to stop, and never hears of the message. One sent afterwards goes as usual.
        let after = try await client.prompt(sessionID: session.sessionID, text: "quick answer afterwards")
        XCTAssertEqual(after.stopReason, "end_turn")
        let heard = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(heard.contains("session/cancel"))
        XCTAssertFalse(heard.contains("stopped first"), "the agent received a message that had been stopped before it left")
        XCTAssertTrue(heard.contains("quick answer afterwards"))
    }

    // An agent that asks for permission without end: no more questions are
    // kept waiting than could ever be asked, and the rest are turned down.
    func testOnlySoManyQuestionsAreKeptWaiting() async throws {
        let client = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let asked = Box<Int>(0)
        client.onPermission = { _ in asked.mutate { $0 += 1 } }
        _ = try await client.prompt(sessionID: session.sessionID, text: "permission flood please")
        // A second message is answered only once the flood has been read.
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer after it")
        XCTAssertEqual(asked.value, ACPClient.permissionLimit)
    }
}
