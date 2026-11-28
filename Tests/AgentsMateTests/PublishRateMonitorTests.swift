import XCTest
import Combine
@testable import AgentsMate

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1_000_000_000
    var now: UInt64 {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private final class RecordingSink: PublishRateSink, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PublishRateEvent] = []
    var events: [PublishRateEvent] { lock.lock(); defer { lock.unlock() }; return stored }
    func record(_ event: PublishRateEvent) { lock.lock(); stored.append(event); lock.unlock() }
}

private final class FakeTicker: PublishRateTicker {
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var running = false
    func start(every seconds: Int, _ fire: @escaping @Sendable () -> Void) { starts += 1; running = true }
    func stop() { stops += 1; running = false }
}

/// Everything here runs on an injected clock and sink: no test waits or depends on timing.
final class PublishRateMonitorTests: XCTestCase {
    private let second: UInt64 = 1_000_000_000
    private var clock = FakeClock()
    private var sink = RecordingSink()
    private var ticker = FakeTicker()
    private var next: UInt64 = 1_000_000_000

    override func setUp() {
        clock = FakeClock()
        sink = RecordingSink()
        ticker = FakeTicker()
        next = 1_000_000_000
    }

    private func makeMonitor(limit: Int = 10) -> PublishRateMonitor {
        PublishRateMonitor(clock: { [clock] in clock.now }, sink: sink, budget: PublishRateBudget(limit: limit), ticker: ticker)
    }

    /// One window of ten seconds with `count` publishes spread over it.
    private func window(_ monitor: PublishRateMonitor, _ count: Int, source: PublishRateSource = .store, advance: Bool = true) {
        for i in 0..<count { clock.now = next + UInt64(i) * (9 * second) / UInt64(max(count, 1)); monitor.record(source) }
        if advance { next += 10 * second }
    }

    /// Ten seconds in which nothing publishes, ended by the tick a period arms.
    private func quietWindow(_ monitor: PublishRateMonitor) {
        next += 10 * second
        clock.now = next
        monitor.tick()
    }

    private func closeLastWindow(_ monitor: PublishRateMonitor) {
        clock.now = next
        monitor.tick()
    }

    func testNormalAndBurstyUseNeverLogs() {
        let monitor = makeMonitor()
        window(monitor, 5)
        window(monitor, 120)      // a launch burst
        for _ in 0..<30 { window(monitor, 0) }
        for _ in 0..<30 { window(monitor, 150) }   // busy, but under 20 a second
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events, [])
        XCTAssertEqual(ticker.starts, 0, "nothing is armed while no period is high")
    }

    func testTwoHighWindowsAreNotAPeriod() {
        let monitor = makeMonitor()
        window(monitor, 300)
        window(monitor, 300)
        window(monitor, 10)
        window(monitor, 300)
        window(monitor, 300)
        window(monitor, 10)
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events, [])
    }

    func testASustainedRateLogsItsStartBeforeAnythingEnds() {
        let monitor = makeMonitor()
        for _ in 0..<3 { window(monitor, 300) }
        closeLastWindow(monitor)
        let events = sink.events
        XCTAssertEqual(events.count, 1, "the start is out as soon as the third window closes, with the rate still high")
        XCTAssertEqual(events.first, PublishRateEvent(kind: .started, source: .store, windowSeconds: 10, threshold: 200, lastWindow: 300,
                                                      peakWindow: 300, windowsHigh: 3, highSeconds: 30, publishes: 900))
        XCTAssertTrue(ticker.running, "a tick is armed to end the period if publishing stops")
        for _ in 0..<5 { window(monitor, 300) }
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events.count, 1, "a period that goes on says nothing more")
    }

    func testThePeriodEndsAfterTwoLowWindowsEvenIfPublishingStops() {
        let monitor = makeMonitor()
        for _ in 0..<4 { window(monitor, 400) }
        closeLastWindow(monitor)
        quietWindow(monitor)
        XCTAssertEqual(sink.events.count, 1, "one low window does not end it")
        quietWindow(monitor)
        let events = sink.events
        XCTAssertEqual(events.map(\.kind), [.started, .ended])
        XCTAssertEqual(events.last?.windowsHigh, 4)
        XCTAssertEqual(events.last?.highSeconds, 40)
        XCTAssertEqual(events.last?.peakWindow, 400)
        XCTAssertEqual(events.last?.publishes, 1600)
        XCTAssertFalse(ticker.running, "the tick is cancelled when the period ends")
    }

    func testAnotherPeriodStartsOnlyAfterTheRateStaysLow() {
        let monitor = makeMonitor()
        for _ in 0..<3 { window(monitor, 300) }
        for _ in 0..<2 { window(monitor, 0) }
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events.map(\.kind), [.started, .ended])
        // High again at once: still resting, so nothing.
        for _ in 0..<5 { window(monitor, 300) }
        for _ in 0..<7 { window(monitor, 0) }
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events.map(\.kind), [.started, .ended], "no restart while resting")
        for _ in 0..<3 { window(monitor, 300) }
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events.map(\.kind), [.started, .ended, .started], "a start after a long enough rest")
    }

    func testAHardLimitOnMessagesAndAnEndForEveryLoggedStart() {
        let monitor = makeMonitor(limit: 5)
        for _ in 0..<4 {
            for _ in 0..<3 { window(monitor, 300) }
            for _ in 0..<12 { window(monitor, 0) }
        }
        closeLastWindow(monitor)
        let events = sink.events
        XCTAssertEqual(events.count, 4, "two periods fit in five messages; the others are silent")
        XCTAssertEqual(events.map(\.kind), [.started, .ended, .started, .ended])
    }

    func testTheStartIsLoggedEvenIfTheAppIsKilledBeforeTheEnd() {
        let monitor = makeMonitor(limit: 2)
        for _ in 0..<3 { window(monitor, 300) }
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events.map(\.kind), [.started])
    }

    func testTheStoreAndTheHeaderEdgeAreCountedApart() {
        let monitor = makeMonitor()
        // 120 a window is high for the edge (over 10 a second) and normal for the store.
        for _ in 0..<3 {
            window(monitor, 120, source: .headerEdge, advance: false)
            window(monitor, 120, source: .store)
        }
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events.map(\.source), [.headerEdge])
        XCTAssertEqual(sink.events.first?.threshold, 100)
        for _ in 0..<3 { window(monitor, 250, source: .store, advance: false); window(monitor, 5, source: .headerEdge) }
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events.map(\.source), [.headerEdge, .headerEdge, .store], "the edge's period ended as it fell quiet; the store's started on its own count")
        XCTAssertEqual(sink.events.map(\.kind), [.started, .ended, .started])
    }

    func testALongSilenceEndsAPeriodWithoutWalkingEveryWindow() {
        let monitor = makeMonitor()
        for _ in 0..<3 { window(monitor, 300) }
        closeLastWindow(monitor)
        clock.now = next + 3600 * 24 * second
        monitor.record(.store)
        XCTAssertEqual(sink.events.map(\.kind), [.started, .ended])
    }

    func testTheSinkCanOnlyReceiveFixedLabelsAndNumbers() {
        let event = PublishRateEvent(kind: .started, source: .store, windowSeconds: 10, threshold: 200, lastWindow: 1, peakWindow: 2,
                                     windowsHigh: 3, highSeconds: 30, publishes: 4)
        for child in Mirror(reflecting: event).children {
            switch child.value {
            case is Int: break
            case is PublishRateEvent.Kind, is PublishRateSource:
                XCTAssertTrue(Mirror(reflecting: child.value).children.isEmpty, "\(child.label ?? ""): a label with nothing attached")
            default: XCTFail("\(child.label ?? "?") is neither a number nor a fixed label")
            }
        }
    }

    // MARK: Publishers

    func testWatchingAddsNoPublishesAndSendsNoneOfItsOwn() {
        let monitor = makeMonitor()
        let store = ObservableObjectPublisher(), edge = ObservableObjectPublisher()
        monitor.watch(store: store, headerEdge: edge)
        var seenStore = 0, seenEdge = 0
        let a = store.sink { seenStore += 1 }, b = edge.sink { seenEdge += 1 }
        var tick: UInt64 = next
        for i in 0..<1800 {
            tick += 20_000_000
            clock.now = tick
            store.send()
            if i % 3 == 0 { edge.send() }
        }
        XCTAssertGreaterThan(sink.events.count, 0, "the rate was high, so the monitor did its work")
        XCTAssertEqual(seenStore, 1800)
        XCTAssertEqual(seenEdge, 600)
        withExtendedLifetime((a, b)) {}
    }

    func testStoppingWatchingStopsCounting() {
        let monitor = makeMonitor()
        let store = ObservableObjectPublisher(), edge = ObservableObjectPublisher()
        monitor.watch(store: store, headerEdge: edge)
        monitor.stopWatching()
        for i in 0..<2000 { clock.now = next + UInt64(i) * 10_000_000; store.send() }
        closeLastWindow(monitor)
        XCTAssertEqual(sink.events, [])
    }

    @MainActor
    func testTheMonitorEndsWithTheStoreAndNeverKeepsItAlive() {
        weak var weakStore: AgentLaneStore?
        weak var weakMonitor: PublishRateMonitor?
        autoreleasepool {
            let config = AgentLaneStore.Configuration(
                termProgram: "T", sessionFileDirectory: nil, usageSources: [], summaryCacheFile: nil, pullRequestLedgerFile: nil,
                pullRequestSeedFile: nil, findsDetachedSessions: false, sharedLanes: nil, liveSnapshotFile: nil,
                displayedExportFile: nil, sessionOwnerFile: nil)
            let store = AgentLaneStore(configuration: config, backends: [], statusFeed: nil,
                                       defaults: UserDefaults(suiteName: "publish-rate-\(UUID().uuidString)")!)
            weakStore = store
            weakMonitor = store.publishRateMonitor
            var seen = 0
            let sub = store.objectWillChange.sink { seen += 1 }
            store.objectWillChange.send()
            store.sidebarHeader.report(40)
            XCTAssertEqual(seen, 1, "the edge's publish never reaches the store's, and the monitor adds none")
            sub.cancel()
        }
        XCTAssertNil(weakStore, "the monitor does not hold the store")
        XCTAssertNil(weakMonitor, "and goes with it")
    }
}
