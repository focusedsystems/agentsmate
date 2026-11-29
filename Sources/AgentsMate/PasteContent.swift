import AppKit
import UniformTypeIdentifiers

/// What ⌘V pastes, and the one rule for a pasteboard that holds several
/// kinds at once.
///
/// Order of looking:
/// 1. Copied files that exist. One image file is `.imageFile`; anything else
///    is `.files`, whose quoted paths are typed. Finder also puts the file
///    names and icons on the pasteboard, which is why files come first.
///    File URLs that do not exist are ignored when there is an image to use.
/// 2. Text. It wins, with one exception: when image data is there too and
///    the text is empty, or is nothing but the image's own file name or
///    address (a single line ending in an image extension, which is what a
///    screenshot tool or a browser's Copy Image adds), the image wins.
///    Rich text (RTF or HTML) always keeps text. A web address with no
///    image extension is text.
/// 3. An image alone, which the agent reads from the clipboard itself on
///    Ctrl+V on the Mac it runs on.
/// 4. An image another app only promises to write when dropped: it cannot
///    be read here.
enum PasteContent: Equatable {
    case files([String])
    case imageFile(String)
    case text(String)
    case image
    case promisedImage
    case none

    /// File name endings that count as an image's own name.
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "tif", "tiff", "heic", "heif", "webp", "bmp"]

    init(_ pasteboard: NSPasteboard) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let hasImage = Self.hasImageData(pasteboard)
        if !urls.isEmpty, !hasImage {
            // Files alone: no file is looked at, so a stalled mount cannot hold the paste.
            self = urls.count == 1 && Self.isImageFile(urls[0]) ? .imageFile(urls[0].path) : .files(urls.map(\.path))
            return
        }
        // An image beside file URLs: a file's icon, or a file that is gone. Only
        // here is a file looked at, and only the first few.
        let existing = urls.prefix(20).filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty {
            if urls.count == 1, let url = existing.first, Self.isImageFile(url) {
                self = .imageFile(url.path)
            } else {
                self = .files(urls.map(\.path))
            }
            return
        }
        if !urls.isEmpty, !hasImage {
            self = .files(urls.map(\.path))
            return
        }
        let text = pasteboard.string(forType: .string) ?? ""
        let rich = pasteboard.types?.contains { $0 == .rtf || $0 == .html || $0 == .rtfd } ?? false
        if !text.isEmpty {
            let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasImage, blank || (!rich && Self.isImageLabel(text)) {
                self = .image
            } else {
                self = .text(text)
            }
        } else if hasImage {
            self = .image
        } else if pasteboard.types?.contains(where: { $0.rawValue.contains("promised") || $0.rawValue.contains("filepromise") || $0.rawValue.contains("file-promise") }) == true {
            self = .promisedImage
        } else {
            self = .none
        }
    }

    /// Whether `text` is only an image's own file name, path or address.
    static func isImageLabel(_ text: String) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.count <= 1024, !line.contains("\n"), !line.contains("\r") else { return false }
        let ending = (line as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ending)
    }

    static func isImageFile(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return type.conforms(to: .image)
    }

    /// An image type the pasteboard holds data for, other than a file's icon.
    static func imageTypes(_ pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        (pasteboard.types ?? []).filter { UTType($0.rawValue)?.conforms(to: .image) == true }
    }

    static func hasImageData(_ pasteboard: NSPasteboard) -> Bool { !imageTypes(pasteboard).isEmpty }

    /// Whether the pasteboard holds an actual image and nothing a paste would
    /// rather use: no file URL, and text that is empty or only the image's own
    /// name. Looks at types and text only; no file is touched.
    static func isPlainImage(_ pasteboard: NSPasteboard) -> Bool {
        guard hasImageData(pasteboard), pasteboard.types?.contains(.fileURL) != true else { return false }
        let text = pasteboard.string(forType: .string) ?? ""
        if text.isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        let rich = pasteboard.types?.contains { $0 == .rtf || $0 == .html || $0 == .rtfd } ?? false
        return !rich && isImageLabel(text)
    }

    /// Whether Ctrl+V should be treated as an image paste.
    var isImage: Bool {
        switch self {
        case .image, .imageFile, .promisedImage: true
        default: false
        }
    }
}
