import XCTest
@testable import GrokDeskCore

/// What the third review found, each as the case that showed it.
final class DeliveryTests: XCTestCase {
    private func startPeer(
        environment: [String: String] = [:],
        configure: (ACPClient) -> Void = { _ in }
    ) throws -> (ACPClient, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-desk-acp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("peer.log")
        FileManager.default.createFile(atPath: log.path, contents: Data())
        let peer = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("acp_peer.py")
        let client = ACPClient()
        configure(client)
        try client.start(ACPCommand(
            executable: "/usr/bin/env", arguments: ["python3", peer.path, log.path], environment: environment
        ))
        return (client, log)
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

    func testTheWriterSaysWhetherAnyOfAMessageLeft() {
        let pipe = Pipe()
        // Nobody reads this pipe. It holds about 64 KB.
        let writer = PipeWriter(pipe.fileHandleForWriting, limit: 10_000_000)
        let outcomes = Box<[String]>([])
        let all = expectation(description: "all three answered")
        all.expectedFulfillmentCount = 3
        func note(_ name: String) -> @Sendable (Error?, Bool) -> Void {
            { failure, started in
                outcomes.mutate { $0.append("\(name): \(failure == nil ? "written" : "failed"), \(started ? "started" : "never left")") }
                all.fulfill()
            }
        }
        writer.send(Data(repeating: 0x78, count: 1000), done: note("small"))
        writer.send(Data(repeating: 0x78, count: 500_000), done: note("large"))
        writer.send(Data(repeating: 0x78, count: 1000), done: note("behind"))
        Thread.sleep(forTimeInterval: 0.3)
        writer.close()
        wait(for: [all], timeout: 2)
        // The first fitted. The second filled the pipe and was cut off part
        // way. The third was still waiting its turn: none of it left.
        XCTAssertEqual(outcomes.value, [
            "small: written, started", "large: failed, started", "behind: failed, never left",
        ])
        _ = pipe.fileHandleForReading
    }

    // The agent has the whole message the moment the last write returns. The
    // connection ending between that and the writer reporting it used to
    // make the message look as if it had never arrived, and the app would
    // then hand it back to be sent a second time.
    func testAMessageWrittenInFullIsNeverCalledUndeliveredHoweverTheTimingFalls() async throws {
        let gate = Box<ACPClient?>(nil)
        let armed = Box<Bool>(false)
        let (client, _) = try startPeer(configure: { client in
            // Runs on the writer's queue after each message is written and
            // before that is reported: exactly the moment in question.
            client.writerHook = {
                guard armed.value else { return }
                armed.mutate { $0 = false }
                gate.value?.stop()
            }
        })
        gate.mutate { $0 = client }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        armed.mutate { $0 = true }
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: "written in full, then the connection ends")
            XCTFail("the connection was ended")
        } catch is Undelivered {
            XCTFail("the whole message had been written; it must not be called undelivered")
        } catch let error as ACPError {
            // What became of it is not known, and that is all that is said.
            XCTAssertEqual(error, .notRunning)
        }
        XCTAssertFalse(armed.value, "the connection was ended in the moment after the write, as intended")
    }

    func testAMessageStillWaitingItsTurnWhenTheConnectionEndsNeverLeft() async throws {
        let (client, _) = try startPeer()
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        // The agent takes this and never reads again.
        let hung = Task { try? await client.prompt(sessionID: session.sessionID, text: "stop reading") }
        try await Task.sleep(nanoseconds: 300_000_000)
        // This one fills the pipe and cannot finish; the next waits behind it.
        let large = Task { try await client.prompt(sessionID: session.sessionID, text: String(repeating: "x", count: 2_000_000)) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let behind = Task { try await client.prompt(sessionID: session.sessionID, text: "never started") }
        try await Task.sleep(nanoseconds: 200_000_000)
        client.stop()
        do {
            _ = try await large.value
            XCTFail("nothing was answered")
        } catch let error as ACPError {
            XCTAssertEqual(error, .notRunning, "part of it was written, so nothing is claimed")
        }
        do {
            _ = try await behind.value
            XCTFail("nothing was answered")
        } catch let error as Undelivered {
            XCTAssertEqual(error.reason, .notRunning)
        }
        _ = await hung.value
    }

    func testStopAndThenWaitStillWaitsForAProcessThatWillNotGo() async throws {
        let (client, _) = try startPeer(environment: ["ACP_PEER_IGNORE_TERM": "1"])
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let pid = try XCTUnwrap(client.processID)
        // Hung, so it does not even notice its input being closed, and deaf
        // to the request to exit: only a kill ends it.
        let hung = Task { try? await client.prompt(sessionID: session.sessionID, text: "stop reading") }
        try await Task.sleep(nanoseconds: 300_000_000)
        // Stop first, as the app does when Stop is pressed; then wait, as it
        // does before reading what the process may have done.
        client.stop()
        _ = await hung.value
        XCTAssertFalse(client.isRunning)
        XCTAssertFalse(isGone(pid), "it ignores the request to exit, so it is still there")
        let began = Date()
        await client.stopAndWait()
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 1, "the wait must be for the process, not for nothing")
        let gone = await waitUntil(0.5) { self.isGone(pid) }
        XCTAssertTrue(gone, "the process was still there when the wait returned")
    }

    func testQuittingFindsAProcessThatWasAlreadyToldToStop() async throws {
        let (client, _) = try startPeer(environment: ["ACP_PEER_IGNORE_TERM": "1"])
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let pid = try XCTUnwrap(client.processID)
        let hung = Task { try? await client.prompt(sessionID: session.sessionID, text: "stop reading") }
        try await Task.sleep(nanoseconds: 300_000_000)
        // Stopped a moment ago, as when Stop has just ended a hung agent.
        client.stop()
        _ = await hung.value
        XCTAssertFalse(isGone(pid))
        let began = Date()
        await Task.detached { ACPClient.stopAll([], within: 0.5) }.value
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.5)
        let gone = await waitUntil(0.5) { self.isGone(pid) }
        XCTAssertTrue(gone, "a process told to stop just before quitting outlived the quit")
    }

    func testARequestThatCannotBeWrittenGivesTheConnectionUp() async throws {
        let (client, _) = try startPeer()
        defer { client.stop() }
        let asked = Box<Bool>(false)
        client.onPermission = { _ in asked.mutate { $0 = true } }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let pid = try XCTUnwrap(client.processID)
        // The agent asks, then shuts its input, staying alive with its output open.
        let turn = Task { try? await client.prompt(sessionID: session.sessionID, text: "ask, then close input") }
        let arrived = await waitUntil(5) { asked.value }
        XCTAssertTrue(arrived)
        try await Task.sleep(nanoseconds: 300_000_000)
        // A request, not an answer: this used to fail on its own and leave
        // the dead connection in place to fail every later message.
        do {
            _ = try await client.rewindPoints(sessionID: session.sessionID)
            XCTFail("its input is shut")
        } catch {}
        let retired = await waitUntil(2) { !client.isRunning }
        XCTAssertTrue(retired, "a connection that cannot be written to was kept as running")
        let gone = await waitUntil(ACPClient.killAfter + 3) { self.isGone(pid) }
        XCTAssertTrue(gone)
        _ = await turn.value
    }

    func testAnAnswerToACutThatDoesNotSayWhatHappenedIsNotAnAnswer() async throws {
        let (client, _) = try startPeer(environment: ["ACP_PEER_REWIND_EMPTY": "1"])
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        _ = try await client.prompt(sessionID: session.sessionID, text: "stream 2")
        do {
            _ = try await client.rewind(sessionID: session.sessionID, promptIndex: 0)
            XCTFail("the answer says nothing")
        } catch let error as ACPError {
            // Not a refusal, which would settle that nothing was cut.
            guard case .malformed = error else { return XCTFail("unexpected error \(error)") }
        }
        // The cut was in fact made, which is why it must not be taken for a refusal.
        let points = try await client.rewindPoints(sessionID: session.sessionID)
        XCTAssertEqual(points, [])
    }
}

final class HistoryReadingTests: XCTestCase {
    private func record(_ update: [String: Any], method: String = "session/update") -> String {
        let object: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": ["sessionId": "s", "update": update]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n"
    }

    private func user(_ text: String, _ number: Int?, meta: [String: Any] = [:]) -> String {
        var update: [String: Any] = ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": text]]
        var all = meta
        if let number { all["promptIndex"] = number }
        if !all.isEmpty { update["_meta"] = all }
        return record(update)
    }

    private func answer(_ text: String) -> String {
        record(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]])
    }

    private func file(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("updates-\(UUID().uuidString).jsonl")
        try data.write(to: url)
        return url
    }

    func testAHistoryThatIsNotThereIsToldApartFromOneThatCannotBeRead() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("none-\(UUID().uuidString).jsonl")
        guard case .missing = SessionStore.history(at: missing) else { return XCTFail("a file that is not there is missing") }
        let url = try file(Data((user("hello", 0) + answer("hi")).utf8))
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        // Not an empty conversation: a conversation that cannot be seen.
        guard case .unreadable = SessionStore.history(at: url) else { return XCTFail("an unreadable file must say so") }
    }

    func testOnlyWholeLinesCountAsRead() throws {
        let whole = user("hello", 0) + answer("hi")
        let next = user("asked in the terminal", 1)
        // The file is caught while the next message is half written.
        let url = try file(Data((whole + next.prefix(50)).utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        guard case .read(let transcript, let stamp) = SessionStore.history(at: url) else { return XCTFail("readable") }
        XCTAssertEqual(transcript.entries.map(\.text), ["hello", "hi"])
        XCTAssertEqual(stamp.size, whole.utf8.count, "the half-written line has not been read")
        // The rest of it arrives. Reading on from where the first read
        // stopped sees the whole message. Starting from the size of the file
        // as it was would have started inside the message and missed it.
        let handle = try FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        handle.write(Data(next.dropFirst(50).utf8))
        try handle.close()
        let growth = SessionStore.growth(of: url, since: stamp.size)
        XCTAssertEqual(growth.questions.map(\.number), [1])
        XCTAssertEqual(growth.questions.map(\.words), ["asked in the terminal"])
        XCTAssertEqual(growth.questions.first?.start, stamp.size, "it begins where the first read stopped")
        XCTAssertFalse(growth.isQuiet)
    }

    func testOneLineThatCannotBeReadCostsOnlyItself() throws {
        var data = Data(user("hello", 0).utf8)
        data.append(contentsOf: [0xFF, 0xFE, 0x80, 0x0A])   // not text at all
        data.append(Data((answer("hi") + user("again", 1)).utf8))
        let url = try file(data)
        defer { try? FileManager.default.removeItem(at: url) }
        guard case .read(let transcript, _) = SessionStore.history(at: url) else { return XCTFail("readable") }
        XCTAssertEqual(transcript.entries.map(\.text), ["hello", "hi", "again"])
    }

    func testWhatWasAddedIsCountedByWhoAskedWhat() throws {
        let url = try file(Data((user("hello", 0) + answer("hi")).utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try XCTUnwrap(FileStamp(of: url)).size
        let handle = try FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        // One message in two pieces (its words and a file), then another
        // message, then one of Grok's own that carries no number.
        handle.write(Data((
            user("with a file", 1)
                + record(["sessionUpdate": "user_message_chunk", "content": ["type": "resource_link", "uri": "file:///a", "name": "a"], "_meta": ["promptIndex": 1]])
                + answer("ok")
                + user("a second question", 2)
                + user("go on", nil, meta: ["hostTurn": true])
        ).utf8))
        try handle.close()
        let growth = SessionStore.growth(of: url, since: size)
        XCTAssertEqual(growth.questions.map(\.number), [1, 2, nil])
        XCTAssertEqual(growth.questions.map(\.words), ["with a file", "a second question", "go on"])
        XCTAssertEqual(growth.questions.map(\.parts), [["file:file:///a"], [], []])
        XCTAssertEqual(growth.asked, 3)
        XCTAssertEqual(growth.rewinds, 0)
        // Cuts are told apart by the message they were made at.
        let more = try FileHandle(forWritingTo: url)
        more.seekToEndOfFile()
        more.write(Data((
            record(["sessionUpdate": "rewind_marker", "target_prompt_index": 2], method: "_x.ai/session/update")
                + record(["sessionUpdate": "rewind_marker", "target_prompt_index": 1], method: "_x.ai/session/update")
        ).utf8))
        try more.close()
        XCTAssertEqual(SessionStore.growth(of: url, since: growth.end).rewindTargets, [2, 1])
    }




    func testTheSessionListCanBeTakenAgainWithoutReadingTheSavedState() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("grok-desk"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        // What is on disk says one thing; what the app holds says another,
        // because the last change could not be saved.
        try Data("{\"pinnedSessionIDs\":[\"old\"]}".utf8).write(to: DeskStore.openSetURL(grokHome: home))
        let held = OpenSet(pinnedSessionIDs: ["new"], customTitles: ["new": "Named here"])
        let workspace = DeskStore.load(grokHome: home, loadTranscripts: false, projects: [], state: held)
        XCTAssertEqual(workspace.pinnedSessionIDs, ["new"])
        XCTAssertEqual(workspace.customTitles, ["new": "Named here"])
        // And taking the list again wrote nothing.
        XCTAssertEqual(DeskStore.readOpenSet(grokHome: home).pinnedSessionIDs, ["old"])
    }
}
