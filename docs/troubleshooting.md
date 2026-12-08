# Troubleshooting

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
  (`message not sent`).
  Run `telex flush` after fixing it.
- **Forced command fails but your own ssh login works**: the forced command
  has no rbenv `PATH`. Use the `PATH=$HOME/.rbenv/shims:$PATH` prefix shown
  in [Setup](setup.md#key-setup-once-per-direction).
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
- **Claude Code never shows incoming messages, though `telex recv` does**: the
  hook runs but cannot find telex, and then stays silent by design. It looks
  for `telex` on the `PATH` Claude Code was started with, then for
  `~/telex/bin/telex`. If the clone lives elsewhere and Claude Code was
  started from a shell without it on `PATH`, link it:
  `ln -s /path/to/clone ~/telex`. Check with
  `echo '{}' | python3 ~/telex/bin/telex_hook.py` after sending yourself a
  message.
- **A message shows in `telex recv --all` but not to an agent**: it is
  addressed (`to`) to a different agent, or the agent's reader has already shown
  it. A reader started with `--as NAME` sees only mail for `NAME` or for nobody
  and keeps its own cursor; the unnamed `recv` shows everything under another
  cursor. Check the `to` field in `telex recv --all --json`.
- **Every message shows twice after updating**: the hook and the watcher run
  from the clone, but each skill is a copy, and a session that was open during
  the update still has the old skill text. Stop every `telex wait`, the Codex
  watcher and the agent sessions. Re-copy both `SKILL.md` files, run
  `telex recv --as claude` (and `telex recv --as codex` where Codex is used)
  once and pass on any mail it prints, then start new sessions and the watcher.
  An old skill copy still runs a plain `telex wait` with no `--as`, which reads
  the old shared cursor while the hook reads `claude`'s. See
  [Claude Code](claude-code.md#updating).
- **`invalid agent name: ... (TELEX_AGENT)`**: the environment variable
  `TELEX_AGENT` holds something that is not a valid agent name, so `telex send`,
  `recv`, `wait` and `watch` exit 1 with that message. Fix or unset it; an empty
  value is the same as unset. The Claude Code hook is not affected: it removes
  `TELEX_AGENT` before it runs telex.
- **A reply to the peer's message appeared in your own inbox**: you added
  `--local` to a reply to a message from the peer. `--local` is for a message
  from this machine only, which the agent tells apart by `from` equalling this
  machine's configured name; if both machines have the same name, give them
  different ones with `telex init --name`.
- **Works from your terminal, but the peer gets `remote command not found`**:
  ssh runs a non-interactive shell, which does not read `~/.bashrc` or
  `~/.zshrc`. See the note under Install in [Setup](setup.md).
- **`telex wait` exits at once with status 1**: it prints the reason on
  stderr (not initialised, a lock or state file it cannot use, or nothing
  reading its output). An agent should report that line and not start `wait`
  again. Status 2 only means `--timeout` passed with nothing new.
