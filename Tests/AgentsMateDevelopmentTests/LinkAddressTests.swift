import AgentsMateStatus
import DevMateCore
import Foundation
import Testing
@testable import AgentsMateDevelopment

private let azure = AzureOrigin.serviceHost
private let readOrganizations: Set<String> = ["example", "https://example.visualstudio.com"]

/// What each link names, for the host's own reader to fetch alone, and what is
/// refused. Any app or page can send a link, so a part outside the allowed
/// characters must name nothing.
@Suite struct LinkAddressTests {
    private func address(_ text: String, _ kind: AgentsMateLink.Kind, known: Set<String> = readOrganizations) -> DevItemAddress? {
        guard let url = URL(string: text) else { return nil }
        return DevelopmentHub.address(of: url, kind: kind, knownOrganizations: known)
    }

    // MARK: Links that work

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

    @Test func aGitHubRepositoryNameMayHaveDotsAndUnderscores() {
        #expect(address("https://github.com/example/app.name_1/pull/3", .pull)?.remote == "example/app.name_1")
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

    @Test func anOrganizationMatchesWhateverItsCase() {
        #expect(address("https://\(azure)/Example/Widgets/_git/widget/pullrequest/8", .pull) != nil)
    }

    // MARK: Organizations the app does not read

    @Test func anUnknownAzureOrganizationNamesNothing() {
        #expect(address("https://\(azure)/other/Widgets/_git/widget/pullrequest/8", .pull) == nil)
        #expect(address("https://\(azure)/other/Widgets/_build/results?buildId=8", .pipeline) == nil)
        #expect(address("https://other.visualstudio.com/Widgets/_git/widget/pullrequest/8", .pull) == nil)
    }

    @Test func noKnownOrganizationMeansNoAzureLinkIsRead() {
        #expect(address("https://\(azure)/example/Widgets/_git/widget/pullrequest/8", .pull, known: []) == nil)
    }

    @Test func aVisualStudioHostMustBeExactlyOneLabelOfTheOrganization() {
        let more = readOrganizations.union(["https://a.b.visualstudio.com"])
        #expect(address("https://a.b.visualstudio.com/Widgets/_git/widget/pullrequest/8", .pull, known: more) == nil)
        #expect(address("https://example.visualstudio.com.example.net/Widgets/_git/widget/pullrequest/8", .pull) == nil)
    }

    // MARK: Parts outside the allowed characters

    @Test func anEncodedSlashDotsQueryOrHashInAnAzurePartNamesNothing() {
        let bad = ["a%2Fb", "%2E%2E", "%2e", "a%3Fb", "a%23b", "a%26b", "a%5Cb", "a%25b", "%2525", "a%00b", "a%0Ab",
                   "a%09b", "a%0Db", "a%E3%80%80b", "%20lead", "trail%20"]
        for part in bad {
            #expect(address("https://\(azure)/example/\(part)/_git/widget/pullrequest/5", .pull) == nil, "project \(part)")
            #expect(address("https://\(azure)/example/Widgets/_git/\(part)/pullrequest/5", .pull) == nil, "repo \(part)")
            #expect(address("https://\(azure)/example/\(part)/_git/widget/commit/abcdef1", .commit) == nil, "project \(part)")
            #expect(address("https://\(azure)/example/\(part)/_build/results?buildId=5", .pipeline) == nil, "project \(part)")
        }
    }

    @Test func anEncodedSlashInTheAzureOrganizationNamesNothing() {
        for part in ["ex%2Fample", "%2E%2E", "ex%3Fample", "ex%23ample", "ex%25ample", "ex%0Aample", "ex%20ample"] {
            let wide = readOrganizations.union(["https://\(azure)/\(part)"])
            #expect(address("https://\(azure)/\(part)/Widgets/_git/widget/pullrequest/5", .pull, known: wide) == nil, "\(part)")
        }
    }

    @Test func anEncodedPartInAGitHubAddressNamesNothing() {
        for part in ["a%2Fb", "%2E%2E", "a%3Fb", "a%23b", "a%25b", "a%0Ab", "a%20b"] {
            #expect(address("https://github.com/\(part)/app/pull/5", .pull) == nil, "owner \(part)")
            #expect(address("https://github.com/example/\(part)/pull/5", .pull) == nil, "repo \(part)")
            #expect(address("https://github.com/example/\(part)/commit/abcdef1", .commit) == nil, "repo \(part)")
            #expect(address("https://github.com/example/\(part)/actions/runs/5", .pipeline) == nil, "repo \(part)")
        }
    }

    @Test func aGitHubOwnerMayNotHaveDotsOrBeTooLong() {
        #expect(address("https://github.com/exa.mple/app/pull/5", .pull) == nil)
        #expect(address("https://github.com/\(String(repeating: "a", count: 40))/app/pull/5", .pull) == nil)
        #expect(address("https://github.com/\(String(repeating: "a", count: 39))/app/pull/5", .pull) != nil)
        #expect(address("https://github.com/example/\(String(repeating: "a", count: 101))/pull/5", .pull) == nil)
    }

    @Test func anAzureNameIsLimitedToSixtyFourCharacters() {
        let long = String(repeating: "a", count: 65)
        let fits = String(repeating: "a", count: 64)
        #expect(address("https://\(azure)/example/\(long)/_git/widget/pullrequest/5", .pull) == nil)
        #expect(address("https://\(azure)/example/\(fits)/_git/widget/pullrequest/5", .pull) != nil)
    }

    // MARK: Ids

    @Test func anIdThatIsNotDigitsOrDoesNotFitAnIntNamesNothing() {
        for id in ["12a", "1%2F2", "-1", "+1", "99999999999999999999", "9999999999999999999"] {
            #expect(address("https://github.com/example/app/pull/\(id)", .pull) == nil, "\(id)")
            #expect(address("https://github.com/example/app/actions/runs/\(id)", .pipeline) == nil, "\(id)")
            #expect(address("https://\(azure)/example/Widgets/_git/widget/pullrequest/\(id)", .pull) == nil, "\(id)")
            #expect(address("https://\(azure)/example/Widgets/_build/results?buildId=\(id)", .pipeline) == nil, "\(id)")
        }
    }

    @Test func aBuildWithoutAnIdCannotBeReadAlone() {
        #expect(address("https://\(azure)/example/Widgets/_build/results", .pipeline) == nil)
        #expect(address("https://\(azure)/example/Widgets/_build/results?buildId=x", .pipeline) == nil)
    }

    @Test func aBadCommitHashNamesNothing() {
        for sha in ["abc12", "zzzzzzz", "abcdef%2F1", String(repeating: "a", count: 41), "abcdef1/../x"] {
            #expect(address("https://github.com/example/app/commit/\(sha)", .commit) == nil, "\(sha)")
            #expect(address("https://\(azure)/example/Widgets/_git/widget/commit/\(sha)", .commit) == nil, "\(sha)")
        }
        #expect(address("https://github.com/example/app/commit/\(String(repeating: "a", count: 40))", .commit) != nil)
    }

    // MARK: Addresses of the wrong shape

    @Test func aUserPasswordPortOrPlainHttpNamesNothing() {
        #expect(address("https://user@github.com/example/app/pull/12", .pull) == nil)
        #expect(address("https://user:secret@github.com/example/app/pull/12", .pull) == nil)
        #expect(address("https://github.com:8443/example/app/pull/12", .pull) == nil)
        #expect(address("http://github.com/example/app/pull/12", .pull) == nil)
        #expect(address("https://user@\(azure)/example/Widgets/_git/widget/pullrequest/5", .pull) == nil)
        #expect(address("https://\(azure):8443/example/Widgets/_git/widget/pullrequest/5", .pull) == nil)
        #expect(address("http://\(azure)/example/Widgets/_git/widget/pullrequest/5", .pull) == nil)
    }

    @Test func anAddressOfAnotherKindOrHostNamesNothing() {
        #expect(address("https://github.com/example/app/pull/12", .commit) == nil)
        #expect(address("https://example.com/example/app/pull/12", .pull) == nil)
    }

    @Test func extraPartsAfterTheItemNameNothing() {
        #expect(address("https://\(azure)/example/Widgets/_git/widget/pullrequest/5/x", .pull) == nil)
        #expect(address("https://github.com/example/app/commit/abcdef1/x", .commit) == nil)
    }
}
