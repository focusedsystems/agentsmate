import Foundation
import Combine
import os

/// Which object's publishes are counted.
enum PublishRateSource: Int, Sendable, CaseIterable {
    case store
    case headerEdge
}

/// What the monitor reports, and nothing else: a fixed kind, a fixed source and counts. There is no
/// text in it, so no name, title, path, host, id or prompt can reach a log through it.
struct PublishRateEvent: Equatable, Sendable {
    enum Kind: Sendable { case started, ended }

    var kind: Kind
    var source: PublishRateSource
    var windowSeconds: Int
    /// Publishes a window must reach to count as high.
    var threshold: Int
    /// Publishes in the window that closed last.
    var lastWindow: Int
    /// The most publishes in any window of the period.
    var peakWindow: Int
    /// Windows the period has lasted.
    var windowsHigh: Int
    /// Seconds the period has lasted.
    var highSeconds: Int
    /// Publishes counted across the period.
    var publishes: Int
}

protocol PublishRateSink: Sendable {
    func record(_ event: PublishRateEvent)
}

/// How many messages a launch may write, shared by every monitor in the process. A period takes two
/// at its start (its start and its end), so a period that is logged as started is always logged as
/// ended, and the total never passes the limit.
final class PublishRateBudget: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    let limit: Int

    init(limit: Int) { self.limit = limit }

    func take(_ messages: Int) -> Bool {
        lock.withLock { used in
            guard used + messages <= limit else { return false }
            used += messages
            return true
        }
    }

    var used: Int { lock.withLock { $0 } }

    static let launch = PublishRateBudget(limit: 10)
}

struct PublishRateConfiguration: Sendable {
    /// Each count covers this long.
    var windowSeconds = 10
    /// Publishes per second that count as high, by source.
    var storePerSecond = 20
    var headerEdgePerSecond = 10
    /// Windows in a row at or above the threshold before a period starts.
    var windowsToStart = 3
    /// Windows in a row below it before the period ends.
    var windowsToEnd = 2
    /// Windows in a row below it, counted from the end of a period, before another may start.
    var windowsBeforeRestart = 6

    func threshold(_ source: PublishRateSource) -> Int {
        (source == .store ? storePerSecond : headerEdgePerSecond) * windowSeconds
    }
}

/// The counts of one source, window by window. Plain values, no clock of its own.
struct PublishRateTracker: Sendable {
    enum Phase: Sendable { case quiet, high, resting }

    let source: PublishRateSource
    private(set) var phase = Phase.quiet
    private(set) var windowStart: UInt64 = 0
    private(set) var count = 0
    private var started = false
    private var highRun = 0
    private var lowRun = 0
    private var runPublishes = 0
    private var peak = 0
    private var periodWindows = 0
    private var logged = false

    init(source: PublishRateSource) { self.source = source }

    var isHigh: Bool { phase == .high }

    /// Count one publish at `now` (nanoseconds); closes the windows that ended before it.
    mutating func publish(now: UInt64, configuration: PublishRateConfiguration, budget: PublishRateBudget,
                          emit: (PublishRateEvent) -> Void) {
        close(upTo: now, configuration: configuration, budget: budget, emit: emit)
        count &+= 1
    }

    /// Close the windows that ended before `now`, for a source that has stopped publishing.
    mutating func close(upTo now: UInt64, configuration: PublishRateConfiguration, budget: PublishRateBudget,
                        emit: (PublishRateEvent) -> Void) {
        let length = UInt64(configuration.windowSeconds) * 1_000_000_000
        guard started else {
            started = true
            windowStart = now
            return
        }
        guard now >= windowStart &+ length else { return }
        let elapsed = Int((now - windowStart) / length)
        finish(window: count, configuration: configuration, budget: budget, emit: emit)
        count = 0
        // Quiet windows have the same effect once there are enough of them to end and rest.
        let quiet = min(elapsed - 1, configuration.windowsToEnd + configuration.windowsBeforeRestart + 1)
        for _ in 0..<max(quiet, 0) { finish(window: 0, configuration: configuration, budget: budget, emit: emit) }
        windowStart &+= UInt64(elapsed) * length
    }

    private mutating func finish(window: Int, configuration: PublishRateConfiguration, budget: PublishRateBudget,
                                 emit: (PublishRateEvent) -> Void) {
        let high = window >= configuration.threshold(source)
        switch phase {
        case .quiet:
            if high {
                highRun += 1
                runPublishes += window
                peak = max(peak, window)
                guard highRun >= configuration.windowsToStart else { return }
                phase = .high
                periodWindows = highRun
                lowRun = 0
                logged = budget.take(2)
                if logged { emit(event(.started, window: window, configuration)) }
            } else {
                highRun = 0
                runPublishes = 0
                peak = 0
            }
        case .high:
            periodWindows += 1
            runPublishes += window
            peak = max(peak, window)
            lowRun = high ? 0 : lowRun + 1
            if lowRun >= configuration.windowsToEnd {
                phase = .resting
                if logged { emit(event(.ended, window: window, configuration)) }
            }
        case .resting:
            lowRun = high ? 0 : lowRun + 1
            if lowRun >= configuration.windowsBeforeRestart {
                phase = .quiet
                highRun = 0
                runPublishes = 0
                peak = 0
            }
        }
    }

    private func event(_ kind: PublishRateEvent.Kind, window: Int, _ configuration: PublishRateConfiguration) -> PublishRateEvent {
        // An ended period does not count the quiet windows that ended it.
        let windows = kind == .ended ? max(periodWindows - lowRun, 1) : periodWindows
        return PublishRateEvent(kind: kind, source: source, windowSeconds: configuration.windowSeconds,
                                threshold: configuration.threshold(source), lastWindow: window, peakWindow: peak,
                                windowsHigh: windows, highSeconds: windows * configuration.windowSeconds,
                                publishes: runPublishes)
    }
}

/// Starts and cancels the tick that ends a period for a source that has stopped publishing.
protocol PublishRateTicker: AnyObject {
    func start(every seconds: Int, _ fire: @escaping @Sendable () -> Void)
    func stop()
}

final class DispatchPublishRateTicker: PublishRateTicker, @unchecked Sendable {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?

    func start(every seconds: Int, _ fire: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(seconds), repeating: .seconds(seconds), leeway: .seconds(1))
        timer.setEventHandler(handler: fire)
        timer.resume()
        self.timer = timer
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        timer?.cancel()
        timer = nil
    }

    deinit { timer?.cancel() }
}

/// Counts how often the store and the sidebar header's edge publish, and writes one message when a
/// rate stays high for several windows in a row and one when it comes down. It exists so that the
/// next time an app spins, the log says whether the cause was publishing.
///
/// A publish costs a lock, a clock read and an increment: no allocation, file, stack capture or
/// timer. The only timer runs while a period is high, to end it for a source that has stopped
/// publishing. The monitor holds neither the store nor the edge, only subscriptions to their
/// publishers whose closures hold the monitor weakly; it is held by the store, so it ends with it.
/// It publishes nothing and changes nothing the views see.
///
/// Not seen: a main thread that is blocked outright (nothing publishes and nothing ends), and
/// redraws that no publish caused. No message does not mean all is well.
final class PublishRateMonitor: @unchecked Sendable {
    private struct State {
        var trackers = PublishRateSource.allCases.map { PublishRateTracker(source: $0) }
    }

    private let configuration: PublishRateConfiguration
    private let clock: @Sendable () -> UInt64
    private let sink: any PublishRateSink
    private let budget: PublishRateBudget
    private let ticker: any PublishRateTicker
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var subscriptions: [AnyCancellable] = []

    init(configuration: PublishRateConfiguration = .init(),
         clock: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
         sink: any PublishRateSink = PublishRateLogSink(), budget: PublishRateBudget = .launch,
         ticker: any PublishRateTicker = DispatchPublishRateTicker()) {
        self.configuration = configuration
        self.clock = clock
        self.sink = sink
        self.budget = budget
        self.ticker = ticker
    }

    /// Count what these two publishers send.
    func watch(store: ObservableObjectPublisher, headerEdge: ObservableObjectPublisher) {
        subscriptions = [
            store.sink { [weak self] in self?.record(.store) },
            headerEdge.sink { [weak self] in self?.record(.headerEdge) },
        ]
    }

    /// Stop counting, as if never watched.
    func stopWatching() { subscriptions = [] }

    func record(_ source: PublishRateSource) {
        let now = clock()
        let configuration = configuration, budget = budget
        let (events, anyHigh) = state.withLock { state -> ([PublishRateEvent], Bool) in
            var pending: [PublishRateEvent] = []
            state.trackers[source.rawValue].publish(now: now, configuration: configuration, budget: budget) { pending.append($0) }
            return (pending, pending.isEmpty ? false : state.trackers.contains { $0.isHigh })
        }
        finish(events, anyHigh: anyHigh)
    }

    /// Close the windows that have ended, for the sources that stopped publishing.
    func tick() {
        let now = clock()
        let configuration = configuration, budget = budget
        let (events, anyHigh) = state.withLock { state -> ([PublishRateEvent], Bool) in
            var pending: [PublishRateEvent] = []
            for index in state.trackers.indices {
                state.trackers[index].close(upTo: now, configuration: configuration, budget: budget) { pending.append($0) }
            }
            return (pending, state.trackers.contains { $0.isHigh })
        }
        finish(events, anyHigh: anyHigh)
    }

    private func finish(_ events: [PublishRateEvent], anyHigh: Bool) {
        // The common case, a publish that ends no window, returns here without a message or a timer call.
        guard !events.isEmpty else { return }
        for event in events { sink.record(event) }
        if anyHigh {
            ticker.start(every: configuration.windowSeconds) { [weak self] in self?.tick() }
        } else {
            ticker.stop()
        }
    }

    deinit { ticker.stop() }
}

/// The one place the counts go: the unified log, at notice, which is kept on disk. Every message is a
/// literal; the numbers are marked public and are the only values in it.
///
/// Read them back, for any app that uses AgentsMate (use the full path: zsh has its own `log`):
///
///     /usr/bin/log show --last 1d --style compact --predicate 'subsystem == "systems.focused.agentsmate" AND category == "publish-rate"'
struct PublishRateLogSink: PublishRateSink {
    private static let logger = Logger(subsystem: "systems.focused.agentsmate", category: "publish-rate")

    func record(_ event: PublishRateEvent) {
        let log = Self.logger
        switch (event.kind, event.source) {
        case (.started, .store):
            log.notice("store publish rate high: windowSeconds=\(event.windowSeconds, privacy: .public) threshold=\(event.threshold, privacy: .public) lastWindow=\(event.lastWindow, privacy: .public) peakWindow=\(event.peakWindow, privacy: .public) windowsHigh=\(event.windowsHigh, privacy: .public)")
        case (.started, .headerEdge):
            log.notice("header edge publish rate high: windowSeconds=\(event.windowSeconds, privacy: .public) threshold=\(event.threshold, privacy: .public) lastWindow=\(event.lastWindow, privacy: .public) peakWindow=\(event.peakWindow, privacy: .public) windowsHigh=\(event.windowsHigh, privacy: .public)")
        case (.ended, .store):
            log.notice("store publish rate back to normal: windowSeconds=\(event.windowSeconds, privacy: .public) highSeconds=\(event.highSeconds, privacy: .public) peakWindow=\(event.peakWindow, privacy: .public) publishes=\(event.publishes, privacy: .public)")
        case (.ended, .headerEdge):
            log.notice("header edge publish rate back to normal: windowSeconds=\(event.windowSeconds, privacy: .public) highSeconds=\(event.highSeconds, privacy: .public) peakWindow=\(event.peakWindow, privacy: .public) publishes=\(event.publishes, privacy: .public)")
        }
    }
}
