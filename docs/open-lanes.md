# Open lanes

The open set records which lanes an app has open in a terminal, so the app on
another Mac can show the same ones. It is separate from the lane list
(`lanes.json`), which holds what lanes exist. It is off: `OpenLaneSync` holds
the switches, and nothing reads or writes the set until an app turns them on.

## What is off, and what a live-test launch changes

Every switch is off by default and no app turns one on: in a normal launch nothing here reads, writes, records or attaches.
A launch started with `--agentsmate-open-lanes-live-test` is the one exception, and "every switch off" does not describe it:
for that launch of that app only, it turns on recording, automatic opening of tmux lanes (and only tmux) and the sync setting.
Restore at launch and the Claude attach stay off. (The separate launch reattach, `Configuration.reattachesOpenLanesAtLaunch`, is on by default and is not part of this document's switches: it uses the host listing, not the open set, and is skipped while shared restore is on.) The next launch without the argument is a normal one again.

The Claude attach path stays off and unwired, and is not part of any test. Its own notes say why: `claude attach` can restart a
session that has stopped, so attaching to one that ended between the check and the attach could start it again. It is off until the
test in this document that settles what attach does has been run and reviewed, and nothing calls it.

## File

One file per app on the hub, `~/.local/state/agentsmate/<app id>/open-lanes.v1.json`,
written with mode 0600 in a 0700 folder. It holds ids, the host alias, the
backend kind, open or closed, the selection and clock data. It never holds a
title, folder, prompt, terminal text, command or environment.

## Rules

- A lane is its backend kind, the host its program runs on, and the session
  the backend proved it attaches (else the lane id). Never a title or folder.
- A change is one open, one close or one selection, with an actor id and a
  Lamport counter above everything that Mac has seen. A Mac never sends
  "everything I have", so an empty or half-loaded app has nothing to erase.
- Per lane the higher counter wins. On equal counters a close beats an open,
  then the larger actor id wins. Wall clocks order nothing.
- Merging is a join: any order, any grouping and any repeat give one result.
- A close is forgotten after 30 days. The floor then rises to its counter,
  and a Mac taking in the hub's set drops what only it holds at or below the
  floor, so a Mac offline for months cannot bring a closed lane back. Open
  lanes are never forgotten by age. The set holds at most 512 records and 256 KiB.
- The first run only adds lanes the set has no record of.
- A file that is corrupt, too large, from a newer version or unreachable is
  never read as empty: the last good copy stands, a newer version's file is
  never written, and unknown fields are kept.
- The hub's file is replaced by compare-and-swap under a lock, so two Macs
  writing together retry rather than lose a change.

## Claude background sessions

`claude attach <id>` opens a stopped session again, so a Claude background
session is not attach-only. It is never in `AttachOnly.provenKinds` or
`OpenLaneSync.automaticKinds`. Its rows and selection still sync, and the row
shows "Click to connect".

`ClaudeLiveAttach` is a separate path with its own switch, off. It attaches
only when a fresh list from the exact host shows that exact id as a
background session in the state `working`, with a pid whose
process exists and began when the entry says, the same conversation id, and
no other entry with the id. `done`, `stopped` and `blocked` are never enough.
Entries in the state `done` still carry a pid, and the daemon retires idle
sessions after a long wait, so a pid proves nothing on its own. `blocked`
means the session is waiting for the person, and attaching to one cannot be
shown to leave its prompt unanswered without using one of the person's own
sessions, so it is a click. It runs `claude attach <exact id>` and
nothing else, never a name, and never retries a session that ended.

The risk it accepts: if the session ends between the check and the attach,
`claude attach` may open it again. Before the switch is turned on, this must
be measured with a session made for the test, in a folder that is already
trusted, with no prompt sent: attach to it while running (nothing about it
should change), stop it with `claude stop <its id>` and attach again, and
compare its id, conversation id, working folder, model, settings and
permission mode, and the list of sessions, before and after. Starting such a
session needs a trusted folder, which means accepting a trust prompt or
writing the trust setting, so it has not been run.

## Automatic connections and the person's ssh configuration

Every automatic ssh command carries `-a -x` and options that turn off agent
and X11 forwarding, all forwardings, a shared control connection, a local
command and a remote command, and a tmux attach uses `-E` so the session's
environment is not updated from the attaching client. A lane opened by the
person themselves still goes the normal way. The difference for a lane that was
connected automatically: no agent forwarding, and no `update-environment`,
until it is reconnected by hand.

Neither Mac sets `ForwardAgent` in its ssh configuration today, so nothing in
use changes. If that is ever turned on, an automatically connected lane would
not forward the agent (pushing with the other Mac's keys from that lane would
fail until the lane is reconnected by hand). `SendEnv` cannot be cleared on
the command line, so the system's `LANG` and `LC_*` are still sent.

Added time per connection, measured to the other Mac with these options: a
call takes about 0.15 s to the same Mac and about 0.8 s to the other one. An
attach makes two before the launch (the session probe and a fresh read of the
shared set) and one after, so about 1.6 s before the lane appears.

## What the Claude documentation says attach does, and the test that is still needed

From Claude Code's agent view documentation, read-only:

- `claude attach <id>` opens the session in the terminal, and on attach "Claude posts a short recap of what
  happened while you were away". The documentation does not say whether that recap is written into the
  conversation or only shown, and says nothing about a prompt or model call.
- Attaching does not answer a permission prompt or question. Replying and answering are separate acts, and
  attaching clears a row that was "needs input" only for a command that needs a terminal.
- A session that is finished or waiting for the next message and unattached for about an hour has its process
  stopped, and "the next time you attach or reply, the session resumes where it left off". Sessions that are
  working, paused on a permission prompt or other dialog, or pinned are not stopped this way.
- It does not say whether two terminals can be attached to one background session at once. It names the
  refusals "Can't open - this session is running in another terminal" and "This conversation is already open
  in another running Claude session" for a conversation another process has open.
- The list's `blocked` state "always means the session needs something from you" in the documentation, but a
  session sitting at an empty prompt is listed `blocked` too; the job record tells them apart (state not
  `blocked`, no question, nothing in flight).

So attach is not shown to be a harmless view: it posts a recap, it can resume a stopped session, and a second
terminal is untested. `ClaudeLiveAttach.attachesIdleAtPrompt` stays off, and a session really waiting on a
question or permission is a click.

### The test that would settle it (not run)

Needs a session made for the test, in a folder Claude already trusts (a new folder asks for trust, which writes
`~/.claude.json`), started with `claude --bg -n <unique name>` with no prompt. Then, with its id written down:

1. Record `claude agents --json` (that entry), the job record `~/.claude/jobs/<id>/state.json`, and the end of
   `claude logs <id>`.
2. Attach a first terminal and leave it. Record the same three things. This shows what the recap changes.
3. Attach a second terminal at the same time. Record whether it is refused, shows the same session, or starts a
   second process, and the same three things again. Detach both.
4. Wait for the session to be unattached long enough to be stopped (about an hour), then attach once and see
   whether it resumes under the same id and conversation, and whether the working folder, model, settings
   and permission mode in its job record are unchanged.
5. `claude stop <id>`, then `claude rm <id>`.

What it changes: it adds one background session to the person's list for its length; the recap may add a line to
that session's transcript; a trust entry for the folder is written to `~/.claude.json` if the folder was not
already trusted. What cannot be undone: that trust entry (unless removed by hand), and the transcript file the
session leaves under `~/.claude/projects` (`claude rm` removes the list entry, not the conversation).

## What an automatic Claude attach does that a click does not

A click on a Claude background row already runs the same command, `claude attach <exact id>`
(`ClaudeBackgroundLaneBackend`), and the person's apps do that while another Mac has the same lane open. The click
path also refuses a session its cached list shows stopped. So an automatic attach does nothing a click does not
already do to the session, with these differences only:

- It happens without a click, at app launch, when the app comes to the front, or on wake, for every open Claude
  row at once (a small number at a time), so several recaps and several resumes of idle sessions can happen
  together instead of one the person chose.
- It happens on a Mac the person is not looking at, for a lane that Mac did not have open.
- Its check is stricter than the click's: a fresh list from the exact host, the exact job id, a live worker
  process that began when the entry says, the same conversation, and one entry with that id, where a click
  trusts a cached list.
- The remaining risk is the one the person was told about: a session that stops between the check and the
  attach can be opened again by it.

Beyond doing it without a click, there is nothing a click does not do.

## Which lanes are shared, and which Mac a key names

A lane's key names the Mac its session runs on, and that is taken from one place: the paste target resolved from the launch's own route, the same answer image paste uses to decide where a lane runs. Nothing is guessed from the command's text. The route is the fresh launch's, as it is when a lane is resumed: a lane bound to a session it found runs where its wrapper puts it.

| Lane | Shared | Keyed to |
| --- | --- | --- |
| a fresh tmux lane whose command's first word is `claude-remote` or `codex-remote`, no host named | yes | the hub (the wrapper's default), from either Mac |
| a lane that adopted a session, when its launch is a local attach | yes | this Mac |
| a lane that adopted a session, when its launch is the app's own ssh to a named host | yes | that host, by the registry's exact name |
| a lane that adopted a session and would be placed only by a wrapper's default | no | where a new session would start is not where this one was found |
| the same, with a host the lane names | yes | that host, only when it is the hub or a client in the registry; a lane host or worker is not shared |
| any other wrapper, or a wrapper behind `env`, `caffeinate` and the like | no | the route is not placed |
| Claude background lane that runs `claude` here (no host, or this Mac's own name) | yes | this Mac |
| Claude background lane with no host, read on a client, whose saved session the hub lists running and this Mac does not (or only the hub's ledger names) | yes | the hub, since a null host in the shared list is the hub |
| Claude background lane that cannot be placed (another host with no session id, a refusal line) | no | not placed |
| plain shell, and any lane with no session id or name | no | no session |

Keys are worked out once for each lane and kept until the lane or the registry changes (or a few seconds pass), so reading the rows does not build a launch each time.

Only the hub and the clients are ever named in a key. The other Mac's attach asks tmux there by an absolute path (`/opt/homebrew/bin/tmux`, which exists on both Macs checked on 2026-11-28) and refuses unless that machine's `~/.config/agent-hosts/self` names it. Neither is known for a lane host or a worker, and the remote tmux path is not looked up per host, so a lane on any other host is left unshared until that is.

Two inferences are made and are not changed here. A fresh lane under a host wrapper is keyed to the host the wrapper would choose; the probe at open corroborates it, because a session by that name must be found live on that host, and with none there is no recorded identity and so no automatic attach. And a local plain-program Claude lane with an adopted session id is taken to live on this Mac.

Which host is this Mac is decided by the app's one rule (`AgentHosts.namesThisMac`), the same in the lane list, the Claude backend, the usage sources and here: this Mac's own names exactly (the kernel's host name and the names the system last gave the app), and the registry's name for it also with `.local` or a tailnet `.ts.net` ending. Any other domain is another machine, and nothing is looked up on the network. For the sync this means a Claude background lane whose host is the registry's name for this Mac with `.local` or `.ts.net` is this Mac's, where only the exact name was before; a tmux lane is placed by the paste route, which takes the registry's name exactly, so one named with `.local` is not placed and not shared; and a host named by the name a reverse lookup once gave (an internet provider's, for instance) is no longer taken to be this Mac.

A tmux session's name comes from the lane's folder: it is lowercased with spaces and dots turned into dashes, so an ordinary folder passes the allow-list. A folder name with non-ASCII characters, or with `+`, `@` or `&`, gives a name outside the list; that lane is left unshared and nothing says so in the app. A quiet line in the lane's inspector, "not shared: session name has characters outside the allowed set", is a later improvement and is not built.

A lane that is not shared has no key. Nothing is recorded for it, nothing is asked of it, and it shows no badge or error: it looks and behaves as it does without this feature. Automatic connection is further limited to the kinds the package switch lists, and `claude-bg` is not one of them.

## What is and is not the person's act

Only an explicit command of the person's records anything: opening, closing or selecting a lane from the lane list, the menu, a shortcut, search, a button or a notification they click. Showing, hiding, closing or recreating a window, a mode or tab change (an app that now opens on its Metrics tab instead of Agents mode, for one), quitting, sleeping, restoring at launch, and the app opening its single main lane when its Agents mode appears are all `system`: never the person's open or close, never recorded, and never sent to the other Mac. If an app moves from one window to several, closing or recreating a window stays `system` in the same way.

Names and ids that come from tmux, from ssh output or from the hub file are compared by their UTF-8 bytes, not as Swift strings, which would count a Kelvin sign as a K or a decomposed accent as a precomposed one. Keys are built only from ASCII text, so no lookalike ever becomes one.

## When a lane connects by itself

A lane connects automatically only when it is newly opened on the other Mac, once for each open. After that, a view that ends by itself (the person types `exit` or Ctrl-D, tmux detaches, an ssh drop, the session ending) is not connected again: the row stays and shows click-to-connect, as it does today, and it is not recorded as a close, so the other Mac is unaffected. Turning the setting off and on again, a wake, or a lost and found hub does not bring it back; opening the lane again on the other Mac does, once.

An automatic connection also needs the session's recorded identity. The Mac that had the lane open records the tmux session id, its creation time, and the server's process id and start time. The other Mac connects only if the session found still matches every one of them, whether or not a client is attached. A session of the same name that took its place, no record, or any difference is click-to-connect.

## A hub write already under way when the setting is turned off

Turning the setting off cancels the round and stops anything from being written that has not started: the engine asks again right before the write. A write already started when the setting is turned off can still land. For the hub's own file that window is the time to take the file's lock and write, at most the lock timeout of 3 seconds. Over ssh it is the time of the one ssh call, bounded at 15 seconds. It cannot be closed from this side: an upload that has reached the other Mac and is being renamed into place cannot be taken back, and cutting the connection could leave the person not knowing whether it landed. What lands is only what was already queued, applied to the file by the same compare-and-swap, so it is a state the person had made. The queue is discarded at once, so nothing recorded before the setting went off is uploaded afterwards.

## What to have in place before the first live test

The first test is a person's decision and is not run by the package, the tests or CI. It uses throwaway lanes only: new lanes made for the test, in a folder of no value, which can be closed and whose sessions can be stopped afterwards. It never starts from a lane someone is working in.

- tmux, on both Macs: at the same version and path. On the two Macs checked on 2026-11-28 both have `/opt/homebrew/bin/tmux`, version 3.8, which is the version tested. The package resolves tmux once, from `/opt/homebrew/bin/tmux`, `/usr/local/bin/tmux` and `/usr/bin/tmux` in that order, takes only an absolute path that is executable and uses no unusual character, and uses the same one for the check and the attach on this Mac. For the other Mac it uses the first of those on its side, so where it differs, resolve and validate it there before the test instead of assuming it.
- `~/.config/agent-hosts/self` on both Macs, holding that Mac's name exactly as the registry has it (for example `hub-mac` and `client-mac`). An attach over ssh refuses to run unless the file on the target says the alias is that Mac.
- `~/.config/agent-hosts/hosts.conf` on both Macs with the same hosts, each Mac's platform column `mac`, and the hub named. Without the platform column the paste route does not place the lane, so it is not shared.
- ssh in batch mode from each Mac to the other, with host keys already accepted (`StrictHostKeyChecking=yes` is used, so an unknown key fails rather than asks) and a key that needs no passphrase prompt. Test it with `ssh -o BatchMode=yes <alias> true` from each Mac.
- How the switches are turned on: no app sets them in code. For a test, start the app with a launch argument, on each Mac, for one app at a time. Quit the app first (an argument is only seen by a new launch), then run:

  `open -n -a "/Applications/<App>.app" --args --agentsmate-open-lanes-live-test`

  This turns on recording, automatic opening of tmux lanes (`automaticKinds` is `["tmux"]`) and the sync setting for that launch only; restore at launch, the Claude attach and every other switch stay off. The person's own setting is neither read nor changed, and the next launch without the argument is a normal one with every switch off. Some things are written to disk while it runs: the app's install id (in its defaults), the saved copy `open-lanes-state.json` beside the app's shared-lanes cache, and, on the hub, the shared file. A live-test launch starts with nothing unsent and nothing remembered as opened by the person, and discards what is unsent again when it quits, so nothing recorded during the test can upload if sharing is turned on later. The shared file on the hub is left as it is; delete it by hand to start the next test clean. It is reported in two places: the app's settings show an orange "Open lanes live test" line and the sync toggle is disabled, and the log has a notice (`log show --last 10m --predicate 'subsystem == "agentsmate" AND category == "open-lanes"'`). To turn it off, quit the app and open it as usual from the Dock, Finder or `open -a`. Automatic opening also needs the app's "Reopen the lanes open at quit" setting, which is on unless it was turned off. The app must be a build that contains this package, which means the app's pin has to include it.
- Both Macs run the same build of the app, so the hub file's format and the identity record are read the same way.
- Use only lanes created fresh on that Mac for the test, never one adopted from an existing session (a found row, Open Past Session, Open Session by ID, Bring Session Here, or one restored with a session name). An adopted lane is placed only when its launch really reaches the session (a local attach or the app's own ssh to a named host); a wrapper's default says where a new session would start, not where the adopted one was found, so it is not shared.
- The test lanes should be the only attached views in the app on both Macs, so a catch-up and a re-seed have nothing else to act on.
- A lane opened before its session exists does not connect by itself: the session's identity is captured when the lane is opened, and without it the other Mac shows click-to-connect. Start the session first, then open the lane.
- Claude background lanes are not connected automatically in this test (`claude-bg` is not in `automaticKinds`), and the Claude attach switches stay off.

## A session stopped from the dashboard

Stop in the dashboard ends a session from another process, which has no replica and writes nothing to the open set. The lane stays listed until the other Mac's check finds the session not running, and nothing attaches to it meanwhile, because every automatic attach checks the session on the Mac the key names first.

## What to watch during the first live test

- Each lane's key host in the hub file: it names the Mac the session really runs on, for every lane, on both Macs.
- ssh rounds per minute stay low: one sync round at most every few minutes when nothing changes, and none from typing or selecting.
- A view that ended by itself (`exit`, Ctrl-D, tmux detach, a dropped ssh) does not return.
- A close on one Mac closes only that view on the other, and never stops the session.
- A replaced or deleted hub file closes nothing on either Mac, and the next sync adds back only what the person opened.
- Typing is never interrupted: no view closes, no selection moves, while keys are being typed.
- Sleep and wake: nothing attaches while the Mac sleeps, and after the wake only a lane newly opened elsewhere connects.
- A lane with no recorded identity (opened before its session existed, or from before the field) shows click-to-connect and nothing is attached.

## Several lanes in one workspace

Choosing a workspace in the New menu that already runs a session starts another lane in it, a session of its own with
the next free variant, the same as Option-choosing it. It never jumps to or reuses the running row; that row is still
in the sidebar. Only when nothing can start a session there from this Mac does the choice attach the running one. A
stopped workspace is continued as before. Duplicate on a row that runs on another Mac, the hub seen from a client,
copies it there through the app's wrapper, so the copy is a second live lane beside its source. Neither one is
collapsed as a duplicate, because each has its own session.

Open Session by ID looks in this Mac's own `claude agents` list first, then in what the other Macs last listed, the
hub first, and attaches a session found there over ssh, as a listed row on that Mac is.

## Helpers and terminals

Every terminal is started with each of the app's open descriptors marked close-on-exec, so a pipe a helper is reading
at that moment (a host listing, a tmux listing, `claude agents`) is never inherited by `claude attach`, `ssh -t` or
`tmux attach`. Reading a helper's output also stops a moment after the helper exits, or at its deadline, rather than
waiting for an end of file. Before both, a terminal started during a sweep held the pipe open for hours, the sweep never
finished, the hosts were never asked again, and rows stopped attaching.

## When the network drops

A row whose attach over ssh ends by itself with ssh's own failure code (255), or by a signal, is taken as a dropped
connection, not an ending, when its session runs on another Mac. The row stays where it is and asks that Mac again after
2, 5 and 15 seconds, then every 30 seconds, and at once when the network changes or the Mac wakes. When the Mac answers
and still lists the row's exact session, the row attaches it again, without being selected or shown. When it answers
without it, the row goes to the ended-session rules like any ended terminal. `/exit` or a detach inside the session
returns that command's own code and is never reattached, and the person's Open, Detach, Close or Stop ends the waiting.

The sweep for sessions keeps its ten-minute interval while the app is in the background, because it is also what asks
the hosts again. The four-fold background back-off other timers use had left a client's sweeps up to 40 minutes apart.
