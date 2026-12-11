import AgentsMateStatus
import AppKit

/// Where a link clicked in an app's lane UI goes. The app the click came
/// from shows it first when it can (``inApp``), such as a work item in its own
/// Projects view. Otherwise a pull request, pipeline, commit or work item goes
/// to AgentsMate.app's matching view when that app is installed on this Mac,
/// else to the default browser, as before. Every click goes through
/// ``open(_:)``, so an app gets this by updating its AgentsMate pin.
@MainActor
public enum AgentsMateRouting {
    /// The app's own handler for a link it can show itself. True means it
    /// did; false lets the link go on to AgentsMate.app or the browser. An app
    /// with a Projects view sets this so a work item opens there, in the app
    /// the click came from, rather than in another one.
    public static var inApp: (@MainActor (URL) -> Bool)?

    /// Makes ``inApp`` open work items in the app's own Projects view: an
    /// Azure Boards reference goes to `reference`, and the web address of a
    /// work item, bare or inside an `agentsmate://workitem` link, to
    /// `address`, which answers whether it is one of the app's items. Every
    /// app with Projects calls this once, so a work item clicked in its lanes
    /// opens in it rather than in another app.
    public static func showWorkItems(address: @escaping @MainActor (URL) -> Bool,
                                     reference: @escaping @MainActor (String) -> Void) {
        inApp = { url in
            if let text = AgentsMateLink.reference(in: url) {
                reference(text)
                return true
            }
            if let (kind, web) = AgentsMateLink.parse(url) {
                return kind == .workItem && address(web)
            }
            return AgentsMateLink.kind(of: url) == .workItem && address(url)
        }
    }

    /// Whether AgentsMate.app is installed on this Mac.
    public static var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: AgentsMateLink.bundleID) != nil
    }

    /// Opens `url`: in this app when ``inApp`` takes it, else through
    /// AgentsMate.app when it is installed and knows the address. An
    /// `agentsmate://` link, such as an Azure Boards reference, opens only in
    /// AgentsMate.app, since no browser can. `appInstalled` and `opener` let
    /// a test stand in for the Mac.
    public static func open(_ url: URL,
                            appInstalled: @autoclosure () -> Bool = AgentsMateRouting.isInstalled,
                            opener: (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        if inApp?(url) == true { return }
        if url.scheme?.lowercased() == AgentsMateLink.scheme {
            if appInstalled() { opener(url) }
            return
        }
        // Ask the Mac only for an address the app could take.
        let routed = AgentsMateLink.kind(of: url) != nil
            ? AgentsMateLink.destination(for: url, appInstalled: appInstalled())
            : url
        opener(routed)
    }
}
