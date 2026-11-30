import AppKit

/// The text size at which a terminal cell is a whole number of device pixels
/// wide.
///
/// SwiftTerm draws text at the cell width exactly, but draws box characters
/// at the width rounded to whole pixels, and shaded blocks snapped out to
/// whole pixels. With a fractional cell the box characters slip further from
/// their text at every column, and shaded cells overlap into stripes. A cell
/// that is a whole number of pixels wide leaves nothing to round.
enum CellWidthSnap {
    /// The most the drawn size may differ from the requested one, as a fraction.
    static let largestChange: CGFloat = 0.04
    /// How far from a whole pixel a measured cell may be, in pixels. Box
    /// characters sit at the width rounded to whole pixels, so over 500
    /// columns this is a thousandth of a pixel.
    static let tolerance: CGFloat = 2e-6
    /// Measurements tried for one target width.
    static let steps = 12
    static let scaleRange: ClosedRange<CGFloat> = 0.5...8

    /// The width SwiftTerm gives a cell: the advance of "W" in the font.
    static func cellWidth(of font: NSFont) -> CGFloat {
        font.advancement(forGlyph: font.glyph(withName: "W")).width
    }

    /// `font` at the closest size that makes a cell a whole number of device
    /// pixels at `scale`, or `font` itself when there is no
    /// such size within ``largestChange``, the measurements are not usable, or
    /// it already is. Always call it with the requested font, never with its
    /// own result, so the size cannot drift. `measure` stands in for
    /// ``cellWidth(of:)``.
    static func snapped(_ font: NSFont, scale: CGFloat, measure: (NSFont) -> CGFloat = cellWidth(of:)) -> NSFont {
        let size = font.pointSize
        guard size.isFinite, size >= 1, scale.isFinite, scaleRange.contains(scale) else { return font }
        let width = measure(font)
        guard width.isFinite, width > 0 else { return font }
        let pixels = width * scale
        guard pixels.isFinite, pixels >= 1 else { return font }
        if abs(pixels - pixels.rounded()) <= tolerance {
            return font
        }
        let nearest = pixels.rounded()
        let other = nearest > pixels ? nearest - 1 : nearest + 1
        let bounds = (size * (1 - largestChange))...(size * (1 + largestChange))

        /// The font at `candidate` points and its measured width, if both are usable.
        func trial(_ candidate: CGFloat) -> (font: NSFont, width: CGFloat)? {
            guard candidate.isFinite, candidate >= 1, bounds.contains(candidate),
                  let sized = NSFont(descriptor: font.fontDescriptor, size: candidate) else { return nil }
            let measured = measure(sized)
            guard measured.isFinite, measured * scale > 0 else { return nil }
            return (sized, measured)
        }

        for target in [nearest, other] where target >= 1 {
            var candidate = size * target / pixels
            for _ in 0..<steps {
                guard let (sized, measured) = trial(candidate) else { break }
                if abs(measured * scale - target) <= tolerance {
                    return sized
                }
                candidate *= target / (measured * scale)
            }
        }
        return font
    }
}
