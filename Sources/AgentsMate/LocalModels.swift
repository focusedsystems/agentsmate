import Foundation

/// What the local model server last said about its models.
public enum LocalModelsState: Equatable, Sendable {
    case unknown
    /// The model ids whose runners are all ready.
    case ready([String])
    /// The server did not answer.
    case unreachable
    /// That Mac has no server address set.
    case notSet
}

/// Local agents: Claude Code pointed at a model served on the local network. Off unless the person or app turns on
/// ``AgentsModeKeys/localAgentsEnabled``. A session is started by the launcher command
/// (``AgentsModeKeys/localAgentLauncher``, `claude` by default), which takes `--model <id>` and passes every other
/// argument to Claude Code, so Resume is Claude's own `--continue` through the same launcher and model. Each Mac reaches
/// the server by its own address, from ``AgentsModeKeys/localAgentServer`` in that Mac's own defaults, never shared or
/// synced: this Mac asks with its address, and another Mac is asked with its own over ssh, so the models are listed per Mac.
enum LocalModels {
    /// The backend ids of local-model rows start with this, followed by the model id.
    static let backendPrefix = "agentsmate.local."

    /// The model ids in a server's `/state` answer whose runners are all `RunnerReady`, in the order given.
    static func parse(_ data: Data) -> [String]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let instances: [Any]
        switch root["instances"] {
        case let list as [Any]: instances = list
        case let map as [String: Any]: instances = map.keys.sorted().compactMap { map[$0] }
        default: return []
        }
        var models: [String] = []
        for case let instance as [String: Any] in instances {
            // An instance may be wrapped in a one-key object naming its kind.
            let body = instance["shardAssignments"] == nil && instance.count == 1
                ? (instance.values.first as? [String: Any]) ?? instance : instance
            guard let shards = body["shardAssignments"] as? [String: Any], let model = shards["modelId"] as? String,
                  !model.isEmpty, isValidModel(model) else { continue }
            let runners: [Any]
            switch body["runners"] {
            case let list as [Any]: runners = list
            case let map as [String: Any]: runners = Array(map.values)
            default: runners = []
            }
            guard !runners.isEmpty, runners.allSatisfy(isReady) else { continue }
            if !models.contains(model) { models.append(model) }
        }
        return models
    }

    /// A runner is ready when its status, however it is written, is `RunnerReady`.
    private static func isReady(_ runner: Any) -> Bool {
        switch runner {
        case let text as String: return text == "RunnerReady"
        case let object as [String: Any]:
            if object["RunnerReady"] != nil, object.count == 1 { return true }
            for key in ["status", "state", "kind", "type"] {
                if let value = object[key] { return isReady(value) }
            }
            return false
        default: return false
        }
    }

    /// A model id a launcher may be handed: no spaces or shell characters.
    static func isValidModel(_ model: String) -> Bool {
        model.count <= 200 && !model.hasPrefix("-")
            && model.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-/:@".contains($0)) }
    }

    /// "Local · <name>", the name being the last part of the model id.
    static func title(of model: String) -> String {
        "Local · " + (model.split(separator: "/").last.map(String.init) ?? model)
    }

    static func agent(model: String, launcher: String) -> StartAgent {
        var agent = StartAgent(id: "local:" + model, title: title(of: model), program: launcher,
                               backendID: backendPrefix + model)
        agent.model = model
        return agent
    }

    /// Ask the server, off the main thread, with a short timeout. Nil when it did not answer.
    static func fetch(server: URL) async -> [String]? {
        var request = URLRequest(url: server.appendingPathComponent("state"), timeoutInterval: 4)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 6
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 8 << 20 else { return nil }
        return parse(data)
    }
}

public extension AgentsModeKeys {
    /// Whether local-model agents are offered; off when unset.
    var localAgentsEnabled: String { prefix + "localAgentsEnabled" }
    /// The command that starts Claude Code on a local model: a name on PATH or a path. `claude` when unset.
    var localAgentLauncher: String { prefix + "localAgentLauncher" }
    /// The local model server's base URL.
    var localAgentServer: String { prefix + "localAgentServer" }
}

public extension AgentLaneStore {
    var localAgentsEnabled: Bool {
        get { defaults.bool(forKey: keys.localAgentsEnabled) }
        set {
            defaults.set(newValue, forKey: keys.localAgentsEnabled)
            // The other Macs were asked without their servers; ask again.
            agentAvailability = [:]
            objectWillChange.send()
        }
    }

    /// The launcher command, `claude` unless set.
    var localAgentLauncher: String {
        let set = defaults.string(forKey: keys.localAgentLauncher)?.trimmingCharacters(in: .whitespaces) ?? ""
        return set.isEmpty ? "claude" : set
    }

    var localAgentServer: URL? {
        defaults.string(forKey: keys.localAgentServer).flatMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) }
            .flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
    }

    /// The local agents the menus list for `place`, from what the server answered that Mac. With the server not
    /// answering, not set or not asked yet, one placeholder stands for them and says why.
    internal func localModelAgents(at place: StartPlace) -> [StartAgent] {
        guard localAgentsEnabled else { return [] }
        if case .ready(let models) = localModelsState(at: place), !models.isEmpty {
            return models.map { LocalModels.agent(model: $0, launcher: localAgentLauncher) }
        }
        var placeholder = StartAgent(id: "local", title: "Local Model", program: localAgentLauncher,
                                     backendID: LocalModels.backendPrefix)
        placeholder.model = ""
        return [placeholder]
    }

    /// What the server said to `place`.
    internal func localModelsState(at place: StartPlace) -> LocalModelsState {
        switch place {
        case .thisMac: return localAgentServer == nil ? .notSet : localModels
        case .host(let name): return agentAvailability[name]?.localModels ?? .unknown
        }
    }

    /// Why a local agent cannot start at `place`; nil when it can.
    internal func localAgentUnavailableReason(_ agent: StartAgent, at place: StartPlace = .thisMac) -> String? {
        if case .host(let name) = place {
            guard let answer = agentAvailability[name] else { return "Checking \(name)…" }
            guard answer.found != nil else { return "\(name) isn’t reachable right now." }
            switch answer.localModels {
            case .unknown: return "Checking \(name)…"
            case .notSet: return "No local model server is set on \(name)."
            case .unreachable: return "The local model server isn’t answering on \(name)."
            case .ready(let models):
                guard let model = agent.model, models.contains(model) else { return "No local model is ready on \(name)." }
                return "A local model can’t be started on another Mac from here yet."
            }
        }
        switch localModelsState(at: .thisMac) {
        case .notSet: return "No local model server is set on this Mac."
        case .unknown: return "Checking the local model server…"
        case .unreachable: return "The local model server isn’t answering."
        case .ready(let models):
            guard let model = agent.model, models.contains(model) else { return "No local model is ready." }
        }
        let launcher = localAgentLauncher
        return LaunchLine.isInstalled(launcher) ? nil
            : "\((launcher as NSString).lastPathComponent) isn’t installed on this Mac."
    }

    /// The backend that runs `model` through the launcher: Claude Code, run directly, its `--continue` reaching the same
    /// launcher and model on Resume.
    internal func localModelBackend(model: String) -> CommandLaneBackend {
        let launcher = localAgentLauncher
        LaneResume.addClaudeLauncher((launcher as NSString).lastPathComponent)
        let command = ShellQuote.quote(launcher) + " --model " + ShellQuote.quote(model)
        return CommandLaneBackend(id: LocalModels.backendPrefix + model, displayName: LocalModels.title(of: model),
                                  command: command, returnsToShell: true, statusAgent: "claude")
    }

    /// Register the backend of every local-model row the list holds, so a row restored at launch has its launcher.
    internal func registerLocalModelBackends() {
        guard localAgentsEnabled else { return }
        for lane in lanes where lane.backendID.hasPrefix(LocalModels.backendPrefix) && backends[lane.backendID] == nil {
            let model = String(lane.backendID.dropFirst(LocalModels.backendPrefix.count))
            if LocalModels.isValidModel(model), !model.isEmpty { register(localModelBackend(model: model)) }
        }
    }

    /// Ask the server again when its answer is old. Runs in the background.
    internal func refreshLocalModels(now: Date = Date()) {
        guard localAgentsEnabled, let server = localAgentServer, !localModelsAsking else { return }
        let lifetime = localModels == .unreachable ? Self.agentUnreachableRetry : Self.agentAvailabilityLifetime
        guard localModels == .unknown || now.timeIntervalSince(localModelsCheckedAt) >= lifetime else { return }
        localModelsAsking = true
        let fetch = localModelFetch
        Task { @MainActor [weak self] in
            let models = await fetch(server)
            guard let self else { return }
            self.localModelsAsking = false
            self.localModelsCheckedAt = Date()
            self.localModels = models.map { .ready($0.filter(LocalModels.isValidModel)) } ?? .unreachable
        }
    }
}
