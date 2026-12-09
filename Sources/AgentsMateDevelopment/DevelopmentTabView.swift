import DevMateCore
import DevMateUI
import SwiftUI

/// One of the DevMate views over every app's repos. Repos, Pulls, Commits,
/// Pipelines and Skills are one DevMate model over every host, whose lists mix
/// the hosts with a chip for each, as in every other app, and so is Projects.
public struct DevelopmentTabView: View {
    @ObservedObject var hub: DevelopmentHub
    let tab: AgentsTab
    @AppStorage("developmentHost") private var hostRaw = DevelopmentHost.github.rawValue

    public init(hub: DevelopmentHub, tab: AgentsTab) {
        self.hub = hub
        self.tab = tab
    }

    private var host: DevelopmentHost {
        let saved = DevelopmentHost(rawValue: hostRaw) ?? .github
        return hub.hosts.contains(saved) ? saved : (hub.hosts.first ?? .github)
    }

    public var body: some View {
        content
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                hub.reloadUnion()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            hub.reloadUnion()
        }
        .onAppear(perform: note)
        .onChange(of: tab) { _, _ in note() }
        .onChange(of: hostRaw) { _, _ in note() }
    }

    private func note() {
        hub.currentTab = tab
        hub.currentHost = host
    }

    @ViewBuilder
    private var content: some View {
        if tab == .projects {
            if let model = hub.projects {
                ProjectsView(model: model)
            } else {
                empty
            }
        } else if let model = hub.development, let segment = tab.segment {
            DevelopmentView(model: model, showsNavigation: false)
                .onAppear { model.segment = segment }
                .onChange(of: tab) { _, _ in model.segment = segment }
        } else {
            empty
        }
    }

    private var empty: some View {
        ContentUnavailableView("No Repositories", systemImage: "tray",
                               description: Text("No app lists a repository on this host yet."))
    }
}

public extension View {
    /// Puts the Development and Projects lightboxes over this view, which
    /// should be the window's root, so they cover the whole window.
    func developmentLightboxes(_ hub: DevelopmentHub) -> some View {
        devMateLightboxes(development: hub.development, projects: hub.projects)
    }
}
