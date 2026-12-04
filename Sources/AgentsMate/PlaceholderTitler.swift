import Foundation
import AgentsMateStatus

/// The one-time title for a placeholder row, from a small model: one non-interactive `claude -p` call per session,
/// a few hundred tokens in and a dozen out. Any failure gives nothing and the caller uses ``PlaceholderName``'s own
/// first-sentence title, so a row is always named.
enum PlaceholderTitler {
    static let model = "claude-haiku-5-5"
    static let timeout: TimeInterval = 20
    /// The most words the model's title may have after the dot.
    static let maximumTitleWords = 6

    static func prompt(area: String?, request: String) -> String {
        let place = area.flatMap { $0.isEmpty ? nil : $0 } ?? "none"
        return """
        Name a coding-agent session. Area: \(place). The session's own summary or first request is between the lines.
        ---
        \(String(request.prefix(600)))
        ---
        Reply with one line only, exactly "Area · Short Task Title": the area, then " · ", then at most \(maximumTitleWords) words \
        in Title Case saying what the session is doing. No quotes, no full stop, nothing else.
        """
    }

    /// The model's reply when it has the required form, else nil. The area, when there is one, is always the given one.
    static func clean(_ output: String, area: String?) -> String? {
        guard let line = output.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty }) else { return nil }
        let flat = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`*. "))
        let task: String
        if let dot = flat.range(of: " · ") {
            task = String(flat[dot.upperBound...])
        } else if area?.isEmpty ?? true {
            task = flat
        } else {
            return nil
        }
        let words = task.split(whereSeparator: \.isWhitespace)
        guard (1...maximumTitleWords).contains(words.count) else { return nil }
        return PlaceholderName.compose(area: area, title: words.joined(separator: " "))
    }

    /// Run `executable leading… <prompt>` and read what it prints, giving up after `timeout`. Nothing else is run.
    static func run(executable: URL, leading: [String], prompt: String, timeout: TimeInterval = timeout) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = leading + [prompt]
                var environment = AgentLaneSession.scrubbed(ProcessInfo.processInfo.environment)
                environment.removeValue(forKey: "AGENTSMATE_LANE")
                process.environment = environment
                let out = Pipe()
                process.standardOutput = out
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch { return continuation.resume(returning: nil) }
                let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                timer.cancel()
                continuation.resume(returning: process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil)
            }
        }
    }

    /// The default generator: Haiku through the installed `claude`, or the app's own command.
    static func generator(command: [String]?) -> @Sendable (String?, String) async -> String? {
        return { area, request in
            let text = prompt(area: area, request: request)
            let output: String?
            if let command, let first = command.first {
                output = await run(executable: URL(fileURLWithPath: first), leading: Array(command.dropFirst()), prompt: text)
            } else if let binary = ClaudeBinary.locate() {
                output = await run(executable: binary, leading: ["-p", "--model", model], prompt: text)
            } else {
                output = nil
            }
            return output.flatMap { clean($0, area: area) }
        }
    }
}
