import Foundation

/// The new-session calls an app made before they took an origin. They count as `system`, so an app that has
/// not chosen records nothing as the person's. Nothing in this package calls them.
public extension AgentLaneStore {
    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    @discardableResult
    func duplicate(_ id: AgentLane.ID, backendID: String? = nil, focus: Bool = true) -> AgentLaneSession? {
        duplicate(id, backendID: backendID, focus: focus, origin: .system)
    }

    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    @discardableResult
    func newLane(in group: LaneGroup, backendID: String, focus: Bool = true) async -> AgentLaneSession? {
        await newLane(in: group, backendID: backendID, focus: focus, origin: .system)
    }

    @available(*, deprecated, message: "Pass origin: .person for the person's own command, .system for anything else.")
    @discardableResult
    func newSessionLane(in group: LaneGroup, focus: Bool = true) async -> AgentLaneSession? {
        await newSessionLane(in: group, focus: focus, origin: .system)
    }
}
