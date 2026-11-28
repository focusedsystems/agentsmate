import SwiftUI

/// Where the sidebar's header ends, shared with All Agents' header only.
/// The sidebar writes it and must never observe it.
@MainActor
final class SidebarHeaderEdge: ObservableObject {
    @Published private(set) var bottom: CGFloat?

    /// Record a measurement. A change smaller than a point is layout noise,
    /// and publishing it would only cause another layout.
    func report(_ value: CGFloat?) {
        guard let value else {
            if bottom != nil { bottom = nil }
            return
        }
        guard value.isFinite else { return }
        if let bottom, abs(bottom - value) < 1 { return }
        bottom = value
    }
}
