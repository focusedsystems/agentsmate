import AppKit
import SwiftUI

/// The width rules of a column at the window's trailing edge, beside a
/// terminal: where it opens, how far it may be dragged, and what is kept.
public enum TrailingColumnWidth {
    /// The share of the window a column opens at until the person drags it.
    public static let defaultShare: CGFloat = 0.4
    /// The grab area of the divider, centred on the line.
    public static let handleWidth: CGFloat = 9

    /// The width the column opens at: 40 percent of the window, within its limits.
    public static func defaultWidth(container: CGFloat, minimum: CGFloat, reserved: CGFloat) -> CGFloat {
        clamp((container * defaultShare).rounded(), container: container, minimum: minimum, reserved: reserved)
    }

    /// The widest the column may be: everything but what the content keeps.
    /// There is no fixed cap, so a large display gives a wide diff.
    public static func maximum(container: CGFloat, minimum: CGFloat, reserved: CGFloat) -> CGFloat {
        max(minimum, container - reserved - 1)
    }

    public static func clamp(_ width: CGFloat, container: CGFloat, minimum: CGFloat, reserved: CGFloat) -> CGFloat {
        min(max(width, minimum), maximum(container: container, minimum: minimum, reserved: reserved))
    }

    /// The width shown: a width the person dragged to (this window's, else
    /// the app's last), or the default; never outside the limits.
    public static func shown(window: Double?, app: Double?, container: CGFloat, minimum: CGFloat,
                             reserved: CGFloat) -> CGFloat {
        if let chosen = [window, app].compactMap({ $0 }).first(where: { $0 > 0 }) {
            return clamp(CGFloat(chosen), container: container, minimum: minimum, reserved: reserved)
        }
        return defaultWidth(container: container, minimum: minimum, reserved: reserved)
    }
}

/// The divider's grab area: an AppKit view, so it sits above a live terminal
/// that would otherwise take the mouse, shows the resize pointer over its
/// whole width, and tracks a drag in both directions without losing it.
public struct ColumnResizeHandle: NSViewRepresentable {
    /// The pointer moved this far from where the drag began; positive is leftward, which widens a trailing column.
    let changed: (CGFloat) -> Void
    let ended: () -> Void
    let reset: () -> Void

    public init(changed: @escaping (CGFloat) -> Void, ended: @escaping () -> Void, reset: @escaping () -> Void) {
        self.changed = changed
        self.ended = ended
        self.reset = reset
    }

    public func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        view.update(changed: changed, ended: ended, reset: reset)
        return view
    }

    public func updateNSView(_ view: HandleView, context: Context) {
        view.update(changed: changed, ended: ended, reset: reset)
    }

    public final class HandleView: NSView {
        private var changed: (CGFloat) -> Void = { _ in }
        private var ended: () -> Void = {}
        private var reset: () -> Void = {}
        private var start: CGFloat?

        func update(changed: @escaping (CGFloat) -> Void, ended: @escaping () -> Void, reset: @escaping () -> Void) {
            self.changed = changed
            self.ended = ended
            self.reset = reset
        }

        public override var mouseDownCanMoveWindow: Bool { false }
        public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        public override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        public override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                start = nil
                reset()
                return
            }
            start = event.locationInWindow.x
        }

        public override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            changed(start - event.locationInWindow.x)
        }

        public override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            ended()
        }
    }
}

/// A resizable column at the trailing edge: the content, a divider, the
/// column. Only a drag the person makes is saved, at its end; a layout pass
/// never is. The width is kept per window, and the last dragged width is the
/// app's for new windows. Double-click the divider for the default width.
struct TrailingColumnModifier<Column: View>: ViewModifier {
    let isPresented: Bool
    let minimum: CGFloat
    /// What the content keeps beside the column, such as a sidebar and a usable terminal.
    let reserved: CGFloat
    let label: String
    @Binding var windowWidth: Double
    let appKey: String
    let column: () -> Column

    @State private var container: CGFloat = 0
    @State private var dragStart: CGFloat?
    @State private var live: CGFloat?

    private var appWidth: Double { UserDefaults.standard.double(forKey: appKey) }

    private var width: CGFloat {
        let shown = TrailingColumnWidth.shown(window: windowWidth, app: appWidth, container: container,
                                              minimum: minimum, reserved: reserved)
        return live.map { TrailingColumnWidth.clamp($0, container: container, minimum: minimum, reserved: reserved) } ?? shown
    }

    func body(content: Content) -> some View {
        HStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if isPresented {
                Divider()
                    .frame(width: 1)
                column()
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { container = $0 }
        .overlay(alignment: .trailing) {
            if isPresented {
                handle
                    .frame(width: TrailingColumnWidth.handleWidth)
                    .frame(maxHeight: .infinity)
                    .offset(x: -(width + 0.5) + TrailingColumnWidth.handleWidth / 2)
            }
        }
    }

    private var handle: some View {
        let current = width
        return ColumnResizeHandle(
            changed: { delta in
                let start = dragStart ?? current
                dragStart = start
                live = start + delta
            },
            ended: {
                if let live {
                    let kept = Double(TrailingColumnWidth.clamp(live, container: container, minimum: minimum, reserved: reserved))
                    windowWidth = kept
                    UserDefaults.standard.set(kept, forKey: appKey)
                }
                live = nil
                dragStart = nil
            },
            reset: {
                windowWidth = 0
                UserDefaults.standard.removeObject(forKey: appKey)
            })
        .accessibilityElement()
        .accessibilityLabel("\(label) divider")
        .accessibilityValue("\(Int(current)) points wide")
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 40 : -40
            let kept = Double(TrailingColumnWidth.clamp(current + step, container: container, minimum: minimum, reserved: reserved))
            windowWidth = kept
            UserDefaults.standard.set(kept, forKey: appKey)
        }
        .help("Drag to resize. Double-click for the default width.")
    }
}

public extension View {
    /// A column at the window's trailing edge with a divider the person drags.
    ///
    /// - Parameters:
    ///   - isPresented: whether the column shows.
    ///   - minimum: the narrowest the column is drawn.
    ///   - reserved: what the content beside it keeps; the column is never dragged into it.
    ///   - label: the column's name, for the divider's accessibility label.
    ///   - windowWidth: this window's dragged width (keep it in `@SceneStorage`); 0 until the person drags.
    ///   - appKey: the user-defaults key of the app's last dragged width, which a new window starts from.
    func trailingColumn<Column: View>(isPresented: Bool, minimum: CGFloat, reserved: CGFloat, label: String,
                                      windowWidth: Binding<Double>, appKey: String,
                                      @ViewBuilder column: @escaping () -> Column) -> some View {
        modifier(TrailingColumnModifier(isPresented: isPresented, minimum: minimum, reserved: reserved, label: label,
                                        windowWidth: windowWidth, appKey: appKey, column: column))
    }
}
