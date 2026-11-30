import XCTest
import SwiftUI
import AppKit
@testable import AgentsMate

@MainActor
final class HomeViewSizeTests: XCTestCase {
    private func lane(_ id: String, _ title: String) -> AgentLane {
        AgentLane(id: id, title: title, directory: URL(fileURLWithPath: "/work/a-rather-long-folder-name/and/another-long-one"),
                  backendID: "shell")
    }

    private func makeStore(lanes: [AgentLane]) -> AgentLaneStore {
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false)
        let store = AgentLaneStore(configuration: config, backends: [CommandLaneBackend.shell], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-narrow-\(UUID().uuidString)")!)
        store.sync(lanes: lanes)
        for (index, lane) in lanes.enumerated() where index % 2 == 0 {
            store.sessions[lane.id]?.liveHint = LiveSessionHint(state: index % 4 == 0 ? .working : .needsYou, host: nil, seen: Date())
        }
        return store
    }

    private func sizes(_ store: AgentLaneStore) -> (least: CGSize, at: [CGFloat: CGSize]) {
        let host = NSHostingController(rootView: AgentHomeView(store: store))
        var at: [CGFloat: CGSize] = [:]
        for width in [400, 420, 600, 859, 860, 1200] as [CGFloat] {
            at[width] = host.sizeThatFits(in: CGSize(width: width, height: 600))
        }
        return (host.sizeThatFits(in: CGSize(width: 0, height: 0)), at)
    }

    private func check(_ store: AgentLaneStore, _ name: String) {
        let result = sizes(store)
        XCTAssertLessThanOrEqual(result.least.width, 400, "\(name): the least width it needs is \(result.least.width)")
        for (width, size) in result.at {
            XCTAssertLessThanOrEqual(size.width, width, "\(name): offered \(width), asked for \(size.width)")
        }
    }

    func testTheViewFitsInFourHundredPointsWithLongLanesAndTotals() {
        let long = String(repeating: "a very long lane name ", count: 6)
        check(makeStore(lanes: (0..<6).map { lane("lane\($0)", long + "\($0)") }), "lanes")
    }

    func testTheViewFitsInFourHundredPointsWithNoLanes() {
        check(makeStore(lanes: []), "no lanes")
    }
}
