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
                       [.fourAcross, .fourAcross, .fourAcross, .fourAcross, .twoByTwo, .twoByTwo, .twoByTwo])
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
final class HomeRowLayoutTests: XCTestCase {
    func testTheRowsAboveTheBoardWrapInsteadOfWidening() {
        let long = String(repeating: "no sessions yet, pick one in the sidebar ", count: 4)
        let view = AgentHomeRowLayout(spacing: 10) {
            Text("No Sessions")
            Text(long)
            Button("New Session") {}
            Text("a second host with a name that goes on and on and on and on").fixedSize()
        }
        let host = NSHostingController(rootView: view)
        let narrow = host.sizeThatFits(in: CGSize(width: 400, height: 600))
        let wide = host.sizeThatFits(in: CGSize(width: 1400, height: 600))
        XCTAssertEqual(narrow.width, 400)
        XCTAssertGreaterThan(narrow.height, wide.height, "narrow wraps onto more lines")
        XCTAssertLessThanOrEqual(host.sizeThatFits(in: CGSize(width: 0, height: 600)).width, AgentHomeRowLayout.minWidth)
    }

    func testTheHeaderKeepsItsFieldOnALineOfItsOwnWhenNarrow() {
        let view = AgentHomeRowLayout(trailingLast: true) {
            Text("12 need you"); Text("8 working"); Text("30 idle or done")
            Color.clear.frame(height: 22)
        }
        let host = NSHostingController(rootView: view)
        let wide = host.sizeThatFits(in: CGSize(width: 700, height: 600))
        let narrow = host.sizeThatFits(in: CGSize(width: 364, height: 600))
        XCTAssertEqual(wide.width, 700)
        XCTAssertGreaterThan(narrow.height, wide.height)
    }

    private func plan(_ sizes: [CGSize], width: CGFloat, trailing: Bool = false, fieldHeight: CGFloat = 30)
        -> (frames: [CGRect], size: CGSize) {
        AgentHomeRowLayout.plan(count: sizes.count, width: width, spacing: 14, lineSpacing: 4, trailingLast: trailing,
                                trailingWidth: 200, natural: { sizes[$0] },
                                fit: { index, width in
                                    trailing && index == sizes.count - 1
                                        ? CGSize(width: width, height: fieldHeight)
                                        : CGSize(width: min(sizes[index].width, width), height: sizes[index].height)
                                })
    }

    func testItemsOfDifferentHeightsAreCentredOnOneLine() {
        let planned = plan([CGSize(width: 50, height: 20), CGSize(width: 50, height: 40), CGSize(width: 50, height: 10)], width: 400)
        XCTAssertEqual(planned.frames.map(\.minY), [10, 0, 15])
        XCTAssertEqual(planned.size.height, 40)
        XCTAssertEqual(planned.frames.map(\.minX), [0, 64, 128])
    }

    func testItemsAreCentredOnEveryWrappedLine() {
        let sizes = [20, 40, 10, 30].map { CGSize(width: 150, height: CGFloat($0)) }
        let planned = plan(sizes, width: 400)
        XCTAssertEqual(planned.frames.map(\.minY), [10, 0, 54, 44])
        XCTAssertEqual(planned.frames[2].minX, 0)
        XCTAssertEqual(planned.size.height, 40 + 4 + 30)
    }

    func testTheFieldIsCentredBesideTheTotalsAndAtTheRightEdge() {
        let totals = Array(repeating: CGSize(width: 80, height: 20), count: 3)
        let tall = plan(totals + [CGSize(width: 200, height: 30)], width: 700, trailing: true, fieldHeight: 30)
        XCTAssertEqual(tall.frames.map(\.minY), [5, 5, 5, 0])
        XCTAssertEqual(tall.frames[3].maxX, 700)
        let short = plan(totals + [CGSize(width: 200, height: 16)], width: 700, trailing: true, fieldHeight: 16)
        XCTAssertEqual(short.frames.map(\.minY), [0, 0, 0, 2])
        XCTAssertEqual(short.size.height, 20)
    }

    func testTheFieldOnALineOfItsOwnTakesTheWholeWidth() {
        let totals = Array(repeating: CGSize(width: 80, height: 20), count: 3)
        let planned = plan(totals + [CGSize(width: 200, height: 30)], width: 400, trailing: true, fieldHeight: 30)
        XCTAssertEqual(planned.frames.map(\.minY), [0, 0, 0, 24])
        XCTAssertEqual(planned.frames[3].width, 400)
        XCTAssertEqual(planned.frames[3].minX, 0)
        XCTAssertEqual(planned.size.height, 20 + 4 + 30)
    }

    private func headerHeight(width: CGFloat) -> CGFloat {
        let header = AgentHomeRowLayout(trailingLast: true) {
            Text("12 need you"); Text("8 working"); Text("30 idle or done")
            Color.clear.frame(height: 22)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: AgentsModeMetrics.headerRowHeight)
        return NSHostingController(rootView: header).sizeThatFits(in: CGSize(width: width, height: 600)).height
    }

    func testAHeaderWithShortTextIsTheHeightItWasOnMain() {
        XCTAssertEqual(headerHeight(width: 860), AgentsModeMetrics.headerRowHeight)
        XCTAssertEqual(headerHeight(width: 1400), AgentsModeMetrics.headerRowHeight)
        XCTAssertGreaterThanOrEqual(headerHeight(width: 400), AgentsModeMetrics.headerRowHeight)
    }
}

/// Counts how many times a column's state is made and dropped.
private final class ProbeCounter: @unchecked Sendable {
    var created = 0
    var destroyed = 0
}

private final class ProbeObject: ObservableObject {
    let counter: ProbeCounter
    init(_ counter: ProbeCounter) { self.counter = counter; counter.created += 1 }
    deinit { counter.destroyed += 1 }
}

private struct Probe: View {
    @StateObject private var object: ProbeObject
    init(_ counter: ProbeCounter) { _object = StateObject(wrappedValue: ProbeObject(counter)) }
    var body: some View { Color.clear }
}

@MainActor
final class HomeBoardSameViewsTests: XCTestCase {
    func testTheColumnsKeepTheirStateWhileTheWidthCrossesTheThreshold() {
        let counter = ProbeCounter()
        let controller = NSHostingController(rootView: AgentHomeBoardLayout {
            ForEach(0..<4, id: \.self) { _ in Probe(counter) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity))
        for width in [900, 859, 400, 396, 860, 1200, 859] as [CGFloat] {
            controller.view.frame = NSRect(x: 0, y: 0, width: width, height: 500)
            controller.view.layoutSubtreeIfNeeded()
            _ = controller.sizeThatFits(in: CGSize(width: width, height: 500))
        }
        XCTAssertEqual(counter.created, 4, "each column's state is made once")
        XCTAssertEqual(counter.destroyed, 0, "and none is dropped when the arrangement changes")
        withExtendedLifetime(controller) {}
    }
}
