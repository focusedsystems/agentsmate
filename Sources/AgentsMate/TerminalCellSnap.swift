import AppKit

/// The text size at which a terminal cell is a whole number of device pixels
/// wide.
///
/// SwiftTerm draws text at the cell width exactly, but draws box characters
/// at the width rounded to whole pixels, and snaps shaded and partial blocks
/// outward to whole pixels. With a fractional cell the box characters slip
/// further from their text at every column, and neighbouring shaded blocks
/// overlap into stripes. A cell whose width and edges are exact leaves nothing
/// to round.
enum CellWidthSnap {
    /// The most the drawn size may differ from the requested one, as a fraction.
    static let largestChange: CGFloat = 0.04
    /// How far from a whole pixel a measured cell may be, in pixels, before
    /// its edges are looked at.
    static let tolerance: CGFloat = 2e-6
    /// Measurements tried for one target width.
    static let steps = 12
    /// Neighbouring sizes, one step of floating point apart, tried each way
    /// for one whose cell edges are exact.
    static let neighbours = 24
    /// The columns whose edges must come out exact.
    static let columnsChecked = 512
    static let scaleRange: ClosedRange<CGFloat> = 0.5...8

    /// The width SwiftTerm gives a cell: the advance of "W" in the font.
    static func cellWidth(of font: NSFont) -> CGFloat {
        font.advancement(forGlyph: font.glyph(withName: "W")).width
    }

    /// Whether, for a cell `width` points wide that is `pixels` device pixels
    /// at `scale`, every edge SwiftTerm computes for a block (the cell's
    /// edges and each eighth of it, as in `BlockElementRect.rect`) lands
    /// exactly where `pixels` puts it, so that rounding it to whole pixels
    /// cannot move it into a neighbour.
    static func edgesAreExact(width: CGFloat, scale: CGFloat, pixels: CGFloat) -> Bool {
        let eighth = width / 8
        for column in 0..<columnsChecked {
            let origin = CGFloat(column) * width
            for part in 0...8 {
                let edge = (origin + CGFloat(part) * eighth) * scale
                guard edge == CGFloat(column) * pixels + CGFloat(part) * (pixels / 8) else { return false }
            }
        }
        return true
    }

    /// The closest size, within ``largestChange`` of `font`'s, whose cell is a
    /// whole number of device pixels at `scale` with every edge SwiftTerm
    /// draws exact; `font` itself when there is no such size, the
    /// measurements are not usable, or it already is. A size whose cell is
    /// only whole to within a rounding error is not used: its edges can land a
    /// hair off a pixel boundary, and SwiftTerm then overlaps neighbouring
    /// blocks by a pixel, which is no better than the fractional cell.
    ///
    /// Always call it with the requested font, never with its own result, so
    /// the size cannot drift. `measure` stands in for ``cellWidth(of:)``.
    static func snapped(_ font: NSFont, scale: CGFloat, measure: (NSFont) -> CGFloat = cellWidth(of:)) -> NSFont {
        let size = font.pointSize
        guard size.isFinite, size >= 1, scale.isFinite, scaleRange.contains(scale) else { return font }
        let width = measure(font)
        guard width.isFinite, width > 0 else { return font }
        let pixels = width * scale
        guard pixels.isFinite, pixels >= 1 else { return font }
        let nearest = pixels.rounded()
        if abs(pixels - nearest) <= tolerance, edgesAreExact(width: width, scale: scale, pixels: nearest) { return font }
        let other = nearest > pixels ? nearest - 1 : nearest + 1
        let bounds = (size * (1 - largestChange))...(size * (1 + largestChange))

        func trial(_ candidate: CGFloat) -> (font: NSFont, width: CGFloat)? {
            guard candidate.isFinite, candidate >= 1, bounds.contains(candidate),
                  let sized = NSFont(descriptor: font.fontDescriptor, size: candidate) else { return nil }
            let measured = measure(sized)
            guard measured.isFinite, measured * scale > 0 else { return nil }
            return (sized, measured)
        }

        func isExact(_ measured: CGFloat, _ target: CGFloat) -> Bool {
            abs(measured * scale - target) <= tolerance && edgesAreExact(width: measured, scale: scale, pixels: target)
        }

        for target in [nearest, other] where target >= 1 {
            var candidate = size * target / pixels
            for _ in 0..<steps {
                guard let (sized, measured) = trial(candidate) else { break }
                if isExact(measured, target) { return sized }
                if abs(measured * scale - target) <= tolerance {
                    var up = candidate, down = candidate
                    for _ in 0..<neighbours {
                        up = up.nextUp
                        down = down.nextDown
                        for next in [up, down] {
                            if let (near, nearWidth) = trial(next), isExact(nearWidth, target) { return near }
                        }
                    }
                    break
                }
                candidate *= target / (measured * scale)
            }
        }
        return font
    }
}
