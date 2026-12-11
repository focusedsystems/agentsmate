/// The tabs the window has shown, for Back and Forward: a browser's history
/// for one window. Choosing a tab, or a link that opens one, adds to it.
public struct AgentsTabHistory: Equatable, Sendable {
    public private(set) var back: [AgentsTab] = []
    public private(set) var forward: [AgentsTab] = []

    public init() {}

    public var canGoBack: Bool { !back.isEmpty }
    public var canGoForward: Bool { !forward.isEmpty }

    /// The window moved from `old` to `new`; anything ahead is dropped.
    public mutating func moved(from old: AgentsTab, to new: AgentsTab) {
        guard old != new else { return }
        back.append(old)
        forward.removeAll()
    }

    /// The tab before `current`, which becomes the one Forward returns to.
    public mutating func goBack(from current: AgentsTab) -> AgentsTab? {
        guard let previous = back.popLast() else { return nil }
        forward.append(current)
        return previous
    }

    public mutating func goForward(from current: AgentsTab) -> AgentsTab? {
        guard let next = forward.popLast() else { return nil }
        back.append(current)
        return next
    }
}
