import SwiftUI
import XCTest
@testable import AgentsMateStatus
@testable import AgentsMateApp

/// Renders the board with made-up sessions, so a change to a card can be
/// looked at without a real session list. Set `AGENTSMATE_BOARD_IMAGES` to a
/// folder to keep the images; without it they go to a temporary folder.
@MainActor
final class BoardRenderTests: XCTestCase {
    private let now = Date()

    private func card(_ title: String, column: AgentBoard.Column, state: DisplayedExport.State, agent: String,
                      backend: String = "tmux", section: String, summary: String? = nil, reply: String? = nil,
                      ago: TimeInterval?, attached: Bool = false) -> AgentBoard.Card {
        AgentBoard.Card(id: title, title: title, sessionTitle: nil, summary: summary, column: column, state: state,
                        app: "example.board", section: section, host: "Hub", seenOn: "Hub", folder: "/work/" + title.lowercased(),
                        agent: agent, backend: backend, laneID: title, sessionID: nil, conversationID: nil,
                        sessionName: nil, updatedAt: nil, lastActiveAt: ago.map { now.addingTimeInterval(-$0) },
                        lastReply: reply, attached: attached)
    }

    private var fixture: [AgentBoard.Card] {
        [
            card("Invoices", column: .needsYou, state: .needsYou, agent: "claude", section: "Billing",
                 summary: "Invoice export: CSV writer done, waiting on which currency to use", ago: 120, attached: true),
            card("Search", column: .working, state: .working, agent: "codex", section: "Web",
                 reply: "Added the index builder and started the first full run", ago: 20, attached: true),
            card("Onboarding", column: .working, state: .working, agent: "claude", section: "Web",
                 summary: "Signup flow: form validation in, email step next", ago: 45, attached: true),
            card("Reports", column: .idleOrDone, state: .idle, agent: "claude", section: "Billing",
                 summary: "Monthly report: PDF layout finished, ready to review", ago: 4 * 3600, attached: true),
            card("Importer", column: .idleOrDone, state: .active, agent: "codex", section: "Data",
                 reply: "Fixed the date parsing in the importer and added tests for leap days", ago: 26 * 60),
            card("Docs", column: .idleOrDone, state: .idle, agent: "codex", section: "Web",
                 reply: "Rewrote the setup guide; the screenshots still need retaking", ago: 9 * 3600),
            card("Mailer", column: .notRunning, state: .notAttached, agent: "codex", section: "Billing",
                 reply: "Queue retries now back off; deploy is the next step", ago: 3 * 86400),
            card("Cleanup", column: .notRunning, state: .stopped, agent: "claude", backend: "claude-bg", section: "Data",
                 summary: "Old exports: deletion script written, not run", ago: 5 * 86400),
            card("Scratch", column: .notRunning, state: .notAttached, agent: "claude", section: "Data", ago: nil),
        ]
    }

    private func board(_ cards: [AgentBoard.Card]) -> some View {
        var selection: AgentBoard.Card.ID? = nil
        return HStack(alignment: .top, spacing: 12) {
            ForEach(AgentBoard.columns(cards), id: \.column) { column in
                ColumnView(column: column.column, cards: column.cards,
                           selection: Binding(get: { selection }, set: { selection = $0 }),
                           isLocal: { _ in true }, open: { _ in }, scrolls: false) { _ in EmptyView() }
            }
        }
        .padding(12)
        .frame(width: 1240, height: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    func testRendersTheBoardLightAndDark() throws {
        let folder = ProcessInfo.processInfo.environment["AGENTSMATE_BOARD_IMAGES"]
            ?? NSTemporaryDirectory() + "agentsmate-board"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for scheme in [ColorScheme.light, .dark] {
            let view = board(fixture)
                .environment(\.colorScheme, scheme)
                .preferredColorScheme(scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.nsImage)
            let tiff = try XCTUnwrap(image.tiffRepresentation)
            let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: folder + "/board-\(scheme == .dark ? "dark" : "light").png"))
        }
    }

    func testRendersMessageAll() throws {
        let folder = ProcessInfo.processInfo.environment["AGENTSMATE_BOARD_IMAGES"]
            ?? NSTemporaryDirectory() + "agentsmate-board"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let titles = ["Invoices", "Search", "Onboarding", "Reports", "Importer"]
        let notice = SessionNotice(text: "I only have 20% of my usage left. Ramp down what you are doing.", asksForReport: true,
                                   targets: titles.map { .init(card: $0, title: $0, agent: "claude", conversationID: $0) })
        let standings: [NoticeBoard.Standing] = [
            .reported("the currency column, then one test"), .windingDown, .atNextStep, .reported(nil), .whenNextUsed]
        var rows = zip(notice.targets, standings).map { NoticeBoard.Row(target: $0, host: "Hub", standing: $1) }
        rows[3].decision = .park
        let section = NoticeSection(board: NoticeBoard(notice: notice, rows: rows, copies: [:]), end: {}, open: { _ in }, decide: { _, _ in })
        let note = AudienceNote(targets: notice.targets.enumerated().map {
            .init(card: fixture[$0.offset].id, title: $0.element.title, agent: "claude", conversationID: $0.element.title)
        }, unknown: [fixture[5]], cards: fixture)
        for scheme in [ColorScheme.light, .dark] {
            let view = VStack(alignment: .leading, spacing: 20) { section; note.padding(16) }
                .frame(width: 1100).background(Color(nsColor: .controlBackgroundColor)).environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let tiff = try XCTUnwrap(try XCTUnwrap(renderer.nsImage).tiffRepresentation)
            let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: folder + "/message-all-\(scheme == .dark ? "dark" : "light").png"))
        }
        // The sheet has native controls, which only a hosting view draws.
        let host = NSHostingView(rootView: MessageAllSheet(model: BoardModel()).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: folder + "/message-all-sheet.png"))
    }
}
