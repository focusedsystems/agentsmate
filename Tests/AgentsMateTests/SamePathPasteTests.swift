import XCTest
import AppKit
import ImageIO
import CryptoKit
import UniformTypeIdentifiers
@testable import AgentsMate

func testPNG(width: Int = 4, height: Int = 4, description: String? = nil) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(NSColor.red.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    var properties: [CFString: Any] = [:]
    if let description { properties[kCGImagePropertyPNGDictionary] = [kCGImagePropertyPNGDescription: description] }
    CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
    CGImageDestinationFinalize(destination)
    return data as Data
}

/// Two temporary homes, a fake ssh that runs the remote script against one of
/// them, and a log of what it was asked.
final class Homes: @unchecked Sendable {
    let root: URL
    let localFS: URL
    let remoteFS: URL
    let virtualHome: String
    let local: URL
    let remote: URL
    let ssh: String
    let log: URL

    /// Two "Macs" in one file system: each has its own tree, and the fake ssh
    /// shows the other one the same absolute home path.
    init(remoteVirtualHome: String = "/Users/test") throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("am-homes-" + UUID().uuidString)
        root = base
        virtualHome = "/Users/test"
        localFS = base.appendingPathComponent("local-mac")
        remoteFS = base.appendingPathComponent("other-mac")
        local = URL(fileURLWithPath: localFS.path + virtualHome)
        remote = URL(fileURLWithPath: remoteFS.path + remoteVirtualHome)
        log = base.appendingPathComponent("ssh.log")
        for home in [local, remote] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Caches"), withIntermediateDirectories: true)
        }
        ssh = base.appendingPathComponent("fake-ssh").path
        let script = """
        #!/bin/sh
        while [ "$1" != "--" ]; do shift; done; shift
        alias="$1"; script="$2"
        printf '%s\\t%s\\n' "$alias" "$(printf '%s' "$script" | cut -c1-40)" >> "\(log.path)"
        [ "$alias" = "other-mac" ] || exit 255
        case "$FAKE_MODE" in
          slow) case "$script" in *"cat >"*) exec sleep 20;; esac;;
          failwrite) case "$script" in *"cat >"*) cat >/dev/null; exit 1;; esac;;
          corrupt) case "$script" in *"exit 76"*) printf '1\\nbad\\n'; exit 0;; esac;;
        esac
        script2=$(printf '%s' "$script" | sed 's#[$]HOME#\(remote.path)#g')
        out="\(base.path)/out.$$"
        /bin/sh -c "$script2" > "$out"; rc=$?
        sed 's#\(remoteFS.path)##g' "$out"; rm -f "$out"; exit $rc
        """
        try script.write(toFile: ssh, atomically: true, encoding: .utf8)
        chmod(ssh, 0o755)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root); unsetenv("FAKE_MODE") }

    var calls: [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    func files(in home: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("Library/Caches/agentsmate-paste").path)) ?? []
    }
    func paster() -> SamePathPaste { SamePathPaste(home: local, ssh: ssh, pathPrefix: localFS.path) }
    /// A path as the apps see it, in this Mac's real file system.
    func real(_ path: String) -> String { localFS.path + path }
}

final class SamePathPasteTests: XCTestCase {
    private func homes(remoteHome: String = "/Users/test") throws -> Homes {
        let h = try Homes(remoteVirtualHome: remoteHome)
        addTeardownBlock { h.cleanup() }
        return h
    }

    private func attributes(_ path: String) -> (mode: Int, owner: uid_t) {
        var info = stat(); lstat(path, &info)
        return (Int(info.st_mode & 0o7777), info.st_uid)
    }

    func testALocalPasteIsAPrivateFileWithTheImagesHash() throws {
        let h = try homes()
        let png = testPNG()
        let path = try h.paster().run(png: png, alias: nil, cancel: PasteCancel())
        XCTAssertTrue(path.hasPrefix("/Users/test/Library/Caches/agentsmate-paste/"))
        XCTAssertTrue(SamePathPaste.uuidFileName((path as NSString).lastPathComponent))
        XCTAssertEqual(attributes(h.real(path)).mode, 0o600)
        XCTAssertEqual(attributes((h.real(path) as NSString).deletingLastPathComponent).mode, 0o700)
        XCTAssertEqual(SamePathPaste.hex(try Data(contentsOf: URL(fileURLWithPath: h.real(path)))), SamePathPaste.hex(png))
        XCTAssertEqual(h.calls, [], "nothing goes to ssh for a local paste")
        XCTAssertEqual(h.files(in: h.local).count, 1, "no temporary file is left")
    }

    func testAnotherMacGetsTheSameBytesAtTheSamePathAfterAHomeCheck() throws {
        let h = try homes()
        let png = testPNG()
        let path = try h.paster().run(png: png, alias: "other-mac", cancel: PasteCancel())
        XCTAssertEqual(h.calls.count, 4, "home, write, read-back, and the final read-back")
        XCTAssertTrue(h.calls.allSatisfy { $0.hasPrefix("other-mac\t") })
        XCTAssertEqual(SamePathPaste.hex(try Data(contentsOf: URL(fileURLWithPath: h.real(path)))), SamePathPaste.hex(png))
        let there = h.remote.appendingPathComponent(String(path.dropFirst(h.virtualHome.count + 1)))
        XCTAssertEqual(SamePathPaste.hex(try Data(contentsOf: there)), SamePathPaste.hex(png), "the same bytes at the same path on the other Mac")
        XCTAssertEqual(h.files(in: h.remote).count, 1)
        XCTAssertEqual(attributes(there.path).mode, 0o600)
        XCTAssertEqual(attributes(there.deletingLastPathComponent().path).mode, 0o700)
    }

    func testDifferentHomesFailAndLeaveNothingBehind() throws {
        let h = try homes(remoteHome: "/Users/other")
        XCTAssertThrowsError(try h.paster().run(png: testPNG(), alias: "other-mac", cancel: PasteCancel())) {
            XCTAssertEqual($0 as? SamePathPaste.Failure, .homesDiffer)
        }
        XCTAssertEqual(h.files(in: h.local), [], "the local copy is removed")
        XCTAssertEqual(h.files(in: h.remote), [], "nothing was written there, in no other folder either")
        XCTAssertEqual(h.calls.count, 1, "the check stops before any write")
    }

    func testAFailedRemoteWriteRemovesTheLocalFile() throws {
        let h = try homes()
        setenv("FAKE_MODE", "failwrite", 1)
        XCTAssertThrowsError(try h.paster().run(png: testPNG(), alias: "other-mac", cancel: PasteCancel())) {
            XCTAssertEqual($0 as? SamePathPaste.Failure, .remoteFailed)
        }
        XCTAssertEqual(h.files(in: h.local), [])
    }

    func testACopyThatDoesNotReadBackIsNotPastedAndIsRemoved() throws {
        let h = try homes()
        setenv("FAKE_MODE", "corrupt", 1)
        XCTAssertThrowsError(try h.paster().run(png: testPNG(), alias: "other-mac", cancel: PasteCancel())) {
            XCTAssertEqual($0 as? SamePathPaste.Failure, .verifyFailed)
        }
        XCTAssertEqual(h.files(in: h.local), [])
        XCTAssertEqual(h.files(in: h.remote), [], "the remote file is removed as well")
    }

    func testAnUnreachableMacAndAnUnusableAliasFail() throws {
        let h = try homes()
        XCTAssertThrowsError(try h.paster().run(png: testPNG(), alias: "elsewhere", cancel: PasteCancel())) {
            XCTAssertEqual($0 as? SamePathPaste.Failure, .remoteHome)
        }
        for alias in ["me@other-mac", "-oProxyCommand=x", "a b", ""] {
            XCTAssertNil(h.paster().sshArguments(alias: alias, script: "x"), alias)
        }
        XCTAssertEqual(h.files(in: h.local), [])
    }

    func testTheLocalFileSwappedBeforeThePathIsPastedIsRefused() throws {
        let h = try homes()
        var paster = h.paster()
        paster.afterCopies = { path in
            unlink(path)
            symlink("/etc/hosts", path)
        }
        XCTAssertThrowsError(try paster.run(png: testPNG(), alias: nil, cancel: PasteCancel())) {
            XCTAssertEqual($0 as? SamePathPaste.Failure, .verifyFailed)
        }
        var paster2 = h.paster()
        paster2.afterCopies = { path in try? Data("other".utf8).write(to: URL(fileURLWithPath: path)) }
        XCTAssertThrowsError(try paster2.run(png: testPNG(), alias: nil, cancel: PasteCancel()))
    }

    func testFolderAttacksAreRefused() throws {
        let h = try homes()
        let folder = h.local.appendingPathComponent("Library/Caches/agentsmate-paste")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        XCTAssertThrowsError(try h.paster().localFolder(), "a folder anyone can read") { XCTAssertEqual($0 as? SamePathPaste.Failure, .folderUnsafe) }
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: h.root)
        XCTAssertThrowsError(try h.paster().localFolder(), "a symlink") { XCTAssertEqual($0 as? SamePathPaste.Failure, .folderUnsafe) }
        try FileManager.default.removeItem(at: folder)
        chmod(h.local.appendingPathComponent("Library/Caches").path, 0o777)
        XCTAssertThrowsError(try h.paster().localFolder(), "a parent anyone can write") { XCTAssertEqual($0 as? SamePathPaste.Failure, .folderUnsafe) }
        chmod(h.local.appendingPathComponent("Library/Caches").path, 0o755)
        let library = h.local.appendingPathComponent("Library")
        let moved = h.root.appendingPathComponent("real-library")
        try FileManager.default.moveItem(at: library, to: moved)
        try FileManager.default.createSymbolicLink(at: library, withDestinationURL: moved)
        XCTAssertThrowsError(try h.paster().localFolder(), "a linked parent") { XCTAssertEqual($0 as? SamePathPaste.Failure, .folderUnsafe) }
    }

    func testCancellingBeforeOrDuringACopyStopsItAndCleansUp() throws {
        let h = try homes()
        let early = PasteCancel(); early.cancel()
        XCTAssertThrowsError(try h.paster().run(png: testPNG(), alias: "other-mac", cancel: early)) { XCTAssertEqual($0 as? SamePathPaste.Failure, .cancelled) }
        XCTAssertEqual(h.calls, [])
        setenv("FAKE_MODE", "slow", 1)
        let cancel = PasteCancel()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { cancel.cancel() }
        let started = Date()
        XCTAssertThrowsError(try h.paster().run(png: testPNG(), alias: "other-mac", cancel: cancel)) { XCTAssertEqual($0 as? SamePathPaste.Failure, .cancelled) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "the ssh was ended, not waited for")
        XCTAssertEqual(h.files(in: h.local), [])
    }

    func testOldFilesAreCleanedButOnlyOurOwnUUIDNamedRegularFiles() throws {
        let h = try homes()
        let folder = try h.paster().localFolder()
        let old = UUID().uuidString.lowercased() + ".png", fresh = UUID().uuidString.lowercased() + ".png"
        let held = UUID().uuidString.lowercased() + ".png"
        for name in [old, fresh, held, "notes.txt", "UPPER.png"] { try Data("x".utf8).write(to: folder.appendingPathComponent(name)) }
        let target = folder.appendingPathComponent(UUID().uuidString.lowercased() + ".png")
        symlink("/etc/hosts", target.path)
        let ancient = [timeval(tv_sec: time(nil) - 3 * 86400, tv_usec: 0), timeval(tv_sec: time(nil) - 3 * 86400, tv_usec: 0)]
        for name in [old, held, "notes.txt"] { utimes(folder.appendingPathComponent(name).path, ancient) }
        lutimes(target.path, ancient)
        SamePathPaste.cleanLocal(folder: folder, now: Date(), holding: [held])
        let left = h.files(in: h.local)
        XCTAssertFalse(left.contains(old))
        XCTAssertTrue(left.contains(fresh) && left.contains(held) && left.contains("notes.txt") && left.contains("UPPER.png"))
        XCTAssertTrue(left.contains(target.lastPathComponent), "a link is not a regular file")
    }

    func testTheRemoteScriptNeverReplacesAndChecksBeforeLinking() {
        let script = SamePathPaste.writeScript(id: "0b5f3f0e-1111-2222-3333-444455556666", size: 12, hash: String(repeating: "a", count: 64))
        XCTAssertTrue(script.contains("umask 077") && script.contains("set -C") && script.contains("ln \"$t\" \"$n\""))
        XCTAssertFalse(script.contains("mv ") || script.contains("cp ") || script.contains("/tmp"))
        XCTAssertTrue(script.contains("stat -f %Lp \"$d\")\" = 700"))
        XCTAssertTrue(script.contains("-user \"$me\""))
    }

    func testMetadataDoesNotSurviveReEncoding() throws {
        let marked = testPNG(description: "SECRET-DESCRIPTION")
        XCTAssertNotNil(marked.range(of: Data("SECRET-DESCRIPTION".utf8)), "the fixture carries it")
        guard case .success(let clean) = RemoteImagePaste.pngData(marked) else { return XCTFail() }
        XCTAssertNil(clean.range(of: Data("SECRET-DESCRIPTION".utf8)))
        XCTAssertTrue(clean.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }
}
