import AgentsMate
import AgentsMateStatus
import DevMateGit
import DevMateUI
import Foundation

/// The folder the Changes column shows for a session: the git work tree it
/// last worked in, which can differ from the folder its lane started in.
enum SessionWorkFolder: Equatable, Sendable {
    /// The session has worked in no other work tree: the lane's own folder.
    case launch
    /// A work tree other than the lane's, by its top folder.
    case tree(root: String)
    /// The worktree the session last worked in is gone.
    case removed(RemovedWorktree)

    /// Folder names that hold worktrees, such as `.worktrees/<name>`.
    static let worktreeContainers: Set<String> = [".worktrees", "worktrees"]
    /// How many of the newest places are looked at.
    static let placeLimit = 12

    /// The newest place in `trail` that is in a work tree, or a removed
    /// worktree when that is the newest. A place outside any work tree, such
    /// as a scratch file, is passed over.
    static func resolve(_ trail: SessionWorkTrail, launch: String?, probe: WorkTreeProbe) async -> SessionWorkFolder {
        let touches = Array(trail.touches.reversed().prefix(placeLimit))
        guard !touches.isEmpty else { return .launch }
        var asked = touches.map(\.path) + touches.compactMap(\.base)
        if let launch { asked.append(launch) }
        let places = await probe.places(Array(Set(asked)))
        let launchTop = launch.flatMap { places[$0]?.top }
        for touch in touches {
            guard let place = places[touch.path] else { continue }
            if place.exists {
                guard let top = place.top else { continue }
                return top == launchTop ? .launch : .tree(root: top)
            }
            let container = (place.ancestor as NSString).lastPathComponent
            if touch.removesWorktree || worktreeContainers.contains(container) {
                let folder = firstMissing(touch.path, below: place.ancestor)
                let repo = place.top ?? touch.base.flatMap { places[$0]?.top } ?? launchTop
                return .removed(await lastCommit(of: folder, repo: repo, trail: trail, probe: probe))
            }
            if let top = place.top { return top == launchTop ? .launch : .tree(root: top) }
        }
        return .launch
    }

    /// `ancestor`'s child on the way to `path`: the folder that was removed.
    static func firstMissing(_ path: String, below ancestor: String) -> String {
        let prefix = ancestor == "/" ? "/" : ancestor + "/"
        guard path.hasPrefix(prefix) else { return path }
        let rest = path.dropFirst(prefix.count)
        guard let first = rest.split(separator: "/").first else { return path }
        return prefix + first
    }

    /// The session's last commit from a removed worktree, if git still has it:
    /// one it reported making there, else the head of the branch it made for it.
    static func lastCommit(of folder: String, repo: String?, trail: SessionWorkTrail, probe: WorkTreeProbe) async -> RemovedWorktree {
        let made = trail.commits.reversed().filter { $0.folder == folder || $0.folder?.hasPrefix(folder + "/") == true }
        let branch = made.compactMap(\.branch).first ?? trail.touches.last { $0.path == folder && $0.branch != nil }?.branch
        var result = RemovedWorktree(path: folder, repo: repo, branch: branch)
        guard let repo else { return result }
        var candidates = made.prefix(3).map(\.hash).filter(isHash)
        if let branch, RemoteCheckout.isValidBase(branch) { candidates.append("refs/heads/" + branch) }
        for candidate in candidates {
            if let full = await probe.git(repo, ["rev-parse", "--verify", "--quiet", candidate + "^{commit}"])?
                .trimmingCharacters(in: .whitespacesAndNewlines), isHash(full) {
                result.commit = full
                break
            }
        }
        return result
    }

    static func isHash(_ text: String) -> Bool {
        (7...64).contains(text.count) && text.unicodeScalars.allSatisfy { "0123456789abcdef".unicodeScalars.contains($0) }
    }
}

/// A worktree the session worked in that is no longer on disk.
struct RemovedWorktree: Equatable, Sendable {
    var path: String
    /// The repository it belonged to, which still has its commits.
    var repo: String?
    var branch: String?
    /// The session's last commit there, in full, when git still has it.
    var commit: String?

    var name: String { (path as NSString).lastPathComponent }
}

/// What one place is on disk.
struct WorkPlace: Equatable, Sendable {
    var exists: Bool
    /// The place itself, or its nearest folder that exists.
    var ancestor: String
    /// The top of the work tree holding `ancestor`, if it is in one.
    var top: String?
}

/// Reads places and runs read-only git, on this Mac or on the lane's.
protocol WorkTreeProbe: Sendable {
    func places(_ paths: [String]) async -> [String: WorkPlace]
    /// Git's output, or nil when it failed.
    func git(_ repo: String, _ arguments: [String]) async -> String?
    /// The repositories in the folders under `folder`, or nil when they could not be read.
    func repositories(under folder: String) async -> [ChildRepository]?
}

extension WorkTreeProbe {
    func repositories(under folder: String) async -> [ChildRepository]? { nil }
}

/// Settings every read here runs git with, so reading never runs hooks,
/// filters, an external diff or a pager from the repository's config.
private let safeGit = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "diff.external=",
                       "-c", "core.pager=cat", "-c", "log.showSignature=false", "-c", "protocol.allow=never",
                       "-c", "core.sshCommand=/usr/bin/false", "-c", "credential.helper="]

/// The environment that keeps a partial clone from fetching what it lacks, as the script preamble sets it. A
/// repository's own `protocol.<name>.allow` would win over the setting above, not over this.
private let safeGitEnvironment = ["GIT_NO_LAZY_FETCH=1", "GIT_ALLOW_PROTOCOL=", "GIT_SSH_COMMAND=/usr/bin/false"]

/// Runs work that blocks its thread, such as `BoundedCommand`, on GCD. Swift's
/// own threads are one per core and are not added to when one blocks, so
/// waiting for a program on them can stall every task in the app.
private func offSwiftThreads<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
    }
}

struct LocalWorkTreeProbe: WorkTreeProbe {
    var gitPath = "/usr/bin/git"

    func places(_ paths: [String]) async -> [String: WorkPlace] {
        let gitPath = gitPath
        return await offSwiftThreads {
            var tops: [String: String?] = [:]
            var found: [String: WorkPlace] = [:]
            let fm = FileManager.default
            for path in paths where path.hasPrefix("/") {
                var ancestor = path
                var exists = true
                while !fm.fileExists(atPath: ancestor), ancestor != "/" {
                    exists = false
                    ancestor = (ancestor as NSString).deletingLastPathComponent
                }
                var isDirectory: ObjCBool = false
                fm.fileExists(atPath: ancestor, isDirectory: &isDirectory)
                let folder = isDirectory.boolValue ? ancestor : (ancestor as NSString).deletingLastPathComponent
                if tops[folder] == nil {
                    tops[folder] = Self.run(gitPath, folder, ["rev-parse", "--show-toplevel"])?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                found[path] = WorkPlace(exists: exists, ancestor: ancestor, top: tops[folder] ?? nil)
            }
            return found
        }
    }

    func git(_ repo: String, _ arguments: [String]) async -> String? {
        let gitPath = gitPath
        return await offSwiftThreads { Self.run(gitPath, repo, arguments) }
    }

    func repositories(under folder: String) async -> [ChildRepository]? {
        await offSwiftThreads {
            let arguments = ["-c", ChildRepositories.script, "agentsmate", folder, "\(ChildRepositories.depth)", "\(ChildRepositories.limit)"]
            guard let out = BoundedCommand.run("/bin/sh", arguments, timeout: 30, limit: 1 << 20), out.status == 0, !out.timedOut else { return nil }
            return ChildRepositories.parse(String(decoding: out.stdout, as: UTF8.self))
        }
    }

    static func run(_ git: String, _ repo: String, _ arguments: [String]) -> String? {
        guard let out = BoundedCommand.run("/usr/bin/env", safeGitEnvironment + [git, "-C", repo] + safeGit + arguments, timeout: 15, limit: 8 << 20),
              out.status == 0, !out.timedOut else { return nil }
        let text = String(decoding: out.stdout, as: UTF8.self)
        return text.isEmpty ? nil : text
    }
}

/// The same reads on the lane's own Mac, over the ssh the column already uses.
struct RemoteWorkTreeProbe: WorkTreeProbe {
    var checkout: RemoteCheckout

    static let preamble = """
    set -u
    PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin; export PATH
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_PARAMETERS GIT_EXTERNAL_DIFF
    GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat; export GIT_OPTIONAL_LOCKS GIT_TERMINAL_PROMPT GIT_PAGER
    GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL= GIT_SSH_COMMAND=/usr/bin/false; export GIT_NO_LAZY_FETCH GIT_ALLOW_PROTOCOL GIT_SSH_COMMAND
    """

    static let placesScript = preamble + """

    for p in "$@"; do
      a=$p; e=1
      while [ ! -e "$a" ] && [ "$a" != / ]; do e=0; a=$(dirname -- "$a"); done
      d=$a; [ -d "$d" ] || d=$(dirname -- "$d")
      t=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null)
      printf '%s\\0%s\\0%s\\0%s\\0' "$p" "$e" "$a" "$t"
    done
    """

    static let gitScript = preamble + """

    r=$1; shift
    exec git -C "$r" "$@"
    """

    /// The tail of the session's conversation file on its Mac.
    static let conversationScript = preamble + """

    f=$1 t=$2 c=$3
    if [ -z "$f" ] && [ -n "$t" ]; then
      for x in "${CODEX_HOME:-$HOME/.codex}"/sessions/*/*/*/rollout-*-"$t".jsonl; do [ -f "$x" ] && f=$x; done
    fi
    if [ -z "$f" ] && [ -n "$c" ]; then
      for x in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/"$c".jsonl; do [ -f "$x" ] && f=$x; done
    fi
    [ -n "$f" ] && [ -f "$f" ] && tail -c \(LaneTranscriptTail.bytes) "$f"
    exit 0
    """

    func run(_ script: String, _ arguments: [String], limit: Int = 8 << 20) async -> Data? {
        let command = (["/bin/sh", "-c", script, "agentsmate"] + arguments).map(RemoteShell.quote).joined(separator: " ")
        guard let ssh = RemoteChangesScript.sshArguments(for: checkout, remoteCommand: command) else { return nil }
        return await offSwiftThreads {
            guard let out = BoundedCommand.run("/usr/bin/ssh", ssh, timeout: 20, limit: limit), out.status == 0, !out.timedOut else { return nil }
            return out.stdout
        }
    }

    func places(_ paths: [String]) async -> [String: WorkPlace] {
        let paths = paths.filter(RemoteCheckout.isValidFolder)
        guard !paths.isEmpty, let data = await run(Self.placesScript, paths) else { return [:] }
        return Self.parsePlaces(String(decoding: data, as: UTF8.self))
    }

    func repositories(under folder: String) async -> [ChildRepository]? {
        guard RemoteCheckout.isValidFolder(folder),
              let data = await run(ChildRepositories.script, [folder, "\(ChildRepositories.depth)", "\(ChildRepositories.limit)"], limit: 1 << 20)
        else { return nil }
        return ChildRepositories.parse(String(decoding: data, as: UTF8.self))
    }

    static func parsePlaces(_ text: String) -> [String: WorkPlace] {
        let fields = text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var found: [String: WorkPlace] = [:]
        var i = 0
        while i + 3 < fields.count {
            let top = fields[i + 3].trimmingCharacters(in: .whitespacesAndNewlines)
            found[fields[i]] = WorkPlace(exists: fields[i + 1] == "1", ancestor: fields[i + 2], top: top.isEmpty ? nil : top)
            i += 4
        }
        return found
    }

    func git(_ repo: String, _ arguments: [String]) async -> String? {
        guard RemoteCheckout.isValidFolder(repo), let data = await run(Self.gitScript, [repo] + safeGit + arguments) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return text.isEmpty ? nil : text
    }

    /// The trail in the tail of the session's conversation, read on its Mac.
    func trail(_ conversation: LaneConversation) async -> SessionWorkTrail? {
        let arguments: [String]
        switch conversation {
        case .path(let path):
            guard RemoteCheckout.isValidFolder(path), path.hasSuffix(".jsonl") else { return nil }
            arguments = [path, "", ""]
        case .codexThread(let thread):
            guard Self.isID(thread) else { return nil }
            arguments = ["", thread, ""]
        case .claudeSession(let id):
            guard Self.isID(id) else { return nil }
            arguments = ["", "", id]
        }
        guard let data = await run(Self.conversationScript, arguments, limit: Int(LaneTranscriptTail.bytes) + 4096) else { return nil }
        return LaneTranscriptTail.trail(of: data)
    }

    static func isID(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 128 && !text.hasPrefix("-")
            && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
    }
}

/// A conversation's tail read in one piece.
enum LaneTranscriptTail {
    static let bytes: UInt64 = 1024 * 1024

    static func trail(of data: Data) -> SessionWorkTrail {
        var transcript = LaneTranscript(path: "/dev/null", window: nil)
        // The first line is usually cut; it does not parse and is skipped.
        transcript.consume(data)
        transcript.consume(Data([0x0A]))
        return transcript.workTrail
    }
}

/// The last commit from a removed worktree, shown as the column shows a
/// branch: its files, and each file's diff, read from the repository that
/// still holds it.
struct RemovedWorktreeCommitSource: ChangesSource {
    var removed: RemovedWorktree
    var repo: String
    var commit: String
    var probe: WorkTreeProbe
    var place: ChangesPlace

    struct Unreadable: LocalizedError {
        var errorDescription: String? { "The commit could not be read." }
    }

    func changes(scope: ChangeScope) async throws -> BranchChanges {
        var result = BranchChanges(scope: scope, root: removed.path, branch: removed.branch, headShort: String(commit.prefix(7)),
                                   compareTo: commit, repoName: (repo as NSString).lastPathComponent, worktreeName: removed.name)
        guard scope == .allChanges else { return result }
        async let names = probe.git(repo, ["show", "--format=", "--no-ext-diff", "--no-textconv", "--name-status", "-z", "-M", commit])
        async let numbers = probe.git(repo, ["show", "--format=", "--no-ext-diff", "--no-textconv", "--numstat", "-z", "-M", commit])
        async let header = probe.git(repo, ["log", "-1", "--format=%H%x00%h%x00%an%x00%ae%x00%s", commit])
        let (nameOutput, numberOutput, headerOutput) = await (names, numbers, header)
        guard let nameOutput else { throw Unreadable() }
        let counts = ChangeParser.numstat(numberOutput ?? "")
        result.files = ChangeParser.nameStatus(nameOutput).map { file in
            var file = file
            if let found = counts[file.path] { (file.insertions, file.deletions) = found }
            return file
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        if let headerOutput { result.commits = Self.commit(headerOutput).map { [$0] } ?? [] }
        return result
    }

    func diff(of file: ChangedFile, in changes: BranchChanges) async throws -> String {
        let paths = [file.path] + (file.oldPath.map { [$0] } ?? [])
        guard let text = await probe.git(repo, ["show", "--format=", "--no-color", "--no-ext-diff", "--no-textconv", "-M", commit, "--"] + paths)
        else { throw Unreadable() }
        return text
    }

    func watchedFolders() async -> [String] { [] }

    /// `git log -1 --format=%H%x00%h%x00%an%x00%ae%x00%s` as a commit.
    static func commit(_ text: String) -> RepoCommit? {
        let parts = text.trimmingCharacters(in: .newlines).split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5 else { return nil }
        let object = ["sha": parts[0], "shortSha": parts[1], "author": parts[2], "email": parts[3], "subject": parts[4]]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(RepoCommit.self, from: data)
    }
}
