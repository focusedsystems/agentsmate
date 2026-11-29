import XCTest
@testable import AgentsMate

/// The names this Mac answers to come from sources that are local to it, are
/// the same on every launch, and are never looked up on the network.
@MainActor
final class ThisMacNamesTests: XCTestCase {
    private let local: Set<String> = ["StudioMac", "StudioMac.local", "Studio Mac"]

    private func registry(_ selfName: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "mac-desktop", role: .hub, platform: "mac"),
                           .init(name: "mac-laptop", role: .client, platform: "mac"),
                           .init(name: "win-desktop", role: .lane, platform: "windows")], selfName: selfName)
    }

    // MARK: The set

    func testTheSetIsTheKernelNameAndTheSystemNamesAndTheirShortForms() {
        let names = AgentHosts.computeThisMacNames(kernelName: { "Studio-Mac.example.net" },
                                                   systemNames: { ["Studio Mac", "Studio-Mac", "Studio-Mac.local"] })
        XCTAssertEqual(names, ["Studio-Mac.example.net", "Studio-Mac", "Studio Mac", "Studio-Mac.local"])
    }

    func testTheRealSetHoldsTheKernelNameAndIsTheSameEveryTime() {
        let first = AgentHosts.computeThisMacNames()
        for _ in 0..<5 { XCTAssertEqual(AgentHosts.computeThisMacNames(), first) }
        XCTAssertEqual(AgentHosts.thisMacNames, first)
        let kernel = AgentHosts.kernelHostName()
        XCTAssertFalse(kernel.isEmpty)
        XCTAssertTrue(first.contains(kernel))
        XCTAssertTrue(first.contains(kernel.split(separator: ".").first.map(String.init) ?? kernel))
        // Not what a reverse lookup answers: that name is not in the set unless a local source gave it.
        let sources = Set([kernel] + AgentHosts.systemConfigurationNames()).flatMap { raw in
            [raw] + (raw.split(separator: ".").first.map { [String($0)] } ?? [])
        }
        XCTAssertEqual(first, Set(sources))
    }

    func testASlowSystemLookupIsLeftOutForGoodAndNeverMergedLater() {
        let started = Date()
        let names = AgentHosts.computeThisMacNames(kernelName: { "studio" },
                                                   systemNames: { Thread.sleep(forTimeInterval: 1.5); return ["Late Name"] },
                                                   timeout: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "the wait is bounded")
        XCTAssertEqual(names, ["studio"])
        Thread.sleep(forTimeInterval: 1.6)
        XCTAssertEqual(names, ["studio"], "a late answer changes nothing: the set is a value")
    }

    func testLocalNamesAddTheRegistrysNameForThisMac() {
        XCTAssertEqual(AgentHosts.localNames(registry: nil, names: local), local)
        XCTAssertEqual(AgentHosts.localNames(registry: registry("mac-desktop"), names: local), local.union(["mac-desktop"]))
        XCTAssertEqual(AgentHosts.localNames(registry: registry("Mac-Desktop.local"), names: local), local.union(["Mac-Desktop.local"]))
    }

    func testTheCachedRegistryIsOneReadForCallersThatComeTogether() {
        XCTAssertEqual(AgentHosts.loadCached(), AgentHosts.loadCached())
    }

    // MARK: Consumers

    /// Usage sources never read over ssh from this Mac itself, and read from the hub otherwise.
    func testUsageSourcesAskOtherMacsOnly() {
        func remotes(_ r: AgentHosts?) -> [String] {
            AgentUsageSources.remoteHosts(nil, fallbackHosts: nil, selfNames: AgentHosts.localNames(registry: r, names: local), registry: r)
        }
        XCTAssertEqual(remotes(registry("mac-desktop")), [], "on the hub")
        XCTAssertEqual(remotes(registry("mac-laptop")), ["mac-desktop"], "on the client")
        XCTAssertEqual(remotes(nil), [], "with no registry")
        // Compared ignoring case, as the other consumers do; a .local suffix makes it another name.
        XCTAssertEqual(remotes(registry("Mac-Desktop")), [], "self name differing in case")
        XCTAssertEqual(remotes(registry("mac-desktop.local")), ["mac-desktop"], "self name with a .local suffix")
        XCTAssertEqual(AgentUsageSources.remoteHosts(nil, fallbackHosts: ["studiomac", "far"],
                                                     selfNames: AgentHosts.localNames(registry: nil, names: local), registry: nil),
                       ["far"], "this Mac's own name in another case is this Mac")
    }

    func testABackgroundLaneOnThisMacIsNotRemote() {
        func backend(_ r: AgentHosts?) -> ClaudeBackgroundLaneBackend {
            var backend = ClaudeBackgroundLaneBackend(id: "claude-bg", displayName: "Claude (background)")
            backend.localHostNames = AgentHosts.localNames(registry: r, names: local)
            return backend
        }
        let hub = backend(registry("mac-desktop")), client = backend(registry("mac-laptop")), none = backend(nil)
        let caseDiffers = backend(registry("Mac-Desktop.local"))
        for host in [nil, "", "StudioMac", "studiomac", "Studio Mac", "STUDIOMAC.LOCAL"] as [String?] {
            for (name, lane) in [("hub", hub), ("client", client), ("none", none), ("case", caseDiffers)] {
                XCTAssertFalse(lane.isRemote(host), "\(name): \(host ?? "nil")")
            }
        }
        XCTAssertFalse(hub.isRemote("mac-desktop"))
        XCTAssertFalse(hub.isRemote("MAC-DESKTOP"))
        XCTAssertTrue(hub.isRemote("mac-laptop"))
        XCTAssertTrue(client.isRemote("mac-desktop"))
        XCTAssertFalse(client.isRemote("mac-laptop"))
        XCTAssertTrue(none.isRemote("mac-desktop"))
        XCTAssertFalse(none.isRemote("StudioMac"))
        XCTAssertFalse(caseDiffers.isRemote("mac-desktop.local"), "the registry name with its .local suffix matches ignoring case")
        XCTAssertTrue(caseDiffers.isRemote("mac-desktop"), "without the suffix it is another name, as before")
    }

    func testSameHostForRequestsTreatsThisMacAsOneHost() {
        func same(_ a: String?, _ b: String?, _ r: AgentHosts?) -> Bool { LaneRequests_sameHost(a, b, r) }
        XCTAssertTrue(same(nil, "mac-desktop", registry("mac-desktop")), "on the hub")
        XCTAssertFalse(same(nil, "mac-desktop", registry("mac-laptop")), "on the client")
        XCTAssertTrue(same("mac-laptop", nil, registry("mac-laptop")))
        XCTAssertTrue(same("StudioMac", nil, nil), "with no registry")
        XCTAssertFalse(same("mac-desktop", nil, nil))
        XCTAssertTrue(same("mac-desktop.local", "", registry("Mac-Desktop.local")))
        XCTAssertFalse(same("mac-desktop", nil, registry("Mac-Desktop.local")))
        XCTAssertTrue(same("far", "FAR", registry("mac-desktop")))
    }

    private func LaneRequests_sameHost(_ a: String?, _ b: String?, _ r: AgentHosts?) -> Bool {
        AgentLaneStore.sameHost(a, b, registry: r, names: local)
    }

    func testTheStoreJudgesHostsTheSameWayOnTheHubTheClientAndWithNoRegistry() {
        let defaults = UserDefaults(suiteName: "agentsmate-names-\(UUID().uuidString)")!
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil)
        let store = AgentLaneStore(configuration: config, backends: [], statusFeed: nil, defaults: defaults)
        let realNames = AgentHosts.thisMacNames
        for (selfName, remote) in [("mac-desktop", "mac-laptop"), ("mac-laptop", "mac-desktop"), ("Mac-Desktop.local", "mac-laptop")] {
            store.liveSelfNameOverride = selfName
            XCTAssertTrue(store.isThisMac(nil), selfName)
            XCTAssertTrue(store.isThisMac(selfName), selfName)
            XCTAssertTrue(store.isThisMac(selfName.uppercased()), selfName)
            XCTAssertFalse(store.isThisMac(remote), "\(remote) from \(selfName)")
            for name in realNames { XCTAssertTrue(store.isThisMac(name.uppercased()), name) }
        }
        store.liveSelfNameOverride = nil
        store.setAgentHostsForTesting(nil)
        XCTAssertFalse(store.isThisMac("some-other-mac-\(UUID().uuidString)"))
    }
}
