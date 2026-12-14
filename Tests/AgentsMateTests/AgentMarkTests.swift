import XCTest
@testable import AgentsMate

final class AgentMarkTests: XCTestCase {
    func testMapsAgentToMark() {
        XCTAssertEqual(AgentMark(agent: "claude"), .claude)
        XCTAssertEqual(AgentMark(agent: "Codex"), .codex)
        XCTAssertEqual(AgentMark(agent: "gemini"), .gemini)
        XCTAssertEqual(AgentMark(agent: nil), .shell)
        XCTAssertEqual(AgentMark(agent: "aider"), .shell)
        XCTAssertEqual(AgentMark.allCases.map(\.name), ["Claude", "Codex", "Gemini", "Shell"])
    }

    func testShellKeepsItsIconAndAgentsHaveBundledMarks() {
        XCTAssertNil(AgentMark.shell.icon)
        for mark in [AgentMark.claude, .codex, .gemini] {
            let icon = try? XCTUnwrap(mark.icon)
            XCTAssertNotNil(icon.flatMap { LaneIconLibrary.bundledImage($0.name) }, mark.name)
            XCTAssertEqual(icon.map { LaneIconLibrary.bundledImage($0.name)?.isTemplate }, true)
        }
    }

    func testSearchMatchesAgentName() {
        XCTAssertTrue(AgentMark.matches(agent: "codex", query: "codex"))
        XCTAssertTrue(AgentMark.matches(agent: "claude", query: "CLAU"))
        XCTAssertFalse(AgentMark.matches(agent: "claude", query: "codex"))
        XCTAssertTrue(AgentMark.matches(agent: nil, query: "shell"))
    }

    func testGeminiCommandIsRecognised() {
        XCTAssertEqual(AgentLaneStore.commandAgent("gemini --yolo"), "gemini")
        XCTAssertEqual(AgentLaneStore.commandAgent("/opt/bin/gemini"), "gemini")
        XCTAssertNil(AgentLaneStore.commandAgent("zsh"))
        XCTAssertNil(AgentLaneStore.commandAgent(nil))
    }
}
