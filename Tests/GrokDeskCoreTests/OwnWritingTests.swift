import XCTest
@testable import GrokDeskCore

/// Whose a turn found in a session's history is.
///
/// Three rules were tried and found wanting before this one. By number:
/// the app's own cut, written a moment late, was taken for somebody
/// else's. By having asked: a message Grok turned down excused any
/// question at all. By words: the same words asked elsewhere were taken
/// for the app's own, and a command Grok records in other words was not.
/// Real Grok (1.0.77) gives every turn an id, says it on everything the
/// turn streams and in its answer, and writes it into the history; so a
/// turn is the app's own when its id is one the app's agent has said.
final class OwnWritingTests: XCTestCase {
    private func record(_ update: [String: Any], method: String = "session/update") -> String {
        let object: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": ["sessionId": "s", "update": update]]
        return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)! + "\n"
    }

    private func user(_ text: String, _ meta: [String: Any]) -> String {
        record(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": text], "_meta": meta])
    }

    private func answer(_ text: String, prompt: String?) -> String {
        var update: [String: Any] = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]]
        if let prompt { update["_meta"] = ["promptId": prompt] }
        return record(update)
    }

    private func end(_ prompt: String?) -> String {
        var update: [String: Any] = ["sessionUpdate": "turn_completed", "stop_reason": "end_turn"]
        if let prompt { update["prompt_id"] = prompt }
        return record(update, method: "_x.ai/session/update")
    }

    private func cutMarker(_ target: Int) -> String {
        record(["sessionUpdate": "rewind_marker", "target_prompt_index": target], method: "_x.ai/session/update")
    }

    private func growth(_ text: String, since: Int = 0) throws -> HistoryGrowth {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(text.utf8).write(to: url)
        return SessionStore.growth(of: url, since: since)
    }

    // The records as real Grok writes them: a message, a command it handled
    // itself, a turn it started on its own, and a turn still running.
    func testEachQuestionIsReadWithTheIdOfTheTurnItBegan() throws {
        let first = user("Reply with exactly: ok", ["promptIndex": 0]) + answer("ok", prompt: "p-1") + end("p-1")
        let host = user("/context", ["hostTurn": true]) + end("p-2")
        let own = user("<system-reminder>\nWhile you were idle", ["promptIndex": 1, "syntheticPrompt": true, "hideFromScrollback": true])
            + answer("tick", prompt: "subagent-completed-9") + end("subagent-completed-9")
        let running = user("still being answered", ["promptIndex": 2])
        let found = try growth(first + host + own + running)
        XCTAssertEqual(found.questions.map(\.promptID), ["p-1", "p-2", "subagent-completed-9", nil])
        XCTAssertEqual(found.questions.map(\.ended), [true, true, true, false])
        XCTAssertEqual(found.questions.map(\.synthetic), [false, false, true, false])
        XCTAssertEqual(found.questions.map(\.number), [0, nil, 1, 2])
        XCTAssertEqual(found.questions.map(\.start), [
            0, first.utf8.count, (first + host).utf8.count, (first + host + own).utf8.count,
        ])
        // A turn's id is taken from its end when nothing it streamed said it.
        let silent = try growth(user("/context", ["hostTurn": true]) + end("p-7"))
        XCTAssertEqual(silent.questions.first?.promptID, "p-7")
        // What follows a turn's end belongs to no question.
        let after = try growth(user("one", ["promptIndex": 0]) + end(nil) + answer("late", prompt: "p-9"))
        XCTAssertEqual(after.questions.map(\.promptID), [nil])
    }

    func testATurnIsTheAppsOwnWhenItsIdIs() throws {
        let found = try growth(user("yes", ["promptIndex": 4]) + answer("ok", prompt: "p-1") + end("p-1"))
        var own = OwnWriting(prompts: ["p-1"])
        XCTAssertEqual(own.judge(found), .own)
        // The same words, asked by something else: another turn, another id.
        var other = OwnWriting(prompts: ["p-2"])
        XCTAssertEqual(other.judge(found), .foreign)
        // Nothing asked and nothing cut is always the app's own.
        var nothing = OwnWriting()
        XCTAssertEqual(nothing.judge(HistoryGrowth(end: 30)), .own)
        XCTAssertEqual(nothing.judge(HistoryGrowth(end: 0, replaced: true)), .foreign)
    }

    // Fourth and fifth reviews: a message Grok turned down without
    // recording it must not excuse a question asked elsewhere, whatever its
    // words. The turn that failed has no id the app ever learned.
    func testAMessageThatFailedExcusesNothing() throws {
        let elsewhere = try growth(user("continue", ["promptIndex": 7]) + answer("ok", prompt: "p-other") + end("p-other"))
        var afterFailure = OwnWriting(prompts: ["p-earlier"])
        XCTAssertEqual(afterFailure.judge(elsewhere), .foreign)
        // Nor does a question whose turn was cut short, with no id at all.
        let cutShort = try growth(user("continue", ["promptIndex": 7]))
        XCTAssertEqual(afterFailure.judge(cutShort), .foreign)
        let ended = try growth(user("continue", ["promptIndex": 7]) + end(nil))
        XCTAssertEqual(afterFailure.judge(ended), .foreign)
    }

    // Found by asking real Grok: it records `/loop 20s ...` in other words
    // (the text of the skill), and a command it handles itself a moment
    // late and without a number. Both are the app's own by their turn's id.
    func testWordsAndNumbersDoNotDecide() throws {
        let expanded = try growth(user("# /loop -- schedule a recurring prompt", ["promptIndex": 1]) + answer("Scheduled.", prompt: "p-5") + end("p-5"))
        var own = OwnWriting(prompts: ["p-5"], awaited: ["p-5"])
        XCTAssertEqual(own.judge(expanded), .own)
        XCTAssertTrue(own.isEmpty, "the turn that was waited for has been seen")
        let host = try growth(user("/context", ["hostTurn": true]) + end("p-6"))
        var command = OwnWriting(prompts: ["p-6"], awaited: ["p-6"])
        XCTAssertEqual(command.judge(host), .own)
        // Typed in Grok's own terminal: the same record, under an id the app never heard.
        var none = OwnWriting(prompts: ["p-5"])
        XCTAssertEqual(none.judge(host), .foreign)
    }

    // A turn that is waited for and is not in the file yet stays waited for.
    func testWhatIsWaitedForStaysWaitedForUntilItIsThere() throws {
        var own = OwnWriting(prompts: ["p-6"], awaited: ["p-6"], rewinds: [3])
        XCTAssertEqual(own.judge(HistoryGrowth(end: 100)), .own)
        XCTAssertEqual(own.awaited, ["p-6"])
        XCTAssertEqual(own.rewinds, [3])
        XCTAssertFalse(own.isEmpty)
        XCTAssertEqual(own.judge(try growth(cutMarker(3))), .own)
        XCTAssertEqual(own.rewinds, [])
        // A second cut at the same message is somebody else's.
        var again = OwnWriting(rewinds: [3])
        XCTAssertEqual(again.judge(try growth(cutMarker(3) + cutMarker(3))), .foreign)
        XCTAssertEqual(again.rewinds, [3], "a refusal changes nothing")
        var elsewhere = OwnWriting()
        XCTAssertEqual(elsewhere.judge(try growth(cutMarker(2))), .foreign)
    }

    // Found by asking real Grok: `/loop` and background agents make Grok
    // start turns of its own, with a note to itself for a question. In a
    // process of this app's they are the app's own, and must not be taken
    // for the session having been continued somewhere else: that ended the
    // process, and the loop with it.
    func testATurnGrokStartedItselfInThisAppsProcessIsItsOwn() throws {
        let note = user("<system-reminder>\nWhile you were idle", ["promptIndex": 2, "syntheticPrompt": true, "hideFromScrollback": true])
        let done = note + answer("tick", prompt: "subagent-completed-1") + end("subagent-completed-1")
        // The agent said the id as it streamed the turn.
        var own = OwnWriting(prompts: ["subagent-completed-1"])
        XCTAssertEqual(own.judge(try growth(done)), .own)
        // Still running, and nothing in the file says its id yet. The
        // file cannot say whose process it is in: that is left open, with
        // the place it begins, for whoever knows what this app's agent is doing.
        let before = user("hello", ["promptIndex": 1]) + answer("hi", prompt: "p-1") + end("p-1")
        var early = OwnWriting(prompts: ["p-1"])
        XCTAssertEqual(early.judge(try growth(before + note)), .pending(before.utf8.count))
        // Finished under an id the app's agent never said: another process's loop.
        var other = OwnWriting(prompts: ["p-1"])
        XCTAssertEqual(other.judge(try growth(before + done)), .foreign)
        // A message somebody typed is never left pending, running agent or not.
        var typed = OwnWriting(prompts: ["p-1"])
        XCTAssertEqual(typed.judge(try growth(before + user("typed elsewhere", ["promptIndex": 2]))), .foreign)
    }

    // Two processes at one session each give their next message the same
    // number. Sixth review: these were read as one question, under
    // the first one's turn, and the other process's turn was passed over.
    func testTheSameNumberFromTwoProcessesIsTwoQuestions() throws {
        let both = try growth(user("mine", ["promptIndex": 4]) + answer("ok", prompt: "p-1") + end("p-1")
            + user("theirs", ["promptIndex": 4]) + answer("ok", prompt: "p-2") + end("p-2"))
        XCTAssertEqual(both.questions.map(\.words), ["mine", "theirs"])
        XCTAssertEqual(both.questions.map(\.promptID), ["p-1", "p-2"])
        var own = OwnWriting(prompts: ["p-1"])
        XCTAssertEqual(own.judge(both), .foreign)
        // The second begun before the first had ended.
        let overlapping = try growth(user("mine", ["promptIndex": 4]) + answer("o", prompt: "p-1")
            + user("theirs", ["promptIndex": 4]) + answer("k", prompt: "p-1") + answer("ok", prompt: "p-2") + end("p-1") + end("p-2"))
        XCTAssertEqual(overlapping.questions.map(\.words), ["mine", "theirs"])
        var again = OwnWriting(prompts: ["p-1"])
        XCTAssertEqual(again.judge(overlapping), .foreign)
        // Written one straight after the other, so that they read as the
        // pieces of one message: what follows belongs to two turns, and a
        // question like that is nobody's to claim.
        let together = try growth(user("mine", ["promptIndex": 4]) + user("theirs", ["promptIndex": 4])
            + answer("ok", prompt: "p-1") + answer("ok", prompt: "p-2") + end("p-1") + end("p-2"))
        XCTAssertEqual(together.questions.count, 1)
        XCTAssertEqual(together.questions.first?.mixed, true)
        var mixed = OwnWriting(prompts: ["p-1", "p-2"])
        XCTAssertEqual(mixed.judge(together), .foreign)
        // One message in several pieces, one after another, is one question.
        let pieces = try growth(user("with a file", ["promptIndex": 5])
            + record(["sessionUpdate": "user_message_chunk", "content": ["type": "resource_link", "uri": "file:///a", "name": "a"], "_meta": ["promptIndex": 5]])
            + answer("ok", prompt: "p-3") + end("p-3"))
        XCTAssertEqual(pieces.questions.count, 1)
        XCTAssertEqual(pieces.questions.first?.mixed, false)
        // After a cut the number comes round again, and is a new question.
        let after = try growth(user("first", ["promptIndex": 4]) + end("p-1") + cutMarker(4) + user("asked again", ["promptIndex": 4]) + end("p-3"))
        XCTAssertEqual(after.questions.map(\.words), ["first", "asked again"])
        XCTAssertEqual(after.questions.map(\.promptID), ["p-1", "p-3"])
        XCTAssertEqual(after.rewindTargets, [4])
    }

    // Seventh review: two questions written one straight after the
    // other, then the first turn's answer and end, then the second's. The
    // second turn's records come after a turn has ended, with no question
    // of their own, and used to be passed over.
    func testRecordsOfATurnWithNoQuestionOfItsOwnHaveToBeAnsweredFor() throws {
        let both = try growth(user("mine", ["promptIndex": 4]) + user("theirs", ["promptIndex": 4])
            + answer("ok", prompt: "p-1") + end("p-1") + answer("ok", prompt: "p-2") + end("p-2"))
        XCTAssertEqual(both.questions.count, 1)
        XCTAssertEqual(both.strays, ["p-2"])
        var own = OwnWriting(prompts: ["p-1"])
        XCTAssertEqual(own.judge(both), .foreign)
        // The rest of a turn that began before what was added: the app's
        // agent's when the turn is, and somebody else's when it is not.
        let tail = try growth(answer("the rest of it", prompt: "p-7") + end("p-7"))
        XCTAssertEqual(tail.questions.count, 0)
        XCTAssertEqual(tail.strays, ["p-7"])
        var mine = OwnWriting(prompts: ["p-7"])
        XCTAssertEqual(mine.judge(tail), .own)
        var theirs = OwnWriting(prompts: ["p-1"])
        XCTAssertEqual(theirs.judge(tail), .foreign)
        // What a turn writes after its own end, under its own id, is still its own.
        let late = try growth(user("one", ["promptIndex": 0]) + answer("a", prompt: "p-3") + end("p-3") + answer("b", prompt: "p-3"))
        XCTAssertEqual(late.strays, [])
        // Records with no id at all answer to nobody: Grok's afterthoughts.
        let quiet = try growth(end(nil) + record(["sessionUpdate": "session_info_update", "title": "A title"]))
        XCTAssertTrue(quiet.isQuiet)
        XCTAssertEqual(quiet.strays, [])
    }

    // An agent that gives its turns no id: a message is then known by
    // everything that was sent, and only a turn that was answered is looked for.
    func testAnAgentThatGivesNoIdsIsJudgedByWhatWasSent() throws {
        let a = URL(fileURLWithPath: "/tmp/a.txt")
        let b = URL(fileURLWithPath: "/tmp/b.txt")
        func file(_ url: URL, _ number: Int) -> String {
            record(["sessionUpdate": "user_message_chunk", "content": ["type": "resource_link", "name": url.lastPathComponent, "uri": url.absoluteString], "_meta": ["promptIndex": number]])
        }
        let image = record(["sessionUpdate": "user_message_chunk", "content": ["type": "image", "mimeType": "image/png", "data": "AQID"], "_meta": ["promptIndex": 2]])
        let found = try growth(user("Look at  these", ["promptIndex": 2]) + image + file(a, 2) + file(b, 2) + end(nil))
        XCTAssertEqual(found.questions.map(\.parts), [["image", "file:" + a.absoluteString, "file:" + b.absoluteString]])
        let picture = PromptAttachment.image(id: "i", name: "swatch.png", mimeType: "image/png", data: Data([1, 2, 3]))
        var sent = OwnWriting(questions: [.init(text: " Look at these\n", attachments: [.file(b), picture, .file(a)], number: 2)])
        XCTAssertEqual(sent.judge(found), .own, "the order the parts were attached in does not matter")
        XCTAssertTrue(sent.isEmpty)
        var fewer = OwnWriting(questions: [.init(text: "Look at these", attachments: [.file(a)], number: 2)])
        XCTAssertEqual(fewer.judge(found), .foreign)
        var wrongNumber = OwnWriting(questions: [.init(text: "Look at these", attachments: [.file(a), .file(b), picture], number: 3)])
        XCTAssertEqual(wrongNumber.judge(found), .foreign)
        // The same words twice, asked once here: the second is somebody else's.
        var twice = OwnWriting(questions: [.init(words: "yes")])
        XCTAssertEqual(twice.judge(try growth(user("yes", ["promptIndex": 5]) + end(nil) + user("yes", ["promptIndex": 6]) + end(nil))), .foreign)
    }

    // What Grok writes to itself is not shown as something the reader said.
    func testANoteGrokWroteToItselfIsNotShownAsAMessage() {
        var transcript = Transcript()
        func apply(_ update: [String: Any]) { transcript.apply(update: update) }
        apply(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "/loop 60s say tick"], "_meta": ["promptIndex": 0]])
        apply(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Scheduled."]])
        apply(["sessionUpdate": "turn_completed"])
        apply(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "<system-reminder>While you were idle"],
               "_meta": ["promptIndex": 1, "syntheticPrompt": true, "hideFromScrollback": true]])
        apply(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "The first fire replied: tick."]])
        apply(["sessionUpdate": "turn_completed"])
        XCTAssertEqual(transcript.entries.map(\.kind), [.user, .assistant, .assistant])
        XCTAssertEqual(transcript.entries.map(\.text), ["/loop 60s say tick", "Scheduled.", "The first fire replied: tick."])
        // The same as it arrives from a running agent: no note at all, and
        // the end of one turn keeps the next answer apart.
        var live = Transcript()
        live.appendUserTurn("/loop 60s say tick")
        live.apply(update: ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Scheduled."]])
        live.apply(update: ["sessionUpdate": "turn_completed"])
        live.apply(update: ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "The first fire replied: tick."]])
        XCTAssertEqual(live.entries.map(\.text), ["/loop 60s say tick", "Scheduled.", "The first fire replied: tick."])
    }

    // Sixth review: a plan was placed by the last message the reader
    // sent, so the plan of a turn Grok began itself replaced the plan of the
    // turn before it.
    func testAPlanBelongsToTheTurnThatMadeItWhoeverBeganTheTurn() {
        var transcript = Transcript()
        func plan(_ text: String) -> [String: Any] {
            ["sessionUpdate": "plan", "entries": [["content": text, "status": "pending"]]]
        }
        transcript.appendUserTurn("/loop 60s check the build")
        transcript.apply(update: plan("first plan"))
        transcript.apply(update: plan("first plan, revised"))
        transcript.apply(update: ["sessionUpdate": "turn_completed"])
        // A turn of Grok's own: no message of the reader's begins it.
        transcript.apply(update: plan("plan of the first fire"))
        transcript.apply(update: ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Checked."]])
        transcript.apply(update: ["sessionUpdate": "turn_completed"])
        transcript.apply(update: ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "<system-reminder>"],
                                  "_meta": ["promptIndex": 2, "syntheticPrompt": true, "hideFromScrollback": true]])
        transcript.apply(update: plan("plan of the second fire"))
        let plans = transcript.entries.filter { $0.kind == .plan }
        XCTAssertEqual(plans.count, 3)
        XCTAssertTrue(plans[0].text.contains("first plan, revised"))
        XCTAssertTrue(plans[1].text.contains("plan of the first fire"))
        XCTAssertTrue(plans[2].text.contains("plan of the second fire"))
    }

    func testAFolderThatCannotBeLookedAtIsNotGone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(UUID().uuidString)")
        let inner = root.appendingPathComponent("group/session")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("group").path)
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertFalse(SessionStore.isGone(inner))
        XCTAssertTrue(SessionStore.isGone(root.appendingPathComponent("group/other")))
        XCTAssertTrue(SessionStore.isGone(root.appendingPathComponent("nothing/here")))
        // The folder above it will not be entered: it cannot be seen, which
        // is not the same as not being there.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.appendingPathComponent("group").path)
        XCTAssertFalse(SessionStore.isGone(inner))
    }
}
