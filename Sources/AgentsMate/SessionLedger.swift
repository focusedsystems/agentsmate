import Foundation
import AgentsMateStatus

/// Where a store looks for the files that say which Claude Code background
/// session a lane owns, so a session a saved lane owns is never also listed
/// as a found row.
///
/// A lane wrapper that starts background sessions may keep, in a folder of
/// its own, one file per lane holding the short id of the lane's session:
///
/// - `<folder>/by-lane/<lane id>` for a lane whose id never changes (any
///   character outside `A-Za-z0-9._-` is written as `_`, and the original id
///   is kept beside it in `<file>.key`), and
/// - `<folder>/<session name>` for a lane known by its session name.
///
/// Claude Code's own `<jobs folder>/<short id>/state.json` follows a session
/// through `/clear`, resume and a move into a worktree (its conversation id
/// changes, its short id does not) and records the lane name the session was
/// started for.
///
/// Reading is read-only and happens on a background queue during a sweep for
/// sessions, never while a view draws.
public struct SessionLedgerSource: Sendable {
    /// Folder patterns holding ledger files; `~` is the home folder and `*`
    /// matches within one name.
    public var folderPatterns: [String]
    /// Claude Code's jobs folder. Nil reads no job records, so ids are
    /// compared as they stand.
    public var jobsFolder: URL?

    public init(folderPatterns: [String], jobsFolder: URL?) {
        self.folderPatterns = folderPatterns
        self.jobsFolder = jobsFolder
    }

    /// The `*-lanes` folders under `~/.local/state` (as
    /// ``VariantOccupancy`` looks), or the ones `AGENTSMATE_LEDGER_DIRS`
    /// lists, and `~/.claude/jobs`. Nil outside an app bundle, so a test
    /// runner or command-line tool never reads the machine's ledgers.
    public static var standard: SessionLedgerSource? {
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return nil }
        let listed = ProcessInfo.processInfo.environment["AGENTSMATE_LEDGER_DIRS"]?
            .split(separator: ":").map(String.init).filter { !$0.isEmpty }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return SessionLedgerSource(folderPatterns: listed ?? ["~/.local/state/*-lanes"],
                                   jobsFolder: home.appendingPathComponent(".claude/jobs", isDirectory: true))
    }
}

/// What the ledger files say, as of one read.
struct SessionLedger: Equatable, Sendable {
    struct LaneEntry: Equatable, Sendable {
        var id: String
        /// The lane id as written beside the file, when it was.
        var key: String?
    }

    /// One Claude Code job: a background session and the ids it has had.
    struct Job: Equatable, Sendable {
        var short: String
        var sessionID: String?
        var resumeID: String?
        /// The lane the session was started for (`CLAUDE_LANE`).
        var lane: String?
        /// The session was prompted at some point, so it has a conversation.
        var hasHistory = false
        /// It is working a turn now.
        var isWorking = false
        /// It is blocked on a question.
        var isWaiting = false
        var updatedAt: Date?
        /// The job's own state as the job record says it (`running`, `blocked`, ...).
        var state: String?

        var ids: [String] { [short, sessionID, resumeID].compactMap { $0 } }
    }

    enum Source: Equatable, Sendable {
        case byLane, name, job
    }

    /// By the file's name (see ``fileName(_:)``).
    var byLane: [String: LaneEntry] = [:]
    var byName: [String: String] = [:]
    /// By short id.
    var jobs: [String: Job] = [:]
    /// Short ids of the jobs started for a lane name.
    var jobsByLane: [String: [String]] = [:]

    var isEmpty: Bool { byLane.isEmpty && byName.isEmpty && jobs.isEmpty }

    /// A lane id or session name as a ledger file is named: every character
    /// outside `A-Za-z0-9._-` as `_`.
    static func fileName(_ text: String) -> String {
        String(text.unicodeScalars.map { scalar -> Character in
            let c = Character(scalar)
            return c.isASCII && (c.isLetter || c.isNumber || c == "." || c == "_" || c == "-") ? c : "_"
        })
    }

    /// Whether an id is one a ledger or job may hold: letters, digits and dashes.
    static func isID(_ text: String) -> Bool { text.count >= 8 && HostSessions.isValidAgentID(text) }

    /// The short id of the job that has had `id` (its short id, session id or
    /// resume id) at some time. An id no job knows is its own short id when it
    /// is shaped like one.
    func short(of id: String) -> String? {
        guard Self.isID(id) else { return nil }
        let wanted = id.lowercased()
        if let job = jobs.values.first(where: { $0.ids.contains { $0.lowercased() == wanted } }) { return job.short }
        return id.count <= 12 ? id : nil
    }

    /// The session a lane owns by the files: the lane's own file first, then
    /// the file named for its session name. A file written for another lane
    /// id that sanitises to the same name is not this lane's.
    func claim(laneID: String, name: String?) -> (short: String, source: Source)? {
        if let entry = byLane[Self.fileName(laneID)], entry.key == nil || entry.key == laneID,
           let short = short(of: entry.id) {
            return (short, .byLane)
        }
        if let name, !name.isEmpty, let id = byName[Self.fileName(name)], let short = short(of: id) {
            return (short, .name)
        }
        return nil
    }

    /// The jobs started for the lane name `name`.
    func jobs(forLaneName name: String) -> [Job] {
        (jobsByLane[name] ?? []).compactMap { jobs[$0] }
    }

    // MARK: Reading

    /// Read the ledger files and the job records. Blocking: call it off the
    /// main actor.
    static func read(_ source: SessionLedgerSource) -> SessionLedger {
        var ledger = SessionLedger()
        for folder in expand(source.folderPatterns) {
            ledger.readFolder(folder)
        }
        if let jobs = source.jobsFolder { ledger.readJobs(jobs) }
        return ledger
    }

    private static let maximumLedgerFile = 4096
    private static let maximumJobFile = 2 << 20

    private static func regularFileData(_ url: URL, limit: Int) -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0,
              Int(info.st_size) <= limit else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func firstLine(_ url: URL) -> String? {
        guard let data = regularFileData(url, limit: maximumLedgerFile), let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces)
        guard let line, !line.isEmpty else { return nil }
        return line
    }

    private mutating func readFolder(_ folder: URL) {
        let manager = FileManager.default
        let byLaneFolder = folder.appendingPathComponent("by-lane", isDirectory: true)
        for name in (try? manager.contentsOfDirectory(atPath: byLaneFolder.path)) ?? [] where !name.hasSuffix(".key") && !name.hasPrefix(".") {
            let file = byLaneFolder.appendingPathComponent(name)
            guard let id = Self.firstLine(file), Self.isID(id) else { continue }
            byLane[name] = LaneEntry(id: id, key: Self.firstLine(byLaneFolder.appendingPathComponent(name + ".key")))
        }
        for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] where !name.hasPrefix(".") && !name.hasSuffix(".key") {
            let file = folder.appendingPathComponent(name)
            guard let id = Self.firstLine(file), Self.isID(id) else { continue }
            byName[name] = id
        }
    }

    private mutating func readJobs(_ folder: URL) {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] where !name.hasPrefix(".") {
            let state = folder.appendingPathComponent(name).appendingPathComponent("state.json")
            guard let data = Self.regularFileData(state, limit: Self.maximumJobFile),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  !Self.hasDuplicateKeys(String(decoding: data, as: UTF8.self)) else { continue }
            let short = (object["daemonShort"] as? String) ?? name
            guard Self.isID(short) else { continue }
            func id(_ key: String) -> String? { (object[key] as? String).flatMap { Self.isID($0) ? $0 : nil } }
            var job = Job(short: short, sessionID: id("sessionId"), resumeID: id("resumeSessionId"), lane: Self.laneName(in: object))
            let detail = ((object["detail"] as? String) ?? "").lowercased()
            let unused = detail.contains("send a prompt to start")
            if let lane = job.lane, !(1...100).contains(lane.count) || !lane.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) {
                job.lane = nil
            }
            job.hasHistory = !unused && (object["firstTerminalAt"] is String || (object["linkScanPath"] as? String)?.isEmpty == false)
            let jobState = object["state"] as? String
            job.state = jobState
            job.isWaiting = jobState == "blocked" && !unused
            job.isWorking = jobState == "working" && !unused
            job.updatedAt = (object["updatedAt"] as? String).flatMap(Self.parseDate)
            jobs[short] = job
            if let lane = job.lane { jobsByLane[lane, default: []].append(short) }
        }
    }

    static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    /// The session of `shorts` a lane shows first: one with a conversation
    /// before one nobody has prompted, then one working, then one waiting on
    /// a question, then the most recently active. A session no job record
    /// describes ranks last, so it never replaces one that is described.
    func primary(of shorts: [String]) -> String? {
        func key(_ short: String) -> (Int, Int, TimeInterval, String) {
            guard let job = jobs[short] else { return (2, 3, 0, short) }
            let activity = job.isWorking ? 0 : job.isWaiting ? 1 : 2
            return (job.hasHistory ? 0 : 1, activity, -(job.updatedAt?.timeIntervalSince1970 ?? 0), short)
        }
        return shorts.min { key($0) < key($1) }
    }

    /// Whether a JSON text names a key twice in one object. Parsers disagree
    /// on which one counts, so a record that does is ambiguous and is not used.
    static func hasDuplicateKeys(_ text: String) -> Bool {
        var stack: [Set<String>?] = []
        var expectKey = false
        let chars = Array(text.unicodeScalars)
        var i = 0
        while i < chars.count {
            switch chars[i] {
            case "{": stack.append([]); expectKey = true
            case "[": stack.append(nil); expectKey = false
            case "}", "]": if !stack.isEmpty { stack.removeLast() }; expectKey = false
            case ",": expectKey = (stack.last ?? nil) != nil
            case ":": expectKey = false
            case "\"":
                var j = i + 1
                while j < chars.count, chars[j] != "\"" { if chars[j] == "\\" { j += 1 }; j += 1 }
                if expectKey, let top = stack.last, var keys = top {
                    let raw = String(String.UnicodeScalarView(chars[i...min(j, chars.count - 1)]))
                    guard let data = raw.data(using: .utf8),
                          let key = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String else { return true }
                    if !keys.insert(key).inserted { return true }
                    stack[stack.count - 1] = keys
                }
                expectKey = false
                i = j
            default: break
            }
            i += 1
        }
        return false
    }

    /// The `CLAUDE_LANE` a job was started with: in the `--settings` JSON its
    /// respawn flags carry, or an `env` of its own.
    static func laneName(in object: [String: Any]) -> String? {
        func lane(_ env: Any?) -> String? {
            (env as? [String: Any])?["CLAUDE_LANE"] as? String
        }
        if let name = lane(object["env"]), !name.isEmpty { return name }
        let flags = object["respawnFlags"] as? [String] ?? []
        for (index, flag) in flags.enumerated() where flag == "--settings" && index + 1 < flags.count {
            guard let data = flags[index + 1].data(using: .utf8), !hasDuplicateKeys(flags[index + 1]),
                  let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = lane(settings["env"]), !name.isEmpty else { continue }
            return name
        }
        return nil
    }

    private static func expand(_ patterns: [String]) -> [URL] {
        var folders: [URL] = []
        for pattern in patterns {
            var found = glob_t()
            defer { globfree(&found) }
            guard glob(pattern, GLOB_TILDE | GLOB_MARK, nil, &found) == 0 else { continue }
            for index in 0..<Int(found.gl_pathc) {
                guard let path = found.gl_pathv[index].map({ String(cString: $0) }), path.hasSuffix("/") else { continue }
                folders.append(URL(fileURLWithPath: path, isDirectory: true))
            }
        }
        return folders
    }
}
