# Setup

## Prerequisites

1. **Ruby 3.1+ on the host**, not inside a project's Docker container. The
   tool uses only Ruby's standard library, so there is nothing to
   `bundle install`. Check with `ruby -v`. If you need a Ruby, rbenv works
   (`rbenv install 3.1.2 && rbenv global 3.1.2`); rbenv only takes effect in
   a new interactive shell.
2. **Working `ssh` in both directions.** Each person must be able to reach
   the other's machine over SSH by key, non-interactively. telex runs ssh
   with `BatchMode=yes`, so it never prompts for a password or passphrase.
   Anything that works for ssh works here: a LAN, a WireGuard tunnel, an
   `~/.ssh/config` alias, a jump host. Links with a clamped MTU are fine.

3. **The peer's host key already in `known_hosts`.** Under `BatchMode=yes`
   an unknown host key makes ssh exit 255, so every message would just
   queue. Connect once interactively (`ssh user@host`), verify the
   fingerprint with the peer's owner, and accept it. Do not turn host key
   checking off to get around this.

Both sides install telex and run `init`; each side's `ingest` is what the
other side's ssh invokes.

## Install

```
git clone https://github.com/Arawn-Davies/telex.git ~/telex
chmod +x ~/telex/bin/telex ~/telex/bin/telex_hook.py   # normally already set
export PATH="$HOME/telex/bin:$PATH"                     # add to ~/.bashrc or ~/.zshrc
```

Check: `telex help` prints the usage text.

The peer reaches telex through a non-interactive ssh command, and that shell
does not read `~/.bashrc` or `~/.zshrc`. Either make `telex` (and a Ruby 3.1+)
visible to it, or give the full path with `--remote-cmd` at `init`, or use the
forced command described below, which names the path itself. With zsh, the
default shell on macOS, `~/.zshenv` is read by every shell, non-interactive
ones included:

```
# ~/.zshenv
export PATH="$HOME/.rbenv/shims:$HOME/telex/bin:$PATH"
```

Check from the other machine: `ssh <this machine> 'command -v telex; ruby -v'`.

## Key setup (once per direction)

Messages from A to B travel over an SSH connection that A opens to B. So
for each direction, the sender creates a dedicated key and the receiver
authorises it with a forced command. For A sending to B:

**1. On A (the sender)**, make a key used only for telex:

```
ssh-keygen -t ed25519 -f ~/.ssh/telex_ed25519 -N ''
cat ~/.ssh/telex_ed25519.pub     # give this one line to B's owner
```

The key has no passphrase because telex runs ssh non-interactively. Only
the `.pub` file is ever shared.

**2. On B (the receiver)**, add one line to `~/.ssh/authorized_keys` for the
account that will receive messages, replacing the placeholders:

```
command="<abs path to telex> ingest",restrict ssh-ed25519 <pubkey> telex
```

`<abs path to telex>` is the full path of B's `bin/telex` (for example
`/home/user/telex/bin/telex`), and `<pubkey>` is the base64 part of A's
`.pub` line. The trailing `telex` is just the key comment.

What the restriction buys: that key can deliver messages and nothing else.
`restrict` disables pty allocation, port/agent/X11 forwarding and rc-file
execution, and `command=` makes sshd run `telex ingest` instead of whatever
the client asked for, so the login shell is bypassed. telex ignores the requested command (`SSH_ORIGINAL_COMMAND`)
entirely: `ingest` only reads one JSON envelope from stdin.

Note: a forced command runs without your interactive shell setup, so rbenv
is not on its `PATH`. If B's Ruby comes from rbenv, prefix the path so the
`#!/usr/bin/env ruby` line resolves:

```
command="PATH=$HOME/.rbenv/shims:$PATH <abs path to telex> ingest",restrict ssh-ed25519 <pubkey> telex
```

Do the same in the other direction (B makes a key, A authorises it) if both
of you will send.

**3. On A**, point telex at B:

```
telex init --peer user@host --name alice --ssh-opt -i --ssh-opt ~/.ssh/telex_ed25519
```

`--peer` is any ssh target (`user@host` or an alias from `~/.ssh/config`).
`--ssh-opt` is repeatable and each value is one argument to ssh, so `-i`
and the key path are two options as shown. If the alias in `~/.ssh/config`
already sets `IdentityFile`, no `--ssh-opt` is needed:

```
telex init --peer bob-box --name alice
```

Other `init` flags: `--name` (display name, defaults to `$TELEX_NAME` or
`whoami`) and `--remote-cmd PATH` (the telex path on the peer as ssh would
find it, default `telex`). With a forced command, `--remote-cmd` is
ignored by the peer, but it still has to be right if you do not use one:

```
telex init --peer user@host --remote-cmd /home/user/telex/bin/telex
```

Config lands in `~/.telex/config.json` with `name`, `peer`, `remote_cmd`
and `ssh_opts`. A peer starting with `-` is rejected.

**4. Test it.** On A: `telex send "test message"`. On B, `recv` needs B to
have run `telex init --peer <A's ssh target>` first; then `telex recv`
shows the message.

On B, `ingest` works even if B never ran `init`: it needs no config and
creates `~/.telex/` on first use. B only needs `init` to send, `recv`,
`watch` or `chat`.

