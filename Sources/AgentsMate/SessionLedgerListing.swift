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
    [ -d "$J" ] && JOBS_DIR="$J" /usr/bin/osascript -l JavaScript <<'JXA'
    ObjC.import('Foundation');
    function run() {
      var fm = $.NSFileManager.defaultManager, out = [];
      var dir = ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey('JOBS_DIR'));
      var list = fm.contentsOfDirectoryAtPathError(dir, $());
      var names = list.isNil() ? [] : ObjC.deepUnwrap(list).sort().slice(0, 2000);
      var idRe = /^[A-Za-z0-9-]{8,64}$/, laneRe = /^[A-Za-z0-9._-]{1,100}$/;
      var stateRe = /^[a-z_-]{1,20}$/, dateRe = /^[0-9T:.Z+-]{1,40}$/;
      function id(v) { return typeof v === 'string' && idRe.test(v) ? v : ''; }
      // A record that names a key twice is ambiguous: parsers disagree on which one counts.
      function hasDuplicateKeys(t) {
        var stack = [], expectKey = false, i = 0, n = t.length;
        while (i < n) {
          var c = t.charAt(i);
          if (c === '{') { stack.push({}); expectKey = true; }
          else if (c === '[') { stack.push(null); expectKey = false; }
          else if (c === '}' || c === ']') { stack.pop(); expectKey = false; }
          else if (c === ',') { expectKey = stack.length > 0 && stack[stack.length - 1] !== null; }
          else if (c === ':') { expectKey = false; }
          else if (c === '"') {
            var j = i + 1;
            while (j < n && t.charAt(j) !== '"') { if (t.charAt(j) === '\\') j++; j++; }
            if (expectKey && stack.length > 0 && stack[stack.length - 1] !== null) {
              var key; try { key = JSON.parse(t.substring(i, j + 1)); } catch (e) { return true; }
              var seen = stack[stack.length - 1];
              if (Object.prototype.hasOwnProperty.call(seen, '$' + key)) return true;
              seen['$' + key] = 1;
            }
            expectKey = false; i = j;
          }
          i++;
        }
        return false;
      }
      function plain(o) { return o !== null && typeof o === 'object' && !Array.isArray(o); }
      function envLane(env) { return plain(env) && typeof env.CLAUDE_LANE === 'string' && env.CLAUDE_LANE !== '' ? env.CLAUDE_LANE : null; }
      function laneName(o) {
        var top = envLane(o.env);
        if (top !== null) return top;
        var flags = o.respawnFlags;
        if (!Array.isArray(flags) || !flags.every(function (f) { return typeof f === 'string'; })) return null;
        for (var i = 0; i + 1 < flags.length; i++) {
          if (flags[i] !== '--settings') continue;
          var settings; try { settings = JSON.parse(flags[i + 1]); } catch (e) { continue; }
          if (hasDuplicateKeys(flags[i + 1])) continue;
          var found = plain(settings) ? envLane(settings.env) : null;
          if (found !== null) return found;
        }
        return null;
      }
      names.forEach(function (name) {
        if (name.charAt(0) === '.') return;
        var path = dir + '/' + name + '/state.json';
        var attrs = fm.attributesOfItemAtPathError(path, $());
        if (attrs.isNil()) return;
        var size = ObjC.unwrap(attrs.objectForKey('NSFileSize'));
        if (!(size > 0 && size <= 2097152)) return;
        var text = $.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, $());
        if (text.isNil()) return;
        var raw = ObjC.unwrap(text), o;
        try { o = JSON.parse(raw); } catch (e) { return; }
        if (!plain(o) || hasDuplicateKeys(raw)) return;
        var short = typeof o.daemonShort === 'string' ? o.daemonShort : name;
        if (!idRe.test(short)) return;
        var lane = laneName(o); if (lane !== null && !laneRe.test(lane)) lane = null;
        var detail = typeof o.detail === 'string' ? o.detail.toLowerCase() : '';
        var unused = detail.indexOf('send a prompt to start') >= 0;
        var prompted = typeof o.firstTerminalAt === 'string' || (typeof o.linkScanPath === 'string' && o.linkScanPath !== '');
        var state = typeof o.state === 'string' && stateRe.test(o.state) ? o.state : '';
        var upd = typeof o.updatedAt === 'string' && dateRe.test(o.updatedAt) ? o.updatedAt : '';
        out.push(['J', short, id(o.sessionId), id(o.resumeSessionId), lane === null ? '' : lane, prompted ? '1' : '0', state, unused ? '1' : '0', upd].join('\t'));
      });
      return out.join('\n');
    }
    JXA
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
                job.state = f[6].isEmpty ? nil : f[6]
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
