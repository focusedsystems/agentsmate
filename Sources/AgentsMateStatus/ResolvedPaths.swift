import Foundation

/// Folder paths already resolved on disk, kept for a moment. Resolving one
/// asks the disk about every folder above it, and one status pass compares
/// every row's folder with every session's, so the same few folders were
/// resolved thousands of times over on the main thread.
final class ResolvedPaths: @unchecked Sendable {
    static let shared = ResolvedPaths()

    /// Short, so a link pointed somewhere else is seen at the next pass.
    let lifetime: Duration
    private let limit: Int
    private let now: () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var kept: [String: (path: String, until: ContinuousClock.Instant)] = [:]

    init(lifetime: Duration = .seconds(2), limit: Int = 2000,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.lifetime = lifetime
        self.limit = limit
        self.now = now
    }

    func path(for path: String, resolve: (String) -> String) -> String {
        let time = now()
        lock.lock()
        let found = kept[path]
        lock.unlock()
        if let found, found.until > time { return found.path }
        // Outside the lock: a folder on a slow disk holds up no other.
        let resolved = resolve(path)
        lock.lock()
        if kept.count >= limit { kept.removeAll(keepingCapacity: true) }
        kept[path] = (resolved, time + lifetime)
        lock.unlock()
        return resolved
    }
}
