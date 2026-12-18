import Foundation
import AgentsMateStatus

/// An agent a session can be started with: Claude, Codex, or one the app adds through
/// ``AgentLaneStore/localStartAgents``, such as an agent on a model that runs on the Mac.
public struct StartAgent: Hashable, Sendable, Identifiable {
    /// `claude`, `codex`, or the added agent's own id.
    public var id: String
    /// What the menus call it: "Claude", "Codex".
    public var title: String
    /// The program looked for on each Mac to say whether the agent is there.
    public var program: String
    /// The built-in agent this is; nil for one the app added.
    public var kind: LaneAgentKind?
    /// For an added agent, the backend the app registered that starts it. To run on another Mac it must be a lane
    /// wrapper that takes the lane's host (``CommandLaneBackend/tmuxLane(id:displayName:command:statusAgent:sessionIDFile:stopCommand:variantFlag:variantStatusName:tmuxSessions:)``);
    /// any other backend runs it on this Mac only.
    public var backendID: String?
    /// For a local agent, the model it runs (see LocalModels.swift); nil for any other.
    public var model: String?

    /// Whether this is an agent on a local model, listed once, on this Mac.
    public var isLocalModel: Bool { model != nil }

    public init(id: String, title: String, program: String, backendID: String) {
        self.id = id
        self.title = title
        self.program = program
        self.backendID = backendID
    }

    init(_ kind: LaneAgentKind) {
        id = kind.rawValue
        title = kind.title
        program = kind.rawValue
        self.kind = kind
    }

    public static let claude = StartAgent(.claude)
    public static let codex = StartAgent(.codex)
}

/// Where a started session runs.
public enum StartPlace: Hashable, Sendable {
    case thisMac
    /// Another Mac, by its name in the hosts registry.
    case host(String)

    var hostName: String? { if case .host(let name) = self { name } else { nil } }
}

/// What one host answered when asked which agents it has.
public struct HostAgentAvailability: Equatable, Sendable {
    /// The programs found there; nil when the host did not answer.
    public var found: Set<String>?
    /// What the local model server said to that Mac, at the address that Mac has.
    public var localModels: LocalModelsState
    public var checkedAt: Date

    public init(found: Set<String>?, localModels: LocalModelsState = .unknown, checkedAt: Date = Date()) {
        self.found = found
        self.localModels = localModels
        self.checkedAt = checkedAt
    }
}

/// One item of a Start With menu.
public struct StartMenuItem: Equatable, Sendable, Identifiable {
    public var agent: StartAgent
    public var place: StartPlace
    public var title: String
    /// Why it cannot be chosen; nil when it can.
    public var disabledReason: String?
    /// Whether this is the agent and Mac the row runs on now.
    public var isCurrent: Bool
    public var id: String { agent.id + "@" + (place.hostName ?? "") }
    public var isEnabled: Bool { disabledReason == nil }
}

/// The items for one Mac, under a heading.
public struct StartMenuSection: Equatable, Sendable, Identifiable {
    public var place: StartPlace
    /// "On This Mac", "On <name>".
    public var title: String
    public var items: [StartMenuItem]
    public var id: String { place.hostName ?? "" }
}

/// Asks a host which agent programs it has, over the same batch-mode ssh connection the session listing uses.
public enum AgentProbe {
    /// Where a Mac keeps its local model server address: its own defaults for the app's domain, under the key.
    public struct ServerSetting: Equatable, Sendable {
        public var domain: String
        public var key: String
        public init(domain: String, key: String) {
            self.domain = domain
            self.key = key
        }
    }

    /// What a host answered.
    public struct Answer: Equatable, Sendable {
        public var programs: Set<String>
        public var localModels: LocalModelsState
        public init(programs: Set<String>, localModels: LocalModelsState = .notSet) {
            self.programs = programs
            self.localModels = localModels
        }
    }

    /// A defaults domain or key the script may name.
    static func isValidSettingName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 200 && !name.hasPrefix("-")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// A program name the probe may look for.
    static func isValidProgram(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && !name.hasPrefix("-")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// The script: each program `command -v` finds in the host's login shell, one to a line, then the end mark.
    static func script(programs: [String], end: String, models: String? = nil, localServer: ServerSetting? = nil) -> String {
        let names = programs.filter(isValidProgram).map(ShellQuote.quote).joined(separator: " ")
        var script = "for p in \(names); do command -v \"$p\" >/dev/null 2>&1 && printf '%s\\n' \"$p\"; done; "
        // That Mac's own server address, read there, then the server's state as that Mac reaches it.
        if let models, let server = localServer, isValidSettingName(server.domain), isValidSettingName(server.key) {
            script += "printf '%s\\n' " + ShellQuote.quote(models) + "; "
                + "u=$(defaults read " + ShellQuote.quote(server.domain) + " " + ShellQuote.quote(server.key) + " 2>/dev/null); "
                + "case \"$u\" in http://*|https://*) curl -fsS -m 4 \"${u%/}/state\" 2>/dev/null || printf '\\n%s\\n' unreachable ;; "
                + "*) printf '%s\\n' notset ;; esac; printf '\\n'; "
        }
        return script + "printf '%s\\n' " + ShellQuote.quote(end)
    }

    /// The ssh command that runs it on `host`; nil for a name ssh cannot be handed safely.
    static func command(host: String, programs: [String], end: String, models: String? = nil, localServer: ServerSetting? = nil,
                        config: HostSessionsConfiguration) -> (executable: String, arguments: [String])? {
        guard AgentHosts.isValidName(host) else { return nil }
        let script = script(programs: programs, end: end, models: models, localServer: localServer)
        let remote = ShellQuote.quote(config.shell) + " -lc " + ShellQuote.quote(script)
        return (config.ssh, ["-o", "BatchMode=yes", "-o", "ConnectTimeout=\(min(config.connectTimeout, HostSessions.quickConnectTimeout))"]
                + HostSessions.listingConnectionOptions + ["-T", "--", host, remote])
    }

    /// The programs in a host's answer, of those asked; nil when the answer did not reach the end mark.
    static func parse(_ output: String, programs: [String], end: String) -> Set<String>? {
        parseAnswer(output, programs: programs, end: end, models: nil)?.programs
    }

    /// The programs and the local models in a host's answer; nil when it did not reach the end mark.
    static func parseAnswer(_ output: String, programs: [String], end: String, models: String?) -> Answer? {
        let lines = output.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let at = lines.firstIndex(of: end) else { return nil }
        let modelsAt = models.flatMap { mark in lines[..<at].firstIndex(of: mark) }
        let asked = Set(programs)
        let found = Set(lines[..<(modelsAt ?? at)].filter { asked.contains($0) })
        guard let modelsAt else { return Answer(programs: found) }
        let body = lines[(modelsAt + 1)..<at].filter { !$0.isEmpty }
        let state: LocalModelsState
        if body == ["notset"] { state = .notSet }
        else if body.last == "unreachable" { state = .unreachable }
        else { state = LocalModels.parse(Data(body.joined(separator: "\n").utf8)).map { .ready($0) } ?? .unreachable }
        return Answer(programs: found, localModels: state)
    }

    /// Ask `host`, off the main thread. Nil means it did not answer in time.
    static func run(host: String, programs: [String], localServer: ServerSetting?,
                    config: HostSessionsConfiguration) async -> Answer? {
        let nonce = UUID().uuidString.lowercased()
        let end = "<<agentsmate:\(nonce):agents>>", models = "<<agentsmate:\(nonce):models>>"
        guard let command = command(host: host, programs: programs, end: end, models: models, localServer: localServer,
                                    config: config) else { return nil }
        return await Task.detached(priority: .utility) { () -> Answer? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil,
                  let data = BoundedProcessOutput.read(process, from: stdout, limit: 8 << 20, timeout: HostSessions.quickTimeout)
            else { return nil }
            return parseAnswer(String(decoding: data, as: UTF8.self), programs: programs, end: end, models: models)
        }.value
    }
}

public extension AgentsModeKeys {
    /// The agent and Mac a session was last started with from a Start With choice.
    var lastStartChoice: String { prefix + "lastStartChoice" }
}

public extension AgentLaneStore {
    /// How long a host's answer is kept, and how long one that did not answer waits before it is asked again.
    nonisolated static let agentAvailabilityLifetime: TimeInterval = 300
    nonisolated static let agentUnreachableRetry: TimeInterval = 30

    /// Claude, Codex, then the agents the app added.
    var startAgents: [StartAgent] { startAgents(at: .thisMac) }

    /// The agents listed for `place`: Claude, Codex, the local models that Mac's server has ready, then the agents the
    /// app added.
    internal func startAgents(at place: StartPlace) -> [StartAgent] {
        [.claude, .codex] + localModelAgents(at: place) + localStartAgents.filter { $0.kind == nil }
    }

    /// This Mac, then every other Mac in the hosts registry: the hub and lane hosts, and the clients, which are listed so
    /// it is plain why they cannot be chosen. Only this Mac without a registry.
    var startPlaces: [StartPlace] {
        guard let hosts = agentHosts else { return [.thisMac] }
        let others = (hosts.laneHosts + hosts.hosts.filter { $0.role == .client }).filter { !isThisMac($0.name) }
        return [.thisMac] + others.map { .host($0.name) }
    }

    /// The agent and Mac a row runs on now.
    func startChoice(of id: AgentLane.ID) -> (agent: StartAgent, place: StartPlace)? {
        guard let lane = lanes.first(where: { $0.id == id }) else { return nil }
        if lane.backendID.hasPrefix(LocalModels.backendPrefix) {
            return (LocalModels.agent(model: String(lane.backendID.dropFirst(LocalModels.backendPrefix.count)),
                                      launcher: localAgentLauncher), .thisMac)
        }
        let agent = localStartAgents.first { $0.backendID == lane.backendID }
            ?? agentHosting(ofBackend: lane.backendID).map { StartAgent($0.agent) }
        guard let agent else { return nil }
        let passesHost = (backends[lane.backendID] as? CommandLaneBackend)?.passesDirectory == true
        let host = lane.host ?? (passesHost ? agentHosts?.hub?.name : nil)
        return (agent, isThisMac(host) ? .thisMac : .host(LaneRunsOn.bare(host ?? "")))
    }

    /// The backend a start of `agent` at `place` runs on, or nil when the app has none that can.
    func startBackendID(for agent: StartAgent, at place: StartPlace) -> String? {
        func runsElsewhere(_ id: String) -> Bool {
            guard let command = backends[id] as? CommandLaneBackend else { return false }
            return command.keepsRunningWhenDetached && command.passesDirectory && command.variantFlag != nil
                && command.tmuxSessions?.host == nil && command.isInstalled
        }
        if let model = agent.model {
            return place == .thisMac && !model.isEmpty ? LocalModels.backendPrefix + model : nil
        }
        if agent.kind == nil {
            guard let id = agent.backendID, backends[id] != nil else { return nil }
            return place == .thisMac || runsElsewhere(id) ? id : nil
        }
        guard let kind = agent.kind else { return nil }
        if place == .thisMac { return menuBackendID(forAgent: kind) }
        return availableBackends.map(\.id).first { id in
            let hosting = agentHosting(ofBackend: id)
            return hosting?.agent == kind && hosting?.hosting == .persistent && runsElsewhere(id)
        }
    }

    /// The host a started lane carries: none for a session this Mac's own `claude` starts or one on the hub; this Mac's
    /// registry name for a wrapper started here on a Mac that is not the hub, since a wrapper with no host runs on the hub.
    internal func startHost(at place: StartPlace, backendID: String) -> String? {
        let hub = agentHosts?.hub?.name
        switch place {
        case .host(let name): return name == hub ? nil : name
        case .thisMac:
            guard let command = backends[backendID] as? CommandLaneBackend, command.passesDirectory,
                  let hosts = agentHosts, !hosts.isHub else { return nil }
            return hosts.selfName
        }
    }

    /// Why `agent` cannot start at `place` in `folder`; nil when it can. Reads only what is cached, so drawing a menu
    /// never waits on another Mac.
    func startUnavailableReason(_ agent: StartAgent, at place: StartPlace, folder: URL? = nil) -> String? {
        if agent.isLocalModel { return localAgentUnavailableReason(agent, at: place) }
        if let kind = agent.kind {
            guard allowedAgentSet.contains(kind) else { return "This app doesn’t run \(agent.title)." }
            if let allowed = configuration.agentAllowedForFolder, let folder, !allowed(kind, Self.canonicalFolder(folder)) {
                return "\(agent.title) isn’t allowed in \(folder.lastPathComponent)."
            }
        }
        guard let backendID = startBackendID(for: agent, at: place) else {
            if case .host(let name) = place { return "This app can’t start \(agent.title) on \(name)." }
            return "This app can’t start \(agent.title)."
        }
        switch place {
        case .thisMac:
            if let kind = agent.kind { return newSessionUnavailableReason(forAgent: kind, backendID: backendID) }
            return LaunchLine.isInstalled(agent.program) ? nil : "\(agent.title) isn’t installed on this Mac."
        case .host(let name):
            if agentHosts?.hosts.first(where: { $0.name == name })?.role == .client {
                return "\(name) opens sessions but doesn’t run them."
            }
            guard let answer = agentAvailability[name] else { return "Checking \(name)…" }
            guard let found = answer.found else { return "\(name) isn’t reachable right now." }
            return found.contains(agent.program) ? nil : "\(agent.title) isn’t installed on \(name)."
        }
    }

    /// The Start With menu for a row, or for a new session in a folder still to be chosen when `id` is nil: one section
    /// per Mac, each agent in it, disabled with the reason when it cannot start there.
    func startMenu(for id: AgentLane.ID?) -> [StartMenuSection] {
        let lane = id.flatMap { id in lanes.first { $0.id == id } }
        // A row checks what it runs; the + menus check the agent and Mac last chosen here.
        let current = id.map { startChoice(of: $0) } ?? lastStartChoice
        let hadSession = id.flatMap { sessions[$0] }.map(hasHadSession) ?? false
        let folder = lane?.directory ?? id.flatMap { sessions[$0] }.map { URL(fileURLWithPath: $0.currentDirectory) }
        let places = startPlaces
        return places.map { place in
            let title: String
            switch place {
            case .thisMac: title = "On This Mac"
            case .host(let name): title = "On \(name)"
            }
            let items = startAgents(at: place).map { agent in
                let label: String
                if id == nil { label = "\(agent.title)…" }
                else if hadSession { label = "New \(agent.title) Session" }
                else { label = "Start with \(agent.title)" }
                return StartMenuItem(agent: agent, place: place, title: label,
                                     disabledReason: startUnavailableReason(agent, at: place, folder: folder),
                                     isCurrent: current.map { $0.agent.id == agent.id && $0.place == place } ?? false)
            }
            return StartMenuSection(place: place, title: title, items: items)
        }
    }

    /// Look again for the agents on every other Mac whose answer is old or missing. Runs in the background; the menus
    /// change when the answers come.
    func refreshAgentAvailability(now: Date = Date()) {
        let config = effectiveHostSessions ?? HostSessionsConfiguration()
        registerLocalModelBackends()
        refreshLocalModels(now: now)
        let programs = Array(Set(startAgents.filter { !$0.isLocalModel }.map(\.program))).sorted()
        for case .host(let name) in startPlaces {
            guard agentHosts?.hosts.first(where: { $0.name == name })?.role != .client else { continue }
            if let known = agentAvailability[name] {
                let lifetime = known.found == nil ? Self.agentUnreachableRetry : Self.agentAvailabilityLifetime
                if now.timeIntervalSince(known.checkedAt) < lifetime { continue }
            }
            guard agentProbesGoing.insert(name).inserted else { continue }
            let probe = agentProbe
            let server = localAgentsEnabled ? localServerSetting : nil
            Task { @MainActor [weak self] in
                let answer = await probe(name, programs, server, config)
                guard let self else { return }
                self.agentProbesGoing.remove(name)
                self.agentAvailability[name] = HostAgentAvailability(
                    found: answer?.programs, localModels: answer.map { server == nil ? .notSet : $0.localModels } ?? .unreachable)
            }
        }
    }

    /// Where every Mac keeps its own local model server address: this app's defaults domain there, under the same key.
    internal var localServerSetting: AgentProbe.ServerSetting? {
        guard let domain = Bundle.main.bundleIdentifier, AgentProbe.isValidSettingName(domain) else { return nil }
        return .init(domain: domain, key: keys.localAgentServer)
    }

    /// The agent and Mac a session was last started with here, when they can still be used.
    var lastStartChoice: (agent: StartAgent, place: StartPlace)? {
        guard let saved = defaults.string(forKey: keys.lastStartChoice) else { return nil }
        let parts = saved.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let agent = startAgents.first(where: { $0.id == parts.first }) else { return nil }
        let host = parts.count > 1 ? parts[1] : ""
        let place: StartPlace = host.isEmpty ? .thisMac : .host(host)
        guard startPlaces.contains(place) else { return nil }
        return (agent, place)
    }

    internal func rememberStart(_ agent: StartAgent, at place: StartPlace) {
        defaults.set(agent.id + "@" + (place.hostName ?? ""), forKey: keys.lastStartChoice)
    }

    /// Start `agent` at `place` from a row, as the person's explicit command. A row that has never had a session becomes
    /// that agent on that Mac and starts. A row that has one keeps it, agent and Mac included, so Resume still continues
    /// it: the choice starts a new session in the same folder, in a row of its own just below.
    @discardableResult
    func start(_ agent: StartAgent, at place: StartPlace, from id: AgentLane.ID, focus: Bool = true,
               origin: LaneChangeOrigin = .person) -> AgentLaneSession? {
        guard let lane = lanes.first(where: { $0.id == id }), let session = sessions[id] else { return nil }
        let folder = lane.directory ?? URL(fileURLWithPath: session.currentDirectory)
        if let reason = startUnavailableReason(agent, at: place, folder: folder) {
            if origin == .person { presentStartFailure(reason) }
            return nil
        }
        guard let backendID = prepareStartBackend(agent, at: place) else { return nil }
        let host = startHost(at: place, backendID: backendID)
        rememberStart(agent, at: place)
        // A local model's row carries the environment its launcher needs, so it is always a row of its own.
        if lane.isClosable, !agent.isLocalModel, !hasHadSession(session), !session.isAttached, !session.isStarted {
            setHost(id, to: host ?? agentHosts?.hub?.name, reattach: false)
            reopen(id, as: backendID)
            return sessions[id]
        }
        let pinned = layout.pinned.contains(id)
        return startRow(backendID: backendID, host: host, folder: folder, section: layout.section(of: lane), after: id,
                        pinned: pinned, focus: focus, origin: origin)
    }

    /// Ask for a folder, then start `agent` at `place` there in `group`'s section: the + menus' choice of agent and Mac.
    @discardableResult
    func startNewSession(_ agent: StartAgent, at place: StartPlace, in group: LaneGroup, focus: Bool = true,
                         origin: LaneChangeOrigin = .person) async -> AgentLaneSession? {
        guard canAddLane(to: group) else { return nil }
        if let reason = startUnavailableReason(agent, at: place) {
            if origin == .person { presentStartFailure(reason) }
            return nil
        }
        guard let chosen = await configuration.chooseFolder(startingFolder(for: group)) else { return nil }
        let folder = Self.canonicalFolder(chosen)
        if let reason = startUnavailableReason(agent, at: place, folder: folder) {
            if origin == .person { presentStartFailure(reason) }
            return nil
        }
        guard let backendID = prepareStartBackend(agent, at: place) else { return nil }
        rememberStart(agent, at: place)
        return startRow(backendID: backendID, host: startHost(at: place, backendID: backendID), folder: folder,
                        section: group.isPinned ? nil : group.section, after: nil, pinned: group.isPinned, focus: focus,
                        origin: origin)
    }

    /// The backend for the start, the standard one registered first when the app has none of its own.
    private func prepareStartBackend(_ agent: StartAgent, at place: StartPlace) -> String? {
        guard let id = startBackendID(for: agent, at: place) else { return nil }
        if backends[id] == nil, let model = agent.model { register(localModelBackend(model: model)) }
        if backends[id] == nil, let kind = agent.kind, id == Self.standardBackendID(forAgent: kind) {
            register(standardBackend(forAgent: kind))
        }
        return backends[id] == nil ? nil : id
    }

    /// A new row of its own in `folder` on `backendID` and `host`, named by the one naming rule, opened as a start.
    private func startRow(backendID: String, host: String?, folder: URL, section: String?, after: AgentLane.ID?,
                          pinned: Bool, focus: Bool, origin: LaneChangeOrigin) -> AgentLaneSession? {
        var lane = AgentLane(id: UUID().uuidString, title: folder.lastPathComponent, directory: folder,
                             backendID: backendID, isClosable: true, section: section)
        lane.host = host
        if backendID.hasPrefix(LocalModels.backendPrefix) { lane.environment = localAgentEnvironment }
        let outcome = makeSeparateSession(&lane, host: .keep)
        guard outcome == .separate else {
            reportStartFailure(outcome, folder: lane.path, origin: origin)
            return nil
        }
        layout.move(lane.id, to: section)
        if pinned { layout.setPinned(lane.id, true) }
        let added = add(lane, focus: focus, open: true, after: after, keepingVariant: true, origin: origin)
        if let added { claimOwnership(of: added, created: true) }
        return added
    }
}
