#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Checks of the engine that need no device. Each case builds its own flow files
# in a fresh directory, runs yukti on them and asserts what came out: the exit
# status AND a piece of the output. A case that asserted the status alone would
# pass on any refusal, including one for a reason the case never meant.
#
# Written for the bash a Mac ships (/bin/bash 3.2) as well as for the CI runner:
# no mapfile, no associative arrays, no GNU-only flags.
#
#   tests/run.sh            run every case, exit 1 if any failed
#   KEEP=1 tests/run.sh     the same, and leave the case directories behind
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail   # no -e: one failed case must not hide the ones after it

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
YUKTI="$ROOT/yukti"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/yukti-tests.XXXXXX")" || exit 1
[ -n "$WORK" ] || { echo "no temporary directory for the cases" >&2; exit 1; }
trap '[ -n "${KEEP:-}" ] || rm -rf "$WORK"' EXIT

# A helper called above the line that declares it checks nothing: bash prints
# "command not found" and the case goes on to pass (ilines_are in the #201
# cases did so). bash 4 and later call this for a command missing in this
# shell. It runs in a subshell, so it leaves a mark in a file; verdict, expect
# and the last line of the run fail on it (not_found). The bash a Mac ships
# (3.2) never calls it, and the run says so.
command_not_found_handle(){ printf 'tests/run.sh: %s: command not found\n' "$1" >&2
  printf '%s\n' "$1" >> "$WORK/not-found"; return 127; }
# not_found - the commands missing since the last check, once each, and the
# mark taken away; nothing when there were none.
not_found(){ [ -s "$WORK/not-found" ] || return 0
  printf 'command not found: %s- a helper used above the line that declares it?' "$(sort -u "$WORK/not-found" | tr '\n' ' ')"
  rm -f "$WORK/not-found"; }
[ "${BASH_VERSINFO[0]}" -ge 4 ] || echo "bash $BASH_VERSION: a helper called above the line that declares it is not caught in this run (bash 4 and later catch it)"

pass=0; fail=0; case_dir=""

# A fresh directory per case: a file left by one case cannot satisfy another.
new_case(){ case_dir="$WORK/$1"; mkdir -p "$case_dir"; }

# step <json> - one step of a flow file, written as JSON.
# flow_file <path> <step>... - a flow file with these steps.
flow_file(){ local f="$1" sep="" s; shift
  { printf '{ "name": "%s", "steps": [' "$(basename "$f" .json)"
    for s in "$@"; do printf '%s\n  %s' "$sep" "$s"; sep=","; done
    printf '\n] }\n'; } > "$f"; }

# chain <dir> <n> - flow.json includes b1.json, b1 includes b2, ... bn. Every
# file carries one wait of its own, so a flow that builds has n+1 steps: the
# count proves the builder went all the way down, not just that it said yes.
chain(){ local d="$1" n="$2" i
  flow_file "$d/flow.json" '{ "do": "wait", "value": "1" }' '{ "do": "include", "value": "b1.json" }'
  i=1
  while [ "$i" -lt "$n" ]; do
    flow_file "$d/b$i.json" '{ "do": "wait", "value": "1" }' "{ \"do\": \"include\", \"value\": \"b$((i + 1)).json\" }"
    i=$((i + 1))
  done
  flow_file "$d/b$n.json" '{ "do": "wait", "value": "1" }'; }

# chain_names <n> - the chain as the engine prints it: flow.json -> b1.json ...
chain_names(){ local n="$1" i=1 s="flow.json"
  while [ "$i" -le "$n" ]; do s="$s -> b$i.json"; i=$((i + 1)); done
  printf '%s' "$s"; }

# expect <name> <status> <text> <command...> - run the command, compare the
# status and look for the text in what it printed (colour codes removed).
expect(){ local name="$1" want="$2" text="$3" out st nf; shift 3
  out="$("$@" 2>&1)"; st=$?; nf="$(not_found)"
  out="$(printf '%s' "$out" | sed $'s/\033\\[[0-9;]*m//g')"
  if [ -z "$nf" ] && [ "$st" -eq "$want" ] && case "$out" in *"$text"*) true;; *) false;; esac; then
    pass=$((pass + 1)); printf 'ok   %s\n' "$name"
  else
    fail=$((fail + 1)); printf 'FAIL %s\n     wanted status %s and "%s"\n     got status %s:\n%s\n' \
      "$name" "$want" "$text" "$st" "$(printf '%s' "$out" | sed 's/^/       /')"
    [ -z "$nf" ] || printf '     %s\n' "$nf"
  fi; }

check(){ "$YUKTI" flow --check "$1"; }

# ── include depth (#93) ──────────────────────────────────────────────────────
new_case include-3
chain "$case_dir" 3
expect "include: three blocks deep builds" 0 " - 4 steps" check "$case_dir/flow.json"

new_case include-8
chain "$case_dir" 8
expect "include: eight blocks deep builds" 0 " - 9 steps" check "$case_dir/flow.json"

new_case include-9
chain "$case_dir" 9
expect "include: a ninth block is refused with the chain" 1 \
  "includes may go 8 blocks deep - 'b9.json' would be block 9: $(chain_names 9)" check "$case_dir/flow.json"

new_case include-self
flow_file "$case_dir/flow.json" '{ "do": "include", "value": "b1.json" }'
flow_file "$case_dir/b1.json" '{ "do": "include", "value": "b1.json" }'
expect "include: a block that includes itself is refused" 1 \
  "a block cannot include itself, directly or in a circle: flow.json -> b1.json -> b1.json" \
  check "$case_dir/flow.json"

new_case include-circle
flow_file "$case_dir/flow.json" '{ "do": "include", "value": "b1.json" }'
flow_file "$case_dir/b1.json" '{ "do": "include", "value": "b2.json" }'
flow_file "$case_dir/b2.json" '{ "do": "include", "value": "b1.json" }'
expect "include: a circle of blocks is refused" 1 \
  "a block cannot include itself, directly or in a circle: flow.json -> b1.json -> b2.json -> b1.json" \
  check "$case_dir/flow.json"

# A parameter passed at the top reaches the fourth block. The variable is not
# in the environment, and the builder refuses a variable it cannot fill, so the
# flow builds only if the value travelled down through every level.
new_case include-with
flow_file "$case_dir/flow.json" '{ "do": "include", "value": "b1.json", "with": { "YUKTI_TEST_DEEP": "Today" } }'
flow_file "$case_dir/b1.json" '{ "do": "include", "value": "b2.json" }'
flow_file "$case_dir/b2.json" '{ "do": "include", "value": "b3.json" }'
flow_file "$case_dir/b3.json" '{ "do": "include", "value": "b4.json" }'
flow_file "$case_dir/b4.json" '{ "do": "waitFor", "value": "${YUKTI_TEST_DEEP}" }'
expect "include: a parameter reaches the fourth block" 0 " - 1 steps" \
  env -u YUKTI_TEST_DEEP "$YUKTI" flow --check "$case_dir/flow.json"

# The name arriving is not the value arriving. A value with the runner's field
# separator in it passes the include - parameters are not checked for it there
# - and is refused only by the step that uses it, so this refusal, named after
# the fourth block, is the value itself reaching the bottom.
new_case include-with-value
flow_file "$case_dir/flow.json" '{ "do": "include", "value": "b1.json", "with": { "YUKTI_TEST_DEEP": "a\u001fb" } }'
flow_file "$case_dir/b1.json" '{ "do": "include", "value": "b2.json" }'
flow_file "$case_dir/b2.json" '{ "do": "include", "value": "b3.json" }'
flow_file "$case_dir/b3.json" '{ "do": "include", "value": "b4.json" }'
flow_file "$case_dir/b4.json" '{ "do": "waitFor", "value": "${YUKTI_TEST_DEEP}" }'
expect "include: the value of a parameter reaches the fourth block" 1 \
  "step 1 'waitFor' of block 'b4.json': \"value\" contains a character the runner separates fields with" \
  env -u YUKTI_TEST_DEEP "$YUKTI" flow --check "$case_dir/flow.json"

# ── no HOME in the environment (#58) ─────────────────────────────────────────
# Under set -u a bare $HOME at the top of the script stopped it before anything
# ran, help and --check included, with "HOME: unbound variable".
new_case no-home
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "1" }'
expect "no HOME: help runs" 0 "yukti v" env -i PATH="$PATH" "$YUKTI" help
expect "no HOME: flow --check runs" 0 " - 1 steps" env -i PATH="$PATH" "$YUKTI" flow --check "$case_dir/flow.json"

# ── a failing step on a device (#94) ─────────────────────────────────────────
# The device is tests/fake-sdk/platform-tools/adb, put first in PATH through
# ANDROID_HOME (the engine derives its SDK path from it). Each case gets its own
# directory for the fake, the results and $TMPDIR.
dev_case(){ new_case "$1"; mkdir -p "$case_dir/adb" "$case_dir/res" "$case_dir/tmp"; }

# screen <file> <node>... - a uiautomator dump holding these nodes.
screen(){ local f="$1" n; shift
  { printf '<?xml version="1.0" encoding="UTF-8" standalone="yes" ?><hierarchy rotation="0">'
    for n in "$@"; do printf '%s' "$n"; done
    printf '</hierarchy>\n'; } > "$f"; }

# node <class> <resource-id> <text> [focused] [password] - one node of a dump.
node(){ printf '<node index="0" text="%s" resource-id="com.example:id/%s" class="android.widget.%s" package="com.example" content-desc="%s" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="%s" scrollable="false" long-clickable="false" password="%s" selected="false" bounds="[0,%d][1080,%d]" />' \
  "$3" "$2" "$1" "$3" "${4:-false}" "${5:-false}" "$(node_y "$2")" "$(( $(node_y "$2") + 120 ))"; }
# Each node its own band, the same on every run: the place comes from the id.
node_y(){ local y; y="$(printf '%s' "$1" | cksum | cut -d' ' -f1)"; printf '%d' $(( (y % 15) * 140 + 100 )); }

# run_flow <flow> [VAR=value...] - the flow against the fake, output kept in
# $case_dir/out and the status in $run_status.
run_flow(){ local f="$1"; shift
  env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
    FAKE_ADB_DIR="$case_dir/adb" YUKTI_RESULTS_DIR="$case_dir/res" TMPDIR="$case_dir/tmp" "$@" \
    "$YUKTI" flow "$f" > "$case_dir/out" 2>&1
  run_status=$?
  sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"; }

# Assertions for one case collect into $why; verdict prints it.
begin(){ case_name="$1"; why=""; }
no(){ why="$why
     $*"; }
status_is(){ [ "$run_status" -eq "$1" ] || no "status $run_status, wanted $1"; }
file_full(){ [ -s "$case_dir/$1" ] || no "$1 is missing or empty"; }
file_absent(){ [ ! -e "$case_dir/$1" ] || no "$1 exists and should not"; }
has(){ grep -qF -- "$2" "$case_dir/$1" 2>/dev/null || no "$1 lacks: $2"; }
lacks(){ ! grep -qiF -- "$2" "$case_dir/$1" 2>/dev/null || no "$1 holds: $2"; }
# ilines_are <n> <text> - out.txt has this text on exactly n lines.
ilines_are(){ local got; got="$(grep -cF -- "$2" "$case_dir/out.txt" 2>/dev/null || true)"
  [ "${got:-0}" -eq "$1" ] || no "out.txt has '$2' ${got:-0} time(s), wanted $1"; }
# The fake was asked something - otherwise a case that passed against a real
# adb found first in PATH would look exactly the same.
fake_used(){ [ -s "$case_dir/adb/log" ] || no "the fake adb was never called"; }
verdict(){ local nf; nf="$(not_found)"; [ -z "$nf" ] || no "$nf"
  if [ -z "$why" ]; then pass=$((pass + 1)); printf 'ok   %s\n' "$case_name"
  else fail=$((fail + 1)); printf 'FAIL %s%s\n     output:\n%s\n' "$case_name" "$why" "$(sed 's/^/       /' "$case_dir/out.txt" 2>/dev/null)"; fi; }

# ── the guard against a helper called above its declaration ─────────────────
# The guard itself: a missing command leaves its mark, and the mark says which.
# The mark is taken away here, so this case passes and the next is not touched.
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
  new_case not-found-guard
  begin "a command missing in this shell leaves the mark that fails a case"
  no_such_helper_here 2>/dev/null
  nf="$(not_found)"
  case "$nf" in "command not found: no_such_helper_here "*) ;; *) no "the mark said '$nf', wanted no_such_helper_here";; esac
  [ ! -e "$WORK/not-found" ] || no "the mark is still there after not_found"
  verdict
fi

# ── a flow variable named like an internal one (#101) ────────────────────────
# The console colours used to be the shell variables R, B, G, Y and E: an
# exported E reached the flow as an escape sequence. Any other variable the
# script assigns did the same - CONFIG with the config file's name, PY with the
# path of python, HELD_TREE emptied. The fake screen holds the user's value, so
# the assertion passes only if the value arrived as exported.
for v in E R B G Y CONFIG PY NODE22 UIA2_PORT HELPER_WHY HELD_TREE; do
  dev_case colour-name-$v
  screen "$case_dir/adb/dump-1.xml" "$(node TextView greeting myvalue)"
  flow_file "$case_dir/flow.json" "{ \"do\": \"assertText\", \"value\": \"\${$v}\" }"
  run_flow "$case_dir/flow.json" $v=myvalue
  begin "a flow variable named $v keeps the value the user exported"
  status_is 0; fake_used; has out.txt "assert (exact): 'myvalue' on screen"
  verdict
done

MARK="Synthetic marker text"   # on every screen, never secret: a mask that
                               # blanked the whole tree must not pass

dev_case capture-missing-id
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)" "$(node TextView marker "$MARK")"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "capture: a failed step leaves its screen and its tree"
status_is 1; fake_used
file_full res/flow-fail.png; file_full res/flow-fail.xml
has res/flow-fail.xml "$MARK"
has res/flow.xml "not on screen"; has res/flow.xml "screen: flow-fail.png"; has res/flow.xml "tree: flow-fail.xml"
verdict

# What a flow typed is masked in the tree, and so is a password field however
# it arrived there. The typed value carries an & and a quote: the dump writes
# the & escaped and puts the value in '...' because of the quote, and a mask
# that looked only for the raw text, or only inside "...", would miss it. The
# second field holds its hint and a piece of an earlier attempt - what a React
# Native input showed after a retyped value.
LEFTOVER="<node index=\"0\" text='Type a message...beth&amp;co\"x@exa' resource-id=\"com.example:id/chat\" class=\"android.widget.EditText\" package=\"com.example\" content-desc=\"\" focused=\"false\" password=\"false\" bounds=\"[0,1900][1080,2000]\" />"
dev_case capture-mask
screen "$case_dir/adb/dump-1.xml" "$(node EditText email @TYPED@ true)" "$LEFTOVER" \
  "$(node EditText pin 'Static&amp;pin&quot;9' false true)" "$(node TextView marker "$MARK")"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_EMAIL}" }' \
  '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_flow "$case_dir/flow.json" TEST_EMAIL='beth&co"x@example.invalid'
begin "capture: typed text and password fields are masked in the tree"
status_is 1; fake_used; file_full res/flow-fail.xml
has res/flow-fail.xml "$MARK"
lacks res/flow-fail.xml 'beth&amp;co'; lacks res/flow-fail.xml '@example.invalid'; lacks res/flow-fail.xml 'Static&amp;pin'
lacks res/flow-fail.xml 'co"x@exa'; has res/flow-fail.xml 'resource-id="com.example:id/chat"'
verdict

# The step that types is the one that fails: its value is only in the record
# of the running step. Every burst of keys loses its last character, so the
# field ends up holding the value with gaps - what an emulator under load
# leaves - which a mask that matched whole values would let through.
dev_case capture-type-fails
screen "$case_dir/adb/dump-1.xml" "$(node EditText password @TYPED@ true)" "$(node TextView marker "$MARK")"
: > "$case_dir/adb/lossy"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_PASSWORD}" }'
run_flow "$case_dir/flow.json" TEST_PASSWORD='Pa&ss"w0rd!Long'
begin "capture: a failed type step is masked, gaps included"
status_is 1; fake_used; file_full res/flow-fail.xml
has res/flow-fail.xml "$MARK"
lacks res/flow-fail.xml 'Pa&amp;ss'; lacks res/flow-fail.xml 'wrd!Lon'
verdict

dev_case capture-screencap-fails
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
echo fail > "$case_dir/adb/screencap"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "capture: a screenshot that fails still leaves the result and the reason"
status_is 1; fake_used; file_absent res/flow-fail.png; file_full res/flow-fail.xml
has res/flow.xml "not on screen"; has res/flow.xml "screen not captured"
verdict

dev_case capture-screencap-hangs
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
echo hang > "$case_dir/adb/screencap"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
t0=$SECONDS; run_flow "$case_dir/flow.json"; took=$((SECONDS - t0))
begin "capture: a screenshot that never answers is given up on"
status_is 1; fake_used
[ "$took" -lt 40 ] || no "the run took ${took}s"
has res/flow.xml "not on screen"; has res/flow.xml "screen not captured"
verdict

# ── a flow stopped from outside (#250) ───────────────────────────────────────
# A time limit, Ctrl+C or a cancelled CI job stops the flow with a signal. The
# EXIT trap used to see $? = 0 and the JUnit file said passed, with no step and
# no screenshot. The signal goes to the flow's whole group, the step's sleep
# included, as a suite's per-flow limit does - and only once the first step has
# passed, so it always lands in the second one. Python, not timeout: a Mac has
# no GNU timeout, and a flow started with & from bash would ignore SIGINT.
# run_status is the engine's own status: 128 + the signal.
cut_flow(){ local sig="$1" f="$2" again="${3:-}"
  env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
    FAKE_ADB_DIR="$case_dir/adb" YUKTI_RESULTS_DIR="$case_dir/res" TMPDIR="$case_dir/tmp" \
    python3 - "$sig" "$again" "$case_dir/out" "$YUKTI" flow "$f" <<'PY'
import os, signal, subprocess, sys, threading, time
sig = getattr(signal, "SIG" + sys.argv[1])
again = getattr(signal, "SIG" + sys.argv[2]) if sys.argv[2] else None
out = open(sys.argv[3], "wb")
p = subprocess.Popen(sys.argv[4:], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                     stderr=subprocess.STDOUT, start_new_session=True)
# A flow that never reaches the mark must not hold the run.
threading.Timer(30, lambda: os.killpg(p.pid, signal.SIGKILL)).start()
sent = False
for line in p.stdout:
    out.write(line); out.flush()
    if not sent and b"on screen at" in line:
        time.sleep(0.3); os.killpg(p.pid, sig); sent = True
        # A second signal while the stop is still waiting for the recorder.
        if again: time.sleep(1.5); os.killpg(p.pid, again)
p.wait()
if not sent: out.write(b"cut_flow: the first step never passed - no signal sent\n")
out.flush()
os._exit(p.returncode if p.returncode >= 0 else 128 - p.returncode)
PY
  run_status=$?
  sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"; }
for sig in TERM:143 INT:130 HUP:129; do
  dev_case signal-${sig%%:*}
  screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
  flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }' '{ "do": "wait", "value": "30" }'
  t0=$SECONDS; cut_flow "${sig%%:*}" "$case_dir/flow.json"; took=$((SECONDS - t0))
  begin "signal: a flow stopped by SIG${sig%%:*} is failed, not passed"
  status_is "${sig#*:}"
  [ "$took" -lt 20 ] || no "the run took ${took}s - the signal did not stop the step"
  lacks res/flow.xml 'failures="0"'; has res/flow.xml '<property name="outcome" value="failed"/>'
  has res/flow.xml "stopped by SIG${sig%%:*} before the flow finished"
  has res/flow.xml 'name="02 wait 30"'; has res/flow.xml "screen: flow-fail.png"
  file_full res/flow-fail.png
  verdict
done

# ── a video of the flow (#115) ───────────────────────────────────────────────
# The fake screenrecord writes the end of the file ("moov") only after the stop
# reached it and a moment passed (tests/fake-sdk/platform-tools/adb): a film
# taken off the device before the recorder finished has no end, and the cases
# check the end is there. rec_flow - a flow whose second step fails.
rec_flow(){ screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
  flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }' "$@" \
    '{ "do": "waitForId", "value": "missing", "timeout": 1 }'; }
# on_device - the parts left on the fake device.
on_device(){ ls "$case_dir/adb/device" 2>/dev/null | grep -c '^yukti-rec-' || true; }

dev_case rec-off
rec_flow; run_flow "$case_dir/flow.json"
begin "video: off unless asked - no recorder, no film"
status_is 1; fake_used; lacks adb/log "screenrecord"; file_absent res/flow-fail.mp4; lacks res/flow.xml "video"
verdict

dev_case rec-failed
rec_flow; run_flow "$case_dir/flow.json" YUKTI_RECORD=1
begin "video: a failed flow keeps its film, finished, beside the screenshot"
status_is 1; file_full res/flow-fail.mp4; has res/flow-fail.mp4 "moov"
has res/flow.xml "video: flow-fail.mp4"; has res/flow.xml "screen: flow-fail.png"; has res/flow.xml "not on screen"
[ "$(on_device)" = 0 ] || no "$(on_device) part(s) left on the device"
verdict

dev_case rec-passed
mkdir -p "$case_dir/adb/device"; printf 'left by a killed run\n' > "$case_dir/adb/device/yukti-rec-1-1.mp4"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }'
run_flow "$case_dir/flow.json" YUKTI_RECORD=1
begin "video: a flow that passed keeps no film - not taken off the device, removed there, an old part too"
status_is 0; has adb/log "shell screenrecord --time-limit 180 --bit-rate 4000000"; lacks adb/log "pull"
file_absent res/flow-fail.mp4; lacks res/flow.xml "video"
[ "$(on_device)" = 0 ] || no "$(on_device) part(s) left on the device"
verdict

dev_case rec-parts
rec_flow '{ "do": "wait", "value": "3" }'
run_flow "$case_dir/flow.json" YUKTI_RECORD=1 YUKTI_RECORD_PART_S=1 YUKTI_RECORD_SHORT_S=0
begin "video: past the recorder's time limit the next part starts, and every part is kept"
status_is 1; file_full res/flow-fail-1.mp4; file_full res/flow-fail-2.mp4; file_absent res/flow-fail.mp4
has res/flow-fail-1.mp4 "moov"; has res/flow-fail-2.mp4 "moov"
has res/flow.xml "video: flow-fail-1.mp4, flow-fail-2.mp4"
verdict

dev_case rec-broken
rec_flow '{ "do": "wait", "value": "1" }'; printf 'fail' > "$case_dir/adb/screenrecord"
run_flow "$case_dir/flow.json" YUKTI_RECORD=1
begin "video: a recorder that will not record is tried once, said in one line, and the failure stays the flow's"
status_is 1; has res/flow.xml "not on screen"
has res/flow.xml "video: screenrecord exited with status 1 on part 1: ERROR: unable to create video encoder - no more parts"
[ "$(grep -c 'screenrecord --time-limit' "$case_dir/adb/log")" = 1 ] || no "screenrecord was started $(grep -c 'screenrecord --time-limit' "$case_dir/adb/log") times, wanted once"
file_absent res/flow-fail.mp4; lacks res/flow.xml "video: flow-fail"
verdict

dev_case rec-short
rec_flow '{ "do": "wait", "value": "2" }'
# The shell counts whole seconds: a part of a tenth of a second across the turn
# of one reads as 1 s, so the bar is 2.
run_flow "$case_dir/flow.json" YUKTI_RECORD=1 YUKTI_RECORD_PART_S=0 YUKTI_RECORD_SHORT_S=2
begin "video: a part that ends at once ends the recording - no stream of parts beside the steps"
status_is 1; has res/flow.xml "not on screen"
has res/flow.xml "video: part 1 ended after "; has res/flow.xml " s - the recorder is not recording, no more parts"
[ "$(grep -c 'screenrecord --time-limit' "$case_dir/adb/log")" = 1 ] || no "screenrecord was started $(grep -c 'screenrecord --time-limit' "$case_dir/adb/log") times, wanted once"
verdict

dev_case rec-hang
rec_flow; printf 'hang' > "$case_dir/adb/screenrecord"
t0=$SECONDS; run_flow "$case_dir/flow.json" YUKTI_RECORD=1 YUKTI_RECORD_WAIT_S=1; took=$((SECONDS - t0))
begin "video: a recorder that does not stop is killed after its wait, and the flow still has its result"
status_is 1; has res/flow.xml "not on screen"; has res/flow.xml "screen: flow-fail.png"
has res/flow.xml "video: the recorder did not stop in 1 s and was killed - its last part may not play"
[ "$took" -lt 20 ] || no "the run took ${took}s - the wait was not bounded"
verdict

dev_case rec-stop-hang
rec_flow; printf 'hang' > "$case_dir/adb/screenrecord"; touch "$case_dir/adb/pkill-hang"
run_flow "$case_dir/flow.json" YUKTI_RECORD=1 YUKTI_RECORD_WAIT_S=5
begin "video: a device that does not answer the stop holds it no more than the wait and 7 s"
status_is 1; has res/flow.xml "not on screen"; has res/flow.xml "screen: flow-fail.png"
has res/flow.xml "video: the recorder did not stop in 5 s and was killed"
# Counted by turns of the loop, each signal that hangs 3 s stretched the stop of
# a 5 s wait past 20 s; counted by the clock it is 5 + 7 at most.
stop_s="$(sed -n 's/.*the recording took \([0-9]*\) s to stop.*/\1/p' "$case_dir/res/flow.xml" | head -1)"
[ -n "$stop_s" ] && [ "$stop_s" -le 12 ] || no "the stop took '${stop_s}' s - wanted 12 at most"
verdict

dev_case rec-pull-hang
rec_flow; touch "$case_dir/adb/pull-hang"
t0=$SECONDS; run_flow "$case_dir/flow.json" YUKTI_RECORD=1 YUKTI_RECORD_PULL_S=1; took=$((SECONDS - t0))
begin "video: a part that does not come off the device is a line, and the result is written"
status_is 1; has res/flow.xml "not on screen"; has res/flow.xml "screen: flow-fail.png"
has res/flow.xml "video part 1 not kept: no answer in 1 s"; file_absent res/flow-fail.mp4
[ "$took" -lt 20 ] || no "the run took ${took}s - the transfer was not bounded"
verdict

for sig in TERM:143 INT:130; do
  dev_case rec-signal-${sig%%:*}
  screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
  flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }' '{ "do": "wait", "value": "30" }'
  YUKTI_RECORD=1 cut_flow "${sig%%:*}" "$case_dir/flow.json"
  begin "video: a flow stopped by SIG${sig%%:*} keeps its film, finished - the signal does not cut the recorder"
  status_is "${sig#*:}"; has res/flow.xml '<property name="outcome" value="failed"/>'
  file_full res/flow-fail.mp4; has res/flow-fail.mp4 "moov"; has res/flow.xml "video: flow-fail.mp4"
  [ "$(grep -c 'screenrecord --time-limit' "$case_dir/adb/log")" = 1 ] || no "screenrecord was started $(grep -c 'screenrecord --time-limit' "$case_dir/adb/log") times, wanted once"
  verdict
done

dev_case rec-signal-twice
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"; printf 'hang' > "$case_dir/adb/screenrecord"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }' '{ "do": "wait", "value": "30" }'
YUKTI_RECORD=1 YUKTI_RECORD_WAIT_S=4 cut_flow INT "$case_dir/flow.json" TERM
begin "video: a second signal during the stop does not cut the result - JUnit written, failed by the first"
status_is 130; has res/flow.xml '<property name="outcome" value="failed"/>'
has res/flow.xml "stopped by SIGINT before the flow finished"; has res/flow.xml "screen: flow-fail.png"
has res/flow.xml "video: the recorder did not stop in 4 s and was killed"
verdict

dev_case rec-typo
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "1" }'
expect "video: YUKTI_RECORD=yes is refused, not taken for off" 1 "YUKTI_RECORD='yes' - 1 films every flow" \
  env YUKTI_RECORD=yes YUKTI_PLATFORM=android "$YUKTI" flow "$case_dir/flow.json"
expect "video: flow --check refuses YUKTI_RECORD=yes too" 1 "YUKTI_RECORD='yes'" \
  env YUKTI_RECORD=yes "$YUKTI" flow --check "$case_dir/flow.json"
expect "video: a time that is not a number is refused" 1 "YUKTI_RECORD_WAIT_S='ten' - a whole number of seconds" \
  env YUKTI_RECORD=1 YUKTI_RECORD_WAIT_S=ten "$YUKTI" flow --check "$case_dir/flow.json"
expect "video: a time with a leading zero is refused - the shell would read 08 as octal" 1 "YUKTI_RECORD_WAIT_S='08' - a whole number of seconds, no leading zero" \
  env YUKTI_RECORD=1 YUKTI_RECORD_WAIT_S=08 "$YUKTI" flow --check "$case_dir/flow.json"
expect "video: a bit rate written as 4M is refused - not every Android reads it" 1 "YUKTI_RECORD_BIT_RATE='4M' - bits per second, a whole number" \
  env YUKTI_RECORD=1 YUKTI_RECORD_BIT_RATE=4M "$YUKTI" flow --check "$case_dir/flow.json"
expect "video: a bit rate of 0 is refused" 1 "YUKTI_RECORD_BIT_RATE='0' - bits per second" \
  env YUKTI_RECORD=1 YUKTI_RECORD_BIT_RATE=0 "$YUKTI" flow --check "$case_dir/flow.json"

dev_case rec-bit-rate
rec_flow; run_flow "$case_dir/flow.json" YUKTI_RECORD=1 YUKTI_RECORD_BIT_RATE=2000000
begin "video: YUKTI_RECORD_BIT_RATE reaches screenrecord"
status_is 1; has adb/log "shell screenrecord --time-limit 180 --bit-rate 2000000"; file_full res/flow-fail.mp4
verdict

dev_case rec-check
rec_flow
env -u ANDROID_SDK_ROOT ANDROID_HOME="$ROOT/tests/fake-sdk" FAKE_ADB_DIR="$case_dir/adb" YUKTI_RECORD=1 \
  "$YUKTI" flow --check "$case_dir/flow.json" > "$case_dir/out.txt" 2>&1; run_status=$?
begin "video: flow --check films nothing"
status_is 0; lacks adb/log "screenrecord"; has out.txt "flow checks out"
verdict


# A tap by coordinates reads no tree. The tree that is kept was read by the
# step before it, and the result says so instead of passing it off as the
# screen of the failure.
dev_case capture-older-tree
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
: > "$case_dir/adb/tap-fails"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }' '{ "do": "tap", "x": 10, "y": 10 }'
run_flow "$case_dir/flow.json"
begin "capture: a tree read by an earlier step is named as such"
status_is 1; fake_used
has res/flow.xml "tree: flow-fail.xml (read by step 1)"
verdict

# A condition that cannot read the screen stops the run before its step is
# recorded: the failure lands on "00 flow", and the screen is still taken.
dev_case capture-when-unreadable
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "0" }' \
  '{ "do": "tap", "x": 10, "y": 10, "when": { "visibleId": "title" } }'
run_flow "$case_dir/flow.json"
begin "capture: a condition that cannot read the screen still leaves the screen"
status_is 1; fake_used; file_full res/flow-fail.png
has res/flow.xml 'name="00 flow"'; has res/flow.xml "screen: flow-fail.png"; has res/flow.xml "tree: none"
verdict

dev_case capture-pass
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "capture: a flow that passes leaves no failure files"
status_is 0; fake_used; file_full res/flow.xml
file_absent res/flow-fail.png; file_absent res/flow-fail.xml
verdict

# An id step takes the full resource-id when the value names the package
# (#177): a system dialog's button is found by com.android...:id/<name>, the
# last segment still works, and a full id of another package matches nothing.
SYSBTN='<node index="0" text="Don&apos;t allow" resource-id="com.android.permissioncontroller:id/permission_deny_button" class="android.widget.Button" package="com.android.permissioncontroller" content-desc="" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[100,1500][980,1600]" />'
for form in full segment; do
  dev_case "id-$form-resource-id"
  screen "$case_dir/adb/dump-1.xml" "$SYSBTN"
  if [ "$form" = full ]; then v="com.android.permissioncontroller:id/permission_deny_button"; else v="permission_deny_button"; fi
  flow_file "$case_dir/flow.json" "{ \"do\": \"waitForId\", \"value\": \"$v\", \"timeout\": 1 }"
  run_flow "$case_dir/flow.json"
  begin "id step: the $form resource-id of a system dialog's button is found"
  status_is 0; fake_used
  verdict
done
dev_case id-full-resource-id-other-package
screen "$case_dir/adb/dump-1.xml" "$SYSBTN"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "com.example:id/permission_deny_button", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "id step: a full resource-id of another package does not match the segment"
status_is 1; fake_used
verdict

# A step of a block four levels down is named with its block in the result.
dev_case capture-deep-block
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "include", "value": "b1.json" }'
flow_file "$case_dir/b1.json" '{ "do": "include", "value": "b2.json" }'
flow_file "$case_dir/b2.json" '{ "do": "include", "value": "b3.json" }'
flow_file "$case_dir/b3.json" '{ "do": "include", "value": "b4.json" }'
flow_file "$case_dir/b4.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "results: a step four blocks down is named with its block"
status_is 1; fake_used; has res/flow.xml "[b4.json] waitForId missing"
verdict

# And a flow on a device with no HOME: the SDK comes from ANDROID_HOME, the
# helper's cache from the temporary directory.
dev_case no-home-run
screen "$case_dir/adb/dump-1.xml" "$(node TextView greeting Hello)"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Hello" }'
expect "no HOME: a flow runs on a device" 0 "assert (exact): 'Hello' on screen" \
  env -u HOME -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
    FAKE_ADB_DIR="$case_dir/adb" YUKTI_RESULTS_DIR="$case_dir/res" TMPDIR="$case_dir/tmp" "$YUKTI" flow "$case_dir/flow.json"

# ── fix the app, or restart the device (#96) ─────────────────────────────────
# What the engine knows for sure is the device's - a screen that could not be
# read, a screenshot not taken - and is a JUnit <error>. Everything else stays
# a <failure>. The exit status is 1 either way.
red_is(){ has res/flow.xml "<$1 message="; has res/flow.xml "type=\"$2\""
  has res/flow.xml "failures=\"$3\" errors=\"$4\""; }

dev_case junit-unreadable
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "junit: a screen that cannot be read is an error"
status_is 1; fake_used; red_is error DeviceError 0 1
verdict

# One read of three fails, the next ones work, the element is not there: the
# step failed on what it saw. A mark left by the bad read must not decide.
dev_case junit-one-bad-read
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
cp "$case_dir/adb/dump-1.xml" "$case_dir/adb/dump-2.xml"; cp "$case_dir/adb/dump-1.xml" "$case_dir/adb/dump-3.xml"
screen "$case_dir/adb/dump-4.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 3 }'
run_flow "$case_dir/flow.json"
begin "junit: a missed read does not make a missing element an error"
status_is 1; fake_used; red_is failure StepFailed 1 0; has res/flow.xml "not on screen"
verdict

dev_case junit-missing
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "junit: a missing element is a failure"
status_is 1; fake_used; red_is failure StepFailed 1 0
verdict

dev_case junit-screenshot
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
echo fail > "$case_dir/adb/screencap"
flow_file "$case_dir/flow.json" '{ "do": "screenshot", "value": "home" }'
run_flow "$case_dir/flow.json"
begin "junit: a screenshot the device did not take is an error"
status_is 1; fake_used; red_is error DeviceError 0 1; has res/flow.xml "screenshot failed"
verdict

# A name the engine refuses is the author's mistake, not the device's.
dev_case junit-screenshot-name
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "screenshot", "value": "../home" }'
run_flow "$case_dir/flow.json"
begin "junit: a screenshot name the engine refuses is a failure"
status_is 1; red_is failure StepFailed 1 0; has res/flow.xml "must not contain"
verdict

dev_case junit-when-unreadable
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "0" }' \
  '{ "do": "tap", "x": 10, "y": 10, "when": { "visibleId": "title" } }'
run_flow "$case_dir/flow.json"
begin "junit: a condition that cannot read the screen is an error on 00 flow"
status_is 1; fake_used; red_is error FlowError 0 1; has res/flow.xml 'name="00 flow"'
verdict

dev_case junit-bad-file
printf '{ "steps": [' > "$case_dir/flow.json"
run_flow "$case_dir/flow.json"
begin "junit: a flow file that does not build is a failure"
status_is 1; red_is failure FlowFailed 1 0
verdict

# ── how often type and clear read the screen (#106) ──────────────────────────
# A read of the screen costs seconds on a device, so the count of reads is what
# these cases assert, beside the outcome. The fake counts them in `dumps` (adb)
# and `describes` (idb).
VALUE='synthetic.value+22@x.y'   # 22 characters, three bursts of eight

# field <id> <focused> <x1,y1,x2,y2> [text] - an EditText at a given place.
field(){ printf '<node index="0" text="%s" resource-id="com.example:id/%s" class="android.widget.EditText" package="com.example" content-desc="" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="%s" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[%s][%s]" />' \
  "${4:-@TYPED@}" "$1" "$2" "$(printf '%s' "$3" | cut -d, -f1-2)" "$(printf '%s' "$3" | cut -d, -f3-4)"; }
reads_are(){ local got; got="$(cat "$case_dir/adb/dumps" 2>/dev/null || echo 0)"
  [ "$got" = "$1" ] || no "the screen was read $got times, wanted $1"; }
typed_is(){ [ "$(cat "$case_dir/adb/typed" 2>/dev/null)" = "$1" ] || no "the field holds '$(cat "$case_dir/adb/typed" 2>/dev/null)', wanted '$1'"; }

dev_case type-one-read
screen "$case_dir/adb/dump-1.xml" "$(field email true 100,500,900,600)"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_flow "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type: three bursts, the field read once before and once after"
status_is 0; fake_used; reads_are 2; typed_is "$VALUE"
lacks out.txt "lost characters"
verdict

dev_case type-retry
screen "$case_dir/adb/dump-1.xml" "$(field email true 100,500,900,600)"
printf '1' > "$case_dir/adb/lossy"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_flow "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type: a burst that lost a character is caught after the last one and typed again"
status_is 0; typed_is "$VALUE"
has out.txt "attempt 1 lost characters"; has out.txt "22 characters arrived on attempt 2"
verdict

# A value with a " in it: uiautomator quotes such an attribute with ' (the fake
# does what the device does), and a reader of "..." alone saw no text at all -
# "arrived 0 of 16 characters" after three attempts (#100).
dev_case type-double-quote
screen "$case_dir/adb/dump-1.xml" "$(field email true 100,500,900,600)"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_flow "$case_dir/flow.json" TEST_VALUE='Qa&Probe"mask 42'
begin "type: a value with a double quote is read back from its single-quoted attribute"
status_is 0; reads_are 2; typed_is 'Qa&Probe"mask 42'; lacks out.txt "lost characters"
verdict

dev_case assert-double-quote
screen "$case_dir/adb/dump-1.xml" "$(node TextView quote x | sed "s/ text=\"x\"/ text='Say \"hi\"'/; s/ content-desc=\"x\"/ content-desc=''/")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Say \"hi\"" }' '{ "do": "tapText", "value": "Say \"hi\"" }'
run_flow "$case_dir/flow.json"
begin "assertText and tapText: a label with a double quote is found in its single-quoted attribute"
status_is 0; has out.txt "assert (exact): 'Say \"hi\"' on screen"; has adb/log "input tap"
verdict

# "shows" (#128): a field that filters what is typed holds less than was sent.
dev_case type-shows
screen "$case_dir/adb/dump-1.xml" "$(field amount true 100,500,900,600)"
printf '0123456789' > "$case_dir/adb/filter"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "12a!", "shows": "12" }' '{ "do": "assertText", "value": "12" }'
run_flow "$case_dir/flow.json"
begin "type with shows: a digits-only field drops the letters, the step is green and assertText checks the field"
status_is 0; fake_used; reads_are 3; typed_is "12"
lacks out.txt "lost characters"
verdict

dev_case type-shows-own-text
printf '7' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field amount true 100,500,900,600)"
printf '0123456789' > "$case_dir/adb/filter"; printf '1' > "$case_dir/adb/lossy"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "12a!5", "shows": "125" }'
run_flow "$case_dir/flow.json"
begin "type with shows: the field's own text is typed again in front of the value on a retry"
status_is 0; typed_is "7125"
has out.txt "the field shows the expected 3 characters on attempt 2"
verdict

dev_case type-shows-retry
screen "$case_dir/adb/dump-1.xml" "$(field amount true 100,500,900,600)"
printf '0123456789' > "$case_dir/adb/filter"; printf '1' > "$case_dir/adb/lossy"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "12a!5", "shows": "125" }'
run_flow "$case_dir/flow.json"
begin "type with shows: a lost character is still caught and the value typed again"
status_is 0; typed_is "125"
has out.txt "attempt 1 lost characters"; has out.txt "the field shows the expected 3 characters on attempt 2"
verdict

dev_case type-shows-fails
screen "$case_dir/adb/dump-1.xml" "$(field amount true 100,500,900,600)"
printf '0123456789' > "$case_dir/adb/filter"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "12a!", "shows": "13" }'
run_flow "$case_dir/flow.json"
begin "type with shows: a field that shows something else fails with counts, not the values"
status_is 1
has out.txt 'the field does not show what "shows" expects after 3 attempts (it holds 2 characters, "shows" has 2)'
lacks out.txt "12a!"
verdict

dev_case type-filter-no-shows
screen "$case_dir/adb/dump-1.xml" "$(field amount true 100,500,900,600)"
printf '0123456789' > "$case_dir/adb/filter"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "12a!" }'
run_flow "$case_dir/flow.json"
begin "type without shows: a field that drops characters still fails as before"
status_is 1; has out.txt "arrived 2 of 4 characters after 3 attempts"
verdict

dev_case clear-two-reads
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,500,900,600)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 100,500,900,600)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: one read finds the field, one after the delete proves it empty"
status_is 0; fake_used; reads_are 2; typed_is ""
has out.txt "field empty at 500,550"
verdict

dev_case clear-hint
printf 'old text' > "$case_dir/adb/typed"; printf 'Email' > "$case_dir/adb/hint"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,500,900,600)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 100,500,900,600)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: a field showing its hint takes a third read to be called empty"
status_is 0; reads_are 3; typed_is ""
has out.txt "field empty at 500,550"
verdict

dev_case clear-leftover
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,500,900,600)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 100,500,900,600 'left over')"
screen "$case_dir/adb/dump-3.xml" "$(field email true 100,500,900,600 'left ove')"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: text the probing delete still shortens is not called empty"
status_is 1; reads_are 3
has out.txt "the field still holds text after select-all and delete"
verdict

dev_case clear-moved
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 100,900,900,1000)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: the field the keyboard moved up is still the field"
status_is 0; reads_are 2; typed_is ""
has out.txt "the field moved to 100 900 900 1000"
verdict

# An id that another row shares does not settle it (#165): the shape has to.
dev_case clear-other-shape
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600)" "$(field email false 100,1700,900,1800 Other)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 0,300,1080,420)" "$(field email false 100,1700,900,1800 Other)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: a focused field of another width, with an id another row shares, is another field"
status_is 1; reads_are 2
has out.txt "focus is in a different field than the one at 500,1550"
verdict

dev_case clear-other-id
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600)"
screen "$case_dir/adb/dump-2.xml" "$(field search true 100,900,900,1000)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: a focused field with another id is another field"
status_is 1
has out.txt "focus is in a different field (com.example:id/search)"
verdict

# The node a keyboard moves keeps its id; one that arrives without the id the
# field had is another field, whatever its shape.
dev_case clear-id-lost
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 100,900,900,1000 | sed 's/com.example:id\/email//')"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: a moved field that lost its id is another field"
status_is 1; reads_are 2
has out.txt "focus is in a different field than the one at 500,1550"
verdict

# Another field held focus before the tap: a tap that does not take would leave
# the keys to that field, so it is asked for before any key - and left alone.
dev_case clear-focus-stays
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600 Mine)" "$(field name true 100,300,900,400)"
screen "$case_dir/adb/dump-2.xml" "$(field email false 100,1500,900,1600 Mine)" "$(field name true 100,300,900,400)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: focus left in another field stops the step before any key"
status_is 1; reads_are 2; typed_is "old text"
has out.txt "focus is in a different field (com.example:id/name)"
lacks adb/log "keycombination"
verdict

dev_case clear-focus-moves
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600)" "$(field name true 100,300,900,400 Name)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 100,1500,900,1600)" "$(field name false 100,300,900,400 Name)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: focus taken from another field costs one read more, and clears"
status_is 0; reads_are 3; typed_is ""
verdict

# #165. The field is taken by its id when no other node on the screen carries
# it, before the tap and after it: a search field that drops its clear button
# with its text is wider when empty, and a form that scrolls when focus moves
# from the field above carries the field to a new place.
dev_case clear-width-grows
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field search false 150,500,934,600)"
screen "$case_dir/adb/dump-2.xml" "$(field search true 150,500,1004,600)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "search" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: a field with an id of its own that grows wider when emptied is still the field"
status_is 0; reads_are 2; typed_is ""
has out.txt "field empty at 542,550"
verdict

dev_case clear-width-grows-coords
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field search false 150,1150,934,1250)"
screen "$case_dir/adb/dump-2.xml" "$(field search true 150,1150,1004,1250)"
flow_file "$case_dir/flow.json" '{ "do": "clearText", "x": "50%", "y": "50%" }'
run_flow "$case_dir/flow.json"
begin "clearText by coordinates: a field of another width is still another field"
status_is 1; reads_are 2
has out.txt "focus is in a different field than the one at 540,1200"
verdict

dev_case clear-focus-moves-scrolled
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600 Mine)" "$(field name true 100,300,900,400 Name)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 100,900,900,1000)" "$(field name false 100,-300,900,-200 Name)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: focus taken from the field above, the form scrolled - the field with its own id is cleared"
status_is 0; reads_are 3; typed_is ""
has out.txt "the field moved to 100 900 900 1000"
verdict

dev_case clear-focus-moves-scrolled-shared-id
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600 Mine)" "$(field email false 100,1700,900,1800 Other)" "$(field name true 100,300,900,400 Name)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 100,900,900,1000)" "$(field email false 100,1100,900,1200 Other)" "$(field name false 100,-300,900,-200 Name)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: focus moved, the form scrolled, the id is shared - stopped before any key"
status_is 1; reads_are 2; typed_is "old text"
has out.txt "focus is in a different field than the one at 500,1550"
lacks adb/log "keycombination"
verdict

# Both halves of "only one, before the tap and after it": a namesake that
# appears after the tap, or one that was there before and is gone, keeps the
# shape as the proof.
dev_case clear-namesake-appears
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 150,300,700,420)" "$(field email false 100,1700,900,1800 Other)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: an id that a second field carries after the tap does not take the moved field"
status_is 1; reads_are 2
has out.txt "focus is in a different field than the one at 500,1550"
verdict

dev_case clear-namesake-gone
printf 'old text' > "$case_dir/adb/typed"
screen "$case_dir/adb/dump-1.xml" "$(field email false 100,1500,900,1600)" "$(field email false 100,1700,900,1800 Other)"
screen "$case_dir/adb/dump-2.xml" "$(field email true 0,300,1080,420)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: an id that a second field carried before the tap does not take the moved field"
status_is 1; reads_are 2
has out.txt "focus is in a different field than the one at 500,1550"
verdict

# iOS: the fake idb first in PATH, the simulator id where the engine keeps it.
ios_case(){ new_case "$1"; mkdir -p "$case_dir/idb" "$case_dir/res" "$case_dir/tmp" "$case_dir/stacks"
  printf 'FAKE-UDID' > "$case_dir/tmp/yukti-udid"; }
# tree <file> <element>... - an idb describe-all answer.
tree(){ local f="$1" e sep=""; shift
  { printf '['; for e in "$@"; do printf '%s%s' "$sep" "$e"; sep=","; done; printf ']\n'; } > "$f"; }
# itext <id> <y> [value] - a text field 300 wide and 40 high at x 40.
itext(){ printf '{"type":"TextField","role_description":"text field","AXUniqueId":"%s","AXLabel":"","AXValue":%s,"frame":{"x":40,"y":%s,"width":300,"height":40}}' \
  "$1" "${3:-\"@TYPED@\"}" "$2"; }
# The fake sample and lldb are first in PATH for every iOS flow, and the companion
# log is the case's: a blank tree names a pid, and no case may sample, attach to
# or read the log of whatever runs on this machine.
run_ios(){ local f="$1"; shift
  env -u YUKTI_VARIANT -u YUKTI_CONFIG PATH="$ROOT/tests/fake-sdk/stacks-bin:$ROOT/tests/fake-sdk/idb-bin:$PATH" YUKTI_PLATFORM=ios FAKE_IDB_DIR="$case_dir/idb" \
    FAKE_STACKS_DIR="$case_dir/stacks" YUKTI_IDB_LOGS="$case_dir/idblogs" YUKTI_RESULTS_DIR="$case_dir/res" TMPDIR="$case_dir/tmp" "$@" \
    "$YUKTI" flow "$f" > "$case_dir/out" 2>&1
  run_status=$?
  sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"; }
ireads_are(){ local got; got="$(cat "$case_dir/idb/describes" 2>/dev/null || echo 0)"
  [ "$got" = "$1" ] || no "the screen was read $got times, wanted $1"; }
ityped_is(){ [ "$(cat "$case_dir/idb/typed" 2>/dev/null)" = "$1" ] || no "the field holds '$(cat "$case_dir/idb/typed" 2>/dev/null)', wanted '$1'"; }
bursts_are(){ local got; got="$(grep -c '^ui text ' "$case_dir/idb/log" 2>/dev/null)"
  [ "$got" = "$1" ] || no "$got calls to type, wanted $1"; }

ios_case ios-type
tree "$case_dir/idb/desc-1.json" "$(itext name 100 '"Ada"')" "$(itext email 200)"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a key at a time, the fields read once before and once after"
status_is 0; ireads_are 2; bursts_are 22; ityped_is "$VALUE"
verdict

ios_case ios-type-retry
tree "$case_dir/idb/desc-1.json" "$(itext email 200)"
printf '1' > "$case_dir/idb/lossy"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a lost character is deleted back out and the value typed again"
status_is 0; ityped_is "$VALUE"; bursts_are 44
has out.txt "22 characters arrived on attempt 2"
verdict

ios_case ios-type-fails
tree "$case_dir/idb/desc-1.json" "$(itext email 200)"
printf '' > "$case_dir/idb/lossy"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a field that keeps losing characters fails with counts, not the value"
status_is 1; has out.txt "arrived 0 of 22 characters after 3 attempts"
lacks out.txt "$VALUE"
verdict

ios_case ios-type-unchanged
tree "$case_dir/idb/desc-1.json" "$(itext email 200 "\"$VALUE\"")"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a field that already held the value is not where the keys went"
status_is 1; has out.txt "arrived 0 of 22 characters after 3 attempts"
verdict

# Between the two reads the layout moved up - the keyboard, or a scroll to the
# caret - and a field of the same shape above holds text of its own. The field
# typed into is the one in the same place in the column, not the neighbour.
ios_case ios-type-shifted
tree "$case_dir/idb/desc-1.json" "$(itext name 100 '"Ada"')" "$(itext email 200)"
tree "$case_dir/idb/desc-2.json" "$(itext name 50 '"Ada"')" "$(itext email 150)"
printf '1' > "$case_dir/idb/lossy"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a layout that moved between the reads still finds the field"
status_is 0; ityped_is "$VALUE"
has out.txt "22 characters arrived on attempt 2"
verdict

ios_case ios-type-shifted-lost
tree "$case_dir/idb/desc-1.json" "$(itext name 100 '"Ada"')" "$(itext email 200)"
tree "$case_dir/idb/desc-2.json" "$(itext name 50 '"Ada"')" "$(itext email 150)"
printf '' > "$case_dir/idb/lossy"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a moved neighbour's own text is not counted as arrived"
status_is 1; has out.txt "arrived 0 of 22 characters after 3 attempts"
verdict

ios_case ios-type-secure
tree "$case_dir/idb/desc-1.json" "$(itext pin 200 '"@DOTS@"')"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a secure field is compared as dots"
status_is 0; ireads_are 2; ityped_is "$VALUE"
lacks out.txt "lost characters"
verdict

ios_case ios-type-placeholder
printf 'Email' > "$case_dir/idb/hint"
tree "$case_dir/idb/desc-1.json" "$(itext email 200)"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a placeholder the value replaced is not text of the field's own"
status_is 0; ireads_are 2; ityped_is "$VALUE"
lacks out.txt "lost characters"
verdict

ios_case ios-type-placeholder-lost
printf 'Email' > "$case_dir/idb/hint"; printf '1' > "$case_dir/idb/lossy"
tree "$case_dir/idb/desc-1.json" "$(itext email 200)"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a key lost in a field with a placeholder is typed again"
status_is 0; ityped_is "$VALUE"
has out.txt "22 characters arrived on attempt 2"
verdict

ios_case ios-type-shows
tree "$case_dir/idb/desc-1.json" "$(itext amount 200)"
printf '0123456789' > "$case_dir/idb/filter"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "12a!", "shows": "12" }'
run_ios "$case_dir/flow.json"
begin "type with shows on iOS: a digits-only field drops the letters and the step is green"
status_is 0; ireads_are 2; bursts_are 4; ityped_is "12"
verdict

ios_case ios-type-shows-fails
tree "$case_dir/idb/desc-1.json" "$(itext amount 200)"
printf '0123456789' > "$case_dir/idb/filter"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "12a!", "shows": "13" }'
run_ios "$case_dir/flow.json"
begin "type with shows on iOS: a field that shows something else fails with counts"
status_is 1
has out.txt 'the field does not show what "shows" expects after 3 attempts (it holds 2 characters, "shows" has 2)'
lacks out.txt "12a!"
verdict

ios_case ios-clear
printf 'old text' > "$case_dir/idb/typed"
tree "$case_dir/idb/desc-1.json" "$(itext email 200)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_ios "$case_dir/flow.json"
begin "clearTextId on iOS: one read finds the field, one proves it empty"
status_is 0; ireads_are 2; ityped_is ""
has out.txt "field empty at 190,220"
verdict

# A plain field shows its placeholder as its value while it is empty, as a
# secure one does. idb names no placeholder, so one digit tells the two apart.
ios_case ios-clear-placeholder-empty
printf 'Email' > "$case_dir/idb/hint"
tree "$case_dir/idb/desc-1.json" "$(itext email 200)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_ios "$case_dir/flow.json"
begin "clearTextId on iOS: an empty plain field's placeholder is not text left behind"
status_is 0; ireads_are 4; ityped_is ""
has out.txt "field empty at 190,220 (it shows its placeholder)"
has idb/log "ui text --udid FAKE-UDID 1"
verdict

ios_case ios-clear-placeholder
printf 'Email' > "$case_dir/idb/hint"; printf 'old text' > "$case_dir/idb/typed"
tree "$case_dir/idb/desc-1.json" "$(itext email 200)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_ios "$case_dir/flow.json"
begin "clearTextId on iOS: a plain field is empty once its text gives way to the placeholder"
status_is 0; ityped_is ""
has out.txt "field empty at 190,220 (it shows its placeholder)"
verdict

# deletes_are <n> - how many delete keys reached the fake.
deletes_are(){ local got; got="$(grep -c 'ui key --udid FAKE-UDID 42' "$case_dir/idb/log" 2>/dev/null)"
  [ "$got" = "$1" ] || no "$got deletes, wanted $1"; }

ios_case ios-clear-placeholder-text-left
tree "$case_dir/idb/desc-1.json" "$(itext email 200 '"zqx old"')"
tree "$case_dir/idb/desc-2.json" "$(itext email 200 '"zqx"')"
tree "$case_dir/idb/desc-3.json" "$(itext email 200 '"zqx1"')"
tree "$case_dir/idb/desc-4.json" "$(itext email 200 '"zqx"')"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_ios "$case_dir/flow.json"
begin "clearTextId on iOS: text the deletes missed is not taken for a placeholder, and the digit goes again"
status_is 1; deletes_are 8
has out.txt "the field still holds text after 7 deletes"
lacks out.txt "zqx"
verdict

ios_case ios-clear-placeholder-no-digit
tree "$case_dir/idb/desc-1.json" "$(itext email 200 '"Email"')"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_ios "$case_dir/flow.json"
begin "clearTextId on iOS: a value no key changes is not called a placeholder"
status_is 1; deletes_are 5
has out.txt "took no digit to tell"
verdict

ios_case ios-clear-placeholder-digit-stays
tree "$case_dir/idb/desc-1.json" "$(itext email 200 '"Email"')"
tree "$case_dir/idb/desc-3.json" "$(itext email 200 '"1"')"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "email" }'
run_ios "$case_dir/flow.json"
begin "clearTextId on iOS: a digit its delete did not take back stops the step"
status_is 1
has out.txt "the digit typed to tell a placeholder from text is still in the field"
verdict

# isecure <id> <y> - a secure text field: dots while it holds text, its
# placeholder (the hint) while it is empty, as a simulator reports one.
isecure(){ printf '{"type":"TextField","role_description":"secure text field","AXUniqueId":"%s","AXLabel":"","AXValue":"@SECURE@","frame":{"x":40,"y":%s,"width":300,"height":40}}' \
  "$1" "$2"; }

ios_case ios-clear-secure-empty
printf 'Password' > "$case_dir/idb/hint"
tree "$case_dir/idb/desc-1.json" "$(isecure password 200)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "password" }'
run_ios "$case_dir/flow.json"
begin "clearTextId on iOS: an empty secure field's placeholder is not text to delete"
status_is 0; ityped_is ""
has out.txt "the field was already empty"
lacks idb/log "ui key"
verdict

ios_case ios-clear-secure
printf 'Password' > "$case_dir/idb/hint"; printf 'old pass' > "$case_dir/idb/typed"
tree "$case_dir/idb/desc-1.json" "$(isecure password 200)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "password" }'
run_ios "$case_dir/flow.json"
begin "clearTextId on iOS: a secure field is empty once its dots give way to the placeholder"
status_is 0; ityped_is ""
has out.txt "field empty at 190,220"
verdict

# A React Native multiline input: idb calls it a TextArea, role "Group" (#142).
# It is a text field for every step that types, clears, finds or masks one - a
# step that skipped it typed the value three times and failed with 0 arrived.
# itextarea <id> <y> [value] [label] - 300 wide and 40 high at x 40, as itext.
itextarea(){ printf '{"type":"TextArea","role_description":"Group","AXUniqueId":"%s","AXLabel":"%s","AXValue":%s,"frame":{"x":40,"y":%s,"width":300,"height":40}}' \
  "$1" "${4:-}" "${3:-\"@TYPED@\"}" "$2"; }

ios_case ios-type-textarea
tree "$case_dir/idb/desc-1.json" "$(itext name 100 '"Ada"')" "$(itextarea note 200)"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a multiline box takes the value once, on the first attempt"
status_is 0; ireads_are 2; bursts_are 22; ityped_is "$VALUE"
lacks out.txt "attempt"
verdict

ios_case ios-type-textarea-retry
tree "$case_dir/idb/desc-1.json" "$(itextarea note 200)"
printf '1' > "$case_dir/idb/lossy"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "type on iOS: a character a multiline box lost is still deleted back out and typed again"
status_is 0; ityped_is "$VALUE"; bursts_are 44
has out.txt "22 characters arrived on attempt 2"
verdict

# The box keeps letters only, so every attempt leaves the value with gaps: the
# step fails, and the tree it leaves masks the pieces as a text field's are.
ios_case ios-type-textarea-fails-masked
tree "$case_dir/idb/desc-1.json" "$(itextarea note 200)" \
  '{"type":"StaticText","role_description":"text","AXLabel":"'"$MARK"'","AXValue":null,"frame":{"x":40,"y":300,"width":300,"height":20}}'
printf 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ' > "$case_dir/idb/filter"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_NOTE}" }'
run_ios "$case_dir/flow.json" TEST_NOTE='Pa&ss"w0rd!Long'
begin "type on iOS: a multiline box that drops characters fails, and its tree masks the pieces"
status_is 1; has out.txt "after 3 attempts"; file_full res/flow-fail.json
has res/flow-fail.json "$MARK"
lacks res/flow-fail.json 'Long'; lacks res/flow-fail.json 'Passwrd'
verdict

ios_case ios-clear-textarea
printf 'old text' > "$case_dir/idb/typed"
tree "$case_dir/idb/desc-1.json" "$(itextarea note 200)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "note" }'
run_ios "$case_dir/flow.json"
begin "clearTextId on iOS: a multiline box is cleared as a text field"
status_is 0; ireads_are 2; ityped_is ""
has out.txt "field empty at 190,220"
verdict

# Its caption above it says the same word: the box, as an input, takes the tap.
# Neither has an id, so the words alone decide.
ios_case ios-taptext-textarea
tree "$case_dir/idb/desc-1.json" \
  '{"type":"StaticText","role_description":"text","AXLabel":"Note","AXValue":null,"frame":{"x":40,"y":100,"width":300,"height":40}}' \
  "$(itextarea "" 200 null Note)"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Note" }'
run_ios "$case_dir/flow.json"
begin "tapText on iOS: a multiline box outranks its caption of the same words"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 190 220"
verdict

# A card whose id is the query, and inside it a button whose id begins with the
# query: the card is what the step names. At 6 for the id itself the button won
# (5 for a part of its id, 1 clickable, 1 focusable), and a search for the card
# stopped at its first row with the rest of the card below the screen's edge.
ios_case ios-taptext-exact-id
tree "$case_dir/idb/desc-1.json" \
  '{"type":"Other","role_description":"group","AXLabel":null,"AXValue":null,"AXUniqueId":"card","frame":{"x":0,"y":400,"width":400,"height":300}}' \
  '{"type":"Button","role_description":"button","AXLabel":"Refresh","AXValue":null,"AXUniqueId":"card-source","frame":{"x":20,"y":420,"width":360,"height":20}}'
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "card" }'
run_ios "$case_dir/flow.json"
begin "tapText on iOS: the id that is the query exactly outranks a button whose id begins with it"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 200 550"; lacks idb/log "ui tap --udid FAKE-UDID 200 430"
verdict

# The exact id is no trump over what is on the screen: a visible Save, and an
# element whose id is "save" below the screen's edge. The visible one is
# tapped, as before #243 (with 20 for the exact id the tap went off the screen
# and the optional step said it had tapped).
ios_case ios-optional-exact-id-offscreen
tree "$case_dir/idb/desc-1.json" '{"type":"Application","AXUniqueId":"","AXLabel":"App","traits":["None"],"frame":{"x":0,"y":0,"width":402,"height":874}}' \
  '{"type":"Button","role_description":"button","AXLabel":"Save","AXValue":null,"AXUniqueId":"save-button","frame":{"x":100,"y":400,"width":200,"height":40}}' \
  '{"type":"Other","role_description":"group","AXLabel":null,"AXValue":null,"AXUniqueId":"save","frame":{"x":0,"y":1200,"width":400,"height":100}}'
flow_file "$case_dir/flow.json" '{ "do": "optionalTapText", "value": "Save" }'
run_ios "$case_dir/flow.json"
begin "optionalTapText on iOS: a visible label beats an id that is the query exactly but lies off the screen"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 200 420"; lacks idb/log "ui tap --udid FAKE-UDID 200 1250"
verdict

# A text field whose id holds the query keeps its rank: the field email-input,
# filled in, against a button email-save labelled "Save email". The field is
# tapped, as before #243 (an empty field won by its hint, a filled one lost).
ios_case ios-taptext-field-over-button
tree "$case_dir/idb/desc-1.json" '{"type":"Application","AXUniqueId":"","AXLabel":"App","traits":["None"],"frame":{"x":0,"y":0,"width":402,"height":874}}' \
  '{"type":"TextField","role_description":"text field","AXLabel":"","AXValue":"ada@example.com","AXUniqueId":"email-input","frame":{"x":40,"y":200,"width":300,"height":40}}' \
  '{"type":"Button","role_description":"button","AXLabel":"Save email","AXValue":null,"AXUniqueId":"email-save","frame":{"x":100,"y":400,"width":200,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "email" }'
run_ios "$case_dir/flow.json"
begin "tapText on iOS: a text field whose id holds the query beats a button whose label holds it"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 190 220"; lacks idb/log "ui tap --udid FAKE-UDID 200 420"
verdict

# hideKeyboard on Android (#151). Back goes first while the input method says
# the keyboard is up: the IME takes it. Escape reaches the window, and a dialog
# around the field (the fake's "modal") takes it as Back and closes.
dev_case hide-keyboard-back
: > "$case_dir/adb/keyboard"; : > "$case_dir/adb/modal"
screen "$case_dir/adb/dump-1.xml" "$(node EditText query Item true)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: Back while the keyboard is up, no escape, and a dialog around the field stays"
status_is 0; fake_used
has out.txt "hideKeyboard: keyboard closed"
has adb/log "shell input keyevent 4"; lacks adb/log "keyevent 111"
[ -e "$case_dir/adb/modal" ] || no "the dialog around the field closed"
verdict

# FOCUS_MAIN, FOCUS_DIALOG - the focused window as dumpsys names it.
FOCUS_MAIN='  mCurrentFocus=Window{1a2b u0 com.example/com.example.MainActivity}'
FOCUS_DIALOG='  mCurrentFocus=Window{3c4d u0 com.example}'

dev_case hide-keyboard-escape-fallback
: > "$case_dir/adb/keyboard"; : > "$case_dir/adb/back-stays"
printf '%s\n' "$FOCUS_MAIN" > "$case_dir/adb/focus"
screen "$case_dir/adb/dump-1.xml" "$(node EditText query Item true)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: a keyboard Back leaves up gets escape, with a warning"
status_is 0
has out.txt "Back did not close the keyboard - trying escape, which a dialog around the field may take as Back and close"
has out.txt "keyboard closed (escape)"
[ "$(grep -n 'keyevent' "$case_dir/adb/log" | cut -d' ' -f4 | tr '\n' ' ')" = "4 111 " ] \
  || no "keys were not Back then escape: $(grep 'keyevent' "$case_dir/adb/log" | tr '\n' ' ')"
verdict

dev_case hide-keyboard-escape-dialog
: > "$case_dir/adb/keyboard"; : > "$case_dir/adb/back-stays"
printf '%s\n' "$FOCUS_MAIN" > "$case_dir/adb/focus"; printf '%s\n' "$FOCUS_DIALOG" > "$case_dir/adb/modal"
screen "$case_dir/adb/dump-1.xml" "$(node EditText query Item true)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: escape that closes the dialog around the field with the keyboard fails the step"
status_is 1
has out.txt "escape closed the keyboard and the window with it - focus went from 'mCurrentFocus=Window{3c4d u0 com.example}' to 'mCurrentFocus=Window{1a2b u0 com.example/com.example.MainActivity}'"
verdict

# The keyboard went between the caller's question and the close: kb_close asks
# again itself, and presses nothing.
dev_case hide-keyboard-gone-before-key
: > "$case_dir/adb/keyboard"; : > "$case_dir/adb/modal"; printf 'up down' > "$case_dir/adb/kb-reads"
screen "$case_dir/adb/dump-1.xml" "$(node EditText query Item true)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: a keyboard gone by the time of the key gets no key at all"
status_is 0
has out.txt "hideKeyboard: no keyboard was up any more"
lacks adb/log "keyevent"
[ -e "$case_dir/adb/modal" ] || no "the dialog around the field closed"
verdict

# A keyboard that takes a moment to go after Back is waited for, not sent escape.
dev_case hide-keyboard-slow
: > "$case_dir/adb/keyboard"; : > "$case_dir/adb/modal"; printf 'up up up up' > "$case_dir/adb/kb-reads"
screen "$case_dir/adb/dump-1.xml" "$(node EditText query Item true)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: a keyboard still going 0.5 s after Back is waited for, and gets no escape"
status_is 0
has out.txt "hideKeyboard: keyboard closed"
has adb/log "shell input keyevent 4"; lacks adb/log "keyevent 111"
[ -e "$case_dir/adb/modal" ] || no "the dialog around the field closed"
verdict

dev_case hide-keyboard-android-none
screen "$case_dir/adb/dump-1.xml" "$(node EditText query Item)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: with no keyboard up no key is pressed, Back least of all"
status_is 0; fake_used
has out.txt "no keyboard was up"
lacks adb/log "keyevent"
verdict

# A keyboard on its way (#244): the tap before put focus in a text field, and
# the input method draws the keyboard after the first question. With a field
# holding focus the input method is asked again, and the keyboard that comes up
# is closed.
dev_case hide-keyboard-coming
printf 'down down up up' > "$case_dir/adb/kb-reads"
screen "$case_dir/adb/dump-1.xml" "$(node EditText answer '' true)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: a keyboard that comes up after the first question for a focused field is waited for and closed"
status_is 0; fake_used
has out.txt "hideKeyboard: the keyboard came up for the focused field 'answer'"
# Two pauses while it is down, and 0.5 s more once it is reported up, before
# Back: "shown" can come before the keyboard is drawn.
n="$(sed -n '1,/the keyboard came up/p' "$case_dir/out.txt" | grep -c 'pause keyboard')"
[ "$n" -eq 3 ] || no "$n keyboard pauses before Back, wanted 3 (two waiting, one once it is up)"
has out.txt "hideKeyboard: keyboard closed"
has adb/log "shell input keyevent 4"; lacks adb/log "keyevent 111"
verdict

# A focused field whose keyboard never comes: 2 s of questions, no key, a pass
# that names the field.
dev_case hide-keyboard-focused-none-comes
screen "$case_dir/adb/dump-1.xml" "$(node EditText answer '' true)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: a focused field with no keyboard is waited for 2 s, then the step passes and names it"
status_is 0; fake_used
has out.txt "no keyboard was up - none came for the focused field 'answer' in 2 s"
lacks adb/log "keyevent"
n="$(grep -c 'dumpsys input_method' "$case_dir/adb/log")"
[ "$n" -eq 5 ] || no "the input method was asked $n times, wanted 1 + 4"
verdict

# No focused field: nothing raises a keyboard, one question and no wait.
dev_case hide-keyboard-no-focus-no-wait
screen "$case_dir/adb/dump-1.xml" "$(node EditText answer '')"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: with no field holding focus the input method is asked once"
status_is 0; fake_used
has out.txt "hideKeyboard: no keyboard was up"
lacks out.txt "none came"
n="$(grep -c 'dumpsys input_method' "$case_dir/adb/log")"
[ "$n" -eq 1 ] || no "the input method was asked $n times, wanted 1"
verdict

# The device stops answering while the keyboard is waited for: the step stops,
# an unanswered question is not "no keyboard".
dev_case hide-keyboard-coming-no-answer
printf 'down none' > "$case_dir/adb/kb-reads"
screen "$case_dir/adb/dump-1.xml" "$(node EditText answer '' true)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_flow "$case_dir/flow.json"
begin "hideKeyboard on Android: no answer from the input method while a keyboard is waited for fails the step"
status_is 1
has out.txt "hideKeyboard: the device did not report its input method state"
lacks adb/log "keyevent"
verdict

# The close before a swipe is the same close.
dev_case hide-keyboard-before-swipe
: > "$case_dir/adb/keyboard"; : > "$case_dir/adb/modal"
screen "$case_dir/adb/dump-1.xml" "$(node EditText query Item true)" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }'
run_flow "$case_dir/flow.json"
begin "scroll on Android: the keyboard is closed with Back before the swipe, and a dialog around the field stays"
status_is 0
has out.txt "before swiping: keyboard closed"
has adb/log "shell input keyevent 4"; lacks adb/log "keyevent 111"; has adb/log "input swipe"
[ -e "$case_dir/adb/modal" ] || no "the dialog around the field closed"
verdict

# hideKeyboard on iOS. A simulator lists its keyboard as plain buttons, one per
# key, and no element of type keyboard; escape does not close it.
ios_case ios-hide-keyboard-drag
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/drag-closes"
tree "$case_dir/idb/desc-1.json" "$(itext email 200 '"a@b.c"')"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: keys listed as buttons are a keyboard, and a drag above it closes it"
status_is 0
has out.txt "keyboard closed (drag)"
has idb/log "ui swipe"
lacks idb/log "ui key"; lacks idb/log "ui tap"
verdict

# idone <y> - a "Done" button 60 wide and 40 high at x 320: on the bar above
# the keys when its bottom edge is within 80 points above their top row.
idone(){ printf '{"type":"Button","role_description":"button","AXLabel":"Done","frame":{"x":320,"y":%s,"width":60,"height":40}}' "$1"; }

# The drag does not close this keyboard (#91); the bar above it has Done.
ios_case ios-hide-keyboard-done
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/done-closes"; : > "$case_dir/idb/return-closes"
tree "$case_dir/idb/desc-1.json" "$(itext email 200 '"a@b.c"')" "$(idone 546)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a keyboard the drag leaves up is closed with Done on the bar above it"
status_is 0
has out.txt "keyboard closed (Done above the keyboard - the app's own button, it may have acted)"
has idb/log "ui swipe"; has idb/log "ui tap --udid FAKE-UDID 350 566"; lacks idb/log "ui key"
verdict

# No room for the drag is no reason to stop: Done is still there.
ios_case ios-hide-keyboard-no-room-done
printf '150' > "$case_dir/idb/keyboard"; : > "$case_dir/idb/done-closes"
tree "$case_dir/idb/desc-1.json" "$(itext email 40 '"a@b.c"')" "$(idone 80)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a keyboard with no room above it for the drag goes on to Done"
status_is 0
has out.txt "keyboard closed (Done above the keyboard - the app's own button, it may have acted)"
lacks idb/log "ui swipe"; has idb/log "ui tap --udid FAKE-UDID 350 100"; lacks idb/log "ui key"
verdict

# A "Done" at the top of the screen is the app's own button, not the bar above
# the keys, and is not tapped.
ios_case ios-hide-keyboard-done-elsewhere
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/done-closes"
tree "$case_dir/idb/desc-1.json" "$(idone 60)" "$(itext email 200 '"a@b.c"')"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a Done that is not on the bar above the keys is not tapped"
status_is 1
has out.txt "the keyboard is still up after a drag above it - not tried: Done (no Done button above the keyboard) - if this form may take Return, close it with pressKey 'enter'"
lacks idb/log "ui tap"; lacks idb/log "ui key"
verdict

# A modal form: Cancel and Done in its navigation bar, a "+" high up. The "+"
# is not a key, so the keyboard top stays at its keys, and the bar's Done -
# which would save the form - is not tapped.
ios_case ios-hide-keyboard-nav-done
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/done-closes"
tree "$case_dir/idb/desc-1.json" \
  '{"type":"Button","role_description":"button","AXLabel":"Cancel","frame":{"x":16,"y":50,"width":70,"height":44}}' \
  "$(idone 50)" \
  '{"type":"Button","role_description":"button","AXLabel":"+","frame":{"x":180,"y":110,"width":40,"height":40}}' \
  "$(itext title 200 '"Item"')"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a one-character button high up is not a key, and a Done in the navigation bar is not tapped"
status_is 1
has out.txt "the keyboard is still up after a drag above it - not tried: Done (no Done button above the keyboard)"
has idb/log "ui swipe"; lacks idb/log "ui tap"
verdict

# A full-width Done riding on the keyboard is the form's own button.
ios_case ios-hide-keyboard-footer-done
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/done-closes"
tree "$case_dir/idb/desc-1.json" "$(itext title 200 '"Item"')" \
  '{"type":"Button","role_description":"button","AXLabel":"Done","frame":{"x":16,"y":530,"width":358,"height":50}}'
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a full-width Done above the keyboard is not the keyboard bar, and is not tapped"
status_is 1
has out.txt "not tried: Done (no Done button above the keyboard)"
lacks idb/log "ui tap"
verdict

# The return key itself may be labelled Done; pressing it is Return.
ios_case ios-hide-keyboard-return-done
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/done-closes"; printf 'Done' > "$case_dir/idb/return-label"
tree "$case_dir/idb/desc-1.json" "$(itext title 200 '"Item"')"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a return key labelled Done is not the bar's Done, and is not tapped"
status_is 1
has out.txt "not tried: Done (no Done button above the keyboard)"
lacks idb/log "ui tap"; lacks idb/log "ui key"
verdict

# itoolbar <x> <width> - a toolbar on top of the keys (y 546-590).
itoolbar(){ printf '{"type":"Toolbar","role_description":"toolbar","AXLabel":"","frame":{"x":%s,"y":546,"width":%s,"height":44}}' "$1" "$2"; }

ios_case ios-hide-keyboard-toolbar-done
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/done-closes"
tree "$case_dir/idb/desc-1.json" "$(itext title 200 '"Item"')" "$(itoolbar 0 402)" "$(idone 548)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a Done inside the toolbar on top of the keys is tapped"
status_is 0
has out.txt "keyboard closed (Done above the keyboard - the app's own button, it may have acted)"
has idb/log "ui tap --udid FAKE-UDID 350 568"
verdict

# A keyboard element whose frame takes in the bar: the top is still the keys'.
ios_case ios-hide-keyboard-element-bar
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/keyboard-element"; : > "$case_dir/idb/done-closes"
tree "$case_dir/idb/desc-1.json" "$(itext title 200 '"Item"')" "$(itoolbar 0 402)" "$(idone 548)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a keyboard element that takes in the bar keeps the Done above the keys reachable"
status_is 0
has out.txt "keyboard closed (Done above the keyboard"
has idb/log "ui swipe"; has idb/log "ui tap --udid FAKE-UDID 350 568"
verdict

ios_case ios-hide-keyboard-toolbar-outside
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/done-closes"
tree "$case_dir/idb/desc-1.json" "$(itext title 200 '"Item"')" "$(itoolbar 0 300)" "$(idone 548)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: with a toolbar on top of the keys, a Done outside it is not tapped"
status_is 1
has out.txt "not tried: Done (no Done button above the keyboard)"
lacks idb/log "ui tap"
verdict

ios_case ios-hide-keyboard-nothing
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/return-closes"
tree "$case_dir/idb/desc-1.json" "$(itext email 200 '"a@b.c"')" "$(idone 546)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a keyboard neither closes stops the step with what was tried, and Return is not pressed"
status_is 1
has out.txt "hideKeyboard: the keyboard is still up after a drag above it, the Done button above it - if this form may take Return, close it with pressKey 'enter'"
lacks out.txt "not tried"; lacks idb/log "ui key"
verdict

# Return would close this keyboard, and could submit the form with it.
ios_case ios-hide-keyboard-no-return
: > "$case_dir/idb/keyboard"; : > "$case_dir/idb/return-closes"
tree "$case_dir/idb/desc-1.json" "$(itext email 200 '"a@b.c"')"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a keyboard the drag leaves up stops the flow, and Return is never pressed for it"
status_is 1
has out.txt "the keyboard is still up after a drag above it"
has out.txt "close it with pressKey 'enter'"
has idb/log "ui swipe"; lacks idb/log "ui key"
verdict

ios_case ios-hide-keyboard-no-room
printf '150' > "$case_dir/idb/keyboard"; : > "$case_dir/idb/drag-closes"
tree "$case_dir/idb/desc-1.json" "$(itext email 100 '"a@b.c"')"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a keyboard with no room above it for the drag says that, not that a drag failed"
status_is 1
has out.txt "the keyboard reaches up to y 150, with no room above it"
lacks out.txt "a drag did not"; lacks out.txt "after a drag"
lacks idb/log "ui swipe"; lacks idb/log "ui key"
verdict

KAPP='{"type":"Application","role_description":"application","AXLabel":"App","frame":{"x":0,"y":0,"width":402,"height":874}}'
# A numeric keypad labels its key "Delete" with a capital D (#145): it is a
# keyboard when the ten digits around it have the shape of a keypad.
ios_case ios-hide-keypad
: > "$case_dir/idb/keypad"; : > "$case_dir/idb/drag-closes"
tree "$case_dir/idb/desc-1.json" "$KAPP" "$(itext amount 200 '"12"')"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a numeric keypad with its capital Delete is a keyboard, and the drag closes it"
status_is 0; has out.txt "keyboard closed (drag)"; has idb/log "ui swipe"; lacks out.txt "no keyboard was up"
verdict

# idb also lists elements parked below the window: the bottom of the screen is
# the window's, not the lowest frame in the tree.
ios_case ios-hide-keypad-parked
: > "$case_dir/idb/keypad"; : > "$case_dir/idb/drag-closes"
tree "$case_dir/idb/desc-1.json" "$KAPP" "$(itext amount 200 '"12"')" \
  '{"type":"Button","role_description":"button","AXLabel":"Later","frame":{"x":0,"y":2000,"width":100,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: an element parked below the window does not hide the keypad"
status_is 0; has out.txt "keyboard closed (drag)"; lacks out.txt "no keyboard was up"
verdict

# A one-character button of the app above the form does not move the drag:
# it is measured from the keypad's keys, whose top is at y 583.
ios_case ios-hide-keypad-app-letter
: > "$case_dir/idb/keypad"; : > "$case_dir/idb/drag-closes"
tree "$case_dir/idb/desc-1.json" "$KAPP" "$(itext amount 200 '"12"')" \
  '{"type":"Button","role_description":"button","AXLabel":"A","frame":{"x":10,"y":150,"width":30,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: the drag over a keypad starts above its keys, not above an app's letter button"
status_is 0; has out.txt "keyboard closed (drag)"; has idb/log "200 433 200 523"
verdict

# The drag leaves this keypad up; the bar above its keys has Done.
ios_case ios-hide-keypad-done
: > "$case_dir/idb/keypad"; : > "$case_dir/idb/done-closes"
tree "$case_dir/idb/desc-1.json" "$KAPP" "$(itext amount 200 '"12"')" "$(idone 539)"
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: a keypad the drag leaves up is closed with Done on the bar above it"
status_is 0
has out.txt "keyboard closed (Done above the keyboard - the app's own button, it may have acted)"
has idb/log "ui swipe"; has idb/log "ui tap --udid FAKE-UDID 350 559"; lacks idb/log "ui key"
verdict

# The same buttons drawn by an app in the top half of its screen: a "Delete"
# and ten digits of its own are not a keypad.
ios_case ios-hide-keypad-app-digits
tree "$case_dir/idb/desc-1.json" "$KAPP" \
  $(for d in 1 2 3 4 5 6 7 8 9 0; do printf '{"type":"Button","role_description":"button","AXLabel":"%s","frame":{"x":%d,"y":100,"width":30,"height":40}} ' "$d" $(( d * 36 )); done) \
  '{"type":"Button","role_description":"button","AXLabel":"Delete","frame":{"x":40,"y":300,"width":120,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: an app's Delete and digit buttons high on the screen are not a keypad"
status_is 0; has out.txt "no keyboard was up"; lacks idb/log "ui swipe"
verdict

ios_case ios-hide-keyboard-none
tree "$case_dir/idb/desc-1.json" "$(itext email 200 '"a@b.c"')" \
  '{"type":"Button","role_description":"button","AXLabel":"Delete","frame":{"x":40,"y":300,"width":120,"height":40}}' \
  '{"type":"Button","role_description":"button","AXLabel":"A","frame":{"x":40,"y":360,"width":40,"height":40}}' \
  '{"type":"Button","role_description":"button","AXLabel":"B","frame":{"x":90,"y":360,"width":40,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "hideKeyboard" }'
run_ios "$case_dir/flow.json"
begin "hideKeyboard on iOS: an app's own Delete and letter buttons are not a keyboard"
status_is 0
has out.txt "no keyboard was up"
lacks idb/log "ui swipe"; lacks idb/log "ui key"
verdict

# ── a tap asks what is really under its point (idb describe-point) ───────────
# ibutton <id> - a button 200 wide and 100 high at 100,300: its centre is 200,350.
ibutton(){ printf '{"type":"Button","role_description":"button","AXUniqueId":"%s","AXLabel":"Go","frame":{"x":100,"y":300,"width":200,"height":100}}' "$1"; }
# ipoint <id or empty> <x> <y> <w> <h> [type] [traits] [label] - what
# describe-point answers; type Other, no traits and an empty label unless given.
ipoint(){ printf '{"type":"%s","AXUniqueId":%s,"AXLabel":"%s","frame":{"x":%s,"y":%s,"width":%s,"height":%s}%s}' \
  "${6:-Other}" "$([ -n "$1" ] && printf '"%s"' "$1" || printf 'null')" "${8:-}" "$2" "$3" "$4" "$5" "${7:+,\"traits\":$7}" > "$case_dir/idb/point.json"; }
taps_are(){ local got; got="$(grep -c '^ui tap ' "$case_dir/idb/log" 2>/dev/null)"
  [ "$got" = "$1" ] || no "$got taps, wanted $1"; }

ios_case ios-tap-self
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"
ipoint go 100 300 200 100
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: the point answers the target itself, and the tap goes"
status_is 0; taps_are 1; lacks out.txt "covered"
verdict

ios_case ios-tap-covered
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"
ipoint tab-progress 0 330 402 60
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: an element drawn over the target fails the step by name, nothing tapped"
status_is 1; taps_are 0; has out.txt "'go' at 200,350 is covered by tab-progress"
verdict

ios_case ios-tap-part
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"
ipoint "" 150 330 100 40
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: an element with no id inside the target's frame is a part of it, and the tap goes"
status_is 0; taps_are 1; lacks out.txt "covered"
verdict

ios_case ios-tap-other-id-inside
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"
ipoint date-day 180 320 40 64
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: an element with an id of its own inside the target's frame is another control, not a part"
status_is 1; taps_are 0; has out.txt "'go' at 200,350 is covered by date-day"
verdict

ios_case ios-tap-unknown
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: no answer from describe-point taps as before, with a warning"
status_is 0; taps_are 1; has out.txt "could not read what is under 'go' at 200,350"
verdict

# ── a plain view with an id that holds the target is its container (#189) ────
# As an iOS 26.5 simulator answers it: a card that carries a testID is a
# GenericElement with no traits but None, and describe-point answers it for
# every point inside, its own buttons included. The frames come in fractions of
# a point; find_el hands the target's corners over cut to whole points.
# iel <id> <type> <label> <x> <y> <w> <h> - an element of a describe-all answer.
iel(){ printf '{"type":"%s","AXUniqueId":"%s","AXLabel":"%s","traits":["None"],"frame":{"x":%s,"y":%s,"width":%s,"height":%s}}' \
  "$2" "$1" "$3" "$4" "$5" "$6" "$7"; }
ISCREEN="$(iel "" Application App 0 0 402 874)"
ICARD="$(iel card GenericElement "" 12 621.0000076 378 249)"
ISHARE="$(iel card-share Button Share 316 634.0000076 28 28)"
IDISC="$(iel card-disclosure Button "Show more" 348.33 633.5 30 30)"

ios_case ios-tap-container
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621.0000076 378 249 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: the point answers a plain view with an id that holds the target - its container, and the tap goes"
status_is 0; taps_are 1; has idb/log "ui tap --udid FAKE-UDID 363 648"
has out.txt "'card-disclosure' at 363,648: the point answers card, a plain view that holds it - not covered"
lacks out.txt "is covered"; lacks out.txt "Show more"; ireads_are 2
verdict

ios_case ios-taptext-container
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621.0000076 378 249 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Show more" }'
run_ios "$case_dir/flow.json"
begin "tapText on iOS: a plain view with an id that holds the target is its container, as for tapId"
status_is 0; taps_are 1; has idb/log "ui tap --udid FAKE-UDID 363 648"; has out.txt "a plain view that holds it"
verdict

# A card in a scrolling list answers with the trait Scrollable.
ios_case ios-tap-container-scrollable
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621.0000076 378 249 GenericElement '["Scrollable"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-share" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a container with the trait Scrollable is still a plain view"
status_is 0; taps_are 1; has idb/log "ui tap --udid FAKE-UDID 330 648"
verdict

ios_case ios-tap-holding-control
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621.0000076 378 249 Button '["Button"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a button that holds the target's frame is a control of its own - covered"
status_is 1; taps_are 0; has out.txt "'card-disclosure' at 363,648 is covered by card - not tapped"
verdict

ios_case ios-tap-holding-trait
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621.0000076 378 249 GenericElement '["None","Link"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a plain type with a trait other than Scrollable is not a plain view - covered"
status_is 1; taps_are 0; has out.txt "is covered by card - not tapped"
verdict

# A touchable with no role, as the simulator lists a sticky strip's tab: a
# GenericElement, Scrollable, labelled with the text inside it.
ios_case ios-tap-holding-labelled
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint strip-tab 340 620 73.67 76.67 GenericElement '["Scrollable"]' Weight
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a plain type with a label of its own is a touchable, not a container - covered"
status_is 1; taps_are 0; has out.txt "'card-disclosure' at 363,648 is covered by strip-tab - not tapped"; lacks out.txt "Weight"
verdict

ios_case ios-tap-holding-other-type
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621.0000076 378 249 Other '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a type other than GenericElement is not read as a plain view - covered"
status_is 1; taps_are 0; has out.txt "is covered by card - not tapped"
verdict

ios_case ios-tap-holding-no-traits
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621.0000076 378 249 GenericElement '[]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: no traits at all is not read as none - covered"
status_is 1; taps_are 0; has out.txt "is covered by card - not tapped"
verdict

ios_case ios-tap-holding-traits-missing
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621.0000076 378 249 GenericElement
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: an answer with no traits key is not read as a plain view - covered"
status_is 1; taps_are 0; has out.txt "is covered by card - not tapped"
verdict

# A view that carries a value of its own (a reading, a slider's position) is
# not a plain container either.
ios_case ios-tap-holding-value
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
printf '%s' '{"type":"GenericElement","AXUniqueId":"card","AXLabel":"","AXValue":"72 kg","frame":{"x":12,"y":621.0000076,"width":378,"height":249},"traits":["None"]}' > "$case_dir/idb/point.json"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a plain type with a value of its own is not a container - covered"
status_is 1; taps_are 0; has out.txt "is covered by card - not tapped"; lacks out.txt "72 kg"
verdict

ios_case ios-tap-holding-traits-odd
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621.0000076 378 249 GenericElement '"None"'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: traits that are not a list are not read as none - covered"
status_is 1; taps_are 0; has out.txt "is covered by card - not tapped"; lacks out.txt "could not read"
verdict

# Since #208 the part of the target inside the view and the window is what
# counts: a point on it passes, and says so (a limit, see #208); a point off it,
# or another control at it, stays covered.
ios_case ios-tap-part-held
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 640 378 230 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a plain view that holds part of the target, the point on that part - the tap goes, and says so"
status_is 0; taps_are 1; has out.txt "the point answers card, a plain view, on the visible part of the target"
verdict

ios_case ios-tap-part-held-off
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 650 378 220 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a plain view that holds part of the target, the point off that part - covered"
status_is 1; taps_are 0; has out.txt "is covered by card - not tapped"
verdict

# Rows carry one static id each. The second row's button is the target; the
# point answers the first row, which does not hold it.
ios_case ios-tap-container-row
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(iel row GenericElement "" 0 100 402 60)" "$(iel row-go Button Go 340 110 40 40)" \
  "$(iel row GenericElement "" 0 200 402 60)" "$(iel row-go Button Go 340 210 40 40)"
ipoint row 0 200 402 60 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "row-go", "index": 1 }'
run_ios "$case_dir/flow.json"
begin "tapId index on iOS: the row that holds the indexed target is its container"
status_is 0; taps_are 1; has idb/log "ui tap --udid FAKE-UDID 360 230"
verdict

ios_case ios-tap-container-other-row
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(iel row GenericElement "" 0 100 402 60)" "$(iel row-go Button Go 340 110 40 40)" \
  "$(iel row GenericElement "" 0 200 402 60)" "$(iel row-go Button Go 340 210 40 40)"
ipoint row 0 100 402 60 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "row-go", "index": 1 }'
run_ios "$case_dir/flow.json"
begin "tapId index on iOS: a row with the same id that does not hold the indexed target covers it"
status_is 1; taps_are 0; has out.txt "is covered by row - not tapped"
verdict

# The known limit, pinned so that it is not changed by accident: an overlay that
# is a plain view with an id over the whole target reads as its container. The
# log line is what is left to find it by.
ios_case ios-tap-holding-plain-overlay
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC" "$(iel sheet GenericElement "" 0 0 402 874)"
ipoint sheet 0 0 402 874 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS (known limit): a plain view with an id over the whole target passes as its container, and says so"
status_is 0; taps_are 1; has out.txt "the point answers sheet, a plain view that holds it - not covered"
verdict

# ── a labelled view with an id that holds the target, and a target that sticks
# out of its container (#208) ─────────────────────────────────────────────────
# As the app lists them in its test mode: a view with a testID comes as a
# stand-in with the frame of the whole view, the label of its content and its
# role, and describe-point answers it for the buttons inside.
ilabel(){ printf '{"type":"%s","AXUniqueId":%s,"AXLabel":"%s","traits":%s,"frame":{"x":%s,"y":%s,"width":%s,"height":%s}}' \
  "$2" "$([ -n "$1" ] && printf '"%s"' "$1" || printf 'null')" "$3" "$4" "$5" "$6" "$7" "$8"; }
IHCARD="$(ilabel item-card Button "Item 1 of 8" '["Button"]' 33 602 336 257)"
IHGO="$(ilabel item-add Button "Add" '["Button"]' 333 616 36 36)"
idescribes_point(){ local got; got="$(grep -c '^ui describe-point ' "$case_dir/idb/log" 2>/dev/null)"
  [ "$got" = "$1" ] || no "describe-point asked $got times, wanted $1"; }

ios_case ios-tap-holder
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$IHCARD" "$IHGO"
ipoint item-card 33 602 336 257 Button '["Button"]' "Item 1 of 8"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-add" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: the point answers a labelled card with an id that holds the target - the tap goes, and says so without the label"
status_is 0; taps_are 1; has idb/log "ui tap --udid FAKE-UDID 351 634"
has out.txt "'item-add' at 351,634: the point answers item-card, a holder (an id and a label, inset, holds it, no other control on it by frames) - not covered"
lacks out.txt "Item 1 of 8"; lacks out.txt "is covered"; ireads_are 2
verdict

ios_case ios-tap-holder-no-id
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ilabel "" Button "Item 1 of 8" '["Button"]' 33 602 336 257)" "$IHGO"
ipoint "" 33 602 336 257 Button '["Button"]' "Item 1 of 8"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-add" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a labelled card with no id that holds the target still covers it"
status_is 1; taps_are 0; has out.txt "'item-add' at 351,634 is covered by Button (no id) - not tapped"
verdict

ios_case ios-tap-holder-edge-1
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ilabel item-card Button "Items" '["Button"]' 1 602 400 257)" "$IHGO"
ipoint item-card 1 602 400 257 Button '["Button"]' Items
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-add" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a labelled card 1 pt from the window edge is not inset - covered"
status_is 1; taps_are 0; has out.txt "is covered by item-card - not tapped"
verdict

ios_case ios-tap-holder-edge-2
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ilabel item-card Button "Items" '["Button"]' 2 602 398 257)" "$IHGO"
ipoint item-card 2 602 398 257 Button '["Button"]' Items
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-add" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a labelled card 2 pt from both window edges is inset - the tap goes"
status_is 0; taps_are 1; has out.txt "the point answers item-card, a holder (an id and a label"
verdict

ios_case ios-tap-holder-crossed
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$IHCARD" "$IHGO" "$(ilabel sheet-save Button Save '["Button"]' 40 630 320 60)"
ipoint item-card 33 602 336 257 Button '["Button"]' "Item 1 of 8"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-add" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: another control crosses the target's frame - the labelled card stays a cover"
status_is 1; taps_are 0; has out.txt "is covered by item-card - not tapped"
verdict

ios_case ios-tap-sheet-full-width
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ilabel go Button Go '["Button"]' 100 450 200 100)" "$(ilabel "" Slider "Bottom Sheet" '["Adjustable"]' 0 400 402 474)"
ipoint "" 0 400 402 474 Slider '["Adjustable"]' "Bottom Sheet"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a full-width sheet over a screen button stays a cover"
status_is 1; taps_are 0; has out.txt "'go' at 200,500 is covered by Slider (no id) - not tapped"; lacks out.txt "Bottom Sheet"
verdict

ios_case ios-tap-dimming-layer
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ibutton go)" "$(ilabel "" Button Dismiss '["Button"]' 0 0 402 874)"
ipoint "" 0 0 402 874 Button '["Button"]' Dismiss
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a full-window dimming layer stays a cover, the point is asked once"
status_is 1; taps_are 0; has out.txt "is covered by Button (no id) - not tapped"; idescribes_point 1
verdict

ios_case ios-tap-sticky-not-holding
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ibutton go)" "$(ilabel save-sticky Button Save '["Button"]' 20 330 362 60)"
ipoint save-sticky 20 330 362 60 Button '["Button"]' Save
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a sticky labelled button that does not hold the target stays a cover"
status_is 1; taps_are 0; has out.txt "'go' at 200,350 is covered by save-sticky - not tapped"
verdict

# The limits, pinned so that they are not changed by accident.
ios_case ios-tap-holder-popup
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ibutton go)" "$(ilabel toast GenericElement Saved '["None"]' 50 280 300 140)"
ipoint toast 50 280 300 140 GenericElement '["None"]' Saved
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS (known limit): a labelled pop-up with an id over the whole target passes as a holder, and says so"
status_is 0; taps_are 1; has out.txt "the point answers toast, a holder (an id and a label"
verdict

ios_case ios-tap-visible-overlap
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ibutton go)" "$(iel footer-wrap GenericElement "" 0 340 402 100)"
ipoint footer-wrap 0 340 402 100 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS (known limit): a plain view with an id over part of the target passes on the overlap, and says so"
status_is 0; taps_are 1; has out.txt "the point answers footer-wrap, a plain view, on the visible part of the target"
verdict

# A plain container that the target sticks out of.
ios_case ios-tap-visible-past-window
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(iel strip GenericElement "" 0 600 402 80)" "$(ilabel tab-more Button More '["Button"]' 338 620 92 40)"
ipoint strip 0 600 402 80 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "tab-more" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a tab past the window edge, the point on its visible part in a plain container - the tap goes"
status_is 0; taps_are 1; has out.txt "the point answers strip, a plain view, on the visible part of the target"
verdict

ios_case ios-tap-visible-past-container
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(iel screen-body GenericElement "" 0 100 402 680)" "$(ilabel card-open Button Open '["Button"]' 20 514 362 312)"
ipoint screen-body 0 100 402 680 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-open" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a card that runs past its plain container, the point inside both - the tap goes"
status_is 0; taps_are 1; has out.txt "the point answers screen-body, a plain view, on the visible part of the target"
verdict

ios_case ios-tap-visible-other-control
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(iel screen-body GenericElement "" 0 100 402 680)" "$(ilabel card-open Button Open '["Button"]' 20 514 362 312)" \
  "$(ilabel card-open-share Button Share '["Button"]' 150 640 120 60)"
ipoint screen-body 0 100 402 680 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-open" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a control of the card with an id of its own at the point - the plain container stays a cover"
status_is 1; taps_are 0; has out.txt "'card-open' at 201,670 is covered by screen-body - not tapped"
verdict

# A screen tree bigger than a pipe holds (64 KB) and than a Linux environment
# string may be (128 KB): the rules get it whole, and the answers of #189 stand.
# ibig <file> <n> <element>... - a describe-all answer with n filler texts after them.
ibig(){ local f="$1" n="$2" e i=0; shift 2
  { printf '['; for e in "$@"; do printf '%s,' "$e"; done
    while [ "$i" -lt "$n" ]; do [ "$i" -eq 0 ] || printf ','
      printf '{"type":"StaticText","AXUniqueId":null,"AXLabel":"line %05d of a long list on this screen, filler","traits":["StaticText"],"frame":{"x":0,"y":0,"width":10,"height":10}}' "$i"
      i=$((i + 1)); done; printf ']\n'; } > "$f"; }

ios_case ios-tap-container-big-tree
ibig "$case_dir/idb/desc-1.json" 600 "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621 378 249 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a tree over 64 KB - the plain view that holds the target still passes as its container"
[ "$(wc -c < "$case_dir/idb/desc-1.json")" -gt 65536 ] || no "the tree is not over 64 KB"
status_is 0; taps_are 1; has out.txt "a plain view that holds it - not covered"; lacks out.txt "could not read"
verdict

ios_case ios-tap-covered-big-tree
ibig "$case_dir/idb/desc-1.json" 600 "$ISCREEN" "$(ibutton go)"
ipoint other 0 0 0 0 Button '["Button"]' Other
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a tree over 64 KB - another control at the point still covers the target"
status_is 1; taps_are 0; has out.txt "is covered by other - not tapped"
verdict

ios_case ios-tap-container-huge-tree
ibig "$case_dir/idb/desc-1.json" 1200 "$ISCREEN" "$ICARD" "$ISHARE" "$IDISC"
ipoint card 12 621 378 249 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-disclosure" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a tree over 128 KB - the plain view that holds the target still passes as its container"
[ "$(wc -c < "$case_dir/idb/desc-1.json")" -gt 131072 ] || no "the tree is not over 128 KB"
status_is 0; taps_are 1; has out.txt "a plain view that holds it - not covered"
verdict

ios_case ios-tap-holder-left-edge
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ilabel item-card Button "Items" '["Button"]' 0 602 380 257)" "$IHGO"
ipoint item-card 0 602 380 257 Button '["Button"]' Items
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-add" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a labelled card flush with the left window edge only - covered"
status_is 1; taps_are 0; has out.txt "is covered by item-card - not tapped"
verdict

ios_case ios-tap-holder-right-edge
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(ilabel item-card Button "Items" '["Button"]' 22 602 380 257)" "$IHGO"
ipoint item-card 22 602 380 257 Button '["Button"]' Items
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-add" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a labelled card flush with the right window edge only - covered"
status_is 1; taps_are 0; has out.txt "is covered by item-card - not tapped"
verdict

ios_case ios-tap-holder-neighbour-flush
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$IHCARD" "$(ilabel item-add Button "Add" '["Button"]' 333.67 616 36 36)" "$(ilabel item-less Button "Less" '["Button"]' 297.67 616 36 36)"
ipoint item-card 33 602 336 257 Button '["Button"]' "Item 1 of 8"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-add" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a neighbour flush with the target in fractions of a point does not cross it - the holder passes"
status_is 0; taps_are 1; has out.txt "the point answers item-card, a holder"
verdict

ios_case ios-tap-holder-own-id-at-point
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$IHCARD" "$(ilabel item-row Button "Row" '["Button"]' 60 640 280 60)" "$(ilabel item-row-x Button "Remove" '["Button"]' 180 650 40 40)"
ipoint item-card 33 602 336 257 Button '["Button"]' "Item 1 of 8"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-row" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a control with an id of its own inside the target at the point - the holder stays a cover"
status_is 1; taps_are 0; has out.txt "is covered by item-card - not tapped"
verdict

ios_case ios-tap-holder-outer-control
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$IHCARD" "$IHGO" "$(ilabel item-list Button "List" '["Button"]' 20 590 362 280)"
ipoint item-card 33 602 336 257 Button '["Button"]' "Item 1 of 8"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "item-add" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a control that holds the target as well is not a control over it - the holder passes"
status_is 0; taps_are 1; has out.txt "the point answers item-card, a holder"
verdict

ios_case ios-tap-visible-other-not-inside
tree "$case_dir/idb/desc-1.json" "$ISCREEN" "$(iel screen-body GenericElement "" 0 100 402 680)" "$(ilabel card-open Button Open '["Button"]' 20 514 362 312)" \
  "$(ilabel tab-home Button Home '["Button"]' 100 660 300 300)"
ipoint screen-body 0 100 402 680 GenericElement '["None"]'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "card-open" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: another control at the point, not inside the target - the plain container stays a cover"
status_is 1; taps_are 0; has out.txt "is covered by screen-body - not tapped"
verdict

# ── a miss by id says what it saw (#64) ──────────────────────────────────────
# idnode <id> <x1> <y1> <x2> <y2> - an Android node with these corners. A
# keyboard collapses the nodes under it: bottom above top.
idnode(){ printf '<node index="0" text="" resource-id="com.example:id/%s" class="android.widget.EditText" package="com.example" content-desc="" clickable="true" enabled="true" focusable="true" focused="false" scrollable="false" password="false" selected="false" bounds="[%d,%d][%d,%d]" />' "$1" "$2" "$3" "$4" "$5"; }
IDROOT='<node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.example" content-desc="" bounds="[0,0][1080,2400]" />'

dev_case id-miss-zero
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$(idnode password-input 116 974 564 954)"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "password-input" }'
run_flow "$case_dir/flow.json"
begin "tapId: an id on a node with no area says so, with the frame, nothing tapped"
status_is 1; fake_used; lacks adb/log "input tap"
has out.txt "no element with id 'password-input' on the screen - it is in the tree at zero size [116,974][564,954] (pixels), which is what a keyboard over it looks like"
verdict

dev_case id-miss-off
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$(idnode footer 0 2500 1080 2600)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "footer" }'
run_flow "$case_dir/flow.json"
begin "assertId: an id on a node outside the screen says so, with the frame"
status_is 1; has out.txt "assert FAILED: no element with id 'footer' on the screen - it is in the tree outside the screen at [0,2500][1080,2600] (pixels)"
verdict

dev_case id-miss-none
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$(idnode email 100 500 900 600)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "password-input" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: an id nowhere in the tree keeps the old words, with nothing added"
status_is 1; has out.txt "no element with id 'password-input'"; lacks out.txt "in the tree at"
verdict

dev_case id-miss-zero-clear
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$(idnode password-input 116 974 564 954)"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "password-input" }'
run_flow "$case_dir/flow.json"
begin "clearTextId: the same words for a node with no area"
status_is 1; has out.txt "it is in the tree at zero size [116,974][564,954] (pixels)"
verdict

dev_case id-miss-zero-box
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$(idnode password-input 116 974 564 954)" "$(idnode email 100 500 900 600)"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "password-input", "box": { "minHeight": 10 } }'
run_flow "$case_dir/flow.json"
begin "assertBoxId: the same words for a node with no area"
status_is 1; has out.txt "assert FAILED: no element with id 'password-input' on the screen - it is in the tree at zero size [116,974][564,954] (pixels)"
verdict

dev_case id-miss-zero-box-other
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$(idnode password-input 116 974 564 954)" "$(idnode email 100 500 900 600)"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "email", "box": { "above": "password-input" } }'
run_flow "$case_dir/flow.json"
begin "assertBoxId: an id compared with, on a node with no area, says so"
status_is 1; has out.txt "assert FAILED: no element with id 'password-input' on the screen to compare id 'email' with - it is in the tree at zero size [116,974][564,954] (pixels), which is what a keyboard over it looks like"
verdict

ios_case ios-id-miss-zero
tree "$case_dir/idb/desc-1.json" '{"type":"Application","role_description":"application","AXLabel":"App","frame":{"x":0,"y":0,"width":402,"height":874}}' \
  '{"type":"Button","role_description":"button","AXUniqueId":"go","AXLabel":"Go","frame":{"x":100,"y":300,"width":0,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: a node with no area is named in points, with no keyboard promised"
status_is 1; has out.txt "no element with id 'go' on the screen - it is in the tree at zero size [100,300][100,340] (points)"
lacks out.txt "keyboard over it"; taps_are 0
verdict

ios_case ios-taptext-other-id-inside
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"
ipoint date-day 180 320 40 64
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Go" }'
run_ios "$case_dir/flow.json"
begin "tapText on iOS: an element with an id of its own inside the target's frame is another control, as for tapId"
status_is 1; taps_are 0; has out.txt "'Go' at 200,350 is covered by date-day"
verdict

ios_case ios-tap-part-overhang
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"
ipoint "" 99 330 120 40
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "tapId on iOS: an id-less part whose frame sticks out of the target by a point is still a part - its centre is inside"
status_is 0; taps_are 1; lacks out.txt "covered"
verdict

ios_case ios-optional-covered
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"
ipoint tab-progress 0 330 402 60
flow_file "$case_dir/flow.json" '{ "do": "optionalTapText", "value": "Go" }'
run_ios "$case_dir/flow.json"
begin "optionalTapText on iOS: a covered target is left alone with a warning, and the flow goes on"
status_is 0; taps_are 0; has out.txt "optional 'Go' is covered by tab-progress - not tapped"
verdict

ios_case ios-optional-unknown
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"
flow_file "$case_dir/flow.json" '{ "do": "optionalTapText", "value": "Go" }'
run_ios "$case_dir/flow.json"
begin "optionalTapText on iOS: no answer from describe-point taps as before, with a warning"
status_is 0; taps_are 1; has out.txt "could not read what is under optional 'Go' at 200,350"
verdict

# A "Skip" (a dismiss label) of 80x40 at 286,813 - centre 326,833 - under a tab button.
iskip(){ printf '{"type":"Button","role_description":"button","AXUniqueId":"card-skip","AXLabel":"Skip","frame":{"x":286,"y":813,"width":80,"height":40}}'; }

ios_case ios-dismiss-covered
tree "$case_dir/idb/desc-1.json" "$(iskip)"
ipoint tab-progress 321 785 81 55
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json"
begin "dismiss on iOS: a dismiss label under a tab button is not a pop-up - left alone, with a warning"
status_is 0; taps_are 0; has out.txt "dismiss: 'Skip' is covered by tab-progress - not a pop-up, left alone"
verdict

# #230 on iOS: the label inside a longer text is no button; the whole label is.
IWIN='{"type":"Application","role_description":"application","AXLabel":"App","frame":{"x":0,"y":0,"width":402,"height":874}}'
iword(){ printf '{"type":"StaticText","role_description":"text","AXUniqueId":"","AXLabel":"%s","frame":{"x":42,"y":%s,"width":300,"height":60}}' "$1" "$2"; }
ios_case ios-dismiss-word-in-text
tree "$case_dir/idb/desc-1.json" "$IWIN" "$(iword 'We will remind you later about the rest' 600)"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json"
begin "dismiss on iOS: a label inside a longer text is not an interstitial - nothing is tapped"
status_is 0; taps_are 0; lacks out.txt "dismissed"
verdict

ios_case ios-dismiss-whole-label
tree "$case_dir/idb/desc-1.json" "$IWIN" "$(iword 'We will remind you later about the rest' 600)" "$(iword LATER 800)"
tree "$case_dir/idb/desc-2.json" "$IWIN" "$(iword 'We will remind you later about the rest' 600)"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json"
begin "dismiss on iOS: an element that is the whole label, in another case, is tapped"
status_is 0; taps_are 1; has out.txt "dismissed 'Later'"
verdict

# An id is no label (#230): a button with the id "skip" and no text is left alone.
ios_case ios-dismiss-id-is-no-label
tree "$case_dir/idb/desc-1.json" "$IWIN" '{"type":"Button","role_description":"button","AXUniqueId":"skip","AXLabel":"Do not log","frame":{"x":100,"y":300,"width":200,"height":100}}'
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json"
begin "dismiss on iOS: an element with the label only in its id is not tapped"
status_is 0; taps_are 0; lacks out.txt "dismissed"
verdict

# The app's pop-up whose id dismissIds lists is found by that id, though its
# label ("Skip tour") is longer than the dismiss label.
ios_case ios-dismiss-listed-id-long-label
printf '{ "dismissIds": ["tour-skip"] }\n' > "$case_dir/cfg.json"
tree "$case_dir/idb/desc-1.json" "$IWIN" '{"type":"Button","role_description":"button","AXUniqueId":"tour-skip","AXLabel":"Skip tour","frame":{"x":100,"y":300,"width":200,"height":100}}'
tree "$case_dir/idb/desc-2.json" "$IWIN"
ipoint tour-skip 100 300 200 100 Button
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "dismiss on iOS: a button whose id dismissIds lists is tapped by that id, with a longer label"
status_is 0; taps_are 1; has out.txt "dismissed 'tour-skip'"
verdict

# The app's own button has the word in its id, the listed pop-up does not: the
# pop-up is still found (an id earns no points in the label ranking).
ios_case ios-dismiss-own-button-id-word
printf '{ "dismissIds": ["tour-close"] }\n' > "$case_dir/cfg.json"
tree "$case_dir/idb/desc-1.json" "$IWIN" '{"type":"Button","role_description":"button","AXUniqueId":"card-skip","AXLabel":"Skip","frame":{"x":100,"y":300,"width":200,"height":100}}' '{"type":"Button","role_description":"button","AXUniqueId":"tour-close","AXLabel":"Skip","frame":{"x":100,"y":600,"width":200,"height":100}}'
tree "$case_dir/idb/desc-2.json" "$IWIN"
ipoint card-skip 100 300 200 100 Button
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "dismiss on iOS: with the app's own button named by the word in its id, the listed pop-up is tapped"
status_is 0; has out.txt "the app's own button card-skip"; has out.txt "dismissed 'Skip'"
verdict

ios_case ios-dismiss-label-closing-mark
tree "$case_dir/idb/desc-1.json" "$IWIN" "$(iword 'We will remind you later about the rest' 600)" "$(iword 'Maybe we should do it later.' 700)" "$(iword 'Got it!' 800)"
tree "$case_dir/idb/desc-2.json" "$IWIN" "$(iword 'We will remind you later about the rest' 600)" "$(iword 'Maybe we should do it later.' 700)"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json"
begin "dismiss on iOS: an element \"Got it!\" is tapped; longer texts with the word, one ending in a full stop, are not"
status_is 0; taps_are 1; has out.txt "dismissed 'Got it'"
verdict

ios_case ios-dismiss-mark-own-button-and-popup
printf '{ "dismissIds": ["zzz"] }\n' > "$case_dir/cfg.json"
tree "$case_dir/idb/desc-1.json" "$IWIN" '{"type":"Button","role_description":"button","AXUniqueId":"card-ok","AXLabel":"Got it","frame":{"x":286,"y":500,"width":80,"height":40}}' '{"type":"Button","role_description":"button","AXLabel":"Got it!","frame":{"x":100,"y":300,"width":200,"height":100}}'
tree "$case_dir/idb/desc-2.json" "$IWIN" '{"type":"Button","role_description":"button","AXUniqueId":"card-ok","AXLabel":"Got it","frame":{"x":286,"y":500,"width":80,"height":40}}'
ipoint "" 0 0 10 10 Button '' "Got it"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "dismiss on iOS: the app's own button \"Got it\" is left alone, the pop-up \"Got it!\" is tapped"
status_is 0; taps_are 1; has idb/log "ui tap --udid FAKE-UDID 200 350"
verdict

ios_case ios-dismiss-unknown
tree "$case_dir/idb/desc-1.json" "$(iskip)"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json"
begin "dismiss on iOS: no answer from describe-point taps as before, with a warning"
status_is 0; has out.txt "dismiss: could not read what is under 'Skip' at 326,833"
verdict

# ── whose button a dismiss label is, and the keyboard (#227) ────────────────
# The screen of the issue: a card's own footer button "Skip" - a clickable view
# with the app's id and the label in a text inside it - that dismiss took for a
# pop-up. The app names its pop-ups in "dismissIds"; another app's dialog and a
# button without an id are tapped as before.
# dnode <package> <resource-id> <text> <clickable> <x1,y1,x2,y2> - one node.
dnode(){ printf '<node index="0" text="%s" resource-id="%s" class="android.view.View" package="%s" content-desc="" checkable="false" checked="false" clickable="%s" enabled="true" focusable="%s" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[%s][%s]" />' \
  "$3" "$2" "$1" "$4" "$4" "$(printf '%s' "$5" | cut -d, -f1-2)" "$(printf '%s' "$5" | cut -d, -f3-4)"; }
D_ROOT="$(dnode com.example "" "" false 0,0,1080,2400)"
# The card's footer: the button carries the id, the text inside it the label.
D_CARD="$(dnode com.example onboarding-card-next "" true 700,1100,1000,1200)$(dnode com.example "" Skip false 760,1120,940,1180)"
# A tour of the app: its own pop-up, with an id the config lists.
D_TOUR="$(dnode com.example guide-me-skip-button "" true 100,1500,400,1600)$(dnode com.example "" Skip false 160,1520,340,1580)"
# The password manager's sheet: another app's button, with an id of its own.
D_SYS="$(dnode com.google.android.gms com.google.android.gms:id/autofill_save_no "Not now" true 100,1700,500,1800)"
# A pop-up of the app without an id.
D_BARE="$(dnode com.example "" "" true 100,1500,400,1600)$(dnode com.example "" Skip false 160,1520,340,1580)"
dcfg(){ printf '{ "dismissIds": %s, "variants": { "app": { "platform": "android", "package": "com.example" } } }\n' "$1" > "$case_dir/cfg.json"; }
run_dismiss(){ run_flow "$case_dir/flow.json" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json" "$@"; }
dtaps_are(){ local got; got="$(grep '^shell input tap' "$case_dir/adb/log" 2>/dev/null | sed 's/^shell input tap //' | tr '\n' '|')"
  [ "$got" = "$1" ] || no "taps were '$got', wanted '$1'"; }

dev_case dismiss-app-button
dcfg '["guide-me-skip-button"]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_CARD"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: the app's own button with an id not in dismissIds is left alone, with a warning"
status_is 0; fake_used; dtaps_are ""
has out.txt "dismiss: 'Skip' is the app's own button onboarding-card-next at 850,1150, not one of \"dismissIds\" - not a pop-up, left alone"
verdict

dev_case dismiss-app-popup-listed
dcfg '["guide-me-skip-button"]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_TOUR"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: the app's pop-up whose id dismissIds lists is tapped"
status_is 0; dtaps_are "250 1550|"; has out.txt "dismissed 'Skip'"
verdict

# The card's button and a listed pop-up on one screen: the pop-up is tapped, the
# card's button is not, though it is the first match of the label and wins it.
dev_case dismiss-app-button-and-popup
dcfg '["guide-me-skip-button"]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_CARD" "$D_TOUR"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT" "$D_CARD"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: with the card's button and a listed pop-up on the screen, only the pop-up is tapped"
status_is 0; dtaps_are "250 1550|"; has out.txt "the app's own button onboarding-card-next at 850,1150"
verdict

dev_case dismiss-other-app
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_SYS"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: another app's dialog is tapped, whatever its id"
status_is 0; dtaps_are "300 1750|"; has out.txt "dismissed 'Not Now'"
verdict

dev_case dismiss-app-no-id
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_BARE"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: the app's button without an id is tapped as before"
status_is 0; dtaps_are "250 1550|"
verdict

dev_case dismiss-no-key
printf '{ "variants": { "app": { "platform": "android", "package": "com.example" } } }\n' > "$case_dir/cfg.json"
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_CARD"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a config without dismissIds taps by the label, as before"
status_is 0; dtaps_are "850 1150|"; lacks out.txt "left alone"
verdict

# A native dialog the app opens (Alert.alert): its buttons carry the framework's
# ids, android:id/button1-3, in the app's package - no id of the app's. iOS
# gives the same dialog's buttons no identifier; both are tapped as before.
dev_case dismiss-native-dialog
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$(dnode com.example android:id/button2 "Not now" true 100,1700,500,1800)"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a native dialog of the app (android:id/ buttons) is tapped as before"
status_is 0; dtaps_are "300 1750|"; lacks out.txt "left alone"
verdict

# The whole label (#230): a card's subtitle with the word "later" in it is no
# button. dismiss found it as "Later" and tapped its centre six times.
D_LONG="$(dnode com.example "" "We will remind you later about the rest of the steps" false 42,1110,1038,1269)"
dev_case dismiss-word-in-text
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_LONG"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a label inside a longer text is not an interstitial - nothing is tapped"
status_is 0; fake_used; dtaps_are ""; lacks out.txt "dismissed"
verdict

dev_case dismiss-whole-label
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_LONG" "$(dnode com.example "" Later true 100,1700,500,1800)"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT" "$D_LONG"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a button that is the whole label is tapped, the longer text beside it is not"
status_is 0; dtaps_are "300 1750|"; has out.txt "dismissed 'Later'"
verdict

dev_case dismiss-whole-label-other-case
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$(dnode com.example "" LATER true 100,1700,500,1800)"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a button with the label in another case is tapped, as before"
status_is 0; dtaps_are "300 1750|"; has out.txt "dismissed 'Later'"
verdict

# An id is no label (#230): another app's button with the id "skip_button" and
# no text is not tapped.
dev_case dismiss-id-is-no-label
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$(dnode com.google.android.gms skip_button "" true 100,1700,500,1800)"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a button that has the label only in its id is not tapped"
status_is 0; fake_used; dtaps_are ""; lacks out.txt "dismissed"
verdict

# A listed id is found by the id, though the label is longer ("Skip tour").
dev_case dismiss-listed-id-long-label
dcfg '["tour-skip"]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$(dnode com.example tour-skip "" true 100,1500,400,1600 | sed 's/content-desc=""/content-desc="Skip tour"/')"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a button whose id dismissIds lists is tapped by that id, with a longer label"
status_is 0; dtaps_are "250 1550|"; has out.txt "dismissed 'tour-skip'"
verdict

# A field with the label typed in it does not win over the button.
dev_case dismiss-field-with-label
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$(node EditText query Later)" "$(dnode com.example "" Later true 100,1700,500,1800)"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: the button wins over a field that holds the label"
status_is 0; dtaps_are "300 1750|"
verdict

# A closing "!" is no part of the label: a button "Got it!" is "Got it" (#230).
dev_case dismiss-label-closing-mark
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_LONG" "$(dnode com.example "" "Got it!" true 100,1700,500,1800)"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT" "$D_LONG"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a button \"Got it!\" is tapped; a longer text with the word is not"
status_is 0; dtaps_are "300 1750|"; has out.txt "dismissed 'Got it'"
verdict

dev_case dismiss-label-in-phrase-with-mark
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$(dnode com.example "" "Maybe we should do it later." false 42,900,1038,1000)"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: the word with a full stop at the end of a longer phrase is not a label"
status_is 0; dtaps_are ""; lacks out.txt "dismissed"
verdict

D_CARD_OK="$(dnode com.example card-ok "" true 700,1100,1000,1200)$(dnode com.example "" "Got it" false 760,1120,940,1180)"
# The app's own "Got it" and a pop-up "Got it!" with no id (#230): the pop-up is
# tapped on Android and on iOS alike.
dev_case dismiss-mark-own-button-and-popup
dcfg '["zzz"]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_CARD_OK" "$(dnode com.example "" "" true 100,1500,400,1600)$(dnode com.example "" "Got it!" false 160,1520,340,1580)"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT" "$D_CARD_OK"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: the app's own button \"Got it\" is left alone, the pop-up \"Got it!\" is tapped"
status_is 0; dtaps_are "250 1550|"
verdict

# A text "Got it!" with no clickable node around it: whose button it is is told
# by the same rule, so the step does not say it could not tell.
dev_case dismiss-mark-text-owner
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$(dnode com.example "" "Got it!" false 100,1700,500,1800)"
screen "$case_dir/adb/dump-2.xml" "$D_ROOT"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a text \"Got it!\" is tapped without the warning that it could not tell whose button it is"
status_is 0; dtaps_are "300 1750|"; lacks out.txt "could not tell whose button"
verdict

dev_case dismiss-key-no-variant
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_CARD"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_flow "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "dismiss: dismissIds with no variant for the run stops the step and says why"
status_is 1; dtaps_are ""; has out.txt "this run does not know which app it is about"
verdict

dev_case dismiss-key-not-a-list
dcfg '"guide-me-skip-button"'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_CARD"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: dismissIds that is not a list of ids stops the step"
status_is 1; dtaps_are ""; has out.txt "\"dismissIds\" in"
verdict

# The keyboard of the issue: the label is found in the app's tree, the keyboard
# is not in it, and a tap at the label goes into the keyboard.
dev_case dismiss-keyboard-up
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_SYS"
: > "$case_dir/adb/keyboard"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: while a keyboard is up nothing is tapped, with a warning"
status_is 0; dtaps_are ""; has out.txt "dismiss: a keyboard is up - 'Not Now' at 300,1750 not tapped"
verdict

dev_case dismiss-keyboard-no-answer
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_SYS"
printf 'none\n' > "$case_dir/adb/kb-reads"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "dismiss: a device that says nothing about its keyboard stops the step, nothing tapped"
status_is 1; dtaps_are ""; has out.txt "dismiss: the device did not report its input method state"
verdict

dev_case dismiss-keyboard-up-no-key
screen "$case_dir/adb/dump-1.xml" "$D_ROOT" "$D_SYS"
: > "$case_dir/adb/keyboard"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_flow "$case_dir/flow.json"
begin "dismiss: the keyboard holds without dismissIds in the config too"
status_is 0; dtaps_are ""; has out.txt "dismiss: a keyboard is up"
verdict

# iOS: the same rules on the app's tree; the keyboard is in that tree.
ios_case ios-dismiss-app-button
printf '{ "dismissIds": ["guide-me-skip-button"] }\n' > "$case_dir/cfg.json"
tree "$case_dir/idb/desc-1.json" "$(iskip)"
ipoint card-skip 286 813 80 40 Button
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "dismiss on iOS: the app's own button with an id not in dismissIds is left alone"
status_is 0; taps_are 0; has out.txt "dismiss: 'Skip' is the app's own button card-skip at 326,833"
verdict

ios_case ios-dismiss-app-popup-listed
printf '{ "dismissIds": ["card-skip"] }\n' > "$case_dir/cfg.json"
tree "$case_dir/idb/desc-1.json" "$(iskip)"
tree "$case_dir/idb/desc-2.json" '{"type":"Other","AXLabel":"","frame":{"x":0,"y":0,"width":402,"height":874}}'
ipoint card-skip 286 813 80 40 Button
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "dismiss on iOS: the app's pop-up whose id dismissIds lists is tapped"
status_is 0; taps_are 1; has out.txt "dismissed 'Skip'"
verdict

ios_case ios-dismiss-app-no-id
printf '{ "dismissIds": [] }\n' > "$case_dir/cfg.json"
tree "$case_dir/idb/desc-1.json" '{"type":"Button","role_description":"button","AXLabel":"Skip","frame":{"x":286,"y":813,"width":80,"height":40}}'
ipoint "" 286 813 80 40 Button '' Skip
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "dismiss on iOS: the app's button without an identifier is tapped as before"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 326 833"; lacks out.txt "left alone"
verdict

ios_case ios-dismiss-no-key
printf '{ "variants": {} }\n' > "$case_dir/cfg.json"
tree "$case_dir/idb/desc-1.json" "$(iskip)"
ipoint card-skip 286 813 80 40 Button
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "dismiss on iOS: a config without dismissIds taps by the label, as before"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 326 833"; lacks out.txt "left alone"
verdict

# The card's "Skip" comes first in the tree and wins the label; a tour's "Skip",
# listed, is the one tapped, and the card's is left alone on the next read too. describe-point answers a "Skip" with no id at both.
ios_case ios-dismiss-app-button-and-popup
printf '{ "dismissIds": ["tour-skip"] }\n' > "$case_dir/cfg.json"
tree "$case_dir/idb/desc-1.json" '{"type":"Button","role_description":"button","AXUniqueId":"card-skip","AXLabel":"Skip","frame":{"x":286,"y":500,"width":80,"height":40}}' '{"type":"Button","role_description":"button","AXUniqueId":"tour-skip","AXLabel":"Skip","frame":{"x":100,"y":300,"width":200,"height":100}}'
tree "$case_dir/idb/desc-2.json" '{"type":"Button","role_description":"button","AXUniqueId":"card-skip","AXLabel":"Skip","frame":{"x":286,"y":500,"width":80,"height":40}}'
ipoint "" 0 0 10 10 Button '' Skip
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "dismiss on iOS: with the card's button and a listed pop-up, only the pop-up is tapped"
status_is 0; taps_are 1; has out.txt "the app's own button card-skip at 326,520"
has idb/log "ui tap --udid FAKE-UDID 200 350"
verdict

ios_case ios-dismiss-keyboard-up
tree "$case_dir/idb/desc-1.json" "$(iskip)" '{"type":"Keyboard","role_description":"keyboard","AXLabel":"","frame":{"x":0,"y":560,"width":402,"height":314}}'
ipoint card-skip 286 813 80 40 Button
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_ios "$case_dir/flow.json"
begin "dismiss on iOS: while a keyboard is up nothing is tapped"
status_is 0; taps_are 0; has out.txt "dismiss: a keyboard is up - 'Skip' at 326,833 not tapped"
verdict

# ── the resident screen helper (#105) ────────────────────────────────────────
# The helper is tests/fake-sdk/uia2-server, one per case on a free port, and
# the fake adb forwards to it. The cache starts with the pinned pair already
# marked as installed on the fake device, so a case downloads and installs
# nothing unless it means to - the fake APKs could never match the real sha.
SERVER_SHA="$(sed -n 's/^UIA2_SERVER_SHA="\(.*\)"$/\1/p' "$YUKTI")"
TEST_SHA="$(sed -n 's/^UIA2_TEST_SHA="\(.*\)"$/\1/p' "$YUKTI")"
SERVER_APK="$(sed -n 's/^UIA2_VER="\(.*\)"$/appium-uiautomator2-server-\1.apk/p' "$YUKTI")"
CACHE_SUB="$(sed -n 's/^UIA2_VER="\(.*\)"$/yukti\/uia2-\1/p' "$YUKTI")"
CACHE="cache/$CACHE_SUB"
server_pid=""
helper_case(){ dev_case "$1"; mkdir -p "$case_dir/$CACHE" "$case_dir/bin"
  printf '%s %s' "$SERVER_SHA" "$TEST_SHA" > "$case_dir/$CACHE/installed-emulator-5554"
  : > "$case_dir/adb/installed"
  /usr/bin/python3 "$ROOT/tests/fake-sdk/uia2-server" "$case_dir/adb" & server_pid=$!
  local i; for i in $(seq 1 50); do [ -s "$case_dir/adb/server-port" ] && break; sleep 0.1; done; }
# Remove one file of the case. The guard keeps an empty case_dir from turning
# the path into one at the root.
gone(){ rm -f "${case_dir:?}/$1"; }
# Stop what a case left running: the fake server, and a fake `am instrument`
# that waits for the helper to be stopped.
helper_done(){ gone adb/running; [ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null; wait "$server_pid" 2>/dev/null; server_pid=""; }
# helper_screen <file> <element>... - the tree as the helper writes it:
# indented, one element per line, each named by its class.
helper_screen(){ local f="$1" n; shift
  { printf "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>\r\n"
    printf '<hierarchy index="0" class="hierarchy" rotation="0" width="1080" height="2400">\r\n'
    printf '  <android.widget.FrameLayout index="0" package="com.example" class="android.widget.FrameLayout" text="" resource-id="" bounds="[0,0][1080,2400]" displayed="true">\r\n'
    for n in "$@"; do printf '    %s\r\n' "$n"; done
    printf '  </android.widget.FrameLayout>\r\n</hierarchy>'; } > "$f"; }
# hnode <class> <resource-id> <text> - one element as the helper writes it: no
# content-desc when it is empty, attributes of its own the dump does not have.
hnode(){ printf '<android.widget.%s index="0" package="com.example" class="android.widget.%s" text="%s" resource-id="com.example:id/%s" clickable="true" enabled="true" focusable="true" focused="false" password="false" bounds="[0,%d][1080,%d]" displayed="true" />' \
  "$1" "$1" "$3" "$2" "$(node_y "$2")" "$(( $(node_y "$2") + 120 ))"; }
# run_helper <yukti args...> [-- VAR=value...] - like run_flow, with the helper
# allowed and the case's own cache and PATH.
run_helper(){ local a=() e=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do a+=("$1"); shift; done
  [ $# -gt 0 ] && { shift; e=("$@"); }
  env -u ANDROID_SDK_ROOT -u YUKTI_HELPER -u YUKTI_HELPER_KEEP -u ANDROID_SERIAL \
    ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android PATH="$case_dir/bin:$PATH" \
    FAKE_ADB_DIR="$case_dir/adb" YUKTI_RESULTS_DIR="$case_dir/res" TMPDIR="$case_dir/tmp" \
    XDG_CACHE_HOME="$case_dir/cache" ${e[@]+"${e[@]}"} "$YUKTI" "${a[@]}" > "$case_dir/out" 2>&1
  run_status=$?
  sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"; }
count_is(){ local n; n="$(grep -cF -- "$2" "$case_dir/$1" 2>/dev/null)"; [ "${n:-0}" -eq "$3" ] || no "$1 has \"$2\" ${n:-0} times, wanted $3"; }
is_there(){ [ -e "$case_dir/$1" ] || no "$1 is missing"; }
value_is(){ [ "$(cat "$case_dir/$1" 2>/dev/null)" = "$2" ] || no "$1 is '$(cat "$case_dir/$1" 2>/dev/null)', wanted '$2'"; }

# State by id (#103): selected and checked, as the dump carries them.
# sroot <node>... - the nodes inside a full-screen root, so the root is the screen.
sroot(){ printf '<node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.example" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[0,0][1080,2400]">'
  local n; for n in "$@"; do printf '%s' "$n"; done; printf '</node>'; }
# snode <id> <y> <selected> [checkable] [checked] - a control 1080 wide, 100 high.
snode(){ printf '<node index="0" text="%s" resource-id="com.example:id/%s" class="android.view.ViewGroup" package="com.example" content-desc="" checkable="%s" checked="%s" clickable="true" enabled="true" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="%s" bounds="[0,%d][1080,%d]" />' \
  "$1" "$1" "${4:-false}" "${5:-false}" "$3" "$2" "$(( $2 + 100 ))"; }

dev_case state-selected
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode day 300 false)" "$(snode week 500 true)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "week", "selected": true }' '{ "do": "assertId", "value": "day", "selected": false }'
run_flow "$case_dir/flow.json"
begin "assertId selected: Week is selected and Day is not"
status_is 0; fake_used; has out.txt "assert id: 'week' on screen at 540 550, selected"; has out.txt "'day' on screen at 540 350, not selected"
verdict

dev_case state-not-selected
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode day 300 true)" "$(snode week 500 false)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "week", "selected": true }'
run_flow "$case_dir/flow.json"
begin "assertId selected: the same flow is red while Week is not selected"
status_is 1; has out.txt "assert FAILED: 'week' is not selected"
verdict

dev_case state-checked
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode remind 300 false true true)" "$(snode plain 500 false)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "remind", "checked": true }' '{ "do": "assertId", "value": "remind", "checked": false }'
run_flow "$case_dir/flow.json"
begin "assertId checked: a checked switch passes checked true and fails checked false"
status_is 1; has out.txt "'remind' on screen at 540 350, checked"; has out.txt "assert FAILED: 'remind' is checked"
verdict

dev_case state-not-checkable
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode plain 500 false)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "plain", "checked": false }'
run_flow "$case_dir/flow.json"
begin "assertId checked: an element that is not checkable fails by name, never passes checked false"
status_is 1; has out.txt "'plain' has no checked state"
verdict

dev_case state-wait
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode week 500 false)")"
screen "$case_dir/adb/dump-2.xml" "$(sroot "$(snode week 500 true)")"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "week", "selected": true, "timeout": 5 }'
run_flow "$case_dir/flow.json"
begin "waitForId selected: the wait goes on until the element is in the state"
status_is 0; reads_are 2; has out.txt "waitFor id: 'week' on screen at 540 550 after"; has out.txt "s, selected"
verdict

dev_case state-wait-timeout
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode week 500 false)")"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "week", "selected": true, "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForId selected: on the screen in the other state is a failure that says so"
status_is 1; has out.txt "waitFor id FAILED: 'week' is not selected after 1s"
verdict

dev_case state-wait-optional
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode week 500 false)")"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "week", "selected": true, "timeout": 1, "optional": true }'
run_flow "$case_dir/flow.json"
begin "waitForId selected optional: the miss is skipped with its words"
status_is 0; has out.txt "'week' is not selected after 1s - optional, the flow goes on"
verdict

helper_case helper-reads
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }' '{ "do": "tapId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "helper: a live helper answers every read, no dump at all"
status_is 0; fake_used; file_absent adb/dumps
has adb/settings '"waitForIdleTimeout":500'; count_is adb/http-log "/source" 2
lacks adb/log "am instrument"; lacks adb/log "force-stop"
has out.txt "· read helper"; has out.txt "screen reads: 2 by the helper, 0 by uiautomator dump, 0 fallback(s)"
verdict; helper_done

# With no HOME and no XDG_CACHE_HOME (#58) the cache is this user's own
# directory in TMPDIR; one made by somebody else - here a link - is not used.
helper_case helper-no-home
NH_CACHE="tmp/yukti-$(id -u)/${CACHE_SUB#yukti/}"
mkdir -p -m 700 "$case_dir/tmp/yukti-$(id -u)"; mkdir -p "$case_dir/$NH_CACHE"
cp "$case_dir/$CACHE/installed-emulator-5554" "$case_dir/$NH_CACHE/"
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json" -- HOME= XDG_CACHE_HOME=
begin "helper: no HOME - the cache in the user's own directory in TMPDIR is used"
status_is 0; fake_used; has adb/log "am instrument"; has out.txt "screen reads: 1 by the helper, 0 by uiautomator dump"
verdict; helper_done

helper_case helper-no-home-foreign
mkdir -p "$case_dir/elsewhere"; mkdir -p "$case_dir/tmp"; ln -s "$case_dir/elsewhere" "$case_dir/tmp/yukti-$(id -u)"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json" -- HOME= XDG_CACHE_HOME=
begin "helper: no HOME - a cache directory that is not the user's own is not used, the read falls back to the dump"
status_is 0; has out.txt "it has no cache directory"; lacks adb/log "am instrument"
[ -z "$(ls -A "$case_dir/elsewhere")" ] || no "something was written into the linked directory"
verdict; helper_done

helper_case helper-start-fails
: > "$case_dir/adb/start-fails"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }' '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "helper: a start that fails is tried once, then the run dumps"
status_is 0; count_is adb/log "am instrument" 1; count_is adb/log "force-stop" 1; value_is adb/dumps 2
count_is out.txt "screen helper: it did not come up" 1
value_is "$CACHE/start-fail-emulator-5554" 1
verdict; helper_done

helper_case helper-nonxml
: > "$case_dir/adb/running"; echo nonxml > "$case_dir/adb/source-mode"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }' '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "helper: three answers in a row that are not a tree stop it, and the run dumps"
status_is 0; value_is adb/sources 3; count_is adb/log "force-stop" 1; value_is adb/dumps 2
has out.txt "three reads in a row gave no tree"; has out.txt "1 fallback(s)"
verdict; helper_done

helper_case helper-nonxml-once
: > "$case_dir/adb/running"; echo nonxml-once > "$case_dir/adb/source-mode"
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "helper: one answer that is not a tree is read again, not given up on"
status_is 0; value_is adb/sources 2; file_absent adb/dumps; lacks adb/log "force-stop"
verdict; helper_done

helper_case helper-off
gone "$CACHE/installed-emulator-5554"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER=0
begin "helper: YUKTI_HELPER=0 never asks the helper and never touches the cache"
status_is 0; value_is adb/dumps 1; file_absent adb/http-log
[ -z "$(ls -A "$case_dir/$CACHE")" ] || no "the cache was written: $(ls -A "$case_dir/$CACHE")"
lacks adb/log "forward"; lacks adb/log "get-serialno"; lacks adb/log "pidof"
verdict; helper_done

helper_case helper-sha-mismatch
gone adb/installed; gone "$CACHE/installed-emulator-5554"
printf 'not the release' > "$case_dir/adb/download-$SERVER_APK"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }' '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "helper: a download that does not match the pinned sha is thrown away, nothing installed"
status_is 0; has adb/log "curl https://github.com/appium/appium-uiautomator2-server/releases/download/"
lacks adb/log "install -r -g"; lacks adb/log "am instrument"
file_absent "$CACHE/$SERVER_APK"; [ -z "$(ls -A "$case_dir/$CACHE" | grep download)" ] || no "a partial download was left in the cache"
count_is out.txt "did not match the pinned sha256" 1; value_is adb/dumps 2
file_absent "$CACHE/start-fail-emulator-5554"
verdict; helper_done

helper_case helper-no-forward
gone adb/server-port
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }' '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "helper: a flow that gets no forward from adb says so, and counts it as a fallback"
status_is 0; has adb/log "forward tcp:0 tcp:6790"; lacks adb/log "am instrument"; value_is adb/dumps 2
count_is out.txt "screen helper: adb could not forward a port to it" 1
has out.txt "screen reads: 0 by the helper, 2 by uiautomator dump, 1 fallback(s)"
verdict; helper_done

helper_case helper-stale-session
: > "$case_dir/adb/running"; printf 'stale' > "$case_dir/$CACHE/session-emulator-5554"
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER_KEEP=1
begin "helper: a kept session that expired is opened again, and the wait set after it"
status_is 0; file_absent adb/dumps; value_is adb/sessions 1; has adb/settings '"waitForIdleTimeout":500'
has adb/http-log "GET /session/stale/source"; value_is "$CACHE/session-emulator-5554" s1
verdict; helper_done

helper_case helper-forward-lost
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER_KEEP=1
gone adb/forward; : > "$case_dir/adb/log"
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER_KEEP=1
begin "helper: a forward lost with adbd is made again; nothing is installed or started"
status_is 0; file_absent adb/dumps; has adb/log "forward tcp:0 tcp:6790"
lacks adb/log "install"; lacks adb/log "am instrument"; value_is adb/sessions 1
verdict; helper_done

helper_case helper-stop
: > "$case_dir/adb/running"; echo 4321 > "$case_dir/adb/forward"
printf 's9' > "$case_dir/$CACHE/session-emulator-5554"; echo 2 > "$case_dir/$CACHE/start-fail-emulator-5554"
run_helper helper stop
begin "helper: 'yukti helper stop' stops it, removes the forward and forgets the kept state"
status_is 0; has adb/log "force-stop"; has adb/log "forward --remove tcp:4321"
file_absent adb/running; file_absent adb/forward
file_absent "$CACHE/session-emulator-5554"; file_absent "$CACHE/start-fail-emulator-5554"
verdict; helper_done

helper_case helper-start-twice
: > "$case_dir/adb/start-fails"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"; run_helper flow "$case_dir/flow.json"; run_helper flow "$case_dir/flow.json"
begin "helper: after two failed starts in a row the device is not tried again"
status_is 0; count_is adb/log "am instrument" 2; value_is "$CACHE/start-fail-emulator-5554" 2
has out.txt "failed to start twice in a row"
verdict; helper_done

helper_case helper-holds-dump
: > "$case_dir/adb/foreign"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER=0
begin "helper: a dump killed by somebody's helper says so"
status_is 1; has out.txt "is running on the device and takes every dump down"; has out.txt "yukti helper stop"
verdict; helper_done

helper_case helper-no-dump
printf 'garbage' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER=0
begin "helper: with no helper on the device an empty dump keeps its old message"
status_is 1; has out.txt "the screen may still be animating"; lacks out.txt "takes every dump down"
verdict; helper_done

helper_case helper-other-sha
printf 'old old' > "$case_dir/$CACHE/installed-emulator-5554"
printf 'tampered' > "$case_dir/$CACHE/$SERVER_APK"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "helper: another pair on the device means a reinstall, and the cached APK is checked first"
status_is 0; lacks adb/log "install -r -g"; file_absent "$CACHE/$SERVER_APK"
has adb/log "curl "; has out.txt "did not match the pinned sha256"
verdict; helper_done

helper_case helper-tags
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" \
  '<android.widget.FrameLayout index="0" package="com.example" class="android.widget.FrameLayout" text="" resource-id="" bounds="[0,100][1080,2400]">' \
  '<com.facebook.react.views.view.ReactViewGroup index="0" package="com.example" class="com.facebook.react.views.view.ReactViewGroup" text="" resource-id="" bounds="[0,100][1080,2400]">' \
  '<com.example.Outer$Inner index="0" package="com.example" class="com.example.Outer$Inner" text="" resource-id="" bounds="[0,100][1080,2400]">' \
  "$(hnode TextView deep "$MARK")" '</com.example.Outer$Inner>' '</com.facebook.react.views.view.ReactViewGroup>' '</android.widget.FrameLayout>'
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "deep" }' '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_helper flow "$case_dir/flow.json"
begin "helper: every tag but the root becomes <node>, open, closing and empty"
status_is 1; has out.txt "not on screen"; file_full res/flow-fail.xml; has res/flow-fail.xml "$MARK"
lacks res/flow-fail.xml "<android."; lacks res/flow-fail.xml "</android."; lacks res/flow-fail.xml "<com."; lacks res/flow-fail.xml "</com."
has res/flow-fail.xml "<hierarchy"; has res/flow-fail.xml "</hierarchy>"
verdict; helper_done

helper_case helper-ui-kept
: > "$case_dir/adb/running"; printf 's1' > "$case_dir/adb/session"; printf '1' > "$case_dir/adb/sessions"
printf 's1' > "$case_dir/$CACHE/session-emulator-5554"
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
run_helper ui
begin "helper: 'yukti ui' reads through a kept helper whose forward was lost, and leaves it up"
status_is 0; has out "com.example:id/title"; file_absent adb/dumps; has adb/log "forward tcp:0 tcp:6790"
is_there adb/running; lacks adb/log "force-stop"; lacks adb/log "am instrument"
verdict; helper_done

helper_case helper-ui-forward-kept
: > "$case_dir/adb/running"; printf 's1' > "$case_dir/adb/session"; printf '1' > "$case_dir/adb/sessions"
printf 's1' > "$case_dir/$CACHE/session-emulator-5554"; cp "$case_dir/adb/server-port" "$case_dir/adb/forward"
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
run_helper ui
begin "helper: 'yukti ui' reads through a kept helper and its forward, checked once"
status_is 0; has out "com.example:id/title"; file_absent adb/dumps
lacks adb/log "forward tcp:0"; count_is adb/http-log "/status" 1; is_there adb/running
verdict; helper_done

helper_case helper-ui-none
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
run_helper ui
begin "helper: 'yukti ui' with no helper dumps, and starts nothing"
status_is 0; has out "com.example:id/title"; value_is adb/dumps 1
lacks adb/log "am instrument"; lacks adb/log "forward tcp:0"; lacks out.txt "screen helper:"
verdict; helper_done

helper_case helper-own-stop
printf '#!/bin/sh\necho "setsid $*" >> "%s/adb/log"; exit 1\n' "$case_dir" > "$case_dir/bin/setsid"; chmod +x "$case_dir/bin/setsid"
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "helper: a flow starts it without setsid(1) and stops it on the way out"
status_is 0; file_absent adb/dumps; count_is adb/log "am instrument" 1; lacks adb/log "setsid"
has adb/log "force-stop"; file_absent adb/running; file_absent adb/forward
file_absent "$CACHE/start-fail-emulator-5554"
verdict; helper_done

helper_case helper-keep
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER_KEEP=1
begin "helper: YUKTI_HELPER_KEEP=1 leaves it up with its session for the next run"
status_is 0; count_is adb/log "am instrument" 1; lacks adb/log "force-stop"
is_there adb/running; value_is "$CACHE/session-emulator-5554" s1
verdict; run_helper helper stop; helper_done

helper_case helper-slow
: > "$case_dir/adb/running"; echo slow > "$case_dir/adb/source-mode"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER_TIMEOUT=1
begin "helper: a read that times out is a failed try; three of them and the run dumps"
status_is 0; value_is adb/sources 3; value_is adb/dumps 1; has out.txt "three reads in a row gave no tree"
[ "$(sed -n '/source/,$p' "$case_dir/adb/http-log" | grep -c /status)" -eq 0 ] || no "/status was asked after a timeout"
verdict; helper_done

helper_case helper-died
: > "$case_dir/adb/running"; echo die > "$case_dir/adb/source-mode"
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "helper: a helper that died mid-run is started again, once"
status_is 0; file_absent adb/dumps; count_is adb/log "am instrument" 1; value_is adb/sessions 2
verdict; helper_done

# ── searching a list: the helper's gesture and the time limit (#107) ──────────
# A list from y 200 to 2200 on the fake 1080x2400 screen, rows 200 apart with
# their centres at 300, 500 ... 2100. The anchors the search picks there:
#   a screen at a time (80%): the row at 1900, 85% of the way, to 300
#   two fifths (40%):         the row at 1500, 65% of the way, to 700
# hlist / dlist <prefix> [target-label target-centre] - one such list as the
# helper writes it / as a dump does, its rows named "<prefix> 1".."<prefix> 10";
# a target replaces the row whose centre it takes.
# A prefix @n is a window on one long list instead: rows "R n".."R n+9", so two
# windows share the rows a swipe leaves on the screen, as a real list does. The
# screen-long swipe moves it by 8 rows, two fifths by 4 (#117).
lrows(){ local fmt="$1" p="$2" t="${3:-}" ty="${4:-0}" k y lab
  for k in 1 2 3 4 5 6 7 8 9 10; do y=$(( 100 + k * 200 )); lab="$p $k"
    case "$p" in @*) lab="R $(( ${p#@} + k - 1 ))";; esac
    [ "$y" = "$ty" ] && lab="$t"
    printf "$fmt" "$lab" $(( y - 50 )) $(( y + 50 )); done; }
hlist(){ printf '<android.widget.ScrollView index="0" package="com.example" class="android.widget.ScrollView" text="" resource-id="com.example:id/list" scrollable="true" bounds="[0,200][1080,2200]" displayed="true">'
  lrows '<android.widget.TextView index="0" package="com.example" class="android.widget.TextView" text="%s" resource-id="" scrollable="false" bounds="[40,%d][1040,%d]" displayed="true" />' "$@"
  printf '</android.widget.ScrollView>'; }
dlist(){ printf '<node index="0" text="" resource-id="com.example:id/list" class="android.widget.ScrollView" package="com.example" content-desc="" scrollable="true" bounds="[0,200][1080,2200]">'
  lrows '<node index="0" text="%s" resource-id="" class="android.widget.TextView" package="com.example" content-desc="" scrollable="false" bounds="[40,%d][1040,%d]" />' "$@"
  printf '</node>'; }
# The gestures the helper was sent, one JSON line each.
gestures_are(){ local n; n="$(wc -l < "$case_dir/adb/actions" 2>/dev/null || echo 0)"
  [ "${n// /}" -eq "$1" ] || no "the helper was sent ${n// /} gestures, wanted $1"; }
# gesture_line <n> <x1> <y1> <x2> <y2> - the n-th gesture went from one point to
# the other with a slow tail (#224), stopped, and lifted: a 20 ms move to the
# same point. The tail is 2% of the screen height (the fake screen is 2400 px
# high: 48 px), half the line at most, on the line of the swipe, and takes as
# long as the way to it.
gesture_line(){ "$PY3" - "$case_dir/adb/actions" "$@" <<'PY' || no "gesture $1 is not $2,$3 -> $4,$5 with a slow tail and a stop before the lift"
import json, sys
f, n, x1, y1, x2, y2 = sys.argv[1], int(sys.argv[2]), *map(int, sys.argv[3:7])
g = json.loads(open(f).read().splitlines()[n - 1])["actions"][0]
a = g["actions"]
assert g["parameters"]["pointerType"] == "touch"
assert [s["type"] for s in a] == ["pointerMove", "pointerDown", "pointerMove", "pointerMove", "pause", "pointerMove", "pointerUp"]
assert (a[0]["x"], a[0]["y"], a[0]["duration"]) == (x1, y1, 0)
dx, dy = x2 - x1, y2 - y1
ln = max(abs(dx), abs(dy)); t = min(2400 * 2 // 100, ln // 2)
assert ln > 0 and (a[2]["x"], a[2]["y"]) == (x2 - int(dx * t / ln), y2 - int(dy * t / ln)), (a[2], t)
assert a[2]["duration"] == 300 and a[3]["duration"] >= 300
assert (a[3]["x"], a[3]["y"]) == (x2, y2) and a[4]["duration"] >= 150
assert (a[5]["x"], a[5]["y"]) == (x2, y2) and a[5]["duration"] >= 20
PY
}
PY3=/usr/bin/python3

helper_case scroll-helper-far
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @17 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: with the helper a search swipes a screen at a time, with a finger that stops before it lifts"
status_is 0; file_absent adb/dumps; gestures_are 2; count_is adb/http-log "/actions" 2
gesture_line 1 540 1900 540 300; gesture_line 2 540 1900 540 300
lacks adb/log "input swipe"; count_is out.txt "· swipe helper" 2; has out.txt "· search 2 swipes"
count_is out.txt " ms 540,1900 -> 540,300" 2
lacks out.txt "went past the gesture"
verdict; helper_done

helper_case scroll-helper-up
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @1 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "up" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: going up, the screen-long swipe runs the other way"
status_is 0; gestures_are 1; gesture_line 1 540 500 540 2100
verdict; helper_done

helper_case scroll-helper-clear
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @5 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: an element in view is brought into the band by two fifths, not flown past it"
status_is 0; gestures_are 1; gesture_line 1 540 1500 540 700; lacks out.txt "target lost"
verdict; helper_done

helper_case scroll-helper-taptext
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: tapText searches with the same gesture and taps through adb"
status_is 0; gestures_are 1; lacks adb/log "input swipe"; has adb/log "input tap 540 1100"
verdict; helper_done

helper_case scroll-helper-step
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist A)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: the scroll step keeps its own swipe through adb"
status_is 0; gestures_are 0; has adb/log "input swipe"
count_is adb/http-log "/source" 2; file_absent adb/dumps; has out.txt "scroll held still after 2 reads"
verdict; helper_done

# A plain scroll up or down on Android lets go at speed and the page runs on past the finger
# (#233): the step returns once two reads in a row put every element in the
# same place, so that the next swipe or tap lands on a page that stopped.
settle_row(){ printf '<node index="0" text="Row" resource-id="com.example:id/row" class="android.widget.TextView" package="com.example" content-desc="" clickable="true" enabled="true" bounds="[0,%d][1080,%d]" />' "$1" $(( $1 + 120 )); }
dev_case scroll-settle-waits
screen "$case_dir/adb/dump-1.xml" "$(settle_row 900)"; screen "$case_dir/adb/dump-2.xml" "$(settle_row 600)"
screen "$case_dir/adb/dump-3.xml" "$(settle_row 500)"; screen "$case_dir/adb/dump-4.xml" "$(settle_row 500)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "up" }'
run_flow "$case_dir/flow.json" YUKTI_SCROLL_SETTLE_S=10
begin "scroll: on Android the step reads after the swipe until the screen holds still"
status_is 0; reads_are 4; has out.txt "scroll held still after 4 reads"; lacks out.txt "still moving"
[ "$(grep -m1 -e 'input swipe' -e 'uiautomator dump' "$case_dir/adb/log" 2>/dev/null | grep -c 'input swipe')" = 1 ] || no "a read came before the swipe"
verdict

# A screen that never holds still (an animation) gets the ceiling, a line, and
# the next step.
dev_case scroll-settle-ceiling
for i in 1 2 3 4 5 6 7 8 9; do screen "$case_dir/adb/dump-$i.xml" "$(settle_row $(( 2000 - i * 100 )))"; done
printf '0.3' > "$case_dir/adb/dump-delay"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }' '{ "do": "tapId", "value": "row" }'
run_flow "$case_dir/flow.json" YUKTI_SCROLL_SETTLE_S=1
begin "scroll: on Android a screen still moving at the ceiling is left with a line, and the flow goes on"
status_is 0; has out.txt "scroll: the screen was still moving 1s after the swipe - going on to the next step"
has out.txt "scroll still moving after"; has adb/log "input tap"
[ "$(cat "$case_dir/adb/dumps" 2>/dev/null || echo 0)" -lt 9 ] || no "the reads went on past the ceiling"
verdict

# Sideways the step reads to aim, as before, and nothing after the swipe.
dev_case scroll-settle-sideways
screen "$case_dir/adb/dump-1.xml" '<node index="0" text="" resource-id="com.example:id/row" class="android.widget.HorizontalScrollView" package="com.example" content-desc="" scrollable="true" bounds="[0,800][1080,1100]" />'
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "left" }'
run_flow "$case_dir/flow.json"
begin "scroll: on Android left and right are not waited on"
status_is 0; reads_are 1; has adb/log "input swipe"; lacks out.txt "held still"
verdict

# A still screen read slower than the ceiling is still read twice, and called
# still: the ceiling is looked at between reads, from the second read on.
dev_case scroll-settle-slow-read
screen "$case_dir/adb/dump-1.xml" "$(settle_row 500)"
printf '1.2' > "$case_dir/adb/dump-delay"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }'
run_flow "$case_dir/flow.json" YUKTI_SCROLL_SETTLE_S=1
begin "scroll: on Android a still screen read slower than the ceiling is not called moving"
status_is 0; reads_are 2; has out.txt "scroll held still after 2 reads"; lacks out.txt "still moving"
verdict

# A ceiling with a leading zero is not read as an octal number: the default.
dev_case scroll-settle-env-zero
screen "$case_dir/adb/dump-1.xml" "$(settle_row 500)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }'
run_flow "$case_dir/flow.json" YUKTI_SCROLL_SETTLE_S=08
begin "scroll: YUKTI_SCROLL_SETTLE_S=08 falls back to the default ceiling"
status_is 0; has out.txt "scroll held still after 2 reads"; lacks out.txt "value too great"
verdict

# The reads after the swipe are reads of the flow: a scroll that is the first
# step to read starts the helper as any other step would, and the flow goes on
# reading through it.
helper_case scroll-settle-cold-helper
helper_screen "$case_dir/adb/helper-1.xml" "$(hnode TextView title Today)"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }' '{ "do": "assertId", "value": "title" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: the first step to read, a scroll still lets the flow start the helper"
status_is 0; has adb/log "am instrument"; file_absent adb/dumps
has out.txt "by the helper, 0 by uiautomator dump"; has out.txt "scroll held still after 2 reads"
verdict; helper_done

# Known, and measured on a device rather than here: a read that catches the list
# before its rows are drawn sees no rows, and the search swipes on. On a device
# the rows it skipped may have held the element; here the next screen holds it.
helper_case scroll-helper-undrawn
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" '<android.widget.ScrollView index="0" package="com.example" class="android.widget.ScrollView" text="" resource-id="com.example:id/list" scrollable="true" bounds="[0,200][1080,2200]" displayed="true" />'
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @17 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: a list read before its rows are drawn is swiped past (known, see the comment)"
status_is 0; gestures_are 2; value_is adb/sources 3; count_is out.txt "· full tree" 1; lacks out.txt "went past the gesture"
verdict; helper_done

# A row of tiles 200 wide from x 8, centres at 108, 324 ... 972; the
# screen-long swipe starts on the last tile, 90% of the way, and goes 80%. A
# prefix @n is a window on one long row, tiles "T n".."T n+4"; the screen-long
# swipe moves it by 4 tiles.
htiles(){ local p="$1" t="${2:-}" k x lab
  printf '<android.widget.HorizontalScrollView index="0" package="com.example" class="android.widget.HorizontalScrollView" text="" resource-id="com.example:id/row" scrollable="true" bounds="[0,800][1080,1100]" displayed="true">'
  for k in 1 2 3 4 5; do x=$(( 8 + (k - 1) * 216 )); lab="$p $k"
    case "$p" in @*) lab="T $(( ${p#@} + k - 1 ))";; esac
    [ "$k" = 3 ] && [ -n "$t" ] && lab="$t"
    printf '<android.widget.TextView index="0" package="com.example" class="android.widget.TextView" text="%s" resource-id="" scrollable="false" bounds="[%d,900][%d,1000]" displayed="true" />' "$lab" "$x" $(( x + 200 )); done
  printf '</android.widget.HorizontalScrollView>'; }
helper_case scroll-helper-right
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(htiles @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(htiles @5 Target)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "right" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: sideways, the screen-long swipe runs along the row at its height"
status_is 0; gestures_are 1; gesture_line 1 942 950 78 950
verdict; helper_done

# ── the strips at the sides of the screen (#123) ──────────────────────────────
# On the fake 420 dpi screen a swipe starts 137 px or further from either side:
# 50 dp, where a stack screen takes the touch as the back gesture, and 2 more.
# The tile the screen-long swipe takes above is centred at 972, in the right
# strip, so the swipe starts at 942 on the same tile and keeps its length.
# elist @n <x1> <x2> [target] - the window of hlist on one long list, with the
# row the screen-long swipe takes (the 9th, centre 1900) drawn from x1 to x2
# only; a target takes the row centred at 1100.
elist(){ local n="${1#@}" a="$2" b="$3" t="${4:-}" k y lab l r
  printf '<android.widget.ScrollView index="0" package="com.example" class="android.widget.ScrollView" text="" resource-id="com.example:id/list" scrollable="true" bounds="[0,200][1080,2200]" displayed="true">'
  for k in 1 2 3 4 5 6 7 8 9 10; do y=$(( 100 + k * 200 )); lab="R $(( n + k - 1 ))"; l=40; r=1040
    [ "$k" = 9 ] && { l="$a"; r="$b"; }
    [ -n "$t" ] && [ "$y" = 1100 ] && lab="$t"
    printf '<android.widget.TextView index="0" package="com.example" class="android.widget.TextView" text="%s" resource-id="" scrollable="false" bounds="[%d,%d][%d,%d]" displayed="true" />' "$lab" "$l" $(( y - 50 )) "$r" $(( y + 50 )); done
  printf '</android.widget.ScrollView>'; }

helper_case scroll-helper-edge-anchor
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(elist @1 20 200)"
helper_screen "$case_dir/adb/helper-2.xml" "$(elist @9 20 200)"
helper_screen "$case_dir/adb/helper-3.xml" "$(elist @17 20 200 Target)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: a line of text that reaches into the left strip is swiped from its part outside it; asking the density does not take the tree"
status_is 0; gestures_are 2; gesture_line 1 137 1900 137 300; gesture_line 2 137 1900 137 300
count_is adb/log "shell wm density" 1; lacks out.txt "density unavailable"
verdict; helper_done

helper_case scroll-helper-edge-skip
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(elist @1 10 120)"
helper_screen "$case_dir/adb/helper-2.xml" "$(elist @8 10 120 Target)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: a line of text all in the left strip is passed over for another one"
status_is 0; gestures_are 1; gesture_line 1 540 1700 540 300
verdict; helper_done

helper_case scroll-helper-edge-left
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(htiles @5)"
helper_screen "$case_dir/adb/helper-2.xml" "$(htiles @1 Target)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "left" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: sideways to the left, the swipe does not start in the left strip and run as the back gesture"
status_is 0; gestures_are 1; gesture_line 1 137 950 1001 950
verdict; helper_done

helper_case scroll-helper-edge-no-density
: > "$case_dir/adb/running"; : > "$case_dir/adb/no-density"
helper_screen "$case_dir/adb/helper-1.xml" "$(elist @1 20 200)"
helper_screen "$case_dir/adb/helper-2.xml" "$(elist @9 20 200)"
helper_screen "$case_dir/adb/helper-3.xml" "$(elist @17 20 200 Target)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: without the density the strip is a seventh of the width, and the run says so once"
status_is 0; gestures_are 2; gesture_line 1 156 1900 156 300; gesture_line 2 156 1900 156 300
count_is out.txt "screen density unavailable, keeping swipes 156 px off the sides of the screen" 1
verdict; helper_done

dev_case scroll-dump
screen "$case_dir/adb/dump-1.xml" "$(dlist A)"
screen "$case_dir/adb/dump-2.xml" "$(dlist B)"
screen "$case_dir/adb/dump-3.xml" "$(dlist C Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_flow "$case_dir/flow.json"
begin "scroll: without the helper a search swipes two fifths through adb, as before"
status_is 0; count_is adb/log "input swipe 540 1500 540 700 600" 2; count_is out.txt "· swipe adb" 2
lacks out.txt "went past the gesture"
verdict

helper_case scroll-helper-gone
: > "$case_dir/adb/running"; echo gone > "$case_dir/adb/actions-mode"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist A)"
screen "$case_dir/adb/dump-1.xml" "$(dlist B)"
screen "$case_dir/adb/dump-2.xml" "$(dlist C Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: a helper gone during a gesture is given up on, that line goes through adb at half the length, the rest of the step too"
status_is 0; gestures_are 1; has out.txt "it did not answer a swipe"
has adb/log "input swipe 540 1900 540 1100 600"; has adb/log "input swipe 540 1500 540 700 600"
has out.txt "· swipe adb"; has out.txt "(helper: rc 2)"
verdict; helper_done

# Two refusals leave the list where it was, so the second read looks like the
# end of the list: the search waits there for it to grow, and the control swipe
# of that wait - on adb by then - is what moves it.
helper_case scroll-helper-refuses
: > "$case_dir/adb/running"; echo fail > "$case_dir/adb/actions-mode"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist A)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist B Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: a refused gesture is not repeated on adb, and after two refusals the run swipes through adb"
status_is 0; gestures_are 2; count_is out.txt "(helper: rc 5)" 2; count_is adb/log "input swipe" 1
has out.txt "· search 1 swipes"
file_absent adb/dumps
verdict; helper_done

helper_case scroll-helper-hang
: > "$case_dir/adb/running"; echo hang > "$case_dir/adb/actions-mode"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist A)"
screen "$case_dir/adb/dump-1.xml" "$(dlist A)"
screen "$case_dir/adb/dump-2.xml" "$(dlist B Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER_TIMEOUT=1
begin "scroll: a gesture with no answer in time is not swiped again, and the helper is given up on"
status_is 0; gestures_are 1; has out.txt "(helper: rc 4)"; has out.txt "it did not answer a swipe"
count_is adb/log "input swipe" 1
verdict; helper_done

helper_case scroll-budget
: > "$case_dir/adb/running"
for k in $(seq 1 80); do helper_screen "$case_dir/adb/helper-$k.xml" "$(hlist "@$(( 8 * k - 7 ))")"; done
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_SCROLL_BUDGET=2
begin "scroll: a list that keeps moving stops the search after its time, not after a count"
status_is 1; has out.txt "still moving after 2s of swiping down, 'Target' not found"
grep -q "· search [1-9][0-9]* swipes" "$case_dir/out.txt" || no "no search line with swipes"
verdict; helper_done

# ── a list that travels further than the finger (#117) ───────────────────────
# The screen-long swipe from window @1 leaves rows 9 and 10 on the screen - the
# seam. A read without them, with rows of its own, is a list that went past the
# gesture: the search goes back by two fifths until the seam is there again,
# and on from it by two fifths.
helper_case scroll-over-back
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @25)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @9 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: a list that went past the gesture is swiped back to the seam, then on by two fifths"
status_is 0; gestures_are 3; count_is out.txt "went past the gesture - going back" 1
gesture_line 1 540 1900 540 300; gesture_line 2 540 700 540 1500; gesture_line 3 540 1500 540 700
verdict; helper_done

helper_case scroll-over-found-back
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @25)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @21 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: an element met on the way back is the answer"
status_is 0; gestures_are 2; gesture_line 2 540 700 540 1500
verdict; helper_done

# The way back checks the seam that was lost, not the seam of its own swipe: the
# read after the first swipe back has neither rows 9-10 nor the element, and the
# search goes back once more.
helper_case scroll-over-back-twice
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @25)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @21)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-5.xml" "$(hlist @9 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: the way back goes on until the lost seam is on the screen again"
status_is 0; gestures_are 4
gesture_line 2 540 700 540 1500; gesture_line 3 540 700 540 1500; gesture_line 4 540 1500 540 700
verdict; helper_done

# Rows with no label give no seam, and nothing is judged.
hblank(){ printf '<android.widget.ScrollView index="0" package="com.example" class="android.widget.ScrollView" text="" resource-id="com.example:id/list" scrollable="true" bounds="[0,200][1080,2200]" displayed="true">'
  lrows '<android.widget.TextView index="0" package="com.example" class="android.widget.TextView" text="" hint="%s" resource-id="" scrollable="false" bounds="[40,%d][1040,%d]" displayed="true" />' X
  printf '</android.widget.ScrollView>'; }
helper_case scroll-over-no-seam
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hblank)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @17 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: a swipe over rows with no label leaves no seam to check"
status_is 0; gestures_are 2; lacks out.txt "went past the gesture"
verdict; helper_done

# Back to the start of the list without the seam: forward again at once, with
# no wait for the start to grow: two swipes back, the control swipe at the start,
# and the fifth gesture is the forward one. The miss at the end is the usual one.
helper_case scroll-over-start
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @41)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @65)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @101)"
helper_screen "$case_dir/adb/helper-6.xml" "$(hlist @201)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "timeout": 1 }'
run_helper flow "$case_dir/flow.json"
begin "scroll: the way back that reaches the start turns forward at once, and the miss keeps the end lines (#218)"
has out.txt "results → "; has out.txt "screen reads: "
status_is 1; has out.txt "reached the end of the list going down and it did not grow for 1s, 'Target' is not in it"
count_is out.txt "went past the gesture" 1
gesture_line 2 540 700 540 1500; gesture_line 3 540 700 540 1500; gesture_line 5 540 1500 540 700
verdict; helper_done

# One way back per step: a list that goes past again after it is said so, and
# the search goes on.
helper_case scroll-over-twice
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @25)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @41)"
helper_screen "$case_dir/adb/helper-5.xml" "$(hlist @45 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "scroll: a second overshoot in a step is said, not gone back for"
status_is 0; gestures_are 4; count_is out.txt "went past the gesture - going back" 1; count_is out.txt "went past the gesture" 2
gesture_line 4 540 1500 540 700
verdict; helper_done

# ── a row below the fold, and a swipe by the distance to it (#116) ──────────
# With allowInvisibleElements on, the helper keeps the rows below the fold, upside
# down: the top where the row stands in the content, the bottom pinned to the
# bottom of the list (2200). On the lists above the visible part is 200-2200 and
# the band 164-2306, so the top of the element is aimed at 1200, and the
# screen-long line, 1900 to 300, is the longest a distance swipe goes.
# below <label:top> - one such row; inlist <list> <element>... - the list with
# more elements inside it; hfull <list> <label:top>... - with rows below the fold.
below(){ printf '<android.widget.TextView index="0" package="com.example" class="android.widget.TextView" text="%s" resource-id="" scrollable="false" bounds="[40,%d][1040,2200]" displayed="false" />' "${1%:*}" "${1##*:}"; }
inlist(){ local l="$1"; shift; printf '%s' "${l%</android.widget.ScrollView>}" "$@" '</android.widget.ScrollView>'; }
hfull(){ local l="$1" b r=""; shift; for b in "$@"; do r="$r$(below "$b")"; done; inlist "$l" "$r"; }
# full_reads_are <n> - n full reads, each the setting on, one source, the
# setting off, with no other request in between: no plain read sees the rows
# below the fold.
full_reads_are(){ "$PY3" - "$case_dir/adb/http-log" "$1" <<'PY' || no "http-log does not hold $1 full read(s) of: setting on, one source, setting off"
import sys
lines, n, got, i = open(sys.argv[1]).read().splitlines(), int(sys.argv[2]), 0, 0
while i < len(lines):
    if '"allowInvisibleElements":true' in lines[i]:
        assert lines[i + 1].startswith("GET ") and lines[i + 1].endswith("/source")
        assert '"allowInvisibleElements":false' in lines[i + 2]
        got += 1; i += 3; continue
    assert "allowInvisibleElements" not in lines[i]
    i += 1
assert got == n
PY
}

helper_case scroll-dist
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @7 Target 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: an element below the fold is swiped to by its distance, one swipe, and found by a plain read"
status_is 0; gestures_are 1; gesture_line 1 540 1900 540 650; full_reads_are 1
count_is out.txt "· full tree" 1; has out.txt "· search 1 swipes"; value_is adb/sources 2
lacks out.txt "went past the gesture"
verdict; helper_done

# The list went 0.8 of the first swipe: 3500 to 2220 on 1600. The second swipe
# is the distance left divided by it, 1020 / 0.8.
helper_case scroll-dist-ratio
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:3500)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hfull "$(hlist @9)" Target:2220)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @15 Target 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: the share the element travelled on one swipe sets the length of the next"
status_is 0; gestures_are 2; gesture_line 1 540 1900 540 300; gesture_line 2 540 1900 540 625
full_reads_are 2; lacks out.txt "distance scroll ratio"
verdict; helper_done

helper_case scroll-dist-over
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @25)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @9 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: a list that went past a distance swipe is said so and swiped back, as after any (#117)"
status_is 0; gestures_are 3; count_is out.txt "went past the gesture - going back (distance)" 1
gesture_line 1 540 1900 540 650; gesture_line 2 540 700 540 1500; gesture_line 3 540 1500 540 700
count_is out.txt "· full tree" 1
verdict; helper_done

helper_case scroll-dist-still
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @3 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: a distance swipe that moved nothing ends it, and the control swipe follows"
status_is 0; gestures_are 2; gesture_line 1 540 1900 540 650; gesture_line 2 540 1300 540 800
count_is out.txt "· full tree" 1
verdict; helper_done

# Content above the element grew between the reads: its top went down, 3500 to
# 3600, and that share is no list moving.
helper_case scroll-dist-grew
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:3500)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hfull "$(hlist @9)" Target:3600)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @17 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: a share outside 0.5-1.5 is said and taken as 1"
status_is 0; gestures_are 2; count_is out.txt "· distance scroll ratio -0.06 out of range - using 1" 1
gesture_line 2 540 1900 540 300
verdict; helper_done

# No row on the screen - a list read before its rows are drawn, a canvas: same_rows
# has nothing to tell the list still by, the top of the element has. The swipe
# starts on the grid, 88% of the way.
hempty(){ printf '<android.widget.ScrollView index="0" package="com.example" class="android.widget.ScrollView" text="" resource-id="com.example:id/list" scrollable="true" bounds="[0,200][1080,2200]" displayed="true"></android.widget.ScrollView>'; }
helper_case scroll-dist-unlabelled
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hempty)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hempty)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hempty)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hfull "$(hempty)" Target:2450)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @9 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: on a list with no row on the screen, a top that did not move ends it"
status_is 0; gestures_are 2; gesture_line 1 540 1960 540 710; gesture_line 2 540 1960 540 360
count_is out.txt "· full tree" 2
verdict; helper_done

# A short list, 200-640, and the band cleared of its edges, 592-1878: the top
# is aimed at 616, and an element whose top is at 650 is 34 px away - no swipe
# is that short. The usual line goes out: the row at 500, 63% of the way.
SHORT_LIST='<android.widget.ScrollView index="0" package="com.example" class="android.widget.ScrollView" text="" resource-id="com.example:id/list" scrollable="true" bounds="[0,200][1080,640]" displayed="true">'
srow(){ printf '<android.widget.TextView index="0" package="com.example" class="android.widget.TextView" text="%s" resource-id="" scrollable="false" bounds="[40,%d][1040,%d]" displayed="%s" />' "$@"; }
helper_case scroll-dist-short
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$SHORT_LIST$(srow 'A 1' 250 350 true)$(srow 'A 2' 450 550 true)</android.widget.ScrollView>"
helper_screen "$case_dir/adb/helper-full-1.xml" "$SHORT_LIST$(srow 'A 1' 250 350 true)$(srow 'A 2' 450 550 true)$(srow Target 650 640 false)</android.widget.ScrollView>"
helper_screen "$case_dir/adb/helper-2.xml" "$SHORT_LIST$(srow 'A 3' 250 350 true)$(srow Target 590 640 true)</android.widget.ScrollView>"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "distance: an element nearer than a swipe can go gets the usual line"
status_is 0; gestures_are 1; gesture_line 1 540 500 540 223; count_is out.txt "· full tree" 1
verdict; helper_done

# The slow tail of a short swipe (#224). The same short list, the element's top
# at 696: 80 px from the aim at 616, a swipe of 80 px. 2% of the 2400 px screen
# is 48 px, more than half of it - the tail is the second half, 40 px, and the
# first half still moves the finger at its usual pace.
helper_case scroll-tail-short
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$SHORT_LIST$(srow 'A 1' 250 350 true)$(srow 'A 2' 450 550 true)</android.widget.ScrollView>"
helper_screen "$case_dir/adb/helper-full-1.xml" "$SHORT_LIST$(srow 'A 1' 250 350 true)$(srow 'A 2' 450 550 true)$(srow Target 696 640 false)</android.widget.ScrollView>"
helper_screen "$case_dir/adb/helper-2.xml" "$SHORT_LIST$(srow 'A 3' 250 350 true)$(srow Target 590 640 true)</android.widget.ScrollView>"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "tail: a swipe shorter than two tails goes its second half slowly, not more"
status_is 0; gestures_are 1; gesture_line 1 540 500 540 420
"$PY3" - "$case_dir/adb/actions" <<'PY' || no "the tail of the 80 px swipe does not start at its middle, 540,460"
import json, sys
m = [x for x in json.loads(open(sys.argv[1]).read().splitlines()[0])["actions"][0]["actions"] if x["type"] == "pointerMove"]
assert [(x["x"], x["y"]) for x in m] == [(540, 500), (540, 460), (540, 420), (540, 420)], m
PY
verdict; helper_done

# A screen that does not say its size (#224): the search works in the recording
# basis, 402x874, and draws its line inside it. The tail is 2% of the same
# height, 17 px - the screen the line was drawn for, and nothing asked of the
# device per swipe. The band is the basis one, 60-840, so the target at 500 is
# in.
helper_case scroll-tail-no-size
: > "$case_dir/adb/running"; : > "$case_dir/adb/no-size"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9 Target 500)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "tail: a screen that did not say its size - the tail is 2% of the basis the line was drawn in"
status_is 0; gestures_are 1; count_is out.txt "screen size unavailable" 1
"$PY3" - "$case_dir/adb/actions" <<'PY' || no "the tail is not 17 px, 2% of the 874 basis, on the line of the swipe"
import json, sys
m = [x for x in json.loads(open(sys.argv[1]).read().splitlines()[0])["actions"][0]["actions"] if x["type"] == "pointerMove"]
y0, y1 = m[0]["y"], m[-1]["y"]
assert y0 > y1 and y0 <= 874 and (m[1]["x"], m[1]["y"]) == (m[0]["x"], y1 + 874 * 2 // 100), m
PY
verdict; helper_done

# A slider over the row the screen-long line starts on: the distance swipe
# starts on the next line of text, the row at 1700, as any line would.
SLIDER='<android.widget.SeekBar index="0" package="com.example" class="android.widget.SeekBar" text="" resource-id="com.example:id/slider" scrollable="false" bounds="[0,1850][1080,1950]" displayed="true" />'
helper_case scroll-dist-finger
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(inlist "$(hlist @1)" "$SLIDER")"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(inlist "$(hlist @1)" "$SLIDER")" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @7 Target 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: the finger goes down on text, not on a slider"
status_is 0; gestures_are 1; gesture_line 1 540 1700 540 450
verdict; helper_done

# Not in the full tree: the search swipes to the lowest row below the fold by
# its distance, then goes on as it always did.
helper_case scroll-dist-end-grows
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" 'R 11:2250' 'R 15:3050')"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @17 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: not in the full tree - to the lowest row below the fold, then the usual search finds rows drawn later"
status_is 0; gestures_are 2; gesture_line 1 540 1900 540 300; gesture_line 2 540 1900 540 300
count_is out.txt "· full tree" 2; lacks out.txt "lost the target"
verdict; helper_done

helper_case scroll-dist-end
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" 'R 11:2250' 'R 15:3050')"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hlist @9)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "timeout": 1 }'
run_helper flow "$case_dir/flow.json"
begin "distance: not in the full tree and the list ends - the usual miss, after the usual wait"
status_is 1; has out.txt "reached the end of the list going down and it did not grow for 1s, 'Target' is not in it"
count_is out.txt "· full tree" 2
verdict; helper_done

# The lowest row below the fold is another one after the swipe - a list that
# draws rows past its edge as it goes: 2900, then 2700 of another row. A share
# taken across two rows would be 0.12 and said; it is not taken.
helper_case scroll-dist-end-moves
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" 'R 11:2250' 'R 15:2900')"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hfull "$(hlist @9)" 'R 19:2300' 'R 22:2700')"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @16)"
helper_screen "$case_dir/adb/helper-full-3.xml" "$(hlist @16)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @24 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: to the end, each swipe goes by the lowest row of its own read, no share between two rows"
status_is 0; gestures_are 3; gesture_line 1 540 1900 540 300; gesture_line 2 540 1900 540 400
gesture_line 3 540 1900 540 300; lacks out.txt "distance scroll ratio"; count_is out.txt "· full tree" 3
verdict; helper_done

# Lost (#122): after a distance swipe the element is neither on the screen nor
# below the fold - the swipe carried it above. The search goes back with the
# usual short swipe, not on down past it.
helper_case scroll-dist-lost
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @7)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hfull "$(hlist @7)" 'R 17:2300')"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @3 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: an element neither on the screen nor below the fold any more is said lost, and the search goes back for it"
status_is 0; count_is out.txt "· distance scroll lost the target - going back" 1; gestures_are 2
gesture_line 1 540 1900 540 650; gesture_line 2 540 700 540 1500; count_is out.txt "· full tree" 2
verdict; helper_done

# The way back for a lost element reaches the start of the list without it:
# forward again at once, as the way back of #117 does, and the element is
# found below. Three swipes back, the control swipe at the start, two reads of
# the start that turn the search forward, and the sixth gesture is the forward
# one.
helper_case scroll-dist-lost-start
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @7)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hfull "$(hlist @7)" 'R 17:2300')"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @3)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-5.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-6.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-7.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-8.xml" "$(hlist @5 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: the way back for a lost element that reaches the start of the list turns forward and finds it below"
status_is 0; count_is out.txt "· distance scroll lost the target - going back" 1; gestures_are 6
count_is out.txt "· full tree" 2; lacks out.txt "went past the gesture"
gesture_line 2 540 700 540 1500; gesture_line 3 540 700 540 1500; gesture_line 4 540 700 540 1500
gesture_line 5 540 900 540 1400; gesture_line 6 540 1500 540 700
verdict; helper_done

# The way back for a lost element is not judged by the seam of #117: a read
# after a swipe back with none of the rows that were on the screen is not a list
# that ran past, and the search goes on back.
helper_case scroll-dist-lost-no-past
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @7)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hfull "$(hlist @7)" 'R 17:2300')"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @25)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @21 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: the way back for a lost element is not taken for a list that ran past"
status_is 0; count_is out.txt "· distance scroll lost the target - going back" 1; lacks out.txt "went past the gesture"
gestures_are 3; gesture_line 2 540 700 540 1500; gesture_line 3 540 700 540 1500
verdict; helper_done

# ── a target lost after the swipe (#196) ────────────────────────────────────
# The element was in the read before a swipe and is not in the read after it.
# One line says where it was, where the first and last row of the list stood
# before and after, and how far the list moved by the rows both reads share.
# Then the search goes back against the swipe that lost it, with short swipes
# (PR 2 of #196); after a blind swipe it goes on as it did.
lost_line_is(){ count_is out.txt "· target lost after the swipe - it was at $1; list rows $2" 1; }

# Brought from the bottom edge into the band, gone after the swipe, found on the
# way back. Two fifths down, then two fifths up - not a screen down. The list
# moved 800: rows R 5 to R 8 and R 10 are in both reads.
helper_case scroll-lost-note
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @13 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: an element gone after the swipe into the band is said, with how far the list moved"
status_is 0; count_is out.txt "· target lost after the swipe" 1
lost_line_is "540 1900" "300..2100 -> 300..2100, moved -800 (5 rows in both reads)"
count_is out.txt "moved -800 (5 rows in both reads), x1.00 the 800 px swipe" 1
count_is out.txt "· going back up, against the swipe that lost the target (1 of 3)" 1
gestures_are 2; gesture_line 1 540 1500 540 700; gesture_line 2 540 700 540 1500
verdict; helper_done

# The same swipe, and the list ran on twice as far as the finger - the inertia
# of a phone. The line gives it against the finger.
helper_case scroll-lost-note-inertia
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @13 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: a list that ran on past the finger says how many times the swipe it moved"
status_is 0; count_is out.txt "· target lost after the swipe" 1
count_is out.txt "moved -1600" 1; count_is out.txt ", x2.00 the 800 px swipe" 1
verdict; helper_done

# The shared rows say less than the element does: the rows moved 800, yet the
# element at 1900 left a list that starts at 200 (a device run: rows 1326 for an
# element at 2332 gone over a list top at 314). The line gives the floor from
# the element beside the rows' move, never instead of it.
helper_case scroll-lost-note-floor
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @13 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: when the element says the list went further than its rows do, the line gives that floor too"
status_is 0
l="$(grep -F "target lost after the swipe" "$case_dir/out.txt")"
case "$l" in *"moved -800 (5 rows in both reads), x1.00 the 800 px swipe; the element left the list: at least "*", x"*) ;; *) no "lost line: $l";; esac
"$PY3" - "$l" <<'PY' || no "the floor is not where the element was less the top of the list: $l"
import re, sys
m = re.search(r"it was at \d+ (\d+);.*at least (\d+), x(\d+)\.(\d+)$", sys.argv[1])
was, k, r = int(m.group(1)), int(m.group(2)), int(m.group(3)) * 100 + int(m.group(4))
assert 1500 <= k <= was - 200 and abs(r - round(k * 100 / 800)) <= 1, (was, k, r)
PY
verdict; helper_done

# Lost after the control swipe (two reads with the same rows, then the shorter,
# slower one): the finger in the line is the control's, on the axis it moved.
helper_case scroll-lost-note-control
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @13 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: after the control swipe the line measures against the control's finger"
status_is 0; count_is out.txt "· target lost after the swipe" 1
"$PY3" - "$case_dir/adb/actions" "$(grep -F "target lost after the swipe" "$case_dir/out.txt")" <<'PY' || no "the finger in the line is not the control swipe's length on y"
import json, re, sys
l = open(sys.argv[1]).read().splitlines()
g = lambda n: [x for x in json.loads(l[n])["actions"][0]["actions"] if x["type"] == "pointerMove"]
d = lambda n: abs(g(n)[-1]["y"] - g(n)[0]["y"])
f = int(re.search(r"the (\d+) px swipe", sys.argv[2]).group(1))
assert d(1) != d(0) and abs(f - d(1)) <= 2, (d(0), d(1), f, sys.argv[2])
PY
verdict; helper_done

# The list did not move, and the element - its last row - is gone: moved 0, not
# the same words as a list that went a screen (review of #196 PR 1). Rows 5 px
# off are the rounding of a dump, not a move.
lrow(){ printf '<android.widget.TextView index="0" package="com.example" class="android.widget.TextView" text="%s" resource-id="" scrollable="false" bounds="[40,%d][1040,%d]" displayed="true" />' "$1" $(( $2 - 50 )) $(( $2 + 50 )); }
lbox(){ printf '<android.widget.ScrollView index="0" package="com.example" class="android.widget.ScrollView" text="" resource-id="com.example:id/list" scrollable="true" bounds="[0,200][1080,2200]" displayed="true">%s</android.widget.ScrollView>' "$*"; }
helper_case scroll-lost-note-still
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow Top 300)" "$(lrow Mid 1100)" "$(lrow Target 1900)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow Top 305)" "$(lrow Mid 1105)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: a list that did not move says moved 0"
status_is 1; lost_line_is "540 1900" "300..1900 -> 305..1105, moved 0 (2 rows in both reads)"
verdict; helper_done

# The same first and last row after the swipe, moved a little.
helper_case scroll-lost-note-same
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow Top 300)" "$(lrow Target 1900)" "$(lrow Bottom 2100)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow Top 260)" "$(lrow Bottom 2060)")"
helper_screen "$case_dir/adb/helper-3.xml" "$(lbox "$(lrow Top 260)" "$(lrow Target 1100)" "$(lrow Bottom 2060)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: the same first and last row after the swipe - the line says how far they moved"
status_is 0; lost_line_is "540 1900" "300..2100 -> 260..2060, moved -40 (2 rows in both reads)"
verdict; helper_done

# Two lists, the element in the inner one: the list after is the one that held
# it, not the largest.
ibox(){ printf '<android.widget.ScrollView index="0" package="com.example" class="android.widget.ScrollView" text="" resource-id="com.example:id/inner" scrollable="true" bounds="[0,1500][1080,2100]" displayed="true">%s</android.widget.ScrollView>' "$*"; }
helper_case scroll-lost-note-inner
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow OutA 300)" "$(ibox "$(lrow In1 1600)" "$(lrow Target 1900)" "$(lrow In2 2050)")")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow OutA 300)" "$(ibox "$(lrow In1 1560)" "$(lrow In2 2010)")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: the list after the swipe is the one that held the element, not the largest"
status_is 1; lost_line_is "540 1900" "1600..2050 -> 1560..2010, moved -40 (2 rows in both reads)"
verdict; helper_done

# Gone and never back: the failure is the one it was, and the line is before it.
# Back up to the start of the list (a swipe, then the control swipe), forward
# again to its end - every swipe a short one, none of a screen.
helper_case scroll-lost-note-fails
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @5)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: an element that does not come back fails as before, and the line says where the list went"
status_is 1; count_is out.txt "· target lost after the swipe" 1
lost_line_is "540 1900" "300..2100 -> 300..2100, moved -800 (5 rows in both reads)"
has out.txt "scrollToText: 'Target' came into view at 540 1900 and the swipes took it out of view again - it is not on the screen now"
gestures_are 5; gesture_line 1 540 1500 540 700; gesture_line 2 540 700 540 1500; gesture_line 3 540 900 540 1400
gesture_line 4 540 1500 540 700; gesture_line 5 540 1300 540 800
verdict; helper_done

# The list itself gone from the tree after the swipe.
helper_case scroll-lost-note-no-list
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hnode TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: a list gone from the tree after the swipe is said so"
status_is 1; count_is out.txt "· target lost after the swipe - it was at 540 1900; list rows 300..2100, now no list in the dump" 1
verdict; helper_done

# The list still there with no row on the screen: nothing to tell a move by.
helper_case scroll-lost-note-no-rows
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_SCROLL_BUDGET=2
begin "lost: a list with no row on the screen after the swipe gives no move"
status_is 1; lost_line_is "540 1900" "300..2100 -> none, no row in both reads"
verdict; helper_done

# Rows that moved and a row that stayed are counted apart, and the move is the
# middle one of the rows that moved: -100, -40 and -20 give -40.
helper_case scroll-lost-note-middle
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow Sticky 300)" "$(lrow A 500)" "$(lrow B 700)" "$(lrow C 900)" "$(lrow Target 1900)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow Sticky 300)" "$(lrow A 400)" "$(lrow B 660)" "$(lrow C 880)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_SCROLL_BUDGET=2
begin "lost: the move is the middle one of the rows that moved, and a row that stayed is counted apart"
status_is 1; lost_line_is "540 1900" "300..1900 -> 300..880, moved -40 (3 rows), 1 row did not move"
verdict; helper_done

# Two rows with one label cannot say which of them moved: left out.
helper_case scroll-lost-note-dup
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow Dup 300)" "$(lrow Dup 500)" "$(lrow A 700)" "$(lrow Target 1900)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow Dup 260)" "$(lrow Dup 460)" "$(lrow A 660)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_SCROLL_BUDGET=2
begin "lost: rows that carry one label are left out of the move"
status_is 1; lost_line_is "540 1900" "300..1900 -> 260..660, moved -40 (1 row in both reads)"
verdict; helper_done

# Android, no list in the tree: a blind swipe, and the rows of the whole screen.
helper_case scroll-lost-note-blind
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lrow A 600)$(lrow B 1000)$(lrow Target 2150)"
helper_screen "$case_dir/adb/helper-2.xml" "$(lrow B 600)$(lrow C 1000)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "lost: on Android an element lost after a blind swipe is said with the rows of the whole screen"
status_is 1; count_is out.txt "going back" 0; count_is out.txt "· target lost after a blind swipe - it was at 540 2150, screen 1080 x 2400; no list in the read before the swipe; screen rows 600..2150 -> 600..1000, moved -400 (1 row in both reads)" 1
verdict; helper_done

# iOS, a list in the tree: the rows are the elements whose centre is in it.
ielf(){ printf '{"type":"%s","role_description":"%s","AXLabel":"%s","frame":{"x":%d,"y":%d,"width":%d,"height":%d}}' "$@"; }
ios_case scroll-lost-note-ios
tree "$case_dir/idb/desc-1.json" "$(ielf ScrollView "scroll view" "" 0 100 402 770)" "$(ielf StaticText text Top 20 130 300 40)" \
  "$(ielf StaticText text Mid 20 400 300 40)" "$(ielf StaticText text Target 20 825 300 40)"
tree "$case_dir/idb/desc-2.json" "$(ielf ScrollView "scroll view" "" 0 100 402 770)" "$(ielf StaticText text Top 20 130 300 40)" \
  "$(ielf StaticText text Mid 20 400 300 40)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_ios "$case_dir/flow.json"
begin "lost: on iOS an element lost from a list is said, with how far the list moved"
status_is 1; lost_line_is "170 845" "150..420 -> 150..420, moved 0 (2 rows in both reads)"
verdict

# iOS, a blind search (#220): no list in the tree, the element in it far below
# the screen, gone after the first swipe. The rows are the labelled elements of
# the whole screen, and they say whether the screen moved: here it did not.
ios_case scroll-lost-note-ios-blind
tree "$case_dir/idb/desc-1.json" "$(ielf StaticText text Title 20 300 300 40)" "$(ielf StaticText text Target 20 4567 300 40)"
tree "$case_dir/idb/desc-2.json" "$(ielf StaticText text Title 20 300 300 40)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_ios "$case_dir/flow.json"
begin "lost: on iOS an element lost after a blind swipe is said, with the screen and how far its rows moved"
status_is 1; count_is out.txt "· target lost after a blind swipe - it was at 170 4587, screen 402 x 874; no list in the read before the swipe; screen rows 320..320 -> 320..320, moved 0 (1 row in both reads)" 1
has out.txt "scrollToText: 'Target' came into view at 170 4587 and the swipes took it out of view again - it is not on the screen now"
count_is idb/log "ui swipe" 8
verdict

# A blind swipe that moved the content while the frame of the app and a header
# stayed: the line says the move of the rows that moved, not 0 (#220).
ios_case scroll-lost-note-ios-blind-header
tree "$case_dir/idb/desc-1.json" "$(ielf Application application App 0 0 402 874)" "$(ielf StaticText text Header 20 180 300 40)" \
  "$(ielf StaticText text A 20 300 300 40)" "$(ielf StaticText text B 20 500 300 40)" "$(ielf StaticText text C 20 700 300 40)" \
  "$(ielf StaticText text Target 20 4567 300 40)"
tree "$case_dir/idb/desc-2.json" "$(ielf Application application App 0 0 402 874)" "$(ielf StaticText text Header 20 180 300 40)" \
  "$(ielf StaticText text C 20 350 300 40)" "$(ielf StaticText text D 20 550 300 40)" "$(ielf StaticText text E 20 750 300 40)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_ios "$case_dir/flow.json"
begin "lost: a blind swipe that moved the content under a header that stayed says the move, not 0"
status_is 1; count_is out.txt "· target lost after a blind swipe - it was at 170 4587, screen 402 x 874; no list in the read before the swipe; screen rows 200..720 -> 200..770, moved -350 (1 row), 2 rows did not move" 1
verdict

# Lost on the last of the eight blind swipes: the lookup after the loop says it,
# once.
ios_case scroll-lost-note-last
for k in 1 2 3 4 5 6 7 8; do
  tree "$case_dir/idb/desc-$k.json" "$(ielf StaticText text Title 20 300 300 40)" "$(ielf StaticText text Target 20 4567 300 40)"
done
tree "$case_dir/idb/desc-9.json" "$(ielf StaticText text Title 20 300 300 40)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_ios "$case_dir/flow.json"
begin "lost: an element lost on the last swipe is said by the lookup after the swipes"
status_is 1; count_is out.txt "· target lost after a blind swipe" 1; ireads_are 9
has out.txt "came into view at 170 4587 and the swipes took it out of view again"
count_is idb/log "ui swipe" 8
verdict

# The way back (PR 2 of #196). At the top edge the element is brought down by a
# swipe up and lost below the screen: the way back is down - not up, to the
# start of the list.
helper_case scroll-back-top
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow Target 300)" "$(lrow A 1100)" "$(lrow B 1900)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow C 300)" "$(lrow D 1100)")"
helper_screen "$case_dir/adb/helper-3.xml" "$(lbox "$(lrow Target 1100)" "$(lrow A 1900)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "back: an element lost below the screen after a swipe up is searched for down"
status_is 0; count_is out.txt "· going back down, against the swipe that lost the target (1 of 3)" 1
gestures_are 2; gesture_line 1 540 1100 540 1900; gesture_line 2 540 1100 540 300
verdict; helper_done

# Lost four times: three ways back, then the search stops with the failure of an
# element the swipes took out of view, and says how many ways back it went. The
# way back is as long as the swipe that lost the element, and each approach after
# it half as long as the one before (#196 step 3): 800, 400, 200, 100.
helper_case scroll-back-limit
: > "$case_dir/adb/running"
for k in 1 3 5 7; do
  helper_screen "$case_dir/adb/helper-$k.xml" "$(lbox "$(lrow "Row $k" 300)" "$(lrow Target 1900)")"
  helper_screen "$case_dir/adb/helper-$(( k + 1 )).xml" "$(lbox "$(lrow "Row $(( k + 1 ))" 300)")"
done
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "back: lost a fourth time, the search stops after three ways back"
status_is 1; count_is out.txt "· target lost after the swipe" 4
count_is out.txt "against the swipe that lost the target (1 of 3); the next approach is 400 px" 1
count_is out.txt "against the swipe that lost the target (2 of 3); the next approach is 200 px" 1
count_is out.txt "against the swipe that lost the target (3 of 3); the next approach is 100 px" 1
count_is out.txt "· target lost again after 3 ways back - the search stops" 1
has out.txt "scrollToText: 'Target' came into view at 540 1900 and the swipes took it out of view again - it is not on the screen now"
gestures_are 7; gesture_line 1 540 1900 540 1100; gesture_line 2 540 800 540 1600; gesture_line 3 540 1900 540 1500
gesture_line 4 540 800 540 1200; gesture_line 5 540 1900 540 1700; gesture_line 6 540 800 540 1000
gesture_line 7 540 1900 540 1800
verdict; helper_done

# Lost once, back, and the half-length approach brings it into the band (#196
# step 3): on a phone whose list runs on past the finger the same 800 px would
# carry it past the band again.
helper_case scroll-back-half
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow Top 300)" "$(lrow Target 1900)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow Other 300)")"
helper_screen "$case_dir/adb/helper-3.xml" "$(lbox "$(lrow Top 300)" "$(lrow Target 1900)")"
helper_screen "$case_dir/adb/helper-4.xml" "$(lbox "$(lrow Top 300)" "$(lrow Target 1500)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "back: after the way back the approach is half the swipe that lost the element"
status_is 0; count_is out.txt "the next approach is 400 px" 1
gestures_are 3; gesture_line 1 540 1900 540 1100; gesture_line 2 540 800 540 1600; gesture_line 3 540 1900 540 1500
verdict; helper_done

# Seen and lost, the swipes are short to the end of the step: the list going
# past the gesture (#117) on the way forward again does not bring a screen-long
# swipe back.
helper_case scroll-back-no-far
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow Top 300)" "$(lrow Target 1900)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow Top 300)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "back: after the element was seen no swipe of a screen in the step"
status_is 1; count_is out.txt "· going back up" 1
"$PY3" - "$case_dir/adb/actions" <<'PY' || no "a swipe longer than two fifths after the element was seen"
import json, sys
for line in open(sys.argv[1]).read().splitlines():
    a = [x for x in json.loads(line)["actions"][0]["actions"] if x["type"] == "pointerMove"]
    if abs(a[0]["y"] - a[-1]["y"]) > 800: sys.exit(1)
PY
verdict; helper_done

# iOS, a list: the same way back with idb's swipe.
ios_case scroll-back-ios
tree "$case_dir/idb/desc-1.json" "$(ielf ScrollView "scroll view" "" 0 100 402 770)" "$(ielf StaticText text Top 20 130 300 40)" \
  "$(ielf StaticText text Mid 20 400 300 40)" "$(ielf StaticText text Target 20 825 300 40)"
tree "$case_dir/idb/desc-2.json" "$(ielf ScrollView "scroll view" "" 0 100 402 770)" "$(ielf StaticText text Top 20 130 300 40)" \
  "$(ielf StaticText text Mid 20 400 300 40)"
tree "$case_dir/idb/desc-3.json" "$(ielf ScrollView "scroll view" "" 0 100 402 770)" "$(ielf StaticText text Target 20 420 300 40)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_ios "$case_dir/flow.json"
begin "back: on iOS an element lost from a list is searched for against the swipe"
status_is 0; count_is out.txt "· going back up, against the swipe that lost the target (1 of 3)" 1
count_is idb/log "ui swipe" 2
# The way back is as long as the swipe that lost it (281 pt), #196 step 3.
has idb/log "170 420 170 139"; has idb/log "170 420 170 701"
verdict

hbox(){ printf '<android.widget.HorizontalScrollView index="0" package="com.example" class="android.widget.HorizontalScrollView" text="" resource-id="com.example:id/row" scrollable="true" bounds="[0,800][1080,1100]" displayed="true">%s</android.widget.HorizontalScrollView>' "$*"; }
htile(){ printf '<android.widget.TextView index="0" package="com.example" class="android.widget.TextView" text="%s" resource-id="" scrollable="false" bounds="[%d,900][%d,1000]" displayed="true" />' "$1" $(( $2 - 100 )) $(( $2 + 100 )); }

# Sideways the way back is the same: lost after a swipe right, back left.
helper_case scroll-back-sideways
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hbox "$(htile A 108)" "$(htile B 324)" "$(htile Target 972)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(hbox "$(htile C 108)" "$(htile D 324)")"
helper_screen "$case_dir/adb/helper-3.xml" "$(hbox "$(htile Target 540)" "$(htile E 756)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "right", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "back: sideways, an element lost after a swipe right is searched for left"
status_is 0; count_is out.txt "· going back left, against the swipe that lost the target (1 of 3)" 1
"$PY3" - "$case_dir/adb/actions" <<'PY' || no "gesture 2 does not go back (finger left to right)"
import json, sys
l = open(sys.argv[1]).read().splitlines()
g = lambda n: [x for x in json.loads(l[n])["actions"][0]["actions"] if x["type"] == "pointerMove"]
assert len(l) == 2
assert g(0)[0]["x"] > g(0)[-1]["x"] and g(1)[0]["x"] < g(1)[-1]["x"]
PY
"$PY3" - "$case_dir/adb/actions" <<'PY' || no "the way back is not the length of the swipe that lost the element, on x"
import json, sys
l = open(sys.argv[1]).read().splitlines()
g = lambda n: [x for x in json.loads(l[n])["actions"][0]["actions"] if x["type"] == "pointerMove"]
d = lambda n: abs(g(n)[-1]["x"] - g(n)[0]["x"])
assert d(0) > 0 and abs(d(1) - d(0)) <= 2, (d(0), d(1))
PY
verdict; helper_done

# An element in the tree below the screen (y 1477 of 874) was never on its way
# into the band: lost, it has no way back.
ios_case scroll-back-ios-below
tree "$case_dir/idb/desc-1.json" "$(ielf ScrollView "scroll view" "" 0 100 402 770)" "$(ielf StaticText text Top 20 130 300 40)" \
  "$(ielf StaticText text Mid 20 400 300 40)" "$(ielf StaticText text Target 20 1457 300 40)"
tree "$case_dir/idb/desc-2.json" "$(ielf ScrollView "scroll view" "" 0 100 402 770)" "$(ielf StaticText text Top 20 130 300 40)" \
  "$(ielf StaticText text Mid 20 400 300 40)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_ios "$case_dir/flow.json"
begin "back: an element seen below the screen and lost has no way back"
status_is 1; count_is out.txt "going back" 0
verdict

# Seen in a read with no list and lost after the blind swipe; the next read has
# a list. No way back, and still no swipe of a screen: it was seen.
helper_case scroll-back-blind-then-list
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lrow A 600)$(lrow B 1000)$(lrow Target 2150)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @13)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "back: seen, lost after a blind swipe, then a list - no swipe of a screen"
status_is 1
"$PY3" - "$case_dir/adb/actions" <<'PY' || no "a swipe longer than two fifths after the element was seen"
import json, sys
for line in open(sys.argv[1]).read().splitlines():
    a = [x for x in json.loads(line)["actions"][0]["actions"] if x["type"] == "pointerMove"]
    if abs(a[0]["y"] - a[-1]["y"]) > 800: sys.exit(1)
PY
verdict; helper_done

# The way back itself runs past the gesture: the read after it shares no row
# with the read before. That is not the turn of #117 - the search is already
# going back.
helper_case scroll-back-past-gesture
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @21 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @25)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @1)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "back: a way back that runs past the gesture is not turned by the seam (#117)"
status_is 1; count_is out.txt "went past the gesture" 0
verdict; helper_done

# A lazy list holds no row below the fold: the full read changes nothing.
helper_case scroll-dist-lazy
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @17 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: no rows below the fold - one full read, then the search as before"
status_is 0; gestures_are 2; gesture_line 1 540 1900 540 300; gesture_line 2 540 1900 540 300
full_reads_are 1; lacks out.txt "distance"
verdict; helper_done

helper_case scroll-dist-nonxml
: > "$case_dir/adb/running"; echo nonxml-full > "$case_dir/adb/source-mode"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: a full read that is not a tree switches the setting off, and the search goes on as before"
status_is 0; has out.txt "· full tree not read (helper: rc 5)"; full_reads_are 1
gestures_are 1; gesture_line 1 540 1900 540 300; value_is adb/sessions 1; file_absent adb/dumps
verdict; helper_done

helper_case scroll-dist-died
: > "$case_dir/adb/running"; echo die-full > "$case_dir/adb/source-mode"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: a helper that died on the full read is started again, once, and the swipe is its"
status_is 0; has out.txt "· full tree not read (helper: rc 2)"; count_is adb/log "am instrument" 1
grep -qE '^  · full tree not read \(helper: rc 2\) [0-9]+ ms$' "$case_dir/out.txt" || no "the failed full read does not say its ms"
value_is adb/sessions 2; gestures_are 1; lacks adb/log "input swipe"; file_absent adb/dumps
verdict; helper_done

# The setting not taken back: the session is forgotten in the run and in the
# cache - with either left, the next read would go on it, the setting still on
# - and a new one opened, with the wait and without the setting.
helper_case scroll-dist-stuck
: > "$case_dir/adb/running"; echo fail-false > "$case_dir/adb/settings-mode"
printf 's1' > "$case_dir/adb/session"; printf '1' > "$case_dir/adb/sessions"; printf 's1' > "$case_dir/$CACHE/session-emulator-5554"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @7 Target 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER_KEEP=1
begin "distance: a session that did not take the setting back is dropped, here and in the cache, and opened anew"
status_is 0; value_is adb/sessions 2; value_is "$CACHE/session-emulator-5554" s2
has adb/settings '"waitForIdleTimeout":500'; lacks adb/settings "allowInvisibleElements"
gestures_are 1; gesture_line 1 540 1900 540 650; lacks adb/log "input swipe"
has adb/http-log "GET /session/s2/source"
verdict; helper_done

# In the full tree on the screen, in the plain read not there: nothing to swipe
# to by distance, and the line says so - not the same as no rows below the fold.
helper_case scroll-dist-on-full
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hlist @1 Target 1100)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: an element on the screen in the full tree only is said, and the search goes on as before"
status_is 0; count_is out.txt "· distance scroll: the full tree has the element on the screen" 1
gestures_are 1; gesture_line 1 540 1900 540 300
verdict; helper_done

helper_case scroll-dist-two
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:3000 Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @7 Target 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: of two equal matches below the fold, the nearer one"
status_is 0; gestures_are 1; gesture_line 1 540 1900 540 650
verdict; helper_done

helper_case scroll-dist-shown
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1100)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1 Target 1100)" Target:2450)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: an element on the screen needs no full read, whatever lies below"
status_is 0; gestures_are 0; full_reads_are 0; lacks out.txt "full tree"
verdict; helper_done

helper_case scroll-dist-budget
: > "$case_dir/adb/running"
for k in $(seq 1 80); do
  helper_screen "$case_dir/adb/helper-$k.xml" "$(hlist "@$(( 8 * k - 7 ))")"
  helper_screen "$case_dir/adb/helper-full-$k.xml" "$(hfull "$(hlist "@$(( 8 * k - 7 ))")" "Z $k:3900")"
done
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_SCROLL_BUDGET=2
begin "distance: swipes by distance are within the time of the search, and its miss is the usual one"
status_is 1; has out.txt "still moving after 2s of swiping down, 'Target' not found"
[ "$(grep -c '· full tree' "$case_dir/out.txt")" -ge 2 ] || no "fewer than two full reads"
verdict; helper_done

# The keyboard is closed first, and the screen read again: the full read comes
# after that read, not before it.
helper_case scroll-dist-keyboard
: > "$case_dir/adb/running"; : > "$case_dir/adb/keyboard"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @7 Target 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "distance: the full read comes after the keyboard is closed"
status_is 0; has out.txt "keyboard closed"; gestures_are 1; full_reads_are 1
[ "$(awk '/allowInvisibleElements":true/ {print n; exit} /source$/ {n++}' "$case_dir/adb/http-log")" = 2 ] \
  || no "the full read did not come after the second plain read"
verdict; helper_done

dev_case scroll-blind
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_flow "$case_dir/flow.json"
begin "scroll: a screen with no list still gets eight swipes down the middle"
status_is 1; has out.txt "searched 8 swipes down"; count_is adb/log "input swipe" 8; has out.txt "· search 8 swipes"
verdict

ios_case scroll-ios
tree "$case_dir/idb/desc-1.json" '{"type":"ScrollView","role_description":"scroll view","AXLabel":"","frame":{"x":0,"y":100,"width":402,"height":700}}' \
  '{"type":"StaticText","role_description":"text","AXLabel":"Row 1","frame":{"x":20,"y":200,"width":300,"height":40}}' \
  '{"type":"StaticText","role_description":"text","AXLabel":"Row 2","frame":{"x":20,"y":600,"width":300,"height":40}}'
tree "$case_dir/idb/desc-2.json" '{"type":"ScrollView","role_description":"scroll view","AXLabel":"","frame":{"x":0,"y":100,"width":402,"height":700}}' \
  '{"type":"StaticText","role_description":"text","AXLabel":"Target","frame":{"x":20,"y":400,"width":300,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_ios "$case_dir/flow.json"
begin "scroll: on iOS a search keeps the idb swipe of two fifths"
status_is 0; count_is idb/log "ui swipe" 1; has out.txt "· swipe idb"; lacks out.txt "went past the gesture"
count_is idb/log "--duration " 1
verdict

# ── the slow tail tunes itself (#229) ───────────────────────────────────────
# A run starts with the tail of #224, 300 ms. A read after a swipe the helper
# played that shows the list further than the finger went is a sign that the
# tail did not hold: the share of a distance swipe above 1, a list that went
# past the gesture, a lost line whose rows moved more than the finger - or,
# with no row in both reads, whose floor from the element is above x1.00. Two
# signs in a row in one flow and the tail takes half as long again - 450, 675,
# 1012 ms - and the run says so.
# tail_is <n> <ms> - the tail of the n-th gesture, the movement before the
# stay, takes this long.
tail_is(){ "$PY3" - "$case_dir/adb/actions" "$@" <<'PY' || no "the tail of gesture $1 does not take $2 ms"
import json, sys
a = json.loads(open(sys.argv[1]).read().splitlines()[int(sys.argv[2]) - 1])["actions"][0]["actions"]
assert [s["type"] for s in a][2:5] == ["pointerMove", "pointerMove", "pause"] and a[3]["duration"] == int(sys.argv[3]), a[3]
PY
}

# The element below the fold travels 2240 on the first swipe of 1600 (8260 to
# 6020, a share of 1.40 - inside the 0.5-1.5 of #116, so no line of its own)
# and 3520 on the second (to 2500, 2.20 - said and taken as 1, as before). The
# third gesture has the slower tail, and its length is still the distance left
# over 1: 1300.
helper_case tail-tune-step
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:8260)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hfull "$(hlist @9)" Target:6020)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @17)"
helper_screen "$case_dir/adb/helper-full-3.xml" "$(hfull "$(hlist @17)" Target:2500)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @23 Target 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "tail: two swipes in a row that ran on past the finger - the next gesture has a tail of 450 ms, said once"
status_is 0; gestures_are 3; tail_is 1 300; tail_is 2 300; tail_is 3 450; gesture_line 3 540 1900 540 600
count_is out.txt "· swipe tail: the list ran on past the finger twice in a row (x1.40, x2.20) - the tail now takes 450 ms (step 1 of 3)" 1
count_is out.txt "· swipe tail:" 1
count_is out.txt "· distance scroll ratio 2.20 out of range - using 1" 1; count_is out.txt "· distance scroll ratio" 1
verdict; helper_done

# One sign changes nothing, and the second need not come in the same step. The
# first search loses its element to a list that ran on: the rows both reads
# share moved 1600, x2.00 the 800 px swipe, and that share is the sign - not
# the floor beside it, x2.13. The way back still has the tail of 300 ms, and
# so has the first swipe of the second search. That search loses its element
# the same way, and its way back has the slower tail.
helper_case tail-tune-two-steps
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @13 Target 1100)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @1 Goal 1900)"
helper_screen "$case_dir/adb/helper-5.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-6.xml" "$(hlist @13 Goal 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }' '{ "do": "scrollToText", "value": "Goal", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "tail: one sign alone leaves 300 ms; the second, in the next step of the flow, slows the tail"
status_is 0; gestures_are 4; tail_is 2 300; tail_is 3 300; tail_is 4 450
count_is out.txt "· swipe tail: the list ran on past the finger twice in a row (x2.00, x2.00) - the tail now takes 450 ms (step 1 of 3)" 1
count_is out.txt ", x2.00 the 800 px swipe; the element left the list: at least 1700, x2.13" 2
count_is out.txt "· swipe tail:" 1
verdict; helper_done

# A swipe that held between two that ran on: 1.40, then 0.80 (9760 to 8480),
# then 1.40 again - the fourth gesture still has 300 ms. One more 1.40 right
# after it is the second in a row, and the fifth gesture has 450.
helper_case tail-tune-held
: > "$case_dir/adb/running"
k=0; for t in 12000 9760 8480 6240 4000; do k=$(( k + 1 ))
  helper_screen "$case_dir/adb/helper-$k.xml" "$(hlist "@$(( 8 * k - 7 ))")"
  helper_screen "$case_dir/adb/helper-full-$k.xml" "$(hfull "$(hlist "@$(( 8 * k - 7 ))")" "Target:$t")"
done
helper_screen "$case_dir/adb/helper-6.xml" "$(hlist @41 Target 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "tail: a swipe that held between two that ran on clears the count - 300 ms until two in a row"
status_is 0; gestures_are 5; tail_is 4 300; tail_is 5 450
count_is out.txt "(x1.40, x1.40) - the tail now takes 450 ms (step 1 of 3)" 1
count_is out.txt "· swipe tail:" 1; count_is out.txt "· distance scroll ratio" 0
verdict; helper_done

# A list that went past the gesture (#117), twice: after the distance swipe -
# the search goes back - and again after the first swipe forward, where it is
# only said. The swipe after that has the slower tail.
helper_case tail-tune-past
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:2450)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @25)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @5)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @15)"
helper_screen "$case_dir/adb/helper-5.xml" "$(hlist @19 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "tail: a list that went past the gesture twice in a row slows the tail"
status_is 0; gestures_are 4; count_is out.txt "swipe went past the gesture" 2; tail_is 3 300; tail_is 4 450
count_is out.txt "· swipe tail: the list ran on past the finger twice in a row (past the gesture, past the gesture) - the tail now takes 450 ms (step 1 of 3)" 1
verdict; helper_done

# Lost on the way into the band twice, with a way back between (#196). The
# two reads share no row, so the floor from the element is all there is to go
# by, and it counts: 1700 over a swipe of 800, then over the approach of 400.
# The second way back and the approach after it have the slower tail.
helper_case tail-tune-lost
: > "$case_dir/adb/running"
for k in 1 3 5; do
  helper_screen "$case_dir/adb/helper-$k.xml" "$(lbox "$(lrow Top 300)" "$(lrow Target 1900)")"
  helper_screen "$case_dir/adb/helper-$(( k + 1 )).xml" "$(lbox "$(lrow Other 300)")"
done
helper_screen "$case_dir/adb/helper-6.xml" "$(lbox "$(lrow Top 300)" "$(lrow Target 1700)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "tail: an element lost twice in a row with no row in both reads - the floor above x1.00 slows the tail"
status_is 0; gestures_are 5; tail_is 3 300; tail_is 4 450; tail_is 5 450; count_is out.txt "no row in both reads; the element left the list: at least 1700" 2
gesture_line 4 540 800 540 1200; gesture_line 5 540 1900 540 1700
count_is out.txt "· swipe tail: the list ran on past the finger twice in a row (x2.13, x4.25) - the tail now takes 450 ms (step 1 of 3)" 1
verdict; helper_done

# The same two losses, and rows in both reads that say the list moved less
# than the finger: 640 on the swipe of 800, 320 on the approach of 400, x0.80
# both times. The floor beside them is the same 1700, x2.13 and x4.25, and it
# does not count: the element left the tree, the list did not carry it out.
# The tail stays at 300 ms.
helper_case tail-tune-lost-rows
: > "$case_dir/adb/running"
for k in 1 3 5; do helper_screen "$case_dir/adb/helper-$k.xml" "$(lbox "$(lrow A 1100)" "$(lrow B 1500)" "$(lrow Target 1900)")"; done
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow A 460)" "$(lrow B 860)")"
helper_screen "$case_dir/adb/helper-4.xml" "$(lbox "$(lrow A 780)" "$(lrow B 1180)")"
helper_screen "$case_dir/adb/helper-6.xml" "$(lbox "$(lrow A 900)" "$(lrow B 1300)" "$(lrow Target 1700)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "tail: rows in both reads that moved less than the finger - a floor above x1.00 is no sign, twice in a row, and the tail stays 300 ms"
status_is 0; gestures_are 5; tail_is 4 300; tail_is 5 300; count_is out.txt "swipe tail" 0
count_is out.txt "moved -640 (2 rows in both reads), x0.80 the 800 px swipe; the element left the list: at least 1700, x2.13" 1
count_is out.txt "moved -320 (2 rows in both reads), x0.80 the 400 px swipe; the element left the list: at least 1700, x4.25" 1
verdict; helper_done

# The time belongs to the run. The first flow slows the tail, as in the first
# case here; the next flow in the same run directory starts with 450 ms and has
# nothing to say about it; a flow in a new run directory starts with 300.
helper_case tail-tune-run
: > "$case_dir/adb/running"; mkdir -p "$case_dir/run" "$case_dir/run-2"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" Target:8260)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hfull "$(hlist @9)" Target:6020)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @17)"
helper_screen "$case_dir/adb/helper-full-3.xml" "$(hfull "$(hlist @17)" Target:2500)"
helper_screen "$case_dir/adb/helper-4.xml" "$(hlist @23 Target 1300)"
for k in 5 7; do
  helper_screen "$case_dir/adb/helper-$k.xml" "$(hlist @1 Target 1900)"
  helper_screen "$case_dir/adb/helper-$(( k + 1 )).xml" "$(hlist @5 Target 1100)"
done
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
flow_file "$case_dir/near.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_RUN_DIR="$case_dir/run"
begin "tail: the slower tail holds for the next flow of the run, and a new run starts at 300 ms"
status_is 0; gestures_are 3; tail_is 3 450
run_helper flow "$case_dir/near.json" -- YUKTI_RUN_DIR="$case_dir/run"
status_is 0; gestures_are 4; tail_is 4 450; count_is out.txt "swipe tail" 0
run_helper flow "$case_dir/near.json" -- YUKTI_RUN_DIR="$case_dir/run-2"
status_is 0; gestures_are 5; tail_is 5 300
verdict; helper_done

# Two in a row are counted inside one flow. A flow that ended on one sign
# leaves nothing for the next flow of the run: there the first sign is the
# first again - its way back, the fourth gesture, has 300 ms - and the second
# slows the tail.
helper_case tail-tune-flows
: > "$case_dir/adb/running"; mkdir -p "$case_dir/run"
for k in 1 4 7; do
  helper_screen "$case_dir/adb/helper-$k.xml" "$(hlist @1 Target 1900)"
  helper_screen "$case_dir/adb/helper-$(( k + 1 )).xml" "$(hlist @9)"
  helper_screen "$case_dir/adb/helper-$(( k + 2 )).xml" "$(hlist @13 Target 1100)"
done
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
flow_file "$case_dir/twice.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }' '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_RUN_DIR="$case_dir/run"
begin "tail: a sign in one flow and a sign in the next are not two in a row"
status_is 0; gestures_are 2; count_is out.txt "· target lost after the swipe" 1; count_is out.txt "swipe tail" 0
run_helper flow "$case_dir/twice.json" -- YUKTI_RUN_DIR="$case_dir/run"
status_is 0; gestures_are 6; tail_is 4 300; tail_is 5 300; tail_is 6 450; count_is out.txt "· swipe tail:" 1
verdict; helper_done

# Ten signs in one search: the element below the fold travels 2240 on every
# swipe of 1600, from 25000 down to 2600. The second, the fourth and the sixth
# sign slow the tail - 450, 675, 1012 ms; the eighth says that the gesture does
# not hold; the tenth says nothing, and the tail stays at 1012.
helper_case tail-tune-ceiling
: > "$case_dir/adb/running"
for k in 1 2 3 4 5 6 7 8 9 10 11; do
  helper_screen "$case_dir/adb/helper-$k.xml" "$(hlist "@$(( 8 * k - 7 ))")"
  helper_screen "$case_dir/adb/helper-full-$k.xml" "$(hfull "$(hlist "@$(( 8 * k - 7 ))")" "Target:$(( 27240 - 2240 * k ))")"
done
helper_screen "$case_dir/adb/helper-12.xml" "$(hlist @89 Target 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "tail: three steps at most - 1012 ms, then one line that the gesture does not hold, and no more"
status_is 0; gestures_are 11; tail_is 2 300; tail_is 3 450; tail_is 4 450; tail_is 5 675; tail_is 6 675
tail_is 7 1012; tail_is 9 1012; tail_is 11 1012
count_is out.txt "· swipe tail: the list ran on past the finger twice in a row (x1.40, x1.40)" 3
count_is out.txt "the tail now takes 675 ms (step 2 of 3)" 1; count_is out.txt "the tail now takes 1012 ms (step 3 of 3)" 1
count_is out.txt "· swipe tail: 1012 ms and the list still runs on - the gesture does not hold on this device" 1
count_is out.txt "· swipe tail:" 4
verdict; helper_done

# Swipes the helper did not play are never counted. The first flow reads dumps
# and swipes through adb: its element is lost twice in a row to a list that
# moved 1600 on swipes of 800 and 400. Nothing is said about the tail, and the
# gesture of the next flow of the run, on the helper, has the tail of 300 ms.
helper_case tail-tune-adb
mkdir -p "$case_dir/run"
for k in 1 3; do
  screen "$case_dir/adb/dump-$k.xml" "$(dlist @1 Target 1900)"
  screen "$case_dir/adb/dump-$(( k + 1 )).xml" "$(dlist @9)"
done
screen "$case_dir/adb/dump-5.xml" "$(dlist @1 Target 1700)"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1 Target 1900)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @5 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER=0 YUKTI_RUN_DIR="$case_dir/run"
begin "tail: swipes on adb are never counted - two lost lines past the finger leave the tail alone"
status_is 0; count_is adb/log "input swipe" 4; file_absent adb/actions; count_is out.txt "swipe tail" 0
count_is out.txt ", x2.00 the 800 px swipe" 1; count_is out.txt ", x4.00 the 400 px swipe" 1
: > "$case_dir/adb/running"
run_helper flow "$case_dir/flow.json" -- YUKTI_RUN_DIR="$case_dir/run"
status_is 0; gestures_are 1; tail_is 1 300; count_is out.txt "swipe tail" 0
verdict; helper_done

# An element on the screen in every read that jumps over the band (#229): a
# tail of almost nothing does that on a phone, and none of the three signs
# above says a word - the element is never lost, and nothing goes past the
# gesture. It travels 1760 on each swipe of 800, x2.20: from 2050 below the
# band to 290 above it, and back. The second jump slows the tail, and the
# third swipe, 640 (x0.80), brings it in.
helper_case tail-tune-jump
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow A 1100)" "$(lrow Target 2050)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow Target 290)" "$(lrow B 1300)")"
helper_screen "$case_dir/adb/helper-3.xml" "$(lbox "$(lrow C 700)" "$(lrow Target 2050)")"
helper_screen "$case_dir/adb/helper-4.xml" "$(lbox "$(lrow C 700)" "$(lrow Target 1410)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "tail: an element in every read that jumps over the band twice in a row slows the tail"
status_is 0; gestures_are 3; tail_is 1 300; tail_is 2 300; tail_is 3 450
gesture_line 1 540 1100 540 300; gesture_line 2 540 1300 540 2100
count_is out.txt "· swipe tail: the list ran on past the finger twice in a row (x2.20, x2.20) - the tail now takes 450 ms (step 1 of 3)" 1
count_is out.txt "· swipe tail:" 1; count_is out.txt "target lost" 0; count_is out.txt "past the gesture" 0
verdict; helper_done

# A swipe that held between two jumps: the first search sees its element jump
# over the band (x2.20) and then come into it on 640 (x0.80); the second
# search, the next step, sees the same jump once more. That one is the first
# again, and no gesture of the flow has a slower tail.
helper_case tail-tune-jump-held
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow A 1100)" "$(lrow Target 2050)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow Target 290)" "$(lrow B 1300)")"
helper_screen "$case_dir/adb/helper-3.xml" "$(lbox "$(lrow Target 930)" "$(lrow B 1940)")"
helper_screen "$case_dir/adb/helper-4.xml" "$(lbox "$(lrow A 1100)" "$(lrow Goal 2050)")"
helper_screen "$case_dir/adb/helper-5.xml" "$(lbox "$(lrow Goal 290)" "$(lrow B 1300)")"
helper_screen "$case_dir/adb/helper-6.xml" "$(lbox "$(lrow Goal 930)" "$(lrow B 1940)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }' '{ "do": "scrollToText", "value": "Goal", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "tail: a jump, a swipe that held, and a jump again - no two in a row, the tail stays 300 ms"
status_is 0; gestures_are 4; tail_is 2 300; tail_is 3 300; tail_is 4 300; count_is out.txt "swipe tail" 0
verdict; helper_done

# Sideways the same: the element travels 922 on each swipe of 432, x2.13,
# from 972 right of the band to 50 left of it, and back.
helper_case tail-tune-jump-sideways
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hbox "$(htile A 324)" "$(htile Target 972)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(hbox "$(htile Target 50)" "$(htile E 756)")"
helper_screen "$case_dir/adb/helper-3.xml" "$(hbox "$(htile F 324)" "$(htile Target 972)")"
helper_screen "$case_dir/adb/helper-4.xml" "$(hbox "$(htile F 324)" "$(htile Target 540)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "right", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "tail: sideways, an element that jumps over the band twice in a row slows the tail"
status_is 0; gestures_are 3; tail_is 2 300; tail_is 3 450
count_is out.txt "· swipe tail: the list ran on past the finger twice in a row (x2.13, x2.13) - the tail now takes 450 ms (step 1 of 3)" 1
verdict; helper_done

# A move against the finger is no verdict, whatever its length: content that
# grew or was laid out anew. A jump of 1660 on a swipe of 800 (x2.07), then
# 400 the wrong way on the next 800 - 0.50 of the finger, a held if it went
# the way the finger did - and then 950 on a swipe of 400 (x2.37): the sign
# before the wrong way still waits, and this one is the second in a row.
helper_case tail-tune-jump-against
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow Target 290)" "$(lrow B 1300)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow A 1100)" "$(lrow Target 1950)")"
helper_screen "$case_dir/adb/helper-3.xml" "$(lbox "$(lrow C 700)" "$(lrow Target 2350)")"
helper_screen "$case_dir/adb/helper-4.xml" "$(lbox "$(lrow C 700)" "$(lrow Target 1400)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "tail: a move against the finger is no held - the sign before it and the one after are two in a row"
status_is 0; gestures_are 3
gesture_line 1 540 1300 540 2100; gesture_line 2 540 1950 540 1150; gesture_line 3 540 700 540 300
count_is out.txt "· swipe tail: the list ran on past the finger twice in a row (x2.07, x2.37) - the tail now takes 450 ms (step 1 of 3)" 1
verdict; helper_done

# Less than half the finger says nothing either way: a jump of 1860 on a swipe
# of 800 (x2.32), then 240 on the next (x0.30), then 910 on the third (x1.13)
# - the second sign in a row.
helper_case tail-tune-jump-small
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(lbox "$(lrow Target 290)" "$(lrow B 1300)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(lbox "$(lrow A 1100)" "$(lrow Target 2150)")"
helper_screen "$case_dir/adb/helper-3.xml" "$(lbox "$(lrow C 700)" "$(lrow Target 1910)")"
helper_screen "$case_dir/adb/helper-4.xml" "$(lbox "$(lrow D 900)" "$(lrow Target 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "tail: a move of less than half the finger leaves the sign before it waiting"
status_is 0; gestures_are 3
gesture_line 1 540 1300 540 2100; gesture_line 2 540 1100 540 300; gesture_line 3 540 1910 540 1110
count_is out.txt "· swipe tail: the list ran on past the finger twice in a row (x2.32, x1.13) - the tail now takes 450 ms (step 1 of 3)" 1
verdict; helper_done

# ── scrollToId: the same search, the element found by its id (#181) ─────────
# idify <xml> - the row labelled "Target" becomes a row with the id "target" and
# another label, so only a lookup by id can find it.
idify(){ printf '%s' "$1" | sed 's/text="Target" resource-id=""/text="Weigh in" resource-id="com.example:id\/target"/g'; }

helper_case scroll-id-far
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-3.xml" "$(idify "$(hlist @17 Target 1100)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }'
run_helper flow "$case_dir/flow.json"
begin "scrollToId: swipes a screen at a time, as scrollToText, until the id is in the band"
status_is 0; gestures_are 2; gesture_line 1 540 1900 540 300; gesture_line 2 540 1900 540 300
has out.txt "· search 2 swipes"
verdict; helper_done

helper_case scroll-id-dist
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(idify "$(hfull "$(hlist @1)" Target:2450)")"
helper_screen "$case_dir/adb/helper-2.xml" "$(idify "$(hlist @7 Target 1300)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }'
run_helper flow "$case_dir/flow.json"
begin "scrollToId: an id below the fold is swiped to by its distance, as a label is"
status_is 0; gestures_are 1; gesture_line 1 540 1900 540 650; full_reads_are 1
verdict; helper_done

# A row below the fold whose LABEL is the value is not the id: the distance goes
# to the lowest row, a screen-long swipe, not to that label.
helper_case scroll-id-dist-not-label
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" 'target:2450' 'R 15:3050')"
helper_screen "$case_dir/adb/helper-2.xml" "$(idify "$(hlist @9 Target 1100)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }'
run_helper flow "$case_dir/flow.json"
begin "scrollToId: a label below the fold that is the value is not swiped to by its distance, and the step prints no point"
! grep -qxE '[0-9]+ [0-9]+' "$case_dir/out.txt" || no "the step printed the point it found"
status_is 0; gestures_are 1; gesture_line 1 540 1900 540 300
verdict; helper_done

# The label is the id's word, and no element has the id: the label must not do.
helper_case scroll-id-not-label
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(hfull "$(hlist @1)" 'R 11:2250' 'R 15:3050')"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9 target 1100)"
helper_screen "$case_dir/adb/helper-full-2.xml" "$(hlist @9 target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "timeout": 1 }'
run_helper flow "$case_dir/flow.json"
begin "scrollToId: a row whose label is the value is not the element - the usual miss at the end, and the end lines are said (#218)"
has out.txt "results → "; has out.txt "screen reads: "
status_is 1; has out.txt "scrollToId: reached the end of the list going down and it did not grow for 1s, id 'target' is not in it"
verdict; helper_done

helper_case scroll-cli-point
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(idify "$(hlist @9 Target 1100)")"
helper_screen "$case_dir/adb/helper-full-1.xml" "$(idify "$(hlist @9 Target 1100)")"
run_helper scroll-to-id target
begin "scroll-to-id on the command line prints the point it found"
status_is 0; grep -qxE '[0-9]+ [0-9]+' "$case_dir/out.txt" || no "no point in the output"
verdict; helper_done

# The one row on the screen carries the value as its label, under another id:
# the last lookup after the swipes must not take it.
dev_case scroll-id-blind
screen "$case_dir/adb/dump-1.xml" "$(node TextView title target)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "scrollToId: a screen with no list gets the eight swipes, and the miss names the id"
status_is 1; has out.txt "scrollToId: no scrollable list on screen - searched 8 swipes down, id 'target' not found"
verdict

ios_case scroll-id-ios
tree "$case_dir/idb/desc-1.json" '{"type":"ScrollView","role_description":"scroll view","AXLabel":"","frame":{"x":0,"y":100,"width":402,"height":700}}' \
  '{"type":"StaticText","role_description":"text","AXLabel":"Row 1","frame":{"x":20,"y":200,"width":300,"height":40}}' \
  '{"type":"StaticText","role_description":"text","AXLabel":"target","frame":{"x":20,"y":600,"width":300,"height":40}}'
tree "$case_dir/idb/desc-2.json" '{"type":"ScrollView","role_description":"scroll view","AXLabel":"","frame":{"x":0,"y":100,"width":402,"height":700}}' \
  '{"type":"StaticText","role_description":"text","AXUniqueId":"target","AXLabel":"Weigh in","frame":{"x":20,"y":400,"width":300,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }'
run_ios "$case_dir/flow.json"
begin "scrollToId on iOS: the AXUniqueId is the id, a label with the same word is not"
status_is 0; count_is idb/log "ui swipe" 1
verdict

# iOS swipes move the finger at IOS_SWIPE_PT_S points a second (default 150):
# left to idb they often did not scroll, faster ones fling (see the engine). The
# fake idb has no screen size, so the 402x874 basis is used: a scroll down goes
# 201,611 -> 201,262, 349 points, 2.33 s.
ios_case scroll-ios-speed
tree "$case_dir/idb/desc-1.json" "$(itext name 100)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }'
run_ios "$case_dir/flow.json"
begin "scroll: on iOS a 349-point swipe takes 2.33 s at the default 150 points a second"
status_is 0; has idb/log "ui swipe --udid FAKE-UDID --duration 2.33 201 611 201 262"
verdict

ios_case scroll-ios-speed-env
tree "$case_dir/idb/desc-1.json" "$(itext name 100)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "up" }'
run_ios "$case_dir/flow.json" YUKTI_IOS_SWIPE_PT_S=349
begin "scroll: on iOS YUKTI_IOS_SWIPE_PT_S sets the speed - 349 points at 349 a second is 1 s"
status_is 0; has idb/log "ui swipe --udid FAKE-UDID --duration 1.00 201 393 201 742"
verdict

# Up starts in the middle band, not at 30%: a sticky header is a fixed number of
# points tall, and on a short screen 30% lies on it (iPhone SE: no move).
ios_case scroll-ios-up-start
tree "$case_dir/idb/desc-1.json" "$(itext name 100)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "up" }'
run_ios "$case_dir/flow.json" YUKTI_DEVICE_PT_W=375 YUKTI_DEVICE_PT_H=667
begin "scroll: on iOS up puts the finger down at 45% of the height - 300 on a 667-point screen, not 200"
status_is 0; has idb/log "187 300 187 566"; lacks idb/log "187 200 187"
verdict

ios_case scroll-ios-speed-floor
tree "$case_dir/idb/desc-1.json" "$(itext name 100)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }'
run_ios "$case_dir/flow.json" YUKTI_IOS_SWIPE_PT_S=5000
begin "scroll: on iOS a swipe never takes less than 0.3 s"
status_is 0; has idb/log "--duration 0.30 201 611 201 262"
verdict

ios_case scroll-ios-speed-bad
tree "$case_dir/idb/desc-1.json" "$(itext name 100)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }'
run_ios "$case_dir/flow.json" YUKTI_IOS_SWIPE_PT_S=fast
begin "scroll: on iOS a speed that is not a number stops the step and says so, nothing swiped"
status_is 1; has out.txt "YUKTI_IOS_SWIPE_PT_S must be a whole number of points a second above 0, with no leading zero, is 'fast'"
lacks idb/log "ui swipe"
verdict

# "00" passed the digit check and divided by zero: the swipe went out with no
# duration and the step passed. "007" read as 7 points a second (49.86 s).
ios_case scroll-ios-speed-zeros
tree "$case_dir/idb/desc-1.json" "$(itext name 100)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }'
run_ios "$case_dir/flow.json" YUKTI_IOS_SWIPE_PT_S=00
begin "scroll: on iOS a speed of 00 stops the step and says so, nothing swiped"
status_is 1; has out.txt "is '00'"; lacks idb/log "ui swipe"
verdict

ios_case scroll-ios-speed-leading-zero
tree "$case_dir/idb/desc-1.json" "$(itext name 100)"
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down" }'
run_ios "$case_dir/flow.json" YUKTI_IOS_SWIPE_PT_S=007
begin "scroll: on iOS a speed with a leading zero (007) stops the step and says so, nothing swiped"
status_is 1; has out.txt "is '007'"; lacks idb/log "ui swipe"
verdict

# ── a bar pinned over a list (#225) ─────────────────────────────────────────
# The list of dlist (y 200 to 2200 on the fake 1080x2400 screen) in a frame,
# and after it in the tree - drawn over it - a bar from y 1900 to the foot of
# the list that holds a button "save" (1950 to 2150) - a footer with its button
# inside it (the flat footer the app draws, the button next to the box, is
# pflat below). The band of a search ends at 2306 on this screen, so a row at
# 2100 is in the band unless the bar ends it.
# pframe <nodes> - the nodes inside a frame the size of the screen.
pframe(){ printf '<node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.example" content-desc="" scrollable="false" bounds="[0,0][1080,2400]">%s</node>' "$1"; }
# pbar [bounds] [inner] - the bar, by default at [0,1900][1080,2200] with the
# button; the inner node may be given instead (empty: a plain shape).
PBTN='<node index="0" text="Save" resource-id="com.example:id/save" class="android.widget.Button" package="com.example" content-desc="" clickable="true" scrollable="false" bounds="[40,1950][1040,2150]" />'
pbar(){ printf '<node index="0" text="" resource-id="com.example:id/save-bar" class="android.view.ViewGroup" package="com.example" content-desc="" clickable="false" scrollable="false" bounds="%s">%s</node>' "${1:-[0,1900][1080,2200]}" "${2-$PBTN}"; }

dev_case pin-search
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar)")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(idify "$(dlist B Target 1300)")$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: scrollToId swipes an id under a bar pinned over the list until it stands above the bar, and the tap goes to it"
status_is 0; count_is adb/log "input swipe" 1; has out.txt "· search 1 swipes"
has out.txt "a bar is pinned over the list from y 1900 - the band ends there"
has adb/log "input tap 540 1300"; lacks adb/log "input tap 540 2100"
verdict

# The visible part of the list ends at the bar: the swipe is drawn on 200 to
# 1900, from the row at 1300 (64% of the way) 40% of that part up. Without the
# bar it is the line of a list from 200 to 2200, 1500 to 700, as scroll-dump.
dev_case pin-search-text
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(dlist A Target 2100)$(pbar)")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(dlist B Target 1300)$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: scrollToText swipes as well, on the part of the list above the bar"
status_is 0; count_is adb/log "input swipe" 1; has out.txt "· search 1 swipes"
has adb/log "input swipe 540 1300 540 620 510"
verdict

dev_case pin-tap-covered
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: tapId on Android on a point under the bar fails as covered, by the button's id, nothing tapped"
status_is 1; has out.txt "'target' at 540,2100 is covered by save - not tapped"; lacks adb/log "input tap"
verdict

dev_case pin-tap-text-covered
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(dlist A Target 2100)$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Target", "index": 0 }'
run_flow "$case_dir/flow.json"
begin "pinned bar: tapText on Android (index, no scroll) on a point under the bar fails as covered"
status_is 1; has out.txt "'Target' at 540,2100 is covered by save - not tapped"; lacks adb/log "input tap"
verdict

dev_case pin-tap-bar-itself
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "save" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: the bar's own button is not covered by its bar"
status_is 0; has adb/log "input tap 540 2050"; lacks out.txt "covered"
verdict

dev_case pin-assert-under
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: assertId on an id under the bar does not pass as on the screen"
status_is 1; has out.txt "assert FAILED: 'target' at 540,2100 is covered by save - a bar pinned over its list"
verdict

dev_case pin-assert-above
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 1300)")$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: assertId on an id above the bar passes, as before"
status_is 0; has out.txt "assert id: 'target' on screen at 540 1300"
verdict

# Screens with no bar over the list: the search and the tap as before.
dev_case pin-none
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: no bar - the same id is in the band, 0 swipes, and tapped, as before"
status_is 0; lacks adb/log "input swipe"; has out.txt "· search 0 swipes"; has adb/log "input tap 540 2100"
lacks out.txt "pinned"
verdict

# A footer laid out below the list, not over it: the list ends at 1900.
dev_case pin-footer-below
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 1700)" | sed 's/\[0,200\]\[1080,2200\]/[0,200][1080,1900]/')$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: a footer below the list is no bar over it - 0 swipes, the tap goes"
status_is 0; lacks adb/log "input swipe"; has adb/log "input tap 540 1700"; lacks out.txt "pinned"
verdict

# A plain shape over the foot of the list (a fade) holds nothing to touch or read.
dev_case pin-fade
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar '[0,1900][1080,2200]' '')")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: a plain shape over the foot of the list is no bar - 0 swipes, the tap goes"
status_is 0; lacks adb/log "input swipe"; has adb/log "input tap 540 2100"; lacks out.txt "covered"
verdict

# A narrow button over the foot of the list ends the band in its own column
# only: a target elsewhere is in the band as before.
dev_case pin-narrow
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar '[880,1900][1040,2200]' '<node index="0" text="" resource-id="com.example:id/fab" class="android.widget.Button" package="com.example" content-desc="Add" clickable="true" scrollable="false" bounds="[880,1900][1040,2200]" />')")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: a narrow button over the list leaves the other columns alone - 0 swipes, the tap goes"
status_is 0; lacks adb/log "input swipe"; has adb/log "input tap 540 2100"
verdict

# A tab bar laid out below the list (from 2200), with its middle button raised
# into the last rows of the list (from 2100): the band ends there in that column,
# and a tap under the button goes to the button.
PTABS='<node index="0" text="" resource-id="com.example:id/tabs" class="android.view.ViewGroup" package="com.example" content-desc="" clickable="false" scrollable="false" bounds="[0,2200][1080,2400]"><node index="0" text="Home" resource-id="com.example:id/tab-home" class="android.widget.Button" package="com.example" content-desc="" clickable="true" scrollable="false" bounds="[0,2210][432,2390]" /><node index="0" text="" resource-id="com.example:id/tab-mid" class="android.widget.Button" package="com.example" content-desc="Add" clickable="true" scrollable="false" bounds="[432,2100][648,2390]" /></node>'
dev_case pin-raised-tab
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$PTABS")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(idify "$(dlist B Target 1300)")$PTABS")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: a raised tab over the list's last rows - the search swipes the id above it, and the tap goes to the id"
status_is 0; count_is adb/log "input swipe" 1; has out.txt "a bar is pinned over the list from y 2100"
has adb/log "input tap 540 1300"; lacks adb/log "input tap 540 2100"
verdict

dev_case pin-raised-tab-tap
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$PTABS")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: tapId under a raised tab fails as covered by the tab, nothing tapped"
status_is 1; has out.txt "'target' at 540,2100 is covered by tab-mid - not tapped"; lacks adb/log "input tap"
verdict

# "edges":"clear" keeps its margin from the band's edge, and the bar only ends
# the band: the band of this screen (164 to 2306) has a margin of 428, so the
# clear band ends at 1878, or at the top of a bar that starts above that. The
# margin is not taken off the bar's top as well (#238). It was: an id had to stand
# above 1900 - 428 = 1472, so at 1500, 400 px above the bar, it was swiped once
# more, and where the list had ended the step failed as not clear.
dev_case pin-clear
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 1500)")$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: with edges clear an id above the bar and clear of the band's edge is clear - 0 swipes, also where the list has ended"
status_is 0; lacks adb/log "input swipe"; has out.txt "a bar is pinned over the list from y 1900"
verdict

# The screen of #238: a tab bar below the list with its middle button
# raised 100 px into the last rows, and a row in full view at 1700, the list at
# its end. The raised button is a bar in the row's column, from 2100; the clear
# band still ends at 1878, not at 2100 - 428 = 1672.
dev_case pin-clear-raised-tab
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 1700)")$PTABS")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "edges": "clear" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: with edges clear a row in full view above a raised tab is clear at the end of the list - 0 swipes, tapped"
status_is 0; lacks adb/log "input swipe"; has adb/log "input tap 540 1700"; lacks out.txt "cannot be moved clear"
verdict

# The bar still ends the band with edges clear: a row whose centre is under the
# raised tab is swiped above it, and stands clear of the band's edge after that.
dev_case pin-clear-raised-tab-under
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$PTABS")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(idify "$(dlist B Target 1900)")$PTABS")"
screen "$case_dir/adb/dump-3.xml" "$(pframe "$(idify "$(dlist C Target 1700)")$PTABS")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: with edges clear an id under a raised tab is swiped above it and clear of the band's edge - 2 swipes"
status_is 0; count_is adb/log "input swipe" 2; has out.txt "a bar is pinned over the list from y 2100"
verdict

# A bar that starts above the end of the clear band (from 1700, the clear band
# to 1878) ends it: at 1700 the id's centre is at the bar's top and is swiped,
# at 1500 it is clear.
dev_case pin-clear-tall-bar
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 1700)")$(pbar '[0,1700][1080,2200]')")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(idify "$(dlist B Target 1500)")$(pbar '[0,1700][1080,2200]')")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: with edges clear a bar that starts above the clear band's end ends it - the id is swiped above the bar, once"
status_is 0; count_is adb/log "input swipe" 1; has out.txt "a bar is pinned over the list from y 1700"
verdict

dev_case pin-clear-none
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 1500)")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: with edges clear and no bar, 1500 is clear as before - 0 swipes"
status_is 0; lacks adb/log "input swipe"
verdict

# ── an element outside the list that holds it (#264) ────────────────────────
# A bottom sheet over a page: the page has a list of its own (200 to 2200), the
# sheet's list starts at 1000, under the head of the sheet. A row scrolled out of
# the sheet's list stays in the tree with a frame outside that list. Its
# centre is in the band of the screen, and on main it passed with 0 swipes and
# the tap went to the head of the sheet.
# osheet <list foot> <target top> <target foot> [prefix] - the page and the sheet.
osheet(){ printf '%s<node index="0" text="" resource-id="com.example:id/sheet-list" class="android.widget.ScrollView" package="com.example" content-desc="" scrollable="true" bounds="[0,1000][1080,%s]">' "$(dlist P)" "$1"
  printf '<node index="0" text="Weigh in" resource-id="com.example:id/target" class="android.widget.Button" package="com.example" content-desc="" clickable="true" scrollable="false" bounds="[40,%s][1040,%s]" />' "$2" "$3"
  printf '<node index="0" text="%s 1" resource-id="" class="android.widget.TextView" package="com.example" content-desc="" scrollable="false" bounds="[40,1300][1040,1400]" /><node index="0" text="%s 2" resource-id="" class="android.widget.TextView" package="com.example" content-desc="" scrollable="false" bounds="[40,1600][1040,1700]" /></node>' "${4:-S}" "${4:-S}"; }
# nested <inner top> <inner foot> <target top> <target foot> - a list inside the
# page's list (200 to 2200), and the target in the inner one.
nested(){ printf '<node index="0" text="" resource-id="com.example:id/page" class="android.widget.ScrollView" package="com.example" content-desc="" scrollable="true" bounds="[0,200][1080,2200]">'
  printf '<node index="0" text="" resource-id="com.example:id/inner" class="android.widget.ScrollView" package="com.example" content-desc="" scrollable="true" bounds="[0,%s][1080,%s]">' "$1" "$2"
  printf '<node index="0" text="Weigh in" resource-id="com.example:id/target" class="android.widget.Button" package="com.example" content-desc="" clickable="true" scrollable="false" bounds="[40,%s][1040,%s]" />' "$3" "$4"
  printf '<node index="0" text="I 1" resource-id="" class="android.widget.TextView" package="com.example" content-desc="" scrollable="false" bounds="[40,1300][1040,1400]" /></node></node>'; }

dev_case out-above
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 992 1000)")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(osheet 2200 1100 1200 T)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "up" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: scrollToId brings an id above the top of its list into it, by a swipe inside that list and not the page's, and the tap goes to it"
status_is 0; count_is adb/log "input swipe" 1; has adb/log "input swipe 540 1350 540 1830 "
has out.txt "the target is at y 996, outside its list, which shows y 1000..2200"
has adb/log "input tap 540 1150"; lacks adb/log "input tap 540 996"
verdict

# The direction of the step does not matter once the element is seen.
dev_case out-below
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 1800 1800 1900)")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(osheet 1800 1450 1550 T)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "up" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: an id below the foot of its list is swiped up into it, and the tap goes to it"
status_is 0; count_is adb/log "input swipe" 1; has adb/log "input swipe 540 1650 540 1330 "
has out.txt "the target is at y 1850, outside its list, which shows y 1000..1800"
has adb/log "input tap 540 1500"; lacks adb/log "input tap 540 1850"
verdict

dev_case out-ended
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 992 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "up" }'
run_flow "$case_dir/flow.json"
begin "out of the list: a list that does not move leaves the id outside, and the step fails and says so"
status_is 1; has out.txt "scrollToId: id 'target' is at 540 996, outside the visible part of its list, and the swipes did not bring it in"
verdict

dev_case out-ended-clear
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 992 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "up", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "out of the list: with edges clear the same id is not clear, judged by its own list and not by the page's"
status_is 1; has out.txt "lies wholly above the visible part of the list, which starts at y 1000"
verdict

dev_case out-tap
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 992 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: tapId on an id above its list fails with the reason, nothing tapped"
status_is 1; has out.txt "'target' at 540,996 is covered by the edge of its list, which starts at y 1000 - not tapped"; lacks adb/log "input tap"
verdict

dev_case out-tap-below
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 1800 1800 1900)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: tapId on an id below its list fails with the reason, nothing tapped"
status_is 1; has out.txt "'target' at 540,1850 is covered by the edge of its list, which ends at y 1800 - not tapped"; lacks adb/log "input tap"
verdict

dev_case out-tap-text
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 992 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Weigh in" }'
run_flow "$case_dir/flow.json"
begin "out of the list: tapText whose search could not bring the label in does not tap beside the list"
status_is 1; has out.txt "'Weigh in' at 540,996 is covered by the edge of its list"; lacks adb/log "input tap"
verdict

# A row cut by the edge with its centre inside the list: on the screen, as before.
dev_case out-cut-row
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 950 1050)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "up" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: a row cut by the edge, its centre on the first line of the list, is on the screen - 0 swipes, tapped"
status_is 0; lacks adb/log "input swipe"; has adb/log "input tap 540 1000"; lacks out.txt "outside its list"
verdict

# assertId is not changed by #264: it asks about bars only.
dev_case out-assert
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 992 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: assertId answers as before #264"
status_is 0; has out.txt "assert id: 'target' on screen at 540 996"
verdict

# The frame can be a few hundred pixels high: the whole row lies above the list.
dev_case out-tall
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 700 1000)")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(osheet 2200 1100 1200 T)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "down" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: a frame 300 high above the list is brought in too, with direction down"
status_is 0; count_is adb/log "input swipe" 1; has out.txt "the target is at y 850, outside its list, which shows y 1000..2200"; has adb/log "input tap 540 1150"
verdict

# The first line below the list is outside it: the centre is on y 1800.
dev_case out-foot-line
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 1800 1750 1850)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: tapId with the centre on the foot line of the list fails, nothing tapped"
status_is 1; has out.txt "'target' at 540,1800 is covered by the edge of its list, which ends at y 1800 - not tapped"; lacks adb/log "input tap"
verdict

dev_case out-foot-line-scroll
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 1800 1750 1850)")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(osheet 1800 1450 1550 T)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "down" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: scrollToId with the centre on the foot line of the list swipes it in"
status_is 0; count_is adb/log "input swipe" 1; has out.txt "the target is at y 1800, outside its list, which shows y 1000..1800"; has adb/log "input tap 540 1500"
verdict

# A list inside a list: the element has to be inside both.
dev_case out-nested-inner
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(nested 1000 1800 1800 1900)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: below the foot of the inner list and inside the page's, the tap fails by the inner list"
status_is 1; has out.txt "is covered by the edge of its list, which ends at y 1800"; lacks adb/log "input tap"
verdict

dev_case out-nested-outer
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(nested 1000 2380 2210 2300)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: inside the inner list and below the foot of the page's, the tap fails by the page's list"
status_is 1; has out.txt "is covered by the edge of its list, which ends at y 2200"; lacks adb/log "input tap"
verdict

# The last read, after the time of the search is over, judges the list as well.
# One swipe or two fit in the second, by the speed of the machine: not counted.
dev_case out-late
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 992 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "up" }'
run_flow "$case_dir/flow.json" YUKTI_SCROLL_BUDGET=1
begin "out of the list: the time of the search runs out with the id outside its list, and the step fails and says so"
status_is 1; has adb/log "input swipe"; has out.txt "outside the visible part of its list, and the swipes did not bring it in"
verdict

dev_case out-optional
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 700 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "optionalTapText", "value": "Weigh in" }' '{ "do": "assertId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "out of the list: optionalTapText leaves a label above its list alone and the flow goes on"
status_is 0; has out.txt "optional 'Weigh in' is covered by the edge of its list"; lacks adb/log "input tap"
verdict

dev_case out-dismiss
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 700 1000 | sed 's/text="Weigh in"/text="Not now"/')")"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_flow "$case_dir/flow.json"
begin "out of the list: dismiss leaves a label above its list alone"
status_is 0; has out.txt "is covered by the edge of its list"; lacks adb/log "input tap"
verdict

dev_case out-swipe
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(osheet 2200 700 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "target", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "out of the list: swipeId from an id above its list fails with the reason, nothing swiped"
status_is 1; has out.txt "is covered by the edge of its list, which starts at y 1000 - not swiped"; lacks adb/log "input swipe"
verdict

# The id that is the query exactly outranks a clickable child whose id begins
# with it. The card stands from 1660 to 2180 at the end of the list, with a
# raised tab over its lower part; its first row is clickable and its id begins
# with the card's. The row's centre (1710) is clear, the card's (1920) is not:
# the clear band of this screen ends at 1878.
# At 6 for the card's own id the row won (5 + 1 + 1), the search stopped at it
# with 0 swipes and the rest of the card stayed under the tab bar.
PCARD='<node index="0" text="" resource-id="com.example:id/list" class="android.widget.ScrollView" package="com.example" content-desc="" scrollable="true" bounds="[0,200][1080,2180]"><node index="0" text="" resource-id="com.example:id/card" class="android.view.ViewGroup" package="com.example" content-desc="" clickable="false" focusable="false" scrollable="false" bounds="[0,1660][1080,2180]"><node index="0" text="" resource-id="com.example:id/card-source" class="android.view.ViewGroup" package="com.example" content-desc="Refresh" clickable="true" focusable="true" scrollable="false" bounds="[0,1680][1080,1740]" /></node></node>'
dev_case exact-id-card
screen "$case_dir/adb/dump-1.xml" "$(pframe "$PCARD$PTABS")"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "card" }'
run_flow "$case_dir/flow.json"
begin "tapText: the id that is the query exactly outranks a clickable child whose id begins with it"
status_is 0; has adb/log "input tap 540 1920"; lacks adb/log "input tap 540 1710"
verdict

dev_case exact-id-card-clear
screen "$case_dir/adb/dump-1.xml" "$(pframe "$PCARD$PTABS")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "card", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "scrollToText with edges clear: the card named by its id is searched, not its first row - not clear, swiped"
status_is 1; has out.txt "'card' is at the end of the list and cannot be moved clear"; has out.txt "it is at 540 1920"
verdict

# A label that is the query still beats a container whose id is the query: the
# Home tab inside a screen with id "home". With 20 for the exact id the tap went
# to the middle of the screen and the step passed.
dev_case exact-id-label-wins
screen "$case_dir/adb/dump-1.xml" '<node index="0" text="" resource-id="com.example:id/home" class="android.view.ViewGroup" package="com.example" content-desc="" clickable="false" focusable="false" scrollable="false" bounds="[0,200][1080,2400]"><node index="0" text="Home" resource-id="com.example:id/tab-home" class="android.widget.Button" package="com.example" content-desc="" clickable="true" focusable="true" scrollable="false" bounds="[0,2210][432,2390]" /></node>'
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Home" }'
run_flow "$case_dir/flow.json"
begin "tapText: the tab labelled Home beats the screen whose id is home"
status_is 0; has adb/log "input tap 216 2300"; lacks adb/log "input tap 540 1300"
verdict

# A text field whose id holds the query keeps its rank against a button whose
# label holds it, filled in or not, as before #243.
dev_case field-over-button
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(node EditText email-input ada@example.com)$(node Button email-save 'Save email')")"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "email" }'
run_flow "$case_dir/flow.json"
begin "tapText: a text field whose id holds the query beats a button whose label holds it"
status_is 0; has adb/log "input tap 540 1280"; lacks adb/log "input tap 540 1560"
verdict

# The helper's tree is read the same way.
helper_case pin-helper
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(idify "$(hlist A Target 2100)")" '<android.view.ViewGroup index="0" package="com.example" class="android.view.ViewGroup" text="" resource-id="com.example:id/save-bar" bounds="[0,1900][1080,2200]" displayed="true"><android.widget.Button index="0" package="com.example" class="android.widget.Button" text="Save" resource-id="com.example:id/save" clickable="true" bounds="[40,1950][1040,2150]" displayed="true" /></android.view.ViewGroup>'
helper_screen "$case_dir/adb/helper-2.xml" "$(idify "$(hlist B Target 1300)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }'
run_helper flow "$case_dir/flow.json"
begin "pinned bar: with the helper's tree the search swipes too"
status_is 0; gestures_are 1; has out.txt "a bar is pinned over the list from y 1900"
verdict; helper_done

# The footer the app draws (saved trees of a form, 1080x2400): the list runs to
# the foot of the screen, the footer is an empty box from 2114 down, and the
# button is the box's NEXT sibling, not inside it, and stops at 2284 - short of
# the band's lower edge (2306). The toggle is at x 977, the box is the bar.
# pn <id> <text> <class> <clickable> <scrollable> <bounds> [inner] - one node.
pn(){ printf '<node index="0" text="%s" resource-id="%s" class="%s" package="com.example" content-desc="" checkable="false" checked="false" clickable="%s" scrollable="%s" bounds="%s">%s</node>' "$2" "${1:+com.example:id/$1}" "$3" "$4" "$5" "$6" "${7:-}"; }
# pform <y> - the list with a toggle "target" centred at y.
pform(){ pn list "" android.widget.ScrollView false true '[0,245][1080,2400]' "$(pn "" Name android.widget.TextView false false '[42,400][1038,460]')$(pn target "" android.widget.Switch true false "[916,$(( $1 - 35 ))][1038,$(( $1 + 35 ))]")"; }
PBOX="$(pn "" "" android.view.ViewGroup false false '[0,2114][1080,2400]')"
PSAVE="$(pn save "" android.widget.Button true false '[53,2169][1028,2284]' "$(pn save-label Save android.widget.TextView false false '[461,2200][688,2253]')")"
pflat(){ pframe "$(pform "$1")$PBOX$PSAVE"; }

dev_case pin-flat-search
screen "$case_dir/adb/dump-1.xml" "$(pflat 2226)"
screen "$case_dir/adb/dump-2.xml" "$(pflat 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar, flat footer: scrollToId swipes a toggle under the footer above its box, and the tap goes to the toggle"
status_is 0; count_is adb/log "input swipe" 1; has out.txt "· search 1 swipes"
has out.txt "a bar is pinned over the list from y 2114 - the band ends there"
has adb/log "input tap 977 1300"; lacks adb/log "input tap 977 2226"
verdict

# The swipe is drawn on the part of the list above the box (245 to 2114): from
# 1553, not from a point of the list under the footer.
dev_case pin-flat-swipe-line
screen "$case_dir/adb/dump-1.xml" "$(pflat 2226)"
screen "$case_dir/adb/dump-2.xml" "$(pflat 1300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar, flat footer: the swipe starts above the footer's box"
status_is 0; has adb/log "input swipe 540 1553 540 806 560"
verdict

dev_case pin-flat-tap
screen "$case_dir/adb/dump-1.xml" "$(pflat 2226)"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar, flat footer: tapId under the button fails as covered by the button, nothing tapped"
status_is 1; has out.txt "'target' at 977,2226 is covered by save - not tapped"; lacks adb/log "input tap"
verdict

# Between the box's top (2114) and the button's (2169): the box is painted, the
# bar starts at it. Nothing there has an id, so the box is named by its class.
dev_case pin-flat-gap
screen "$case_dir/adb/dump-1.xml" "$(pflat 2140)"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar, flat footer: a point in the box above the button is covered as well"
status_is 1; has out.txt "'target' at 977,2140 is covered by ViewGroup (no id) - not tapped"; lacks adb/log "input tap"
verdict

dev_case pin-flat-assert
screen "$case_dir/adb/dump-1.xml" "$(pflat 2226)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar, flat footer: assertId on the toggle under the footer does not pass"
status_is 1; has out.txt "assert FAILED: 'target' at 977,2226 is covered by save - a bar pinned over its list"
verdict

dev_case pin-flat-assert-state
screen "$case_dir/adb/dump-1.xml" "$(pflat 2226)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "target", "checked": false }'
run_flow "$case_dir/flow.json"
begin "pinned bar, flat footer: assertId with a state on the toggle under the footer does not pass either"
status_is 1; has out.txt "assert FAILED: 'target' at 977,2226 is covered by save - a bar pinned over its list"
verdict

dev_case pin-flat-above
screen "$case_dir/adb/dump-1.xml" "$(pflat 2060)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }' '{ "do": "assertId", "value": "target" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar, flat footer: a toggle above the box - 0 swipes, assertId passes, the tap goes"
status_is 0; lacks adb/log "input swipe"; has out.txt "assert id: 'target' on screen at 977 2060"; has adb/log "input tap 977 2060"
verdict

# An empty box with nothing drawn inside it after it is a plain shape (a fade):
# a header drawn after it, outside its frame, does not fill it.
dev_case pin-flat-fade
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pform 2226)$PBOX$(pn header Title android.widget.TextView false false '[0,0][1080,240]')")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar, flat footer: an empty box with nothing in its frame is no bar - 0 swipes, the tap goes"
status_is 0; lacks adb/log "input swipe"; has adb/log "input tap 977 2226"; lacks out.txt "pinned"; lacks out.txt "covered"
verdict

dev_case pin-search-up
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar)")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$(idify "$(dlist B Target 1300)")$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "up" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: scrollToId up swipes an id under the bar above it as well"
status_is 0; count_is adb/log "input swipe" 1; has out.txt "a bar is pinned over the list from y 1900"
has adb/log "input tap 540 1300"
verdict

# A strip that scrolls sideways inside the page, and the next card of the page
# drawn 10 px over its foot: the card scrolls with the page that holds both, it
# is no bar over the strip. With edges clear the id in the middle of the band is
# clear, as before.
PSTRIP="$(pn page "" android.widget.ScrollView false true '[0,200][1080,2200]' "$(pn strip "" android.widget.HorizontalScrollView false true '[0,1000][1080,1300]' "$(pn target "Weigh in" android.widget.Button true false '[100,1100][400,1200]')")$(pn card "" android.view.ViewGroup false false '[0,1290][1080,2000]' "$(pn "" Next android.widget.TextView false false '[40,1400][1040,1500]')")")"
dev_case pin-strip-clear
screen "$case_dir/adb/dump-1.xml" "$(pframe "$PSTRIP")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "edges": "clear" }' '{ "do": "tapId", "value": "target" }' '{ "do": "assertId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: a card of the page over the foot of a strip inside it is no bar - edges clear, 0 swipes, tapped, assertId passes"
status_is 0; lacks adb/log "input swipe"; has adb/log "input tap 250 1150"; lacks out.txt "pinned"
verdict

# The end of the list: the list does not move and the id stays under the bar.
dev_case pin-end-under
for i in 1 2 3 4 5 6; do screen "$case_dir/adb/dump-$i.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar)")"; done
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: at the end of the list the id stays under the bar - scrollToId fails and says so"
status_is 1; has out.txt "scrollToId: id 'target' is at 540 2100, under a bar pinned over its list, and the swipes did not bring it above the bar"
verdict

dev_case pin-end-under-tap
for i in 1 2 3 4 5 6; do screen "$case_dir/adb/dump-$i.xml" "$(pframe "$(dlist A Target 2100)$(pbar)")"; done
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: tapText that searches and ends under the bar fails as covered, nothing tapped"
status_is 1; has out.txt "'Target' at 540,2100 is covered by save - not tapped"; lacks adb/log "input tap"
verdict

# assertId asks whether the element is seen: a row as wide as the list whose
# centre is under a raised tab a fifth as wide is; a button narrower than the
# tab, under it, is not.
dev_case pin-assert-wide-tab
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$PTABS")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: assertId on a wide row whose centre is under a narrow raised tab passes"
status_is 0; has out.txt "assert id: 'target' on screen at 540 2100"; lacks out.txt "covered"
verdict

dev_case pin-assert-small-tab
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pn list "" android.widget.ScrollView false true '[0,200][1080,2200]' "$(pn target "" android.widget.Button true false '[460,2050][620,2150]')")$PTABS")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: assertId on a button narrower than the raised tab over it does not pass"
status_is 1; has out.txt "assert FAILED: 'target' at 540,2100 is covered by tab-mid - a bar pinned over its list"
verdict

dev_case pin-optional-under
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(dlist A Target 2100)$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "optionalTapText", "value": "Target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: optionalTapText under the bar is not tapped, says covered, and the flow goes on"
status_is 0; has out.txt "optional 'Target' is covered by save - not tapped"; lacks adb/log "input tap"
verdict

dev_case pin-swipe-id-under
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "target", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: swipeId on a row under the bar fails as covered, nothing swiped"
status_is 1; has out.txt "'target' at 840,2100 is covered by save - not swiped"; lacks adb/log "input swipe"
verdict

dev_case pin-swipe-text-under
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(dlist A Target 2100)$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeText", "value": "Target", "direction": "up" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: swipeText on a row under the bar fails as covered, nothing swiped"
status_is 1; has out.txt "'Target' at 540,2130 is covered by save - not swiped"; lacks adb/log "input swipe"
verdict

dev_case pin-dismiss-under
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(dlist A "Not now" 2100)$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "pinned bar: dismiss leaves a label under the bar alone, as covered"
status_is 0; has out.txt "dismiss: 'Not now' is covered by save - not a pop-up, left alone"; lacks adb/log "input tap"
verdict

# The label of dismiss is the whole text (#230) in the hit test as well: the
# bar's button "Later on", whose centre is the point, is not the label "Later".
dev_case pin-dismiss-label
dcfg '[]'
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(dlist A Later 2100)$(pbar '[0,1900][1080,2200]' "$(pn later-on "Later on" android.widget.Button true false '[40,2000][1040,2200]')")")"
flow_file "$case_dir/flow.json" '{ "do": "dismiss" }'
run_dismiss
begin "pinned bar: dismiss on 'Later' under a bar whose button says 'Later on' - covered, not tapped"
status_is 0; has out.txt "dismiss: 'Later' is covered by later-on - not a pop-up, left alone"; lacks adb/log "input tap"
verdict

# The target is the node whose centre is the point: a button of the bar with the
# same id, around the row, holds the point too, and is not taken for the row
# the lookup chose (it keeps the element inside another's frame).
dev_case pin-tap-id-twin
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(dlist A Target 2100)")$(pbar '[0,1900][1080,2200]' "$(pn target Save android.widget.Button true false '[40,1950][1040,2150]')")")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "pinned bar: tapId on the row under a bar whose button has the same id - the row is the target, covered"
status_is 1; has out.txt "'target' at 540,2100 is covered by target - not tapped"; lacks adb/log "input tap"
verdict

# A bottom sheet open over a page, each with a list of its own (the geometry of
# a saved tree of a form with its select sheet open, 1080x2400): the page's list
# [0,245][1080,2400], the sheet from 514 drawn after it, the sheet's list
# [0,719][1080,2126]. A search for a row not on the screen yet has no element to
# go by, so it picks the list itself. The sheet is a bar over the page, and the
# page's frame is the largest: taken by frame, the search swiped the strip of
# the page above the sheet (540 430 -> 540 323), where on a device the touch
# lands on the sheet's backdrop. The fake adb gives the next screen after any
# swipe, so the status alone passes either way: the line of the swipe is what
# tells. psheet <top> <list bounds> <row> <row> <row> - the sheet with a title, a
# list of three rows 131 high and a button.
psheet(){ pn sheet "" android.view.ViewGroup false false "[0,$1][1080,2400]" "$(pn "" Relationship android.widget.TextView false false "[42,$(( $1 + 86 ))][1038,$(( $1 + 146 ))]")$(pn options "" android.widget.ScrollView false true "$2" "$(pn "" "$3" android.widget.TextView false false '[45,986][1035,1117]')$(pn "" "$4" android.widget.TextView false false '[45,1118][1035,1249]')$(pn "" "$5" android.widget.TextView false false '[45,1251][1035,1382]')")$(pn cancel Cancel android.widget.Button true false '[42,2148][1038,2295]')"; }
PPAGE="$(pn page "" android.widget.ScrollView false true '[0,245][1080,2400]' "$(pn "" Name android.widget.TextView false false '[42,400][1038,460]')$(pn "" Address android.widget.TextView false false '[42,1700][1038,1760]')")"
dev_case pin-sheet-list
screen "$case_dir/adb/dump-1.xml" "$(pframe "$PPAGE$(psheet 514 '[0,719][1080,2126]' Spouse Parent Child)")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$PPAGE$(psheet 514 '[0,719][1080,2126]' Parent Child Friend)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Friend" }' '{ "do": "tapText", "value": "Friend" }'
run_flow "$case_dir/flow.json"
begin "pinned bar, a sheet with a list over the page: the search swipes the sheet's list, not the page above the sheet"
status_is 0; count_is adb/log "input swipe" 1; has adb/log "input swipe 540 1316 540 796"; has adb/log "input tap 540 1316"
verdict

# A sheet as tall as the screen, with a list of its own, over a page whose list
# is larger: the sheet starts above the page's list, so it is no bar over it, and
# the page has more of it seen. A list another list is drawn over is not taken.
dev_case pin-sheet-tall
PTALL="$(pn page "" android.widget.ScrollView false true '[0,245][1080,2180]' "$(pn "" Name android.widget.TextView false false '[42,400][1038,460]')$(pn "" Address android.widget.TextView false false '[42,1700][1038,1760]')")"
screen "$case_dir/adb/dump-1.xml" "$(pframe "$PTALL$(psheet 63 '[0,63][1080,1920]' Spouse Parent Child)")"
screen "$case_dir/adb/dump-2.xml" "$(pframe "$PTALL$(psheet 63 '[0,63][1080,1920]' Parent Child Friend)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Friend" }'
run_flow "$case_dir/flow.json"
begin "pinned bar, a sheet as tall as the screen with a list over a larger page: the search swipes the sheet's list"
status_is 0; count_is adb/log "input swipe" 1; has adb/log "input swipe 540 1316 540 614"
verdict

# A sheet with no list of its own over the page (the geometry of a saved tree:
# the page's list [0,403][1080,2180], the sheet from 422): 19 px of the page are
# seen above the sheet. Swiped there, the lines were 7 px long, no row was in
# them, the end of the list was never seen, and the search ran to its budget
# (116 swipes, 121 s on that tree). Too little to swipe in, the bar is left out
# of the swipe: the line is drawn on the whole list, as before, and the search
# sees the list end. The budget is cut to 20 s, so a search that runs to it
# fails here in 20 s, not 120.
dev_case pin-sheet-nolist
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pn page "" android.widget.ScrollView false true '[0,403][1080,2180]' "$(pn "" Breakfast android.widget.TextView false false '[42,600][1038,660]')$(pn "" Lunch android.widget.TextView false false '[42,1100][1038,1160]')$(pn "" Dinner android.widget.TextView false false '[42,1600][1038,1660]')")$(pn sheet "" android.view.ViewGroup false false '[0,422][1080,2400]' "$(pn "" Details android.widget.TextView false false '[42,500][1038,560]')$(pn close Close android.widget.Button true false '[42,2148][1038,2295]')")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Snack", "timeout": 2 }'
run_flow "$case_dir/flow.json" YUKTI_SCROLL_BUDGET=20
begin "pinned bar, a sheet with no list over the page: the search swipes the whole list, sees it end, and fails at once"
status_is 1; has out.txt "reached the end of the list"; lacks out.txt "still moving after"
has adb/log "input swipe 540 1630 540 920"; lacks adb/log "input swipe 540 416"
verdict


# ── edges clear on the last element of a list (#139) ─────────────────────────
# The clear band of the fake 1080x2400 screen is 592..1878 (the band 164..2306
# less a fifth of it at each side). A list that has ended cannot move its last
# row into it: at the end the frame is held against the visible part of the
# list instead - the list clipped to the band and to a bar pinned over it.
# clist <list bounds> <row y1> <row y2> - a list whose last row is Target.
clist(){ printf '<node index="0" text="" resource-id="com.example:id/list" class="android.widget.ScrollView" package="com.example" content-desc="" scrollable="true" bounds="%s">' "$1"
  printf '<node index="0" text="A 1" resource-id="" class="android.widget.TextView" package="com.example" content-desc="" scrollable="false" bounds="[40,%d][1040,%d]" />' $(( $2 - 300 )) $(( $2 - 200 ))
  printf '<node index="0" text="Target" resource-id="" class="android.widget.TextView" package="com.example" content-desc="" scrollable="false" bounds="[40,%d][1040,%d]" />' "$2" "$3"
  printf '</node>'; }

dev_case clear-end-inside
screen "$case_dir/adb/dump-1.xml" "$(dlist A Target 2100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: the last row, whole inside the list, passes though it is below the clear band"
status_is 0; has out.txt "· at the end of the list, inside its visible part (y 200..2200) - clear"
lacks out.txt "cannot be moved clear"
verdict

# The first example of #139, scaled to this screen: the list ends above a tab
# bar laid out below it, nothing over the row.
dev_case clear-end-tabbar
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(idify "$(clist '[0,500][1080,2150]' 1950 2010)")$(pn tabs "" android.view.ViewGroup false false '[0,2150][1080,2400]')")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "edges": "clear" }' '{ "do": "tapId", "value": "target" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: scrollToId on a last row above a tab bar laid out below the list passes, and tapId goes"
status_is 0; has out.txt "inside its visible part (y 500..2150) - clear"; has adb/log "input tap 540 1980"
verdict

# The second example: no bar at all, the list runs to the foot of the band.
dev_case clear-end-history
screen "$case_dir/adb/dump-1.xml" "$(clist '[0,367][1080,2300]' 2000 2290)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a tall last row of a list with no bar passes"
status_is 0; has out.txt "inside its visible part (y 367..2300) - clear"
verdict

# The frame crosses the list's own edge: the list clips the row.
dev_case clear-end-clipped
screen "$case_dir/adb/dump-1.xml" "$(clist '[0,200][1080,2200]' 2100 2260)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a row cut by the foot of its list fails and names that edge"
status_is 1; has out.txt "scrollToText: 'Target' is at the end of the list and cannot be moved clear of the band edge - it is at 540 2180; its frame, y 2100..2260, reaches below the visible part of the list, which ends at y 2200 - the edge of the list"
lacks out.txt "fixed bar"
verdict

# The frame crosses the foot of the band: the list runs on under the
# navigation bar.
dev_case clear-end-band
screen "$case_dir/adb/dump-1.xml" "$(clist '[0,200][1080,2400]' 2240 2360)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a row past the foot of the band fails and names the band"
status_is 1; has out.txt "its frame, y 2240..2360, reaches below the visible part of the list, which ends at y 2306 - the edge of the band"
verdict

# A bar pinned over the list (#225): the row's centre above the bar, its foot
# under it.
dev_case clear-end-pinned
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(clist '[0,200][1080,2200]' 1800 1960)$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a row whose foot is under a pinned bar fails and names the bar"
status_is 1; has out.txt "its frame, y 1800..1960, reaches below the visible part of the list, which ends at y 1900 - a bar pinned over the list"
verdict

# The same bar, the row whole above it: inside the visible part. The row sits
# low enough that its centre (1880) is past the clear band (to 1878), so the
# search reaches the end of the list and the frame rule answers; higher up the
# row would be clear in the search itself (#238) and this line would not show.
dev_case clear-end-pinned-above
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(clist '[0,200][1080,2200]' 1860 1900)$(pbar)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a row whole above a pinned bar passes"
status_is 0; has out.txt "inside its visible part (y 200..1900) - clear"
verdict

# The top of a list, searched up: the first row cannot move further down.
dev_case clear-end-top
screen "$case_dir/adb/dump-1.xml" "$(dlist A Target 300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "up", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the start: the first row, searched up, passes inside the list"
status_is 0; has out.txt "inside its visible part (y 200..2200) - clear"
verdict

# scrollToId takes the same way.
dev_case clear-end-id
screen "$case_dir/adb/dump-1.xml" "$(idify "$(dlist A Target 2100)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: scrollToId on the last row passes as well"
status_is 0; has out.txt "inside its visible part (y 200..2200) - clear"
verdict

# Sideways: the band on x is 75..1005, clear 261..819; across, list_probe clips
# the list to the screen, 0..1080.
dev_case clear-end-side
screen "$case_dir/adb/dump-1.xml" "<node index=\"0\" text=\"\" resource-id=\"com.example:id/row\" class=\"android.widget.HorizontalScrollView\" package=\"com.example\" content-desc=\"\" scrollable=\"true\" bounds=\"[0,800][1080,1100]\"><node index=\"0\" text=\"A 1\" resource-id=\"\" class=\"android.widget.TextView\" package=\"com.example\" content-desc=\"\" scrollable=\"false\" bounds=\"[300,900][500,1000]\" /><node index=\"0\" text=\"Target\" resource-id=\"\" class=\"android.widget.TextView\" package=\"com.example\" content-desc=\"\" scrollable=\"false\" bounds=\"[850,900][1000,1000]\" /></node>"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "right", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end, sideways: the last tile inside the strip passes"
status_is 0; has out.txt "inside its visible part (x 0..1080) - clear"
verdict

dev_case clear-end-side-off
screen "$case_dir/adb/dump-1.xml" "<node index=\"0\" text=\"\" resource-id=\"com.example:id/row\" class=\"android.widget.HorizontalScrollView\" package=\"com.example\" content-desc=\"\" scrollable=\"true\" bounds=\"[0,800][1080,1100]\"><node index=\"0\" text=\"A 1\" resource-id=\"\" class=\"android.widget.TextView\" package=\"com.example\" content-desc=\"\" scrollable=\"false\" bounds=\"[300,900][500,1000]\" /><node index=\"0\" text=\"Target\" resource-id=\"\" class=\"android.widget.TextView\" package=\"com.example\" content-desc=\"\" scrollable=\"false\" bounds=\"[950,900][1150,1000]\" /></node>"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "right", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end, sideways: a tile cut by the side of the screen fails and names the screen"
status_is 1; has out.txt "its frame, x 950..1150, reaches to the right of the visible part of the list, which ends at x 1080 - the edge of the screen"
verdict

# The helper's read takes the same way.
helper_case clear-end-helper
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist A Target 2100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_helper flow "$case_dir/flow.json"
begin "clear at the end, helper: the last row inside the list passes"
status_is 0; has out.txt "inside its visible part (y 200..2200) - clear"
verdict; helper_done

# iOS: the band is 60..840 points, clear 216..684. The last element at 780..820
# of a list that reaches 870.
ios_case clear-end-ios
tree "$case_dir/idb/desc-1.json" "$(ielf ScrollView "scroll view" "" 0 100 402 770)" "$(ielf StaticText text Mid 20 400 300 40)" \
  "$(ielf StaticText text Target 20 780 300 40)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_ios "$case_dir/flow.json"
begin "clear at the end, iOS: the last element inside the list passes"
status_is 0; has out.txt "inside its visible part (y 100..840) - clear"
has out.txt "could not read what is over 'Target' at 170,800 - passing as a tap would"
verdict

# Inside the visible part is not enough: what is drawn over the frame fails the
# step, as it did on main (the review of #139). From a real tree:
# a floating button over the right part of a form's last button.
dev_case clear-end-floating
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(clist '[0,200][1080,2200]' 1999 2127)$(pn help-fab "" android.widget.Button true false '[744,1996][1049,2101]')")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a floating button over part of the last row fails and names the button"
status_is 1; has out.txt "scrollToText: 'Target' is at the end of the list and cannot be moved clear of the band edge - it is at 540 2063; help-fab is drawn over its frame, y 1999..2127, and the list has ended - it cannot move out from under that"
lacks out.txt "inside its visible part"
verdict

# A raised tab in the column of a narrow button: the centre above the tab, the
# foot under it. A wide bar there fails as a bar pinned over the list; a narrow
# one is over the frame all the same.
dev_case clear-end-raised-tab
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pn list "" android.widget.ScrollView false true '[0,200][1080,2200]' "$(pn "" 'A 1' android.widget.TextView false false '[40,1500][1040,1600]')$(pn "" Target android.widget.Button true false '[470,1960][610,2180]')")$PTABS")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a narrow raised tab over the foot of the last button fails and names the tab"
status_is 1; has out.txt "tab-mid is drawn over its frame, y 1960..2180, and the list has ended"
verdict

# The start of a list, searched up: a header pinned over the top of the list,
# its button over the first row.
dev_case clear-end-header
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pn list "" android.widget.ScrollView false true '[0,200][1080,2200]' "$(pn "" Target android.widget.TextView false false '[40,260][1040,360]')$(pn "" 'A 1' android.widget.TextView false false '[40,900][1040,1000]')")$(pn header "" android.view.ViewGroup false false '[0,200][1080,420]' "$(pn back Back android.widget.Button true false '[40,240][300,380]')")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "up", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the start: a button of a header pinned over the first row fails and names it"
status_is 1; has out.txt "back is drawn over its frame, y 260..360, and the list has ended"
verdict

# Not over it: the parts of the row's own control. The row is a touchable with
# a label and an icon that carries a description, drawn after the label.
dev_case clear-end-own-icon
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pn list "" android.widget.ScrollView false true '[0,200][1080,2200]' "$(pn "" 'A 1' android.widget.TextView false false '[40,1500][1040,1600]')$(pn row "" android.view.ViewGroup true false '[40,1990][1040,2150]' "$(pn "" Target android.widget.TextView false false '[40,2000][1040,2140]')$(pn chevron More android.widget.ImageView false false '[960,2030][1020,2110]')")")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: an icon inside the row's own touchable is a part of it, not over it"
status_is 0; has out.txt "inside its visible part (y 200..2200) - clear"; lacks out.txt "drawn over"
verdict

# A button floating over the list, asked for itself: what is inside it is not
# over it.
dev_case clear-end-fab-self
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(clist '[0,200][1080,2200]' 1500 1600)$(pn fab "" android.widget.Button true false '[860,1950][1040,2130]' "$(pn "" Compose android.widget.TextView false false '[880,2000][1020,2080]')")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "fab", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a floating button asked for by its id is not covered by its own label"
status_is 0; lacks out.txt "drawn over"
verdict

# Not over it: a backing box with the same frame drawn before the element (the
# review of #139, round 2). The element is the node that answers the query, not
# the first with its frame, so it is not named as over itself.
dev_case clear-end-backing
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pn list "" android.widget.ScrollView false true '[0,200][1080,2200]' "$(pn "" 'A 1' android.widget.TextView false false '[40,1500][1040,1600]')$(pn "" "" android.view.ViewGroup false false '[40,1990][1040,2150]')$(pn row Offline android.widget.Button true false '[40,1990][1040,2150]')")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "row", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a backing box with the element's frame before it does not name the element as over itself"
status_is 0; has out.txt "inside its visible part (y 200..2200) - clear"; lacks out.txt "drawn over"
verdict

# Not over it: the content of a container that the app lays out as its next
# siblings inside the same list (a title after a header box). What the list
# holds is the list, not drawn over it.
dev_case clear-end-content-after
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pn list "" android.widget.ScrollView false true '[0,200][1080,2200]' "$(pn "" 'A 1' android.widget.TextView false false '[40,1500][1040,1600]')$(pn header "" android.view.ViewGroup false false '[40,1990][1040,2150]')$(pn header-title 'Week goals' android.widget.TextView false false '[60,2000][1000,2060]')")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "header", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a title laid out after its header in the same list is not over the header"
status_is 0; has out.txt "inside its visible part (y 200..2200) - clear"; lacks out.txt "drawn over"
verdict

# Not over it: a tile of a strip that lies inside a page, and the page's own
# text laid out after the strip, its top under the tiles. On the screen the
# strip is drawn over that text, not under it: only what comes after the
# outermost list that holds the element is over it.
dev_case clear-end-strip-in-page
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pn page "" android.widget.ScrollView false true '[0,200][1080,2200]' "$(pn strip "" android.widget.HorizontalScrollView false true '[0,800][1080,1100]' "$(pn "" 'A 1' android.widget.TextView false false '[300,900][500,1000]')$(pn "" Target android.widget.TextView false false '[850,900][1000,1000]')")$(pn "" 'Steps today' android.widget.TextView false false '[40,990][1040,1090]')")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "right", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end, sideways: page text after a strip inside the page is not over the strip's last tile"
status_is 0; has out.txt "inside its visible part (x 0..1080) - clear"; lacks out.txt "drawn over"
verdict

# A limit, as in #225: a bar that comes before the list in the tree is drawn
# under it by that order, so neither the band nor the rule of what is over the
# frame sees it, and the last row under it passes.
dev_case clear-end-bar-before
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(pbar)$(clist '[0,200][1080,2200]' 1950 2150)")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: a bar before the list in the tree is not seen over the last row (a limit)"
status_is 0; has out.txt "inside its visible part (y 200..2200) - clear"; lacks out.txt "drawn over"
verdict

# iOS: the point is asked, as before a tap. A footer button drawn over the foot
# of the list answers for the last row's centre.
ios_case clear-end-ios-footer
tree "$case_dir/idb/desc-1.json" "$(ielf ScrollView "scroll view" "" 0 100 402 770)" "$(ielf StaticText text Mid 20 400 300 40)" \
  "$(ielf StaticText text Target 20 780 300 40)"
ipoint save 20 770 362 60 Button
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "edges": "clear" }'
run_ios "$case_dir/flow.json"
begin "clear at the end, iOS: the last row under a footer button fails and names it"
status_is 1; has out.txt "save is drawn over its centre, 170,800, and the list has ended"
verdict

# Not a row of the list: a button of a footer laid out below it. The list shows
# none of it and the swipes did not bring it in - the line says that much.
dev_case clear-end-not-in-list
screen "$case_dir/adb/dump-1.xml" "$(pframe "$(clist '[0,200][1080,2150]' 1500 1600)$(pn foot "" android.view.ViewGroup false false '[0,2150][1080,2400]' "$(pn go Proceed android.widget.Button true false '[40,2200][1040,2350]')")")"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Proceed", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the end: an element wholly below the list says the list shows none of it"
status_is 1; has out.txt "its frame, y 2200..2350, lies wholly below the visible part of the list, which ends at y 2150 - the edge of the list; the list shows none of it, and swiping did not bring it in"
verdict

# The other ends of the line: above the list, past the top of the band, to the
# left of the screen.
dev_case clear-end-above-list
screen "$case_dir/adb/dump-1.xml" "$(clist '[0,200][1080,2200]' 150 330)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "up", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the start: the first row cut by the top of its list names that edge"
status_is 1; has out.txt "its frame, y 150..330, reaches above the visible part of the list, which starts at y 200 - the edge of the list"
verdict

dev_case clear-end-above-band
screen "$case_dir/adb/dump-1.xml" "$(clist '[0,0][1080,2200]' 100 300)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "up", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the start: the first row past the top of the band names the band"
status_is 1; has out.txt "its frame, y 100..300, reaches above the visible part of the list, which starts at y 164 - the edge of the band"
verdict

dev_case clear-end-left-screen
screen "$case_dir/adb/dump-1.xml" "<node index=\"0\" text=\"\" resource-id=\"com.example:id/row\" class=\"android.widget.HorizontalScrollView\" package=\"com.example\" content-desc=\"\" scrollable=\"true\" bounds=\"[0,800][1080,1100]\"><node index=\"0\" text=\"Target\" resource-id=\"\" class=\"android.widget.TextView\" package=\"com.example\" content-desc=\"\" scrollable=\"false\" bounds=\"[-70,900][130,1000]\" /><node index=\"0\" text=\"A 1\" resource-id=\"\" class=\"android.widget.TextView\" package=\"com.example\" content-desc=\"\" scrollable=\"false\" bounds=\"[500,900][700,1000]\" /></node>"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "direction": "left", "edges": "clear" }'
run_flow "$case_dir/flow.json"
begin "clear at the start, sideways: the first tile cut by the left side of the screen names the screen"
status_is 1; has out.txt "its frame, x -70..130, reaches to the left of the visible part of the list, which starts at x 0 - the edge of the screen"
verdict

# ── an element at zero size, and a wait that may end without it (#111, #112) ─
# The root node comes first: the engine takes the first bounds of a dump as the
# screen. The button is the case these were made for - in the tree, at a point.
ROOT_NODE='<node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.example" content-desc="" bounds="[0,0][1080,2400]" />'
ZERO_BTN='<node index="0" text="" resource-id="com.example:id/btn" class="android.view.ViewGroup" package="com.example" content-desc="Ask" clickable="true" bounds="[174,60][174,60]" />'
SIZED_BTN='<node index="0" text="" resource-id="com.example:id/btn" class="android.view.ViewGroup" package="com.example" content-desc="Ask" clickable="true" bounds="[100,40][250,90]" />'
BELOW_BTN='<node index="0" text="" resource-id="com.example:id/btn" class="android.view.ViewGroup" package="com.example" content-desc="Ask" clickable="true" bounds="[100,2500][250,2550]" />'
# A guarded step that leaves a trace when it runs: a wait of nothing, titled.
RAN='{ "do": "wait", "value": "0", "title": "guarded step", "when": { "zeroSizeId": "btn" } }'

dev_case zero-wait-names-zero
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$ZERO_BTN"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForId: a timeout on a zero-size element says so, with its corners"
status_is 1; fake_used
has out.txt "'btn' not on screen after 1s - at zero size [174,60][174,60]"
has res/flow.xml "at zero size [174,60][174,60]"; red_is failure StepFailed 1 0
verdict

dev_case zero-wait-names-missing
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForId: a timeout on an id that is not in the tree says so"
status_is 1; fake_used; has out.txt "'btn' not on screen after 1s - not in the tree"
verdict

dev_case zero-wait-names-outside
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$BELOW_BTN"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForId: a timeout on an element below the screen says so"
status_is 1; fake_used; has out.txt "'btn' not on screen after 1s - outside the screen at [100,2500][250,2550]"
verdict

dev_case zero-wait-unreadable
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForId: a screen that cannot be read is not called any of the three"
status_is 1; fake_used; red_is error DeviceError 0 1
lacks out.txt "not in the tree"; lacks out.txt "at zero size"
verdict

# The read that names the state can find the element after all. A dump slower
# than the timeout makes the poll a single one, so the second dump is that last
# read, whatever the clock does.
dev_case zero-wait-last-read-finds
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$ZERO_BTN"
screen "$case_dir/adb/dump-2.xml" "$ROOT_NODE" "$SIZED_BTN"
printf '1.2' > "$case_dir/adb/dump-delay"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForId: an element the last read finds after the timeout passes the step"
status_is 0; fake_used; reads_are 2; has out.txt "'btn' on screen at 175 65 after"
lacks out.txt "not on screen"
verdict

dev_case optional-goes-on
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$ZERO_BTN"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1, "optional": true }' \
  '{ "do": "wait", "value": "0", "title": "the step after" }'
run_flow "$case_dir/flow.json"
begin "optional: a wait that ends without its element is skipped, and the flow goes on"
status_is 0; fake_used
has out.txt "'btn' not on screen after 1s - at zero size [174,60][174,60] - optional, the flow goes on"
has out.txt 'step 2 '"'"'wait'"'"' "the step after"'
has res/flow.xml 'skipped="1"'
has res/flow.xml "optional wait ended, the flow went on: 'btn' not on screen after 1s - at zero size [174,60][174,60]"
lacks res/flow.xml "condition not met"; lacks res/flow.xml "<failure"
verdict

dev_case optional-found
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$SIZED_BTN"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1, "optional": true }'
run_flow "$case_dir/flow.json"
begin "optional: an element that is there is waited for as always"
status_is 0; fake_used; has out.txt "'btn' on screen at 175 65"
has res/flow.xml 'skipped="0"'
verdict

dev_case optional-false
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$ZERO_BTN"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1, "optional": false }'
run_flow "$case_dir/flow.json"
begin "optional: false is the ordinary wait, and fails"
status_is 1; fake_used; red_is failure StepFailed 1 0
verdict

dev_case optional-unreadable
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1, "optional": true }' \
  '{ "do": "wait", "value": "0", "title": "the step after" }'
run_flow "$case_dir/flow.json"
begin "optional: a screen that cannot be read still stops the flow"
status_is 1; fake_used; red_is error DeviceError 0 1; lacks out.txt "the step after"
verdict

dev_case zero-when-holds
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$ZERO_BTN"
flow_file "$case_dir/flow.json" "$RAN"
run_flow "$case_dir/flow.json"
begin "zeroSizeId: an element in the tree at zero size holds"
status_is 0; fake_used; has out.txt '"guarded step"'; lacks out.txt "skipped"
verdict

dev_case zero-when-missing
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" "$RAN"
run_flow "$case_dir/flow.json"
begin "zeroSizeId: an id that is not in the tree does not hold"
status_is 0; fake_used; has out.txt "skipped: zeroSizeId 'btn'"
has res/flow.xml "condition not met: zeroSizeId 'btn'"
verdict

dev_case zero-when-sized
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$SIZED_BTN"
flow_file "$case_dir/flow.json" "$RAN"
run_flow "$case_dir/flow.json"
begin "zeroSizeId: an element of a real size does not hold"
status_is 0; fake_used; has out.txt "skipped: zeroSizeId 'btn'"
verdict

dev_case zero-when-namesake
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$ZERO_BTN" "$SIZED_BTN"
flow_file "$case_dir/flow.json" "$RAN"
run_flow "$case_dir/flow.json"
begin "zeroSizeId: a zero-size node with a namesake that can be tapped does not hold"
status_is 0; fake_used; has out.txt "skipped: zeroSizeId 'btn'"
verdict

dev_case zero-when-unreadable
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" "$RAN"
run_flow "$case_dir/flow.json"
begin "zeroSizeId: a screen that cannot be read stops the flow"
status_is 1; fake_used; has out.txt "when (zeroSizeId 'btn')"; has res/flow.xml 'name="00 flow"'
verdict

# ── one read for a run of skipped steps (#172) ──────────────────────────────
# A step that is skipped touches nothing, so the conditions in a run of them
# answer from one read; the first step that runs makes the next condition read
# again. SKIP is a guarded step that does not run on a screen without the button.
SKIP='{ "do": "wait", "value": "0", "when": { "visibleId": "btn" } }'
SKIPN='{ "do": "wait", "value": "0", "when": { "notVisibleId": "title" } }'
# Two terms, as the sign-in block guards its steps, and both are asked (the
# builder sorts them: notVisibleId holds, visibleId does not): still one read.
SKIP2='{ "do": "wait", "value": "0", "when": { "notVisibleId": "btn", "visibleId": "btn" } }'
dev_case when-run-one-read
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" "$SKIP2" "$SKIPN" "$SKIP" "$SKIPN" "$SKIP" "$SKIP2" "$SKIPN" "$SKIP" "$SKIPN" "$SKIP"
run_flow "$case_dir/flow.json"
begin "when: ten guarded steps in a row, all skipped, read the screen once"
status_is 0; fake_used; reads_are 1; count_is out.txt "skipped: " 10
verdict

dev_case when-step-reads-again
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$(node TextView title Today)"
screen "$case_dir/adb/dump-2.xml" "$ROOT_NODE" "$SIZED_BTN"
flow_file "$case_dir/flow.json" "$SKIP" '{ "do": "wait", "value": "0", "title": "the step between" }' \
  '{ "do": "wait", "value": "0", "title": "guarded step", "when": { "visibleId": "btn" } }'
run_flow "$case_dir/flow.json"
begin "when: a step that runs between two guarded steps makes the next condition read again"
status_is 0; fake_used; reads_are 2; has out.txt '"the step between"'; has out.txt '"guarded step"'
verdict

dev_case when-platform-no-read
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE"
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "0", "when": { "platform": "ios" } }' \
  '{ "do": "wait", "value": "0", "when": { "platform": "ios" } }'
run_flow "$case_dir/flow.json"
begin "when: a condition on the platform alone reads no screen"
status_is 0; reads_are 0; count_is out.txt "skipped: " 2
verdict

# iOS: the same states in an idb tree. The window comes first, as the engine
# takes it for the screen.
IAPP='{"type":"Application","role_description":"application","AXLabel":"App","frame":{"x":0,"y":0,"width":402,"height":874}}'
IZERO='{"type":"Button","role_description":"button","AXUniqueId":"btn","AXLabel":"Ask","frame":{"x":174,"y":60,"width":0,"height":0}}'
ISIZED='{"type":"Button","role_description":"button","AXUniqueId":"btn","AXLabel":"Ask","frame":{"x":100,"y":40,"width":150,"height":50}}'

ios_case ios-zero-wait
tree "$case_dir/idb/desc-1.json" "$IAPP" "$IZERO"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1 }'
run_ios "$case_dir/flow.json"
begin "waitForId on iOS: a timeout on a zero-size element says so, with its corners"
status_is 1; has out.txt "'btn' not on screen after 1s - at zero size [174,60][174,60]"
verdict

ios_case ios-zero-wait-missing
tree "$case_dir/idb/desc-1.json" "$IAPP"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1 }'
run_ios "$case_dir/flow.json"
begin "waitForId on iOS: a timeout on an id that is not in the tree says so"
status_is 1; has out.txt "'btn' not on screen after 1s - not in the tree"
verdict

IOFF='{"type":"Button","role_description":"button","AXUniqueId":"btn","AXLabel":"Ask","frame":{"x":100,"y":2000,"width":150,"height":50}}'
ios_case ios-zero-wait-outside
tree "$case_dir/idb/desc-1.json" "$IAPP" "$IOFF"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1 }'
run_ios "$case_dir/flow.json"
begin "waitForId on iOS: a timeout on an element below the screen says so"
status_is 1; has out.txt "'btn' not on screen after 1s - outside the screen at [100,2000][250,2050]"
verdict

# An element with no frame has no place: not in the tree, as a node without
# bounds is on Android - not zero size.
INOFRAME='{"type":"Button","role_description":"button","AXUniqueId":"btn","AXLabel":"Ask"}'
ios_case ios-zero-wait-noframe
tree "$case_dir/idb/desc-1.json" "$IAPP" "$INOFRAME"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1 }'
run_ios "$case_dir/flow.json"
begin "waitForId on iOS: an element with no frame is not in the tree"
status_is 1; has out.txt "'btn' not on screen after 1s - not in the tree"
verdict

ios_case ios-zero-when-noframe
tree "$case_dir/idb/desc-1.json" "$IAPP" "$INOFRAME"
flow_file "$case_dir/flow.json" "$RAN"
run_ios "$case_dir/flow.json"
begin "zeroSizeId on iOS: an element with no frame does not hold"
status_is 0; has out.txt "skipped: zeroSizeId 'btn'"
verdict

ios_case ios-optional-goes-on
tree "$case_dir/idb/desc-1.json" "$IAPP" "$IZERO"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 1, "optional": true }' \
  '{ "do": "wait", "value": "0", "title": "the step after" }'
run_ios "$case_dir/flow.json"
begin "optional on iOS: a wait that ends without its element is skipped, and the flow goes on"
status_is 0; has out.txt "at zero size [174,60][174,60] - optional, the flow goes on"
has out.txt '"the step after"'; has res/flow.xml "optional wait ended, the flow went on"
verdict

ios_case ios-zero-when-holds
tree "$case_dir/idb/desc-1.json" "$IAPP" "$IZERO"
flow_file "$case_dir/flow.json" "$RAN"
run_ios "$case_dir/flow.json"
begin "zeroSizeId on iOS: an element in the tree at zero size holds"
status_is 0; has out.txt '"guarded step"'; lacks out.txt "skipped"
verdict

ios_case ios-zero-when-missing
tree "$case_dir/idb/desc-1.json" "$IAPP"
flow_file "$case_dir/flow.json" "$RAN"
run_ios "$case_dir/flow.json"
begin "zeroSizeId on iOS: an id that is not in the tree does not hold"
status_is 0; has out.txt "skipped: zeroSizeId 'btn'"
verdict

ios_case ios-zero-when-sized
tree "$case_dir/idb/desc-1.json" "$IAPP" "$ISIZED"
flow_file "$case_dir/flow.json" "$RAN"
run_ios "$case_dir/flow.json"
begin "zeroSizeId on iOS: an element of a real size does not hold"
status_is 0; has out.txt "skipped: zeroSizeId 'btn'"
verdict

ios_case ios-zero-when-unreadable
printf 'not a tree' > "$case_dir/idb/desc-1.json"
flow_file "$case_dir/flow.json" "$RAN"
run_ios "$case_dir/flow.json"
begin "zeroSizeId on iOS: a screen that cannot be read stops the flow"
status_is 1; has out.txt "when (zeroSizeId 'btn')"
verdict

ios_case ios-when-run-one-read
tree "$case_dir/idb/desc-1.json" "$IAPP" '{"type":"StaticText","role_description":"text","AXUniqueId":"title","AXLabel":"Today","frame":{"x":20,"y":120,"width":200,"height":30}}'
flow_file "$case_dir/flow.json" "$SKIP2" "$SKIPN" "$SKIP" "$SKIPN" "$SKIP" "$SKIP2" "$SKIPN" "$SKIP" "$SKIPN" "$SKIP"
run_ios "$case_dir/flow.json"
begin "when on iOS: ten guarded steps in a row, all skipped, read the screen once"
status_is 0; ireads_are 1; count_is out.txt "skipped: " 10
verdict

ios_case ios-when-step-reads-again
tree "$case_dir/idb/desc-1.json" "$IAPP"
tree "$case_dir/idb/desc-2.json" "$IAPP" "$ISIZED"
flow_file "$case_dir/flow.json" "$SKIP" '{ "do": "wait", "value": "0", "title": "the step between" }' \
  '{ "do": "wait", "value": "0", "title": "guarded step", "when": { "visibleId": "btn" } }'
run_ios "$case_dir/flow.json"
begin "when on iOS: a step that runs between two guarded steps makes the next condition read again"
status_is 0; ireads_are 2; has out.txt '"the step between"'; has out.txt '"guarded step"'
verdict

# The builder: what a file says is checked before anything runs.
new_case optional-check
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "timeout": 20, "optional": true }' \
  '{ "do": "tapId", "value": "bell", "when": { "zeroSizeId": "btn" } }'
expect "check: optional and zeroSizeId build" 0 " - 2 steps" check "$case_dir/flow.json"

new_case optional-not-bool
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "btn", "optional": "yes" }'
expect "check: optional that is not a boolean is refused" 1 \
  "step 1 'waitForId': \"optional\" is true or false, got \"yes\"" check "$case_dir/flow.json"

new_case optional-wrong-step
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Ask", "optional": true }'
expect "check: optional on a step that does not take it is refused" 1 \
  "step 1 'waitFor': step 'waitFor' does not take \"optional\" - only waitForId does" check "$case_dir/flow.json"

new_case optional-on-include
flow_file "$case_dir/flow.json" '{ "do": "include", "value": "b1.json", "optional": true }'
flow_file "$case_dir/b1.json" '{ "do": "wait", "value": "0" }'
expect "check: optional on an include is refused" 1 \
  "'optional' is not a key an include takes" check "$case_dir/flow.json"

new_case zero-when-not-text
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "0", "when": { "zeroSizeId": { "id": "btn" } } }'
expect "check: a zeroSizeId that is not text is refused" 1 \
  "condition 'zeroSizeId' must be text or a number" check "$case_dir/flow.json"

# ── a wait for the first of several ids (#215) ───────────────────────────────
# "value": ["tab-today", "email-input"] ends on whichever comes first, reads the
# screen once a poll whatever the number of ids, and the first in the list wins
# when both are there. The report names the id that ended the wait.
# xml_valid <file> - the file parses as XML 1.0: a control character, the kind
# that separates the ids inside the runner, does not, even escaped.
xml_valid(){ /usr/bin/env python3 -c 'import sys,xml.etree.ElementTree as E; E.parse(sys.argv[1])' "$case_dir/$1" 2>/dev/null || no "$1 is not valid XML"; }
ANY='{ "do": "waitForId", "value": ["tab-today", "email-input"], "timeout": 1 }'
ANYOPT='{ "do": "waitForId", "value": ["tab-today", "email-input"], "timeout": 1, "optional": true }'
ATAB="$(idnode tab-today 0 2200 1080 2400)"; AMAIL="$(idnode email-input 40 300 1040 400)"
AZMAIL="$(idnode email-input 174 60 174 60)"

dev_case any-first
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$ATAB"
flow_file "$case_dir/flow.json" "$ANY"
run_flow "$case_dir/flow.json"
begin "waitForId with a list: the first id on the screen ends the wait, and the report names it"
status_is 0; fake_used; has out.txt "'tab-today' (of 'tab-today' or 'email-input') on screen at 540 2300 after"
has res/flow.xml "waitForId 'tab-today' or 'email-input' -&gt; 'tab-today'"; xml_valid res/flow.xml
verdict

dev_case any-second
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$AMAIL"
flow_file "$case_dir/flow.json" "$ANY"
run_flow "$case_dir/flow.json"
begin "waitForId with a list: the second id on the screen ends the wait, and is the one named"
status_is 0; fake_used; has out.txt "'email-input' (of 'tab-today' or 'email-input') on screen at 540 350"
has res/flow.xml "-&gt; 'email-input'"; lacks res/flow.xml "-&gt; 'tab-today'"
verdict

# Both on one screen: the list decides, not the screen. tab-today is the lower
# of the two, so a lookup in screen order would have named email-input.
dev_case any-both
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$AMAIL" "$ATAB"
flow_file "$case_dir/flow.json" "$ANY"
run_flow "$case_dir/flow.json"
begin "waitForId with a list: with both on the screen the first in the list wins"
status_is 0; fake_used; has out.txt "'tab-today' (of 'tab-today' or 'email-input') on screen"; reads_are 1
verdict

dev_case any-none
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$AZMAIL"
flow_file "$case_dir/flow.json" "$ANY"
run_flow "$case_dir/flow.json"
begin "waitForId with a list: a timeout says where each id ended, and the report is valid XML"
status_is 1; fake_used; red_is failure StepFailed 1 0
has out.txt "'tab-today' or 'email-input' not on screen after 1s - 'tab-today' not in the tree, 'email-input' at zero size [174,60][174,60]"
has res/flow.xml "name=\"01 waitForId 'tab-today' or 'email-input'\""; xml_valid res/flow.xml
verdict

dev_case any-optional
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$AZMAIL"
flow_file "$case_dir/flow.json" "$ANYOPT" '{ "do": "wait", "value": "0", "title": "the step after" }'
run_flow "$case_dir/flow.json"
begin "waitForId with a list, optional: a timeout is skipped with the same words, and the flow goes on"
status_is 0; fake_used; has out.txt "'email-input' at zero size [174,60][174,60] - optional, the flow goes on"
has out.txt '"the step after"'; has res/flow.xml 'skipped="1"'
has res/flow.xml "optional wait ended, the flow went on: 'tab-today' or 'email-input' not on screen after 1s"; xml_valid res/flow.xml
verdict

dev_case any-optional-unreadable
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" "$ANYOPT" '{ "do": "wait", "value": "0", "title": "the step after" }'
run_flow "$case_dir/flow.json"
begin "waitForId with a list, optional: a screen that cannot be read still stops the flow"
status_is 1; fake_used; red_is error DeviceError 0 1; lacks out.txt "the step after"; lacks out.txt "optional, the flow goes on"
has out.txt "waiting for 'tab-today' or 'email-input'"
verdict

# Three ids, a read slower than the timeout: one poll. One read for it and one
# for the words at the end - three reads a poll would make four.
dev_case any-one-read
screen "$case_dir/adb/dump-1.xml" "$IDROOT"
printf '1.2' > "$case_dir/adb/dump-delay"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": ["a", "b", "c"], "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForId with a list: one read of the screen a poll, whatever the number of ids"
status_is 1; fake_used; reads_are 2; has out.txt "'a' not in the tree, 'b' not in the tree, 'c' not in the tree"
verdict

dev_case any-last-read
screen "$case_dir/adb/dump-1.xml" "$IDROOT"
screen "$case_dir/adb/dump-2.xml" "$IDROOT" "$AMAIL"
printf '1.2' > "$case_dir/adb/dump-delay"
flow_file "$case_dir/flow.json" "$ANY"
run_flow "$case_dir/flow.json"
begin "waitForId with a list: an id the last read finds after the timeout passes the step"
status_is 0; fake_used; reads_are 2; has out.txt "'email-input' (of 'tab-today' or 'email-input') on screen at 540 350"
has res/flow.xml "-&gt; 'email-input'"; lacks out.txt "not on screen"
verdict

dev_case any-guarded
screen "$case_dir/adb/dump-1.xml" "$IDROOT"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": ["tab-today", "email-input"], "when": { "visibleId": "gate" } }'
run_flow "$case_dir/flow.json"
begin "waitForId with a list under a condition that does not hold: the report names the ids, valid XML"
status_is 0; fake_used; has res/flow.xml "name=\"01 waitForId 'tab-today' or 'email-input'\""; xml_valid res/flow.xml
verdict

# A tree that answers but cannot be judged is not "not there" either: a blank
# iOS tree, an Android tree without bounds - the timeout stops the flow, never a skip.
ios_case ios-any-blank-optional
tree "$case_dir/idb/desc-1.json" "$IAPP"; : > "$case_dir/idb/blank"; : > "$case_dir/idb/blank-sticky"
flow_file "$case_dir/flow.json" "$ANYOPT" '{ "do": "wait", "value": "0", "title": "the step after" }'
run_ios "$case_dir/flow.json"
begin "waitForId with a list on iOS, optional: a blank tree stops the flow, it is not a skip"
status_is 1; lacks out.txt "optional, the flow goes on"; lacks out.txt "the step after"
has out.txt "waitFor id FAILED after 1s waiting for 'tab-today' or 'email-input': the app did not answer the accessibility request in time"
verdict

dev_case any-nobounds-optional
printf '<?xml version="1.0" encoding="UTF-8" standalone="yes" ?><hierarchy rotation="0"><node index="0" text="" resource-id="com.example:id/tab-today" class="x" package="com.example" content-desc="" /></hierarchy>\n' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" "$ANYOPT" '{ "do": "wait", "value": "0", "title": "the step after" }'
run_flow "$case_dir/flow.json"
begin "waitForId with a list, optional: a tree that cannot be judged stops the flow, it is not a skip"
status_is 1; fake_used; lacks out.txt "optional, the flow goes on"; lacks out.txt "the step after"
has out.txt "waiting for 'tab-today' or 'email-input'"
verdict

# The report cuts a long value at 60 characters; the id that came is said after the cut.
dev_case any-long-names
screen "$case_dir/adb/dump-1.xml" "$IDROOT" "$(idnode home-today-tab-bar-item 0 2200 1080 2400)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": ["onboarding-welcome-continue-button", "home-today-tab-bar-item"], "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForId with a list of long ids: the report still names the id that came"
status_is 0; fake_used; has res/flow.xml "... -&gt; 'home-today-tab-bar-item'"; xml_valid res/flow.xml
verdict

IANYTAB="$(iel tab-today Button Today 0 800 100 60)"; IANYMAIL="$(iel email-input TextField Email 40 300 300 40)"
ios_case ios-any-first
tree "$case_dir/idb/desc-1.json" "$IAPP" "$IANYTAB"
flow_file "$case_dir/flow.json" "$ANY"
run_ios "$case_dir/flow.json"
begin "waitForId with a list on iOS: the first id on the screen ends the wait, and the report names it"
status_is 0; has out.txt "'tab-today' (of 'tab-today' or 'email-input') on screen at 50 830"
has res/flow.xml "-&gt; 'tab-today'"; xml_valid res/flow.xml
verdict

ios_case ios-any-second
tree "$case_dir/idb/desc-1.json" "$IAPP" "$IANYMAIL"
flow_file "$case_dir/flow.json" "$ANY"
run_ios "$case_dir/flow.json"
begin "waitForId with a list on iOS: the second id on the screen ends the wait, and is the one named"
status_is 0; has out.txt "'email-input' (of 'tab-today' or 'email-input') on screen at 190 320"; ireads_are 1
verdict

ios_case ios-any-none
tree "$case_dir/idb/desc-1.json" "$IAPP" "$IZERO"
printf '1.2' > "$case_dir/idb/slow"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": ["tab-today", "btn", "email-input"], "timeout": 1 }'
run_ios "$case_dir/flow.json"
begin "waitForId with a list on iOS: one read a poll, and a timeout says where each id ended"
status_is 1; ireads_are 2
has out.txt "'tab-today' or 'btn' or 'email-input' not on screen after 1s - 'tab-today' not in the tree, 'btn' at zero size [174,60][174,60], 'email-input' not in the tree"
xml_valid res/flow.xml
verdict

# The builder: a list is waitForId's alone, and says nothing it cannot keep.
new_case any-check
flow_file "$case_dir/flow.json" "$ANYOPT" '{ "do": "waitForId", "value": ["${YUKTI_TEST_ANY}", "email-input"] }'
expect "check: a list of ids on waitForId builds, a variable in it filled" 0 " - 2 steps" \
  env YUKTI_TEST_ANY=tab-today "$YUKTI" flow --check "$case_dir/flow.json"
any_refused(){ new_case "any-$1"; flow_file "$case_dir/flow.json" "$2"
  expect "check: $3" 1 "$4" check "$case_dir/flow.json"; }
any_refused tapid '{ "do": "tapId", "value": ["a", "b"] }' "a list on a step other than waitForId is refused" \
  "step 1 'tapId': \"value\" is a list, and only waitForId takes one"
any_refused empty '{ "do": "waitForId", "value": [] }' "an empty list is refused" "\"value\" is an empty list"
any_refused blank '{ "do": "waitForId", "value": ["a", " "] }' "an empty id in the list is refused" "\"value\" has an empty id in its list"
any_refused twice '{ "do": "waitForId", "value": ["a", "b", "a"] }' "an id named twice is refused" "\"value\" names 'a' twice"
any_refused number '{ "do": "waitForId", "value": ["a", 7] }' "an id that is not text is refused" "\"value\" lists ids as text, got 7"
any_refused index '{ "do": "waitForId", "value": ["a", "b"], "index": 1 }' "a list with an index is refused" "\"index\" does not go with a list of ids"
any_refused state '{ "do": "waitForId", "value": ["a", "b"], "selected": true }' "a list with a state is refused" "\"selected\" does not go with a list of ids"
any_refused sep '{ "do": "waitForId", "value": ["a", "b\u001ec"] }' "an id with the separator in it is refused" \
  "id 'b c' contains a character the runner separates fields or ids with"
any_refused sep-one '{ "do": "waitForId", "value": "a\u001eb" }' "one id with the separator in it is refused" \
  "\"value\" contains a character the runner separates ids with"
any_refused in '{ "do": "waitFor", "value": ["a", "b"] }' "a list on waitFor by text is refused" \
  "step 1 'waitFor': \"value\" is a list, and only waitForId takes one"
any_refused newline '{ "do": "waitForId", "value": ["a\nb", "tab-today"] }' "an id with a line break in it is refused" \
  "id 'a b' has a line break in it"
new_case any-sep-variable
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "${YUKTI_TEST_ANY}" }'
expect "check: one id whose variable brings the separator in is refused" 1 \
  "\"value\" contains a character the runner separates ids with" \
  env YUKTI_TEST_ANY="a$(printf '\036')b" "$YUKTI" flow --check "$case_dir/flow.json"

# ── a crashed app, not a missing element (#63) ───────────────────────────────
# After a failed step the engine asks the device whether the app of this run
# ($YUKTI_VARIANT) is still running and in front, and keeps its crash log. The
# fake adb answers from app-pid, focus, device-offset and crash.
app_cfg(){ printf '{ "variants": { "app": { "platform": "%s", "%s": "com.example" } } }\n' \
  "${1:-android}" "${2:-package}" > "$case_dir/cfg.json"; }
app_case(){ dev_case "$1"; app_cfg; screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)" "$(node TextView marker "$MARK")"
  flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'; }
run_app(){ run_flow "$case_dir/flow.json" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json" "$@"; }
FRONT='  mCurrentFocus=Window{7f3a2c1 u0 com.example/com.example.MainActivity}'
CRASH='--------- beginning of crash
10-19 23:40:01.123  4242  4242 E AndroidRuntime: FATAL EXCEPTION: main
10-19 23:40:01.123  4242  4242 E AndroidRuntime: java.lang.IllegalStateException: bad address user.synthetic@example.invalid'
asked(){ grep -qF -- "$1" "$case_dir/adb/log" || no "the device was never asked: $1"; }
not_asked(){ ! grep -qF -- "$1" "$case_dir/adb/log" 2>/dev/null || no "the device was asked: $1"; }

app_case app-front
echo 4242 > "$case_dir/adb/app-pid"; printf '%s\n' "$FRONT" > "$case_dir/adb/focus"
run_app
begin "app: running and in front - the step's message as before, and a note"
status_is 1; fake_used; red_is failure StepFailed 1 0
has res/flow.xml "not on screen"; has res/flow.xml "app: com.example running, in front"
lacks res/flow.xml "is not running"; has res/flow.xml "crash log: none since the flow started"
verdict

app_case app-gone
printf '%s\n' "$CRASH" > "$case_dir/adb/crash"; echo 3600 > "$case_dir/adb/device-offset"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_EMAIL}" }' \
  '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
screen "$case_dir/adb/dump-1.xml" "$(node EditText email @TYPED@ true)" "$(node TextView marker "$MARK")"
t_before=$(date +%s); run_app TEST_EMAIL='user.synthetic@example.invalid'; t_after=$(date +%s)
begin "app: gone - said first, its own type, and the crash log kept masked"
status_is 1; fake_used; red_is failure AppGone 1 0
has res/flow.xml 'message="the app com.example is not running: it was gone when the step failed'
has res/flow.xml "not on screen"; has res/flow.xml "crash log: flow-crash.txt (3 lines)"
has res/flow.xml "flow-crash.txt</system-out>"; file_full res/flow-crash.txt
has res/flow-crash.txt "FATAL EXCEPTION"; has res/flow-crash.txt "[typed]"; lacks res/flow-crash.txt "user.synthetic"
since="$(grep -oE 'logcat -b crash -d -v threadtime -t [^ ]+' "$case_dir/adb/log" | awk '{print $NF}')"
printf '%s' "$since" | grep -qE '^[0-9]+\.[0-9]{3}$' || no "logcat -t got '$since', not a time with a fraction"
awk -v s="$since" -v a="$t_before" -v b="$t_after" 'BEGIN { exit !(s >= a + 3597 && s <= b + 3599) }' \
  || no "logcat -t $since is not the flow's start on the device clock ($t_before..$t_after + 3600)"
verdict

app_case app-behind
echo 4242 > "$case_dir/adb/app-pid"
printf '%s\n' '  mCurrentFocus=Window{1b2c3d4 u0 com.android.launcher3/com.android.launcher3.uioverride.QuickstepLauncher}' > "$case_dir/adb/focus"
run_app
begin "app: running but not in front - the window that is, without its hash"
status_is 1; red_is failure StepFailed 1 0
has res/flow.xml 'message="the app com.example is running but not in front: com.android.launcher3/com.android.launcher3.uioverride.QuickstepLauncher'
lacks res/flow.xml "1b2c3d4"; asked "dumpsys window | grep -E 'mCurrentFocus|mFocusedApp'"
verdict

app_case app-focus-null
echo 4242 > "$case_dir/adb/app-pid"; printf '%s\n' '  mCurrentFocus=null' > "$case_dir/adb/focus"
run_app
begin "app: no focused window is not read as another app in front"
status_is 1; red_is failure StepFailed 1 0
has res/flow.xml "app state not read: no focused window"; lacks res/flow.xml "not in front"
verdict

app_case app-focus-popup
echo 4242 > "$case_dir/adb/app-pid"; printf '%s\n' '  mCurrentFocus=Window{9e8f7a6 u0 PopupWindow:3c1d2e5}' > "$case_dir/adb/focus"
run_app
begin "app: a focused popup has no package and says so"
status_is 1; red_is failure StepFailed 1 0
has res/flow.xml "app state not read: focused window has no package (PopupWindow:3c1d2e5)"; lacks res/flow.xml "not in front"
verdict

app_case app-crash-dialog
echo 4242 > "$case_dir/adb/app-pid"; printf '%s\n' '  mCurrentFocus=Window{c7b4574 u0 Application Error: com.example}' \
  '  mFocusedApp=ActivityRecord{e263aa3 u0 com.example/.Main t45}' > "$case_dir/adb/focus"
run_app
begin "app: the system's crash dialog is named, and not taken for the app in front"
status_is 1; red_is failure StepFailed 1 0
has res/flow.xml "app state not read: the system shows the crash dialog of com.example"; lacks res/flow.xml "running, in front"
verdict

app_case app-no-variant
run_flow "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "app: no variant for the run - not checked, the result still written"
status_is 1; file_full res/flow.xml; red_is failure StepFailed 1 0
has res/flow.xml 'app: not checked - no variant for this run ($YUKTI_VARIANT is not set)'; not_asked "pidof com.example"
verdict

app_case app-no-config
run_flow "$case_dir/flow.json" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/none.json"
begin "app: a variant with no config - not checked, the result still written"
status_is 1; file_full res/flow.xml; red_is failure StepFailed 1 0
has res/flow.xml "app: not checked - no config at"; not_asked "pidof com.example"
verdict

app_case app-no-package
app_cfg android bundleId
run_app
begin "app: a variant with no package - not checked, the result still written"
status_is 1; file_full res/flow.xml; red_is failure StepFailed 1 0
has res/flow.xml "app: not checked - variant 'app' has no 'package' in"; not_asked "pidof com.example"
verdict

dev_case app-pass
app_cfg; screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }'
run_app
env ANDROID_HOME="$ROOT/tests/fake-sdk" FAKE_ADB_DIR="$case_dir/adb" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
  YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json" YUKTI_RESULTS_DIR="$case_dir/res" TMPDIR="$case_dir/tmp" \
  "$YUKTI" flow --check "$case_dir/flow.json" > /dev/null 2>&1
begin "app: a flow that passes, and --check, ask nothing about the app"
status_is 0; fake_used; not_asked "pidof com.example"; not_asked "logcat"; file_absent res/flow-crash.txt
verdict

app_case app-pidof-hangs
echo hang > "$case_dir/adb/app-pid"
t0=$SECONDS; run_app; took=$((SECONDS - t0))
begin "app: a device that does not answer is asked once, within the budget"
status_is 1; red_is failure StepFailed 1 0
[ "$took" -lt 40 ] || no "the run took ${took}s"
has res/flow.xml "app state not read: no answer in 10 s"; has res/flow.xml "crash log not read:"
not_asked "dumpsys window"; not_asked "logcat"
verdict

app_case app-screencap-hangs
echo hang > "$case_dir/adb/screencap"
run_app
begin "app: after a screenshot that never answered, the app is not asked about"
status_is 1; has res/flow.xml "app state not read: the device did not answer the screenshot"
not_asked "pidof com.example"; not_asked "logcat"
verdict

app_case app-crash-hangs
echo 4242 > "$case_dir/adb/app-pid"; printf '%s\n' "$FRONT" > "$case_dir/adb/focus"; echo hang > "$case_dir/adb/crash"
run_app
begin "app: a crash log that does not come is not reported as no crash"
status_is 1; has res/flow.xml "crash log not read: no answer in 10 s"; lacks res/flow.xml "none since the flow started"
file_absent res/flow-crash.txt
verdict

app_case app-device-error
echo 4242 > "$case_dir/adb/app-pid"
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }'
rm -f "$case_dir/adb/app-pid"
run_app
begin "app: a device error stays an error, the app line is added"
status_is 1; red_is error DeviceError 0 1
has res/flow.xml "is not running: it was gone when the step failed"
verdict

app_case app-stopped-by-flow
flow_file "$case_dir/flow.json" '{ "do": "clearState", "value": "app" }' '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_app
begin "app: stopped by the flow itself is not a crash"
status_is 1; red_is failure StepFailed 1 0
has res/flow.xml "app: com.example not running - stopped by step 1"; lacks res/flow.xml "it was gone"
verdict

ios_case app-ios-gone
mkdir -p "$case_dir/xcrun" "$case_dir/reports"; app_cfg ios bundleId
tree "$case_dir/idb/desc-1.json" "$(itext name 100 '"Ada"')"
printf 'PID\tStatus\tLabel\n-\t0\tcom.apple.springboard\n' > "$case_dir/xcrun/launchctl"
printf '{"bundleID":"com.example","exception":"EXC_CRASH"}\n' > "$case_dir/reports/Example-2026-10-19-234001.ips"
printf '{"bundleID":"com.example","exception":"OLD"}\n' > "$case_dir/reports/Example-old.ips"
touch -t 202001010000 "$case_dir/reports/Example-old.ips"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_ios "$case_dir/flow.json" PATH="$ROOT/tests/fake-sdk/xcrun-bin:$ROOT/tests/fake-sdk/idb-bin:$PATH" \
  FAKE_XCRUN_DIR="$case_dir/xcrun" YUKTI_IOS_CRASH_DIR="$case_dir/reports" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json"
begin "app on iOS: gone in launchctl, the newest report of the run kept"
status_is 1; red_is failure AppGone 1 0
has res/flow.xml "the app com.example is not running: it was gone when the step failed"
file_full res/flow-crash.ips; has res/flow-crash.ips "EXC_CRASH"; lacks res/flow-crash.ips "OLD"
verdict

ios_case app-ios-running
mkdir -p "$case_dir/xcrun" "$case_dir/reports"; app_cfg ios bundleId
tree "$case_dir/idb/desc-1.json" "$(itext name 100 '"Ada"')"
printf 'PID\tStatus\tLabel\n4242\t0\tUIKitApplication:com.example[1a2b][rb-legacy]\n' > "$case_dir/xcrun/launchctl"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_ios "$case_dir/flow.json" PATH="$ROOT/tests/fake-sdk/xcrun-bin:$ROOT/tests/fake-sdk/idb-bin:$PATH" \
  FAKE_XCRUN_DIR="$case_dir/xcrun" YUKTI_IOS_CRASH_DIR="$case_dir/reports" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json"
begin "app on iOS: running - a note, and no report yet"
status_is 1; red_is failure StepFailed 1 0
has res/flow.xml "app: com.example running"; has res/flow.xml "crash log: no crash report yet in DiagnosticReports"
verdict

# ── Studio: the screen tree behind Inspect (#125) ───────────────────────────
# Studio read `yukti ui` only as idb's JSON and swallowed the error on a
# uiautomator dump, so on Android its element list was always empty. The
# reader is checked as functions (imported, no server) and through a live
# Studio on a free port, driving the same fakes the engine cases use.

# studio_py <python> - run python with Studio's module importable as `server`.
studio_py(){ "$PY3" -c "import sys; sys.path.insert(0, '$ROOT/studio'); import server
$1" > "$case_dir/out.txt" 2>&1; run_status=$?; }

# studio_get <route> [VAR=value...] - start Studio against this case's fakes,
# GET the route once, keep the answer in $case_dir/answer.json, stop Studio.
studio_get(){ local route="$1"; shift
  env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_DEVICE_PT_W -u YUKTI_DEVICE_PT_H \
    ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_HELPER=0 YUKTI_CONFIG="$case_dir/cfg.json" \
    FAKE_ADB_DIR="$case_dir/adb" FAKE_IDB_DIR="$case_dir/idb" TMPDIR="$case_dir/tmp" "$@" \
    "$PY3" - "$ROOT/studio/server.py" "$route" > "$case_dir/answer.json" 2> "$case_dir/out.txt" <<'PY'
import os, socket, subprocess, sys, time, urllib.error, urllib.request
srv, route = sys.argv[1:3]
s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
p = subprocess.Popen([sys.executable, srv], env=dict(os.environ, YUKTI_STUDIO_PORT=str(port)),
                     stdout=subprocess.DEVNULL)
try:
    for _ in range(100):
        try:
            body = urllib.request.urlopen("http://127.0.0.1:%d%s" % (port, route), timeout=60).read()
            break
        except urllib.error.URLError:
            time.sleep(0.1)
    else:
        sys.exit("Studio did not answer on port %d" % port)
    sys.stdout.write(body.decode("utf-8"))
finally:
    p.terminate(); p.wait()
PY
  run_status=$?; }

# answer <python expression over a, the answer> - one claim about the answer.
answer(){ "$PY3" -c "import json,sys; a=json.load(open(sys.argv[1])); sys.exit(0 if ($1) else 1)" \
  "$case_dir/answer.json" 2>/dev/null || no "answer is not: $1"; }

# A nested dump: a frame holding a tab with an id, a bare view, and a card with
# a button inside it. The bare view has neither id nor text and is still a node
# of the tree, as uiautomatorviewer shows it.
nested_dump(){ printf '%s' '<?xml version="1.0" encoding="UTF-8" standalone="yes" ?><hierarchy rotation="0">' \
  '<node index="0" text="" resource-id="" class="android.widget.FrameLayout" content-desc="" clickable="false" enabled="true" scrollable="false" bounds="[0,0][1080,2400]">' \
  '<node index="0" text="Today" resource-id="com.example:id/today-tab" class="android.widget.TextView" content-desc="" clickable="true" enabled="true" scrollable="false" bounds="[0,2200][540,2400]" />' \
  '<node index="1" text="" resource-id="" class="android.view.View" content-desc="" clickable="false" enabled="true" scrollable="false" bounds="[540,2200][1080,2400]" />' \
  '<node index="2" text="" resource-id="com.example:id/card" class="android.view.ViewGroup" content-desc="Water card" clickable="true" enabled="true" scrollable="false" bounds="[40,400][1040,800]">' \
  '<node index="0" text="Add" resource-id="com.example:id/card-add" class="android.widget.Button" content-desc="" clickable="true" enabled="false" scrollable="false" bounds="[800,600][1000,760]" />' \
  '</node></node></hierarchy>'; }

new_case studio-tree-dump
nested_dump > "$case_dir/dump.xml"
studio_py "
u, n = server.parse_tree(open('$case_dir/dump.xml').read())
assert u == 'px', u
assert len(n) == 5, len(n)
assert [x['id'] for x in n] == ['', 'today-tab', '', 'card', 'card-add'], [x['id'] for x in n]
assert n[1]['rid'] == 'com.example:id/today-tab' and n[1]['text'] == 'Today'
assert [x['parent'] for x in n] == [None, 0, 0, 0, 3] and [x['depth'] for x in n] == [0, 1, 1, 1, 2]
assert n[4]['bounds'] == [800, 600, 1000, 760] and n[4]['enabled'] is False and n[4]['clickable'] is True
assert n[3]['desc'] == 'Water card'
e = server.legacy_elements(n)
assert [(x['label'], x['x'], x['y']) for x in e] == [('Today', 270, 2300), ('Water card', 540, 600), ('Add', 900, 680)], e
print('tree ok')"
begin "studio: a uiautomator dump is a tree with ids, nesting and boxes in px"
status_is 0; has out.txt "tree ok"
verdict

new_case studio-tree-idb
tree "$case_dir/desc.json" "$(itext email 100 '"ada@example.com"')" \
  '{"type":"Button","AXUniqueId":"","AXLabel":"Sign in","AXValue":null,"enabled":true,"frame":{"x":40.5,"y":200,"width":300,"height":44}}'
studio_py "
u, n = server.parse_tree(open('$case_dir/desc.json').read())
assert u == 'pt', u
assert [(x['id'], x['text'], x['desc'], x['cls']) for x in n] == [('email', '', 'ada@example.com', 'TextField'), ('', 'Sign in', '', 'Button')], n
assert n[1]['bounds'] == [40.5, 200, 340.5, 244] and n[1]['enabled'] is True
assert [x['depth'] for x in n] == [0, 0] and [x['parent'] for x in n] == [None, None]
# The old list, exactly as before: AXLabel, else AXValue, and the centre.
assert [(x['label'], x['type'], x['x'], x['y']) for x in server.legacy_elements(n)] == [('ada@example.com', 'TextField', 190, 120), ('Sign in', 'Button', 190, 222)]
print('idb ok')"
begin "studio: an idb tree is a flat list with AXUniqueId as the id, boxes in pt"
status_is 0; has out.txt "idb ok"
verdict

new_case studio-tree-garbage
studio_py "
for raw, word in (('<hierarchy><node', 'does not parse'), ('[{', 'does not parse'), ('{}', 'neither'), ('error: no device', 'neither')):
    try:
        server.parse_tree(raw)
    except ValueError as e:
        assert word in str(e), (raw, str(e))
    else:
        raise AssertionError('parsed: %r' % raw)
a = server.ui_answer(0, '<hierarchy><node', '')
assert a['outcome'] == 'not_read' and 'does not parse' in a['error'] and a['elements'] == [], a
assert server.ui_answer(0, '', '')['outcome'] == 'empty'
assert server.ui_answer(0, '<hierarchy rotation=\"0\"></hierarchy>', '')['outcome'] == 'empty'
print('garbage ok')"
begin "studio: an answer it cannot read is not_read with the reason, never an empty screen"
status_is 0; has out.txt "garbage ok"
verdict

new_case studio-pick
nested_dump > "$case_dir/dump.xml"
studio_py "
u, n = server.parse_tree(open('$case_dir/dump.xml').read())
pick = lambda x, y: (server.pick_at(n, x, y) or {}).get('i')
assert pick(900, 700) == 4      # the button, not the card or the frame around it
assert pick(100, 500) == 3      # the card
assert pick(700, 2300) == 2     # the bare view: no id, no text, still the node there
assert pick(540, 2300) == 2     # left edge belongs to the box ...
assert pick(539, 2300) == 1     # ... the right edge does not
assert pick(1080, 100) is None  # past the right edge of the screen
z = [dict(n[0], i=0, bounds=[0, 0, 0, 0]), dict(n[0], i=1, depth=1, bounds=[10, 10, 20, 20]), dict(n[0], i=2, depth=2, bounds=[10, 10, 20, 20]), dict(n[0], i=3, depth=2, bounds=[10, 10, 20, 20])]
assert server.pick_at(z, 0, 0) is None             # an empty box is never picked
assert server.pick_at(z, 15, 15)['i'] == 3         # a tie: deeper, then later
print('pick ok')"
begin "studio: the node under a point is the smallest box holding it"
status_is 0; has out.txt "pick ok"
verdict

dev_case studio-ui-android
nested_dump > "$case_dir/adb/dump-1.xml"
studio_get /api/ui YUKTI_PLATFORM=android
begin "studio: /api/ui on Android reads the dump - nodes, units, and the old list"
status_is 0; fake_used
answer 'a["outcome"] == "ok" and a["ok"] is True and a["units"] == "px"'
answer '[n["id"] for n in a["nodes"]] == ["", "today-tab", "", "card", "card-add"]'
answer '[e["label"] for e in a["elements"]] == ["Today", "Water card", "Add"]'
answer 'a["raw"].startswith("<?xml")'
verdict

ios_case studio-ui-ios
tree "$case_dir/idb/desc-1.json" "$(itext email 100 '"ada@example.com"')"
studio_get /api/ui YUKTI_PLATFORM=ios PATH="$ROOT/tests/fake-sdk/idb-bin:$PATH"
begin "studio: /api/ui on iOS - the old list as before, and the id from AXUniqueId"
status_is 0
answer 'a["outcome"] == "ok" and a["units"] == "pt"'
answer 'a["elements"] == [{"label": "ada@example.com", "type": "TextField", "x": 190, "y": 120}]'
answer '[n["id"] for n in a["nodes"]] == ["email"]'
[ -s "$case_dir/idb/log" ] || no "the fake idb was never called"
verdict

ios_case studio-inspect-ios
mkdir -p "$case_dir/xcrun"
tree "$case_dir/idb/desc-1.json" "$(itext email 100 '"ada@example.com"')"
studio_get /api/inspect YUKTI_PLATFORM=ios PATH="$ROOT/tests/fake-sdk/xcrun-bin:$ROOT/tests/fake-sdk/idb-bin:$PATH" \
  FAKE_XCRUN_DIR="$case_dir/xcrun"
begin "studio: /api/inspect on iOS - simulator screenshot, idb tree, boxes in the device's points"
status_is 0
answer '__import__("base64").b64decode(a["png"]).startswith(b"\x89PNG")'
answer 'a["outcome"] == "ok" and a["units"] == "pt" and (a["pt_w"], a["pt_h"]) == (402, 874)'
answer '[n["id"] for n in a["nodes"]] == ["email"]'
has xcrun/log "screenshot"
[ -s "$case_dir/idb/log" ] || no "the fake idb was never called"
verdict

dev_case studio-ui-not-read
: > "$case_dir/adb/running"     # a helper holds the device: every dump comes back empty
studio_get /api/ui YUKTI_PLATFORM=android
begin "studio: /api/ui when the screen cannot be read - not_read with the engine's reason"
status_is 0; fake_used
answer 'a["outcome"] == "not_read" and a["ok"] is False and a["elements"] == [] and a["nodes"] == []'
answer '"uiautomator produced no usable dump" in a["error"] and "\x1b" not in a["error"]'
verdict

dev_case studio-inspect-android
nested_dump > "$case_dir/adb/dump-1.xml"
studio_get /api/inspect YUKTI_PLATFORM=android
begin "studio: /api/inspect - the screenshot and the tree in one answer"
status_is 0; fake_used
answer '__import__("base64").b64decode(a["png"]).startswith(b"\x89PNG")'
answer 'a["outcome"] == "ok" and a["units"] == "px" and len(a["nodes"]) == 5 and "raw" not in a'
answer 'all(k in a for k in ("png_w", "png_h", "pt_w", "pt_h"))'
has adb/log "exec-out screencap"
verdict

dev_case studio-inspect-no-shot
nested_dump > "$case_dir/adb/dump-1.xml"
echo fail > "$case_dir/adb/screencap"
studio_get /api/inspect YUKTI_PLATFORM=android
begin "studio: /api/inspect without a screenshot - not_read, and no tree read for it"
status_is 0; fake_used
answer 'a["outcome"] == "not_read" and a["error"] and "png" not in a'
lacks adb/log "uiautomator dump"
verdict

# ── a text check limited to one element: "in" (#102) ────────────────────────
# The screen of the issue: a greeting with its own id and, elsewhere on the
# screen, a card whose text also holds the name. A check written without "in"
# passes on the card; with "in" only the greeting and what lies within it count.
# tnode <id> <text> <x1,y1,x2,y2> - a node at a given place; an empty id is none.
tnode(){ printf '<node index="0" text="%s" resource-id="%s" class="android.widget.TextView" package="com.example" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[%s][%s]" />' \
  "$2" "${1:+com.example:id/$1}" "$(printf '%s' "$3" | cut -d, -f1-2)" "$(printf '%s' "$3" | cut -d, -f3-4)"; }
IN_ROOT="$(tnode "" "" 0,0,1080,2400)"
IN_BOX="$(tnode greeting "" 0,100,1080,300)"
IN_HI="$(tnode "" "Good morning, Ada!" 40,150,1040,250)"
IN_BARE="$(tnode "" "Good morning!" 40,150,1040,250)"
IN_CARD="$(tnode "" "Ada, your plan is ready" 40,900,1040,1000)"

dev_case in-pass
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX" "$IN_HI" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": ", Ada!", "match": "contains", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: the text inside the element passes"
status_is 0; fake_used; has out.txt "assert (contains) in 'greeting': ', Ada!' on screen at 540 200"
verdict

# The false green of the issue: without "in" the card answers for the greeting.
dev_case in-control
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX" "$IN_BARE" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "match": "contains" }'
run_flow "$case_dir/flow.json"
begin "in: without it, the text of another element passes (the case for the key)"
status_is 0; has out.txt "assert (contains): 'Ada' on screen at 540 950"
verdict

dev_case in-elsewhere
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX" "$IN_BARE" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: the same text in another element does not count"
status_is 1; has out.txt "assert FAILED (contains match): 'Ada' not in the element with id 'greeting'"
verdict

# The element itself is a candidate: a text view that carries the id and the text.
dev_case in-self
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$(tnode greeting "Good morning, Ada!" 0,100,1080,300)" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Good morning, Ada!", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: the element named by id may hold the text itself"
status_is 0; has out.txt "assert (exact) in 'greeting'"
verdict

dev_case in-no-id
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_HI" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: a missing element is named in the words of tapId"
status_is 1; has out.txt "assert FAILED: no element with id 'greeting' (named by \"in\")"; lacks out.txt "in the tree at"; lacks out.txt "outside the screen"
verdict

# A namesake of zero size is not the element: the next one with the id is.
dev_case in-zero-namesake
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$(tnode greeting "" 500,50,500,50)" "$IN_BOX" "$IN_HI"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": ", Ada!", "match": "contains", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: an element of zero size is skipped for the next one with the id"
status_is 0; has out.txt "on screen at 540 200"
verdict

dev_case in-not-pass
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX" "$IN_BARE" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: assertNotText ignores the same text in another element"
status_is 0; has out.txt "assertNot (contains) in 'greeting': 'Ada' not in that element"
verdict

dev_case in-not-fail
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX" "$IN_HI"
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: assertNotText fails on the text inside the element"
status_is 1; has out.txt "assertNot FAILED (contains match): 'Ada' IS in the element with id 'greeting', at 540 200"
verdict

dev_case in-not-no-id
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: assertNotText cannot pass on an element that is not there"
status_is 1; has out.txt "assertNot FAILED: no element with id 'greeting'"
verdict

dev_case in-wait-arrives
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_CARD"
screen "$case_dir/adb/dump-2.xml" "$IN_ROOT" "$IN_BOX" "$IN_BARE" "$IN_CARD"
screen "$case_dir/adb/dump-3.xml" "$IN_ROOT" "$IN_BOX" "$IN_HI" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": ", Ada!", "match": "contains", "in": "greeting", "timeout": 5 }'
run_flow "$case_dir/flow.json"
begin "in: waitFor keeps polling through a missing element and a text not yet in it"
status_is 0; has out.txt "waitFor (contains match) in 'greeting': ', Ada!' on screen at 540 200"
reads_are 3
verdict

dev_case in-wait-elsewhere
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX" "$IN_BARE" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Ada", "match": "contains", "in": "greeting", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "in: waitFor times out naming the element that is there without the text"
status_is 1; has out.txt "'Ada' not on screen after 1s - not in the element with id 'greeting'"
verdict

dev_case in-wait-no-id
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Ada", "match": "contains", "in": "greeting", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "in: waitFor times out naming the missing element"
status_is 1; has out.txt "'Ada' not on screen after 1s - no element with id 'greeting' (named by \"in\")"; lacks out.txt "in the tree at"; lacks out.txt "outside the screen"
verdict

# "in" with a full resource-id (#177): two elements share the segment, the
# app's first in the tree. The full id picks the system dialog's message, not
# the first namesake, and the app's full id looks only inside the app's element.
pnode(){ printf '<node index="0" text="%s" resource-id="%s:id/permission_message" class="android.widget.TextView" package="%s" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[%s][%s]" />' \
  "$2" "$1" "$1" "$(printf '%s' "$3" | cut -d, -f1-2)" "$(printf '%s' "$3" | cut -d, -f3-4)"; }
IN_APPMSG="$(pnode com.example "Allow notifications?" 0,100,1080,300)"
IN_SYSMSG="$(pnode com.android.permissioncontroller "Allow the app to access your calendar?" 0,1000,1080,1200)"
dev_case in-full-resource-id
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_APPMSG" "$IN_SYSMSG"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "calendar", "match": "contains", "in": "com.android.permissioncontroller:id/permission_message" }'
run_flow "$case_dir/flow.json"
begin "in: a full resource-id picks its own element when another app shares the segment"
status_is 0; fake_used; has out.txt "on screen at 540 1100"
verdict
dev_case in-full-resource-id-other-package
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_APPMSG" "$IN_SYSMSG"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "calendar", "match": "contains", "in": "com.example:id/permission_message" }'
run_flow "$case_dir/flow.json"
begin "in: the full resource-id of the app looks only inside the app's element"
status_is 1; has out.txt "not in the element with id 'com.example:id/permission_message'"
verdict

# A child one pixel past its container (#226): bounds are dp rounded to pixels,
# so a cell laid out flush with its row ends a pixel below it. The numbers are
# the run's. One pixel is inside; two are not.
IN_ROW="$(tnode week-row "" 84,328,996,585)"
dev_case in-one-pixel-over
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_ROW" "$(tnode "" "Tue" 390,418,490,586)"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Tue", "in": "week-row", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "in: a child one pixel past its container's edge is in it"
status_is 0; fake_used; has out.txt "waitFor (exact match) in 'week-row': 'Tue' on screen at 440 502"
verdict
dev_case in-two-pixels-over
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_ROW" "$(tnode "" "Tue" 82,418,182,587)"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Tue", "in": "week-row", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "in: a child two pixels past its container's edge is not in it"
status_is 1; has out.txt "'Tue' not on screen after 1s - not in the element with id 'week-row'"
verdict
# A cell scrolled past the edge of the strip: the dump gives it crossed corners,
# here one pixel below the strip as well. It gets no pixel and stays outside,
# as before: a tap on a part of its label is "no element", not "a part of a
# longer text in the element", which would send the author after a link.
dev_case in-crossed-corners
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_ROW" "$(tnode "" "Sat" 189,418,89,586)"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Sa", "in": "week-row" }'
run_flow "$case_dir/flow.json"
begin "in: a node with crossed corners one pixel past the edge is not in the element"
status_is 1; has out.txt "no element matching 'Sa' on the screen in the element with id 'week-row'"; lacks out.txt "part of a longer text"
verdict

# iOS: the same contract by frame and accessibility identifier.
ilabel(){ printf '{"type":"StaticText","role_description":"text","AXUniqueId":"%s","AXLabel":"%s","frame":{"x":%s,"y":%s,"width":%s,"height":%s}}' "$1" "$2" $(printf '%s' "$3" | tr , ' '); }
I_BOX="$(ilabel greeting "" 0,60,402,100)"
I_HI="$(ilabel "" "Good morning, Ada!" 20,80,360,40)"
I_BARE="$(ilabel "" "Good morning!" 20,80,360,40)"
I_CARD="$(ilabel "" "Ada, your plan is ready" 20,400,360,40)"

ios_case ios-in-pass
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I_BOX" "$I_HI" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": ", Ada!", "match": "contains", "in": "greeting" }'
run_ios "$case_dir/flow.json"
begin "in on iOS: the text inside the element passes"
status_is 0; has out.txt "assert (contains) in 'greeting': ', Ada!' on screen at 200 100"
verdict

ios_case ios-in-elsewhere
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I_BOX" "$I_BARE" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_ios "$case_dir/flow.json"
begin "in on iOS: the same text in another element does not count"
status_is 1; has out.txt "'Ada' not in the element with id 'greeting'"
verdict

# State by id on iOS (#103): the Selected trait, the checked word in the value.
istate(){ printf '{"type":"%s","role_description":"%s","AXUniqueId":"%s","AXLabel":"%s","AXValue":"%s","traits":%s,"frame":{"x":20,"y":%s,"width":360,"height":44}}' \
  "$2" "$(printf '%s' "$2" | tr 'A-Z' 'a-z')" "$1" "$1" "$4" "$5" "$3"; }

ios_case ios-state-selected
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate day Button 200 "" '["Button"]')" "$(istate week Button 300 "" '["Button","Selected"]')"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "week", "selected": true }' '{ "do": "assertId", "value": "day", "selected": false }' '{ "do": "assertId", "value": "day", "selected": true }'
run_ios "$case_dir/flow.json"
begin "assertId selected on iOS: the Selected trait, and the same flow red on the other tab"
status_is 1; has out.txt "'week' on screen at 200 322, selected"; has out.txt "'day' on screen at 200 222, not selected"
has out.txt "assert FAILED: 'day' is not selected"
verdict

ios_case ios-state-checked
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate remind Switch 200 1 '["Button"]')" "$(istate agree Other 300 'checkbox, checked' '[]')" \
  "$(istate items Other 500 'unchecked, 5 items' '[]')" "$(istate plain Other 400 "" '[]')"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "remind", "checked": true }' '{ "do": "assertId", "value": "agree", "checked": true }' \
  '{ "do": "assertId", "value": "items", "checked": false }' '{ "do": "assertId", "value": "plain", "checked": false }'
run_ios "$case_dir/flow.json"
begin "assertId checked on iOS: a switch by 1, a checkbox by the part of its value, no state fails by name"
status_is 1; has out.txt "'remind' on screen at 200 222, checked"; has out.txt "'agree' on screen at 200 322, checked"
has out.txt "'items' on screen at 200 522, not checked"
has out.txt "assert FAILED: 'plain' has no checked state"
verdict

ios_case ios-in-no-id
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I_HI" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_ios "$case_dir/flow.json"
begin "in on iOS: a missing element is named in the words of tapId"
status_is 1; has out.txt "assertNot FAILED: no element with id 'greeting' (named by \"in\")"; lacks out.txt "in the tree at"; lacks out.txt "outside the screen"
verdict

# The builder.
new_case in-check
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "in": "${YUKTI_TEST_IN}" }' \
  '{ "do": "assertNotText", "value": "Ada", "in": "greeting" }' '{ "do": "waitFor", "value": "Ada", "in": "greeting" }'
expect "check: in on the three text checks builds, a variable filled" 0 " - 3 steps" \
  env YUKTI_TEST_IN=greeting "$YUKTI" flow --check "$case_dir/flow.json"

new_case shows-check
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "12a!", "shows": "${YUKTI_TEST_SHOWS}" }' \
  '{ "do": "type", "value": "5", "shows": 5 }'
expect "check: shows on type builds, a variable filled, a number taken as text" 0 " - 2 steps" \
  env YUKTI_TEST_SHOWS=12 "$YUKTI" flow --check "$case_dir/flow.json"

new_case shows-wrong-step
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "amount", "shows": "12" }'
expect "check: shows on a step that does not take it is refused" 1 \
  "step 1 'tapId': step 'tapId' does not take \"shows\" - only type does" check "$case_dir/flow.json"

new_case shows-empty
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "ab", "shows": "" }'
expect "check: an empty shows is refused" 1 \
  "step 1 'type': \"shows\" is empty - a field that shows nothing new cannot be told from a field the keys never reached" check "$case_dir/flow.json"

new_case shows-not-text
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "12a!", "shows": ["12"] }'
expect "check: a shows that is not text is refused" 1 \
  "step 1 'type': \"shows\" is the text the field holds once the value is typed" check "$case_dir/flow.json"

new_case state-check
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "week", "selected": true, "checked": false }' '{ "do": "waitForId", "value": "week", "selected": true }'
expect "check: selected and checked on assertId and waitForId build" 0 " - 2 steps" check "$case_dir/flow.json"

new_case state-wrong-step
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "week", "selected": true }'
expect "check: a state on a step that does not take it is refused" 1 \
  "step 1 'tapId': step 'tapId' does not take \"selected\" - only assertId, waitForId do" check "$case_dir/flow.json"

new_case state-not-bool
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "week", "checked": "false" }'
expect "check: a state that is not true or false is refused" 1 \
  "step 1 'assertId': \"checked\" is true or false, got \"false\"" check "$case_dir/flow.json"

new_case in-wrong-step
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "Ada", "in": "greeting" }'
expect "check: in on a step that does not take it is refused" 1 \
  "step 1 'tapId': step 'tapId' does not take \"in\" - only assertText, assertNotText, waitFor, tapText, assertCount, assertCountId, assertNumber do" check "$case_dir/flow.json"

new_case tap-in-timeout
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note", "timeout": 5 }'
expect "check: tapText with in does not scroll, so a timeout with it is refused" 1 \
  "step 1 'tapText' takes \"in\" or \"timeout\", not both" check "$case_dir/flow.json"

new_case in-empty
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "in": " " }'
expect "check: an empty in is refused" 1 \
  "step 1 'assertText': \"in\" is empty - name the id of the element or drop the key" check "$case_dir/flow.json"

new_case in-not-text
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "in": { "id": "greeting" } }'
expect "check: an in that is not text is refused" 1 \
  "step 1 'assertText': \"in\" is the id of the element the text has to be in" check "$case_dir/flow.json"

new_case in-unset-var
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "in": "${YUKTI_TEST_IN}" }'
expect "check: an in with a variable that is not set is refused" 1 \
  "\$YUKTI_TEST_IN is not set" env -u YUKTI_TEST_IN "$YUKTI" flow --check "$case_dir/flow.json"

# ── a link that is part of a longer text: tapText with "in" (#146) ─────────
# A note whose last words are a link. React Native gives the nested Text with
# accessibilityRole="link" a virtual node of its own: no resource id, the link's
# words as content-desc, its own bounds, clickable - by the React Native source,
# not measured yet. Without the role the note is one TextView and the link has
# no bounds at all (measured, Android 15).
# lnode <desc> <x1,y1,x2,y2> - such a virtual node.
lnode(){ printf '<node index="0" text="" resource-id="" class="android.view.View" package="com.example" content-desc="%s" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[%s][%s]" />' \
  "$1" "$(printf '%s' "$2" | cut -d, -f1-2)" "$(printf '%s' "$2" | cut -d, -f3-4)"; }
LN_TEXT="By continuing you agree to the Terms of Use and the Privacy Policy."
LN_NOTE="$(tnode consent-note "$LN_TEXT" 40,1000,1040,1200)"
LN_LINK="$(lnode "Terms of Use" 400,1120,900,1180)"

dev_case tap-in-link
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$LN_NOTE" "$LN_LINK"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: the link's own node inside the note takes the tap, not the note's centre"
status_is 0; has out.txt "tap 'Terms of Use' in 'consent-note'"; has adb/log "input tap 650 1150"; lacks adb/log "input tap 540 1100"
verdict

# The node order does not decide it: the link listed before the note still wins.
dev_case tap-in-link-first
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$LN_LINK" "$LN_NOTE"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "terms of use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: the link wins whatever the order of the nodes, case folded as tapText always does"
status_is 0; has adb/log "input tap 650 1150"
verdict

# The false green of the issue: without "in" and without the link's node the
# centre of the note is tapped and the step passes.
dev_case tap-in-control
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$LN_NOTE"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use" }'
run_flow "$case_dir/flow.json"
begin "tapText in: without it, the words inside the note tap the note's centre (the case for the key)"
status_is 0; has adb/log "input tap 540 1100"
verdict

dev_case tap-in-no-node
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$LN_NOTE"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: words with no element of their own fail by name, nothing is tapped"
status_is 1; has out.txt "'Terms of Use' is part of a longer text in the element with id 'consent-note' and has no element of its own to tap"
has out.txt 'accessibilityRole="link"'; lacks adb/log "input tap"
verdict

dev_case tap-in-elsewhere
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$(tnode consent-note "By continuing you agree." 40,1000,1040,1200)" "$(lnode "Terms of Use" 400,1520,900,1580)"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: the same words outside the element do not count"
status_is 1; has out.txt "no element matching 'Terms of Use' on the screen in the element with id 'consent-note'"; lacks adb/log "input tap"
verdict

dev_case tap-in-no-id
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$(tnode "" "$LN_TEXT" 40,1000,1040,1200)" "$LN_LINK"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: a missing element is named in the words of tapId"
status_is 1; has out.txt "no element with id 'consent-note'"; lacks adb/log "input tap"
verdict

# The element is a candidate when its whole text is the value: a button inside
# a card, named by the card, is still tapped.
dev_case tap-in-whole
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$(tnode consent-note "Terms of Use" 40,1000,1040,1200)"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: the element itself is tapped when its whole text is the value"
status_is 0; has adb/log "input tap 540 1100"
verdict

# The id on a view around the text, not on the text: the text inside it is a
# longer text all the same, and its centre is not the link.
dev_case tap-in-wrapper
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$(tnode consent-note "" 20,980,1060,1220)" "$(tnode "" "$LN_TEXT" 40,1000,1040,1200)"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: an id on a view around the text does not turn the text's centre into the link"
status_is 1; has out.txt "has no element of its own to tap"; lacks adb/log "input tap"
verdict

# The id on a view around the text, and the link has its node: the link is tapped.
dev_case tap-in-wrapper-link
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$(tnode consent-note "" 20,980,1060,1220)" "$(tnode "" "$LN_TEXT" 40,1000,1040,1200)" "$LN_LINK"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: an id on a view around the text, the link inside it takes the tap"
status_is 0; has adb/log "input tap 650 1150"
verdict

# Two links with the same words: the first in the tree, as equal matches always go.
dev_case tap-in-tie
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$LN_NOTE" "$(lnode "Terms of Use" 60,1020,360,1080)" "$LN_LINK"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: of two links with the same words the first in the tree takes the tap"
status_is 0; has adb/log "input tap 210 1050"; lacks adb/log "input tap 650 1150"
verdict

# The link has its node and the node has no size: not a missing role.
dev_case tap-in-zero-link
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$LN_NOTE" "$(lnode "Terms of Use" 400,1120,400,1120)"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_flow "$case_dir/flow.json"
begin "tapText in: a link node of no size is not on the screen, and the message does not blame the role"
status_is 1; has out.txt "no element matching 'Terms of Use' on the screen in the element with id 'consent-note'"; lacks out.txt "accessibilityRole"; lacks adb/log "input tap"
verdict

# iOS: the link is an element with its own frame (RCTParagraphComponentAccessibilityProvider).
# Written from the React Native source, not measured on a simulator yet.
ilnote='{"type":"StaticText","role_description":"text","AXUniqueId":"consent-note","AXLabel":"By continuing you agree to the Terms of Use and the Privacy Policy.","frame":{"x":20,"y":500,"width":350,"height":80}}'
illink='{"type":"Link","role_description":"link","AXUniqueId":null,"AXLabel":"Terms of Use","frame":{"x":150,"y":550,"width":160,"height":20}}'
iroot='{"type":"Application","role_description":"application","AXUniqueId":null,"AXLabel":"App","frame":{"x":0,"y":0,"width":402,"height":874}}'

ios_case ios-tap-in-link
tree "$case_dir/idb/desc-1.json" "$iroot" "$ilnote" "$illink"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_ios "$case_dir/flow.json"
begin "tapText in on iOS: the link's own element takes the tap"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 230 560"
verdict

ios_case ios-tap-in-no-node
tree "$case_dir/idb/desc-1.json" "$iroot" "$ilnote"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_ios "$case_dir/flow.json"
begin "tapText in on iOS: words with no element of their own fail by name"
status_is 1; has out.txt "has no element of its own to tap"; lacks idb/log "ui tap "
verdict

ios_case ios-tap-in-wrapper
tree "$case_dir/idb/desc-1.json" "$iroot" '{"type":"Other","role_description":"group","AXUniqueId":"consent-note","AXLabel":null,"frame":{"x":10,"y":490,"width":370,"height":100}}' "$(printf '%s' "$ilnote" | sed 's/"AXUniqueId":"consent-note"/"AXUniqueId":null/')"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_ios "$case_dir/flow.json"
begin "tapText in on iOS: an id on a view around the text does not turn the text's centre into the link"
status_is 1; has out.txt "has no element of its own to tap"; lacks idb/log "ui tap "
verdict

ios_case ios-tap-in-zero-link
tree "$case_dir/idb/desc-1.json" "$iroot" "$ilnote" '{"type":"Link","role_description":"link","AXUniqueId":null,"AXLabel":"Terms of Use","frame":{"x":150,"y":550,"width":0,"height":0}}'
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note" }'
run_ios "$case_dir/flow.json"
begin "tapText in on iOS: a link of no size is not on the screen, and the message does not blame the role"
status_is 1; has out.txt "no element matching 'Terms of Use' on the screen in the element with id 'consent-note'"; lacks out.txt "accessibilityRole"; lacks idb/log "ui tap "
verdict

# ── setPermission (#51) ─────────────────────────────────────────────────────
# perm_case <name> - an Android case with a config whose variant "app" is
# com.example, and a manifest that asks for notifications, camera and fine
# location; a case rewrites `requested` or `sdk` when it needs another device.
perm_case(){ dev_case "$1"
  printf '%s' '{"platform":"android","variants":{"app":{"platform":"android","package":"com.example"}}}' > "$case_dir/cfg.json"
  printf '%s\n' android.permission.INTERNET android.permission.POST_NOTIFICATIONS android.permission.CAMERA \
    android.permission.ACCESS_FINE_LOCATION android.permission.health.READ_STEPS android.permission.health.READ_HEART_RATE > "$case_dir/adb/requested"; }
run_perm(){ run_flow "$1" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json"; }

perm_case perm-denied
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "notifications", "state": "denied" }'
run_perm "$case_dir/flow.json"
begin "setPermission: denied revokes and marks it user-fixed, so the app is not asked again"
status_is 0; has out.txt "permission notifications denied for com.example"
has adb/log "shell pm revoke com.example android.permission.POST_NOTIFICATIONS; pm set-permission-flags com.example android.permission.POST_NOTIFICATIONS user-set user-fixed"
verdict

perm_case perm-granted
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: granted clears the flags and grants"
status_is 0; has adb/log "shell pm clear-permission-flags com.example android.permission.CAMERA user-set user-fixed; pm grant com.example android.permission.CAMERA"
verdict

perm_case perm-unset
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "unset" }'
run_perm "$case_dir/flow.json"
begin "setPermission: unset revokes and clears the flags, so the dialog comes up again"
status_is 0; has adb/log "shell pm revoke com.example android.permission.CAMERA; pm clear-permission-flags com.example android.permission.CAMERA user-set user-fixed"
verdict

# Location is fine and coarse; the app asks for fine only, and only fine is set.
perm_case perm-several
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "location", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: a name of several permissions sets the ones the manifest asks for"
status_is 0; has adb/log "pm grant com.example android.permission.ACCESS_FINE_LOCATION"; lacks adb/log "ACCESS_COARSE_LOCATION"
verdict

# The partial grant of the issue: steps allowed, heart rate refused.
perm_case perm-partial
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "android.permission.health.READ_STEPS", "state": "granted" }' \
  '{ "do": "setPermission", "value": "android.permission.health.READ_HEART_RATE", "state": "denied" }'
run_perm "$case_dir/flow.json"
begin "setPermission: Android names with a dot write a partial grant"
status_is 0; has adb/log "pm grant com.example android.permission.health.READ_STEPS"; has adb/log "pm revoke com.example android.permission.health.READ_HEART_RATE"
verdict

perm_case perm-health
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "health", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: health sets every Health Connect permission the app asks for"
status_is 0; has out.txt "(2: android.permission.health.READ_STEPS android.permission.health.READ_HEART_RATE)"
verdict

perm_case perm-not-asked
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "microphone", "state": "denied" }'
run_perm "$case_dir/flow.json"
begin "setPermission: a permission the manifest does not ask for fails by name"
status_is 1; has out.txt "setPermission: 'com.example' does not ask for microphone (android.permission.RECORD_AUDIO)"; lacks adb/log "pm revoke"
verdict

perm_case perm-refused
printf '%s\n' 'Exception occurred while executing: java.lang.SecurityException: grant' > "$case_dir/adb/pm-refuses"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: pm's refusal in words is a failure, whatever its exit status"
status_is 1; has out.txt "the device refused android.permission.CAMERA for 'com.example': Exception occurred"
verdict

perm_case perm-old-android
echo 31 > "$case_dir/adb/sdk"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "notifications", "state": "denied" }' '{ "do": "launch", "value": "app" }'
run_perm "$case_dir/flow.json"
begin "setPermission: a permission older Android does not have skips the rest of the flow, out loud"
status_is 0; has out.txt "skipped: platform: notifications are a permission from Android 13 (API 33), this device is API 31 - the rest of the flow is skipped with it"
has out.txt "step 2 'launch' skipped: platform:"; lacks adb/log "pm revoke"; lacks adb/log "monkey"
has res/flow.xml '<skipped message="platform: notifications are a permission'; lacks res/flow.xml "condition not met"
has out.txt "flow skipped from step 1: platform:"; lacks out.txt "flow complete"
verdict

# Before Android 13 pm has no permission flags: a grant still works...
perm_case perm-old-granted
echo 31 > "$case_dir/adb/sdk"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: before Android 13 a grant is a plain pm grant"
status_is 0; has adb/log "shell pm grant com.example android.permission.CAMERA"; lacks adb/log "permission-flags"
verdict

# ...and denied, which lives in those flags, is skipped by name.
perm_case perm-old-denied
echo 32 > "$case_dir/adb/sdk"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "denied" }'
run_perm "$case_dir/flow.json"
begin "setPermission: before Android 13 denied is skipped, not half done"
status_is 0; has out.txt "platform: denied needs pm set-permission-flags, from Android 13 (API 33), this device is API 32"; lacks adb/log "pm revoke"
verdict

perm_case perm-reminders
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "reminders", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: reminders on Android is a platform skip"
status_is 0; has res/flow.xml 'message="platform: Android has no reminders permission"'
verdict

# The state is read back: a pm that answers nothing and changes nothing fails.
perm_case perm-not-taken
: > "$case_dir/adb/pm-ignores"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: a permission that did not take the state is a failure, read back from the device"
status_is 1; has out.txt "setPermission: the device does not hold granted for 'com.example' after the step - android.permission.CAMERA: not granted"
lacks res/flow.xml "AppGone"
verdict

# A denied permission set to unset loses its flags as well as its grant.
perm_case perm-denied-then-unset
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "denied" }' '{ "do": "setPermission", "value": "camera", "state": "unset" }'
run_perm "$case_dir/flow.json"
begin "setPermission: unset after denied clears what denied left"
status_is 0; has out.txt "permission camera unset for com.example"
verdict

# A work profile lists the app's permissions again under User 10; pm without
# --user acts on User 0, and that is the one read back.
perm_case perm-work-profile
: > "$case_dir/adb/user10"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: the read back is User 0, not a work profile listed after it"
status_is 0; has out.txt "permission camera granted for com.example"
verdict

perm_case perm-health-old
echo 33 > "$case_dir/adb/sdk"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "health", "state": "granted" }' '{ "do": "launch", "value": "app" }'
run_perm "$case_dir/flow.json"
begin "setPermission: health before Android 14 skips the rest of the flow"
status_is 0; has out.txt "platform: health is a permission of the system from Android 14 (API 34), this device is API 33"
has out.txt "flow skipped from step 1"; lacks adb/log "pm grant"; lacks adb/log "monkey"
verdict

perm_case perm-motion-old
echo 28 > "$case_dir/adb/sdk"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "motion", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: motion before Android 10 is a platform skip"
status_is 0; has out.txt "platform: motion is a permission from Android 10 (API 29), this device is API 28"
verdict

perm_case perm-not-installed
: > "$case_dir/adb/requested"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: a package the device lists no permissions for asks whether it is installed"
status_is 1; has out.txt "the device lists no permissions for 'com.example' - is it installed?"
verdict

# On a device dumpsys goes on for thousands of lines after the manifest; the
# reader of the list must take them all, or tr fails on the full pipe and
# pipefail throws the list away (#168).
perm_case perm-long-dumpsys
echo 3000 > "$case_dir/adb/filler"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: the manifest is found when dumpsys goes on for more than a pipe holds"
status_is 0; has out.txt "permission camera granted for com.example"; lacks out.txt "is it installed?"
verdict

perm_case perm-health-not-asked
printf '%s\n' android.permission.INTERNET android.permission.CAMERA > "$case_dir/adb/requested"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "health", "state": "granted" }'
run_perm "$case_dir/flow.json"
begin "setPermission: health the app does not ask for is named once"
status_is 1; has out.txt "'com.example' does not ask for health - its manifest"; lacks out.txt "health (health)"
verdict

perm_case perm-skip-in-include
flow_file "$case_dir/inc.json" '{ "do": "setPermission", "value": "reminders", "state": "granted" }' '{ "do": "wait", "value": "1" }'
flow_file "$case_dir/flow.json" '{ "do": "include", "value": "inc.json" }' '{ "do": "wait", "value": "1", "when": { "platform": "android" } }' '{ "do": "launch", "value": "app" }'
run_perm "$case_dir/flow.json"
begin "setPermission: a platform skip inside a block skips the rest of the flow, numbered through"
status_is 0; has out.txt "step 2 'wait' skipped: platform:"; has out.txt "step 3 'wait' skipped: platform:"
has out.txt "step 4 'launch' skipped: platform:"; has out.txt "flow skipped from step 1"; lacks adb/log "monkey"
verdict

# A grant leaves a running app running: a failure after it still looks for a
# crash. A revoke stops the app, and the failure names that step instead.
perm_case perm-grant-not-a-stop
flow_file "$case_dir/flow.json" '{ "do": "launch", "value": "app" }' '{ "do": "setPermission", "value": "camera", "state": "granted" }' '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_perm "$case_dir/flow.json"
begin "setPermission: a grant after launch is not where the app stopped"
status_is 1; lacks res/flow.xml "stopped by step"; has res/flow.xml "it was gone when the step failed"
verdict

perm_case perm-revoke-is-a-stop
flow_file "$case_dir/flow.json" '{ "do": "launch", "value": "app" }' '{ "do": "setPermission", "value": "camera", "state": "denied" }' '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_perm "$case_dir/flow.json"
begin "setPermission: denied after launch is where the app stopped, not a crash"
status_is 1; has res/flow.xml "app: com.example not running - stopped by step 2"; lacks res/flow.xml "it was gone"
verdict

perm_case perm-state-on-assert
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "week", "selected": true, "state": "granted" }'
expect "check: a state on another step is refused even next to selected" 1 \
  "step 'assertId' does not take \"state\" - only setPermission does" check "$case_dir/flow.json"

perm_case perm-no-variant
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "denied" }'
run_flow "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "setPermission: a run with no variant does not know whose permission it is"
status_is 1; has out.txt "setPermission: this run does not know which app 'camera' is for"
verdict

new_case perm-check-state
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "allowed" }'
expect "check: a state that is not granted, denied or unset is refused" 1 \
  "\"state\" is granted, denied, unset, got \"allowed\"" check "$case_dir/flow.json"

new_case perm-check-name
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camra", "state": "granted" }'
expect "check: a permission the engine does not know is refused" 1 \
  "'camra' is not a permission the engine knows" check "$case_dir/flow.json"

new_case perm-check-no-state
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera" }'
expect "check: setPermission without a state is refused" 1 \
  "\"state\" is granted, denied, unset, got nothing" check "$case_dir/flow.json"

new_case perm-check-wrong-step
flow_file "$case_dir/flow.json" '{ "do": "launch", "value": "app", "state": "granted" }'
expect "check: a state on another step is refused" 1 \
  "step 'launch' does not take \"state\" - only setPermission does" check "$case_dir/flow.json"

# iOS: simctl privacy for what it covers, applesimutils for camera,
# notifications and health. Written from the documentation, not measured.
iperm_case(){ ios_case "$1"; mkdir -p "$case_dir/xcrun"
  printf '%s' '{"platform":"ios","variants":{"app":{"platform":"ios","bundleId":"com.example.app"}}}' > "$case_dir/cfg.json"; }
run_iperm(){ local f="$1" bin="$2"; run_ios "$f" PATH="$ROOT/tests/fake-sdk/xcrun-bin:$bin$ROOT/tests/fake-sdk/idb-bin:$PATH" \
  FAKE_XCRUN_DIR="$case_dir/xcrun" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json"; }

iperm_case ios-perm-privacy
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "photos", "state": "denied" }'
run_iperm "$case_dir/flow.json" ""
begin "setPermission on iOS: photos goes through simctl privacy, denied is revoke"
status_is 0; has xcrun/log "simctl privacy FAKE-UDID revoke photos com.example.app"
verdict

iperm_case ios-perm-asu
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "notifications", "state": "granted" }'
run_iperm "$case_dir/flow.json" "$ROOT/tests/fake-sdk/applesimutils-bin:"
begin "setPermission on iOS: notifications go through applesimutils"
status_is 0; has xcrun/log "applesimutils --byId FAKE-UDID --bundle com.example.app --setPermissions notifications=YES"
verdict

iperm_case ios-perm-no-asu
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "denied" }'
run_iperm "$case_dir/flow.json" ""
begin "setPermission on iOS: without applesimutils, camera stops with a hint"
status_is 1; has out.txt "setPermission: camera on iOS needs applesimutils"; has out.txt "brew install applesimutils"
verdict

iperm_case ios-perm-asu-refuses
printf '%s\n' 'Unable to find simulator' > "$case_dir/xcrun/asu-refuses"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "camera", "state": "granted" }'
run_iperm "$case_dir/flow.json" "$ROOT/tests/fake-sdk/applesimutils-bin:"
begin "setPermission on iOS: a refusal of applesimutils is a failure with its words"
status_is 1; has out.txt "setPermission: applesimutils refused camera=YES for 'com.example.app': Unable to find simulator"
verdict

iperm_case ios-perm-unset
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "location", "state": "unset" }'
run_iperm "$case_dir/flow.json" ""
begin "setPermission on iOS: unset is simctl privacy reset"
status_is 0; has xcrun/log "simctl privacy FAKE-UDID reset location com.example.app"
verdict

iperm_case ios-perm-refused
printf '%s\n' 'Invalid service' > "$case_dir/xcrun/privacy-refuses"
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "motion", "state": "granted" }'
run_iperm "$case_dir/flow.json" ""
begin "setPermission on iOS: a refusal of simctl privacy is a failure with its words"
status_is 1; has out.txt "the simulator refused grant motion for 'com.example.app': Invalid service"
verdict

iperm_case ios-perm-android-name
flow_file "$case_dir/flow.json" '{ "do": "setPermission", "value": "android.permission.health.READ_STEPS", "state": "granted" }'
run_iperm "$case_dir/flow.json" ""
begin "setPermission on iOS: an Android permission name skips the rest of the flow"
status_is 0; has out.txt "skipped: platform: 'android.permission.health.READ_STEPS' is an Android permission name, and this run is iOS"
verdict

# ── turnWheel (#120) ─────────────────────────────────────────────────────────
new_case wheel-missing-key
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "value": -1 }'
expect "check: turnWheel without a wheel number is refused" 1 \
  "step 1 'turnWheel': turnWheel needs a \"wheel\"" check "$case_dir/flow.json"

new_case wheel-wrong-step
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "19", "wheel": 2 }'
expect "check: wheel on a step that does not take it is refused" 1 \
  "step 1 'tapText': step 'tapText' does not take \"wheel\" - only turnWheel does" check "$case_dir/flow.json"

new_case wheel-zero
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "value": -1, "wheel": 0 }'
expect "check: wheel 0 is refused" 1 \
  "\"wheel\" is '0' - it has to be a whole number from 1" check "$case_dir/flow.json"

for r in 0 '"19 Oct"' '""' 151 '"-2.5"' '" -2"' '"2 "'; do
  new_case wheel-rows
  flow_file "$case_dir/flow.json" "{ \"do\": \"turnWheel\", \"wheel\": 1, \"value\": $r }"
  expect "check: turnWheel by $r rows is refused" 1 \
    "turnWheel takes the number of rows to turn the wheel, minus for up, plus for down, not 0 and at most 150" check "$case_dir/flow.json"
done

new_case wheel-var
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "value": "${DAY_BY}", "wheel": "${N}" }'
expect "check: wheel and rows may come from variables" 0 " - 1 steps" env DAY_BY=-2 N=2 "$YUKTI" flow --check "$case_dir/flow.json"

# Android. npick <x1> <value> - a NumberPicker 200 wide, y 1000-1300, and the
# EditText that shows its value; the next row is 100 away from the middle, 1150.
npick(){ printf '<node class="android.widget.NumberPicker" text="" resource-id="" bounds="[%d,1000][%d,1300]" /><node class="android.widget.EditText" text="%s" resource-id="android:id/numberpicker_input" bounds="[%d,1100][%d,1200]" />' \
  "$1" "$(( $1 + 200 ))" "$2" "$1" "$(( $1 + 200 ))"; }
# wheel_screens <value>... - the n-th read shows the n-th value on the middle
# wheel; the two others stay put.
wheel_screens(){ local i=1 v
  for v in "$@"; do screen "$case_dir/adb/dump-$i.xml" "$(npick 0 Nov)" "$(npick 200 "$v")" "$(npick 400 2026)"; i=$((i + 1)); done; }
taps_are(){ local got; got="$(grep '^shell input tap' "$case_dir/adb/log" | sed 's/^shell input tap //' | tr '\n' '|')"
  [ "$got" = "$1" ] || no "taps were '$got', wanted '$1'"; }

dev_case wheel-down
wheel_screens 17 18 19
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": 2 }'
run_flow "$case_dir/flow.json"
begin "turnWheel: plus turns the wheel down a row per tap, read after each"
status_is 0; fake_used; has out.txt "turnWheel: wheel 2 turned 2 rows, '17' to '19'"; taps_are "300 1250|300 1250|"
verdict

# ── a notification banner over the point of a tap (Android) ──────────────────
# The banner is a window of the system: the tree of the app does not show it.
# banner_case <name> [region] [package] - a button "Go", id go, its centre
# 200,350, and the region the shade takes touches in.
banner_case(){ dev_case "$1"; [ -z "${2:-}" ] || echo "$2" > "$case_dir/adb/banner"
  screen "$case_dir/adb/dump-1.xml" \
    "<node class=\"android.widget.Button\" package=\"${3:-com.example.app}\" text=\"Go\" resource-id=\"go\" clickable=\"true\" bounds=\"[100,300][300,400]\" />"
  flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'; }
AWAY="shell input swipe 200 350 200 0 120"
# swipe_then_tap - the last swipe came before the only tap.
swipe_then_tap(){ local got; got="$(grep -oE '^shell input (swipe|tap)' "$case_dir/adb/log" | tr '\n' '|')"
  [ "$got" = "shell input swipe|shell input tap|" ] || no "touches were '$got'"; }

banner_case banner-none
run_flow "$case_dir/flow.json"
begin "banner: with none on the screen the tap goes as it did, nothing said"
status_is 0; fake_used; has adb/log "dumpsys input"; taps_are "200 350|"; lacks out.txt "notification banner"; lacks adb/log "input swipe"
verdict

banner_case banner-over "[42,0][1038,473]"
run_flow "$case_dir/flow.json"
begin "banner: tapId under one swipes it away first, then taps once"
status_is 0; has out.txt "a notification banner is over 'go' at 200,350 - swiping it away before the tap"; has adb/log "$AWAY"; swipe_then_tap
verdict

banner_case banner-stays "[42,0][1038,473]"
echo 9 > "$case_dir/adb/banner-stays"
run_flow "$case_dir/flow.json"
begin "banner: one that three swipes do not remove fails the step by name, nothing tapped"
status_is 1; has out.txt "'go' at 200,350 is covered by a notification banner that three swipes did not remove - not tapped"; taps_are ""; count_is adb/log "input swipe" 3
verdict

banner_case banner-swipe-refused "[42,0][1038,473]"
: > "$case_dir/adb/swipe-fails"
run_flow "$case_dir/flow.json"
begin "banner: a device that refuses the swipe fails the step by that name, nothing tapped"
status_is 1; has out.txt "the device refused the swipe that removes it - not tapped"; taps_are ""; count_is adb/log "input swipe" 1
verdict

# A window in the list that takes no touch: the marks of Android 13 and later,
# of 12, and the bit of the flags on 11. The last one takes touches.
for c in "inputConfig=NOT_VISIBLE | NOT_FOCUSABLE" "inputConfig=NOT_FOCUSABLE | NOT_TOUCHABLE" "visible=false, flags=NOT_FOCUSABLE" \
  "visible=true, flags=NOT_FOCUSABLE | NOT_TOUCHABLE" "visible=true, canReceiveKeys=false, flags=0x81840058"; do
  banner_case "banner-marked-$(printf '%s' "$c" | cksum | cut -d' ' -f1)" "[0,0][1080,2400]"
  echo "$c" > "$case_dir/adb/banner-config"
  run_flow "$case_dir/flow.json"
  begin "banner: a shade that takes no touch is not a banner ($c)"
  status_is 0; has adb/log "dumpsys input"; taps_are "200 350|"; lacks out.txt "notification banner"; lacks adb/log "input swipe"
  verdict
done
banner_case banner-android-11 "[42,0][1038,473]"
echo "visible=true, canReceiveKeys=false, flags=0x81840048" > "$case_dir/adb/banner-config"
run_flow "$case_dir/flow.json"
begin "banner: the line of Android 11 with a shade that takes touches is a banner"
status_is 0; has adb/log "$AWAY"; swipe_then_tap
verdict

# The banner left on its own and the app got the swipe: the list moved.
banner_case banner-moved "[42,0][1038,473]"
screen "$case_dir/adb/swiped.xml" '<node class="android.widget.Button" package="com.example.app" text="Go" resource-id="go" clickable="true" bounds="[100,100][300,200]" />'
run_flow "$case_dir/flow.json"
begin "banner: an element that moved with the swipe is not tapped at its old place"
status_is 1; has out.txt "'go' is no longer at 200,350 after the notification banner was swiped away - not tapped"; taps_are ""
verdict

banner_case banner-gone "[42,0][1038,473]"
screen "$case_dir/adb/swiped.xml" "$(node TextView title Other)"
run_flow "$case_dir/flow.json"
begin "banner: an element that left the screen with the swipe is not tapped"
status_is 1; has out.txt "'go' is no longer at 200,350"; taps_are ""
verdict

banner_case banner-queue "[42,0][1038,473]"
echo 1 > "$case_dir/adb/banner-stays"
run_flow "$case_dir/flow.json"
begin "banner: a second one behind the first is swiped away as well, then one tap"
status_is 0; taps_are "200 350|"; got="$(grep -c "^$AWAY" "$case_dir/adb/log")"; [ "$got" = 2 ] || no "$got swipes, wanted 2"
verdict

banner_case banner-beside "[42,0][1038,350]"
run_flow "$case_dir/flow.json"
begin "banner: a point just below its region is not under it"
status_is 0; taps_are "200 350|"; lacks out.txt "notification banner"; lacks adb/log "input swipe"
verdict

banner_case banner-side "[250,0][1080,473]"
run_flow "$case_dir/flow.json"
begin "banner: a point to the side of its region is not under it"
status_is 0; taps_are "200 350|"; lacks out.txt "notification banner"; lacks adb/log "input swipe"
verdict

banner_case banner-edge "[200,350][1080,473]"
run_flow "$case_dir/flow.json"
begin "banner: the first point of its region is under it"
status_is 0; has adb/log "$AWAY"; swipe_then_tap
verdict

banner_case banner-second-part "[0,0][1080,128]|[150,128][610,400]"
run_flow "$case_dir/flow.json"
begin "banner: a region of two parts, the point in the second"
status_is 0; has adb/log "$AWAY"; swipe_then_tap
verdict

banner_case banner-text "[42,0][1038,473]"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Go" }'
run_flow "$case_dir/flow.json"
begin "banner: tapText asks the same"
status_is 0; has out.txt "is over 'Go' at 200,350"; swipe_then_tap
verdict

banner_case banner-optional "[42,0][1038,473]"
flow_file "$case_dir/flow.json" '{ "do": "optionalTapText", "value": "Go" }'
run_flow "$case_dir/flow.json"
begin "banner: optionalTapText asks the same"
status_is 0; has out.txt "is over 'Go' at 200,350"; swipe_then_tap
verdict

banner_case banner-optional-stays "[42,0][1038,473]"
echo 9 > "$case_dir/adb/banner-stays"
flow_file "$case_dir/flow.json" '{ "do": "optionalTapText", "value": "Go" }'
run_flow "$case_dir/flow.json"
begin "banner: one that stays over an optional target is said, not tapped, and the flow goes on"
status_is 0; has out.txt "optional 'Go' at 200,350 is covered by a notification banner that three swipes did not remove - not tapped"; taps_are ""
verdict

# A screen that cannot be read after the swipe is not an element that moved.
banner_case banner-optional-unread "[42,0][1038,473]"
: > "$case_dir/adb/swiped.xml"
flow_file "$case_dir/flow.json" '{ "do": "optionalTapText", "value": "Go" }'
run_flow "$case_dir/flow.json"
begin "banner: a screen that cannot be read after the swipe fails an optional step too"
status_is 1; has adb/log "$AWAY"; has out.txt "uiautomator produced no usable dump"; lacks out.txt "no longer at"; taps_are ""
verdict

banner_case banner-on-purpose "[0,0][1080,2400]" com.android.systemui
run_flow "$case_dir/flow.json"
begin "banner: a target in the shade itself is tapped, not swiped away"
status_is 0; taps_are "200 350|"; lacks out.txt "notification banner"; lacks adb/log "input swipe"
verdict

# Outside a flow no tree is kept: the one verb has to find it out itself.
banner_verb(){ env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
    FAKE_ADB_DIR="$case_dir/adb" YUKTI_RESULTS_DIR="$case_dir/res" TMPDIR="$case_dir/tmp" "$YUKTI" tapId go > "$case_dir/out" 2>&1
  run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"; }
banner_case banner-verb-on-purpose "[0,0][1080,2400]" com.android.systemui
banner_verb
begin "banner: outside a flow a target in the shade is tapped, not swiped away"
status_is 0; taps_are "200 350|"; lacks out.txt "notification banner"; lacks adb/log "input swipe"
verdict

banner_case banner-verb-over "[42,0][1038,473]"
banner_verb
begin "banner: outside a flow a banner is swiped away as in one"
status_is 0; has adb/log "$AWAY"; swipe_then_tap
verdict

# A wheel value with a " in it comes single-quoted, like any attribute (#100):
# the wheel reader has to see it to count the row as turned.
dev_case wheel-double-quote
for i in 1 2; do
  screen "$case_dir/adb/dump-$i.xml" "$(npick 0 Nov)" \
    "$(npick 200 "Q$i" | sed "s/text=\"Q$i\"/text='$(( 16 + i ))\"'/")" "$(npick 400 2026)"
done
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": 1 }'
run_flow "$case_dir/flow.json"
begin "turnWheel: a value with a double quote is read from its single-quoted attribute"
status_is 0; fake_used; has out.txt "'17\"' to '18\"'"; taps_are "300 1250|"
verdict

dev_case wheel-up
wheel_screens Mar Feb
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": -1 }'
run_flow "$case_dir/flow.json"
begin "turnWheel: minus turns it up"
status_is 0; has out.txt "wheel 2 turned -1 rows, 'Mar' to 'Feb'"; taps_are "300 1050|"
verdict

dev_case wheel-stuck
wheel_screens 17 18 18
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": 3 }'
run_flow "$case_dir/flow.json"
begin "turnWheel: a tap that does not move the wheel stops the step and says where"
status_is 1; has out.txt "turnWheel: wheel 2 went from '18' to '18' on row 2 of 3 - it did not move"; taps_are "300 1250|300 1250|"
verdict

dev_case wheel-empty-then-moves
wheel_screens 17 "" 18 19
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": 2 }'
run_flow "$case_dir/flow.json"
begin "turnWheel: a read with no value is read again, not counted as a row"
status_is 0; has out.txt "wheel 2 turned 2 rows, '17' to '19'"; taps_are "300 1250|300 1250|"
verdict

dev_case wheel-empty-then-same
wheel_screens 17 "" 17
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": 2 }'
run_flow "$case_dir/flow.json"
begin "turnWheel: an empty read between two equal values does not pass as a move"
status_is 1; has out.txt "wheel 2 went from '17' to '17' on row 1 of 2 - it did not move"; taps_are "300 1250|"
verdict

dev_case wheel-empty
wheel_screens 17 "" "" ""
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": 2 }'
run_flow "$case_dir/flow.json"
begin "turnWheel: a wheel that keeps showing no value fails by name"
status_is 1; has out.txt "turnWheel: wheel 2 shows no value after row 1 of 2 - nothing to count the rows by"
verdict

dev_case wheel-none
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 1, "value": 1 }'
run_flow "$case_dir/flow.json"
begin "turnWheel: a screen with no wheels says so"
status_is 1; has out.txt "turnWheel: there are no wheels on the screen"
verdict

dev_case wheel-absent
screen "$case_dir/adb/dump-1.xml" "$(npick 0 Nov)"
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": 1 }'
run_flow "$case_dir/flow.json"
begin "turnWheel: a wheel number past the last one says how many there are"
status_is 1; has out.txt "turnWheel: no wheel 2 on the screen, there is 1"
verdict

# iOS. iwheel <x> <width> <value> - one wheel of a date picker as idb lists it
# on an iOS 26.5 simulator: a slider with the PickerElement trait, no id, no
# label, its value the row number, y 54-345 (middle 199).
iwheel(){ printf '{"type":"Slider","role_description":"slider","AXUniqueId":null,"AXLabel":null,"AXValue":%s,"traits":["Selected","Adjustable","PickerElement","Scrollable"],"frame":{"x":%s,"y":54.83,"width":%s,"height":291}}' "$3" "$1" "$2"; }
islider='{"type":"Slider","role_description":"slider","AXUniqueId":"volume","AXLabel":"Volume","AXValue":"50%","traits":["Adjustable"],"frame":{"x":20,"y":10,"width":300,"height":30}}'
iwheel_screens(){ local i=1 v
  for v in "$@"; do tree "$case_dir/idb/desc-$i.json" "$islider" "$(iwheel 260 75 2025)" "$(iwheel 68 133 5002)" "$(iwheel 206 49 "$v")"; i=$((i + 1)); done; }
itaps_are(){ local got; got="$(grep '^ui tap' "$case_dir/idb/log" | sed 's/^ui tap --udid FAKE-UDID //' | tr '\n' '|')"
  [ "$got" = "$1" ] || no "taps were '$got', wanted '$1'"; }

ios_case ios-wheel-up
iwheel_screens 4993 4992 4991
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": -2 }'
run_ios "$case_dir/flow.json"
begin "turnWheel on iOS: wheels left to right by their trait, a plain slider is not one; the row number moves by one per tap"
status_is 0; has out.txt "turnWheel: wheel 2 turned -2 rows, '4993' to '4991'"; itaps_are "230 167|230 167|"
verdict

ios_case ios-wheel-refused
iwheel_screens 4993 4993
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": 1 }'
run_ios "$case_dir/flow.json"
begin "turnWheel on iOS: a row the picker refuses is a failure by name"
status_is 1; has out.txt "wheel 2 went from '4993' to '4993' on row 1 of 1 - it did not move"
verdict

ios_case ios-wheel-no-value
iwheel_screens 4993 null null null
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": -1 }'
run_ios "$case_dir/flow.json"
begin "turnWheel on iOS: a wheel with no value is not counted as a row"
status_is 1; has out.txt "wheel 2 shows no value after row 1 of 1"
verdict

ios_case ios-wheel-text
iwheel_screens '"October"' '"September"'
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": -1 }'
run_ios "$case_dir/flow.json"
begin "turnWheel on iOS: a wheel that reports text has to change it"
status_is 0; has out.txt "wheel 2 turned -1 rows, 'October' to 'September'"
verdict

ios_case ios-wheel-jump
iwheel_screens 4992 4991 4993
flow_file "$case_dir/flow.json" '{ "do": "turnWheel", "wheel": 2, "value": -2 }'
run_ios "$case_dir/flow.json"
begin "turnWheel on iOS: a wheel that jumps back is not counted as a row"
status_is 1; has out.txt "wheel 2 went from '4991' to '4993' on row 2 of 2 - not the next row: the picker did not take that row"
verdict

# A box against another element (#127): above, below, leftOf, rightOf, apart.
# bnode <id> <x1> <y1> <x2> <y2> - a control with these corners.
bnode(){ printf '<node index="0" text="" resource-id="com.example:id/%s" class="android.view.ViewGroup" package="com.example" content-desc="" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[%d,%d][%d,%d]" />' \
  "$1" "$2" "$3" "$4" "$5"; }

dev_case box-numeric
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode card-b 0 500 1080 600)")"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-b", "box": { "minHeight": 100, "maxWidth": "100%" } }'
run_flow "$case_dir/flow.json"
begin "assertBoxId: the size and the edges, as before"
status_is 0; fake_used; has out.txt "assert box: id 'card-b' is 1080x100 at [0,500][1080,600]"
verdict

# The second dump holds the two cards swapped: a step that read the screen twice
# would compare two frames and go red.
dev_case box-below
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode card-a 0 300 1080 400)" "$(bnode card-b 0 500 1080 600)")"
screen "$case_dir/adb/dump-2.xml" "$(sroot "$(bnode card-a 0 500 1080 600)" "$(bnode card-b 0 300 1080 400)")"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-b", "box": { "below": "card-a", "apart": "card-a" } }'
run_flow "$case_dir/flow.json"
begin "assertBoxId below and apart: B under A, both boxes from one read"
status_is 0; fake_used; value_is adb/dumps 1
has out.txt "assert box: id 'card-b' is 1080x100 at [0,500][1080,600], apart 'card-a', below 'card-a'"
verdict

dev_case box-below-swapped
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode card-a 0 300 1080 400)" "$(bnode card-b 0 500 1080 600)")"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-a", "box": { "below": "card-b" } }'
run_flow "$case_dir/flow.json"
begin "assertBoxId below: with A and B swapped the same check is red and prints both boxes"
status_is 1
has out.txt "assert FAILED: id 'card-a' is 1080x100 at [0,300][1080,400] - expected below 'card-b' (1080x100 at [0,500][1080,600])"
verdict

dev_case box-left-right
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode left 0 500 500 600)" "$(bnode right 500 500 1080 600)" "$(bnode bar 0 2200 1080 2400)")"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "left", "box": { "leftOf": "right", "above": "bar" } }' \
  '{ "do": "assertBoxId", "value": "right", "box": { "rightOf": "left", "apart": "left" } }' \
  '{ "do": "assertBoxId", "value": "bar", "box": { "below": "right" } }'
run_flow "$case_dir/flow.json"
begin "assertBoxId leftOf, rightOf, above: edges that touch keep the relation"
status_is 0
has out.txt "assert box: id 'left' is 500x100 at [0,500][500,600], above 'bar', leftOf 'right'"
has out.txt "assert box: id 'right' is 580x100 at [500,500][1080,600], apart 'left', rightOf 'left'"
has out.txt "assert box: id 'bar' is 1080x200 at [0,2200][1080,2400], below 'right'"
verdict

dev_case box-apart-overlap
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode a 0 500 600 600)" "$(bnode b 500 550 1080 650)")"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "b", "box": { "apart": "a" } }'
run_flow "$case_dir/flow.json"
begin "assertBoxId apart: two boxes that overlap are red"
status_is 1; has out.txt "assert FAILED: id 'b' is 580x100 at [500,550][1080,650] - expected apart 'a' (600x100 at [0,500][600,600])"
verdict

dev_case box-mixed
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode card-a 0 300 1080 400)" "$(bnode card-b 0 500 1080 600)")"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-a", "box": { "below": "card-b", "minHeight": 200 } }'
run_flow "$case_dir/flow.json"
begin "assertBoxId: a relation and a size that both miss are named in one line"
status_is 1
has out.txt "expected below 'card-b' (1080x100 at [0,500][1080,600]), height at least 200 (is 100)"
verdict

dev_case box-other-missing
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode card-b 0 500 1080 600)")"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-b", "box": { "below": "card-a" } }'
run_flow "$case_dir/flow.json"
begin "assertBoxId below: the other element not on the screen is a failure that names it"
status_is 1; has out.txt "assert FAILED: no element with id 'card-a' to compare id 'card-b' with"
verdict

dev_case box-cli
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode card-a 0 300 1080 400)" "$(bnode card-b 0 500 1080 600)")"
env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
  FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" assert-box card-b id below=card-a > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "assert-box by hand: below=<id>"
status_is 0; has out.txt "below 'card-a'"
verdict

new_case box-rel-check
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-b", "box": { "below": "card-a", "minHeight": "48dp" } }' \
  '{ "do": "assertBox", "value": "Reconnect", "box": { "above": "tab-bar" } }'
expect "check: a relation by id builds, alone and next to a number" 0 " - 2 steps" check "$case_dir/flow.json"

new_case box-rel-not-string
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-b", "box": { "below": 5 } }'
expect "check: a relation that is not an id is refused" 1 \
  "'below' names another element by its id, for instance {\"below\": \"card-a\"}" check "$case_dir/flow.json"

new_case box-rel-self
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-a", "box": { "apart": "card-a" } }'
expect "check: a box measured against itself is refused" 1 \
  "'apart' names the element the step measures, 'card-a' - name the other element" check "$case_dir/flow.json"

new_case box-rel-unknown
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-b", "box": { "belwo": "card-a" } }'
expect "check: a misspelt relation is refused with the list of both kinds" 1 \
  "'belwo' is not a constraint - this version knows maxHeight, maxWidth, maxX, maxY, minHeight, minWidth, minX, minY, and above, apart, below, leftOf, rightOf with an id" check "$case_dir/flow.json"

# The same on iOS: frames in points, the other element by AXUniqueId.
ios_case ios-box-below
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate card-a Button 200 "" '["Button"]')" "$(istate card-b Button 300 "" '["Button"]')"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-b", "box": { "below": "card-a", "apart": "card-a" } }' \
  '{ "do": "assertBoxId", "value": "card-a", "box": { "below": "card-b" } }'
run_ios "$case_dir/flow.json"
begin "assertBoxId below on iOS: B under A passes, swapped is red with both boxes"
status_is 1
has out.txt "assert box: id 'card-b' is 360x44 at [20,300][380,344], apart 'card-a', below 'card-a'"
has out.txt "assert FAILED: id 'card-a' is 360x44 at [20,200][380,244] - expected below 'card-b' (360x44 at [20,300][380,344])"
verdict

# One read on iOS too: the second tree holds the cards swapped.
ios_case ios-box-one-read
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate card-a Button 200 "" '["Button"]')" "$(istate card-b Button 300 "" '["Button"]')"
tree "$case_dir/idb/desc-2.json" "$IAPP" "$(istate card-a Button 300 "" '["Button"]')" "$(istate card-b Button 200 "" '["Button"]')"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card-b", "box": { "below": "card-a", "apart": "card-a" } }'
run_ios "$case_dir/flow.json"
begin "assertBoxId below on iOS: both boxes from one read of the tree"
status_is 0; ireads_are 1; has out.txt "below 'card-a'"
verdict

# waitForNotText and waitForNotId (#104): the wait the other way. A sheet that
# closes on the second read passes there; one still open at the timeout fails
# with where it is; a screen that stops being readable is never taken for gone.
SHEET="$(node TextView sheet 'Saving draft')"
dev_case gone-second-read
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$SHEET"
screen "$case_dir/adb/dump-2.xml" "$ROOT_NODE" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForNotId", "value": "sheet", "timeout": 5 }'
run_flow "$case_dir/flow.json"
begin "waitForNotId: passes on the read that finds the element gone"
status_is 0; reads_are 2; has out.txt "waitForNot id: 'sheet' gone from the screen after"
verdict

dev_case gone-already
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForNotId", "value": "sheet" }'
run_flow "$case_dir/flow.json"
begin "waitForNotId: an element already gone passes on the first read"
status_is 0; reads_are 1; has out.txt "'sheet' gone from the screen after "
verdict

dev_case gone-timeout
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$SHEET"
flow_file "$case_dir/flow.json" '{ "do": "waitForNotId", "value": "sheet", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForNotId: still there at the timeout is a failure that says where"
status_is 1; has out.txt "waitForNot id FAILED: 'sheet' still on the screen at "; has out.txt " after 1s"
red_is failure StepFailed 1 0
verdict

dev_case gone-unreadable
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$SHEET"
printf 'not a dump' > "$case_dir/adb/dump-2.xml"
flow_file "$case_dir/flow.json" '{ "do": "waitForNotId", "value": "sheet", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForNotId: a screen that stops being readable is not a disappearance"
status_is 1; has out.txt "waitForNot id FAILED after 1s waiting for 'sheet' to go: cannot read the screen"
lacks out.txt "gone from the screen"; red_is error DeviceError 0 1
verdict

# A zero-size element is not on the screen, as assertNotId counts it.
dev_case gone-zero-size
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$ZERO_BTN"
flow_file "$case_dir/flow.json" '{ "do": "waitForNotId", "value": "btn", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForNotId: an element at zero size counts as gone, as for assertNotId"
status_is 0; reads_are 1; has out.txt "'btn' gone from the screen after "
verdict

new_case gone-in
flow_file "$case_dir/flow.json" '{ "do": "waitForNotText", "value": "Saving", "in": "sheet" }'
expect "check: waitForNotText does not take \"in\" yet" 1 \
  "step 'waitForNotText' does not take \"in\" - only " check "$case_dir/flow.json"

dev_case gone-text-contains
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$SHEET"
screen "$case_dir/adb/dump-2.xml" "$ROOT_NODE" "$(node TextView title 'Draft saved')"
flow_file "$case_dir/flow.json" '{ "do": "waitForNotText", "value": "Saving", "match": "contains", "timeout": 5 }'
run_flow "$case_dir/flow.json"
begin "waitForNotText contains: waits for the text to leave, matching as assertNotText"
status_is 0; reads_are 2; has out.txt "waitForNot (contains match): 'Saving' gone from the screen after"
verdict

dev_case gone-text-exact
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$SHEET"
flow_file "$case_dir/flow.json" '{ "do": "waitForNotText", "value": "Saving", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForNotText exact: a label that only holds the text does not count as it"
status_is 0; reads_are 1; has out.txt "'Saving' gone from the screen after "
verdict

dev_case gone-id-match
flow_file "$case_dir/flow.json" '{ "do": "waitForNotId", "value": "sheet", "match": "contains" }'
run_flow "$case_dir/flow.json"
begin "waitForNotId: a match is refused, it matches the id exactly"
status_is 1; has out.txt "does not take a \"match\" - only assertText, assertNotText, assertCount, waitFor and waitForNotText do"
verdict

dev_case gone-cli
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$SHEET"
screen "$case_dir/adb/dump-2.xml" "$ROOT_NODE"
env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
  FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" wait-for-not-id sheet 5 > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "wait-for-not-id by hand"
status_is 0; has out.txt "'sheet' gone from the screen after"
verdict

dev_case gone-cli-text
screen "$case_dir/adb/dump-1.xml" "$ROOT_NODE" "$SHEET"
screen "$case_dir/adb/dump-2.xml" "$ROOT_NODE"
env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
  FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" wait-for-not Saving 5 contains > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "wait-for-not by hand, contains"
status_is 0; has out.txt "waitForNot (contains match): 'Saving' gone from the screen after"
verdict

ios_case ios-gone
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton sheet)"
tree "$case_dir/idb/desc-2.json" "$IAPP"
flow_file "$case_dir/flow.json" '{ "do": "waitForNotId", "value": "sheet", "timeout": 5 }'
run_ios "$case_dir/flow.json"
begin "waitForNotId on iOS: passes on the read that finds the element gone"
status_is 0; ireads_are 2; has out.txt "'sheet' gone from the screen after"
verdict

ios_case ios-gone-unreadable
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton sheet)"
printf 'not a tree' > "$case_dir/idb/desc-2.json"
flow_file "$case_dir/flow.json" '{ "do": "waitForNotId", "value": "sheet", "timeout": 1 }'
run_ios "$case_dir/flow.json"
begin "waitForNotId on iOS: an unreadable tree is not a disappearance"
status_is 1; has out.txt "waitForNot id FAILED after 1s waiting for 'sheet' to go:"; lacks out.txt "gone from the screen"
verdict

IBLANK0='{"type":"Application","role_description":"application","AXLabel":null,"frame":{"x":0,"y":0,"width":0,"height":0}}'
# ── #201 step 1: a negative check that passes on a root-only tree says so ──
# The app's root with a size and nothing in it: the lookups read it as a
# screen, so "not there" passes. The verdict stays; the step and the end of the
# flow say it.
ios_case ios-root-only-negative
tree "$case_dir/idb/desc-1.json" "$IAPP"
flow_file "$case_dir/flow.json" '{ "do": "assertNotId", "value": "sheet" }' '{ "do": "waitForNotId", "value": "sheet", "timeout": 2 }' '{ "do": "assertNotText", "value": "Nope" }'
run_ios "$case_dir/flow.json"
begin "iOS root-only tree: assertNotId, waitForNotId, assertNotText pass as before, each says nothing was read, the flow counts 3"
status_is 0; has out.txt "assertNot id: 'sheet' not on the current screen - passed on a root-only tree: nothing was read (#201)"
grep -qE "'sheet' gone from the screen after [0-9]+s - passed on a root-only tree: nothing was read \\(#201\\)" "$case_dir/out.txt" || no "out.txt lacks: 'sheet' gone from the screen after Ns - passed on a root-only tree (#201)"
has out.txt "assertNot (exact): 'Nope' not on the current screen - passed on a root-only tree: nothing was read (#201)"
has out.txt "negative checks passed on a root-only tree: 3 (#201)"; has res/flow.xml '<property name="root-only-passes" value="3"/>'
verdict

ios_case ios-root-only-when
tree "$case_dir/idb/desc-1.json" "$IAPP"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "sheet", "when": { "visibleId": "sheet" } }' '{ "do": "wait", "value": "0", "when": { "notVisible": "Nope" } }'
run_ios "$case_dir/flow.json"
begin "iOS root-only tree: a when notVisible that holds says so; visibleId says nothing"
status_is 0; has out.txt "when (notVisible 'Nope') held - passed on a root-only tree: nothing was read (#201)"
has out.txt "negative checks passed on a root-only tree: 1 (#201)"; lacks out.txt "when (visibleId"
verdict

ios_case ios-root-only-when-parts
tree "$case_dir/idb/desc-1.json" "$IAPP"
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "0", "when": { "notVisibleId": "sheet", "visibleId": "other" } }' '{ "do": "wait", "value": "0", "when": { "notVisibleId": "sheet", "notVisible": "Nope" } }'
run_ios "$case_dir/flow.json"
begin "iOS root-only tree: a when whose other part does not hold says nothing; one that holds whole says it once"
status_is 0; ilines_are 1 "passed on a root-only tree: nothing was read"
has out.txt "when (notVisible 'Nope', notVisibleId 'sheet') held - passed on a root-only tree"
has out.txt "negative checks passed on a root-only tree: 1 (#201)"
verdict

ios_case ios-root-zero-size-child
tree "$case_dir/idb/desc-1.json" "$IAPP" '{"type":"Button","role_description":"button","AXUniqueId":"other","AXLabel":"Go","frame":{"x":100,"y":300,"width":0,"height":0}}'
flow_file "$case_dir/flow.json" '{ "do": "assertNotId", "value": "sheet" }'
run_ios "$case_dir/flow.json"
begin "iOS root-only tree with an element of zero size beside the root: still root-only, the note is there"
status_is 0; has out.txt "assertNot id: 'sheet' not on the current screen - passed on a root-only tree: nothing was read (#201)"
verdict

ios_case ios-root-read-negative
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton other)"
flow_file "$case_dir/flow.json" '{ "do": "assertNotId", "value": "sheet" }' '{ "do": "assertNotText", "value": "Nope" }'
run_ios "$case_dir/flow.json"
begin "iOS tree with something in it: negative checks pass with no root-only words"
status_is 0; has out.txt "assertNot id: 'sheet' not on the current screen"; lacks out.txt "root-only"; lacks res/flow.xml "root-only"
verdict

ios_case ios-window-alone
tree "$case_dir/idb/desc-1.json" '{"type":"Window","role_description":"window","AXLabel":"Main","frame":{"x":0,"y":0,"width":402,"height":874}}'
flow_file "$case_dir/flow.json" '{ "do": "assertNotId", "value": "sheet" }'
run_ios "$case_dir/flow.json"
begin "iOS tree of one sized element that is not the Application: not a root-only tree"
status_is 0; lacks out.txt "root-only"
verdict

ios_case ios-home-not-root-only
tree "$case_dir/idb/desc-1.json" "$IAPP"; : > "$case_dir/idb/home"
flow_file "$case_dir/flow.json" '{ "do": "assertNotId", "value": "sheet" }'
run_ios "$case_dir/flow.json"
begin "iOS home screen (its root labelled blank): a negative check is not counted as root-only"
status_is 0; lacks out.txt "passed on a root-only tree"; lacks res/flow.xml "root-only-passes"
verdict

ios_case ios-blank-zero-size-root
tree "$case_dir/idb/desc-1.json" "$IBLANK0"
flow_file "$case_dir/flow.json" '{ "do": "assertNotId", "value": "sheet" }'
run_ios "$case_dir/flow.json"
begin "iOS blank tree (no element with a size) is not a root-only tree: the check fails as before, no root-only words"
status_is 1; lacks out.txt "root-only"
verdict

new_case gone-check
flow_file "$case_dir/flow.json" '{ "do": "waitForNotText", "value": "Saving", "match": "contains", "timeout": 3 }' '{ "do": "waitForNotId", "value": "sheet" }'
expect "check: waitForNotText and waitForNotId are steps the builder knows" 0 "" check "$case_dir/flow.json"

# ── swipeId / swipeText: a swipe on an element (#82) ────────────────────────
new_case swipe-no-direction
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1" }'
expect "check: swipeId without a direction is refused" 1 \
  "step 1 'swipeId' needs a \"direction\" - up, down, left or right, where the finger goes" check "$case_dir/flow.json"

new_case swipe-bad-direction
flow_file "$case_dir/flow.json" '{ "do": "swipeText", "value": "Invoice", "direction": "sideways" }'
expect "check: swipeText with a direction that is not one is refused" 1 \
  "step 1 'swipeText': 'sideways' is not a direction - use up, down, left or right" check "$case_dir/flow.json"

new_case swipe-direction-elsewhere
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "row-1", "direction": "left" }'
expect "check: direction on a step that does not take it names the three that do" 1 \
  "does not take a \"direction\" - only scrollToText, scrollToId, swipeId and swipeText do" check "$case_dir/flow.json"

new_case swipe-check-ok
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }' '{ "do": "swipeText", "value": "${ROW}", "direction": "up" }'
expect "check: swipeId and swipeText with a direction build" 0 " - 2 steps" env ROW=Invoice "$YUKTI" flow --check "$case_dir/flow.json"

# A row 1080x160 at y 400: the centre is 540,480, 60% of the width is 648.
dev_case swipe-left
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-1 0 400 1080 560)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeId left: the finger goes right to left across the row, centred on it, and stays inside"
status_is 0; fake_used; has adb/log "shell input swipe 864 480 216 480 486"
has out.txt "swiped id 'row-1' left, 864,480 to 216,480 (60% of 1080x160)"
verdict

dev_case swipe-right-text
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-1 0 400 1080 560 | sed 's/ text=""/ text="Invoice"/')")"
flow_file "$case_dir/flow.json" '{ "do": "swipeText", "value": "Invoice", "direction": "right" }'
run_flow "$case_dir/flow.json"
begin "swipeText right: found by its text, the finger goes left to right"
status_is 0; has adb/log "shell input swipe 216 480 864 480 486"
verdict

# Up and down take the height: 200 high, 60% is 120, and a short stroke is held to 300 ms.
dev_case swipe-up
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode card 100 400 300 600)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "card", "direction": "up" }'
run_flow "$case_dir/flow.json"
begin "swipeId up: a share of the height, at least 300 ms"
status_is 0; has adb/log "shell input swipe 200 560 200 440 300"
verdict

dev_case swipe-share
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-1 0 400 1080 560)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
run_flow "$case_dir/flow.json" YUKTI_SWIPE_SHARE=30
begin "swipeId: YUKTI_SWIPE_SHARE shortens the stroke"
status_is 0; has adb/log "shell input swipe 702 480 378 480 300"
verdict

dev_case swipe-share-bad
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-1 0 400 1080 560)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
run_flow "$case_dir/flow.json" YUKTI_SWIPE_SHARE=95
begin "swipeId: a share above 90 would start on the element's edge and is refused"
status_is 1; has out.txt "YUKTI_SWIPE_SHARE must be a whole share of the element from 1 to 90, is '95'"; lacks adb/log "input swipe"
verdict

for v in 0 060 6x; do
  dev_case swipe-share-word
  screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-1 0 400 1080 560)")"
  flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
  run_flow "$case_dir/flow.json" YUKTI_SWIPE_SHARE=$v
  begin "swipeId: YUKTI_SWIPE_SHARE=$v is refused"
  status_is 1; has out.txt "with no leading zero, is '$v'"; lacks adb/log "input swipe"
  verdict
done

dev_case swipe-miss-id
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-1 0 400 1080 560)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-9", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeId: a missing element in the words of tapId, nothing swiped"
status_is 1; has out.txt "no element with id 'row-9'"; lacks out.txt "in the tree at"; lacks out.txt "outside the screen"; lacks adb/log "input swipe"
verdict

dev_case swipe-miss-text
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-1 0 400 1080 560 | sed 's/ text=""/ text="Invoice"/')")"
flow_file "$case_dir/flow.json" '{ "do": "swipeText", "value": "Receipt", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeText: a missing element in the words of tapText, nothing swiped"
status_is 1; has out.txt "no element matching 'Receipt'"; lacks adb/log "input swipe"
verdict

dev_case swipe-tiny
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode dot 500 500 503 503)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "dot", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeId: an element too small for a stroke fails instead of tapping it"
status_is 1; has out.txt "swipeId: 'dot' is 3x3 on the screen - 60% of it is a stroke of 0, the app would take less than 48 for a tap"; lacks adb/log "input swipe"
verdict

# 70 wide: 60% is 42 pixels, under the touch slop with a margin.
dev_case swipe-narrow
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode chip 500 500 570 600)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "chip", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeId: a stroke the app would read as a tap fails the step"
status_is 1; has out.txt "60% of it is a stroke of 42, the app would take less than 48 for a tap"; lacks adb/log "input swipe"
verdict

dev_case swipe-down
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode card 100 400 300 600)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "card", "direction": "down" }'
run_flow "$case_dir/flow.json"
begin "swipeId down: top to bottom, a share of the height"
status_is 0; has adb/log "shell input swipe 200 440 200 560 300"; has out.txt "swipe id 'card' down"
verdict

# A row 2000 wide on a 1080 screen, its centre on the screen: the stroke is
# measured on the part that can be touched, the same as for a 1080 row.
dev_case swipe-wider-than-screen
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode strip 0 400 2000 560)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "strip", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeId: an element past the edge of the screen is swiped on its part on the screen"
status_is 0; has adb/log "shell input swipe 864 480 216 480 486"
verdict

dev_case swipe-unreadable
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeId: a screen that cannot be read stops the step, nothing swiped"
status_is 1; fake_used; lacks out.txt "no element with id"; lacks adb/log "input swipe"
verdict

new_case swipe-cli-no-direction
expect "swipe-id by hand without a direction is refused" 1 \
  "swipeId needs a direction - up, down, left or right, where the finger goes" \
  env ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 FAKE_ADB_DIR="$case_dir" TMPDIR="$case_dir" "$YUKTI" swipe-id row-1

dev_case swipe-keyboard
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-1 0 400 1080 560)")"
: > "$case_dir/adb/keyboard"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeId: a keyboard is closed before the row is looked up"
status_is 0; has adb/log "shell input keyevent 4"; lacks adb/log "keyevent 111"; has adb/log "shell input swipe 864 480 216 480 486"
k="$(grep -n 'keyevent 4$' "$case_dir/adb/log" | head -1 | cut -d: -f1)"
r="$(grep -n 'uiautomator dump' "$case_dir/adb/log" | tail -1 | cut -d: -f1)"
[ -n "$k" ] && [ -n "$r" ] && [ "$k" -lt "$r" ] || no "the row was read (line $r) before the keyboard was closed (line $k)"
verdict

# iOS: istate is 360x44 at 20,<y>: at y 200 the centre is 200,222, 60% of the width is 216.
ios_case ios-swipe-left
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate row-1 Button 200 "" '["Button"]')"
ipoint row-1 20 200 360 44
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
run_ios "$case_dir/flow.json"
begin "swipeId on iOS: idb swipe inside the frame, with an explicit duration"
status_is 0; has idb/log "ui swipe --udid FAKE-UDID --duration 1.44 308 222 92 222"; lacks out.txt "covered"
verdict

ios_case ios-swipe-covered
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate row-1 Button 200 "" '["Button"]')"
ipoint tab-bar 0 200 402 60
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
run_ios "$case_dir/flow.json"
begin "swipeId on iOS: an element over the start point fails the step by name, nothing swiped"
status_is 1; has out.txt "'row-1' at 308,222 is covered by tab-bar - not swiped"; lacks idb/log "ui swipe"
verdict

# 44 high: 60% is 26 points, over the 20 of iOS; the finger is held to 0.3 s.
ios_case ios-swipe-up
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate row-1 Button 200 "" '["Button"]')"
ipoint row-1 20 200 360 44
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "up" }'
run_ios "$case_dir/flow.json"
begin "swipeId up on iOS: a share of the height, at least 0.3 s"
status_is 0; has idb/log "ui swipe --udid FAKE-UDID --duration 0.30 200 235 200 209"
verdict

ios_case ios-swipe-unknown
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate row-1 Button 200 "" '["Button"]')"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
run_ios "$case_dir/flow.json"
begin "swipeId on iOS: no answer from describe-point swipes as before, with a warning"
status_is 0; has out.txt "could not read what is under 'row-1' at 308,222 - swiping as before"; has idb/log "ui swipe"
verdict

ios_case ios-swipe-container
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate row-1 Button 200 "" '["Button"]')"
ipoint list 0 150 402 300 GenericElement '["Scrollable"]'
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-1", "direction": "left" }'
run_ios "$case_dir/flow.json"
begin "swipeId on iOS: a list that holds the row answers for its start point - its container, and the swipe goes (#189)"
status_is 0; has idb/log "ui swipe --udid FAKE-UDID --duration 1.44 308 222 92 222"; has out.txt "a plain view that holds it"
verdict

# ── tapId "at": a point inside the element (#129) ────────────────────────────
new_case at-wrong-step
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Volume", "at": { "x": "50%" } }'
expect "check: at on a step other than tapId is refused" 1 \
  "step 1 'tapText': step 'tapText' does not take \"at\" - only tapId does" check "$case_dir/flow.json"

for a in '{ "x": 50 }' '{ "x": "50" }' '{ "x": "50px" }' '{ "x": "12.5%" }' '{ "x": "-5%" }' '{ "x": "\u00b2%" }'; do
  new_case at-not-share
  flow_file "$case_dir/flow.json" "{ \"do\": \"tapId\", \"value\": \"track\", \"at\": $a }"
  expect "check: at $a is refused - a whole share written with %" 1 \
    "it has to be a whole share of the element written with %, from \"0%\" to \"100%\"" check "$case_dir/flow.json"
done

new_case at-over
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "y": "101%" } }'
expect "check: a share over 100% is refused" 1 "a point inside the element is at most \"100%\"" check "$case_dir/flow.json"

new_case at-key
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "left": "50%" } }'
expect "check: a part of a point other than x and y is refused" 1 "'left' is not a part of a point - \"at\" takes x and y" check "$case_dir/flow.json"

for a in '{}' '"50%"' '[50]'; do
  new_case at-shape
  flow_file "$case_dir/flow.json" "{ \"do\": \"tapId\", \"value\": \"track\", \"at\": $a }"
  expect "check: at $a is refused - it is an object with x or y" 1 "\"at\" is a point inside the element as shares of its box" check "$case_dir/flow.json"
done

new_case at-var
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "x": "${STOP}" } }'
expect "check: a share may come from a variable" 0 " - 1 steps" env STOP=50% "$YUKTI" flow --check "$case_dir/flow.json"

# A track 1000x80 at 40,1000.
dev_case at-middle
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "x": "50%" } }' \
  '{ "do": "tapId", "value": "track", "at": { "x": "25%", "y": "25%" } }' \
  '{ "do": "tapId", "value": "track", "at": { "x": "0%" } }' \
  '{ "do": "tapId", "value": "track", "at": { "x": "100%" } }' \
  '{ "do": "tapId", "value": "track", "at": { "x": "07%" } }'
run_flow "$case_dir/flow.json"
begin "tapId at: shares of the box from its left and top edge, the other axis at the centre, 100% the last pixel inside"
status_is 0; fake_used; taps_are "540 1040|290 1020|40 1040|1039 1040|110 1040|"
has out.txt "tap id 'track' at 50% x 50% of 1000x80: 540,1040"
verdict

dev_case at-plain
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track" }'
run_flow "$case_dir/flow.json"
begin "tapId without at taps the centre, as before"
status_is 0; taps_are "540 1040|"; lacks out.txt "% x "
verdict

# 2000 wide on a 1080 screen: its centre is on the screen, 90% of it is not.
dev_case at-off-screen
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 0 1000 2000 1080)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "x": "90%" } }'
run_flow "$case_dir/flow.json"
begin "tapId at: a point off the screen fails the step, nothing tapped"
status_is 1; has out.txt "'track' at 90% x 50% is 1800,1040, off the screen [0,0][1080,2400] - not tapped"; taps_are ""
verdict

dev_case at-miss
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "slider", "at": { "x": "50%" } }'
run_flow "$case_dir/flow.json"
begin "tapId at: a missing element in the words of tapId"
status_is 1; has out.txt "no element with id 'slider'"; lacks out.txt "in the tree at"; lacks out.txt "outside the screen"; taps_are ""
verdict

dev_case at-cli
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)")"
expect "tap-id by hand with a share taps that point" 0 "tap id 'track' at 75% x 50% of 1000x80: 790,1040" \
  env ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" tap-id track 75%

dev_case at-cli-bad
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)")"
for a in half 50; do
  expect "tap-id by hand with '$a' is refused - a share is written with %" 1 "tapId: a point is a whole share of the element written with %, for instance 50%, got '$a'" \
    env ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" tap-id track "$a"
done
expect "tap-id by hand with a share over 100 is refused" 1 "tapId: a point is a whole share of the element from 0 to 100, got '150'" \
  env ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" tap-id track 150%

dev_case at-cli-y
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)")"
expect "tap-id by hand with both shares" 0 "tap id 'track' at 75% x 25% of 1000x80: 790,1020" \
  env ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" tap-id track 75% 25%

dev_case at-y-only
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "y": "0%" } }' '{ "do": "tapId", "value": "track", "at": { "y": "100%" } }'
run_flow "$case_dir/flow.json"
begin "tapId at: y alone keeps x at the centre, 100% is the last row inside"
status_is 0; taps_are "540 1000|540 1079|"
verdict

# A skipped step carries the point in its record like any other field: the
# step after it reads its own fields, not the leftovers of the skipped one.
dev_case at-skipped
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "x": "0%" }, "when": { "visibleId": "nothing" } }' '{ "do": "tapId", "value": "track" }'
run_flow "$case_dir/flow.json"
begin "tapId at: a step skipped by its condition taps nothing, the next one its own centre"
status_is 0; taps_are "540 1040|"; has out.txt "skipped"
verdict

# iOS: istate is 360x44 at 20,200 - 25% of the width is x 110, the centre y 222.
ios_case ios-at
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate track Slider 200 "" '[]')"
ipoint track 20 200 360 44
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "x": "25%" } }'
run_ios "$case_dir/flow.json"
begin "tapId at on iOS: the point inside the frame, in points"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 110 222"
verdict

ios_case ios-at-thumb
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate track Slider 200 "" '[]')"
ipoint thumb 95 200 30 44
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "x": "25%" } }'
run_ios "$case_dir/flow.json"
begin "tapId at on iOS: a thumb with its own id over the point fails as covered, nothing tapped"
status_is 1; has out.txt "'track' at 110,222 is covered by thumb"; lacks idb/log "ui tap"; lacks out.txt "tap id 'track' at 25%"
verdict

# ── a place on the screen, and a swipe between two (#48) ────────────────────
# A point is pixels, as recorded, or a whole share of the screen ("50%"). A
# share is of the screen the run is on and is never rescaled; pixels still are.
# The fake Android screen is 1080x2400, the recording basis 402x874.
new_case xy-share-ok
flow_file "$case_dir/flow.json" '{ "do": "tap", "x": "50%", "y": "80%" }' '{ "do": "clearText", "x": 201, "y": "08%" }' \
  '{ "do": "swipe", "x": "50%", "y": 300, "toX": "50%", "toY": "100%" }'
expect "check: shares of the screen and pixels both build" 0 " - 3 steps" check "$case_dir/flow.json"

new_case xy-share-over
flow_file "$case_dir/flow.json" '{ "do": "tap", "x": "150%", "y": "80%" }'
expect "check: a share over 100% is refused" 1 \
  "step 1 'tap': \"x\" is '150%' - a share of the screen cannot be more than 100%" check "$case_dir/flow.json"

new_case xy-not-a-number
flow_file "$case_dir/flow.json" '{ "do": "tap", "x": "50%", "y": "abc" }'
expect "check: a coordinate that is not a number is refused" 1 \
  "step 1 'tap': \"y\" is 'abc' - it has to be a whole number of pixels (200) or a whole share of the screen (\"50%\")" check "$case_dir/flow.json"

new_case xy-fraction
flow_file "$case_dir/flow.json" '{ "do": "clearText", "x": 12.5, "y": 300 }'
expect "check: a fraction of a pixel is refused" 1 \
  "step 1 'clearText': \"x\" is '12.5' - it has to be a whole number of pixels" check "$case_dir/flow.json"

new_case xy-missing
flow_file "$case_dir/flow.json" '{ "do": "tap", "x": 200 }'
expect "check: a tap without y is refused before the run" 1 \
  "step 1 'tap': tap needs \"y\" - \"x\", \"y\", each pixels (200) or a share of the screen (\"50%\")" check "$case_dir/flow.json"

new_case swipe-missing-to
flow_file "$case_dir/flow.json" '{ "do": "swipe", "x": "50%", "y": "80%", "toX": "50%" }'
expect "check: a swipe without its end is refused" 1 \
  "step 1 'swipe': swipe needs \"toY\" - \"x\", \"y\", \"toX\", \"toY\"" check "$case_dir/flow.json"

new_case swipe-same-point
flow_file "$case_dir/flow.json" '{ "do": "swipe", "x": "50%", "y": "80%", "toX": "50%", "toY": "080%" }'
expect "check: a swipe that ends where it starts is refused" 1 \
  "step 1 'swipe': the swipe starts and ends at 50%,80% - that is a press, not a swipe" check "$case_dir/flow.json"

new_case to-on-tap
flow_file "$case_dir/flow.json" '{ "do": "tap", "x": "50%", "y": "80%", "toY": "20%" }'
expect "check: toY on a tap is refused" 1 \
  "step 1 'tap': step 'tap' does not take \"toY\" - only swipe does" check "$case_dir/flow.json"

dev_case xy-android-tap
flow_file "$case_dir/flow.json" '{ "do": "tap", "x": "50%", "y": "80%" }' '{ "do": "tap", "x": 201, "y": 437 }' \
  '{ "do": "tap", "x": "100%", "y": "0%" }' '{ "do": "tap", "x": "50%", "y": 300 }'
run_flow "$case_dir/flow.json"
begin "tap on Android: a share is of the screen and not scaled, pixels are scaled as before"
status_is 0; fake_used
has adb/log "shell input tap 540 1920"; has out.txt "point 50%,80% -> 540,1920 (screen 1080x2400)"
has adb/log "shell input tap 540 1200"; has out.txt "scaled 201,437 -> 540,1200"
has adb/log "shell input tap 1079 0"
has adb/log "shell input tap 540 823"; has out.txt "point 50%,300 -> 540,823 (pixels recorded 402x874, screen 1080x2400)"
verdict

dev_case swipe-android
flow_file "$case_dir/flow.json" '{ "do": "swipe", "x": "50%", "y": "80%", "toX": "50%", "toY": "20%" }' \
  '{ "do": "swipe", "x": "50%", "y": "50%", "toX": "50%", "toY": "52%" }'
run_flow "$case_dir/flow.json"
begin "swipe on Android: between two shares of the screen, with a duration, never under 300 ms"
status_is 0
has adb/log "shell input swipe 540 1920 540 480 1080"; has out.txt "swipe 540,1920 -> 540,480 in 1080 ms"
has adb/log "shell input swipe 540 1200 540 1248 300"
verdict

dev_case swipe-android-keyboard
: > "$case_dir/adb/keyboard"
flow_file "$case_dir/flow.json" '{ "do": "swipe", "x": "50%", "y": "30%", "toX": "50%", "toY": "70%" }'
run_flow "$case_dir/flow.json"
begin "swipe on Android: a keyboard that is up is closed first, as for scroll"
status_is 0; file_absent adb/keyboard
has out.txt "swipe, before swiping: keyboard closed"; has adb/log "shell input swipe 540 720 540 1680 720"
verdict

ios_case xy-ios
printf '393 852' > "$case_dir/idb/screen"
tree "$case_dir/idb/desc-1.json" "$IAPP"
flow_file "$case_dir/flow.json" '{ "do": "tap", "x": "50%", "y": "80%" }' \
  '{ "do": "swipe", "x": "50%", "y": "80%", "toX": "50%", "toY": "20%" }' \
  '{ "do": "swipe", "x": "50%", "y": "50%", "toX": "50%", "toY": "52%" }'
run_ios "$case_dir/flow.json"
begin "tap and swipe on iOS: shares of the screen in points, the swipe with a duration"
status_is 0
has idb/log "ui tap --udid FAKE-UDID 196 681"
has idb/log "ui swipe --udid FAKE-UDID --duration 3.41 196 681 196 170"
has idb/log "ui swipe --udid FAKE-UDID --duration 0.30 196 426 196 443"
has out.txt "swipe 196,681 -> 196,170 in 3.41 s"; lacks out.txt "screen size unavailable"
verdict

# The command line: pixels are the device's own, as they always were for
# `yukti tap`; a share is worked out from the screen.
run_cli(){ env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
    FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" "$@" >> "$case_dir/out" 2>&1
  run_status=$?
  sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"; }
dev_case xy-cli
begin "command line: tap and swipe take shares of the screen, tap keeps raw pixels"
run_cli tap 50% 80%; status_is 0; run_cli tap 300 400; status_is 0; run_cli swipe 10% 50% 90% 50%; status_is 0
has adb/log "shell input tap 540 1920"; has adb/log "shell input tap 300 400"
has adb/log "shell input swipe 108 1200 972 1200 648"
verdict
dev_case xy-cli-bad
run_cli tap 150% 10
begin "command line: a share over 100% or too many digits is refused with the builder's words"
status_is 1; has out.txt "tap: \"x\" is '150%' - a share of the screen cannot be more than 100%"
lacks adb/log "input tap"
run_cli tap 9223372036854775808% 1
status_is 1; has out.txt "tap: \"x\" is '9223372036854775808%' - more than any screen has"
lacks adb/log "input tap"
verdict

new_case scroll-point
flow_file "$case_dir/flow.json" '{ "do": "scroll", "value": "down", "x": "50%", "y": "20%" }'
expect "check: a point on scroll is refused, pointing to swipe" 1 \
  "step 1 'scroll': scroll takes no point (\"x\") - for a swipe between two points use swipe" check "$case_dir/flow.json"

# Pixel ends of a swipe are scaled as a tap's are; two forms that land on one
# pixel are refused when the run works the points out.
dev_case swipe-android-pixels
flow_file "$case_dir/flow.json" '{ "do": "swipe", "x": 201, "y": 600, "toX": 201, "toY": 200 }' \
  '{ "do": "swipe", "x": "50%", "y": "50%", "toX": 201, "toY": 437 }'
run_flow "$case_dir/flow.json"
begin "swipe on Android: pixel ends are scaled; a share and a pixel on one point are refused"
status_is 1
has adb/log "shell input swipe 540 1647 540 549 823"
has out.txt "swipe: from 540,1200 to 540,1200 does not move"
count_is adb/log "input swipe" 1
verdict

# ── one of several matches: "index" (#46) ────────────────────────────────────
# xnode <id> <text> <x1> <y1> <x2> <y2> - a control with a label and an id.
xnode(){ printf '<node index="0" text="%s" resource-id="%s" class="android.widget.Button" package="com.example" content-desc="" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[%d,%d][%d,%d]" />' \
  "$2" "${1:+com.example:id/$1}" "$3" "$4" "$5" "$6"; }
atap_is(){ grep -qx "shell input tap $1" "$case_dir/adb/log" || no "no tap at $1 - the device was asked: $(grep '^shell input tap' "$case_dir/adb/log" | tr '\n' '|')"; }
no_atap(){ ! grep -q '^shell input tap' "$case_dir/adb/log" || no "a tap went to the device"; }
# Three equal buttons, listed in the dump in an order that is not the screen's:
# the lower one first, then the right one of the top row (a little lower than
# its neighbour, still the same row), then the left one.
X_GRID="$(xnode "" Continue 100 900 500 1000)$(xnode "" Continue 600 310 1000 410)$(xnode "" Continue 100 300 500 400)"

dev_case idx-tap-text
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_GRID")"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Continue", "index": 1 }' '{ "do": "tapText", "value": "Continue", "index": 2 }' \
  '{ "do": "tapText", "value": "Continue", "index": 0 }'
run_flow "$case_dir/flow.json"
begin "index: tapText counts top to bottom, then left to right, not in dump order"
status_is 0; fake_used; atap_is "800 360"; atap_is "300 950"; atap_is "300 350"
has out.txt "tap 'Continue' index 1"
verdict

dev_case idx-out-of-range
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_GRID")"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Continue", "index": 3 }'
run_flow "$case_dir/flow.json"
begin "index: past the last match the step stops, says how many matched and taps nothing"
status_is 1; no_atap
has out.txt "index 3 is out of range: 3 elements match 'Continue' as closely as the best match on the screen (the index counts from 0, top to bottom, then left to right)"
has res/flow.xml "index 3 is out of range: 3 elements match"
verdict

# Rows: centres further apart than half the smaller height are two rows, even
# when the lower one is further left.
dev_case idx-rows
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode "" Tag 100 160 400 260)$(xnode "" Tag 600 100 900 200)$(xnode "" Tag 100 1000 400 1100)$(xnode "" Tag 600 1040 900 1140)")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Tag", "index": 0 }' '{ "do": "assertText", "value": "Tag", "index": 1 }' \
  '{ "do": "assertText", "value": "Tag", "index": 2 }' '{ "do": "assertText", "value": "Tag", "index": 3 }'
run_flow "$case_dir/flow.json"
begin "index: a row is centres within half the smaller height; otherwise top to bottom"
status_is 0
has out.txt "assert (exact): 'Tag' index 0 on screen at 750 150"; has out.txt "assert (exact): 'Tag' index 1 on screen at 250 210"
has out.txt "assert (exact): 'Tag' index 2 on screen at 250 1050"; has out.txt "assert (exact): 'Tag' index 3 on screen at 750 1090"
verdict

# The frame around a control is not a second match: the tie rule of tapText.
dev_case idx-frame
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode "" Continue 0 200 1080 1200)" "$(xnode "" Continue 100 900 500 1000)" "$(xnode "" Continue 600 900 1000 1000)")"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Continue", "index": 1 }' '{ "do": "tapText", "value": "Continue", "index": 2 }'
run_flow "$case_dir/flow.json"
begin "index: a match that holds another match is its frame and does not count"
status_is 1; atap_is "800 950"
has out.txt "index 2 is out of range: 2 elements match 'Continue'"
verdict

# Off the screen and at zero size: not counted, as the single lookup ignores them.
dev_case idx-filters
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode opt "" 100 100 100 100)" "$(xnode opt "" 100 2600 500 2700)" "$(xnode opt "" 100 500 500 600)" "$(xnode opt "" 100 700 500 800)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "opt", "index": 1 }' '{ "do": "assertId", "value": "opt", "index": 2 }'
run_flow "$case_dir/flow.json"
begin "index: tapId and assertId skip zero size and off screen when counting"
status_is 1; atap_is "300 750"
has out.txt "tap id 'opt' index 1"
has out.txt "assert FAILED: index 2 is out of range: 2 elements with id 'opt' as closely as the best match on the screen"
verdict

# The shape of the issue: rows answered before stay above, and each row repeats
# the options by id. "in" names the first row with its id, so the lowest row is
# reached by the index alone: the options are counted down the screen.
X_ROWS="$(xnode row "" 0 300 1080 500)$(xnode opt Yes 100 350 500 450)$(xnode opt No 600 350 1000 450)$(xnode row "" 0 600 1080 800)$(xnode opt Yes 100 650 500 750)$(xnode opt No 600 650 1000 750)"
dev_case idx-lowest-row
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "opt", "index": 3 }'
run_flow "$case_dir/flow.json"
begin "index: option 2 of the lowest of two rows is index 3 by id"
status_is 0; atap_is "800 700"
verdict

# "in" and "index" together: the index counts inside the element only.
dev_case idx-in
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode "" Yes 100 100 500 200)$(xnode card "" 0 300 1080 500)$(xnode "" Yes 600 350 1000 450)$(xnode "" Yes 100 350 500 450)")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Yes", "in": "card", "index": 1 }' '{ "do": "assertText", "value": "Yes", "in": "card", "index": 2 }'
run_flow "$case_dir/flow.json"
begin "index with in: counted inside the element, out of range names it"
status_is 1
has out.txt "assert (exact) in 'card': 'Yes' index 1 on screen at 800 400"
has out.txt "assert FAILED (exact match): index 2 is out of range: 2 elements match 'Yes' in the element with id 'card' as closely as the best match on the screen"
verdict

dev_case idx-wait
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode item "" 0 300 1080 400)")"
screen "$case_dir/adb/dump-2.xml" "$(sroot "$(xnode item "" 0 300 1080 400)$(xnode item "" 0 500 1080 600)")"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "item", "index": 1, "timeout": 5 }' '{ "do": "waitForId", "value": "item", "index": 2, "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "index: waitForId waits for the second match, and its timeout says how many there were"
status_is 1
has out.txt "waitFor id, index 1: 'item' on screen at 540 550"
has out.txt "'item' not on screen after 1s - index 2 is out of range: 2 elements with id 'item' as closely as the best match on the screen"
verdict

dev_case idx-box
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode card "" 0 300 1080 400)$(xnode card "" 0 500 1080 700)")"
flow_file "$case_dir/flow.json" '{ "do": "assertBoxId", "value": "card", "index": 1, "box": { "minHeight": 200 } }'
run_flow "$case_dir/flow.json"
begin "index: assertBoxId measures the match it names"
status_is 0; has out.txt "assert box: id 'card' index 1 is 1080x200 at [0,500][1080,700]"
verdict

dev_case idx-optional
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_GRID")"
flow_file "$case_dir/flow.json" '{ "do": "optionalTapText", "value": "Continue", "index": 5 }'
run_flow "$case_dir/flow.json"
begin "index: optionalTapText past the last match skips and says how many matched"
status_is 0; no_atap
has out.txt "optional 'Continue' not present - skipped: index 5 is out of range: 3 elements match 'Continue'"
verdict

dev_case idx-clear
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode field "" 0 300 1080 400)$(xnode field "" 0 500 1080 600)")"
flow_file "$case_dir/flow.json" '{ "do": "clearTextId", "value": "field", "index": 2 }'
run_flow "$case_dir/flow.json"
begin "index: clearTextId past the last match touches nothing"
status_is 1; no_atap; has out.txt "index 2 is out of range: 2 elements with id 'field' as closely as the best match on the screen"
verdict

new_case idx-check
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Continue", "index": 1 }' '{ "do": "tapId", "value": "opt", "index": "0" }' \
  '{ "do": "assertText", "value": "Yes", "in": "card", "index": 2 }' '{ "do": "waitForId", "value": "item", "index": 1 }'
expect "check: index builds on the lookup verbs" 0 " - 4 steps" check "$case_dir/flow.json"

new_case idx-negative
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Continue", "index": -1 }'
expect "check: a negative index is refused" 1 "\"index\" is '-1' - it has to be a whole number from 0" check "$case_dir/flow.json"

new_case idx-fraction
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "opt", "index": 1.5 }'
expect "check: a fractional index is refused" 1 "\"index\" is '1.5' - it has to be a whole number from 0" check "$case_dir/flow.json"

new_case idx-bool
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "opt", "index": true }'
expect "check: a boolean index is refused" 1 "\"index\" is the number of the match, from 0" check "$case_dir/flow.json"

new_case idx-not
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "Item", "index": 2 }'
expect "check: assertNotText with an index points to assertCount" 1 \
  "step 'assertNotText' does not take \"index\" - to say there are fewer than N matches use assertCount with \"op\": \"atMost\"" check "$case_dir/flow.json"

new_case idx-scroll
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Item", "index": 2 }'
expect "check: a verb that does not look one element up refuses an index" 1 \
  "step 'scrollToText' does not take \"index\" - only tapText, optionalTapText, tapId" check "$case_dir/flow.json"

new_case scroll-id-keys
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "target", "direction": "up", "edges": "clear", "timeout": 3 }'
expect "check: scrollToId builds with the keys of scrollToText" 0 " - 1 steps" "$YUKTI" flow --check "$case_dir/flow.json"

new_case scroll-id-index
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "row", "index": 1 }'
expect "check: scrollToId refuses an index, as scrollToText does" 1 \
  "step 'scrollToId' does not take \"index\" - only tapText, optionalTapText, tapId" check "$case_dir/flow.json"

new_case scroll-id-in
flow_file "$case_dir/flow.json" '{ "do": "scrollToId", "value": "row", "in": "list" }'
expect "check: scrollToId refuses \"in\"" 1 "does not take \"in\"" check "$case_dir/flow.json"

ios_case ios-idx-tap
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel "" Continue 20,500,160,40)" "$(ilabel "" Continue 220,200,160,40)" "$(ilabel "" Continue 20,205,160,40)"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Continue", "index": 0 }' '{ "do": "tapText", "value": "Continue", "index": 1 }' \
  '{ "do": "tapText", "value": "Continue", "index": 2 }' '{ "do": "tapText", "value": "Continue", "index": 3 }'
run_ios "$case_dir/flow.json"
begin "index on iOS: the order of the screen, not of the list, and the same miss"
status_is 1
got="$(grep '^ui tap' "$case_dir/idb/log" | sed 's/^ui tap --udid FAKE-UDID //' | tr '\n' '|')"
[ "$got" = "100 225|300 220|100 520|" ] || no "taps were $got, wanted 100 225|300 220|100 520|"
has out.txt "index 3 is out of range: 3 elements match 'Continue' as closely as the best match on the screen"
verdict

ios_case ios-idx-id
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate opt Button 300 "" '["Button"]')" "$(istate opt Button 200 "" '["Button"]')" "$(istate opt Button 2000 "" '["Button"]')"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "opt", "index": 1 }' '{ "do": "assertId", "value": "opt", "index": 2 }'
run_ios "$case_dir/flow.json"
begin "index on iOS: assertId by id, off screen not counted"
status_is 1; has out.txt "assert id: 'opt' index 1 on screen at 200 322"
has out.txt "index 2 is out of range: 2 elements with id 'opt' as closely as the best match on the screen"
verdict

# ── how many match: assertCount (#47) ────────────────────────────────────────
X_ITEMS="$(xnode "" Item 0 300 1080 400)$(xnode "" Item 0 500 1080 600)$(xnode "" Item 0 2600 1080 2700)$(xnode "" Item 0 800 0 800)$(xnode "" "Item 3" 0 900 1080 1000)"

dev_case count-at-least
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_ITEMS")"
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Item", "op": "atLeast", "count": 2 }' \
  '{ "do": "assertCount", "value": "Item", "match": "contains", "op": "exact", "count": 3 }' \
  '{ "do": "assertCount", "value": "Item", "op": "atMost", "count": 2 }'
run_flow "$case_dir/flow.json"
begin "assertCount: off screen and zero size not counted, match as in assertText"
status_is 0; fake_used
has out.txt "assertCount (exact match): 2 elements match 'Item' on the screen, at least 2"
has out.txt "assertCount (contains match): 3 elements match 'Item' on the screen, exactly 3"
has out.txt "assertCount (exact match): 2 elements match 'Item' on the screen, at most 2"
verdict

dev_case count-fail
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_ITEMS")"
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Item", "op": "exact", "count": 3 }'
run_flow "$case_dir/flow.json"
begin "assertCount: a red step says how many were found, on the console and in the report"
status_is 1
has out.txt "assertCount (exact match) FAILED: 2 elements match 'Item' on the screen, expected exactly 3"
has res/flow.xml "2 elements match 'Item' on the screen, expected exactly 3"
verdict

dev_case count-one
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode "" Item 0 300 1080 400)")"
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Item", "op": "atLeast", "count": 2 }'
run_flow "$case_dir/flow.json"
begin "assertCount: the list of one that assertText passes on is red"
status_is 1; has out.txt "1 element matches 'Item' on the screen, expected at least 2"
verdict

dev_case count-id
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "assertCountId", "value": "opt", "op": "exact", "count": 4 }' '{ "do": "assertCountId", "value": "row", "op": "atMost", "count": 1 }'
run_flow "$case_dir/flow.json"
begin "assertCountId: by id, and atMost red with the number found"
status_is 1
has out.txt "assertCount id: 4 elements with id 'opt' on the screen, exactly 4"
has out.txt "assertCount id FAILED: 2 elements with id 'row' on the screen, expected at most 1"
verdict

dev_case count-cli
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_ITEMS")"
env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
  FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" assert-count Item assert atLeast 3 contains > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "assert-count by hand"
status_is 0; has out.txt "assertCount (contains match): 3 elements match 'Item' on the screen, at least 3"
verdict

new_case count-check
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Item", "op": "atLeast", "count": 2, "match": "contains" }' \
  '{ "do": "assertCountId", "value": "row", "op": "exact", "count": "0" }'
expect "check: assertCount and assertCountId build" 0 " - 2 steps" check "$case_dir/flow.json"

new_case count-no-op
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Item", "count": 2 }'
expect "check: assertCount without an op is refused" 1 \
  "assertCount needs \"op\" (atLeast, exact or atMost) and \"count\"" check "$case_dir/flow.json"

new_case count-bad-op
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Item", "op": "more", "count": 2 }'
expect "check: an unknown op is refused" 1 "\"op\" is \"more\" - use atLeast, exact or atMost" check "$case_dir/flow.json"

new_case count-negative
flow_file "$case_dir/flow.json" '{ "do": "assertCountId", "value": "row", "op": "exact", "count": -1 }'
expect "check: a negative count is refused" 1 "\"count\" is '-1' - it has to be a whole number from 0" check "$case_dir/flow.json"

new_case count-at-least-zero
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Item", "op": "atLeast", "count": 0 }'
expect "check: atLeast 0 cannot fail and is refused" 1 "\"atLeast\" 0 passes on any screen" check "$case_dir/flow.json"

new_case count-op-elsewhere
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Item", "op": "atLeast" }'
expect "check: op on another verb is refused" 1 "step 'assertText' does not take \"op\" - only assertCount and assertCountId do" check "$case_dir/flow.json"

new_case count-id-match
flow_file "$case_dir/flow.json" '{ "do": "assertCountId", "value": "row", "op": "exact", "count": 1, "match": "contains" }'
expect "check: assertCountId takes no match" 1 "does not take a \"match\" - only assertText, assertNotText, assertCount, waitFor and waitForNotText do" check "$case_dir/flow.json"

ios_case ios-count
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel "" Item 20,100,360,40)" "$(ilabel "" Item 20,200,360,40)" "$(ilabel "" Item 20,2000,360,40)" "$(ilabel "" Item 20,300,0,0)"
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Item", "op": "exact", "count": 2 }' '{ "do": "assertCount", "value": "Item", "op": "atLeast", "count": 3 }'
run_ios "$case_dir/flow.json"
begin "assertCount on iOS: the same filters, the same words"
status_is 1
has out.txt "assertCount (exact match): 2 elements match 'Item' on the screen, exactly 2"
has out.txt "assertCount (exact match) FAILED: 2 elements match 'Item' on the screen, expected at least 3"
verdict

# The review of #46/#47: the frame rule and the rank filter outside tapText,
# identical boxes, the order on iOS, an index with a state, the command line.
# rnode <class> <text> <desc> <clickable> <x1> <y1> <x2> <y2> [id] - an open node tag.
rnode(){ printf '<node index="0" text="%s" resource-id="%s" class="android.%s" package="com.example" content-desc="%s" checkable="false" checked="false" clickable="%s" enabled="true" focusable="%s" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[%d,%d][%d,%d]"' \
  "$2" "${9:+com.example:id/$9}" "$1" "$3" "$4" "$4" "$5" "$6" "$7" "$8"; }
# A pressable row whose label is on the row and on the text inside it.
rnrow(){ printf '%s>%s /></node>' "$(rnode view.ViewGroup "" Buy true 0 "$1" 1080 $(($1+100)))" "$(rnode widget.TextView Buy "" false 400 $(($1+30)) 680 $(($1+70)))"; }
# The same with one id on the wrapper and on the view inside it.
rnidrow(){ printf '%s>%s /></node>' "$(rnode view.ViewGroup "" "" true 0 "$1" 1080 $(($1+100)) buy)" "$(rnode widget.TextView "" "" false 400 $(($1+30)) 680 $(($1+70)) buy)"; }

dev_case idx-frame-assert
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(rnrow 300)$(rnrow 500)$(rnrow 700)")"
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Buy", "op": "exact", "count": 3 }' '{ "do": "assertText", "value": "Buy", "index": 1 }'
run_flow "$case_dir/flow.json"
begin "frame rule by text: a row labelled on itself and on its text is one match"
status_is 0
has out.txt "assertCount (exact match): 3 elements match 'Buy' on the screen, exactly 3"
has out.txt "assert (exact): 'Buy' index 1 on screen at 540 550"
verdict

dev_case idx-frame-id
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(rnidrow 300)$(rnidrow 500)$(rnidrow 700)")"
flow_file "$case_dir/flow.json" '{ "do": "assertCountId", "value": "buy", "op": "exact", "count": 3 }' '{ "do": "tapId", "value": "buy", "index": 2 }'
run_flow "$case_dir/flow.json"
begin "frame rule by id: one id on a wrapper and its inner view is one match"
status_is 0; atap_is "540 750"
has out.txt "assertCount id: 3 elements with id 'buy' on the screen, exactly 3"
verdict

dev_case idx-same-box
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(rnode widget.FrameLayout Go "" true 100 300 500 400) />$(rnode widget.Button Go "" true 100 300 500 400) />")"
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Go", "op": "exact", "count": 1 }' '{ "do": "tapText", "value": "Go", "index": 1 }'
run_flow "$case_dir/flow.json"
begin "two matches with the same box are one control"
status_is 1; no_atap
has out.txt "assertCount (exact match): 1 element matches 'Go' on the screen, exactly 1"
has out.txt "index 1 is out of range: 1 element matches 'Go' as closely as the best match on the screen"
verdict

dev_case idx-rank
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(rnode widget.TextView Continue "" false 100 300 500 400) />$(rnode widget.Button Continue "" true 100 900 500 1000) />$(rnode widget.Button Continue "" true 100 1100 500 1200) />")"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Continue", "index": 1 }' '{ "do": "tapText", "value": "Continue", "index": 2 }'
run_flow "$case_dir/flow.json"
begin "index: a caption that ranks lower is not counted, and the miss says so"
status_is 1; atap_is "300 1150"
has out.txt "index 2 is out of range: 2 elements match 'Continue' as closely as the best match on the screen, and 1 more matches less closely and is not counted"
verdict

dev_case idx-state
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode tab 300 false)" "$(snode tab 500 true)")"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "tab", "index": 1, "selected": true, "timeout": 1 }' \
  '{ "do": "assertId", "value": "tab", "index": 1, "selected": true }' '{ "do": "assertId", "value": "tab", "index": 0, "selected": true }'
run_flow "$case_dir/flow.json"
begin "index with a state: the state of the match it names"
status_is 1
has out.txt "waitFor id, index 1: 'tab' on screen at 540 550"
has out.txt "assert id: 'tab' index 1 on screen at 540 550, selected"
has out.txt "assert FAILED: 'tab' is not selected"
verdict

dev_case idx-cli
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_GRID")"
env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
  FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" find Continue text exact centre "" abc > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "an index that is not a whole number is refused by the lookup itself"
status_is 1; has out.txt "index must be a whole number from 0 to 999999, got 'abc'"; lacks out.txt "Traceback"
verdict

dev_case idx-cli-extra
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_GRID")"
env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
  FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" tap-text Continue 10 -1 > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "tap-text by hand takes no index: an extra argument is ignored and the first in the tree is tapped, as before"
status_is 0; atap_is "300 950"
verdict

new_case idx-too-big
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "x", "index": 1000000 }' 
expect "check: an index of more than six digits is refused" 1 "\"index\" is '1000000' - at most 999999" check "$case_dir/flow.json"

# iOS: a button labelled like the text inside it, two rows.
ibuy(){ printf '{"type":"Button","role_description":"button","AXUniqueId":"","AXLabel":"Buy","frame":{"x":0,"y":%s,"width":402,"height":60}}' "$1"; }
ios_case ios-idx-frame
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibuy 100)" "$(ilabel "" Buy 150,110,100,40)" "$(ibuy 200)" "$(ilabel "" Buy 150,210,100,40)"
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Buy", "op": "exact", "count": 2 }' '{ "do": "assertText", "value": "Buy", "index": 1 }'
run_ios "$case_dir/flow.json"
begin "frame rule on iOS: a button and the label inside it are one match"
status_is 0
has out.txt "assertCount (exact match): 2 elements match 'Buy' on the screen, exactly 2"
has out.txt "assert (exact): 'Buy' index 1 on screen at 200 230"
verdict

ios_case ios-idx-state
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate tab Button 300 "" '["Button","Selected"]')" "$(istate tab Button 200 "" '["Button"]')"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "tab", "index": 1, "selected": true }' '{ "do": "assertId", "value": "tab", "index": 0, "selected": true }'
run_ios "$case_dir/flow.json"
begin "index with a state on iOS"
status_is 1; has out.txt "assert id: 'tab' index 1 on screen at 200 322, selected"
has out.txt "assert FAILED: 'tab' is not selected"
verdict

# The cross review of #46/#47: one index, one screen, the same element whatever
# the verb; a count inside one element; an index with nothing to count.
dev_case idx-rn-two-rows
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(rnrow 300)$(rnrow 500)")"
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "Buy", "op": "exact", "count": 2 }' \
  '{ "do": "assertText", "value": "Buy", "index": 1 }' '{ "do": "tapText", "value": "Buy", "index": 1 }'
run_flow "$case_dir/flow.json"
begin "frame rule: two pressable rows count 2, and assertText and tapText index 1 are the same row"
status_is 0
has out.txt "assertCount (exact match): 2 elements match 'Buy' on the screen, exactly 2"
has out.txt "assert (exact): 'Buy' index 1 on screen at 540 550"; atap_is "540 550"
verdict

dev_case count-in
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "assertCountId", "value": "opt", "in": "row", "op": "exact", "count": 2 }' \
  '{ "do": "assertCount", "value": "Yes", "in": "row", "op": "exact", "count": 1 }' \
  '{ "do": "assertCountId", "value": "opt", "in": "missing", "op": "atLeast", "count": 1 }'
run_flow "$case_dir/flow.json"
begin "assertCount with in: counted inside the element; a missing element is named"
status_is 1
has out.txt "assertCount id: 2 elements with id 'opt' in the element with id 'row' on the screen, exactly 2"
has out.txt "assertCount (exact match): 1 element matches 'Yes' in the element with id 'row' on the screen, exactly 1"
has out.txt "assertCount FAILED: no element with id 'missing'"
verdict

ios_case ios-count-in
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel row "" 0,100,402,60)" "$(ilabel opt "" 20,110,100,40)" "$(ilabel opt "" 200,110,100,40)" "$(ilabel opt "" 20,300,100,40)"
flow_file "$case_dir/flow.json" '{ "do": "assertCountId", "value": "opt", "in": "row", "op": "exact", "count": 2 }'
run_ios "$case_dir/flow.json"
begin "assertCountId with in on iOS"
status_is 0; has out.txt "assertCount id: 2 elements with id 'opt' in the element with id 'row' on the screen, exactly 2"
verdict

dev_case idx-zero
screen "$case_dir/adb/dump-1.xml" "$(sroot "$X_GRID")"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Nope", "index": 1 }'
run_flow "$case_dir/flow.json"
begin "index with no match at all: out of range with 0"
status_is 1; no_atap; has out.txt "index 1 is out of range: 0 elements match 'Nope' on the screen"
verdict

dev_case idx-zero-wait
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode item "" 0 300 1080 300)")"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "item", "index": 0, "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "index with no match: waitForId still says the namesake is at zero size"
status_is 1; has out.txt "'item' not on screen after 1s - at zero size [0,300][1080,300]"
verdict

# ── which of the elements with the "in" id: "inIndex" and "inAny" (#180) ─────
# A list whose rows repeat the same ids, listed in the dump in an order that is
# not the screen's: the middle row first. A line with the same words as a row
# stands above the list, outside every row. Plain "in" is the first in the tree
# (the middle row); "inIndex" counts as "index" does, top to bottom; "inAny"
# looks inside every row and nowhere else.
H_ROWS="$(xnode history-row "" 0 600 1080 800)$(xnode history-row-amount "20 kg" 40 650 700 750)$(xnode "" Edit 800 650 1040 750)"
H_ROWS="$H_ROWS$(xnode history-row "" 0 300 1080 500)$(xnode history-row-amount "10 kg" 40 350 700 450)$(xnode "" Edit 800 350 1040 450)"
H_ROWS="$H_ROWS$(xnode history-row "" 0 900 1080 1100)$(xnode history-row-amount "30 kg" 40 950 700 1050)$(xnode "" Edit 800 950 1040 1050)"
H_SUM="$(xnode summary "40 kg" 40 150 1040 250)"

dev_case in-index-row
screen "$case_dir/adb/dump-1.xml" "$(sroot "$H_SUM$H_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "history-row-amount", "inIndex": 1 }' \
  '{ "do": "assertText", "value": "10 kg", "in": "history-row-amount", "inIndex": 0 }' \
  '{ "do": "tapText", "value": "Edit", "in": "history-row", "inIndex": 1 }' \
  '{ "do": "assertText", "value": "10 kg", "in": "history-row-amount", "inIndex": 1 }'
run_flow "$case_dir/flow.json"
begin "inIndex: the check reads the N-th row, counted top to bottom, not in the order of the tree"
status_is 1; fake_used
has out.txt "assert (exact) in 'history-row-amount' index 1: '20 kg' on screen at 370 700"
has out.txt "assert (exact) in 'history-row-amount' index 0: '10 kg' on screen at 370 400"
has out.txt "tap 'Edit' in 'history-row' index 1"; atap_is "920 700"
has out.txt "assert FAILED (exact match): '10 kg' not in the element with id 'history-row-amount' index 1"
verdict

dev_case in-index-out-of-range
screen "$case_dir/adb/dump-1.xml" "$(sroot "$H_SUM$H_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "history-row-amount", "inIndex": 3 }'
run_flow "$case_dir/flow.json"
begin "inIndex past the last row: the step says how many rows there were"
status_is 1
has out.txt "assert FAILED: index 3 is out of range: 3 elements with id 'history-row-amount' (named by \"in\") on the screen"
verdict

dev_case in-index-out-of-range-wait
screen "$case_dir/adb/dump-1.xml" "$(sroot "$H_SUM$H_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "20 kg", "in": "history-row-amount", "inIndex": 3, "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "inIndex past the last row: waitFor polls, then says how many rows there were"
status_is 1
has out.txt "'20 kg' not on screen after 1s - index 3 is out of range: 3 elements with id 'history-row-amount' (named by \"in\") on the screen"
verdict

dev_case in-any
screen "$case_dir/adb/dump-1.xml" "$(sroot "$H_SUM$H_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "30 kg", "in": "history-row-amount", "inAny": true }' \
  '{ "do": "waitFor", "value": "10 kg", "in": "history-row-amount", "inAny": true, "timeout": 1 }' \
  '{ "do": "assertNotText", "value": "40 kg", "in": "history-row-amount", "inAny": true }' \
  '{ "do": "assertText", "value": "40 kg", "in": "history-row-amount", "inAny": true }'
run_flow "$case_dir/flow.json"
begin "inAny: a value in any row passes, a value outside every row is not in any of them"
status_is 1
has out.txt "assert (exact) in any 'history-row-amount': '30 kg' on screen at 370 1000"
has out.txt "waitFor (exact match) in any 'history-row-amount': '10 kg' on screen at 370 400"
has out.txt "assertNot (exact) in any 'history-row-amount': '40 kg' in none of them"
has out.txt "assert FAILED (exact match): '40 kg' not in any element with id 'history-row-amount'"
verdict

dev_case in-any-not
screen "$case_dir/adb/dump-1.xml" "$(sroot "$H_SUM$H_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "20 kg", "in": "history-row-amount", "inAny": true }'
run_flow "$case_dir/flow.json"
begin "inAny: assertNotText fails when the text is in one of the rows"
status_is 1
has out.txt "assertNot FAILED (exact match): '20 kg' IS in an element with id 'history-row-amount', at 370 700"
verdict

dev_case in-plain-first
screen "$case_dir/adb/dump-1.xml" "$(sroot "$H_SUM$H_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "history-row-amount" }' \
  '{ "do": "assertText", "value": "10 kg", "in": "history-row-amount" }'
run_flow "$case_dir/flow.json"
begin "in without inIndex or inAny: the first element with the id in the tree, as before"
status_is 1
has out.txt "assert (exact) in 'history-row-amount': '20 kg' on screen at 370 700"
has out.txt "assert FAILED (exact match): '10 kg' not in the element with id 'history-row-amount'"
verdict

dev_case count-in-any
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode row "" 0 300 1080 500)$(xnode opt Yes 100 350 500 450)$(xnode opt No 600 350 1000 450)$(xnode row "" 0 600 1080 800)$(xnode opt Yes 100 650 500 750)")"
flow_file "$case_dir/flow.json" '{ "do": "assertCountId", "value": "opt", "in": "row", "inAny": true, "op": "exact", "count": 1 }' \
  '{ "do": "assertCountId", "value": "opt", "in": "row", "inIndex": 0, "op": "exact", "count": 2 }' \
  '{ "do": "assertCount", "value": "No", "in": "row", "inAny": true, "op": "atLeast", "count": 1 }' \
  '{ "do": "assertCountId", "value": "opt", "in": "row", "inAny": true, "op": "exact", "count": 3 }'
run_flow "$case_dir/flow.json"
begin "assertCount with inAny counts in each row and passes when one row holds; with inIndex, in that row"
status_is 1
has out.txt "assertCount id: the element with id 'row' index 1 holds exactly 1 element with id 'opt' on the screen - counted 2, 1, top to bottom"
has out.txt "assertCount id: 2 elements with id 'opt' in the element with id 'row' index 0 on the screen, exactly 2"
has out.txt "assertCount (exact match): the element with id 'row' index 0 holds at least 1 match of 'No' on the screen - counted 1, 0, top to bottom"
has out.txt "assertCount id FAILED: none of the 2 elements with id 'row' on the screen holds exactly 3 elements with id 'opt' - counted 2, 1, top to bottom"
verdict

ios_case ios-in-which
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel history-row-amount "20 kg" 20,200,300,40)" "$(ilabel history-row-amount "10 kg" 20,100,300,40)" \
  "$(ilabel row "" 0,300,402,60)" "$(ilabel opt "" 20,310,100,40)" "$(ilabel opt "" 200,310,100,40)" "$(ilabel row "" 0,400,402,60)" "$(ilabel opt "" 20,410,100,40)"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "history-row-amount", "inIndex": 1 }' \
  '{ "do": "assertText", "value": "10 kg", "in": "history-row-amount", "inAny": true }' \
  '{ "do": "assertCountId", "value": "opt", "in": "row", "inAny": true, "op": "exact", "count": 1 }' \
  '{ "do": "assertText", "value": "20 kg", "in": "history-row-amount", "inIndex": 2 }'
run_ios "$case_dir/flow.json"
begin "inIndex and inAny on iOS: the same order and the same words"
status_is 1
has out.txt "assert (exact) in 'history-row-amount' index 1: '20 kg' on screen at 170 220"
has out.txt "assert (exact) in any 'history-row-amount': '10 kg' on screen at 170 120"
has out.txt "assertCount id: the element with id 'row' index 1 holds exactly 1 element with id 'opt' on the screen - counted 2, 1, top to bottom"
has out.txt "assert FAILED: index 2 is out of range: 2 elements with id 'history-row-amount' (named by \"in\") on the screen"
verdict

# The element "in" names is a container: of two elements with the id, one
# inside the other, "inIndex" and "inAny" keep the one around, as plain "in"
# does when it comes first in the tree. "B" lies in the outer row only.
N_ROW="$(xnode row "" 0 300 1080 500)$(xnode row "" 100 320 700 480)$(xnode "" A 150 350 650 450)$(xnode "" B 800 350 1040 450)"
dev_case in-nested
screen "$case_dir/adb/dump-1.xml" "$(sroot "$N_ROW")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "B", "in": "row" }' \
  '{ "do": "assertText", "value": "B", "in": "row", "inAny": true }' \
  '{ "do": "assertText", "value": "B", "in": "row", "inIndex": 0 }' \
  '{ "do": "assertCount", "value": "A", "in": "row", "inAny": true, "op": "exact", "count": 1 }' \
  '{ "do": "assertText", "value": "A", "in": "row", "inIndex": 1 }'
run_flow "$case_dir/flow.json"
begin "in nested in the same id: inAny and inIndex keep the element around, as plain in does"
status_is 1
has out.txt "assert (exact) in 'row': 'B' on screen at 920 400"
has out.txt "assert (exact) in any 'row': 'B' on screen at 920 400"
has out.txt "assert (exact) in 'row' index 0: 'B' on screen at 920 400"
has out.txt "assertCount (exact match): the element with id 'row' index 0 holds exactly 1 match of 'A' on the screen - counted 1, top to bottom"
has out.txt "assert FAILED: index 1 is out of range: 1 element with id 'row' (named by \"in\") on the screen"
verdict

dev_case in-nested-not
screen "$case_dir/adb/dump-1.xml" "$(sroot "$N_ROW")"
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "B", "in": "row", "inAny": true }'
run_flow "$case_dir/flow.json"
begin "in nested in the same id: assertNotText with inAny sees the text in the element around"
status_is 1; has out.txt "assertNot FAILED (exact match): 'B' IS in an element with id 'row', at 920 400"
verdict

ios_case ios-in-nested
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel row "" 0,300,402,100)" "$(ilabel row "" 10,310,200,80)" "$(ilabel "" A 20,320,150,40)" "$(ilabel "" B 250,320,100,40)"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "B", "in": "row", "inAny": true }' \
  '{ "do": "assertText", "value": "B", "in": "row", "inIndex": 0 }' \
  '{ "do": "assertNotText", "value": "B", "in": "row", "inAny": true }'
run_ios "$case_dir/flow.json"
begin "in nested in the same id on iOS: the element around is kept"
status_is 1
has out.txt "assert (exact) in any 'row': 'B' on screen at 300 340"
has out.txt "assert (exact) in 'row' index 0: 'B' on screen at 300 340"
has out.txt "assertNot FAILED (exact match): 'B' IS in an element with id 'row', at 300 340"
verdict

# On Android the inner row may end a pixel past the one around it (#226): still
# one element with the id, as it is one row to the candidates inside it.
dev_case in-nested-pixel
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode row "" 0 300 1080 500)$(xnode row "" 100 320 700 501)$(xnode "" A 150 350 650 450)")"
flow_file "$case_dir/flow.json" '{ "do": "assertCount", "value": "A", "in": "row", "inAny": true, "op": "exact", "count": 1 }' \
  '{ "do": "assertText", "value": "A", "in": "row", "inIndex": 1 }'
run_flow "$case_dir/flow.json"
begin "in nested in the same id, the inner one a pixel past the one around: one element"
status_is 1
has out.txt "counted 1, top to bottom"
has out.txt "index 1 is out of range: 1 element with id 'row' (named by \"in\") on the screen"
verdict

# "inIndex" names the row and "index" the match inside it: "option 1 of row 2".
dev_case in-index-with-index
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode row "" 0 300 1080 500)$(xnode opt Yes 100 350 500 450)$(xnode opt No 600 350 1000 450)$(xnode row "" 0 600 1080 800)$(xnode opt Yes 100 650 500 750)$(xnode opt No 600 650 1000 750)")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Yes", "in": "row", "inIndex": 1, "index": 0 }' \
  '{ "do": "tapText", "value": "No", "in": "row", "inIndex": 1, "index": 0 }' \
  '{ "do": "assertText", "value": "Yes", "in": "row", "inIndex": 1, "index": 1 }'
run_flow "$case_dir/flow.json"
begin "inIndex with index: the index counts inside the row inIndex names"
status_is 1
has out.txt "assert (exact) in 'row' index 1: 'Yes' index 0 on screen at 300 700"
atap_is "800 700"
has out.txt "index 1 is out of range: 1 element matches 'Yes' in the element with id 'row' index 1"
verdict

dev_case in-index-out-of-range-not
screen "$case_dir/adb/dump-1.xml" "$(sroot "$H_SUM$H_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "40 kg", "in": "history-row-amount", "inIndex": 5 }'
run_flow "$case_dir/flow.json"
begin "inIndex past the last row: assertNotText fails, nothing is absent from a row that is not there"
status_is 1
has out.txt "assertNot FAILED: index 5 is out of range: 3 elements with id 'history-row-amount' (named by \"in\") on the screen"
verdict

# The middle row comes first in the tree; "inAny" answers the top row.
dev_case in-any-tap
screen "$case_dir/adb/dump-1.xml" "$(sroot "$H_SUM$H_ROWS")"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Edit", "in": "history-row", "inAny": true }' \
  '{ "do": "tapText", "value": "Edit", "in": "history-row", "inAny": true }'
run_flow "$case_dir/flow.json"
begin "inAny: the first match in the order of the screen, not of the tree - tapText taps the top row"
status_is 0
has out.txt "assert (exact) in any 'history-row': 'Edit' on screen at 920 400"
has out.txt "tap 'Edit' in any 'history-row'"; atap_is "920 400"
verdict

ios_case ios-in-any-tap
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel row "" 0,200,402,60)" "$(ilabel "" Edit 300,210,80,40)" "$(ilabel row "" 0,100,402,60)" "$(ilabel "" Edit 300,110,80,40)"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Edit", "in": "row", "inAny": true, "timeout": 1 }' \
  '{ "do": "tapText", "value": "Edit", "in": "row", "inAny": true }' \
  '{ "do": "assertNotText", "value": "Edit", "in": "row", "inIndex": 2 }'
run_ios "$case_dir/flow.json"
begin "inAny and inIndex on iOS: waitFor and tapText take the top row, assertNotText past the last row fails"
status_is 1
has out.txt "waitFor (exact match) in any 'row': 'Edit' on screen at 340 130"
has idb/log "ui tap --udid FAKE-UDID 340 130"
has out.txt "assertNot FAILED: index 2 is out of range: 2 elements with id 'row' (named by \"in\") on the screen"
verdict

new_case in-which-no-in
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "inIndex": 1 }'
expect "check: inIndex without in is refused" 1 \
  "step 1 'assertText': \"inIndex\" says which of the elements with the \"in\" id to look inside - name that id with \"in\"" check "$case_dir/flow.json"

new_case in-which-both
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "row", "inIndex": 1, "inAny": true }'
expect "check: inIndex and inAny together are refused" 1 \
  "step 1 'assertText': \"inIndex\" and \"inAny\" do not go together" check "$case_dir/flow.json"

new_case in-any-index
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "row", "inAny": true, "index": 1 }'
expect "check: index with inAny is refused" 1 \
  "step 1 'assertText': \"index\" does not go with \"inAny\"" check "$case_dir/flow.json"

new_case in-any-not-bool
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "row", "inAny": "true" }'
expect "check: an inAny that is not true or false is refused" 1 \
  "step 1 'assertText': \"inAny\" is true or false, got \"true\"" check "$case_dir/flow.json"

new_case in-index-not-whole
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "row", "inIndex": "1st" }'
expect "check: an inIndex that is not a whole number is refused" 1 \
  "step 1 'assertText': \"inIndex\" is '1st' - it has to be a whole number from 0" check "$case_dir/flow.json"

new_case in-index-wrong-step
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "opt", "inIndex": 1 }'
expect "check: inIndex on a step that does not take in is refused" 1 \
  "step 1 'tapId': step 'tapId' does not take \"inIndex\" - only assertText, assertNotText, waitFor, tapText, assertCount, assertCountId, assertNumber do" check "$case_dir/flow.json"

new_case in-any-false
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "row", "inAny": false, "index": 1 }'
expect "check: inAny false is plain in, and goes with an index" 0 "" check "$case_dir/flow.json"

new_case in-any-false-index
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "20 kg", "in": "row", "inAny": false, "inIndex": 1 }'
expect "check: inAny false is no key, and goes with inIndex" 0 "" check "$case_dir/flow.json"

# ── "index" with "in" on tapText and with "at" on tapId ──────────────────────
# tapText "in" (#146) and tapId "at" (#129) landed next to the index: the index
# counts inside the element, and the point is taken on the match it picks.
# Two "Details" links inside the note, one more below it, outside.
IX_NOTE="$(tnode consent-note "" 40,1000,1040,1300)"
IX_L1="$(lnode "Details" 100,1050,300,1100)"
IX_L2="$(lnode "Details" 600,1050,800,1100)"
IX_OUT="$(lnode "Details" 100,1500,300,1550)"

dev_case idx-in-tap
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IX_NOTE" "$IX_OUT" "$IX_L1" "$IX_L2"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Details", "in": "consent-note", "index": 1 }'
run_flow "$case_dir/flow.json"
begin "tapText in with index: the second match inside the element, the one outside not counted"
status_is 0; has out.txt "tap 'Details' in 'consent-note' index 1"; atap_is "700 1075"
verdict

dev_case idx-in-range
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IX_NOTE" "$IX_OUT" "$IX_L1" "$IX_L2"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Details", "in": "consent-note", "index": 2 }'
run_flow "$case_dir/flow.json"
begin "tapText in with index past the last: counts inside the element, nothing tapped"
status_is 1; has out.txt "index 2 is out of range: 2 elements match 'Details' in the element with id 'consent-note' as closely as the best match on the screen"
no_atap
verdict

dev_case idx-in-part
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$LN_NOTE"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Terms of Use", "in": "consent-note", "index": 0 }'
run_flow "$case_dir/flow.json"
begin "tapText in with index: words that are only part of a longer text keep their own words, not 'out of range'"
status_is 1; has out.txt "'Terms of Use' is part of a longer text in the element with id 'consent-note' and has no element of its own to tap"
lacks out.txt "out of range"; no_atap
verdict

ios_case ios-idx-in-tap
tree "$case_dir/idb/desc-1.json" "$iroot" \
  '{"type":"Other","role_description":"group","AXUniqueId":"consent-note","AXLabel":null,"frame":{"x":10,"y":490,"width":370,"height":100}}' \
  '{"type":"Link","role_description":"link","AXUniqueId":null,"AXLabel":"Details","frame":{"x":30,"y":550,"width":100,"height":20}}' \
  '{"type":"Link","role_description":"link","AXUniqueId":null,"AXLabel":"Details","frame":{"x":200,"y":550,"width":100,"height":20}}' \
  '{"type":"Link","role_description":"link","AXUniqueId":null,"AXLabel":"Details","frame":{"x":30,"y":700,"width":100,"height":20}}'
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Details", "in": "consent-note", "index": 1 }'
run_ios "$case_dir/flow.json"
begin "tapText in with index on iOS: the second match inside the element"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 250 560"; lacks idb/log "ui tap --udid FAKE-UDID 80 560"
verdict

# Two tracks 1000x80 under one id, at y 1000 and 1200.
dev_case idx-at
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)$(bnode track 40 1200 1040 1280)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "x": "25%" }, "index": 1 }'
run_flow "$case_dir/flow.json"
begin "tapId at with index: the point on the second track"
status_is 0; taps_are "290 1240|"; has out.txt "tap id 'track' index 1 at 25% x 50% of 1000x80: 290,1240"
verdict

dev_case idx-at-range
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode track 40 1000 1040 1080)$(bnode track 40 1200 1040 1280)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "x": "25%" }, "index": 2 }'
run_flow "$case_dir/flow.json"
begin "tapId at with index past the last: says how many, nothing tapped"
status_is 1; has out.txt "index 2 is out of range: 2 elements with id 'track' as closely as the best match on the screen"; taps_are ""
verdict

ios_case ios-idx-at
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(istate track Slider 200 "" '[]')" "$(istate track Slider 300 "" '[]')"
ipoint track 20 300 360 44
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "track", "at": { "x": "25%" }, "index": 1 }'
run_ios "$case_dir/flow.json"
begin "tapId at with index on iOS: the point on the second slider, in points"
status_is 0; has idb/log "ui tap --udid FAKE-UDID 110 322"
verdict

# ── background, foreground, relaunch (#53) ──────────────────────────────────
# bg_case <name> - an Android case: variant "app" is com.example, installed,
# running as pid 4242 and in front.
bg_case(){ dev_case "$1"; app_cfg android package
  printf '%s\n' com.example > "$case_dir/adb/packages"; printf '4242' > "$case_dir/adb/app-pid"
  printf '  mCurrentFocus=Window{3c4d u0 com.example/com.example.MainActivity}\n' > "$case_dir/adb/focus"; }
run_bg(){ run_flow "$1" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json"; }
LAUNCHER='  mCurrentFocus=Window{1a2b u0 com.android.launcher3/com.android.launcher3.Launcher}'

bg_case bg-and-back
flow_file "$case_dir/flow.json" '{ "do": "background", "value": 1 }' '{ "do": "foreground" }'
run_bg "$case_dir/flow.json"
begin "background and foreground: Home, the launcher in front for a second, the same process back"
status_is 0; has adb/log "shell input keyevent 3"; has adb/log "shell monkey -p com.example -c android.intent.category.LAUNCHER 1"
has out.txt "background: com.example behind com.android.launcher3 for 1 s"
has out.txt "foreground: com.example back in front, the same process (4242)"
verdict

bg_case bg-no-value
flow_file "$case_dir/flow.json" '{ "do": "background" }'
run_bg "$case_dir/flow.json"
begin "background with no value: to the home screen and left there"
status_is 0; has out.txt "behind com.android.launcher3 for 0 s"; lacks adb/log "monkey"
verdict

bg_case bg-home-ignored
touch "$case_dir/adb/home-ignored"
flow_file "$case_dir/flow.json" '{ "do": "background" }'
run_bg "$case_dir/flow.json"
begin "background: a Home that did not land fails the step"
status_is 1; has out.txt "background: com.example is still in front 5 s after Home"
verdict

bg_case bg-not-in-front
printf '%s\n' "$LAUNCHER" > "$case_dir/adb/focus"
flow_file "$case_dir/flow.json" '{ "do": "background" }'
run_bg "$case_dir/flow.json"
begin "background: an app that is not in front is refused, no Home pressed"
status_is 1; has out.txt "background: com.example is not in front - in front: com.android.launcher3 - there is nothing to send to the background"
lacks adb/log "keyevent 3"
verdict

bg_case fg-new-process
touch "$case_dir/adb/launch-restarts"
flow_file "$case_dir/flow.json" '{ "do": "background" }' '{ "do": "foreground" }'
run_bg "$case_dir/flow.json"
begin "foreground: an app that comes back as a new process fails - a cold start is not a return"
status_is 1; has out.txt "foreground: com.example came back as a new process (pid 4242, now 4243) - it was started afresh, not resumed"
verdict

bg_case fg-not-running
printf '' > "$case_dir/adb/app-pid"; printf '%s\n' "$LAUNCHER" > "$case_dir/adb/focus"
flow_file "$case_dir/flow.json" '{ "do": "foreground" }'
run_bg "$case_dir/flow.json"
begin "foreground: an app that is not running is not started, the step fails"
status_is 1; has out.txt "foreground: com.example is not running any more"; lacks adb/log "monkey"
verdict

bg_case fg-already-front
flow_file "$case_dir/flow.json" '{ "do": "foreground" }'
run_bg "$case_dir/flow.json"
begin "foreground: an app already in front fails - nothing was brought back"
status_is 1; has out.txt "foreground: com.example is already in front - there is nothing to bring back"; lacks adb/log "monkey"
verdict

bg_case fg-launch-ignored
touch "$case_dir/adb/launch-ignored"
flow_file "$case_dir/flow.json" '{ "do": "background" }' '{ "do": "foreground" }'
run_bg "$case_dir/flow.json"
begin "foreground: an app that did not come to the front fails with what is there"
status_is 1; has out.txt "foreground: com.example is not in front 10 s after it was called - in front: com.android.launcher3"
verdict

bg_case relaunch-android
flow_file "$case_dir/flow.json" '{ "do": "relaunch" }'
run_bg "$case_dir/flow.json"
begin "relaunch: force-stop, then the launcher intent, data untouched"
status_is 0; has adb/log "shell am force-stop com.example"; has adb/log "shell monkey -p com.example"; lacks adb/log "pm clear"
has out.txt "relaunch: com.example started again as a new process (4242 -> 5001), its data kept"
[ "$(grep -n 'force-stop com.example' "$case_dir/adb/log" | cut -d: -f1)" -lt "$(grep -n 'monkey -p com.example' "$case_dir/adb/log" | cut -d: -f1)" ] || no "the start came before the stop"
verdict

bg_case relaunch-not-stopped
touch "$case_dir/adb/stop-ignored"
flow_file "$case_dir/flow.json" '{ "do": "relaunch" }'
run_bg "$case_dir/flow.json"
begin "relaunch: the same process in front after it is a failure - nothing was stopped"
status_is 1; has out.txt "relaunch: com.example is the same process as before (4242) - it was not stopped"
verdict

bg_case bg-no-variant
flow_file "$case_dir/flow.json" '{ "do": "background" }'
run_flow "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "background: a run with no variant says which variable to set"
status_is 1; has out.txt "background: this run does not know which app it is about - set \$YUKTI_VARIANT"; lacks adb/log "keyevent"
verdict

new_case bg-check
flow_file "$case_dir/ok.json" '{ "do": "background", "value": 5 }' '{ "do": "foreground" }' '{ "do": "relaunch" }'
expect "background, foreground, relaunch: the builder takes them" 0 " - 3 steps" check "$case_dir/ok.json"
flow_file "$case_dir/secs.json" '{ "do": "background", "value": "1.5" }'
expect "background: seconds that are not whole are refused" 1 "step 1 'background': \"value\" is how many whole seconds the app stays in the background, got '1.5'" check "$case_dir/secs.json"
flow_file "$case_dir/long.json" '{ "do": "background", "value": 6000 }'
expect "background: more than 600 seconds is refused" 1 "step 1 'background': 6000 seconds - the most is 600" check "$case_dir/long.json"
flow_file "$case_dir/fg.json" '{ "do": "foreground", "value": "qa" }'
expect "foreground: a value is refused - it acts on the app of the run" 1 "step 1 'foreground' does not take a \"value\" - it acts on the app of \$YUKTI_VARIANT" check "$case_dir/fg.json"
flow_file "$case_dir/rl.json" '{ "do": "relaunch", "value": "qa" }'
expect "relaunch: a value is refused - it acts on the app of the run" 1 "step 1 'relaunch' does not take a \"value\"" check "$case_dir/rl.json"

# iOS: the same app as "Example App", running as pid 4242, its tree with the
# app's root in front.
ibg_case(){ ios_case "$1"; mkdir -p "$case_dir/xcrun/Example.app"; app_cfg ios bundleId
  "$PY3" -c 'import plistlib, sys
with open(sys.argv[1], "wb") as fh: plistlib.dump({"CFBundleDisplayName": "Example App", "CFBundleName": "Example"}, fh)' "$case_dir/xcrun/Example.app/Info.plist"
  printf '%s' "$case_dir/xcrun/Example.app" > "$case_dir/xcrun/container"
  printf 'PID\tStatus\tLabel\n4242\t0\tUIKitApplication:com.example[1a2b][rb-legacy]\n' > "$case_dir/xcrun/launchctl"
  tree "$case_dir/idb/desc-1.json" '{"type":"Application","role_description":"application","AXLabel":"Example App","frame":{"x":0,"y":0,"width":402,"height":874}}'; }
run_ibg(){ local f="$1"; shift
  run_ios "$f" PATH="$ROOT/tests/fake-sdk/stacks-bin:$ROOT/tests/fake-sdk/xcrun-bin:$ROOT/tests/fake-sdk/idb-bin:$PATH" \
  FAKE_XCRUN_DIR="$case_dir/xcrun" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json" "$@"; }
PY3="$(command -v python3)"

# ── the notification shade (#252) ───────────────────────────────────────────
# shade_case <name> - the app on the screen, and behind the shade one
# notification, "Test reminder", its centre 540,460.
shade_case(){ bg_case "$1"
  screen "$case_dir/adb/dump-1.xml" "$(node Button go Go)"
  screen "$case_dir/adb/shade.xml" \
    '<node class="android.widget.TextView" package="com.android.systemui" text="Test reminder" resource-id="android:id/title" clickable="true" bounds="[40,400][1040,520]" />'; }
OPEN_N='{ "do": "openNotifications" }'; CLOSE_N='{ "do": "closeNotifications" }'

shade_case shade-find-tap
flow_file "$case_dir/flow.json" "$OPEN_N" '{ "do": "waitFor", "value": "Test reminder" }' '{ "do": "tapText", "value": "Test reminder" }' '{ "do": "waitForId", "value": "go" }'
run_bg "$case_dir/flow.json"
begin "notifications: open the shade, wait for one by its text, tap it, the app is there"
status_is 0; fake_used; has adb/log "shell cmd statusbar expand-notifications"; has out.txt "openNotifications: the notification shade is open"; taps_are "540 460|"; lacks adb/log "input swipe"
verdict

shade_case shade-open-close
flow_file "$case_dir/flow.json" "$OPEN_N" "$CLOSE_N" '{ "do": "assertId", "value": "go" }'
run_bg "$case_dir/flow.json"
begin "notifications: opened and closed, the screen of the app is back"
status_is 0; has adb/log "shell cmd statusbar collapse"; has out.txt "closeNotifications: the notification shade is closed"; count_is adb/log "statusbar collapse" 1
verdict

shade_case shade-missing
flow_file "$case_dir/flow.json" "$OPEN_N" '{ "do": "waitFor", "value": "Another one", "timeout": 1 }'
run_bg "$case_dir/flow.json"
begin "notifications: one that is not in the shade fails the wait"
status_is 1; has out.txt "Another one"; taps_are ""
verdict

shade_case shade-not-opened
touch "$case_dir/adb/shade-stuck"
flow_file "$case_dir/flow.json" "$OPEN_N"
run_bg "$case_dir/flow.json"
begin "notifications: a shade that did not open fails the step"
status_is 1; has out.txt "openNotifications: the notification shade is not on the screen, read ten times after it was opened"; count_is adb/log "statusbar collapse" 1
verdict

shade_case shade-not-closed
touch "$case_dir/adb/shade-stuck" "$case_dir/adb/shade"
flow_file "$case_dir/flow.json" "$CLOSE_N"
run_bg "$case_dir/flow.json"
begin "notifications: a shade that did not close fails the step"
status_is 1; has out.txt "closeNotifications: the notification shade is still on the screen, read ten times after it was closed"
verdict

shade_case shade-refused
touch "$case_dir/adb/shade-refused"
flow_file "$case_dir/flow.json" "$OPEN_N"
run_bg "$case_dir/flow.json"
begin "notifications: a device that refuses the command fails the step by that name"
status_is 1; has out.txt "openNotifications: the device refused to open the notification shade"
verdict

shade_case shade-already
touch "$case_dir/adb/shade"
flow_file "$case_dir/flow.json" "$OPEN_N" "$CLOSE_N" "$CLOSE_N"
run_bg "$case_dir/flow.json"
begin "notifications: a shade already as the step wants it is left alone, and said"
status_is 0; has out.txt "openNotifications: the shade is open already"; has out.txt "closeNotifications: the shade is closed already"
lacks adb/log "expand-notifications"; count_is adb/log "statusbar collapse" 1
verdict

shade_case shade-late
echo 2 > "$case_dir/adb/shade-late"
flow_file "$case_dir/flow.json" "$OPEN_N" '{ "do": "assertText", "value": "Test reminder" }'
run_bg "$case_dir/flow.json"
begin "notifications: a shade that takes a moment to come is waited for"
status_is 0; has out.txt "openNotifications: the notification shade is open"
verdict

shade_case shade-close-refused
touch "$case_dir/adb/shade-refused" "$case_dir/adb/shade"
flow_file "$case_dir/flow.json" "$CLOSE_N"
run_bg "$case_dir/flow.json"
begin "notifications: a device that refuses to close fails the step by that name"
status_is 1; has out.txt "closeNotifications: the device refused to close the notification shade"
verdict

# The most common failure: the notification never came. The screenshot is taken
# with the shade still there, and the next flow finds the app.
shade_case shade-left-open
flow_file "$case_dir/flow.json" "$OPEN_N" '{ "do": "waitFor", "value": "Another one", "timeout": 1 }'
run_bg "$case_dir/flow.json"
begin "notifications: a flow that failed with the shade open closes it, after the screenshot"
status_is 1; file_absent adb/shade; count_is adb/log "statusbar collapse" 1
got="$(grep -oE 'screencap|statusbar collapse' "$case_dir/adb/log" | tr '\n' '|')"
[ "$got" = "screencap|statusbar collapse|" ] || no "the order was '$got'"
verdict

shade_case shade-not-ours
touch "$case_dir/adb/shade"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Another one", "timeout": 1 }'
run_bg "$case_dir/flow.json"
begin "notifications: a flow that opened no shade closes none at its end"
status_is 1; lacks adb/log "statusbar"
verdict

new_case shade-value
flow_file "$case_dir/open.json" '{ "do": "openNotifications", "value": "Test reminder" }'
expect "notifications: open takes no value" 1 "step 1 'openNotifications' does not take a \"value\"" check "$case_dir/open.json"
flow_file "$case_dir/close.json" '{ "do": "closeNotifications", "value": "x" }'
expect "notifications: close takes no value" 1 "step 1 'closeNotifications' does not take a \"value\"" check "$case_dir/close.json"

# iOS: Notification Center is the screen while it is open, its root another name.
icenter_case(){ ibg_case "$1"; echo "402 874" > "$case_dir/idb/screen"
  tree "$case_dir/idb/center.json" '{"type":"Application","role_description":"application","AXLabel":"Notification Center","frame":{"x":0,"y":0,"width":402,"height":874}}'; }
icenter_case ios-center
flow_file "$case_dir/flow.json" "$OPEN_N" "$CLOSE_N" "$CLOSE_N"
run_ibg "$case_dir/flow.json"
begin "notifications on iOS: down from the top opens, up from the bottom closes, a closed one gets no swipe"
status_is 0; has out.txt "openNotifications: Notification Center is open"; has out.txt "closeNotifications: Notification Center is closed"
has out.txt "closeNotifications: Notification Center is closed already"; count_is idb/log "ui swipe" 2; has idb/log "201 0 201 699"; has idb/log "201 865 201 174"
verdict

icenter_case ios-center-not-closed
touch "$case_dir/idb/center" "$case_dir/idb/center-stuck"
flow_file "$case_dir/flow.json" "$CLOSE_N"
run_ibg "$case_dir/flow.json"
begin "notifications on iOS: a swipe that closed nothing fails the step"
status_is 1; has out.txt "closeNotifications: Notification Center did not close - in front: Notification Center"
verdict

icenter_case ios-center-stuck
touch "$case_dir/idb/center-stuck"
flow_file "$case_dir/flow.json" "$OPEN_N"
run_ibg "$case_dir/flow.json"
begin "notifications on iOS: a swipe that opened nothing fails the step"
status_is 1; has out.txt "openNotifications: Notification Center did not open - in front: Example App"
verdict

ibg_case ios-bg-and-back
flow_file "$case_dir/flow.json" '{ "do": "background" }' '{ "do": "foreground" }'
run_ibg "$case_dir/flow.json"
begin "background and foreground on iOS: the Home button, simctl launch of the running app, the same process"
status_is 0; has idb/log "ui button HOME --udid FAKE-UDID"; has xcrun/log "simctl launch FAKE-UDID com.example"
has out.txt "background: com.example behind the home screen for 0 s"
has out.txt "foreground: com.example back in front, the same process (4242)"
verdict

ibg_case ios-fg-second-launch
printf '1' > "$case_dir/xcrun/launch-misses"
flow_file "$case_dir/flow.json" '{ "do": "background" }' '{ "do": "foreground" }'
run_ibg "$case_dir/flow.json"
begin "foreground on iOS: a launch that left the home screen in front is sent once more"
status_is 0; [ "$(grep -c '^simctl launch ' "$case_dir/xcrun/log")" = 2 ] || no "simctl launch ran $(grep -c '^simctl launch ' "$case_dir/xcrun/log") times, wanted 2"
has out.txt "foreground: com.example back in front"
verdict

ibg_case ios-fg-two-misses
printf '2' > "$case_dir/xcrun/launch-misses"
flow_file "$case_dir/flow.json" '{ "do": "background" }' '{ "do": "foreground" }'
run_ibg "$case_dir/flow.json"
begin "foreground on iOS: two launches that left the home screen fail the step, no third"
status_is 1; has out.txt "foreground: com.example is not in front after two launches - in front: the home screen"
[ "$(grep -c '^simctl launch ' "$case_dir/xcrun/log")" = 2 ] || no "simctl launch ran $(grep -c '^simctl launch ' "$case_dir/xcrun/log") times, wanted 2"
verdict

ibg_case ios-fg-new-process
touch "$case_dir/xcrun/launch-restarts"
flow_file "$case_dir/flow.json" '{ "do": "background" }' '{ "do": "foreground" }'
run_ibg "$case_dir/flow.json"
begin "foreground on iOS: a new process is not a return"
status_is 1; has out.txt "came back as a new process (pid 4242, now 4243)"
verdict

ibg_case ios-relaunch
flow_file "$case_dir/flow.json" '{ "do": "relaunch" }'
run_ibg "$case_dir/flow.json"
begin "relaunch on iOS: simctl launch with --terminate-running-process"
status_is 0; has xcrun/log "simctl launch --terminate-running-process FAKE-UDID com.example"
has out.txt "relaunch: com.example started again as a new process (4242 -> 4243), its data kept"; grep -q '^4243' "$case_dir/xcrun/launchctl" || no "the app was not started as a new process"
verdict

ibg_case ios-relaunch-not-stopped
touch "$case_dir/xcrun/terminate-ignored"
flow_file "$case_dir/flow.json" '{ "do": "relaunch" }'
run_ibg "$case_dir/flow.json"
begin "relaunch on iOS: a launch that kept the running process is a failure"
status_is 1; has out.txt "relaunch: com.example is the same process as before (4242) - it was not stopped"
verdict

ibg_case ios-bg-no-name
rm -f "$case_dir/xcrun/container"
flow_file "$case_dir/flow.json" '{ "do": "background" }'
run_ibg "$case_dir/flow.json"
begin "background on iOS: an app whose name cannot be read is refused before Home"
status_is 1; has out.txt "background: could not read the name of 'com.example' from its Info.plist on the simulator"; lacks idb/log "button HOME"
verdict

ibg_case ios-bg-home-ignored
touch "$case_dir/idb/home-ignored"
flow_file "$case_dir/flow.json" '{ "do": "background" }'
run_ibg "$case_dir/flow.json"
begin "background on iOS: a Home button that did not land fails the step"
status_is 1; has out.txt "background: com.example is still in front 5 s after Home"
verdict
# ── the steps a failed flow did not reach (#137) ────────────────────────────
# steps_are - res/flow.xml holds exactly the testcases on stdin, in that order,
# one a line: <passed|failure|error|skipped> <name>[ | <skipped message>]. The
# counts of the suite have to agree with them.
steps_are(){ local d
  d="$(python3 - "$case_dir/res/flow.xml" 3<&0 <<'PY'
import os, sys, xml.etree.ElementTree as ET
want = os.fdopen(3, encoding="utf-8").read().rstrip("\n").split("\n")
suite = ET.parse(sys.argv[1]).getroot().find("testsuite")
got, n = [], {"passed": 0, "failure": 0, "error": 0, "skipped": 0}
for c in suite.findall("testcase"):
    kind = c[0].tag if len(c) else "passed"
    n[kind] += 1
    got.append(kind + " " + c.get("name") + (" | " + c[0].get("message") if kind == "skipped" else ""))
if got != want: print("the testcases are:\n       " + "\n       ".join(got))
said = [int(suite.get(k)) for k in ("tests", "failures", "errors", "skipped")]
real = [len(got), n["failure"], n["error"], n["skipped"]]
if said != real: print("the suite counts %s, the testcases are %s" % (said, real))
PY
)" || d="${d:-res/flow.xml was not read}"
  [ -z "$d" ] || no "$d"; }

FIVE='{ "do": "wait", "value": "0" }|{ "do": "waitForId", "value": "missing", "timeout": 1 }|{ "do": "tapId", "value": "save" }|{ "do": "wait", "value": "0", "title": "let it settle" }|{ "do": "assertText", "value": "Saved" }'
five_flow(){ local a b c d e; IFS='|' read -r a b c d e <<< "$FIVE"; flow_file "$case_dir/flow.json" "$a" "$b" "$c" "$d" "$e"; }
five_are(){ steps_are <<'EOF'
passed 01 wait 0
failure 02 waitForId missing
skipped 03 tapId save | not run: step 2 failed
skipped 04 let it settle: 0 | not run: step 2 failed
skipped 05 assertText Saved | not run: step 2 failed
EOF
}
dev_case not-run-five
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
five_flow; run_flow "$case_dir/flow.json"
begin "not run: five steps, the second fails - the three after it are in the report as not run"
status_is 1; fake_used; red_is failure StepFailed 1 0; five_are
has res/flow.xml '<property name="outcome" value="failed"/>'; lacks res/flow.xml 'name="reason"'
verdict

ios_case not-run-five-ios
tree "$case_dir/idb/desc-1.json" "$(itext name 100 '"Ada"')"
five_flow; run_ios "$case_dir/flow.json"
begin "not run on iOS: the same five testcases"
status_is 1; red_is failure StepFailed 1 0; five_are
verdict

# The names are the ones the steps would have had if they ran: the block, the
# title, the length of a typed value and never the value, the ids of a list, the
# state of a permission, a caption of two lines on one. A step switched off
# before the failure keeps its condition; one whose condition was never asked
# has none, though it would not have held.
dev_case not-run-names
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/block.json" '{ "do": "wait", "value": "0", "when": { "platform": "ios" } }' \
  '{ "do": "waitForId", "value": "missing", "timeout": 1 }' '{ "do": "type", "value": "${NR_SECRET}", "title": "enter the code" }'
flow_file "$case_dir/tail.json" '{ "do": "waitForId", "value": ["first", "second"] }' \
  '{ "do": "tapText", "value": "OK", "when": { "visible": "OK" } }'
flow_file "$case_dir/flow.json" '{ "do": "include", "value": "block.json" }' \
  '{ "do": "include", "value": "tail.json", "when": { "platform": "ios" } }' \
  '{ "do": "setPermission", "value": "camera", "state": "denied" }' '{ "do": "assertText", "value": "two\nlines" }'
run_flow "$case_dir/flow.json" NR_SECRET=synthetic-code
begin "not run: a failure inside a block - the rest of the block and of the flow, named as steps that ran are"
status_is 1; fake_used; lacks res/flow.xml "synthetic-code"
steps_are <<'EOF'
skipped 01 [block.json] wait 0 | condition not met: platform 'ios' (this run: android)
failure 02 [block.json] waitForId missing
skipped 03 [block.json] enter the code: 14 chars | not run: step 2 failed
skipped 04 [tail.json] waitForId 'first' or 'second' | not run: step 2 failed
skipped 05 [tail.json] tapText OK | not run: step 2 failed
skipped 06 setPermission camera denied | not run: step 2 failed
skipped 07 assertText two lines | not run: step 2 failed
EOF
verdict

# No step failed here: the condition did, before its step was counted.
dev_case not-run-when-unreadable
printf 'not a dump' > "$case_dir/adb/dump-1.xml"
flow_file "$case_dir/block.json" '{ "do": "tapId", "value": "a" }' '{ "do": "tapId", "value": "b" }'
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "0" }' \
  '{ "do": "include", "value": "block.json", "when": { "visibleId": "title" } }' '{ "do": "wait", "value": "0" }'
run_flow "$case_dir/flow.json"
begin "not run: a condition that cannot be read - its steps and the ones after it, and no step is called failed"
status_is 1; fake_used; red_is error FlowError 0 1
steps_are <<'EOF'
passed 01 wait 0
error 00 flow
skipped 02 [block.json] tapId a | not run: the flow stopped before step 2
skipped 03 [block.json] tapId b | not run: the flow stopped before step 2
skipped 04 wait 0 | not run: the flow stopped before step 2
EOF
verdict

dev_case not-run-signal
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "title", "timeout": 1 }' '{ "do": "wait", "value": "30" }' '{ "do": "tapId", "value": "title" }'
cut_flow TERM "$case_dir/flow.json"
begin "not run: a flow stopped by a signal lists the steps after the one it was stopped in"
status_is 143; has res/flow.xml "stopped by SIGTERM before the flow finished"
steps_are <<'EOF'
passed 01 waitForId title
failure 02 wait 30
skipped 03 tapId title | not run: step 2 failed
EOF
verdict

dev_case not-run-scroll
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target", "timeout": 1 }' '{ "do": "tapText", "value": "Target" }'
run_flow "$case_dir/flow.json"
begin "not run: a red scroll step lists the steps after it"
status_is 1; fake_used
steps_are <<'EOF'
failure 01 scrollToText Target
skipped 02 tapText Target | not run: step 1 failed
EOF
verdict

# The builder refused the file, so there are no steps to list - and a descriptor
# 3 the caller had open is not taken for them.
dev_case not-run-refused
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "0" }' '{ "do": "assertText", "value": "${NR_NOT_SET}" }'
printf 'wait\037%017d\0' 0 | tr 0 '\037' > "$case_dir/other"
run_flow "$case_dir/flow.json" 3< "$case_dir/other"
begin "not run: a flow file that does not build has only its 00 flow"
status_is 1; has res/flow.xml "NR_NOT_SET is not set"
steps_are <<'EOF'
failure 00 flow
EOF
verdict

dev_case not-run-green
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Today" }' '{ "do": "wait", "value": "0", "when": { "platform": "ios" } }' '{ "do": "wait", "value": "0" }'
run_flow "$case_dir/flow.json"
begin "not run: a green flow lists its steps as before"
status_is 0; fake_used; lacks res/flow.xml "not run"
steps_are <<'EOF'
passed 01 assertText Today
skipped 02 wait 0 | condition not met: platform 'ios' (this run: android)
passed 03 wait 0
EOF
verdict

# ── preparation, teardown and the fixture step (#55) ────────────────────────
# fx_case <name> - an Android case with a fixture service of its own
# (tests/fake-sdk/fixture-server) and a config whose variant "app" names it, the
# secret in $FX_TOKEN. The device's zone is Europe/Lisbon.
fx_case(){ local i=0; dev_case "$1"; mkdir -p "$case_dir/fx"
  "$ROOT/tests/fake-sdk/fixture-server" "$case_dir/fx" & fx_pid=$!
  while [ ! -s "$case_dir/fx/port" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  printf '{"variants":{"app":{"platform":"android","package":"com.example","fixtures":{"url":"http://127.0.0.1:%s/","secret":"FX_TOKEN"}}}}\n' \
    "$(cat "$case_dir/fx/port")" > "$case_dir/cfg.json"
  printf 'Europe/Lisbon' > "$case_dir/adb/timezone"; }
fx_end(){ touch "$case_dir/fx/stop"; wait "$fx_pid" 2>/dev/null || true; }
run_fx(){ local f="$1"; shift; run_flow "$f" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json" "$@"; }
# answer <fixture> <status> [body]
answer(){ printf '%s\n%s' "$2" "${3:-}" > "$case_dir/fx/answer-$1"; }
asked(){ grep -c "\"path\": \"/$1\"" "$case_dir/fx/requests" 2>/dev/null || true; }
NEWMAIL="new.user@example.invalid"
# A flow that prepares an account, checks its address is on the screen, and
# deletes it afterwards.
fx_flow(){ cat > "$case_dir/flow.json" <<JSON
{ "name": "flow",
  "prepare": [ { "fixture": "fresh-account", "with": { "plan": "basic" }, "bind": { "TEST_EMAIL": "account.email" } } ],
  "teardown": [ { "fixture": "delete-account", "with": { "email": "\${TEST_EMAIL}" } } ],
  "steps": [ { "do": "assertText", "value": "\${TEST_EMAIL}" } ] }
JSON
  screen "$case_dir/adb/dump-1.xml" "$(node TextView email "$NEWMAIL")"; }

fx_case fx-bind
fx_flow; answer fresh-account 200 "{\"account\": {\"email\": \"$NEWMAIL\"}}"; answer delete-account 200 '{}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token TEST_EMAIL=old.user@example.invalid
fx_end
begin "prepare: the bound value wins over the exported one and reaches the steps; the teardown gets it"
status_is 0; has out.txt "prepare 1: fixture 'fresh-account' - bound TEST_EMAIL"; has out.txt "assert (exact): '$NEWMAIL' on screen"
has fx/requests '"path": "/fresh-account", "auth": "Bearer synthetic-token", "tz": "Europe/Lisbon", "body": {"plan": "basic"}'
has fx/requests "\"path\": \"/delete-account\", \"auth\": \"Bearer synthetic-token\", \"tz\": \"Europe/Lisbon\", \"body\": {\"email\": \"$NEWMAIL\"}"
has out.txt "teardown 1: fixture 'delete-account'"; lacks out.txt "synthetic-token"
has res/flow.xml '<property name="outcome" value="passed"/>'
verdict

fx_case fx-500
fx_flow; answer fresh-account 500 '{"detail": "server error"}'; answer delete-account 200 '{}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "prepare: a fixture that answered 500 blocks the flow - no step runs, not a failure, and no stand-in reaches the teardown"
status_is 0; has out.txt "flow blocked: prepare 1: fixture 'fresh-account' answered 500 - none of its steps ran"
has out.txt "step 1 'assertText' skipped: blocked: prepare 1"; lacks adb/log "uiautomator dump"; lacks out.txt "server error"
has res/flow.xml "<skipped message=\"blocked: prepare 1: fixture 'fresh-account' answered 500\"/>"
has res/flow.xml '<property name="outcome" value="skipped"/>'; has res/flow.xml "<property name=\"reason\" value=\"blocked: prepare 1"
has out.txt "teardown: teardown 1: fixture 'delete-account' not called - \$TEST_EMAIL was never set"
[ "$(asked delete-account)" = 0 ] || no "the teardown was called with a value nobody bound"
has res/flow.xml "<system-err>teardown: teardown 1: fixture 'delete-account' not called"
verdict

fx_case fx-missing-field
fx_flow; answer fresh-account 200 '{"account": {}}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "prepare: an answer without the bound field blocks the flow, by the field's name"
status_is 0; has out.txt "flow blocked: prepare 1: fixture 'fresh-account' answered without 'account.email' - TEST_EMAIL stays unset"
verdict

fx_case fx-no-secret
fx_flow
run_fx "$case_dir/flow.json"
fx_end
begin "prepare: the secret the config names is not set - blocked, nothing sent"
status_is 0; has out.txt "fixture 'fresh-account' not called - \$FX_TOKEN, the access secret the config names, is not set"
file_absent fx/requests
verdict

fx_case fx-redirect
fx_flow; answer fresh-account 302 ''
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "prepare: a redirect is not followed - the secret stays with the address the config named"
status_is 0; has out.txt "fixture 'fresh-account' answered 302 (a redirect - fixtures are not followed elsewhere)"
[ "$(wc -l < "$case_dir/fx/requests")" -eq 1 ] || no "more than one request reached the service"
verdict

fx_case fx-unreachable
fx_flow; fx_end
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
begin "prepare: a service that does not answer blocks the flow"
status_is 0; has out.txt "flow blocked: prepare 1: fixture 'fresh-account' could not be reached"
verdict

fx_case fx-teardown-after-red
fx_flow; answer fresh-account 200 '{"account": {"email": "someone.else@example.invalid"}}'; answer delete-account 200 '{}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: runs after a step failed, with the value the preparation bound"
status_is 1; has fx/requests '"path": "/delete-account", "auth": "Bearer synthetic-token", "tz": "Europe/Lisbon", "body": {"email": "someone.else@example.invalid"}'
has res/flow.xml '<property name="outcome" value="failed"/>'
verdict

fx_case fx-teardown-fails
fx_flow; answer fresh-account 200 "{\"account\": {\"email\": \"$NEWMAIL\"}}"; answer delete-account 500 ''
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: one that failed is said and kept in the report, and the flow still passed"
status_is 0; has out.txt "teardown: teardown 1: fixture 'delete-account' answered 500"
has res/flow.xml "<system-err>teardown: teardown 1: fixture 'delete-account' answered 500</system-err>"
has res/flow.xml '<property name="outcome" value="passed"/>'
verdict

# A flow refused before its first step (#260): the teardown writes to the server,
# and there is nothing of this flow to put back.
fx_tears(){ printf '{ "name": "flow", %s"teardown": [ { "fixture": "delete-account" } ], "steps": [ %s ] }\n' "$1" "$2" > "$case_dir/flow.json"
  screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"; answer delete-account 200 '{}'; }
fx_case fx-refused-typo
fx_tears '' '{ "do": "asertText", "value": "Today" }'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: a typo in the first step of a flow without a preparation - nothing is asked of the server"
status_is 1; has out.txt "unknown step 'asertText'"; has out.txt "teardown skipped: the flow did not start"
file_absent fx/requests; has res/flow.xml '<property name="outcome" value="failed"/>'; lacks res/flow.xml "teardown"
verdict

# Reading a condition changes nothing on the device: it is not a step that ran.
fx_case fx-refused-typo-when
fx_tears '' '{ "do": "asertText", "value": "Today", "when": { "visible": "Today" } }'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: a typo in the first step under a condition that holds - nothing is asked of the server"
status_is 1; has out.txt "unknown step 'asertText'"; has out.txt "teardown skipped: the flow did not start"; file_absent fx/requests
verdict

fx_case fx-refused-build
fx_tears '' '{ "do": "assertText", "value": "${FX_NOT_SET}" }'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: a flow the builder refused - nothing is asked of the server"
status_is 1; has out.txt "FX_NOT_SET"; has out.txt "teardown skipped: the flow did not start"; file_absent fx/requests
verdict

fx_case fx-refused-before-prepare
fx_tears '"prepare": [ { "fixture": "fresh-account" } ], ' '{ "do": "asertText", "value": "Today" }'
answer fresh-account 200 '{}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: a typo that stops the flow before its preparation - neither of the two is called"
status_is 1; has out.txt "unknown step 'asertText'"; has out.txt "teardown skipped: the flow did not start"; file_absent fx/requests
verdict

# The stand-in passes the check; the value the fixture bound holds the character
# the records are separated with, and the builder refuses the flow after it.
fx_case fx-refused-after-prepare
fx_tears '"prepare": [ { "fixture": "fresh-account", "bind": { "FX_WORD": "word" } } ], ' '{ "do": "assertText", "value": "${FX_WORD}" }'
answer fresh-account 200 '{"word": "a\u001fb"}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: a flow refused after its preparation - the teardown runs, it cleans up after it"
status_is 1; has out.txt "separates fields"; has out.txt "teardown 1: fixture 'delete-account'"; lacks out.txt "teardown skipped"
[ "$(asked delete-account)" = 1 ] || no "delete-account asked $(asked delete-account) times, wanted 1"
verdict

fx_case fx-typo-second
fx_tears '' '{ "do": "assertText", "value": "Today" }, { "do": "asertText", "value": "Today" }'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: a typo in the second step - the first one ran, so the teardown runs"
status_is 1; has out.txt "unknown step 'asertText'"; [ "$(asked delete-account)" = 1 ] || no "delete-account asked $(asked delete-account) times, wanted 1"
verdict

fx_case fx-first-step-red
fx_tears '' '{ "do": "assertText", "value": "Tomorrow" }'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: a first step that ran and failed - the teardown runs"
status_is 1; [ "$(asked delete-account)" = 1 ] || no "delete-account asked $(asked delete-account) times, wanted 1"; lacks out.txt "teardown skipped"
verdict

# The list of steps and the teardown are both read on the way out (#137).
fx_case fx-teardown-not-run
fx_tears '' '{ "do": "wait", "value": "0" }, { "do": "waitForId", "value": "missing", "timeout": 1 }, { "do": "tapId", "value": "title" }, { "do": "wait", "value": "0" }'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: after a red step the steps it did not reach are listed, and the teardown is called once"
status_is 1; [ "$(asked delete-account)" = 1 ] || no "the teardown was not called once"
steps_are <<'EOF'
passed 01 wait 0
failure 02 waitForId missing
skipped 03 tapId title | not run: step 2 failed
skipped 04 wait 0 | not run: step 2 failed
EOF
verdict

fx_case fx-all-skipped
fx_tears '' '{ "do": "assertText", "value": "Tomorrow", "when": { "visible": "Tomorrow" } }'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "teardown: a flow whose only step was skipped by its condition passed - the teardown runs"
status_is 0; [ "$(asked delete-account)" = 1 ] || no "delete-account asked $(asked delete-account) times, wanted 1"
verdict

fx_case fx-step
screen "$case_dir/adb/dump-1.xml" "$(node TextView weight 70)"
flow_file "$case_dir/flow.json" '{ "do": "fixture", "value": "change-weight", "with": { "kg": 70, "note": "${FX_NOTE}" } }' '{ "do": "assertText", "value": "70" }'
answer change-weight 200 '{}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token FX_NOTE=from-the-flow
fx_end
begin "fixture step: called in the middle of the flow with its body, variables filled"
status_is 0; has fx/requests '"path": "/change-weight", "auth": "Bearer synthetic-token", "tz": "Europe/Lisbon", "body": {"kg": 70, "note": "from-the-flow"}'
has out.txt "fixture 'change-weight' called"
verdict

fx_case fx-step-blocked
screen "$case_dir/adb/dump-1.xml" "$(node TextView weight 70)"
flow_file "$case_dir/flow.json" '{ "do": "fixture", "value": "change-weight" }' '{ "do": "assertText", "value": "70" }'
answer change-weight 503 ''
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "fixture step: a fixture that failed blocks the rest of the flow, out loud and in the report"
status_is 0; has out.txt "step 1 'fixture' skipped: blocked: step: fixture 'change-weight' answered 503 - the rest of the flow is skipped with it"
has out.txt "step 2 'assertText' skipped: blocked:"; lacks adb/log "uiautomator dump"
has res/flow.xml '<property name="outcome" value="skipped"/>'
verdict

fx_case fx-typo-first
cat > "$case_dir/flow.json" <<'JSON'
{ "name": "flow", "prepare": [ { "fixture": "fresh-account", "bind": { "TEST_EMAIL": "email" } } ],
  "steps": [ { "do": "asertText", "value": "${TEST_EMAIL}" } ] }
JSON
answer fresh-account 200 '{"email": "x@example.invalid"}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "prepare: a typo in a step stops the flow before anything is made on the server"
status_is 1; has out.txt "unknown step 'asertText'"; file_absent fx/requests
verdict

fx_case fx-401
fx_flow; answer fresh-account 401 ''
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "prepare: 401 says which variable holds the secret"
status_is 0; has out.txt "fixture 'fresh-account' answered 401 - check the secret in \$FX_TOKEN"
verdict

dev_case fx-http-far
printf '{"variants":{"app":{"platform":"android","package":"com.example","fixtures":{"url":"http://fixtures.example.invalid/"}}}}\n' > "$case_dir/cfg.json"
flow_file "$case_dir/flow.json" '{ "do": "fixture", "value": "change-weight" }'
run_fx "$case_dir/flow.json"
begin "fixtures: plain http to another machine is refused as a mistake in the config"
status_is 1; has out.txt "the fixtures address is 'http://fixtures.example.invalid/' - it has to be https (http only to localhost)"
verdict

dev_case fx-no-address
printf '{"variants":{"app":{"platform":"android","package":"com.example"}}}\n' > "$case_dir/cfg.json"
flow_file "$case_dir/flow.json" '{ "do": "fixture", "value": "change-weight" }'
run_fx "$case_dir/flow.json"
begin "fixtures: a config with no address is a red, not a blocked flow"
status_is 1; has out.txt "nothing says where the fixtures are - put \"fixtures\": {\"url\": \"https://...\"} on variant 'app'"
verdict

new_case fx-check
cat > "$case_dir/ok.json" <<'JSON'
{ "name": "ok",
  "prepare": [ { "fixture": "fresh-account", "bind": { "YUKTI_FX_EMAIL": "email" } },
               { "fixture": "activate", "with": { "email": "${YUKTI_FX_EMAIL}" } } ],
  "teardown": [ { "fixture": "delete-account", "with": { "email": "${YUKTI_FX_EMAIL}" } } ],
  "steps": [ { "do": "type", "value": "${YUKTI_FX_EMAIL}" }, { "do": "fixture", "value": "change-weight", "with": { "kg": 70 } } ] }
JSON
expect "prepare: --check builds the steps with a stand-in for what a fixture binds" 0 " - 2 steps" \
  env -u YUKTI_FX_EMAIL "$YUKTI" flow --check "$case_dir/ok.json"
printf '{ "name": "b", "prepare": [ { "fixture": "x" } ], "steps": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/block.json"
flow_file "$case_dir/inc.json" '{ "do": "include", "value": "block.json" }'
expect "prepare: a block that carries it is refused" 1 "block 'block.json' carries \"prepare\" - only the flow file itself does" check "$case_dir/inc.json"
printf '{ "name": "t", "teardown": [ { "fixture": "x", "bind": { "A": "a" } } ], "steps": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/tbind.json"
expect "teardown: bind is refused - nothing runs after it" 1 "teardown 1: 'bind' is not a key a teardown call takes" check "$case_dir/tbind.json"
printf '{ "name": "n", "prepare": [ { "fixture": "../admin" } ], "steps": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/name.json"
expect "prepare: a fixture name that is a path is refused" 1 "prepare 1: \"fixture\" is the name of a fixture" check "$case_dir/name.json"
printf '{ "name": "u", "prepare": [ { "fixture": "x", "with": { "a": "${YUKTI_FX_UNSET}" } } ], "steps": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/unset.json"
expect "prepare: a variable nobody sets or binds is refused" 1 "prepare 1: \$YUKTI_FX_UNSET is not set in the environment, and no call before this one binds it" \
  env -u YUKTI_FX_UNSET "$YUKTI" flow --check "$case_dir/unset.json"
flow_file "$case_dir/sbind.json" '{ "do": "fixture", "value": "x", "bind": { "A": "a" } }'
expect "fixture step: bind is refused - the steps after it are built before it runs" 1 "a fixture step binds nothing" check "$case_dir/sbind.json"
flow_file "$case_dir/sname.json" '{ "do": "fixture", "value": "a/b" }'
expect "fixture step: a name with a slash is refused" 1 "step 1 'fixture': \"value\" is the name of a fixture" check "$case_dir/sname.json"
flow_file "$case_dir/with.json" '{ "do": "tapText", "value": "x", "with": { "a": "b" } }'
expect "with: still refused on a step that is not include or fixture" 1 "only include and fixture take it" check "$case_dir/with.json"

# ── a flow file's top-level keys (#248) ──────────────────────────────────────
# check_out <flow> [VAR=value...] - flow --check, the output in
# $case_dir/out.txt and the status in $run_status, as run_flow keeps them: a
# case about silence asserts what was NOT printed. No config unless the case
# names one - a yukti.config.json where the tests run from is not the case's -
# and no value for the variables the cases leave unset.
check_out(){ local f="$1"; shift
  env -u YUKTI_FX_EMAIL -u YUKTI_TEST_NOT_SET YUKTI_CONFIG="$case_dir/none.json" "$@" \
    "$YUKTI" flow --check "$f" > "$case_dir/out" 2>&1
  run_status=$?
  sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"; }
# top_flow <file> <key> - a flow file with one wait step and this key beside it.
top_flow(){ printf '{ "name": "f", "%s": [ { "fixture": "fresh-account" } ], "steps": [ { "do": "wait", "value": "1" } ] }\n' "$2" > "$1"; }

new_case top-prepar
top_flow "$case_dir/flow.json" prepar
check_out "$case_dir/flow.json"
begin "top-level keys: \"prepar\" in a flow is refused by --check, with the key it looks like"
status_is 1; has out.txt 'flow file: "prepar" is not a key the engine reads - did you mean "prepare"?'
verdict

new_case top-teardwon
top_flow "$case_dir/flow.json" teardwon
check_out "$case_dir/flow.json"
begin "top-level keys: \"teardwon\" in a flow is refused by --check, with the key it looks like"
status_is 1; has out.txt 'flow file: "teardwon" is not a key the engine reads - did you mean "teardown"?'
verdict

# Two edits off "prepare" or "teardown" is still a typo; three is not, and two
# off "steps" is a word of its own.
new_case top-two-off
top_flow "$case_dir/prpar.json" prpar
check_out "$case_dir/prpar.json"
begin "top-level keys: \"prpar\", two letters off \"prepare\", is refused"
status_is 1; has out.txt '"prpar" is not a key the engine reads - did you mean "prepare"?'
verdict
top_flow "$case_dir/terdwon.json" terdwon
check_out "$case_dir/terdwon.json"
begin "top-level keys: \"terdwon\", two edits off \"teardown\", is refused"
status_is 1; has out.txt '"terdwon" is not a key the engine reads - did you mean "teardown"?'
verdict
top_flow "$case_dir/prep.json" prep
check_out "$case_dir/prep.json"
begin "top-level keys: \"prep\", three letters off \"prepare\", is a suite's own key - the flow checks out"
status_is 0; has out.txt " - 1 steps"; lacks out.txt "did you mean"; lacks out.txt "is not a key"
verdict
top_flow "$case_dir/sets.json" sets
check_out "$case_dir/sets.json"
begin "top-level keys: \"sets\", two edits off \"steps\", is a suite's own key - the flow checks out"
status_is 0; has out.txt " - 1 steps"; lacks out.txt "did you mean"; lacks out.txt "is not a key"
verdict
top_flow "$case_dir/markdown.json" markdown
check_out "$case_dir/markdown.json"
begin "top-level keys: \"markdown\", three edits off \"teardown\", is a suite's own key - the flow checks out"
status_is 0; has out.txt " - 1 steps"; lacks out.txt "did you mean"; lacks out.txt "is not a key"
verdict

# The symptom the issue started from: the refusal named a step and a variable
# that "prepare" would have bound, not the key.
new_case top-prepar-bind
cat > "$case_dir/flow.json" <<'JSON'
{ "name": "f",
  "prepar": [ { "fixture": "fresh-account", "bind": { "YUKTI_FX_EMAIL": "email" } } ],
  "steps": [ { "do": "type", "value": "${YUKTI_FX_EMAIL}" } ] }
JSON
check_out "$case_dir/flow.json"
begin "top-level keys: \"prepar\" that binds a variable is refused as a typo, not as a variable nobody set"
status_is 1; has out.txt 'did you mean "prepare"?'; lacks out.txt "is not set in the environment"
verdict

new_case top-block
top_flow "$case_dir/b-prepar.json" prepar
top_flow "$case_dir/b-teardwon.json" teardwon
flow_file "$case_dir/prepar.json" '{ "do": "include", "value": "b-prepar.json" }'
flow_file "$case_dir/teardwon.json" '{ "do": "include", "value": "b-teardwon.json" }'
check_out "$case_dir/prepar.json"
begin "top-level keys: \"prepar\" in a block is refused, with the include that pulls the block in"
status_is 1; has out.txt "step 1 'include': block 'b-prepar.json': \"prepar\" is not a key the engine reads - did you mean \"prepare\"?"
verdict
check_out "$case_dir/teardwon.json"
begin "top-level keys: \"teardwon\" in a block is refused, with the include that pulls the block in"
status_is 1; has out.txt "step 1 'include': block 'b-teardwon.json': \"teardwon\" is not a key the engine reads - did you mean \"teardown\"?"
verdict

# JSON tells the case apart, and the engine reads only the lower case: both
# were skipped without a word.
new_case top-case
top_flow "$case_dir/up.json" PREPARE
top_flow "$case_dir/camel.json" tearDown
check_out "$case_dir/up.json"
begin "top-level keys: \"PREPARE\" is refused - the case is not counted"
status_is 1; has out.txt '"PREPARE" is not a key the engine reads - did you mean "prepare"?'
verdict
check_out "$case_dir/camel.json"
begin "top-level keys: \"tearDown\" is refused - the case is not counted"
status_is 1; has out.txt '"tearDown" is not a key the engine reads - did you mean "teardown"?'
verdict
for k in Steps STEPS; do
  printf '{ "name": "f", "%s": [ { "do": "wait", "value": "1" } ] }\n' "$k" > "$case_dir/$k.json"
  check_out "$case_dir/$k.json"
  begin "top-level keys: \"$k\" is refused - the case is not counted"
  status_is 1; has out.txt "\"$k\" is not a key the engine reads - did you mean \"steps\"?"
  verdict
done

new_case top-stpes
printf '{ "name": "f", "stpes": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/flow.json"
check_out "$case_dir/flow.json"
begin "top-level keys: \"stpes\" gets the key it looks like, not \"has no steps list\""
status_is 1; has out.txt 'flow file: "stpes" is not a key the engine reads - did you mean "steps"?'
lacks out.txt 'has no "steps" list'
verdict

# The same refusal stops a run, on both platforms, before the preparation is
# called and before the screen is read: a typo in "teardown" beside a real
# "prepare" made the account and never deleted it. The step reads the screen,
# so a run that went on past the refusal would show it.
fx_case top-run-android
cat > "$case_dir/flow.json" <<'JSON'
{ "name": "f",
  "prepare": [ { "fixture": "fresh-account", "bind": { "TEST_EMAIL": "email" } } ],
  "teardwon": [ { "fixture": "delete-account", "with": { "email": "${TEST_EMAIL}" } } ],
  "steps": [ { "do": "assertText", "value": "Welcome" } ] }
JSON
answer fresh-account 200 '{"email": "x@example.invalid"}'; answer delete-account 200 '{}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "top-level keys: a run on Android refuses \"teardwon\" before the preparation is called and the screen is read"
status_is 1; has out.txt 'did you mean "teardown"?'; file_absent fx/requests; lacks adb/log "uiautomator dump"
verdict

ios_case top-run-ios
printf '{ "name": "f", "prepar": [ { "fixture": "fresh-account" } ], "steps": [ { "do": "assertText", "value": "Welcome" } ] }\n' > "$case_dir/flow.json"
run_ios "$case_dir/flow.json"
begin "top-level keys: a run on iOS refuses \"prepar\" before the screen is read"
status_is 1; has out.txt 'flow file: "prepar" is not a key the engine reads - did you mean "prepare"?'; ireads_are 0
verdict

# With no list of the suite's own keys, any other key is what it was: data the
# engine does not read, whatever it holds.
new_case top-suite-keys
cat > "$case_dir/flow.json" <<'JSON'
{ "name": "f", "note": "made by ${YUKTI_TEST_NOT_SET}", "tags": [ "a", "b" ], "owner": null,
  "skip_on": { "since": "${YUKTI_TEST_NOT_SET}" },
  "prepare": [ { "fixture": "fresh-account", "bind": { "YUKTI_FX_EMAIL": "email" } } ],
  "teardown": [ { "fixture": "delete-account", "with": { "email": "${YUKTI_FX_EMAIL}" } } ],
  "steps": [ { "do": "type", "value": "${YUKTI_FX_EMAIL}" }, { "do": "wait", "value": "1" } ] }
JSON
check_out "$case_dir/flow.json"
begin "top-level keys: with no list, a suite's own keys stay silent beside the engine's, and prepare is read"
status_is 0; has out.txt " - 2 steps"; lacks out.txt "is not a key"
verdict
top_flow "$case_dir/setup.json" setup
check_out "$case_dir/setup.json"
begin "top-level keys: with no list, a key far from the engine's (\"setup\") is not refused"
status_is 0; has out.txt " - 1 steps"; lacks out.txt "is not a key"
verdict
printf '{ "name": "f", "time": 1, "game": 2, "steps": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/name.json"
check_out "$case_dir/name.json"
begin "top-level keys: two letters off \"name\" is not a typo the engine points at"
status_is 0; lacks out.txt "did you mean"
verdict

# A config with no "flowKeys" is the case of a suite that never listed its
# keys: silence, in --check and in a run, whatever else the config holds.
new_case top-config-no-list
printf '{ "variants": {} }\n' > "$case_dir/cfg.json"
cat > "$case_dir/flow.json" <<'JSON'
{ "name": "f", "note": "n", "tags": [ "a" ], "owner": "o", "skip_on": { "since": "1" },
  "steps": [ { "do": "wait", "value": "1" } ] }
JSON
check_out "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a config without the list leaves a suite's own keys silent in --check"
status_is 0; has out.txt " - 1 steps"; lacks out.txt "is not a key"
verdict

fx_case top-config-no-list-run
cat > "$case_dir/flow.json" <<'JSON'
{ "name": "f", "tags": [ "a" ], "owner": "o", "skip_on": { "since": "1" },
  "prepare": [ { "fixture": "fresh-account", "bind": { "TEST_EMAIL": "email" } } ],
  "steps": [ { "do": "wait", "value": "1" } ] }
JSON
answer fresh-account 200 '{"email": "x@example.invalid"}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "flowKeys: a config without the list leaves a suite's own keys silent in a run"
status_is 0; ilines_are 0 'is not a key the engine reads'; has out.txt "prepare 1: fixture 'fresh-account'"
verdict

# With the list: the engine's keys and the listed ones are silent, any other is
# a warning with the file and the key - never the value - and the flow builds.
new_case top-list
printf '{ "flowKeys": [ "tags", "owner" ] }\n' > "$case_dir/cfg.json"
cat > "$case_dir/listed.json" <<'JSON'
{ "name": "f", "note": "n", "tags": [ "a" ], "owner": "o",
  "prepare": [ { "fixture": "fresh-account" } ], "teardown": [ { "fixture": "delete-account" } ],
  "steps": [ { "do": "wait", "value": "1" } ] }
JSON
check_out "$case_dir/listed.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a key the suite listed is silent, and so are the engine's"
status_is 0; has out.txt " - 1 steps"; lacks out.txt "is not a key"
verdict
printf '{ "name": "f", "owner": "o", "feat": "secret-looking-text", "steps": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/flow.json"
check_out "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a key not in the list is a warning with the file and the key, and the flow builds"
status_is 0; has out.txt " - 1 steps"
has out.txt "! $case_dir/flow.json: \"feat\" is not a key the engine reads, nor one \"flowKeys\" in $case_dir/cfg.json lists - skipped"
ilines_are 1 'is not a key the engine reads'; lacks out.txt "secret-looking-text"
verdict
printf '{ "name": "b", "feat": 1, "steps": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/block.json"
flow_file "$case_dir/inc.json" '{ "do": "include", "value": "block.json" }'
check_out "$case_dir/inc.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a key not in the list in a block names the block"
status_is 0; has out.txt " - 1 steps"; has out.txt '! block.json: "feat" is not a key the engine reads'
verdict
flow_file "$case_dir/twice.json" '{ "do": "include", "value": "block.json" }' '{ "do": "include", "value": "block.json" }'
check_out "$case_dir/twice.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a block included twice warns once"
status_is 0; has out.txt " - 2 steps"; ilines_are 1 '"feat" is not a key the engine reads'
verdict
printf '{ "name": "f", "feat": 1, "steps": [ { "do": "include", "value": "block.json" } ] }\n' > "$case_dir/both.json"
check_out "$case_dir/both.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: the same key in a flow and in its block warns for each file"
status_is 0; ilines_are 2 '"feat" is not a key the engine reads'
has out.txt '! block.json: "feat"'; has out.txt "! $case_dir/both.json: \"feat\""
verdict
top_flow "$case_dir/prepar.json" prepar
check_out "$case_dir/prepar.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a look-alike of an engine key is refused with the list too, not a warning"
status_is 1; has out.txt '"prepar" is not a key the engine reads - did you mean "prepare"?'; lacks out.txt "skipped"
verdict

new_case top-list-surrogate
printf '{ "flowKeys": [] }\n' > "$case_dir/cfg.json"
cat > "$case_dir/flow.json" <<'JSON'
{ "name": "f", "x\ud800": 1, "steps": [ { "do": "wait", "value": "1" } ] }
JSON
check_out "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a key UTF-8 cannot carry is a warning, written escaped, and the flow builds"
status_is 0; has out.txt " - 1 steps"; has out.txt '"x\ud800" is not a key the engine reads'; lacks out.txt "Traceback"
verdict

new_case top-list-own-lookalike
printf '{ "flowKeys": [ "prepared" ] }\n' > "$case_dir/cfg.json"
top_flow "$case_dir/flow.json" prepared
check_out "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a look-alike the suite listed is its own key - silent"
status_is 0; has out.txt " - 1 steps"; lacks out.txt "did you mean"; lacks out.txt "is not a key"
verdict

new_case top-list-empty
printf '{ "flowKeys": [] }\n' > "$case_dir/cfg.json"
printf '{ "name": "f", "note": "n", "owner": "o", "steps": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/flow.json"
check_out "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: an empty list warns on every key not the engine's; \"note\" is the engine's"
status_is 0; has out.txt '"owner" is not a key the engine reads'; ilines_are 1 'is not a key the engine reads'
verdict

new_case top-list-wrong
for v in '"tags"' '[ 1 ]' '[ "" ]'; do
  printf '{ "flowKeys": %s }\n' "$v" > "$case_dir/cfg.json"
  printf '{ "name": "f", "steps": [ { "do": "wait", "value": "1" } ] }\n' > "$case_dir/flow.json"
  check_out "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
  begin "flowKeys: $v is refused - it is a list of key names"
  status_is 1; has out.txt "\"flowKeys\" in $case_dir/cfg.json is the list of the keys a flow file of this suite may carry"
  verdict
done

# A config that is there and cannot be read is refused, as the other readers
# of the config refuse it, in --check and in a run; JSON that is not an object
# has no list in it.
new_case top-config-broken
printf '{\n' > "$case_dir/cfg.json"
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "1" }'
check_out "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a config that is not JSON is refused by --check"
status_is 1; has out.txt "the config $case_dir/cfg.json cannot be read"
verdict
printf '[ "flowKeys" ]\n' > "$case_dir/list.json"
check_out "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/list.json"
begin "flowKeys: a config that is JSON and not an object has no list"
status_is 0; has out.txt " - 1 steps"
verdict

dev_case top-config-broken-run
printf '{\n' > "$case_dir/cfg.json"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Welcome" }'
run_flow "$case_dir/flow.json" YUKTI_CONFIG="$case_dir/cfg.json"
begin "flowKeys: a config that is not JSON is refused by a run, before the screen is read"
status_is 1; has out.txt "the config $case_dir/cfg.json cannot be read"; lacks adb/log "uiautomator dump"
verdict

# A run with "prepare" checks the whole flow first, quietly: the warning is
# said once, and the engine's keys - "prepare" and "teardown" among them - are
# not in it.
fx_case top-list-run
printf '{"flowKeys":["owner"],"variants":{"app":{"platform":"android","package":"com.example","fixtures":{"url":"http://127.0.0.1:%s/","secret":"FX_TOKEN"}}}}\n' \
  "$(cat "$case_dir/fx/port")" > "$case_dir/cfg.json"
cat > "$case_dir/flow.json" <<'JSON'
{ "name": "f", "owner": "o", "feat": "f",
  "prepare": [ { "fixture": "fresh-account", "bind": { "TEST_EMAIL": "email" } } ],
  "teardown": [ { "fixture": "delete-account", "with": { "email": "${TEST_EMAIL}" } } ],
  "steps": [ { "do": "wait", "value": "1" } ] }
JSON
answer fresh-account 200 '{"email": "x@example.invalid"}'; answer delete-account 200 '{}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token
fx_end
begin "flowKeys: a run with prepare warns once, about the suite's key and nothing else"
status_is 0; ilines_are 1 'is not a key the engine reads'; has out.txt '"feat" is not a key the engine reads'
has out.txt "teardown 1: fixture 'delete-account'"
verdict

# ── a miss by id says why in four more places (#167) ─────────────────────────
# tapId with "at", swipeId, and the element an "in" names: a node there with no
# area or off the screen reads apart from an id that is not in the tree.
dev_case at-miss-zero
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode slider 116 974 564 954)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "slider", "at": { "x": "50%" } }'
run_flow "$case_dir/flow.json"
begin "tapId at: an id on a node with no area says so, with the frame, nothing tapped"
status_is 1; has out.txt "no element with id 'slider' on the screen - it is in the tree at zero size [116,974][564,954] (pixels)"; taps_are ""; reads_are 2
verdict

dev_case at-miss-off
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode slider 0 2500 1080 2600)")"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "slider", "at": { "x": "50%" } }'
run_flow "$case_dir/flow.json"
begin "tapId at: an id on a node outside the screen says so, with the frame, nothing tapped"
status_is 1; has out.txt "no element with id 'slider' on the screen - it is in the tree outside the screen at [0,2500][1080,2600] (pixels)"; taps_are ""
verdict

dev_case swipe-miss-zero
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-9 0 400 1080 400)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-9", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeId: an id on a node with no area says so, nothing swiped"
status_is 1; has out.txt "no element with id 'row-9' on the screen - it is in the tree at zero size [0,400][1080,400] (pixels)"; lacks adb/log "input swipe"; reads_are 2
verdict

dev_case swipe-miss-off
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(bnode row-9 0 2500 1080 2660)")"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-9", "direction": "left" }'
run_flow "$case_dir/flow.json"
begin "swipeId: an id on a node outside the screen says so, nothing swiped"
status_is 1; has out.txt "no element with id 'row-9' on the screen - it is in the tree outside the screen at [0,2500][1080,2660] (pixels)"; lacks adb/log "input swipe"
verdict

IN_BOX0="$(tnode greeting "" 0,100,1080,100)"
IN_BOXOFF="$(tnode greeting "" 0,2500,1080,2700)"

dev_case in-miss-zero-tap
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX0" "$IN_HI"
flow_file "$case_dir/flow.json" '{ "do": "tapText", "value": "Good morning, Ada!", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: tapText names the element with no area as the one \"in\" names, nothing tapped"
status_is 1; has out.txt "no element with id 'greeting' on the screen (named by \"in\") - it is in the tree at zero size [0,100][1080,100] (pixels), which is what a keyboard over it looks like"; taps_are ""; reads_are 2
verdict

dev_case in-miss-off-assert
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOXOFF" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: assertText names the element outside the screen as the one \"in\" names"
status_is 1; has out.txt "assert FAILED: no element with id 'greeting' on the screen (named by \"in\") - it is in the tree outside the screen at [0,2500][1080,2700] (pixels)"
verdict

dev_case in-miss-zero-wait
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX0" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Ada", "match": "contains", "in": "greeting", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "in: waitFor times out naming the element with no area and its frame"
status_is 1; has out.txt "'Ada' not on screen after 1s - no element with id 'greeting' on the screen (named by \"in\") - it is in the tree at zero size [0,100][1080,100] (pixels)"
verdict

dev_case in-miss-zero-full-id
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX0" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "match": "contains", "in": "com.example:id/greeting" }'
run_flow "$case_dir/flow.json"
begin "in: a full resource-id is looked up for the words as it is for the element"
status_is 1; has out.txt "no element with id 'com.example:id/greeting' on the screen (named by \"in\") - it is in the tree at zero size [0,100][1080,100] (pixels)"
verdict

dev_case in-miss-off-wait
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOXOFF" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Ada", "match": "contains", "in": "greeting", "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "in: waitFor times out naming the element outside the screen and its frame"
status_is 1; has out.txt "'Ada' not on screen after 1s - no element with id 'greeting' on the screen (named by \"in\") - it is in the tree outside the screen at [0,2500][1080,2700] (pixels)"
verdict

dev_case in-miss-zero-count
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOX0" "$(bnode chip 40 120 300 180)"
flow_file "$case_dir/flow.json" '{ "do": "assertCountId", "value": "chip", "op": "atLeast", "count": 1, "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: assertCountId names the element with no area as the one \"in\" names"
status_is 1; has out.txt "assertCount FAILED: no element with id 'greeting' on the screen (named by \"in\") - it is in the tree at zero size [0,100][1080,100] (pixels)"
verdict

dev_case in-miss-off-not
screen "$case_dir/adb/dump-1.xml" "$IN_ROOT" "$IN_BOXOFF" "$IN_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_flow "$case_dir/flow.json"
begin "in: assertNotText fails naming the element outside the screen"
status_is 1; has out.txt "assertNot FAILED: no element with id 'greeting' on the screen (named by \"in\") - it is in the tree outside the screen at [0,2500][1080,2700] (pixels)"
verdict

ios_case ios-at-miss-zero
tree "$case_dir/idb/desc-1.json" "$IAPP" \
  '{"type":"Slider","role_description":"slider","AXUniqueId":"slider","AXLabel":"Slider","frame":{"x":20,"y":300,"width":0,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "slider", "at": { "x": "50%" } }'
run_ios "$case_dir/flow.json"
begin "tapId at on iOS: a node with no area is named in points, with no keyboard promised"
status_is 1; has out.txt "no element with id 'slider' on the screen - it is in the tree at zero size [20,300][20,340] (points)"
lacks out.txt "keyboard over it"; lacks idb/log "ui tap"; ireads_are 2
verdict

ios_case ios-swipe-miss-off
tree "$case_dir/idb/desc-1.json" "$IAPP" \
  '{"type":"Button","role_description":"button","AXUniqueId":"row-9","AXLabel":"Row","frame":{"x":20,"y":900,"width":360,"height":44}}'
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-9", "direction": "left" }'
run_ios "$case_dir/flow.json"
begin "swipeId on iOS: a node outside the screen is named in points, nothing swiped"
status_is 1; has out.txt "no element with id 'row-9' on the screen - it is in the tree outside the screen at [20,900][380,944] (points)"; lacks idb/log "ui swipe"
verdict

ios_case ios-in-miss-zero-wait
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel greeting "" 0,60,0,100)" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Ada", "match": "contains", "in": "greeting", "timeout": 1 }'
run_ios "$case_dir/flow.json"
begin "in on iOS: waitFor times out naming the element with no area, in points"
status_is 1; has out.txt "'Ada' not on screen after 1s - no element with id 'greeting' on the screen (named by \"in\") - it is in the tree at zero size [0,60][0,160] (points)"
verdict

ios_case ios-in-miss-zero-not
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel greeting "" 0,60,0,100)" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertNotText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_ios "$case_dir/flow.json"
begin "in on iOS: assertNotText fails naming the element with no area, in points"
status_is 1; has out.txt "assertNot FAILED: no element with id 'greeting' on the screen (named by \"in\") - it is in the tree at zero size [0,60][0,160] (points)"; ireads_are 2
verdict

ios_case ios-at-miss-off
tree "$case_dir/idb/desc-1.json" "$IAPP" \
  '{"type":"Slider","role_description":"slider","AXUniqueId":"slider","AXLabel":"Slider","frame":{"x":20,"y":900,"width":360,"height":40}}'
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "slider", "at": { "x": "50%" } }'
run_ios "$case_dir/flow.json"
begin "tapId at on iOS: a node outside the screen is named in points, nothing tapped"
status_is 1; has out.txt "no element with id 'slider' on the screen - it is in the tree outside the screen at [20,900][380,940] (points)"; lacks idb/log "ui tap"
verdict

ios_case ios-at-miss-none
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "slider", "at": { "x": "50%" } }'
run_ios "$case_dir/flow.json"
begin "tapId at on iOS: an id nowhere in the tree keeps the old words, with nothing added"
status_is 1; has out.txt "no element with id 'slider'"; lacks out.txt "in the tree at"; lacks out.txt "outside the screen"; lacks idb/log "ui tap"
verdict

ios_case ios-swipe-miss-zero
tree "$case_dir/idb/desc-1.json" "$IAPP" \
  '{"type":"Button","role_description":"button","AXUniqueId":"row-9","AXLabel":"Row","frame":{"x":20,"y":200,"width":360,"height":0}}'
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-9", "direction": "left" }'
run_ios "$case_dir/flow.json"
begin "swipeId on iOS: a node with no area is named in points, nothing swiped"
status_is 1; has out.txt "no element with id 'row-9' on the screen - it is in the tree at zero size [20,200][380,200] (points)"; lacks out.txt "keyboard over it"; lacks idb/log "ui swipe"; ireads_are 3
verdict

ios_case ios-swipe-miss-none
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "swipeId", "value": "row-9", "direction": "left" }'
run_ios "$case_dir/flow.json"
begin "swipeId on iOS: an id nowhere in the tree keeps the old words, with nothing added"
status_is 1; has out.txt "no element with id 'row-9'"; lacks out.txt "in the tree at"; lacks out.txt "outside the screen"; lacks idb/log "ui swipe"
verdict

ios_case ios-in-miss-off-assert
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel greeting "" 0,900,402,100)" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "assertText", "value": "Ada", "match": "contains", "in": "greeting" }'
run_ios "$case_dir/flow.json"
begin "in on iOS: assertText names the element outside the screen, in points"
status_is 1; has out.txt "assert FAILED: no element with id 'greeting' on the screen (named by \"in\") - it is in the tree outside the screen at [0,900][402,1000] (points)"
verdict

ios_case ios-in-miss-off-wait
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ilabel greeting "" 0,900,402,100)" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Ada", "match": "contains", "in": "greeting", "timeout": 1 }'
run_ios "$case_dir/flow.json"
begin "in on iOS: waitFor times out naming the element outside the screen, in points"
status_is 1; has out.txt "'Ada' not on screen after 1s - no element with id 'greeting' on the screen (named by \"in\") - it is in the tree outside the screen at [0,900][402,1000] (points)"
verdict

ios_case ios-in-miss-none-wait
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I_CARD"
flow_file "$case_dir/flow.json" '{ "do": "waitFor", "value": "Ada", "match": "contains", "in": "greeting", "timeout": 1 }'
run_ios "$case_dir/flow.json"
begin "in on iOS: waitFor names the missing element as the one \"in\" names, with no frame"
status_is 1; has out.txt "'Ada' not on screen after 1s - no element with id 'greeting' (named by \"in\")"; lacks out.txt "in the tree at"; lacks out.txt "outside the screen"
verdict

# ── expanded by id (#183) ────────────────────────────────────────────────────
# Android reads it from the actions of a node, which the helper lists only when
# the read asks for them; iOS from the word "expanded" in the value.
# enode <id> <y> <actions or empty> [selected] - a control as the helper writes it.
enode(){ printf '<android.view.ViewGroup index="0" package="com.example" class="android.view.ViewGroup" text="" resource-id="com.example:id/%s" clickable="true" enabled="true" focusable="true" selected="%s" bounds="[0,%d][1080,%d]" displayed="true"%s />' \
  "$1" "${4:-false}" "$2" "$(( $2 + 100 ))" "${3:+ actions=\"$3\"}"; }
XOTHER="$(enode other 900 ACTION_CLICK)"
# xcase <name> <file of the actions tree or empty> - a helper case whose plain
# tree has the same nodes with no actions, as the server gives them unasked.
xscreen(){ local n="$1"; shift
  helper_screen "$case_dir/adb/helper-actions-$n.xml" "$@"
  helper_screen "$case_dir/adb/helper-$n.xml" "$(printf '%s' "$*" | sed 's/ actions="[^"]*"//g')"; }

helper_case exp-true
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_COLLAPSE)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: a node that offers collapse is expanded; the actions are asked for that read and put back"
status_is 0; has out.txt "assert id: 'card-disclosure' on screen at 540 350, expanded"
has adb/http-log '"includeA11yActionsInPageSource":true'; has adb/http-log '"includeA11yActionsInPageSource":false'
value_is adb/actions-sources 1; has out.txt "screen reads: 1 by the helper, 0 by uiautomator dump"
verdict; helper_done

helper_case exp-false
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_EXPAND)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": false }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: a node that offers expand is not expanded"
status_is 0; has out.txt "'card-disclosure' on screen at 540 350, not expanded"
verdict; helper_done

helper_case exp-miss
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_EXPAND)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: a collapsed node fails expanded true, and the tree of the failure keeps the actions"
status_is 1; has out.txt "assert FAILED: 'card-disclosure' is not expanded"; has res/flow-fail.xml 'ACTION_EXPAND'
verdict; helper_done

helper_case exp-none
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": false }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: a node with actions but neither expand nor collapse has no state, and false is not green"
status_is 1; has out.txt "'card-disclosure' has no expanded state - the app does not mark it as expandable"
verdict; helper_done

helper_case exp-none-bare
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 "")" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": false }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: a node with no actions at all, among nodes that have them, has no state"
status_is 1; has out.txt "'card-disclosure' has no expanded state"
verdict; helper_done

helper_case exp-both
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 ACTION_EXPAND,ACTION_COLLAPSE)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: a node that offers both expand and collapse cannot be told, true is not green"
status_is 1; has out.txt "'card-disclosure' offers both expand and collapse - its expanded state cannot be told"
verdict; helper_done

helper_case exp-both-false
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 ACTION_EXPAND,ACTION_COLLAPSE)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": false }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: both actions, false is not green either"
status_is 1; has out.txt "offers both expand and collapse"
verdict; helper_done

helper_case exp-unread-helper
: > "$case_dir/adb/running"; helper_screen "$case_dir/adb/helper-1.xml" "$(enode card-disclosure 300 "")" "$(enode other 900 "")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": false }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: a helper that skips the setting gives a tree with no actions, and the step fails by name"
status_is 1; has adb/http-log '"includeA11yActionsInPageSource":true'
has out.txt "'card-disclosure': the expanded state is read only through the screen helper, and this read had no actions in it"
verdict; helper_done

dev_case exp-unread-dump
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode card-disclosure 300 false)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": false }'
run_flow "$case_dir/flow.json"
begin "assertId expanded: a plain dump has no actions, false fails by name, nothing green"
status_is 1; fake_used; has out.txt "the expanded state is read only through the screen helper"
verdict

helper_case exp-helper-off
gone "$CACHE/installed-emulator-5554"
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode card-disclosure 300 false)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER=0
begin "assertId expanded: with YUKTI_HELPER=0 the step does not start the helper, it fails by name"
status_is 1; value_is adb/dumps 1; file_absent adb/http-log; lacks adb/log "am instrument"; lacks adb/log "forward"
has out.txt "the expanded state is read only through the screen helper"
verdict; helper_done

helper_case exp-helper-given-up
: > "$case_dir/adb/start-fails"
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode card-disclosure 300 false)")"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure" }' '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: after the run gave the helper up, the step does not start it again"
status_is 1; count_is adb/log "am instrument" 1; value_is adb/dumps 2
has out.txt "the expanded state is read only through the screen helper"
verdict; helper_done

helper_case exp-nonxml-once
: > "$case_dir/adb/running"; echo nonxml-once > "$case_dir/adb/source-mode"
xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_COLLAPSE)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: one answer that is not a tree is read again with the actions, not given up on"
status_is 0; file_absent adb/dumps; count_is adb/http-log '"includeA11yActionsInPageSource":true' 2
has out.txt "screen reads: 1 by the helper, 0 by uiautomator dump, 0 fallback(s)"
verdict; helper_done

helper_case exp-stale-session
: > "$case_dir/adb/running"; printf 'stale' > "$case_dir/$CACHE/session-emulator-5554"
xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_COLLAPSE)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_helper flow "$case_dir/flow.json" -- YUKTI_HELPER_KEEP=1
begin "assertId expanded: a lost session is opened again and the actions are asked on the new one"
status_is 0; file_absent adb/dumps; value_is adb/sessions 1
has adb/http-log "POST /session/stale/appium/settings"; has adb/http-log 'POST /session/s1/appium/settings {"settings":{"includeA11yActionsInPageSource":true}}'
verdict; helper_done

helper_case exp-not-put-back
: > "$case_dir/adb/running"; echo fail-actions-false > "$case_dir/adb/settings-mode"
xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_COLLAPSE)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }' '{ "do": "assertId", "value": "other" }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: a session that does not take the setting back is forgotten, and the next read is on a new one"
status_is 0; value_is adb/sessions 2; has adb/http-log "GET /session/s2/source"
verdict; helper_done

helper_case exp-wait
: > "$case_dir/adb/running"
xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_EXPAND)" "$XOTHER"
xscreen 2 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_COLLAPSE)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "card-disclosure", "expanded": true, "timeout": 3 }'
run_helper flow "$case_dir/flow.json"
begin "waitForId expanded: waits until the node offers collapse, each poll a read with the actions"
status_is 0; has out.txt "waitFor id: 'card-disclosure' on screen at 540 350 after"; has out.txt ", expanded"
value_is adb/actions-sources 2; has out.txt "screen reads: 2 by the helper, 0 by uiautomator dump"
verdict; helper_done

helper_case exp-wait-timeout
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_EXPAND)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "card-disclosure", "expanded": true, "timeout": 1 }'
run_helper flow "$case_dir/flow.json"
begin "waitForId expanded: a node that stays collapsed times out with the words of the state"
status_is 1; has out.txt "'card-disclosure' is not expanded after 1s"
verdict; helper_done

helper_case exp-others-plain
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_COLLAPSE true)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "selected": true }' '{ "do": "tapId", "value": "card-disclosure" }'
run_helper flow "$case_dir/flow.json"
begin "expanded: steps that do not ask it read as before, with no setting posted"
status_is 0; lacks adb/http-log "includeA11yActionsInPageSource"; file_absent adb/actions-sources
verdict; helper_done

helper_case exp-two-keys
: > "$case_dir/adb/running"; xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_EXPAND true)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "selected": true, "expanded": false }' '{ "do": "assertId", "value": "card-disclosure", "selected": false, "expanded": true }'
run_helper flow "$case_dir/flow.json"
begin "expanded with selected: each read in its own place, both misses named"
status_is 1; has out.txt "'card-disclosure' on screen at 540 350, selected, not expanded"
has out.txt "assert FAILED: 'card-disclosure' is selected; 'card-disclosure' is not expanded"
verdict; helper_done

helper_case exp-index
: > "$case_dir/adb/running"
xscreen 1 "$(enode row-toggle 300 ACTION_CLICK,ACTION_COLLAPSE)" "$(enode row-toggle 600 ACTION_CLICK,ACTION_EXPAND true)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "row-toggle", "index": 1, "selected": true, "expanded": false }' '{ "do": "assertId", "value": "row-toggle", "index": 0, "expanded": false }'
run_helper flow "$case_dir/flow.json"
begin "expanded with index: the state of the match picked, and the first is expanded"
status_is 1; has out.txt "'row-toggle' index 1 on screen at 540 650, selected, not expanded"
has out.txt "assert FAILED: 'row-toggle' is expanded"
verdict; helper_done

helper_case exp-read-and-put-back-fail
: > "$case_dir/adb/running"; echo nonxml-once > "$case_dir/adb/source-mode"; echo fail-actions-false > "$case_dir/adb/settings-mode"
xscreen 1 "$(enode card-disclosure 300 ACTION_CLICK,ACTION_COLLAPSE)" "$XOTHER"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_helper flow "$case_dir/flow.json"
begin "assertId expanded: a failed read on a session that does not take the setting back leaves a new session for the next try"
status_is 0; lacks out.txt "No such file"; lacks adb/http-log "/session//"; value_is adb/actions-sources 1
verdict; helper_done

dev_case exp-wait-unread
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(snode card-disclosure 300 false)")"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "card-disclosure", "expanded": true, "timeout": 1 }'
run_flow "$case_dir/flow.json"
begin "waitForId expanded: a read with no actions times out by name, not as a collapsed section"
status_is 1; has out.txt "the expanded state is read only through the screen helper, and this read had no actions in it after 1s"
verdict

# iexp <id> <value> [y] - an iOS button with this accessibility value.
iexp(){ printf '{"type":"Button","role_description":"button","AXUniqueId":"%s","AXLabel":"Toggle","AXValue":"%s","frame":{"x":20,"y":%d,"width":360,"height":44}}' "$1" "$2" "${3:-200}"; }

ios_case ios-exp-true
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(iexp card-disclosure expanded)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_ios "$case_dir/flow.json"
begin "assertId expanded on iOS: the word expanded in the value"
status_is 0; has out.txt ", expanded"
verdict

ios_case ios-exp-with-checked
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(iexp card-disclosure 'checkbox, checked, expanded')" "$(iexp other 'checkbox, unchecked, expanded' 400)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "checked": true, "expanded": true }' '{ "do": "assertId", "value": "other", "checked": false, "expanded": true }'
run_ios "$case_dir/flow.json"
begin "assertId expanded on iOS: the word among the other parts of the value, next to checked"
status_is 0; has out.txt "checked, expanded"; has out.txt "not checked, expanded"
verdict

ios_case ios-exp-false
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(iexp card-disclosure '')" "$(iexp other 'checkbox, checked' 400)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": false }' '{ "do": "assertId", "value": "other", "expanded": false }'
run_ios "$case_dir/flow.json"
begin "assertId expanded on iOS: no word is false, with an empty value or with other parts"
status_is 0; has out.txt "'card-disclosure' on screen"; has out.txt "'other' on screen"; has out.txt ", not expanded"
verdict

ios_case ios-exp-miss
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(iexp card-disclosure expanded)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": false }'
run_ios "$case_dir/flow.json"
begin "assertId expanded on iOS: an expanded element fails expanded false"
status_is 1; has out.txt "assert FAILED: 'card-disclosure' is expanded"
verdict

ios_case ios-exp-wait
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(iexp card-disclosure '')"
tree "$case_dir/idb/desc-2.json" "$IAPP" "$(iexp card-disclosure expanded)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "card-disclosure", "expanded": true, "timeout": 3 }'
run_ios "$case_dir/flow.json"
begin "waitForId expanded on iOS: waits for the word"
status_is 0; has out.txt ", expanded"
verdict

ios_case ios-exp-other-language
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(iexp card-disclosure ampliado)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }'
run_ios "$case_dir/flow.json"
begin "assertId expanded on iOS: only the English word is read - another language is not expanded"
status_is 1; has out.txt "'card-disclosure' is not expanded"
verdict

new_case exp-check
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": true }' '{ "do": "waitForId", "value": "card-disclosure", "expanded": false, "selected": true }'
expect "check: expanded on assertId and waitForId builds" 0 " - 2 steps" check "$case_dir/flow.json"
flow_file "$case_dir/wrong.json" '{ "do": "tapId", "value": "card-disclosure", "expanded": true }'
expect "check: expanded on a step that does not take it is refused" 1 \
  "step 1 'tapId': step 'tapId' does not take \"expanded\" - only assertId, waitForId do" check "$case_dir/wrong.json"
flow_file "$case_dir/notbool.json" '{ "do": "assertId", "value": "card-disclosure", "expanded": "yes" }'
expect "check: expanded that is not true or false is refused" 1 \
  "step 1 'assertId': \"expanded\" is true or false, got \"yes\"" check "$case_dir/notbool.json"

# ── #175: idb connect once per simulator, again only when a read fails ──────
# The mark lives beside yukti-udid in TMPDIR; every case has its own TMPDIR.
imark(){ printf '%s/tmp/yukti-idb-%s' "$case_dir" "${1:-FAKE-UDID}"; }
iconnects_are(){ local got; got="$(grep -c '^connect ' "$case_dir/idb/log" 2>/dev/null || true)"
  [ "${got:-0}" -eq "$1" ] || no "idb connect ran ${got:-0} time(s), wanted $1"; }
# ui_ios - `yukti ui` from the command line, where no $(...) holds set -e off.
ui_ios(){ env -u YUKTI_VARIANT -u YUKTI_CONFIG PATH="$ROOT/tests/fake-sdk/idb-bin:$PATH" YUKTI_PLATFORM=ios FAKE_IDB_DIR="$case_dir/idb" \
    YUKTI_RESULTS_DIR="$case_dir/res" TMPDIR="$case_dir/tmp" "$YUKTI" ui > "$case_dir/tree.out" 2> "$case_dir/err"
  run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/err" > "$case_dir/err.txt"; }
I3="$(iexp a '' 200)"; I3B="$(iexp b '' 300)"; I3C="$(iexp c '' 400)"
I3FLOW='{ "do": "assertId", "value": "a" }'

ios_case idb-once
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3" "$I3B" "$I3C"
flow_file "$case_dir/flow.json" "$I3FLOW" '{ "do": "assertId", "value": "b" }' '{ "do": "assertId", "value": "c" }'
run_ios "$case_dir/flow.json"
begin "iOS: three reads in a run, one idb connect, and the mark is left"
status_is 0; iconnects_are 1; ireads_are 3; [ -f "$(imark)" ] || no "no mark after a connect"
has out.txt "· idb connect"; has out.txt "· read idb"; has out.txt "screen reads: 3 by idb, 1 idb connect(s), 0 refused"
lacks out.txt "by the helper"
verdict
run_ios "$case_dir/flow.json"
begin "iOS: the next run on the same simulator does not connect"
status_is 0; iconnects_are 1; has out.txt "screen reads: 3 by idb, 0 idb connect(s), 0 refused"
verdict

ios_case idb-stale-flow
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3" "$I3B"; : > "$(imark)"; : > "$case_dir/idb/stale"
flow_file "$case_dir/flow.json" "$I3FLOW" '{ "do": "assertId", "value": "b" }'
run_ios "$case_dir/flow.json"
begin "iOS: a lost companion - the failed read connects again, the next read does not"
status_is 0; iconnects_are 1; ireads_are 3; [ -f "$(imark)" ] || no "the mark is gone after the companion came back"
verdict

ios_case idb-stale-ui
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; : > "$(imark)"; : > "$case_dir/idb/stale"
ui_ios
begin "iOS: yukti ui from the command line connects again after a failed read"
status_is 0; iconnects_are 1; ireads_are 2; has tree.out '"AXUniqueId":"a"'
verdict

ios_case idb-empty-ui
: > "$(imark)"; : > "$case_dir/idb/empty"
ui_ios
begin "iOS: yukti ui with no tree at all - four reads, one connect, the reason, the mark forgotten"
status_is 1; iconnects_are 1; ireads_are 4; has err.txt "idb returned no accessibility tree after 4 tries"
[ ! -e "$(imark)" ] || no "the mark outlived a simulator that answered nothing"
verdict

ios_case idb-empty-unmarked
: > "$case_dir/idb/empty"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ios "$case_dir/flow.json"
begin "iOS: no mark and no tree - the read connects once, not once more after the first miss"
status_is 1; iconnects_are 1; ireads_are 4; has out.txt "idb returned no accessibility tree after 4 tries"
has out.txt "screen reads: 0 by idb, 1 idb connect(s), 0 refused"
verdict

ios_case idb-exit-1
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; : > "$(imark)"; : > "$case_dir/idb/exit-1"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ios "$case_dir/flow.json"
begin "iOS: a tree with a non-zero status is a read - no connect"
status_is 0; iconnects_are 0; ireads_are 1
verdict

ios_case idb-connect-refused
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3" "$I3B"; : > "$case_dir/idb/connect-fails"
flow_file "$case_dir/flow.json" "$I3FLOW" '{ "do": "assertId", "value": "b" }'
run_ios "$case_dir/flow.json"
begin "iOS: a refused connect leaves no mark, says so, and the reads go on"
status_is 0; iconnects_are 2; [ ! -e "$(imark)" ] || no "a mark after a refused connect"
has out.txt "· idb connect"; has out.txt "refused (exit 1): idb: no companion for this target"
has out.txt "screen reads: 2 by idb, 0 idb connect(s), 2 refused"
verdict

ios_case idb-stale-refused
: > "$(imark)"; : > "$case_dir/idb/stale"; : > "$case_dir/idb/connect-fails"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ios "$case_dir/flow.json"
begin "iOS: a lost companion that will not connect - the step fails and the mark is gone"
status_is 1; iconnects_are 1; [ ! -e "$(imark)" ] || no "the mark outlived a refused connect"
verdict

ios_case idb-other-sim
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; : > "$(imark)"; printf 'OTHER-UDID' > "$case_dir/tmp/yukti-udid"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ios "$case_dir/flow.json"
begin "iOS: another simulator is connected on its own first read"
status_is 0; iconnects_are 1; has idb/log "connect OTHER-UDID"; [ -f "$(imark OTHER-UDID)" ] || no "no mark for the other simulator"
verdict

ios_case idb-odd-udid
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; printf '../x' > "$case_dir/tmp/yukti-udid"
flow_file "$case_dir/flow.json" "$I3FLOW" '{ "do": "assertId", "value": "a" }'
run_ios "$case_dir/flow.json"
begin "iOS: a udid that is not a plain name makes no mark anywhere and connects before every read"
status_is 0; iconnects_are 2; [ ! -e "$case_dir/x" ] || no "a file outside TMPDIR"
[ -z "$(ls "$case_dir/tmp" | grep '^yukti-idb' || true)" ] || no "a mark for an odd udid"
verdict

ios_case idb-mark-link
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; ln -s "$case_dir/victim" "$(imark)"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ios "$case_dir/flow.json"
begin "iOS: a link in place of the mark is not taken for one and not followed"
status_is 0; iconnects_are 1; [ ! -e "$case_dir/victim" ] || no "the mark followed a link"
verdict

ios_case idb-udid-path-create
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; mkdir -p "$case_dir/tmp/yukti-idb-x"; printf 'x/../../victim' > "$case_dir/tmp/yukti-udid"
flow_file "$case_dir/flow.json" "$I3FLOW" '{ "do": "assertId", "value": "a" }'
run_ios "$case_dir/flow.json"
begin "iOS: a udid with a path in it creates nothing outside TMPDIR"
status_is 0; iconnects_are 2; [ ! -e "$case_dir/victim" ] || no "a file outside TMPDIR was created"
verdict

ios_case idb-udid-path-delete
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; mkdir -p "$case_dir/tmp/yukti-idb-x"; printf 'x/../../victim' > "$case_dir/tmp/yukti-udid"
printf 'keep' > "$case_dir/victim"; : > "$case_dir/idb/stale"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ios "$case_dir/flow.json"
begin "iOS: a udid with a path in it deletes nothing outside TMPDIR"
status_is 0; [ "$(cat "$case_dir/victim" 2>/dev/null)" = keep ] || no "a file outside TMPDIR was removed"
verdict

ios_case idb-mark-link-live
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; printf 'keep' > "$case_dir/target"; ln -s "$case_dir/target" "$(imark)"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ios "$case_dir/flow.json"
begin "iOS: a link to a real file is not taken for the mark"
status_is 0; iconnects_are 1; [ "$(cat "$case_dir/target" 2>/dev/null)" = keep ] || no "the link's target was touched"
verdict

ios_case idb-connect-child
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; : > "$case_dir/idb/connect-child"
ui_ios
begin "iOS: a process the connect leaves behind does not hold the read"
status_is 0; iconnects_are 1; [ ! -e "$case_dir/idb/child-done" ] || no "the read waited for what the connect left behind"
verdict

# ── #191: a blank tree on iOS - relaunched once, before the flow's first action ──
# The app's root alone with no size: what a stuck simulator answers on every read
# of one app process. The fake xcrun's relaunch takes the fake idb's `blank` away.
IBLANK='{"type":"Application","role_description":"application","AXLabel":null,"frame":{"x":0,"y":0,"width":0,"height":0},"pid":4242}'
IEXAPP='{"type":"Application","role_description":"application","AXLabel":"Example App","frame":{"x":0,"y":0,"width":402,"height":874}}'
ilaunches_are(){ local got; got="$(grep -c '^simctl launch ' "$case_dir/xcrun/log" 2>/dev/null || true)"
  [ "${got:-0}" -eq "$1" ] || no "simctl launch ran ${got:-0} time(s), wanted $1"; }
# stacks_are <n> [line] - the fake sample and lldb ran n times in all, and one of
# their calls was this one (tests/fake-sdk/stacks-bin/sample says what it logs).
stacks_are(){ local got; got="$(grep -c . "$case_dir/stacks/log" 2>/dev/null || true)"
  [ "${got:-0}" -eq "$1" ] || no "the fake sample/lldb ran ${got:-0} time(s), wanted $1"
  [ -z "${2:-}" ] || has stacks/log "$2"; }

ibg_case blank-start
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ibg "$case_dir/flow.json"
begin "iOS blank tree at the start of a flow: read once more, relaunch once, then the step reads the app"
status_is 0; ilaunches_are 1; has xcrun/log "simctl launch --terminate-running-process FAKE-UDID com.example"
has out.txt "the app gives a blank tree (no element with a size) before this flow acts on the screen: relaunching it once"
has out.txt "relaunch: com.example started again as a new process (4242 -> 4243), its data kept"
has out.txt "relaunched for a blank tree: 1"
verdict

ibg_case blank-once
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; printf '1' > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ibg "$case_dir/flow.json"
begin "iOS blank tree on one read only: the read after it has a size - no relaunch, no threads"
status_is 0; ilaunches_are 0; lacks out.txt "blank tree"; stacks_are 0
verdict

ibg_case blank-sticky
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"; : > "$case_dir/idb/blank-sticky"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ibg "$case_dir/flow.json"
# The relaunch is one: its own second launch (an app it does not see in front -
# a blank tree is not the app) is part of it, and no relaunch follows.
begin "iOS blank tree after the relaunch as well: one relaunch, no second, the step fails as a screen that cannot be judged"
status_is 1; ilaunches_are 2; ilines_are 1 "relaunching it once"
has out.txt "relaunch: com.example is not in front after two launches"
has out.txt "the app gives a blank tree (no element with a size); the relaunch did not help - its own line above says why"
has out.txt "the app did not answer the accessibility request in time"
verdict

ibg_case blank-after-action
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3" "$I3B"; tree "$case_dir/idb/desc-2.json" "$IBLANK"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "a" }' '{ "do": "waitForId", "value": "b", "timeout": 3 }'
run_ibg "$case_dir/flow.json"
begin "iOS blank tree after the flow's first action: no relaunch, the step fails, the reason said once"
status_is 1; ilaunches_are 0
ilines_are 1 "at or after this flow's first action: not relaunched here - the flow would go on from the app's first screen; the next flow relaunches it"
has out.txt "the app did not answer the accessibility request in time"
verdict

ibg_case blank-checks-first
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" '{ "do": "screenshot", "value": "start" }' '{ "do": "assertId", "value": "a", "when": { "notVisible": "Welcome" } }'
run_ibg "$case_dir/flow.json"
begin "iOS blank tree under a condition after a screenshot: still before the first action - relaunched"
status_is 0; ilaunches_are 1
verdict

ios_case blank-no-variant
tree "$case_dir/idb/desc-1.json" "$IAPP" "$I3"; tree "$case_dir/idb/desc-2.json" "$IBLANK"; : > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ios "$case_dir/flow.json"
begin "iOS blank tree in a run that names no app: not relaunched, says why, fails as before"
status_is 1; has out.txt "not relaunched: this run does not know which app it is about (\$YUKTI_VARIANT)"
has out.txt "the app did not answer the accessibility request in time"
verdict

# A flow whose first step acts: the mark is down when that step reads, so no
# relaunch - the chosen behaviour, pinned with its words.
ibg_case blank-first-step-acts
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "a" }'
run_ibg "$case_dir/flow.json"
begin "iOS blank tree when the flow's first step acts: not relaunched, the reason says at or after the first action"
status_is 1; ilaunches_are 0; has out.txt "at or after this flow's first action: not relaunched here"
verdict

# Outside a flow nothing says what was done before the read: an `assert-id` after a
# `tap-id` from the command line must not relaunch and pass on the first screen.
ibg_case blank-cli-after-tap
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"
env PATH="$ROOT/tests/fake-sdk/xcrun-bin:$ROOT/tests/fake-sdk/idb-bin:$PATH" YUKTI_PLATFORM=ios FAKE_IDB_DIR="$case_dir/idb" \
  FAKE_XCRUN_DIR="$case_dir/xcrun" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json" YUKTI_RESULTS_DIR="$case_dir/res" \
  TMPDIR="$case_dir/tmp" "$YUKTI" assert-id a > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "iOS blank tree outside a flow (assert-id from the command line): not relaunched, the check fails as before"
status_is 1; ilaunches_are 0; lacks out.txt "relaunching"
verdict

# A run directory shared by two flows: the first one acts, the second starts on a
# blank tree and is still relaunched - the marks are the flow's, not the run's.
ibg_case blank-shared-run-dir
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; mkdir -p "$case_dir/rundir"
flow_file "$case_dir/one.json" '{ "do": "tapId", "value": "a" }'
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ios "$case_dir/one.json" PATH="$ROOT/tests/fake-sdk/stacks-bin:$ROOT/tests/fake-sdk/xcrun-bin:$ROOT/tests/fake-sdk/idb-bin:$PATH" \
  FAKE_XCRUN_DIR="$case_dir/xcrun" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json" YUKTI_RUN_DIR="$case_dir/rundir"
: > "$case_dir/idb/blank"
run_ios "$case_dir/flow.json" PATH="$ROOT/tests/fake-sdk/stacks-bin:$ROOT/tests/fake-sdk/xcrun-bin:$ROOT/tests/fake-sdk/idb-bin:$PATH" \
  FAKE_XCRUN_DIR="$case_dir/xcrun" YUKTI_VARIANT=app YUKTI_CONFIG="$case_dir/cfg.json" YUKTI_RUN_DIR="$case_dir/rundir"
begin "iOS blank tree in a run directory shared with a flow that acted: the next flow is relaunched all the same"
status_is 0; ilaunches_are 1
# The run directory was the one given: the reads of both flows are counted in it.
[ -s "$case_dir/rundir/reads-idb" ] || no "the run directory given was not used - the case proves nothing"
verdict

# An empty list is the same status 3 to the lookups, and the same blank tree here.
ibg_case blank-empty-list
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank-list"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ibg "$case_dir/flow.json"
begin "iOS empty list on every read before the flow acts: relaunched like the app's root without a size"
status_is 0; ilaunches_are 1
verdict

# ── the app's threads on a blank tree, before anything relaunches it ─────────
# The blank root names the app's process, as idb's does; the threads are taken
# once a flow: with the failure when the flow had acted, before the relaunch when
# it had not. The companion's stall lines are copied beside them, nothing else
# of its log.
STALLS="$(printf '%s\n' 'idb_companion started' 'I1123 ax_stall_probe pid=4242 main_thread_cpu_ms=2990 main_thread_state=running' \
  'hid text: Synthetic typed words' 'I1123 ax_stall_probe pid=4242 main_thread_cpu_ms=5990 main_thread_state=running')"
ibg_case threads-after-action
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3" "$I3B"; tree "$case_dir/idb/desc-2.json" "$IBLANK"
mkdir -p "$case_dir/idblogs"; printf '%s\n' "$STALLS" > "$case_dir/idblogs/FAKE-UDID"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "a" }' '{ "do": "waitForId", "value": "b", "timeout": 3 }'
run_ibg "$case_dir/flow.json"
begin "iOS blank tree after the flow acted: the threads taken once, with the failure, beside its screenshot; no relaunch"
status_is 1; ilaunches_are 0
stacks_are 1 "sample 4242 3 -file $case_dir/res/flow-threads-4242.txt"
file_full res/flow-threads-4242.txt; file_full res/flow-fail.png; file_full res/flow-fail.json
has res/flow.xml "screen: flow-fail.png (taken after the app's threads, which took "
has out.txt "the app did not answer the accessibility request in time"
ilines_are 1 "threads: flow-threads-4242.txt (pid 4242, by sample, when the step failed)"
lacks out.txt ".threads: No such file or directory"
has res/flow.xml "threads: flow-threads-4242.txt (pid 4242, by sample, when the step failed)"
has res/flow.xml "idb stall lines: flow-idb-stalls-4242.txt (last 2 of 2)"
has res/flow-idb-stalls-4242.txt "main_thread_cpu_ms=5990"; lacks res/flow-idb-stalls-4242.txt "Synthetic typed"
verdict

ibg_case threads-unavailable
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3" "$I3B"; tree "$case_dir/idb/desc-2.json" "$IBLANK"
: > "$case_dir/stacks/sample-hangs"; : > "$case_dir/stacks/lldb-fails"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "a" }' '{ "do": "waitForId", "value": "b", "timeout": 3 }'
run_ibg "$case_dir/flow.json" YUKTI_THREADS_S=1
begin "iOS blank tree and nothing takes the threads: each way tried within its cap, one line says why, the failure is as before"
status_is 1; ilaunches_are 0; red_is failure StepFailed 1 0
has out.txt "the app did not answer the accessibility request in time"
ilines_are 1 "threads not taken when the step failed: sample: no answer in 1 s; sample in the simulator: exit 1; lldb: exit 1 - error: attach failed: lost connection"
has xcrun/log "simctl spawn FAKE-UDID sample 4242 3 -file $case_dir/res/flow-threads-4242.txt"; stacks_are 2 "lldb -p 4242 --batch"
file_absent res/flow-threads-4242.txt
has res/flow.xml "idb stall lines not read"
verdict

ibg_case threads-before-relaunch
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ibg "$case_dir/flow.json"
begin "iOS blank tree before the flow acts: the threads of that process taken first, then the one relaunch as before"
status_is 0; ilaunches_are 1
stacks_are 1 "sample 4242 3 -file $case_dir/res/flow-threads-4242.txt launches=0"
file_full res/flow-threads-4242.txt
has out.txt "threads: flow-threads-4242.txt (pid 4242, by sample, before this flow acted, ahead of any relaunch)"
has out.txt "relaunch: com.example started again as a new process (4242 -> 4243), its data kept"
has res/flow.xml "threads: flow-threads-4242.txt (pid 4242, by sample, before this flow acted, ahead of any relaunch)"
has res/flow.xml "$case_dir/res/flow-threads-4242.txt"
verdict

ibg_case threads-tool-says-no-stacks
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3" "$I3B"; tree "$case_dir/idb/desc-2.json" "$IBLANK"
: > "$case_dir/stacks/sample-blank"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "a" }' '{ "do": "waitForId", "value": "b", "timeout": 3 }'
run_ibg "$case_dir/flow.json"
begin "iOS blank tree, sample exits 0 with a line and no stacks: not taken as threads, lldb takes them"
status_is 1; stacks_are 2 "lldb -p 4242 --batch"
ilines_are 1 "threads: flow-threads-4242.txt (pid 4242, by lldb, when the step failed)"
lacks out.txt "by sample"; has res/flow-threads-4242.txt "frame #0"; lacks res/flow-threads-4242.txt "written to file"
verdict

ibg_case threads-sample-refused-lldb-blank
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3" "$I3B"; tree "$case_dir/idb/desc-2.json" "$IBLANK"
: > "$case_dir/stacks/sample-fails"; : > "$case_dir/stacks/lldb-blank"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "a" }' '{ "do": "waitForId", "value": "b", "timeout": 3 }'
run_ibg "$case_dir/flow.json"
begin "iOS blank tree, sample refused and lldb exits 0 with no stacks: not taken, each way says why"
status_is 1; red_is failure StepFailed 1 0; stacks_are 2 "lldb -p 4242 --batch"
ilines_are 1 "threads not taken when the step failed: sample: exit 1 - sample cannot examine process 4242 for unknown reasons; sample in the simulator: exit 1; lldb: exit 0, no stacks in what it gave"
file_absent res/flow-threads-4242.txt
verdict

ibg_case threads-relaunch-blank-too
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"; : > "$case_dir/idb/blank-sticky"
printf 'Example App' > "$case_dir/idb/blank-label"
flow_file "$case_dir/flow.json" "$I3FLOW"
run_ibg "$case_dir/flow.json"
begin "iOS blank tree in the relaunched process too: its threads taken as well, under its own pid, and each process once"
status_is 1; ilaunches_are 1
stacks_are 2 "sample 4242 3 -file $case_dir/res/flow-threads-4242.txt launches=0"
has stacks/log "sample 4243 3 -file $case_dir/res/flow-threads-4243.txt launches=1"
file_full res/flow-threads-4242.txt; file_full res/flow-threads-4243.txt
has res/flow.xml "threads: flow-threads-4242.txt (pid 4242, by sample, before this flow acted, ahead of any relaunch)"
has res/flow.xml "threads: flow-threads-4243.txt (pid 4243, by sample, after the relaunch, blank as well)"
has res/flow.xml "screen: flow-fail.png"; lacks res/flow.xml "taken after the app's threads"
verdict

ibg_case threads-relaunched-then-stuck
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3" "$I3B"; printf '2' > "$case_dir/idb/blank"; : > "$case_dir/idb/blank-on-tap"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "a", "timeout": 3 }' '{ "do": "tapId", "value": "a" }' \
  '{ "do": "waitForId", "value": "b", "timeout": 2 }'
run_ibg "$case_dir/flow.json"
begin "iOS blank tree before the flow acts, relaunched, then stuck again after it acted: both processes' threads"
status_is 1; ilaunches_are 1
stacks_are 2 "sample 4242 3 -file $case_dir/res/flow-threads-4242.txt launches=0"
has stacks/log "sample 4243 3 -file $case_dir/res/flow-threads-4243.txt launches=1"
has res/flow.xml "threads: flow-threads-4243.txt (pid 4243, by sample, when the step failed)"
has res/flow.xml "threads: flow-threads-4242.txt (pid 4242, by sample, before this flow acted, ahead of any relaunch)"
verdict

ibg_case threads-sized-tree
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "nope", "timeout": 1 }'
run_ibg "$case_dir/flow.json"
begin "iOS failure on a tree with a size: no threads taken, nothing said about them"
status_is 1; stacks_are 0; lacks out.txt "threads:"; lacks out.txt "threads not taken"; lacks res/flow.xml "threads:"
[ -z "$(ls "$case_dir/res" | grep threads)" ] || no "a threads file is in res/"
verdict

dev_case threads-android
mkdir -p "$case_dir/stacks"
screen "$case_dir/adb/dump-1.xml" "$(node TextView title Today)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_flow "$case_dir/flow.json" PATH="$ROOT/tests/fake-sdk/stacks-bin:$PATH" FAKE_STACKS_DIR="$case_dir/stacks"
begin "Android failure: no threads taken, the result as before"
status_is 1; fake_used; stacks_are 0; lacks out.txt "threads:"; lacks out.txt "threads not taken"; lacks res/flow.xml "threads:"
has res/flow.xml "tree: flow-fail.xml"
verdict

ios_case blank-ui-cli
: > "$case_dir/idb/blank"; : > "$(imark)"
ui_ios
begin "iOS blank tree from yukti ui on the command line: printed as read, nothing relaunched"
status_is 0; has tree.out '"width": 0'
verdict

# ── iOS: a wait reads again later after a slow or blank read ─────────────────
# A full read of a heavy screen can run into idb's ceiling of about 3 s and come
# back as the app's root with no size; a new read every 0.5 s keeps the app's
# main thread busy answering. After a read that took more than a second, or came
# back blank, the next waits max(2 s, what it took), cut to the time left. The
# fake idb's `slow` makes a read take its time, `read-times` says when each one
# began and ended.
# gap_after_slow - ms from the end of the first read that took 1 s or more to the
# start of the next read; nothing when there is no such pair.
gap_after_slow(){ "$PY3" - "$case_dir/idb/read-times" <<'PY'
import sys
rows=[tuple(map(float,l.split())) for l in open(sys.argv[1]) if l.strip()]
for i,(a,b) in enumerate(rows[:-1]):
    if b-a>=1.0: print(int((rows[i+1][0]-b)*1000)); break
PY
}
# gap_n <n> - ms from the end of the n-th read to the start of the next one.
gap_n(){ "$PY3" - "$case_dir/idb/read-times" "$1" <<'PY'
import sys
rows=[tuple(map(float,l.split())) for l in open(sys.argv[1]) if l.strip()]; n=int(sys.argv[2])
print(int((rows[n][0]-rows[n-1][1])*1000) if len(rows)>n else "")
PY
}
# max_gap - the longest pause between two reads, in ms.
max_gap(){ "$PY3" - "$case_dir/idb/read-times" <<'PY'
import sys
rows=[tuple(map(float,l.split())) for l in open(sys.argv[1]) if l.strip()]
print(max([int((rows[i+1][0]-rows[i][1])*1000) for i in range(len(rows)-1)] or [0]))
PY
}
# wait_reads - the reads of the screen from the wait's first line on.
wait_reads(){ awk '/^.*waitFor.*: up to /{w=1} w && /· read idb /{n++} END{print n+0}' "$case_dir/out.txt"; }

ios_case ios-poll-slow-blank
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton go)"
tree "$case_dir/idb/desc-3.json" "$IAPP" "$(ibutton go)" "$(ibutton done)"
printf '1' > "$case_dir/idb/blank-on-tap"; printf '1.1' > "$case_dir/idb/slow-2"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }' '{ "do": "waitForId", "value": "done", "timeout": 10 }'
run_ios "$case_dir/flow.json"
begin "iOS wait: after a slow blank read the next read waits 2 s, and the flow passes"
status_is 0; has out.txt "waitFor id: 'done' on screen"
ilines_are 1 "next read in 2.000 s: the last one took"; has out.txt "and came back blank (no element with a size)"
g="$(gap_after_slow)"; [ -n "$g" ] && [ "$g" -ge 1950 ] || no "the read after the slow one began ${g:-?} ms after it, wanted 2000"
verdict

ios_case ios-poll-fast
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton go)"
tree "$case_dir/idb/desc-3.json" "$IAPP" "$(ibutton go)" "$(ibutton done)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "done", "timeout": 10 }'
run_ios "$case_dir/flow.json"
begin "iOS wait: fast reads keep the pause of 0.5 s and say nothing of it"
status_is 0; has out.txt "waitFor id: 'done' on screen"; lacks out.txt "next read in"
[ "$(wait_reads)" -eq 3 ] || no "the wait read the screen $(wait_reads) times, wanted 3"
g="$(max_gap)"; [ "$g" -lt 1500 ] || no "the longest pause between reads was $g ms, wanted about 500"
verdict

ios_case ios-poll-slow-not-blank
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton go)"
tree "$case_dir/idb/desc-3.json" "$IAPP" "$(ibutton go)" "$(ibutton done)"
printf '1.1' > "$case_dir/idb/slow-1"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "done", "timeout": 10 }'
run_ios "$case_dir/flow.json"
begin "iOS wait: a slow read with a tree in it is enough for the pause of 2 s; the line does not say blank"
status_is 0; ilines_are 1 "next read in 2.000 s: the last one took"; lacks out.txt "came back blank"
g="$(gap_n 1)"; [ -n "$g" ] && [ "$g" -ge 1950 ] || no "the read after the slow one began ${g:-?} ms after it, wanted 2000"
verdict

ios_case ios-poll-fast-blank
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton go)"
tree "$case_dir/idb/desc-3.json" "$IAPP" "$(ibutton go)" "$(ibutton done)"
printf '1' > "$case_dir/idb/blank-on-tap"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }' '{ "do": "waitForId", "value": "done", "timeout": 10 }'
run_ios "$case_dir/flow.json"
begin "iOS wait: a fast blank read is enough for the pause of 2 s; the line says blank"
status_is 0; ilines_are 1 "next read in 2.000 s: the last one took"; has out.txt "and came back blank"
g="$(gap_n 2)"; [ -n "$g" ] && [ "$g" -ge 1950 ] || no "the read after the blank one began ${g:-?} ms after it, wanted 2000"
verdict

ios_case ios-poll-long-read
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton go)"
tree "$case_dir/idb/desc-3.json" "$IAPP" "$(ibutton go)" "$(ibutton done)"
printf '2.6' > "$case_dir/idb/slow-1"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "done", "timeout": 10 }'
run_ios "$case_dir/flow.json"
begin "iOS wait: after a read of 2.6 s the pause is as long as the read"
status_is 0; has out.txt "next read in 2.6"
g="$(gap_n 1)"; [ -n "$g" ] && [ "$g" -ge 2550 ] || no "the read after the long one began ${g:-?} ms after it, wanted 2600"
verdict

ios_case ios-poll-blank-then-no-answer
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton go)"
printf '1' > "$case_dir/idb/blank-on-tap"; printf '3' > "$case_dir/idb/empty-from"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }' '{ "do": "waitForId", "value": "done", "timeout": 6 }'
run_ios "$case_dir/flow.json"
begin "iOS wait: one blank read, then idb answers nothing - the pause line says blank once, not after the reads with no answer"
status_is 1; has out.txt "cannot read the screen"; ilines_are 1 "came back blank"
verdict

ibg_case ios-poll-after-relaunch
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$(ibutton go)"; : > "$case_dir/idb/blank"
tree "$case_dir/idb/desc-9.json" "$IEXAPP" "$(ibutton go)" "$(ibutton done)"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "done", "timeout": 12 }'
run_ibg "$case_dir/flow.json"
begin "iOS wait: blank before the flow acts, the relaunch helps - the wait goes on at 0.5 s with no pause line"
status_is 0; ilines_are 1 "relaunching it once"; lacks out.txt "next read in"
verdict

ios_case ios-poll-blank-all-wait
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton go)"
: > "$case_dir/idb/blank-on-tap"; printf '1.1' > "$case_dir/idb/slow"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }' '{ "do": "waitForId", "value": "done", "timeout": 15 }'
run_ios "$case_dir/flow.json"
begin "iOS wait: blank all the wait - it fails on its timeout as before, with fewer reads"
status_is 1; has out.txt "waitFor id FAILED after 15s"; has out.txt "the app did not answer the accessibility request in time"
n="$(wait_reads)"; [ "$n" -ge 4 ] && [ "$n" -le 6 ] || no "the wait read the screen $n times, wanted 4 to 6 (about 10 at 0.5 s)"
lacks out.txt "relaunching it once"; stacks_are 1
verdict

ios_case ios-poll-time-left
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton go)"
: > "$case_dir/idb/blank-on-tap"; printf '2.6' > "$case_dir/idb/slow"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }' '{ "do": "waitForId", "value": "done", "timeout": 4 }'
run_ios "$case_dir/flow.json"
begin "iOS wait: the pause after a slow read is cut to the time the wait has left"
status_is 1; has out.txt "waitFor id FAILED after 4s"; ilines_are 1 "next read in"; lacks out.txt "next read in 2.6"
verdict

ios_case ios-poll-gone
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(ibutton go)" "$(ibutton sheet)"
tree "$case_dir/idb/desc-3.json" "$IAPP" "$(ibutton go)"
printf '1' > "$case_dir/idb/blank-on-tap"; printf '1.1' > "$case_dir/idb/slow-2"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }' '{ "do": "waitForNotId", "value": "sheet", "timeout": 10 }'
run_ios "$case_dir/flow.json"
begin "iOS waitForNotId: after a slow blank read the next read waits 2 s too"
status_is 0; has out.txt "'sheet' gone from the screen"; ilines_are 1 "next read in 2.000 s"
g="$(gap_after_slow)"; [ -n "$g" ] && [ "$g" -ge 1950 ] || no "the read after the slow one began ${g:-?} ms after it, wanted 2000"
verdict

# ── #207: right after `launch` the app is still drawing - read again, once ──
# The first read after `launch` is blank on a launch that has not drawn yet; a
# `when` decided on it and the flow stopped. One round of up to 3 reads a second
# apart, once per `launch`, no relaunch.
I207FLOW='{ "do": "launch", "value": "app" }'
I207WHEN='{ "do": "assertId", "value": "a", "when": { "notVisible": "Welcome" } }'

ibg_case launch-drawing
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; printf '2' > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" "$I207FLOW" "$I207WHEN"
run_ibg "$case_dir/flow.json"
begin "iOS: a when right after launch on a blank read waits for the app to draw - no relaunch, no first-action line"
status_is 0; ilaunches_are 1; ireads_are 4; lacks out.txt "at or after this flow's first action"; lacks out.txt "relaunching"; stacks_are 0
verdict

ibg_case launch-blank-stays
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" "$I207FLOW" "$I207WHEN"
run_ibg "$case_dir/flow.json"
begin "iOS: blank after launch on every read - 3 more reads a second apart, then as before: one line, no relaunch, threads, the step fails"
status_is 1; ilaunches_are 1; ireads_are 4; ilines_are 1 "at or after this flow's first action: not relaunched here"
lacks out.txt "relaunching"; [ "$(grep -c . "$case_dir/stacks/log" 2>/dev/null || true)" -ge 1 ] || no "no threads taken when the step failed"
for n in 1 2 3; do g="$(gap_n "$n")"; [ -n "$g" ] && [ "$g" -ge 950 ] || no "read $((n + 1)) began ${g:-?} ms after read $n, wanted a second"; done
verdict

# Once per launch: a wait that keeps reading a blank screen gets one round, then
# one read per pause of its own (the check of the issue on a stuck app).
ibg_case launch-round-once
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" "$I207FLOW" '{ "do": "waitForId", "value": "a", "timeout": 9 }'
run_ibg "$case_dir/flow.json"
reads="$(cat "$case_dir/idb/describes" 2>/dev/null || echo 0)"; pauses="$(grep -c 'next read in' "$case_dir/out.txt")"
begin "iOS: blank on every read, launch then a wait - one round of 3 reads, then one read per pause of the wait"
status_is 1; ilaunches_are 1
[ "$reads" -le $((pauses + 4)) ] || no "the screen was read $reads times with $pauses pauses of the wait - more than one round of 3 extra reads"
[ "$reads" -ge 5 ] || no "the wait read only $reads times"
ilines_are 1 "at or after this flow's first action: not relaunched here"
verdict

# A read with a size after launch takes the mark away: a blank read later, with
# no action between, gets no round.
ibg_case launch-drawn-then-blank
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; tree "$case_dir/idb/desc-2.json" "$IBLANK"
flow_file "$case_dir/flow.json" "$I207FLOW" '{ "do": "assertId", "value": "a" }' '{ "do": "waitForId", "value": "b", "timeout": 4 }'
run_ibg "$case_dir/flow.json"
reads="$(cat "$case_dir/idb/describes" 2>/dev/null || echo 0)"; pauses="$(grep -c 'next read in' "$case_dir/out.txt")"
begin "iOS: the app drew after launch, then went blank - no round of reads for that"
status_is 1; [ "$reads" -le $((pauses + 2)) ] || no "the screen was read $reads times with $pauses pauses - a round ran after the app had drawn"
verdict

# Another action between launch and the read takes the mark away.
ibg_case launch-then-action
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; printf '2' > "$case_dir/idb/blank"
flow_file "$case_dir/flow.json" "$I207FLOW" '{ "do": "hideKeyboard" }' "$I207WHEN"
run_ibg "$case_dir/flow.json"
begin "iOS: an action after launch ends the still-drawing round - a blank read after it is as before"
has out.txt "at or after this flow's first action: not relaunched here"
verdict

# A read slower than a second is a busy app: no more reads in the round.
ibg_case launch-slow-read
tree "$case_dir/idb/desc-1.json" "$IEXAPP" "$I3"; : > "$case_dir/idb/blank"; printf '1.2' > "$case_dir/idb/slow-2"
flow_file "$case_dir/flow.json" "$I207FLOW" "$I207WHEN"
run_ibg "$case_dir/flow.json"
begin "iOS: a read in the round that takes longer than a second ends the round"
status_is 1; ilaunches_are 1; [ "$(cat "$case_dir/idb/describes" 2>/dev/null)" -le 3 ] || no "the screen was read $(cat "$case_dir/idb/describes") times, wanted at most 3"
verdict

# ── #213: where a flow's time goes, by kind ──────────────────────────────────
# Reads had their line; the rest of a step had none. Every action, the point
# read before an iOS tap, a fixed pause and the parse of a tree is now counted
# under one kind, and the flow ends with the totals: a log line and properties
# in the JUnit file. The fakes take as long as a case tells them to, so a total
# is checked against a floor it cannot reach without the time being counted.
# prop <name> - a property of res/flow.xml, nothing when it is not there.
prop(){ "$PY3" - "$case_dir/res/flow.xml" "$1" <<'PY' 2>/dev/null
import sys, xml.etree.ElementTree as E
for p in E.parse(sys.argv[1]).iter("property"):
    if p.get("name") == sys.argv[2]: print(p.get("value"))
PY
}
# at_least <name> <ms> / under <name> <ms> - the property against a bound.
at_least(){ local v; v="$(prop "$1")"; case "$v" in ''|*[!0-9]*) no "$1 is '$v', not a number of ms"; return;; esac
  [ "$v" -ge "$2" ] || no "$1 is $v ms, wanted at least $2"; }
under(){ local v; v="$(prop "$1")"; case "$v" in ''|*[!0-9]*) no "$1 is '$v', not a number of ms"; return;; esac
  [ "$v" -lt "$2" ] || no "$1 is $v ms, wanted under $2"; }
# kinds_add_up - all six on the flow, and together the flow's own time.
kinds_add_up(){ "$PY3" - "$case_dir/res/flow.xml" <<'PY' || no "the six times are not all there, or do not add up to the flow's time"
import sys, xml.etree.ElementTree as E
r = E.parse(sys.argv[1]).getroot(); s = r.find("testsuite")
p = dict((x.get("name"), x.get("value")) for x in s.iter("property"))
k = ["time-" + n for n in ("read", "action", "point", "lookup", "pause", "other")]
if not all(n in p and p[n].isdigit() for n in k): sys.exit(1)
if abs(sum(int(p[n]) for n in k) - int(float(s.get("time")) * 1000)) > 1: sys.exit(1)
PY
}

dev_case time-tap
screen "$case_dir/adb/dump-1.xml" "$(node Button go Go)"; printf '0.6' > "$case_dir/adb/tap-delay"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_flow "$case_dir/flow.json"
begin "time by kind, Android: a slow tap is counted as an action, said, and in the JUnit file"
status_is 0; fake_used; has out.txt "· tap adb "; at_least time-action 600; kinds_add_up; xml_valid res/flow.xml
has out.txt "time by kind: read "
verdict

ios_case time-itap
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"; ipoint go 100 300 200 100
printf '0.6' > "$case_dir/idb/tap-delay"; printf '0.4' > "$case_dir/idb/point-delay"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "time by kind, iOS: the tap is an action, the point read before it is a point, each once"
status_is 0; count_is idb/log "ui tap " 1; has out.txt "· tap idb "; at_least time-action 600; under time-action 1000
at_least time-point 400; under time-point 800; kinds_add_up; xml_valid res/flow.xml
verdict

# The parse is timed from the tree in hand: a slow read is not counted again.
dev_case time-lookup
screen "$case_dir/adb/dump-1.xml" "$(node Button go Go)"; printf '0.6' > "$case_dir/adb/dump-delay"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_flow "$case_dir/flow.json"
begin "time by kind, Android: a slow read is a read, and not a lookup as well"
status_is 0; at_least time-read 600; under time-lookup 500; kinds_add_up
verdict

ios_case time-ilookup
tree "$case_dir/idb/desc-1.json" "$(ibutton go)"; ipoint go 100 300 200 100; printf '0.6' > "$case_dir/idb/slow"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "time by kind, iOS: a slow read is a read, and not a lookup as well"
status_is 0; at_least time-read 600; under time-lookup 500; kinds_add_up
verdict

# Text: one line a step, with the number of commands and never the characters.
dev_case time-type
screen "$case_dir/adb/dump-1.xml" "$(field email true 100,500,900,600)"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_flow "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "time by kind, Android: type says one text line with its three bursts, and not the text"
status_is 0; typed_is "$VALUE"; ilines_are 1 "· text adb "; has out.txt ", 3 command(s)"
grep -F "· text " "$case_dir/out.txt" | grep -qF "synthetic" && no "the text line holds what was typed"
kinds_add_up
verdict

ios_case time-itype
tree "$case_dir/idb/desc-1.json" "$(itext email 200)"
flow_file "$case_dir/flow.json" '{ "do": "type", "value": "${TEST_VALUE}" }'
run_ios "$case_dir/flow.json" TEST_VALUE="$VALUE"
begin "time by kind, iOS: one text line for 22 keys, the pause after each key counted and not said"
status_is 0; ityped_is "$VALUE"; bursts_are 22; ilines_are 1 "· text idb "; has out.txt ", 22 command(s)"
grep -F "· text " "$case_dir/out.txt" | grep -qF "synthetic" && no "the text line holds what was typed"
ilines_are 0 "· pause type "; at_least time-pause 2640; kinds_add_up
verdict

dev_case time-wait
screen "$case_dir/adb/dump-1.xml" "$(node Button go Go)"
flow_file "$case_dir/flow.json" '{ "do": "wait", "value": "1" }'
run_flow "$case_dir/flow.json"
begin "time by kind: a wait step is a pause, said with its reason"
status_is 0; has out.txt "· pause wait "; at_least time-pause 1000; under time-action 1; kinds_add_up
verdict

# A lookup is counted: on a tree of 6000 elements the parse takes milliseconds
# on any machine, and a case whose lookup was never timed reads 0.
BIGFILL="$("$PY3" -c 'print("".join("<node index=\"0\" text=\"line %05d of a long list\" resource-id=\"\" class=\"android.widget.TextView\" package=\"com.example\" content-desc=\"\" bounds=\"[0,0][10,10]\" />" % i for i in range(6000)))')"
dev_case time-lookup-big
screen "$case_dir/adb/dump-1.xml" "$(node Button go Go)" "$BIGFILL"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "go" }'
run_flow "$case_dir/flow.json"
begin "time by kind, Android: the parse of a big tree is counted as a lookup"
status_is 0; at_least time-lookup 1; kinds_add_up
verdict

ios_case time-ilookup-big
ibig "$case_dir/idb/desc-1.json" 6000 "$(ibutton go)"
flow_file "$case_dir/flow.json" '{ "do": "assertId", "value": "go" }'
run_ios "$case_dir/flow.json"
begin "time by kind, iOS: the parse of a big tree is counted as a lookup"
status_is 0; at_least time-lookup 1; kinds_add_up
verdict

# A search's swipes: each an action once, with the lines of a search as they were.
dev_case time-swipe
screen "$case_dir/adb/dump-1.xml" "$(dlist A)"
screen "$case_dir/adb/dump-2.xml" "$(dlist B)"
screen "$case_dir/adb/dump-3.xml" "$(dlist C Target 1100)"
printf '0.3' > "$case_dir/adb/swipe-delay"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_flow "$case_dir/flow.json"
begin "time by kind, Android: two swipes of a search are two actions, and its lines keep their form"
status_is 0; count_is adb/log "input swipe" 2; at_least time-action 600; under time-action 1200
[ "$(grep -cE '^  · swipe adb [0-9]+ ms$' "$case_dir/out.txt")" = 2 ] || no "not two swipe lines in their old form"
grep -qE '^  · search 2 swipes [0-9]+ ms$' "$case_dir/out.txt" || no "no search line in its old form"
kinds_add_up
verdict

ios_case time-iswipe
tree "$case_dir/idb/desc-1.json" '{"type":"ScrollView","role_description":"scroll view","AXLabel":"","frame":{"x":0,"y":100,"width":402,"height":700}}' \
  '{"type":"StaticText","role_description":"text","AXLabel":"Row 1","frame":{"x":20,"y":200,"width":300,"height":40}}' \
  '{"type":"StaticText","role_description":"text","AXLabel":"Row 2","frame":{"x":20,"y":600,"width":300,"height":40}}'
tree "$case_dir/idb/desc-2.json" '{"type":"ScrollView","role_description":"scroll view","AXLabel":"","frame":{"x":0,"y":100,"width":402,"height":700}}' \
  '{"type":"StaticText","role_description":"text","AXLabel":"Target","frame":{"x":20,"y":400,"width":300,"height":40}}'
printf '0.6' > "$case_dir/idb/swipe-delay"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_ios "$case_dir/flow.json"
begin "time by kind, iOS: the swipe of a search is one action, and its lines keep their form"
status_is 0; count_is idb/log "ui swipe" 1; at_least time-action 600; under time-action 1200
[ "$(grep -cE '^  · swipe idb [0-9]+ ms$' "$case_dir/out.txt")" = 1 ] || no "not one swipe line in its old form"
grep -qE '^  · search 1 swipes [0-9]+ ms$' "$case_dir/out.txt" || no "no search line in its old form"
kinds_add_up
verdict

# The helper's full read of the tree is a read: time-read is the ms of every
# read line and of the full tree line, so a full read left out of the totals
# shows as a gap between the log and the property.
helper_case time-helper-read
: > "$case_dir/adb/running"
helper_screen "$case_dir/adb/helper-1.xml" "$(hlist @1)"
helper_screen "$case_dir/adb/helper-2.xml" "$(hlist @9)"
helper_screen "$case_dir/adb/helper-3.xml" "$(hlist @17 Target 1100)"
flow_file "$case_dir/flow.json" '{ "do": "scrollToText", "value": "Target" }'
run_helper flow "$case_dir/flow.json"
begin "time by kind, helper: the full read of the tree is counted as a read"
status_is 0; count_is out.txt "· full tree " 1
"$PY3" - "$case_dir/out.txt" "$(prop time-read)" <<'PY' || no "time-read is not the sum of the read and full tree lines"
import re, sys
t = 0
for l in open(sys.argv[1]):
    m = re.match(r"  · (?:read|full tree) .*?(\d+) ms$", l.rstrip("\n"))
    if m: t += int(m.group(1))
sys.exit(0 if t > 0 and str(t) == sys.argv[2] else 1)
PY
kinds_add_up
verdict; helper_done

# The lines that were there keep their words: a reader of old logs and of new
# ones counts them the same way.
dev_case time-lines-kept
screen "$case_dir/adb/dump-1.xml" "$(node Button go Go)"
flow_file "$case_dir/flow.json" '{ "do": "tapId", "value": "go" }'
run_flow "$case_dir/flow.json"
begin "time by kind: the read line is as it was"
status_is 0; grep -qE '^  · read dump [0-9]+ ms$' "$case_dir/out.txt" || no "no read line in its old form"
kinds_add_up
verdict

# ── the number next to some words: assertNumber (#50) ───────────────────────
# nnode <text> <y> [desc] - a label 1080 wide and 100 high at y.
nnode(){ printf '<node index="0" text="%s" resource-id="" class="android.widget.TextView" package="com.example" content-desc="%s" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[0,%d][1080,%d]" />' \
  "$1" "${3:-}" "$2" "$(( $2 + 100 ))"; }
N_STATS="$(nnode 'Progress 150%' 100)$(nnode 'Steps 7,900' 300)$(nnode 'Floors 12' 500)$(nnode 'Weight 72.5 kg' 700)"

dev_case num-pass
screen "$case_dir/adb/dump-1.xml" "$(sroot "$N_STATS")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Progress", "op": "lessThan", "number": 200 }' \
  '{ "do": "assertNumber", "value": "Progress", "op": "greaterThan", "number": 100 }' \
  '{ "do": "assertNumber", "value": "Progress", "op": "equals", "number": 150 }' \
  '{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": "2%" }' \
  '{ "do": "assertNumber", "value": "Floors", "equals": 10, "tolerance": 2 }' \
  '{ "do": "assertNumber", "value": "Weight", "between": [30, 300] }' \
  '{ "do": "assertNumber", "value": "Floors", "between": [12, 12] }'
run_flow "$case_dir/flow.json"
begin "assertNumber: every shape passes, and the line says what was read"
status_is 0; fake_used
has out.txt "assertNumber: Progress: read 150, expected less than 200 - the element reads 'Progress 150%'"
has out.txt "assertNumber: Progress: read 150, expected more than 100"
has out.txt "assertNumber: Progress: read 150, expected 150 -"
has out.txt "assertNumber: Steps: read 7900, expected 8000 ±2% - the element reads 'Steps 7,900'"
has out.txt "assertNumber: Floors: read 12, expected 10 ±2 -"
has out.txt "assertNumber: Weight: read 72.5, expected between 30 and 300 - the element reads 'Weight 72.5 kg'"
has out.txt "assertNumber: Floors: read 12, expected between 12 and 12"
verdict

# One step a flow: the first that fails ends it. Each line is the step, then
# the words of the failure.
while IFS='|' read -r n stp words; do
  dev_case "num-fail-$n"
  screen "$case_dir/adb/dump-1.xml" "$(sroot "$N_STATS")"
  flow_file "$case_dir/flow.json" "$stp"
  run_flow "$case_dir/flow.json"
  begin "assertNumber fails ($n), with the number read on the console and in the report"
  status_is 1; has out.txt "assertNumber FAILED: $words"; has res/flow.xml "$words"
  verdict
done <<'CASES'
less|{ "do": "assertNumber", "value": "Progress", "op": "lessThan", "number": 150 }|Progress: read 150, expected less than 150 - the element reads 'Progress 150%'
greater|{ "do": "assertNumber", "value": "Progress", "op": "greaterThan", "number": 150 }|Progress: read 150, expected more than 150
equals|{ "do": "assertNumber", "value": "Progress", "op": "equals", "number": 151 }|Progress: read 150, expected 151
share|{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": "1%" }|Steps: read 7900, expected 8000 ±1%
abs|{ "do": "assertNumber", "value": "Floors", "equals": 10, "tolerance": 1.5 }|Floors: read 12, expected 10 ±1.5
bare|{ "do": "assertNumber", "value": "Steps", "equals": 7901 }|Steps: read 7900, expected 7901
above|{ "do": "assertNumber", "value": "Weight", "between": [30, 72] }|Weight: read 72.5, expected between 30 and 72
below|{ "do": "assertNumber", "value": "Weight", "between": [72.6, 300] }|Weight: read 72.5, expected between 72.6 and 300
CASES

# The formats one routine reads on both platforms. The no-break space comes as
# the dump writes it, a raw character, and the lookup keeps it: it groups
# thousands, an ordinary space does not.
NBSP="$(printf '\302\240')"; RSQ="$(printf '\342\200\231')"
dev_case num-formats
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode "Steps 2${NBSP}848" 100)$(nnode 'Calories 1,234' 200)$(nnode 'Distance 1.4 mi' 300)$(nnode 'Speed 60 km/h' 400)$(nnode 'Split 12/20' 500)$(nnode 'Total 1.234,5' 600)$(nnode 'Ratio 12,5' 700)$(nnode 'Sum 1,234,567.25' 800)$(nnode 'Delta -3 today' 900)$(nnode 'Route A-7 open' 1000)$(nnode 'Day 3: 2,848 steps' 1100)$(nnode 'Vol 0,125 l' 1200)$(nnode 'Dose .5 ml' 1300)$(nnode 'Lakh 12,34,567' 1400)$(nnode 'Sets 3 100 kg' 1500)$(nnode "Units 1${RSQ}234" 1600)$(nnode 'Long 1000,500' 1700)")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Steps", "equals": 2848 }' \
  '{ "do": "assertNumber", "value": "Calories", "equals": 1234 }' \
  '{ "do": "assertNumber", "value": "Distance", "equals": 1.4 }' \
  '{ "do": "assertNumber", "value": "Speed", "equals": 60 }' \
  '{ "do": "assertNumber", "value": "Split", "equals": 12 }' \
  '{ "do": "assertNumber", "value": "Total", "equals": 1234.5 }' \
  '{ "do": "assertNumber", "value": "Ratio", "equals": 12.5 }' \
  '{ "do": "assertNumber", "value": "Sum", "equals": 1234567.25 }' \
  '{ "do": "assertNumber", "value": "Delta", "op": "lessThan", "number": 0 }' \
  '{ "do": "assertNumber", "value": "Route A", "equals": 7 }' \
  '{ "do": "assertNumber", "value": "Day 3", "equals": 2848 }' \
  '{ "do": "assertNumber", "value": "Vol", "op": "lessThan", "number": 1 }' \
  '{ "do": "assertNumber", "value": "Dose", "equals": 0.5 }' \
  '{ "do": "assertNumber", "value": "Lakh", "equals": 1234567 }' \
  '{ "do": "assertNumber", "value": "Sets", "equals": 3 }' \
  '{ "do": "assertNumber", "value": "Units", "equals": 1234 }' \
  '{ "do": "assertNumber", "value": "Long", "equals": 1000.5 }'
run_flow "$case_dir/flow.json"
begin "assertNumber: thousands, fractions, units, signs, and what a plain space does not group"
status_is 0
has out.txt "Steps: read 2848, expected 2848 - the element reads 'Steps 2${NBSP}848'"
has out.txt "Calories: read 1234, expected 1234"
has out.txt "Distance: read 1.4, expected 1.4"
has out.txt "Speed: read 60, expected 60"
has out.txt "Split: read 12, expected 12"
has out.txt "Total: read 1234.5, expected 1234.5"
has out.txt "Ratio: read 12.5, expected 12.5"
has out.txt "Sum: read 1234567.25, expected 1234567.25"
has out.txt "Delta: read -3, expected less than 0"
has out.txt "Route A: read 7, expected 7"
has out.txt "Day 3: read 2848, expected 2848"
has out.txt "Vol: read 0.125, expected less than 1"
has out.txt "Dose: read 0.5, expected 0.5"
has out.txt "Lakh: read 1234567, expected 1234567"
has out.txt "Sets: read 3, expected 3 - the element reads 'Sets 3 100 kg'"
has out.txt "Units: read 1234, expected 1234"
has out.txt "Long: read 1000.5, expected 1000.5"
verdict

# The number nearest the words, not the first in the text: a merged label
# carries other figures, and the first of them passed for the one asked about.
dev_case num-nearest
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode 'Rate 72, Steps 2,848' 100)$(nnode 'Walk 5 · Floors 900' 300)$(nnode '1,500 Laps · 3 km' 500)$(nnode '5 Rounds 7' 700)")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Steps", "equals": 2848 }' \
  '{ "do": "assertNumber", "value": "Floors", "equals": 900 }' \
  '{ "do": "assertNumber", "value": "Laps", "equals": 1500 }' \
  '{ "do": "assertNumber", "value": "Rounds", "equals": 7 }'
run_flow "$case_dir/flow.json"
begin "assertNumber: the number nearest the words, before or after them, the one after on a tie"
status_is 0
has out.txt "Steps: read 2848, expected 2848"
has out.txt "Floors: read 900, expected 900"
has out.txt "Laps: read 1500, expected 1500"
has out.txt "Rounds: read 7, expected 7"
verdict

# Labels in a row: a colon after the words belongs to them, so "Max: 180" is
# read after "Max", not the 60 a space before it; a line break between two
# labels folds into a space the same way. Words joined by a no-break space are
# found, and a run of points before a digit is not a decimal point.
dev_case num-labels
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode 'Min: 60 Max: 180' 100)$(nnode 'Laps: 2,848&#10;Floors: 12' 300)$(nnode "Goal 8${NBSP}000 Walk${NBSP}today 2${NBSP}848" 500)$(nnode 'Retry in...5 s' 700)")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Min", "equals": 60 }' \
  '{ "do": "assertNumber", "value": "Floors", "equals": 12 }' \
  '{ "do": "assertNumber", "value": "Walk today", "equals": 2848 }' \
  '{ "do": "assertNumber", "value": "Retry", "equals": 5 }' \
  '{ "do": "assertNumber", "value": "Max", "between": [0, 100] }'
run_flow "$case_dir/flow.json"
begin "assertNumber: labels in a row, words with a no-break space, points before a digit"
status_is 1
has out.txt "assertNumber: Min: read 60, expected 60"
has out.txt "assertNumber: Floors: read 12, expected 12 - the element reads 'Laps: 2,848 Floors: 12'"
has out.txt "assertNumber: Walk today: read 2848, expected 2848"
has out.txt "assertNumber: Retry: read 5, expected 5"
has out.txt "assertNumber FAILED: Max: read 180, expected between 0 and 100 - the element reads 'Min: 60 Max: 180'"
verdict

# The other field is named only when it holds a number apart from the words.
dev_case num-other-same
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode 'Day 3' 100 'Day 3')")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Day 3", "equals": 3 }'
run_flow "$case_dir/flow.json"
begin "assertNumber: a number only inside the words is no number, in either field"
status_is 1
has out.txt "assertNumber FAILED: 'Day 3' is on the screen with no number beside it - the element reads 'Day 3'"
lacks out.txt "its content-desc reads"
verdict

# The edge of a tolerance, a negative expected number, a share of 0, and
# "op": "equals" with a tolerance.
dev_case num-tolerance
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode 'Steps 7,840' 100)$(nnode 'Delta -12' 300)$(nnode 'Zero 0' 500)")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": "2%" }' \
  '{ "do": "assertNumber", "value": "Delta", "equals": -10, "tolerance": "20%" }' \
  '{ "do": "assertNumber", "value": "Zero", "equals": 0, "tolerance": "2%" }' \
  '{ "do": "assertNumber", "value": "Steps", "op": "equals", "number": 7850, "tolerance": 10 }'
run_flow "$case_dir/flow.json"
begin "assertNumber: a tolerance includes its edge, works below 0, and goes with op equals"
status_is 0
has out.txt "Steps: read 7840, expected 8000 ±2%"
has out.txt "Delta: read -12, expected -10 ±20%"
has out.txt "Zero: read 0, expected 0 ±2%"
has out.txt "Steps: read 7840, expected 7850 ±10"
verdict

while IFS='|' read -r n txt stp words; do
  dev_case "num-edge-$n"
  screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode "$txt" 100)")"
  flow_file "$case_dir/flow.json" "$stp"
  run_flow "$case_dir/flow.json"
  begin "assertNumber fails just past the edge, or on a label with no value ($n)"
  status_is 1; has out.txt "assertNumber FAILED: $words"
  verdict
done <<'CASES'
share|Steps 7,839.99|{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": "2%" }|Steps: read 7839.99, expected 8000 ±2%
zero|Zero 0.01|{ "do": "assertNumber", "value": "Zero", "equals": 0, "tolerance": "2%" }|Zero: read 0.01, expected 0 ±2%
label with no value|Rate: -- Steps: 2,848|{ "do": "assertNumber", "value": "Rate", "op": "lessThan", "number": 10000 }|'Rate' is on the screen with no number beside it - the element reads 'Rate: -- Steps: 2,848'
label written with its colon|Rate: -- Steps: 2,848|{ "do": "assertNumber", "value": "Rate:", "op": "lessThan", "number": 10000 }|'Rate:' is on the screen with no number beside it
last label with no value|Steps: 2,848 Floors: --|{ "do": "assertNumber", "value": "Floors", "op": "lessThan", "number": 10000 }|'Floors' is on the screen with no number beside it
CASES

dev_case num-none
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode 'Steps' 100)$(nnode 'Floors' 300)")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Steps", "op": "lessThan", "number": 10 }'
run_flow "$case_dir/flow.json"
begin "assertNumber: a field with no number fails by name, not as a number out of range"
status_is 1
has out.txt "assertNumber FAILED: 'Steps' is on the screen with no number beside it - the element reads 'Steps'"
lacks out.txt "expected less than"
verdict

# The words in one field and the number in another: not read, said by name,
# with the field that holds the number - the step reads the number next to the
# words, and a value apart from them is a different ask.
dev_case num-other-field
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode 'Steps' 100 '2,848')")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Steps", "equals": 2848 }'
run_flow "$case_dir/flow.json"
begin "assertNumber: words in the text and the number in the content-desc fail by name, naming the other field"
status_is 1
has out.txt "assertNumber FAILED: 'Steps' is on the screen with no number beside it - the element reads 'Steps' - its content-desc reads '2,848', a number apart from the words, which this step does not read"
verdict

dev_case num-heading
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode 'Steps' 100)$(nnode 'Steps today 2,848' 300)")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "steps", "equals": 2848 }' \
  '{ "do": "assertNumber", "value": "Sleep", "equals": 8 }'
run_flow "$case_dir/flow.json"
begin "assertNumber: the row with the number wins over a heading above it; words not on the screen fail as missing"
status_is 1
has out.txt "assertNumber: steps: read 2848, expected 2848 - the element reads 'Steps today 2,848'"
has out.txt "assertNumber FAILED: 'Sleep' not on screen"
verdict

dev_case num-desc
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(nnode '' 100 'Battery, 72 percent')")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Battery", "op": "greaterThan", "number": 20 }'
run_flow "$case_dir/flow.json"
begin "assertNumber: the number is read in the content-desc the words are in"
status_is 0; has out.txt "Battery: read 72, expected more than 20 - the element reads 'Battery, 72 percent'"
verdict

dev_case num-in-index
screen "$case_dir/adb/dump-1.xml" "$(sroot "$(xnode card-a "" 0 100 1080 300)$(nnode 'Score 10' 120)$(xnode card-b "" 0 400 1080 600)$(nnode 'Score 20' 420)")"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Score", "in": "card-b", "equals": 20 }' \
  '{ "do": "assertNumber", "value": "Score", "index": 0, "equals": 10 }' \
  '{ "do": "assertNumber", "value": "Score", "index": 1, "equals": 20 }' \
  '{ "do": "assertNumber", "value": "Score", "index": 2, "equals": 20 }'
run_flow "$case_dir/flow.json"
begin "assertNumber: \"in\" and \"index\" pick the element as assertText does"
status_is 1
has out.txt "assertNumber: Score: read 20, expected 20 - the element reads 'Score 20'"
has out.txt "assertNumber: Score: read 10, expected 10 - the element reads 'Score 10'"
ilines_are 2 "assertNumber: Score: read 20, expected 20"
has out.txt "assertNumber FAILED: index 2 is out of range: 2 elements match 'Score'"
verdict

dev_case num-cli
screen "$case_dir/adb/dump-1.xml" "$(sroot "$N_STATS")"
env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
  FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" assert-number Steps equals 8000 2% > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "assert-number by hand"
status_is 0; has out.txt "assertNumber: Steps: read 7900, expected 8000 ±2%"
verdict

# The platform from the config, as every command that reads the screen takes it.
dev_case num-cli-config
screen "$case_dir/adb/dump-1.xml" "$(sroot "$N_STATS")"
printf '%s' '{"platform":"android","variants":{"app":{"platform":"android","package":"com.example"}}}' > "$case_dir/cfg.json"
env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_PLATFORM ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_CONFIG="$case_dir/cfg.json" YUKTI_HELPER=0 \
  FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" assert-number Steps equals 8000 2% > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "assert-number by hand: the platform comes from the config when YUKTI_PLATFORM is not set"
status_is 0; fake_used; has out.txt "assertNumber: Steps: read 7900, expected 8000 ±2%"
verdict

dev_case num-cli-bad
env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
  FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" assert-number Steps about 8000 > "$case_dir/out" 2>&1
run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
begin "assert-number by hand: a comparison it cannot read stops before the screen is read"
status_is 1; has out.txt "assertNumber: 'about 8000' is not a comparison"
[ ! -s "$case_dir/adb/log" ] || no "the fake adb was called"
verdict

while IFS='|' read -r n args words; do
  dev_case "num-cli-refused-$n"
  env -u ANDROID_SDK_ROOT -u YUKTI_VARIANT -u YUKTI_CONFIG ANDROID_HOME="$ROOT/tests/fake-sdk" YUKTI_PLATFORM=android YUKTI_HELPER=0 \
    FAKE_ADB_DIR="$case_dir/adb" TMPDIR="$case_dir/tmp" "$YUKTI" assert-number Steps $args > "$case_dir/out" 2>&1
  run_status=$?; sed $'s/\033\\[[0-9;]*m//g' "$case_dir/out" > "$case_dir/out.txt"
  begin "assert-number by hand refuses $n"
  status_is 1; has out.txt "$words"; lacks out.txt "Traceback"
  [ ! -s "$case_dir/adb/log" ] || no "the fake adb was called"
  verdict
done <<'CASES'
a huge number|equals 1e1000000 5|'equals 1e1000000 5' is not a comparison
a tolerance on lessThan|lessThan 9000 1|'lessThan 9000 1' is not a comparison - a tolerance goes with equals
digits of another script|equals 5 ٣|'equals 5 ٣' is not a comparison
between reversed|between 9 1|'between 9 1' is not a comparison - the lowest number comes first
CASES

# iOS: the same words, the number read in AXLabel or AXValue - written from
# the idb output the other iOS cases use, not run on a simulator (#87).
# inum <label> <value> <x,y,w,h> - a text element.
inum(){ printf '{"type":"StaticText","role_description":"text","AXLabel":"%s","AXValue":"%s","frame":{"x":%s,"y":%s,"width":%s,"height":%s}}' "$1" "$2" $(printf '%s' "$3" | tr , ' '); }
ios_case ios-num
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(inum 'Steps' '' 20,100,360,40)" "$(inum 'Steps 7,900' '' 20,200,360,40)" \
  "$(inum '' 'Progress 150%' 20,300,360,40)" "$(inum 'Floors' '' 20,400,360,40)"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": "2%" }' \
  '{ "do": "assertNumber", "value": "Progress", "op": "lessThan", "number": 200 }' \
  '{ "do": "assertNumber", "value": "Floors", "op": "lessThan", "number": 200 }'
run_ios "$case_dir/flow.json"
begin "assertNumber on iOS: the label or value with the number, and a field with none fails by name"
status_is 1
has out.txt "assertNumber: Steps: read 7900, expected 8000 ±2% - the element reads 'Steps 7,900'"
has out.txt "assertNumber: Progress: read 150, expected less than 200 - the element reads 'Progress 150%'"
has out.txt "assertNumber FAILED: 'Floors' is on the screen with no number beside it - the element reads 'Floors'"
verdict

ios_case ios-num-fail
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(inum 'Weight 301 kg' '' 20,100,360,40)"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Weight", "between": [30, 300] }'
run_ios "$case_dir/flow.json"
begin "assertNumber on iOS: out of range, with the number read"
status_is 1; has out.txt "assertNumber FAILED: Weight: read 301, expected between 30 and 300"
verdict

# iOS, the same keys: "index", "in" by accessibility identifier, and the
# number in AXValue while the words are in AXLabel, named in the failure.
# inbox <id> <x,y,w,h> - an element with an identifier and no text.
inbox(){ printf '{"type":"Other","role_description":"group","AXUniqueId":"%s","AXLabel":"","frame":{"x":%s,"y":%s,"width":%s,"height":%s}}' "$1" $(printf '%s' "$2" | tr , ' '); }
ios_case ios-num-keys
tree "$case_dir/idb/desc-1.json" "$IAPP" "$(inbox card-a 0,80,402,100)" "$(inum 'Score 10' '' 20,100,360,40)" \
  "$(inbox card-b 0,280,402,100)" "$(inum 'Score 20' '' 20,300,360,40)" "$(inum 'Steps' '2,848' 20,500,360,40)"
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Score", "in": "card-b", "equals": 20 }' \
  '{ "do": "assertNumber", "value": "Score", "index": 0, "equals": 10 }' \
  '{ "do": "assertNumber", "value": "Steps", "equals": 2848 }'
run_ios "$case_dir/flow.json"
begin "assertNumber on iOS: in and index, and the number in AXValue named when the words are in AXLabel"
status_is 1
has out.txt "assertNumber: Score: read 20, expected 20 - the element reads 'Score 20'"
has out.txt "assertNumber: Score: read 10, expected 10 - the element reads 'Score 10'"
has out.txt "assertNumber FAILED: 'Steps' is on the screen with no number beside it - the element reads 'Steps' - its value reads '2,848', a number apart from the words, which this step does not read"
verdict

new_case num-check
flow_file "$case_dir/flow.json" '{ "do": "assertNumber", "value": "Progress", "op": "lessThan", "number": 200 }' \
  '{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": "2%" }' \
  '{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": 5 }' \
  '{ "do": "assertNumber", "value": "Weight", "between": [30, 300] }' \
  '{ "do": "assertNumber", "value": "Weight", "between": ["${YUKTI_TEST_LOW}", "300"], "in": "card", "index": "1" }' \
  '{ "do": "assertNumber", "value": "Steps", "op": "equals", "number": 8000, "tolerance": 5 }'
expect "check: the four shapes of assertNumber build, op equals with a tolerance, a variable and in/index too" 0 " - 6 steps" \
  env YUKTI_TEST_LOW=30 "$YUKTI" flow --check "$case_dir/flow.json"

# Refused while the flow is read, before anything runs: each line is the step,
# then the words.
while IFS='|' read -r n stp words; do
  new_case "num-check-$n"
  flow_file "$case_dir/flow.json" "$stp"
  expect "check: assertNumber refuses $n" 1 "$words" check "$case_dir/flow.json"
done <<'CASES'
no comparison|{ "do": "assertNumber", "value": "Steps" }|assertNumber needs a comparison - "op" (lessThan, greaterThan or equals) with "number"
two shapes|{ "do": "assertNumber", "value": "Steps", "equals": 8000, "between": [1, 9] }|"equals" and "between" do not go together - assertNumber takes one comparison
op and between|{ "do": "assertNumber", "value": "Steps", "op": "lessThan", "number": 9, "between": [1, 9] }|"op" and "between" do not go together
unknown op|{ "do": "assertNumber", "value": "Steps", "op": "atMost", "number": 9 }|"op" is "atMost" - use lessThan, greaterThan or equals
op without number|{ "do": "assertNumber", "value": "Steps", "op": "lessThan" }|"op" and "number" go together
number without op|{ "do": "assertNumber", "value": "Steps", "number": 9 }|"op" and "number" go together
number with equals|{ "do": "assertNumber", "value": "Steps", "equals": 9, "number": 9 }|"number" goes with "op" - "equals" carries its own number
between of one|{ "do": "assertNumber", "value": "Steps", "between": [30] }|"between" is a list of two numbers
between not a list|{ "do": "assertNumber", "value": "Steps", "between": "30-300" }|"between" is a list of two numbers
between not numbers|{ "do": "assertNumber", "value": "Steps", "between": [30, "lots"] }|"between" is 'lots' - it has to be a number
between reversed|{ "do": "assertNumber", "value": "Steps", "between": [300, 30] }|"between" is [300, 30] - the lowest number comes first
number a word|{ "do": "assertNumber", "value": "Steps", "op": "lessThan", "number": "ten" }|"number" is 'ten' - it has to be a number
number a boolean|{ "do": "assertNumber", "value": "Steps", "equals": true }|"equals" is true - it has to be a number
tolerance a word|{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": "2 pct" }|"tolerance" is '2 pct' - a number (5: as far as 5 either way of the expected one) or a share
tolerance below 0|{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": -5 }|"tolerance" is -5 - it cannot be below 0
share below 0|{ "do": "assertNumber", "value": "Steps", "equals": 8000, "tolerance": "-2%" }|"tolerance" is -2% - it cannot be below 0
tolerance with op|{ "do": "assertNumber", "value": "Steps", "op": "lessThan", "number": 9, "tolerance": 1 }|"tolerance" goes with "equals"
tolerance with between|{ "do": "assertNumber", "value": "Steps", "between": [1, 9], "tolerance": 1 }|"tolerance" goes with "equals"
a match|{ "do": "assertNumber", "value": "Steps", "equals": 9, "match": "contains" }|step 1 'assertNumber' does not take a "match"
a count|{ "do": "assertNumber", "value": "Steps", "equals": 9, "count": 2 }|step 'assertNumber' does not take "count" - only assertCount and assertCountId do
equals elsewhere|{ "do": "assertText", "value": "Steps", "equals": 9 }|step 'assertText' does not take "equals" - only assertNumber does
a timeout|{ "do": "assertNumber", "value": "Steps", "equals": 9, "timeout": 5 }|step 'assertNumber' does not take "timeout", "x" or "y" - it reads the screen once
a point|{ "do": "assertNumber", "value": "Steps", "equals": 9, "x": 10, "y": 10 }|step 'assertNumber' does not take "timeout", "x" or "y"
an empty timeout|{ "do": "assertNumber", "value": "Steps", "equals": 9, "timeout": "" }|step 'assertNumber' does not take "timeout", "x" or "y"
too many digits|{ "do": "assertNumber", "value": "Steps", "equals": 100000000000000000000 }|"equals" is 100000000000000000000 - at most 15 digits either side of the point
long text number|{ "do": "assertNumber", "value": "Steps", "between": [1, "1234567890123456"] }|"between" is '1234567890123456' - it has to be a number, written with a point for a fraction, at most 15 digits either side of it
CASES

# ── a video of the flow (#115), continued: the cases whose helpers are declared
# above - iOS, and a preparation that blocked the flow ───────────────────────
ios_case rec-ios
mkdir -p "$case_dir/xcrun"
tree "$case_dir/idb/desc-1.json" "$(itext name 100 '"Ada"')"
flow_file "$case_dir/flow.json" '{ "do": "waitForId", "value": "missing", "timeout": 1 }'
run_ios "$case_dir/flow.json" PATH="$ROOT/tests/fake-sdk/xcrun-bin:$ROOT/tests/fake-sdk/stacks-bin:$ROOT/tests/fake-sdk/idb-bin:$PATH" \
  FAKE_XCRUN_DIR="$case_dir/xcrun" YUKTI_RECORD=1 YUKTI_RECORD_WAIT_S=2
begin "video on iOS: simctl gets SIGINT back, finishes the file, and the failed flow keeps it"
status_is 1; has xcrun/log "simctl io FAKE-UDID recordVideo --codec=h264 --force"
file_full res/flow-fail.mp4; has res/flow-fail.mp4 "moov"; has res/flow.xml "video: flow-fail.mp4"
lacks res/flow.xml "did not stop"
verdict

fx_case rec-blocked
fx_flow; answer fresh-account 500 '{"detail": "server error"}'; answer delete-account 200 '{}'
run_fx "$case_dir/flow.json" FX_TOKEN=synthetic-token YUKTI_RECORD=1
fx_end
begin "video: a flow whose preparation blocked it films nothing - none of its steps ran"
status_is 0; lacks adb/log "screenrecord"; file_absent res/flow-fail.mp4
verdict

nf="$(not_found)"; [ -z "$nf" ] || { fail=$((fail + 1)); printf 'FAIL after the last case\n     %s\n' "$nf"; }
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
