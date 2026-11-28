import Foundation

/// The lanes one app has open in a terminal, shared between Macs.
///
/// It is a set of records, one per lane, each the newest change anyone made
/// to that lane (``OpenLaneEntry``), plus the selected lane and a floor.
/// Merging two copies is a join, so it gives the same set in any order, when
/// a change is heard twice, and when copies are merged in groups.
///
/// - Per lane, the change with the higher counter wins; on equal counters a
///   close beats an open; then the larger actor id wins.
/// - A Mac that was offline cannot bring a closed lane back: its open is older
///   than the close, which wins. When an old close is forgotten
///   (``compacted(now:)``), the floor rises to its counter, and a Mac taking
///   in the hub's set drops what only it holds at or below that floor
///   (``absorbing(_:)``).
/// - Fields a newer version wrote are kept.
public struct OpenLaneSet: Equatable, Codable, Sendable {
    public static let currentVersion = 1
    /// How long a close is remembered before it is forgotten.
    public static let tombstoneLifetime: TimeInterval = 30 * 24 * 60 * 60
    public static let maximumEntries = 512
    public static let maximumBytes = 256 * 1024

    public var version: Int
    public private(set) var entries: [String: OpenLaneEntry]
    public var selection: OpenLaneSelection?
    /// Records at or below this counter that a copy holds alone are stale.
    public var floor: UInt64
    public var extra: [String: JSONValue]

    public init(entries: [OpenLaneEntry] = [], selection: OpenLaneSelection? = nil, floor: UInt64 = 0,
                extra: [String: JSONValue] = [:]) {
        self.version = Self.currentVersion
        self.entries = Dictionary(entries.map { ($0.key.canonical, $0) }, uniquingKeysWith: { $0.beats($1) ? $0 : $1 })
        self.selection = selection
        self.floor = floor
        self.extra = extra
    }

    /// The highest counter anywhere in the set; a new change goes above it.
    public var highestCounter: UInt64 {
        max(floor, selection?.stamp.counter ?? 0, entries.values.map(\.stamp.counter).max() ?? 0)
    }

    public var isNewerThanKnown: Bool { version > Self.currentVersion }

    public func entry(_ key: OpenLaneKey) -> OpenLaneEntry? { entries[key.canonical] }

    /// The lanes the set says are open, in a stable order.
    public var openKeys: [OpenLaneKey] {
        entries.values.filter { $0.state == .open }.map(\.key).sorted()
    }

    public var count: Int { entries.count }

    // MARK: Changing

    /// Record a change made here. The caller supplies the stamp, which must
    /// be above everything this replica has seen (``OpenLaneReplica`` does).
    mutating func put(_ entry: OpenLaneEntry) {
        if let held = entries[entry.key.canonical], held.beats(entry) { return }
        entries[entry.key.canonical] = entry
    }

    mutating func select(_ selection: OpenLaneSelection) {
        if let held = self.selection, held.beats(selection) { return }
        self.selection = selection
    }

    // MARK: Merging

    /// Both copies joined: per lane the winning record, the higher floor, the
    /// newer selection. Order, grouping and repeats do not matter.
    public func merged(with other: OpenLaneSet) -> OpenLaneSet {
        var result = OpenLaneSet(floor: max(floor, other.floor))
        result.version = max(version, other.version)
        for key in Set(entries.keys).union(other.entries.keys) {
            switch (entries[key], other.entries[key]) {
            case let (a?, b?): result.entries[key] = a.beats(b) ? a : b
            case let (a?, nil): result.entries[key] = a
            case let (nil, b?): result.entries[key] = b
            case (nil, nil): break
            }
        }
        switch (selection, other.selection) {
        case let (a?, b?): result.selection = a.beats(b) ? a : b
        case let (a?, nil): result.selection = a
        case let (nil, b?): result.selection = b
        case (nil, nil): break
        }
        // A selection of a lane no record holds is kept: the lane may simply
        // not have been opened here yet. It only ever selects an open lane.
        result.extra = Self.joinExtra(extra, other.extra)
        return result
    }

    /// This copy taking in the hub's: first the records held only here at or
    /// below the hub's floor are dropped (the hub forgot their close, so a
    /// stale open must not come back), then the two are joined. A record the
    /// hub holds is never dropped by the floor, so a lane left open for months
    /// stays open.
    public func absorbing(_ hub: OpenLaneSet) -> OpenLaneSet {
        var mine = self
        for (key, entry) in entries where hub.entries[key] == nil && entry.stamp.counter <= hub.floor {
            mine.entries.removeValue(forKey: key)
        }
        return mine.merged(with: hub)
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

    // MARK: Keeping it small

    /// Forget closes older than ``tombstoneLifetime``, and if the set is still
    /// over ``maximumEntries``, the oldest closes after that. The floor rises
    /// to the highest counter forgotten, so a copy that was offline since
    /// before then cannot bring one of those lanes back. Opens are never
    /// forgotten by age; past the limit the oldest opens are left out of the
    /// set, which only ever leaves a lane unopened.
    public func compacted(now: Date) -> OpenLaneSet {
        var result = self
        let cutoff = Int64(now.timeIntervalSince1970) - Int64(Self.tombstoneLifetime)
        let future = Int64(now.timeIntervalSince1970) + 24 * 60 * 60
        var floor = result.floor
        for (key, entry) in result.entries where entry.state == .closed {
            // A close dated far ahead is aged from now, so clock skew cannot pin it.
            if min(entry.at, future) < cutoff {
                result.entries.removeValue(forKey: key)
                floor = max(floor, entry.stamp.counter)
            }
        }
        if result.entries.count > Self.maximumEntries {
            let closed = result.entries.values.filter { $0.state == .closed }
                .sorted { ($0.stamp.counter, $0.key) < ($1.stamp.counter, $1.key) }
            for entry in closed where result.entries.count > Self.maximumEntries {
                result.entries.removeValue(forKey: entry.key.canonical)
                floor = max(floor, entry.stamp.counter)
            }
            let open = result.entries.values.sorted { ($0.stamp.counter, $0.key) < ($1.stamp.counter, $1.key) }
            for entry in open where result.entries.count > Self.maximumEntries {
                result.entries.removeValue(forKey: entry.key.canonical)
            }
        }
        result.floor = floor
        return result
    }

    // MARK: Reading and writing

    public enum ReadError: Error, Equatable {
        case tooLarge, notASet, unsupportedVersion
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
        self.version = version
        let list = try c.decodeIfPresent([Lenient<OpenLaneEntry>].self, forKey: AnyKey("entries")) ?? []
        guard list.count <= Self.maximumEntries * 2 else { throw ReadError.tooLarge }
        var entries: [String: OpenLaneEntry] = [:]
        for case let entry? in list.map(\.value) {
            if let held = entries[entry.key.canonical], held.beats(entry) { continue }
            entries[entry.key.canonical] = entry
        }
        self.entries = entries
        selection = (try c.decodeIfPresent(Lenient<OpenLaneSelection>.self, forKey: AnyKey("selection")))?.value
        let floor = try c.decodeIfPresent(UInt64.self, forKey: AnyKey("floor")) ?? 0
        self.floor = min(floor, OpenLaneStamp.maximumCounter)
        var extra: [String: JSONValue] = [:]
        for k in c.allKeys where !Self.knownKeys.contains(k.stringValue) { extra[k.stringValue] = try c.decode(JSONValue.self, forKey: k) }
        self.extra = extra
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        for (k, v) in extra where !Self.knownKeys.contains(k) { try c.encode(v, forKey: AnyKey(k)) }
        try c.encode(version, forKey: AnyKey("version"))
        try c.encode(entries.values.sorted { $0.key < $1.key }, forKey: AnyKey("entries"))
        try c.encodeIfPresent(selection, forKey: AnyKey("selection"))
        try c.encode(floor, forKey: AnyKey("floor"))
    }

    /// The set read from a file's bytes, which are untrusted: too large, not
    /// JSON, or not a set all throw, and none of them is an empty set.
    public static func decode(_ data: Data) throws -> OpenLaneSet {
        guard data.count <= maximumBytes else { throw ReadError.tooLarge }
        do { return try JSONDecoder().decode(OpenLaneSet.self, from: data) }
        catch let error as ReadError { throw error }
        catch { throw ReadError.notASet }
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
