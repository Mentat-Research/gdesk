import AppKit
import GrokDeskCore
import SwiftUI

/// The conversation: your messages, Grok's replies, and its work folded between them.
struct TranscriptView: View, Equatable {
    let sessionID: String
    let blocks: [TimelineBlock]
    let sending: Bool
    /// Grok has stopped to ask permission in this session.
    let asking: Bool
    let loading: Bool
    /// True when the history could not be read: what is shown is not all
    /// there is, and an empty conversation is not an empty session.
    var unreadable = false
    /// Show each stretch of work opened out unless it has been folded by hand.
    let opensWork: Bool
    /// Blocks that contain the text being looked for, and the one the reader is on.
    var found: Set<String> = []
    var current: String?
    /// The session is at rest, so one of your messages may be taken back and edited.
    var canEdit = false
    var onEdit: (TimelineEntry) -> Void = { _ in }
    let style: DeskStyle

    /// Blocks toggled by hand: opened when work is folded by default, folded when it is not.
    @State private var expanded: Set<String> = []
    @State private var atBottom = true

    private static let bottomID = "transcript-bottom"

    static func == (lhs: TranscriptView, rhs: TranscriptView) -> Bool {
        lhs.sessionID == rhs.sessionID
            && lhs.sending == rhs.sending
            && lhs.asking == rhs.asking
            && lhs.loading == rhs.loading
            && lhs.unreadable == rhs.unreadable
            && lhs.opensWork == rhs.opensWork
            && lhs.found == rhs.found
            && lhs.canEdit == rhs.canEdit
            && lhs.current == rhs.current
            && lhs.style == rhs.style
            && lhs.blocks == rhs.blocks
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if blocks.isEmpty {
                        HStack(spacing: 8) {
                            if loading {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.7)
                            }
                            Text(loading ? "Loading the conversation…"
                                : (unreadable ? "This conversation could not be read." : "No messages in this session yet."))
                                .font(.ui(13))
                                .foregroundStyle(style.palette.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 48)
                    }
                    ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                        row(block, isLast: index == blocks.count - 1)
                            .background { findMark(block.id) }
                            .padding(.top, gap(before: index))
                    }
                    if waiting {
                        WorkingRow(style: style)
                            .padding(.top, 18)
                    }
                    Color.clear
                        .frame(height: 28)
                        .id(Self.bottomID)
                        .modifier(MarksBottom(atBottom: $atBottom))
                }
                .frame(maxWidth: Layout.column, alignment: .leading)
                .padding(.horizontal, Layout.gutter)
                .padding(.top, 10)
                .frame(maxWidth: .infinity)
            }
            .modifier(OpensAtBottom(atBottom: $atBottom) { jump(proxy) })
            .overlay(alignment: .bottom) {
                if !atBottom, !blocks.isEmpty {
                    Button { jump(proxy) } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(style.palette.primary)
                            .frame(width: 30, height: 30)
                            .background(
                                Circle()
                                    .fill(style.palette.elevated)
                                    .shadow(color: style.palette.shadow, radius: 8, x: 0, y: 3)
                            )
                            .overlay(Circle().strokeBorder(style.palette.border, lineWidth: 1))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 14)
                    .help("Jump to the latest message")
                    .accessibilityLabel("Jump to latest")
                    .accessibilityIdentifier(RPC.text("jump-to-latest"))
                    .transition(.opacity)
                }
            }
            .accessibilityIdentifier(RPC.text("transcript"))
            .onAppear { jump(proxy) }
            .onChange(of: sending) { _, now in
                if now { jump(proxy) }
            }
            .onChange(of: tail) { _, _ in
                if sending, atBottom { jump(proxy) }
            }
            .onChange(of: current) { _, id in
                guard let id else { return }
                // A match inside folded work is no use unless the work is opened.
                if !opensWork, id.hasPrefix("activity-") { expanded.insert(id) }
                withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .id(loading ? sessionID + "-loading" : sessionID)
    }

    /// A wash behind each block that matches the search, stronger on the one the reader is on.
    @ViewBuilder
    private func findMark(_ id: String) -> some View {
        if found.contains(id) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(style.palette.accent.opacity(id == current ? 0.13 : 0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(style.palette.accent.opacity(id == current ? 0.55 : 0), lineWidth: 1)
                )
                .padding(.horizontal, -12)
                .padding(.vertical, -6)
                .accessibilityHidden(true)
        }
    }

    /// Grok has the message but nothing has come back yet.
    private var waiting: Bool {
        guard sending else { return false }
        if case .message(let entry)? = blocks.last { return entry.kind == .user }
        return blocks.isEmpty
    }

    /// Changes whenever the end of the transcript grows.
    private var tail: Int {
        var hasher = Hasher()
        hasher.combine(blocks.count)
        switch blocks.last {
        case .message(let entry)?, .plan(let entry)?:
            hasher.combine(entry.text.utf8.count)
        case .activity(_, let steps)?:
            hasher.combine(steps.count)
            hasher.combine(steps.last?.text.utf8.count ?? 0)
        case nil:
            break
        }
        return hasher.finalize()
    }

    private func jump(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            proxy.scrollTo(Self.bottomID, anchor: .bottom)
        }
    }

    private func gap(before index: Int) -> CGFloat {
        guard index > 0 else { return 4 }
        // A message ends with its own row of actions, which already sets it apart.
        var after: CGFloat = 0
        if case .message(let previous) = blocks[index - 1] { after = previous.kind == .assistant ? 12 : 20 }
        if case .message(let entry) = blocks[index], entry.kind == .user { return 30 - after }
        if case .message(let previous) = blocks[index - 1], previous.kind == .user { return 2 }
        return 16 - after
    }

    @ViewBuilder
    private func row(_ block: TimelineBlock, isLast: Bool) -> some View {
        switch block {
        case .message(let entry):
            if entry.kind == .user {
                UserBubble(
                    entry: entry,
                    style: style,
                    canEdit: canEdit && entry.promptIndex != nil,
                    onEdit: { onEdit(entry) },
                    expanded: $expanded
                )
            } else {
                AssistantMessage(text: entry.text, style: style)
            }
        case .plan(let entry):
            PlanCard(items: PlanItem.parse(entry.text), style: style)
        case .activity(let id, let steps):
            ActivityView(
                id: id,
                steps: steps,
                live: sending && isLast,
                asking: asking && isLast,
                opensWork: opensWork,
                style: style,
                expanded: $expanded
            )
        }
    }
}

/// Opens a session at its latest message. On macOS 15 and later the view also
/// tracks whether the reader is still at the end, so new output only pulls the
/// view down when they have not scrolled away.
private struct OpensAtBottom: ViewModifier {
    @Binding var atBottom: Bool
    /// Called when the viewport changes size while the reader is at the end:
    /// a window resize, the sidebar opening, the message box growing.
    let stayAtBottom: () -> Void

    private struct Reading: Equatable {
        var atBottom: Bool
        var viewport: CGSize
    }

    /// Used only before macOS 15.
    @State private var viewport: CGFloat = 0
    @State private var sawBottom = false

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *), !OldScrolling.forced {
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .onScrollGeometryChange(for: Reading.self) { geometry in
                    Reading(
                        atBottom: geometry.contentOffset.y + geometry.containerSize.height
                            >= geometry.contentSize.height - 140,
                        viewport: geometry.containerSize
                    )
                } action: { old, new in
                    if old.viewport != new.viewport, atBottom {
                        stayAtBottom()
                    } else {
                        atBottom = new.atBottom
                    }
                }
        } else {
            // macOS 14 cannot report where a scroll view is, so the last row
            // reports where it sits inside the viewport instead.
            content
                .defaultScrollAnchor(.bottom)
                .coordinateSpace(name: BottomEdge.space)
                .background(
                    GeometryReader { geometry in
                        Color.clear.preference(key: ViewportHeight.self, value: geometry.size.height)
                    }
                )
                .onPreferenceChange(ViewportHeight.self) { viewport = $0 }
                .onPreferenceChange(BottomEdge.self) { edge in
                    if edge.isFinite {
                        sawBottom = true
                        atBottom = edge <= viewport + 140
                    } else if sawBottom {
                        // The last row is no longer laid out at all: the reader is far above it.
                        atBottom = false
                    }
                }
        }
    }
}

/// Where the bottom of the conversation's last row is, measured from the top
/// of the viewport. Infinite while that row is not laid out.
private struct BottomEdge: PreferenceKey {
    static let space = "transcript-viewport"
    static let defaultValue: CGFloat = .infinity

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

private struct ViewportHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The last row of the conversation. Before macOS 15 it reports where it is,
/// which is how the view knows whether the reader is at the end. Without that
/// the view believed it was always at the end, pulled the reader back down on
/// every streamed word, and never offered the way back.
private struct MarksBottom: ViewModifier {
    @Binding var atBottom: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *), !OldScrolling.forced {
            content
        } else {
            content.background(
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: BottomEdge.self,
                        value: geometry.frame(in: .named(BottomEdge.space)).maxY
                    )
                }
            )
        }
    }
}

/// Lets a debug build take the macOS 14 path on a newer system, to test it.
enum OldScrolling {
    static var forced: Bool {
        #if DEBUG
        return DebugFlags.oldScrolling
        #else
        return false
        #endif
    }
}

// MARK: Messages

private struct UserBubble: View {
    let entry: TimelineEntry
    let style: DeskStyle
    let canEdit: Bool
    let onEdit: () -> Void
    @Binding var expanded: Set<String>

    @State private var hovering = false
    @State private var copied = false

    private var isLong: Bool {
        entry.text.count > 900 || entry.text.reduce(0) { $1.isNewline ? $0 + 1 : $0 } > 12
    }

    var body: some View {
        let open = expanded.contains(entry.id)
        VStack(alignment: .trailing, spacing: 4) {
            bubble(open: open)
            actions
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        // The same two actions for anyone not using a pointer: a right click or
        // the VoiceOver menu and actions list reach them without hovering.
        .contextMenu {
            if !entry.text.isEmpty { Button("Copy") { copy() } }
            if canEdit { Button("Edit…", action: onEdit) }
        }
        .accessibilityAction(named: "Copy message") { copy() }
        .accessibilityAction(named: "Edit message") { if canEdit { onEdit() } }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
    }

    /// Copy and Edit, shown while the pointer is on the message.
    private var actions: some View {
        HStack(spacing: 12) {
            if !entry.text.isEmpty {
                Button(action: copy) {
                    action(copied ? "checkmark" : "doc.on.doc", copied ? "Copied" : "Copy")
                }
                .buttonStyle(.plain)
                .help("Copy this message")
                .accessibilityLabel("Copy message")
            }
            if canEdit {
                Button(action: onEdit) {
                    action("pencil", "Edit")
                }
                .buttonStyle(.plain)
                .help("Take the conversation back to this message and edit it")
                .accessibilityLabel("Edit message")
                .accessibilityIdentifier("edit-\(entry.promptIndex ?? -1)")
            }
        }
        .padding(.trailing, 4)
        .frame(height: 18)
        .opacity(actionsShown ? 1 : 0)
        // Invisible buttons must not swallow clicks meant for the text selection beside them.
        .allowsHitTesting(actionsShown)
    }

    private var actionsShown: Bool {
        #if DEBUG
        // A scripted run has no pointer to hover with.
        if DebugFlags.showsHoverActions { return true }
        #endif
        return hovering || copied
    }

    private func action(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
            Text(title)
                .font(.ui(11, .medium))
        }
        .foregroundStyle(style.palette.tertiary)
        .frame(height: 18)
        .contentShape(Rectangle())
    }

    private func bubble(open: Bool) -> some View {
        HStack(spacing: 0) {
            Spacer(minLength: 72)
            VStack(alignment: .leading, spacing: 8) {
                if !entry.attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(entry.attachments.enumerated()), id: \.offset) { _, name in
                            HStack(spacing: 5) {
                                Image(systemName: name == "Image" || name == "Pasted image" ? "photo" : "paperclip")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text(verbatim: name)
                                    .font(.ui(12))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .foregroundStyle(style.palette.secondary)
                        }
                    }
                }
                if !entry.text.isEmpty {
                    Text(verbatim: entry.text)
                        .font(.ui(style.fontSize))
                        .foregroundStyle(style.palette.primary)
                        .lineSpacing((style.fontSize * 0.28).rounded())
                        .lineLimit(isLong && !open ? 8 : nil)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isLong {
                    Button(open ? "Show less" : "Show more") {
                        if open { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
                    }
                    .buttonStyle(.plain)
                    .font(.ui(12, .medium))
                    .foregroundStyle(style.palette.secondary)
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(style.palette.bubble)
            )
        }
    }
}

/// One of Grok's replies, with a way to copy it.
private struct AssistantMessage: View {
    let text: String
    let style: DeskStyle

    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            MarkdownView(text: text, style: style)
                .equatable()
            Button(action: copy) {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .medium))
                    Text(copied ? "Copied" : "Copy")
                        .font(.ui(11, .medium))
                }
                .foregroundStyle(style.palette.tertiary)
                .frame(height: 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hovering || copied ? 1 : 0)
            .help("Copy this reply as Markdown")
            .accessibilityLabel("Copy reply")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { Button("Copy") { copy() } }
        .accessibilityAction(named: "Copy reply") { copy() }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
    }
}

private struct WorkingRow: View {
    let style: DeskStyle
    @State private var dim = false

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(style.palette.accent)
                .frame(width: 7, height: 7)
                .opacity(dim ? 0.25 : 1)
                .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: dim)
            Text("Working…")
                .font(.ui(13))
                .foregroundStyle(style.palette.secondary)
        }
        .onAppear { dim = true }
    }
}

// MARK: Plan

private struct PlanCard: View {
    let items: [PlanItem]
    let style: DeskStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Plan")
                    .font(.ui(12, .semibold))
                    .foregroundStyle(style.palette.secondary)
                Spacer()
                Text("\(items.filter(\.isDone).count) of \(items.count)")
                    .font(.ui(12).monospacedDigit())
                    .foregroundStyle(style.palette.tertiary)
            }
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: symbol(item))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(item.isActive ? style.palette.accent : style.palette.tertiary)
                        .frame(width: 14)
                        .accessibilityLabel(statusName(item))
                    Text(Inline.render(item.text, style: style, size: 13))
                        .font(.ui(13, item.isActive ? .medium : .regular))
                        .foregroundStyle(item.isDone ? style.palette.secondary : style.palette.primary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(style.palette.elevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(style.palette.hairline, lineWidth: 1)
        )
    }

    private func statusName(_ item: PlanItem) -> String {
        switch item.status {
        case "completed": return "Done"
        case "in_progress": return "In progress"
        case "cancelled": return "Cancelled"
        default: return "To do"
        }
    }

    private func symbol(_ item: PlanItem) -> String {
        switch item.status {
        case "completed": return "checkmark.circle.fill"
        case "in_progress": return "smallcircle.filled.circle"
        case "cancelled": return "minus.circle"
        default: return "circle"
        }
    }
}

// MARK: Activity

/// A stretch of Grok's work. Closed, it is one line; open, it lists every step.
private struct ActivityView: View {
    let id: String
    let steps: [TimelineEntry]
    let live: Bool
    let asking: Bool
    let opensWork: Bool
    let style: DeskStyle
    @Binding var expanded: Set<String>

    @State private var hovering = false

    private var palette: DeskPalette { style.palette }
    private var tools: [ToolCard] { steps.compactMap(\.tool) }
    private var open: Bool { opensWork != expanded.contains(id) }

    private var digest: ActivityDigest {
        ActivitySummary.digest(
            tools.map { (category: RenderCache.shared.presentation($0).category, outcome: $0.outcome) },
            live: live
        )
    }

    var body: some View {
        if tools.isEmpty {
            ThoughtText(
                id: id,
                text: steps
                    .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n"),
                style: style,
                expanded: $expanded
            )
        } else {
            VStack(alignment: .leading, spacing: 0) {
                header
                if open {
                    stepList
                        .padding(.top, 10)
                }
            }
        }
    }

    private var header: some View {
        Button {
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        } label: {
            HStack(spacing: 7) {
                if live {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.6)
                        .frame(width: 13, height: 13)
                }
                let digest = digest
                Text(verbatim: live ? liveLabel : digest.headline)
                    .font(.ui(13))
                    .foregroundStyle(hovering ? palette.primary : palette.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if digest.failed > 0 {
                    Text("\(digest.failed) failed")
                        .font(.ui(12))
                        .foregroundStyle(palette.danger)
                        .fixedSize()
                }
                if !live {
                    ForEach(digest.notes, id: \.self) { note in
                        Text(verbatim: note)
                            .font(.ui(12))
                            .foregroundStyle(palette.tertiary)
                            .fixedSize()
                    }
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(palette.tertiary)
                    .rotationEffect(.degrees(open ? 90 : 0))
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var stepList: some View {
        LazyVStack(alignment: .leading, spacing: 9) {
            ForEach(steps) { step in
                if step.tool != nil {
                    ToolRow(entry: step, live: live, style: style, expanded: $expanded)
                } else {
                    Text(verbatim: step.text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.ui(13))
                        .foregroundStyle(palette.secondary)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.leading, 18)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(palette.border)
                .frame(width: 1)
                .padding(.leading, 5)
        }
    }

    private var liveLabel: String {
        if asking { return "Waiting for your answer…" }
        guard let last = steps.last else { return "Working…" }
        guard let tool = last.tool else { return "Thinking…" }
        let shown = RenderCache.shared.presentation(tool)
        guard tool.isRunning else { return "Working…" }
        return shown.detail.isEmpty ? "\(shown.activeVerb)…" : "\(shown.activeVerb) \(shown.detail)…"
    }
}

private struct ThoughtText: View {
    let id: String
    let text: String
    let style: DeskStyle
    @Binding var expanded: Set<String>

    var body: some View {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let long = body.count > 320
        let open = expanded.contains(id)
        let words = Text(verbatim: body)
            .font(.ui(13))
            .foregroundStyle(style.palette.secondary)
            .lineSpacing(3)
            .lineLimit(long && !open ? 4 : nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        if long {
            // A button, so the keyboard and VoiceOver can open it as a click can.
            Button {
                if open { expanded.remove(id) } else { expanded.insert(id) }
            } label: {
                words
            }
            .buttonStyle(.plain)
            .help(open ? "Click to collapse" : "Click to read all of it")
            .accessibilityHint(open ? "Shows less of this note" : "Shows all of this note")
        } else {
            words
        }
    }
}

private struct ToolRow: View {
    let entry: TimelineEntry
    /// A step only counts as running while Grok is still working on this turn.
    /// A turn that was stopped leaves its last step unfinished for good.
    let live: Bool
    let style: DeskStyle
    @Binding var expanded: Set<String>

    @State private var hovering = false

    private var palette: DeskPalette { style.palette }

    var body: some View {
        if let tool = entry.tool {
            let shown = RenderCache.shared.presentation(tool)
            let open = expanded.contains(entry.id)
            let running = live && tool.isRunning
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    if open { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: symbol(shown.category))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.tertiary)
                            .frame(width: 15)
                            .accessibilityHidden(true)
                        // Past tense only for what happened. A call that was declined
                        // or never ran is named for what it would have done.
                        Text(verbatim: running ? shown.activeVerb : (tool.outcome == .done || tool.outcome == .failed ? shown.verb : shown.intent))
                            .font(.ui(13, .medium))
                            .foregroundStyle(hovering ? palette.primary : palette.secondary)
                            .fixedSize()
                        if !shown.detail.isEmpty {
                            Text(verbatim: shown.detail)
                                .font(shown.monospaced ? .code(12) : .ui(13))
                                .foregroundStyle(palette.secondary.opacity(0.85))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if tool.outcome == .failed {
                            Text("Failed")
                                .font(.ui(11, .medium))
                                .foregroundStyle(palette.danger)
                                .fixedSize()
                        } else if tool.outcome == .declined {
                            Text("Declined")
                                .font(.ui(11, .medium))
                                .foregroundStyle(palette.tertiary)
                                .fixedSize()
                        } else if tool.outcome == .unfinished, !live {
                            Text("Not run")
                                .font(.ui(11, .medium))
                                .foregroundStyle(palette.tertiary)
                                .fixedSize()
                        } else if running {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.55)
                                .frame(width: 12, height: 12)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }

                if open {
                    ToolDetail(tool: tool, style: style)
                }
            }
            .accessibilityIdentifier(RPC.text("tool-card"))
        }
    }

    private func symbol(_ category: ToolCategory) -> String {
        switch category {
        case .execute: return "terminal"
        case .read: return "doc.text"
        case .edit: return "pencil"
        case .search: return "magnifyingglass"
        case .fetch: return "globe"
        case .plan: return "checklist"
        case .agent: return "person.2"
        case .other: return "wrench.and.screwdriver"
        }
    }
}

/// What a tool was given and what it returned, trimmed to a readable length.
private struct ToolDetail: View {
    let tool: ToolCard
    let style: DeskStyle

    var body: some View {
        let input = Self.input(tool)
        let output = Self.output(tool)
        VStack(alignment: .leading, spacing: 10) {
            if let edit = Self.edit(tool, palette: style.palette) {
                Text(edit)
                    .font(.code(11.5))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !input.isEmpty {
                Text(verbatim: input)
                    .font(.code(11.5))
                    .foregroundStyle(style.palette.primary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !output.isEmpty {
                if !input.isEmpty {
                    Rectangle()
                        .fill(style.palette.hairline)
                        .frame(height: 1)
                }
                Text(verbatim: output)
                    .font(.code(11.5))
                    .foregroundStyle(style.palette.secondary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if input.isEmpty, output.isEmpty {
                Text("No details recorded.")
                    .font(.ui(12))
                    .foregroundStyle(style.palette.tertiary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(style.palette.code)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(style.palette.hairline, lineWidth: 1)
        )
        .padding(.leading, 22)
    }

    private static func object(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func input(_ tool: ToolCard) -> String {
        guard let object = object(tool.input) else { return clip(tool.input, lines: 14) }
        if object.isEmpty { return "" }
        if let command = object["command"] as? String { return clip(command, lines: 16) }
        if let file = (object["file_path"] ?? object["target_file"]) as? String {
            if let content = object["content"] as? String {
                return file + "\n\n" + clip(content, lines: 14)
            }
            if object.count == 1 { return file }
        }
        if let url = object["url"] as? String, object.count == 1 { return url }
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
           let pretty = String(data: data, encoding: .utf8) {
            return clip(pretty.replacingOccurrences(of: "\\/", with: "/"), lines: 16)
        }
        return clip(tool.input, lines: 14)
    }

    /// A search-and-replace shown as removed and added lines.
    private static func edit(_ tool: ToolCard, palette: DeskPalette) -> AttributedString? {
        guard let object = object(tool.input), object["old_string"] != nil else { return nil }
        return ToolPreview.change(object, palette: palette)
    }

    private static func output(_ tool: ToolCard) -> String {
        guard !tool.output.isEmpty else { return "" }
        if let object = object(tool.output) {
            for key in ["output", "stdout", "result", "content", "text", "message"] {
                if let value = object[key] as? String, !value.isEmpty { return clip(value, lines: 18) }
            }
        }
        return clip(tool.output, lines: 18)
    }

    private static func clip(_ text: String, lines limit: Int) -> String {
        ToolPreview.clip(text, lines: limit)
    }
}

/// How a tool's input is shown, in the transcript and in a permission request.
enum ToolPreview {
    /// A write or a search-and-replace as coloured lines: the path, then what
    /// is removed and what is added. Nil when the input is neither.
    static func change(
        _ object: [String: Any],
        palette: DeskPalette,
        lines limit: Int = 10,
        characters: Int = 2400
    ) -> AttributedString? {
        let old = object["old_string"] as? String
        let new = (object["new_string"] as? String) ?? (object["content"] as? String)
        guard old != nil || new != nil else { return nil }
        var text = AttributedString()
        if let file = (object["file_path"] ?? object["path"] ?? object["target_file"]) as? String {
            var line = AttributedString(file)
            line.foregroundColor = palette.secondary
            text += line
        }
        // A blank line sets the change apart from the path. No trailing newline.
        var separator = text.characters.isEmpty ? "" : "\n\n"
        for (prefix, body, color) in [("− ", old, palette.danger), ("+ ", new, palette.success)] {
            guard let body, !body.isEmpty else { continue }
            for line in clip(body, lines: limit, characters: characters).split(separator: "\n", omittingEmptySubsequences: false) {
                var piece = AttributedString(separator + prefix + line)
                piece.foregroundColor = color
                text += piece
                separator = "\n"
            }
        }
        return text
    }

    /// Whether `clip` with these limits would leave some of the text out.
    static func isCut(_ text: String, lines limit: Int, characters: Int) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > characters { return true }
        var lines = 1
        for character in trimmed where character.isNewline {
            lines += 1
            if lines > limit { return true }
        }
        return false
    }

    /// A write or a search-and-replace in full, as plain text: the path, what
    /// is removed, what is added. Nothing is left out.
    static func wholeChange(_ object: [String: Any]) -> String {
        let old = object["old_string"] as? String
        let new = (object["new_string"] as? String) ?? (object["content"] as? String)
        var parts: [String] = []
        if let file = (object["file_path"] ?? object["path"] ?? object["target_file"]) as? String {
            parts.append(file)
        }
        for (prefix, body) in [("− ", old), ("+ ", new)] {
            guard let body, !body.isEmpty else { continue }
            parts.append(body.split(separator: "\n", omittingEmptySubsequences: false)
                .map { prefix + $0 }.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    static func clip(_ text: String, lines limit: Int, characters: Int = 2400) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let head = trimmed.prefix(characters)
        let lines = head.split(separator: "\n", omittingEmptySubsequences: false)
        var kept = lines.prefix(limit).joined(separator: "\n")
        if lines.count > limit {
            kept += "\n… \(lines.count - limit)+ more lines"
        } else if head.count < trimmed.count {
            kept += "\n… \(trimmed.count - head.count) more characters"
        }
        return kept
    }
}
