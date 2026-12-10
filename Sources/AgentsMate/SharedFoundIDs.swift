import Foundation

/// The id a session found running has in the shared list, the same on every
/// Mac. A found row's own id names the Mac its session runs on, and names
/// this Mac as empty, so the same session had a different id on each Mac.
/// The shared id always carries the Mac's name from the hosts registry.
///
/// Ids saved before this carry an empty Mac name. They are never rewritten:
/// a Mac reads one as the hub's session, once, as it takes the list in
/// (``localEntries(_:selfName:hub:closed:)``), and its own rows keep the ids
/// they have, so what is saved here (names, pins, hidden entries) still applies.
enum SharedFoundIDs {
    private static let prefix = "agentsmate.detached:"
    private static let separator: Character = "\u{1}"

    /// The pieces of a found row's id around its host, or nil for any other id.
    private static func parts(_ id: String) -> (head: Substring, host: Substring, tail: Substring)? {
        guard id.hasPrefix(prefix), let first = id.firstIndex(of: separator) else { return nil }
        let afterFirst = id.index(after: first)
        guard let second = id[afterFirst...].firstIndex(of: separator) else { return nil }
        return (id[..<first], id[afterFirst..<second], id[second...])
    }

    private static func make(_ parts: (head: Substring, host: Substring, tail: Substring), host: String) -> String {
        String(parts.head) + String(separator) + host + String(parts.tail)
    }

    /// The shared id of a row this Mac holds under `id`.
    static func shared(_ id: String, selfName: String?) -> String {
        guard let selfName, !selfName.isEmpty, let p = parts(id), p.host.isEmpty else { return id }
        return make(p, host: selfName)
    }

    /// Whether `id` names a found row, under the Mac's name or from before it was part of the id.
    static func isFound(_ id: String) -> Bool { parts(id) != nil }

    /// Whether `id` is a found row's id from before the Mac's name was part of it.
    static func isLegacy(_ id: String) -> Bool { parts(id)?.host.isEmpty == true }

    /// The id this Mac holds a row under, for a shared id.
    static func local(_ id: String, selfName: String?) -> String {
        guard let selfName, !selfName.isEmpty, let p = parts(id), p.host == Substring(selfName) else { return id }
        return make(p, host: "")
    }

    /// The shared id a close in the list names: a legacy found row's id is the hub's session, as a legacy entry is.
    static func closedID(_ id: String, hub: String?) -> String {
        guard let hub, !hub.isEmpty, let p = parts(id), p.host.isEmpty else { return id }
        return make(p, host: hub)
    }

    /// The legacy form of a shared id that names the hub's session, or nil for any other id.
    static func legacyID(_ id: String, hub: String) -> String? {
        guard !hub.isEmpty, let p = parts(id), p.host == Substring(hub) else { return nil }
        return make(p, host: "")
    }

    /// The list's entries as this Mac holds them: the ids of found rows turned
    /// into this Mac's own. A legacy entry stands for the hub's session, and
    /// is skipped when an entry with the shared id exists or was closed. Only
    /// reads: nothing in the list or in what is saved here is changed.
    static func localEntries(_ entries: [SharedLaneList.Lane], selfName: String?, hub: String?,
                             closed: Set<String> = []) -> [SharedLaneList.Lane] {
        let present = Set(entries.map(\.id))
        var out: [SharedLaneList.Lane] = []
        var seen: Set<String> = []
        for var entry in entries {
            guard parts(entry.id) != nil else { out.append(entry); continue }
            var shared = entry.id
            if isLegacy(entry.id) {
                guard let hub, !hub.isEmpty, let p = parts(entry.id) else { out.append(entry); continue }
                shared = make(p, host: hub)
                if present.contains(shared) || closed.contains(shared) { continue }
            }
            entry.id = local(shared, selfName: selfName)
            guard seen.insert(entry.id).inserted else { continue }
            out.append(entry)
        }
        return out
    }

    /// The same for the lanes this Mac held when a sync began.
    static func localEntries(_ entries: [SharedLaneList.Lane], selfName: String?) -> [SharedLaneList.Lane] {
        entries.map { entry in
            var entry = entry
            entry.id = local(entry.id, selfName: selfName)
            return entry
        }
    }
}
