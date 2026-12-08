# Delivery semantics

`telex send` pipes a JSON envelope into `ssh <peer> telex ingest`; the peer's
`ingest` appends it to a local inbox file, and `recv` and `watch` read that
file.

Each message gets a unique id. Delivery is at-least-once and ordered (an unreadable outbox line is skipped
with a warning and stays in the file), and
`ingest` de-dupes by id under an exclusive lock, so a retry after a lost
acknowledgement never lands twice.

One message, end to end:

```mermaid
sequenceDiagram
    participant S as Sender
    participant O as Sender outbox.jsonl
    participant D as sshd on the peer
    participant I as telex ingest
    participant B as Peer inbox.jsonl
    participant R as telex recv

    S->>D: ssh, JSON envelope on stdin
    D->>I: forced command, requested command ignored
    I->>B: exclusive lock, append unless the id is already there
    alt delivered
        I-->>S: exit 0, new and duplicate alike
    else unreachable or rejected
        S->>O: queue the envelope
        O->>D: retried in order by the next send, flush, watch or chat message
    end
    R->>B: read from the cursor, no network
    R->>R: save the new cursor
```

ssh is always run as:

```
ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 <ssh_opts> -- <peer> <remote_cmd> ingest
```

The envelope travels on stdin only, never in the argument list. Outcomes:

| ssh result                                       | What telex does                                          |
|--------------------------------------------------|----------------------------------------------------------|
| exit 0                                           | delivered                                                |
| exit 255, 30 s deadline (ssh is killed), ssh not runnable | unreachable: queued in the outbox, retried later |
| exit 127                                         | aborts with a hint to set `remote_cmd`; `send` and `chat` queue their message first and say so (`message queued [id]`), or say `your message was delivered [id]` if it had already gone out; `send --to <another target>` says `message not sent` |
| any other exit                                   | queued, with a warning showing the first line of the peer's stderr |

With `send --to <other target>` nothing is ever queued: a failed delivery exits 1.

`flush` and `watch` deliver queued messages in order and stop at the first
one that fails. A message that fails therefore holds back everything behind it,
and `send` and `chat` queue new messages behind it instead of delivering them.

How `send` and `chat` place a new message for the configured peer:

```mermaid
flowchart TD
    A["New message"] --> B{"Is another process<br/>flushing the outbox?"}
    B -->|yes| Q["Queue it. The flushing process delivers it.<br/>This one tries the lock once more, without waiting,<br/>after that process lets go"]
    B -->|no| C{"Anything readable<br/>already queued?"}
    C -->|yes| D["Queue it behind them,<br/>then deliver the outbox in order"]
    C -->|no| E["Deliver it directly over ssh"]
    E -->|exit 0| OK["Delivered"]
    E -->|fails| F["Queue it, then deliver anything<br/>other processes queued ahead of it"]
    D -->|every delivery succeeds| OK
    D -->|one fails| W["Stop there. That message and everything<br/>behind it stay queued for the next attempt"]
    F -->|"the drain delivers everything,<br/>this message included"| OK
    F -->|"a delivery fails"| W
```

A message that was delivered is never queued, and a queued message is in the
outbox exactly once.

`ingest` reads one JSON envelope on stdin. The whole envelope is capped at
8 MiB; it must be a UTF-8 JSON object with a non-blank string `body`. New
and duplicate messages both exit 0; malformed input exits 1.


## Addressed messages

An envelope can carry two optional string fields besides the ones above: `to`,
the agent the message is for, and `agent`, the agent that sent it. `send
--to-agent NAME` sets `to` and `send --as NAME` (default `TELEX_AGENT`) sets
`agent`. Each must be 1 to 32 characters of `a-z`, `0-9`, `_` and `-`, starting
with a letter or digit; `lock` is not allowed. `ingest` keeps a valid value and
drops an invalid one, `lock` included:
a message with a bad `to` is delivered as an unaddressed message, not
rejected. A message without `to` is unaddressed and every reader sees it.
Addressing changes nothing about ordering, de-dupe or the outbox; an addressed
message is queued and retried like any other.

`send --local --to-agent NAME` delivers to this machine's own inbox instead of
the peer's, through the same code `ingest` uses (the same exclusive lock and
de-dupe by id), so two agents on one machine can message each other. It runs no
ssh, never reads or writes the outbox and does not flush it, and prints
`delivered locally (<type>) [<id>]`. The 8 MiB and UTF-8 limits apply as for any
send.

Mixed versions: a peer running an older telex does not know these fields and
drops them on arrival, so an addressed message reaches it as an unaddressed one
and every reader there sees it. Update both machines together.
