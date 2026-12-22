import Foundation
import AgentsMateStatus

/// Typing Codex's own `/rename <name>` into the tmux pane a Codex row's chat is open in, so the chat already on
/// screen shows the name. The name itself is written first where Codex reads it, through Codex's daemon when one runs,
/// but neither way reaches a Codex that holds its chat itself, and a client of the daemon does not say which chat it
/// shows; this is for those two.
///
/// Nothing is typed unless the pane is the one the row was matched to, runs Codex in front, is not in copy mode, is
/// not typed into together with other panes, and Codex is idle (no turn running, by the pane and by the row's
/// status) with its input box empty (its placeholder counts as empty): no text, no approval, question, menu or
/// popup, not in vim's normal mode.
///
/// An idle Codex can still put up an approval by itself, for a subagent, after the screen was read. So the command is
/// submitted with Tab, not Return: in its input box Codex submits with either, while its approvals and forms are
/// answered with Return, a letter or a digit and do nothing, or only move, on Tab. No key sent here accepts anything.
///
/// The command goes in as one bracketed paste, which Codex takes whole into the input box or, when an approval has
/// the screen, drops whole. The paste and the one Tab are each sent by tmux itself only if, at that instant, the
/// pane's cursor is where the input box puts it (`if-shell -F`, which tmux decides without reading anything new
/// from the pane in between). Tab is sent at most once for a paste, and only after the screen was read again and the
/// box held exactly the command with nothing else changed. When anything is off, it is not sent; the command is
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
        /// tmux types into this pane and others together, so a key sent here would reach them too.
        case synchronized
        /// The name cannot be typed and checked: wider than the box, in double-width characters, or one Codex
        /// answers with a popup (`@file`, `$skill`).
        case cannotType
        /// Codex did not take the command.
        case notTaken

        /// What the row says while its open Codex has not shown the name.
        var notice: String {
            switch self {
            case .busy: "Codex chat renamed; the open chat shows the name when this turn ends"
            case .copyMode: "Codex chat renamed; the open chat shows the name once the pane leaves copy mode"
            case .otherProgram: "Codex chat renamed; the open chat shows the name once Codex is back in front"
            case .dialog: "Codex chat renamed; the open chat shows the name once the question there is answered"
            case .typed: "Codex chat renamed; the open chat shows the name once the text typed there is sent or cleared"
            case .vimNormal: "Codex chat renamed; the open chat shows the name once its input is back in insert mode"
            case .synchronized: "Codex chat renamed; the open chat shows the name once its panes are no longer typed into together"
            case .unreadable: "Codex chat renamed; the open chat shows the name once its input box can be checked, trying again"
            case .notTaken: "Codex chat renamed; the open chat shows the name once Codex takes the command, trying again"
            case .noBracketedPaste, .cannotType: "Codex chat renamed; the open chat shows the name once it is reopened, as it can’t be typed there"
            case .paneChanged: "Codex chat renamed; the open chat shows the name once this row’s pane is found again"
            }
        }

        /// The same for a chat whose name is not saved anywhere until Codex takes the command (a client of its daemon).
        var unsavedNotice: String {
            self == .cannotType || self == .noBracketedPaste
                ? "Rename not given to the Codex chat: it can’t be typed for you, so type /rename in it"
                : notice.replacingOccurrences(of: "Codex chat renamed; the open chat shows the name", with: "Rename queued: the open Codex chat gets the name")
        }
    }

    enum Outcome: Equatable, Sendable {
        case sent
        /// Nothing was typed.
        case waiting(Wait)
        /// The command was pasted and not submitted.
        case held(Wait)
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
        var synchronized: Bool
        var width: Int
        var lines: [Line]
    }

    /// What Codex's input box holds.
    enum Composer: Equatable, Sendable {
        case empty
        case text(String)
    }

    static let format = "#{pane_id}\t#{pane_pid}\t#{pane_in_mode}\t#{pane_current_command}\t#{bracket_paste_flag}\t#{cursor_x}\t#{cursor_y}\t#{pane_synchronized}\t#{pane_width}"

    /// The tmux arguments that describe `target` and print its screen with its styles, in one call.
    static func describeArguments(_ target: String) -> [String] {
        ["-u", "display-message", "-p", "-t", target, format, ";", "capture-pane", "-e", "-p", "-t", target]
    }

    /// Read what ``describeArguments(_:)`` printed; nil when it is not that.
    static func parseScreen(_ output: String) -> Screen? {
        var rows = output.components(separatedBy: "\n")
        guard !rows.isEmpty else { return nil }
        let head = rows.removeFirst().components(separatedBy: "\t")
        guard head.count == 9, head[0].hasPrefix("%"), let pid = Int32(head[1]), let x = Int(head[5]), let y = Int(head[6]),
              let width = Int(head[8]) else { return nil }
        if rows.last == "" { rows.removeLast() }
        return Screen(paneID: head[0], panePID: pid, inMode: head[2] != "0", command: head[3], bracketedPaste: head[4] == "1",
                      cursorX: x, cursorY: y, synchronized: head[7] != "0", width: width, lines: rows.map(styled))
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
            var codes = params.split(separator: ";", omittingEmptySubsequences: false)[...]
            while let code = codes.popFirst() {
                switch code {
                case "", "0", "22": dim = false
                case "2": dim = true
                case "38", "48", "58":
                    // A colour's own numbers follow: `5;n` or `2;r;g;b`.
                    codes = codes.dropFirst(codes.first == "2" ? 4 : codes.first == "5" ? 2 : 0)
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

    private static func isBlank(_ line: Line) -> Bool { line.string.allSatisfy(\.isWhitespace) }

    private static func ruledBox(in lines: [Line]) -> Range<Int>? {
        guard let last = lines.lastIndex(where: { !isBlank($0) }),
              let lower = lines[...last].lastIndex(where: isRule), last - lower <= 3,
              let upper = lines[..<lower].lastIndex(where: isRule), lower - upper >= 2 else { return nil }
        return (upper + 1)..<lower
    }

    /// A box drawn as a shaded block: rows from `›` on with no blank one among them, a blank row above and one
    /// below, then Codex's footer. Without the footer there is no box, so nothing in a chat's own words passes for one.
    private static func shadedBox(in lines: [Line]) -> Range<Int>? {
        guard let footer = footerRow(in: lines), footer >= 3, isBlank(lines[footer - 1]) else { return nil }
        let lower = footer - 1
        var top = lower - 1
        while top > 0, !isBlank(lines[top - 1]) { top -= 1 }
        guard top >= 1, top < lower, !isBlank(lines[top]) else { return nil }
        return top..<lower
    }

    /// The parts of Codex's footer, "model · folder" and then the chat's name when it has one, or nil for any other line.
    static func footerParts(_ line: Line) -> [String]? {
        // A notice may stand at the right edge of the same line, well apart.
        let text = line.string.trimmingCharacters(in: .whitespaces).components(separatedBy: "   ").first ?? ""
        let parts = text.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2, parts[1].hasPrefix("~") || parts[1].hasPrefix("/") else { return nil }
        return parts
    }

    /// The row of Codex's footer: the last line drawn, or the one above it (the shortcuts line is below it).
    static func footerRow(in lines: [Line]) -> Int? {
        guard let last = lines.lastIndex(where: { !isBlank($0) }) else { return nil }
        return (max(0, last - 1)...last).reversed().first { footerParts(lines[$0]) != nil }
    }

    /// Codex's input box at the bottom of the screen: the rows between its two rules, the first starting with
    /// `›`, with the lower rule close to the last line drawn (only Codex's footer is below it), and the cursor in
    /// the box. A Codex that shades its box instead of ruling it has it directly above its footer (``shadedBox(in:)``).
    /// Nil when there is none: a dialog, a menu or the transcript view has the screen.
    static func composer(in screen: Screen) -> (rows: Range<Int>, content: Composer)? {
        let lines = screen.lines
        guard let rows = ruledBox(in: lines) ?? shadedBox(in: lines) else { return nil }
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

    /// Whether a turn is running, as Codex draws it: its status and footer offer "esc to interrupt",
    /// "esc twice to interrupt", or another key when it is remapped.
    static func showsTurn(_ screen: Screen) -> Bool {
        screen.lines.suffix(8).contains { $0.string.contains("to interrupt") }
    }

    /// Whether the name can be typed into the pane now, or what it waits for. `panePID` is the pane's process
    /// as the row was matched to it.
    static func readiness(_ screen: Screen?, panePID: Int32) -> Wait? {
        guard let screen else { return .unreadable }
        guard screen.panePID == panePID else { return .paneChanged }
        if screen.inMode { return .copyMode }
        if screen.synchronized { return .synchronized }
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
            "#{==:#{bracket_paste_flag},1}", "#{==:#{pane_synchronized},0}",
            "#{==:#{cursor_flag},1}", "#{==:#{cursor_x},\(x)}", "#{==:#{cursor_y},\(y)}",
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

    /// Whether the command can be typed into a box `width` columns wide and read back exactly: one row, one column
    /// for each character, and no word Codex opens a popup for.
    static func canType(_ command: String, width: Int) -> Bool {
        let narrow = command.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark, .spacingMark, .format, .control, .unassigned, .privateUse: return false
            default: return scalar.value < 0x1100 || (0x2010...0x2027).contains(scalar.value)
            }
        }
        let popup = command.split(separator: " ").contains { $0.hasPrefix("@") || $0.hasPrefix("$") }
        return narrow && !popup && command.count == command.unicodeScalars.count && command.count + 4 <= width
    }

    /// A last argument as tmux must be given it: tmux takes a `;` ending an argument as its own separator.
    static func lastArgument(_ text: String) -> String {
        text.hasSuffix(";") ? text.dropLast() + "\\;" : text
    }

    /// How many more looks, 0.2 s apart, Codex gets to draw what was sent.
    static let drawLooks = 15

    /// Bring a name to the Codex open in the pane: type `/rename <name>` and submit it, only as described above.
    /// `busy` is what the row's own status says, asked before the paste and again before it is submitted.
    /// `pastedBefore` says an earlier try pasted this same command: one Codex drew only after that try ended is
    /// taken back out here. `pause` waits between steps (for tests).
    static func deliver(name: String, session: String, panePID: Int32, pastedBefore: Bool = false,
                        busy: @Sendable () async -> Bool = { false }, tmux: String, run: Run,
                        pause: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }) async -> Outcome {
        guard let command = renameCommand(name) else { return .sent }
        if await busy() { return .waiting(.busy) }
        guard let pane = await paneID(session: session, panePID: panePID, tmux: tmux, run: run) else { return .waiting(.paneChanged) }
        func look() async -> Screen? { await run(tmux, describeArguments(pane)).flatMap(parseScreen) }
        let before = await look()
        if let wait = readiness(before, panePID: panePID) {
            if pastedBefore, wait == .typed {
                await takeBack(command, from: before, pane: pane, panePID: panePID, tmux: tmux, run: run)
            }
            return .waiting(wait)
        }
        guard let before, let box = composer(in: before), box.rows.count == 1 else { return .waiting(.unreadable) }
        guard canType(command, width: before.width) else { return .waiting(.cannotType) }
        let row = box.rows.lowerBound
        let end = 2 + command.count

        // The paste, only if the cursor still sits at the start of the empty box.
        let buffer = "agentsmate-rename-\(UUID().uuidString.prefix(8))"
        guard await run(tmux, ["set-buffer", "-b", buffer, "--", lastArgument(command)]) != nil else { return .waiting(.unreadable) }
        let pasted = await run(tmux, guarded(pane, panePID: panePID, x: 2, y: row,
                                             "paste-buffer -p -d -b \(buffer) -t \(pane)"))
        guard pasted?.contains("sent") == true else {
            _ = await run(tmux, ["delete-buffer", "-b", buffer])
            // No answer from tmux: the paste may have gone in all the same.
            guard pasted != nil else { return .held(.unreadable) }
            return .waiting(readiness(await look(), panePID: panePID) ?? .unreadable)
        }
        // Read again, once Codex has drawn the paste (a loaded Mac takes a while): still idle, the box in the same
        // place holding exactly the command, nothing else changed.
        await pause(0.25)
        var typed = await look()
        for _ in 0..<drawLooks where readiness(typed, panePID: panePID) == nil {
            await pause(0.2)
            typed = await look()
        }
        var wait = mismatch(before: before, after: typed, panePID: panePID, row: row, command: command)
        if wait == nil, await busy() { wait = .busy }
        if let wait {
            await takeBack(command, from: typed, pane: pane, panePID: panePID, tmux: tmux, run: run)
            return .held(wait)
        }
        // The one Tab, only if the cursor is still just after the command.
        let submitted = await run(tmux, guarded(pane, panePID: panePID, x: end, y: row, "send-keys -t \(pane) Tab"))
        guard submitted?.contains("sent") == true else {
            let now = await look()
            await takeBack(command, from: now, pane: pane, panePID: panePID, tmux: tmux, run: run)
            return .held(readiness(now, panePID: panePID) ?? .unreadable)
        }
        await pause(0.25)
        func stillThere(_ screen: Screen?) -> Bool { screen.flatMap(composer(in:))?.content == .text(command) }
        var after = await look()
        for _ in 0..<drawLooks where stillThere(after) {
            await pause(0.2)
            after = await look()
        }
        if stillThere(after) {
            // Codex did not take it: Tab is never sent again; the command comes back out and the name waits.
            await takeBack(command, from: after, pane: pane, panePID: panePID, tmux: tmux, run: run)
            return .held(.notTaken)
        }
        return .sent
    }

    /// What is wrong with the pane after the paste, or nil when it holds exactly the command and nothing else
    /// changed: same pane, still idle, the box on the same single row, the cursor just after the command, and every
    /// line above the box as it was (a popup or a new message would change them), but for Codex's own tip.
    static func mismatch(before: Screen, after: Screen?, panePID: Int32, row: Int, command: String) -> Wait? {
        guard let after else { return .unreadable }
        if let wait = readiness(after, panePID: panePID), wait != .typed { return wait }
        guard let box = composer(in: after), box.rows == row..<(row + 1) else { return .unreadable }
        guard box.content == .text(command) else { return .typed }
        guard after.cursorX == 2 + command.count, after.cursorY == row else { return .unreadable }
        guard row >= 1, before.lines.count == after.lines.count,
              sameAbove(before.lines[..<(row - 1)], after.lines[..<(row - 1)]) else { return .unreadable }
        return nil
    }

    /// Whether the conversation above the box is the same. Codex shows a tip under some finished turns and hides it
    /// while the box holds text, which moves the lines around it: the tip and blank lines do not count, and one of
    /// the two may show more at its top.
    static func sameAbove(_ before: ArraySlice<Line>, _ after: ArraySlice<Line>) -> Bool {
        func said(_ lines: ArraySlice<Line>) -> [Line] {
            var kept: [Line] = []
            var inTip = false
            for line in lines {
                let text = line.string.trimmingCharacters(in: .whitespaces)
                if text.isEmpty { inTip = false; continue }
                if text.hasPrefix("└ Tip: ") { inTip = true }
                if !inTip { kept.append(line) }
            }
            return kept
        }
        let a = said(before), b = said(after)
        let shared = min(a.count, b.count)
        return (shared > 0 || a.count == b.count) && abs(a.count - b.count) <= 3 && Array(a.suffix(shared)) == Array(b.suffix(shared))
    }

    /// Take the command back out of the box, only if the box holds exactly it and the cursor is just after it:
    /// one line-kill, sent by tmux only if the cursor is still there. Anything else is left as it is.
    static func takeBack(_ command: String, from screen: Screen?, pane: String, panePID: Int32, tmux: String, run: Run) async {
        guard let screen, screen.panePID == panePID, let box = composer(in: screen), box.rows.count == 1,
              box.content == .text(command), screen.cursorX == 2 + command.count, screen.cursorY == box.rows.lowerBound else { return }
        _ = await run(tmux, guarded(pane, panePID: panePID, x: 2 + command.count, y: box.rows.lowerBound, "send-keys -t \(pane) C-u"))
    }
}
