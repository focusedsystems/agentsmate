import AppKit
import AgentsMateStatus
import os
import ImageIO
import UniformTypeIdentifiers

/// Reading and preparing a pasted image, and the old upload kept for a Mac
/// with no hosts registry, where images paste as they always did. Otherwise a
/// pasted image becomes a file whose path is typed; see ``SamePathPaste``.
enum RemoteImagePaste {
    enum Outcome: Equatable {
        case uploaded(String)
        case failed(String)
    }

    /// Limits applied before an image is decoded, converted or sent.
    static let maximumSourceBytes = 32 << 20
    static let maximumPixels = 64_000_000
    static let maximumSide = 16_384
    static let maximumPNGBytes = 32 << 20
    /// The most the other Mac may print back.
    static let maximumReply = 4096

    enum Failure: Error, Equatable {
        case tooLarge, unreadable, notAnImage, changed
    }

    /// What to say when an image cannot be used, for the terminal's own notice.
    static func message(for failure: Failure) -> String {
        switch failure {
        case .tooLarge: "That image is too large to send."
        case .unreadable: "The image could not be read."
        case .notAnImage: "That file is not an image."
        case .changed: "The file changed while it was being read, so it was not sent."
        }
    }

    /// The image on `pasteboard`, copied now: PNG, else TIFF, else any other
    /// image type it holds. Nothing is decoded here.
    static func copyImageData(from pasteboard: NSPasteboard) -> Result<Data, Failure> {
        let types = PasteContent.imageTypes(pasteboard)
        let ordered = [NSPasteboard.PasteboardType.png, .tiff].filter(types.contains) + types.filter { $0 != .png && $0 != .tiff }
        for type in ordered {
            guard let data = pasteboard.data(forType: type), !data.isEmpty else { continue }
            return data.count > maximumSourceBytes ? .failure(.tooLarge) : .success(data)
        }
        return .failure(.unreadable)
    }

    /// Which file a paste meant: where it is, its size and when it was changed.
    struct FileIdentity: Equatable, Sendable {
        var device: Int64, inode: UInt64, size: Int64, modified: Int64

        init?(_ info: stat) {
            guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            device = Int64(info.st_dev); inode = UInt64(info.st_ino); size = Int64(info.st_size)
            modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        }

        /// The identity of a regular file, not following a link; nil otherwise.
        static func of(_ path: String) -> FileIdentity? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return FileIdentity(info)
        }
    }

    /// An image file's bytes. Opened without following a link, accepted only
    /// as the regular file that was chosen (same device, inode, size and
    /// time), of a sensible size, and read from that open file. Run off the
    /// main thread.
    static func readImageFile(_ path: String, expected: FileIdentity?) -> Result<Data, Failure> {
        guard PasteContent.isImageFile(URL(fileURLWithPath: path)) else { return .failure(.notAnImage) }
        guard let expected else { return .failure(.unreadable) }
        guard expected.size <= Int64(maximumSourceBytes) else { return .failure(.tooLarge) }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return .failure(.unreadable) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, let opened = FileIdentity(info) else { return .failure(.unreadable) }
        guard opened == expected else { return .failure(.changed) }
        var data = Data(capacity: Int(opened.size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { return .failure(.unreadable) }
            if n == 0 { break }
            data.append(buffer, count: n)
            if data.count > maximumSourceBytes || Int64(data.count) > opened.size { return .failure(.changed) }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, FileIdentity(after) == opened, Int64(data.count) == opened.size else { return .failure(.changed) }
        return .success(data)
    }

    /// A plain PNG for `data`, without metadata. The pixel size is read from the header and
    /// capped before anything is decoded. Run off the main thread.
    static func pngData(_ data: Data) -> Result<Data, Failure> {
        guard data.count <= maximumSourceBytes else { return .failure(.tooLarge) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else {
            return .failure(.unreadable)
        }
        guard width <= maximumSide, height <= maximumSide, width * height <= maximumPixels else { return .failure(.tooLarge) }
        // Always re-encoded, so no metadata survives and the original bytes never leave.
        // Drawn upright, so a photo's orientation is applied before the metadata is dropped.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(width, height)]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return .failure(.unreadable) }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            return .failure(.unreadable)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return .failure(.unreadable) }
        return output.length > maximumPNGBytes ? .failure(.tooLarge) : .success(output as Data)
    }

    /// The folder on the other Mac, under its user's caches, and how long a
    /// pasted image is kept there.
    static let remoteFolder = "Library/Caches/agentsmate-paste"
    static let keepDays = 1
    static let connectTimeout = 5
    static let uploadTimeout: TimeInterval = 30

    /// The ssh command that writes standard input to `fileName` in the
    /// private folder, prunes old files, and prints the file's full path.
    /// Nil when the host or file name cannot be passed safely.
    static func uploadCommand(host: String, fileName: String, ssh: String = "/usr/bin/ssh") -> (executable: String, arguments: [String])? {
        guard AgentSessionStop.isValidHost(host), isSafeFileName(fileName) else { return nil }
        let script = [
            "umask 077",
            "d=\"$HOME/\(remoteFolder)\"",
            "mkdir -p \"$d\" && chmod 700 \"$d\"",
            "find \"$d\" -type f -name '*.png' -mtime +\(keepDays) -delete 2>/dev/null",
            "cat > \"$d/\(fileName)\" && printf '%s\\n' \"$d/\(fileName)\"",
        ].joined(separator: "; ")
        return (ssh, ["-o", "BatchMode=yes", "-o", "ConnectTimeout=\(connectTimeout)", "-T", "--", host, script])
    }

    /// A UUID and `.png`, so nothing in the name needs quoting.
    static func isSafeFileName(_ name: String) -> Bool {
        guard name.hasSuffix(".png"), UUID(uuidString: String(name.dropLast(4))) != nil else { return false }
        return true
    }

    /// The path the other Mac printed, when it is the file just written.
    static func remotePath(fromOutput output: String, fileName: String) -> String? {
        let line = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("/"), line.hasSuffix("/" + fileName), !line.contains("\n"),
              !line.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return line
    }

    /// Sends `png` to `host`. Runs ssh off the main thread and gives up after
    /// ``uploadTimeout``; never throws.
    static func upload(png: Data, host: String) async -> Outcome {
        let fileName = UUID().uuidString.lowercased() + ".png"
        guard let command = uploadCommand(host: host, fileName: fileName) else { return .failed("the host cannot be used") }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runUpload(command, png: png, fileName: fileName))
            }
        }
    }

    static func runUpload(_ command: (executable: String, arguments: [String]), png: Data, fileName: String) -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A write to a pipe whose reader has gone must fail, not raise SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch { return .failed("ssh did not start") }
        // Written beside the read, so a reply can never fill the pipe.
        let writer = input.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async {
            try? writer.write(contentsOf: png)
            try? writer.close()
        }
        // Ends only this ssh, when the reply is too long or it runs out of time.
        guard let reply = BoundedProcessOutput.read(process, from: output, limit: maximumReply, timeout: uploadTimeout) else {
            return .failed("the other Mac sent an unexpected reply")
        }
        guard process.terminationStatus == 0 else { return .failed("ssh ended with status \(process.terminationStatus)") }
        guard let path = remotePath(fromOutput: String(decoding: reply, as: UTF8.self), fileName: fileName) else {
            return .failed("the other Mac did not report the saved file")
        }
        return .uploaded(path)
    }

    private static let logger = Logger(subsystem: "systems.focused.agentsmate", category: "remote-image-paste")
    static func log(_ message: String) { logger.error("\(message, privacy: .public)") }
}
