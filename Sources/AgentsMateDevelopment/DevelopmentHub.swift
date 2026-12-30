import AgentsMateStatus
import DevMateAzure
import DevMateCore
import DevMateGitHub
import DevMateUI
import Foundation
import SwiftUI

/// Which host's repos a view lists.
public enum DevelopmentHost: String, CaseIterable, Identifiable, Sendable {
    case github = "GitHub"
    case azure = "Azure DevOps"

    public var id: String { rawValue }
    var kind: RepoProviderKind { self == .github ? .github : .azureDevOps }
}

/// Where an Azure DevOps organisation shows in a repository's own `origin`.
public enum AzureOrigin {
    /// The hosted service's address, written in pieces like DevMate's.
    static let serviceHost = ["dev", "azure", "com"].joined(separator: ".")

    /// The organisation in a clone address, as `AzureCLI` takes it: a name, or
    /// the full address for an `*.visualstudio.com` account. Nil for any other
    /// remote.
    public static func organization(fromRemote remote: String) -> String? {
        let text = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("git@") || text.hasPrefix("ssh://") {
            // The ssh form: v3/<organisation>/<project>/<repo> on the service's ssh host.
            guard text.contains("ssh." + serviceHost) else { return nil }
            let parts = text.components(separatedBy: "v3/").last?.split(separator: "/") ?? []
            return parts.count >= 3 ? String(parts[0]) : nil
        }
        guard let url = URL(string: text), url.scheme == "https", let host = url.host?.lowercased() else { return nil }
        if host == serviceHost {
            let parts = url.pathComponents.filter { $0 != "/" }
            return parts.count >= 2 ? parts[0] : nil
        }
        if host.hasSuffix(".visualstudio.com"), url.pathComponents.contains("_git") {
            return "https://" + host
        }
        return nil
    }

    /// The most common organisation among `remotes`; the first wins a tie.
    public static func mostCommon(_ remotes: [String]) -> String? {
        let found = remotes.compactMap(organization(fromRemote:))
        var best: String?
        var bestCount = 0
        for name in found where name != best {
            let count = found.filter { $0 == name }.count
            if count > bestCount { best = name; bestCount = count }
        }
        return best
    }
}

/// The Development and Projects views over every repo of every app. It reads the
/// union of the app registries, hands it to DevMate as one registry of its own,
/// and keeps one Development model and one Projects model over every host that
/// has repos, whose lists mix the hosts with a chip for each.
@MainActor
public final class DevelopmentHub: ObservableObject {
    public let development: DevelopmentModel?
    public let projects: ProjectsModel?
    private let source: RegistryRepoSource
    private let outputDirectory: URL
    private let registryDirectory: URL
    /// What the toolbar's refresh does for the view that is open.
    public var currentTab: AgentsTab = .agents
    public var currentHost: DevelopmentHost = .github
    /// The Azure DevOps organizations a link may name: the one this app reads.
    /// A link into any other falls back to the plain search.
    private(set) var azureOrganizations: Set<String> = []
    /// Shows a tab through the app's own navigation, so Back returns to the
    /// one the person was on. A work item opened from anywhere in the app
    /// shows Projects with it selected.
    public var onShowTab: (@MainActor (AgentsTab) -> Void)?
    /// The tabs the window has shown, for Back and Forward.
    @Published public private(set) var tabHistory = AgentsTabHistory()
    /// The tab Back or Forward is moving to, so that move is not recorded.
    private var stepping: AgentsTab?

    /// The hosts with repos.
    public var hosts: [DevelopmentHost] {
        DevelopmentHost.allCases.filter { development?.hosts.contains($0.kind) == true }
    }

    public init(registryDirectory: URL = RegistryRepoSource.defaultDirectory,
                outputDirectory: URL = RepoUnion.defaultOutputDirectory) {
        self.registryDirectory = registryDirectory
        self.outputDirectory = outputDirectory
        let catalog = RepoUnion.load(directory: registryDirectory)
        RepoUnion.write(catalog, to: outputDirectory)
        source = RegistryRepoSource(bundleID: RepoUnion.bundleID, fallback: catalog, directory: outputDirectory,
                                    usesDefaultLastGoodFile: false)
        let protected = Set(catalog.settings.protectedBranches ?? ["main", "master"])
        let cache = DiskCache(namespace: RepoUnion.bundleID)

        var providers: [any DevelopmentProvider] = []
        var projectHosts: [ProjectsHostSource] = []
        let hosted = catalog.repos.filter { $0.kind == .repo && $0.remote != nil }

        let github = hosted.filter { $0.provider == .github }
        if !github.isEmpty {
            let owner = Self.mainOwner(github)
            providers.append(GitHubDevelopmentProvider(defaultOwner: owner))
            let containers = github.filter(\.surfaces.projects).compactMap { repo -> String? in
                let parts = (repo.remote ?? "").split(separator: "/")
                return parts.count == 2 && String(parts[0]) == owner ? String(parts[1]) : nil
            }
            projectHosts.append(ProjectsHostSource(name: DevelopmentHost.github.rawValue, kind: .github,
                                                   provider: GitHubProjectsProvider(gh: GitHubCLI(owner: owner)),
                                                   containers: containers, lanePolicy: LanePromptPolicy(owner: owner)))
        }
        let azure = hosted.filter { $0.provider == .azureDevOps }
        var azureOrganization: String?
        if !azure.isEmpty, let organization = AzureOrigin.mostCommon(azure.prefix(8).compactMap { Self.origin(of: $0.path) }) {
            azureOrganization = organization
            providers.append(AzureDevelopmentProvider(organization: organization))
            let containers = AzureProjectsProvider.containers(in: catalog)
            projectHosts.append(ProjectsHostSource(name: DevelopmentHost.azure.rawValue, kind: .azureDevOps,
                                                   provider: AzureProjectsProvider(organization: organization,
                                                                                   projects: containers),
                                                   containers: containers))
        }
        let known: Set<String> = azureOrganization.map { [Self.organizationKey($0)] } ?? []
        azureOrganizations = known
        // Every host's items in one Projects view, with a chip for each, as
        // in Pulls, Commits and Pipelines.
        let projectsProvider = CompositeProjectsProvider(hosts: projectHosts)
        var projectsConfiguration = ProjectsConfiguration(containers: projectHosts.flatMap(\.containers),
                                                          defaultsPrefix: "projects.mixed.",
                                                          cache: DiskCache(namespace: RepoUnion.bundleID + ".projects"))
        // Pictures in an item's text and Group By on its board, as in the apps that show Projects.
        projectsConfiguration.imageLoader = { url in
            guard let request = try? await projectsProvider.authorize(URLRequest(url: url)),
                  let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return data
        }
        projectsConfiguration.boardGroupings = BoardGrouping.builtIn
        projects = projectHosts.isEmpty ? nil
            : ProjectsModel(provider: projectsProvider, configuration: projectsConfiguration, defaults: Self.defaults("github"))
        let box = HubBox()
        if providers.isEmpty {
            development = nil
        } else {
            // A link clicked in a description opens in DevMate's lightbox when
            // it names a pull request, run or commit on a host this app reads,
            // and in Projects when it names a work item.
            let slots = DevelopmentSlots(itemAddress: { web in
                for kind in [AgentsMateLink.Kind.pull, .pipeline, .commit] {
                    if let address = Self.address(of: web, kind: kind, knownOrganizations: known) {
                        return (address, address.organization == nil ? .github : .azureDevOps)
                    }
                }
                return nil
            }, routeLink: { url in box.hub?.openWorkItem(url) ?? false })
            development = DevelopmentModel(providers: providers, source: source, protectedBranches: protected,
                                           cache: cache, slots: slots, defaults: Self.defaults("github"))
        }
        box.hub = self
        // A work item opens in Projects, selected in the list, never in an
        // overlay over the tab the person was on.
        projects?.onShowProjects = { [weak self] in self?.onShowTab?(.projects) }
        // A pull request, run or commit linked from a work item opens in its tab.
        projects?.onOpenForeign = { [weak self] url in self?.openDevelopmentLink(url) ?? false }
    }

    /// Records a move between tabs, unless Back or Forward made it.
    public func noteTabChange(from old: AgentsTab, to new: AgentsTab) {
        if stepping == new {
            stepping = nil
            return
        }
        tabHistory.moved(from: old, to: new)
    }

    /// Back: the tab shown before, written into `tabRaw`.
    public func goBack(from tabRaw: inout String) {
        guard let previous = tabHistory.goBack(from: AgentsTab(saved: tabRaw)) else { return }
        stepping = previous
        tabRaw = previous.rawValue
    }

    public func goForward(from tabRaw: inout String) {
        guard let next = tabHistory.goForward(from: AgentsTab(saved: tabRaw)) else { return }
        stepping = next
        tabRaw = next.rawValue
    }

    /// Opens a work item link in Projects: a web address of one, or an
    /// `agentsmate://workitem` link with an address or an Azure Boards
    /// reference. False for any other link, or when there is no Projects.
    @discardableResult
    public func openWorkItem(_ url: URL) -> Bool {
        guard let projects else { return false }
        if let reference = AgentsMateLink.reference(in: url) {
            onShowTab?(.projects)
            Task {
                // One no list holds and no container answers for is left in
                // the search field, which reads a number on its own.
                if await !projects.reveal(reference: reference) { projects.query.search = "#" + reference.dropFirst(3) }
            }
            return true
        }
        let web = AgentsMateLink.parse(url).flatMap { $0.kind == .workItem ? $0.web : nil } ?? url
        return projects.reveal(url: web)
    }

    /// Opens a pull request, run or commit link in its Development tab.
    func openDevelopmentLink(_ url: URL) -> Bool {
        guard let kind = AgentsMateLink.kind(of: url), kind != .workItem, development != nil else { return false }
        _ = focus(kind, on: url)
        onShowTab?(AgentsTab(link: kind))
        return true
    }

    private static func defaults(_ host: String) -> UserDefaults {
        UserDefaults(suiteName: RepoUnion.bundleID + "." + host) ?? .standard
    }

    private static func origin(of path: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", path, "remote", "get-url", "origin"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    /// The owner with the most repos; ties go to the first one listed.
    static func mainOwner(_ repos: [DevRepo]) -> String {
        let owners = repos.compactMap { repo -> String? in
            let parts = (repo.remote ?? "").split(separator: "/")
            return parts.count == 2 ? String(parts[0]) : nil
        }
        var best = ""
        var bestCount = 0
        for owner in owners where owner != best {
            let count = owners.filter { $0 == owner }.count
            if count > bestCount { best = owner; bestCount = count }
        }
        return best
    }

    /// Reads the app registries again and rewrites the union only if it
    /// changed, so DevMate's lists see a new repo without a restart.
    public func reloadUnion() {
        RepoUnion.write(RepoUnion.load(directory: registryDirectory), to: outputDirectory)
    }

    /// ⌘R: reads the open view now, however recent its last read.
    public func refresh() {
        reloadUnion()
        if currentTab == .projects {
            projects?.refreshIfOlder(than: 0)
        } else {
            development?.retryLinkIfFailed()
            development?.refreshIfOlder(than: 0)
        }
    }

    /// Shows what an `agentsmate://` link names. The item is read by itself, so
    /// it shows within seconds, or says why it could not, whatever the lists are
    /// doing. An address the app cannot take apart falls back to narrowing the
    /// list.
    public func focus(_ kind: AgentsMateLink.Kind, on web: URL, defaults: UserDefaults = .standard) -> DevelopmentHost {
        let host: DevelopmentHost = web.host?.lowercased() == "github.com" ? .github : .azure
        if kind == .workItem {
            openWorkItem(web)
            return host
        }
        guard let model = development, model.hosts.contains(host.kind) else { return hosts.first ?? host }
        defaults.set(host.rawValue, forKey: "developmentHost")
        if let address = Self.address(of: web, kind: kind, knownOrganizations: azureOrganizations) {
            model.openLink(address, host: host.kind)
        } else {
            model.clearSelection()
            model.repoFilter = nil
            model.hostFilter = nil
            model.search = AgentsMateLink.identifier(of: web).map { kind == .pull ? "#" + $0 : $0 } ?? ""
        }
        return host
    }
}

/// Lets a closure DevMate keeps reach the hub without holding it.
@MainActor
private final class HubBox {
    weak var hub: DevelopmentHub?
}
