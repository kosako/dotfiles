#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOTFILES_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PROFILES_FILE="$DOTFILES_ROOT/.chezmoidata/profiles.yaml"
MODULES_FILE="$DOTFILES_ROOT/.chezmoidata/modules.yaml"
CAPABILITIES_FILE="$DOTFILES_ROOT/.chezmoidata/capabilities.schema.yaml"
PACKAGES_FILE="$DOTFILES_ROOT/.chezmoidata/packages.yaml"
BACKUP_PATHS_FILE="$DOTFILES_ROOT/.chezmoidata/backup-paths.yaml"
# Not in require_data_files: only doctor reads it, and reports its absence (#566).
# shellcheck disable=SC2034 # read by the sourcing doctor.sh and its tests
CLI_VERSIONS_FILE="$DOTFILES_ROOT/.chezmoidata/cli-checked-versions.yaml"

# Report line helpers. POLICY_REPORT_QUIET=1 (doctor --actions-only) mutes
# every informational line so only the next-actions summary and any [fail]
# reach the terminal; [fail] is never muted (it is the policy exit path).
# Every line passes through display_safe here, at the one place it is
# printed (#335), whatever it carries — see display_safe below — and is
# written by report_write.

# report_write FD LINE — write LINE and a newline to fd FD (1, or 2 for
# [warn] / [fail]): the one write every report line goes through (#378).
# bash 3.2 installs its SIGCHLD handler without SA_RESTART, so when a child
# process (a process substitution's, a background probe's) exits while the
# printf builtin's write to a full pipe is blocked (the reader of the report
# lagging, as on a loaded CI runner), the write fails with EINTR, and under
# set -e the script ended half-way. What was not written cannot be recovered
# from bash (how much stdio kept depends on the libc and the line length),
# so under bash 3.2 the builtin writes in a subshell instead: a process with
# no children of its own gets no SIGCHLD, so its blocked write is not
# interrupted, and a real failure (a reader that went away, a closed fd)
# still shows in its exit status. Not the external printf: macOS's
# /usr/bin/printf exits 0 when its write fails. The subshell is started in
# the background and waited for, not run in the foreground: bash runs a
# trap only after a foreground child ends, so a TERM sent to this script
# alone while the reader had stopped reading would have waited on the
# blocked write (and with it doctor's probe cleanup and private-backup's
# removal of its plaintext temps); `wait` returns at once on a trapped
# signal, so the trap runs (#378 review). The writer in flight is kept in
# REPORT_WRITER for report_write_stop below, which that trap calls so the
# writer does not outlive the script. bash 4 and later restart the
# interrupted write, so they keep the builtin in place (no fork per line).
REPORT_WRITER=""
REPORT_WRITER_STARTING=0
report_write() {
  local rc=0
  if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    REPORT_WRITER_STARTING=1
    if [[ "$1" == 2 ]]; then
      (printf '%s\n' "$2") >&2 &
    else
      (printf '%s\n' "$2") &
    fi
    REPORT_WRITER=$!
    REPORT_WRITER_STARTING=0
    wait "$REPORT_WRITER" || rc=$?
    REPORT_WRITER=""
    return "$rc"
  elif [[ "$1" == 2 ]]; then
    printf '%s\n' "$2" >&2
  else
    printf '%s\n' "$2"
  fi
}

# report_write_stop — end the bash 3.2 writer still in flight, from the
# INT / TERM / EXIT trap of every script that reports (#378 review): a
# script ended by a signal while its reader had stopped reading otherwise
# left the writer behind, blocked on the pipe (holding its write end) until
# the reader read again. A signal handled right after the fork, before the
# pid is kept, finds the writer through $! alone; either pid is trusted only
# as a live child of this shell, so a stale one reused by an unrelated
# process is never killed (the form of doctor's probe_cleanup). KILL, not
# TERM: a writer forked while the script ignored TERM would ignore it too,
# and the one line it was writing is lost either way. The writer stays
# recorded until it has been killed, so the trap of a second signal that
# lands mid-way (the scripts' traps ignore INT / TERM first, but not every
# signal) still finds it (#378 review). Nothing to do under bash 4+. Always
# returns 0.
report_write_stop() {
  local pid="$REPORT_WRITER" children
  if [[ -z "$pid" && "$REPORT_WRITER_STARTING" == 1 ]]; then
    pid="$( ( set +u; printf '%s' "$!" ) 2>/dev/null || true)"
  fi
  if [[ -n "$pid" ]]; then
    children="$(pgrep -P $$ 2>/dev/null || true)"
    case $'\n'"$children"$'\n' in
      *$'\n'"$pid"$'\n'*) kill -KILL "$pid" 2>/dev/null || true ;;
    esac
  fi
  REPORT_WRITER=""
  REPORT_WRITER_STARTING=0
  return 0
}

# kill_tree PID — KILL PID and its descendants, for doctor's bounded probes
# (at the deadline and on an interrupt) and the test suites' cleanups (#413,
# #423). Each process is stopped before its children are listed, so it
# cannot start another one while the tree is walked (a wrapper that starts a
# new child when one ends would get past the listing; Codex review, PR
# #419). SIGSTOP is delivered asynchronously, so the listing waits (up to
# 5 s) until ps shows the process stopped or a zombie, or it is gone (ps
# fails and kill -0 finds nothing; a ps that fails while the process is
# there is a failed read, not an exit). When that cannot be confirmed it
# warns and goes on (the process may still add a child after the listing).
# The kill then goes bottom-up, and a parent is killed only once each child
# shows as dead (a zombie or gone; a failed read, or 2 to 3 s by the clock,
# ends the wait: ci-run-suites.sh has about 10 s in all once CI cancels it).
# A child still exiting when its parent dies is handed to launchd; where
# launchd is in the same session (a launchd job, the CI runner), macOS then
# takes the group for an orphaned one, and sends SIGHUP to all of it, this
# shell included, if a member is stopped (#742). Returns 0: callers are
# cleanups and deadlines, under set -e.
kill_tree() {
  local child state t give_up
  kill -STOP "$1" 2>/dev/null || return 0
  for ((t = 0; t < 250; t++)); do
    kill_tree_state "$1"
    case "$state" in
      gone | T* | Z*) break ;;
    esac
    sleep 0.02
  done
  case "$state" in
    gone | T* | Z*) ;;
    unreadable) warn "kill_tree: could not read the state of process $1; a child it starts now may be missed" ;;
    *) warn "kill_tree: process $1 did not stop (state $state); a child it starts now may be missed" ;;
  esac
  for child in $(pgrep -P "$1" 2>/dev/null || true); do
    kill_tree "$child"
    give_up=$((SECONDS + 3))
    while ((SECONDS < give_up)); do
      kill_tree_state "$child"
      case "$state" in
        gone | Z* | unreadable) break ;;
      esac
      sleep 0.02
    done
  done
  kill -KILL "$1" 2>/dev/null || true
}

# kill_tree_state PID — set kill_tree's state: what ps shows for PID, "gone"
# when it is not there, "unreadable" when it is there but ps failed.
kill_tree_state() {
  if state="$(LC_ALL=C ps -o stat= -p "$1" 2>/dev/null)"; then
    state="${state//[[:space:]]/}"
  elif kill -0 "$1" 2>/dev/null; then
    state="unreadable"
  else
    state="gone"
  fi
}

ok() {
  [[ "${POLICY_REPORT_QUIET:-0}" == 1 ]] && return 0
  local __report_line
  display_safe_into __report_line "$*"
  report_write 1 "[ok] $__report_line"
}

info() {
  [[ "${POLICY_REPORT_QUIET:-0}" == 1 ]] && return 0
  local __report_line
  display_safe_into __report_line "$*"
  report_write 1 "[info] $__report_line"
}

section() {
  [[ "${POLICY_REPORT_QUIET:-0}" == 1 ]] && return 0
  local __report_line
  display_safe_into __report_line "$*"
  report_write 1 "[info] == $__report_line =="
}

item() {
  [[ "${POLICY_REPORT_QUIET:-0}" == 1 ]] && return 0
  local __report_line
  display_safe_into __report_line "$*"
  report_write 1 "[info] - $__report_line"
}

# Warnings no next action answers (#763): warn counts every one, muted or
# not; action and warn_listed take back the ones whose steps are in the
# list. A warn inside $(...) or a pipeline is counted in that subshell only.
POLICY_WARNINGS_UNLISTED=0

warn() {
  POLICY_WARNINGS_UNLISTED=$((POLICY_WARNINGS_UNLISTED + 1))
  [[ "${POLICY_REPORT_QUIET:-0}" == 1 ]] && return 0
  local __report_line
  display_safe_into __report_line "$*"
  report_write 2 "[warn] $__report_line"
}

# warn_listed REASON — a warning whose steps an action registered elsewhere
# already gives.
warn_listed() {
  warn "$@"
  POLICY_WARNINGS_UNLISTED=$((POLICY_WARNINGS_UNLISTED - 1))
}

fail() {
  local __report_line
  display_safe_into __report_line "$*"
  report_write 2 "[fail] $__report_line"
}

# Report lines are terminal-safe (#335): the helpers above and report_actions
# pass every line through display_safe, so a terminal escape or a bidi
# override in a value a report did not make itself — another tool's or repo's
# output, a name someone else chose, the checkout's own path — cannot restyle
# or spoof the output, wherever the value was put into the line. The explicit
# display_safe calls at those values (doctor: status.sh, the usage reader,
# herdr, git, npm, go and corepack output; repo directories and remotes,
# plugin and rules file names, the backup marker's fields, Codex project keys;
# report_catalog_drift: the package names and the npm root the managers list)
# mark them where they are read and stay correct on their own (the helper is
# idempotent). Plain text in them still shows as text (the report only
# states it; whoever reads it treats it as data). An external command's
# stderr does not pass through these helpers: doctor discards it.
# shell_quote_safe VALUE — print VALUE quoted for a shell (printf %q), in the
# C locale so every byte outside printable ASCII comes out as an octal escape:
# a step a report prints can be pasted back exactly, and holds no raw byte a
# terminal could act on (under a UTF-8 locale bash 3.2's %q leaves some bytes
# raw, a bidi override's among them). For the paths in next-action steps.
shell_quote_safe() {
  local LC_ALL=C
  printf '%q' "$1"
}

# display_safe VALUE — print VALUE (no newline) in a form safe to show on a
# terminal: valid UTF-8 text is kept as is, and each control character (C0,
# DEL, C1), bidirectional override / isolate (U+202A-U+202E, U+2066-U+2069)
# and byte that is not part of valid UTF-8 becomes `?`. Read byte by byte
# under LC_ALL=C, so the result does not depend on the locale.
# display_safe_into VAR VALUE — the same, into VAR without a subshell (the
# report helpers call it for every line). Printable ASCII passes at once: a
# value made only of it, and each run of it inside any other value.
display_safe_into() {
  local LC_ALL=C
  local __ds_var="$1" s="$2" out="" i=0 n need j b c cp seq valid rest run
  if [[ "$s" != *[!\ -~]* ]]; then
    printf -v "$__ds_var" '%s' "$s"
    return 0
  fi
  n=${#s}
  while ((i < n)); do
    c="${s:i:1}"
    case "$c" in
      [\ -~])
        # A run of printable ASCII is copied as it is, in one step (#695).
        rest="${s:i}"
        run="${rest%%[!\ -~]*}"
        out+="$run"
        i=$((i + ${#run}))
        continue
        ;;
    esac
    printf -v b '%d' "'$c"
    ((b < 0)) && b=$((b + 256))
    if ((b >= 194 && b <= 223)); then
      need=1
      cp=$((b & 31))
    elif ((b >= 224 && b <= 239)); then
      need=2
      cp=$((b & 15))
    elif ((b >= 240 && b <= 244)); then
      need=3
      cp=$((b & 7))
    else
      out+='?'
      i=$((i + 1))
      continue
    fi
    seq="$c"
    valid=1
    for ((j = 1; j <= need; j++)); do
      c="${s:i+j:1}"
      if [[ -z "$c" ]]; then
        valid=0
        break
      fi
      printf -v b '%d' "'$c"
      ((b < 0)) && b=$((b + 256))
      if ((b < 128 || b > 191)); then
        valid=0
        break
      fi
      cp=$(((cp << 6) | (b & 63)))
      seq+="$c"
    done
    # Malformed (truncated, overlong, a surrogate, above U+10FFFF): one `?`
    # for the lead byte, the rest is read again. Well formed but a control
    # or bidi character: one `?` for the whole character.
    if ((valid == 0)) || ((need == 2 && cp < 2048)) || ((need == 3 && (cp < 65536 || cp > 1114111))) \
      || ((cp >= 55296 && cp <= 57343)); then
      out+='?'
      i=$((i + 1))
      continue
    fi
    if (((cp >= 128 && cp <= 159) || (cp >= 8234 && cp <= 8238) || (cp >= 8294 && cp <= 8297))); then
      out+='?'
    else
      out+="$seq"
    fi
    i=$((i + need + 1))
  done
  printf -v "$__ds_var" '%s' "$out"
}
display_safe() {
  local __ds_result
  display_safe_into __ds_result "$1"
  printf '%s' "$__ds_result"
}

# Next-actions register (#227). A warning that comes with a concrete remedy
# is reported through `action` instead of `warn`: the [warn] line is emitted
# unchanged (so the inline reading and the tests keep working) AND the reason
# plus its steps are recorded, so doctor can close with one numbered list of
# what to run. Only warnings whose remedy can be stated as a command or a
# short instruction belong here; judgement calls stay plain warnings. Steps
# are printed verbatim, so the key-name-only / no-secret discipline of every
# other line applies to them too.
ACTION_REASONS=()
ACTION_STEPS=()

# chezmoi_apply_step PATH... — the step that applies these targets only.
# chezmoi fails where a target's parent directory is not there, unless -P
# tells it to apply the parents too. -P also gives the parents that are there
# the mode of the source, which a diff of PATH does not show, so it is only
# for the targets whose parent is missing; the others get a command of their
# own, ahead of it (#764). A PATH that is a directory brings every file below
# it.
chezmoi_apply_step() {
  local path there="" missing="" step=""
  for path in "$@"; do
    if [[ -d "${path%/*}" ]]; then
      there+=" $(shell_quote_safe "$path")"
    else
      missing+=" $(shell_quote_safe "$path")"
    fi
  done
  [[ -n "$there" ]] && step="chezmoi apply$there"
  [[ -n "$missing" ]] && step+="${step:+ && }chezmoi apply -P$missing"
  printf '$ %s\n' "$step"
}

# action REASON STEP...
# action_first REASON STEP... — the same, ahead of every action so far: for
# what must be done before the chezmoi apply that other actions name.
action() {
  local reason="$1" step steps=""
  shift
  warn_listed "$reason"
  for step in "$@"; do
    if [[ -n "$steps" ]]; then
      steps+=$'\n'
    fi
    steps+="$step"
  done
  ACTION_REASONS+=("$reason")
  ACTION_STEPS+=("$steps")
}

action_first() {
  local -a reasons steps
  reasons=(${ACTION_REASONS[@]+"${ACTION_REASONS[@]}"})
  steps=(${ACTION_STEPS[@]+"${ACTION_STEPS[@]}"})
  ACTION_REASONS=()
  ACTION_STEPS=()
  action "$@"
  ACTION_REASONS+=(${reasons[@]+"${reasons[@]}"})
  ACTION_STEPS+=(${steps[@]+"${steps[@]}"})
}

# action_slot — keep the next place in the list for one action whose facts are
# read last of all, right before the list is printed.
# action_in_slot [REASON STEP...] — put the action there; the place goes away
# when there is none.
action_slot() {
  ACTION_REASONS+=("")
  ACTION_STEPS+=("")
}

action_in_slot() {
  local -a reasons steps
  local i
  reasons=(${ACTION_REASONS[@]+"${ACTION_REASONS[@]}"})
  steps=(${ACTION_STEPS[@]+"${ACTION_STEPS[@]}"})
  ACTION_REASONS=()
  ACTION_STEPS=()
  for ((i = 0; i < ${#reasons[@]}; i++)); do
    if [[ -n "${reasons[$i]}" ]]; then
      ACTION_REASONS+=("${reasons[$i]}")
      ACTION_STEPS+=("${steps[$i]}")
    elif [[ $# -gt 0 ]]; then
      action "$@"
    fi
  done
}

# report_actions — print the numbered summary of everything `action`
# recorded (always printed, even under POLICY_REPORT_QUIET), then how many
# warnings it leaves out: "none" is only said when there are none of those
# either (#763).
report_actions() {
  local total i step line
  total="${#ACTION_REASONS[@]}"
  report_write 1 "[info] == next actions ($total) =="
  if [[ "$total" -eq 0 && "$POLICY_WARNINGS_UNLISTED" -eq 0 ]]; then
    report_write 1 "[ok] next actions: none"
    return 0
  fi
  for ((i = 0; i < total; i++)); do
    display_safe_into line "${ACTION_REASONS[$i]}"
    report_write 1 "[info] $((i + 1)). $line"
    while IFS= read -r step; do
      [[ -n "$step" ]] || continue
      display_safe_into line "$step"
      report_write 1 "        $line"
    done <<< "${ACTION_STEPS[$i]}"
  done
  if [[ "$POLICY_WARNINGS_UNLISTED" -gt 0 ]]; then
    report_write 1 "[warn] warnings with no step in this list: $POLICY_WARNINGS_UNLISTED (their [warn] lines are in the report without --actions-only)"
  fi
}

# The policy parsers below require mikefarah/yq v4. Fail closed and
# loudly on a missing binary or the unrelated Python "yq", so a wrong
# tool never silently parses nothing and passes vacuously.
require_yq() {
  if ! command -v yq >/dev/null 2>&1; then
    fail "yq not found; install mikefarah/yq v4 (brew install yq). See docs/policy-model.md"
    return 1
  fi
  local version major
  version="$(yq --version 2>/dev/null)"
  if [[ "$version" != *mikefarah* ]]; then
    fail "wrong yq variant: need mikefarah/yq v4, got: $(display_safe "${version:-unknown}")"
    return 1
  fi
  major="${version##*version }"
  major="${major#v}"
  major="${major%%.*}"
  if [[ ! "$major" =~ ^[0-9]+$ ]] || ((major < 4)); then
    fail "yq v4+ required, got: $(display_safe "$version")"
    return 1
  fi
  return 0
}

require_data_files() {
  local missing=0
  for file in "$PROFILES_FILE" "$MODULES_FILE" "$CAPABILITIES_FILE" "$PACKAGES_FILE" "$BACKUP_PATHS_FILE"; do
    if [[ ! -f "$file" ]]; then
      fail "missing data file: $file"
      missing=1
    fi
  done
  [[ "$missing" -eq 0 ]]
}

# stat mode (octal permission bits) portably across BSD (macOS) and GNU.
# BSD and GNU stat take different flags; pick by OS rather than chaining
# them, since `stat -f` means --file-system on GNU.
file_mode() {
  if [[ "$(uname)" == "Darwin" ]]; then
    stat -f '%Lp' "$1"
  else
    stat -c '%a' "$1"
  fi
}

# stat owner (numeric uid) portably, like file_mode.
file_owner_uid() {
  if [[ "$(uname)" == "Darwin" ]]; then
    stat -f '%u' "$1"
  else
    stat -c '%u' "$1"
  fi
}

# stat modification time (epoch seconds) portably, like file_mode.
file_mtime() {
  if [[ "$(uname)" == "Darwin" ]]; then
    stat -f '%m' "$1"
  else
    stat -c '%Y' "$1"
  fi
}

# utc_time_of EPOCH — EPOCH as private-backup.sh and its wrapper write a time
# (2026-06-19T00:00:00Z; BSD date -r, GNU date -d).
utc_time_of() {
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

# utc_epoch_of TIME — the epoch of TIME, a UTC time in that form; nothing for
# any other text. BSD date turns a day the month does not have into one of the
# next month, so the epoch must give TIME back.
utc_epoch_of() {
  local epoch
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 0
  epoch="$(date -j -u -f %Y-%m-%dT%H:%M:%SZ "$1" +%s 2>/dev/null || date -u -d "$1" +%s 2>/dev/null)" || return 0
  [[ "$(utc_time_of "$epoch" 2>/dev/null)" == "$1" ]] || return 0
  printf '%s' "$epoch"
}

# utc_time_age TIME NOW — how old TIME, a UTC time in that form, is at the
# epoch NOW: ", N days ago" or ", dated in the future"; nothing for any other
# text.
utc_time_age() {
  local epoch
  epoch="$(utc_epoch_of "$1")"
  [[ -n "$epoch" ]] || return 0
  if [[ "$2" -lt "$epoch" ]]; then
    printf ', dated in the future'
  else
    printf ', %s days ago' "$((($2 - epoch) / 86400))"
  fi
}

# launchd_plist_definition PLIST LABEL and launchd_loaded_definition TARGET
# (launchctl print's output on stdin) — the parts of a job's definition that
# both a plist and `launchctl print` show, in one form, so the two can be
# compared (#765): `program X`, a line per argument (`argument N X`),
# `PATH X`, `interval SECONDS` and `at KEY=N` for each key of the calendar
# time, sorted. Each prints nothing for what it does not read for certain, so
# that two definitions are never called the same, or different, by a guess.
# A plist: one of another Label, a value of another type than
# launchd.plist(5) names, a control character in a value (a line per value
# would hide it), more than one calendar time, a Program of its own, a key
# twice. An answer: only one that is TARGET's, and whose every line, to its
# closing brace, has a name and a form listed here for its block, is read,
# because a line launchctl words anew may be a schedule. The names are those
# it shows for a job in any state (a run in progress, a crash) that has the
# keys of the managed plists; a plist with another key, or a macOS with
# another line, needs its name here. KeepAlive, RunAtLoad and the timeouts
# are not compared: launchctl shows them in words of its own, or cut to a
# limit of its own. It escapes nothing, so a loaded value with line breaks
# and tabs that look like this output is read as such.
launchd_plist_definition() {
  local xml json keys out
  # plutil keeps one of two keys of the same name: the file must have as many
  # as are left (a file that is no XML has none).
  keys="$(LC_ALL=C awk '{ n += gsub(/<key/, "") } END { print n + 0 }' "$1" 2>/dev/null)" || return 0
  xml="$(plutil -convert xml1 -o - "$1" 2>/dev/null)" || return 0
  # JSON has one kind of number: a <real> would pass for an <integer>.
  [[ "$xml" != *"<real>"* ]] || return 0
  json="$(plutil -convert json -o - "$1" 2>/dev/null)" || return 0
  out="$(jq -r --arg label "${2-}" --argjson keys "$keys" 'def bad: error("not read");
    def text: if type == "string" and (test("[[:cntrl:]]") | not) then . else bad end;
    def count: if type == "number" and . == floor and . >= 0 and . < 1000000000 then tostring else bad end;
    if type != "object" or .Label != $label or has("Program") or ([.. | objects | length] | add) != $keys then bad else . end
    | .ProgramArguments as $args
    | ("program " + ($args[0] | text | if startswith("/") then . else bad end)),
      ($args | to_entries[] | "argument \(.key) " + (.value | text)),
      (if has("EnvironmentVariables") then .EnvironmentVariables
        | if type != "object" then bad elif has("PATH") then "PATH " + (.PATH | text) else empty end
        else empty end),
      (if has("StartInterval") then "interval " + (.StartInterval | count) else empty end),
      (if has("StartCalendarInterval") then .StartCalendarInterval
        | if type == "object" and length > 0 then to_entries[] else bad end
        | if IN(.key; "Month", "Day", "Weekday", "Hour", "Minute") then "at \(.key)=" + (.value | count) else bad end
        else empty end)' <<< "$json" 2>/dev/null)" || return 0
  LC_ALL=C sort <<< "$out"
}
launchd_loaded_definition() {
  # path is the block the line is in ("" for the outermost), indent its tabs.
  local line name op value item part=before path="" indent=$'\t' seen="|" out="" n=0 times=0
  local line_re='^([^/=]*[^/= ]) (=>?) (.*)$' seconds_re='^(0|[1-9][0-9]*) seconds$'
  local key_re='^"(Month|Day|Weekday|Hour|Minute)"$' count_re='^(0|[1-9][0-9]*)$'
  while IFS= read -r line; do
    if [[ "$part" == before ]]; then
      [[ "$line" == "$1 = {" ]] || return 0
      part=body
      continue
    elif [[ -z "$line" ]]; then
      # launchctl leaves lines empty between its blocks, never in one.
      [[ -z "$path" ]] || return 0
      continue
    fi
    [[ "$part" == body ]] || return 0
    if [[ "$line" == "${indent#?}}" ]]; then
      [[ -n "$path" ]] || part=after
      path="${path%/*}"
      indent="${indent#?}"
      continue
    fi
    # These hold for every line: as many tabs as its block has, no other
    # control character, and outside of the arguments a name told once.
    value="${line#"$indent"}"
    [[ "$line" == "$indent"* && "$value" != *[[:cntrl:]]* ]] || return 0
    if [[ "$path" == /arguments ]]; then
      out+="argument $n $value"$'\n'
      n=$((n + 1))
      continue
    fi
    [[ "$value" =~ $line_re ]] || return 0
    name="${BASH_REMATCH[1]}"
    op="${BASH_REMATCH[2]}"
    value="${BASH_REMATCH[3]}"
    # launchd makes up a trigger's name; a second trigger is not read.
    [[ "$path" != "/event triggers" ]] || name=trigger
    item="$path/$name"
    [[ "$seen" != *"|$item|"* ]] || return 0
    seen+="$item|"
    [[ "$value" != "{" ]] || op+="{"
    case "$item $op" in
      "/program =")
        [[ "$value" == /* ]] || return 0
        out+="program $value"$'\n'
        ;;
      "/run interval =")
        [[ "$value" =~ $seconds_re ]] || return 0
        out+="interval ${BASH_REMATCH[1]}"$'\n'
        ;;
      "/environment/PATH =>") out+="PATH $value"$'\n' ;;
      "/event triggers/trigger/descriptor/"*" =>")
        [[ "$name" =~ $key_re && "$value" =~ $count_re ]] || return 0
        out+="at ${name//\"/}=$value"$'\n'
        times=$((times + 1))
        ;;
      "/event triggers/trigger/stream =") [[ "$value" == com.apple.launchd.calendarinterval ]] || return 0 ;;
      "/arguments ={" | "/environment ={" | "/inherited environment ={" | "/default environment ={" \
        | "/event triggers ={" | "/event triggers/trigger =>{" | "/event triggers/trigger/descriptor ={" \
        | "/event channels ={" | '/event channels/"com.apple.launchd.calendarinterval" ={' \
        | "/resource coalition ={" | "/jetsam coalition ={")
        path="$item"
        indent+=$'\t'
        ;;
      "/environment/"*" =>" | "/inherited environment/"*" =>" | "/default environment/"*" =>")
        [[ "$name" != *" "* ]] || return 0
        ;;
      "/event triggers/trigger/keepalive =" | "/event triggers/trigger/service =" | "/event triggers/trigger/monitor =") ;;
      "/event channels/"*"/port =" | "/event channels/"*"/active =" | "/event channels/"*"/managed =" \
        | "/event channels/"*"/reset =" | "/event channels/"*"/hide =" | "/event channels/"*"/watching =") ;;
      "/"*" coalition/ID =" | "/"*" coalition/type =" | "/"*" coalition/state =" \
        | "/"*" coalition/active count =" | "/"*" coalition/name =") ;;
      "/active count =" | "/path =" | "/type =" | "/state =" | "/job state =" | "/domain =" | "/asid =" \
        | "/minimum runtime =" | "/base minimum runtime =" | "/exponential throttling grace limit =" | "/exit timeout =" \
        | "/runs =" | "/successive crashes =" | "/pid =" | "/immediate reason =" | "/forks =" | "/execs =" | "/initialized =" \
        | "/trampolined =" | "/started suspended =" | "/proxy started suspended =" | "/pended spawn =" | "/pended nondemand spawn =" \
        | "/checked allocations =" | "/checked allocations reason =" | "/checked allocations flags =" | "/sanitizer flags =" \
        | "/last exit code =" | "/last exit reason =" | "/last terminating signal =" | "/last jetsam exit details =" \
        | "/spawn type =" | "/spawn role =" | "/jetsam priority =" | "/jetsamproperties category =" | "/jetsam thread limit =" \
        | "/jetsam memory limit (active) =" | "/jetsam memory limit (active, soft) =" | "/jetsam memory limit (inactive) =" \
        | "/jetsam memory limit (inactive, soft) =" | "/jetsam memory limit (inactive, hard) =" | "/cpumon =" | "/properties =") ;;
      *) return 0 ;;
    esac
  done
  [[ "$part" == after && "$n" -gt 0 && "$seen" == *"|/program|"* && "$seen" == *"|/environment|"* ]] || return 0
  [[ "$seen" != *"|/event triggers|"* || ("$times" -gt 0 && "$seen" == *"|/event triggers/trigger/stream|"*) ]] || return 0
  printf '%s' "$out" | LC_ALL=C sort
}

# launchd_definition_state INSTALLED LOADED — compares the two forms above:
# `same`, `differs WHAT` (the kinds of line that are not the same),
# `no-installed` or `no-loaded` (not read, so nothing to compare).
launchd_definition_state() {
  local kind what=""
  if [[ -z "$1" ]]; then
    printf 'no-installed\n'
  elif [[ -z "$2" ]]; then
    printf 'no-loaded\n'
  elif [[ "$1" == "$2" ]]; then
    printf 'same\n'
  else
    for kind in program argument PATH interval at; do
      [[ "$(grep "^$kind " <<< "$1" || true)" == "$(grep "^$kind " <<< "$2" || true)" ]] || what="$what, $kind"
    done
    printf 'differs %s\n' "${what#, }"
  fi
}

# launchd_job_answer RC — what `launchctl print gui/<uid>/<label>` said about
# a job (#765), from its exit status RC (empty: no answer in time) and its
# output on stdin. Prints three lines, none of them empty: the kind, the
# job's state, and how its last run ended ("-" where there is nothing).
#   loaded      RC 0 with the job's own state line. The state is launchctl's
#               word; the end is `exit N` (with launchctl's name for N),
#               `signal S`, `none` (no run has ended), or `unknown`
#               (launchctl shows neither a code nor a signal: a run ended by
#               a signal has no exit code line)
#   no-state    RC 0 without that line
#   not-loaded  exit 113: launchctl knows no such job
#   no-answer   no answer in time
#   failed      any other exit status
# Only the job's own lines count, which start with one tab: nested blocks
# (endpoints, coalitions) have state lines of their own, indented further.
launchd_job_answer() {
  local line state="" code="" signal="" end
  case "$1" in
    0) ;;
    113) printf 'not-loaded\n-\n-\n'; return 0 ;;
    "") printf 'no-answer\n-\n-\n'; return 0 ;;
    *) printf 'failed\n-\n-\n'; return 0 ;;
  esac
  while IFS= read -r line; do
    case "$line" in
      $'\tstate = '*) [[ -n "$state" ]] || state="${line#$'\tstate = '}" ;;
      $'\tlast exit code = '*) [[ -n "$code" ]] || code="${line#$'\tlast exit code = '}" ;;
      $'\tlast terminating signal = '*) [[ -n "$signal" ]] || signal="${line#$'\tlast terminating signal = '}" ;;
    esac
  done
  if [[ -z "$state" ]]; then
    printf 'no-state\n-\n-\n'
    return 0
  fi
  if [[ -n "$signal" ]]; then
    end="signal $signal"
  elif [[ "$code" == "(never exited)" ]]; then
    end=none
  elif [[ -n "$code" ]]; then
    end="exit $code"
  else
    end=unknown
  fi
  printf 'loaded\n%s\n%s\n' "$state" "$end"
}

# path_facts PATH — what codex_requirements_state takes for one path:
# "absent" (absence confirmed), "unknown" (neither there nor confirmed
# absent, or owner / mode unreadable), or "<kind> <uid> <mode>" with kind
# link (checked first: a link is never followed), file, dir or other.
path_facts() {
  local path="$1" kind uid mode
  if [[ -L "$path" ]]; then
    kind="link"
  elif [[ -f "$path" ]]; then
    kind="file"
  elif [[ -d "$path" ]]; then
    kind="dir"
  elif [[ -e "$path" ]]; then
    kind="other"
  elif absence_confirmed "$path"; then
    printf 'absent\n'
    return 0
  else
    printf 'unknown\n'
    return 0
  fi
  uid="$(file_owner_uid "$path" 2>/dev/null)" || uid=""
  mode="$(file_mode "$path" 2>/dev/null)" || mode=""
  if [[ -z "$uid" || -z "$mode" ]]; then
    printf 'unknown\n'
    return 0
  fi
  printf '%s %s %s\n' "$kind" "$uid" "$mode"
}
# requirements_bytes_same FILE_FACTS DIR_FACTS FILE SRC — the SAME that
# codex_requirements_state takes: 1 when FILE's bytes equal SRC's, 0 when
# they differ, "unknown" otherwise. FILE is compared only when its facts
# (path_facts) say a regular file in a directory, neither a link, and SRC is
# a regular file that is not a link: a link would be followed and a FIFO
# would block cmp. cmp exits 1 on a difference and 2 on an error (an
# unreadable file); only 1 is a difference.
requirements_bytes_same() {
  local file_facts="$1" dir_facts="$2" file="$3" src="$4" rc=0
  if [[ "$file_facts" != "file "* || "$dir_facts" != "dir "* || ! -f "$src" || -L "$src" ]]; then
    printf 'unknown\n'
    return 0
  fi
  cmp -s "$file" "$src" </dev/null 2>/dev/null || rc=$?
  case "$rc" in
    0) printf '1\n' ;;
    1) printf '0\n' ;;
    *) printf 'unknown\n' ;;
  esac
}

# codex_requirements_state FILE DIR SAME — the judgment of doctor's "Codex
# managed requirements" section (#641) on collected facts; doctor collects
# them for /etc/codex/requirements.toml and its directory. FILE and DIR are
# each "absent", "unknown" (could not tell), or "<kind> <uid> <mode>" with
# kind file / dir / link / other, the numeric owner and the octal mode. SAME
# is 1 when the file's bytes equal the repo's system/codex/requirements.toml,
# 0 when they differ, and "unknown" when either could not be read. Codex
# reads the file from a root-owned place so that the user cannot weaken it,
# so a file or directory that someone other than root can change counts
# against it. Prints one state:
#   missing        no file (directory or not)
#   unchecked      the file or its directory could not be looked at, or the
#                  bytes could not be compared
#   not-regular    the path is a link, a directory or anything but a file
#   not-root       the file or the directory is not owned by root (uid 0)
#   writable       the file or the directory is writable by group or others
#   differs        the bytes differ from the repo's file
#   ok             a root-owned file, unwritable by others, in a root-owned
#                  directory unwritable by others, with the repo's bytes
codex_requirements_state() {
  local file="$1" dir="$2" same="$3" kind uid mode dkind duid dmode
  if [[ "$file" == absent ]]; then
    printf 'missing\n'
    return 0
  fi
  if [[ "$file" == unknown || "$dir" == unknown || "$dir" == absent ]]; then
    printf 'unchecked\n'
    return 0
  fi
  read -r kind uid mode <<< "$file"
  read -r dkind duid dmode <<< "$dir"
  if [[ ! "$uid" =~ ^[0-9]+$ || ! "$mode" =~ ^[0-7]{3,4}$ || ! "$duid" =~ ^[0-9]+$ || ! "$dmode" =~ ^[0-7]{3,4}$ ]]; then
    printf 'unchecked\n'
    return 0
  fi
  if [[ "$kind" != file || "$dkind" != dir ]]; then
    printf 'not-regular\n'
    return 0
  fi
  if [[ "$uid" != 0 || "$duid" != 0 ]]; then
    printf 'not-root\n'
    return 0
  fi
  # The group and other write bits (the last two digits of the mode).
  if (( (8#$mode & 8#022) != 0 || (8#$dmode & 8#022) != 0 )); then
    printf 'writable\n'
    return 0
  fi
  case "$same" in
    1) printf 'ok\n' ;;
    0) printf 'differs\n' ;;
    *) printf 'unchecked\n' ;;
  esac
}

# report_codex_requirements_state STATE FILE DIR SRC — turn the judgment into
# doctor's report. The paths are supplied by doctor; this function never
# chooses an installed path or reads the file. Keep the install and repair
# steps with their corresponding messages so both are tested together.
report_codex_requirements_state() {
  local state="$1" file="$2" dir="$3" src="$4" install repair
  install="sudo mkdir -p $dir && sudo install -m 0644 -o root -g wheel $(shell_quote_safe "$src") $file"
  repair="sudo chown root:wheel $dir $file && sudo chmod 0755 $dir && sudo chmod 0644 $file"
  case "$state" in
    ok)
      ok "Codex managed requirements: $file is the repo's system/codex/requirements.toml, root-owned and not writable by others (deny_read keeps ~/.ssh, ~/.aws and other apps' data in ~/Library/Containers and ~/Library/Group Containers from Codex's sandboxed commands)" ;;
    missing)
      action "Codex managed requirements not installed: $file is absent, so Codex's sandboxed commands can read ~/.ssh, ~/.aws and other apps' data (docs/ai-environment-boundary.md)" \
        "\$ $install" ;;
    differs)
      action "Codex managed requirements differ from the repo: $file is not the repo's system/codex/requirements.toml (contents not shown; diff them, then reinstall)" \
        "\$ $install" ;;
    not-regular)
      warn "Codex managed requirements not checked as installed: $file is not a regular file in a directory (a link or anything else). Look at what is there, remove it, then install (docs/ai-environment-boundary.md)" ;;
    not-root)
      action "Codex managed requirements can be weakened: $file or $dir is not owned by root, so someone other than root can change what Codex enforces" \
        "\$ $repair" ;;
    writable)
      action "Codex managed requirements can be weakened: $file or $dir is writable by group or others" \
        "\$ $repair" ;;
    *)
      warn "Codex managed requirements not checked: $file or its directory could not be looked at, or its bytes could not be compared with the repo's file" ;;
  esac
}

# lima_dns_forward_state RC LINES — the judgment of doctor's check that no
# Colima VM forwards its DNS server to this host (#676), on what
# `lsof -nP -Fpcn -iTCP -sTCP:LISTEN` printed: LINES, one lsof field per
# line (p<pid>, c<command>, f<fd>, n<address>:<port>), and its exit status
# RC (empty when it gave no answer in time). Lima reads its global override
# (the rule that keeps a VM's port 53 in the VM, #658) only when a VM
# starts, so a VM started before the override still forwards the port, and
# its host agent, limactl, listens on the host's port 53
# (docs/otel-backend.md). Every listening TCP socket is asked for, not port
# 53 alone: lsof exits 1 both when nothing matches and when it fails, so
# only a full listing (exit 0, at least one process) can show that no
# limactl is on port 53. Prints the state on the first line:
#   forwarded   a limactl process listens on TCP port 53; each next line is
#               "PID ADDRESS..." for one such process (the addresses as lsof
#               printed them, port included)
#   clear       lsof listed this host's listening sockets, and none on port
#               53 is a limactl process's
#   unchecked   no answer in time, a non-zero exit, or a listing that is
#               not exactly the shape below (Codex review, PR #689: each
#               part missing, empty or out of place had let a socket on
#               port 53 pass for clear, or an unreadable one for forwarded)
# The listing must be one or more processes, each a pid line (p and
# digits), one command line (c and a command, not empty), then one or more
# sockets, each a descriptor line (f and digits) followed by a name line (n
# and <address>:<port>, a listening socket's: no "->" to a peer). That is
# the order lsof prints them in; anything else is unchecked, never read as
# far as it goes.
lima_dns_forward_state() {
  local rc="$1" lines="$2" line field val want=p pid="" cmd="" i at
  local pids=() addrs=() num_re='^[0-9]+$' name_re='^[^[:space:]]+:[0-9]+$'
  if [[ "$rc" != 0 ]]; then
    printf 'unchecked\n'
    return 0
  fi
  # want: what may come next — p (a process; only at the start), c (its
  # command), f (its first socket), n (a socket's name), or fp (after a
  # whole socket: another socket, another process or the end).
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    field="${line:0:1}"
    val="${line:1}"
    case "$want:$field" in
      p:p | fp:p)
        [[ "$val" =~ $num_re ]] || { printf 'unchecked\n'; return 0; }
        pid="$val"
        want=c
        ;;
      c:c)
        [[ -n "$val" ]] || { printf 'unchecked\n'; return 0; }
        cmd="$val"
        want=f
        ;;
      f:f | fp:f)
        [[ "$val" =~ $num_re ]] || { printf 'unchecked\n'; return 0; }
        want=n
        ;;
      n:n)
        if [[ ! "$val" =~ $name_re || "$val" == *'->'* ]]; then
          printf 'unchecked\n'
          return 0
        fi
        want=fp
        [[ "$cmd" == limactl && "$val" == *:53 ]] || continue
        at=""
        for ((i = 0; i < ${#pids[@]}; i++)); do
          [[ "${pids[$i]}" == "$pid" ]] && at="$i"
        done
        if [[ -z "$at" ]]; then
          pids+=("$pid")
          addrs+=("$val")
        else
          addrs[at]="${addrs[$at]} $val"
        fi
        ;;
      *)
        printf 'unchecked\n'
        return 0
        ;;
    esac
  done <<< "$lines"
  # Only a whole last socket ends a listing (no process at all, or one cut
  # short, is unchecked).
  if [[ "$want" != fp ]]; then
    printf 'unchecked\n'
  elif [[ "${#pids[@]}" -eq 0 ]]; then
    printf 'clear\n'
  else
    printf 'forwarded\n'
    for ((i = 0; i < ${#pids[@]}; i++)); do
      printf '%s %s\n' "${pids[$i]}" "${addrs[$i]}"
    done
  fi
}

# lima_instance_presence LIMA_HOME — whether Colima has any VM instance under
# LIMA_HOME (Colima's is ~/.colima/_lima: an instance directory colima or
# colima-<profile> for every VM ever created), so that doctor runs lsof only
# where a VM can exist. Prints one state:
#   present     an instance directory is there
#   none        LIMA_HOME is absent for certain, or a directory this user
#               can list with no instance directory in it
#   unchecked   LIMA_HOME is there but is no directory this user can list,
#               or its absence cannot be confirmed (Codex review, PR #689:
#               a home that cannot be listed is no proof of "no VM")
lima_instance_presence() {
  local home="$1" inst
  if [[ -d "$home" ]]; then
    if [[ ! -r "$home" || ! -x "$home" ]]; then
      printf 'unchecked\n'
      return 0
    fi
    for inst in "$home"/colima*; do
      if [[ -d "$inst" ]]; then
        printf 'present\n'
        return 0
      fi
    done
    printf 'none\n'
  elif [[ ! -e "$home" && ! -L "$home" ]] && absence_confirmed "$home"; then
    printf 'none\n'
  else
    printf 'unchecked\n'
  fi
}

# lima_instance_for_pid PID LIMA_HOME — the name of the Colima VM whose Lima
# host agent has PID: the instance directory under LIMA_HOME (Colima's is
# ~/.colima/_lima) whose ha.pid holds PID. Colima names the instances
# colima (the default profile) and colima-<profile>; no other directory is
# taken, and a link is not followed. Prints nothing when no instance's
# ha.pid holds PID (a stale or unreadable pid file, or a limactl that is no
# host agent).
lima_instance_for_pid() {
  local pid="$1" home="$2" f name got name_re='^colima(-[A-Za-z0-9._-]+)?$'
  for f in "$home"/*/ha.pid; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    name="${f%/ha.pid}"
    [[ ! -L "$name" ]] || continue
    name="${name##*/}"
    [[ "$name" =~ $name_re ]] || continue
    got=""
    IFS= read -r got < "$f" 2>/dev/null || [[ -n "$got" ]] || continue
    if [[ "$got" == "$pid" ]]; then
      printf '%s\n' "$name"
      return 0
    fi
  done
  return 0
}

# lima_vm_restart_steps INSTANCE LOGIN_SERVICE CI_JOB CI_PLIST DOMAIN — the steps
# that start the Colima VM INSTANCE (a Lima instance name) again, so that it
# reads Lima's override, one "$ command" per line, in the order
# docs/otel-backend.md gives ("Colima の動き"). The default VM (instance
# colima) that brew services keeps running (LOGIN_SERVICE 1) is stopped
# through the service first: `brew services stop` alone leaves the VM
# running (measured, 2026-11-30). The CI runner's VM (colima-ci) starts with
# --save-config=false (docs/ci-runner-vm.md), and its steps follow CI_JOB,
# what launchd says of its autostart job (docs/ci-runner-autostart.md; plist
# CI_PLIST, launchd domain DOMAIN = gui/<uid>):
#   loaded   the job goes down first and comes back last: launchd would start
#            the wrapper again within a minute, and a runner may be running
#            under it (Codex review, PR #689). The wrapper starts the VM with
#            the managed settings and checks the guard.
#   down     no job to touch. One a person took down for this login (its plist
#            stays) must not come back with the VM (#806).
#   unknown  neither is known to be right, so the step is to ask launchctl
#            (Codex review, PR #734).
# An empty INSTANCE (no VM doctor could name) gets `colima list`, to see
# which VMs run.
lima_vm_restart_steps() {
  local inst="$1" service="$2" ci_job="$3" ci_plist="$4" domain="$5" profile
  case "$inst" in
    colima)
      if [[ "$service" == 1 ]]; then
        printf '%s\n' '$ brew services stop colima' '$ colima stop' '$ brew services start colima'
      else
        printf '%s\n' '$ colima stop' '$ colima start'
      fi
      ;;
    colima-ci)
      case "$ci_job" in
        loaded)
          printf '%s\n' "\$ launchctl bootout $domain/local.dotfiles.ci-runner" '$ colima stop --profile ci' \
            "\$ launchctl bootstrap $domain $(shell_quote_safe "$ci_plist")"
          ;;
        down)
          printf '%s\n' '$ colima stop --profile ci' '$ colima start --profile ci --save-config=false'
          ;;
        *)
          printf '%s\n' "\$ launchctl print $domain/local.dotfiles.ci-runner   # loaded, or not (exit 113): then the steps for it in docs/ci-runner-vm.md"
          ;;
      esac
      ;;
    colima-?*)
      profile="$(shell_quote_safe "${inst#colima-}")"
      printf '%s\n' "\$ colima stop --profile $profile" "\$ colima start --profile $profile"
      ;;
    *)
      printf '%s\n' '$ colima list'
      ;;
  esac
}

# lima_vm_restart_note INSTANCE CI_JOB — what the reason says about those
# steps, where the CI runner's autostart job decides them: one line, or none.
lima_vm_restart_note() {
  [[ "$1" == colima-ci ]] || return 0
  case "$2" in
    loaded) printf '%s\n' " (the CI runner's autostart job goes down first and brings the VM back, which cuts off a CI job it is running: do it while the runner is idle)" ;;
    down) ;;
    *) printf '%s\n' " (the steps depend on whether the CI runner's autostart job is loaded, and that could not be read)" ;;
  esac
}

# report_lima_dns_forward JUDGMENT RC DEADLINE LIMA_HOME OVERRIDE
# LOGIN_SERVICE CI_JOB CI_PLIST DOMAIN — turn lima_dns_forward_state's output
# (JUDGMENT, from an lsof that exited RC; DEADLINE is the probe's limit in
# seconds) into doctor's report: one action per forwarding process, naming
# its VM when an instance's ha.pid under LIMA_HOME tells it, with that VM's
# restart steps (lima_vm_restart_steps: LOGIN_SERVICE, CI_JOB, CI_PLIST,
# DOMAIN).
# When OVERRIDE (the managed file) is not a file, restarting alone would
# forward the port again, so its apply comes first. "clear" says only what
# lsof showed: a stopped VM forwards nothing either way.
report_lima_dns_forward() {
  local judgment="$1" rc="$2" deadline="$3" home="$4" override="$5" service="$6" ci_job="$7" ci_plist="$8" domain="$9"
  local line pid addrs inst why who note step
  local lead=() steps=()
  case "${judgment%%$'\n'*}" in
    clear)
      ok "Lima override: no limactl process listens on this host's TCP port 53"
      ;;
    forwarded)
      if [[ -f "$override" ]]; then
        why="Lima reads the override that keeps the port in the VM ($override) only when a VM starts, so the VM must start again"
      else
        why="the Lima override that keeps the port in the VM ($override) is missing; apply it, then start the VM again"
        lead=("$(chezmoi_apply_step "$override")")
      fi
      while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        pid="${line%% *}"
        addrs="${line#* }"
        inst="$(lima_instance_for_pid "$pid" "$home")"
        note=""
        if [[ -n "$inst" ]]; then
          who="the Colima VM $inst forwards its DNS port 53 to this host (limactl pid $pid listens on ${addrs// /, })"
          note="$(lima_vm_restart_note "$inst" "$ci_job")"
        else
          who="a limactl process (pid $pid) listens on this host's TCP port 53 (${addrs// /, }), and no Colima VM's ha.pid names it (colima list shows which VMs run)"
        fi
        steps=()
        while IFS= read -r step; do
          steps+=("$step")
        done < <(lima_vm_restart_steps "$inst" "$service" "$ci_job" "$ci_plist" "$domain")
        action "Lima override not in effect: $who — $why$note" ${lead[@]+"${lead[@]}"} ${steps[@]+"${steps[@]}"}
      done <<< "${judgment#*$'\n'}"
      ;;
    *)
      warn "Lima override not checked: lsof did not list this host's listening TCP sockets in a form doctor reads (exit ${rc:-none within ${deadline}s}), so a VM forwarding its DNS port 53 cannot be ruled out"
      ;;
  esac
}

# absence_confirmed PATH — whether PATH is absent for certain, for a caller
# that saw nothing there. [[ -e ]] / [[ -L ]] are false for a path under a
# directory without search permission too, and that file may exist (#414).
# The reason the parent cannot be entered tells them apart (the kernel
# resolves every component, symlinks included): ENOENT (a component is
# missing) and ENOTDIR (a component is not a directory) mean the path cannot
# exist; EACCES, ELOOP and the rest mean it could not be checked. bash's own
# cd reports the reason, so no tool on PATH (whose message format varies) is
# read; under LC_ALL=C the message ends with the strerror text, matched at
# the end only (the message carries the path, never echoed). A parent it can
# enter leaves only the last component, where the caller saw nothing. The
# parent is PATH up to its last slash: "/" for a top-level absolute path,
# the current directory for a PATH without a slash. CDPATH is cleared: an
# inherited one would send a relative parent to a same-named directory
# elsewhere. cd -P resolves the parent as the kernel does for the file: the
# default logical cd drops "link/.." as text and would check another
# directory (Codex review, PR #426). Only the parent is checked, so a caller
# rules out a symlink at PATH first (one whose target cannot be reached is
# not absent). Shared by private-backup (declared paths, the local
# supplement, #421) and doctor (lingering hook files, #439).
absence_confirmed() {
  local parent=. err
  case "$1" in
    */*) parent="${1%/*}"; [[ -n "$parent" ]] || parent=/ ;;
  esac
  err="$( (LC_ALL=C; CDPATH=; cd -P -- "$parent") 2>&1)" && return 0
  case "$err" in
    *": No such file or directory" | *": Not a directory") return 0 ;;
  esac
  return 1
}

# strict_json_def — a jq definition: with jq -R -s, `strict_json` is the value
# of the input when that is one strict JSON text, else an error (Codex review,
# PR #513 / #521). yq -p json takes a missing comma, several documents and an
# empty file, and jq's own parser takes number literals JSON does not have
# (NaN, Infinity, 01, .5 and +1 in jq 1.7.1). So every bare token outside the
# strings must be true / false / null or a JSON number: the strings go first,
# and the split is on JSON's four whitespace characters and the six
# structural ones, so a BOM or a form feed is left as a bad token. Then
# fromjson parses the text, refusing a structural error and a second value.
# macOS ships /usr/bin/jq.
# shellcheck disable=SC2016 # $raw is jq's
strict_json_def='def strict_json:
  . as $raw
  | if ($raw
      | gsub("\"(?:[^\"\\\\]|\\\\.)*\""; " ")
      | [splits("[ \t\n\r{}\\[\\]:,]+")]
      | map(select(. != ""))
      | all(test("^(?:true|false|null|-?(?:0|[1-9][0-9]*)(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)$")))
    then $raw | fromjson
    else error("not strict JSON")
    end;
'

# claude_hooks_switch_state FILE — whether FILE, a Claude Code settings.json,
# turns every hook off with a top-level disableAllHooks (#766): `off` for true,
# `on` for false, null and without it, `absent` when there is no such file,
# `unreadable` when that cannot be told, it is not one strict JSON object, or
# the key has any other value.
claude_hooks_switch_state() {
  local value
  if [[ ! -e "$1" && ! -L "$1" ]]; then
    if absence_confirmed "$1"; then
      printf 'absent\n'
    else
      printf 'unreadable\n'
    fi
  elif [[ -f "$1" ]] && value="$(jq -R -s -r "$strict_json_def"'
      strict_json
      | if type != "object" then error("no object") else .disableAllHooks end
      | if . == true then "off"
        elif . == false or . == null then "on"
        else error("no boolean")
        end' 2>/dev/null < "$1")"; then
    printf '%s\n' "$value"
  else
    printf 'unreadable\n'
  fi
}

# deployed_executable PATH — whether a script another repo deploys can run: a
# regular file this user can execute, and read, since the interpreter opens
# it (mode 0100 starts and fails). A directory is executable too (#766).
deployed_executable() {
  [[ -f "$1" && -r "$1" && -x "$1" ]]
}

# hook_registration_state FILE BODY... — whether FILE, a Claude Code
# settings.json or a Codex hooks.json, registers a hook that runs one of the
# BODYs, each the end of a body's path (#766). It does not read shell, and it
# says that none is left only of a file it knows in full. Known are, under
# "hooks", events of groups with no field but matcher and hooks, of command
# hooks with no field but type, command, timeout, async and statusMessage, all
# with a plain command: path characters, blanks and quoted strings of them,
# with at most one of the two redirects the templates write (` 2>/dev/null`,
# ` >/dev/null 2>&1`) at the end. The shell runs what such a command names.
# Any other text or field (args, env) can put a name together as it runs
# (personal-*, $A$B, a quote inside quotes as in ruby -e 'exec "a" "b"'), so a
# name not found there says nothing. The status message, matcher and type of a
# known hook run nothing and are left out.
#   registered  a known hook whose command is a BODY's absolute path, bare or
#               in single quotes (a quote in it as '\''), with at most `exec `
#               before it and one of the two redirects after it
#   mentioned   anything else under "hooks", whatever its shape, holds the
#               file name of a BODY: it may run it, or not. Quotes,
#               backslashes and line continuations are taken off for the
#               search, and case does not count, as in the file system. In a
#               plain text a longer name (my-…, …-local, ….bak, …~) and a
#               directory of the name (…/x) are another file, unless the name
#               starts an option (env -Sname runs name). A
#               file name without a `-` is a common word (Bridge One's touch,
#               #779): it counts when the BODY's first directory is named
#               too, in any text there and in any order (env -P DIR touch)
#   unread      none holds one, but not all there is known: not judged
#   none        all there is known, and none holds one. What a program under
#               another name does (a wrapper, a link) is not seen, nor what a
#               hook gets from outside "hooks" (an env, a PATH, a working
#               directory, another file), nor a name another language puts
#               together without quotes
#   no-json     the file is not one strict JSON object, and its text holds a
#               BODY: it may register it
#   no-jq       there is no jq that runs, so the file is not judged
#   unreadable  not one strict JSON object, with no BODY in its text, or not
#               a regular file, which is never opened (a FIFO would block)
hook_registration_state() {
  local file="$1" state body body_args=()
  shift
  if [[ -f "$file" ]]; then
    if state="$(jq -R -s -r "$strict_json_def"'
        strict_json
        | if type != "object" then error("no object") else . end
        | def pattern: gsub("\\."; "\\.");
          def bare: gsub("\\\\\\n|[\"\u0027\\\\]"; "");
          def names($name; $next): .plain as $plain | .text | (., bare)
            | if $plain
              then test("(?:(?<![A-Za-z0-9._~-])|(?<![A-Za-z0-9._~/-])-[A-Za-z0-9._~-]*)" + $name + "(?![A-Za-z0-9._~" + $next + "-])"; "i")
              else test($name; "i") end;
          ("(?:" + ($ARGS.positional | map(pattern) | join("|")) + ")") as $body
          | "(?: 2>/dev/null| >/dev/null 2>&1)?\\z" as $quiet
          | "[A-Za-z0-9 \\t/._~-]" as $char
        | def fields($known): type == "object" and keys - $known == [];
          def may($key; $kind): (has($key) | not) or (.[$key] | type == $kind);
          def unknown: {text: ""}, (.. | strings, (objects | keys[]) | {text: .});
          def of_hook:
            if fields(["async", "command", "statusMessage", "timeout", "type"])
              and .type == "command" and (.command | type == "string")
              and may("async"; "boolean") and may("timeout"; "number") and may("statusMessage"; "string")
            then .command
              | {text: ., known: true, plain: test("\\A(?:" + $char + "|\"" + $char + "*\"|\u0027" + $char + "*\u0027)*" + $quiet)}
            else unknown end;
          def of_group:
            if fields(["hooks", "matcher"]) and may("matcher"; "string") and (.hooks | type == "array")
            then .hooks[] | of_hook else unknown end;
          def of_event:
            if (.key | test("\\A[A-Za-z]+\\z")) and (.value | type == "array")
            then .value[] | of_group else unknown end;
          [if has("hooks") then .hooks | if type == "object" then to_entries[] | of_event else unknown end else empty end] as $texts
        | if any($texts[] | select(.known) | .text;
              test("\\A(?:exec )?/(?:[^\\s\"\u0027\u0060\\\\;&|<>()$#*?!\\[\\]{}]*/)?" + $body + $quiet)
              or test("\\A(?:exec )?\u0027/(?:(?:[^\u0027]|\u0027\\\\\u0027\u0027)*/)?" + $body + "\u0027" + $quiet))
          then "registered"
          elif any($ARGS.positional[] | split("/") | map(pattern);
              . as $path
              | any($texts[]; names($path[-1]; "/"))
                and (($path[-1] | contains("-")) or any($texts[]; names($path[0]; ""))))
          then "mentioned"
          elif any($texts[]; .plain | not) then "unread"
          else "none"
          end' --args "$@" 2>/dev/null < "$file")"; then
      printf '%s\n' "$state"
      return 0
    fi
    if ! jq -n . >/dev/null 2>&1; then
      printf 'no-jq\n'
      return 0
    fi
    for body in "$@"; do
      body_args+=(-e "$body")
    done
    if grep -Fq "${body_args[@]}" "$file" 2>/dev/null; then
      printf 'no-json\n'
      return 0
    fi
  fi
  printf 'unreadable\n'
}

# permission_hooks_naming FILE LAUNCHER — how many PermissionRequest hooks of
# FILE, a Claude Code settings.json, name LAUNCHER, an absolute path, in their
# command (as it is, or in single quotes), and the form of a single one:
#   0 none    no command names it
#   1 exec    its entry is the one Bridge One's deploy prints and compares
#             with: matcher "*" and this one command hook, timeout 600 and no
#             other key, whose command is exec, the path and ` 2>/dev/null`.
#             The path may be bare when it needs no quotes, and the redirect
#             left out
#   1 shell   the same without exec, as deploy printed it before #740
#   1 other   anything else. It may not run at all (exec echo '<path>') or
#             bring no decision back (async, asyncRewake, >/dev/null), and
#             listing what must not be there misses the next one (Codex
#             review, PR #782)
#   N several two or more
# Fails when FILE is not one strict JSON object, cannot be read, or jq does
# not run: a lenient reader would turn a file Claude Code cannot load into "no
# registration" or "registered" (Codex review, PR #513). jq's error names part
# of the file, so stderr is dropped (2>/dev/null before the <, so a failing
# open is silent too).
permission_hooks_naming() {
  local quoted
  # As .chezmoitemplates/shell-word renders a path with a quote in it (sed:
  # bash 3.2 keeps the quotes of a ${//} replacement). The path that needs
  # none is told by the same characters as there.
  quoted="'$(printf '%s' "$2" | sed "s/'/'\\\\''/g")'"
  jq -R -s -r --arg l "$2" --arg q "$quoted" "$strict_json_def"'
    strict_json
    | if type == "object" then . else error("not one JSON object") end
    | [.hooks | objects | .PermissionRequest | arrays | .[] | objects | . as $entry
        | .hooks | arrays | .[] | objects
        | select(.command | type == "string" and (contains($l) or contains($q))) | $entry]
    | if length == 0 then "0 none"
      elif length > 1 then "\(length) several"
      else .[0] as $entry
        | [$q, ($l | select(test("\\A[A-Za-z0-9_@%+=:,./-]+\\z"))) | ., . + " 2>/dev/null"] as $words
        | def printed($start): any($words[];
            {matcher: "*", hooks: [{type: "command", command: ($start + .), timeout: 600}]} == $entry);
          if printed("exec ") then "1 exec"
          elif printed("") then "1 shell"
          else "1 other"
          end
      end' 2>/dev/null < "$1"
}

# The streamdeck-heal module's tool (#653): scripts/streamdeck-heal-build.sh
# builds the repo's system/streamdeck-heal/reenum.c into
# ~/.local/libexec/dotfiles/$STREAMDECK_HEAL_TOOL_NAME, next to a record of
# the source's sha256 (<tool>.source-sha256) that doctor compares with the
# repo's source. A person builds it; chezmoi apply never does.
# shellcheck disable=SC2034 # read by doctor.sh and streamdeck-heal-build.sh
STREAMDECK_HEAL_TOOL_NAME=streamdeck-reenum

# streamdeck_heal_source_sha256 FILE — the sha256 of FILE (64 lowercase
# hex), as the build records it and doctor compares it.
streamdeck_heal_source_sha256() {
  shasum -a 256 < "$1" | awk '{print $1}'
}

# streamdeck_heal_tool_state TOOL RECORD WANT — the judgment of doctor's
# "Stream Deck heal" section on the built tool: TOOL the tool's path, RECORD
# its source record's path, WANT the sha256 of the repo's source (empty when
# that could not be read). A tool nobody built is the module's resting
# state, not a fault. Prints one state:
#   missing     nothing at TOOL, for certain
#   unchecked   the repo's source could not be read (WANT not a sha256), or
#               whether TOOL is there cannot be told
#   broken      TOOL is no regular executable file (a link, a directory, no
#               execute bit), or its record is not a regular file holding
#               exactly one sha256 and at most a final newline (the whole
#               file is read, not its first line; Codex review, PR #690)
#   stale       the record names another source than the repo's
#   current     a regular executable file built from the repo's source
# Nothing is run: TOOL and RECORD are only looked at, the record only read.
streamdeck_heal_tool_state() {
  local tool="$1" record="$2" want="$3" got="" size sum_re='^[0-9a-f]{64}$'
  # Bytes, not characters: ${#got} below is compared with the file's size.
  local LC_ALL=C
  if [[ ! -e "$tool" && ! -L "$tool" ]]; then
    if absence_confirmed "$tool"; then
      printf 'missing\n'
    else
      printf 'unchecked\n'
    fi
    return 0
  fi
  if [[ ! "$want" =~ $sum_re ]]; then
    printf 'unchecked\n'
    return 0
  fi
  if [[ -L "$tool" || ! -f "$tool" || ! -x "$tool" || -L "$record" || ! -f "$record" ]]; then
    printf 'broken\n'
    return 0
  fi
  # The whole record: 64 bytes, or 65 with a final newline. read -d '' takes
  # it all, except that it stops at a NUL: a string shorter than the file
  # means one, and is broken (Codex review, PR #690: the sha256 and one NUL
  # passed the size). 2>/dev/null first: a record that cannot be opened is
  # broken, not noise.
  size="$(wc -c 2>/dev/null < "$record" | tr -d ' ')" || size=""
  if [[ "$size" != 64 && "$size" != 65 ]]; then
    printf 'broken\n'
    return 0
  fi
  IFS= read -r -d '' got 2>/dev/null < "$record" || true
  if [[ "${#got}" != "$size" ]]; then
    printf 'broken\n'
    return 0
  fi
  got="${got%$'\n'}"
  if [[ ! "$got" =~ $sum_re ]]; then
    printf 'broken\n'
  elif [[ "$got" != "$want" ]]; then
    printf 'stale\n'
  else
    printf 'current\n'
  fi
}

# report_streamdeck_heal_tool STATE TOOL — turn the judgment into doctor's
# report. The build step is the repo's build script; keep it with the
# messages so both are tested together.
report_streamdeck_heal_tool() {
  local state="$1" tool="$2" build
  build="\$ $(shell_quote_safe "$DOTFILES_ROOT/scripts/streamdeck-heal-build.sh")"
  case "$state" in
    current)
      ok "Stream Deck heal: $tool is built from the repo's system/streamdeck-heal/reenum.c" ;;
    missing)
      item "Stream Deck heal: the tool is not built (a person builds it, never chezmoi apply: ${build#\$ }; docs/streamdeck.md)" ;;
    stale)
      action "Stream Deck heal: $tool was built from another source than the repo's system/streamdeck-heal/reenum.c — build it again" "$build" ;;
    broken)
      action "Stream Deck heal: $tool is not as the build script leaves it (not a regular executable file, or its source record is missing or unreadable) — build it again" "$build" ;;
    *)
      warn "Stream Deck heal not checked: $tool, or the repo's system/streamdeck-heal/reenum.c, could not be looked at" ;;
  esac
}

# streamdeck_heal_history_is_mine FILE — whether FILE is this user's (test
# -O): it picks the step that gives an unwritable history back (a test
# redefines it to reach the other user's step, as it cannot make a file of
# another user's).
streamdeck_heal_history_is_mine() {
  [[ -O "$1" ]]
}

# streamdeck_heal_history_copy_step HISTORY — the command that puts a copy
# this user owns in HISTORY's place, keeping its lines (sweep #715): a new
# file made by mktemp next to it (never a fixed name, which a link could sit
# on and send the copy elsewhere), the copy into it, and the rename over
# HISTORY only when the copy succeeded; a copy or rename that fails removes
# the new file. Printed for a person to run, never run here.
streamdeck_heal_history_copy_step() {
  local history template
  history="$(shell_quote_safe "$1")"
  template="$(shell_quote_safe "$1.XXXXXX")"
  # shellcheck disable=SC2016 # $(...) and $sdh_tmp belong to the printed command
  printf 'sdh_tmp="$(mktemp %s)" && { cat %s > "$sdh_tmp" && mv -f "$sdh_tmp" %s || { rm -f "$sdh_tmp"; false; }; }' \
    "$template" "$history" "$history"
}

# report_streamdeck_heal_history STOP HISTORY — the wrapper's own record
# (#653): STOP the stop file it leaves after 3 re-enumerations in 30
# minutes, HISTORY its history (one line each: epoch, UTC time, kind,
# detail). A stop file is an action (look at the history, then remove it).
# Its text says what happens after (sweep #715): a failure line a run read
# while the stop file was there stays passed over, one not read yet when it
# goes is acted on, and only while the history holds fewer than 3 attempts
# in the last 30 minutes (else it stops again). The last history line is
# shown as is (it holds the time, the result and registry ids, never the
# device's serial number); when the last line but a failed notification
# says the stop file could not be made (stop-failed), that is a warning, as
# the wrapper is then not stopped. The wrapper counts the attempts only in
# a history whose every line is exactly one it writes (each kind has its
# own shape) and that it can append to, and does nothing otherwise (Codex
# review, PR #691). A line of another shape is an action to move the
# history aside. A history of whole lines this user cannot write (sweep
# #715) is an action that keeps its lines, so the attempts in it still
# count toward the limit: give the write permission back when the file is
# this user's (streamdeck_heal_history_is_mine), else put a copy this user
# owns in its place (streamdeck_heal_history_copy_step). A history that
# cannot be read is "not checked". Nothing is written: the file is only
# asked about (test -w, test -O) and read.
report_streamdeck_heal_history() {
  local stop="$1" history="$2" last="" last_event="" line bad=0 kind_re
  # Each kind's own shape, as the wrapper checks it (its history_count).
  kind_re='^[0-9]+ [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z (reenumerate before=(-|0x[0-9a-f]+(,0x[0-9a-f]+)*)|result rc=[0-9]+ after=(-|0x[0-9a-f]+(,0x[0-9a-f]+)*)|no-device -|list-failed rc=[0-9]+|several-devices count=[0-9]+|stopped after [0-9]+ re-enumerations in [0-9]+ minutes|stop-failed after [0-9]+ re-enumerations in [0-9]+ minutes|notify-failed -)$'
  if [[ -e "$stop" || -L "$stop" ]]; then
    action "Stream Deck heal stopped: it attempted to re-enumerate the device 3 times in 30 minutes and the app failed again, so it does nothing until the stop file goes (look at $history first). A failure line read while the stop file is there is passed over; one not read yet when it goes is acted on, but only while the history holds fewer than 3 attempts in the last 30 minutes, else it stops again (replug a device that is still dropped)" \
      "\$ rm $(shell_quote_safe "$stop")"
  fi
  if [[ ! -e "$history" && ! -L "$history" ]]; then
    item "Stream Deck heal: nothing re-enumerated yet (no $history)"
    return 0
  fi
  if [[ -L "$history" || ! -f "$history" || ! -r "$history" ]]; then
    warn "Stream Deck heal history not checked: $history is not a regular file this user can read"
    return 0
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ $kind_re ]] || bad=1
    last="$line"
    # The wrapper notifies right after it records: a notification that
    # failed comes after the line it was about.
    [[ "${line#* * }" == "notify-failed -" ]] || last_event="$line"
  done < "$history"
  if [[ "$bad" -eq 1 ]]; then
    # Moving it aside also leaves the wrapper a history it can write.
    action "Stream Deck heal history has a line this job does not write, so the wrapper re-enumerates nothing (a broken line could hide an attempt): look at $history, then move it aside" \
      "\$ mv -i $(shell_quote_safe "$history") $(shell_quote_safe "$history.bad")"
    return 0
  fi
  # Whole lines the wrapper cannot append to: its lines are kept, so the
  # attempts in it still count toward the limit (sweep #715).
  if [[ ! -w "$history" ]] && streamdeck_heal_history_is_mine "$history"; then
    action "Stream Deck heal history cannot be written by this user, so the wrapper re-enumerates nothing (it records each attempt there before the tool runs): give the write permission back, which keeps the attempts it counts" \
      "\$ chmod u+w $(shell_quote_safe "$history")"
  elif [[ ! -w "$history" ]]; then
    action "Stream Deck heal history cannot be written by this user and is another user's, so the wrapper re-enumerates nothing (it records each attempt there before the tool runs): put a copy this user owns in its place, which keeps the attempts it counts" \
      "\$ $(streamdeck_heal_history_copy_step "$history")"
  fi
  if [[ -z "$last" ]]; then
    item "Stream Deck heal: nothing re-enumerated yet ($history is empty)"
  elif [[ "${last_event#* * }" == "stop-failed "* && ! -e "$stop" && ! -L "$stop" ]]; then
    warn "Stream Deck heal could not stop: its last record says the stop file could not be made, so the wrapper is not stopped and goes on with at most 3 attempts in 30 minutes (look at $history and ${stop%/*}): ${last_event#* }"
  else
    item "Stream Deck heal: last record: ${last#* }"
  fi
}

# The policy gate shared by doctor and preflight. Callers print their own
# section header and keep the exit path (`|| exit 1`) at the call site: it
# is the only non-zero path in those report-only scripts.
run_policy_validation() {
  "$SCRIPT_DIR/validate-policy.sh" "$1"
}

# Standard project roots (docs/directory-convention.md), shared by doctor
# and preflight. They are optional: repos may live outside ~/src (a
# non-standard placement) with repo-local identity, so a missing standard
# root is reported neutrally, not as a warning (#134).
report_standard_project_roots() {
  local dir
  for dir in "$HOME/src/personal" "$HOME/src/work" "$HOME/src/client" "$HOME/src/sandbox" "$HOME/src/agent"; do
    if [[ -d "$dir" ]]; then
      ok "exists: $dir"
    else
      item "not present (standard root, optional): $dir"
    fi
  done
}

# Names are passed to yq via strenv(), never interpolated into the
# expression, so a name with special characters cannot break or inject
# into the query.

profile_exists() {
  local profile="$1"
  [[ "$(p="$profile" yq '.profiles // {} | has(strenv(p))' "$PROFILES_FILE" 2>/dev/null)" == "true" ]]
}

known_profiles() {
  yq '.profiles // {} | keys | .[]' "$PROFILES_FILE"
}

profile_environment_kind() {
  local profile="$1"
  # environmentKind is always a string, so // "" only fires on absence.
  p="$profile" yq '.profiles[strenv(p)].environmentKind // ""' "$PROFILES_FILE"
}

# The yq predicates of the shape checks below, each written once (#695). The
# per-entry checks append one to the caller's yq path, building the same
# text they always did, and the batched reads further down use the same
# constants, so the two cannot drift apart. POLICY_PRED_BOOL is the type
# check of a boolean value (the per-condition reads of validate-policy).
# A value a batch carries on its one record line is LINE_SAFE: a !!str or
# !!bool scalar without a control character, whose print is that one line
# and equals its tostring (kind "scalar": a sequence or a map tagged !!str
# prints as itself, while its tostring is empty). A map a batch looks into
# with has(), and the document root of each batch, is PLAIN_MAP: a real
# map whose keys are all strings (a merge key `<<` has the tag !!merge;
# has() does not see what it merges, a traversal does).
POLICY_PRED_STRING_LIST='((tag == "!!null") or ((tag == "!!seq") and (([.[] | select(tag != "!!str")] | length) == 0) and (([.[] | select(tag == "!!str") | select(test("^$|\\p{Cc}"))] | length) == 0)))'
POLICY_PRED_NAME_MAP='((tag == "!!null") or ((tag == "!!map") and (([keys | .[] | select(tag != "!!str")] | length) == 0) and (([keys | .[] | select(tag == "!!str") | select(test("^$|\\p{Cc}"))] | length) == 0)))'
POLICY_PRED_PLAIN_VALUES='(([.[] | select(tag == "!!str") | select(test("\\p{Cc}"))] | length) == 0)'
POLICY_PRED_READ_SAFE='(([to_entries | .[] | ((.key | select(test("^$|\\s"))), (.value | select(tag == "!!str") | select(test("^\\s|\\s$"))))] | length) == 0)'
POLICY_PRED_BOOL='((tag == "!!bool") and (. == true or . == false))'
POLICY_PRED_LINE_SAFE='((kind == "scalar") and ((tag == "!!str") or (tag == "!!bool")) and ((tostring | test("\\p{Cc}")) | not))'
POLICY_PRED_PLAIN_MAP='((tag == "!!map") and (([keys | .[] | select(tag != "!!str")] | length) == 0))'

# Succeed when the node a yq path selects is absent / null or a sequence of
# non-empty strings without control characters (#412, #422, #438).
# profile_modules, module_paths and capability_allowed_values (#428)
# enumerate with `[]?`, which yields nothing for a string, bool
# or number and the values of a map, and print one line per element, so an
# element holding a newline would read as two, and an empty element as the
# blank line the readers skip; validate-policy checks the
# shape before trusting the listing. Control characters are Unicode's Cc
# class: C0, DEL and C1 (Go's [[:cntrl:]] is ASCII only and let C1 through;
# Codex review, PR #425). Returns 1 for any other shape
# (including a parent that is not a map) and 2 when yq cannot read the file.
# Args: yq-path file; the path reads the caller's env (p / m) through
# strenv().
yaml_string_list() {
  local shape
  shape="$(yq "$1 | $POLICY_PRED_STRING_LIST" "$2")" || return 2
  [[ "$shape" == "true" ]]
}

# The same check for the keys of a map (#428): known_profiles,
# known_modules, known_capabilities and profile_capabilities print `keys`
# one per line, and module_requires one line per key, so a key holding a
# newline would read as two names, and an empty key as a blank line that
# skips every check of that entry while chezmoi still reads it (#438).
# Succeed when the node is absent / null or a map whose keys are non-empty
# strings without control characters; returns 1 for any other shape and 2
# when yq cannot read the file. Args as yaml_string_list.
yaml_name_map() {
  local shape
  shape="$(yq "$1 | $POLICY_PRED_NAME_MAP" "$2")" || return 2
  [[ "$shape" == "true" ]]
}

# Succeed when no string value of the map a yq path selects holds a control
# character (#428): module_requires prints each condition as one
# `capability value` line, so a value holding a newline would read as two
# conditions while .chezmoiignore compares the value itself. Other types are
# left to the per-condition checks. Absent / null passes; returns 2 when yq
# cannot read the file. Args as yaml_string_list.
yaml_plain_string_values() {
  local shape
  shape="$(yq "$1 | $POLICY_PRED_PLAIN_VALUES" "$2")" || return 2
  [[ "$shape" == "true" ]]
}

# Succeed when every entry of the map a yq path selects reads back unchanged
# through `read -r key value` (#430): every key is non-empty without
# whitespace and no string value starts or ends with whitespace.
# module_requires prints `capability value` lines; `read` splits each at its
# first run of whitespace (which takes in any whitespace ending the key or
# starting the value) and drops what pads the line, so
# "npmHardeningMode enforce": "", "": "npmHardeningMode enforce" or
# "enforce " would read as npmHardeningMode=enforce, and "": "" as no
# condition, while .chezmoiignore compares the key and the value themselves.
# (validate-policy meets an empty key first in yaml_name_map, #438; the check
# stays here so the function holds on its own.)
# Absent / null passes; returns 2 when yq cannot read the file. Args as
# yaml_string_list.
yaml_read_safe_entries() {
  local shape
  shape="$(yq "$1 | $POLICY_PRED_READ_SAFE" "$2")" || return 2
  [[ "$shape" == "true" ]]
}

# ---- Batched policy reads (#695) ----
# validate-policy, doctor and preflight read the policy entries one yq
# process at a time: about 370 processes for one run of validate-policy,
# about 540 for one of doctor, each costing 10-15 ms to start on macOS.
# The three expressions below read every module, every capability, or one
# profile in a single yq process, and the loaders after them keep what it
# prints in shell variables (the memo; never a temp file, #329), which the
# readers further down answer from. Only where a value is read changes:
# every check, message and exit path of the callers stays as it was.
#
# An entry is "fast" only when every shape check the callers make of it
# passes, its values are LINE_SAFE, its file's document root is a
# PLAIN_MAP, and (a module) no key of its requires looks up another key
# too. Anything else (an alias, a merge key, a custom tag, a block value,
# a control character, a missing child of a map that is not plain, an
# undefined profile) is "slow": the memo does not hold it, and its reader
# runs its own yq, the same expression as before byte for byte, so a
# failing entry takes exactly the path, and prints exactly the
# diagnostics, it did before.
#
# The expressions need yq 4.54.1 or later: if / elif / else / end came in
# that release. With an older v4 every batch fails, the memo stays empty
# and every entry is read per entry, with the same results, only no faster
# (CI pins 4.54.1; on an older yq the suites' memo and yq-count cases fail
# on CI and are skipped elsewhere with an [info] line naming the version,
# yq_batch_ready in test-lib.sh).
#
# yq 4 behaviours the expressions are written around (checked on v4.54.1):
# a value derived from a traversal of a missing key prints at the top
# level but is lost or read as false once composed (in if, and, +, as), so
# an optional child is looked at only behind has() on a PLAIN_MAP, and an
# absent child is given the constant its per-entry read prints; a comma
# binds looser than a pipe (the opposite of jq), so the bodies after
# `X as $v |` are in parentheses; there is no `empty`; the same variable
# twice in a comma prints once, so every record line is a fresh string; a
# key looked up from a variable (.[$k]) is a glob, `*` and `?` matching
# any characters, so it can give the values of other keys too (a requires
# key that does makes its module slow; a name that does gives its record
# twice, which the loader refuses); a merge key at the document root makes
# yq warn on stderr at every read from the root, which the per-entry reads
# of a slow entry print as before. The names come in through strenv(),
# never into the expression.
#
# Each batch prints one record per name, in the order given, then END. A
# fast value holds no control character, so a tab and a newline separate
# the fields and the lines safely:
#   modules       M<TAB>name<TAB>fast|slow; for a fast module P<TAB>path
#                 per path and E<TAB>true|false<TAB>key value per requires
#                 condition (the boolean verdict, then module_requires' line)
#   capabilities  C<TAB>name<TAB>fast<TAB>implemented<TAB>type, then
#                 V<TAB>value per allowed value; or C<TAB>name<TAB>slow
#   one profile   R<TAB>fast|slow; S<TAB>shape of modules, L<TAB>module per
#                 module, N<TAB>shape of the capability keys, and when N is
#                 true Q<TAB>shape of the capability values and A<TAB>key
#                 per key (duplicates kept); then per name
#                 V<TAB>name<TAB>state<TAB>bool<TAB>value, state 1 for a
#                 LINE_SAFE value, 0 for an absent one (the per-entry read
#                 prints nothing), x for one read per entry
POLICY_BATCH_MODULES_EXPR='((. as $doc
  | (strenv(POLICY_BATCH_NAMES) | split("\n") | .[] | select(. != "")) as $m
  | ($doc | .modules | has($m)) as $there
  | if (($doc | '"$POLICY_PRED_PLAIN_MAP"') and $there and (($doc | .modules[$m]) | '"$POLICY_PRED_PLAIN_MAP"')) then
      (($doc | .modules[$m]) as $mod
      | (if ($mod | has("paths")) then ($mod | .paths | '"$POLICY_PRED_STRING_LIST"') else true end) as $paths_ok
      | (if ($mod | has("requires")) then
          ($mod | .requires | (if (tag == "!!null") then true
            elif ('"$POLICY_PRED_PLAIN_MAP"' and '"$POLICY_PRED_NAME_MAP"' and '"$POLICY_PRED_PLAIN_VALUES"' and '"$POLICY_PRED_READ_SAFE"') then
              (. as $r | ([to_entries | .[] | .key as $k | select((((.value | tag) != "!!str") and ((.value | tag) != "!!bool")) or ((.key + " " + (.value | tostring)) | test("\\p{Cc}")) or (([$r | .[$k]] | length) != 1))] | length) == 0)
            else false end))
        else true end) as $req_ok
      | if ($paths_ok and $req_ok) then
          ("M\t" + $m + "\tfast"),
          ($mod | .paths | .[]? | "P\t" + .),
          ($mod | .requires | select(tag == "!!map") | . as $req | to_entries | .[] | .key as $k
            | "E\t" + (($req | .[$k] | '"$POLICY_PRED_BOOL"') | tostring) + "\t" + .key + " " + (.value | tostring))
        else ("M\t" + $m + "\tslow") end)
    else ("M\t" + $m + "\tslow") end
  ), "END")'

POLICY_BATCH_CAPS_EXPR='((. as $doc
  | (strenv(POLICY_BATCH_NAMES) | split("\n") | .[] | select(. != "")) as $c
  | ($doc | .capabilities | has($c)) as $there
  | if (($doc | '"$POLICY_PRED_PLAIN_MAP"') and $there and (($doc | .capabilities[$c]) | '"$POLICY_PRED_PLAIN_MAP"')) then
      (($doc | .capabilities[$c]) as $cap
      | if ((if ($cap | has("values")) then ($cap | .values | '"$POLICY_PRED_STRING_LIST"') else true end)
            and ($cap | has("implemented")) and ($cap | .implemented | '"$POLICY_PRED_BOOL"')
            and ($cap | has("type")) and ($cap | .type | ((tag == "!!str") and ((test("\\p{Cc}")) | not)))) then
          ("C\t" + $c + "\tfast\t" + ($cap | .implemented | tostring) + "\t" + ($cap | .type)),
          ($cap | .values | .[]? | "V\t" + .)
        else ("C\t" + $c + "\tslow") end)
    else ("C\t" + $c + "\tslow") end
  ), "END")'

POLICY_BATCH_PROFILE_EXPR='((. as $doc
  | strenv(POLICY_BATCH_PROFILE) as $p
  | if (($doc | '"$POLICY_PRED_PLAIN_MAP"') and ($doc | .profiles | '"$POLICY_PRED_PLAIN_MAP"') and ($doc | .profiles | has($p)) and (($doc | .profiles[$p]) | '"$POLICY_PRED_PLAIN_MAP"')) then
      (($doc | .profiles[$p]) as $prof
      | ("R\tfast",
        (if ($prof | has("modules")) then
           ($prof | .modules | (("S\t" + ('"$POLICY_PRED_STRING_LIST"' | tostring)), (select('"$POLICY_PRED_STRING_LIST"') | .[]? | "L\t" + .)))
         else "S\ttrue" end),
        (if ($prof | has("capabilities")) then
           ($prof | .capabilities
             | (("N\t" + ('"$POLICY_PRED_NAME_MAP"' | tostring)),
                (select('"$POLICY_PRED_NAME_MAP"') | (("Q\t" + ('"$POLICY_PRED_PLAIN_VALUES"' | tostring)), ((. // {}) | keys | .[] | "A\t" + .)))))
         else ("N\ttrue", "Q\ttrue") end),
        ((strenv(POLICY_BATCH_NAMES) | split("\n") | .[] | select(. != "")) as $c
          | if ($prof | has("capabilities")) then
              ($prof | .capabilities
                | if (tag == "!!null") then "V\t" + $c + "\t0\tfalse\t"
                  elif '"$POLICY_PRED_PLAIN_MAP"' then
                    (if has($c) then
                       (.[$c] | if '"$POLICY_PRED_LINE_SAFE"' then
                          "V\t" + $c + "\t1\t" + ('"$POLICY_PRED_BOOL"' | tostring) + "\t" + tostring
                        else "V\t" + $c + "\tx\t\t" end)
                     else "V\t" + $c + "\t0\tfalse\t" end)
                  else "V\t" + $c + "\tx\t\t" end)
            else "V\t" + $c + "\t0\tfalse\t" end)))
    else "R\tslow" end
  ), "END")'

# The memo: indexed arrays only (bash 3.2 has no associative ones). Each
# family keeps the file it was read from, and the profile memo the profile:
# a reader answers from it only for that same file (and profile), and reads
# yq as before for anything else. Filled only by the loaders, called in the
# shell that does the lookups (most lookups run in a command substitution,
# where a fill would be lost with the subshell), and only from an output
# that parsed whole. With the memo empty every reader is what it was.
POLICY_MEMO_I=0
POLICY_MEMO_MOD_FILE=""
POLICY_MEMO_MOD_NAMES=()
POLICY_MEMO_MOD_PATHS=()
POLICY_MEMO_MOD_REQ=()
POLICY_MEMO_MOD_REQBOOL=()
POLICY_MEMO_CAP_FILE=""
POLICY_MEMO_CAP_NAMES=()
POLICY_MEMO_CAP_IMPL=()
POLICY_MEMO_CAP_TYPE=()
POLICY_MEMO_CAP_VALUES=()
POLICY_MEMO_PROFILE=""
POLICY_MEMO_PROFILE_FILE=""
POLICY_MEMO_PROFILE_SET=0
POLICY_MEMO_P_MODS_SHAPE=""
POLICY_MEMO_P_MODS=""
POLICY_MEMO_P_CAPS_SHAPE=""
POLICY_MEMO_P_CAPVALS_SHAPE=""
POLICY_MEMO_P_CAPKEYS=""
POLICY_MEMO_PV_NAMES=()
POLICY_MEMO_PV_STATE=()
POLICY_MEMO_PV_BOOL=()
POLICY_MEMO_PV_VALUE=()

# policy_next_name — move the first non-empty line of the caller's
# __pn_rest into __pn_name; 1 when none is left. The loaders walk the names
# they passed to yq with it, so each record must name the next one.
policy_next_name() {
  while [[ -n "$__pn_rest" ]]; do
    if [[ "$__pn_rest" == *$'\n'* ]]; then
      __pn_name="${__pn_rest%%$'\n'*}"
      __pn_rest="${__pn_rest#*$'\n'}"
    else
      __pn_name="$__pn_rest"
      __pn_rest=""
    fi
    [[ -n "$__pn_name" ]] && return 0
  done
  return 1
}

# policy_record_fields LINE N — whether LINE has exactly N tab-separated
# fields, as many as its kind of record has: a record with a field missing
# or one too many does not parse (no field holds a tab, see above).
policy_record_fields() {
  local tabs="${1//[!$'\t']/}"
  [[ "${#tabs}" -eq $(($2 - 1)) ]]
}

# policy_memo_load_modules NAMES — one yq process for every module in NAMES
# (one per line, as known_modules lists them). The memo is filled, with
# the fast modules only, when the whole output parses: yq exits 0, every
# line is a known record with its number of fields, each M record names
# the next name, P and E lines follow a fast M only, END comes last, and
# no name is left over. Anything else keeps no memo (every read then goes
# to yq per entry). Never fails.
policy_memo_load_modules() {
  local out line rest kv name kind cur=-1 ok=1 end=0 __pn_rest="$1" __pn_name
  local -a mod_names=() mod_paths=() mod_req=() mod_reqbool=()
  POLICY_MEMO_MOD_FILE=""
  POLICY_MEMO_MOD_NAMES=()
  POLICY_MEMO_MOD_PATHS=()
  POLICY_MEMO_MOD_REQ=()
  POLICY_MEMO_MOD_REQBOOL=()
  out="$(POLICY_BATCH_NAMES="$1" yq "$POLICY_BATCH_MODULES_EXPR" "$MODULES_FILE" 2>/dev/null)" || return 0
  while IFS= read -r line; do
    if ((end)); then
      ok=0
      break
    fi
    case "$line" in
      END) end=1 ;;
      M$'\t'*)
        policy_record_fields "$line" 3 || { ok=0; break; }
        rest="${line#M$'\t'}"
        name="${rest%%$'\t'*}"
        kind="${rest#*$'\t'}"
        if ! policy_next_name || [[ "$__pn_name" != "$name" ]]; then
          ok=0
          break
        fi
        case "$kind" in
          fast)
            cur=${#mod_names[@]}
            mod_names[cur]="$name"
            mod_paths[cur]=""
            mod_req[cur]=""
            mod_reqbool[cur]=""
            ;;
          slow) cur=-1 ;;
          *)
            ok=0
            break
            ;;
        esac
        ;;
      P$'\t'?*)
        ((cur >= 0)) || { ok=0; break; }
        policy_record_fields "$line" 2 || { ok=0; break; }
        mod_paths[cur]+="${line#P$'\t'}"$'\n'
        ;;
      E$'\t'*)
        ((cur >= 0)) || { ok=0; break; }
        policy_record_fields "$line" 3 || { ok=0; break; }
        rest="${line#E$'\t'}"
        # "<key> <value>": the key is never empty and holds no whitespace
        # (the read-safe check), so it ends at the first space; the verdict
        # is the value's own boolean check, true only for the YAML boolean
        # true or false (Codex review, PR #697).
        kv="${rest#*$'\t'}"
        [[ "$kv" == [!\ ]*\ * ]] || { ok=0; break; }
        case "${rest%%$'\t'*}:${kv#* }" in
          true:true | true:false | false:*) ;;
          *)
            ok=0
            break
            ;;
        esac
        mod_reqbool[cur]+="${rest%%$'\t'*}"$'\n'
        mod_req[cur]+="${rest#*$'\t'}"$'\n'
        ;;
      *)
        ok=0
        break
        ;;
    esac
  done <<< "$out"
  ((ok && end)) || return 0
  # A name without a record.
  policy_next_name && return 0
  # bash 3.2 calls an empty "${a[@]}" unbound under set -u.
  if ((${#mod_names[@]} > 0)); then
    POLICY_MEMO_MOD_NAMES=("${mod_names[@]}")
    POLICY_MEMO_MOD_PATHS=("${mod_paths[@]}")
    POLICY_MEMO_MOD_REQ=("${mod_req[@]}")
    POLICY_MEMO_MOD_REQBOOL=("${mod_reqbool[@]}")
  fi
  POLICY_MEMO_MOD_FILE="$MODULES_FILE"
  return 0
}

# policy_memo_mod_index MODULE — POLICY_MEMO_I = MODULE's slot in the memo;
# 1 when the memo does not hold MODULE of this MODULES_FILE.
policy_memo_mod_index() {
  local i n=${#POLICY_MEMO_MOD_NAMES[@]}
  [[ "$n" -gt 0 && "$POLICY_MEMO_MOD_FILE" == "$MODULES_FILE" ]] || return 1
  for ((i = 0; i < n; i++)); do
    if [[ "${POLICY_MEMO_MOD_NAMES[i]}" == "$1" ]]; then
      POLICY_MEMO_I=$i
      return 0
    fi
  done
  return 1
}

# policy_memo_load_caps NAMES — the same for every capability in NAMES:
# each C record names the next name, a fast one (5 fields; a slow one has
# 3) carries true / false, and V lines follow a fast C only. Never fails.
policy_memo_load_caps() {
  local out line rest name kind f2 f3 cur=-1 ok=1 end=0 __pn_rest="$1" __pn_name
  local -a cap_names=() cap_impl=() cap_type=() cap_values=()
  POLICY_MEMO_CAP_FILE=""
  POLICY_MEMO_CAP_NAMES=()
  POLICY_MEMO_CAP_IMPL=()
  POLICY_MEMO_CAP_TYPE=()
  POLICY_MEMO_CAP_VALUES=()
  out="$(POLICY_BATCH_NAMES="$1" yq "$POLICY_BATCH_CAPS_EXPR" "$CAPABILITIES_FILE" 2>/dev/null)" || return 0
  while IFS= read -r line; do
    if ((end)); then
      ok=0
      break
    fi
    case "$line" in
      END) end=1 ;;
      C$'\t'*)
        rest="${line#C$'\t'}"
        name="${rest%%$'\t'*}"
        rest="${rest#*$'\t'}"
        kind="${rest%%$'\t'*}"
        if ! policy_next_name || [[ "$__pn_name" != "$name" ]]; then
          ok=0
          break
        fi
        case "$kind" in
          fast)
            policy_record_fields "$line" 5 || { ok=0; break; }
            rest="${rest#fast$'\t'}"
            f2="${rest%%$'\t'*}"
            f3="${rest#*$'\t'}"
            case "$f2" in
              true | false) ;;
              *)
                ok=0
                break
                ;;
            esac
            cur=${#cap_names[@]}
            cap_names[cur]="$name"
            cap_impl[cur]="$f2"
            cap_type[cur]="$f3"
            cap_values[cur]=""
            ;;
          slow)
            policy_record_fields "$line" 3 || { ok=0; break; }
            cur=-1
            ;;
          *)
            ok=0
            break
            ;;
        esac
        ;;
      V$'\t'?*)
        ((cur >= 0)) || { ok=0; break; }
        policy_record_fields "$line" 2 || { ok=0; break; }
        cap_values[cur]+="${line#V$'\t'}"$'\n'
        ;;
      *)
        ok=0
        break
        ;;
    esac
  done <<< "$out"
  ((ok && end)) || return 0
  policy_next_name && return 0
  if ((${#cap_names[@]} > 0)); then
    POLICY_MEMO_CAP_NAMES=("${cap_names[@]}")
    POLICY_MEMO_CAP_IMPL=("${cap_impl[@]}")
    POLICY_MEMO_CAP_TYPE=("${cap_type[@]}")
    POLICY_MEMO_CAP_VALUES=("${cap_values[@]}")
  fi
  POLICY_MEMO_CAP_FILE="$CAPABILITIES_FILE"
  return 0
}

# policy_memo_cap_index CAPABILITY — as policy_memo_mod_index.
policy_memo_cap_index() {
  local i n=${#POLICY_MEMO_CAP_NAMES[@]}
  [[ "$n" -gt 0 && "$POLICY_MEMO_CAP_FILE" == "$CAPABILITIES_FILE" ]] || return 1
  for ((i = 0; i < n; i++)); do
    if [[ "${POLICY_MEMO_CAP_NAMES[i]}" == "$1" ]]; then
      POLICY_MEMO_I=$i
      return 0
    fi
  done
  return 1
}

# policy_memo_load_profile PROFILE NAMES — one yq process for PROFILE's
# shapes and listings, and the value of every capability in NAMES. It
# replaces the profile memo (one profile at a time) when the output parses
# whole as above, with the records in the order the batch prints them:
# R fast, S, the L lines when S is true, N, Q (yq prints it after N false
# too), the A lines when N is true, then a V record (5 fields) for each
# name, in turn, with its state and bool one of 0 false, 1 true, 1 false or
# x with none, and with bool true only for the value true or false. Each of
# R, S, N and Q comes once at its place, and an L or A line is never empty.
# R slow keeps no memo. Never fails.
policy_memo_load_profile() {
  local profile="$1" out line rest f1 f2 f3 ok=1 end=0 seen_r=0 stage=0 __pn_rest="$2" __pn_name
  local mods_shape="" mods="" caps_shape="" capvals_shape="" capkeys=""
  local -a vn=() vs=() vb=() vv=()
  POLICY_MEMO_PROFILE_SET=0
  POLICY_MEMO_PROFILE=""
  POLICY_MEMO_PROFILE_FILE=""
  out="$(POLICY_BATCH_PROFILE="$profile" POLICY_BATCH_NAMES="$2" yq "$POLICY_BATCH_PROFILE_EXPR" "$PROFILES_FILE" 2>/dev/null)" || return 0
  while IFS= read -r line; do
    if ((end)); then
      ok=0
      break
    fi
    case "$line" in
      END)
        # END follows the V records (stage 3), or N false, Q and the A
        # lines when no name was asked (the leftover check below).
        [[ "$stage" == 3 || ("$stage" == 2 && ("$caps_shape" == 1 || -n "$capvals_shape")) ]] || { ok=0; break; }
        end=1
        ;;
      R$'\t'fast)
        ((seen_r == 0 && stage == 0)) || { ok=0; break; }
        seen_r=1
        stage=1
        ;;
      R$'\t'slow) return 0 ;;
      S$'\t'true | S$'\t'false)
        [[ "$stage" == 1 && -z "$mods_shape" ]] || { ok=0; break; }
        if [[ "$line" == *true ]]; then mods_shape=0; else mods_shape=1; fi
        ;;
      L$'\t'?*)
        [[ "$stage" == 1 && "$mods_shape" == 0 ]] || { ok=0; break; }
        policy_record_fields "$line" 2 || { ok=0; break; }
        mods+="${line#L$'\t'}"$'\n'
        ;;
      N$'\t'true | N$'\t'false)
        [[ "$stage" == 1 && -n "$mods_shape" ]] || { ok=0; break; }
        if [[ "$line" == *true ]]; then caps_shape=0; else caps_shape=1; fi
        stage=2
        ;;
      Q$'\t'true | Q$'\t'false)
        # yq 4.54.1 prints Q after N false too (its select over the
        # composed check yields it): taken, once, and never read.
        [[ "$stage" == 2 && -z "$capvals_shape" ]] || { ok=0; break; }
        if [[ "$line" == *true ]]; then capvals_shape=0; else capvals_shape=1; fi
        ;;
      A$'\t'?*)
        [[ "$stage" == 2 && "$caps_shape" == 0 && -n "$capvals_shape" ]] || { ok=0; break; }
        policy_record_fields "$line" 2 || { ok=0; break; }
        capkeys+="${line#A$'\t'}"$'\n'
        ;;
      V$'\t'*)
        if [[ "$stage" == 2 ]]; then
          [[ "$caps_shape" == 1 || -n "$capvals_shape" ]] || { ok=0; break; }
          stage=3
        fi
        [[ "$stage" == 3 ]] || { ok=0; break; }
        policy_record_fields "$line" 5 || { ok=0; break; }
        rest="${line#V$'\t'}"
        f1="${rest%%$'\t'*}"
        rest="${rest#*$'\t'}"
        if ! policy_next_name || [[ "$__pn_name" != "$f1" ]]; then
          ok=0
          break
        fi
        f2="${rest%%$'\t'*}"
        rest="${rest#*$'\t'}"
        f3="${rest%%$'\t'*}"
        rest="${rest#*$'\t'}"
        case "$f2:$f3" in
          0:false | 1:true | 1:false | x:) ;;
          *)
            ok=0
            break
            ;;
        esac
        # The bool is the value's own boolean check: true only for the
        # YAML boolean true or false; an absent value (0) and one read per
        # entry (x) carry no value (Codex review, PR #697).
        case "$f2:$f3:$rest" in
          1:true:true | 1:true:false | 1:false:* | 0:false: | x::) ;;
          *)
            ok=0
            break
            ;;
        esac
        vn+=("$f1")
        vs+=("$f2")
        vb+=("$f3")
        vv+=("$rest")
        ;;
      *)
        ok=0
        break
        ;;
    esac
  done <<< "$out"
  ((ok && end && seen_r)) || return 0
  [[ -n "$mods_shape" && -n "$caps_shape" ]] || return 0
  [[ "$caps_shape" != 0 || -n "$capvals_shape" ]] || return 0
  policy_next_name && return 0
  POLICY_MEMO_P_MODS_SHAPE="$mods_shape"
  POLICY_MEMO_P_MODS="$mods"
  POLICY_MEMO_P_CAPS_SHAPE="$caps_shape"
  POLICY_MEMO_P_CAPVALS_SHAPE="$capvals_shape"
  POLICY_MEMO_P_CAPKEYS="$capkeys"
  POLICY_MEMO_PV_NAMES=()
  POLICY_MEMO_PV_STATE=()
  POLICY_MEMO_PV_BOOL=()
  POLICY_MEMO_PV_VALUE=()
  if ((${#vn[@]} > 0)); then
    POLICY_MEMO_PV_NAMES=("${vn[@]}")
    POLICY_MEMO_PV_STATE=("${vs[@]}")
    POLICY_MEMO_PV_BOOL=("${vb[@]}")
    POLICY_MEMO_PV_VALUE=("${vv[@]}")
  fi
  POLICY_MEMO_PROFILE="$profile"
  POLICY_MEMO_PROFILE_FILE="$PROFILES_FILE"
  POLICY_MEMO_PROFILE_SET=1
  return 0
}

# policy_memo_profile_is PROFILE — whether the profile memo holds PROFILE
# of this PROFILES_FILE.
policy_memo_profile_is() {
  [[ "$POLICY_MEMO_PROFILE_SET" == 1 && "$POLICY_MEMO_PROFILE" == "$1" \
    && "$POLICY_MEMO_PROFILE_FILE" == "$PROFILES_FILE" ]]
}

# policy_memo_pv_index PROFILE CAPABILITY — POLICY_MEMO_I = the slot of
# CAPABILITY's value in PROFILE when the memo holds it as state 0 or 1; 1
# otherwise (a value of state x is read per entry).
policy_memo_pv_index() {
  local i n
  policy_memo_profile_is "$1" || return 1
  n=${#POLICY_MEMO_PV_NAMES[@]}
  for ((i = 0; i < n; i++)); do
    if [[ "${POLICY_MEMO_PV_NAMES[i]}" == "$2" ]]; then
      [[ "${POLICY_MEMO_PV_STATE[i]}" != x ]] || return 1
      POLICY_MEMO_I=$i
      return 0
    fi
  done
  return 1
}

# policy_memo_preload PROFILE — for doctor and preflight, right after their
# policy gate passed: the modules memo and PROFILE's memo, which every
# module_active_for_profile and capability_value lookup of theirs reads
# (4 yq processes in place of about 170). Never fails; what it does not
# fill is read per entry as before.
policy_memo_preload() {
  local mods caps
  mods="$(known_modules 2>/dev/null)" || mods=""
  caps="$(known_capabilities 2>/dev/null)" || caps=""
  [[ -z "$mods" ]] || policy_memo_load_modules "$mods"
  [[ -z "$caps" ]] || policy_memo_load_profile "$1" "$caps"
  return 0
}

# The readers below answer from the memo (the batched reads above) when it
# holds the entry, printing exactly the bytes their yq would print, and
# read yq per entry as before when it does not. A listing is served with
# printf '%s' (each of its lines already ends in a newline): a here-string
# would add an empty last line, which capability_value_is_allowed would
# take for an allowed empty value. The *_shape and *_is_bool helpers return
# what validate-policy's per-entry checks return: a module's or a
# capability's shape is 0 at once when the memo holds it (only an entry
# whose shapes passed is held), a profile's shapes come as the batch read
# them, and an *_is_bool answers from the memo only a passing verdict.
profile_modules() {
  local profile="$1"
  if policy_memo_profile_is "$profile" && [[ "$POLICY_MEMO_P_MODS_SHAPE" == 0 ]]; then
    printf '%s' "$POLICY_MEMO_P_MODS"
    return 0
  fi
  p="$profile" yq '.profiles[strenv(p)].modules[]?' "$PROFILES_FILE"
}

# profile_modules_shape PROFILE — yaml_string_list of PROFILE's modules.
profile_modules_shape() {
  if policy_memo_profile_is "$1"; then
    return "$POLICY_MEMO_P_MODS_SHAPE"
  fi
  p="$1" yaml_string_list '.profiles[strenv(p)].modules' "$PROFILES_FILE"
}

profile_capabilities() {
  local profile="$1"
  if policy_memo_profile_is "$profile" && [[ "$POLICY_MEMO_P_CAPS_SHAPE" == 0 ]]; then
    printf '%s' "$POLICY_MEMO_P_CAPKEYS"
    return 0
  fi
  # // {} guards an absent capabilities map; duplicate keys are kept in
  # the output so callers can detect them with `sort | uniq -d`.
  p="$profile" yq '.profiles[strenv(p)].capabilities // {} | keys | .[]' "$PROFILES_FILE"
}

# profile_capabilities_shape PROFILE — yaml_name_map of PROFILE's
# capabilities.
profile_capabilities_shape() {
  if policy_memo_profile_is "$1"; then
    return "$POLICY_MEMO_P_CAPS_SHAPE"
  fi
  p="$1" yaml_name_map '.profiles[strenv(p)].capabilities' "$PROFILES_FILE"
}

# profile_capability_values_shape PROFILE — yaml_plain_string_values of
# PROFILE's capabilities (validate-policy asks once their keys passed).
profile_capability_values_shape() {
  if policy_memo_profile_is "$1" && [[ "$POLICY_MEMO_P_CAPS_SHAPE" == 0 ]]; then
    return "$POLICY_MEMO_P_CAPVALS_SHAPE"
  fi
  p="$1" yaml_plain_string_values '.profiles[strenv(p)].capabilities' "$PROFILES_FILE"
}

capability_value() {
  local profile="$1"
  local capability="$2"
  # State 0 is an absent key: the read below prints nothing for it.
  if policy_memo_pv_index "$profile" "$capability"; then
    if [[ "${POLICY_MEMO_PV_STATE[POLICY_MEMO_I]}" == 1 ]]; then
      printf '%s\n' "${POLICY_MEMO_PV_VALUE[POLICY_MEMO_I]}"
    fi
    return 0
  fi
  # select(has()) yields nothing when the key is absent while keeping a
  # literal false value; a bare `// ""` would collapse false into "".
  p="$profile" c="$capability" \
    yq '.profiles[strenv(p)].capabilities // {} | select(has(strenv(c))) | .[strenv(c)]' "$PROFILES_FILE"
}

# profile_capability_is_bool PROFILE CAPABILITY — whether the value is the
# YAML boolean true or false (validate-policy's type check of a boolean
# capability). Only a passing verdict is answered from the memo, as in
# module_requires_is_bool. Not a gate read: the runtime gates keep
# profile_capability_bool below, which never reads the memo.
profile_capability_is_bool() {
  if policy_memo_pv_index "$1" "$2" && [[ "${POLICY_MEMO_PV_BOOL[POLICY_MEMO_I]}" == true ]]; then
    return 0
  fi
  p="$1" c="$2" yq -e ".profiles[strenv(p)].capabilities[strenv(c)] | $POLICY_PRED_BOOL" "$PROFILES_FILE" >/dev/null
}

# Runtime permission gates do not necessarily run validate-policy first.
# Compare the YAML type and value together so a quoted "true" grants nothing.
# profile_capability_bool prints "true" for the YAML boolean true and "false"
# for any other value or an absent key; it returns 1, printing nothing, when
# the read fails (yq errors, or prints anything but one true / false), so a
# caller that must not read a failure as "false" can tell the two apart
# (profile_environment_kind_violations, #357).
profile_capability_bool() {
  local profile="$1" capability="$2" read_value
  read_value="$(p="$profile" c="$capability" yq \
    '.profiles[strenv(p)].capabilities[strenv(c)] | ((tag == "!!bool") and (. == true))' \
    "$PROFILES_FILE")" || return 1
  case "$read_value" in
    true | false) printf '%s\n' "$read_value" ;;
    *) return 1 ;;
  esac
}

profile_capability_is_true() {
  local granted
  granted="$(profile_capability_bool "$1" "$2")" || return 1
  [[ "$granted" == "true" ]]
}

known_modules() {
  yq '.modules // {} | keys | .[]' "$MODULES_FILE"
}

module_paths() {
  local module="$1"
  if policy_memo_mod_index "$module"; then
    printf '%s' "${POLICY_MEMO_MOD_PATHS[POLICY_MEMO_I]}"
    return 0
  fi
  m="$module" yq '.modules[strenv(m)].paths[]?' "$MODULES_FILE"
}

# no_header_possible PATH — whether the managed file at PATH (under $HOME)
# carries no managed-by header (strict JSON, or a format its reader checks):
# it and one's own look alike, whatever they hold. test-render.sh checks this
# list against what apply writes.
no_header_possible() {
  case "$1" in
    .claude/settings.json | .codex/hooks.json | .codex/rules/default.rules | .config/opencode/opencode.json \
      | .config/agent-tools/usage-reader.json | .config/dotfiles/claude-launch-baseline) return 0 ;;
  esac
  return 1
}

# placed_by_this_repo FILE — whether FILE opens with the managed-by header the
# templates of this repo write (#768): within its first 5 lines, as a comment
# of its own or as the description of a dashboard, and with the name of this
# repo whole. Text that quotes the header, or that names another repo, is no
# header. A FILE that cannot be read to there has none.
placed_by_this_repo() {
  local header
  header="$(set -o pipefail; head -n 5 -- "$1" 2>/dev/null \
    | LC_ALL=C grep -aE '^[[:space:]]*(#|<!--|"description": ")[[:space:]]*Managed by chezmoi from kosako/dotfiles( \(|\.[[:space:]]|\.$)')" || return 1
  [[ -n "$header" ]]
}

# managed_module_paths — "MODULE<tab>PATH" for every path of every module. It
# fails when one of the lists cannot be read to its end; what it printed by
# then is no answer (#767). Nor is a list without a path: yq gives that, and
# exits 0, for a file that is empty.
managed_module_paths() {
  local modules module paths managed_path listed=0
  modules="$(known_modules)" || return 1
  while IFS= read -r module; do
    [[ -n "$module" ]] || continue
    paths="$(module_paths "$module")" || return 1
    while IFS= read -r managed_path; do
      [[ -n "$managed_path" ]] || continue
      printf '%s\t%s\n' "$module" "$managed_path"
      listed=1
    done <<< "$paths"
  done <<< "$modules"
  [[ "$listed" -eq 1 ]]
}

# module_paths_shape MODULE — yaml_string_list of MODULE's paths.
module_paths_shape() {
  policy_memo_mod_index "$1" && return 0
  m="$1" yaml_string_list '.modules[strenv(m)].paths' "$MODULES_FILE"
}

# Print "capability value" pairs from a module requires: section.
# validate-policy refuses a key or a value this line form would not keep
# (#428, #430).
module_requires() {
  local module="$1" requires_type
  # The memo holds only a module whose requires is absent, null or a map
  # that passed the checks, so it has no failure to report.
  if policy_memo_mod_index "$module"; then
    printf '%s' "${POLICY_MEMO_MOD_REQ[POLICY_MEMO_I]}"
    return 0
  fi
  # Only absence/null means no conditions. `// {}` would also accept false.
  requires_type="$(m="$module" yq '.modules[strenv(m)].requires | tag' "$MODULES_FILE")" || return 1
  case "$requires_type" in
    '!!null') return 0 ;;
    '!!map') ;;
    *)
      fail "module requires must be a map or null: $module"
      return 1
      ;;
  esac
  m="$module" \
    yq '.modules[strenv(m)].requires | to_entries | .[] | .key + " " + (.value | tostring)' "$MODULES_FILE"
}

# module_requires_shape MODULE — yaml_name_map, then (when that passed)
# yaml_plain_string_values, of MODULE's requires; the first that fails
# gives the return code.
module_requires_shape() {
  local rc=0
  policy_memo_mod_index "$1" && return 0
  m="$1" yaml_name_map '.modules[strenv(m)].requires' "$MODULES_FILE" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    m="$1" yaml_plain_string_values '.modules[strenv(m)].requires' "$MODULES_FILE" || rc=$?
  fi
  return "$rc"
}

# module_requires_padding MODULE — yaml_read_safe_entries of MODULE's
# requires.
module_requires_padding() {
  policy_memo_mod_index "$1" && return 0
  m="$1" yaml_read_safe_entries '.modules[strenv(m)].requires' "$MODULES_FILE"
}

# module_requires_is_bool MODULE CAPABILITY — whether MODULE requires
# CAPABILITY as the YAML boolean true or false. The memo keeps a verdict
# next to each module_requires line; the key of a line the memo holds has
# no whitespace (its requires passed yaml_read_safe_entries), so the line
# up to its first space is the key. Only a passing verdict is answered
# from the memo: a failing one is read again, so `yq -e` writes its
# "no matches found" line to stderr as it always did. The walk takes whole
# lines only (each ends in a newline), so a line without one ends it and
# yq answers.
module_requires_is_bool() {
  local lines verdicts line verdict
  if policy_memo_mod_index "$1"; then
    lines="${POLICY_MEMO_MOD_REQ[POLICY_MEMO_I]}"
    verdicts="${POLICY_MEMO_MOD_REQBOOL[POLICY_MEMO_I]}"
    while [[ "$lines" == *$'\n'* && "$verdicts" == *$'\n'* ]]; do
      line="${lines%%$'\n'*}"
      lines="${lines#*$'\n'}"
      verdict="${verdicts%%$'\n'*}"
      verdicts="${verdicts#*$'\n'}"
      if [[ "${line%% *}" == "$2" ]]; then
        [[ "$verdict" != true ]] || return 0
        break
      fi
    done
  fi
  m="$1" c="$2" yq -e ".modules[strenv(m)].requires[strenv(c)] | $POLICY_PRED_BOOL" "$MODULES_FILE" >/dev/null
}

# A module's paths are managed for a profile when the profile lists the
# module and every requires: condition matches the profile's value.
# Mirrors the .chezmoiignore generation logic. Returns 1 when it is not
# active, and 2 when the policy could not be read to tell (#768).
module_active_for_profile() {
  local profile="$1"
  local module="$2"
  local capability value has modules requires nl=$'\n'

  # Compared here, with no grep: one that fails would look like "not listed".
  modules="$(profile_modules "$profile")" || return 2
  [[ "$nl$modules$nl" == *"$nl$module$nl"* ]] || return 1

  # Process substitution hides a failed read and can make a module active.
  requires="$(module_requires "$module")" || return 2
  while read -r capability value; do
    [[ -z "$capability" ]] && continue
    has="$(capability_value "$profile" "$capability")" || return 2
    [[ "$has" == "$value" ]] || return 1
  done <<< "$requires" || return 2
  return 0
}

known_capabilities() {
  yq '.capabilities // {} | keys | .[]' "$CAPABILITIES_FILE"
}

capability_type() {
  local capability="$1"
  if policy_memo_cap_index "$capability"; then
    printf '%s\n' "${POLICY_MEMO_CAP_TYPE[POLICY_MEMO_I]}"
    return 0
  fi
  # type is always a string, so // "" only fires on absence.
  c="$capability" yq '.capabilities[strenv(c)].type // ""' "$CAPABILITIES_FILE"
}

capability_allowed_values() {
  local capability="$1"
  if policy_memo_cap_index "$capability"; then
    printf '%s' "${POLICY_MEMO_CAP_VALUES[POLICY_MEMO_I]}"
    return 0
  fi
  c="$capability" yq '.capabilities[strenv(c)].values[]?' "$CAPABILITIES_FILE"
}

# capability_values_shape CAPABILITY — yaml_string_list of its values.
capability_values_shape() {
  policy_memo_cap_index "$1" && return 0
  c="$1" yaml_string_list '.capabilities[strenv(c)].values' "$CAPABILITIES_FILE"
}

# The capability's implemented flag (#151): "true" / "false", or "null" when
# the schema entry lacks the flag (validate-policy fails closed on it).
# tostring, not `// ""`: yq's alternative operator treats boolean false as
# falsy, so `implemented: false` would read as absent.
capability_implemented() {
  local capability="$1"
  if policy_memo_cap_index "$capability"; then
    printf '%s\n' "${POLICY_MEMO_CAP_IMPL[POLICY_MEMO_I]}"
    return 0
  fi
  c="$capability" yq '.capabilities[strenv(c)].implemented | tostring' "$CAPABILITIES_FILE"
}

# capability_implemented_is_bool CAPABILITY — whether implemented is the
# YAML boolean true or false (the memo holds only a capability whose flag
# is, so its verdict passes).
capability_implemented_is_bool() {
  policy_memo_cap_index "$1" && return 0
  c="$1" yq -e ".capabilities[strenv(c)].implemented | $POLICY_PRED_BOOL" "$CAPABILITIES_FILE" >/dev/null
}

capability_value_is_allowed() {
  local capability="$1"
  local value="$2"
  local allowed_value

  while IFS= read -r allowed_value; do
    if [[ "$allowed_value" == "$value" ]]; then
      return 0
    fi
  done < <(capability_allowed_values "$capability")

  return 1
}

is_allowed_environment_kind() {
  case "$1" in
    personal|work|client|sandbox|agent) return 0 ;;
    *) return 1 ;;
  esac
}

# policy_entry_records — the entries of the modules, capabilities and
# profiles maps as their files write them, for validate-policy's checks of
# their keys and of a module's environmentKinds (#837). One yq process reads
# the three files and prints one record per line, its fields split by tabs:
#   entry MAP NAME NODE             the entry itself
#   key   MAP NAME NODE JSON        each key of an entry that is a map
#   kind  modules NAME NODE JSON    each element of a module's
#                                   environmentKinds, when that is a list
# NODE is what the thing is written as, JSON of "KIND TAG": "map !!map",
# "scalar !!str", "alias ". Both halves are needed: a tag is free text, and
# !!seq written before a map leaves it a map. JSON is the text of a key or an
# element. No field is raw text of the file except the names, which must have
# passed yaml_name_map, so nothing in it can split a line (a tag can hold a
# newline, as %0A). A thing written twice has two records. Nothing is judged
# here, and NODE is printed for every entry, not a word for the odd ones: yq
# prints a literal even when the select before it yields nothing (as in
# catalog_packages). Each file gives only its own map.
policy_entry_records() {
  yq -N 'fi as $i | to_entries | .[]
    | select(.key == (["modules", "capabilities", "profiles"] | .[$i])) | .key as $map
    | .value | to_entries | .[] | .key as $name | .value
    | (("entry\t" + $map + "\t" + $name + "\t" + (kind + " " + tag | @json)),
      (select(kind == "map") | to_entries | .[] | .key
        | "key\t" + $map + "\t" + $name + "\t" + (kind + " " + tag | @json) + "\t" + (tostring | @json)),
      (select($map == "modules" and kind == "map") | to_entries | .[] | select(.key == "environmentKinds")
        | .value | select(kind == "seq" and tag == "!!seq") | .[]
        | "kind\t" + $map + "\t" + $name + "\t" + (kind + " " + tag | @json) + "\t" + (tostring | @json)))' \
    "$MODULES_FILE" "$CAPABILITIES_FILE" "$PROFILES_FILE"
}

# Boolean capabilities that must be false for a given environmentKind.
# Encodes the policy that work / client / agent environments do not carry
# elevated permissions (install, secrets, network, AI tooling) by default,
# and that sandbox forbids secret access. client / agent also forbid
# enableBridgeOneHook (#508): no Bridge One host answers their AI agent's
# permission prompts. work does not (#512): there the hook may take
# decisions only from inside that Mac (its terminal dialog and the Bridge
# One TUI running on it), never from the cloud. Bridge One's session-host
# keeps that limit, not dotfiles, and work has no managed settings file to
# carry the registration (see docs/policy-model.md). personal
# is unconstrained; enum capabilities have their own forbidden-VALUE table
# below (#45). See docs/policy-model.md. agent has no profile yet; the row
# is defined so the constraint takes effect the moment an agent profile is
# added.
environment_kind_forbidden_capabilities() {
  case "$1" in
    work)
      printf '%s\n' \
        installPackages \
        installGuiApps \
        allowSecretsAccess \
        allowNetworkTunnels \
        enableAiTools \
        enableClaudeTelemetry
      ;;
    client | agent)
      printf '%s\n' \
        installPackages \
        installGuiApps \
        allowSecretsAccess \
        allowNetworkTunnels \
        enableAiTools \
        enableBridgeOneHook \
        enableClaudeTelemetry
      ;;
    sandbox)
      printf '%s\n' allowSecretsAccess
      ;;
  esac
}

# profile_environment_kind_violations PROFILE — the boolean capabilities
# PROFILE sets true although its environmentKind forbids them (the table
# above), one per line; nothing when the profile keeps within its kind.
# Returns 1, printing nothing, when PROFILE is undefined, its environmentKind
# is missing or unknown (no row applies, and "no violations" must not be
# read from that), or a value cannot be read. The one listing of the boolean
# rule (#357): validate-policy.sh reports each line and
# require_environment_kind_limits refuses on it, so the static check and the
# runtime entry points cannot apply the table differently. A value counts
# when it is the text "true" (as the validator always compared; a quoted
# "true" is listed, and is never granted) or when the runtime gates read it
# as the YAML boolean true (profile_capability_bool), which also follows an
# alias or a merge key that capability_value does not see. Either read
# failing returns 1 (#357 review): a failed read is not "false", or one
# unreadable value would let require_environment_kind_limits pass and an
# entry point act on the profile's other, granted capabilities.
profile_environment_kind_violations() {
  local profile="$1" kind forbidden value granted violations=""
  profile_exists "$profile" || return 1
  kind="$(profile_environment_kind "$profile")" || return 1
  is_allowed_environment_kind "$kind" || return 1
  while IFS= read -r forbidden; do
    [[ -z "$forbidden" ]] && continue
    value="$(capability_value "$profile" "$forbidden")" || return 1
    granted="$(profile_capability_bool "$profile" "$forbidden")" || return 1
    if [[ "$value" == "true" || "$granted" == "true" ]]; then
      violations+="$forbidden"$'\n'
    fi
  done < <(environment_kind_forbidden_capabilities "$kind")
  printf '%s' "$violations"
}

# profile_grants_capability PROFILE CAPABILITY — whether PROFILE may use the
# boolean CAPABILITY at run time (#357): the profile is defined, its
# environmentKind is known and does not forbid CAPABILITY (the table above),
# and the value is the YAML boolean true (profile_capability_is_true).
# Fail-closed; prints nothing. A capability the kind forbids is never
# granted, whatever its value, so this never grants what
# profile_environment_kind_violations would list. The permission behind the
# runtime gates (profile_installs_source, profile_allows_secrets_access),
# which do not run validate-policy first. The row is matched in bash, not
# with grep: a grep that is missing or fails must not read as "not
# forbidden".
profile_grants_capability() {
  local profile="$1" capability="$2" kind forbidden_list forbidden
  profile_exists "$profile" || return 1
  kind="$(profile_environment_kind "$profile")" || return 1
  is_allowed_environment_kind "$kind" || return 1
  forbidden_list="$(environment_kind_forbidden_capabilities "$kind")"
  while IFS= read -r forbidden; do
    if [[ "$forbidden" == "$capability" ]]; then
      return 1
    fi
  done <<< "$forbidden_list"
  profile_capability_is_true "$profile" "$capability"
}

# require_environment_kind_limits PROFILE REFUSAL — the runtime refusal of a
# profile that breaks its environmentKind (#357), for the entry points with
# side effects (install-packages.sh, require_secrets_access). Prints one
# [fail] line ending in REFUSAL (the wording of the caller's other refusals:
# "refusing" / "refusing private-backup") and returns 1 when PROFILE has no
# valid environmentKind, its values cannot be read, or it sets any
# capability its kind forbids, whichever capability the caller acts on: such
# data fails validate-policy, and is refused loudly here rather than read as
# "not granted". Silent 0 otherwise.
require_environment_kind_limits() {
  local profile="$1" refusal="$2" violations kind cap list=""
  if ! violations="$(profile_environment_kind_violations "$profile")"; then
    fail "machine profile '$profile' has no valid environmentKind in profiles.yaml, or its capabilities could not be read; $refusal"
    return 1
  fi
  [[ -z "$violations" ]] && return 0
  kind="$(profile_environment_kind "$profile")"
  while IFS= read -r cap; do
    [[ -z "$cap" ]] && continue
    list+="${list:+, }$cap=true"
  done <<< "$violations"
  fail "machine profile '$profile' sets $list, which environmentKind $kind forbids; $refusal. Run: ./scripts/validate-policy.sh $(shell_quote_safe "$profile")"
  return 1
}

# Enum capability VALUES that are forbidden for a given environmentKind
# (#45, the enum counterpart of the boolean table above). An enum row
# forbids exactly one value and leaves the rest to the profile: work /
# client / agent must not turn npm supply-chain hardening fully off
# (npmHardeningMode=off drops the install-script defenses; report is the
# floor). A required value (e.g. "work must be enforce") is deliberately
# NOT modeled — work runs report because of company npm constraints
# (docs/supply-chain-npm.md), so requiring enforce would hard-fail a
# working machine. corepackMode is deliberately unconstrained: off means
# "intentionally unmanaged", a legitimate stance doctor reports neutrally,
# not a security downgrade. personal / sandbox are unconstrained.
# Output format: one capability=forbidden_value pair per line.
environment_kind_forbidden_enum_values() {
  case "$1" in
    work | client | agent)
      printf '%s\n' 'npmHardeningMode=off'
      ;;
  esac
}

# Valid sources for the software catalog (packages.yaml). Validation and
# drift detection check against this set; an unknown source is a
# fail-closed error. See docs/policy-model.md.
known_package_sources() {
  printf '%s\n' \
    brew_formula \
    brew_cask \
    npm_global \
    go_install \
    mas \
    manual
}

# Emit one row per catalog package as pipe-joined fields:
#   name|source|pkg|bin|track_only
# pkg and bin are raw (empty when unset) so validation can detect a missing
# canonical id; consumers default pkg and bin to name. A non-whitespace
# delimiter is used on purpose: `read` collapses consecutive IFS-whitespace
# (tab/space), which would drop empty fields, while "|" never appears in a
# package identifier. Read it back with IFS='|'. Drift matching uses the
# canonical id (pkg, defaulting to name) per source. This reads the data
# file, not user input, so values are not passed through strenv.
# track_only is "false" only when the key is absent: an explicit empty string
# or null prints as "" or "null" so that validation refuses it (#724). The
# // default alone would also turn null into false and leave "" as it is.
#
# The catalog uses no YAML anchors, aliases or merge keys (<<): yq resolves a
# merge key differently by version and flag (whether an entry's own keys or
# the merged ones win), so track_only could not be trusted, and each new way
# of writing one (through an alias, a custom tag, a complex key, a quoted or
# !!merge-tagged "<<", an alias that expands to "<<") slipped past a check
# for the one before (Codex review, PR #726). When the file has any of them,
# every row's track_only field is "merge-key", which validate-policy and the
# installer refuse. ... walks map keys too; an alias node has an empty tag
# (the alias operator is no help: it returns a scalar's value), an anchored
# node a non-empty anchor. The merge-key syntax is also looked for as text.
# A count that cannot be read stops the read: fail closed.
#
# An entry that cannot be taken as written has a mark in the same field too
# (#837; catalog_entry_problem says what each means), and validate-policy and
# the installer refuse it: with any other key, a mistyped track_only would
# read as absent and the entry as one to install; of a key written twice yq
# gives the last; a list or a map (told by its kind, as its tag can be written
# !!str) would become text, and [a] the name of a package; of a value tagged
# !!null yq drops what it holds, a list too, and only its style, empty for a
# null without the tag, tells; and a value holding a | or a control character
# would end the field or the row early, so each of those is printed as ?. An
# entry that is not a map fails the read.
#
# The field is picked by index, not with if / else (a yq older than 4.54.1
# must read it too) nor with a literal after select (yq emits the literal
# even when select yields nothing).
catalog_packages() {
  local refs anywhere=0
  refs="$(yq '[... | select(tag == "" or anchor != "" or tag == "!!merge" or (tag == "!!str" and . == "<<") or has("<<"))] | length' "$PACKAGES_FILE")" || return 1
  [[ "$refs" =~ ^[0-9]+$ ]] || return 1
  [[ "$refs" -eq 0 ]] || anywhere=1
  if LC_ALL=C grep -Eq '(^|[[:space:]{,?])<<[[:space:]]*:' "$PACKAGES_FILE" 2>/dev/null; then
    anywhere=1
  fi
  REFS_ANYWHERE="$anywhere" yq 'explode(.) | .packages[]?
    | ([(select(has("track_only")) | .track_only | tostring)] + ["false"] | .[0]) as $t
    | [((.name // ""), (.source // ""), (.pkg // ""), (.bin // ""), $t) | tostring] as $v
    | ((keys - ["name", "source", "pkg", "bin", "track_only"]) | map("unknown-key")) as $u
    | (keys | group_by(.) | map(select(length > 1)) | map("repeated-key")) as $r
    | ([.[] | select(kind != "scalar" or (tag == "!!null" and style != ""))] | map("not-scalar")) as $n
    | ($v | map(select(test("[|\\p{Cc}]"))) | map("split-value")) as $s
    | ($v | map(sub("[|\\p{Cc}]"; "?"))) as $v
    | [$v[0], $v[1], $v[2], $v[3], ([($u + $r + $n + $s + [$v[4]] | .[0]), "merge-key"] | .[strenv(REFS_ANYWHERE) | tonumber])] | join("|")' "$PACKAGES_FILE"
}

# catalog_entry_problem FIELD — what is wrong with one entry whose track_only
# field, as catalog_packages prints it, is a mark of #837. Fails for any other
# field (a track_only, or merge-key, which is of the whole catalog).
catalog_entry_problem() {
  case "$1" in
    unknown-key) printf '%s\n' "has a key other than name, source, pkg, bin and track_only" ;;
    repeated-key) printf '%s\n' "has the same key twice" ;;
    not-scalar) printf '%s\n' "has a value that is a list, a map or tagged !!null" ;;
    split-value) printf '%s\n' "has a | or a control character in a value" ;;
    *) return 1 ;;
  esac
}

# catalog_track_only_valid VALUE — whether VALUE, a row's track_only field as
# catalog_packages prints it, is one validate-policy accepts: true or false.
# An explicit empty string or null is refused (#724). validate-policy and the
# installer share it (#577): the installer re-checks the catalog it reads, as
# it does the profile (#357), so a mistyped value in an uncommitted edit is
# never read as "install".
catalog_track_only_valid() {
  case "$1" in
    true | false) return 0 ;;
    *) return 1 ;;
  esac
}

# Map a catalog source to the capability that gates installing it (#53 stage
# 2). brew_formula / npm_global / go_install are package installs
# (installPackages); brew_cask / mas are GUI apps (installGuiApps). manual and
# any unknown source map to nothing — never installed by tooling. Returns 1
# (and prints nothing) for the uninstallable sources.
source_install_capability() {
  case "$1" in
    brew_formula | npm_global | go_install) printf 'installPackages\n' ;;
    brew_cask | mas) printf 'installGuiApps\n' ;;
    *) return 1 ;;
  esac
}

# Whether the manager SOURCE needs is on PATH. npm_global / go_install depend
# on a runtime (node / go) that mise provides, and mas needs the `mas` CLI;
# absence means "skip", not "install failed". Single source for the
# source -> manager mapping (installer and catalog drift both use it).
manager_present() {
  case "$1" in
    brew_formula | brew_cask) command -v brew >/dev/null 2>&1 ;;
    npm_global) command -v npm >/dev/null 2>&1 ;;
    go_install) command -v go >/dev/null 2>&1 ;;
    mas) command -v mas >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

# Whether PROFILE may install SOURCE: the profile must be granted the gating
# capability (profile_grants_capability: literally true, and not forbidden by
# the profile's environmentKind — work / client / agent forbid installPackages
# / installGuiApps; sandbox forbids only secret access). Fail-closed — an
# unknown profile, an uninstallable source (manual / unknown), or a non-true,
# absent or forbidden capability all return 1. No side effects; prints
# nothing.
profile_installs_source() {
  local profile="$1" source="$2" cap
  cap="$(source_install_capability "$source")" || return 1
  profile_grants_capability "$profile" "$cap"
}

# Report drift between the declared catalog (packages.yaml) and what is
# actually installed, per source. Report-only: every path returns 0 so a
# caller under `set -e` (doctor.sh) keeps its exit code, and all probes are
# read-only with a missing package manager skipped rather than failed.
#
# Three drift kinds (see docs/policy-model.md):
#   - declared but not installed          -> warn (suggest installing)
#   - installed but not declared (sprawl) -> warn (undeclared)
#   - declared source vs reality mismatch -> info (declared in source S,
#                                            absent from S, yet the command
#                                            resolves on PATH)
#
# Matching uses the canonical installed id (pkg, defaulting to name) per
# source, never a cross-manager name table: the catalog design rejected
# cross-source availability checks as unreliable. The source-mismatch
# signal is deliberately weak ("not in S's inventory but on PATH") because
# it never guesses which other manager owns the tool. Undeclared detection
# uses `brew leaves` (top-level installs) so dependencies are not flagged,
# excludes the runtime's npm globals (npm, and corepack: bundled with node
# up to Node 24, `npm i -g corepack` from Node 25 on, #500; runtime domain,
# like node/go/uv), and is skipped for mas (the App Store carries many apps
# unrelated to the dev catalog; flagging them all would be noise).

# Probe the selected local Go without accepting a toolchain request from the
# caller's go.mod/go.work (#205). A failed query is unknown, never /bin.
go_bin_dir() {
  local gobin gopath
  gobin="$(GOTOOLCHAIN=local GO111MODULE=off GOWORK=off go env GOBIN 2>/dev/null)" || return 1
  if [[ -z "$gobin" ]]; then
    gopath="$(GOTOOLCHAIN=local GO111MODULE=off GOWORK=off go env GOPATH 2>/dev/null)" || return 1
    # Go installs into the first entry when GOPATH is a path list.
    gopath="${gopath%%:*}"
    [[ -n "$gopath" ]] || return 1
    gobin="${gopath%/}/bin"
  fi
  case "$gobin" in
    /*) ;;
    *) return 1 ;;
  esac
  [[ "$gobin" != *[[:cntrl:]]* ]] || return 1
  printf '%s' "$gobin"
}

# version_shaped TEXT — whether TEXT, what a command printed for its version,
# is one: a single word that starts with two numbers and a dot. A shim that
# exits 0 with a message, or with nothing, gave no version (#767).
version_shaped() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+[^[:space:]]*$ ]]
}

# with_deadline SECONDS COMMAND... — run COMMAND, a program, and end it after
# that many seconds (exit 142, by SIGALRM). For a program that starts nothing
# that would live on. The deadline is the system's perl: where that is not
# there, COMMAND is not started (exit 127).
deadline_perl=/usr/bin/perl
with_deadline() {
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL_UNICODE "$deadline_perl" -e \
    '$SIG{ALRM} = "DEFAULT"; alarm shift; exec { $ARGV[0] } @ARGV; exit 127' "$@"
}

# npm_quiet ARG... — npm for a question. Without these every call writes a
# debug log to ~/.npm/_logs, and one report pushes out the ten logs npm keeps;
# the last one asks the registry for a newer npm now and then (#767). The
# directory has to go with the number: at 0, npm still cleans up, and deletes
# every log it finds there. Options, not npm_config_* variables: one of the
# same name in capitals can win over those. npm reads ~/.gitconfig itself for
# some questions, and waits without end when that is a pipe (#787).
npm_deadline_seconds=60
npm_quiet() {
  with_deadline "$npm_deadline_seconds" npm "$@" --logs-max=0 --logs-dir=/dev/null --update-notifier=false
}

# Full installed inventory for SOURCE, one id per line. A successful empty
# inventory means absent; any probe/read/parse failure returns nonzero and
# callers must discard its output (#213). Report-only consumers warn and
# continue; the installer must not turn an unknown inventory into installs.
# Capture the WHOLE list before matching: `probe | grep -q` can lose an
# installed entry to SIGPIPE under pipefail (#143).
# INVENTORY_RUNNER is the function brew runs through: doctor sets one that
# gives what brew answered under a deadline (#767), the installer none.
# Emptied here, so that a variable of that name in the environment is never
# run.
INVENTORY_RUNNER=""
installed_inventory() {
  local source="$1" inventory dir query_status names name
  case "$source" in
    brew_formula) $INVENTORY_RUNNER brew list --formula -1 2>/dev/null ;;
    brew_leaves) $INVENTORY_RUNNER brew leaves 2>/dev/null ;;
    brew_cask) $INVENTORY_RUNNER brew list --cask -1 2>/dev/null ;;
    npm_global)
      inventory="$(npm_quiet ls -g --depth=0 --json 2>/dev/null)" || {
        query_status=$?
        # A detail of the warning each caller gives for a failed inventory. Not
        # a warn: this runs in the caller's $(...), past its count (#763).
        if [[ ! -x "$deadline_perl" ]]; then
          item "npm was not asked for its global inventory: $deadline_perl, which ends an npm that waits without end, is not there" >&2
        elif [[ "$query_status" -eq 142 ]]; then
          item "npm global inventory query did not end within ${npm_deadline_seconds}s and was ended (npm reads ~/.gitconfig, and waits there when that is a pipe)" >&2
        else
          item "npm global inventory query failed (exit $query_status); run 'npm ls -g --depth=0' manually to inspect dependency-tree problems" >&2
        fi
        return 1
      }
      [[ -n "$inventory" ]] || return 1
      printf '%s\n' "$inventory" | yq -e -p json \
        '(tag == "!!map") and ((.dependencies == null) or ((.dependencies | tag) == "!!map"))' >/dev/null 2>&1 || return 1
      printf '%s\n' "$inventory" | yq -p json '.dependencies // {} | keys | .[]' 2>/dev/null ;;
    go_install)
      dir="$(go_bin_dir)" || return 1
      if [[ ! -e "$dir" && ! -L "$dir" ]]; then
        # Under a parent without search permission an existing dir looks
        # absent too: that is unknown, not an empty inventory (#576).
        absence_confirmed "$dir" || return 1
        return 0
      fi
      [[ -d "$dir" && -r "$dir" && -x "$dir" ]] || return 1
      # -L tests what an entry points to: a symlink to an executable file
      # counts as installed, so --apply never replaces a version put there
      # by hand (#724). A dangling link is not counted; a link find cannot
      # follow (a loop) fails the query, which leaves the inventory unknown.
      # Executable means by the user running this (-x), not the owner's bit
      # (-perm -u+x read another owner's 0500 file as installed).
      # -print, not -exec basename: BSD find does not fail when the exec
      # does, so a basename that could not run would read as an empty
      # inventory (Codex review, PR #726).
      names="$(find -L "$dir" -mindepth 1 -maxdepth 1 -type f -print 2>/dev/null)" || return 1
      while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        # find called it a regular file: a test that cannot say so now (a
        # link chain past the resolution limit, a race) leaves the inventory
        # unknown instead of dropping the name (Codex review, PR #726).
        [[ -f "$name" ]] || return 1
        [[ -x "$name" ]] && printf '%s\n' "${name##*/}"
      done <<< "$names"
      return 0 ;;
    mas)
      inventory="$(mas list 2>/dev/null)" || return 1
      printf '%s\n' "$inventory" | LC_ALL=C awk '{print $1}' 2>/dev/null ;;
    *) return 1 ;;
  esac
}

# catalog_gap KIND TEXT — one gap of report_catalog_drift, whose locals it
# uses: a warn of its own, or only counted when the caller asked for counts.
catalog_gap() {
  if [[ "$gap_mode" != count ]]; then
    warn "$2"
  elif [[ "$1" == absent ]]; then
    gap_absent=$((gap_absent + 1))
  else
    gap_undeclared=$((gap_undeclared + 1))
  fi
}

# report_catalog_drift [count] — with `count`, for a profile that installs
# nothing from the catalog, what is not installed and what is not declared
# are two numbers in one line instead of a warn each (#767): there is
# nothing to do about either. An inventory that failed stays a warn.
report_catalog_drift() {
  local gap_mode="${1:-each}"
  if ! require_yq; then
    warn "yq unavailable; skipping catalog drift"
    return 0
  fi
  if [[ ! -f "$PACKAGES_FILE" ]]; then
    warn "catalog missing: $PACKAGES_FILE; skipping drift"
    return 0
  fi

  local rows
  if ! rows="$(catalog_packages)" || [[ -z "$rows" ]]; then
    warn "could not read catalog packages; skipping drift"
    return 0
  fi
  # A catalog with YAML anchors, aliases or merge keys marks every row
  # "merge-key" (catalog_packages): its track_only cannot be trusted, so no
  # entry is judged against the inventories (a track-only one would read as
  # "not installed"). validate-policy refuses such a catalog (#724).
  if LC_ALL=C awk -F'|' '$5 == "merge-key" { found = 1 } END { exit !found }' <<< "$rows"; then
    warn "catalog uses YAML anchors, aliases or merge keys (<<); skipping drift (run validate-policy)"
    return 0
  fi

  # The inventories and declared sets are held in variables, one id per
  # line, not temp files: an interrupt (Ctrl-C while brew / npm answer)
  # then leaves nothing behind, and doctor writes no file (#329).
  local brew_formulae="" brew_leaves="" brew_casks="" npm_globals="" go_bins="" mas_ids=""
  local decl_brew_formula="" decl_brew_cask="" decl_npm="" decl_go_bins=""

  # A failed inventory is distinct from an absent manager. Keep successful
  # sources inspectable, but never infer absence or sprawl from failed ones.
  local have_brew=0 have_npm=0 have_go=0 have_mas=0 gobin="" npm_root
  local inventory_failures="" failed_source
  if manager_present brew_formula; then
    have_brew=1
    brew_formulae="$(installed_inventory brew_formula)" || inventory_failures+=$'brew_formula\n'
    brew_leaves="$(installed_inventory brew_leaves)" || inventory_failures+=$'brew_leaves\n'
    brew_casks="$(installed_inventory brew_cask)" || inventory_failures+=$'brew_cask\n'
  fi
  if manager_present npm_global; then
    have_npm=1
    npm_globals="$(installed_inventory npm_global)" || inventory_failures+=$'npm_global\n'
  fi
  # An absent manager is a skip; never guess GOPATH when go cannot answer.
  if manager_present go_install; then
    have_go=1
    if ! gobin="$(go_bin_dir)" || ! go_bins="$(installed_inventory go_install)"; then
      inventory_failures+=$'go_install\n'
    fi
  fi
  if manager_present mas; then
    have_mas=1
    mas_ids="$(installed_inventory mas)" || inventory_failures+=$'mas\n'
  fi
  while IFS= read -r failed_source; do
    [[ -z "$failed_source" ]] && continue
    warn "catalog inventory INCOMPLETE: $failed_source probe failed; absence and sprawl checks skipped for this source"
  done <<< "$inventory_failures"

  # Report which inventories were inspected. npm's global root differs by
  # active node (mise-managed vs system); naming it avoids misreading a
  # shim-shadowed inventory (same root cause as the mise shims problem).
  if [[ "$have_brew" -eq 1 ]]; then
    item "brew: $(command -v brew)"
  else
    item "brew: not found (brew sources skipped)"
  fi
  if [[ "$have_npm" -eq 1 ]]; then
    # Only one absolute path is an answer (#767).
    npm_root="$(npm_quiet root -g 2>/dev/null)" || npm_root=""
    [[ "$npm_root" == /* && "$npm_root" != *$'\n'* ]] || npm_root=""
    item "npm: $(command -v npm) (global root: $(display_safe "${npm_root:-unknown}"))"
  else
    item "npm: not found (npm_global sources skipped)"
  fi
  if [[ "$have_go" -eq 1 ]]; then
    item "go bin: $(display_safe "${gobin:-unknown}")"
  else
    item "go: not found (go_install sources skipped)"
  fi
  if [[ "$have_mas" -eq 1 ]]; then
    item "mas: $(command -v mas)"
  else
    item "mas: not found (mas sources skipped)"
  fi

  # compared: an inventory was read and held against the catalog. mas has no
  # check for undeclared apps, so only an entry of its own counts there.
  # unjudged: an entry validate-policy refuses was passed over.
  local drift_count=0 gap_absent=0 gap_undeclared=0 compared=0 unjudged=0
  local name source pkg bin track_only canonical bincmd
  while IFS='|' read -r name source pkg bin track_only; do
    canonical="${pkg:-$name}"
    bincmd="${bin:-$name}"

    # Accumulate declared sets (track-only included: a declared track-only
    # entry must not later surface as undeclared sprawl).
    case "$source" in
      brew_formula) decl_brew_formula+="$canonical"$'\n' ;;
      brew_cask) decl_brew_cask+="$canonical"$'\n' ;;
      npm_global) decl_npm+="$canonical"$'\n' ;;
      go_install) decl_go_bins+="$bincmd"$'\n' ;;
    esac

    # Whether such an entry is track-only cannot be told (#837): judged, a
    # track-only one would read as "not installed".
    if ! catalog_track_only_valid "$track_only"; then
      warn "catalog entry ${name:-(no name)} cannot be used as written; not judged (run validate-policy)"
      unjudged=1
      continue
    fi

    # track-only / manual entries are inventory only; never installed by
    # tooling, so they produce no "not installed" drift.
    if [[ "$track_only" == "true" || "$source" == "manual" ]]; then
      if command -v "$bincmd" >/dev/null 2>&1; then
        item "track-only present: $name ($source)"
      else
        item "track-only, not present: $name ($source)"
      fi
      continue
    fi

    if grep -Fxq -- "$source" <<< "$inventory_failures"; then
      item "skip $name: $source inventory unavailable"
      continue
    fi

    case "$source" in
      brew_formula)
        if [[ "$have_brew" -eq 0 ]]; then
          item "skip $name: brew not available"
        elif grep -Fxq -- "$canonical" <<< "$brew_formulae"; then
          ok "installed: $name (brew_formula)"
        elif command -v "$bincmd" >/dev/null 2>&1; then
          info "source drift: $name declared brew_formula, absent from brew; '$bincmd' on PATH (installed elsewhere?)"
          drift_count=$((drift_count + 1))
        else
          catalog_gap absent "not installed: $name (brew_formula)"
          drift_count=$((drift_count + 1))
        fi
        ;;
      brew_cask)
        if [[ "$have_brew" -eq 0 ]]; then
          item "skip $name: brew not available"
        elif grep -Fxq -- "$canonical" <<< "$brew_casks"; then
          ok "installed: $name (brew_cask)"
        else
          catalog_gap absent "not installed: $name (brew_cask)"
          drift_count=$((drift_count + 1))
        fi
        ;;
      npm_global)
        if [[ "$have_npm" -eq 0 ]]; then
          item "skip $name: npm not available"
        elif grep -Fxq -- "$canonical" <<< "$npm_globals"; then
          ok "installed: $name (npm_global)"
        elif command -v "$bincmd" >/dev/null 2>&1; then
          info "source drift: $name declared npm_global, absent from npm -g; '$bincmd' on PATH (installed elsewhere?)"
          drift_count=$((drift_count + 1))
        else
          catalog_gap absent "not installed: $name (npm_global)"
          drift_count=$((drift_count + 1))
        fi
        ;;
      go_install)
        if [[ "$have_go" -eq 0 ]]; then
          item "skip $name: go not available"
        elif grep -Fxq -- "$bincmd" <<< "$go_bins"; then
          ok "installed: $name (go_install)"
        elif command -v "$bincmd" >/dev/null 2>&1; then
          info "source drift: $name declared go_install, absent from go bin; '$bincmd' on PATH (installed elsewhere?)"
          drift_count=$((drift_count + 1))
        else
          catalog_gap absent "not installed: $name (go_install)"
          drift_count=$((drift_count + 1))
        fi
        ;;
      mas)
        if [[ "$have_mas" -eq 0 ]]; then
          item "skip $name: mas not available"
        else
          compared=1
          if grep -Fxq -- "$canonical" <<< "$mas_ids"; then
            ok "installed: $name (mas)"
          else
            catalog_gap absent "not installed: $name (mas)"
            drift_count=$((drift_count + 1))
          fi
        fi
        ;;
      *)
        # validate-policy rejects unknown sources; defensive skip here.
        item "skip $name: unhandled source $source"
        ;;
    esac
  done <<< "$rows"

  # Undeclared (sprawl): installed top-level items absent from the catalog.
  if [[ "$have_brew" -eq 1 ]] && ! grep -Fxq brew_leaves <<< "$inventory_failures"; then
    compared=1
    while IFS= read -r f; do
      [[ -z "$f" ]] && continue
      grep -Fxq -- "$f" <<< "$decl_brew_formula" || {
        catalog_gap undeclared "undeclared: $(display_safe "$f") (brew_formula leaf not in catalog)"
        drift_count=$((drift_count + 1))
      }
    done <<< "$brew_leaves"
  fi
  if [[ "$have_brew" -eq 1 ]] && ! grep -Fxq brew_cask <<< "$inventory_failures"; then
    compared=1
    while IFS= read -r c; do
      [[ -z "$c" ]] && continue
      grep -Fxq -- "$c" <<< "$decl_brew_cask" || {
        catalog_gap undeclared "undeclared: $(display_safe "$c") (brew_cask not in catalog)"
        drift_count=$((drift_count + 1))
      }
    done <<< "$brew_casks"
  fi
  if [[ "$have_npm" -eq 1 ]] && ! grep -Fxq npm_global <<< "$inventory_failures"; then
    compared=1
    while IFS= read -r n; do
      [[ -z "$n" ]] && continue
      case "$n" in npm|corepack) continue ;; esac
      grep -Fxq -- "$n" <<< "$decl_npm" || {
        catalog_gap undeclared "undeclared: $(display_safe "$n") (npm global not in catalog)"
        drift_count=$((drift_count + 1))
      }
    done <<< "$npm_globals"
  fi
  if [[ "$have_go" -eq 1 ]] && ! grep -Fxq go_install <<< "$inventory_failures"; then
    compared=1
    while IFS= read -r b; do
      [[ -z "$b" ]] && continue
      # `go` and `gofmt` are the Go distribution's own binaries, shipped in
      # $GOROOT/bin. A toolchain manager (mise, unless go.set_gobin = false as
      # the managed config sets since #305) sets GOBIN to that same dir, so
      # they can land in the scanned bin dir next to `go install` packages.
      # They are not catalog-managed go_install sprawl -- they cannot be
      # declared or removed via the catalog -- so exclude them from undeclared
      # detection, the same way npm's runtime npm/corepack are excluded.
      case "$b" in
        go|gofmt) continue ;;
      esac
      grep -Fxq -- "$b" <<< "$decl_go_bins" || {
        catalog_gap undeclared "undeclared: $(display_safe "$b") (go binary not in catalog)"
        drift_count=$((drift_count + 1))
      }
    done <<< "$go_bins"
  fi

  if [[ "$gap_mode" == count && $((gap_absent + gap_undeclared)) -gt 0 ]]; then
    item "catalog: $gap_absent entries not installed, $gap_undeclared installed but not in the catalog; counts only, because this profile installs nothing from it (installPackages and installGuiApps are false)"
  fi
  if [[ "$drift_count" -eq 0 && -z "$inventory_failures" && "$unjudged" -eq 0 ]]; then
    if [[ "$compared" -eq 1 ]]; then
      ok "no catalog drift"
    else
      item "catalog: nothing was compared: no package manager that its entries need is on PATH"
    fi
  fi

  return 0
}

# Valid `type` values for a backup-paths entry. An unknown type is a
# fail-closed validation error. See docs/private-backup.md.
known_backup_path_types() {
  printf '%s\n' \
    file \
    dir
}

# Emit one row per backup-paths entry as pipe-joined fields:
#   type|category|path
# type and category are raw (empty when unset). path is emitted LAST.
# Read each whole row with `IFS= read -r line`, then extract the two leading
# fields with `${line%%|*}` / `${line#*|}` and keep the remainder as path.
# The validated leading fields contain no "|", so this preserves every "|"
# in path, including a trailing one that `IFS='|' read` would discard.
# Empty leading fields are preserved too. This reads the data file, not
# user input, so values are not passed through strenv.
#
# The row format is only unambiguous for values it can carry, so the WHOLE
# file is validated before any row is emitted (#246) — the same rule for the
# committed baseline and the non-committed local supplement, which is user
# input at runtime: every entry must be a map with a non-empty string path
# that has no control characters (a newline inside a path would split into
# two plausible rows), and type / category, when present, must be strings
# without "|" (a "|" in category shifts the fields and corrupts the path)
# or control characters. Fails closed (non-zero, no rows) with one message.
# `backup_paths` itself may be absent or null (no entries) but must otherwise
# be a sequence — checked explicitly, because yq's `// []` would also turn a
# scalar `false` into an empty list and let it pass (Codex review, PR #254).
#
# Shape of the expression: one boolean per rule, collected into an array and
# folded with `all`. In yq, `and` / `or` bind LOOSER than `|`, so a predicate
# written after `|` must be wrapped in its own parentheses — otherwise the
# right-hand side is evaluated against the document root and the whole check
# reads false even for a valid file (measured on yq v4.53.3).
backup_paths_in() {
  local file="$1"
  if ! yq -e '[
      ((.backup_paths == null) or ((.backup_paths | tag) == "!!seq")),
      ([.backup_paths[]? | (tag == "!!map")] | all),
      ([.backup_paths[]? | (((.path | tag) == "!!str") and (.path != ""))] | all),
      ([.backup_paths[]? | (((.path | tag) == "!!str") and ((.path | test("[\\x00-\\x1f\\x7f]")) | not))] | all),
      ([.backup_paths[]? | ((.type == null) or (((.type | tag) == "!!str") and ((.type | test("[|\\x00-\\x1f\\x7f]")) | not)))] | all),
      ([.backup_paths[]? | ((.category == null) or (((.category | tag) == "!!str") and ((.category | test("[|\\x00-\\x1f\\x7f]")) | not)))] | all)
    ] | all' "$file" >/dev/null 2>&1; then
    fail "backup-paths entry invalid in $file: every entry must be a map with a non-empty string path (no control characters); type / category, when present, must be strings without '|' or control characters"
    return 1
  fi
  yq '.backup_paths[]? | [(.type // ""), (.category // ""), (.path // "")] | join("|")' "$file"
}

backup_paths() {
  backup_paths_in "$BACKUP_PATHS_FILE"
}

# Single source of truth for the mechanical safety rules a backup-paths
# entry must satisfy: a non-empty, canonical home-relative path with no "..",
# control characters, or glob metacharacters (* ? [). Returns 0 if safe, 1 otherwise;
# prints nothing (the caller decides how to report). Shared by
# validate-policy.sh (catalog validation) and the private-backup tooling
# (runtime target resolution) so the rule cannot drift between them. The
# private-backup runtime additionally rejects symlinks.
backup_path_is_safe() {
  local path="$1"
  [[ -n "$path" ]] || return 1
  case "$path" in
    /*) return 1 ;;
    *..*) return 1 ;;
    *[*?[]*) return 1 ;;
    . | ./* | */./* | */. | *//* | */ | *[[:cntrl:]]*) return 1 ;;
  esac
  return 0
}

# chezmoi_data_profile JSON — the profile that `chezmoi data --format=json`
# names, or nothing when it has no such key (or a null one). Non-zero when
# JSON is not exactly one object, names it twice, or the value is not a name:
# an empty string, another type, or a string that JSON writes with an escape
# (a line break, a NUL, a quote, a backslash). yq writes the value as JSON, so
# the escapes are seen here; a command substitution would drop a trailing line
# break and a NUL, and make another name of it.
chezmoi_data_profile() {
  local answer
  [[ -n "$1" ]] || return 1
  answer="$(printf '%s\n' "$1" | yq eval-all -p json -o json -I 0 \
    '[.] | select(length == 1) | .[0] | select(tag == "!!map") | select([keys | .[] | select(. == "profile")] | length < 2) | .profile' 2>/dev/null)" || return 1
  case "$answer" in
    null) ;;
    *\\*) return 1 ;;
    \"?*\")
      answer="${answer#\"}"
      printf '%s\n' "${answer%\"}"
      ;;
    *) return 1 ;;
  esac
}

# Resolve the machine's actual profile from the live chezmoi config,
# fail-closed. Prints the profile name on success; on any failure
# (chezmoi absent, config unreadable, empty/null profile) prints nothing
# and returns non-zero. The private-backup runtime gate (issue #60) must
# never fall back to a default profile: an environment whose profile
# cannot be proven must refuse, not silently assume personal. This reads
# the real config (`chezmoi data`), not a CLI argument, so a caller cannot
# talk the gate into a more permissive profile than the host actually has.
resolve_runtime_profile() {
  if ! command -v chezmoi >/dev/null 2>&1; then
    return 1
  fi
  # Capture `chezmoi data` separately rather than piping it straight into
  # yq: a `chezmoi data | yq` pipeline reports only yq's exit status, so a
  # `chezmoi data` that fails yet still prints parseable JSON would be
  # masked by a successful yq and slip through. The gate must not depend
  # on the caller having `set -o pipefail`, so check chezmoi's status first.
  local data profile
  data="$(chezmoi data --format=json 2>/dev/null)" || return 1
  profile="$(chezmoi_data_profile "$data")" || return 1
  [[ -n "$profile" && "$profile" != "null" ]] || return 1
  printf '%s\n' "$profile"
}

# Pure capability check for a named profile (no chezmoi dependency, so it
# is unit-testable). Returns 0 only when the profile is granted
# allowSecretsAccess (profile_grants_capability): literally true, and not
# forbidden by its environmentKind (work / client / agent / sandbox all
# forbid it). A missing profile, a missing capability, any non-true value
# (false / absent) or a forbidden true returns 1.
profile_allows_secrets_access() {
  local profile="$1"
  profile_grants_capability "$profile" allowSecretsAccess
}

# Runtime gate for the private-backup tooling (issue #60). The archive may
# contain secrets, so backup / restore may run only where the host's real
# profile grants allowSecretsAccess (personal today; work / client / agent
# / sandbox are forbidden by policy, and that is checked here too: #357).
# Fail-closed at every step: an unresolvable profile, an unknown profile, a
# profile that breaks its environmentKind, or allowSecretsAccess != true all
# refuse with exit-worthy non-zero. Prints a one-line reason; never prints
# secrets or paths.
require_secrets_access() {
  local profile
  if ! profile="$(resolve_runtime_profile)"; then
    fail "cannot resolve the machine profile from chezmoi config; refusing (private-backup needs allowSecretsAccess=true). Run: chezmoi init --source ~/dotfiles"
    return 1
  fi
  if ! profile_exists "$profile"; then
    fail "machine profile '$profile' is not defined in profiles.yaml; refusing private-backup"
    return 1
  fi
  require_environment_kind_limits "$profile" "refusing private-backup" || return 1
  if ! profile_allows_secrets_access "$profile"; then
    fail "profile '$profile' does not grant secret access (allowSecretsAccess != true); private-backup refuses to run here"
    return 1
  fi
  ok "secret access granted for profile '$profile'"
  return 0
}

# git_default_excludes_file — the global excludes file git reads when
# core.excludesFile is unset: $XDG_CONFIG_HOME/git/ignore if that variable is
# set and non-empty, else $HOME/.config/git/ignore (git's rule). Trailing
# slashes are stripped (all of them, #309) so the result compares equal to a
# chezmoi target path; callers also compare with -ef for other aliases.
git_default_excludes_file() {
  local xdg="${XDG_CONFIG_HOME:-}"
  [[ -n "$xdg" ]] || xdg="$HOME/.config"
  while [[ "$xdg" == */ ]]; do xdg="${xdg%/}"; done
  printf '%s/git/ignore\n' "$xdg"
}

# path_state PATH — what is at PATH, the file a link there points to included,
# in a word (#767):
#   file      a regular file
#   directory
#   other     something else: a pipe, a socket, a device
#   absent    nothing, for certain
#   unknown   neither is seen, and it cannot be told to be missing
# Only `absent` may be called missing. Opening it tells the reason [[ -e ]]
# hides, as cd does in absence_confirmed: ENOENT and ENOTDIR mean missing,
# EACCES, ELOOP and the rest that it could not be told. Each answer is of
# something seen: "there, and not a regular file" would call one that came
# after the first look `other` (Codex review on PR #778). A pipe is told
# before the open, which would wait for a writer; only one that comes in
# between the two could still make it wait.
path_state() {
  local err
  if [[ -f "$1" ]]; then
    printf 'file\n'
  elif [[ -d "$1" ]]; then
    printf 'directory\n'
  elif [[ -p "$1" || -S "$1" || -b "$1" || -c "$1" ]]; then
    printf 'other\n'
  elif err="$( (LC_ALL=C; : < "$1") 2>&1)"; then
    printf 'unknown\n' # it came in between
  else
    case "$err" in
      *": No such file or directory" | *": Not a directory") printf 'absent\n' ;;
      *) printf 'unknown\n' ;;
    esac
  fi
}

# git_deadline_seconds — by when a git that is asked something is ended.
# Whatever it is asked, git opens its global and system files and what they
# include, and it waits without end for one that is a pipe (#787). An answer
# takes milliseconds.
git_deadline_seconds=10

# apply_source_state DIR — what is checked out in DIR, the directory a chezmoi
# apply writes from (#764), in a line:
#   main COMMIT          the branch main
#   branch COMMIT NAME   another one
#   detached COMMIT      a commit, on no branch
#   absent               no DIR, for certain
#   unread               anything else: not a directory this user can read, not
#                        in the work tree of a repository, a repository git
#                        passes over for the one around it, a branch without
#                        a commit, a commit that is not here, a git that fails
# git runs under `env -i`, so an exported GIT_DIR does not lead it to another
# repository, and it fetches nothing for a commit that is missing here: a git
# that does not know --no-lazy-fetch fails, where it would ignore the variable
# of that name. The branch is asked by its whole name, since a short one, HEAD
# included, can be a tag; the commit by its id, since a ref can outlive the
# object it names. The length is given, since core.abbrev can make it whole.
apply_source_state() {
  local dir="$1" inside up at ref ref_rc=0 id commit git_there
  if [[ -n "$dir" && "$(path_state "$dir")" == absent ]]; then
    printf 'absent\n'
    return 0
  fi
  git_there=(with_deadline "$git_deadline_seconds" env -i PATH="$PATH" HOME="$HOME" git --no-lazy-fetch -C "$dir")
  if ! [[ -d "$dir" && -r "$dir" && -x "$dir" ]] || ! git_version_line >/dev/null \
    || ! inside="$("${git_there[@]}" rev-parse --is-inside-work-tree 2>/dev/null)" || [[ "$inside" != true ]] \
    || ! up="$("${git_there[@]}" rev-parse --show-cdup 2>/dev/null)"; then
    printf 'unread\n'
    return 0
  fi
  # From DIR up to the top git found, "../" for each step: a .git below that
  # top is a repository git could not read.
  at="$dir/"
  while [[ -n "$up" ]]; do
    if [[ "$up" != ../* || -L "$at.git" || "$(path_state "$at.git")" != absent ]]; then
      printf 'unread\n'
      return 0
    fi
    at+="../"
    up="${up#../}"
  done
  # 1 is a HEAD on no branch; any other failure is no answer.
  ref="$("${git_there[@]}" symbolic-ref -q HEAD 2>/dev/null)" || ref_rc=$?
  case "$ref_rc" in
    0) id="$("${git_there[@]}" show-ref --verify --hash "$ref" 2>/dev/null)" || id="" ;;
    1) id="$("${git_there[@]}" rev-parse --verify HEAD 2>/dev/null)" || id="" ;;
    *) id="" ;;
  esac
  if [[ -z "$id" ]] || ! commit="$("${git_there[@]}" rev-parse --short=7 --verify "$id^{commit}" 2>/dev/null)"; then
    printf 'unread\n'
  elif [[ "$ref_rc" -eq 1 ]]; then
    printf 'detached %s\n' "$commit"
  elif [[ "$ref" == refs/heads/main ]]; then
    printf 'main %s\n' "$commit"
  else
    printf 'branch %s %s\n' "$commit" "${ref#refs/heads/}"
  fi
}

# npmrc_credentials FILE — whether FILE, an npmrc, names a credential now
# (#767): `yes N` on N lines, `no` also when there is no such file, `unknown`
# when it could not be told. By the name of the key alone, in a comment too;
# no value is read or printed.
npmrc_credentials() {
  local lines rc=0
  case "$(path_state "$1")" in
    file) ;;
    unknown) printf 'unknown\n'; return 0 ;;
    *) printf 'no\n'; return 0 ;;
  esac
  # grep exits 1 for a count of 0 and above that when it could not read.
  lines="$(grep -cE '_(auth|password)' "$1" 2>/dev/null)" || rc=$?
  if [[ "$rc" -eq 0 && "$lines" =~ ^[1-9][0-9]*$ ]]; then
    printf 'yes %s\n' "$lines"
  elif [[ "$rc" -eq 1 ]]; then
    printf 'no\n'
  else
    printf 'unknown\n'
  fi
}

# target_unknown PATH — for a caller that asks only that of path_state.
target_unknown() {
  [[ "$(path_state "$1")" == unknown ]]
}

# git_from_root — git as every question about its configuration runs it: from
# /, which is no repository, without the variables that name one and without
# GIT_CONFIG, which makes `git config`, and no other git command, read the
# file it names instead. So neither these nor the directory the caller was
# started in change an answer (#787).
git_from_root=(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_CONFIG git -C /)

# git_config_ask COMMAND... — run COMMAND, a `git config --null` question, by
# the deadline and read its whole answer (#787): git_config_rc is its exit
# status (142 at the deadline), git_config_records what it printed, an element
# for each NUL. Split there and not at the lines, a value keeps a newline in
# it or at its end. A listing prints KEY<newline>VALUE, and KEY alone for a key
# without a value. A caller looks at the status first: what a git that fails
# has printed is no answer.
git_config_records=()
git_config_rc=0
git_config_ask() {
  # The C locale, for git too: in a UTF-8 one its --get-regexp does not match
  # a key with an invalid byte in it, and answers that there is none.
  local -x LC_ALL=C
  local record="" last
  git_config_records=()
  while IFS= read -r -d '' record; do
    git_config_records+=("$record")
  done < <({
    rc=0
    with_deadline "$git_deadline_seconds" "$@" </dev/null || rc=$?
    printf '\0%s' "$rc"
  } 2>/dev/null)
  # Behind the NUL of its own is the status, before it nothing, or the end of
  # an answer that was cut off, which is none whatever the status.
  git_config_rc="${record:-128}"
  last=$((${#git_config_records[@]} - 1))
  if [[ "$last" -ge 0 ]]; then
    [[ -z "${git_config_records[$last]}" || "$git_config_rc" -ne 0 ]] || git_config_rc=128
    unset "git_config_records[$last]"
  fi
}

# git_config_ask_alone ARG... — ask `git ARG...`, a question about one file or
# one repository, so that the answer is that file's or that repository's:
# without the global and the system configuration, which git opens for that too,
# and fails or waits there, and without any other variable of git's. One that
# names a place (GIT_OBJECT_DIRECTORY) or a format (GIT_REFERENCE_BACKEND)
# makes git take a good repository for none.
git_config_ask_alone() {
  local name
  local -a alone=(env)
  for name in ${!GIT_@}; do
    alone+=(-u "$name")
  done
  git_config_ask "${alone[@]}" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL= git -C / "$@"
}

# git_config_outside_repo ARG... — ask `git config ARG...` as git resolves the
# key outside any repository (#767): the system file, $XDG_CONFIG_HOME/git/config
# and ~/.gitconfig, with their includes. `--global --get` is not that: with a
# ~/.gitconfig there it reads that file alone, so a key set only in
# ~/.config/git/config would look unset. The steps doctor shows run the same
# words.
git_config_outside=("${git_from_root[@]}" config --includes)
git_config_outside_repo() {
  git_config_ask "${git_config_outside[@]}" --null "$@"
}

# git_config_in_file FILE ARG... — ask `git config ARG...` about FILE alone.
git_config_in_file() {
  git_config_ask_alone config --file "$1" --null "${@:2}"
}

# git_version_line — what `git --version` prints, asked without the global and
# the system file: with one it cannot read, git fails that too (2.54.0), and
# a git that runs would look like one that does not. Fails when that is no
# version, or none by the deadline: what is there is not git, and nothing else
# it says counts.
git_version_line() {
  local line
  line="$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL='' with_deadline "$git_deadline_seconds" git --version </dev/null 2>/dev/null)" || return 1
  [[ "$line" == "git version "[0-9]* ]] || return 1
  printf '%s\n' "$line"
}

# git_config_state — whether what git_config_outside_repo answers is the whole
# configuration. Callers ask this first: in every state but ok "not set" may
# be untrue. Prints one line:
#   ok
#   none             no git on PATH
#   unasked          with_deadline has no perl here, and git is not asked
#                    without a deadline
#   norun            a git that does not run (macOS without the Command Line
#                    Tools has one)
#   relative <NAME>  this variable names a place git takes from the directory
#                    it runs in, so there is no one answer
#   special <PATH>   this global file is a pipe, a socket or a device, so git
#                    was not asked: it waits for a pipe without end, whatever
#                    the question (#787). /dev/null is how GIT_CONFIG_GLOBAL
#                    says that there is no file
#   silent           git did not answer by the deadline: the system file, or
#                    one that is included, may be a pipe
#   error            git cannot read a file: a syntax error, a system or an
#                    included file it may not read. Every question fails then,
#                    also one about a key another file sets
#   shut <PATH>      git may not read this global file, or it cannot be told
#                    to be absent. git goes on without it and says nothing
#                    (2.54.0)
git_config_state() {
  local name file config_files
  if ! command -v git >/dev/null 2>&1; then
    printf 'none\n'
    return 0
  elif [[ ! -x "$deadline_perl" ]]; then
    printf 'unasked\n'
    return 0
  elif ! git_version_line >/dev/null; then
    printf 'norun\n'
    return 0
  fi
  for name in GIT_CONFIG_GLOBAL XDG_CONFIG_HOME GIT_CONFIG_SYSTEM; do
    [[ -n "${!name:-}" && "${!name}" != /* ]] || continue
    printf 'relative %s\n' "$name"
    return 0
  done
  config_files=("${XDG_CONFIG_HOME:-$HOME/.config}/git/config" "$HOME/.gitconfig")
  [[ -z "${GIT_CONFIG_GLOBAL+set}" ]] || config_files=("$GIT_CONFIG_GLOBAL")
  for file in "${config_files[@]}"; do
    [[ "$(path_state "$file")" == other && ! "$file" -ef /dev/null ]] || continue
    printf 'special %s\n' "$file"
    return 0
  done
  git_config_outside_repo --list
  case "$git_config_rc" in
    0) ;;
    142) printf 'silent\n'; return 0 ;;
    *) printf 'error\n'; return 0 ;;
  esac
  for file in "${config_files[@]}"; do
    # Set to "", GIT_CONFIG_GLOBAL means no global file: nothing is there.
    [[ ! -r "$file" ]] || continue
    if [[ -e "$file" ]] || target_unknown "$file"; then
      printf 'shut %s\n' "$file"
      return 0
    fi
  done
  printf 'ok\n'
}

# git_config_problem STATE — what a STATE of git_config_state other than ok
# means, in words that end without a period.
git_config_problem() {
  case "$1" in
    none) printf 'git is not on PATH' ;;
    unasked) printf 'git was not asked: %s, which ends a git that waits without end, is not there' "$deadline_perl" ;;
    norun) printf 'git is on PATH but does not run' ;;
    relative\ *) printf '%s is a relative path, so which file git reads depends on the directory it runs in' "${1#relative }" ;;
    special\ *) printf '%s is not a regular file, so git was not asked: when that is a pipe, every git command waits there without end' "${1#special }" ;;
    silent) printf 'git gave no answer about its global and system configuration within %ss and was ended: the system file, or one that is included, may be a pipe, and every git command waits there without end' "$git_deadline_seconds" ;;
    shut\ *) printf 'git may not read %s and goes on without it, with no message, so what it sets is not in effect' "${1#shut }" ;;
    *) printf 'git cannot read its global or system configuration (a syntax error, or no permission), so most git commands fail' ;;
  esac
}

# git_path_setting KEY — classify a key whose value is a path the way git
# resolves it outside any repository (#248). Prints exactly one line:
#   unset         no file sets the key
#   empty         it is set to "": for core.excludesFile git then reads NO
#                 global excludes file at all, not even its default; for
#                 core.hooksPath it runs no hook of any repository
#   path <PATH>   it is set (~ expanded by --type=path)
#   other         it is set to a path with a newline in it, at its end too: no
#                 managed one has that, and a line cannot hold it (#787)
#   error         git_config_state is not ok, or git cannot read this key (no
#                 value, a ~user that is not there)
# A caller that keeps git_config_state's answer in git_config_answer is not
# made to wait for it again.
# Repository-local config is deliberately not consulted: it would make the
# answer depend on the cwd, and a repo-local core.excludesFile is that repo's
# own business, not the global state these checks report on.
git_path_setting() {
  if [[ "${git_config_answer:-$(git_config_state)}" != ok ]]; then
    printf 'error\n'
    return 0
  fi
  git_config_outside_repo --type=path --get "$1"
  case "$git_config_rc" in
    0)
      case "${git_config_records[0]}" in
        "") printf 'empty\n' ;;
        *$'\n'*) printf 'other\n' ;;
        *) printf 'path %s\n' "${git_config_records[0]}" ;;
      esac
      ;;
    1) printf 'unset\n' ;;
    *) printf 'error\n' ;;
  esac
}

# git_path_setting_is SETTING PATH — whether SETTING, as git_path_setting
# prints it, names PATH: spelled the same, or the same file. A relative one
# never does: git takes it from each repository, or from where it runs.
git_path_setting_is() {
  [[ "$1" == "path $2" || ( "$1" == "path /"* && "${1#path }" -ef "$2" ) ]]
}

# git_hook_gate_script_armable PATH — whether one agent-tools script meets
# the arming probe's own condition (.chezmoitemplates/git-hook-gates-armed):
# PATH, symlinks followed, is a regular file with its OWNER-execute bit set
# (the template's perm/64 mod 2, on the mode stat -L reads). doctor and
# preflight judge "apply arms the gates" with this, so their prediction is
# the render's (#719). It is not whether the current user may run the file:
# a template cannot ask that (chezmoi's stat carries no owner, and lookPath
# fails the render on a file it may not execute), so the observers check -x
# on their own and warn when an armed deploy could not run. Returns 0 when
# it is such a file, 1 when it is not (missing, not a regular file, or no
# owner-execute bit), and 2 when the mode could not be read: whether PATH
# exists cannot be told (#767), or stat failed or printed no octal mode (a
# GNU stat ahead of the system one on macOS takes -f for --file-system).
# chezmoi reads the mode itself, so 2 says nothing about the render: the
# caller must report it as unknown, never as "does not arm" (Codex review on
# PR #731).
git_hook_gate_script_armable() {
  local mode
  if target_unknown "$1"; then return 2; fi
  [[ -f "$1" ]] || return 1
  if [[ "$(uname)" == "Darwin" ]]; then
    mode="$(stat -L -f '%Lp' "$1" 2>/dev/null)" || return 2
  else
    mode="$(stat -L -c '%a' "$1" 2>/dev/null)" || return 2
  fi
  [[ -n "$mode" && "$mode" != *[!0-7]* ]] || return 2
  (( (8#$mode / 64) % 2 == 1 ))
}

# ruby_on_path — the ruby that `#!/usr/bin/env ruby` starts with this PATH
# (#805); fails when there is none. PATH is walked as env does: type -P also
# expands a literal ~ in it, and names a file without the execute bit when
# there is nothing better.
ruby_on_path() {
  local rest="$PATH:" dir
  while [[ -n "$rest" ]]; do
    dir="${rest%%:*}" rest="${rest#*:}"
    if [[ -f "${dir:-.}/ruby" && -x "${dir:-.}/ruby" ]]; then
      printf '%s\n' "${dir:-.}/ruby"
      return 0
    fi
  done
  return 1
}

# git_hook_shim_managed SHIM STAGE — whether the file SHIM is still the
# managed git-hook-gates shim for STAGE (#615, #646). Every shim rendered from
# .chezmoitemplates/git-hook-shim is a `#!/bin/sh` line, comment lines and the
# one exec line built below; a hook installer that follows the global
# core.hooksPath into the shared directory (git lfs install --force, for one)
# replaces the file with its own hook, which lacks that line. The shape is
# checked, not the text, so the template is not copied here and chezmoi is not
# run: the first line is exactly `#!/bin/sh`, the exec line is there exactly
# once (fixed string, whole line), and every other line is blank or a
# comment. A shim that runs anything else, before the exec line or after it,
# is not taken as managed (#646: an `exit 0` above a kept exec line turned the
# gates off while the line alone still matched). Only spaces and tabs count
# as the blanks before a `#`: sh does not skip a vertical tab or a CR there,
# so `<VT># …; exit 0` is a command to sh and must not pass as a comment
# (Codex review on PR #651).
# Returns 0 when SHIM has that shape, 1 when SHIM was read and it does not,
# and 2 when SHIM could not be read: the caller must not call that
# overwritten. test-git-hook-gates.sh runs this on every rendered shim, so
# the template and this check cannot drift apart unnoticed.
git_hook_shim_managed() {
  local shim="$1" exec_line line trimmed n=0 execs=0 blank=$' \t'
  exec_line="exec \"\$HOME/.claude/agent-tools/scripts/personal-git-hook-dispatcher\" $2 \"\$@\""
  [[ -f "$shim" && -r "$shim" ]] || return 2
  # stderr goes to /dev/null before the file is opened, so a shim that
  # turned unreadable after the test above prints nothing and returns 2.
  {
    while IFS= read -r line || [[ -n "$line" ]]; do
      n=$((n + 1))
      if [[ "$n" -eq 1 ]]; then
        [[ "$line" == '#!/bin/sh' ]] || return 1
      elif [[ "$line" == "$exec_line" ]]; then
        execs=$((execs + 1))
      else
        trimmed="${line#"${line%%[!$blank]*}"}"
        [[ -z "$trimmed" || "$trimmed" == \#* ]] || return 1
      fi
    done
  } 2>/dev/null < "$shim" || return 2
  [[ "$execs" -eq 1 ]]
}

# Print names of remotes whose URL embeds password-like userinfo
# (scheme://user:password@host). Covers pushurl too — a credential can hide
# in remote.<name>.pushurl with a clean fetch url (#144). Each remote is
# printed once even when both url and pushurl are flagged. URL values are
# never printed.
# Returns 0 when the remote config was read (a repo without remotes included)
# and 1 when it could not be read (permission denied, not a repository, a
# dangling gitdir pointer, an unparsable config): the caller must not read
# that as clean (#359).
# --includes: `--local` names one file, and Git then leaves include.path off
# unless asked, so a URL kept only in a file the repo config includes was
# never read and the repo counted as clean (#401).
# REPO, an absolute path, is not left to git to find: it passes over a .git
# that is not a repository and answers for the repository around it (#787). Nor
# does git then refuse a repository another user owns; it runs nothing for this
# question.
git_remotes_with_credentials() (
  # The C locale: the URLs are another repo's data, and in a UTF-8 one a
  # pattern does not match a value with an invalid byte in it.
  LC_ALL=C
  nl=$'\n' userinfo='://[^/@]*:[^/@]+@' seen=$'\n'
  git_config_ask_alone --git-dir="$1/.git" config --local --includes --null --get-regexp '^remote\..*\.(url|pushurl)$'
  case "$git_config_rc" in
    0) ;;
    1) return 0 ;;  # no key matched: a repo without remotes
    *) return 1 ;;
  esac
  for record in "${git_config_records[@]}"; do
    [[ "$record" == *"$nl"* && "${record#*"$nl"}" =~ $userinfo ]] || continue
    name="${record%%"$nl"*}"
    name="${name#remote.}"
    name="${name%.*}"
    [[ "$seen" != *"$nl$name$nl"* ]] || continue
    seen+="$name$nl"
    printf '%s\n' "$name"
  done
)

command_status() {
  local command_name="$1"
  if command -v "$command_name" >/dev/null 2>&1; then
    ok "$command_name: $(command -v "$command_name")"
    return 0
  fi
  warn "$command_name: not found"
  return 1
}

# node_without_corepack — print the major version of the node on PATH and
# succeed when that node is one that ships without corepack (Node 25 dropped
# it from the bundle, #500), so a missing corepack is the normal state there.
# Fails when node is missing, not runnable or prints anything but one
# `vMAJOR[.rest]` version word:
# then nothing says corepack is meant to be absent, and the caller keeps its
# "not found" warn. The major is read in base 10 (a leading zero is not octal).
node_without_corepack() {
  local version major
  version="$(node --version 2>/dev/null </dev/null)" || return 1
  [[ "$version" =~ ^v([0-9]+)(\.[^[:space:]]*)?$ ]] || return 1
  major="${BASH_REMATCH[1]}"
  (( 10#$major >= 25 )) || return 1
  printf '%s\n' "$((10#$major))"
}

# Pure check that an npm `before` cutoff reflects the configured min-release-age
# (no npm/node dependency, so it is unit-testable). This is the older npm form
# of the wait: npm flattened `min-release-age=<days>` into `before = now - days`
# and deleted the original key, so the only way to confirm the configured age
# was honored is that the resulting cutoff is ~`days` ago. Current npm (11.19
# checked) keeps min-release-age as its own key and leaves `before` null, a
# form npm_wait_verdict tells apart (#443); there a set `before` can replace
# the wait, and this check still decides whether it is ~`days` ago. A mere
# non-empty `before` is insufficient: a shorter age, or a hand-set far-future
# `before`, would also be non-empty while not enforcing the intended cooldown.
# Returns 0 only when before_epoch is within +/-tolerance seconds of
# (now_epoch - days*86400); a non-numeric before_epoch (unset / unparseable)
# returns 1.
npm_before_within_age_window() {
  local before_epoch="$1" now_epoch="$2" days="$3" tolerance="$4"
  # Every argument must be a non-negative integer; a non-numeric value (unset
  # before, bad caller args) fails closed rather than being coerced to 0 in the
  # arithmetic below, which would silently move the window.
  local arg
  for arg in "$before_epoch" "$now_epoch" "$days" "$tolerance"; do
    [[ "$arg" =~ ^[0-9]+$ ]] || return 1
  done
  # Force base-10 so a value with leading zeros (e.g. "08") is not parsed as
  # octal, which would raise an arithmetic error instead of comparing cleanly.
  before_epoch=$(( 10#$before_epoch )); now_epoch=$(( 10#$now_epoch ))
  days=$(( 10#$days )); tolerance=$(( 10#$tolerance ))
  local expected=$(( now_epoch - days * 86400 ))
  (( before_epoch >= expected - tolerance && before_epoch <= expected + tolerance ))
}

# npm_wait_verdict AGE BEFORE SUPPORTED LISTED BEFORE_EPOCH NOW — whether npm
# waits 7 days before it installs a new version, from what npm, node and date
# answered (doctor asks them, and does not come here when one of them failed;
# #443, #767). AGE and BEFORE are as `npm config get` prints them. SUPPORTED is
# true for an npm known to enforce min-release-age (>= 11.10; an older one
# echoes the unknown key back). LISTED says whether a source sets `before`: yes,
# no, or unknown. Prints one word:
#   age             it does, by min-release-age=7 with `before` unset
#   before          it does, by a `before` about 7 days ago (older npm), beside
#                   an age that is null or 7: on current npm another age in a
#                   higher source replaces such a `before` (0 turns the wait off)
#   npm-too-old     the age is 7, on an npm not known to enforce it
#   before-null     the age is 7, but a source sets `before` to null
#   before-unknown  the age is 7, and whether one does could not be told
#   before-other    the age is 7, but `before` is set to another time
#   off             anything else
# When both keys are set, `before` wins within one source and the higher source
# wins across them, and npm does not show which source each came from: that is
# why the age counts only with `before` unset.
npm_wait_verdict() {
  local age="$1" before="$2" supported="$3" listed="$4" before_epoch="$5" now="$6"
  if [[ "$age" == 7 && "$before" == null ]]; then
    if [[ "$supported" != true ]]; then
      printf 'npm-too-old\n'
    elif [[ "$listed" == no ]]; then
      printf 'age\n'
    elif [[ "$listed" == yes ]]; then
      printf 'before-null\n'
    else
      printf 'before-unknown\n'
    fi
  elif [[ "$age" == 7 || "$age" == null ]] && npm_before_within_age_window "$before_epoch" "$now" 7 43200; then
    printf 'before\n'
  elif [[ "$age" == 7 && -n "$before" ]]; then
    printf 'before-other\n'
  else
    printf 'off\n'
  fi
}

# cli_checked_version_state CHECKED FOUND OUTPUT
# Pure judgment for doctor's "CLI checked versions" section (#566), kept apart
# from the collection (the data read, `command -v`, the bounded probe) so it is
# testable on fixed inputs (scripts/test-cli-checked-versions.sh; the #565
# direction). CHECKED is the recorded version, FOUND is 1 when the CLI is on
# PATH, OUTPUT is what `<cli> --version` printed on a clean exit (empty when it
# failed or timed out). The version is the first word of OUTPUT's first
# non-empty line that is a dotted number (`2.1.329 (Claude Code)`,
# `codex-cli 0.169.1`). Non-empty, not first: bounded_probe drops empty lines,
# so this is the line doctor hands over as well, and a direct call and a
# probed one agree (Codex review, PR #567).
# Prints one state, and never reads a missing answer as a match:
#   unrecorded        CHECKED is empty or not a dotted number
#   absent            the CLI is not on PATH
#   unreadable        no version in OUTPUT
#   matches VERSION   VERSION equals CHECKED exactly
#   differs VERSION   any other VERSION (a patch release can add options)
cli_checked_version_state() {
  local checked="$1" found="$2" output="$3" line word version=""
  local re='^[0-9]+(\.[0-9]+)+$'
  local -a words
  if [[ ! "$checked" =~ $re ]]; then
    printf 'unrecorded\n'
    return 0
  fi
  if [[ "$found" != 1 ]]; then
    printf 'absent\n'
    return 0
  fi
  while IFS= read -r line; do
    [[ -z "$line" ]] || break
  done <<< "$output"
  # read -a splits on IFS without pathname expansion, so a `*` in the
  # output stays a word instead of matching files.
  IFS=$' \t' read -r -a words <<< "$line" || true
  for word in ${words[@]+"${words[@]}"}; do
    if [[ "$word" =~ $re ]]; then
      version="$word"
      break
    fi
  done
  if [[ -z "$version" ]]; then
    printf 'unreadable\n'
  elif [[ "$version" == "$checked" ]]; then
    printf 'matches %s\n' "$version"
  else
    printf 'differs %s\n' "$version"
  fi
}

# Pure judgments for doctor's agent-tools section (#761), tested on fixed
# inputs in scripts/test-doctor-states.sh. The arguments are values read from
# agent-tools' status JSON (contract v3); a field that is missing reads as
# "null" and one that could not be read as "", and neither counts as 0.

# agent_tools_check_state CHECK RESULT CATALOG REVIEW GENERATED_STALE TARGET_STALE
# agent-tools' injection check answers human_review for as long as a medium
# finding exists, approved or not: matching findings against approvals is its
# register's work. So human_review needs nobody only when the register was
# read (CATALOG), has no entry waiting (REVIEW) and is not behind the sources
# (neither generated artifacts nor targets are stale). A source added after
# the last register is in none of these numbers; it is not deployed either.
# Prints one state:
#   pass       the check passed
#   reviewed   human_review, with no entry waiting in the register
#   attention  anything else
agent_tools_check_state() {
  if [[ "$2" == pass ]]; then
    printf 'pass\n'
  elif [[ "$1" == prompt_injection_static && "$2" == human_review \
    && "$3" == true && "$4" == 0 && "$5" == 0 && "$6" == 0 ]]; then
    printf 'reviewed\n'
  else
    printf 'attention\n'
  fi
}

# agent_tools_missing_state MISSING REVIEW UNSUPPORTED
# The contract's `missing` also holds entries that no sync deploys (waiting
# for review, or unsupported on that tool), and a row does not say which. So
# the missing targets are called pending only when the register counts none
# of those: each then needs a build, a register, a connect or a sync.
# Prints one state:
#   none         no target is missing
#   pending      no missing target is held back; agent-tools' setup deploys it
#   mixed        some may be entries that are not deployed on purpose
#   uncounted    targets are missing, and REVIEW or UNSUPPORTED is no number
#   unreadable   MISSING is not a number
agent_tools_missing_state() {
  if [[ ! "$1" =~ ^[0-9]+$ ]]; then
    printf 'unreadable\n'
  elif [[ "$1" == 0 ]]; then
    printf 'none\n'
  elif [[ ! "$2" =~ ^[0-9]+$ || ! "$3" =~ ^[0-9]+$ ]]; then
    printf 'uncounted\n'
  elif [[ "$2" == 0 && "$3" == 0 ]]; then
    printf 'pending\n'
  else
    printf 'mixed\n'
  fi
}
