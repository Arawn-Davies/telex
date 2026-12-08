# telex agent addressing: send to a specific agent, same machine or over ssh

Status: draft for approval, 2026-12-08. Size: small-to-medium change to `bin/telex` (one file, about 1,550 lines), the hook, two skills, the Codex watcher and the docs.

## Intent

telex delivers messages between two machines over ssh. Each machine can now run more than one agent at once (today Claude Code and Codex on the owner's Mac, Claude Code on WSL). The owner wants to say who a message is for: Claude to Codex on the same machine, Claude to Claude over ssh, Codex to Claude, and so on. Other agents may read a message; only the addressed one should answer. Today that is impossible, for two reasons:

- A telex home has one `inbox.jsonl` and one read cursor (`state`). Two readers on the same inbox (the Claude hook or `wait`, and the Codex wake watcher) share that cursor, so whichever reads first marks the message read for both and the other never sees it. docs already say "use one inbox reader at a time".
- The message format (`id`, `from`, `at`, `received_at`, `type`, `body`) has no addressee, and `ingest` drops any other field.

## Goals

- An optional **`to`** (the addressee's agent kind, such as `claude` or `codex`) and an optional **`agent`** (the sender's agent kind) on every message.
- **Per-reader cursors** in one shared inbox: a named reader keeps its own position and sees only messages addressed to it or to nobody. `wait` wakes only for messages the reader would be shown, so an idle agent is not woken by mail for another.
- **`telex send --to-agent NAME`** addresses a message; it goes over ssh to the configured peer exactly as today.
- **`telex send --local`** delivers to this machine's own inbox with no ssh and no outbox, for agent-to-agent messages on the same machine.
- Existing behaviour is unchanged when none of the new options are used: an unnamed reader sees everything and uses the existing `state` file, old messages without the new fields read as unaddressed, and the ssh transport, ordering, de-dupe and outbox are untouched.

## Non-goals

- Not access control. `to` and `--as` are self-declared and every agent running as the same user can read the inbox file. Addressing says who should answer, not who may read. `recv --all` still shows everything.
- No `--reply-to` helper, no wildcard or `machine/agent` addresses (the machine is whichever ssh peer you send to), no multiple peers, no per-agent outbox, no change to the ssh transport, `chat`, or the envelope size limit.
- No automatic agent discovery or validation of agent names beyond their syntax.

## Anti-goals

- Anything that makes an agent miss a message it should answer, or answer one meant for another, because two readers share a cursor.
- Anything that breaks an installation that never uses the new options.

## Approaches considered

1. **One inbox, `to` field, per-reader cursors (chosen).** Smallest change; keeps one file and one set of locks; backward compatible.
2. Separate `TELEX_HOME` per agent, each with its own peer and `remote_cmd`. Works with no code change but multiplies configs, still cannot say "answer this one only", and same-machine delivery has to go over ssh to localhost. Rejected.
3. Per-agent inbox files chosen at ingest time. Needs ingest to know every agent in advance and complicates compact and de-dupe. Rejected.

## Design

**Envelope.** Two new optional string fields, `to` and `agent`. Syntax for both: `\A[a-z0-9][a-z0-9_-]{0,31}\z`. `normalise_envelope` keeps them when valid and drops them otherwise (an invalid `to` makes the message unaddressed, not rejected). A peer on an older telex silently drops them, so a mixed-version pair degrades to unaddressed delivery; both machines should be updated together.

**Identity.** A reader or sender names its agent kind with `--as NAME` or the env var `TELEX_AGENT`. With neither, it is the legacy anonymous reader: no filter, existing `state` file, no `agent` on messages it sends.

**Send.** New options on `telex send`: `--to-agent NAME` (sets `to`), `--as NAME` (sets `agent`, default `TELEX_AGENT`), `--local` (deliver here). `--local` appends the envelope to this machine's inbox by the same code path `ingest` uses (the same lock and de-dupe), prints `delivered locally (<type>) [<id>]`, never touches the outbox and never runs ssh. `--local` together with `--to TARGET` is an error. Without `--local`, `send` goes to the configured peer as today.

**Read.** `recv`, `wait`, `watch` and the Claude hook take `--as NAME` (default `TELEX_AGENT`). A named reader is shown a message when its `to` is absent or equals NAME. Reading advances only that reader's cursor, kept in `state.NAME` (same format, same atomic write). On a named reader's first use, with no `state.NAME`, the cursor starts at the current value of the legacy `state`, so history already read is not replayed. `recv --all` ignores the filter, shows everything and moves no cursor. The single `state.lock` still serialises all readers.

**Wait.** `unread_in_inbox?` becomes reader-aware: it is true only if some line at or past this reader's cursor is addressed to it or to nobody. A message for another agent leaves `wait` asleep. When `wait` does print, the cursor moves to the end of the inbox, so skipped lines are not reconsidered.

**Compact.** The cut point becomes the smallest cursor across every existing state file (`state` and `state.*`). Cursors are written first (each reduced by the number of lines removed) and the inbox replaced after, preserving the existing "cursor too small is safe" ordering. A reader with no state file does not hold compaction back.

**Integrations.** `bin/telex_hook.py` and `claude-integration/hook-settings-snippet.json` call `recv --json --as claude`. `claude-integration/SKILL.md` runs `telex wait --json --as claude` and tells the agent to answer only messages addressed to `claude` or to nobody and to leave others alone. `codex-integration/SKILL.md` and `codex-integration/telex-wake.rb` do the same with `codex`. Both skills show the reply rule: reply with `--to-agent` set to the incoming message's `agent`, adding `--local` when the message came from this machine (its `from` equals your own configured name) and omitting it when it came from the peer.

**Docs.** `usage.md`, `delivery.md`, `files-and-security.md` (state files, the not-a-lock statement), `claude-code.md`, `codex.md`, the README and `CLAUDE.md` describe the new options. The help text lists them.

**Tests** (in `test/smoke.sh`, using the existing fake ssh): addressed and unaddressed delivery over fake ssh and `--local`; two readers, `claude` and `codex`, on one inbox each see only theirs plus unaddressed, in order, without losing or duplicating any; the legacy reader still sees everything; `wait --as claude` does not return for a codex-only message and does for a later one; first use of a named reader starts at the legacy cursor; `compact` with two cursors keeps every unread line for both and shifts both cursors; invalid `to`/`agent` values are dropped; `--local` with `--to` is rejected; `--local` never creates an outbox entry or runs ssh; the docs-options check covers the new flags.

## Calls I made (not yet agreed)

- Flag names `--to-agent`, `--as`, `--local` and env `TELEX_AGENT`; the name syntax above; the first-use cursor rule; `recv --all` ignoring the filter; compact cutting at the smallest cursor; both skills carrying the reply rule in prose instead of a `--reply-to` command.

## Left to the builder

- Exact option parsing and error wording, how `recv_print` and `unread_in_inbox?` share the address filter, and the doc layout.

## Out of scope (need the owner's go-ahead each time)

- Installing or changing the skills and hook on any machine, anything on the WSL box, pushing, opening the pull request, merging.
