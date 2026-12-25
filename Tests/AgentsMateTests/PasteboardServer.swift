import AppKit
import XCTest

/// Skips a test on a Mac that has no pasteboard server, as one with nobody signed in at its desktop has none:
/// nothing can be put on a clipboard there.
func requirePasteboardServer() throws {
    let board = NSPasteboard(name: NSPasteboard.Name("agentsmate.test." + UUID().uuidString))
    defer { board.releaseGlobally() }
    board.clearContents()
    try XCTSkipUnless(board.setString("probe", forType: .string) && board.string(forType: .string) == "probe",
                      "this Mac has no pasteboard server")
}
