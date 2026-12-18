import Foundation
import AgentsMateStatus

/// The local models loaded for one Mac, as its launcher lists them.
public enum LocalModelsState: Equatable, Sendable {
    /// Not asked yet.
    case unknown
    /// The ready models; empty when the launcher lists none or fails.
    case ready([String])
    /// The launcher is not on that Mac.
    case missing
}

/// Local agents: Claude Code on a model loaded on the local network, through the `claude-local` launcher
/// (``AgentsModeKeys/localAgentLauncher`` names another). Each Mac runs its own launcher, which picks its own link to
/// the model server, so the models are listed per Mac. `claude-local --list --json` lists what is loaded; a session
/// starts with `claude-local --model <id>` in the folder, and every other argument goes on to Claude Code, so Resume is
/// Claude's own `--continue` through the same launcher and model, and the sessions are stored with Claude's own.
/// A Mac without the launcher shows no local items; one whose launcher lists nothing shows one disabled item.
enum LocalModels {
    /// The backend ids of local-model rows start with this, followed by the model id.
    static let backendPrefix = "agentsmate.local."
    /// The launcher when none is set.
    static let defaultLauncher = "claude-local"

    /// The ready model ids in `claude-local --list --json`: `[{"model", "ready", "context", "url"}]`.
    static func parse(_ data: Data) -> [String]? {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        var models: [String] = []
        for entry in list {
            guard let model = entry["model"] as? String, isValidModel(model), (entry["ready"] as? Bool) ?? false,
                  !models.contains(model) else { continue }
            models.append(model)
        }
        return models
    }

    /// A model id a launcher may be handed: no spaces or shell characters.
    static func isValidModel(_ model: String) -> Bool {
        !model.isEmpty && model.count <= 200 && !model.hasPrefix("-")
            && model.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-/:@".contains($0)) }
    }

    /// Quantization and format suffixes a short name leaves out.
    private static let suffixes: Set<String> = ["3bit", "4bit", "5bit", "6bit", "8bit", "bf16", "fp16", "fp8", "f16", "int4",
                                                "int8", "mlx", "gguf", "dwq", "awq", "gptq"]

    /// "Local · Qwen3 Coder Next" for `org/Qwen3-Coder-Next-4bit`: the last part of the id, its quantization suffixes
    /// dropped, hyphens as spaces.
    static func title(of model: String) -> String {
        var words = (model.split(separator: "/").last.map(String.init) ?? model).split(separator: "-").map(String.init)
        while words.count > 1, let last = words.last?.lowercased(),
              suffixes.contains(last) || last.range(of: #"^q\d(_[a-z0-9]+)*$"#, options: .regularExpression) != nil {
            words.removeLast()
        }
        return "Local · " + words.joined(separator: " ")
    }

    static func agent(model: String, launcher: String) -> StartAgent {
        var agent = StartAgent(id: "local:" + model, title: title(of: model), program: launcher,
                               backendID: backendPrefix + model)
        agent.model = model
        return agent
    }

    /// Ask this Mac's launcher, off the main thread, in a login shell so it is found as a terminal finds it.
    static func list(launcher: String, shell: String) async -> LocalModelsState {
        guard LaunchLine.isInstalled(launcher) else { return .missing }
        return await Task.detached(priority: .utility) { () -> LocalModelsState in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-lc", ShellQuote.quote(launcher) + " --list --json"]
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil,
                  let data = BoundedProcessOutput.read(process, from: stdout, limit: 1 << 20, timeout: 10) else { return .ready([]) }
            return .ready(parse(data) ?? [])
        }.value
    }
}

public extension AgentsModeKeys {
    /// Whether local-model agents are offered; on when unset, since they show only where a model is loaded.
    var localAgentsEnabled: String { prefix + "localAgentsEnabled" }
    /// The local launcher: a name on PATH or a path. `claude-local` when unset.
    var localAgentLauncher: String { prefix + "localAgentLauncher" }
}

public extension AgentLaneStore {
    var localAgentsEnabled: Bool {
        get { defaults.object(forKey: keys.localAgentsEnabled) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: keys.localAgentsEnabled)
            // The other Macs were asked without their launchers; ask again.
            agentAvailability = [:]
            objectWillChange.send()
        }
    }

    /// The launcher command, `claude-local` unless set.
    var localAgentLauncher: String {
        let set = defaults.string(forKey: keys.localAgentLauncher)?.trimmingCharacters(in: .whitespaces) ?? ""
        return set.isEmpty ? LocalModels.defaultLauncher : set
    }

    /// What `place`'s launcher listed.
    internal func localModelsState(at place: StartPlace) -> LocalModelsState {
        switch place {
        case .thisMac: return localModels
        case .host(let name): return agentAvailability[name]?.localModels ?? .unknown
        }
    }

    /// The local agents listed for `place`: each ready model, or one disabled item when the launcher is there with
    /// nothing loaded. None where the launcher is missing or has not answered yet.
    internal func localModelAgents(at place: StartPlace) -> [StartAgent] {
        guard localAgentsEnabled, case .ready(let models) = localModelsState(at: place) else { return [] }
        guard models.isEmpty else { return models.map { LocalModels.agent(model: $0, launcher: localAgentLauncher) } }
        var placeholder = StartAgent(id: "local", title: "Local Model", program: localAgentLauncher,
                                     backendID: LocalModels.backendPrefix)
        placeholder.model = ""
        return [placeholder]
    }

    /// Why a local agent cannot start at `place`; nil when it can.
    internal func localAgentUnavailableReason(_ agent: StartAgent, at place: StartPlace = .thisMac) -> String? {
        guard case .ready(let models) = localModelsState(at: place), let model = agent.model, models.contains(model) else {
            return "No local model loaded."
        }
        if case .host = place { return "A local model can’t be started on another Mac from here yet." }
        return nil
    }

    /// The backend that runs `model` through the launcher: Claude Code, run directly in the folder, its `--continue`
    /// reaching the same launcher and model on Resume.
    internal func localModelBackend(model: String) -> CommandLaneBackend {
        let launcher = localAgentLauncher
        LaneResume.addClaudeLauncher((launcher as NSString).lastPathComponent)
        let command = ShellQuote.quote(launcher) + " --model " + ShellQuote.quote(model)
        return CommandLaneBackend(id: LocalModels.backendPrefix + model, displayName: LocalModels.title(of: model),
                                  command: command, returnsToShell: true, statusAgent: "claude")
    }

    /// Register the backend of every local-model row the list holds, so a row restored at launch has its launcher.
    internal func registerLocalModelBackends() {
        for lane in lanes where lane.backendID.hasPrefix(LocalModels.backendPrefix) && backends[lane.backendID] == nil {
            let model = String(lane.backendID.dropFirst(LocalModels.backendPrefix.count))
            if LocalModels.isValidModel(model) { register(localModelBackend(model: model)) }
        }
    }

    /// Ask this Mac's launcher again when its answer is old. Runs in the background.
    internal func refreshLocalModels(now: Date = Date()) {
        guard localAgentsEnabled, !localModelsAsking else { return }
        guard localModels == .unknown || now.timeIntervalSince(localModelsCheckedAt) >= Self.agentAvailabilityLifetime else { return }
        localModelsAsking = true
        let list = localModelList, launcher = localAgentLauncher
        let shell = effectiveHostSessions?.shell ?? HostSessionsConfiguration().shell
        Task { @MainActor [weak self] in
            let state = await list(launcher, shell)
            guard let self else { return }
            self.localModelsAsking = false
            self.localModelsCheckedAt = Date()
            self.localModels = state
        }
    }
}
