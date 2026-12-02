import AppKit
import Foundation
import GrokDeskCore
import SwiftUI

/// Model, reasoning effort and context window for one session, or for the next new one.
struct Controls: Equatable {
    var model = ""
    var effort = ""
    var window = 0
}

/// A message handed back to the message box because it never reached Grok.
struct RestoredDraft: Equatable {
    var key: String
    var text: String
    /// True when the text takes the place of whatever is in the box, as when a
    /// sent message comes back to be edited.
    var replaces = false
    var token = UUID()
}

/// The model or effort chosen for a session did not take. `refused` is true
/// when Grok said no; false when it never answered, so that whether the
/// change was made is not known.
struct ControlsRejected: Error {
    let reason: String
    var refused = true
}

/// The conversation on screen is not the one Grok holds any more, so it must
/// not be cut on the strength of what is on screen.
private struct HistoryMoved: Error {}

/// A session's history could not be read, so what Grok holds is not known.
private struct HistoryUnreadable: Error {}

/// Grok answered that a cut was made, and the cut is not in its record.
private struct CutUnconfirmed: Error {}

/// Grok began a turn of its own while something was being made ready for
/// it here.
private struct OwnTurnRunning: Error {}

/// The Grok that is installed offers no way of signing in from here.
private struct SignInUnavailable: Error {}

/// How a sign-in asked of Grok came out, once it has. Used on the main actor only.
@MainActor
private final class SignInOutcome {
    var result: Result<Void, Error>?
}

/// Where a sign-in begun from this app has got to.
enum SignInProgress: Equatable {
    /// Grok has been asked and has not yet said which page to open.
    case starting
    /// The page is open in the browser, and the person is expected there.
    case waiting(URL)
    /// It did not finish, and why.
    case failed(String)
}

/// One of your messages, chosen to be edited and sent again.
struct EditTarget: Equatable, Identifiable {
    let sessionID: String
    let entryID: String
    let promptIndex: Int
    let text: String
    let hadAttachments: Bool

    var id: String { entryID }
}

/// A message typed while Grok was still working, held until the turn ends.
/// A message box at one moment: its key, and how many times its session
/// had by then come to stand for another copy.
struct ComposerTicket: Equatable {
    let key: String
    let epoch: Int
}

/// Files that are on their way to a message box and not yet in it: which
/// box, and how many times the files being read for it had by then been
/// given up on.
struct ExpectedAttachments: Equatable {
    let ticket: ComposerTicket
    let epoch: Int
}

struct QueuedMessage: Equatable, Identifiable {
    let id = UUID()
    var text: String
    var attachments: [PromptAttachment]
}

@MainActor
final class AppModel: ObservableObject {
    @Published var workspace: Workspace
    @Published var draft = ""
    @Published var usage: PlanUsage?
    @Published var usageUnavailable = false
    @Published var models: [DeskModel] = []
    @Published var preferences = DeskPreferences()
    @Published var searchQuery = ""
    @Published var showingSettings = false
    /// False until the first load, so the window does not flash the empty state.
    @Published private(set) var ready = false
    /// The project a new session will start in while no session is open.
    @Published private(set) var draftDirectory: String?
    /// Sessions whose history is being read from disk.
    @Published private(set) var loadingSessionIDs: Set<String> = []

    // Every session runs on its own. Nothing below is shared between sessions,
    // so Grok can be working in several at once.

    /// Sessions with a turn in progress.
    @Published private(set) var busySessions: Set<String> = [] {
        didSet { updateKeepAwake() }
    }
    /// Projects where a new session is being created and has no id yet.
    @Published private(set) var startingProjects: Set<String> = []
    /// Permission requests waiting for an answer, by session.
    @Published private(set) var permissions: [String: PermissionRequest] = [:] {
        didSet { updateDockBadge() }
    }
    /// Sessions where Grok finished while you were looking elsewhere.
    @Published private(set) var unread: Set<String> = []
    /// Messages waiting for the current turn to end, by session.
    @Published private(set) var queued: [String: [QueuedMessage]] = [:]
    /// Messages that were queued when a turn was stopped or failed. They are
    /// kept as written and go nowhere until the reader sends or removes them.
    @Published private(set) var held: [String: [QueuedMessage]] = [:]
    /// Files and images waiting to be sent, by `composerKey`.
    @Published var attachments: [String: [PromptAttachment]] = [:]
    /// The slash commands Grok last said it understands.
    @Published private(set) var commands: [SlashCommand] = []
    /// The permission mode the next new session starts in, as a `PermissionMode` raw value.
    @Published private(set) var draftMode = ""
    /// False when the Grok CLI cannot be found, or has never been signed in.
    @Published private(set) var grokInstalled = true
    @Published private(set) var signedIn = true
    /// A sign-in begun from this app and not yet finished, if there is one.
    @Published private(set) var signInProgress: SignInProgress?
    /// Why the `grok` that was chosen in Settings was not taken, if it was not.
    @Published var setupProblem: String?
    /// The message boxes that files are still being read for.
    @Published private(set) var readingAttachments: [String: Int] = [:]
    /// The process a sign-in is being asked of, and what is asking.
    private var signInClient: ACPClient?
    private var signInTask: Task<Void, Never>?
    /// The processes of sign-ins that were called off, until each has been
    /// stopped: still this app's to end when it quits.
    private var signInsLeaving: [ACPClient] = []
    /// When Grok has refused the sign-in it has saved: that file as it
    /// then stood. Until it changes, having one does not count as being
    /// signed in. The outer nil is "Grok has refused nothing".
    private var refusedSignIn: Date??
    /// When Grok has made or opened a session: the saved sign-in as it
    /// then stood, which may be none at all (a key in the environment, or
    /// a company's own way of signing in). Until it changes, Grok is
    /// taken to be signed in whatever the file says.
    private var acceptedSignIn: Date??
    /// What trying each `grok` that was found came to: whether it is a
    /// Grok Build this app can talk to, and the file as it stood when
    /// tried. One that is not is passed over when `grok` is looked for.
    private var grokVerdicts: [String: (stamp: Date?, speaks: Bool)] = [:]
    private var grokBeingTried: Set<String> = []
    /// Goes up when the files being read for a message box are given up
    /// on, so that they are not put in it if they do arrive.
    private var attachEpochs: [String: Int] = [:]
    @Published var quickOpenShown = false
    @Published var archivedShown = false
    /// The session whose name is being edited in the sidebar.
    @Published var renamingSessionID: String?
    /// Project and session folders that are not on disk any more.
    @Published private(set) var missingFolders: Set<String> = []
    /// The message waiting on "Edit this message?".
    @Published var editTarget: EditTarget?
    /// Sessions Grok is being taken back to an earlier message in.
    @Published private(set) var rewinding: Set<String> = []
    /// The session waiting on "Move to Trash?".
    @Published var trashingSessionID: String?
    /// Find in the open conversation.
    @Published var findShown = false
    @Published var findQuery = ""
    @Published var findIndex = 0
    /// The Settings page to open on, when something other than the first is wanted.
    var settingsStart: String?
    /// The mode each running agent was started in. A session whose mode has
    /// changed since gets a fresh agent with its next message.
    private var launchedModes: [String: String] = [:]
    private var awakeActivity: NSObjectProtocol?
    let notifier = Notifier()
    /// The last error, by session, or by `composerKey` for a session not yet created.
    @Published private(set) var statuses: [String: String] = [:]
    /// Something worth knowing about a session that is not a failure: a compaction
    /// that finished, a command that had nothing to show. Keyed like `statuses`.
    @Published private(set) var notices: [String: String] = [:]
    /// A message that could not be handed to Grok, given back to its message box.
    @Published private(set) var restoredDraft: RestoredDraft?
    /// Unsent text by `composerKey`, so switching sessions does not carry a draft along or lose it.
    var composerDrafts: [String: String] = [:]

    /// What the pickers show for the next new session.
    @Published private var draftControls = Controls()
    /// What each session is set to, once it has been talked to.
    @Published private var sessionControls: [String: Controls] = [:]
    /// Grok's own defaults. A new session only sends what differs from these.
    private var defaultControls = Controls()
    /// Pickers changed by hand for a session and not yet sent: "model", "effort", "window".
    private var touchedControls: [String: Set<String>] = [:]
    /// The settings the running agent says it accepts.
    /// The settings each session's agent says it accepts, by session. One
    /// session's answer says nothing about another's.
    @Published private(set) var settableOptions: [String: Set<String>] = [:]
    /// The same for the agent most recently heard from, for a session not yet started.
    private var latestSettableOptions: Set<String> = []

    let home: URL
    #if DEBUG
    let launched = Date()
    #endif
    /// One `grok agent stdio` process per session that has been talked to.
    private var agents: [String: AgentLink] = [:]
    /// Processes still being started and loaded, which `agents` does not hold
    /// yet. Kept so Stop and Quit can reach them and a failed start is cleaned up.
    private var startingAgents: [String: AgentLink] = [:]
    /// Sessions whose message has been handed to Grok and not yet answered.
    private var promptInFlight: Set<String> = []
    /// Sessions where Stop was pressed before the message had been sent.
    private var stopRequested: Set<String> = []
    /// Projects where Stop was pressed while a new session was still being started.
    private var stoppedDrafts: Set<String> = []
    /// The process of a new session that does not have its id yet, by project.
    private var startingDraftAgents: [String: AgentLink] = [:]
    /// The latest model or effort change on its way to each session's agent.
    /// A message waits for it, so the change is never applied after the message
    /// it was meant for. Each one ends with why it, or a change it was waiting
    /// behind, did not take, and with nil when all of them did.
    private var configTasks: [String: Task<ControlsRejected?, Never>] = [:]
    /// Counts what is done here to each session's history: a turn starting, a
    /// cut, the history being taken from disk again. Whatever was read or
    /// asked for under one count is out of date once the count has moved on.
    private var historyRevision: [String: Int] = [:]
    /// Sessions whose conversation on screen cannot be vouched for: the
    /// history could not be read, or something else wrote to it while a turn
    /// was running here. Nothing is sent to one or cut in one until its
    /// history has been read again.
    @Published private(set) var suspect: Set<String> = []
    #if DEBUG
    private var flippedHelpers = false
    #endif
    /// The ids of the turns this app's agents have run in each session: the
    /// turns it asked for, and the ones Grok started on its own in a process
    /// of this app's. A turn found in a session's history is the app's own
    /// when its id is here, and was run somewhere else when it is not.
    private let ledger = PromptLedger()
    /// Sessions in which Grok is running a turn it began itself (a loop
    /// firing, a background agent reporting back) while nothing is being
    /// asked here. That is work like any other: it can be stopped, a
    /// message sent meanwhile waits for it, and the session is not cut or
    /// moved to the Trash under it.
    @Published private(set) var ownTurns: Set<String> = [] {
        didSet { if ownTurns != oldValue { updateKeepAwake() } }
    }
    /// One per press of Stop on a turn Grok began itself.
    private var ownStopTokens: [String: UUID] = [:]
    /// Sessions in which a turn Grok began itself ended, short of its end,
    /// while the turn before it was still being seen to here. Kept by
    /// session: the agent that ran it may be gone by the time it matters.
    private var ownCutShort: Set<String> = []
    /// Counts the times a message box has been emptied from here, so the
    /// box on screen looks again at what it should hold.
    @Published private(set) var draftResets = 0
    /// Counts, for each message box, the times its session has come to
    /// stand for another copy. A file on its way to the box from before
    /// then was meant for the copy that is gone.
    private var composerEpochs: [String: Int] = [:]
    /// Folders chosen as projects before the saved list had been read.
    private var pendingPins: [String] = []
    /// What is still held for a session id that was missing from the last
    /// reading of the list, and which copy of the session it belongs to.
    private var keptCopies: [String: String] = [:]
    /// Counts every change made here to the list of sessions. A reading of
    /// the list from disk that was started under an older count is dropped.
    private var listRevision = 0
    /// The question, still unanswered, of what number Grok gave a message.
    private var numbering: [String: Task<[RewindPoint]?, Never>] = [:]
    /// How long Grok is given to cut a conversation before the cut is taken
    /// to have gone wrong.
    var rewindTimeout: TimeInterval = 120
    /// Said once, in an alert, when the saved pins and names could not be
    /// read or could not be written.
    @Published var stateProblem: String?
    private var saveFailureSaid = false
    #if DEBUG
    /// How many times a conversation has been taken from disk again because
    /// it had changed elsewhere. For scripted runs.
    private(set) var diskReplacements = 0
    var runningAgents: Int { agents.values.filter { $0.client.isRunning }.count }
    var doubted: Int { suspect.count }
    /// The model and effort Grok last confirmed for the open session.
    var confirmedSummary: String {
        guard let id = workspace.selectedSessionID, let controls = confirmedControls[id] else { return "" }
        return "\(controls.model)/\(controls.effort)"
    }
    #endif
    private var didBootstrap = false
    /// Sessions whose agent ignored Stop and had its process ended instead.
    private var forcedStops: Set<String> = []
    /// One per press of Stop, so an old press cannot end a newer turn.
    private var stopTokens: [String: UUID] = [:]
    /// How long a turn is given to end after Stop before the agent's process
    /// is ended for it. Grok normally winds down in a second or two.
    var stopGrace: TimeInterval = 15
    /// Permission requests that arrived while another was already on screen
    /// for the same session, oldest first.
    private var pendingPermissions: [String: [PermissionRequest]] = [:]
    /// What each session's history file looked like when it was last read or
    /// last written by a turn run here. A different look means Grok's own
    /// terminal has been at the session since.
    private var transcriptStamps: [String: FileStamp] = [:]
    private var refreshing: Set<String> = []
    private var checkingSessionList = false
    /// The model and effort Grok last confirmed for each session, to go back to
    /// when it turns a change down.
    private var confirmedControls: [String: Controls] = [:]
    private var didWatchTerminate = false
    private var didWatchUsage = false

    init() {
        home = GrokHome.resolve()
        workspace = Workspace()
        preferences = DeskPreferences.load(grokHome: home)
        // One window, so the tab-bar items would only be dead weight in the menus.
        NSWindow.allowsAutomaticWindowTabbing = false
        #if DEBUG
        if let grace = DebugFlags.stopGrace { stopGrace = grace }
        if let timeout = DebugFlags.rewindTimeout { rewindTimeout = timeout }
        #endif
        applyAppearance()
    }

    /// Light, dark, or whatever the system is using. Set on the application so
    /// every window follows at once: the main window, sheets and menus.
    private func applyAppearance() {
        guard let app = NSApp else { return }
        switch preferences.colorMode {
        case .light: app.appearance = NSAppearance(named: .aqua)
        case .dark: app.appearance = NSAppearance(named: .darkAqua)
        case .system: app.appearance = nil
        }
    }

    var report: LaunchReport { LaunchReport.make(from: workspace) }

    var selectedSession: SessionInfo? {
        guard let id = workspace.selectedSessionID else { return nil }
        return workspace.session(id: id)
    }

    var selectedTranscript: Transcript {
        guard let id = workspace.selectedSessionID else { return Transcript() }
        return workspace.transcripts[id] ?? Transcript()
    }

    /// The project of the open session, or the one a new session will start in.
    var currentProject: Project? {
        if let id = workspace.selectedSessionID {
            return workspace.projects.first { $0.sessions.contains { $0.id == id } }
        }
        if let draftDirectory, let project = workspace.project(directory: draftDirectory) {
            return project
        }
        return workspace.projects.first
    }

    /// Closes the open session and shows an empty composer for a new one.
    func startDraft(in directory: String? = nil) {
        // Not before the projects have been read: there would seem to be none.
        guard ready else { return }
        guard !workspace.projects.isEmpty else {
            pickFolder()
            return
        }
        let target = directory.map(SessionPaths.stripTrailingSlash)
            ?? currentProject?.directory
            ?? workspace.projects.first?.directory
        draftDirectory = target
        workspace.selectedSessionID = nil
    }

    /// Identifies the message box on screen: the open session, or a new one in a project.
    var composerKey: String {
        workspace.selectedSessionID ?? "new:" + (currentProject?.directory ?? "")
    }

    func isBusy(_ sessionID: String?) -> Bool {
        guard let sessionID else { return false }
        return busySessions.contains(sessionID) || runsOwnTurn(sessionID)
    }

    /// Grok is running a turn it began itself in this session's process.
    func runsOwnTurn(_ sessionID: String) -> Bool {
        guard ownTurns.contains(sessionID), let agent = agents[sessionID] else { return false }
        return agent.ownTurn != nil && agent.client.isRunning
    }

    /// Grok is working in what is on screen: the open session, or the new one being created.
    var currentIsBusy: Bool {
        if let id = workspace.selectedSessionID { return isBusy(id) }
        return startingProjects.contains(currentProject?.directory ?? "")
    }

    var currentPermission: PermissionRequest? {
        workspace.selectedSessionID.flatMap { permissions[$0] }
    }

    /// Requests in the open session that are waiting behind the one on screen.
    var waitingPermissions: Int {
        workspace.selectedSessionID.flatMap { pendingPermissions[$0]?.count } ?? 0
    }

    var currentStatus: String { statuses[composerKey] ?? "" }
    var currentNotice: String {
        if let sessionID = workspace.selectedSessionID, rewinding.contains(sessionID) {
            return "Going back to that message…"
        }
        return notices[composerKey] ?? ""
    }

    /// Stop is offered whenever a process is doing something for what is on
    /// screen: a turn, a session being started, or a session being taken back
    /// to an earlier message.
    var canStop: Bool {
        if let sessionID = workspace.selectedSessionID {
            // A question on screen can always be stopped, whether or not
            // any turn is known to be behind it.
            return isBusy(sessionID) || rewinding.contains(sessionID) || permissions[sessionID] != nil
        }
        return currentProject.map { startingProjects.contains($0.directory) } ?? false
    }

    func bootstrap() {
        // Called when the window appears, which can happen more than once.
        guard !didBootstrap else { return }
        didBootstrap = true
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopAgents()
            }
        }
        preferences = DeskPreferences.load(grokHome: home)
        applyAppearance()
        draftMode = preferences.defaultPermissionMode
        commands = Self.cachedCommands(in: home)
        checkSetup()
        notifier.onOpen = { [weak self] sessionID in self?.select(sessionID: sessionID) }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Grok may have been installed, or signed in to, in Terminal
                // since: that is where the screen sends a new arrival.
                self.checkSetup()
                guard self.ready else { return }
                // A folder may have been moved or put back while the app was in the background,
                // and Grok's own terminal may have started or continued a session.
                self.checkFolders()
                self.refreshSessionList()
                guard let sessionID = self.workspace.selectedSessionID else { return }
                self.unread.remove(sessionID)
                self.refreshIfChanged(sessionID)
            }
        }
        if models.isEmpty { takeCatalog(SessionControls.catalog(in: home), current: "") }
        watchUsage()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        for window in NSApp.windows {
            window.makeKeyAndOrderFront(nil)
        }
        // The list of sessions is one small file for every session Grok has
        // ever stored, its helpers included: hundreds on a busy machine. It is
        // read off the main thread, with the window already up. Histories are
        // read the same way: the one on screen now, the rest when opened.
        discover()
    }

    /// Reads the list of sessions for the first time. Settings can be opened
    /// while it is being read, and whether Grok's helper sessions are listed
    /// can be changed there: a reading made under the old answer is thrown
    /// away and made again.
    private func discover() {
        let home = home
        let helpers = preferences.showsHelperSessions
        #if DEBUG
        if DebugFlags.flipsHelpersAtStart, !flippedHelpers {
            flippedHelpers = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.updatePreferences { $0.showsHelperSessions.toggle() }
            }
        }
        if let directory = DebugFlags.pinsAtStart, !flippedHelpers {
            flippedHelpers = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.pin(directory) }
        }
        #endif
        Task.detached(priority: .userInitiated) {
            let found = SessionStore.projects(in: home, includeHelpers: helpers)
            #if DEBUG
            DebugFlags.hold(DebugFlags.listDelay)
            #endif
            await MainActor.run {
                guard self.preferences.showsHelperSessions == helpers else {
                    self.discover()
                    return
                }
                self.open(found)
            }
        }
    }

    /// Finishes starting up once the sessions on disk have been read.
    private func open(_ found: [Project]) {
        workspace = DeskStore.load(
            grokHome: home, loadTranscripts: false, includeHelpers: preferences.showsHelperSessions,
            projects: found
        )
        let wantsFullLog = !(ProcessInfo.processInfo.environment["GROK_DESK_LOG"] ?? "").isEmpty
        let selected = workspace.selectedSessionID
        for id in workspace.openSessionIDs where id == selected || wantsFullLog {
            loadTranscript(of: id)
        }
        checkFolders()
        ready = true
        let waiting = pendingPins
        pendingPins = []
        for directory in waiting { pin(directory) }
        if let last = waiting.last { startDraft(in: last) }
        sayIfStateWasLost()
        writeLog()
        scheduleSnapshot()
        #if DEBUG
        DebugDriver.startIfRequested(model: self)
        #endif
    }

    func pin(_ directory: String) {
        // Adding a folder needs nothing read from disk: every session Grok
        // holds is already listed, under its folder, from when the app started.
        let path = SessionPaths.stripTrailingSlash(directory)
        // Chosen while the app was still starting: added once the saved
        // list is in, so that it joins that list rather than replacing it.
        guard ready else {
            pendingPins.append(path)
            return
        }
        if !workspace.pinnedDirectories.contains(path) {
            workspace.pinnedDirectories.append(path)
        }
        if workspace.project(directory: path) == nil {
            workspace.projects.append(Project(directory: path, encodedName: SessionPaths.encode(path), sessions: []))
            workspace.projects.sort { $0.directory < $1.directory }
        }
        listRevision += 1
        persist()
        checkFolders()
    }

    /// Writes the pins, names and open sessions, and says so, once, if that
    /// cannot be done.
    private func persist() {
        // Until the saved list has been read there is nothing here to save
        // but an empty one, which would take its place.
        guard ready else { return }
        guard !DeskStore.save(workspace, grokHome: home), !saveFailureSaid else { return }
        saveFailureSaid = true
        if stateProblem == nil {
            stateProblem = "GDesk could not save its list of pins, names and open sessions to \(shortPath(DeskStore.openSetURL(grokHome: home).path)). Changes to them will be lost when it quits. Your conversations are kept by Grok and are not affected."
        }
    }

    /// A path with the home folder written as "~".
    private func shortPath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    /// Tells the reader when the saved pins and names could not be used.
    private func sayIfStateWasLost() {
        switch workspace.savedState {
        case .fine:
            break
        case .setAside(let path):
            stateProblem = "GDesk could not read its saved list of pins, names and open sessions, so it has started that list again. What was in the file is kept at \(shortPath(path)). Your conversations are kept by Grok and are not affected."
        case .blocked:
            saveFailureSaid = true
            stateProblem = "GDesk could not read its saved list of pins, names and open sessions at \(shortPath(DeskStore.openSetURL(grokHome: home).path)), and is leaving that file as it is. Pins, names and the order of sessions will not be remembered until it can be read. Your conversations are kept by Grok and are not affected."
        }
    }

    /// Takes the session list from disk again, keeping what is open and
    /// already loaded. `found` is the list of sessions on disk when it has
    /// already been read off the main thread. The pins, names and order come
    /// from what is in memory, not from the saved file, so a change that
    /// could not be saved is not undone by looking at the list.
    func reloadSessions(found: [Project]? = nil) {
        let before = workspace
        let selected = workspace.selectedSessionID
        workspace = DeskStore.load(
            grokHome: home, loadTranscripts: false, includeHelpers: preferences.showsHelperSessions,
            projects: found,
            state: OpenSet(
                pinnedDirectories: before.pinnedDirectories,
                openSessionIDs: before.openSessionIDs,
                sessionOrder: before.sessionOrder,
                selectedSessionID: before.selectedSessionID,
                pinnedSessionIDs: before.pinnedSessionIDs,
                archivedSessionIDs: before.archivedSessionIDs,
                customTitles: before.customTitles,
                sessionModes: before.sessionModes
            )
        )
        workspace.savedState = before.savedState
        workspace.transcripts = before.transcripts
        // A session being worked in here stays exactly as it was listed,
        // whatever the disk says: one just created has nothing written to it
        // yet, and one with a process running is that process's session.
        let live = busySessions.union(rewinding).union(agents.keys).union(startingAgents.keys)
        for id in live {
            guard let project = before.project(of: id),
                  let session = project.sessions.first(where: { $0.id == id }) else { continue }
            for index in workspace.projects.indices {
                workspace.projects[index].sessions.removeAll { $0.id == id }
            }
            if let index = workspace.projects.firstIndex(where: { $0.directory == project.directory }) {
                workspace.projects[index].sessions.insert(session, at: 0)
            } else {
                workspace.projects.append(Project(
                    directory: project.directory, encodedName: project.encodedName, sessions: [session]
                ))
                workspace.projects.sort { $0.directory < $1.directory }
            }
            if before.openSessionIDs.contains(id), !workspace.openSessionIDs.contains(id) {
                workspace.openSessionIDs.append(id)
            }
        }
        // An id can come to stand for another folder: of two copies of a
        // session only one is listed, the one touched last, and that can
        // change. What is held for the id then belongs to the other copy. It
        // is let go of, so that nothing read from one copy is shown, sent to
        // or moved to the Trash as the other.
        //
        // A session missing from this reading is another matter. A summary
        // caught half written, or a folder that could not be listed, makes a
        // session look gone when it is not, and what is held for it may be
        // all there is of something (a message Grok never recorded). So it
        // is kept, with a note of which copy it belongs to, and let go of
        // only when the session's folder is really gone or the id comes
        // back naming another copy.
        var forgotten = false
        for project in before.projects {
            for old in project.sessions where !live.contains(old.id) {
                let was = Self.copy(old, in: project)
                guard let now = copy(of: old.id) else {
                    let folder = SessionStore.historyFile(grokHome: home, session: old, in: project)
                        .deletingLastPathComponent()
                    // Let go of only when the folder is certainly gone. One
                    // that cannot be looked at just now is not.
                    if SessionStore.isGone(folder) {
                        forgetCopy(old.id, replaced: false)
                        forgotten = true
                    } else {
                        keptCopies[old.id] = was
                    }
                    continue
                }
                if now != was {
                    forgetCopy(old.id, replaced: true)
                    forgotten = true
                }
            }
        }
        for (id, was) in keptCopies {
            guard let now = copy(of: id) else { continue }
            keptCopies[id] = nil
            if now != was, !live.contains(id) {
                forgetCopy(id, replaced: true)
                forgotten = true
            }
        }
        // The permission mode chosen for a copy went with it.
        if forgotten { persist() }
        listRevision += 1
        if let selected, workspace.session(id: selected) != nil { workspace.selectedSessionID = selected }
        if let id = workspace.selectedSessionID { loadTranscript(of: id) }
        checkFolders()
    }

    /// Which copy of a session is meant: where Grok keeps it and the folder
    /// it runs in. Two copies of one session share an id and differ in this.
    private static func copy(_ session: SessionInfo, in project: Project) -> String {
        // A session made here has no folder noted until it is read from
        // disk; it is kept under its project's folder.
        "\(session.folder.isEmpty ? project.encodedName : session.folder)|\(session.directory)"
    }

    /// The copy an id stands for in the list as it is now, or nil when the
    /// id is not listed.
    private func copy(of sessionID: String) -> String? {
        guard let project = workspace.project(of: sessionID),
              let session = project.sessions.first(where: { $0.id == sessionID }) else { return nil }
        return Self.copy(session, in: project)
    }

    static let heldForLostSession = "The session this was written for is no longer in Grok's record. What you had written for it is held here and goes nowhere unless you send it."
    static let heldForAnotherCopy = "Grok now keeps another copy of this session, and that is the one shown. What you had written for the first copy is held here and goes nowhere unless you send it."

    /// Lets go of everything held for a session id that now names another
    /// copy of the session (`replaced`), or whose session is gone.
    private func forgetCopy(_ sessionID: String, replaced: Bool) {
        touchHistory(sessionID)
        retireAgent(of: sessionID)
        // Always approve, chosen for one copy, is not a choice made for another.
        workspace.sessionModes[sessionID] = nil
        workspace.transcripts[sessionID] = nil
        transcriptStamps[sessionID] = nil
        suspect.remove(sessionID)
        sessionControls[sessionID] = nil
        confirmedControls[sessionID] = nil
        touchedControls[sessionID] = nil
        settableOptions[sessionID] = nil
        statuses[sessionID] = nil
        notices[sessionID] = nil
        if editTarget?.sessionID == sessionID { editTarget = nil }
        if trashingSessionID == sessionID { trashingSessionID = nil }
        keptCopies[sessionID] = nil
        // What was waiting to be sent, and what was being written in the
        // box, was meant for the other copy. None of it is thrown away and
        // none of it goes to this copy on its own: it is held, to be sent,
        // changed or removed by hand.
        var kept = queued.removeValue(forKey: sessionID) ?? []
        let words = (composerDrafts[sessionID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments[sessionID] ?? []
        // A file still on its way to this box was meant for the copy that
        // is gone, and is held too when it arrives. The same when the
        // session's folder is simply gone: another copy may turn up under
        // the id later, with nothing to say it is another.
        composerEpochs[sessionID, default: 0] += 1
        if !words.isEmpty || !files.isEmpty {
            kept.append(QueuedMessage(text: words, attachments: files))
            composerDrafts[sessionID] = nil
            attachments[sessionID] = nil
            // Counted, not handed over as one value: several boxes may be
            // emptied in one go, and each has to hear of it.
            draftResets += 1
        }
        if !kept.isEmpty { held[sessionID, default: []].append(contentsOf: kept) }
        if held[sessionID]?.isEmpty == false {
            notices[sessionID] = replaced ? Self.heldForAnotherCopy : Self.heldForLostSession
        }
    }

    /// The same, with the reading done off the main thread: there is one small
    /// file to open for every session Grok has ever stored.
    private func rereadSessions() {
        listRevision += 1
        let revision = listRevision
        let home = home
        let helpers = preferences.showsHelperSessions
        Task.detached(priority: .userInitiated) {
            let found = SessionStore.projects(in: home, includeHelpers: helpers)
            #if DEBUG
            DebugFlags.hold(DebugFlags.listDelay)
            #endif
            await MainActor.run {
                // Asked for again since, or the list was changed here: this
                // reading is of an older state.
                guard revision == self.listRevision else { return }
                self.reloadSessions(found: found)
            }
        }
    }

    /// Notes which project and session folders are gone, so they can be marked
    /// and nothing is sent into them.
    func checkFolders() {
        let folders = Set(workspace.projects.map(\.directory) + workspace.projects.flatMap { $0.sessions.map(\.directory) })
        let missing = MissingFolder.among(folders)
        if missing != missingFolders { missingFolders = missing }
    }

    /// The folder a message from the message box would run in.
    private var targetFolder: (path: String, continuing: Bool)? {
        if let session = selectedSession { return (session.directory, true) }
        return currentProject.map { ($0.directory, false) }
    }

    /// Why nothing can be sent right now because of the folder, or nil when the folder is there.
    var folderProblem: String? {
        guard let target = targetFolder, missingFolders.contains(target.path) else { return nil }
        return MissingFolder.message(path: target.path, continuing: target.continuing)
    }

    /// Whether Grok is there to talk to: the CLI on disk and a saved sign-in.
    func checkSetup() {
        let path = grokBinaryPath
        let installed = FileManager.default.isExecutableFile(atPath: path)
        if installed { tryGrok(at: path) }
        var signed = UsageService.isSignedIn(grokHome: home)
        let stamp = signInStamp
        // A saved sign-in that Grok has turned down is not one, for as long
        // as it is the same file. Signing in again writes a new one.
        if let refused = refusedSignIn {
            if refused == stamp { signed = false } else { refusedSignIn = nil }
        }
        // Grok signs in by other means too, which leave no file: a key in
        // the environment it is started with, or its having just made a
        // session, which it does for nobody who is not signed in.
        if !signed, refusedSignIn == nil {
            if let accepted = acceptedSignIn, accepted == stamp { signed = true }
            if !(ProcessInfo.processInfo.environment["XAI_API_KEY"] ?? "").isEmpty { signed = true }
        }
        #if DEBUG
        if DebugFlags.assumesSignedIn { signed = true }
        #endif
        if installed != grokInstalled { grokInstalled = installed }
        if signed != signedIn {
            signedIn = signed
            if signed { refreshUsage() }
        }
        if installed { setupProblem = nil }
        // Grok writes its list of models once it has run signed in, which
        // may have happened in Terminal since this app was opened.
        if models.isEmpty, installed, signed { takeCatalog(SessionControls.catalog(in: home), current: "") }
    }

    var grokBinaryPath: String {
        GrokBinary.resolve(chosen: preferences.grokPath) { path in
            guard FileManager.default.isExecutableFile(atPath: path) else { return false }
            // Passed over only as the file it was when it was tried. One
            // that has been replaced since (Grok installed over it, or
            // updated) is a candidate again, and is tried again.
            if let verdict = self.grokVerdicts[path], !verdict.speaks, verdict.stamp == Self.stamp(of: path) { return false }
            return true
        }
    }

    /// The `grok` to start a process with. When none that will do has been
    /// found this throws what a missing program throws, before any process
    /// is made: the bare word `grok` that stands for "none" would otherwise
    /// be looked for in whatever folder the app happened to be started in.
    private func grokToRun() throws -> String {
        let path = grokBinaryPath
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return path
    }

    private static func stamp(of path: String) -> Date? {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return (try? FileManager.default.attributesOfItem(atPath: real))?[.modificationDate] as? Date
    }

    /// Finds out, once for each `grok` and again when the file changes,
    /// whether it is a Grok Build this app can talk to. Until that is
    /// known it is taken to be one. One named for a test is not tried.
    private func tryGrok(at path: String) {
        if ProcessInfo.processInfo.environment["GROK_DESK_GROK"] == path { return }
        let stamp = Self.stamp(of: path)
        if let verdict = grokVerdicts[path], verdict.stamp == stamp { return }
        guard grokBeingTried.insert(path).inserted else { return }
        Task.detached(priority: .userInitiated) {
            let answer = GrokBinary.speaksToApps(path)
            await MainActor.run {
                self.grokBeingTried.remove(path)
                // No answer in time says nothing against it. It is tried
                // again the next time anyone looks, and taken as good till then.
                guard let speaks = answer else { return }
                self.grokVerdicts[path] = (stamp, speaks)
                guard !speaks else { return }
                // Passed over from now on: another may be found, or none.
                // If it was the one chosen in Settings, that choice is undone.
                if self.preferences.grokPath == path { self.updatePreferences { $0.grokPath = "" } }
                self.checkSetup()
                self.setupProblem = "\(Self.abbreviated(path)) is not a Grok Build this app can talk to, so it was passed over."
                self.writeLog()
            }
        }
    }

    /// Takes a list of Grok's models as the one the pickers offer, and
    /// works out what a new session starts with: the model set as the
    /// default in Grok's configuration, else the one Grok says it would use
    /// (`current`), else a guess that the first answer from Grok corrects.
    private func takeCatalog(_ listed: [DeskModel], current: String) {
        guard !listed.isEmpty else { return }
        models = listed
        let configured = SessionControls.defaultModel(in: home) ?? ""
        guard let first = models.first(where: { $0.id == configured })
            ?? models.first(where: { $0.id == current })
            ?? models.first(where: { $0.id == "grok-4.7" })
            ?? models.first else { return }
        var controls = applying(first, to: Controls(), keepEffort: false)
        // Show the effort Grok will really use, from its own configuration.
        if let effort = SessionControls.defaultEffort(in: home), first.efforts.contains(where: { $0.id == effort }) {
            controls.effort = effort
        }
        defaultControls = controls
        draftControls = preferredControls()
    }

    /// On a Mac where Grok had never run when the app was opened there was
    /// no list of models to read. Grok says what it has whenever a
    /// connection to it is opened, and the first one fills the pickers.
    private func learnModels(from answer: [String: Any]) {
        guard models.isEmpty else { return }
        let said = SessionControls.catalog(fromInitialize: answer)
        takeCatalog(said.models, current: said.current)
    }

    /// When the saved sign-in was last written, or nil when there is none.
    private var signInStamp: Date? {
        let path = home.appendingPathComponent("auth.json").path
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// Grok has made or opened a session, so it is signed in, however.
    private func noteSignInAccepted() {
        let stamp = signInStamp
        guard refusedSignIn != nil || !signedIn || acceptedSignIn.map({ $0 != stamp }) ?? true else { return }
        refusedSignIn = nil
        acceptedSignIn = .some(stamp)
        checkSetup()
    }

    /// Grok has said it will not go on until somebody signs in. `client`
    /// is the process that said so.
    private func noteSignInNeeded(saidBy client: ACPClient?) {
        let stamp = signInStamp
        // Said by a process that was started before the sign-in now saved
        // was written. What it turned down was the one before, or none: a
        // sign-in made since (here, or in Terminal) is not to be marked as
        // refused on its word. Looking again says where things stand.
        if let stamp, let started = client?.startedAt, stamp > started {
            checkSetup()
            return
        }
        acceptedSignIn = nil
        refusedSignIn = .some(stamp)
        if signedIn { signedIn = false }
        // Whatever was last read of the account's usage is no longer known to be anyone's.
        usage = nil
        usageUnavailable = true
    }

    // MARK: Setting up

    /// True when Grok has turned down a sign-in it had saved, as against
    /// nobody ever having signed in.
    var signInRefused: Bool {
        // Only where there was a saved sign-in to turn down. With none,
        // Grok says the same words to somebody who has never signed in.
        if let refused = refusedSignIn, refused != nil { return true }
        return false
    }

    /// Lets the `grok` to run be pointed out, for one that is not where it is looked for.
    func locateGrok() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = "Use This"
        panel.message = "Choose the grok command-line tool."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in self?.useGrok(at: url.path) }
        }
    }

    /// Takes the `grok` at a path as the one to run. An empty path goes back to looking for it.
    func useGrok(at path: String) {
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isFolder)
        guard path.isEmpty || (exists && !isFolder.boolValue && FileManager.default.isExecutableFile(atPath: path)) else {
            setupProblem = "\(Self.abbreviated(path)) is not a program that can be run, so it was not taken."
            return
        }
        setupProblem = nil
        // Tried afresh: it may have been passed over before, and replaced since.
        grokVerdicts[path] = nil
        updatePreferences { $0.grokPath = path }
        checkSetup()
    }

    private static func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    func copyInstallCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(GrokBinary.installCommand, forType: .string)
    }

    func openTerminal() {
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.openApplication(at: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    func openInstallGuide() {
        if let url = URL(string: GrokBinary.installGuide) { open(url) }
    }

    private func open(_ url: URL) {
        #if DEBUG
        if DebugFlags.keepsBrowserShut { return }
        #endif
        NSWorkspace.shared.open(url)
    }

    /// Signs in to Grok from here: Grok is asked to begin, says which page
    /// to open, and answers when the person has finished there. Its saved
    /// sign-in is then the one every session uses, in this app and in
    /// Terminal alike.
    func signIn() {
        if case .waiting(let address)? = signInProgress {
            open(address)
            return
        }
        guard signInTask == nil else { return }
        let client = ACPClient()
        signInClient = client
        signInProgress = .starting
        let home = home
        signInTask = Task { [weak self] in
            var failure: String?
            do {
                guard let grok = try self?.grokToRun() else { throw CancellationError() }
                try client.start(ACPCommand.grokAgentStdio(grokHome: home, exactly: grok))
                try await client.initialize()
                guard let method = client.offeredSignIn.first(where: { $0.id == "grok.com" }) ?? client.offeredSignIn.first else {
                    throw SignInUnavailable()
                }
                // Asked, and not waited on here: the answer comes when the
                // person has finished in their browser, however long that is.
                let outcome = SignInOutcome()
                Task { @MainActor in
                    do {
                        try await client.signIn(with: method)
                        outcome.result = .success(())
                    } catch {
                        outcome.result = .failure(error)
                    }
                }
                // The page to sign in on is ready a moment after asking.
                var address: URL?
                let patience = Date().addingTimeInterval(30)
                while outcome.result == nil, address == nil, Date() < patience, !Task.isCancelled {
                    address = try? await client.signInAddress()
                    if address == nil { try? await Task.sleep(nanoseconds: 250_000_000) }
                }
                if let address, outcome.result == nil, !Task.isCancelled, let self, self.signInClient === client {
                    self.signInProgress = .waiting(address)
                    self.open(address)
                } else if outcome.result == nil, !Task.isCancelled {
                    throw SignInUnavailable()
                }
                // Over when Grok says so, or when its saved sign-in is there
                // to be read, whichever is seen first.
                while outcome.result == nil, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard let self else { break }
                    if UsageService.isSignedIn(grokHome: self.home), self.refusedSignIn.map({ $0 != self.signInStamp }) ?? true {
                        outcome.result = .success(())
                    }
                }
                if case .failure(let error)? = outcome.result { throw error }
            } catch {
                if let self, !Task.isCancelled { failure = self.describeSignIn(error, client: client) }
            }
            client.stop()
            guard let self, self.signInClient === client else { return }
            self.signInClient = nil
            self.signInTask = nil
            if Task.isCancelled {
                self.signInProgress = nil
                return
            }
            // Grok said yes, or a new sign-in has been saved: whatever was
            // refused before, it was not this.
            if failure == nil {
                self.refusedSignIn = nil
                // Its word is taken for it, whatever it keeps the sign-in in.
                self.acceptedSignIn = .some(self.signInStamp)
            }
            self.checkSetup()
            if let failure, !self.signedIn {
                self.signInProgress = .failed(failure)
            } else {
                self.signInProgress = nil
                // What was said about not being signed in no longer holds.
                for (key, status) in self.statuses where status == Self.signInAdvice { self.statuses[key] = nil }
            }
            self.writeLog()
        }
    }

    /// Calls off a sign-in that is under way.
    func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        signInProgress = nil
        guard let client = signInClient else { return }
        signInClient = nil
        signInsLeaving.append(client)
        Task {
            // Told first, so that the page already open stops being of any use.
            try? await client.cancelSignIn()
            await client.stopAndWait()
            self.signInsLeaving.removeAll { $0 === client }
        }
    }

    private func describeSignIn(_ error: Error, client: ACPClient) -> String {
        if error is SignInUnavailable {
            return "This Grok Build did not offer a way to sign in from here. Run `grok login` in Terminal instead."
        }
        if case .signInNeeded? = error as? ACPError {
            return "Grok did not finish signing in. Try again, or run `grok login` in Terminal."
        }
        return "Signing in did not finish: \(describe(error, client: client)) You can also run `grok login` in Terminal."
    }

    /// The sign-in under way in a word, and the page it is waiting on. For the test log.
    var signInState: String {
        switch signInProgress {
        case nil: return ""
        case .starting?: return "starting"
        case .waiting(let address)?: return "waiting \(address.host ?? "")\(address.path)"
        case .failed(let why)?: return "failed: \(why)"
        }
    }

    /// What a message that could not go for want of a sign-in is told.
    static let signInAdvice = "Grok is not signed in. Sign in, then send again."

    private func refreshUsage() {
        Task {
            guard let next = await UsageService.load(grokHome: home) else { return }
            usage = next
            usageUnavailable = false
        }
    }

    /// Reads a session's history in the background and shows it when it is ready.
    private func loadTranscript(of sessionID: String) {
        guard workspace.transcripts[sessionID] == nil, !loadingSessionIDs.contains(sessionID),
              let project = workspace.projects.first(where: { $0.sessions.contains { $0.id == sessionID } }),
              let session = project.sessions.first(where: { $0.id == sessionID }) else {
            return
        }
        loadingSessionIDs.insert(sessionID)
        let home = home
        let copy = Self.copy(session, in: project)
        let revision = historyRevision[sessionID] ?? 0
        Task.detached(priority: .userInitiated) {
            let look = SessionStore.history(grokHome: home, session: session, in: project)
            #if DEBUG
            DebugFlags.hold(DebugFlags.historyDelay)
            #endif
            await MainActor.run {
                self.loadingSessionIDs.remove(sessionID)
                // While it was read the session may have been moved to the
                // Trash, or its id may have come to stand for another copy of
                // it kept somewhere else. What was read is then not this
                // session's, and the one that is listed now is read instead.
                guard self.copy(of: sessionID) == copy, (self.historyRevision[sessionID] ?? 0) == revision else {
                    if self.workspace.selectedSessionID == sessionID { self.loadTranscript(of: sessionID) }
                    self.writeLog()
                    return
                }
                if self.workspace.transcripts[sessionID] == nil {
                    switch look {
                    case .read(let transcript, let stamp):
                        self.workspace.transcripts[sessionID] = transcript
                        self.transcriptStamps[sessionID] = stamp
                        self.suspect.remove(sessionID)
                    case .missing:
                        self.workspace.transcripts[sessionID] = Transcript()
                        self.transcriptStamps[sessionID] = nil
                    case .unreadable:
                        // Not an empty conversation: one that cannot be seen.
                        self.workspace.transcripts[sessionID] = Transcript()
                        self.suspect.insert(sessionID)
                        self.statuses[sessionID] = Self.unreadableHistory
                    }
                }
                self.writeLog()
            }
        }
    }

    /// Nothing is being done to the session here: no turn, no cut, no reading.
    private func isResting(_ sessionID: String) -> Bool {
        !isBusy(sessionID) && !rewinding.contains(sessionID) && !loadingSessionIDs.contains(sessionID)
    }

    private func touchHistory(_ sessionID: String) {
        historyRevision[sessionID, default: 0] += 1
    }

    /// How a session's history on disk stands against what is on screen.
    private enum DiskState {
        /// As it was left, or with only Grok's own afterthoughts added.
        case same
        /// Added to or cut by something other than this app: a turn run in
        /// Grok's own terminal, or a rewind there. What it holds now, and how
        /// far it was read.
        case changed(Transcript, FileStamp)
        /// It could not be read, so what Grok holds is not known.
        case unreadable
    }

    static let unreadableHistory = "This conversation could not be read from Grok's record just now, so nothing can be sent or changed in it. It is read again each time you come back to it."

    /// Looks at a session's history file.
    ///
    /// The file is only ever taken as read up to a point this app has looked
    /// at: the end of the last whole line of a full read, or of what was
    /// added since. From there only what was added is read. Every turn starts
    /// with the user's message and every rewind writes a marker, so anything
    /// done elsewhere shows as one of those, and then the whole history is
    /// read and replaces what is on screen. What Grok adds on its own after a
    /// turn (the turn's end, a title, the tail of an answer) is neither, and
    /// is passed over. This app's own turns and cuts are passed over as they
    /// happen, by `absorbOwnWriting`, which waits for all of what they
    /// write. A turn Grok starts itself in this app's process is known here
    /// by its id, and passed over too.
    private func lookAtDisk(_ sessionID: String) async -> DiskState {
        guard let project = workspace.project(of: sessionID),
              let session = project.sessions.first(where: { $0.id == sessionID }) else { return .same }
        let file = SessionStore.historyFile(grokHome: home, session: session, in: project)
        let known = transcriptStamps[sessionID]
        let doubted = suspect.contains(sessionID)
        let now = FileStamp(of: file)
        if !doubted {
            // Never had a file and still has none: a session made here whose
            // agent keeps no history, or one not yet written to.
            if known == nil, now == nil { return .same }
            if let known, known == now { return .same }
        }
        let revision = historyRevision[sessionID] ?? 0
        if !doubted, let known {
            var growth = await Task.detached(priority: .userInitiated) {
                SessionStore.growth(of: file, since: known.size)
            }.value
            // Anything done here while the file was being read is newer than what was read.
            guard (historyRevision[sessionID] ?? 0) == revision else { return .same }
            // Nothing asked and nothing cut; or only turns this app's agent
            // ran, which Grok starts on its own too (a `/loop`, a background
            // agent reporting back) while nothing is being asked here.
            var looks = 0
            settling: while true {
                var own = OwnWriting(prompts: ledger.ids(in: sessionID))
                let running = agents[sessionID].map { $0.client.isRunning && $0.gate.get() } ?? false
                switch own.judge(growth) {
                case .own:
                    transcriptStamps[sessionID] = FileStamp(size: growth.end, modified: now?.modified ?? Date())
                    return .same
                case .pending(let place):
                    // Grok has begun a turn of its own and nothing in the
                    // file says yet in which process. The file will: the
                    // turn's records carry its id, and this app's agent has
                    // said the ids of its own. So the file is looked at
                    // again, for up to twenty seconds. While this app's
                    // agent is itself in a turn of its own, the question is
                    // left open, from where the note begins: nothing is
                    // sent or cut during such a turn, and the file is
                    // looked at again when it ends.
                    if running, agents[sessionID]?.ownTurn != nil {
                        transcriptStamps[sessionID] = FileStamp(size: place, modified: now?.modified ?? Date())
                        return .same
                    }
                    if !running || looks >= 80 { break settling }
                case .foreign:
                    // A turn of Grok's own can reach the file a moment
                    // before the agent's word of it has been taken in here.
                    // With an agent of this app's running, look once more
                    // before deciding that somebody else was at the session.
                    if !running || looks >= 1 { break settling }
                }
                looks += 1
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard (historyRevision[sessionID] ?? 0) == revision else { return .same }
                growth = await Task.detached(priority: .userInitiated) {
                    SessionStore.growth(of: file, since: known.size)
                }.value
                guard (historyRevision[sessionID] ?? 0) == revision else { return .same }
            }
        }
        let full = await Task.detached(priority: .userInitiated) { SessionStore.history(at: file) }.value
        guard (historyRevision[sessionID] ?? 0) == revision else { return .same }
        switch full {
        case .read(let transcript, let stamp):
            return .changed(transcript, stamp)
        case .missing, .unreadable:
            // It was there and is gone, or it is there and cannot be read.
            return .unreadable
        }
    }

    /// What came of looking for this app's own writing in a history file.
    private enum Absorbed {
        /// What was looked for is accounted for, and nothing else is there.
        case seen
        /// A cut Grok said it made is not in the file.
        case cutMissing
        /// Something else wrote to the file meanwhile. The session is in doubt.
        case foreign
    }

    /// Moves the point the history file has been read up to past what this
    /// app's own turn or cut has just written, after looking at what that
    /// was. `turn` is the answer to a turn Grok answered; `question` is the
    /// message that began it; `cut` is the message a cut was made at;
    /// `agent` is the process that did it.
    ///
    /// A turn in the file is this app's own when its id is one this app's
    /// agent has said (`ledger`): the id of a turn it asked for, or of
    /// one Grok started itself in that process. Nothing is inferred from
    /// the words of a message or from having sent one, so after a turn that
    /// failed, whose id was never learned, a question found in the file is
    /// not claimed. Anything not accounted for was put there by something
    /// else, or may have been, and the conversation on screen is then no
    /// longer known to be the one Grok holds: it is read again from disk.
    ///
    /// Grok records a command it handled itself, and the marker of a cut, a
    /// moment after it answers (about 0.06 s, measured). They are waited
    /// for here, while the process that is to write them is still running,
    /// so nothing is left to be accounted for later. A cut whose marker
    /// does not come was not kept, whatever Grok answered: its process was
    /// ended, or died, before it wrote it down.
    private func absorbOwnWriting(
        _ sessionID: String, turn: PromptResult?, question: OwnWriting.Asked? = nil, cut: Int? = nil,
        agent: AgentLink?
    ) async -> Absorbed {
        // The id of the turn Grok has just answered is one of this app's.
        if let id = turn?.promptID, !id.isEmpty { ledger.note(id, in: sessionID) }
        guard !suspect.contains(sessionID), let project = workspace.project(of: sessionID),
              let session = project.sessions.first(where: { $0.id == sessionID }) else { return .seen }
        let file = SessionStore.historyFile(grokHome: home, session: session, in: project)
        guard FileManager.default.fileExists(atPath: file.path) else {
            // Never had a history: an agent that keeps none has nothing to
            // be checked against. Had one, and it is gone: what Grok holds
            // is not known, and nothing is taken as written.
            guard transcriptStamps[sessionID] != nil else { return .seen }
            doubt(sessionID)
            return .foreign
        }
        let from = transcriptStamps[sessionID]?.size ?? 0
        // What has to be in the file now: the turn that was answered, by
        // its id (or, from an agent that gives none, by what was sent), and
        // the cut that was made.
        var awaited: Set<String> = []
        var questions: [OwnWriting.Asked] = []
        if let turn {
            if !turn.promptID.isEmpty {
                awaited = [turn.promptID]
            } else if let question {
                questions = [question]
            }
        }
        // A second for a turn, which is there at once unless it was one
        // Grok handled itself; three for a cut, which has to be there.
        let limit = cut == nil ? 20 : 60
        var looks = 0
        var growth: HistoryGrowth
        var left: OwnWriting
        var verdict: OwnWriting.Verdict
        repeat {
            if looks > 0 { try? await Task.sleep(nanoseconds: 50_000_000) }
            growth = await Task.detached(priority: .userInitiated) { SessionStore.growth(of: file, since: from) }.value
            // Ids the agent has said in the meantime count too.
            left = OwnWriting(
                prompts: ledger.ids(in: sessionID), awaited: awaited, questions: questions,
                rewinds: cut.map { [$0] } ?? []
            )
            verdict = left.judge(growth)
            looks += 1
        } while verdict != .foreign && !left.isEmpty && looks <= limit && agent?.client.isRunning == true
        var read = growth.end
        var waits = 0
        while case .pending(let place) = verdict {
            // Grok has gone straight on to a turn of its own, or somebody
            // else's Grok has begun one. The file will say which, when the
            // turn's records reach it under their id; so it is looked at
            // again, as in `lookAtDisk`.
            let link = agent ?? agents[sessionID]
            let running = link.map { $0.client.isRunning && $0.gate.get() } ?? false
            if running, link?.ownTurn != nil {
                read = place
                break
            }
            guard running, waits < 80 else {
                verdict = .foreign
                break
            }
            waits += 1
            try? await Task.sleep(nanoseconds: 250_000_000)
            growth = await Task.detached(priority: .userInitiated) { SessionStore.growth(of: file, since: from) }.value
            left = OwnWriting(
                prompts: ledger.ids(in: sessionID), awaited: awaited, questions: questions,
                rewinds: cut.map { [$0] } ?? []
            )
            verdict = left.judge(growth)
            read = growth.end
        }
        if verdict == .foreign {
            doubt(sessionID)
            return .foreign
        }
        if !left.rewinds.isEmpty { return .cutMissing }
        transcriptStamps[sessionID] = FileStamp(size: read, modified: FileStamp(of: file)?.modified ?? Date())
        return .seen
    }

    /// Shows a session as it is on disk and lets go of the process that still
    /// holds it as it was. The next message starts from what is on disk.
    private func replaceHistory(of sessionID: String, with transcript: Transcript, readTo stamp: FileStamp) {
        touchHistory(sessionID)
        workspace.transcripts[sessionID] = transcript
        transcriptStamps[sessionID] = stamp
        suspect.remove(sessionID)
        if statuses[sessionID] == Self.unreadableHistory { statuses[sessionID] = nil }
        retireAgent(of: sessionID)
        if editTarget?.sessionID == sessionID { editTarget = nil }
        #if DEBUG
        diskReplacements += 1
        #endif
    }

    /// The conversation on screen can no longer be vouched for. The process
    /// that holds it is let go of, and nothing is sent or cut until the
    /// history has been read again.
    private func doubt(_ sessionID: String) {
        suspect.insert(sessionID)
        retireAgent(of: sessionID)
        if editTarget?.sessionID == sessionID { editTarget = nil }
    }

    private func retireAgent(of sessionID: String) {
        guard let agent = agents[sessionID] else { return }
        agent.gate.set(false)
        agent.client.stop()
        agents[sessionID] = nil
        launchedModes[sessionID] = nil
        clearPermissions(for: sessionID)
        ownTurnOver(sessionID, agent: agent, reason: nil)
    }

    /// Reads a session again when its history on disk is no longer what was
    /// last seen. Left alone while something is being done to it here, which
    /// is newer than the file; and what is read is only used if nothing was
    /// done here while it was being read.
    private func refreshIfChanged(_ sessionID: String) {
        guard workspace.transcripts[sessionID] != nil, isResting(sessionID), !refreshing.contains(sessionID) else { return }
        refreshing.insert(sessionID)
        Task {
            let state = await self.lookAtDisk(sessionID)
            self.refreshing.remove(sessionID)
            guard self.isResting(sessionID), self.workspace.session(id: sessionID) != nil else { return }
            switch state {
            case .same:
                break
            case .changed(let transcript, let stamp):
                self.replaceHistory(of: sessionID, with: transcript, readTo: stamp)
            case .unreadable:
                // Its folder cannot be looked at just now. The reading of
                // the list finds the same, and keeps what is held for the
                // session until it can be seen again; which of the two
                // readings came back first must not decide whether what is
                // on screen (a message Grok never recorded, perhaps) is
                // thrown over.
                if let project = self.workspace.project(of: sessionID),
                   let session = project.sessions.first(where: { $0.id == sessionID }),
                   SessionStore.isOutOfSight(SessionStore.historyFile(grokHome: self.home, session: session, in: project)
                       .deletingLastPathComponent()) {
                    break
                }
                self.doubt(sessionID)
                self.statuses[sessionID] = Self.unreadableHistory
            }
        }
    }

    /// Looks for sessions started, continued or renamed outside this app and
    /// takes the list from disk again when it has changed. The looking is done
    /// off the main thread; nothing happens when the list is the same, or while
    /// a session here is starting or working, whose files may be half written.
    private func refreshSessionList() {
        guard !checkingSessionList, busySessions.isEmpty, startingProjects.isEmpty, rewinding.isEmpty else { return }
        checkingSessionList = true
        let revision = listRevision
        let home = home
        let helpers = preferences.showsHelperSessions
        let known = SessionStore.signature(of: workspace.projects)
        Task.detached(priority: .utility) {
            let found = SessionStore.projects(in: home, includeHelpers: helpers)
            let signature = SessionStore.signature(of: found)
            #if DEBUG
            DebugFlags.hold(DebugFlags.listDelay)
            #endif
            await MainActor.run {
                self.checkingSessionList = false
                // A session moved to the Trash or made here while the disk was
                // being read is not in what was read, or still is.
                guard revision == self.listRevision, signature != known, self.busySessions.isEmpty,
                      self.startingProjects.isEmpty, self.rewinding.isEmpty else { return }
                self.reloadSessions(found: found)
            }
        }
    }

    func isLoading(_ sessionID: String?) -> Bool {
        sessionID.map(loadingSessionIDs.contains) ?? false
    }

    private func scheduleSnapshot() {
        guard let path = ProcessInfo.processInfo.environment["GROK_DESK_SHOT"], !path.isEmpty else { return }
        if let prompt = ProcessInfo.processInfo.environment["GROK_DESK_PROMPT"],
           !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft = prompt
            DispatchQueue.main.async {
                self.send()
            }
            waitForPermissionThenSnapshot(path: path, attempts: 140)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            self.writeWindowSnapshot(to: path)
        }
    }

    /// The permission bar is the thing under test when a prompt is injected.
    /// Capture after it is on screen, and do not answer it.
    private func waitForPermissionThenSnapshot(path: String, attempts: Int) {
        if !permissions.isEmpty || attempts <= 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                self.writeWindowSnapshot(to: path)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            self.waitForPermissionThenSnapshot(path: path, attempts: attempts - 1)
        }
    }

    func writeWindowSnapshot(to path: String) {
        let window = NSApp.windows.first { ($0.contentView?.bounds.width ?? 0) > 200 && $0.sheetParent == nil }
            ?? NSApp.windows.first
        if let sheet = window?.attachedSheet {
            writeSnapshot(of: sheet, to: path + ".sheet.png")
        }
        if let window { writeSnapshot(of: window, to: path) }
    }

    private func writeSnapshot(of window: NSWindow, to path: String) {
        // The frame view holds the content and the window controls.
        guard let view = window.contentView?.superview ?? window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 200, bounds.height > 200 else { return }
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width * window.backingScaleFactor),
            pixelsHigh: Int(bounds.height * window.backingScaleFactor),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return }
        rep.size = bounds.size
        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = context
            let cg = context.cgContext
            if let layer = view.layer {
                cg.saveGState()
                if view.isFlipped {
                    cg.translateBy(x: 0, y: bounds.height)
                    cg.scaleBy(x: 1, y: -1)
                }
                layer.render(in: cg)
                cg.restoreGState()
            } else {
                view.cacheDisplay(in: bounds, to: rep)
            }
        } else {
            view.cacheDisplay(in: bounds, to: rep)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }

    func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Project"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self else { return }
                self.pin(url.path)
                self.startDraft(in: url.path)
                self.writeLog()
            }
        }
    }

    func toggleSidebar() {
        preferences = preferences.togglingSidebar()
        preferences.save(grokHome: home)
    }

    /// Dragging calls this on every move; only the final width is written to disk.
    func setSidebarWidth(_ value: Double, persist: Bool = true) {
        preferences = preferences.settingWidth(value)
        if persist { preferences.save(grokHome: home) }
    }

    func toggleProject(_ directory: String) {
        preferences = preferences.togglingCollapsed(directory)
        preferences.save(grokHome: home)
    }

    func setFontSize(_ value: Double) {
        preferences = preferences.settingFontSize(value)
        preferences.save(grokHome: home)
    }

    func setProseFont(_ font: ProseFont) {
        preferences = preferences.settingProseFont(font)
        preferences.save(grokHome: home)
    }

    func setColorMode(_ mode: ColorMode) {
        preferences = preferences.settingColorMode(mode)
        preferences.save(grokHome: home)
        applyAppearance()
    }

    /// Projects as the sidebar lists them: named as shown, without archived or
    /// pinned sessions (those have their own sections), narrowed by the search.
    var visibleProjects: [Project] {
        let listed = workspace.projects.compactMap { project -> Project? in
            let sessions = project.sessions
                .filter { !workspace.isArchived($0.id) && !workspace.isPinned($0.id) }
                .map(named)
            // A project whose sessions are all pinned or archived stays only if it was added by hand.
            guard !sessions.isEmpty || project.sessions.isEmpty
                || workspace.pinnedDirectories.contains(project.directory) else { return nil }
            return Project(directory: project.directory, encodedName: project.encodedName, sessions: sessions)
        }
        return DeskPreferences.filter(listed, query: searchQuery)
    }

    var pinnedSessions: [SessionInfo] {
        let all = workspace.projects.flatMap(\.sessions)
        let pinned = workspace.pinnedSessionIDs.compactMap { id in all.first { $0.id == id } }
            .filter { !workspace.isArchived($0.id) }
            .map(named)
        return matching(pinned)
    }

    var archivedSessions: [SessionInfo] {
        let all = workspace.projects.flatMap(\.sessions)
        return matching(workspace.archivedSessionIDs.compactMap { id in all.first { $0.id == id } }.map(named))
    }

    private func named(_ session: SessionInfo) -> SessionInfo {
        var copy = session
        copy.title = workspace.title(of: session)
        return copy
    }

    private func matching(_ sessions: [SessionInfo]) -> [SessionInfo] {
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return sessions }
        return sessions.filter { $0.title.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// Every session in the order the sidebar shows them, for stepping through.
    var sessionsInOrder: [SessionInfo] {
        pinnedSessions + visibleProjects
            .filter { !preferences.isCollapsed($0.directory) }
            .flatMap(\.sessions)
    }

    var selectedTitle: String {
        selectedSession.map(workspace.title(of:)) ?? "New session"
    }

    func reorder(sessionID: String, before: String?) {
        let updated = DeskStore.reordered(workspace, sessionID: sessionID, before: before)
        guard updated.sessionOrder != workspace.sessionOrder else { return }
        workspace = updated
        persist()
    }

    func moveSession(_ sessionID: String, direction: Int) {
        guard let project = workspace.projects.first(where: { $0.sessions.contains { $0.id == sessionID } }),
              let index = project.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        if direction < 0 {
            guard index > 0 else { return }
            reorder(sessionID: sessionID, before: project.sessions[index - 1].id)
            return
        }
        guard index < project.sessions.count - 1 else { return }
        let afterNext = index + 2
        let before = afterNext < project.sessions.count ? project.sessions[afterNext].id : nil
        reorder(sessionID: sessionID, before: before)
    }

    func select(sessionID: String) {
        guard workspace.session(id: sessionID) != nil else { return }
        if !workspace.openSessionIDs.contains(sessionID) {
            workspace.openSessionIDs.append(sessionID)
        }
        workspace.selectedSessionID = sessionID
        unread.remove(sessionID)
        findIndex = 0
        loadTranscript(of: sessionID)
        refreshIfChanged(sessionID)
        persist()
        writeLog()
    }

    // MARK: Sending

    func send() {
        let key = composerKey
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments[key] ?? []
        guard !text.isEmpty || !files.isEmpty else { return }
        // A file given to this message is still being read. Sent now, the
        // message would go without it, and the file would turn up in the
        // next one.
        guard readingAttachments[key] == nil else { return }
        guard let project = currentProject else {
            statuses[key] = "Add a project first."
            return
        }
        // Grok refuses to run in a folder that is gone, and only after it has
        // made a session for it. Look first, with a fresh check, and keep the words.
        if let target = targetFolder, MissingFolder.isMissing(target.path) {
            missingFolders.insert(target.path)
            return
        }
        if let sessionID = workspace.selectedSessionID, let session = workspace.session(id: sessionID) {
            guard !loadingSessionIDs.contains(sessionID), !rewinding.contains(sessionID) else { return }
            draft = ""
            attachments[key] = nil
            if isBusy(sessionID) {
                // Grok is mid-turn, one asked for here or one it began
                // itself. Hold the message and send it when the turn ends.
                queued[sessionID, default: []].append(QueuedMessage(text: text, attachments: files))
                return
            }
            deliver(text, files, to: session)
        } else {
            guard !startingProjects.contains(project.directory) else { return }
            draft = ""
            attachments[key] = nil
            statuses[key] = nil
            startingProjects.insert(project.directory)
            Task { await self.start(text, files, in: project) }
        }
    }

    // MARK: Editing a sent message

    /// A message can be edited when Grok has numbered it and the session is at rest.
    func canEdit(_ entry: TimelineEntry, in sessionID: String) -> Bool {
        entry.kind == .user && entry.promptIndex != nil && !isBusy(sessionID) && !rewinding.contains(sessionID)
    }

    /// Asks before cutting the conversation, because what comes after the message is lost.
    func askToEdit(_ entry: TimelineEntry) {
        guard let sessionID = workspace.selectedSessionID, canEdit(entry, in: sessionID),
              let index = entry.promptIndex else { return }
        editTarget = EditTarget(
            sessionID: sessionID,
            entryID: entry.id,
            promptIndex: index,
            text: entry.text,
            hadAttachments: !entry.attachments.isEmpty
        )
    }

    /// Takes the conversation back to just before the message and puts its words in the box.
    func edit(_ target: EditTarget) {
        editTarget = nil
        let sessionID = target.sessionID
        guard !isBusy(sessionID), !rewinding.contains(sessionID),
              let session = workspace.session(id: sessionID) else { return }
        statuses[sessionID] = nil
        notices[sessionID] = nil
        rewinding.insert(sessionID)
        touchHistory(sessionID)
        Task { await self.rewind(target, session: session) }
    }

    private func rewind(_ target: EditTarget, session: SessionInfo) async {
        let sessionID = session.id
        var agent = agents[sessionID]
        // Whether Grok has been asked to cut, and whether what came of that is known.
        var asked = false
        var answered = false
        // The words of the message, as Grok has them when it says.
        var words = target.text
        do {
            // Grok's terminal may have been at this session since it was read
            // here. A cut made on what is on screen would then drop messages
            // nobody has seen here.
            switch await lookAtDisk(sessionID) {
            case .same:
                break
            case .changed(let transcript, let stamp):
                replaceHistory(of: sessionID, with: transcript, readTo: stamp)
                agent = nil
                throw HistoryMoved()
            case .unreadable:
                doubt(sessionID)
                agent = nil
                throw HistoryUnreadable()
            }
            if suspect.contains(sessionID) { throw HistoryUnreadable() }
            if stopRequested.contains(sessionID) { throw CancellationError() }
            let link = try await readyAgent(for: session) { agent = $0 }
            agent = link
            if stopRequested.contains(sessionID) { throw CancellationError() }
            // And Grok's own list of messages must still be the list on screen,
            // or the number being cut at may not be the message chosen.
            let points = try await link.client.rewindPoints(sessionID: sessionID)
            if stopRequested.contains(sessionID) { throw CancellationError() }
            guard RewindCheck.agrees(
                points: points, with: workspace.transcripts[sessionID]?.entries ?? [], from: target.promptIndex
            ) else { throw HistoryMoved() }
            // Grok may have begun a turn of its own while this was being
            // made ready. A cut is not made under it.
            if runsOwnTurn(sessionID) { throw OwnTurnRunning() }
            asked = true
            let result = try await link.client.rewind(
                sessionID: sessionID, promptIndex: target.promptIndex, timeout: rewindTimeout
            )
            answered = true
            guard result.success else {
                throw ACPError.remote(result.failure.isEmpty
                    ? "Grok could not go back to that message."
                    : "Grok could not go back to that message: \(result.failure)")
            }
            if !result.promptText.isEmpty { words = result.promptText }
            // Grok says the cut is made. It is taken as made once its marker
            // is in the history, which Grok writes a moment after answering:
            // a process ended or lost in that moment keeps nothing of the
            // cut, and the next one would load the conversation whole.
            switch await absorbOwnWriting(sessionID, turn: nil, cut: target.promptIndex, agent: link) {
            case .seen:
                touchHistory(sessionID)
                workspace.transcripts[sessionID]?.rewind(toPrompt: target.promptIndex)
                offerForEditing(target, text: words)
            case .cutMissing, .foreign:
                // What became of it is read from disk, below.
                answered = false
                throw CutUnconfirmed()
            }
        } catch {
            // A stop the reader asked for is not a failure to report.
            let stopped = stopRequested.contains(sessionID)
            // Grok saying no, in so many words, settles it: nothing was cut.
            if case .remote? = error as? ACPError { answered = true }
            if error is HistoryUnreadable {
                statuses[sessionID] = Self.unreadableHistory
            } else if error is HistoryMoved {
                var read = true
                if agent != nil { read = await reconcile(sessionID, agent) }
                statuses[sessionID] = read
                    ? "This conversation is no longer as Grok has it, so nothing was cut. It has been read again from Grok's record. Choose the message again if you still want to edit it."
                    : Self.unreadableHistory
            } else if asked, !answered {
                // The cut was asked for and never answered: it timed out, the
                // answer could not be read, the process went, or Stop ended
                // it. Whether it was made is not known, and a process still
                // running could make it later. So the process is ended, and
                // waited for, and the truth is read from disk.
                if await reconcile(sessionID, agent) {
                    let cut = workspace.transcripts[sessionID].map { transcript in
                        !transcript.entries.contains { $0.kind == .user && $0.promptIndex == target.promptIndex }
                    } ?? false
                    if cut {
                        offerForEditing(target, text: words)
                    } else if !stopped {
                        statuses[sessionID] = describe(error, client: agent?.client)
                            + " Nothing was cut: the conversation has been read again from Grok's record."
                    }
                } else {
                    // Not even that could be read. Nothing is claimed either way.
                    statuses[sessionID] = Self.unreadableHistory
                }
            } else if !stopped {
                statuses[sessionID] = describe(error, client: agent?.client)
            }
            forgetIfDead(agent)
        }
        stopRequested.remove(sessionID)
        rewinding.remove(sessionID)
    }

    /// The conversation has been cut at a message. Its words go in the box.
    private func offerForEditing(_ target: EditTarget, text: String) {
        let sessionID = target.sessionID
        composerDrafts[sessionID] = text
        restoredDraft = RestoredDraft(key: sessionID, text: text, replaces: true)
        if target.hadAttachments {
            notices[sessionID] = "The files sent with that message were not kept. Attach them again if you still need them."
        }
    }

    /// What Grok holds for a session is no longer known for certain. Its
    /// process is ended, and waited for, so that it cannot act late on
    /// anything it was sent; then the conversation is taken from disk. False
    /// when the history could not be read: the session is then left in doubt
    /// and nothing is concluded from it.
    private func reconcile(_ sessionID: String, _ agent: AgentLink?) async -> Bool {
        if let agent {
            agent.gate.set(false)
            if agents[sessionID] === agent {
                agents[sessionID] = nil
                launchedModes[sessionID] = nil
                ownTurnOver(sessionID, agent: agent, reason: nil)
            }
            clearPermissions(for: sessionID)
            await agent.client.stopAndWait()
        }
        guard let project = workspace.project(of: sessionID),
              let session = project.sessions.first(where: { $0.id == sessionID }) else { return false }
        let home = home
        let look = await Task.detached(priority: .userInitiated) {
            SessionStore.history(grokHome: home, session: session, in: project)
        }.value
        switch look {
        case .read(let transcript, let stamp):
            touchHistory(sessionID)
            workspace.transcripts[sessionID] = transcript
            transcriptStamps[sessionID] = stamp
            suspect.remove(sessionID)
                #if DEBUG
            diskReplacements += 1
            #endif
            return true
        case .missing:
            // Never had a history file: there is nothing truer than what is
            // on screen. Had one, and it is gone: what Grok holds is not known.
            guard transcriptStamps[sessionID] != nil else { return true }
            doubt(sessionID)
            return false
        case .unreadable:
            doubt(sessionID)
            return false
        }
    }

    /// Asks Grok what number it gave the message whose turn has just ended,
    /// so that it can be edited later. Grok does not say when the message goes
    /// out. This is asked before the session is free for anything else, while
    /// Grok's newest message can only be that one.
    private func number(_ entryID: String, in sessionID: String, agent: AgentLink) async {
        guard agent.client.isRunning else { return }
        let asking = Task { try? await agent.client.rewindPoints(sessionID: sessionID, timeout: 10) }
        numbering[sessionID] = asking
        let points = await asking.value
        numbering[sessionID] = nil
        guard let points else { return }
        workspace.transcripts[sessionID]?.number(entry: entryID, with: points)
    }

    /// The running agent for a session, started and loaded first if need be.
    /// `started` is handed a fresh process the moment it exists, so a failure
    /// on the way up can still be explained from what that process printed.
    private func readyAgent(for session: SessionInfo, started: (AgentLink) -> Void) async throws -> AgentLink {
        let sessionID = session.id
        let mode = workspace.sessionModes[sessionID] ?? ""
        // A different permission mode needs a fresh process: the mode is a launch flag.
        if let running = agents[sessionID], running.client.isRunning, launchedModes[sessionID] != mode {
            // Not under a turn Grok has begun itself, which would end with
            // the process. What is being made ready waits for that turn,
            // and the new mode takes effect after it.
            if runsOwnTurn(sessionID) { throw OwnTurnRunning() }
            // A setting on its way to it will get no answer now. That is
            // not a refusal, and not a failure worth reporting: what was
            // chosen stays chosen and is told to the process that takes
            // its place.
            running.dismissed = true
            configTasks[sessionID] = nil
            running.gate.set(false)
            running.client.stop()
            agents[sessionID] = nil
            ownTurnOver(sessionID, agent: running, reason: nil)
        }
        if let running = agents[sessionID], running.client.isRunning { return running }
        let fresh = AgentLink(sessionID: sessionID)
        #if DEBUG
        if let limit = DebugFlags.writeLimit { fresh.client.writeLimit = limit }
        #endif
        started(fresh)
        // Known from the first moment, so Stop can end a load that is under way
        // and nothing is left running if the start fails.
        startingAgents[sessionID] = fresh
        do {
            try fresh.client.start(ACPCommand.grokAgentStdio(grokHome: home, permissionMode: mode, exactly: try grokToRun()))
            wire(fresh)
            // Loading replays the history, which is already on screen.
            fresh.gate.set(false)
            let greeting = try await fresh.client.initialize()
            let options = try await fresh.client.loadSession(id: sessionID, cwd: session.directory)
            // Only now: a Grok nobody is signed in to names other models
            // than the account has, and it would have refused to load.
            learnModels(from: greeting)
            adopt(options, sessionID: sessionID)
            noteSignInAccepted()
        } catch {
            fresh.client.stop()
            if startingAgents[sessionID] === fresh { startingAgents[sessionID] = nil }
            throw error
        }
        if startingAgents[sessionID] === fresh { startingAgents[sessionID] = nil }
        agents[sessionID] = fresh
        launchedModes[sessionID] = mode
        return fresh
    }

    private func deliver(_ text: String, _ files: [PromptAttachment], to session: SessionInfo) {
        statuses[session.id] = nil
        notices[session.id] = nil
        busySessions.insert(session.id)
        touchHistory(session.id)
        Task { await self.resume(text, files, session: session) }
    }

    func removeQueued(_ id: UUID, from sessionID: String) {
        queued[sessionID]?.removeAll { $0.id == id }
        if queued[sessionID]?.isEmpty == true { queued[sessionID] = nil }
    }

    func removeHeld(_ id: UUID, from sessionID: String) {
        held[sessionID]?.removeAll { $0.id == id }
        if held[sessionID]?.isEmpty == true { held[sessionID] = nil }
    }

    /// Sends the held messages after all, oldest first, ahead of anything queued since.
    func sendHeld(in sessionID: String) {
        guard let session = workspace.session(id: sessionID), !rewinding.contains(sessionID),
              !missingFolders.contains(session.directory) else { return }
        let next = MessageQueue.release(
            held: held[sessionID] ?? [],
            queued: queued[sessionID] ?? [],
            idle: !isBusy(sessionID)
        )
        held[sessionID] = nil
        queued[sessionID] = next.queued.isEmpty ? nil : next.queued
        if let message = next.send { deliver(message.text, message.attachments, to: session) }
    }

    /// Takes one held message back into the message box to be changed.
    func editHeld(_ id: UUID, in sessionID: String) {
        guard let message = held[sessionID]?.first(where: { $0.id == id }) else { return }
        removeHeld(id, from: sessionID)
        restore(message.text, message.attachments, key: sessionID)
    }

    /// Sends a message in a session that already exists. The same session id
    /// is loaded and continued, so the conversation stays one session.
    private func resume(_ text: String, _ files: [PromptAttachment], session: SessionInfo) async {
        let sessionID = session.id
        var agent = agents[sessionID]
        // The message's entry in the conversation, once it is on screen.
        var shown: String?
        var outcome: PromptResult?
        // Grok answered the turn, however it ended.
        var answered = false
        do {
            // Continued in Grok's own terminal since it was read here: the
            // message was written for a conversation that has moved on.
            switch await lookAtDisk(sessionID) {
            case .same:
                break
            case .changed(let transcript, let stamp):
                replaceHistory(of: sessionID, with: transcript, readTo: stamp)
                agent = nil
                throw HistoryMoved()
            case .unreadable:
                doubt(sessionID)
                agent = nil
                throw HistoryUnreadable()
            }
            if suspect.contains(sessionID) { throw HistoryUnreadable() }
            if stopRequested.contains(sessionID) { throw CancellationError() }
            let link = try await readyAgent(for: session) { agent = $0 }
            agent = link
            // The model and effort chosen for the session go first, and the
            // message waits for every one of them: those already on their
            // way, those chosen while there was no agent to tell, and those
            // chosen while it waits. It is not answered under an old setting,
            // and does not go at all if Grok turns one down or never answers.
            var rounds = 0
            repeat {
                if !(touchedControls[sessionID] ?? []).isEmpty { enqueueSync(link) }
                try await settleControls(sessionID)
                // Stop was pressed while the session was still being made ready.
                if stopRequested.contains(sessionID) { throw CancellationError() }
                rounds += 1
            } while (configTasks[sessionID] != nil || !(touchedControls[sessionID] ?? []).isEmpty) && rounds < 8
            guard link.client.isRunning else { throw ACPError.notRunning }
            // Grok began a turn of its own while this message was being
            // made ready. It waits for that turn, like one sent during it.
            if runsOwnTurn(sessionID) { throw OwnTurnRunning() }
            let entry = appendUser(text, files, sessionID: sessionID)
            shown = entry
            ownCutShort.remove(sessionID)
            link.gate.set(true)
            let shownBefore = workspace.transcripts[sessionID]?.entries.count ?? 0
            promptInFlight.insert(sessionID)
            // Taken here, in the same breath as the message becomes one
            // Stop can see: a Stop pressed from now on calls it off, even
            // one that reaches the agent's door before the message does.
            let ticket = link.client.promptTicket()
            do {
                outcome = try await link.client.prompt(
                    sessionID: sessionID,
                    blocks: PromptContent.blocks(text: text, attachments: files),
                    ticket: ticket
                )
                answered = true
                promptInFlight.remove(sessionID)
                noteSignInAccepted()
            } catch {
                promptInFlight.remove(sessionID)
                throw error
            }
            drainAll(link)
            noteIfSilent(text, sessionID: sessionID, shownBefore: shownBefore)
            if let entry { await number(entry, in: sessionID, agent: link) }
        } catch is OwnTurnRunning {
            let stopped = stopRequested.remove(sessionID) != nil
            busySessions.remove(sessionID)
            if stopped {
                // Stop was pressed meanwhile: the message goes back to the box.
                restore(text, files, key: sessionID)
            } else {
                queued[sessionID, default: []].insert(QueuedMessage(text: text, attachments: files), at: 0)
            }
            return
        } catch {
            // A stop the reader asked for is not a failure to report.
            let stopped = stopRequested.contains(sessionID)
            if error is HistoryMoved {
                statuses[sessionID] = "This conversation was continued somewhere else while it was open here, so your message was not sent. It has been read again from Grok's record. Send the message again if it still fits."
            } else if error is HistoryUnreadable {
                statuses[sessionID] = Self.unreadableHistory
            } else if !stopped {
                statuses[sessionID] = describe(error, client: agent?.client)
            }
            // Known never to have left for Grok: it comes off the screen, so
            // it is not later taken for a message Grok has.
            if error is Undelivered, let entry = shown,
               workspace.transcripts[sessionID]?.takeBack(entry: entry) == true {
                shown = nil
            }
            // Nothing reached the conversation, so the words go back in the box.
            if shown == nil { restore(text, files, key: sessionID) }
            forgetIfDead(agent)
            if stopped { outcome = PromptResult(stopReason: "cancelled", contextTokens: 0) }
        }
        // What the turn wrote to the history is looked at and passed over,
        // so that it is not later taken for something done elsewhere. Only
        // a turn Grok answered is known to have left its record there.
        _ = await absorbOwnWriting(
            sessionID, turn: answered ? outcome : nil, question: asked(text, files, shown, in: sessionID),
            agent: agent
        )
        let stopped = stopRequested.remove(sessionID) != nil
        finish(sessionID, outcome, stopped: stopped)
        noteForcedStop(sessionID)
    }

    /// A message this app sent, as it is expected to stand in Grok's
    /// record: its words, what went with it, and its number when Grok has
    /// said what that is.
    private func asked(
        _ text: String, _ files: [PromptAttachment], _ entry: String?, in sessionID: String
    ) -> OwnWriting.Asked? {
        guard let entry else { return nil }
        let number = workspace.transcripts[sessionID]?.entries.first { $0.id == entry }?.promptIndex
        return OwnWriting.Asked(text: text, attachments: files, number: number)
    }

    /// Waits for every model or effort change that is on its way to a
    /// session's agent, the ones made while waiting included. Throws when one
    /// of them did not take.
    private func settleControls(_ sessionID: String) async throws {
        var rejection: ControlsRejected?
        while let task = configTasks[sessionID] {
            if let found = await task.value, rejection == nil { rejection = found }
            if configTasks[sessionID] == task { configTasks[sessionID] = nil }
        }
        if let rejection { throw rejection }
    }

    /// Says so when Stop had to end the agent's process to take effect.
    private func noteForcedStop(_ sessionID: String) {
        guard forcedStops.remove(sessionID) != nil else { return }
        notices[sessionID] = "Grok did not stop when asked, so its process was ended. Your next message starts it again."
    }

    /// Creates a session in a project and sends its first message.
    private func start(_ text: String, _ files: [PromptAttachment], in project: Project) async {
        let directory = project.directory
        let draftKey = "new:" + directory
        let agent = AgentLink(sessionID: "")
        #if DEBUG
        if let limit = DebugFlags.writeLimit { agent.client.writeLimit = limit }
        #endif
        let mode = draftMode
        var sessionID: String?
        var shown: String?
        var onScreen = false
        var outcome: PromptResult?
        var answered = false
        startingDraftAgents[directory] = agent
        // Stop, pressed at any moment up to the message going out, means the
        // message does not go out. It is looked for after every wait.
        func stopIfAsked() throws {
            if stoppedDrafts.contains(directory) { throw CancellationError() }
        }
        do {
            try stopIfAsked()
            // The pickers as they stand when the message is sent, and what
            // they would have shown untouched. Both are taken now: the
            // defaults can change on the way, on a Mac where Grok lists its
            // models for the first time while this session is starting.
            let wanted = draftControls
            let untouched = defaultControls
            try agent.client.start(ACPCommand.grokAgentStdio(grokHome: home, permissionMode: mode, exactly: try grokToRun()))
            wire(agent)
            agent.gate.set(false)
            let greeting = try await agent.client.initialize()
            try stopIfAsked()
            let started = try await agent.client.newSession(cwd: directory)
            noteSignInAccepted()
            let id = started.sessionID
            sessionID = id
            agent.sessionID = id
            agents[id] = agent
            launchedModes[id] = mode
            if !mode.isEmpty { workspace.sessionModes[id] = mode }
            // Whatever differs from Grok's defaults was picked by hand, and
            // is what this session has to be told.
            sessionControls[id] = wanted
            var picked: Set<String> = []
            if wanted.model != untouched.model { picked.insert("model") }
            if wanted.effort != untouched.effort { picked.insert("effort") }
            if wanted.window != untouched.window { picked.insert("window") }
            touchedControls[id] = picked.isEmpty ? nil : picked
            // After what was picked by hand has been worked out against the
            // defaults as they stood: with no list there was nothing to pick.
            learnModels(from: greeting)
            adopt(started.options, sessionID: id)
            try stopIfAsked()
            do {
                try await syncControls(agent)
            } catch {
                // Grok would not take the model or effort picked for this new
                // session, or never said. Do not start it under another one:
                // drop the session and say why. When Grok said no, the pickers
                // go back to what it will accept.
                forget(newSession: id)
                sessionID = nil
                if (error as? ControlsRejected)?.refused == true { draftControls = preferredControls() }
                throw error
            }
            try stopIfAsked()
            // Open the new session if the reader is still waiting on it. If they
            // have moved to another session, list it without pulling them back.
            let waiting = workspace.selectedSessionID == nil && currentProject?.directory == directory
            insert(
                SessionInfo(
                    id: id,
                    title: SessionStore.provisionalTitle(for: text.isEmpty ? (files.first?.name ?? "") : text),
                    updatedAt: "",
                    directory: directory
                ),
                into: directory,
                select: waiting
            )
            busySessions.insert(id)
            touchHistory(id)
            startingProjects.remove(directory)
            onScreen = true
            let entry = appendUser(text, files, sessionID: id)
            shown = entry
            agent.gate.set(true)
            let shownBefore = workspace.transcripts[id]?.entries.count ?? 0
            promptInFlight.insert(id)
            let ticket = agent.client.promptTicket()
            do {
                outcome = try await agent.client.prompt(
                    sessionID: id,
                    blocks: PromptContent.blocks(text: text, attachments: files),
                    ticket: ticket
                )
                answered = true
                promptInFlight.remove(id)
                noteSignInAccepted()
            } catch {
                promptInFlight.remove(id)
                throw error
            }
            drainAll(agent)
            noteIfSilent(text, sessionID: id, shownBefore: shownBefore)
            if let entry { await number(entry, in: id, agent: agent) }
        } catch {
            // Stop pressed before the new session was on screen: it never
            // started as far as the reader is concerned, so forget it.
            if stoppedDrafts.contains(directory), !onScreen, let id = sessionID {
                forget(newSession: id)
                sessionID = nil
            }
            let key = sessionID ?? draftKey
            // A stop the reader asked for is not a failure to report.
            let stopped = stoppedDrafts.contains(directory) || (sessionID.map(stopRequested.contains) ?? false)
            if !stopped { statuses[key] = describe(error, client: agent.client) }
            if error is Undelivered, let entry = shown, let id = sessionID,
               workspace.transcripts[id]?.takeBack(entry: entry) == true {
                shown = nil
            }
            if shown == nil { restore(text, files, key: key) }
            forgetIfDead(agent)
            if stopped { outcome = PromptResult(stopReason: "cancelled", contextTokens: 0) }
        }
        if startingDraftAgents[directory] === agent { startingDraftAgents[directory] = nil }
        let stoppedEarly = stoppedDrafts.remove(directory) != nil
        startingProjects.remove(directory)
        if let sessionID {
            _ = await absorbOwnWriting(
                sessionID, turn: answered ? outcome : nil, question: asked(text, files, shown, in: sessionID),
                agent: agent
            )
            let stopped = stopRequested.remove(sessionID) != nil || stoppedEarly
            finish(sessionID, outcome, stopped: stopped)
            noteForcedStop(sessionID)
        } else {
            // No session came of it; do not leave the process behind.
            agent.gate.set(false)
            agent.client.stop()
        }
    }

    /// Lets go of a session that was made and then given up before it showed.
    private func forget(newSession id: String) {
        if let agent = agents[id] { ownTurnOver(id, agent: agent, reason: nil) }
        agents[id] = nil
        launchedModes[id] = nil
        workspace.sessionModes[id] = nil
        sessionControls[id] = nil
        confirmedControls[id] = nil
        touchedControls[id] = nil
        settableOptions[id] = nil
    }

    /// The turn is over. `outcome` is nil when it failed. `stopped` is true
    /// when Stop was pressed at any point in it, however the turn then ended:
    /// Grok can finish in the moment between the press and its hearing of it.
    private func finish(_ sessionID: String, _ outcome: PromptResult?, stopped: Bool) {
        busySessions.remove(sessionID)
        stopTokens[sessionID] = nil
        // A question that has been answered or called off goes from the
        // screen. One Grok is still waiting on stays, whatever it belongs
        // to: a turn of its own that Grok has gone straight on to, or
        // nothing this app knows of. Taking it off the screen would leave
        // Grok waiting for an answer nobody could give.
        let ownRunning = runsOwnTurn(sessionID)
        keepUnansweredPermissions(for: sessionID)
        // A turn of Grok's own that began and ended, short of its end,
        // while this one was still being seen to: the last turn in the
        // session did not finish, and what is queued does not follow it.
        // The same when the agent that was running one has gone and the
        // word of that has not been taken in yet.
        let ownLost = agents[sessionID].map { $0.ownTurn != nil && !$0.client.isRunning } ?? false
        let ownCutShort = self.ownCutShort.remove(sessionID) != nil || ownLost
        if let tokens = outcome?.contextTokens, tokens > 0 {
            workspace.transcripts[sessionID]?.contextTokens = tokens
        }
        refreshTitle(of: sessionID)
        // A turn that ended some other way than finishing or being stopped
        // says which, unless something more pressing is already being said.
        if let why = outcome?.explanation, statuses[sessionID] == nil { notices[sessionID] = why }

        let seen = workspace.selectedSessionID == sessionID && NSApp.isActive
        if !seen { unread.insert(sessionID) }

        // A turn that ran to its end hands over to the next queued message.
        // One that was stopped or failed sends nothing more: what was queued
        // is held, each message as it was written, until the reader decides.
        let next = MessageQueue.afterTurn(
            queued: queued[sessionID] ?? [],
            held: held[sessionID] ?? [],
            ranToItsEnd: !stopped && !ownCutShort && (outcome?.ranToItsEnd ?? false)
        )
        queued[sessionID] = next.queued.isEmpty ? nil : next.queued
        held[sessionID] = next.held.isEmpty ? nil : next.held
        if ownRunning, let message = next.send {
            // The session is still at work. What was next in line waits
            // for that turn as well, at the head of the line.
            queued[sessionID, default: []].insert(message, at: 0)
        } else if let message = next.send, let session = workspace.session(id: sessionID) {
            deliver(message.text, message.attachments, to: session)
            return
        }
        // Something else wrote to the history while the turn ran: take it
        // from disk now rather than when the reader next comes back.
        if suspect.contains(sessionID) { refreshIfChanged(sessionID) }
        if !seen, preferences.notifyWhenDone, let session = workspace.session(id: sessionID) {
            let failed = outcome == nil
            notifier.post(
                title: failed || outcome?.ranToItsEnd == false && outcome?.wasCancelled == false
                    ? "Grok stopped"
                    : (outcome?.wasCancelled == true ? "Grok was stopped" : "Grok finished"),
                body: workspace.title(of: session),
                sessionID: sessionID
            )
        }
    }

    private func restore(_ text: String, _ files: [PromptAttachment], key: String) {
        // The box may already hold something typed since. What comes back was
        // written first, so it goes first, and nothing in the box is replaced.
        // Its pictures and the ones the box holds are, together, more than
        // one message carries. Merged, the message could only be refused
        // when sent. So it is kept whole beside the box, where a session
        // has somewhere to keep it, and can be put in the box once there
        // is room.
        let here = Self.pictureBytes(in: attachments[key] ?? [])
        if here > 0, here + Self.pictureBytes(in: files) > Self.pictureBudget, workspace.session(id: key) != nil {
            held[key, default: []].insert(QueuedMessage(text: text, attachments: files), at: 0)
            notices[key] = Self.keptForRoom
            return
        }
        let existing = composerDrafts[key] ?? ""
        let combined = [text, existing]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        composerDrafts[key] = combined
        var kept = attachments[key] ?? []
        for file in files where !kept.contains(where: { $0.id == file.id }) { kept.append(file) }
        attachments[key] = kept.isEmpty ? nil : kept
        restoredDraft = RestoredDraft(key: key, text: combined, replaces: true)
    }

    /// Stops what is being done in the open session. The press is remembered
    /// from this moment until the work it stops has ended, whichever way that
    /// goes, so nothing that was waiting behind it is sent on its own.
    func stop() {
        guard let sessionID = workspace.selectedSessionID else {
            // A new session that is still being started. The press is noted
            // even before there is a process to end, and looked for at every
            // step of the start.
            guard let directory = currentProject?.directory, startingProjects.contains(directory) else { return }
            stoppedDrafts.insert(directory)
            startingDraftAgents[directory]?.client.stop()
            return
        }
        if rewinding.contains(sessionID) {
            // Grok cannot be asked to call off a cut. Ending its process is
            // the only stop there is; what became of the cut is then read
            // from disk.
            stopRequested.insert(sessionID)
            startingAgents[sessionID]?.client.stop()
            agents[sessionID]?.client.stop()
            return
        }
        // A turn Grok began itself may be running, alone or behind the end
        // of one that was asked for.
        let own = runsOwnTurn(sessionID)
        guard busySessions.contains(sessionID) else {
            if own, let agent = agents[sessionID] {
                stopOwnTurn(sessionID, agent)
            } else if permissions[sessionID] != nil, let agent = agents[sessionID] {
                // A question with no turn behind it that this app knows of.
                // It is answered "cancelled", with whatever is waiting
                // behind it, and Grok is asked to stop.
                clearPermissions(for: sessionID)
                try? agent.client.cancel(sessionID: sessionID)
            }
            return
        }
        stopRequested.insert(sessionID)
        clearPermissions(for: sessionID)
        guard promptInFlight.contains(sessionID), let agent = agents[sessionID] else {
            // The message has not gone out yet, or its turn is over and only
            // its number is being asked for. End a load in progress rather
            // than wait it out, and stop asking.
            startingAgents[sessionID]?.client.stop()
            numbering[sessionID]?.cancel()
            // A change of model or effort on its way cannot be called off by
            // asking either, and the message is waiting for it. The agent
            // being told is ended, so that a press of Stop never has to wait
            // out an agent that has hung. What was chosen stays chosen.
            if configTasks[sessionID] != nil {
                agents[sessionID]?.client.stop()
            } else if own, let agent = agents[sessionID] {
                // What is left to stop is the turn Grok has gone on to.
                stopOwnTurn(sessionID, agent)
            }
            return
        }
        do {
            try agent.client.cancel(sessionID: sessionID)
        } catch {
            statuses[sessionID] = describe(error, client: agent.client)
        }
        // The answer to the message may already have been read, with Grok
        // gone on to a turn of its own, in the moment before this app hears
        // of the answer. The request to stop then went to that turn: the
        // press is recorded against it too, with its own wait.
        if own { stopOwnTurn(sessionID, agent, asking: false) }
        // The request is only words on a pipe. An agent that has hung does not
        // read them, and the session would be shown as working for ever. Give
        // it time to wind down, then end its process: the turn is being thrown
        // away anyway, and the next message starts the agent again.
        let token = UUID()
        stopTokens[sessionID] = token
        DispatchQueue.main.asyncAfter(deadline: .now() + stopGrace) { [weak self] in
            guard let self, self.stopTokens[sessionID] == token, self.promptInFlight.contains(sessionID),
                  let agent = self.agents[sessionID] else { return }
            self.forcedStops.insert(sessionID)
            agent.client.stop()
        }
    }

    /// Stops a turn Grok began itself. It is asked to stop like any other,
    /// and what was queued behind it is held. If it does not stop, its
    /// process is ended, which ends whatever started the turn too.
    private func stopOwnTurn(_ sessionID: String, _ agent: AgentLink, asking: Bool = true) {
        agent.ownTurnStopped = true
        clearPermissions(for: sessionID)
        if asking {
            do {
                try agent.client.cancel(sessionID: sessionID)
            } catch {
                statuses[sessionID] = describe(error, client: agent.client)
            }
        }
        let token = UUID()
        ownStopTokens[sessionID] = token
        DispatchQueue.main.asyncAfter(deadline: .now() + stopGrace) { [weak self] in
            guard let self, self.ownStopTokens[sessionID] == token, self.agents[sessionID] === agent,
                  self.runsOwnTurn(sessionID) else { return }
            self.forcedStops.insert(sessionID)
            self.retireAgent(of: sessionID)
            self.noteForcedStop(sessionID)
        }
    }

    /// Takes from the screen the questions Grok is no longer waiting on,
    /// and leaves the ones it is.
    private func keepUnansweredPermissions(for sessionID: String) {
        guard let agent = agents[sessionID], agent.client.isRunning else {
            clearPermissions(for: sessionID)
            return
        }
        let shown = [permissions[sessionID]].compactMap { $0 } + (pendingPermissions[sessionID] ?? [])
        let waiting = shown.filter { agent.client.awaitsAnswer(to: $0) }
        permissions[sessionID] = waiting.first
        pendingPermissions[sessionID] = waiting.count > 1 ? Array(waiting.dropFirst()) : nil
    }

    private func clearPermissions(for sessionID: String) {
        permissions[sessionID] = nil
        pendingPermissions[sessionID] = nil
    }

    /// Answers the open session's permission request with the narrowest allow or reject.
    func decide(allow: Bool) {
        guard let option = currentPermission?.optionID(allow: allow) else { return }
        decide(optionID: option)
    }

    /// Answers the open session's permission request with one of the options Grok offered.
    func decide(optionID: String) {
        guard let sessionID = workspace.selectedSessionID, let request = permissions[sessionID],
              let agent = agents[sessionID] else { return }
        // The next request Grok is waiting on, if there is one, takes its place.
        var waiting = pendingPermissions[sessionID] ?? []
        permissions[sessionID] = waiting.isEmpty ? nil : waiting.removeFirst()
        pendingPermissions[sessionID] = waiting.isEmpty ? nil : waiting
        do {
            try agent.client.respond(to: request, optionID: optionID)
        } catch {
            statuses[sessionID] = describe(error, client: agent.client)
        }
    }

    /// An agent's process has gone. While a message of this app's is being
    /// answered, the failure of that message says so. At any other time
    /// nothing would: and Grok may have been in the middle of a turn it
    /// began itself, with the session showing as working and a message
    /// waiting behind it. The agent is let go of, that turn is over, what
    /// was waiting is held, and the conversation says what happened.
    private func agentEnded(_ agent: AgentLink) {
        let sessionID = agent.sessionID
        guard !sessionID.isEmpty else { return }
        // Whatever let this agent go, a session is not left marked as at
        // work on its own with no agent that is.
        if agents[sessionID]?.ownTurn == nil { ownTurns.remove(sessionID) }
        guard agents[sessionID] === agent, !agent.client.isRunning else { return }
        let working = runsOwnTurnRegardless(agent, in: sessionID)
        forgetIfDead(agent)
        if working, statuses[sessionID] == nil {
            statuses[sessionID] = "Grok's process ended while it was working on its own. Your next message starts it again."
        }
    }

    /// Whether an agent was in a turn Grok began itself, whether or not it
    /// is still running.
    private func runsOwnTurnRegardless(_ agent: AgentLink, in sessionID: String) -> Bool {
        ownTurns.contains(sessionID) && agent.ownTurn != nil
    }

    /// A crashed agent is dropped so the next message starts a fresh one.
    private func forgetIfDead(_ agent: AgentLink?) {
        guard let agent, !agent.client.isRunning else { return }
        for (id, value) in agents where value === agent {
            agents[id] = nil
            clearPermissions(for: id)
            ownTurnOver(id, agent: agent, reason: nil)
        }
    }

    /// Says what went wrong in terms the reader can act on.
    private func describe(_ error: Error, client: ACPClient?) -> String {
        if let rejected = error as? ControlsRejected {
            return rejected.refused
                ? "Grok did not accept the model or effort you chose, so nothing was sent: \(rejected.reason)"
                : "Grok did not confirm the model or effort you chose, so nothing was sent: \(rejected.reason) Your choice is kept and goes with your next message."
        }
        if let undelivered = error as? Undelivered {
            return describe(undelivered.reason, client: client)
        }
        if error is CutUnconfirmed {
            return "Grok said it had gone back to that message, but its record does not show it."
        }
        if error is OwnTurnRunning {
            return "Grok is in the middle of a turn of its own, so nothing was cut. Stop it or let it finish, then choose the message again."
        }
        if let failure = error as? ACPError {
            switch failure {
            case .notRunning:
                let detail = client?.lastErrorOutput
                    .split(whereSeparator: \.isNewline).last
                    .map { String($0.prefix(240)) } ?? ""
                return detail.isEmpty
                    ? "Grok stopped before it could answer. Send the message again to restart it."
                    : "Grok stopped: \(detail)"
            case .timeout:
                return "Grok did not respond. Check that `grok` runs in Terminal, then send again."
            case .stalled:
                return "Grok is not taking input, or this is more than can be sent at once, so nothing was sent. Stop Grok if it is stuck, or send less."
            case .remote(let message), .malformed(let message):
                return message
            case .signInNeeded:
                noteSignInNeeded(saidBy: client)
                return Self.signInAdvice
            }
        }
        let failure = error as NSError
        let missing = (failure.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code))
            || (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT))
        if missing {
            return "The Grok CLI was not found. Install Grok Build, then send again."
        }
        return failure.localizedDescription
    }

    /// Ends every agent, the ones still starting included, and does not
    /// return until they have gone. Called when the app quits: nothing can be
    /// killed from here once the app itself has exited.
    func stopAgents() {
        let all = Array(agents.values) + Array(startingAgents.values) + Array(startingDraftAgents.values)
        for agent in all { agent.gate.set(false) }
        signInTask?.cancel()
        ACPClient.stopAll(all.map(\.client) + [signInClient].compactMap { $0 } + signInsLeaving)
        signInClient = nil
        signInTask = nil
        signInsLeaving.removeAll()
        agents.removeAll()
        startingAgents.removeAll()
        startingDraftAgents.removeAll()
        pendingPermissions.removeAll()
        launchedModes.removeAll()
        busySessions.removeAll()
        permissions.removeAll()
        ownTurns.removeAll()
        ownStopTokens.removeAll()
    }

    /// True while an agent is the one this app is using for its session.
    /// Asked on the main thread at the moment something from that agent is
    /// about to be acted on: it may have been let go of since it spoke.
    private func isCurrent(_ agent: AgentLink) -> Bool {
        !agent.sessionID.isEmpty && agents[agent.sessionID] === agent
    }

    /// Shows what an agent has streamed, a bounded helping at a time. A
    /// flood cannot hold the main thread for longer than one helping takes:
    /// Stop, and everything else, gets its turn before the next.
    private func drain(_ agent: AgentLink) {
        let (updates, more, weights) = agent.tray.take(UpdateTray.helping)
        if agent.gate.get(), isCurrent(agent) { show(updates, weights: weights, from: agent) }
        guard more else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.drain(agent) }
        }
    }

    /// Shows what an agent has streamed, and notes which turn it belongs
    /// to. The client says, as it reads each piece, when the piece is part
    /// of a turn that was not asked for here: a turn Grok began itself. The
    /// notice of that turn's end is its end. That state is kept whatever
    /// else is being done to the session here, so that every handover, from
    /// a turn that was asked for to one that was not and back, finds it.
    ///
    /// What belongs to no turn at all is counted on the way, piece by
    /// piece, for `noteOutput`: a piece of a turn is never taken for that,
    /// even when the turn's end arrives in the same helping.
    private func show(_ updates: [[String: Any]], weights: [Int], from agent: AgentLink, answered: Bool = false) {
        guard !updates.isEmpty else { return }
        let sessionID = agent.sessionID
        workspace.applyLiveUpdates(updates, sessionID: sessionID)
        // `answered`: these were waiting when the message was answered, and
        // are the rest of its turn.
        let asking = answered || promptInFlight.contains(sessionID)
        var loosePieces = 0
        var looseBytes = 0
        for (index, update) in updates.enumerated() {
            let own = update[ACPClient.ownTurnKey] as? String
            if (update["sessionUpdate"] as? String) == "turn_completed" {
                if let own, own == agent.ownTurn {
                    ownTurnOver(sessionID, agent: agent, reason: (update["stop_reason"] as? String) ?? "")
                }
                continue
            }
            if let own {
                if own != agent.ownTurn {
                    agent.ownTurn = own
                    agent.ownTurnStopped = false
                }
                ownTurns.insert(sessionID)
                continue
            }
            // With no turn running, of either kind, a piece belongs to
            // none: also one that names a turn that is over.
            if !asking, agent.ownTurn == nil {
                loosePieces += 1
                looseBytes += index < weights.count ? weights[index] : 0
            }
        }
        noteOutput(of: agent, pieces: loosePieces, bytes: looseBytes)
    }

    /// A turn Grok began itself is over. `reason` is how Grok says it
    /// ended, or nil when the agent running it is gone. As after any other
    /// turn, what was sent meanwhile and queued goes on only after a turn
    /// that ran to its end, and is held after one that was stopped, cut
    /// short or lost; and an ending that was neither finishing nor being
    /// stopped is explained.
    private func ownTurnOver(_ sessionID: String, agent: AgentLink, reason: String?) {
        let stopped = agent.ownTurnStopped
        agent.ownTurn = nil
        agent.ownTurnStopped = false
        ownStopTokens[sessionID] = nil
        guard ownTurns.remove(sessionID) != nil else { return }
        let outcome = reason.map { PromptResult(stopReason: $0, contextTokens: 0) }
        if !stopped, let why = outcome?.explanation, statuses[sessionID] == nil { notices[sessionID] = why }
        // While something asked for here is still being seen to, its own
        // end deals with what is queued; and it has to know that the turn
        // after it did not run to its end.
        guard !busySessions.contains(sessionID), !rewinding.contains(sessionID) else {
            if busySessions.contains(sessionID), stopped || outcome?.ranToItsEnd != true {
                ownCutShort.insert(sessionID)
            }
            return
        }
        let next = MessageQueue.afterTurn(
            queued: queued[sessionID] ?? [],
            held: held[sessionID] ?? [],
            ranToItsEnd: !stopped && (outcome?.ranToItsEnd ?? false)
        )
        queued[sessionID] = next.queued.isEmpty ? nil : next.queued
        held[sessionID] = next.held.isEmpty ? nil : next.held
        if let message = next.send, let session = workspace.session(id: sessionID) {
            deliver(message.text, message.attachments, to: session)
            return
        }
        // What the turn wrote is looked at now, so that the point the
        // history has been read up to keeps up with a loop that runs for
        // days with nobody at the app.
        if reason != nil { refreshIfChanged(sessionID) }
    }

    /// How much an agent may send within `lateWindow` seconds, with no turn
    /// running that was asked for here, before it is taken to have gone wrong.
    private static let latePieces = 2000
    private static let lateBytes = 16 * 1_048_576
    private static let lateWindow: TimeInterval = 10

    /// Keeps count of what an agent sends while no turn asked for here is
    /// running in its session. That is ordinary: Grok starts turns of its
    /// own (a `/loop`, a background agent reporting back) and streams them
    /// like any other, at the pace a model writes. A flood is something
    /// else: an agent that has gone wrong, with no turn here for Stop to
    /// stop, growing the conversation for as long as it likes. An agent
    /// that sends more in ten seconds than any model writes has its
    /// process ended.
    private func noteOutput(of agent: AgentLink, pieces: Int, bytes: Int) {
        let sessionID = agent.sessionID
        guard pieces > 0 else { return }
        let now = Date()
        if let since = agent.lateSince, now.timeIntervalSince(since) <= Self.lateWindow {
            agent.latePieces += pieces
            agent.lateBytes += bytes
        } else {
            agent.lateSince = now
            agent.latePieces = pieces
            agent.lateBytes = bytes
        }
        guard agent.latePieces > Self.latePieces || agent.lateBytes > Self.lateBytes else { return }
        retireAgent(of: sessionID)
        notices[sessionID] = "Grok was sending more output than it could have been writing, with no turn running, so its process was ended. Your next message starts it again."
    }

    /// Shows everything an agent has streamed so far, at once. For the end
    /// of a turn, when what follows needs the conversation as it finished.
    private func drainAll(_ agent: AgentLink) {
        // No more than was waiting when this was asked for. An agent that
        // goes on streaming after it has said its turn is over would
        // otherwise keep the main thread here for as long as it liked; what
        // it adds from now on is taken the ordinary way, a helping at a time.
        var left = agent.tray.count
        while left > 0 {
            let (updates, more, weights) = agent.tray.take(min(left, UpdateTray.helping))
            if agent.gate.get(), isCurrent(agent) { show(updates, weights: weights, from: agent, answered: true) }
            left -= max(updates.count, 1)
            if !more { return }
        }
    }

    private func wire(_ agent: AgentLink) {
        agent.client.onUpdate = { [weak self, weak agent] update in
            guard let agent, agent.gate.get() else { return }
            guard (update["sessionUpdate"] as? String) != "user_message_chunk" else { return }
            // Pieces collect in the agent's tray and are taken out together,
            // in order, the next time the main thread is free. However fast
            // they come there is one visit waiting, not one for every piece,
            // and the window is redrawn once for the lot.
            // A full tray holds this thread, and so the agent, until the
            // window has caught up or the agent is no longer listened to.
            guard agent.tray.add(update, while: { agent.gate.get() }) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let self { self.drain(agent) } else { agent.tray.discard() }
                }
            }
        }
        let ledger = ledger
        agent.client.onPromptID = { [weak agent] id, sessionID in
            // On the thread that reads the agent, and nowhere else: nothing
            // is queued for the main thread, so an agent that makes up ids
            // without end costs nothing but its own time. Only while the
            // agent is listened to: loading a session replays its history,
            // and a turn that is replayed was not run by this process.
            guard let agent, agent.gate.get() else { return }
            ledger.note(id, in: sessionID)
        }
        agent.client.onEnd = { [weak self, weak agent] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let agent else { return }
                    self.agentEnded(agent)
                }
            }
        }
        agent.client.onPermission = { [weak self, weak agent] request in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let agent, self.isCurrent(agent) else { return }
                    // Called off between its arriving and now, by Stop:
                    // nobody is waiting on an answer to it any more.
                    guard agent.client.awaitsAnswer(to: request) else { return }
                    let sessionID = agent.sessionID
                    // A question asked with no turn running is output that
                    // belongs to none, and is counted with it, whether or
                    // not it is the one that gets shown.
                    if !self.promptInFlight.contains(sessionID), agent.ownTurn == nil {
                        self.noteOutput(of: agent, pieces: 1, bytes: request.weight)
                        guard self.isCurrent(agent) else { return }
                    }
                    if let shown = self.permissions[sessionID] {
                        // One is already on screen. This one waits its turn, and
                        // neither is lost: Grok is waiting on both.
                        guard shown.requestID != request.requestID,
                              self.pendingPermissions[sessionID]?.contains(where: { $0.requestID == request.requestID }) != true
                        else { return }
                        self.pendingPermissions[sessionID, default: []].append(request)
                        return
                    }
                    self.permissions[sessionID] = request
                    if !NSApp.isActive, self.preferences.notifyWhenAsked,
                       let session = self.workspace.session(id: sessionID) {
                        self.notifier.post(
                            title: "Grok needs your answer",
                            body: self.workspace.title(of: session),
                            sessionID: sessionID
                        )
                    }
                }
            }
        }
        agent.client.onNotice = { [weak self, weak agent] update in
            guard let agent, agent.gate.get() else { return }
            let payload = Unchecked(value: update)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, agent.gate.get(), self.isCurrent(agent) else { return }
                    self.take(notice: payload.value, sessionID: agent.sessionID)
                }
            }
        }
        agent.client.onCommands = { [weak self] commands in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !commands.isEmpty, commands != self.commands else { return }
                    self.commands = commands
                    self.cacheCommands()
                }
            }
        }
    }

    /// Something Grok said about the session rather than in it.
    private func take(notice update: [String: Any], sessionID: String) {
        switch update["sessionUpdate"] as? String {
        case "image_dropped":
            // The image never reached the model, so this is said as a problem.
            statuses[sessionID] = SessionNotice.imageDropped(update)
        case "auto_compact_completed":
            let before = (update["tokens_before"] as? Int) ?? 0
            let after = (update["tokens_after"] as? Int) ?? 0
            if after > 0 { workspace.transcripts[sessionID]?.contextTokens = after }
            notices[sessionID] = SessionNotice.compacted(before: before, after: after)
        default:
            break
        }
    }

    /// Some of Grok's slash commands draw in its terminal and send nothing over
    /// the wire. Say so, rather than leave the command sitting there unanswered.
    private func noteIfSilent(_ text: String, sessionID: String, shownBefore: Int) {
        guard text.hasPrefix("/"), notices[sessionID] == nil, statuses[sessionID] == nil,
              (workspace.transcripts[sessionID]?.entries.count ?? 0) == shownBefore else { return }
        let tokens = workspace.transcripts[sessionID]?.contextTokens ?? 0
        let window = workspace.selectedSessionID == sessionID ? (selectedModel?.contextWindow ?? 0) : 0
        notices[sessionID] = SessionNotice.silent(command: text, contextTokens: tokens, window: window)
    }

    private func insert(_ session: SessionInfo, into directory: String, select: Bool) {
        guard let index = workspace.projects.firstIndex(where: { $0.directory == directory }) else { return }
        workspace.projects[index].sessions.insert(session, at: 0)
        if !workspace.openSessionIDs.contains(session.id) {
            workspace.openSessionIDs.append(session.id)
        }
        if select { workspace.selectedSessionID = session.id }
        listRevision += 1
        persist()
    }

    /// Shows a message as sent. Returns the id of its entry in the conversation.
    private func appendUser(_ text: String, _ files: [PromptAttachment], sessionID: String) -> String? {
        var transcript = workspace.transcripts.removeValue(forKey: sessionID) ?? Transcript()
        let entry = transcript.appendUserTurn(text, attachments: files.map(\.name))
        workspace.transcripts[sessionID] = transcript
        return entry
    }

    /// Picks up the title Grok gave the session. It is written a little after
    /// the first turn ends, so look now and once more shortly.
    private func refreshTitle(of sessionID: String) {
        // Read off the main thread, from the session's own folder. Grok
        // writes the title a little after the turn ends, hence the second look.
        let home = home
        func look() {
            guard let project = workspace.project(of: sessionID),
                  let session = project.sessions.first(where: { $0.id == sessionID }) else { return }
            Task.detached(priority: .utility) {
                guard let title = SessionStore.generatedTitle(grokHome: home, session: session, in: project) else { return }
                await MainActor.run { self.setTitle(title, of: sessionID) }
            }
        }
        look()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { look() }
    }

    private func setTitle(_ title: String, of sessionID: String) {
        // A name given here is kept by `workspace.title(of:)`; Grok's own still updates underneath.
        for index in workspace.projects.indices {
            guard let row = workspace.projects[index].sessions.firstIndex(where: { $0.id == sessionID }) else { continue }
            if workspace.projects[index].sessions[row].title != title {
                workspace.projects[index].sessions[row].title = title
            }
        }
    }

    // MARK: Model and effort

    /// The pickers' values for what is on screen.
    private var currentControls: Controls {
        guard let sessionID = workspace.selectedSessionID else { return draftControls }
        return sessionControls[sessionID] ?? recordedControls(for: sessionID)
    }

    var modelID: String { currentControls.model }
    var effortID: String { currentControls.effort }
    var contextTokens: Int { currentControls.window }

    var selectedModel: DeskModel? {
        models.first { $0.id == modelID }
    }

    /// Whether the agent lets a client choose the context window. Grok fixes it
    /// per model in its own configuration, so today the answer is no.
    /// The settings the agent for what is on screen accepts.
    private var currentSettableOptions: Set<String> {
        workspace.selectedSessionID.flatMap { settableOptions[$0] } ?? latestSettableOptions
    }

    var windowIsSettable: Bool {
        currentSettableOptions.contains("context_window") || currentSettableOptions.contains("context-window")
    }

    /// For a session not talked to yet: the model and effort Grok last recorded for it.
    private func recordedControls(for sessionID: String) -> Controls {
        var controls = defaultControls
        guard let session = workspace.session(id: sessionID) else { return controls }
        if let model = models.first(where: { $0.id == session.modelID }) {
            controls = applying(model, to: controls, keepEffort: true)
        }
        if !session.effort.isEmpty { controls.effort = session.effort }
        return controls
    }

    private func applying(_ model: DeskModel, to controls: Controls, keepEffort: Bool) -> Controls {
        var next = controls
        next.model = model.id
        if !keepEffort || !model.efforts.contains(where: { $0.id == next.effort }) {
            next.effort = model.efforts.first(where: { $0.id == model.effort })?.id ?? model.efforts.first?.id ?? model.effort
        }
        if !model.contextWindows.contains(next.window) {
            next.window = model.contextWindows.contains(model.contextWindow)
                ? model.contextWindow
                : (model.contextWindows.first ?? model.contextWindow)
        }
        return next
    }

    func chooseModel(_ id: String) {
        guard let model = models.first(where: { $0.id == id }) else { return }
        let before = currentControls
        let after = applying(model, to: before, keepEffort: true)
        // A model that lacks the current effort moves it; Grok has to be told that too.
        store(after, touching: after.effort == before.effort ? ["model"] : ["model", "effort"])
    }

    func chooseEffort(_ id: String) {
        var controls = currentControls
        controls.effort = id
        store(controls, touching: ["effort"])
    }

    func chooseWindow(_ tokens: Int) {
        var controls = currentControls
        controls.window = tokens
        store(controls, touching: ["window"])
    }

    private func store(_ controls: Controls, touching names: Set<String>) {
        guard let sessionID = workspace.selectedSessionID else {
            draftControls = controls
            return
        }
        sessionControls[sessionID] = controls
        touchedControls[sessionID, default: []].formUnion(names)
        // With no agent running for this session the choice waits for the
        // next message. It waits too while a turn is running: the choice is
        // for what is asked next, and an agent in the middle of a turn may
        // not answer until the turn is over.
        guard let agent = agents[sessionID], agent.client.isRunning, !promptInFlight.contains(sessionID),
              !runsOwnTurn(sessionID) else { return }
        enqueueSync(agent)
    }

    /// Tells a session's agent whatever has been chosen for it and not yet
    /// sent, once every change already on its way has been dealt with. There
    /// is one line of these for each session, so two changes never overtake
    /// each other and a message can wait for all of them. Each ends with why
    /// it, or one before it, did not take, or nil.
    private func enqueueSync(_ agent: AgentLink) {
        let sessionID = agent.sessionID
        let earlier = configTasks[sessionID]
        let task = Task { () -> ControlsRejected? in
            let before = await earlier?.value
            do {
                try await self.syncControls(agent)
                return before
            } catch {
                // The agent was replaced on purpose while this was on its
                // way. Nothing was turned down.
                if agent.dismissed { return nil }
                let rejected = (error as? ControlsRejected)
                    ?? ControlsRejected(reason: self.describe(error, client: agent.client), refused: false)
                // Said here for a change made on its own. A message that was
                // waiting on it says more when it comes back to the box.
                if !self.stopRequested.contains(sessionID) {
                    self.statuses[sessionID] = rejected.refused
                        ? "Grok did not accept the model or effort you chose: \(rejected.reason)"
                        : "Grok did not confirm the model or effort you chose: \(rejected.reason) Your choice is kept and goes with your next message."
                }
                return before ?? rejected
            }
        }
        configTasks[sessionID] = task
        Task {
            _ = await task.value
            // Done with, unless a message is waiting to hear how it went.
            let awaited = self.isBusy(sessionID) && !self.promptInFlight.contains(sessionID)
            if self.configTasks[sessionID] == task, !awaited { self.configTasks[sessionID] = nil }
        }
    }

    private func value(of field: String, in controls: Controls) -> String {
        switch field {
        case "model": return controls.model
        case "effort": return controls.effort
        default: return controls.window > 0 ? String(controls.window) : ""
        }
    }

    /// Records what the agent says a session is set to.
    private func adopt(_ options: [ConfigOption], sessionID: String, base: Controls? = nil) {
        guard !options.isEmpty else { return }
        settableOptions[sessionID] = Set(options.map(\.id))
        latestSettableOptions = Set(options.map(\.id))
        let pending = sessionControls[sessionID]
        var controls = pending ?? base ?? recordedControls(for: sessionID)
        if let model = options.first(where: { $0.id == "model" }), !model.currentValue.isEmpty {
            controls.model = model.currentValue
            if let known = models.first(where: { $0.id == model.currentValue }),
               !known.contextWindows.contains(controls.window) {
                controls.window = known.contextWindow
            }
        }
        if let effort = options.first(where: { $0.id == "reasoning_effort" }), !effort.currentValue.isEmpty {
            controls.effort = effort.currentValue
        }
        if let window = options.first(where: { $0.id == "context_window" || $0.id == "context-window" }),
           let tokens = Int(window.currentValue) {
            controls.window = tokens
        }
        // What Grok has is what it confirmed. A choice made here and not yet
        // sent stays on the pickers: it is still what the reader asked for.
        confirmedControls[sessionID] = controls
        let touched = touchedControls[sessionID] ?? []
        if let pending {
            if touched.contains("model") { controls.model = pending.model }
            if touched.contains("effort") { controls.effort = pending.effort }
            if touched.contains("window") { controls.window = pending.window }
        }
        sessionControls[sessionID] = controls
    }

    /// Tells Grok whatever has been chosen for a session and not yet sent:
    /// the model, then the effort, then the context window where an agent
    /// takes one. This is the one place a setting is sent from.
    ///
    /// What the pickers show is what is wanted (`sessionControls`), kept apart
    /// from what Grok last confirmed (`confirmedControls`). A field stays
    /// marked (`touchedControls`) until Grok has taken the value that is
    /// wanted now, so a second choice made while the first is on its way is
    /// sent after it rather than lost.
    ///
    /// Grok saying no puts that picker back to what it last confirmed and
    /// throws. No answer at all (a timeout, an answer that cannot be read,
    /// the process gone) leaves it unknown whether the change was made, and a
    /// process still running could make it later; so the process is ended,
    /// what was chosen stays chosen for the next process, and this throws.
    private func syncControls(_ agent: AgentLink) async throws {
        let sessionID = agent.sessionID
        let client = agent.client
        // Nothing to tell it with. What was chosen waits for the next process.
        guard client.isRunning else { return }
        for field in ["model", "effort", "window"] {
            // Until Grok has the value that is wanted now. Another may be
            // chosen while one is on its way, and is then sent after it.
            var sends = 0
            while touchedControls[sessionID]?.contains(field) == true,
                  let wanted = sessionControls[sessionID], sends < 6 {
                // Grok has begun a turn of its own since this was asked for.
                // What was chosen stays chosen, and goes with the next message.
                if runsOwnTurn(sessionID) { return }
                sends += 1
                let sent = value(of: field, in: wanted)
                var configID = field == "model" ? "model" : "reasoning_effort"
                if field == "window" {
                    // Grok fixes the window for each model unless an agent says otherwise.
                    let accepted = settableOptions[sessionID] ?? []
                    guard let id = ["context-window", "context_window"].first(where: accepted.contains) else {
                        touchedControls[sessionID]?.remove(field)
                        break
                    }
                    configID = id
                }
                guard !sent.isEmpty else {
                    touchedControls[sessionID]?.remove(field)
                    break
                }
                do {
                    let options = try await client.setConfigOption(sessionID: sessionID, configID: configID, value: sent)
                    // Let go of on purpose while this was on its way, for a
                    // change of permission mode. What it answered is about a
                    // process that is gone: the choice stays to be made of
                    // the one that replaces it.
                    if agent.dismissed { return }
                    // Taken: Grok's answer shows the setting at this value.
                    // It stays marked only if something else was chosen
                    // while this was on its way.
                    if let now = sessionControls[sessionID], value(of: field, in: now) == sent {
                        touchedControls[sessionID]?.remove(field)
                    }
                    adopt(options, sessionID: sessionID)
                } catch {
                    // The same, for a no: a process let go of on purpose
                    // has no say in what is chosen.
                    if agent.dismissed { throw error }
                    // Grok said no, in words or by answering with the setting
                    // as it was. Its process is fine, and the setting is
                    // what it last confirmed.
                    var refusal: String?
                    if case .remote? = error as? ACPError { refusal = describe(error, client: client) }
                    if let kept = error as? SettingNotTaken {
                        adopt(kept.options, sessionID: sessionID)
                        refusal = "Grok kept it at \(kept.stated)."
                    }
                    guard let refusal else {
                        // No answer that can be relied on: a timeout, an
                        // answer that does not say what the setting is now,
                        // the process gone.
                        let reason = describe(error, client: client)
                        agent.gate.set(false)
                        client.stop()
                        forgetIfDead(agent)
                        throw ControlsRejected(reason: reason, refused: false)
                    }
                    // Only the choice that was turned down is taken back. One
                    // made while it was on its way still stands, and is sent
                    // next: what Grok thought of the old one no longer matters.
                    let now = sessionControls[sessionID] ?? wanted
                    if value(of: field, in: now) != sent { continue }
                    var shown = now
                    if let confirmed = confirmedControls[sessionID] {
                        switch field {
                        case "model":
                            shown.model = confirmed.model
                            // The effort and window that came with the model
                            // go back with it, unless they have been chosen
                            // again since.
                            if shown.effort == wanted.effort {
                                shown.effort = confirmed.effort
                                touchedControls[sessionID]?.remove("effort")
                            }
                            if shown.window == wanted.window {
                                shown.window = confirmed.window
                                touchedControls[sessionID]?.remove("window")
                            }
                        case "effort":
                            shown.effort = confirmed.effort
                        default:
                            shown.window = confirmed.window
                        }
                        sessionControls[sessionID] = shown
                    }
                    touchedControls[sessionID]?.remove(field)
                    if touchedControls[sessionID]?.isEmpty == true { touchedControls[sessionID] = nil }
                    throw ControlsRejected(reason: refusal, refused: true)
                }
            }
        }
        if touchedControls[sessionID]?.isEmpty == true { touchedControls[sessionID] = nil }
    }

    // MARK: Looking after sessions

    func togglePin(_ sessionID: String) {
        if let index = workspace.pinnedSessionIDs.firstIndex(of: sessionID) {
            workspace.pinnedSessionIDs.remove(at: index)
        } else {
            workspace.pinnedSessionIDs.append(sessionID)
        }
        persist()
    }

    /// Names a session in this app. An empty name goes back to Grok's own title.
    func rename(_ sessionID: String, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == workspace.session(id: sessionID)?.title {
            workspace.customTitles[sessionID] = nil
        } else {
            workspace.customTitles[sessionID] = trimmed
        }
        renamingSessionID = nil
        persist()
    }

    /// Puts a session away. It stays on disk and under Archived in the sidebar.
    func archive(_ sessionID: String) {
        guard !workspace.isArchived(sessionID) else { return }
        // If it is the one on screen, step to its neighbour first.
        var next: SessionInfo?
        if workspace.selectedSessionID == sessionID {
            let order = sessionsInOrder
            if let index = order.firstIndex(where: { $0.id == sessionID }) {
                next = order.indices.contains(index + 1) ? order[index + 1] : (index > 0 ? order[index - 1] : nil)
            }
        }
        workspace.archivedSessionIDs.append(sessionID)
        workspace.pinnedSessionIDs.removeAll { $0 == sessionID }
        if workspace.selectedSessionID == sessionID {
            if let next { select(sessionID: next.id) } else { startDraft() }
        }
        persist()
    }

    func unarchive(_ sessionID: String) {
        workspace.archivedSessionIDs.removeAll { $0 == sessionID }
        persist()
    }

    /// Takes a project you added by hand, with no sessions in it, back out of the sidebar.
    func removeProject(_ directory: String) {
        guard workspace.project(directory: directory)?.sessions.isEmpty == true else { return }
        workspace.pinnedDirectories.removeAll { SessionPaths.stripTrailingSlash($0) == directory }
        workspace.projects.removeAll { $0.directory == directory }
        listRevision += 1
        if draftDirectory == directory { draftDirectory = workspace.projects.first?.directory }
        persist()
    }

    /// Moves to the session above or below the open one in the sidebar.
    func selectAdjacent(_ offset: Int) {
        let order = sessionsInOrder
        guard !order.isEmpty else { return }
        guard let current = workspace.selectedSessionID,
              let index = order.firstIndex(where: { $0.id == current }) else {
            if let edge = offset > 0 ? order.first : order.last { select(sessionID: edge.id) }
            return
        }
        let target = min(max(index + offset, 0), order.count - 1)
        if target != index { select(sessionID: order[target].id) }
    }

    func revealInFinder(_ directory: String) {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory)
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The shell command that reopens a session in Grok's own terminal interface.
    func resumeCommand(for sessionID: String) -> String? {
        guard let session = workspace.session(id: sessionID) else { return nil }
        let directory = session.directory.replacingOccurrences(of: "'", with: "'\\''")
        return "cd '\(directory)' && grok --resume \(sessionID)"
    }

    func copyAsMarkdown(_ sessionID: String) {
        guard let project = workspace.project(of: sessionID),
              let session = project.sessions.first(where: { $0.id == sessionID }) else { return }
        let title = workspace.title(of: session)
        if let transcript = workspace.transcripts[sessionID] {
            copyToPasteboard(transcript.markdown(title: title))
            return
        }
        let home = home
        Task.detached(priority: .userInitiated) {
            let text = SessionStore.transcript(grokHome: home, session: session, in: project).markdown(title: title)
            await MainActor.run { self.copyToPasteboard(text) }
        }
    }

    /// Saves the conversation as a Markdown file wherever the reader chooses.
    func exportAsMarkdown(_ sessionID: String) {
        guard let project = workspace.project(of: sessionID),
              let session = project.sessions.first(where: { $0.id == sessionID }) else { return }
        let title = workspace.title(of: session)
        let panel = NSSavePanel()
        panel.title = "Export Session"
        panel.nameFieldStringValue = Self.fileName(for: title) + ".md"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        export(session, in: project, title: title, to: url)
    }

    func export(_ session: SessionInfo, in project: Project, title: String, to url: URL) {
        let loaded = workspace.transcripts[session.id]
        let home = home
        Task.detached(priority: .userInitiated) {
            let transcript = loaded ?? SessionStore.transcript(grokHome: home, session: session, in: project)
            do {
                try transcript.markdown(title: title).write(to: url, atomically: true, encoding: .utf8)
            } catch {
                let reason = error.localizedDescription
                await MainActor.run {
                    // Said in a panel of its own: the session may not be the one on screen.
                    self.stateProblem = "“\(title)” could not be exported to \(self.shortPath(url.path)). \(reason) The conversation itself is kept by Grok and is not affected."
                }
            }
        }
    }

    /// A title made safe to use as a file name.
    static func fileName(for title: String) -> String {
        let cleaned = title
            .components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>\n\r\t"))
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? "Session" : String(cleaned.prefix(80))
    }

    /// Opens Terminal in a project's folder.
    func openInTerminal(_ directory: String) {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: directory, isDirectory: true)],
            withApplicationAt: terminal,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    /// A session can go to the Trash when nothing is being done to it here:
    /// no turn, no cut, and no process being started for it.
    func canTrash(_ sessionID: String?) -> Bool {
        guard let sessionID else { return false }
        return !isBusy(sessionID) && !rewinding.contains(sessionID) && startingAgents[sessionID] == nil
    }

    /// Moves a session's folder to the Trash, where it can be put back from.
    /// Refused while anything is being done to it here.
    func trash(_ sessionID: String) {
        trashingSessionID = nil
        guard canTrash(sessionID), let project = workspace.project(of: sessionID),
              let session = project.sessions.first(where: { $0.id == sessionID }) else { return }
        // Its process goes first, and is waited for: it must not go on
        // writing into a folder that is on its way to the Trash.
        if let agent = agents[sessionID] {
            retireAgent(of: sessionID)
            ACPClient.stopAll([agent.client], within: 1.0)
        }
        if let folder = SessionStore.folder(grokHome: home, session: session, in: project) {
            do {
                try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
            } catch {
                statuses[sessionID] = "That session could not be moved to the Trash: \(error.localizedDescription)"
                return
            }
        } else if SessionStore.hasFolder(grokHome: home, session: session, in: project) {
            // Something is there, but not where a session of Grok's belongs: a
            // link leading out of the sessions folder. Leave it alone and say so.
            statuses[sessionID] = "That session was not moved to the Trash: its folder is not inside Grok's sessions folder."
            return
        }
        // Whatever was read or asked for this session, and any reading of the
        // session list that still has it, is out of date from here.
        touchHistory(sessionID)
        listRevision += 1
        suspect.remove(sessionID)
        retireAgent(of: sessionID)
        // If it is the one on screen, step to its neighbour first.
        var next: SessionInfo?
        if workspace.selectedSessionID == sessionID {
            let order = sessionsInOrder
            if let index = order.firstIndex(where: { $0.id == sessionID }) {
                next = order.indices.contains(index + 1) ? order[index + 1] : (index > 0 ? order[index - 1] : nil)
            }
        }
        for index in workspace.projects.indices {
            workspace.projects[index].sessions.removeAll { $0.id == sessionID }
        }
        workspace.pinnedSessionIDs.removeAll { $0 == sessionID }
        workspace.archivedSessionIDs.removeAll { $0 == sessionID }
        workspace.openSessionIDs.removeAll { $0 == sessionID }
        workspace.customTitles[sessionID] = nil
        workspace.sessionModes[sessionID] = nil
        workspace.transcripts[sessionID] = nil
        launchedModes[sessionID] = nil
        clearPermissions(for: sessionID)
        statuses[sessionID] = nil
        notices[sessionID] = nil
        queued[sessionID] = nil
        held[sessionID] = nil
        settableOptions[sessionID] = nil
        configTasks[sessionID] = nil
        sessionControls[sessionID] = nil
        confirmedControls[sessionID] = nil
        touchedControls[sessionID] = nil
        transcriptStamps[sessionID] = nil
        stopRequested.remove(sessionID)
        if editTarget?.sessionID == sessionID { editTarget = nil }
        attachments[sessionID] = nil
        composerDrafts[sessionID] = nil
        unread.remove(sessionID)
        if workspace.selectedSessionID == sessionID {
            workspace.selectedSessionID = nil
            if let next { select(sessionID: next.id) } else { startDraft(in: project.directory) }
        }
        persist()
    }

    // MARK: Find

    func showFind() {
        guard workspace.selectedSessionID != nil else { return }
        findShown = true
    }

    func closeFind() {
        findShown = false
        findQuery = ""
        findIndex = 0
    }

    /// The blocks of the open conversation that contain what is being looked for.
    var findHits: [String] {
        guard findShown, !findQuery.isEmpty else { return [] }
        return TranscriptSearch.hits(findQuery, in: selectedTranscript.blocks)
    }

    /// Moves to the next or previous match, wrapping round at either end.
    func stepFind(_ offset: Int) {
        let count = findHits.count
        guard count > 0 else { return }
        findIndex = ((findIndex + offset) % count + count) % count
    }

    func showShortcuts() {
        settingsStart = "Shortcuts"
        showingSettings = true
    }

    // MARK: Permission mode

    /// The permission mode of what is on screen: the open session's, or the next new session's.
    var currentMode: PermissionMode {
        let raw = workspace.selectedSessionID.map { workspace.sessionModes[$0] ?? "" } ?? draftMode
        return PermissionMode(rawValue: raw) ?? .inherit
    }

    /// What Grok's own configuration says, for showing what "Grok's setting" means.
    var grokMode: PermissionMode? { PermissionMode.configured(in: home) }

    func chooseMode(_ mode: PermissionMode) {
        guard let sessionID = workspace.selectedSessionID else {
            draftMode = mode.rawValue
            return
        }
        workspace.sessionModes[sessionID] = mode == .inherit ? nil : mode.rawValue
        persist()
    }

    /// True when the open session's agent is still running in the mode it was
    /// started in, and a different one has since been chosen.
    var modeChangePending: Bool {
        guard let sessionID = workspace.selectedSessionID, let launched = launchedModes[sessionID],
              agents[sessionID]?.client.isRunning == true else { return false }
        return launched != (workspace.sessionModes[sessionID] ?? "")
    }

    // MARK: Attachments

    /// Adds files to the message being written. Images go as images; anything else as a reference Grok can read.
    /// `key` is the message box the files were given to. It is taken when they
    /// are dropped or chosen, not when they finish loading, by which time
    /// another session may be on screen.
    func attach(urls: [URL], to ticket: ComposerTicket? = nil) {
        guard !urls.isEmpty else { return }
        attach(urls: urls, expected: expectAttachments(for: ticket))
    }

    /// Says that files are on their way to a message box, at the moment
    /// they are dropped or chosen and before a byte of them is known: its
    /// message then waits for them, and cannot be sent until they are in
    /// it or have been given up on. What comes back is handed in with the
    /// files, or with none if they came to nothing.
    func expectAttachments(for ticket: ComposerTicket? = nil) -> ExpectedAttachments {
        let ticket = ticket ?? composerTicket
        readingAttachments[ticket.key, default: 0] += 1
        return ExpectedAttachments(ticket: ticket, epoch: attachEpochs[ticket.key] ?? 0)
    }

    /// The files that were expected, now known. They are read and put in their box.
    func attach(urls: [URL], expected: ExpectedAttachments) {
        let ticket = expected.ticket
        let epoch = expected.epoch
        // Read away from the main thread: a large picture, or one on a slow
        // volume, would otherwise hold up every session, Stop and the
        // answers to Grok's questions included. And no more of a file is
        // read than may be sent as a picture; a bigger one goes as a
        // reference, which Grok reads for itself.
        // What the box already holds in pictures counts against what these may add.
        let held = Self.pictureBytes(in: attachments[ticket.key] ?? [])
        Task.detached(priority: .userInitiated) {
            #if DEBUG
            DebugFlags.hold(DebugFlags.attachDelay)
            #endif
            // Read one at a time, and as pictures only while there is room
            // for them between them: the rest go as references, unread.
            var room = max(0, Self.pictureBudget - held)
            var loaded: [(PromptAttachment, URL)] = []
            for url in urls {
                let item = Self.attachment(for: url, room: room)
                room -= Self.pictureBytes(in: [item])
                loaded.append((item, url))
            }
            let read = loaded
            await MainActor.run {
                // Given up on since: a file on a volume that stopped
                // answering can take for ever, and its message was not
                // made to wait for it.
                guard epoch == (self.attachEpochs[ticket.key] ?? 0) else { return }
                let left = (self.readingAttachments[ticket.key] ?? 1) - 1
                self.readingAttachments[ticket.key] = left > 0 ? left : nil
                self.place(read, for: ticket)
            }
        }
    }

    /// The most bytes of pictures one message carries as pictures. Beyond
    /// it a picture goes as a reference to its file, which Grok reads for
    /// itself: a message has to be built whole in memory, and then again
    /// as text, before any of it can be sent.
    nonisolated static let pictureBudget = 40_000_000

    nonisolated private static func pictureBytes(in items: [PromptAttachment]) -> Int {
        items.reduce(0) { total, item in
            if case .image(_, _, _, let data) = item { return total + data.count }
            return total
        }
    }

    /// Gives up on the files still being read for the message box on
    /// screen. They are not attached, and the message can be sent.
    func stopReadingAttachments() {
        let key = composerKey
        guard readingAttachments[key] != nil else { return }
        attachEpochs[key, default: 0] += 1
        readingAttachments[key] = nil
    }

    /// The most bytes of a picture that are sent as a picture.
    nonisolated private static let pictureLimit = 15_000_000

    /// A file as it is attached: a picture when it is one and small enough,
    /// otherwise a reference to it.
    /// `room` is how many bytes of pictures there is still room for.
    nonisolated private static func attachment(for url: URL, room: Int = pictureLimit) -> PromptAttachment {
        let most = min(pictureLimit, room)
        guard let type = PromptAttachment.imageType(forExtension: url.pathExtension),
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= most,
              let handle = try? FileHandle(forReadingFrom: url) else { return .file(url) }
        defer { try? handle.close() }
        // One byte more than the limit is enough to know it is over it,
        // whatever the size was said to be.
        guard let data = try? handle.read(upToCount: most + 1), !data.isEmpty,
              data.count <= most else { return .file(url) }
        return .image(id: UUID().uuidString, name: url.lastPathComponent, mimeType: type, data: data)
    }

    /// Puts files that have been read into the box they were given to.
    private func place(_ loaded: [(PromptAttachment, URL)], for ticket: ComposerTicket) {
        let composerKey = ticket.key
        // Since they were dropped or chosen, the box's session has come to
        // stand for another copy. They were meant for the first, and are
        // held rather than put in the second one's box.
        let stale = ticket.epoch != (composerEpochs[ticket.key] ?? 0)
        var items = stale ? [] : (attachments[composerKey] ?? [])
        var pictures = Self.pictureBytes(in: items)
        for (read, url) in loaded {
            var item = read
            // Judged again here, against what the box holds now: another
            // lot may have been put in it while these were being read.
            let size = Self.pictureBytes(in: [item])
            if size > 0, pictures + size > Self.pictureBudget { item = .file(url) }
            pictures += Self.pictureBytes(in: [item])
            if case .file = item, items.contains(item) { continue }
            items.append(item)
        }
        if stale {
            guard !items.isEmpty else { return }
            held[composerKey, default: []].append(QueuedMessage(text: "", attachments: items))
            notices[composerKey] = Self.heldForAnotherCopy
            return
        }
        attachments[composerKey] = items.isEmpty ? nil : items
    }

    /// The message box on screen, as it stands now: which box, and which
    /// copy of its session it is for. Taken when files are dropped or
    /// chosen, since they arrive a moment later.
    var composerTicket: ComposerTicket {
        ComposerTicket(key: composerKey, epoch: composerEpochs[composerKey] ?? 0)
    }

    func attach(imageData: Data, name: String) {
        // A pasted picture has no file to refer to instead, so one that
        // would take the message over what it carries is not attached, and
        // the box says so.
        let held = Self.pictureBytes(in: attachments[composerKey] ?? [])
        guard imageData.count <= Self.pictureLimit, held + imageData.count <= Self.pictureBudget else {
            notices[composerKey] = Self.tooManyPictures
            return
        }
        attachments[composerKey, default: []].append(
            .image(id: UUID().uuidString, name: name, mimeType: "image/png", data: imageData)
        )
    }

    static let tooManyPictures = "That picture was not attached. One message carries up to 40 MB of pictures, and this would be more. Send it in a message of its own, or attach it as a file."
    static let keptForRoom = "A message with pictures is kept below, not put in the box: with the pictures already there it would be more than one message carries. Send or clear what is in the box, then choose Edit again."

    func removeAttachment(_ id: String) {
        attachments[composerKey]?.removeAll { $0.id == id }
        if attachments[composerKey]?.isEmpty == true { attachments[composerKey] = nil }
    }

    func pickAttachments() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Attach"
        if let directory = currentProject?.directory { panel.directoryURL = URL(fileURLWithPath: directory) }
        let ticket = composerTicket
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in self?.attach(urls: urls, to: ticket) }
        }
    }

    /// Takes copied files or a copied image off the pasteboard. False when it
    /// holds text or nothing usable, so an ordinary paste goes ahead.
    func attachFromPasteboard() -> Bool {
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            attach(urls: urls)
            return true
        }
        if board.availableType(from: [.string]) != nil { return false }
        guard let image = NSImage(pasteboard: board), let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        attach(imageData: png, name: "Pasted image")
        return true
    }

    // MARK: Context, settings and the system

    /// How full the open session's context window is, once Grok has reported it.
    var contextUsage: (tokens: Int, window: Int)? {
        guard let sessionID = workspace.selectedSessionID,
              let tokens = workspace.transcripts[sessionID]?.contextTokens, tokens > 0 else { return nil }
        let window = selectedModel?.contextWindow ?? contextTokens
        return window > 0 ? (tokens, window) : nil
    }

    /// Changes settings, saves them, and applies whatever follows from the change.
    func updatePreferences(_ change: (inout DeskPreferences) -> Void) {
        let before = preferences
        preferences = preferences.with(change)
        preferences.save(grokHome: home)
        if preferences.colorMode != before.colorMode { applyAppearance() }
        // Before the first list is in, `discover` sees to this itself.
        if preferences.showsHelperSessions != before.showsHelperSessions, ready { rereadSessions() }
        if preferences.keepAwake != before.keepAwake { updateKeepAwake() }
        if preferences.defaultModel != before.defaultModel || preferences.defaultEffort != before.defaultEffort {
            draftControls = preferredControls()
        }
        if preferences.defaultPermissionMode != before.defaultPermissionMode {
            draftMode = preferences.defaultPermissionMode
        }
    }

    func adjustFontSize(by delta: Double) {
        setFontSize(preferences.fontSize + delta)
    }

    /// Grok's defaults with the model and effort chosen in Settings laid over them.
    private func preferredControls() -> Controls {
        var controls = defaultControls
        if let model = models.first(where: { $0.id == preferences.defaultModel }) {
            controls = applying(model, to: controls, keepEffort: true)
        }
        if !preferences.defaultEffort.isEmpty,
           models.first(where: { $0.id == controls.model })?.efforts.contains(where: { $0.id == preferences.defaultEffort }) == true {
            controls.effort = preferences.defaultEffort
        }
        return controls
    }

    private func updateKeepAwake() {
        let wanted = preferences.keepAwake && (!busySessions.isEmpty || !ownTurns.isEmpty)
        if wanted, awakeActivity == nil {
            awakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .userInitiated],
                reason: "Grok is working"
            )
        } else if !wanted, let activity = awakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            awakeActivity = nil
        }
    }

    /// The Dock icon counts the sessions waiting on an answer from you.
    private func updateDockBadge() {
        guard let app = NSApp else { return }
        app.dockTile.badgeLabel = permissions.isEmpty ? nil : String(permissions.count)
    }

    var keepingAwake: Bool { awakeActivity != nil }

    private static func commandsURL(in home: URL) -> URL {
        home.appendingPathComponent("grok-desk", isDirectory: true).appendingPathComponent("commands.json")
    }

    /// Grok lists its slash commands only once a session is running, so the
    /// last list is kept for the message box of a session not yet started.
    private static func cachedCommands(in home: URL) -> [SlashCommand] {
        guard let data = try? Data(contentsOf: commandsURL(in: home)) else { return [] }
        return (try? JSONDecoder().decode([SlashCommand].self, from: data)) ?? []
    }

    private func cacheCommands() {
        let url = Self.commandsURL(in: home)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(commands).write(to: url, options: .atomic)
    }

    private func watchUsage() {
        guard !didWatchUsage else { return }
        didWatchUsage = true
        #if DEBUG
        if let percent = DebugFlags.usagePercent {
            usage = PlanUsage(percent: percent, periodEnd: Date().addingTimeInterval(4 * 86_400 + 6 * 3_600), label: "")
            return
        }
        #endif
        Task {
            while !Task.isCancelled {
                let next = await UsageService.load(grokHome: home)
                if let next {
                    usage = next
                    usageUnavailable = false
                } else if usage == nil {
                    usageUnavailable = true
                }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    private func writeLog() {
        // Building the report renders every open transcript, so only do it when asked.
        guard let path = ProcessInfo.processInfo.environment["GROK_DESK_LOG"], !path.isEmpty else { return }
        let report = LaunchReport.make(from: workspace)
        try? report.text.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
        fputs(report.text + "\n", stdout)
        fflush(stdout)
    }
}

/// One running `grok agent stdio` process and the session it serves.
private final class AgentLink: @unchecked Sendable {
    let client = ACPClient()
    /// Empty until Grok has created the session. Used on the main actor only.
    var sessionID: String
    /// Open while updates from the agent should reach the transcript.
    let gate = LockedFlag()
    /// What the agent has streamed and the window has not yet shown.
    let tray = UpdateTray()
    /// The turn Grok began itself that this agent is now running, and
    /// whether Stop has been pressed on it. Used on the main actor only.
    var ownTurn: String?
    var ownTurnStopped = false
    /// Replaced on purpose, for a change of permission mode. Used on the main actor only.
    var dismissed = false
    /// What it has sent lately while no turn asked for here was running,
    /// and since when. Used on the main actor only.
    var latePieces = 0
    var lateBytes = 0
    var lateSince: Date?

    init(sessionID: String) {
        self.sessionID = sessionID
    }
}

/// Streamed pieces on their way from the agent's read queue to the window.
///
/// Four things keep this from growing without limit. Two pieces of the
/// same running text become one longer piece, up to a size, so a flood of
/// words is few entries. The window takes a bounded helping at a time. The
/// tray holds no more than a number of pieces and no more than a number of
/// bytes. And when it is full the thread that reads the agent waits for
/// room, for as long as the agent is being listened to, so the agent's pipe
/// fills and the agent itself is slowed, with nothing dropped.
private final class UpdateTray: @unchecked Sendable {
    /// The most the window takes in one go.
    static let helping = 1000
    /// More than this waiting means the window is not keeping up.
    static let limit = 5000
    /// The same, in bytes of what is waiting.
    static let byteLimit = 32 * 1_048_576
    /// Running text is joined into pieces no longer than about this.
    static let joinLimit = 64 * 1024

    private let condition = NSCondition()
    private var waiting: [[String: Any]] = []
    /// About how many bytes each waiting piece holds.
    private var weights: [Int] = []
    private var bytes = 0
    /// True while someone is on the way to take what is here.
    private var expected = false

    /// How many pieces are waiting.
    var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return waiting.count
    }

    /// Adds a piece. True when someone has to be sent to take it. While the
    /// tray is full this waits for room, looking now and then at `wanted`:
    /// once that is false nobody is going to show the piece, and it is
    /// dropped rather than waited with.
    func add(_ update: [String: Any], while wanted: () -> Bool) -> Bool {
        let weight = Self.weight(update)
        condition.lock()
        defer { condition.unlock() }
        // A piece bigger than the whole allowance still goes in once the
        // tray is empty: `bytes` is then nothing.
        while waiting.count >= Self.limit || bytes >= Self.byteLimit {
            guard wanted() else { return false }
            _ = condition.wait(until: Date().addingTimeInterval(0.1))
        }
        if join(update, weight) {
            bytes += weight
            weights[weights.count - 1] += weight
        } else {
            waiting.append(update)
            weights.append(weight)
            bytes += weight
        }
        if expected { return false }
        expected = true
        return true
    }

    /// Takes up to `most` pieces, oldest first. `more` is true when some are
    /// left, and whoever took these must come back for them. `weights` is
    /// about how many bytes each one holds.
    func take(_ most: Int) -> (updates: [[String: Any]], more: Bool, weights: [Int]) {
        condition.lock()
        defer { condition.unlock() }
        let count = min(most, waiting.count)
        let taken = Array(waiting.prefix(count))
        waiting.removeFirst(count)
        let taking = Array(weights.prefix(count))
        bytes -= taking.reduce(0, +)
        weights.removeFirst(count)
        let more = !waiting.isEmpty
        if !more { expected = false }
        condition.broadcast()
        return (taken, more, taking)
    }

    /// Throws away what is waiting. For when there is no window left to show it.
    func discard() {
        condition.lock()
        waiting.removeAll()
        weights.removeAll()
        bytes = 0
        expected = false
        condition.broadcast()
        condition.unlock()
    }

    /// Adds the words of a piece of running text to the piece before it,
    /// when that is more of the same text and not yet long. The conversation
    /// comes out the same either way: it joins them itself.
    private func join(_ update: [String: Any], _ weight: Int) -> Bool {
        guard let kind = update["sessionUpdate"] as? String,
              kind == "agent_message_chunk" || kind == "agent_thought_chunk",
              let content = update["content"] as? [String: Any], (content["type"] as? String) == "text",
              let text = content["text"] as? String,
              var last = waiting.last, (last["sessionUpdate"] as? String) == kind,
              (weights.last ?? 0) + weight <= Self.joinLimit,
              var lastContent = last["content"] as? [String: Any], (lastContent["type"] as? String) == "text",
              let lastText = lastContent["text"] as? String else { return false }
        lastContent["text"] = lastText + text
        last["content"] = lastContent
        // The size of the context is the size after the newest piece.
        if let meta = update["_meta"] { last["_meta"] = meta }
        waiting[waiting.count - 1] = last
        return true
    }

    /// About how many bytes a piece holds: its text, counted, and a little
    /// for everything else.
    static func weight(_ value: Any) -> Int {
        switch value {
        case let text as String:
            return text.utf8.count + 16
        case let object as [String: Any]:
            return object.reduce(16) { $0 + $1.key.utf8.count + weight($1.value) }
        case let list as [Any]:
            return list.reduce(16) { $0 + weight($1) }
        default:
            return 16
        }
    }
}

/// Carries a JSON payload from the agent's read queue to the main queue.
private struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
}

/// The ids of the turns this app's agents have run, by session. Written on
/// the threads that read the agents and read on the main thread. It keeps
/// the newest five thousand for each session. Older turns lie behind the
/// point the history has been read up to, which is moved on at the end of
/// every turn, Grok's own included, and are never asked about again. An
/// agent speaks only for the session it was given (`ACPClient` sees to
/// that), so there is one entry for each session an agent has run here.
private final class PromptLedger: @unchecked Sendable {
    static let most = 5000
    private let lock = NSLock()
    private var bySession: [String: (order: [String], known: Set<String>)] = [:]

    func note(_ id: String, in sessionID: String) {
        lock.lock()
        defer { lock.unlock() }
        var entry = bySession[sessionID] ?? ([], [])
        guard entry.known.insert(id).inserted else { return }
        entry.order.append(id)
        if entry.order.count > Self.most { entry.known.remove(entry.order.removeFirst()) }
        bySession[sessionID] = entry
    }

    func ids(in sessionID: String) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return bySession[sessionID]?.known ?? []
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
