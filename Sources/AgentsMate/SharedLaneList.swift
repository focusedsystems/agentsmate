import Foundation
import AgentsMateStatus

/// The lanes one app has open on every Mac, kept as one file on the hub
/// (`~/.local/state/agentsmate/<app id>/lanes.json`) so the app opened on
/// any Mac shows the same lanes, each attaching the same session.
///
/// A lane is known by its ``Lane/id`` alone, never its folder: two lanes in
/// one folder differ by id and ``Lane/variant``. Copies are merged lane by
/// lane, the newer ``Lane/updated`` winning, and a lane in ``closed`` with a
/// time at or after its `updated` stays closed, so a Mac that has not
/// synced for a while cannot bring it back. See `docs/shared-lanes.md`.
public struct SharedLaneList: Equatable, Sendable {
    public struct Lane: Equatable, Sendable {
        /// Reused forever; it is the lane's `$AGENTSMATE_LANE`.
        public var id: String
        public var title: String?
        /// When ``title`` last changed, on the Mac that changed it. Nil for a
        /// copy written before this field existed, or by a build that does not
        /// know it: that copy's name never beats one with a time. The name
        /// is merged on this alone, apart from the rest of the lane, so a pin
        /// or a move made with an old name cannot carry it over a newer one.
        public var titleUpdated: Date?
        /// The folder, with the home folder written `~`.
        public var directory: String?
        public var backendID: String
        /// The wrapper a ``CommandLaneBackend`` that passes the folder runs,
        /// so a lane can be started without the app.
        public var command: String?
        /// That backend's ``CommandLaneBackend/variantFlag``.
        public var variantFlag: String?
        /// Nil for the first lane in a folder.
        public var variant: String?
        /// The host the lane runs on; nil is the hub.
        public var host: String?
        public var section: String?
        public var pinned: Bool?
        /// The icon the person chose, in ``LaneIcon/stringValue`` form.
        public var icon: String?
        /// The colour the person chose, as `#RRGGBB`.
        public var tint: String?
        /// The session the lane attaches by name; see ``AgentLane/sessionName``.
        public var sessionName: String?
        /// The session's short id; see ``AgentLane/agentSessionID``.
        public var agentSessionID: String?
        /// True for a row the app itself lists (one its own registry
        /// defines, or a session found running) that this entry only names,
        /// pins, colours or files. It never makes a row on another Mac.
        public var overlay: Bool?
        /// The agent the person reopened a row the app lists itself as
        /// (a backend id), on whichever Mac they did it. Nil runs the row on
        /// the agent the app gives it. Every Mac runs the row on this one,
        /// so the Macs never differ in it.
        public var agent: String?
        /// The title the lane was given when it was made (such as the agent
        /// and folder), shown while the person has not named it. Nil when it
        /// is the one any Mac derives from the session name or folder. It
        /// never changes after the lane is made, so every Mac shows the same.
        public var madeTitle: String?
        public var order: Int
        public var updated: Date

        public init(id: String, title: String? = nil, directory: String? = nil, backendID: String,
                    command: String? = nil, variantFlag: String? = nil, variant: String? = nil,
                    host: String? = nil, section: String? = nil, pinned: Bool? = nil,
                    icon: String? = nil, tint: String? = nil, sessionName: String? = nil,
                    agentSessionID: String? = nil, overlay: Bool? = nil, titleUpdated: Date? = nil,
                    agent: String? = nil, madeTitle: String? = nil,
                    order: Int = 0, updated: Date = SharedLaneList.now()) {
            self.titleUpdated = titleUpdated
            self.agent = agent
            self.madeTitle = madeTitle
            self.icon = icon
            self.tint = tint
            self.sessionName = sessionName
            self.agentSessionID = agentSessionID
            self.overlay = overlay
            self.id = id
            self.title = title
            self.directory = directory
            self.backendID = backendID
            self.command = command
            self.variantFlag = variantFlag
            self.variant = variant
            self.host = host
            self.section = section
            self.pinned = pinned
            self.order = order
            self.updated = updated
        }

        /// Whether two copies say the same thing, apart from where the lane
        /// sits in the list and when it was last changed. `backendID` is
        /// the agent a row started on and never a change to it (it is still
        /// written, for readers that require it), so two copies that differ
        /// only in it are the same. The agent a row the app lists itself was
        /// reopened as is ``agent``, and a change of it is a change.
        public func sameContent(as other: Lane) -> Bool {
            var a = self, b = other
            a.order = 0; b.order = 0
            a.updated = .distantPast; b.updated = .distantPast
            a.titleUpdated = nil; b.titleUpdated = nil
            b.backendID = a.backendID
            return a == b
        }
    }

    /// A lane closed on some Mac, and when.
    public struct Closed: Codable, Equatable, Sendable {
        public var id: String
        public var at: Date

        public init(id: String, at: Date) {
            self.id = id
            self.at = at
        }
    }

    /// The sidebar's status filter switches, shared between Macs. Each one
    /// carries the time it last changed, and the later change wins.
    public struct Filters: Equatable, Sendable {
        public struct Entry: Equatable, Sendable {
            public var on: Bool
            public var updated: Date

            public init(on: Bool, updated: Date) {
                self.on = on
                self.updated = updated
            }
        }

        /// The names of the switches the list carries. Anything else in a
        /// file is ignored, so a later build can add one.
        public static let names = ["open", "running", "waiting", "idle", "unread", "pinned",
                                   "agentClaude", "agentCodex", "agentLocal", "agentOther"]

        public var entries: [String: Entry]

        public init(entries: [String: Entry] = [:]) { self.entries = entries }

        subscript(name: String) -> Entry? { entries[name] }

        /// Every switch's newest entry; on the same second, the one that is on.
        static func merge(_ copies: [Filters?]) -> Filters? {
            var merged: [String: Entry] = [:]
            for copy in copies.compactMap({ $0 }) {
                for (name, entry) in copy.entries {
                    if let held = merged[name] {
                        if entry.updated > held.updated || (entry.updated == held.updated && entry.on && !held.on) {
                            merged[name] = entry
                        }
                    } else {
                        merged[name] = entry
                    }
                }
            }
            return merged.isEmpty ? nil : Filters(entries: merged)
        }
    }

    /// What this Mac has for the sidebar settings that are shared besides the
    /// filters: the order of the person's sections and how the list is sorted
    /// (a ``LaneLayout/Sort`` raw value). Which sections are folded stays per Mac.
    public struct LayoutValues: Equatable, Sendable {
        public var sections: [String]
        public var sort: String

        public init(sections: [String], sort: String) {
            self.sections = sections
            self.sort = sort
        }
    }

    /// The shared sidebar settings, each with the time it last changed. The
    /// later change wins, and a Mac with no time for a setting takes the list's.
    public struct LayoutSettings: Equatable, Sendable {
        public struct Sections: Equatable, Sendable {
            public var names: [String]
            public var updated: Date

            public init(names: [String], updated: Date) {
                self.names = names
                self.updated = updated
            }
        }

        public struct Sort: Equatable, Sendable {
            public var value: String
            public var updated: Date

            public init(value: String, updated: Date) {
                self.value = value
                self.updated = updated
            }
        }

        public var sections: Sections?
        public var sort: Sort?

        public init(sections: Sections? = nil, sort: Sort? = nil) {
            self.sections = sections
            self.sort = sort
        }

        var isEmpty: Bool { sections == nil && sort == nil }

        /// Each setting's newest entry; on the same second, the greater value, so every Mac settles on one.
        static func merge(_ copies: [LayoutSettings?]) -> LayoutSettings? {
            var sections: Sections?
            var sort: Sort?
            for copy in copies.compactMap({ $0 }) {
                if let theirs = copy.sections {
                    if let held = sections {
                        if theirs.updated > held.updated
                            || (theirs.updated == held.updated && theirs.names.joined(separator: "\u{1}") > held.names.joined(separator: "\u{1}")) {
                            sections = theirs
                        }
                    } else {
                        sections = theirs
                    }
                }
                if let theirs = copy.sort {
                    if let held = sort {
                        if theirs.updated > held.updated || (theirs.updated == held.updated && theirs.value > held.value) { sort = theirs }
                    } else {
                        sort = theirs
                    }
                }
            }
            let merged = LayoutSettings(sections: sections, sort: sort)
            return merged.isEmpty ? nil : merged
        }
    }

    /// The lane, or Home, the person had open on the Mac they last changed it
    /// on, with when. Nil lane is Home. The later change wins. A Mac takes it
    /// only when the person arrives there (see `docs/shared-lanes.md`).
    public struct Selection: Equatable, Sendable {
        /// The lane's shared id (``SharedFoundIDs/shared(_:selfName:)``), or nil for Home.
        public var laneID: String?
        public var updated: Date

        public init(laneID: String?, updated: Date) {
            self.laneID = laneID
            self.updated = updated
        }

        /// The newest entry; on the same second, the greater id (Home least), so every Mac settles on one.
        static func merge(_ copies: [Selection?]) -> Selection? {
            var best: Selection?
            for copy in copies.compactMap({ $0 }) {
                guard let held = best else { best = copy; continue }
                if copy.updated > held.updated || (copy.updated == held.updated && (copy.laneID ?? "") > (held.laneID ?? "")) { best = copy }
            }
            return best
        }
    }

    public static let currentVersion = 1
    /// How long a closed lane is remembered.
    public static let tombstoneLifetime: TimeInterval = 7 * 24 * 60 * 60
    /// How long the close of a found row (its row hidden on every Mac) is remembered. A Mac that has not
    /// synced for longer than ``tombstoneLifetime`` should still hide it.
    public static let foundTombstoneLifetime: TimeInterval = 90 * 24 * 60 * 60

    public var version: Int
    public var lanes: [Lane]
    public var closed: [Closed]
    /// False when the list only mirrors rows between Macs: a tool that
    /// restarts sessions after a reboot (`agent-lanes-restore`) must leave
    /// every lane in it alone. Once any copy says false, the merge stays false.
    public var restore: Bool
    /// The sidebar's filter switches. Nil until a Mac shares them, and never
    /// written when nil, so a file from before them reads the same.
    public var filters: Filters?
    /// The order of the person's sections and the sort. Nil until a Mac shares
    /// them, and never written when nil, so a file from before them reads the same.
    public var layout: LayoutSettings?
    /// The lane or Home that is open. Nil until a Mac shares it, and never
    /// written when nil, so a file from before it reads the same and an older
    /// app ignores it.
    public var selection: Selection?

    public init(lanes: [Lane] = [], closed: [Closed] = [], restore: Bool = true, filters: Filters? = nil,
                layout: LayoutSettings? = nil, selection: Selection? = nil) {
        self.selection = selection
        self.filters = filters
        self.layout = layout
        self.version = Self.currentVersion
        self.lanes = lanes
        self.closed = closed
        self.restore = restore
    }

    public func lane(_ id: String) -> Lane? { lanes.first { $0.id == id } }

    /// Now, to the second, as the file records times.
    public static func now() -> Date {
        Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    }

    // MARK: Merging

    /// Every copy merged: per lane the newest `updated` wins (a later copy
    /// on a tie), the newest close per id is kept, a lane closed at or after
    /// its `updated` is dropped, and closes older than a week, or older than
    /// the lane they name, are forgotten.
    public static func merge(_ copies: [SharedLaneList], now: Date = SharedLaneList.now(),
                             generated: Set<String> = []) -> SharedLaneList {
        var closedAt: [String: Date] = [:]
        var lanes: [String: Lane] = [:]
        var firstSeen: [String] = []
        let restore = copies.allSatisfy(\.restore)
        var titles: [String: Lane] = [:]
        for copy in copies {
            for close in copy.closed {
                closedAt[close.id] = max(closedAt[close.id] ?? .distantPast, close.at)
            }
            for lane in copy.lanes {
                if let held = titles[lane.id] {
                    if nameWins(lane, over: held, now: now) { titles[lane.id] = lane }
                } else {
                    titles[lane.id] = lane
                }
                if let held = lanes[lane.id] {
                    if lane.updated >= held.updated { lanes[lane.id] = lane }
                } else {
                    lanes[lane.id] = lane
                    firstSeen.append(lane.id)
                }
            }
        }
        var live = firstSeen.compactMap { id -> Lane? in
            guard var lane = lanes[id] else { return nil }
            // The name is the newest change of the name, whichever copy of the
            // rest of the lane won. Copies with no time for it never decide.
            if let named = titles[id], let at = named.titleUpdated {
                lane.title = named.title
                lane.titleUpdated = min(at, now.addingTimeInterval(maxClockSkew))
            } else if lane.titleUpdated != nil {
                lane.titleUpdated = nil
            }
            if let at = closedAt[id], at >= lane.updated { return nil }
            return lane
        }
        // Rows on one backend session are one lane: the oldest stays, and the
        // rest are closed so every other copy drops them too.
        let duplicates = duplicates(in: live, generated: generated)
        if !duplicates.isEmpty {
            for lane in live where duplicates[lane.id] != nil {
                closedAt[lane.id] = max(now, lane.updated)
            }
            live.removeAll { duplicates[$0.id] != nil }
        }
        let liveIDs = Set(live.map(\.id))
        let cutoff = now.addingTimeInterval(-tombstoneLifetime)
        let foundCutoff = now.addingTimeInterval(-foundTombstoneLifetime)
        var closed: [Closed] = []
        for (id, at) in closedAt where at > (SharedFoundIDs.isFound(id) ? foundCutoff : cutoff) && !liveIDs.contains(id) {
            closed.append(Closed(id: id, at: at))
        }
        closed.sort { (a: Closed, b: Closed) -> Bool in a.at == b.at ? a.id < b.id : a.at < b.at }
        let indexed: [(offset: Int, element: Lane)] = Array(live.enumerated())
        let ordered: [Lane] = indexed.sorted { (a, b) -> Bool in
            if a.element.order != b.element.order { return a.element.order < b.element.order }
            return a.offset < b.offset
        }.map { $0.element }
        return SharedLaneList(lanes: ordered, closed: closed, restore: restore,
                              filters: Filters.merge(copies.map(\.filters)),
                              layout: LayoutSettings.merge(copies.map(\.layout)),
                              selection: Selection.merge(copies.map(\.selection)))
    }

    /// How far ahead of this Mac's clock a name's time is believed. A Mac
    /// whose clock runs fast can hold a name no longer than this past the
    /// others' changes.
    static let maxClockSkew: TimeInterval = 5 * 60

    /// Whether `a`'s name beats `b`'s: the later change of the name wins, a
    /// copy with no time never beats one with a time, and the same time
    /// goes to the greater name, so every Mac settles on the same one.
    static func nameWins(_ a: Lane, over b: Lane, now: Date) -> Bool {
        switch (a.titleUpdated, b.titleUpdated) {
        case (nil, _): return false
        case (_?, nil): return true
        case (let x?, let y?):
            let limit = now.addingTimeInterval(maxClockSkew)
            let (ax, by) = (min(x, limit), min(y, limit))
            if ax != by { return ax > by }
            return (a.title ?? "") > (b.title ?? "")
        }
    }

    /// One sync's merge. `local` is this Mac's lanes as they stand, their
    /// `updated` ignored: a lane unchanged since `base` (the list as last
    /// synced) keeps base's time and anything else changed here now.
    ///
    /// A lane this Mac has never synced is merged, never dropped and never
    /// just overwritten. One `remote` lacks is added, stamped `edited` (when
    /// this Mac last changed its layout, else now). One `remote` has too is
    /// the union of both copies: the fields of the newer copy win, and it is
    /// pinned when either copy was. `closing` are the lanes closed here since
    /// the last sync, `reopening` are the hidden found rows reopened here since, and `restores` is whether a tool may restart the list's
    /// lanes after a reboot.
    public static func reconcile(local: [Lane], base: SharedLaneList, remote: SharedLaneList,
                                 closing: [Closed], restores: Bool = true, edited: Date? = nil,
                                 now: Date = SharedLaneList.now(), generated: Set<String> = [],
                                 filters localFilters: [String: Bool] = [:],
                                 layout localLayout: LayoutValues? = nil,
                                 reopening: Set<String> = [],
                                 selection localSelection: Selection? = nil,
                                 listedRowsMove: Bool = false) -> SharedLaneList {
        // A found row's hide the person undid here: the list's record of it is dropped, so no Mac hides it.
        var remote = remote
        if !reopening.isEmpty { remote.closed.removeAll { reopening.contains($0.id) } }
        let moved = movedLanes(local: local, base: base, listedRowsMove: listedRowsMove)
        let reordered = !moved.isEmpty
        var changedInPlace: Set<String> = []
        let stamped = local.map { lane -> Lane in
            var lane = lane
            let theirs = remote.lane(lane.id)
            // A listed row's `backendID` is the one the list already has; the
            // agent it was reopened as travels in `agent`, merged as content.
            if lane.overlay == true, let theirs, theirs.overlay == true { lane.backendID = theirs.backendID }
            // So is the agent of a row the person opened: a Mac keeps the one
            // the list holds and only a row new to the list takes its own.
            if lane.overlay != true, let theirs, theirs.overlay != true { lane.backendID = theirs.backendID }
            if let known = base.lane(lane.id) {
                // The name's own time: when the person or the session changed
                // it, kept while it stays what the last sync saw.
                if lane.title != known.title { lane.titleUpdated = lane.titleUpdated ?? now }
                else { lane.titleUpdated = known.titleUpdated ?? lane.titleUpdated }
                guard known.sameContent(as: lane) else {
                    lane.updated = now
                    // A change of content is not a move: the row stays where the list has it.
                    if let theirs { lane.order = theirs.order }
                    if !moved.contains(lane.id) { changedInPlace.insert(lane.id) }
                    return lane
                }
                // Unchanged here, so the hub's copy stands, even one changed
                // within the same second as the last sync. A lane moved in
                // the list here keeps the hub's content at its new place.
                if var theirs {
                    if moved.contains(lane.id) { theirs.updated = now }
                    return theirs
                }
                lane.updated = moved.contains(lane.id) ? now : known.updated
            } else if let theirs {
                return firstMerge(mine: lane, theirs: theirs, edited: edited, now: now)
            } else {
                if lane.title != nil { lane.titleUpdated = lane.titleUpdated ?? min(edited ?? now, now) }
                lane.updated = min(edited ?? now, now)
            }
            return lane
        }
        let mine = SharedLaneList(lanes: stamped, closed: closing, restore: restores,
                                  filters: stampedFilters(local: localFilters, base: base.filters, remote: remote.filters, now: now),
                                  layout: stampedLayout(local: localLayout, base: base.layout, remote: remote.layout, now: now),
                                  selection: localSelection.map { Selection(laneID: $0.laneID, updated: min($0.updated, now)) })
        var merged = merge([remote, mine], now: now, generated: generated)
        if reordered {
            // The rows this Mac holds take its order, each into a place one
            // of them already held; every other row keeps its place, and so
            // does a row changed here that the person did not move.
            let present = Set(merged.lanes.map(\.id))
            var wanted = local.filter { (listedRowsMove || $0.overlay != true) && present.contains($0.id)
                && !changedInPlace.contains($0.id) }
                .map(\.id)[...]
            let held = Set(wanted)
            let byID = Dictionary(merged.lanes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            merged.lanes = merged.lanes.map { lane in
                held.contains(lane.id) ? (wanted.popFirst().flatMap { byID[$0] } ?? lane) : lane
            }
        }
        for index in merged.lanes.indices { merged.lanes[index].order = index }
        return merged
    }

    /// This Mac's filter switches with their times. A switch that differs from
    /// what the last sync saw was changed here, now. One that matches keeps its
    /// time. A switch this Mac has no time for (nothing synced yet) is offered
    /// only where the list has none, so it never replaces another Mac's.
    static func stampedFilters(local: [String: Bool], base: Filters?, remote: Filters?, now: Date) -> Filters? {
        var entries: [String: Filters.Entry] = [:]
        for name in Filters.names {
            if let known = base?[name] {
                if let value = local[name], value != known.on {
                    entries[name] = .init(on: value, updated: now)
                } else {
                    entries[name] = known
                }
            } else if let value = local[name], remote?[name] == nil {
                entries[name] = .init(on: value, updated: now)
            }
        }
        return entries.isEmpty ? nil : Filters(entries: entries)
    }

    /// This Mac's section order and sort with their times, as for the filters:
    /// one that differs from what the last sync saw was changed here, now; one
    /// that matches keeps its time. A Mac with no time for a setting offers it
    /// only where the list has none, and only when it is not the default, so a
    /// Mac that has never set it cannot replace another Mac's.
    static func stampedLayout(local: LayoutValues?, base: LayoutSettings?, remote: LayoutSettings?, now: Date) -> LayoutSettings? {
        guard let local else { return nil }
        var out = LayoutSettings()
        if let known = base?.sections {
            out.sections = local.sections != known.names ? .init(names: local.sections, updated: now) : known
        } else if remote?.sections == nil, !local.sections.isEmpty {
            out.sections = .init(names: local.sections, updated: now)
        }
        if let known = base?.sort {
            out.sort = local.sort != known.value ? .init(value: local.sort, updated: now) : known
        } else if remote?.sort == nil, local.sort != LaneLayout.Sort.manual.rawValue {
            out.sort = .init(value: local.sort, updated: now)
        }
        return out.isEmpty ? nil : out
    }

    /// The lanes whose neighbour above is not the one `base` had, among the
    /// lanes both lists hold: a lane the person moved here, and the one it
    /// now sits above. The lanes the person opened count. A row the app lists
    /// itself counts only once `listedRowsMove` is set, which a Mac does after
    /// it has taken the list's order this launch: until then the app placed it
    /// (as at a restart), so where it sits here is not a move.
    static func movedLanes(local: [Lane], base: SharedLaneList, listedRowsMove: Bool = false) -> Set<String> {
        let mine = local.filter { listedRowsMove || $0.overlay != true }
        let theirs = base.lanes.filter { listedRowsMove || $0.overlay != true }
        let held = Set(theirs.map(\.id)).intersection(mine.map(\.id))
        let before = theirs.map(\.id).filter(held.contains)
        let now = mine.map(\.id).filter(held.contains)
        guard before != now else { return [] }
        func above(_ id: String, in ids: [String]) -> String? {
            guard let index = ids.firstIndex(of: id), index > 0 else { return nil }
            return ids[index - 1]
        }
        return Set(now.filter { above($0, in: before) != above($0, in: now) })
    }

    /// The first time this Mac meets a lane another Mac already shared.
    static func firstMerge(mine: Lane, theirs: Lane, edited: Date?, now: Date) -> Lane {
        if mine.sameContent(as: theirs) { return theirs }
        var mine = mine
        mine.updated = min(edited ?? .distantPast, now)
        var winner = mine.updated > theirs.updated ? mine : theirs
        if mine.pinned == true || theirs.pinned == true { winner.pinned = true }
        if winner.sameContent(as: theirs) {
            winner.updated = theirs.updated
        } else if winner.sameContent(as: mine) {
            winner.updated = mine.updated
        } else {
            winner.updated = now
        }
        return winner
    }

    // MARK: Reading and writing

    public static func decode(_ data: Data) throws -> SharedLaneList {
        try JSONDecoder().decode(SharedLaneList.self, from: data)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }

    // MARK: Paths

    /// `/Users/x/a` → `~/a`, for paths under the home folder.
    public static func tildePath(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let home = home.hasSuffix("/") ? String(home.dropLast()) : home
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// `~/a` → `/Users/x/a`.
    public static func expandedPath(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}

// MARK: Coding

extension SharedLaneList: Codable {
    private enum CodingKeys: String, CodingKey { case version, lanes, closed, restore, filters, layout, selection }

    /// One lane or close that does not decode is skipped, not the file.
    private struct Lenient<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        lanes = (try container.decodeIfPresent([Lenient<Lane>].self, forKey: .lanes) ?? []).compactMap(\.value)
        closed = (try container.decodeIfPresent([Lenient<Closed>].self, forKey: .closed) ?? []).compactMap(\.value)
        restore = try container.decodeIfPresent(Bool.self, forKey: .restore) ?? true
        filters = (try? container.decodeIfPresent(Filters.self, forKey: .filters)) ?? nil
        layout = (try? container.decodeIfPresent(LayoutSettings.self, forKey: .layout)) ?? nil
        selection = (try? container.decodeIfPresent(Selection.self, forKey: .selection)) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(lanes, forKey: .lanes)
        try container.encode(closed, forKey: .closed)
        try container.encode(restore, forKey: .restore)
        if let filters { try container.encode(filters, forKey: .filters) }
        if let layout { try container.encode(layout, forKey: .layout) }
        if let selection { try container.encode(selection, forKey: .selection) }
    }
}

extension SharedLaneList.Selection: Codable {
    private enum CodingKeys: String, CodingKey { case lane, home, updated }

    /// An entry that names neither a lane nor Home, or has no readable time, does not decode.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let at = try SharedLaneDate.decode(container.decode(String.self, forKey: .updated))
        if let lane = try container.decodeIfPresent(String.self, forKey: .lane), !lane.isEmpty {
            self.init(laneID: lane, updated: at)
        } else if try container.decodeIfPresent(Bool.self, forKey: .home) == true {
            self.init(laneID: nil, updated: at)
        } else {
            throw DecodingError.dataCorruptedError(forKey: .lane, in: container, debugDescription: "neither a lane nor Home")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let laneID { try container.encode(laneID, forKey: .lane) } else { try container.encode(true, forKey: .home) }
        try container.encode(SharedLaneDate.encode(updated), forKey: .updated)
    }
}

extension SharedLaneList.LayoutSettings: Codable {
    private enum CodingKeys: String, CodingKey { case sections, sort }

    private struct SectionsWire: Codable {
        var names: [String]
        var updated: String
    }

    private struct SortWire: Codable {
        var value: String
        var updated: String
    }

    /// One setting that does not decode is skipped, not the others.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let wire = try? container.decodeIfPresent(SectionsWire.self, forKey: .sections),
           let at = try? SharedLaneDate.decode(wire.updated) {
            sections = Sections(names: wire.names, updated: at)
        }
        if let wire = try? container.decodeIfPresent(SortWire.self, forKey: .sort),
           let at = try? SharedLaneDate.decode(wire.updated) {
            sort = Sort(value: wire.value, updated: at)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let sections {
            try container.encode(SectionsWire(names: sections.names, updated: SharedLaneDate.encode(sections.updated)), forKey: .sections)
        }
        if let sort {
            try container.encode(SortWire(value: sort.value, updated: SharedLaneDate.encode(sort.updated)), forKey: .sort)
        }
    }
}

extension SharedLaneList.Filters: Codable {
    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private struct Wire: Codable {
        var on: Bool
        var updated: String
    }

    /// One switch that does not decode, or is not one this build knows, is skipped.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        var entries: [String: Entry] = [:]
        for name in Self.names {
            guard let wire = try? container.decodeIfPresent(Wire.self, forKey: Key(stringValue: name)),
                  let at = try? SharedLaneDate.decode(wire.updated) else { continue }
            entries[name] = Entry(on: wire.on, updated: at)
        }
        self.entries = entries
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for name in Self.names {
            guard let entry = entries[name] else { continue }
            try container.encode(Wire(on: entry.on, updated: SharedLaneDate.encode(entry.updated)), forKey: Key(stringValue: name))
        }
    }
}

extension SharedLaneList.Closed {
    private enum CodingKeys: String, CodingKey { case id, at }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        at = try SharedLaneDate.decode(container.decode(String.self, forKey: .at))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(SharedLaneDate.encode(at), forKey: .at)
    }
}

extension SharedLaneList.Lane: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, title, directory, backendID, command, variantFlag, variant, host, section, pinned, order, updated
        case icon, tint, sessionName, agentSessionID, overlay, titleUpdated, agent, madeTitle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        backendID = try c.decode(String.self, forKey: .backendID)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        directory = try c.decodeIfPresent(String.self, forKey: .directory)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        variantFlag = try c.decodeIfPresent(String.self, forKey: .variantFlag)
        variant = try c.decodeIfPresent(String.self, forKey: .variant)
        host = try c.decodeIfPresent(String.self, forKey: .host)
        section = try c.decodeIfPresent(String.self, forKey: .section)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        tint = try c.decodeIfPresent(String.self, forKey: .tint)
        sessionName = try c.decodeIfPresent(String.self, forKey: .sessionName)
        agentSessionID = try c.decodeIfPresent(String.self, forKey: .agentSessionID)
        overlay = try c.decodeIfPresent(Bool.self, forKey: .overlay)
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        madeTitle = try c.decodeIfPresent(String.self, forKey: .madeTitle)
        titleUpdated = (try? c.decodeIfPresent(String.self, forKey: .titleUpdated)).flatMap { $0 }.flatMap { try? SharedLaneDate.decode($0) }
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        updated = try c.decodeIfPresent(String.self, forKey: .updated).map(SharedLaneDate.decode) ?? .distantPast
    }

    /// Every key is written, unset ones as null, so the file reads the same
    /// to a shell script whichever Mac wrote it.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(directory, forKey: .directory)
        try c.encode(backendID, forKey: .backendID)
        try c.encode(command, forKey: .command)
        try c.encode(variantFlag, forKey: .variantFlag)
        try c.encode(variant, forKey: .variant)
        try c.encode(host, forKey: .host)
        try c.encode(section, forKey: .section)
        try c.encode(pinned, forKey: .pinned)
        try c.encode(icon, forKey: .icon)
        try c.encode(tint, forKey: .tint)
        try c.encode(sessionName, forKey: .sessionName)
        try c.encode(agentSessionID, forKey: .agentSessionID)
        try c.encode(overlay, forKey: .overlay)
        if let agent { try c.encode(agent, forKey: .agent) }
        if let madeTitle { try c.encode(madeTitle, forKey: .madeTitle) }
        if let titleUpdated { try c.encode(SharedLaneDate.encode(titleUpdated), forKey: .titleUpdated) }
        try c.encode(order, forKey: .order)
        try c.encode(SharedLaneDate.encode(updated), forKey: .updated)
    }
}

/// ISO 8601 in UTC to the second (`2026-01-02T03:04:05Z`); fractional
/// seconds and offsets are read too.
enum SharedLaneDate {
    struct Invalid: Error {}

    static func encode(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func decode(_ text: String) throws -> Date {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) {
            return Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        }
        throw Invalid()
    }
}

// MARK: Transport

/// Where the shared lane list is read from and written to. Both calls block,
/// and are made off the main thread.
public protocol SharedLaneTransport: Sendable {
    /// The file's bytes, or nil when there is no file yet. Throws when the
    /// file cannot be reached, so the app falls back to its cache.
    func read() throws -> Data?
    /// Replace the file in one step, so a reader never sees half of it.
    func write(_ data: Data) throws
}

/// Where an app's shared lane list lives on the hub.
public enum SharedLanePaths {
    /// `.local/state/agentsmate/<app id>/lanes.json`, under the home folder.
    public static func relativePath(appID: String) -> String {
        ".local/state/agentsmate/\(appID)/lanes.json"
    }

    /// The claims on sessions every Mac shares (``SessionOwners/SharedFile``).
    public static let ownersRelativePath = ".local/state/agentsmate/session-owner-shared.json"

    /// Whether a path under the home folder can go in an ssh command unquoted.
    public static func isValidRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("..")
            && path.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-/".contains($0)) }
    }

    /// Whether an app id can go in a path and an ssh command unquoted.
    public static func isValidAppID(_ appID: String) -> Bool {
        !appID.isEmpty && !appID.hasPrefix(".") && !appID.contains("..")
            && appID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }
}

/// The hub's own copy: read and written directly, the write to a temporary
/// file beside it and renamed over it.
public struct LocalSharedLaneTransport: SharedLaneTransport {
    public var file: URL
    /// Write the file readable by this user alone, in a folder that is too.
    public var isPrivate: Bool

    public init(file: URL, isPrivate: Bool = false) {
        self.file = file
        self.isPrivate = isPrivate
    }

    public init(appID: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.file = home.appendingPathComponent(SharedLanePaths.relativePath(appID: appID))
        self.isPrivate = false
    }

    public func read() throws -> Data? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try Data(contentsOf: file)
    }

    public func write(_ data: Data) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: isPrivate ? [.posixPermissions: 0o700] : nil)
        let temp = file.deletingLastPathComponent()
            .appendingPathComponent(file.lastPathComponent + ".tmp.\(ProcessInfo.processInfo.processIdentifier)")
        try data.write(to: temp)
        if isPrivate { chmod(temp.path, 0o600) }
        guard rename(temp.path, file.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}

/// Another Mac's copy: the hub's file over ssh, read with `cat` and written
/// to a temporary file there that is then renamed over it.
public struct SSHSharedLaneTransport: SharedLaneTransport {
    public struct Failed: Error, CustomStringConvertible {
        public var status: Int32
        public var message: String
        public var description: String { "ssh exited \(status): \(message)" }
    }

    public var hub: String
    public var appID: String
    public var ssh: String
    /// How long one ssh call may take in all.
    public var timeout: TimeInterval
    /// The file under the hub's home folder, when it is not the app's lane list.
    public var relativePath: String?
    /// Write the file readable by its user alone.
    public var isPrivate: Bool

    public init(hub: String, appID: String, ssh: String = "/usr/bin/ssh", timeout: TimeInterval = 20,
                relativePath: String? = nil, isPrivate: Bool = false) {
        self.hub = hub
        self.appID = appID
        self.ssh = ssh
        self.timeout = timeout
        self.relativePath = relativePath
        self.isPrivate = isPrivate
    }

    var path: String { "~/" + (relativePath ?? SharedLanePaths.relativePath(appID: appID)) }

    /// The command run on the hub to print the file, or nothing when there is none.
    var readCommand: String { "if [ -f \(path) ]; then cat \(path); fi" }

    /// The command run on the hub to replace the file from standard input.
    var writeCommand: String {
        let directory = (path as NSString).deletingLastPathComponent
        let mask = isPrivate ? "umask 077 && " : ""
        return "\(mask)mkdir -p \(directory) && cat > \(path).tmp.$$ && mv \(path).tmp.$$ \(path)"
    }

    func arguments(_ remote: String) -> [String] {
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", hub, remote]
    }

    public func read() throws -> Data? {
        let out = try run(arguments(readCommand), input: nil)
        return out.isEmpty ? nil : out
    }

    public func write(_ data: Data) throws {
        _ = try run(arguments(writeCommand), input: data)
    }

    private func run(_ arguments: [String], input: Data?) throws -> Data {
        guard AgentHosts.isValidName(hub), SharedLanePaths.isValidAppID(appID),
              relativePath.map(SharedLanePaths.isValidRelativePath) ?? true else {
            throw Failed(status: -1, message: "not a usable hub or app id")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ssh)
        process.arguments = arguments
        let stdout = Pipe(), stderr = Pipe(), stdin = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        if let input {
            DispatchQueue.global(qos: .utility).async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }
        // Read while it runs, so a large file never fills the pipe and stalls ssh.
        nonisolated(unsafe) var output = Data()
        nonisolated(unsafe) var errors = Data()
        let reading = DispatchGroup()
        reading.enter()
        DispatchQueue.global(qos: .utility).async {
            output = BoundedProcessOutput.drain(stdout.fileHandleForReading, limit: 16 << 20, process: process) { BoundedProcessOutput.end(process) }
            reading.leave()
        }
        reading.enter()
        DispatchQueue.global(qos: .utility).async {
            errors = BoundedProcessOutput.drain(stderr.fileHandleForReading, limit: 64 << 10, process: process) { BoundedProcessOutput.end(process) }
            reading.leave()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
            throw Failed(status: -1, message: "timed out")
        }
        reading.wait()
        guard process.terminationStatus == 0 else {
            throw Failed(status: process.terminationStatus,
                         message: String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }
}

// MARK: Settings

/// Turns the shared lane list on for an app, when the hosts registry is there.
public struct SharedLaneSettings: Sendable {
    /// The app's bundle identifier; names its list on the hub.
    public var appID: String
    /// Where `hosts.conf` and `self` are.
    public var hostsDirectory: URL
    /// The list as last fetched, for when the hub cannot be reached.
    public var cacheFile: URL
    /// Whether a tool may restart the list's lanes after a reboot
    /// (``SharedLaneList/restore``). An app that only wants its rows
    /// mirrored between Macs passes false, and the list says so.
    public var restores: Bool
    /// Replaces the transport the registry picks, for tests.
    public var transport: (any SharedLaneTransport)?
    /// Replaces the registry read from ``hostsDirectory``, for tests.
    public var hosts: AgentHosts?
    /// Replaces where the Macs' claims on sessions are shared, for tests.
    public var ownerTransport: (any SharedLaneTransport)?

    public init(appID: String, hostsDirectory: URL = AgentHosts.defaultDirectory, cacheFile: URL? = nil,
                restores: Bool = true, transport: (any SharedLaneTransport)? = nil, hosts: AgentHosts? = nil,
                ownerTransport: (any SharedLaneTransport)? = nil) {
        self.ownerTransport = ownerTransport
        self.appID = appID
        self.hostsDirectory = hostsDirectory
        self.cacheFile = cacheFile ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(appID, isDirectory: true).appendingPathComponent("shared-lanes.json")
        self.restores = restores
        self.transport = transport
        self.hosts = hosts
    }

    /// The default: on for an app bundle with an identifier, so a test
    /// runner or command-line tool never touches a real hub. Sharing still
    /// waits for the hosts registry; without it nothing changes.
    public static func automatic(bundle: Bundle = .main, restores: Bool = true) -> SharedLaneSettings? {
        guard bundle.bundleURL.pathExtension == "app", let id = bundle.bundleIdentifier,
              SharedLanePaths.isValidAppID(id) else { return nil }
        return SharedLaneSettings(appID: id, restores: restores)
    }

    /// This Mac's name, and how it reaches the claims on sessions that every
    /// Mac shares: directly on the hub, over ssh from anywhere else. Nil
    /// without a registry.
    func resolveOwners() -> (host: String, transport: any SharedLaneTransport)? {
        guard SharedLanePaths.isValidAppID(appID), let hosts = hosts ?? AgentHosts.load(from: hostsDirectory),
              let hub = hosts.hub, AgentHosts.isValidName(hosts.selfName) else { return nil }
        if let ownerTransport { return (hosts.selfName, ownerTransport) }
        if hosts.isHub {
            let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(SharedLanePaths.ownersRelativePath)
            return (hosts.selfName, LocalSharedLaneTransport(file: file, isPrivate: true))
        }
        return (hosts.selfName, SSHSharedLaneTransport(hub: hub.name, appID: "session-owner",
                                                       relativePath: SharedLanePaths.ownersRelativePath, isPrivate: true))
    }

    /// The registry, and how this Mac reaches the hub's list: directly on
    /// the hub, over ssh from anywhere else. Nil without a registry.
    func resolve() -> (hosts: AgentHosts, transport: any SharedLaneTransport)? {
        guard SharedLanePaths.isValidAppID(appID), let hosts = hosts ?? AgentHosts.load(from: hostsDirectory),
              let hub = hosts.hub else { return nil }
        if let transport { return (hosts, transport) }
        if hosts.isHub { return (hosts, LocalSharedLaneTransport(appID: appID)) }
        return (hosts, SSHSharedLaneTransport(hub: hub.name, appID: appID))
    }
}
