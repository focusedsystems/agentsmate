import AppKit
import DevMateGit
import DevMateUI
import Foundation
import SwiftUI

/// A repository in a folder under the one a lane started in, as the Changes column lists it.
struct ChildRepository: Identifiable, Equatable, Sendable {
    /// Its top folder.
    var path: String
    var branch: String?
    var headShort: String?
    /// Files that differ from the last commit, new ones included. Nil when the repository sets a filter program that
    /// cannot be turned off, so its files were not compared.
    var changedFiles: Int? = 0
    /// Commits the branch has that its base lacks, and the reverse.
    var ahead = 0
    var behind = 0

    var id: String { path }
    var isQuiet: Bool { (changedFiles ?? 0) == 0 && ahead == 0 }

    /// The path below `folder`, which tells two repositories of one name apart.
    func name(under folder: String) -> String {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : (path as NSString).lastPathComponent
    }
}

/// Finds the repositories under a folder that is in none itself, and reads each one's state, in one read-only call.
enum ChildRepositories {
    /// How many folders down a repository may be, and how many are read.
    static let depth = 3
    static let limit = 80

    /// Repositories with something to show come first; each group is by name.
    static func ordered(_ repositories: [ChildRepository]) -> [ChildRepository] {
        repositories.sorted {
            $0.isQuiet == $1.isQuiet ? $0.path.localizedStandardCompare($1.path) == .orderedAscending : !$0.isQuiet
        }
    }

    /// The arguments are the folder, the depth and the limit. The home folder and anything above it are never
    /// searched, since that would look into every app's data. Links and hidden folders are passed over, and a
    /// repository is not searched for more. The base is the default branch's remote copy.
    ///
    /// Nobody chose these repositories one by one, so nothing their config names may run: each is read in a shell of
    /// its own with every filter driver turned off, as DevMate's reads do (one that cannot be is not compared, bytes and all), and the preamble allows no transport, so a
    /// partial clone never fetches what it lacks.
    static let script = RemoteWorkTreeProbe.preamble + """

    root=$1 deepest=$2 left=$3 seen=0
    case "$HOME/" in "${root%/}/"*) exit 0;; esac
    unset GIT_CONFIG_COUNT
    LC_ALL=C; export LC_ALL
    nl='
    '
    g() {
      r=$1; shift
      git -C "$r" -c core.fsmonitor=false -c core.hooksPath=/dev/null -c diff.external= -c log.showSignature=false \\
        -c protocol.allow=never -c core.sshCommand=/usr/bin/false -c credential.helper= "$@" 2>/dev/null
    }
    guard() {
      all=$(g "$1" config --includes --name-only --get-regexp '^filter\\..*\\.(clean|smudge|process|required)$')
      case $? in 0|1) ;; *) return 1;; esac
      drivers=$(printf '%s' "$all" | sed 's/\\.[^.]*$//' | sort -u) || return 1
      [ -z "$all" ] || [ -n "$drivers" ] || return 1
      set -f; i=0; oldifs=$IFS; IFS=$nl
      for v in $drivers; do
        case $v in *[!A-Za-z0-9._-]*) return 1;; esac
        for s in clean smudge process required; do
          e=; [ "$s" = required ] && e=false
          eval "GIT_CONFIG_KEY_$i=\\"\\$v.\\$s\\"; GIT_CONFIG_VALUE_$i=\\"\\$e\\"; export GIT_CONFIG_KEY_$i GIT_CONFIG_VALUE_$i"
          i=$((i + 1))
        done
      done
      IFS=$oldifs
      if [ "$i" -gt 0 ]; then GIT_CONFIG_COUNT=$i; export GIT_CONFIG_COUNT; fi
    }
    one() {
      b=$(g "$1" symbolic-ref --quiet --short HEAD)
      h=$(g "$1" rev-parse --short HEAD)
      n=-
      if guard "$1"; then n=$(g "$1" status --porcelain --ignore-submodules=dirty --untracked-files=normal | wc -l); fi
      c=$(g "$1" rev-list --left-right --count HEAD...refs/remotes/origin/HEAD) || c='0 0'
      printf '%s\\0%s\\0%s\\0%s\\0%s\\0' "$1" "$b" "$h" "$n" "$c"
    }
    walk() {
      for d in "$1"/*/; do
        d=${d%/}
        [ "$left" -gt 0 ] && [ "$seen" -lt 3000 ] || return 0
        seen=$((seen + 1))
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        case "${d##*/}" in node_modules|Pods|DerivedData|Library) continue;; esac
        if [ -e "$d/.git" ]; then left=$((left - 1)); (one "$d")
        elif [ "$2" -lt "$deepest" ]; then walk "$d" $(($2 + 1)); fi
      done
    }
    walk "${root%/}" 1
    exit 0
    """

    static func parse(_ text: String) -> [ChildRepository] {
        let fields = text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        return stride(from: 0, to: fields.count - 5, by: 5).map { i in
            let counts = fields[i + 4].split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
            return ChildRepository(path: fields[i], branch: fields[i + 1].isEmpty ? nil : fields[i + 1],
                                   headShort: fields[i + 2].isEmpty ? nil : fields[i + 2],
                                   changedFiles: Int(fields[i + 3].trimmingCharacters(in: .whitespaces)),
                                   ahead: counts.count == 2 ? counts[0] : 0, behind: counts.count == 2 ? counts[1] : 0)
        }
    }
}

/// The Changes column for a lane that started above its repositories: every one of them, and what each has changed.
struct ChildRepositoriesView: View {
    let folder: String
    let place: ChangesPlace
    let repositories: [ChildRepository]
    /// Reads them again; nil when they could not be read.
    let reload: @Sendable () async -> [ChildRepository]?
    /// Changes when the agent ends a turn.
    let refreshToken: Date?
    let open: (ChildRepository) -> Void

    @Environment(\.appearsActive) private var appearsActive
    @State private var latest: [ChildRepository]?
    @State private var selection: String?

    /// How often the list is read while it is on screen and its window is in front.
    static let interval: Duration = .seconds(60)

    private struct Refresh: Equatable {
        var folder: String
        var turn: Date?
        var active: Bool
    }

    private var shown: [ChildRepository] { ChildRepositories.ordered(latest ?? repositories) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            List(selection: $selection) {
                ForEach(shown) { repository in
                    ChildRepositoryRow(repository: repository, name: repository.name(under: folder))
                        .contentShape(Rectangle())
                        .onTapGesture { selection = repository.id; open(repository) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { open(repository) }
                }
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: String.self) { ids in
                if let repository = shown.first(where: { ids.contains($0.id) }) {
                    Button("Show Changes") { open(repository) }
                    if place == .thisMac {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: repository.path)])
                        }
                    }
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(repository.path, forType: .string)
                    }
                }
            } primaryAction: { ids in
                if let repository = shown.first(where: { ids.contains($0.id) }) { open(repository) }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: Refresh(folder: folder, turn: refreshToken, active: appearsActive)) {
            guard appearsActive else { return }
            while !Task.isCancelled {
                if let read = await reload(), !Task.isCancelled, !read.isEmpty { latest = read }
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text((folder as NSString).lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle).help(folder)
            Text(Self.summary(shown)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            if case .remote(let host) = place {
                Label("On \(host)", systemImage: "network").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    nonisolated static func summary(_ repositories: [ChildRepository]) -> String {
        let count = repositories.count, changed = repositories.filter { !$0.isQuiet }.count
        let total = count >= ChildRepositories.limit ? "First \(count) repositories" : count == 1 ? "1 repository" : "\(count) repositories"
        return changed == 0 ? "\(total), no changes" : "\(total), \(changed) with changes"
    }
}

struct ChildRepositoryRow: View {
    let repository: ChildRepository
    let name: String

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1).truncationMode(.middle)
                Label(repository.branch ?? repository.headShort.map { "Detached at \($0)" } ?? "No commits",
                      systemImage: "arrow.triangle.branch")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 2) {
                switch repository.changedFiles {
                case nil:
                    Text("Not Read").foregroundStyle(.secondary)
                        .help("This repository sets a filter program that cannot be turned off safely, so its files were not compared.")
                case 0?: Text("Clean").foregroundStyle(.secondary)
                case let count?: Text(count == 1 ? "1 file" : "\(count) files").monospacedDigit()
                }
                if repository.ahead > 0 || repository.behind > 0 {
                    Text(distance).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        .help("\(repository.ahead) commits ahead of and \(repository.behind) behind the default branch")
                }
            }
            .fixedSize()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
        }
        .padding(.vertical, 3)
        .help(repository.path)
        .accessibilityElement(children: .combine)
    }

    private var distance: String {
        [repository.ahead > 0 ? "\u{2191}\(repository.ahead)" : nil, repository.behind > 0 ? "\u{2193}\(repository.behind)" : nil]
            .compactMap { $0 }.joined(separator: " ")
    }
}
