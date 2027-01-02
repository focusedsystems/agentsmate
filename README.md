# AgentsMate

Agents mode for macOS apps: a sidebar of agent lanes and a live terminal for
each, inside the app. Every lane attaches a persistent session (a tmux lane, or
a Claude Code background session), so the conversation open in the app is the
same one other terminals and devices see.

- **`AgentsMate`**: `AgentLaneStore`, `AgentsModeView`, `AgentLaneCommands`,
  the SwiftTerm view, and the lane backends.
- **`AgentsMateStatus`**: the lane status feed, without AppKit.
- **`AgentsMateChat`**: a headless `claude -p` stream-json conversation.
- **`agentsmate-status`**: the Claude Code hook and Codex notify writer that
  feeds lane status. See [docs/status-feed.md](docs/status-feed.md).

macOS 27 or later. SwiftTerm is held below 1.12, whose Metal shaders do not
build with the Command Line Tools alone.

## Use

Add the package pinned to a revision:

```swift
.package(url: "https://github.com/focusedsystems/agentsmate.git", revision: "<commit>")
```

Create one store for the app, register its backends, and give it lanes:

```swift
let store = AgentLaneStore(
    configuration: .init(termProgram: "MyApp", defaultsPrefix: "agents."),
    backends: [CommandLaneBackend.tmuxLane(id: "claude", displayName: "Claude",
                                           command: "my-lane-wrapper", statusAgent: "claude")])
store.sync(lanes: [AgentLane(id: "docs", title: "Docs", symbol: "book",
                             directory: docsFolder, backendID: "claude")])
```

Show it with `AgentsModeView(store:labels:empty:)` and add
`AgentLaneCommands(store:)` to the scene's commands.

An agent can label its own row: each lane's environment has
`AGENTSMATE_SESSION`, a path where it may write `{"title": "…", "section": "…"}`.
A name the person gives the row wins over that, which wins over the task in the
agent's terminal title.

Backends and the case for each: [docs/backends.md](docs/backends.md).
Every Mac showing the same lanes, and running a lane on another host:
[docs/shared-lanes.md](docs/shared-lanes.md).

## Summaries

Set `Configuration.summaryModel` (such as `"haiku"`) to give each row a one-line
summary that leads with the work, then where it stands: "Billing export: CSV
writer done, upload step next". Each lane is summarised by its own agent, as a
short call on the person's own account:

- Claude lanes run `claude -p --model <summaryModel>` with no tools, MCP
  servers, hooks, slash commands or saved session, and only local settings.
- Codex lanes run `codex exec --ignore-user-config --ephemeral --sandbox
  read-only` with hooks and the shell tool off, at low reasoning effort, on
  `Configuration.codexSummaryModel` (nil is Codex's default model).

Both run at background priority in an empty folder with a clean environment
and a timeout. At most two run at once. A lane is summarised again when a new
prompt arrives, and at most every three minutes while only the reply changes.
A failure (not signed in, a rate limit, a missing CLI) pauses that agent's
summaries for ten minutes. Summaries are kept in
`~/Library/Caches/<bundle id>/agent-summaries.json` (`summaryCacheFile`), with
fingerprints of the prompt and reply they came from and no conversation text,
so a relaunch shows the last line at once. Apps can add or replace a summarizer
for an agent with `Configuration.summarizers` and the `LaneSummarizing`
protocol.

`AgentLaneSettingsSection` shows a "Summarize sessions" switch while
`summaryModel` is set, saved under `AgentsModeKeys.summarizeSessions` and on by
default; `store.summariesEnabled` is the same switch. Nil `summaryModel` keeps
summaries off whatever the switch says.

`Configuration.rowStyle` picks the row layout. `.standard` (the default) keeps
the name first and shows the summary as the status line while the agent is not
working. `.summaryFirst` leads every row with the summary and puts the name in
semibold beneath it. Search matches the summary and the person's recent
prompts, the row's hover adds the agent's last reply, and the row's menu and
the Agent menu have Copy Summary and Copy Last Prompt.

A row also shows the title the person gave its session as a subtitle between
the name and the summary: a Claude `/rename` (read from the conversation file)
or a Codex thread name (read from Codex's `session_index.jsonl`). A leading
"<row name> · " is dropped, since the row already says it, and the subtitle is
hidden when it is the row's name. The row's name and the title stay in sync both
ways (see "Renaming the agent's session"). It follows a rename on the next
transcript sweep, and `displayed.json` rows carry it as `session_title`.

Terminals start one ⌘+ step above `Configuration.baseFontSize`
(`AgentLaneStore.defaultFontStep`), so every app's default is a point larger
without changing its own base. Zoom adds to that size and ⌘0 returns to it.

## Inbox and messaging

`AgentInboxView` lists every lane that has stopped for the person. Asking You
holds the lanes asking a question or permission and any lane whose
notification has not been read; Finished holds the lanes that ended a turn and
the ones a daemon's session list reports idle. Each row shows the lane's
summary, what the agent last said, and the pull requests it posted as chips.
Double-click a row or press Return to show its lane. Mark Read and Mark All
Read are on the row's menu, the inbox toolbar and the Agent menu
(`store.markRead(_:)`, `store.markAllRead()`). Chips open through
`store.onOpenPullRequest`, or the default browser when it is nil. Transcript
text is written by the agent, so a link is collected and opened only when
`PullRequestLink.isTrusted(_:)` accepts it: `https`, a GitHub or Azure DevOps
host exactly, no user, password, port, query or fragment, and a pull request
path.

Put the inbox in a `Window` scene and give its id to the store, and the
sidebar's foot gets an inbox button with a badge counting Asking You, beside
the usage meter:

```swift
Window("Agent Inbox", id: "inbox") { AgentInboxView(store: store) { _ in showAgents() } }
AgentMessageWindow(store: store)
```

```swift
AgentLaneStore.Configuration(termProgram: "MyApp", inboxWindowID: "inbox",
                             messageWindowID: AgentMessageWindow.defaultID)
```

Message Agent (⌥⌘K, rebindable as `.messageAgent`) is in the Agent menu and
on every row's menu. With `messageWindowID` set it opens `AgentMessageWindow`:
a target picker that starts on the selected lane, a message field where Return
sends and Option-Return starts a new line, and ⎋ to close. Without it, the
sidebar's alert does the same job. Sending types the text into the lane's
terminal and presses Return. A lane not attached here is attached in the
background first (`store.attachInBackground(_:)`), without moving the
selection or the keyboard, and the text waits until its agent takes a paste.
If nothing takes it within 20 seconds it goes on the clipboard instead.
`store.message(_:to:)` is the same send for an app's own surfaces.

## Usage meter

The sidebar's foot always carries the Claude and Codex meters
(`AgentUsageFooter`), whichever backend the app defaults to. With no
`Configuration.usageSources` an app gets `AgentUsageSources.standard()`:
Claude from the status-line cache under `~/.claude`, Codex from its own
session files. An agent with no current reading stays in the footer as "Usage
unknown". The cache on this Mac is read first. A Mac whose agents run
elsewhere has none, or an old one, so the cache on the agent hosts registry's
hub (`~/.config/agent-hosts`) is read over `ssh` with BatchMode, at most once
a minute and off the main thread, and the freshest reading is shown; a Mac
that is itself the hub never uses `ssh`. An app passes
`AgentUsageSources.standard(claudeHost:fallbackHosts:)` to name the hosts
itself, or `fallbackHosts: []` to read this Mac only.

`Configuration.usageSources` replaces the defaults.
`KeyValueUsageFileSource` reads the `KEY=VALUE` file a status-line helper
writes. A window whose reset has passed is left out, and a file older than an
hour (`maxAge`) counts for nothing, so an agent with no current reading shows
as "Usage unknown" rather than with old figures. On a Mac whose agents all run
elsewhere, `KeyValueUsageCommandSource` reads the same form from a command the
app supplies, such as `ssh` to the Mac that writes the file. It runs at most
every five minutes, at background priority with a timeout, and doubles the
wait after each failure, up to an hour. AgentsMate does not fetch the figures
itself: the service that reports them wants the account's web sign-in, which
a package has no business holding.

```swift
KeyValueUsageCommandSource(agent: "Claude",
                           command: ["/usr/bin/ssh", "-o", "BatchMode=yes", "--", host, "cat .usage-cache"])
```

## Pull request ledger

Every pull request link an agent posts is kept in its lane's ledger, for
GitHub and Azure DevOps links that `PullRequestLink.isTrusted(_:)` accepts. The
ledger outlives the conversation and the app: it is saved to
`~/Library/Caches/<bundle id>/agent-pull-requests.json`
(`Configuration.pullRequestLedgerFile`, nil keeps it in memory), holds the
newest twenty links per lane, and drops a lane that gained no link for thirty
days. `session.pullRequests` lists them, oldest first, as `LanePullRequest`
values with a number, title, state and repository once looked up.

A `PullRequestResolver` looks a link up. The package ships
`GitHubPullRequestResolver`, which runs
`gh pr view --json title,state,number,isDraft,headRefName -- <url>` with the person's own
`gh` sign-in, at background priority with a fifteen-second timeout. Apps add
others, such as one for Azure DevOps or a GitHub Enterprise host, with
`Configuration.pullRequestResolvers`; the first whose `canResolve(_:)` accepts
a link answers it, and the built-in one is asked last. A link no resolver takes
is kept and shown by number only.

A new link is looked up as soon as it is read. Open and draft pull requests are
asked about again every five minutes, on a timer that runs only while one is
open and backs off with the rest of the package. Merged and closed ones are
final and never asked about again. At most two lookups run at once, and a
resolver that fails is left alone for ten minutes, keeping what it said last.

Claude Code keeps its own pull request status cache, `gh-pr-status-cache.json`
in its config folder. When it is there it is read once at launch as a warm
start for GitHub links (`Configuration.pullRequestSeedFile`, nil skips it).

The inbox's chips and the sidebar row's chips show each pull request's state as
a colour and a symbol: green open, grey draft, purple merged, red closed. The
row shows the newest two and counts the rest, its hover lists them all, and the
row's and the inbox's menus have a Pull Requests submenu that opens each one
through `store.open(_:)`, which uses `store.onOpenPullRequest` like the chips
do. The pull request `gh` finds for the folder's branch (`showsRowMetadata`)
still shows for a lane whose agent has not posted it, and is left out when the
ledger already has it. When the ledger already tracks a pull request whose head
(`PullRequestDetails.headBranch`) is the folder's branch, in the repository the
folder's `origin` points at, the row takes it from the ledger and `gh` is not
asked about the branch at all. `store.recordPullRequests(_:for:)` adds links an
app learns of another way.

## Links in the terminal

⌘-click a link in a lane's terminal to open it: an OSC 8 hyperlink, or a plain
`http://` or `https://` URL printed in the output. A plain URL is found on the
row that was clicked only, ends at whitespace, quotes or angle brackets, and
drops trailing punctuation and closing brackets it did not open. Holding ⌘
shows an OSC 8 link's target before the click.

Set `store.onOpenLink` to route links yourself. It gets the URL and the lane
it was clicked in, and returns whether the app handled it:

```swift
store.onOpenLink = { url, laneID in
    guard url.host == "code.example.com" else { return false }
    showInApp(url, from: laneID)
    return true
}
```

When it returns false or is nil, `http`, `https` and `mailto` links open in the
default app. Any other scheme, `file:` included, reaches the hook and nothing
else. `TerminalLinks` has the parsing and scheme rules for an app that wants
them.

## Renaming the agent's session

Renaming a lane (`store.rename(_:to:)`) also renames the agent's own session
when its backend has a `renameCommand`: a format with `%@` for the name.
`CommandLaneBackend` sets `/rename %@` when its `statusAgent` or its command's
program is `claude` or `codex`, and nil otherwise; set the property to change
it or turn it off. `ClaudeBackgroundLaneBackend` has it too: an attached row
(`claude attach` running in its pane) is Claude Code's own input line, so it is
typed there the same way. A row that is not attached keeps the rename queued;
renaming never attaches or wakes a session.

The command is typed only when it cannot disturb anything:

- the lane is attached here and the agent has the terminal;
- the agent is not running a turn or asking permission; and
- the agent's input line reads as empty.

The input line is read from the screen under the cursor
(`AgentPromptLine`). Claude Code's `❯` between two rules, its older `│ >` box,
and Codex's `›` are known; dim text after the marker is a placeholder. Text
after the cursor, a second line of input, a menu, a screen scrolled back, or any
other layout means nothing is typed, and the row says why for a few seconds
(`session.renameNotice`). The text goes in first and Return follows 150 ms
later in a write of its own, because a remote pane drops a Return sent with
the text. Restoring a workspace and duplicating a lane name the row only.

The person's switch is `AgentsModeKeys.renameAgentSession` ("Rename the agent's
session too" in `AgentLaneSettingsSection`), on by default and shown when a
registered backend can rename. `store.renameAgentSession(_:to:)` sends the
command by itself and returns an `AgentRenameOutcome`.

### Row to session: typed, queued until idle

Neither agent offers a rename for a live session from outside. `claude` takes a
name only at launch (`--name`), `claude agents` and its daemon have no rename,
and Codex's app-server `thread/name/set` only reaches threads that server has
loaded, not a terminal session running its own. Writing `session_index.jsonl`
is not picked up by a running Codex, and writing an agent's files is not ours
to do. So the one route that works on a live session is the agent's own
`/rename`, typed at its input line under the rules above.

A rename that cannot be typed yet (the agent is working, asking permission, has
text in its input, is not in front, or the lane is not attached) is queued, not
dropped. Each transcript sweep retries it, and it is typed once the agent is
idle with an empty input line. Renaming the row again replaces the queued name.
An agent that has no `renameCommand`, or the switch being off, drops it.

### Session to row

When the agent's session title changes (a Claude `/rename`, a Codex thread
name), the row's name becomes that title. The title must read the same on two
sweeps in a row, so one in the middle of changing is not taken. Adopting a title
only sets the row's name; it never queues a rename back. While a row rename is
queued or just typed, the agent's old title cannot overwrite it, until the title
shows the new name or 30 seconds pass. A title the row already holds, or has
already settled with (kept in the defaults under `AgentsModeKeys.titleSync`), is
ignored. The switch above turns both directions off.

### Empty name

An empty name returns the row to its automatic name and drops any queued
rename. Claude Code and Codex have no command that clears a session title, so
the agent's title is left alone, and the title it has at that moment is marked
settled so it is not taken back as the row's name. A later change to it is.

## Lanes that survive anything

### Detached sessions

At launch, and then about every ten minutes, the store asks each backend for
the lane sessions it can see (`LaneBackend.discoverSessions()`). A session no
row attaches goes into a Detached section at the foot of the list, as a row
that has not been started. A backend lists only its own lane sessions, never
everything a tmux server or daemon holds:

- `CommandLaneBackend` lists nothing unless it has `tmuxSessions`, and then
  only the tmux sessions whose names start with one of its `prefixes` (or that
  its `matches` rule accepts).
- `ClaudeBackgroundLaneBackend` lists Claude Code's background sessions from
  the `claude agents --json` list every app shares, never interactive ones.
  `isLaneSession` narrows it; `discoversSessions = false` turns it off.

Where a lane's name carries no mark of its own, its folder says whose it is.
Both backends take an `isRelevant` rule that sees the whole
`DiscoveredSession`, its name and its folder, in place of the name rule, and
`DiscoveredSession.isInside(anyOf:)` keeps the sessions working in the app's
folders or anywhere below them. The rule runs off the main actor, so the app
hands it folders it can read from any thread, here `appFolders()`:

```swift
TmuxLaneSessions(isRelevant: { $0.isInside(anyOf: appFolders()) })
```

A row claims a session by the name its backend knows it by
(`LaneBackend.sessionName(for:)`, `TmuxLaneSessions.sessionName`), else by the
name its status matches, else by folder. A row on a backend that did not list
the session claims it by name only, so a wrapper lane that attaches a tmux
session or a Claude Code background session of the same name keeps it out of
Detached, while a Codex lane in the same folder as a Claude one does not.

A row also holds a session whose own id it knows, whatever either is named:
the id its status is matched by (`LaneStatusMatch.session`, which a
`sessionIDFile` gives) or the one its status record carries. Claude Code
background sessions carry their ids, so a wrapper that starts one under a name
of its choosing keeps it out of Detached. A Claude row that knows no id holds
the one background session working in its folder, when there is exactly one.
When a row attaches, it is matched against the last sweep at once and again a
moment later, once its wrapper has recorded the session, so a Detached row for
the same session goes then rather than at the next sweep.

### Closing a row leaves its session running

Closing a row ends its terminal here and nothing else: the session it attached
keeps running, shows in the Detached section, and is the same conversation
when it is opened again. Stop Agent… (after a confirmation) is what ends it.
The row's menu names them apart, Close (Keep Running) and Stop Agent…, and
every app shows the same menu, defined once in `LaneMenuPlan`; an app adds its
own items after the shared ones through `rowActions`. The menu bar's Agent menu
lists the selected lane's same commands. `Configuration.closeStopsLane` is no
longer used: closing never stops a session. There is no Detach command: Close
(Keep Running) is the way to leave a session running without its terminal.

### The New Session menu

One menu, built from one definition (`AgentLaneStore.newSessionMenuNodes(scope:)`), in every
app: the list's +, a section's +, the empty space's menu and the Agent menu. Top to bottom:

- **Default Agent in** _the main folder_, when the app gave one.
- The **workspaces**, each section's under its own disabled heading, in the sidebar's
  section order. An item shows the workspace's icon and name, and on the right how many
  sessions run in that exact folder: "running" with a green dot for one, "N running" for
  more, "stopped" with a hollow dot when only stopped rows are there, nothing otherwise.
  Matching is by folder only, never a prefix or a title.
- **Open Workspace…** (⌥⌘O, rebindable under Go to Lane's shortcuts as Open Workspace): a
  panel with a search field and a list over every workspace, for an app with dozens of
  folders. Type to filter by name or section, Return opens, Escape closes.
- **Other Folder**, a submenu: **Claude…**, **Codex…** and **Terminal (zsh)…**, which ask for
  a folder. An app that registered no backend for one gets a standard one when the item is
  chosen (Claude as a background session, Codex and the terminal run directly;
  `Configuration.offersAllAgentsEverywhere`, on by default). A program that is not installed
  shows its item disabled, never hidden.
- **Open Past Session…** and **Open Session by ID…**.

There is never a submenu per section, however many workspaces there are: a long list scrolls.
A section's own + shows the same menu with only that section's workspaces.

Choosing a workspace opens it, one click deep: if a session runs in the folder its row comes
forward and attaches (the most recently active one when several run); otherwise a stopped row
is continued (the one Open action); otherwise a new session starts there, in the workspace's
section. Holding ⌥ turns every workspace item into **New Session in** _name_, which always
starts a new session.

A workspace is a folder on a host: `WorkspaceEntry.host` names the host as the hosts registry
does, and nil is this Mac. Rows and sessions count toward a workspace only when both folder and
host match exactly, so a hub row and a local row in one folder are two entries; the menu and
palette add " on _host_" to the name only where one folder is listed on two hosts. A new session
in another Mac's workspace is started on that Mac through the app's wrapper backend (the persistent
command backend that names a variant): the workspace's rows' own wrapper, else the wrapper for
the agent it runs. The new row has the entry's host, the next free variant, and the row's name
and the session's name follow the one rule; the wrapper runs the session on the host from the
lane's host, this Mac attaches it, and the row joins the shared lane list. Nothing starts
locally. With no such wrapper (an app that has only Claude background sessions), a copy of one of
the workspace's rows is used when Duplicate can make it; otherwise choosing the workspace
attaches or continues its rows, and the ⌥ "New Session in" alternate is disabled with a tooltip
saying why.

Where the workspaces come from: an app gives its own list, or leaves it nil and the store
derives one entry per section and folder from its rows.

On the configuration the app already builds:

```swift
configuration.workspaces = {
    [
        .init(id: "lantern", name: "Lantern", folder: lanternURL, section: "Garden", icon: .symbol("lightbulb")),
        .init(id: "meadow", name: "Meadow", folder: meadowURL, section: "Garden"),
    ]
}
```

The list's +, a section's + and anything else that can show an `NSMenu` pop
`NewSessionMenuBuilder.makeMenu`, which draws the state at a right tab stop and adds the
⌥ alternates. SwiftUI menus (the Agent menu, the list's empty-space menu) have neither a
right-aligned column nor alternates, so they draw the same nodes with the state after the
name, and holding ⌥ while choosing a workspace starts a new session.

The menu never says how a session is hosted: no tmux, background, remote or
direct. That is Settings › New Sessions › Sessions Run As (`LaneHosting`):
Automatic uses what the app registered (a persistent session, else direct,
else a Claude background session); the other choices pick a matching backend
when the app has one. The default-agent plan behind a new lane follows the
same choice.

**Open Past Session…** is in every New Session menu (the list's +, a section's
+, the empty space's menu and the Agent menu), not in a row's menu. It lists
the conversations in the folder of the lane the list shows as selected, on the
Mac that lane runs on; a section's menu counts only a lane in that section.
With no such lane, or while All Agents shows, it is off. Opening the list
attaches, resumes and starts nothing: that happens only when a row is chosen.

A Detached row's menu, and the Agent menu for the selected one:

- **Reattach** attaches the session in place; the row stays in Detached.
  Clicking the row does the same.
- **Keep in Section** saves it as a lane of the person's own: it moves into a
  section, attaches, and the restore snapshot and workspaces record it with
  its session's name (`AgentLane.sessionName`).
- **Stop Agent…** ends it, where the backend can (tmux by name, `claude stop`).

Detached rows are left out of the restore snapshot and workspaces; the next
launch finds them again. `Configuration.findsDetachedSessions` (on by default)
turns the sweep off, and `store.sweepForDetachedSessions()` runs one now.

### A restore snapshot that is always current

Once the app has run `restoreAtLaunch()` or `performLaunchBehavior()`, the
store writes the restore snapshot by itself about two seconds after the lanes,
the selection or what is attached changes, on a background queue, with an
atomic replace of the workspaces file. A crash or a reboot then reopens what
was open. `saveRestore()` at quit still writes it at once.

The snapshot (`store.restoreSnapshot()`) holds the lanes the person opened
that are attached here, plus those a restore brought back that have not been
shown yet, and marks the selected one. "Reopen the lanes open at quit" keeps
its meaning: it decides whether that snapshot is reopened at launch.

#### What attaches at launch

The restore brings back rows only. Once it has settled, launch also reattaches
every row whose exact session still runs, and does the same for each row that
appears later: the restore snapshot's, and also saved and shared lanes, found
rows and rows for sessions on the hub. Every app does this, with no setting:

- A tmux lane (`keepsRunningWhenDetached` with `tmuxSessions`) attaches when
  the same tmux session name is listed on the same host: by the presence
  sources for a session on this Mac, or by that host's answer to the host
  listing (`Configuration.hostSessions`) for any host, this Mac included.
- A Claude background lane attaches when the host listing shows the same
  session id running on its host. On this Mac it also attaches when the list of
  running sessions (`claude agents --json`) shows the exact id the row owns or,
  for a found row, is named by, with or without a hosts registry. A name or a
  folder never picks the session.
- A found row attaches the same way, by its own exact session; a found row for
  a session on the hub attaches over ssh once the hub lists that session.
- Each attach is the attach-only launch. It selects nothing, shows nothing,
  takes no focus and claims no ownership, so what shows stays All Agents or
  the selected lane (`launchShows`). It never resumes, creates, stops or
  renames anything.
- A session that has ended stays an inactive row and nothing starts, not even
  when it is clicked; its pane's Resume continues it.
- A host that has not answered is waited for, and one that never does leaves
  its lanes inactive.
- A lane on any other backend, such as a Codex lane that is not in tmux, is
  never attached by itself, so one conversation never gets a second agent
  process.
- A row in Active is attached. Active counts a row that is attached here or
  is being attached at launch (it is queued and its session runs). A session
  that runs with no terminal here and cannot be attached by itself does not
  count as active.
- With shared restore on (`OpenLaneSync.sharedRestoreEnabled`), the open-lane
  coordinator does this and this step is skipped.

## All Agents

Agents mode opens on All Agents: every active session in the app's lanes on
one board, the detached sessions found in its folders included, in three
columns: Needs You, Working, and Idle & Done (finished within the last day).
Each card shows its status, title, section, the question or permission it
waits on (else its summary), up to four pull request pills and how long since
it last did anything. Click a card, or move with the arrow keys and press
Return, to open its lane; the contextual menu is the sidebar row's. Typing
filters the board, and the sidebar's status filters apply too. While hosts are
still being asked (`Configuration.hostSessions`) or the first look for
detached sessions runs, the header shows how far each host has got; the board
fills in as they answer.

All Agents sits at the top of the sidebar (a robot, Lucide's `bot`, since
macOS has no robot symbol), on View > All Agents (⇧⌘H, rebindable; ⌘0 stays
Actual Size), at the top of the lanes' menu, and on Escape in the sidebar.
Launch shows it, and attaches nothing for the card the person has not picked
except every row whose exact session still runs, which attaches in the
background (see "What attaches at launch"). Set
`Configuration.launchShows = .selectedLane` to show the selected lane at
launch instead, or `showsHome = false` to leave it out. The API and saved keys
keep its first name, Home.

All Agents always shows every lane in four columns, Needs You, Working,
Idle & Done and Not Running, empty ones included, even with no lanes at all.
Search and the sidebar's Show Only filters narrow the cards in the columns but
never remove a column. The sidebar's Active filter does not apply to it:
`opensActiveOnly` still turns Active on in the sidebar at launch, and All
Agents shows the stopped lanes regardless.

At launch the store reads a live snapshot, `LiveSessionSnapshot`, from
`Configuration.liveSnapshotFile` (by default
`~/.local/state/agentsmate/live-sessions.json`), so the board shows active
sessions before any host answers. An outside watcher writes this file;
its format is documented on the type. The snapshot only seeds what is shown.
It never starts or attaches a session, and it is replaced as the status
feed, the first sweep and each host's listing come in. A lane takes a
snapshot entry only on an exact match, on the lane's own host: the app lane
id, the short id or the tmux name. A folder never matches. Found sessions
come from the snapshot only within `sessionScope`; with no scope, none are
shown. The file is ignored when it is missing, malformed, more than 30
minutes old, owned by another user, or writable by group or others. A host
that has not reported lately keeps its cards, marked with when it was last
seen.

## What the app shows

A running app writes what its sidebar and All Agents board show to
`~/.local/state/agentsmate/<bundle id>/displayed.json` (under
`$XDG_STATE_HOME` when that is an absolute path), so another tool can check
a sidebar without a screenshot. The folder is mode 700 and the file mode 600,
replaced atomically, about a second after anything shown changes. Set
`Configuration.displayedExportFile` to another file, or to nil to turn it off;
it defaults to nil outside an app bundle. `Configuration.agentsMateCommit`
(or an `AgentsMateCommit` key in the app's Info.plist) fills `app.agentsmate_commit`.

Read it, and set it against the live snapshot:

```
agentsmate-status displayed --app com.example.app
agentsmate-status displayed --app com.example.app --compare ~/.local/state/agentsmate/live-sessions.json --json
```

The full schema is in [docs/displayed-export.md](docs/displayed-export.md).

## Sidebar shape

Four choices shape the sidebar. Each app sets the default in
`Configuration`, and the person can change it under Settings, in
`AgentSidebarSettingsSection` (part of `AgentLaneSettingsSection`, or
`AgentSidebarSettingsControls` on its own). The person's choice is saved
under the app's `AgentsModeKeys` prefix and applies at once.

- **Show section headings** (`showsSectionHeadings`).
- **Show lane icons** (`showsLaneIcons`). Off, a row shows only its status
  dot.
- **Show pull request pills** (`showsPullRequestPills`). Off by default: a
  row and an All Agents card draw no pill for their pull requests. They stay
  in the row's menu and hover.
- **Parallel sessions** (`parallelSessions`). A session found for a lane is
  either a row of its own, as top-level as the lane's row, or indented under
  it. It follows that row either way. Unless the person gave it an icon, it
  draws the lane's icon. Its own title tells the two apart.

Rows in no section lead the list, above the first section, with no heading.
A section with no rows is left out, though it is still offered in Move to
Section, and New Section… on a row's menu moves that row into the new
section. The app's sidebar accessory and the + menu sit in the bar above the
list. Each section's heading keeps a + for that section only.

## Sections and navigation

Every section header has a + menu listing the registered agents. Choosing one
asks for a folder, then starts a lane there in that section and selects it;
cancelling changes nothing. The chooser opens at the selected lane's folder
when it is in that section, else the section's first lane's.
`Configuration.chooseFolder` supplies the chooser; the default is an
`NSOpenPanel` sheet (`AgentLaneStore.chooseFolderWithOpenPanel(startingAt:)`),
and an app can offer its own recent folders or repositories instead. A folder
another lane of that agent already uses gets a session of its own
(`AgentLane.variant`), so the new lane never attaches the old one's
conversation. The same items are in the header's menu as New Lane in Section,
and in the Agent menu for the selected lane's section. The first header keeps
the app's accessory beside its +. Code can do the same with
`store.newLane(in:backendID:)`.

Every group folds, the lanes in no section included
(`LaneLayout.unsectionedKey`, `LaneGroup.collapseKey`). Collapse Other
Sections, in the header's menu, the Sort and Sections menu and the Agent
menu, folds every group but one (`store.collapseOtherSections(than:)`).
Rename Section edits the name in the header: Return or clicking away keeps it,
⎋ puts it back. Drag a header onto another to put that section before it
(`store.moveSection(_:before:)`); Move Section Up and Down stay in the menu for
the keyboard.

Search matches a lane's name, folder, summary and recent prompts, and the name
of its section: a section whose name matches shows all its lanes, opened for
the search without changing how it was folded.

Active shows the lanes attached here and any lane whose session waits for the
person, attached or not, so a question is never asked from no sidebar. Beside
Active, Running and Needs You, an Idle chip shows the lanes that are
alive but neither working nor waiting for the person; the chips are also
toggles under Show Only in the Sort and Sections menu. Chips that would leave
the list empty turn themselves off: when a lane stops running under Running,
or when a new chip cannot be combined with the others, in which case the new
one stays. Only a search that matches nothing leaves the Show All overlay.

`AgentLaneHistoryButtons(store:)` is a Back and Forward pair for the app's
toolbar, on the same history as the Agent menu's Back and Forward:

```swift
.toolbar { ToolbarItem(placement: .navigation) { AgentLaneHistoryButtons(store: store) } }
```

## Reopen As

Reopen As restarts the selected lane on another agent. Each choice the app
offers has a kind, and each kind has the same rebindable shortcut in every
app:

| Kind            | Default |
| --------------- | ------- |
| Same Agent      | ⌥⌘R     |
| Claude (remote) | ⇧⌘C     |
| Codex (remote)  | ⇧⌘X     |
| Claude (direct) | ⌥⇧⌘C    |
| Codex (direct)  | ⌥⇧⌘X    |

An app maps its own backends onto the kinds. `.sameAgent()` starts the lane's
current agent again in a fresh terminal:

```swift
reopenChoices: [
    .sameAgent(),
    LaneReopenChoice("Claude (remote)", backendID: "claude-remote", kind: .claudeRemote),
    LaneReopenChoice("Codex (direct)", backendID: "codex", kind: .codexDirect),
]
```

The keys belong to the lanes only while a lane's terminal or the lane list
has the keyboard (`store.lanesHaveKeyboard`). Then they win over the app's
own uses of the same keys; anywhere else the app keeps them, and the menu
items show no shortcut. The Agent menu carries the items, disabled while no
lane is selected. An app with a menu of its own puts `LaneReopenMenu(store:)`
there. A store takes the keys when its `Configuration.shortcuts` contains
`.reopen`, which `.fixedLanes` and `.all` both do.

## Copy and Paste in the terminal

While a terminal has the keyboard, ⌘C copies its selection and ⌘V pastes
before the menu bar or any view sees the keys, so an app's own menus and
shortcuts cannot swallow them. Edit › Copy and Paste reach the terminal too.
Shift-drag selects text when the program has the mouse.

⌘V pastes what is on the clipboard the way Terminal does: copied files go in
as their quoted paths, text as a paste, and an image on its own as Ctrl+V,
which Claude Code and Codex both take as "read the image from the
clipboard". The agent reads its own Mac's clipboard, so an image reaches a
session attached over ssh only when that Mac's clipboard has it too (through
Universal Clipboard, for example); copied files paste as local paths, which
the other Mac may not have.

## Keeping the agent CLIs current

The `AgentsMateUpdates` product finds the Claude Code and Codex command-line
tools, works out how each was installed (Homebrew cask or formula, npm global,
or the Claude native installer) and updates it with that same tool. It never
installs a CLI that is absent, never uses sudo and never prompts. A CLI installed
some other way is reported, not touched.

Create one model with a place to save its state and a defaults key, start it, and
put the section in a Settings form:

```swift
let updates = AgentCLIUpdateModel(
    stateURL: supportFolder.appendingPathComponent("cli-updates.json"),
    keepCurrentKey: "agents.keepCLIsCurrent")
updates.start()

Form { AgentCLIUpdatesSection(model: updates) }
```

The first check runs 20 seconds after `start()`, then every six hours. While
`keepCurrent` is on, give each agent process `launchEnvironment(for:)` and
`launchArguments(for:)` so it does not also update itself.

## Lane icons

A lane's icon is an SF Symbol or one of 258 bundled SVG icons. Set
`AgentLane.icon` (`.symbol("hammer")` or `.bundled("rocket")`); `AgentLane.symbol`
still works and is used when `icon` is nil. People change it from a lane's
contextual menu, "Change Icon…", which opens `LaneIconPicker`: search, a switch
between SF Symbols and the bundled set, a keyboard-navigable grid, and a colour
row with a custom colour. The choice is kept in `LaneLayout` and wins over the
app's. To keep it in the app's own model too, set
`store.onIconChange = { lane, icon, tintHex in … }`; `icon.stringValue` is
`sf:hammer` or `svg:rocket`, and `LaneIcon(_:)` reads it back. Draw an icon
anywhere with `LaneIconView(icon:tintHex:size:)`.

## Licence

MIT.

The bundled icons are from [Lucide](https://lucide.dev) (`lucide-static`),
licensed ISC, copyright Lucide Icons and Contributors. The licence text is in
`Sources/AgentsMate/Resources/LaneIcons/LICENSE-lucide.txt`.
