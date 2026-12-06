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
trap cleanup EXIT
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
#    by the KILL after kill_tree stopped it (137), or, as seen once on the
#    macOS runner, by a SIGHUP that reached it while it was stopped (129):
#    either is a stop, and it is reported as one.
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
    && grep -Eq "^::group::test-stubborn\.sh: stopped by SIG$sig \(exit (137|129)\), [0-9]+s$" <<< "$out" \
    && grep -Fxq '[fail] test-never.sh: not run' <<< "$out"; then
    ok "test passed: SIG$sig to the runner stops every suite's tree, shows the logs, and ends it by the signal ($rc)"
  else
    printf 'left: %s\n' "${left:-none}" >&2
    pkill -KILL -f "$sleep_match" 2>/dev/null || true
    case_failed "SIG$sig to the runner (want exit $want_rc)"
  fi
done

# stall_run SUITE... — run the runner on SUITE... (at most 2 at a time) with
# its output into a FIFO whose read end is held open and never read, send it
# INT once test-loud.sh has ended (the runner then prints its 1 MiB log, and
# blocks there once the pipe is full), wait up to 10 s for the held suite,
# if any, to be stopped while the output is still not read, then read the
# output. Sets rc, out, held_left (a held suite still running after the 10
# s) and left (a writer or log print of the runner left behind).
fake test-loud.sh 'head -c 1048576 /dev/zero | tr "\0" x; : > "$FAKE_STATE/loud-done"'
fake test-held-sleep.sh ': > "$FAKE_STATE/held-up"; exec sleep "3005.$FAKE_SLEEP"'
stall_run() {
  local hold_pid stall_pid drain_pid t
  reset_state
  rm -rf "$fixture/rtmp" "$fixture/out.fifo"
  mkdir -p "$fixture/rtmp"
  mkfifo "$fixture/out.fifo"
  # shellcheck disable=SC2217 # the read end is held open and never read, on purpose
  sleep "3009.$sleep_digits" < "$fixture/out.fifo" &
  hold_pid=$!
  set -m
  TMPDIR="$fixture/rtmp" FAKE_STATE="$st" FAKE_SLEEP="$sleep_digits" "$runner" --jobs 2 "$@" \
    > "$fixture/out.fifo" 2>&1 < /dev/null &
  stall_pid=$!
  set +m
  for ((t = 0; t < 200; t++)); do
    [[ -e "$st/loud-done" ]] && break
    sleep 0.05
  done
  sleep 1
  kill -INT "$stall_pid"
  held_left=""
  for ((t = 0; t < 100; t++)); do
    held_left="$(pgrep -f "^sleep 3005[.]$sleep_digits\$" 2>/dev/null | tr '\n' ' ' || true)"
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
if [[ "$rc" -eq 130 && -z "${held_left// /}" && -z "${left// /}" ]] && stall_output_closed \
  && grep -Eq '^::group::test-held-sleep\.sh: stopped by SIGINT \(exit 143\), [0-9]+s$' <<< "$out" \
  && grep -Fxq '[fail] ci-run-suites.sh: SIGINT: stopped test-held-sleep.sh' <<< "$out"; then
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

ok "ci-run-suites tests passed"
