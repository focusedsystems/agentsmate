import Foundation

/// How to open a Claude session someone names: attach it while it runs,
/// resume its conversation once it has ended, and say so when neither can be
/// done. Attaching a session that is gone only prints "No session matching"
/// and exits, so a Terminal window that did it would flash and close.
public enum SessionOpening: Equatable, Sendable {
    /// The session runs: attach it.
    case attach
    /// The session has ended but its conversation exists: resume it.
    case resume
    /// Neither: tell the person instead of opening anything.
    case unavailable

    /// - Parameters:
    ///   - isRunning: whether the session's process is still alive.
    ///   - canAttach: whether an attach command can be made for it.
    ///   - canResume: whether the conversation id and folder are known and valid.
    public static func decide(isRunning: Bool, canAttach: Bool, canResume: Bool) -> SessionOpening {
        if isRunning, canAttach { return .attach }
        if canResume { return .resume }
        return .unavailable
    }
}

/// A Claude conversation's transcript under `~/.claude/projects`, found by
/// its session id.
public enum ClaudeConversation {
    /// Whether `id` has the shape of a conversation's session id.
    public static func isValidID(_ id: String) -> Bool {
        id.count == 36 && id.allSatisfy { $0.isASCII && ($0.isHexDigit || $0 == "-") }
            && id.split(separator: "-", omittingEmptySubsequences: false).map(\.count) == [8, 4, 4, 4, 12]
    }

    /// The folder the conversation `id` ran in: the `cwd` its transcript at
    /// `<projects>/*/<id>.jsonl` records. Nil when there is no such
    /// transcript, it records no folder, or the folder is gone or not absolute.
    public static func folder(forSession id: String,
                              projects: URL = FileManager.default.homeDirectoryForCurrentUser
                                  .appendingPathComponent(".claude/projects", isDirectory: true)) -> String? {
        guard isValidID(id) else { return nil }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: projects.path)) ?? []
        for name in names.sorted() {
            let file = projects.appendingPathComponent(name).appendingPathComponent(id.lowercased() + ".jsonl")
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            let head = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
            for line in head.split(separator: UInt8(ascii: "\n")) {
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let cwd = object["cwd"] as? String else { continue }
                var isDirectory: ObjCBool = false
                guard cwd.hasPrefix("/"), !cwd.contains("\0"), fm.fileExists(atPath: cwd, isDirectory: &isDirectory),
                      isDirectory.boolValue else { return nil }
                return cwd
            }
        }
        return nil
    }
}
