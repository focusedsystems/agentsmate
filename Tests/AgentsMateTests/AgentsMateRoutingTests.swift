import AgentsMateStatus
import Foundation
import Testing
@testable import AgentsMate

@MainActor @Suite(.serialized) struct AgentsMateRoutingTests {
    private func opened(_ text: String, installed: Bool) -> [URL] {
        var seen: [URL] = []
        AgentsMateRouting.open(URL(string: text)!, appInstalled: installed) { seen.append($0) }
        return seen
    }

    @Test func aPullLinkOpensInTheAppWhenInstalled() {
        let seen = opened("https://github.com/o/r/pull/12", installed: true)
        #expect(seen.count == 1)
        #expect(seen.first?.scheme == "agentsmate")
        #expect(seen.first.flatMap(AgentsMateLink.parse)?.web.absoluteString == "https://github.com/o/r/pull/12")
    }

    @Test func aLinkOpensAsBeforeWhenTheAppIsNotInstalled() {
        #expect(opened("https://github.com/o/r/pull/12", installed: false).map(\.absoluteString)
                == ["https://github.com/o/r/pull/12"])
        #expect(opened("https://github.com/o/r/commit/abc1234", installed: false).map(\.absoluteString)
                == ["https://github.com/o/r/commit/abc1234"])
    }

    @Test func otherLinksNeverGoToTheApp() {
        #expect(opened("https://example.com/a", installed: true).map(\.absoluteString) == ["https://example.com/a"])
        #expect(opened("https://github.com/o/r/wiki/Home", installed: true).map(\.absoluteString)
                == ["https://github.com/o/r/wiki/Home"])
    }

    @Test func theAppTheClickCameFromShowsWhatItCan() {
        defer { AgentsMateRouting.inApp = nil }
        var shownHere: [String] = []
        AgentsMateRouting.inApp = { url in
            guard url.path.contains("_workitems") else { return false }
            shownHere.append(url.absoluteString)
            return true
        }
        let item = "https://dev.example.invalid/org/P/_workitems/edit/42"
        #expect(opened(item, installed: true).isEmpty, "not handed to another app")
        #expect(shownHere == [item])
        #expect(opened("https://github.com/o/r/pull/12", installed: true).first?.scheme == "agentsmate",
                "what the app leaves goes on as before")
    }

    @Test func showWorkItemsTakesReferencesAndWorkItemAddressesOnly() throws {
        defer { AgentsMateRouting.inApp = nil }
        var addresses: [String] = [], references: [String] = []
        AgentsMateRouting.showWorkItems(address: { addresses.append($0.absoluteString); return true },
                                        reference: { references.append($0) })
        let reference = try #require(AgentsMateLink.appURL(forReference: "AB" + "#42"))
        #expect(opened(reference.absoluteString, installed: true).isEmpty)
        #expect(references == ["AB" + "#42"])
        #expect(opened("https://github.com/o/r/issues/3", installed: true).isEmpty)
        let web = try #require(URL(string: "https://github.com/o/r/issues/4"))
        #expect(opened(try #require(AgentsMateLink.appURL(for: web)).absoluteString, installed: true).isEmpty)
        #expect(addresses == ["https://github.com/o/r/issues/3", "https://github.com/o/r/issues/4"])
        #expect(opened("https://github.com/o/r/pull/12", installed: true).first?.scheme == "agentsmate",
                "a pull request goes on as before")
    }

    @Test func aWorkItemGoesToTheAppWithProjectsWhenThisOneHasNone() {
        let seen = opened("https://github.com/o/r/issues/3", installed: true)
        #expect(seen.first?.scheme == "agentsmate")
        #expect(seen.first?.host == "workitem")
        #expect(opened("https://github.com/o/r/issues/3", installed: false).map(\.absoluteString)
                == ["https://github.com/o/r/issues/3"])
    }

    @Test func aBoardsReferenceOpensOnlyInAnApp() throws {
        let link = try #require(AgentsMateLink.appURL(forReference: "AB" + "#42"))
        #expect(opened(link.absoluteString, installed: true) == [link])
        #expect(opened(link.absoluteString, installed: false).isEmpty, "no browser can open it")
    }

    @Test func theMacIsNotAskedForALinkTheAppCannotTake() {
        var asked = false
        AgentsMateRouting.open(URL(string: "https://example.com")!, appInstalled: { asked = true; return true }()) { _ in }
        #expect(!asked)
    }
}
