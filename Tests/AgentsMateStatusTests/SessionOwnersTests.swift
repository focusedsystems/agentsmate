import XCTest
@testable import AgentsMateStatus

final class SessionOwnersTests: XCTestCase {
    private func temporaryFile() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("owners-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("agentsmate/session-owner.json")
    }

    private let keys = SessionOwners.Keys(sessionIDs: ["s1"], tmuxName: "lane-a", folder: "/work/repo")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testAClaimIsReadBackAndTheLastClaimWins() {
        let file = temporaryFile()
        XCTAssertTrue(SessionOwners.claim(keys, app: "app.a", at: now, in: file))
        XCTAssertEqual(SessionOwners.load(file, now: now).owner(for: keys, now: now)?.app, "app.a")
        XCTAssertTrue(SessionOwners.claim(keys, app: "app.b", at: now.addingTimeInterval(5), in: file))
        XCTAssertEqual(SessionOwners.load(file, now: now.addingTimeInterval(5)).owner(for: keys, now: now.addingTimeInterval(5))?.app, "app.b")
    }

    func testTheFileIsPrivateAndItsFolderToo() throws {
        let file = temporaryFile()
        SessionOwners.claim(keys, app: "app.a", in: file)
        let mode = { (url: URL) in try (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.uint16Value }
        XCTAssertEqual(try mode(file), 0o600)
        XCTAssertEqual(try mode(file.deletingLastPathComponent()), 0o700)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        XCTAssertFalse(leftovers.contains { $0.hasSuffix(".tmp") }, "the temporary file is renamed away")
    }

    func testAClaimByAnUninstalledAppIsIgnored() {
        let file = temporaryFile()
        SessionOwners.claim(keys, app: "app.gone", at: now, in: file)
        SessionOwners.claim(keys, app: "app.here", created: true, at: now.addingTimeInterval(-60), in: file)
        let snapshot = SessionOwners.load(file, now: now).ignoring { $0 != "app.gone" }
        XCTAssertEqual(snapshot.owner(for: keys, now: now)?.app, "app.here", "the older claim by an installed app stands")
        let onlyGone = SessionOwners.Snapshot(entries: ["s1": .init(app: "app.here", at: now, createdBy: "app.gone")])
            .ignoring { $0 != "app.gone" }
        XCTAssertNil(onlyGone.creator(for: keys), "an uninstalled creator is dropped")
        XCTAssertEqual(onlyGone.owner(for: keys, now: now)?.app, "app.here")
        let decision = SessionOwners.decide(keys: keys, me: "app.me", isShared: true,
                                            snapshot: SessionOwners.load(file, now: now).ignoring { $0 != "app.gone" },
                                            peers: { self.index(own: ["app.gone"]) }, now: now)
        XCTAssertNotEqual(decision.owner, "app.gone")
    }

    func testTwoSessionsKeepTheirOwnClaims() {
        let file = temporaryFile()
        let other = SessionOwners.Keys(sessionIDs: ["s2"])
        SessionOwners.claim(keys, app: "app.a", at: now, in: file)
        SessionOwners.claim(other, app: "app.b", at: now, in: file)
        let snapshot = SessionOwners.load(file, now: now)
        XCTAssertEqual(snapshot.owner(for: keys, now: now)?.app, "app.a")
        XCTAssertEqual(snapshot.owner(for: other, now: now)?.app, "app.b")
    }

    func testAFolderIsAKeyOnlyWhenNothingElseNamesTheSession() {
        XCTAssertEqual(SessionOwners.Keys(sessionIDs: [nil], tmuxName: nil, folder: "/w").all, ["/w"])
        XCTAssertEqual(SessionOwners.Keys(sessionIDs: ["a", "a", nil], tmuxName: "t", folder: "/w").all, ["a", "t"])
        XCTAssertTrue(SessionOwners.Keys().isEmpty)
    }

    func testACorruptFileCountsAsEmptyAndIsReplacedByTheNextClaim() throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        for text in ["", "not json", "[1,2]", "{\"s1\": 4}", "{\"s1\": {\"app\": \"\", \"at\": \"2026-01-01T00:00:00Z\"}}",
                     "{\"s1\": {\"app\": \"app.a\", \"at\": \"yesterday\"}}"] {
            try Data(text.utf8).write(to: file)
            chmod(file.path, 0o600)
            XCTAssertEqual(SessionOwners.load(file, now: now).entries, [:], text)
        }
        try Data("not json".utf8).write(to: file)
        chmod(file.path, 0o600)
        XCTAssertTrue(SessionOwners.claim(keys, app: "app.b", at: now, in: file))
        XCTAssertEqual(SessionOwners.load(file, now: now).owner(for: keys, now: now)?.app, "app.b")
    }

    func testOneBadEntryDoesNotHideTheGoodOnes() throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let good = "{\"s1\": {\"app\": \"app.a\", \"at\": \"2027-01-15T08:00:00Z\"}, \"s2\": \"junk\"}"
        try Data(good.utf8).write(to: file)
        chmod(file.path, 0o600)
        let at = ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!
        XCTAssertEqual(SessionOwners.load(file, now: at).entries.keys.sorted(), ["s1"])
    }

    func testAFileOthersCanWriteIsIgnored() {
        let file = temporaryFile()
        SessionOwners.claim(keys, app: "app.a", at: now, in: file)
        XCTAssertEqual(SessionOwners.load(file, now: now).entries.count, 2)
        for mode: mode_t in [0o666, 0o664, 0o620, 0o602] {
            chmod(file.path, mode)
            XCTAssertEqual(SessionOwners.load(file, now: now).entries, [:], String(mode, radix: 8))
        }
        chmod(file.path, 0o644)
        XCTAssertEqual(SessionOwners.load(file, now: now).entries.count, 2, "readable by others is fine; writable is not")
    }

    func testASymlinkIsNotFollowed() throws {
        let file = temporaryFile()
        SessionOwners.claim(keys, app: "app.a", at: now, in: file)
        let link = file.deletingLastPathComponent().appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(SessionOwners.load(link, now: now).entries, [:])
    }

    func testAnOldClaimStopsCountingAndAnAncientOneIsDropped() {
        let file = temporaryFile()
        SessionOwners.claim(keys, app: "app.a", created: true, at: now, in: file)
        let later = now.addingTimeInterval(SessionOwners.ownerMaxAge + 60)
        let snapshot = SessionOwners.load(file, now: later)
        XCTAssertNil(snapshot.owner(for: keys, now: later))
        XCTAssertEqual(snapshot.creator(for: keys), "app.a", "the creator outlives the claim")
        XCTAssertEqual(SessionOwners.load(file, now: now.addingTimeInterval(SessionOwners.entryMaxAge + 60)).entries, [:])
        XCTAssertNil(SessionOwners.load(file, now: now.addingTimeInterval(-3600)).owner(for: keys, now: now.addingTimeInterval(-3600)),
                     "a claim from the future is not believed")
    }

    func testTheCreatorIsKeptWhenAnotherAppTakesOver() {
        let file = temporaryFile()
        SessionOwners.claim(keys, app: "app.a", created: true, at: now, in: file)
        SessionOwners.claim(keys, app: "app.b", at: now.addingTimeInterval(10), in: file)
        let snapshot = SessionOwners.load(file, now: now.addingTimeInterval(10))
        XCTAssertEqual(snapshot.owner(for: keys, now: now.addingTimeInterval(10))?.app, "app.b")
        XCTAssertEqual(snapshot.creator(for: keys), "app.a")
    }

    func testFallbackOrder() {
        let none = SessionOwners.Snapshot()
        let peers = { self.index(own: ["app.c", "app.b"]) }
        // A lane that is not shared is this app's, whatever the file says.
        let recorded = SessionOwners.Snapshot(entries: ["s1": .init(app: "app.z", at: now, createdBy: "app.y")])
        XCTAssertEqual(SessionOwners.decide(keys: keys, me: "app.m", isShared: false, snapshot: recorded, peers: peers, now: now),
                       .init(owner: "app.m", reason: .unshared))
        // The app the person last worked in.
        XCTAssertEqual(SessionOwners.decide(keys: keys, me: "app.m", isShared: true, snapshot: recorded, peers: peers, now: now),
                       .init(owner: "app.z", reason: .recorded))
        // No claim: the app that created it.
        let created = SessionOwners.Snapshot(entries: ["s1": .init(app: "app.z", at: now.addingTimeInterval(-SessionOwners.ownerMaxAge - 1), createdBy: "app.y")])
        XCTAssertEqual(SessionOwners.decide(keys: keys, me: "app.m", isShared: true, snapshot: created, peers: peers, now: now),
                       .init(owner: "app.y", reason: .creator))
        // Nothing at all: the lowest bundle id, this app's included.
        XCTAssertEqual(SessionOwners.decide(keys: keys, me: "app.m", isShared: true, snapshot: none, peers: peers, now: now),
                       .init(owner: "app.b", reason: .tieBreak))
        XCTAssertEqual(SessionOwners.decide(keys: keys, me: "app.a", isShared: true, snapshot: none, peers: peers, now: now),
                       .init(owner: "app.a", reason: .tieBreak))
        XCTAssertEqual(SessionOwners.decide(keys: keys, me: "app.m", isShared: true, snapshot: none, peers: { .init() }, now: now).owner, "app.m")
    }

    func testAnOwnerThatIsNotRunningIsPassedOver() {
        let peers = { self.index(own: ["app.c", "app.b"]) }
        let entry = SessionOwners.Entry(app: "app.z", at: now, createdBy: "app.y")
        let snapshot = SessionOwners.Snapshot(entries: ["s1": entry])
        func decide(_ running: Set<String>) -> SessionOwners.Decision {
            SessionOwners.decide(keys: keys, me: "app.m", isShared: true, snapshot: snapshot, peers: peers,
                                 isRunning: { running.contains($0) }, now: now)
        }
        XCTAssertEqual(decide(["app.z", "app.y"]), .init(owner: "app.z", reason: .recorded))
        XCTAssertEqual(decide(["app.y", "app.b"]), .init(owner: "app.y", reason: .creator), "owner closed: the creator")
        XCTAssertEqual(decide(["app.c", "app.b"]), .init(owner: "app.b", reason: .tieBreak), "both closed: lowest running id")
        XCTAssertEqual(decide([]), .init(owner: "app.m", reason: .tieBreak), "nothing else running: this app")
    }

    func testPeersAreTheOtherAppsListingTheSession() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("peers-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let environment = ["XDG_STATE_HOME": home.path]
        for (app, session) in [("app.a", "s1"), ("app.b", "s1"), ("app.c", "s9")] {
            let row = DisplayedExport.Row(title: "t", laneID: "l", backend: "tmux", sessionID: session, state: .working)
            var export = DisplayedExport(app: .init(bundleID: app), rows: [row])
            export.writtenAt = Date()
            try DisplayedExport.write(try export.encoded(), to: DisplayedExport.standardURL(bundleID: app, environment: environment))
        }
        let index = SessionOwners.peerIndex(excluding: "app.a", environment: environment)
        XCTAssertEqual(index.apps(listing: .init(sessionIDs: ["s1"])), ["app.b"])
        XCTAssertEqual(index.apps(listing: .init(sessionIDs: ["s9"])), ["app.c"])
    }

    /// What other apps list for the session `s1`, written just now.
    private func index(own: [String] = [], found: [String] = [], neither: [String] = [], key: String = "s1", writtenAt: Date? = nil)
        -> SessionOwners.PeerIndex {
        var index = SessionOwners.PeerIndex()
        for app in own { index.add(app, own: [key], writtenAt: writtenAt ?? now) }
        for app in found { index.add(app, own: [], found: [key], writtenAt: writtenAt ?? now) }
        for app in neither { index.add(app, own: ["another"], writtenAt: writtenAt ?? now) }
        return index
    }

    private let fullID = "ab12cd34-0000-4000-8000-000000000001"

    func testTwoClaimsUnderTheShortAndTheFullIDSettleOnOneApp() {
        // app.found claimed the short id last, but only found the session; app.own has a row for it and an older claim.
        let snapshot = SessionOwners.Snapshot(entries: ["ab12cd34": .init(app: "app.found", at: now),
                                                        fullID: .init(app: "app.own", at: now.addingTimeInterval(-9 * 24 * 3600))])
        for ids in [["ab12cd34"], [fullID], ["ab12cd34", fullID]] {
            let keys = SessionOwners.Keys(sessionIDs: ids)
            XCTAssertEqual(SessionOwners.decide(keys: keys, me: "app.own", isShared: true, listing: .own, snapshot: snapshot,
                                                peers: { self.index(found: ["app.found"], key: "ab12cd34") }, now: now).owner, "app.own")
            XCTAssertEqual(SessionOwners.decide(keys: keys, me: "app.found", isShared: true, listing: .found, snapshot: snapshot,
                                                peers: { self.index(own: ["app.own"], key: self.fullID) }, now: now).owner, "app.own")
        }
    }

    func testAClaimByAnAppThatNoLongerListsTheSessionDoesNotSilenceTheOneThatDoes() {
        let claimed = now.addingTimeInterval(-3600)
        let snapshot = SessionOwners.Snapshot(entries: ["s1": .init(app: "app.gone", at: claimed, createdBy: "app.gone")])
        func owner(_ peers: SessionOwners.PeerIndex, _ listing: SessionOwners.Listing = .found) -> String {
            SessionOwners.decide(keys: keys, me: "app.me", isShared: true, listing: listing, snapshot: snapshot, peers: { peers }, now: now).owner
        }
        XCTAssertEqual(owner(index(neither: ["app.gone"])), "app.me")
        XCTAssertEqual(owner(index(neither: ["app.gone"]), .own), "app.me")
        XCTAssertEqual(owner(index()), "app.gone", "an app that has not said what it lists keeps its claim")
        XCTAssertEqual(owner(index(own: ["app.gone"])), "app.gone")
        XCTAssertEqual(owner(index(found: ["app.gone"])), "app.gone", "both only found it: the one that worked in it")
    }

    func testAClaimJustMadeStandsUntilItsAppHasWrittenWhatItLists() {
        let snapshot = SessionOwners.Snapshot(entries: ["s1": .init(app: "app.new", at: now)])
        func owner(after seconds: TimeInterval) -> String {
            SessionOwners.decide(keys: keys, me: "app.me", isShared: true, snapshot: snapshot,
                                 peers: { self.index(neither: ["app.new"], writtenAt: self.now.addingTimeInterval(-5)) },
                                 now: now.addingTimeInterval(seconds)).owner
        }
        XCTAssertEqual(owner(after: 1), "app.new")
        XCTAssertEqual(owner(after: SessionOwners.exportGrace + 1), "app.me")
    }

    /// Every app that lists a session names the same owner, whatever the claims and whoever lists it how.
    func testEveryAppNamesTheSameOwner() {
        let apps = ["app.a", "app.b", "app.c"]
        let listings: [SessionOwners.Listing] = [.none, .found, .own]
        let claims: [String?] = [nil] + apps
        for la in listings { for lb in listings { for lc in listings { for short in claims { for full in claims { for creator in claims {
            let how = [la, lb, lc]
            var entries: [String: SessionOwners.Entry] = [:]
            if let short { entries["ab12cd34"] = .init(app: short, at: now.addingTimeInterval(-600)) }
            if let full { entries[fullID] = .init(app: full, at: now.addingTimeInterval(-1200), createdBy: creator) }
            var owners = Set<String>()
            for (me, listing) in zip(apps, how) where listing != .none {
                var index = SessionOwners.PeerIndex()
                for (app, other) in zip(apps, how) where app != me {
                    index.add(app, own: other == .own ? [fullID] : [], found: other == .found ? ["ab12cd34"] : [], writtenAt: now)
                }
                let ids = listing == .own ? [fullID] : ["ab12cd34"]
                owners.insert(SessionOwners.decide(keys: .init(sessionIDs: ids), me: me, isShared: true, listing: listing,
                                                   snapshot: .init(entries: entries), peers: { index }, now: now).owner)
            }
            guard how.contains(where: { $0 != .none }) else { continue }
            XCTAssertEqual(owners.count, 1, "\(how) \(entries)")
            if let owner = owners.first, let at = apps.firstIndex(of: owner) { XCTAssertEqual(how[at], how.max(), "an app that lists it best") }
        } } } } } }
    }

    func testOnlyARandomIDHasAShortForm() {
        XCTAssertEqual(SessionOwners.shortID(of: fullID), "ab12cd34")
        XCTAssertNil(SessionOwners.shortID(of: "01a2c4a4-ec7a-78d2-814e-000000000001"), "a time-ordered id shares its start with others")
        XCTAssertNil(SessionOwners.shortID(of: "ab12cd34"))
        XCTAssertNil(SessionOwners.shortID(of: "lane-with-a-name-thirty-six-long-4xx"))
    }

    func testAFileFromBeforeTheKeysIsReadFromItsRows() {
        let rows = [DisplayedExport.Row(title: "t", laneID: "l", backend: "tmux", sessionID: "s1", state: .working),
                    DisplayedExport.Row(title: "f", laneID: DisplayedExport.foundLanePrefix + "x", backend: "claude-bg", sessionID: "s2", state: .idle)]
        XCTAssertEqual(DisplayedExport.SessionKeys(rows: rows), .init(own: ["s1"], found: ["s2"]))
    }

    func testOwnerAppIsAdditiveInTheDisplayedExport() throws {
        let row = DisplayedExport.Row(title: "t", laneID: "l", backend: "tmux", state: .working, ownerApp: "app.a")
        let text = String(decoding: try DisplayedExport(app: .init(bundleID: "app.a"), rows: [row]).encoded(), as: UTF8.self)
        XCTAssertTrue(text.contains("\"owner_app\" : \"app.a\""))
        let old = text.replacingOccurrences(of: "\"owner_app\" : \"app.a\",", with: "").replacingOccurrences(of: ",\n      \"owner_app\" : \"app.a\"", with: "")
        XCTAssertFalse(old.contains("owner_app"))
        XCTAssertNil(try DisplayedExport.decoder.decode(DisplayedExport.self, from: Data(old.utf8)).rows.first?.ownerApp)
    }
}
