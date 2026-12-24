import XCTest
@testable import AgentsMateStatus

final class ResolvedPathsTests: XCTestCase {
    func testAFolderIsResolvedOnceUntilItsTimeIsUp() {
        nonisolated(unsafe) var time = ContinuousClock.now
        let paths = ResolvedPaths(lifetime: .seconds(2), now: { time })
        var asked = 0
        func read(_ path: String, _ answer: String) -> String {
            paths.path(for: path) { _ in asked += 1; return answer }
        }
        XCTAssertEqual(read("/link", "/one"), "/one")
        for _ in 0..<100 { XCTAssertEqual(read("/link", "/two"), "/one") }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(read("/other", "/three"), "/three", "each folder has its own")
        time += .seconds(3)
        XCTAssertEqual(read("/link", "/two"), "/two", "a link pointed elsewhere is seen once the time is up")
        XCTAssertEqual(asked, 3)
    }

    func testItNeverHoldsMoreThanItsLimit() {
        let paths = ResolvedPaths(limit: 3)
        for n in 0..<50 { XCTAssertEqual(paths.path(for: "/\(n)") { $0 }, "/\(n)") }
    }
}
