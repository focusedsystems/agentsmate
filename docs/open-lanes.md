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
