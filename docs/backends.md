# Lane backends

A `LaneBackend` says what a lane's terminal runs and how to find its status.
The terminal always runs a process that attaches a persistent session, so
closing the app, or opening the same lane in another terminal or on another
device, never starts a second conversation.

## Command lanes (`CommandLaneBackend`)

A command run in an interactive login shell. `CommandLaneBackend.tmuxLane`
runs a wrapper that attaches a tmux session named after the folder, passing the
folder as the last argument. Status comes from hooks (see `status-feed.md`).
This is the default backend for both Claude Code and Codex lanes.

A lane with a `host` gets `CLAUDE_REMOTE_HOST` and `CODEX_REMOTE_HOST` set to
it, so the wrapper starts the session there. See `shared-lanes.md`.

Its `renameCommand` is `/rename %@` for a Claude Code or Codex lane, so renaming
the lane renames the agent's session too (see the README). Set it to nil for a
wrapper whose agent should keep its own name.

## Claude Code background sessions (`ClaudeBackgroundLaneBackend`)

Opt-in. Claude Code 2.1.325 runs sessions in its own daemon:

- `claude --bg -n <name> [prompt]` starts the full session in the background,
  with its hooks and remote control.
- `claude attach <id>` draws it in a terminal. Two terminals attached at once
  stay in step. Closing the terminal leaves the session running.
- `claude agents --json` lists background sessions and the interactive ones
  already running, with name, folder, pid and state.

The backend attaches the session named after the lane's folder, always by its
short id: `claude attach` also takes part of a name and refuses when several
match. The name is resolved to an id from this Mac's `claude agents --json`,
ignoring case, in the lane's folder only, and only when exactly one session
fits; with two or more the pane says so and attaches none. A lane on another
host is never resolved from this Mac's list. When none runs it starts one and
attaches the id `claude --bg` prints. Once the list shows exactly one session
for an attached row, the row keeps that id, so it is attached and restored by
id from then on. Duplicating such a lane opens an ordinary new
lane on the app's new-lane backend rather than another background session. `ClaudeAgentsStatusSource` reads its state from
`claude agents --json`; add it to a `LaneStatusFeed`'s `sources`. Its
`renameCommand` is `/rename %@`, and the name Claude lists the session under
is its `/rename` title, so the row follows a rename made inside the session
whether it runs here or on another Mac. A rename made on the row reaches a
session running (not stopped) in the daemon even when the row is not open
here or the agent is mid-turn: the app attaches the session in a
pseudo-terminal of its own, types the command, waits for Claude to confirm,
and detaches. A stopped session is never started for it; the rename stays queued
and is applied as soon as the session next runs, and is kept across restarts.

### Could it replace tmux for Claude lanes?

For lanes on the Mac the app runs on, yes:

- Attach, detach and multi-terminal lockstep behave like tmux.
- Status needs no hooks: the daemon reports `working`, `blocked` and `done`.
- Remote control works without a wrapper.

What keeps tmux the default for now:

- **Other machines.** A tmux lane can live on another Mac and be attached over
  ssh from anywhere; a background session is local to its daemon. Remote
  attach would need `ssh -t <host> claude attach <name>`, which has not been
  tested.
- **Terminal size.** When two attached terminals differ in size, the smaller
  one's rendering garbles; tmux resizes to the smallest client.
- **Trust.** A background session's folder must already be a trusted workspace.
- **Codex has no equivalent**, so Codex lanes stay on tmux whatever Claude uses.
- **`blocked` is coarse.** It covers both a permission prompt and a question,
  so hooks are still needed to tell them apart.

Switching an app is one change: register `ClaudeBackgroundLaneBackend` and set
its Claude lanes' `backendID` to it.

## A Codex conversation open somewhere else

Codex keeps `thread-writer-locks/<conversation id>.lock` open for as long as a process has the conversation. A
second Codex that asks for it shows "This conversation is open in another app" and waits for R. A tmux client never
holds that lock; the holder is always the process with the lock file open, read with `lsof`, `ps` and
`tmux list-panes` (`CodexHolders`), and the lane's own Codex is what shows the lock screen (`CodexLockScreen`).

While a Codex lane shows that screen, its bar offers **Take Over Here** as the primary button, and the lane's menu
and the Agent menu list it too, on ⌃⌘H (rebindable under Keyboard Shortcuts). One click is the whole confirmation,
so no dialog follows. The lock screen does not name its conversation, so the click acts only on the one the
lane's own Codex was started with (`codex resume <id>`); a status record may agree with it but never replaces it,
and a lane whose Codex was not started that way, or already holds a conversation, gets a message instead.

What the click does depends on the one process that has that exact conversation open:

| Holder | What happens |
| --- | --- |
| Nothing (the lock was released) | The conversation is resumed in this lane. |
| A Codex in another tmux session | That session's other clients are detached (`tmux detach-client -s =<session>`, not done for a pane several grouped sessions share), then this row shows the session. Undo is offered. |
| One idle Codex in a terminal that has only this conversation open | That process, matched by process id, start time and command line, is sent a normal terminate signal. Once its lock is released the conversation is resumed here. |
| Anything else: an app, an app server, a busy Codex, several processes, one process with several conversations open, a process that cannot be read, another Mac | A plain message; nothing is changed. |

A Codex counts as idle when it has written nothing to its log for two minutes, runs no tool of its own, and its
agent does not report a turn in progress. The click never ends a tmux session, never ends or changes the
conversation, never touches a process it cannot tie to that conversation, and never escalates past the terminate
signal. Bring Session Here… stays beside it for choosing a conversation by hand.

## Stopping lanes and orphans

A backend that can end its session sets `canStop` and implements `stop`:
`ClaudeBackgroundLaneBackend` runs `claude stop`, and a `CommandLaneBackend`
runs its `stopCommand` (killing the tmux session, say). The lane's menu gains
Stop Agent…, which asks first. The conversation is kept, so opening the lane resumes it.

Closing a row never stops its session (`closeStopsLane` is no longer used):
the session outlives the row as it outlives the app, and shows in the Detached section until it is attached
again or stopped.

Add a `LanePresenceSource` (`TmuxPresenceSource` lists tmux sessions with
their attached-client counts) to the status feed, and turn on
`highlightsOrphans`. Then a lane whose session runs with nothing attached
anywhere is drawn as an orphan, so a stray can be reattached or stopped.
Leave it off where lanes are kept running on purpose.

## Finding lane sessions with no row

`LaneBackend.discoverSessions()` returns the backend's own lane sessions
running now, for the store's Detached section (see the README). It returns
nothing by default, and a backend must never list sessions that are not its
lanes. The store calls it at launch and about every ten minutes (stretched
fourfold while the app is in the background, in Low Power Mode or hot), one
backend at a time, skipping a sweep while the last is still going.

Give a tmux lane backend its naming so it can list and attach by name:

```swift
CommandLaneBackend.tmuxLane(id: "claude", displayName: "Claude", command: "my-lane-wrapper",
                            statusAgent: "claude",
                            tmuxSessions: TmuxLaneSessions(prefixes: ["lane-"],
                                                           sessionName: { "lane-" + $0.title }))
```

`prefixes` (or `matches`) decides which sessions are lanes. With neither,
nothing is listed. `isRelevant`, in place of both, decides from the whole
`DiscoveredSession`: its name and the folder its active pane is in
(`#{pane_current_path}`). It is for wrappers whose session names carry no
prefix, where only the folder tells the app's lanes from everything else on the
tmux server. `ClaudeBackgroundLaneBackend.isRelevant` does the same for
background sessions, whose folder is the `cwd` in `claude agents --json`.
Neither rule starts a process; the folder comes with the listing. `sessionName`, when the app knows how its wrapper names a
lane's session, makes rows and sessions match by name instead of by folder.
Listing is one `tmux list-sessions` at background priority with a five-second
timeout, through the package's two shared helper slots.

A lane found this way carries `sessionName`. Its terminal runs
`tmux attach-session -t =<name>` (an exact match), falling back to the
wrapper when the session has ended, and Stop runs `tmux kill-session -t =<name>`.

## Lanes on another machine (untested)

`TmuxLaneSessions.host`, off by default, puts a tmux backend's lanes on
another machine reached over ssh. It has not been tried on real machines yet;
treat it as a starting point.

```swift
TmuxLaneSessions(prefixes: ["lane-"], host: "user@build-host", remoteTmux: "/opt/homebrew/bin/tmux")
```

- A lane whose session name is known runs
  `ssh -t -o ConnectTimeout=5 -- <host> '<tmux> attach-session -t =<name>'`.
  Any other lane runs its wrapper command on the host the same way, so the
  wrapper must be on the host's PATH for an ssh command.
- The host is passed after `--`, and must look like a host name, `user@host`
  or an address: a leading dash, spaces, quotes or shell characters are
  refused, and the lane prints why instead of connecting. The remote command
  is quoted once for the host's shell and again for the local one.
- `remoteTmux` is the tmux on the host. An ssh command does not read the
  login shell's PATH there, so a full path is often needed.
- Discovery over ssh happens only when the host is set: the same
  `list-sessions` in `BatchMode`, so it never prompts, at the same slow
  cadence with a timeout of the connect timeout plus ten seconds. It needs an
  ssh agent the app can reach without a shell, such as the system one.
- Stop runs `tmux kill-session` on the host by name. The app's own
  `stopCommand` runs locally, so it is not used for host lanes.
- Status hooks run on the host and write its status folder, not this Mac's,
  so host lanes show no status unless the app brings those records over.

## One lifecycle for every Claude row

A Claude row is identified by the exact session id its own terminal attached, read from the pane's process tree
(`claude attach <id>`), whichever backend started it: a tmux wrapper row, a `ClaudeBackgroundLaneBackend` row, a bound row or a
found row. Nothing is matched by name or folder.

- **Select** (a click, the arrow keys, a jump shortcut, Go to Lane, a card on Home, the lanes coming back on screen, a restore,
  the other Mac's selection, a found session folding in) shows the row. See the section below.
- **Resume** (the pane's button, Open and Reattach in the menus, double-click, Return, a message sent to the row) asks the agent itself, once, with
  `claude agents --json --all`. A session with a worker is attached. A stopped one, or one that is `done` with no worker, is
  continued as a background session with `claude --bg --resume <conversation id>`, and the pane attaches the id that printed.
  The row records that id, so it follows its session to a new id. If the list cannot be read, the shared list decides; if
  neither can, the session is attached.
- **`/exit`, the left arrow or the session ending** ends the sessions screen Claude Code would show: the app watches the pane's
  process and every descendant, and ends a process that becomes `claude agents`. The row closes, and a fixed row the app lists
  is put away as an unattached row, with no error bar. The session keeps running and is hidden so it does not come back.
- **Close** (the menu, Delete, command-W) detaches, hides the exact session it left running, and removes the row. A fixed row
  is put away the same way and stays. Command-W is always the lane's, never the window's. Close never ends a session.
- **Stop Agent** ends the exact session by its id.
- **Status** follows the agent's own list: a hook's record older than the list, for a session the list no longer shows, reads
  as ended, so a stopped session is never shown running.

## Selecting a row never starts anything

This holds for every backend: Claude background rows, wrapper rows, Codex rows, plain commands, an app's fixed rows, found
rows and rows on another Mac.

- `AgentLaneStore.open(_:focus:origin:intent:)` takes a `LaneOpenIntent`. The default, `.select`, attaches a row only when that
  exact session is known to be running, with a launch that only attaches. A session that is stopped, was never started or is
  not known yet is not started. `.resume` starts it, and only a command of the person's passes it. `attachInBackground` and
  `openSelected` select; `reattach` resumes for the person and selects for anything else; `add` and `openNewLane` start the lane
  for the person and only show it for the app, unless they are given an intent.
- "Known to be running" is `runAnswer(for:)`: the tmux name a presence source lists, the session the row's Mac lists, the exact
  id the row owns, or that id in the agent's shared list. Sharing the row's folder is not enough. A Claude session the list
  calls `done` or `blocked` is running only while a worker runs it (`status` or `pid` is set): one waiting on a permission
  prompt attaches, one whose worker has been retired shows Resume. A backend that does not keep
  running when detached has nothing to attach, so its rows wait for the button.
- A row shown before its session was known, or while it was stopped, attaches by itself when that session is seen running. A
  row the person detached does not.
- `claude attach <id>` opens a stopped session again, so every attach nobody asked to start anything asks
  `claude agents --json` in the same shell first (`ClaudeAttachGuard.runningCheck`) and ends without attaching when the id is
  not running there. `tmux attach-session` on an exact name cannot start one.
- An unattached row's pane shows the end of its conversation, read off the main thread, what is known about the session, and one
  button: Resume, or Start Session when there has never been one.

## Room for more

A backend that serves models from elsewhere (local models on other machines,
say) conforms to the same protocol: its `launch` attaches whatever keeps that
conversation alive, and it reports status through the feed folder or a
`LaneStatusSource`.

## Starting a new lane on a prompt

`AgentLaneStore.openNewLane(in:firstPrompt:)` opens a lane with a session of its own and sends its agent one prompt, as if
the person typed it and pressed Return. It returns the lane once the agent has taken the prompt, and throws a
`FirstPromptError` otherwise; `error.lane` is the lane that was left open, when there is one.

- The prompt is held by that one call and stored nowhere, so an attach, a restore, Resume and the lane's other Macs never
  send it.
- It is typed into the terminal, so a backend needs nothing for it: it works for an agent run directly and through a wrapper,
  tmux or ssh. The backend has to run Claude Code or Codex; any other throws `takesNoPrompt` before anything starts.
- It is typed only at the agent's own empty prompt. An agent that first asks something, such as whether to trust the
  folder, is left alone, and the call throws `notReady` after `timeout` (60 seconds).
- A wrapper lane that starts on another Mac is named by the time, since this Mac cannot see which numbers are in use there.
