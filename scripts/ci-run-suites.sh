#!/usr/bin/env bash
set -euo pipefail

# ci-run-suites.sh [--jobs N] SUITE[@PART]... — run test suites side by side,
# at most N at a time (1 when not given), for the CI jobs (#694). SUITE is
# the file name of a scripts/test-*.sh. @PART runs one part of a suite that
# is cut into parts: test-doctor.sh@3 runs it with TEST_DOCTOR_PART=3 and
# test-policy.sh@1 with TEST_POLICY_PART=1 (the two suites with parts; @PART
# on any other suite is a usage error, as it would run the whole suite). A
# suite given without a part runs with both variables unset, so a value
# inherited from the caller cannot shrink it to one part. The suites start
# in the order given: a caller lists the longest first.
#
# Each suite runs as a job of its own (set -m: its own process group, and
# SIGINT not ignored, as a background job of a non-interactive shell would
# have it; the INT cases of the suites need the default), with stdin from
# /dev/null and its stdout and stderr in a log file of its own. When one
# ends, its log is printed whole between ::group:: and ::endgroup:: (a
# GitHub Actions log group, whose title carries the result and the time), so
# the output of suites that ran side by side does not interleave; workflow
# commands in the log are turned off while it is printed. Every suite runs
# even after one failed. At the end one line per suite gives its result and
# time, and the failed ones are named. A suite fails when its exit status is
# not 0, a suite ended by a signal included (128+N).
#
# INT, TERM or HUP to this script stops the suites that are running. (When a
# run is cancelled, GitHub sends INT to the step's entry process only, TERM
# 7.5 s later and kills the process tree 2.5 s after that, per its workflow
# cancellation reference: the steps run this script with exec, so that the
# signal comes here.) The stop: TERM to each one's process group, so each
# suite's own trap stops its children and removes its fixture; after a grace
# of 4 s whatever is left is killed (stop_all below). Their logs so far are
# printed, and the script ends by the same signal, never with 0. A further
# signal while it stops them only marks it again: the stop goes on.
#
# The suites are polled (kill -0, then wait for the status of one that is
# gone) every half second: bash 3.2 has no `wait -n`, and xargs -P would
# hide the per-suite status and time, stop starting suites after one that
# exits 255, and give this script no hold on the children at a signal.
#
# Exit status: 0 every suite passed; 1 a suite failed; 2 a usage error
# (nothing was run); 128+N stopped by signal N.

TOOL_NAME="ci-run-suites.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"

usage() {
  cat >&2 <<EOF
usage:
  $TOOL_NAME [--jobs N] SUITE[@PART]...

Runs the scripts/test-*.sh named by SUITE (a file name) at most N at a time,
each with its output in a log of its own, printed as a group when it ends.
@PART runs one part: test-doctor.sh@N (TEST_DOCTOR_PART=N) or
test-policy.sh@N (TEST_POLICY_PART=N). Exits 1 when a suite failed.
EOF
}

# usage_error MESSAGE — name the problem, show the usage, exit 2.
usage_error() {
  fail "$TOOL_NAME: $1"
  usage
  exit 2
}

# The part variable of each suite cut into parts. A suite with a part runs
# with its own variable set; every suite runs with all of them unset first.
part_var_of() {
  case "$1" in
    test-doctor.sh) printf 'TEST_DOCTOR_PART\n' ;;
    test-policy.sh) printf 'TEST_POLICY_PART\n' ;;
    *) return 1 ;;
  esac
}
part_vars=(TEST_DOCTOR_PART TEST_POLICY_PART)

jobs=1
specs=()
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --jobs | -j)
      [[ "$#" -ge 2 ]] || usage_error "$1 needs a number"
      [[ "$2" =~ ^[1-9][0-9]*$ ]] || usage_error "$1 must be a whole number from 1: $(display_safe "$2")"
      jobs="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*) usage_error "unknown option: $(display_safe "$1")" ;;
    *)
      specs+=("$1")
      shift
      ;;
  esac
done
[[ "${#specs[@]}" -gt 0 ]] || usage_error "no suite given (an empty list must not pass with nothing run)"

# Check every spec before any suite starts: a typo must not run the rest and
# report their result as the list's.
suites=() parts=() vars=() paths=()
seen=$'\n'
for spec in "${specs[@]}"; do
  [[ "$spec" =~ ^(test-[a-z0-9-]+\.sh)(@([1-9][0-9]*))?$ ]] \
    || usage_error "not SUITE or SUITE@PART: $(display_safe "$spec")"
  suite="${BASH_REMATCH[1]}"
  part="${BASH_REMATCH[3]}"
  var=""
  if [[ -n "$part" ]]; then
    var="$(part_var_of "$suite")" || usage_error "$suite has no parts: $spec"
  fi
  [[ -f "$SCRIPT_DIR/$suite" && -x "$SCRIPT_DIR/$suite" ]] \
    || usage_error "no executable $SCRIPT_DIR/$suite"
  # The same spec twice, or a suite whole and in parts, would run cases twice.
  case "$seen" in
    *$'\n'"$spec"$'\n'*) usage_error "given more than once: $spec" ;;
  esac
  if [[ -n "$part" && "$seen" == *$'\n'"$suite"$'\n'* ]] || [[ -z "$part" && "$seen" == *$'\n'"$suite@"* ]]; then
    usage_error "$suite given whole and in parts"
  fi
  seen+="$spec"$'\n'
  suites+=("$suite")
  parts+=("$part")
  vars+=("$var")
  paths+=("$SCRIPT_DIR/$suite")
done
total="${#specs[@]}"

# State per suite, by index: pid while it runs (also its process group's id),
# started (SECONDS), took (seconds), and result: "" before it ends, else
# "ok", "failed (exit N)", or "stopped by SIGNAME (exit N)".
pids=() started=() took=() results=()
for ((i = 0; i < total; i++)); do
  pids[i]="" started[i]="" took[i]="" results[i]=""
done

log_dir="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-run-suites.XXXXXX")"
signalled=""
# Only mark the signal here: the loop below acts on it at a point where the
# state above is whole (not between a start and the note of its pid).
trap 'signalled=${signalled:-INT}' INT
trap 'signalled=${signalled:-TERM}' TERM
trap 'signalled=${signalled:-HUP}' HUP

# kill_group I — KILL what is left of suite I: its tree, then anything still
# in its process group (a child whose parent is gone stays in the group).
kill_group() {
  kill_tree "${pids[$1]}"
  kill -KILL -- "-${pids[$1]}" 2>/dev/null || true
}

# On any exit not taken by the stop below (a bug here under set -e), no
# suite is left running, and the logs go.
on_exit() {
  local i
  for ((i = 0; i < total; i++)); do
    [[ -z "${pids[i]}" ]] || kill_group "$i"
  done
  rm -rf "$log_dir"
}
trap on_exit EXIT

# become_suite I — in the job's own process: unset every part variable, set
# suite I's when it has a part, and exec the suite (so the job's pid, the
# one polled, waited for and signalled, is the suite's).
become_suite() {
  local var
  for var in "${part_vars[@]}"; do
    unset "$var"
  done
  [[ -z "${parts[$1]}" ]] || export "${vars[$1]}=${parts[$1]}"
  exec "${paths[$1]}"
}

start_suite() {
  local i="$1"
  set -m
  become_suite "$i" < /dev/null > "$log_dir/$i.log" 2>&1 &
  pids[i]=$!
  set +m
  started[i]=$SECONDS
  report_write 1 "[info] started ${specs[i]}"
}

# end_suite I — take the exit status of suite I, which is gone. The status
# decides alone: a suite a signal ended (128+N) failed. A signal to this
# script that lands in the wait cuts it short with 128+N; this script then
# stops and ends by the signal, so that status cannot pass for a success.
end_suite() {
  local i="$1" rc=0
  wait "${pids[i]}" 2>/dev/null || rc=$?
  pids[i]=""
  took[i]=$((SECONDS - started[i]))
  if [[ "$rc" -eq 0 ]]; then
    results[i]="ok"
  else
    results[i]="failed (exit $rc)"
  fi
  print_log "$i"
}

# print_log I — suite I's log as a group titled with its result and time.
# cat writes it: a child of this script whose writes no SIGCHLD of ours can
# cut short (bash 3.2's printf can, #378; the lines here go through
# report_write for the same reason). ::stop-commands:: keeps a line of the
# log from acting as a workflow command (::endgroup:: would end the group).
print_log() {
  local i="$1" end_mark
  end_mark="ci-run-suites-$RANDOM$RANDOM$RANDOM$RANDOM"
  report_write 1 "::group::${specs[i]}: ${results[i]}, ${took[i]}s"
  report_write 1 "::stop-commands::$end_mark"
  cat "$log_dir/$i.log"
  if [[ -s "$log_dir/$i.log" && -n "$(tail -c 1 "$log_dir/$i.log")" ]]; then
    report_write 1 ""
  fi
  report_write 1 "::$end_mark::"
  report_write 1 "::endgroup::"
  rm -f "$log_dir/$i.log"
}

# summary — one line per suite, in the order given, and the failed ones.
summary() {
  local i failed=""
  report_write 1 "[info] == suites (at most $jobs at a time) =="
  for ((i = 0; i < total; i++)); do
    case "${results[i]}" in
      ok) report_write 1 "[ok] ${specs[i]}: ${took[i]}s" ;;
      "")
        report_write 1 "[fail] ${specs[i]}: not run"
        failed+=" ${specs[i]}"
        ;;
      *)
        report_write 1 "[fail] ${specs[i]}: ${results[i]}, ${took[i]}s"
        failed+=" ${specs[i]}"
        ;;
    esac
  done
  if [[ -n "$failed" ]]; then
    fail "failed:$failed"
    return 1
  fi
}

# descendants PID — PID's descendants, one per line, down the tree.
descendants() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null || true); do
    printf '%s\n' "$child"
    descendants "$child"
  done
}

# stop_all — the signal path. A suite that already ended keeps its own
# result. The others: their trees are listed, then each suite's process
# group gets TERM (the suite's trap stops its children and removes its
# fixture); after up to 4 s what is left is killed: each tree (kill_tree),
# each group, and every process listed before the TERM (a child a suite
# moved into a group of its own, then left behind). The logs are printed,
# and the script ends by the signal.
stop_all() {
  local sig="$signalled" i t alive running="" listed="" pid rc
  for ((i = 0; i < total; i++)); do
    if [[ -n "${pids[i]}" ]] && ! kill -0 "${pids[i]}" 2>/dev/null; then
      end_suite "$i"
    fi
  done
  for ((i = 0; i < total; i++)); do
    [[ -n "${pids[i]}" ]] || continue
    running+=" ${specs[i]}"
    listed+=" $(descendants "${pids[i]}" | tr '\n' ' ')"
  done
  fail "$TOOL_NAME: SIG$sig: stopping${running:- nothing}"
  for ((i = 0; i < total; i++)); do
    [[ -z "${pids[i]}" ]] || kill -TERM -- "-${pids[i]}" 2>/dev/null || true
  done
  for ((t = 0; t < 40; t++)); do
    alive=0
    for ((i = 0; i < total; i++)); do
      if [[ -n "${pids[i]}" ]] && kill -0 "${pids[i]}" 2>/dev/null; then alive=1; fi
    done
    [[ "$alive" -eq 1 ]] || break
    sleep 0.1
  done
  for ((i = 0; i < total; i++)); do
    [[ -z "${pids[i]}" ]] || kill_group "$i"
  done
  for pid in $listed; do
    kill -KILL "$pid" 2>/dev/null || true
  done
  for ((i = 0; i < total; i++)); do
    [[ -n "${pids[i]}" ]] || continue
    rc=0
    wait "${pids[i]}" 2>/dev/null || rc=$?
    pids[i]=""
    took[i]=$((SECONDS - started[i]))
    results[i]="stopped by SIG$sig (exit $rc)"
    print_log "$i"
  done
  summary || true
  trap - EXIT
  rm -rf "$log_dir"
  trap - "$sig"
  kill -"$sig" $$
  # Not reached unless the signal is ignored (inherited as ignored at
  # entry, which bash cannot undo): still never 0.
  exit $((128 + $(kill -l "$sig")))
}

next=0 running=0 ended=0 beat=$SECONDS
while [[ "$ended" -lt "$total" ]]; do
  [[ -z "$signalled" ]] || stop_all
  while [[ "$running" -lt "$jobs" && "$next" -lt "$total" ]]; do
    start_suite "$next"
    next=$((next + 1))
    running=$((running + 1))
  done
  any_ended=0
  for ((i = 0; i < total; i++)); do
    if [[ -n "${pids[i]}" ]] && ! kill -0 "${pids[i]}" 2>/dev/null; then
      end_suite "$i"
      running=$((running - 1))
      ended=$((ended + 1))
      any_ended=1
    fi
  done
  [[ -z "$signalled" ]] || stop_all
  # A heartbeat every 5 minutes: the groups appear only as suites end.
  if [[ $((SECONDS - beat)) -ge 300 ]]; then
    beat=$SECONDS
    still=""
    for ((i = 0; i < total; i++)); do
      [[ -z "${pids[i]}" ]] || still+=" ${specs[i]} ($((SECONDS - started[i]))s)"
    done
    report_write 1 "[info] running:${still}"
  fi
  [[ "$any_ended" -eq 1 || "$ended" -ge "$total" ]] || sleep 0.5
done

trap - EXIT
rm -rf "$log_dir"
summary
