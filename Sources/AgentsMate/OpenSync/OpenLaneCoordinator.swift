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
public protocol OpenLaneHost: AnyObject, Sendable {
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
    func startAttach(laneID: String, line: String, operation: OpenLaneOperation) -> Bool
    /// End this Mac's view of a lane. Never stops or touches the session. When
    /// `ifStartedBy` is set, only if the view on screen is the one that
    /// operation started. False when it could not.
    func closeView(laneID: String, operation: OpenLaneOperation, ifStartedBy: OpenLaneOperation?) -> Bool
    /// Make an attached lane the selected one, without taking focus.
    ///
    /// Contract: this only changes the selection. It must never attach, start,
    /// resume, wake or fork a session, even when the lane has no terminal
    /// (selecting a row in an app normally opens it, so a host that maps this
    /// onto its ordinary selection must suppress that). False when it could not.
    func selectLane(_ id: String, operation: OpenLaneOperation) -> Bool
}

/// The runner's launcher slot is unused here: the coordinator starts the line itself.
private struct NeverLaunches: AttachLauncher {
    func launch(line: String, laneID: String) async -> AttachResult { .cancelled }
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
/// - An attach is authorised by one open record (its key and stamp) and a
///   token, and is checked again just before the line runs. Closing a lane,
///   losing the hub, sleeping, quitting or turning anything off voids it.
@MainActor
public final class OpenLaneCoordinator {
    public enum Status: Equatable, Sendable { case idle, syncing, offline, unreadable }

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

    private struct Authorisation { var key: OpenLaneKey; var stamp: OpenLaneStamp }
    private weak var host: (any OpenLaneHost)?
    private let runner: AttachRunner
    private let readIO: @Sendable () async -> OpenLaneSet?
    private var launched: [String: (attempt: AttachAttempt, operation: OpenLaneOperation, stamp: OpenLaneStamp)] = [:]
    private let thisMac: Set<String>
    private let now: @Sendable () -> Date
    private let persist: @Sendable (OpenLaneReplica) -> Void
    private let syncIO: @Sendable (OpenLaneReplica, Date) async -> (set: OpenLaneSet?, outcome: OpenLaneSyncEngine.Outcome)
    private var syncing = false
    private var rerun = false
    private var syncTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var lastSyncOK: Date?
    private var authorised: [String: Authorisation] = [:]
    private var tasks: [AttachAttempt: Task<Void, Never>] = [:]
    private var catchingUp = false
    private var cancelRetries: [String: Int] = [:]
    private var catchUpAgain = false
    private var nextOperation: UInt64 = 0
    private var asleep = false
    private var stopped = false

    public init(host: any OpenLaneHost, replica: OpenLaneReplica, probe: any SessionProbe, thisMac: Set<String>,
                now: @escaping @Sendable () -> Date = { Date() },
                persist: @escaping @Sendable (OpenLaneReplica) -> Void = { _ in },
                readIO: @escaping @Sendable () async -> OpenLaneSet?,
                syncIO: @escaping @Sendable (OpenLaneReplica, Date) async -> (set: OpenLaneSet?, outcome: OpenLaneSyncEngine.Outcome)) {
        self.host = host; self.replica = replica; self.thisMac = thisMac
        self.now = now; self.persist = persist; self.syncIO = syncIO
        self.readIO = readIO
        self.runner = AttachRunner(probe: probe, launcher: NeverLaunches())
    }

    func newOperation() -> OpenLaneOperation {
        nextOperation += 1
        return OpenLaneOperation(id: nextOperation)
    }

    // MARK: What the person does

    private func isEcho(_ origin: OpenLaneOrigin) -> Bool {
        if case .sync = origin { echoesIgnored += 1; return true }
        return false
    }

    /// The person opened a lane (here or from the dashboard).
    public func personOpened(_ laneID: String, origin: OpenLaneOrigin = .person) {
        guard !isEcho(origin), OpenLaneSync.recordingEnabled, let key = host?.openLaneKey(forLane: laneID) else { return }
        if replica.recordOpen(key, now: now()) { changed() }
    }

    /// The person closed a lane's terminal. Whatever was about to connect it is void.
    public func personClosed(_ laneID: String, origin: OpenLaneOrigin = .person) {
        guard !isEcho(origin) else { return }
        cancelAttempts(forLane: laneID)
        guard OpenLaneSync.recordingEnabled, let key = host?.openLaneKey(forLane: laneID) else { return }
        if replica.recordClose(key, now: now()) { changed() }
    }

    /// The person selected a lane.
    public func personSelected(_ laneID: String, origin: OpenLaneOrigin = .person) {
        guard !isEcho(origin), OpenLaneSync.recordingEnabled, let key = host?.openLaneKey(forLane: laneID) else { return }
        if replica.recordSelection(key, now: now()) { changed() }
    }

    private func changed() {
        persist(replica)
        sync()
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
    }

    public func systemWillSleep() { asleep = true; invalidateAll() }
    public func systemDidWake() { asleep = false; sync() }

    /// The app is quitting, or the store is going away.
    public func shutdown() {
        stopped = true
        syncTask?.cancel()
        invalidateAll()
    }

    /// A setting or switch changed: anything that is no longer allowed is void.
    public func settingsChanged() {
        if !allowed { invalidateAll() }
    }

    private var allowed: Bool {
        !stopped && !asleep && OpenLaneSync.recordingEnabled && OpenLaneSync.automaticOpeningEnabled && (host?.reopensLanes ?? false)
    }

    // MARK: Syncing

    /// Take the hub's set in, then bring this Mac's views in line. For launch,
    /// the app coming to the front, wake and reconnect, and a slow timer;
    /// never a view body.
    public func sync() {
        guard OpenLaneSync.recordingEnabled, !stopped else { return }
        if syncing { rerun = true; return }
        syncing = true
        status = .syncing
        let snapshot = replica, time = now(), mine = generation
        syncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.syncIO(snapshot, time)
            self.syncing = false
            guard !self.stopped, mine == self.generation else { return }
            switch result.outcome {
            case .synced, .readOnly, .contended:
                self.status = .idle
                if case .contended = result.outcome {} else { self.lastSyncOK = self.now() }
                if let set = result.set { self.replica.merge(remote: set) }
                self.persist(self.replica)
            case .offline:
                self.status = .offline
                self.invalidateAll()
            case .unreadable:
                self.status = .unreadable
                self.invalidateAll()
            }
            self.cancelRetries = [:]
            self.catchUp()
            if self.rerun { self.rerun = false; self.sync() }
        }
    }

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
        let plan = replica.catchUp(rows: host.openLaneRows(), canSwitchSelection: !host.hasUnsentText)
        guard !plan.actions.isEmpty else { return }
        // Everything below reads the replica between host calls, never during one.
        let planned = replica.set
        var wanted: [String] = []
        var selectedLane: String?
        for action in plan.actions {
            switch action {
            case .closeView(let id, let key):
                guard let stamp = planned.entry(key)?.stamp,
                      mayApply(laneID: id, key: key, state: .closed, stamp: stamp, attached: true) else { skippedAsStale += 1; continue }
                cancelAttempts(forLane: id)
                hostCalls += 1
                _ = host.closeView(laneID: id, operation: newOperation(), ifStartedBy: nil)
            case .attach(let id, let key):
                guard OpenLaneSync.automaticKinds.contains(key.kind), let entry = replica.set.entry(key), entry.state == .open,
                      entry.stamp == planned.entry(key)?.stamp else { skippedAsStale += 1; continue }
                authorised[id] = Authorisation(key: key, stamp: entry.stamp)
                wanted.append(id)
                if key == planned.selection?.key { selectedLane = id }
            case .select(let id, let key):
                guard let stamp = planned.selection?.stamp, replica.set.selection?.stamp == stamp, replica.set.selection?.key == key,
                      !host.hasUnsentText, let entry = replica.set.entry(key),
                      mayApply(laneID: id, key: key, state: .open, stamp: entry.stamp, attached: true) else { skippedAsStale += 1; continue }
                hostCalls += 1
                if host.selectLane(id, operation: newOperation()) { replica.markSelectionApplied(stamp) }
            }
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
    /// stamp that allowed the action, and the row is (or is not) attached as
    /// the action needs.
    private func mayApply(laneID: String, key: OpenLaneKey, state: OpenLaneEntry.State, stamp: OpenLaneStamp?, attached: Bool) -> Bool {
        guard allowed, let host, !host.isLoadingRows, status == .idle, let ok = lastSyncOK,
              now().timeIntervalSince(ok) <= Self.maximumSyncAge else { return false }
        guard host.laneIsInScope(laneID), host.openLaneKey(forLane: laneID) == key else { return false }
        guard let entry = replica.set.entry(key), entry.state == state, stamp == nil || entry.stamp == stamp else { return false }
        let matching = host.openLaneRows().filter { $0.key == key }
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
            let target = AttachRunner.Target(laneID: attempt.id, kind: key.kind, host: key.host, session: session)
            tasks[attempt] = Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await self.connect(attempt, target)
                self.tasks.removeValue(forKey: attempt)
                let wasCurrent = self.scheduler.isCurrent(attempt)
                self.scheduler.finish(attempt, result, now: self.now())
                // A late result for an attempt that was replaced changes nothing of the newer one.
                guard wasCurrent else { return }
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
        let prepared = await runner.prepare(target, thisMac: thisMac)
        guard !Task.isCancelled, isAuthorised(attempt) else { return .cancelled }
        switch prepared {
        case .cancelled: return .cancelled
        case .failed: return .failed
        case .sessionGone: return .sessionGone
        case .ready(let line):
            // A missing or failed copy is a click, not an attach.
            guard let fresh = await readIO() else { return .failed }
            guard !Task.isCancelled else { return .cancelled }
            replica.merge(remote: fresh)
            lastSyncOK = now()
            let read = replica.set
            // ---- the last step: no suspension from here to the launch ----
            guard !Task.isCancelled, replica.set == read, isAuthorised(attempt), let host, let auth = authorised[attempt.id] else { return .cancelled }
            let operation = newOperation()
            guard host.startAttach(laneID: attempt.id, line: line, operation: operation) else { return .failed }
            launched[attempt.id] = (attempt, operation, auth.stamp)
            checkAfterAttach(laneID: attempt.id, key: auth.key, stamp: auth.stamp, operation: operation)
            return .attached
        }
    }

    /// After the launch, read the set again. A close newer than the open that
    /// allowed it closes only the view this attempt started, and not if the
    /// person has opened the lane here since.
    private func checkAfterAttach(laneID: String, key: OpenLaneKey, stamp: OpenLaneStamp, operation: OpenLaneOperation) {
        Task { @MainActor [weak self] in
            guard let self, let fresh = await self.readIO() else { return }
            guard !self.stopped, self.launched[laneID]?.operation == operation else { return }
            self.replica.merge(remote: fresh)
            guard let entry = self.replica.set.entry(key), entry.state == .closed, entry.stamp.counter > stamp.counter else { return }
            self.launched.removeValue(forKey: laneID)
            self.hostCalls += 1
            _ = self.host?.closeView(laneID: laneID, operation: self.newOperation(), ifStartedBy: operation)
        }
    }

    /// Every condition an attach needs, asked before the probe and again in the last step.
    func isAuthorised(_ attempt: AttachAttempt) -> Bool {
        guard !Task.isCancelled, scheduler.isCurrent(attempt), let auth = authorised[attempt.id],
              OpenLaneSync.automaticKinds.contains(auth.key.kind) else { return false }
        return mayApply(laneID: attempt.id, key: auth.key, state: .open, stamp: auth.stamp, attached: false)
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
