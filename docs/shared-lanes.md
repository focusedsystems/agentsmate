# Shared lanes

An app opened on any Mac can show the same lanes, each attaching the same
session, when the Macs share a hosts registry. One Mac, the hub, holds a lane
list per app. Every other Mac reads and writes that list over ssh. Without the
registry, nothing changes: each Mac keeps its own lanes and its own Last
Session restore.

## Hosts registry

AgentsMate reads two files in `~/.config/agent-hosts/` and never writes them.

`hosts.conf` lists one host per line. Each line holds a name, a role and a
platform, and `#` starts a comment:

```
hub-mac    hub     mac
laptop     client  mac
mini-1     lane    mac
```

- `hub` holds the shared lists and runs lanes by default. There is exactly one.
- `lane` can run lanes.
- `client` only opens apps and attaches to lanes.

A name is an ssh host alias, so `ssh <name>` must work from every Mac.

`self` holds one line: this Mac's name from `hosts.conf`.

Sharing is on when both files are there, a hub is listed, and the app is an
app bundle with a bundle identifier. `AgentLaneStore.Configuration.sharedLanes`
defaults to `SharedLaneSettings.automatic()`. Set it to nil to turn sharing off.
A test runner or command-line tool is not an app bundle, so it never reaches
a hub.

## The list

The hub keeps each app's list at
`~/.local/state/agentsmate/<bundle id>/lanes.json`:

```json
{
  "version": 1,
  "restore": true,
  "lanes": [
    {
      "id": "6F1C…",
      "title": "Docs 2",
      "directory": "~/Developer/docs",
      "backendID": "claude",
      "command": "claude-remote",
      "variantFlag": "-n",
      "variant": "2",
      "host": "mini-1",
      "section": "Work",
      "pinned": null,
      "icon": null,
      "tint": null,
      "sessionName": null,
      "agentSessionID": null,
      "overlay": null,
      "order": 3,
      "updated": "2026-01-02T03:04:05Z"
    }
  ],
  "closed": [{ "id": "9A0B…", "at": "2026-01-02T03:05:00Z" }]
}
```

Each lane field works as follows:

- `id` is the lane's identity. It never changes, and it is the lane's
  `$AGENTSMATE_LANE`. Two lanes in one folder are two ids and two variants.
- `title` is the name the person gave the row. Null means the automatic name.
- `directory` is written with `~` for the home folder.
- `command` and `variantFlag` are set when the backend is a
  `CommandLaneBackend` that passes the folder, so a lane can be started without
  the app: `<command> [<variantFlag> <variant>] <directory>`.
- `variant` is null for the first lane in a folder.
- `host` is null for a lane on the hub.
- `icon` and `tint` are the icon (`LaneIcon.stringValue`) and the `#RRGGBB`
  colour the person chose.
- `sessionName` and `agentSessionID` name the session an adopted row attaches,
  so another Mac attaches the same one.
- `overlay` is true for a row the app lists itself (one its own registry
  defines, or a session found running): the entry only carries its name, icon,
  colour, pin or section, and never makes a row on another Mac.
- `agent`, on a listed entry only, is the backend id the person reopened the
  row as. It is left out when the row runs on the app's own agent.
- `madeTitle`, on a listed entry only, is the title the lane was made with,
  such as `Codex · Munki` for a lane started on an agent in a folder. It is
  left out when the title is the one every Mac derives from the session name
  or the folder. Every Mac shows it while the person has not named the row,
  and the workspace file keeps it too, so it survives a restart. It is not a
  name: `title` still shows over it, and it is never replaced by the folder's
  name.
- `restore` (on the list, not a lane) is false when the list only mirrors rows
  between Macs. A tool that restarts sessions after a reboot must skip it
  whole. `SharedLaneSettings.restores` sets it, and once any copy says false
  the merged list stays false.
- `updated` and `at` are UTC times to the second.

Every key is written, including the null ones.

### Filters

The sidebar's status filters are shared too, in an optional top-level
`filters` object. A file without it means nothing is shared yet, and an app
that does not know it ignores it:

```json
"filters": {
  "running": { "on": true, "updated": "2026-01-02T03:04:05Z" },
  "idle": { "on": false, "updated": "2026-01-02T03:04:05Z" }
}
```

The names are `open`, `running`, `waiting`, `idle`, `unread` and `pinned`.
Each switch is merged on its own and the latest change wins; on the same
second the switch that is on wins. A Mac stamps a switch with the time it
notices the change, which is at the sync that runs a second after it. A Mac
that has not synced yet has no time for its switches, so it takes the list's
and never replaces them. Only the switches sync: not the search text, the
selection, Home, window size or which sections are folded. Taking a filter
only narrows the list: it opens, attaches and starts nothing.

### Section order and sort

The order of the person's sections and how the list is sorted are shared in
an optional top-level `layout` object. A file without it means nothing is
shared yet, and an app that does not know it ignores it:

```json
"layout": {
  "sections": { "names": ["Work", "Home"], "updated": "2026-01-02T03:04:05Z" },
  "sort": { "value": "recentFirst", "updated": "2026-01-02T03:04:05Z" }
}
```

`names` is the person's own section order (`layout.sections`), and `value` is
the sort (`manual`, `recentFirst` or `recentLast`). Each is merged on its own
and the latest change wins, stamped as for the filters; on the same second the
greater value wins, so every Mac settles on one. A Mac that has never synced
a setting takes the list's and never replaces it, and offers its own only
where the list has none and it is not the default. A sort this build does not
know is left alone. Which sections are folded stays on each Mac. Taking a
setting only rearranges the list: it opens, attaches and starts nothing.

### Found rows

A session found running (a row the app lists itself, not one the person
opened) is shared by an `overlay` entry that carries its name, icon, colour,
pin or section. Its id names the Mac the session runs on, so the same
session has the same id on every Mac:
`agentsmate.detached:<backend>:<kind>␁<Mac name>␁<session id or name>`.
The hub holds its own found rows under the id they always had, with an empty
Mac name, so what is saved there (names, pins, hidden entries) is never
rewritten and still applies. Each Mac translates between its own id and the
shared one as it writes and reads the list. An entry written under the old
id is read as the hub's session, only when no entry under the shared id exists
or was closed, and is never changed in the list. A close written under the old
id is read as the hub's session too, so every Mac hides that row as the hub
does; showing the row again from another Mac drops the close under either id.

## Merging

Every write reads the list, merges it, and writes it back:

- Lanes merge by `id`. The newer `updated` wins.
- A lane whose `closed` time is at or after its `updated` stays closed, so a
  Mac that has not synced for a while cannot bring it back.
- A close older than seven days, or older than the lane it names, is dropped.
- Lanes that attach one backend session are one lane. Two rows with the same
  backend, host and folder (a folder's session is named by the folder and its
  variant), or the same `sessionName` or `agentSessionID`, are duplicates. The
  one listed first stays and the others are closed, so every Mac drops them.
  Loading a list, or any row already open, is repaired the same way. A new lane
  in a folder that already has one gets the next variant, and a row's name is
  never taken from a session another row also attaches.

The hub writes to a temporary file beside the list and renames it over the
list. Another Mac reads the list with
`ssh -o BatchMode=yes -o ConnectTimeout=5 <hub> cat <path>`. It writes by
piping the list to `mkdir -p <dir> && cat > <path>.tmp.$$ && mv <path>.tmp.$$ <path>`
on the hub, with the same ssh options.

Every row the list names has a shared order: the rows the person opened, and
a row the app lists itself (`overlay` true) once it has an entry (it is pinned,
filed, named or styled). Each Mac puts them in the list's order, in the places
they already hold, so a row sits at the same position in its group on every
Mac. Until a Mac has taken the list's order once this launch, where a listed
row sits there is not a move: the app placed it, as at a restart, so a restart
never rewrites the order. After that, moving one is a move like any other.

A found session sits just under the row whose folder holds it. On a Mac that
is not the hub, a session the hub listed is placed against the rows that run
on the hub (a row with no host), as the hub places it, so it is in the same
group on every Mac instead of under Detached.

`backendID` is still written on a listed entry, because readers require it,
but two listed entries that differ only in `backendID` are the same, and a Mac
that changes a listed row's style keeps the `backendID` the list already
holds. A row the person opened still carries its agent as part of its content.

A listed row the person reopened as another agent (Reopen As) carries that
agent in `agent`, and every Mac runs the row on it, so the Macs never differ
in it. A listed row with no `agent` runs on the agent the app gives it. A
reopen on any Mac is a change of the row and reaches the others like a
rename. The hub's own choices were already its own, so the first sync of a
build that knows the field writes them and the hub runs every row as before.
A client never writes a choice it made before that: until it has once taken
the list's agents it writes none, and then it runs each listed row on the
list's agent, or on the app's own where the list has none. A reopen made
while a sync runs is kept and written by the next one.

A lane's `updated` changes only when this Mac changed the lane: its name,
icon, colour, section, pin, host or folder, or where it sits in the list. A lane unchanged here takes the hub's copy, so a
rename on one Mac reaches the others.

### A lane's name

A lane's name is merged on its own time, `titleUpdated`, apart from the rest of the lane, so a pin, move or colour change made with an old name cannot carry it over a newer one. The time is when the name last changed on the Mac that changed it, by that Mac's clock, and it is set only when the name changes (clearing one counts). The later time wins; a copy with no time never beats one with a time, and two copies with the same time go to the greater name, so every Mac ends with the same one. A time more than five minutes ahead of the Mac reading it counts as five minutes ahead.

The field is optional. A build that does not know it ignores it, and drops it when it rewrites the file. After that the lane's name is decided as before, by the whole lane's time, until a Mac that knows the field changes the name again. Until every Mac has updated, an old build's edit with a stale name can still undo a newer rename.

A name taken from another Mac settles the title the agent's session has now: the row follows only what the session changes after that.

### The first sync

A Mac that meets a row for the first time merges it, so no row is lost and no
Mac's rows win outright:

- A row only this Mac has is added, stamped with when this Mac last changed
  its layout.
- A row both Macs have, with the same content, is left alone.
- A row both Macs have, with different content, takes the fields of the copy
  edited later. A Mac with no edit time on record loses ties to the list's
  copy. The row is pinned when either copy was.

Syncing only mirrors the list. It never starts, attaches, stops or renames a
session: a row another Mac added waits, unstarted, until it is shown, and a
host change from another Mac is taken without restarting a terminal that is
attached.

## When it syncs

A sync runs at each of these times:

- at launch, after the Last Session restore
- when the app becomes active
- every 30 seconds while the app is active, and every five minutes while it
  is not; on the hub, which reads the list from its own disk, every 30 seconds
  either way, so it takes a change made on another Mac while the person works
  there
- one second after a status chip is turned on or off
- one second after a lane is added, closed, renamed, duplicated, moved or
  pinned, or a section changes

A sync that would change nothing writes nothing.

Each sync applies the merged list to the sidebar:

- Lanes another Mac opened are added. They wait, unstarted, until they are
  shown.
- Lanes closed on another Mac leave the sidebar. Their sessions are never
  stopped: only the terminal on this Mac ends.
- Names, sections, pins and hosts changed on another Mac are taken, unless the
  lane changed here during the sync.

The list as last synced is cached at
`~/Library/Caches/<bundle id>/shared-lanes.json`. If the hub cannot be reached
at launch, the app shows the cached lanes on top of its own Last Session
restore.

## Sessions found on the hub

The hub lists the sessions its backends find running (tmux sessions, Claude
background sessions) that are not saved lanes, as found rows. Another Mac lists
the same ones, from the hub's answer to the host listing it already asks for
(`HostSessions`), so no second scan runs and no timer is added. Each Mac's
backends decide what counts as theirs, as on the hub.

- A found row is matched to saved lanes by exact session id or exact tmux name,
  never by folder, so a session a lane already holds is not listed again.
- Listing a session opens, attaches, starts, claims, hides and closes nothing.
  Opening a row is the person's own action and attaches exactly that session on
  the hub over ssh, by its short id or whole tmux name. If the hub no longer
  lists it, nothing starts in its place.
- Closing a found row hides it on every Mac. The close is recorded in the list's
  `closed` entries under the row's shared id (see Found rows), and another Mac
  hides its row for the same session at its next sync. Hiding is all it does: it
  never stops, detaches or ends a session, a row attached on a Mac stays there until
  closed, and a saved lane or a generated row is never touched. A Mac reads the
  hide from the list each time and does not save it, so it is undone by the list
  letting go of it. A hide a Mac kept only for itself (one from a build before hides
  were shared, or the hide of the session a closed lane held) is written into the
  list as a close once the Mac has read the list and finds that session listed, so
  every Mac hides the row. A kept hide of a session that is not listed is left as it
  is. When another Mac shows the session again and the list drops the close, the
  Mac's own hide of it goes too, so it is not written back. The close of a found row
  is remembered for 90 days, not the week other closes are, so a Mac that was away
  still hides it; a close that leaves the list only because it grew old does not
  undo a hide, and is written again.
- Showing the session again (opening a lane on it) undoes the hide as it always did on
  that Mac, and also tells the list, which drops the close; every Mac then lists the
  row again. This works from either Mac.
- When the hub cannot be reached, rows already listed stay and nothing new is
  added.
- A client's own sessions are not listed on the hub. The hub asks only the hosts
  that run lanes, the hub and `lane` hosts (`HostSessions.askedHosts`); a `client`
  only opens apps and attaches, and is not asked what it runs. A session started
  on a client therefore shows only on that client. Run it on the hub or a `lane`
  host for every Mac to list it.
- A Codex row with an ended mark (see `closesLaneWhenSessionEnds`) whose session
  runs on another host loses the mark when that host lists the row's tmux session
  as running. The Mac that set it cannot see that host's tmux, so the mark only
  said its own terminal ended. The hub's own rows are judged as before.
- The listing asks for each tmux session's folder (its active pane's current
  folder, as a Mac's own tmux listing reads it) and the host's home folder, in
  the same call. A line of the tmux section is `<name>` or `<name><TAB><folder>`,
  and the home folder follows its own mark line (`<<agentsmate:<nonce>:home>>`)
  after the tmux sessions. A listing without them reads as before, with no
  folders. A backend's rule and the app's scope read a folder in this Mac's
  terms, so a folder inside the hub's home is read as the same place under this
  Mac's home. The folder is only used to decide whether the session is the
  app's; a row for a session on the hub never takes a folder here, and a session
  is still matched to a saved lane only by its exact id or tmux name.
- A backend's rule and the app's scope are asked about a hub session with the hub as its
  host, and again as this Mac's own, with no host; the session counts when either says
  yes. A scope whose folders the registry places on the hub accepts the first, and one
  whose folders name no Mac accepts the second. This holds for tmux sessions as for
  Claude ones, and the row keeps the hub as its host.
- A lane whose session is found to run on the hub only after the hub answers (a shared
  Claude background lane with no host) is attached then, at the same answer: a row that
  was left waiting on another host is looked at again once its session resolves to the
  host that just answered.
- A found row on the hub goes once a row the person opened attaches the same tmux session,
  as it does on the hub. On another Mac that row may have no host, which in the list is
  the hub, so it is compared by where its session runs, not its saved host.
- A session the hub reports is never made a found row on another Mac while a lane with no
  host holds it: one whose saved session id or session name is that session's, as the
  hub's own lane holds it there. Such a lane runs on the hub, whatever agent it runs.
- A binding from the bindings command decides only a lane whose agent is Claude, on the hub
  as on every other Mac. A lane reopened as Codex keeps the binding its Claude session left;
  it is attached, and read as running, by its own tmux name instead, and nothing is attached
  when that tmux session is not running. Such a lane also drops the Claude session id it
  saved (`agentSessionID`), so the shared list stops carrying it.
- An app that shares its lanes and finds sessions but sets no `hostSessions` is still
  given the hub's listing, with the default settings (no bindings command). That adds
  no remote status and no attaching of lanes on another Mac.
- A row for a session found on the hub shows the hub as its host in the
  displayed export, whatever its backend. A session that runs on this Mac is
  shown with this Mac.

## Saved lanes always show

A lane the person opened and the list holds is a row on every Mac. The app's
`sessionScope` is not asked again for it, since the list is that app's own. If
this Mac has no agent with the lane's `backendID`, the row is still there,
dimmed, with its reason as its tooltip; it never starts or attaches here, and
it is written back to the list as it was (including its `command` and
`variantFlag`). A lane another row already holds the session of is still one
row.

## The open lane follows the person

When the person opens a lane, or Home, on one Mac, the app on their other Macs
shows it too the next time they arrive there. It is on by default and has one
switch, `AgentLaneStore.Configuration.followsSelectionAcrossMacs`. With it off,
a Mac neither writes nor takes the selection, and keeps any it finds in the
list.

The list holds one optional top-level field, `selection`, beside `filters` and
`layout`. An older app ignores it, and it is not written until a Mac sets it:

```json
"selection": {"lane": "6F1C…", "updated": "2026-01-02T03:04:05Z"}
```

`lane` is the lane's shared id (a found row is named by the Mac its session
runs on, as in `lanes`). Home is `{"home": true, "updated": "…"}`. The later
`updated` wins, and the same second goes to the greater id.

Writing: a Mac writes its selection only when the person chose it there, by
clicking a row or Home, a menu, a shortcut or the palette. A selection the app
made itself (the restore at launch, a close that moves the selection, taking
another Mac's) is never written, so a Mac cannot answer another with its own
echo. The write goes out with the next sync, a second later.

Taking: a Mac takes the selection only when the person arrives there, and
never in the background:

- the app becomes active, or
- the screen unlocks, or the Mac wakes, while the app is frontmost or one of
  its windows is visible.

Each arrival syncs first and takes the selection from that sync, only if the
hub answered. It is taken once: a selection no newer than the last one this Mac
wrote or took is left alone, and so is one while a choice made here is waiting
to be written. The 30 second sync and every other sync never take it.

Taking it behaves as the person selecting the row, except that nothing is
focused and nothing is started:

- Home: Home is shown. No session is touched.
- A lane that is not on this Mac: nothing happens.
- A found row hidden on this Mac: nothing happens.
- A lane whose session has ended: it is selected and shows its ended state. It
  is not attached again.
- A lane already attached here: it is selected.
- A tmux lane, or a Claude background lane, whose terminal is not attached: it
  is selected, and it attaches that exact session only if the session is
  running. This is the attach a launch uses for the selected lane. A tmux lane
  attaches the session of its own name (`tmux attach-session -t =<name>`, on
  its host, with no fallback that creates one). A second tmux client adds no
  second agent process, though tmux may size the window to the smaller client.
  A Claude background lane attaches by its session id (`claude attach <id>`),
  and only when its host's own list shows exactly that id running. If the
  session stops between that list and the attach, `claude attach` can open it
  again, the risk a launch accepts too. Without `hostSessions` set, a
  Claude background lane is only selected.
- Any other lane, such as a Codex lane that is not tmux-backed: it is selected
  and never attached, so two Macs never hold one conversation at once.

It never starts, resumes, creates, stops or renames a session, never claims
the session for this Mac's app, and never runs a lane wrapper.

## Restore keeps every lane

The workspaces file records each lane's `id`, `host`, `command` and
`variantFlag` next to its `variant`. A restore reuses the saved id and skips
only a lane whose id is already open, so duplicates in one folder come back
as separate lanes with their own sessions, and `$AGENTSMATE_LANE` stays the
same from launch to launch. A lane saved before ids were kept is still matched
by folder and backend, as before.

## Run On

When the registry is there, a lane whose backend is a lane wrapper gets a
Run On submenu, in its context menu and in the Agent menu. The submenu lists
the hub and every `lane` host, with a checkmark on the one the lane runs on.
Picking a host records it as the lane's `host` (the hub is recorded as null)
and restarts the lane's terminal if it is attached.

A lane with a host gets `CLAUDE_REMOTE_HOST` and `CODEX_REMOTE_HOST` set to
it in its terminal's environment. The wrapper reads them to pick where the
session runs. A lane with no host gets neither, so the wrapper uses its own
default, which should be the hub.

Run On is not offered for a backend whose `tmuxSessions.host` is fixed,
because that backend runs its wrapper over ssh itself.

## Who notifies when two Macs list a session

Each Mac keeps its claims on sessions (which app the person last worked in)
in `session-owner.json` in its own state folder. With the hosts registry, the
Macs also share them through the hub, so working in a session on one Mac keeps
the same app on the other quiet.

The hub keeps `~/.local/state/agentsmate/session-owner-shared.json`, written
readable by its user alone, to a temporary file that is renamed into place:

```json
{
  "version": 1,
  "entries": {"<session key>": {"app": "com.example.app", "at": "2026-01-02T03:04:05.000Z", "host": "mini-1"}},
  "hosts": {"mini-1": "2026-01-02T03:04:10.000Z"}
}
```

- Each claim records the `host` it was made on, this Mac's name in the
  registry, which the app is given and never guesses.
- A sync reads the hub's file, merges it with this Mac's, writes both back,
  and reports this Mac in `hosts`. The newest `at` wins per key.
  It runs at launch, a second after a claim, and every minute.
- A claim made on another Mac is that Mac's: its app owns the session, even
  when this Mac runs the same bundle id, and this app stays silent. That holds
  for a lane no other app lists, too, when the claim is by this same app.
- A Mac not heard from for ten minutes no longer speaks for a session. Its
  claims are ignored and the local rules decide, so an alert is never left to
  a Mac that is off. A closed app never owns an alert either.
- A hub file that is too big, is not an object, or has claims that cannot be
  read counts as empty for those parts. A hub that cannot be reached changes
  nothing here.
