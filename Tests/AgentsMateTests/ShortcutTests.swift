import XCTest
@testable import AgentsMate

final class ShortcutBindingTests: XCTestCase {
    private func key(_ chars: String, code: UInt16 = 0, flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    func testDefaultsAndOverrides() {
        var bindings = LaneShortcutBindings()
        XCTAssertEqual(bindings.terminalShortcut(for: key("k", code: 40, flags: .command)), .clear)
        XCTAssertEqual(bindings.terminalShortcut(for: key("}", code: 30, flags: [.command, .shift])), .next)
        XCTAssertEqual(bindings.terminalShortcut(for: key("3", code: 20, flags: .command)), .select(2))
        bindings.set(LaneKeyBinding("l", command: true), for: .clear)
        XCTAssertNil(bindings.terminalShortcut(for: key("k", code: 40, flags: .command)))
        XCTAssertEqual(bindings.terminalShortcut(for: key("l", code: 37, flags: .command)), .clear)
        XCTAssertEqual(bindings.conflict(for: LaneKeyBinding("t", command: true), excluding: .clear), .newLane)
        bindings.set(nil, for: .split)
        XCTAssertNil(bindings.binding(for: .split))
        bindings.set(LaneShortcutBindings.defaults[.clear], for: .clear)
        XCTAssertNil(bindings.overrides[.clear], "setting a default back removes the override")
    }

    func testDefaultsDoNotCollide() {
        let defaults = Array(LaneShortcutBindings.defaults.values)
        XCTAssertEqual(Set(defaults).count, defaults.count, "two actions share a default")
        let message = LaneShortcutBindings.defaults[.messageAgent]
        XCTAssertEqual(message, LaneKeyBinding("k", command: true, option: true))
        XCTAssertEqual(message?.display, "⌥⌘K")
        let press = key("k", code: 40, flags: [.command, .option])
        XCTAssertTrue(message?.matches(press) == true)
        XCTAssertNil(LaneShortcutBindings().terminalShortcut(for: press), "⌥⌘K is not Clear; it reaches the menu")
    }

    func testPlainKeysAreNotShortcuts() {
        XCTAssertNil(LaneKeyBinding(event: key("a", code: 0, flags: [])))
        XCTAssertNil(LaneKeyBinding(event: key("A", code: 0, flags: .shift)))
        XCTAssertEqual(LaneKeyBinding(event: key("\u{1b}[D", code: 123, flags: [.command, .option]))?.key, "left")
    }

    func testRoundTripAndDisplay() throws {
        var bindings = LaneShortcutBindings()
        bindings.set(LaneKeyBinding("return", command: true, shift: true), for: .goToLane)
        bindings.set(nil, for: .split)
        let decoded = try JSONDecoder().decode(LaneShortcutBindings.self, from: JSONEncoder().encode(bindings))
        XCTAssertEqual(decoded, bindings)
        XCTAssertEqual(LaneKeyBinding("return", command: true, shift: true).display, "⇧⌘↩")
    }
}

final class UsageResetTests: XCTestCase {
    func testDeltaWording() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(AgentUsageMeter.delta(from: now, to: now.addingTimeInterval(2 * 86_400 + 5 * 3600 + 120)), "2 days, 5 hours")
        XCTAssertEqual(AgentUsageMeter.delta(from: now, to: now.addingTimeInterval(3 * 3600 + 20 * 60)), "3 hours, 20 minutes")
        XCTAssertEqual(AgentUsageMeter.delta(from: now, to: now.addingTimeInterval(30)), "under a minute")
        XCTAssertTrue(AgentUsageMeter.resetLine(now.addingTimeInterval(86_400), now: now).hasSuffix("in 1 day"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let morning = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: now)!
        let today = morning.addingTimeInterval(3 * 3600)
        let later = morning.addingTimeInterval(2 * 86_400)
        XCTAssertEqual(AgentUsageMeter.shortReset(today, now: morning, calendar: calendar),
                       today.formatted(.dateTime.hour().minute()))
        XCTAssertEqual(AgentUsageMeter.shortReset(later, now: morning, calendar: calendar),
                       later.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
    }

    /// The day after a weekly window rolls over, the next reset falls on
    /// yesterday's weekday: the date says it is still to come.
    func testAResetNearlyAWeekOutShowsItsDate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 11))!
        let date = Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute()
        let weekday = Date.FormatStyle.dateTime.weekday(.abbreviated).hour().minute()
        for (day, style) in [(4, weekday), (5, date), (6, date)] {
            let reset = calendar.date(from: DateComponents(year: 2027, month: 1, day: day, hour: 18, minute: 50))!
            let label = AgentUsageMeter.shortReset(reset, now: now, calendar: calendar)
            XCTAssertEqual(label, reset.formatted(style))
            XCTAssertTrue(AgentUsageMeter.resetLine(reset, now: now, calendar: calendar).hasPrefix("Resets \(label) · in "))
        }
    }
}

@MainActor
final class DuplicateVariantTests: XCTestCase {
    func testDuplicateOfPersistentLaneGetsItsOwnSession() {
        let wrapper = CommandLaneBackend.tmuxLane(id: "w", displayName: "W", command: "lane-wrapper", statusAgent: "claude",
                                                   variantFlag: "-n", variantStatusName: { lane in lane.variant.map { "area-\($0)" } })
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil),
                                   backends: [wrapper], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-var-\(UUID().uuidString)")!)
        store.variantNumberSource = countingVariants()
        store.sync(lanes: [AgentLane(id: "a", title: "Area", directory: URL(fileURLWithPath: "/w/area"), backendID: "w")])
        let copy = store.duplicate("a", focus: false)!
        XCTAssertEqual(copy.lane.variant, "1000002")
        XCTAssertEqual(wrapper.launch(for: copy.lane, shell: "/bin/zsh").arguments.last, "lane-wrapper -n '1000002' '/w/area'")
        XCTAssertEqual(wrapper.statusMatch(for: copy.lane), .lane("area-1000002"))
        XCTAssertEqual(store.duplicate("a", focus: false)?.lane.variant, "1000003")
        store.detachAll()
    }

    func testDuplicateOfABackgroundLaneStartsANewLaneTheWayANewLaneDoes() throws {
        let wrapper = CommandLaneBackend.tmuxLane(id: "w", displayName: "W", command: "lane-wrapper", statusAgent: "claude",
                                                   variantFlag: "-n",
                                                   tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
        let background = ClaudeBackgroundLaneBackend(id: "bg")
        let defaults = UserDefaults(suiteName: "agentsmate-var-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil),
                                   backends: [wrapper, background], statusFeed: nil, defaults: defaults)
        defaults.set("w", forKey: store.keys.newLaneBackend)
        store.variantNumberSource = countingVariants()
        var source = AgentLane(id: "a", title: "Thimble", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg",
                               section: "Areas", icon: .symbol("paintbrush"))
        source.sessionName = "thimble"
        source.agentSessionID = "7c4cc4bb"
        store.sync(lanes: [source])
        let copy = try XCTUnwrap(store.duplicate("a", focus: false))
        XCTAssertEqual(copy.title, "Thimble 2")
        XCTAssertEqual(copy.lane.backendID, "w", "the app's new-lane start command, not the background backend")
        XCTAssertEqual(copy.lane.icon, .symbol("paintbrush"))
        XCTAssertEqual(store.layout.section(of: copy.lane), "Areas")
        XCTAssertNil(copy.lane.sessionName)
        XCTAssertNil(copy.lane.agentSessionID)
        let line = wrapper.launch(for: copy.lane, shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertEqual(line, "lane-wrapper -n '1000002' '/w/thimble'", "a new session of its own, never an attach of the source's session or the plain name")
        store.detachAll()
    }

    func testABackgroundDuplicateOnTheBackgroundBackendNamesItsOwnSession() {
        let background = ClaudeBackgroundLaneBackend(id: "bg")
        let defaults = UserDefaults(suiteName: "agentsmate-var-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil),
                                   backends: [background], statusFeed: nil, defaults: defaults)
        defaults.set("bg", forKey: store.keys.newLaneBackend)
        var source = AgentLane(id: "a", title: "Thimble", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg")
        source.agentSessionID = "7c4cc4bb"
        store.sync(lanes: [source])
        let copy = store.duplicate("a", focus: false)!
        XCTAssertEqual(copy.lane.backendID, "bg")
        XCTAssertEqual(copy.lane.sessionName, "Thimble 2")
        XCTAssertTrue(copy.lane.startsNewSession)
        XCTAssertNil(copy.lane.agentSessionID)
        XCTAssertFalse(background.launch(for: copy.lane, shell: "/bin/zsh").arguments.last?.contains("7c4cc4bb") == true)
        store.detachAll()
    }
}
