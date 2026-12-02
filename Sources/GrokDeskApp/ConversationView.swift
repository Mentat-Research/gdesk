import AppKit
import GrokDeskCore
import SwiftUI

/// The main pane: a title strip, then either an open session or a new one.
struct ConversationView: View {
    @ObservedObject var model: AppModel
    let chrome: ChromeMetrics

    @Environment(\.deskStyle) private var style

    private var palette: DeskPalette { style.palette }
    private var sidebarHidden: Bool { model.preferences.sidebarHidden }

    var body: some View {
        // Searched once per pass and shared by the title strip and the conversation.
        let hits = model.findHits
        VStack(spacing: 0) {
            header(matches: hits.count)
            if let sessionID = model.workspace.selectedSessionID {
                TranscriptView(
                    sessionID: sessionID,
                    blocks: model.selectedTranscript.blocks,
                    sending: model.isBusy(sessionID),
                    asking: model.permissions[sessionID] != nil,
                    loading: model.isLoading(sessionID),
                    unreadable: model.suspect.contains(sessionID),
                    opensWork: model.preferences.expandsWork,
                    found: Set(hits),
                    current: hits.indices.contains(model.findIndex) ? hits[model.findIndex] : hits.first,
                    canEdit: !model.isBusy(sessionID) && !model.rewinding.contains(sessionID)
                        && model.folderProblem == nil && !model.suspect.contains(sessionID),
                    onEdit: { model.askToEdit($0) },
                    style: style
                )
                .equatable()
                .overlay(alignment: .top) { fade(from: .top) }
                .overlay(alignment: .bottom) { fade(from: .bottom) }
                dock
            } else {
                draft
            }
        }
        .background(palette.canvas)
    }

    // MARK: Title strip

    private func header(matches: Int) -> some View {
        HStack(spacing: 2) {
            if sidebarHidden {
                Color.clear
                    .frame(width: max(chrome.leadingInset - 10, 0), height: 1)
                IconButton(symbol: "sidebar.left", help: "Show Sidebar") { model.toggleSidebar() }
                    .accessibilityIdentifier(RPC.text("sidebar-toggle"))
                IconButton(symbol: "square.and.pencil", help: "New Session") { model.startDraft() }
            }
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(verbatim: model.selectedTitle)
                    .font(.ui(13, .semibold))
                    .foregroundStyle(palette.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contextMenu {
                        if let sessionID = model.workspace.selectedSessionID {
                            SessionMenu(model: model, sessionID: sessionID)
                        }
                    }
                if let project = model.currentProject {
                    Text(verbatim: project.name)
                        .font(.ui(12))
                        .foregroundStyle(palette.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                        .help(project.directory)
                }
                if let branch = model.selectedSession?.branch, !branch.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 9.5, weight: .medium))
                        Text(verbatim: branch)
                            .font(.ui(11.5))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.tertiary)
                    .fixedSize()
                    .help("The git branch this session last ran on")
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Branch \(branch)")
                }
            }
            .padding(.leading, sidebarHidden ? 8 : 14)
            Spacer(minLength: 12)
            if model.findShown, model.workspace.selectedSessionID != nil {
                // In the title strip, so it never sits on top of the text it found.
                FindBar(model: model, count: matches)
                    .padding(.trailing, 6)
            }
            if model.workspace.selectedSessionID != nil {
                ChangesButton(files: model.selectedTranscript.changedFiles)
            }
            if sidebarHidden {
                IconButton(symbol: "gearshape", help: "Settings") { model.showingSettings = true }
                    .accessibilityIdentifier(RPC.text("settings-button"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: WindowChrome.stripHeight)
        .background(WindowDragArea())
    }

    private func fade(from edge: VerticalEdge) -> some View {
        LinearGradient(
            colors: [palette.canvas, palette.canvas.opacity(0)],
            startPoint: edge == .top ? .top : .bottom,
            endPoint: edge == .top ? .bottom : .top
        )
        .frame(height: 16)
        .allowsHitTesting(false)
    }

    // MARK: Open session

    private var dock: some View {
        VStack(spacing: 10) {
            if let permission = model.currentPermission {
                PermissionCard(
                    permission: permission,
                    waiting: model.waitingPermissions,
                    decide: { model.decide(optionID: $0) },
                    stop: { model.stop() }
                )
                // A card belongs to one request in one session. Two agents
                // number their requests alike, so the number alone does not
                // say which request this is; and what the card remembers
                // (that the whole text was opened) must not pass from one
                // request to the next.
                .id("\(model.workspace.selectedSessionID ?? "")|\(permission.requestID)|\(permission.toolCallID)|\(permission.input.hashValue)")
            }
            if let plan = activePlan {
                PlanStrip(items: plan)
            }
            if let sessionID = model.workspace.selectedSessionID, let waiting = model.queued[sessionID], !waiting.isEmpty {
                QueueList(messages: waiting) { model.removeQueued($0, from: sessionID) }
            }
            if let sessionID = model.workspace.selectedSessionID, let kept = model.held[sessionID], !kept.isEmpty {
                HeldList(
                    messages: kept,
                    canSend: model.folderProblem == nil,
                    send: { model.sendHeld(in: sessionID) },
                    edit: { model.editHeld($0, in: sessionID) },
                    remove: { model.removeHeld($0, from: sessionID) }
                )
            }
            setupNotice
            folderNotice
            statusLine
            ComposerView(model: model, placeholder: model.canStop ? "Queue a message for Grok…" : "Reply to Grok…")
            UsageStrip(model: model)
        }
        .frame(maxWidth: Layout.column)
        .padding(.horizontal, Layout.gutter)
        .padding(.top, 2)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    /// The plan Grok is working through right now, while it still has steps left.
    private var activePlan: [PlanItem]? {
        guard model.canStop,
              let entry = model.selectedTranscript.entries.last(where: { $0.kind == .plan }) else { return nil }
        let items = PlanItem.parse(entry.text)
        return items.contains { !$0.isDone } ? items : nil
    }

    @ViewBuilder
    private var statusLine: some View {
        if !model.currentNotice.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                Text(verbatim: model.currentNotice)
                    .font(.ui(12))
                    .lineLimit(3)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .foregroundStyle(palette.secondary)
            .padding(.horizontal, 4)
            .accessibilityIdentifier(RPC.text("session-notice"))
        }
        if !model.currentStatus.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                Text(verbatim: model.currentStatus)
                    .font(.ui(12))
                    .lineLimit(3)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .foregroundStyle(palette.danger)
            .padding(.horizontal, 4)
        }
    }

    // MARK: New session

    private var draft: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            VStack(spacing: 28) {
                VStack(spacing: 16) {
                    LogoMark(size: 44)
                    Text(model.currentIsBusy ? "Starting the session…" : "What should we build?")
                        .font(.system(size: 30, weight: .regular, design: style.serif ? .serif : .default))
                        .foregroundStyle(palette.primary)
                }
                VStack(spacing: 10) {
                    setupNotice
                    folderNotice
                    statusLine
                    ComposerView(model: model, placeholder: "Describe a task for Grok…", showsProject: true)
                    UsageStrip(model: model)
                }
            }
            .frame(maxWidth: 700)
            .padding(.horizontal, Layout.gutter)
            Spacer(minLength: 20)
            Color.clear.frame(height: 56)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Find in the open conversation: what to look for, how many places have it, and a way through them.
struct FindBar: View {
    @ObservedObject var model: AppModel
    let count: Int

    @Environment(\.deskStyle) private var style
    @FocusState private var focused: Bool

    private var tally: String {
        if model.findQuery.isEmpty { return "" }
        if count == 0 { return "No matches" }
        return "\(min(model.findIndex, count - 1) + 1) of \(count)"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        HStack(spacing: 2) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(style.palette.tertiary)
                .padding(.leading, 6)
                .accessibilityHidden(true)
            TextField("", text: $model.findQuery, prompt: Text("Find in conversation").foregroundColor(style.palette.tertiary))
                .textFieldStyle(.plain)
                .font(.ui(13))
                .foregroundStyle(style.palette.primary)
                .tint(style.palette.accent)
                .frame(width: 180)
                .focused($focused)
                .accessibilityLabel("Find in conversation")
                .accessibilityIdentifier(RPC.text("find-field"))
                .onKeyPress(.return, phases: .down) { press in
                    model.stepFind(press.modifiers.contains(.shift) ? -1 : 1)
                    return .handled
                }
                .onKeyPress(.escape, phases: .down) { _ in
                    model.closeFind()
                    return .handled
                }
            Text(verbatim: tally)
                .font(.ui(11.5).monospacedDigit())
                .foregroundStyle(count == 0 ? style.palette.tertiary : style.palette.secondary)
                .frame(minWidth: 62, alignment: .trailing)
                .accessibilityIdentifier(RPC.text("find-count"))
            IconButton(symbol: "chevron.up", size: 11, help: "Previous match") { model.stepFind(-1) }
            IconButton(symbol: "chevron.down", size: 11, help: "Next match") { model.stepFind(1) }
            IconButton(symbol: "xmark", size: 11, help: "Close") { model.closeFind() }
        }
        .padding(.horizontal, 3)
        .frame(height: 34)
        .background(shape.fill(style.palette.field))
        .overlay(shape.strokeBorder(focused ? style.palette.borderStrong : style.palette.border, lineWidth: 1))
        .onAppear {
            focused = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { focused = true }
        }
        .onChange(of: model.findQuery) { _, _ in model.findIndex = 0 }
        .accessibilityIdentifier(RPC.text("find-bar"))
    }
}

/// A quiet menu button: a label and a chevron that tint on hover.
struct PickerPill<Content: View>: View {
    let title: String
    var symbol: String?
    /// What the pill chooses, for VoiceOver: it then reads "Model, Grok 4.7"
    /// where the screen shows only "Grok 4.7".
    var name = ""
    @ViewBuilder var content: () -> Content

    @Environment(\.deskStyle) private var style
    @State private var hovering = false

    var body: some View {
        Menu {
            content()
        } label: {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11, weight: .medium))
                }
                Text(verbatim: title)
                    .font(.ui(12, .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .opacity(0.7)
            }
            .foregroundStyle(hovering ? style.palette.primary : style.palette.secondary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering ? style.palette.hover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .accessibilityLabel(name.isEmpty ? title : name)
        .accessibilityValue(name.isEmpty ? "" : title)
    }
}

extension ConversationView {
    /// Shown when the folder a message would run in is not on disk any more.
    @ViewBuilder
    fileprivate var folderNotice: some View {
        if let problem = model.folderProblem {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "questionmark.folder.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.accent)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text("This folder is missing")
                        .font(.ui(13, .semibold))
                        .foregroundStyle(palette.primary)
                    Text(verbatim: problem)
                        .font(.ui(12.5))
                        .foregroundStyle(palette.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 6) {
                    // Where the folder went is the usual fix; looking again is for a disk that was plugged back in.
                    Button("Add Project…") { model.pickFolder() }
                        .buttonStyle(QuietButtonStyle())
                    Button("Check Again") { model.checkFolders() }
                        .buttonStyle(QuietButtonStyle())
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.elevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )
            .accessibilityIdentifier(RPC.text("folder-notice"))
        }
    }

    /// Shown when Grok is not there to talk to, with what to do about it.
    @ViewBuilder
    fileprivate var setupNotice: some View {
        SetupGuide(model: model)
    }
}

/// The plan Grok is working through, kept in view above the message box.
private struct PlanStrip: View {
    let items: [PlanItem]

    @Environment(\.deskStyle) private var style
    @State private var open = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let current = items.first(where: \.isActive) ?? items.first { !$0.isDone }
        VStack(alignment: .leading, spacing: 8) {
            Button { open.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checklist")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(style.palette.accent)
                    Text("Plan")
                        .font(.ui(12, .semibold))
                        .foregroundStyle(style.palette.secondary)
                    Text("\(items.filter(\.isDone).count) of \(items.count)")
                        .font(.ui(12).monospacedDigit())
                        .foregroundStyle(style.palette.tertiary)
                    if !open, let current {
                        Text(Inline.render(current.text, style: style, size: 12.5))
                            .font(.ui(12.5))
                            .foregroundStyle(style.palette.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(style.palette.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ForEach(items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Image(systemName: item.isDone ? "checkmark.circle.fill" : (item.isActive ? "smallcircle.filled.circle" : "circle"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(item.isActive ? style.palette.accent : style.palette.tertiary)
                            .frame(width: 14)
                            .accessibilityLabel(item.isDone ? "Done" : (item.isActive ? "In progress" : "To do"))
                        Text(Inline.render(item.text, style: style, size: 12.5))
                            .font(.ui(12.5, item.isActive ? .medium : .regular))
                            .foregroundStyle(item.isDone ? style.palette.secondary : style.palette.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(style.palette.elevated))
        .overlay(shape.strokeBorder(style.palette.hairline, lineWidth: 1))
        .accessibilityIdentifier(RPC.text("plan-strip"))
    }
}

/// Messages typed while Grok was working. Each goes when the turn before it ends.
/// Messages that were queued when a turn was stopped or failed. Each stays as
/// it was written, to be sent after all, changed, or dropped.
private struct HeldList: View {
    let messages: [QueuedMessage]
    let canSend: Bool
    let send: () -> Void
    let edit: (UUID) -> Void
    let remove: (UUID) -> Void

    @Environment(\.deskStyle) private var style

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(messages.count == 1 ? "1 message was not sent" : "\(messages.count) messages were not sent")
                    .font(.ui(12, .medium))
                    .foregroundStyle(style.palette.secondary)
                Spacer(minLength: 0)
                Button(messages.count == 1 ? "Send It" : "Send Them", action: send)
                    .buttonStyle(QuietButtonStyle())
                    .disabled(!canSend)
                    .help("Send, oldest first, as you wrote them")
                    .accessibilityIdentifier(RPC.text("send-held"))
            }
            .padding(.leading, 4)
            ForEach(messages) { message in
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(style.palette.tertiary)
                        .accessibilityHidden(true)
                    Text(verbatim: message.text.isEmpty
                        ? message.attachments.map(\.name).joined(separator: ", ")
                        : message.text.replacingOccurrences(of: "\n", with: " "))
                        .font(.ui(12.5))
                        .foregroundStyle(style.palette.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !message.text.isEmpty, !message.attachments.isEmpty {
                        Text("+\(message.attachments.count)")
                            .font(.ui(11).monospacedDigit())
                            .foregroundStyle(style.palette.tertiary)
                    }
                    Spacer(minLength: 0)
                    Button { edit(message.id) } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(style.palette.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Move to the message box to change it")
                    .accessibilityLabel("Edit unsent message")
                    Button { remove(message.id) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(style.palette.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Discard")
                    .accessibilityLabel("Discard unsent message")
                }
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(style.palette.field)
                )
                .help("Not sent. Grok was stopped before this went out.")
            }
        }
        .accessibilityIdentifier(RPC.text("held"))
    }
}

private struct QueueList: View {
    let messages: [QueuedMessage]
    let remove: (UUID) -> Void

    @Environment(\.deskStyle) private var style

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(messages) { message in
                HStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(style.palette.tertiary)
                    Text(verbatim: message.text.isEmpty
                        ? message.attachments.map(\.name).joined(separator: ", ")
                        : message.text.replacingOccurrences(of: "\n", with: " "))
                        .font(.ui(12.5))
                        .foregroundStyle(style.palette.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !message.text.isEmpty, !message.attachments.isEmpty {
                        Text("+\(message.attachments.count)")
                            .font(.ui(11).monospacedDigit())
                            .foregroundStyle(style.palette.tertiary)
                    }
                    Spacer(minLength: 0)
                    Button { remove(message.id) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(style.palette.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Remove from the queue")
                    .accessibilityLabel("Remove queued message")
                }
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(style.palette.field)
                )
                .help("Queued. It is sent when Grok finishes this turn.")
            }
        }
        .accessibilityIdentifier(RPC.text("queue"))
    }
}

/// The files Grok has changed in this session.
private struct ChangesButton: View {
    let files: [String]

    @Environment(\.deskStyle) private var style
    @State private var shown = false
    @State private var hovering = false

    var body: some View {
        if !files.isEmpty {
            Button { shown.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plusminus")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(files.count == 1 ? "1 file" : "\(files.count) files")
                        .font(.ui(12, .medium))
                }
                .foregroundStyle(hovering ? style.palette.primary : style.palette.secondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering ? style.palette.hover : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Files Grok changed in this session")
            .accessibilityIdentifier(RPC.text("changes-button"))
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(files, id: \.self) { path in
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                            } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: URL(fileURLWithPath: path).lastPathComponent)
                                        .font(.ui(12.5, .medium))
                                        .foregroundStyle(style.palette.primary)
                                    Text(verbatim: URL(fileURLWithPath: path).deletingLastPathComponent().path)
                                        .font(.ui(11))
                                        .foregroundStyle(style.palette.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Show in Finder")
                        }
                    }
                    .padding(6)
                }
                .frame(width: 340)
                .frame(maxHeight: 320)
                .background(style.palette.elevated)
            }
        }
    }
}

// MARK: Usage

/// Plan usage and the time until it resets. Always on screen.
struct UsageStrip: View {
    @ObservedObject var model: AppModel
    @Environment(\.deskStyle) private var style

    var body: some View {
        // Nothing to say about an account nobody is signed in to.
        if model.grokInstalled && model.signedIn { strip }
    }

    private var strip: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 8) {
                if let usage = model.usage {
                    meter(usage.percent)
                    Text(verbatim: "\(usage.percentText) used")
                        .foregroundStyle(style.palette.secondary)
                    Text(verbatim: "·")
                    Text(verbatim: usage.remaining(at: context.date))
                } else {
                    Text(model.usageUnavailable ? "Usage unavailable" : "Checking usage…")
                }
            }
            .font(.ui(11.5).monospacedDigit())
            .foregroundStyle(style.palette.tertiary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier(RPC.text("usage-strip"))
    }

    private func meter(_ percent: Double) -> some View {
        let width: CGFloat = 52
        let fraction = min(1, max(0, percent / 100))
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(style.palette.selected)
            Capsule()
                .fill(percent >= 90 ? style.palette.danger : style.palette.accent)
                .frame(width: max(4, width * fraction))
        }
        .frame(width: width, height: 4)
    }
}

// MARK: Permission

/// Grok asking before it acts. Nothing runs until one of the buttons is pressed.
struct PermissionCard: View {
    let permission: PermissionRequest
    /// How many more requests in this session are waiting behind this one.
    var waiting = 0
    /// Called with the id of the option that was chosen.
    let decide: (String) -> Void
    /// Ends the turn. The way out when Grok offers no answer that says no.
    var stop: () -> Void = {}

    /// What is being approved is shown whole. These only bound how much text
    /// the card itself will lay out. Past them the card says so, opens the
    /// rest in a window of its own, and takes no approval until that has been
    /// opened: nothing is allowed on the strength of part of it.
    private static let previewLines = 3000
    private static let previewCharacters = 150_000
    /// The tallest the preview grows before it scrolls.
    private static let previewHeight: CGFloat = 250

    @Environment(\.deskStyle) private var style
    @State private var showingWhole = false
    /// The request whose whole text has been opened.
    @State private var openedWhole = ""

    private var palette: DeskPalette { style.palette }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let subject = self.subject
        // Approving waits until everything being approved has been put in front of the reader.
        let mustOpen = subject?.cut == true && openedWhole != permission.requestID
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.accent)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(palette.accent.opacity(0.16)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: question)
                        .font(.ui(14, .semibold))
                        .foregroundStyle(palette.primary)
                    Text(waiting > 0
                        ? "Grok is waiting for permission, with \(waiting) more \(waiting == 1 ? "request" : "requests") after this one."
                        : "Grok is waiting for permission. It will not continue until you answer.")
                        .font(.ui(12.5))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let subject {
                let preview = subject.shown
                // All of it, not the first few lines: what matters in a long
                // command is often at the end. Short ones take the room they
                // need, long ones scroll.
                ViewThatFits(in: .vertical) {
                    previewText(preview)
                    ScrollView(.vertical) { previewText(preview) }
                        .accessibilityIdentifier(RPC.text("permission-preview-scroll"))
                }
                .frame(maxHeight: Self.previewHeight)
                // As tall as what it shows, up to that limit, whatever room the
                // rest of the window would otherwise hand it.
                .fixedSize(horizontal: false, vertical: true)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(palette.code)
                )
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                if subject.cut {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(mustOpen
                            ? "This is too long to show here in full. Open all of it before you allow it."
                            : "This is too long to show here in full.")
                            .font(.ui(11.5))
                            .foregroundStyle(mustOpen ? palette.danger : palette.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(RPC.text("permission-preview-cut"))
                        Spacer(minLength: 0)
                        Button("Show All of It") {
                            openedWhole = permission.requestID
                            showingWhole = true
                        }
                        .buttonStyle(QuietButtonStyle())
                        .accessibilityIdentifier(RPC.text("permission-show-all"))
                    }
                } else if subject.lines > 12 {
                    Text("\(subject.lines) lines. Scroll to read all of it before you answer.")
                        .font(.ui(11.5))
                        .foregroundStyle(palette.tertiary)
                        .accessibilityIdentifier(RPC.text("permission-preview-length"))
                }
            }
            // Side by side when the answers fit, stacked when they do not.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    buttons(allowing: !mustOpen)
                }
                VStack(alignment: .trailing, spacing: 8) {
                    buttons(allowing: !mustOpen)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .sheet(isPresented: $showingWhole) {
            WholeTextSheet(title: question, text: subject?.whole ?? "") { showingWhole = false }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            shape
                .fill(palette.elevated)
                .shadow(color: palette.shadow, radius: 16, x: 0, y: 6)
        )
        .overlay(shape.strokeBorder(palette.border, lineWidth: 1))
        .accessibilityIdentifier(RPC.text("permission-prompt"))
    }

    /// Every answer Grok offers. Rejections first, then standing approvals, and
    /// last the one-time approval, which is the default: Return allows this one
    /// action and nothing more. Escape rejects. `allowing` is false while part
    /// of what is being asked about has not been put in front of the reader:
    /// the answers that say yes are then switched off, Return included.
    @ViewBuilder
    private func buttons(allowing: Bool) -> some View {
        let ordered = permission.options.filter { !$0.allows }
            + permission.options.filter { $0.allows && $0.isStanding }
            + permission.options.filter { $0.allows && !$0.isStanding }
        let primary = permission.optionID(allow: true)
        let cancel = permission.optionID(allow: false)
        if cancel == nil {
            // Grok offered no way to say no. Escape must not land on an approval,
            // so it stops the turn instead.
            Button("Stop Grok") { stop() }
                .buttonStyle(QuietButtonStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(RPC.text("permission-stop"))
        }
        ForEach(ordered, id: \.optionId) { option in
            if option.optionId == primary {
                Button(label(option)) { decide(option.optionId) }
                    .buttonStyle(InkButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!allowing)
            } else if option.optionId == cancel {
                Button(label(option)) { decide(option.optionId) }
                    .buttonStyle(QuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
            } else {
                Button(label(option)) { decide(option.optionId) }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(option.allows && !allowing)
            }
        }
    }

    private func label(_ option: PermissionOption) -> String {
        if !option.name.isEmpty { return option.name }
        switch option.kind {
        case "allow_once": return "Allow"
        case "allow_always": return "Always allow"
        case "reject_always": return "Always deny"
        case "reject_once": return "Deny"
        // An answer of a kind this app does not know is shown as what it is.
        default: return option.kind.isEmpty ? option.optionId : option.kind
        }
    }

    private var question: String {
        let shown = ToolPresentation.make(title: permission.title, kind: "", input: permission.input)
        switch shown.category {
        case .execute: return "Allow Grok to run this command?"
        case .edit: return "Allow Grok to change this file?"
        case .read: return "Allow Grok to read this file?"
        case .fetch: return "Allow Grok to open this page?"
        default: return permission.title.isEmpty ? "Allow this action?" : "Allow “\(shown.verb)”?"
        }
    }

    /// What is being asked about: as much as the card lays out, and all of it.
    private struct Subject {
        var shown: AttributedString
        var whole: String
        /// True when `shown` stops short of `whole`.
        var cut: Bool
        var lines: Int
    }

    /// What is about to happen: the command, or the file and what goes into it.
    private var subject: Subject? {
        func make(_ shown: AttributedString, whole: String, cut: Bool) -> Subject {
            Subject(
                shown: shown, whole: whole, cut: cut,
                lines: shown.characters.reduce(1) { $1.isNewline ? $0 + 1 : $0 }
            )
        }
        func plain(_ text: String) -> Subject {
            var value = AttributedString(
                ToolPreview.clip(text, lines: Self.previewLines, characters: Self.previewCharacters)
            )
            value.foregroundColor = palette.primary
            return make(value, whole: text, cut: isCut(text))
        }
        guard let data = permission.input.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return permission.input.isEmpty ? nil : plain(permission.input)
        }
        if let command = object["command"] as? String, !command.isEmpty { return plain(command) }
        if let change = ToolPreview.change(
            object, palette: palette, lines: Self.previewLines, characters: Self.previewCharacters
        ) {
            let old = object["old_string"] as? String
            let new = (object["new_string"] as? String) ?? (object["content"] as? String)
            return make(
                change,
                whole: ToolPreview.wholeChange(object),
                cut: [old, new].contains { $0.map(isCut) ?? false }
            )
        }
        for key in ["target_file", "file_path", "path", "url"] {
            if let value = object[key] as? String, !value.isEmpty { return plain(value) }
        }
        return object.isEmpty ? nil : plain(permission.input)
    }

    private func isCut(_ text: String) -> Bool {
        ToolPreview.isCut(text, lines: Self.previewLines, characters: Self.previewCharacters)
    }

    private func previewText(_ preview: AttributedString) -> some View {
        Text(preview)
            .font(.code(12))
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The whole of what a permission request is about, when it is too long for
/// the card. A plain text view: it lays out only what is on screen, so the
/// length of the text does not matter.
private struct WholeTextSheet: View {
    let title: String
    let text: String
    let done: () -> Void

    @Environment(\.deskStyle) private var style

    private var lines: Int {
        text.reduce(1) { $1.isNewline ? $0 + 1 : $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title)
                .font(.ui(14, .semibold))
                .foregroundStyle(style.palette.primary)
            WholeText(text: text)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityIdentifier(RPC.text("permission-whole-text"))
            HStack {
                Text("\(lines.formatted()) lines, \(text.count.formatted()) characters")
                    .font(.ui(11.5).monospacedDigit())
                    .foregroundStyle(style.palette.tertiary)
                Spacer()
                Button("Done") { done() }
                    .buttonStyle(InkButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier(RPC.text("permission-whole-done"))
            }
        }
        .padding(18)
        .frame(minWidth: 620, idealWidth: 760, minHeight: 420, idealHeight: 560)
        .background(style.palette.elevated)
    }
}

private struct WholeText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textContainerInset = NSSize(width: 10, height: 10)
        view.layoutManager?.allowsNonContiguousLayout = true
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }
}
