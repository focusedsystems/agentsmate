import Foundation

/// One Mac's side of the open lanes: the hub's board as last read, the
/// person's own actions made since the hub last had them, and which lanes this
/// Mac has seen on the hub.
///
/// The only way anything is recorded is Rod opening, closing or selecting a
/// lane, so an empty or half-loaded app has nothing to publish and nothing to
/// erase. It is saved with every action, so a crash or SIGKILL loses none.
public struct OpenLaneReplica: Equatable, Sendable {
    public typealias Action = OpenLaneBoard.Action

    /// A name for this install, so a Mac that lost its saved state is told from the one it was.
    public let installID: String
    /// The hub's board as this Mac last read it (empty before the first read).
    public private(set) var board: OpenLaneBoard
    /// What the person did since the hub last had it, oldest first.
    public private(set) var queue: [Action]
    /// For each lane this Mac has seen on the hub and not yet closed here: its change number then.
    public private(set) var confirmed: [String: UInt64]
    /// The selection's change number last applied or made here.
    public private(set) var appliedSelectionN: UInt64?
    /// Whether this Mac has ever read the hub's board.
    public private(set) var contacted: Bool
    private var lastActionID: UInt64
    /// The file's id and the highest revision this Mac has read, to tell a file that went backwards or was replaced.
    public private(set) var knownEpoch: String?
    public private(set) var knownRevision: UInt64

    public init?(actor: String, board: OpenLaneBoard = OpenLaneBoard(), queue: [Action] = [], confirmed: [String: UInt64] = [:],
                 appliedSelectionN: UInt64? = nil, contacted: Bool = false, knownEpoch: String? = nil, knownRevision: UInt64 = 0) {
        guard OpenLaneKey.isValidActor(actor) else { return nil }
        self.installID = actor
        self.board = board; self.queue = queue; self.confirmed = confirmed
        self.appliedSelectionN = appliedSelectionN; self.contacted = contacted
        self.lastActionID = queue.map(\.id).max() ?? 0
        self.knownEpoch = knownEpoch; self.knownRevision = knownRevision
    }

    private mutating func enqueue(_ kind: Action.Kind, _ key: OpenLaneKey, seenN: UInt64 = 0, session: OpenLaneBoard.SessionRecord? = nil) {
        lastActionID &+= 1
        queue.append(Action(kind, key, seenN: seenN, id: lastActionID, session: session))
    }

    public var unpublished: Bool { !queue.isEmpty }

    /// The board as it will be once the queue is applied: what this Mac acts on.
    public var effective: OpenLaneBoard {
        var b = board
        b.replay(queue)
        return b
    }

    // MARK: Rod's changes

    /// Rod opened a lane (here or from the dashboard). False when nothing was recorded.
    @discardableResult
    public mutating func recordOpen(_ key: OpenLaneKey, now: Date = Date()) -> Bool {
        guard effective.lane(key) == nil else { return false }
        enqueue(.open, key)
        return true
    }

    /// What this Mac saw of a lane's tmux session while Rod had the lane open, so another Mac can attach it with no
    /// client later. Nothing is recorded for a lane that is not open.
    @discardableResult
    public mutating func recordIdentity(_ key: OpenLaneKey, _ session: OpenLaneBoard.SessionRecord) -> Bool {
        guard let lane = effective.lane(key), lane.session != session else { return false }
        queue.removeAll { $0.kind == .identify && $0.key == key }
        enqueue(.identify, key, session: session)
        return true
    }

    /// Rod closed a lane's terminal here. Only this: quitting, sleeping, a network loss, a crash,
    /// a process ending, a filter or a merge are not it.
    @discardableResult
    public mutating func recordClose(_ key: OpenLaneKey, now: Date = Date()) -> Bool {
        // An open that never reached the hub is simply taken back.
        if board.lane(key) == nil, let index = queue.lastIndex(where: { $0.kind == .open && $0.key == key }) {
            queue.remove(at: index)
            return true
        }
        guard let held = board.lane(key), effective.lane(key) != nil else { return false }
        enqueue(.close, key, seenN: held.n)
        return true
    }

    /// Rod selected a lane.
    @discardableResult
    public mutating func recordSelection(_ key: OpenLaneKey, now: Date = Date()) -> Bool {
        if effective.selection?.key == key { return false }
        queue.removeAll { $0.kind == .select }
        enqueue(.select, key, seenN: board.selection?.n ?? 0)
        return true
    }

    // MARK: What the hub says

    /// Take the board just read as the hub's truth. Nothing here is dropped: the queue stays until the hub has it.
    public mutating func absorb(_ hub: OpenLaneBoard) {
        board = hub
        contacted = true
        if let epoch = hub.epoch { knownEpoch = epoch }
        knownRevision = max(knownRevision, hub.revision)
        for lane in hub.lanes.values { confirmed[lane.key.canonical] = lane.n }
    }

    /// The hub holds the board written, which included the queue: it is the truth now, the queue is spent,
    /// and any selection made here is applied already.
    public mutating func confirm(written: OpenLaneBoard) {
        if let epoch = written.epoch { knownEpoch = epoch }
        knownRevision = max(knownRevision, written.revision)
        let ownSelection = queue.contains { $0.kind == .select } ? written.selection?.n : nil
        board = written
        queue = []
        contacted = true
        for lane in written.lanes.values { confirmed[lane.key.canonical] = lane.n }
        if let ownSelection, ownSelection == written.revision { appliedSelectionN = ownSelection }
    }

    /// A sync that ran on a copy of this replica is done: take its result (the hub's board, what it has
    /// confirmed) and keep what the person did meanwhile. `carried` are the actions that copy held. An open
    /// that was carried and has since been taken back (closed before the sync returned) is closed now that the
    /// hub has it, so the take-back is not lost.
    public mutating func rebase(onto result: OpenLaneReplica, carried: [Action]) {
        let carriedIDs = Set(carried.map(\.id))
        let spent = result.queue.isEmpty || result.board.revision > board.revision
        var remaining = queue.filter { !carriedIDs.contains($0.id) }
        let kept = Set(queue.map(\.id))
        let board = result.board
        if spent {
            for action in carried where action.kind == .open && !kept.contains(action.id) {
                if let held = board.lane(action.key) {
                    lastActionID &+= 1
                    remaining.append(Action(.close, action.key, seenN: held.n, id: lastActionID))
                }
            }
        } else {
            remaining = queue    // nothing was published: all of it is still to send
        }
        self.board = board
        confirmed = result.confirmed
        appliedSelectionN = max(appliedSelectionN ?? 0, result.appliedSelectionN ?? 0)
        contacted = result.contacted || contacted
        queue = remaining
    }

    /// Sharing was turned off: what the person did and had not yet sent is dropped, so it is not uploaded if sharing is
    /// turned on again later. The board last read and the lanes seen on it stay, and no view is closed for them.
    public mutating func discardUnsent() {
        queue = []
        confirmed = [:]
    }

    /// Whether `hub` is not the file this Mac has been reading: another id, or a revision lower than one already seen
    /// (a restore, a rollback, a file made again). Nothing in it says a lane was closed.
    public func isReplacement(by hub: OpenLaneBoard) -> Bool {
        guard contacted else { return false }
        if let known = knownEpoch, hub.epoch != known { return true }
        return hub.revision < knownRevision
    }

    /// The hub's file is a different one: no view is closed for what the old one listed, and this Mac starts reading afresh.
    public mutating func hubWasReplaced() {
        board = OpenLaneBoard()
        confirmed = [:]
        knownEpoch = nil
        knownRevision = 0
    }

    /// The hub file was not there although this Mac had read one: nothing it held says a lane was
    /// closed, so no view is closed for it.
    public mutating func hubWasMissing() {
        board = OpenLaneBoard()
        confirmed = [:]
        knownEpoch = nil
        knownRevision = 0
    }

    /// The view of a lane was closed here after the hub stopped listing it: it is no longer to be watched.
    public mutating func acknowledgeClosed(_ key: OpenLaneKey) { confirmed.removeValue(forKey: key.canonical) }

    /// Note that the selection with this change number was applied here, and only that one.
    public mutating func markSelectionApplied(_ n: UInt64) { appliedSelectionN = max(appliedSelectionN ?? 0, n) }

    /// First contact with the hub: add the lanes this Mac has attached that the hub does not list.
    /// Only opens, never a close, so whichever Mac starts first cannot replace the other's lanes.
    @discardableResult
    public mutating func seed(confirmedOpen keys: [OpenLaneKey]) -> Int {
        var added = 0
        for key in keys.sorted() where effective.lane(key) == nil {
            enqueue(.open, key); added += 1
        }
        return added
    }
}

// MARK: - Catching up

/// A lane in the app as one Mac sees it, described without any title or folder.
public struct OpenLaneRow: Equatable, Sendable {
    /// The row's identity for the open set, nil when its host or session is
    /// not confirmed, so it can never be matched.
    public var key: OpenLaneKey?
    public var laneID: String
    /// Whether its terminal is attached in the app now.
    public var isAttached: Bool
    public var kind: String { key?.kind ?? "" }

    public init(key: OpenLaneKey?, laneID: String, isAttached: Bool) {
        self.key = key; self.laneID = laneID; self.isAttached = isAttached
    }
}

/// What a catch-up would do to this Mac's views. It never names a command:
/// opening is turned into an attach-only command elsewhere (``AttachOnly``).
public struct OpenLaneCatchUp: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        /// Show the lane's terminal, attached to its running session.
        case attach(laneID: String, key: OpenLaneKey)
        /// Close this Mac's view of the lane. The session is left alone.
        case closeView(laneID: String, key: OpenLaneKey)
        /// Make this lane the selected one.
        case select(laneID: String, key: OpenLaneKey)
    }

    public var actions: [Action]
    /// Open lanes no row here matches uniquely: ignored, never opened.
    public var ignored: [OpenLaneKey]
}

public extension OpenLaneReplica {
    /// What to do so this Mac's views match the hub: the selected lane first, then the rest in a stable order.
    ///
    /// - A lane is matched to a row by its key only. Two rows with one key (ambiguous), or none, match nothing.
    /// - A lane to attach is one the hub lists and this Mac has not queued a close for.
    /// - A view is closed only for a lane this Mac saw on the hub and the hub no longer lists, with no open
    ///   of Rod's queued for it: a lane Rod opened here is never closed by a catch-up unless the hub shows a
    ///   change to it after this Mac's open was confirmed there.
    /// - The selection moves only when `canSwitchSelection` (nothing unsent is typed), only to an attached
    ///   lane the hub lists, and only once per change.
    func catchUp(rows: [OpenLaneRow], canSwitchSelection: Bool) -> OpenLaneCatchUp {
        var byKey: [OpenLaneKey: [OpenLaneRow]] = [:]
        for row in rows { if let key = row.key { byKey[key, default: []].append(row) } }
        var ignored: [OpenLaneKey] = []
        func unique(_ key: OpenLaneKey) -> OpenLaneRow? {
            guard let found = byKey[key], found.count == 1 else { return nil }
            return found[0]
        }
        let wanted = effective
        let selected = board.selection?.key
        var attaches: [OpenLaneCatchUp.Action] = []
        var closes: [OpenLaneCatchUp.Action] = []
        let open = board.openKeys.filter { wanted.lane($0) != nil }.sorted { a, b in
            if (a == selected) != (b == selected) { return a == selected }
            return a < b
        }
        for key in open {
            guard let row = unique(key) else { ignored.append(key); continue }
            if !row.isAttached { attaches.append(.attach(laneID: row.laneID, key: key)) }
        }
        for slot in confirmed.keys.sorted() {
            guard let key = rows.compactMap(\.key).first(where: { $0.canonical == slot }), wanted.lane(key) == nil,
                  let row = unique(key), row.isAttached else { continue }
            closes.append(.closeView(laneID: row.laneID, key: key))
        }
        var actions = closes + attaches
        if canSwitchSelection, let selection = board.selection, selection.n != appliedSelectionN,
           wanted.lane(selection.key) != nil, !queue.contains(where: { $0.kind == .select }),
           let row = unique(selection.key), row.isAttached {
            actions.append(.select(laneID: row.laneID, key: selection.key))
        }
        return OpenLaneCatchUp(actions: actions, ignored: ignored)
    }
}
