#if DEBUG
import AppKit
import ApplicationServices
import GrokDeskCore

/// Switches a scripted run can set from the environment.
enum DebugFlags {
    /// Shows the buttons that normally appear only under the pointer, so a
    /// script can see and press them. Set GROK_DESK_SHOW_ACTIONS to anything.
    static let showsHoverActions = ProcessInfo.processInfo.environment["GROK_DESK_SHOW_ACTIONS"] != nil
    /// Takes the scrolling path written for macOS 14 on a newer system. Set GROK_DESK_OLD_SCROLL.
    static let oldScrolling = ProcessInfo.processInfo.environment["GROK_DESK_OLD_SCROLL"] != nil
    /// Seconds to wait after Stop before ending an agent that ignores it. Set
    /// GROK_DESK_STOP_GRACE to shorten the wait in a test.
    static let stopGrace = ProcessInfo.processInfo.environment["GROK_DESK_STOP_GRACE"].flatMap(Double.init)
    /// A scratch Grok home has no sign-in, and the stand-in agent needs none.
    /// Set GROK_DESK_ASSUME_SIGNED_IN so such a run is not told to sign in.
    static let assumesSignedIn = ProcessInfo.processInfo.environment["GROK_DESK_ASSUME_SIGNED_IN"] != nil
    /// Seconds Grok is given to cut a conversation. Set GROK_DESK_REWIND_TIMEOUT
    /// to see what happens when it takes longer.
    static let rewindTimeout = ProcessInfo.processInfo.environment["GROK_DESK_REWIND_TIMEOUT"].flatMap(Double.init)
    /// Bytes that may wait to be written to an agent. Set GROK_DESK_WRITE_LIMIT
    /// low to have a long message turned away before it is sent.
    static let writeLimit = ProcessInfo.processInfo.environment["GROK_DESK_WRITE_LIMIT"].flatMap(Int.init)
    /// Seconds every reading of the session list takes on top of what it
    /// really takes. Set GROK_DESK_LIST_DELAY to have something happen
    /// while one is under way.
    static let listDelay = ProcessInfo.processInfo.environment["GROK_DESK_LIST_DELAY"].flatMap(Double.init) ?? 0
    /// The same for the reading of a session's history. Set GROK_DESK_HISTORY_DELAY.
    static let historyDelay = ProcessInfo.processInfo.environment["GROK_DESK_HISTORY_DELAY"].flatMap(Double.init) ?? 0
    /// Changes whether Grok's helper sessions are listed while the list is
    /// being read for the first time, as a quick hand in Settings could.
    /// Set GROK_DESK_FLIP_HELPERS.
    static let flipsHelpersAtStart = ProcessInfo.processInfo.environment["GROK_DESK_FLIP_HELPERS"] != nil
    /// Adds this folder as a project while the list is being read for the
    /// first time, as Add Project chosen in that moment would. Set GROK_DESK_PIN_AT_START.
    static let pinsAtStart = ProcessInfo.processInfo.environment["GROK_DESK_PIN_AT_START"]

    /// Seconds a file that is attached takes to be read on top of what it
    /// really takes, as one on a slow volume does. Set GROK_DESK_ATTACH_DELAY.
    static let attachDelay = ProcessInfo.processInfo.environment["GROK_DESK_ATTACH_DELAY"].flatMap(Double.init) ?? 0
    /// Opens nothing in the browser or anywhere else outside the app: the
    /// page a sign-in would open is only noted. Set GROK_DESK_NO_BROWSER.
    static let keepsBrowserShut = ProcessInfo.processInfo.environment["GROK_DESK_NO_BROWSER"] != nil

    /// A made-up figure for the plan's usage, in per cent, for a scripted run
    /// that has no account to ask about. Set GROK_DESK_USAGE.
    static let usagePercent = ProcessInfo.processInfo.environment["GROK_DESK_USAGE"].flatMap(Double.init)

    /// Holds a background reading up for `seconds`. Called off the main thread.
    static func hold(_ seconds: Double) {
        if seconds > 0 { Thread.sleep(forTimeInterval: seconds) }
    }
}

/// Scripted test runs. Debug builds only: the release build that
/// scripts/build-app.sh ships compiles none of this file.
///
///   GROK_DESK_SCRIPT      steps, one per line or separated by " ;; "
///   GROK_DESK_SCRIPT_LOG  file that receives one JSON line per step with the app's state
///
/// Steps act the way a person would where that is practical (`click`, `type`,
/// `key` go through the window's event queue) and through the model otherwise.
@MainActor
final class DebugDriver {
    private static var current: DebugDriver?

    static func startIfRequested(model: AppModel) {
        let environment = ProcessInfo.processInfo.environment
        guard current == nil, let script = environment["GROK_DESK_SCRIPT"], !script.isEmpty else { return }
        let steps = script
            .replacingOccurrences(of: " ;; ", with: "\n")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        let driver = DebugDriver(model: model, steps: steps, logPath: environment["GROK_DESK_SCRIPT_LOG"])
        current = driver
        // What an assistive client sets when it starts using an app. SwiftUI
        // makes its accessibility elements only once this is on, and the
        // steps that press things by name find them through those.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { driver.next() }
    }

    private let model: AppModel
    /// Files a step has changed the mode of, to find them again when their
    /// session is not listed.
    private var rememberedFiles: [String: URL] = [:]
    private var steps: [String]
    private let logPath: String?
    private let started = ProcessInfo.processInfo.systemUptime

    private init(model: AppModel, steps: [String], logPath: String?) {
        self.model = model
        self.steps = steps
        self.logPath = logPath
        if let logPath { FileManager.default.createFile(atPath: logPath, contents: nil) }
    }

    private var window: NSWindow? {
        NSApp.windows.first { ($0.contentView?.bounds.width ?? 0) > 200 && $0.sheetParent == nil }
    }

    /// The window that takes input right now: the sheet when one is up.
    private var target: NSWindow? { window?.attachedSheet ?? window }

    // MARK: Steps

    private func next() {
        guard !steps.isEmpty else { return }
        let step = steps.removeFirst()
        let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
        let name = parts[0]
        let argument = parts.count > 1 ? parts[1] : ""
        var note = ""
        var delay = 0.35

        switch name {
        case "sleep":
            delay = Double(argument) ?? 0.5
        case "shot":
            model.writeWindowSnapshot(to: argument)
        case "capture":
            // Real pixels from the window server, as the screen shows them.
            if let window {
                if !capture(window, to: argument) { note = "CAPTURE FAILED" }
                if let sheet = window.attachedSheet, !capture(sheet, to: argument + ".sheet.png") { note = "SHEET CAPTURE FAILED" }
            }
        case "mode":
            if let mode = ColorMode(rawValue: argument) { model.setColorMode(mode) } else { note = "unknown mode" }
            delay = 0.7
        case "prose":
            if let font = ProseFont(rawValue: argument) { model.setProseFont(font) } else { note = "unknown font" }
        case "size":
            model.setFontSize(Double(argument) ?? 14)
        case "sidebar":
            model.toggleSidebar()
            delay = 0.5
        case "width":
            model.setSidebarWidth(Double(argument) ?? 264)
        case "select":
            let before = Date()
            model.select(sessionID: argument)
            note = String(format: "main thread held %.3fs", Date().timeIntervalSince(before))
            delay = 0.2
        case "draft":
            if argument.isEmpty {
                model.startDraft()
            } else {
                if model.workspace.project(directory: argument) == nil { model.pin(argument) }
                model.startDraft(in: argument)
            }
        case "settings":
            model.showingSettings = argument != "off"
            delay = 0.8
        case "search":
            model.searchQuery = argument
        case "collapse":
            model.toggleProject(argument)
        case "prompt":
            model.draft = argument
            model.send()
        case "allow":
            model.decide(allow: true)
        case "deny":
            model.decide(allow: false)
        case "model":
            model.chooseModel(argument)
        case "effort":
            model.chooseEffort(argument)
        case "window":
            model.chooseWindow(Int(argument) ?? 0)
        case "resize":
            let size = argument.split(separator: ",").compactMap { Double($0) }
            if size.count == 2, let window {
                var frame = window.frame
                frame.origin.y += frame.height - size[1]
                frame.size = NSSize(width: size[0], height: size[1])
                window.setFrame(frame, display: true)
            }
            delay = 0.6
        case "click":
            note = click(argument)
            delay = 0.6
        case "type":
            note = type(argument)
        case "key":
            note = key(argument)
            delay = 0.6
        case "activate":
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            delay = 0.6
        case "ax":
            note = elements().map { "\($0.role)|\($0.identifier)|\($0.label)|\(Int($0.frame.midX)),\(Int($0.frame.midY))" }
                .joined(separator: "\n")
        case "attach-image":
            // What pasting a picture does: its bytes, with no file behind them.
            if let data = try? Data(contentsOf: URL(fileURLWithPath: argument)) {
                model.attach(imageData: data, name: "Pasted image")
            } else {
                note = "NO SUCH FILE"
            }
        case "edit-held":
            // What Edit on the first message kept below the box does.
            if let sessionID = model.workspace.selectedSessionID, let first = model.held[sessionID]?.first {
                model.editHeld(first.id, in: sessionID)
            } else {
                note = "NOT FOUND a held message"
            }
        case "ax-detail":
            // Everything a screen reader could be told about the elements with one identifier.
            note = details(of: argument)
        case "pin":
            model.togglePin(argument)
        case "rename":
            let pair = argument.split(separator: "=", maxSplits: 1).map(String.init)
            if let id = pair.first { model.rename(id, to: pair.count > 1 ? pair[1] : "") }
        case "archive":
            model.archive(argument)
        case "unarchive":
            model.unarchive(argument)
        case "permission":
            if let mode = PermissionMode(rawValue: argument) { model.chooseMode(mode) } else { note = "unknown mode" }
        case "attach":
            model.attach(urls: [URL(fileURLWithPath: argument)])
        case "quick":
            model.quickOpenShown = argument != "off"
            delay = 0.6
        case "adjacent":
            model.selectAdjacent(Int(argument) ?? 1)
            delay = 0.5
        case "copy-md":
            if let id = model.workspace.selectedSessionID { model.copyAsMarkdown(id) }
            delay = 0.8
        case "menu":
            // Every menu-bar item with its shortcut, so shortcuts can be checked without a keyboard.
            var lines: [String] = []
            for top in NSApp.mainMenu?.items ?? [] {
                top.submenu?.update()
                for item in top.submenu?.items ?? [] where !item.isSeparatorItem {
                    let mask = item.keyEquivalentModifierMask
                    let keys = (mask.contains(.command) ? "cmd+" : "") + (mask.contains(.shift) ? "shift+" : "")
                        + (mask.contains(.option) ? "opt+" : "") + item.keyEquivalent
                    lines.append("\(top.title) > \(item.title) [\(keys)] \(item.isEnabled ? "on" : "off")")
                }
            }
            note = lines.joined(separator: "\n")
        case "press":
            // A key press delivered through the system's event path to this process,
            // as close to the keyboard as a script can get.
            note = press(argument)
            delay = 0.7
        case "menu-key":
            // Hands a key press straight to the menu bar, the way AppKit does for a real one.
            note = menuKey(argument)
            delay = 0.6
        case "link":
            // Puts a link to a file at a path, making the folders on the way:
            // how a scenario "installs" Grok while the app is open.
            let pair = argument.split(separator: "|", maxSplits: 1).map(String.init)
            if pair.count == 2 {
                let place = URL(fileURLWithPath: pair[1])
                try? FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: place)
                do { try FileManager.default.createSymbolicLink(atPath: pair[1], withDestinationPath: pair[0]) }
                catch { note = "LINK FAILED \(error.localizedDescription)" }
            } else {
                note = "LINK FAILED: target|path"
            }
        case "use-grok":
            // What choosing a file in Settings does.
            model.useGrok(at: argument)
        case "refresh":
            // What coming back to the app does: look again at folders, the session list and the open session.
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            delay = 1.5
        case "attach-late":
            // A dropped file finishes loading a moment after the drop. The box it
            // was dropped on is noted now, as the drop handler does.
            let expected = model.expectAttachments(for: model.composerTicket)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.model.attach(urls: [URL(fileURLWithPath: argument)], expected: expected)
            }
        case "scroll-top":
            // Moves the conversation to its start, as scrolling up would.
            note = scrollTranscriptToTop() ? "" : "no scroll view"
            delay = 0.8
        case "send-stop":
            // Sends a message and presses Stop in the same instant, before the
            // session can have finished loading. No person is this fast, which is the point.
            model.draft = argument
            model.send()
            model.stop()
            delay = 0.8
        case "stop":
            model.stop()
        case "edit", "edit-stop", "edit-trash":
            // Goes back to the message Grok numbers `argument`, as confirming
            // "Edit this message?" does. `edit-stop` presses Stop in the same
            // instant; `edit-trash` tries to move the session to the Trash.
            if let index = Int(argument), let sessionID = model.workspace.selectedSessionID,
               let entry = model.selectedTranscript.entries.last(where: { $0.kind == .user && $0.promptIndex == index }) {
                model.askToEdit(entry)
                if let target = model.editTarget { model.edit(target) } else { note = "cannot edit" }
                if name == "edit-stop" { model.stop() }
                if name == "edit-trash" { model.trash(sessionID) }
            } else {
                note = "no such message"
            }
            delay = 0.6
        case "choose-send":
            // Picks a model and sends a message with nothing in between, the
            // way a quick hand does: `choose-send:grok-4.6|the message`.
            let pair = argument.split(separator: "|", maxSplits: 1).map(String.init)
            model.chooseModel(pair.first ?? "")
            model.draft = pair.count > 1 ? pair[1] : ""
            model.send()
        case "history-mode":
            // Makes a session's history unreadable (`history-mode:s-long|000`)
            // or readable again (`|644`), as a disk fault or a permissions
            // change would.
            let pair = argument.split(separator: "|", maxSplits: 1).map(String.init)
            if pair.count == 2, let mode = Int(pair[1], radix: 8), let project = model.workspace.project(of: pair[0]),
               let session = project.sessions.first(where: { $0.id == pair[0] }) {
                let file = SessionStore.historyFile(grokHome: model.home, session: session, in: project)
                do {
                    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
                } catch {
                    note = "FAILED \(error.localizedDescription)"
                }
            } else {
                note = "unknown session or mode"
            }
        case "file-mode":
            // Makes one of a session's files unreadable or readable again:
            // `file-mode:s-long|summary.json|000`.
            let parts = argument.split(separator: "|").map(String.init)
            if parts.count == 3, let mode = Int(parts[2], radix: 8), let project = model.workspace.project(of: parts[0]),
               let session = project.sessions.first(where: { $0.id == parts[0] }) {
                // Worked out as a plain path: `..` cannot be followed through a
                // folder that has just been closed.
                let file = SessionStore.historyFile(grokHome: model.home, session: session, in: project)
                    .deletingLastPathComponent().appendingPathComponent(parts[1]).standardizedFileURL
                rememberedFiles[parts[0] + "|" + parts[1]] = file
                do {
                    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
                } catch {
                    note = "FAILED \(error.localizedDescription)"
                }
            } else if parts.count == 3, let mode = Int(parts[2], radix: 8),
                      let file = rememberedFiles[parts[0] + "|" + parts[1]] {
                // The session is not listed just now, which is the point.
                do {
                    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
                } catch {
                    note = "FAILED \(error.localizedDescription)"
                }
            } else {
                note = "unknown session or mode"
            }
        case "session-hide":
            // Takes a session's folder out of Grok's record altogether, as
            // moving it away in the Finder would: `session-hide:s-long`.
            if let project = model.workspace.project(of: argument),
               let session = project.sessions.first(where: { $0.id == argument }) {
                let folder = SessionStore.historyFile(grokHome: model.home, session: session, in: project)
                    .deletingLastPathComponent()
                let away = model.home.appendingPathComponent("hidden-\(argument)")
                do {
                    try FileManager.default.moveItem(at: folder, to: away)
                    rememberedFiles["hidden|" + argument] = away
                } catch {
                    note = "FAILED \(error.localizedDescription)"
                }
            } else {
                note = "unknown session"
            }
        case "session-show":
            // Puts a hidden session back under another project, one question
            // longer: `session-show:s-long|/path/to/the/other/project`.
            let pair = argument.split(separator: "|", maxSplits: 1).map(String.init)
            if pair.count == 2, let away = rememberedFiles["hidden|" + pair[0]] {
                let to = model.home.appendingPathComponent("sessions", isDirectory: true)
                    .appendingPathComponent(SessionPaths.encode(pair[1]), isDirectory: true)
                    .appendingPathComponent(pair[0], isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: away, to: to)
                    let summaryFile = to.appendingPathComponent("summary.json")
                    var summary = (try? JSONSerialization.jsonObject(with: Data(contentsOf: summaryFile)) as? [String: Any]) ?? [:]
                    var info = (summary["info"] as? [String: Any]) ?? [:]
                    info["cwd"] = pair[1]
                    summary["info"] = info
                    try JSONSerialization.data(withJSONObject: summary).write(to: summaryFile)
                } catch {
                    note = "FAILED \(error.localizedDescription)"
                }
            } else {
                note = "unknown session"
            }
        case "history-remove":
            // Takes the open session's history file away, as a fault in the
            // store would.
            if let id = model.workspace.selectedSessionID, let project = model.workspace.project(of: id),
               let session = project.sessions.first(where: { $0.id == id }) {
                let file = SessionStore.historyFile(grokHome: model.home, session: session, in: project)
                do {
                    try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("gone"))
                } catch {
                    note = "FAILED \(error.localizedDescription)"
                }
            } else {
                note = "no session"
            }
        case "touch-history":
            // What Grok's own terminal would write to the open session's
            // history: `turn|words` a question and its answer, `note` an
            // afterthought of Grok's, `rewind|3` a cut at message 3.
            note = touchHistory(argument)
        case "ask-edit":
            // Opens "Edit this message?" for the message Grok numbers `argument`.
            if let index = Int(argument),
               let entry = model.selectedTranscript.entries.last(where: { $0.kind == .user && $0.promptIndex == index }) {
                model.askToEdit(entry)
            } else {
                note = "no such message"
            }
            delay = 0.8
        case "trash":
            model.trash(argument)
        case "expect":
            // Says what the app's state has to be at this point, by any field
            // of the log: `expect:status~somewhere else`, `expect:agents=0`,
            // `expect:doubted!=0`, `expect:entries>3`. A list is compared as
            // its items joined with "|". A step that does not hold is noted
            // as FAILED, which fails the run.
            note = check(argument)
            delay = 0
        case "copy-session":
            // Makes a second copy of a session under another project, newer
            // than the first and one question longer, as copying a session
            // folder by hand and continuing it there would:
            // `copy-session:s-old|/path/to/the/other/project`.
            note = copySession(argument)
        case "ask-trash":
            model.trashingSessionID = argument
            delay = 0.8
        case "export":
            // Writes the open session where the script says, without the save dialog.
            if let id = model.workspace.selectedSessionID, let project = model.workspace.project(of: id),
               let session = project.sessions.first(where: { $0.id == id }) {
                model.export(session, in: project, title: model.workspace.title(of: session),
                             to: URL(fileURLWithPath: argument))
            }
            delay = 0.8
        case "pasteboard":
            note = String((NSPasteboard.general.string(forType: .string) ?? "").prefix(400))
        case "pref":
            let pair = argument.split(separator: "=", maxSplits: 1).map(String.init)
            let value = pair.count > 1 ? pair[1] : ""
            let on = value == "on"
            model.updatePreferences { prefs in
                switch pair.first ?? "" {
                case "sendkey": prefs.sendsWithCommandReturn = value == "cmd"
                case "helpers": prefs.showsHelperSessions = on
                case "expand": prefs.expandsWork = on
                case "awake": prefs.keepAwake = on
                case "defaultmode": prefs.defaultPermissionMode = value
                case "defaultmodel": prefs.defaultModel = value
                case "defaulteffort": prefs.defaultEffort = value
                case "notifydone": prefs.notifyWhenDone = on
                default: break
                }
            }
            delay = 0.5
        case "wait":
            wait(argument, step: step)
            return
        case "quit":
            log(step: step, note: "")
            NSApp.terminate(nil)
            return
        default:
            note = "unknown step"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            self.log(step: step, note: note)
            self.next()
        }
    }

    /// `wait:reply,90` `wait:permission,20` — polls until the condition holds or time runs out.
    private func wait(_ argument: String, step: String) {
        let parts = argument.split(separator: ",").map(String.init)
        let condition = parts.first ?? "reply"
        let deadline = Date().addingTimeInterval(Double(parts.count > 1 ? parts[1] : "") ?? 30)
        func poll() {
            let met: Bool
            switch condition {
            case "permission": met = model.currentPermission != nil
            case "reply": met = !model.currentIsBusy
            case "idle": met = model.busySessions.isEmpty && model.startingProjects.isEmpty
            // The turn either ended or stopped to ask; the log line says which.
            case "settled": met = model.currentPermission != nil || !model.currentIsBusy
            case "loaded": met = model.loadingSessionIDs.isEmpty
            // The turn is over and nothing is waiting behind it.
            case "drained":
                met = !model.currentIsBusy && model.currentPermission == nil
                    && (model.workspace.selectedSessionID.flatMap { model.queued[$0]?.isEmpty } ?? true)
            case "sending": met = model.currentIsBusy
            // Nothing is being done to what is on screen: no turn and no cut.
            case "rested": met = !model.canStop
            default: met = true
            }
            if met || Date() > deadline {
                // Let the last update reach the screen before the next step looks at it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.log(step: step, note: met ? "" : "TIMEOUT")
                    self.next()
                }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { poll() }
        }
        poll()
    }

    /// `expect:<field><op><value>` against the state the log would show now.
    private func check(_ argument: String) -> String {
        let operators = ["!=", "!~", "=", "~", ">", "<"]
        guard let found = operators
            .compactMap({ op in argument.range(of: op).map { (op, $0) } })
            .min(by: { $0.1.lowerBound < $1.1.lowerBound }) else { return "FAILED cannot read the expectation" }
        let field = String(argument[..<found.1.lowerBound])
        let wanted = String(argument[found.1.upperBound...])
        guard let raw = state(step: "", note: "")[field] else { return "FAILED no such field \(field)" }
        let actual: String
        switch raw {
        case let list as [Any]: actual = list.map { "\($0)" }.joined(separator: "|")
        case let flag as Bool: actual = flag ? "true" : "false"
        case let number as Double where number == number.rounded(): actual = String(Int(number))
        default: actual = "\(raw)"
        }
        let holds: Bool
        switch found.0 {
        case "=": holds = actual == wanted
        case "!=": holds = actual != wanted
        case "~": holds = actual.localizedCaseInsensitiveContains(wanted)
        case "!~": holds = !actual.localizedCaseInsensitiveContains(wanted)
        case ">": holds = (Double(actual) ?? -.infinity) > (Double(wanted) ?? .infinity)
        default: holds = (Double(actual) ?? .infinity) < (Double(wanted) ?? -.infinity)
        }
        return holds ? "" : "FAILED expected \(argument), was \(String(actual.prefix(200)))"
    }

    private func copySession(_ argument: String) -> String {
        let pair = argument.split(separator: "|", maxSplits: 1).map(String.init)
        guard pair.count == 2, let project = model.workspace.project(of: pair[0]),
              let session = project.sessions.first(where: { $0.id == pair[0] }) else { return "unknown session" }
        let from = SessionStore.historyFile(grokHome: model.home, session: session, in: project).deletingLastPathComponent()
        let to = model.home.appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(SessionPaths.encode(pair[1]), isDirectory: true)
            .appendingPathComponent(session.id, isDirectory: true)
        func record(_ update: [String: Any], method: String = "session/update") -> [String: Any] {
            ["jsonrpc": "2.0", "method": method, "params": ["sessionId": session.id, "update": update]]
        }
        do {
            try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: from, to: to)
            let summaryFile = to.appendingPathComponent("summary.json")
            var summary = (try? JSONSerialization.jsonObject(with: Data(contentsOf: summaryFile)) as? [String: Any]) ?? [:]
            summary["updated_at"] = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
            var info = (summary["info"] as? [String: Any]) ?? [:]
            info["cwd"] = pair[1]
            summary["info"] = info
            try JSONSerialization.data(withJSONObject: summary).write(to: summaryFile)
            let history = to.appendingPathComponent("updates.jsonl")
            let next = Self.nextPromptIndex(in: history)
            let handle = try FileHandle(forWritingTo: history)
            handle.seekToEndOfFile()
            for item in [
                record(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "only in the copy"],
                        "_meta": ["promptIndex": next]]),
                record(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Answered in the copy."]]),
                record(["sessionUpdate": "turn_completed"], method: "_x.ai/session/update"),
            ] {
                handle.write(try JSONSerialization.data(withJSONObject: item))
                handle.write(Data("\n".utf8))
            }
            try handle.close()
        } catch {
            return "FAILED \(error.localizedDescription)"
        }
        return "copied"
    }

    /// How many messages a history file holds, less what its cuts took away.
    private static func nextPromptIndex(in file: URL) -> Int {
        var count = 0
        for line in ((try? Data(contentsOf: file)) ?? Data()).split(separator: 0x0A) {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            let update = ((record["params"] as? [String: Any])?["update"] as? [String: Any]) ?? record
            switch update["sessionUpdate"] as? String {
            case "rewind_marker":
                count = min(count, (update["target_prompt_index"] as? Int) ?? count)
            case "user_message_chunk":
                if let number = (update["_meta"] as? [String: Any])?["promptIndex"] as? Int {
                    count = max(count, number + 1)
                } else {
                    count += 1
                }
            default:
                break
            }
        }
        return count
    }

    private func touchHistory(_ argument: String) -> String {
        guard let id = model.workspace.selectedSessionID, let project = model.workspace.project(of: id),
              let session = project.sessions.first(where: { $0.id == id }) else { return "no session" }
        let file = SessionStore.historyFile(grokHome: model.home, session: session, in: project)
        let parts = argument.split(separator: "|", maxSplits: 1).map(String.init)
        func record(_ update: [String: Any], method: String = "session/update") -> [String: Any] {
            ["jsonrpc": "2.0", "method": method, "params": ["sessionId": id, "update": update]]
        }
        var records: [[String: Any]] = []
        switch parts.first ?? "" {
        case "turn":
            let words = parts.count > 1 ? parts[1] : "asked in the terminal"
            // The next number in the history as it stands on disk, as Grok would give it.
            let next = Self.nextPromptIndex(in: file)
            records = [
                record(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": words],
                        "_meta": ["promptIndex": next]]),
                record(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Answered in the terminal."]]),
                record(["sessionUpdate": "turn_completed"], method: "_x.ai/session/update"),
            ]
        case "host":
            // A command Grok's terminal handled itself: recorded without a number.
            records = [
                record(["sessionUpdate": "user_message_chunk",
                        "content": ["type": "text", "text": parts.count > 1 ? parts[1] : "/context"],
                        "_meta": ["hostTurn": true]]),
                record(["sessionUpdate": "turn_completed"], method: "_x.ai/session/update"),
            ]
        case "synthetic":
            // A turn Grok started on its own in some other process: its
            // note to itself, an answer, and the turn's end under an id
            // this app's agent never said.
            let next = Self.nextPromptIndex(in: file)
            let turn = "subagent-completed-elsewhere-\(next)"
            records = [
                record(["sessionUpdate": "user_message_chunk",
                        "content": ["type": "text", "text": "<system-reminder>\nWhile you were idle, 1 background subagent finished.\n</system-reminder>"],
                        "_meta": ["promptIndex": next, "syntheticPrompt": true, "hideFromScrollback": true]]),
                record(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Somebody else's loop fired."],
                        "_meta": ["promptId": turn]]),
                record(["sessionUpdate": "turn_completed", "prompt_id": turn, "stop_reason": "end_turn"], method: "_x.ai/session/update"),
            ]
        case "synthetic-open":
            // The same, caught just begun: only the note, with nothing yet
            // to say which turn it is or that it has ended.
            records = [
                record(["sessionUpdate": "user_message_chunk",
                        "content": ["type": "text", "text": "<system-reminder>\nWhile you were idle, 1 background subagent finished.\n</system-reminder>"],
                        "_meta": ["promptIndex": Self.nextPromptIndex(in: file), "syntheticPrompt": true, "hideFromScrollback": true]]),
            ]
        case "note":
            records = [record(["sessionUpdate": "turn_completed"], method: "_x.ai/session/update")]
        case "rewind":
            records = [record(["sessionUpdate": "rewind_marker", "target_prompt_index": Int(parts.count > 1 ? parts[1] : "") ?? 0],
                              method: "_x.ai/session/update")]
        default:
            return "unknown kind"
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return "no history file" }
        handle.seekToEndOfFile()
        for item in records {
            guard let data = try? JSONSerialization.data(withJSONObject: item) else { continue }
            handle.write(data)
            handle.write(Data("\n".utf8))
        }
        try? handle.close()
        return "wrote \(records.count)"
    }

    /// Captures one of this app's own windows. The function is hidden from the
    /// current SDK headers but still exported, so it is looked up by name.
    private func capture(_ window: NSWindow, to path: String) -> Bool {
        typealias Function = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return false }
        let function = unsafeBitCast(symbol, to: Function.self)
        // optionIncludingWindow = 8; boundsIgnoreFraming | bestResolution = 9
        guard let image = function(.null, 8, UInt32(window.windowNumber), 9)?.takeRetainedValue() else { return false }
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil
    }

    // MARK: Input

    private struct Element {
        var role: String
        var identifier: String
        var label: String
        var frame: NSRect
    }

    /// Every named accessibility element in the app's windows. Frames are
    /// in window coordinates measured from the top-left of `target`.
    ///
    /// The elements are asked for inside the app, from the same objects an
    /// assistive client is given, rather than through the system's
    /// accessibility service: that service answers nothing while the screen
    /// is locked, and a scripted run has to work with nobody at the Mac.
    /// SwiftUI only makes those objects once accessibility is in use, which
    /// `startIfRequested` says it is.
    private func elements() -> [Element] {
        guard let window = target else { return [] }
        var found: [Element] = []
        var seen = Set<ObjectIdentifier>()
        // SwiftUI's elements answer these without declaring that they do,
        // so each is asked for by name.
        func ask(_ node: NSObject, _ name: String) -> Any? {
            node.responds(to: NSSelectorFromString(name)) ? node.value(forKey: name) : nil
        }
        func visit(_ object: Any, depth: Int) {
            guard depth < 80, found.count < 4000, let node = object as? NSObject,
                  seen.insert(ObjectIdentifier(node)).inserted else { return }
            let identifier = ask(node, "accessibilityIdentifier") as? String ?? ""
            let label = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
                .compactMap { ask(node, $0) as? String }
                .first { !$0.isEmpty } ?? ""
            let frame = (ask(node, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
            if !identifier.isEmpty || !label.isEmpty, frame.width > 0 {
                found.append(Element(
                    role: ask(node, "accessibilityRole") as? String ?? "",
                    identifier: identifier,
                    label: label,
                    // Screen coordinates run up from the bottom; these run down from the window's top.
                    frame: NSRect(x: frame.minX - window.frame.minX, y: window.frame.maxY - frame.maxY,
                                  width: frame.width, height: frame.height)
                ))
            }
            for child in (ask(node, "accessibilityChildren") as? [Any]) ?? [] {
                visit(child, depth: depth + 1)
            }
        }
        for window in NSApp.windows where window.isVisible {
            visit(window, depth: 0)
            // A window lists what is in its frame, not always what it holds.
            if let content = window.contentView { visit(content, depth: 1) }
        }
        return found
    }

    private func details(of identifier: String) -> String {
        var lines: [String] = []
        var seen = Set<ObjectIdentifier>()
        func ask(_ node: NSObject, _ name: String) -> Any? {
            node.responds(to: NSSelectorFromString(name)) ? node.value(forKey: name) : nil
        }
        func visit(_ object: Any, depth: Int) {
            guard depth < 80, lines.count < 40, let node = object as? NSObject,
                  seen.insert(ObjectIdentifier(node)).inserted else { return }
            if (ask(node, "accessibilityIdentifier") as? String) == identifier {
                let said = ["accessibilityRole", "accessibilityLabel", "accessibilityTitle", "accessibilityValue",
                            "accessibilityHelp", "accessibilityRoleDescription", "isAccessibilityElement"]
                    .map { "\($0.replacingOccurrences(of: "accessibility", with: ""))=\(ask(node, $0).map { "\($0)" } ?? "-")" }
                lines.append("\(node.className) depth \(depth): " + said.joined(separator: " | "))
            }
            for child in (ask(node, "accessibilityChildren") as? [Any]) ?? [] { visit(child, depth: depth + 1) }
        }
        for window in NSApp.windows where window.isVisible {
            visit(window, depth: 0)
            if let content = window.contentView { visit(content, depth: 1) }
        }
        return lines.isEmpty ? "NOT FOUND \(identifier)" : lines.joined(separator: "\n")
    }

    /// `click:#identifier`, `click:@label`, or `click:x,y` measured from the window's top-left.
    private func click(_ argument: String) -> String {
        guard let window = target else { return "no window" }
        var point: NSPoint
        if argument.hasPrefix("#") || argument.hasPrefix("@") {
            let wanted = String(argument.dropFirst())
            let all = elements()
            // Only elements inside the window that takes input; a sheet hides the rest.
            let inside = all.filter { $0.frame.midX >= 0 && $0.frame.midY >= 0
                && $0.frame.midX <= window.frame.width && $0.frame.midY <= window.frame.height }
            let match = argument.hasPrefix("#")
                ? inside.first { $0.identifier == wanted }
                : (inside.first { $0.label == wanted } ?? inside.first { $0.label.hasPrefix(wanted) })
            guard let match else { return "NOT FOUND \(argument)" }
            point = NSPoint(x: match.frame.midX, y: window.frame.height - match.frame.midY)
        } else {
            let xy = argument.split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2 else { return "bad point" }
            point = NSPoint(x: xy[0], y: window.frame.height - xy[1])
        }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) {
                NSApp.postEvent(event, atStart: false)
            }
        }
        return "at \(Int(point.x)),\(Int(window.frame.height - point.y))"
    }

    /// Inserts text into whatever has keyboard focus, as typing would.
    private func type(_ text: String) -> String {
        guard let editor = target?.firstResponder as? NSTextView else {
            return "NO TEXT FOCUS (\(target?.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "nil"))"
        }
        editor.insertText(text.replacingOccurrences(of: "\\n", with: "\n"), replacementRange: editor.selectedRange())
        return ""
    }

    /// `key:return`, `key:escape`, `key:cmd+return`, `key:cmd+b` …
    private func scrollTranscriptToTop() -> Bool {
        guard let root = target?.contentView else { return false }
        var found: NSScrollView?
        func search(_ view: NSView) {
            for child in view.subviews {
                if let scroll = child as? NSScrollView, scroll.frame.height > 200,
                   (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 40,
                   found == nil || scroll.frame.width > (found?.frame.width ?? 0) {
                    found = scroll
                }
                search(child)
            }
        }
        search(root)
        guard let scroll = found, let document = scroll.documentView else { return false }
        let top = document.isFlipped ? 0 : max(document.frame.height - scroll.contentSize.height, 0)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: top))
        scroll.reflectScrolledClipView(scroll.contentView)
        return true
    }

    private func press(_ argument: String) -> String {
        guard let model = keyEvents(argument).first else { return "unknown key" }
        var flags: CGEventFlags = []
        if model.modifierFlags.contains(.command) { flags.insert(.maskCommand) }
        if model.modifierFlags.contains(.shift) { flags.insert(.maskShift) }
        if model.modifierFlags.contains(.option) { flags.insert(.maskAlternate) }
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: model.keyCode, keyDown: down) else {
                return "no event"
            }
            event.flags = flags
            event.postToPid(getpid())
        }
        return "posted"
    }

    /// Builds the press the way the keyboard driver would, so the characters match the
    /// current layout, and offers it to the menu bar.
    private func menuKey(_ argument: String) -> String {
        guard let model = keyEvents(argument).first,
              let press = CGEvent(keyboardEventSource: CGEventSource(stateID: .combinedSessionState),
                                  virtualKey: model.keyCode, keyDown: true) else { return "unknown key" }
        var flags: CGEventFlags = []
        if model.modifierFlags.contains(.command) { flags.insert(.maskCommand) }
        if model.modifierFlags.contains(.shift) { flags.insert(.maskShift) }
        if model.modifierFlags.contains(.option) { flags.insert(.maskAlternate) }
        press.flags = flags
        guard let event = NSEvent(cgEvent: press) else { return "no event" }
        let handled = NSApp.mainMenu?.performKeyEquivalent(with: event) == true
        return "\(handled ? "handled" : "not handled") chars=\(event.characters ?? "") plain=\(event.charactersIgnoringModifiers ?? "")"
    }

    private func key(_ argument: String) -> String {
        let events = keyEvents(argument)
        guard !events.isEmpty else { return "unknown key" }
        // A panel that holds the app until it is answered gets no key
        // presses when the app is not in front: nothing would ever dismiss it.
        if argument == "escape", !NSApp.isActive, let panel = NSApp.modalWindow as? NSSavePanel {
            panel.cancel(nil)
            return ""
        }
        if argument.hasPrefix("cmd+") {
            // With the screen locked, or another app in front, this app has
            // no key window, and Select All, which the menu hands to
            // whatever has the keyboard, has nowhere to go. It is given
            // straight to the text.
            if argument == "cmd+a", !NSApp.isActive, let editor = target?.firstResponder as? NSTextView {
                editor.selectAll(nil)
                return ""
            }
            // A command key is offered to the menu bar first, built the way
            // the keyboard driver builds it, which is the form the menu bar
            // matches against; a press made up by hand does not reliably
            // reach it, in front or not. Done from the event loop, as a real
            // press is: a command that puts up a panel does not come back
            // until the panel is answered, and the script has to go on
            // meanwhile to answer it. What the menu bar does not take is
            // posted as before.
            DispatchQueue.main.async {
                if !self.menuKey(argument).hasPrefix("handled") {
                    events.forEach { NSApp.postEvent($0, atStart: false) }
                }
            }
            return ""
        }
        events.forEach { NSApp.postEvent($0, atStart: false) }
        return ""
    }

    private func keyEvents(_ argument: String) -> [NSEvent] {
        guard let window = target else { return [] }
        var flags: NSEvent.ModifierFlags = []
        var name = argument
        for (prefix, flag) in [("cmd+", NSEvent.ModifierFlags.command), ("shift+", .shift), ("opt+", .option)] {
            if name.hasPrefix(prefix) {
                flags.insert(flag)
                name = String(name.dropFirst(prefix.count))
            }
        }
        let table: [String: (UInt16, String)] = [
            "return": (36, "\r"), "escape": (53, "\u{1B}"), "tab": (48, "\t"),
            "b": (11, "b"), "n": (45, "n"), "o": (31, "o"), ",": (43, ","),
            "k": (40, "k"), ".": (47, "."), "p": (35, "p"), "=": (24, "="), "+": (24, "+"), "-": (27, "-"),
            "0": (29, "0"), "c": (8, "c"), "v": (9, "v"), "a": (0, "a"), "delete": (51, "\u{7F}"),
            "f": (3, "f"), "g": (5, "g"), "e": (14, "e"), "/": (44, "/"),
            "up": (126, String(UnicodeScalar(0xF700)!)), "down": (125, String(UnicodeScalar(0xF701)!)),
        ]
        guard let (code, plain) = table[name] else { return [] }
        // A real keyboard reports a shifted letter in upper case only in the "ignoring modifiers" form.
        let characters = plain
        let unmodified = flags.contains(.shift) ? plain.uppercased() : plain
        return [NSEvent.EventType.keyDown, .keyUp].compactMap { type in
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: unmodified,
                isARepeat: false, keyCode: code
            )
        }
    }

    // MARK: Log

    private func log(step: String, note: String) {
        let state = state(step: step, note: note)
        guard let logPath,
              let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]),
              let handle = FileHandle(forWritingAtPath: logPath) else { return }
        handle.seekToEndOfFile()
        handle.write(data)
        handle.write(Data("\n".utf8))
        try? handle.close()
    }

    /// The app's state as a script may ask about it and as the log records it.
    private func state(step: String, note: String) -> [String: Any] {
        let transcript = model.selectedTranscript
        let last = transcript.entries.last
        var state: [String: Any] = [
            "step": step,
            "sinceLaunch": Date().timeIntervalSince(model.launched).rounded(toPlaces: 2),
            "t": (ProcessInfo.processInfo.systemUptime - started).rounded(toPlaces: 2),
            "selected": model.workspace.selectedSessionID ?? "",
            "title": model.selectedSession?.title ?? "",
            "project": model.currentProject?.directory ?? "",
            "sending": model.currentIsBusy,
            "shownTitle": model.selectedTitle,
            "listed": model.pinnedSessions.count + model.visibleProjects.reduce(0) { $0 + $1.sessions.count },
            "pinned": model.pinnedSessions.map(\.title),
            "archived": model.archivedSessions.count,
            "unread": model.unread.count,
            "queued": model.workspace.selectedSessionID.flatMap { model.queued[$0]?.count } ?? 0,
            "permMode": model.currentMode.rawValue,
            "modePending": model.modeChangePending,
            "contextUsed": model.contextUsage?.tokens ?? 0,
            "commands": model.commands.count,
            "attached": (model.attachments[model.composerKey] ?? []).map(\.name),
            "attachedKinds": (model.attachments[model.composerKey] ?? []).map { item -> String in
                if case .image = item { return "picture" }
                return "file"
            },
            "quick": model.quickOpenShown,
            "find": model.findShown ? "\(model.findHits.isEmpty ? 0 : min(model.findIndex, model.findHits.count - 1) + 1)/\(model.findHits.count)" : "",
            "asking": model.trashingSessionID ?? "",
            "editing": model.editTarget.map { "\($0.promptIndex)" } ?? "",
            "prompts": transcript.entries.filter { $0.kind == .user }.map { $0.promptIndex.map(String.init) ?? "-" }.joined(separator: ","),
            "userTexts": transcript.entries.filter { $0.kind == .user }.map { String($0.text.prefix(24)) },
            "box": model.composerDrafts[model.composerKey] ?? "",
            "renaming": model.renamingSessionID != nil,
            "awake": model.keepingAwake,
            "setup": "\(model.grokInstalled)/\(model.signedIn)",
            "signIn": model.signInState,
            "reading": model.readingAttachments.values.reduce(0, +),
            "grokPath": model.grokBinaryPath,
            "setupProblem": model.setupProblem ?? "",
            "sendkey": model.preferences.sendsWithCommandReturn ? "cmd" : "return",
            "busy": model.busySessions.count + model.startingProjects.count,
            "waiting": model.permissions.count,
            "behind": model.waitingPermissions,
            "held": model.workspace.selectedSessionID.flatMap { model.held[$0]?.map(\.text) } ?? [],
            "agents": model.runningAgents,
            "confirmed": model.confirmedSummary,
            "working": model.currentIsBusy,
            "heldCount": model.workspace.selectedSessionID.flatMap { model.held[$0]?.count } ?? 0,
            "ownTurns": model.ownTurns.count,
            "canStop": model.canStop,
            "active": NSApp.isActive,
            "keyWindow": window?.isKeyWindow ?? false,
            "savedState": (try? String(contentsOf: DeskStore.openSetURL(grokHome: model.home), encoding: .utf8)) ?? "",
            "pinnedDirs": model.workspace.pinnedDirectories,
            "ids": model.workspace.projects.flatMap { $0.sessions.map(\.id) },
            "doubted": model.doubted,
            "replaced": model.diskReplacements,
            "stateProblem": model.stateProblem.map { String($0.prefix(70)) } ?? "",
            "changed": transcript.changedFiles,
            // Lines in the command being asked about: newlines are escaped inside the request's JSON.
            "commandLines": model.currentPermission.map { $0.input.components(separatedBy: "\\n").count } ?? 0,
            "sessions": model.workspace.projects.reduce(0) { $0 + $1.sessions.count },
            "loading": model.loadingSessionIDs.count,
            "permission": model.currentPermission?.title ?? "",
            "options": (model.currentPermission?.options ?? []).map { "\($0.kind): \($0.name)" },
            "status": model.currentStatus,
            "notice": model.currentNotice,
            "folder": model.folderProblem.map { String($0.prefix(60)) } ?? "",
            "missing": model.missingFolders.count,
            "entries": transcript.entries.count,
            "blocks": transcript.blocks.count,
            "last": last.map { "\($0.kind.rawValue): \($0.text.prefix(160))" } ?? "",
            "mode": model.preferences.colorMode.rawValue,
            "appearance": NSApp.effectiveAppearance.name.rawValue,
            "windowAppearance": window?.effectiveAppearance.name.rawValue ?? "",
            "sheetAppearance": window?.attachedSheet?.effectiveAppearance.name.rawValue ?? "",
            "lights": window?.standardWindowButton(.closeButton).map { button in
                let frame = button.convert(button.bounds, to: nil)
                return "\(Int(frame.midX)),\(Int((window?.frame.height ?? 0) - frame.midY))"
            } ?? "",
            "prose": model.preferences.proseFont.rawValue,
            "fontSize": model.preferences.fontSize,
            "sidebarHidden": model.preferences.sidebarHidden,
            "sidebarWidth": model.preferences.sidebarWidth,
            "collapsed": model.preferences.collapsedProjects.count,
            "search": model.searchQuery,
            "projects": model.workspace.projects.count,
            "visibleProjects": model.visibleProjects.count,
            "visibleSessions": model.visibleProjects.reduce(0) { $0 + $1.sessions.count },
            "settings": model.showingSettings,
            "model": model.modelID,
            "effort": model.effortID,
            "context": model.contextTokens,
            "usage": model.usage?.percentText ?? (model.usageUnavailable ? "unavailable" : "pending"),
            "focus": target?.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "",
            "composer": model.composerDrafts[
                model.workspace.selectedSessionID ?? "new:" + (model.currentProject?.directory ?? "")
            ] ?? "",
        ]
        if let window { state["size"] = "\(Int(window.frame.width))x\(Int(window.frame.height))" }
        if !note.isEmpty { state["note"] = note }
        return state
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10, Double(places))
        return (self * factor).rounded() / factor
    }
}
#endif
