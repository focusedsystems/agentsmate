import Foundation
import os

/// The package-level switches for sharing which lanes are open. Both are off
/// until the whole path (record, merge, attach, apply) has passed its tests;
/// nothing in the package reads the open set unless they are on.
@MainActor
public enum OpenLaneSync {
    /// Whether an app records the lanes the person opens, closes and selects into
    /// the shared open set. Recording changes no lane and starts nothing.
    public static var recordingEnabled = false
    /// Whether a catch-up may attach a lane because another Mac has it open.
    /// Off, the open set is never turned into an attach, whatever it holds.
    public static var automaticOpeningEnabled = false
    /// The backend kinds an automatic open may attach: only a kind whose
    /// attach is proven never to start, resume or respawn a session
    /// (see ``AttachOnly``).
    public static var automaticKinds: Set<String> = []
    /// Whether the menu setting shows. Off with the rest, so no one sees a setting for a feature that is not on.
    public static var settingIsVisible: Bool { recordingEnabled }
    /// Whether a Mac that restarts lanes' views at launch uses the shared open set for the lanes it reopens, in place
    /// of its own saved snapshot. Its own switch, off: with it off, today's restore is untouched.
    public static var sharedRestoreEnabled = false

    /// The launch argument that turns the feature on for a live test, for that launch of that app only.
    public static let liveTestArgument = "--agentsmate-open-lanes-live-test"
    /// Whether this launch was started with ``liveTestArgument``. Nothing stores it: the next launch without the argument
    /// is a normal one, with every switch off, and the person's setting is read as it was.
    public private(set) static var liveTestMode = false

    /// Read once, when a lane store is made. With the argument present this turns on recording, automatic opening of tmux
    /// lanes, and the sync setting for this launch, and says so in the log and in the app's settings. Without it nothing
    /// changes: this never turns anything off, so a test that set the switches itself keeps them.
    public static func applyLaunchArguments(_ arguments: [String] = CommandLine.arguments) {
        guard arguments.contains(liveTestArgument), !liveTestMode else { return }
        liveTestMode = true
        recordingEnabled = true
        automaticOpeningEnabled = true
        automaticKinds = ["tmux"]
        Logger(subsystem: "agentsmate", category: "open-lanes").notice("Open lanes live-test mode is ON for this launch only")
    }

    /// For tests: every switch back to its default.
    static func resetForTesting() {
        liveTestMode = false; recordingEnabled = false; automaticOpeningEnabled = false; automaticKinds = []; sharedRestoreEnabled = false
    }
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
