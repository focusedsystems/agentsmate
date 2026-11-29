import XCTest
import AppKit
import SwiftTerm
@testable import SwiftTerm
@testable import AgentsMate

/// A lane's history is held as it fills, not all at once. These tests run the
/// same output and the same resizes through a terminal that behaves as
/// SwiftTerm does on its own and through one that is governed, and require the
/// two to hold the same lines, cell for cell.
@MainActor
final class ScrollbackGovernorTests: XCTestCase {
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var window: NSWindow!

    override func setUp() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 2400, height: 900),
                          styleMask: [.titled], backing: .buffered, defer: true)
    }

    /// The first is SwiftTerm on its own, the second governed, both set to `limit` lines.
    private func pair(limit: Int, size: NSSize = NSSize(width: 900, height: 500)) -> (plain: AgentTerminalView, governed: AgentTerminalView) {
        let plain = AgentTerminalView(frame: NSRect(origin: .zero, size: NSSize(width: 800, height: 480)))
        plain.scrollback.isEnabled = false
        let governed = AgentTerminalView(frame: NSRect(origin: .zero, size: NSSize(width: 800, height: 480)))
        for view in [plain, governed] {
            window.contentView?.addSubview(view)
            view.font = font
        }
        plain.setScrollbackLimit(limit)
        governed.setScrollbackLimit(limit)
        plain.setFrameSize(size)
        governed.setFrameSize(size)
        return (plain, governed)
    }

    private struct Cell: Equatable { var code: Int32; var width: Int8; var attribute: Attribute }
    private struct Snapshot: Equatable {
        var cols: Int, rows: Int
        var lines: [[Cell]]
        var wrapped: [Bool]
        var x: Int, y: Int, yDisp: Int
        var alternate: Bool
    }

    private func snapshot(_ view: AgentTerminalView) -> Snapshot {
        let terminal = view.getTerminal()
        let buffer = terminal.normalBuffer
        var lines: [[Cell]] = []
        var wrapped: [Bool] = []
        for i in 0..<buffer.lines.count {
            let line = buffer.lines[i]
            lines.append(line.getData().map { Cell(code: $0.code, width: $0.width, attribute: $0.attribute) })
            wrapped.append(line.isWrapped)
        }
        return Snapshot(cols: terminal.cols, rows: terminal.rows, lines: lines, wrapped: wrapped,
                        x: buffer.x, y: buffer.y, yDisp: buffer.yDisp, alternate: terminal.isCurrentBufferAlternate)
    }

    private func feed(_ views: [AgentTerminalView], _ text: String, chunk: Int = 4096) {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + chunk, bytes.count)
            for view in views { view.dataReceived(slice: bytes[offset..<end]) }
            offset = end
        }
    }

    private func assertSame(_ p: (plain: AgentTerminalView, governed: AgentTerminalView), _ step: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let a = snapshot(p.plain), b = snapshot(p.governed)
        XCTAssertEqual(a.cols, b.cols, "\(step): columns", file: file, line: line)
        XCTAssertEqual(a.rows, b.rows, "\(step): rows", file: file, line: line)
        XCTAssertEqual(a.lines.count, b.lines.count, "\(step): lines held", file: file, line: line)
        XCTAssertEqual([a.x, a.y, a.yDisp], [b.x, b.y, b.yDisp], "\(step): cursor and scroll position", file: file, line: line)
        XCTAssertEqual(a.alternate, b.alternate, "\(step): screen", file: file, line: line)
        XCTAssertEqual(a.wrapped, b.wrapped, "\(step): wrapped flags", file: file, line: line)
        // Compared as a whole so a failure prints once, not for every line.
        XCTAssertTrue(a.lines == b.lines, "\(step): cell contents differ", file: file, line: line)
    }

    private func text(_ lines: Range<Int>, width: Int, tag: String) -> String {
        lines.map { i in
            let body = String(repeating: "abcdefghij", count: (i % 5) * width / 10 + 1)
            return "\u{1B}[3\(i % 8)m\(tag) \(i) \(i % 7 == 0 ? "" : body) 日本語\u{1B}[0m\r\n"
        }.joined()
    }

    private func redraw(frames: Int, height: Int = 60) -> String {
        var s = ""
        for frame in 0..<frames {
            if frame > 0 { s += String(repeating: "\u{1B}[2K\u{1B}[1A", count: height) + "\u{1B}[2K\r" }
            for r in 0..<height { s += "\u{1B}[38;5;\(30 + r % 8)m│ step \(frame) line \(r)\u{1B}[0m\r\n" }
        }
        return s
    }

    // MARK: Same lines

    func testOutputResizesAndAFontChangeLeaveTheSameLines() {
        let p = pair(limit: 2500)
        let both = [p.plain, p.governed]
        feed(both, text(0..<400, width: 150, tag: "first"))
        assertSame(p, "first output")
        feed(both, redraw(frames: 12))
        assertSame(p, "redraw frames")
        for (step, width) in [("wider", 1500), ("narrower", 520), ("much narrower", 300), ("wide again", 1100)] {
            p.plain.setFrameSize(NSSize(width: CGFloat(width), height: 500))
            p.governed.setFrameSize(NSSize(width: CGFloat(width), height: 500))
            assertSame(p, step)
            feed(both, text(0..<700, width: 120, tag: step))
            assertSame(p, "\(step), then output")
        }
        p.plain.setFrameSize(NSSize(width: 1100, height: 760))
        p.governed.setFrameSize(NSSize(width: 1100, height: 760))
        assertSame(p, "taller")
        p.plain.font = NSFont.monospacedSystemFont(ofSize: 17, weight: .regular)
        p.governed.setLaneFont(NSFont.monospacedSystemFont(ofSize: 17, weight: .regular))
        assertSame(p, "larger text")
        feed(both, text(0..<3500, width: 200, tag: "overflow"))
        assertSame(p, "history past its limit")
        XCTAssertLessThanOrEqual(snapshot(p.governed).lines.count, 2500 + snapshot(p.governed).rows)
    }

    func testOneHugeChunkAndTheAlternateScreen() {
        let p = pair(limit: 4000)
        let both = [p.plain, p.governed]
        // Every byte a line feed: the most lines a chunk can add.
        feed(both, String(repeating: "\n", count: 3000), chunk: 100_000)
        assertSame(p, "line feeds in one chunk")
        feed(both, text(0..<500, width: 100, tag: "before"), chunk: 100_000)
        feed(both, "\u{1B}[?1049h" + redraw(frames: 6) + text(0..<200, width: 100, tag: "alt"))
        assertSame(p, "inside the alternate screen")
        p.plain.setFrameSize(NSSize(width: 600, height: 500))
        p.governed.setFrameSize(NSSize(width: 600, height: 500))
        assertSame(p, "narrowed inside the alternate screen")
        feed(both, "\u{1B}[?1049l" + text(0..<2000, width: 100, tag: "after"), chunk: 1000)
        assertSame(p, "back on the normal screen")
    }

    func testNarrowingNeverCutsHistoryTheLimitWouldKeep() {
        let p = pair(limit: 100_000, size: NSSize(width: 1800, height: 500))
        let both = [p.plain, p.governed]
        feed(both, String((0..<6000).map { _ in String(repeating: "w", count: 200) + "\r\n" }.joined()))
        assertSame(p, "full width lines")
        p.plain.setFrameSize(NSSize(width: 260, height: 500))
        p.governed.setFrameSize(NSSize(width: 260, height: 500))
        assertSame(p, "rewrapped to a handful of columns")
        XCTAssertGreaterThan(snapshot(p.governed).lines.count, 6000)
    }

    func testSelectionSearchLinksAndScrollingAreUnchanged() {
        let p = pair(limit: 3000)
        let both = [p.plain, p.governed]
        feed(both, text(0..<900, width: 80, tag: "row") + "see \u{1B}]8;;https://example.com/a\u{07}the page\u{1B}]8;;\u{07} and https://example.org/path now\r\n"
             + text(0..<60, width: 80, tag: "tail"))
        p.plain.selectAll(); p.governed.selectAll()
        XCTAssertEqual(p.plain.getSelection(), p.governed.getSelection())
        XCTAssertGreaterThan(p.governed.getSelection()?.count ?? 0, 10_000)
        let boards = [NSPasteboard(name: NSPasteboard.Name("scrollback-test-\(UUID().uuidString)")),
                      NSPasteboard(name: NSPasteboard.Name("scrollback-test-\(UUID().uuidString)"))]
        p.plain.pasteboard = boards[0]; p.governed.pasteboard = boards[1]
        p.plain.copy(self); p.governed.copy(self)
        XCTAssertEqual(boards[0].string(forType: .string), boards[1].string(forType: .string))
        XCTAssertNotNil(boards[1].string(forType: .string))
        boards.forEach { $0.releaseGlobally() }
        XCTAssertEqual(p.plain.findNext("row 123"), p.governed.findNext("row 123"))
        XCTAssertEqual(p.plain.getSelection(), p.governed.getSelection())
        XCTAssertEqual(p.plain.getTerminal().getTopVisibleRow(), p.governed.getTerminal().getTopVisibleRow())
        p.plain.scrollUp(lines: 300); p.governed.scrollUp(lines: 300)
        XCTAssertEqual(p.plain.scrollPosition, p.governed.scrollPosition)
        XCTAssertEqual(p.plain.canScroll, p.governed.canScroll)
        p.plain.scrollDown(lines: 120); p.governed.scrollDown(lines: 120)
        XCTAssertEqual(p.plain.getTerminal().getTopVisibleRow(), p.governed.getTerminal().getTopVisibleRow())
        p.plain.scrollUp(lines: 100_000); p.governed.scrollUp(lines: 100_000)
        XCTAssertEqual(p.plain.getTerminal().getTopVisibleRow(), p.governed.getTerminal().getTopVisibleRow())
        let a = snapshot(p.plain), b = snapshot(p.governed)
        var linkRow: Int?
        for row in 0..<b.rows {
            for column in 0..<b.cols where p.plain.link(atColumn: column, row: row) != p.governed.link(atColumn: column, row: row) {
                XCTFail("link differs at \(column),\(row)")
            }
            if linkRow == nil, (0..<b.cols).contains(where: { p.governed.link(atColumn: $0, row: row) != nil }) { linkRow = row }
        }
        XCTAssertTrue(a.lines == b.lines)
        // The links are on screen only once scrolled back to them.
        p.plain.scroll(toPosition: 1); p.governed.scroll(toPosition: 1)
        XCTAssertEqual(p.plain.getTerminal().getTopVisibleRow(), p.governed.getTerminal().getTopVisibleRow())
    }

    func testClearingHistoryAndResettingBehaveAsBefore() {
        let p = pair(limit: 2000)
        let both = [p.plain, p.governed]
        feed(both, text(0..<1500, width: 100, tag: "x"))
        feed(both, "\u{1B}[2J\u{1B}[3J\u{1B}[H")
        assertSame(p, "after clearing the screen and history")
        feed(both, text(0..<2600, width: 100, tag: "y") + "\u{1B}c" + text(0..<30, width: 100, tag: "z"))
        assertSame(p, "after a full reset")
    }

    // MARK: Memory

    private func heapInUse() -> Int {
        var total = 0
        var zones: UnsafeMutablePointer<vm_address_t>?
        var count: UInt32 = 0
        malloc_get_all_zones(mach_task_self_, nil, &zones, &count)
        for i in 0..<Int(count) {
            guard let address = zones?[i], let zone = UnsafeMutablePointer<malloc_zone_t>(bitPattern: UInt(address)) else { continue }
            var stats = malloc_statistics_t()
            malloc_zone_statistics(zone, &stats)
            total += stats.size_in_use
        }
        return total
    }

    func testALaneThatHasPrintedLittleHoldsLittleWhateverItsLimit() {
        let start = heapInUse()
        let plain = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        plain.scrollback.isEnabled = false
        window.contentView?.addSubview(plain)
        plain.setScrollbackLimit(12_000)
        plain.setFrameSize(NSSize(width: 1500, height: 500))
        feed([plain], text(0..<300, width: 100, tag: "p"))
        let plainBytes = heapInUse() - start

        let mid = heapInUse()
        let governed = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        window.contentView?.addSubview(governed)
        governed.setScrollbackLimit(12_000)
        governed.setFrameSize(NSSize(width: 1500, height: 500))
        feed([governed], text(0..<300, width: 100, tag: "p"))
        let governedBytes = heapInUse() - mid

        let cols = governed.getTerminal().cols
        let line = cols * MemoryLayout<CharData>.stride
        XCTAssertGreaterThan(plainBytes, 12_000 * line, "SwiftTerm on its own holds a line for every slot of the limit")
        XCTAssertLessThan(governedBytes, 2_000 * line, "the governed lane holds about what it printed")
        XCTAssertLessThan(governedBytes * 8, plainBytes)
    }

    func testAnUnstartedLaneHoldsNoHistory() {
        let start = heapInUse()
        let views = (0..<20).map { _ in AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480)) }
        let each = (heapInUse() - start) / views.count
        XCTAssertEqual(views[0].getTerminal().options.scrollback, 0)
        XCTAssertLessThan(each, 400_000, "an unstarted lane's terminal holds its screen, not 500 lines")
    }

    func testTheCapacityFollowsTheLinesAndGivesBackWhatItDoesNotNeed() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        window.contentView?.addSubview(view)
        view.setScrollbackLimit(50_000)
        view.setFrameSize(NSSize(width: 1200, height: 500))
        XCTAssertLessThan(view.scrollback.capacity, 2_000)
        feed([view], String(repeating: "\n", count: 20_000), chunk: 100_000)
        XCTAssertGreaterThanOrEqual(view.scrollback.capacity, 20_000 - view.getTerminal().rows)
        XCTAssertLessThanOrEqual(view.scrollback.capacity, 50_000)
        view.setScrollbackLimit(500)
        XCTAssertLessThanOrEqual(view.scrollback.capacity, 500)
    }
}
