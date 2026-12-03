import Foundation
import SwiftTerm

/// Codex's lock screen, shown in place of a conversation that another
/// process has open:
///
///     This conversation is open in another app
///     Close it there and press R to continue here.
///     r retry   f fork   ←/esc command center   ^c/q exit   ^t transcript
///
/// The terminal's own screen is read, as ``BackgroundSessionRefusal`` reads
/// Claude's refusal, and nothing is typed or run. The three lines must be
/// the end of what is on screen: a transcript that merely quotes them is
/// followed by the composer and footer, and a line that starts with anything
/// else (a bullet, a quote mark) is not the heading.
enum CodexLockScreen {
    /// Whether the terminal's screen is the lock screen.
    static func isShowing(onScreen terminal: Terminal) -> Bool {
        isShowing(inRows: HeadlessAgentRename.rows(of: terminal))
    }

    /// How many of the last non-empty rows are looked at.
    private static let tailRows = 14

    /// The most characters, without spaces, a footer of unknown wording may have.
    private static let maxUnknownFooter = 160

    /// What Codex's composer shows. A quote of the lock text is followed by it.
    private static let composerMarks = ["›", "forshortcuts", "contextleft", "askcodex"]

    private static func isShortFooter(_ rest: String) -> Bool {
        rest.count <= maxUnknownFooter && !composerMarks.contains { rest.contains($0) }
    }

    /// Hints the footer line may carry after `r retry   f fork`.
    private static let footerHints = ["←/esccommandcenter", "esccommandcenter", "commandcenter",
                                      "^c/qexit", "^cexit", "^ttranscript", "qexit", "exit", "transcript"]

    static func isShowing(inRows rows: [String]) -> Bool {
        let cleaned = rows.map(squash).enumerated().filter { !$0.element.isEmpty }
        guard !cleaned.isEmpty else { return false }
        let tail = Array(cleaned.suffix(tailRows))
        let heading = "thisconversationisopeninanotherapp"
        let instruction = "closeitthereandpressrtocontinuehere."
        let keys = "rretryffork"
        for start in tail.indices {
            var rest = tail[start...].map(\.element).joined()
            // The heading starts this row, and may wrap onto the next ones.
            guard rest.hasPrefix(heading) else { continue }
            rest.removeFirst(heading.count)
            guard rest.hasPrefix(instruction) else { continue }
            rest.removeFirst(instruction.count)
            // A newer Codex may word or order the footer another way. What
            // follows the instruction is still only a short key hint line
            // naming Retry; a composer or more transcript is not.
            guard rest.hasPrefix(keys) else {
                if rest.contains("retry"), isShortFooter(rest) { return true }
                continue
            }
            rest.removeFirst(keys.count)
            var changed = true
            while changed, !rest.isEmpty {
                changed = false
                for hint in footerHints where rest.hasPrefix(hint) {
                    rest.removeFirst(hint.count)
                    changed = true
                    break
                }
            }
            if rest.isEmpty || isShortFooter(rest) { return true }
        }
        return false
    }

    /// A row lower-cased with whitespace, box drawing, the lock glyph and
    /// emoji selectors removed, so a wrapped line joins to its continuation.
    private static func squash(_ row: String) -> String {
        String(row.lowercased().unicodeScalars.filter { scalar in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return false }
            if (0x2500...0x257F).contains(scalar.value) { return false }
            return scalar.value != 0x1F512 && scalar.value != 0xFE0F
        })
    }
}
