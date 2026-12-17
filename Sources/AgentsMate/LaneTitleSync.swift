import Foundation

/// Keeps a row's name and its agent's session title the same, both ways,
/// without either change echoing back.
///
/// - Row to session: a name the person gave the row is queued here and typed
///   into the agent as `/rename` the next time the agent sits idle at an empty
///   input line. Until the agent's title shows that name (or ``awaitingWindow``
///   passes), the session's old title never overwrites the row.
/// - Session to row: a title read from the agent that is not the one already
///   reconciled becomes the row's name, once it has been read the same twice
///   in a row, so a title in the middle of changing is not taken early.
///
/// Adopting a title only sets the row's name; it never queues a rename, so a
/// rename in either direction ends once both sides agree.
struct LaneTitleSync: Equatable {
    /// How long a typed rename may take to show up in the agent's title.
    static let awaitingWindow: TimeInterval = 30

    /// The last session title that is already settled with the row.
    var acknowledged: String?
    /// A row name waiting for the agent to be idle.
    private(set) var pending: String?
    private var awaiting: (name: String, until: Date)?
    /// How long a typed name is held once the agent shows it (``typed(now:holding:)``), and the hold itself: a
    /// different title the agent reports in that time is one it made up on its own just after (a first turn's
    /// generated title), not a name the person gave it, so the row's name is sent again.
    private var holdFor: TimeInterval?
    private var holding: (name: String, until: Date)?
    private var candidate: String?
    /// The row's name came from another Mac, and the agent's title has not
    /// been read since: the first one read is settled, not a change.
    private var learnFirst = false
    /// The title read once since then, waiting for the same one a second time.
    private var learning: String?
    /// How long after a rename of this Mac was typed, or its background run ended, the
    /// agent may still report it: the wait for it to show, the two minutes a title read
    /// from another Mac may be old, and a little time for the next check.
    static let lateTitleWindow: TimeInterval = awaitingWindow + 120 + 30
    /// The most names remembered at once.
    static let maximumIgnored = 4
    /// A rename of this Mac that was on its way when a newer name came from another Mac.
    /// The agent reporting it later is not a change to follow. `until` is nil while a
    /// background run that sends it is still going, and `run` is that run's token: an entry with no
    /// `until` always has a run that can end it, and only that run ends it.
    private struct Ignored: Equatable {
        var name: String
        var until: Date?
        var run: UUID?
    }
    private var ignoring: [Ignored] = []
    /// Titles that were read while ignored, or after: the agent still has that title, so reading it
    /// again, whenever, is not a change. They stay until the title really changes, which is a title
    /// other than these and the settled one read twice in a row, or one that is the row's name.
    /// At most ``maximumIgnored`` are kept.
    private var seen: [String] = []
    var seenCount: Int { seen.count }
    var ignoredCount: Int { ignoring.count }
    /// When each remembered name stops being ignored; nil while its run is going.
    var ignoredEnds: [Date?] { ignoring.map(\.until) }

    init(acknowledged: String? = nil, pending: String? = nil) {
        self.acknowledged = acknowledged
        self.pending = pending
    }

    static func == (a: Self, b: Self) -> Bool {
        a.acknowledged == b.acknowledged && a.pending == b.pending && a.awaiting?.name == b.awaiting?.name
            && a.candidate == b.candidate && a.learnFirst == b.learnFirst && a.holding?.name == b.holding?.name
    }

    /// Whether two names are the same once flattened to one plain line.
    static func same(_ a: String?, _ b: String?) -> Bool {
        LaneRename.cleanName(a ?? "") == LaneRename.cleanName(b ?? "")
    }

    var hasPending: Bool { pending != nil }
    /// A name was sent and the agent has not shown it yet.
    var isAwaiting: Bool { awaiting != nil }
    /// The name held after the agent showed it, while the hold lasts.
    var heldName: String? { holding?.name }
    /// When the current hold began (holds last ``defaultHold``), or nil when no name is held.
    var holdStarted: Date? { holding.map { $0.until.addingTimeInterval(-Self.defaultHold) } }
    static let defaultHold: TimeInterval = 90
    /// The person named the chat themselves: the held name stops being held.
    mutating func endHold() {
        holding = nil
    }

    /// The agent already shows the name waiting here (whoever gave it to it): nothing needs sending, and the
    /// name is settled.
    mutating func settled(by title: String?) -> Bool {
        guard let wanted = pending ?? awaiting?.name, Self.same(title, wanted) else { return false }
        pending = nil
        awaiting = nil
        candidate = nil
        acknowledged = LaneRename.cleanName(wanted)
        return true
    }

    /// The person named the row.
    mutating func rowRenamed(to name: String) {
        holding = nil
        holdFor = nil
        ignoring = []
        seen = []
        learnFirst = false
        learning = nil
        pending = name
        awaiting = nil
        candidate = nil
    }

    /// Another Mac gave the row this name. What the agent's title says now
    /// (or, when it is not read yet, the first it says) is what that Mac saw
    /// or older, so it never becomes the row's name; only a later change does.
    /// A rename waiting here is dropped for the newer name. One that was typed, or that
    /// a background run is sending (`sending`), is remembered as a late title to ignore
    /// for ``lateTitleWindow``, so the agent reporting it later does not bring it back.
    mutating func nameSetElsewhere(sessionTitle: String?, newName: String? = nil, sending: (name: String, run: UUID)? = nil,
                                   now: Date = Date()) {
        ignoring.removeAll { $0.until.map { now >= $0 } ?? false }
        func remember(_ name: String, until: Date?, run: UUID? = nil) {
            guard !Self.same(name, newName), until.map({ now < $0 }) ?? true else { return }
            ignoring.removeAll { Self.same($0.name, name) }
            ignoring.append(Ignored(name: name, until: until, run: run))
        }
        if let waiting = awaiting { remember(waiting.name, until: waiting.until.addingTimeInterval(Self.lateTitleWindow - Self.awaitingWindow)) }
        if let sending { remember(sending.name, until: nil, run: sending.run) }
        ignoring.removeAll { Self.same($0.name, newName) }
        seen.removeAll { Self.same($0, newName) }
        if ignoring.count > Self.maximumIgnored { ignoring.removeFirst(ignoring.count - Self.maximumIgnored) }
        learning = nil
        pending = nil
        awaiting = nil
        holding = nil
        holdFor = nil
        candidate = nil
        let clean = sessionTitle.map(LaneRename.cleanName).flatMap { $0.isEmpty ? nil : $0 }
        acknowledged = clean
        learnFirst = clean == nil
    }

    /// The background run with this token has ended: the late title of what it was sending is ignored
    /// for ``lateTitleWindow`` from now. No other run, and no entry that already has an end, is touched.
    mutating func sendEnded(run: UUID, now: Date = Date()) {
        for index in ignoring.indices where ignoring[index].until == nil && ignoring[index].run == run {
            ignoring[index].until = now.addingTimeInterval(Self.lateTitleWindow)
        }
    }

    /// Every remembered name that has no end must have a run that can end it. After this state came
    /// back from a copy, the ones whose run is not `active` (the token of the run now going for this
    /// row and session, if any) get a full limit from now.
    mutating func limitEntriesWithoutARun(active: UUID?, now: Date = Date()) {
        for index in ignoring.indices where ignoring[index].until == nil && (ignoring[index].run == nil || ignoring[index].run != active) {
            ignoring[index].until = now.addingTimeInterval(Self.lateTitleWindow)
        }
    }

    /// Whether every remembered name without an end has a run that can end it, for the tests.
    func everyOpenEntryHasA(run active: UUID?) -> Bool {
        ignoring.allSatisfy { $0.until != nil || ($0.run != nil && $0.run == active) }
    }

    /// The row now shows another session, so nothing queued or settled
    /// about the old one applies: a rename the person made for it is never
    /// typed into this one, and this one's title is read afresh.
    mutating func sessionChanged() {
        holding = nil
        holdFor = nil
        ignoring = []
        seen = []
        learnFirst = false
        learning = nil
        pending = nil
        awaiting = nil
        candidate = nil
        acknowledged = nil
    }

    /// The row was matched to its agent's conversation by something other than a status record's
    /// own id (a tmux session's pane holding the thread). A name the row already has may be one the
    /// person chose, so the first title read for the thread is settled, never taken. With no name
    /// the title is taken as usual, and a waiting name keeps its own rules. `changed` is a match
    /// to a different thread than before: what was settled was about the old one.
    ///
    /// `replacesTmuxName` is a name that is only the row's own tmux session name: with nothing waiting,
    /// typed or late, Codex's title takes it by the normal two reads, even when it equals what was
    /// settled before, so the settled title is forgotten for it.
    mutating func matchedToThread(changed: Bool, rowName: String?, replacesTmuxName: Bool = false) {
        if replacesTmuxName, pending == nil, awaiting == nil, ignoring.isEmpty {
            acknowledged = nil
            candidate = nil
            learning = nil
            learnFirst = false
            seen = []
            return
        }
        if changed {
            acknowledged = nil
            candidate = nil
            learning = nil
            learnFirst = false
            seen = []
        }
        guard acknowledged == nil, pending == nil, awaiting == nil else { return }
        guard let rowName, !rowName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        learnFirst = true
        learning = nil
        candidate = nil
    }

    /// The person sent the row back to its automatic name. The agent's own
    /// title is left alone, and what it says now is settled, so it is not
    /// taken back as the row's name.
    mutating func rowReset(sessionTitle: String?) {
        holding = nil
        holdFor = nil
        ignoring = []
        seen = []
        pending = nil
        awaiting = nil
        candidate = nil
        acknowledged = sessionTitle.flatMap { LaneRename.cleanName($0).isEmpty ? nil : LaneRename.cleanName($0) }
    }

    /// This state comes back after an Undo, for the session it was about: a rename that
    /// was typed and is still waiting for its confirmation starts a fresh window.
    mutating func resumedAfterUndo(now: Date = Date()) {
        if let waiting = awaiting {
            awaiting = (waiting.name, now.addingTimeInterval(Self.awaitingWindow))
        }
    }

    /// The rename was typed into the agent, or written where it reads it. With `holding`, once the agent shows
    /// the name it is held for that long (see ``holding``).
    mutating func typed(now: Date = Date(), holding hold: TimeInterval? = nil) {
        guard let name = pending else { return }
        awaiting = (name, now.addingTimeInterval(Self.awaitingWindow))
        pending = nil
        holdFor = hold
        holding = nil
    }

    /// The agent's title as just read. Returns the name the row should take,
    /// or nil when it should stay as it is. A title that is not the one wanted
    /// never changes a waiting name, and a typed one that never shows is not
    /// typed again.
    mutating func observe(title: String?, rowName: String?, now: Date = Date()) -> String? {
        if let waiting = awaiting, now >= waiting.until { awaiting = nil }
        ignoring.removeAll { $0.until.map { now >= $0 } ?? false }
        let clean = title.map(LaneRename.cleanName).flatMap { $0.isEmpty ? nil : $0 }
        guard let clean else { candidate = nil; learning = nil; return nil }
        if let hold = holding {
            if now >= hold.until {
                holding = nil
            } else if !Self.same(clean, hold.name) {
                // Shown and then replaced within the hold: the agent's own title, so the name goes again.
                holding = nil
                pending = hold.name
                awaiting = nil
                candidate = nil
                return nil
            } else {
                return nil
            }
        }
        // A late report of a rename this Mac sent is already seen: it is not a change, it
        // is not the first title to learn, and it counts toward no read of another title.
        if ignoring.contains(where: { Self.same($0.name, clean) }) || seen.contains(where: { Self.same($0, clean) }) {
            // It stays seen after the limit ends: the agent still has it as its title.
            if !seen.contains(where: { Self.same($0, clean) }) {
                seen.append(clean)
                if seen.count > Self.maximumIgnored { seen.removeFirst(seen.count - Self.maximumIgnored) }
            }
            return nil
        }
        if learnFirst {
            // What the session says now is what that Mac saw or older: settled once
            // the same title has been read twice in a row, and never the row's name.
            guard Self.same(learning, clean) else { learning = clean; return nil }
            learnFirst = false
            learning = nil
            acknowledged = clean
            candidate = nil
            return nil
        }
        if let wanted = pending ?? awaiting?.name {
            if Self.same(clean, wanted) {
                if pending != nil { pending = nil }
                if awaiting != nil, let hold = holdFor { holding = (clean, now.addingTimeInterval(hold)) }
                awaiting = nil
                holdFor = nil
                acknowledged = clean
            }
            candidate = nil
            return nil
        }
        if Self.same(clean, acknowledged) { candidate = nil; return nil }
        if Self.same(clean, rowName) { acknowledged = clean; candidate = nil; seen = []; return nil }
        guard Self.same(candidate, clean) else { candidate = clean; return nil }
        acknowledged = clean
        candidate = nil
        seen = []
        return clean
    }
}
