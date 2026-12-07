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
  (`message not sent`, unless it had already been delivered).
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

