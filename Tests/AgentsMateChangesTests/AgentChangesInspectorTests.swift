@testable import AgentsMate
@testable import AgentsMateChanges
import DevMateGit
import DevMateUI
import Foundation
import XCTest

final class AgentChangesInspectorTests: XCTestCase {
    private func context(_ host: LaneInspectorHost, folder: String? = "/Users/example/repo") -> LaneInspectorContext {
        LaneInspectorContext(laneID: "one", title: "One", folder: folder, host: host, hostPlatform: "mac", branch: nil,
                             pullRequest: nil, turnEndedAt: nil)
    }

    func testThisMacReadsTheFolderHereAndARemoteLaneReadsItOverSSH() {
        XCTAssertEqual(AgentChangesColumn.checkout(for: context(.thisMac), connectionOptions: []),
                       .thisMac(folder: "/Users/example/repo"))
        let remote = AgentChangesColumn.checkout(for: context(.remote("laptop")), connectionOptions: ["-o", "ControlMaster=no"])
        XCTAssertEqual(remote, .remote(RemoteCheckout(alias: "laptop", folder: "/Users/example/repo", displayName: "laptop",
                                                      connectionOptions: ["-o", "ControlMaster=no"])))
    }

    func testAnUnconfirmedPlaceOrUnsafeValueIsNeverRead() {
        XCTAssertNil(AgentChangesColumn.checkout(for: context(.unknown), connectionOptions: []))
        XCTAssertNil(AgentChangesColumn.checkout(for: context(.thisMac, folder: nil), connectionOptions: []))
        XCTAssertNil(AgentChangesColumn.checkout(for: context(.remote("-oProxyCommand=x")), connectionOptions: []))
        XCTAssertNil(AgentChangesColumn.checkout(for: context(.remote("user@laptop")), connectionOptions: []))
        XCTAssertNil(AgentChangesColumn.checkout(for: context(.remote("laptop"), folder: "relative"), connectionOptions: []))
    }

    func testTheColumnLeavesTheListAndATerminal() {
        let reserved = AgentChangesWidth.reserved(listWidth: 360)
        XCTAssertEqual(reserved, 841)
        XCTAssertEqual(TrailingColumnWidth.defaultWidth(container: 1400, minimum: AgentChangesWidth.minimum, reserved: reserved), 558,
                       "wide enough to read a diff in a 1400 point window")
        XCTAssertEqual(AgentChangesWidth.minimum, 320)
    }

    func testPullRequestAddressTakesOnlyGitHubPullRequests() {
        let link = PullRequestAddress(URL(string: "https://github.com/example-owner/example.repo/pull/42")!)
        XCTAssertEqual(link?.owner, "example-owner")
        XCTAssertEqual(link?.repo, "example.repo")
        XCTAssertEqual(link?.number, 42)
        for text in ["http://github.com/a/b/pull/1", "https://github.com.evil/a/b/pull/1", "https://github.com/a/b/issues/1",
                     "https://github.com/-a/b/pull/1x", "https://github.com/a/../pull/1", "https://x@github.com/a/b/pull/1"] {
            XCTAssertNil(PullRequestAddress(URL(string: text)!), text)
        }
    }

    func testChecksAreReadAgainAfterATurnEnds() {
        let read = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(PullRequestChecksCache.isFresh(read, now: read.addingTimeInterval(60), notBefore: nil))
        XCTAssertFalse(PullRequestChecksCache.isFresh(read, now: read.addingTimeInterval(200), notBefore: nil))
        XCTAssertFalse(PullRequestChecksCache.isFresh(read, now: read.addingTimeInterval(10), notBefore: read.addingTimeInterval(5)))
    }

    func testMenuCommandClaimsItsShortcutOnlyWhileEnabled() {
        XCTAssertNil(AgentChangesMenuItem.shortcut(enabled: false))
        let shortcut = AgentChangesMenuItem.shortcut(enabled: true)
        XCTAssertEqual(shortcut?.key, "i")
        XCTAssertEqual(shortcut?.modifiers, [.command, .option])
    }
}
