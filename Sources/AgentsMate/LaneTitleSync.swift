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

    /// How many times a rename is typed before it is given up on.
    static let maxAttempts = 3

    /// The last session title that is already settled with the row.
    var acknowledged: String?
    /// A row name waiting for the agent to be idle.
    private(set) var pending: String?
    private var awaiting: (name: String, until: Date, before: String?)?
    /// The title last read, whatever it was.
    private var seen: String?
    private var candidate: String?
    private var attempts = 0
    /// The title the agent had when the queued rename was made, and whether
    /// it has been read again since: a different title read after that is the
    /// session's own rename, made after the row's, and it wins.
    private var baseline: String?
    private var baselineReadSince = false
    /// A title read once that is neither the old one nor the new: the session's
    /// own rename wins only once the same one has been read twice in a row.
    private var rival: String?

    /// A different title has been read once while a rename is queued, so
    /// nothing is typed until a second read settles it.
    var isWeighingSessionTitle: Bool { pending != nil && rival != nil }

    /// What is saved with a queued rename, so a relaunch can still tell a
    /// session renamed meanwhile from the title the row was measured against.
    var savedBaseline: String? { pending != nil ? baseline : nil }

    /// The row's name came from another Mac, and the agent's title has not
    /// been read since: the first one read is settled, not a change.
    private var learnFirst = false
    /// The title read once since then, waiting for the same one a second time.
    private var learning: String?
    /// The agent's title still showed the old name after every attempt, so
    /// the rename never arrived. The row keeps the person's name.
    private(set) var gaveUp = false

    init(acknowledged: String? = nil, pending: String? = nil, gaveUp: Bool = false, baseline: String? = nil) {
        self.acknowledged = acknowledged
        self.pending = pending
        self.gaveUp = gaveUp
        self.baseline = pending != nil ? baseline : nil
    }

    /// The row's name changed some other way than the person renaming it (it
    /// came from another Mac, or Undo put one back), so a "didn't take" that was
    /// about the old name is over.
    mutating func nameReplaced() {
        gaveUp = false
    }

    static func == (a: Self, b: Self) -> Bool {
        a.acknowledged == b.acknowledged && a.pending == b.pending && a.awaiting?.name == b.awaiting?.name
            && a.candidate == b.candidate && a.gaveUp == b.gaveUp && a.learnFirst == b.learnFirst
    }

    /// Whether two names are the same once flattened to one plain line.
    static func same(_ a: String?, _ b: String?) -> Bool {
        LaneRename.cleanName(a ?? "") == LaneRename.cleanName(b ?? "")
    }

    var hasPending: Bool { pending != nil }

    /// The person named the row.
    mutating func rowRenamed(to name: String) {
        baseline = seen ?? acknowledged
        baselineReadSince = false
        rival = nil
        learnFirst = false
        learning = nil
        pending = name
        awaiting = nil
        candidate = nil
        attempts = 0
        gaveUp = false
    }

    /// Another Mac gave the row this name. What the agent's title says now
    /// (or, when it is not read yet, the first it says) is what that Mac saw
    /// or older, so it never becomes the row's name; only a later change does.
    /// A rename waiting here is dropped for the newer name.
    mutating func nameSetElsewhere(sessionTitle: String?) {
        baseline = nil
        baselineReadSince = false
        rival = nil
        learning = nil
        pending = nil
        awaiting = nil
        candidate = nil
        attempts = 0
        gaveUp = false
        let clean = sessionTitle.map(LaneRename.cleanName).flatMap { $0.isEmpty ? nil : $0 }
        acknowledged = clean
        learnFirst = clean == nil
    }

    /// The row now shows another session, so nothing queued or settled
    /// about the old one applies: a rename the person made for it is never
    /// typed into this one, and this one's title is read afresh.
    mutating func sessionChanged() {
        baseline = nil
        baselineReadSince = false
        rival = nil
        pending = nil
        awaiting = nil
        candidate = nil
        acknowledged = nil
        seen = nil
        learnFirst = false
        learning = nil
        attempts = 0
        gaveUp = false
    }

    /// The person sent the row back to its automatic name. The agent's own
    /// title is left alone, and what it says now is settled, so it is not
    /// taken back as the row's name.
    mutating func rowReset(sessionTitle: String?) {
        baseline = nil
        baselineReadSince = false
        rival = nil
        pending = nil
        awaiting = nil
        candidate = nil
        attempts = 0
        gaveUp = false
        acknowledged = sessionTitle.flatMap { LaneRename.cleanName($0).isEmpty ? nil : LaneRename.cleanName($0) }
    }

    /// The rename was typed into the agent.
    mutating func typed(now: Date = Date()) {
        guard let name = pending else { return }
        awaiting = (name, now.addingTimeInterval(Self.awaitingWindow), seen ?? acknowledged)
        baseline = nil
        baselineReadSince = false
        rival = nil
        pending = nil
        attempts += 1
    }

    /// The agent's title as just read. Returns the name the row should take,
    /// or nil when it should stay as it is.
    mutating func observe(title: String?, rowName: String?, now: Date = Date()) -> String? {
        let clean = title.map(LaneRename.cleanName).flatMap { $0.isEmpty ? nil : $0 }
        if let clean { seen = clean }
        if let waiting = awaiting, now >= waiting.until {
            awaiting = nil
            // The old title still showing means the typed command did not
            // land: queue it again. An unreadable title proves nothing, and
            // a different one is somebody's own rename, which wins.
            if let clean, Self.same(clean, waiting.before), !Self.same(clean, waiting.name) {
                if attempts < Self.maxAttempts {
                    pending = waiting.name
                } else {
                    // The old title that is still showing is settled: the row
                    // keeps the person's name until someone renames it there.
                    gaveUp = true
                    acknowledged = clean
                    candidate = nil
                }
            }
        }
        guard let clean else { candidate = nil; rival = nil; learning = nil; return nil }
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
            // A title that is neither the old one nor the new, read after the
            // old one was read again, is the session's own rename, made after
            // the row's: it wins, and the queued name is not typed over it.
            if pending != nil, !Self.same(clean, wanted) {
                if Self.same(clean, baseline) {
                    baselineReadSince = true
                    rival = nil
                } else if baselineReadSince {
                    guard Self.same(clean, rival) else { rival = clean; candidate = nil; return nil }
                    // The same other title twice in a row: the session was renamed
                    // after the row, and its name wins.
                    pending = nil
                    baseline = nil
                    baselineReadSince = false
                    rival = nil
                    candidate = nil
                    acknowledged = clean
                    gaveUp = false
                    return clean
                }
            }
            if Self.same(clean, wanted) {
                baseline = nil
                baselineReadSince = false
                rival = nil
                if pending != nil { pending = nil }
                awaiting = nil
                acknowledged = clean
                attempts = 0
                gaveUp = false
            }
            candidate = nil
            return nil
        }
        if Self.same(clean, rowName) { acknowledged = clean; candidate = nil; gaveUp = false; return nil }
        if Self.same(clean, acknowledged) { candidate = nil; return nil }
        guard Self.same(candidate, clean) else { candidate = clean; return nil }
        acknowledged = clean
        candidate = nil
        gaveUp = false
        return clean
    }
}
