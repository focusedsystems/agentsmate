import AgentsMateStatus
import XCTest
@testable import AgentsMate

/// A wrapper lane's open-lane key uses its tmux session name. These compare the name AgentsMate works out with the one
/// the wrapper scripts make (`basename | tr upper lower | tr ' .' '-'`, then `-<slug of the -n value>`), by running the
/// same `tr` pipeline on made-up folder names.
@MainActor
final class LaneKeyNameTests: XCTestCase {
    private func wrapperName(folder: String, variant: String, prefix: String, locale: String) throws -> String {
        let script = """
        slugify() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr ' .' '-'; }
        printf '%s' "\(prefix)$(basename "$1" | tr '[:upper:]' '[:lower:]' | tr ' .' '-')-$(slugify "$2")"
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-s", "--", "/w/" + folder, variant]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": locale, "LANG": locale]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(script.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func store(_ backend: CommandLaneBackend, dir: URL) -> AgentLaneStore {
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, chooseFolder: { _ in dir }, liveSnapshotFile: nil,
                                                  opensActiveOnly: false, displayedExportFile: nil)
        return AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-keys-\(UUID().uuidString)")!)
    }

    /// Folder names with upper case, spaces, dots, accents and an apostrophe.
    private let folders = ["Depot", "My Folder", "foo.bar", "Mixed.Case Name", "ÉCOLE", "Café Ünï", "it's here", "a  b", "Ångström.Lab", "x\u{301}Y"]

    func testTheNameAgentsMateWorksOutIsTheOneTheWrapperMakesWhereTheLaneHasAKey() throws {
        for (prefix, id) in [("", "app.claude"), ("cx-", "app.codex")] {
            let backend = CommandLaneBackend.tmuxLane(id: id, displayName: id, command: "wrapper", statusAgent: nil, variantFlag: "-n",
                                                      tmuxSessions: TmuxLaneSessions(prefixes: prefix.isEmpty ? [] : [prefix],
                                                                                     sessionName: TmuxLaneSessions.folderSessionName(prefix: prefix)))
            for folder in folders {
                var lane = AgentLane(id: "L", title: "L", directory: URL(fileURLWithPath: "/w/" + folder), backendID: id)
                lane.variant = "1000002"
                let ours = try XCTUnwrap(backend.sessionName(for: lane), folder)
                let keyed = AgentSessionStop.isValidTmuxName(ours)
                for locale in ["en_US.UTF-8", "C"] {
                    let theirs = try wrapperName(folder: folder, variant: "1000002", prefix: prefix, locale: locale)
                    if keyed {
                        XCTAssertEqual(ours, theirs, "\(id) \(folder.debugDescription) in \(locale): the key would name another session")
                    }
                }
                if folder == "it's here" {
                    XCTAssertFalse(keyed, "an apostrophe is not on the allow-list, so the lane has no key and is not shared")
                }
            }
        }
    }

    func testAClaudeBackgroundLaneHasNoKeyUntilItHasAnIDAndItsNumberedNameIsNeverUsed() throws {
        let background = ClaudeBackgroundLaneBackend(id: "bg", claude: "claude-stub")
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        let store = AgentLaneStore(configuration: config, backends: [background], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-keys-\(UUID().uuidString)")!)
        var lane = AgentLane(id: "bgl", title: "depot 2", directory: URL(fileURLWithPath: "/w/depot"), backendID: "bg", isClosable: true)
        lane.sessionName = "depot 2"
        lane.startsNewSession = true
        store.add(lane, focus: false, open: false, origin: .system)
        // The key needs a registry; without an id it is nil whatever the registry says.
        XCTAssertNil(store.openLaneKey(forLane: "bgl"))
        XCTAssertNil(store.lanes.first { $0.id == "bgl" }?.agentSessionID)
    }
}
