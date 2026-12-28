import XCTest
@testable import AgentsMate

@MainActor
final class FirstPromptTests: XCTestCase {
    /// An agent's input line, played step by step.
    private final class Agent {
        var line: AgentPromptLine.Reading? = nil
        var open = true, holds = false, pasted = 0, returns = 0
        var takesPaste = true, takesReturn = true

        @MainActor func typing() -> FirstPromptTyping {
            FirstPromptTyping(input: { self.line }, holdsPrompt: { self.holds }, isOpen: { self.open }, paste: {
                self.pasted += 1
                self.line = .unknown
                if self.takesPaste { self.holds = true }
            }, pressReturn: {
                self.returns += 1
                if self.takesReturn { self.line = .empty }
            }, step: .milliseconds(5), settle: .milliseconds(20), react: .milliseconds(200))
        }
    }

    func testTypesOnceAtAnEmptyPromptThenPressesReturn() async {
        let agent = Agent()
        Task { try? await Task.sleep(for: .milliseconds(40)); agent.line = .empty }
        let outcome = await agent.typing().run(timeout: .seconds(5))
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual([agent.pasted, agent.returns], [1, 1])
    }

    func testAQuestionAtTheStartIsNeverAnswered() async {
        for line in [AgentPromptLine.Reading.typed, .unknown, nil] {
            let agent = Agent()
            agent.line = line
            let outcome = await agent.typing().run(timeout: .milliseconds(120))
            XCTAssertEqual(outcome, .notReady)
            XCTAssertEqual([agent.pasted, agent.returns], [0, 0])
        }
    }

    func testNoReturnWhenSomethingElseShowsAfterThePaste() async {
        let agent = Agent()
        agent.line = .empty
        agent.takesPaste = false
        let outcome = await agent.typing().run(timeout: .seconds(5))
        XCTAssertEqual(outcome, .notSubmitted)
        XCTAssertEqual([agent.pasted, agent.returns], [1, 0])
    }

    func testAPromptLeftInTheBoxIsNotCalledSent() async {
        let agent = Agent()
        agent.line = .empty
        agent.takesReturn = false
        let outcome = await agent.typing().run(timeout: .seconds(5))
        XCTAssertEqual(outcome, .notSubmitted)
        XCTAssertEqual([agent.pasted, agent.returns], [1, 1])
    }

    func testAClosedLaneEndsTheWait() async {
        let agent = Agent()
        agent.open = false
        let outcome = await agent.typing().run(timeout: .seconds(5))
        XCTAssertEqual(outcome, .ended)
    }

    func testOnlyAnAgentsOwnPromptCountsAsEmpty() {
        func cells(_ text: String, dim: String = "") -> [AgentPromptLine.Cell] {
            text.map { .init($0) } + dim.map { .init($0, dim: true) } + [.init(" ")]
        }
        func read(_ above: String, _ row: [AgentPromptLine.Cell], _ below: String) -> AgentPromptLine.Reading {
            AgentPromptLine.readAgent(above: cells(above), row: row, below: cells(below), cursorColumn: 2)
        }
        XCTAssertEqual(read("─────", cells("❯ ", dim: "Try something"), "─────"), .empty)
        XCTAssertEqual(read("", cells("› ", dim: "Ask for anything"), ""), .empty)
        XCTAssertEqual(read("", cells("❯ "), ""), .unknown, "a shell prompt")
        XCTAssertEqual(read("", cells("› "), ""), .unknown, "a shell prompt with Codex's marker")
        XCTAssertEqual(read("─────", cells("❯ "), ""), .unknown, "a shell prompt under a rule")
        XCTAssertEqual(read("─────", cells("❯ hello"), "─────"), .typed)
        XCTAssertEqual(read("", cells("› 1. Yes, continue"), "  2. No, quit"), .typed, "a question's first answer")
    }

    func testOnlyThePromptItselfAtTheCursorCounts() {
        func holds(_ prompt: String, _ rows: String...) -> Bool {
            AgentPromptLine.holds(prompt, rows: rows.map { $0.map { .init($0) } })
        }
        let prompt = "Review the draft of the post.\nSay what to change first."
        XCTAssertTrue(holds(prompt, "─────", "❯ Review the draft of the post.", "  Say what to cha", "  nge first."))
        XCTAssertTrue(holds(prompt, "─────", "❯ [Pasted text #1 +1 lines]"))
        XCTAssertTrue(holds(prompt, "", "› [Pasted Content 1204 chars]"))
        XCTAssertFalse(holds(prompt, "Do you trust this folder?", "❯ 1. Yes, continue"))
        XCTAssertFalse(holds(prompt, "❯ Review the draft of the post."), "only part of it")
        XCTAssertFalse(holds(prompt, "❯ "))
        XCTAssertTrue(holds("Go", "❯ Go"))
        XCTAssertFalse(holds("Go", "❯ 1. Go"))
        XCTAssertFalse(holds("Go", "Ready to Go"))
    }

    func testASessionOnAnotherMacIsNamedByTheTime() {
        XCTAssertEqual(AgentLaneStore.firstPromptVariant(at: Date(timeIntervalSince1970: 1_800_000_000), in: .gmt), "0115-080000")
    }

    private func store(_ backends: [any LaneBackend]) -> AgentLaneStore {
        let suite = "first-prompt-" + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: backends,
                              statusFeed: nil, defaults: UserDefaults(suiteName: suite)!)
    }

    func testAShellOrAnEmptyPromptStartsNothing() async {
        let store = store([CommandLaneBackend.shell])
        let folder = FileManager.default.temporaryDirectory
        do {
            try await store.openNewLane(in: folder, firstPrompt: "Go", backendID: CommandLaneBackend.shell.id, followsAgentChoice: false)
            XCTFail("a shell took a prompt")
        } catch { XCTAssertEqual(error, .takesNoPrompt(backend: CommandLaneBackend.shell.displayName)) }
        do {
            try await store.openNewLane(in: folder, firstPrompt: " \n", followsAgentChoice: false)
            XCTFail("an empty prompt started a lane")
        } catch { XCTAssertEqual(error, .emptyPrompt) }
        XCTAssertTrue(store.lanes.isEmpty)
    }

    /// The real agent named by `AGENTSMATE_LIVE_PROMPT_COMMAND`, in the folder `AGENTSMATE_LIVE_PROMPT_FOLDER`. It
    /// starts a session that uses the person's account, so it runs only when both are set.
    func testARealAgentTakesItsFirstPrompt() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let command = environment["AGENTSMATE_LIVE_PROMPT_COMMAND"], let folder = environment["AGENTSMATE_LIVE_PROMPT_FOLDER"] else {
            throw XCTSkip("names no real agent to start")
        }
        let agent = environment["AGENTSMATE_LIVE_PROMPT_AGENT"] ?? "claude"
        let store = store([CommandLaneBackend(id: agent, displayName: agent, command: command, statusAgent: agent)])
        let seconds = environment["AGENTSMATE_LIVE_PROMPT_TIMEOUT"].flatMap(Int.init) ?? 60
        let session: AgentLaneSession
        do {
            session = try await store.openNewLane(in: URL(fileURLWithPath: folder), firstPrompt: """
                This is a test of how you were started.
                Reply with the one word started, then stop.
                """, backendID: agent, followsAgentChoice: false, timeout: .seconds(seconds))
        } catch {
            print("LIVE outcome: \(error)")
            error.lane.flatMap { store.sessions[$0] }?.detach()
            throw error
        }
        print("LIVE outcome: sent")
        try await Task.sleep(for: .seconds(8))
        session.detach()
    }
}
