import GrokDeskCore
import SwiftUI

@main
struct GrokDeskApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup(Product.title) {
            ContentView(model: model)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                // Not while the saved projects are still being read.
                Button("New Session") { model.startDraft() }
                    .keyboardShortcut("n", modifiers: [.command])
                    .disabled(!model.ready)
                Button("Add Project…") { model.pickFolder() }
                    .keyboardShortcut("o", modifiers: [.command])
                    .disabled(!model.ready)
                Divider()
                Button("Go to Session…") { model.quickOpenShown = true }
                    .keyboardShortcut("k", modifiers: [.command])
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.showingSettings = true }
                    .keyboardShortcut(",", modifiers: [.command])
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Find…") { model.showFind() }
                    .keyboardShortcut("f", modifiers: [.command])
                    .disabled(model.workspace.selectedSessionID == nil)
                Button("Find Next") { model.stepFind(1) }
                    .keyboardShortcut("g", modifiers: [.command])
                    .disabled(!model.findShown)
                Button("Find Previous") { model.stepFind(-1) }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .disabled(!model.findShown)
            }
            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts") { model.showShortcuts() }
                    .keyboardShortcut("/", modifiers: [.command])
            }
            CommandGroup(replacing: .sidebar) {
                Button(model.preferences.sidebarHidden ? "Show Sidebar" : "Hide Sidebar") { model.toggleSidebar() }
                    .keyboardShortcut("b", modifiers: [.command])
                Divider()
                Button("Make Text Bigger") { model.adjustFontSize(by: 1) }
                    .keyboardShortcut("+", modifiers: [.command])
                Button("Make Text Smaller") { model.adjustFontSize(by: -1) }
                    .keyboardShortcut("-", modifiers: [.command])
                Button("Actual Size") { model.setFontSize(DeskPreferences.defaultFontSize) }
                    .keyboardShortcut("0", modifiers: [.command])
                Divider()
            }
            CommandMenu("Session") {
                let sessionID = model.workspace.selectedSessionID
                Button("Stop Grok") { model.stop() }
                    .keyboardShortcut(".", modifiers: [.command])
                    .disabled(!model.canStop)
                Divider()
                Button("Previous Session") { model.selectAdjacent(-1) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Next Session") { model.selectAdjacent(1) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Divider()
                Button(sessionID.map(model.workspace.isPinned) == true ? "Unpin" : "Pin") {
                    if let sessionID { model.togglePin(sessionID) }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(sessionID == nil)
                Button("Rename…") { model.renamingSessionID = sessionID }
                    .disabled(sessionID == nil)
                Button("Archive") {
                    if let sessionID { model.archive(sessionID) }
                }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(sessionID == nil)
                Button("Move to Trash…") { model.trashingSessionID = sessionID }
                    .disabled(!model.canTrash(sessionID))
                Divider()
                Button("Copy as Markdown") {
                    if let sessionID { model.copyAsMarkdown(sessionID) }
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(sessionID == nil)
                Button("Export as Markdown…") {
                    if let sessionID { model.exportAsMarkdown(sessionID) }
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(sessionID == nil)
                Button("Attach Files…") { model.pickAttachments() }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
            }
        }
    }
}
