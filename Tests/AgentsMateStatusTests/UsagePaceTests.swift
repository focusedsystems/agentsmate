import XCTest
@testable import AgentsMateStatus

final class UsagePaceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testWeekPaceFromResetWithoutLength() {
        let week = AgentUsage.Window(label: "Week", percent: 19, resetsAt: now.addingTimeInterval(3.5 * 24 * 3600))
        XCTAssertEqual(week.pace(at: now)!, 0.5, accuracy: 0.0001)
    }

    func testPaceUsesWindowLength() {
        let session = AgentUsage.Window(label: "5h", percent: 40, resetsAt: now.addingTimeInterval(3600), length: 5 * 3600)
        XCTAssertEqual(session.pace(at: now)!, 0.8, accuracy: 0.0001)
    }

    func testPaceNeedsResetAndKnownLength() {
        XCTAssertNil(AgentUsage.Window(label: "Week", percent: 1).pace(at: now))
        XCTAssertNil(AgentUsage.Window(label: "Session", percent: 1, resetsAt: now.addingTimeInterval(60)).pace(at: now))
    }

    func testPaceIsClamped() {
        let stale = AgentUsage.Window(label: "Week", percent: 1, resetsAt: now.addingTimeInterval(30 * 24 * 3600))
        XCTAssertEqual(stale.pace(at: now), 0)
    }

    func testWeekFoundByLabelOrLength() {
        let usage = AgentUsage(agent: "Codex", windows: [
            .init(label: "5h", percent: 70, length: 5 * 3600),
            .init(label: "Other", percent: 10, length: 7 * 24 * 3600),
        ])
        XCTAssertEqual(usage.week?.label, "Other")
        XCTAssertEqual(usage.fullest?.label, "5h")
    }
}
