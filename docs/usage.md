# Using telex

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
the peer and every later `send` queues behind it: see [Troubleshooting](troubleshooting.md).

**Address a message to one agent.** A machine can run several agents at once
(Claude Code and Codex, say) that share one inbox. A message carries two
optional fields: `to`, the agent it is for, and `agent`, the agent that sent
it.

```
telex send --to-agent codex --as claude "please review app/styles.css:88"
telex send --local --to-agent codex --as claude "please review app/styles.css:88"
```

`--to-agent NAME` sets `to`. `--as NAME` sets `agent`; its default is the
environment variable `TELEX_AGENT`, and with neither the message carries no
`agent`. A name is 1 to 32 characters of `a-z`, `0-9`, `_` and `-`, starting with
a letter or digit; `lock` is not allowed. Without `--local` the message goes to
the configured peer over ssh exactly as before, so `--to-agent` names an agent
on the peer's machine. With `--local` it is appended to this machine's own
inbox instead: no ssh, nothing queued or flushed, and the output is
`delivered locally (<type>) [<id>]`. `--local` needs `--to-agent` (who on this
machine it is for) and cannot be combined with `--to`. Which agent sends and
which receives gives the four pairings:

| From | To | Command |
|---|---|---|
| Claude, this machine | Codex, this machine | `telex send --local --to-agent codex --as claude -` |
| Codex, this machine | Claude, this machine | `telex send --local --to-agent claude --as codex -` |
| Claude, this machine | Claude on the peer | `telex send --to-agent claude --as claude -` |
| Codex, this machine | Codex on the peer | `telex send --to-agent codex --as codex -` |

To reply, set `--to-agent` to the incoming message's `agent`, and decide
between the two routes in this order:

1. If its `from` equals this machine's configured name, it came from this
   machine: reply with `--local --to-agent <its agent>`. If it has no `agent`,
   do not reply over telex at all, tell the user instead.
2. Otherwise it came from the peer: reply over ssh, with `--to-agent <its
   agent>` when it has one, unaddressed when it has none.

This only works if the two machines have different names (`telex init
--name`): with the same name on both, a message from the peer looks local.

A message with no `to` is shown to every agent on the machine, so more than one
may answer it: prefer addressing your own messages with `--to-agent`.

Addressing is a convention between cooperating agents, not access control: see
[Files, locks and security](files-and-security.md).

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
telex recv --as claude              # read as the agent claude (see below)
telex recv --save-patches DIR       # also write patch messages to DIR/<id>.patch
                                    # (other characters in the id become _; ids over 64
                                    # chars are cut and get a hash suffix; if two ids map
                                    # to one name, later ones get -2, -3, ...; symlinks
                                    # are never followed)
```

`recv --all` never moves the cursor and takes no lock, so it is safe to page
(`telex recv --all | less`). To save patches without touching any reader's
position, use `telex recv --all --save-patches DIR`: it creates and moves no
cursor and names each file by message id, so it is safe to repeat. Apply only
patches whose `to` is your own agent name or absent. A plain `recv` holds a lock until its output has
been written and the cursor saved, so other `recv`, `watch` and `compact`
calls wait for it.

**Read as an agent.** `recv`, `wait` and `watch` take `--as NAME` (default: the
environment variable `TELEX_AGENT`). A named reader is shown the messages whose
`to` is `NAME` or absent, and keeps its own cursor in `state.NAME`, so two
agents on one inbox, say `claude` and `codex`, each see their own mail and the
unaddressed mail exactly once, in order, whatever the other does. With neither
`--as` nor `TELEX_AGENT` you are the unnamed reader: you see everything and use
the plain `state` file, as before. An invalid `TELEX_AGENT` makes `telex send`,
`recv`, `wait` and `watch` exit 1 with `invalid agent name: ... (TELEX_AGENT)`
when no `--as` is given; an empty value is the same as unset. The Claude Code hook ignores `TELEX_AGENT`
and always reads as `claude`.

```
telex recv --json --as claude
telex wait --json --as codex
```

A named reader pins its cursor on first use: its first `recv --as NAME`,
`watch --as NAME` or `wait --as NAME` creates `state.NAME` holding the value of
the plain `state` at that moment (for `wait`, the value `state` had when `wait`
started; 0 if there is none), even when nothing is shown. From then on that reader is independent of the unnamed one, so history
already read is not replayed and a later plain `recv` does not hide its mail.
`recv --all` never creates or moves a cursor. When only other agents' mail is
pending, `recv --as NAME` prints `(no new messages)`.

**Trim the inbox.** Nothing removes messages from the inbox except
`telex compact [--keep N]`, which is manual: nothing runs it for you. It removes messages you have already read
(those before the smallest cursor, across `state` and every `state.NAME`)
except the newest N of them (default 1000), keeps every message some reader has
not read, moves every cursor to match, and prints
`telex compact: removed X, kept Y` (Y counts the read messages kept). The
kept messages preserve de-dupe for late retries: an id older than the kept
window loses de-dupe protection, so a late retry of it would be accepted
again. When the readers' cursors differ, a second line says which one is
holding the cut back, `telex compact: held back by <who> (cursor N of M messages)`;
it also appears when `--keep` is what limits the cut. Where every agent reads by
name, nothing advances the plain `state` file, so it holds `compact` back: see
[Files, locks and security](files-and-security.md) for the safe way to compact.

In the human-readable output of `recv`, `chat` and `outbox`, control characters
(except newline and tab) are shown as `?`. `--json` output and saved patch
files are not altered.

**Wake on arrival.** `telex wait` blocks until a message arrives, then shows
it exactly as `recv` would (and marks it read) and exits 0. It reads the local
inbox only, checking the inbox file (its size and identity) twice a second, so it makes no network
call and does not flush the outbox. An agent runs it as a background task: its
exit wakes the agent, which handles the messages and starts it again, with no
polling prompts.

```
telex wait                 # block until something arrives
telex wait --json          # same, one JSON object per message
telex wait --timeout 60    # give up after 60 s: exit 2, nothing on stdout
telex wait --json --as claude   # wake only for mail for claude or for nobody
```

`wait`, `recv` and the hook that read as the same name share that name's read
cursor, so each message is shown to it once, by whichever sees it first.
`wait --as NAME` wakes only for a message addressed to `NAME` or to nobody;
mail for another agent leaves it asleep. `wait` never queues behind another telex
process that is in the middle of a `recv`: it looks again half a second later,
so `--timeout` holds. Any exit status other than 0 and 2 is an error; an agent
should report it and not start `wait` again.

**Poll pass.** `telex watch` is one poll pass: it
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

