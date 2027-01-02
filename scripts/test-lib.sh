#!/usr/bin/env bash
# Shared helpers for the scripts/test-*.sh suite. Source this AFTER
# lib-policy.sh (it uses the ok/fail reporters). Source-only, not executable.
# The shebang is not for running it: the agent-tools quality-loop hook picks
# `/bin/bash -O extglob -n` over `/bin/sh -n` by the shebang alone
# (agent-tools#821), and sh cannot parse the process substitution below
# (#663).
#
# Why these exist (#149): capability flips previously used raw
# `awk '$0 == "      cap: false" ...'` full-line matching copied into each
# test. Unlike insert_once/replace_once, those copies had no
# `END { if (!done) exit 1 }` guard, so any change to the profiles.yaml line
# shape (indent, key rename) silently turned the flip into a no-op — and the
# following assertion kept passing against the UNFLIPPED fixture (vacuous
# pass). Notably the "must not be forbidden" polarity regressions for
# enforceAiSandbox / gateGitHubMcp were in that fail-open shape. These
# helpers edit the YAML structurally via yq and fail closed when the target
# does not exist.

# A suite passes only by way of its last line, suite_end (#694, #791). bash
# 3.2 exits 0 when set -u stops a script that has an EXIT trap (the trap sees
# $? = 0), so a suite stopped halfway, say by an empty array it expands,
# would pass: the rest of its cases skipped and the failures before it lost.
# Sourcing this file arms the check, so nothing a suite does comes before it;
# a harness that sources it in a `bash -c` is no suite and is left alone.
#   on_suite_exit COMMAND  COMMAND is the suite's cleanup, in place of `trap
#                          COMMAND EXIT`. One that fails under set -e still
#                          fails the suite, as in a plain trap; it must not
#                          call exit.
#   suite_end [STATUS]     the suite's last line, in place of `exit STATUS`.
#                          Anywhere else it fails the suite.
#   suite_skip MESSAGE     the one other way to exit 0: nothing here can run.
#   trap ...               the builtin, but an EXIT trap of the suite itself
#                          fails it there: it would take the check away. A
#                          subshell may have its own.
# test-shell-syntax.sh checks that every suite sources this file first and
# ends with suite_end.
on_suite_exit() {
  suite_cleanup="$1"
}
suite_run_cleanup() { # of its own, so that a return in COMMAND ends only this
  eval "$suite_cleanup"
}
suite_exit_check() {
  suite_run_cleanup
  if [[ -z "$suite_reached_end" && "$1" -eq 0 ]]; then
    fail "the suite stopped before its last line; the cases after that did not run"
    exit 1
  fi
}
suite_end() {
  if [[ "${BASH_LINENO[0]}" -ne "$suite_last_line" ]]; then
    fail "suite_end is called at line ${BASH_LINENO[0]}, before the suite's last line ($suite_last_line)"
    exit 1
  fi
  suite_reached_end=1
  exit "${1-0}"
}
suite_skip() {
  warn "$1"
  suite_reached_end=1
  exit 0
}
suite_reached_end="" suite_cleanup=:
if [[ "${BASH_SOURCE[1]:-}" == "$0" ]]; then
  suite_last_line="$(awk 'END { print NR }' "$0")"
  trap 'suite_exit_check "$?"' EXIT
  suite_exit_trap="$(trap -p EXIT)"
  # Which words name EXIT (0, 00, exit, ...) is left to bash: what counts is
  # the trap after the call, which has to be the same to the letter.
  trap() {
    local rc=0
    # shellcheck disable=SC2064 # the caller's words, as they came
    builtin trap "$@" || rc=$?
    if [[ "$BASH_SUBSHELL" -eq 0 && "$(builtin trap -p EXIT)" != "$suite_exit_trap" ]]; then
      builtin trap 'suite_exit_check "$?"' EXIT
      fail "line ${BASH_LINENO[0]} sets the suite's EXIT trap; name the cleanup with on_suite_exit"
      exit 1
    fi
    return "$rc"
  }
fi

# set_capability_all ROOT CAP VALUE
# Set CAP to VALUE for every profile in ROOT/.chezmoidata/profiles.yaml.
# All-profiles on purpose: the flip sites want fixtures independent of any
# profile's real default (and of which profile is listed first). VALUE is
# parsed as YAML, so true/false stay booleans and enum values stay strings.
# Fails when any profile does not declare CAP (a typo'd capability would
# otherwise no-op silently — the exact failure mode this replaces).
set_capability_all() {
  local root="$1" cap="$2" value="$3"
  local file="$root/.chezmoidata/profiles.yaml"
  if [[ ! -f "$file" ]]; then
    fail "set_capability_all: missing $file"
    return 1
  fi
  # Two separate probes on purpose: combining them with yq's `and` mis-parses
  # (pipe binds loosest, the has-check leaks out of the conjunction). The
  # count probe guards the vacuous-true case — `[] | all` is true, so an
  # empty/missing profiles map would otherwise pass the has-check and the
  # assignment below would silently no-op, the same failure mode this helper
  # exists to prevent (Codex review, #149).
  local count declared
  count="$(yq '.profiles // {} | length' "$file")"
  declared="$(C="$cap" yq '[.profiles[].capabilities | has(strenv(C))] | all' "$file")"
  if [[ -z "$count" || "$count" == "0" || "$declared" != "true" ]]; then
    fail "set_capability_all: capability '$cap' is not declared by every profile in $file"
    return 1
  fi
  C="$cap" V="$value" yq -i '.profiles[].capabilities[strenv(C)] = env(V)' "$file"
}

# remove_module_all ROOT MODULE
# Remove MODULE from every profile's modules list in
# ROOT/.chezmoidata/profiles.yaml. Fails when no profile lists MODULE (a
# typo would otherwise no-op silently).
remove_module_all() {
  local root="$1" module="$2"
  local file="$root/.chezmoidata/profiles.yaml"
  if [[ ! -f "$file" ]]; then
    fail "remove_module_all: missing $file"
    return 1
  fi
  local count
  count="$(M="$module" yq '[.profiles[].modules[] | select(. == strenv(M))] | length' "$file")"
  if [[ -z "$count" || "$count" == "0" ]]; then
    fail "remove_module_all: module '$module' is not listed by any profile in $file"
    return 1
  fi
  M="$module" yq -i 'del(.profiles[].modules[] | select(. == strenv(M)))' "$file"
}

# render_profile_into SOURCE_DIR ROOT PROFILE
# render_personal_into SOURCE_DIR ROOT (the same with PROFILE personal)
# Apply PROFILE from SOURCE_DIR into ROOT/home (writes ROOT/chezmoi.toml;
# requires chezmoi — render tests check for it upfront).
# ROOT is created by the CALLER and registered in tmp_roots there: a helper
# that mktemps and returns via command substitution would append to
# tmp_roots only inside the substitution subshell, so the cleanup trap
# would never see it and the render roots would leak (Codex review, #150).
# ROOT/home may be pre-seeded by the caller (mkdir -p, never recreated), so
# a test can check that apply leaves the files next to a target alone.
# chezmoi's home directory (.chezmoi.homeDir) follows HOME: a caller that
# needs another one writes `HOME=... render_profile_into ...`.
render_profile_into() {
  local source_dir="$1" root="$2" profile="$3"
  mkdir -p "$root/home"
  printf '[data]\nprofile = "%s"\n' "$profile" > "$root/chezmoi.toml"
  chezmoi --config "$root/chezmoi.toml" \
    --source "$source_dir" --destination "$root/home" apply >/dev/null 2>&1
}
render_personal_into() { render_profile_into "$1" "$2" personal; }

# RENDER_TEST_HOME — the fixed home of the renders whose expected strings
# hold the home path: test-render.sh's plain-home command strings, and the
# byte-exact renders of test-claude-settings.sh (8i) and
# test-codex-settings.sh (2f), whose expected files
# scripts/testdata/claude-settings.personal.json and
# scripts/testdata/codex-hooks.personal.json were rendered for it. One value
# for the three suites, so they cannot drift apart (#616). Fixed, so the
# expectations do not depend on the host's $HOME, and plain characters only,
# so the command strings hold it unquoted. chezmoi renders for it without
# creating it (the destination is the fixture). Changing it means rendering
# both expected files again.
# shellcheck disable=SC2034 # read by the sourcing suites
RENDER_TEST_HOME="/dotfiles-render-test-home"

# make_flipped_source DEST_PARENT
# Copy the source tree into DEST_PARENT/src so a test can flip capabilities
# without touching the real data files. DEST_PARENT is created and
# registered for cleanup by the caller. Call as a plain statement, never
# inside $(...) (the subshell would hide caller-side cleanup registration —
# same trap as render_personal_into).
# Only what git would commit is copied: the tracked files and the untracked
# ones no ignore rule covers (.gitignore, .git/info/exclude, the global
# excludes), so a new file not yet committed is still tested, while the
# ignored local material of the working tree (the agent note, packets,
# session progress, local settings) is not copied into temp space (#647).
# Nor is .git: a main worktree's .git (tens of MB) made each copy take about
# 1 s, and the render suites call this dozens of times per run. A tracked
# file deleted in the working tree is skipped. A submodule is listed as its
# directory, so tar runs with --no-recursion: the directory is made empty and
# nothing inside it (its .git, its ignored files) is copied. The listing drops
# the repository-selecting variables a hook may export (the #389 trap) but
# keeps HOME, so the global excludes still apply. One tar pipe, not a cp per
# file; PIPESTATUS is read inside a group whose failure is caught, and so is
# mkdir, so a failure returns 1 whether or not the caller set errexit and
# pipefail (an existing src is a failure too: the copy must not mix with it).
# The reading side ends with cat: bsdtar stops at the archive's end mark and
# does not read the padding after it, so a writer that still has some to
# write would fail (EPIPE) though every file was copied (#742).
make_flipped_source() {
  local dest_parent="$1" entry statuses=""
  if ! mkdir "$dest_parent/src"; then
    fail "make_flipped_source: could not create $dest_parent/src"
    return 1
  fi
  {
    (
      cd "$DOTFILES_ROOT" &&
        env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
          -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE \
          -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS \
          git ls-files -z --cached --others --exclude-standard
    ) | while IFS= read -r -d '' entry; do
      if [[ -e "$DOTFILES_ROOT/$entry" || -L "$DOTFILES_ROOT/$entry" ]]; then
        printf '%s\0' "$entry"
      fi
    done | (cd "$DOTFILES_ROOT" && tar -cf - --no-recursion --null -T -) | (cd "$dest_parent/src" && tar -xf - && cat > /dev/null)
    statuses="${PIPESTATUS[*]}"
  } || true
  if [[ "$statuses" != "0 0 0 0" ]]; then
    fail "make_flipped_source: could not copy the files git lists in $DOTFILES_ROOT (pipe status: $statuses)"
    return 1
  fi
}

# flip_personal_capability SRC CAP VALUE
# Set CAP to VALUE for the personal profile only, in
# SRC/.chezmoidata/profiles.yaml (SRC is a make_flipped_source copy).
# Boolean capabilities only: env(V) parses true/false into booleans; an
# enum-valued capability would need strenv. Personal-only on purpose —
# set_capability_all (above) is the all-profile variant with a different
# contract. Fails when the personal profile does not declare CAP (#332): a
# typo'd capability would otherwise add a new key and the following
# assertion would pass against an effectively unflipped render — the same
# fail-closed rule as set_capability_all (test-policy.sh pins both). The
# `// {}` keeps has() from erroring when the profile or its capabilities
# map is missing, so those cases fail here instead of in yq.
# flip_profile_capability SRC PROFILE CAP VALUE is the same for any one named
# profile (#512 flips work); flip_personal_capability is it with personal.
flip_profile_capability() {
  local src="$1" profile="$2" cap="$3" value="$4"
  local file="$src/.chezmoidata/profiles.yaml"
  if [[ ! -f "$file" ]]; then
    fail "flip_profile_capability: missing $file"
    return 1
  fi
  local declared
  declared="$(P="$profile" C="$cap" yq '.profiles[strenv(P)].capabilities // {} | has(strenv(C))' "$file")"
  if [[ "$declared" != "true" ]]; then
    fail "flip_profile_capability: capability '$cap' is not declared by the $profile profile in $file"
    return 1
  fi
  P="$profile" C="$cap" V="$value" yq -i \
    '.profiles[strenv(P)].capabilities[strenv(C)] = env(V)' \
    "$file"
}
flip_personal_capability() { flip_profile_capability "$1" personal "$2" "$3"; }

# copy_repo_fixture DEST
# Minimal repo-copy fixture: scripts/ plus the .chezmoidata data files —
# just enough for doctor / preflight / validate-policy to run against
# DEST. mktemp, cleanup registration, and any per-case fixture mutation
# (capability flips, extra files) stay with the caller. No output.
copy_repo_fixture() {
  local dest="$1"
  mkdir -p "$dest/.chezmoidata"
  cp -R "$DOTFILES_ROOT/scripts" "$dest/scripts"
  cp "$DOTFILES_ROOT/.chezmoidata/"*.yaml "$dest/.chezmoidata/"
}

# shell_single_quote VALUE — VALUE in single quotes, each ' written as '\''.
# shell_word VALUE — VALUE as .chezmoitemplates/shell-word renders a path into
# a command string: unchanged when it holds only plain characters, else
# single-quoted (#329). For expected command strings built from the host's
# $HOME, so a home with a space or a quote does not break the comparison.
# sed, not ${VALUE//...}: bash 3.2 keeps quotes and backslashes of the
# replacement string literally.
shell_single_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}
shell_word() {
  local re='^[A-Za-z0-9_@%+=:,./-]+$'
  if [[ "$1" =~ $re ]]; then
    printf '%s' "$1"
  else
    shell_single_quote "$1"
  fi
}

# strict_json_object FILE — whether FILE is exactly one JSON value and that
# value is an object, read by jq (strict JSON apart from NaN). yq -p json is
# lenient: it takes a leading or trailing comma in an object, a missing comma
# between members, a raw line break in a string, several documents and an
# empty file. The managed JSON templates join their members by hand, so the
# validity checks use this; yq stays the reader for the content (#478).
strict_json_object() {
  jq -e -s 'length == 1 and (.[0] | type) == "object"' "$1" >/dev/null 2>&1
}

# ci_gate PROBE... — whether a case that needs a tool runs here: "run" when
# PROBE (one command with its arguments) succeeds; otherwise "fail" on CI
# (CI=true, set by GitHub Actions) and "skip" elsewhere. A skip on CI means
# the case did not run, not that it passed, so a dropped install step or a
# broken PATH must fail there (#330, #484). PROBE's output is discarded and
# its stdin is /dev/null. Give one tool per gate (`command -v a b` succeeds
# when either is found). Call as `gate="$(ci_gate command -v python3)"`; the
# caller turns "fail" into the case's failure and reports "skip" (a warning,
# or an item where the suite already used one).
# test-policy.sh checks the gate itself.
ci_gate() {
  if "$@" >/dev/null 2>&1 </dev/null; then
    printf 'run\n'
  elif [[ "${CI:-}" == "true" ]]; then
    printf 'fail\n'
  else
    printf 'skip\n'
  fi
}

# yq_batch_ready — whether the yq on PATH is 4.54.1 or later, which the
# batched policy reads of lib-policy.sh need (if / elif / else / end, #695).
# An older v4 reads every entry per entry with the same results, so the
# cases that check the memo or bound the yq count do not hold there: they
# gate on `gate="$(ci_gate yq_batch_ready)"` (CI pins 4.54.1) and name the
# version (yq_version_text) in the skip or fail line. test-policy.sh checks
# the comparison.
yq_batch_ready() {
  local version major minor patch
  version="$(yq --version 2>/dev/null)" || return 1
  version="${version##*version }"
  version="${version#v}"
  [[ "$version" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]] || return 1
  major=$((10#${BASH_REMATCH[1]}))
  minor=$((10#${BASH_REMATCH[2]}))
  patch=$((10#${BASH_REMATCH[3]}))
  ((major > 4 || (major == 4 && (minor > 54 || (minor == 54 && patch >= 1)))))
}
yq_version_text() {
  local version
  version="$(yq --version 2>/dev/null)" || version=""
  version="${version##*version }"
  display_safe "${version:-unknown}"
}

# write_count_yq DIR — DIR/yq runs the yq PATH finds now (call it before DIR
# is on PATH), after adding a byte to the file $YQ_CALLS when that is set;
# with YQ_BATCH_OFF=1 it fails every batched policy read (an argument
# holding POLICY_BATCH, lib-policy.sh), so each entry is read per entry, as
# before #695. Put DIR first on PATH for the runs that count or compare.
write_count_yq() {
  local real
  real="$(command -v yq)" || return 1
  mkdir -p "$1"
  printf '#!/bin/sh\n[ -z "${YQ_CALLS-}" ] || printf x >> "$YQ_CALLS"\nif [ "${YQ_BATCH_OFF-}" = 1 ]; then\n  for a in "$@"; do\n    case "$a" in *POLICY_BATCH*) exit 1 ;; esac\n  done\nfi\nexec %s "$@"\n' \
    "$(shell_single_quote "$real")" > "$1/yq"
  chmod +x "$1/yq"
}

# pass MESSAGE... / miss MESSAGE... — a case's "[ok] test passed: ..." /
# "[fail] test failed: ..." line, for the suites that report every case and
# exit with the status they collected (test-gclone, test-install-packages,
# test-preflight, test-private-backup, test-secrets-gate, #485). miss also
# sets the sourcing suite's status to 1. The fail-fast suites (test-policy
# and the like) stop at the first failure instead and do not use these.
# test-policy.sh checks both.
pass() { ok "test passed: $*"; }
miss() {
  fail "test failed: $*"
  # shellcheck disable=SC2034 # status belongs to the sourcing suite
  status=1
}

# write_fake_chezmoi DIR PAYLOAD RC — DIR/chezmoi as a stand-in that prints
# PAYLOAD (a `chezmoi data` answer) and a newline and exits RC, whatever it
# is asked. PAYLOAD is written single-quoted, so a quote in it stays data;
# RC must be digits. The suites that answer per subcommand (doctor's
# chezmoi) keep their own stubs.
write_fake_chezmoi() {
  local fc_dir="$1" fc_payload="$2" fc_rc="$3"
  if [[ ! "$fc_rc" =~ ^[0-9]+$ ]]; then
    fail "write_fake_chezmoi: the exit code must be digits: $fc_rc"
    return 1
  fi
  printf '#!/bin/sh\nprintf %s %s\nexit %s\n' "'%s\n'" "$(shell_single_quote "$fc_payload")" "$fc_rc" > "$fc_dir/chezmoi"
  chmod +x "$fc_dir/chezmoi"
}

# write_call_recorders DIR LOG RC NAME... — for each NAME, DIR/NAME as a spy
# that appends "NAME ARGS" to LOG and exits RC, so a case can tell whether
# (and how) the tool was reached. LOG is not created here: a case that
# checks "never called" looks for its absence. RC must be digits.
write_call_recorders() {
  local cr_dir="$1" cr_log="$2" cr_rc="$3" cr_name
  shift 3
  if [[ ! "$cr_rc" =~ ^[0-9]+$ ]]; then
    fail "write_call_recorders: the exit code must be digits: $cr_rc"
    return 1
  fi
  for cr_name in "$@"; do
    printf '#!/bin/sh\nprintf %s %s "$*" >> %s\nexit %s\n' "'%s %s\n'" "$(shell_single_quote "$cr_name")" "$(shell_single_quote "$cr_log")" "$cr_rc" > "$cr_dir/$cr_name"
    chmod +x "$cr_dir/$cr_name"
  done
}

# set_environment_kind ROOT PROFILE KIND
# Retag PROFILE in ROOT/.chezmoidata/profiles.yaml to environmentKind KIND,
# for the rows of the forbidden table that have no profile of their own
# (client / sandbox / agent) and for an unknown kind (#357). Fails, leaving
# the file as it was, when PROFILE is not defined or carries no
# environmentKind: a typo would otherwise add a new profile, and the
# assertion would run against the untouched one (the same fail-closed rule
# as set_capability_all; test-secrets-gate.sh pins it). KIND is written as a
# string.
set_environment_kind() {
  local root="$1" profile="$2" kind="$3"
  local file="$root/.chezmoidata/profiles.yaml"
  if [[ ! -f "$file" ]]; then
    fail "set_environment_kind: missing $file"
    return 1
  fi
  if [[ "$(P="$profile" yq '.profiles // {} | has(strenv(P))' "$file")" != "true" ]] ||
    [[ "$(P="$profile" yq '.profiles[strenv(P)] | has("environmentKind")' "$file")" != "true" ]]; then
    fail "set_environment_kind: profile '$profile' with an environmentKind is not defined in $file"
    return 1
  fi
  P="$profile" K="$kind" yq -i '.profiles[strenv(P)].environmentKind = strenv(K)' "$file"
}

# expect_report OUTPUT EXPECT... [! ABSENT_SUBSTRING...]
# Whether OUTPUT (a report already in hand) has every EXPECT, as an exact
# line or, with a leading "~", as a substring, and, after a "!", no
# ABSENT_SUBSTRING anywhere (a further "!" only separates). Silent when all
# hold; otherwise OUTPUT and then one "expected line: ..." / "expected text:
# ..." / "unexpected: ..." per miss go to stderr, and it returns 1. The
# caller runs the command and reports the case's ok / fail (test-doctor.sh's
# doctor_expect, hg_expect, cx_expect and op_expect, #483).
expect_report() {
  local out="$1" mode=want arg missing=""
  shift
  for arg in "$@"; do
    case "$mode:$arg" in
      want:! | absent:!) mode=absent ;;
      want:'~'*) grep -Fq -- "${arg#?}" <<< "$out" || missing="${missing}expected text: ${arg#?}"$'\n' ;;
      want:*) grep -Fxq -- "$arg" <<< "$out" || missing="${missing}expected line: $arg"$'\n' ;;
      absent:*) if grep -Fq -- "$arg" <<< "$out"; then missing="${missing}unexpected: $arg"$'\n'; fi ;;
    esac
  done
  [[ -n "$missing" ]] || return 0
  printf '%s\n%s' "$out" "$missing" >&2
  return 1
}

# unlisted_count_ok OUTPUT LISTED — whether the last line of doctor's full
# report OUTPUT counts the [warn] lines no next action answers (#763): all of
# them less the actions and the LISTED ones whose steps another action has
# (warn_listed). With none left there is no such line. Says why not on
# stderr.
unlisted_count_ok() {
  local out="$1" warns actions want last
  warns="$(sed '/^\[info\] == next actions (/,$d' <<< "$out" | grep -c '^\[warn\] ' || true)"
  actions="$(sed -n 's/^\[info\] == next actions (\([0-9][0-9]*\)) ==$/\1/p' <<< "$out")"
  want=$((warns - ${actions:-0} - $2))
  last="$(grep -F '[warn] warnings with no step in this list: ' <<< "$out" || true)"
  if [[ -n "$actions" && "$want" -eq 0 && -z "$last" ]] \
    || [[ -n "$actions" && "$want" -gt 0 && "${out##*$'\n'}" == "$last" \
      && "$last" == "[warn] warnings with no step in this list: $want (their [warn] lines are in the report without --actions-only)" ]]; then
    return 0
  fi
  printf 'warnings without a step: want %s (%s warnings, %s actions, %s listed elsewhere), last line: %s\n' \
    "$want" "$warns" "${actions:-no}" "$2" "${last:-none}" >&2
  return 1
}

# kill_tree (KILL a PID and its descendants, stopping each before listing
# its children) lives in lib-policy.sh, shared with doctor's probe cleanup
# (#423).

# stop_child_trees — KILL every process this shell started and has not
# reaped, with its descendants, then reap them. For a suite's cleanup (#413):
# a background case (a `set -m` job sits in its own process group, and a
# background job of a non-interactive shell ignores INT) does not get the
# signal that interrupts the suite, and would go on using the fixture the
# cleanup removes. All children, not a PID a case registered: a case that
# forgot to register was the gap.
stop_child_trees() {
  local child children
  children="$(pgrep -P "$$" 2>/dev/null || true)"
  for child in $children; do
    kill_tree "$child"
  done
  for child in $children; do
    wait "$child" 2>/dev/null || true
  done
}

# Suite interrupt check (#413). check_suite_interrupt SUITE DIR [NAME=VALUE...]
# re-runs SUITE (with the extra env) and SUITE_INTERRUPT_CUE naming a cue
# file. The suite calls suite_interrupt_inner right after it sets its traps
# when SUITE_INTERRUPT_CUE is set: that starts two trees the way the
# background cases start theirs, lists each process as "pid PID ROLE" in the
# cue, and waits.
# - A `set -m` job: `sh` (job) with a `sleep` (job-sleep) under it.
# - A plain background job: a wrapper with two `sleep`s (a, b) that starts a
#   third (c) when a ends and lists it. A pgrep shim first on the run's PATH
#   makes that race certain instead of timing-dependent: it lists the
#   wrapper's children a first, and before it answers for b's children it
#   waits (up to 5 s) until the wrapper is stopped or c is listed, and notes
#   in the cue which of the two it saw ("sync ok") or that it gave up ("sync
#   timeout"). A cleanup that lets the wrapper run while the tree is walked
#   therefore always leaves c behind; one that stops it first never sees c;
#   a run that never reached the point, or gave up there, fails the check.
# Every `sleep` runs for a duration unique to the check (matched whole, the
# dot literal), so one that was started but never listed is found too
# (pgrep -f). Before the trees, the inner run's fixture gets a directory
# without any permission that holds a file, as a case that takes a
# permission away (a mode-000 file or directory, a directory without search
# permission; both suites have such cases) leaves it when the run is
# interrupted inside that window (#440): rm -rf alone cannot remove it, so
# the fixture goes only when the cleanup opens the modes first. It is listed
# ("locked PATH") only where the mode binds (the file cannot be seen through
# it); as root it does not, and that part is skipped. check_suite_interrupt then sends the run TERM and succeeds
# when five different listed processes were alive before it, the run ended
# by TERM, the sync point was passed, the locked directory was listed (unless
# root), no process of the check is left and the fixture dir is gone;
# otherwise it prints what it saw and fails. Everything it makes, the inner
# run's fixture included (its TMPDIR), is under DIR, the calling suite's
# fixture, so an interrupt of the calling suite removes it too.
suite_interrupt_inner() {
  local cue="$1" t
  printf 'fixture %s\n' "$2" >> "$cue"
  mkdir "$2/suite-interrupt-locked"
  printf 'locked\n' > "$2/suite-interrupt-locked/file"
  chmod 000 "$2/suite-interrupt-locked"
  [[ -e "$2/suite-interrupt-locked/file" ]] || printf 'locked %s\n' "$2/suite-interrupt-locked" >> "$cue"
  set -m
  sh -c 'sleep "$2" & printf "pid %s job-sleep\n" "$!" >> "$1"; wait' suite-interrupt "$cue" "$SUITE_INTERRUPT_SLEEP" &
  printf 'pid %s job\n' "$!" >> "$cue"
  set +m
  sh -c '
    sleep "$2" & a=$!
    sleep "$2" & b=$!
    printf "pid %s a\npid %s b\n" "$a" "$b" >> "$1"
    wait "$a"
    sleep "$2" &
    printf "pid %s c\n" "$!" >> "$1"
    wait' suite-interrupt "$cue" "$SUITE_INTERRUPT_SLEEP" &
  printf 'pid %s wrapper\n' "$!" >> "$cue"
  for ((t = 0; t < 600; t++)); do
    if [[ "$(grep -c '^pid ' "$cue")" -ge 5 ]]; then
      printf 'ready\n' >> "$cue"
      break
    fi
    sleep 0.05
  done
  wait
  exit 1
}

check_suite_interrupt() {
  local suite="$1" dir pid t rc=0 kind value role fixture="" listed="" distinct=0 dead_before="" left="" ready=0 locked=""
  local sleep_digits="$RANDOM$RANDOM$RANDOM$RANDOM" sleep_for sleep_match strays line sync=""
  sleep_for="3000.$sleep_digits"
  sleep_match="^sleep 3000[.]$sleep_digits\$"
  dir="$(mktemp -d "$2/suite-interrupt.XXXXXX")"
  shift 2
  mkdir "$dir/tmp" "$dir/shim"
  cat > "$dir/shim/pgrep" <<'SH'
#!/bin/sh
# pgrep shim of the suite interrupt check (test-lib.sh): see there.
role() { sed -n "s/^pid \([0-9]*\) $1\$/\1/p" "$SUITE_INTERRUPT_CUE"; }
if [ "$1" = -P ] && [ "$#" -eq 2 ]; then
  w="$(role wrapper)" a="$(role a)" b="$(role b)"
  if [ -n "$w" ] && [ "$2" = "$w" ]; then
    kids="$("$SUITE_INTERRUPT_PGREP" -P "$2")"
    for k in $kids; do [ "$k" = "$a" ] && printf '%s\n' "$k"; done
    for k in $kids; do [ "$k" != "$a" ] && printf '%s\n' "$k"; done
    exit 0
  fi
  if [ -n "$b" ] && [ "$2" = "$b" ]; then
    i=0
    sync=timeout
    while [ "$i" -lt 100 ]; do
      st="$(LC_ALL=C ps -o stat= -p "$w" 2>/dev/null | tr -d ' ')"
      case "$st" in
        T* | Z*) sync=ok; break ;;
      esac
      if [ -z "$st" ] && ! kill -0 "$w" 2>/dev/null; then sync=ok; break; fi
      if [ -n "$(role c)" ]; then sync=ok; break; fi
      sleep 0.05
      i=$((i + 1))
    done
    printf 'sync %s\n' "$sync" >> "$SUITE_INTERRUPT_CUE"
  fi
fi
exec "$SUITE_INTERRUPT_PGREP" "$@"
SH
  chmod +x "$dir/shim/pgrep"
  env "$@" TMPDIR="$dir/tmp" SUITE_INTERRUPT_CUE="$dir/cue" SUITE_INTERRUPT_SLEEP="$sleep_for" \
    SUITE_INTERRUPT_PGREP="$(command -v pgrep)" PATH="$dir/shim:$PATH" \
    "$BASH" "$suite" > "$dir/log" 2>&1 < /dev/null &
  pid=$!
  for ((t = 0; t < 600; t++)); do
    grep -qx ready "$dir/cue" 2>/dev/null && { ready=1; break; }
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if [[ "$ready" -eq 1 ]]; then
    distinct="$(sed -n 's/^pid \([0-9]*\) .*/\1/p' "$dir/cue" | sort -u | grep -c .)"
    for value in $(sed -n 's/^pid \([0-9]*\) .*/\1/p' "$dir/cue"); do
      kill -0 "$value" 2>/dev/null || dead_before+=" $value"
    done
  fi
  # bash 3.2 reports a job that a signal ended ("Terminated: 15") on stderr
  # when it reaps it; that is the expected end here, so it is not shown.
  {
    kill -TERM "$pid" || true
    for ((t = 0; t < 300; t++)); do
      kill -0 "$pid" || break
      sleep 0.1
    done
    kill -0 "$pid" && kill_tree "$pid"
    wait "$pid" || rc=$?
  } 2>/dev/null
  while IFS= read -r line; do
    case "$line" in
      'pid '*)
        read -r kind value role <<< "$line"
        listed+=" $value:$role"
        ;;
      'fixture '*) fixture="${line#fixture }" ;;
      'locked '*) locked="${line#locked }" ;;
      'sync '*) sync+="${line#sync } " ;;
    esac
  done < <(cat "$dir/cue" 2>/dev/null || true)
  # A KILLed process is a zombie until its parent (or init, once the parent
  # is gone) reaps it, and kill -0 still finds a zombie: give that a moment.
  for ((t = 0; t < 50; t++)); do
    left=""
    for value in $listed; do
      kill -0 "${value%%:*}" 2>/dev/null && left+=" $value"
    done
    strays="$(pgrep -f "$sleep_match" 2>/dev/null | tr '\n' ' ' || true)"
    [[ -n "$left" || -n "${strays// /}" ]] || break
    sleep 0.1
  done
  for value in $left; do
    kill_tree "${value%%:*}"
  done
  pkill -KILL -f "$sleep_match" 2>/dev/null || true
  if [[ "$ready" -eq 1 && "$distinct" -eq 5 && -z "$dead_before" && "$rc" -eq 143 && "$sync" == "ok " && -z "$left" \
    && -z "${strays// /}" && -n "$fixture" && ! -e "$fixture" ]] && [[ -n "$locked" || "$(id -u)" == 0 ]]; then
    rm -rf "$dir"
    return 0
  fi
  printf 'ready=%s distinct=%s dead before TERM:%s rc=%s sync=%s listed:%s left:%s strays: %s fixture=%s (exists: %s) locked=%s\n' \
    "$ready" "$distinct" "${dead_before:- none}" "$rc" "${sync:-<none>}" "$listed" "${left:- none}" "${strays:-none}" "${fixture:-<none>}" \
    "$([[ -n "$fixture" && -e "$fixture" ]] && echo yes || echo no)" "${locked:-<none>}" >&2
  cat "$dir/log" >&2 2>/dev/null || true
  chmod -R u+rwX "$dir" 2>/dev/null || true
  rm -rf "$dir"
  return 1
}

# ends_within SECONDS COMMAND... — run COMMAND, with its output and its exit
# status. One that has not ended by then is stopped with all it started, and
# the status is 124: where a regression is a hang, the case fails and the suite
# goes on (#787).
ends_within() {
  local limit="$1" pid
  shift
  "$@" &
  pid=$!
  limit=$((SECONDS + limit))
  while kill -0 "$pid" 2>/dev/null; do
    if ((SECONDS >= limit)); then
      kill_tree "$pid"
      wait "$pid" 2>/dev/null || true
      echo "ends_within: did not end, and was stopped"
      return 124
    fi
    sleep 0.1
  done
  wait "$pid"
}

# fixture_git_env HOME GLOBAL_CONFIG [NAME=VALUE...] -- CMD...
# Run CMD with nothing of the caller's environment but PATH (#389): a hook
# that runs a suite exports GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE /
# GIT_CONFIG_COUNT, which would point a fixture's git calls at the parent
# repo. HOME is the fixture home and XDG_CONFIG_HOME its .config, LC_ALL
# is C, the system config is off and GLOBAL_CONFIG is the global config; the
# NAME=VALUE pairs before `--` are added after those. A word before `--` that is not a
# pair, or no CMD, fails (status 2), so a missing `--` cannot turn the
# command into a pair. The `${git_env_extra[@]+...}` form keeps an empty list
# from tripping set -u in bash 3.2. The list has a name of its own: shellcheck
# reads a sourced file's locals as globals of every suite that sources it, and
# a suite's own string `extra` then reads as an array (SC2178 / SC2128).
fixture_git_env() {
  local home="$1" global="$2"
  shift 2
  local git_env_extra=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do
    case "$1" in
      [A-Za-z_]*=*) git_env_extra+=("$1") ;;
      *)
        fail "fixture_git_env: not a NAME=VALUE pair: $1"
        return 2
        ;;
    esac
    shift
  done
  if [[ $# -lt 2 ]]; then
    fail "fixture_git_env: missing -- CMD"
    return 2
  fi
  shift
  env -i PATH="$PATH" \
    HOME="$home" \
    XDG_CONFIG_HOME="$home/.config" \
    LC_ALL=C \
    GIT_CONFIG_NOSYSTEM=1 \
    GIT_CONFIG_GLOBAL="$global" \
    ${git_env_extra[@]+"${git_env_extra[@]}"} \
    "$@"
}

# check_git_env_isolation RUN_GIT DIR
# The #389 self-check of a suite's fixture git helper RUN_GIT, called as
# RUN_GIT REPO ARGS... (the suite's run_git). A hook may export repository
# selectors and command-scope config: under an exported GIT_DIR /
# GIT_WORK_TREE / GIT_INDEX_FILE / GIT_CONFIG_* of an unrelated throwaway
# repo, init / add / commit / checkout / config must land in the fixture
# repo with the identity of DIR/.config/git/personal.gitconfig (`Dotfiles
# Test`, which the caller writes first), and the throwaway repo's HEAD, refs,
# index and config must stay byte-for-byte unchanged. DIR is the fixture
# home: both repos live under DIR/src/personal so the includeIf identity
# resolves. The check guards RUN_GIT only, so every suite with its own
# wrapper calls it with that wrapper (test-gitconfig.sh and
# test-git-hook-gates.sh). Prints the ok / fail line; returns 1 on failure.
# Callers run it under `|| status=1`, where errexit is off, so the setup is
# one chain: a throwaway repo that could not be built fails the check (the
# two copies #482 replaced stopped the suite there under set -e).
check_git_env_isolation() {
  local run_git="$1" dir="$2"
  local parent="$dir/src/personal/isolation-parent"
  local repo="$dir/src/personal/isolation-fixture"
  local before="$dir/isolation-before" log="$dir/isolation.log" rc=0
  if ! { mkdir -p "$parent" "$repo" "$before" \
    && "$run_git" "$parent" init --quiet --initial-branch=main \
    && printf 'parent\n' > "$parent/tracked" \
    && "$run_git" "$parent" add tracked \
    && "$run_git" "$parent" commit --quiet -m parent \
    && cp "$parent/.git/HEAD" "$parent/.git/index" "$parent/.git/config" "$before/" \
    && cp -R "$parent/.git/refs" "$before/refs" \
    && printf 'fixture\n' > "$repo/tracked"; }; then
    fail "test failed: inherited Git environment check could not build its throwaway parent repo"
    return 1
  fi
  (
    export GIT_DIR="$parent/.git" GIT_WORK_TREE="$parent"
    export GIT_INDEX_FILE="$parent/.git/index"
    export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0='Inherited Identity'
    "$run_git" "$repo" init --quiet --initial-branch=main &&
      "$run_git" "$repo" add tracked &&
      "$run_git" "$repo" commit --quiet -m fixture &&
      "$run_git" "$repo" checkout --quiet -b fixture-topic &&
      "$run_git" "$repo" config isolation.marker fixture
  ) > "$log" 2>&1 || rc=$?
  if [[ "$rc" -eq 0 && -d "$repo/.git" ]] \
    && [[ "$("$run_git" "$repo" log -1 --format='%an|%s')" == 'Dotfiles Test|fixture' ]] \
    && [[ "$("$run_git" "$repo" show HEAD:tracked)" == fixture ]] \
    && [[ "$("$run_git" "$repo" symbolic-ref --short HEAD)" == fixture-topic ]] \
    && [[ "$("$run_git" "$repo" config isolation.marker)" == fixture ]] \
    && cmp -s "$before/HEAD" "$parent/.git/HEAD" \
    && cmp -s "$before/index" "$parent/.git/index" \
    && cmp -s "$before/config" "$parent/.git/config" \
    && diff -r "$before/refs" "$parent/.git/refs" >/dev/null; then
    ok "test passed: inherited Git environment leaves parent HEAD/refs/index/config unchanged and commits in the fixture"
    return 0
  fi
  cat "$log" >&2
  fail "test failed: inherited Git environment escaped the fixture or changed parent HEAD/refs/index/config"
  return 1
}

# The ci VM's answers when it is guarded (Colima 0.10.3, measured
# 2026-11-29): the guard's table as nft prints it in the VM, a mount table
# without a host share, the default route via the host gateway, and the first
# name the DNS check resolves. doctor's CI runner VM section (test-doctor.sh
# CV) and the autostart wrapper (test-ci-runner-autostart.sh) read the VM
# with the same commands and must agree on these, so both tests take the
# answers from here.
# shellcheck disable=SC2034  # used by the tests that source this file
ci_vm_nft_measured="$(printf 'table inet dotfiles_ci_guard {\n\tchain forward {\n\t\ttype filter hook forward priority filter - 10; policy accept;\n\t\tip daddr 192.168.5.2 drop\n\t\tmeta nfproto ipv6 drop\n\t}\n}')"
# shellcheck disable=SC2034
ci_vm_mount_healthy="$(printf '%s\n' '/dev/vda1 on / type ext4 (rw,relatime)' 'fusectl on /sys/fs/fuse/connections type fusectl (rw,nosuid,nodev,noexec,relatime)')"
# shellcheck disable=SC2034
ci_vm_route_healthy='default via 192.168.5.2 dev eth0 proto dhcp src 192.168.5.3 metric 200 '
# shellcheck disable=SC2034
ci_vm_dns_healthy='github.com'
# The DNS check's script (#710), the same in the wrapper and in doctor: both
# tests pin the call they see to it, and test-ci-runner-vm.sh runs it.
# shellcheck disable=SC2016,SC2034
ci_vm_dns_script='export RES_OPTIONS="timeout:1 attempts:2"; for name in github.com colima.internal; do getent ahostsv4 "$name" >/dev/null; case $? in 0) echo "$name"; exit 0 ;; 2) ;; *) exit 1 ;; esac; done; echo none'

# Answers on which the autostart wrapper and doctor's CI runner VM section
# must give the same verdict (#721): the two read the VM with their own copy
# of the same rules (the wrapper is deployed apart from the repo), and each
# entry here is an answer that would be dangerous if only one of them passed
# it (serve started on a VM doctor calls unguarded, or a VM the wrapper
# refuses reported as guarded). One entry per case: the label, the verdict,
# then the mount, route, nft and DNS answers (the healthy ones where the case
# does not vary them; the DNS answer may be left out). The verdict is "pass"
# (doctor: no share, the guard and the DNS ok; the wrapper: serve) or
# "refuse" (doctor: not all of those; the wrapper: exit 1, no serve). test-doctor.sh (CV-14) and test-ci-runner-autostart.sh
# (6x) run every entry, each against its own side.
ci_vm_case_labels=()
ci_vm_case_verdicts=()
ci_vm_case_mounts=()
ci_vm_case_routes=()
ci_vm_case_nfts=()
ci_vm_case_dns=()
# ci_vm_case LABEL VERDICT MOUNT ROUTE NFT [DNS]
ci_vm_case() {
  ci_vm_case_labels+=("$1")
  ci_vm_case_verdicts+=("$2")
  ci_vm_case_mounts+=("$3")
  ci_vm_case_routes+=("$4")
  ci_vm_case_nfts+=("$5")
  ci_vm_case_dns+=("${6-$ci_vm_dns_healthy}")
}
ci_vm_case "the answers as measured" pass \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" "$ci_vm_nft_measured"
ci_vm_case "the guard's table with spaces for tabs, blanks and a CR at each line end, and a blank line" pass \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" \
  "$(printf '%s\n' "$ci_vm_nft_measured" | sed $'s/\t/    /g; s/$/ \r/; 2s/^/\\\n/')"
# The wrapper reads each answer with $(cat ...), which drops the blank lines
# at the end, so the route has blank lines before it too.
ci_vm_case "blank lines in the mount table and around the default route" pass \
  $'\n'"$ci_vm_mount_healthy"$'\n\n' $'\n\n'"$ci_vm_route_healthy"$'\n\n' "$ci_vm_nft_measured"
ci_vm_case "a share line between the others" refuse \
  "$(printf '%s\n' '/dev/vda1 on / type ext4 (rw,relatime)' 'mount0 on /Users/someone type virtiofs (rw,relatime)' 'fusectl on /sys/fs/fuse/connections type fusectl (rw)')" \
  "$ci_vm_route_healthy" "$ci_vm_nft_measured"
ci_vm_case "a share line that ends at its type" refuse \
  "$(printf '%s\n' "$ci_vm_mount_healthy" 'lima-1 on /x type 9p')" "$ci_vm_route_healthy" "$ci_vm_nft_measured"
ci_vm_case "a share line of no mount shape" refuse \
  "$(printf '%s\n' "$ci_vm_mount_healthy" 'odd type fuse.sshfs')" "$ci_vm_route_healthy" "$ci_vm_nft_measured"
ci_vm_case "a root filesystem line without its options" refuse \
  "$(printf '%s\n' '/dev/vda1 on / type ext4' 'fusectl on /sys/fs/fuse/connections type fusectl (rw)')" \
  "$ci_vm_route_healthy" "$ci_vm_nft_measured"
ci_vm_case "two default routes" refuse \
  "$ci_vm_mount_healthy" "$(printf '%s\n' "$ci_vm_route_healthy" 'default via 10.0.0.1 dev eth1')" "$ci_vm_nft_measured"
ci_vm_case "a default route via an IPv6 address" refuse \
  "$ci_vm_mount_healthy" 'default via fe80::1 dev eth0' "$ci_vm_nft_measured"
ci_vm_case "a gateway address run into the next word" refuse \
  "$ci_vm_mount_healthy" 'default via 192.168.5.2dev eth0' "$ci_vm_nft_measured"
ci_vm_case "an accept before the drop" refuse \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" \
  "$(printf '%s\n' "$ci_vm_nft_measured" | awk '/ip daddr/ { print "\t\tip daddr 192.168.5.2 accept" } { print }')"
ci_vm_case "the drop on another address than the gateway" refuse \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" "${ci_vm_nft_measured/192.168.5.2/192.168.5.9}"
ci_vm_case "a second table after the guard's" refuse \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" "$(printf '%s\ntable inet other {\n}' "$ci_vm_nft_measured")"
ci_vm_case "only the VM's own name resolving" refuse \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" "$ci_vm_nft_measured" colima.internal
ci_vm_case "no name resolving" refuse \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" "$ci_vm_nft_measured" none
ci_vm_case "an empty DNS answer" refuse \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" "$ci_vm_nft_measured" ''
ci_vm_case "a DNS answer after a blank line" pass \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" "$ci_vm_nft_measured" $'\ngithub.com'
ci_vm_case "a DNS answer with another line" refuse \
  "$ci_vm_mount_healthy" "$ci_vm_route_healthy" "$ci_vm_nft_measured" $'github.com\nnone'

# other_owner_exec_file — print one regular file of another user that has its
# owner-execute bit set but that the current user cannot execute (a system
# binary such as root's 0500 /usr/sbin/cupsd on macOS). A test cannot chown a
# file to another user, and this is where the git hook gates' arming probe
# (the owner-execute bit) and -x part ways (#719): a fixture links a deploy
# script to it. Only its metadata is read; nothing runs it. Returns 1 when
# there is none (root can execute every file with an execute bit).
other_owner_exec_file() {
  local uid dir found="" candidate
  uid="$(id -u)"
  for dir in /usr/sbin /usr/libexec /usr/lib /sbin; do
    [[ -d "$dir" && ! -L "$dir" ]] || continue
    found+="$(find "$dir" -maxdepth 2 -type f ! -user "$uid" -perm -0100 2>/dev/null || true)"$'\n'
  done
  while IFS= read -r candidate; do
    if [[ -n "$candidate" && ! -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done <<< "$found"
  return 1
}
