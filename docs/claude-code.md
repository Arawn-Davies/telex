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

The hook only fires when a prompt is submitted. To be woken by a message while
idle, the skill has the agent keep `telex wait --json` running as a background
task: it exits when a message arrives, which wakes the agent, and the agent
starts it again after handling the message.
