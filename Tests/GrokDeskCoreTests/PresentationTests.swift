import XCTest
@testable import GrokDeskCore

final class PresentationTests: XCTestCase {
    // MARK: Markdown

    func testMarkdownSplitsHeadingsParagraphsAndRules() {
        let blocks = Markdown.blocks("## Done\n\nFirst line\nsecond line\n\n---\n\nLast.")
        XCTAssertEqual(blocks, [
            .heading(level: 2, text: "Done"),
            .paragraph("First line\nsecond line"),
            .rule,
            .paragraph("Last."),
        ])
    }

    func testMarkdownCodeFenceKeepsBodyAndLanguage() {
        let blocks = Markdown.blocks("Run it:\n```swift\nlet a = 1\n\n# not a heading\n```\nAfter.")
        XCTAssertEqual(blocks, [
            .paragraph("Run it:"),
            .code(language: "swift", text: "let a = 1\n\n# not a heading"),
            .paragraph("After."),
        ])
    }

    func testMarkdownOpenFenceRunsToTheEndWhileStreaming() {
        let blocks = Markdown.blocks("```python\nprint(1)\nprint(2)")
        XCTAssertEqual(blocks, [.code(language: "python", text: "print(1)\nprint(2)")])
    }

    func testMarkdownListsKeepNumbersDepthAndTasks() {
        let source = "- one\n  - nested\n- [x] done\n- [ ] todo\n\n3. third\n4. fourth\n   wrapped"
        let blocks = Markdown.blocks(source)
        XCTAssertEqual(blocks, [
            .list([
                MarkdownListItem(marker: "•", depth: 0, text: "one"),
                MarkdownListItem(marker: "•", depth: 1, text: "nested"),
                MarkdownListItem(marker: "•", depth: 0, text: "done", checked: true),
                MarkdownListItem(marker: "•", depth: 0, text: "todo", checked: false),
                MarkdownListItem(marker: "3.", depth: 0, text: "third"),
                MarkdownListItem(marker: "4.", depth: 0, text: "fourth\nwrapped"),
            ]),
        ])
    }

    func testMarkdownBoldLineIsNotAList() {
        XCTAssertEqual(Markdown.blocks("**Note** this"), [.paragraph("**Note** this")])
    }

    func testMarkdownTableAndQuote() {
        let source = "| Name | Value |\n| --- | :-: |\n| a | `x|y` |\n| b |\n\n> quoted\n> again"
        XCTAssertEqual(Markdown.blocks(source), [
            .table(header: ["Name", "Value"], rows: [["a", "`x|y`"], ["b", ""]]),
            .quote("quoted\nagain"),
        ])
    }

    // MARK: Tool labels

    func testToolPresentationReadsInputFirst() {
        let run = ToolPresentation.make(
            title: "run_terminal_command", kind: "",
            input: #"{"command":"git status\n&& git diff","description":"Check the tree"}"#
        )
        XCTAssertEqual(run.category, .execute)
        XCTAssertEqual(run.verb, "Ran")
        XCTAssertEqual(run.detail, "Check the tree")
        XCTAssertFalse(run.monospaced)

        let bare = ToolPresentation.make(title: "run_terminal_command", kind: "", input: #"{"command":"ls\n-la"}"#)
        XCTAssertEqual(bare.detail, "ls -la")
        XCTAssertTrue(bare.monospaced)

        let read = ToolPresentation.make(title: "read_file", kind: "", input: #"{"target_file":"/work/app/README.md"}"#)
        XCTAssertEqual([read.category.rawValue, read.verb, read.detail], ["read", "Read", "README.md"])

        let edit = ToolPresentation.make(
            title: "search_replace", kind: "",
            input: #"{"file_path":"/work/app/main.swift","old_string":"a","new_string":"b"}"#
        )
        XCTAssertEqual([edit.category.rawValue, edit.verb, edit.detail], ["edit", "Edited", "main.swift"])

        let write = ToolPresentation.make(title: "write", kind: "", input: #"{"file_path":"/work/notes.md","content":"hi"}"#)
        XCTAssertEqual([write.category.rawValue, write.verb, write.detail], ["edit", "Wrote", "notes.md"])

        let fetch = ToolPresentation.make(title: "web_fetch", kind: "", input: #"{"url":"https://www.example.com/docs/a"}"#)
        XCTAssertEqual([fetch.category.rawValue, fetch.detail], ["fetch", "example.com/docs/a"])

        let grep = ToolPresentation.make(title: "grep", kind: "", input: #"{"pattern":"TODO|FIXME","path":"/work"}"#)
        XCTAssertEqual([grep.category.rawValue, grep.verb, grep.detail], ["search", "Searched for", "TODO|FIXME"])

        let plan = ToolPresentation.make(title: "todo_write", kind: "", input: #"{"todos":[]}"#)
        XCTAssertEqual(plan.category, .plan)
    }

    func testToolPresentationFallsBackToTitleAndKind() {
        let read = ToolPresentation.make(title: "Read `/work/app/Package.swift`", kind: "read", input: "")
        XCTAssertEqual([read.category.rawValue, read.detail], ["read", "Package.swift"])

        let run = ToolPresentation.make(title: "Execute `swift build`", kind: "execute", input: "")
        XCTAssertEqual([run.category.rawValue, run.detail], ["execute", "swift build"])

        let other = ToolPresentation.make(title: "scheduler_list", kind: "", input: "{}")
        XCTAssertEqual([other.category.rawValue, other.verb], ["other", "Scheduler list"])
    }

    func testActivitySummaryCountsByKindInOrder() {
        XCTAssertEqual(
            ActivitySummary.text(categories: [.read, .execute, .read, .plan, .edit, .execute, .execute]),
            "Read 2 files, ran 3 commands, edited a file, updated the plan"
        )
        XCTAssertEqual(ActivitySummary.text(categories: [.search]), "Ran a search")
        XCTAssertEqual(ActivitySummary.text(categories: []), "")
    }

    // MARK: Grouping

    func testWorkBetweenMessagesFoldsIntoOneActivityBlock() {
        var transcript = Transcript()
        transcript.appendUserTurn("Fix it")
        transcript.apply(update: ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "Looking."]])
        transcript.apply(update: [
            "sessionUpdate": "tool_call", "toolCallId": "a", "title": "read_file",
            "status": "completed", "rawInput": ["target_file": "/w/a.swift"],
        ])
        transcript.apply(update: [
            "sessionUpdate": "tool_call", "toolCallId": "b", "title": "run_terminal_command",
            "status": "failed", "rawInput": ["command": "swift test"],
        ])
        transcript.apply(update: ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Fixed."]])
        transcript.appendUserTurn("Thanks")

        let blocks = transcript.blocks
        XCTAssertEqual(blocks.count, 4)
        guard case .message(let first) = blocks[0], case .activity(_, let steps) = blocks[1],
              case .message(let reply) = blocks[2], case .message(let last) = blocks[3] else {
            return XCTFail("unexpected block order: \(blocks)")
        }
        XCTAssertEqual(first.kind, .user)
        XCTAssertEqual(steps.map(\.kind), [.thought, .tool, .tool])
        XCTAssertEqual(ActivitySummary.text(for: steps.compactMap(\.tool)), "Read a file, ran a command")
        XCTAssertEqual(steps.compactMap(\.tool).filter(\.didFail).count, 1)
        XCTAssertEqual(reply.text, "Fixed.")
        XCTAssertEqual(last.kind, .user)
        XCTAssertEqual(Set(blocks.map(\.id)).count, blocks.count)
    }

    func testPlanIsItsOwnBlockAndParsesStatuses() {
        var transcript = Transcript()
        transcript.apply(update: [
            "sessionUpdate": "plan",
            "entries": [
                ["content": "Read the code", "status": "completed"],
                ["content": "Write the fix", "status": "in_progress"],
                ["content": "Test", "status": "pending"],
            ],
        ])
        guard case .plan(let entry)? = transcript.blocks.first else { return XCTFail("no plan block") }
        let items = PlanItem.parse(entry.text)
        XCTAssertEqual(items.map(\.text), ["Read the code", "Write the fix", "Test"])
        XCTAssertEqual(items.map(\.status), ["completed", "in_progress", "pending"])
        XCTAssertTrue(items[0].isDone)
        XCTAssertTrue(items[1].isActive)
    }

    // MARK: Preferences

    func testReadingFontDefaultsToSerifAndSurvivesSave() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("gdesk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        XCTAssertEqual(DeskPreferences().proseFont, .serif)
        DeskPreferences().settingProseFont(.sans).save(grokHome: home)
        XCTAssertEqual(DeskPreferences.load(grokHome: home).proseFont, .sans)

        // A file written before the setting existed still loads.
        let url = home.appendingPathComponent("grok-desk").appendingPathComponent("preferences.json")
        try #"{"sidebarHidden":false,"sidebarWidth":300,"collapsedProjects":[],"fontSize":14,"colorMode":"dark"}"#
            .write(to: url, atomically: true, encoding: .utf8)
        let old = DeskPreferences.load(grokHome: home)
        XCTAssertEqual(old.proseFont, .serif)
        XCTAssertEqual(old.colorMode, .dark)
    }
}

final class SessionTitleTests: XCTestCase {
    func testProvisionalTitleIsTheFirstLineOfThePrompt() {
        XCTAssertEqual(SessionStore.provisionalTitle(for: "  \n Fix the login bug\nand add tests"), "Fix the login bug")
        XCTAssertEqual(SessionStore.provisionalTitle(for: "   "), "New session")
        let long = String(repeating: "word ", count: 30)
        let title = SessionStore.provisionalTitle(for: long)
        XCTAssertTrue(title.hasSuffix("…"))
        XCTAssertLessThanOrEqual(title.count, 61)
    }

    func testGeneratedTitleIsReadBackOnceGrokWritesIt() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("gdesk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let session = home.appendingPathComponent("sessions/%2Fwork%2Falpha/abc", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        XCTAssertNil(SessionStore.generatedTitle(grokHome: home, sessionID: "abc"))

        try JSONSerialization.data(withJSONObject: ["info": ["id": "abc"]])
            .write(to: session.appendingPathComponent("summary.json"))
        XCTAssertNil(SessionStore.generatedTitle(grokHome: home, sessionID: "abc"))

        try JSONSerialization.data(withJSONObject: ["info": ["id": "abc"], "generated_title": "Ship the GUI"])
            .write(to: session.appendingPathComponent("summary.json"))
        XCTAssertEqual(SessionStore.generatedTitle(grokHome: home, sessionID: "abc"), "Ship the GUI")
        XCTAssertNil(SessionStore.generatedTitle(grokHome: home, sessionID: "missing"))
    }
}

final class ResumeTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gdesk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ home: URL, cwd: String, id: String, updated: String) throws {
        let folder = home.appendingPathComponent("sessions/\(SessionPaths.encode(cwd))/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["info": ["id": id, "cwd": cwd], "generated_title": id, "updated_at": updated])
            .write(to: folder.appendingPathComponent("summary.json"))
        try #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello \#(id)"}}"#
            .write(to: folder.appendingPathComponent("updates.jsonl"), atomically: true, encoding: .utf8)
    }

    func testRelaunchReturnsToTheSessionThatWasOnScreen() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, cwd: "/work/a", id: "one", updated: "2026-11-01T00:00:00Z")
        try write(home, cwd: "/work/a", id: "two", updated: "2026-11-02T00:00:00Z")
        try write(home, cwd: "/work/b", id: "three", updated: "2026-11-03T00:00:00Z")

        var workspace = DeskStore.load(grokHome: home)
        workspace.openSessionIDs = ["three", "one", "two"]
        workspace.selectedSessionID = "one"
        DeskStore.save(workspace, grokHome: home)

        XCTAssertEqual(DeskStore.load(grokHome: home).selectedSessionID, "one")

        // A new-session draft has nothing selected; the last real selection is kept.
        workspace.selectedSessionID = nil
        DeskStore.save(workspace, grokHome: home)
        XCTAssertEqual(DeskStore.load(grokHome: home).selectedSessionID, "one")
    }

    func testOpenSetWrittenBeforeSelectionWasRecordedOpensTheLatest() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, cwd: "/work/a", id: "one", updated: "2026-11-01T00:00:00Z")
        try write(home, cwd: "/work/a", id: "two", updated: "2026-11-02T00:00:00Z")
        let url = DeskStore.openSetURL(grokHome: home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"openSessionIDs":["one","two"],"pinnedDirectories":[],"sessionOrder":{}}"#
            .write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(DeskStore.load(grokHome: home).selectedSessionID, "two")
    }

    func testSessionListLoadsWithoutReadingHistories() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, cwd: "/work/a", id: "one", updated: "2026-11-01T00:00:00Z")
        let light = DeskStore.load(grokHome: home, loadTranscripts: false)
        XCTAssertEqual(light.openSessionIDs, ["one"])
        XCTAssertTrue(light.transcripts.isEmpty)
        XCTAssertEqual(DeskStore.load(grokHome: home).transcripts["one"]?.assistantText, "hello one")
    }
}

final class GrokConfigTests: XCTestCase {
    func testDefaultEffortIsReadFromGrokConfig() {
        let config = """
        yolo = false
        [models]
        default_reasoning_effort = "xhigh"   # the hardest setting
        """
        XCTAssertEqual(SessionControls.defaultEffort(inConfig: config), "xhigh")
        XCTAssertNil(SessionControls.defaultEffort(inConfig: "yolo = false\n[models]\n"))
        XCTAssertEqual(SessionControls.defaultEffort(inConfig: "default_reasoning_effort='low'"), "low")
    }
}

final class SessionListTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gdesk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ home: URL, cwd: String, id: String, extra: [String: Any] = [:]) throws {
        let folder = home.appendingPathComponent("sessions/\(SessionPaths.encode(cwd))/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var summary: [String: Any] = [
            "info": ["id": id, "cwd": cwd], "generated_title": "Title \(id)",
            "updated_at": "2026-11-01T00:00:00Z", "num_messages": 4, "num_chat_messages": 4,
        ]
        for (key, value) in extra { summary[key] = value }
        try JSONSerialization.data(withJSONObject: summary).write(to: folder.appendingPathComponent("summary.json"))
        try #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"from \#(id)"}}"#
            .write(to: folder.appendingPathComponent("updates.jsonl"), atomically: true, encoding: .utf8)
    }

    func testOnlySessionsAPersonStartedAreListed() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, cwd: "/work/app", id: "mine")
        try write(home, cwd: "/work/app", id: "headless", extra: ["session_kind": "headless"])
        try write(home, cwd: "/work/app", id: "helper", extra: ["session_kind": "subagent"])
        try write(home, cwd: "/work/app", id: "helper-again", extra: ["session_kind": "subagent_resume", "parent_session_id": "helper"])
        try write(home, cwd: "/work/app", id: "helper-fork", extra: ["session_kind": "subagent_fork", "parent_session_id": "mine"])
        try write(home, cwd: "/work/app", id: "never-used", extra: ["num_messages": 0, "num_chat_messages": 0, "generated_title": ""])
        // What Grok really writes for one: the system prompt counted as chat, and a null title.
        try write(home, cwd: "/work/app", id: "never-used-2", extra: [
            "session_kind": "headless", "num_messages": 0, "num_chat_messages": 2,
            "generated_title": NSNull(), "session_summary": "",
        ])
        // A folder that holds nothing but helpers is not a project.
        try write(home, cwd: "/work/helpers-only", id: "h1", extra: ["session_kind": "subagent"])

        let projects = SessionStore.projects(in: home)
        XCTAssertEqual(projects.map(\.directory), ["/work/app"])
        XCTAssertEqual(Set(projects[0].sessions.map(\.id)), ["mine", "headless"])

        let everything = SessionStore.projects(in: home, includeHelpers: true)
        // Helpers come back when asked for; sessions that were never used stay out.
        XCTAssertEqual(everything.flatMap(\.sessions).count, 6)
    }

    func testHelperThatWasOpenBeforeIsDroppedFromTheOpenSet() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, cwd: "/work/app", id: "mine")
        try write(home, cwd: "/work/app", id: "helper", extra: ["session_kind": "subagent"])
        let url = DeskStore.openSetURL(grokHome: home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"openSessionIDs":["helper","mine"],"pinnedDirectories":[],"sessionOrder":{},"selectedSessionID":"helper"}"#
            .write(to: url, atomically: true, encoding: .utf8)
        let workspace = DeskStore.load(grokHome: home)
        XCTAssertEqual(workspace.openSessionIDs, ["mine"])
        XCTAssertEqual(workspace.selectedSessionID, "mine")
    }

    func testWorktreeSessionIsListedUnderItsSourceProject() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, cwd: "/work/app", id: "main")
        try write(home, cwd: "/grok/worktrees/app/2026-10-29-0c4d", id: "tree", extra: [
            "session_kind": "worktree", "source_workspace_dir": "/work/app/",
            "current_model_id": "grok-4.6", "reasoning_effort": "low",
        ])
        let projects = SessionStore.projects(in: home)
        XCTAssertEqual(projects.map(\.directory), ["/work/app"])
        XCTAssertEqual(Set(projects[0].sessions.map(\.id)), ["main", "tree"])
        let tree = try XCTUnwrap(projects[0].sessions.first { $0.id == "tree" })
        XCTAssertEqual(tree.directory, "/grok/worktrees/app/2026-10-29-0c4d")
        XCTAssertEqual(tree.folder, SessionPaths.encode("/grok/worktrees/app/2026-10-29-0c4d"))
        XCTAssertEqual([tree.modelID, tree.effort], ["grok-4.6", "low"])
        // Its history is still read from the worktree's own folder.
        XCTAssertEqual(SessionStore.transcript(grokHome: home, session: tree, in: projects[0]).assistantText, "from tree")
        XCTAssertEqual(DeskStore.load(grokHome: home).projects[0].sessions.count, 2)
    }
}

final class ToolOutcomeTests: XCTestCase {
    private func tool(_ id: String, status: String?, content: Any? = nil) -> [[String: Any]] {
        var update: [String: Any] = ["sessionUpdate": "tool_call_update", "toolCallId": id, "kind": "edit"]
        if let status { update["status"] = status }
        if let content { update["content"] = content }
        return [
            ["sessionUpdate": "tool_call", "toolCallId": id, "title": "write",
             "rawInput": ["file_path": "/w/\(id).txt", "content": "x"]],
            update,
        ]
    }

    func testRejectedAndStoppedCallsAreNotReportedAsDone() {
        var transcript = Transcript()
        // What Grok sends: a rejection is a failure whose content says the user refused.
        let rejection: [[String: Any]] = [["type": "content", "content": ["type": "text", "text": "User rejected the execution for tool `write`"]]]
        let updates = tool("done", status: "completed")
            + tool("declined", status: "failed", content: rejection)
            + tool("broken", status: "failed", content: [["type": "content", "content": ["type": "text", "text": "Old string and new string are the same"]]])
            + tool("stopped", status: nil)
        for update in updates { transcript.apply(update: update) }

        let tools = transcript.tools
        XCTAssertEqual(tools.map(\.outcome), [.done, .declined, .failed, .unfinished])
        XCTAssertEqual(tools[1].output, "User rejected the execution for tool `write`")
        XCTAssertEqual(tools.map(\.didFail), [false, false, true, false])

        let steps = tools.map { (category: $0.presentation.category, outcome: $0.outcome) }
        let after = ActivitySummary.digest(steps, live: false)
        XCTAssertEqual(after.summary, "Made 2 edits")
        XCTAssertEqual([after.failed, after.declined, after.notRun], [1, 1, 1])
        XCTAssertEqual(after.notes, ["1 declined", "1 not run"])

        // While the turn is still going, the unfinished call is in progress, not skipped.
        let during = ActivitySummary.digest(steps, live: true)
        XCTAssertEqual(during.summary, "Made 3 edits")
        XCTAssertEqual(during.notRun, 0)
    }

    func testAStretchWhereNothingRanSaysSo() {
        let declined = ActivitySummary.digest([(category: .edit, outcome: .declined)], live: false)
        XCTAssertEqual(declined.summary, "")
        XCTAssertEqual(declined.headline, "1 step declined")
        XCTAssertEqual(declined.notes, [])

        let stopped = ActivitySummary.digest(
            [(category: .edit, outcome: .unfinished), (category: .execute, outcome: .unfinished)], live: false
        )
        XCTAssertEqual(stopped.headline, "2 steps not run")
    }

    func testIntentNamesACallThatDidNotHappen() {
        let write = ToolPresentation.make(title: "write", kind: "", input: #"{"file_path":"/w/notes.md","content":"hi"}"#)
        XCTAssertEqual([write.verb, write.intent], ["Wrote", "Write"])
        let run = ToolPresentation.make(title: "run_terminal_command", kind: "", input: #"{"command":"mv a b"}"#)
        XCTAssertEqual([run.verb, run.intent], ["Ran", "Run"])
        let read = ToolPresentation.make(title: "read_file", kind: "", input: #"{"target_file":"/w/a.md"}"#)
        XCTAssertEqual(read.intent, "Read")
    }
}

final class FeatureTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gdesk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ home: URL, cwd: String, id: String, title: String, updated: String = "2026-11-01T00:00:00Z") throws {
        let folder = home.appendingPathComponent("sessions/\(SessionPaths.encode(cwd))/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "info": ["id": id, "cwd": cwd], "generated_title": title, "updated_at": updated,
            "num_messages": 2, "head_branch": "main",
        ]).write(to: folder.appendingPathComponent("summary.json"))
    }

    // MARK: Saved session state

    func testPinsArchiveNamesAndModesSurviveAReload() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, cwd: "/work/a", id: "one", title: "First")
        try write(home, cwd: "/work/a", id: "two", title: "Second")

        var workspace = DeskStore.load(grokHome: home)
        workspace.pinnedSessionIDs = ["two"]
        workspace.archivedSessionIDs = ["one"]
        workspace.customTitles = ["two": "My name"]
        workspace.sessionModes = ["two": "default"]
        DeskStore.save(workspace, grokHome: home)

        let again = DeskStore.load(grokHome: home)
        XCTAssertTrue(again.isPinned("two"))
        XCTAssertTrue(again.isArchived("one"))
        XCTAssertEqual(again.sessionModes["two"], "default")
        let two = try XCTUnwrap(again.session(id: "two"))
        XCTAssertEqual(again.title(of: two), "My name")
        XCTAssertEqual(two.title, "Second", "Grok's own title is kept underneath")
        XCTAssertEqual(two.branch, "main")
        XCTAssertEqual(again.project(of: "two")?.directory, "/work/a")
    }

    func testOpenSetFromAnOlderBuildStillLoads() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, cwd: "/work/a", id: "one", title: "First")
        let url = DeskStore.openSetURL(grokHome: home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"openSessionIDs":["one"],"pinnedDirectories":[],"sessionOrder":{}}"#.write(to: url, atomically: true, encoding: .utf8)
        let workspace = DeskStore.load(grokHome: home)
        XCTAssertEqual(workspace.pinnedSessionIDs, [])
        XCTAssertEqual(workspace.customTitles, [:])
    }

    func testNewPreferencesDefaultSensiblyAndRoundTrip() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let fresh = DeskPreferences()
        XCTAssertFalse(fresh.sendsWithCommandReturn)
        XCTAssertEqual(fresh.defaultPermissionMode, "")
        XCTAssertTrue(fresh.notifyWhenDone)
        XCTAssertTrue(fresh.notifyWhenAsked)
        XCTAssertFalse(fresh.keepAwake)
        XCTAssertFalse(fresh.showsHelperSessions)

        fresh.with {
            $0.sendsWithCommandReturn = true
            $0.defaultPermissionMode = "default"
            $0.defaultModel = "grok-4.6"
            $0.keepAwake = true
            $0.expandsWork = true
            $0.notifyWhenDone = false
        }.save(grokHome: home)
        let loaded = DeskPreferences.load(grokHome: home)
        XCTAssertTrue(loaded.sendsWithCommandReturn)
        XCTAssertEqual(loaded.defaultPermissionMode, "default")
        XCTAssertEqual(loaded.defaultModel, "grok-4.6")
        XCTAssertTrue(loaded.keepAwake)
        XCTAssertTrue(loaded.expandsWork)
        XCTAssertFalse(loaded.notifyWhenDone)
        XCTAssertTrue(loaded.notifyWhenAsked)
    }

    // MARK: Messages

    func testPromptBlocksCarryTextImagesAndFiles() {
        let blocks = PromptContent.blocks(text: "  look  ", attachments: [
            .image(id: "1", name: "shot.png", mimeType: "image/png", data: Data([1, 2, 3])),
            .file(URL(fileURLWithPath: "/work/app/README.md")),
        ])
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks[0]["type"] as? String, "text")
        XCTAssertEqual(blocks[0]["text"] as? String, "look")
        XCTAssertEqual(blocks[1]["type"] as? String, "image")
        XCTAssertEqual(blocks[1]["mimeType"] as? String, "image/png")
        XCTAssertEqual(blocks[1]["data"] as? String, "AQID")
        XCTAssertEqual(blocks[2]["type"] as? String, "resource_link")
        XCTAssertEqual(blocks[2]["uri"] as? String, "file:///work/app/README.md")
        XCTAssertEqual(blocks[2]["name"] as? String, "README.md")
        // Attachments alone are a message too.
        XCTAssertEqual(PromptContent.blocks(text: " ", attachments: [.file(URL(fileURLWithPath: "/a.txt"))]).count, 1)
        XCTAssertEqual(PromptAttachment.imageType(forExtension: "JPG"), "image/jpeg")
        XCTAssertNil(PromptAttachment.imageType(forExtension: "pdf"))
    }

    func testStoredAttachmentsJoinTheirMessageAndTurnsStaySeparate() {
        var transcript = Transcript()
        let records: [[String: Any]] = [
            ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "What is this?"]],
            ["sessionUpdate": "user_message_chunk", "content": ["type": "resource_link", "name": "README.md", "uri": "file:///w/README.md"]],
            ["sessionUpdate": "user_message_chunk", "content": ["type": "image", "mimeType": "image/png", "data": "AAAA"]],
            ["sessionUpdate": "turn_completed", "stop_reason": "cancelled"],
            // The turn above ended with no reply. This is a new message, not more of the old one.
            ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "Never mind."]],
            ["method": "session/update", "params": [
                "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "OK."]],
                "_meta": ["totalTokens": 16828],
            ]],
        ]
        for record in records { transcript.apply(record: record) }
        XCTAssertEqual(transcript.entries.map(\.kind), [.user, .user, .assistant])
        XCTAssertEqual(transcript.entries[0].text, "What is this?")
        XCTAssertEqual(transcript.entries[0].attachments, ["README.md", "Image"])
        XCTAssertEqual(transcript.entries[1].text, "Never mind.")
        XCTAssertEqual(transcript.contextTokens, 16828)

        var live = Transcript()
        live.appendUserTurn("", attachments: ["shot.png"])
        XCTAssertEqual(live.entries.first?.attachments, ["shot.png"])
    }

    func testSlashCommandsParseAndNarrowAsYouType() {
        let commands = SlashCommand.parse([
            ["name": "compact", "description": "Compress history", "input": NSNull()],
            ["name": "context", "description": "Show usage"],
            ["name": "always-approve", "description": "Toggle", "input": ["hint": "on|off"]],
            ["description": "no name"],
        ])
        XCTAssertEqual(commands.map(\.name), ["compact", "context", "always-approve"])
        XCTAssertEqual(commands[2].hint, "on|off")
        XCTAssertEqual(SlashCommand.matches(for: "/", in: commands)?.count, 3)
        XCTAssertEqual(SlashCommand.matches(for: "/co", in: commands)?.map(\.name), ["compact", "context"])
        XCTAssertEqual(SlashCommand.matches(for: "/app", in: commands)?.map(\.name), ["always-approve"])
        XCTAssertNil(SlashCommand.matches(for: "hello", in: commands))
        XCTAssertNil(SlashCommand.matches(for: "/compact now", in: commands), "arguments end the search")
    }

    // MARK: Modes, search, export

    func testPermissionModesMapToGrokFlagsAndConfig() {
        XCTAssertEqual(PermissionMode.ask.rawValue, "default")
        XCTAssertEqual(PermissionMode.alwaysApprove.rawValue, "bypassPermissions")
        XCTAssertEqual(PermissionMode.inherit.rawValue, "")
        XCTAssertEqual(PermissionMode.configured(inConfig: "[ui]\npermission_mode = \"always-approve\"  # yes"), .alwaysApprove)
        XCTAssertEqual(PermissionMode.configured(inConfig: "permission_mode = 'ask'"), .ask)
        XCTAssertNil(PermissionMode.configured(inConfig: "yolo = false"))

        let plain = ACPCommand.grokAgentStdio(grokHome: URL(fileURLWithPath: "/tmp/h"), environment: ["HOME": "/x", "PATH": "/usr/bin"])
        XCTAssertEqual(plain.arguments, ["agent", "stdio"])
        let asking = ACPCommand.grokAgentStdio(
            grokHome: URL(fileURLWithPath: "/tmp/h"), environment: ["HOME": "/x", "PATH": "/usr/bin"],
            permissionMode: PermissionMode.ask.rawValue
        )
        XCTAssertEqual(asking.arguments, ["--permission-mode", "default", "agent", "stdio"])
    }

    func testQuickOpenFindsSessionsByAnyWordsAndSkipsArchived() {
        var workspace = Workspace(projects: [
            Project(directory: "/work/atlas-api", encodedName: "a", sessions: [
                SessionInfo(id: "a", title: "Add rate limiting", updatedAt: "2026-11-03", directory: "/work/atlas-api"),
                SessionInfo(id: "b", title: "Fix flaky checkout test", updatedAt: "2026-11-02", directory: "/work/atlas-api"),
            ]),
            Project(directory: "/work/site", encodedName: "s", sessions: [
                SessionInfo(id: "c", title: "Rate card redesign", updatedAt: "2026-11-01", directory: "/work/site"),
            ]),
        ])
        XCTAssertEqual(SessionSearch.hits(query: "", in: workspace).map(\.id), ["a", "b", "c"])
        XCTAssertEqual(SessionSearch.hits(query: "rate", in: workspace).map(\.id), ["c", "a"], "a title that starts with the word comes first")
        XCTAssertEqual(SessionSearch.hits(query: "atlas fix", in: workspace).map(\.id), ["b"])
        XCTAssertTrue(SessionSearch.hits(query: "nothing", in: workspace).isEmpty)
        workspace.customTitles = ["b": "Checkout bug"]
        XCTAssertEqual(SessionSearch.hits(query: "bug", in: workspace).first?.title, "Checkout bug")
        workspace.archivedSessionIDs = ["c"]
        XCTAssertEqual(SessionSearch.hits(query: "rate", in: workspace).map(\.id), ["a"])
    }

    func testConversationExportsAsMarkdownAndListsChangedFiles() {
        var transcript = Transcript()
        transcript.appendUserTurn("Fix it", attachments: ["log.txt"])
        for update in [
            ["sessionUpdate": "tool_call", "toolCallId": "1", "title": "search_replace",
             "rawInput": ["file_path": "/w/a.swift", "old_string": "a", "new_string": "b"]] as [String: Any],
            ["sessionUpdate": "tool_call_update", "toolCallId": "1", "status": "completed"],
            ["sessionUpdate": "tool_call", "toolCallId": "2", "title": "write", "rawInput": ["file_path": "/w/b.swift", "content": "x"]],
            ["sessionUpdate": "tool_call_update", "toolCallId": "2", "status": "failed",
             "content": [["type": "content", "content": ["type": "text", "text": "User rejected the execution for tool `write`"]]]],
            ["sessionUpdate": "plan", "entries": [["content": "Read", "status": "completed"], ["content": "Fix", "status": "pending"]]],
            ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Done.\n\n- one"]],
        ] { transcript.apply(update: update) }

        XCTAssertEqual(transcript.changedFiles, ["/w/a.swift"], "a declined write changed nothing")
        let markdown = transcript.markdown(title: "My session")
        XCTAssertTrue(markdown.hasPrefix("# My session\n\n**You**\n\nFix it\n\n_(attached: log.txt)_"), markdown)
        XCTAssertTrue(markdown.contains("> Edited a file · 1 declined"), markdown)
        XCTAssertTrue(markdown.contains("**Plan**\n\n- [x] Read\n- [ ] Fix"), markdown)
        XCTAssertTrue(markdown.contains("**Grok**\n\nDone.\n\n- one"), markdown)
    }

    func testPromptReportsHowTheTurnEnded() async throws {
        let peer = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("acp_peer.py")
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("gdesk-peer-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: Data())
        let client = ACPClient()
        try client.start(ACPCommand(executable: "/usr/bin/env", arguments: ["python3", peer.path, log.path]))
        defer { client.stop() }
        _ = try await client.initialize()
        let sessionID = try await client.newSession(cwd: "/tmp").sessionID
        let asked = expectation(description: "permission")
        client.onPermission = { _ in asked.fulfill() }
        let turn = Task { try await client.prompt(sessionID: sessionID, blocks: [["type": "text", "text": "hi"]]) }
        await fulfillment(of: [asked], timeout: 5)
        try client.cancel(sessionID: sessionID)
        let result = try await turn.value
        XCTAssertEqual(result.stopReason, "cancelled")
        XCTAssertTrue(result.wasCancelled)
    }
}

final class MentionAndFindTests: XCTestCase {
    func testMentionIsTheLastWordWhenItStartsWithAt() {
        XCTAssertEqual(ProjectFiles.mention(in: "look at @Sour")?.query, "Sour")
        XCTAssertEqual(ProjectFiles.mention(in: "@")?.query, "")
        XCTAssertNil(ProjectFiles.mention(in: "mail me at name@example.com"))
        XCTAssertNil(ProjectFiles.mention(in: "@file.swift and then"))
        XCTAssertNil(ProjectFiles.mention(in: "no mention here"))
        let text = "compare @a.swift with @b"
        let found = ProjectFiles.mention(in: text)
        XCTAssertEqual(found?.query, "b")
        XCTAssertEqual(found.map { String(text[$0.range]) }, "@b")
    }

    func testFilesRankNameStartThenNameThenPath() {
        let files = ["docs/app.md", "Sources/App/Model.swift", "Sources/Core/AppModel.swift", "App.swift", "README.md"]
        XCTAssertEqual(
            ProjectFiles.matches(for: "app", in: files),
            ["App.swift", "docs/app.md", "Sources/Core/AppModel.swift", "Sources/App/Model.swift"]
        )
        XCTAssertEqual(ProjectFiles.matches(for: "", in: files, limit: 2), ["docs/app.md", "Sources/App/Model.swift"])
        XCTAssertEqual(ProjectFiles.matches(for: "zzz", in: files), [])
    }

    func testListingSkipsBuildOutputAndDoesNotFollowLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in ["Sources/App", "node_modules/pkg", ".git/objects"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in ["README.md", "Sources/App/Main.swift", "node_modules/pkg/index.js", ".git/objects/ab", ".gitignore"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(file))
        }
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Sources/loop"),
            withDestinationURL: root
        )
        XCTAssertEqual(
            ProjectFiles.list(in: root.path),
            [".gitignore", "README.md", "Sources/loop", "Sources/App/Main.swift"]
        )
        XCTAssertEqual(ProjectFiles.list(in: root.path, limit: 2).count, 2)
    }

    func testFindLooksInMessagesAndInTheWorkBetweenThem() {
        var transcript = Transcript(entries: [
            TimelineEntry(id: "u1", kind: .user, text: "Add rate limiting"),
            TimelineEntry(id: "t1", kind: .tool, text: "", tool: ToolCard(
                id: "c1", title: "run_terminal_cmd", input: "{\"command\":\"swift test\"}", output: "12 passed", status: "completed"
            )),
            TimelineEntry(id: "a1", kind: .assistant, text: "Rate limiting is in."),
        ])
        transcript.contextTokens = 0
        let blocks = transcript.blocks
        XCTAssertEqual(TranscriptSearch.hits("RATE LIMIT", in: blocks), ["u1", "a1"])
        XCTAssertEqual(TranscriptSearch.hits("swift test", in: blocks), ["activity-t1"])
        XCTAssertEqual(TranscriptSearch.hits("12 passed", in: blocks), ["activity-t1"])
        XCTAssertEqual(TranscriptSearch.hits("  ", in: blocks), [])
        XCTAssertEqual(TranscriptSearch.hits("nowhere", in: blocks), [])
    }

    func testSessionFolderIsOnlyEverInsideTheSessionsFolder() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("sessions/%2Ftmp%2Fproj/s-1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("summary.json"))
        let project = Project(directory: "/tmp/proj", encodedName: "%2Ftmp%2Fproj", sessions: [])
        func info(_ id: String, folder: String = "") -> SessionInfo {
            SessionInfo(id: id, title: "", updatedAt: "", directory: "/tmp/proj", folder: folder)
        }
        XCTAssertEqual(
            SessionStore.folder(grokHome: home, session: info("s-1"), in: project)?.standardizedFileURL.path,
            folder.standardizedFileURL.path
        )
        XCTAssertNil(SessionStore.folder(grokHome: home, session: info("missing"), in: project))
        XCTAssertNil(SessionStore.folder(grokHome: home, session: info(".."), in: project))
        XCTAssertNil(SessionStore.folder(grokHome: home, session: info("s-1", folder: "../.."), in: project))
        XCTAssertNil(SessionStore.folder(grokHome: home, session: info("a/b"), in: project))
    }
}

final class SessionNoticeTests: XCTestCase {
    func testTokenCountsAreShortened() {
        XCTAssertEqual(SessionNotice.short(980), "980")
        XCTAssertEqual(SessionNotice.short(16482), "16.5k")
        XCTAssertEqual(SessionNotice.short(256000), "256k")
        XCTAssertEqual(SessionNotice.short(307148), "307k")
        XCTAssertEqual(SessionNotice.short(1_000_000), "1M")
        XCTAssertEqual(SessionNotice.short(1_300_000), "1.3M")
    }

    func testCompactionSaysWhatChanged() {
        XCTAssertEqual(
            SessionNotice.compacted(before: 120_000, after: 18_000),
            "Conversation compacted from 120k to 18k tokens."
        )
        XCTAssertEqual(SessionNotice.compacted(before: 16486, after: 16486), "Conversation compacted.")
        XCTAssertEqual(SessionNotice.compacted(before: 0, after: 0), "Conversation compacted.")
    }

    func testACommandWithNothingToShowIsAnswered() {
        XCTAssertEqual(
            SessionNotice.silent(command: "/context", contextTokens: 16482, window: 256_000),
            "This conversation fills 16.5k of 256k tokens (6%)."
        )
        XCTAssertEqual(
            SessionNotice.silent(command: "/context", contextTokens: 0, window: 0),
            "Grok ran /context and sent nothing back to show here."
        )
        XCTAssertEqual(
            SessionNotice.silent(command: "/statusline  now", contextTokens: 5, window: 10),
            "Grok ran /statusline and sent nothing back to show here."
        )
    }

    func testADroppedImageIsExplainedInGroksWords() {
        XCTAssertEqual(
            SessionNotice.imageDropped(["notes": ["Image 1 was dropped before send: too small (1×1)."]]),
            "Image 1 was dropped before send: too small (1×1)."
        )
        XCTAssertEqual(SessionNotice.imageDropped([:]), "Grok could not use an attached image.")
    }
}

final class UntitledSessionTests: XCTestCase {
    func testASessionGrokNeverNamedIsCalledByItsFirstRequestNotItsID() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        func make(_ id: String, updates: String?) throws {
            let folder = home.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(id)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let summary = "{\"info\":{\"id\":\"\(id)\",\"cwd\":\"/tmp/proj\"},\"num_messages\":3,\"updated_at\":\"2026-11-12T00:00:0\(id.suffix(1))Z\"}"
            try Data(summary.utf8).write(to: folder.appendingPathComponent("summary.json"))
            if let updates {
                try Data(updates.utf8).write(to: folder.appendingPathComponent("updates.jsonl"))
            }
        }
        try make("0191-aaaa-1", updates: """
        {"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello"}}}}
        {"method":"session/update","params":{"update":{"sessionUpdate":"user_message_chunk","content":{"type":"image","mimeType":"image/png"}}}}
        {"method":"session/update","params":{"update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Fix the login page\\nand the footer"}}}}
        """)
        try make("0191-bbbb-2", updates: nil)
        let titles = SessionStore.projects(in: home).flatMap(\.sessions).map(\.title).sorted()
        XCTAssertEqual(titles, ["Fix the login page", "Untitled session"])
    }
}

final class RewindTests: XCTestCase {
    private func user(_ text: String, _ index: Int) -> [String: Any] {
        [
            "method": "session/update",
            "params": ["update": [
                "sessionUpdate": "user_message_chunk",
                "content": ["type": "text", "text": text],
                "_meta": ["promptIndex": index],
            ]],
        ]
    }

    private func reply(_ text: String) -> [String: Any] {
        [
            "method": "session/update",
            "params": ["update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]]],
        ]
    }

    /// The way Grok stores them: its own method name, not the one it uses on the wire.
    private func stored(_ update: [String: Any]) -> [String: Any] {
        ["method": "_x.ai/session/update", "params": ["update": update]]
    }

    func testStoredMessagesKeepTheNumberGrokGaveThem() {
        var transcript = Transcript()
        transcript.apply(record: user("first", 0))
        transcript.apply(record: reply("one"))
        transcript.apply(record: stored(["sessionUpdate": "turn_completed"]))
        transcript.apply(record: user("second", 1))
        XCTAssertEqual(transcript.entries.filter { $0.kind == .user }.map(\.promptIndex), [0, 1])
    }

    func testARewindMarkerDropsThatMessageAndEverythingAfterIt() {
        var transcript = Transcript()
        transcript.apply(record: user("first", 0))
        transcript.apply(record: reply("one"))
        transcript.apply(record: stored(["sessionUpdate": "turn_completed"]))
        transcript.apply(record: user("second", 1))
        transcript.apply(record: reply("two"))
        transcript.apply(record: stored(["sessionUpdate": "turn_completed"]))
        transcript.apply(record: user("third", 2))
        transcript.apply(record: reply("three"))
        transcript.apply(record: stored(["sessionUpdate": "turn_completed"]))
        transcript.apply(record: stored(["sessionUpdate": "rewind_marker", "target_prompt_index": 1]))
        XCTAssertEqual(transcript.entries.map(\.text), ["first", "one"])

        // What is sent next takes the number of the message it replaced, and a
        // second rewind cuts at the new one.
        transcript.apply(record: user("second, reworded", 1))
        transcript.apply(record: reply("two again"))
        transcript.apply(record: stored(["sessionUpdate": "turn_completed"]))
        XCTAssertEqual(transcript.entries.map(\.text), ["first", "one", "second, reworded", "two again"])
        transcript.apply(record: stored(["sessionUpdate": "rewind_marker", "target_prompt_index": 1]))
        XCTAssertEqual(transcript.entries.map(\.text), ["first", "one"])
    }

    func testAStoredTurnBoundaryKeepsTwoMessagesInARowApart() {
        var transcript = Transcript()
        transcript.apply(record: user("/context", 0))
        transcript.apply(record: stored(["sessionUpdate": "turn_completed"]))
        transcript.apply(record: user("and now a real question", 1))
        XCTAssertEqual(transcript.entries.map(\.text), ["/context", "and now a real question"])
    }

    func testRewindingToAMessageThatIsNotThereChangesNothing() {
        var transcript = Transcript(entries: [
            TimelineEntry(id: "u", kind: .user, text: "unnumbered"),
            TimelineEntry(id: "a", kind: .assistant, text: "reply"),
        ])
        XCTAssertFalse(transcript.rewind(toPrompt: 0))
        XCTAssertEqual(transcript.entries.count, 2)
    }

    func testAPreviewOnlyMatchesTheMessageItWasCutFrom() {
        XCTAssertTrue(RewindPoint(index: 0, preview: "Fix the  login\npage").matches("Fix the login page"))
        XCTAssertFalse(RewindPoint(index: 0, preview: "Fix the login").matches("Fix the login page"))
        XCTAssertTrue(RewindPoint(index: 0, preview: "Fix the login ...").matches("Fix the login page"))
        XCTAssertFalse(RewindPoint(index: 0, preview: "").matches("anything"))
        XCTAssertEqual(
            RewindPoint.parse([["prompt_index": 3, "prompt_preview": "hello"], ["nope": 1]]),
            [RewindPoint(index: 3, preview: "hello")]
        )
    }
}

final class MissingFolderTests: XCTestCase {
    func testAFolderThatIsGoneOrIsAFileCountsAsMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("here"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("x".utf8).write(to: root.appendingPathComponent("a-file"))
        let here = root.appendingPathComponent("here").path
        let gone = root.appendingPathComponent("gone").path
        let file = root.appendingPathComponent("a-file").path
        XCTAssertFalse(MissingFolder.isMissing(here))
        XCTAssertTrue(MissingFolder.isMissing(gone))
        XCTAssertTrue(MissingFolder.isMissing(file))
        XCTAssertEqual(MissingFolder.among([here, gone, file]), [gone, file])
    }

    func testTheMessageNamesTheFolderAndWhatToDo() {
        let fresh = MissingFolder.message(path: "/Users/me/old-project", continuing: false)
        XCTAssertTrue(fresh.contains("/Users/me/old-project"))
        XCTAssertTrue(fresh.contains("Add Project"))
        let old = MissingFolder.message(path: "/Users/me/old-project", continuing: true)
        XCTAssertTrue(old.contains("history can still be read"))
    }
}

final class ReviewFixTests: XCTestCase {
    func testAPlanStaysInTheTurnThatMadeIt() {
        func plan(_ step: String) -> [String: Any] {
            ["sessionUpdate": "plan", "entries": [["content": step, "status": "pending"]]]
        }
        var transcript = Transcript()
        transcript.appendUserTurn("turn one")
        transcript.apply(update: plan("first plan, draft"))
        transcript.apply(update: plan("first plan, final"))
        transcript.apply(update: ["sessionUpdate": "turn_completed"])
        transcript.appendUserTurn("turn two")
        transcript.apply(update: plan("second plan"))
        let shape = transcript.entries.map { "\($0.kind.rawValue):\($0.text.contains("first plan, final") ? "first" : $0.text.contains("second plan") ? "second" : $0.text)" }
        XCTAssertEqual(shape, ["user:turn one", "plan:first", "user:turn two", "plan:second"])
        XCTAssertEqual(Set(transcript.entries.map(\.id)).count, 4, "each entry needs its own id")
    }

    func testRewindingATurnTakesItsPlanAndLeavesTheEarlierOne() {
        func plan(_ step: String) -> [String: Any] {
            ["sessionUpdate": "plan", "entries": [["content": step, "status": "pending"]]]
        }
        func user(_ text: String, _ index: Int) -> [String: Any] {
            ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": text], "_meta": ["promptIndex": index]]
        }
        var transcript = Transcript()
        transcript.apply(update: user("turn one", 0))
        transcript.apply(update: plan("first plan"))
        transcript.apply(update: ["sessionUpdate": "turn_completed"])
        transcript.apply(update: user("turn two", 1))
        transcript.apply(update: plan("second plan"))
        XCTAssertTrue(transcript.rewind(toPrompt: 1))
        XCTAssertEqual(transcript.entries.map(\.kind), [.user, .plan])
        XCTAssertTrue(transcript.entries[1].text.contains("first plan"))
    }

    func testTwoStoredMessagesWithDifferentNumbersStayApartWithoutATurnEnd() {
        func user(_ text: String, _ index: Int) -> [String: Any] {
            ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": text], "_meta": ["promptIndex": index]]
        }
        var transcript = Transcript()
        // Grok was killed after the first message, so its turn never recorded an end.
        transcript.apply(update: user("one", 0))
        transcript.apply(update: user("two", 1))
        XCTAssertEqual(transcript.entries.map(\.text), ["one", "two"])
        XCTAssertEqual(transcript.entries.map(\.promptIndex), [0, 1])
        // Pieces of one message still join: its text and the file sent with it share a number.
        transcript.apply(update: [
            "sessionUpdate": "user_message_chunk",
            "content": ["type": "resource_link", "uri": "file:///tmp/a.txt", "name": "a.txt"],
            "_meta": ["promptIndex": 1],
        ])
        XCTAssertEqual(transcript.entries.count, 2)
        XCTAssertEqual(transcript.entries[1].attachments, ["a.txt"])
    }

    func testASavedOrderThatNamesASessionTwiceDoesNotCrash() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        for id in ["a", "b", "c"] {
            let folder = home.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(id)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let summary = "{\"info\":{\"id\":\"\(id)\",\"cwd\":\"/tmp/proj\"},\"generated_title\":\"\(id)\",\"num_messages\":2,\"updated_at\":\"2026-11-12T00:00:00Z\"}"
            try Data(summary.utf8).write(to: folder.appendingPathComponent("summary.json"))
        }
        try FileManager.default.createDirectory(at: home.appendingPathComponent("grok-desk"), withIntermediateDirectories: true)
        try Data("{\"sessionOrder\":{\"/tmp/proj\":[\"c\",\"a\",\"c\",\"b\",\"a\"]}}".utf8)
            .write(to: home.appendingPathComponent("grok-desk/open-set.json"))
        let workspace = DeskStore.load(grokHome: home, loadTranscripts: false)
        XCTAssertEqual(workspace.projects.first?.sessions.map(\.id), ["c", "a", "b"])
    }
}

final class HardeningTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("grok-desk"), withIntermediateDirectories: true)
        return url
    }

    private func session(_ home: URL, group: String = "%2Ftmp%2Fproj", folder: String, id: String, title: String) throws -> URL {
        let url = home.appendingPathComponent("sessions/\(group)/\(folder)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let summary = "{\"info\":{\"id\":\"\(id)\",\"cwd\":\"/tmp/proj\"},\"generated_title\":\"\(title)\",\"num_messages\":2,\"updated_at\":\"2026-11-12T00:00:00Z\"}"
        try Data(summary.utf8).write(to: url.appendingPathComponent("summary.json"))
        return url
    }

    func testOneBadFieldInTheSavedStateDoesNotCostTheOthers() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        // sessionModes is a list where a dictionary belongs. Everything else is fine.
        let text = "{\"pinnedSessionIDs\":[\"a\",\"a\",\"b\"],\"archivedSessionIDs\":[\"c\"],\"customTitles\":{\"a\":\"Mine\"},\"sessionModes\":[],\"selectedSessionID\":7}"
        try Data(text.utf8).write(to: DeskStore.openSetURL(grokHome: home))
        let state = DeskStore.readOpenSet(grokHome: home)
        XCTAssertEqual(state.pinnedSessionIDs, ["a", "b"])
        XCTAssertEqual(state.archivedSessionIDs, ["c"])
        XCTAssertEqual(state.customTitles, ["a": "Mine"])
        XCTAssertEqual(state.sessionModes, [:])
        XCTAssertNil(state.selectedSessionID)
    }

    func testASavedStateThatCannotBeReadIsSetAsideBeforeItIsWrittenOver() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let broken = "{\"pinnedSessionIDs\":[\"a\"],"
        try Data(broken.utf8).write(to: DeskStore.openSetURL(grokHome: home))
        XCTAssertEqual(DeskStore.readOpenSet(grokHome: home), OpenSet())
        let kept = try String(contentsOf: DeskStore.unreadableOpenSetURL(grokHome: home), encoding: .utf8)
        XCTAssertEqual(kept, broken)
    }

    func testASessionIsKnownByItsFolderNotByTheIdWrittenInside() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        // Folder "one" holds a summary that claims to be "two". Both folders exist.
        let one = try session(home, folder: "one", id: "two", title: "Copied")
        _ = try session(home, folder: "two", id: "two", title: "Original")
        let projects = SessionStore.projects(in: home)
        let listed = try XCTUnwrap(projects.first?.sessions)
        XCTAssertEqual(Set(listed.map(\.id)), ["one", "two"])
        let copied = try XCTUnwrap(listed.first { $0.title == "Copied" })
        XCTAssertEqual(copied.id, "one")
        // Trashing the one titled "Copied" must name its own folder, not its sibling's.
        let target = try XCTUnwrap(SessionStore.folder(grokHome: home, session: copied, in: projects[0]))
        XCTAssertEqual(target.standardizedFileURL.path, one.standardizedFileURL.path)
    }

    func testAFolderReachedThroughALinkOutOfTheStoreIsNeverHandedBack() throws {
        let home = try home()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: outside)
        }
        // A real session elsewhere, and a group folder in the store that is only a link to it.
        let elsewhere = outside.appendingPathComponent("group/s-1")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: elsewhere.appendingPathComponent("summary.json"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent("sessions/%2Ftmp%2Flinked"),
            withDestinationURL: outside.appendingPathComponent("group")
        )
        let project = Project(directory: "/tmp/linked", encodedName: "%2Ftmp%2Flinked", sessions: [])
        let info = SessionInfo(id: "s-1", title: "", updatedAt: "", directory: "/tmp/linked")
        XCTAssertTrue(SessionStore.hasFolder(grokHome: home, session: info, in: project))
        XCTAssertNil(SessionStore.folder(grokHome: home, session: info, in: project))

        // A whole store that has been moved and linked is still the store.
        let moved = FileManager.default.temporaryDirectory.appendingPathComponent("moved-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: moved) }
        let inside = moved.appendingPathComponent("%2Ftmp%2Fproj/s-2")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: inside.appendingPathComponent("summary.json"))
        let second = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: second) }
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: second.appendingPathComponent("sessions"), withDestinationURL: moved)
        let ordinary = Project(directory: "/tmp/proj", encodedName: "%2Ftmp%2Fproj", sessions: [])
        XCTAssertNotNil(SessionStore.folder(
            grokHome: second, session: SessionInfo(id: "s-2", title: "", updatedAt: "", directory: "/tmp/proj"), in: ordinary
        ))
    }

    func testTheSignInIsReadFromItsOwnEntryAndOnlyFromTheHomeInUse() throws {
        let long = String(repeating: "t", count: 40)
        // Grok's file: one entry per sign-in service, the token under "key".
        XCTAssertEqual(UsageService.token(in: ["https://auth.x.ai::abc": ["key": long, "refresh_token": "r"]]), long)
        // A long "key" buried somewhere else is not a sign-in.
        XCTAssertNil(UsageService.token(in: ["settings": ["nested": ["key": long]]]))
        XCTAssertNil(UsageService.token(in: ["key": long]))
        // The xAI entry wins over another service's.
        XCTAssertEqual(
            UsageService.token(in: ["a-other": ["key": String(repeating: "o", count: 40)], "https://auth.x.ai::abc": ["key": long]]),
            long
        )
        // A home with no sign-in of its own has none, whatever ~/.grok holds.
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        XCTAssertFalse(UsageService.isSignedIn(grokHome: home))
        XCTAssertNil(UsageService.accessToken(grokHome: home))
    }
}

final class MessageQueueTests: XCTestCase {
    func testATurnThatRanToItsEndSendsTheNextAndLeavesTheRestWaiting() {
        let next = MessageQueue.afterTurn(queued: ["b", "c"], held: ["a"], ranToItsEnd: true)
        XCTAssertEqual(next.send, "b")
        XCTAssertEqual(next.queued, ["c"])
        XCTAssertEqual(next.held, ["a"], "held messages are never sent on their own")
        let none = MessageQueue.afterTurn(queued: [String](), held: [], ranToItsEnd: true)
        XCTAssertNil(none.send)
    }

    func testAStoppedOrFailedTurnSendsNothingAndKeepsEveryMessageAsItWas() {
        let next = MessageQueue.afterTurn(queued: ["b", "c"], held: ["a"], ranToItsEnd: false)
        XCTAssertNil(next.send)
        XCTAssertEqual(next.queued, [])
        XCTAssertEqual(next.held, ["a", "b", "c"], "nothing is dropped and nothing is run together")
    }

    func testReleasedMessagesGoFirstInTheOrderTheyWereWritten() {
        let idle = MessageQueue.release(held: ["a", "b"], queued: ["c"], idle: true)
        XCTAssertEqual(idle.send, "a")
        XCTAssertEqual(idle.queued, ["b", "c"])
        let busy = MessageQueue.release(held: ["a", "b"], queued: ["c"], idle: false)
        XCTAssertNil(busy.send)
        XCTAssertEqual(busy.queued, ["a", "b", "c"])
    }

    func testTheUsageServiceIsToldTheVersionOfGrokThatIsInstalled() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        XCTAssertEqual(UsageService.clientVersion(grokHome: home), "1.0.77")
        try Data("{\"version\":\"1.2.3\",\"stable_version\":\"1.2.0\"}".utf8).write(to: home.appendingPathComponent("version.json"))
        XCTAssertEqual(UsageService.clientVersion(grokHome: home), "1.2.3")
        try Data("{\"version\":\"1.2.3\\r\\nX-Injected: yes\"}".utf8).write(to: home.appendingPathComponent("version.json"))
        XCTAssertEqual(UsageService.clientVersion(grokHome: home), "1.0.77", "a value that is not a version is not put in a header")
    }
}
