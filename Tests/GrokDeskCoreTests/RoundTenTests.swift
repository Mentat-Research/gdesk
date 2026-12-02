import XCTest
@testable import GrokDeskCore

/// What the tenth review and the first-run tests of that round found.
final class RoundTenTests: XCTestCase {
    private func startPeer(environment: [String: String] = [:]) throws -> (client: ACPClient, log: URL, home: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-desk-acp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("peer.log")
        FileManager.default.createFile(atPath: log.path, contents: Data())
        let peer = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("acp_peer.py")
        let client = ACPClient()
        var environment = environment
        environment["GROK_HOME"] = directory.path
        try client.start(ACPCommand(executable: "/usr/bin/env", arguments: ["python3", peer.path, log.path], environment: environment))
        return (client, log, directory)
    }

    // Stop is pressed after it was decided to send a message and before the
    // client has so much as heard of it: getting from the one to the other
    // crosses threads. The request to stop went first, and the message used
    // to follow it out and run.
    func testAMessageStoppedBeforeTheClientHeardOfItDoesNotLeave() async throws {
        let (client, log, _) = try startPeer()
        defer { client.stop() }
        try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        // Decided here ...
        let ticket = client.promptTicket()
        // ... Stop, pressed in between ...
        try client.cancel(sessionID: session.sessionID)
        // ... and only now does the client hear of the message.
        do {
            _ = try await client.prompt(
                sessionID: session.sessionID,
                blocks: PromptContent.blocks(text: "quick answer that was stopped first", attachments: []),
                ticket: ticket
            )
            XCTFail("the message went out after the request to stop it")
        } catch let error as Undelivered {
            XCTAssertEqual(error.reason, .notRunning)
        }
        // One decided on after the Stop goes as usual.
        let after = try await client.prompt(
            sessionID: session.sessionID,
            blocks: PromptContent.blocks(text: "quick answer afterwards", attachments: []),
            ticket: client.promptTicket()
        )
        XCTAssertEqual(after.stopReason, "end_turn")
        let heard = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(heard.contains("session/cancel"))
        XCTAssertFalse(heard.contains("stopped first"), "the agent received a message that had been stopped before it left")
    }

    // What Grok 1.0.77 answers when nobody is signed in is told apart from
    // every other refusal, so the app can say what to do about it.
    func testBeingAskedToSignInIsToldApart() async throws {
        let (client, _, _) = try startPeer(environment: ["ACP_PEER_SIGNED_OUT": "1"])
        defer { client.stop() }
        try await client.initialize()
        do {
            _ = try await client.newSession(cwd: "/tmp")
            XCTFail("a session was made with nobody signed in")
        } catch let error as ACPError {
            XCTAssertEqual(error, .signInNeeded)
        }
    }

    func testTheWordsThatMeanSignIn() {
        XCTAssertTrue(ACPClient.asksForSignIn(["code": -32000, "message": "Authentication required", "data": "no auth method id provided"]))
        XCTAssertTrue(ACPClient.asksForSignIn(["code": -32603, "message": "Internal error", "data": ["message": "Retry failed: Authentication required: your session has expired"]]))
        XCTAssertTrue(ACPClient.asksForSignIn(["code": -32603, "message": "Not signed in. Run `grok login` to authenticate"]))
        XCTAssertFalse(ACPClient.asksForSignIn(["code": -32602, "message": "Invalid params", "data": "unknown model"]))
        XCTAssertFalse(ACPClient.asksForSignIn(["code": -32000, "message": "Too many permission requests are waiting for an answer."]))
    }

    // Signing in through the agent: it says which page to open a moment
    // after it is asked, answers when the person has finished there, and
    // sessions can then be made.
    func testSigningInThroughTheAgent() async throws {
        let (client, _, home) = try startPeer(environment: ["ACP_PEER_SIGNED_OUT": "1", "ACP_PEER_AUTH_DELAY": "1.2"])
        defer { client.stop() }
        try await client.initialize()
        let method = try XCTUnwrap(client.offeredSignIn.first)
        XCTAssertEqual(method.id, "grok.com")
        let asking = Task { try await client.signIn(with: method) }
        var address: URL?
        for _ in 0..<40 where address == nil {
            address = try await client.signInAddress()
            if address == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertEqual(address?.host, "accounts.x.ai")
        XCTAssertFalse(UsageService.isSignedIn(grokHome: home))
        try await asking.value
        XCTAssertTrue(UsageService.isSignedIn(grokHome: home))
        let session = try await client.newSession(cwd: "/tmp")
        XCTAssertFalse(session.sessionID.isEmpty)
    }

    // A sign-in that is called off: the agent is told, nobody is signed in,
    // and stopping the process ends the request that was left open.
    func testASignInCanBeCalledOff() async throws {
        let (client, log, home) = try startPeer(environment: ["ACP_PEER_SIGNED_OUT": "1", "ACP_PEER_AUTH_NEVER": "1"])
        try await client.initialize()
        let method = try XCTUnwrap(client.offeredSignIn.first)
        let asking = Task { try await client.signIn(with: method) }
        var address: URL?
        for _ in 0..<40 where address == nil {
            address = try await client.signInAddress()
            if address == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertNotNil(address)
        try await client.cancelSignIn()
        client.stop()
        do {
            try await asking.value
            XCTFail("a sign-in that was called off came back as done")
        } catch {}
        XCTAssertFalse(UsageService.isSignedIn(grokHome: home))
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("sign_in_cancelled"))
    }

    // An agent that speaks another version of the protocol says so when the
    // connection is opened. Nothing is sent to it after that.
    func testAnAgentThatSpeaksAnotherVersionIsTurnedAway() async throws {
        let (client, _, _) = try startPeer(environment: ["ACP_PEER_PROTOCOL": "2"])
        defer { client.stop() }
        do {
            try await client.initialize()
            XCTFail("an agent speaking version 2 was accepted")
        } catch let error as ACPError {
            guard case .malformed(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("newer version"), why)
            XCTAssertTrue(why.contains("Update GDesk"), why)
        }
        XCTAssertTrue(ACPClient.versionProblem(0).contains("grok update"))
    }

    // One that does not say which version it speaks has agreed to nothing.
    func testAnAgentThatDoesNotSayItsVersionIsTurnedAway() async throws {
        let (client, _, _) = try startPeer(environment: ["ACP_PEER_PROTOCOL": "none"])
        defer { client.stop() }
        do {
            try await client.initialize()
            XCTFail("an agent that named no version was accepted")
        } catch let error as ACPError {
            guard case .malformed(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("did not say which version"), why)
        }
    }

    // Nor has one that answers "true" where the version goes.
    func testTrueIsNotAVersion() async throws {
        let (client, _, _) = try startPeer(environment: ["ACP_PEER_PROTOCOL": "true"])
        defer { client.stop() }
        do {
            try await client.initialize()
            XCTFail("an agent that answered true for its version was accepted")
        } catch let error as ACPError {
            guard case .malformed(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("did not say which version"), why)
        }
    }

    // The program the app has settled on is run as it is, or not at all.
    // Looking again at that point could come up with one it had passed over.
    func testTheProgramSettledOnIsNotLookedForAgain() {
        let finder = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
        let none = ACPCommand.grokAgentStdio(grokHome: URL(fileURLWithPath: "/tmp/h"), environment: finder, exactly: "grok")
        XCTAssertEqual(none.executable, "grok")
        let named = ACPCommand.grokAgentStdio(grokHome: URL(fileURLWithPath: "/tmp/h"), environment: finder, permissionMode: "plan", exactly: "/opt/tools/grok")
        XCTAssertEqual(named.executable, "/opt/tools/grok")
        XCTAssertEqual(named.arguments, ["--permission-mode", "plan", "agent", "stdio"])
    }

    // A folder that cannot be looked at is neither there for certain nor gone.
    func testAFolderThatCannotBeLookedAtIsToldApartFromOneThatIsGone() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("grok-desk-sight-\(UUID().uuidString)", isDirectory: true)
        let inner = folder.appendingPathComponent("group/session", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("group").path)
            try? FileManager.default.removeItem(at: folder)
        }
        XCTAssertFalse(SessionStore.isOutOfSight(inner))
        XCTAssertFalse(SessionStore.isGone(inner))
        XCTAssertFalse(SessionStore.isOutOfSight(folder.appendingPathComponent("group/absent")))
        XCTAssertTrue(SessionStore.isGone(folder.appendingPathComponent("group/absent")))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.appendingPathComponent("group").path)
        XCTAssertTrue(SessionStore.isOutOfSight(inner))
        XCTAssertFalse(SessionStore.isGone(inner))
    }

    // And one that does not say it can load a session cannot, by the
    // protocol's own reading of silence.
    func testAnAgentThatDoesNotSayItCanLoadIsNotAskedTo() async throws {
        let (client, log, _) = try startPeer(environment: ["ACP_PEER_NO_CAPS": "1"])
        defer { client.stop() }
        try await client.initialize()
        do {
            _ = try await client.loadSession(id: "sess-peer", cwd: "/tmp")
            XCTFail("a session was loaded by an agent that never said it could")
        } catch let error as ACPError {
            guard case .malformed = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(try String(contentsOf: log, encoding: .utf8).contains("session/load"))
        // Making a new one needs no such saying.
        let session = try await client.newSession(cwd: "/tmp")
        XCTAssertFalse(session.sessionID.isEmpty)
    }

    // What a question weighs counts everything of it that is kept.
    func testAQuestionsWeightCountsAllOfIt() {
        let small = PermissionRequest(requestID: "1", sessionID: "s", toolCallID: "t", title: "run", input: "date", options: [])
        let long = PermissionRequest(requestID: "1", sessionID: "s", toolCallID: String(repeating: "t", count: 1_000_000), title: "run", input: "date", options: [])
        XCTAssertGreaterThanOrEqual(long.weight - small.weight, 999_999)
        let session = PermissionRequest(requestID: "1", sessionID: String(repeating: "s", count: 500_000), toolCallID: "t", title: "run", input: "date", options: [])
        XCTAssertGreaterThanOrEqual(session.weight - small.weight, 499_999)
        let many = PermissionRequest(requestID: "1", sessionID: "s", toolCallID: "t", title: "run", input: "date",
                                     options: (0..<1000).map { _ in PermissionOption(optionId: "", name: "", kind: "") })
        XCTAssertGreaterThanOrEqual(many.weight - small.weight, 64_000)
    }

    // An agent that says it cannot load a session is not asked to.
    func testAnAgentThatCannotLoadSaysSoAtOnce() async throws {
        let (client, log, _) = try startPeer(environment: ["ACP_PEER_NO_LOAD": "1"])
        defer { client.stop() }
        try await client.initialize()
        do {
            _ = try await client.loadSession(id: "sess-peer", cwd: "/tmp")
            XCTFail("a session was loaded by an agent that cannot")
        } catch let error as ACPError {
            guard case .malformed(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("cannot reopen"), why)
        }
        XCTAssertFalse(try String(contentsOf: log, encoding: .utf8).contains("session/load"))
    }

    // The same question asked again under the id of one still waiting is
    // one question, however often it comes.
    func testAQuestionRepeatedUnderOneIdIsAskedOnce() async throws {
        let (client, _, _) = try startPeer()
        defer { client.stop() }
        try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let asked = Box<Int>(0)
        client.onPermission = { _ in asked.mutate { $0 += 1 } }
        _ = try await client.prompt(sessionID: session.sessionID, text: "permission repeat please")
        // A second message is answered only once the repeats have been read.
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer after it")
        XCTAssertEqual(asked.value, 1)
    }

    // Questions that are few and huge: what waits is bounded in bytes as
    // well as in number.
    func testQuestionsAreKeptWaitingOnlyUpToASize() async throws {
        let (client, _, _) = try startPeer()
        defer { client.stop() }
        try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let kept = Box<Int>(0)
        client.onPermission = { request in kept.mutate { $0 += request.weight } }
        _ = try await client.prompt(sessionID: session.sessionID, text: "permission heavy please")
        _ = try await client.prompt(sessionID: session.sessionID, text: "quick answer after it")
        XCTAssertGreaterThan(kept.value, 1_000_000)
        XCTAssertLessThanOrEqual(kept.value, ACPClient.permissionByteLimit)
    }

    // Where `grok` is looked for. An app opened from Finder is given the
    // system's short PATH, so the usual places are tried after it.
    func testGrokIsFoundWhereItIsUsuallyPut() {
        let finder = ["HOME": "/Users/someone", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        func resolve(_ present: Set<String>, chosen: String = "", environment: [String: String]? = nil) -> String {
            GrokBinary.resolve(environment: environment ?? finder, chosen: chosen) { present.contains($0) }
        }
        XCTAssertEqual(resolve([]), "grok")
        XCTAssertEqual(resolve(["/Users/someone/.grok/bin/grok", "/opt/homebrew/bin/grok"]), "/Users/someone/.grok/bin/grok")
        XCTAssertEqual(resolve(["/opt/homebrew/bin/grok"]), "/opt/homebrew/bin/grok")
        XCTAssertEqual(resolve(["/usr/local/bin/grok"]), "/usr/local/bin/grok")
        XCTAssertEqual(resolve(["/Users/someone/.local/bin/grok", "/usr/local/bin/grok"]), "/Users/someone/.local/bin/grok")
        // The one chosen in Settings comes before any that is found, and is
        // passed over once it is no longer there.
        XCTAssertEqual(resolve(["/opt/tools/grok", "/Users/someone/.grok/bin/grok"], chosen: "/opt/tools/grok"), "/opt/tools/grok")
        XCTAssertEqual(resolve(["/Users/someone/.grok/bin/grok"], chosen: "/opt/tools/grok"), "/Users/someone/.grok/bin/grok")
        // PATH still comes before the usual places.
        var shell = finder
        shell["PATH"] = "/custom/bin:/usr/bin"
        XCTAssertEqual(resolve(["/custom/bin/grok", "/opt/homebrew/bin/grok"], environment: shell), "/custom/bin/grok")
        // And the chosen one is what the agent is started with.
        let command = ACPCommand.grokAgentStdio(grokHome: URL(fileURLWithPath: "/tmp/h"), environment: finder, grokPath: "/bin/echo")
        XCTAssertEqual(command.executable, "/bin/echo")
    }

    // On a Mac where Grok has never run there is no file listing its
    // models. What it says when a connection is opened is read instead.
    // This is the shape Grok 1.0.77 answers with.
    func testTheModelsGrokNamesWhenAConnectionIsOpened() throws {
        let answer: [String: Any] = [
            "protocolVersion": 1,
            "_meta": ["modelState": [
                "currentModelId": "grok-4.6",
                "availableModels": [
                    ["modelId": "grok-4.6", "name": "Grok 4.6", "_meta": [
                        "totalContextTokens": 500000, "supportsReasoningEffort": true, "reasoningEffort": "high",
                        "reasoningEfforts": [
                            ["id": "xhigh", "value": "xhigh", "label": "Extra High Effort", "default": false],
                            ["id": "high", "value": "high", "label": "High Effort", "default": true],
                        ],
                    ]],
                    ["modelId": "grok-4.5", "name": "Grok 4.5", "_meta": ["totalContextTokens": 256000]],
                    ["name": "no id"],
                ],
            ]],
        ]
        let said = SessionControls.catalog(fromInitialize: answer)
        XCTAssertEqual(said.current, "grok-4.6")
        XCTAssertEqual(said.models.map(\.id), ["grok-4.5", "grok-4.6"])
        let newest = try XCTUnwrap(said.models.last)
        XCTAssertEqual(newest.name, "Grok 4.6")
        XCTAssertEqual(newest.contextWindow, 500000)
        XCTAssertEqual(newest.effort, "high")
        XCTAssertEqual(newest.efforts.map(\.label), ["Extra High", "High"])
        XCTAssertEqual(said.models.first?.efforts, [])
        // An agent that says nothing of the kind is one with no list.
        XCTAssertTrue(SessionControls.catalog(fromInitialize: ["protocolVersion": 1]).models.isEmpty)
    }

    func testTheDefaultModelInGroksConfiguration() {
        XCTAssertNil(SessionControls.defaultModel(inConfig: "[marketplace]\ndefault = \"x\"\n"))
        XCTAssertEqual(SessionControls.defaultModel(inConfig: "[ui]\ntheme = \"dark\"\n\n[models]\ndefault = \"grok-4.6\" # mine\ndefault_reasoning_effort = \"low\"\n"), "grok-4.6")
        XCTAssertEqual(SessionControls.defaultModel(inConfig: "[models] # which\n  default='grok-4.5'\n[other]\ndefault = \"no\"\n"), "grok-4.5")
        XCTAssertNil(SessionControls.defaultModel(inConfig: "default = \"top-level\"\n"))
    }

    // Other programs are called grok, and so is a Grok Build too old to be
    // driven by another program. Only one that offers `agent stdio` will do.
    func testOnlyAGrokThatCanBeDrivenIsTaken() throws {
        XCTAssertTrue(GrokBinary.answersAsGrok("Run Grok without the interactive UI\n\nCommands:\n  stdio     Run the agent over stdio\n  serve     Run the agent as a WebSocket server\n", status: 0))
        XCTAssertFalse(GrokBinary.answersAsGrok("usage: grok [-f file] pattern\n", status: 0))
        XCTAssertFalse(GrokBinary.answersAsGrok("  stdio     Run the agent over stdio\n", status: 2))
        XCTAssertFalse(GrokBinary.answersAsGrok("", status: 0))

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("grok-desk-bin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func program(_ name: String, _ body: String) throws -> String {
            let url = folder.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }
        let real = try program("grok", "if [ \"$1 $2\" = \"agent --help\" ]; then printf 'Commands:\\n  stdio     Run the agent over stdio\\n'; exit 0; fi; exit 1")
        XCTAssertEqual(GrokBinary.speaksToApps(real), true)
        XCTAssertEqual(GrokBinary.speaksToApps("/bin/ls"), false)
        XCTAssertEqual(GrokBinary.speaksToApps("/usr/bin/true"), false)
        XCTAssertEqual(GrokBinary.speaksToApps(folder.appendingPathComponent("absent").path), false)
        // One that does not answer in time is given up on, not waited for,
        // and nothing is held against it: a Mac can be busy.
        let silent = try program("silent", "sleep 30")
        let began = Date()
        XCTAssertNil(GrokBinary.speaksToApps(silent, within: 0.5))
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
        // One that talks without end is not read to the end, and is not Grok.
        let endless = try program("endless", "yes stdio")
        XCTAssertEqual(GrokBinary.speaksToApps(endless, within: 20), false)
    }

    func testTheChosenGrokIsKeptWithTheSettings() throws {
        var preferences = DeskPreferences()
        XCTAssertEqual(preferences.grokPath, "")
        preferences.grokPath = "/opt/tools/grok"
        let data = try JSONEncoder().encode(preferences)
        XCTAssertEqual(try JSONDecoder().decode(DeskPreferences.self, from: data).grokPath, "/opt/tools/grok")
        // A file written before there was such a setting still loads.
        let older = try JSONDecoder().decode(DeskPreferences.self, from: Data("{\"fontSize\":15}".utf8))
        XCTAssertEqual(older.grokPath, "")
    }
}
