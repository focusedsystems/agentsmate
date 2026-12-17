import Foundation
import AgentsMateStatus

/// Typing Codex's own `/rename <name>` into the tmux pane a Codex row's chat is open in, so the chat already on
/// screen shows the name. It is the route of last resort: a name goes through Codex's daemon when one runs, which
/// cannot answer anything on screen, and this is used only for a Codex that is not reached that way.
///
/// Nothing is typed unless the pane is the one the row was matched to, runs Codex in front, is not in copy mode,
/// and Codex is idle (no turn running, by the pane and by the row's status) with its input box empty (its
/// placeholder counts as empty): no text, no approval, question, menu or popup, not in vim's normal mode. Codex
/// asks for approval only during a turn, so an idle Codex has nothing on screen a key could answer.
///
/// The command goes in as one bracketed paste, which Codex takes whole into the input box or, when a dialog has
/// the screen, drops whole. The paste and the one Return are each sent by tmux itself only if, at that instant, the
/// pane's cursor is where the input box puts it (`if-shell -F`, which tmux decides without reading anything new
/// from the pane in between). Return is sent at most once, and only after the screen was read again and the box
/// held exactly the command with nothing else changed. When anything is off, no Return is sent; the command is
/// taken back out only if the box holds exactly it, and otherwise nothing is touched.
enum CodexPaneRename {
    /// What the pane is waiting for before the name can be typed.
    enum Wait: Equatable, Sendable {
        /// A turn is running.
        case busy
        /// The pane is in tmux's copy or another mode.
        case copyMode
        /// Another program than Codex is in front of the pane.
        case otherProgram
        /// Codex shows something other than its input box: an approval, a question or a menu.
        case dialog
        /// Text is typed in Codex's input box.
        case typed
        /// Codex's input box is in vim's normal mode.
        case vimNormal
        /// The pane does not take a paste as one piece.
        case noBracketedPaste
        /// The pane is gone, or holds another program than the one matched.
        case paneChanged
        /// The screen could not be read, or changed in a way that is not understood.
        case unreadable

        /// What the row says while its open Codex has not shown the name.
        var notice: String {
            switch self {
            case .busy: "Codex chat renamed; the open chat shows the name when this turn ends"
            case .copyMode: "Codex chat renamed; the open chat shows the name once the pane leaves copy mode"
            case .otherProgram: "Codex chat renamed; the open chat shows the name once Codex is back in front"
            case .dialog: "Codex chat renamed; the open chat shows the name once the question there is answered"
            case .typed: "Codex chat renamed; the open chat shows the name once the text typed there is sent or cleared"
            case .vimNormal: "Codex chat renamed; the open chat shows the name once its input is back in insert mode"
            case .noBracketedPaste, .unreadable: "Codex chat renamed; the open chat shows the name once it is reopened"
            case .paneChanged: "Codex chat renamed; the open chat shows the name once this row’s pane is found again"
            }
        }
    }

    enum Outcome: Equatable, Sendable {
        case sent
        case waiting(Wait)
    }

    /// One line of the screen: its text, and which characters are drawn dim.
    struct Line: Equatable, Sendable {
        var text: [Character]
        var dim: [Bool]
        var string: String { String(text) }
    }

    /// The pane as tmux describes it, with its screen.
    struct Screen: Equatable, Sendable {
        var paneID: String
        var panePID: Int32
        var inMode: Bool
        var command: String
        var bracketedPaste: Bool
        var cursorX: Int
        var cursorY: Int
        var lines: [Line]
    }

    /// What Codex's input box holds.
    enum Composer: Equatable, Sendable {
        case empty
        case text(String)
    }

    static let format = "#{pane_id}\t#{pane_pid}\t#{pane_in_mode}\t#{pane_current_command}\t#{bracket_paste_flag}\t#{cursor_x}\t#{cursor_y}"

    /// The tmux arguments that describe `target` and print its screen with its styles, in one call.
    static func describeArguments(_ target: String) -> [String] {
        ["-u", "display-message", "-p", "-t", target, format, ";", "capture-pane", "-e", "-p", "-t", target]
    }

    /// Read what ``describeArguments(_:)`` printed; nil when it is not that.
    static func parseScreen(_ output: String) -> Screen? {
        var rows = output.components(separatedBy: "\n")
        guard !rows.isEmpty else { return nil }
        let head = rows.removeFirst().components(separatedBy: "\t")
        guard head.count == 7, head[0].hasPrefix("%"), let pid = Int32(head[1]), let x = Int(head[5]), let y = Int(head[6]) else { return nil }
        if rows.last == "" { rows.removeLast() }
        return Screen(paneID: head[0], panePID: pid, inMode: head[2] != "0", command: head[3], bracketedPaste: head[4] == "1",
                      cursorX: x, cursorY: y, lines: rows.map(styled))
    }

    /// A captured line with its escape sequences read: SGR 2 starts dim text, 0 (or nothing) and 22 end it.
    static func styled(_ raw: String) -> Line {
        var line = Line(text: [], dim: [])
        var dim = false
        var scalars = Array(raw)[...]
        while let c = scalars.first {
            scalars = scalars.dropFirst()
            guard c == "\u{1B}" else {
                line.text.append(c)
                line.dim.append(dim)
                continue
            }
            guard scalars.first == "[" else { continue }
            scalars = scalars.dropFirst()
            var params = ""
            while let p = scalars.first, p.isASCII, !(p.isLetter || p == "~") {
                params.append(p)
                scalars = scalars.dropFirst()
            }
            let final = scalars.first
            scalars = scalars.dropFirst()
            guard final == "m" else { continue }
            for code in params.split(separator: ";", omittingEmptySubsequences: false) {
                switch code {
                case "", "0", "22": dim = false
                case "2": dim = true
                default: break
                }
            }
            if params.isEmpty { dim = false }
        }
        return line
    }

    /// A rule Codex draws above and below its input box.
    static func isRule(_ line: Line) -> Bool {
        let text = line.string.trimmingCharacters(in: .whitespaces)
        return text.count >= 10 && text.allSatisfy { $0 == "─" }
    }

    /// Codex's input box at the bottom of the screen: the rows between its two rules, the first starting with
    /// `›`, with the lower rule close to the last line drawn (only Codex's footer is below it), and the cursor in
    /// the box. Nil when there is none: a dialog, a menu or the transcript view has the screen.
    static func composer(in screen: Screen) -> (rows: Range<Int>, content: Composer)? {
        let lines = screen.lines
        guard let last = lines.lastIndex(where: { !$0.string.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        guard let lower = lines[...last].lastIndex(where: isRule), last - lower <= 3,
              let upper = lines[..<lower].lastIndex(where: isRule), lower - upper >= 2 else { return nil }
        let rows = (upper + 1)..<lower
        guard lines[rows.lowerBound].text.first == "›", rows.contains(screen.cursorY) else { return nil }
        // The two columns before the text are the prompt; what is drawn dim is Codex's placeholder or a hint.
        var typed = ""
        for index in rows {
            let line = lines[index]
            let chars = Array(zip(line.text, line.dim).dropFirst(2))
            if index > rows.lowerBound { typed += " " }
            typed += String(chars.filter { !$0.1 }.map(\.0))
        }
        let words = typed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if words.isEmpty {
            guard screen.cursorY == rows.lowerBound, screen.cursorX == 2 else { return nil }
            return (rows, .empty)
        }
        return (rows, .text(words))
    }

    /// Whether a turn is running, as Codex draws it: its status and footer offer "esc to interrupt".
    static func showsTurn(_ screen: Screen) -> Bool {
        screen.lines.suffix(8).contains { $0.string.contains("esc to interrupt") }
    }

    /// Whether the name can be typed into the pane now, or what it waits for. `panePID` is the pane's process
    /// as the row was matched to it.
    static func readiness(_ screen: Screen?, panePID: Int32) -> Wait? {
        guard let screen else { return .unreadable }
        guard screen.panePID == panePID else { return .paneChanged }
        if screen.inMode { return .copyMode }
        guard (screen.command as NSString).lastPathComponent == "codex" else { return .otherProgram }
        guard screen.bracketedPaste else { return .noBracketedPaste }
        if showsTurn(screen) { return .busy }
        guard let box = composer(in: screen) else { return .dialog }
        let footer = screen.lines[box.rows.upperBound...].map(\.string).joined(separator: " ")
        if footer.split(separator: " ").contains("NORMAL") { return .vimNormal }
        if case .text = box.content { return .typed }
        return nil
    }

    /// Runs tmux with arguments and gives what it printed, or nil when it failed.
    typealias Run = @Sendable (_ tmux: String, _ arguments: [String]) async -> String?

    /// A runner that reaches nothing, for tests that did not give one.
    static let runNothing: Run = { _, _ in nil }

    /// The real runner: tmux on this Mac, with no shell, off the main thread.
    static let runTmux: Run = { tmux, arguments in
        await Task.detached(priority: .userInitiated) { () -> String? in
            let process = Process()
            if tmux.hasPrefix("/") {
                process.executableURL = URL(fileURLWithPath: tmux)
                process.arguments = arguments
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = [tmux] + arguments
            }
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            guard let data = BoundedProcessOutput.read(process, from: out, limit: 1 << 20, timeout: 5) else { return nil }
            return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
        }.value
    }

    /// The pane of tmux session `session` whose process is `panePID`, as `%<n>`; nil when there is none.
    static func paneID(session: String, panePID: Int32, tmux: String, run: Run) async -> String? {
        guard let out = await run(tmux, ["-u", "list-panes", "-s", "-t", "=" + session, "-F", "#{pane_id}\t#{pane_pid}"]) else { return nil }
        let ids = out.split(separator: "\n").compactMap { row -> String? in
            let parts = row.split(separator: "\t")
            return parts.count == 2 && Int32(parts[1]) == panePID ? String(parts[0]) : nil
        }
        return ids.count == 1 ? ids[0] : nil
    }

    /// The condition tmux checks the moment it would send: the pane still runs Codex as matched, outside any
    /// mode, takes pastes whole, and its cursor is shown at column `x` of row `y` (where the input box puts it).
    static func cursorCondition(panePID: Int32, x: Int, y: Int) -> String {
        func both(_ a: String, _ b: String) -> String { "#{&&:\(a),\(b)}" }
        return [
            "#{==:#{pane_pid},\(panePID)}", "#{==:#{pane_current_command},codex}", "#{==:#{pane_in_mode},0}",
            "#{==:#{bracket_paste_flag},1}", "#{==:#{cursor_flag},1}", "#{==:#{cursor_x},\(x)}", "#{==:#{cursor_y},\(y)}",
        ].reduce("1") { both($0, $1) }
    }

    /// tmux arguments that run `command` (tmux arguments) in the server only if ``cursorCondition`` holds then,
    /// and print whether it did.
    static func guarded(_ pane: String, panePID: Int32, x: Int, y: Int, _ command: String) -> [String] {
        ["if-shell", "-F", "-t", pane, cursorCondition(panePID: panePID, x: x, y: y),
         command + " ; display-message -p sent", "display-message -p held"]
    }

    /// The command for a name: one plain line (``LaneRename/cleanName(_:)``), after Codex's own `/rename `.
    static func renameCommand(_ name: String) -> String? {
        LaneRename.command(format: LaneRename.slashRename, name: name)
    }

    /// Bring a name to the Codex open in the pane: type `/rename <name>` and Return, only as described above.
    /// `busy` is what the row's own status says. `pause` waits between steps (for tests).
    static func deliver(name: String, session: String, panePID: Int32, busy: Bool = false, tmux: String, run: Run,
                        pause: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }) async -> Outcome {
        guard let command = renameCommand(name) else { return .sent }
        if busy { return .waiting(.busy) }
        guard let pane = await paneID(session: session, panePID: panePID, tmux: tmux, run: run) else { return .waiting(.paneChanged) }
        func look() async -> Screen? { await run(tmux, describeArguments(pane)).flatMap(parseScreen) }
        let before = await look()
        if let wait = readiness(before, panePID: panePID) { return .waiting(wait) }
        guard let before, let box = composer(in: before), box.rows.count == 1 else { return .waiting(.unreadable) }
        let row = box.rows.lowerBound
        let end = 2 + command.count

        // The paste, only if the cursor still sits at the start of the empty box.
        let buffer = "agentsmate-rename-\(UUID().uuidString.prefix(8))"
        guard await run(tmux, ["set-buffer", "-b", buffer, "--", command]) != nil else { return .waiting(.unreadable) }
        let pasted = await run(tmux, guarded(pane, panePID: panePID, x: 2, y: row,
                                             "paste-buffer -p -d -b \(buffer) -t \(pane)"))
        _ = await run(tmux, ["delete-buffer", "-b", buffer])
        guard pasted?.contains("sent") == true else { return .waiting(readiness(await look(), panePID: panePID) ?? .unreadable) }
        await pause(0.25)

        // Read again: still idle, the box in the same place holding exactly the command, nothing else changed.
        let typed = await look()
        let wait = mismatch(before: before, after: typed, panePID: panePID, row: row, command: command)
        if let wait {
            await takeBack(command, from: typed, pane: pane, panePID: panePID, tmux: tmux, run: run)
            return .waiting(wait)
        }
        // The one Return, only if the cursor is still just after the command.
        let returned = await run(tmux, guarded(pane, panePID: panePID, x: end, y: row, "send-keys -t \(pane) Enter"))
        guard returned?.contains("sent") == true else {
            let now = await look()
            await takeBack(command, from: now, pane: pane, panePID: panePID, tmux: tmux, run: run)
            return .waiting(readiness(now, panePID: panePID) ?? .unreadable)
        }
        await pause(0.4)
        let after = await look()
        if let after, let box = composer(in: after), box.content == .text(command) {
            // The Return did not take: it is never sent again; the command comes back out and the name waits.
            await takeBack(command, from: after, pane: pane, panePID: panePID, tmux: tmux, run: run)
            return .waiting(.unreadable)
        }
        return .sent
    }

    /// What is wrong with the pane after the paste, or nil when it holds exactly the command and nothing else
    /// changed: same pane, still idle, the box on the same single row, the cursor just after the command, and every
    /// line above the box as it was (a popup or a new message would change them).
    static func mismatch(before: Screen, after: Screen?, panePID: Int32, row: Int, command: String) -> Wait? {
        guard let after else { return .unreadable }
        if let wait = readiness(after, panePID: panePID), wait != .typed { return wait }
        guard let box = composer(in: after), box.rows == row..<(row + 1) else { return .unreadable }
        guard box.content == .text(command) else { return .typed }
        guard after.cursorX == 2 + command.count, after.cursorY == row else { return .unreadable }
        guard row >= 1, before.lines.count == after.lines.count,
              Array(before.lines[..<(row - 1)]) == Array(after.lines[..<(row - 1)]) else { return .unreadable }
        return nil
    }

    /// Take the command back out of the box, only if the box holds exactly it and the cursor is just after it:
    /// one line-kill, sent by tmux only if the cursor is still there. Anything else is left as it is.
    static func takeBack(_ command: String, from screen: Screen?, pane: String, panePID: Int32, tmux: String, run: Run) async {
        guard let screen, screen.panePID == panePID, !showsTurn(screen), let box = composer(in: screen), box.rows.count == 1,
              box.content == .text(command), screen.cursorX == 2 + command.count, screen.cursorY == box.rows.lowerBound else { return }
        _ = await run(tmux, guarded(pane, panePID: panePID, x: 2 + command.count, y: box.rows.lowerBound, "send-keys -t \(pane) C-u"))
    }
}
