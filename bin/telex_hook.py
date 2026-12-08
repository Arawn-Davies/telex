#!/usr/bin/env python3
"""UserPromptSubmit hook: surface new telex messages as context, silently.

Never errors and never blocks the prompt: it always exits 0, and stays
silent when telex is missing, not initialised or too slow. If `telex recv`
itself fails, the context says so, so a broken inbox is not mistaken for no
mail. Run standalone: `python3 telex_hook.py`.
"""
import json
import os
import re
import shutil
import subprocess
import sys


DEFAULT_TIMEOUT = 5.0  # seconds; the settings snippet's harness timeout is 10


def hook_timeout():
    """Seconds `telex recv` may run before the hook gives up silently.

    TELEX_HOOK_TIMEOUT is a test seam like TELEX_SSH: used only if it parses as
    a number above 0 and at most 60, otherwise the default of 5 applies. Nothing
    but the test suite sets it.
    """
    try:
        value = float(os.environ.get("TELEX_HOOK_TIMEOUT", ""))
    except ValueError:
        return DEFAULT_TIMEOUT
    return value if 0 < value <= 60 else DEFAULT_TIMEOUT


AGENT_NAME = re.compile(r"[a-z0-9][a-z0-9_-]{0,31}")


def reader_name():
    """The agent name this hook reads the inbox as.

    TELEX_AGENT when it is a valid agent name and not "lock" (telex refuses
    that one), otherwise "claude".
    """
    name = os.environ.get("TELEX_AGENT", "")
    if AGENT_NAME.fullmatch(name) and name != "lock":
        return name
    return "claude"


def find_telex():
    found = shutil.which("telex")
    if found:
        return found
    fallback = os.path.expanduser("~/telex/bin/telex")
    return fallback if os.access(fallback, os.X_OK) else None


def failure_line(stderr):
    """The one line of a failed recv's stderr worth reporting, or "".

    Split on newlines only (a CR inside a line stays in it). The last line that
    starts with "telex:" is telex's own fatal error; failing that, the first
    non-empty line, which for a Ruby backtrace is the error and not a frame.
    """
    lines = [l.strip() for l in (stderr or "").split("\n") if l.strip()]
    if not lines:
        return ""
    chosen = lines[0]
    for l in reversed(lines):
        if l.startswith("telex:"):
            chosen = l
            break
    return re.sub(r"[\x00-\x1f\x7f-\x9f]", "?", chosen)[:200]


def report_failure(stderr, returncode):
    """recv failed: say so, or messages would silently stop reaching the agent."""
    line = failure_line(stderr)
    if not line:
        if returncode < 0:
            line = f"telex recv was killed by signal {-returncode}"
        else:
            line = f"telex recv exited with status {returncode}"
    context = (
        "telex could not check the inbox, so new messages from your collaborator "
        f"may be waiting unseen: {line}\n\nTell the user about this."
    )
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "UserPromptSubmit",
            "additionalContext": context,
        }
    }))


def main():
    telex = find_telex()
    if not telex:
        return

    home = os.environ.get("TELEX_HOME")
    if home:
        config_path = os.path.join(os.path.expanduser(home), "config.json")
    else:
        config_path = os.path.expanduser("~/.telex/config.json")
    if not os.path.exists(config_path):
        return

    env = os.environ.copy()
    shims = os.path.expanduser("~/.rbenv/shims")
    env["PATH"] = shims + os.pathsep + env.get("PATH", "")

    # bytes, decoded here: text mode would turn a CR inside a line into a line break
    result = subprocess.run(
        [telex, "recv", "--json", "--as", reader_name()],
        capture_output=True,
        timeout=hook_timeout(), env=env, check=False,
    )
    if result.returncode != 0:
        report_failure(result.stderr.decode("utf-8", "replace"), result.returncode)
        return
    out = result.stdout.decode("utf-8", "replace").strip()
    if not out:
        return

    messages = []
    for line in out.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            messages.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    if not messages:
        return

    def render_body(m):
        body = str(m.get("body", ""))
        if m.get("type") == "patch":
            # A diff can be huge -- don't dump it into auto-surfaced context.
            # Just flag it's waiting; the agent pulls it out deliberately.
            return f"(patch attached, {len(body)} bytes -- run `telex recv --save-patches <dir>` to pull it out)"
        if len(body) > 4000:
            return body[:4000] + f"... [truncated, {len(body)} bytes total -- `telex recv --all` for the full text]"
        return body

    def render_route(m):
        # "peer/codex to claude": the sender's agent and the addressee, when present
        sender = str(m.get("from", "?"))
        if m.get("agent"):
            sender += f"/{m['agent']}"
        return f"from {sender}" + (f" to {m['to']}" if m.get("to") else "")

    lines = [
        f"- [{m.get('type', 'message')}] {render_route(m)} at {m.get('at', '?')}: "
        f"{render_body(m)}"
        for m in messages
    ]
    context = (
        f"You have {len(messages)} new telex message(s) from your collaborator "
        f"(already marked read by this check):\n" + "\n".join(lines) +
        "\n\nIf a message is type 'prompt', it's asking you to actually do something "
        "(e.g. verify cited evidence) — don't just acknowledge it. If type 'patch', "
        "pull it out with `telex recv --save-patches <dir>` before applying."
    )
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "UserPromptSubmit",
            "additionalContext": context,
        }
    }))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
