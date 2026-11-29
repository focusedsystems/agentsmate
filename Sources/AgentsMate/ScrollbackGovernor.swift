import AppKit
import SwiftTerm

/// Keeps a terminal from holding memory for history it has not used.
///
/// SwiftTerm 1.11 gives every history line the full width of the screen and,
/// on any resize, allocates a blank line for every unused slot up to the
/// history capacity. A lane set to 50,000 lines at 350 columns held about
/// 490 MB after its first layout, however little it had printed, and every
/// width change walked all of it.
///
/// The configured limit is the capacity SwiftTerm is given whenever output
/// arrives, so what the terminal keeps is exactly what it would keep on its
/// own, and output costs nothing extra: empty slots are only pointers until
/// a resize fills them. Around each resize this class makes the capacity
/// just large enough for the lines the resize can leave (a narrower width or
/// a larger text size rewraps lines into more of them), lets SwiftTerm
/// resize, hands back the blank lines it made, and restores the limit.
/// Resizes that do not pass through here (a program asking for 132 columns,
/// a call to `resize` on the view) still find the whole limit available, and
/// cost what they always did.
///
/// A terminal that has once cut its oldest lines cannot be measured while the
/// normal screen is up, since SwiftTerm's own count of its first line is not
/// public. Its size is taken as the limit, which can only make a resize
/// reserve more room, never less; a lane that long has that much to hold.
@MainActor
final class ScrollbackGovernor {
    /// Lines kept free above what a resize needs, and above what is in use
    /// once it has finished.
    static let headroom = 512

    /// The most history the person's settings allow.
    private(set) var limit = 500
    /// The history capacity SwiftTerm has been told about.
    private(set) var capacity = 500
    /// How many times the capacity has been changed, which rebuilds SwiftTerm's line list.
    private(set) var rebuilds = 0
    /// How many times the capacity was set below the limit, which is the path that could cut history.
    private(set) var cuts = 0
    private var adopted = false
    /// Whether a resize is under way that `willResize` or `willChangeFont` made room for.
    private var cut = false
    /// Off, the terminal keeps whatever capacity it was given, as SwiftTerm
    /// does on its own. Tests compare the two.
    var isEnabled = true

    /// A terminal starts with SwiftTerm's default capacity, which a resize
    /// fills in at once. A lane that has not started shows nothing, so it
    /// holds no history until output arrives.
    func adopt(_ terminal: Terminal) {
        guard isEnabled, !adopted else { return }
        adopted = true
        apply(0, to: terminal)
    }

    /// Set the most history the lane may keep. Lines already held stay.
    func setLimit(_ lines: Int, on terminal: Terminal) {
        adopted = true
        limit = max(lines, 0)
        if isEnabled { apply(limit, to: terminal) } else { terminal.changeHistorySize(limit) }
    }

    /// Output is about to be parsed: the whole limit is available to it.
    func willFeed(to terminal: Terminal) {
        guard isEnabled, capacity != limit else { return }
        apply(limit, to: terminal)
    }

    /// Make room for the lines a different width can leave. `old` and `new`
    /// are the view's sizes; the new width in columns is found from them.
    func willResize(from old: CGSize, to new: CGSize, terminal: Terminal) {
        guard isEnabled else { return }
        let cols = terminal.cols
        guard old.width > 0, old.height > 0, new.width > 0, new.height > 0, cols > 0 else {
            prepareToRewrap(by: Self.unknownRewrap, rows: terminal.rows * 2, terminal: terminal)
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

    /// Make room before the text size or face changes. A column's width
    /// follows the width of a letter in the font, so the ratio of the two
    /// stands in for the new width, with room to spare.
    func willChangeFont(from old: NSFont?, to new: NSFont, terminal: Terminal) {
        guard isEnabled else { return }
        let before = old.map(Self.letterWidth) ?? 0
        let after = Self.letterWidth(new)
        guard before > 0, after > 0 else {
            prepareToRewrap(by: Self.unknownRewrap, rows: terminal.rows * 2, terminal: terminal)
            return
        }
        let ratio = Double(after / before)
        let rewrap = ratio <= 0.6 ? 1 : max(2, Int((ratio * 1.3).rounded(.up)) + 1)
        prepareToRewrap(by: rewrap, rows: terminal.rows * 2 + 4, terminal: terminal)
    }

    /// The most a screen's worth of lines is taken to grow when nothing says
    /// how the width changes.
    static let unknownRewrap = 16

    static func letterWidth(_ font: NSFont) -> CGFloat {
        ("W" as NSString).size(withAttributes: [.font: font]).width
    }

    /// The resize is done: free the blank lines it made, then restore the limit.
    ///
    /// The capacity cut for the resize may have reached the limit (a lane
    /// holding a lot of lines), and SwiftTerm fills every slot up to the
    /// capacity with a blank line on a resize, so the blank lines are handed
    /// back whatever the capacity was. `history + headroom` is never below the
    /// lines now held, so nothing is cut: SwiftTerm drops the oldest lines
    /// only when the capacity is below the count.
    ///
    /// With the alternate screen up the normal buffer would have to be counted
    /// from its text again, so the capacity cut for the resize is kept to the
    /// bound already worked out, and only the limit is restored.
    func didResize(_ terminal: Terminal) {
        guard isEnabled, cut else { return }
        cut = false
        if !terminal.isCurrentBufferAlternate {
            let needed = min(limit, history(of: terminal) + Self.headroom)
            if needed < capacity { apply(needed, to: terminal) }
        }
        apply(limit, to: terminal)
    }

    // MARK: Capacity

    /// Set the capacity to what `factor` times the lines in use needs, no more.
    private func prepareToRewrap(by factor: Int, rows: Int, terminal: Terminal) {
        cut = true
        let used = lines(of: terminal)
        let (product, overflow) = used.multipliedReportingOverflow(by: max(factor, 1))
        let worst = overflow ? Int.max / 2 : product + rows
        apply(min(limit, max(worst - terminal.rows, 0) + Self.headroom), to: terminal)
    }

    private func apply(_ lines: Int, to terminal: Terminal) {
        guard lines != capacity else { return }
        terminal.changeHistorySize(lines)
        capacity = lines
        rebuilds += 1
        if lines < limit { cuts += 1 }
    }

    // MARK: Counting

    private func history(of terminal: Terminal) -> Int { max(lines(of: terminal) - terminal.rows, 0) }

    /// Lines in the normal buffer, the screen included, found without a
    /// SwiftTerm internal. Normally `getScrollInvariantLine` answers nil past
    /// the end, which a binary search finds. While the alternate screen is up
    /// that call reaches the wrong buffer, so the normal one is read out as
    /// text, a line to a row; that costs a pass over its lines, which are few
    /// in the lanes that run a full-screen program.
    func lines(of terminal: Terminal) -> Int {
        if terminal.isCurrentBufferAlternate {
            let text = terminal.getBufferAsData(kind: .normal)
            return text.withUnsafeBytes { bytes in bytes.reduce(0) { $1 == 10 ? $0 + 1 : $0 } }
        }
        guard terminal.getScrollInvariantLine(row: 0) != nil else { return terminal.rows + limit }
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
        return low + 1
    }
}
