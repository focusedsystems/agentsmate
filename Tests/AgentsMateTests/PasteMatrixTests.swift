import XCTest
import AppKit
@testable import AgentsMate

/// Every setup against every kind of clipboard and every way in, with the
/// exact bytes, uploads and messages.
@MainActor
final class PasteMatrixTests: XCTestCase {
    override func setUpWithError() throws { try requirePasteboardServer() }

    enum Content: CaseIterable { case empty, text, image, imageFile, otherFile }
    enum Entry: CaseIterable { case commandV, editPaste, ctrlV }

    private var cleanup: [Homes] = []

    private func run(_ mode: PasteMode, _ target: PasteTarget, _ content: Content, _ entry: Entry) async throws -> (sent: [String], calls: [String], notice: String?, intercepted: Bool) {
        let h = try Homes()
        cleanup.append(h)
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let board = NSPasteboard(name: NSPasteboard.Name("agentsmate.test." + UUID().uuidString))
        board.clearContents()
        view.pasteboard = board
        nonisolated(unsafe) var sent: [String] = []
        view.sink = { sent.append(String(decoding: $0, as: UTF8.self)) }
        view.identityProvider = { _ in .init(pid: 100, generation: 1) }
        view.foregroundProvider = { _ in .init(group: 200, leader: 200, leaderStart: 5) }
        view.samePath = h.paster()
        view.pasteConfiguration = PasteConfiguration(mode: mode, target: target, generation: 1)
        switch content {
        case .empty: break
        case .text: board.setString("hello", forType: .string)
        case .image: board.setData(testPNG(), forType: .png)
        case .imageFile:
            let url = h.root.appendingPathComponent("shot.png")
            try testPNG().write(to: url)
            board.writeObjects([url as NSURL])
        case .otherFile:
            let url = h.root.appendingPathComponent("notes.txt")
            try "x".write(to: url, atomically: true, encoding: .utf8)
            board.writeObjects([url as NSURL])
        }
        var intercepted = true
        switch entry {
        case .commandV, .editPaste: view.paste(self)
        case .ctrlV: intercepted = view.pasteImageIfNeeded(keystroke: true)
        }
        for _ in 0..<3000 where view.pasteBusy || !view.pasteQueue.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        return (sent, h.calls, view.noticeText, intercepted)
    }

    override func tearDown() async throws { for h in cleanup { h.cleanup() } }

    private let uuidPath = #"agentsmate-paste/[0-9a-f-]{36}\.png' $"#

    func testTheWholeTable() async throws {
        let setups: [(PasteMode, PasteTarget)] = [
            (.legacy, .uncertain), (.broken, .thisMac), (.broken, .uncertain),
            (.client, .thisMac), (.client, .registryMac("other-mac")), (.client, .uncertain),
            (.hub, .thisMac), (.hub, .registryMac("other-mac")), (.hub, .uncertain),
        ]
        for (mode, target) in setups {
            for content in Content.allCases {
                for entry in Entry.allCases {
                    let r = try await run(mode, target, content, entry)
                    let name = "\(mode) \(target) \(content) \(entry)"
                    let imageLike = content == .image || content == .imageFile
                    let registry: Bool = { if case .registryMac = target { return true } else { return false } }()
                    let copies = registry && (mode == .client || mode == .hub)

                    // Only the configured Mac is ever contacted: for an image, or an image file on a lane set for it.
                    if copies && imageLike && !(content == .imageFile && entry == .ctrlV) {
                        XCTAssertTrue(r.calls.allSatisfy { $0.hasPrefix("other-mac\t") } && !r.calls.isEmpty, name)
                    } else {
                        XCTAssertEqual(r.calls, [], name)
                    }

                    // Ctrl+V (0x16) goes only where it reads this Mac's own clipboard: a local program, or no registry.
                    let sendsCtrlV = r.sent.contains("\u{16}")
                    let ctrlVAllowed = content == .image && entry != .ctrlV && (mode == .legacy || (target == .thisMac && (mode == .hub || mode == .broken)))
                    XCTAssertEqual(sendsCtrlV, ctrlVAllowed, name)

                    if entry == .ctrlV {
                        // A real keypress passes through untouched unless the clipboard holds an actual image.
                        if content != .image {
                            XCTAssertFalse(r.intercepted, name)
                            XCTAssertEqual(r.sent, [], name)
                            XCTAssertNil(r.notice, name)
                        } else {
                            let expect: Bool = { if mode == .legacy { return false }; if case .thisMac = target { return false }; return true }()
                            XCTAssertEqual(r.intercepted, expect, name)
                            if expect && registry { XCTAssertNotNil(r.sent.joined().range(of: uuidPath, options: .regularExpression), name) }
                            else { XCTAssertEqual(r.sent, [], name) }
                            if expect && !registry { XCTAssertNotNil(r.notice, name) }
                        }
                        continue
                    }
                    switch content {
                    case .empty:
                        XCTAssertEqual(r.sent, [], name)
                    case .text:
                        XCTAssertEqual(r.sent, ["hello"], name)
                        XCTAssertNil(r.notice, name)
                    case .otherFile:
                        XCTAssertEqual(r.sent.count, 1, name)
                        XCTAssertTrue(r.sent.first?.hasSuffix("notes.txt' ") == true, "the local path, as on main: " + name)
                        XCTAssertNil(r.notice, name)
                    case .imageFile:
                        if copies {
                            XCTAssertNotNil(r.sent.joined().range(of: uuidPath, options: .regularExpression), name)
                            XCTAssertFalse(r.sent.joined().contains("shot"), name)
                        } else {
                            XCTAssertEqual(r.sent.count, 1, name)
                            XCTAssertTrue(r.sent.first?.hasSuffix("/shot.png' ") == true, "its own original path: " + name)
                        }
                    case .image:
                        switch (mode, target) {
                        case (.legacy, _), (.broken, .thisMac), (.hub, .thisMac):
                            XCTAssertEqual(r.sent, ["\u{16}"], name)
                        case (.client, .thisMac), (_, .registryMac):
                            XCTAssertEqual(r.sent.count, 1, name)
                            XCTAssertNotNil(r.sent.joined().range(of: uuidPath, options: .regularExpression), name)
                        default:
                            XCTAssertEqual(r.sent, [], name)
                            XCTAssertNotNil(r.notice, name)
                        }
                    }
                }
            }
        }
    }
}
