import AppKit
import GrokDeskCore
import SwiftUI
import UniformTypeIdentifiers

/// The message box. Attachments sit above the text; permission mode, model,
/// effort and context run along the bottom edge.
struct ComposerView: View {
    @ObservedObject var model: AppModel
    var placeholder: String
    var showsProject = false

    @Environment(\.deskStyle) private var style
    @State private var text = ""
    @State private var commandIndex = 0
    @State private var commandsDismissed = false
    /// The project's files, read the first time "@" is typed, and the folder they were read from.
    @State private var projectFiles: [String] = []
    @State private var filesRoot = ""
    @State private var filesDismissed = false
    @State private var dropTargeted = false
    @FocusState private var focused: Bool

    private var palette: DeskPalette { style.palette }

    private var files: [PromptAttachment] { model.attachments[model.composerKey] ?? [] }

    /// True while a file given to this message is still being read.
    private var reading: Bool { model.readingAttachments[model.composerKey] != nil }

    private var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty
    }

    /// A message can go while Grok is working (it waits its turn), but not
    /// while the session is still being read or created.
    private var canSend: Bool {
        hasContent
            && !reading
            && !model.isLoading(model.workspace.selectedSessionID)
            && !(model.workspace.selectedSessionID.map(model.rewinding.contains) ?? false)
            && model.folderProblem == nil
            && !(model.workspace.selectedSessionID == nil && model.currentIsBusy)
    }

    /// Slash commands that fit what has been typed, or none when the text is not a command.
    private var matches: [SlashCommand] {
        commandsDismissed ? [] : (SlashCommand.matches(for: text, in: model.commands) ?? [])
    }

    /// The folder "@" looks in: the open session's, or the new session's project.
    private var mentionRoot: String? {
        model.selectedSession?.directory ?? model.currentProject?.directory
    }

    /// Files that fit the "@word" being typed, or none when no mention is in progress.
    private var fileMatches: [String] {
        guard matches.isEmpty, !filesDismissed, mentionRoot != nil,
              let mention = ProjectFiles.mention(in: text) else { return [] }
        return ProjectFiles.matches(for: mention.query, in: projectFiles)
    }

    /// What the list above the box is showing right now.
    private var suggestions: [Suggestion] {
        let commands = matches
        if !commands.isEmpty {
            return commands.map { Suggestion(id: $0.name, title: "/" + $0.name, detail: $0.description) }
        }
        return fileMatches.map { path in
            let parts = path.split(separator: "/")
            return Suggestion(
                id: path,
                title: parts.last.map(String.init) ?? path,
                detail: parts.dropLast().joined(separator: "/")
            )
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            if !files.isEmpty || reading { attachmentRow }
            field
            controls
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 9)
        .background(
            shape
                .fill(palette.elevated)
                .shadow(color: palette.shadow, radius: 14, x: 0, y: 5)
        )
        .overlay(
            shape.strokeBorder(
                dropTargeted ? palette.accent : (focused ? palette.borderStrong : palette.border),
                lineWidth: dropTargeted ? 1.5 : 1
            )
        )
        // The command list floats just above the box.
        .overlay(alignment: .top) {
            let items = suggestions
            if !items.isEmpty {
                // Its height is known, so it can be lifted clear of the box by exactly that much.
                let height = SuggestionList.height(for: items.count)
                SuggestionList(items: items, selected: commandIndex) { choose($0) }
                    .frame(height: height)
                    .offset(y: -(height + 8))
                    .accessibilityIdentifier(RPC.text(matches.isEmpty ? "file-list" : "command-list"))
            }
        }
        .contentShape(shape)
        .onTapGesture { focused = true }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            accept(providers)
            return true
        }
        .onAppear {
            text = model.composerDrafts[model.composerKey] ?? ""
            takeFocus()
        }
        .onChange(of: model.composerKey) { _, key in
            // Unsent text is kept per session, and per project for a session not yet started.
            text = model.composerDrafts[key] ?? ""
            takeFocus()
        }
        .onChange(of: text) { _, value in
            model.composerDrafts[model.composerKey] = value
            if !value.hasPrefix("/") { commandsDismissed = false }
            if ProjectFiles.mention(in: value) == nil { filesDismissed = false } else { indexFiles() }
            commandIndex = 0
        }
        .onChange(of: model.quickOpenShown) { _, shown in
            // The keyboard comes back here when the session switcher closes.
            if !shown { takeFocus() }
        }
        .onChange(of: model.findShown) { _, shown in
            if !shown { takeFocus() }
        }
        .onChange(of: model.draftResets) { _, _ in
            // The box was emptied from outside: what was in it was written
            // for a copy of the session that is no longer the one shown.
            text = model.composerDrafts[model.composerKey] ?? ""
        }
        .onChange(of: model.restoredDraft) { _, value in
            // A message that never reached Grok comes back to the box it was typed in.
            // A message taken back for editing replaces what is in the box.
            guard let value, value.key == model.composerKey, value.replaces || text.isEmpty else { return }
            text = value.text
            takeFocus()
        }
    }

    // MARK: Text

    private var field: some View {
        TextField(
            "",
            text: $text,
            prompt: Text(placeholder).foregroundColor(palette.tertiary),
            axis: .vertical
        )
        .textFieldStyle(.plain)
        .font(.ui(style.fontSize))
        .foregroundStyle(palette.primary)
        .lineLimit(1...12)
        .tint(palette.accent)
        .accessibilityLabel("Message")
        .accessibilityIdentifier(RPC.text("message-field"))
        .focused($focused)
        .onSubmit(send)
        .onKeyPress(.return, phases: .down) { press in
            // Shift-Return always starts a new line and Command-Return always sends.
            // Plain Return does whichever Settings says.
            if press.modifiers.contains(.shift) {
                newline()
                return .handled
            }
            if press.modifiers.contains(.command) {
                send()
                return .handled
            }
            if let command = matches.indices.contains(commandIndex) ? matches[commandIndex] : matches.first {
                complete(command)
                return .handled
            }
            if let file = chosenFile {
                mention(file)
                return .handled
            }
            if model.preferences.sendsWithCommandReturn {
                newline()
                return .handled
            }
            return .ignored
        }
        .onKeyPress(.upArrow, phases: .down) { _ in
            guard !suggestions.isEmpty else { return .ignored }
            commandIndex = max(commandIndex - 1, 0)
            return .handled
        }
        .onKeyPress(.downArrow, phases: .down) { _ in
            let count = suggestions.count
            guard count > 0 else { return .ignored }
            commandIndex = min(commandIndex + 1, count - 1)
            return .handled
        }
        .onKeyPress(.tab, phases: .down) { _ in
            if let command = matches.indices.contains(commandIndex) ? matches[commandIndex] : matches.first {
                fill(command)
                return .handled
            }
            if let file = chosenFile {
                mention(file)
                return .handled
            }
            return .ignored
        }
        .onKeyPress(.escape, phases: .down) { _ in
            if !matches.isEmpty {
                commandsDismissed = true
                return .handled
            }
            if !fileMatches.isEmpty {
                filesDismissed = true
                return .handled
            }
            return .ignored
        }
        .onKeyPress(keys: ["v"], phases: .down) { press in
            // Copied files or a copied image become attachments. Text pastes as usual.
            guard press.modifiers.contains(.command) else { return .ignored }
            return model.attachFromPasteboard() ? .handled : .ignored
        }
        .padding(.horizontal, 6)
        .padding(.top, 5)
    }

    private func newline() {
        let editor = NSApp.windows.lazy.compactMap { $0.firstResponder as? NSTextView }.first
        editor?.insertNewlineIgnoringFieldEditor(nil)
    }

    /// At launch the window is not key yet when this view appears, so ask again shortly after.
    private func takeFocus() {
        focused = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true }
    }

    private func send() {
        guard canSend else { return }
        model.draft = text
        model.send()
        text = model.draft
    }

    /// The file the highlight is on in the "@" list.
    private var chosenFile: String? {
        let files = fileMatches
        return files.indices.contains(commandIndex) ? files[commandIndex] : files.first
    }

    /// A click on a row of the list above the box.
    private func choose(_ id: String) {
        if let command = matches.first(where: { $0.name == id }) {
            complete(command)
        } else {
            mention(id)
        }
        focused = true
    }

    /// Finishes "@word" as the file's path and sends the file along with the message.
    private func mention(_ path: String) {
        guard let root = mentionRoot, let found = ProjectFiles.mention(in: text) else { return }
        text.replaceSubrange(found.range, with: "@" + path + " ")
        model.attach(urls: [URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(path)])
    }

    /// Reads the project's file names once per folder, off the main thread.
    private func indexFiles() {
        guard let root = mentionRoot, root != filesRoot else { return }
        filesRoot = root
        projectFiles = []
        Task.detached(priority: .userInitiated) {
            let files = ProjectFiles.list(in: root)
            await MainActor.run {
                if filesRoot == root { projectFiles = files }
            }
        }
    }

    /// Puts a command in the box, ready for whatever it takes.
    private func fill(_ command: SlashCommand) {
        text = "/" + command.name + " "
        commandsDismissed = true
    }

    /// Return on a command runs it straight away when it takes nothing.
    private func complete(_ command: SlashCommand) {
        fill(command)
        if command.hint.isEmpty {
            text = "/" + command.name
            send()
        }
    }

    // MARK: Attachments

    private var attachmentRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(files) { file in
                    AttachmentChip(attachment: file) { model.removeAttachment(file.id) }
                }
                if reading {
                    // The message waits for what is still being read: sent
                    // now, it would go without it.
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Reading…")
                            .font(.ui(12))
                            .foregroundStyle(palette.secondary)
                            .accessibilityLabel("Reading the attachment. The message can be sent when it is in.")
                        Button { model.stopReadingAttachments() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(palette.tertiary)
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Stop reading and leave the file out")
                        .accessibilityLabel("Stop reading and leave the file out")
                        .accessibilityIdentifier(RPC.text("attachment-reading-stop"))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(RPC.text("attachment-reading"))
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)
        }
    }

    private func accept(_ providers: [NSItemProvider]) {
        // The box the files were dropped on, noted now. They load a moment
        // later, and another session may be on screen by then.
        // And known at once to be on their way, before any of them has
        // said where it is: the message waits for the whole drop, and
        // giving up on it gives up on all of it.
        let expected = model.expectAttachments(for: model.composerTicket)
        let dropped = DroppedFiles(count: providers.count)
        let all = DispatchGroup()
        for (place, provider) in providers.enumerated() {
            all.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                dropped.put(url, at: place)
                all.leave()
            }
        }
        all.notify(queue: .main) {
            MainActor.assumeIsolated { model.attach(urls: dropped.urls, expected: expected) }
        }
    }

    // MARK: Controls

    private var controls: some View {
        HStack(spacing: 2) {
            Button { model.pickAttachments() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Attach files or images")
            .accessibilityLabel("Attach")

            modePill
            if showsProject {
                PickerPill(title: model.currentProject?.name ?? "Choose a project", symbol: "folder", name: "Project") {
                    ForEach(model.workspace.projects) { project in
                        // A folder that is gone stays listed, so it is clear where its sessions went.
                        let missing = model.missingFolders.contains(project.directory)
                        Button(missing ? "\(project.name) (folder missing)" : project.name) {
                            model.startDraft(in: project.directory)
                        }
                        .disabled(missing)
                    }
                    Divider()
                    Button("Add Project…") { model.pickFolder() }
                }
                .accessibilityIdentifier(RPC.text("project-picker"))
            }
            Spacer(minLength: 8)
            if let usage = model.contextUsage {
                ContextMeter(tokens: usage.tokens, window: usage.window)
                    .padding(.trailing, 4)
            }
            PickerPill(title: model.selectedModel?.name ?? "Model", name: "Model") {
                if model.models.isEmpty {
                    // Grok has never run on this Mac, so what it offers is
                    // not known yet. An empty menu would look broken.
                    Text("Grok lists its models when the first session starts.")
                } else {
                    Picker("Model", selection: Binding(get: { model.modelID }, set: { model.chooseModel($0) })) {
                        ForEach(model.models) { item in
                            Text(item.name).tag(item.id)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            .accessibilityIdentifier(RPC.text("model-picker"))
            PickerPill(title: effortLabel, name: "Effort") {
                if (model.selectedModel?.efforts ?? []).isEmpty {
                    Text(model.models.isEmpty
                        ? "Grok lists what it offers when the first session starts."
                        : "This model has one effort.")
                } else {
                    Picker("Effort", selection: Binding(get: { model.effortID }, set: { model.chooseEffort($0) })) {
                        ForEach(model.selectedModel?.efforts ?? []) { effort in
                            Text(effort.label).tag(effort.id)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            .accessibilityIdentifier(RPC.text("effort-picker"))
            if model.windowIsSettable {
                PickerPill(title: windowLabel, name: "Context window") {
                    ForEach(model.selectedModel?.contextWindows ?? [], id: \.self) { tokens in
                        Button(SessionControls.windowLabel(tokens)) { model.chooseWindow(tokens) }
                    }
                }
                .accessibilityIdentifier(RPC.text("window-picker"))
            } else if model.contextTokens > 0, model.contextUsage == nil {
                // Grok fixes the window per model, so this is information, not a choice.
                // Once usage is known the meter beside it says the same and more.
                Text(verbatim: "\(windowLabel) context")
                    .font(.ui(12, .medium))
                    .foregroundStyle(palette.tertiary)
                    .padding(.horizontal, 8)
                    .help("Context window of this model. Grok sets it in its configuration, not per session.")
                    .accessibilityIdentifier(RPC.text("window-picker"))
            }
            sendButton
                .padding(.leading, 6)
        }
    }

    /// How often Grok asks before acting, for this session.
    private var modePill: some View {
        let mode = model.currentMode
        let shown = mode == .inherit ? (model.grokMode ?? .inherit) : mode
        return PickerPill(title: shown.title, symbol: symbol(for: shown), name: "Permission mode") {
            Picker("Permission mode", selection: Binding(get: { model.currentMode }, set: { model.chooseMode($0) })) {
                ForEach(PermissionMode.allCases) { option in
                    if option == .inherit, let configured = model.grokMode {
                        Text("Grok's setting (\(configured.title))").tag(option)
                    } else {
                        Text(option.title).tag(option)
                    }
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .help(model.modeChangePending
            ? "\(shown.detail) Takes effect with your next message."
            : shown.detail)
        .accessibilityIdentifier(RPC.text("mode-picker"))
    }

    private func symbol(for mode: PermissionMode) -> String {
        switch mode {
        case .inherit: return "slider.horizontal.3"
        case .ask: return "hand.raised"
        case .auto: return "checkmark.shield"
        case .plan: return "list.bullet.clipboard"
        case .alwaysApprove: return "bolt"
        }
    }

    @ViewBuilder
    private var sendButton: some View {
        if model.canStop, !hasContent {
            Button { model.stop() } label: {
                ZStack {
                    Circle()
                        .fill(palette.ink)
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(palette.inkText)
                        .frame(width: 10, height: 10)
                }
                .frame(width: 30, height: 30)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Stop Grok")
            .accessibilityLabel("Stop")
        } else {
            Button(action: send) {
                ZStack {
                    Circle()
                        .fill(canSend ? palette.ink : palette.primary.opacity(0.13))
                    if model.workspace.selectedSessionID == nil, model.currentIsBusy {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.6)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(canSend ? palette.inkText : palette.tertiary)
                    }
                }
                .frame(width: 30, height: 30)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .keyboardShortcut(.return, modifiers: [.command])
            .help(model.canStop ? "Send when Grok finishes this turn" : "Send")
            .accessibilityLabel("Send")
        }
    }

    private var effortLabel: String {
        model.selectedModel?.efforts.first { $0.id == model.effortID }?.label
            ?? (model.effortID.isEmpty ? "Effort" : model.effortID.capitalized)
    }

    private var windowLabel: String {
        model.contextTokens > 0 ? SessionControls.windowLabel(model.contextTokens) : "Window"
    }
}

/// A file or image waiting to be sent, with a button to take it off.
struct AttachmentChip: View {
    let attachment: PromptAttachment
    let remove: () -> Void

    @Environment(\.deskStyle) private var style

    var body: some View {
        HStack(spacing: 6) {
            thumbnail
            Text(verbatim: attachment.name)
                .font(.ui(12))
                .foregroundStyle(style.palette.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160, alignment: .leading)
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(style.palette.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(attachment.name)")
        }
        .padding(.leading, 4)
        .padding(.trailing, 5)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(style.palette.field)
        )
    }

    @ViewBuilder
    private var thumbnail: some View {
        if case .image(_, _, _, let data) = attachment, let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 22, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        } else {
            Image(systemName: "doc")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(style.palette.secondary)
                .frame(width: 22, height: 22)
        }
    }
}

/// How much of the context window the conversation fills.
struct ContextMeter: View {
    let tokens: Int
    let window: Int

    @Environment(\.deskStyle) private var style

    private var fraction: Double { min(1, max(0, Double(tokens) / Double(max(window, 1)))) }

    var body: some View {
        HStack(spacing: 5) {
            ZStack {
                Circle()
                    .stroke(style.palette.selected, lineWidth: 2)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(
                        fraction >= 0.85 ? style.palette.danger : style.palette.accent,
                        style: StrokeStyle(lineWidth: 2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 13, height: 13)
            Text(verbatim: "\(Int((fraction * 100).rounded()))%")
                .font(.ui(11.5).monospacedDigit())
                .foregroundStyle(style.palette.tertiary)
        }
        .help("\(tokens.formatted()) of \(window.formatted()) tokens of context used")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context used")
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
        .accessibilityIdentifier(RPC.text("context-meter"))
    }
}

/// One row of the list that floats above the message box.
struct Suggestion: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
}

/// Slash commands or project files, narrowed as you type.
private struct SuggestionList: View {
    let items: [Suggestion]
    let selected: Int
    let choose: (String) -> Void

    @Environment(\.deskStyle) private var style

    /// Tall enough for every row, up to eight; the rest scroll.
    static func height(for count: Int) -> CGFloat {
        min(CGFloat(count) * 31 + 9, 258)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        Button { choose(item.id) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(verbatim: item.title)
                                    .font(.code(12.5, .medium))
                                    .foregroundStyle(style.palette.primary)
                                    .lineLimit(1)
                                    .fixedSize()
                                Text(verbatim: item.detail)
                                    .font(.ui(12))
                                    .foregroundStyle(style.palette.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(index == selected ? style.palette.selected : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(item.id)
                    }
                }
                .padding(5)
            }
            .onChange(of: selected) { _, index in
                guard items.indices.contains(index) else { return }
                proxy.scrollTo(items[index].id, anchor: .center)
            }
        }
        .background(
            shape
                .fill(style.palette.elevated)
                .shadow(color: style.palette.shadow, radius: 16, x: 0, y: 6)
        )
        .overlay(shape.strokeBorder(style.palette.border, lineWidth: 1))
    }
}

/// The files of one drop, as each says where it is, kept in the order they were dropped in.
private final class DroppedFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [URL?]

    init(count: Int) {
        found = Array(repeating: nil, count: count)
    }

    func put(_ url: URL?, at place: Int) {
        lock.lock()
        if found.indices.contains(place) { found[place] = url }
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return found.compactMap { $0 }
    }
}
