import AgentsMateStatus
import DevMateCore
import Foundation
import Testing
@testable import AgentsMateDevelopment

private let azure = AzureOrigin.serviceHost

/// What each link names, for the host's own reader to fetch alone.
@Suite struct LinkAddressTests {
    private func address(_ text: String, _ kind: AgentsMateLink.Kind) -> DevItemAddress? {
        DevelopmentHub.address(of: URL(string: text)!, kind: kind)
    }

    @Test func aGitHubPullRequestNamesItsRepositoryAndNumber() {
        let found = address("https://github.com/example/app/pull/12", .pull)
        #expect(found?.kind == .pull)
        #expect(found?.remote == "example/app")
        #expect(found?.item == "12")
        #expect(found?.organization == nil)
        #expect(found?.webAddress == "https://github.com/example/app/pull/12")
    }

    @Test func aGitHubPullRequestTabStillNamesTheSameOne() {
        #expect(address("https://github.com/example/app/pull/12/files", .pull)?.item == "12")
    }

    @Test func aGitHubCommitNamesItsHash() {
        let found = address("https://github.com/example/app/commit/ABCDEF1234", .commit)
        #expect(found?.kind == .commit)
        #expect(found?.remote == "example/app")
        #expect(found?.item == "abcdef1234")
    }

    @Test func aGitHubRunNamesItsId() {
        let found = address("https://github.com/example/app/actions/runs/4242/job/9", .pipeline)
        #expect(found?.kind == .run)
        #expect(found?.remote == "example/app")
        #expect(found?.item == "4242")
    }

    @Test func anAzurePullRequestNamesProjectRepositoryAndOrganization() {
        let found = address("https://\(azure)/example/Widgets/_git/widget/pullrequest/31", .pull)
        #expect(found?.kind == .pull)
        #expect(found?.remote == "Widgets/widget")
        #expect(found?.item == "31")
        #expect(found?.organization == "https://\(azure)/example")
    }

    @Test func anAzureCommitNamesProjectRepositoryAndHash() {
        let found = address("https://\(azure)/example/Widgets/_git/widget/commit/abcdef1", .commit)
        #expect(found?.kind == .commit)
        #expect(found?.remote == "Widgets/widget")
        #expect(found?.item == "abcdef1")
    }

    @Test func anAzureBuildNamesItsProjectAndBuildId() {
        let found = address("https://\(azure)/example/Widgets/_build/results?buildId=77", .pipeline)
        #expect(found?.kind == .run)
        #expect(found?.remote == "Widgets/")
        #expect(found?.item == "77")
        #expect(found?.organization == "https://\(azure)/example")
    }

    @Test func anAzureProjectWithASpaceIsDecoded() {
        let found = address("https://\(azure)/example/Example%20Project/_git/widget/pullrequest/5", .pull)
        #expect(found?.remote == "Example Project/widget")
    }

    @Test func anOldStyleAccountAddressKeepsItsOwnOrganization() {
        let found = address("https://example.visualstudio.com/Widgets/_git/widget/pullrequest/8", .pull)
        #expect(found?.organization == "https://example.visualstudio.com")
        #expect(found?.remote == "Widgets/widget")
    }

    @Test func aBuildWithoutAnIdCannotBeReadAlone() {
        #expect(address("https://\(azure)/example/Widgets/_build/results", .pipeline) == nil)
        #expect(address("https://\(azure)/example/Widgets/_build/results?buildId=x", .pipeline) == nil)
    }

    @Test func anAddressOfAnotherKindOrHostNamesNothing() {
        #expect(address("https://github.com/example/app/pull/12", .commit) == nil)
        #expect(address("https://example.com/example/app/pull/12", .pull) == nil)
    }
}
