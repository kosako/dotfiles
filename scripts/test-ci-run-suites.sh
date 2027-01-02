#!/usr/bin/env bash
set -euo pipefail

# Verify scripts/ci-run-suites.sh (#694) on fake suites: a copy of the
# runner and lib-policy.sh in a fixture scripts/ directory, next to fake
# test-*.sh (the runner runs the suites next to itself). Fail-fast: the
# first failed case stops the suite.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

fixture="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-run-suites-test.XXXXXX")"
# Every sleep of a fake runs for a duration unique to this run (matched
# whole), so one left behind is found and killed (pgrep -f / pkill -f), and
# none of another run is.
sleep_digits="$RANDOM$RANDOM$RANDOM"
sleep_match="^sleep 300[0-9][.]$sleep_digits\$"
cleanup() {
  stop_child_trees
  pkill -KILL -f "$sleep_match" 2>/dev/null || true
  rm -rf "$fixture"
}
on_suite_exit cleanup
trap 'cleanup; trap - INT; kill -INT $$' INT
trap 'cleanup; trap - TERM; kill -TERM $$' TERM

bin="$fixture/scripts"
mkdir -p "$bin" "$fixture/state"
cp "$SCRIPT_DIR/ci-run-suites.sh" "$SCRIPT_DIR/lib-policy.sh" "$bin/"
runner="$bin/ci-run-suites.sh"
st="$fixture/state"

# fake NAME BODY — $bin/NAME, a bash script running BODY. FAKE_STATE is the
# state directory; FAKE_SLEEP is the unique sleep suffix.
fake() {
  printf '#!/usr/bin/env bash\nset -u\n%s\n' "$2" > "$bin/$1"
  chmod +x "$bin/$1"
}
fake test-ok-a.sh 'echo "a out"; echo "a err" >&2; : > "$FAKE_STATE/ran-a"'
fake test-ok-b.sh 'echo "b out"; : > "$FAKE_STATE/ran-b"'
fake test-fail.sh 'echo "fail out"; : > "$FAKE_STATE/ran-fail"; exit 3'
fake test-killed.sh 'echo "before the kill"; kill -KILL $$'
fake test-doctor.sh 'echo "doctor part=${TEST_DOCTOR_PART-unset} policy=${TEST_POLICY_PART-unset}"'
fake test-policy.sh 'echo "policy part=${TEST_POLICY_PART-unset} doctor=${TEST_DOCTOR_PART-unset}"'
fake test-commands.sh 'echo "::endgroup::"; echo "::error::from a log"; printf "no final newline"'
# held-N: note the start, wait for the release (at most 30 s), note the end.
for n in 1 2 3; do
  fake "test-held-$n.sh" ": > \"\$FAKE_STATE/start-$n\"
i=0; while [ ! -e \"\$FAKE_STATE/release\" ] && [ \$i -lt 600 ]; do sleep 0.05; i=\$((i + 1)); done
: > \"\$FAKE_STATE/end-$n\""
done
# trapper: its TERM trap notes it ran and re-raises; it leaves a child in a
# process group of its own (set -m) and waits on another.
fake test-trapper.sh 'trap ": > \"$FAKE_STATE/trapped\"; trap - TERM; kill -TERM \$\$" TERM
set -m; sh -c "sleep 3001.$FAKE_SLEEP" & set +m
sleep "3002.$FAKE_SLEEP" &
: > "$FAKE_STATE/trapper-up"
wait'
# stubborn: ignores TERM, as does its child.
fake test-stubborn.sh 'trap "" TERM
sh -c "trap \"\" TERM; sleep 3003.$FAKE_SLEEP" &
: > "$FAKE_STATE/stubborn-up"
sleep "3004.$FAKE_SLEEP"'
fake test-never.sh ': > "$FAKE_STATE/ran-never"'

# run_runner ARG... — the runner in the foreground; sets out and rc.
run_runner() {
  rc=0
  out="$(FAKE_STATE="$st" FAKE_SLEEP="$sleep_digits" "$runner" "$@" 2>&1 < /dev/null)" || rc=$?
}
reset_state() {
  rm -rf "$st"
  mkdir -p "$st"
}
# group_of SPEC — the lines between SPEC's ::group:: line and its
# ::endgroup::, the stop-commands lines dropped.
group_of() {
  awk -v spec="$1" '
    index($0, "::group::" spec ": ") == 1 { g = 1; next }
    g && /^::endgroup::$/ && !stopped { exit }
    g && /^::stop-commands::/ { stopped = substr($0, 18); next }
    g && stopped != "" && $0 == "::" stopped "::" { stopped = ""; next }
    g' <<< "$out"
}
case_failed() {
  printf '%s\nrc=%s\n' "$out" "$rc" >&2
  fail "test failed: $1"
  exit 1
}

# 1) Every suite passes: exit 0, each log whole in its own group (stdout and
#    stderr), a group title and a summary line with the result and time.
reset_state
run_runner --jobs 2 test-ok-a.sh test-ok-b.sh
if [[ "$rc" -eq 0 && "$(group_of test-ok-a.sh)" == $'a out\na err' && "$(group_of test-ok-b.sh)" == "b out" ]] \
  && grep -Eq '^::group::test-ok-a\.sh: ok, [0-9]+s$' <<< "$out" \
  && grep -Eq '^\[ok\] test-ok-b\.sh: [0-9]+s$' <<< "$out" \
  && [[ "$(grep -c '^::group::' <<< "$out")" -eq 2 && "$(grep -c '^::endgroup::$' <<< "$out")" -eq 2 ]] \
  && ! grep -q 'failed' <<< "$out"; then
  ok "test passed: passing suites -> exit 0, each log in a group of its own, results and times shown"
else
  case_failed "passing suites"
fi

# 2) A failing suite does not stop the others (one at a time, the failure
#    first), a suite a signal ended fails, and both are named.
reset_state
run_runner test-fail.sh test-killed.sh test-ok-a.sh
if [[ "$rc" -eq 1 && -e "$st/ran-fail" && -e "$st/ran-a" ]] \
  && grep -Fxq '[fail] test-fail.sh: failed (exit 3), 0s' <<< "$(sed -E 's/, [0-9]+s$/, 0s/' <<< "$out")" \
  && grep -Fxq '[fail] test-killed.sh: failed (exit 137), 0s' <<< "$(sed -E 's/, [0-9]+s$/, 0s/' <<< "$out")" \
  && grep -Fxq '[fail] failed: test-fail.sh test-killed.sh' <<< "$out" \
  && [[ "$(group_of test-killed.sh)" == "before the kill" ]]; then
  ok "test passed: a failed suite and one a signal ended are named, the rest still run, exit 1"
else
  case_failed "failures"
fi

# 3) At most --jobs at a time, and that many side by side: with 2, two held
#    suites start, the third does not while they are held, and all end once
#    released.
reset_state
FAKE_STATE="$st" "$runner" --jobs 2 test-held-1.sh test-held-2.sh test-held-3.sh > "$fixture/held.out" 2>&1 < /dev/null &
held_pid=$!
for ((t = 0; t < 200; t++)); do
  [[ -e "$st/start-1" && -e "$st/start-2" ]] && break
  sleep 0.05
done
sleep 1
# Both held at once (a runner that ran them one at a time never starts the
# second while the first is held), and the third not yet started.
held_both=0 held_third_early=0
[[ ! -e "$st/start-1" || ! -e "$st/start-2" || -e "$st/end-1" || -e "$st/end-2" ]] || held_both=1
[[ ! -e "$st/start-3" ]] || held_third_early=1
: > "$st/release"
rc=0
wait "$held_pid" || rc=$?
out="$(cat "$fixture/held.out")"
if [[ "$rc" -eq 0 && "$held_both" -eq 1 && "$held_third_early" -eq 0 && -e "$st/end-1" && -e "$st/end-2" && -e "$st/end-3" ]]; then
  ok "test passed: --jobs 2 runs two suites side by side and starts the third only when one ended"
else
  case_failed "--jobs 2 (both held at once: $held_both, third started early: $held_third_early)"
fi

# 4) Parts: SUITE@N sets the suite's part variable only; a suite given
#    whole runs with both part variables unset, whatever the caller set.
reset_state
rc=0
out="$(TEST_DOCTOR_PART=5 TEST_POLICY_PART=5 FAKE_STATE="$st" "$runner" --jobs 2 test-doctor.sh@2 test-policy.sh 2>&1 < /dev/null)" || rc=$?
if [[ "$rc" -eq 0 && "$(group_of test-doctor.sh@2)" == "doctor part=2 policy=unset" \
  && "$(group_of test-policy.sh)" == "policy part=unset doctor=unset" ]]; then
  ok "test passed: SUITE@N sets that suite's part variable only, and a whole suite runs with none set"
else
  case_failed "part variables"
fi

# 5) A log's workflow commands are turned off while it is printed, and a log
#    without a final newline still leaves ::endgroup:: on a line of its own.
reset_state
run_runner test-commands.sh
end_mark="$(sed -n 's/^::stop-commands::\(.*\)$/\1/p' <<< "$out")"
if [[ "$rc" -eq 0 && -n "$end_mark" && "$(group_of test-commands.sh)" == $'::endgroup::\n::error::from a log\nno final newline' ]] \
  && grep -Fxq "::$end_mark::" <<< "$out"; then
  ok "test passed: workflow commands in a log are inert, and a last line without a newline is ended"
else
  case_failed "workflow commands in a log"
fi

# 6) The suites start with SIGINT at its default (a background job of a
#    non-interactive shell would have it ignored, and the INT cases of
#    test-ai-clip need it), in a process group of their own.
gate="$(ci_gate command -v python3)"
if [[ "$gate" == run ]]; then
  fake test-sigint.sh 'exec python3 -I -c "import os, signal; print(signal.getsignal(signal.SIGINT) == signal.default_int_handler, os.getpgrp() == os.getpid())"'
  reset_state
  run_runner test-sigint.sh
  if [[ "$rc" -eq 0 && "$(group_of test-sigint.sh)" == "True True" ]]; then
    ok "test passed: a suite starts with SIGINT at its default, as a process group of its own"
  else
    case_failed "SIGINT disposition and process group"
  fi
elif [[ "$gate" == fail ]]; then
  fail "test failed: python3 is required on CI for the SIGINT case"
  exit 1
else
  warn "skipped the SIGINT case: python3 not found"
fi

# 7) Usage errors: exit 2 before any suite runs.
for usage_case in "" "--jobs 0 test-ok-a.sh" "--jobs" "-x test-ok-a.sh" "test-ok-a.sh test-ok-a.sh" \
  "test-doctor.sh test-doctor.sh@1" "test-doctor.sh@1 test-doctor.sh" "test-ok-a.sh@1" \
  "test-doctor.sh@0" "test-ok-a.sh test-missing.sh" "test-ok-a.sh ./test-ok-b.sh" "test-ok-a.sh lib-policy.sh"; do
  reset_state
  # shellcheck disable=SC2086 # the case is a word list
  run_runner $usage_case
  if [[ "$rc" -eq 2 && ! -e "$st/ran-a" ]] && grep -q '^\[fail\] ci-run-suites\.sh: ' <<< "$out"; then
    ok "test passed: usage error, nothing run: '$usage_case'"
  else
    case_failed "usage error '$usage_case' must exit 2 and run nothing"
  fi
done

# 8) INT and TERM to the runner while suites run: every suite's tree is
#    stopped (a TERM trap re-raising, a child in a group of its own, a suite
#    and a child that ignore TERM), the logs so far and the suites not run
#    are shown, and the runner ends by the signal. The stubborn suite ends
#    by the KILL after kill_tree stopped it (137). A 129 here is the SIGHUP
#    kill_tree itself caused on the macOS runner before #742.
for sig in INT TERM; do
  reset_state
  set -m
  FAKE_STATE="$st" FAKE_SLEEP="$sleep_digits" "$runner" --jobs 2 test-trapper.sh test-stubborn.sh test-never.sh \
    > "$fixture/sig.out" 2>&1 < /dev/null &
  sig_pid=$!
  set +m
  for ((t = 0; t < 200; t++)); do
    [[ -e "$st/trapper-up" && -e "$st/stubborn-up" ]] && break
    sleep 0.05
  done
  kill "-$sig" "$sig_pid"
  rc=0
  # bash 3.2 reports the job the signal ended ("Interrupt: 2") when it
  # reaps it: the expected end here.
  { wait "$sig_pid" || rc=$?; } 2>/dev/null
  left=""
  for ((t = 0; t < 50; t++)); do
    left="$(pgrep -f "$sleep_match" 2>/dev/null | tr '\n' ' ' || true)"
    [[ -n "${left// /}" ]] || break
    sleep 0.1
  done
  out="$(cat "$fixture/sig.out")"
  want_rc=$((128 + $(kill -l "$sig")))
  if [[ "$rc" -eq "$want_rc" && -z "${left// /}" && -e "$st/trapped" && ! -e "$st/ran-never" ]] \
    && grep -Eq "^::group::test-trapper\.sh: stopped by SIG$sig \(exit 143\), [0-9]+s$" <<< "$out" \
    && grep -Eq "^::group::test-stubborn\.sh: stopped by SIG$sig \(exit 137\), [0-9]+s$" <<< "$out" \
    && grep -Fxq '[fail] test-never.sh: not run' <<< "$out"; then
    ok "test passed: SIG$sig to the runner stops every suite's tree, shows the logs, and ends it by the signal ($rc)"
  else
    printf 'left: %s\n' "${left:-none}" >&2
    pkill -KILL -f "$sleep_match" 2>/dev/null || true
    case_failed "SIG$sig to the runner (want exit $want_rc)"
  fi
done

# stall_run SUITE... — run the runner on SUITE... (at most $stall_jobs at a
# time, with PATH=$stall_path) with its output into a FIFO whose read end is
# held open and never read, send it INT once every file named in
# $stall_ready is in the state dir (test-loud.sh's loud-done by default) and
# the runner prints test-loud.sh's 1 MiB log (its cat, blocked once the pipe
# is full, is there),
# wait up to $stall_wait tenths of a second for the held suites, if any (a
# process matching $stall_held_re), to be stopped while the output is still
# not read, then read the output. Sets rc, out, held_left (a held suite still
# running after the wait) and left (a writer or log print of the runner left
# behind). A file named in $stall_env is sourced by the runner's bash as it
# starts (BASH_ENV). The stall_* settings are reset to their defaults after
# each run.
# fifo_full FIFO — a non-blocking write of one newline to FIFO fails with
# EAGAIN: the pipe is full. A newline it does write is one more line break in
# the output. Needs python3 (have_python3).
have_python3=0
if command -v python3 > /dev/null 2>&1; then
  have_python3=1
fi
fifo_full() {
  python3 -I -c 'import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK)
try:
    os.write(fd, b"\n")
except BlockingIOError:
    sys.exit(0)
sys.exit(1)' "$1"
}
fake test-loud.sh 'head -c 1048576 /dev/zero | tr "\0" x; : > "$FAKE_STATE/loud-done"'
fake test-held-sleep.sh ': > "$FAKE_STATE/held-up"; exec sleep "3005.$FAKE_SLEEP"'
stall_defaults() {
  stall_jobs=2 stall_path="$PATH" stall_wait=100 stall_ready="loud-done" stall_env=""
  stall_held_re="^sleep 3005[.]$sleep_digits\$"
}
# stall_is_ready — every file named in $stall_ready is in the state dir.
stall_is_ready() {
  local f
  for f in $stall_ready; do
    [[ -e "$st/$f" ]] || return 1
  done
}
stall_defaults
stall_run() {
  local hold_pid stall_pid drain_pid t cat_pid=""
  reset_state
  rm -rf "$fixture/rtmp" "$fixture/out.fifo"
  mkdir -p "$fixture/rtmp"
  mkfifo "$fixture/out.fifo"
  # shellcheck disable=SC2217 # the read end is held open and never read, on purpose
  sleep "3009.$sleep_digits" < "$fixture/out.fifo" &
  hold_pid=$!
  set -m
  PATH="$stall_path" BASH_ENV="$stall_env" TMPDIR="$fixture/rtmp" FAKE_STATE="$st" FAKE_SLEEP="$sleep_digits" \
    "$runner" --jobs "$stall_jobs" "$@" \
    > "$fixture/out.fifo" 2>&1 < /dev/null &
  stall_pid=$!
  set +m
  # The INT goes once the runner prints test-loud.sh's log: its cat, a child
  # of the runner, is there, and with python3 the FIFO is full (fifo_full;
  # the 1 MiB log fills it, and the cat stays until the output is read).
  # stall_full tells whether the full pipe was confirmed. A wait that runs
  # out is a failed setup, told apart from a failed stop (Codex review, PR
  # #705).
  stall_full=0
  for ((t = 0; t < 400; t++)); do
    cat_pid="$(pgrep -P "$stall_pid" -x cat 2>/dev/null | head -n 1 || true)"
    if stall_is_ready && [[ -n "$cat_pid" ]]; then
      if [[ "$have_python3" -eq 0 ]]; then
        break
      elif fifo_full "$fixture/out.fifo"; then
        stall_full=1
        break
      fi
    fi
    sleep 0.05
  done
  if ! stall_is_ready || [[ -z "$cat_pid" ]] || [[ "$have_python3" -eq 1 && "$stall_full" -eq 0 ]]; then
    rc="" out="" held_left="" left=""
    stall_failed "setup: 20 s after the start, the runner was not printing test-loud.sh's log into a full pipe (or a file of \$stall_ready is missing)"
  fi
  kill -INT "$stall_pid"
  # The runner ends the print it was in (it kills that cat) before the output
  # is read: a read that began first could let the cat write the log whole,
  # and no print would be cut (Codex review, PR #705).
  for ((t = 0; t < 100; t++)); do
    kill -0 "$cat_pid" 2>/dev/null || break
    sleep 0.05
  done
  held_left=""
  for ((t = 0; t < stall_wait; t++)); do
    held_left="$(pgrep -f "$stall_held_re" 2>/dev/null | tr '\n' ' ' || true)"
    [[ -n "${held_left// /}" ]] || break
    sleep 0.1
  done
  cat "$fixture/out.fifo" > "$fixture/stall.out" &
  drain_pid=$!
  rc=0
  { wait "$stall_pid" || rc=$?; } 2>/dev/null
  wait "$drain_pid" || true
  kill -KILL "$hold_pid" 2>/dev/null || true
  { wait "$hold_pid" || true; } 2>/dev/null
  left="$(pgrep -f "$fixture/(rtmp|scripts/ci-run-suites)" 2>/dev/null | tr '\n' ' ' || true)"
  out="$(cat "$fixture/stall.out")"
  stall_defaults
}
# stall_output_closed — every log group in out is closed, every
# ::stop-commands:: mark resumed, and test-loud.sh's log is there whole
# (a line of its 1 MiB), printed again after its cut print.
stall_output_closed() {
  local marks_open marks_closed
  marks_open="$(sed -n 's/^::stop-commands::\(.*\)$/\1/p' <<< "$out" | sort)"
  marks_closed="$(grep -E '^::ci-run-suites-[0-9]+::$' <<< "$out" | sed 's/^::\(.*\)::$/\1/' | sort || true)"
  [[ -n "$marks_open" && "$marks_open" == "$marks_closed" ]] \
    && [[ "$(grep -c '^::group::' <<< "$out")" -eq "$(grep -c '^::endgroup::$' <<< "$out")" ]] \
    && grep -Eq '^::group::test-loud\.sh: ok, [0-9]+s \(again, whole: the signal cut its print above\)$' <<< "$out" \
    && [[ "$(awk 'length($0) == 1048576' <<< "$out" | wc -l | tr -d ' ')" -eq 1 ]]
}
# stall_held_stopped — a stall_run of test-held-sleep.sh and test-loud.sh
# ended as it must (cases 9 and 15): the held suite stopped while the output
# was not read, the runner ended by the signal, its output closed, and no
# writer or log print left.
stall_held_stopped() {
  [[ "$rc" -eq 130 && -z "${held_left// /}" && -z "${left// /}" ]] && stall_output_closed \
    && grep -Eq '^::group::test-held-sleep\.sh: stopped by SIGINT \(exit 143\), [0-9]+s$' <<< "$out" \
    && grep -Fxq '[fail] ci-run-suites.sh: SIGINT: stopped test-held-sleep.sh' <<< "$out"
}
stall_failed() {
  printf 'held left: %s, left: %s\n' "${held_left:-none}" "${left:-none}" >&2
  out="$(cut -c 1-200 <<< "$out" | tail -30)"
  case_failed "$1"
}

# 9) A reader that stopped reading the output: INT while the runner prints a
#    long log stops the other suite all the same, before anything more is
#    written; once the output is read again the runner ends by the signal,
#    the cut log's group and workflow commands closed and the log printed
#    again whole, and no writer or log print left behind.
stall_run test-held-sleep.sh test-loud.sh
if stall_held_stopped; then
  ok "test passed: INT while the output is not read stops the suites first, then prints the cut log again and ends by the signal"
else
  stall_failed "INT while the output is not read (want exit 130)"
fi

# 10) The same INT while the log of the last suite to end prints (no suite
#     left running): the runner still ends by the signal, not with the
#     summary's 0 and the writes the signal skipped left out.
stall_run test-loud.sh
if [[ "$rc" -eq 130 && -z "${left// /}" ]] && stall_output_closed \
  && grep -Fxq '[fail] ci-run-suites.sh: SIGINT: stopped nothing' <<< "$out" \
  && grep -Eq '^\[ok\] test-loud\.sh: [0-9]+s$' <<< "$out"; then
  ok "test passed: INT while the last log prints still ends the runner by the signal, with the log whole"
else
  stall_failed "INT while the last log prints (want exit 130)"
fi

# 11) INT while the line of a suite that just started waits on an output that
#     is not read (#700): no further suite starts, so the ones after it are
#     shown as not run, and the runner ends by the signal. The FIFO is filled
#     first by a writer of newlines only (wherever its writes and the
#     runner's meet, the runner's lines stay whole). The runner starts once
#     the pipe is full (fifo_full, python3), so its first line, written
#     once test-held-sleep.sh started, blocks.
gate="$(ci_gate command -v python3)"
if [[ "$gate" == run ]]; then
  reset_state
  rm -rf "$fixture/start.fifo"
  mkfifo "$fixture/start.fifo"
  # shellcheck disable=SC2217 # the read end is held open and never read, on purpose
  sleep "3009.$sleep_digits" < "$fixture/start.fifo" &
  start_hold_pid=$!
  head -c 1048576 /dev/zero | tr '\0' '\n' > "$fixture/start.fifo" &
  start_fill_pid=$!
  start_full=0
  for ((t = 0; t < 200; t++)); do
    if fifo_full "$fixture/start.fifo"; then
      start_full=1
      break
    fi
    sleep 0.05
  done
  set -m
  FAKE_STATE="$st" FAKE_SLEEP="$sleep_digits" "$runner" --jobs 3 test-held-sleep.sh test-never.sh test-ok-b.sh \
    > "$fixture/start.fifo" 2>&1 < /dev/null &
  start_pid=$!
  set +m
  for ((t = 0; t < 200; t++)); do
    [[ -e "$st/held-up" ]] && break
    sleep 0.05
  done
  sleep 1
  kill -INT "$start_pid"
  sleep 0.5
  cat "$fixture/start.fifo" > "$fixture/start.out" &
  start_drain_pid=$!
  rc=0
  { wait "$start_pid" || rc=$?; } 2>/dev/null
  wait "$start_drain_pid" || true
  wait "$start_fill_pid" || true
  kill -KILL "$start_hold_pid" 2>/dev/null || true
  { wait "$start_hold_pid" || true; } 2>/dev/null
  out="$(grep -v '^$' "$fixture/start.out" || true)"
  if [[ "$start_full" -eq 1 && "$rc" -eq 130 && ! -e "$st/ran-never" && ! -e "$st/ran-b" ]] \
    && grep -Eq '^::group::test-held-sleep\.sh: stopped by SIGINT \(exit 143\), [0-9]+s$' <<< "$out" \
    && grep -Fxq '[fail] test-never.sh: not run' <<< "$out" \
    && grep -Fxq '[fail] test-ok-b.sh: not run' <<< "$out"; then
    ok "test passed: INT while a starting suite's line waits on the output starts no further suite"
  else
    printf 'pipe full before the start: %s\n' "$start_full" >&2
    case_failed "INT while a starting suite's line waits on the output (want exit 130, the rest not run)"
  fi
elif [[ "$gate" == fail ]]; then
  fail "test failed: python3 is required on CI for the case of a starting suite's line"
  exit 1
else
  warn "skipped the case of a starting suite's line: python3 not found"
fi

# 12) A signal after a log is printed and before its group closes (#702): the
#     group still closes and workflow commands resume, written by the stop.
#     A fake tail (print_log runs tail once the log's cat ended) sends the
#     INT the first time, then answers as the real tail does.
real_tail="$(command -v tail)"
mkdir -p "$fixture/tailbin"
printf '%s\n' '#!/bin/sh' \
  'if [ -e "$FAKE_STATE/tail-cue" ] && [ ! -e "$FAKE_STATE/tail-fired" ]; then' \
  '  : > "$FAKE_STATE/tail-fired"' \
  '  i=0; while [ ! -s "$FAKE_STATE/runner.pid" ] && [ $i -lt 100 ]; do sleep 0.05; i=$((i + 1)); done' \
  '  kill -INT "$(cat "$FAKE_STATE/runner.pid")"' \
  'fi' \
  "exec $(printf '%q' "$real_tail") \"\$@\"" > "$fixture/tailbin/tail"
chmod +x "$fixture/tailbin/tail"
reset_state
: > "$st/tail-cue"
set -m
PATH="$fixture/tailbin:$PATH" FAKE_STATE="$st" FAKE_SLEEP="$sleep_digits" "$runner" test-ok-b.sh \
  > "$fixture/tail.out" 2>&1 < /dev/null &
tail_run_pid=$!
set +m
printf '%s\n' "$tail_run_pid" > "$st/runner.pid"
rc=0
{ wait "$tail_run_pid" || rc=$?; } 2>/dev/null
out="$(cat "$fixture/tail.out")"
tail_marks_open="$(sed -n 's/^::stop-commands::\(.*\)$/\1/p' <<< "$out" | sort)"
tail_marks_closed="$(grep -E '^::ci-run-suites-[0-9]+::$' <<< "$out" | sed 's/^::\(.*\)::$/\1/' | sort || true)"
if [[ "$rc" -eq 130 && -e "$st/tail-fired" && -n "$tail_marks_open" && "$tail_marks_open" == "$tail_marks_closed" ]] \
  && [[ "$(grep -c '^::group::' <<< "$out")" -eq 1 && "$(grep -c '^::endgroup::$' <<< "$out")" -eq 1 ]] \
  && [[ "$(group_of test-ok-b.sh)" == "b out" ]] \
  && grep -Fxq '[fail] ci-run-suites.sh: SIGINT: stopped nothing' <<< "$out"; then
  ok "test passed: a signal between a log's print and its group's close still closes the group and resumes workflow commands"
else
  case_failed "a signal before a printed log's group closes (want the group closed and the commands resumed)"
fi

# 13) A suite the stop cannot confirm stopped, while the output is not read
#     (#701): kill_tree's warning waits until the suites are stopped, so the
#     next suite is stopped all the same, and the warning comes after. Both
#     suites ignore TERM, so the stop reaches kill_tree for each. A fake ps
#     fails for test-deaf-1.sh's process only, by the pid it noted (kill_tree
#     then cannot read the state of a process that is there, and warns after
#     its 5 s wait), and is the real ps for the rest, so test-deaf-2.sh stops
#     at once when reached. The fake reads no process list: ps can take
#     longer than the wait's 250 rounds allow. The INT waits until both
#     suites ignore TERM (the files they write after the trap). bash's own
#     "Killed: 9" report of the first suite, on the same stderr, must not
#     keep the second one running either.
fake test-deaf-1.sh 'trap "" TERM; echo $$ > "$FAKE_STATE/deaf-1.pid"; exec sleep "3006.$FAKE_SLEEP"'
fake test-deaf-2.sh 'trap "" TERM; : > "$FAKE_STATE/deaf-2-up"; exec sleep "3007.$FAKE_SLEEP"'
real_ps="$(command -v ps)"
mkdir -p "$fixture/psbin"
printf '%s\n' '#!/bin/sh' \
  'for arg in "$@"; do last=$arg; done' \
  'deaf=""; read -r deaf < "$FAKE_STATE/deaf-1.pid" 2>/dev/null || true' \
  '[ -n "$deaf" ] && [ "$last" = "$deaf" ] && exit 1' \
  "exec $(printf '%q' "$real_ps") \"\$@\"" > "$fixture/psbin/ps"
chmod +x "$fixture/psbin/ps"
# The pipe must be full at the INT (stall_full, python3): with room left, the
# warning would get written and the case would pass without the fix.
gate="$(ci_gate command -v python3)"
if [[ "$gate" == run ]]; then
  stall_jobs=3 stall_path="$fixture/psbin:$PATH" stall_wait=600 stall_ready="loud-done deaf-1.pid deaf-2-up"
  stall_held_re="^sleep 300[67][.]$sleep_digits\$"
  stall_run test-deaf-1.sh test-deaf-2.sh test-loud.sh
  deaf_warns="$(grep -Ec '^\[warn\] kill_tree: could not read the state of process [0-9]+; a child it starts now may be missed$' <<< "$out" || true)"
  if [[ "$stall_full" -eq 1 && "$rc" -eq 130 && -z "${held_left// /}" && -z "${left// /}" && "$deaf_warns" -eq 1 ]] \
    && stall_output_closed \
    && grep -Eq '^::group::test-deaf-1\.sh: stopped by SIGINT \(exit 137\), [0-9]+s$' <<< "$out" \
    && grep -Eq '^::group::test-deaf-2\.sh: stopped by SIGINT \(exit 137\), [0-9]+s$' <<< "$out"; then
    ok "test passed: kill_tree's warning waits until the suites are stopped, so a stalled output does not keep a suite running"
  else
    stall_failed "kill_tree warns while the output is not read (want every suite stopped first)"
  fi
elif [[ "$gate" == fail ]]; then
  fail "test failed: python3 is required on CI for the case of kill_tree's warning"
  exit 1
else
  warn "skipped the case of kill_tree's warning: python3 not found"
fi

# 14) A runner started with stderr closed (Codex review, PR #705): the stop
#     cannot keep stderr aside then, and must not end the runner before it
#     sends TERM: the suite's trap runs, the suite not started is shown on
#     stdout as not run, and the runner ends by the signal. Under bash 3.2
#     (the bash32 job) fd 2 stays closed in the runner; bash 5 opens the
#     script itself on fd 2, so the case passes there either way.
reset_state
set -m
FAKE_STATE="$st" FAKE_SLEEP="$sleep_digits" "$runner" test-trapper.sh test-never.sh \
  > "$fixture/closed.out" 2>&- < /dev/null &
closed_pid=$!
set +m
for ((t = 0; t < 200; t++)); do
  [[ -e "$st/trapper-up" ]] && break
  sleep 0.05
done
kill -INT "$closed_pid"
rc=0
{ wait "$closed_pid" || rc=$?; } 2>/dev/null
left=""
for ((t = 0; t < 50; t++)); do
  left="$(pgrep -f "$sleep_match" 2>/dev/null | tr '\n' ' ' || true)"
  [[ -n "${left// /}" ]] || break
  sleep 0.1
done
out="$(cat "$fixture/closed.out")"
if [[ "$rc" -eq 130 && -e "$st/trapped" && ! -e "$st/ran-never" && -z "${left// /}" ]] \
  && grep -Eq '^::group::test-trapper\.sh: stopped by SIGINT \(exit 143\), [0-9]+s$' <<< "$out" \
  && grep -Fxq '[fail] test-never.sh: not run' <<< "$out"; then
  ok "test passed: with stderr closed, INT still stops the suites by TERM first and ends the runner by the signal"
else
  printf 'left: %s\n' "${left:-none}" >&2
  pkill -KILL -f "$sleep_match" 2>/dev/null || true
  case_failed "INT to a runner with stderr closed (want the TERM trap run and exit 130)"
fi

# 15) Case 9 with the order of a rare failure forced (#814): the cat the INT
#     ends is gone, and bash has reaped it, before the runner looks for it
#     among its children. bash 5 then writes its own "Killed" report at that
#     command substitution, on the output that is not read, and the suites
#     kept running until it was. The runner's kill waits here, in the trap
#     that cut its wait for the cat short, until the cat is gone, and notes
#     that in reaped-first. An INT that came before that wait makes no such
#     order (the wait itself takes the report): such a run must stop the
#     suites all the same, and another one is made. Not for a runner on bash
#     3.2 (the bash32 job): it writes no report there, and reaps no child
#     while a trap runs, so the order cannot be forced.
printf '%s\n' 'unset BASH_ENV' \
  'kill() {' \
  '  local rc=0 end at="$BASH_COMMAND"' \
  '  builtin kill "$@" || rc=$?' \
  '  if [[ "$rc" -eq 0 && "$1" == -KILL && "$at" == "wait \"\$out_child\""* ]]; then' \
  '    end=$((SECONDS + 5))' \
  '    while builtin kill -0 "$2" 2>/dev/null && ((SECONDS < end)); do :; done' \
  '    builtin kill -0 "$2" 2>/dev/null || : > "$FAKE_STATE/reaped-first"' \
  '  fi' \
  '  return "$rc"' \
  '}' > "$fixture/reap-first.bash"
# The bash the runner starts with (its shebang takes it from PATH), which
# need not be the one this suite runs with.
runner_bash="$(bash -c 'printf "%s\n" "${BASH_VERSINFO[0]}"')"
gate="$(ci_gate command -v python3)"
if [[ "$runner_bash" -lt 5 ]]; then
  ok "test skipped: a log print gone before the runner looks for it needs a runner on bash 5"
elif [[ "$gate" == run ]]; then
  for ((try = 0; try < 5; try++)); do
    stall_env="$fixture/reap-first.bash"
    stall_run test-held-sleep.sh test-loud.sh
    if [[ "$stall_full" -ne 1 ]] || ! stall_held_stopped; then
      stall_failed "INT while the output is not read, the log print gone first (want exit 130, the suites stopped first)"
    fi
    [[ ! -e "$st/reaped-first" ]] || break
  done
  if [[ ! -e "$st/reaped-first" ]]; then
    stall_failed "setup: in 5 runs, no INT cut the runner's wait for the log print short with the print gone first"
  fi
  ok "test passed: a log print gone before the runner looks for it does not keep a suite running while the output is not read"
elif [[ "$gate" == fail ]]; then
  fail "test failed: python3 is required on CI for the case of a log print gone first"
  exit 1
else
  warn "skipped the case of a log print gone first: python3 not found"
fi

ok "ci-run-suites tests passed"
suite_end
