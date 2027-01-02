# The displayed export

`displayed.json` says what an app's sidebar and All Agents board show right
now. It holds only what the app shows: a lane its `sessionScope` keeps out
never becomes a row, and a lane the search or the status chips hide is left
out, as it is on screen. Schema version 1.

The file is `<state home>/agentsmate/<bundle id>/displayed.json`, where the
state home is `$XDG_STATE_HOME` when that is an absolute path and
`~/.local/state` otherwise. The folder is mode 700 and the file mode 600. It
is written to a temporary file and renamed, so a reader never sees half of one.
It is rewritten about a second after the first change, and only when the
content differs from the last write. The app encodes and writes off the main
actor. It is not rewritten on a timer, so `written_at` is the time of the last
change, not a heartbeat.

Every key is always present; a value that is absent is `null`. Times are
ISO 8601 UTC.

```json
{"schema_version": 1,
 "app": {"bundle_id": "com.example.app", "version": "1.2", "build": "34", "agentsmate_commit": null},
 "written_at": "2026-11-23T18:00:00Z",
 "last_discovery_finished_at": "2026-11-23T17:59:50Z",
 "filter": {"show": "active", "statuses": [], "search": null, "sidebar_search": null},
 "counts": {"needs_you": 0, "working": 1, "idle_or_done": 0},
 "rows": [
  {"section": "Group A", "title": "Lane one", "lane_id": "lane-1", "backend": "claude-bg", "agent": "claude",
   "session_id": "ab12cd34", "attached_session_id": "ab12cd34", "session_name": null, "host": "host-a",
   "folder": "/work/repo", "state": "working", "attached": true, "selected": false,
   "is_parallel": false, "is_top_level": true, "collapsed": false, "column": null,
   "owner_app": "com.example.app", "session_title": "Quarterly review", "host_kind": "local", "run_kind": "tmux"}],
 "all_agents": [], "all_agents_selected": false,
 "session_keys": {"own": ["/work/repo", "ab12cd34"], "found": []}}
```

## Fields

- `app`: the bundle id, version and build, and the AgentsMate commit when the app says it.
- `last_discovery_finished_at`: when the last sweep for sessions came back; null before the first.
- `filter.show` describes All Agents and is always `all`: it shows every lane, stopped ones included. `filter.statuses` lists the sidebar's chips that are on: `active`, `running`, `needs_you`, `idle`, `unread`. The sidebar `rows` follow all of them; `active` lets through a row attached here and any row whose session waits for the person, attached or not. The `all_agents` cards follow all of them except `active`, which All Agents ignores, so a card can appear for a lane whose row is hidden by Active. `filter.search` is All Agents' search text and `filter.sidebar_search` the sidebar's.
- `counts`: the All Agents header badges, over every lane before search and chips.
- `rows`: the sidebar's rows in sidebar order, Pinned first and Detached last.
  A row whose session another app on this Mac holds (the row would only say "Open in" that app) is not in the sidebar, so it is not in `rows`. It stays in `all_agents`, with that app named, since All Agents still shows it.
- `all_agents`: the cards All Agents shows, column by column, with the same fields.
- `all_agents_selected`: true while All Agents is the view showing, as the sidebar's All Agents button is selected. Added without a new schema version; a file without it reads as false.
- `session_keys`: what names every session the app lists (agent session ids, tmux names and folders), whatever its search and filters hide. `own` holds the sessions in rows of its own, `found` the ones it only found running. Other apps read it to settle who notifies. Added without a new schema version; a file without it reads as null, and its rows are used instead.

A row:

- `section`: the heading it sits under; null when the list has no headings, or for lanes in no section.
- `title`, `lane_id`.
- `backend`: `tmux`, `claude-bg`, `command`, `shell`, or the backend's own id.
- `agent`: `claude`, `codex`, or null.
- `session_id`: the id the row is meant to attach (a background session's short id).
- `attached_session_id`: the id actually running in the row, from its status record: the short id, else the conversation id; null when unknown. The two are in the same form only for a background session, so compare them only then.
- `session_name`: the tmux session name the row attaches.
- `host`, `folder`.
- `state`: `active` (attached here), `working`, `needs_you` (waiting or asking permission), `idle` (idle or done), `not_attached`, `stopped` (its terminal ended).
- `attached`: whether the terminal here is attached. `selected`: the row is the open one (never while All Agents is showing).
- `is_parallel`: a session found for a lane's folder, shown beside or under that lane. `is_top_level`: false when it is indented under its lane.
- `collapsed`: its section is folded, so the sidebar does not draw the row until it is opened. Such rows are listed.
- `owner_app`: the bundle id of the app that notifies, badges the Dock and plays sounds for the session: among the apps that list it best, the one the person last worked in for it, else the one that created it, else the lowest bundle id; this app's own id for a lane that is not shared. Null when the app cannot tell. Added without a new schema version; a file without it reads as null. See [session-owner.md](session-owner.md).
- `session_title`: the subtitle the row shows under its name: the title the person gave the agent's session (a Claude `/rename`, a Codex thread name) with a leading "<row name> · " removed, since the row already says that. Null when the row shows none. Added without a new schema version; a file without it reads as null.
- `host_kind`: `local` when the session runs on this Mac, `remote` on another host. The row's marks draw it. Added without a new schema version; a file without it reads as null.
- `run_kind`: how the session runs: `tmux`, `bg` (a Claude background session) or `terminal` (a plain terminal or command). With `agent` and `host_kind` it makes the three marks at the end of a row's metadata line. Added without a new schema version; a file without it reads as null.
- `runs_on`, `runs_on_kind`, `meant_for`: the row's host marker. `runs_on_kind` is `this_mac` for a lane on this Mac when this Mac is not the registry hub, `remote` for a lane on another Mac, and null for none (a lane on the hub itself, or no hosts registry); `runs_on` is that Mac's name. `meant_for` is the lane's registry host when it runs somewhere else, which the tooltip says as "Meant to run on". Added without a new schema version; a file without them reads as null.
- `column`: null in `rows`; in `all_agents`, `needs_you`, `working`, `idle_or_done` or `not_running`. A card's `section` is its area and its `selected` is false.

## Reading and comparing

`agentsmate-status displayed [--app <bundle id>] [--file <path>] [--json]` prints the file;
`--app` can be left out when exactly one app has one. With
`--compare <live-sessions.json>` it also lists:

- snapshot sessions that are not done and that no row or card shows, matched by the app lane id the watcher recorded, the short id, or the tmux name, on the same host. An app's scope is code, so it cannot be evaluated from the file: every unmatched session is listed, unless `--scope <folder>` (repeatable) limits the list to those folders.
- rows or cards whose state is `active`, `working` or `needs_you` but whose session the snapshot does not list.

The exit status is 0 when nothing differs, 1 when something does, and 2 when a file cannot be read.
