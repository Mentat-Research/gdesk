import AppKit
import GrokDeskCore
import SwiftUI

/// Gives a sheet its colours and type. A sheet is a window of its own, so it
/// reads the appearance itself rather than trusting what the main window last handed it.
struct SheetStyle<Content: View>: View {
    @ObservedObject var model: AppModel
    @ViewBuilder var content: (DeskStyle) -> Content

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let style = DeskStyle(
            palette: .resolve(model.preferences.appearance(systemIsDark: colorScheme == .dark)),
            fontSize: model.preferences.fontSize,
            serif: model.preferences.proseFont == .serif
        )
        content(style)
            .environment(\.deskStyle, style)
            .background(style.palette.canvas)
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel

    enum Section: String, CaseIterable, Identifiable {
        case general = "General"
        case appearance = "Appearance"
        case sessions = "Sessions"
        case notifications = "Notifications"
        case shortcuts = "Shortcuts"
        case grok = "Grok"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .appearance: return "paintbrush"
            case .sessions: return "bubble.left.and.bubble.right"
            case .notifications: return "bell"
            case .shortcuts: return "keyboard"
            case .grok: return "terminal"
            }
        }
    }

    @State private var section: Section = .general
    @State private var grokVersion = ""
    @State private var versionChecked = false
    @State private var notificationStatus = ""

    var body: some View {
        SheetStyle(model: model) { style in
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Settings")
                        .font(.system(size: 17, weight: .semibold, design: style.serif ? .serif : .default))
                        .foregroundStyle(style.palette.primary)
                        .padding(.leading, 10)
                        .padding(.bottom, 10)
                    ForEach(Section.allCases) { item in
                        SectionTab(title: item.rawValue, symbol: item.symbol, selected: section == item) {
                            section = item
                        }
                        .accessibilityIdentifier("settings-tab-\(item.rawValue.lowercased())")
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 18)
                .frame(width: 176)
                .background(style.palette.sidebar)

                VStack(alignment: .leading, spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            switch section {
                            case .general: general(style)
                            case .appearance: appearance(style)
                            case .sessions: sessions(style)
                            case .notifications: notifications(style)
                            case .shortcuts: shortcuts(style)
                            case .grok: grok(style)
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 22)
                        .padding(.bottom, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack {
                        // Escape closes the sheet as well as Return.
                        Button("Close") { model.showingSettings = false }
                            .keyboardShortcut(.cancelAction)
                            .buttonStyle(.plain)
                            .frame(width: 0, height: 0)
                            .opacity(0)
                            .accessibilityHidden(true)
                        Spacer()
                        Button("Done") { model.showingSettings = false }
                            .buttonStyle(InkButtonStyle())
                            .keyboardShortcut(.defaultAction)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                }
            }
            .frame(width: 660, height: 470)
        }
        .onAppear {
            // The Help menu opens this sheet straight on the shortcuts.
            if let start = model.settingsStart.flatMap(Section.init(rawValue:)) { section = start }
            model.settingsStart = nil
        }
        .task {
            grokVersion = await Self.version(of: model.grokBinaryPath)
            versionChecked = true
            notificationStatus = await model.notifier.status()
        }
    }

    // MARK: General

    @ViewBuilder
    private func general(_ style: DeskStyle) -> some View {
        Setting("Send messages with", detail: "Shift-Return always starts a new line.") {
            Picker("Send messages with", selection: pref(\.sendsWithCommandReturn)) {
                Text("Return").tag(false)
                Text("⌘ Return").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)
            .accessibilityIdentifier("send-key")
        }
        Setting(
            "New sessions start in",
            detail: (PermissionMode(rawValue: model.preferences.defaultPermissionMode) ?? .inherit).detail
        ) {
            ChoiceMenu(
                title: "New sessions start in",
                selection: pref(\.defaultPermissionMode),
                choices: PermissionMode.allCases.map { mode in
                    if mode == .inherit, let configured = model.grokMode {
                        return Choice(id: mode.rawValue, name: "Grok's setting (\(configured.title))")
                    }
                    return Choice(id: mode.rawValue, name: mode.title)
                }
            )
            .accessibilityIdentifier("default-mode")
        }
        Setting("Model for new sessions", detail: "Each session can still be changed from its message box.") {
            ChoiceMenu(
                title: "Model for new sessions",
                selection: pref(\.defaultModel),
                choices: [Choice(id: "", name: "Grok's default")] + model.models.map { Choice(id: $0.id, name: $0.name) }
            )
            .accessibilityIdentifier("default-model")
        }
        Setting("Effort for new sessions", detail: nil) {
            ChoiceMenu(
                title: "Effort for new sessions",
                selection: pref(\.defaultEffort),
                choices: [Choice(id: "", name: "Grok's default")] + efforts.map { Choice(id: $0.id, name: $0.label) }
            )
            .accessibilityIdentifier("default-effort")
        }
        Setting("Keep this Mac awake while Grok is working", detail: "The display can still sleep.") {
            Toggle("Keep this Mac awake while Grok is working", isOn: pref(\.keepAwake))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(style.palette.accent)
                .accessibilityIdentifier("keep-awake")
        }
    }

    /// The efforts of the model new sessions will use.
    private var efforts: [EffortChoice] {
        let chosen = model.models.first { $0.id == model.preferences.defaultModel }
        return (chosen ?? model.models.first { $0.id == "grok-4.7" } ?? model.models.first)?.efforts ?? []
    }

    // MARK: Appearance

    @ViewBuilder
    private func appearance(_ style: DeskStyle) -> some View {
        Setting("Theme", detail: nil) {
            Picker("Theme", selection: Binding(
                get: { model.preferences.colorMode },
                set: { model.setColorMode($0) }
            )) {
                Text("Light").tag(ColorMode.light)
                Text("Match system").tag(ColorMode.system)
                Text("Dark").tag(ColorMode.dark)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 270)
            .accessibilityIdentifier(RPC.text("color-mode"))
        }
        Setting("Reading font", detail: "The face Grok's replies are set in.") {
            Picker("Reading font", selection: pref(\.proseFont)) {
                Text("Serif").tag(ProseFont.serif)
                Text("Sans").tag(ProseFont.sans)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)
        }
        Setting("Text size", detail: "⌘+ and ⌘− change it from anywhere.") {
            HStack(spacing: 10) {
                Slider(
                    value: Binding(get: { model.preferences.fontSize }, set: { model.setFontSize($0) }),
                    in: DeskPreferences.minimumFontSize...DeskPreferences.maximumFontSize,
                    step: 1
                )
                .tint(style.palette.accent)
                .frame(width: 170)
                .accessibilityLabel("Text size")
                .accessibilityValue("\(Int(model.preferences.fontSize.rounded())) points")
                .accessibilityIdentifier(RPC.text("font-size"))
                Text("\(Int(model.preferences.fontSize.rounded())) pt")
                    .font(.ui(12).monospacedDigit())
                    .foregroundStyle(style.palette.secondary)
                    .frame(width: 38, alignment: .trailing)
            }
        }
        Setting("Show Grok's work opened out", detail: "Otherwise each stretch of steps folds to one line you can open.") {
            Toggle("Show Grok's work opened out", isOn: pref(\.expandsWork))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(style.palette.accent)
                .accessibilityIdentifier("expand-work")
        }
        Text("Grok’s replies are set like this, so you can judge the size and face.")
            .font(style.prose())
            .foregroundStyle(style.palette.primary)
            .lineSpacing(style.proseLineSpacing)
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(style.palette.elevated))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(style.palette.hairline, lineWidth: 1)
            )
    }

    // MARK: Sessions

    @ViewBuilder
    private func sessions(_ style: DeskStyle) -> some View {
        Setting(
            "List Grok's helper sessions",
            detail: "Grok stores a session for every subagent it runs. They are hidden unless you turn this on."
        ) {
            Toggle("List Grok's helper sessions", isOn: pref(\.showsHelperSessions))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(style.palette.accent)
                .accessibilityIdentifier("show-helpers")
        }
        Setting(
            "Archived sessions",
            detail: model.workspace.archivedSessionIDs.isEmpty
                ? "Archiving puts a session away without deleting it."
                : "\(model.workspace.archivedSessionIDs.count) put away. They stay on disk."
        ) {
            Button("Unarchive All") {
                for id in model.workspace.archivedSessionIDs { model.unarchive(id) }
            }
            .buttonStyle(QuietButtonStyle())
            .disabled(model.workspace.archivedSessionIDs.isEmpty)
            .opacity(model.workspace.archivedSessionIDs.isEmpty ? 0.45 : 1)
        }
        Setting(
            "Names you gave sessions",
            detail: model.workspace.customTitles.isEmpty
                ? "Renaming a session here does not change Grok's own title."
                : "\(model.workspace.customTitles.count) renamed. Grok's own titles are untouched."
        ) {
            Button("Use Grok's Titles") {
                for id in model.workspace.customTitles.keys { model.rename(id, to: "") }
            }
            .buttonStyle(QuietButtonStyle())
            .disabled(model.workspace.customTitles.isEmpty)
            .opacity(model.workspace.customTitles.isEmpty ? 0.45 : 1)
        }
    }

    // MARK: Notifications

    @ViewBuilder
    private func notifications(_ style: DeskStyle) -> some View {
        Setting("When Grok finishes", detail: "Only while GDesk is in the background or another session is open.") {
            Toggle("When Grok finishes", isOn: pref(\.notifyWhenDone))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(style.palette.accent)
                .accessibilityIdentifier("notify-done")
        }
        Setting("When Grok needs an answer", detail: "The Dock icon also counts the sessions waiting on you.") {
            Toggle("When Grok needs an answer", isOn: pref(\.notifyWhenAsked))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(style.palette.accent)
                .accessibilityIdentifier("notify-asked")
        }
        Fact("macOS", notificationStatus.isEmpty ? "Checking…" : notificationStatus)
    }

    // MARK: Shortcuts

    @ViewBuilder
    private func shortcuts(_ style: DeskStyle) -> some View {
        let send = model.preferences.sendsWithCommandReturn
        ShortcutGroup(title: "Sessions", rows: [
            ("New session", "⌘N"),
            ("Add a project", "⌘O"),
            ("Go to a session", "⌘K"),
            ("Previous or next session", "⌥⌘↑  ⌥⌘↓"),
            ("Pin or unpin", "⇧⌘P"),
            ("Archive", "⇧⌘⌫"),
        ])
        ShortcutGroup(title: "Messages", rows: [
            ("Send", send ? "⌘Return" : "Return"),
            ("New line", send ? "Return" : "⇧Return"),
            ("Stop Grok", "⌘."),
            ("Say no to a permission request", "Esc"),
            ("Slash commands", "/"),
            ("Mention a file in the project", "@"),
            ("Attach files", "⇧⌘A"),
            ("Paste a copied image or file", "⌘V"),
        ])
        ShortcutGroup(title: "Conversation", rows: [
            ("Find", "⌘F"),
            ("Next or previous match", "⌘G  ⇧⌘G"),
            ("Copy as Markdown", "⇧⌘C"),
            ("Export as Markdown", "⇧⌘E"),
        ])
        ShortcutGroup(title: "Window", rows: [
            ("Hide or show the sidebar", "⌘B"),
            ("Bigger or smaller text", "⌘+  ⌘−"),
            ("Actual size", "⌘0"),
            ("Settings", "⌘,"),
            ("This list", "⌘/"),
        ])
    }

    // MARK: Grok

    @ViewBuilder
    private func grok(_ style: DeskStyle) -> some View {
        Fact("Grok CLI", model.grokInstalled ? model.grokBinaryPath : "Not found")
        Fact("Version", grokVersion.isEmpty ? (model.grokInstalled ? (versionChecked ? "Unknown" : "Checking…") : "—") : grokVersion)
        Fact("Signed in", signedInText)
        Fact("Sessions folder", model.home.appendingPathComponent("sessions").path)
        Fact("Permission mode in Grok", model.grokMode?.title ?? "Not set (Grok asks first)")
        if let usage = model.usage {
            Fact("Plan usage", "\(usage.percentText) used. \(usage.remaining(at: Date())).")
        }
        Fact("GDesk", Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development build")
        HStack(spacing: 8) {
            Button("Check Again") {
                model.checkSetup()
                versionChecked = false
                Task {
                    grokVersion = await Self.version(of: model.grokBinaryPath)
                    versionChecked = true
                }
            }
            .buttonStyle(QuietButtonStyle())
            Button("Show Sessions in Finder") {
                model.revealInFinder(model.home.appendingPathComponent("sessions").path)
            }
            .buttonStyle(QuietButtonStyle())
        }
        HStack(spacing: 8) {
            Button("Choose Grok CLI…") { model.locateGrok() }
                .buttonStyle(QuietButtonStyle())
                .help("Point \(Product.name) at the grok command-line tool when it is not where it was looked for.")
            if !model.preferences.grokPath.isEmpty {
                Button("Look for It Again") { model.useGrok(at: "") }
                    .buttonStyle(QuietButtonStyle())
                    .help("Forget the one that was chosen and look in the usual places.")
            }
            if model.grokInstalled, !model.signedIn {
                switch model.signInProgress {
                case .starting?, .waiting?:
                    Button("Cancel Signing In") { model.cancelSignIn() }
                        .buttonStyle(QuietButtonStyle())
                default:
                    Button("Sign In…") { model.signIn() }
                        .buttonStyle(QuietButtonStyle())
                }
            }
        }
        if let problem = model.setupProblem {
            Text(verbatim: problem)
                .font(.ui(12))
                .foregroundStyle(style.palette.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var signedInText: String {
        if model.signedIn { return "Yes" }
        if !model.grokInstalled { return "No" }
        switch model.signInProgress {
        case .starting?: return "Signing in…"
        case .waiting?: return "Waiting for you to finish in your browser."
        case .failed(let why)?: return "No. \(why)"
        case nil:
            return model.signInRefused
                ? "No. Grok no longer accepts the sign-in it had saved."
                : "No. Sign in here, or run grok login in Terminal."
        }
    }

    private func pref<Value>(_ keyPath: WritableKeyPath<DeskPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { model.preferences[keyPath: keyPath] },
            set: { value in model.updatePreferences { $0[keyPath: keyPath] = value } }
        )
    }

    /// What `grok --version` prints, or empty when it cannot be run.
    private static func version(of path: String) async -> String {
        await Task.detached {
            guard FileManager.default.isExecutableFile(atPath: path) else { return "" }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["--version"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            guard (try? process.run()) != nil else { return "" }
            // Never wait on a tool that does not answer.
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if process.isRunning { process.terminate() }
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
                .split(whereSeparator: \.isNewline).first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        }.value
    }
}

private struct SectionTab: View {
    let title: String
    let symbol: String
    let selected: Bool
    let action: () -> Void

    @Environment(\.deskStyle) private var style
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(style.palette.secondary)
                    .frame(width: 18)
                Text(title)
                    .font(.ui(13, selected ? .medium : .regular))
                    .foregroundStyle(style.palette.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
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

/// One setting: what it is on the left, its control on the right.
private struct Setting<Control: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder var control: () -> Control

    @Environment(\.deskStyle) private var style

    init(_ title: String, detail: String?, @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.ui(13, .medium))
                    .foregroundStyle(style.palette.primary)
                if let detail {
                    Text(detail)
                        .font(.ui(12))
                        .foregroundStyle(style.palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
        }
    }
}

/// A fact about the setup, shown but not changed here.
private struct Fact: View {
    let title: String
    let value: String

    @Environment(\.deskStyle) private var style

    init(_ title: String, _ value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title)
                .font(.ui(13, .medium))
                .foregroundStyle(style.palette.primary)
                .frame(width: 150, alignment: .leading)
            Text(verbatim: value)
                .font(.ui(12.5))
                .foregroundStyle(style.palette.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

/// One entry of a drop-down.
private struct Choice: Identifiable, Equatable {
    let id: String
    let name: String
}

/// A drop-down drawn in the app's own colours rather than the system's blue one.
private struct ChoiceMenu: View {
    let title: String
    let selection: Binding<String>
    let choices: [Choice]

    @Environment(\.deskStyle) private var style
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Menu {
            Picker(title, selection: selection) {
                ForEach(choices) { choice in
                    Text(verbatim: choice.name).tag(choice.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: choices.first { $0.id == selection.wrappedValue }?.name ?? choices.first?.name ?? "")
                    .font(.ui(13))
                    .foregroundStyle(style.palette.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(style.palette.tertiary)
            }
            .padding(.horizontal, 10)
            .frame(width: 256, height: 28)
            .background(shape.fill(hovering ? style.palette.hover : style.palette.field))
            .overlay(shape.strokeBorder(style.palette.border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        // What is chosen now, which the label alone does not say.
        .accessibilityValue(choices.first { $0.id == selection.wrappedValue }?.name ?? choices.first?.name ?? "")
    }
}

/// A titled run of shortcuts: what each does on the left, its keys on the right.
private struct ShortcutGroup: View {
    let title: String
    let rows: [(String, String)]

    @Environment(\.deskStyle) private var style

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.ui(11.5, .semibold))
                .foregroundStyle(style.palette.tertiary)
                .padding(.bottom, 6)
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                HStack(spacing: 12) {
                    Text(row.0)
                        .font(.ui(13))
                        .foregroundStyle(style.palette.primary)
                    Spacer(minLength: 8)
                    Text(verbatim: row.1)
                        .font(.ui(12, .medium))
                        .foregroundStyle(style.palette.secondary)
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(style.palette.field))
                }
                .frame(height: 30)
                .accessibilityElement(children: .combine)
                if index < rows.count - 1 {
                    Rectangle()
                        .fill(style.palette.hairline)
                        .frame(height: 1)
                }
            }
        }
    }
}
