import XCTest
@testable import GrokDeskCore

/// What the second review found, each as the case that showed it.
final class NumberingTests: XCTestCase {
    func testOnlyTheMessageJustAnsweredIsNumberedAndOnlyByGroksNewestPoint() {
        var transcript = Transcript(entries: [
            TimelineEntry(id: "u0", kind: .user, text: "Stored first", promptIndex: 0),
            TimelineEntry(id: "a0", kind: .assistant, text: "ok"),
        ])
        let sent = transcript.appendUserTurn("A second message that runs on for long enough that Grok cuts its preview short")!
        XCTAssertTrue(transcript.number(entry: sent, with: [
            RewindPoint(index: 0, preview: "Stored first"),
            RewindPoint(index: 1, preview: "A second message that runs on for long enough that Grok c..."),
        ]))
        XCTAssertEqual(transcript.entries.filter { $0.kind == .user }.map(\.promptIndex), [0, 1])
    }

    // A message that never reached Grok, then the same words sent again. The
    // old way walked both lists from the front and gave the number to the
    // first of the two, so editing the second cut the conversation one
    // message too late and took the wrong one off the screen.
    func testAMessageThatFailedIsNeverGivenTheNumberOfItsRetry() {
        var transcript = Transcript(entries: [TimelineEntry(id: "u0", kind: .user, text: "first", promptIndex: 0)])
        let failed = transcript.appendUserTurn("try this")!
        let retry = transcript.appendUserTurn("try this")!
        let points = [RewindPoint(index: 0, preview: "first"), RewindPoint(index: 1, preview: "try this")]
        // Only the retry's turn ended, so only the retry is asked about.
        XCTAssertTrue(transcript.number(entry: retry, with: points))
        XCTAssertEqual(transcript.entries.map(\.promptIndex), [0, nil, 1])
        // Asking about the one that failed changes nothing: it is not the newest message.
        XCTAssertFalse(transcript.number(entry: failed, with: points))
        XCTAssertEqual(transcript.entries.map(\.promptIndex), [0, nil, 1])
        XCTAssertTrue(transcript.rewind(toPrompt: 1))
        XCTAssertEqual(transcript.entries.map(\.text), ["first", "try this"])
    }

    func testACommandGrokAnsweredItselfGetsNoNumber() {
        var transcript = Transcript(entries: [TimelineEntry(id: "u0", kind: .user, text: "first", promptIndex: 0)])
        let command = transcript.appendUserTurn("/context")!
        // Grok keeps no point for it, so its newest point is still the first message.
        XCTAssertFalse(transcript.number(entry: command, with: [RewindPoint(index: 0, preview: "first")]))
        // Not even when the newest point has the same words as an earlier, numbered message.
        var again = Transcript(entries: [TimelineEntry(id: "u0", kind: .user, text: "/context", promptIndex: 0)])
        let second = again.appendUserTurn("/context")!
        XCTAssertFalse(again.number(entry: second, with: [RewindPoint(index: 0, preview: "/context")]))
    }

    func testAMessageWithOtherWordsThanTheNewestPointIsLeftAlone() {
        var transcript = Transcript()
        let sent = transcript.appendUserTurn("what is in the photo?")!
        XCTAssertFalse(transcript.number(entry: sent, with: [RewindPoint(index: 0, preview: "something else")]))
        XCTAssertFalse(transcript.number(entry: sent, with: []))
        XCTAssertNil(transcript.entries[0].promptIndex)
    }

    func testAMessageKnownNotToHaveGoneOutCanBeTakenBack() {
        var transcript = Transcript(entries: [
            TimelineEntry(id: "u0", kind: .user, text: "first", promptIndex: 0),
            TimelineEntry(id: "a0", kind: .assistant, text: "ok"),
        ])
        let sent = transcript.appendUserTurn("never arrived")!
        XCTAssertTrue(transcript.takeBack(entry: sent))
        XCTAssertEqual(transcript.entries.map(\.text), ["first", "ok"])
        // One that has been answered was received, and stays.
        let answered = transcript.appendUserTurn("arrived")!
        transcript.apply(update: ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "yes"]])
        XCTAssertFalse(transcript.takeBack(entry: answered))
        XCTAssertEqual(transcript.entries.count, 4)
    }
}

final class RewindCheckTests: XCTestCase {
    private func user(_ text: String, _ index: Int?) -> TimelineEntry {
        TimelineEntry(id: "u-\(text)-\(index ?? -1)", kind: .user, text: text, promptIndex: index)
    }

    private let screen: [TimelineEntry] = [
        TimelineEntry(id: "u0", kind: .user, text: "one", promptIndex: 0),
        TimelineEntry(id: "a0", kind: .assistant, text: "ok"),
        TimelineEntry(id: "u1", kind: .user, text: "two", promptIndex: 1),
        TimelineEntry(id: "a1", kind: .assistant, text: "ok"),
        TimelineEntry(id: "u2", kind: .user, text: "three", promptIndex: 2),
    ]

    private func points(_ texts: [String]) -> [RewindPoint] {
        texts.enumerated().map { RewindPoint(index: $0.offset, preview: $0.element) }
    }

    func testTheSameListOnBothSidesAgrees() {
        XCTAssertTrue(RewindCheck.agrees(points: points(["one", "two", "three"]), with: screen, from: 1))
        XCTAssertTrue(RewindCheck.agrees(points: points(["one", "two", "three"]), with: screen, from: 2))
    }

    func testANumberThatNowNamesOtherWordsDoesNotAgree() {
        // Rewound and asked again in Grok's terminal: number 1 is a different message now.
        XCTAssertFalse(RewindCheck.agrees(points: points(["one", "something new"]), with: screen, from: 1))
        // Grok no longer has the message at all.
        XCTAssertFalse(RewindCheck.agrees(points: points(["one"]), with: screen, from: 1))
    }

    func testMessagesGrokHasThatAreNotOnScreenDoNotAgree() {
        // Two more turns were run somewhere else. Cutting at "two" would drop them unseen.
        XCTAssertFalse(RewindCheck.agrees(points: points(["one", "two", "three", "four", "five"]), with: screen, from: 1))
    }

    func testANumberedMessageOnScreenThatGrokHasDroppedDoesNotAgree() {
        XCTAssertFalse(RewindCheck.agrees(points: points(["one", "two"]), with: screen, from: 0))
    }

    func testALaterMessageNotYetNumberedHereStillAgrees() {
        // Its turn was ended by force, so its number was never learned; Grok has it all the same.
        let unnumbered = Array(screen.dropLast()) + [TimelineEntry(id: "u2", kind: .user, text: "three")]
        XCTAssertTrue(RewindCheck.agrees(points: points(["one", "two", "three"]), with: unnumbered, from: 1))
        // A message that failed here and that Grok never took is no objection either.
        let failed = screen + [TimelineEntry(id: "u3", kind: .user, text: "never sent")]
        XCTAssertTrue(RewindCheck.agrees(points: points(["one", "two", "three"]), with: failed, from: 1))
    }
}

final class TurnEndingTests: XCTestCase {
    func testOnlyATurnGrokSaysItFinishedLetsTheNextMessageGo() {
        XCTAssertTrue(PromptResult(stopReason: "end_turn", contextTokens: 0).ranToItsEnd)
        for reason in ["cancelled", "max_tokens", "max_turn_requests", "refusal", "garbage", ""] {
            XCTAssertFalse(PromptResult(stopReason: reason, contextTokens: 0).ranToItsEnd, reason)
        }
    }

    func testAnEndingOtherThanFinishedOrStoppedIsExplained() {
        XCTAssertNil(PromptResult(stopReason: "end_turn", contextTokens: 0).explanation)
        XCTAssertNil(PromptResult(stopReason: "cancelled", contextTokens: 0).explanation)
        XCTAssertNotNil(PromptResult(stopReason: "max_tokens", contextTokens: 0).explanation)
        XCTAssertNotNil(PromptResult(stopReason: "refusal", contextTokens: 0).explanation)
        XCTAssertTrue(PromptResult(stopReason: "garbage", contextTokens: 0).explanation?.contains("garbage") == true)
    }

    func testAnUnknownEndingHoldsTheQueue() {
        let next = MessageQueue.afterTurn(
            queued: ["b", "c"], held: [String](),
            ranToItsEnd: PromptResult(stopReason: "garbage", contextTokens: 0).ranToItsEnd
        )
        XCTAssertNil(next.send)
        XCTAssertEqual(next.held, ["b", "c"])
    }
}

final class HistoryTests: XCTestCase {
    private func record(_ update: [String: Any], method: String = "session/update") -> String {
        let object: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": ["sessionId": "s", "update": update]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n"
    }

    private func user(_ text: String) -> String {
        record(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": text]])
    }

    private func answer(_ text: String) -> String {
        record(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]])
    }

    private func file(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("updates-\(UUID().uuidString).jsonl")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try handle.close()
    }

    func testWhatGrokAddsOnItsOwnAfterATurnIsNotAChange() throws {
        let url = try file(user("hello") + answer("hi"))
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try XCTUnwrap(FileStamp(of: url)).size
        XCTAssertTrue(SessionStore.growth(of: url, since: size).isQuiet)
        // The tail of the answer, the end of the turn, a title: all written late.
        try append(answer(" there") + record(["sessionUpdate": "turn_completed"], method: "_x.ai/session/update"), to: url)
        let later = SessionStore.growth(of: url, since: size)
        XCTAssertTrue(later.isQuiet)
        XCTAssertEqual(later.end, try XCTUnwrap(FileStamp(of: url)).size)
    }

    func testAQuestionAskedElsewhereIsAChange() throws {
        let url = try file(user("hello") + answer("hi"))
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try XCTUnwrap(FileStamp(of: url)).size
        try append(user("asked in the terminal") + answer("done"), to: url)
        let growth = SessionStore.growth(of: url, since: size)
        XCTAssertFalse(growth.isQuiet)
        XCTAssertEqual(growth.asked, 1)
        XCTAssertEqual(growth.rewinds, 0)
    }

    func testACutMadeElsewhereIsAChange() throws {
        let url = try file(user("hello") + answer("hi"))
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try XCTUnwrap(FileStamp(of: url)).size
        try append(record(["sessionUpdate": "rewind_marker", "target_prompt_index": 0], method: "_x.ai/session/update"), to: url)
        let growth = SessionStore.growth(of: url, since: size)
        XCTAssertFalse(growth.isQuiet)
        XCTAssertEqual(growth.rewinds, 1)
        XCTAssertEqual(growth.asked, 0)
    }

    func testAShorterFileIsNotTheFileThatWasRead() throws {
        let url = try file(user("hello") + answer("hi"))
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try XCTUnwrap(FileStamp(of: url)).size
        try Data(user("x").utf8).write(to: url)
        XCTAssertTrue(SessionStore.growth(of: url, since: size).replaced)
        XCTAssertFalse(SessionStore.growth(of: url, since: size).isQuiet)
    }

    func testALineCaughtHalfWrittenIsLookedAtAgain() throws {
        let url = try file(user("hello"))
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try XCTUnwrap(FileStamp(of: url)).size
        let question = user("asked in the terminal")
        try append(String(question.prefix(40)), to: url)
        let first = SessionStore.growth(of: url, since: size)
        XCTAssertTrue(first.isQuiet)
        XCTAssertEqual(first.end, size, "nothing whole was added, so nothing counts as read")
        try append(String(question.dropFirst(40)), to: url)
        XCTAssertEqual(SessionStore.growth(of: url, since: first.end).asked, 1)
    }

    func testManyPiecesAppliedTogetherComeOutAsAppliedOneByOne() {
        let pieces: [[String: Any]] = (0..<50).map {
            ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "word\($0) "]]
        }
        var together = Workspace()
        together.applyLiveUpdates(pieces, sessionID: "s")
        var apart = Workspace()
        for piece in pieces { apart.applyLiveUpdate(piece, sessionID: "s") }
        XCTAssertEqual(together.transcripts["s"], apart.transcripts["s"])
        XCTAssertEqual(together.transcripts["s"]?.entries.count, 1)
    }
}

final class ChangedFilesTests: XCTestCase {
    private func edit(_ id: String, path: String?, status: String, fresh: Bool = true) -> [String: Any] {
        var update: [String: Any] = [
            "sessionUpdate": fresh ? "tool_call" : "tool_call_update", "toolCallId": id, "status": status,
        ]
        if fresh {
            update["title"] = "search_replace"
            update["kind"] = "edit"
        }
        if let path { update["rawInput"] = ["file_path": path, "old_string": "a", "new_string": "b"] }
        return update
    }

    func testTheListFollowsEveryChangeToACall() {
        var transcript = Transcript()
        transcript.appendUserTurn("change things")
        transcript.apply(update: edit("t1", path: "/w/a.swift", status: "pending"))
        XCTAssertEqual(transcript.changedFiles, [], "nothing has been changed until the call finishes")
        transcript.apply(update: edit("t1", path: nil, status: "completed", fresh: false))
        XCTAssertEqual(transcript.changedFiles, ["/w/a.swift"])
        // The path arrives, or changes, with no change of status or of length.
        transcript.apply(update: edit("t2", path: nil, status: "completed"))
        XCTAssertEqual(transcript.changedFiles, ["/w/a.swift"])
        transcript.apply(update: edit("t2", path: "/w/b.swift", status: "completed", fresh: false))
        XCTAssertEqual(transcript.changedFiles, ["/w/a.swift", "/w/b.swift"])
        transcript.apply(update: edit("t2", path: "/w/c.swift", status: "completed", fresh: false))
        XCTAssertEqual(transcript.changedFiles, ["/w/a.swift", "/w/c.swift"])
        // The same file twice is listed once.
        transcript.apply(update: edit("t3", path: "/w/a.swift", status: "completed"))
        XCTAssertEqual(transcript.changedFiles, ["/w/a.swift", "/w/c.swift"])
    }

    func testCuttingTheConversationTakesItsChangesOffTheList() {
        var transcript = Transcript(entries: [TimelineEntry(id: "u0", kind: .user, text: "one", promptIndex: 0)])
        transcript.apply(update: edit("t1", path: "/w/a.swift", status: "completed"))
        transcript.apply(update: ["sessionUpdate": "turn_completed"])
        transcript.apply(update: [
            "sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "two"], "_meta": ["promptIndex": 1],
        ])
        transcript.apply(update: edit("t2", path: "/w/b.swift", status: "completed"))
        XCTAssertEqual(transcript.changedFiles, ["/w/a.swift", "/w/b.swift"])
        XCTAssertTrue(transcript.rewind(toPrompt: 1))
        XCTAssertEqual(transcript.changedFiles, ["/w/a.swift"])
        // A transcript built from entries knows the same.
        XCTAssertEqual(Transcript(entries: transcript.entries).changedFiles, ["/w/a.swift"])
    }
}

final class SavedStateTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("grok-desk"), withIntermediateDirectories: true)
        return url
    }

    func testAMissingFileIsAnOrdinaryFirstLaunch() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        XCTAssertEqual(DeskStore.readSavedState(grokHome: home).state, .fine)
        XCTAssertTrue(DeskStore.save(Workspace(pinnedSessionIDs: ["a"]), grokHome: home))
        XCTAssertEqual(DeskStore.readOpenSet(grokHome: home).pinnedSessionIDs, ["a"])
    }

    func testAFileThatCannotBeOpenedIsNeverWrittenOver() throws {
        let home = try home()
        let url = DeskStore.openSetURL(grokHome: home)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: home)
        }
        let precious = "{\"pinnedSessionIDs\":[\"keep-me\"]}"
        try Data(precious.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

        let loaded = DeskStore.load(grokHome: home, loadTranscripts: false, projects: [])
        XCTAssertEqual(loaded.savedState, .blocked)
        var changed = loaded
        changed.pinnedSessionIDs = ["something-else"]
        XCTAssertFalse(DeskStore.save(changed, grokHome: home), "an unreadable file must be left as it is")
        // Even a workspace that does not know the file was unreadable is refused at the moment of writing.
        XCTAssertFalse(DeskStore.save(Workspace(pinnedSessionIDs: ["x"]), grokHome: home))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), precious)
    }

    func testAFileThatCannotBeUnderstoodIsCopiedAsideBeforeAnythingReplacesIt() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = DeskStore.openSetURL(grokHome: home)
        let broken = "{\"pinnedSessionIDs\":[\"a\"],"
        try Data(broken.utf8).write(to: url)
        let first = DeskStore.unreadableOpenSetURL(grokHome: home)
        XCTAssertEqual(DeskStore.readSavedState(grokHome: home).state, .setAside(path: first.path))
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), broken)
        // Reading it again does not make a second copy of the same thing.
        XCTAssertEqual(DeskStore.readSavedState(grokHome: home).state, .setAside(path: first.path))

        // A later, different breakage does not take the place of the first copy.
        let other = "not json at all"
        try Data(other.utf8).write(to: url)
        guard case .setAside(let second) = DeskStore.readSavedState(grokHome: home).state else {
            return XCTFail("the second broken file was not kept")
        }
        XCTAssertNotEqual(second, first.path)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: second), encoding: .utf8), other)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), broken)
    }

    func testWhenTheCopyCannotBeMadeTheFileIsLeftAlone() throws {
        let home = try home()
        let folder = home.appendingPathComponent("grok-desk")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: home)
        }
        let url = DeskStore.openSetURL(grokHome: home)
        let broken = "{\"customTitles\":"
        try Data(broken.utf8).write(to: url)
        // The folder can be read but nothing can be added to it.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        XCTAssertEqual(DeskStore.readSavedState(grokHome: home).state, .blocked)
        XCTAssertFalse(DeskStore.save(Workspace(), grokHome: home))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), broken)
    }

    func testSettingsThatCannotBeUnderstoodAreCopiedAsideBeforeTheyAreReplaced() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        DeskPreferences().save(grokHome: home)
        let folder = home.appendingPathComponent("grok-desk")
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let broken = "{\"fontSize\":"
        try Data(broken.utf8).write(to: file)
        // Reading falls back to the defaults and touches nothing.
        XCTAssertEqual(DeskPreferences.load(grokHome: home), DeskPreferences())
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), broken)
        // The first change is what would write over it, so that is when the copy is made.
        DeskPreferences().settingFontSize(17).save(grokHome: home)
        let copy = file.deletingPathExtension().appendingPathExtension("unreadable.json")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), broken)
        XCTAssertEqual(DeskPreferences.load(grokHome: home).fontSize, 17)
    }

    func testSettingsAreLeftAloneWhenTheCopyCannotBeMade() throws {
        let home = try home()
        let folder = home.appendingPathComponent("grok-desk")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: home)
        }
        DeskPreferences().save(grokHome: home)
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let broken = "not settings"
        try Data(broken.utf8).write(to: file)
        // Nothing can be added to the folder, so no copy can be kept.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        DeskPreferences().settingFontSize(17).save(grokHome: home)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), broken)
    }

    func testARecoveryCopyNeverReplacesAnEarlierOne() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = home.appendingPathComponent("grok-desk/thing.unreadable.json")
        // Several different broken files within the same second.
        var kept: [URL] = []
        for number in 1...6 {
            kept.append(try XCTUnwrap(RecoveryCopy.keep(Data("broken \(number)".utf8), as: first)))
        }
        XCTAssertEqual(Set(kept.map(\.path)).count, 6, "each copy has a place of its own")
        for (number, url) in kept.enumerated() {
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "broken \(number + 1)")
        }
        // The same contents again are already kept, and are not kept twice.
        XCTAssertEqual(RecoveryCopy.keep(Data("broken 3".utf8), as: first), kept[2])
    }
}

final class DuplicateSessionTests: XCTestCase {
    private func session(_ home: URL, group: String, id: String, cwd: String, title: String, updated: String) throws -> URL {
        let url = home.appendingPathComponent("sessions/\(group)/\(id)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let summary: [String: Any] = [
            "info": ["id": id, "cwd": cwd], "generated_title": title, "num_messages": 2, "updated_at": updated,
        ]
        try JSONSerialization.data(withJSONObject: summary).write(to: url.appendingPathComponent("summary.json"))
        return url
    }

    // A session folder copied into another project keeps its name, which is
    // its id. Both were listed, and moving the copy to the Trash took the
    // original, because a session was looked up by id alone.
    func testASessionCopiedIntoAnotherProjectIsListedOnce() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let original = try session(home, group: "%2Ftmp%2Falpha", id: "same-id", cwd: "/tmp/alpha", title: "Original", updated: "2026-11-10T00:00:00Z")
        let copy = try session(home, group: "%2Ftmp%2Fbeta", id: "same-id", cwd: "/tmp/beta", title: "Copy", updated: "2026-11-12T00:00:00Z")
        _ = try session(home, group: "%2Ftmp%2Falpha", id: "other", cwd: "/tmp/alpha", title: "Other", updated: "2026-11-11T00:00:00Z")

        let projects = SessionStore.projects(in: home)
        let listed = projects.flatMap { project in project.sessions.map { (project, $0) } }
        XCTAssertEqual(listed.filter { $0.1.id == "same-id" }.count, 1)
        // The one in use is the one touched last.
        let (project, kept) = try XCTUnwrap(listed.first { $0.1.id == "same-id" })
        XCTAssertEqual(kept.title, "Copy")
        XCTAssertEqual(project.directory, "/tmp/beta")
        // And that is the one a move to the Trash would take: never the other.
        let folder = try XCTUnwrap(SessionStore.folder(grokHome: home, session: kept, in: project))
        XCTAssertEqual(folder.standardizedFileURL.path, copy.standardizedFileURL.path)
        XCTAssertNotEqual(folder.standardizedFileURL.path, original.standardizedFileURL.path)
        XCTAssertEqual(projects.flatMap(\.sessions).map(\.id).sorted(), ["other", "same-id"])
    }
}

/// The connection to the agent, where the second review found it left half open.
final class ConnectionTests: XCTestCase {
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

    func testAMessageTurnedAwayBeforeItWasWrittenSaysItNeverArrived() async throws {
        // Room for the handshake and a short message, not for a long one.
        let (client, log) = try startPeer(configure: { $0.writeLimit = 2000 })
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: String(repeating: "long ", count: 1000))
            XCTFail("the message is longer than may wait to be written")
        } catch let error as Undelivered {
            XCTAssertEqual(error.reason, .stalled)
        }
        // The agent is still there and never heard of it.
        XCTAssertTrue(client.isRunning)
        let points = try await client.rewindPoints(sessionID: session.sessionID)
        XCTAssertEqual(points, [])
        XCTAssertFalse(try String(contentsOf: log, encoding: .utf8).contains("long long"))
    }

    func testAMessageToAnAgentThatHasGoneSaysItNeverArrived() async throws {
        let (client, _) = try startPeer()
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        client.stop()
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: "hello")
            XCTFail("there is no agent")
        } catch let error as Undelivered {
            XCTAssertEqual(error.reason, .notRunning)
        }
    }

    func testAMessageTheAgentTookAndThenDiedOnIsNotCalledUndelivered() async throws {
        let (client, _) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: "die leaving child")
            XCTFail("the agent is gone")
        } catch let error as ACPError {
            // It was written in full and read; what became of it is not known.
            XCTAssertEqual(error, .notRunning)
        }
    }

    func testAnAgentThatShutsItsOutputButStaysAliveIsGivenUpAndEnded() async throws {
        let (client, _) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let pid = try XCTUnwrap(client.processID)
        do {
            _ = try await client.prompt(sessionID: session.sessionID, text: "close output")
            XCTFail("nothing more can come from it")
        } catch let error as ACPError {
            XCTAssertEqual(error, .notRunning)
        }
        // Not taken for running, so the next message starts a fresh one rather
        // than failing on this one for ever; and not left behind either.
        XCTAssertFalse(client.isRunning)
        let gone = await waitUntil(ACPClient.killAfter + 3) { self.isGone(pid) }
        XCTAssertTrue(gone, "an agent with no output was left running")
    }

    func testAnAnswerThatCannotBeWrittenFailsTheTurnInsteadOfLeavingItToHang() async throws {
        let (client, _) = try startPeer()
        defer { client.stop() }
        let request = Box<PermissionRequest?>(nil)
        client.onPermission = { asked in request.mutate { $0 = asked } }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let pid = try XCTUnwrap(client.processID)
        // The agent asks, then shuts its input while staying alive with its output open.
        let turn = Task { try await client.prompt(sessionID: session.sessionID, text: "ask, then close input") }
        let asked = await waitUntil(5) { request.value != nil }
        XCTAssertTrue(asked)
        try await Task.sleep(nanoseconds: 300_000_000)
        try client.respond(to: try XCTUnwrap(request.value), allow: true)
        let began = Date()
        do {
            _ = try await turn.value
            XCTFail("the answer never reached the agent")
        } catch let error as ACPError {
            XCTAssertEqual(error, .notRunning)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        XCTAssertFalse(client.isRunning)
        let gone = await waitUntil(ACPClient.killAfter + 3) { self.isGone(pid) }
        XCTAssertTrue(gone)
    }

    func testQuittingEndsAgentsThatIgnoreBeingAskedBeforeItReturns() async throws {
        let (stubborn, _) = try startPeer(environment: ["ACP_PEER_IGNORE_TERM": "1"])
        let (ordinary, _) = try startPeer()
        _ = try await stubborn.initialize()
        _ = try await ordinary.initialize()
        let session = try await stubborn.newSession(cwd: "/tmp")
        // Hung as well as deaf to the request to exit.
        let turn = Task { try? await stubborn.prompt(sessionID: session.sessionID, text: "stop reading") }
        try await Task.sleep(nanoseconds: 300_000_000)
        let pids = [try XCTUnwrap(stubborn.processID), try XCTUnwrap(ordinary.processID)]
        let began = Date()
        await Task.detached { ACPClient.stopAll([stubborn, ordinary], within: 1) }.value
        XCTAssertLessThan(Date().timeIntervalSince(began), 2.5)
        // Gone by the time it returns, give or take the moment the system takes to clear them away.
        let gone = await waitUntil(1) { pids.allSatisfy(self.isGone) }
        XCTAssertTrue(gone, "an agent outlived the quit")
        _ = await turn.value
    }

    func testStoppingAndWaitingReturnsOnlyOnceTheProcessHasGone() async throws {
        let (client, _) = try startPeer(environment: ["ACP_PEER_IGNORE_TERM": "1"])
        _ = try await client.initialize()
        let pid = try XCTUnwrap(client.processID)
        await client.stopAndWait()
        let gone = await waitUntil(0.5) { self.isGone(pid) }
        XCTAssertTrue(gone)
    }

    func testACutThatTakesTooLongTimesOutWhileTheAgentStillMeansToMakeIt() async throws {
        let (client, log) = try startPeer(environment: ["ACP_PEER_REWIND_DELAY": "1.5"])
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let turn = Task { try? await client.prompt(sessionID: session.sessionID, text: "stream 2") }
        _ = await turn.value
        do {
            _ = try await client.rewind(sessionID: session.sessionID, promptIndex: 0, timeout: 0.3)
            XCTFail("the cut takes longer than it was given")
        } catch let error as ACPError {
            XCTAssertEqual(error, .timeout)
        }
        // This is why the app ends the process on such a failure: left alone,
        // the agent goes on to make the cut after the app has given up on it.
        await client.stopAndWait()
        let recorded = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(recorded.contains("\"rewind\""), "the cut was made after the agent was ended")
    }

    func testATurnThatEndsOddlyIsReportedAsItIs() async throws {
        let (client, _) = try startPeer()
        defer { client.stop() }
        _ = try await client.initialize()
        let session = try await client.newSession(cwd: "/tmp")
        let odd = try await client.prompt(sessionID: session.sessionID, text: "odd ending")
        XCTAssertEqual(odd.stopReason, "garbage")
        XCTAssertFalse(odd.ranToItsEnd)
        let limit = try await client.prompt(sessionID: session.sessionID, text: "limit ending")
        XCTAssertEqual(limit.stopReason, "max_tokens")
        XCTAssertFalse(limit.ranToItsEnd)
    }
}
