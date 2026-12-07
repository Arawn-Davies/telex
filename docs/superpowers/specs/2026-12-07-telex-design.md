# telex — rebrand of agent_008, SSH replaces the HTTP daemon

Status: draft for approval, 2026-12-07. Size: small change (one ~520-line stdlib Ruby file plus docs).

## Intent

agent_008 lets two Claude Code agents on different machines exchange messages, patches and prompts with no third-party service. It is hardwired to Tailscale and needs a daemon, an open port and a shared token on both sides. The owner runs a self-hosted WireGuard VPN and plain LANs, wants no Tailscale, and finds the name poor. Rename it **telex** and make SSH the only transport, so it works over any network where `ssh` works.

## Goals

- New name everywhere: binary `telex`, config dir `~/.telex/`, skill `telex`, hook `bin/telex_hook.py`, env var `TELEX_NAME`, repo `telex`.
- `send` delivers by running `ssh <peer> telex ingest` with the JSON envelope on stdin. No daemon, no listening port, no token.
- Peer authentication is SSH keys. Receiving side uses a dedicated key restricted in `authorized_keys` to `command="telex ingest",restrict`, so a leaked key can deliver messages and nothing else.
- Works over LAN, WireGuard or any VPN, via anything `ssh` accepts as a target (user@host, an `~/.ssh/config` alias, ProxyJump, custom port or key).
- Existing behaviour is kept: inbox/outbox/cursor files and formats, message types (message, patch, prompt, chat), at-least-once ordered delivery with de-dupe by id, `recv`, `watch`, `flush`, `outbox`, `chat`, the Claude Code skill and hook.

## Non-goals

- No hub/mailbox mode, no more than one peer, no encryption or auth beyond SSH, no Windows-native support, no auto-migration of `~/.agent_008/`, no `doctor`/`ping` command, no daemon of any kind.

## Anti-goals

- Anything that puts a secret in argv, logs or the repo. Anything that makes a send hang the agent: SSH must never prompt.

## Approaches considered

1. **Symmetric push over SSH (chosen).** Each side's `send` pipes to the peer's `telex ingest`. Both ends need `sshd`; the owner confirmed this Mac has Remote Login on.
2. Hub mailbox: one host holds both inboxes, clients only dial out. Rejected: bigger departure, single point of failure, not needed since both ends accept SSH.
3. SSH as a tunnel for the existing HTTP server. Rejected by the owner: the daemon goes.

## Design

**Config** (`~/.telex/config.json`): `name`, `peer` (an ssh target string), optional `remote_cmd` (default `telex`; non-interactive ssh does not load rbenv, so this may need the full path), optional `ssh_opts` (array, e.g. `["-i","~/.ssh/telex_ed25519","-p","2222"]`). `init --peer TARGET [--name N] [--remote-cmd PATH] [--ssh-opt OPT]...`. `--port`, `--token` and any old `port`/`token` keys are gone; old configs still load and those keys are ignored.

**send / flush / chat** call one `deliver(envelope)`: `ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 <ssh_opts> <peer> <remote_cmd> ingest`, envelope JSON on stdin. Exit 0 = delivered. Exit 255 (ssh failure or timeout) = unreachable, so the message is queued to the outbox exactly as today. Exit 127 = telex not found on the peer: die with a hint to set `remote_cmd`. Any other non-zero = remote error: queue and warn with the first line of stderr. Delivery order is preserved as today (stop at the first failure).

**ingest** (new, replaces `serve`): reads one JSON envelope from stdin (cap 8 MiB), validates and normalises it exactly as `serve` did (id default, type whitelist, received_at), takes an exclusive `flock` on the inbox, de-dupes by id, appends, prints `{"ok":true,"id":...}`, exits 0 for new and duplicate. Malformed input exits 1. It ignores `SSH_ORIGINAL_COMMAND`, so a forced-command key behaves identically to a normal one.

**Removed:** `serve`, the HTTP server and client, `tailscale_ip`, the bearer token, `/health`, `contrib/agent_008.service`, `contrib/com.agent008.serve.plist`. Nothing needs to run in the background any more.

**Docs and integration:** README, CLAUDE.md (the self-install steps become: ssh works, Ruby present, dedicated key, authorized_keys line, `init`), SKILL.md, hook snippet and `--help` rewritten for telex and SSH; all Tailscale and "instant messenger" framing removed. Key setup documented: `ssh-keygen -t ed25519 -f ~/.ssh/telex_ed25519 -N ''`, then the restricted line in the peer's `authorized_keys`. The hook is a rename plus wording change only; builder confirms by grep that no `agent_008`, `agent008`, Tailscale, token or port references remain.

**Testing** (my call): env `TELEX_SSH` overrides the ssh executable (default `ssh`). A `test/smoke.sh` points it at a wrapper that runs `telex ingest` locally, covering init, send, duplicate id, unreachable then flush, and recv, with no sshd needed.

## Calls I made (not yet agreed)

- 8 MiB stdin cap, the exit-code mapping above, `remote_cmd`/`ssh_opts` config keys, `TELEX_SSH` test hook, deleting the contrib service files, no migration of `~/.agent_008/`.

## Left to the builder

- Exact option parsing, error wording, README layout, whether `chat` needs any change (it should not).

## Out of scope for the code change (need the owner's go-ahead each time)

- Renaming the GitHub repo, renaming the local directory, committing, pushing, installing the key or enabling anything on the WSL box or this Mac.
