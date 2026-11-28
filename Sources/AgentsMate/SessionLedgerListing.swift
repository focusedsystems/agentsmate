import Foundation

/// A host's ledger files and job records as one batched listing, so a lane
/// on another Mac is matched to its session by what that Mac says.
extension SessionLedger {
    /// The `sh` command that prints a host's ledger files and job records as
    /// tab-separated lines, for ``parse(listing:)``: `L` (a by-lane file and its
    /// id), `K` (the key kept beside it), `N` (a name file and its id) and `J` (a job's short
    /// id, session id, resume id, lane name, whether it was prompted, its
    /// state, whether it is unused, and when it was updated). It reads the
    /// first line of each ledger file and the top of each job record, never a
    /// transcript, and prints at most 4000 lines.
    static let listingCommand = #"""
    S="${XDG_STATE_HOME:-$HOME/.local/state}"; J="$HOME/.claude/jobs"
    {
    for d in "$S"/*-lanes; do
      [ -d "$d" ] || continue
      awk 'FNR == 1 { n = FILENAME; sub(/.*\//, "", n); v = substr($0, 1, 300); gsub(/\t/, "", v)
             if (FILENAME ~ /\/by-lane\//) { if (n ~ /\.key$/) { sub(/\.key$/, "", n); print "K\t" n "\t" v } else print "L\t" n "\t" v }
             else print "N\t" n "\t" v }' "$d"/by-lane/* "$d"/* 2>/dev/null
    done
    for d in "$J"/*/; do
      f="${d}state.json"; [ -f "$f" ] || continue
      d="${d%/}"; printf '@@JOB\t%s\n' "${d##*/}"; head -c 400000 "$f"; printf '\n'
    done | awk '
      function val(line) { sub(/^[^:]*: */, "", line); sub(/,$/, "", line); gsub(/\t/, "", line); gsub(/^"|"$/, "", line); return line }
      function flush() { if (dir == "") return
        printf "J\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", (short != "" ? short : dir), sid, rid, lane, prompted, state, unused, upd }
      /^@@JOB\t/ { flush(); split($0, p, "\t"); dir = p[2]; short = sid = rid = lane = state = upd = ""; prompted = unused = 0; seenDetail = 0; next }
      short == "" && /"daemonShort"/ { short = val($0) }
      sid == "" && /"sessionId"/ { sid = val($0) }
      rid == "" && /"resumeSessionId"/ { rid = val($0) }
      state == "" && /^  "state"/ { state = val($0) }
      upd == "" && /^  "updatedAt"/ { upd = val($0) }
      !seenDetail && /^  "detail"/ { seenDetail = 1; if (tolower($0) ~ /send a prompt to start/) unused = 1 }
      /"firstTerminalAt": *"/ || /"linkScanPath": *"/ { prompted = 1 }
      lane == "" && match($0, /CLAUDE_LANE[^,}]*/) { l = substr($0, RSTART, RLENGTH); sub(/[^A-Za-z0-9._-]*$/, "", l); sub(/.*[^A-Za-z0-9._-]/, "", l); lane = l }
      END { flush() }'
    } 2>/dev/null | head -n 4000
    """#

    /// The ledger a host's listing carries. Every field is validated and the
    /// size is capped; a line that does not fit is skipped, never guessed at.
    static func parse(listing lines: [String]) -> SessionLedger {
        var ledger = SessionLedger()
        func name(_ text: String) -> String? {
            !text.isEmpty && text.count <= 200 ? text : nil
        }
        func laneName(_ text: String) -> String? {
            !text.isEmpty && text.count <= 100 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
                ? text : nil
        }
        func id(_ text: String) -> String? { isID(text) ? text : nil }
        var keys: [String: String] = [:]
        for raw in lines.prefix(4000) where raw.count <= 1000 {
            let f = raw.components(separatedBy: "\t")
            switch f.first {
            case "L" where f.count >= 3:
                guard let file = name(f[1]), isID(f[2]), ledger.byLane.count < 2000 else { continue }
                ledger.byLane[file] = LaneEntry(id: f[2], key: nil)
            case "K" where f.count >= 3:
                if let file = name(f[1]), let key = name(f[2]) { keys[file] = key }
            case "N" where f.count >= 3:
                guard let file = name(f[1]), isID(f[2]), ledger.byName.count < 2000 else { continue }
                ledger.byName[file] = f[2]
            case "J" where f.count >= 9:
                guard isID(f[1]), ledger.jobs.count < 2000 else { continue }
                var job = Job(short: f[1], sessionID: id(f[2]), resumeID: id(f[3]), lane: laneName(f[4]))
                job.hasHistory = f[5] == "1" && f[7] != "1"
                job.isWaiting = f[6] == "blocked" && f[7] != "1"
                job.isWorking = f[6] == "working" && f[7] != "1"
                job.updatedAt = parseDate(f[8])
                ledger.jobs[job.short] = job
                if let lane = job.lane { ledger.jobsByLane[lane, default: []].append(job.short) }
            default:
                continue
            }
        }
        for (file, key) in keys where ledger.byLane[file] != nil { ledger.byLane[file]?.key = key }
        return ledger
    }
}
