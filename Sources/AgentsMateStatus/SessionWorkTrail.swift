import Foundation

/// Where a session has been working, read from its conversation: the folders
/// it ran commands in and the files it edited, newest last, and the commits it
/// reported making. A reader turns the newest place that is in a git work tree
/// into the folder the Changes column shows.
public struct SessionWorkTrail: Equatable, Hashable, Sendable {
    /// One place the session worked.
    public struct Touch: Equatable, Hashable, Sendable {
        /// An absolute folder or file.
        public var path: String
        /// The folder the command that named it ran in, when a command named it.
        public var base: String?
        /// The branch a `git worktree add -b` made for this folder.
        public var branch: String?
        /// The session removed this folder as a worktree.
        public var removesWorktree: Bool

        public init(path: String, base: String? = nil, branch: String? = nil, removesWorktree: Bool = false) {
            self.path = path
            self.base = base
            self.branch = branch
            self.removesWorktree = removesWorktree
        }
    }

    /// A commit the session reported, as git prints it: `[branch abc1234] Subject`.
    public struct Commit: Equatable, Hashable, Sendable {
        public var hash: String
        /// Nil for a detached HEAD.
        public var branch: String?
        /// Where the session was last working when git printed it.
        public var folder: String?

        public init(hash: String, branch: String? = nil, folder: String? = nil) {
            self.hash = hash
            self.branch = branch
            self.folder = folder
        }
    }

    static let touchLimit = 24
    static let commitLimit = 24

    /// Distinct places, newest last.
    public private(set) var touches: [Touch] = []
    /// Reported commits, newest last.
    public private(set) var commits: [Commit] = []

    public init(touches: [Touch] = [], commits: [Commit] = []) {
        self.touches = touches
        self.commits = commits
    }

    public var isEmpty: Bool { touches.isEmpty }

    /// The newest place, which is where the session was last working.
    public var latest: Touch? { touches.last }

    mutating func touch(_ touch: Touch) {
        guard touch.path.hasPrefix("/") else { return }
        if let last = touches.last, last.path == touch.path {
            touches[touches.count - 1].branch = touch.branch ?? last.branch
            touches[touches.count - 1].removesWorktree = touch.removesWorktree || last.removesWorktree
            return
        }
        var touch = touch
        if let old = touches.firstIndex(where: { $0.path == touch.path }) {
            touch.branch = touch.branch ?? touches[old].branch
            touches.remove(at: old)
        }
        touches.append(touch)
        if touches.count > Self.touchLimit { touches.removeFirst(touches.count - Self.touchLimit) }
    }

    mutating func record(commitsIn text: String) {
        for (branch, hash) in Self.commitLines(in: text) where !commits.contains(where: { $0.hash == hash }) {
            commits.append(Commit(hash: hash, branch: branch, folder: latest?.path))
        }
        if commits.count > Self.commitLimit { commits.removeFirst(commits.count - Self.commitLimit) }
    }

    // MARK: Reading commands

    private static let commitPattern = try! NSRegularExpression(
        pattern: #"^\[([^\]\n]+?) ([0-9a-f]{7,40})\] "#, options: [.anchorsMatchLines])

    /// The `[branch hash]` lines `git commit` and `git merge --squash` print.
    static func commitLines(in text: String) -> [(branch: String?, hash: String)] {
        guard text.contains("] ") else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return commitPattern.matches(in: text, range: range).compactMap { match in
            guard let b = Range(match.range(at: 1), in: text), let h = Range(match.range(at: 2), in: text) else { return nil }
            var branch = String(text[b]).replacingOccurrences(of: " (root-commit)", with: "")
            if branch.hasPrefix("detached HEAD") || branch.contains(" ") { branch = "" }
            return (branch.isEmpty ? nil : branch, String(text[h]))
        }
    }

    /// An absolute, tidy form of `path`, read from `base` when relative. Nil
    /// for what cannot be placed: a home-relative or variable path, or a
    /// relative one with no base.
    static func resolve(_ path: String, base: String?) -> String? {
        let path = path.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, !path.hasPrefix("~"), !path.contains("$"), !path.contains("*"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let joined: String
        if path.hasPrefix("/") {
            joined = path
        } else if let base, base.hasPrefix("/") {
            joined = (base as NSString).appendingPathComponent(path)
        } else {
            return nil
        }
        return tidy(joined)
    }

    /// `path` with `.`, `..` and empty parts taken out, by text alone: the
    /// path may be on another Mac, and nothing here touches the disk.
    static func tidy(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// The places one shell command works in, in order: the folders it `cd`s
    /// to, `git -C` folders, and the folders `git worktree add` and `remove`
    /// name. Commands with none of these work where they start, which is not
    /// a new place.
    static func touches(inCommand command: String, base start: String?) -> [Touch] {
        var found: [Touch] = []
        var dir = start
        for segment in segments(command) {
            var words = words(segment)
            while let first = words.first, first.contains("="), !first.hasPrefix("-"), !first.hasPrefix("/") { words.removeFirst() }
            if words.first == "env" { words.removeFirst() }
            guard let head = words.first else { continue }
            if head == "cd" || head == "pushd", words.count >= 2, let to = resolve(words[1], base: dir) {
                dir = to
                found.append(Touch(path: to))
                continue
            }
            guard (head as NSString).lastPathComponent == "git" else { continue }
            var index = 1
            var gitDir = dir
            while index < words.count, words[index].hasPrefix("-") {
                if words[index] == "-C", index + 1 < words.count {
                    if let to = resolve(words[index + 1], base: gitDir) {
                        gitDir = to
                        found.append(Touch(path: to))
                    }
                    index += 2
                } else if words[index] == "-c", index + 1 < words.count {
                    index += 2
                } else {
                    index += 1
                }
            }
            guard index + 1 < words.count, words[index] == "worktree" else { continue }
            let action = words[index + 1]
            guard action == "add" || action == "remove" else { continue }
            var branch: String?
            var operand: String?
            var i = index + 2
            while i < words.count {
                let word = words[i]
                if word == "-b" || word == "-B" {
                    if i + 1 < words.count { branch = words[i + 1] }
                    i += 2
                    continue
                }
                if word == "--reason" { i += 2; continue }
                if !word.hasPrefix("-"), operand == nil { operand = word }
                i += 1
            }
            if let operand, let to = resolve(operand, base: gitDir) {
                found.append(Touch(path: to, base: gitDir, branch: branch, removesWorktree: action == "remove"))
            }
        }
        return found
    }

    /// The files an `apply_patch` body names, as written in it.
    static func patchPaths(_ patch: String) -> [String] {
        guard patch.contains("*** ") else { return [] }
        let markers = ["*** Update File: ", "*** Add File: ", "*** Delete File: ", "*** Move to: "]
        var paths: [String] = []
        for line in patch.split(whereSeparator: \.isNewline) {
            for marker in markers where line.hasPrefix(marker) {
                let path = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
                if !path.isEmpty { paths.append(path) }
            }
        }
        return paths
    }

    /// A command split where one command ends and the next begins.
    private static func segments(_ command: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        var chars = Array(command)
        var i = 0
        // A heredoc body is data, not commands.
        if let heredoc = command.range(of: "<<") { chars = Array(command[..<heredoc.lowerBound]) }
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                current.append(c)
                if c == q { quote = nil }
            } else if c == "'" || c == "\"" {
                quote = c
                current.append(c)
            } else if c == ";" || c == "\n" || c == "|" || (c == "&" && i + 1 < chars.count && chars[i + 1] == "&") || c == "(" || c == ")" {
                parts.append(current)
                current = ""
                if c == "&" || (c == "|" && i + 1 < chars.count && chars[i + 1] == "|") { i += 1 }
            } else {
                current.append(c)
            }
            i += 1
        }
        parts.append(current)
        return parts
    }

    /// A segment's words with quotes removed.
    private static func words(_ segment: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var inWord = false
        for c in segment {
            if let q = quote {
                if c == q { quote = nil } else { current.append(c) }
            } else if c == "'" || c == "\"" {
                quote = c
                inWord = true
            } else if c == " " || c == "\t" {
                if inWord { words.append(current); current = ""; inWord = false }
            } else {
                current.append(c)
                inWord = true
            }
        }
        if inWord { words.append(current) }
        return words
    }
}
