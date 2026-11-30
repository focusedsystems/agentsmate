import SwiftUI

/// How All Agents arranges its four columns.
public enum AgentHomeArrangement: Equatable, Sendable {
    /// Four across, as on a wide window.
    case fourAcross
    /// Two rows of two: the first two columns on top, the other two below.
    case twoByTwo
}

/// The sizes All Agents lays its board out with, as pure functions, so the
/// view, its keys and the tests all use one rule.
public enum AgentHomeBoardMetrics {
    public static let gap: CGFloat = 12
    public static let padding: CGFloat = 12
    /// The least a column is given when four sit across.
    public static let wideColumnMinWidth: CGFloat = 200
    /// The least a column is given when two sit across.
    public static let narrowColumnMinWidth: CGFloat = 180
    /// The least height of one column: its heading and one line under it.
    public static let columnMinHeight: CGFloat = 88

    /// Four columns across with their gaps and the padding round them.
    public static let fourAcrossMinWidth: CGFloat = 4 * wideColumnMinWidth + 3 * gap + 2 * padding
    /// Two columns across with their gap and the padding round them: the
    /// least width All Agents needs in any arrangement.
    public static let narrowMinWidth: CGFloat = 2 * narrowColumnMinWidth + gap + 2 * padding
    /// Two rows of two with their gap and the padding round them.
    public static let narrowMinHeight: CGFloat = 2 * columnMinHeight + gap + 2 * padding
    public static let wideMinHeight: CGFloat = columnMinHeight + 2 * padding

    /// Four across from ``fourAcrossMinWidth`` up. An unknown, zero or
    /// negative width is the narrow layout, the one that needs least.
    public static func arrangement(forWidth width: CGFloat?) -> AgentHomeArrangement {
        guard let width, width.isFinite, width >= fourAcrossMinWidth else { return .twoByTwo }
        return .fourAcross
    }

    /// Where each of `count` columns goes in a board of `size`, in order.
    public static func frames(count: Int, in size: CGSize) -> [CGRect] {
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
    /// for less than the narrow layout needs, and never more than it is offered.
    public static func size(width: CGFloat?, height: CGFloat?, count: Int) -> CGSize {
        let w = max(width.flatMap { $0.isFinite ? $0 : nil } ?? narrowMinWidth, narrowMinWidth)
        let minHeight = arrangement(forWidth: w) == .fourAcross ? wideMinHeight
            : padding * 2 + columnMinHeight * CGFloat((count + 1) / 2) + gap * CGFloat(max(0, (count + 1) / 2 - 1))
        return CGSize(width: w, height: max(height.flatMap { $0.isFinite ? $0 : nil } ?? 360, minHeight))
    }
}

/// The board: a column each, four across on a wide view, two rows of two
/// on a narrow one. The choice is made from the width the board is given,
/// and the columns are the same views either way, so a column keeps its
/// scroll position and the board its focus when it changes.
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
/// it fits there at its usual width, else takes a line of its own.
struct AgentHomeRowLayout: Layout {
    var spacing: CGFloat = 14
    var lineSpacing: CGFloat = 4
    var trailingLast = false
    var trailingWidth: CGFloat = 200

    /// The width the row lays out at when it is asked for the least.
    static let minWidth = AgentHomeBoardMetrics.narrowMinWidth - 32

    private struct Line { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private struct Arrangement {
        var lines: [Line] = []
        var sizes: [CGSize] = []
        var trailingOnOwnLine = false
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width available: CGFloat?) -> Arrangement {
        let width = available.map { max($0, Self.minWidth) }
        var result = Arrangement()
        let flowing = trailingLast ? Array(subviews.indices.dropLast()) : Array(subviews.indices)
        var line = Line()
        for index in flowing {
            var size = subviews[index].sizeThatFits(.unspecified)
            if let width, size.width > width {
                size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
                size.width = min(size.width, width)
            }
            result.sizes.append(size)
            let needed = line.indices.isEmpty ? size.width : line.width + spacing + size.width
            if let width, needed > width, !line.indices.isEmpty {
                result.lines.append(line)
                line = Line()
            }
            line.width = line.indices.isEmpty ? size.width : line.width + spacing + size.width
            line.height = max(line.height, size.height)
            line.indices.append(index)
        }
        if !line.indices.isEmpty { result.lines.append(line) }
        if trailingLast, let last = subviews.indices.last {
            let fieldWidth = width.map { min(trailingWidth, $0) } ?? trailingWidth
            let height = subviews[last].sizeThatFits(ProposedViewSize(width: fieldWidth, height: nil)).height
            let used = result.lines.last?.width ?? 0
            if let width, !result.lines.isEmpty, used + spacing + fieldWidth > width {
                result.trailingOnOwnLine = true
                result.sizes.append(CGSize(width: width, height: height))
                result.lines.append(Line(indices: [last], width: width, height: height))
            } else if result.lines.isEmpty {
                result.sizes.append(CGSize(width: fieldWidth, height: height))
                result.lines.append(Line(indices: [last], width: fieldWidth, height: height))
            } else {
                result.sizes.append(CGSize(width: fieldWidth, height: height))
                result.lines[result.lines.count - 1].height = max(result.lines[result.lines.count - 1].height, height)
                result.lines[result.lines.count - 1].indices.append(last)
                result.lines[result.lines.count - 1].width = width ?? used + spacing + fieldWidth
            }
        }
        result.width = result.lines.map(\.width).max() ?? 0
        result.height = result.lines.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, result.lines.count - 1))
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let arranged = arrange(subviews, width: proposal.width)
        return CGSize(width: proposal.width.map { max($0, Self.minWidth) } ?? arranged.width, height: arranged.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let arranged = arrange(subviews, width: bounds.width)
        var y = bounds.minY
        var sizeIndex = 0
        for line in arranged.lines {
            var x = bounds.minX
            for index in line.indices {
                let size = arranged.sizes[sizeIndex]
                sizeIndex += 1
                let isTrailing = trailingLast && index == subviews.indices.last
                let origin = isTrailing ? CGPoint(x: bounds.maxX - size.width, y: y + (line.height - size.height))
                                        : CGPoint(x: x, y: y + (line.height - size.height))
                subviews[index].place(at: origin, anchor: .topLeading, proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += line.height + lineSpacing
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
    public static func move(_ move: Move, from selection: AgentLane.ID?, in columns: [[AgentLane.ID]],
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
