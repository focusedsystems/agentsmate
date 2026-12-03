import Foundation
import SwiftTerm

/// The line an agent prints when its session has ended while the terminal
/// around it is still running:
///
///     Resume this session with: claude --resume 0123abcd-...
///     Session 7bd28ac9 has exited.
///
/// Nothing runs the terminal's process again, so the pane is dead and no
/// ended-terminal bar shows. The screen is read, as ``CodexLockScreen`` reads
/// Codex's lock screen, and nothing is typed or run: it only lets the row
/// offer Reattach and Resume, which the person chooses.
///
/// The line must be the last one on screen. A transcript that merely quotes it
/// is followed by the agent's composer, so it does not count.
enum AgentExitScreen {
    static func isShowing(onScreen terminal: Terminal) -> Bool {
        isShowing(inRows: HeadlessAgentRename.rows(of: terminal))
    }

    static func isShowing(inRows rows: [String]) -> Bool {
        guard let last = rows.map(trimmed).last(where: { !$0.isEmpty }) else { return false }
        guard let regex = try? NSRegularExpression(pattern: #"^session [0-9A-Za-z-]{1,64} has exited\.?$"#, options: .caseInsensitive) else {
            return false
        }
        return regex.firstMatch(in: last, range: NSRange(last.startIndex..., in: last)) != nil
    }

    /// A row without its padding, box drawing and spacing marks, so a framed
    /// line reads the same as a bare one.
    private static func trimmed(_ row: String) -> String {
        let marks = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{2502}\u{2503}"))
        return row.trimmingCharacters(in: marks)
    }
}
