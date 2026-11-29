import Foundation

/// What a Mac keeps of its replica between launches, so a hub that cannot be
/// reached still leaves the last good copy and the person's unsent actions.
public struct OpenLaneSnapshot: Codable, Equatable, Sendable {
    public var version = 1
    public var installID: String
    public var board: OpenLaneBoard
    public var queue: [OpenLaneBoard.Action]
    public var confirmed: [String: UInt64]
    public var appliedSelectionN: UInt64?
    public var contacted: Bool
    public var knownEpoch: String?
    public var knownRevision: UInt64
    public var needsSeed: Bool
    public var openedByPerson: Set<String>

    public init(_ replica: OpenLaneReplica) {
        installID = replica.installID; board = replica.board; queue = replica.queue; confirmed = replica.confirmed
        appliedSelectionN = replica.appliedSelectionN; contacted = replica.contacted
        knownEpoch = replica.knownEpoch; knownRevision = replica.knownRevision; needsSeed = replica.needsSeed; openedByPerson = replica.openedByPerson
    }

    private enum CodingKeys: String, CodingKey { case version, installID, board, queue, confirmed, appliedSelectionN, contacted, knownEpoch, knownRevision, needsSeed, openedByPerson }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        installID = try c.decode(String.self, forKey: .installID); board = try c.decode(OpenLaneBoard.self, forKey: .board)
        queue = try c.decode([OpenLaneBoard.Action].self, forKey: .queue); confirmed = try c.decode([String: UInt64].self, forKey: .confirmed)
        appliedSelectionN = try c.decodeIfPresent(UInt64.self, forKey: .appliedSelectionN); contacted = try c.decode(Bool.self, forKey: .contacted)
        // A snapshot from before these fields: what it had read is the board it saved.
        let older = !c.contains(.knownRevision)
        knownEpoch = older ? (contacted ? board.epoch : nil) : try c.decodeIfPresent(String.self, forKey: .knownEpoch)
        knownRevision = older ? (contacted ? board.revision : 0) : try c.decode(UInt64.self, forKey: .knownRevision)
        needsSeed = try c.decodeIfPresent(Bool.self, forKey: .needsSeed) ?? false
        openedByPerson = Set(try c.decodeIfPresent([String].self, forKey: .openedByPerson) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version); try c.encode(installID, forKey: .installID); try c.encode(board, forKey: .board)
        try c.encode(queue, forKey: .queue); try c.encode(confirmed, forKey: .confirmed)
        try c.encodeIfPresent(appliedSelectionN, forKey: .appliedSelectionN); try c.encode(contacted, forKey: .contacted)
        try c.encodeIfPresent(knownEpoch, forKey: .knownEpoch); try c.encode(knownRevision, forKey: .knownRevision)
        try c.encode(needsSeed, forKey: .needsSeed); try c.encode(openedByPerson.sorted(), forKey: .openedByPerson)
    }

    public var replica: OpenLaneReplica? {
        OpenLaneReplica(actor: installID, board: board, queue: queue, confirmed: confirmed,
                        appliedSelectionN: appliedSelectionN, contacted: contacted, knownEpoch: knownEpoch, knownRevision: knownRevision, needsSeed: needsSeed, openedByPerson: openedByPerson)
    }
}

public protocol OpenLaneCache: Sendable {
    /// The last saved snapshot, nil when there is none or it is unreadable.
    func load() -> OpenLaneSnapshot?
    func save(_ snapshot: OpenLaneSnapshot) throws
}

/// The one place a cache is saved through while sharing can be turned off. A round saves under the generation it
/// started in; turning sharing off advances the generation and writes the cleared snapshot under the same lock, so a
/// save from a round still running cannot land after it, and the check and the save cannot be split by the disable.
public final class OpenLaneCacheGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private let base: any OpenLaneCache

    public init(base: any OpenLaneCache) { self.base = base }

    public var current: UInt64 { lock.withLock { generation } }

    /// A cache for a round that starts now: it saves only while the generation is still this one.
    public func cache() -> GuardedOpenLaneCache { GuardedOpenLaneCache(gate: self, generation: current) }

    func save(_ snapshot: OpenLaneSnapshot, generation round: UInt64) throws {
        try lock.withLock {
            guard round == generation else { return }
            try base.save(snapshot)
        }
    }

    /// Sharing was turned off: from here no save made under an earlier generation lands. No I/O, so it can run on the main
    /// actor; what is saved next (the cleared snapshot) is a save of the new generation.
    @discardableResult
    public func advance() -> UInt64 { lock.withLock { generation &+= 1; return generation } }

    /// Sharing was turned off: from here no round started earlier saves, and `cleared` is what stays.
    @discardableResult
    public func disable(saving cleared: OpenLaneSnapshot?) throws -> UInt64 {
        try lock.withLock {
            generation &+= 1
            if let cleared { try base.save(cleared) }
            return generation
        }
    }

    public func load() -> OpenLaneSnapshot? { lock.withLock { base.load() } }
}

/// A cache bound to the generation a round started in.
public struct GuardedOpenLaneCache: OpenLaneCache {
    let gate: OpenLaneCacheGate
    let generation: UInt64
    public func load() -> OpenLaneSnapshot? { gate.load() }
    public func save(_ snapshot: OpenLaneSnapshot) throws { try gate.save(snapshot, generation: generation) }
}

/// The snapshot as a private file under the app's caches folder.
public struct FileOpenLaneCache: OpenLaneCache {
    public var file: URL
    public init(file: URL) { self.file = file }

    public func load() -> OpenLaneSnapshot? {
        guard let data = try? Data(contentsOf: file), data.count <= OpenLaneBoard.maximumBytes * 4 else { return nil }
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

/// One round with the hub: read its board, apply this Mac's unsent actions to it,
/// write it back if it still holds what was read, and save the replica. It is a
/// plain function of its inputs (transport, cache and clock are all injected),
/// makes no attach and touches no lane.
///
/// A hub file that is empty, corrupt, too large, implausible or from a newer
/// version is never moved, repaired or overwritten: the round pauses, this Mac's
/// actions stay queued, and what it does locally carries on.
public struct OpenLaneSyncEngine: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// Done; `wrote` says whether the hub's file changed.
        case synced(wrote: Bool)
        /// The hub could not be reached. The replica is as it was, and the last good copy stands.
        case offline(String)
        /// The hub's file is there but is not one to act on (corrupt, too large, implausible, or no room
        /// for the actions). It is left alone, and so is the replica; recovering it is the person's.
        case paused(String)
        /// A newer version wrote the file: it is read, never written.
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

    /// `seed` runs on this Mac's first contact with the hub, and again if the file has gone missing,
    /// and may only add opens.
    public func sync(_ replica: inout OpenLaneReplica, now: Date, seed: ((inout OpenLaneReplica) -> Void)? = nil, canWrite: (@Sendable () -> Bool)? = nil,
                     cache roundCache: (any OpenLaneCache)? = nil) -> Outcome {
        let cache = roundCache ?? self.cache
        var seeded = false
        let firstContact = !replica.contacted
        for _ in 0..<maximumAttempts {
            let raw: Data?
            do { raw = try transport.read() }
            catch let error as OpenLaneStorageError where error.isTooLarge { return .paused("too large") }
            catch { return .offline("\(error)") }
            var hub = OpenLaneBoard()
            if let raw {
                do { hub = try OpenLaneBoard.decode(raw) } catch { return .paused("\(error)") }
                // A replaced file is never taken as a continuation, in a newer format or not.
                if hub.isNewerThanKnown {
                    replica.take(hub)
                    save(replica, to: cache)
                    return .readOnly
                }
            } else if replica.contacted, !replica.confirmed.isEmpty || replica.board.revision > 0 {
                // The file is gone, which says nothing about a lane being closed: no view is closed for it,
                // and it is made again from what this Mac has open.
                replica.hubWasMissing()
                seeded = false
            }
            // At the revision limit nothing can be written, and "nothing to change" must not be read from that:
            // pause before anything is absorbed or confirmed, so the queue stays as it is.
            guard hub.canBeChanged || replica.queue.isEmpty else { return .paused("revision limit") }
            // A file that went backwards, was restored, or is another file says nothing about a lane being closed:
            // the old board is dropped (no view closes for it), the new one is read afresh, and what this Mac has open
            // is added to it.
            if raw != nil { replica.take(hub) }
            if !seeded, firstContact || raw == nil || replica.needsSeed {
                seed?(&replica)
                replica.seeded()
                seeded = true
            }
            var next = hub
            let changed = next.replay(replica.queue)
            if !changed {
                if raw != nil { replica.confirm(written: hub) } else { replica.contactedWithoutFile() }
                save(replica, to: cache)
                return .synced(wrote: false)
            }
            let bytes: Data
            do { bytes = try next.encoded() } catch { return .paused("no room: \(error)") }
            // Asked again right before the write: sharing turned off while this round ran writes nothing.
            guard canWrite?() ?? true else { return .paused("sharing is off") }
            do {
                if try transport.write(bytes, replacing: raw) {
                    replica.confirm(written: next)
                    save(replica, to: cache)
                    return .synced(wrote: true)
                }
            } catch { return .offline("\(error)") }
        }
        save(replica, to: cache)
        return .contended
    }

    /// Save the replica at once: call it right after the person's change, so a
    /// SIGKILL a second later still leaves the change to publish.
    public func persist(_ replica: OpenLaneReplica) { save(replica) }

    private func save(_ replica: OpenLaneReplica, to cache: (any OpenLaneCache)? = nil) {
        try? (cache ?? self.cache)?.save(OpenLaneSnapshot(replica))
    }
}

extension OpenLaneReplica {
    /// The hub has no file and this Mac has nothing to put in one.
    mutating func contactedWithoutFile() { take(OpenLaneBoard()) }
}
