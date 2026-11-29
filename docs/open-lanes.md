# Open lanes

The open set records which lanes an app has open in a terminal, so the app on
another Mac can show the same ones. It is separate from the lane list
(`lanes.json`), which holds what lanes exist. It is off: `OpenLaneSync` holds
the switches, and nothing reads or writes the set until an app turns them on.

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
person himself still goes the normal way. The difference for a lane that was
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
(`ClaudeBackgroundLaneBackend`), and Rod's apps do that while another Mac has the same lane open. The click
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

A lane's key names the Mac its session runs on. The other Mac checks the session on that Mac before it connects, so a key that names a Mac with no such session attaches nothing.

| Lane | On the hub | On another Mac |
| --- | --- | --- |
| tmux lane under `claude-remote` or `codex-remote`, no host named | shared, keyed to the hub | shared, keyed to the hub (the wrapper runs it there) |
| tmux lane under any other command, no host named | shared, keyed to the hub | shared, keyed to this Mac (its tmux is this Mac's) |
| tmux lane with a host named | shared, keyed to that host | shared, keyed to that host |
| Claude background lane, no host or this Mac's own name | shared, keyed to the hub | shared, keyed to this Mac (the backend runs `claude` here) |
| Claude background lane with another host named | shared, keyed to that host | shared, keyed to that host |
| plain shell, and any lane with no session id or name | not shared | not shared |

A lane that is not shared has no key. Nothing is recorded for it, nothing is asked of it, and it shows no badge or error: it looks and behaves as it does without this feature. A host the lane names that is this Mac's own name, in any case, is this Mac. Automatic connection stays limited to the kinds the package switch lists, and `claude-bg` is not one of them.

## A session stopped from the dashboard

Stop in the dashboard ends a session from another process, which has no replica and writes nothing to the open set. The lane stays listed until the other Mac's check finds the session not running, and nothing attaches to it meanwhile, because every automatic attach checks the session on the Mac the key names first.
