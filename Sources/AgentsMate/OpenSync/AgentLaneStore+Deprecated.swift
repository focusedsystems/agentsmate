import Foundation

/// The calls an app made before a lane change had an origin. They keep an app compiling until it chooses, and
/// they count as `system`, so an app that has not chosen records nothing as the person's. `open` and `openSelected` only
/// show a lane and attach a running session; `add` and `openNewLane` still start the lane they add. Nothing in this package
/// calls them: every caller here passes `.person` or `.system`.
public extension AgentLaneStore {
    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    func open(_ id: AgentLane.ID, focus: Bool = true) { open(id, focus: focus, origin: .system) }

    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    func close(_ id: AgentLane.ID) { close(id, origin: .system) }

    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    func detach(_ id: AgentLane.ID) { detach(id, origin: .system) }

    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    func reattach(_ id: AgentLane.ID) { reattach(id, origin: .system) }

    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    func openSelected(focus: Bool = true) { openSelected(focus: focus, origin: .system) }

    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    @discardableResult
    func add(_ lane: AgentLane, focus: Bool = true, open shouldOpen: Bool = true, after anchor: AgentLane.ID? = nil) -> AgentLaneSession? {
        add(lane, focus: focus, open: shouldOpen, after: anchor, origin: .system, intent: .resume)
    }

    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    @discardableResult
    func openNewLane(in directory: URL? = nil, backendID: String? = nil, focus: Bool = true, open shouldOpen: Bool = true,
                     section: String? = nil, followsAgentChoice: Bool = true) -> AgentLaneSession? {
        openNewLane(in: directory, backendID: backendID, focus: focus, open: shouldOpen, section: section,
                    followsAgentChoice: followsAgentChoice, origin: .system, intent: .resume)
    }

    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    func open(workspace: LaneWorkspace, resume: Bool = false) { open(workspace: workspace, resume: resume, origin: .system) }
}
