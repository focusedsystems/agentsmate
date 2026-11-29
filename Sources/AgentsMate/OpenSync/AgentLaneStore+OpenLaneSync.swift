import AppKit

/// Makes the coordinator, when and only when the whole path is on. With the switches off, with no hosts registry,
/// or with the setting off, nothing here runs and no file, ssh call or setting appears.
extension AgentLaneStore {
    /// Whether this app shares its open lanes: the package switch, a hosts registry with a hub, and the person's setting.
    var sharesOpenLanes: Bool {
        // The cheapest checks first, and nothing read from disk: the registry was loaded when the store was made.
        guard OpenLaneSync.recordingEnabled, syncOpenLanesSetting, let settings = configuration.sharedLanes,
              SharedLanePaths.isValidAppID(settings.appID), agentHosts?.hub != nil else { return false }
        return true
    }

    /// The person's setting. One reader, and a missing value is off: nothing here is on until it is turned on.
    /// In a live-test launch it reads as on, for that launch only, without touching what the person stored.
    var syncOpenLanesSetting: Bool { OpenLaneSync.liveTestMode || (defaults.object(forKey: keys.syncOpenLanes) as? Bool ?? false) }

    func startOpenLaneSync() {
        // Nothing here reads a file on the main thread: the registry was loaded when the store was made, and the saved copy
        // is read on a utility task, after which the coordinator is built back here if sharing is still on.
        guard openLaneCoordinator == nil, !openLaneStarting, sharesOpenLanes, let settings = configuration.sharedLanes,
              let hosts = agentHosts, let hub = hosts.hub else { return }
        openLaneStarting = true
        let cacheFile = settings.cacheFile.deletingLastPathComponent().appendingPathComponent("open-lanes-state.json")
        Task.detached(priority: .utility) { [weak self] in
            let saved = FileOpenLaneCache(file: cacheFile).load()
            await MainActor.run { self?.finishStartingOpenLaneSync(saved: saved, hosts: hosts, hub: hub, appID: settings.appID, cacheFile: cacheFile) }
        }
    }

    private func finishStartingOpenLaneSync(saved: OpenLaneSnapshot?, hosts: AgentHosts, hub: AgentHosts.Host, appID: String, cacheFile: URL) {
        // This Mac's names, by the app's one rule: nothing is looked up on the network and nothing waits.
        let thisMac = AgentHosts.localNames(registry: hosts)
        openLaneStarting = false
        // It may have been turned off, or started some other way, while the saved copy was being read.
        guard openLaneCoordinator == nil, sharesOpenLanes else { return }
        // Each install has an id of its own, so a Mac that lost its saved state is told from the one it was.
        let installKey = keys.openLaneInstallID
        let install: String
        if let held = defaults.string(forKey: installKey), OpenLaneKey.isValidActor(held) { install = held } else {
            install = hosts.selfName + "-" + String(format: "%06x", UInt32.random(in: 0..<0xFFFFFF))
            defaults.set(install, forKey: installKey)
        }
        let transport: any OpenLaneTransport = hosts.isHub ? LocalOpenLaneTransport(appID: appID) : SSHOpenLaneTransport(hub: hub.name, appID: appID)
        let cache = FileOpenLaneCache(file: cacheFile)
        guard let replica = Self.startingReplica(saved: saved, install: install, liveTest: OpenLaneSync.liveTestMode) else { return }
        let gate = OpenLaneCacheGate(base: cache)
        let engine = OpenLaneSyncEngine(transport: transport, cache: nil)
        let probe = TmuxHubProbe(appID: appID, hub: hub.name, thisMac: thisMac, registryNames: hosts.selfNames)
        // Every call below that waits on a file or on ssh runs off the main actor, with its own time limit; the
        // lane rows are never held up by them.
        let coordinator = OpenLaneCoordinator(
            host: self, replica: replica, probe: probe, thisMac: thisMac, registryNames: hosts.selfNames,
            gate: gate,
            readIO: { await Task.detached(priority: .utility) { (try? transport.read()).flatMap { $0 }.flatMap { try? OpenLaneBoard.decode($0) } }.value },
            syncIO: { replica, now, seed, canWrite, roundCache in
                // Detached tasks do not inherit cancellation, so the engine asks `canWrite` right before it writes.
                await Task.detached(priority: .utility) {
                    var copy = replica
                    let outcome = engine.sync(&copy, now: now, seed: { $0.seed(confirmedOpen: seed) }, canWrite: canWrite, cache: roundCache)
                    return (copy, outcome)
                }.value
            })
        openLaneCoordinator = coordinator
        let center = NotificationCenter.default, workspace = NSWorkspace.shared.notificationCenter
        openLaneObservers = [
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak coordinator] _ in
                MainActor.assumeIsolated { coordinator?.sync() }
            },
            center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak coordinator] _ in
                MainActor.assumeIsolated { coordinator?.shutdown() }
            },
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak coordinator] _ in
                MainActor.assumeIsolated { coordinator?.systemWillSleep() }
            },
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak coordinator] _ in
                MainActor.assumeIsolated { coordinator?.systemDidWake() }
            },
        ]
        // A slow fallback while the app is not in front, since events do the rest. Backoff holds it back when the hub is down.
        // It exists only here, so an app that never turned sharing on has no timer.
        openLaneTimer = CadenceTimer(interval: 300) { [weak coordinator] in coordinator?.sync() }
        coordinator.sync()
    }

    /// The replica a coordinator starts from: the saved copy of this install, else a new one. A live-test launch starts with
    /// nothing unsent and nothing of what the person opened before, so no earlier action can upload during or after the test.
    static func startingReplica(saved: OpenLaneSnapshot?, install: String, liveTest: Bool) -> OpenLaneReplica? {
        var replica = saved.flatMap { $0.installID == install ? $0.replica : nil } ?? OpenLaneReplica(actor: install)
        if liveTest { replica?.discardUnsent() }
        return replica
    }

    /// Watch the setting while the app runs: off stops everything, on starts it.
    /// Not installed at all until the package switch is on: an app that never shares pays nothing for this.
    func observeOpenLaneSetting() {
        guard openLaneSettingObserver == nil, OpenLaneSync.recordingEnabled else { return }
        openLaneLastSetting = syncOpenLanesSetting
        openLaneSettingObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultsMayHaveChanged() }
        }
    }

    /// Every defaults write lands here (the selected lane is written on each selection, among others). Only a change
    /// to this setting goes further.
    func defaultsMayHaveChanged() {
        let now = syncOpenLanesSetting
        guard now != openLaneLastSetting else { return }
        openLaneLastSetting = now
        openLaneSettingMayHaveChanged()
    }

    func openLaneSettingMayHaveChanged() {
        if sharesOpenLanes {
            if openLaneCoordinator == nil { startOpenLaneSync() } else { openLaneCoordinator?.syncSettingChanged() }
        } else if openLaneCoordinator != nil {
            openLaneCoordinator?.syncSettingChanged()
            stopOpenLaneSync()
        }
    }

    /// The person turned the setting off: stop sharing, leave the shared file as it is.
    func stopOpenLaneSync() {
        openLaneCoordinator?.shutdown()
        openLaneCoordinator = nil
        openLaneObservers.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) }
        openLaneObservers = []
        openLaneTimer = nil   // the timer ends with it
    }
}
