import Foundation
import AgentsMateStatus

/// Session names compared the way the wrappers write them: ignoring case,
/// with spaces and dots as dashes, so "Foo.Bar 2" and "foo-bar-2" are one name.
struct SessionNameKeys {
    private(set) var keys = Set<String>()

    init<S: Sequence>(_ names: S) where S.Element == String {
        for name in names { insert(name) }
    }

    /// How a wrapper writes a name: lower case, space and dot as a dash, byte by
    /// byte (`tr`), so a space or dot followed by a combining mark is still replaced.
    /// Done on unicode scalars; `replacingOccurrences` misses a character with a mark after it.
    /// `tr` may lower only ASCII or every letter, depending on the locale, so both
    /// forms are kept and a name counts as taken if either matches.
    static func slugs(_ name: String) -> Set<String> {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        func dashed(_ scalars: some Sequence<Unicode.Scalar>) -> String {
            var out = String.UnicodeScalarView()
            for scalar in scalars { out.append(scalar == " " || scalar == "." ? "-" : scalar) }
            return String(out)
        }
        let ascii = trimmed.unicodeScalars.map { scalar -> Unicode.Scalar in
            scalar.isASCII ? Unicode.Scalar(String(scalar).lowercased()) ?? scalar : scalar
        }
        let full = trimmed.lowercased().unicodeScalars
        return Set([dashed(ascii), dashed(full)].filter { !$0.isEmpty })
    }

    func contains(_ name: String) -> Bool { !Self.slugs(name).isDisjoint(with: keys) }

    mutating func insert(_ name: String) { keys.formUnion(Self.slugs(name)) }

    /// The largest number a name's own trailing number may be and still be counted on from.
    static let largestContinuedNumber = 1_000_000

    /// "Base N" with the first N from 2 that no taken name has: never the
    /// base itself. A base ending in a number up to a million goes on from it;
    /// any other trailing number is part of the stem, so no sum can overflow.
    func firstFree(base: String) -> String {
        var stem = base, n = 2
        if let match = base.range(of: #" (\d+)$"#, options: .regularExpression),
           let number = Int(base[match].dropFirst()), number <= Self.largestContinuedNumber {
            stem = String(base[..<match.lowerBound])
            n = number + 1
        }
        while contains("\(stem) \(n)") { n += 1 }
        return "\(stem) \(n)"
    }

    /// The most unicode scalars a name given to `claude -n` may have.
    static let longestBaseScalars = 100

    /// A name fit to give `claude -n`: one plain line (as ``LaneRename/cleanName(_:)``
    /// makes it), cut to 100 scalars without cutting a character, and with no leading
    /// dash or space: they are removed by scalar, with any combining marks attached
    /// to them, so the argument can never start with the byte 0x2D (an option).
    /// Apostrophes and accents stay; the shell quoting deals with them. Empty after
    /// cleaning, it is `fallback` cleaned the same way, and "session" if that is empty too.
    static func cleanBase(_ raw: String, fallback: String) -> String {
        func clean(_ text: String) -> String {
            var kept = String.UnicodeScalarView()
            var count = 0
            for character in LaneRename.cleanName(text) {
                let scalars = character.unicodeScalars
                if count + scalars.count > longestBaseScalars { break }
                kept.append(contentsOf: scalars)
                count += scalars.count
            }
            var scalars = Array(kept)
            func isMark(_ scalar: Unicode.Scalar) -> Bool {
                switch scalar.properties.generalCategory {
                case .nonspacingMark, .spacingMark, .enclosingMark: true
                default: false
                }
            }
            while let first = scalars.first, first == "-" || first.properties.isWhitespace {
                scalars.removeFirst()
                while let next = scalars.first, isMark(next) { scalars.removeFirst() }
            }
            var out = String.UnicodeScalarView()
            out.append(contentsOf: scalars)
            return String(out).trimmingCharacters(in: .whitespaces)
        }
        let name = clean(raw)
        if !name.isEmpty { return name }
        let other = clean(fallback)
        return other.isEmpty ? "session" : other
    }
}

/// Whether a lane could be made a session of its own.
enum SeparateOutcome: Equatable {
    case separate
    /// A persistent command that cannot be told to name a second session: only
    /// its plain folder name is possible, so the caller decides what to do.
    case unseparable
    /// Every number tried was in use, or the check that asks the host could not say
    /// it was free, so nothing may be started.
    case couldNotCheck

    /// What to tell the person when nothing was started.
    func failureText(folder: String) -> String? {
        switch self {
        case .separate: nil
        case .unseparable:
            "This agent can't start a second session in \(folder), so nothing was started."
        case .couldNotCheck:
            "Couldn't confirm a free session name for \(folder), so nothing was started. Try again."
        }
    }
}

/// Which host a separate session is given. The caller says so: a copy of a wrapper row on another
/// Mac stays on that Mac's host, and anything else has none.
enum SeparateHost {
    /// The lane's host is cleared. A Claude background session then runs `claude` on this Mac. A wrapper
    /// session starts where the wrapper starts a lane with no host, which is the hub in the hosts
    /// registry (claude-remote and codex-remote both default to it), and this Mac only when this Mac is
    /// the hub. The names and the occupancy check below are this Mac's, so on a Mac that is not the
    /// hub they are not the names of the Mac the session really starts on.
    case unset
    /// The lane keeps the host it has, such as a copy of a wrapper row on another Mac.
    case keep
}

/// One naming rule for every path that starts a separate new session: New
/// Session, New <Agent>, Duplicate, a new lane in a folder, and the main folder
/// item. Resuming a stopped session is not one of them: its command never
/// carries a name. A new session never takes the plain
/// folder name, or a name any row (closed ones included), discovered session
/// or listed Claude session has. A folder's own lane is not one of these: it
/// keeps its name and reaches its own session.
extension AgentLaneStore {
    /// How many closed rows' names are remembered.
    static let retiredNameLimit = 500

    /// Every name a session or row has now or had, whichever folder or backend,
    /// and the names on `host` too when the session will run there.
    func takenSessionNames(host: String? = nil) -> SessionNameKeys {
        takenNameScans += 1
        var taken = SessionNameKeys([])
        if let host, let listing = hostListings[host] {
            for record in listing.claude + listing.records { if let name = record.lane { taken.insert(name) } }
            for name in listing.tmux { taken.insert(name) }
        }
        for lane in lanes {
            taken.insert(lane.title)
            if let name = lane.sessionName { taken.insert(name) }
            // The name a wrapper row's session really has, whichever backend it is on.
            if let name = backend(id: lane.backendID)?.sessionName(for: lane) { taken.insert(name) }
        }
        for session in sessions.values { taken.insert(session.title) }
        for found in discovered { taken.insert(found.session.name) }
        var caches = Set([ClaudeBackgroundLaneBackend.defaultAgentsListCache])
        for backend in registeredBackends.compactMap({ $0 as? ClaudeBackgroundLaneBackend }) {
            caches.insert(backend.agentsListCache)
        }
        for cache in caches {
            guard let data = try? Data(contentsOf: cache),
                  let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { continue }
            for entry in entries { if let name = entry["name"] as? String { taken.insert(name) } }
        }
        for name in retiredSessionNames { taken.insert(name) }
        return taken
    }

    /// The names of rows closed earlier, newest last.
    var retiredSessionNames: [String] { defaults.stringArray(forKey: keys.retiredNames) ?? [] }

    func retireNames(of lane: AgentLane, sessionTitle: String?) {
        let names = [lane.title, lane.sessionName, sessionTitle].compactMap { $0 }.filter { !$0.isEmpty }
        guard !names.isEmpty else { return }
        var all = retiredSessionNames
        for name in names where !all.contains(name) { all.append(name) }
        if all.count > Self.retiredNameLimit { all.removeFirst(all.count - Self.retiredNameLimit) }
        defaults.set(all, forKey: keys.retiredNames)
    }

    /// Whether a new session on `backendID` can be told apart from one already
    /// in the folder: a Claude background session is named, a persistent command
    /// needs a way to name a second session and a session name the app can work
    /// out for it (a wrapper that cannot say its session names could only start
    /// a session nothing could check), anything else starts its own process.
    /// `folder` is the folder the session would start in, when the menu knows it:
    /// a name can depend on it. Drawing a menu asks this, so it reads only the
    /// backend's own settings and runs nothing.
    func canStartSeparately(backendID: String, folder: URL? = nil) -> Bool {
        guard let backend = backend(id: backendID) else { return false }
        if backend is ClaudeBackgroundLaneBackend { return true }
        guard backend.keepsRunningWhenDetached else { return true }
        guard let command = backend as? CommandLaneBackend, command.variantFlag != nil else { return false }
        var probe = AgentLane(id: "probe", title: "probe", directory: folder ?? URL(fileURLWithPath: "/probe/sample", isDirectory: true),
                              backendID: backendID)
        probe.variant = "2"
        guard let first = command.sessionName(for: probe) else { return false }
        probe.variant = "3"
        guard let second = command.sessionName(for: probe) else { return false }
        return first != second
    }

    /// Make `lane` a session of its own. For a Claude background session that
    /// is an explicit name; for a persistent command, an explicit variant and
    /// a readable title; for any persistent backend, a fresh start. `base` is
    /// what the name is built from, the folder's name when nil. The lane id,
    /// section and folder are the caller's; nothing existing is touched.
    @discardableResult
    func makeSeparateSession(_ lane: inout AgentLane, base: String? = nil, host: SeparateHost,
                             taken gathered: SessionNameKeys? = nil) -> SeparateOutcome {
        if host == .unset { lane.host = nil }
        lane.statusMatch = nil
        lane.sessionName = nil
        lane.agentSessionID = nil
        lane.agentConversationID = nil
        lane.variant = nil
        guard let backend = backend(id: lane.backendID) else { return .separate }
        let folderName = (lane.path as NSString).lastPathComponent
        // The number is chosen only now that the backend, host and folder are set.
        let taken = gathered ?? takenSessionNames(host: lane.host)
        if let claude = backend as? ClaudeBackgroundLaneBackend {
            let name = taken.firstFree(base: SessionNameKeys.cleanBase(base ?? claude.name(lane), fallback: claude.name(lane)))
            lane.sessionName = name
            lane.title = name
            lane.startsNewSession = true
            return .separate
        }
        guard backend.keepsRunningWhenDetached else { return .separate }
        guard let command = backend as? CommandLaneBackend, command.variantFlag != nil else { return .unseparable }
        // The next free number, with every existing name and the app's own
        // occupancy check in the way (see ``separateVariant(for:taken:)``).
        guard let variant = separateVariant(for: lane, taken: taken) else { return .couldNotCheck }
        lane.variant = variant
        // The row's own name is a short readable one; the number stays in the session's name.
        lane.title = taken.firstFree(base: folderName)
        lane.startsNewSession = true
        return .separate
    }
}
