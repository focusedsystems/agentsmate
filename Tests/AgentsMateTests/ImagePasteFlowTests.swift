import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import AgentsMate

@MainActor
private final class Rig {
    let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let homes: Homes
    var identity: AgentTerminalView.TerminalIdentity? = .init(pid: 100, generation: 1)
    var foreground: AgentTerminalView.Foreground? = .init(group: 200, leader: 200, leaderStart: 5)
    var sent: [[UInt8]] = []
    let board: NSPasteboard
    var uploads: [String] = []

    init(_ homes: Homes, mode: PasteMode, target: PasteTarget) {
        self.homes = homes
        board = NSPasteboard(name: NSPasteboard.Name("agentsmate.test." + UUID().uuidString))
        view.pasteboard = board
        view.sink = { [weak self] in self?.sent.append($0) }
        view.identityProvider = { [weak self] _ in self?.identity }
        view.foregroundProvider = { [weak self] _ in self?.foreground }
        view.samePath = homes.paster()
        view.pasteConfiguration = PasteConfiguration(mode: mode, target: target, generation: 1)
    }

    var typed: String { sent.map { String(decoding: $0, as: UTF8.self) }.joined() }

    func settle() async {
        for _ in 0..<3000 {
            if !view.pasteBusy, view.pasteQueue.isEmpty { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("the paste never finished")
    }

    func putImage(_ data: Data = testPNG()) {
        board.clearContents()
        board.setData(data, forType: .png)
    }
}

private func privateBoard() -> NSPasteboard {
    let board = NSPasteboard(name: NSPasteboard.Name("agentsmate.test." + UUID().uuidString))
    board.clearContents()
    return board
}

@MainActor
final class ImagePasteFlowTests: XCTestCase {
    private func homes() throws -> Homes {
        let h = try Homes()
        addTeardownBlock { h.cleanup() }
        return h
    }

    override func setUpWithError() throws { try requirePasteboardServer() }

    private let pathPattern = #"^'/Users/test/Library/Caches/agentsmate-paste/[0-9a-f-]{36}\.png' $"#

    // MARK: The laptop-to-desktop lane, first

    func testALaptopLaneThroughClaudeRemoteToTheDesktopGetsOnePathOnBothMacs() async throws {
        let h = try homes()
        let rig = Rig(h, mode: .client, target: .registryMac("other-mac"))
        rig.putImage()
        rig.view.paste(self)
        await rig.settle()
        XCTAssertNotNil(rig.typed.range(of: pathPattern, options: .regularExpression), rig.typed)
        XCTAssertFalse(rig.sent.contains([0x16]), "no Ctrl+V: no clipboard on either Mac is read")
        XCTAssertEqual(h.files(in: h.local).count, 1)
        XCTAssertEqual(h.files(in: h.remote).count, 1)
        XCTAssertEqual(Set(h.calls.map { $0.components(separatedBy: "\t")[0] }), ["other-mac"], "only the configured Mac was contacted")
        let name = try XCTUnwrap(h.files(in: h.local).first)
        XCTAssertEqual(h.files(in: h.remote), [name], "the same file name, so the same path")
    }

    func testAClientLocalLaneSavesHereAndContactsNoOne() async throws {
        let h = try homes()
        let rig = Rig(h, mode: .client, target: .thisMac)
        rig.putImage()
        rig.view.paste(self)
        await rig.settle()
        XCTAssertNotNil(rig.typed.range(of: pathPattern, options: .regularExpression))
        XCTAssertEqual(h.calls, [])
        XCTAssertEqual(h.files(in: h.remote), [])
        XCTAssertFalse(rig.sent.contains([0x16]))
    }

    func testAnUncertainTargetSendsNothingOnAnyMacAndSaysSo() async throws {
        for mode in [PasteMode.client, .hub, .broken] {
            let h = try homes()
            let rig = Rig(h, mode: mode, target: .uncertain)
            rig.putImage()
            rig.view.paste(self)
            await rig.settle()
            XCTAssertTrue(rig.sent.isEmpty, "\(mode)")
            XCTAssertNotNil(rig.view.noticeText, "\(mode)")
            XCTAssertEqual(h.calls, [])
            XCTAssertEqual(h.files(in: h.local), [])
        }
    }

    // MARK: Hub, no registry and broken registry

    func testTheHubKeepsCtrlVForItsOwnLanes() async throws {
        for mode in [PasteMode.hub, .broken] {
            let rig = Rig(try homes(), mode: mode, target: .thisMac)
            rig.putImage()
            rig.view.paste(self)
            await rig.settle()
            XCTAssertEqual(rig.sent, [[0x16]], "\(mode)")
            XCTAssertEqual(rig.homes.files(in: rig.homes.local), [])
        }
    }

    func testTheHubUsesTheSamePathCopyForAnotherMacAndNeverFallsBackToCtrlV() async throws {
        let h = try homes()
        let rig = Rig(h, mode: .hub, target: .registryMac("other-mac"))
        rig.putImage()
        rig.view.paste(self)
        await rig.settle()
        XCTAssertNotNil(rig.typed.range(of: pathPattern, options: .regularExpression))
        let failing = try homes()
        setenv("FAKE_MODE", "failwrite", 1)
        let rig2 = Rig(failing, mode: .hub, target: .registryMac("other-mac"))
        rig2.putImage()
        rig2.view.paste(self)
        await rig2.settle()
        XCTAssertTrue(rig2.sent.isEmpty, "a failed copy is a message, never Ctrl+V")
        XCTAssertEqual(rig2.view.noticeText, SamePathPaste.Failure.remoteFailed.message)
    }

    func testNoRegistryBehavesAsBefore() async throws {
        let h = try homes()
        let local = Rig(h, mode: .legacy, target: .uncertain)
        local.putImage()
        local.view.paste(self)
        await local.settle()
        XCTAssertEqual(local.sent, [[0x16]])
        XCTAssertEqual(h.calls, [])
        XCTAssertEqual(h.files(in: h.local), [])
        let remote = Rig(h, mode: .legacy, target: .uncertain)
        remote.view.remoteHost = "far-mac"
        let uploaded = ["/remote/a b.png"]
        remote.view.imageUploader = { _, host in host == "far-mac" ? .uploaded(uploaded[0]) : .failed("x") }
        remote.putImage()
        remote.view.paste(self)
        await remote.settle()
        XCTAssertEqual(remote.typed, "'/remote/a b.png' ")
        let failing = Rig(h, mode: .legacy, target: .uncertain)
        failing.view.remoteHost = "far-mac"
        failing.view.imageUploader = { _, _ in .failed("x") }
        failing.putImage()
        failing.view.paste(self)
        await failing.settle()
        XCTAssertEqual(failing.sent, [[0x16]], "as before")
        XCTAssertEqual(h.files(in: h.local), [], "no new files without a registry")
    }

    func testAPhysicalCtrlVOnlyGoesToTheProgramOrTheConfiguredOtherMac() throws {
        let h = try homes()
        func intercepts(_ mode: PasteMode, _ target: PasteTarget, host: String? = nil) -> Bool {
            let rig = Rig(h, mode: mode, target: target)
            rig.view.remoteHost = host
            rig.putImage()
            let taken = rig.view.pasteImageIfNeeded(keystroke: true)
            rig.view.cancelPaste()
            return taken
        }
        XCTAssertFalse(intercepts(.hub, .thisMac))
        XCTAssertFalse(intercepts(.client, .thisMac))
        XCTAssertTrue(intercepts(.client, .registryMac("other-mac")))
        XCTAssertTrue(intercepts(.hub, .registryMac("other-mac")))
        XCTAssertTrue(intercepts(.client, .uncertain), "a message instead of Ctrl+V")
        XCTAssertFalse(intercepts(.legacy, .uncertain))
        XCTAssertTrue(intercepts(.legacy, .uncertain, host: "far-mac"), "as before")
        // Text, files or nothing: the key reaches the program in every kind of lane.
        for (mode, target) in [(PasteMode.client, PasteTarget.uncertain), (.client, .registryMac("other-mac")), (.hub, .uncertain), (.hub, .registryMac("other-mac")), (.broken, .uncertain)] {
            for fill in 0..<3 {
                let rig = Rig(h, mode: mode, target: target)
                rig.board.clearContents()
                if fill == 0 { rig.board.setString("text", forType: .string) }
                if fill == 1 { rig.board.writeObjects([URL(fileURLWithPath: "/tmp/x.txt") as NSURL]) }
                XCTAssertFalse(rig.view.pasteImageIfNeeded(keystroke: true), "\(mode) \(target) \(fill)")
                XCTAssertNil(rig.view.noticeText)
            }
        }
    }

    // MARK: Binding

    func testATerminalChangeMidCopyPastesNothingAndRemovesTheCopy() async throws {
        let h = try homes()
        let rig = Rig(h, mode: .client, target: .registryMac("other-mac"))
        var paster = h.paster()
        paster.afterCopies = { [rig] _ in DispatchQueue.main.sync { rig.identity = .init(pid: 555, generation: 1) } }
        rig.view.samePath = paster
        rig.putImage()
        rig.view.paste(self)
        await rig.settle()
        XCTAssertTrue(rig.sent.isEmpty)
        XCTAssertEqual(h.files(in: h.local), [], "the copies made for it are removed")
        XCTAssertEqual(h.files(in: h.remote), [])
    }

    func testARestartOrATargetChangeMidCopyPastesNothing() async throws {
        for change in 0..<2 {
            let h = try homes()
            let rig = Rig(h, mode: .client, target: .registryMac("other-mac"))
            var paster = h.paster()
            paster.afterCopies = { [rig] _ in
                DispatchQueue.main.sync {
                    if change == 0 { rig.identity = .init(pid: 100, generation: 2) }
                    else { rig.view.pasteConfiguration = PasteConfiguration(mode: .client, target: .registryMac("far-mac"), generation: 1) }
                }
            }
            rig.view.samePath = paster
            rig.putImage()
            rig.view.paste(self)
            await rig.settle()
            XCTAssertTrue(rig.sent.isEmpty, "change \(change)")
            XCTAssertEqual(h.files(in: h.local), [])
        }
    }

    func testAProgramTakingTheTerminalDuringACopyGetsNoPath() async throws {
        let h = try homes()
        let rig = Rig(h, mode: .client, target: .registryMac("other-mac"))
        var paster = h.paster()
        paster.afterCopies = { [rig] _ in DispatchQueue.main.sync { rig.foreground = .init(group: 300, leader: 300, leaderStart: 9) } }
        rig.view.samePath = paster
        rig.putImage()
        rig.view.paste(self)
        await rig.settle()
        XCTAssertTrue(rig.sent.isEmpty, "a password prompt or another program must not get the path")
        XCTAssertEqual(h.files(in: h.local), [])
    }

    func testTooManyWaitingPastesAreDropped() async throws {
        let rig = Rig(try homes(), mode: .hub, target: .thisMac)
        rig.view.pasteBusy = true
        for i in 0..<10 { rig.board.clearContents(); rig.board.setString("t\(i)", forType: .string); rig.view.paste(self) }
        XCTAssertEqual(rig.view.pasteQueue.count, 8)
        rig.view.cancelPaste()
    }

    func testACancelledPasteTypesNothing() async throws {
        let h = try homes()
        setenv("FAKE_MODE", "slow", 1)
        let rig = Rig(h, mode: .client, target: .registryMac("other-mac"))
        rig.putImage()
        rig.view.paste(self)
        try await Task.sleep(nanoseconds: 700_000_000)
        rig.view.cancelPaste(announce: true)
        await rig.settle()
        XCTAssertTrue(rig.sent.isEmpty)
        XCTAssertEqual(h.files(in: h.local), [])
    }

    func testPastesArriveInOrderAndReturnIsNeverPressed() async throws {
        let h = try homes()
        let rig = Rig(h, mode: .client, target: .registryMac("other-mac"))
        rig.putImage()
        rig.view.paste(self)
        rig.board.clearContents()
        rig.board.setString("after", forType: .string)
        rig.view.paste(self)
        XCTAssertTrue(rig.sent.isEmpty, "the text waits for the image")
        await rig.settle()
        XCTAssertNotNil(rig.typed.range(of: #"agentsmate-paste/[0-9a-f-]{36}\.png' after$"#, options: .regularExpression), rig.typed)
        XCTAssertFalse(rig.sent.contains { $0.contains(0x0d) || $0.contains(0x0a) })
    }

    func testPlainAndRichTextPasteAsBeforeInEveryMode() async throws {
        for mode in [PasteMode.legacy, .broken, .client, .hub] {
            for target in [PasteTarget.thisMac, .uncertain, .registryMac("other-mac")] {
                let rig = Rig(try homes(), mode: mode, target: target)
                rig.board.clearContents()
                rig.board.setString("hello", forType: .string)
                rig.board.setData(Data("{\\rtf1 hello}".utf8), forType: .rtf)
                rig.view.paste(self)
                await rig.settle()
                XCTAssertEqual(rig.typed, "hello", "\(mode) \(target)")
                XCTAssertEqual(rig.homes.calls, [])
            }
        }
    }

    // MARK: Images and files

    func testBadImagesAreRefusedBeforeAnythingIsWritten() async throws {
        let h = try homes()
        let rig = Rig(h, mode: .client, target: .registryMac("other-mac"))
        rig.putImage(testPNG(width: 17_000, height: 1))
        rig.view.paste(self)
        await rig.settle()
        XCTAssertEqual(rig.view.noticeText, "That image is too large to send.")
        rig.putImage(Data("not an image".utf8))
        rig.view.paste(self)
        await rig.settle()
        XCTAssertEqual(rig.view.noticeText, "The image could not be read.")
        XCTAssertTrue(rig.sent.isEmpty)
        XCTAssertEqual(h.files(in: h.local), [])
        XCTAssertEqual(h.calls, [])
    }

    func testTooManyBytesAreRefusedWithoutDecoding() {
        let board = privateBoard()
        board.setData(Data(count: RemoteImagePaste.maximumSourceBytes + 1), forType: .png)
        XCTAssertEqual(RemoteImagePaste.copyImageData(from: board), .failure(.tooLarge))
        XCTAssertEqual(RemoteImagePaste.pngData(Data(count: RemoteImagePaste.maximumSourceBytes + 1)), .failure(.tooLarge))
    }

    private func imageFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("My Shot.png")
        try testPNG(description: "SECRET-NAME").write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return url
    }

    func testAnImageFileIsSentAsAnImageNeverAsTheFileOrItsName() async throws {
        let h = try homes()
        let rig = Rig(h, mode: .client, target: .registryMac("other-mac"))
        rig.board.clearContents()
        rig.board.writeObjects([try imageFile() as NSURL])
        rig.view.paste(self)
        await rig.settle()
        XCTAssertNotNil(rig.typed.range(of: pathPattern, options: .regularExpression))
        XCTAssertFalse(rig.typed.contains("Shot"))
        let stored = try Data(contentsOf: h.remote.appendingPathComponent("Library/Caches/agentsmate-paste/" + XCTUnwrap(h.files(in: h.remote).first)))
        XCTAssertNil(stored.range(of: Data("SECRET-NAME".utf8)), "metadata is gone")
    }

    func testAnImageFileReplacedWhileItsPasteWaitsIsNeverSent() async throws {
        for viaPasteFiles in [false, true] {
            let h = try homes()
            let rig = Rig(h, mode: .client, target: .registryMac("other-mac"))
            let url = try imageFile()
            rig.board.clearContents()
            rig.board.writeObjects([url as NSURL])
            rig.view.pasteBusy = true
            if viaPasteFiles { rig.view.pasteFiles([url.path]) } else { rig.view.paste(self) }
            XCTAssertEqual(rig.view.pasteQueue.count, 1)
            try await Task.sleep(nanoseconds: 600_000_000)
            try FileManager.default.removeItem(at: url)
            try testPNG(width: 9, height: 9).write(to: url)
            rig.view.finishPaste()
            await rig.settle()
            let stored = try XCTUnwrap(h.files(in: h.remote).first)
            let data = try Data(contentsOf: h.remote.appendingPathComponent("Library/Caches/agentsmate-paste/" + stored))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 4, "the file chosen at paste time, not its replacement (\(viaPasteFiles))")
        }
    }

    func testOtherFilesAreNeverUploadedAndTypeTheirLocalPath() async throws {
        let h = try homes()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("am-\(UUID().uuidString).txt")
        try "x".write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        for target in [PasteTarget.registryMac("other-mac"), .uncertain, .thisMac] {
            let rig = Rig(h, mode: .client, target: target)
            rig.board.clearContents()
            rig.board.writeObjects([url as NSURL])
            rig.view.paste(self)
            await rig.settle()
            XCTAssertEqual(rig.typed, "'\(url.path)' ", "\(target)")
            XCTAssertNil(rig.view.noticeText)
        }
        XCTAssertEqual(h.calls, [])
    }

    func testADroppedFileUsesTheSameRules() async throws {
        let h = try homes()
        let rig = Rig(h, mode: .client, target: .uncertain)
        rig.view.pasteFiles(["/tmp/a b.txt", "/tmp/c.png"])
        await rig.settle()
        XCTAssertEqual(rig.typed, "'/tmp/a b.txt' '/tmp/c.png' ")
    }

    func testAPromisedImageIsReported() async throws {
        let rig = Rig(try homes(), mode: .hub, target: .thisMac)
        rig.board.clearContents()
        rig.board.setData(Data(), forType: NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"))
        XCTAssertEqual(PasteContent(rig.board), .promisedImage)
        rig.view.paste(self)
        await rig.settle()
        XCTAssertTrue(rig.sent.isEmpty)
        XCTAssertNotNil(rig.view.noticeText)
    }

    private func imageFileOnBoard() throws -> URL { try imageFile() }

    // MARK: The clipboard rule

    func testPNGOnlyAndTIFFOnlyAreImages() {
        var board = privateBoard(); board.setData(testPNG(), forType: .png)
        XCTAssertEqual(PasteContent(board), .image)
        board = privateBoard(); board.setData(NSBitmapImageRep(data: testPNG())!.tiffRepresentation!, forType: .tiff)
        XCTAssertEqual(PasteContent(board), .image)
    }

    func testAnImageWithEmptyOrBlankTextIsAnImage() {
        let board = privateBoard(); board.setData(testPNG(), forType: .png)
        board.setString("", forType: .string)
        XCTAssertEqual(PasteContent(board), .image)
        board.setString("  \n ", forType: .string)
        XCTAssertEqual(PasteContent(board), .image)
    }

    func testAnImageWithItsOwnNameOrAddressIsAnImageButOtherTextWins() {
        for label in ["Screenshot 2026-11-28 at 10.00.00.png", "https://example.test/pics/cat.JPG", "/tmp/shot.heic", "file:///tmp/a%20b.png"] {
            let board = privateBoard(); board.setData(testPNG(), forType: .png); board.setString(label, forType: .string)
            XCTAssertEqual(PasteContent(board), .image, label)
        }
        for text in ["hello", "see https://example.test/page", "shot.png\nand more", "notes about shot.png today"] {
            let board = privateBoard(); board.setData(testPNG(), forType: .png); board.setString(text, forType: .string)
            XCTAssertEqual(PasteContent(board), .text(text), text)
        }
    }

    func testRichTextStaysTextEvenWithAnImageName() {
        let board = privateBoard(); board.setData(testPNG(), forType: .png)
        board.setString("shot.png", forType: .string)
        board.setData(Data("{\\rtf1 shot.png}".utf8), forType: .rtf)
        XCTAssertEqual(PasteContent(board), .text("shot.png"))
    }

    func testAnImageWithAWebAddressAloneIsAnImage() {
        let board = privateBoard(); board.setData(testPNG(), forType: .png)
        board.setData(Data("https://example.test/a".utf8), forType: .URL)
        XCTAssertEqual(PasteContent(board), .image)
    }

    func testFileURLsAreEitherUsedOrIgnoredByWhetherTheyExist() throws {
        let image = try imageFile()
        var board = privateBoard(); board.writeObjects([image as NSURL])
        XCTAssertEqual(PasteContent(board), .files([image.path]), "a file alone is its path; nothing is looked at")
        board = privateBoard(); board.setData(testPNG(), forType: .tiff); board.writeObjects([image as NSURL])
        XCTAssertEqual(PasteContent(board), .imageFile(image.path), "with its icon beside it, an existing image file is an image file")
        let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).png")
        board = privateBoard(); board.setData(testPNG(), forType: .png)
        board.writeObjects([missing as NSURL])
        XCTAssertEqual(PasteContent(board), .image, "a missing file does not hide the image")
        board = privateBoard(); board.writeObjects([missing as NSURL])
        XCTAssertEqual(PasteContent(board), .files([missing.path]), "no file is looked at when there is no image beside it")
        let gone = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).txt")
        board = privateBoard(); board.writeObjects([gone as NSURL])
        XCTAssertEqual(PasteContent(board), .files([gone.path]))
        let text = FileManager.default.temporaryDirectory.appendingPathComponent("am-\(UUID().uuidString).txt")
        try "x".write(to: text, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: text) }
        board = privateBoard(); board.setData(testPNG(), forType: .png); board.writeObjects([text as NSURL])
        XCTAssertEqual(PasteContent(board), .files([text.path]), "a file's icon does not turn it into an image")
    }


}
