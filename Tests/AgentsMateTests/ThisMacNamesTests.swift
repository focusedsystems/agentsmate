import XCTest
@testable import AgentsMate

/// The names this Mac answers to come from sources that are local to it and need no waiting, are
/// the same on every launch of an app, and are never looked up on the network.
@MainActor
final class ThisMacNamesTests: XCTestCase {
    private let local: Set<String> = ["StudioMac", "StudioMac.local", "Studio Mac"]

    private func registry(_ selfName: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                           .init(name: "client-mac", role: .client, platform: "mac"),
                           .init(name: "win-pc", role: .lane, platform: "windows")], selfName: selfName)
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
        XCTAssertEqual(AgentHosts.localNames(registry: registry("hub-mac"), names: local), local.union(["hub-mac"]))
        XCTAssertEqual(AgentHosts.localNames(registry: registry("Hub-Mac.local"), names: local), local.union(["Hub-Mac.local"]))
    }

    // MARK: The rule

    func testOnlyTheRegistryNameUnderLocalOrATailnetIsThisMacAndNothingGenericIs() {
        let registry = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub),
                                          .init(name: "client-mac", role: .client)], selfName: "hub-mac")
        let names = AgentHosts.localNames(registry: registry, names: ["MacBook-Pro", "MacBook-Pro.local", "Mac"])
        func this(_ host: String?, _ registryNames: Set<String> = ["hub-mac"]) -> Bool {
            AgentHosts.namesThisMac(host, names: names, registryNames: registryNames)
        }
        XCTAssertTrue(this("hub-mac"))
        XCTAssertTrue(this("HUB-MAC"))
        XCTAssertTrue(this("hub-mac.local"), "the Bonjour form")
        XCTAssertTrue(this("Hub-Mac.LOCAL"))
        XCTAssertTrue(this("hub-mac.tail1234.ts.net"), "the tailnet form")
        XCTAssertTrue(this("owner@hub-mac.tail1234.ts.net"))
        XCTAssertFalse(this("hub-mac.other.example"), "another domain is another machine")
        XCTAssertFalse(this("hub-mac.example.net"))
        XCTAssertFalse(this("hub-mac.localdomain"))
        XCTAssertFalse(this("hub-mac.ts.net.example"))
        XCTAssertFalse(this("client-mac.tail1234.ts.net"), "another registry host")
        XCTAssertFalse(this("hub-macc.tail1234.ts.net"))
        XCTAssertFalse(this("build.hub-mac.local"), "the registry name must be the first label")
        // The generic names match exactly, and their first labels match nothing.
        XCTAssertTrue(this("macbook-pro"))
        XCTAssertTrue(this("MacBook-Pro.local"))
        XCTAssertFalse(this("macbook-pro.example.net"), "someone else's machine with a common name")
        XCTAssertFalse(this("macbook-pro.tail1234.ts.net"), "a generic name is not the registry's")
        XCTAssertFalse(this("mac.example.net"))
        XCTAssertFalse(this("hub-mac.tail1234.ts.net", []), "with no registry only the exact names count")
        XCTAssertFalse(this(nil))
        XCTAssertFalse(this(""))
        // A registry name that itself has a dot is matched whole.
        XCTAssertTrue(AgentHosts.namesThisMac("hub-mac.local", names: ["Hub-Mac.local"], registryNames: ["Hub-Mac.local"]))
        XCTAssertFalse(AgentHosts.namesThisMac("hub-mac.tail1234.ts.net", names: ["Hub-Mac.local"], registryNames: ["Hub-Mac.local"]))
    }

    func testHostsConfKeepsItsFormat() {
        let hosts = AgentHosts.parse("a hub mac\nb client mac extra,columns\nc lane windows\n")
        XCTAssertEqual(hosts, [.init(name: "a", role: .hub, platform: "mac"), .init(name: "b", role: .client, platform: "mac"),
                               .init(name: "c", role: .lane, platform: "windows")], "a column after the platform names nothing")
        XCTAssertEqual(AgentHosts(hosts: hosts, selfName: "a").selfNames, ["a"])
    }

    // MARK: The stored names

    func testStoredNamesAreLimitedInNumberLengthAndCharacters() {
        let defaults = suite()
        let long = String(repeating: "a", count: 101)
        let fine = String(repeating: "b", count: 100)
        defaults.set(["Studio’s Mac", long, "evil;name", "a/b", "name\nx", "emoji \u{1F600}", "", fine, "Fifth", "Sixth"],
                     forKey: AgentHosts.systemNamesKey)
        let names = AgentHosts.computeThisMacNames(kernelName: { "kernel" }, defaults: defaults, lookup: { [] }, background: now)
        // Four entries are read, then the ones with other characters, or too long, or empty, are dropped.
        XCTAssertEqual(names, ["kernel", "Studio’s Mac"])
        defaults.set(["one", "two", "three", "four", "five", "six"], forKey: AgentHosts.systemNamesKey)
        XCTAssertEqual(AgentHosts.computeThisMacNames(kernelName: { "kernel" }, defaults: defaults, lookup: { [] }, background: now),
                       ["kernel", "one", "two", "three", "four"])
        defaults.set([fine, long], forKey: AgentHosts.systemNamesKey)
        XCTAssertEqual(AgentHosts.computeThisMacNames(kernelName: { "kernel" }, defaults: defaults, lookup: { [] }, background: now),
                       ["kernel", fine])
    }

    func testAStoredNameThatIsAnotherRegistryHostIsNotThisMac() {
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "client-mac", role: .client),
                                       .init(name: "win-pc", role: .lane)], selfName: "hub-mac")
        let names = AgentHosts.localNames(registry: hosts, names: ["Studio Mac", "client-mac", "CLIENT-MAC.local", "WIN-PC",
                                                                    "win-pc.tail1234.ts.net", "hub-mac"])
        XCTAssertEqual(names, ["Studio Mac", "hub-mac"], "another host's name or first label is dropped, and this Mac's own is kept")
        // The same set on the other Mac is the mirror.
        let onLaptop = AgentHosts(hosts: hosts.hosts, selfName: "client-mac")
        XCTAssertEqual(AgentHosts.localNames(registry: onLaptop, names: ["hub-mac", "Studio Mac"]), ["Studio Mac", "client-mac"])
        XCTAssertEqual(AgentHosts.localNames(registry: nil, names: ["client-mac"]), ["client-mac"], "with no registry nothing is another host")
    }

    // MARK: Consumers

    /// Each scenario is this Mac's registry name, and what a lane host written as that Mac must and must not be.
    private let scenarios: [(label: String, registry: AgentHosts?, thisMac: [String], elsewhere: [String])] = [
        ("hub", AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "client-mac", role: .client)], selfName: "hub-mac"),
         ["hub-mac", "HUB-MAC", "hub-mac.tail1234.ts.net", "hub-mac.local", "StudioMac", "studiomac.local"],
         ["client-mac", "client-mac.tail1234.ts.net", "win-pc", "hub-mac.other.example", "hub-mac.example.net"]),
        ("client", AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "client-mac", role: .client)], selfName: "client-mac"),
         ["client-mac", "client-mac.tail1234.ts.net", "client-mac.local", "Studio Mac"],
         ["hub-mac", "hub-mac.tail1234.ts.net", "client-mac.other.example"]),
        ("no registry", nil, ["StudioMac", "studiomac.local"], ["hub-mac", "hub-mac.tail1234.ts.net", "hub-mac.local", "client-mac"]),
        ("self differs in case", AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "client-mac", role: .client)], selfName: "Hub-Mac"),
         ["hub-mac", "HUB-MAC", "hub-mac.tail1234.ts.net", "hub-mac.local"], ["client-mac", "hub-mac.other.example"]),
        ("self has .local", AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "client-mac", role: .client)], selfName: "hub-mac.local"),
         ["hub-mac.local", "HUB-MAC.LOCAL"], ["hub-mac", "hub-mac.tail1234.ts.net", "client-mac"]),
    ]

    func testTheStoreJudgesHostsTheSameWayInEveryScenario() {
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil)
        let store = AgentLaneStore(configuration: config, backends: [], statusFeed: nil, defaults: suite())
        for scenario in scenarios {
            // With no registry the store reads the one on this machine, so that case is left to the other consumers.
            guard let registry = scenario.registry else { continue }
            store.setAgentHostsForTesting(registry)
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
            backend.registryHostNames = scenario.registry?.selfNames ?? []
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
                                                     registry: scenarios[1].registry), ["hub-mac"], "a client asks the hub")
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
        write("hub-mac hub mac\nclient-mac client mac\n", "hosts.conf", in: dir)
        XCTAssertNil(AgentHosts.loadCached(from: dir), "no self file yet, and a miss is not remembered")
        write("client-mac\n", "self", in: dir)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.selfName, "client-mac")
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.hub?.name, "hub-mac")
    }

    func testChangingSelfOrTheHostsIsSeenOnTheNextAskWithoutWaiting() {
        let dir = directory()
        write("hub-mac hub mac\nclient-mac client mac\n", "hosts.conf", in: dir)
        write("hub-mac\n", "self", in: dir)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.selfName, "hub-mac")
        write("client-mac\n", "self", in: dir, age: 5)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.selfName, "client-mac", "self changed, same size")
        write("hub-mac hub mac\nclient-mac client mac\nlane-mac lane mac\n", "hosts.conf", in: dir, age: 10)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.hosts.count, 3)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("self"))
        XCTAssertNil(AgentHosts.loadCached(from: dir), "a removed file is a miss")
        write("hub-mac\n", "self", in: dir, age: 20)
        XCTAssertEqual(AgentHosts.loadCached(from: dir)?.selfName, "hub-mac")
    }
}
