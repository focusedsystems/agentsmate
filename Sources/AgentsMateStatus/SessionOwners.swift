import Foundation

/// Which app the person last worked in for each session, so that when several
/// apps list the same session only one of them notifies about it.
///
/// The file is `<state home>/agentsmate/session-owner.json`
/// (``standardURL(environment:)``), one per user. It maps a session key
/// (the agent's session id, else the tmux session name, else the lane's
/// folder) to the app that last claimed it:
///
/// ```json
/// {"c0ffee00": {"app": "com.example.app", "at": "2026-11-25T18:00:00Z", "created_by": "com.example.app"}}
/// ```
///
/// `created_by` is optional: the app that made the session, kept as the
/// fallback owner for as long as the entry lives. Writes take a lock on a file
/// beside it, go to a temporary file and are renamed into place, so a reader
/// sees the old file or the new one; the file is mode 600 and its folder 700.
/// A reader treats a file that is missing, unreadable, bigger than
/// ``maximumFileSize``, not owned by the user, or writable by group or others,
/// as empty, and skips an entry it cannot read.
public enum SessionOwners {
    public struct Entry: Equatable, Sendable {
        public var app: String
        public var at: Date
        public var createdBy: String?
        /// The Mac the claim was made on, by its name in the hosts registry.
        /// Nil for a claim made where Macs do not share ownership.
        public var host: String?

        public init(app: String, at: Date, createdBy: String? = nil, host: String? = nil) {
            self.app = app
            self.at = at
            self.createdBy = createdBy
            self.host = host
        }
    }

    /// What a session is known by: its agent session ids and tmux name, or, when it has neither, its folder.
    public struct Keys: Equatable, Sendable {
        public var all: [String]

        public init(sessionIDs: [String?] = [], tmuxName: String? = nil, folder: String? = nil) {
            var keys: [String] = []
            for value in sessionIDs + [tmuxName] {
                if let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty, !keys.contains(value) { keys.append(value) }
            }
            // A session known by its conversation id is also known by the short id that begins it.
            for short in sessionIDs.compactMap({ $0.flatMap(SessionOwners.shortID(of:)) }) where !keys.contains(short) { keys.append(short) }
            if keys.isEmpty, let folder = folder?.trimmingCharacters(in: .whitespaces), !folder.isEmpty { keys = [folder] }
            all = keys
        }

        public var isEmpty: Bool { all.isEmpty }
    }

    /// The short id a conversation id begins with, which is how Claude's background list names the session. Nil for
    /// anything but a random (version 4) UUID: a time-ordered one begins with the time, so two sessions can share it.
    public static func shortID(of id: String) -> String? {
        let bytes = Array(id.trimmingCharacters(in: .whitespaces).utf8)
        guard bytes.count == 36, bytes[14] == UInt8(ascii: "4"), UUID(uuidString: String(decoding: bytes, as: UTF8.self)) != nil
        else { return nil }
        return String(decoding: bytes.prefix(8), as: UTF8.self).lowercased()
    }

    public struct Snapshot: Equatable, Sendable {
        public private(set) var entries: [String: Entry]
        /// The full ids among ``entries``, by their short id.
        private var fullIDs: [String: Set<String>] = [:]

        public init(entries: [String: Entry] = [:]) {
            self.entries = entries
            for key in entries.keys { if let short = SessionOwners.shortID(of: key) { fullIDs[short, default: []].insert(key) } }
        }

        /// Record `entry` under `key`.
        public mutating func set(_ entry: Entry, for key: String) {
            entries[key] = entry
            if let short = SessionOwners.shortID(of: key) { fullIDs[short, default: []].insert(key) }
        }

        /// Only the entries about the session `keys` name. An entry under its full id counts for an app that knows
        /// only the short one, so every app decides from the same claims.
        public func about(_ keys: Keys) -> Snapshot {
            var found: [String: Entry] = [:]
            for key in keys.all {
                if let entry = entries[key] { found[key] = entry }
                for full in fullIDs[key] ?? [] { found[full] = entries[full] }
            }
            return Snapshot(entries: found)
        }

        /// The freshest claim among `keys` that is not older than ``ownerMaxAge``
        /// (nor further ahead of `now` than ``clockSkew``).
        public func owner(for keys: Keys, now: Date = Date()) -> Entry? {
            about(keys).entries.values
                .filter { now.timeIntervalSince($0.at) <= SessionOwners.ownerMaxAge && $0.at.timeIntervalSince(now) <= SessionOwners.clockSkew }
                .max { ($0.at, $0.app) < ($1.at, $1.app) }
        }

        /// The snapshot without the claims of apps that are not installed, such as a bundle id an app
        /// was renamed away from. An entry by such an app is dropped, and one that only names it as the
        /// creator loses that name, so neither can own a session or be exported as its owner.
        public func ignoring(uninstalled isInstalled: (String) -> Bool) -> Snapshot {
            var kept: [String: Entry] = [:]
            for (key, var entry) in entries {
                guard isInstalled(entry.app) else { continue }
                if let creator = entry.createdBy, !isInstalled(creator) { entry.createdBy = nil }
                kept[key] = entry
            }
            return Snapshot(entries: kept)
        }

        /// The app that made the session, when an entry says.
        public func creator(for keys: Keys) -> String? {
            about(keys).entries.values.sorted { ($0.at, $0.app) > ($1.at, $1.app) }.compactMap(\.createdBy).first
        }
    }

    public static let maximumFileSize = 1 << 20
    /// How long a claim counts. Older, the file says nothing about who owns the session now.
    public static let ownerMaxAge: TimeInterval = 30 * 24 * 3600
    /// How long an entry is kept at all, for the creator it records.
    public static let entryMaxAge: TimeInterval = 180 * 24 * 3600
    public static let clockSkew: TimeInterval = 5 * 60
    /// The most entries kept; the oldest go first.
    public static let maximumEntries = 5000

    /// `<state home>/agentsmate/session-owner.json`.
    public static func standardURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        DisplayedExport.agentsMateStateDirectory(environment: environment)
            .appendingPathComponent("session-owner.json", isDirectory: false)
    }

    // MARK: Reading

    /// The file at `url`, or an empty snapshot when it cannot be trusted
    /// (see the type's description).
    public static func load(_ url: URL, now: Date = Date()) -> Snapshot {
        guard let data = readPrivate(url), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Snapshot()
        }
        var entries: [String: Entry] = [:]
        for (key, value) in object {
            guard !key.isEmpty, let fields = value as? [String: Any], let app = fields["app"] as? String, !app.isEmpty,
                  let text = fields["at"] as? String, let at = parseDate(text),
                  now.timeIntervalSince(at) <= entryMaxAge else { continue }
            let creator = (fields["created_by"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            entries[key] = Entry(app: app, at: at, createdBy: creator, host: validHost(fields["host"]))
        }
        return Snapshot(entries: entries)
    }

    /// The bytes of a regular file that the user owns and nobody else can write, within the size limit.
    static func readPrivate(_ url: URL) -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0, info.st_size > 0, info.st_size <= maximumFileSize else { return nil }
        return try? Data(contentsOf: url)
    }

    // MARK: Writing

    /// Record `app` as the owner of the session `keys` name, as of `at`. With
    /// `created`, `app` is also recorded as the session's creator unless an
    /// entry already names one. Returns whether the file was written.
    @discardableResult
    public static func claim(_ keys: Keys, app: String, host: String? = nil, created: Bool = false, at: Date = Date(),
                             in url: URL) -> Bool {
        guard !keys.isEmpty, !app.isEmpty else { return false }
        return update(url, now: at) { entries in
            let creator = keys.all.compactMap { entries[$0]?.createdBy }.first ?? (created ? app : nil)
            for key in keys.all {
                entries[key] = Entry(app: app, at: at, createdBy: entries[key]?.createdBy ?? creator, host: host)
            }
        }
    }

    /// Take the entries `remote` holds into the file at `url`, the newer
    /// claim of each key winning. Returns whether the file changed.
    @discardableResult
    public static func merge(_ remote: [String: Entry], into url: URL, now: Date = Date()) -> Bool {
        var changed = false
        let wrote = update(url, now: now) { entries in
            let merged = mergeEntries(entries, remote, now: now)
            changed = merged != entries
            entries = merged
        }
        return wrote && changed
    }

    /// Forget the session `keys` name.
    @discardableResult
    public static func release(_ keys: Keys, in url: URL, now: Date = Date()) -> Bool {
        update(url, now: now) { entries in
            for key in Snapshot(entries: entries).about(keys).entries.keys { entries.removeValue(forKey: key) }
        }
    }

    static func update(_ url: URL, now: Date, _ change: (inout [String: Entry]) -> Void) -> Bool {
        let folder = url.deletingLastPathComponent()
        let fm = FileManager.default
        guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
        else { return false }
        let lock = open(url.path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { return false }
        defer { close(lock) }
        var locked = false
        for _ in 0..<100 where !locked {
            if flock(lock, LOCK_EX | LOCK_NB) == 0 { locked = true } else { usleep(20_000) }
        }
        guard locked else { return false }
        defer { flock(lock, LOCK_UN) }
        var entries = load(url, now: now).entries
        change(&entries)
        if entries.count > maximumEntries {
            for key in entries.sorted(by: { $0.value.at < $1.value.at }).prefix(entries.count - maximumEntries).map(\.key) {
                entries.removeValue(forKey: key)
            }
        }
        var object: [String: Any] = [:]
        for (key, entry) in entries {
            var fields: [String: Any] = ["app": entry.app, "at": formatter.string(from: entry.at)]
            if let creator = entry.createdBy { fields["created_by"] = creator }
            if let host = entry.host { fields["host"] = host }
            object[key] = fields
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return false }
        return (try? DisplayedExport.write(data, to: url)) != nil
    }

    /// A host name that is safe to keep: a plain ssh alias.
    static func validHost(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty, text.count <= 64, !text.hasPrefix("-"),
              text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) else { return nil }
        return text
    }

    // MARK: Sharing between Macs

    /// Two sets of claims as one: per key the newest `at` wins, a tie going to
    /// the greater host then app name so every Mac settles on the same one.
    /// Claims older than ``entryMaxAge`` go, and the oldest past ``maximumEntries``.
    public static func mergeEntries(_ a: [String: Entry], _ b: [String: Entry], now: Date = Date()) -> [String: Entry] {
        var merged = a
        for (key, entry) in b {
            if let held = merged[key] {
                if (entry.at, entry.host ?? "", entry.app) > (held.at, held.host ?? "", held.app) { merged[key] = entry }
            } else {
                merged[key] = entry
            }
        }
        merged = merged.filter { now.timeIntervalSince($0.value.at) <= entryMaxAge }
        if merged.count > maximumEntries {
            for key in merged.sorted(by: { $0.value.at < $1.value.at }).prefix(merged.count - maximumEntries).map(\.key) {
                merged.removeValue(forKey: key)
            }
        }
        return merged
    }

    /// How long a Mac may go unheard before its claims stop counting here.
    public static let hostMaxSilence: TimeInterval = 10 * 60

    /// The claims every Mac shares through the hub, and when each Mac last
    /// reported in:
    ///
    /// ```json
    /// {"version": 1, "entries": {"<key>": {"app": "…", "at": "…", "host": "…"}}, "hosts": {"<host>": "<time>"}}
    /// ```
    public struct SharedFile: Equatable, Sendable {
        public var entries: [String: Entry]
        public var hosts: [String: Date]

        public init(entries: [String: Entry] = [:], hosts: [String: Date] = [:]) {
            self.entries = entries
            self.hosts = hosts
        }

        /// The file as the hub holds it. One that is too big, not an object of
        /// the right shape, or has no usable part reads as empty; a claim or
        /// host that cannot be read is skipped.
        public static func decode(_ data: Data?, now: Date = Date()) -> SharedFile {
            guard let data, !data.isEmpty, data.count <= maximumFileSize,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return SharedFile() }
            var file = SharedFile()
            for (key, value) in (object["entries"] as? [String: Any]) ?? [:] {
                guard !key.isEmpty, let fields = value as? [String: Any], let app = fields["app"] as? String, !app.isEmpty,
                      let text = fields["at"] as? String, let at = parseDate(text),
                      now.timeIntervalSince(at) <= entryMaxAge, at.timeIntervalSince(now) <= clockSkew else { continue }
                let creator = (fields["created_by"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                file.entries[key] = Entry(app: app, at: at, createdBy: creator, host: validHost(fields["host"]))
            }
            for (host, value) in (object["hosts"] as? [String: Any]) ?? [:] {
                guard validHost(host) != nil, let text = value as? String, let at = parseDate(text),
                      at.timeIntervalSince(now) <= clockSkew else { continue }
                file.hosts[host] = at
            }
            return file
        }

        public func encoded() throws -> Data {
            var entries: [String: Any] = [:]
            for (key, entry) in self.entries {
                var fields: [String: Any] = ["app": entry.app, "at": SessionOwners.formatter.string(from: entry.at)]
                if let creator = entry.createdBy { fields["created_by"] = creator }
                if let host = entry.host { fields["host"] = host }
                entries[key] = fields
            }
            let hosts = self.hosts.mapValues { SessionOwners.formatter.string(from: $0) }
            return try JSONSerialization.data(withJSONObject: ["version": 1, "entries": entries, "hosts": hosts] as [String: Any],
                                              options: [.prettyPrinted, .sortedKeys])
        }

        /// Both files as one: newest claim per key, latest report per host.
        public func merged(with other: SharedFile, now: Date = Date()) -> SharedFile {
            SharedFile(entries: SessionOwners.mergeEntries(entries, other.entries, now: now),
                       hosts: hosts.merging(other.hosts) { max($0, $1) })
        }

        /// Whether `host` has reported within ``hostMaxSilence`` of `now`.
        public func isFresh(_ host: String, now: Date = Date()) -> Bool {
            guard let seen = hosts[host] else { return false }
            return now.timeIntervalSince(seen) <= SessionOwners.hostMaxSilence
        }
    }

    // MARK: Deciding

    public enum Reason: String, Equatable, Sendable {
        /// The lane is not shared, so this app is the only one that lists it.
        case unshared
        /// An app claimed it by working in it.
        case recorded
        /// Nobody has worked in it since the claims aged out; the app that made it.
        case creator
        /// Nothing recorded: the lowest bundle id among the apps listing it.
        case tieBreak
    }

    public struct Decision: Equatable, Sendable {
        public var owner: String
        public var reason: Reason
        /// The Mac the owner is on, when it is not this one.
        public var host: String?

        public init(owner: String, reason: Reason, host: String? = nil) {
            self.owner = owner
            self.reason = reason
            self.host = host
        }
    }

    /// How an app lists a session.
    public enum Listing: Int, Comparable, Sendable {
        /// Not at all, as its `displayed.json` says.
        case none
        /// As a session it found running, in no row of its own.
        case found
        /// As a row of its own, or the app has not said what it lists.
        case own

        public static func < (a: Listing, b: Listing) -> Bool { a.rawValue < b.rawValue }
    }

    /// How long a claim stands for a row its app has not written to its `displayed.json` yet.
    public static let exportGrace: TimeInterval = 60

    /// The app that should notify about the session `keys` name: this app
    /// (`me`) for an unshared lane, else one app among those that are running.
    ///
    /// Only the apps that list the session best are asked: those with a row of
    /// their own for it, or, when there is none, those that found it running.
    /// A claim by an app that lists it less well, or no longer, does not
    /// silence the one that does. Among them it is the app that last worked in
    /// it; else the app that created it; else the lowest bundle id. `listing`
    /// says how this app lists it and `peers` how the others do, so every app
    /// comes to the same answer.
    ///
    /// An app that is not running (`isRunning` says no; this app always is)
    /// cannot notify, so it is passed over:
    /// an alert that needs the person is never left to a closed app.
    ///
    /// With `myHost`, the newest claim decides which Mac speaks. One made on
    /// another Mac is that Mac's: its app is the owner whatever bundle id this
    /// app has, and this app stays silent, as long as `hostIsFresh` says that
    /// Mac has reported in lately. When it has not, its claims are ignored and
    /// the rules above decide locally. That holds for an unshared lane too,
    /// but only for a claim by this same app, since no other app lists the lane.
    public static func decide(keys: Keys, me: String, isShared: Bool, listing: Listing = .own, snapshot: Snapshot,
                              peers: () -> PeerIndex, isRunning: (String) -> Bool = { _ in true },
                              myHost: String? = nil, hostIsFresh: (String) -> Bool = { _ in false },
                              now: Date = Date()) -> Decision {
        let about = snapshot.about(keys)
        let latest = about.owner(for: keys, now: now)
        var remote: Entry?
        if let latest, let myHost, let host = latest.host, host != myHost, hostIsFresh(host) { remote = latest }
        if !isShared {
            if let remote, remote.app == me { return Decision(owner: me, reason: .recorded, host: remote.host) }
            return Decision(owner: me, reason: .unshared)
        }
        if let remote { return Decision(owner: remote.app, reason: .recorded, host: remote.host) }

        let index = peers()
        let claims = about.entries.filter { myHost == nil || $0.value.host == nil || $0.value.host == myHost }
        let creator = about.creator(for: keys)
        var listings = [me: listing]
        for app in index.apps(listing: keys).union(claims.values.map(\.app)).union([creator].compactMap { $0 })
            where app != me && isRunning(app) {
            let claimed = claims.values.filter { $0.app == app }.map(\.at).max()
            listings[app] = index.listing(of: app, keys: keys, claimedAt: claimed, now: now)
        }
        let best = listings.values.max() ?? listing
        let able = Set(listings.filter { $0.value == best }.keys)
        if let entry = Snapshot(entries: claims.filter { able.contains($0.value.app) }).owner(for: keys, now: now) {
            return Decision(owner: entry.app, reason: .recorded)
        }
        if let creator, able.contains(creator) { return Decision(owner: creator, reason: .creator) }
        return Decision(owner: able.min() ?? me, reason: .tieBreak)
    }

    // MARK: Other apps listing a session

    /// How old another app's `displayed.json` may be and still say what it lists.
    public static let peerMaxAge: TimeInterval = 7 * 24 * 3600

    /// What the other apps list, as their `displayed.json` files say.
    public struct PeerIndex: Equatable, Sendable {
        /// When each app whose file could be read wrote it.
        public private(set) var writtenAt: [String: Date] = [:]
        private var own: [String: Set<String>] = [:]
        private var found: [String: Set<String>] = [:]

        public init() {}

        /// Record that `app` wrote what it lists: the keys of its own rows and of the sessions it only found.
        public mutating func add(_ app: String, own: [String], found: [String] = [], writtenAt: Date) {
            self.writtenAt[app] = writtenAt
            for key in own { for form in Self.forms(of: key) { self.own[form, default: []].insert(app) } }
            for key in found { for form in Self.forms(of: key) { self.found[form, default: []].insert(app) } }
        }

        private static func forms(of key: String) -> [String] { [key] + [SessionOwners.shortID(of: key)].compactMap { $0 } }

        /// The apps that list the session, whichever way.
        public func apps(listing keys: Keys) -> Set<String> {
            keys.all.reduce(into: []) { $0.formUnion(own[$1] ?? []); $0.formUnion(found[$1] ?? []) }
        }

        /// How `app` lists the session. An app whose file could not be read counts as having it, as does one that
        /// claimed it a moment ago and has not written its file since.
        func listing(of app: String, keys: Keys, claimedAt: Date?, now: Date) -> Listing {
            guard let written = writtenAt[app] else { return .own }
            if keys.all.contains(where: { own[$0]?.contains(app) == true }) { return .own }
            if let claimedAt, claimedAt > written, now.timeIntervalSince(claimedAt) <= SessionOwners.exportGrace { return .own }
            return keys.all.contains { found[$0]?.contains(app) == true } ? .found : .none
        }
    }

    /// What the other apps list, from `<state home>/agentsmate/<bundle id>/displayed.json`.
    /// A file that is not private, or old, is skipped. One from before
    /// ``DisplayedExport/sessionKeys`` is read from its rows.
    public static func peerIndex(excluding me: String, now: Date = Date(),
                                 environment: [String: String] = ProcessInfo.processInfo.environment) -> PeerIndex {
        let root = DisplayedExport.agentsMateStateDirectory(environment: environment)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var index = PeerIndex()
        for name in names where !name.hasPrefix(".") {
            let file = root.appendingPathComponent(name, isDirectory: true).appendingPathComponent("displayed.json")
            guard let data = readPrivate(file), let export = try? DisplayedExport.decoder.decode(DisplayedExport.self, from: data),
                  export.schemaVersion == DisplayedExport.schemaVersion, export.app.bundleID != me,
                  let written = export.writtenAt, now.timeIntervalSince(written) <= peerMaxAge else { continue }
            let keys = export.sessionKeys ?? DisplayedExport.SessionKeys(rows: export.rows + export.allAgents)
            index.add(export.app.bundleID, own: keys.own, found: keys.found, writtenAt: written)
        }
        return index
    }

    // MARK: Watching

    /// Calls `onChange` (on `queue`) when something in the file's folder
    /// changes: a rename into place changes the folder, not the old file.
    public final class Watcher: @unchecked Sendable {
        private let source: DispatchSourceFileSystemObject?

        public init?(file url: URL, queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) {
            let folder = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let fd = open(folder.path, O_EVTONLY)
            guard fd >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
            source.setEventHandler(handler: onChange)
            source.setCancelHandler { close(fd) }
            source.resume()
            self.source = source
        }

        deinit { source?.cancel() }
    }

    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let plainFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func parseDate(_ text: String) -> Date? {
        formatter.date(from: text) ?? plainFormatter.date(from: text)
    }
}
