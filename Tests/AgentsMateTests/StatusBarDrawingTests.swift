import AppKit
import SwiftTerm
import XCTest
@testable import AgentsMate

/// A window that is never shown and only reports a display scale.
@MainActor
final class ScaledWindow: NSWindow {
    var scale: CGFloat
    override var backingScaleFactor: CGFloat { scale }

    init(scale: CGFloat) {
        self.scale = scale
        super.init(contentRect: NSRect(x: 0, y: 0, width: 700, height: 300),
                   styleMask: [.borderless], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        contentView = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
    }
}

/// Counts the resizes a terminal reports, then passes them on.
final class ResizeCounter: TerminalViewDelegate, @unchecked Sendable {
    private let inner: TerminalViewDelegate?
    private(set) var resizes = 0

    init(wrapping inner: TerminalViewDelegate?) { self.inner = inner }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        resizes += 1
        inner?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) { inner?.setTerminalTitle(source: source, title: title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        inner?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) { inner?.send(source: source, data: data) }
    func scrolled(source: TerminalView, position: Double) { inner?.scrolled(source: source, position: position) }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { inner?.rangeChanged(source: source, startY: startY, endY: endY) }
    func clipboardCopy(source: TerminalView, content: Data) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
}

private var fractional: NSFont { .monospacedSystemFont(ofSize: 15, weight: .regular) }
private var mono13: NSFont { .monospacedSystemFont(ofSize: 13, weight: .regular) }

private func width(_ font: NSFont) -> CGFloat { CellWidthSnap.cellWidth(of: font) }

/// A font's request is within the limit when the cell is wider or narrower
/// than a whole pixel count by no more than the limit allows.
private func wholePixels(_ font: NSFont, scale: CGFloat) -> Bool {
    let pixels = width(font) * scale
    return abs(pixels - pixels.rounded()) <= 0.002
}

/// The rule: a whole number of pixels, or the original font where the closest
/// whole width is more than 4% away.
@MainActor
final class CellWidthSnapTests: XCTestCase {
    private let sizes: [CGFloat] = [8, 9.5, 11, 12, 13, 13.37, 14, 18, 24, 36]
    private let scales: [CGFloat] = [1, 1.5, 2]

    /// The rule: the requested font, or one within 4% whose cell is a whole
    /// number of pixels with every edge exact.
    private func check(_ font: NSFont, scale: CGFloat, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let before = font.pointSize
        let result = CellWidthSnap.snapped(font, scale: scale)
        XCTAssertEqual(font.pointSize, before, "the requested font is not changed: \(label)", file: file, line: line)
        if !result.isEqual(font) {
            let measured = width(result)
            XCTAssertTrue(CellWidthSnap.edgesAreExact(width: measured, scale: scale, pixels: (measured * scale).rounded()),
                          "exact edges: \(label): \(measured * scale)", file: file, line: line)
            XCTAssertLessThanOrEqual(abs(result.pointSize / before - 1), 0.04 + 1e-9, "within 4%: \(label)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(result.pointSize, 1, label, file: file, line: line)
        }
        XCTAssertTrue(CellWidthSnap.snapped(font, scale: scale).isEqual(result), "same every time: \(label)", file: file, line: line)
    }

    func testSystemMonospacedFontAtSeveralSizesAndScales() {
        for size in sizes {
            for scale in scales {
                check(.monospacedSystemFont(ofSize: size, weight: .regular), scale: scale, "system \(size) at \(scale)")
                check(.monospacedSystemFont(ofSize: size, weight: .bold), scale: scale, "system bold \(size) at \(scale)")
            }
        }
    }

    func testEverySizeFromEightToThirtySixIsKeptOrMadeExact() {
        var kept = 0, snapped = 0
        var size: CGFloat = 8
        while size <= 36 {
            for scale: CGFloat in [1, 2] {
                let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                check(font, scale: scale, "system \(size) at \(scale)")
                if CellWidthSnap.snapped(font, scale: scale).isEqual(font) { kept += 1 } else { snapped += 1 }
            }
            size += 0.5
        }
        XCTAssertGreaterThan(snapped, kept, "most sizes can be made exact: \(snapped) adjusted, \(kept) kept")
    }

    /// The lane text is 14 pt by default and one point larger for some users.
    func testFourteenAndFifteenPointsGetExactCellsAtScaleTwo() {
        for size: CGFloat in [14, 15] {
            let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            let result = CellWidthSnap.snapped(font, scale: 2)
            let measured = width(result)
            print("MEASURED system \(size) pt at scale 2: advance \(width(font)) -> \(result.pointSize) pt, \(measured) pt, \(measured * 2) px")
            XCTAssertFalse(result.isEqual(font), "\(size) pt is adjusted")
            XCTAssertTrue(CellWidthSnap.edgesAreExact(width: measured, scale: 2, pixels: (measured * 2).rounded()), "\(size) pt has exact edges")
            XCTAssertLessThanOrEqual(abs(result.pointSize / size - 1), 0.04)
        }
    }

    /// Fractional sizes, as app scaling can give. Which of them are adjusted is
    /// reported, not expected: it depends on the font's measurements.
    func testEveryQuarterPointFromThirteenToSixteenIsKeptOrMadeExact() {
        for scale: CGFloat in [1, 2] {
            var fixed: [String] = [], kept: [String] = []
            var size: CGFloat = 13
            while size <= 16 {
                let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                check(font, scale: scale, "system \(size) at \(scale)")
                (CellWidthSnap.snapped(font, scale: scale).isEqual(font) ? { kept.append("\(size)") } : { fixed.append("\(size)") })()
                size += 0.25
            }
            print("MEASURED scale \(scale): adjusted \(fixed.joined(separator: " ")); kept \(kept.joined(separator: " "))")
        }
    }

    func testTheDefaultSizeIsAdjustedAtBothScales() {
        for scale: CGFloat in [1, 2] {
            let result = CellWidthSnap.snapped(mono13, scale: scale)
            XCTAssertFalse(result.isEqual(mono13), "13 pt at \(scale): \(width(mono13) * scale) px")
            XCTAssertTrue(wholePixels(result, scale: scale))
        }
    }

    func testMenloAndAProportionalFont() throws {
        for name in ["Menlo", "Helvetica"] {
            for size in sizes {
                for scale in scales {
                    let font = try XCTUnwrap(NSFont(name: name, size: size))
                    check(font, scale: scale, "\(name) \(size) at \(scale)")
                }
            }
        }
    }

    func testTheLimitAndTheFallback() {
        // A cell narrower than one pixel, or more than 4% from a whole width.
        let one = NSFont.monospacedSystemFont(ofSize: 1, weight: .regular)
        XCTAssertTrue(CellWidthSnap.snapped(one, scale: 1).isEqual(one))
        let big = NSFont(name: "Menlo", size: 6.2)!
        let pixels = width(big)
        XCTAssertGreaterThan(abs(pixels.rounded() - pixels) / pixels, 0.04, "the case is past the limit")
        XCTAssertTrue(CellWidthSnap.snapped(big, scale: 1).isEqual(big))
    }

    func testBadSizesScalesAndMeasurementsKeepTheFont() {
        let font = mono13
        for scale: CGFloat in [0, -1, .nan, .infinity, 0.1, 100] {
            XCTAssertTrue(CellWidthSnap.snapped(font, scale: scale).isEqual(font), "scale \(scale)")
        }
        let tiny = NSFont.monospacedSystemFont(ofSize: 0.5, weight: .regular)
        XCTAssertTrue(CellWidthSnap.snapped(tiny, scale: 2).isEqual(tiny))
        for measure: (NSFont) -> CGFloat in [{ _ in 0 }, { _ in .nan }, { _ in -3 }, { _ in .infinity }, { _ in 7.83 }] {
            XCTAssertTrue(CellWidthSnap.snapped(font, scale: 1, measure: measure).isEqual(font))
        }
    }

    func testTheSameRequestAlwaysGivesTheSameFontWhateverCameBefore() {
        let font = NSFont(name: "Menlo", size: 12.5)!
        let first = CellWidthSnap.snapped(font, scale: 2)
        _ = CellWidthSnap.snapped(font, scale: 1)
        _ = CellWidthSnap.snapped(font, scale: 1.5)
        XCTAssertTrue(CellWidthSnap.snapped(font, scale: 2).isEqual(first))
    }
}

/// The real `setLaneFont` route, and when it may change a running terminal.
@MainActor
final class LaneFontRouteTests: XCTestCase {
    private var windows: [ScaledWindow] = []

    override func tearDown() {
        windows.forEach { $0.close() }
        windows = []
        super.tearDown()
    }

    private func window(_ scale: CGFloat) -> ScaledWindow {
        let window = ScaledWindow(scale: scale)
        windows.append(window)
        return window
    }

    private func makeView(in window: ScaledWindow?) -> AgentTerminalView {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        window?.contentView?.addSubview(view)
        return view
    }

    func testTheViewDrawsAWholePixelCellAndKeepsTheRequestedSize() {
        let sizes: [CGFloat] = [8, 11, 13, 13.4, 16, 36]
        for scale: CGFloat in [1, 2] {
            for size in sizes {
                let requested = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                let view = makeView(in: window(scale))
                view.setLaneFont(requested)
                XCTAssertEqual(requested.pointSize, size)
                let expected = CellWidthSnap.snapped(requested, scale: scale)
                XCTAssertTrue(view.font.isEqual(expected), "\(size) at \(scale)")
                XCTAssertFalse(view.antiAliasCustomBlockGlyphs, "block characters keep SwiftTerm's pixel alignment")
                XCTAssertLessThanOrEqual(abs(view.font.pointSize / size - 1), 0.04 + 1e-9)
            }
        }
    }

    func testAScaleIsTakenFromTheWindowThenTheReplacedViewThenTheFallback() {
        let saved = AgentTerminalView.fallbackScale
        defer { AgentTerminalView.fallbackScale = saved }
        AgentTerminalView.fallbackScale = { 1 }
        let requested = fractional
        let at1 = CellWidthSnap.snapped(requested, scale: 1), at2 = CellWidthSnap.snapped(requested, scale: 2)
        XCTAssertFalse(at1.isEqual(at2))

        let bare = makeView(in: nil)
        bare.setLaneFont(requested)
        XCTAssertTrue(bare.font.isEqual(at1), "no window, no hint: the fallback")

        let hinted = makeView(in: nil)
        hinted.scaleHint = 2
        hinted.setLaneFont(requested)
        XCTAssertTrue(hinted.font.isEqual(at2), "no window: the replaced view's scale")

        let inWindow = makeView(in: nil)
        inWindow.scaleHint = 1
        window(2).contentView!.addSubview(inWindow)
        XCTAssertEqual(inWindow.fontScale, 2, "a window beats the hint")
        inWindow.setLaneFont(requested)
        XCTAssertTrue(inWindow.font.isEqual(at2), "a window beats the hint")
        XCTAssertNil(inWindow.scaleHint, "the hint is dropped once the view has a window")

        for invalid: CGFloat in [0, -2, .nan, .infinity, 0.1, 50] {
            let view = makeView(in: nil)
            view.scaleHint = invalid
            XCTAssertEqual(view.fontScale, 1, "an unusable hint \(invalid) is passed over")
        }
        AgentTerminalView.fallbackScale = { .nan }
        let none = makeView(in: nil)
        XCTAssertEqual(none.fontScale, 1, "with nothing usable the scale is 1")
        none.scaleHint = 2
        XCTAssertEqual(none.fontScale, 2)
    }

    func testAFontThatIsAlreadySetIsNotSetAgain() {
        let view = makeView(in: window(2))
        view.setLaneFont(mono13)
        let counter = ResizeCounter(wrapping: view.terminalDelegate)
        view.terminalDelegate = counter
        view.feed(text: "\u{1B}[?1h")
        XCTAssertTrue(view.getTerminal().applicationCursor)
        view.setLaneFont(mono13)
        view.setLaneFont(.monospacedSystemFont(ofSize: 13, weight: .regular))
        XCTAssertTrue(view.getTerminal().applicationCursor, "setting a font resets terminal modes")
        XCTAssertEqual(counter.resizes, 0)
    }

    func testMovingARunningTerminalDoesNotTouchItsFont() {
        let first = window(1), second = window(2)
        let view = makeView(in: first)
        view.setLaneFont(fractional)
        let at1 = view.font
        let cols = view.getTerminal().cols
        let counter = ResizeCounter(wrapping: view.terminalDelegate)
        view.terminalDelegate = counter
        view.feed(text: "\u{1B}[?1h")

        second.contentView!.addSubview(view)
        first.scale = 2
        first.scale = 1
        second.scale = 1
        second.scale = 2
        XCTAssertTrue(view.font === at1, "the font object is the one set before")
        XCTAssertTrue(view.getTerminal().applicationCursor, "nothing was reset")
        XCTAssertEqual(counter.resizes, 0, "nothing was resized")
        XCTAssertEqual(view.getTerminal().cols, cols)
    }

    func testALaterSizeChangeUsesTheScaleOfTheWindowItIsInThen() {
        let first = window(1), second = window(2)
        let view = makeView(in: first)
        view.setLaneFont(fractional)
        let at1 = view.font
        second.contentView!.addSubview(view)
        view.feed(text: "\u{1B}[?1h")
        let counter = ResizeCounter(wrapping: view.terminalDelegate)
        view.terminalDelegate = counter

        view.setLaneFont(fractional)
        XCTAssertTrue(view.font.isEqual(CellWidthSnap.snapped(fractional, scale: 2)))
        XCTAssertFalse(view.font.isEqual(at1))
        XCTAssertFalse(view.getTerminal().applicationCursor, "a real font change resets, as on main")
        XCTAssertGreaterThanOrEqual(counter.resizes, 1)

        first.contentView!.addSubview(view)
        view.setLaneFont(fractional)
        XCTAssertTrue(view.font.isEqual(at1), "back at scale 1 gives the first size, with no drift")
    }

    func testTheSizeDoesNotDriftAcrossScalesOrFromTheFontAlreadySet() {
        let font = fractional
        let one = window(1), two = window(2)
        let view = makeView(in: one)
        view.setLaneFont(font)
        let first = view.font
        XCTAssertTrue(first.isEqual(CellWidthSnap.snapped(font, scale: 1)))
        two.contentView!.addSubview(view)
        view.setLaneFont(font)
        XCTAssertTrue(view.font.isEqual(CellWidthSnap.snapped(font, scale: 2)), "the second scale starts from the requested font")
        for _ in 0..<3 {
            one.contentView!.addSubview(view)
            view.setLaneFont(font)
            two.contentView!.addSubview(view)
            view.setLaneFont(font)
        }
        XCTAssertTrue(view.font.isEqual(CellWidthSnap.snapped(font, scale: 2)))
        XCTAssertEqual(font.pointSize, 15)
    }

    func testAFreshViewGetsItsFontBeforeAnyProgramStarts() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AgentsMate/AgentLaneSession.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "func start(configuration:"))
        let body = source[start.lowerBound...]
        let replaced = try XCTUnwrap(body.range(of: "view = AgentTerminalView(frame: view.frame)"))
        let font = try XCTUnwrap(body.range(of: "view.setLaneFont(font)"))
        let launch = try XCTUnwrap(body.range(of: "startProcess(configuration: configuration)"))
        XCTAssertLessThan(replaced.lowerBound, font.lowerBound, "an ended terminal is replaced first")
        XCTAssertLessThan(font.lowerBound, launch.lowerBound, "the font is set before the process starts")
    }
}

/// A line of made-up status text drawn into a bitmap: separators, shaded
/// blocks and a pace marker must sit in the cells the terminal gave them.
@MainActor
final class StatusBarDrawingTests: XCTestCase {
    private let columns = 130
    private var windows: [ScaledWindow] = []
    private var blockQualityForcesAntiAlias = false

    override func tearDown() {
        windows.forEach { $0.close() }
        windows = []
        super.tearDown()
    }

    private struct Rig {
        let view: AgentTerminalView
        let scale: CGFloat
        var cell: CGFloat { CellWidthSnap.cellWidth(of: view.font) }
        var rowHeight: CGFloat {
            let font = view.font
            return ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))
        }
    }

    private func makeRig(font: NSFont, scale: CGFloat, rows: Int = 4) -> Rig {
        let window = ScaledWindow(scale: scale)
        windows.append(window)
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 200))
        window.contentView!.addSubview(view)
        view.setLaneFont(font)
        let rig = Rig(view: view, scale: scale)
        XCTAssertFalse(view.font.isEqual(font), "the font is adjusted for this scale: \(font.pointSize) at \(scale)")
        view.setFrameSize(NSSize(width: rig.cell * CGFloat(columns) + 1, height: rig.rowHeight * CGFloat(rows)))
        return rig
    }

    private func render(_ rig: Rig, rect: NSRect? = nil) -> NSBitmapImageRep {
        let area = rect ?? rig.view.bounds
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((area.width * rig.scale).rounded(.up)),
                                   pixelsHigh: Int((area.height * rig.scale).rounded(.up)), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = area.size
        rig.view.cacheDisplay(in: area, to: rep)
        return rep
    }

    private struct Pixel { var r: CGFloat; var g: CGFloat; var b: CGFloat }

    private func pixel(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> Pixel {
        let color = rep.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
        return Pixel(r: color.redComponent, g: color.greenComponent, b: color.blueComponent)
    }

    private func red(_ p: Pixel) -> CGFloat { p.r - max(p.g, p.b) }
    private func blue(_ p: Pixel) -> CGFloat { p.b - max(p.r, p.g) }

    private func distance(_ a: Pixel, _ b: Pixel) -> CGFloat { abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b) }

    /// The horizontal extent, in points, of ink in the first text row.
    private func extent(_ rep: NSBitmapImageRep, _ rig: Rig, rowTop: CGFloat = 0, within range: ClosedRange<CGFloat>? = nil,
                        ink: (Pixel) -> Bool) -> ClosedRange<CGFloat>? {
        var minX = Int.max, maxX = -1
        let top = Int(rowTop * rig.scale), rows = Int(rig.rowHeight * rig.scale)
        for x in 0..<rep.pixelsWide {
            if let range, !range.contains(CGFloat(x) / rig.scale) { continue }
            for y in top..<min(rep.pixelsHigh, top + rows) where ink(pixel(rep, x, y)) {
                minX = min(minX, x); maxX = max(maxX, x)
                break
            }
        }
        guard maxX >= 0 else { return nil }
        return (CGFloat(minX) / rig.scale)...(CGFloat(maxX + 1) / rig.scale)
    }

    private func at(_ column: Int, _ text: String, colour: String = "255;0;0", style: String = "") -> String {
        "\u{1B}[1;\(column + 1)H" + style + "\u{1B}[38;2;\(colour)m" + text
    }

    private func cell(_ column: Int, _ rig: Rig) -> ClosedRange<CGFloat> {
        (CGFloat(column) * rig.cell)...(CGFloat(column + 1) * rig.cell)
    }

    private func assertInside(_ range: ClosedRange<CGFloat>?, _ cell: ClosedRange<CGFloat>, _ rig: Rig, _ label: String,
                              slack: CGFloat = 1.5, file: StaticString = #filePath, line: UInt = #line) {
        guard let range else { return XCTFail("no ink: \(label)", file: file, line: line) }
        XCTAssertGreaterThanOrEqual(range.lowerBound, cell.lowerBound - slack / rig.scale, label, file: file, line: line)
        XCTAssertLessThanOrEqual(range.upperBound, cell.upperBound + slack / rig.scale, label, file: file, line: line)
    }

    /// Each pixel column of a shaded cell is as strong as its middle: an
    /// overlap with the next cell shows as a stripe, a gap as a pale column.
    private func assertEven(_ rep: NSBitmapImageRep, _ rig: Rig, columns cells: ClosedRange<Int>, _ label: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let y = Int(rig.rowHeight * rig.scale / 2)
        let background = pixel(rep, 2, y)
        for column in cells {
            let first = Int((CGFloat(column) * rig.cell * rig.scale).rounded())
            let last = Int((CGFloat(column + 1) * rig.cell * rig.scale).rounded()) - 1
            let centre = distance(pixel(rep, (first + last) / 2, y), background)
            XCTAssertGreaterThan(centre, 0.15, "\(label): cell \(column) is drawn", file: file, line: line)
            for x in first...last {
                let value = distance(pixel(rep, x, y), background)
                XCTAssertEqual(value, centre, accuracy: centre * 0.12 + 0.01,
                               "\(label): cell \(column), pixel \(x - first) of \(last - first + 1), scale \(rig.scale)", file: file, line: line)
            }
        }
    }

    private let fonts: [(String, NSFont)] = [
        ("system 13", .monospacedSystemFont(ofSize: 13, weight: .regular)),
        ("system 14", .monospacedSystemFont(ofSize: 14, weight: .regular)),
        ("system 15", .monospacedSystemFont(ofSize: 15, weight: .regular)),
        ("system 16", .monospacedSystemFont(ofSize: 16, weight: .regular)),
    ]

    // MARK: Cell data

    func testStatusBarCharactersEachTakeOneCell() {
        let rig = makeRig(font: mono13, scale: 1)
        let text = "\u{2387} main \u{2502} 12% \u{2503}\u{2591}\u{2593}\u{2593} \u{2192} 4h"
        rig.view.feed(text: text)
        let terminal = rig.view.getTerminal()
        let row = terminal.getLine(row: 0)!
        let scalars = Array(text.unicodeScalars)
        for (column, scalar) in scalars.enumerated() {
            XCTAssertEqual(row[column].getCharacter(), Character(scalar), "column \(column)")
            XCTAssertEqual(row[column].width, 1, "column \(column) is one cell wide")
        }
        XCTAssertEqual(terminal.getCursorLocation().x, scalars.count, "the cursor follows the last cell")
    }

    func testWideAndCombinedCharactersTakeTheirCells() {
        let rig = makeRig(font: mono13, scale: 1)
        rig.view.feed(text: "\u{6F22}\u{1B}[1;11He\u{301}x")
        let row = rig.view.getTerminal().getLine(row: 0)!
        XCTAssertEqual(row[0].width, 2)
        let terminal = rig.view.getTerminal()
        XCTAssertEqual(terminal.getCharacter(for: row[10]), "e\u{301}", "cells: \((8..<13).map { String(terminal.getCharacter(for: row[$0])).unicodeScalars.map { String($0.value, radix: 16) } })")
        XCTAssertEqual(row[10].width, 1)
        XCTAssertEqual(terminal.getCharacter(for: row[11]), "x")
        XCTAssertEqual(rig.view.getTerminal().getCursorLocation().x, 12)
    }

    // MARK: Drawing

    func testTextInEveryStyleSitsInItsCell() {
        for scale: CGFloat in [1, 2] {
            for (name, font) in fonts {
                for (style, escape) in [("plain", "\u{1B}[0m"), ("bold", "\u{1B}[1m"), ("italic", "\u{1B}[3m")] {
                    let rig = makeRig(font: font, scale: scale)
                    for column in [5, 60, 120] {
                        rig.view.feed(text: at(column, "W", style: escape))
                    }
                    let rep = render(rig)
                    for column in [5, 60, 120] {
                        let range = (cell(column, rig).lowerBound - rig.cell / 2)...(cell(column, rig).upperBound + rig.cell / 2)
                        let found = extent(rep, rig, within: range) { self.red($0) > 0.3 }
                        assertInside(found, cell(column, rig), rig, "\(style) W at \(column), \(name), scale \(scale)", slack: style == "italic" ? rig.cell * rig.scale * 0.3 : 1.5)
                    }
                }
            }
        }
    }

    func testBranchMarkAndArrowStayInTheirCellsWithAFallbackFont() {
        for scale: CGFloat in [1, 2] {
            let rig = makeRig(font: mono13, scale: scale)
            rig.view.feed(text: at(70, "\u{2387}") + at(90, "\u{2192}"))
            let rep = render(rig)
            for column in [70, 90] {
                let range = (cell(column, rig).lowerBound - rig.cell)...(cell(column, rig).upperBound + rig.cell)
                guard let found = extent(rep, rig, within: range, ink: { self.red($0) > 0.3 }) else { return XCTFail("no ink at \(column)") }
                let middle = (found.lowerBound + found.upperBound) / 2
                XCTAssertTrue(cell(column, rig).contains(middle), "the glyph at \(column) is centred in its cell, scale \(scale)")
            }
        }
    }

    func testSeparatorsSitInTheirCellsAnywhereInTheLine() {
        for scale: CGFloat in [1, 2] {
            for (name, font) in fonts {
                for separator in ["\u{2502}", "\u{2503}"] {
                    let rig = makeRig(font: font, scale: scale)
                    let columns = [3, 30, 60, 90, 120]
                    rig.view.feed(text: columns.map { at($0, separator) }.joined())
                    let rep = render(rig)
                    for column in columns {
                        let range = (cell(column, rig).lowerBound - rig.cell)...(cell(column, rig).upperBound + rig.cell)
                        assertInside(extent(rep, rig, within: range) { self.red($0) > 0.3 }, cell(column, rig), rig,
                                     "\(separator) at column \(column), \(name), cell \(rig.cell), scale \(scale)")
                    }
                }
            }
        }
    }

    func testShadedBlocksAreEvenAcrossCellEdges() {
        for scale: CGFloat in [1, 2] {
            for (name, font) in fonts {
                let rig = makeRig(font: font, scale: scale)
                rig.view.feed(text: at(20, String(repeating: "\u{2591}", count: 10)) + at(31, String(repeating: "\u{2593}", count: 10)))
                let rep = render(rig)
                assertEven(rep, rig, columns: 20...29, "light shade, \(name)")
                assertEven(rep, rig, columns: 31...40, "dark shade, \(name)")
            }
        }
    }

    func testPaceMarkerInTheMiddleOfABarLeavesNoGapOrStripe() {
        for scale: CGFloat in [1, 2] {
            for (name, font) in fonts {
                let rig = makeRig(font: font, scale: scale)
                let left = String(repeating: "\u{2593}", count: 6), right = String(repeating: "\u{2591}", count: 6)
                rig.view.feed(text: at(40, left) + at(46, "\u{2503}", colour: "0;0;255") + at(47, right, colour: "0;255;0"))
                let rep = render(rig)
                assertEven(rep, rig, columns: 40...45, "usage blocks, \(name)")
                assertEven(rep, rig, columns: 47...52, "remaining blocks, \(name)")
                let range = (cell(46, rig).lowerBound - rig.cell)...(cell(46, rig).upperBound + rig.cell)
                assertInside(extent(rep, rig, within: range) { self.blue($0) > 0.3 }, cell(46, rig), rig, "marker, \(name), scale \(scale)")
            }
        }
    }

    func testBlocksOfDifferentColoursThatMeetStayEven() {
        for scale: CGFloat in [1, 2] {
            let rig = makeRig(font: mono13, scale: scale)
            rig.view.feed(text: at(10, "\u{2593}\u{2593}\u{2593}") + at(13, "\u{2593}\u{2593}\u{2593}", colour: "0;255;0")
                          + at(16, "\u{2593}\u{2593}\u{2593}", colour: "0;0;255"))
            let rep = render(rig)
            assertEven(rep, rig, columns: 10...12, "red")
            assertEven(rep, rig, columns: 13...15, "green")
            assertEven(rep, rig, columns: 16...18, "blue")
        }
    }

    func testAWideAndACombinedCharacterEarlierInTheLineDoNotMoveTheSeparator() {
        for scale: CGFloat in [1, 2] {
            let rig = makeRig(font: mono13, scale: scale)
            rig.view.feed(text: "\u{6F22}\u{1B}[1;11He\u{301}" + at(100, "\u{2502}"))
            let rep = render(rig)
            let range = (cell(100, rig).lowerBound - rig.cell)...(cell(100, rig).upperBound + rig.cell)
            assertInside(extent(rep, rig, within: range) { self.red($0) > 0.3 }, cell(100, rig), rig, "separator after wide text, scale \(scale)")
        }
    }

    // MARK: Full and partial blocks compared with SwiftTerm on its own

    private typealias Part = (x0: Int, x1: Int, y0: Int, y1: Int, alpha: Double)

    /// SwiftTerm's rectangles, in eighths of a cell from the top left, for the
    /// block characters used below.
    private static let blockParts: [Character: [Part]] = {
        let ul: Part = (0, 4, 0, 4, 1), ur: Part = (4, 8, 0, 4, 1), ll: Part = (0, 4, 4, 8, 1), lr: Part = (4, 8, 4, 8, 1)
        var map: [Character: [Part]] = [
            "\u{259B}": [ul, ur, ll], "\u{259C}": [ul, ur, lr], "\u{2599}": [ul, ll, lr], "\u{259E}": [ur, ll], "\u{259A}": [ul, lr],
            "\u{258C}": [(0, 4, 0, 8, 1)], "\u{2590}": [(4, 8, 0, 8, 1)], "\u{2594}": [(0, 8, 0, 1, 1)], "\u{2584}": [(0, 8, 4, 8, 1)],
            "\u{2588}": [(0, 8, 0, 8, 1)], "\u{2591}": [(0, 8, 0, 8, 0.25)], "\u{2592}": [(0, 8, 0, 8, 0.5)], "\u{2593}": [(0, 8, 0, 8, 0.75)],
        ]
        for (i, scalar) in (0x2581...0x2587).enumerated() { map[Character(UnicodeScalar(scalar)!)] = [(0, 8, 7 - i, 8, 1)] }
        return map
    }()

    private let blockRows = [
        "\u{259B}\u{259C}\u{2599}\u{259E}\u{259A}\u{258C}\u{2590}\u{2594}\u{2584}\u{2588}",
        "\u{2594}\u{2584}\u{258C}\u{2590}\u{2588}\u{259B}\u{259C}\u{2599}\u{259E}\u{259A}",
        "\u{2591}\u{2592}\u{2593}\u{2588}\u{2593}\u{2592}\u{2591}\u{2581}\u{2582}\u{2583}\u{2584}\u{2585}\u{2586}\u{2587}\u{2588}",
        "\u{2584}\u{2594}\u{2584}\u{2594}\u{2588}\u{2588}\u{2588}\u{2584}\u{2594}",
    ]

    private struct BlockQuality { var holes = 0, bleeds = 0, meanError = 0.0 }

    /// Draws the block rows and compares each pixel inside a cell with the
    /// coverage its characters ought to give. A hole is a pixel that should be
    /// solid and is not; a bleed is one that should be empty and is not.
    private func blockQuality(font: NSFont, scale: CGFloat, adjusted: Bool) -> BlockQuality {
        let window = ScaledWindow(scale: scale)
        windows.append(window)
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        window.contentView!.addSubview(view)
        if adjusted { view.setLaneFont(font) } else { view.font = font }
        if blockQualityForcesAntiAlias { view.antiAliasCustomBlockGlyphs = true }
        let rig = Rig(view: view, scale: scale)
        view.setFrameSize(NSSize(width: rig.cell * 40 + 1, height: rig.rowHeight * 4))
        for (index, row) in blockRows.enumerated() { view.feed(text: "\u{1B}[\(index + 1);6H\u{1B}[38;2;255;0;0m" + row) }
        let rep = render(rig)
        let background = pixel(rep, rep.pixelsWide - 2, rep.pixelsHigh - 2)
        func away(_ p: Pixel) -> CGFloat { abs(p.r - background.r) + abs(p.g - background.g) + abs(p.b - background.b) }
        let solid = away(Pixel(r: 1, g: 0, b: 0))
        let cellWidth = rig.cell * scale, cellHeight = rig.rowHeight * scale
        var quality = BlockQuality(), counted = 0.0
        for (row, text) in blockRows.enumerated() {
            for (offset, glyph) in text.enumerated() {
                let column = 5 + offset
                let parts = Self.blockParts[glyph] ?? []
                for y in Int((CGFloat(row) * cellHeight).rounded(.up)) + 1 ..< Int((CGFloat(row + 1) * cellHeight).rounded(.down)) - 1 {
                    for x in Int((CGFloat(column) * cellWidth).rounded(.up)) + 1 ..< Int((CGFloat(column + 1) * cellWidth).rounded(.down)) - 1 {
                        var ideal = 0.0
                        for part in parts {
                            let left = CGFloat(column) * cellWidth + CGFloat(part.x0) * cellWidth / 8
                            let right = CGFloat(column) * cellWidth + CGFloat(part.x1) * cellWidth / 8
                            let top = CGFloat(row) * cellHeight + CGFloat(part.y0) * cellHeight / 8
                            let bottom = CGFloat(row) * cellHeight + CGFloat(part.y1) * cellHeight / 8
                            let across = max(0, min(CGFloat(x + 1), right) - max(CGFloat(x), left))
                            let down = max(0, min(CGFloat(y + 1), bottom) - max(CGFloat(y), top))
                            ideal += Double(across * down) * part.alpha
                        }
                        ideal = min(1, ideal)
                        let actual = Double(away(pixel(rep, x, y)) / solid)
                        if ideal >= 0.999 && actual < 0.95 { quality.holes += 1 }
                        if ideal <= 0.001 && actual > 0.05 { quality.bleeds += 1 }
                        quality.meanError += abs(actual - ideal)
                        counted += 1
                    }
                }
            }
        }
        quality.meanError /= max(counted, 1)
        return quality
    }

    func testFullAndPartialBlocksAreNoWorseThanSwiftTermOnItsOwn() {
        var exactCases = 0
        let fonts: [(String, NSFont)] = [9, 10, 11, 12, 13, 14, 15, 16, 20].map { ("system \($0)", .monospacedSystemFont(ofSize: $0, weight: .regular)) }
            + [("Menlo 6.2, a size that stays as asked", NSFont(name: "Menlo", size: 6.2)!), ("Menlo 13", NSFont(name: "Menlo", size: 13)!)]
        for scale: CGFloat in [1, 2] {
            for (name, font) in fonts {
                let before = blockQuality(font: font, scale: scale, adjusted: false)
                let after = blockQuality(font: font, scale: scale, adjusted: true)
                let label = "\(name) at \(scale): before \(before), after \(after)"
                XCTAssertLessThanOrEqual(after.holes, before.holes, label)
                XCTAssertLessThanOrEqual(after.bleeds, before.bleeds, label)
                XCTAssertLessThanOrEqual(after.meanError, before.meanError + 1e-6, label)
                if !CellWidthSnap.snapped(font, scale: scale).isEqual(font) {
                    exactCases += 1
                    XCTAssertEqual(after.holes, 0, label)
                    XCTAssertEqual(after.bleeds, 0, label)
                }
            }
        }
        XCTAssertGreaterThan(exactCases, 10, "most of these sizes are adjusted")
    }

    func testAntiAliasingIsLeftOffBecauseItLeavesSeamsInPartialBlocks() {
        for scale: CGFloat in [1, 2] {
            for size: CGFloat in [11, 13, 15] {
                let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                XCTAssertFalse(makeRig(font: font, scale: scale).view.antiAliasCustomBlockGlyphs)
            }
        }
        // Where an edge of a quadrant falls inside a pixel, two anti-aliased
        // parts of one character leave a fainter line between them.
        let odd = NSFont.monospacedSystemFont(ofSize: 15, weight: .regular)
        let off = blockQuality(font: odd, scale: 1, adjusted: true)
        XCTAssertEqual(off.holes, 0)
        let smoothed = smoothedBlockQuality(font: odd, scale: 1)
        XCTAssertGreaterThan(smoothed.holes, 0, "this is why anti-aliasing stays off")
    }

    private func smoothedBlockQuality(font: NSFont, scale: CGFloat) -> BlockQuality {
        let rigSaved = blockQualityForcesAntiAlias
        blockQualityForcesAntiAlias = true
        defer { blockQualityForcesAntiAlias = rigSaved }
        return blockQuality(font: font, scale: scale, adjusted: true)
    }

    func testAPartialRedrawOfALineMatchesTheFullOne() {
        for scale: CGFloat in [1, 2] {
            let rig = makeRig(font: mono13, scale: scale)
            rig.view.feed(text: "\u{1B}[2;1H\u{1B}[38;2;255;0;0m" + String(repeating: " ", count: 90) + "\u{2503}")
            let row = NSRect(x: 0, y: rig.view.isFlipped ? rig.rowHeight : rig.view.bounds.height - 2 * rig.rowHeight, width: rig.view.bounds.width, height: rig.rowHeight)
            let partial = render(rig, rect: row)
            let range = (cell(90, rig).lowerBound - rig.cell)...(cell(90, rig).upperBound + rig.cell)
            assertInside(extent(partial, rig, within: range) { self.red($0) > 0.3 }, cell(90, rig), rig, "partial redraw, scale \(scale)")
        }
    }
}
