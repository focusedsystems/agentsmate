import AppKit
import SwiftTerm

/// Keeps a terminal's history capacity near what it holds, so a lane that
/// is allowed a long scrollback does not pay for all of it up front.
///
/// SwiftTerm 1.11 gives every history line the full width of the screen and,
/// on any resize, allocates a blank line for every unused slot up to the
/// capacity. A lane set to 50,000 lines at 350 columns held about 490 MB
/// after its first layout, however little it had printed, and every width
/// change walked all of it. The configured limit is unchanged here: the
/// capacity SwiftTerm is told about follows the lines in use, and is raised
/// ahead of anything that can add lines, so history is never cut earlier
/// than the limit would cut it.
///
/// Lines enter history only by scrolling (a line feed, vertical tab, form
/// feed, index, next line, or a wrap), each caused by at least one byte of
/// output, and by a resize that narrows the screen and rewraps. Both are
/// bounded before they happen.
@MainActor
final class ScrollbackGovernor {
    /// Lines kept free above what is in use, once the output has been taken in.
    static let headroom = 512

    /// The most history the person's settings allow.
    private(set) var limit = 500
    /// The history capacity SwiftTerm has been told about.
    private(set) var capacity = 500
    /// The last count of lines in the normal buffer, the screen included.
    private var knownLines = 0
    private var adopted = false
    /// Off, the terminal keeps whatever capacity it was given, as SwiftTerm
    /// does on its own. Tests compare the two.
    var isEnabled = true

    /// The terminal starts with SwiftTerm's default capacity, which a resize
    /// fills in at once. A lane that has not started shows nothing, so it
    /// holds none until output arrives.
    func adopt(_ terminal: Terminal) {
        guard isEnabled, !adopted else { return }
        adopted = true
        apply(0, to: terminal)
    }

    /// Set the most history the lane may keep. Lines already held stay.
    func setLimit(_ lines: Int, on terminal: Terminal) {
        guard isEnabled else { terminal.changeHistorySize(lines); return }
        adopted = true
        limit = max(lines, 0)
        apply(min(limit, history(of: terminal) + Self.headroom), to: terminal)
    }

    /// Make room for `bytes` of output, each of which adds at most one line.
    func willFeed(bytes: Int, to terminal: Terminal) {
        guard isEnabled else { return }
        let wanted = min(limit, history(of: terminal) + bytes + Self.headroom)
        if wanted > capacity { apply(min(limit, wanted + Self.headroom), to: terminal) }
    }

    func didFeed(to terminal: Terminal) { if isEnabled { settle(terminal) } }

    /// Make room for the lines a narrower screen rewraps into. `from` and
    /// `to` are the view's old and new sizes; with no usable old size the
    /// whole limit is made available.
    func willResize(from old: CGSize, to new: CGSize, terminal: Terminal) {
        guard isEnabled else { return }
        let cols = terminal.cols
        guard old.width > 0, old.height > 0, new.width > 0, new.height > 0, cols > 0 else {
            apply(limit, to: terminal)
            return
        }
        // The new width in columns is at least this: a column is never wider
        // than the old width over the old column count, and the reserved
        // scroller strip is far narrower than 40 points.
        let fewest = Int(((new.width - 40) * CGFloat(cols) / old.width).rounded(.down)) - 1
        let rewrap = fewest >= cols ? 1 : Int((Double(cols) / Double(max(fewest - 1, 1))).rounded(.up))
        let rows = Int((Double(terminal.rows) * max(1, Double(new.height / old.height))).rounded(.up)) + 4
        prepareToRewrap(by: rewrap, rows: rows, terminal: terminal)
    }

    /// Make room before the text size changes. The new width is not known
    /// yet, so the size ratio stands in for it, with room to spare; a
    /// different typeface gets the whole limit.
    func willChangeFont(from old: NSFont?, to new: NSFont, terminal: Terminal) {
        guard isEnabled else { return }
        guard let old, old.fontName == new.fontName, old.pointSize > 0 else {
            apply(limit, to: terminal)
            return
        }
        let ratio = Double(new.pointSize / old.pointSize)
        let rewrap = ratio <= 1 ? 1 : Int((ratio * 1.3).rounded(.up)) + 1
        prepareToRewrap(by: rewrap, rows: terminal.rows * 2 + 4, terminal: terminal)
    }

    func didResize(_ terminal: Terminal) { if isEnabled { settle(terminal) } }

    // MARK: Capacity

    private func prepareToRewrap(by factor: Int, rows: Int, terminal: Terminal) {
        let used = lines(of: terminal)
        let (product, overflow) = used.multipliedReportingOverflow(by: max(factor, 1))
        let worst = overflow ? Int.max / 2 : product + rows
        let wanted = min(limit, max(worst - terminal.rows, 0) + Self.headroom)
        if wanted > capacity { apply(wanted, to: terminal) }
    }

    /// Give back capacity once the lines it was for are in.
    private func settle(_ terminal: Terminal) {
        let wanted = min(limit, history(of: terminal) + Self.headroom)
        if capacity > wanted + 2 * Self.headroom { apply(wanted, to: terminal) }
    }

    private func apply(_ lines: Int, to terminal: Terminal) {
        guard lines != capacity else { return }
        terminal.changeHistorySize(lines)
        capacity = lines
    }

    // MARK: Counting

    private func history(of terminal: Terminal) -> Int { max(lines(of: terminal) - terminal.rows, 0) }

    /// Lines in the normal buffer, the screen included, found without a
    /// SwiftTerm internal: `getScrollInvariantLine` answers nil past the end.
    /// While the alternate screen is up, the normal buffer is not being added to.
    func lines(of terminal: Terminal) -> Int {
        if terminal.isCurrentBufferAlternate { return max(knownLines, terminal.rows) }
        // A buffer that has cut its oldest lines is full: its count is its capacity.
        guard terminal.getScrollInvariantLine(row: 0) != nil else {
            knownLines = terminal.rows + capacity
            return knownLines
        }
        var low = 0
        var step = 1
        while terminal.getScrollInvariantLine(row: low + step) != nil {
            low += step
            step *= 2
        }
        var high = low + step
        while high - low > 1 {
            let middle = (low + high) / 2
            if terminal.getScrollInvariantLine(row: middle) != nil { low = middle } else { high = middle }
        }
        knownLines = low + 1
        return knownLines
    }
}
