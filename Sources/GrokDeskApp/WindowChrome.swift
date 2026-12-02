import AppKit
import SwiftUI

/// Where the window controls sit, so the layout can leave room for them.
struct ChromeMetrics: Equatable {
    /// Width to keep clear at the leading edge of the top strip.
    var leadingInset: CGFloat = 78
    var fullScreen = false
}

/// Makes the window one continuous surface: no title bar strip, content to the
/// top edge, and the close/minimise/zoom buttons centred in a 52 pt top strip.
struct WindowChrome: NSViewRepresentable {
    static let stripHeight: CGFloat = 52
    static let buttonLeading: CGFloat = 19

    @Binding var metrics: ChromeMetrics

    func makeNSView(context: Context) -> ChromeView {
        let view = ChromeView()
        view.onMetrics = { value in
            if metrics != value { metrics = value }
        }
        return view
    }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.onMetrics = { value in
            if metrics != value { metrics = value }
        }
    }

    final class ChromeView: NSView {
        var onMetrics: ((ChromeMetrics) -> Void)?
        private var observers: [NSObjectProtocol] = []

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }

            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = false

            // AppKit puts the buttons back whenever it lays the title bar out again.
            let names: [Notification.Name] = [
                NSWindow.didResizeNotification,
                NSWindow.didEndLiveResizeNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification,
                NSWindow.didBecomeMainNotification,
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification,
                NSWindow.didChangeScreenNotification,
                // Posted after every event the window handles. A sheet, a title
                // change or an appearance switch can each re-lay the title bar
                // without any more specific notice, so this is the catch-all.
                NSWindow.didUpdateNotification,
            ]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: nil
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.placeButtons() }
                })
            }
            placeButtons()
            DispatchQueue.main.async { [weak self] in self?.placeButtons() }
        }

        private func placeButtons() {
            guard let window else { return }
            let fullScreen = window.styleMask.contains(.fullScreen)
            let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            let buttons = kinds.compactMap { window.standardWindowButton($0) }
            guard buttons.count == 3,
                  let titlebar = buttons[0].superview,
                  let container = titlebar.superview,
                  let frameView = container.superview,
                  !fullScreen else {
                onMetrics?(ChromeMetrics(leadingInset: fullScreen ? 12 : 78, fullScreen: fullScreen))
                return
            }

            let height = WindowChrome.stripHeight
            var frame = container.frame
            if abs(frame.height - height) > 0.5 || abs(frame.maxY - frameView.bounds.height) > 0.5 {
                frame.size.height = height
                frame.origin.y = frameView.bounds.height - height
                container.frame = frame
            }
            if abs(titlebar.frame.height - height) > 0.5 {
                titlebar.frame = container.bounds
            }

            let step = max(buttons[1].frame.minX - buttons[0].frame.minX, buttons[0].frame.width + 6)
            for (offset, button) in buttons.enumerated() {
                let origin = NSPoint(
                    x: WindowChrome.buttonLeading + CGFloat(offset) * step,
                    y: ((height - button.frame.height) / 2).rounded()
                )
                if button.frame.origin != origin { button.setFrameOrigin(origin) }
            }
            onMetrics?(ChromeMetrics(leadingInset: (buttons[2].frame.maxX + 12).rounded(), fullScreen: false))
        }
    }
}

/// An empty stretch of the top strip. Drag it to move the window, double-click to zoom.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
                switch action {
                case "Minimize": window.performMiniaturize(nil)
                case "None": break
                default: window.performZoom(nil)
                }
                return
            }
            window.performDrag(with: event)
        }
    }
}
