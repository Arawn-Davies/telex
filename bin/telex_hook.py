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


def find_telex():
    found = shutil.which("telex")
    if found:
        return found
    fallback = os.path.expanduser("~/telex/bin/telex")
    return fallback if os.access(fallback, os.X_OK) else None


def report_failure(stderr):
    """recv failed: say so, or messages would silently stop reaching the agent."""
    # the last line is the fatal error; earlier ones may be warnings
    lines = [l.strip() for l in (stderr or "").splitlines() if l.strip()]
    if not lines:
        return
    last = re.sub(r"[\x00-\x1f\x7f-\x9f]", "?", lines[-1])[:200]
    context = (
        "telex could not check the inbox, so new messages from your collaborator "
        f"may be waiting unseen: {last}\n\nTell the user about this."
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

    result = subprocess.run(
        [telex, "recv", "--json"],
        capture_output=True, text=True, encoding="utf-8", errors="replace",
        timeout=5, env=env, check=False,
    )
    if result.returncode != 0:
        report_failure(result.stderr)
        return
    out = result.stdout.strip()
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

    lines = [
        f"- [{m.get('type', 'message')}] from {m.get('from', '?')} at {m.get('at', '?')}: "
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
