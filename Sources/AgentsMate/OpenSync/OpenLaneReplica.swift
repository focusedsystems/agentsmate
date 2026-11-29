import Foundation

/// One Mac's copy of an app's open set, and the only way a change is made
/// to it. A change is one open, one close or one selection, stamped with this
/// Mac's actor id and a counter above everything it has seen.
///
/// What it never does: publish "everything I have". An app that has not
/// loaded its rows records nothing, so there is nothing for an empty or
/// partly loaded app to erase. And what a catch-up applies from another Mac
/// is not recorded here as Rod's action (``applyingRemote(_:)``).
public struct OpenLaneReplica: Equatable, Sendable {
    public let actor: String
    public private(set) var set: OpenLaneSet
    /// Lanes this Mac has seen open, recorded or heard. A view is only ever
    /// closed by a catch-up for a lane in here.
    public private(set) var seenOpen: Set<String>
    /// The selection stamp already applied or made here, so a catch-up applies
    /// each selection once.
    public private(set) var appliedSelection: OpenLaneStamp?
    /// Changes made here that no merge has confirmed on the hub yet.
    public private(set) var unpublished: Bool
    /// Whether this Mac has ever read the hub's set. Until it has, the first
    /// sync only adds to the set (``seed(confirmedOpen:selected:now:)``).
    public private(set) var contacted: Bool
    /// The highest counter the hub's set had when this Mac last read it.
    public private(set) var syncedCounter: UInt64

    private var applyingDepth = 0
    /// How many records were refused because a catch-up was applying a change.
    public private(set) var suppressedRecords = 0

    public init?(actor: String, set: OpenLaneSet = OpenLaneSet(), seenOpen: Set<String> = [],
                 appliedSelection: OpenLaneStamp? = nil, unpublished: Bool = false, contacted: Bool = false, syncedCounter: UInt64 = 0) {
        guard OpenLaneKey.isValidActor(actor) else { return nil }
        self.actor = actor
        self.set = set
        self.seenOpen = seenOpen
        self.appliedSelection = appliedSelection
        self.unpublished = unpublished
        self.contacted = contacted
        self.syncedCounter = syncedCounter
    }

    /// The stamp for a new change: above everything this Mac has seen. Nil
    /// when the counter has no room left, in which case nothing is recorded
    /// (a poisoned counter can never make a close always win).
    private var nextStamp: OpenLaneStamp? {
        let next = set.highestCounter + 1
        guard next <= OpenLaneStamp.maximumCounter else { return nil }
        return OpenLaneStamp(counter: next, actor: actor)
    }

    // MARK: Rod's changes

    /// Rod opened a lane (or it was opened from the dashboard). Returns false
    /// when it was not recorded.
    @discardableResult
    public mutating func recordOpen(_ key: OpenLaneKey, now: Date) -> Bool {
        record(key, .open, now)
    }

    /// Rod closed a lane's terminal here. Only this: quitting, sleeping, a
    /// network loss, a crash, a process ending, a filter or a merge are not it.
    @discardableResult
    public mutating func recordClose(_ key: OpenLaneKey, now: Date) -> Bool {
        record(key, .closed, now)
    }

    /// Rod selected a lane, or nothing.
    @discardableResult
    public mutating func recordSelection(_ key: OpenLaneKey?, now: Date) -> Bool {
        guard applyingDepth == 0 else { suppressedRecords += 1; return false }
        guard let stamp = nextStamp else { return false }
        set.select(OpenLaneSelection(key: key, stamp: stamp, at: Int64(now.timeIntervalSince1970)))
        appliedSelection = stamp
        unpublished = true
        return true
    }

    private mutating func record(_ key: OpenLaneKey, _ state: OpenLaneEntry.State, _ now: Date) -> Bool {
        guard applyingDepth == 0 else { suppressedRecords += 1; return false }
        let mine = set.records(for: key).first { $0.stamp.actor == actor }
        // Recording what this Mac's own last word already says adds nothing. A
        // close of a lane nobody has open adds nothing either.
        // An open of this Mac's that a close has since covered is not live: opening again is a new open.
        if state == .open, set.liveOpens(for: key).contains(where: { $0.stamp.actor == actor }) { return false }
        // A close is recorded whenever some open is live, even if this Mac's last word was a close: the
        // new one has seen opens the old one had not.
        if state == .closed, set.entry(key)?.state != .open { return false }
        guard let stamp = nextStamp else { return false }
        // What this Mac has seen of every Mac, so a close made here covers
        // only the opens it had seen, and an open made here is covered only
        // by a close that has seen it.
        set.put(OpenLaneEntry(key: key, state: state, stamp: stamp, at: max(1, Int64(now.timeIntervalSince1970)), seen: set.observed))
        if state == .open { seenOpen.insert(key.canonical) }
        unpublished = true
        return true
    }

    /// Run `body` while a catch-up applies what another Mac did; any record
    /// made meanwhile is refused, so applying a change is never published as
    /// Rod's own.
    public mutating func applyingRemote(_ body: (inout OpenLaneReplica) -> Void) {
        applyingDepth += 1
        body(&self)
        applyingDepth -= 1
    }

    // MARK: Hearing from the hub

    /// Take the hub's set in. What this Mac recorded and the hub lacks stays,
    /// so a changed hub never undoes a change made here, and a missing or
    /// unreadable hub is the caller's to skip, never an empty set here.
    public mutating func merge(remote: OpenLaneSet) {
        set = set.absorbing(remote, syncedCounter: syncedCounter)
        syncedCounter = max(syncedCounter, remote.highestCounter)
        for key in set.openKeys { seenOpen.insert(key.canonical) }
    }

    mutating func replaceSet(_ new: OpenLaneSet) { set = new }

    /// The hub confirmed it holds everything here.
    public mutating func published() { unpublished = false }

    /// The hub's set was read, so this Mac is no longer on its first run.
    public mutating func markContacted() { contacted = true }

    /// First run on this Mac: add the lanes it has open that the shared set
    /// holds no record of. Nothing is closed, replaced or re-opened, so
    /// whichever Mac starts first cannot replace the other's open lanes.
    @discardableResult
    public mutating func seed(confirmedOpen keys: [OpenLaneKey], selected: OpenLaneKey?, now: Date) -> Int {
        var added = 0
        for key in keys.sorted() where set.records(for: key).isEmpty {
            if record(key, .open, now) { added += 1 }
        }
        if set.selection == nil, let selected, set.entry(selected)?.state == .open { _ = recordSelection(selected, now: now) }
        return added
    }

    /// Note that the selection with this stamp was applied here. Only that
    /// stamp: a newer selection made since is not hidden by it.
    public mutating func markSelectionApplied(_ stamp: OpenLaneStamp) {
        if let held = appliedSelection, held.counter > stamp.counter { return }
        appliedSelection = stamp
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
    /// What to do so this Mac's views match the set: the selected lane first,
    /// then the rest in a stable order.
    ///
    /// - A lane is matched to a row by its key only. Two rows with one key
    ///   (ambiguous), or none, match nothing.
    /// - A view is closed only for a lane the set says is closed, that this
    ///   Mac has seen open, and that nobody here opened since.
    /// - The selection moves only when `canSwitchSelection` (nothing unsent is
    ///   typed), only to a lane that is open, and only once per change.
    func catchUp(rows: [OpenLaneRow], canSwitchSelection: Bool) -> OpenLaneCatchUp {
        var byKey: [OpenLaneKey: [OpenLaneRow]] = [:]
        for row in rows { if let key = row.key { byKey[key, default: []].append(row) } }
        var ignored: [OpenLaneKey] = []
        func unique(_ key: OpenLaneKey) -> OpenLaneRow? {
            guard let found = byKey[key], found.count == 1 else { return nil }
            return found[0]
        }
        var attaches: [OpenLaneCatchUp.Action] = []
        var closes: [OpenLaneCatchUp.Action] = []
        let selected = set.selection?.key
        let open = set.openKeys.sorted { a, b in
            if (a == selected) != (b == selected) { return a == selected }
            return a < b
        }
        for key in open {
            guard let row = unique(key) else { ignored.append(key); continue }
            if !row.isAttached { attaches.append(.attach(laneID: row.laneID, key: key)) }
        }
        for key in set.allKeys where set.entry(key)?.state == .closed {
            guard seenOpen.contains(key.canonical), let row = unique(key), row.isAttached else { continue }
            closes.append(.closeView(laneID: row.laneID, key: key))
        }
        var actions = closes + attaches
        if canSwitchSelection, let selection = set.selection, let key = selection.key,
           selection.stamp != appliedSelection, selection.stamp.actor != actor,
           set.entry(key)?.state == .open, let row = unique(key) {
            actions.append(.select(laneID: row.laneID, key: key))
        }
        return OpenLaneCatchUp(actions: actions, ignored: ignored)
    }
}
