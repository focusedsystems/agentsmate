import SwiftUI

/// How All Agents arranges its four columns.
enum AgentHomeArrangement: Equatable, Sendable {
    /// Four across, as on a wide window.
    case fourAcross
    /// Two rows of two: the first two columns on top, the other two below.
    case twoByTwo
}

/// The sizes All Agents lays its board out with, as pure functions, so the
/// view, its keys and the tests all use one rule.
enum AgentHomeBoardMetrics {
    static let gap: CGFloat = 12
    static let padding: CGFloat = 12
    /// The least a column is given when four sit across.
    static let wideColumnMinWidth: CGFloat = 200
    /// The least a column is given when two sit across.
    static let narrowColumnMinWidth: CGFloat = 180
    /// The least height of one column: its heading and one line under it.
    static let columnMinHeight: CGFloat = 88

    /// Four columns across with their gaps and the padding round them.
    static let fourAcrossMinWidth: CGFloat = 4 * wideColumnMinWidth + 3 * gap + 2 * padding
    /// Two columns across with their gap and the padding round them: the
    /// least width All Agents needs in any arrangement.
    static let narrowMinWidth: CGFloat = 2 * narrowColumnMinWidth + gap + 2 * padding
    /// Two rows of two with their gap and the padding round them.
    static let narrowMinHeight: CGFloat = 2 * columnMinHeight + gap + 2 * padding
    static let wideMinHeight: CGFloat = columnMinHeight + 2 * padding

    /// Four across from ``fourAcrossMinWidth`` up. An unknown, zero or
    /// negative width is the narrow layout, the one that needs least.
    static func arrangement(forWidth width: CGFloat?) -> AgentHomeArrangement {
        guard let width, width.isFinite, width >= fourAcrossMinWidth else { return .twoByTwo }
        return .fourAcross
    }

    /// Where each of `count` columns goes in a board of `size`, in order.
    static func frames(count: Int, in size: CGSize) -> [CGRect] {
        guard count > 0 else { return [] }
        let inner = CGSize(width: max(0, size.width - 2 * padding), height: max(0, size.height - 2 * padding))
        switch arrangement(forWidth: size.width) {
        case .fourAcross:
            let width = max(0, (inner.width - gap * CGFloat(count - 1)) / CGFloat(count))
            return (0..<count).map { index in
                CGRect(x: padding + CGFloat(index) * (width + gap), y: padding, width: width, height: inner.height)
            }
        case .twoByTwo:
            let rows = (count + 1) / 2
            let width = max(0, (inner.width - gap) / 2)
            let height = max(0, (inner.height - gap * CGFloat(rows - 1)) / CGFloat(rows))
            return (0..<count).map { index in
                CGRect(x: padding + CGFloat(index % 2) * (width + gap),
                       y: padding + CGFloat(index / 2) * (height + gap), width: width, height: height)
            }
        }
    }

    /// The size the board asks for given what it is offered. It never asks
    /// for less than the narrow layout needs: offered less than that, it still
    /// asks for ``narrowMinWidth``, which is more than it was offered.
    static func size(width: CGFloat?, height: CGFloat?, count: Int) -> CGSize {
        let w = max(width.flatMap { $0.isFinite ? $0 : nil } ?? narrowMinWidth, narrowMinWidth)
        let minHeight = arrangement(forWidth: w) == .fourAcross ? wideMinHeight
            : padding * 2 + columnMinHeight * CGFloat((count + 1) / 2) + gap * CGFloat(max(0, (count + 1) / 2 - 1))
        return CGSize(width: w, height: max(height.flatMap { $0.isFinite ? $0 : nil } ?? 360, minHeight))
    }
}

/// The board: a column each, four across on a wide view, two rows of two
/// on a narrow one. The choice is made from the width the board is given.
/// The columns are the same views either way, so their state should carry
/// over when it changes; that has not been checked in a real window.
struct AgentHomeBoardLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        AgentHomeBoardMetrics.size(width: proposal.width, height: proposal.height, count: subviews.count)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = AgentHomeBoardMetrics.frames(count: subviews.count, in: bounds.size)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

/// A row of views that wraps onto more lines when it is too narrow, in
/// order: the header's totals, and the lines under it. With `trailingLast`
/// the last view is a field that sits at the right of the last line when
/// it fits there at its usual width, else takes a line of its own. Each view
/// is centred vertically in its line, as an `HStack` does.
struct AgentHomeRowLayout: Layout {
    var spacing: CGFloat = 14
    var lineSpacing: CGFloat = 4
    var trailingLast = false
    var trailingWidth: CGFloat = 200

    /// The width the row lays out at when it is asked for the least.
    static let minWidth = AgentHomeBoardMetrics.narrowMinWidth - 32

    /// Where each of `count` views goes, in order, and the size of the row,
    /// for the width offered (nil: as wide as it needs). `natural` is a
    /// view's size when it is not held to a width, and `fit` its size when
    /// held to one.
    static func plan(count: Int, width offered: CGFloat?, spacing: CGFloat, lineSpacing: CGFloat, trailingLast: Bool,
                     trailingWidth: CGFloat, natural: (Int) -> CGSize, fit: (Int, CGFloat) -> CGSize)
        -> (frames: [CGRect], size: CGSize) {
        guard count > 0 else { return ([], .zero) }
        let width = offered.map { max($0, minWidth) }
        var sizes = [CGSize](repeating: .zero, count: count)
        var lines: [(indices: [Int], width: CGFloat, height: CGFloat)] = []
        var line: (indices: [Int], width: CGFloat, height: CGFloat) = ([], 0, 0)
        let flowing = trailingLast ? Array(0..<(count - 1)) : Array(0..<count)
        for index in flowing {
            var size = natural(index)
            if let width, size.width > width {
                size = fit(index, width)
                size.width = min(size.width, width)
            }
            sizes[index] = size
            let needed = line.indices.isEmpty ? size.width : line.width + spacing + size.width
            if let width, needed > width, !line.indices.isEmpty {
                lines.append(line)
                line = ([], 0, 0)
            }
            line.width = line.indices.isEmpty ? size.width : line.width + spacing + size.width
            line.height = max(line.height, size.height)
            line.indices.append(index)
        }
        if !line.indices.isEmpty { lines.append(line) }
        if trailingLast {
            let last = count - 1
            let fieldWidth = width.map { min(trailingWidth, $0) } ?? trailingWidth
            let height = fit(last, fieldWidth).height
            let used = lines.last?.width ?? 0
            if let width, !lines.isEmpty, used + spacing + fieldWidth > width {
                sizes[last] = CGSize(width: width, height: height)
                lines.append(([last], width, height))
            } else if lines.isEmpty {
                sizes[last] = CGSize(width: fieldWidth, height: height)
                lines.append(([last], fieldWidth, height))
            } else {
                sizes[last] = CGSize(width: fieldWidth, height: height)
                lines[lines.count - 1].height = max(lines[lines.count - 1].height, height)
                lines[lines.count - 1].indices.append(last)
                lines[lines.count - 1].width = width ?? used + spacing + fieldWidth
            }
        }
        var frames = [CGRect](repeating: .zero, count: count)
        var y: CGFloat = 0
        for line in lines {
            var x: CGFloat = 0
            for index in line.indices {
                let size = sizes[index]
                let isTrailing = trailingLast && index == count - 1
                let originX = isTrailing ? (width ?? line.width) - size.width : x
                frames[index] = CGRect(x: originX, y: y + (line.height - size.height) / 2,
                                       width: size.width, height: size.height)
                x += size.width + spacing
            }
            y += line.height + lineSpacing
        }
        let height = lines.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, lines.count - 1))
        return (frames, CGSize(width: width ?? (lines.map(\.width).max() ?? 0), height: height))
    }

    private func plan(_ subviews: Subviews, width: CGFloat?) -> (frames: [CGRect], size: CGSize) {
        Self.plan(count: subviews.count, width: width, spacing: spacing, lineSpacing: lineSpacing,
                  trailingLast: trailingLast, trailingWidth: trailingWidth,
                  natural: { subviews[$0].sizeThatFits(.unspecified) },
                  fit: { subviews[$0].sizeThatFits(ProposedViewSize(width: $1, height: nil)) })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        plan(subviews, width: proposal.width).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let planned = plan(subviews, width: bounds.width)
        for (subview, frame) in zip(subviews, planned.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

extension AgentHome {
    /// A move on the board with the arrow keys, when its columns are laid
    /// out as `arrangement`. Four across, it is ``move(_:from:in:)``. In two
    /// rows of two, left and right stay in the row, up and down go through a
    /// column and at its end on to the column directly above or below, onto
    /// the card nearest the one left; nothing moves diagonally or wraps, and
    /// a move with nowhere to go leaves the selection where it is.
    static func move(_ move: Move, from selection: AgentLane.ID?, in columns: [[AgentLane.ID]],
                            arrangement: AgentHomeArrangement) -> AgentLane.ID? {
        guard arrangement == .twoByTwo else { return Self.move(move, from: selection, in: columns) }
        guard let selection,
              let col = columns.firstIndex(where: { $0.contains(selection) }),
              let row = columns[col].firstIndex(of: selection) else {
            return columns.first { !$0.isEmpty }?.first
        }
        func card(in column: Int, _ pick: ([AgentLane.ID]) -> AgentLane.ID?) -> AgentLane.ID {
            guard columns.indices.contains(column), let id = pick(columns[column]) else { return selection }
            return id
        }
        switch move {
        case .left, .right:
            let other = col ^ 1
            guard (move == .left) == (col % 2 == 1), columns.indices.contains(other), !columns[other].isEmpty else {
                return selection
            }
            return columns[other][min(row, columns[other].count - 1)]
        case .up:
            if row > 0 { return columns[col][row - 1] }
            return card(in: col - 2) { $0.last }
        case .down:
            if row < columns[col].count - 1 { return columns[col][row + 1] }
            return card(in: col + 2) { $0.first }
        }
    }
}
