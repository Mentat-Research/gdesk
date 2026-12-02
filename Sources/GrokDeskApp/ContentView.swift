import AppKit
import GrokDeskCore
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var chrome = ChromeMetrics()
    @State private var dragOrigin: Double?

    private var style: DeskStyle {
        DeskStyle(
            palette: .resolve(model.preferences.appearance(systemIsDark: colorScheme == .dark)),
            fontSize: model.preferences.fontSize,
            serif: model.preferences.proseFont == .serif
        )
    }

    var body: some View {
        ZStack {
            style.palette.canvas
            if !model.ready {
                Color.clear
            } else if model.workspace.isEmpty {
                WelcomeView(model: model)
            } else {
                workspace
            }
            if model.quickOpenShown {
                QuickSwitcher(model: model)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 880, minHeight: 580)
        .ignoresSafeArea()
        .environment(\.deskStyle, style)
        .background(WindowChrome(metrics: $chrome))
        .animation(.easeOut(duration: 0.12), value: model.quickOpenShown)
        .sheet(isPresented: $model.showingSettings) {
            SettingsView(model: model)
        }
        .sheet(isPresented: Binding(
            get: { model.renamingSessionID != nil },
            set: { if !$0 { model.renamingSessionID = nil } }
        )) {
            if let sessionID = model.renamingSessionID {
                RenameSheet(model: model, sessionID: sessionID)
            }
        }
        .alert(
            "Move this session to the Trash?",
            isPresented: Binding(
                get: { model.trashingSessionID != nil },
                set: { if !$0 { model.trashingSessionID = nil } }
            ),
            presenting: model.trashingSessionID
        ) { sessionID in
            Button("Move to Trash", role: .destructive) { model.trash(sessionID) }
            Button("Cancel", role: .cancel) { model.trashingSessionID = nil }
        } message: { sessionID in
            let title = model.workspace.session(id: sessionID).map(model.workspace.title(of:)) ?? "This session"
            Text("“\(title)” leaves Grok as well as GDesk. You can put it back from the Trash.")
        }
        .alert(
            "Edit this message?",
            isPresented: Binding(
                get: { model.editTarget != nil },
                set: { if !$0 { model.editTarget = nil } }
            ),
            presenting: model.editTarget
        ) { target in
            Button("Edit Message") { model.edit(target) }
            Button("Cancel", role: .cancel) { model.editTarget = nil }
        } message: { _ in
            Text("The conversation goes back to just before it, in Grok as well, and everything after it is dropped. Files Grok changed stay as they are.")
        }
        .alert(
            "Saved list not available",
            isPresented: Binding(
                get: { model.stateProblem != nil },
                set: { if !$0 { model.stateProblem = nil } }
            ),
            presenting: model.stateProblem
        ) { _ in
            Button("OK", role: .cancel) { model.stateProblem = nil }
        } message: { problem in
            Text(problem)
        }
        .onAppear { model.bootstrap() }
    }

    private var workspace: some View {
        HStack(spacing: 0) {
            if !model.preferences.sidebarHidden {
                SidebarView(model: model, chrome: chrome)
                    .frame(width: model.preferences.sidebarWidth)
                    .overlay(alignment: .trailing) { sidebarEdge }
                    .transition(.move(edge: .leading))
            }
            ConversationView(model: model, chrome: chrome)
        }
        .animation(.easeInOut(duration: 0.2), value: model.preferences.sidebarHidden)
    }

    /// A hairline with a wider invisible grip for resizing.
    private var sidebarEdge: some View {
        Color.clear
            .frame(width: 7)
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(style.palette.hairline)
                    .frame(width: 1)
            }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragOrigin == nil { dragOrigin = model.preferences.sidebarWidth }
                        model.setSidebarWidth(
                            (dragOrigin ?? model.preferences.sidebarWidth) + value.translation.width,
                            persist: false
                        )
                    }
                    .onEnded { _ in
                        dragOrigin = nil
                        model.setSidebarWidth(model.preferences.sidebarWidth)
                    }
            )
            .accessibilityIdentifier(RPC.text("sidebar-edge"))
            .help("Drag to resize")
    }
}

/// First launch, before any project exists.
private struct WelcomeView: View {
    @ObservedObject var model: AppModel
    @Environment(\.deskStyle) private var style

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                IconButton(symbol: "gearshape", help: "Settings") { model.showingSettings = true }
                    .accessibilityIdentifier(RPC.text("settings-button"))
            }
            .padding(.horizontal, 10)
            .frame(height: WindowChrome.stripHeight)
            .background(WindowDragArea())

            Spacer()
            VStack(spacing: 22) {
                LogoMark(size: 72)
                    .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 6)
                VStack(spacing: 9) {
                    Text(LaunchReport.emptyTitle)
                        .font(.system(size: 28, weight: .regular, design: style.serif ? .serif : .default))
                        .foregroundStyle(style.palette.primary)
                        .accessibilityIdentifier(RPC.text("empty-state"))
                    Text(LaunchReport.emptyDetail)
                        .font(.ui(14))
                        .foregroundStyle(style.palette.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .frame(maxWidth: 420)
                }
                // What to do first depends on whether Grok is there to talk
                // to. A project can be added either way.
                SetupGuide(model: model)
                    .frame(maxWidth: 560)
                    .padding(.horizontal, 24)
                if model.grokInstalled && model.signedIn {
                    Button("Add Project…") { model.pickFolder() }
                        .buttonStyle(InkButtonStyle())
                } else {
                    Button("Add Project…") { model.pickFolder() }
                        .buttonStyle(QuietButtonStyle())
                }
            }
            Spacer()
            UsageStrip(model: model)
                .padding(.bottom, 18)
        }
    }
}
