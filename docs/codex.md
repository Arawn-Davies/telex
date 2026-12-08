# Codex integration

`codex-integration/` has a skill (`SKILL.md`) and a local watcher
(`telex-wake.rb`). The skill covers reading, verifying and replying to messages.
With telex already set up, install the skill from this checkout.

```sh
mkdir -p ~/.agents/skills/telex
cp codex-integration/SKILL.md ~/.agents/skills/telex/SKILL.md
```

Start a new session after installing the skill. Codex discovers it in the
[user skill directory](https://learn.chatgpt.com/docs/build-skills).
There are no required entries in `~/.codex/config.toml`.

## Wake on arrival

A background command exiting does not start a new Codex turn by itself.
The watcher waits on the local inbox and uses `codex queue` to start a turn
on the same idle thread. The CLI session and watcher must connect to the
same [Codex app server](https://learn.chatgpt.com/docs/app-server).
This was checked with Codex CLI 0.174.0 over a local Unix socket, using a
mock model and fake inbox output.

In one terminal, create a private directory and start the app server. Keep
it running and note the directory printed by the second command.

```sh
TELEX_CODEX_DIR=$(mktemp -d /tmp/telex-codex.XXXXXXXX)
printf '%s\n' "$TELEX_CODEX_DIR"
codex app-server --listen "unix://$TELEX_CODEX_DIR/codex.sock"
```

In the project where you want to work, set `TELEX_CODEX_DIR` to the printed
directory and start the session.

```sh
codex --remote "unix://$TELEX_CODEX_DIR/codex.sock"
```

Submit an initial prompt and use `/status` to find the session UUID.
In a third terminal, set `TELEX_CODEX_DIR` to the same directory and
`THREAD_UUID` to that UUID, then run this from the telex checkout.

```sh
ruby codex-integration/telex-wake.rb \
  "unix://$TELEX_CODEX_DIR/codex.sock" "$THREAD_UUID" "$TELEX_CODEX_DIR"
```

Each `telex wait --json --as codex` reads and marks a batch as read. The
watcher saves its output in a private file and queues a prompt containing the
file path. The skill reads the file during the turn. Waiting consumes no model
turns. The watcher reads as the agent `codex`: it wakes only for messages
addressed to `codex` or to nobody, and keeps its own cursor in `state.codex`,
independent of the Claude Code hook (`claude`) and of a plain `recv`. Use one
reader per agent name: run one watcher for `codex`, and do not start a second
`codex` reader (another `telex wait --as codex`, or `recv --as codex`) beside
it, since they would share the one cursor and take each other's messages. The
skill tells Codex to answer only messages for `codex` or for nobody, and how
to reply by name (`--to-agent`, plus `--local` for a message from this
machine; a local message with no `agent` gets no reply over telex); that
needs the two machines to have different names (`telex init --name`). Codex
saves a patch with `telex recv --all --save-patches DIR`, which moves no
cursor, and applies only patches whose `to` is `codex` or absent.

Stop the watcher with Ctrl-C when you're done. If queueing fails, the
watcher stops and reports the saved batch path. Once the session is
reachable again, ask it to handle that file, then restart the watcher for
new arrivals. The files stay in the private directory for recovery. Remove
them once their messages have been handled.

This setup covers a live CLI session on the shared server. It does not
automatically wake a Desktop session or reopen a closed CLI session.
For a manual check, ask Codex to use `$telex` to run
`telex recv --json --as codex` at the start of a turn, or run
`telex watch --as codex` yourself to flush the outbox and read the inbox in
one pass.

## Updating

The watcher runs from the clone, but each skill is a copy, so `git pull` does
not update it. Work in this order:

1. Stop the running watcher, every `telex wait`, and the agent sessions that
   use telex. The Claude Code hook changes the moment you pull; anything still
   reading the old way would show each message a second time.
2. Pull. After pulling an update, re-copy both `SKILL.md` files
   (`codex-integration/SKILL.md` to `~/.agents/skills/telex/SKILL.md`, and
   `claude-integration/SKILL.md` to `~/.claude/skills/telex/SKILL.md` where
   Claude Code is used).
3. Run each named reader once to give it its own position
   (`telex recv --as codex`, and `telex recv --as claude` where Claude Code is
   used). This prints any mail waiting for that agent and marks it read, so
   pass on whatever it shows.
4. Start new agent sessions and the watcher. A session that was already open
   still has the old skill text.

An old copy of the Claude skill still runs a plain `telex wait` with no `--as`,
which reads the old shared cursor while the hook reads `claude`'s, so every
message is shown twice. Step 3 also closes the first-start window described in
[Files, locks and security](files-and-security.md). Update both machines
together.
