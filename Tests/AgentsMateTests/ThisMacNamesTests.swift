import XCTest
@testable import AgentsMate

/// The names this Mac answers to come from sources that are local to it and need no waiting, are
/// the same on every launch of an app, and are never looked up on the network.
@MainActor
final class ThisMacNamesTests: XCTestCase {
    private let local: Set<String> = ["StudioMac", "StudioMac.local", "Studio Mac"]

    private func registry(_ selfName: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "mac-desktop", role: .hub, platform: "mac"),
                           .init(name: "mac-laptop", role: .client, platform: "mac"),
                           .init(name: "win-desktop", role: .lane, platform: "windows")], selfName: selfName)
    }

    private func suite() -> UserDefaults {
        let name = "agentsmate-names-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return defaults
    }

    private let now: (@escaping @Sendable () -> Void) -> Void = { $0() }

    // MARK: The set

    func testTheFirstLaunchHasTheKernelNameAndTheNextHasTheSystemNamesToo() {
        let defaults = suite()
        let lookup: @Sendable () -> [String] = { ["Studio Mac", "Studio-Mac", "Studio-Mac.local"] }
        let first = AgentHosts.computeThisMacNames(kernelName: { "studio.example.net" }, defaults: defaults, lookup: lookup, background: now)
        XCTAssertEqual(first, ["studio.example.net", "studio"], "the system names are not known yet")
        XCTAssertEqual(defaults.stringArray(forKey: AgentHosts.systemNamesKey), ["Studio Mac", "Studio-Mac", "Studio-Mac.local"])
        let second = AgentHosts.computeThisMacNames(kernelName: { "studio.example.net" }, defaults: defaults, lookup: lookup, background: now)
        XCTAssertEqual(second, ["studio.example.net", "studio", "Studio Mac", "Studio-Mac", "Studio-Mac.local"])
        XCTAssertEqual(AgentHosts.computeThisMacNames(kernelName: { "studio.example.net" }, defaults: defaults, lookup: lookup, background: now), second,
                       "the same on every launch")
    }

    func testRenamingTheComputerShowsOnTheNextLaunchAndTheKernelNameAtOnce() {
        let defaults = suite()
        defaults.set(["Old Name", "Old-Name", "Old-Name.local"], forKey: AgentHosts.systemNamesKey)
        let live = AgentHosts.computeThisMacNames(kernelName: { "new-kernel" }, defaults: defaults,
                                                  lookup: { ["New Name", "New-Name", "New-Name.local"] }, background: now)
        XCTAssertEqual(live, ["new-kernel", "Old Name", "Old-Name", "Old-Name.local"], "the set in use is not changed by the fetch")
        XCTAssertEqual(defaults.stringArray(forKey: AgentHosts.systemNamesKey), ["New Name", "New-Name", "New-Name.local"])
        let next = AgentHosts.computeThisMacNames(kernelName: { "new-kernel" }, defaults: defaults, lookup: { [] }, background: now)
        XCTAssertEqual(next, ["new-kernel", "New Name", "New-Name", "New-Name.local"])
    }

    func testNothingWaitsForTheSystemLookup() {
        let started = Date()
        let names = AgentHosts.computeThisMacNames(kernelName: { "studio" }, defaults: suite(),
                                                   lookup: { Thread.sleep(forTimeInterval: 1.5); return ["Late Name"] })
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5, "no wait on the calling thread")
        XCTAssertEqual(names, ["studio"])
        Thread.sleep(forTimeInterval: 1.7)
        XCTAssertEqual(names, ["studio"], "a late answer changes nothing: the set is a value")
    }

    func testTheRealSetHoldsTheKernelNameAndIsFixedForARun() {
        let kernel = AgentHosts.kernelHostName()
        XCTAssertFalse(kernel.isEmpty)
        XCTAssertTrue(AgentHosts.thisMacNames.contains(kernel))
        XCTAssertTrue(AgentHosts.thisMacNames.contains(kernel.split(separator: ".").first.map(String.init) ?? kernel))
        let first = AgentHosts.thisMacNames
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(AgentHosts.thisMacNames, first)
    }

    func testLocalNamesAddTheRegistrysNameForThisMac() {
        XCTAssertEqual(AgentHosts.localNames(registry: nil, names: local), local)
        XCTAssertEqual(AgentHosts.localNames(registry: registry("mac-desktop"), names: local), local.union(["mac-desktop"]))
        XCTAssertEqual(AgentHosts.localNames(registry: registry("Mac-Desktop.local"), names: local), local.union(["Mac-Desktop.local"]))
    }

    // MARK: The rule

    func testAFullyQualifiedFormOfTheRegistryNameIsThisMacAndNothingGenericIs() {
        let names = AgentHosts.localNames(registry: registry("mac-desktop"), names: ["MacBook-Pro", "MacBook-Pro.local", "Mac"])
        func this(_ host: String?, _ name: String? = "mac-desktop") -> Bool { AgentHosts.namesThisMac(host, names: names, registryName: name) }
        XCTAssertTrue(this("mac-desktop"))
        XCTAssertTrue(this("MAC-DESKTOP"))
        XCTAssertTrue(this("mac-desktop.tail1234.ts.net"), "the tailnet form")
        XCTAssertTrue(this("Mac-Desktop.Other-Domain.example"), "another domain under the registry name is accepted")
        XCTAssertTrue(this("owner@mac-desktop.tail1234.ts.net"))
        XCTAssertFalse(this("mac-laptop.tail1234.ts.net"), "another registry host")
        XCTAssertFalse(this("mac-desktopp.tail1234.ts.net"))
        XCTAssertFalse(this("mac-desktop-replace.tail1234.ts.net"))
        XCTAssertFalse(this("build.mac-desktop.example.net"), "the registry name must be the first label")
        // The generic names match exactly, and their first labels match nothing.
        XCTAssertTrue(this("macbook-pro"))
        XCTAssertTrue(this("MacBook-Pro.local"))
        XCTAssertFalse(this("macbook-pro.example.net"), "someone else's machine with a common name")
        XCTAssertFalse(this("mac.example.net"))
        XCTAssertFalse(this("mac-desktop.tail1234.ts.net", nil), "with no registry only the exact names count")
        XCTAssertFalse(this(nil))
        XCTAssertFalse(this(""))
        // A registry name that itself has a dot is matched whole.
        XCTAssertTrue(AgentHosts.namesThisMac("mac-desktop.local", names: ["Mac-Desktop.local"], registryName: "Mac-Desktop.local"))
        XCTAssertFalse(AgentHosts.namesThisMac("mac-desktop.tail1234.ts.net", names: ["Mac-Desktop.local"], registryName: "Mac-Desktop.local"))
    }

    // MARK: Consumers

    /// Each scenario is this Mac's registry name, and what a lane host written as that Mac must and must not be.
    private let scenarios: [(label: String, registry: AgentHosts?, thisMac: [String], elsewhere: [String])] = [
        ("hub", AgentHosts(hosts: [.init(name: "mac-desktop", role: .hub), .init(name: "mac-laptop", role: .client)], selfName: "mac-desktop"),
         ["mac-desktop", "MAC-DESKTOP", "mac-desktop.tail1234.ts.net", "StudioMac", "studiomac.local"],
         ["mac-laptop", "mac-laptop.tail1234.ts.net", "win-desktop"]),
        ("client", AgentHosts(hosts: [.init(name: "mac-desktop", role: .hub), .init(name: "mac-laptop", role: .client)], selfName: "mac-laptop"),
         ["mac-laptop", "mac-laptop.tail1234.ts.net", "Studio Mac"],
         ["mac-desktop", "mac-desktop.tail1234.ts.net"]),
        ("no registry", nil, ["StudioMac", "studiomac.local"], ["mac-desktop", "mac-desktop.tail1234.ts.net", "mac-laptop"]),
        ("self differs in case", AgentHosts(hosts: [.init(name: "mac-desktop", role: .hub), .init(name: "mac-laptop", role: .client)], selfName: "Mac-Desktop"),
         ["mac-desktop", "MAC-DESKTOP", "mac-desktop.tail1234.ts.net"], ["mac-laptop"]),
        ("self has .local", AgentHosts(hosts: [.init(name: "mac-desktop", role: .hub), .init(name: "mac-laptop", role: .client)], selfName: "mac-desktop.local"),
         ["mac-desktop.local", "MAC-DESKTOP.LOCAL"], ["mac-desktop", "mac-desktop.tail1234.ts.net", "mac-laptop"]),
    ]

    func testTheStoreJudgesHostsTheSameWayInEveryScenario() {
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil)
        let store = AgentLaneStore(configuration: config, backends: [], statusFeed: nil, defaults: suite())
        for scenario in scenarios {
            // With no registry the store reads the one on this machine, so that case is left to the other consumers.
            guard let registry = scenario.registry else { continue }
            store.liveSelfNameOverride = registry.selfName
            XCTAssertTrue(store.isThisMac(nil), scenario.label)
            XCTAssertTrue(store.isThisMac(""), scenario.label)
            // The store takes this Mac's own names from the real set, so the injected local names are left out here.
            for host in scenario.thisMac where !host.lowercased().hasPrefix("studio") {
                XCTAssertTrue(store.isThisMac(host), "\(scenario.label): \(host)")
            }
            for host in scenario.elsewhere { XCTAssertFalse(store.isThisMac(host), "\(scenario.label): \(host)") }
        }
        store.liveSelfNameOverride = nil
        for name in AgentHosts.thisMacNames { XCTAssertTrue(store.isThisMac(name.uppercased()), name) }
    }

    func testRequestsCompareHostsTheSameWayInEveryScenario() {
        for scenario in scenarios {
            func same(_ a: String?, _ b: String?) -> Bool { AgentLaneStore.sameHost(a, b, registry: scenario.registry, names: local) }
            for host in scenario.thisMac {
                XCTAssertTrue(same(host, nil), "\(scenario.label): \(host) is this Mac")
                XCTAssertTrue(same(nil, host), "\(scenario.label): \(host) is this Mac")
                XCTAssertTrue(same(host, scenario.thisMac[0]), scenario.label)
            }
            for host in scenario.elsewhere {
                XCTAssertFalse(same(host, nil), "\(scenario.label): \(host) is elsewhere")
                XCTAssertTrue(same(host, host.uppercased()), scenario.label)
            }
            XCTAssertFalse(same("far-away", "another"), scenario.label)
        }
    }

    func testBackgroundLanesAreRemoteOnlyWhenTheHostIsAnotherMac() {
        for scenario in scenarios {
            var backend = ClaudeBackgroundLaneBackend(id: "claude-bg", displayName: "Claude (background)")
            backend.localHostNames = AgentHosts.localNames(registry: scenario.registry, names: local)
            backend.registryHostName = scenario.registry?.selfName
            XCTAssertFalse(backend.isRemote(nil), scenario.label)
            XCTAssertFalse(backend.isRemote(""), scenario.label)
            for host in scenario.thisMac { XCTAssertFalse(backend.isRemote(host), "\(scenario.label): \(host)") }
            for host in scenario.elsewhere { XCTAssertTrue(backend.isRemote(host), "\(scenario.label): \(host)") }
        }
    }

    func testUsageSourcesAskOtherMacsOnlyAndAskEachOnce() {
        for scenario in scenarios {
            let own = AgentHosts.localNames(registry: scenario.registry, names: local)
            func asked(_ hosts: [String]) -> [String] {
                AgentUsageSources.remoteHosts(nil, fallbackHosts: hosts, selfNames: own, registry: scenario.registry)
            }
            XCTAssertEqual(asked(scenario.thisMac), [], "\(scenario.label): this Mac is never asked")
            XCTAssertEqual(asked(scenario.elsewhere).map { $0.lowercased() }, scenario.elsewhere.map { $0.lowercased() }, scenario.label)
            XCTAssertEqual(asked(["Hub", "hub", "HUB"]), ["Hub"], "asked once, whichever case")
        }
        let hub = scenarios[0].registry
        XCTAssertEqual(AgentUsageSources.remoteHosts(nil, fallbackHosts: nil, selfNames: nil, registry: hub), [], "on the hub the hub is this Mac")
        XCTAssertEqual(AgentUsageSources.remoteHosts(nil, fallbackHosts: nil, selfNames: AgentHosts.localNames(registry: scenarios[1].registry, names: local),
                                                     registry: scenarios[1].registry), ["mac-desktop"], "a client asks the hub")
    }

    // MARK: The registry

    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agent-hosts-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ text: String, _ name: String, in directory: URL, age: TimeInterval = 0) {
        let url = directory.appendingPathComponent(name)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: age)], ofItemAtPath: url.path)
    }

    func testARegistryWrittenAfterTheFirstAskIsSeenAtOnce() {
        let dir = directory()
        XCTAssertNil(AgentHosts.loadCached(from: dir))
        write("mac-desktop hub mac\nmac-laptop client mac\n", "hosts.conf", in: dir)
        XCTAssertNil(AgentHosts.loadCached(from: dir), "no self file yet, and a miss is not remembered")
        write("mac-laptop\n", "self", in: dir)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.selfName, "mac-laptop")
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.hub?.name, "mac-desktop")
    }

    func testChangingSelfOrTheHostsIsSeenOnTheNextAskWithoutWaiting() {
        let dir = directory()
        write("mac-desktop hub mac\nmac-laptop client mac\n", "hosts.conf", in: dir)
        write("mac-desktop\n", "self", in: dir)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.selfName, "mac-desktop")
        write("mac-laptop\n", "self", in: dir, age: 5)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.selfName, "mac-laptop", "self changed, same size")
        write("mac-desktop hub mac\nmac-laptop client mac\nmac-mini lane mac\n", "hosts.conf", in: dir, age: 10)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.hosts.count, 3)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("self"))
        XCTAssertNil(AgentHosts.loadCached(from: dir), "a removed file is a miss")
        write("mac-desktop\n", "self", in: dir, age: 20)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.selfName, "mac-desktop")
    }
}
