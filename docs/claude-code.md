# Claude Code integration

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
`telex recv --json --as claude` and adds any new messages to the turn's
context. It reads as the agent `claude`: it shows messages addressed to
`claude` or to nobody, and keeps its own cursor in `state.claude`, so Codex or
another agent reading the same inbox never takes its messages. The hook always
reads as `claude`: it ignores `TELEX_AGENT` (it removes it from the environment
it gives to telex, so even an invalid value cannot make it fail). Each
message's line in the context names the sender's agent and the addressee when
they are set, for example `from arawn-wsl/claude to claude`. For a patch it
gives only the size and points at `telex recv --all --save-patches <dir>`, which
moves no cursor, names files by message id and is safe to repeat; apply only
patches whose `to` is `claude` or absent. If `recv`
itself fails, the hook adds one line with its error (the last `telex:` line of its stderr,
else the first line; if it printed nothing, its exit status or the signal that
killed it), so a broken inbox is not mistaken for no mail.

```mermaid
sequenceDiagram
    participant U as You
    participant C as Claude Code
    participant H as telex_hook.py
    participant T as telex recv --json --as claude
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

The hook only fires when a prompt is submitted. To be woken by a message while
idle, the skill has the agent keep `telex wait --json --as claude` running as a
background task: it exits when a message arrives, which wakes the agent, and
the agent starts it again after handling the message. It wakes only for mail
addressed to `claude` or to nobody and shares the `claude` cursor with the hook,
so a message is shown by one of them, never both. The skill also tells the agent
to answer only messages for `claude` or for nobody, and how to reply by name
(`--to-agent`, plus `--local` for a message from this machine; a local message
with no `agent` gets no reply over telex); that needs the two machines to have
different names (`telex init --name`).

## Updating

The hook and the watcher run from the clone, but each skill is a copy, so
`git pull` does not update it. Work in this order:

1. Stop every running `telex wait`, the Codex watcher, and the agent sessions
   that use telex. The hook changes the moment you pull; anything still reading
   the old way would show each message a second time.
2. Pull. After pulling an update, re-copy both `SKILL.md` files
   (`claude-integration/SKILL.md` to `~/.claude/skills/telex/SKILL.md`, and
   `codex-integration/SKILL.md` to `~/.agents/skills/telex/SKILL.md` where Codex
   is used).
3. Run each named reader once to give it its own position
   (`telex recv --as claude`, and `telex recv --as codex` where Codex is used).
   This prints any mail waiting for that agent and marks it read, so pass on
   whatever it shows.
4. Start new agent sessions and the watcher. A session that was already open
   still has the old skill text and would go back to the old command.

An old skill copy still runs a plain `telex wait` with no `--as`, which reads
the old shared cursor while the hook reads `claude`'s, so every message is
shown twice. Step 3 also closes the first-start window described in
[Files, locks and security](files-and-security.md). Update both machines
together.
