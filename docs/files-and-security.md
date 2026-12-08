# Files, locks and security

## Files

The directory is created mode 0700 and every file in it mode 0600, whatever the
umask; `init` tightens an existing directory and files to match.

| Path                          | What                                              |
|-------------------------------|---------------------------------------------------|
| `~/.telex/config.json`        | your name, peer ssh target, remote command, ssh options |
| `~/.telex/inbox.jsonl`        | log of every message you have received; only `compact` removes lines |
| `~/.telex/outbox.jsonl`       | messages queued because the peer was unreachable  |
| `~/.telex/outbox.lock`        | lock file serialising outbox reads and writes; never holds data |
| `~/.telex/state`              | cursor of the unnamed reader: how far `recv` and `wait` without `--as` have read; `init` creates it empty |
| `~/.telex/state.NAME`         | cursor of the reader named `NAME` (`--as NAME` or `TELEX_AGENT`), same format as `state`; created on that reader's first use. The `state.*` names are reserved: see below |
| `~/.telex/state.lock`         | lock file serialising every reader (`recv`, `wait`, `watch`) and `compact`; never holds data |
| `~/.telex/flush.lock`         | lock file held by the one process flushing the outbox; never holds data |
| `~/.telex/*.tmp`              | short-lived files renamed into place (inbox, outbox, cursor); one left by a crash is safe to delete |

Locks are always taken in the same order, so two telex processes cannot
deadlock. `outbox.lock` is held only for a read or a rewrite of the outbox,
never while ssh runs; `flush.lock` is held for the whole flush, ssh included.

```mermaid
flowchart LR
    subgraph Sending["send, chat, flush, watch"]
        FL["flush.lock"] --> OL["outbox.lock"]
    end
    subgraph Reading["recv, wait, compact, and watch after its flush (every named reader too)"]
        SL["state.lock"] --> IL["inbox.jsonl<br/>shared for recv and wait, exclusive for compact"]
    end
    subgraph Receiving["ingest"]
        IX["inbox.jsonl, exclusive"]
    end
```

Every reader, named or not, serialises on the one `state.lock`, then takes the
inbox lock, and `compact` takes the same two locks in the same order. `recv --all` takes no `state.lock`. `watch` flushes first, releases
`flush.lock`, and only then reads the inbox as `recv` does (`state.lock`, then
the shared inbox lock). `chat` reads the inbox under the shared inbox lock with
no `state.lock`, and sends as `send` does. `wait` holds no lock while it
sleeps; when the inbox changes it reads as `recv` does, but it never queues for
`state.lock`: if another process holds it, `wait` looks again half a second
later.

## Named readers and compaction

Each named reader has its own cursor file `state.NAME`, written the same way as
`state` (a temp file renamed into place). Its first `recv`, `watch` or `wait`
`--as NAME` creates it holding the value of `state` (0 if there is none), whether
or not anything is shown: for `recv` and `watch` the value at that moment, for
`wait` the value `state` had when `wait` started. `recv --all` never creates or
moves one. `lock` is not allowed as an agent name, because `state.lock` is the
lock file. Every file named `state.NAME` in the telex home is treated as a
reader's cursor by `compact` and rewritten, so keep no backups or other files
under such names: a file like `state.bak` holds compaction back and is
overwritten.

`compact` cuts the inbox at the smallest cursor across `state` and every
`state.NAME`, so no reader loses a message it has not read, and moves every
cursor down by the lines removed. When the cursors differ it adds a second
line, `telex compact: held back by <who> (cursor N of M messages)`, naming the
reader at the smallest cursor. That line also appears when `--keep` is what
limits the cut, so it does not by itself mean nothing could be removed.

`telex init` creates an empty `state`. Where every agent reads by name, nothing
advances it, so it holds `compact` back at 0. The safe way to compact there is
to run a plain `telex recv` first (it marks everything read for the unnamed
reader, and leaves each existing named reader's position alone) and then
`telex compact`. Only do that once every agent on this machine has read at
least once, so that each has its own `state.NAME`: the plain `recv` also moves
the position that an agent that has never read will start from, so such an
agent would skip its unread mail. Do not delete the `state` file: it is the starting point for
any named reader that has not read yet, and a reader with no state file does
not hold compaction back, so its unread mail could be removed.

## Security model

Authentication and encryption are SSH's. Nothing listens on any port for
telex and delivery needs no daemon. The receiving side authorises a
dedicated key with `command=...,restrict`, so that key can only run
`telex ingest`: no shell, no forwarding, no pty. telex does not add its own
authentication, encryption or tokens.

A holder of that key can still append messages to your inbox, up to 8 MiB
each, so protect the private key (`~/.ssh/telex_ed25519`) like any other.
To revoke access, delete the line from `authorized_keys`.

Addressing is not access control, and not a lock. `to` and `--as` are
self-declared, and every agent running as the same user can read the whole inbox
file; `recv --all` shows every message, addressed or not. Addressing says which
agent should answer, not which may read. It is also not a lock on the mail: a
message `to` one agent stays in the inbox until `compact` removes it.

Known limits of named readers:

- A reader that has never run has no cursor file, so it does not protect its
  mail from `compact`: run each reader once (a `recv --as NAME` is enough)
  before compacting if it must not lose anything.
- If a reader's very first `wait` starts while another telex process holds
  `state.lock`, and a `compact` runs in that same moment, that reader may be
  shown messages it has already read, once.
- The first-start window: if an agent's first-ever `telex wait --as NAME`
  starts while another telex process holds `state.lock`, and in that moment an
  unnamed reader reads a message and another reader with the same NAME (the
  hook, say) also starts for the first time, that message can be missed by
  NAME. It can only happen before NAME has its own `state.NAME`; running
  `telex recv --as NAME` once beforehand removes it (see Updating in
  [Claude Code](claude-code.md#updating)).
