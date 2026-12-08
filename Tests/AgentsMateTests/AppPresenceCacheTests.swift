import XCTest
@testable import AgentsMate

final class AppPresenceCacheTests: XCTestCase {
    func testRunningListIsReadOnceUntilCleared() {
        let cache = AppPresenceCache.shared
        cache.clear()
        var reads = 0
        let scan = { () -> [String: String] in reads += 1; return ["com.example.a": "A"] }
        XCTAssertEqual(cache.runningApps(compute: scan), ["com.example.a": "A"])
        XCTAssertEqual(cache.runningApps(compute: scan), ["com.example.a": "A"])
        XCTAssertEqual(reads, 1)
        cache.clear()
        _ = cache.runningApps(compute: scan)
        XCTAssertEqual(reads, 2)
        cache.clear()
    }
}
