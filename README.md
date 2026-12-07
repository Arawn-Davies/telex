# telex

Messages between two Claude Code agents running on different machines or
accounts, delivered over SSH. `telex send` pipes a JSON envelope into
`ssh <peer> telex ingest`; the peer's `ingest` appends it to a local inbox
file, and `recv`/`watch` read that file. There is no daemon, no listening
port and no shared secret: authentication is SSH keys, and the receiving
side restricts a dedicated key to a forced command so that key can deliver
messages and do nothing else.

```mermaid
flowchart LR
    subgraph You["Your machine"]
        YS["telex send / flush / chat"]
        YIn["telex ingest\n(run by sshd, forced command)"]
        YInbox[("inbox.jsonl")]
        YR["telex recv / watch"]
        YIn --> YInbox --> YR
    end

    subgraph Them["Their machine"]
        TS["telex send / flush / chat"]
        TIn["telex ingest\n(run by sshd, forced command)"]
        TInbox[("inbox.jsonl")]
        TR["telex recv / watch"]
        TIn --> TInbox --> TR
    end

    YS -- SSH connection --> TIn
    TS -- SSH connection --> YIn
```

It is not tied to any codebase: a general-purpose CLI, usable from any
project.

## Prerequisites

1. **Ruby 3.1+ on the host**, not inside a project's Docker container. The
   tool uses only Ruby's standard library, so there is nothing to
   `bundle install`. Check with `ruby -v`. If you need a Ruby, rbenv works
   (`rbenv install 3.1.2 && rbenv global 3.1.2`); rbenv only takes effect in
   a new interactive shell.
2. **Working `ssh` in both directions.** Each person must be able to reach
   the other's machine over SSH by key, non-interactively. telex runs ssh
   with `BatchMode=yes`, so it never prompts for a password or passphrase.
   Anything that works for ssh works here: a LAN, a WireGuard tunnel, an
   `~/.ssh/config` alias, a jump host. Links with a clamped MTU are fine.

3. **The peer's host key already in `known_hosts`.** Under `BatchMode=yes`
   an unknown host key makes ssh exit 255, so every message would just
   queue. Connect once interactively (`ssh user@host`), verify the
   fingerprint with the peer's owner, and accept it. Do not turn host key
   checking off to get around this.

Both sides install telex and run `init`; each side's `ingest` is what the
other side's ssh invokes.

## Install

```
git clone https://github.com/Arawn-Davies/telex.git ~/telex
chmod +x ~/telex/bin/telex ~/telex/bin/telex_hook.py   # normally already set
export PATH="$HOME/telex/bin:$PATH"                     # add to ~/.bashrc or ~/.zshrc
```

Check: `telex help` prints the usage text.

## Key setup (once per direction)

Messages from A to B travel over an SSH connection that A opens to B. So
for each direction, the sender creates a dedicated key and the receiver
authorises it with a forced command. For A sending to B:

**1. On A (the sender)**, make a key used only for telex:

```
ssh-keygen -t ed25519 -f ~/.ssh/telex_ed25519 -N ''
cat ~/.ssh/telex_ed25519.pub     # give this one line to B's owner
```

The key has no passphrase because telex runs ssh non-interactively. Only
the `.pub` file is ever shared.

**2. On B (the receiver)**, add one line to `~/.ssh/authorized_keys` for the
account that will receive messages, replacing the placeholders:

```
command="<abs path to telex> ingest",restrict ssh-ed25519 <pubkey> telex
```

`<abs path to telex>` is the full path of B's `bin/telex` (for example
`/home/user/telex/bin/telex`), and `<pubkey>` is the base64 part of A's
`.pub` line. The trailing `telex` is just the key comment.

What the restriction buys: that key can deliver messages and nothing else.
`restrict` disables pty allocation, port/agent/X11 forwarding and rc-file
execution, and `command=` makes sshd run `telex ingest` instead of whatever
the client asked for, so the login shell is bypassed. telex ignores the requested command (`SSH_ORIGINAL_COMMAND`)
entirely: `ingest` only reads one JSON envelope from stdin.

Note: a forced command runs without your interactive shell setup, so rbenv
is not on its `PATH`. If B's Ruby comes from rbenv, prefix the path so the
`#!/usr/bin/env ruby` line resolves:

```
command="PATH=$HOME/.rbenv/shims:$PATH <abs path to telex> ingest",restrict ssh-ed25519 <pubkey> telex
```

Do the same in the other direction (B makes a key, A authorises it) if both
of you will send.

**3. On A**, point telex at B:

```
telex init --peer user@host --name alice --ssh-opt -i --ssh-opt ~/.ssh/telex_ed25519
```

`--peer` is any ssh target (`user@host` or an alias from `~/.ssh/config`).
`--ssh-opt` is repeatable and each value is one argument to ssh, so `-i`
and the key path are two options as shown. If the alias in `~/.ssh/config`
already sets `IdentityFile`, no `--ssh-opt` is needed:

```
telex init --peer bob-box --name alice
```

Other `init` flags: `--name` (display name, defaults to `$TELEX_NAME` or
`whoami`) and `--remote-cmd PATH` (the telex path on the peer as ssh would
find it, default `telex`). With a forced command, `--remote-cmd` is
ignored by the peer, but it still has to be right if you do not use one:

```
telex init --peer user@host --remote-cmd /home/user/telex/bin/telex
```

Config lands in `~/.telex/config.json` with `name`, `peer`, `remote_cmd`
and `ssh_opts`. A peer starting with `-` is rejected.

**4. Test it.** On A: `telex send "test message"`. On B, `recv` needs B to
have run `telex init --peer <A's ssh target>` first; then `telex recv`
shows the message.

On B, `ingest` works even if B never ran `init`: it needs no config and
creates `~/.telex/` on first use. B only needs `init` to send, `recv`,
`watch` or `chat`.

## Using it

**Send a message:**

```
telex send "Fixed the contrast ratio on the login form, evidence at app/styles.css:88 - please verify"
```

Pipe longer content, or use the patch shorthands (the receiver can save a
patch straight to an applyable file):

```
git diff | telex send -
telex send --diff
telex send --patch fix.patch
telex send --type prompt "Please verify the cited lines"
```

Types are `message` (default), `patch` and `prompt`. An unknown type is
stored as `message` on arrival. `chat` is the type `telex chat` sets; `--type
chat` is accepted and delivers a message labelled `chat`, nothing more. `--to TARGET` overrides the configured peer
for one send; the outbox only holds messages for the configured peer, so a send
to a different target does not flush the outbox and, if delivery fails, is not
queued (it exits 1). A `--to` that names the configured peer is a plain send. A message whose JSON envelope is over 8 MiB (8388608 bytes,
the limit the peer enforces) is refused by `send` and is neither sent nor
queued; in `chat` such a line is skipped with a notice.
A body that is not valid UTF-8 (telex carries text only) is refused the same
way; `chat` skips such a line with a notice.

Text given as an argument (`telex send "<text>"`) is visible to other local
users in the process list (`ps`) for as long as the process runs; use
`telex send -` (stdin) for anything sensitive.

If anything is already queued, `send` queues the new message after it and
then flushes the outbox in order, so a new message never overtakes an older
one. If a delivery ahead of it fails, the new message stays queued and `send`
warns `deferred (queued behind N undelivered message(s))`; if its own delivery
was tried and failed as well, the warning says `failed right now; queued behind
N undelivered message(s)`. If another telex process is
already flushing, the message is queued and that process delivers it (`send`
warns that delivery was deferred, unless that process has already got it out). If the peer is
unreachable it is queued, not dropped, and goes out on the next `send`,
`flush`, `watch` or `chat` message. If `send` or `chat` is stopped by Ctrl-C or
SIGTERM while it delivers, the ssh it started is stopped, telex says what became
of the message and then dies by the signal, so an enclosing shell loop stops
too. The line is `telex: interrupted — ` followed by one of three endings:
`message queued [id]` (the message is in the outbox, once, and goes out later);
`your message was delivered [id]` (ssh had already accepted it, or it was queued
and another process has delivered it since, so it is not queued again); or
`message not sent` (only for `--to <another target>`, which is never queued,
when the message had not gone out). A `--to` naming the configured peer
behaves like a plain `send`. The `remote command not found` error ends with
the same three endings. These queued and deferred warnings
normally need no action. If the same `ingest failed (exit N)` warning keeps
repeating, though, the message at the head of the outbox is being rejected by
the peer and every later `send` queues behind it: see Troubleshooting.

`-h` / `--help` is help only as the first argument of `send`. Text that
starts with a dash needs `--` before it: `telex send -- -h is a flag`.

```
telex flush      # retry the outbox now, in order
telex outbox     # list what is still queued
```

`flush` prints `telex flush: delivered N, M still pending` when something is
still waiting, and appends `, K unreadable line(s) kept` if the outbox holds
lines it cannot read; those are never sent and never block anything.

**Check your inbox.** This reads the local file only, with no network call,
so it is cheap to run often:

```
telex recv                          # only messages since you last checked
telex recv --all                    # replay everything
telex recv --json                   # one JSON object per message
telex recv --save-patches DIR       # also write patch messages to DIR/<id>.patch
                                    # (other characters in the id become _; ids over 64
                                    # chars are cut and get a hash suffix; if two ids map
                                    # to one name, later ones get -2, -3, ...; symlinks
                                    # are never followed)
```

`recv --all` never moves the cursor and takes no lock, so it is safe to page
(`telex recv --all | less`). A plain `recv` holds a lock until its output has
been written and the cursor saved, so other `recv`, `watch` and `compact`
calls wait for it.

**Trim the inbox.** Nothing removes messages from the inbox except
`telex compact [--keep N]`, which is manual: nothing runs it for you. It removes messages you have already read
(those before the `recv` cursor) except the newest N of them (default 1000),
keeps every unread message, resets the cursor to match, and prints
`telex compact: removed X, kept Y` (Y counts the read messages kept). The
kept messages preserve de-dupe for late retries: an id older than the kept
window loses de-dupe protection, so a late retry of it would be accepted
again.

In the human-readable output of `recv`, `chat` and `outbox`, control characters
(except newline and tab) are shown as `?`. `--json` output and saved patch
files are not altered.

**Automatic pickup while working.** `telex watch` is one poll pass: it
flushes the outbox (skipped when another telex process is already flushing),
then runs `recv`, and exits 0 whether or not there was anything to send or read (it exits
non-zero only if telex is not initialised, the config is invalid, the inbox
cannot be read, a telex lock or state file cannot be used, or the remote
command is not found). Drive it with
Claude Code's `/loop` skill:

```
/loop 1m /telex watch
```

**Talk directly.** `telex chat` is a plain human-to-human REPL (`/quit` to
leave). Its messages go over the same ssh delivery, and it tails the inbox
without touching the cursor that `recv` and `watch` use.

## Delivery semantics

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
| exit 127                                         | aborts with a hint to set `remote_cmd`; `send` and `chat` queue their message first and say so (`send --to` says it was not sent) |
| any other exit                                   | queued, with a warning showing the first line of the peer's stderr |

With `send --to <other target>` nothing is ever queued: a failed delivery exits 1.

`flush` and `watch` deliver queued messages in order and stop at the first
one that fails. A message that fails therefore holds back everything behind it,
and `send` and `chat` queue new messages behind it instead of delivering them.

How `send` and `chat` place a new message for the configured peer:

```mermaid
flowchart TD
    A["New message"] --> B{"Is another process<br/>flushing the outbox?"}
    B -->|yes| Q["Queue it. The flushing process delivers it,<br/>or this one does once the lock is free"]
    B -->|no| C{"Anything readable<br/>already queued?"}
    C -->|yes| D["Queue it behind them,<br/>then deliver the outbox in order"]
    C -->|no| E["Deliver it directly over ssh"]
    E -->|exit 0| OK["Delivered"]
    E -->|fails| F["Queue it, then deliver anything<br/>other processes queued ahead of it"]
    D -->|every delivery succeeds| OK
    D -->|one fails| W["Stop there. That message and everything<br/>behind it stay queued for the next attempt"]
    F --> W
```

A message that was delivered is never queued, and a queued message is in the
outbox exactly once.

`ingest` reads one JSON envelope on stdin. The whole envelope is capped at
8 MiB; it must be a UTF-8 JSON object with a non-blank string `body`. New
and duplicate messages both exit 0; malformed input exits 1.

## Files

The directory is created mode 0700 and every file in it mode 0600, whatever the
umask; `init` tightens an existing directory and files to match.

| Path                          | What                                              |
|-------------------------------|---------------------------------------------------|
| `~/.telex/config.json`        | your name, peer ssh target, remote command, ssh options |
| `~/.telex/inbox.jsonl`        | log of every message you have received; only `compact` removes lines |
| `~/.telex/outbox.jsonl`       | messages queued because the peer was unreachable  |
| `~/.telex/outbox.lock`        | lock file serialising outbox reads and writes; never holds data |
| `~/.telex/state`              | cursor: how far `recv` has already read           |
| `~/.telex/state.lock`         | lock file serialising `recv` and `compact`; never holds data |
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
    subgraph Reading["recv, compact"]
        SL["state.lock"] --> IL["inbox.jsonl<br/>shared for recv, exclusive for compact"]
    end
    subgraph Receiving["ingest"]
        IX["inbox.jsonl, exclusive"]
    end
```

`recv --all` takes no `state.lock`.

## Security model

Authentication and encryption are SSH's. Nothing listens on any port for
telex and nothing runs in the background. The receiving side authorises a
dedicated key with `command=...,restrict`, so that key can only run
`telex ingest`: no shell, no forwarding, no pty. telex does not add its own
authentication, encryption or tokens.

A holder of that key can still append messages to your inbox, up to 8 MiB
each, so protect the private key (`~/.ssh/telex_ed25519`) like any other.
To revoke access, delete the line from `authorized_keys`.

## Claude Code integration

`claude-integration/` has a skill (`SKILL.md`) and a `UserPromptSubmit`
hook snippet that let Claude Code drive telex itself: the message types,
when to verify rather than acknowledge, and surfacing new messages at the
start of a turn. `CLAUDE.md` in this repo is the step-by-step for an agent
to install all of it.

```
mkdir -p ~/.claude/skills/telex
cp ~/telex/claude-integration/SKILL.md ~/.claude/skills/telex/SKILL.md
```

For the hook, merge the `hooks` key of
`claude-integration/hook-settings-snippet.json` into `~/.claude/settings.json`
(append to an existing `UserPromptSubmit` array rather than replacing it).
The hook runs `python3 "$HOME/telex/bin/telex_hook.py"`, which runs
`telex recv --json` and adds any new messages to the turn's context. If `recv`
itself fails, the hook adds one line with its error (the last `telex:` line of its stderr,
else the first line; if it printed nothing, its exit status or the signal that
killed it), so a broken inbox is not mistaken for no mail.

```mermaid
sequenceDiagram
    participant U as You
    participant C as Claude Code
    participant H as telex_hook.py
    participant T as telex recv --json
    participant B as inbox.jsonl

    U->>C: submit a prompt
    C->>H: UserPromptSubmit hook, 10 s limit
    H->>T: run it, give up silently after 5 s
    T->>B: read from the cursor
    T-->>H: new messages, one JSON object per line
    H-->>C: additionalContext listing them, or the recv error
    C-->>U: the turn starts with the messages in context
```

The hook prints nothing when telex is not installed, not initialised or has no
new messages. Patch bodies are not put into context (only their size); bodies
over 4000 characters are cut, with a pointer to `telex recv --all`.

## Troubleshooting

- **A warning that delivery to the peer failed right now and the message
  was queued**: ssh exited 255 or timed out, so the message is in the
  outbox. Check that the host is
  reachable, the key is accepted and the peer's host key is already trusted,
  using the same `ssh_opts` and `BatchMode=yes` (no prompts). Then run
  `telex flush`.
- **`remote command not found` (exit 127)**: the peer could not find
  `telex`. Re-run `telex init` with the same `--peer`, `--name` and
  `--ssh-opt` options as before plus `--remote-cmd /full/path/to/telex` (`init`
  rewrites the whole config, so leaving them out drops your `-i` key and
  resets `name`), or set `remote_cmd` in `~/.telex/config.json`. With a forced
  command the peer ignores the requested command, so fix the `PATH` prefix in
  the `authorized_keys` line instead. A `send` or `chat` message that hit
  this error is already queued (the error ends with `message queued [id]`), or
  was already delivered by this process (`your message was delivered [id]`:
  it is not queued again); with `--to <another target>` it is never queued
  (`message not sent`, unless it had already been delivered).
  Run `telex flush` after fixing it.
- **Forced command fails but your own ssh login works**: the forced command
  has no rbenv `PATH`. Use the `PATH=$HOME/.rbenv/shims:$PATH` prefix shown
  in the key setup section.
- **`ingest failed (exit 1): ...` warning**: the peer rejected the envelope
  (for example the peer's inbox cannot be written). The message was queued (unless
  `--to` named another target, in which case nothing is queued). `flush` and `watch`
  stop at the first message that fails, so a queued message the peer keeps
  rejecting stays at the head of the outbox and holds back everything behind
  it, including every later `send`, which is queued behind it, until you remove
  that line from `~/.telex/outbox.jsonl` by hand. (`send`
  refuses an over-8 MiB message, or one that is not valid UTF-8, up front, so
  neither causes this.)
- **Prompted for a password / `Permission denied`**: telex never prompts.
  The key is not authorised on the peer, or `--ssh-opt -i ...` points at
  the wrong file.
- **`ruby -v` shows a system Ruby, not rbenv's**: open a new terminal;
  rbenv wires into interactive shells only.

## Testing

```
bash test/smoke.sh
```

Runs the suite against a fake ssh and needs no sshd. It runs its parts in
parallel (8 at a time; `TELEX_SMOKE_JOBS=1` runs them one by one) and prints
their output in a fixed order. `TELEX_SLOW_TESTS=1` adds the 30-second
deadline case. Two environment variables are the test
seams: `TELEX_HOME` overrides the `~/.telex` directory and `TELEX_SSH`
overrides the ssh executable.
