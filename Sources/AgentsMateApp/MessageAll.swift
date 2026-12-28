import AppKit
import AgentsMateStatus
import SwiftUI

// MARK: Sending

extension BoardModel {
    /// What Continue tells a session.
    static let carryOnText = "Continue with what you had left to do. The pause sent to all sessions no longer applies to this one."

    /// Send `text` to every session of `audience`, each Mac getting the part for its own sessions.
    func sendNotice(_ text: String, asksForReport: Bool, to audience: [String: [SessionNotice.Target]]) {
        let id = UUID().uuidString.lowercased(), now = Date()
        for (host, targets) in audience where !targets.isEmpty {
            put(SessionNotice(id: id, text: text, sentAt: now, asksForReport: asksForReport, targets: targets), on: host)
        }
    }

    func retryUnsent() {
        let waiting = unsent
        unsent = [:]
        for (host, notices) in waiting { for notice in notices where notice.isActive(now: Date()) { put(notice, on: host) } }
    }

    /// Deliver it to nobody else and take it off the board.
    func endNotice(_ board: NoticeBoard) {
        for (host, copy) in board.copies {
            var copy = copy
            copy.endedAt = Date()
            put(copy, on: host)
        }
    }

    func card(for row: NoticeBoard.Row) -> AgentBoard.Card? {
        cards.first { $0.conversationID == row.target.conversationID }
    }

    func decide(_ decision: SessionNotice.Decision, _ row: NoticeBoard.Row, in board: NoticeBoard) {
        guard var copy = board.copies[row.host] else { return }
        copy.decisions[row.target.conversationID] = decision
        put(copy, on: row.host)
        guard decision == .carryOn else { return }
        switch row.standing {
        case .atNextStep, .whenNextUsed, .notRunning:
            // It never had the message, and now never gets it.
            return
        case .windingDown, .reported, .delivered:
            break
        }
        let card = card(for: row)
        if card?.column == .working {
            put(SessionNotice(text: Self.carryOnText, asksForReport: false, targets: [row.target], isFollowUp: true), on: row.host)
        } else if let card {
            // Nothing here types into a session: its lane opens, and the text is ready to paste.
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Self.carryOnText, forType: .string)
            open(card)
        }
    }
}

// MARK: Writing one

struct MessageAllSheet: View {
    @ObservedObject var model: BoardModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("messageAllText") private var text = ""
    @AppStorage("messageAllAsksForReport") private var asksForReport = true
    @State private var workingOnly = false
    @State private var agent = ""
    @FocusState private var editing: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let audience = SessionNotice.audience(model.cards, workingOnly: workingOnly, agent: agent)
        let count = audience.byHost.values.reduce(0) { $0 + $1.count }
        VStack(alignment: .leading, spacing: 14) {
            Text("Message All Agents").font(.headline)
            TextField("Message", text: $text,
                      prompt: Text("I only have 20% of my usage left. Ramp down what you are doing."), axis: .vertical)
                .labelsHidden()
                .lineLimit(4...10)
                .textFieldStyle(.roundedBorder)
                .focused($editing)
            Picker("Sessions:", selection: $workingOnly) {
                Text("All running").tag(false)
                Text("Working now").tag(true)
            }
            .pickerStyle(.segmented).fixedSize()
            Picker("Agent:", selection: $agent) {
                Text("Claude and Codex").tag("")
                Text("Claude").tag("claude")
                Text("Codex").tag("codex")
            }
            .fixedSize()
            Toggle("Ask each one to stop at a safe point and say what is left", isOn: $asksForReport)
            AudienceNote(targets: audience.byHost.values.flatMap { $0 }, unknown: audience.unknown, cards: model.cards)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(count == 1 ? "Send to 1 Session" : "Send to \(count) Sessions") {
                    model.sendNotice(trimmed, asksForReport: asksForReport, to: audience.byHost)
                    text = ""
                    dismiss()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(trimmed.isEmpty || trimmed.count > SessionNotice.maxLength || count == 0)
                .help("Send the message (⌘↩)")
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { editing = true }
    }
}

/// When the chosen sessions will hear it, and which cannot.
struct AudienceNote: View {
    let targets: [SessionNotice.Target]
    let unknown: [AgentBoard.Card]
    let cards: [AgentBoard.Card]

    var body: some View {
        let chosen = Set(targets.map(\.card))
        let working = cards.filter { chosen.contains($0.id) && $0.column == .working }.count
        VStack(alignment: .leading, spacing: 4) {
            Text("\(working) working: at their next step.")
            Text("\(targets.count - working) not working: when you next use them. They are not woken, so they use nothing.")
            if !unknown.isEmpty {
                Text("Can’t be reached: " + unknown.map(\.title).sorted().joined(separator: ", ") + ".")
                    .help("The conversation in these sessions is not known, so a message cannot be addressed to them")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: What came back

/// Under the Ask bar while a message is in force: who has it, what each says is left, and Continue or Park.
struct NoticePanel: View {
    @ObservedObject var model: BoardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.unsent.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
                    Text("Not saved on " + model.unsent.keys.sorted().joined(separator: ", ") + ", which did not answer.")
                    Spacer()
                    Button("Try Again") { model.retryUnsent() }
                    Button("Dismiss") { model.unsent = [:] }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            if !model.notices.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(model.notices) { board in
                            NoticeSection(board: board, end: { model.endNotice(board) },
                                          open: { row in model.card(for: row).map(model.open) },
                                          decide: { model.decide($0, $1, in: board) })
                        }
                    }
                }
                .frame(maxHeight: 280)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

struct NoticeSection: View {
    let board: NoticeBoard
    let end: () -> Void
    let open: (NoticeBoard.Row) -> Void
    let decide: (SessionNotice.Decision, NoticeBoard.Row) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "megaphone").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(board.notice.text).lineLimit(1).fontWeight(.semibold).help(board.notice.text)
                Text("· sent " + board.notice.sentAt.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary)
                Spacer()
                if board.waitingForUse > 0 {
                    Text("\(board.waitingForUse) will get it when next used").foregroundStyle(.secondary)
                }
                Button("End", action: end)
                    .help("Send it to no more sessions and remove it from here. Sessions that have it keep it.")
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            ForEach(board.visibleRows) { row in
                Divider().padding(.leading, 16)
                NoticeRow(row: row, asksForReport: board.notice.asksForReport, open: { open(row) }, decide: { decide($0, row) })
            }
        }
    }
}

private struct NoticeRow: View {
    let row: NoticeBoard.Row
    /// Continue and Park answer a report, so a message that asked for none has neither.
    let asksForReport: Bool
    let open: () -> Void
    let decide: (SessionNotice.Decision) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(row.target.title).lineLimit(1).frame(width: 220, alignment: .leading).help(row.target.title)
            Text(status).foregroundStyle(isReport ? .primary : .secondary).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let decision = row.decision {
                Text(decision == .carryOn ? "Continuing" : "Parked").foregroundStyle(.secondary)
            }
            if asksForReport, row.decision != .carryOn {
                Button("Continue") { decide(.carryOn) }
                    .help("Let this session go on. A working one is told at its next step; for one that has stopped, "
                          + "its lane opens with the text on the clipboard to paste.")
            }
            if asksForReport, row.decision == nil {
                Button("Park") { decide(.park) }.help("Leave this session stopped. Nothing is sent to it.")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Open", action: open)
            if asksForReport {
                Divider()
                Button("Continue") { decide(.carryOn) }.disabled(row.decision == .carryOn)
                Button("Park") { decide(.park) }.disabled(row.decision != nil)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Open", open)
    }

    private var isReport: Bool { if case .reported = row.standing { true } else { false } }

    private var status: String {
        switch row.standing {
        case .atNextStep: "Gets it at its next step"
        case .whenNextUsed: "Gets it when next used"
        case .windingDown: "Has it, finishing up"
        case .reported(let left): left.map { "Left: " + $0 } ?? "Stopped without saying what is left"
        case .delivered: "Has it"
        case .notRunning: "Not running"
        }
    }
}
