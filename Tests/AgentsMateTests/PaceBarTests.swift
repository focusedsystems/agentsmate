import AppKit
import SwiftUI
import XCTest
@testable import AgentsMate

@MainActor
final class PaceBarTests: XCTestCase {
    func testTheFillIsItsShareWithAVisibleMinimum() {
        XCTAssertEqual(PaceBar.fillWidth(percent: 0, width: 200), 0)
        XCTAssertEqual(PaceBar.fillWidth(percent: 1, width: 200), PaceBar.minimumFill)
        XCTAssertEqual(PaceBar.fillWidth(percent: 50, width: 200), 100)
        XCTAssertEqual(PaceBar.fillWidth(percent: 140, width: 200), 200)
        XCTAssertEqual(PaceBar.fillWidth(percent: 5, width: 2), 2)
        XCTAssertEqual(PaceBar.fillWidth(percent: 5, width: 0), 0)
    }

    /// The pace mark is taller than the bar and must not stretch it.
    func testTheBarKeepsItsHeightBesideThePaceMark() throws {
        for pace in [nil, 0.75] as [Double?] {
            let renderer = ImageRenderer(content: PaceBar(percent: 50, tint: .red, pace: pace).frame(width: 200))
            renderer.scale = 1
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            XCTAssertEqual(image.pixelsHigh, Int(PaceBar.markHeight))
            let filled = (0..<image.pixelsHigh).filter { (image.colorAt(x: 50, y: $0)?.alphaComponent ?? 0) > 0.5 }
            XCTAssertEqual(filled.count, Int(PaceBar.barHeight), "pace \(String(describing: pace))")
        }
    }
}
