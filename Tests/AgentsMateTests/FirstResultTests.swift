import XCTest
@testable import AgentsMate

final class FirstResultTests: XCTestCase {
    /// A shared list being rewritten reads once and is gone the next time.
    func testAnAnswerThatIsGoneTheSecondTimeIsStillReturned() {
        var asked: [Int] = []
        let found = [1, 2, 3].firstResult { element -> String? in
            defer { asked.append(element) }
            return element == 2 && !asked.contains(2) ? "two" : nil
        }
        XCTAssertEqual(found, "two")
        XCTAssertEqual(asked, [1, 2], "each is asked once, and none after the answer")
        XCTAssertNil([1].firstResult { _ -> String? in nil })
    }
}
