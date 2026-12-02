import AppKit
import GrokDeskCore
import SwiftUI

/// Type a few letters, press Return, be in that session.
struct QuickSwitcher: View {
    @ObservedObject var model: AppModel

    @Environment(\.deskStyle) private var style
    @State private var query = ""
    @State private var index = 0
    @FocusState private var focused: Bool

    private var palette: DeskPalette { style.palette }

    private var hits: [SessionSearch.Hit] {
        SessionSearch.hits(query: query, in: model.workspace)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        ZStack(alignment: .top) {
            Color.black.opacity(palette.isDark ? 0.35 : 0.14)
                .contentShape(Rectangle())
                .onTapGesture { close() }
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.tertiary)
                        .accessibilityHidden(true)
                    TextField("", text: $query, prompt: Text("Go to session…").foregroundColor(palette.tertiary))
                        .textFieldStyle(.plain)
                        .font(.ui(15))
                        .foregroundStyle(palette.primary)
                        .tint(palette.accent)
                        .focused($focused)
                        .accessibilityLabel("Go to session")
                        .accessibilityIdentifier(RPC.text("quick-open-field"))
                        .onSubmit(open)
                        .onKeyPress(.upArrow, phases: .down) { _ in
                            index = max(index - 1, 0)
                            return .handled
                        }
                        .onKeyPress(.downArrow, phases: .down) { _ in
                            index = min(index + 1, max(hits.count - 1, 0))
                            return .handled
                        }
                        .onKeyPress(.escape, phases: .down) { _ in
                            close()
                            return .handled
                        }
                }
                .padding(.horizontal, 16)
                .frame(height: 48)

                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: 1)

                let results = hits
                if results.isEmpty {
                    Text("No session matches")
                        .font(.ui(13))
                        .foregroundStyle(palette.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 22)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 1) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { position, hit in
                                    Button {
                                        index = position
                                        open()
                                    } label: {
                                        row(hit, selected: position == index)
                                    }
                                    .buttonStyle(.plain)
                                    .id(hit.id)
                                }
                            }
                            .padding(6)
                        }
                        // Only as tall as the matches, so a short list is a short panel.
                        .frame(height: min(CGFloat(results.count) * 35 + 11, 348))
                        .onChange(of: index) { _, value in
                            guard results.indices.contains(value) else { return }
                            proxy.scrollTo(results[value].id, anchor: .center)
                        }
                    }
                }
            }
            .frame(width: 560)
            .background(
                shape
                    .fill(palette.elevated)
                    .shadow(color: Color.black.opacity(palette.isDark ? 0.5 : 0.2), radius: 30, x: 0, y: 14)
            )
            .overlay(shape.strokeBorder(palette.border, lineWidth: 1))
            .padding(.top, 96)
            .accessibilityIdentifier(RPC.text("quick-open-panel"))
        }
        .onAppear {
            // The message box holds the keyboard until this panel is on screen, so ask twice.
            focused = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { focused = true }
        }
        .onChange(of: query) { _, _ in index = 0 }
    }

    private func row(_ hit: SessionSearch.Hit, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: hit.title)
                .font(.ui(13.5))
                .foregroundStyle(palette.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if model.workspace.isPinned(hit.id) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(palette.tertiary)
                    .accessibilityLabel("Pinned")
            }
            Text(verbatim: hit.project)
                .font(.ui(12))
                .foregroundStyle(palette.tertiary)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? palette.selected : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func open() {
        let results = hits
        guard results.indices.contains(index) else { return }
        model.select(sessionID: results[index].id)
        close()
    }

    private func close() {
        model.quickOpenShown = false
    }
}

/// Gives a session a name of your own. Grok's title is left alone.
struct RenameSheet: View {
    @ObservedObject var model: AppModel
    let sessionID: String

    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        SheetStyle(model: model) { style in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename session")
                    .font(.system(size: 18, weight: .semibold, design: style.serif ? .serif : .default))
                    .foregroundStyle(style.palette.primary)
                TextField("", text: $name, prompt: Text(grokTitle).foregroundColor(style.palette.tertiary))
                    .textFieldStyle(.plain)
                    .font(.ui(14))
                    .foregroundStyle(style.palette.primary)
                    .tint(style.palette.accent)
                    .focused($focused)
                    .accessibilityLabel("Session name")
                    .accessibilityIdentifier(RPC.text("rename-field"))
                    .onSubmit(save)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(style.palette.field))
                Text("Leave it empty to go back to Grok's title. Only GDesk shows this name.")
                    .font(.ui(12))
                    .foregroundStyle(style.palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") { model.renamingSessionID = nil }
                        .buttonStyle(QuietButtonStyle())
                        .keyboardShortcut(.cancelAction)
                    Button("Rename", action: save)
                        .buttonStyle(InkButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(22)
            .frame(width: 420)
        }
        .onAppear {
            name = model.workspace.customTitles[sessionID] ?? grokTitle
            focused = true
        }
    }

    private var grokTitle: String {
        model.workspace.session(id: sessionID)?.title ?? ""
    }

    private func save() {
        model.rename(sessionID, to: name)
    }
}
