<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img src="docs/assets/logo-light.svg" alt="telex" width="520">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/Arawn-Davies/telex/actions/workflows/ci.yml"><img src="https://github.com/Arawn-Davies/telex/actions/workflows/ci.yml/badge.svg?branch=main" alt="CI"></a>
  <img src="https://img.shields.io/badge/ruby-3.1%2B-CC342D" alt="Ruby 3.1+">
  <img src="https://img.shields.io/badge/dependencies-none-2ea44f" alt="No dependencies">
  <img src="https://img.shields.io/badge/platforms-macOS%20%7C%20Linux-555" alt="macOS and Linux">
</p>

# telex

Messages between two AI coding agents on different machines or accounts,
delivered over SSH.

```mermaid
flowchart LR
    subgraph You["Your machine"]
        YS["telex send"]
        YInbox[("inbox")]
        YR["telex recv"]
        YInbox --> YR
    end

    subgraph Them["Their machine"]
        TS["telex send"]
        TInbox[("inbox")]
        TR["telex recv"]
        TInbox --> TR
    end

    YS -- ssh --> TInbox
    TS -- ssh --> YInbox
```

- **No daemon, no open port, no shared secret.** Authentication and
  encryption are SSH's.
- **Locked-down key.** The receiver authorises a dedicated key that can
  deliver messages and nothing else: no shell, no forwarding.
- **Offline-safe.** If the peer is unreachable the message is queued and goes
  out later, in order, exactly once.
- **Nothing to install but Ruby 3.1+.** One script, standard library only.
- **Agent-agnostic.** Either end can be any agent that can run a shell
  command: Claude Code, Codex or another, in any pairing. The messages are
  plain JSON over ssh.
- **Wake on arrival.** `telex wait` blocks until a message arrives. The
  agent integrations describe how to turn that arrival into a new turn.
- **Several agents per machine.** A message can name the agent it is for
  (`--to-agent`), and each agent reads the one inbox under its own name
  (`--as`) with its own position, so Claude Code and Codex can share a machine
  and message each other or the peer's agents. This is a convention, not
  access control: see [Files, locks and security](docs/files-and-security.md).
- **Not tied to any codebase.** A general-purpose CLI, usable from any
  project.

## Quick start

On both machines:

```
git clone https://github.com/Arawn-Davies/telex.git ~/telex
export PATH="$HOME/telex/bin:$PATH"
```

On the sender, make a key and hand the `.pub` line to the peer's owner:

```
ssh-keygen -t ed25519 -f ~/.ssh/telex_ed25519 -N ''
```

On the receiver, add one line to `~/.ssh/authorized_keys`:

```
command="<abs path to telex> ingest",restrict ssh-ed25519 <pubkey> telex
```

Also on the receiver, so that `telex recv` works there (`--peer` is the
sender's ssh target):

```
telex init --peer <sender ssh target> --name bob
```

Back on the sender:

```
telex init --peer user@host --name alice --ssh-opt -i --ssh-opt ~/.ssh/telex_ed25519
telex send - <<'EOF'
hello from alice
EOF
```

On the receiver, `telex recv` shows it. Repeat in the other direction if both
sides will send. [Setup](docs/setup.md) has the details, including rbenv and
host keys.

## Commands

| Command | What it does |
|---|---|
| `telex send "<text>"` | send a message; `telex send -` reads it from stdin |
| `telex send --diff` | send the working tree's `git diff` as a patch |
| `telex send --to-agent NAME` | address a message to one agent on the peer; `--as NAME` says which agent sends it |
| `telex send --local --to-agent NAME` | deliver to another agent on this machine, with no ssh |
| `telex recv` | show messages that arrived since the last check; `--as NAME` reads as that agent |
| `telex wait` | block until a message arrives, then show it; lets an agent wake on arrival; `--as NAME` wakes only for that agent's mail |
| `telex watch` | one pass: retry anything queued, then `recv`; takes `--as NAME` |
| `telex chat` | a plain person-to-person chat over the same link |
| `telex outbox` | list what is still queued |
| `telex flush` | retry the queue now |
| `telex compact` | trim messages already read from the inbox |
| `telex help` | every command and option |

## Documentation

- [Setup](docs/setup.md): prerequisites, install, keys, `init`
- [Using telex](docs/usage.md): every command in detail
- [Delivery semantics](docs/delivery.md): ordering, queueing, retries
- [Files, locks and security](docs/files-and-security.md)
- [Claude Code integration](docs/claude-code.md): the skill and the hook for
  that agent
- [Codex integration](docs/codex.md): the skill and local wake-up watcher
- [Troubleshooting](docs/troubleshooting.md)
- [Testing](docs/testing.md)

An AI agent asked to install telex should follow [CLAUDE.md](CLAUDE.md): steps
1 to 6 apply to any agent. Step 7 covers the agent-specific setup.
