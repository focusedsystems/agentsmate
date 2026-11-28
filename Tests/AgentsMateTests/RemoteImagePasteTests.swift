import XCTest
import AppKit
@testable import AgentsMate

@MainActor
final class RemoteImagePasteTests: XCTestCase {
    func testTheUploadCommandIsBatchModeWithAShortTimeout() throws {
        let name = UUID().uuidString.lowercased() + ".png"
        let command = try XCTUnwrap(RemoteImagePaste.uploadCommand(host: "hub", fileName: name))
        XCTAssertEqual(command.executable, "/usr/bin/ssh")
        XCTAssertEqual(Array(command.arguments.prefix(4)), ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"])
        XCTAssertTrue(command.arguments.contains("--"))
        let separator = try XCTUnwrap(command.arguments.firstIndex(of: "--"))
        XCTAssertEqual(command.arguments[separator + 1], "hub")
        let script = command.arguments[separator + 2]
        XCTAssertTrue(script.contains("umask 077"))
        XCTAssertTrue(script.contains("chmod 700 \"$d\""))
        XCTAssertTrue(script.contains("Library/Caches/agentsmate-paste"))
        XCTAssertTrue(script.contains("-mtime +1 -delete"))
        XCTAssertTrue(script.contains("cat > \"$d/\(name)\""))
    }

    func testTheUploadCommandRefusesWhatCannotBePassedSafely() {
        let name = UUID().uuidString + ".png"
        XCTAssertNil(RemoteImagePaste.uploadCommand(host: "-bad", fileName: name))
        XCTAssertNil(RemoteImagePaste.uploadCommand(host: "hub", fileName: "x; rm -rf ~.png"))
        XCTAssertNil(RemoteImagePaste.uploadCommand(host: "hub", fileName: "../a.png"))
    }

    func testOnlyTheFileJustWrittenIsAccepted() {
        let name = "0b5f3f0e-1111-2222-3333-444455556666.png"
        XCTAssertEqual(RemoteImagePaste.remotePath(fromOutput: "/Users/me/Library/Caches/agentsmate-paste/\(name)\n", fileName: name),
                       "/Users/me/Library/Caches/agentsmate-paste/\(name)")
        XCTAssertNil(RemoteImagePaste.remotePath(fromOutput: "relative/\(name)", fileName: name))
        XCTAssertNil(RemoteImagePaste.remotePath(fromOutput: "/tmp/other.png", fileName: name))
        XCTAssertNil(RemoteImagePaste.remotePath(fromOutput: "", fileName: name))
    }
}
