import AppKit
import GrokDeskCore
import SwiftUI
import UniformTypeIdentifiers

/// Pinned sessions, then projects and their sessions, then what has been archived.
struct SidebarView: View {
    @ObservedObject var model: AppModel
    let chrome: ChromeMetrics

    @Environment(\.deskStyle) private var style
    @State private var showingAll: Set<String> = []

    /// Sessions shown per project before "Show more".
    private static let visibleLimit = 6

    private var palette: DeskPalette { style.palette }

    private var searching: Bool {
        !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                Spacer(minLength: chrome.leadingInset)
                IconButton(symbol: "magnifyingglass", help: "Go to Session (⌘K)") { model.quickOpenShown = true }
                    .accessibilityIdentifier(RPC.text("quick-open"))
                IconButton(symbol: "sidebar.left", help: "Hide Sidebar") { model.toggleSidebar() }
                    .accessibilityIdentifier(RPC.text("sidebar-toggle"))
            }
            .padding(.trailing, 10)
            .frame(height: WindowChrome.stripHeight)
            .background(WindowDragArea())

            VStack(spacing: 1) {
                NavRow(symbol: "square.and.pencil", title: "New session") { model.startDraft() }
                NavRow(symbol: "folder.badge.plus", title: "Add project") { model.pickFolder() }
            }
            .padding(.horizontal, 8)

            searchField
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 2)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        let pinned = model.pinnedSessions
                        let projects = model.visibleProjects
                        let archived = model.archivedSessions
                        if pinned.isEmpty, projects.isEmpty, archived.isEmpty || !searching {
                            Text(searching ? "No matches" : "No projects")
                                .font(.ui(12))
                                .foregroundStyle(palette.tertiary)
                                .padding(.horizontal, 10)
                                .padding(.top, 16)
                        }
                        if !pinned.isEmpty {
                            SectionLabel(symbol: "pin.fill", title: "Pinned")
                                .padding(.top, 14)
                            ForEach(pinned) { session in
                                sessionRow(session, reorders: false)
                            }
                        }
                        ForEach(projects) { project in
                            projectBlock(project)
                        }
                        if !archived.isEmpty {
                            archivedBlock(archived)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 14)
                }
                .accessibilityIdentifier(RPC.text("project-list"))
                .onAppear {
                    // Bring the open session into view; it can be far down a long list.
                    guard let selected = model.workspace.selectedSessionID else { return }
                    DispatchQueue.main.async { proxy.scrollTo(selected, anchor: .center) }
                }
            }

            Rectangle()
                .fill(palette.hairline)
                .frame(height: 1)
            NavRow(symbol: "gearshape", title: "Settings") { model.showingSettings = true }
                .accessibilityIdentifier(RPC.text("settings-button"))
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
        }
        .background(palette.sidebar)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.tertiary)
                .accessibilityHidden(true)
            TextField("Search", text: $model.searchQuery)
                .accessibilityLabel("Search sessions")
                .textFieldStyle(.plain)
                .font(.ui(13))
                .foregroundStyle(palette.primary)
                .accessibilityIdentifier(RPC.text("search-field"))
            if !model.searchQuery.isEmpty {
                Button { model.searchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(palette.field)
        )
    }

    @ViewBuilder
    private func projectBlock(_ project: Project) -> some View {
        let collapsed = model.preferences.isCollapsed(project.directory)
        let missing = model.missingFolders.contains(project.directory)
        ProjectHeader(
            name: project.name,
            path: project.directory,
            collapsed: collapsed,
            count: project.sessions.count,
            missing: missing,
            toggle: { model.toggleProject(project.directory) },
            add: { model.startDraft(in: project.directory) }
        )
        .padding(.top, 14)
        .contextMenu {
            Button("New Session Here") { model.startDraft(in: project.directory) }
                .disabled(missing)
            Button("Show in Finder") { model.revealInFinder(project.directory) }
                .disabled(missing)
            Button("Open in Terminal") { model.openInTerminal(project.directory) }
                .disabled(missing)
            Button("Copy Path") { model.copyToPasteboard(project.directory) }
            Divider()
            Button(collapsed ? "Expand" : "Collapse") { model.toggleProject(project.directory) }
            if project.sessions.isEmpty {
                Button("Remove from Sidebar") { model.removeProject(project.directory) }
            }
        }

        if !collapsed {
            if project.sessions.isEmpty {
                Text("No sessions yet")
                    .font(.ui(12))
                    .foregroundStyle(palette.tertiary)
                    .padding(.leading, 24)
                    .frame(height: 26)
            } else {
                let all = project.sessions
                let showsAll = searching || showingAll.contains(project.directory) || selectionIsHidden(in: all)
                let shown = showsAll ? all : Array(all.prefix(Self.visibleLimit))
                ForEach(shown) { session in
                    sessionRow(session, reorders: true)
                }
                if !searching, all.count > Self.visibleLimit {
                    if showsAll {
                        if showingAll.contains(project.directory) {
                            MoreRow(title: "Show less") { showingAll.remove(project.directory) }
                        }
                    } else {
                        MoreRow(title: "Show \(all.count - shown.count) more") {
                            showingAll.insert(project.directory)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func archivedBlock(_ sessions: [SessionInfo]) -> some View {
        let open = model.archivedShown || searching
        Button { model.archivedShown.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(palette.tertiary)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .frame(width: 10)
                Text("Archived")
                    .font(.ui(12, .medium))
                    .foregroundStyle(palette.secondary)
                Spacer(minLength: 4)
                Text("\(sessions.count)")
                    .font(.ui(11).monospacedDigit())
                    .foregroundStyle(palette.tertiary)
                    .padding(.trailing, 7)
            }
            .padding(.leading, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 14)
        .accessibilityIdentifier(RPC.text("archived-toggle"))
        if open {
            ForEach(sessions) { session in
                sessionRow(session, reorders: false, dimmed: true)
            }
        }
    }

    /// The open session must stay on screen even when it is far down its project.
    private func selectionIsHidden(in sessions: [SessionInfo]) -> Bool {
        guard let selected = model.workspace.selectedSessionID,
              let index = sessions.firstIndex(where: { $0.id == selected }) else { return false }
        return index >= Self.visibleLimit
    }

    @ViewBuilder
    private func sessionRow(_ session: SessionInfo, reorders: Bool, dimmed: Bool = false) -> some View {
        let row = SessionRow(
            title: session.title,
            selected: model.workspace.selectedSessionID == session.id,
            dimmed: dimmed,
            mark: mark(for: session)
        ) {
            model.select(sessionID: session.id)
        }
        .help(session.directory)
        .contextMenu { SessionMenu(model: model, sessionID: session.id) }

        if reorders {
            row
                .onDrag { NSItemProvider(object: session.id as NSString) }
                .onDrop(
                    of: [UTType.plainText, UTType.text],
                    delegate: SessionDropDelegate(targetID: session.id, model: model)
                )
        } else {
            row
        }
    }

    /// What a session's dot says: it needs you, it is working, or it finished unseen.
    private func mark(for session: SessionInfo) -> SessionMark? {
        if model.permissions[session.id] != nil {
            return SessionMark(color: palette.danger, label: "Waiting for your answer")
        }
        if model.isBusy(session.id) {
            return SessionMark(color: palette.accent, label: "Working")
        }
        if model.unread.contains(session.id) {
            return SessionMark(color: palette.success, label: "Finished")
        }
        return nil
    }
}

/// What a right-click on a session offers, in the sidebar and on the title.
struct SessionMenu: View {
    @ObservedObject var model: AppModel
    let sessionID: String

    var body: some View {
        let pinned = model.workspace.isPinned(sessionID)
        let archived = model.workspace.isArchived(sessionID)
        if !archived {
            Button(pinned ? "Unpin" : "Pin") { model.togglePin(sessionID) }
        }
        Button("Rename…") { model.renamingSessionID = sessionID }
        Divider()
        Button("Copy as Markdown") { model.copyAsMarkdown(sessionID) }
        Button("Export as Markdown…") { model.exportAsMarkdown(sessionID) }
        Button("Copy Session ID") { model.copyToPasteboard(sessionID) }
        Button("Copy Resume Command") {
            if let command = model.resumeCommand(for: sessionID) { model.copyToPasteboard(command) }
        }
        if let session = model.workspace.session(id: sessionID) {
            Button("Show Folder in Finder") { model.revealInFinder(session.directory) }
        }
        if !pinned, !archived {
            Divider()
            Button("Move Up") { model.moveSession(sessionID, direction: -1) }
            Button("Move Down") { model.moveSession(sessionID, direction: 1) }
        }
        Divider()
        if archived {
            Button("Unarchive") { model.unarchive(sessionID) }
        } else {
            Button("Archive") { model.archive(sessionID) }
        }
        Button("Move to Trash…") { model.trashingSessionID = sessionID }
            .disabled(!model.canTrash(sessionID))
    }
}

struct SessionMark: Equatable {
    var color: Color
    var label: String
}

private struct SectionLabel: View {
    let symbol: String
    let title: String

    @Environment(\.deskStyle) private var style

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .semibold))
            Text(title)
                .font(.ui(11.5, .semibold))
        }
        .foregroundStyle(style.palette.tertiary)
        .padding(.leading, 9)
        .frame(height: 24)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct NavRow: View {
    let symbol: String
    let title: String
    let action: () -> Void

    @Environment(\.deskStyle) private var style
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(style.palette.secondary)
                    .frame(width: 18)
                Text(title)
                    .font(.ui(13, .medium))
                    .foregroundStyle(style.palette.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering ? style.palette.hover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct ProjectHeader: View {
    let name: String
    let path: String
    let collapsed: Bool
    let count: Int
    /// The folder is not on disk any more. Its sessions can be read but not continued.
    var missing = false
    let toggle: () -> Void
    let add: () -> Void

    @Environment(\.deskStyle) private var style
    @State private var hovering = false
    @State private var hoveringAdd = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(style.palette.tertiary)
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                        .frame(width: 10)
                    Text(verbatim: name)
                        .font(.ui(12.5, .semibold))
                        .foregroundStyle(missing ? style.palette.tertiary : style.palette.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if missing {
                        Image(systemName: "questionmark.folder")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(style.palette.tertiary)
                            .accessibilityLabel("Folder missing")
                    }
                    Spacer(minLength: 4)
                }
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(RPC.text("project-collapse"))

            if hovering, !missing {
                Button(action: add) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(hoveringAdd ? style.palette.primary : style.palette.secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(hoveringAdd ? style.palette.selected : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveringAdd = $0 }
                .help("New session in \(name)")
                .accessibilityLabel("New session in \(name)")
            } else if collapsed {
                Text("\(count)")
                    .font(.ui(11).monospacedDigit())
                    .foregroundStyle(style.palette.tertiary)
                    .padding(.trailing, 7)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .onHover { hovering = $0 }
        .help(missing ? "This folder is no longer on this Mac: \(path)" : path)
    }
}

private struct SessionRow: View {
    let title: String
    let selected: Bool
    let dimmed: Bool
    let mark: SessionMark?
    let action: () -> Void

    @Environment(\.deskStyle) private var style
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(verbatim: title)
                    .font(.ui(13))
                    .foregroundStyle(selected
                        ? style.palette.primary
                        : style.palette.primary.opacity(dimmed ? 0.55 : 0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let mark {
                    Circle()
                        .fill(mark.color)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel(mark.label)
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? style.palette.selected : (hovering ? style.palette.hover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct MoreRow: View {
    let title: String
    let action: () -> Void

    @Environment(\.deskStyle) private var style
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.ui(12))
                .foregroundStyle(hovering ? style.palette.secondary : style.palette.tertiary)
                .padding(.leading, 24)
                .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct SessionDropDelegate: DropDelegate {
    let targetID: String
    let model: AppModel

    func performDrop(info: DropInfo) -> Bool {
        let providers = info.itemProviders(for: [UTType.plainText, UTType.text])
        guard let provider = providers.first else { return false }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            let dragged = (object as? NSString).map { $0 as String } ?? ""
            guard !dragged.isEmpty else { return }
            DispatchQueue.main.async {
                model.reorder(sessionID: dragged, before: targetID)
            }
        }
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }
}
