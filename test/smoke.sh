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
ok "init rejects option-like peer with a clear message" grep -q 'invalid --peer' <<<"$(tx b init --peer -oProxyCommand=x --name b 2>&1)"
fails "rejected init writes no config" test -f "$T/b/config.json"

# ingest
fresh_machine b >/dev/null
inbox_lines() { if [ -f "$T/$1/inbox.jsonl" ]; then wc -l <"$T/$1/inbox.jsonl" | tr -d ' '; else echo 0; fi; }
ingest_in() { tx "$1" ingest <"$2"; }

printf '%s' '{"id":"a1","from":"x","body":"hi"}' >"$T/env1.json"
ok "ingest accepts a valid envelope" ingest_in b "$T/env1.json"
ok "ingest appends one inbox line" test "$(inbox_lines b)" = "1"
ok "ingest sets received_at" ruby -rjson -e 'h = JSON.parse(File.readlines(ARGV[0]).last); exit(h["received_at"].to_s.empty? ? 1 : 0)' "$T/b/inbox.jsonl"
ack_out="$(ingest_in b "$T/env1.json" 2>/dev/null)"
ok "ingest duplicate acks duplicate:true" grep -q '"duplicate":true' <<<"$ack_out"
ok "ingest duplicate leaves one line" test "$(inbox_lines b)" = "1"

printf '%s' '{"id":"t1","type":"bogus","body":"hi"}' >"$T/env2.json"
ingest_in b "$T/env2.json" >/dev/null 2>&1
ok "ingest coerces unknown type to message" ruby -rjson -e 'h = JSON.parse(File.readlines(ARGV[0]).last); exit(h["type"] == "message" ? 0 : 1)' "$T/b/inbox.jsonl"

printf '%s' 'not json' >"$T/bad1.json"
printf '%s' '[]' >"$T/bad2.json"
printf '%s' '{"id":"e","body":"  "}' >"$T/bad3.json"
before="$(inbox_lines b)"
fails "ingest rejects malformed json" ingest_in b "$T/bad1.json"
fails "ingest rejects non-object json" ingest_in b "$T/bad2.json"
fails "ingest rejects blank body" ingest_in b "$T/bad3.json"
ok "rejected ingests add nothing" test "$(inbox_lines b)" = "$before"

ruby -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "big1", "body" => "a" * (8 * 1024 * 1024 - 23)))' "$T/exact.json"
ruby -e 'File.write(ARGV[1], File.read(ARGV[0]) + " ")' "$T/exact.json" "$T/over.json"
ok "exact-cap fixture is 8388608 bytes" test "$(wc -c <"$T/exact.json" | tr -d ' ')" = "8388608"
before="$(inbox_lines b)"
ok "ingest accepts exactly 8 MiB" ingest_in b "$T/exact.json"
ok "8 MiB ingest appended one line" test "$(inbox_lines b)" = "$((before + 1))"
before="$(inbox_lines b)"
fails "ingest rejects 8 MiB + 1 byte" ingest_in b "$T/over.json"
ok "oversize ingest leaves inbox unchanged" test "$(inbox_lines b)" = "$before"

printf '{"id":"u1","body":"a\377 b"}' >"$T/badutf.json"
before="$(inbox_lines b)"
fails "ingest rejects invalid UTF-8 body" ingest_in b "$T/badutf.json"
utf_err="$(ingest_in b "$T/badutf.json" 2>&1 >/dev/null)"
ok "invalid UTF-8 gives a controlled telex: error" grep -q '^telex: ' <<<"$utf_err"
fails "invalid UTF-8 error has no backtrace" grep -qE 'Error|\.rb:[0-9]' <<<"$utf_err"
ok "invalid UTF-8 ingest leaves inbox unchanged" test "$(inbox_lines b)" = "$before"

printf '%s' '{"id":"s1","body":"hi"}' >"$T/env3.json"
before="$(inbox_lines b)"
SSH_ORIGINAL_COMMAND='rm -rf /' ingest_in b "$T/env3.json" >/dev/null 2>&1
ok "ingest ignores SSH_ORIGINAL_COMMAND" test "$(inbox_lines b)" = "$((before + 1))"

printf '%s' '{"id":"n1","body":"hi"}' >"$T/env4.json"
ok "ingest creates a missing TELEX_HOME" ingest_in "fresh/never/init" "$T/env4.json"
ok "ingest into new home wrote inbox" test "$(inbox_lines fresh/never/init)" = "1"

fresh_machine p >/dev/null
printf '%s' '{"id":"same","body":"hi"}' >"$T/par1.json"
for i in $(seq 20); do ingest_in p "$T/par1.json" >/dev/null 2>&1 & done
wait
ok "20 parallel same-id ingests leave 1 line" test "$(inbox_lines p)" = "1"
fresh_machine q >/dev/null
for i in $(seq 20); do
  printf '{"id":"d%s","body":"hi %s"}' "$i" "$i" >"$T/par_$i.json"
  ingest_in q "$T/par_$i.json" >/dev/null 2>&1 &
done
wait
ok "20 parallel distinct ingests leave 20 lines" test "$(inbox_lines q)" = "20"
ok "parallel lines all parse and are unique" ruby -rjson -e 'ids = File.readlines(ARGV[0]).map { |l| JSON.parse(l)["id"] }; exit(ids.uniq.size == 20 ? 0 : 1)' "$T/q/inbox.jsonl"

# ---- summary ---------------------------------------------------------------

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
