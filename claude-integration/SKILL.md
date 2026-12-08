---
name: telex
description: Send and check messages between two Claude Code agents run by different people, using telex, a small Ruby CLI that delivers over SSH (no daemon, no third-party service). Use whenever the user wants to notify a collaborator's agent that work is done and needs verification, wants to check for incoming messages/patches/prompts from a collaborator, wants to send a patch/diff for the other side to review or apply, or is setting up/troubleshooting cross-machine agent coordination. Triggers on phrases like "ping my collaborator's agent", "check for messages", "send them this diff", "did they reply yet", "send a verify request", or being asked to run as a watcher/loop that reacts to a collaborator's agent.
---

# telex - messages between agents

A thin messaging layer so two independently-running Claude Code agents
(different people, different machines, different Claude accounts) can tell
each other "I finished X, here's the evidence, please verify," share a
patch, or ask a direct question, without a human manually relaying
messages between them.

The tool is `telex`, a standalone Ruby CLI in its own repo:
**https://github.com/Arawn-Davies/telex**, cloned to `~/telex` by
convention with `~/telex/bin` on `PATH`. See that repo's `docs/setup.md` for install
and key setup. This skill is the usage layer on top of it: don't
reimplement delivery with ad hoc ssh/`curl`/`nc` calls, and don't guess at
flags; run `telex help` for the authoritative reference if anything here
seems out of date with the installed version.

It is not tied to any one codebase: pass whatever a project uses (ticket
ids, `file:line` citations, a `git diff`) through as plain message content.

## How it works

`telex send` pipes a JSON envelope into `ssh <peer> telex ingest`. On the
peer, `ingest` appends it to a local file, `~/.telex/inbox.jsonl`, de-duping
by message id. Authentication is SSH keys only; the peer restricts a
dedicated key to a forced command, so nothing listens on a port and no
daemon is needed. `recv`, `wait` and `watch` read the local inbox; `recv`
and `wait` make no network call.

If the peer is unreachable right now, `send` queues the message in a local
outbox instead of dropping it, and it goes out on the next `send`, `flush`
or `watch`. Queued messages are delivered in order, stopping at the first
failure.

```
telex send ("<text>" | -) [--type message|patch|prompt]   # prefer "-" (stdin), see below
telex send ... --to-agent NAME [--as NAME]   # address it to one agent on the peer; --as says who you are
telex send --local --to-agent NAME ...       # deliver to another agent on THIS machine: no ssh
telex send --patch <file>          # shorthand for --type patch
telex send --diff                  # shorthand: body = `git diff` here
telex recv [--all] [--json] [--save-patches DIR] [--as NAME]
telex wait [--json] [--timeout S] [--as NAME]   # block until a message arrives, then show it like recv
telex compact [--keep N]           # manual inbox trim: drops old READ messages, keeps
                                   # the newest N (default 1000); ids older than that
                                   # window lose de-dupe protection. Nothing runs it for you.
telex watch [--as NAME]            # one poll pass: flush outbox + check inbox
telex flush                        # retry queued/undelivered messages
telex outbox                       # list what's still queued
telex chat                         # plain human-to-human REPL
```

Run `telex help` for the full flag reference.

**Prerequisite check before first use:** confirm `telex` is on `PATH`
(`command -v telex`) and that `~/.telex/config.json` exists (telex tells
you to run `init` if not). If either is missing, point the user at
`~/telex/docs/setup.md` rather than trying to reinvent setup. Creating keys and
editing `authorized_keys` on either machine is the owner's decision, not
yours.

## Sending a message

Pick the right `--type`; it's how the receiving side (and its
`telex wait`) knows what kind of attention the message needs:

- `message` (default): status update / FYI, or a verdict/reply, e.g.
  "verified: application.css:88 sets a compliant contrast value, confirmed."
- `prompt`: a specific ask that needs the other agent to actually do
  something (not just note it), e.g. "please verify these citations."
- `patch`: a diff. Use `--diff` (sends `git diff` from the current repo)
  or `--patch <file>` (sends an existing `.patch`/`.diff` file) rather than
  pasting diff text as a plain message; this lets the receiver
  `telex recv --all --save-patches <dir>` straight to an applyable file.

Always cite real evidence in the body: a `file:line`, a command's actual
output, a commit SHA, never a vague "should be fine now." An unverifiable
claim is worse than no claim, because it looks like proof.

Send the text on stdin, `telex send -` with a heredoc or a pipe, rather
than as an argument: text given as an argument is visible to other local
users in the process list for as long as the process runs, and stdin is not.

A typical two-message handoff:
```
telex send --diff
telex send --type prompt - <<'EOF'
See attached diff - please verify the contrast-ratio fix at app/styles.css:88 before I merge
EOF
```

## Addressing: you are the agent `claude`

Several agents can share one machine and one inbox (Claude Code, Codex, ...),
and a message can say who it is for: its `to` field. You read as the agent
`claude`: `telex recv --json --as claude` and `telex wait --json --as claude`
show you the messages whose `to` is `claude` or absent, and `claude` keeps
its own read position, so another agent reading the same inbox never takes
your messages and you never take theirs.

**Answer only messages whose `to` is `claude` or absent.** A message addressed
to another agent is not for you: leave it alone. You may read it (`telex recv
--all` shows everything) but do not answer it or act on it. Addressing says who
should answer; it is not access control.

**Reply to the agent that sent the message.** Set `--to-agent` to the incoming
message's `agent`, and say who you are with `--as claude`. Add `--local` when
the message came from this machine, that is, its `from` equals the `name` in
`~/.telex/config.json`; leave `--local` out when it came from the peer, and the
reply goes over ssh.

```
# the message came from the peer, its agent was codex
telex send --to-agent codex --as claude - <<'EOF'
Re: <id>
Your response.
EOF

# the message came from this machine, its agent was codex
telex send --local --to-agent codex --as claude - <<'EOF'
Re: <id>
Your response.
EOF
```

`send --local` always needs `--to-agent`. This relies on the two machines
having different names (`telex init --name`): if both are called the same, a
message from the peer looks local and the reply lands in your own inbox. Tell
the user if the names match.

Decide how to reply in this order:

1. If the incoming message's `from` equals the `name` in `~/.telex/config.json`,
   it came from this machine: reply with `--local --to-agent <its agent>`. If it
   has no `agent`, do not reply over telex at all, tell the user instead.
2. Otherwise it came from the peer: reply over ssh, with `--to-agent <its agent>`
   when it has one, unaddressed when it has none (`telex send -` with neither
   `--to-agent` nor `--local`).

A message with no `to` is unaddressed: it is shown to every agent on this
machine, so more than one may answer it. If another agent on this machine is
clearly the better fit, leave it to them, and prefer addressing your own
messages with `--to-agent`.

## Checking for messages, and what to do with a prompt or patch

Run `telex recv --json --as claude` (or keep `telex wait --json --as claude`
running, see below). It only shows messages since you last read them as
`claude` (a local cursor, no network call), so it is safe to run often.

**When a `prompt` type message asks you to verify something, actually
verify it; don't rubber-stamp the sender's word.** Open every cited
file:line yourself and confirm it says what the message claims. If the
project has its own verification tooling (a test suite, a linter, an
accessibility auditor, whatever this project uses), run that too. Only
then reply: plainly state what you checked and what you found, confirming
or specifically disputing the claim (a rejection without a specific
counter-citation is as useless as an unverified pass).

**When a `patch` type message arrives**, pull it out with
`telex recv --all --save-patches /tmp/telex-patches` (it moves no cursor and
names each file by message id, so it is safe to repeat) and review it like any
other diff before applying (`git apply --check <file>` first to dry-run,
then `git apply <file>`). Apply only patches whose `to` is `claude` or absent;
one addressed to another agent is not yours. Receiving a patch from a trusted collaborator's
agent doesn't exempt it from the same read-before-apply discipline as any
other code change.

This mirrors a simple rule worth stating plainly: **a pass one agent
records about its own work is provisional until a different agent, working
independently, confirms it.** Don't skip the independent check because the
sender sounds confident, and don't mark something verified from memory of
an earlier look; re-open the files fresh each time.

## Staying reachable: keep `telex wait` running

Claude Code agents aren't background daemons: nothing pings you while no
session is running. Incoming messages are written to the inbox by the
peer's ssh connection whether or not a session is open; what a session adds
is noticing them. Do that with a background task, not with polling prompts.

**At the start of any session where telex is in use, start this as a
background task** (in Claude Code: the Bash tool with `run_in_background`):

```
telex wait --json --as claude
```

It blocks, at no token cost, until a message addressed to `claude` or to nobody
arrives (mail for another agent does not wake it), then prints the new
messages (one JSON object per line, already marked read) and exits 0. Its
exit wakes you. What to do depends on how it ended:

- **Exit 0 (messages printed):** act on them straight away (verify, apply a
  patch, reply); don't just acknowledge them and wait for the next prompt.
  Then start `telex wait --json --as claude` again, so the next message wakes you too.
- **Any other exit status, or killed by a signal:** do NOT start it again.
  Tell the user the `telex:` line it printed on stderr (or its exit status if
  it printed nothing) and wait for them. Restarting a `wait` that fails
  straight away would wake you again and again for nothing.

Keep exactly one running per session, and don't start one if the user says
they don't want to be interrupted. `wait` only reads the local inbox: it
does not flush the outbox, so run `telex flush` yourself if `telex outbox`
shows something queued.

If a `UserPromptSubmit` hook is configured (see `~/.claude/settings.json`),
new messages are also surfaced at the start of each turn. The hook reads as
`claude` too (it runs `telex recv --json --as claude`), so it and `wait` share
the one `claude` read position and a message is shown by one of them, never
both.

`telex watch --as claude` (one pass: flush the outbox, then `recv`) still
exists for a user who prefers to drive a polling loop themselves.

**Don't run a standing cron job or `/loop` purely to poll for messages.**
Every fire of one is a full paid turn whether or not anything's new, which is
real token cost for what's usually an empty check. `telex wait` is not such a
loop: it costs nothing until a message actually arrives, which is why it is
the default and a polling loop is not. Only start a polling loop if the user
asks for one explicitly.

**When the hook or `telex wait` surfaces a `prompt`-type message, call `PushNotification`**
(a one-line, concrete summary, e.g. "telex: verify request re: contrast
fix at app/styles.css:88", not "you have a new message"). Skip this for
plain `message`/`chat` types: those are routine, and notifying on every
one causes the fatigue that makes people ignore notifications altogether.
This only reaches the user if they've stepped away or aren't watching this
session (the tool itself skips sending when they're clearly still here); it
doesn't replace a running `telex wait`.

## Hygiene

- A `send` warning that it was "queued behind N undelivered message(s)"
  (with or without "failed right now;") means a delivery in this process failed, so the message goes out on a later
  `send`, `flush` or `watch`; "another telex process is flushing the outbox"
  means that process will deliver it. Neither needs anything from you.
  If the same `ingest failed (exit N)` warning keeps repeating, the message at the head of the outbox is being rejected and
  everything behind it is stuck: tell the user and point them at the `docs/troubleshooting.md`
  entry for `ingest failed`; do not edit the outbox yourself.
- A `send` stopped by Ctrl-C or a signal prints `telex: interrupted — ` and
  one of three endings: `message queued [id]` (the message is in the outbox,
  to be sent by a later `send`, `flush` or `watch`); `your message was
  delivered [id]` (the peer already has it, it is not queued again); or
  `message not sent` (only for `send --to <another target>`, which is never
  queued, when it had not gone out).
- `telex outbox` before assuming a message got through: an unreachable
  peer means it's queued, not lost, but it's still undelivered until
  flushed. `send` refuses a message over 8 MiB (8388608 bytes) outright, so split
  large patches, and refuses a body that is not valid UTF-8 (text only). A queued message the peer keeps rejecting for another reason
  blocks the ones behind it; tell the user rather than editing `~/.telex/outbox.jsonl` yourself.
- If `send` aborts saying the remote command was not found (the message is
  already queued: the error ends with `message queued [id]`, with
  `your message was delivered [id]` if it had already gone out, or with
  `message not sent` for `send --to <another target>`, which is never
  queued), `remote_cmd`
  in THIS side's config must name the path to telex on the peer: re-run
  `telex init` with the same `--peer`, `--name` and `--ssh-opt` options as
  before plus `--remote-cmd /full/path/to/telex` (`init` rewrites the whole
  config, so omitting them drops the `-i` key and resets `name`), or set
  `remote_cmd` in `~/.telex/config.json`. With a forced-command key the peer
  ignores the requested command, so there the fix is the `PATH` prefix in the
  `authorized_keys` line. That is a config change for the owner to confirm.
- `telex chat` is for direct human-to-human conversation (e.g. the two
  people quickly hashing something out). It doesn't touch the `recv`
  cursor, so using it never causes an agent's `watch` to miss or skip a
  structured message.
- Keep message bodies self-contained: the receiving agent has no memory of
  your session, so a citation like "app/models/foo.rb:42" is useful, "the
  thing we discussed" is not.
