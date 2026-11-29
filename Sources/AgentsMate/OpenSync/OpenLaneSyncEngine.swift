import Foundation

/// What a Mac keeps of its replica between launches, so a hub that cannot be
/// reached still leaves the last good copy to work from.
public struct OpenLaneSnapshot: Codable, Equatable, Sendable {
    public var version = 1
    public var actor: String
    public var set: OpenLaneSet
    public var seenOpen: [String]
    public var appliedSelection: OpenLaneStamp?
    public var unpublished: Bool
    public var contacted: Bool
    public var syncedCounter: UInt64 = 0

    public init(_ replica: OpenLaneReplica) {
        actor = replica.actor; set = replica.set; seenOpen = replica.seenOpen.sorted()
        appliedSelection = replica.appliedSelection; unpublished = replica.unpublished; contacted = replica.contacted
        syncedCounter = replica.syncedCounter
    }

    public var replica: OpenLaneReplica? {
        OpenLaneReplica(actor: actor, set: set, seenOpen: Set(seenOpen), appliedSelection: appliedSelection,
                        unpublished: unpublished, contacted: contacted, syncedCounter: syncedCounter)
    }
}

public protocol OpenLaneCache: Sendable {
    /// The last saved snapshot, nil when there is none or it is unreadable.
    func load() -> OpenLaneSnapshot?
    func save(_ snapshot: OpenLaneSnapshot) throws
}

/// The snapshot as a private file under the app's caches folder.
public struct FileOpenLaneCache: OpenLaneCache {
    public var file: URL
    public init(file: URL) { self.file = file }

    public func load() -> OpenLaneSnapshot? {
        guard let data = try? Data(contentsOf: file), data.count <= OpenLaneSet.maximumBytes * 2 else { return nil }
        return try? JSONDecoder().decode(OpenLaneSnapshot.self, from: data)
    }

    public func save(_ snapshot: OpenLaneSnapshot) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: file, options: .atomic)
        chmod(file.path, 0o600)
    }
}

/// One round with the hub: read its set, merge it into the replica, write
/// the merge back when it differs, and save the replica. It is a plain
/// function of its inputs (transport, cache and clock are all injected), makes
/// no attach and touches no lane.
public struct OpenLaneSyncEngine: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// Merged; `wrote` says whether the hub's file changed.
        case synced(wrote: Bool)
        /// The hub could not be reached. The replica is as it was, and the last
        /// good copy stands; nothing was read as empty.
        case offline(String)
        /// The hub's file is there but is not a usable set (corrupt, too large,
        /// not JSON). It is left alone, and the replica is as it was.
        case unreadable(String)
        /// A newer version wrote the file: it is read and merged, never written.
        case readOnly
        /// Another Mac kept changing the file; try again later.
        case contended
    }

    public var transport: any OpenLaneTransport
    public var cache: (any OpenLaneCache)?
    public var maximumAttempts = 4

    public init(transport: any OpenLaneTransport, cache: (any OpenLaneCache)? = nil) {
        self.transport = transport
        self.cache = cache
    }

    /// `seed` runs once, on this Mac's first contact with the hub, after the
    /// hub's set is in, and may only add records.
    public func sync(_ replica: inout OpenLaneReplica, now: Date,
                     seed: ((inout OpenLaneReplica) -> Void)? = nil) -> Outcome {
        var outcome = Outcome.contended
        var seeded = false
        var setAside = false
        for _ in 0..<maximumAttempts {
            var raw: Data?
            var tooLarge = false
            do { raw = try transport.read() }
            catch let error as OpenLaneStorageError where error.isTooLarge { raw = nil; tooLarge = true }
            catch { return .offline("\(error)") }
            var remote = OpenLaneSet()
            var unreadable: String?
            if tooLarge {
                unreadable = "too large"
            } else if let raw {
                do { remote = try OpenLaneSet.decode(raw, knownCounter: replica.set.highestCounter) }
                catch { unreadable = "\(error)" }
            }
            if let unreadable {
                // A file that is empty, corrupt, too large or with an impossible counter blocks every Mac for
                // good, so it is moved aside (never deleted) once, and this Mac's own set reseeds the hub
                // additively. Another Mac does the same from its own copy, so no one's opens are dropped.
                guard !setAside else { return .unreadable(unreadable) }
                do { _ = try transport.setAside(expected: tooLarge ? nil : raw) } catch { return .offline("\(error)") }
                setAside = true
                continue
            }
            replica.merge(remote: remote)
            if !replica.contacted {
                if !seeded, let seed { seed(&replica); seeded = true }
                replica.markContacted()
            }
            let merged = replica.set.compacted(now: now)
            if remote.isNewerThanKnown {
                save(replica)
                return .readOnly
            }
            let bytes: Data
            do { bytes = try merged.encoded() } catch { return .unreadable("\(error)") }
            if let raw, let current = try? OpenLaneSet.decode(raw), current == merged || raw == bytes {
                replica.adopt(merged)
                replica.published()
                save(replica)
                return .synced(wrote: false)
            }
            if raw == nil, merged.count == 0, merged.selection == nil {
                replica.adopt(merged)
                save(replica)
                return .synced(wrote: false)
            }
            do {
                if try transport.write(bytes, replacing: raw) {
                    replica.adopt(merged)
                    replica.published()
                    save(replica)
                    return .synced(wrote: true)
                }
            } catch { return .offline("\(error)") }
            outcome = .contended
        }
        save(replica)
        return outcome
    }

    /// Save the replica at once: call it right after Rod's change, so a
    /// SIGKILL a second later still leaves the change to publish.
    public func persist(_ replica: OpenLaneReplica) { save(replica) }

    private func save(_ replica: OpenLaneReplica) {
        try? cache?.save(OpenLaneSnapshot(replica))
    }
}

extension OpenLaneReplica {
    /// Replace the set with its compacted merge.
    mutating func adopt(_ set: OpenLaneSet) { self.replaceSet(set) }
}
