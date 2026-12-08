import Foundation
import AgentsMateStatus

/// Starting the default agent in the app's main folder.
///
/// The folder may already hold a session someone depends on, so this only ever
/// starts a new one. The row it adds has a lane id of its own, always starts
/// fresh, and carries a session name or variant that no row, running session
/// or listed session in the folder has, never the folder's plain name. It
/// never attaches, resumes, copies, renames or stops anything that exists, and
/// a start that reports no id leaves the row without one: nothing is looked up
/// by name or folder afterwards.
public extension AgentLaneStore {
    /// Whether the menus offer to start the default agent in the main folder: the folder is set and is a
    /// folder, the plan has a backend, and the backend can start a session apart from one already there.
    /// Drawing a menu asks this, so it builds no lane, picks no name, reads no session list, runs nothing and
    /// changes no state. The choosing of a name and the outside check happen only when the item is chosen.
    var canStartInMainFolder: Bool {
        guard let folder = configuration.mainFolder else { return false }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
        let canonical = Self.canonicalFolder(folder)
        return canStartSeparately(backendID: newSessionPlan(in: canonical).backendID, folder: canonical)
    }

    /// Start the default agent in the main folder, in `group`'s section. `origin` is the person's when they chose the menu
    /// item or button, and the caller's to say; nothing here decides it.
    @discardableResult
    func newSessionInMainFolder(in group: LaneGroup? = nil, focus: Bool = true, origin: LaneChangeOrigin) -> AgentLaneSession? {
        guard let folder = configuration.mainFolder, canStartInMainFolder else { return nil }
        return newSessionInFolder(folder, in: group, focus: focus, origin: origin)
    }

    /// Start a session of its own in `folder`, in `group`'s section, on the agent a new session starts on there. It
    /// never attaches, resumes or renames what is already in the folder.
    @discardableResult
    func newSessionInFolder(_ folder: URL, in group: LaneGroup? = nil, focus: Bool = true,
                            origin: LaneChangeOrigin) -> AgentLaneSession? {
        var isDirectory: ObjCBool = false
        guard group.map(canAddLane(to:)) ?? true,
              FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let lane = independentLane(in: Self.canonicalFolder(folder), group: group, origin: origin) else { return nil }
        let section = lane.section
        layout.move(lane.id, to: section)
        if group?.isPinned == true { layout.setPinned(lane.id, true) }
        let added = add(lane, focus: focus, open: true, after: nil, keepingVariant: true, origin: origin)
        if let added { claimOwnership(of: added, created: true) }
        return added
    }

    /// The lane that starts a session of its own in `folder`, or nil when the
    /// backend a new session would use cannot be told apart from one already
    /// there (a persistent command with no way to name a second session).
    internal func independentLane(in folder: URL, group: LaneGroup?, origin: LaneChangeOrigin = .system) -> AgentLane? {
        let plan = newSessionPlan(in: folder)
        guard let backend = backend(id: plan.backendID) else { return nil }
        let section = group.flatMap { $0.isPinned ? nil : $0.section }
        var lane = AgentLane(id: UUID().uuidString, title: "\(backend.displayName) · \(folder.lastPathComponent)",
                             directory: folder, backendID: plan.backendID, isClosable: true, section: section)
        let outcome = makeSeparateSession(&lane, host: .unset)
        guard outcome == .separate else {
            reportStartFailure(outcome, folder: folder.path, origin: origin)
            return nil
        }
        return lane
    }
}
