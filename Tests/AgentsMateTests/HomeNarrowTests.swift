import XCTest
import SwiftUI
import AppKit
@testable import AgentsMate

final class HomeBoardMetricsTests: XCTestCase {
    typealias M = AgentHomeBoardMetrics

    func testFourAcrossNeedsEightHundredSixtyAndTwoByTwoNeedsLess() {
        XCTAssertEqual(M.fourAcrossMinWidth, 860)
        XCTAssertLessThanOrEqual(M.narrowMinWidth, 400)
        XCTAssertEqual(M.arrangement(forWidth: 859), .twoByTwo)
        XCTAssertEqual(M.arrangement(forWidth: 860), .fourAcross)
        XCTAssertEqual(M.arrangement(forWidth: 861), .fourAcross)
    }

    func testAnUnknownOrZeroWidthIsTheNarrowLayout() {
        for width in [nil, 0, -5, .infinity, .nan] as [CGFloat?] {
            XCTAssertEqual(M.arrangement(forWidth: width), .twoByTwo, "\(String(describing: width))")
        }
    }

    func testResizingInBothDirectionsFollowsTheWidthOnly() {
        let widths: [CGFloat] = [1200, 860, 859, 400, 396, 861, 300, 0, 1200, 859.9, 860.0]
        let first = widths.map { M.arrangement(forWidth: $0) }
        let again = widths.map { M.arrangement(forWidth: $0) }
        XCTAssertEqual(first, again)
        XCTAssertEqual(first, [.fourAcross, .fourAcross, .twoByTwo, .twoByTwo, .twoByTwo, .fourAcross, .twoByTwo,
                               .twoByTwo, .fourAcross, .twoByTwo, .fourAcross])
    }

    func testTheSizeAskedForDoesNotDependOnTheArrangement() {
        for width in [nil, 0, 100, 396, 400, 859, 860, 861, 2000, .infinity] as [CGFloat?] {
            let size = M.size(width: width, height: 500, count: 4)
            XCTAssertGreaterThanOrEqual(size.width, M.narrowMinWidth)
            if let width, width.isFinite, width >= M.narrowMinWidth { XCTAssertEqual(size.width, width) }
        }
        XCTAssertEqual(M.size(width: 0, height: 0, count: 4).width, M.narrowMinWidth)
        XCTAssertEqual(M.size(width: 0, height: 0, count: 4).height, M.narrowMinHeight)
        XCTAssertEqual(M.size(width: 900, height: 0, count: 4).height, M.wideMinHeight)
        XCTAssertEqual(M.size(width: nil, height: nil, count: 4).width, M.narrowMinWidth)
    }

    func testFourAcrossPlacesTheColumnsInOrderInsideTheBoard() {
        let frames = M.frames(count: 4, in: CGSize(width: 860, height: 500))
        XCTAssertEqual(frames.map(\.width), [200, 200, 200, 200])
        XCTAssertEqual(frames.map(\.minX), [12, 224, 436, 648])
        XCTAssertEqual(Set(frames.map(\.minY)), [12])
        XCTAssertEqual(frames.last?.maxX, 848)
        XCTAssertEqual(frames[0].height, 476)
    }

    func testTwoByTwoPutsNeedsYouAndWorkingOnTopAndTheRestBelow() {
        let frames = M.frames(count: 4, in: CGSize(width: 859, height: 500))
        XCTAssertEqual(frames[0].minY, frames[1].minY)
        XCTAssertEqual(frames[2].minY, frames[3].minY)
        XCTAssertLessThan(frames[0].minX, frames[1].minX)
        XCTAssertEqual(frames[0].minX, frames[2].minX)
        XCTAssertEqual(frames[1].minX, frames[3].minX)
        XCTAssertGreaterThan(frames[2].minY, frames[0].maxY)
        XCTAssertEqual(frames[0].height, frames[2].height, "the rows share the height")
        XCTAssertEqual(frames[2].maxY, 488)
        XCTAssertEqual(frames[1].maxX, 847)
        XCTAssertEqual(frames[1].minX - frames[0].maxX, M.gap)
    }

    func testEveryColumnStaysInsideTheBoardAtTheSmallestSize() {
        let size = CGSize(width: M.narrowMinWidth, height: M.narrowMinHeight)
        let frames = M.frames(count: 4, in: size)
        XCTAssertEqual(frames.count, 4)
        for frame in frames {
            XCTAssertGreaterThanOrEqual(frame.width, M.narrowColumnMinWidth)
            XCTAssertGreaterThanOrEqual(frame.height, M.columnMinHeight)
            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(frame))
        }
        for (a, b) in [(0, 1), (0, 2), (0, 3), (1, 2), (1, 3), (2, 3)] {
            XCTAssertFalse(frames[a].intersects(frames[b]), "\(a) and \(b)")
        }
        XCTAssertTrue(M.frames(count: 0, in: size).isEmpty)
        XCTAssertEqual(M.frames(count: 4, in: .zero).count, 4)
    }

    func testASidebarChangeIsOnlyAWidthChange() {
        // 1280 wide window: the board is what is left of it beside the sidebar.
        let beside: [CGFloat] = [1280 - 200, 1280 - 260, 1280 - 380, 1280, 842 - 380, 800 - 380, 842 - 200]
        XCTAssertEqual(beside.map { M.arrangement(forWidth: $0) },
                       [.fourAcross, .fourAcross, .twoByTwo, .fourAcross, .twoByTwo, .twoByTwo, .twoByTwo])
        XCTAssertGreaterThanOrEqual(800 - 380 - 1, M.narrowMinWidth, "800 wide with the widest sidebar and its divider fits")
    }
}

final class HomeBoardKeysTests: XCTestCase {
    private let wide = AgentHomeArrangement.fourAcross
    private let narrow = AgentHomeArrangement.twoByTwo
    private func move(_ m: AgentHome.Move, _ from: String?, _ columns: [[String]],
                      _ arrangement: AgentHomeArrangement) -> String? {
        AgentHome.move(m, from: from, in: columns, arrangement: arrangement)
    }

    func testTheWideKeysAreUnchanged() {
        let columns = [["a", "b"], [], ["c", "d", "e"], ["f"]]
        for from in ["a", "b", "c", "e", "f", nil] as [String?] {
            for m in [AgentHome.Move.up, .down, .left, .right] {
                XCTAssertEqual(move(m, from, columns, wide), AgentHome.move(m, from: from, in: columns), "\(m) from \(from ?? "nil")")
            }
        }
        XCTAssertEqual(move(.right, "b", columns, wide), "d", "wide: right skips the empty column to the same position")
    }

    func testLeftAndRightStayInTheRow() {
        let columns = [["a", "b"], ["c"], ["d", "e"], ["f", "g", "h"]]
        XCTAssertEqual(move(.right, "a", columns, narrow), "c")
        XCTAssertEqual(move(.right, "b", columns, narrow), "c", "the closest card when the other column is shorter")
        XCTAssertEqual(move(.left, "c", columns, narrow), "a")
        XCTAssertEqual(move(.right, "c", columns, narrow), "c", "no loop to the next row")
        XCTAssertEqual(move(.left, "a", columns, narrow), "a", "no loop to the previous row")
        XCTAssertEqual(move(.right, "e", columns, narrow), "g")
        XCTAssertEqual(move(.left, "h", columns, narrow), "e")
    }

    func testLeftAndRightStayPutWhenTheOtherColumnIsEmpty() {
        let columns = [["a"], [], [], ["d"]]
        XCTAssertEqual(move(.right, "a", columns, narrow), "a")
        XCTAssertEqual(move(.left, "d", columns, narrow), "d")
    }

    func testUpAndDownGoThroughTheColumnThenToTheOneAboveOrBelow() {
        let columns = [["a", "b"], ["c", "d"], ["e", "f"], ["g"]]
        XCTAssertEqual(move(.down, "a", columns, narrow), "b")
        XCTAssertEqual(move(.down, "b", columns, narrow), "e", "to the top of the column below")
        XCTAssertEqual(move(.down, "d", columns, narrow), "g")
        XCTAssertEqual(move(.up, "e", columns, narrow), "b", "to the bottom of the column above")
        XCTAssertEqual(move(.up, "g", columns, narrow), "d")
        XCTAssertEqual(move(.up, "f", columns, narrow), "e")
        XCTAssertEqual(move(.up, "a", columns, narrow), "a", "no loop to the bottom")
        XCTAssertEqual(move(.down, "f", columns, narrow), "f", "no loop to the top")
        XCTAssertEqual(move(.down, "g", columns, narrow), "g")
    }

    func testAnEmptyColumnBesideOrBelowIsNotEntered() {
        let columns = [["a"], ["b"], [], []]
        XCTAssertEqual(move(.down, "a", columns, narrow), "a")
        XCTAssertEqual(move(.down, "b", columns, narrow), "b")
        XCTAssertEqual(move(.up, "a", columns, narrow), "a")
        let below = [[], [], ["x"], ["y"]]
        XCTAssertEqual(move(.up, "x", below, narrow), "x")
    }

    func testNothingMovesDiagonally() {
        let columns = [["a"], ["b"], ["c"], ["d"]]
        XCTAssertEqual(move(.down, "a", columns, narrow), "c")
        XCTAssertEqual(move(.down, "b", columns, narrow), "d")
        XCTAssertEqual(move(.right, "c", columns, narrow), "d")
        XCTAssertEqual(move(.up, "d", columns, narrow), "b")
    }

    func testWithNothingSelectedAnyMoveLandsOnTheFirstCard() {
        let columns = [[], ["b", "c"], ["d"], []]
        for m in [AgentHome.Move.up, .down, .left, .right] {
            XCTAssertEqual(move(m, nil, columns, narrow), "b")
            XCTAssertEqual(move(m, "gone", columns, narrow), "b")
        }
        XCTAssertNil(move(.down, nil, [[], [], [], []], narrow))
    }
}

@MainActor
final class HomeBoardSizeTests: XCTestCase {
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
        let host = NSHostingView(rootView: AgentHomeView(store: store))
        var at: [CGFloat: CGSize] = [:]
        for width in [400, 420, 600, 859, 860, 1200] as [CGFloat] {
            at[width] = host.sizeThatFits(ProposedViewSize(width: width, height: 600))
        }
        return (host.sizeThatFits(ProposedViewSize(width: 0, height: 0)), at)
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

    func testTheRowsAboveTheBoardWrapInsteadOfWidening() {
        let long = String(repeating: "no sessions yet, pick one in the sidebar ", count: 4)
        let view = AgentHomeRowLayout(spacing: 10) {
            Text("No Sessions")
            Text(long)
            Button("New Session") {}
            Text("a second host with a name that goes on and on and on and on").fixedSize()
        }
        let host = NSHostingView(rootView: view)
        let narrow = host.sizeThatFits(ProposedViewSize(width: 400, height: nil))
        let wide = host.sizeThatFits(ProposedViewSize(width: 1400, height: nil))
        XCTAssertEqual(narrow.width, 400)
        XCTAssertGreaterThan(narrow.height, wide.height, "narrow wraps onto more lines")
        XCTAssertLessThanOrEqual(host.sizeThatFits(ProposedViewSize(width: 0, height: nil)).width, AgentHomeRowLayout.minWidth)
    }

    func testTheHeaderKeepsItsFieldOnALineOfItsOwnWhenNarrow() {
        let view = AgentHomeRowLayout(trailingLast: true) {
            Text("12 need you"); Text("8 working"); Text("30 idle or done")
            Color.clear.frame(height: 22)
        }
        let host = NSHostingView(rootView: view)
        let wide = host.sizeThatFits(ProposedViewSize(width: 700, height: nil))
        let narrow = host.sizeThatFits(ProposedViewSize(width: 364, height: nil))
        XCTAssertEqual(wide.width, 700)
        XCTAssertGreaterThan(narrow.height, wide.height)
    }
}
