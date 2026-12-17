import Foundation

/// Names a Codex thread so that a Codex already running it shows the name too.
///
/// A line written to Codex's name index is what a later read of the index finds, but a Codex that has the
/// thread open keeps the name it loaded, in its footer and its own database. Codex's app-server daemon is
/// the supported way in: `thread/name/set` sent to it updates the database, the index and every live
/// client at once. When no daemon is listening, the index line is all that can be written.
public enum CodexThreadRename {
    public enum Outcome: Equatable, Sendable {
        /// The daemon took it, so a running Codex shows it now.
        case live
        /// Only the name index has it: a Codex that has the thread open shows it once it opens it again.
        case indexOnly
        case failed
    }

    /// The daemon's control socket: `$CODEX_HOME/app-server-control/app-server-control.sock`, which Codex
    /// makes a link to the socket itself. Nil when it is not there.
    public static func controlSocket(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let home = SessionTitle.codexIndex(environment: environment).deletingLastPathComponent()
        let link = home.appendingPathComponent("app-server-control/app-server-control.sock").path
        let resolved = (try? FileManager.default.destinationOfSymbolicLink(atPath: link)).map { target -> String in
            target.hasPrefix("/") ? target : ((link as NSString).deletingLastPathComponent as NSString).appendingPathComponent(target)
        } ?? link
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return resolved
    }

    /// Name the thread: through the daemon when one answers, else as a line in the name index. Blocks for at
    /// most `timeout` seconds; call it off the main thread.
    public static func rename(thread: String, to name: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                              timeout: TimeInterval = 5) -> Outcome {
        let clean = cleanName(name)
        guard SessionTitle.isThreadID(thread), !clean.isEmpty else { return .failed }
        if let socket = controlSocket(environment: environment),
           setName(socket: socket, thread: thread.lowercased(), name: clean, timeout: timeout) {
            return .live
        }
        return SessionTitle.renameCodexThread(id: thread, to: clean, index: SessionTitle.codexIndex(environment: environment))
            ? .indexOnly : .failed
    }

    static func cleanName(_ name: String) -> String {
        String(String(String.UnicodeScalarView(name.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : $0
        })).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200))
    }

    /// One `thread/name/set` on the daemon's socket, which speaks JSON-RPC over a WebSocket. True only when it
    /// answered that request without an error.
    static func setName(socket path: String, thread: String, name: String, timeout: TimeInterval) -> Bool {
        guard let connection = WebSocketOverUnix(path: path, timeout: timeout) else { return false }
        defer { connection.close() }
        guard connection.request(id: 1, method: "initialize",
                                 params: ["clientInfo": ["name": "agentsmate", "version": "1"]]) != nil else { return false }
        guard connection.send(json: ["method": "initialized"]) else { return false }
        guard let reply = connection.request(id: 2, method: "thread/name/set", params: ["threadId": thread, "name": name]) else { return false }
        return reply["error"] == nil && reply["result"] != nil
    }
}

/// The least of a WebSocket client that the daemon's socket needs: the upgrade, masked text frames out,
/// text frames in, pings answered. Every read and write is bounded by the timeout.
final class WebSocketOverUnix {
    private let fd: Int32
    private let deadline: Date

    init?(path: String, timeout: TimeInterval) {
        deadline = Date().addingTimeInterval(timeout)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        self.fd = fd
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { Darwin.close(fd); return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
            raw[bytes.count] = 0
        }
        var wait = timeval(tv_sec: Int(max(1, timeout)), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0, upgrade() else { Darwin.close(fd); return nil }
    }

    func close() { Darwin.close(fd) }

    private func write(_ data: Data) -> Bool {
        var offset = 0
        while offset < data.count {
            guard Date() < deadline else { return false }
            let sent = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + offset, data.count - offset, 0) }
            guard sent > 0 else { return false }
            offset += sent
        }
        return true
    }

    private func read(_ count: Int) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(max(count, 1), 65536))
        while data.count < count {
            guard Date() < deadline else { return nil }
            let got = recv(fd, &buffer, min(buffer.count, count - data.count), 0)
            guard got > 0 else { return nil }
            data.append(contentsOf: buffer[0..<got])
        }
        return data
    }

    private func upgrade() -> Bool {
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let request = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        guard write(Data(request.utf8)) else { return false }
        var headers = Data()
        while !headers.ends(with: Data("\r\n\r\n".utf8)) {
            guard headers.count < 16384, let byte = read(1) else { return false }
            headers.append(byte)
        }
        return String(decoding: headers, as: UTF8.self).hasPrefix("HTTP/1.1 101")
    }

    private func frame(_ payload: Data, opcode: UInt8) -> Data {
        var out = Data([0x80 | opcode])
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        switch payload.count {
        case ..<126: out.append(0x80 | UInt8(payload.count))
        case ..<65536: out.append(0x80 | 126); out.append(UInt8(payload.count >> 8)); out.append(UInt8(payload.count & 0xFF))
        default:
            out.append(0x80 | 127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(payload.count) >> UInt64(shift)) & 0xFF)) }
        }
        out.append(contentsOf: mask)
        out.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        return out
    }

    func send(json: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return false }
        return write(frame(data, opcode: 1))
    }

    /// The next whole text message, answering pings on the way.
    private func receive() -> Data? {
        var message = Data()
        while true {
            guard let head = read(2) else { return nil }
            let first = head[head.startIndex], second = head[head.startIndex + 1]
            guard second & 0x80 == 0 else { return nil }
            var size = Int(second & 0x7F)
            if size == 126 {
                guard let more = read(2) else { return nil }
                size = Int(more[more.startIndex]) << 8 | Int(more[more.startIndex + 1])
            } else if size == 127 {
                guard let more = read(8) else { return nil }
                size = more.reduce(0) { $0 << 8 | Int($1) }
            }
            guard size <= 16 << 20, let payload = size == 0 ? Data() : read(size) else { return nil }
            switch first & 0x0F {
            case 9: guard write(frame(payload, opcode: 10)) else { return nil }
            case 8: return nil
            case 0, 1:
                message.append(payload)
                if first & 0x80 != 0 { return message }
            default: break
            }
        }
    }

    /// Send a request and wait for the reply with its id; notifications in between are skipped.
    func request(id: Int, method: String, params: [String: Any]) -> [String: Any]? {
        guard send(json: ["id": id, "method": method, "params": params]) else { return nil }
        while let data = receive() {
            guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if (reply["id"] as? Int) == id { return reply }
        }
        return nil
    }
}

private extension Data {
    func ends(with suffix: Data) -> Bool { count >= suffix.count && self.suffix(suffix.count) == suffix }
}
