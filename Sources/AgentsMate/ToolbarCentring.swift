import AppKit
import SwiftUI

/// Keeps the toolbar's centred item, the app's tabs, in the middle of the
/// window while an agent is docked beside a tab.
///
/// A tab's details panel made with `.inspector` is a split view, even while it
/// is closed. AppKit centres the toolbar over the content side of a split view
/// whose inspector runs the window's full height, not over the window. With an
/// agent docked that split view is only as wide as the tab, so the tabs slid
/// left by half the docked agent's width. An inspector that starts under the
/// toolbar leaves them where they are, so every inspector in the tab is made one.
/// macOS 27.3 follows this; 27.0 does not, and there the tabs still move.
///
/// Put it behind the tab's content: only the tab's split views change, never
/// the app's own around it.
struct ToolbarCentring: NSViewRepresentable {
    func makeNSView(context: Context) -> Watcher { Watcher() }

    func updateNSView(_ view: Watcher, context: Context) { view.schedule() }

    /// Takes the full height from every inspector under `root` that belongs to the tab `marker` is behind: its split
    /// view is over the marker, and does not hold the marker as the app's own split views around the tab do.
    static func apply(under root: NSView, behind marker: NSView) {
        let area = marker.convert(marker.bounds, to: nil)
        for (controller, split) in splitViews(under: root) where !marker.isDescendant(of: split) {
            let middle = split.convert(split.bounds, to: nil).midX
            guard middle > area.minX, middle < area.maxX else { continue }
            for item in controller.splitViewItems where item.behavior == .inspector && item.allowsFullHeightLayout {
                item.allowsFullHeightLayout = false
            }
        }
    }

    static func splitViews(under root: NSView) -> [(NSSplitViewController, NSSplitView)] {
        var found: [(NSSplitViewController, NSSplitView)] = []
        if let split = root as? NSSplitView, let controller = split.delegate as? NSSplitViewController {
            found.append((controller, split))
        }
        return found + root.subviews.flatMap(splitViews)
    }

    final class Watcher: NSView {
        private var pending = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSSplitView.didResizeSubviewsNotification, object: nil)
            guard window != nil else { return }
            // A tab builds its split view when it is first shown, and again each time it is chosen.
            center.addObserver(self, selector: #selector(splitViewResized(_:)),
                               name: NSSplitView.didResizeSubviewsNotification, object: nil)
            schedule()
        }

        @objc private func splitViewResized(_ note: Notification) {
            guard let window, (note.object as? NSView)?.window === window else { return }
            schedule()
        }

        /// After the layout that asked: a split view's items are not to change in the middle of one.
        func schedule() {
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                guard let root = self.window?.contentView else { return }
                ToolbarCentring.apply(under: root, behind: self)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
