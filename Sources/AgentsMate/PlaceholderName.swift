import Foundation

/// What counts as a placeholder name, and the one real name a placeholder gets.
///
/// A placeholder is a name nobody chose: a folder's name, with or without a `-N` counter or a numeric or hex id
/// after it, or a bare `cx-` tmux name. The name given instead is made from the person's own first request in the
/// session, with no model call: its first sentence, cut to a few words, in the house form "Area · Short Task Title".
enum PlaceholderName {
    /// The most words of a request a title keeps.
    static let maximumWords = 7

    /// The folder's name as a wrapper writes it into a session name: lower case, spaces and dots as dashes.
    static func folderSlug(_ folder: String) -> String {
        (folder as NSString).lastPathComponent.lowercased()
            .replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: ".", with: "-")
    }

    static func isPlaceholder(_ name: String, folder: String?, sessionName: String? = nil) -> Bool {
        let flat = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !flat.isEmpty else { return true }
        if flat.range(of: #"^cx-[a-z0-9._-]+$"#, options: .regularExpression) != nil { return true }
        let dashed = flat.replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: ".", with: "-")
        var bases: Set<String> = []
        if let folder, !folder.isEmpty { bases.insert(folderSlug(folder)) }
        if let sessionName, !sessionName.isEmpty { bases.insert(sessionName.lowercased()) }
        for base in bases where !base.isEmpty && base != "/" {
            if dashed == base { return true }
            guard dashed.hasPrefix(base + "-") else { continue }
            let rest = dashed.dropFirst(base.count + 1)
            if rest.range(of: #"^([0-9]+|[0-9a-f]{6,})$"#, options: .regularExpression) != nil { return true }
        }
        return false
    }

    /// A short title from a request, nil when it says too little to name anything: a command, a bare answer or a link.
    static func title(fromPrompt prompt: String) -> String? {
        var text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("/"), !text.lowercased().hasPrefix("http") else { return nil }
        if let end = text.firstIndex(where: { ".?!\n".contains($0) }) { text = String(text[..<end]) }
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let filler: Set<String> = ["please", "can", "you", "could", "would", "i", "want", "need", "to", "let's", "lets", "hey", "hi"]
        while let first = words.first, filler.contains(first.lowercased()), words.count > 3 { words.removeFirst() }
        guard words.count >= 2 else { return nil }
        let kept = words.prefix(maximumWords).map { word in
            word.first.map { $0.isLowercase ? word.prefix(1).uppercased() + word.dropFirst() : word } ?? word
        }
        let title = kept.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ",;:-–— "))
        return title.isEmpty ? nil : title
    }

    /// "Area · Short Task Title", or the title alone for a row with no area.
    static func compose(area: String?, title: String) -> String {
        guard let area = area?.trimmingCharacters(in: .whitespaces), !area.isEmpty else { return title }
        return area + " · " + title
    }
}
