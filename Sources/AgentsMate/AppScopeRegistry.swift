import Foundation

/// Which app an unclaimed session belongs to, decided from the apps' own scope files and nothing else, so the rows an app
/// lists never depend on which other apps are open on that Mac. The scope files (`<bundle id>.json` in the agent-apps
/// registry) are installed the same on every Mac.
///
/// An app lists a part of what another lists when its scope is smaller. A session whose folder is inside a repository of a
/// smaller registered app belongs to that app, and the larger app lists no found row for it; on a tie in size the lexically
/// smaller bundle id has it. Which app holds the terminal is still decided by what runs (``AttachPeers``).
public struct AppScopeRegistry: Sendable {
    public struct Scope: Equatable, Sendable {
        public var bundleID: String
        public var paths: [String]
        public init(bundleID: String, paths: [String]) {
            self.bundleID = bundleID
            self.paths = paths
        }
    }

    public var ownBundleID: String
    /// Every registered app's scope. The default reads the registry folder.
    public var scopes: @Sendable () -> [Scope]

    public init(ownBundleID: String, scopes: @escaping @Sendable () -> [Scope]) {
        self.ownBundleID = ownBundleID
        self.scopes = scopes
    }

    /// The registry folder of this Mac. Nil outside an app bundle, so a test host or a command-line tool applies no rule.
    public static var standard: AppScopeRegistry? {
        guard let own = Bundle.main.bundleIdentifier, !own.isEmpty, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/agent-apps/repos", isDirectory: true)
        return AppScopeRegistry(ownBundleID: own, scopes: { read(folder) })
    }

    static func read(_ folder: URL) -> [Scope] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted().compactMap { name in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let app = object["app"] as? [String: Any], let id = app["id"] as? String,
                  let sections = object["sections"] as? [[String: Any]] else { return nil }
            let paths = sections.flatMap { ($0["repos"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String } }
            return Scope(bundleID: id, paths: paths)
        }
    }

    private static func contains(_ path: String, _ directory: String) -> Bool {
        let a = (path as NSString).standardizingPath, b = (directory as NSString).standardizingPath
        return b == a || b.hasPrefix(a.hasSuffix("/") ? a : a + "/")
    }

    /// Whether another registered app has the session in `directory`: its scope holds the folder and is smaller than this
    /// app's, or the same size with the smaller bundle id.
    public func isHeldByAnotherApp(directory: String?) -> Bool {
        guard let directory, !directory.isEmpty else { return false }
        let all = scopes()
        guard let own = all.first(where: { $0.bundleID == ownBundleID }) else { return false }
        return all.contains { other in
            guard other.bundleID != ownBundleID, other.paths.contains(where: { Self.contains($0, directory) }) else { return false }
            return other.paths.count < own.paths.count || (other.paths.count == own.paths.count && other.bundleID < own.bundleID)
        }
    }
}
