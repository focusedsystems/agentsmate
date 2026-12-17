import SwiftUI

/// The toolbar toggle for Agents mode's Changes column ("Changes", ⌥⌘I).
/// ``AgentsMainToolbar`` places it from its `changes`, right after the chat
/// toggle; an app that builds its own toolbar puts it in the same place, just
/// before the search field. The column itself is `agentChangesInspector` in
/// AgentsMateChanges, given the same binding.
public struct AgentChangesToggle: View {
    /// The per-window key apps keep the column's shown state under, with `@SceneStorage`.
    public static let shownKey = "agentsmate.changes.shown"

    @Binding var isOn: Bool

    public init(isOn: Binding<Bool>) { _isOn = isOn }

    public var body: some View {
        Toggle(isOn: $isOn) {
            Label("Changes", systemImage: "plus.forwardslash.minus")
        }
        // The same shortcut as the menu command; whichever is reached first handles it, once.
        .keyboardShortcut("i", modifiers: [.command, .option])
        .help(isOn ? "Hide the lane\u{2019}s branch changes (\u{2325}\u{2318}I)" : "Show the lane\u{2019}s branch changes (\u{2325}\u{2318}I)")
    }
}

/// The Changes column's toggle in ``AgentsMainToolbar``: the window's shown
/// state, and whether the column can show now (in Agents mode).
public struct AgentsToolbarChanges {
    public var isOn: Binding<Bool>
    public var isAvailable: Bool

    public init(isOn: Binding<Bool>, isAvailable: Bool) {
        self.isOn = isOn
        self.isAvailable = isAvailable
    }
}
