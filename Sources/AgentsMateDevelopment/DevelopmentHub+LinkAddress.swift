import AgentsMateStatus
import DevMateCore
import Foundation

/// Takes a link apart into the ids of the one item it names. Any app or page
/// can send the app a link, and these values become signed-in `az` and `gh`
/// requests, so every part is checked after it is decoded, and a link with any
/// part outside the allowed characters names nothing at all.
extension DevelopmentHub {
    /// An organization as a full lower-case address without a trailing slash,
    /// so a bare name and an address compare alike.
    nonisolated static func organizationKey(_ text: String) -> String {
        var key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while key.hasSuffix("/") { key.removeLast() }
        key = key.lowercased()
        return key.hasPrefix("http") ? key : "https://" + AzureOrigin.serviceHost + "/" + key
    }

    /// Whether `text` is 1 to `max` ASCII letters and digits plus `extra`, with
    /// no other character, and is not `.` or `..`.
    nonisolated private static func plain(_ text: String, extra: String = "", spaces: Bool = false, max: Int) -> Bool {
        guard !text.isEmpty, text.count <= max, text != ".", text != ".." else { return false }
        if spaces, text.hasPrefix(" ") || text.hasSuffix(" ") { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            let value = scalar.value
            return (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
                || extra.unicodeScalars.contains(scalar) || (spaces && value == 32)
        }
    }

    nonisolated private static func isOrganization(_ text: String) -> Bool { plain(text, extra: "-", max: 50) }
    nonisolated private static func isAzureName(_ text: String) -> Bool { plain(text, extra: "._-", spaces: true, max: 64) }
    nonisolated private static func isGitHubOwner(_ text: String) -> Bool { plain(text, extra: "-", max: 39) }
    nonisolated private static func isGitHubRepo(_ text: String) -> Bool { plain(text, extra: "._-", max: 100) }

    /// Digits only, and small enough for an `Int`.
    nonisolated private static func isNumber(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 18 && text.unicodeScalars.allSatisfy { (48...57).contains($0.value) } && Int(text) != nil
    }

    nonisolated private static func isCommit(_ text: String) -> Bool {
        (7...40).contains(text.count) && text.unicodeScalars.allSatisfy {
            (48...57).contains($0.value) || (65...70).contains($0.value) || (97...102).contains($0.value)
        }
    }

    /// What names the one item in a GitHub or Azure DevOps address, or nil when
    /// the address does not carry enough to read it alone, has any part outside
    /// the allowed characters, or names an Azure DevOps organization the app
    /// does not read. `knownOrganizations` holds those, as names or addresses.
    nonisolated public static func address(of web: URL, kind: AgentsMateLink.Kind,
                               knownOrganizations: Set<String> = []) -> DevItemAddress? {
        guard web.scheme == "https", web.user == nil, web.password == nil, web.port == nil,
              AgentsMateLink.kind(of: web) == kind,
              let host = web.host(percentEncoded: true)?.lowercased() else { return nil }
        var parts: [String] = []
        for piece in web.path(percentEncoded: true).split(separator: "/") {
            guard let decoded = String(piece).removingPercentEncoding else { return nil }
            parts.append(decoded)
        }
        let text = web.absoluteString
        return host == "github.com" ? github(parts, kind, text) : azure(parts, kind, host: host, web: web, text: text,
                                                                           known: Set(knownOrganizations.map(organizationKey)))
    }

    nonisolated private static func github(_ parts: [String], _ kind: AgentsMateLink.Kind, _ text: String) -> DevItemAddress? {
        guard parts.count >= 4, isGitHubOwner(parts[0]), isGitHubRepo(parts[1]) else { return nil }
        let remote = parts[0] + "/" + parts[1]
        switch kind {
        case .pull:
            guard parts[2] == "pull", isNumber(parts[3]) else { return nil }
            return DevItemAddress(kind: .pull, remote: remote, item: parts[3], webAddress: text)
        case .commit:
            guard parts[2] == "commit", parts.count == 4, isCommit(parts[3]) else { return nil }
            return DevItemAddress(kind: .commit, remote: remote, item: parts[3].lowercased(), webAddress: text)
        case .pipeline:
            guard parts.count >= 5, parts[2] == "actions", parts[3] == "runs", isNumber(parts[4]) else { return nil }
            return DevItemAddress(kind: .run, remote: remote, item: parts[4], webAddress: text)
        case .workItem:
            return nil // Projects shows it, not Development.
        }
    }

    nonisolated private static func azure(_ parts: [String], _ kind: AgentsMateLink.Kind, host: String, web: URL, text: String,
                              known: Set<String>) -> DevItemAddress? {
        let organization: String
        let rest: [String]
        let suffix = ".visualstudio.com"
        if host == AzureOrigin.serviceHost {
            guard let name = parts.first, isOrganization(name) else { return nil }
            organization = "https://" + AzureOrigin.serviceHost + "/" + name
            rest = Array(parts.dropFirst())
        } else if host.hasSuffix(suffix), isOrganization(String(host.dropLast(suffix.count))) {
            organization = "https://" + host
            rest = parts
        } else {
            return nil
        }
        guard known.contains(organizationKey(organization)) else { return nil }
        // An old-style account may put its collection before the project.
        let marker = kind == .pipeline ? "_build" : "_git"
        guard let at = rest.firstIndex(of: marker), at >= 1, at <= 2, isAzureName(rest[at - 1]) else { return nil }
        if host == AzureOrigin.serviceHost, at != 1 { return nil }
        let project = rest[at - 1]
        switch kind {
        case .pull, .commit:
            guard rest.count == at + 4, isAzureName(rest[at + 1]) else { return nil }
            let item = rest[at + 3]
            if kind == .pull {
                guard rest[at + 2] == "pullrequest", isNumber(item) else { return nil }
            } else {
                guard rest[at + 2] == "commit", isCommit(item) else { return nil }
            }
            return DevItemAddress(kind: kind == .pull ? .pull : .commit, remote: project + "/" + rest[at + 1],
                                  item: kind == .commit ? item.lowercased() : item, organization: organization,
                                  webAddress: text)
        case .pipeline:
            guard rest.count == at + 2, rest[at + 1] == "results",
                  let items = URLComponents(url: web, resolvingAgainstBaseURL: false)?.queryItems,
                  let id = items.first(where: { $0.name == "buildId" })?.value, isNumber(id) else { return nil }
            return DevItemAddress(kind: .run, remote: project + "/", item: id, organization: organization,
                                  webAddress: text)
        case .workItem:
            return nil
        }
    }
}
