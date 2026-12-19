import SwiftUI
import AppKit

extension View {
    /// Keeps the window inside the screen: never taller than the visible area (menu bar and
    /// Dock excluded), and moved up/left if any part of it hangs off the screen.
    /// If the content is taller than the screen (small laptop screen, Auto setup warnings
    /// open…), it scrolls instead of being cut off.
    func fitsScreen() -> some View { modifier(FitsScreen()) }
}

private struct FitsScreen: ViewModifier {
    @State private var contentHeight: CGFloat = 0
    @State private var available: CGFloat = (NSScreen.main?.visibleFrame.height ?? 900) - 40

    func body(content: Content) -> some View {
        let maxHeight = max(available, 300)
        ScrollView(.vertical) {
            content
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { g in
                    Color.clear.preference(key: ContentHeightKey.self, value: g.size.height)
                })
        }
        .scrollIndicators(contentHeight > maxHeight ? .automatic : .never)
        .frame(height: contentHeight > 0 ? min(contentHeight, maxHeight) : nil)
        .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
        .background(WindowKeeper { h in if abs(h - available) > 1 { available = h } })
    }
}

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Watches the hosting window. When it opens, resizes, or moves to another screen:
/// reports the height available for content and pulls the window back fully on screen.
private struct WindowKeeper: NSViewRepresentable {
    let onAvailableHeight: (CGFloat) -> Void

    func makeNSView(context: Context) -> KeeperView { KeeperView() }

    func updateNSView(_ view: KeeperView, context: Context) {
        view.onAvailableHeight = onAvailableHeight
    }

    final class KeeperView: NSView {
        var onAvailableHeight: ((CGFloat) -> Void)?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.keepOnScreen()
                })
            }
            observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                object: nil, queue: .main) { [weak self] _ in
                self?.keepOnScreen()
            })
            DispatchQueue.main.async { [weak self] in self?.keepOnScreen() }
        }

        deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

        private func keepOnScreen() {
            guard let window, let screen = window.screen ?? NSScreen.main else { return }
            let visible = screen.visibleFrame
            let titleBar = window.frame.height - window.contentLayoutRect.height
            onAvailableHeight?(visible.height - titleBar - 8)

            var origin = window.frame.origin
            let size = window.frame.size
            // Top edge never above the menu bar; bottom edge never below the Dock.
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
            origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
            if origin != window.frame.origin { window.setFrameOrigin(origin) }
        }
    }
}
