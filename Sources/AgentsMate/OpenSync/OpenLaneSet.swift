import Foundation

/// The lanes one app has open in a terminal, shared between Macs.
///
/// There is one record per lane and per actor (a Mac's install), holding the
/// latest thing that actor did to that lane: open it or close it. A record
/// carries a counter that rises with that actor's own activity, and what the
/// actor had seen from every actor when it made it (`seen`).
///
/// A lane is open when some actor's latest record is an open that no close
/// covers. A close covers an open only if the closer had seen that open (its
/// `seen` for that actor reaches the open's counter) and made its record after
/// it. So an open made on a Mac that was offline is not undone by a close
/// made on another Mac that never saw it, whatever their counters or clocks
/// say; and a real later close, one made after seeing the open, ends it.
///
/// Merging two copies is a per-record join (the higher counter for the same
/// lane and actor), so any order, grouping and repeat give one result. The
/// state of a lane is worked out from the records, never merged itself.
///
/// - A close is forgotten after 30 days only once the hub has held it that
///   long, together with the opens it covers, and the floor rises so a Mac
///   offline since before then cannot bring them back (``absorbing(_:)``).
/// - Fields a newer version wrote are kept.
public struct OpenLaneSet: Equatable, Codable, Sendable {
    public static let currentVersion = 1
    /// How long a close is remembered before it is forgotten.
    public static let tombstoneLifetime: TimeInterval = 30 * 24 * 60 * 60
    public static let maximumEntries = 512
    public static let maximumBytes = 256 * 1024

    public var version: Int
    /// One record per lane and actor, by `lane|actor`.
    public private(set) var entries: [String: OpenLaneEntry]
    public var selection: OpenLaneSelection?
    /// Records at or below this counter that a copy holds alone are stale.
    public var floor: UInt64
    public var extra: [String: JSONValue]

    public init(entries: [OpenLaneEntry] = [], selection: OpenLaneSelection? = nil, floor: UInt64 = 0,
                extra: [String: JSONValue] = [:]) {
        self.version = Self.currentVersion
        self.entries = [:]
        self.selection = selection
        self.floor = floor
        self.extra = extra
        for entry in entries { put(entry) }
    }

    static func slot(_ entry: OpenLaneEntry) -> String { entry.key.canonical + "|" + entry.stamp.actor }

    /// The highest counter anywhere in the set; a new change goes above it.
    public var highestCounter: UInt64 {
        max(floor, selection?.stamp.counter ?? 0, entries.values.map(\.stamp.counter).max() ?? 0)
    }

    /// For each actor, the highest counter of any record it made.
    public var observed: [String: UInt64] {
        var out: [String: UInt64] = [:]
        for e in entries.values { out[e.stamp.actor] = max(out[e.stamp.actor] ?? 0, e.stamp.counter) }
        if let s = selection { out[s.stamp.actor] = max(out[s.stamp.actor] ?? 0, s.stamp.counter) }
        return out
    }

    public var isNewerThanKnown: Bool { version > Self.currentVersion }

    public func records(for key: OpenLaneKey) -> [OpenLaneEntry] {
        let prefix = key.canonical + "|"
        return entries.filter { $0.key.hasPrefix(prefix) }.map(\.value)
    }

    /// The opens of a lane that no close covers.
    func liveOpens(for key: OpenLaneKey) -> [OpenLaneEntry] {
        let all = records(for: key)
        let closes = all.filter { $0.state == .closed }
        return all.filter { open in open.state == .open && !closes.contains { $0.covers(open) } }
    }

    /// Where a lane stands: open if any open is live (the newest of them
    /// stands for it), else closed (the newest close), else nil.
    public func entry(_ key: OpenLaneKey) -> OpenLaneEntry? {
        if let open = liveOpens(for: key).max(by: { !$0.beats($1) }) { return open }
        return records(for: key).filter { $0.state == .closed }.max(by: { !$0.beats($1) })
    }

    /// The lanes the set says are open, in a stable order.
    public var openKeys: [OpenLaneKey] {
        var keys = Set<OpenLaneKey>()
        for e in entries.values where e.state == .open { keys.insert(e.key) }
        return keys.filter { !liveOpens(for: $0).isEmpty }.sorted()
    }

    /// Every lane with a record, open or closed.
    var allKeys: [OpenLaneKey] { Set(entries.values.map(\.key)).sorted() }

    public var count: Int { entries.count }

    // MARK: Changing

    mutating func put(_ entry: OpenLaneEntry) {
        let slot = Self.slot(entry)
        if let held = entries[slot], held.beats(entry) { return }
        entries[slot] = entry
    }

    mutating func select(_ selection: OpenLaneSelection) {
        if let held = self.selection, held.beats(selection) { return }
        self.selection = selection
    }

    // MARK: Merging

    /// Both copies joined: per lane and actor the later record, the higher
    /// floor, the newer selection. Order, grouping and repeats do not matter.
    public func merged(with other: OpenLaneSet) -> OpenLaneSet {
        var result = OpenLaneSet(floor: max(floor, other.floor))
        result.version = max(version, other.version)
        for (slot, entry) in entries { result.entries[slot] = entry }
        for (slot, entry) in other.entries {
            if let held = result.entries[slot], held.beats(entry) { continue }
            result.entries[slot] = entry
        }
        switch (selection, other.selection) {
        case let (a?, b?): result.selection = a.beats(b) ? a : b
        case let (a?, nil): result.selection = a
        case let (nil, b?): result.selection = b
        case (nil, nil): break
        }
        result.extra = Self.joinExtra(extra, other.extra)
        return result
    }

    private static func joinExtra(_ a: [String: JSONValue], _ b: [String: JSONValue]) -> [String: JSONValue] {
        var out = a
        for (k, v) in b {
            guard let held = out[k] else { out[k] = v; continue }
            if encodedString(v) > encodedString(held) { out[k] = v }
        }
        return out
    }

    private static func encodedString(_ v: JSONValue) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return (try? String(decoding: e.encode(v), as: UTF8.self)) ?? ""
    }

    /// This copy taking in the hub's: first the records held only here at or
    /// below the hub's floor are dropped (the hub forgot what ended them, so
    /// a stale open must not come back), then the two are joined. A record
    /// the hub holds is never dropped by the floor, so a lane left open for
    /// months stays open.
    ///
    /// `syncedCounter` is the highest counter this copy had when it last
    /// heard from the hub. A record made since (above it) is new, not stale,
    /// and is kept whatever the floor says.
    public func absorbing(_ hub: OpenLaneSet, syncedCounter: UInt64 = 0) -> OpenLaneSet {
        var mine = self
        for (slot, entry) in entries where hub.entries[slot] == nil && entry.stamp.counter <= hub.floor
            && entry.stamp.counter <= syncedCounter {
            mine.entries.removeValue(forKey: slot)
        }
        return mine.merged(with: hub)
    }

    // MARK: Keeping it small

    /// Forget closes the set has held for the full period, and the opens
    /// they cover (an open left behind would come back to life), and if the
    /// set is still over ``maximumEntries``, the oldest closes after that.
    /// The floor rises to the highest counter forgotten. An open that no
    /// close covers is never forgotten by age; past the limit the oldest are
    /// left out, which only ever leaves a lane unopened.
    ///
    /// A record with no time is never forgotten by age (it cannot be dated),
    /// and one dated in the future is aged from now.
    public func compacted(now: Date) -> OpenLaneSet {
        var result = self
        let nowSeconds = Int64(now.timeIntervalSince1970)
        let cutoff = nowSeconds - Int64(Self.tombstoneLifetime)
        let future = nowSeconds + 24 * 60 * 60
        var floor = result.floor
        func forget(_ slot: String, _ entry: OpenLaneEntry) {
            result.entries.removeValue(forKey: slot)
            floor = max(floor, entry.stamp.counter)
        }
        let old = result.entries.filter { $0.value.state == .closed && $0.value.at > 0 && min($0.value.at, future) < cutoff }
        for (slot, close) in old {
            // The opens this close covers go with it.
            for (s2, open) in result.entries where open.state == .open && open.key == close.key && close.covers(open) { forget(s2, open) }
            forget(slot, close)
        }
        if result.entries.count > Self.maximumEntries {
            let closed = result.entries.filter { $0.value.state == .closed }
                .sorted { ($0.value.stamp.counter, $0.key) < ($1.value.stamp.counter, $1.key) }
            for (slot, close) in closed where result.entries.count > Self.maximumEntries {
                for (s2, open) in result.entries where open.state == .open && open.key == close.key && close.covers(open) { forget(s2, open) }
                forget(slot, close)
            }
            let rest = result.entries.sorted { ($0.value.stamp.counter, $0.key) < ($1.value.stamp.counter, $1.key) }
            for (slot, _) in rest where result.entries.count > Self.maximumEntries { result.entries.removeValue(forKey: slot) }
        }
        result.floor = floor
        return result
    }

    // MARK: Reading and writing

    public enum ReadError: Error, Equatable {
        case tooLarge, notASet, unsupportedVersion
        /// A counter or the floor is further above what this Mac knows than a Mac could have got to.
        case implausibleCounter
        case empty
    }

    private struct AnyKey: CodingKey {
        var stringValue: String; var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
    private static let knownKeys: Set<String> = ["version", "entries", "selection", "floor"]

    private struct Lenient<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        let version = try c.decode(Int.self, forKey: AnyKey("version"))
        guard version >= 1 else { throw ReadError.unsupportedVersion }
        let list = try c.decodeIfPresent([Lenient<OpenLaneEntry>].self, forKey: AnyKey("entries")) ?? []
        guard list.count <= Self.maximumEntries * 2 else { throw ReadError.tooLarge }
        self.version = version
        self.entries = [:]
        selection = (try c.decodeIfPresent(Lenient<OpenLaneSelection>.self, forKey: AnyKey("selection")))?.value
        let floor = try c.decodeIfPresent(UInt64.self, forKey: AnyKey("floor")) ?? 0
        self.floor = min(floor, OpenLaneStamp.maximumCounter)
        var extra: [String: JSONValue] = [:]
        for k in c.allKeys where !Self.knownKeys.contains(k.stringValue) { extra[k.stringValue] = try c.decode(JSONValue.self, forKey: k) }
        self.extra = extra
        for case let entry? in list.map(\.value) { put(entry) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        for (k, v) in extra where !Self.knownKeys.contains(k) { try c.encode(v, forKey: AnyKey(k)) }
        try c.encode(version, forKey: AnyKey("version"))
        try c.encode(entries.values.sorted { (Self.slot($0)) < (Self.slot($1)) }, forKey: AnyKey("entries"))
        try c.encodeIfPresent(selection, forKey: AnyKey("selection"))
        try c.encode(floor, forKey: AnyKey("floor"))
    }

    /// The set read from a file's bytes, which are untrusted: empty, too
    /// large, not JSON, not a set, or with a counter further above `known`
    /// than ``OpenLaneStamp/maximumJump`` all throw, and none is an empty set.
    public static func decode(_ data: Data, knownCounter: UInt64? = nil) throws -> OpenLaneSet {
        guard !data.isEmpty else { throw ReadError.empty }
        guard data.count <= maximumBytes else { throw ReadError.tooLarge }
        let set: OpenLaneSet
        do { set = try JSONDecoder().decode(OpenLaneSet.self, from: data) }
        catch let error as ReadError { throw error }
        catch { throw ReadError.notASet }
        if let known = knownCounter, set.highestCounter > known &+ OpenLaneStamp.maximumJump { throw ReadError.implausibleCounter }
        return set
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        guard data.count <= Self.maximumBytes else { throw ReadError.tooLarge }
        return data
    }
}
