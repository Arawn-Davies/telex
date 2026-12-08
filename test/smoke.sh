#!/usr/bin/env bash
# Smoke tests for telex. Run from anywhere: bash test/smoke.sh
# Helpers on top, then the sections wrapped in parts, then the runner.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PART="${TELEX_SMOKE_PART:-}"
if [ -n "$PART" ]; then
  T="$TELEX_SMOKE_T/$PART"
  mkdir -p "$T"
  # run_bounded jobs are process groups of their own, which the runner's kill of
  # this part's group does not reach: this part kills them itself when it ends
  # or is told to stop (TERM from the runner, INT from the terminal)
  trap 'kill_recorded_groups "$T"' EXIT
  trap 'exit 143' TERM INT
else
  T="$(mktemp -d)"
  trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
fi
# the fake ssh keeps its per-attempt temp file here, so one that is left behind
# when the fake is SIGKILLed is removed with the rest of the scratch directory
FAKE_SSH_TMPDIR="$T/.fake_tmp"
mkdir -p "$FAKE_SSH_TMPDIR"
export FAKE_SSH_TMPDIR

# The user documentation is README.md plus docs/*.md; the wording checks below
# read all of it as one file.
DOCS_MD="$T/.docs-all.md"
cat "$ROOT/README.md" "$ROOT"/docs/*.md >"$DOCS_MD"

# Resolve the real ruby once and put its directory first on PATH: each of the
# several hundred ruby invocations below would otherwise go through the rbenv
# shim, which costs about 0.2 s a call. A ruby that is not rbenv-managed is
# simply found where it already is.
REAL_RUBY="$(ruby -e 'print RbConfig.ruby' 2>/dev/null)"
if [ -n "$REAL_RUBY" ] && [ -x "$REAL_RUBY" ]; then
  PATH="$(dirname "$REAL_RUBY"):$PATH"
  export PATH
fi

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
  ruby -Eutf-8 -rjson -e 'h = JSON.parse(File.read(ARGV[0])); puts(h.key?(ARGV[1]) ? h[ARGV[1]] : "MISSING")' "$1" "$2"
}

inbox_lines() { if [ -f "$T/$1/inbox.jsonl" ]; then wc -l <"$T/$1/inbox.jsonl" | tr -d ' '; else echo 0; fi; }
ingest_in() { tx "$1" ingest <"$2"; }
outbox_lines() { if [ -f "$T/$1/outbox.jsonl" ]; then wc -l <"$T/$1/outbox.jsonl" | tr -d ' '; else echo 0; fi; }
inbox_has() { ruby -Eutf-8 -rjson -e 'exit(File.readlines(ARGV[0]).any? { |l| JSON.parse(l)["body"] == ARGV[1] } ? 0 : 1)' "$T/$1/inbox.jsonl" "$2"; }
body_count() { ruby -Eutf-8 -rjson -e 'puts File.readlines(ARGV[0]).count { |l| JSON.parse(l)["body"] == ARGV[1] }' "$T/$1/$2.jsonl" "$3" 2>/dev/null || echo 0; }
mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
mode_is() { test "$(mode_of "$2")" = "$1"; }
ESC=$'\e'
# wait_for FILE TEXT [TENTHS]: bounded poll (default 10 s) until FILE contains TEXT
wait_for() {
  local i=0
  while ! grep -qF -- "$2" "$1" 2>/dev/null && [ "$i" -lt "${3:-100}" ]; do sleep 0.1; i=$((i + 1)); done
  grep -qF -- "$2" "$1" 2>/dev/null
}

# chat_ingest MACHINE ENVFILE OUT EXPECT: run chat, ingest ENVFILE once the banner shows, quit once EXPECT shows
chat_ingest() {
  { wait_for "$3" 'telex chat: talking to'; ingest_in "$1" "$2" >/dev/null 2>&1; wait_for "$3" "$4"; echo /quit; } | tx "$1" chat >"$3" 2>&1
}
# cp_seed MACHINE N CURSOR: an initialised machine whose inbox holds ids c1..cN, cursor CURSOR
cp_seed() {
  fresh_machine "$1" >/dev/null
  tx "$1" init --peer user@host --name "$1" >/dev/null 2>&1
  ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], (1..ARGV[1].to_i).map { |i| JSON.generate("id" => "c#{i}", "from" => "x", "at" => "t", "received_at" => "t", "type" => "message", "body" => "body c#{i}") + "\n" }.join)' "$T/$1/inbox.jsonl" "$2"
  printf '%s' "$3" >"$T/$1/state"
}
# kill_recorded_groups DIR: kill every process group recorded under DIR/.pgids
# (see run_bounded), TERM first so a fake ssh can clean up, KILL after a moment.
kill_recorded_groups() {
  local f g any=
  for f in "$1"/.pgids/*; do
    [ -e "$f" ] || continue
    g="${f##*/}"
    kill -TERM -- "-$g" 2>/dev/null
    any=1
  done
  [ -n "$any" ] || return 0
  sleep 0.3
  for f in "$1"/.pgids/*; do
    [ -e "$f" ] || continue
    kill -KILL -- "-${f##*/}" 2>/dev/null
    rm -f "$f"
  done
}
# PGREC_RB: Ruby prelude for helpers that start a process group of their own (pgroup: true), which
# kill_recorded_groups would otherwise never see. It needs TELEX_PGIDS (the .pgids directory in the
# environment), defines grp_spawn, which records the group there, and makes the helper kill the
# group and exit on TERM or INT (kill_recorded_groups sends TERM first), and when it ends. The
# spawned command gets default signal dispositions: the handlers are reset on exec, and the
# "ignore INT" a job started with & inherits is replaced here.
PGREC_RB='
PGDIR = ENV.fetch("TELEX_PGIDS")
$grp = nil
def grp_kill
  Process.kill("KILL", -$grp) if $grp
rescue SystemCallError
  nil
end
def grp_spawn(*args, **opts)
  pid = spawn(*args, **opts, pgroup: true)
  $grp = pid
  File.write(File.join(PGDIR, pid.to_s), "")
  pid
end
%w[INT TERM].each { |s| Signal.trap(s) { grp_kill; exit 143 } }
at_exit do
  grp_kill
  File.unlink(File.join(PGDIR, $grp.to_s)) if $grp
rescue SystemCallError
  nil
end
'
# run_bounded SECS OUT cmd...: run cmd with stdout+stderr in OUT; kill it if it is still running after SECS. Status: cmd's, or 124 when killed.
# The job's process group id is recorded in $T/.pgids/<pgid> while it runs, so that whoever stops this part (its timeout or its traps) can kill it too.
run_bounded() {
  local secs="$1" out="$2" pid i=0 rc
  shift 2
  mkdir -p "$T/.pgids"
  # job control gives the background job its own process group, so the whole
  # tree (ruby, fake ssh, sleeps) can be killed together on a timeout
  # (bash may print "child setpgid ... Operation not permitted" when the job has
  # already exited: harmless, and it must not reach the output)
  {
    set -m
    "$@" >"$out" 2>&1 </dev/null &
    pid=$!
    set +m
  } 2>/dev/null
  : >"$T/.pgids/$pid"
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt $((secs * 10)) ]; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL -- "-$pid" 2>/dev/null
    kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    rm -f "$T/.pgids/$pid"
    return 124
  fi
  wait "$pid"
  rc=$?
  rm -f "$T/.pgids/$pid"
  return "$rc"
}
# peer_bodies NAME: the peer inbox bodies, comma-joined
peer_bodies() { ruby -Eutf-8 -rjson -e 'puts File.readlines(ARGV[0]).map { |l| JSON.parse(l)["body"] }.join(",")' "$T/$1/inbox.jsonl"; }
inbox_ids() { ruby -Eutf-8 -rjson -e 'puts File.readlines(ARGV[0]).map { |l| (JSON.parse(l)["id"] rescue "?") }.join(",")' "$T/$1/inbox.jsonl"; }


# ---- sections --------------------------------------------------------------

part_p01() {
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

printf '%s' '{"id":"a1","from":"x","body":"hi"}' >"$T/env1.json"
ok "ingest accepts a valid envelope" ingest_in b "$T/env1.json"
ok "ingest appends one inbox line" test "$(inbox_lines b)" = "1"
ok "ingest sets received_at" ruby -Eutf-8 -rjson -e 'h = JSON.parse(File.readlines(ARGV[0]).last); exit(h["received_at"].to_s.empty? ? 1 : 0)' "$T/b/inbox.jsonl"
ack_out="$(ingest_in b "$T/env1.json" 2>/dev/null)"
ok "ingest duplicate acks duplicate:true" grep -q '"duplicate":true' <<<"$ack_out"
ok "ingest duplicate leaves one line" test "$(inbox_lines b)" = "1"

printf '%s' '{"id":"t1","type":"bogus","body":"hi"}' >"$T/env2.json"
ingest_in b "$T/env2.json" >/dev/null 2>&1
ok "ingest coerces unknown type to message" ruby -Eutf-8 -rjson -e 'h = JSON.parse(File.readlines(ARGV[0]).last); exit(h["type"] == "message" ? 0 : 1)' "$T/b/inbox.jsonl"

printf '%s' 'not json' >"$T/bad1.json"
printf '%s' '[]' >"$T/bad2.json"
printf '%s' '{"id":"e","body":"  "}' >"$T/bad3.json"
before="$(inbox_lines b)"
fails "ingest rejects malformed json" ingest_in b "$T/bad1.json"
fails "ingest rejects non-object json" ingest_in b "$T/bad2.json"
fails "ingest rejects blank body" ingest_in b "$T/bad3.json"
ok "rejected ingests add nothing" test "$(inbox_lines b)" = "$before"

ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "big1", "body" => "a" * (8 * 1024 * 1024 - 23)))' "$T/exact.json"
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

fresh_machine emp >/dev/null
fails "ingest rejects empty stdin" ingest_in emp /dev/null
emp_err="$(ingest_in emp /dev/null 2>&1 >/dev/null)"
ok "empty stdin gives a controlled telex: error" grep -q '^telex: ' <<<"$emp_err"
fails "empty stdin error has no backtrace" grep -qE 'Error|\.rb:[0-9]' <<<"$emp_err"
fails "empty stdin ingest does not create the inbox" test -e "$T/emp/inbox.jsonl"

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
ok "parallel lines all parse and are unique" ruby -Eutf-8 -rjson -e 'ids = File.readlines(ARGV[0]).map { |l| JSON.parse(l)["id"] }; exit(ids.uniq.size == 20 ? 0 : 1)' "$T/q/inbox.jsonl"
}

part_p02() {
# deliver over ssh (send / flush)
fresh_machine dA >/dev/null
fresh_machine dB >/dev/null
tx dA init --peer user@host --name alice >/dev/null 2>&1
tx dB init --peer user@host --name bob >/dev/null 2>&1
export FAKE_PEER_HOME="$T/dB"

export FAKE_SSH_LOG="$T/ssh.log"
: >"$FAKE_SSH_LOG"
ok "send delivers over ssh" tx dA send "hello-secretish-text"
ok "delivered message is in peer inbox" test "$(inbox_lines dB)" = "1"
ok "delivered message leaves outbox empty" test "$(outbox_lines dA)" = "0"
ok "ssh argv has BatchMode=yes" grep -qx 'BatchMode=yes' "$FAKE_SSH_LOG"
ok "ssh argv has ConnectTimeout" grep -qx 'ConnectTimeout=5' "$FAKE_SSH_LOG"
ok "ssh argv has -- right before the peer" test "$(grep -x -A1 -e '--' "$FAKE_SSH_LOG" | tail -1)" = "user@host"
ok "ssh argv ends with ingest" test "$(tail -1 "$FAKE_SSH_LOG")" = "ingest"
fails "message text is not in ssh argv" grep -q 'secretish' "$FAKE_SSH_LOG"
unset FAKE_SSH_LOG

down_err="$(FAKE_SSH_MODE=down tx dA send "queued-one" 2>&1 >/dev/null)"
down_rc=$?
ok "send with peer down exits 0" test "$down_rc" = "0"
ok "send with peer down queues one line" test "$(outbox_lines dA)" = "1"
ok "send with peer down warns queued" grep -qi 'queued' <<<"$down_err"
ok "flush with peer up empties outbox" tx dA flush
ok "outbox empty after flush" test "$(outbox_lines dA)" = "0"
ok "flushed message reached peer" inbox_has dB "queued-one"

before="$(inbox_lines dB)"
for n in 1 2 3; do FAKE_SSH_MODE=down tx dA send "ordered-$n" >/dev/null 2>&1; done
ok "three messages queued while down" test "$(outbox_lines dA)" = "3"
tx dA flush >/dev/null 2>&1
ok "flush delivers all three" test "$(inbox_lines dB)" = "$((before + 3))"
ok "flush preserves send order" test "$(tail -3 "$T/dB/inbox.jsonl" | ruby -Eutf-8 -rjson -e 'puts STDIN.readlines.map { |l| JSON.parse(l)["body"] }.join(",")')" = "ordered-1,ordered-2,ordered-3"

before_out="$(outbox_lines dA)"
miss_err="$(FAKE_SSH_MODE=missing tx dA send "queued-by-127" 2>&1 >/dev/null)"
miss_rc=$?
ok "missing remote command exits non-zero" test "$miss_rc" != "0"
ok "missing remote command mentions remote_cmd" grep -q 'remote_cmd' <<<"$miss_err"
ok "missing remote command queues the message" test "$(outbox_lines dA)" = "$((before_out + 1))"
ok "missing remote command says the message was queued" grep -q ' — message queued \[' <<<"$miss_err"
tx dA flush >/dev/null 2>&1

fail_err="$(FAKE_SSH_MODE=fail tx dA send "boom-queued" 2>&1 >/dev/null)"
ok "remote error queues the message" test "$(outbox_lines dA)" = "1"
ok "remote error warning contains remote stderr" grep -q 'boom' <<<"$fail_err"
ok "remote error warning is printed once" test "$(grep -c 'boom' <<<"$fail_err")" = "1"
tx dA flush >/dev/null 2>&1

# 127 during flush leaves the outbox intact
FAKE_SSH_MODE=down tx dA send "keep-1" >/dev/null 2>&1
FAKE_SSH_MODE=down tx dA send "keep-2" >/dev/null 2>&1
FAKE_SSH_MODE=missing tx dA flush >/dev/null 2>&1
flush_rc=$?
ok "flush aborts non-zero on missing remote command" test "$flush_rc" != "0"
ok "aborted flush leaves outbox intact" test "$(outbox_lines dA)" = "2"
tx dA flush >/dev/null 2>&1

# ack lost: remote wrote the message, ssh then died; retry must not duplicate
before="$(inbox_lines dB)"
FAKE_SSH_MODE=drop-after tx dA send "ack-lost" >/dev/null 2>&1
ok "ack-lost send is queued" test "$(outbox_lines dA)" = "1"
ok "ack-lost message already in peer inbox" test "$(inbox_lines dB)" = "$((before + 1))"
tx dA flush >/dev/null 2>&1
ok "retry after ack loss empties outbox" test "$(outbox_lines dA)" = "0"
ok "retry after ack loss adds no second inbox line" test "$(inbox_lines dB)" = "$((before + 1))"

# a send that queues while a flush is mid-delivery must not be lost
fresh_machine lkA >/dev/null
fresh_machine lkB >/dev/null
tx lkA init --peer user@host --name lka >/dev/null 2>&1
tx lkB init --peer user@host --name lkb >/dev/null 2>&1
FAKE_SSH_MODE=down tx lkA send "lockmark-m1" >/dev/null 2>&1
ok "lock case: first message queued" test "$(outbox_lines lkA)" = "1"
rm -f "$T/lk.gate"
: >"$T/lk.att"
FAKE_SSH_ATTEMPT_LOG="$T/lk.att" FAKE_SSH_MODE=slow FAKE_SSH_GATE="$T/lk.gate" FAKE_PEER_HOME="$T/lkB" tx lkA flush >/dev/null 2>&1 &
lk_bg=$!
wait_for "$T/lk.att" start
FAKE_SSH_MODE=down tx lkA send "lockmark-m2" >/dev/null 2>&1
: >"$T/lk.gate"
wait "$lk_bg"
ok "concurrent flush delivered m1 exactly once" test "$(body_count lkB inbox lockmark-m1)" = "1"
ok "concurrent send survives the flush and is drained by it: outbox empty" test "$(outbox_lines lkA)" = "0"
ok "the concurrent send reached the peer exactly once" test "$(body_count lkB inbox lockmark-m2)" = "1"
ok "the concurrent send went out after m1" test "$(peer_bodies lkB)" = "lockmark-m1,lockmark-m2"
fails "no outbox temp file is left behind" ls "$T"/lkA/outbox.jsonl.*

# patch and stdin bodies
printf 'diff --git a/x b/x\n+line\n' >"$T/p.patch"
ok "send --patch delivers" tx dA send --patch "$T/p.patch"
ok "patch body intact" ruby -Eutf-8 -rjson -e 'h = JSON.parse(File.readlines(ARGV[0]).last); exit(h["type"] == "patch" && h["body"] == File.read(ARGV[1]) ? 0 : 1)' "$T/dB/inbox.jsonl" "$T/p.patch"
ok "send - reads stdin and delivers" bash -c 'printf "from stdin\nline2\n" | TELEX_HOME="$1" TELEX_SSH="$2" "$3" send -' _ "$T/dA" "$ROOT/test/fake_ssh" "$ROOT/bin/telex"
ok "stdin body intact" ruby -Eutf-8 -rjson -e 'h = JSON.parse(File.readlines(ARGV[0]).last); exit(h["type"] == "message" && h["body"] == "from stdin\nline2\n" ? 0 : 1)' "$T/dB/inbox.jsonl"

# send --to overrides the peer
export FAKE_SSH_LOG="$T/ssh2.log"
: >"$FAKE_SSH_LOG"
ok "send --to delivers" tx dA send --to other@host "to-other"
ok "send --to puts the override peer after --" test "$(grep -x -A1 -e '--' "$FAKE_SSH_LOG" | tail -1)" = "other@host"
unset FAKE_SSH_LOG

# option-like peer via --to stays a destination, after --
export FAKE_SSH_LOG="$T/ssh4.log"
: >"$FAKE_SSH_LOG"
tx dA send --to -oProxyCommand=x "hi" >/dev/null 2>&1
ok "option-like --to value is the element right after --" test "$(grep -x -A1 -e '--' "$FAKE_SSH_LOG" | tail -1)" = "-oProxyCommand=x"
ok "option-like --to value does not appear before --" test "$(grep -n -x -e '-oProxyCommand=x' "$FAKE_SSH_LOG" | head -1 | cut -d: -f1)" -gt "$(grep -n -x -e '--' "$FAKE_SSH_LOG" | head -1 | cut -d: -f1)"
unset FAKE_SSH_LOG

# a lingering ssh grandchild holding the pipes must not stall delivery
before_in="$(inbox_lines dB)"
before_out="$(outbox_lines dA)"
start=$SECONDS
FAKE_SSH_MODE=linger FAKE_LINGER_PID_FILE="$T/linger.pid" tx dA send "linger-msg" >/dev/null 2>&1
linger_rc=$?
elapsed=$((SECONDS - start))
[ -f "$T/linger.pid" ] && kill "$(cat "$T/linger.pid")" 2>/dev/null
ok "send with a lingering pipe holder returns promptly" test "$elapsed" -lt 25
ok "send with a lingering pipe holder exits 0" test "$linger_rc" = "0"
ok "lingering-holder message reached the peer" test "$(inbox_lines dB)" = "$((before_in + 1))"
ok "lingering-holder send leaves outbox unchanged" test "$(outbox_lines dA)" = "$before_out"

# ssh_opts end up before the --
fresh_machine dC >/dev/null
tx dC init --peer user@host --name carol --ssh-opt -i --ssh-opt /k/key >/dev/null 2>&1
export FAKE_SSH_LOG="$T/ssh3.log"
: >"$FAKE_SSH_LOG"
tx dC send "via-opts" >/dev/null 2>&1
ok "ssh_opts appear in argv" grep -qx '/k/key' "$FAKE_SSH_LOG"
ok "ssh_opts come before --" test "$(grep -n -x -e '/k/key' "$FAKE_SSH_LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n -x -e '--' "$FAKE_SSH_LOG" | head -1 | cut -d: -f1)"
unset FAKE_SSH_LOG

# opt-in: deadline kill on a hung ssh (takes ~30s)
if [ "${TELEX_SLOW_TESTS:-0}" = "1" ]; then
  before="$(outbox_lines dA)"
  start=$SECONDS
  FAKE_SSH_MODE=hang FAKE_HANG_PID_FILE="$T/hang.pid" tx dA send "hung" >/dev/null 2>&1
  hang_rc=$?
  elapsed=$((SECONDS - start))
  ok "hung ssh send returns in under 40s" test "$elapsed" -lt 40
  ok "hung ssh send exits 0" test "$hang_rc" = "0"
  ok "hung ssh send is queued" test "$(outbox_lines dA)" = "$((before + 1))"
  ok "hung ssh pid was recorded" test -s "$T/hang.pid"
  fails "hung ssh child is gone" kill -0 "$(cat "$T/hang.pid")"
fi
unset FAKE_PEER_HOME
}

part_p03() {
# daemon, overlay network and token are gone
rm_help="$(tx a help 2>&1)"
fails "help has no [T]ailscale" grep -qi '[T]ailscale' <<<"$rm_help"
fails "help has no serve" grep -q 'serve' <<<"$rm_help"
fails "help has no token" grep -qi 'token' <<<"$rm_help"
fails "help has no old program name (again)" grep -qi 'agen[t]_008' <<<"$rm_help"
for c in init send flush outbox ingest recv watch chat; do
  ok "help lists $c" grep -q "^  telex $c" <<<"$rm_help"
done
fails "serve is an unknown command" tx a serve
ok "serve gives an unknown-command message" grep -q 'unknown command' <<<"$(tx a serve 2>&1)"
fails "bin/telex has no removed or renamed terms" grep -niE 'agen[t]_?008|agen[t]-008|[t]ailscale|[i]nstant messenger|[b]earer|shared [t]oken|Net::[H]TTP|[T]CPServer' "$ROOT/bin/telex"

fresh_machine lgA >/dev/null
fresh_machine lgB >/dev/null
printf '%s' '{"peer":"user@host","name":"old","token":"x","port":8420}' >"$T/lgA/config.json"
tx lgB init --peer user@host --name lgb >/dev/null 2>&1
legacy_err="$(FAKE_PEER_HOME="$T/lgB" tx lgA send "legacy-cfg" 2>&1 >/dev/null)"
legacy_rc=$?
ok "old config send exits 0" test "$legacy_rc" = "0"
ok "old config send prints nothing on stderr" test -z "$legacy_err"
ok "old config message reached the peer" inbox_has lgB "legacy-cfg"

# recv --save-patches keeps every file inside DIR
fresh_machine pt >/dev/null
tx pt init --peer user@host --name pt >/dev/null 2>&1
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "../../escaped", "type" => "patch", "body" => "diff --git a/x b/x\n+TRAVERSAL\n"))' "$T/trav.json"
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "0b5e7c1e-4d2a-4c3b-9a11-2f6d8e7a9c01", "type" => "patch", "body" => "diff --git a/y b/y\n+NORMAL\n"))' "$T/norm.json"
ingest_in pt "$T/trav.json" >/dev/null 2>&1
ok "recv --save-patches with a traversal id exits 0" tx pt recv --save-patches "$T/pt/p/q/r"
fails "traversal id writes no escaped.patch anywhere" test -n "$(find "$T" -name 'escaped.patch')"
fails "traversal id writes nothing in the parent dir" test -e "$T/pt/p/q/escaped.patch"
fails "traversal id writes nothing two levels up" test -e "$T/pt/p/escaped.patch"
ok "exactly one patch file lands inside DIR" test "$(find "$T/pt/p/q/r" -maxdepth 1 -name '*.patch' | wc -l | tr -d ' ')" = "1"
ok "nothing else is written under p" test "$(find "$T/pt/p" -type f | wc -l | tr -d ' ')" = "1"
ok "saved patch has the patch body" test "$(cat "$T/pt/p/q/r/"*.patch 2>/dev/null)" = "$(printf 'diff --git a/x b/x\n+TRAVERSAL')"
ingest_in pt "$T/norm.json" >/dev/null 2>&1
tx pt recv --save-patches "$T/pt/p/q/r" >/dev/null 2>&1
ok "a normal uuid id still produces <id>.patch" test -f "$T/pt/p/q/r/0b5e7c1e-4d2a-4c3b-9a11-2f6d8e7a9c01.patch"
}

part_p04() {
# send refuses an envelope over the 8 MiB limit before touching ssh or the outbox
fresh_machine ovA >/dev/null
fresh_machine ovB >/dev/null
tx ovA init --peer user@host --name ova >/dev/null 2>&1
tx ovB init --peer user@host --name ovb >/dev/null 2>&1
ruby -e 'File.write(ARGV[0], "a" * (8 * 1024 * 1024 + 1024))' "$T/big.patch"
ruby -e 'File.write(ARGV[0], "b" * (1024 * 1024))' "$T/mid.patch"
ov_send() { FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/ovB" FAKE_SSH_LOG="$T/ov.log" tx ovA send "$@"; }
ov_out_before="$(outbox_lines ovA)"
ov_in_before="$(inbox_lines ovB)"
ov_err="$(ov_send --patch "$T/big.patch" 2>&1 >/dev/null)"
ov_rc=$?
ok "oversize send exits non-zero" test "$ov_rc" != "0"
ok "oversize send error starts with telex:" grep -q '^telex: ' <<<"$ov_err"
ok "oversize send error states the limit" grep -q '8388608' <<<"$ov_err"
fails "oversize send error has no backtrace" grep -qE 'Error|\.rb:[0-9]' <<<"$ov_err"
ok "oversize send leaves the outbox unchanged" test "$(outbox_lines ovA)" = "$ov_out_before"
ok "oversize send leaves the peer inbox unchanged" test "$(inbox_lines ovB)" = "$ov_in_before"
fails "oversize send makes no ssh call" test -e "$T/ov.log"
ok "a 1 MiB patch still delivers" ov_send --patch "$T/mid.patch"
ok "the 1 MiB patch reached the peer" test "$(inbox_lines ovB)" = "$((ov_in_before + 1))"
ruby -e 'puts "c" * (9 * 1024 * 1024); puts "chat-ok"' >"$T/bigchat.txt"
FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/ovB" FAKE_SSH_LOG="$T/ov2.log" tx ovA chat <"$T/bigchat.txt" >"$T/ovchat.out" 2>"$T/ovchat.err"
ok "chat skips an oversize line with a notice" grep -q 'too large' "$T/ovchat.out"
ok "chat still sends the next line after an oversize one" test "$(inbox_lines ovB)" = "$((ov_in_before + 2))"
ok "chat oversize line is not queued" test "$(outbox_lines ovA)" = "$ov_out_before"
ok "chat oversize line leaves stderr empty" test ! -s "$T/ovchat.err"
}

part_p05() {
# hook and settings snippet
hk() { local name="$1"; shift; echo '{}' | TELEX_HOOK_TIMEOUT=30 TELEX_HOME="$T/$name" PATH="$ROOT/bin:$PATH" python3 "$ROOT/bin/telex_hook.py" "$@"; }
hk_ctx() { python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])'; }
fresh_machine hkA >/dev/null
fresh_machine hkB >/dev/null
fresh_machine hkC >/dev/null
fresh_machine hkD >/dev/null
tx hkB init --peer user@host --name hkb >/dev/null 2>&1
tx hkC init --peer user@host --name hkc >/dev/null 2>&1
tx hkD init --peer user@host --name hkd >/dev/null 2>&1

ok "hook with no config exits 0" hk hkA
test -z "$(hk hkA 2>&1)"; ok "hook with no config prints nothing" test $? -eq 0
ok "hook with empty inbox exits 0" hk hkC
test -z "$(hk hkC 2>&1)"; ok "hook with empty inbox prints nothing" test $? -eq 0

printf '%s' '{"id":"h1","from":"peer","body":"hook-body-marker"}' | tx hkB ingest >/dev/null 2>&1
hk_out="$(hk hkB 2>/dev/null)"
ok "hook output is JSON" python3 -c 'import json,sys; json.loads(sys.argv[1])' "$hk_out"
hk_text="$(hk_ctx <<<"$hk_out" 2>/dev/null)"
ok "hook context mentions telex" grep -q 'telex' <<<"$hk_text"
ok "hook context has the message body" grep -q 'hook-body-marker' <<<"$hk_text"
test -z "$(hk hkB 2>&1)"; ok "hook marks messages read" test $? -eq 0

python3 -c 'import json; print(json.dumps({"id":"h2","from":"peer","type":"patch","body":"diff --git a/x b/x\n+PATCHMARK\n"}))' | tx hkD ingest >/dev/null 2>&1
hk_ptext="$(hk_ctx <<<"$(hk hkD 2>/dev/null)" 2>/dev/null)"
ok "hook flags a patch with its size" grep -qE 'patch attached, [0-9]+ bytes' <<<"$hk_ptext"
fails "hook does not inline the patch body" grep -q 'PATCHMARK' <<<"$hk_ptext"

fails "hook and snippet have no removed or renamed terms" grep -niE 'agen[t]_?008|agen[t]-008|[t]ailscale|[i]nstant messenger|[b]earer|shared [t]oken' "$ROOT/bin/telex_hook.py" "$ROOT/claude-integration/hook-settings-snippet.json"
ok "hook subprocess timeout is hook_timeout(), whose default is 5s, under the snippet's 10s harness timeout" grep -q 'timeout=hook_timeout()' "$ROOT/bin/telex_hook.py"
fails "hook has no 10s subprocess timeout" grep -q 'timeout=10' "$ROOT/bin/telex_hook.py"
ok "snippet is valid JSON with telex command and status" python3 -c '
import json,sys
h=json.load(open(sys.argv[1]))["hooks"]["UserPromptSubmit"][0]["hooks"][0]
assert h["command"]=="python3 \"$HOME/telex/bin/telex_hook.py\" 2>/dev/null"
assert h["statusMessage"]=="Checking telex inbox..."
' "$ROOT/claude-integration/hook-settings-snippet.json"

# docs: no removed or renamed terms anywhere, and every named command exists
(cd "$ROOT" && grep -rniE 'agen[t]_?008|agen[t]-008|[t]ailscale|instan[t] messenger|[b]earer|share[d] token' --exclude-dir=.git --exclude=.git --exclude-dir=superpowers --exclude-dir=.superpowers . >/dev/null 2>&1)
docs_grep_rc=$?
ok "repo has no removed or renamed terms (grep finds nothing)" test "$docs_grep_rc" = "1"

docs_cmds="$(ruby -Eutf-8 -e '
valid = ARGV[0].scan(/^  telex (\w+)/).flatten + ["help"]
bad = []
ARGV[1..].each do |f|
  text = File.read(f)
  spans = text.scan(/^```[^\n]*\n(.*?)^```/m).flatten
  spans += text.gsub(/^```[^\n]*\n.*?^```/m, "").scan(/`([^`\n]+)`/).flatten
  spans.each { |s| s.scan(/\btelex[ \t]+([a-z][\w-]*)/).flatten.each { |w| bad << "#{File.basename(f)}: #{w}" unless valid.include?(w) } }
end
puts bad.uniq
' "$(tx a help 2>&1)" "$DOCS_MD" "$ROOT/claude-integration/SKILL.md" 2>&1)"
ok "every telex command named in README and SKILL.md exists in help" test -z "$docs_cmds"
codex_docs_options="$(ruby -Eutf-8 -e '
valid = ARGV.shift.scan(/--[a-z][a-z0-9-]*/).uniq
ARGV.each do |file|
  text = File.read(file)
  fence = /^[ \t]*```[^\n]*\n(.*?)^[ \t]*```/m
  examples = text.scan(fence).flatten
  examples += text.gsub(fence, "").scan(/`([^`\n]+)`/).flatten
  examples.each do |example|
    example.scan(/\btelex[ \t]+[a-z][\w-]*([^\n;|&]*)/).flatten.each do |args|
      (args.scan(/--[a-z][a-z0-9-]*/) - valid).each { |option| puts "#{file}: #{option}" }
    end
  end
end
' "$(tx a help)" "$ROOT/README.md" "$ROOT"/docs/*.md "$ROOT/claude-integration/SKILL.md" "$ROOT/codex-integration/SKILL.md" "$ROOT/CLAUDE.md" 2>&1)"
ok "README, docs, both skills and CLAUDE.md only use telex options listed in help" test -z "$codex_docs_options"
[ -n "$codex_docs_options" ] && printf '     unknown: %s\n' "$codex_docs_options"
[ -n "$docs_cmds" ] && echo "$docs_cmds" | sed 's/^/     unknown: /'
}

part_p06() {
# unreadable lines in outbox/inbox/config do not crash
fresh_machine uA >/dev/null
fresh_machine uB >/dev/null
tx uA init --peer user@host --name ua >/dev/null 2>&1
tx uB init --peer user@host --name ub >/dev/null 2>&1
printf 'garbage\n[1,2]\n' >"$T/uA/outbox.jsonl"
FAKE_SSH_MODE=down tx uA send "after-garbage" >/dev/null 2>&1
ob_list="$(tx uA outbox 2>&1)"
ok "outbox lists an unparseable line" grep -qF '(unreadable line 1)' <<<"$ob_list"
ok "outbox lists a non-object line" grep -qF '(unreadable line 2)' <<<"$ob_list"
fails "outbox listing has no backtrace" grep -qE '\.rb:[0-9]' <<<"$ob_list"
ok "outbox still lists the valid line" grep -q 'after-garbage' <<<"$ob_list"
uf_err="$(FAKE_PEER_HOME="$T/uB" tx uA flush 2>&1 >/dev/null)"
uf_rc=$?
ok "flush past unreadable lines exits 0" test "$uf_rc" = "0"
ok "flush warns for outbox line 1" grep -qxF 'telex: skipping unreadable outbox line 1' <<<"$uf_err"
ok "flush warns for outbox line 2" grep -qxF 'telex: skipping unreadable outbox line 2' <<<"$uf_err"
fails "flush has no backtrace" grep -qE '\.rb:[0-9]' <<<"$uf_err"
ok "unreadable lines do not block later messages" inbox_has uB "after-garbage"
ok "unreadable lines are kept in the outbox" test "$(outbox_lines uA)" = "2"

fresh_machine uC >/dev/null
tx uC init --peer user@host --name uc >/dev/null 2>&1
printf '%s' '{"id":"r1","from":"x","body":"first-ok"}' >"$T/r1.json"
printf '%s' '{"id":"r3","from":"x","body":"third-ok"}' >"$T/r3.json"
ingest_in uC "$T/r1.json" >/dev/null 2>&1
printf 'not json at all\n' >>"$T/uC/inbox.jsonl"
ingest_in uC "$T/r3.json" >/dev/null 2>&1
ur_err="$(tx uC recv 2>&1 >/dev/null)"
ok "recv warns about inbox line 2" grep -qxF 'telex: skipping unreadable inbox line 2' <<<"$ur_err"
fails "recv has no backtrace" grep -qE '\.rb:[0-9]' <<<"$ur_err"
ok "recv advances the cursor past the bad line" grep -q 'no new messages' <<<"$(tx uC recv 2>&1)"
ur_json="$(tx uC recv --all --json 2>/dev/null)"
ok "recv --json output is only the two valid messages" test "$(ruby -Eutf-8 -rjson -e 'puts STDIN.readlines.map { |l| JSON.parse(l)["body"] }.join(",")' <<<"$ur_json")" = "first-ok,third-ok"
printf '[1]\n' >>"$T/uC/inbox.jsonl"
ok "recv --all warns for a non-object inbox line" grep -qxF 'telex: skipping unreadable inbox line 4' <<<"$(tx uC recv --all 2>&1 >/dev/null)"

fresh_machine cfgA >/dev/null
printf '[1,2]' >"$T/cfgA/config.json"
fails "non-object config dies" tx cfgA flush
cfg_err="$(tx cfgA flush 2>&1 >/dev/null)"
ok "non-object config gives the re-run-init message" grep -qF 'is not valid JSON — re-run telex init' <<<"$cfg_err"
fails "non-object config has no backtrace" grep -qE '\.rb:[0-9]' <<<"$cfg_err"
printf 'garbage' >"$T/cfgA/config.json"
ok "unparseable config gives the re-run-init message" grep -qF 'is not valid JSON — re-run telex init' <<<"$(tx cfgA flush 2>&1 >/dev/null)"

# option parse errors die cleanly
fresh_machine opA >/dev/null
tx opA init --peer user@host --name opa >/dev/null 2>&1
for case_args in "send --bogus hi" "init --peer" "send --type nope hi" "send --to"; do
  # shellcheck disable=SC2086
  op_err="$(tx opA $case_args 2>&1 >/dev/null)"
  op_rc=$?
  ok "'telex $case_args' exits 1" test "$op_rc" = "1"
  ok "'telex $case_args' prints one telex: line" test "$(grep -c '' <<<"$op_err")" = "1" -a "$(grep -c '^telex: ' <<<"$op_err")" = "1"
  fails "'telex $case_args' has no backtrace" grep -qE '\.rb:[0-9]|OptionParser' <<<"$op_err"
done

# blank peer / --to rejected
fresh_machine blA >/dev/null
for bp in "" "   "; do
  fails "init rejects blank --peer '$bp'" tx blA init --peer "$bp" --name bl
  ok "init blank --peer '$bp' says must not be empty" grep -qF 'telex: --peer must not be empty' <<<"$(tx blA init --peer "$bp" --name bl 2>&1)"
done
fails "blank init writes no config" test -f "$T/blA/config.json"
tx blA init --peer user@host --name bl >/dev/null 2>&1
for bt in "" "   "; do
  fails "send rejects blank --to '$bt'" tx blA send --to "$bt" hi
  ok "send blank --to '$bt' says must not be empty" grep -qF 'telex: --to must not be empty' <<<"$(tx blA send --to "$bt" hi 2>&1)"
done
ok "blank --to queues nothing" test "$(outbox_lines blA)" = "0"

# empty TELEX_HOME is treated as unset
mkdir -p "$T/emptyhome/h" "$T/emptyhome/cwd"
(cd "$T/emptyhome/cwd" && HOME="$T/emptyhome/h" TELEX_HOME= "$ROOT/bin/telex" init --peer user@host --name eh >/dev/null 2>&1)
ok "empty TELEX_HOME falls back to ~/.telex" test -f "$T/emptyhome/h/.telex/config.json"
fails "empty TELEX_HOME does not write into the cwd" test -e "$T/emptyhome/cwd/config.json"
}

part_p07() {
# permissions: dir 0700, files 0600, whatever the umask
fresh_machine pmPeer >/dev/null
tx pmPeer init --peer user@host --name pmp >/dev/null 2>&1
(umask 022; tx pmA/home init --peer user@host --name pma >/dev/null 2>&1)
(umask 022; FAKE_SSH_MODE=down tx pmA/home send "perm-queued" >/dev/null 2>&1)
ok "init creates the config dir 0700" mode_is 700 "$T/pmA/home"
for f in config.json inbox.jsonl outbox.jsonl state outbox.lock; do
  ok "init/send creates $f 0600" mode_is 600 "$T/pmA/home/$f"
done
(umask 022; FAKE_PEER_HOME="$T/pmPeer" tx pmA/home flush >/dev/null 2>&1)
ok "flush leaves outbox.jsonl 0600 after the rewrite" mode_is 600 "$T/pmA/home/outbox.jsonl"
fails "flush leaves no outbox temp file" ls "$T"/pmA/home/outbox.jsonl.*
rm -f "$T/pmA/home/state"
printf '%s' '{"id":"pm1","from":"x","body":"hi"}' | tx pmA/home ingest >/dev/null 2>&1
(umask 022; tx pmA/home recv >/dev/null 2>&1)
ok "recv creates the state file 0600" mode_is 600 "$T/pmA/home/state"

(umask 022; printf '%s' '{"id":"pm2","body":"hi"}' | tx pmB/ingestonly ingest >/dev/null 2>&1)
ok "ingest creates a new config dir 0700" mode_is 700 "$T/pmB/ingestonly"
ok "ingest creates inbox.jsonl 0600" mode_is 600 "$T/pmB/ingestonly/inbox.jsonl"

mkdir -p "$T/pmC"
chmod 755 "$T/pmC"
for f in config.json inbox.jsonl outbox.jsonl state outbox.lock; do : >"$T/pmC/$f"; chmod 644 "$T/pmC/$f"; done
(umask 022; tx pmC init --peer user@host --name pmc >/dev/null 2>&1)
ok "init tightens an existing config dir to 0700" mode_is 700 "$T/pmC"
for f in config.json inbox.jsonl outbox.jsonl state outbox.lock; do
  ok "init tightens existing $f to 0600" mode_is 600 "$T/pmC/$f"
done

printf '%s' '{"id":"pm3","type":"patch","from":"x","body":"diff --git a/x b/x\n+P\n"}' | tx pmC ingest >/dev/null 2>&1
(umask 022; tx pmC recv --save-patches "$T/pmC/patches" >/dev/null 2>&1)
ok "saved patch files keep the default mode (0644 under umask 022)" mode_is 644 "$T/pmC/patches/pm3.patch"
}

part_p08() {
# control characters are neutralised in human-readable output only
fresh_machine ctA >/dev/null
tx ctA init --peer user@host --name cta >/dev/null 2>&1
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "ct1", "from" => "evil\e[2Jman", "at" => "2026-01-01T00:00:00Z", "body" => "line1\e[2Jx\nline2\tTAB\u009bC\x7fEND\r"))' "$T/ct1.json"
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "ct2", "type" => "patch", "from" => "p\e[2Jq", "body" => "diff --git a/x b/x\n+ESC\e[2J\n"))' "$T/ct2.json"
ingest_in ctA "$T/ct1.json" >/dev/null 2>&1
ingest_in ctA "$T/ct2.json" >/dev/null 2>&1
ct_out="$(tx ctA recv --all --save-patches "$T/ctA/pp" 2>&1)"
fails "recv output has no raw ESC byte" grep -qF "$ESC" <<<"$ct_out"
fails "recv output has no raw DEL byte" grep -qF $'\x7f' <<<"$ct_out"
ok "recv shows the sanitised from" grep -qF 'from @evil?[2Jman' <<<"$ct_out"
ok "recv shows the sanitised body" grep -qF 'line1?[2Jx' <<<"$ct_out"
ok "recv keeps a tab in the body" grep -qF $'line2\tTAB' <<<"$ct_out"
ok "recv sanitises the saved-patch line" grep -qF 'saved patch from @p?[2Jq' <<<"$ct_out"
ok "saved patch file keeps its raw ESC" grep -qF "$ESC" "$T/ctA/pp/ct2.patch"
ct_json="$(tx ctA recv --all --json 2>/dev/null)"
ok "recv --json keeps the raw control characters (parsed)" ruby -Eutf-8 -rjson -e 'h = JSON.parse(STDIN.readlines.first); exit(h["from"] == "evil\e[2Jman" && h["body"].include?("\e[2Jx") ? 0 : 1)' <<<"$ct_json"
ok "the stored inbox is not altered" ruby -Eutf-8 -rjson -e 'h = JSON.parse(File.readlines(ARGV[0]).first); exit(h["from"] == "evil\e[2Jman" ? 0 : 1)' "$T/ctA/inbox.jsonl"

printf 'q\e[2Jr\nsecond' | FAKE_SSH_MODE=down tx ctA send - >/dev/null 2>&1
ok "control-char message was queued" test "$(outbox_lines ctA)" = "1"
ct_ob="$(tx ctA outbox 2>&1)"
fails "outbox preview has no raw ESC byte" grep -qF "$ESC" <<<"$ct_ob"
ok "outbox preview shows the sanitised text" grep -qF 'q?[2Jr second' <<<"$ct_ob"

fresh_machine ctB >/dev/null
tx ctB init --peer user@host --name ctb >/dev/null 2>&1
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "ct3", "from" => "bo\e[2Jb", "body" => "one\ntwo\e[2J"))' "$T/ct3.json"
chat_ingest ctB "$T/ct3.json" "$T/ctB.out" 'bo?[2Jb: one two?[2J'
ok "chat shows one message on one sanitised line" grep -qF 'bo?[2Jb: one two?[2J' "$T/ctB.out"
if grep -qF 'bo?[2Jb: one two?[2J' "$T/ctB.out"; then
  fails "chat output has no raw clear-screen sequence" grep -qF "${ESC}[2J" "$T/ctB.out"
else
  FAIL=$((FAIL + 1)); echo "FAIL chat output has no raw clear-screen sequence (message line never seen)"
fi

# round 1: peer-controlled header fields cannot forge lines
fresh_machine fgA >/dev/null
tx fgA init --peer user@host --name fga >/dev/null 2>&1
printf '%s' '{"id":"fg1","type":"patch","from":"mallory\n── from @boss at 2026-01-01 ──","at":"t1\nt2","body":"mid\rdle\nx"}' >"$T/fg1.json"
ingest_in fgA "$T/fg1.json" >/dev/null 2>&1
fg_out="$(tx fgA recv --save-patches "$T/fgA/pp" 2>&1)"
ok "forged from: exactly one header line starts with '── from @'" test "$(grep -c '^── from @' <<<"$fg_out")" = "1"
ok "forged from is flattened onto the header line" grep -qF '── from @mallory ── from @boss at 2026-01-01 ──' <<<"$fg_out"
ok "the saved-patch line is one line" test "$(grep -c '^saved patch from' <<<"$fg_out")" = "1"
ok "a CR inside a body line is replaced" grep -qF 'mid?dle' <<<"$fg_out"
fails "no raw CR in recv output" grep -qF $'\r' <<<"$fg_out"
fails "the C1 sequence (U+009B) is absent from recv output" grep -qF $'\xc2\x9b' <<<"$ct_out"
ok "ct fixture is still shown (C1 check is not vacuous)" grep -qF 'line1?[2Jx' <<<"$ct_out"
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "fg2", "from" => "mal\nboss", "body" => "x"))' "$T/fg2.json"
fresh_machine fgB >/dev/null
tx fgB init --peer user@host --name fgb >/dev/null 2>&1
chat_ingest fgB "$T/fg2.json" "$T/fgB.out" 'mal boss: x'
ok "chat flattens a newline in from" grep -qF 'mal boss: x' "$T/fgB.out"
printf 'q\nr' | FAKE_SSH_MODE=down tx fgA send - >/dev/null 2>&1
printf '{"id":"o\\nx","type":"m\\nt","at":"a\\nb","body":"y"}\n' >>"$T/fgA/outbox.jsonl"
fg_ob="$(tx fgA outbox 2>&1)"
ok "outbox flattens newlines in id, type and at" grep -qF '[o x] (m t) queued at a b: y' <<<"$fg_ob"
fresh_machine fgC >/dev/null
tx fgC init --peer user@host --name fgc >/dev/null 2>&1
fg_err="$(FAKE_SSH_MODE=failctl tx fgC send "z" 2>&1 >/dev/null)"
ok "remote stderr is shown (control check is not vacuous)" grep -qF 'bo?[2Jom' <<<"$fg_err"
fails "remote stderr has no raw ESC" grep -qF "$ESC" <<<"$fg_err"
}

part_p09() {
# send --to a different peer never touches the configured peer's outbox
fresh_machine toA >/dev/null
fresh_machine toB >/dev/null
tx toA init --peer user@host --name toa >/dev/null 2>&1
tx toB init --peer user@host --name tob >/dev/null 2>&1
FAKE_SSH_MODE=down tx toA send "to-queued" >/dev/null 2>&1
ok "to-override setup: one message queued" test "$(outbox_lines toA)" = "1"
to_ov() { FAKE_SSH_MODE="$1" FAKE_PEER_HOME="$T/toB" FAKE_SSH_LOG="$T/to.log" tx toA send "${@:2}"; }
: >"$T/to.log"
ok "send --to other delivers when the peer is up" to_ov deliver --to other@host "to-new"
ok "send --to other delivers only the new message" test "$(inbox_lines toB)" = "1"
ok "send --to other made exactly one ssh call" test "$(grep -c '^ingest$' "$T/to.log")" = "1"
ok "send --to other left the queued message alone" test "$(outbox_lines toA)" = "1"
ok "the queued message is still the original" test "$(body_count toA outbox to-queued)" = "1"
to_err="$(to_ov down --to other@host "to-lost" 2>&1 >/dev/null)"
to_rc=$?
ok "send --to other with the peer down exits non-zero" test "$to_rc" != "0"
ok "send --to other failure says it was not queued" grep -qF 'telex: delivery to other@host failed — not queued (--to overrides the configured peer, and the outbox only holds messages for user@host)' <<<"$to_err"
ok "send --to other failure leaves the outbox unchanged" test "$(outbox_lines toA)" = "1"
ok "send --to the configured peer still flushes first" to_ov deliver --to user@host "to-same"
ok "send --to the configured peer delivered queued + new" test "$(inbox_lines toB)" = "3"
ok "send --to the configured peer emptied the outbox" test "$(outbox_lines toA)" = "0"
# --save-patches hardening
fresh_machine spA >/dev/null
tx spA init --peer user@host --name spa >/dev/null 2>&1
mkdir -p "$T/spA/cwd"
sp_run() { (cd "$T/spA/cwd" && TELEX_HOME="$T/spA" "$ROOT/bin/telex" "$@"); }
fails "recv --save-patches --json (no dir) dies" sp_run recv --save-patches --json
ok "recv --save-patches --json says it needs a directory" grep -qF 'telex: --save-patches needs a directory argument' <<<"$(sp_run recv --save-patches --json 2>&1)"
fails "no directory named --json is created" test -e "$T/spA/cwd/--json"
fails "recv --save-patches as the last argument dies" sp_run recv --save-patches
for n in 1 2 3; do
  case $n in 1) pid='a/b' ;; 2) pid='a?b' ;; 3) pid='a*b' ;; esac
  ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => ARGV[1], "type" => "patch", "body" => "diff --git a/x b/x\n+BODY#{ARGV[2]}\n"))' "$T/sp$n.json" "$pid" "$n"
  ingest_in spA "$T/sp$n.json" >/dev/null 2>&1
done
ok "colliding ids: recv --save-patches exits 0" sp_run recv --save-patches "$T/spA/out"
ok "first colliding patch is <id>.patch" test -f "$T/spA/out/a_b.patch"
ok "second colliding patch is <id>-2.patch" test -f "$T/spA/out/a_b-2.patch"
ok "third colliding patch is <id>-3.patch" test -f "$T/spA/out/a_b-3.patch"
ok "colliding patches keep their own bodies" test "$(cat "$T/spA/out/a_b.patch" "$T/spA/out/a_b-2.patch" "$T/spA/out/a_b-3.patch" | grep -c '^+BODY')" = "3"
ok "each colliding body is distinct" test "$(cat "$T/spA/out/"a_b*.patch | grep '^+BODY' | sort -u | wc -l | tr -d ' ')" = "3"
sp_run recv --all --save-patches "$T/spA/out" >/dev/null 2>&1
ok "re-running recv --all --save-patches is idempotent" test "$(find "$T/spA/out" -type f | wc -l | tr -d ' ')" = "3"
ok "idempotent re-run leaves the bodies unchanged" test "$(cat "$T/spA/out/"a_b*.patch | grep '^+BODY' | sort -u | wc -l | tr -d ' ')" = "3"

# send rejects a body that is not valid UTF-8
fresh_machine u8A >/dev/null
fresh_machine u8B >/dev/null
tx u8A init --peer user@host --name u8a >/dev/null 2>&1
tx u8B init --peer user@host --name u8b >/dev/null 2>&1
printf '\377\376 bad bytes\n' >"$T/bad8.patch"
u8_send() { FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/u8B" FAKE_SSH_LOG="$T/u8.log" tx u8A send "$@"; }
u8_err="$(u8_send --patch "$T/bad8.patch" 2>&1 >/dev/null)"
u8_rc=$?
ok "send --patch with invalid UTF-8 exits 1" test "$u8_rc" = "1"
ok "send --patch invalid UTF-8 gives the controlled error" grep -qxF 'telex: message is not valid UTF-8 — telex carries text only' <<<"$u8_err"
fails "send --patch invalid UTF-8 has no backtrace" grep -qE 'Error|\.rb:[0-9]' <<<"$u8_err"
u8_err2="$(printf '\377\376 bad bytes\n' | u8_send - 2>&1 >/dev/null)"
u8_rc2=$?
ok "send - with invalid UTF-8 exits 1" test "$u8_rc2" = "1"
ok "send - invalid UTF-8 gives the controlled error" grep -qxF 'telex: message is not valid UTF-8 — telex carries text only' <<<"$u8_err2"
fails "send - invalid UTF-8 has no backtrace" grep -qE 'Error|\.rb:[0-9]' <<<"$u8_err2"
fails "invalid UTF-8 sends make no ssh call" test -s "$T/u8.log"
ok "invalid UTF-8 sends queue nothing" test "$(outbox_lines u8A)" = "0"
ok "invalid UTF-8 sends reach no inbox" test "$(inbox_lines u8B)" = "0"
printf 'caf\303\251 ok\n' | u8_send - >/dev/null 2>&1
ok "valid multi-byte UTF-8 still sends" test "$(inbox_lines u8B)" = "1"
printf '\377\376\nu8-after\n' | FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/u8B" tx u8A chat >"$T/u8chat.out" 2>"$T/u8chat.err"
ok "chat skips an invalid UTF-8 line with a notice" grep -qF '  (message is not valid UTF-8 — skipped)' "$T/u8chat.out"
ok "chat still sends the next line after an invalid UTF-8 one" inbox_has u8B "u8-after"
ok "chat invalid line is not queued" test "$(outbox_lines u8A)" = "0"
fails "chat invalid UTF-8 has no backtrace" grep -qE 'Error|\.rb:[0-9]' "$T/u8chat.err"
}

part_p10() {
# round 1: non-ASCII data under the C locale
fresh_machine lcA >/dev/null
fresh_machine lcB >/dev/null
tx lcA init --peer user@host --name lca >/dev/null 2>&1
tx lcB init --peer user@host --name lcb >/dev/null 2>&1
printf '%s' '{"id":"lc1","from":"x","body":"café is open"}' >"$T/lc1.json"
lc_tx() { LANG=C LC_ALL=C tx "$@"; }
lc_tx lcA ingest <"$T/lc1.json" >/dev/null 2>&1
lc_dup="$(lc_tx lcA ingest <"$T/lc1.json" 2>/dev/null)"
ok "C locale: second non-ASCII ingest acks duplicate" grep -q '"duplicate":true' <<<"$lc_dup"
ok "C locale: duplicate non-ASCII ingest leaves one inbox line" test "$(inbox_lines lcA)" = "1"
lc_recv="$(lc_tx lcA recv 2>&1)"
ok "C locale: recv shows a non-ASCII body" grep -qF 'café is open' <<<"$lc_recv"
fails "C locale: recv does not warn unreadable" grep -q 'unreadable' <<<"$lc_recv"
printf 'naïve-first' | FAKE_SSH_MODE=down tx lcA send - >/dev/null 2>&1
FAKE_SSH_MODE=down tx lcA send "second-ascii" >/dev/null 2>&1
ok "C locale: outbox lists a non-ASCII queued message" grep -qF 'naïve-first' <<<"$(lc_tx lcA outbox 2>&1)"
fails "C locale: outbox does not call it unreadable" grep -q 'unreadable' <<<"$(lc_tx lcA outbox 2>&1)"
FAKE_PEER_HOME="$T/lcB" lc_tx lcA flush >/dev/null 2>&1
ok "C locale: flush delivered both queued messages" test "$(inbox_lines lcB)" = "2"
ok "C locale: flush kept the order" test "$(ruby -Eutf-8 -rjson -e 'puts File.readlines(ARGV[0]).map { |l| JSON.parse(l)["body"] }.join(",")' "$T/lcB/inbox.jsonl")" = "naïve-first,second-ascii"

# round 1: a half-written final inbox line is never consumed
fresh_machine hwA >/dev/null
fresh_machine hwB >/dev/null
tx hwA init --peer user@host --name hwa >/dev/null 2>&1
tx hwB init --peer user@host --name hwb >/dev/null 2>&1
for m in hwA hwB; do
  printf '%s' '{"id":"hw0","body":"first"}' | tx $m ingest >/dev/null 2>&1
  tx $m recv >/dev/null 2>&1
  printf '{"id":"hw1","from":"x","at":"t","received_at":"t","type":"message","bo' >>"$T/$m/inbox.jsonl"
done
hw_err="$(tx hwA recv 2>&1)"
fails "partial line: recv does not warn unreadable" grep -q 'unreadable' <<<"$hw_err"
ok "partial line: recv shows nothing new" grep -q 'no new messages' <<<"$hw_err"
ok "partial line: cursor stays before it" test "$(cat "$T/hwA/state")" = "1"
fails "partial line: recv --json prints nothing" test -n "$(tx hwB recv --json 2>&1)"
ok "partial line: --json leaves the cursor before it" test "$(cat "$T/hwB/state")" = "1"
for m in hwA hwB; do printf 'dy":"IMPORTANT"}\n' >>"$T/$m/inbox.jsonl"; done
ok "completed line: recv shows the message" grep -q 'IMPORTANT' <<<"$(tx hwA recv 2>&1)"
ok "completed line: recv --json shows the message" grep -q 'IMPORTANT' <<<"$(tx hwB recv --json 2>&1)"
ruby -e 'f = File.open(ARGV[0], "a"); f.flock(File::LOCK_EX); File.write(ARGV[1], "locked"); sleep 2; f.write(%({"id":"hwL","from":"x","at":"t","received_at":"t","type":"message","body":"WRITTEN-UNDER-LOCK"}\n)); f.flush; f.flock(File::LOCK_UN)' "$T/hwA/inbox.jsonl" "$T/hw.locked" &
hw_wait=0; while [ ! -f "$T/hw.locked" ] && [ "$hw_wait" -lt 100 ]; do sleep 0.1; hw_wait=$((hw_wait + 1)); done
hw_out="$(tx hwA recv --all 2>&1)"
wait
ok "recv waits for ingest's exclusive lock (sees the line written under it)" grep -q 'WRITTEN-UNDER-LOCK' <<<"$hw_out"

# round 1: only unreadable new lines count as nothing new
fresh_machine unA >/dev/null
tx unA init --peer user@host --name una >/dev/null 2>&1
echo garbage >>"$T/unA/inbox.jsonl"
un_out="$(tx unA recv 2>/dev/null)"
ok "recv with only an unreadable line says no new messages" grep -q 'no new messages' <<<"$un_out"
ok "recv past an unreadable line advances the cursor" test "$(cat "$T/unA/state")" = "1"
echo garbage >>"$T/unA/inbox.jsonl"
ok "watch with only unreadable lines says nothing new" grep -q 'nothing new' <<<"$(tx unA watch 2>/dev/null)"
fails "watch with only unreadable lines does not say new messages" grep -q 'new messages above' <<<"$(echo garbage >>"$T/unA/inbox.jsonl"; tx unA watch 2>/dev/null)"
fails "recv --json with only unreadable lines prints nothing" test -n "$(echo garbage >>"$T/unA/inbox.jsonl"; tx unA recv --json 2>/dev/null)"

# round 1: recv rejects unknown options
for ra in "--bogus" "--sav-patches d"; do
  # shellcheck disable=SC2086
  rb_err="$(tx unA recv $ra 2>&1 >/dev/null)"
  rb_rc=$?
  ok "recv $ra exits 1" test "$rb_rc" = "1"
  ok "recv $ra prints one telex: line" test "$(grep -c '^telex: ' <<<"$rb_err")" = "1" -a "$(grep -c '' <<<"$rb_err")" = "1"
done
fails "recv --save-patches -x dies" tx unA recv --save-patches -x
}

part_p11() {
# round 1: patch filenames: long ids, symlinks, blank ids
fresh_machine pfA >/dev/null
tx pfA init --peer user@host --name pfa >/dev/null 2>&1
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "a" * 300, "type" => "patch", "body" => "diff long\n"))' "$T/pf1.json"
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "after", "body" => "after-long"))' "$T/pf2.json"
ingest_in pfA "$T/pf1.json" >/dev/null 2>&1
ingest_in pfA "$T/pf2.json" >/dev/null 2>&1
pf_out="$(tx pfA recv --save-patches "$T/pfA/out" 2>&1)"
pf_rc=$?
ok "long id: recv --save-patches exits 0" test "$pf_rc" = "0"
fails "long id: no backtrace" grep -qE '\.rb:[0-9]|ENAMETOOLONG' <<<"$pf_out"
ok "long id: later message is still shown" grep -q 'after-long' <<<"$pf_out"
ok "long id: cursor advanced" test "$(cat "$T/pfA/state")" = "2"
ok "long id: file is 64 chars + - + 12 hex" test "$(ls "$T/pfA/out" | grep -cE '^a{64}-[0-9a-f]{12}\.patch$')" = "1"
tx pfA recv --all --save-patches "$T/pfA/out" >/dev/null 2>&1
ok "long id: re-run is idempotent" test "$(find "$T/pfA/out" -type f | wc -l | tr -d ' ')" = "1"

fresh_machine pfB >/dev/null
tx pfB init --peer user@host --name pfb >/dev/null 2>&1
mkdir -p "$T/pfB/out"
ln -s "$T/pfB/victim" "$T/pfB/out/evil.patch"
printf 'ORIGINAL' >"$T/pfB/keep"
ln -s "$T/pfB/keep" "$T/pfB/out/kept.patch"
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "evil", "type" => "patch", "body" => "PEER CONTENT\n"))' "$T/pf3.json"
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "kept", "type" => "patch", "body" => "PEER KEPT\n"))' "$T/pf4.json"
ingest_in pfB "$T/pf3.json" >/dev/null 2>&1
ingest_in pfB "$T/pf4.json" >/dev/null 2>&1
ok "symlinks in the save dir: recv exits 0" tx pfB recv --save-patches "$T/pfB/out"
fails "dangling symlink target is not created" test -e "$T/pfB/victim"
ok "dangling symlink: patch saved as -2" test "$(cat "$T/pfB/out/evil-2.patch" 2>/dev/null)" = "PEER CONTENT"
ok "symlink to an existing file leaves it unchanged" test "$(cat "$T/pfB/keep")" = "ORIGINAL"
ok "symlink to an existing file: patch saved as -2" test "$(cat "$T/pfB/out/kept-2.patch" 2>/dev/null)" = "PEER KEPT"
tx pfB recv --all --save-patches "$T/pfB/out" >/dev/null 2>&1
ok "symlink case re-run is idempotent" test "$(find "$T/pfB/out" -type f | wc -l | tr -d ' ')" = "2"

fresh_machine pfC >/dev/null
tx pfC init --peer user@host --name pfc >/dev/null 2>&1
mkdir -p "$T/pfC/out/dirname.patch" "$T/pfC/ro"
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "dirname", "type" => "patch", "body" => "DIRCASE\n"))' "$T/pf5.json"
ingest_in pfC "$T/pf5.json" >/dev/null 2>&1
ok "a directory at the patch name: recv exits 0" tx pfC recv --save-patches "$T/pfC/out"
ok "a directory at the patch name: saved as -2" test "$(cat "$T/pfC/out/dirname-2.patch" 2>/dev/null)" = "DIRCASE"
chmod 555 "$T/pfC/ro"
tx pfC recv --all --save-patches "$T/pfC/ro" >/dev/null 2>&1
pf_ro_err="$(tx pfC recv --all --save-patches "$T/pfC/ro" 2>&1 >/dev/null)"
pf_ro_rc=$?
pf_ro_out="$(tx pfC recv --all --save-patches "$T/pfC/ro" 2>/dev/null)"
chmod 755 "$T/pfC/ro"
ok "unwritable save dir: recv still exits 0" test "$pf_ro_rc" = "0"
ok "unwritable save dir: warns could not save patch [id]" grep -q '^telex: could not save patch \[dirname\]: ' <<<"$pf_ro_err"
ok "unwritable save dir: message is still displayed" grep -q 'DIRCASE' <<<"$pf_ro_out"
fails "unwritable save dir: no backtrace" grep -qE '\.rb:[0-9]' <<<"$pf_ro_err"

fresh_machine idA >/dev/null
tx idA init --peer user@host --name ida >/dev/null 2>&1
printf '%s' '{"id":"","body":"blank-1"}' | tx idA ingest >/dev/null 2>&1
printf '%s' '{"id":"","body":"blank-2"}' | tx idA ingest >/dev/null 2>&1
printf '%s' '{"id":"   ","body":"blank-3"}' | tx idA ingest >/dev/null 2>&1
printf '%s' '{"id":123,"body":"int-id"}' | tx idA ingest >/dev/null 2>&1
ok "blank and non-string ids are not de-duped against each other" test "$(inbox_lines idA)" = "4"
ok "ingest replaced them with non-blank string ids" ruby -Eutf-8 -rjson -e 'ids = File.readlines(ARGV[0]).map { |l| JSON.parse(l)["id"] }; exit(ids.all? { |i| i.is_a?(String) && !i.strip.empty? } && ids.uniq.size == 4 ? 0 : 1)' "$T/idA/inbox.jsonl"
printf '%s\n' '{"id":"","type":"patch","from":"x","body":"HASHNAMED\n"}' >>"$T/idA/inbox.jsonl"
tx idA recv --all --save-patches "$T/idA/out" >/dev/null 2>&1
tx idA recv --all --save-patches "$T/idA/out" >/dev/null 2>&1
ok "empty stored id: patch named by 16 hex of the body hash, once" test "$(ls "$T/idA/out" | grep -cE '^[0-9a-f]{16}\.patch$')" = "1"
ok "empty stored id: re-run is idempotent" test "$(ls "$T/idA/out" | wc -l | tr -d ' ')" = "1"
}

part_p12() {
# round 1: config shape is validated; --peer / --to are trimmed
fresh_machine cvA >/dev/null
cfg_invalid() {
  local out rc
  out="$(tx cvA "$@" 2>&1 >/dev/null)"
  rc=$?
  [ "$rc" = "1" ] && [ "$(grep -c '' <<<"$out")" = "1" ] && grep -q "^telex: config $T/cvA/config.json is invalid (.*) — re-run telex init\$" <<<"$out"
}
for cv in '{}' '{"peer":""}' '{"peer":"  "}' '{"peer":5}' '{"peer":"a","ssh_opts":"x"}' '{"peer":"a","ssh_opts":[1]}' '{"peer":"a","remote_cmd":""}' '{"peer":"a","remote_cmd":3}' '{"peer":"a","name":5}'; do
  printf '%s' "$cv" >"$T/cvA/config.json"
  ok "config $cv: send is rejected cleanly" cfg_invalid send hi
  ok "config $cv: flush is rejected cleanly" cfg_invalid flush
  ok "config $cv: watch is rejected cleanly" cfg_invalid watch
done
printf '%s' '{"peer":"a","name":"n","remote_cmd":"telex","ssh_opts":["-i","k"],"extra":1}' >"$T/cvA/config.json"
ok "a valid config is accepted" tx cvA outbox
fresh_machine cvB >/dev/null
tx cvB init --peer "  user@host  " --name cvb >/dev/null 2>&1
ok "init trims --peer before storing" test "$(json_get "$T/cvB/config.json" peer)" = "user@host"
FAKE_SSH_MODE=down tx cvB send "trim-queued" >/dev/null 2>&1
fresh_machine cvC >/dev/null
tx cvC init --peer user@host --name cvc >/dev/null 2>&1
ok "send --to 'user@host ' equals the configured peer (flushes the outbox first)" env FAKE_PEER_HOME="$T/cvC" FAKE_SSH_MODE=deliver TELEX_HOME="$T/cvB" TELEX_SSH="$ROOT/test/fake_ssh" "$ROOT/bin/telex" send --to "user@host " "trim-new"
ok "trimmed --to flushed the queued message and sent the new one" test "$(inbox_lines cvC)" = "2"
ok "trimmed --to left the outbox empty" test "$(outbox_lines cvB)" = "0"
}

part_p13() {
# round 2
# N1: a FIFO at the patch name must not hang recv
fresh_machine fiA >/dev/null
tx fiA init --peer user@host --name fia >/dev/null 2>&1
mkdir -p "$T/fiA/out"
mkfifo "$T/fiA/out/fifo1.patch"
printf '%s' '{"id":"fifo1","type":"patch","body":"FIFOCASE\n"}' | tx fiA ingest >/dev/null 2>&1
tx fiA recv --save-patches "$T/fiA/out" >"$T/fiA.out" 2>&1 &
fi_pid=$!
fi_i=0; while kill -0 "$fi_pid" 2>/dev/null && [ "$fi_i" -lt 100 ]; do sleep 0.1; fi_i=$((fi_i + 1)); done
if kill -0 "$fi_pid" 2>/dev/null; then
  pkill -KILL -P "$fi_pid" 2>/dev/null; kill -KILL "$fi_pid" 2>/dev/null
  FAIL=$((FAIL + 1)); echo "FAIL recv --save-patches hung on a FIFO at the patch name (killed after 10 s)"
else
  wait "$fi_pid"; fi_rc=$?
  PASS=$((PASS + 1)); echo "ok   recv --save-patches does not hang on a FIFO"
  ok "FIFO case exits 0" test "$fi_rc" = "0"
fi
ok "FIFO case: patch saved as -2" test "$(cat "$T/fiA/out/fifo1-2.patch" 2>/dev/null)" = "FIFOCASE"
ok "FIFO case: cursor advanced" test "$(cat "$T/fiA/state")" = "1"

# N2: init rejects a blank --remote-cmd and writes nothing
fresh_machine rcA >/dev/null
tx rcA init --peer user@host --name rca >/dev/null 2>&1
rc_before="$(cksum <"$T/rcA/config.json")"
for rv in "" "   "; do
  rc_err="$(tx rcA init --peer other@host --remote-cmd "$rv" 2>&1 >/dev/null)"
  rc_rc=$?
  ok "init --remote-cmd '$rv' exits 1" test "$rc_rc" = "1"
  ok "init --remote-cmd '$rv' names the option on one line" test "$(grep -c '^telex: .*--remote-cmd' <<<"$rc_err")" = "1" -a "$(grep -c '' <<<"$rc_err")" = "1"
done
ok "failed init leaves the existing config untouched" test "$(cksum <"$T/rcA/config.json")" = "$rc_before"
fresh_machine rcB >/dev/null
fails "failed init on a fresh dir" tx rcB init --peer user@host --remote-cmd ""
fails "failed init writes no config" test -f "$T/rcB/config.json"

# N3: a torn inbox tail does not swallow the next message
fresh_machine tnA >/dev/null
tx tnA init --peer user@host --name tna >/dev/null 2>&1
printf '{"id":"torn","from":"x","bo' >>"$T/tnA/inbox.jsonl"
printf '%s' '{"id":"tn1","from":"x","body":"AFTER-TORN"}' | tx tnA ingest >/dev/null 2>&1
tn_all="$(tx tnA recv --all 2>&1)"
ok "message ingested after a torn tail is shown" grep -q 'AFTER-TORN' <<<"$tn_all"
ok "the torn fragment is reported unreadable once" test "$(grep -c 'skipping unreadable inbox line' <<<"$tn_all")" = "1"

# N4: recv argument gaps
fresh_machine raA >/dev/null
tx raA init --peer user@host --name raa >/dev/null 2>&1
for sa in "" "   "; do
  ra_err="$(cd "$T/raA" && TELEX_HOME="$T/raA" "$ROOT/bin/telex" recv --save-patches "$sa" 2>&1 >/dev/null)"
  ok "recv --save-patches '$sa' dies with the directory message" grep -qxF 'telex: --save-patches needs a directory argument' <<<"$ra_err"
done
ra_err="$(tx raA recv foo bar 2>&1 >/dev/null)"
ok "recv with positional arguments dies" grep -qxF 'telex: recv takes no arguments (got: foo bar)' <<<"$ra_err"
printf '%s' '{"id":"ra1","type":"patch","body":"EQFORM\n"}' | tx raA ingest >/dev/null 2>&1
ok "recv --save-patches=DIR works" tx raA recv --save-patches="$T/raA/eq"
ok "recv --save-patches=DIR saved the patch" test "$(cat "$T/raA/eq/ra1.patch" 2>/dev/null)" = "EQFORM"
fails "recv --save-patches= (empty) dies" tx raA recv --save-patches=
touch "$T/raA/afile"
ra_err="$(tx raA recv --save-patches "$T/raA/afile/sub" 2>&1 >/dev/null)"
ok "uncreatable save dir is a one-line die" test "$(grep -c '' <<<"$ra_err")" = "1" -a "$(grep -c '^telex: ' <<<"$ra_err")" = "1"
ok "watch still works" tx raA watch

# N5: unreadable inbox
if [ "$(id -u)" != "0" ]; then
  fresh_machine ioA >/dev/null
  tx ioA init --peer user@host --name ioa >/dev/null 2>&1
  chmod 000 "$T/ioA/inbox.jsonl"
  io_err="$(tx ioA recv 2>&1 >/dev/null)"
  io_rc=$?
  chmod 600 "$T/ioA/inbox.jsonl"
  ok "unreadable inbox: recv exits 1" test "$io_rc" = "1"
  ok "unreadable inbox: one-line cannot read message" test "$(grep -c '^telex: cannot read inbox ' <<<"$io_err")" = "1" -a "$(grep -c '' <<<"$io_err")" = "1"
  chmod 000 "$T/ioA/inbox.jsonl"
  io_werr="$(tx ioA watch 2>&1 >/dev/null)"
  io_wrc=$?
  chmod 600 "$T/ioA/inbox.jsonl"
  ok "unreadable inbox: watch exits 1" test "$io_wrc" = "1"
  ok "unreadable inbox: watch prints the one-line cannot read error" test "$(grep -c '^telex: cannot read inbox ' <<<"$io_werr")" = "1" -a "$(grep -c '' <<<"$io_werr")" = "1"
  fresh_machine ioB >/dev/null
  tx ioB init --peer user@host --name iob >/dev/null 2>&1
  printf '%s' '{"id":"io1","from":"x","body":"POST-CHMOD"}' >"$T/io1.json"
  { wait_for "$T/ioB.out" 'telex chat: talking to'; chmod 000 "$T/ioB/inbox.jsonl"; sleep 2.5; chmod 600 "$T/ioB/inbox.jsonl"; ingest_in ioB "$T/io1.json" >/dev/null 2>&1; wait_for "$T/ioB.out" 'x: POST-CHMOD'; echo /quit; } | tx ioB chat >"$T/ioB.out" 2>&1
  chmod 600 "$T/ioB/inbox.jsonl"
  ok "chat tailer survives an unreadable inbox and shows the next message" grep -qF 'x: POST-CHMOD' "$T/ioB.out"
  fails "chat tailer prints no backtrace for an unreadable inbox" grep -qE '\.rb:[0-9]|Errno' "$T/ioB.out"
fi
}

part_p14() {
# round 3
fresh_machine ddA >/dev/null
tx ddA init --peer user@host --name dda >/dev/null 2>&1
dd_err="$(tx ddA recv -- 2>&1 >/dev/null)"; dd_rc=$?
ok "recv -- behaves like recv (exit 0)" test "$dd_rc" = "0"
fails "recv -- has no optparse backtrace" grep -q 'optparse.rb' <<<"$dd_err"
dd_err="$(tx ddA recv --all -- 2>&1 >/dev/null)"; dd_rc=$?
ok "recv --all -- behaves like recv --all (exit 0)" test "$dd_rc" = "0"
fails "recv --all -- has no odd error" grep -q 'invalid option' <<<"$dd_err"
dd_err="$(tx ddA recv -- --all 2>&1 >/dev/null)"; dd_rc=$?
ok "recv -- --all exits 1" test "$dd_rc" = "1"
ok "recv -- --all says it takes no arguments" grep -qxF 'telex: recv takes no arguments (got: --all)' <<<"$dd_err"
fails "recv -- --all has no optparse backtrace" grep -q 'optparse.rb' <<<"$dd_err"
for combo in "--save-patches=$T/ddA/o1 --save-patches $T/ddA/o2" "--save-patches $T/ddA/o1 --save-patches=$T/ddA/o2" "--save-patches $T/ddA/o1 --save-patches $T/ddA/o2"; do
  # shellcheck disable=SC2086
  dd_err="$(tx ddA recv $combo 2>&1 >/dev/null)"; dd_rc=$?
  ok "repeated --save-patches exits 1 ($(sed "s#$T/ddA/##g" <<<"$combo"))" test "$dd_rc" = "1"
  ok "repeated --save-patches says so ($(sed "s#$T/ddA/##g" <<<"$combo"))" grep -qxF 'telex: --save-patches given more than once' <<<"$dd_err"
done
fails "repeated --save-patches creates no directory" test -e "$T/ddA/o1" -o -e "$T/ddA/o2"
fails "recv --save-patches=-x dies" tx ddA recv --save-patches=-x
}

part_p15() {
# ---- P1: exact options, --opt=value, bare --, --help everywhere
fresh_machine xoA >/dev/null
fresh_machine xoB >/dev/null
tx xoA init --peer user@host --name xoa >/dev/null 2>&1
tx xoB init --peer user@host --name xob >/dev/null 2>&1
xo_one_line() { # CMD...: exits 1 with exactly one "telex: " line on stderr, no backtrace
  local out rc
  out="$(tx xoA "$@" 2>&1 >/dev/null </dev/null)"
  rc=$?
  [ "$rc" = "1" ] && [ "$(grep -c '' <<<"$out")" = "1" ] && grep -q '^telex: ' <<<"$out" && ! grep -qE '\.rb:[0-9]|OptionParser' <<<"$out"
}
ok "init rejects an abbreviated --pe" xo_one_line init --pe x@y
ok "init --pe names the option" grep -qxF 'telex: invalid option: --pe' <<<"$(tx xoA init --pe x@y 2>&1)"
ok "init rejects an abbreviated --na" xo_one_line init --peer x@y --na n
ok "init rejects an unknown option" xo_one_line init --peer x@y --bogus
ok "send rejects an abbreviated --ty" xo_one_line send --ty patch hi
ok "send rejects an abbreviated --pat" xo_one_line send --pat /dev/null
ok "send rejects an abbreviated --di" xo_one_line send --di
ok "send rejects an abbreviated --t" xo_one_line send --t x hi
ok "send rejects a short option" xo_one_line send -x hi
ok "recv still rejects an abbreviated --al" xo_one_line recv --al
ok "send --version is an invalid option" grep -qxF 'telex: invalid option: --version' <<<"$(tx xoA send --version 2>&1)"
ok "init --version is an invalid option" xo_one_line init --version
ok "recv --version is an invalid option" xo_one_line recv --version
ok "flush --version is a one-line error" xo_one_line flush --version
ok "flush --version says flush takes no arguments" grep -qxF 'telex: flush takes no arguments (got: --version)' <<<"$(tx xoA flush --version 2>&1)"
ok "send --all=1 style: a flag with a value is rejected" xo_one_line recv --all=1
ok "send --type nope is still one clean line" xo_one_line send --type nope hi
ok "init --peer with no value is one clean line" xo_one_line init --peer

# --opt=value for init and send
fresh_machine xoC >/dev/null
tx xoC init --peer=a@b --name=carol --remote-cmd=/x/telex --ssh-opt=-i --ssh-opt=/k/key >/dev/null 2>&1
ok "init --peer=VALUE stores the peer" test "$(json_get "$T/xoC/config.json" peer 2>/dev/null)" = "a@b"
ok "init --name=VALUE stores the name" test "$(json_get "$T/xoC/config.json" name 2>/dev/null)" = "carol"
ok "init --remote-cmd=VALUE stores it" test "$(json_get "$T/xoC/config.json" remote_cmd 2>/dev/null)" = "/x/telex"
ok "init --ssh-opt=VALUE is repeatable" test "$(ruby -Eutf-8 -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["ssh_opts"].join(",")' "$T/xoC/config.json")" = "-i,/k/key"
ok "init --peer VALUE (separate argument) still works" tx xoC init --peer d@e --name x
ok "init accepts a dash-led value after a space" test "$(tx xoC init --peer d@e --ssh-opt -i >/dev/null 2>&1; ruby -Eutf-8 -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["ssh_opts"].join(",")' "$T/xoC/config.json")" = "-i"
export FAKE_PEER_HOME="$T/xoB"
export FAKE_SSH_LOG="$T/xo.log"
: >"$FAKE_SSH_LOG"
ok "send --to=HOST delivers" tx xoA send --to=other@host "eq-to"
ok "send --to=HOST uses HOST after --" test "$(grep -x -A1 -e '--' "$FAKE_SSH_LOG" | tail -1)" = "other@host"
unset FAKE_SSH_LOG
ok "send --type=prompt delivers" tx xoA send --type=prompt "eq-type"
ok "send --type=prompt sets the type" test "$(ruby -Eutf-8 -rjson -e 'puts JSON.parse(File.readlines(ARGV[0]).last)["type"]' "$T/xoB/inbox.jsonl")" = "prompt"
printf 'diff --git a/x b/x\n+eq\n' >"$T/xo.patch"
ok "send --patch=FILE delivers" tx xoA send --patch="$T/xo.patch"
ok "send --patch=FILE sets type patch" test "$(ruby -Eutf-8 -rjson -e 'puts JSON.parse(File.readlines(ARGV[0]).last)["type"]' "$T/xoB/inbox.jsonl")" = "patch"
ok "send --to= (empty) is rejected as empty" grep -qxF 'telex: --to must not be empty' <<<"$(tx xoA send --to= hi 2>&1)"

# bare -- ends the options in send
b0="$(inbox_lines xoB)"
ok "send -- TEXT delivers dash-led text" tx xoA send -- "-starts-with-dash"
ok "send -- TEXT sent exactly that text" inbox_has xoB "-starts-with-dash"
ok "send -- TEXT added one line" test "$(inbox_lines xoB)" = "$((b0 + 1))"
ok "send --type prompt -- --x joins the rest as text" tx xoA send --type prompt -- --not-an-option "and more"
ok "send -- joined its words" inbox_has xoB "--not-an-option and more"
ok "send - after -- still means stdin" bash -c 'printf "stdin-after-dashdash" | TELEX_HOME="$1" TELEX_SSH="$2" "$3" send -- -' _ "$T/xoA" "$ROOT/test/fake_ssh" "$ROOT/bin/telex"
ok "send -- - read stdin" inbox_has xoB "stdin-after-dashdash"
ok "send - (no --) still means stdin" bash -c 'printf "plain-stdin" | TELEX_HOME="$1" TELEX_SSH="$2" "$3" send -' _ "$T/xoA" "$ROOT/test/fake_ssh" "$ROOT/bin/telex"
ok "send - read stdin" inbox_has xoB "plain-stdin"
ok "init -- ends options" tx xoC init --peer d@e --
unset FAKE_PEER_HOME

# -h / --help on every subcommand: usage, exit 0, nothing else happens
fresh_machine hpA >/dev/null
hp_usage="$(tx hpA help 2>&1)"
for hc in init send recv flush outbox watch chat ingest; do
  for hf in -h --help; do
    hp_out="$(printf '%s' '{"id":"hp1","body":"must-not-ingest"}' | tx hpA $hc $hf 2>"$T/hp.err")"
    hp_rc=$?
    ok "$hc $hf exits 0" test "$hp_rc" = "0"
    ok "$hc $hf prints the main usage" test "$hp_out" = "$hp_usage"
    ok "$hc $hf prints nothing on stderr" test ! -s "$T/hp.err"
  done
done
ok "help on an uninitialised machine wrote nothing" test -z "$(ls "$T/hpA")"
ok "send --help is not optparse's banner" grep -q '^Usage:' <<<"$(tx hpA send --help 2>&1)"
ok "send --help after other options is an invalid option (help is the first argument only)" grep -q '^telex: invalid option: --help' <<<"$(tx hpA send --type prompt --help 2>&1)"
ok "send -- --help sends --help as text" env FAKE_PEER_HOME="$T/xoB" TELEX_HOME="$T/xoA" TELEX_SSH="$ROOT/test/fake_ssh" "$ROOT/bin/telex" send -- --help
ok "send -- --help delivered the text" inbox_has xoB "--help"
ok "recv -- --help takes no arguments" grep -qxF 'telex: recv takes no arguments (got: --help)' <<<"$(tx xoA recv -- --help 2>&1)"

# commands without options or arguments
for nc in flush outbox watch chat ingest; do
  ok "$nc with an argument is one clean line" xo_one_line $nc extra
  ok "$nc names the argument" grep -qxF "telex: $nc takes no arguments (got: extra)" <<<"$(tx xoA $nc extra 2>&1 </dev/null)"
  ok "$nc --bogus is the same error" grep -qxF "telex: $nc takes no arguments (got: --bogus)" <<<"$(tx xoA $nc --bogus 2>&1 </dev/null)"
  ok "$nc with two arguments lists both" grep -qxF "telex: $nc takes no arguments (got: a b)" <<<"$(tx xoA $nc a b 2>&1 </dev/null)"
done
ok "chat with an argument does not start the REPL" test -z "$(tx xoA chat x 2>&1 </dev/null | grep 'talking to')"
ok "ingest with an argument ingests nothing" test "$(printf '%s' '{"id":"na1","body":"x"}' | tx xoA ingest extra >/dev/null 2>&1; inbox_lines xoA)" = "0"
ok "plain ingest still works" bash -c 'printf "%s" "{\"id\":\"na2\",\"body\":\"x\"}" | TELEX_HOME="$1" "$2" ingest' _ "$T/xoA" "$ROOT/bin/telex"
ok "watch still works with no arguments" tx xoA watch
fails "chat with an argument prints no bye" grep -q 'bye' <<<"$(tx xoA chat x 2>&1 </dev/null)"
fails "chat --help prints no bye" grep -q 'bye' <<<"$(tx xoA chat --help 2>&1 </dev/null)"
}

part_p16() {
# ---- P2: the recv cursor is locked (state.lock)
fresh_machine slA >/dev/null
tx slA init --peer user@host --name sla >/dev/null 2>&1
printf '%s' '{"id":"sl0","body":"first"}' | tx slA ingest >/dev/null 2>&1
tx slA recv >/dev/null 2>&1
ok "recv creates state.lock 0600" mode_is 600 "$T/slA/state.lock"
rm -f "$T/slA/state.lock"
(umask 022; tx slA recv --all >/dev/null 2>&1)
fails "recv --all does not touch state.lock" test -e "$T/slA/state.lock"

# deterministic: while another process holds state.lock, recv (all modes) waits
printf '%s' '{"id":"sl1","body":"sl-unread"}' | tx slA ingest >/dev/null 2>&1
rm -f "$T/sl.held" "$T/sl.go"
# the holder lets go when told to (bounded at 60 s), not after a guessed delay
ruby -e 'f = File.open(ARGV[0], File::RDWR | File::CREAT, 0o600); f.flock(File::LOCK_EX); File.write(ARGV[1], "held"); 600.times { break if File.exist?(ARGV[2]); sleep 0.1 }; f.flock(File::LOCK_UN)' "$T/slA/state.lock" "$T/sl.held" "$T/sl.go" &
sl_holder=$!
wait_for "$T/sl.held" held
tx slA recv >"$T/sl.out1" 2>&1 &
sl_p1=$!
tx slA recv --all --json >"$T/sl.out2" 2>&1 &
sl_p2=$!
wait_for "$T/sl.out2" sl-unread 300 # recv --all has shown its messages
for _ in $(seq 300); do kill -0 "$sl_p2" 2>/dev/null || break; sleep 0.1; done
ok "recv waits while state.lock is held" kill -0 "$sl_p1"
fails "recv --all does not wait for state.lock" kill -0 "$sl_p2"
ok "recv --all showed its messages while the lock was held" grep -q 'sl-unread' "$T/sl.out2"
ok "plain recv showed nothing while the lock was held" test ! -s "$T/sl.out1"
: >"$T/sl.go"
wait "$sl_holder" "$sl_p1" "$sl_p2"
ok "recv ran after the lock was released" grep -q 'sl-unread' "$T/sl.out1"

# concurrent recvs never show a message twice (several rounds, three at once)
fresh_machine sl2 >/dev/null
tx sl2 init --peer user@host --name sl2 >/dev/null 2>&1
sl_dups=0
sl_lost=0
for round in 1 2 3 4 5 6; do
  ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], (1..400).map { |i| JSON.generate("id" => "r#{ARGV[1]}-#{i}", "from" => "x", "body" => "body #{i}") + "\n" }.join)' "$T/sl2/inbox.jsonl" "$round"
  printf 0 >"$T/sl2/state"
  for k in 1 2 3; do tx sl2 recv --json >"$T/sl2.out$k" 2>&1 & done
  wait
  shown="$(cat "$T/sl2.out1" "$T/sl2.out2" "$T/sl2.out3" | ruby -Eutf-8 -rjson -e 'ids = STDIN.readlines.map { |l| JSON.parse(l)["id"] }; puts "#{ids.size - ids.uniq.size} #{400 - ids.uniq.size}"')"
  [ "${shown% *}" = "0" ] || sl_dups=$((sl_dups + 1))
  [ "${shown#* }" = "0" ] || sl_lost=$((sl_lost + 1))
done
ok "6 rounds of 3 concurrent recvs: no message shown twice" test "$sl_dups" = "0"
ok "6 rounds of 3 concurrent recvs: every message shown once" test "$sl_lost" = "0"
ok "the cursor ends at the line count" test "$(cat "$T/sl2/state")" = "400"
}

part_p17() {
# ---- P3: one flusher at a time (flush.lock)
# no_overlap LOG: no envelope id has a second "start" before its "end"
no_overlap() {
  ruby -e 'open = {}; bad = 0
    File.readlines(ARGV[0]).each do |l|
      kind, id = l.split
      if kind == "start" then bad += 1 if open[id]; open[id] = true else open.delete(id) end
    end
    exit(bad.zero? ? 0 : 1)' "$1"
}
fresh_machine flA >/dev/null
fresh_machine flB >/dev/null
tx flA init --peer user@host --name fla >/dev/null 2>&1
tx flB init --peer user@host --name flb >/dev/null 2>&1
export FAKE_PEER_HOME="$T/flB"
FAL="$T/fl.attempts"
# The holder's ssh waits for fl.gate, which each case opens only after the
# other process has done its part: nothing depends on how fast a process starts.
: >"$FAL"
FAKE_SSH_MODE=down tx flA send "fl-m1" >/dev/null 2>&1
FAKE_SSH_MODE=down tx flA send "fl-m2" >/dev/null 2>&1
ok "flush.lock case: two messages queued" test "$(outbox_lines flA)" = "2"
rm -f "$T/fl.gate"
FAKE_SSH_ATTEMPT_LOG="$FAL" FAKE_SSH_MODE=slow FAKE_SSH_GATE="$T/fl.gate" tx flA flush >"$T/fl.bg" 2>&1 &
fl_bg=$!
wait_for "$FAL" start
fl2_out="$(FAKE_SSH_ATTEMPT_LOG="$FAL" tx flA flush 2>&1)"
fl2_rc=$?
ok "a busy flush exits 0" test "$fl2_rc" = "0"
ok "a busy flush says another process is flushing" test "$fl2_out" = "telex flush: another telex process is flushing the outbox"
ok "the first flush was still running when the second returned" kill -0 "$fl_bg"
fl3_err="$(FAKE_SSH_ATTEMPT_LOG="$FAL" tx flA send "fl-m3" 2>&1 >/dev/null)"
fl3_rc=$?
ok "a send during a flush exits 0" test "$fl3_rc" = "0"
ok "a send during a flush warns it was queued" grep -q 'queued' <<<"$fl3_err"
ok "the queued warning gives the reason" grep -qF 'another telex process is flushing the outbox' <<<"$fl3_err"
ok "the send did not deliver directly" test "$(body_count flB inbox fl-m3)" = "0"
ok "the send queued its message" test "$(body_count flA outbox fl-m3)" = "1"
: >"$T/fl.gate"
wait "$fl_bg"
ok "the background flush finished cleanly, draining the message queued meanwhile" test "$(grep -c '^flushed queued' "$T/fl.bg")" = "3"
tx flA flush >/dev/null 2>&1
ok "after a final flush the outbox is empty" test "$(outbox_lines flA)" = "0"
ok "the peer got each message exactly once, in order" test "$(ruby -Eutf-8 -rjson -e 'puts File.readlines(ARGV[0]).map { |l| JSON.parse(l)["body"] }.join(",")' "$T/flB/inbox.jsonl")" = "fl-m1,fl-m2,fl-m3"
ok "no envelope id was in flight twice at once" no_overlap "$FAL"
ok "flush.lock is 0600" mode_is 600 "$T/flA/flush.lock"

# watch skips its flush when the lock is busy, and still checks the inbox
FAKE_SSH_MODE=down tx flA send "fl-m4" >/dev/null 2>&1
: >"$FAL"
rm -f "$T/fl.gate"
FAKE_SSH_ATTEMPT_LOG="$FAL" FAKE_SSH_MODE=slow FAKE_SSH_GATE="$T/fl.gate" tx flA flush >"$T/fl.bg" 2>&1 &
fl_bg=$!
wait_for "$FAL" start
printf '%s' '{"id":"flw1","from":"x","body":"fl-watch-inbound"}' | tx flA ingest >/dev/null 2>&1
flw_out="$(FAKE_SSH_ATTEMPT_LOG="$FAL" tx flA watch 2>&1)"
flw_rc=$?
ok "watch with a busy flush lock exits 0" test "$flw_rc" = "0"
ok "watch with a busy flush lock still checks the inbox" grep -q 'fl-watch-inbound' <<<"$flw_out"
fails "watch with a busy flush lock does not flush" grep -q 'flushed' <<<"$flw_out"
ok "watch with a busy flush lock says new messages" grep -q 'new messages above' <<<"$flw_out"
: >"$T/fl.gate"
wait "$fl_bg"
ok "no id in flight twice with watch" no_overlap "$FAL"
ok "watch left m4 for the real flusher" test "$(body_count flB inbox fl-m4)" = "1"

# chat queues instead of overtaking while the lock is busy
FAKE_SSH_MODE=down tx flA send "fl-m5" >/dev/null 2>&1
: >"$FAL"
rm -f "$T/fl.gate"
FAKE_SSH_ATTEMPT_LOG="$FAL" FAKE_SSH_MODE=slow FAKE_SSH_GATE="$T/fl.gate" tx flA flush >"$T/fl.bg" 2>&1 &
fl_bg=$!
wait_for "$FAL" start
flc_out="$(printf 'fl-chat-line\n' | FAKE_SSH_ATTEMPT_LOG="$FAL" tx flA chat 2>&1)"
ok "chat during a flush queued the line" grep -qF 'another telex process is flushing the outbox' <<<"$flc_out"
ok "chat during a flush did not deliver it directly" test "$(body_count flB inbox fl-chat-line)" = "0"
ok "chat during a flush put it in the outbox" test "$(body_count flA outbox fl-chat-line)" = "1"
: >"$T/fl.gate"
wait "$fl_bg"
tx flA flush >/dev/null 2>&1
ok "chat line arrives after the earlier message" test "$(ruby -Eutf-8 -rjson -e 'puts File.readlines(ARGV[0]).map { |l| JSON.parse(l)["body"] }.last(2).join(",")' "$T/flB/inbox.jsonl")" = "fl-m5,fl-chat-line"
ok "no id in flight twice with chat" no_overlap "$FAL"

# the lock is held across the delivery of a send's own message
: >"$FAL"
rm -f "$T/fl.gate"
FAKE_SSH_ATTEMPT_LOG="$FAL" FAKE_SSH_MODE=slow FAKE_SSH_GATE="$T/fl.gate" tx flA send "fl-slow-send" >"$T/fl.bg" 2>&1 &
fl_bg=$!
wait_for "$FAL" start
flx_out="$(tx flA flush 2>&1)"
ok "a flush during a slow send's delivery backs off" test "$flx_out" = "telex flush: another telex process is flushing the outbox"
: >"$T/fl.gate"
wait "$fl_bg"
ok "the slow send delivered" test "$(body_count flB inbox fl-slow-send)" = "1"

# send --to another peer neither flushes nor needs the lock
FAKE_SSH_MODE=down tx flA send "fl-m6" >/dev/null 2>&1
fl_hold="$T/fl.held"
rm -f "$fl_hold"
ruby -e 'f = File.open(ARGV[0], File::RDWR | File::CREAT, 0o600); f.flock(File::LOCK_EX); File.write(ARGV[1], "held"); sleep 1.5' "$T/flA/flush.lock" "$fl_hold" &
fl_holder=$!
wait_for "$fl_hold" held
ok "send --to another peer ignores the flush lock" tx flA send --to other@host "fl-to-other"
ok "send --to another peer delivered" inbox_has flB "fl-to-other"
wait "$fl_holder"
tx flA flush >/dev/null 2>&1
unset FAKE_PEER_HOME
}

part_p18() {
# ---- P4: telex compact [--keep N]
cp_seed cpA 10 10
cp_out="$(tx cpA compact --keep 3 2>&1)"
cp_rc=$?
ok "compact --keep 3 exits 0" test "$cp_rc" = "0"
ok "compact reports removed 7, kept 3" test "$cp_out" = "telex compact: removed 7, kept 3"
ok "compact kept the newest three read lines" test "$(inbox_ids cpA)" = "c8,c9,c10"
ok "compact set the cursor to the kept read lines" test "$(cat "$T/cpA/state")" = "3"
ok "compact leaves the inbox 0600" mode_is 600 "$T/cpA/inbox.jsonl"
ok "compact leaves state.lock 0600" mode_is 600 "$T/cpA/state.lock"
fails "compact leaves no temp file" ls "$T"/cpA/inbox.jsonl.* "$T"/cpA/*.tmp
ok "recv after compact shows nothing new" grep -q 'no new messages' <<<"$(tx cpA recv 2>&1)"

cp_seed cpB 10 6
ok "compact with unread lines: removed 4, kept 2" test "$(tx cpB compact --keep=2 2>&1)" = "telex compact: removed 4, kept 2"
ok "compact keeps every unread line" test "$(inbox_ids cpB)" = "c5,c6,c7,c8,c9,c10"
ok "compact moved the cursor to the kept read lines" test "$(cat "$T/cpB/state")" = "2"
cpb_recv="$(tx cpB recv --json 2>&1)"
ok "the next recv shows exactly the unread messages" test "$(ruby -Eutf-8 -rjson -e 'puts STDIN.readlines.map { |l| JSON.parse(l)["id"] }.join(",")' <<<"$cpb_recv")" = "c7,c8,c9,c10"
ok "and shows them only once" grep -q 'no new messages' <<<"$(tx cpB recv 2>&1)"

cp_seed cpC 6 6
ok "compact --keep 0 removes every read line" test "$(tx cpC compact --keep 0 2>&1)" = "telex compact: removed 6, kept 0"
ok "compact --keep 0 empties a fully read inbox" test "$(inbox_lines cpC)" = "0"
ok "compact --keep 0 resets the cursor" test "$(cat "$T/cpC/state")" = "0"

cp_seed cpD 5 5
cp_sum="$(cksum <"$T/cpD/inbox.jsonl")"
ok "default keep is 1000: nothing removed from a small inbox" test "$(tx cpD compact 2>&1)" = "telex compact: removed 0, kept 5"
ok "nothing removed leaves the inbox byte-identical" test "$(cksum <"$T/cpD/inbox.jsonl")" = "$cp_sum"
cp_seed cpE 8 0
ok "an all-unread inbox: removed 0, kept 0" test "$(tx cpE compact --keep 0 2>&1)" = "telex compact: removed 0, kept 0"
ok "an all-unread inbox is untouched" test "$(inbox_lines cpE)" = "8"
fresh_machine cpF >/dev/null
tx cpF init --peer user@host --name cpf >/dev/null 2>&1
ok "an empty inbox compacts to nothing" test "$(tx cpF compact 2>&1)" = "telex compact: removed 0, kept 0"

# invalid --keep and arguments
cp_seed cpG 4 4
cp_sum="$(cksum <"$T/cpG/inbox.jsonl")"
for kv in -1 abc 1.5 "" " 2" 1e3; do
  kerr="$(tx cpG compact --keep "$kv" 2>&1 >/dev/null)"
  krc=$?
  ok "compact --keep '$kv' exits 1" test "$krc" = "1"
  ok "compact --keep '$kv' is one telex: line" test "$(grep -c '' <<<"$kerr")" = "1" -a "$(grep -c '^telex: .*--keep' <<<"$kerr")" = "1"
done
fails "compact --keep with no value dies" tx cpG compact --keep
ok "compact --keep= (empty) is rejected" grep -q '^telex: .*--keep' <<<"$(tx cpG compact --keep= 2>&1)"
ok "invalid --keep left the inbox alone" test "$(cksum <"$T/cpG/inbox.jsonl")" = "$cp_sum"
ok "compact with an argument is one clean line" grep -qxF 'telex: compact takes no arguments (got: x)' <<<"$(tx cpG compact x 2>&1)"
ok "compact --bogus is an invalid option" grep -qxF 'telex: invalid option: --bogus' <<<"$(tx cpG compact --bogus 2>&1)"
ok "compact --help prints the usage" test "$(tx cpG compact --help 2>&1)" = "$(tx cpG help 2>&1)"
ok "the usage documents compact" grep -q '^  telex compact' <<<"$(tx cpG help 2>&1)"
ok "uninitialised compact dies cleanly" grep -q '^telex: not initialized' <<<"$(tx cpNever compact 2>&1)"

# de-dupe: a kept id is still rejected, a removed id is accepted again
cp_seed cpH 5 5
tx cpH compact --keep 2 >/dev/null 2>&1
dup_kept="$(printf '%s' '{"id":"c5","body":"again"}' | tx cpH ingest 2>&1)"
ok "a duplicate of a kept id is acked duplicate" grep -q '"duplicate":true' <<<"$dup_kept"
ok "a duplicate of a kept id adds nothing" test "$(inbox_lines cpH)" = "2"
dup_gone="$(printf '%s' '{"id":"c1","body":"again"}' | tx cpH ingest 2>&1)"
ok "a duplicate of a removed id is accepted (acked, not flagged duplicate)" test -n "$dup_gone" -a "$(grep -c 'duplicate' <<<"$dup_gone")" = "0"
ok "a duplicate of a removed id is appended" test "$(inbox_lines cpH)" = "3"

# torn tail and unreadable lines
cp_seed cpI 4 4
printf 'not json\n' >"$T/cpI/inbox.jsonl.new"
{ head -n 1 "$T/cpI/inbox.jsonl"; cat "$T/cpI/inbox.jsonl.new"; tail -n 3 "$T/cpI/inbox.jsonl"; printf '{"id":"torn","fr'; } >"$T/cpI/inbox.jsonl.mix"
mv "$T/cpI/inbox.jsonl.mix" "$T/cpI/inbox.jsonl"
rm -f "$T/cpI/inbox.jsonl.new"
printf 5 >"$T/cpI/state"
ok "compact with a torn tail: removed 3, kept 2" test "$(tx cpI compact --keep 2 2>&1)" = "telex compact: removed 3, kept 2"
ok "the torn final line is kept as is" test "$(tail -c 16 "$T/cpI/inbox.jsonl")" = '{"id":"torn","fr'
ok "the torn line has no trailing newline" test "$(tail -c 1 "$T/cpI/inbox.jsonl" | od -An -c | tr -d ' ')" = "r"
ok "the unreadable read line was removed like any other" test "$(grep -c 'not json' "$T/cpI/inbox.jsonl")" = "0"
ok "the cursor counts only the kept complete lines" test "$(cat "$T/cpI/state")" = "2"
ok "recv still treats the torn tail as not yet complete" grep -q 'no new messages' <<<"$(tx cpI recv 2>&1)"
printf 'dy":"after-torn"}\n' >>"$T/cpI/inbox.jsonl"
ok "once the torn line completes it is unread and shown" test "$(tx cpI recv --json 2>&1 | grep -c '"id":"torn"')" = "1"
}

part_p19() {
# a process waiting on the old inode must follow the rename (deterministic)
# holder: lock the inbox, rename NEWFILE over it, then release
swap_holder() { # HOME HELD NEWCONTENT
  ruby -Eutf-8 -e 'inbox = File.join(ARGV[0], "inbox.jsonl"); f = File.open(inbox, "r+"); f.flock(File::LOCK_EX); File.write(ARGV[1], "held"); sleep 1.2
    tmp = inbox + ".swap"; File.write(tmp, ARGV[2], perm: 0o600); File.rename(tmp, inbox); f.flock(File::LOCK_UN)' "$1" "$2" "$3"
}
cp_seed cpJ 1 1
rm -f "$T/cpJ.held"
swap_holder "$T/cpJ" "$T/cpJ.held" '{"id":"base","from":"x","body":"NEWBASE"}
' &
cpj_holder=$!
wait_for "$T/cpJ.held" held
printf '%s' '{"id":"orph1","body":"must-not-be-lost"}' | tx cpJ ingest >"$T/cpJ.ack" 2>&1 &
cpj_ingest=$!
wait "$cpj_holder" "$cpj_ingest"
ok "an ingest that waited across a rename is acked" grep -q '"ok":true' "$T/cpJ.ack"
ok "an ingest that waited across a rename lands in the new inbox" test "$(inbox_ids cpJ)" = "base,orph1"

cp_seed cpK 1 0
rm -f "$T/cpK.held"
swap_holder "$T/cpK" "$T/cpK.held" '{"id":"newer","from":"x","body":"NEW-CONTENT"}
' &
cpk_holder=$!
wait_for "$T/cpK.held" held
tx cpK recv --all >"$T/cpK.out" 2>&1 &
cpk_recv=$!
wait "$cpk_holder" "$cpk_recv"
ok "a recv that waited across a rename reads the new inbox" grep -q 'NEW-CONTENT' "$T/cpK.out"
fails "a recv that waited across a rename does not read the orphan" grep -q 'body c1' "$T/cpK.out"

# compact waits for state.lock (lock order: state.lock, then the inbox lock)
cp_seed cpL 4 4
rm -f "$T/cpL.held"
ruby -e 'f = File.open(ARGV[0], File::RDWR | File::CREAT, 0o600); f.flock(File::LOCK_EX); File.write(ARGV[1], "held"); sleep 1.2' "$T/cpL/state.lock" "$T/cpL.held" &
cpl_holder=$!
wait_for "$T/cpL.held" held
tx cpL compact --keep 0 >"$T/cpL.out" 2>&1 &
cpl_pid=$!
sleep 0.5
ok "compact waits while state.lock is held" kill -0 "$cpl_pid"
wait "$cpl_holder" "$cpl_pid"
ok "compact then ran" test "$(cat "$T/cpL.out")" = "telex compact: removed 4, kept 0"

# the chat tailer survives a compaction
cp_seed cpM 3 3
{ wait_for "$T/cpM.out" 'telex chat: talking to'; tx cpM compact --keep 0 >/dev/null 2>&1; sleep 2.2; printf '%s' '{"id":"post","from":"x","body":"POST-COMPACT"}' | tx cpM ingest >/dev/null 2>&1; wait_for "$T/cpM.out" 'x: POST-COMPACT'; echo /quit; } | tx cpM chat >"$T/cpM.out" 2>&1
ok "chat shows a message that arrives after a compaction" grep -qF 'x: POST-COMPACT' "$T/cpM.out"
fails "chat does not replay old messages after a compaction" grep -qF 'body c' "$T/cpM.out"

# many ingests racing repeated compactions: no message is lost to an orphaned inode
fresh_machine cpN >/dev/null
tx cpN init --peer user@host --name cpn >/dev/null 2>&1
: >"$T/cpN.shown"
cp_pids=()
for w in 1 2 3 4; do
  ( for i in 1 2 3 4 5 6 7 8 9 10 11 12; do printf '{"id":"w%s-%s","body":"x"}' "$w" "$i" | tx cpN ingest >/dev/null 2>&1; done ) &
  cp_pids+=($!)
done
cp_workers_alive() { local wp; for wp in "${cp_pids[@]}"; do kill -0 "$wp" 2>/dev/null && return 0; done; return 1; }
cp_rounds=0
while cp_workers_alive && [ "$cp_rounds" -lt 400 ]; do
  tx cpN recv --json >>"$T/cpN.shown" 2>/dev/null
  tx cpN compact --keep 0 >/dev/null 2>&1
  cp_rounds=$((cp_rounds + 1))
done
wait
tx cpN recv --json >>"$T/cpN.shown" 2>/dev/null
ok "compact ran while ingests were in flight" test "$cp_rounds" -ge 2
cp_missing="$(ruby -Eutf-8 -rjson -e 'want = (1..4).flat_map { |w| (1..12).map { |i| "w#{w}-#{i}" } }
  have = File.readlines(ARGV[0]).map { |l| JSON.parse(l)["id"] } + File.readlines(ARGV[1]).map { |l| (JSON.parse(l)["id"] rescue nil) }
  puts((want - have).size)' "$T/cpN.shown" "$T/cpN/inbox.jsonl")"
ok "no ingested id is missing from the inbox or the shown output" test "$cp_missing" = "0"
ok "no id was shown twice" test "$(ruby -Eutf-8 -rjson -e 'ids = File.readlines(ARGV[0]).map { |l| JSON.parse(l)["id"] }; puts ids.size - ids.uniq.size' "$T/cpN.shown")" = "0"

# compact is documented as manual, with the de-dupe caveat, in USAGE, README and SKILL.md
for df in "$DOCS_MD" "$ROOT/claude-integration/SKILL.md"; do
  ok "$(basename "$df") lists telex compact" grep -q 'telex compact' "$df"
  ok "$(basename "$df") says compact is manual" grep -qi 'manual' <<<"$(grep -i -A6 'telex compact' "$df")"
  ok "$(basename "$df") says old ids lose de-dupe protection" grep -qi 'de-dupe' <<<"$(grep -i -A8 'telex compact' "$df")"
done
help_compact="$(tx a help 2>&1 | sed -n '/^  telex compact/,/^  telex watch/p')"
ok "usage says compact is manual" grep -qi 'manual' <<<"$help_compact"
ok "usage says old ids lose de-dupe protection" grep -q 'no longer de-duped' <<<"$help_compact"
}

part_p20() {
# ---- P5: message text in argv is documented; the skill sends via stdin
fails "SKILL.md has no telex send \"...\" example" grep -nE "telex send [\"']" "$ROOT/claude-integration/SKILL.md"
fails "SKILL.md has no --type X \"...\" quoted-argument example" grep -nE "telex send --type [a-z]+ [\"']" "$ROOT/claude-integration/SKILL.md"
ok "SKILL.md shows telex send - with a heredoc" grep -qE "telex send( --type [a-z]+)? - <<'?[A-Z]+'?" "$ROOT/claude-integration/SKILL.md"
ok "SKILL.md explains the process list in a sentence" grep -qi 'process list' "$ROOT/claude-integration/SKILL.md"
ok "SKILL.md tells the agent to send via stdin by default" grep -qi 'stdin' "$ROOT/claude-integration/SKILL.md"
ok "README send section warns about the process list" grep -qi 'process list' "$DOCS_MD"
ok "README send section points to telex send -" grep -qi 'telex send -' <<<"$(grep -i -B2 -A2 'process list' "$DOCS_MD")"
ok "usage warns that argument text is in the process list" grep -q 'process list' <<<"$(tx a help 2>&1)"
ok "usage points to telex send - for sensitive text" grep -q 'telex send -' <<<"$(tx a help 2>&1 | grep -A2 'process list')"
fresh_machine pvA >/dev/null
tx pvA init --peer user@host --name pva >/dev/null 2>&1
ok "the positional form still works" env FAKE_SSH_MODE=down TELEX_HOME="$T/pvA" TELEX_SSH="$ROOT/test/fake_ssh" "$ROOT/bin/telex" send "still-positional"
ok "the positional form queued its text" test "$(body_count pvA outbox still-positional)" = "1"
}

part_p21() {
# ---- F1: a new message never overtakes queued ones
fresh_machine nqA >/dev/null
fresh_machine nqB >/dev/null
tx nqA init --peer user@host --name nqa >/dev/null 2>&1
tx nqB init --peer user@host --name nqb >/dev/null 2>&1
export FAKE_PEER_HOME="$T/nqB"
# a head the peer rejects (blank body) while the peer accepts everything else
printf '%s\n' '{"id":"nq-rej","from":"x","at":"t","type":"message","body":" "}' >"$T/nqA/outbox.jsonl"
nq_err="$(printf 'nq-new' | tx nqA send - 2>&1 >/dev/null)"
nq_rc=$?
ok "send behind a rejected head exits 0" test "$nq_rc" = "0"
ok "send behind a rejected head says queued behind 1 undelivered message(s)" grep -qF 'queued behind 1 undelivered message(s)' <<<"$nq_err"
ok "send behind a rejected head is not delivered" test "$(body_count nqB inbox nq-new)" = "0"
ok "send behind a rejected head is queued after it" test "$(body_count nqA outbox nq-new)" = "1" -a "$(outbox_lines nqA)" = "2"
ok "the rejected message is still the head" grep -q 'nq-rej' <<<"$(head -n 1 "$T/nqA/outbox.jsonl")"
nq_chat="$(printf 'nq-chat\n' | tx nqA chat 2>&1)"
ok "chat behind a rejected head says queued behind 2 (the head and the earlier send)" grep -qF 'queued behind 2 undelivered message(s)' <<<"$nq_chat"
ok "chat behind a rejected head is not delivered" test "$(body_count nqB inbox nq-chat)" = "0"
ok "chat behind a rejected head is queued" test "$(body_count nqA outbox nq-chat)" = "1"
nq_err="$(printf 'nq-third' | tx nqA send - 2>&1 >/dev/null)"
ok "the count in the warning follows the outbox" grep -qF 'queued behind 3 undelivered message(s)' <<<"$nq_err"
# unreadable lines are not undelivered messages
fresh_machine nqU >/dev/null
tx nqU init --peer user@host --name nqu >/dev/null 2>&1
printf 'garbage\n' >"$T/nqU/outbox.jsonl"
nq_err="$(printf 'nq-unr' | tx nqU send - 2>&1 >/dev/null)"
fails "an unreadable outbox line does not make a send queue behind it" grep -q 'queued behind' <<<"$nq_err"
ok "a send past an unreadable line is delivered" test "$(body_count nqB inbox nq-unr)" = "1"

# ack lost on the head: later messages queue behind it, then everything arrives once and in order
fresh_machine nqC >/dev/null
fresh_machine nqD >/dev/null
tx nqC init --peer user@host --name nqc >/dev/null 2>&1
tx nqD init --peer user@host --name nqd >/dev/null 2>&1
export FAKE_PEER_HOME="$T/nqD"
for n in 1 2 3; do FAKE_SSH_MODE=drop-after tx nqC send "da-$n" >/dev/null 2>&1; done
ok "after three ack-lost sends the peer holds only the first" test "$(peer_bodies nqD)" = "da-1"
ok "after three ack-lost sends all three are queued" test "$(outbox_lines nqC)" = "3"
tx nqC flush >/dev/null 2>&1
ok "a later flush delivers everything once, in send order" test "$(peer_bodies nqD)" = "da-1,da-2,da-3"
ok "and empties the outbox" test "$(outbox_lines nqC)" = "0"

# ---- F2: a message queued while flush.lock was busy is not stranded
fresh_machine drA >/dev/null
fresh_machine drB >/dev/null
tx drA init --peer user@host --name dra >/dev/null 2>&1
tx drB init --peer user@host --name drb >/dev/null 2>&1
export FAKE_PEER_HOME="$T/drB"
DRL="$T/dr.att"
dr_offsets=(0 0.1 0.2 0.3 0.35 0.4 0.45 0.5 0.25 0.15)
dr_want=""
for r in 1 2 3 4 5 6 7 8 9 10; do
  : >"$DRL"
  FAKE_SSH_ATTEMPT_LOG="$DRL" FAKE_SSH_MODE=slow FAKE_SSH_DELAY=0.4 tx drA send "A-$r" >/dev/null 2>&1 &
  dr_a=$!
  wait_for "$DRL" start 50
  sleep "${dr_offsets[$((r - 1))]}"
  FAKE_SSH_MODE=slow FAKE_SSH_DELAY=0.4 tx drA send "B-$r" >/dev/null 2>&1 &
  dr_b=$!
  wait "$dr_a" "$dr_b"
  dr_want="$dr_want${dr_want:+,}A-$r,B-$r"
  [ "$(outbox_lines drA)" = "0" ] || break
done
ok "10 rounds: the outbox is empty once both sends have exited" test "$(outbox_lines drA)" = "0"
ok "10 rounds: the peer holds every message exactly once, A before B each round" test "$(peer_bodies drB)" = "$dr_want"

# flush as the holder: a message queued during it is drained by it
fresh_machine drC >/dev/null
fresh_machine drD >/dev/null
tx drC init --peer user@host --name drc >/dev/null 2>&1
tx drD init --peer user@host --name drd >/dev/null 2>&1
export FAKE_PEER_HOME="$T/drD"
FAKE_SSH_MODE=down tx drC send "F-1" >/dev/null 2>&1
: >"$DRL"
rm -f "$T/dr.gate"
# the holder's ssh waits for the gate, which opens only once the second send has
# queued its message: no margin to lose on a slow machine
FAKE_SSH_ATTEMPT_LOG="$DRL" FAKE_SSH_MODE=slow FAKE_SSH_GATE="$T/dr.gate" tx drC flush >/dev/null 2>&1 &
dr_a=$!
wait_for "$DRL" start 50
FAKE_SSH_MODE=down tx drC send "F-2" >/dev/null 2>&1
: >"$T/dr.gate"
wait "$dr_a"
ok "flush drains a message queued during it: outbox empty" test "$(outbox_lines drC)" = "0"
ok "flush drains a message queued during it: delivered in order" test "$(peer_bodies drD)" = "F-1,F-2"
# watch as the holder
FAKE_SSH_MODE=down tx drC send "W-1" >/dev/null 2>&1
: >"$DRL"
rm -f "$T/dr.gate"
# the holder's ssh waits for the gate, which opens only once the second send has
# queued its message: no margin to lose on a slow machine
FAKE_SSH_ATTEMPT_LOG="$DRL" FAKE_SSH_MODE=slow FAKE_SSH_GATE="$T/dr.gate" tx drC watch >/dev/null 2>&1 &
dr_a=$!
wait_for "$DRL" start 50
FAKE_SSH_MODE=down tx drC send "W-2" >/dev/null 2>&1
: >"$T/dr.gate"
wait "$dr_a"
ok "watch drains a message queued during it: outbox empty" test "$(outbox_lines drC)" = "0"
ok "watch drains a message queued during it: delivered in order" test "$(peer_bodies drD)" = "F-1,F-2,W-1,W-2"
# chat as the holder: its own line is delivered slowly, a message queued meanwhile is drained
: >"$DRL"
rm -f "$T/dr.gate"
{ echo "C-1"; wait_for "$DRL" start 50; FAKE_SSH_MODE=down tx drC send "C-2" >/dev/null 2>&1; : >"$T/dr.gate"; } | FAKE_SSH_ATTEMPT_LOG="$DRL" FAKE_SSH_MODE=slow FAKE_SSH_GATE="$T/dr.gate" tx drC chat >/dev/null 2>&1
ok "chat drains a message queued during its delivery: outbox empty" test "$(outbox_lines drC)" = "0"
ok "chat drains a message queued during its delivery: delivered in order" test "$(peer_bodies drD)" = "F-1,F-2,W-1,W-2,C-1,C-2"

# ---- F3: a failed delivery is queued while flush.lock is still held
fresh_machine f3A >/dev/null
tx f3A init --peer user@host --name f3a >/dev/null 2>&1
F3L="$T/f3.att"
: >"$F3L"
rm -f "$T/f3.gate"
FAKE_SSH_ATTEMPT_LOG="$F3L" FAKE_SSH_MODE=slowdown FAKE_SSH_GATE="$T/f3.gate" tx f3A send "f3-msg" >/dev/null 2>&1 &
f3_a=$!
wait_for "$F3L" start 50
rm -f "$T/f3.held"
ruby -e 'f = File.open(ARGV[0], File::RDWR | File::CREAT, 0o600); f.flock(File::LOCK_EX); File.write(ARGV[1], "held"); sleep 3' "$T/f3A/outbox.lock" "$T/f3.held" &
f3_h=$!
wait_for "$T/f3.held" held
: >"$T/f3.gate" # the delivery fails only now, with outbox.lock already held
wait_for "$F3L" end 50
sleep 0.3
run_bounded 6 "$T/f3.flush" tx f3A flush
f3_rc=$?
ok "flush returned promptly while a failed send was still queueing" test "$f3_rc" = "0"
ok "flush backed off: the sender still held flush.lock" test "$(cat "$T/f3.flush")" = "telex flush: another telex process is flushing the outbox"
wait "$f3_a" "$f3_h"
ok "the failed send was queued exactly once" test "$(body_count f3A outbox f3-msg)" = "1"
unset FAKE_PEER_HOME
}

part_p22() {
# ---- F4: compact never hides unread messages
# state file unreadable: one line, nothing touched, every unread message still shown afterwards
if [ "$(id -u)" != "0" ]; then
  cp_seed ccA 10 6
  chmod 000 "$T/ccA/state"
  cc_err="$(tx ccA compact --keep 2 2>&1 >/dev/null)"
  cc_rc=$?
  chmod 600 "$T/ccA/state"
  ok "compact with an unreadable state file exits 1" test "$cc_rc" = "1"
  ok "compact with an unreadable state file is one telex: line" test "$(grep -c '' <<<"$cc_err")" = "1" -a "$(grep -c '^telex: ' <<<"$cc_err")" = "1"
  fails "compact with an unreadable state file has no backtrace" grep -qE 'bin/telex:|\.rb:[0-9]' <<<"$cc_err"
  ok "the failed compact left the inbox alone" test "$(inbox_lines ccA)" = "10"
  ok "recv afterwards still shows every unread message" test "$(tx ccA recv --json 2>&1 | ruby -Eutf-8 -rjson -e 'puts STDIN.readlines.map { |l| JSON.parse(l)["id"] }.join(",")')" = "c7,c8,c9,c10"
  # a config dir that cannot take new files
  cp_seed ccB 10 6
  chmod 500 "$T/ccB"
  cc_err="$(tx ccB compact --keep 2 2>&1 >/dev/null)"
  cc_rc=$?
  chmod 700 "$T/ccB"
  ok "compact in a read-only config dir exits 1" test "$cc_rc" = "1"
  ok "compact in a read-only config dir is one telex: line" test "$(grep -c '' <<<"$cc_err")" = "1" -a "$(grep -c '^telex: ' <<<"$cc_err")" = "1"
  ok "the failed compact left the inbox alone (read-only dir)" test "$(inbox_lines ccB)" = "10"
  ok "recv afterwards still shows every unread message (read-only dir)" test "$(tx ccB recv --json 2>&1 | grep -c '"id":"c')" = "4"
fi

# the cursor is written before the inbox is replaced: a cursor write that fails must leave the inbox alone
cc_inject() { # HOME FAILPATTERN ARGS...: run telex with File.write / File.rename failing for targets matching the state file
  local h="$1"
  shift
  TELEX_HOME="$h" TELEX_BIN="$ROOT/bin/telex" ruby -Eutf-8 -e '
    class << File
      alias_method :__write, :write
      alias_method :__rename, :rename
      def write(path, *a, **k); raise Errno::EIO, path if path.to_s.end_with?("/state"); __write(path, *a, **k); end
      def rename(from, to); raise Errno::EIO, to if to.to_s.end_with?("/state"); __rename(from, to); end
    end
    ARGV.replace(ARGV.drop(1))
    load ENV["TELEX_BIN"]' "$@"
}
cp_seed ccC 10 6
cc_err="$(cc_inject "$T/ccC" x compact --keep 2 2>&1 >/dev/null)"
cc_rc=$?
ok "compact whose cursor write fails exits 1" test "$cc_rc" = "1"
ok "compact whose cursor write fails is one telex: line" test "$(grep -c '' <<<"$cc_err")" = "1" -a "$(grep -c '^telex: ' <<<"$cc_err")" = "1"
ok "compact whose cursor write fails leaves the inbox unreplaced" test "$(inbox_lines ccC)" = "10"
ok "compact whose cursor write fails leaves no temp file" test -z "$(ls "$T"/ccC | grep '\.tmp$')"
ok "recv afterwards still shows every unread message (cursor write failed)" test "$(tx ccC recv --json 2>&1 | grep -c '"id":"c')" = "4"
# the inbox rename fails after the cursor was written: only already-read messages come back
cc_rename_fail() {
  TELEX_HOME="$1" TELEX_BIN="$ROOT/bin/telex" ruby -Eutf-8 -e '
    class << File
      alias_method :__rename, :rename
      def rename(from, to); raise Errno::EIO, to if to.to_s.end_with?("/inbox.jsonl"); __rename(from, to); end
    end
    ARGV.replace(%w[compact --keep 2])
    load ENV["TELEX_BIN"]'
}
cp_seed ccD 10 6
cc_err="$(cc_rename_fail "$T/ccD" 2>&1 >/dev/null)"
cc_rc=$?
ok "compact whose inbox rename fails exits 1" test "$cc_rc" = "1"
ok "compact whose inbox rename fails is one telex: line" test "$(grep -c '' <<<"$cc_err")" = "1" -a "$(grep -c '^telex: ' <<<"$cc_err")" = "1"
ok "the cursor was already moved to the kept read lines" test "$(cat "$T/ccD/state")" = "2"
cc_shown="$(tx ccD recv --json 2>&1 | ruby -Eutf-8 -rjson -e 'puts STDIN.readlines.map { |l| JSON.parse(l)["id"] }.join(",")')"
ok "recv shows every unread message and only re-shows read ones" test "$cc_shown" = "c3,c4,c5,c6,c7,c8,c9,c10"
ok "no inbox temp file is left behind" test -z "$(ls "$T"/ccD | grep '\.tmp$')"
cp_seed ccE 4 4
tx ccE compact --keep 4 >/dev/null 2>&1
ok "a cursor write leaves no temp file in the config dir" test -z "$(ls "$T"/ccE | grep '\.tmp$')"
ok "the cursor file is 0600 after an atomic write" mode_is 600 "$T/ccE/state"

# a cursor beyond the complete lines is not trusted: everything that is there is shown again (at-least-once)
cp_seed ccF 3 99
cc_out="$(tx ccF recv 2>&1)"
ok "a cursor beyond the inbox re-shows what is there" test "$(grep -c 'body c' <<<"$cc_out")" = "3"
ok "recv writes the cursor normally after an oversized one" test "$(cat "$T/ccF/state")" = "3"
printf '%s' '{"id":"ccf-new","from":"x","body":"CCF-NEW"}' | tx ccF ingest >/dev/null 2>&1
cc_out="$(tx ccF recv 2>&1)"
ok "a message ingested after the repair is shown" grep -q 'CCF-NEW' <<<"$cc_out"
ok "and the old ones are not shown again" test "$(grep -c 'body c' <<<"$cc_out")" = "0"
cp_seed ccG 3 99
ok "recv --all ignores the oversized cursor" test "$(tx ccG recv --all --json 2>&1 | grep -c '"id":"c')" = "3"
ok "recv --all leaves the oversized cursor alone" test "$(cat "$T/ccG/state")" = "99"
tx ccG recv >/dev/null 2>&1
printf '%s' '{"id":"ccg-new","from":"x","body":"CCG-NEW"}' | tx ccG ingest >/dev/null 2>&1
ok "plain recv then ingest shows the new message" grep -q 'CCG-NEW' <<<"$(tx ccG recv 2>&1)"
cp_seed ccH 5 99
cc_out="$(tx ccH compact --keep 0 2>&1)"
ok "compact with an oversized cursor treats nothing as read" test "$cc_out" = "telex compact: removed 0, kept 0"
ok "compact with an oversized cursor keeps the inbox" test "$(inbox_lines ccH)" = "5"
ok "compact with an oversized cursor resets the cursor to 0" test "$(cat "$T/ccH/state")" = "0"

# ---- F5: the chat tailer does not lose a message that arrives in the same poll as a compaction
# swap_inbox HOME HELD NEWCONTENT: hold the inbox lock, then (as compact does) write the cursor and rename a new inbox into place
tl_swap() {
  ruby -Eutf-8 -e 'inbox = File.join(ARGV[0], "inbox.jsonl"); f = File.open(inbox, "r+"); f.flock(File::LOCK_EX); File.write(ARGV[1], "held"); sleep 1.6
    File.write(File.join(ARGV[0], "state"), "0"); tmp = inbox + ".swap"; File.write(tmp, ARGV[2], perm: 0o600); File.rename(tmp, inbox); f.flock(File::LOCK_UN)' "$1" "$2" "$3"
}
cp_seed tlA 3 3
rm -f "$T/tlA.held"
{ wait_for "$T/tlA.out" 'telex chat: talking to'
  tl_swap "$T/tlA" "$T/tlA.held" '{"id":"p1","from":"x","body":"POST-ONE"}
' &
  tl_h=$!
  wait_for "$T/tlA.held" held
  wait "$tl_h"
  wait_for "$T/tlA.out" 'x: POST-ONE' 60
  printf '%s' '{"id":"p2","from":"x","body":"POST-TWO"}' | tx tlA ingest >/dev/null 2>&1
  wait_for "$T/tlA.out" 'x: POST-TWO' 60
  echo /quit; } | tx tlA chat >"$T/tlA.out" 2>&1
ok "chat shows the message that arrived in the same poll as the compaction" grep -qF 'x: POST-ONE' "$T/tlA.out"
ok "chat shows that message exactly once" test "$(grep -cF 'x: POST-ONE' "$T/tlA.out")" = "1"
ok "chat shows the next message exactly once" test "$(grep -cF 'x: POST-TWO' "$T/tlA.out")" = "1"
fails "chat does not replay the old messages" grep -qF 'body c' "$T/tlA.out"

# the real commands, back to back
cp_seed tlB 3 3
{ wait_for "$T/tlB.out" 'telex chat: talking to'
  tx tlB compact --keep 0 >/dev/null 2>&1
  printf '%s' '{"id":"p1","from":"x","body":"POST-ONE"}' | tx tlB ingest >/dev/null 2>&1
  wait_for "$T/tlB.out" 'x: POST-ONE' 60
  printf '%s' '{"id":"p2","from":"x","body":"POST-TWO"}' | tx tlB ingest >/dev/null 2>&1
  wait_for "$T/tlB.out" 'x: POST-TWO' 60
  echo /quit; } | tx tlB chat >"$T/tlB.out" 2>&1
ok "compact then ingest with no delay: the message is shown once" test "$(grep -cF 'x: POST-ONE' "$T/tlB.out")" = "1"
ok "and the next one is shown once" test "$(grep -cF 'x: POST-TWO' "$T/tlB.out")" = "1"

# compaction that keeps lines: the id the tailer passed is found again, nothing is replayed
cp_seed tlC 5 5
{ wait_for "$T/tlC.out" 'telex chat: talking to'
  tx tlC compact --keep 2 >/dev/null 2>&1
  printf '%s' '{"id":"p1","from":"x","body":"POST-ONE"}' | tx tlC ingest >/dev/null 2>&1
  wait_for "$T/tlC.out" 'x: POST-ONE' 60
  echo /quit; } | tx tlC chat >"$T/tlC.out" 2>&1
ok "compact --keep 2: the new message is shown once" test "$(grep -cF 'x: POST-ONE' "$T/tlC.out")" = "1"
fails "compact --keep 2: kept lines are not replayed" grep -qF 'body c' "$T/tlC.out"

# ---- F6: recv --all takes no state.lock
fresh_machine rpA >/dev/null
tx rpA init --peer user@host --name rpa >/dev/null 2>&1
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], (1..300).map { |i| JSON.generate("id" => "rp#{i}", "from" => "x", "at" => "t", "received_at" => "t", "type" => "message", "body" => "y" * 1000) + "\n" }.join)' "$T/rpA/inbox.jsonl"
mkfifo "$T/rp.fifo"
sleep 40 <>"$T/rp.fifo" &
rp_rd=$!
tx rpA recv --all >"$T/rp.fifo" 2>/dev/null &
rp_wr=$!
sleep 1
ok "recv --all is stalled writing to a reader that never reads" kill -0 "$rp_wr"
rp_hook() { echo '{}' | TELEX_HOOK_TIMEOUT=30 TELEX_HOME="$T/rpA" PATH="$ROOT/bin:$PATH" python3 "$ROOT/bin/telex_hook.py"; }
run_bounded 12 "$T/rp.hook" rp_hook
rp_rc=$?
ok "the hook completes while recv --all is stalled" test "$rp_rc" = "0"
ok "the hook delivered the unread messages" grep -q 'telex' "$T/rp.hook"
printf '%s' '{"id":"rpx","from":"x","body":"RP-NEXT"}' | tx rpA ingest >/dev/null 2>&1
run_bounded 8 "$T/rp.recv" tx rpA recv --json
rp_rc=$?
ok "plain recv completes while recv --all is stalled" test "$rp_rc" = "0"
ok "plain recv showed the new message" grep -q 'RP-NEXT' "$T/rp.recv"
run_bounded 8 "$T/rp.watch" tx rpA watch
rp_rc=$?
ok "watch completes while recv --all is stalled" test "$rp_rc" = "0"
run_bounded 8 "$T/rp.compact" tx rpA compact --keep 0
rp_rc=$?
ok "compact completes while recv --all is stalled" test "$rp_rc" = "0"
ok "recv --all was still stalled throughout" kill -0 "$rp_wr"
kill "$rp_rd" 2>/dev/null
rp_i=0
while kill -0 "$rp_wr" 2>/dev/null && [ "$rp_i" -lt 50 ]; do sleep 0.1; rp_i=$((rp_i + 1)); done
if kill -0 "$rp_wr" 2>/dev/null; then pkill -KILL -P "$rp_wr" 2>/dev/null; kill -KILL "$rp_wr" 2>/dev/null; fi
wait 2>/dev/null
ok "the stalled recv --all ended once its reader was gone" test "$rp_i" -lt 50
}

part_p23() {
# ---- F7: lock and state-file failures are one telex: line, not a backtrace
one_err() { # FILE: exactly one line, "telex: cannot use <path>...", no backtrace
  [ "$(grep -c '' "$1")" = "1" ] && grep -q "^telex: cannot use $2" "$1" && ! grep -qE 'bin/telex:|\.rb:[0-9]|Errno::' "$1"
}
fresh_machine lfA >/dev/null
tx lfA init --peer user@host --name lfa >/dev/null 2>&1
mkdir "$T/lfA/flush.lock"
for lc in "send hi" "flush" "watch"; do
  # shellcheck disable=SC2086
  tx lfA $lc >"$T/lf.out" 2>"$T/lf.err" </dev/null
  lf_rc=$?
  ok "'$lc' with a directory at flush.lock exits 1" test "$lf_rc" = "1"
  ok "'$lc' with a directory at flush.lock is one 'cannot use' line" one_err "$T/lf.err" "$T/lfA/flush.lock"
done
printf 'chat-line\n' | tx lfA chat >"$T/lf.out" 2>"$T/lf.err"
ok "chat with a directory at flush.lock is one 'cannot use' line on stderr" one_err "$T/lf.err" "$T/lfA/flush.lock"
fresh_machine lfB >/dev/null
tx lfB init --peer user@host --name lfb >/dev/null 2>&1
mkdir "$T/lfB/state.lock"
for lc in "recv" "compact" "watch"; do
  tx lfB $lc >"$T/lf.out" 2>"$T/lf.err" </dev/null
  lf_rc=$?
  ok "'$lc' with a directory at state.lock exits 1" test "$lf_rc" = "1"
  ok "'$lc' with a directory at state.lock is one 'cannot use' line" one_err "$T/lf.err" "$T/lfB/state.lock"
done
ok "recv --all does not need state.lock" tx lfB recv --all
fresh_machine lfC >/dev/null
tx lfC init --peer user@host --name lfc >/dev/null 2>&1
mkdir "$T/lfC/outbox.lock"
FAKE_SSH_MODE=down tx lfC send hi >"$T/lf.out" 2>"$T/lf.err" </dev/null
lf_rc=$?
ok "send with a directory at outbox.lock exits 1" test "$lf_rc" = "1"
ok "send with a directory at outbox.lock is one 'cannot use' line" one_err "$T/lf.err" "$T/lfC/outbox.lock"
tx lfC flush >"$T/lf.out" 2>"$T/lf.err" </dev/null
ok "flush with a directory at outbox.lock is one 'cannot use' line" one_err "$T/lf.err" "$T/lfC/outbox.lock"
fresh_machine lfD >/dev/null
tx lfD init --peer user@host --name lfd >/dev/null 2>&1
rm -f "$T/lfD/state"
mkdir "$T/lfD/state"
tx lfD recv >"$T/lf.out" 2>"$T/lf.err" </dev/null
lf_rc=$?
ok "recv with a directory at state exits 1" test "$lf_rc" = "1"
ok "recv with a directory at state is one 'cannot use' line" one_err "$T/lf.err" "$T/lfD/state"

# ---- F8: send -h / --help is help only as the first argument
fresh_machine hfA >/dev/null
fresh_machine hfB >/dev/null
tx hfA init --peer user@host --name hfa >/dev/null 2>&1
tx hfB init --peer user@host --name hfb >/dev/null 2>&1
export FAKE_PEER_HOME="$T/hfB"
hf_usage="$(tx hfA help 2>&1)"
for hf in -h --help; do
  ok "send $hf as the first argument prints the usage" test "$(tx hfA send "$hf" 2>&1)" = "$hf_usage"
  ok "send $hf as the first argument exits 0" tx hfA send "$hf"
done
for hf_args in "review the -h flag" "some text --help" "--type prompt --help" "hello -h"; do
  # shellcheck disable=SC2086
  hf_err="$(tx hfA send $hf_args 2>&1 >"$T/hf.out" </dev/null)"
  hf_rc=$?
  ok "send $hf_args exits 1" test "$hf_rc" = "1"
  ok "send $hf_args is one invalid-option line that mentions --" test "$(grep -c '' <<<"$hf_err")" = "1" -a "$(grep -c '^telex: invalid option: -.*--' <<<"$hf_err")" = "1"
  fails "send $hf_args does not print the usage" test -s "$T/hf.out"
done
ok "nothing was sent or queued by those" test "$(inbox_lines hfB)" = "0" -a "$(outbox_lines hfA)" = "0"
ok "send -- review the -h flag sends the text" tx hfA send -- review the -h flag
ok "send -- ... delivered it" inbox_has hfB "review the -h flag"
ok "recv --all -h still prints the usage" test "$(tx hfA recv --all -h 2>&1)" = "$hf_usage"
ok "flush -h still prints the usage" test "$(tx hfA flush -h 2>&1)" = "$hf_usage"
ok "init --peer x -h still prints the usage" test "$(tx hfA init --peer x@y -h 2>&1)" = "$hf_usage"
unset FAKE_PEER_HOME

# ---- F9: init takes no positional arguments
fresh_machine ipA >/dev/null
ip_err="$(tx ipA init --peer user@host extra 2>&1 >/dev/null)"
ip_rc=$?
ok "init with a positional argument exits 1" test "$ip_rc" = "1"
ok "init names the stray argument on one line" test "$ip_err" = "telex: init takes no arguments (got: extra)"
fails "init with a positional argument writes no config" test -e "$T/ipA/config.json"
ok "init lists every stray argument" test "$(tx ipA init --peer user@host a b 2>&1)" = "telex: init takes no arguments (got: a b)"
ok "init still works without them" tx ipA init --peer user@host --name ipa
ok "init rejects arguments after -- as well" test "$(tx ipA init --peer user@host -- extra 2>&1)" = "telex: init takes no arguments (got: extra)"

# ---- F11: the docs say what the code now does
fails "README no longer calls the inbox append-only or only-growing" grep -qiE 'append-only|only ever grows' "$DOCS_MD"
ok "README files table lists state.lock and flush.lock" test "$(grep -c '^| `~/.telex/\(state\|flush\).lock`' "$DOCS_MD")" = "2"
ok "README files table mentions the short-lived .tmp files" grep -q '^| `~/.telex/\*.tmp`' "$DOCS_MD"
ok "README says a new message queues behind undelivered ones" grep -q 'queued behind N' "$DOCS_MD"
ok "README and usage tell users to put -- before dash-led text" test "$(grep -c 'telex send -- ' "$DOCS_MD")" -ge 1 -a "$(tx ipA help 2>&1 | grep -c 'telex send -- ')" -ge 1
ok "SKILL.md explains the queued-behind and flushing warnings" grep -q 'queued behind N' "$ROOT/claude-integration/SKILL.md"
ok "README says recv --all is safe to page" grep -q 'safe to page' "$DOCS_MD"
}

part_p24() {
# ---- G1: an outbox entry without a usable id is an unreadable line, and the drain terminates
g1_names=(missing null empty blank number)
g1_forms=('' ',"id":null' ',"id":""' ',"id":"  "' ',"id":5')
g1_send() { printf '%s' 'G1-SEND' | tx "$1" send -; }
for gi in 0 1 2 3 4; do
  for gc in flush watch send; do
    n="g1${gc}${gi}"
    fresh_machine "$n" >/dev/null
    fresh_machine "${n}P" >/dev/null
    tx "$n" init --peer user@host --name a >/dev/null 2>&1
    tx "${n}P" init --peer x@y --name p >/dev/null 2>&1
    printf '%s\n%s\n' "{\"from\":\"a\",\"at\":\"t\",\"type\":\"message\",\"body\":\"NO-ID-ENTRY\"${g1_forms[$gi]}}" \
      '{"id":"ok1","from":"a","at":"t","type":"message","body":"NORMAL-OK"}' >"$T/$n/outbox.jsonl"
    export FAKE_PEER_HOME="$T/${n}P"
    export FAKE_SSH_ATTEMPT_LOG="$T/$n.att"
    : >"$T/$n.att"
    d="id ${g1_names[$gi]}, $gc"
    if [ "$gc" = send ]; then run_bounded 15 "$T/$n.out" g1_send "$n"; else run_bounded 15 "$T/$n.out" tx "$n" "$gc"; fi
    g1_rc=$?
    ok "[$d] terminates and exits 0" test "$g1_rc" = "0"
    ok "[$d] the peer got no copy of the id-less entry" test "$(body_count "${n}P" inbox NO-ID-ENTRY)" = "0"
    ok "[$d] the entry is still in the outbox" test "$(grep -c NO-ID-ENTRY "$T/$n/outbox.jsonl")" = "1"
    ok "[$d] the normal queued message was delivered once" test "$(body_count "${n}P" inbox NORMAL-OK)" = "1"
    ok "[$d] the entry is warned about as unreadable" grep -qx 'telex: skipping unreadable outbox line 1' "$T/$n.out"
    ok "[$d] outbox lists it as unreadable" grep -qx '(unreadable line 1)' <(tx "$n" outbox 2>&1)
    case "$gc" in
      flush)
        ok "[$d] flush reports 0 pending and 1 unreadable line kept" grep -qx 'telex flush: delivered 1, 0 still pending, 1 unreadable line(s) kept' "$T/$n.out" ;;
      watch)
        ok "[$d] watch exits 0 and reports the flush of the normal entry" grep -q 'flushed 1 queued' "$T/$n.out" ;;
      send)
        ok "[$d] send prints sent" grep -q '^sent (message)' "$T/$n.out" ;;
    esac
    ok "[$d] the fake ssh was never asked to deliver the id-less entry" test "$(grep -c '^start $' "$T/$n.att")" = "0"
    ok "[$d] the fake ssh delivered the normal entry once" test "$(grep -c '^start ok1$' "$T/$n.att")" = "1"
    if [ "$gc" = send ]; then
      ok "[$d] the sent message was delivered once" test "$(body_count "${n}P" inbox G1-SEND)" = "1"
      fails "[$d] send did not queue behind it" grep -q 'queued behind' "$T/$n.out"
    fi
  done
done
unset FAKE_PEER_HOME FAKE_SSH_ATTEMPT_LOG

# ---- G2: a cursor beyond the inbox shows the first message that arrives
cp_seed g2A 5 5
: >"$T/g2A/inbox.jsonl"
printf '%s' '{"id":"g2n","from":"x","body":"G2-NEW"}' | tx g2A ingest >/dev/null 2>&1
ok "an inbox truncated below the cursor still shows the next message" grep -q 'G2-NEW' <<<"$(tx g2A recv 2>&1)"

# ---- G3 / G4: docs
ok "README says repeating ingest-failed warnings need action" grep -q 'keeps repeating' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "SKILL.md says repeating ingest-failed warnings need the user told" grep -q 'keeps repeating' <(tr -s ' \n' ' ' <"$ROOT/claude-integration/SKILL.md")
fails "SKILL.md no longer says an outbox warning always goes out by itself" grep -q 'will go out by itself' <(tr -s ' \n' ' ' <"$ROOT/claude-integration/SKILL.md")
ok "usage names the lock or state file cause for watch" grep -q 'lock or state file' <(tx g2A help 2>&1)
ok "README names the lock or state file cause for watch" grep -q 'lock or state file' <(tr -s ' \n' ' ' <"$DOCS_MD")

# ---- G5: a FIFO, directory or symlink at the state path is a one-line error, never a hang
g5_one() { [ "$(grep -c '' "$1")" = "1" ] && grep -q "^telex: cannot use $2" "$1"; }
for g5k in fifo dir symlink; do
  n="g5$g5k"
  fresh_machine "$n" >/dev/null
  tx "$n" init --peer user@host --name a >/dev/null 2>&1
  rm -f "$T/$n/state"
  case "$g5k" in
    fifo) mkfifo "$T/$n/state" ;;
    dir) mkdir "$T/$n/state" ;;
    symlink) printf '%s' 3 >"$T/$n.target"; ln -s "$T/$n.target" "$T/$n/state" ;;
  esac
  printf '%s\n' '{"id":"g5x","from":"x","body":"G5","type":"message"}' >"$T/$n/inbox.jsonl"
  for gc in recv compact watch; do
    run_bounded 10 "$T/$n.$gc" tx "$n" "$gc"
    g5_rc=$?
    ok "$gc with a $g5k at state exits 1 without hanging" test "$g5_rc" = "1"
    ok "$gc with a $g5k at state is one 'cannot use' line" g5_one "$T/$n.$gc" "$T/$n/state"
  done
done
ok "the symlink target was not touched" test "$(cat "$T/g5symlink.target")" = "3"

# ---- G6: --help wins over other option errors
for g6 in "init --bogus --help" "init --peer u@h --bogus -h" "recv --bogus --help" "recv --save-patches --bogus -h"; do
  # shellcheck disable=SC2086
  g6_out="$(tx g2A $g6 2>&1 </dev/null)"
  g6_rc=$?
  ok "'$g6' prints usage and exits 0" test "$g6_rc" = "0" -a "$(grep -c '^Usage:' <<<"$g6_out")" = "1"
done
fresh_machine g6A >/dev/null
tx g6A init --name --help --peer u@h >/dev/null 2>&1
ok "init --name --help takes --help as the name" test "$(json_get "$T/g6A/config.json" name 2>/dev/null)" = "--help"
fresh_machine g6B >/dev/null
tx g6B init --name=--help --peer u@h >/dev/null 2>&1
ok "init --name=--help takes --help as the name" test "$(json_get "$T/g6B/config.json" name 2>/dev/null)" = "--help"
fresh_machine g6C >/dev/null
fails "init -- --help does not print help" tx g6C init -- --help
ok "init --bogus -- --help is still an error" test "$(tx g6C init --bogus -- --help >/dev/null 2>&1; echo $?)" = "1"
ok "send still takes -h only as its first argument" test "$(tx g2A send hello --help >/dev/null 2>&1; echo $?)" = "1"

# ---- G7: temp files are created fresh, never through a planted symlink
g7_plant() { # HOME NAMES...: symlinks at the predicted temp names, all pointing at the victim
  local h="$1"
  shift
  local f
  for f in "$@"; do ln -s "$T/g7.victim" "$T/$h/$f.sfx.tmp"; done
}
printf '%s' VICTIM >"$T/g7.victim"
cp_seed g7A 5 5
g7_plant g7A state inbox.jsonl
g7_out="$(TELEX_TMP_SUFFIX=sfx tx g7A compact --keep 2 2>&1)"
g7_rc=$?
ok "compact succeeds with symlinks planted at its temp names" test "$g7_rc" = "0" -a "$g7_out" = "telex compact: removed 3, kept 2"
ok "compact left the victim alone" test "$(cat "$T/g7.victim")" = "VICTIM"
ok "compact consumed the planted temp names" test ! -L "$T/g7A/state.sfx.tmp" -a ! -L "$T/g7A/inbox.jsonl.sfx.tmp"
ok "compact wrote the cursor and the inbox" test "$(cat "$T/g7A/state")" = "2" -a "$(inbox_lines g7A)" = "2"
fresh_machine g7B >/dev/null
fresh_machine g7BP >/dev/null
tx g7B init --peer user@host --name a >/dev/null 2>&1
tx g7BP init --peer x@y --name p >/dev/null 2>&1
printf '%s\n' '{"id":"g7o1","from":"a","at":"t","type":"message","body":"G7-O1"}' '{"id":"g7o2","from":"a","at":"t","type":"message","body":"G7-O2"}' >"$T/g7B/outbox.jsonl"
g7_plant g7B outbox.jsonl
FAKE_PEER_HOME="$T/g7BP" TELEX_TMP_SUFFIX=sfx tx g7B flush >/dev/null 2>&1
g7_rc=$?
ok "flush succeeds with a symlink planted at the outbox temp name" test "$g7_rc" = "0" -a "$(body_count g7BP inbox G7-O1)" = "1"
ok "flush left the victim alone" test "$(cat "$T/g7.victim")" = "VICTIM"
ok "flush rewrote the outbox as a regular file" test -f "$T/g7B/outbox.jsonl" -a ! -L "$T/g7B/outbox.jsonl" -a ! -L "$T/g7B/outbox.jsonl.sfx.tmp"
cp_seed g7C 2 0
g7_plant g7C state
g7_rc=$(TELEX_TMP_SUFFIX=sfx tx g7C recv >/dev/null 2>&1; echo $?)
ok "recv succeeds with a symlink planted at the state temp name" test "$g7_rc" = "0" -a "$(cat "$T/g7C/state")" = "2" -a ! -L "$T/g7C/state.sfx.tmp"
ok "recv left the victim alone" test "$(cat "$T/g7.victim")" = "VICTIM"
}

part_p25() {
# ---- H1: nothing is left stranded in the outbox when the last process exits
# The rounds run side by side, each on its own machine directories; their
# results are checked afterwards, in a fixed order.
h1_send() { printf '%s' "$2" | tx "$1" send -; }
h1_machines() { # NAME: a sender and its peer, initialised
  fresh_machine "$1" >/dev/null
  fresh_machine "${1}P" >/dev/null
  tx "$1" init --peer user@host --name a >/dev/null 2>&1
  tx "${1}P" init --peer x@y --name p >/dev/null 2>&1
}
h1_strand_round() { # N: OLD-A is queued; S1 delivers it (held at the first attempt) while S2 sends
  local n="h1s$1" pid
  h1_machines "$n"
  export FAKE_PEER_HOME="$T/${n}P"
  FAKE_SSH_MODE=down h1_send "$n" OLD-A >/dev/null 2>&1
  : >"$T/$n.att"
  FAKE_SSH_GATE="$T/$n.gate" FAKE_SSH_ATTEMPT_LOG="$T/$n.att" FAKE_SSH_MODE=slow run_bounded 40 "$T/$n.s1" h1_send "$n" S1-MSG &
  pid=$!
  wait_for "$T/$n.att" start # S1 holds the flush lock and has its first attempt in flight
  FAKE_SSH_MODE=deliver run_bounded 40 "$T/$n.s2" h1_send "$n" S2-MSG
  echo $? >"$T/$n.rc2"
  : >"$T/$n.gate" # S2 is done: S1's attempt goes through
  wait "$pid"
  echo $? >"$T/$n.rc1"
}
h1_inv_round() { # N: H's direct delivery fails (held until Q has queued behind it); the next two attempts deliver, then fail
  local n="h1j$1" pid
  h1_machines "$n"
  export FAKE_PEER_HOME="$T/${n}P" FAKE_SSH_ATTEMPT_LOG="$T/$n.att"
  : >"$FAKE_SSH_ATTEMPT_LOG"
  FAKE_SSH_GATE="$T/$n.gate" FAKE_SSH_MODE=seq FAKE_SSH_SEQ="slowdown deliver down" FAKE_SSH_SEQ_DIR="$T/$n.seq" \
    run_bounded 40 "$T/$n.h" h1_send "$n" H-MSG &
  pid=$!
  wait_for "$T/$n.att" start # H holds the flush lock and its direct delivery is in flight
  FAKE_SSH_MODE=deliver run_bounded 40 "$T/$n.q" h1_send "$n" Q-MSG
  : >"$T/$n.gate" # Q is queued: H's delivery fails now
  wait "$pid"
}
for hr in 1 2 3 4 5 6 7 8 9 10; do
  (h1_strand_round "$hr") &
  (h1_inv_round "$hr") &
done
wait
for hr in 1 2 3 4 5 6 7 8 9 10; do
  n="h1s$hr"
  ok "[strand $hr] both senders exit 0" test "$(cat "$T/$n.rc1")" = "0" -a "$(cat "$T/$n.rc2")" = "0"
  ok "[strand $hr] the outbox is empty" test "$(outbox_lines "$n")" = "0"
  ok "[strand $hr] the peer has the old message first" test "$(peer_bodies "${n}P" | cut -d, -f1)" = "OLD-A"
  ok "[strand $hr] the peer has all three, once each" test "$(peer_bodies "${n}P" | tr ',' '\n' | LC_ALL=C sort | tr '\n' ',')" = "OLD-A,S1-MSG,S2-MSG,"
  ok "[strand $hr] the first sender says sent" grep -q '^sent (message)' "$T/$n.s1"
  ok "[strand $hr] the second sender says sent or that another process delivers it" grep -qE '^sent \(message\)|deferred \(another telex process is flushing' "$T/$n.s2"
done

# ---- J1: a message queued behind a direct delivery that then fails is tried, not stranded
for hr in 1 2 3 4 5 6 7 8 9 10; do
  n="h1j$hr"
  qid="$(grep -o '\[[0-9a-f-]*\]' "$T/$n.q" | head -1 | tr -d '[]')"
  ok "[inv $hr] the message queued behind the failing delivery reached the peer exactly once" test "$(body_count "${n}P" inbox Q-MSG)" = "1"
  ok "[inv $hr] only the failed message is left in the outbox" test "$(outbox_lines "$n")" = "1" -a "$(body_count "$n" outbox H-MSG)" = "1"
  ok "[inv $hr] the failed sender says its own delivery failed" grep -q 'delivery to user@host failed right now' "$T/$n.h"
  fails "[inv $hr] the failed sender does not say it is queued behind another message" grep -q 'queued behind' "$T/$n.h"
  ok "[inv $hr] the fake ssh was asked to deliver the queued message" test -n "$qid" -a "$(grep -c "^start $qid\$" "$T/$n.att")" -ge 1
done
}

part_p26() {
h1_send() { printf '%s' "$2" | tx "$1" send -; }
h1_burst() { # NAME OLD(1|0)
  local n="$1" w
  fresh_machine "$n" >/dev/null
  fresh_machine "${n}P" >/dev/null
  tx "$n" init --peer user@host --name a >/dev/null 2>&1
  tx "${n}P" init --peer x@y --name p >/dev/null 2>&1
  export FAKE_PEER_HOME="$T/${n}P"
  [ "$2" = 1 ] && FAKE_SSH_MODE=down h1_send "$n" OLD >/dev/null 2>&1
  for w in 1 2 3 4 5; do
    (sleep "0.$((RANDOM % 6))"; FAKE_SSH_MODE=slow FAKE_SSH_DELAY=0.4 run_bounded 60 "$T/$n.b$w" h1_send "$n" "b$w") &
  done
  wait
}
for hr in 1 2 3 4 5 6 7 8 9 10; do (h1_burst "h1b$hr" 1) & done
wait
for hr in 1 2 3 4 5 6 7 8 9 10; do
  ok "[burst $hr] all six reached the peer exactly once" test "$(peer_bodies "h1b${hr}P" | tr ',' '\n' | LC_ALL=C sort | tr '\n' ',')" = "OLD,b1,b2,b3,b4,b5,"
  ok "[burst $hr] the outbox is empty" test "$(outbox_lines "h1b$hr")" = "0"
done
}

part_p27() {
h1_send() { printf '%s' "$2" | tx "$1" send -; }
h1_burst0() { # NAME: five senders at random offsets, nothing queued before
  local n="$1" w
  fresh_machine "$n" >/dev/null
  fresh_machine "${n}P" >/dev/null
  tx "$n" init --peer user@host --name a >/dev/null 2>&1
  tx "${n}P" init --peer x@y --name p >/dev/null 2>&1
  export FAKE_PEER_HOME="$T/${n}P"
  for w in 1 2 3 4 5; do
    (sleep "0.$((RANDOM % 6))"; FAKE_SSH_MODE=slow FAKE_SSH_DELAY=0.4 run_bounded 60 "$T/$n.b$w" h1_send "$n" "b$w") &
  done
  wait
}
for hr in 1 2 3 4 5 6 7 8 9 10; do (h1_burst0 "h1z$hr") & done
wait
for hr in 1 2 3 4 5 6 7 8 9 10; do
  n="h1z$hr"
  ok "[burst0 $hr] all five reached the peer exactly once" test "$(peer_bodies "${n}P" | tr ',' '\n' | sort | tr '\n' ',')" = "b1,b2,b3,b4,b5,"
  ok "[burst0 $hr] the outbox is empty" test "$(outbox_lines "$n")" = "0"
done
}

part_p28() {
one_line_err() { [ "$(grep -c '' "$1")" = "1" ] && grep -q "^telex: cannot use $2" "$1"; }

# ---- H2: an oversized cursor is repaired even when there is nothing to show
for h2k in truncate moved; do
  n="h2$h2k"
  cp_seed "$n" 3 3
  if [ "$h2k" = truncate ]; then : >"$T/$n/inbox.jsonl"; else mv "$T/$n/inbox.jsonl" "$T/$n/inbox.gone"; fi
  ok "[$h2k] recv with nothing in the inbox says no new messages" grep -q 'no new messages' <<<"$(tx "$n" recv 2>&1)"
  for i in 1 2 3; do printf '{"id":"h2n%s","from":"x","body":"H2-%s"}' "$i" "$i" | tx "$n" ingest >/dev/null 2>&1; done
  h2_out="$(tx "$n" recv 2>&1)"
  ok "[$h2k] the three later arrivals are all shown" test "$(grep -c 'H2-' <<<"$h2_out")" = "3"
done

# ---- H3: init refuses a FIFO, directory or symlink at state, inbox or outbox
for h3p in state inbox.jsonl outbox.jsonl; do
  for h3k in fifo dir symlink; do
    n="h3${h3k}${h3p%.jsonl}"
    fresh_machine "$n" >/dev/null
    case "$h3k" in
      fifo) mkfifo "$T/$n/$h3p" ;;
      dir) mkdir "$T/$n/$h3p" ;;
      symlink) printf x >"$T/$n.target"; ln -s "$T/$n.target" "$T/$n/$h3p" ;;
    esac
    run_bounded 10 "$T/$n.out" tx "$n" init --peer user@host --name a
    h3_rc=$?
    ok "init with a $h3k at $h3p exits 1 without hanging" test "$h3_rc" = "1"
    ok "init with a $h3k at $h3p is one 'cannot use' line" one_line_err "$T/$n.out" "$T/$n/$h3p"
  done
done
mkdir "$T/h3real"
ln -s "$T/h3real" "$T/h3link"
ok "init works through a symlinked TELEX_HOME" tx h3link init --peer user@host --name a
ok "and wrote its files in the real directory" test -f "$T/h3real/state" -a -f "$T/h3real/config.json"

# ---- H4: flush says how many unreadable lines it kept
fresh_machine h4A >/dev/null
tx h4A init --peer user@host --name a >/dev/null 2>&1
printf '%s\n' 'not json' >"$T/h4A/outbox.jsonl"
ok "flush with only an unreadable line reports it" test "$(tx h4A flush 2>/dev/null)" = "telex flush: delivered 0, 0 still pending, 1 unreadable line(s) kept"

# ---- H6: TELEX_TMP_SUFFIX is ignored unless it is plain
cp_seed h6A 2 0
mkdir "$T/h6A/state.x"
printf KEEP >"$T/esc.tmp"
h6_rc=$(TELEX_TMP_SUFFIX='x/../../esc' tx h6A recv >/dev/null 2>&1; echo $?)
ok "recv with a path-like suffix succeeds" test "$h6_rc" = "0"
ok "a path-like suffix does not reach outside the config dir" test "$(cat "$T/esc.tmp" 2>/dev/null)" = "KEEP"

# ---- H7: the hook says so when recv fails
h7_hook() { echo '{}' | TELEX_HOOK_TIMEOUT=30 TELEX_HOME="$T/$1" PATH="$ROOT/bin:$PATH" python3 "$ROOT/bin/telex_hook.py"; }
cp_seed h7A 2 0
rm -f "$T/h7A/state"
mkdir "$T/h7A/state"
h7_out="$(h7_hook h7A)"
h7_rc=$?
ok "the hook exits 0 when recv fails" test "$h7_rc" = "0"
ok "the hook output is JSON naming the failure" python3 -c 'import json,sys; d=json.loads(sys.argv[1]); c=d["hookSpecificOutput"]["additionalContext"]; sys.exit(0 if "cannot use" in c and len(c) < 700 else 1)' "$h7_out"
fresh_machine h7B >/dev/null
ok "the hook is silent when telex is not initialised" test -z "$(h7_hook h7B)"
cp_seed h7C 1 0
ok "the hook still shows normal messages" grep -q 'body c1' <<<"$(h7_hook h7C)"

# ---- H8: the chat tailer resumes from the cursor when its last-seen id is gone
h8_swap() { # HOME STATEKIND: new inbox with ids a1 a2 n1, state replaced by "2" or a directory
  ruby -Eutf-8 -rjson -e 'h = ARGV[0]; inbox = File.join(h, "inbox.jsonl"); tmp = inbox + ".swap"
    File.write(tmp, %w[a1 a2 n1].map { |i| JSON.generate("id" => i, "from" => "x", "body" => "BODY-#{i}") + "\n" }.join); File.rename(tmp, inbox)
    st = File.join(h, "state"); File.delete(st); ARGV[1] == "dir" ? Dir.mkdir(st) : File.write(st, "2")' "$1" "$2"
}
for h8k in cursor dir; do
  n="h8$h8k"
  cp_seed "$n" 5 5
  { wait_for "$T/$n.out" 'telex chat: talking to'
    h8_swap "$T/$n" "$h8k"
    wait_for "$T/$n.out" 'x: BODY-n1' 60
    echo /quit; } | tx "$n" chat >"$T/$n.out" 2>&1
done
ok "chat resumes at the cursor when its id was compacted away" test "$(grep -cF 'x: BODY-n1' "$T/h8cursor.out")" = "1"
fails "and does not replay what is before the cursor" grep -qF 'BODY-a' "$T/h8cursor.out"
ok "chat with an unreadable cursor resyncs from 0 instead of stalling" test "$(grep -cF 'x: BODY-n1' "$T/h8dir.out")" = "1"
ok "and shows everything in the new file" test "$(grep -cF 'x: BODY-a' "$T/h8dir.out")" = "2"

# ---- H10: a bare -- ends the help scan of the no-argument commands
tx h2truncate flush -- --help >"$T/h10.out" 2>"$T/h10.err"
h10_rc=$?
ok "flush -- --help exits 1" test "$h10_rc" = "1"
ok "flush -- --help says it takes no arguments" grep -qx 'telex: flush takes no arguments (got: --help)' "$T/h10.err"
}

part_p29() {
j_send() { printf '%s' "$2" | tx "$1" send ${3+"$3" "$4"} -; }
j_machines() { # NAME: a sender and its peer, initialised
  fresh_machine "$1" >/dev/null
  fresh_machine "${1}P" >/dev/null
  tx "$1" init --peer user@host --name a >/dev/null 2>&1
  tx "${1}P" init --peer x@y --name p >/dev/null 2>&1
}

# ---- J2: exit 127 on a direct send or chat line queues the message and says so
j_machines j2a
FAKE_SSH_MODE=missing run_bounded 20 "$T/j2a.out" j_send j2a J2-DIRECT
j2_rc=$?
ok "[127 send] exits 1" test "$j2_rc" = "1"
ok "[127 send] says the remote command was not found" grep -q 'remote command not found' "$T/j2a.out"
ok "[127 send] says the message was queued, with its id" grep -qE ' — message queued \[[0-9a-f-]{36}\]$' "$T/j2a.out"
ok "[127 send] is one line" test "$(grep -c '' "$T/j2a.out")" = "1"
ok "[127 send] the message is in the outbox once" test "$(body_count j2a outbox J2-DIRECT)" = "1"
ok "[127 send] the id in the error is the id in the outbox" grep -qF "$(grep -o '\[[0-9a-f-]\{36\}\]' "$T/j2a.out" | tr -d '[]')" "$T/j2a/outbox.jsonl"
FAKE_PEER_HOME="$T/j2aP" tx j2a flush >/dev/null 2>&1
ok "[127 send] a later flush delivers it once" test "$(body_count j2aP inbox J2-DIRECT)" = "1"
ok "[127 send] and empties the outbox" test "$(outbox_lines j2a)" = "0"

j_machines j2b
FAKE_SSH_MODE=down j_send j2b J2-OLD >/dev/null 2>&1
FAKE_SSH_MODE=missing run_bounded 20 "$T/j2b.out" j_send j2b J2-NEW
j2_rc=$?
ok "[127 behind a queued message] exits 1" test "$j2_rc" = "1"
ok "[127 behind a queued message] says the message was queued" grep -qE ' — message queued \[[0-9a-f-]{36}\]$' "$T/j2b.out"
ok "[127 behind a queued message] the outbox holds both, once each" test "$(body_count j2b outbox J2-OLD)" = "1" -a "$(body_count j2b outbox J2-NEW)" = "1" -a "$(outbox_lines j2b)" = "2"
FAKE_PEER_HOME="$T/j2bP" tx j2b flush >/dev/null 2>&1
ok "[127 behind a queued message] a later flush delivers both in order" test "$(peer_bodies j2bP)" = "J2-OLD,J2-NEW" -a "$(outbox_lines j2b)" = "0"

j_machines j2c
FAKE_SSH_MODE=missing run_bounded 20 "$T/j2c.out" j_send j2c J2-TO --to other@host
j2_rc=$?
ok "[127 send --to] exits 1" test "$j2_rc" = "1"
ok "[127 send --to] says the message was not sent" grep -qE ' — message not sent$' "$T/j2c.out"
fails "[127 send --to] does not claim it was queued" grep -q 'message queued' "$T/j2c.out"
ok "[127 send --to] queues nothing" test "$(outbox_lines j2c)" = "0"

j_machines j2d
j2_chat() { printf '%s\n' "$2" | tx "$1" chat; }
FAKE_SSH_MODE=missing run_bounded 20 "$T/j2d.out" j2_chat j2d J2-CHAT
j2_rc=$?
ok "[127 chat] exits 1" test "$j2_rc" = "1"
ok "[127 chat] says the message was queued" grep -qE ' — message queued \[[0-9a-f-]{36}\]$' <(grep '^telex: remote' "$T/j2d.out")
ok "[127 chat] the line is in the outbox once" test "$(body_count j2d outbox J2-CHAT)" = "1"
FAKE_PEER_HOME="$T/j2dP" tx j2d flush >/dev/null 2>&1
ok "[127 chat] a later flush delivers it" test "$(body_count j2dP inbox J2-CHAT)" = "1" -a "$(outbox_lines j2d)" = "0"

j_machines j2e
FAKE_SSH_MODE=down j_send j2e J2-F1 >/dev/null 2>&1
FAKE_SSH_MODE=missing run_bounded 20 "$T/j2e.flush" tx j2e flush
j2_rc=$?
ok "[127 flush] still exits 1" test "$j2_rc" = "1"
ok "[127 flush] with the plain error" grep -q 'remote command not found' "$T/j2e.flush"
fails "[127 flush] the error does not mention queueing or sending" grep -qE 'message (queued|not sent)' "$T/j2e.flush"
FAKE_SSH_MODE=missing run_bounded 20 "$T/j2e.watch" tx j2e watch
j2_rc=$?
ok "[127 watch] still exits 1" test "$j2_rc" = "1"
ok "[127 watch] with the plain error" grep -q 'remote command not found' "$T/j2e.watch"
fails "[127 watch] the error does not mention queueing or sending" grep -qE 'message (queued|not sent)' "$T/j2e.watch"
ok "[127 flush/watch] the outbox is intact" test "$(outbox_lines j2e)" = "1"

# ---- J3: a read-only config dir is a one-line error, and nothing ends in a backtrace
j3_one() { [ "$(grep -c '' "$1")" = "1" ] && grep -q "^telex: cannot use $2" "$1" && ! grep -qE 'bin/telex:|\.rb:[0-9]|Errno::' "$1"; }
if [ "$(id -u)" != 0 ]; then
  fresh_machine j3A >/dev/null
  chmod 500 "$T/j3A"
  run_bounded 10 "$T/j3A.out" tx j3A init --peer user@host --name a
  j3_rc=$?
  chmod 700 "$T/j3A"
  ok "init in a read-only config dir exits 1" test "$j3_rc" = "1"
  ok "init in a read-only config dir is one 'cannot use' line without a backtrace" j3_one "$T/j3A.out" "$T/j3A/config.json"
  fresh_machine j3B >/dev/null
  chmod 500 "$T/j3B"
  run_bounded 10 "$T/j3B.out" tx j3B/sub init --peer user@host --name a
  j3_rc=$?
  chmod 700 "$T/j3B"
  ok "init where the config dir cannot be created exits 1" test "$j3_rc" = "1"
  ok "init where the config dir cannot be created is one 'cannot use' line without a backtrace" j3_one "$T/j3B.out" "$T/j3B/sub"
else
  echo "ok   (skipped: read-only config dir tests need a non-root user)"
  PASS=$((PASS + 1))
fi
# an error nobody handles still ends as one line (here: the outbox is a directory)
fresh_machine j3C >/dev/null
tx j3C init --peer user@host --name a >/dev/null 2>&1
rm -f "$T/j3C/outbox.jsonl"
mkdir "$T/j3C/outbox.jsonl"
run_bounded 10 "$T/j3C.out" tx j3C outbox
j3_rc=$?
ok "an unhandled system call error exits 1" test "$j3_rc" = "1"
ok "an unhandled system call error is one telex: line" test "$(grep -c '' "$T/j3C.out")" = "1" -a "$(grep -c '^telex: ' "$T/j3C.out")" = "1"
fails "an unhandled system call error has no backtrace" grep -qE 'bin/telex:|\.rb:[0-9]' "$T/j3C.out"
# a closed stdout is quiet, and nothing was marked read
cp_seed j3E 4000 0
j3_pipe() { { tx j3E recv 2>"$T/j3E.err"; echo $? >"$T/j3E.rc"; } | head -1 >/dev/null; }
run_bounded 30 "$T/j3E.pipe" j3_pipe
ok "recv into a closed pipe exits 1" test "$(cat "$T/j3E.rc" 2>/dev/null)" = "1"
ok "recv into a closed pipe prints nothing on stderr" test ! -s "$T/j3E.err"
ok "recv into a closed pipe leaves everything unread" test "$(cat "$T/j3E/state")" = "0" -a "$(tx j3E recv 2>&1 | grep -c '^── from')" = "4000"

# ---- J4: the hook reports the fatal error line, whatever the stderr encoding
j4_stub() { # NAME BODY: a `telex` on its own PATH directory, and a config for it
  mkdir -p "$T/$1/bin" "$T/$1/home"
  printf '{}' >"$T/$1/home/config.json"
  printf '#!/bin/sh\n%s\n' "$2" >"$T/$1/bin/telex"
  chmod +x "$T/$1/bin/telex"
}
j4_hook() { echo '{}' | TELEX_HOME="$T/$1/home" PATH="$T/$1/bin:$PATH" python3 "$ROOT/bin/telex_hook.py"; }
j4_ctx() { python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])' 2>/dev/null; }
j4_stub j4a "printf 'telex: skipping unreadable inbox line 1\\n' >&2; printf 'telex: cannot use /x/state: boom\\n\\n' >&2; exit 1"
j4_out="$(j4_hook j4a)"
j4_rc=$?
ok "[hook] a warning before the fatal error: exits 0" test "$j4_rc" = "0"
ok "[hook] a warning before the fatal error: the context carries the last stderr line" grep -q 'cannot use /x/state: boom' <<<"$(j4_ctx <<<"$j4_out")"
fails "[hook] a warning before the fatal error: the context does not carry the first line" grep -q 'skipping unreadable' <<<"$(j4_ctx <<<"$j4_out")"
j4_stub j4b "printf '\\377\\376 bad bytes\\n' >&2; exit 1"
j4_out="$(j4_hook j4b)"
j4_rc=$?
ok "[hook] non-UTF-8 stderr: exits 0" test "$j4_rc" = "0"
ok "[hook] non-UTF-8 stderr: still reports the failure" grep -q 'bad bytes' <<<"$(j4_ctx <<<"$j4_out")"
j4_stub j4c "printf '{\"id\":\"z\",\"from\":\"x\",\"at\":\"t\",\"type\":\"message\",\"body\":\"okbody\\377\"}\\n'"
j4_out="$(j4_hook j4c)"
ok "[hook] non-UTF-8 stdout: the message is still surfaced" grep -q 'okbody' <<<"$(j4_ctx <<<"$j4_out")"
j4_stub j4d "exit 1"
ok "[hook] a failure with no stderr reports the exit status" grep -qF 'telex recv exited with status 1' <<<"$(j4_ctx <<<"$(j4_hook j4d)")"
if [ "$(id -u)" != 0 ]; then
  cp_seed j4R 2 0
  printf '%s\n' garbage '{"id":"k1","from":"x","at":"t","type":"message","body":"K1"}' >"$T/j4R/inbox.jsonl"
  : >"$T/j4R/state.lock"
  chmod 500 "$T/j4R"
  j4_out="$(echo '{}' | TELEX_HOOK_TIMEOUT=30 TELEX_HOME="$T/j4R" PATH="$ROOT/bin:$PATH" python3 "$ROOT/bin/telex_hook.py")"
  chmod 700 "$T/j4R"
  ok "[hook] real telex, warning then fatal: the context names the fatal error" grep -q 'cannot use' <<<"$(j4_ctx <<<"$j4_out")"
  fails "[hook] real telex, warning then fatal: the context is not the warning" grep -q 'skipping unreadable' <<<"$(j4_ctx <<<"$j4_out")"
else
  echo "ok   (skipped: the real-telex hook test needs a non-root user)"
  PASS=$((PASS + 1))
fi

# ---- J7: the docs say what the code does
fails "hook docstring no longer says any failure just means no context" grep -q 'any failure just means' "$ROOT/bin/telex_hook.py"
ok "README says the hook reports a recv failure" grep -q 'If `recv` itself fails' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "README flush description mentions the unreadable-lines suffix" grep -q 'unreadable line(s) kept' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "SKILL.md says a queued-behind warning means a delivery here failed" grep -q 'a delivery in this process failed' <(tr -s ' \n' ' ' <"$ROOT/claude-integration/SKILL.md")
ok "README says send and chat queue their message on exit 127" grep -q 'message queued' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "SKILL.md says send queues its message on exit 127" grep -q 'message queued' <(tr -s ' \n' ' ' <"$ROOT/claude-integration/SKILL.md")
fails "README no longer says send does not queue on exit 127" grep -q '`send` does not queue' "$DOCS_MD"
}

part_p30() {
k_send() { printf '%s' "$2" | tx "$1" send -; }
k_chat() { printf '%s\n' "$2" | tx "$1" chat; }
k_machines() { # NAME: a sender and its peer, initialised
  fresh_machine "$1" >/dev/null
  fresh_machine "${1}P" >/dev/null
  tx "$1" init --peer user@host --name a >/dev/null 2>&1
  tx "${1}P" init --peer x@y --name p >/dev/null 2>&1
}
k_deliver_flush() { FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/${1}P" tx "$1" flush >/dev/null 2>&1; }
k_run() { # NAME SEQ KIND(send|chat) OLD(1|0): H sends with seq SEQ (gated); Q queues behind it during H's first attempt; the gate then opens
  local n="$1" pid
  k_machines "$n"
  [ "$4" = 1 ] && FAKE_SSH_MODE=down k_send "$n" OLD >/dev/null 2>&1
  export FAKE_PEER_HOME="$T/${n}P" FAKE_SSH_ATTEMPT_LOG="$T/$n.att"
  : >"$T/$n.att"
  FAKE_SSH_GATE="$T/$n.gate" FAKE_SSH_MODE=seq FAKE_SSH_SEQ="$2" FAKE_SSH_SEQ_DIR="$T/$n.seq" \
    run_bounded 40 "$T/$n.h" "k_$3" "$n" H-MSG &
  pid=$!
  wait_for "$T/$n.att" start # H holds the flush lock and its first attempt is in flight
  FAKE_SSH_MODE=deliver run_bounded 40 "$T/$n.q" k_send "$n" Q-MSG
  : >"$T/$n.gate"
  wait "$pid"
  echo $? >"$T/$n.rc"
}
for kc in "k1a|slow missing|send|0" "k1b|slow missing|chat|0" "k1c|slow deliver missing|send|1" "k1d|slow deliver missing|chat|1" \
  "k4a|slowdown|send|0" "k4b|slowdown|chat|0"; do
  IFS='|' read -r kn ks kk ko <<<"$kc"
  (k_run "$kn" "$ks" "$kk" "$ko") &
done
wait

# ---- K1: exit 127 after this process delivered its own message does not queue it again
for kn in k1a k1b k1c k1d; do
  kerr="$(grep -o 'telex: remote command not found.*' "$T/$kn.h")"
  ok "[$kn] exits 1" test "$(cat "$T/$kn.rc")" = "1"
  ok "[$kn] says the remote command was not found" grep -q 'remote command not found' <<<"$kerr"
  ok "[$kn] says the message was delivered, with its id" grep -qE ' — your message was delivered \[[0-9a-f-]{36}\]$' <<<"$kerr"
  fails "[$kn] does not claim the message was queued" grep -q 'message queued' <<<"$kerr"
  ok "[$kn] the id in the error is the id the peer holds" grep -qF "$(grep -o '\[[0-9a-f-]\{36\}\]' <<<"$kerr" | tr -d '[]')" "$T/${kn}P/inbox.jsonl"
  ok "[$kn] the outbox holds only the message queued behind it" test "$(outbox_lines "$kn")" = "1" -a "$(body_count "$kn" outbox Q-MSG)" = "1" -a "$(body_count "$kn" outbox H-MSG)" = "0"
  ok "[$kn] the peer has the message once" test "$(body_count "${kn}P" inbox H-MSG)" = "1"
  k_deliver_flush "$kn"
  ok "[$kn] a later flush leaves one of each at the peer" test "$(body_count "${kn}P" inbox H-MSG)" = "1" -a "$(body_count "${kn}P" inbox Q-MSG)" = "1"
  ok "[$kn] and an empty outbox" test "$(outbox_lines "$kn")" = "0"
done
ok "[k1c] the peer has the old message first" test "$(peer_bodies k1cP | cut -d, -f1)" = "OLD"
ok "[k1d] the peer has the old message first" test "$(peer_bodies k1dP | cut -d, -f1)" = "OLD"

# ---- K4: a failed attempt of the own message is reported as a failure, even when entries ahead of it fail too
ok "[k4a] send says its own delivery failed" grep -q 'delivery to user@host failed right now; queued behind 1 undelivered message(s) — queued \[' "$T/k4a.h"
fails "[k4a] send does not say it was only deferred" grep -q 'deferred' "$T/k4a.h"
ok "[k4a] send exits 0" test "$(cat "$T/k4a.rc")" = "0"
ok "[k4a] both messages are in the outbox" test "$(outbox_lines k4a)" = "2"
ok "[k4b] chat says its own delivery failed" grep -qF 'delivery failed — queued behind 1 undelivered message(s), will retry' "$T/k4b.h"
fails "[k4b] chat does not say it was only deferred" grep -qF '(queued behind 1 undelivered message(s), will retry)' "$T/k4b.h"
k_machines k4c
FAKE_SSH_MODE=down k_send k4c OLD >/dev/null 2>&1
FAKE_SSH_MODE=down run_bounded 20 "$T/k4c.out" k_send k4c H-MSG
ok "[k4c] a message never attempted behind a failing head is deferred" grep -qF 'delivery to user@host deferred (queued behind 1 undelivered message(s)) — queued [' "$T/k4c.out"
fails "[k4c] and is not called a failure" grep -qF 'failed right now' "$T/k4c.out"

# ---- K7: the fake ssh keeps its temp file under FAKE_SSH_TMPDIR, even when it is SIGKILLed
mkdir -p "$T/k7tmp" "$T/.pgids"
printf '{"id":"k7id","from":"a","at":"t","type":"message","body":"k7"}' >"$T/k7.in"
: >"$T/k7.att"
k7_res="$(TELEX_PGIDS="$T/.pgids" FAKE_SSH_TMPDIR="$T/k7tmp" FAKE_SSH_ATTEMPT_LOG="$T/k7.att" FAKE_SSH_MODE=hang FAKE_HANG_PID_FILE="$T/k7.pid" ruby -Eutf-8 -e "$PGREC_RB"'
  pid = grp_spawn(ARGV[0], in: [ARGV[1], "r"], %i[out err] => File::NULL)
  limit = Time.now + 15
  sleep 0.05 until (File.read(ARGV[2]).include?("start") rescue false) || Time.now > limit
  Process.kill("KILL", -pid)
  Process.wait(pid)
  puts "killed"' "$ROOT/test/fake_ssh" "$T/k7.in" "$T/k7.att")"
ok "[fake ssh] the SIGKILL test killed the fake" test "$k7_res" = "killed"
ok "[fake ssh] the killed fake's temp file is under FAKE_SSH_TMPDIR" test "$(ls "$T/k7tmp" | wc -l | tr -d ' ')" = "1"

# ---- K2 / K5: INT and TERM during a delivery
k_sig() { # SIG INFILE OUTFILE cmd...: run cmd in its own group, signal it once its fake ssh is hanging, report how it ended
  ruby -Eutf-8 -e "$PGREC_RB"'
    sig, inp, out, *cmd = ARGV
    att = ENV.fetch("FAKE_SSH_ATTEMPT_LOG")
    hp = ENV.fetch("FAKE_HANG_PID_FILE")
    File.write(hp, "")
    pid = grp_spawn(*cmd, in: [inp, "r"], %i[out err] => [out, "w"])
    limit = Time.now + 15
    sleep 0.05 until (File.size?(hp) && File.read(att).include?("start")) || Time.now > limit
    Process.kill(sig, pid)
    limit = Time.now + 15
    res = nil
    until res || Time.now > limit
      res = Process.waitpid2(pid, Process::WNOHANG)
      sleep 0.05 unless res
    end
    if res
      st = res[1]
      puts(st.signaled? ? "status=signaled:#{st.termsig}" : "status=exit:#{st.exitstatus}")
    else
      puts "status=timeout"
    end
    ssh = File.read(hp).to_i
    gone = begin
      Process.kill(0, ssh)
      false
    rescue Errno::ESRCH
      true
    end
    puts "ssh_gone=#{gone ? "yes" : "no"}"
    Process.kill("TERM", ssh) unless gone || ssh <= 1
    begin
      Process.kill("KILL", -pid)
    rescue SystemCallError
      nil
    end' "$@"
}
k_sigcase() { # NAME SIG KIND(send|flush|watch) OLD(1|0)
  local n="$1" sig="$2" kind="$3"
  k_machines "$n"
  [ "$4" = 1 ] && FAKE_SSH_MODE=down k_send "$n" OLD >/dev/null 2>&1
  printf SIG-MSG >"$T/$n.in"
  : >"$T/$n.att"
  case "$kind" in
    send) set -- send - ;;
    *) set -- "$kind" ;;
  esac
  FAKE_SSH_MODE=hang FAKE_PEER_HOME="$T/${n}P" FAKE_SSH_ATTEMPT_LOG="$T/$n.att" FAKE_HANG_PID_FILE="$T/$n.hpid" \
    TELEX_HOME="$T/$n" TELEX_SSH="$ROOT/test/fake_ssh" TELEX_PGIDS="$T/.pgids" \
    run_bounded 60 "$T/$n.res" k_sig "$sig" "$T/$n.in" "$T/$n.out" "$ROOT/bin/telex" "$@"
}
l_sig() { # SIG INFILE OUTFILE cmd...: run cmd in its own group; once the fake ssh has ENDED (the peer has the message) and cmd is still running, signal it
  ruby -Eutf-8 -e "$PGREC_RB"'
    sig, inp, out, *cmd = ARGV
    att = ENV.fetch("FAKE_SSH_ATTEMPT_LOG")
    lp = ENV.fetch("FAKE_LINGER_PID_FILE")
    pid = grp_spawn(*cmd, in: [inp, "r"], %i[out err] => [out, "w"])
    limit = Time.now + 15
    ends = ENV.fetch("L_ENDS", "1").to_i
    sleep 0.05 until (File.read(att).scan("end ").size >= ends rescue false) || Time.now > limit
    # the fake has exited: wait until telex has reaped it (it has no child any more), so the
    # signal cannot land before telex has learnt the exit status; telex then spends up to 10 s
    # waiting for the pipes the lingering sleep holds, and the short pause lets its waiter
    # thread hand the status over
    sleep 0.05 until IO.popen(["pgrep", "-P", pid.to_s], err: File::NULL, &:read).strip.empty? || Time.now > limit
    sleep 0.3
    puts "alive_at_signal=#{Process.waitpid2(pid, Process::WNOHANG) ? "no" : "yes"}"
    Process.kill(sig, pid)
    limit = Time.now + 15
    res = nil
    until res || Time.now > limit
      res = Process.waitpid2(pid, Process::WNOHANG)
      sleep 0.05 unless res
    end
    if res
      st = res[1]
      puts(st.signaled? ? "status=signaled:#{st.termsig}" : "status=exit:#{st.exitstatus}")
    else
      puts "status=timeout"
    end
    # what is still in the group, apart from the sleep the fake ssh left behind
    linger = File.read(lp).to_i
    left = IO.popen(["pgrep", "-g", pid.to_s], err: File::NULL, &:read).split.map(&:to_i) - [linger]
    puts "children=#{left.size}"' "$@"
}
l_sigcase() { # NAME SIG: a send whose fake ssh delivered and left a descendant holding its pipes, signalled while telex waits for them
  local n="$1" sig="$2"
  k_machines "$n"
  printf L1-MSG >"$T/$n.in"
  : >"$T/$n.att"
  FAKE_SSH_MODE=linger FAKE_PEER_HOME="$T/${n}P" FAKE_SSH_ATTEMPT_LOG="$T/$n.att" FAKE_LINGER_PID_FILE="$T/$n.lpid" \
    TELEX_HOME="$T/$n" TELEX_SSH="$ROOT/test/fake_ssh" TELEX_PGIDS="$T/.pgids" \
    run_bounded 60 "$T/$n.res" l_sig "$sig" "$T/$n.in" "$T/$n.out" "$ROOT/bin/telex" send -
}
l_backlog_case() { # NAME SIG KIND(send|flush|watch): OLD is queued while the peer is down, then KIND runs; the fake delivers OLD (send only: it flushes OLD before its own message) and lingers on the next call
  local n="$1" sig="$2" kind="$3" seq=linger ends=1
  k_machines "$n"
  FAKE_SSH_MODE=down k_send "$n" OLD >/dev/null 2>&1
  printf SIG-MSG >"$T/$n.in"
  : >"$T/$n.att"
  case "$kind" in
    send) set -- send -; seq="deliver linger"; ends=2 ;;
    *) set -- "$kind" ;;
  esac
  L_ENDS=$ends FAKE_SSH_MODE=seq FAKE_SSH_SEQ="$seq" FAKE_SSH_SEQ_DIR="$T/$n.seq" \
    FAKE_PEER_HOME="$T/${n}P" FAKE_SSH_ATTEMPT_LOG="$T/$n.att" FAKE_LINGER_PID_FILE="$T/$n.lpid" \
    TELEX_HOME="$T/$n" TELEX_SSH="$ROOT/test/fake_ssh" TELEX_PGIDS="$T/.pgids" \
    run_bounded 60 "$T/$n.res" l_sig "$sig" "$T/$n.in" "$T/$n.out" "$ROOT/bin/telex" "$@"
}
for ks in INT TERM; do
  (l_backlog_case "n1${ks}s" "$ks" send) &
  (l_backlog_case "n1${ks}f" "$ks" flush) &
  (l_backlog_case "n1${ks}w" "$ks" watch) &
  (l_sigcase "l1${ks}" "$ks") &
  (k_sigcase "k5${ks}a" "$ks" send 0) &
  (k_sigcase "k5${ks}b" "$ks" send 1) &
  (k_sigcase "k5${ks}c" "$ks" flush 1) &
  (k_sigcase "k5${ks}d" "$ks" watch 1) &
done
wait
for ks in INT TERM; do
  if [ "$ks" = INT ]; then signo=2; else signo=15; fi
  for kv in a b c d; do
    n="k5${ks}$kv"
    ok "[$ks $kv] telex dies by the signal, not by a normal exit" grep -qx "status=signaled:$signo" "$T/$n.res"
    ok "[$ks $kv] the fake ssh is gone" grep -qx 'ssh_gone=yes' "$T/$n.res"
    fails "[$ks $kv] no backtrace is printed" grep -qE 'bin/telex:|\.rb:[0-9]|Interrupt|SignalException' "$T/$n.out"
  done
  for kv in a b; do
    n="k5${ks}$kv"
    ok "[$ks $kv] stderr is the one interrupted line naming the queued id" test "$(grep -c '' "$T/$n.out")" = "1" -a "$(grep -cE '^telex: interrupted — message queued \[[0-9a-f-]{36}\]$' "$T/$n.out")" = "1"
    ok "[$ks $kv] the message is in the outbox exactly once" test "$(body_count "$n" outbox SIG-MSG)" = "1"
  done
  ok "[$ks a] it is the only thing in the outbox" test "$(outbox_lines "k5${ks}a")" = "1"
  ok "[$ks b] the older message is still in the outbox, once" test "$(outbox_lines "k5${ks}b")" = "2" -a "$(body_count "k5${ks}b" outbox OLD)" = "1"
  for kv in c d; do
    n="k5${ks}$kv"
    ok "[$ks $kv] the outbox is intact" test "$(outbox_lines "$n")" = "1" -a "$(body_count "$n" outbox OLD)" = "1"
  done
  for kv in a b c d; do
    n="k5${ks}$kv"
    k_deliver_flush "$n"
    ok "[$ks $kv] a later flush empties the outbox (the locks are free)" test "$(outbox_lines "$n")" = "0"
  done
  ok "[$ks a] the later flush delivers the message once" test "$(body_count "k5${ks}aP" inbox SIG-MSG)" = "1"
  ok "[$ks b] the later flush delivers both, in order" test "$(peer_bodies "k5${ks}bP")" = "OLD,SIG-MSG"
  ok "[$ks c] the later flush delivers the older message once" test "$(body_count "k5${ks}cP" inbox OLD)" = "1"
  ok "[$ks d] the later flush delivers the older message once" test "$(body_count "k5${ks}dP" inbox OLD)" = "1"
done

# ---- L1: a signal after ssh has exited 0 but before telex has finished waiting for its pipes does not queue the delivered message
for ks in INT TERM; do
  if [ "$ks" = INT ]; then signo=2; else signo=15; fi
  n="l1${ks}"
  ok "[$ks linger] telex was still running when it was signalled" grep -qx 'alive_at_signal=yes' "$T/$n.res"
  ok "[$ks linger] telex dies by the signal" grep -qx "status=signaled:$signo" "$T/$n.res"
  ok "[$ks linger] stderr is the one line saying the message was delivered, with its id" test "$(grep -c '' "$T/$n.out")" = "1" -a "$(grep -cE '^telex: interrupted — your message was delivered \[[0-9a-f-]{36}\]$' "$T/$n.out")" = "1"
  fails "[$ks linger] stderr does not say the message was queued" grep -q 'queued' "$T/$n.out"
  ok "[$ks linger] the outbox does not contain the message" test "$(outbox_lines "$n")" = "0" -a "$(body_count "$n" outbox L1-MSG)" = "0"
  ok "[$ks linger] the peer has the message once" test "$(body_count "${n}P" inbox L1-MSG)" = "1"
  ok "[$ks linger] no child of telex is left" grep -qx 'children=0' "$T/$n.res"
  k_deliver_flush "$n"
  ok "[$ks linger] a later flush has nothing to send, and the peer still has one copy" test "$(outbox_lines "$n")" = "0" -a "$(body_count "${n}P" inbox L1-MSG)" = "1"
done

# ---- N1: a signal while telex waits for the pipes of a delivered message leaves nothing delivered in the outbox, with a backlog too
for ks in INT TERM; do
  if [ "$ks" = INT ]; then signo=2; else signo=15; fi
  for kv in s f w; do
    n="n1${ks}$kv"
    ok "[$ks n1$kv] telex was still running when it was signalled" grep -qx 'alive_at_signal=yes' "$T/$n.res"
    ok "[$ks n1$kv] telex dies by the signal" grep -qx "status=signaled:$signo" "$T/$n.res"
    ok "[$ks n1$kv] the outbox is empty" test "$(outbox_lines "$n")" = "0"
    ok "[$ks n1$kv] no child of telex is left" grep -qx 'children=0' "$T/$n.res"
    k_deliver_flush "$n"
    ok "[$ks n1$kv] a later flush has nothing to send" test "$(outbox_lines "$n")" = "0"
  done
  n="n1${ks}s"
  ok "[$ks n1s] stderr is the one line saying the message was delivered" test "$(grep -c '' "$T/$n.out")" = "1" -a "$(grep -cE '^telex: interrupted — your message was delivered \[[0-9a-f-]{36}\]$' "$T/$n.out")" = "1"
  ok "[$ks n1s] the peer has both messages once, in order" test "$(peer_bodies "${n}P")" = "OLD,SIG-MSG"
  ok "[$ks n1f] the peer has OLD once" test "$(peer_bodies "n1${ks}fP")" = "OLD"
  ok "[$ks n1w] the peer has OLD once" test "$(peer_bodies "n1${ks}wP")" = "OLD"
done

# ---- L4: a signal while bin/telex loads its libraries ends the process by the signal, with no backtrace
# (a stand-in open3.rb that signals its own process makes the timing exact)
mkdir -p "$T/l4lib"
printf 'Process.kill(ENV.fetch("L4_SIG"), Process.pid)\nsleep 2\n' >"$T/l4lib/open3.rb"
l4_run() { # SIG OUTFILE
  # a job started with & by a non-job-control shell ignores INT, and the ignore is
  # inherited by everything it starts: undo it for the command under test
  L4_SIG="$1" ruby -Eutf-8 -e '
    Signal.trap("INT", "SYSTEM_DEFAULT")
    system("ruby", "-I", ARGV[0], ARGV[1], "help", %i[out err] => [ARGV[2], "w"])
    st = $?
    puts(st.signaled? ? "status=signaled:#{st.termsig}" : "status=exit:#{st.exitstatus}")' "$T/l4lib" "$ROOT/bin/telex" "$2"
}
for ks in INT TERM; do
  if [ "$ks" = INT ]; then signo=2; else signo=15; fi
  run_bounded 20 "$T/l4$ks.res" l4_run "$ks" "$T/l4$ks.out"
  ok "[$ks during require] telex dies by the signal" grep -qx "status=signaled:$signo" "$T/l4$ks.res"
  ok "[$ks during require] nothing is printed, in particular no backtrace" test ! -s "$T/l4$ks.out"
done

# ---- N2: a signal while telex writes a temp file (inbox, outbox, cursor) leaves no .tmp file behind
# (a stand-in library signals the process from inside fsync, or just before the rename, on a .tmp file, so the timing is exact)
mkdir -p "$T/n2lib"
cat >"$T/n2lib/n2hook.rb" <<'RB'
module N2Hook
  def self.fire(path)
    return unless path.to_s.end_with?(".tmp") && path.to_s.include?(ENV.fetch("N2_ONLY", ""))
    Process.kill(ENV.fetch("N2_SIG"), Process.pid)
    sleep 2 # the signal is raised here; never reached
  end
end
class File
  def fsync
    N2Hook.fire(path) if ENV["N2_AT"] == "fsync"
    super
  end
  def write(*args)
    if ENV["N2_AT"] == "write" && path.to_s.include?(ENV.fetch("N2_ONLY", ".patch"))
      Process.kill(ENV.fetch("N2_SIG"), Process.pid)
      sleep 2 # the signal is raised here; never reached
    end
    super
  end
  class << self
    alias_method :n2_rename, :rename
    def rename(from, to)
      N2Hook.fire(from) if ENV["N2_AT"] == "rename"
      n2_rename(from, to)
    end
  end
end
RB
n2_run() { # SIG AT OUTFILE telex-args...: run bin/telex with the stand-in library; report how it ended
  local sig="$1" at="$2" out="$3"
  shift 3
  N2_SIG="$sig" N2_AT="$at" ruby -Eutf-8 -e '
    Signal.trap("INT", "SYSTEM_DEFAULT")
    system("ruby", "-I", ARGV[0], "-rn2hook", ARGV[1], *ARGV[3..], %i[out err] => [ARGV[2], "w"], in: File::NULL)
    st = $?
    puts(st.signaled? ? "status=signaled:#{st.termsig}" : "status=exit:#{st.exitstatus}")' "$T/n2lib" "$ROOT/bin/telex" "$out" "$@"
}
n2_case() { # NAME SIG AT KIND(compact|recv|flush) [ONLY: a substring the temp file's name must contain]
  local n="$1" sig="$2" at="$3" kind="$4" only="${5:-}" i
  k_machines "$n"
  for i in 1 2 3; do
    printf '{"id":"n2-%s","from":"x","at":"t","type":"message","body":"b%s"}\n' "$i" "$i" >>"$T/$n/inbox.jsonl"
  done
  printf 2 >"$T/$n/state"
  case "$kind" in
    compact) set -- compact --keep 0 ;;
    recv) set -- recv ;;
    flush) FAKE_SSH_MODE=down k_send "$n" OLD >/dev/null 2>&1; set -- flush ;;
  esac
  N2_ONLY="$only" FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/${n}P" TELEX_HOME="$T/$n" TELEX_SSH="$ROOT/test/fake_ssh" \
    run_bounded 60 "$T/$n.res" n2_run "$sig" "$at" "$T/$n.out" "$@"
}
for ks in INT TERM; do
  (n2_case "n2${ks}a" "$ks" fsync compact) &
  (n2_case "n2${ks}b" "$ks" fsync recv) &
  (n2_case "n2${ks}c" "$ks" fsync flush) &
  (n2_case "n2${ks}d" "$ks" rename recv) &
  (n2_case "n2${ks}e" "$ks" rename compact inbox) &
done
wait
for ks in INT TERM; do
  if [ "$ks" = INT ]; then signo=2; else signo=15; fi
  for kv in a b c d e; do
    n="n2${ks}$kv"
    ok "[$ks n2$kv] telex dies by the signal" grep -qx "status=signaled:$signo" "$T/$n.res"
    ok "[$ks n2$kv] no temp file is left" test "$(find "$T/$n" -name '*.tmp' | wc -l | tr -d ' ')" = "0"
    fails "[$ks n2$kv] no backtrace is printed" grep -qE 'bin/telex:|\.rb:[0-9]|SignalException' "$T/$n.out"
  done
  ok "[$ks n2a] compact left the inbox whole" test "$(inbox_lines "n2${ks}a")" = "3"
  ok "[$ks n2c] the delivered message is gone from the outbox (the rewrite ran to its end)" test "$(outbox_lines "n2${ks}c")" = "0"
  ok "[$ks n2c] the peer has the message once" test "$(peer_bodies "n2${ks}cP")" = "OLD"
done

# ---- N3: a signal while recv --save-patches writes a patch leaves no truncated or temp file, and the rerun uses the plain name
n3_case() { # NAME SIG
  local n="$1" sig="$2"
  fresh_machine "$n" >/dev/null
  tx "$n" init --peer user@host --name a >/dev/null 2>&1
  printf '%s' '{"id":"pp1","type":"patch","from":"x","body":"diff --git a/x b/x\n+P\n"}' | tx "$n" ingest >/dev/null 2>&1
  N2_ONLY=.patch TELEX_HOME="$T/$n" run_bounded 60 "$T/$n.res" n2_run "$sig" write "$T/$n.out" recv --save-patches "$T/$n/out"
  tx "$n" recv --save-patches "$T/$n/out" >"$T/$n.rerun" 2>&1
}
for ks in INT TERM; do
  (n3_case "n3$ks" "$ks") &
done
wait
for ks in INT TERM; do
  if [ "$ks" = INT ]; then signo=2; else signo=15; fi
  n="n3$ks"
  ok "[$ks n3] telex dies by the signal" grep -qx "status=signaled:$signo" "$T/$n.res"
  ok "[$ks n3] the rerun saved pp1.patch, not pp1-2.patch, and nothing else is in the directory" test "$(ls "$T/$n/out" | tr '\n' ' ')" = "pp1.patch "
  ok "[$ks n3] the saved patch is whole" test "$(cat "$T/$n/out/pp1.patch")" = "$(printf 'diff --git a/x b/x\n+P')"
  ok "[$ks n3] the rerun says it saved the patch" grep -q 'saved patch from @x -> .*/pp1.patch ' "$T/$n.rerun"
done

# ---- N4: a pass that delivers nothing does not rewrite the outbox, even after this process delivered something
cat >"$T/n4ssh" <<'SH'
#!/usr/bin/env bash
# the inode of the outbox at the start of every ssh call, then the fake ssh itself
if [ -e "$N4_OUTBOX" ]; then ls -i "$N4_OUTBOX" | awk '{print $1}' >>"$N4_LOG"; else echo none >>"$N4_LOG"; fi
exec "$N4_FAKE" "$@"
SH
chmod +x "$T/n4ssh"
fresh_machine n4 >/dev/null
fresh_machine n4P >/dev/null
tx n4 init --peer user@host --name a >/dev/null 2>&1
: >"$T/n4.log"
printf 'G1\nG2\nG3\nG4\nG5\n' | N4_OUTBOX="$T/n4/outbox.jsonl" N4_LOG="$T/n4.log" N4_FAKE="$ROOT/test/fake_ssh" \
  FAKE_SSH_MODE=seq FAKE_SSH_SEQ="deliver down" FAKE_SSH_SEQ_DIR="$T/n4.seq" FAKE_PEER_HOME="$T/n4P" \
  TELEX_HOME="$T/n4" TELEX_SSH="$T/n4ssh" "$ROOT/bin/telex" chat >"$T/n4.out" 2>&1
ok "[n4] G1 was delivered and the rest is queued" test "$(peer_bodies n4P)" = "G1" -a "$(outbox_lines n4)" = "4"
ok "[n4] the outbox was seen by at least three ssh calls" test "$(grep -vc none "$T/n4.log")" -ge 3
ok "[n4] the outbox keeps one inode across the blocked passes" test "$(grep -v none "$T/n4.log" | sort -u | wc -l | tr -d ' ')" = "1"

# ---- K3 / K6: the hook's failure context
k_stub() { # NAME: a `telex` on its own PATH directory (script on stdin), and a config for it
  mkdir -p "$T/$1/bin" "$T/$1/home"
  printf '{}' >"$T/$1/home/config.json"
  cat >"$T/$1/bin/telex"
  chmod +x "$T/$1/bin/telex"
}
k_hook() { echo '{}' | TELEX_HOME="$T/$1/home" PATH="$T/$1/bin:$PATH" python3 "$ROOT/bin/telex_hook.py"; }
k_ctx() { python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])' 2>/dev/null; }
k_stub k3a <<'EOF'
#!/bin/sh
printf 'bin/telex:12:in a: undefined method fetch for nil (NoMethodError)\n\tfrom bin/telex:20:in b\n\tfrom bin/telex:30:in main\n' >&2
exit 1
EOF
k3_ctx="$(k_ctx <<<"$(k_hook k3a)")"
ok "[hook] a backtrace: the context carries the first line (the error)" grep -q 'undefined method fetch' <<<"$k3_ctx"
fails "[hook] a backtrace: the context does not carry a frame" grep -q 'from bin/telex' <<<"$k3_ctx"
k_stub k3b <<'EOF'
#!/bin/sh
printf 'telex: cannot use /x/state: boo\rm\n' >&2
exit 1
EOF
ok "[hook] a CR inside a line does not split it" grep -qF 'cannot use /x/state: boo?m' <<<"$(k_ctx <<<"$(k_hook k3b)")"
k_stub k3c <<'EOF'
#!/bin/sh
printf 'telex: skipping unreadable inbox line 1\ntelex: cannot use /x/state: boom\nsome trailing note\n' >&2
exit 1
EOF
k3_ctx="$(k_ctx <<<"$(k_hook k3c)")"
ok "[hook] a warning, a telex: fatal and a trailing note: the fatal is reported" grep -qF 'cannot use /x/state: boom' <<<"$k3_ctx"
fails "[hook] the warning and the trailing note are not" grep -qE 'skipping unreadable|trailing note' <<<"$k3_ctx"
k_stub k3d <<'EOF'
#!/bin/sh
printf '\nfirst plain line\nsecond plain line\n' >&2
exit 1
EOF
k3_ctx="$(k_ctx <<<"$(k_hook k3d)")"
ok "[hook] no telex: line: the first non-empty line is reported" grep -qF 'first plain line' <<<"$k3_ctx"
fails "[hook] no telex: line: the later lines are not" grep -qF 'second plain line' <<<"$k3_ctx"
k_stub k3e <<'EOF'
#!/bin/sh
printf 'telex: %0300d\n' 0 >&2
exit 1
EOF
ok "[hook] a long line is cut to 200 characters" test "$(k_ctx <<<"$(k_hook k3e)" | grep -o 'unseen: .*' | sed 's/^unseen: //' | tr -d '\n' | wc -c | tr -d ' ')" = "200"
k_stub k6a <<'EOF'
#!/bin/sh
kill -9 $$
EOF
ok "[hook] killed by a signal with no stderr: the context says so" grep -qF 'telex recv was killed by signal 9' <<<"$(k_ctx <<<"$(k_hook k6a)")"
k_stub k6b <<'EOF'
#!/bin/sh
exec sleep 8
EOF
ok "[hook] a timeout stays silent" test -z "$(k_hook k6b)"
k_stub l6a <<'EOF'
#!/usr/bin/env python3
import sys, time
time.sleep(1)
sys.stderr.write("telex: slow\n")
sys.exit(1)
EOF
l6_timeout() { # VALUE: hook_timeout() with TELEX_HOOK_TIMEOUT=VALUE (unset when VALUE is "unset")
  if [ "$1" = unset ]; then unset TELEX_HOOK_TIMEOUT; else export TELEX_HOOK_TIMEOUT="$1"; fi
  python3 -B -c 'import importlib.util, sys
spec = importlib.util.spec_from_file_location("telex_hook", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print(mod.hook_timeout())' "$ROOT/bin/telex_hook.py"
}
for lv in "unset|5.0" "|5.0" "abc|5.0" "0|5.0" "-1|5.0" "61|5.0" "nan|5.0" "inf|5.0" "1e400|5.0" "0.2|0.2" "30|30.0" "60|60.0"; do
  IFS='|' read -r lin lout <<<"$lv"
  ok "[hook timeout] TELEX_HOOK_TIMEOUT=${lin:-<empty>} gives $lout" test "$(l6_timeout "$lin")" = "$lout"
done
# a stub that takes 1 s: a seam value of 0.2 times out silently; the default and an invalid value do not
(TELEX_HOOK_TIMEOUT=0.2 k_hook l6a >"$T/l6.short" 2>&1) &
(k_hook l6a >"$T/l6.default" 2>&1) &
(TELEX_HOOK_TIMEOUT=abc k_hook l6a >"$T/l6.invalid" 2>&1) &
wait
ok "[hook timeout] a seam value of 0.2 times out silently on a 1 s telex" test ! -s "$T/l6.short"
ok "[hook timeout] the default does not time out a 1 s telex" grep -qF 'telex: slow' "$T/l6.default"
ok "[hook timeout] an invalid seam value falls back to the default" grep -qF 'telex: slow' "$T/l6.invalid"
fresh_machine k6c >/dev/null
ok "[hook] not initialised stays silent" test -z "$(echo '{}' | TELEX_HOME="$T/k6c" PATH="$ROOT/bin:$PATH" python3 "$ROOT/bin/telex_hook.py")"

# ---- K8: the docs
ok "CLAUDE.md tells a queued result from a remote-command-not-found abort" grep -q 'also ends with `message queued' <(tr -s ' \n' ' ' <"$ROOT/CLAUDE.md")
ok "README says a message already delivered by this process is not queued again" grep -q 'your message was delivered' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "README says a failed own attempt is reported as a failure" grep -q 'failed right now' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "SKILL.md says a failed own attempt is reported as a failure" grep -q 'failed right now' <(tr -s ' \n' ' ' <"$ROOT/claude-integration/SKILL.md")
ok "README names the three endings of an interrupted send" grep -qE 'message queued \[id\]. .*your message was delivered \[id\]. .*message not sent' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "SKILL.md names the three endings of an interrupted send" grep -qE 'message queued \[id\]. .*your message was delivered \[id\]. .*message not sent' <(tr -s ' \n' ' ' <"$ROOT/claude-integration/SKILL.md")
fails "README does not say --to is never queued without naming another target" grep -qE -- '`--to` (it is not|is never)|with `--to` it is' <(tr -s ' \n' ' ' <"$DOCS_MD")
fails "SKILL.md does not say --to is never queued without naming another target" grep -qE -- '`--to` (it is not|is never)|with `--to` it is' <(tr -s ' \n' ' ' <"$ROOT/claude-integration/SKILL.md")
fails "docs do not say a plain --to is not sent (exit 127 row)" grep -qF 'say so (`send --to` says it was not sent)' <(tr -s ' \n' ' ' <"$DOCS_MD")
fails "docs do not say a --to message not sent unless it had been delivered" grep -qF '(`message not sent`, unless it had already been delivered)' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "docs name the delivered ending and --to another target for exit 127" grep -qF 'or say `your message was delivered [id]` if it had already gone out; `send --to <another target>` says `message not sent`' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "README says a signal queues the message and telex dies by the signal" grep -q 'interrupted' <(tr -s ' \n' ' ' <"$DOCS_MD")
ok "SKILL.md says a signal queues the message" grep -q 'interrupted' <(tr -s ' \n' ' ' <"$ROOT/claude-integration/SKILL.md")
}

part_p31() {
# ---- wait: block until a message arrives, then show it like recv
wt_env() { printf '{"id":"%s","from":"peer","type":"message","body":"%s"}' "$1" "$2" >"$T/$1.json"; }
fresh_machine wtA >/dev/null
tx wtA init --peer user@host --name wta >/dev/null 2>&1

wt_out="$(tx wtA wait --timeout 0.3 2>&1)"; wt_rc=$?
ok "[wait] exits 2 when the timeout passes with nothing new" test "$wt_rc" = "2"
ok "[wait] prints nothing on a timeout" test -z "$wt_out"

wt_env wt1 wait-one
ingest_in wtA "$T/wt1.json" >/dev/null
wt_out="$(tx wtA wait --timeout 5 2>&1)"; wt_rc=$?
ok "[wait] returns at once, exit 0, when a message is already unread" test "$wt_rc" = "0"
ok "[wait] shows the message as recv does" grep -q 'wait-one' <<<"$wt_out"
ok "[wait] marked it read" grep -q '(no new messages)' <<<"$(tx wtA recv 2>&1)"

# An unread line that is not JSON makes wait warn once and go on waiting. The
# warning also shows that its first look at the inbox is over, so what follows
# really is a wake-up from blocking and not the already-unread path.
printf 'not json\n' >>"$T/wtA/inbox.jsonl"
tx wtA wait --json --timeout 30 >"$T/wt.out" 2>"$T/wt.err" &
wt_pid=$!
ok "[wait] warns about an unreadable line" wait_for "$T/wt.err" 'skipping unreadable inbox line' 300
ok "[wait] goes on blocking after an unreadable line" kill -0 "$wt_pid"
ok "[wait] has printed nothing on stdout while blocking" test ! -s "$T/wt.out"
wt_env wt2 wait-two
ingest_in wtA "$T/wt2.json" >/dev/null
wait "$wt_pid"; wt_rc=$?
ok "[wait] wakes and exits 0 when a message arrives" test "$wt_rc" = "0"
ok "[wait] --json prints the arriving message as one JSON object" test "$(json_get "$T/wt.out" body)" = "wait-two"
ok "[wait] warned about the unreadable line once only" test "$(grep -c 'skipping unreadable' "$T/wt.err")" = "1"
ok "[wait] the arriving message is marked read" grep -q '(no new messages)' <<<"$(tx wtA recv 2>&1)"

printf 'not json either\n' >>"$T/wtA/inbox.jsonl"
wt_out="$(tx wtA wait --timeout 1 2>/dev/null)"; wt_rc=$?
ok "[wait] an unreadable line alone does not end the wait" test "$wt_rc" = "2"
ok "[wait] and prints nothing on stdout" test -z "$wt_out"

wt_env wt3 wait-three; wt_env wt4 wait-four
ingest_in wtA "$T/wt3.json" >/dev/null; ingest_in wtA "$T/wt4.json" >/dev/null
tx wtA wait --json --timeout 5 >"$T/wt.multi" 2>/dev/null
ok "[wait] shows every unread message in one wake" test "$(grep -c '"body":"wait-\(three\|four\)"' "$T/wt.multi")" = "2"

tx wtA wait --timeout=0.3 >/dev/null 2>&1; ok "[wait] accepts --timeout=N" test "$?" = "2"
tx wtA wait --timeout .3 >/dev/null 2>&1; ok "[wait] accepts a timeout written as .3" test "$?" = "2"

# --timeout holds while another process keeps state.lock (a recv left in a pager)
wt_env wt5 wait-five
ingest_in wtA "$T/wt5.json" >/dev/null
ruby -e 'f = File.open(ARGV[0], File::RDWR | File::CREAT); f.flock(File::LOCK_EX); File.write(ARGV[1], "held"); sleep 8' "$T/wtA/state.lock" "$T/wt.held" &
wt_holder=$!
wait_for "$T/wt.held" held
wt_start=$SECONDS
wt_out="$(tx wtA wait --timeout 1 2>&1)"; wt_rc=$?
ok "[wait] times out, exit 2, while state.lock is held elsewhere" test "$wt_rc" = "2"
ok "[wait] did so without waiting for the lock" test "$((SECONDS - wt_start))" -lt 5
ok "[wait] printed nothing meanwhile" test -z "$wt_out"
kill "$wt_holder" 2>/dev/null; wait "$wt_holder" 2>/dev/null
ok "[wait] shows the message once the lock is free" grep -q 'wait-five' <<<"$(tx wtA wait --timeout 5 2>&1)"

# a reader that has gone away (broken pipe): exit 1, quiet, and the message
# stays unread. `true` has exited long before the message arrives.
{ tx wtA wait --timeout 20 2>"$T/wt.pipe.err"; echo $? >"$T/wt.pipe.rc"; } | true &
wt_pp=$!
sleep 0.5
wt_env wt6 wait-six
ingest_in wtA "$T/wt6.json" >/dev/null
wait "$wt_pp" 2>/dev/null
ok "[wait] exits 1 when nothing reads its output any more" test "$(cat "$T/wt.pipe.rc" 2>/dev/null)" = "1"
ok "[wait] is quiet about it" test ! -s "$T/wt.pipe.err"
ok "[wait] leaves the message unread then" grep -q 'wait-six' <<<"$(tx wtA recv 2>&1)"

# TERM while blocking: dies by the signal, no backtrace
printf 'still not json\n' >>"$T/wtA/inbox.jsonl"
tx wtA wait --timeout 30 >"$T/wt.sig.out" 2>"$T/wt.sig.err" &
wt_pid=$!
wait_for "$T/wt.sig.err" 'skipping unreadable inbox line' 300
kill -TERM "$wt_pid"; wait "$wt_pid"; wt_rc=$?
ok "[wait] dies by TERM while blocking" test "$wt_rc" = "143"
ok "[wait] prints no backtrace when signalled" test "$(wc -l <"$T/wt.sig.err" | tr -d ' ')" = "1"

# compact then an arrival that brings the inbox back to the very same size
fresh_machine wtC >/dev/null
tx wtC init --peer user@host --name wtc >/dev/null 2>&1
wt_env wc1 aaaa
ingest_in wtC "$T/wc1.json" >/dev/null
tx wtC recv >/dev/null 2>&1
printf 'not json\n' >>"$T/wtC/inbox.jsonl"
tx wtC wait --json --timeout 30 >"$T/wc.out" 2>"$T/wc.err" &
wt_pid=$!
wait_for "$T/wc.err" 'skipping unreadable inbox line' 300
# the warning is printed while wait still holds state.lock: stop it only once
# the lock is free again, or compact below would block behind a stopped process
wc_i=0
until ruby -e 'exit(File.open(ARGV[0], File::RDWR).flock(File::LOCK_EX | File::LOCK_NB) ? 0 : 1)' "$T/wtC/state.lock" 2>/dev/null || [ "$wc_i" -ge 100 ]; do sleep 0.1; wc_i=$((wc_i + 1)); done
kill -STOP "$wt_pid"
wc_before="$(wc -c <"$T/wtC/inbox.jsonl" | tr -d ' ')"
tx wtC compact --keep 0 >/dev/null 2>&1
fresh_machine wtD >/dev/null
wt_env wc2 b
ingest_in wtD "$T/wc2.json" >/dev/null
wc_probe="$(wc -c <"$T/wtD/inbox.jsonl" | tr -d ' ')"
wc_body="$(printf '%*s' "$((wc_before - wc_probe + 1))" '' | tr ' ' b)"
wt_env wc2 "$wc_body"
ingest_in wtC "$T/wc2.json" >/dev/null
ok "[wait] (setup) the inbox is back to its old size after compact and one arrival" test "$(wc -c <"$T/wtC/inbox.jsonl" | tr -d ' ')" = "$wc_before"
kill -CONT "$wt_pid"; wait "$wt_pid"; wt_rc=$?
ok "[wait] still wakes for an arrival that restores the old size after compact" test "$wt_rc" = "0"
ok "[wait] and shows that message" test "$(json_get "$T/wc.out" body)" = "$wc_body"

# two waits at once: each message is shown by exactly one of them
fresh_machine wtE >/dev/null
tx wtE init --peer user@host --name wte >/dev/null 2>&1
tx wtE wait --json --timeout 30 >"$T/we.1" 2>/dev/null &
we_p1=$!
tx wtE wait --json --timeout 30 >"$T/we.2" 2>/dev/null &
we_p2=$!
wt_env we1 pair-one
ingest_in wtE "$T/we1.json" >/dev/null
we_i=0; while [ ! -s "$T/we.1" ] && [ ! -s "$T/we.2" ] && [ "$we_i" -lt 300 ]; do sleep 0.1; we_i=$((we_i + 1)); done
wt_env we2 pair-two
ingest_in wtE "$T/we2.json" >/dev/null
wait "$we_p1"; we_r1=$?; wait "$we_p2"; we_r2=$?
ok "[wait] two waits both exit 0" test "$we_r1$we_r2" = "00"
ok "[wait] the first message was shown exactly once" test "$(cat "$T/we.1" "$T/we.2" | grep -c '"body":"pair-one"')" = "1"
ok "[wait] the second message was shown exactly once" test "$(cat "$T/we.1" "$T/we.2" | grep -c '"body":"pair-two"')" = "1"

fails "[wait] rejects a positional argument" tx wtA wait now
fails "[wait] rejects --timeout 0" tx wtA wait --timeout 0
fails "[wait] rejects a non-numeric --timeout" tx wtA wait --timeout soon
fresh_machine wtB >/dev/null
fails "[wait] needs init" tx wtB wait --timeout 0.2
ok "[wait] is in the usage text" grep -q '^  telex wait ' <<<"$(tx wtA help 2>&1)"
ok "[wait] README or docs describe telex wait" grep -q 'telex wait' "$DOCS_MD"
ok "[wait] SKILL.md tells the agent to keep telex wait running in the background" grep -q 'telex wait --json' "$ROOT/claude-integration/SKILL.md"
fails "[wait] SKILL.md no longer tells the agent to drive watch with /loop" grep -q '/loop 1m /telex watch' "$ROOT/claude-integration/SKILL.md"
}

part_p32() {
# ---- agent addressing: the `to` and `agent` envelope fields, send --to-agent / --as
fresh_machine aaA >/dev/null; fresh_machine aaB >/dev/null
tx aaA init --peer user@host --name aaa >/dev/null 2>&1
aa_send() { FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/aaB" tx aaA send "$@"; }
# aa_last: the newest peer inbox line, as a file of its own for json_get
aa_last() { tail -n 1 "$T/aaB/inbox.jsonl" >"$T/aa.last"; }
aa_count() { inbox_lines aaB; }

aa_send --to-agent codex --as claude "addressed" >/dev/null 2>&1; aa_last
ok "[agent] send --to-agent stores to on the peer" test "$(json_get "$T/aa.last" to)" = "codex"
ok "[agent] send --as stores agent on the peer" test "$(json_get "$T/aa.last" agent)" = "claude"
ok "[agent] the body is unchanged" test "$(json_get "$T/aa.last" body)" = "addressed"

TELEX_AGENT=claude aa_send "from env" >/dev/null 2>&1; aa_last
ok "[agent] TELEX_AGENT supplies agent when --as is absent" test "$(json_get "$T/aa.last" agent)" = "claude"
ok "[agent] TELEX_AGENT does not set to" test "$(json_get "$T/aa.last" to)" = "MISSING"
TELEX_AGENT=claude aa_send --as codex "override" >/dev/null 2>&1; aa_last
ok "[agent] --as overrides TELEX_AGENT" test "$(json_get "$T/aa.last" agent)" = "codex"

aa_send "plain" >/dev/null 2>&1; aa_last
ok "[agent] a plain send stores no to" test "$(json_get "$T/aa.last" to)" = "MISSING"
ok "[agent] a plain send stores no agent" test "$(json_get "$T/aa.last" agent)" = "MISSING"

TELEX_AGENT='' aa_send "empty env" >/dev/null 2>&1; aa_last
ok "[agent] an empty TELEX_AGENT is treated as unset" test "$(json_get "$T/aa.last" agent)" = "MISSING"

aa_before="$(aa_count)"
aa_bad() { # DESC ARGS...: exits 1, says invalid agent name, delivers and queues nothing
  local desc="$1" out rc; shift
  out="$(aa_send "$@" "x" 2>&1 >/dev/null)"; rc=$?
  ok "[agent] $desc exits 1" test "$rc" = "1"
  ok "[agent] $desc says invalid agent name" grep -q 'invalid agent name' <<<"$out"
}
aa_bad "--to-agent Bad!" --to-agent 'Bad!'
aa_bad "--to-agent empty" --to-agent ''
aa_bad "--as UPPER" --as UPPER
aa_bad "--to-agent lock" --to-agent lock
aa_bad "--as lock" --as lock
aa_bad "a 33-character name" --as "$(printf 'a%.0s' $(seq 1 33))"
ok "[agent] a 32-character name is accepted" aa_send --as "$(printf 'a%.0s' $(seq 1 32))" "long ok"
aa_before=$((aa_before + 1))
ok "[agent] nothing invalid reached the peer" test "$(aa_count)" = "$aa_before"
ok "[agent] nothing invalid was queued" test "$(outbox_lines aaA)" = "0"

aa_env_err="$(TELEX_AGENT='Bad!' aa_send "x" 2>&1 >/dev/null)"; aa_env_rc=$?
ok "[agent] an invalid TELEX_AGENT exits 1" test "$aa_env_rc" = "1"
ok "[agent] and names TELEX_AGENT" grep -q 'invalid agent name: Bad! (TELEX_AGENT)' <<<"$aa_env_err"
aa_as_err="$(aa_send --as 'Bad!' "x" 2>&1 >/dev/null)"
ok "[agent] an invalid --as names --as" grep -q 'invalid agent name: Bad! (--as)' <<<"$aa_as_err"

# ingest keeps valid to/agent and drops invalid ones
printf '{"id":"aai1","from":"p","type":"message","body":"v","to":"Bad!","agent":"x y"}' >"$T/aa.i1"
printf '{"id":"aai2","from":"p","type":"message","body":"v","to":7,"agent":["a"]}' >"$T/aa.i2"
printf '{"id":"aai3","from":"p","type":"message","body":"v","to":"codex","agent":"claude"}' >"$T/aa.i3"
printf '{"id":"aai4","from":"p","type":"message","body":"v","to":"lock"}' >"$T/aa.i4"
for n in 1 2 3 4; do ingest_in aaB "$T/aa.i$n" >/dev/null 2>&1; tail -n 1 "$T/aaB/inbox.jsonl" >"$T/aa.o$n"; done
ok "[agent] ingest drops an invalid to" test "$(json_get "$T/aa.o1" to)" = "MISSING"
ok "[agent] ingest drops an invalid agent" test "$(json_get "$T/aa.o1" agent)" = "MISSING"
ok "[agent] ingest still stores the message with invalid fields" test "$(json_get "$T/aa.o1" body)" = "v"
ok "[agent] ingest drops a non-string to" test "$(json_get "$T/aa.o2" to)" = "MISSING"
ok "[agent] ingest drops a non-string agent" test "$(json_get "$T/aa.o2" agent)" = "MISSING"
ok "[agent] ingest keeps a valid to" test "$(json_get "$T/aa.o3" to)" = "codex"
ok "[agent] ingest keeps a valid agent" test "$(json_get "$T/aa.o3" agent)" = "claude"
ok "[agent] ingest drops the reserved name lock" test "$(json_get "$T/aa.o4" to)" = "MISSING"

# a queued addressed message keeps its fields through flush
aa_n="$(aa_count)"
FAKE_SSH_MODE=down FAKE_PEER_HOME="$T/aaB" tx aaA send --to-agent codex --as claude "queued addressed" >/dev/null 2>&1
ok "[agent] an addressed send while the peer is down is queued" test "$(outbox_lines aaA)" = "1"
FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/aaB" tx aaA flush >/dev/null 2>&1; aa_last
ok "[agent] the flushed message arrived" test "$(json_get "$T/aa.last" body)" = "queued addressed"
ok "[agent] it kept to" test "$(json_get "$T/aa.last" to)" = "codex"
ok "[agent] it kept agent" test "$(json_get "$T/aa.last" agent)" = "claude"

aa_help="$(tx aaA help 2>&1)"
ok "[agent] help lists --to-agent" grep -q -- '--to-agent' <<<"$aa_help"
ok "[agent] help lists --as under send" grep -q -- '--as NAME' <<<"$aa_help"
}

part_p33() {
# ---- agent addressing: named readers with their own cursor (recv, wait, watch)
# rd_in MACHINE ID [TO] [TYPE] [AGENT]: ingest an envelope with body "body ID"
rd_in() {
  ruby -Eutf-8 -rjson -e 'h = { "id" => ARGV[0], "from" => "peer", "at" => "t", "type" => (ARGV[2].to_s.empty? ? "message" : ARGV[2]), "body" => "body #{ARGV[0]}" }
    h["to"] = ARGV[1] unless ARGV[1].to_s.empty?
    h["agent"] = ARGV[3] unless ARGV[3].to_s.empty?
    File.write(ARGV[4], JSON.generate(h))' "$2" "${3:-}" "${4:-}" "${5:-}" "$T/$2.json"
  ingest_in "$1" "$T/$2.json" >/dev/null 2>&1
}
# rd_ids FILE: the ids in a --json output, comma-joined
rd_ids() { ruby -Eutf-8 -rjson -e 'puts File.readlines(ARGV[0]).map { |l| JSON.parse(l)["id"] }.join(",")' "$1"; }
# rd_read MACHINE ARGS...: recv --json with ARGS, as the comma-joined ids (warnings dropped)
rd_read() { local m="$1"; shift; tx "$m" recv --json "$@" >"$T/rd.read" 2>/dev/null; rd_ids "$T/rd.read"; }
# rd_lines TEXT: the number of lines in TEXT
rd_lines() { printf '%s\n' "$1" | grep -c ''; }

fresh_machine rdA >/dev/null
tx rdA init --peer user@host --name rda >/dev/null 2>&1
rd_in rdA u1; rd_in rdA c1 claude; rd_in rdA x1 codex; rd_in rdA u2; rd_in rdA c2 claude; rd_in rdA x2 codex
ok "[reader] --as claude shows its own and unaddressed mail, in order" test "$(rd_read rdA --as claude)" = "u1,c1,u2,c2"
ok "[reader] --as codex shows its own and unaddressed mail, in order" test "$(rd_read rdA --as codex)" = "u1,x1,u2,x2"
ok "[reader] the legacy reader shows all six" test "$(rd_read rdA)" = "u1,c1,x1,u2,c2,x2"
ok "[reader] a second --as claude prints nothing" test -z "$(tx rdA recv --json --as claude 2>&1)"
ok "[reader] a second --as codex prints nothing" test -z "$(tx rdA recv --json --as codex 2>&1)"
ok "[reader] a second plain recv prints nothing" test -z "$(tx rdA recv --json 2>&1)"
ok "[reader] state.claude holds the line count" test "$(cat "$T/rdA/state.claude")" = "6"
ok "[reader] state.codex holds the line count" test "$(cat "$T/rdA/state.codex")" = "6"

# --all ignores the filter and moves no cursor
rd_in rdA c3 claude
rd_before="$(cat "$T/rdA/state.claude")"
ok "[reader] recv --all --as claude shows every message" test "$(rd_read rdA --all --as claude)" = "u1,c1,x1,u2,c2,x2,c3"
ok "[reader] recv --all leaves state.claude alone" test "$(cat "$T/rdA/state.claude")" = "$rd_before"
ok "[reader] the message is still unread for claude afterwards" test "$(rd_read rdA --as claude)" = "c3"

# interleaved readers on one inbox: nothing missed, nothing twice
fresh_machine rdI >/dev/null
tx rdI init --peer user@host --name rdi >/dev/null 2>&1
: >"$T/rd.ic"; : >"$T/rd.ix"
for rd_i in 1 2 3 4 5 6 7 8 9 10 11 12; do
  case $((rd_i % 3)) in 0) rd_to= ;; 1) rd_to=claude ;; 2) rd_to=codex ;; esac
  rd_in rdI "i$rd_i" "$rd_to"
  if [ $((rd_i % 2)) = 1 ]; then tx rdI recv --json --as claude >>"$T/rd.ic" 2>/dev/null; else tx rdI recv --json --as codex >>"$T/rd.ix" 2>/dev/null; fi
done
tx rdI recv --json --as claude >>"$T/rd.ic" 2>/dev/null; tx rdI recv --json --as codex >>"$T/rd.ix" 2>/dev/null
ok "[reader] interleaved: claude got its addressed and unaddressed ids once each, in order" test "$(rd_ids "$T/rd.ic")" = "i1,i3,i4,i6,i7,i9,i10,i12"
ok "[reader] interleaved: codex got its addressed and unaddressed ids once each, in order" test "$(rd_ids "$T/rd.ix")" = "i2,i3,i5,i6,i8,i9,i11,i12"

# first use: a new reader starts where the legacy cursor is
fresh_machine rdF >/dev/null
tx rdF init --peer user@host --name rdf >/dev/null 2>&1
rd_in rdF f1; rd_in rdF f2; rd_in rdF f3
tx rdF recv >/dev/null 2>&1
ok "[reader] first use: --as claude prints nothing past the legacy cursor" test -z "$(tx rdF recv --json --as claude 2>&1)"
ok "[reader] first use: a read that shows nothing pins state.claude at the legacy value" test "$(cat "$T/rdF/state.claude" 2>/dev/null)" = "3"
ok "[reader] first use: another reader also starts there and pins its own" test -z "$(tx rdF recv --json --as codex 2>&1)" -a "$(cat "$T/rdF/state.codex" 2>/dev/null)" = "3"
ok "[reader] first use: the legacy state is unchanged by the pin" test "$(cat "$T/rdF/state")" = "3"
rd_in rdF f4
ok "[reader] first use: a later unaddressed message is shown" test "$(rd_read rdF --as claude)" = "f4"
ok "[reader] first use: state.claude now exists with the count" test "$(cat "$T/rdF/state.claude")" = "4"
ok "[reader] the legacy cursor is unchanged by a named reader" test "$(cat "$T/rdF/state")" = "3"

# a named reader pins its cursor on first use: later legacy reads do not move it
fresh_machine rdR >/dev/null
tx rdR init --peer user@host --name rdr >/dev/null 2>&1
rd_in rdR m1
tx rdR recv >/dev/null 2>&1
ok "[reader] pin: the first named read shows nothing" test -z "$(tx rdR recv --json --as codex 2>&1)"
ok "[reader] pin: and created state.codex" test "$(cat "$T/rdR/state.codex" 2>/dev/null)" = "1"
rd_in rdR x1 codex
tx rdR recv >/dev/null 2>&1
ok "[reader] pin: a legacy recv in between does not hide codex's mail" test "$(rd_read rdR --as codex)" = "x1"
ok "[reader] pin: and it is shown once only" test -z "$(rd_read rdR --as codex)"
fresh_machine rdQ >/dev/null
tx rdQ init --peer user@host --name rdq >/dev/null 2>&1
tx rdQ recv --all --as claude >/dev/null 2>&1
ok "[reader] pin: recv --all --as claude creates no state.claude" test ! -e "$T/rdQ/state.claude"

# the same through wait
fresh_machine rdS >/dev/null
tx rdS init --peer user@host --name rds >/dev/null 2>&1
rd_in rdS m1
tx rdS recv >/dev/null 2>&1
tx rdS wait --json --as codex --timeout 30 >"$T/rd.s.out" 2>/dev/null &
rd_pid=$!
rd_i=0; while [ ! -e "$T/rdS/state.codex" ] && [ "$rd_i" -lt 100 ]; do sleep 0.1; rd_i=$((rd_i + 1)); done
ok "[reader] pin: wait --as codex creates state.codex at start-up" test "$(cat "$T/rdS/state.codex" 2>/dev/null)" = "1"
rd_in rdS x1 codex
tx rdS recv >/dev/null 2>&1
wait "$rd_pid"; rd_rc=$?
ok "[reader] pin: wait returns 0 with a legacy recv running at about the same time" test "$rd_rc" = "0"
ok "[reader] pin: and shows codex's message" test "$(rd_ids "$T/rd.s.out")" = "x1"
fresh_machine rdT >/dev/null
tx rdT init --peer user@host --name rdt >/dev/null 2>&1
tx rdT wait --as codex --timeout 1 >/dev/null 2>&1; rd_rc=$?
ok "[reader] pin: wait --as codex on a quiet home exits 2" test "$rd_rc" = "2"
ok "[reader] pin: and left state.codex at the legacy value" test "$(cat "$T/rdT/state.codex" 2>/dev/null)" = "0"

# a busy state.lock: wait still times out on time, and pins once the lock is free
fresh_machine rdU >/dev/null
tx rdU init --peer user@host --name rdu >/dev/null 2>&1
# the holder keeps the lock until the test creates the gate file (after wait has exited),
# so nothing depends on how long wait takes; its own 120 s deadline only stops a leaked one
ruby -e 'f = File.open(ARGV[0], File::RDWR | File::CREAT); f.flock(File::LOCK_EX); File.write(ARGV[1], "held")
  i = 0; (sleep 0.05; i += 1) until File.exist?(ARGV[2]) || i > 2400
  File.write(ARGV[3], "released") if File.exist?(ARGV[2])' "$T/rdU/state.lock" "$T/rd.u.held" "$T/rd.u.gate" "$T/rd.u.released" &
rd_holder=$!
wait_for "$T/rd.u.held" held
# wait runs in the background and is polled with a deadline: if it queued for the lock it
# would still be running at the deadline, and the gate is opened so nothing leaks
tx rdU wait --as codex --timeout 1 >/dev/null 2>&1 &
rd_w=$!
rd_i=0; rd_hung=0
while kill -0 "$rd_w" 2>/dev/null; do
  rd_i=$((rd_i + 1))
  if [ "$rd_i" -gt 600 ]; then rd_hung=1; : >"$T/rd.u.gate"; break; fi
  sleep 0.1
done
wait "$rd_w"; rd_rc=$?
ok "[reader] pin: wait --as codex times out, exit 2, with state.lock held" test "$rd_rc" = "2"
ok "[reader] pin: without waiting for the lock" test "$rd_hung" = "0"
ok "[reader] pin: and pinned nothing meanwhile" test ! -e "$T/rdU/state.codex"
: >"$T/rd.u.gate"
wait "$rd_holder" 2>/dev/null
ok "[reader] pin: the holder kept the lock until the test released it" test -e "$T/rd.u.released"
tx rdU wait --as codex --timeout 1 >/dev/null 2>&1
ok "[reader] pin: a later wait pins" test -e "$T/rdU/state.codex"
rd_in rdU u1 codex
ok "[reader] pin: and works" test "$(rd_ids <(tx rdU wait --json --as codex --timeout 5 2>/dev/null))" = "u1"

# wait --as started while state.lock is busy keeps the position it started from: a
# legacy recv queued on the lock reads codex's message first and must not hide it
fresh_machine rdV >/dev/null
tx rdV init --peer user@host --name rdv >/dev/null 2>&1
rd_in rdV m1
tx rdV recv >/dev/null 2>&1
ruby -e 'f = File.open(ARGV[0], File::RDWR | File::CREAT); f.flock(File::LOCK_EX); File.write(ARGV[1], "held"); sleep 0.05 until File.exist?(ARGV[2]); sleep 0.3' "$T/rdV/state.lock" "$T/rd.v.held" "$T/rd.v.gate" &
rd_holder=$!
wait_for "$T/rd.v.held" held
# wait takes its start-up snapshot before its first sleep, and nothing on its path
# sleeps earlier: a stand-in library marks that first sleep, which is the event
# that the snapshot has been taken
mkdir -p "$T/rdlib"
cat >"$T/rdlib/rdsleep.rb" <<'RB'
module RdFirstSleep
  def sleep(*args)
    unless $rd_slept
      $rd_slept = true
      File.write(ENV.fetch("RD_SLEEP_MARK"), "slept")
    end
    super
  end
end
Object.prepend(RdFirstSleep)
RB
RD_SLEEP_MARK="$T/rd.v.slept" TELEX_HOME="$T/rdV" TELEX_SSH="$ROOT/test/fake_ssh" ruby -I "$T/rdlib" -rrdsleep "$ROOT/bin/telex" wait --json --as codex --timeout 20 >"$T/rd.v.out" 2>/dev/null &
rd_pid=$!
ok "[reader] race: the stand-in was loaded and wait has taken its snapshot (first sleep)" wait_for "$T/rd.v.slept" slept 300
rd_in rdV x1 codex
tx rdV recv >"$T/rd.v.legacy" 2>&1 &
rd_lpid=$!
ok "[reader] race: the legacy recv is queued on the busy lock" kill -0 "$rd_lpid"
ok "[reader] race: the legacy cursor has not moved" test "$(cat "$T/rdV/state")" = "1"
ok "[reader] race: wait has not pinned past anything" test ! -e "$T/rdV/state.codex"
: >"$T/rd.v.gate"
wait "$rd_holder" 2>/dev/null; wait "$rd_lpid" 2>/dev/null; wait "$rd_pid"; rd_rc=$?
ok "[reader] race: the legacy recv showed x1" grep -q 'body x1' "$T/rd.v.legacy"
ok "[reader] race: wait exits 0" test "$rd_rc" = "0"
rd_all="$(cat "$T/rd.v.out"; tx rdV recv --json --as codex 2>/dev/null)"
ok "[reader] race: codex gets x1 exactly once, from wait or the next recv" test "$(grep -c '"id":"x1"' <<<"$rd_all")" = "1"

# wait's start-up position is a line index in the inbox file of that moment. A
# compact in the window before the pin renames a new inbox into place and moves
# every cursor file, but not wait's snapshot: wait must then start from 0 (at worst
# a repeat), never skip what arrives later. A stand-in makes only wait's own
# non-blocking state.lock attempts fail until a gate file exists (compact and every
# other command lock as usual); rdsleep marks wait's first sleep, after the snapshot.
cat >"$T/rdlib/rdbusy.rb" <<'RB'
module RdBusyStateLock
  def flock(op)
    return false if path.end_with?("state.lock") && (op & File::LOCK_NB) != 0 && !File.exist?(ENV.fetch("RD_GATE"))

    super
  end
end
File.prepend(RdBusyStateLock)
RB
# rd_cwait MACHINE: start wait --json --as codex under both stand-ins; pid in rd_pid
rd_cwait() {
  RD_GATE="$T/$1.cw.gate" RD_SLEEP_MARK="$T/$1.cw.slept" TELEX_HOME="$T/$1" TELEX_SSH="$ROOT/test/fake_ssh" \
    ruby -I "$T/rdlib" -rrdsleep -rrdbusy "$ROOT/bin/telex" wait --json --as codex --timeout 15 >"$T/$1.cw.out" 2>/dev/null &
  rd_pid=$!
}
# rd_crace MACHINE ID [TO]: m1 read by the legacy reader, wait --as codex snapshots
# cursor 1, compact --keep 0 empties the inbox, ID (to TO) arrives, the gate opens
rd_crace() {
  fresh_machine "$1" >/dev/null
  tx "$1" init --peer user@host --name "$1" >/dev/null 2>&1
  rd_in "$1" m1
  tx "$1" recv >/dev/null 2>&1
  rd_cwait "$1"
  ok "[reader] compact race $2: wait has taken its snapshot (first sleep)" wait_for "$T/$1.cw.slept" slept 300
  ok "[reader] compact race $2: compact removes the read line" test "$(tx "$1" compact --keep 0 2>&1)" = "telex compact: removed 1, kept 0"
  ok "[reader] compact race $2: wait has not pinned" test ! -e "$T/$1/state.codex"
  rd_in "$1" "$2" "${3:-}"
  : >"$T/$1.cw.gate"
  wait "$rd_pid"; rd_rc=$?
  ok "[reader] compact race $2: wait exits 0" test "$rd_rc" = "0"
  ok "[reader] compact race $2: and shows $2" test "$(rd_ids "$T/$1.cw.out")" = "$2"
  ok "[reader] compact race $2: state.codex is the inbox line count" test "$(cat "$T/$1/state.codex" 2>/dev/null)" = "$(inbox_lines "$1")"
  ok "[reader] compact race $2: a following recv --as codex prints nothing" test -z "$(tx "$1" recv --json --as codex 2>&1)"
}
rd_crace rdX y1 codex
rd_crace rdY y2

# compact removes nothing in the window (claude's cursor is 0): no new inbox file,
# line indices unchanged, so the snapshot holds and read lines are not shown again
fresh_machine rdZ >/dev/null
tx rdZ init --peer user@host --name rdz >/dev/null 2>&1
tx rdZ recv --as claude >/dev/null 2>&1
rd_in rdZ m1
rd_in rdZ m2
tx rdZ recv >/dev/null 2>&1
rd_cwait rdZ
ok "[reader] compact keeps all: wait has taken its snapshot (first sleep)" wait_for "$T/rdZ.cw.slept" slept 300
ok "[reader] compact keeps all: compact removes nothing" test "$(tx rdZ compact --keep 0 2>&1 | head -1)" = "telex compact: removed 0, kept 0"
rd_in rdZ y3 codex
: >"$T/rdZ.cw.gate"
wait "$rd_pid"; rd_rc=$?
ok "[reader] compact keeps all: wait exits 0" test "$rd_rc" = "0"
ok "[reader] compact keeps all: and shows only y3, not the read m1 and m2" test "$(rd_ids "$T/rdZ.cw.out")" = "y3"
ok "[reader] compact keeps all: state.codex is the inbox line count" test "$(cat "$T/rdZ/state.codex" 2>/dev/null)" = "3"

# two compactions in the window: the second new inbox file must not pass for the
# one wait started from (a file system may give it the first file's inode number)
fresh_machine rdW >/dev/null
tx rdW init --peer user@host --name rdw >/dev/null 2>&1
rd_in rdW m1
tx rdW recv >/dev/null 2>&1
rd_cwait rdW
ok "[reader] two compacts: wait has taken its snapshot (first sleep)" wait_for "$T/rdW.cw.slept" slept 300
ok "[reader] two compacts: the first removes m1" test "$(tx rdW compact --keep 0 2>&1)" = "telex compact: removed 1, kept 0"
rd_in rdW n1
tx rdW recv >/dev/null 2>&1
ok "[reader] two compacts: the second removes n1" test "$(tx rdW compact --keep 0 2>&1)" = "telex compact: removed 1, kept 0"
rd_in rdW y4 codex
: >"$T/rdW.cw.gate"
wait "$rd_pid"; rd_rc=$?
ok "[reader] two compacts: wait exits 0" test "$rd_rc" = "0"
ok "[reader] two compacts: and shows y4" test "$(rd_ids "$T/rdW.cw.out")" = "y4"

# only mail for another agent: recv says so, wait does not wake
fresh_machine rdB >/dev/null
tx rdB init --peer user@host --name rdb >/dev/null 2>&1
rd_in rdB o1 codex
rd_out="$(tx rdB recv --as claude 2>&1)"; rd_rc=$?
ok "[reader] recv --as claude with only codex mail: exit 0" test "$rd_rc" = "0"
ok "[reader] and says (no new messages)" test "$rd_out" = "(no new messages)"
rd_out="$(tx rdB wait --as claude --timeout 1 2>&1)"; rd_rc=$?
ok "[reader] wait --as claude with only codex mail times out, exit 2" test "$rd_rc" = "2"
ok "[reader] and prints nothing" test -z "$rd_out"
printf 'not json\n' >>"$T/rdB/inbox.jsonl"
tx rdB wait --json --as claude --timeout 30 >"$T/rd.w.out" 2>"$T/rd.w.err" &
rd_pid=$!
ok "[reader] wait --as claude has finished its first look (marker warning)" wait_for "$T/rd.w.err" 'skipping unreadable inbox line' 300
ok "[reader] and goes on blocking" kill -0 "$rd_pid"
rd_in rdB o2 claude
wait "$rd_pid"; rd_rc=$?
ok "[reader] a message for claude wakes it, exit 0" test "$rd_rc" = "0"
ok "[reader] and shows that message only" test "$(rd_ids "$T/rd.w.out")" = "o2"
ok "[reader] codex still finds its message" test "$(rd_read rdB --as codex)" = "o1"

# a message for codex arriving during the block does not wake claude's wait
fresh_machine rdC >/dev/null
tx rdC init --peer user@host --name rdc >/dev/null 2>&1
printf 'not json\n' >>"$T/rdC/inbox.jsonl"
tx rdC wait --json --as claude --timeout 60 >"$T/rd.c.out" 2>"$T/rd.c.err" &
rd_pid=$!
wait_for "$T/rd.c.err" 'skipping unreadable inbox line 1' 300
# an unreadable line wakes the wait, so a warning means it has looked and is blocking again
rd_in rdC k1 codex
printf 'second marker\n' >>"$T/rdC/inbox.jsonl"
ok "[reader] wait looked at the inbox again after codex's message (second marker)" wait_for "$T/rd.c.err" 'skipping unreadable inbox line 3' 300
ok "[reader] wait --as claude stays blocked for codex mail" kill -0 "$rd_pid"
ok "[reader] and printed nothing on stdout" test ! -s "$T/rd.c.out"
ok "[reader] codex then reads that message" test "$(rd_read rdC --as codex)" = "k1"
kill "$rd_pid" 2>/dev/null; wait "$rd_pid" 2>/dev/null

# a hand-appended line with an invalid to is shown to every reader
fresh_machine rdD >/dev/null
tx rdD init --peer user@host --name rdd >/dev/null 2>&1
printf '{"id":"bad1","from":"p","type":"message","body":"b","to":"Bad!"}\n' >>"$T/rdD/inbox.jsonl"
ok "[reader] an invalid to is shown to claude" test "$(rd_read rdD --as claude)" = "bad1"
ok "[reader] an invalid to is shown to codex" test "$(rd_read rdD --as codex)" = "bad1"
ok "[reader] an invalid to is shown to the legacy reader" test "$(rd_read rdD)" = "bad1"

# invalid reader names
for rd_bad in lock 'Bad!'; do
  rd_out="$(tx rdD recv --as "$rd_bad" 2>&1)"; rd_rc=$?
  ok "[reader] recv --as $rd_bad exits 1" test "$rd_rc" = "1"
  ok "[reader] recv --as $rd_bad says invalid agent name" grep -q 'invalid agent name' <<<"$rd_out"
done
ok "[reader] state.lock holds no digits afterwards" test -z "$(tr -dc '0-9' <"$T/rdD/state.lock")"
rd_out="$(tx rdD recv --as $'a\nb' 2>&1)"; rd_rc=$?
ok "[reader] --as with a newline exits 1" test "$rd_rc" = "1"
ok "[reader] and gives a one-line error" test "$(rd_lines "$rd_out")" = "1"
rd_out="$(tx rdD send --to-agent $'a\nb' x 2>&1)"
ok "[reader] --to-agent with a newline gives a one-line error" test "$(rd_lines "$rd_out")" = "1"
rd_out="$(TELEX_AGENT=$'a\x01b' tx rdD recv 2>&1)"
ok "[reader] TELEX_AGENT with a control character gives a one-line error" test "$(rd_lines "$rd_out")" = "1"
for rd_w in wait watch; do
  tx rdD $rd_w --as 'Bad!' >"$T/rd.bw" 2>&1; rd_rc=$?
  ok "[reader] $rd_w --as Bad! exits 1" test "$rd_rc" = "1"
  ok "[reader] $rd_w --as Bad! says invalid agent name" grep -q 'invalid agent name' "$T/rd.bw"
done

# damaged named cursors
fresh_machine rdG >/dev/null
tx rdG init --peer user@host --name rdg >/dev/null 2>&1
rd_in rdG g1 claude; rd_in rdG g2
printf 'garbage' >"$T/rdG/state.claude"
ok "[reader] a garbage state.claude counts as 0" test "$(rd_read rdG --as claude)" = "g1,g2"
ok "[reader] and is repaired" test "$(cat "$T/rdG/state.claude")" = "2"
printf '99999' >"$T/rdG/state.claude"
ok "[reader] an oversized state.claude counts as 0" test "$(rd_read rdG --as claude)" = "g1,g2"
ok "[reader] and is repaired too" test "$(cat "$T/rdG/state.claude")" = "2"
rm -f "$T/rdG/state.claude"
for rd_k in fifo symlink; do
  case "$rd_k" in
    fifo) mkfifo "$T/rdG/state.claude" ;;
    symlink) printf 3 >"$T/rdG.target"; ln -s "$T/rdG.target" "$T/rdG/state.claude" ;;
  esac
  for rd_c in "recv --as claude" "wait --as claude --timeout 2"; do
    # shellcheck disable=SC2086
    run_bounded 10 "$T/rd.k.out" tx rdG $rd_c; rd_rc=$?
    ok "[reader] $rd_c with a $rd_k as state.claude exits 1 without hanging" test "$rd_rc" = "1"
    ok "[reader] $rd_c with a $rd_k is one cannot-use line" test "$(grep -c '' "$T/rd.k.out")" = "1"
    ok "[reader] $rd_c with a $rd_k names state.claude" grep -q "^telex: cannot use $T/rdG/state.claude: " "$T/rd.k.out"
  done
  rm -f "$T/rdG/state.claude"
done

# watch
fresh_machine rdW >/dev/null; fresh_machine rdWP >/dev/null
tx rdW init --peer user@host --name rdw >/dev/null 2>&1
FAKE_SSH_MODE=down FAKE_PEER_HOME="$T/rdWP" tx rdW send "queued" >/dev/null 2>&1
rd_in rdW w1 claude; rd_in rdW w2 codex; rd_in rdW w3
rd_out="$(FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/rdWP" tx rdW watch --as claude 2>&1)"
ok "[reader] watch --as claude flushes the outbox" test "$(outbox_lines rdW)" = "0"
ok "[reader] watch --as claude shows claude's mail" grep -q 'body w1' <<<"$rd_out"
ok "[reader] watch --as claude shows unaddressed mail" grep -q 'body w3' <<<"$rd_out"
fails "[reader] watch --as claude does not show codex's mail" grep -q 'body w2' <<<"$rd_out"
ok "[reader] watch leaves codex's mail unread for codex" test "$(rd_read rdW --as codex)" = "w2,w3"
fails "[reader] watch still rejects another argument" tx rdW watch extra
fails "[reader] watch rejects --as together with an argument" tx rdW watch --as claude extra

# human output
fresh_machine rdH >/dev/null
tx rdH init --peer user@host --name rdh >/dev/null 2>&1
rd_in rdH h1 codex message claude; rd_in rdH h2
rd_out="$(tx rdH recv --as codex 2>&1)"
ok "[reader] the header of an addressed message shows /agent and to" grep -qxF '── from @peer/claude to codex at t ──' <<<"$rd_out"
ok "[reader] the header of a plain message is unchanged" grep -qxF '── from @peer at t ──' <<<"$rd_out"

# patches
fresh_machine rdP >/dev/null
tx rdP init --peer user@host --name rdp >/dev/null 2>&1
rd_in rdP pc claude patch; rd_in rdP px codex patch
tx rdP recv --as claude --save-patches "$T/rdP.patches" >/dev/null 2>&1
ok "[reader] --save-patches with --as claude saves claude's patch" test -f "$T/rdP.patches/pc.patch"
ok "[reader] and not codex's" test ! -e "$T/rdP.patches/px.patch"

# environment default
fresh_machine rdE >/dev/null
tx rdE init --peer user@host --name rde >/dev/null 2>&1
rd_in rdE e1 claude; rd_in rdE e2 codex; rd_in rdE e3
ok "[reader] TELEX_AGENT=claude recv behaves as --as claude" test "$(TELEX_AGENT=claude rd_read rdE)" = "e1,e3"
ok "[reader] and used state.claude, not state" test "$(cat "$T/rdE/state.claude")" = "3" -a ! -s "$T/rdE/state"
ok "[reader] --as overrides TELEX_AGENT" test "$(TELEX_AGENT=claude rd_read rdE --as codex)" = "e2,e3"

rd_help="$(tx rdE help 2>&1)"
ok "[reader] help lists --as for recv" grep -q 'telex recv .*--as NAME' <<<"$rd_help"
ok "[reader] help lists --as for wait" grep -q 'telex wait .*--as NAME' <<<"$rd_help"
ok "[reader] help lists --as for watch" grep -q 'telex watch .*--as NAME' <<<"$rd_help"
}

part_p34() {
# ---- compact with several cursors: cut at the smallest reader cursor
# cm_seed MACHINE: ten messages m1..m10 on an initialised machine; to: claude (odd), codex (even), none for m5 and m10
cm_seed() {
  fresh_machine "$1" >/dev/null
  tx "$1" init --peer user@host --name "$1" >/dev/null 2>&1
  rm -f "$T/$1/state"
  ruby -Eutf-8 -rjson -e 'to = { 1 => "claude", 2 => "codex", 3 => "claude", 4 => "codex", 6 => "codex", 7 => "claude", 8 => "codex", 9 => "claude" }
    File.write(ARGV[0], (1..10).map { |i| h = { "id" => "m#{i}", "from" => "x", "at" => "t", "received_at" => "t", "type" => "message", "body" => "body m#{i}" }
      h["to"] = to[i] if to[i]
      JSON.generate(h) + "\n" }.join)' "$T/$1/inbox.jsonl"
}
# cm_ids FILE: the ids in a --json output, comma-joined
cm_ids() { ruby -Eutf-8 -rjson -e 'puts File.readlines(ARGV[0]).map { |l| JSON.parse(l)["id"] }.join(",")' "$1"; }
# cm_read MACHINE ARGS...: recv --json with ARGS as comma-joined ids
cm_read() { local m="$1"; shift; tx "$m" recv --json "$@" >"$T/cm.read" 2>/dev/null; cm_ids "$T/cm.read"; }
cm_state() { cat "$T/$1/state${2:-}" 2>/dev/null; }

# two named cursors, no legacy state
cm_seed cmA
printf 8 >"$T/cmA/state.claude"; printf 3 >"$T/cmA/state.codex"
cm_out="$(tx cmA compact --keep 0 2>&1)"
ok "[compact] cuts at the smallest cursor: removed 3, kept 0" test "$(head -n1 <<<"$cm_out")" = "telex compact: removed 3, kept 0"
ok "[compact] names the holder: reader codex" test "$(sed -n 2p <<<"$cm_out")" = "telex compact: held back by reader codex (cursor 3 of 10 messages)"
ok "[compact] output is exactly two lines" test "$(grep -c '' <<<"$cm_out")" = "2"
ok "[compact] state.claude moved to 5" test "$(cm_state cmA .claude)" = "5"
ok "[compact] state.codex moved to 0" test "$(cm_state cmA .codex)" = "0"
ok "[compact] no legacy state file was created" test ! -e "$T/cmA/state"
ok "[compact] seven lines remain" test "$(inbox_ids cmA)" = "m4,m5,m6,m7,m8,m9,m10"
ok "[compact] codex then reads exactly its unread messages" test "$(cm_read cmA --as codex)" = "m4,m5,m6,m8,m10"
ok "[compact] claude then reads exactly its unread messages" test "$(cm_read cmA --as claude)" = "m9,m10"
ok "[compact] nothing is left for either reader" test "$(cm_read cmA --as codex)" = "" -a "$(cm_read cmA --as claude)" = ""

# a legacy cursor holds back the lot
cm_seed cmB
printf 8 >"$T/cmB/state.claude"; printf 3 >"$T/cmB/state.codex"; printf 2 >"$T/cmB/state"
cm_out="$(tx cmB compact --keep 0 2>&1)"
ok "[compact] legacy state at 2: removed 2" test "$(head -n1 <<<"$cm_out")" = "telex compact: removed 2, kept 0"
ok "[compact] second line names the unnamed reader" test "$(sed -n 2p <<<"$cm_out")" = "telex compact: held back by the unnamed reader (state) (cursor 2 of 10 messages)"
ok "[compact] all three cursors shift by 2" test "$(cm_state cmB)" = "0" -a "$(cm_state cmB .claude)" = "6" -a "$(cm_state cmB .codex)" = "1"
ok "[compact] the legacy reader still sees m3..m10" test "$(cm_read cmB)" = "m3,m4,m5,m6,m7,m8,m9,m10"
ok "[compact] codex still sees m4..m10 for it" test "$(cm_read cmB --as codex)" = "m4,m5,m6,m8,m10"

# ties
cm_seed cmC
printf 4 >"$T/cmC/state.codex"; printf 4 >"$T/cmC/state"; printf 9 >"$T/cmC/state.claude"
ok "[compact] unnamed beats named on a tie" test "$(tx cmC compact --keep 0 2>&1 | sed -n 2p)" = "telex compact: held back by the unnamed reader (state) (cursor 4 of 10 messages)"
cm_seed cmD
printf 4 >"$T/cmD/state.codex"; printf 4 >"$T/cmD/state.claude"; printf 9 >"$T/cmD/state.zed"
ok "[compact] alphabetically first named reader on a tie" test "$(tx cmD compact --keep 0 2>&1 | sed -n 2p)" = "telex compact: held back by reader claude (cursor 4 of 10 messages)"
cm_seed cmE
printf 5 >"$T/cmE/state.codex"; printf 5 >"$T/cmE/state.claude"
ok "[compact] equal cursors: one line only" test "$(tx cmE compact --keep 0 2>&1)" = "telex compact: removed 5, kept 0"
cm_seed cmF
printf 6 >"$T/cmF/state.codex"
ok "[compact] a single cursor: one line only" test "$(tx cmF compact --keep 0 2>&1)" = "telex compact: removed 6, kept 0"
ok "[compact] and the single named cursor moved, not state" test "$(cm_state cmF .codex)" = "0" -a ! -e "$T/cmF/state"

# --keep with two cursors
cm_seed cmG
printf 8 >"$T/cmG/state.claude"; printf 6 >"$T/cmG/state.codex"
ok "[compact] --keep 2 with cursors 8 and 6: removed 4, kept 2" test "$(tx cmG compact --keep 2 2>&1 | head -n1)" = "telex compact: removed 4, kept 2"
ok "[compact] cursors become 4 and 2" test "$(cm_state cmG .claude)" = "4" -a "$(cm_state cmG .codex)" = "2"
ok "[compact] six lines remain" test "$(inbox_ids cmG)" = "m5,m6,m7,m8,m9,m10"

# garbage and oversized cursors count as 0
cm_seed cmH
printf 8 >"$T/cmH/state.claude"; printf 'garbage' >"$T/cmH/state.codex"
cm_out="$(tx cmH compact --keep 0 2>&1)"
ok "[compact] a garbage cursor counts as 0: nothing removed" test "$(head -n1 <<<"$cm_out")" = "telex compact: removed 0, kept 0"
ok "[compact] and it is named as the holder" test "$(sed -n 2p <<<"$cm_out")" = "telex compact: held back by reader codex (cursor 0 of 10 messages)"
ok "[compact] no cursor moved forward" test "$(cm_state cmH .claude)" = "8" -a "$(cm_state cmH .codex)" = "0"
ok "[compact] inbox untouched" test "$(inbox_lines cmH)" = "10"
cm_seed cmI
printf 8 >"$T/cmI/state.claude"; printf 99 >"$T/cmI/state.codex"
ok "[compact] an oversized cursor counts as 0 too" test "$(tx cmI compact --keep 0 2>&1 | head -n1)" = "telex compact: removed 0, kept 0"
ok "[compact] and claude's cursor is unchanged" test "$(cm_state cmI .claude)" = "8"

# files that are not cursors are ignored
cm_seed cmJ
printf 8 >"$T/cmJ/state.claude"; printf 1234 >"$T/cmJ/state.lock"; printf 0 >"$T/cmJ/state.claude.123.tmp"; printf 0 >"$T/cmJ/state.Bad"; printf 0 >"$T/cmJ/state.has space"
cm_out="$(tx cmJ compact --keep 0 2>&1)"
ok "[compact] state.lock, *.tmp and bad names are ignored" test "$cm_out" = "telex compact: removed 8, kept 0"
ok "[compact] state.lock was not rewritten" test "$(cat "$T/cmJ/state.lock")" = "1234"
ok "[compact] the stray tmp file was not rewritten" test "$(cat "$T/cmJ/state.claude.123.tmp")" = "0"
ok "[compact] state.claude moved to 0" test "$(cm_state cmJ .claude)" = "0"

# no state files at all: as before
cm_seed cmK
cm_out="$(tx cmK compact --keep 4 2>&1)"
ok "[compact] no state files: output as before" test "$cm_out" = "telex compact: removed 0, kept 0"
ok "[compact] and the legacy state is written as 0" test "$(cm_state cmK)" = "0"
ok "[compact] and no named cursor was invented" test "$(ls "$T/cmK" | grep -c '^state\.')" = "1"

# a state file that is not a regular file
cm_seed cmL
printf 8 >"$T/cmL/state.claude"; ln -s state.claude "$T/cmL/state.codex"
cm_err="$(tx cmL compact --keep 0 2>&1 >/dev/null)"; cm_rc=$?
ok "[compact] a symlinked cursor exits 1" test "$cm_rc" = "1"
ok "[compact] and says cannot use <path> in one line" test "$(grep -c '' <<<"$cm_err")" = "1" -a "$(grep -c "^telex: cannot use $T/cmL/state.codex: " <<<"$cm_err")" = "1"
ok "[compact] the inbox is unchanged" test "$(inbox_lines cmL)" = "10"
ok "[compact] and state.claude too" test "$(cm_state cmL .claude)" = "8"
cm_seed cmM
printf 8 >"$T/cmM/state.claude"; mkfifo "$T/cmM/state.codex"
cm_err="$(tx cmM compact --keep 0 2>&1 >/dev/null </dev/null)"; cm_rc=$?
ok "[compact] a FIFO cursor exits 1 without blocking" test "$cm_rc" = "1" -a "$(grep -c "^telex: cannot use $T/cmM/state.codex: " <<<"$cm_err")" = "1"
ok "[compact] the inbox is unchanged (FIFO)" test "$(inbox_lines cmM)" = "10"

# a torn tail survives with several cursors
cm_seed cmN
printf 6 >"$T/cmN/state.claude"; printf 4 >"$T/cmN/state.codex"
printf '%s' '{"id":"torn","bod' >>"$T/cmN/inbox.jsonl"
cm_out="$(tx cmN compact --keep 0 2>&1)"
ok "[compact] torn tail: M counts complete lines only" test "$(sed -n 2p <<<"$cm_out")" = "telex compact: held back by reader codex (cursor 4 of 10 messages)"
ok "[compact] the torn tail is kept" test "$(tail -c 17 "$T/cmN/inbox.jsonl")" = '{"id":"torn","bod'
ok "[compact] no temp file left" test -z "$(ls "$T/cmN" | grep '\.tmp$')"

# the inbox rename fails after the cursors were written: no reader misses an unread message
cm_rename_fail() {
  TELEX_HOME="$1" TELEX_BIN="$ROOT/bin/telex" ruby -Eutf-8 -e '
    class << File
      alias_method :__rename, :rename
      def rename(from, to); raise Errno::EIO, to if to.to_s.end_with?("/inbox.jsonl"); __rename(from, to); end
    end
    ARGV.replace(%w[compact --keep 0])
    load ENV["TELEX_BIN"]'
}
cm_seed cmO
printf 8 >"$T/cmO/state.claude"; printf 3 >"$T/cmO/state.codex"
cm_err="$(cm_rename_fail "$T/cmO" 2>&1 >/dev/null)"; cm_rc=$?
ok "[compact] a failing inbox rename exits 1 with one telex: line" test "$cm_rc" = "1" -a "$(grep -c '' <<<"$cm_err")" = "1" -a "$(grep -c '^telex: ' <<<"$cm_err")" = "1"
ok "[compact] the inbox is unchanged after the failed rename" test "$(inbox_lines cmO)" = "10"
ok "[compact] cursors were written first" test "$(cm_state cmO .claude)" = "5" -a "$(cm_state cmO .codex)" = "0"
cm_cl="$(cm_read cmO --as claude)"; cm_cx="$(cm_read cmO --as codex)"
ok "[compact] claude still sees its unread m9 and m10" grep -q 'm9,m10$' <<<"$cm_cl"
ok "[compact] claude may only repeat read ones (m7, m9... after cursor 5)" test "$cm_cl" = "m7,m9,m10"
ok "[compact] codex sees everything for it from the start" test "$cm_cx" = "m2,m4,m5,m6,m8,m10"
ok "[compact] no temp file left after the failed rename" test -z "$(ls "$T/cmO" | grep '\.tmp$')"

# many ingests racing repeated compactions while two readers poll
fresh_machine cmR >/dev/null
tx cmR init --peer user@host --name cmr >/dev/null 2>&1
tx cmR recv --as one >/dev/null 2>&1; tx cmR recv --as two >/dev/null 2>&1
: >"$T/cmR.one"; : >"$T/cmR.two"
cm_pids=()
for w in 1 2 3 4; do
  # the last ingest of every writer waits for the marker the compaction loop writes after
  # its second round (60 s deadline, only for a loop that never gets there), so at least
  # two rounds always run while the writers are still live
  ( for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
      if [ "$i" = 12 ]; then
        cm_w=0; while [ ! -e "$T/cmR.round2" ] && [ "$cm_w" -lt 600 ]; do sleep 0.1; cm_w=$((cm_w + 1)); done
        [ -e "$T/cmR.round2" ] && : >"$T/cmR.after.$w"
      fi
      printf '{"id":"w%s-%s","body":"x"}' "$w" "$i" | tx cmR ingest >/dev/null 2>&1
    done ) &
  cm_pids+=($!)
done
cm_alive() { local wp; for wp in "${cm_pids[@]}"; do kill -0 "$wp" 2>/dev/null && return 0; done; return 1; }
cm_rounds=0
while cm_alive && [ "$cm_rounds" -lt 400 ]; do
  tx cmR recv --json --as one >>"$T/cmR.one" 2>/dev/null
  tx cmR compact --keep 0 >/dev/null 2>&1
  tx cmR recv --json --as two >>"$T/cmR.two" 2>/dev/null
  tx cmR compact --keep 0 >/dev/null 2>&1
  cm_rounds=$((cm_rounds + 1))
  [ "$cm_rounds" -eq 2 ] && : >"$T/cmR.round2"
done
wait
tx cmR recv --json --as one >>"$T/cmR.one" 2>/dev/null
tx cmR recv --json --as two >>"$T/cmR.two" 2>/dev/null
ok "[compact] compact ran while ingests were in flight" test "$cm_rounds" -ge 2
ok "[compact] the compaction loop wrote its marker after round 2" test -e "$T/cmR.round2"
ok "[compact] every writer's last ingest came after that marker" test "$(ls "$T"/cmR.after.* 2>/dev/null | wc -l | tr -d ' ')" = "4"
for cm_who in one two; do
  cm_missing="$(ruby -Eutf-8 -rjson -e 'want = (1..4).flat_map { |w| (1..12).map { |i| "w#{w}-#{i}" } }
    have = File.readlines(ARGV[0]).map { |l| JSON.parse(l)["id"] }
    puts((want - have).size)' "$T/cmR.$cm_who")"
  ok "[compact] reader $cm_who was shown every id" test "$cm_missing" = "0"
  ok "[compact] reader $cm_who was shown no id twice" test "$(ruby -Eutf-8 -rjson -e 'ids = File.readlines(ARGV[0]).map { |l| JSON.parse(l)["id"] }; puts ids.size - ids.uniq.size' "$T/cmR.$cm_who")" = "0"
done

# help text
cm_help="$(tx cmA help 2>&1 | sed -n '/^  telex compact/,/^  telex watch/p')"
ok "[compact] usage says the smallest cursor decides" grep -qi 'smallest' <<<"$cm_help"
}

part_p35() {
# ---- send --local: deliver to this machine's own inbox, no ssh, no outbox
fresh_machine lcA >/dev/null
tx lcA init --peer user@host --name lca >/dev/null 2>&1
lc_send() { FAKE_SSH_MODE=missing FAKE_SSH_LOG="$T/lc.log" tx lcA send "$@"; }
: >"$T/lc.log"; rm -f "$T/lc.log"
lc_out="$(printf 'hello codex' | lc_send --local --to-agent codex --as claude - 2>"$T/lc.err")"; lc_rc=$?
lc_id="$(sed -n 's/^delivered locally (message) \[\(.*\)\]$/\1/p' <<<"$lc_out")"
ok "[local] send --local exits 0" test "$lc_rc" = "0"
ok "[local] prints exactly delivered locally (message) [id]" test -n "$lc_id" -a "$(grep -c '' <<<"$lc_out")" = "1"
ok "[local] nothing on stderr" test ! -s "$T/lc.err"
ok "[local] the inbox gained exactly one line" test "$(inbox_lines lcA)" = "1"
lc_line="$(ruby -Eutf-8 -rjson -e 'h = JSON.parse(File.readlines(ARGV[0]).last); puts [h["id"], h["to"], h["agent"], h["from"], h["type"], h["body"], h["received_at"].to_s.empty? ? "norecv" : "recv"].join("|")' "$T/lcA/inbox.jsonl")"
ok "[local] envelope: id, to codex, agent claude, from lca, type, body, received_at" test "$lc_line" = "$lc_id|codex|claude|lca|message|hello codex|recv"
ok "[local] the fake ssh was never run" test ! -s "$T/lc.log"
ok "[local] no outbox was written" test "$(outbox_lines lcA)" = "0"
ok "[local] no flush or outbox lock file was created" test ! -e "$T/lcA/flush.lock" -a ! -e "$T/lcA/outbox.lock"
ok "[local] recv --as codex shows it" test "$(tx lcA recv --json --as codex 2>/dev/null | ruby -Eutf-8 -rjson -e 'puts $stdin.each_line.map { |l| JSON.parse(l)["id"] }.join(",")')" = "$lc_id"
ok "[local] recv --as claude does not" test -z "$(tx lcA recv --json --as claude 2>/dev/null)"

# argument text and the other body sources
lc_out="$(lc_send --local --to-agent codex "arg text" 2>&1)"
ok "[local] argument text works" test "${lc_out#delivered locally (message) [}" != "$lc_out" -a "$(inbox_lines lcA)" = "2"
lc_send --local --type prompt --to-agent codex "a prompt" >"$T/lc.o" 2>&1
ok "[local] --type prompt prints and stores type prompt" grep -q '^delivered locally (prompt) \[' "$T/lc.o"
ok "[local] stored type is prompt" test "$(ruby -Eutf-8 -rjson -e 'puts JSON.parse(File.readlines(ARGV[0]).last)["type"]' "$T/lcA/inbox.jsonl")" = "prompt"
printf -- '--- a\n+++ b\n' >"$T/lc.patch"
lc_send --local --patch "$T/lc.patch" --to-agent codex >"$T/lc.o" 2>&1
ok "[local] --patch prints and stores type patch" grep -q '^delivered locally (patch) \[' "$T/lc.o"
ok "[local] stored patch type and body" test "$(ruby -Eutf-8 -rjson -e 'h = JSON.parse(File.readlines(ARGV[0]).last); puts [h["type"], h["body"]].join("|")' "$T/lcA/inbox.jsonl")" = "patch|$(cat "$T/lc.patch")"
lc_repo="$T/lcrepo"; mkdir -p "$lc_repo"
( cd "$lc_repo" && git init -q . && printf 'one\n' >f && git add f && git -c user.name=t -c user.email=t@t commit -qm i && printf 'two\n' >f \
  && FAKE_SSH_MODE=missing FAKE_SSH_LOG="$T/lc.log" TELEX_HOME="$T/lcA" TELEX_SSH="$ROOT/test/fake_ssh" "$ROOT/bin/telex" send --local --diff --to-agent codex >"$T/lc.o" 2>&1 )
ok "[local] --diff prints delivered locally (patch)" grep -q '^delivered locally (patch) \[' "$T/lc.o"
ok "[local] five inbox lines now" test "$(inbox_lines lcA)" = "5"
ok "[local] ssh still never ran" test ! -s "$T/lc.log"

# argument errors write nothing
lc_before="$(inbox_lines lcA)"
lc_err="$(lc_send --local "no agent" 2>&1 >/dev/null)"; lc_rc=$?
ok "[local] without --to-agent exits 1 with the message" test "$lc_rc" = "1" -a "$lc_err" = "telex: --local needs --to-agent NAME"
lc_err="$(lc_send --local --to user@host --to-agent codex "x" 2>&1 >/dev/null)"; lc_rc=$?
ok "[local] with --to exits 1 with the message" test "$lc_rc" = "1" -a "$lc_err" = "telex: --local cannot be combined with --to"
lc_err="$(lc_send --local --to user@host "x" 2>&1 >/dev/null)"
ok "[local] --local --to without --to-agent reports --to first" test "$lc_err" = "telex: --local cannot be combined with --to"
lc_err="$(lc_send --local --to-agent codex 2>&1 </dev/null >/dev/null)"
ok "[local] an empty body is refused" test -n "$lc_err"
ok "[local] argument errors wrote nothing" test "$(inbox_lines lcA)" = "$lc_before" -a ! -s "$T/lc.log"
fresh_machine lcN >/dev/null
lc_err="$(FAKE_SSH_LOG="$T/lc.log" tx lcN send --local --to-agent codex hi 2>&1 >/dev/null)"; lc_rc=$?
ok "[local] an uninitialised home gives the usual error and writes nothing" test "$lc_rc" = "1" -a -n "$lc_err" -a ! -e "$T/lcN/inbox.jsonl"

# size and encoding limits
ruby -e 'print "x" * 8_400_000' >"$T/lc.big"
lc_err="$(lc_send --local --to-agent codex - <"$T/lc.big" 2>&1 >/dev/null)"; lc_rc=$?
ok "[local] an over-limit body is refused, naming the limit" test "$lc_rc" = "1" -a -n "$(grep '8388608' <<<"$lc_err")"
printf '\377\376 bad\n' >"$T/lc.bad"
lc_err="$(lc_send --local --to-agent codex - <"$T/lc.bad" 2>&1 >/dev/null)"; lc_rc=$?
ok "[local] invalid UTF-8 is refused as for a normal send" test "$lc_rc" = "1" -a "$lc_err" = "telex: message is not valid UTF-8 — telex carries text only"
ok "[local] refused bodies wrote nothing" test "$(inbox_lines lcA)" = "$lc_before"

# a queued outbox is neither flushed nor extended
fresh_machine lcQ >/dev/null
tx lcQ init --peer user@host --name lcq >/dev/null 2>&1
FAKE_SSH_MODE=down tx lcQ send "queued-first" >/dev/null 2>&1
lc_ob="$(cat "$T/lcQ/outbox.jsonl")"
rm -f "$T/lcq.log"
lc_err="$(FAKE_SSH_MODE=deliver FAKE_PEER_HOME="$T/lcA" FAKE_SSH_LOG="$T/lcq.log" tx lcQ send --local --to-agent codex "local-one" 2>&1 >"$T/lcq.o")"
ok "[local] with a queued message: no warning on stderr" test -z "$lc_err"
ok "[local] with a queued message: delivered locally" grep -q '^delivered locally (message) \[' "$T/lcq.o"
ok "[local] outbox is byte-identical" test "$(cat "$T/lcQ/outbox.jsonl")" = "$lc_ob"
ok "[local] ssh never ran with a queued outbox" test ! -s "$T/lcq.log"
ok "[local] the local message is in this inbox, the queued one is not" test "$(inbox_lines lcQ)" = "1" -a "$(body_count lcQ inbox local-one)" = "1"

# concurrency: twenty local sends racing ingests
fresh_machine lcR >/dev/null
tx lcR init --peer user@host --name lcr >/dev/null 2>&1
lc_pids=()
for i in $(seq 1 20); do
  ( tx lcR send --local --to-agent codex "local-$i" >/dev/null 2>&1 ) &
  lc_pids+=($!)
  ( printf '{"id":"ing-%s","body":"ingest-%s"}' "$i" "$i" | tx lcR ingest >/dev/null 2>&1 ) &
  lc_pids+=($!)
done
wait
lc_chk="$(ruby -Eutf-8 -rjson -e 'ids = []; bad = 0
  File.readlines(ARGV[0]).each { |l| begin; ids << JSON.parse(l)["id"]; rescue; bad += 1; end }
  locals = File.readlines(ARGV[0]).count { |l| (JSON.parse(l)["body"] =~ /\Alocal-/ rescue nil) }
  puts [ids.size, ids.uniq.size, bad, locals, ids.count { |i| i.start_with?("ing-") }].join(",")' "$T/lcR/inbox.jsonl")"
ok "[local] 40 whole lines, every id once, 20 local, 20 ingested" test "$lc_chk" = "40,40,0,20,20"

# help
lc_help="$(tx lcA help 2>&1)"
ok "[local] help lists --local" grep -q -- '--local' <<<"$lc_help"
}

part_p36() {
# ---- agent addressing: the hook, both skills, the Codex watcher and the docs
# hn_in MACHINE ID [TO] [AGENT]: ingest an envelope with body "body ID"
hn_in() {
  ruby -Eutf-8 -rjson -e 'h = { "id" => ARGV[0], "from" => "peer", "at" => "t", "type" => "message", "body" => "body #{ARGV[0]}" }
    h["to"] = ARGV[1] unless ARGV[1].to_s.empty?
    h["agent"] = ARGV[2] unless ARGV[2].to_s.empty?
    File.write(ARGV[3], JSON.generate(h))' "$2" "${3:-}" "${4:-}" "$T/$2.json"
  ingest_in "$1" "$T/$2.json" >/dev/null 2>&1
}
# hn_hook MACHINE [ENV=VALUE]...: run the hook for MACHINE, print its additionalContext
hn_hook() {
  local m="$1"; shift
  echo '{}' | env TELEX_HOOK_TIMEOUT=30 TELEX_HOME="$T/$m" PATH="$ROOT/bin:$PATH" "$@" python3 "$ROOT/bin/telex_hook.py" |
    python3 -c 'import json,sys
d = sys.stdin.read()
print(json.loads(d)["hookSpecificOutput"]["additionalContext"] if d.strip() else "")'
}
hn_seed() {
  fresh_machine "$1" >/dev/null
  tx "$1" init --peer user@host --name "$1" >/dev/null 2>&1
  hn_in "$1" u1; hn_in "$1" c1 claude codex; hn_in "$1" x1 codex claude
}

hn_seed hnA
hn_ctx="$(hn_hook hnA)"
ok "[integration] hook shows unaddressed mail" grep -q 'body u1' <<<"$hn_ctx"
ok "[integration] hook shows mail addressed to claude" grep -q 'body c1' <<<"$hn_ctx"
fails "[integration] hook does not show mail addressed to codex" grep -q 'body x1' <<<"$hn_ctx"
ok "[integration] hook counts only what it shows" grep -q 'You have 2 new telex message' <<<"$hn_ctx"
ok "[integration] hook line names the sender's agent and the addressee" grep -q 'from peer/codex to claude' <<<"$hn_ctx"
ok "[integration] hook line for unaddressed mail has neither" grep -qE 'from peer at t: body u1' <<<"$hn_ctx"
ok "[integration] hook left codex's mail for codex" test "$(tx hnA recv --json --as codex 2>/dev/null | grep -c .)" = "2"
ok "[integration] hook created state.claude" test -f "$T/hnA/state.claude"
ok "[integration] hook left the legacy state alone" test ! -s "$T/hnA/state"
test -z "$(hn_hook hnA)"; ok "[integration] hook shows nothing the second time" test $? -eq 0

# the hook always reads as claude: an inherited TELEX_AGENT changes nothing, and an
# invalid one (which makes plain telex commands die) does not make the hook fail
hn_seed hnB
hn_ctx="$(hn_hook hnB TELEX_AGENT=codex)"
ok "[integration] TELEX_AGENT=codex: hook still reads as claude" grep -q 'body c1' <<<"$hn_ctx"
fails "[integration] TELEX_AGENT=codex: hook does not show codex's mail" grep -q 'body x1' <<<"$hn_ctx"
ok "[integration] TELEX_AGENT=codex: hook created state.claude" test -f "$T/hnB/state.claude"
fails "[integration] TELEX_AGENT=codex: hook did not create state.codex" test -f "$T/hnB/state.codex"
ok "[integration] TELEX_AGENT=codex: codex's mail is still unread for codex" test "$(tx hnB recv --json --as codex 2>/dev/null | grep -c .)" = "2"

hn_seed hnC
hn_ctx="$(hn_hook hnC 'TELEX_AGENT=Bad!')"
ok "[integration] TELEX_AGENT='Bad!': hook reads as claude" grep -q 'body c1' <<<"$hn_ctx"
ok "[integration] TELEX_AGENT='Bad!': hook created state.claude" test -f "$T/hnC/state.claude"
ok "[integration] TELEX_AGENT='Bad!': hook does not report a failure" grep -q 'You have 2 new telex message' <<<"$hn_ctx"
hn_seed hnD
hn_ctx="$(hn_hook hnD TELEX_AGENT=lock)"
ok "[integration] TELEX_AGENT=lock: hook reads as claude" grep -q 'body c1' <<<"$hn_ctx"
ok "[integration] TELEX_AGENT=lock: hook created state.claude" test -f "$T/hnD/state.claude"

# a patch: the hook points at the reader-neutral way to save it
fresh_machine hnE >/dev/null
tx hnE init --peer user@host --name hne >/dev/null 2>&1
ruby -Eutf-8 -rjson -e 'File.write(ARGV[0], JSON.generate("id" => "pt1", "from" => "peer", "at" => "t", "type" => "patch", "to" => "claude", "body" => "diff --git a/x b/x\n+l\n"))' "$T/pt1.json"
ingest_in hnE "$T/pt1.json" >/dev/null 2>&1
hn_ctx="$(hn_hook hnE)"
hn_flat="$(tr -s ' \n' ' ' <<<"$hn_ctx")"
ok "[integration] hook tells the agent to save patches with recv --all --save-patches" grep -qF 'telex recv --all --save-patches' <<<"$hn_flat"
fails "[integration] hook no longer points at the unnamed recv --save-patches" grep -qF 'telex recv --save-patches' <<<"$hn_flat"
ok "[integration] hook says to apply only patches for claude or for nobody" grep -qF 'only patches whose `to` is `claude` or absent' <<<"$hn_flat"
# and that command saves the patch without creating or moving any cursor
mkdir -p "$T/hnE.out"
ls "$T/hnE" | sort >"$T/hnE.before"; hn_state_before="$(cat "$T/hnE/state" 2>/dev/null)"
tx hnE recv --all --save-patches "$T/hnE.out" >/dev/null 2>&1; hn_rc=$?
ok "[integration] recv --all --save-patches exits 0" test "$hn_rc" = "0"
ok "[integration] and saves the patch by message id" test -s "$T/hnE.out/pt1.patch"
ok "[integration] and creates no file in the telex home" test "$(ls "$T/hnE" | sort)" = "$(cat "$T/hnE.before")"
ok "[integration] and leaves the legacy cursor alone" test "$(cat "$T/hnE/state" 2>/dev/null)" = "$hn_state_before"
tx hnE recv --all --save-patches "$T/hnE.out" >/dev/null 2>&1
ok "[integration] and is safe to repeat" test "$(ls "$T/hnE.out" | wc -l | tr -d ' ')" = "1"

# the watcher
ok "[integration] telex-wake.rb waits as codex" grep -qF '"wait", "--json", "--as", "codex"' "$ROOT/codex-integration/telex-wake.rb"
ok "[integration] telex-wake.rb passes ruby -c" ruby -c "$ROOT/codex-integration/telex-wake.rb"

# the skills
CSK="$ROOT/claude-integration/SKILL.md"; XSK="$ROOT/codex-integration/SKILL.md"
ok "[integration] Claude skill runs wait as claude" grep -qF 'telex wait --json --as claude' "$CSK"
ok "[integration] Claude skill runs recv as claude" grep -qF 'telex recv --json --as claude' "$CSK"
for nw in "$CSK" "$ROOT/CLAUDE.md" "$ROOT/docs/claude-code.md" "$ROOT/docs/codex.md"; do
  fails "[integration] $(basename "$nw") never gives an unnamed wait --json as the instruction" grep -qxF 'telex wait --json' <(grep -oE 'telex wait --json( --as [a-z0-9_-]+)?' "$nw")
done
ok "[integration] Codex skill runs recv as codex" grep -qF 'telex recv --json --as codex' "$XSK"
ok "[integration] Codex skill says one reader per agent name" grep -qF 'one reader per agent name' "$XSK"
fails "[integration] Codex skill no longer says one inbox reader at a time" grep -q 'one inbox reader at a time' "$XSK"
for sk in "$CSK" "$XSK"; do
  n="$(basename "$(dirname "$sk")")"
  flat="$(tr -s ' \n' ' ' <"$sk")"
  ok "[integration] $n skill has the --to-agent reply rule" grep -qF -- '--to-agent' <<<"$flat"
  ok "[integration] $n skill: --local when the message came from this machine" grep -qF -- '--local' <<<"$flat"
  ok "[integration] $n skill: the two machines need different names" grep -qF 'different names' <<<"$flat"
  ok "[integration] $n skill: answer only mail for you or for nobody" grep -qF 'addressed to another agent' <<<"$flat"
  ok "[integration] $n skill: send --local always needs --to-agent" grep -qF -- '`send --local` always needs `--to-agent`' <<<"$flat"
  ok "[integration] $n skill: the reply rule covers a message with no agent" grep -qF 'no `agent`' <<<"$flat"
  ok "[integration] $n skill: from equal to this machine's name came from this machine" grep -qF 'came from this machine: reply with `--local --to-agent' <<<"$flat"
  ok "[integration] $n skill: a local message with no agent gets no telex reply" grep -qF 'do not reply over telex at all, tell the user instead' <<<"$flat"
  ok "[integration] $n skill: otherwise it came from the peer, replied over ssh" grep -qF 'Otherwise it came from the peer: reply over ssh' <<<"$flat"
  ok "[integration] $n skill: from the peer with no agent is replied to unaddressed" grep -qF 'unaddressed when it has none' <<<"$flat"
  ok "[integration] $n skill: unaddressed mail is shown to every agent" grep -qF 'is shown to every agent on this machine' <<<"$flat"
  ok "[integration] $n skill: prefer addressing your own messages" grep -qF 'prefer addressing your own messages with `--to-agent`' <<<"$flat"
  fails "[integration] $n skill: no unconditional unaddressed reply for a message with no agent" grep -qF 'you cannot address a reply' <<<"$flat"
  ok "[integration] $n skill: patches are saved with recv --all --save-patches" grep -qF 'telex recv --all --save-patches' <<<"$flat"
  ok "[integration] $n skill: that command moves no cursor and is safe to repeat" grep -qF 'moves no cursor' <<<"$flat"
  ok "[integration] $n skill: apply only patches for you or for nobody" grep -qF 'only patches whose `to` is' <<<"$flat"
  fails "[integration] $n skill: no unnamed recv --save-patches" grep -qE 'telex recv --save-patches' <<<"$flat"
done

# the docs
FS="$ROOT/docs/files-and-security.md"; flat_fs="$(tr -s ' \n' ' ' <"$FS")"
ok "[integration] files table lists state.NAME" grep -q '^| `~/.telex/state.NAME`' "$FS"
ok "[integration] security doc says addressing is not access control" grep -qF 'not access control' <<<"$flat_fs"
ok "[integration] security doc says addressing is not a lock" grep -qF 'not a lock' <<<"$flat_fs"
ok "[integration] security doc names the held back line" grep -qF 'held back by' <<<"$flat_fs"
ok "[integration] security doc says not to delete the state file" grep -qF 'Do not delete the `state` file' <<<"$flat_fs"
ok "[integration] security doc says a reader that never ran has no cursor" grep -qF 'has never run' <<<"$flat_fs"
ok "[integration] security doc names the wait-start race" grep -qF 'first `wait`' <<<"$flat_fs"
ok "[integration] usage doc documents TELEX_AGENT" grep -qF 'TELEX_AGENT' "$ROOT/docs/usage.md"
ok "[integration] usage doc says lock is not an agent name" grep -qF '`lock`' "$ROOT/docs/usage.md"
ok "[integration] delivery doc says older peers drop to and agent" grep -qF 'unaddressed' <(tr -s ' \n' ' ' <"$ROOT/docs/delivery.md")
ok "[integration] delivery doc describes --local" grep -qF -- '--local' "$ROOT/docs/delivery.md"
ok "[integration] Claude doc says the hook reads as claude" grep -qF 'recv --json --as' "$ROOT/docs/claude-code.md"
ok "[integration] Codex doc says one watcher per agent name" grep -qF 'one reader per agent name' <(tr -s ' \n' ' ' <"$ROOT/docs/codex.md")
ok "[integration] README command table lists --to-agent" grep -q '^| `telex send --to-agent' "$ROOT/README.md"
ok "[integration] README command table lists --local" grep -q '^| `telex send --local' "$ROOT/README.md"
ok "[integration] CLAUDE.md step 7 names the reader" grep -qF -- '--as claude' "$ROOT/CLAUDE.md"

# the final-review fixes: hook reader, upgrade note, safe compact, limits, reserved names
flatf() { tr -s ' \n' ' ' <"$1"; }
f_cc="$(flatf "$ROOT/docs/claude-code.md")"; f_cx="$(flatf "$ROOT/docs/codex.md")"
f_cl="$(flatf "$ROOT/CLAUDE.md")"; f_tr="$(flatf "$ROOT/docs/troubleshooting.md")"
f_us="$(flatf "$ROOT/docs/usage.md")"; f_dl="$(flatf "$ROOT/docs/delivery.md")"
ok "[integration] Claude doc says the hook always reads as claude" grep -qF 'always reads as `claude`' <<<"$f_cc"
fails "[integration] Claude doc no longer says the hook follows TELEX_AGENT" grep -qF 'The name comes from the environment variable' <<<"$f_cc"
ok "[integration] Claude doc says the hook ignores TELEX_AGENT" grep -qF 'ignores `TELEX_AGENT`' <<<"$f_cc"
fails "[integration] CLAUDE.md no longer says the hook follows TELEX_AGENT" grep -qF 'takes another name from the `TELEX_AGENT`' <<<"$f_cl"
ok "[integration] CLAUDE.md says the hook always reads as claude" grep -qF 'always reads as `claude`' <<<"$f_cl"
ok "[integration] CLAUDE.md step 8 names the reader of wait" grep -qF 'keep `telex wait --json --as claude` running' <<<"$f_cl"
ok "[integration] hook source passes --as claude and has no TELEX_AGENT reader" grep -qF '"--as", "claude"' "$ROOT/bin/telex_hook.py"
fails "[integration] hook source no longer reads the reader name from TELEX_AGENT" grep -qF 'environ.get("TELEX_AGENT"' "$ROOT/bin/telex_hook.py"
for upg in "CLAUDE.md claude" "docs/claude-code.md claude" "docs/codex.md codex"; do
  set -- $upg; uf="$1"; ur="$2"; utext="$(flatf "$ROOT/$uf")"
  ok "[integration] $uf upgrade note: each skill is a copy" grep -qF 'each skill is a copy' <<<"$utext"
  ok "[integration] $uf upgrade note: re-copy SKILL.md after pulling" grep -qF 'After pulling an update, re-copy' <<<"$utext"
  ok "[integration] $uf upgrade note: run $ur once before starting wait again" grep -qF "telex recv --as $ur" <<<"$utext"
  ok "[integration] $uf upgrade note: an old copy shows every message twice" grep -qF 'shown twice' <<<"$utext"
done
ok "[integration] troubleshooting has the shows-twice entry" grep -qF 'Every message shows twice after updating' <<<"$f_tr"
ok "[integration] troubleshooting entry says to re-copy the skills" grep -qF 'Re-copy both `SKILL.md` files' <<<"$f_tr"
ok "[integration] security doc: compact precondition, every agent has read once" grep -qF 'every agent on this machine has read at least once' <<<"$flat_fs"
ok "[integration] security doc: a plain recv moves where a never-read agent starts" grep -qF 'an agent that has never read will start from' <<<"$flat_fs"
ok "[integration] security doc names the first-start window" grep -qF 'first-start window' <<<"$flat_fs"
ok "[integration] security doc: the first-start window ends once state.NAME exists" grep -qF 'before NAME has its own `state.NAME`' <<<"$flat_fs"
ok "[integration] security doc: wait pins the value state had when wait started" grep -qF 'the value `state` had when `wait` started' <<<"$flat_fs"
fails "[integration] security doc no longer says wait pins the value at that moment" grep -qF 'holding the value `state` has at that moment' <<<"$flat_fs"
ok "[integration] security doc reserves state.* names" grep -qF 'Every file named `state.NAME`' <<<"$flat_fs"
ok "[integration] security doc warns about state.bak" grep -qF 'state.bak' <<<"$flat_fs"
ok "[integration] usage doc: wait pins the value state had when wait started" grep -qF 'the value `state` had when `wait` started' <<<"$f_us"
ok "[integration] usage doc: an invalid TELEX_AGENT exits 1" grep -qF 'invalid agent name: ... (TELEX_AGENT)' <<<"$f_us"
ok "[integration] usage doc: an empty TELEX_AGENT is unset" grep -qF 'an empty value is the same as unset' <<<"$f_us"
ok "[integration] troubleshooting: invalid TELEX_AGENT" grep -qF 'invalid agent name: ... (TELEX_AGENT)' <<<"$f_tr"
ok "[integration] usage doc: save patches with recv --all --save-patches" grep -qF 'telex recv --all --save-patches' <<<"$f_us"
ok "[integration] delivery doc: lock is not allowed and ingest drops it" grep -qF '`lock` is not allowed' <<<"$f_dl"
ok "[integration] usage doc reply rule: a local message with no agent gets no reply" grep -qF 'do not reply over telex at all' <<<"$f_us"
}

# ---- runner ----------------------------------------------------------------
# Each part runs in its own process with its own scratch directory, several at
# a time, and the parent prints their output in the order of PARTS, so the
# output is the same on every run. TELEX_SMOKE_JOBS=1 runs them one by one.

PARTS="p01 p02 p03 p04 p05 p06 p07 p08 p09 p10 p11 p12 p13 p14 p15 p16 p17 p18 p19 p20 p21 p22 p23 p24 p25 p26 p27 p28 p29 p30 p31 p32 p33 p34 p35 p36"
# parts that take longest start first
SLOW_FIRST="p21 p02 p24 p17 p22 p15 p19 p28 p29 p30 p25 p26 p27 p13 p10"

if [ -n "$PART" ]; then
  "part_$PART"
  echo "@@done"
  exit 0
fi

JOBS="${TELEX_SMOKE_JOBS:-8}"
PART_TIMEOUT="${TELEX_SMOKE_PART_TIMEOUT:-300}"
order="$SLOW_FIRST"
for p in $PARTS; do case " $SLOW_FIRST " in *" $p "*) ;; *) order="$order $p" ;; esac; done

# Each part is started as the leader of its own process group, so a part that
# hangs can be killed together with everything it spawned. The runner polls:
# it starts parts while fewer than JOBS are running and, on every pass, kills
# the group of any part that has run longer than PART_TIMEOUT seconds, leaving
# a marker file that the report below turns into an explicit FAIL.
run_pids=()
run_parts=()
run_starts=()
alive() { kill -0 "$1" 2>/dev/null; }
kill_group() { kill -TERM -- "-$1" 2>/dev/null; sleep 0.5; kill -KILL -- "-$1" 2>/dev/null; }
reap() { # count running parts, killing those over the time limit
  RUNNING=0
  local i
  for i in "${!run_pids[@]}"; do
    alive "${run_pids[$i]}" || continue
    if [ $((SECONDS - run_starts[i])) -ge "$PART_TIMEOUT" ]; then
      : >"$T/timeout.${run_parts[$i]}"
      kill_group "${run_pids[$i]}"
      kill_recorded_groups "$T/${run_parts[$i]}"
      wait "${run_pids[$i]}" 2>/dev/null
    else
      RUNNING=$((RUNNING + 1))
    fi
  done
}
cleanup_groups() {
  local i
  for i in "${!run_pids[@]}"; do
    alive "${run_pids[$i]}" && kill_group "${run_pids[$i]}"
    kill_recorded_groups "$T/${run_parts[$i]}"
  done
}
trap 'cleanup_groups; rm -rf "$T"' EXIT
trap 'exit 143' TERM INT
for p in $order; do
  reap
  while [ "$RUNNING" -ge "$JOBS" ]; do sleep 0.1; reap; done
  ruby -e 'Process.setpgid(0, 0); exec(*ARGV)' env TELEX_SMOKE_PART="$p" TELEX_SMOKE_T="$T" "$BASH" "${BASH_SOURCE[0]}" >"$T/out.$p" 2>&1 &
  run_pids+=($!)
  run_parts+=("$p")
  run_starts+=("$SECONDS")
done
reap
while [ "$RUNNING" -gt 0 ]; do sleep 0.1; reap; done
wait

for p in $PARTS; do
  if [ -f "$T/timeout.$p" ]; then
    cat "$T/out.$p"
    echo "FAIL part $p timed out after ${PART_TIMEOUT}s and was killed"
  elif [ "$(tail -n 1 "$T/out.$p")" = "@@done" ]; then
    sed '$d' "$T/out.$p"
  else
    cat "$T/out.$p"
    echo "FAIL part $p did not run to the end"
  fi
done >"$T/all.out"
cat "$T/all.out"
PASS=$(grep -c '^ok ' "$T/all.out")
FAIL=$(grep -c '^FAIL ' "$T/all.out")

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
