import Foundation

/// The package-level switches for sharing which lanes are open. Both are off
/// until the whole path (record, merge, attach, apply) has passed its tests;
/// nothing in the package reads the open set unless they are on.
public enum OpenLaneSync {
    /// Whether an app records the lanes Rod opens, closes and selects into
    /// the shared open set. Recording changes no lane and starts nothing.
    nonisolated(unsafe) public static var recordingEnabled = false
    /// Whether a catch-up may attach a lane because another Mac has it open.
    /// Off, the open set is never turned into an attach, whatever it holds.
    nonisolated(unsafe) public static var automaticOpeningEnabled = false
    /// The backend kinds an automatic open may attach: only a kind whose
    /// attach is proven never to start, resume or respawn a session
    /// (see ``AttachOnly``).
    nonisolated(unsafe) public static var automaticKinds: Set<String> = []
}

/// A JSON value, kept as read so a field this version does not know survives
/// a read and a write.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

/// Which lane a record is about. Never a title or a folder: a lane is its
/// backend kind, the host its program runs on, and either the session the
/// backend proved it attaches or, without one, the lane's own id.
public struct OpenLaneKey: Hashable, Codable, Comparable, Sendable {
    /// The backend kind (`tmux`, `claude-bg`), lower case.
    public var kind: String
    /// The host alias the session runs on, from the hosts registry. Never
    /// "this Mac" and never empty: a lane whose host is not confirmed has no key.
    public var host: String
    /// The session's name or short id, when the backend proved it.
    public var session: String?
    /// The lane's id, used when no session identity is proven.
    public var lane: String?

    public init?(kind: String, host: String, session: String? = nil, lane: String? = nil) {
        guard Self.isValidKind(kind), Self.isValidHost(host) else { return nil }
        if let session {
            guard Self.isValidToken(session) else { return nil }
            self.session = session
            self.lane = nil
        } else if let lane, Self.isValidToken(lane) {
            self.lane = lane
            self.session = nil
        } else {
            return nil
        }
        self.kind = kind
        self.host = host
    }

    /// The one string two Macs agree on for the same lane.
    public var canonical: String {
        "\(kind)|\(host)|" + (session.map { "s:" + $0 } ?? "l:" + (lane ?? ""))
    }

    public static func < (a: OpenLaneKey, b: OpenLaneKey) -> Bool { a.canonical < b.canonical }

    public static let maximumToken = 100

    static func isValidToken(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= maximumToken && s.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x2E || b == 0x5F || b == 0x2D
        } && !s.hasPrefix("-") && !s.hasPrefix(".")
    }
    static func isValidKind(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 32 && s.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
    }
    static func isValidHost(_ s: String) -> Bool { isValidToken(s) }
    static func isValidActor(_ s: String) -> Bool { isValidToken(s) && s.utf8.count <= 64 }

    private enum CodingKeys: String, CodingKey { case kind, host, session, lane }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let key = OpenLaneKey(kind: try c.decode(String.self, forKey: .kind), host: try c.decode(String.self, forKey: .host),
                                    session: try c.decodeIfPresent(String.self, forKey: .session),
                                    lane: try c.decodeIfPresent(String.self, forKey: .lane)) else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "not a lane key")
        }
        self = key
    }
}

/// When a change was made, as a logical time: a Lamport counter that every
/// replica raises past anything it has seen, and the replica that made it.
/// Two changes are ordered by counter, then closed over open, then actor, so
/// every Mac picks the same winner whatever order it hears them in, and a
/// Mac's wall clock never decides anything.
public struct OpenLaneStamp: Hashable, Codable, Sendable {
    public var counter: UInt64
    public var actor: String

    public init(counter: UInt64, actor: String) {
        self.counter = counter
        self.actor = actor
    }

    public static let maximumCounter: UInt64 = 1 << 50
}

/// One record: a lane is open in some Mac's terminal, or was closed there.
public struct OpenLaneEntry: Equatable, Codable, Sendable {
    public enum State: String, Codable, Sendable { case open, closed }
    public var key: OpenLaneKey
    public var state: State
    public var stamp: OpenLaneStamp
    /// Seconds since 1970 when it was made. Only tells when a tombstone is
    /// old enough to forget; it never orders changes.
    public var at: Int64
    /// Fields a newer version wrote, kept as they were.
    public var extra: [String: JSONValue]

    public init(key: OpenLaneKey, state: State, stamp: OpenLaneStamp, at: Int64, extra: [String: JSONValue] = [:]) {
        self.key = key; self.state = state; self.stamp = stamp; self.at = at; self.extra = extra
    }

    /// Whether `self` beats `other`: counter, then closed over open, then actor.
    func beats(_ other: OpenLaneEntry) -> Bool {
        if stamp.counter != other.stamp.counter { return stamp.counter > other.stamp.counter }
        if state != other.state { return state == .closed }
        if stamp.actor != other.stamp.actor { return stamp.actor > other.stamp.actor }
        return at > other.at
    }

    private static let known: Set<String> = ["key", "state", "counter", "actor", "at"]
    private struct AnyKey: CodingKey {
        var stringValue: String; var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        key = try c.decode(OpenLaneKey.self, forKey: AnyKey("key"))
        guard let state = State(rawValue: try c.decode(String.self, forKey: AnyKey("state"))) else {
            throw DecodingError.dataCorruptedError(forKey: AnyKey("state"), in: c, debugDescription: "state")
        }
        self.state = state
        let counter = try c.decode(UInt64.self, forKey: AnyKey("counter"))
        let actor = try c.decode(String.self, forKey: AnyKey("actor"))
        guard counter <= OpenLaneStamp.maximumCounter, OpenLaneKey.isValidActor(actor) else {
            throw DecodingError.dataCorruptedError(forKey: AnyKey("counter"), in: c, debugDescription: "stamp")
        }
        stamp = OpenLaneStamp(counter: counter, actor: actor)
        at = try c.decodeIfPresent(Int64.self, forKey: AnyKey("at")) ?? 0
        var extra: [String: JSONValue] = [:]
        for k in c.allKeys where !Self.known.contains(k.stringValue) { extra[k.stringValue] = try c.decode(JSONValue.self, forKey: k) }
        self.extra = extra
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        for (k, v) in extra where !Self.known.contains(k) { try c.encode(v, forKey: AnyKey(k)) }
        try c.encode(key, forKey: AnyKey("key"))
        try c.encode(state, forKey: AnyKey("state"))
        try c.encode(stamp.counter, forKey: AnyKey("counter"))
        try c.encode(stamp.actor, forKey: AnyKey("actor"))
        try c.encode(at, forKey: AnyKey("at"))
    }
}

/// Which lane is selected in the app: one register, the newest write wins.
public struct OpenLaneSelection: Equatable, Codable, Sendable {
    public var key: OpenLaneKey?
    public var stamp: OpenLaneStamp
    public var at: Int64

    public init(key: OpenLaneKey?, stamp: OpenLaneStamp, at: Int64) {
        self.key = key; self.stamp = stamp; self.at = at
    }

    func beats(_ other: OpenLaneSelection) -> Bool {
        if stamp.counter != other.stamp.counter { return stamp.counter > other.stamp.counter }
        if stamp.actor != other.stamp.actor { return stamp.actor > other.stamp.actor }
        if (key == nil) != (other.key == nil) { return key == nil }
        return (key?.canonical ?? "") > (other.key?.canonical ?? "")
    }
}
