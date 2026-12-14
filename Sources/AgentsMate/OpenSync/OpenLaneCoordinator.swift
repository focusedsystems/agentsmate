import Foundation

/// A change a catch-up asked the host to make. The host hands the same token
/// back if what it did calls the coordinator, so that echo, and only that
/// echo, is known not to be the person's own action.
public struct OpenLaneOperation: Hashable, Sendable { public var id: UInt64 }

/// Who made a change: the person, or a catch-up's operation.
public enum OpenLaneOrigin: Equatable, Sendable {
    case person
    case sync(OpenLaneOperation)
}

/// What the coordinator needs from the app's lane store. The store is the
/// only thing that touches terminals; the coordinator only decides. The store
/// calls `person*` only from the person's own commands, never from general
/// state changes, and passes the operation back if a host call echoes.
@MainActor
public protocol OpenLaneHost: AnyObject {
    /// Every row as the app lists it now, with its key when its host and
    /// session are confirmed, and whether its terminal is attached.
    func openLaneRows() -> [OpenLaneRow]
    /// The key of one row, nil when its host or session is not confirmed.
    func openLaneKey(forLane id: String) -> OpenLaneKey?
    /// Whether the row is still one this app may open (its session scope and agent rules).
    func laneIsInScope(_ id: String) -> Bool
    /// Whether the person has typed something not yet sent.
    var hasUnsentText: Bool { get }
    /// Whether rows are still loading, so an absent row proves nothing.
    var isLoadingRows: Bool { get }
    /// The person's setting "Keep open lanes in sync between Macs". Missing means off: nothing is recorded,
    /// read, written, attached or closed for it while this is false.
    var syncsOpenLanes: Bool { get }
    /// The setting "Reopen the lanes open at quit". Off, nothing is opened
    /// automatically (and that is not a close).
    var reopensLanes: Bool { get }
    /// Start this row's terminal on `line` (an attach-only line), without
    /// selecting it, taking focus, opening a window or notifying.
    ///
    /// Contract: the launch is STARTED before this returns, with no suspension
    /// before it. The coordinator's last authorisation check and this call are
    /// one main-actor step, and a host that suspended first would reopen the
    /// gap between them. False when it could not start.
    ///
    /// `size` is the window's size (columns, rows with the status line) the terminal should have before it runs, so
    /// the first client of a session nobody has open does not give it a size nobody chose. Nil when not known.
    func startAttach(laneID: String, line: String, size: (columns: Int, rows: Int)?, operation: OpenLaneOperation) -> Bool
    /// End this Mac's view of a lane. Never stops or touches the session. When
    /// `ifStartedBy` is set, only if the view on screen is the one that
    /// operation started. False when it could not.
    func closeView(laneID: String, operation: OpenLaneOperation, ifStartedBy: OpenLaneOperation?) -> Bool
    /// Run `command` once, the first time this lane's view is on screen or selected: it makes the automatic attach
    /// count toward its tmux window's size. The default does nothing.
    func releaseSizeWhenVisible(laneID: String, command: (executable: String, arguments: [String])?)
    /// Make an attached lane the selected one, without taking focus.
    ///
    /// Contract: this only changes the selection. It must never attach, start,
    /// resume, wake or fork a session, even when the lane has no terminal
    /// (selecting a row in an app normally opens it, so a host that maps this
    /// onto its ordinary selection must suppress that). False when it could not.
    func selectLane(_ id: String, operation: OpenLaneOperation) -> Bool
    /// Run `changes`, which make several of the calls above, so the app can
    /// publish once for all of them. The default just runs it.
    func performBatch(_ changes: () -> Void)
}

public extension OpenLaneHost {
    func performBatch(_ changes: () -> Void) { changes() }
}

/// The runner's launcher slot is unused here: the coordinator starts the line itself.
private struct NeverLaunches: AttachLauncher {
    func launch(line: String, laneID: String) async -> AttachResult { .cancelled }
}

/// A flag a background round can read without touching the main actor.
final class SharingFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool { lock.withLock { on } }
    func set(_ value: Bool) { lock.withLock { on = value } }
}

/// Keeps one app's open lanes in step with the other Macs. It records what
/// the person does (opened, closed, selected a lane), and at a catch-up asks
/// the host to attach, close or select so that the views match the shared
/// set. It never runs a command itself.
///
/// Rules it keeps:
/// - Plans are computed from a copy; no replica change is in progress while
///   a host call runs, and a catch-up that arrives during another is queued.
/// - Before each host call the record that allowed it is looked at again; if
///   the person did something newer, the old action is skipped.
/// - An attach is authorised by one open record on the hub (its key and change number) and a
///   token, and is checked again just before the line runs. Closing a lane,
///   losing the hub, sleeping, quitting or turning anything off voids it.
@MainActor
public final class OpenLaneCoordinator {
    public enum Status: Equatable, Sendable { case idle, syncing, offline, paused }

    /// How old the last good sync may be and still authorise an attach: older,
    /// a newer close on another Mac could have been missed.
    public static let maximumSyncAge: TimeInterval = 120

    public private(set) var replica: OpenLaneReplica
    public private(set) var status = Status.idle
    public private(set) var scheduler = AttachScheduler()
    /// How many times a catch-up called the host; one that finds nothing to do calls nothing.
    public private(set) var hostCalls = 0
    public private(set) var echoesIgnored = 0
    public private(set) var skippedAsStale = 0

    private struct Authorisation { var key: OpenLaneKey; var n: UInt64; var openID: String }
    /// Names one open of a lane: its token when it has one, which a reused number cannot imitate.
    static func openID(_ lane: OpenLaneBoard.Lane) -> String { lane.token ?? "n\(lane.n)" }
    private weak var host: (any OpenLaneHost)?
    private let runner: AttachRunner
    private let probe: any SessionProbe
    private let readIO: @Sendable () async -> OpenLaneBoard?
    private var knownIdentity: [String: AttachOnly.TmuxIdentity] = [:]
    private var launched: [String: (attempt: AttachAttempt, operation: OpenLaneOperation, n: UInt64)] = [:]
    private let thisMac: Set<String>
    private let registryNames: Set<String>
    private let now: @Sendable () -> Date
    private let persist: @Sendable (OpenLaneReplica) -> Void
    /// The cache a round saves into is the one handed in, bound to the generation the round started under.
    private let syncIO: @Sendable (OpenLaneReplica, Date, [OpenLaneKey], @escaping @Sendable () -> Bool, (any OpenLaneCache)?) async -> (replica: OpenLaneReplica?, outcome: OpenLaneSyncEngine.Outcome)
    private let gate: OpenLaneCacheGate?
    private let sharing = SharingFlag()
    private var syncing = false
    /// A hub that cannot be read is asked again after a growing wait, quietly, not on every action or every activation.
    private var failures = 0
    private var notBefore: Date?
    static let firstBackoff: TimeInterval = 30
    static let longestBackoff: TimeInterval = 900
    private var rerun = false
    /// A hub file was found replaced outside a sync: the next sync must read it, whatever the backoff says.
    private var needsResync = false
    /// For each lane, the open (by the lane's token, else its number) that has been connected once already this run.
    private var connectedOnce: [String: String] = [:]
    private var syncTask: Task<Void, Never>?
    private var lastSyncOK: Date?
    private var authorised: [String: Authorisation] = [:]
    private var tasks: [AttachAttempt: Task<Void, Never>] = [:]
    private var catchingUp = false
    private var cancelRetries: [String: Int] = [:]
    private var catchUpAgain = false
    private var nextOperation: UInt64 = 0
    private var asleep = false
    private var stopped = false

    public init(host: any OpenLaneHost, replica: OpenLaneReplica, probe: any SessionProbe, thisMac: Set<String>, registryNames: Set<String> = [],
                now: @escaping @Sendable () -> Date = { Date() },
                persist: @escaping @Sendable (OpenLaneReplica) -> Void = { _ in },
                gate: OpenLaneCacheGate? = nil,
                readIO: @escaping @Sendable () async -> OpenLaneBoard?,
                syncIO: @escaping @Sendable (OpenLaneReplica, Date, [OpenLaneKey], @escaping @Sendable () -> Bool, (any OpenLaneCache)?) async -> (replica: OpenLaneReplica?, outcome: OpenLaneSyncEngine.Outcome)) {
        self.host = host; self.replica = replica; self.thisMac = thisMac; self.registryNames = registryNames
        self.now = now; self.persist = persist; self.syncIO = syncIO; self.gate = gate
        sharing.set(host.syncsOpenLanes)
        self.readIO = readIO
        self.probe = probe
        self.runner = AttachRunner(probe: probe, launcher: NeverLaunches())
    }

    func newOperation() -> OpenLaneOperation {
        nextOperation &+= 1
        return OpenLaneOperation(id: nextOperation)
    }

    // MARK: What the person does

    private enum Want { case open, closed }
    private enum EchoAction { case open, close, select }
    /// Operations a catch-up gave the host, by what they were for. A call back
    /// that carries one is the echo of that very change, once; anything else
    /// is the person's.
    private var pendingEchoes: [OpenLaneOperation: (lane: String, action: EchoAction)] = [:]
    private var echoOrder: [OpenLaneOperation] = []
    static let maximumPendingEchoes = 256

    private func expect(_ operation: OpenLaneOperation, lane: String, _ action: EchoAction) {
        pendingEchoes[operation] = (lane, action)
        echoOrder.append(operation)
        while echoOrder.count > Self.maximumPendingEchoes { pendingEchoes.removeValue(forKey: echoOrder.removeFirst()) }
    }

    private func isEcho(_ origin: OpenLaneOrigin, lane: String, _ action: EchoAction) -> Bool {
        guard case .sync(let operation) = origin, let pending = pendingEchoes[operation],
              pending.lane == lane, pending.action == action else { return false }
        pendingEchoes.removeValue(forKey: operation)
        echoOrder.removeAll { $0 == operation }
        echoesIgnored += 1
        return true
    }

    /// Opens the person made here whose lane had no confirmed key yet, so nothing was recorded.
    /// They are recorded once the key is confirmed, and no catch-up closes their views meanwhile.
    private var openedHere: Set<String> = []

    private func confirmPendingOpens() {
        guard recordingAllowed, let host else { return }
        for id in openedHere.sorted() {
            guard let key = host.openLaneKey(forLane: id) else { continue }
            openedHere.remove(id)
            if replica.recordOpen(key, now: now()) { changed(); captureSession(key) }
        }
    }

    /// While the person has a tmux lane open, note what this Mac sees of its session (ids, times, numbers), so
    /// another Mac can attach it later with no client if it is still exactly that session. One bounded question,
    /// off the main actor; if it is not answered, nothing is recorded and the lane needs a client to attach.
    private func captureSession(_ key: OpenLaneKey) {
        guard key.kind == "tmux", let session = key.session else { return }
        let probe = self.probe
        Task { @MainActor [weak self] in
            guard case .live(let identity) = await probe.liveness(kind: key.kind, host: key.host, session: session),
                  let record = identity.record,
                  let self, self.recordingAllowed, self.replica.recordIdentity(key, record) else { return }
            self.changed()
        }
    }

    /// The person opened a lane (here or from the dashboard).
    public func personOpened(_ laneID: String, origin: OpenLaneOrigin = .person) {
        guard !isEcho(origin, lane: laneID, .open), recordingAllowed else { return }
        guard let key = host?.openLaneKey(forLane: laneID) else { openedHere.insert(laneID); return }
        if replica.recordOpen(key, now: now()) { changed(); captureSession(key) }
    }

    /// The person closed a lane's terminal. Whatever was about to connect it is void.
    public func personClosed(_ laneID: String, origin: OpenLaneOrigin = .person) {
        guard !isEcho(origin, lane: laneID, .close) else { return }
        openedHere.remove(laneID)
        cancelAttempts(forLane: laneID)
        guard recordingAllowed, let key = host?.openLaneKey(forLane: laneID) else { return }
        if replica.recordClose(key, now: now()) { changed() }
    }

    /// The person selected a lane.
    public func personSelected(_ laneID: String, origin: OpenLaneOrigin = .person) {
        guard !isEcho(origin, lane: laneID, .select), recordingAllowed, let key = host?.openLaneKey(forLane: laneID) else { return }
        if replica.recordSelection(key, now: now()) { changed() }
    }

    private let ioQueue = DispatchQueue(label: "agentsmate.open-lanes.io", qos: .utility)

    /// Writes the cache in order off the main actor: a copy is handed over, never shared.
    private func save() {
        let copy = replica, persist = self.persist
        // Bound to the generation now, on the main actor: a save still queued when sharing is turned off is refused.
        if let guarded = gate?.cache() { ioQueue.async { try? guarded.save(OpenLaneSnapshot(copy)) }; return }
        ioQueue.async { persist(copy) }
    }

    private func changed() {
        if batchDepth > 0 { changedInBatch = true; return }
        save()
        sync()
    }

    private var batchDepth = 0
    private var changedInBatch = false

    /// Record everything `changes` does as one change: one save and one sync round when it ends, not one per row.
    /// What the person does to several rows at once (Close or Stop on a multiple selection) goes through here.
    public func batch(_ changes: () -> Void) {
        batchDepth += 1
        changes()
        batchDepth -= 1
        guard batchDepth == 0, changedInBatch else { return }
        changedInBatch = false
        changed()
    }

    // MARK: Losing authority

    private func cancelAttempts(forLane id: String) {
        for attempt in tasks.keys where attempt.id == id { tasks[attempt]?.cancel(); tasks.removeValue(forKey: attempt) }
        scheduler.forget(id)
        authorised.removeValue(forKey: id)
        launched.removeValue(forKey: id)
    }

    /// Void every attempt and wait: a switch or setting turned off, the hub lost.
    public func invalidateAll() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        scheduler.forgetAll()
        authorised = [:]
        launched = [:]
        knownIdentity = [:]
    }

    /// For tests that stand in for a lane connecting for the first time again.
    func forgetConnectedForTesting() { connectedOnce = [:] }

    public func systemWillSleep() { asleep = true; invalidateAll() }
    public func systemDidWake() { asleep = false; sync() }

    /// The app is quitting, or the store is going away.
    public func shutdown() {
        stopped = true
        // A live-test launch leaves nothing unsent behind it, so nothing recorded during the test can upload later.
        if OpenLaneSync.liveTestMode {
            gate?.advance()
            replica.discardUnsent()
            if let cache = gate?.cache() { try? cache.save(OpenLaneSnapshot(replica)) }
        }
        syncTask?.cancel()
        invalidateAll()
    }

    /// A setting or switch changed: anything that is no longer allowed is void.
    public func settingsChanged() {
        if !allowed { invalidateAll() }
    }

    /// Recording, reading and writing need the package switch and the person's setting; a missing host is off.
    private var recordingAllowed: Bool { !stopped && OpenLaneSync.recordingEnabled && host?.syncsOpenLanes == true }

    private var allowed: Bool {
        recordingAllowed && !asleep && OpenLaneSync.automaticOpeningEnabled && (host?.reopensLanes ?? false)
    }

    /// The setting changed. Off: the round in flight is cancelled and writes nothing, attempts are void, pending opens
    /// and unsent actions are dropped, so nothing recorded earlier is uploaded if it is turned on again later. On: sync.
    public func syncSettingChanged() {
        let on = host?.syncsOpenLanes == true
        sharing.set(on)
        guard !on else { sync(); return }
        syncTask?.cancel()
        syncing = false; rerun = false
        invalidateAll()
        openedHere = []
        connectedOnce = [:]
        // First, so no save made before this point, queued or in a round, lands after the cleared snapshot.
        gate?.advance()
        replica.discardUnsent()
        status = .idle
        save()
    }

    // MARK: Syncing

    /// Take the hub's set in, then bring this Mac's views in line. For launch,
    /// the app coming to the front, wake and reconnect, and a slow timer;
    /// never a view body.
    public func sync() {
        guard recordingAllowed else { return }
        // A file found replaced is read at once, whatever the wait after an earlier failure.
        if needsResync { needsResync = false; notBefore = nil }
        if let notBefore, now() < notBefore { return }
        if syncing { rerun = true; return }
        syncing = true
        status = .syncing
        let snapshot = replica, time = now(), carried = replica.queue
        let roundCache: (any OpenLaneCache)? = gate?.cache()
        // What the person opened here and still has open, for the engine to add on first contact and again if the file is
        // replaced or gone. A restored view, a sync's attach or an automatic open is not the person's action.
        let mine = replica.openedByPerson
        let seed = host?.openLaneRows().filter { $0.isAttached && ($0.key.map { mine.contains($0.canonical) } ?? false) }.compactMap(\.key) ?? []
        syncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let flag = self.sharing
            let result = await self.syncIO(snapshot, time, seed, { flag.isOn }, roundCache)
            self.syncing = false
            // Turned off while the round ran: nothing from it is taken in.
            guard self.recordingAllowed else { return }
            switch result.outcome {
            case .synced, .readOnly, .contended:
                self.status = .idle
                self.failures = 0; self.notBefore = nil
                if case .contended = result.outcome {} else { self.lastSyncOK = self.now() }
                if let done = result.replica { self.replica.rebase(onto: done, carried: carried) }
                self.save()
            case .offline:
                self.status = .offline
                self.backOff()
                self.invalidateAll()
            case .paused:
                self.status = .paused
                self.backOff()
                self.invalidateAll()
            }
            self.cancelRetries = [:]
            self.catchUp()
            if self.rerun { self.rerun = false; self.sync() }
        }
    }

    private func backOff() {
        failures += 1
        let wait = min(Self.firstBackoff * pow(2, Double(min(failures - 1, 10))), Self.longestBackoff)
        notBefore = now().addingTimeInterval(wait)
    }

    /// For the app's own event (coming to the front, wake): a sync now unless the hub is being given time.
    public var isBackingOff: Bool { notBefore.map { now() < $0 } ?? false }

    // MARK: Catching up

    /// Apply the set to this Mac's views. A catch-up with nothing to change
    /// calls nothing on the host; one that arrives during another runs after it.
    public func catchUp() {
        if catchingUp { catchUpAgain = true; return }
        catchingUp = true
        var rounds = 0
        repeat {
            catchUpAgain = false
            rounds += 1
            applyPlan()
        } while catchUpAgain && rounds < 4
        catchingUp = false
    }

    private func applyPlan() {
        guard allowed, let host, !host.isLoadingRows else { return }
        confirmPendingOpens()
        // The rows are read once for the whole catch-up, not once per action.
        let rows = host.openLaneRows()
        let plan = replica.catchUp(rows: rows, canSwitchSelection: !host.hasUnsentText)
        guard !plan.actions.isEmpty else { return }
        // Everything below reads the replica between host calls, never during one.
        let planned = replica.board
        var wanted: [String] = []
        var selectedLane: String?
        var closes: [(id: String, key: OpenLaneKey, operation: OpenLaneOperation)] = []
        var selects: [(id: String, operation: OpenLaneOperation, n: UInt64)] = []
        for action in plan.actions {
            switch action {
            case .closeView(let id, let key):
                // A view the person opened here and the hub has not confirmed is never closed by a catch-up.
                guard !openedHere.contains(id), planned.lane(key) == nil, !host.hasUnsentText,
                      mayApply(laneID: id, key: key, state: .closed, n: nil, attached: true, rows: rows) else { skippedAsStale += 1; continue }
                cancelAttempts(forLane: id)
                let operation = newOperation()
                expect(operation, lane: id, .close)
                closes.append((id, key, operation))
            case .attach(let id, let key):
                guard OpenLaneSync.automaticKinds.contains(key.kind), let lane = replica.board.lane(key), lane.n == planned.lane(key)?.n,
                      replica.effective.lane(key) != nil else { skippedAsStale += 1; continue }
                // A lane that was connected (or found not running) under an older open is wanted again under a new one,
                // and a connected one whose view has gone is wanted again.
                if let known = authorised[id], known.n != lane.n { scheduler.forget(id) }
                // A lane connects once for each open of it. A view that has since ended (an exit, a detach, a dropped ssh,
                // the session ending) is never attached again by itself: it shows click-to-connect, as it does today.
                if connectedOnce[id] == Self.openID(lane) { continue }
                authorised[id] = Authorisation(key: key, n: lane.n, openID: Self.openID(lane))
                wanted.append(id)
                if key == planned.selection?.key { selectedLane = id }
            case .select(let id, let key):
                guard let selection = planned.selection, replica.board.selection?.n == selection.n, selection.key == key,
                      !host.hasUnsentText, let lane = replica.board.lane(key),
                      mayApply(laneID: id, key: key, state: .open, n: lane.n, attached: true, rows: rows) else { skippedAsStale += 1; continue }
                let operation = newOperation()
                expect(operation, lane: id, .select)
                selects.append((id, operation, selection.n))
            }
        }
        // One batch, so the app publishes once for all of them; no replica change is in progress meanwhile.
        if !closes.isEmpty || !selects.isEmpty {
            var selected: [UInt64] = []
            hostCalls += closes.count + selects.count
            var closed: [OpenLaneKey] = []
            host.performBatch {
                for c in closes where host.closeView(laneID: c.id, operation: c.operation, ifStartedBy: nil) { closed.append(c.key) }
                for s in selects where host.selectLane(s.id, operation: s.operation) { selected.append(s.n) }
            }
            for n in selected { replica.markSelectionApplied(n) }
            // Only a view that was really closed stops being watched; one that was held (typing) is looked at again.
            for key in closed { replica.acknowledgeClosed(key) }
        }
        scheduler.want(wanted, selected: selectedLane)
        connectNext()
    }

    // MARK: The conditions every synced action shares

    /// Whether a synced action on one lane may be applied now. One helper for
    /// an attach, a selection and a view closed, so they cannot drift: the
    /// switches and the person's setting are on, rows have loaded, the last
    /// sync was good and recent, the lane is in this app's scope, its key
    /// matches, exactly one row has that key, the record has the state and
    /// change number that allowed the action, and the row is (or is not) attached as
    /// the action needs.
    private func mayApply(laneID: String, key: OpenLaneKey, state: Want, n: UInt64?, attached: Bool,
                          rows: [OpenLaneRow]? = nil) -> Bool {
        guard allowed, let host, !host.isLoadingRows, status == .idle, let ok = lastSyncOK,
              now().timeIntervalSince(ok) <= Self.maximumSyncAge else { return false }
        guard host.laneIsInScope(laneID), host.openLaneKey(forLane: laneID) == key else { return false }
        let effective = replica.effective.lane(key)
        switch state {
        case .open:
            // Open on the hub, with the change number that allowed it, and not taken back here since.
            guard let lane = replica.board.lane(key), effective != nil, n == nil || lane.n == n else { return false }
        case .closed:
            // Gone from the hub after this Mac saw it there, and not opened again here.
            guard replica.board.lane(key) == nil, effective == nil, replica.confirmed[key.canonical] != nil else { return false }
        }
        let matching = (rows ?? host.openLaneRows()).filter { $0.key == key }
        return matching.count == 1 && matching[0].laneID == laneID && matching[0].isAttached == attached
    }

    // MARK: Connecting

    private func connectNext() {
        guard let host else { return }
        let keys = Dictionary(host.openLaneRows().compactMap { row in row.key.map { (row.laneID, $0) } }, uniquingKeysWith: { a, _ in a })
        for attempt in scheduler.next(now: now()) {
            guard authorised[attempt.id] != nil, let key = keys[attempt.id], let session = key.session, isAuthorised(attempt) else {
                scheduler.finish(attempt, .cancelled, now: now())
                authorised.removeValue(forKey: attempt.id)
                continue
            }
            hostCalls += 1
            let target = AttachRunner.Target(laneID: attempt.id, kind: key.kind, host: key.host, session: session, known: knownIdentity[attempt.id])
            tasks[attempt] = Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await self.connect(attempt, target)
                self.tasks.removeValue(forKey: attempt)
                let wasCurrent = self.scheduler.isCurrent(attempt)
                self.scheduler.finish(attempt, result, now: self.now())
                // A late result for an attempt that was replaced changes nothing of the newer one.
                guard wasCurrent else { if !self.stopped { self.connectNext() }; return }
                // A selection that waited for this lane to be attached can now be applied.
                if result == .attached { self.catchUp() }
                if result == .cancelled {
                    self.authorised.removeValue(forKey: attempt.id)
                    // Cancelled while a sync was in flight: look again once it is over, a bounded number of times.
                    if self.status == .idle, !self.stopped, (self.cancelRetries[attempt.id] ?? 0) < 2 {
                        self.cancelRetries[attempt.id, default: 0] += 1
                        self.scheduler.forget(attempt.id)
                        self.catchUp()
                    }
                }
                if !self.stopped { self.connectNext() }
            }
        }
    }

    /// One attempt. Every `await` is before the last step: the probe, then a
    /// fresh copy of the shared set from the hub. Then, with no suspension, the
    /// authorisation is checked once more (against that fresh copy, unchanged
    /// since it was read) and the launch is started.
    private func connect(_ attempt: AttachAttempt, _ target: AttachRunner.Target) async -> AttachResult {
        guard isAuthorised(attempt) else { return .cancelled }
        // For a session on the hub's own host one reply answers both the session and the board.
        let combined = await probe.livenessAndBoard(kind: target.kind, host: target.host, session: target.session)
        let recorded = authorised[attempt.id].flatMap { (combined?.board ?? replica.board).lane($0.key)?.session }
        let prepared = await runner.prepare(target, thisMac: thisMac, registryNames: registryNames, answer: combined?.liveness, recorded: recorded)
        guard !Task.isCancelled, isAuthorised(attempt) else { return .cancelled }
        switch prepared {
        case .cancelled: return .cancelled
        case .failed: return .failed
        case .sessionGone: return .sessionGone
        case .ready(let line, let identity):
            // A missing or failed copy is a click, not an attach.
            let fresh: OpenLaneBoard
            if let combined { fresh = combined.board } else if let read = await readIO() { fresh = read } else { return .failed }
            guard !Task.isCancelled else { return .cancelled }
            // A file that was replaced, restored or lost while this attempt ran says nothing about this lane: nothing is
            // attached from the old copy, and the next sync reads the new file and adds what this Mac has open.
            if replica.take(fresh) { needsResync = true; sync(); return .cancelled }
            lastSyncOK = now()
            // ---- the last step: no suspension from here to the launch ----
            guard !Task.isCancelled, isAuthorised(attempt), let host, let auth = authorised[attempt.id] else { return .cancelled }
            let operation = newOperation()
            expect(operation, lane: attempt.id, .open)
            guard host.startAttach(laneID: attempt.id, line: line, size: AttachOnly.windowSize(identity: identity, recorded: recorded),
                                   operation: operation) else { return .failed }
            host.releaseSizeWhenVisible(laneID: attempt.id, command: AttachOnly.releaseSize(
                clientToken: AttachOnly.clientToken(laneID: attempt.id), host: target.host, thisMac: thisMac, registryNames: registryNames))
            launched[attempt.id] = (attempt, operation, auth.n)
            connectedOnce[attempt.id] = auth.openID
            knownIdentity[attempt.id] = identity
            checkAfterAttach(laneID: attempt.id, key: auth.key, n: auth.n, operation: operation)
            return .attached
        }
    }

    /// After the launch, read the set again. A close newer than the open that
    /// allowed it closes only the view this attempt started, and not if the
    /// person has opened the lane here since.
    private func checkAfterAttach(laneID: String, key: OpenLaneKey, n: UInt64, operation: OpenLaneOperation) {
        Task { @MainActor [weak self] in
            guard let self, self.allowed, let fresh = await self.readIO() else { return }
            guard self.allowed, self.launched[laneID]?.operation == operation else { return }
            // A replaced file is not a close: nothing is closed for what the old one listed.
            if self.replica.take(fresh) { self.needsResync = true; self.sync(); return }
            // Gone from the hub since this attach was authorised, and not opened again here.
            guard fresh.lane(key) == nil, self.replica.effective.lane(key) == nil else { return }
            self.launched.removeValue(forKey: laneID)
            self.hostCalls += 1
            _ = self.host?.closeView(laneID: laneID, operation: self.newOperation(), ifStartedBy: operation)
        }
    }

    /// Every condition an attach needs, asked before the probe and again in the last step.
    func isAuthorised(_ attempt: AttachAttempt) -> Bool {
        guard !Task.isCancelled, scheduler.isCurrent(attempt), let auth = authorised[attempt.id],
              OpenLaneSync.automaticKinds.contains(auth.key.kind) else { return false }
        return mayApply(laneID: attempt.id, key: auth.key, state: .open, n: auth.n, attached: false)
    }

    /// Wait for the sync alone, for tests.
    func waitForSync() async {
        while syncing || rerun { await syncTask?.value; await Task.yield() }
    }

    /// Wait for the sync and every attempt in flight, for tests.
    func waitUntilIdle() async {
        await syncTask?.value
        for task in Array(tasks.values) { await task.value }
        await syncTask?.value
    }
}

extension OpenLaneHost {
    public func releaseSizeWhenVisible(laneID: String, command: (executable: String, arguments: [String])?) {}
}
