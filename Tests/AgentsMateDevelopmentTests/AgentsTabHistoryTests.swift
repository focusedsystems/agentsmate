import AgentsMateStatus
import Foundation
import Testing
@testable import AgentsMateDevelopment

/// Back returns to the tab the person was on before a link took them away,
/// as a browser's Back does.
@Suite struct AgentsTabHistoryTests {
    @Test func backReturnsToTheTabBeforeALink() {
        var history = AgentsTabHistory()
        history.moved(from: .pulls, to: .projects)
        #expect(history.canGoBack)
        #expect(history.goBack(from: .projects) == .pulls)
        #expect(history.canGoForward)
        #expect(history.goForward(from: .pulls) == .projects)
        #expect(!history.canGoForward)
    }

    @Test func aNewMoveDropsWhatWasAhead() {
        var history = AgentsTabHistory()
        history.moved(from: .agents, to: .pulls)
        history.moved(from: .pulls, to: .projects)
        _ = history.goBack(from: .projects)
        history.moved(from: .pulls, to: .commits)
        #expect(!history.canGoForward)
        #expect(history.back == [.agents, .pulls])
    }

    @Test func stayingPutIsNotAMove() {
        var history = AgentsTabHistory()
        history.moved(from: .projects, to: .projects)
        #expect(!history.canGoBack)
        #expect(history.goBack(from: .projects) == nil)
    }

    @Test func aWorkItemLinkOpensProjects() {
        #expect(AgentsTab(link: .workItem) == .projects)
    }
}

/// A work item clicked anywhere in AgentsMate opens in its own Projects tab,
/// with Back returning to the tab the click came from.
@MainActor @Suite(.serialized) struct HubWorkItemTests {
    private func hub() -> DevelopmentHub {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("hub-" + UUID().uuidString)
        return DevelopmentHub(registryDirectory: base.appendingPathComponent("registry"),
                              outputDirectory: base.appendingPathComponent("out"))
    }

    @Test func tabMovesAreRecordedExceptBackAndForward() {
        let hub = hub()
        var tab = AgentsTab.pulls.rawValue
        hub.noteTabChange(from: .pulls, to: .projects)
        tab = AgentsTab.projects.rawValue
        hub.goBack(from: &tab)
        #expect(tab == AgentsTab.pulls.rawValue)
        hub.noteTabChange(from: .projects, to: .pulls)
        #expect(hub.tabHistory.back.isEmpty, "Back's own move is not recorded")
        #expect(hub.tabHistory.canGoForward)
        hub.goForward(from: &tab)
        #expect(tab == AgentsTab.projects.rawValue)
    }

    @Test func aWorkItemLinkIsNotTakenWithoutProjects() {
        let hub = hub()
        #expect(hub.projects == nil, "no registry, no repos")
        let reference = AgentsMateLink.appURL(forReference: "AB" + "#42")!
        #expect(!hub.openWorkItem(reference))
        #expect(!hub.openWorkItem(URL(string: "https://example.com/x")!))
    }
}
