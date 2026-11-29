import Foundation

/// One Mac's side of the open lanes: the hub's board as last read, the
/// person's own actions made since the hub last had them, and which lanes this
/// Mac has seen on the hub.
///
/// The only way anything is recorded is the person opening, closing or selecting a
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
    /// Set when the hub's file was replaced or went missing: this Mac's open lanes are added to the new file once it can be written.
    public private(set) var needsSeed: Bool
    /// Counts replacements and losses of the file, so a result computed on a copy can be told from a continuation.
    public private(set) var lineage: UInt64
    /// Lanes the person opened on this Mac (by canonical key), kept until the person closes them. Restore, sync and
    /// automatic opens are never in it, so a re-seed publishes only what the person did here.
    public private(set) var openedByPerson: Set<String>

    public init?(actor: String, board: OpenLaneBoard = OpenLaneBoard(), queue: [Action] = [], confirmed: [String: UInt64] = [:],
                 appliedSelectionN: UInt64? = nil, contacted: Bool = false, knownEpoch: String? = nil, knownRevision: UInt64 = 0,
                 needsSeed: Bool = false, openedByPerson: Set<String> = []) {
        guard OpenLaneKey.isValidActor(actor) else { return nil }
        self.installID = actor
        self.board = board; self.queue = queue; self.confirmed = confirmed
        self.appliedSelectionN = appliedSelectionN; self.contacted = contacted
        self.lastActionID = queue.map(\.id).max() ?? 0
        self.knownEpoch = knownEpoch; self.knownRevision = knownRevision
        self.needsSeed = needsSeed; self.lineage = 0; self.openedByPerson = openedByPerson
    }

    /// Every change to the fields that must move together goes through here, and each caller names every one of them,
    /// so a new transition cannot update some and forget the others.
    private mutating func set(board: OpenLaneBoard, confirmed: [String: UInt64], queue: [Action], appliedSelectionN: UInt64?,
                              contacted: Bool, knownEpoch: String?, knownRevision: UInt64, needsSeed: Bool, lineage: UInt64,
                              openedByPerson: Set<String>) {
        self.board = board; self.confirmed = confirmed; self.queue = queue; self.appliedSelectionN = appliedSelectionN
        self.contacted = contacted; self.knownEpoch = knownEpoch; self.knownRevision = knownRevision
        self.needsSeed = needsSeed; self.lineage = lineage; self.openedByPerson = openedByPerson
    }

    private mutating func enqueue(_ kind: Action.Kind, _ key: OpenLaneKey, seenN: UInt64 = 0, session: OpenLaneBoard.SessionRecord? = nil,
                                  laneToken: String? = nil) {
        lastActionID &+= 1
        let isFileBound = kind == .close || kind == .select
        // An open carries the token its lane will have on the hub, so a later close or selection made here names the same one.
        let token = kind == .open ? OpenLaneBoard.newEpoch() : laneToken
        queue.append(Action(kind, key, seenN: seenN, id: lastActionID, session: session, epoch: isFileBound ? board.epoch : nil, laneToken: token))
    }

    public var unpublished: Bool { !queue.isEmpty }

    /// The board as it will be once the queue is applied: what this Mac acts on.
    public var effective: OpenLaneBoard {
        var b = board
        b.replay(queue)
        return b
    }

    // MARK: The person's changes

    /// The person opened a lane (here or from the dashboard). False when nothing was recorded.
    @discardableResult
    public mutating func recordOpen(_ key: OpenLaneKey, now: Date = Date()) -> Bool {
        // The person opened it here, whether or not the hub already lists it: only these are ever published by a re-seed.
        openedByPerson.insert(key.canonical)
        guard effective.lane(key) == nil else { return false }
        enqueue(.open, key)
        return true
    }

    /// What this Mac saw of a lane's tmux session while the person had the lane open, so another Mac can attach it with no
    /// client later. Nothing is recorded for a lane that is not open.
    @discardableResult
    public mutating func recordIdentity(_ key: OpenLaneKey, _ session: OpenLaneBoard.SessionRecord) -> Bool {
        guard let lane = effective.lane(key), lane.session != session else { return false }
        queue.removeAll { $0.kind == .identify && $0.key == key }
        enqueue(.identify, key, session: session)
        return true
    }

    /// The person closed a lane's terminal here. Only this: quitting, sleeping, a network loss, a crash,
    /// a process ending, a filter or a merge are not it.
    @discardableResult
    public mutating func recordClose(_ key: OpenLaneKey, now: Date = Date()) -> Bool {
        openedByPerson.remove(key.canonical)
        // An open that never reached the hub is simply taken back.
        if board.lane(key) == nil, let index = queue.lastIndex(where: { $0.kind == .open && $0.key == key }) {
            queue.remove(at: index)
            return true
        }
        guard let held = board.lane(key), effective.lane(key) != nil else { return false }
        enqueue(.close, key, seenN: held.n, laneToken: held.token)
        return true
    }

    /// The person selected a lane.
    @discardableResult
    public mutating func recordSelection(_ key: OpenLaneKey, now: Date = Date()) -> Bool {
        if effective.selection?.key == key { return false }
        queue.removeAll { $0.kind == .select }
        enqueue(.select, key, seenN: board.selection?.n ?? 0, laneToken: effective.lane(key)?.token)
        return true
    }

    // MARK: What the hub says

    /// The one way a board read from the hub is taken in, wherever it was read. A file that went backwards, was restored
    /// or is another file is dropped first (no view closes for what the old one listed, and the replica reads afresh), so
    /// nothing can take a board in without that check. True when the board was a replacement.
    @discardableResult
    public mutating func take(_ hub: OpenLaneBoard) -> Bool {
        let replaced = isReplacement(by: hub)
        if replaced { forgetFile() }
        absorb(hub)
        return replaced
    }

    /// Take the board just read as the hub's truth. Nothing here is dropped: the queue stays until the hub has it.
    private mutating func absorb(_ hub: OpenLaneBoard) {
        var seen = confirmed
        for lane in hub.lanes.values { seen[lane.key.canonical] = lane.n }
        // Actions made against a file that had no id belong to the same file once another Mac gave it one.
        var carried = queue
        if knownEpoch == nil, let epoch = hub.epoch {
            carried = carried.map { var a = $0; if a.dependsOnFile, a.epoch == nil { a.epoch = epoch }; return a }
        }
        set(board: hub, confirmed: seen, queue: carried, appliedSelectionN: appliedSelectionN, contacted: true,
            knownEpoch: hub.epoch ?? knownEpoch, knownRevision: max(knownRevision, hub.revision), needsSeed: needsSeed, lineage: lineage, openedByPerson: openedByPerson)
    }

    /// The hub holds the board written, which included the queue: it is the truth now, the queue is spent,
    /// and any selection made here is applied already.
    public mutating func confirm(written: OpenLaneBoard) {
        let ownSelection = queue.contains { $0.kind == .select } ? written.selection?.n : nil
        var seen = confirmed
        for lane in written.lanes.values { seen[lane.key.canonical] = lane.n }
        var applied = appliedSelectionN
        if let ownSelection, ownSelection == written.revision { applied = ownSelection }
        set(board: written, confirmed: seen, queue: [], appliedSelectionN: applied, contacted: true,
            knownEpoch: written.epoch ?? knownEpoch, knownRevision: max(knownRevision, written.revision), needsSeed: needsSeed, lineage: lineage, openedByPerson: openedByPerson)
    }

    /// A sync that ran on a copy of this replica is done: take its result (the hub's board, what it has
    /// confirmed) and keep what the person did meanwhile. `carried` are the actions that copy held. An open
    /// that was carried and has since been taken back (closed before the sync returned) is closed now that the
    /// hub has it, so the take-back is not lost.
    public mutating func rebase(onto result: OpenLaneReplica, carried: [Action]) {
        let carriedIDs = Set(carried.map(\.id))
        let spent = result.queue.isEmpty || result.board.revision > board.revision
        // The copy met another file than this replica was reading: what was queued against the old one means nothing now.
        let replaced = result.lineage != lineage
        var remaining = queue.filter { !carriedIDs.contains($0.id) }
        let kept = Set(queue.map(\.id))
        let hubBoard = result.board
        if spent {
            for action in carried where action.kind == .open && !kept.contains(action.id) {
                if let held = hubBoard.lane(action.key) {
                    lastActionID &+= 1
                    remaining.append(Action(.close, action.key, seenN: held.n, id: lastActionID, epoch: hubBoard.epoch, laneToken: held.token))
                }
            }
        } else {
            remaining = queue    // nothing was published: all of it is still to send
        }
        if replaced { remaining = remaining.filter { !$0.dependsOnFile || $0.epoch == hubBoard.epoch } }
        let applied = replaced ? result.appliedSelectionN : max(appliedSelectionN ?? 0, result.appliedSelectionN ?? 0)
        // What the copy saw is what this replica has seen: assigned, not maxed, because a replacement can lower the revision.
        let seed = spent ? result.needsSeed : (needsSeed || result.needsSeed || (result.contacted && !contacted))
        set(board: hubBoard, confirmed: result.confirmed, queue: remaining, appliedSelectionN: applied,
            contacted: result.contacted || contacted, knownEpoch: result.knownEpoch, knownRevision: result.knownRevision,
            needsSeed: seed, lineage: result.lineage, openedByPerson: openedByPerson)
    }

    /// Sharing was turned off: what the person did and had not yet sent is dropped, and so is the set of lanes they opened,
    /// so none of it is uploaded or seeded if sharing is turned on again later; only what they open from then on is. The board last read and the lanes seen on it stay, and no view is closed for them.
    public mutating func discardUnsent() {
        set(board: board, confirmed: [:], queue: [], appliedSelectionN: appliedSelectionN, contacted: contacted,
            knownEpoch: knownEpoch, knownRevision: knownRevision, needsSeed: needsSeed, lineage: lineage, openedByPerson: [])
    }

    /// Whether `hub` is not the file this Mac has been reading: another id, or a revision lower than one already seen
    /// (a restore, a rollback, a file made again). Nothing in it says a lane was closed.
    public func isReplacement(by hub: OpenLaneBoard) -> Bool {
        guard contacted else { return false }
        if let known = knownEpoch, hub.epoch != known { return true }
        return hub.revision < knownRevision
    }

    /// The hub's file is a different one: no view is closed for what the old one listed, and this Mac starts reading afresh.
    /// What was queued against the old file's change numbers is dropped; opens are the person's intent and stay.
    public mutating func hubWasReplaced() { forgetFile() }

    /// The hub file was not there although this Mac had read one: nothing it held says a lane was
    /// closed, so no view is closed for it.
    public mutating func hubWasMissing() { forgetFile() }

    private mutating func forgetFile() {
        set(board: OpenLaneBoard(), confirmed: [:], queue: queue.filter { !$0.dependsOnFile }, appliedSelectionN: nil,
            contacted: contacted, knownEpoch: nil, knownRevision: 0, needsSeed: true, lineage: lineage &+ 1, openedByPerson: openedByPerson)
    }

    /// This Mac's open lanes have been added to the file (or the file did not need them).
    public mutating func seeded() {
        set(board: board, confirmed: confirmed, queue: queue, appliedSelectionN: appliedSelectionN, contacted: contacted,
            knownEpoch: knownEpoch, knownRevision: knownRevision, needsSeed: false, lineage: lineage, openedByPerson: openedByPerson)
    }

    /// The view of a lane was closed here after the hub stopped listing it: it is no longer to be watched.
    /// The close was applied here: the other Mac's close is the person's close, so the lane leaves their set too and a later
    /// re-attach by a sync cannot make it count as theirs at a re-seed.
    public mutating func acknowledgeClosed(_ key: OpenLaneKey) {
        var seen = confirmed
        seen.removeValue(forKey: key.canonical)
        var mine = openedByPerson
        mine.remove(key.canonical)
        set(board: board, confirmed: seen, queue: queue, appliedSelectionN: appliedSelectionN, contacted: contacted,
            knownEpoch: knownEpoch, knownRevision: knownRevision, needsSeed: needsSeed, lineage: lineage, openedByPerson: mine)
    }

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
    ///   of the person's queued for it: a lane the person opened here is never closed by a catch-up unless the hub shows a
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
