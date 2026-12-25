import XCTest
import AppKit
import SwiftTerm
@testable import SwiftTerm
import AgentsMateStatus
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
        p.governed.setLaneFont(NSFont.monospacedSystemFont(ofSize: 17, weight: .regular))
        p.plain.font = p.governed.font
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

    func testSelectionSearchLinksAndScrollingAreUnchanged() throws {
        let p = pair(limit: 3000)
        let both = [p.plain, p.governed]
        feed(both, text(0..<900, width: 80, tag: "row") + "see \u{1B}]8;;https://example.com/a\u{07}the page\u{1B}]8;;\u{07} and https://example.org/path now\r\n"
             + text(0..<60, width: 80, tag: "tail"))
        p.plain.selectAll(); p.governed.selectAll()
        XCTAssertEqual(p.plain.getSelection(), p.governed.getSelection())
        XCTAssertGreaterThan(p.governed.getSelection()?.count ?? 0, 10_000)
        try requirePasteboardServer()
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

    /// Lines SwiftTerm holds, and the slots of its line list that have a line in them. Right after a
    /// resize SwiftTerm has filled every slot up to the capacity with a blank line, so the slots
    /// are the memory in lines, and counting them gives the same answer on every machine.
    private func materialised(_ view: AgentTerminalView) -> (held: Int, slots: Int) {
        let buffer = view.getTerminal().normalBuffer
        return (buffer.lines.count, buffer.lines.getArray().reduce(0) { $0 + ($1 == nil ? 0 : 1) })
    }

    func testALaneThatHasPrintedLittleHoldsLittleWhateverItsLimit() {
        func lane(governed: Bool) -> AgentTerminalView {
            let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
            view.scrollback.isEnabled = governed
            window.contentView?.addSubview(view)
            view.setScrollbackLimit(12_000)
            view.setFrameSize(NSSize(width: 1500, height: 500))
            feed([view], text(0..<300, width: 100, tag: "p"))
            return view
        }
        let heapBefore = heapInUse()
        let plain = lane(governed: false)
        let heapPlain = heapInUse()
        let governed = lane(governed: true)
        let heapGoverned = heapInUse()
        let p = materialised(plain), g = materialised(governed)
        // Logged for the reader; nothing asserts on it, since other threads allocate too.
        print("heap: plain +\((heapPlain - heapBefore) / 1_000_000) MB, governed +\((heapGoverned - heapPlain) / 1_000_000) MB; lines held \(p.held) and \(g.held), slots filled \(p.slots) and \(g.slots)")
        XCTAssertEqual(p.held, g.held)
        XCTAssertGreaterThanOrEqual(p.slots, 12_000, "SwiftTerm on its own holds a line for every slot of the limit")
        XCTAssertLessThanOrEqual(g.slots, g.held + ScrollbackGovernor.headroom + 8, "the governed lane holds about what it printed")
        XCTAssertLessThan(g.slots * 8, p.slots)
        XCTAssertEqual(governed.scrollback.capacity, 12_000)
    }

    func testAnUnstartedLaneHoldsNoHistory() {
        let start = heapInUse()
        let views = (0..<20).map { _ in AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480)) }
        print("heap: 20 unstarted lanes +\((heapInUse() - start) / 1_000) KB")
        XCTAssertEqual(views[0].getTerminal().options.scrollback, 0)
        for view in views {
            let lines = materialised(view)
            XCTAssertLessThanOrEqual(lines.slots, view.getTerminal().rows + 8, "an unstarted lane's terminal holds its screen, not 500 lines")
            XCTAssertEqual(lines.held, view.getTerminal().rows)
        }
    }

    func testTheLimitIsAvailableToOutputAndRestoredAfterEveryResize() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        window.contentView?.addSubview(view)
        view.setScrollbackLimit(50_000)
        XCTAssertEqual(view.scrollback.capacity, 50_000)
        for width in [1200, 600, 1900, 700] {
            view.setFrameSize(NSSize(width: CGFloat(width), height: 500))
            XCTAssertEqual(view.scrollback.capacity, 50_000, "a resize leaves the limit in place")
        }
        feed([view], String(repeating: "\n", count: 20_000), chunk: 100_000)
        XCTAssertEqual(view.scrollback.capacity, 50_000)
        view.setScrollbackLimit(500)
        XCTAssertEqual(view.scrollback.capacity, 500)
        XCTAssertLessThanOrEqual(snapshot(view).lines.count, 500 + view.getTerminal().rows)
    }

    // MARK: Peak memory

    private final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func note(_ v: Int) { lock.lock(); value = max(value, v); lock.unlock() }
        var highest: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private nonisolated static func footprintNow() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Int(info.phys_footprint)
    }

    private nonisolated static func startSampler(_ peak: Peak) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now(), repeating: .milliseconds(1))
        timer.setEventHandler { peak.note(footprintNow()) }
        timer.resume()
        return timer
    }

    /// How far the process footprint rose above where it began while `body` ran.
    private func rise(during body: () -> Void) -> Int {
        let peak = Peak()
        let base = Self.footprintNow()
        peak.note(base)
        let timer = Self.startSampler(peak)
        body()
        timer.cancel()
        peak.note(Self.footprintNow())
        return peak.highest - base
    }

    private struct CatBackend: LaneBackend {
        var id = "x"
        var displayName = "X"
        var keepsRunningWhenDetached: Bool { true }
        var canStop: Bool { false }
        func launch(for lane: AgentLane, shell: String) -> TerminalLaunch { TerminalLaunch(executable: "/bin/cat", arguments: [], directory: "/tmp") }
        func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
        func discoverSessions() async -> [DiscoveredSession] { [] }
    }

    private var configuration: AgentLaneStore.Configuration {
        var configuration = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                         sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                         displayedExportFile: nil)
        configuration.scrollback = 50_000
        return configuration
    }

    func testStartingAndRestartingALaneNeverAllocatesAnythingNearTheLimit() {
        // At about 200 columns a lane at this limit would take about 250 MB on its own.
        let lane = NSFont(name: "Menlo", size: 14) ?? font
        let session = AgentLaneSession(lane: AgentLane(id: "start", title: "S", backendID: "x"), backend: CatBackend())
        defer { session.detach() }
        window.contentView?.addSubview(session.view)
        let first = rise {
            session.start(configuration: configuration, font: lane)
            session.view.setFrameSize(NSSize(width: 1600, height: 780))
        }
        var lines = materialised(session.view)
        print("footprint: first start and layout rose \(first / 1_000_000) MB; \(lines.held) lines held, \(lines.slots) slots filled")
        XCTAssertLessThanOrEqual(lines.slots, lines.held + ScrollbackGovernor.headroom + 8, "first start and layout")
        XCTAssertEqual(session.view.scrollback.capacity, 50_000)
        feed([session.view], text(0..<4000, width: 100, tag: "run"))
        session.detach()
        // A restart builds a new view in SwiftTerm's own font, then sets the lane's.
        window.contentView?.subviews.forEach { $0.removeFromSuperview() }
        let second = rise {
            session.start(configuration: configuration, font: lane)
            window.contentView?.addSubview(session.view)
            session.view.setFrameSize(NSSize(width: 1600, height: 780))
        }
        lines = materialised(session.view)
        print("footprint: restart rose \(second / 1_000_000) MB; \(lines.held) lines held, \(lines.slots) slots filled")
        XCTAssertLessThanOrEqual(lines.slots, lines.held + ScrollbackGovernor.headroom + 8, "restart")
        XCTAssertEqual(session.view.scrollback.capacity, 50_000)
    }

    /// A font change and a drag are run in the steps the view runs them in, with a look at the line
    /// list between SwiftTerm's resize and the hand-back, which is where the most memory is held.
    func testAFontChangeToAnotherTypefaceNeverAllocatesAnythingNearTheLimit() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        window.contentView?.addSubview(view)
        view.setScrollbackLimit(50_000)
        view.setFrameSize(NSSize(width: 1600, height: 700))
        feed([view], text(0..<3000, width: 100, tag: "f"))
        let terminal = view.getTerminal()
        for next in [NSFont(name: "Menlo", size: 18) ?? NSFont.monospacedSystemFont(ofSize: 18, weight: .bold),
                     NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)] {
            let held = materialised(view).held
            view.scrollback.willChangeFont(from: view.font, to: next, terminal: terminal)
            let cut = view.scrollback.capacity
            XCTAssertLessThan(cut, 50_000 / 2, "room made for a font change with \(held) lines in use is well under the limit")
            XCTAssertLessThanOrEqual(cut, held * 4 + terminal.rows * 4 + 1_200, "and a few times the lines in use at most")
            XCTAssertGreaterThanOrEqual(cut, held - terminal.rows, "and never below the lines held")
            view.font = next
            let peak = materialised(view)
            XCTAssertLessThanOrEqual(peak.slots, cut + terminal.rows + 8, "SwiftTerm filled no more than the cut capacity")
            view.scrollback.didResize(terminal)
            let after = materialised(view)
            XCTAssertLessThanOrEqual(after.slots, after.held + ScrollbackGovernor.headroom + 8, "blank lines handed back")
            XCTAssertEqual(view.scrollback.capacity, 50_000)
        }
    }

    func testADragNeverAllocatesAnythingNearTheLimitEither() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        window.contentView?.addSubview(view)
        view.setScrollbackLimit(50_000)
        view.setFrameSize(NSSize(width: 1600, height: 700))
        feed([view], text(0..<3000, width: 100, tag: "d"))
        let terminal = view.getTerminal()
        for width in [1200, 700, 1500] {
            let held = materialised(view).held
            let size = NSSize(width: CGFloat(width), height: 700)
            view.scrollback.willResize(from: view.frame.size, to: size, terminal: terminal)
            let cut = view.scrollback.capacity
            XCTAssertLessThan(cut, 50_000 / 4, "room made for a drag to \(width) with \(held) lines in use")
            XCTAssertGreaterThanOrEqual(cut, held - terminal.rows)
            view.scrollback.isEnabled = false
            view.setFrameSize(size)
            view.scrollback.isEnabled = true
            XCTAssertLessThanOrEqual(materialised(view).slots, cut + terminal.rows + 8, "SwiftTerm filled no more than the cut capacity")
            view.scrollback.didResize(terminal)
            let after = materialised(view)
            XCTAssertLessThanOrEqual(after.slots, after.held + ScrollbackGovernor.headroom + 8)
            XCTAssertEqual(view.scrollback.capacity, 50_000)
        }
    }

    // MARK: What the review asked about

    func testResizingWhileScrolledBackKeepsThePlace() {
        let p = pair(limit: 3000)
        let both = [p.plain, p.governed]
        feed(both, text(0..<1200, width: 90, tag: "s"))
        p.plain.scrollUp(lines: 400); p.governed.scrollUp(lines: 400)
        assertSame(p, "scrolled back")
        for width in [1400, 500, 900] {
            p.plain.setFrameSize(NSSize(width: CGFloat(width), height: 500))
            p.governed.setFrameSize(NSSize(width: CGFloat(width), height: 500))
            assertSame(p, "resized to \(width) while scrolled back")
        }
        XCTAssertGreaterThan(p.governed.getTerminal().getTopVisibleRow(), 0)
    }

    func testScrollRegionsReverseIndexInsertDeleteAndRepeatLeaveTheSameLines() {
        let p = pair(limit: 2500, size: NSSize(width: 900, height: 900))
        let both = [p.plain, p.governed]
        let rows = p.governed.getTerminal().rows
        XCTAssertGreaterThan(rows, 40)
        feed(both, text(0..<300, width: 100, tag: "base"))
        feed(both, "\u{1B}[5;20r" + String(repeating: "region line\r\n", count: 120) + "\u{1B}[r")
        assertSame(p, "linefeeds inside a scroll region")
        feed(both, "\u{1B}[1;1H" + String(repeating: "\u{1B}M", count: 300) + "top\r\n")
        assertSame(p, "reverse index at the top")
        feed(both, "\u{1B}[3;1H" + String(repeating: "\u{1B}[7L\u{1B}[4M", count: 300))
        assertSame(p, "insert and delete line")
        // Many repeats in one chunk: each is a few bytes and can fill two screens.
        feed(both, String(repeating: "a\u{1B}[99999b\r\n", count: 120), chunk: 100_000)
        assertSame(p, "repeat flood, one chunk")
        feed(both, String(repeating: "a\u{1B}[99999b", count: 120), chunk: 7)
        assertSame(p, "repeat flood, seven bytes at a time")
        feed(both, "\u{1B}[?3h" + text(0..<300, width: 150, tag: "wide") + "\u{1B}[?3l" + text(0..<300, width: 150, tag: "back"))
        assertSame(p, "132 and 80 column modes")
    }

    func testRepeatsOnATallScreenLeaveTheSameLines() {
        // A repeat adds up to two screens of lines from a few bytes, which is more than the
        // resize headroom once the screen is over 256 rows. Output does not rely on any bound
        // of its own: the whole limit is open to it.
        let p = pair(limit: 5000, size: NSSize(width: 900, height: 4200))
        XCTAssertGreaterThan(p.governed.getTerminal().rows, ScrollbackGovernor.headroom / 2)
        XCTAssertEqual(p.governed.scrollback.capacity, 5000)
        feed([p.plain, p.governed], "x" + String(repeating: "\u{1B}[99999b", count: 3), chunk: 100)
        assertSame(p, "repeats on a tall screen")
        feed([p.plain, p.governed], String(repeating: "y\u{1B}[99999b", count: 60), chunk: 100_000)
        assertSame(p, "many repeats in one chunk on a tall screen")
    }

    func testAFontChangeFromAnotherTypefaceAndAtStartUpLeaveTheSameLines() {
        let p = pair(limit: 3000)
        let both = [p.plain, p.governed]
        feed(both, text(0..<1500, width: 140, tag: "t"))
        let menlo = NSFont(name: "Menlo", size: 16) ?? NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        p.governed.setLaneFont(menlo)
        p.plain.font = p.governed.font
        assertSame(p, "larger Menlo")
        let small = NSFont.monospacedSystemFont(ofSize: 8, weight: .regular)
        p.governed.setLaneFont(small)
        p.plain.font = p.governed.font
        assertSame(p, "small text")
        feed(both, text(0..<400, width: 140, tag: "u"))
        assertSame(p, "output after")
        // At start-up the view has SwiftTerm's font and the lane's is set before any limit.
        let a = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        a.scrollback.isEnabled = false
        let b = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        for view in [a, b] { window.contentView?.addSubview(view) }
        b.setLaneFont(menlo)
        a.font = b.font
        a.setScrollbackLimit(3000); b.setScrollbackLimit(3000)
        feed([a, b], text(0..<2000, width: 100, tag: "v"))
        assertSame((a, b), "start-up with another typeface")
    }

    func testLoweringTheLimitWhileInUseKeepsTheNewestLines() {
        let p = pair(limit: 4000)
        let both = [p.plain, p.governed]
        feed(both, text(0..<3000, width: 100, tag: "l"))
        p.plain.setScrollbackLimit(700); p.governed.setScrollbackLimit(700)
        assertSame(p, "limit lowered")
        feed(both, text(0..<1000, width: 100, tag: "m"))
        assertSame(p, "output after")
        p.plain.setScrollbackLimit(2000); p.governed.setScrollbackLimit(2000)
        feed(both, text(0..<3000, width: 100, tag: "n"))
        assertSame(p, "limit raised again")
    }

    func testAnyChunkSizeOnAFullLaneLeavesTheSameLines() {
        for chunk in [1, 7, 4096, 65_536, 1_000_000] {
            let p = pair(limit: 1200)
            let both = [p.plain, p.governed]
            let body = text(0..<2600, width: 100, tag: "c\(chunk)")
            if chunk == 1 { feed(both, String(body.prefix(60_000)), chunk: 1) } else { feed(both, body, chunk: chunk) }
            assertSame(p, "chunks of \(chunk) bytes")
            p.plain.setFrameSize(NSSize(width: 450, height: 500)); p.governed.setFrameSize(NSSize(width: 450, height: 500))
            assertSame(p, "full lane narrowed, chunks of \(chunk)")
            p.plain.setFrameSize(NSSize(width: 1500, height: 500)); p.governed.setFrameSize(NSSize(width: 1500, height: 500))
            assertSame(p, "full lane widened, chunks of \(chunk)")
            p.plain.removeFromSuperview(); p.governed.removeFromSuperview()
        }
    }

    func testARestartOnAFullLaneStartsEmptyAndTakesTheLimit() {
        let session = AgentLaneSession(lane: AgentLane(id: "full", title: "F", backendID: "x"), backend: CatBackend())
        defer { session.detach() }
        var small = configuration
        small.scrollback = 800
        window.contentView?.addSubview(session.view)
        session.start(configuration: small, font: font)
        session.view.setFrameSize(NSSize(width: 1200, height: 500))
        feed([session.view], text(0..<3000, width: 100, tag: "old"))
        XCTAssertGreaterThanOrEqual(snapshot(session.view).lines.count, 800)
        session.detach()
        session.view.removeFromSuperview()
        session.start(configuration: small, font: font)
        window.contentView?.addSubview(session.view)
        session.view.setFrameSize(NSSize(width: 1200, height: 500))
        XCTAssertLessThan(snapshot(session.view).lines.count, 100, "the new terminal is empty")
        feed([session.view], text(0..<3000, width: 100, tag: "new"))
        XCTAssertLessThanOrEqual(snapshot(session.view).lines.count, 800 + session.view.getTerminal().rows)
        XCTAssertEqual(session.view.scrollback.capacity, 800)
    }

    // MARK: Randomised comparison

    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func randomOutput(_ rng: inout SplitMix64, serial: Int) -> String {
        var s = ""
        for _ in 0..<Int.random(in: 1...6, using: &rng) {
            switch Int.random(in: 0..<200, using: &rng) {
            case 0..<90:
                for _ in 0..<Int.random(in: 20...200, using: &rng) {
                    let width = Int.random(in: 0...230, using: &rng)
                    s += "\u{1B}[3\(Int.random(in: 0...7, using: &rng))m\(serial) " + String(repeating: "abcdefghij", count: width / 10 + 1).prefix(width) + "\u{1B}[0m\r\n"
                }
            case 90..<110: s += String(repeating: "\n", count: Int.random(in: 1...400, using: &rng))
            case 110..<120: s += "x\u{1B}[\(Int.random(in: 1...99999, using: &rng))b\r\n"
            case 120..<128: s += "\u{1B}[?1049h"
            case 128..<136: s += "\u{1B}[?1049l"
            case 136..<144: s += "\u{1B}[\(Int.random(in: 1...10, using: &rng));\(Int.random(in: 11...30, using: &rng))r" + String(repeating: "r\r\n", count: Int.random(in: 1...60, using: &rng)) + "\u{1B}[r"
            case 144..<152: s += String(repeating: "\u{1B}M", count: Int.random(in: 1...40, using: &rng)) + "\u{1B}[\(Int.random(in: 1...9, using: &rng))L\u{1B}[\(Int.random(in: 1...9, using: &rng))M"
            case 152..<170: s += "日本語の行\t\t複数\r\n" + String(repeating: "wide 絵文字 \u{1F600}\r\n", count: Int.random(in: 1...40, using: &rng))
            case 170: s += "\u{1B}[2J\u{1B}[H"
            case 171: s += "\u{1B}[3J"
            default: s += "\u{1B}[\(Int.random(in: 1...20, using: &rng));\(Int.random(in: 1...60, using: &rng))H" + "cursor\r\n"
            }
        }
        return s
    }

    private func text(of view: AgentTerminalView, _ kind: Terminal.BufferKind) -> Data { view.getTerminal().getBufferAsData(kind: kind) }

    func testRandomResizesFontChangesScreenSwitchesAndOutputLeaveTheSameLines() {
        randomComparison(limit: 500, steps: 100, wideHistory: false)
    }

    /// The limit is far above the headroom, so a resize cuts the capacity well below it, and the
    /// run takes the lane through a third of the limit, all of it, and the list wrapping.
    func testRandomRunWhereTheCapacityIsCutBelowTheLimitLeavesTheSameLines() {
        randomComparison(limit: 4000, steps: 130, wideHistory: true)
    }

    private func randomComparison(limit: Int, steps: Int, wideHistory: Bool) {
        var rng = SplitMix64(state: UInt64(ProcessInfo.processInfo.environment["SCROLLBACK_SEED"] ?? "") ?? 20_261_128)
        let p = pair(limit: limit, size: NSSize(width: 800, height: 420))
        let both = [p.plain, p.governed]
        let faces: [(String?, CGFloat)] = [(nil, 12), (nil, 9), ("Menlo", 14), ("Courier", 11), (nil, 16), ("Menlo", 8)]
        var mostLines = 0, wrapped = false, altSteps = 0, bytes = 0
        var columnChangesInBand = 0, columnChangesWhenFull = 0
        let cutsAtStart = p.governed.scrollback.cuts
        for step in 0..<steps {
            let heldBefore = p.governed.getTerminal().normalBuffer.lines.count
            let colsBefore = p.governed.getTerminal().cols
            // Until the history is a third of the limit, mostly output; after, anything.
            var what = Int.random(in: 0..<10, using: &rng)
            if wideHistory, heldBefore < limit / 3, what < 4, Int.random(in: 0..<5, using: &rng) != 0 { what = 9 }
            var label = "step \(step)"
            switch what {
            case 0, 1:
                let size = NSSize(width: CGFloat(Int.random(in: 260...1300, using: &rng)), height: CGFloat(Int.random(in: 260...800, using: &rng)))
                label += " resize \(Int(size.width))x\(Int(size.height))"
                p.plain.setFrameSize(size); p.governed.setFrameSize(size)
            case 2:
                let (name, size) = faces[Int.random(in: 0..<faces.count, using: &rng)]
                let f = name.flatMap { NSFont(name: $0, size: size) } ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                label += " font \(f.fontName) \(size)"
                let current = p.governed.font
                p.governed.setLaneFont(f)
                // A font that is already in use is not set again, so the plain view is not either.
                if !p.governed.font.isEqual(current) { p.plain.font = p.governed.font }
            case 3:
                let w = p.governed.frame.width + CGFloat(Int.random(in: -3...3, using: &rng))
                label += " nudge"
                p.plain.setFrameSize(NSSize(width: w, height: p.plain.frame.height)); p.governed.setFrameSize(NSSize(width: w, height: p.governed.frame.height))
            default:
                let out = randomOutput(&rng, serial: step)
                let chunk = [1, 7, 64, 1000, 4096, 100_000][Int.random(in: 0..<6, using: &rng)]
                label += " output \(out.utf8.count) B in \(chunk)"
                bytes += out.utf8.count
                feed(both, out, chunk: chunk)
            }
            let a = p.plain.getTerminal(), b = p.governed.getTerminal()
            if what <= 3, b.cols != colsBefore {
                if heldBefore >= limit / 3 { columnChangesInBand += 1 }
                if heldBefore >= limit { columnChangesWhenFull += 1 }
            }
            mostLines = max(mostLines, b.normalBuffer.lines.count)
            wrapped = wrapped || b.normalBuffer.linesTop > 0
            if b.isCurrentBufferAlternate { altSteps += 1 }
            XCTAssertEqual(a.normalBuffer.lines.count, b.normalBuffer.lines.count, "\(label): normal lines held")
            XCTAssertEqual([a.cols, a.rows, a.normalBuffer.yDisp, a.normalBuffer.x, a.normalBuffer.y],
                           [b.cols, b.rows, b.normalBuffer.yDisp, b.normalBuffer.x, b.normalBuffer.y], "\(label): size and cursor")
            XCTAssertEqual(a.isCurrentBufferAlternate, b.isCurrentBufferAlternate, "\(label): screen")
            XCTAssertTrue(text(of: p.plain, .normal) == text(of: p.governed, .normal), "\(label): normal text differs")
            XCTAssertTrue(text(of: p.plain, .active) == text(of: p.governed, .active), "\(label): visible text differs")
            if step % (wideHistory ? 40 : 10) == (wideHistory ? 39 : 9) { assertSame(p, label) }
            if (testRun?.failureCount ?? 0) > 0 { print("random run stopped at \(label)"); break }
        }
        assertSame(p, "end of the random run")
        let cuts = p.governed.scrollback.cuts - cutsAtStart
        print("random run (limit \(limit)): \(bytes) bytes, most lines held \(mostLines), wrapped \(wrapped), alternate-screen steps \(altSteps), capacity cut below the limit \(cuts) times, column changes with a third of the limit held \(columnChangesInBand), with it full \(columnChangesWhenFull)")
        XCTAssertGreaterThanOrEqual(mostLines, limit, "the run fills the history")
        XCTAssertTrue(wrapped, "the circular list wraps during the run")
        XCTAssertGreaterThan(altSteps, 10)
        if wideHistory {
            XCTAssertGreaterThan(cuts, 0, "the path that cuts the capacity below the limit ran")
            XCTAssertGreaterThanOrEqual(cuts, 3)
            XCTAssertGreaterThanOrEqual(columnChangesInBand, 5, "columns changed while the lane held a third of its limit or more")
            XCTAssertGreaterThanOrEqual(columnChangesWhenFull, 1)
        }
    }

    // MARK: Full lanes, wrapped lists, tall changes, memory handed back

    func testAFullLaneThatHasWrappedItsListNarrowsAndWidensLikePlainSwiftTerm() {
        let p = pair(limit: 1500)
        let both = [p.plain, p.governed]
        feed(both, text(0..<4000, width: 160, tag: "full"))
        XCTAssertGreaterThan(p.governed.getTerminal().normalBuffer.linesTop, 0, "the circular list has wrapped")
        assertSame(p, "full lane")
        for width in [380, 1500, 700, 1400] {
            p.plain.setFrameSize(NSSize(width: CGFloat(width), height: 500)); p.governed.setFrameSize(NSSize(width: CGFloat(width), height: 500))
            assertSame(p, "full lane at \(width)")
        }
        feed(both, text(0..<500, width: 160, tag: "more"))
        assertSame(p, "output after")
    }

    func testARowCountChangeWhileTheAlternateScreenIsUp() {
        let p = pair(limit: 3000)
        let both = [p.plain, p.governed]
        feed(both, text(0..<900, width: 130, tag: "n") + "\u{1B}[?1049h" + text(0..<80, width: 80, tag: "alt"))
        for height in [900, 300, 700, 480] {
            p.plain.setFrameSize(NSSize(width: 900, height: CGFloat(height))); p.governed.setFrameSize(NSSize(width: 900, height: CGFloat(height)))
            assertSame(p, "alternate screen, height \(height)")
        }
        p.plain.setFrameSize(NSSize(width: 400, height: 500)); p.governed.setFrameSize(NSSize(width: 400, height: 500))
        assertSame(p, "alternate screen, narrowed")
        feed(both, "\u{1B}[?1049l")
        assertSame(p, "back on the normal screen")
    }

    func testBlankLinesAreHandedBackAfterAResizeOnALaneHoldingOverHalfItsLimit() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        window.contentView?.addSubview(view)
        view.setScrollbackLimit(12_000)
        view.setFrameSize(NSSize(width: 800, height: 480))
        feed([view], text(0..<5000, width: 60, tag: "q"))
        let used = materialised(view).held
        XCTAssertGreaterThan(used, 6100, "over half of the limit is in use, so a rewrap of two or more reaches the limit")
        XCTAssertLessThan(used, 11_000)
        for step in 0..<3 {
            let before = view.getTerminal().cols
            view.setFrameSize(NSSize(width: view.frame.width - 9, height: 480))
            XCTAssertNotEqual(before, view.getTerminal().cols, "the drag changes the columns")
            let now = materialised(view)
            XCTAssertLessThanOrEqual(now.slots, now.held + ScrollbackGovernor.headroom + 8, "drag \(step): blank lines are handed back, \(now.slots) slots for \(now.held) lines")
            XCTAssertEqual(view.scrollback.capacity, 12_000)
        }
        let before = view.getTerminal().cols
        view.setLaneFont(NSFont.monospacedSystemFont(ofSize: 15, weight: .regular))
        XCTAssertNotEqual(before, view.getTerminal().cols)
        let now = materialised(view)
        XCTAssertLessThanOrEqual(now.slots, now.held + ScrollbackGovernor.headroom + 8, "font change: \(now.slots) slots for \(now.held) lines")
    }

    func testAResizeThatLeavesTheColumnsAndRowsAloneRebuildsNothing() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        window.contentView?.addSubview(view)
        view.setScrollbackLimit(5000)
        view.setFrameSize(NSSize(width: 900, height: 500))
        feed([view], text(0..<300, width: 100, tag: "z"))
        let cols = view.getTerminal().cols, rows = view.getTerminal().rows
        let before = view.scrollback.rebuilds
        let optimal = view.getOptimalFrameSize()
        view.setFrameSize(NSSize(width: optimal.width + 3, height: optimal.height + 3))
        view.setFrameSize(NSSize(width: optimal.width + 4, height: optimal.height + 4))
        view.setFrameSize(NSSize(width: optimal.width + 4, height: optimal.height + 4))
        XCTAssertEqual([cols, rows], [view.getTerminal().cols, view.getTerminal().rows])
        XCTAssertEqual(view.scrollback.rebuilds, before, "no cut and restore when the grid is the same")
    }
}
