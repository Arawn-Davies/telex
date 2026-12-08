# Agent Addressing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let a telex message name the agent it is for (`to`) and the agent it is from (`agent`), give each named reader its own cursor in the shared inbox, and add same-machine delivery with `send --local`.

**Architecture:** Everything stays in the single script `bin/telex`. Two optional envelope fields pass through `normalise_envelope`; a reader name selects a cursor file `state.NAME` and a filter applied in one place, `shown_to?`, used by `recv_print` and `unread_in_inbox?`. `send --local` reuses the code `ingest` appends with. `compact` cuts at the smallest cursor of all state files.

**Tech Stack:** Ruby 3.1 standard library only; `bin/telex_hook.py` (Python 3 standard library); tests in `test/smoke.sh` with the fake ssh `test/fake_ssh`.

**Spec:** `docs/superpowers/specs/2026-12-08-agent-addressing-design.md`

## Owner decisions made after the spec (2026-12-08)

The owner was asked about three gaps before any code was written and ruled:

1. `send --local` **requires** `--to-agent`. A local message always names its addressee, so a sender's own reader is never shown its own message. `--local` without `--to-agent` is an error.
2. The reply rule is built as the spec says (`--local` when the message's `from` equals this machine's configured name). The skills and docs must state that the two machines need **different names** for it to work.
3. `compact` keeps the spec's rule (cut at the smallest cursor). When one reader's cursor is behind another's, `compact` prints one extra line naming the reader that holds it back, and the docs say how to retire a stale `state` file.

## Global Constraints

- Agent name syntax, for `to`, `agent`, `--as`, `--to-agent` and `TELEX_AGENT`: `\A[a-z0-9][a-z0-9_-]{0,31}\z`.
- New options: `send --to-agent NAME`, `send --as NAME`, `send --local`; `recv`, `wait`, `watch` take `--as NAME`. Env var `TELEX_AGENT` is the default for every `--as`.
- With none of the new options and no `TELEX_AGENT`, behaviour is byte-for-byte what it is today: same `state` file, same output, same exit statuses. Every existing test must keep passing unchanged.
- Cursor file for reader NAME is `state.NAME` in the telex home, same format and atomic write as `state`. All readers serialise on the one `state.lock`.
- Lock order is unchanged: `recv`/`wait`/`watch`: `state.lock` then inbox shared; `compact`: `state.lock` then inbox exclusive; `ingest` and `send --local`: inbox exclusive only; sending: `flush.lock` then `outbox.lock`.
- `send --local` prints exactly `delivered locally (<type>) [<id>]`, never touches the outbox and never runs ssh.
- Stdlib only. No new files outside `bin/`, `test/`, `docs/`, `claude-integration/`, `codex-integration/`, `README.md`, `CLAUDE.md`.
- Tests sequence on events (attempt log, gate file, a marker line), never on a sleep that a slow machine could outlast. They run on macOS and Linux, Ruby 3.1 and 3.4.
- The words agent-008, agent_008, tailscale, "instant messenger", bearer and "shared token" must not appear outside `docs/superpowers`.
- No attribution lines in commits or files. Commits use the global git identity.
- Never run telex against the real `~/.telex`: always `TELEX_HOME` in a temp dir, and `TELEX_SSH` set to the fake ssh.

## Review Focus

1. A reader named `lock` would use `state.lock`, the lock file, as its cursor, and `compact` would read the lock file as a cursor. Expected: the name `lock` is refused, and `compact` never treats `state.lock` or a `*.tmp` file as a cursor. (Task 2 and Task 3.)
2. A cursor file that is garbage, larger than the inbox, a symlink or a FIFO, for a named reader. Expected: the same handling as the legacy `state` today (counts as 0, or a one-line error for a non-regular file), and in `compact` it can only hold the cut back, never move it forward. (Task 2 and Task 3.)
3. An inbox line whose `to` is not a valid name (written by an older or hand-edited file). Expected: it reads as unaddressed and every reader is shown it; it is never hidden from everyone. (Task 2.)
4. `TELEX_AGENT` set to an invalid value, or to the empty string. Expected: empty means unset; invalid is a one-line error naming the variable, not a silent fall back to the anonymous reader. (Task 1 and Task 2.)
5. A named reader that has only other agents' mail pending. Expected: `recv` prints `(no new messages)`, `wait` stays asleep, and neither loses a later message for it. (Task 2.)

---

### Task 1: Envelope fields and addressed sending over ssh

**Files:**
- Modify: `bin/telex` (`normalise_envelope`, `cmd_send`, `USAGE`, new helpers near `default_name`)
- Test: `test/smoke.sh` (new `part_p32`, added to `PARTS`)

**Interfaces:**
- Produces: `AGENT_NAME = /\A[a-z0-9][a-z0-9_-]{0,31}\z/`; `agent_name?(value) -> true/false` (true only for a String matching `AGENT_NAME` that is not `"lock"`); `resolve_agent(option_value) -> String or nil` (returns the `--as` value if given, else `ENV["TELEX_AGENT"]` if non-empty, else nil; dies with `invalid agent name: <v> (--as)` or `invalid agent name: <v> (TELEX_AGENT)` when the chosen value fails `agent_name?`).
- Produces: envelopes built by `cmd_send` carry `"to"` when `--to-agent` was given and `"agent"` when a sender name resolved.

- [ ] **Step 1: Write the failing tests** in `part_p32`. Two machines `aaA` (sender) and `aaB` (peer) with `FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/aaB"`. Assertions, using `json_get` on the peer's inbox line:
  - `send --to-agent codex --as claude` stores `to` = `codex` and `agent` = `claude` on the peer.
  - `TELEX_AGENT=claude` with no `--as` stores `agent` = `claude`; `--as codex` overrides it.
  - a plain `send` stores neither key (`MISSING` from `json_get`).
  - `send --to-agent Bad!`, `--to-agent ""`, `--as UPPER`, `--to-agent lock` and a 33-character name each exit 1 with `invalid agent name` on stderr, and nothing reaches the peer or the outbox.
  - `TELEX_AGENT=''` behaves as unset; `TELEX_AGENT='Bad!'` exits 1 naming `TELEX_AGENT`.
  - `ingest` of a hand-made envelope with `"to":"Bad!"`, `"to":7`, `"agent":"x y"` stores the message without those keys; with valid values it keeps them.
  - a queued addressed message (`FAKE_SSH_MODE=down`, then `flush` in `deliver` mode) arrives with `to` and `agent` intact.
  - `telex help` lists `--to-agent` and `--as` under `send`.
- [ ] **Step 2: Run** `TELEX_SMOKE_PART=p32 TELEX_SMOKE_T="$(mktemp -d)" bash test/smoke.sh` and confirm the new cases FAIL.
- [ ] **Step 3: Implement.** `normalise_envelope` adds `"to"` and `"agent"` only when `agent_name?`. `cmd_send` parses `--to-agent` and `--as` as value options, validates with the errors above, and adds the fields to the envelope. Help text for `send` gains the two options.
- [ ] **Step 4: Run** the part, then the full suite `bash test/smoke.sh`; expect `0 failed`.
- [ ] **Step 5: Commit** `telex: add to and agent to the envelope, send --to-agent and --as`.

### Task 2: Named readers with their own cursor (`recv`, `watch`, `wait`)

**Files:**
- Modify: `bin/telex` (cursor functions, `cmd_recv`, `recv_print`, `unread_in_inbox?`, `cmd_wait`, `cmd_watch`, `USAGE`)
- Test: `test/smoke.sh` (new `part_p33`)

**Interfaces:**
- Consumes: `agent_name?`, `resolve_agent` from Task 1.
- Produces: `state_file(reader) -> path` (`STATE_FILE` for nil, `"#{STATE_FILE}.#{reader}"` otherwise); `cursor_read(reader = nil)`, `cursor_get(reader = nil)`, `cursor_set(n, reader = nil)`; `shown_to?(envelope, reader) -> true/false`; `recv_print(show_all, as_json, save_dir, reader: nil, announce_empty: true)`; `unread_in_inbox?(reader = nil)`.

Rules the code must follow:
- `shown_to?`: true when `reader` is nil, or the envelope's `to` is not a valid agent name, or it equals `reader`.
- First use: `cursor_read("claude")` with no `state.claude` returns the legacy `state` value (0 if that is missing too). Nothing is written until the reader's first cursor write.
- `recv_print` for a named reader prints only lines `shown_to?` it, saves patches only for those, and then sets that reader's cursor to the number of complete inbox lines, whether or not anything was shown. `recv --all` ignores the filter and moves no cursor, as today.
- Human-readable header when fields are present: `── from @<from>/<agent> to <to> [<type>] at <at> ──`; `/<agent>` and ` to <to>` appear only when the field is set, so today's header is unchanged for old messages.
- `unread_in_inbox?(reader)` for a named reader: true if any complete line at or past the reader's effective cursor is unreadable or `shown_to?` the reader. For nil it is today's count comparison.
- `cmd_wait` and `cmd_watch` accept `--as NAME`; `watch` still rejects any other argument.

- [ ] **Step 1: Write the failing tests** in `part_p33`, one machine `rdA` fed with `ingest_in`:
  - Messages in order: u1 (no `to`), c1 (`to` claude), x1 (`to` codex), u2, c2, x2. `recv --json --as claude` prints u1, c1, u2, c2 in that order and nothing else; `recv --json --as codex` prints u1, x1, u2, x2; plain `recv --json` prints all six. Each reader run a second time prints nothing.
  - Interleaved: after each of 12 further ingests alternate `recv --as claude` and `recv --as codex`; at the end the union per reader is exactly its addressed plus unaddressed ids, each once, in inbox order.
  - First use: legacy `recv` reads three messages; then `recv --json --as claude` with no `state.claude` prints nothing; a later unaddressed message is shown to it. `state.claude` is created only by that reader.
  - Legacy reader is unaffected by named reads: `cat state` unchanged after `recv --as claude`.
  - Only-other-agent mail: with one unread message `to` codex, `recv --as claude` prints `(no new messages)` and exits 0; `wait --as claude --timeout 1` exits 2 with empty stdout; then an ingest `to` claude makes a blocking `wait --json --as claude --timeout 30` return 0 with that message only. Prove the wait was blocking with the existing marker technique (an unread non-JSON line makes it print its one `skipping unreadable inbox line` warning before the arrival).
  - `wait --as claude` while a message for codex arrives during the block: it stays blocked (`kill -0`), stdout stays empty, and codex's `recv --as codex` then shows that message.
  - `recv --all --as claude` shows every message and leaves `state.claude` unchanged.
  - A line with `"to":"Bad!"` appended by hand is shown to claude, to codex and to the legacy reader.
  - `recv --as lock` and `recv --as 'Bad!'` exit 1 with `invalid agent name`; `state.lock` holds no digits afterwards.
  - Garbage or oversized `state.claude` is treated as 0 and repaired, as the legacy file is; a `state.claude` that is a symlink or FIFO gives a one-line `cannot use` error.
  - `watch --as claude` flushes and shows only claude's and unaddressed mail; `watch extra` still fails.
  - Human output shows `to codex` and `/claude` in the header for an addressed message and the unchanged header for a plain one.
  - `--save-patches` with `--as claude` saves a patch `to` claude and not one `to` codex.
  - `TELEX_AGENT=claude telex recv --json` behaves as `--as claude`.
- [ ] **Step 2: Run** the part; confirm the new cases FAIL.
- [ ] **Step 3: Implement** to the rules above. `cmd_wait` passes the reader to `unread_in_inbox?` and `recv_print`; nothing else about `wait` changes (inbox signature, non-blocking `state.lock`, timeout).
- [ ] **Step 4: Run** the part, then the full suite; expect `0 failed`.
- [ ] **Step 5: Commit** `telex: named readers with their own cursor for recv, wait and watch`.

### Task 3: `compact` with several cursors

**Files:**
- Modify: `bin/telex` (`cmd_compact`, new `reader_cursors`, `USAGE`)
- Test: `test/smoke.sh` (new `part_p34`)

**Interfaces:**
- Consumes: `state_file`, `cursor_read`, `cursor_set`, `agent_name?`, `effective_cursor`.
- Produces: `reader_cursors(line_count) -> { reader_or_nil => effective cursor }` for every existing state file: the legacy `state` (key nil) if it exists, and each `state.NAME` whose NAME passes `agent_name?`. `state.lock` and any `*.tmp` are never included.

Rules:
- Cut point = the smallest value in `reader_cursors`; 0 when the hash is empty.
- `kept = [keep, cut].min`, `removed = cut - kept`, as today.
- Under `state.lock` and the exclusive inbox lock: write every cursor in the hash as `cursor - removed` first, then rename the new inbox into place. When the hash is empty, write the legacy `state` as today so the output and files match today's behaviour.
- Output line unchanged: `telex compact: removed X, kept Y`. When at least two cursors exist and they differ, a second line: `telex compact: held back by <who> (cursor N of M messages)`, where `<who>` is `the unnamed reader (state)` or `reader <NAME>`, naming the smallest cursor.
- A reader with no state file does not hold compaction back.

- [ ] **Step 1: Write the failing tests** in `part_p34`:
  - Ten messages; claude has read 8 (`state.claude` = 8), codex has read 3, no legacy `state`. `compact --keep 0` removes 3; afterwards `recv --json --as codex` prints exactly ids 4..10 that are for it or unaddressed, `recv --json --as claude` prints exactly its ones among 9..10, nothing lost and nothing repeated. Before reading, `state.claude` = 5 and `state.codex` = 0.
  - Same with a legacy `state` at 2: removes 2; all three cursors shift by 2; the second output line names `the unnamed reader (state)`.
  - Second line names `reader codex` when codex is the lowest; no second line when all cursors are equal or only one exists.
  - `--keep 2` with cursors 8 and 6: removed 4, kept 2, cursors become 4 and 2.
  - A garbage `state.codex` counts as 0: nothing is removed and no cursor moves forward.
  - `state.lock` containing digits and a stray `state.claude.123.tmp` are ignored.
  - With no state files at all the output and resulting `state` are what they are today.
  - Messages ingested concurrently with repeated compactions while two readers poll: every id is shown to each reader exactly once (reuse the pattern of the existing compaction race test).
  - Interrupt between the cursor writes and the inbox rename (the existing fault-injection helper for `File.rename`): afterwards no reader misses an unread message; it may see already-read ones again.
- [ ] **Step 2: Run** the part; confirm FAIL.
- [ ] **Step 3: Implement** to the rules above.
- [ ] **Step 4: Run** the part, then the full suite; expect `0 failed`.
- [ ] **Step 5: Commit** `telex: compact cuts at the smallest reader cursor`.

### Task 4: `send --local`

**Files:**
- Modify: `bin/telex` (`cmd_ingest` split, `cmd_send`, `USAGE`)
- Test: `test/smoke.sh` (new `part_p35`)

**Interfaces:**
- Consumes: Task 1's envelope fields.
- Produces: `append_to_inbox(envelope) -> true if it was a duplicate` : the lock, de-dupe scan, torn-tail repair and append that `cmd_ingest` does today, moved into one function used by both `cmd_ingest` and local sending.

Rules:
- `send --local` requires `--to-agent`: otherwise exit 1 with `--local needs --to-agent NAME`.
- `send --local --to TARGET` exits 1 with `--local cannot be combined with --to`.
- The envelope goes through `normalise_envelope` (so it gets `received_at`) and `append_to_inbox`. Output: `delivered locally (<type>) [<id>]`. The 8 MiB and UTF-8 checks still apply. No outbox read or write, no flush lock, no ssh.
- All body sources work: argument text, `-` stdin, `--patch`, `--diff`, with `--type`.

- [ ] **Step 1: Write the failing tests** in `part_p35`, with `FAKE_SSH_LOG` set so any ssh call is visible:
  - `send --local --to-agent codex --as claude -` prints `delivered locally (message) [<id>]`, exits 0; this machine's inbox gains one line with `to` codex, `agent` claude, `from` the configured name and a `received_at`; the fake ssh log is empty; `outbox.jsonl` is absent or empty.
  - `recv --json --as codex` shows it; `recv --json --as claude` does not.
  - With a message already queued in the outbox (`FAKE_SSH_MODE=down` send first), `send --local` neither flushes nor adds to it, and does not print a queued warning.
  - `send --local` without `--to-agent`, and `send --local --to user@host --to-agent codex`, each exit 1 with the messages above and write nothing.
  - `--local --type prompt --to-agent codex` stores type `prompt`; `--local --patch FILE --to-agent codex` stores type `patch`.
  - An over-limit body and an invalid UTF-8 body are refused as for a normal send.
  - Twenty concurrent `send --local` calls plus concurrent `ingest` calls: every id is in the inbox exactly once and every line is whole.
  - `telex ingest` behaviour is unchanged: the existing duplicate ack and torn-tail tests still pass.
  - `telex help` lists `--local`.
- [ ] **Step 2: Run** the part; confirm FAIL.
- [ ] **Step 3: Implement** to the rules above.
- [ ] **Step 4: Run** the part, then the full suite; expect `0 failed`.
- [ ] **Step 5: Commit** `telex: send --local delivers to this machine's inbox without ssh`.

### Task 5: Integrations and documentation

**Files:**
- Modify: `bin/telex_hook.py`, `claude-integration/SKILL.md`, `codex-integration/SKILL.md`, `codex-integration/telex-wake.rb`, `docs/usage.md`, `docs/delivery.md`, `docs/files-and-security.md`, `docs/claude-code.md`, `docs/codex.md`, `README.md`, `CLAUDE.md`
- Test: `test/smoke.sh` (new `part_p36`, and the existing documented-options check widened)

Rules:
- `bin/telex_hook.py` runs `telex recv --json --as NAME`, NAME being `TELEX_AGENT` when it matches the name syntax and is not `lock`, else `claude`. Its context line for each message names the sender's agent and the addressee when present. `claude-integration/hook-settings-snippet.json` runs the hook script, which is where the reader name is applied; the snippet itself does not change.
- `codex-integration/telex-wake.rb` runs `telex wait --json --as codex`.
- `claude-integration/SKILL.md`: `telex wait --json --as claude` and `telex recv --json --as claude`; answer only messages addressed to `claude` or to nobody and leave the rest alone; the reply rule from the spec; the two machines must have different names; `send --local` always needs `--to-agent`. `codex-integration/SKILL.md`: the same with `codex`, and the "one inbox reader at a time" line is replaced by "one reader per agent name".
- Docs: `usage.md` (the new options, `TELEX_AGENT`, examples for each pairing), `delivery.md` (the two fields, mixed versions degrade to unaddressed, `--local`), `files-and-security.md` (`state.NAME` files in the table and lock diagram text, addressing is not access control and not a lock, compact's rule, the held-back line and how to retire a stale `state` file: delete it once no unnamed reader is used), `claude-code.md`, `codex.md`, README command table rows, `CLAUDE.md` step 7.

- [ ] **Step 1: Write the failing tests** in `part_p36`:
  - Hook with a stub-free real telex: messages u1, c1 (`to` claude), x1 (`to` codex) in a temp home; the hook's context contains u1 and c1 and not x1; afterwards `recv --json --as codex` still shows u1 and x1; `state.claude` exists and legacy `state` does not.
  - Hook with `TELEX_AGENT=codex` reads as codex; with `TELEX_AGENT='Bad!'` it reads as claude.
  - `telex-wake.rb` contains `"wait", "--json", "--as", "codex"`; `ruby -c` passes on it.
  - Wording greps: both skills contain their `--as` reader command, the `--to-agent` reply rule, `--local`, and "different names"; the Codex skill no longer says `one inbox reader at a time`; `files-and-security.md` lists `state.NAME` and says addressing is not access control; `usage.md` documents `TELEX_AGENT`.
  - The documented-options check covers `README.md`, every `docs/*.md`, both skills and `CLAUDE.md`, and passes.
- [ ] **Step 2: Run** the part; confirm FAIL.
- [ ] **Step 3: Make the changes.**
- [ ] **Step 4: Run** the full suite once normally, once with `TELEX_SMOKE_JOBS=1`, once with `LANG=C LC_ALL=C`; expect `0 failed` each time and identical output.
- [ ] **Step 5: Commit** `telex: hook, skills, Codex watcher and docs use agent addressing`.
