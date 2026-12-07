#!/usr/bin/env bash
# Smoke tests for telex. Run from anywhere: bash test/smoke.sh
# Sections are appended in the middle; helpers on top, summary at the bottom.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

PASS=0
FAIL=0

# ---- helpers ---------------------------------------------------------------

# fresh_machine NAME: create $T/NAME to act as a TELEX_HOME, echo its path.
fresh_machine() {
  mkdir -p "$T/$1"
  echo "$T/$1"
}

# tx NAME args...: run bin/telex as machine NAME, with the fake ssh transport.
tx() {
  local name="$1"
  shift
  TELEX_HOME="$T/$name" TELEX_SSH="$ROOT/test/fake_ssh" "$ROOT/bin/telex" "$@"
}

# ok DESC cmd...: pass if cmd exits 0.
ok() {
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    PASS=$((PASS + 1))
    echo "ok   $desc"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL $desc"
  fi
}

# fails DESC cmd...: pass if cmd exits non-zero.
fails() {
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    FAIL=$((FAIL + 1))
    echo "FAIL $desc"
  else
    PASS=$((PASS + 1))
    echo "ok   $desc"
  fi
}

# json_get FILE KEY: print the value of KEY, or the word MISSING if absent.
json_get() {
  ruby -rjson -e 'h = JSON.parse(File.read(ARGV[0])); puts(h.key?(ARGV[1]) ? h[ARGV[1]] : "MISSING")' "$1" "$2"
}

# ---- sections --------------------------------------------------------------

# help / rename
help_out="$(tx a help 2>&1)"
ok "help exits 0" tx a help
ok "help mentions telex" grep -q 'telex' <<<"$help_out"
fails "help has no old program name" grep -q 'agen[t]_008' <<<"$help_out"

# init
fresh_machine a >/dev/null
tx a init --peer user@host --name a >/dev/null 2>&1
ok "init writes config.json" test -f "$T/a/config.json"
ok "init stores peer" test "$(json_get "$T/a/config.json" peer 2>/dev/null)" = "user@host"
ok "init stores name" test "$(json_get "$T/a/config.json" name 2>/dev/null)" = "a"
ok "init stores no token key" test "$(json_get "$T/a/config.json" token 2>/dev/null)" = "MISSING"

fresh_machine b >/dev/null
fails "init rejects option-like peer" tx b init --peer -oProxyCommand=x --name b
fails "rejected init writes no config" test -f "$T/b/config.json"

# ---- summary ---------------------------------------------------------------

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
