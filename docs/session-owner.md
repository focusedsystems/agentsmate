# Session owner

When several apps built on AgentsMate list the same session, only one of them
notifies about it: a notification, a Dock badge count and a sound. The others
show the session and its state, silently, and leave it out of their Dock badge.
The one that notifies is the app the person last worked in for that session.

## The file

`<state home>/agentsmate/session-owner.json`, one per user, where the state home
is `$XDG_STATE_HOME` when that is an absolute path and `~/.local/state`
otherwise. It maps a session key to the app that last claimed it:

```json
{"ab12cd34": {"app": "com.example.app", "at": "2026-11-25T18:00:00Z", "created_by": "com.example.app"}}
```

- The key is the agent's session id, else the tmux session name, else the lane's folder. An app that knows both an id and a tmux name writes both keys. A conversation id (a random UUID) and the short id it begins with name the same session, so a claim under either counts for both.
- `created_by` is optional: the app that made the session.
- Writes take a lock on `session-owner.json.lock`, go to a temporary file and are renamed into place. The file is mode 600 and its folder 700.
- A reader treats the file as empty when it is missing, bigger than 1 MB, not owned by the user, writable by group or others, a symbolic link, or not JSON. It skips an entry it cannot read.
- A claim counts for 30 days. An entry is dropped after 180.

The path is `AgentLaneStore.Configuration.sessionOwnerFile`; nil turns the gate off. `ownerAppID` overrides the bundle id the app records itself under.

## Who claims

An app claims a session when the person works in it there: selects it, clicks or types in its terminal, pastes, sends it a message, attaches it, or creates or duplicates its lane. Viewing it on the All Agents board, restoring the selection at launch and showing the lanes again claim nothing.

## Who notifies

Before posting a notification, or counting a session in the Dock badge, an app asks who owns the session. In order:

1. The lane is not shared (`Configuration.isLaneShared` says no, or is not set): this app. Behaviour is unchanged.
2. Only the running apps that list the session best are asked: those with a row of their own for it, or, when no app has one, those that found it running. Each app says how it lists a session in `session_keys` in its `displayed.json`. An app with no readable file counts as having the session, and so does one that claimed it less than a minute ago and has not written its file since.
3. Among them, the newest claim in the file: that app.
4. The app that created the session, from `created_by`.
5. The lowest bundle id.

So a claim by an app that only found the session, or no longer lists it, never silences the app that does, and every app comes to the same answer.

The notification path reads the file again just before posting, so a handoff the file watcher has not yet seen still counts. When the file changes, an app that lost a session removes that session's delivered notification and drops it from its badge.

## Checking it

Each row of `displayed.json` carries `owner_app`, the answer above as this app sees it. No two apps should show themselves as the owner of the same session.

## Rows another app holds

A separate rule from notifying decides which app attaches a running session when several list it (`Configuration.attachPeers` and `attachPriority`). An app that leaves the session to another app does not show the row in its sidebar: no "Open in" row, no place in the status counts or the Dock badge, and no ⌘1–9 number, so the pinned rows after it move up. It stays a lane. Nothing is closed or stopped, its pin and its place in the shared list are kept, and it shows again as soon as no other app holds the session. A row whose terminal is attached in this app is always shown. All Agents still shows the row, with the app that holds it.

A found row goes further. A session that one of another app's own lanes names (the same agent session id, or the same tmux session name for a tmux session, on the same host) is that app's, so no other app lists it as a found row at all: not in the sidebar, the counts or All Agents. This holds whether that lane is attached and whatever that app's filters show, since it reads the other app's All Agents rather than its sidebar. A found row already attached here goes too; only this app's terminal ends, never the session. So the session shows in one app on every Mac, not in another app's sidebar on whichever Mac happened to attach it first.

The owner above, which only decides who notifies, never hides a row. It moves to whichever app the person last worked in, so hiding by it would take a row out of its own app after one click elsewhere, with no way to click it back.
