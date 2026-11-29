import Foundation

/// What the hub holds for one app: the lanes that are open, and the selection.
///
/// It is the only shared truth, and it is small. A closed lane is simply not
/// there. Every write to the file bumps `revision`, and a lane or selection
/// written in that change carries the revision as its change number `n`. Since
/// the revision never goes back, a change number is never reused, so "this lane
/// has not changed since I saw it" is a plain comparison of numbers, with no
/// clocks and nothing to forget.
///
/// A Mac changes the file only by reading it, applying its own actions with
/// ``replay(_:)``, and writing it back if it still holds exactly what was read.
public struct OpenLaneBoard: Equatable, Codable, Sendable {
    public static let currentVersion = 1
    public static let maximumLanes = 256
    public static let maximumBytes = 64 * 1024
    public static let maximumRevision: UInt64 = 1 << 40

    /// What the Mac that had a tmux lane open saw of its session: only ids, times and numbers. A later automatic
    /// attach with no client is allowed only while every one of them still matches (see ``AttachOnly``).
    public struct SessionRecord: Equatable, Codable, Sendable {
        /// The one range a terminal's columns or rows may have, wherever one is read.
        public static let dimensionRange = 1...1000
        /// `value` when it is a usable dimension, else nil: out of range means no size, never a guess.
        public static func dimension(_ value: Int?) -> Int? { value.flatMap { dimensionRange.contains($0) ? $0 : nil } }

        public var id: String
        public var created: Int64
        public var serverPID: Int64
        public var serverStart: Int64
        public var columns: Int?
        public var rows: Int?

        public init?(id: String, created: Int64, serverPID: Int64, serverStart: Int64, columns: Int? = nil, rows: Int? = nil) {
            guard id.hasPrefix("$"), id.count > 1, id.count <= 12, id.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }),
                  created > 0, serverPID > 1, serverStart > 0,
                  columns == nil || Self.dimension(columns) != nil, rows == nil || Self.dimension(rows) != nil else { return nil }
            self.id = id; self.created = created; self.serverPID = serverPID; self.serverStart = serverStart
            self.columns = columns; self.rows = rows
        }

        private enum CodingKeys: String, CodingKey { case id, created, serverPID, serverStart, columns, rows }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            guard let record = SessionRecord(id: try c.decode(String.self, forKey: .id), created: try c.decode(Int64.self, forKey: .created),
                                             serverPID: try c.decode(Int64.self, forKey: .serverPID), serverStart: try c.decode(Int64.self, forKey: .serverStart),
                                             columns: try c.decodeIfPresent(Int.self, forKey: .columns), rows: try c.decodeIfPresent(Int.self, forKey: .rows)) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "not a session record")
            }
            self = record
        }
    }

    public struct Lane: Equatable, Codable, Sendable {
        public var key: OpenLaneKey
        /// The tmux session as the Mac that opened the lane saw it, when it did.
        public var session: SessionRecord?
        /// The revision at which this lane was opened.
        public var n: UInt64
        /// Chosen at random when the lane is opened. A close or selection names the lane by this too, so one made against
        /// an older copy of the file cannot land on a different lane that was given the same `n` there.
        public var token: String?
        public var extra: [String: JSONValue]

        public init(key: OpenLaneKey, n: UInt64, session: SessionRecord? = nil, token: String? = nil, extra: [String: JSONValue] = [:]) {
            self.key = key; self.n = n; self.session = session; self.token = token; self.extra = extra
        }

        private enum Known: String, CaseIterable { case key, n, session, token }
        private struct AnyKey: CodingKey {
            var stringValue: String; var intValue: Int? { nil }
            init(_ s: String) { stringValue = s }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: AnyKey.self)
            key = try c.decode(OpenLaneKey.self, forKey: AnyKey("key"))
            n = try c.decode(UInt64.self, forKey: AnyKey("n"))
            // A record that does not validate is dropped, not the lane: the lane then needs a client to attach.
            session = (try? c.decodeIfPresent(SessionRecord.self, forKey: AnyKey("session"))) ?? nil
            let token = (try? c.decodeIfPresent(String.self, forKey: AnyKey("token"))) ?? nil
            self.token = token.flatMap { OpenLaneBoard.isValidEpoch($0) ? $0 : nil }
            var extra: [String: JSONValue] = [:]
            for k in c.allKeys where Known(rawValue: k.stringValue) == nil { extra[k.stringValue] = try c.decode(JSONValue.self, forKey: k) }
            self.extra = extra
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: AnyKey.self)
            for (k, v) in extra where Known(rawValue: k) == nil { try c.encode(v, forKey: AnyKey(k)) }
            try c.encode(key, forKey: AnyKey("key"))
            try c.encode(n, forKey: AnyKey("n"))
            try c.encodeIfPresent(session, forKey: AnyKey("session"))
            try c.encodeIfPresent(token, forKey: AnyKey("token"))
        }
    }

    public struct Selection: Equatable, Codable, Sendable {
        public var key: OpenLaneKey
        public var n: UInt64
        public init(key: OpenLaneKey, n: UInt64) { self.key = key; self.n = n }
    }

    /// One thing the person did on a Mac, kept until the hub has it.
    public struct Action: Equatable, Codable, Sendable {
        public enum Kind: String, Codable, Sendable { case open, close, select, identify }
        public var kind: Kind
        public var key: OpenLaneKey
        /// For a close or a selection: the change number of that lane (or of
        /// the selection) when this Mac last saw it. 0 when it saw none.
        public var seenN: UInt64
        /// Told apart within one Mac's queue, so a sync in flight can say which actions it carried.
        public var id: UInt64
        /// For an open or an identify: the session as seen when the lane was opened.
        public var session: SessionRecord?
        /// For a close or a selection: the id of the file whose change numbers `seenN` refers to. Such an action
        /// applies only to that file; an open is Rod's intent and carries over to any file.
        public var epoch: String?
        /// For a close or a selection: the lane's token when it was seen. For an open: the token the lane is given.
        public var laneToken: String?
        public init(_ kind: Kind, _ key: OpenLaneKey, seenN: UInt64 = 0, id: UInt64 = 0, session: SessionRecord? = nil, epoch: String? = nil,
                    laneToken: String? = nil) {
            self.kind = kind; self.key = key; self.seenN = seenN; self.id = id; self.session = session; self.epoch = epoch; self.laneToken = laneToken
        }

        /// Whether this action's change numbers mean anything: only a close or a selection has any.
        public var dependsOnFile: Bool { kind == .close || kind == .select }

        private enum CodingKeys: String, CodingKey { case kind, key, seenN, id, session, epoch, laneToken }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kind = try c.decode(Kind.self, forKey: .kind); key = try c.decode(OpenLaneKey.self, forKey: .key)
            seenN = try c.decodeIfPresent(UInt64.self, forKey: .seenN) ?? 0
            id = try c.decodeIfPresent(UInt64.self, forKey: .id) ?? 0
            session = try? c.decodeIfPresent(SessionRecord.self, forKey: .session)
            epoch = try? c.decodeIfPresent(String.self, forKey: .epoch)
            laneToken = try? c.decodeIfPresent(String.self, forKey: .laneToken)
        }
    }

    public var version: Int
    /// A random id given to the file when it is first written. A file with another id, or a lower revision under
    /// the same id, is not the file this Mac has been reading: it was replaced or restored.
    public private(set) var epoch: String?
    public private(set) var revision: UInt64
    public private(set) var lanes: [String: Lane]
    public private(set) var selection: Selection?
    public var extra: [String: JSONValue]

    public init(revision: UInt64 = 0, lanes: [Lane] = [], selection: Selection? = nil, epoch: String? = nil, extra: [String: JSONValue] = [:]) {
        version = Self.currentVersion
        self.epoch = epoch
        self.revision = revision
        self.lanes = Dictionary(lanes.map { ($0.key.canonical, $0) }, uniquingKeysWith: { a, _ in a })
        self.selection = selection
        self.extra = extra
    }

    public static func newEpoch() -> String { String(format: "%016llx", UInt64.random(in: 0...UInt64.max)) }

    static func isValidEpoch(_ s: String) -> Bool { s.count >= 8 && s.count <= 32 && s.allSatisfy { $0.isASCII && $0.isHexDigit } }

    public var isNewerThanKnown: Bool { version > Self.currentVersion }
    public func lane(_ key: OpenLaneKey) -> Lane? { lanes[key.canonical] }
    public var openKeys: [OpenLaneKey] { lanes.values.map(\.key).sorted() }

    // MARK: Changing it

    /// Apply a Mac's actions, in order, as one change. Returns whether anything changed.
    ///
    /// Whether a change can still be written: false once the next revision would reach the limit. A caller
    /// must check this before replaying, since `replay` answers "nothing changed" at the limit too.
    public var canBeChanged: Bool { revision + 1 < Self.maximumRevision }

    /// - An open always applies (a lane already open stays as it is, a full board refuses a new one).
    /// - A close applies only if the lane has not changed since the Mac saw it, so another Mac's
    ///   newer action wins, and a lane staying open is the harmless way to lose.
    /// - A selection applies only if the selection has not changed since the Mac saw it.
    @discardableResult
    public mutating func replay(_ actions: [Action]) -> Bool {
        // At the limit nothing more is written: a revision can never wrap or reach a number a file may not hold.
        guard revision + 1 < Self.maximumRevision else { return false }
        let n = revision + 1
        var changed = false
        for action in actions {
            let slot = action.key.canonical
            // A close or selection names a change number of one file: from another file it could hit an unrelated lane.
            if action.dependsOnFile, action.epoch != epoch { continue }
            switch action.kind {
            case .open:
                if lanes[slot] == nil, lanes.count < Self.maximumLanes {
                    lanes[slot] = Lane(key: action.key, n: n, session: action.session, token: action.laneToken ?? Self.newEpoch()); changed = true
                }
            case .close:
                if let held = lanes[slot], held.n == action.seenN, held.token == action.laneToken {
                    lanes.removeValue(forKey: slot); changed = true
                    if selection?.key == action.key { selection = nil }
                }
            case .identify:
                // Not a change to the lane (its number stays), only to what is known of its session.
                if var held = lanes[slot], held.session != action.session { held.session = action.session; lanes[slot] = held; changed = true }
            case .select:
                if (selection?.n ?? 0) == action.seenN, let held = lanes[slot], held.token == action.laneToken {
                    selection = Selection(key: action.key, n: n); changed = true
                }
            }
        }
        if changed {
            revision = n
            if epoch == nil { epoch = Self.newEpoch() }
        }
        return changed
    }

    // MARK: Reading and writing

    public enum ReadError: Error, Equatable {
        case empty, tooLarge, notABoard, unsupportedVersion
        /// A change number or the revision is beyond what a file this Mac could have written holds.
        case implausible
    }

    private struct AnyKey: CodingKey {
        var stringValue: String; var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
    private static let knownKeys: Set<String> = ["version", "revision", "lanes", "selection", "epoch"]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        let version = try c.decode(Int.self, forKey: AnyKey("version"))
        guard version >= 1 else { throw ReadError.unsupportedVersion }
        self.version = version
        revision = try c.decode(UInt64.self, forKey: AnyKey("revision"))
        // A file from before the field has none; one that has a bad one is not read.
        let epoch = try c.decodeIfPresent(String.self, forKey: AnyKey("epoch"))
        guard epoch == nil || Self.isValidEpoch(epoch!) else { throw ReadError.notABoard }
        self.epoch = epoch
        let list = try c.decodeIfPresent([Lane].self, forKey: AnyKey("lanes")) ?? []
        guard list.count <= Self.maximumLanes else { throw ReadError.tooLarge }
        lanes = Dictionary(list.map { ($0.key.canonical, $0) }, uniquingKeysWith: { a, _ in a })
        selection = try c.decodeIfPresent(Selection.self, forKey: AnyKey("selection"))
        var extra: [String: JSONValue] = [:]
        for k in c.allKeys where !Self.knownKeys.contains(k.stringValue) { extra[k.stringValue] = try c.decode(JSONValue.self, forKey: k) }
        self.extra = extra
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        for (k, v) in extra where !Self.knownKeys.contains(k) { try c.encode(v, forKey: AnyKey(k)) }
        try c.encode(version, forKey: AnyKey("version"))
        try c.encode(revision, forKey: AnyKey("revision"))
        try c.encodeIfPresent(epoch, forKey: AnyKey("epoch"))
        try c.encode(lanes.values.sorted { $0.key < $1.key }, forKey: AnyKey("lanes"))
        try c.encodeIfPresent(selection, forKey: AnyKey("selection"))
    }

    /// The board in a file's bytes, which are untrusted: empty, too large, not
    /// JSON, not a board, or with numbers no Mac could have written all throw,
    /// and none is an empty board.
    public static func decode(_ data: Data) throws -> OpenLaneBoard {
        guard !data.isEmpty else { throw ReadError.empty }
        guard data.count <= maximumBytes else { throw ReadError.tooLarge }
        let board: OpenLaneBoard
        do { board = try JSONDecoder().decode(OpenLaneBoard.self, from: data) }
        catch let error as ReadError { throw error }
        catch { throw ReadError.notABoard }
        guard board.revision < maximumRevision, board.lanes.values.allSatisfy({ $0.n <= board.revision }),
              (board.selection?.n ?? 0) <= board.revision else { throw ReadError.implausible }
        return board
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
