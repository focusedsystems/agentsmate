import AppKit

/// Makes the coordinator, when and only when the whole path is on. With the switches off, with no hosts registry,
/// or with the setting off, nothing here runs and no file, ssh call or setting appears.
extension AgentLaneStore {
    /// Whether this app shares its open lanes: the package switch, a hosts registry with a hub, and the person's setting.
    var sharesOpenLanes: Bool {
        guard OpenLaneSync.recordingEnabled, let settings = configuration.sharedLanes, SharedLanePaths.isValidAppID(settings.appID),
              settings.resolve()?.hosts.hub != nil else { return false }
        return defaults.object(forKey: keys.syncOpenLanes) as? Bool ?? true
    }

    func startOpenLaneSync() {
        guard openLaneCoordinator == nil, sharesOpenLanes, let settings = configuration.sharedLanes, let resolved = settings.resolve(),
              let hub = resolved.hosts.hub else { return }
        let hosts = resolved.hosts
        let appID = settings.appID
        let thisMac = AgentHosts.thisMacNames.union([hosts.selfName])
        // Each install has an id of its own, so a Mac that lost its saved state is told from the one it was.
        let installKey = keys.openLaneInstallID
        let install: String
        if let held = defaults.string(forKey: installKey), OpenLaneKey.isValidActor(held) { install = held } else {
            install = hosts.selfName + "-" + String(format: "%06x", UInt32.random(in: 0..<0xFFFFFF))
            defaults.set(install, forKey: installKey)
        }
        let transport: any OpenLaneTransport = hosts.isHub ? LocalOpenLaneTransport(appID: appID) : SSHOpenLaneTransport(hub: hub.name, appID: appID)
        let cacheFile = settings.cacheFile.deletingLastPathComponent().appendingPathComponent("open-lanes-state.json")
        let cache = FileOpenLaneCache(file: cacheFile)
        let replica = cache.load().flatMap { $0.installID == install ? $0.replica : nil } ?? OpenLaneReplica(actor: install)
        guard let replica else { return }
        let engine = OpenLaneSyncEngine(transport: transport, cache: cache)
        let probe = TmuxHubProbe(appID: appID, hub: hub.name, thisMac: thisMac)
        // Every call below that waits on a file or on ssh runs off the main actor, with its own time limit; the
        // lane rows are never held up by them.
        let coordinator = OpenLaneCoordinator(
            host: self, replica: replica, probe: probe, thisMac: thisMac,
            persist: { snapshot in try? cache.save(OpenLaneSnapshot(snapshot)) },
            readIO: { await Task.detached(priority: .utility) { (try? transport.read()).flatMap { $0 }.flatMap { try? OpenLaneBoard.decode($0) } }.value },
            syncIO: { replica, now, seed in
                await Task.detached(priority: .utility) {
                    var copy = replica
                    let outcome = engine.sync(&copy, now: now) { $0.seed(confirmedOpen: seed) }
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
        openLaneTimer = CadenceTimer(interval: 300) { [weak coordinator] in coordinator?.sync() }
        coordinator.sync()
    }

    /// The person turned the setting off: stop sharing, leave the shared file as it is.
    func stopOpenLaneSync() {
        openLaneCoordinator?.shutdown()
        openLaneCoordinator = nil
        openLaneObservers.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) }
        openLaneObservers = []
        openLaneTimer = nil
    }
}
