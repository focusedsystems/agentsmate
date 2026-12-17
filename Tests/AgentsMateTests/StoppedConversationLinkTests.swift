import Foundation
import XCTest
@testable import AgentsMate

/// A saved conversation is not trusted: its Markdown may link only where the terminal may.
final class StoppedConversationLinkTests: XCTestCase {
    private func links(_ text: AttributedString) -> [String] { text.runs.compactMap { $0.link?.absoluteString } }

    private let refused = ["file:///Applications/Calculator.app", "javascript:alert(1)", "someapp://run?task=1",
                           "x-apple.systempreferences:com.apple.preference.security", "FILE:///etc/hosts", "agentsmate://open", "/etc/hosts", "https:///x"]

    @MainActor
    func testOnlyAWebOrMailLinkIsALink() {
        for url in refused {
            for markdown in ["see [the notes](\(url)) now", "see [**the notes**](\(url)) now"] {
                let text = StoppedConversation.formatted(markdown)
                XCTAssertEqual(String(text.characters), "see the notes now", url)
                XCTAssertEqual(links(text), [], url)
            }
            XCTAssertEqual(links(StoppedConversation.formatted("see <\(url)>")), [], url)
        }
        XCTAssertEqual(links(StoppedConversation.formatted("[a](https://example.com/a) [b](mailto:a@example.com)")),
                       ["https://example.com/a", "mailto:a@example.com"])
    }

    @MainActor
    func testAClickIsCheckedAgainAndRoutedAsTheTerminalRoutesIt() throws {
        var opened: [String] = []
        for url in refused { StoppedConversation.openLink(try XCTUnwrap(URL(string: url))) { opened.append($0.absoluteString) } }
        XCTAssertEqual(opened, [])

        let before = AgentsMateRouting.inApp
        defer { AgentsMateRouting.inApp = before }
        AgentsMateRouting.inApp = { opened.append($0.absoluteString); return true }
        StoppedConversation.openLink(try XCTUnwrap(URL(string: "https://example.com/a")))
        XCTAssertEqual(opened, ["https://example.com/a"], "through the app's own link routing")
    }

    func testAnImageKeepsItsWordsAndNoAddress() {
        for markdown in ["![a plan](https://example.com/p.png)", "![a plan](file:///tmp/p.png)"] {
            let text = StoppedConversation.formatted(markdown)
            XCTAssertEqual(String(text.characters), "a plan")
            XCTAssertTrue(text.runs.allSatisfy { $0.imageURL == nil && $0.link == nil })
        }
    }

    func testEmphasisStaysAndALinkSaysWhereItGoes() {
        XCTAssertEqual(StoppedConversation.formatted("a **b**").runs.compactMap(\.inlinePresentationIntent), [.stronglyEmphasized])
        XCTAssertEqual(StoppedConversation.destinations(in: StoppedConversation.formatted("[bank.example](https://other.example/x)")),
                       "bank.example: https://other.example/x")
        XCTAssertEqual(StoppedConversation.destinations(in: StoppedConversation.formatted("<https://example.com/a> and text")), "")
    }
}
