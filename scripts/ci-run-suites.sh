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
# of 4 s whatever is left is killed (stop_all below). Nothing is written
# until then: a write blocks while the reader of the output does not read,
# and that must not keep the suites running. The write or log print in
# flight at the signal is ended (output_child); the group of a log whose
# print it cut is closed, and that log is printed again whole. Then the
# logs so far are printed, and the script ends by the same signal, never
# with 0, also when the signal comes after the last suite ended. A further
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
pids=() started=() took=() results=() printed=()
for ((i = 0; i < total; i++)); do
  pids[i]="" started[i]="" took[i]="" results[i]="" printed[i]=""
done

log_dir="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-run-suites.XXXXXX")"
# signalled: the first signal's name; stopped: 1 once the suites are stopped
# after it. out_child: the pid of the output command running (output_child)
# once noted; open_end_mark: the ::stop-commands:: mark of the log being
# printed, until its group closes.
signalled="" stopped=0 out_child="" open_end_mark=""

# output_child CMD... — run CMD, a write to the output (the printf of one
# line, the cat of a log), as a child in the background and wait for it.
# Every write of this script after the traps below goes through here. A
# write blocks while the reader of the output does not read, and bash runs
# a trap only after a foreground child ends, while `wait` returns at once on
# a trapped signal; a child with no children of its own also gets no
# SIGCHLD that could cut its write short (bash 3.2's printf can, #378).
# Until the suites are stopped a signal ends the child: the trap kills it
# once its pid is noted, and the check before the wait kills it when the
# signal came before (the trap never guesses a pid). After the stop a signal
# does not end it, and the wait goes on. Returns CMD's status (128+N for a
# child a signal ended).
output_child() {
  local rc=0
  out_child=""
  "$@" &
  out_child=$!
  [[ -z "$signalled" || "$stopped" == 1 ]] || kill -KILL "$out_child" 2>/dev/null || true
  wait "$out_child" 2>/dev/null || rc=$?
  # A trapped signal ends the wait early (128+N) while the child may still
  # write: wait again while it is still a child of this shell (a pid once
  # taken by wait may be another process's by now, so kill -0 cannot tell).
  if [[ "$rc" -gt 128 ]]; then
    while child_running "$out_child" 2>/dev/null; do
      rc=0
      wait "$out_child" 2>/dev/null || rc=$?
    done
  fi
  # bash reports a background child a signal ended ("Killed: 9") on its own
  # stderr, which may be the output that does not drain: the report is taken
  # here, by a wait whose stderr goes nowhere (127 once it was taken). bash 5
  # writes it earlier, at the command substitution of child_running, when the
  # child is gone by then: the stderr of that call goes nowhere too (#814).
  wait "$out_child" 2>/dev/null || true
  out_child=""
  return "$rc"
}

# child_running PID — PID is a child of this shell that is still there.
child_running() {
  local children
  children="$(pgrep -P $$ 2>/dev/null || true)"
  case $'\n'"$children"$'\n' in
    *$'\n'"$1"$'\n'*) return 0 ;;
  esac
  return 1
}

# stop_output — from the traps: until the suites are stopped, end the
# output child whose pid is noted.
stop_output() {
  [[ "$stopped" == 1 || -z "$out_child" ]] || kill -KILL "$out_child" 2>/dev/null || true
}

# say FD LINE — a line of this script. After a signal nothing is written
# until the suites are stopped, and a write the signal cut short does not
# end this script under set -e: the stop must still run. Any other failed
# write still ends it.
say() {
  local rc=0
  [[ -z "$signalled" || "$stopped" == 1 ]] || return 0
  if [[ "$1" == 2 ]]; then
    output_child printf '%s\n' "$2" >&2 || rc=$?
  else
    output_child printf '%s\n' "$2" || rc=$?
  fi
  [[ "$rc" -eq 0 || -n "$signalled" ]]
}

# warn MESSAGE — lib-policy.sh's kill_tree warns through this when it cannot
# confirm a process stopped. Until the suites are stopped nothing is written
# (a write blocks while the output is not read, and that must not keep the
# other suites running), so a warning then is kept, and stop_all writes it
# once they are (#701). Any other warning is written through say.
deferred_warnings=""
warn() {
  local __runner_warn_line
  display_safe_into __runner_warn_line "$*"
  if [[ -n "$signalled" && "$stopped" != 1 ]]; then
    deferred_warnings+="[warn] $__runner_warn_line"$'\n'
  else
    say 2 "[warn] $__runner_warn_line"
  fi
}

# The traps mark the signal and end the output child, nothing more: the
# loop below acts on the signal at a point where the state above is whole
# (not between a start and the note of its pid).
trap 'signalled=${signalled:-INT}; stop_output' INT
trap 'signalled=${signalled:-TERM}; stop_output' TERM
trap 'signalled=${signalled:-HUP}; stop_output' HUP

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
  [[ -z "$out_child" ]] || kill -KILL "$out_child" 2>/dev/null || true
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
  say 1 "[info] started ${specs[i]}"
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

# print_log I — suite I's log as a group titled with its result and time,
# written by cat through output_child. ::stop-commands:: keeps a line of the
# log from acting as a workflow command (::endgroup:: would end the group).
# After a signal a log waits for stop_all, which prints it once the suites
# are stopped. A print the signal cut short is marked "cut": stop_all closes
# its group and prints the log again, whole.
print_log() {
  local i="$1" rc=0 again=""
  [[ -z "$signalled" || "$stopped" == 1 ]] || return 0
  [[ "${printed[i]}" != cut ]] || again=" (again, whole: the signal cut its print above)"
  printed[i]=1
  open_end_mark="ci-run-suites-$RANDOM$RANDOM$RANDOM$RANDOM"
  say 1 "::group::${specs[i]}: ${results[i]}, ${took[i]}s$again"
  say 1 "::stop-commands::$open_end_mark"
  output_child cat "$log_dir/$i.log" || rc=$?
  if [[ -n "$signalled" && "$stopped" != 1 ]]; then
    [[ "$rc" -eq 0 ]] || printed[i]="cut"
    return 0
  fi
  [[ "$rc" -eq 0 ]] || return "$rc"
  if [[ -s "$log_dir/$i.log" && -n "$(tail -c 1 "$log_dir/$i.log")" ]]; then
    say 1 ""
  fi
  close_group
}

# close_group — workflow commands back on, and the log's group ended. A
# signal before or while these lines are written may leave them out (say
# writes nothing after a signal until the suites are stopped, and a write
# the signal cut short counts as done): the mark is then kept, and stop_all
# closes the group again (#702). A signal that came after both lines were
# written makes stop_all write them twice, which closes nothing more.
close_group() {
  say 1 "::$open_end_mark::"
  say 1 "::endgroup::"
  [[ -n "$signalled" && "$stopped" != 1 ]] || open_end_mark=""
}

# summary — one line per suite, in the order given, and the failed ones.
summary() {
  local i failed=""
  say 1 "[info] == suites (at most $jobs at a time) =="
  for ((i = 0; i < total; i++)); do
    case "${results[i]}" in
      ok) say 1 "[ok] ${specs[i]}: ${took[i]}s" ;;
      "")
        say 1 "[fail] ${specs[i]}: not run"
        failed+=" ${specs[i]}"
        ;;
      *)
        say 1 "[fail] ${specs[i]}: ${results[i]}, ${took[i]}s"
        failed+=" ${specs[i]}"
        ;;
    esac
  done
  if [[ -n "$failed" ]]; then
    say 2 "[fail] failed:$failed"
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
# moved into a group of its own, then left behind). Only then is anything
# written: the group of a log the signal cut short is closed, the logs not
# printed yet (and a cut one, again) are printed, and the script ends by
# the signal.
stop_all() {
  local sig="$signalled" i t alive running="" at_signal=" " listed="" pid rc kept_stderr=0
  # Besides this script's own writes (say, warn), bash itself reports a suite
  # a signal ended ("Killed: 9") on stderr when it reaps it during a later
  # command (the ps of kill_tree for the next suite), and that write would
  # keep the next suite running while the output is not read (#701). Until
  # the suites are stopped, stderr goes nowhere; fd 9 keeps it. A stderr that
  # is closed cannot be kept (the exec fails, which must not end this script
  # under set -e before the stop; Codex review, PR #705) and blocks nothing:
  # it stays as it is.
  if exec 9>&2 2>/dev/null; then
    kept_stderr=1
  fi
  for ((i = 0; i < total; i++)); do
    if [[ -n "${pids[i]}" ]] && kill -0 "${pids[i]}" 2>/dev/null; then
      running+=" ${specs[i]}"
      at_signal+="$i "
      listed+=" $(descendants "${pids[i]}" | tr '\n' ' ')"
    fi
  done
  for i in $at_signal; do
    kill -TERM -- "-${pids[i]}" 2>/dev/null || true
  done
  for ((t = 0; t < 40; t++)); do
    alive=0
    for i in $at_signal; do
      if kill -0 "${pids[i]}" 2>/dev/null; then alive=1; fi
    done
    [[ "$alive" -eq 1 ]] || break
    sleep 0.1
  done
  for i in $at_signal; do
    kill_group "$i"
  done
  for pid in $listed; do
    kill -KILL "$pid" 2>/dev/null || true
  done
  for ((i = 0; i < total; i++)); do
    [[ -n "${pids[i]}" ]] || continue
    case "$at_signal" in
      *" $i "*)
        rc=0
        wait "${pids[i]}" 2>/dev/null || rc=$?
        pids[i]=""
        took[i]=$((SECONDS - started[i]))
        results[i]="stopped by SIG$sig (exit $rc)"
        ;;
      *) end_suite "$i" ;;
    esac
  done
  stopped=1
  [[ "$kept_stderr" -eq 0 ]] || exec 2>&9 9>&-
  if [[ -n "$open_end_mark" ]]; then
    say 1 ""
    close_group
  fi
  # The warnings kept while the suites were stopped (warn above), one line
  # each.
  while [[ -n "$deferred_warnings" ]]; do
    say 2 "${deferred_warnings%%$'\n'*}"
    deferred_warnings="${deferred_warnings#*$'\n'}"
  done
  say 2 "[fail] $TOOL_NAME: SIG$sig: stopped${running:- nothing}"
  for ((i = 0; i < total; i++)); do
    [[ -z "${results[i]}" || "${printed[i]}" == 1 ]] || print_log "$i"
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
  # A signal while a suite starts (its line waits while the output is not
  # read) starts no further suite: the stop below comes first (#700).
  while [[ -z "$signalled" && "$running" -lt "$jobs" && "$next" -lt "$total" ]]; do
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
    say 1 "[info] running:${still}"
  fi
  [[ "$any_ended" -eq 1 || "$ended" -ge "$total" ]] || sleep 0.5
done

# A signal after the loop's last look at it (while the last log printed, or
# the summary) still ends the script by the signal, with the logs and the
# summary a skipped write left out. From the last look on, the signals are
# back at their default, so one that comes after it ends the script as it
# would any program, never with the summary's 0.
[[ -z "$signalled" ]] || stop_all
summary_rc=0
summary || summary_rc=$?
trap - INT TERM HUP
[[ -z "$signalled" ]] || stop_all
trap - EXIT
rm -rf "$log_dir"
exit "$summary_rc"
