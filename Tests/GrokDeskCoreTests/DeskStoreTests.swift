import XCTest
@testable import GrokDeskCore

final class DeskStoreTests: XCTestCase {
    func testEncodeMatchesGrokSessionFolders() {
        XCTAssertEqual(
            SessionPaths.encode("/Users/someone/Projects/sample_app"),
            "%2FUsers%2Fsomeone%2FProjects%2Fsample_app"
        )
        XCTAssertEqual(
            SessionPaths.encode("/tmp/my project"),
            "%2Ftmp%2Fmy%20project"
        )
    }

    func testSessionsGroupUnderEncodedWorkingDirectory() throws {
        let home = try makeHome()
        let alpha = "/tmp/alpha"
        let beta = "/tmp/beta project"
        try writeSession(home: home, cwd: alpha, id: "sess-a1", title: "Alpha one", updated: "2026-11-01T00:00:00Z", assistant: "alpha-text")
        try writeSession(home: home, cwd: alpha, id: "sess-a2", title: "Alpha two", updated: "2026-11-02T00:00:00Z", assistant: "newer")
        try writeSession(home: home, cwd: beta, id: "sess-b", title: "Beta", updated: "2026-11-03T00:00:00Z", assistant: "beta-text")
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("sessions").appendingPathComponent("not-a-session"),
            withIntermediateDirectories: true
        )

        let projects = SessionStore.projects(in: home)
        XCTAssertEqual(projects.map(\.directory), [alpha, beta])
        XCTAssertEqual(projects.map(\.encodedName), [SessionPaths.encode(alpha), SessionPaths.encode(beta)])
        XCTAssertEqual(projects[0].sessions.map(\.id), ["sess-a2", "sess-a1"])
        XCTAssertEqual(projects[0].sessions[0].title, "Alpha two")
    }

    func testCwdFileOverridesLongFolderName() throws {
        let home = try makeHome()
        let folder = home.appendingPathComponent("sessions").appendingPathComponent("slug-abc123")
        let session = folder.appendingPathComponent("sess-long")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try "/projects/very-long".write(to: folder.appendingPathComponent(".cwd"), atomically: true, encoding: .utf8)
        let summary: [String: Any] = [
            "info": ["id": "sess-long", "cwd": "/projects/very-long"],
            "generated_title": "Long",
            "updated_at": "2026-11-04T00:00:00Z",
        ]
        let data = try JSONSerialization.data(withJSONObject: summary)
        try data.write(to: session.appendingPathComponent("summary.json"))

        let projects = SessionStore.projects(in: home)
        XCTAssertEqual(projects.count, 1)
        XCTAssertEqual(projects[0].encodedName, "slug-abc123")
        XCTAssertEqual(projects[0].directory, "/projects/very-long")
        XCTAssertEqual(projects[0].sessions.map(\.id), ["sess-long"])
    }

    func testOpenSetAndTranscriptSurviveASecondLoad() throws {
        let home = try makeHome()
        let cwd = "/work/demo"
        try writeSession(home: home, cwd: cwd, id: "sess-keep", title: "Keep", updated: "2026-11-05T00:00:00Z", assistant: "Hello from disk")

        let first = DeskStore.load(grokHome: home)
        let firstReport = LaunchReport.make(from: first)
        XCTAssertEqual(first.projects.map(\.directory), [cwd])
        XCTAssertEqual(first.openSessionIDs, ["sess-keep"])
        XCTAssertTrue(firstReport.transcript.contains("Hello from disk"))
        XCTAssertTrue(firstReport.transcript.contains("tool: read_file"))
        XCTAssertEqual(DeskStore.readOpenSet(grokHome: home).openSessionIDs, ["sess-keep"])

        let second = DeskStore.load(grokHome: home)
        XCTAssertEqual(LaunchReport.make(from: second), firstReport)
        XCTAssertEqual(second.selectedSessionID, "sess-keep")
    }

    func testEmptyHomeHasExplicitEmptyState() throws {
        let home = try makeHome()
        let workspace = DeskStore.load(grokHome: home)
        XCTAssertTrue(workspace.isEmpty)
        XCTAssertTrue(workspace.projects.isEmpty)
        XCTAssertTrue(workspace.openSessionIDs.isEmpty)
        let report = LaunchReport.make(from: workspace)
        XCTAssertTrue(report.empty)
        XCTAssertTrue(report.text.hasPrefix("empty=true"))
        XCTAssertEqual(LaunchReport.emptyTitle, "No projects yet")
    }

    func testTimelineKeepsTurnsInOrder() throws {
        var transcript = Transcript()
        transcript.apply(update: [
            "sessionUpdate": "user_message_chunk",
            "content": ["type": "text", "text": "hi"],
        ])
        transcript.apply(update: [
            "sessionUpdate": "tool_call",
            "toolCallId": "t1",
            "title": "read_file",
            "rawInput": ["target_file": "README.md"],
        ])
        transcript.apply(update: [
            "sessionUpdate": "agent_message_chunk",
            "content": ["type": "text", "text": "Hello from disk"],
        ])
        transcript.appendUserTurn("next question")
        XCTAssertEqual(transcript.entries.map(\.kind), [.user, .tool, .assistant, .user])
        XCTAssertEqual(transcript.entries.map(\.text).filter { $0 == "hi" || $0 == "Hello from disk" || $0 == "next question" }, ["hi", "Hello from disk", "next question"])
        XCTAssertEqual(transcript.entries[1].tool?.summary, "Read README.md")
        XCTAssertTrue(transcript.rendered.contains("Hello from disk"))
        XCTAssertTrue(transcript.rendered.contains("tool: read_file"))
        XCTAssertTrue(transcript.rendered.contains("user: next question"))
        let lines = transcript.rendered.split(separator: "\n").map(String.init)
        let user = try XCTUnwrap(lines.firstIndex(of: "user: hi"))
        let tool = try XCTUnwrap(lines.firstIndex(of: "tool: read_file"))
        let assistant = try XCTUnwrap(lines.firstIndex(of: "assistant: Hello from disk"))
        XCTAssertLessThan(user, tool)
        XCTAssertLessThan(tool, assistant)
    }

    func testSessionOrderSurvivesASecondLoad() throws {
        let home = try makeHome()
        let cwd = "/work/ordered"
        try writeSession(home: home, cwd: cwd, id: "sess-new", title: "Newer", updated: "2026-11-08T00:00:00Z", assistant: "new")
        try writeSession(home: home, cwd: cwd, id: "sess-old", title: "Older", updated: "2026-11-01T00:00:00Z", assistant: "old")

        let loaded = DeskStore.load(grokHome: home)
        XCTAssertEqual(loaded.projects[0].sessions.map(\.id), ["sess-new", "sess-old"])

        let moved = DeskStore.reorder(sessionID: "sess-old", before: "sess-new", grokHome: home)
        XCTAssertEqual(moved.projects[0].sessions.map(\.id), ["sess-old", "sess-new"])

        let again = DeskStore.load(grokHome: home)
        XCTAssertEqual(again.projects[0].sessions.map(\.id), ["sess-old", "sess-new"])
    }

    func testUsageParserReadsPercentAndPeriodEnd() throws {
        let json = """
        {"config":{"creditUsagePercent":35,"currentPeriod":{"end":"2026-11-12T21:25:18.565168+00:00"},"productUsage":[{"product":"GrokBuild","usagePercent":34}]}}
        """.data(using: .utf8)!
        let usage = try UsageService.parse(json)
        XCTAssertEqual(usage.percent, 35)
        XCTAssertEqual(usage.percentText, "35%")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let end = calendar.date(from: DateComponents(timeZone: TimeZone(secondsFromGMT: 0), year: 2026, month: 11, day: 12, hour: 21, minute: 25, second: 18))!
        XCTAssertEqual(usage.periodEnd.timeIntervalSince1970, end.timeIntervalSince1970, accuracy: 1)
        let earlier = end.addingTimeInterval(-(6 * 3600 + 4 * 60))
        XCTAssertEqual(usage.remaining(at: earlier), "Resets in 6h 04m")
    }

    func testModelCatalogReadsWindowsAndEffort() throws {
        let json = """
        {"models":{"grok-4.7":{"info":{"id":"grok-4.7","name":"Grok 4.7","hidden":false,"context_window":256000,"context_windows":[256000,500000],"reasoning_effort":"high","reasoning_efforts":[{"id":"high","label":"High"},{"id":"low","label":"Low"}]}},"secret":{"info":{"id":"secret","name":"Secret","hidden":true,"context_window":1}}}}
        """.data(using: .utf8)!
        let models = SessionControls.parseCatalog(json)
        XCTAssertEqual(models.map(\.id), ["grok-4.7"])
        XCTAssertEqual(models[0].contextWindows, [256000, 500000])
        XCTAssertEqual(models[0].efforts.map(\.label), ["High", "Low"])
        XCTAssertEqual(SessionControls.windowLabel(500000), "500k")
    }

    func testSidebarToggleFlipsVisibility() {
        let shown = DeskPreferences()
        XCTAssertFalse(shown.sidebarHidden)
        let hidden = shown.togglingSidebar()
        XCTAssertTrue(hidden.sidebarHidden)
        XCTAssertFalse(hidden.togglingSidebar().sidebarHidden)
    }

    func testWidthAndFontSizeClampAtShippedBounds() {
        XCTAssertEqual(DeskPreferences.clampWidth(10), DeskPreferences.minimumWidth)
        XCTAssertEqual(DeskPreferences.clampWidth(900), DeskPreferences.maximumWidth)
        XCTAssertEqual(DeskPreferences.clampWidth(320), 320)
        XCTAssertEqual(DeskPreferences.clampFontSize(4), DeskPreferences.minimumFontSize)
        XCTAssertEqual(DeskPreferences.clampFontSize(80), DeskPreferences.maximumFontSize)
        XCTAssertEqual(DeskPreferences.clampFontSize(16), 16)
        let stored = DeskPreferences(sidebarWidth: 12, fontSize: 40)
        XCTAssertEqual(stored.sidebarWidth, DeskPreferences.minimumWidth)
        XCTAssertEqual(stored.fontSize, DeskPreferences.maximumFontSize)
    }

    func testPreferencesSurviveSaveAndLoad() throws {
        let home = try makeHome()
        let prefs = DeskPreferences()
            .togglingSidebar()
            .settingWidth(360)
            .settingFontSize(18)
            .settingColorMode(.dark)
            .togglingCollapsed("/work/alpha")
        prefs.save(grokHome: home)
        let loaded = DeskPreferences.load(grokHome: home)
        XCTAssertEqual(loaded.sidebarHidden, true)
        XCTAssertEqual(loaded.sidebarWidth, 360)
        XCTAssertEqual(loaded.collapsedProjects, ["/work/alpha"])
        XCTAssertEqual(loaded.fontSize, 18)
        XCTAssertEqual(loaded.colorMode, .dark)
        XCTAssertTrue(loaded.isCollapsed("/work/alpha"))
        XCTAssertFalse(loaded.togglingCollapsed("/work/alpha").isCollapsed("/work/alpha"))
    }

    func testOutOfRangeStoredPreferencesAreClamped() throws {
        let home = try makeHome()
        let url = home.appendingPathComponent("grok-desk").appendingPathComponent("preferences.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let raw = #"{"sidebarHidden":true,"sidebarWidth":12,"collapsedProjects":[],"fontSize":99,"colorMode":"light"}"#
        try raw.write(to: url, atomically: true, encoding: .utf8)
        let loaded = DeskPreferences.load(grokHome: home)
        XCTAssertEqual(loaded.sidebarWidth, DeskPreferences.minimumWidth)
        XCTAssertEqual(loaded.fontSize, DeskPreferences.maximumFontSize)
        XCTAssertEqual(loaded.colorMode, .light)
    }

    func testSearchFiltersProjectsAndConversations() {
        let projects = [
            Project(directory: "/work/alpha", encodedName: "alpha", sessions: [
                SessionInfo(id: "a", title: "Ship the GUI", updatedAt: "", directory: "/work/alpha"),
                SessionInfo(id: "b", title: "Notes", updatedAt: "", directory: "/work/alpha"),
            ]),
            Project(directory: "/work/beta", encodedName: "beta", sessions: [
                SessionInfo(id: "c", title: "Billing", updatedAt: "", directory: "/work/beta"),
            ]),
        ]
        XCTAssertEqual(DeskPreferences.filter(projects, query: "").map(\.directory), ["/work/alpha", "/work/beta"])
        XCTAssertEqual(DeskPreferences.filter(projects, query: "  ").map(\.directory), ["/work/alpha", "/work/beta"])
        let byProject = DeskPreferences.filter(projects, query: "BETA")
        XCTAssertEqual(byProject.map(\.directory), ["/work/beta"])
        let bySession = DeskPreferences.filter(projects, query: "ship")
        XCTAssertEqual(bySession.map(\.directory), ["/work/alpha"])
        XCTAssertEqual(bySession.first?.sessions.map(\.id), ["a"])
        XCTAssertTrue(DeskPreferences.filter(projects, query: "missing").isEmpty)
    }

    func testColorModeResolvesAgainstSystemAppearance() {
        let light = DeskPreferences(colorMode: .light)
        let dark = DeskPreferences(colorMode: .dark)
        let match = DeskPreferences(colorMode: .system)
        XCTAssertEqual(light.appearance(systemIsDark: true), .light)
        XCTAssertEqual(light.appearance(systemIsDark: false), .light)
        XCTAssertEqual(dark.appearance(systemIsDark: false), .dark)
        XCTAssertEqual(dark.appearance(systemIsDark: true), .dark)
        XCTAssertEqual(match.appearance(systemIsDark: true), .dark)
        XCTAssertEqual(match.appearance(systemIsDark: false), .light)
    }

    func testPinFolderWithoutSessionsStaysOpen() throws {
        let home = try makeHome()
        let pinned = DeskStore.pin("/work/fresh", grokHome: home)
        XCTAssertFalse(pinned.isEmpty)
        XCTAssertEqual(pinned.projects.map(\.directory), ["/work/fresh"])
        XCTAssertEqual(pinned.projects[0].encodedName, SessionPaths.encode("/work/fresh"))
        XCTAssertTrue(pinned.projects[0].sessions.isEmpty)

        let again = DeskStore.load(grokHome: home)
        XCTAssertEqual(again.projects.map(\.directory), ["/work/fresh"])
        XCTAssertEqual(DeskStore.readOpenSet(grokHome: home).pinnedDirectories, ["/work/fresh"])
    }

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-desk-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func writeSession(
        home: URL,
        cwd: String,
        id: String,
        title: String,
        updated: String,
        assistant: String
    ) throws {
        let session = home
            .appendingPathComponent("sessions")
            .appendingPathComponent(SessionPaths.encode(cwd))
            .appendingPathComponent(id)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        let summary: [String: Any] = [
            "info": ["id": id, "cwd": cwd],
            "generated_title": title,
            "updated_at": updated,
        ]
        try JSONSerialization.data(withJSONObject: summary).write(to: session.appendingPathComponent("summary.json"))
        let user = #"{"method":"session/update","params":{"sessionId":"\#(id)","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"hi"}}}}"#
        let tool = #"{"method":"session/update","params":{"sessionId":"\#(id)","update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"read_file","rawInput":{"target_file":"README.md"}}}}"#
        let agent = #"{"method":"session/update","params":{"sessionId":"\#(id)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(assistant)"}}}}"#
        try [user, tool, agent].joined(separator: "\n").write(to: session.appendingPathComponent("updates.jsonl"), atomically: true, encoding: .utf8)
    }
}
