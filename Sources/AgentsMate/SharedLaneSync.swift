import AppKit

/// Keeps a store's lanes in step with the hub's shared list: at launch, when
/// the app becomes active, every 30 seconds while it is, and a second after
/// any change here. Each sync reads the hub's list, merges this Mac's lanes
/// into it, writes it back when that changed anything, and applies the
/// result to the sidebar. The list as last synced is cached, so a launch
/// with the hub out of reach still shows the lanes it last knew of, on top
/// of this Mac's own restore.
@MainActor
final class SharedLaneSync {
    static let debounce: TimeInterval = 1
    static let activeInterval: TimeInterval = 30
    /// How often it syncs while the app is not frontmost (an app the installer
    /// reopened hidden still has to mirror its rows).
    static let idleInterval: TimeInterval = 300

    private weak var store: AgentLaneStore?
    let transport: any SharedLaneTransport
    let cacheFile: URL?
    let restores: Bool
    /// The list as last synced, or as cached from an earlier launch.
    private(set) var base: SharedLaneList
    private var hasCache: Bool
    /// Lanes closed here that the hub has not heard about yet.
    private(set) var pendingClosed: [String: Date] = [:]
    /// Hidden found rows reopened here that the hub has not heard about yet.
    private(set) var pendingReopened: Set<String> = []
    /// What this Mac's lanes were at the last sync, to skip syncs that
    /// would change nothing.
    private var lastLocal: [SharedLaneList.Lane]?
    /// What this Mac's status filter switches were at the last sync, so a chip turned on or off syncs too.
    private var lastFilters: [String: Bool]?
    private(set) var started = false
    private(set) var appliedOnce = false
    private var running = false
    private var rerun = false
    private var waiting: [() -> Void] = []
    private var debounceTimer: Timer?
    private var activeTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// Why the last sync failed, or nil after one that worked.
    private(set) var lastError: String?
    private let io = DispatchQueue(label: "agentsmate.shared-lanes", qos: .utility)

    init(store: AgentLaneStore, transport: any SharedLaneTransport, cacheFile: URL?, restores: Bool = true) {
        self.restores = restores
        self.store = store
        self.transport = transport
        self.cacheFile = cacheFile
        if let cacheFile, let data = try? Data(contentsOf: cacheFile), let cached = try? SharedLaneList.decode(data) {
            base = cached
            hasCache = true
        } else {
            base = SharedLaneList()
            hasCache = false
        }
    }

    /// Begin syncing, once the app has restored what it reopens at launch.
    func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.arrived(after: 0, requiresView: false)
                self?.startActiveTimer(interval: Self.activeInterval)
            }
        })
        // The person arrives at this Mac when the screen unlocks or the Mac wakes with the app in view, too. Those
        // are the only times, besides the app becoming active, that the shared selection is taken.
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                                                           object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.arrived(after: Self.wakeSettle, requiresView: true) }
        })
        observers.append(DistributedNotificationCenter.default().addObserver(forName: Self.screenUnlocked, object: nil,
                                                                             queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.arrived(after: Self.wakeSettle, requiresView: true) }
        })
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.startActiveTimer(interval: self?.inactiveInterval ?? Self.idleInterval) }
        })
        // A status chip turned on or off here goes to the hub a second later, as a lane change does.
        observers.append(center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let store = self.store, let last = self.lastFilters, last != store.sharedFilterValues() else { return }
                self.localChanged()
            }
        })
        startActiveTimer(interval: NSApp?.isActive == true ? Self.activeInterval : inactiveInterval)
        sync()
    }

    /// How often to sync while the app is not active. The hub reads the list from its own disk, so it keeps the active
    /// cadence and takes another Mac's changes (a chip, a close, a hide) within 30 seconds even while the person works
    /// on that other Mac. Another Mac asks over ssh, so it waits longer, and syncs as soon as it becomes active.
    var inactiveInterval: TimeInterval {
        transport is LocalSharedLaneTransport ? Self.activeInterval : Self.idleInterval
    }

    /// Posted by the system when the person unlocks the screen.
    static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")
    /// How long after a wake or an unlock to wait before asking the hub, so the network is back.
    static let wakeSettle: TimeInterval = 2

    /// Whether the app is frontmost, or one of its windows is on screen.
    static func appIsInView() -> Bool {
        guard let app = NSApp else { return false }
        return app.isActive || app.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }
    }

    /// The person has arrived at this Mac. Sync, then take the shared selection from what that sync read, and only if
    /// it did read the hub. Nothing else ever applies the selection, so two Macs cannot take turns forcing one another.
    private func arrived(after delay: TimeInterval, requiresView: Bool) {
        guard store?.configuration.followsSelectionAcrossMacs == true else {
            if !requiresView { sync() }
            return
        }
        guard delay > 0 else { arriveNow(requiresView: requiresView); return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.arriveNow(requiresView: requiresView)
        }
    }

    private func arriveNow(requiresView: Bool) {
        if requiresView, !Self.appIsInView() { return }
        sync { [weak self] in
            guard let self, self.lastError == nil, !requiresView || Self.appIsInView() else { return }
            self.store?.followSharedSelection(self.base.selection)
        }
    }

    /// Something about the lanes changed here: sync a second later.
    func localChanged() {
        guard started else { return }
        debounceTimer?.invalidate()
        let timer = Timer(timeInterval: Self.debounce, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.debounceTimer = nil
                self?.syncIfChanged()
            }
        }
        timer.tolerance = Self.debounce * CadenceTimer.toleranceFraction
        RunLoop.main.add(timer, forMode: .common)
        debounceTimer = timer
    }

    /// The person closed a lane here.
    func closed(_ id: String) {
        pendingClosed[id] = SharedLaneList.now()
        pendingReopened.remove(id)
    }

    /// The person undid the hiding of a found row here: the list forgets it, so the row comes back on every Mac.
    func reopened(_ id: String) {
        pendingClosed.removeValue(forKey: id)
        pendingReopened.insert(id)
    }

    private func syncIfChanged() {
        guard let store else { return }
        if pendingClosed.isEmpty, pendingReopened.isEmpty, store.pendingSharedSelection == nil, let lastLocal, lastLocal == store.sharedLaneEntries(),
           lastFilters == store.sharedFilterValues() { return }
        sync()
    }

    /// Sync every `interval` seconds, in place of any timer already running.
    private func startActiveTimer(interval: TimeInterval) {
        activeTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        timer.tolerance = interval * CadenceTimer.toleranceFraction
        RunLoop.main.add(timer, forMode: .common)
        activeTimer = timer
    }

    /// Sync now, or right after the sync already running. `done` is called
    /// on the main actor once it has been applied.
    func sync(done: (() -> Void)? = nil) {
        if let done { waiting.append(done) }
        guard let store else { return }
        if running {
            rerun = true
            return
        }
        running = true
        debounceTimer?.invalidate()
        debounceTimer = nil
        let local = store.sharedLaneEntries()
        let closing = pendingClosed.map { SharedLaneList.Closed(id: $0.key, at: $0.value) }
        let reopening = pendingReopened
        let base = self.base
        let transport = self.transport
        let restores = self.restores
        let edited = store.layoutEditedAt
        let generated = store.generatedRowIDs
        let filters = store.sharedFilterValues()
        let layout = store.sharedLayoutValues()
        let selection = store.pendingSharedSelection
        // Once this launch has taken the list's order, a row the app lists itself that sits elsewhere here was moved.
        let listedRowsMove = appliedOnce
        io.async {
            let outcome = Result { () throws -> SharedLaneList in
                let remote = try transport.read().map(SharedLaneList.decode) ?? SharedLaneList()
                let merged = SharedLaneList.reconcile(local: local, base: base, remote: remote, closing: closing,
                                                        restores: restores, edited: edited, generated: generated,
                                                        filters: filters, layout: layout, reopening: reopening,
                                                        selection: selection, listedRowsMove: listedRowsMove)
                if merged != remote { try transport.write(merged.encoded()) }
                return merged
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finish(outcome, local: local, closing: closing, reopening: reopening, filters: filters, layout: layout, selection: selection) }
            }
        }
    }

    private func finish(_ outcome: Result<SharedLaneList, Error>, local: [SharedLaneList.Lane],
                        closing: [SharedLaneList.Closed], reopening: Set<String>, filters: [String: Bool],
                        layout: SharedLaneList.LayoutValues, selection: SharedLaneList.Selection?) {
        running = false
        switch outcome {
        case .success(let merged):
            lastError = nil
            base = merged
            hasCache = true
            saveCache(merged)
            for close in closing where pendingClosed[close.id] == close.at { pendingClosed.removeValue(forKey: close.id) }
            pendingReopened.subtract(reopening)
            // What this Mac wrote is now the hub's; a change made while the sync ran is kept for the next one.
            store?.sharedSelectionWritten(selection)
            // The section order first, so a section a lane is filed in is not added at the end of it.
            store?.applySharedLayout(merged.layout, captured: layout)
            store?.applyShared(merged, captured: local, skipping: Set(pendingClosed.keys))
            store?.applySharedFilters(merged.filters, captured: filters)
            appliedOnce = true
        case .failure(let error):
            lastError = "\(error)"
            // The hub is out of reach: show the lanes last known, once.
            if !appliedOnce, hasCache {
                store?.applyShared(base, captured: local, skipping: Set(pendingClosed.keys))
                appliedOnce = true
            }
        }
        lastLocal = store?.sharedLaneEntries()
        lastFilters = store?.sharedFilterValues()
        if rerun {
            rerun = false
            sync()
            return
        }
        let callbacks = waiting
        waiting = []
        callbacks.forEach { $0() }
    }

    private func saveCache(_ list: SharedLaneList) {
        guard let cacheFile, let data = try? list.encoded() else { return }
        io.async {
            try? FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheFile, options: .atomic)
        }
    }

    /// Wait for cache writes already queued, for tests.
    func flush() { io.sync {} }
}
