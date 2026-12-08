# CLAUDE.md - telex self-install

If you (an AI coding agent) have been pointed at this repo and asked to
"set up telex" or "install this," work through the steps below in order.
Each has a verification check; don't move to the next step until the
current one passes. `README.md` and `docs/` are the full human-readable documentation;
this file is the condensed, do-it-now version.

Rules that apply to every step:

- Never edit the peer machine or any machine other than this one. Where the
  peer needs a change, show the owner the exact text and let them apply it.
- Generating a key and editing any `authorized_keys` file need the owner's
  explicit go-ahead first. Ask, then wait.
- Never print, copy or paste a private key. The `.pub` file is the only
  key material that is ever shown or shared.
- Don't install system packages unless the owner says so for that package.
- Ask the owner rather than guess wherever a step says to.

## 1. Check that ssh works

Check: `command -v ssh`. Then **ask the owner for the peer's ssh target**
(`user@host` or an `~/.ssh/config` alias). You cannot discover it yourself.

telex runs ssh non-interactively, so authentication must be by key. Once the
owner has confirmed the key setup in step 4, the check is that
`ssh -o BatchMode=yes -o ConnectTimeout=5 <peer> true </dev/null` does
not prompt. Until then, a failure here is expected.

The peer's host key must already be in `known_hosts`: under BatchMode an
unknown host key makes ssh exit 255 and messages just queue. If it is not,
ask the owner to connect once interactively and verify the fingerprint
themselves. Never suggest `StrictHostKeyChecking=no` or `accept-new`.

## 2. Check Ruby 3.1+ on the host

Check: `ruby -v` shows 3.1 or newer from a real interactive shell. If it
doesn't, tell the owner and let them choose how to install one (rbenv is
the usual way; see `docs/setup.md`). rbenv only takes effect in a new
interactive shell, so when testing in this session prepend
`~/.rbenv/shims` to `PATH` rather than relying on shell rc files.

## 3. This repo and PATH

If you're not already in a clone, clone it:
`git clone https://github.com/Arawn-Davies/telex.git ~/telex`.

Verify `~/telex/bin/telex` and `~/telex/bin/telex_hook.py` are executable
(`git ls-files -s bin`, modes 100755). With the owner's agreement, add
`~/telex/bin` to `PATH` in their shell rc file if it isn't already.

Verify: `telex help` prints the usage text.

## 4. Make the dedicated key and show the owner the authorized_keys line

**Ask for the owner's go-ahead before generating the key.** If they agree,
and `~/.ssh/telex_ed25519` does not already exist:

```
ssh-keygen -t ed25519 -f ~/.ssh/telex_ed25519 -N ''
```

Never overwrite an existing key. Then show the owner the line that must be
added to `~/.ssh/authorized_keys` **on the peer machine**, with this key's
public half filled in from `~/.ssh/telex_ed25519.pub` and the peer's real
path to telex:

```
command="<abs path to telex> ingest",restrict ssh-ed25519 <pubkey> telex
```

Explain what it does: that key can deliver messages and nothing else (no
shell, no forwarding, no pty), and telex ignores whatever command the
client asked for. If the peer's Ruby comes from rbenv, a forced command runs
without rbenv on its `PATH`, so the line may need the prefix
`command="PATH=$HOME/.rbenv/shims:$PATH <abs path to telex> ingest",restrict ...`.

You do not edit the peer's `authorized_keys` or touch the peer in any way;
the owner (or the peer's owner) installs the line. If the same needs to
happen in the other direction, that is the peer's owner's step on this
machine, and editing this machine's `authorized_keys` also needs this
owner's explicit go-ahead.

Verify, once the owner says the line is installed (stdin is closed and
the connection bounded so this cannot hang):

```
ssh -o BatchMode=yes -o ConnectTimeout=5 -o IdentitiesOnly=yes -i ~/.ssh/telex_ed25519 <peer> </dev/null
```

The forced command runs `telex ingest` with empty input, so a non-zero exit
with an error from telex (it rejects empty input) means the key and command
are in place. `Permission denied` means the line is not installed or not
matching; a login prompt or shell output means the forced command is
missing. Step 6 is the real end-to-end check.

## 5. Configure telex

Ask the owner what name they want to go by, then:

```
telex init --peer <peer> --name <name> --ssh-opt -i --ssh-opt ~/.ssh/telex_ed25519
```

Add `--remote-cmd /full/path/to/telex` only if the peer can't find `telex`
on ssh's non-interactive `PATH` and no forced command is in use.

Verify: `cat ~/.telex/config.json` shows the right `peer`, `name`,
`remote_cmd` and `ssh_opts`. The file holds no secrets.

## 6. Send a test message

```
telex send "telex install check"
```

Verify: it prints `sent (message) to <peer> ...`. On the peer, `telex recv`
should show it. If it prints a `delivery to <peer> ... queued` warning instead,
ssh could not deliver (exit 255 or timeout): recheck steps 1 and 4. If it
aborts with "remote command not found", the cause is not ssh but the path of
`telex` on the peer; the error also ends with `message queued [id]`, so the
message is queued here too (or with `your message was delivered [id]` if it
had already gone out: it is not queued again). Re-run `telex init` with the same `--peer`, `--name` and
`--ssh-opt` options as before plus `--remote-cmd /full/path/to/telex` (`init`
rewrites the whole config, so omitting them drops the `-i` key and resets
`name`), or set `remote_cmd` in `~/.telex/config.json`. With a forced-command
key the peer ignores the requested command, so fix the `PATH` prefix in the
`authorized_keys` line instead. Run `telex flush` after
fixing it to send anything queued.

## 7. Install the integration for this agent

### Claude Code (skill and hook)

These make Claude Code itself use telex, not just the human on the CLI.
Ask the owner before touching `~/.claude`.

**Skill:**
```
mkdir -p ~/.claude/skills/telex
cp ~/telex/claude-integration/SKILL.md ~/.claude/skills/telex/SKILL.md
```

The skill and the hook make Claude Code read the inbox as the agent `claude`
(`telex recv --json --as claude`, `telex wait --json --as claude`), so it sees
only mail addressed to `claude` or to nobody, with its own read position. The
hook always reads as `claude` and ignores `TELEX_AGENT`. For replies by name to
work, the two machines must have different `telex init --name` values: check
this with the owner.

**Upgrading an existing install:** the hook and the Codex watcher run from the
clone, but each skill is a copy, so `git pull` does not update it. Work in this
order:

1. Stop every running `telex wait`, the Codex watcher, and the agent sessions
   that use telex. The hook changes the moment you pull; anything still reading
   the old way would show each message a second time.
2. Pull. After pulling an update, re-copy both `SKILL.md` files.
3. Run each named reader once to give it its own position
   (`telex recv --as claude`, and `telex recv --as codex` where Codex is used).
   This prints any mail waiting for that agent and marks it read, so pass on
   whatever it shows.
4. Start new agent sessions and the watcher. A session that was already open
   still has the old skill text and would go back to the old command.

An old skill copy still runs a plain `telex wait` with no `--as`, which reads
the old shared cursor while the hook reads `claude`'s, so every message is
shown twice; step 3 also closes the first-start window listed under the known
limits in `docs/files-and-security.md`. Update both machines together.

**Hook:** merge `claude-integration/hook-settings-snippet.json`'s `hooks`
key into `~/.claude/settings.json`. **Read the existing file first and
merge; never overwrite it.** If it already has a `hooks.UserPromptSubmit`
array, append this hook's object to that array instead of replacing it. If
`~/.claude/settings.json` doesn't exist yet, the snippet can be copied as
is.

Verify: `echo '{}' | python3 ~/telex/bin/telex_hook.py` prints nothing when
there are no new messages, without erroring. (Once it has run, `~/.telex/state.claude`
exists: that is the reader's own cursor.)

### Set up telex for Codex

Ask the owner before writing to their user skill directory. From the telex
checkout, install the skill.

```sh
mkdir -p ~/.agents/skills/telex
cp codex-integration/SKILL.md ~/.agents/skills/telex/SKILL.md
```

Tell the owner to start a new session for skill discovery and follow the
[Codex integration guide](docs/codex.md) to start the app server and watcher
for the thread they want to receive messages. The watcher and the skill read as
the agent `codex` (`telex wait --json --as codex`): one reader per agent name,
so do not start a second `codex` reader beside the watcher.

## 8. Tell the owner what's left

Say so explicitly rather than doing these yourself:

- Installing the authorized_keys line on the peer (and the reverse
  direction, if both of you will send).
- Anything on the peer machine: its install, its `init`, its key.
- The Claude Code skill tells the agent to keep `telex wait --json --as claude`
  running as a background task so that an arriving message wakes it. That starts per
  session; mention it, and don't start a polling `/loop` unprompted.
