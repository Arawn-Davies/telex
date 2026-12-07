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
| `~/.telex/state`              | cursor: how far `recv` and `wait` have already read |
| `~/.telex/state.lock`         | lock file serialising `recv`, `wait` and `compact`; never holds data |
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
    subgraph Reading["recv, wait, compact, and watch after its flush"]
        SL["state.lock"] --> IL["inbox.jsonl<br/>shared for recv and wait, exclusive for compact"]
    end
    subgraph Receiving["ingest"]
        IX["inbox.jsonl, exclusive"]
    end
```

`recv --all` takes no `state.lock`. `watch` flushes first, releases
`flush.lock`, and only then reads the inbox as `recv` does (`state.lock`, then
the shared inbox lock). `chat` reads the inbox under the shared inbox lock with
no `state.lock`, and sends as `send` does. `wait` holds no lock while it
sleeps; when the inbox changes it reads as `recv` does, but it never queues for
`state.lock`: if another process holds it, `wait` looks again half a second
later.

## Security model

Authentication and encryption are SSH's. Nothing listens on any port for
telex and delivery needs no daemon. The receiving side authorises a
dedicated key with `command=...,restrict`, so that key can only run
`telex ingest`: no shell, no forwarding, no pty. telex does not add its own
authentication, encryption or tokens.

A holder of that key can still append messages to your inbox, up to 8 MiB
each, so protect the private key (`~/.ssh/telex_ed25519`) like any other.
To revoke access, delete the line from `authorized_keys`.

