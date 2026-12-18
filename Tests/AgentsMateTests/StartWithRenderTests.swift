import AppKit
import AgentsMateStatus
import SwiftUI
import XCTest
@testable import AgentsMate

/// Renders the stopped pane with its Start With pull-down, and the pull-down's items, to PNG files. Runs only when
/// `START_WITH_PNG_DIR` names a folder; no window is shown. A menu cannot be drawn open off screen, so the open state is
/// its items drawn as the menu lists them.
@MainActor
final class StartWithRenderTests: XCTestCase {
    func testRender() async throws {
        guard let out = ProcessInfo.processInfo.environment["START_WITH_PNG_DIR"] else {
            throw XCTSkip("set START_WITH_PNG_DIR to render")
        }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let wrapper = { (id: String, agent: String) in
            CommandLaneBackend.tmuxLane(id: id, displayName: agent, command: "/usr/bin/true", statusAgent: agent, variantFlag: "-n",
                                        tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
        }
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil),
                                   backends: [ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true"),
                                              wrapper("w.claude", "claude"), wrapper("w.codex", "codex")],
                                   statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-render-\(UUID().uuidString)")!)
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "desk", role: .hub, platform: "mac"),
                                                         .init(name: "mini", role: .lane, platform: "mac"),
                                                         .init(name: "lap", role: .client, platform: "mac")], selfName: "lap"))
        store.liveSelfNameOverride = "lap"
        store.agentProbe = { host, _, _, _ in
            host == "desk" ? AgentProbe.Answer(programs: ["claude"], localModels: .ready(["org/Qwen3-Coder-Next-4bit"])) : nil
        }
        store.localModelList = { _, _ in .ready(["mlx-community/Qwen3-Coder-Next-4bit"]) }
        store.refreshAgentAvailability()
        for _ in 0..<100 where !store.agentProbesGoing.isEmpty || store.localModelsAsking { try await Task.sleep(for: .milliseconds(10)) }
        var used = AgentLane(id: "used", title: "Garden planner", directory: URL(fileURLWithPath: "/tmp"), backendID: "bg")
        used.agentSessionID = "abc123"
        store.add(used, open: false, origin: .system)
        store.add(AgentLane(id: "fresh", title: "Garden planner", directory: URL(fileURLWithPath: "/tmp"), backendID: "bg"),
                  open: false, origin: .system)

        func write(_ view: some View, width: CGFloat, height: CGFloat, appearance: NSAppearance.Name, name: String) throws {
            let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent(name + ".png"))
        }

        for (appearance, mode) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            for id in ["used", "fresh"] {
                let session = try XCTUnwrap(store.sessions[id])
                session.runState = .stopped
                try write(LaneStoppedPane(session: session, store: store), width: 640, height: 360, appearance: appearance,
                          name: "pane-\(id)-closed-\(mode)")
                try write(MenuPicture(sections: store.startMenu(for: id)), width: 340, height: 340, appearance: appearance,
                          name: "pane-\(id)-open-\(mode)")
            }
        }
        store.detachAll()
    }
}

/// The pull-down's items as the menu lists them: a heading per Mac, a checkmark on the row's own, dimmed when off.
private struct MenuPicture: View {
    let sections: [StartMenuSection]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(sections) { section in
                Text(section.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 6)
                if let note = LaneStartWithItems.note(for: section) {
                    Text(note).foregroundStyle(.secondary)
                }
                ForEach(section.items) { item in
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark").opacity(item.isCurrent ? 1 : 0)
                        Text(item.title)
                    }
                    .foregroundStyle(item.isEnabled ? .primary : .tertiary)
                    .help(item.disabledReason ?? "")
                }
            }
        }
        .font(.system(size: 13))
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
