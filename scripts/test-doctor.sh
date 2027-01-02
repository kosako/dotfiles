#!/usr/bin/env bash
set -euo pipefail

# Verify doctor reports with a fixture HOME. The codex-requirements case
# checks either valid host state without changing doctor's fixed /etc path.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

# The doctor resolves the agent-tools checkout from $AGENT_TOOLS (issue #71),
# so a developer shell that exports it (the documented #71/#73 override)
# would leak the real checkout into every fixture run below — the agent-tools
# cases then execute the real status.sh and fail (issue #142). Unset it once
# here; the AT-override case re-sets it explicitly for its own invocation.
unset AGENT_TOOLS
# The cases give doctor a HOME of their own. chezmoi and doctor look for the
# config in XDG_CONFIG_HOME first, so an exported one would lead them to this
# Mac's (#764). A case about XDG_CONFIG_HOME sets it for its own command.
# An exported CLAUDE_CONFIG_DIR changes what doctor says of the Claude Code
# settings under each fixture home, in the same way (#766).
unset XDG_CONFIG_HOME CLAUDE_CONFIG_DIR

# The suite runs in parts on CI (#456, #694): TEST_DOCTOR_PART=N runs the
# shared setup below and part N only; unset or empty runs every part, as
# locally. CI runs every part alone, some of them side by side
# (scripts/ci-run-suites.sh), so no part may rely on what a case of another
# part made. Each part is one contiguous range of cases inside
# `if doctor_part N; then` ... `fi`, so a case added inside a range joins
# that part, and what more than one part uses (helpers, the fixture HOME,
# the host-tool stubs, the fixtures made before part 1) belongs to the
# setup before part 1. Any other value stops the suite before it runs a
# case, so a typo cannot pass with nothing tested. The cuts sit between
# sections and keep the parts' times on the macOS runner close (the CI job
# log gives each case's time).
doctor_parts=6
if [[ -n "${TEST_DOCTOR_PART-}" ]] \
  && ! [[ "$TEST_DOCTOR_PART" =~ ^[1-9]$ && "$TEST_DOCTOR_PART" -le "$doctor_parts" ]]; then
  printf 'TEST_DOCTOR_PART must be empty or 1 to %s, got: %s\n' "$doctor_parts" "$(display_safe "$TEST_DOCTOR_PART")" >&2
  exit 2
fi
doctor_part() {
  [[ -z "${TEST_DOCTOR_PART-}" || "$TEST_DOCTOR_PART" == "$1" ]]
}

# write_root_pinned_status_sh DEST JSON_PAYLOAD
# Write a fake agent-tools status.sh at DEST that models the status
# contract: accept `--root DIR` and `--json` in any order, and assert the
# caller pins the inspection root to the checkout DEST lives in, not its
# own cwd (#73; the AGENT_TOOLS-override case regresses #71 the same way).
# Older status.sh defaulted its root to cwd (agent-tools#305 changed that to
# its own repo), so doctor must keep pinning --root; exit non-zero on a
# wrong/missing root to regress that loudly. Touches ../ran-marker so tests can prove it ran, then
# prints JSON_PAYLOAD verbatim (one line + newline).
write_root_pinned_status_sh() {
  local dest="$1" payload="$2"
  cat > "$dest" <<'SH'
#!/bin/sh
root=""; json=0
while [ $# -gt 0 ]; do
  case "$1" in
    --root) root="$2"; shift 2 ;;
    --json) json=1; shift ;;
    *) shift ;;
  esac
done
[ "$json" = 1 ] || exit 1
[ -n "$root" ] || exit 3
root="$(CDPATH= cd -- "$root" 2>/dev/null && pwd)" || exit 3
expected="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ "$root" = "$expected" ] || exit 3
: > "$(dirname "$0")/../ran-marker"
SH
  printf '%s\n' "cat <<'JSON'" "$payload" "JSON" >> "$dest"
  chmod +x "$dest"
}

# steps_consecutive OUTPUT FIRST SECOND — SECOND is on the line right after
# some line equal to FIRST. Next-actions steps are the contract under test
# in several places, and more than one action may start with the same step,
# so the pair is searched rather than the first FIRST match.
steps_consecutive() {
  local out="$1" first="$2" second="$3"
  grep -F -x -A1 -- "$first" <<< "$out" | grep -Fxq -- "$second"
}

# launchd_print LABEL PLIST STATE LAST — what `launchctl print` shows of the
# managed job LABEL loaded from the plist of this repo (its shape measured on
# 2026-12-24): LAST is the line about its last run. The nested state line
# must not be read.
launchd_print() {
  local path=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin wrapper="${1#local.dotfiles.}" times=""
  case "$1" in
    *.ci-runner) wrapper=ci-runner-autostart ;;
    *.private-backup)
      wrapper=private-backup-auto
      times=$'\tevent triggers = {\n\t\t'"$1"$'.1 => {\n\t\t\tstream = com.apple.launchd.calendarinterval\n\t\t\tdescriptor = {\n\t\t\t\t"Minute" => 0\n\t\t\t\t"Hour" => 12\n\t\t\t}\n\t\t}\n\t}\n'
      ;;
    *.streamdeck-heal)
      path=/usr/bin:/bin:/usr/sbin:/sbin
      times=$'\trun interval = 30 seconds\n'
      ;;
  esac
  printf 'gui/%s/%s = {\n\tactive count = 1\n\tpath = %s\n\tstate = %s\n\n\tprogram = /bin/sh\n' "$(id -u)" "$1" "$2" "$3"
  printf '\targuments = {\n\t\t/bin/sh\n\t\t-c\n\t\texec "$HOME/.config/dotfiles/%s"\n\t}\n\tenvironment = {\n\t\tPATH => %s\n\t}\n' "$wrapper" "$path"
  printf '\tjetsam coalition = {\n\t\tstate = active\n\t}\n\t%s\n%s}\n' "$4" "$times"
}
# launchd_definition_line NAME — the line for a job loaded from its plist:
# the plist is read with plutil, which only macOS has, and jq.
launchd_definition_line() {
  if command -v plutil >/dev/null 2>&1; then
    command -v jq >/dev/null 2>&1 || fail "the launchd definition cases need jq"
    printf "[ok] %s: the loaded definition is the plist's (program, PATH, times)" "$1"
  else
    printf '[info] - %s: the loaded definition is not compared with the plist: plutil not on PATH (not macOS?)' "$1"
  fi
}

# leftover_plist_actions_ok OUTPUT REASON BOOTOUT RM — OUTPUT (a run with
# --actions-only) lists REASON as one next action, its BOOTOUT step right
# after it and its RM step right after that, and the plist's removal (a line
# holding RM) nowhere else: the managed-path orphan scan must not add a
# second rm -i of a launchd plist, which for the sections after it came
# before the bootout (Codex review on PR #731).
leftover_plist_actions_ok() {
  local out="$1" reason="$2" bootout="$3" rm_step="$4" line
  line="$(grep -E '^\[info\] [0-9]+\. ' <<< "$out" | grep -F -- ". $reason" || true)"
  [[ -n "$line" && "$line" != *$'\n'* ]] \
    && steps_consecutive "$out" "$line" "$bootout" \
    && steps_consecutive "$out" "$bootout" "$rm_step" \
    && [[ "$(grep -cF -- "$rm_step" <<< "$out")" -eq 1 ]]
}

# doctor_exit_fail LABEL RC OUTPUT — the doctor run of LABEL did not exit 0:
# show its output and its exit status, then fail. A failure seen once is then
# readable from the CI log (#378: CX-c failed once on the macOS runner with
# nothing to go on); the status tells a signal (128+N) from a failure doctor
# reported itself.
doctor_exit_fail() {
  printf '%s\n' "$3" >&2
  fail "test failed: doctor must stay exit 0 ($1): exited $2"
  status=1
}

status=0
fixture_home="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-doctor-test.XXXXXX")"
# Host tools doctor would otherwise launch for real on a developer machine
# (`herdr integration status`, claude / codex / opencode probes,
# and the brew / npm queries of the software catalog and npm hardening; claude
# since the CLI checked versions section, #566): hundreds of
# runs below inherit this PATH, and the real tools are credential-bearing,
# slow to answer, or write to the fixture HOME (brew fetches its formula API
# into a fresh HOME's cache, npm writes logs there). A PATH-front dir of stubs
# that record the call and exit 1 keeps every run hermetic: the tools are
# present on PATH but fail when run (the catalog and npm hardening then only
# warn). op and gh are among them although doctor only looks for them on
# PATH. The 1Password section reads op as found (#662), and the check after
# the last part fails the suite if any run reached it. The gh stub keeps the
# host's gh, or the lack of one, from changing a report (#492). Sections that
# need a specific answer put their own fake in front of these, as before
# (#306, #458).
# Kept outside the fixture HOME so no section's cleanup removes it.
host_stub_dir=""
# Sections that plant a mode-000 dir or file under the fixture HOME (GS-2,
# OCP, AIP, CL-8) restore the mode on their normal path only: a run that
# stops inside that window would leave a tree `rm -rf` cannot enter. The
# modes are re-opened first (chmod -R visits a dir before reading it, so a
# 000 dir is passed; best effort, the removal must still run), and the
# cleanup is also wired to INT / TERM, so a second signal that lands
# while it runs starts it over (modes first) instead of killing it
# halfway (#359 review). The background cases (HI-d3's doctor, the FIFO
# runs of QL-f5's doctor and of OCP-i10's init reporter) do not get the
# suite's INT (a background job of a non-interactive shell ignores it) and
# are past the deadline that would have reaped them, so every process the
# suite started is stopped and reaped before the fixture goes (#413).
cleanup_fixtures() {
  stop_child_trees
  chmod -R u+rwX "$fixture_home" 2>/dev/null || true
  rm -rf "$fixture_home" ${host_stub_dir:+"$host_stub_dir"}
}
# bash 3.2 exits 0 when set -u stops a script that has an EXIT trap (the trap
# sees $? = 0), so a part that reads a variable only another part sets would
# end early and still pass. The suite fails unless it reached its last line
# (doctor_done) or is already failing (#694).
doctor_done="" doctor_exit_rc=0
trap 'doctor_exit_rc=$?; cleanup_fixtures; [[ -n "$doctor_done" || "$doctor_exit_rc" -ne 0 ]] || exit 1' EXIT
trap 'cleanup_fixtures; trap - INT; kill -INT $$' INT
trap 'cleanup_fixtures; trap - TERM; kill -TERM $$' TERM
[[ -z "${SUITE_INTERRUPT_CUE:-}" ]] || suite_interrupt_inner "$SUITE_INTERRUPT_CUE" "$fixture_home"
# The traps above, checked by interrupting a run of this suite (#413; the
# inner run stops at the line above). Part 1's, like the cases from the
# orphan check on.
if doctor_part 1; then
if check_suite_interrupt "${BASH_SOURCE[0]}" "$fixture_home"; then
  ok "test passed: a suite interrupted while background cases run stops their whole trees and removes its fixture"
else
  fail "test failed: an interrupted suite left processes behind or kept its fixture"
  status=1
fi
fi
host_stub_dir="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-doctor-host-stubs.XXXXXX")"
mkdir -p "$host_stub_dir/bin"
write_call_recorders "$host_stub_dir/bin" "$host_stub_dir/calls" 1 op herdr claude codex opencode brew npm gh
PATH="$host_stub_dir/bin:$PATH"
export PATH
# The go install target check (#305) reads `go env GOBIN` / `GOPATH`: a GOBIN
# exported by the developer's mise-activated shell (or a custom GOPATH) would
# otherwise turn every fixture run into an extra action. Unset, Go answers
# for the fixture HOME ($HOME/go); the GO cases below use their own fake go.
unset GOBIN GOPATH
for host_tool in op herdr claude codex opencode brew npm gh; do
  if [[ "$(command -v "$host_tool")" != "$host_stub_dir/bin/$host_tool" ]]; then
    fail "test failed: the host-tool stub for $host_tool is not what PATH resolves first"
    exit 1
  fi
done

# doctor_expect LABEL ARGV... -- EXPECT... [! ABSENT_SUBSTRING...]
# One run of ARGV (a doctor command line, or a function that runs one) with
# stderr folded in. It must exit 0 (else doctor_exit_fail); the rest is
# expect_report's (test-lib.sh): every EXPECT is an exact line, or with a
# leading "~" a substring; after a "!" no ABSENT_SUBSTRING may appear (a
# further "!" only separates); a failure shows the output and every miss.
# The checks are expanded with the ${a[@]+"${a[@]}"} guard: bash 3.2 under
# set -u calls an empty "${a[@]}" unbound. Cases in several parts use it
# (C, D, F, G, the gi / hc / ur wrappers, AL), so it is defined in the
# shared setup.
doctor_expect() {
  local label="$1" run_args=() checks=() mode=run arg out rc=0
  shift
  for arg in "$@"; do
    case "$mode:$arg" in
      run:--) mode=check ;;
      run:*) run_args+=("$arg") ;;
      check:*) checks+=("$arg") ;;
    esac
  done
  out="$("${run_args[@]}" 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    doctor_exit_fail "$label" "$rc" "$out"
  elif expect_report "$out" ${checks[@]+"${checks[@]}"}; then
    ok "test passed: $label"
  else
    fail "test failed: $label"
    status=1
  fi
}

# gone_soon PID... — none of the processes is there, within 5 seconds. One
# that was KILLed is a zombie until it is reaped, and kill -0 still finds a
# zombie (as in check_suite_interrupt, test-lib.sh).
gone_soon() {
  local t pid left
  for ((t = 0; t < 50; t++)); do
    left=0
    for pid in "$@"; do
      if kill -0 "$pid" 2>/dev/null; then left=1; fi
    done
    [[ "$left" -eq 1 ]] || return 0
    sleep 0.1
  done
  return 1
}

# Fixtures that cases of more than one part use, made before part 1 (#694).
# optout_root: a copy of the repo with the agent-tools status opt-in off,
# whose doctor case A (part 1) and UR-7 (part 3) run.
optout_root="$fixture_home/.dotfiles-optout"
copy_repo_fixture "$optout_root"
set_capability_all "$optout_root" enableAgentToolsStatus false
# The herdr fake of HI (part 4), which NA-e (part 5) writes again for a HOME
# of its own: herdr in $hi_fakebin, naming $hi_claude_body and
# $hi_codex_body as they are when it is written.
hi_fakebin="$fixture_home/herdrfake"
# write_fake_herdr_status CLAUDE_STATE CODEX_STATE MODE
write_fake_herdr_status() {
  cat > "$hi_fakebin/herdr" <<SH
#!/bin/sh
[ "\$1" = integration ] && [ "\$2" = status ] || exit 2
[ /dev/fd/0 -ef /dev/null ] || : > "$hi_fakebin/stdin-leaked"
if [ "$3" = hang ]; then sleep 60 & printf '%s\\n' "\$!" > "$hi_fakebin/sleep.pid"; wait; fi
if [ "$3" = interrupt ]; then sleep 60 & printf '%s\\n' "\$!" > "$hi_fakebin/sleep.pid"; kill -TERM "\$(cat "$hi_fakebin/doctor.pid")"; wait; fi
if [ "$3" = ok-nonl ]; then printf '%s\\n%s' "claude: $1 ($hi_claude_body)" "codex: $2 ($hi_codex_body)"; exit 0; fi
printf '%s\\n' "claude: $1 ($hi_claude_body)" "codex: $2 ($hi_codex_body)"
[ "$3" = ok ]
SH
  chmod +x "$hi_fakebin/herdr"
}

# ---- part 1 of 6 (TEST_DOCTOR_PART=1): from here to the global gitignore
# cases (GI) ----
if doctor_part 1; then

# A leftover enforce-mode .npmrc, as after switching personal -> work.
printf '# Managed by chezmoi from kosako/dotfiles (npmHardeningMode=enforce).\nignore-scripts=true\n' \
  > "$fixture_home/.npmrc"

orphan_marker="orphan from another profile"

# work does not manage .npmrc (npmHardeningMode=report): orphan.
if ! output="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" work 2>&1)"; then
  printf '%s\n' "$output" >&2
  fail "test failed: doctor must stay exit 0 for work"
  status=1
fi
if grep -Eq '^\[info\] - Codex managed requirements(: .*left as-is| not managed for profile work)' <<< "$output"; then
  ok "test passed: inactive codex-requirements reports not managed or left as-is"
else
  fail "test failed: inactive codex-requirements report missing"
  status=1
fi
if grep -Fxq '[info] - Stream Deck heal not managed for profile work (streamdeck-heal module inactive)' <<< "$output"; then
  ok "test passed: inactive streamdeck-heal reports not managed"
else
  fail "test failed: inactive streamdeck-heal report missing"
  status=1
fi
if grep -F "$orphan_marker" <<< "$output" | grep -Fq ".npmrc"; then
  ok "test passed: orphan .npmrc reported for work"
else
  printf '%s\n' "$output" >&2
  fail "test failed: orphan .npmrc not reported for work"
  status=1
fi

# personal manages .npmrc (npmHardeningMode=enforce): not an orphan. The yq
# in front counts the run's yq processes: doctor's lookups read the policy
# memo loaded after its policy gate (#695). 33 in #695, its own reads of
# the catalogs and the CLI versions and its validate-policy child
# included; without the memo, about 190. The room up to the bound is for
# branches of doctor that depend on the host's tools. The bound holds on a yq
# the batches run on (yq_batch_ready in test-lib.sh).
write_count_yq "$host_stub_dir/count-yq"
: > "$host_stub_dir/yq-calls"
if ! output="$(PATH="$host_stub_dir/count-yq:$PATH" YQ_CALLS="$host_stub_dir/yq-calls" HOME="$fixture_home" \
  "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  printf '%s\n' "$output" >&2
  fail "test failed: doctor must stay exit 0 for personal"
  status=1
fi
doctor_yq_gate="$(ci_gate yq_batch_ready)"
doctor_yq_calls="$(wc -c < "$host_stub_dir/yq-calls" | tr -d ' ')"
if [[ "$doctor_yq_gate" == fail ]]; then
  fail "test failed: yq $(yq_version_text) is older than 4.54.1 on CI, so doctor's yq count was not checked (#695)"
  status=1
elif [[ "$doctor_yq_gate" == skip ]]; then
  item "yq $(yq_version_text) is older than 4.54.1: the batched policy reads fall back to per-entry reads, and doctor's yq count was not checked (#695)"
elif [[ "$doctor_yq_calls" -le 45 ]]; then
  ok "test passed: doctor personal starts $doctor_yq_calls yq processes (at most 45), its lookups reading the policy memo"
else
  fail "test failed: doctor personal started $doctor_yq_calls yq processes (want at most 45): its lookups did not read the policy memo (#695)"
  status=1
fi
# enableAiTools drives nothing (#837): its false is told as a placeholder that
# names what manages the AI tools, not as an [ok] that nothing does.
if grep -Fxq "[info] - enableAiTools=false (a roadmap placeholder with no effect; the software catalog decides what is installed, the *-settings modules what is configured)" <<< "$output" \
  && ! grep -Fq 'AI tool install/sync not managed' <<< "$output"; then
  ok "test passed: enableAiTools=false is reported as a placeholder, not as AI tools left unmanaged"
else
  fail "test failed: enableAiTools=false must be reported as a placeholder that says what manages the AI tools"
  status=1
fi
if grep -Fq '[info] == Codex managed requirements (report-only) ==' <<< "$output" \
  && grep -Eq '^\[(ok|warn)\] Codex managed requirements(:| not installed:| differ from the repo:| not checked as installed:| can be weakened:| not checked:)' <<< "$output"; then
  ok "test passed: active codex-requirements reports a checked state"
else
  fail "test failed: active codex-requirements heading or state report missing"
  status=1
fi
# streamdeck-heal (#653): no tool in the fixture HOME -> the neutral "not
# built" item naming the build script (the states are in
# test-streamdeck-heal.sh).
if grep -Fxq "[info] - Stream Deck heal: the tool is not built (a person builds it, never chezmoi apply: $(printf '%q' "$SCRIPT_DIR/streamdeck-heal-build.sh"); docs/streamdeck.md)" <<< "$output"; then
  ok "test passed: active streamdeck-heal without a built tool reports the build step"
else
  fail "test failed: active streamdeck-heal without a built tool must report the build step"
  status=1
fi
# A tool the build left (its record names the repo's source) -> ok, and
# doctor never runs it (the tool would leave a marker).
sh_libexec="$fixture_home/.local/libexec"
sh_tool="$sh_libexec/dotfiles/streamdeck-reenum"
mkdir -p "${sh_tool%/*}"
printf '#!/bin/sh\n: > %s\n' "$(printf '%q' "$fixture_home/streamdeck-tool-ran")" > "$sh_tool"
chmod 755 "$sh_tool"
shasum -a 256 < "$DOTFILES_ROOT/system/streamdeck-heal/reenum.c" | awk '{print $1}' > "$sh_tool.source-sha256"
if sh_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" \
  && grep -Fxq "[ok] Stream Deck heal: $sh_tool is built from the repo's system/streamdeck-heal/reenum.c" <<< "$sh_out" \
  && [[ ! -e "$fixture_home/streamdeck-tool-ran" ]]; then
  ok "test passed: a tool built from the repo's source reports ok, and doctor does not run it"
else
  printf '%s\n' "$sh_out" >&2
  fail "test failed: a tool built from the repo's source must report ok without being run"
  status=1
fi
rm -rf "$sh_libexec" "$fixture_home/streamdeck-tool-ran"
if grep -Fq "$orphan_marker" <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "test failed: personal must not report the fixture .npmrc as orphan"
  status=1
else
  ok "test passed: no orphan reported for personal"
fi

# A file without the managed-by header is never an orphan.
printf 'registry-noise=1\n' > "$fixture_home/.npmrc"
# Capture before matching so an early grep exit cannot mask an orphan via SIGPIPE.
doctor_rc=0
output="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" work 2>&1)" || doctor_rc=$?
if [[ "$doctor_rc" -ne 0 ]]; then
  printf '%s\n' "$output" >&2
  fail "test failed: doctor must stay exit 0 for a headerless file (got $doctor_rc)"
  status=1
elif grep -Fq "$orphan_marker" <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "test failed: headerless file must not be reported as orphan"
  status=1
else
  ok "test passed: headerless file ignored"
fi

# False-positive guard (#174): unrelated tool data under the ancestor
# directory of a declared file (~/.claude, which .chezmoiignore lets through
# only as the parent of ~/.claude/settings.json, #207) that merely quotes the
# header (Claude Code session logs, paste-cache) must not be scanned at all —
# only declared file paths are inspected.
mkdir -p "$fixture_home/.claude/projects"
printf 'transcript quoting: Managed by chezmoi from kosako/dotfiles\n' \
  > "$fixture_home/.claude/projects/session.jsonl"
for fp_profile in personal work; do
  # Capture, then grep: `doctor | grep -Fq` dies of SIGPIPE under pipefail
  # when grep matches early and the condition reads as "no match" (#143).
  fp_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" "$fp_profile" 2>&1)"
  if grep -Fq "projects/session.jsonl" <<< "$fp_out"; then
    fail "test failed: $fp_profile must not report session data under the ancestor directory of a declared file"
    status=1
  else
    ok "test passed: session data under the ancestor directory of a declared file ignored ($fp_profile)"
  fi
done

# Backup "never ran" is an actionable warn only where backup can run (#174):
# work refuses backup by design (allowSecretsAccess=false) -> neutral item;
# personal (allowed, marker absent in the fixture) keeps the warn.
backup_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" work 2>&1)"
if grep -Fq "no backup recorded yet" <<< "$backup_out"; then
  fail "test failed: work must not warn about a backup it is designed to refuse"
  status=1
elif grep -Fq "refused for profile work by design" <<< "$backup_out"; then
  ok "test passed: work shows the neutral backup item"
else
  fail "test failed: work backup line missing entirely"
  status=1
fi
backup_personal_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"
if grep -Fq "no backup recorded yet" <<< "$backup_personal_out"; then
  ok "test passed: personal keeps the no-backup warn"
else
  fail "test failed: personal must warn when no backup is recorded"
  status=1
fi

# agent-tools report-only section. Presence is always reported; running
# status.sh is opt-in via enableAgentToolsStatus. doctor must always
# exit 0 and never write. The fake status.sh records that it ran so the
# opt-in gate can be proven.
agent_dir="$fixture_home/src/agent/agent-tools"
agent_scripts="$agent_dir/scripts"
agent_marker="$agent_dir/ran-marker"
mkdir -p "$agent_scripts"
# Root-pinning fake (see write_root_pinned_status_sh): regression for #73.
# The injection check says human_review with nothing waiting in the register,
# as agent-tools does once its medium findings are approved (#761).
write_root_pinned_status_sh "$agent_scripts/status.sh" \
  '{"contract_version":3,"repo":{"present":true,"clean":true},"assets":{"total":1,"manifest_errors":0},"checks":{"manifest_validation":"pass","prompt_injection_static":"human_review"},"generated":{"total":1,"stale":0},"register":{"catalog_present":true,"registered":1,"human_review_required":0,"unsupported":0},"sync_targets":[{"tool":"codex","name":"x","state":"conflict"},{"tool":"codex","name":"y","state":"deployed_but_inactive"},{"tool":"codex","name":"m2","state":"missing"},{"tool":"claude-code","name":"m1","state":"missing"}]}'

# A) Opt-in disabled: present but status.sh must not run. Force the capability
#    off in a throwaway copy (optout_root, made before part 1) so the test
#    is independent of the real default (personal opts in by default since
#    #73), mirroring the opt-in copy below.
rm -f "$agent_marker"
if at_out="$(HOME="$fixture_home" "$optout_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "status read disabled" <<< "$at_out" && [[ ! -e "$agent_marker" ]]; then
    ok "test passed: agent-tools status execution is opt-in (not run when disabled)"
  else
    printf '%s\n' "$at_out" >&2
    fail "test failed: agent-tools status.sh ran or was not reported as disabled"
    status=1
  fi
else
  printf '%s\n' "$at_out" >&2
  fail "test failed: doctor must stay exit 0 (agent-tools present, opt-in off)"
  status=1
fi

# Throwaway repo copy with the opt-in enabled for every profile, so the
# test does not depend on which profile comes first.
optin_root="$fixture_home/.dotfiles-optin"
copy_repo_fixture "$optin_root"
set_capability_all "$optin_root" enableAgentToolsStatus true

# B) Opt-in enabled: status.sh runs, summary shown, conflict flagged.
rm -f "$agent_marker"
if at_out="$(HOME="$fixture_home" "$optin_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "agent-tools present; status contract v3" <<< "$at_out" \
    && grep -Fq "sync conflicts (unmanaged same-name targets; tools: codex)" <<< "$at_out" \
    && grep -Fq "deployed-but-inactive sync targets (gated entries still on disk; tools: codex;" <<< "$at_out" \
    && grep -Fxq "[info] - sync targets: 4 (claude-code 1, codex 3; conflict 1, deployed_but_inactive 1, missing 2)" <<< "$at_out" && [[ -e "$agent_marker" ]]; then
    ok "test passed: opt-in runs status.sh and summarizes (counts per tool and per state; conflict + inactive leftovers flagged with their tools)"
  else
    printf '%s\n' "$at_out" >&2
    fail "test failed: opt-in summary/conflict/marker missing"
    status=1
  fi
else
  printf '%s\n' "$at_out" >&2
  fail "test failed: doctor must stay exit 0 (opt-in summary)"
  status=1
fi
# The same run: approved findings are no warning, and targets that are not
# deployed are named with the step that deploys them (#761).
at_missing="agent-tools sync targets not deployed (state missing): 2 (claude-code/m1, codex/m2)"
if grep -Fxq "[ok] check manifest_validation: pass" <<< "$at_out" \
  && grep -Fq "[info] - check prompt_injection_static: human_review, and the register has no asset waiting for review" <<< "$at_out" \
  && ! grep -Fq "[warn] check prompt_injection_static" <<< "$at_out"; then
  ok "test passed: human_review with nothing waiting in the register is an information line"
else
  printf '%s\n' "$at_out" >&2
  fail "test failed: approved injection findings must not be a warning"
  status=1
fi
if grep -Fxq "[warn] $at_missing" <<< "$at_out" \
  && steps_consecutive "$at_out" "$(grep -E '^\[info\] [0-9]+\. agent-tools sync targets not deployed' <<< "$at_out")" \
    "        \$ $(shell_quote_safe "$agent_dir/scripts/setup.sh")   # shows what each one needs; --apply deploys the ones that are ready"; then
  ok "test passed: targets that are not deployed are named, with the setup step in the next actions"
else
  printf '%s\n' "$at_out" >&2
  fail "test failed: missing sync targets not reported with their names and the setup step"
  status=1
fi

# B2) Per-tool summary (#263): counts per tool in a stable (sorted) order,
#     and each finding names exactly the tools whose rows are in that state.
#     The fixture mixes tools and states, and every other value of the status
#     is unhealthy (#761): each must be its own warning. Rows of another
#     shape (a state that is a number or shows nothing, a tool or name that
#     is no string, a row that is no map) count as unknown and hide none of
#     the others.
write_root_pinned_status_sh "$agent_scripts/status.sh" \
  '{"contract_version":3,"repo":{"present":true,"clean":false},"assets":{"total":1,"manifest_errors":2},"checks":{"manifest_validation":"fail","prompt_injection_static":"human_review"},"generated":{"total":4,"stale":3},"register":{"catalog_present":true,"registered":1,"human_review_required":1,"unsupported":0},"sync_targets":[{"tool":"opencode","name":"p","state":"stale"},{"tool":"codex","name":"c","state":"managed"},{"tool":"claude-code","name":"a","state":"stale"},{"tool":"codex","name":"d","state":"conflict"},{"tool":"claude-code","name":"e","state":"deployed_but_inactive"},{"tool":"codex","name":"u","state":"paused"},{"tool":"codex","name":"v","state":"\n"},{"tool":"codex","name":"w","state":1},{"tool":"codex","name":"n","state":"\u0000"},["row"],{"tool":{},"name":["x"],"state":"missing"},{"tool":"codex","name":"m1","state":"missing"},{"tool":"codex","name":"m2","state":"missing"},{"tool":"codex","name":"m3","state":"missing"},{"tool":"codex","name":"m4","state":"missing"},{"tool":"codex","name":"m5","state":"missing"},{"tool":"codex","name":"m6","state":"missing"}]}'
if at_out="$(HOME="$fixture_home" "$optin_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[info] - sync targets: 17 (claude-code 2, codex 12, opencode 1, unknown 2; conflict 1, deployed_but_inactive 1, managed 1, missing 7, paused 1, stale 2, unknown 4)" <<< "$at_out" \
    && grep -Fq "[warn] agent-tools has stale sync targets (generated artifact newer than target; tools: claude-code, opencode)" <<< "$at_out" \
    && grep -Fq "[warn] agent-tools sync conflicts (unmanaged same-name targets; tools: codex)" <<< "$at_out" \
    && grep -Fq "[warn] agent-tools has deployed-but-inactive sync targets (gated entries still on disk; tools: claude-code;" <<< "$at_out"; then
    ok "test passed: sync targets are counted per tool and per state (sorted) and each finding names only the tools in that state"
  else
    printf '%s\n' "$at_out" >&2
    fail "test failed: per-tool sync target summary not reported as expected"
    status=1
  fi
  at_unreported=""
  for at_line in "[warn] agent-tools working tree not clean" \
    "[warn] agent-tools manifest validation errors present" \
    "[warn] check manifest_validation: fail" \
    "[warn] check prompt_injection_static: human_review" \
    "[warn] agent-tools has stale generated artifacts" \
    "[warn] agent-tools assets require human review" \
    "[warn] agent-tools sync targets in a state this doctor does not know: paused, unknown (not checked)" \
    "[info] - agent-tools sync targets not deployed (state missing): 7 (codex/m1, codex/m2, codex/m3, codex/m4, codex/m5, and 2 more); some may wait for review or be unsupported (the register line above)"; do
    grep -Fxq "$at_line" <<< "$at_out" || at_unreported+="$at_line"$'\n'
  done
  if [[ -z "$at_unreported" ]] \
    && ! grep -Eq '^\[ok\] (agent-tools working tree clean|check (manifest_validation|prompt_injection_static): pass)' <<< "$at_out" \
    && ! grep -Fq "[warn] agent-tools sync targets not deployed" <<< "$at_out"; then
    ok "test passed: each unhealthy value of the status is reported, and none of them as ok"
  else
    printf '%s\nnot reported:\n%s' "$at_out" "$at_unreported" >&2
    fail "test failed: an unhealthy value of the agent-tools status was not reported"
    status=1
  fi
else
  printf '%s\n' "$at_out" >&2
  fail "test failed: doctor must stay exit 0 (per-tool sync targets)"
  status=1
fi

# B3) A status whose sync_targets is not a list, absent or a map, or whose
#     rows cannot be read (#761; a yq in front of the real one fails that one
#     query): every count of them would read as 0 or count the map's values,
#     so the targets are reported as not checked, nothing is said to be
#     deployable, and the approved injection findings stay a warning (stale
#     targets cannot be ruled out).
at_fakebin="$fixture_home/at-fakebin"
mkdir -p "$at_fakebin"
cat > "$at_fakebin/yq" <<SH
#!/bin/sh
case "\$*" in *'.sync_targets[] |'*) exit 1 ;; esac
exec $(shell_quote_safe "$(command -v yq)") "\$@"
SH
chmod +x "$at_fakebin/yq"
at_stale=',"sync_targets":[{"tool":"codex","name":"m","state":"stale"}]'
for at_targets in '' ',"sync_targets":{"row":{"tool":"codex","name":"m","state":"missing"}}' "$at_stale"; do
  at_path="$PATH"
  [[ "$at_targets" != "$at_stale" ]] || at_path="$at_fakebin:$PATH"
  write_root_pinned_status_sh "$agent_scripts/status.sh" \
    '{"contract_version":3,"repo":{"present":true,"clean":true},"assets":{"total":1,"manifest_errors":0},"checks":{"manifest_validation":"pass","prompt_injection_static":"human_review"},"generated":{"total":1,"stale":0},"register":{"catalog_present":true,"registered":1,"human_review_required":0,"unsupported":0}'"$at_targets}"
  doctor_expect "sync targets that cannot be read (${at_targets:-absent}) are not read as 0 targets (exit 0)" \
    env HOME="$fixture_home" PATH="$at_path" "$optin_root/scripts/doctor.sh" personal -- \
    "[warn] agent-tools sync targets not checked: the status has no list of them this doctor can read (sync_targets)" \
    "[warn] check prompt_injection_static: human_review" \
    ! "sync targets: 0" "has stale sync targets" "in a state this doctor does not know" "sync targets not deployed"
done
rm -rf "$at_fakebin"

# C) Opt-in + unknown contract version: not interpreted, still exit 0.
# Sentinel fields prove fail-closed: a doctor that warns but still interprets
# fields would emit the summary lines below, so their absence is asserted too.
cat > "$agent_scripts/status.sh" <<'SH'
#!/bin/sh
json=0
for a in "$@"; do [ "$a" = "--json" ] && json=1; done
[ "$json" = 1 ] || exit 1
echo '{"contract_version":99,"repo":{"present":true,"clean":true},"sync_targets":[{"tool":"codex","name":"x","state":"conflict"},{"tool":"codex","name":"y","state":"deployed_but_inactive"}]}'
SH
chmod +x "$agent_scripts/status.sh"
doctor_expect "unknown contract version is not interpreted (exit 0)" \
  env HOME="$fixture_home" "$optin_root/scripts/doctor.sh" personal -- "~expected 3 (not interpreting fields)" \
  ! "agent-tools working tree clean" "sync conflicts" "deployed-but-inactive sync targets"

# D) Opt-in + missing status.sh: warning, still exit 0.
rm -f "$agent_scripts/status.sh"
doctor_expect "missing status.sh is a warning (exit 0)" \
  env HOME="$fixture_home" "$optin_root/scripts/doctor.sh" personal -- "~status.sh is missing or not executable"

# F) Opt-in + status.sh exits non-zero: warning, still exit 0.
cat > "$agent_scripts/status.sh" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$agent_scripts/status.sh"
doctor_expect "status.sh failure is a warning (exit 0)" \
  env HOME="$fixture_home" "$optin_root/scripts/doctor.sh" personal -- "~no usable output"

# F2) Opt-in + a status.sh that does not end (#807): ended at the deadline (2
# seconds in this copy) with the child it waited for, it reads no stdin of
# doctor's, and the report goes on to its end.
at_pids="$fixture_home/at-pids"
cat > "$agent_scripts/status.sh" <<SH
#!/bin/sh
[ /dev/stdin -ef /dev/null ] || echo leaked >> $(shell_single_quote "$at_pids")
echo "\$\$" >> $(shell_single_quote "$at_pids")
sleep 300 &
echo "\$!" >> $(shell_single_quote "$at_pids")
wait
SH
chmod +x "$agent_scripts/status.sh"
sed 's/^agent_tools_status_deadline=30$/agent_tools_status_deadline=2/' "$SCRIPT_DIR/doctor.sh" > "$optin_root/scripts/doctor.sh"
if cmp -s "$SCRIPT_DIR/doctor.sh" "$optin_root/scripts/doctor.sh"; then
  fail "test failed: F2 fixture: agent_tools_status_deadline not found in doctor.sh"
  status=1
fi
doctor_expect "a status.sh that hangs is ended at the deadline, and the report goes on" \
  env HOME="$fixture_home" "$optin_root/scripts/doctor.sh" personal -- \
  "[warn] agent-tools status.sh gave no answer within 2s (skipping summary)" "~[info] == next actions (" \
  ! "no usable output" "agent-tools working tree clean"
at_seen="$(tr '\n' ' ' < "$at_pids")"
# shellcheck disable=SC2086 # two numbers
if [[ "$at_seen" =~ ^[0-9]+\ [0-9]+\ $ ]] && gone_soon $at_seen; then
  ok "test passed: the status.sh ended at the deadline is gone, with its child, and had /dev/null as stdin"
else
  fail "test failed: status.sh and its child must be gone and stdin not doctor's (two process ids expected, got: $at_seen)"
  status=1
fi
rm -f "$at_pids"
cp "$SCRIPT_DIR/doctor.sh" "$optin_root/scripts/doctor.sh"

# G) Opt-in + 壊れた status JSON: 契約の gate が未知の version と同じく拒否する
#    (yq が何も返さないので contract_version は unknown と読まれる) こと、field を
#    1 つも解釈しないこと、exit 0 を固定する (#332 F58)。C と同じ sentinel の不在も
#    assert する: 壊れた JSON では query が全部空になるので、解釈を続ける doctor は
#    "" を「0 でない」と読んで sync conflicts の warn を出す。
cat > "$agent_scripts/status.sh" <<'SH'
#!/bin/sh
json=0
for a in "$@"; do [ "$a" = "--json" ] && json=1; done
[ "$json" = 1 ] || exit 1
echo 'this is not json {{{'
SH
chmod +x "$agent_scripts/status.sh"
doctor_expect "malformed status JSON is refused as contract_version unknown and not interpreted (exit 0)" \
  env HOME="$fixture_home" "$optin_root/scripts/doctor.sh" personal -- \
  "[warn] agent-tools status contract_version=unknown, expected 3 (not interpreting fields)" \
  ! "agent-tools working tree clean" "sync conflicts" "deployed-but-inactive sync targets"

# E) Absent agent-tools: report-only warning on a profile that opted in to its
#    status (personal: enableAgentToolsStatus=true), exit 0.
rm -rf "$agent_dir"
if at_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[warn] agent-tools not present at $agent_dir (not auto-cloned)" <<< "$at_out"; then
    ok "test passed: absent agent-tools warned on personal (opted in), doctor exit 0"
  else
    printf '%s\n' "$at_out" >&2
    fail "test failed: absent agent-tools not warned on personal"
    status=1
  fi
else
  printf '%s\n' "$at_out" >&2
  fail "test failed: doctor must stay exit 0 when agent-tools absent"
  status=1
fi
# E2) The same absence on work (enableAiPolicy=true, enableAgentToolsStatus=
#     false; agent-tools is not deployed on work machines) is the declared
#     state: a neutral item, never a warning on every run (#258).
if at_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" work 2>&1)"; then
  if grep -Fxq "[info] - agent-tools not present at $agent_dir (not expected by this profile: enableAgentToolsStatus=false; not auto-cloned)" <<< "$at_out" \
    && ! grep -Fq "[warn] agent-tools not present" <<< "$at_out"; then
    ok "test passed: absent agent-tools on work is neutral (no warning)"
  else
    printf '%s\n' "$at_out" >&2
    fail "test failed: absent agent-tools on work was not reported neutrally"
    status=1
  fi
else
  printf '%s\n' "$at_out" >&2
  fail "test failed: doctor must stay exit 0 when agent-tools absent (work)"
  status=1
fi

# AT-override) AGENT_TOOLS overrides the expected path (issue #71). The
#    default ~/src/agent/agent-tools is absent (removed in E), so a v3 summary
#    plus the run marker proves doctor read the overridden checkout.
override_dir="$fixture_home/custom/agent-tools"
override_scripts="$override_dir/scripts"
override_marker="$override_dir/ran-marker"
mkdir -p "$override_scripts"
# Same root-pinning contract as the default-path fake: doctor must pass
# --root equal to the AGENT_TOOLS-overridden checkout (#71 + #73). In its
# status, the entry waiting for review is the only thing that keeps the
# injection check a warning (#761).
write_root_pinned_status_sh "$override_scripts/status.sh" \
  '{"contract_version":3,"repo":{"present":true,"clean":true},"assets":{"total":0,"manifest_errors":0},"checks":{"manifest_validation":"pass","prompt_injection_static":"human_review"},"generated":{"total":0,"stale":0},"register":{"catalog_present":true,"registered":0,"human_review_required":1,"unsupported":0},"sync_targets":[]}'
rm -f "$override_marker"
if at_out="$(HOME="$fixture_home" AGENT_TOOLS="$override_dir" "$optin_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "agent-tools present; status contract v3" <<< "$at_out" && [[ -e "$override_marker" ]]; then
    ok "test passed: AGENT_TOOLS overrides the expected path"
  else
    printf '%s\n' "$at_out" >&2
    fail "test failed: AGENT_TOOLS override not honored"
    status=1
  fi
  if grep -Fxq "[warn] check prompt_injection_static: human_review" <<< "$at_out"; then
    ok "test passed: human_review stays a warning while the register has an entry waiting"
  else
    printf '%s\n' "$at_out" >&2
    fail "test failed: an entry waiting for review must keep the injection check a warning"
    status=1
  fi
else
  printf '%s\n' "$at_out" >&2
  fail "test failed: doctor must stay exit 0 with AGENT_TOOLS override"
  status=1
fi

# private-backup report-only section (issue #60). doctor must report
# backup presence and the local supplement's EXISTENCE ONLY, never parse
# or read the supplement, and always stay exit 0.

# H) No marker yet: doctor reports "no backup recorded" and stays exit 0.
if pb_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "no backup recorded yet" <<< "$pb_out"; then
    ok "test passed: missing backup marker reported (exit 0)"
  else
    printf '%s\n' "$pb_out" >&2
    fail "test failed: missing backup marker not reported"
    status=1
  fi
else
  printf '%s\n' "$pb_out" >&2
  fail "test failed: doctor must stay exit 0 with no backup marker"
  status=1
fi

# I) With a marker, doctor surfaces the last-success time / archive / count.
mkdir -p "$fixture_home/.local/state/dotfiles"
printf '{"schema_version":1,"last_success":"2026-06-19T00:00:00Z","archive":"backup.age","file_count":2}\n' \
  > "$fixture_home/.local/state/dotfiles/private-backup.json"
if pb_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  # A marker from before #242 has no capture_incomplete field: the capture
  # state is UNKNOWN (never assumed complete), still an ok line.
  if grep -Eq '^\[ok\] last backup: 2026-06-19T00:00:00Z \(archive: backup\.age, files: 2, capture: unknown\), [0-9]+ days ago$' <<< "$pb_out"; then
    ok "test passed: backup marker last-success reported (pre-#242 marker -> capture unknown)"
  else
    printf '%s\n' "$pb_out" >&2
    fail "test failed: backup marker details not reported"
    status=1
  fi
else
  printf '%s\n' "$pb_out" >&2
  fail "test failed: doctor must stay exit 0 with a backup marker"
  status=1
fi

# I2) capture_incomplete (#242): false -> "capture: complete" ok line; true ->
#     an action (warn + next-actions step) naming the re-run, exit 0.
printf '{"schema_version":1,"last_success":"2026-06-19T00:00:00Z","archive":"backup.age","file_count":2,"capture_incomplete":false}\n' \
  > "$fixture_home/.local/state/dotfiles/private-backup.json"
if pb_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" \
  && grep -Fq "[ok] last backup: 2026-06-19T00:00:00Z (archive: backup.age, files: 2, capture: complete)" <<< "$pb_out"; then
  ok "test passed: marker capture_incomplete=false -> capture: complete"
else
  printf '%s\n' "$pb_out" >&2
  fail "test failed: marker capture_incomplete=false not reported as complete (or doctor exited non-zero)"
  status=1
fi
printf '{"schema_version":1,"last_success":"2026-06-19T00:00:00Z","archive":"backup.age","file_count":2,"capture_incomplete":true}\n' \
  > "$fixture_home/.local/state/dotfiles/private-backup.json"
if pb_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" \
  && grep -Fq "[warn] last backup: 2026-06-19T00:00:00Z (archive: backup.age, files: 2) was INCOMPLETE: a declared directory could not be fully enumerated, an existing file could not be read or has a name the archive cannot carry, or a declared path was refused or could not be checked, so files can be missing from that archive" <<< "$pb_out" \
  && grep -Fq "then run ./scripts/private-backup.sh backup again" <<< "$pb_out"; then
  ok "test passed: marker capture_incomplete=true -> INCOMPLETE action with the re-run step (exit 0)"
else
  printf '%s\n' "$pb_out" >&2
  fail "test failed: marker capture_incomplete=true not reported as an INCOMPLETE action"
  status=1
fi
# I3) An archive name that starts with "-" (#444): `private-backup.sh backup
#     --out ./-archive.age` records "-archive.age" (test-private-backup pins
#     that). doctor passed it to basename without "--", which read it as an
#     option and failed, and the failure ended doctor under set -e: exit 1,
#     no report after the backup section and no next actions. The name must
#     be shown as is and doctor must run to the end; the backup.age runs
#     above are the control. A value with directories (a hand-edited marker:
#     backup records the file name only) shows its last component and never
#     the directories, and a value that leaves no file name (ending in "/")
#     is unknown.
printf '{"schema_version":1,"last_success":"2026-06-19T00:00:00Z","archive":"-archive.age","file_count":2,"capture_incomplete":false}\n' \
  > "$fixture_home/.local/state/dotfiles/private-backup.json"
pb_rc=0
pb_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" || pb_rc=$?
if [[ "$pb_rc" -eq 0 ]] \
  && grep -Fq "[ok] last backup: 2026-06-19T00:00:00Z (archive: -archive.age, files: 2, capture: complete)" <<< "$pb_out" \
  && grep -Fq "[info] == next actions (" <<< "$pb_out"; then
  ok "test passed: a marker archive name that starts with \"-\" is shown as is and doctor runs to the next actions (exit 0, #444)"
else
  printf '%s\n' "$pb_out" >&2
  fail "test failed: a marker archive name that starts with \"-\" must be shown as is with capture: complete (capture_incomplete:false), and must not stop doctor before the next actions (rc=$pb_rc, #444)"
  status=1
fi
printf '{"schema_version":1,"last_success":"2026-06-19T00:00:00Z","archive":"%s","file_count":2,"capture_incomplete":false}\n' \
  "$fixture_home/backups/2026/backup.age" > "$fixture_home/.local/state/dotfiles/private-backup.json"
pb_rc=0
pb_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" || pb_rc=$?
if [[ "$pb_rc" -eq 0 ]] \
  && grep -Fq "[ok] last backup: 2026-06-19T00:00:00Z (archive: backup.age, files: 2, capture: complete)" <<< "$pb_out" \
  && ! grep -Fq "backups/2026" <<< "$pb_out"; then
  ok "test passed: a marker archive value with directories shows only its file name (#444)"
else
  printf '%s\n' "$pb_out" >&2
  fail "test failed: a marker archive value with directories must show only its file name, not the directories, with capture: complete (capture_incomplete:false) (rc=$pb_rc, #444)"
  status=1
fi
printf '{"schema_version":1,"last_success":"2026-06-19T00:00:00Z","archive":"old/","file_count":2,"capture_incomplete":false}\n' \
  > "$fixture_home/.local/state/dotfiles/private-backup.json"
pb_rc=0
pb_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" || pb_rc=$?
if [[ "$pb_rc" -eq 0 ]] \
  && grep -Fq "[ok] last backup: 2026-06-19T00:00:00Z (archive: unknown, files: 2, capture: complete)" <<< "$pb_out"; then
  ok "test passed: a marker archive value that leaves no file name is shown as unknown (#444)"
else
  printf '%s\n' "$pb_out" >&2
  fail "test failed: a marker archive value ending in \"/\" must be shown as unknown, with capture: complete (capture_incomplete:false) (rc=$pb_rc, #444)"
  status=1
fi
printf '{"schema_version":1,"last_success":"2026-06-19T00:00:00Z","archive":"backup.age","file_count":2}\n' \
  > "$fixture_home/.local/state/dotfiles/private-backup.json"

# J) The local supplement is reported by existence only — never parsed or
#    its contents/count shown. A supplement with a recognisable secret-ish
#    line must not have that line (or an entry count) appear in output.
mkdir -p "$fixture_home/.config/dotfiles"
printf 'backup_paths:\n  - { path: .secret-canary-zzz, type: file }\n' \
  > "$fixture_home/.config/dotfiles/backup-paths.local"
if pb_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "local supplement present" <<< "$pb_out" \
    && ! grep -Fq "secret-canary-zzz" <<< "$pb_out"; then
    ok "test passed: local supplement reported by existence only (contents not leaked)"
  else
    printf '%s\n' "$pb_out" >&2
    fail "test failed: local supplement contents leaked or not reported"
    status=1
  fi
else
  printf '%s\n' "$pb_out" >&2
  fail "test failed: doctor must stay exit 0 with a local supplement"
  status=1
fi

# K) A malformed/null marker must not break doctor: report "unreadable"
#    and stay exit 0 (guards the set -euo pipefail paths in the section).
printf 'this is not valid json {{{\n' \
  > "$fixture_home/.local/state/dotfiles/private-backup.json"
if pb_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "backup marker present but unreadable" <<< "$pb_out"; then
    ok "test passed: malformed backup marker reported unreadable (exit 0)"
  else
    printf '%s\n' "$pb_out" >&2
    fail "test failed: malformed backup marker not handled"
    status=1
  fi
else
  printf '%s\n' "$pb_out" >&2
  fail "test failed: doctor must stay exit 0 on a malformed backup marker"
  status=1
fi

# project roots / agent root (#134): a missing STANDARD root is reported
# neutrally (an item), not as a warning, so a non-standard placement (repos kept
# outside ~/src) is not nagged. The fixture HOME has no ~/src/personal, so it
# must surface as a neutral "not present (standard root, optional)" item and
# never as a "missing: .../src/personal" warning.
if pr_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "not present (standard root, optional): $fixture_home/src/personal" <<< "$pr_out" \
    && ! grep -Fq "missing: $fixture_home/src/personal" <<< "$pr_out"; then
    ok "test passed: missing standard project root reported neutrally, not as a warning (#134)"
  else
    printf '%s\n' "$pr_out" >&2
    fail "test failed: standard project root missing must be neutral (#134), not a warning"
    status=1
  fi
else
  printf '%s\n' "$pr_out" >&2
  fail "test failed: doctor must stay exit 0 (project roots neutral)"
  status=1
fi

# Git signing report (enableGitSigning, issue #85). doctor stays report-only /
# exit 0 and must reflect both the active and the dangling (capability true but
# git-signing module inactive) cases. Throwaway repo copy so the edits do not
# touch the real data files.
sign_root="$fixture_home/.dotfiles-signing"
copy_repo_fixture "$sign_root"

# L) enableGitSigning=true with the git-signing module active -> managed mechanism.
set_capability_all "$sign_root" enableGitSigning true
if sg_out="$(HOME="$fixture_home" "$sign_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "SSH signing mechanism managed" <<< "$sg_out"; then
    ok "test passed: enableGitSigning=true reports the managed signing mechanism"
  else
    printf '%s\n' "$sg_out" >&2
    fail "test failed: managed signing mechanism not reported"
    status=1
  fi
else
  printf '%s\n' "$sg_out" >&2
  fail "test failed: doctor must stay exit 0 (enableGitSigning=true, module active)"
  status=1
fi

# SG) The signer (#621): with the module active, doctor reads gpg.ssh.program
#     from the deployed ~/.config/git/signing.gitconfig and only tests it.
#     A HOME of its own leaves the fixture HOME's ~/.config/git to the other
#     cases. The deployed file is the managed one with its program pointed
#     into the fixture (git config --file writes it). Each case wants one
#     signer line and none of the other kinds: an executable file -> ok, and
#     the fake signer leaves no mark (doctor never runs it); a ~/ path ->
#     not checked, even with an executable file there (git before 2.51
#     runs the value as written); a file under an app directory that is not there
#     (a machine without the 1Password app) -> not found; a file without the
#     execute bit and a directory -> not an executable file; a file under a
#     directory that cannot be entered -> not checked, never "not found"
#     (#414; skipped as root, which enters it); no program -> not checked;
#     no deployed file -> the chezmoi apply action. Every run stays exit 0.
sg_home="$fixture_home/sg"
sg_file="$sg_home/.config/git/signing.gitconfig"
sg_bin="$fixture_home/sg-signer"
sg_mark="$fixture_home/sg-signer-ran"
mkdir -p "${sg_file%/*}" "$sg_home/signer" "$sg_bin/locked" "$sg_bin/adir"
printf '#!/bin/sh\n: > %s\n' "$(shell_single_quote "$sg_mark")" > "$sg_bin/op-ssh-sign"
chmod 755 "$sg_bin/op-ssh-sign"
cp "$sg_bin/op-ssh-sign" "$sg_home/signer/op-ssh-sign"
cp "$sg_bin/op-ssh-sign" "$sg_bin/locked/op-ssh-sign"
printf '#!/bin/sh\n' > "$sg_bin/plain"
chmod 644 "$sg_bin/plain"
# sg_point PROGRAM — deploy the managed signing.gitconfig with gpg.ssh.program
# set to PROGRAM, or with the key removed when PROGRAM is empty.
sg_point() {
  cp "$DOTFILES_ROOT/private_dot_config/git/signing.gitconfig" "$sg_file"
  if [[ -n "$1" ]]; then
    HOME="$sg_home" git config --file "$sg_file" gpg.ssh.program "$1"
  else
    HOME="$sg_home" git config --file "$sg_file" --unset gpg.ssh.program
  fi
}
sg_doctor() {
  HOME="$sg_home" "$sign_root/scripts/doctor.sh" personal
}
sg_kinds=(
  "[ok] SSH signer is an executable file: "
  "[warn] SSH signer is not an executable file: "
  "[warn] SSH signer not found: "
  "[warn] whether the SSH signer "
  "[warn] SSH signer not checked: "
  "SSH signing mechanism not deployed yet"
  "[warn] whether $sg_file exists"
)
# sg_expect LABEL WANT [EXPECT...] [! ABSENT...] — doctor prints the line WANT (and every
# EXPECT, in doctor_expect's form) and no signer line of another kind.
sg_expect() {
  local label="$1" want="$2" kind absent=() present=()
  shift 2
  while [[ $# -gt 0 && "$1" != '!' ]]; do present+=("$1"); shift; done
  [[ $# -eq 0 ]] || { shift; absent=("$@"); }
  for kind in "${sg_kinds[@]}"; do
    [[ "$want" == *"$kind"* ]] || absent+=("$kind")
  done
  doctor_expect "SSH signer ($label, #621)" sg_doctor -- "$want" ${present[@]+"${present[@]}"} ! "${absent[@]}"
}
sg_tail="(gpg.ssh.program in $sg_file)"
sg_fails="a commit or tag that asks for signing (commit.gpgsign=true, -S) fails"
#     SG-a) an executable file -> ok; doctor did not run it.
sg_point "$sg_bin/op-ssh-sign"
sg_expect "executable file" "[ok] SSH signer is an executable file: $sg_bin/op-ssh-sign $sg_tail"
if [[ -e "$sg_mark" ]]; then
  fail "test failed: doctor ran the SSH signer (#621)"
  status=1
fi
#     SG-b) ~/ in the value -> not checked, even with an executable file
#     there: git before 2.51 runs the value as written, so doctor does not
#     expand it (no ok for a git that would fail).
# shellcheck disable=SC2088 # the value keeps ~/ as written in the file
sg_point "~/signer/op-ssh-sign"
sg_expect "a path under ~/" "[warn] SSH signer not checked: gpg.ssh.program in $sg_file starts with ~, which git 2.51 and later expand but earlier git runs as written (value not shown; the managed file sets an absolute path, and a change shows in the managed drift section)"
#     SG-c) the app is not there -> not found.
sg_point "$sg_bin/1Password.app/Contents/MacOS/op-ssh-sign"
sg_expect "app not there" "[warn] SSH signer not found: $sg_bin/1Password.app/Contents/MacOS/op-ssh-sign $sg_tail — $sg_fails until it is there; the managed file names the 1Password app's op-ssh-sign, which the software catalog does not install (docs/git-identity.md)"
#     SG-d) no execute bit, and a directory -> not an executable file.
sg_point "$sg_bin/plain"
sg_expect "no execute bit" "[warn] SSH signer is not an executable file: $sg_bin/plain $sg_tail — $sg_fails"
sg_point "$sg_bin/adir"
sg_expect "directory" "[warn] SSH signer is not an executable file: $sg_bin/adir $sg_tail — $sg_fails"
#     SG-e) a directory on the path that cannot be entered -> not checked.
if [[ "$(id -u)" != "0" ]]; then
  sg_point "$sg_bin/locked/op-ssh-sign"
  chmod 000 "$sg_bin/locked"
  sg_expect "directory not enterable" "[warn] whether the SSH signer $sg_bin/locked/op-ssh-sign exists cannot be told"
  chmod 755 "$sg_bin/locked"
fi
#     SG-f) no gpg.ssh.program -> not checked.
sg_point ""
sg_expect "no program" "[warn] SSH signer not checked: $sg_file sets no gpg.ssh.program, or one that is not an absolute path (the managed file sets an absolute one; a change shows in the managed drift section)"
#     SG-f2) git's answer counts only when it succeeds: a path it prints and
#     then fails, or that a git without a version prints, is not the signer
#     and is not shown (#767).
sg_failgit="$fixture_home/sg-failgit"
mkdir -p "$sg_failgit"
{
  printf '#!/bin/sh\ncase " $* " in *" --get gpg.ssh.program "*) echo %s; exit "$SG_RC" ;; esac\n' "$(shell_single_quote "$sg_bin/op-ssh-sign")"
  printf 'if [ "$SG_RC" = 0 ]; then echo no developer tools; exit 0; fi\nexec %s "$@"\n' "$(shell_single_quote "$(command -v git)")"
} > "$sg_failgit/git"
chmod +x "$sg_failgit/git"
sg_point "$sg_bin/op-ssh-sign"
PATH="$sg_failgit:$PATH" SG_RC=1 sg_expect "a path printed with exit 1" "[warn] SSH signer not checked: $sg_file sets no gpg.ssh.program, or one that is not an absolute path (the managed file sets an absolute one; a change shows in the managed drift section)" \
  ! "$sg_bin/op-ssh-sign"
PATH="$sg_failgit:$PATH" SG_RC=128 sg_expect "a path printed with exit 128" "[warn] SSH signer not checked: git cannot read gpg.ssh.program from $sg_file (value not shown)" \
  ! "$sg_bin/op-ssh-sign"
PATH="$sg_failgit:$PATH" SG_RC=0 sg_expect "a git that does not run" "[warn] SSH signer not checked: git is on PATH but does not run" \
  ! "$sg_bin/op-ssh-sign"
rm -rf "$sg_failgit"
#     SG-g) no deployed file -> the chezmoi apply action (in next actions too).
rm -f "$sg_file"
sg_expect "no deployed file" "[warn] SSH signing mechanism not deployed yet: $sg_file missing (git-signing module), so a commit that asks for signing does not use the SSH signer" \
  "~. SSH signing mechanism not deployed yet: $sg_file missing"
if [[ -e "$sg_mark" ]]; then
  fail "test failed: doctor ran the SSH signer (#621)"
  status=1
fi

# M) enableGitSigning=true but the git-signing module removed -> dangling warning,
#    still exit 0, and no signer line: an inactive module manages no signer.
remove_module_all "$sign_root" git-signing
if sg_out="$(HOME="$fixture_home" "$sign_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "git-signing module is inactive" <<< "$sg_out" \
    && ! grep -Fq "SSH signer" <<< "$sg_out" \
    && ! grep -Fq "SSH signing mechanism not deployed" <<< "$sg_out"; then
    ok "test passed: enableGitSigning=true with module inactive is reported as dangling"
  else
    printf '%s\n' "$sg_out" >&2
    fail "test failed: dangling enableGitSigning not reported"
    status=1
  fi
else
  printf '%s\n' "$sg_out" >&2
  fail "test failed: doctor must stay exit 0 (enableGitSigning dangling)"
  status=1
fi

# GH) GitHub HTTPS credential helper (enableGhCredentialHelper, #492). doctor
#     stays report-only / exit 0. Hermetic runs like the gitignore cases
#     below: `env -i` with PATH, HOME and GIT_CONFIG_NOSYSTEM=1, so only the
#     fixture HOME's ~/.gitconfig (a copy of dot_gitconfig, whose include
#     reads ~/.config/git/gh-credential.gitconfig) is in play. gh is the host
#     stub on PATH (doctor only looks it up); the no-gh case swaps PATH for a
#     private bin (yq, git and the other host stubs) plus a copy of the
#     system dirs without gh, and the quoting case puts a gh in a directory
#     with a space first. Repo copies: the data as is (work on, personal
#     off), work off with the module still listed, and the module removed.
gc_home="$fixture_home/gc"
gc_file="$gc_home/.config/git/gh-credential.gitconfig"
gc_root="$fixture_home/.dotfiles-ghcred"
gc_off="$fixture_home/.dotfiles-ghcred-off"
gc_nomod="$fixture_home/.dotfiles-ghcred-nomod"
copy_repo_fixture "$gc_root"
copy_repo_fixture "$gc_off"
set_capability_all "$gc_off" enableGhCredentialHelper false
copy_repo_fixture "$gc_nomod"
remove_module_all "$gc_nomod" gh-credential-helper
gc_nogh_bin="$fixture_home/gc-nogh-bin"
gc_sysbin="$fixture_home/gc-sysbin"
gc_space_bin="$fixture_home/gc space bin"
mkdir -p "$gc_home/.config/git" "$gc_nogh_bin" "$gc_sysbin" "$gc_space_bin"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
ln -sf "$(command -v yq)" "$gc_nogh_bin/yq"
ln -sf "$(command -v git)" "$gc_nogh_bin/git"
for host_tool in op herdr codex opencode brew npm; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$gc_nogh_bin/$host_tool"
done
ln -s /bin/* "$gc_sysbin/"
ln -sf /usr/bin/* "$gc_sysbin/"
rm -f "$gc_sysbin/gh"
ln -sf "$host_stub_dir/bin/gh" "$gc_space_bin/gh"
gc_nogh_path="$gc_nogh_bin:$gc_sysbin"
# gc_doctor ROOT PROFILE PATH [VAR=VALUE...] — one hermetic doctor run of
# ROOT's doctor; the extra words override GIT_CONFIG_NOSYSTEM=1 (a system
# config of the case's own through GIT_CONFIG_SYSTEM).
gc_doctor() {
  env -i PATH="$3" HOME="$gc_home" GIT_CONFIG_NOSYSTEM=1 "${@:4}" "$1/scripts/doctor.sh" "$2"
}
# gc_action_listed OUTPUT REASON STEP — REASON is a numbered entry of the
# next actions summary, followed by STEP.
gc_action_listed() {
  R="$2" S="$3" awk '
    pending { matched = ($0 == ENVIRON["S"]); done = 1; exit }
    /^\[info\] [0-9]+\. / { line = $0; sub(/^\[info\] [0-9]+\. /, "", line); if (line == ENVIRON["R"]) pending = 1 }
    END { exit (done && matched) ? 0 : 1 }' <<< "$1"
}
# gc_action_check LABEL ROOT PROFILE PATH REASON STEP — the reason as a warn
# line and as a next action followed by STEP, from one run.
gc_action_check() {
  local out rc=0
  out="$(gc_doctor "$2" "$3" "$4" 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    doctor_exit_fail "$1" "$rc" "$out"
  elif grep -Fxq -- "[warn] $5" <<< "$out" && gc_action_listed "$out" "$5" "        $6"; then
    ok "test passed: $1"
  else
    printf '%s\n' "$out" >&2
    fail "test failed: $1"
    status=1
  fi
}
gc_helper="!$host_stub_dir/bin/gh auth git-credential"
# The warn for a value-less helper entry (GH-2f, GH-2g, GH-2m).
gc_broken="[warn] GitHub HTTPS credential helper broken: a global credential helper entry for github.com (or a URL under it) has no value (\`helper\` without \`=\`), and git stops its credential lookup there with an error"
# gc_write_managed HELPER — the managed file as the template renders it:
# github.com and gist.github.com, each list reset and then HELPER.
gc_write_managed() {
  printf '[credential "https://github.com"]\n\thelper =\n\thelper = %s\n[credential "https://gist.github.com"]\n\thelper =\n\thelper = %s\n' "$1" "$1" > "$gc_file"
}
gc_write_managed "$gc_helper"
if [[ "$(PATH="$gc_nogh_path"; hash -r; command -v gh || true)" != "" ]]; then
  fail "test failed: the no-gh cases need a PATH without gh, but the system dirs copy still has one"
  status=1
fi
# GH-1) work, managed file present and in effect -> ok, with the item that
#       says the check is an approximation.
doctor_expect "gh credential helper in effect -> ok" gc_doctor "$gc_root" work "$PATH" -- \
  "[ok] GitHub HTTPS credential helper -> gh (managed $gc_file)" \
  "[info] - approximate check: doctor reads the machine-wide settings from outside any repository, so a context's local file read by an includeIf gitdir (~/.config/git/<context>.gitconfig) is not followed, and only https URLs count (docs/git-identity.md)"
# GH-1b) ... but the gh it runs is gone (moved since apply) -> action apply.
gc_write_managed "!$gc_home/moved/gh auth git-credential"
gc_action_check "gh credential helper running a gh that is gone -> action chezmoi apply" "$gc_root" work "$PATH" \
  "GitHub HTTPS credential helper in $gc_file runs a gh this user cannot run, or that is not there (value not shown); git cannot get GitHub's token from it — run chezmoi apply to render the gh on PATH now" "\$ chezmoi apply"
gc_write_managed "$gc_helper"
# GH-1c) ... with a system helper of the case's own (as osxkeychain is on
#        macOS): the managed reset clears it -> ok.
printf '[credential]\n\thelper = !/bin/echo system-helper\n' > "$gc_home/system.gitconfig"
doctor_expect "gh credential helper in effect over a system helper -> ok (the managed reset clears it)" gc_doctor "$gc_root" work "$PATH" GIT_CONFIG_NOSYSTEM=0 GIT_CONFIG_SYSTEM="$gc_home/system.gitconfig" -- \
  "[ok] GitHub HTTPS credential helper -> gh (managed $gc_file)"
# GH-1d) ... but a managed file that lost its `helper =` leaves the system
#        helper first: git asks it before gh -> warn (Codex review R4).
printf '[credential "https://github.com"]\n\thelper = %s\n' "$gc_helper" > "$gc_file"
doctor_expect "gh credential helper file without its reset, behind a system helper -> warn" gc_doctor "$gc_root" work "$PATH" GIT_CONFIG_NOSYSTEM=0 GIT_CONFIG_SYSTEM="$gc_home/system.gitconfig" -- \
  "[warn] GitHub HTTPS credential helper is not the managed gh helper in $gc_file (git asks another helper first: a later setting clears the list, or the file lost its reset or its helper for https://github.com; value not shown)" \
  ! "system-helper"
gc_write_managed "$gc_helper"
rm -f "$gc_home/system.gitconfig"
# GH-2) ... but a later GENERIC section clears the list and sets another
#       helper: git asks that one first, though a most-specific lookup still
#       answers gh (Codex review R1, PR #495) -> warn, value not shown.
printf '[credential]\n\thelper =\n\thelper = !/bin/echo other-helper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper cleared by a later generic section -> warn" gc_doctor "$gc_root" work "$PATH" -- \
  "[warn] GitHub HTTPS credential helper is not the managed gh helper in $gc_file (git asks another helper first: a later setting clears the list, or the file lost its reset or its helper for https://github.com; value not shown)" \
  ! "other-helper"
# GH-2b) a later helper WITHOUT a reset only follows gh in the list: git
#        still asks gh first -> ok.
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
printf '[credential "https://github.com/"]\n\thelper = !/bin/echo other-helper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper followed by a later helper without a reset -> ok (gh is asked first)" gc_doctor "$gc_root" work "$PATH" -- \
  "[ok] GitHub HTTPS credential helper -> gh (managed $gc_file)"
# GH-2c) a github.com section doctor does not match (a path in the URL)
#        also sets a helper -> warn: not confirmed.
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
printf '[credential "https://github.com/some-org"]\n\thelper = !/bin/echo other-helper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper with an unmatched github.com section -> warn (not confirmed)" gc_doctor "$gc_root" work "$PATH" -- \
  "[warn] GitHub HTTPS credential helper not confirmed: a global credential section whose URL may cover github.com (a path, a user, the default port, no host or a wildcard) also sets a helper, which doctor does not match (value not shown)" \
  ! "other-helper"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2d) ... the same for a wildcard host that matches github.com (`*`
#        stands for one dot-separated part, so *.com does).
printf '[credential "https://*.com"]\n\thelper = !/bin/echo other-helper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper with a wildcard section matching github.com -> warn (not confirmed)" gc_doctor "$gc_root" work "$PATH" -- \
  "[warn] GitHub HTTPS credential helper not confirmed: a global credential section whose URL may cover github.com (a path, a user, the default port, no host or a wildcard) also sets a helper, which doctor does not match (value not shown)" \
  ! "other-helper"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2h) a value-less `helper` for http://github.com: git matches the
#        protocol, so it does not touch https -> ok (Codex review R5).
printf '[credential "http://github.com"]\n\thelper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper with a value-less entry for http://github.com -> ok (another protocol)" gc_doctor "$gc_root" work "$PATH" -- \
  "[ok] GitHub HTTPS credential helper -> gh (managed $gc_file)"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2i) a later partial URL without a protocol (`github.com`) matches
#        https too: it clears the list and sets another helper -> warn
#        (Codex review R6).
printf '[credential "github.com"]\n\thelper =\n\thelper = !/bin/echo other-helper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper cleared by a later github.com section without a protocol -> warn" gc_doctor "$gc_root" work "$PATH" -- \
  "[warn] GitHub HTTPS credential helper is not the managed gh helper in $gc_file (git asks another helper first: a later setting clears the list, or the file lost its reset or its helper for https://github.com; value not shown)" \
  ! "other-helper"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2j) a later https URL without a host (`https://`) covers every https
#        URL: it clears the list and sets another helper -> warn (Codex
#        review R7).
printf '[credential "https://"]\n\thelper =\n\thelper = !/bin/echo other-helper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper cleared by a later https:// section without a host -> warn" gc_doctor "$gc_root" work "$PATH" -- \
  "[warn] GitHub HTTPS credential helper is not the managed gh helper in $gc_file (git asks another helper first: a later setting clears the list, or the file lost its reset or its helper for https://github.com; value not shown)" \
  ! "other-helper"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2k) a later https URL with a path but no host applies to that path on
#        every host, github.com included -> warn: not confirmed (Codex
#        review R8).
printf '[credential "https:///some-org/repo.git"]\n\thelper =\n\thelper = !/bin/echo other-helper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper with a later host-less path section -> warn (not confirmed)" gc_doctor "$gc_root" work "$PATH" -- \
  "[warn] GitHub HTTPS credential helper not confirmed: a global credential section whose URL may cover github.com (a path, a user, the default port, no host or a wildcard) also sets a helper, which doctor does not match (value not shown)" \
  ! "other-helper"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2l) a value-less `helper` for github.com on ANOTHER port: that URL is
#        never https://github.com, so git's lookup is fine -> ok, not broken
#        (Codex review R8).
printf '[credential "https://github.com:8443"]\n\thelper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper with a value-less entry for github.com on another port -> ok (another URL)" gc_doctor "$gc_root" work "$PATH" -- \
  "[ok] GitHub HTTPS credential helper -> gh (managed $gc_file)"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2m) ... but the default port written another way (`:0443`; git drops
#        the leading zeros) is github.com itself: its value-less `helper`
#        stops git's lookup -> warn (broken) (Codex review R9).
printf '[credential "https://github.com:0443"]\n\thelper\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper with a value-less entry for github.com:0443 (the default port) -> warn (broken)" gc_doctor "$gc_root" work "$PATH" -- "$gc_broken"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2e) ... but the same path section BEFORE the include (as a context
#        identity file would carry it) is cleared by the managed reset, which
#        every github.com URL sees -> ok (Codex review R2).
{ printf '[credential "https://github.com/some-org"]\n\thelper = !/bin/echo other-helper\n'; cat "$DOTFILES_ROOT/dot_gitconfig"; } > "$gc_home/.gitconfig"
doctor_expect "gh credential helper with an unmatched github.com section before the managed reset -> ok" gc_doctor "$gc_root" work "$PATH" -- \
  "[ok] GitHub HTTPS credential helper -> gh (managed $gc_file)"
# GH-2f) a generic `helper` with no value at all, even before the include: git
#        stops its credential lookup with an error -> warn, not a reset.
{ printf '[credential]\n\thelper\n'; cat "$DOTFILES_ROOT/dot_gitconfig"; } > "$gc_home/.gitconfig"
doctor_expect "gh credential helper with a value-less helper entry -> warn (broken, not a reset)" gc_doctor "$gc_root" work "$PATH" -- "$gc_broken"
# GH-2g) ... the same in a path section doctor does not match, before the
#        include: the managed reset clears the section's mark, not the error
#        git hits for that path -> warn (Codex review R3).
{ printf '[credential "https://github.com/some-org"]\n\thelper\n'; cat "$DOTFILES_ROOT/dot_gitconfig"; } > "$gc_home/.gitconfig"
doctor_expect "gh credential helper with a value-less entry in a path section before the managed reset -> warn (broken)" gc_doctor "$gc_root" work "$PATH" -- "$gc_broken"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2n) what another host's entries say is theirs (#787): a second line of a
#        value that looks like github.com's reset, and an invalid byte in a URL.
printf '[credential "https://example.invalid"]\n\thelper = "x\\ncredential.https://github.com.helper "\n[credential "https://ex\377mple.invalid"]\n\thelper = x\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper beside a value of two lines and an invalid byte in a URL -> ok" gc_doctor "$gc_root" work "$PATH" LC_ALL=en_US.UTF-8 -- \
  "[ok] GitHub HTTPS credential helper -> gh (managed $gc_file)" "~[info] == next actions ("
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
# GH-2z) a configuration git cannot read answers nothing: not checked, not
#        another helper's fault (#767).
printf '[core\n' >> "$gc_home/.gitconfig"
doctor_expect "gh credential helper with a configuration git cannot read -> not checked" gc_doctor "$gc_root" work "$PATH" -- \
  "[warn] GitHub HTTPS credential helper not checked: git does not read all of its configuration (see the Git action)" \
  ! "is not the managed gh helper" "GitHub HTTPS credential helper -> gh"
cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
#        So are a question that fails though the rest is read, whatever it
#        printed, and a managed file git may not read, here one no include
#        names. The ways into the file are shut in turn: not there for
#        certain is neither "missing" nor "not managed" (work, off). An exit
#        1 is "no such entry", and what was printed with it no entry.
gc_failgit="$fixture_home/gc-failgit"
mkdir -p "$gc_failgit"
{
  printf '#!/bin/sh\nhelper="$(%s config --file %s --get-urlmatch credential.helper https://github.com)"\n' \
    "$(shell_single_quote "$(command -v git)")" "$(shell_single_quote "$gc_file")"
  printf 'case "$GC_FAIL $* " in\n  "--get-regexp "*" --get-regexp "*) printf "credential.helper \\ncredential.helper %%s\\n" "$helper"; exit "$GC_RC" ;;\n'
  printf '  "--get-urlmatch "*" --get-urlmatch "*) printf "%%s\\n" "$helper"; exit "$GC_RC" ;;\nesac\n'
  printf 'exec %s "$@"\n' "$(shell_single_quote "$(command -v git)")"
} > "$gc_failgit/git"
chmod +x "$gc_failgit/git"
gc_unread="[warn] GitHub HTTPS credential helper not checked: git cannot read $gc_file, or list the helpers it is set to ask"
for gc_fail in --get-regexp --get-urlmatch; do
  doctor_expect "gh credential helper that git fails to give ($gc_fail) -> not checked" gc_doctor "$gc_root" work "$gc_failgit:$PATH" GC_FAIL="$gc_fail" GC_RC=128 -- \
    "$gc_unread" ! "is not the managed gh helper" "GitHub HTTPS credential helper -> gh"
  doctor_expect "gh credential helper that git does not find ($gc_fail) -> not the managed one" gc_doctor "$gc_root" work "$gc_failgit:$PATH" GC_FAIL="$gc_fail" GC_RC=1 -- \
    "~[warn] GitHub HTTPS credential helper is not the managed gh helper in $gc_file (" ! "GitHub HTTPS credential helper -> gh" "GitHub HTTPS credential helper not checked"
done
if [[ "$(id -u)" != "0" ]]; then # root reads it anyway
  : > "$gc_home/.gitconfig"
  chmod 000 "$gc_file"
  doctor_expect "gh credential helper in a file git may not read, not included -> not checked" gc_doctor "$gc_root" work "$PATH" -- \
    "$gc_unread" ! "is not the managed gh helper" "GitHub HTTPS credential helper -> gh"
  chmod 600 "$gc_file"
  chmod 000 "${gc_file%/*}"
  doctor_expect "gh credential helper in a directory that cannot be entered -> not checked" gc_doctor "$gc_root" work "$PATH" -- \
    "[warn] whether $gc_file exists cannot be told, so the GitHub HTTPS credential helper is not checked" \
    ! "GitHub HTTPS credential helper not managed"
  doctor_expect "gh credential helper off, in a directory that cannot be entered -> not checked" gc_doctor "$DOTFILES_ROOT" personal "$PATH" -- \
    "[warn] enableGhCredentialHelper=false but whether $gc_file lingers cannot be told" \
    ! "GitHub HTTPS credential helper not managed"
  chmod 700 "${gc_file%/*}"
  cp "$DOTFILES_ROOT/dot_gitconfig" "$gc_home/.gitconfig"
fi
rm -rf "$gc_failgit"
# GH-3) file missing, gh on PATH -> action: chezmoi apply renders it. A
#       directory there is not missing.
rm -f "$gc_file"
mkdir "$gc_file"
doctor_expect "gh credential helper with a directory for its file -> not checked, not missing" gc_doctor "$gc_root" work "$PATH" -- \
  "[warn] GitHub HTTPS credential helper not checked: $gc_file is not a regular file" ! "$gc_file missing" "GitHub HTTPS credential helper -> gh"
rmdir "$gc_file"
gc_action_check "gh credential helper missing with gh on PATH -> action chezmoi apply" "$gc_root" work "$PATH" \
  "GitHub HTTPS credential helper not managed yet: $gc_file missing (gh-credential-helper module)" "\$ chezmoi apply"
# GH-4) file missing, no gh on PATH -> warn (the render stays empty).
doctor_expect "gh credential helper missing without gh -> warn" gc_doctor "$gc_root" work "$gc_nogh_path" -- \
  "[warn] gh not on PATH: GitHub HTTPS uses the system credential helper (once gh is installed, chezmoi apply renders the managed one)"
# GH-5) file missing, gh at a path with a space -> warn (not ready, path not shown).
doctor_expect "gh credential helper missing with gh at a path that needs quoting -> warn" gc_doctor "$gc_root" work "$gc_space_bin:$gc_nogh_path" -- \
  "[warn] gh is on PATH at a path the managed helper line cannot carry unquoted (value not shown); GitHub HTTPS uses the system credential helper" \
  ! "$gc_space_bin"
# GH-6) capability on, module removed -> dangling warn.
doctor_expect "enableGhCredentialHelper=true with the module inactive -> dangling warn" gc_doctor "$gc_nomod" work "$PATH" -- \
  "[warn] enableGhCredentialHelper=true but the gh-credential-helper module is inactive for this profile (GitHub HTTPS credential helper not managed — dangling capability)"
# GH-7) personal (off, module not listed), no file -> ok.
doctor_expect "gh credential helper off without a file -> ok" gc_doctor "$gc_root" personal "$PATH" -- \
  "[ok] GitHub HTTPS credential helper not managed (enableGhCredentialHelper=false)"
# GH-8) ... with a file left by another profile -> action: remove it by hand.
gc_write_managed "$gc_helper"
gc_action_check "gh credential helper off with a file left by another profile -> action rm" "$gc_root" personal "$PATH" \
  "enableGhCredentialHelper=false but $gc_file lingers, left by another profile; the managed ~/.gitconfig includes it, so where git reads that, a helper it sets stays in effect (not checked), and this profile does not manage the file, so chezmoi apply will NOT remove it; remove it by hand" \
  "\$ rm -i $(shell_quote_safe "$gc_file")"
# GH-9) work turned off with the module still listed -> action: apply prunes it.
gc_action_check "gh credential helper off with the module listed and the file present -> action chezmoi apply" "$gc_off" work "$PATH" \
  "enableGhCredentialHelper=false but $gc_file lingers; the managed ~/.gitconfig includes it, so where git reads that, a helper it sets stays in effect (not checked) — run chezmoi apply to prune it" "\$ chezmoi apply"
# GH-10) ... with something else in its place, whatever the profile: it is
#        left over, and whether git takes a helper from it is not said (#767).
rm -f "$gc_file"
mkdir "$gc_file"
gc_other="enableGhCredentialHelper=false but $gc_file lingers, and it is not a regular file doctor can reach (a directory, or a link that leads nowhere?), so whether git takes a helper from it is not checked"
gc_action_check "gh credential helper off with a directory for its file, not listed -> action: look and remove" "$gc_root" personal "$PATH" \
  "$gc_other" "\$ ls -ld $(shell_quote_safe "$gc_file")   # then remove it by hand"
rmdir "$gc_file"
ln -s "$gc_home/gone" "$gc_file"
gc_action_check "gh credential helper off with a dangling link for its file, listed -> action: look and remove" "$gc_off" work "$PATH" \
  "$gc_other" "\$ ls -ld $(shell_quote_safe "$gc_file")   # then remove it by hand"
rm -f "$gc_file"
rm -rf "${gc_home:?}" "${gc_nogh_bin:?}" "${gc_sysbin:?}" "${gc_space_bin:?}"

fi # end of part 1

# ---- part 2 of 6 (TEST_DOCTOR_PART=2): from the global gitignore cases
# (GI) to the CI runner VM cases (CV) ----
if doctor_part 2; then

# Global gitignore report (git-ignore module, #248). doctor stays report-only
# / exit 0 and must tell apart: managed file in effect (ok), missing
# (action naming mkdir + apply), redirected by core.excludesFile in the
# global scope, in the SYSTEM scope only, or by XDG_CONFIG_HOME (git reads
# another file; the value is not shown),
# an explicitly EMPTY core.excludesFile (git reads no global excludes file:
# not "unset"), an unreadable config (unknown, not ok), drifted (a managed
# pattern line removed -> action), and the module-inactive profile (work).
# Every run is hermetic: `env -i` with only PATH, HOME and the git variables
# the case needs — GIT_CONFIG_NOSYSTEM=1 by default, GIT_CONFIG_SYSTEM
# pointing at a fixture file for the system-only case — so the developer
# shell's GIT_CONFIG_GLOBAL / XDG_CONFIG_HOME and the host's system
# gitconfig cannot leak in (Codex review).
gi_home="$fixture_home/gi"
gi_managed="$gi_home/.config/git/ignore"
gi_other="$gi_home/elsewhere/ignore"
# gi_doctor PROFILE [VAR=value...] — one hermetic doctor run; extra env words
# for it, GIT_CONFIG_NOSYSTEM=1 when none are given.
gi_doctor() {
  local profile="$1"
  shift
  [[ $# -gt 0 ]] || set -- GIT_CONFIG_NOSYSTEM=1
  env -i PATH="$PATH" HOME="$gi_home" "$@" "$SCRIPT_DIR/doctor.sh" "$profile"
}
# gi_check PROFILE EXPECT_LINE LABEL [VAR=value...] — doctor_expect on one
# gi_doctor run.
gi_check() {
  doctor_expect "global gitignore $3" gi_doctor "$1" "${@:4}" -- "$2"
}
rm -rf "$gi_home"
mkdir -p "$gi_home/.config/git"
# GI-1) managed file present and read by git -> ok.
cp "$DOTFILES_ROOT/private_dot_config/git/ignore" "$gi_managed"
gi_check personal "[ok] global gitignore: managed $gi_managed is what git reads; excludes .agent-packets/, .agent-session-progress/ and **/.claude/settings.local.json in every repo" "managed file in effect -> ok"
# GI-2) missing -> action (its apply step, %q-escaped like the identity
#       reset): the warn line and the step, from one run.
rm -f "$gi_managed"
if out="$(env -i PATH="$PATH" HOME="$gi_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/doctor.sh" personal 2>&1)" \
  && grep -Fxq -- "[warn] global gitignore missing: $gi_managed (git-ignore module) — agent local-only files (.agent-packets/, .agent-session-progress/, .claude/settings.local.json) are excluded only where a repo's own .gitignore says so" <<< "$out" \
  && grep -Fxq -- "        \$ chezmoi apply $(shell_quote_safe "$gi_managed")" <<< "$out"; then
  ok "test passed: global gitignore missing -> action, and the apply step %q-escaped"
else
  printf '%s\n' "${out:-<no output>}" >&2
  fail "test failed: global gitignore missing -> expected the action line and the apply step"
  status=1
fi
# GI-3) present but core.excludesFile points elsewhere -> git reads the other file.
cp "$DOTFILES_ROOT/private_dot_config/git/ignore" "$gi_managed"
mkdir -p "$gi_home/elsewhere"
: > "$gi_other"
gi_redirect="[warn] global gitignore: git reads another file, not the managed $gi_managed (core.excludesFile in the global or system config, value not shown, or XDG_CONFIG_HOME, redirects it) — the managed agent local-only patterns are not in effect"
printf '[core]\n\texcludesFile = %s\n' "$gi_other" > "$gi_home/.gitconfig"
gi_check personal "$gi_redirect" "redirected by core.excludesFile (global) -> warn"
# GI-3b) the same key in the SYSTEM scope only: git honours it, so a
#        --global-only lookup would wrongly report the managed file as in
#        effect (Codex must). GIT_CONFIG_SYSTEM stands in for the host file.
rm -f "$gi_home/.gitconfig"
printf '[core]\n\texcludesFile = %s\n' "$gi_other" > "$gi_home/system.gitconfig"
gi_check personal "$gi_redirect" "redirected by core.excludesFile (system scope only) -> warn" GIT_CONFIG_SYSTEM="$gi_home/system.gitconfig"
# GI-3c) ... but GIT_CONFIG_NOSYSTEM=1 makes git skip the system scope, and
#        so must the lookup (git config --system does not honour it itself).
gi_check personal "[ok] global gitignore: managed $gi_managed is what git reads; excludes .agent-packets/, .agent-session-progress/ and **/.claude/settings.local.json in every repo" "system-scope value is ignored under GIT_CONFIG_NOSYSTEM=1 -> ok" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_SYSTEM="$gi_home/system.gitconfig"
rm -f "$gi_home/system.gitconfig"
# GI-3c2) A ~/.gitconfig without the key, and the key in ~/.config/git/config:
#         git reads both files, while `git config --global --get` reads the
#         first alone (#767). The two keys of the Git section and
#         core.hooksPath are read the same way.
printf '[alias]\n\tst = status\n' > "$gi_home/.gitconfig"
printf '[core]\n\texcludesFile = %s\n\thooksPath = /elsewhere/hooks\n[user]\n\tuseConfigOnly = true\n[transfer]\n\tcredentialsInUrl = die\n' "$gi_other" > "$gi_home/.config/git/config"
doctor_expect "keys set only in ~/.config/git/config, next to a ~/.gitconfig, are the ones git reads" gi_doctor personal -- \
  "$gi_redirect" "[ok] user.useConfigOnly=true" "[ok] transfer.credentialsInUrl=die" \
  "[warn] global core.hooksPath is empty or points somewhere else (value not shown); the managed gates are NOT on the commit path"
# GI-3c3) A syntax error in one of the two files fails every question git is
#         asked, also about a key the other file sets (#767): one action, and
#         each answer it takes away is "not checked", never "not set" (personal,
#         gates on) or "not wired" (work, gates off).
printf '[user]\n\tuseConfigOnly = true\n' > "$gi_home/.gitconfig"
printf '[core\n' > "$gi_home/.config/git/config"
gi_unread="[warn] git cannot read its global or system configuration (a syntax error, or no permission), so most git commands fail; user.useConfigOnly, transfer.credentialsInUrl, the credential helper, core.excludesFile and core.hooksPath are not checked"
gi_unread_step="        \$ env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_CONFIG git -C / config --includes --list > /dev/null   # names the file, and the line when it is a syntax error"
gi_ok="[ok] global gitignore: managed $gi_managed is what git reads; excludes .agent-packets/, .agent-session-progress/ and **/.claude/settings.local.json in every repo"
#         The deploy that is not there does not say "the wiring is also
#         incomplete" beside a wiring that was not looked at.
gi_deploy_unknown="[warn] agent-tools deploy incomplete, or without the owner-execute bit, in $gi_home/.claude/agent-tools/scripts, and whether git commit reaches the gates now is not checked (see above): commits may run the gates, pass without them or be blocked"
#         Nor is a sound identity file, or a repository, to blame for it.
mkdir -p "$gi_home/.config/git-hook-gates"
printf '[user]\n\tname = x\n\temail = x@example.invalid\n' > "$gi_home/.config/git/work.gitconfig"
doctor_expect "a configuration git cannot read is not checked, with the gates on" gi_doctor personal -- \
  "$gi_unread" "$gi_unread_step" "~[ok] git: git version " \
  "[info] - identity file exists: $gi_home/.config/git/work.gitconfig (completeness not checked: git does not read all of its configuration (see the Git action))" \
  "[warn] remote URLs not scanned: git does not read all of its configuration (see the Git action)" \
  "[warn] global core.hooksPath not checked: git does not read all of its configuration (see the Git action)" \
  "[warn] global gitignore: whether the managed $gi_managed is in effect is not checked: git does not read all of its configuration (see the Git action)" \
  "$gi_deploy_unknown" \
  ! "user.useConfigOnly is not true" "user.useConfigOnly=true" "transfer.credentialsInUrl is not die" "global core.hooksPath is not set" "global core.hooksPath is empty" "the wiring is also incomplete" "$gi_ok" \
  "git cannot parse it" "the remote config of repo=" "scanned repositories" "no credential-like userinfo"
doctor_expect "a configuration git cannot read is not checked, with the gates off" gi_doctor work -- \
  "$gi_unread" "$gi_unread_step" \
  "[warn] enableGitHookGates=false but whether gate wiring lingers is not checked: git does not read all of its configuration (see the Git action)" \
  ! "git hook gates not wired"
rm -f "$gi_home/.gitconfig" "$gi_home/.config/git/config"
if [[ "$(id -u)" != "0" ]]; then # root enters it anyway
  # A file git may not read: git goes on without it, with no message and exit
  # 0, so none of what it could set is "not set" (#767; the ways a file is
  # shut are test-doctor-states.sh's).
  printf '[user]\n\tuseConfigOnly = true\n[core]\n\thooksPath = %s\n' "$gi_home/.config/git-hook-gates/hooks" > "$gi_home/.gitconfig"
  chmod 000 "$gi_home/.gitconfig"
  gi_shut="[warn] git may not read $gi_home/.gitconfig and goes on without it, with no message, so what it sets is not in effect; user.useConfigOnly, transfer.credentialsInUrl, the credential helper, core.excludesFile and core.hooksPath are not checked"
  gi_shut_step="        \$ ls -ld $(shell_quote_safe "$gi_home/.gitconfig")   # give this user read permission on it, and search permission on the directories above it"
  gi_shut_why="git does not read all of its configuration (see the Git action)"
  #         git goes on without that file, so an identity file it then fails
  #         to read is broken itself.
  printf '[user\n' > "$gi_home/.config/git/work.gitconfig"
  doctor_expect "a ~/.gitconfig git may not read is not checked, with the gates on" gi_doctor personal -- \
    "[warn] identity file exists but git cannot parse it: $gi_home/.config/git/work.gitconfig (syntax error?) — commits under $gi_home/src/work fail until it is fixed" \
    "$gi_shut" "$gi_shut_step" "[warn] global core.hooksPath not checked: $gi_shut_why" \
    "[warn] global gitignore: whether the managed $gi_managed is in effect is not checked: $gi_shut_why" "$gi_deploy_unknown" \
    ! "user.useConfigOnly is not true" "transfer.credentialsInUrl is not die" "global core.hooksPath is not set" "the wiring is also incomplete" "$gi_ok"
  doctor_expect "a ~/.gitconfig git may not read is not checked, with the gates off" gi_doctor work -- \
    "$gi_shut" "[warn] enableGitHookGates=false but whether gate wiring lingers is not checked: $gi_shut_why" ! "git hook gates not wired"
  rm -f "$gi_home/.gitconfig"
  mkdir "$gi_home/.config/git-hook-gates/hooks"
  chmod 000 "$gi_home/.config/git-hook-gates/hooks"
  doctor_expect "a shim directory that cannot be entered is not checked, with the gates off" gi_doctor work -- \
    "[warn] enableGitHookGates=false but whether gate wiring lingers is not checked: whether $gi_home/.config/git-hook-gates/hooks holds a shim cannot be told" \
    ! "git hook gates not wired" "git cannot read its global"
  chmod 700 "$gi_home/.config/git-hook-gates/hooks"
fi
# GI-3c3b) Each answer counts only when its own question succeeds: a git that
#          reads the listing and fails one key (128, whatever it printed) is
#          not checked there, never "not true", "not set" or partial; and one
#          that does not run answers nothing (#767).
gi_failgit="$gi_home/failgit"
mkdir -p "$gi_failgit"
printf '#!/bin/sh\ncase " $* " in *"${GI_GIT_FAIL- --get }"*) echo gi-partial-answer; exit "${GI_GIT_RC:-128}" ;; esac\nexec %s "$@"\n' \
  "$(shell_single_quote "$(command -v git)")" > "$gi_failgit/git"
chmod +x "$gi_failgit/git"
printf '[user]\n\tname = x\n\temail = x@example.invalid\n' > "$gi_home/.config/git/work.gitconfig"
doctor_expect "a key git fails to read is not checked" gi_doctor personal PATH="$gi_failgit:$PATH" GIT_CONFIG_NOSYSTEM=1 -- \
  "[warn] user.useConfigOnly not checked: git cannot read its value" \
  "[warn] transfer.credentialsInUrl not checked: git cannot read its value" \
  "[warn] global gitignore: whether the managed $gi_managed is in effect is not checked: git cannot read core.excludesFile (no value, or a ~user that is not there)" \
  "[warn] global core.hooksPath not checked: git cannot read it (no value, or a ~user that is not there), and stops with an error where it looks for a hook" \
  "[ok] identity file exists: $gi_home/.config/git/work.gitconfig" \
  ! "user.useConfigOnly is not true" "transfer.credentialsInUrl is not die" "global core.hooksPath is not set" "identity file is partial" "gi-partial-answer" "$gi_ok"
#          An exit 0 with words that are no version is not git either.
for gi_rc in 1 0; do
  doctor_expect "a git that does not run answers nothing (exit $gi_rc)" gi_doctor personal PATH="$gi_failgit:$PATH" GIT_CONFIG_NOSYSTEM=1 GI_GIT_FAIL= GI_GIT_RC="$gi_rc" -- \
    "[warn] git on PATH but not runnable (macOS: xcode-select --install); its configuration is not checked" \
    "[warn] global core.hooksPath not checked: git is on PATH but does not run" \
    "[warn] global gitignore: whether the managed $gi_managed is in effect is not checked: git is on PATH but does not run" \
    "[info] - identity file exists: $gi_home/.config/git/work.gitconfig (completeness not checked: git is on PATH but does not run)" \
    "[warn] remote URLs not scanned: git is on PATH but does not run" \
    ! "[ok] git:" "user.useConfigOnly" "global core.hooksPath is not set" "git cannot parse it" "gi-partial-answer" "$gi_ok" \
    "scanned repositories" "no credential-like userinfo"
done
rm -rf "$gi_failgit"
#          A relative path in a variable names another file in each directory
#          git runs in: no one answer. So does a relative value, which git
#          takes from each repository: run from the home it names the managed
#          files there, and is still not them.
doctor_expect "a relative XDG_CONFIG_HOME is not checked" gi_doctor personal GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME=.config -- \
  "[warn] XDG_CONFIG_HOME is a relative path, so which file git reads depends on the directory it runs in; user.useConfigOnly, transfer.credentialsInUrl, the credential helper, core.excludesFile and core.hooksPath are not checked" \
  "        set XDG_CONFIG_HOME to an absolute path, or unset it" \
  "[warn] global core.hooksPath not checked: git does not read all of its configuration (see the Git action)" \
  ! "user.useConfigOnly is not true" "global core.hooksPath is not set" "$gi_ok"
gi_doctor_at_home() (cd "$gi_home" && gi_doctor "$@")
mkdir -p "$gi_home/.config/git-hook-gates/hooks"
printf '[core]\n\thooksPath = .config/git-hook-gates/hooks\n\texcludesFile = .config/git/ignore\n' > "$gi_home/.gitconfig"
doctor_expect "relative core.hooksPath and core.excludesFile are not the managed files, run from the home" gi_doctor_at_home personal -- \
  "[warn] global core.hooksPath is empty or points somewhere else (value not shown); the managed gates are NOT on the commit path" \
  "$gi_redirect" ! "global core.hooksPath -> managed" "$gi_ok"
rm -f "$gi_home/.gitconfig"
if [[ "$(id -u)" != "0" ]]; then # root enters them anyway
  #        Directories that cannot be entered: what is in them is neither
  #        missing nor unused.
  mkdir -p "$gi_home/.config/git-profile" "$gi_home/src/client"
  chmod 000 "$gi_home/src"
  doctor_expect "a project root in a directory that cannot be entered is not an unused context" gi_doctor personal -- \
    "[warn] identity file missing: $gi_home/.config/git/client.gitconfig, and whether the project root $gi_home/src/client exists cannot be told" \
    ! "context unused"
  chmod 700 "$gi_home/src"
  chmod 000 "$gi_home/.config/git" "$gi_home/.config/git-profile" "$gi_home/.config/git-hook-gates/hooks"
  doctor_expect "files in directories that cannot be entered are not called missing" gi_doctor personal -- \
    "[warn] global gitignore: whether the managed $gi_managed exists cannot be told" \
    "[warn] whether the identity reset file $gi_home/.config/git-profile/identity-reset.gitconfig exists cannot be told, so neither can whether the fail-closed boundary of #202 is in place" \
    "[warn] whether the identity file $gi_home/.config/git/work.gitconfig exists cannot be told" \
    "[warn] whether the identity file $gi_home/.config/git/client.gitconfig exists cannot be told" \
    "~[warn] shim that cannot be read, or cannot be told to be there, so whether it is still the managed one is unknown: " \
    ! "global gitignore missing" "identity reset file missing" "identity file missing" "context unused" "shim missing"
  chmod 700 "$gi_home/.config/git" "$gi_home/.config/git-profile" "$gi_home/.config/git-hook-gates/hooks"
  rm -rf "$gi_home/.config/git-profile" "$gi_home/src"
  chmod 000 "$gi_managed"
  doctor_expect "a managed gitignore that cannot be read is not checked" gi_doctor personal -- \
    "[warn] global gitignore: $gi_managed cannot be read, so its patterns are not checked, and git skips it too" \
    ! "$gi_ok" "global gitignore: $gi_managed lacks"
  chmod 600 "$gi_managed"
fi
#          A directory or a device in the place of each file is not a missing
#          one either (a device that ends at once: a pipe would hang a doctor
#          that reads it).
rm -f "$gi_home/.config/git/work.gitconfig"
mv "$gi_managed" "$gi_home/ignore-kept"
gi_reset="$gi_home/.config/git-profile/identity-reset.gitconfig"
mkdir -p "${gi_reset%/*}" "$gi_home/src/work"
for gi_kind in directory device; do
  for gi_path in "$gi_managed" "$gi_home/.config/git/work.gitconfig" "$gi_reset"; do
    if [[ "$gi_kind" == directory ]]; then mkdir "$gi_path"; else ln -s /dev/null "$gi_path"; fi
  done
  doctor_expect "a $gi_kind where a file belongs is not called missing" gi_doctor personal GIT_CONFIG_NOSYSTEM=1 -- \
    "[warn] global gitignore: $gi_managed is not a regular file, so the managed patterns are not in it" \
    "[warn] identity reset is not a regular file: $gi_reset — whether the fail-closed boundary of #202 is in place is not checked" \
    "[warn] identity file is not a regular file: $gi_home/.config/git/work.gitconfig — which identity commits under $gi_home/src/work get is not checked" \
    "        \$ ls -ld $(shell_quote_safe "$gi_managed")   # move what is there out of the way first" \
    "        \$ ls -ld $(shell_quote_safe "$gi_reset")   # move what is there out of the way first" \
    "        \$ ls -ld $(shell_quote_safe "$gi_home/.config/git/work.gitconfig")   # move what is there out of the way, then create the file if the context is used (local-only, never managed; docs/git-identity.md)" \
    ! "global gitignore missing" "identity reset file missing" "identity file missing: $gi_home/.config/git/work" "context unused, identity file not configured: work" "$gi_ok"
  rm -rf "$gi_managed" "$gi_home/.config/git/work.gitconfig" "$gi_reset"
done
rm -rf "$gi_home/.config/git-profile" "$gi_home/src"
mv "$gi_home/ignore-kept" "$gi_managed"
rm -rf "$gi_home/.config/git-hook-gates"
# GI-3c4) core.hooksPath set to "" runs no hook of any repository, and with
#         no value git stops at the first hook: neither is "not set" (#767).
printf '[core]\n\thooksPath =\n' > "$gi_home/.gitconfig"
doctor_expect "an empty core.hooksPath is not an unset one" gi_doctor personal -- \
  "[warn] global core.hooksPath is empty or points somewhere else (value not shown); the managed gates are NOT on the commit path" \
  ! "global core.hooksPath is not set"
printf '[core]\n\thooksPath\n' > "$gi_home/.gitconfig"
gi_novalue="git cannot read it (no value, or a ~user that is not there), and stops with an error where it looks for a hook"
doctor_expect "a core.hooksPath without a value is not checked, with the gates on" gi_doctor personal -- \
  "[warn] global core.hooksPath not checked: $gi_novalue" "$gi_deploy_unknown" \
  ! "global core.hooksPath is not set" "the wiring is also incomplete"
doctor_expect "a core.hooksPath without a value is not checked, with the gates off" gi_doctor work -- \
  "[warn] enableGitHookGates=false but whether gate wiring lingers is not checked: git cannot read core.hooksPath (no value, or a ~user that is not there)" \
  ! "git hook gates not wired"
# GI-3c5) A URL set as core.excludesFile by mistake is not shown: it can
#         carry a credential (Codex review on PR #776).
gi_url_canary="gi-url-canary-7f3a"
printf '[core]\n\texcludesFile = https://user:%s@example.invalid/x\n' "$gi_url_canary" > "$gi_home/.gitconfig"
doctor_expect "a URL in core.excludesFile is not shown" gi_doctor personal -- "$gi_redirect" ! "$gi_url_canary"
# GI-3c6) A value with a newline at its end is another value, also where the
#         rest of it is the managed path (#787).
printf '[core]\n\texcludesFile = "%s\\n"\n\thooksPath = "%s\\n"\n[transfer]\n\tcredentialsInUrl = "die\\n"\n' \
  "$gi_managed" "$gi_home/.config/git-hook-gates/hooks" > "$gi_home/.gitconfig"
doctor_expect "values with a newline at their end are not the managed ones" gi_doctor personal -- \
  "$gi_redirect" "[warn] transfer.credentialsInUrl is not die" \
  "[warn] global core.hooksPath is empty or points somewhere else (value not shown); the managed gates are NOT on the commit path" \
  ! "$gi_ok" "global core.hooksPath -> managed" "transfer.credentialsInUrl=die"
rm -f "$gi_home/.gitconfig"
# GI-3c7) git waits without end for a pipe in place of ~/.gitconfig, whatever
#         it is asked, so it is not asked (#787). One that is included is found
#         by the deadline, 2 seconds in this copy. The report goes on to its
#         last section, and what git would have told is not checked.
gi_wait_root="$fixture_home/gi-wait"
copy_repo_fixture "$gi_wait_root"
sed 's/^git_deadline_seconds=10$/git_deadline_seconds=2/' "$SCRIPT_DIR/lib-policy.sh" > "$gi_wait_root/scripts/lib-policy.sh"
if cmp -s "$gi_wait_root/scripts/lib-policy.sh" "$SCRIPT_DIR/lib-policy.sh"; then
  fail "test failed: GI-3c7 fixture: git_deadline_seconds not found in lib-policy.sh"
  status=1
fi
gi_wait_doctor() { ends_within 300 env -i PATH="$PATH" HOME="$gi_home" GIT_CONFIG_NOSYSTEM=1 "$gi_wait_root/scripts/doctor.sh" personal; }
gi_wait_keys="user.useConfigOnly, transfer.credentialsInUrl, the credential helper, core.excludesFile and core.hooksPath are not checked"
gi_wait_lines=(
  "[info] - identity file exists: $gi_home/.config/git/work.gitconfig (completeness not checked: git does not read all of its configuration (see the Git action))"
  "[warn] remote URLs not scanned: git does not read all of its configuration (see the Git action)"
  "[warn] global core.hooksPath not checked: git does not read all of its configuration (see the Git action)"
  "[warn] global gitignore: whether the managed $gi_managed is in effect is not checked: git does not read all of its configuration (see the Git action)"
  "~[info] == next actions ("
  ! "user.useConfigOnly is not true" "global core.hooksPath is not set" "git cannot parse it" "$gi_ok"
)
printf '[user]\n\tname = x\n\temail = x@example.invalid\n' > "$gi_home/.config/git/work.gitconfig"
mkfifo "$gi_home/.gitconfig"
doctor_expect "a pipe in place of ~/.gitconfig is not checked, and does not stop doctor" gi_wait_doctor -- \
  "[warn] $gi_home/.gitconfig is not a regular file, so git was not asked: when that is a pipe, every git command waits there without end; $gi_wait_keys" \
  "        \$ ls -ld $(shell_quote_safe "$gi_home/.gitconfig")   # move what is there out of the way" "${gi_wait_lines[@]}"
mv "$gi_home/.gitconfig" "$gi_home/pipe"
printf '[include]\n\tpath = pipe\n' > "$gi_home/.gitconfig"
doctor_expect "a pipe that ~/.gitconfig includes is not checked, and does not stop doctor" gi_wait_doctor -- \
  "[warn] git gave no answer about its global and system configuration within 2s and was ended: the system file, or one that is included, may be a pipe, and every git command waits there without end; $gi_wait_keys" \
  "        look at the files the global and the system configuration include (path, under [include] and [includeIf]), and move the one that is not a regular file out of the way" "${gi_wait_lines[@]}"
rm -f "$gi_home/.gitconfig" "$gi_home/pipe"
#         Without the perl that keeps the deadline nothing is asked.
sed "s|^deadline_perl=/usr/bin/perl\$|deadline_perl=/no-perl-787|" "$SCRIPT_DIR/lib-policy.sh" > "$gi_wait_root/scripts/lib-policy.sh"
gi_wait_why="git was not asked: /no-perl-787, which ends a git that waits without end, is not there"
doctor_expect "without perl neither git nor npm is asked, and doctor goes on" gi_wait_doctor -- \
  "[warn] git not checked: $gi_wait_why" "[warn] remote URLs not scanned: $gi_wait_why" "[warn] global core.hooksPath not checked: $gi_wait_why" \
  "[info] - identity file exists: $gi_home/.config/git/work.gitconfig (completeness not checked: $gi_wait_why)" \
  "[warn] npm not checked: /no-perl-787, which ends an npm that waits without end, is not there" "~[info] == next actions (" \
  ! "not runnable" "user.useConfigOnly" "git cannot parse it" "$gi_ok"
rm -rf "$gi_home/.config/git/work.gitconfig" "$gi_wait_root"
gi_check personal "$gi_ok" "GIT_CONFIG_GLOBAL=/dev/null means no file -> ok" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
# GI-3d) XDG_CONFIG_HOME moves git's default location away from ~/.config.
gi_check personal "[warn] global gitignore: git reads another file, not the managed $gi_managed (core.excludesFile in the global or system config, value not shown, or XDG_CONFIG_HOME, redirects it) — the managed agent local-only patterns are not in effect" "redirected by XDG_CONFIG_HOME -> warn" GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME="$gi_home/xdg"
# GI-3d2) ... but XDG_CONFIG_HOME naming ~/.config itself is the managed file,
#         however it is spelled: with repeated trailing slashes, or through a
#         symlink to ~/.config (-ef) — no false redirect warn (#309). doctor
#         compares only while the file exists, where -ef already matches the
#         slashed spelling, so the stripping is pinned on the helper itself.
if [[ "$(XDG_CONFIG_HOME="$gi_home/.config//" git_default_excludes_file)" == "$gi_managed" ]]; then
  ok "test passed: global gitignore XDG_CONFIG_HOME=~/.config// resolves to the managed path (every trailing slash stripped)"
else
  fail "test failed: global gitignore XDG_CONFIG_HOME=~/.config// must resolve to $gi_managed"
  status=1
fi
ln -s "$gi_home/.config" "$gi_home/config-alias"
gi_check personal "$gi_ok" "XDG_CONFIG_HOME through a symlink to ~/.config is the managed file -> ok" GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME="$gi_home/config-alias"
rm -f "$gi_home/config-alias"
# GI-3e) explicitly EMPTY core.excludesFile: git reads no global excludes file
#        at all (measured: .agent-packets/x.md shows up in git status), so
#        falling back to the default path would be a false ok (Codex must).
printf '[core]\n\texcludesFile =\n' > "$gi_home/.gitconfig"
gi_check personal "[warn] global gitignore: core.excludesFile is explicitly empty (global or system config), so git reads NO global excludes file — the managed $gi_managed is not in effect; unset the key to restore git's default location" "explicitly empty core.excludesFile -> warn, no default fallback"
# GI-3f) a value-less key makes git refuse the config (fatal: missing
#        value): unknown, reported as such rather than as ok.
printf '[core]\n\texcludesFile\n' > "$gi_home/.gitconfig"
gi_check personal "[warn] global gitignore: whether the managed $gi_managed is in effect is not checked: git cannot read core.excludesFile (no value, or a ~user that is not there)" "core.excludesFile without a value -> not checked"
rm -f "$gi_home/.gitconfig"
# GI-4) present, read by git, but a managed pattern line is gone -> drift action.
grep -Fxv -- ".agent-packets/" "$DOTFILES_ROOT/private_dot_config/git/ignore" > "$gi_managed"
gi_check personal "[warn] global gitignore: $gi_managed lacks: .agent-packets/ (drifted from the managed file)" "pattern removed -> drift action"
# GI-4b) the session-progress pattern is required independently (#551).
grep -Fxv -- ".agent-session-progress/" "$DOTFILES_ROOT/private_dot_config/git/ignore" > "$gi_managed"
gi_check personal "[warn] global gitignore: $gi_managed lacks: .agent-session-progress/ (drifted from the managed file)" "session-progress pattern removed -> drift action"
# GI-5) work does not list the module -> not managed, whatever is on disk.
cp "$DOTFILES_ROOT/private_dot_config/git/ignore" "$gi_managed"
gi_check work "[ok] global gitignore not managed (git-ignore module inactive for profile work)" "work -> not managed"
rm -rf "$gi_home"

# herdr config report (herdr-config module, #261). doctor stays report-only
# / exit 0 and must tell apart: managed file present and accepted by `herdr
# config check` (ok), rejected by it (action naming the command — herdr then
# runs on all defaults), missing (action naming mkdir + apply), redirected by
# HERDR_CONFIG_PATH (to another file, or SET BUT EMPTY: herdr then reads no
# file) or by XDG_CONFIG_HOME (set but empty: a cwd-relative path) — a warn
# judged independently of presence, so a missing file under a redirect gets
# both lines and no "built-in defaults" claim (Codex review, PR #273), and a
# present one is not validated (the check would read the other file) — while
# ~/.config spelled with a trailing slash (pinned while the file is missing,
# where -ef cannot help) or through a symlink (pinned while it is present) is
# the same file, not a redirect; and the module-inactive profile (work).
# `herdr config check` comes from a PATH-front fake whose exit status the
# case sets (the real herdr may or may not be on PATH). Every run is
# hermetic (`env -i`), so the developer shell's HERDR_CONFIG_PATH /
# XDG_CONFIG_HOME cannot leak in.
hc_home="$fixture_home/hc"
hc_managed="$hc_home/.config/herdr/config.toml"
hc_fakebin="$fixture_home/hcfake"
mkdir -p "$hc_fakebin"
# write_fake_herdr_config_check RC [LINE] — `herdr config check` prints LINE
# (if given) and exits RC; anything else (the integration section's `herdr
# integration status`) exits 0 silently.
write_fake_herdr_config_check() {
  cat > "$hc_fakebin/herdr" <<SH
#!/bin/sh
if [ "\$1" = config ] && [ "\$2" = check ]; then [ -n "${2:-}" ] && printf '%s\n' "${2:-}"; exit $1; fi
exit 0
SH
  chmod +x "$hc_fakebin/herdr"
}
# hc_doctor PROFILE [VAR=value...] — one hermetic doctor run, the fake herdr
# first on PATH.
hc_doctor() {
  local profile="$1"
  shift
  env -i PATH="$hc_fakebin:$PATH" HOME="$hc_home" "$@" "$SCRIPT_DIR/doctor.sh" "$profile"
}
# hc_run PROFILE [VAR=value...] — doctor output in hc_out; returns doctor's status.
hc_run() {
  hc_out="$(hc_doctor "$@" 2>&1)"
}
# hc_expect LABEL PROFILE [VAR=value...] -- EXPECT_LINE... [! ABSENT_SUBSTRING...]
# doctor_expect on one hc_doctor run.
hc_expect() {
  doctor_expect "herdr config $1" hc_doctor "${@:2}"
}
# hc_check LABEL EXPECT_LINE PROFILE [VAR=value...]
hc_check() {
  hc_expect "$1" "${@:3}" -- "$2"
}
hc_redirect_line() {
  printf '%s' "[warn] herdr config: HERDR_CONFIG_PATH or XDG_CONFIG_HOME in this environment points herdr at '$1', not the managed $hc_managed — the managed settings (including [ui.toast] delivery) are not in effect for a herdr started from here"
}
hc_missing_defaults="[warn] herdr config missing: $hc_managed (herdr-config module) — herdr runs on its built-in defaults, so agent state changes raise no OS notification ([ui.toast] delivery defaults to off)"
hc_missing_redirected="[warn] herdr config missing: $hc_managed (herdr-config module) — restoring it takes effect only once the redirect above is gone"
rm -rf "$hc_home"
mkdir -p "$hc_home/.config/herdr"
cp "$DOTFILES_ROOT/private_dot_config/herdr/config.toml" "$hc_managed"
# HC-1) present, herdr config check passes -> ok.
write_fake_herdr_config_check 0
hc_check "accepted -> ok" "[ok] herdr config: managed $hc_managed present and accepted by herdr config check" personal
# HC-2) present, herdr config check fails -> an ACTION naming the command:
#       the step line appears only in the next-actions summary, so a plain
#       warn would fail here (and drop out of --actions-only; Codex review).
#       The fake prints `__rc=0` before its exit 1 (HC-2b).
hc_rejected_exit1="[warn] herdr config: herdr config check did not pass for the managed $hc_managed (exit 1) — on a parse error herdr runs on ALL defaults, so agent state changes raise no OS notification; read its diagnostics, then fix the managed file"
write_fake_herdr_config_check 1 "__rc=0"
hc_expect "rejected (even after printing __rc=0) -> action with the herdr config check step in next actions" personal -- \
  "$hc_rejected_exit1" "        \$ herdr config check"
# HC-2a) the same failure with nothing on stdout. bounded_probe drops the
#        command's stderr, so a check that reports its diagnostics there
#        reaches doctor as a silent exit 1: still the action, not the "gave
#        no answer" warn, which is for a check that does not finish in time
#        (HC-2c).
write_fake_herdr_config_check 1
hc_expect "rejected with nothing on stdout -> the same action, not \"gave no answer\"" personal -- \
  "$hc_rejected_exit1" "        \$ herdr config check" ! "gave no answer"
# HC-2b) the probed command cannot pass for its own exit status (#335): a
#        line it prints that looks like the probe's old status line is its
#        output, so `__rc=0` before exit 1 is still a failure (HC-2's fake),
#        and `__rc=` followed by a terminal escape is never shown as the
#        status.
write_fake_herdr_config_check 3 "__rc="$'\033'"[2J"
if hc_run personal \
  && grep -Fq "[warn] herdr config: herdr config check did not pass for the managed $hc_managed (exit 3)" <<< "$hc_out" \
  && ! grep -Fq $'\033' <<< "$hc_out"; then
  ok "test passed: a printed __rc= line with a terminal escape is not taken as the status (exit 3 shown, no raw escape)"
else
  printf '%s\n' "$hc_out" | LC_ALL=C cat -v >&2
  fail "test failed: a probed command's own __rc= line was taken as its exit status"
  status=1
fi
# HC-2c) no answer in time, or no herdr to ask (#767): the file is there but
#        not checked, so neither is an ok. The PATH without herdr: the host
#        stubs, yq, git and the system dirs.
printf '#!/bin/sh\nsleep 60\n' > "$hc_fakebin/herdr"
hc_expect "a check that hangs -> warn, not ok" personal -- \
  "[warn] herdr config: managed $hc_managed present, but its validity is not checked: herdr config check gave no answer within 5s" \
  ! "[ok] herdr config:"
hc_nobin="$fixture_home/hc-nobin"
mkdir -p "$hc_nobin"
ln -sf "$(command -v yq)" "$hc_nobin/yq"
ln -sf "$(command -v git)" "$hc_nobin/git"
for host_tool in op codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$hc_nobin/$host_tool"
done
if (PATH="$hc_nobin:/usr/bin:/bin"; hash -r; command -v herdr >/dev/null 2>&1); then
  fail "test failed: HC-2c needs a PATH without herdr, but /usr/bin:/bin has one"
  status=1
else
  mkdir -p "$hc_home/.claude/hooks"
  : > "$hc_home/.claude/hooks/herdr-agent-state.sh"
  doctor_expect "herdr config and integration without herdr on PATH -> items, neither ok nor warn" \
    env -i PATH="$hc_nobin:/usr/bin:/bin" HOME="$hc_home" "$SCRIPT_DIR/doctor.sh" personal -- \
    "[info] - herdr config: managed $hc_managed present (validity not checked: herdr not on PATH)" \
    "~[info] - enableHerdrIntegration=true; managed ~/.claude/settings.json registers SessionStart -> herdr-agent-state.sh session; body present (version currency not checked: herdr not on PATH)" \
    ! "[ok] herdr config:" "[warn] enableHerdrIntegration=true; managed ~/.claude/settings.json"
  rm -rf "$hc_home/.claude"
fi
rm -rf "$hc_nobin"
write_fake_herdr_config_check 0
# HC-3) missing -> action with the apply step, %q-escaped.
rm -f "$hc_managed"
if hc_run personal \
  && grep -Fxq -- "$hc_missing_defaults" <<< "$hc_out" \
  && ! grep -Fq "points herdr at" <<< "$hc_out" \
  && grep -Fxq -- "        \$ chezmoi apply $(shell_quote_safe "$hc_managed")" <<< "$hc_out"; then
  ok "test passed: herdr config missing -> action with the apply step"
else
  printf '%s\n' "${hc_out:-<no output>}" >&2
  fail "test failed: herdr config missing -> expected the action line and the apply step"
  status=1
fi
# HC-3b) missing AND redirected: the redirect is reported on its own and the
#        missing action drops the "built-in defaults" claim (the other file
#        may set delivery) for "takes effect only once the redirect is gone"
#        — to another file, and to nothing (set but empty).
hc_expect "missing + HERDR_CONFIG_PATH elsewhere -> redirect warn and redirect-aware missing action" \
  personal HERDR_CONFIG_PATH="$hc_home/other.toml" -- \
  "$(hc_redirect_line "$hc_home/other.toml")" "$hc_missing_redirected" ! "built-in defaults"
hc_expect "missing + HERDR_CONFIG_PATH empty -> redirect warn and redirect-aware missing action" \
  personal HERDR_CONFIG_PATH= -- \
  "$(hc_redirect_line "")" "$hc_missing_redirected" ! "built-in defaults"
# HC-3c) missing with XDG_CONFIG_HOME naming ~/.config with a trailing slash:
#        the same location (no -ef possible while the file is missing), so no
#        redirect warn and the plain missing action.
hc_expect "missing + XDG_CONFIG_HOME=~/.config/ -> plain missing action, no redirect" \
  personal XDG_CONFIG_HOME="$hc_home/.config/" -- "$hc_missing_defaults" ! "points herdr at"
cp "$DOTFILES_ROOT/private_dot_config/herdr/config.toml" "$hc_managed"
# HC-4) present but redirected: warn, and herdr config check is NOT run (it
#       would validate the other file) — the fake would fail it, so a run
#       would show the did-not-pass action. To another file, to nothing (set
#       but empty), by XDG_CONFIG_HOME, and by an empty XDG_CONFIG_HOME
#       (herdr then reads herdr/config.toml relative to its cwd).
write_fake_herdr_config_check 1
hc_not_checked="[info] - herdr config: managed $hc_managed present (validity not checked: herdr reads another file here)"
hc_expect "redirected by HERDR_CONFIG_PATH -> warn, check not run" \
  personal HERDR_CONFIG_PATH="$hc_home/other.toml" -- \
  "$(hc_redirect_line "$hc_home/other.toml")" "$hc_not_checked" ! "did not pass"
hc_expect "HERDR_CONFIG_PATH set but empty -> warn, check not run" \
  personal HERDR_CONFIG_PATH= -- "$(hc_redirect_line "")" "$hc_not_checked" ! "did not pass"
hc_expect "redirected by XDG_CONFIG_HOME -> warn, check not run" \
  personal XDG_CONFIG_HOME="$hc_home/xdg" -- \
  "$(hc_redirect_line "$hc_home/xdg/herdr/config.toml")" "$hc_not_checked" ! "did not pass"
hc_expect "XDG_CONFIG_HOME set but empty -> warn naming the cwd-relative path" \
  personal XDG_CONFIG_HOME= -- "$(hc_redirect_line "herdr/config.toml")" "$hc_not_checked"
write_fake_herdr_config_check 0
# HC-5) XDG_CONFIG_HOME through a symlink to ~/.config is the managed file
#       (-ef, #307): no redirect warning and the check runs. The
#       trailing-slash spelling is HC-3c: while the file exists, -ef matches
#       it too.
ln -s "$hc_home/.config" "$hc_home/config-alias"
hc_check "XDG_CONFIG_HOME through a symlink to ~/.config is the managed file -> ok" "[ok] herdr config: managed $hc_managed present and accepted by herdr config check" personal XDG_CONFIG_HOME="$hc_home/config-alias"
rm -f "$hc_home/config-alias"
# HC-6) work does not list the module -> not managed, whatever is on disk.
hc_check "work -> not managed" "[info] - herdr config not managed (herdr-config module inactive for profile work)" work
rm -rf "$hc_home" "$hc_fakebin"

# otel backend report (otel-backend module, #514 / #517). doctor stays report-only
# / exit 0. The managed compose file missing -> action naming mkdir + apply,
# and nothing is probed; the module-inactive profile (work) -> not managed,
# nothing probed. With the file present doctor reads the runtime state and
# must tell apart: docker absent (item), daemon unreachable (action whose
# step starts Colima with the two flags that matter on a new VM), a hung
# docker (not checked), no container / a stopped one (action naming the
# compose command), a container on another image than the definition pins
# or with another environment than it sets (action, #527; an unreadable
# answer or definition -> not checked), a port published beyond 127.0.0.1 — 0.0.0.0, an empty HostIp,
# IPv6 any — (action), no published port (warn), an unreadable inspect
# answer (not checked), the VM's host shares (exactly the config directory
# read-only and the archive writable -> ok; another share, the config
# writable or the archive read-only -> warn; one of the two missing ->
# action whose steps restart Colima with both), colima absent or failing
# (not checked), the login service either way (item), and the archive
# directory on the host (missing / not private -> action, empty or
# holding files -> item). A Colima VM that still forwards its DNS port 53
# (#676): no Lima instance -> item and lsof not run; an instance and a
# limactl listening on port 53 -> action naming the VM with its restart
# steps; none on port 53 -> ok (the judgment's cases are in
# test-lima-dns-forward.sh).
# docker, colima and lsof are PATH-front fakes that answer from files and
# log every call, so the runs are hermetic (`env -i`) and the read-only
# contract is checked: only `docker ps`, `docker inspect`, `colima ssh --
# mount`, `colima ssh -- df -Pk /var/lib/docker` and `lsof -nP -Fpcn -iTCP -sTCP:LISTEN` are ever run.
ob_home="$fixture_home/ob"
ob_managed="$ob_home/.config/otel-lgtm/compose.yaml"
ob_fakebin="$fixture_home/obfake"
ob_state="$fixture_home/obstate"
mkdir -p "$ob_fakebin" "$ob_state"
cat > "$ob_fakebin/docker" <<SH
#!/bin/sh
d=$(shell_single_quote "$ob_state")
printf 'docker %s\n' "\$*" >> "\$d/calls"
case "\$1" in
  ps)
    [ -e "\$d/ps-hang" ] && exec sleep 30
    [ -e "\$d/ps-out" ] && cat "\$d/ps-out"
    exit "\$(cat "\$d/ps-rc")"
    ;;
  inspect)
    case "\$*" in
      *.Config.Env*)
        [ -e "\$d/env-out" ] && cat "\$d/env-out"
        exit "\$(cat "\$d/env-rc")"
        ;;
      *.State.StartedAt*)
        cat "\$d/started-out"
        exit "\$(cat "\$d/started-rc")"
        ;;
    esac
    [ -e "\$d/inspect-out" ] && cat "\$d/inspect-out"
    exit "\$(cat "\$d/inspect-rc")"
    ;;
esac
exit 97
SH
cat > "$ob_fakebin/colima" <<SH
#!/bin/sh
d=$(shell_single_quote "$ob_state")
printf 'colima %s\n' "\$*" >> "\$d/calls"
case "\$1" in
  ssh)
    if [ "\$*" = "ssh -- df -Pk /var/lib/docker" ]; then
      cat "\$d/df-out"
      exit "\$(cat "\$d/df-rc")"
    fi
    [ -e "\$d/mount-out" ] && cat "\$d/mount-out"
    exit "\$(cat "\$d/mount-rc")"
    ;;
esac
exit 97
SH
cat > "$ob_fakebin/lsof" <<SH
#!/bin/sh
d=$(shell_single_quote "$ob_state")
printf 'lsof %s\n' "\$*" >> "\$d/lsof-calls"
[ -e "\$d/lsof-out" ] && cat "\$d/lsof-out"
exit "\$(cat "\$d/lsof-rc")"
SH
# du passes through to the real one unless the case asks it to fail.
ob_real_du="$(command -v du)"
cat > "$ob_fakebin/du" <<SH
#!/bin/sh
[ -e $(shell_single_quote "$ob_state/du-fail") ] && exit 1
exec $(shell_single_quote "$ob_real_du") "\$@"
SH
chmod +x "$ob_fakebin/docker" "$ob_fakebin/colima" "$ob_fakebin/lsof" "$ob_fakebin/du"
ob_image="$(yq -r '.services.lgtm.image' "$DOTFILES_ROOT/private_dot_config/otel-lgtm/compose.yaml")"
ob_ports_loopback='{"3000/tcp":[{"HostIp":"127.0.0.1","HostPort":"3000"}],"3200/tcp":null,"4317/tcp":[{"HostIp":"127.0.0.1","HostPort":"4317"}],"4318/tcp":[{"HostIp":"127.0.0.1","HostPort":"4318"}]}'
ob_config_dir="$ob_home/.config/otel-lgtm"
ob_archive_dir="$ob_home/.local/share/otel-lgtm/archive"
ob_share_config="lima-1 on $ob_config_dir type virtiofs (ro,relatime)"
ob_share_archive="lima-2 on $ob_archive_dir type virtiofs (rw,relatime)"
# The environment a container created from the definition has (#527): the
# image's own variables around the definition's NAME=value lines.
ob_env_want="$(yq -r '.services.lgtm.environment | to_entries[] | .key + "=" + .value' "$DOTFILES_ROOT/private_dot_config/otel-lgtm/compose.yaml")"
# ob_df AVAILABLE_KB PERCENT — what df -Pk prints for the VM's docker disk.
ob_df() {
  printf 'Filesystem     1024-blocks     Used Available Capacity Mounted on\n/dev/vdb1         30785444 14312132  %s      %s%% /var/lib/docker\n' "$1" "$2" > "$ob_state/df-out"
}
ob_disk_ok="[ok] otel backend: the VM's docker disk is 50% full (14.1 GiB free)"
ob_env_ok="[ok] otel backend: the container's environment matches the definition"
ob_files_ok="[ok] otel backend: the container started after its configuration files last changed"
# ob_healthy — the fakes answer as a working backend: the container
# running on the pinned image with the definition's environment, every
# binding on 127.0.0.1, a VM whose mount table shares exactly the config
# directory (read-only) and the archive (writable), its docker disk half
# full. Each case changes one
# answer from here. The call log starts empty.
ob_healthy() {
  rm -f "$ob_state/ps-hang" "$ob_state/du-fail"
  printf 'running\n' > "$ob_state/ps-out"
  printf '0' > "$ob_state/ps-rc"
  printf '%s\n%s\n' "$ob_image" "$ob_ports_loopback" > "$ob_state/inspect-out"
  printf '0' > "$ob_state/inspect-rc"
  printf '%s\n' 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' "$ob_env_want" 'OTEL_LGTM_IMAGE=1' > "$ob_state/env-out"
  printf '0' > "$ob_state/env-rc"
  printf '2026-12-23T23:49:11.914945158Z\n' > "$ob_state/started-out"
  printf '0' > "$ob_state/started-rc"
  printf '%s\n' '/dev/vda1 on / type ext4 (rw,relatime)' "$ob_share_config" 'tmpfs on /run type tmpfs (rw,nosuid,nodev)' "$ob_share_archive" > "$ob_state/mount-out"
  printf '0' > "$ob_state/mount-rc"
  ob_df 14884168 50
  printf '0' > "$ob_state/df-rc"
  printf '%s\n' p1057 crapportd f13 'n*:5353' > "$ob_state/lsof-out"
  printf '0' > "$ob_state/lsof-rc"
  : > "$ob_state/calls"
  : > "$ob_state/lsof-calls"
}
# ob_doctor PATH PROFILE — one hermetic doctor run with PATH as given.
ob_doctor() {
  env -i PATH="$1" HOME="$ob_home" "$SCRIPT_DIR/doctor.sh" "$2"
}
ob_path="$ob_fakebin:$PATH"
# ob_expect LABEL -- EXPECT... [! ABSENT...] — a personal run with both fakes.
ob_expect() {
  doctor_expect "otel backend $1" ob_doctor "$ob_path" personal "${@:2}"
}
ob_present="[ok] otel backend: managed $ob_managed present"
ob_running="[ok] otel backend: container otel-lgtm is running"
ob_image_ok="[ok] otel backend: the container runs the image the definition pins"
ob_ports_ok="[ok] otel backend: every published port is on 127.0.0.1"
ob_mounts_ok="[ok] otel backend: the Colima VM mounts only $ob_config_dir (read-only) and $ob_archive_dir (writable)"
ob_private_step="        \$ chmod 700 $(printf '%q' "${ob_archive_dir%/*}") $(printf '%q' "$ob_archive_dir")"
ob_colima_steps=("        \$ mkdir -p $(printf '%q' "$ob_archive_dir")" "$ob_private_step" "        \$ colima start --mount $(printf '%q' "$ob_config_dir") --mount $(printf '%q' "$ob_archive_dir:w") --ssh-config=false")
# ob_action_no OUTPUT REASON_PREFIX — the number doctor gave the action whose
# reason starts with REASON_PREFIX in the next-actions list (empty if none).
ob_action_no() {
  grep -F -- "$2" <<< "$1" | sed -n 's/^\[info\] \([0-9][0-9]*\)\. .*/\1/p' | head -n 1
}
# ob_steps_in_order OUTPUT STEP... — every STEP is on the line right after
# the one before it.
ob_steps_in_order() {
  local out="$1" prev="$2"
  shift 2
  for next in "$@"; do
    steps_consecutive "$out" "$prev" "$next" || return 1
    prev="$next"
  done
}
ob_service_off="[info] - otel backend: Colima is not registered as a login service — after a login the backend stays down until Colima is started (brew services start colima registers it)"
ob_service_on="[info] - otel backend: Colima is registered as a login service (brew services)"
ob_up_step="        \$ docker-compose -f $(printf '%q' "$ob_managed") up -d"
ob_exposed="[warn] otel backend exposed: the container publishes a port on an address other than 127.0.0.1 — Grafana answers its API without a login, and Colima forwards such a port to every interface of this host"
rm -rf "$ob_home"
mkdir -p "$ob_home/.config/otel-lgtm" "$ob_archive_dir"
chmod 700 "${ob_archive_dir%/*}" "$ob_archive_dir"
# A zstd file begins with the zstd frame magic (28 b5 2f fd); doctor reads
# those 4 bytes and nothing else of the file (#529).
ob_zstd_magic='\050\265\057\375'
# shellcheck disable=SC2059  # the magic is a printf format of octal escapes
printf "${ob_zstd_magic}zstd\n" > "$ob_archive_dir/logs.jsonl.zst"
cp "$DOTFILES_ROOT/private_dot_config/otel-lgtm/compose.yaml" "$ob_managed"
# The two files the definition binds, as applied before the container
# started: one a second before.
ob_conf_archive="$ob_config_dir/otelcol/archive.yaml"
ob_conf_agents="$ob_config_dir/grafana/provisioning/agents.yaml"
mkdir -p "${ob_conf_archive%/*}" "${ob_conf_agents%/*}" "$ob_config_dir/grafana/dashboards"
ob_conf_applied() {
  TZ=UTC touch -t 202612232349.10 "$ob_conf_archive"
  TZ=UTC touch -t 202612010000 "$ob_conf_agents"
}
ob_conf_applied
# OB-1) a working backend -> every check ok, the login service a neutral
#       item, and doctor ran exactly its six read-only commands (docker
#       inspect three times: the image and ports, the environment, then
#       the start time).
ob_healthy
ob_expect "healthy -> ok for container, image, environment, ports, VM mounts and VM disk" -- \
  "$ob_present" "$ob_running" "$ob_image_ok" "$ob_env_ok" "$ob_files_ok" "$ob_ports_ok" "$ob_mounts_ok" "$ob_disk_ok" "$ob_service_off" \
  "~[info] - otel backend archive: 1 file(s), " \
  "[info] - Lima override: no Colima VM on this host yet (no instance under $ob_home/.colima/_lima), so none forwards its DNS port" \
  ! "otel backend down" "otel backend exposed" "otel backend runtime not checked" \
    "otel backend image" "otel backend ports not checked" "otel backend VM mounts not checked" \
    "otel backend environment not checked" "environment differs" "otel backend configuration" \
    "publishes no port" "host shares are not the two" "VM disk not checked" \
    "archive directory missing" "not private" "from before #527" "Lima override not"
# ob_only_reads — the last run called exactly the six read-only commands.
ob_only_reads() {
  [[ "$(wc -l < "$ob_state/calls" | tr -d ' ')" == "6" ]] \
    && grep -q '^docker ps ' "$ob_state/calls" \
    && [[ "$(grep -c '^docker inspect .* otel-lgtm$' "$ob_state/calls")" == "3" ]] \
    && grep -Fxq 'docker inspect --format {{.State.StartedAt}} otel-lgtm' "$ob_state/calls" \
    && grep -Fxq 'docker inspect --format {{range .Config.Env}}{{println .}}{{end}} otel-lgtm' "$ob_state/calls" \
    && grep -Fxq 'colima ssh -- mount' "$ob_state/calls" \
    && grep -Fxq 'colima ssh -- df -Pk /var/lib/docker' "$ob_state/calls" \
    && [[ ! -s "$ob_state/lsof-calls" ]]
}
if ob_only_reads; then
  ok "test passed: otel backend runtime check runs only docker ps, docker inspect (three times), colima ssh -- mount and colima ssh -- df (no lsof without a Lima instance)"
else
  cat "$ob_state/calls" "$ob_state/lsof-calls" >&2
  fail "test failed: otel backend runtime check must run exactly docker ps, docker inspect for the image and ports, for the environment and for the start time, colima ssh -- mount and colima ssh -- df, and no lsof without a Lima instance"
  status=1
fi
# OB-1b) the LaunchAgent under either name Homebrew has used -> registered.
mkdir -p "$ob_home/Library/LaunchAgents"
for ob_plist in sh.brew.colima.plist homebrew.mxcl.colima.plist; do
  : > "$ob_home/Library/LaunchAgents/$ob_plist"
  ob_healthy
  ob_expect "login service registered ($ob_plist) -> item" -- "$ob_service_on" ! "not registered as a login service"
  rm -f "$ob_home/Library/LaunchAgents/$ob_plist"
done
# OB-2) the definition missing -> action whose step applies the whole
#       directory (the mounted files are in it too), %q-escaped, and no
#       runtime command is run.
rm -f "$ob_managed"
ob_healthy
ob_rc=0
ob_out="$(ob_doctor "$ob_path" personal 2>&1)" || ob_rc=$?
if [[ "$ob_rc" -eq 0 ]] \
  && grep -Fxq -- "[warn] otel backend definition missing: $ob_managed (otel-backend module) — the container cannot be created or updated from the pinned definition (a container already running keeps running)" <<< "$ob_out" \
  && grep -Fxq -- "        \$ chezmoi apply $(shell_quote_safe "$ob_home/.config/otel-lgtm")" <<< "$ob_out" \
  && [[ ! -s "$ob_state/calls" ]]; then
  ok "test passed: otel backend definition missing -> action with the apply step, nothing probed"
else
  printf '%s\n' "${ob_out:-<no output>}" >&2
  fail "test failed: otel backend definition missing -> expected exit 0 (got $ob_rc), the action line, the apply step, and no docker / colima call"
  status=1
fi
cp "$DOTFILES_ROOT/private_dot_config/otel-lgtm/compose.yaml" "$ob_managed"
# OB-3) docker cannot reach its daemon -> action whose steps create the
#       archive directory, make it private and only then start Colima with
#       both mounts and --ssh-config=false (the container resumes writing
#       as soon as the VM is up, Codex review, PR #521); nothing is said
#       about the container, and neither inspect nor colima is run. This
#       is a Mac with the default VM (its instance directory).
mkdir -p "$ob_home/.colima/_lima/colima"
ob_healthy
printf '1' > "$ob_state/ps-rc"
: > "$ob_state/ps-out"
ob_rc=0
ob_out="$(ob_doctor "$ob_path" personal 2>&1)" || ob_rc=$?
if [[ "$ob_rc" -eq 0 ]] \
  && expect_report "$ob_out" "$ob_present" \
    "[warn] otel backend down: docker cannot reach its daemon (docker ps exit 1) — Colima is not running, so nothing receives telemetry on 127.0.0.1" \
    ! "$ob_running" "container otel-lgtm" "VM mounts" \
  && ob_steps_in_order "$ob_out" "${ob_colima_steps[@]}"; then
  ok "test passed: otel backend daemon unreachable -> action whose steps create the archive directory, chmod 700 it, then start Colima with both mounts"
else
  fail "test failed: otel backend daemon unreachable -> expected exit 0 (got $ob_rc), the action and the mkdir / chmod 700 / colima start steps in that order"
  status=1
fi
if grep -q -e '^docker inspect' -e '^colima ' "$ob_state/calls"; then
  cat "$ob_state/calls" >&2
  fail "test failed: with the daemon unreachable doctor must stop after docker ps"
  status=1
else
  ok "test passed: with the daemon unreachable doctor stops after docker ps"
fi
# OB-3b) the same without the default VM, with no VM at all or with only the
#        CI runner's: those steps would create it in Colima's default size,
#        so the step is the docs' first-time one (#817).
rm -rf "$ob_home/.colima"
ob_first_vm=("[warn] otel backend down: docker cannot reach its daemon (docker ps exit 1), and Colima's default VM does not exist yet — nothing receives telemetry on 127.0.0.1"
  "        follow the first-time steps in docs/otel-backend.md (「初回の手順」, from step 2): they create the VM with its size and its two mounts"
  ! "colima start --mount" "$ob_running")
ob_expect "daemon unreachable, no VM -> the docs' first-time steps" -- "${ob_first_vm[@]}"
mkdir -p "$ob_home/.colima/_lima/colima-ci"
ob_expect "daemon unreachable, only the CI runner's VM -> the docs' first-time steps" -- "${ob_first_vm[@]}"
rm -rf "$ob_home/.colima"
# OB-4) the daemon answers but no such container -> action naming the
#       compose command; the image and ports are not read, but the VM's
#       mounts and the login service still are (Codex review, PR #521).
ob_healthy
: > "$ob_state/ps-out"
ob_expect "no container -> action with the compose step, mounts still checked" -- \
  "[warn] otel backend down: no container named otel-lgtm — nothing receives telemetry on 127.0.0.1" "$ob_up_step" \
  "$ob_mounts_ok" "$ob_service_off" \
  ! "$ob_running" "$ob_image_ok" "ports not checked"
if grep -q '^docker inspect' "$ob_state/calls"; then
  fail "test failed: with no container doctor must not run docker inspect"
  status=1
fi
# OB-4b) no container in a VM made with --mount none (the state before
#        #517): both actions, and in the next-actions list the mount one
#        comes first, so the compose step is not run before the binds can
#        resolve (Codex review, PR #521).
ob_healthy
: > "$ob_state/ps-out"
printf '%s\n' '/dev/vda1 on / type ext4 (rw,relatime)' > "$ob_state/mount-out"
ob_rc=0
ob_out="$(ob_doctor "$ob_path" personal 2>&1)" || ob_rc=$?
ob_mount_no="$(ob_action_no "$ob_out" "otel backend: the Colima VM's host shares are not the two")"
ob_up_no="$(ob_action_no "$ob_out" "otel backend down: no container named otel-lgtm")"
if [[ "$ob_rc" -eq 0 && -n "$ob_mount_no" && -n "$ob_up_no" && "$ob_mount_no" -lt "$ob_up_no" ]] \
  && expect_report "$ob_out" \
    "[warn] otel backend down: no container named otel-lgtm — nothing receives telemetry on 127.0.0.1" \
    "[warn] otel backend: the Colima VM's host shares are not the two the definition needs: $ob_config_dir is not mounted; $ob_archive_dir is not mounted — the container cannot be created from the definition (its binds need both), and the raw telemetry is not kept on the host"; then
  ok "test passed: otel backend no container and no mounts -> both actions, the mount one first in the next-actions list"
else
  fail "test failed: otel backend no container and no mounts -> expected exit 0 (got $ob_rc), both actions, the mount action (#${ob_mount_no:-none}) before the compose one (#${ob_up_no:-none})"
  status=1
fi
# OB-4c) a stopped container and an archive directory that is not
#        private: the chmod action comes before the compose one, so the
#        container does not resume writing into an open directory.
ob_healthy
printf 'exited\n' > "$ob_state/ps-out"
chmod 755 "$ob_archive_dir"
ob_rc=0
ob_out="$(ob_doctor "$ob_path" personal 2>&1)" || ob_rc=$?
chmod 700 "$ob_archive_dir"
ob_private_no="$(ob_action_no "$ob_out" "otel backend archive directory is not private")"
ob_up_no="$(ob_action_no "$ob_out" "otel backend down: container otel-lgtm is exited")"
if [[ "$ob_rc" -eq 0 && -n "$ob_private_no" && -n "$ob_up_no" && "$ob_private_no" -lt "$ob_up_no" ]]; then
  ok "test passed: otel backend stopped container and an open archive directory -> the chmod action first in the next-actions list"
else
  printf '%s\n' "${ob_out:-<no output>}" >&2
  fail "test failed: otel backend stopped container and an open archive directory -> expected exit 0 (got $ob_rc) and the chmod action (#${ob_private_no:-none}) before the compose one (#${ob_up_no:-none})"
  status=1
fi
# OB-5) the container exists but is stopped -> action naming its state;
#       the mounts are still checked.
ob_healthy
printf 'exited\n' > "$ob_state/ps-out"
ob_expect "container exited -> action with the compose step, mounts still checked" -- \
  "[warn] otel backend down: container otel-lgtm is exited, not running" "$ob_up_step" "$ob_mounts_ok" \
  ! "$ob_running" "$ob_image_ok"
# OB-6) running on another image than the definition pins (an older digest
#       left behind) -> action; the ports and the VM are still checked.
ob_healthy
printf '%s\n%s\n' "${ob_image}0" "$ob_ports_loopback" > "$ob_state/inspect-out"
ob_expect "another image than the pin -> action, ports and mounts still checked" -- \
  "$ob_running" \
  "[warn] otel backend: the container runs another image than the definition pins (version or digest differs) — it was created before the managed file changed, or from another definition" \
  "$ob_up_step" "$ob_ports_ok" "$ob_mounts_ok" \
  ! "$ob_image_ok"
# OB-6b) the environment the container was created with (#527): a variable
#        of the definition missing or with another value -> action naming
#        only the variables (never a value), with the zstd consequence
#        when OTELCOL_EXTRA_ARGS is among them; a line that only starts
#        with the wanted one is another value; extra variables of the image
#        are fine; an inspect that fails, or a definition whose environment
#        is not a map of single-line strings, is not checked.
ob_env_gate="[warn] otel backend: the container's environment differs from the definition (OTELCOL_EXTRA_ARGS) — it was created before the managed file changed, or from another definition (without the definition's OTELCOL_EXTRA_ARGS the Collector writes the archive in a framing zstd -d cannot read)"
ob_healthy
grep -v '^OTELCOL_EXTRA_ARGS=' <<< "$ob_env_want" > "$ob_state/env-out"
printf '%s\n' 'OTELCOL_EXTRA_ARGS=--config=file:/otel-lgtm/otelcol-archive.yaml' >> "$ob_state/env-out"
ob_expect "environment without the zstd gate (created before #527) -> action naming OTELCOL_EXTRA_ARGS" -- \
  "$ob_running" "$ob_image_ok" "$ob_env_gate" "$ob_up_step" "$ob_ports_ok" "$ob_mounts_ok" \
  ! "$ob_env_ok" "--config=file:/otel-lgtm" "nativeCompression"
ob_healthy
grep -v '^OTELCOL_EXTRA_ARGS=' <<< "$ob_env_want" > "$ob_state/env-out"
printf '%s extra\n' "$(grep '^OTELCOL_EXTRA_ARGS=' <<< "$ob_env_want")" >> "$ob_state/env-out"
ob_expect "a value that only starts with the definition's -> differs" -- \
  "$ob_env_gate" "$ob_up_step" ! "$ob_env_ok"
ob_healthy
grep -v -e '^LOKI_EXTRA_ARGS=' -e '^TEMPO_EXTRA_ARGS=' <<< "$ob_env_want" > "$ob_state/env-out"
printf '%s\n' 'LOKI_EXTRA_ARGS=-store.retention=744h' >> "$ob_state/env-out"
ob_expect "a retention flag changed and one missing -> action naming both, no zstd note" -- \
  "[warn] otel backend: the container's environment differs from the definition (LOKI_EXTRA_ARGS, TEMPO_EXTRA_ARGS) — it was created before the managed file changed, or from another definition" \
  "$ob_up_step" \
  ! "$ob_env_ok" "framing zstd -d" "744h"
ob_healthy
printf '1' > "$ob_state/env-rc"
ob_expect "environment inspect fails -> not checked, image and ports still ok" -- \
  "[warn] otel backend environment not checked: docker inspect gave no usable answer (exit 1)" \
  "$ob_image_ok" "$ob_ports_ok" \
  ! "$ob_env_ok" "environment differs"
cp "$ob_managed" "$ob_state/compose.keep"
yq -i '.services.lgtm.environment = ["OTELCOL_EXTRA_ARGS=x"]' "$ob_managed"
ob_healthy
ob_expect "a definition whose environment is a list -> not checked" -- \
  "[warn] otel backend environment not checked: $ob_managed does not set its environment as a map of single-line strings" \
  ! "$ob_env_ok" "environment differs"
if grep -Fq '.Config.Env' "$ob_state/calls"; then
  fail "test failed: with an unreadable definition environment doctor must not inspect the container's"
  status=1
fi
cp "$ob_state/compose.keep" "$ob_managed"
# OB-6d) a configuration file changed after the container started (#817): one
#        second later -> action that names only that file and recreates the
#        container (`up -d` alone would leave it). So for every file the
#        definition binds: a new one must be in doctor's list too. A changed
#        dashboard is read again while the container runs. In the same
#        second, a file or a start time that cannot be read (a blank line
#        around the time too), or a symlink in the file's place -> not
#        checked, and a changed file is reported next to one that cannot be
#        read (Codex review, PR #825).
ob_binds=0
while IFS= read -r ob_bind; do
  [[ "$ob_bind" == ./* && ! -d "$DOTFILES_ROOT/private_dot_config/otel-lgtm/${ob_bind#./}" ]] || continue
  ob_binds=$((ob_binds + 1))
  ob_healthy
  ob_conf_applied
  TZ=UTC touch -t 202612232349.12 "$ob_config_dir/${ob_bind#./}"
  ob_expect "${ob_bind#./} changed after the start -> action to recreate" -- \
    "[warn] otel backend: ${ob_bind#./} changed after the container started (2026-12-23T23:49:11Z), and the container reads it only when it starts, so it still runs on the old content" \
    "$ob_up_step --force-recreate" "$ob_env_ok" ! "$ob_files_ok" "otel backend configuration"
done < <(yq -r '.services[].volumes[] | select(tag == "!!map" and .type == "bind") | .source' "$ob_managed")
if [[ "$ob_binds" -lt 2 ]]; then
  fail "test failed: the definition must bind the two configuration files (found $ob_binds)"
  status=1
fi
ob_conf_applied
ob_healthy
: > "$ob_config_dir/grafana/dashboards/output.json"
ob_expect "a dashboard changed after the start -> ok" -- "$ob_files_ok" ! "--force-recreate"
TZ=UTC touch -t 202612232349.11 "$ob_conf_archive"
ob_healthy
ob_expect "a configuration file changed in the second of the start -> not checked" -- \
  "[warn] otel backend configuration not checked: otelcol/archive.yaml changed in the second the container started (2026-12-23T23:49:11Z), so which came first cannot be told" \
  ! "$ob_files_ok" "--force-recreate"
ob_conf_applied
for ob_started in '' '2026-12-23 23:49:11' '2026-02-30T00:00:00Z' $'2026-12-23T23:49:11Z\n2026-12-23T23:49:11Z' \
  $'\n2026-12-23T23:49:11Z' $'2026-12-23T23:49:11Z\n'; do
  ob_healthy
  printf '%s\n' "$ob_started" > "$ob_state/started-out"
  ob_expect "a start time that is none ($(printf '%q' "$ob_started")) -> not checked" -- \
    "[warn] otel backend configuration files not checked: the container's start time could not be read" ! "$ob_files_ok"
done
ob_healthy
printf '1' > "$ob_state/started-rc"
ob_expect "docker inspect fails for the start time -> not checked" -- \
  "[warn] otel backend configuration files not checked: docker inspect gave no usable answer (exit 1)" "$ob_env_ok" ! "$ob_files_ok"
ob_files_unread="[warn] otel backend configuration not checked: grafana/provisioning/agents.yaml in $ob_config_dir is no regular file, or its modification time could not be read"
mv "$ob_conf_agents" "$ob_conf_agents.keep"
ob_healthy
ob_expect "a configuration file is missing -> not checked" -- "$ob_files_unread" ! "$ob_files_ok" "--force-recreate"
mkdir "$ob_conf_agents"
TZ=UTC touch -t 202612232349.12 "$ob_conf_archive"
ob_healthy
ob_expect "a directory in the place of one file, the other changed after the start -> not checked, and the action" -- \
  "$ob_files_unread" "$ob_up_step --force-recreate" ! "$ob_files_ok"
rmdir "$ob_conf_agents"
ob_conf_applied
rm -f "$ob_conf_agents"
ln -s agents.yaml.keep "$ob_conf_agents"
TZ=UTC touch -h -t 202612010000 "$ob_conf_agents"
TZ=UTC touch -t 202612232349.12 "$ob_conf_agents.keep"
ob_healthy
ob_expect "a symlink older than the start, to a file changed after it -> not checked" -- "$ob_files_unread" ! "$ob_files_ok"
rm -f "$ob_conf_agents"
mv "$ob_conf_agents.keep" "$ob_conf_agents"
ob_conf_applied
# OB-7) a binding beyond 127.0.0.1 -> action, whichever way it is spelled:
#       0.0.0.0, an empty HostIp (every interface) even as the ONLY
#       binding, and IPv6 any next to loopback ones.
for ob_ports in \
  '{"3000/tcp":[{"HostIp":"0.0.0.0","HostPort":"3000"}],"4318/tcp":[{"HostIp":"127.0.0.1","HostPort":"4318"}]}' \
  '{"3000/tcp":[{"HostIp":"","HostPort":"3000"}]}' \
  '{"3000/tcp":[{"HostIp":"127.0.0.1","HostPort":"3000"},{"HostIp":"::","HostPort":"3000"}]}'; do
  ob_healthy
  printf '%s\n%s\n' "$ob_image" "$ob_ports" > "$ob_state/inspect-out"
  ob_expect "a port beyond loopback ($ob_ports) -> exposed action" -- \
    "$ob_exposed" "$ob_up_step" "$ob_image_ok" ! "$ob_ports_ok" "publishes no port"
done
# OB-8) nothing published -> warn (the receiver cannot be reached), not ok.
ob_healthy
printf '%s\n%s\n' "$ob_image" '{"3000/tcp":null,"4318/tcp":null}' > "$ob_state/inspect-out"
ob_expect "no published port -> warn" -- \
  "[warn] otel backend: the container publishes no port, so nothing on this host can send it telemetry" \
  ! "$ob_ports_ok" "otel backend exposed"
# OB-9) docker inspect fails, or prints bindings that are not JSON -> not
#       checked, never ok.
ob_healthy
printf '1' > "$ob_state/inspect-rc"
ob_expect "inspect fails -> image and ports not checked" -- \
  "$ob_running" "[warn] otel backend image and ports not checked: docker inspect gave no usable answer (exit 1)" "$ob_mounts_ok" \
  ! "$ob_image_ok" "$ob_ports_ok"
# Not JSON, and JSON that only a lenient reader takes: a missing comma
# between two members (yq accepts it), number literals jq 1.7.1 accepts
# (NaN, a leading zero, +1), two objects on one line, and a second line
# after a loopback object (Codex review, PR #521).
ob_ok_object='{"3000/tcp":[{"HostIp":"127.0.0.1","HostPort":"3000"}]}'
for ob_bad_ports in 'not json' \
  '{"3000/tcp":[{"HostIp":"127.0.0.1" "HostPort":"3000"}]}' \
  '{"3000/tcp":[{"HostIp":"127.0.0.1","HostPort":NaN}]}' \
  '{"3000/tcp":[{"HostIp":"127.0.0.1","HostPort":01}]}' \
  '{"3000/tcp":[{"HostIp":"127.0.0.1","HostPort":+1}]}' \
  '{"3000/tcp":[]} {"4318/tcp":[]}' \
  "$ob_ok_object"$'\n''{"4318/tcp":[{"HostIp":"0.0.0.0","HostPort":"4318"}]}' \
  "$ob_ok_object"$'\n''garbage'; do
  ob_healthy
  printf '%s\n%s\n' "$ob_image" "$ob_bad_ports" > "$ob_state/inspect-out"
  ob_expect "unreadable port bindings ($(tr '\n' '|' <<< "$ob_bad_ports")) -> ports not checked" -- \
    "$ob_image_ok" "[warn] otel backend ports not checked: the port bindings docker inspect printed could not be read as one strict JSON object (or jq is not on PATH)" \
    ! "$ob_ports_ok" "otel backend exposed" "publishes no port"
done
# OB-10) the VM's host shares, one departure at a time from the two the
#        binds need: another share (for each mount type Colima can use),
#        the config directory writable, the archive read-only, the archive
#        or both missing, and two departures at once. Each is ONE action
#        naming every departure, with the steps that stop Colima, create
#        the archive directory, chmod it 700 and start Colima with both
#        mounts, in that order (a warn alone would leave the fix out of
#        the next-actions list; Codex review, PR #521). None of them is the
#        ok line.
ob_mount_reason="[warn] otel backend: the Colima VM's host shares are not the two the definition needs: "
ob_missing_tail=" — the container cannot be created from the definition (its binds need both), and the raw telemetry is not kept on the host"
# ob_mount_case LABEL EXPECTED_DEPARTURES — run doctor on the mount table
# already in mount-out and check the one action and its steps.
ob_mount_case() {
  local label="$1" want="$2" rc=0 out
  out="$(ob_doctor "$ob_path" personal 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]] \
    && expect_report "$out" "$ob_mount_reason$want" ! "$ob_mounts_ok" \
    && [[ "$(grep -c -F "host shares are not the two" <<< "$out")" == "2" ]] \
    && ob_steps_in_order "$out" "        \$ colima stop" "${ob_colima_steps[@]}"; then
    ok "test passed: otel backend $label -> one action whose steps restart Colima with both mounts"
  else
    fail "test failed: otel backend $label -> expected exit 0 (got $rc), one action naming the departures and the colima stop / mkdir / chmod 700 / colima start steps in that order"
    status=1
  fi
}
for ob_fstype in virtiofs 9p fuse.sshfs; do
  ob_healthy
  printf 'mount0 on /Users/someone type %s (rw,relatime)\n' "$ob_fstype" >> "$ob_state/mount-out"
  ob_mount_case "VM shares another host directory ($ob_fstype)" \
    "it also mounts /Users/someone, which a container can reach through the docker socket"
done
ob_healthy
printf '%s\n' "${ob_share_config/(ro,/(rw,}" "$ob_share_archive" > "$ob_state/mount-out"
ob_mount_case "config directory mounted writable" \
  "$ob_config_dir is writable, so a container could rewrite the Collector config and the dashboards"
ob_healthy
printf '%s\n' "$ob_share_config" "${ob_share_archive/(rw,/(ro,}" > "$ob_state/mount-out"
ob_mount_case "archive mounted read-only" \
  "$ob_archive_dir is read-only, so the Collector cannot write the raw telemetry"
ob_healthy
printf '%s\n' '/dev/vda1 on / type ext4 (rw,relatime)' "$ob_share_config" > "$ob_state/mount-out"
ob_mount_case "VM without the archive mount" "$ob_archive_dir is not mounted$ob_missing_tail"
ob_healthy
printf '%s\n' '/dev/vda1 on / type ext4 (rw,relatime)' > "$ob_state/mount-out"
ob_mount_case "VM without both mounts" "$ob_config_dir is not mounted; $ob_archive_dir is not mounted$ob_missing_tail"
ob_healthy
printf '%s\n' "${ob_share_config/(ro,/(rw,}" 'mount0 on /Users/someone type virtiofs (rw,relatime)' > "$ob_state/mount-out"
ob_mount_case "VM with another share, the config writable and no archive" \
  "it also mounts /Users/someone, which a container can reach through the docker socket; $ob_config_dir is writable, so a container could rewrite the Collector config and the dashboards; $ob_archive_dir is not mounted$ob_missing_tail"
# OB-10b) a host share line that cannot be read (no closing parenthesis,
#         options not starting with ro / rw) next to the two good ones ->
#         the mounts are not checked, never ok: skipping the line could
#         hide a third share (Codex review, PR #521).
for ob_bad_share in "lima-3 on /Users/someone type virtiofs (rw,relatime" "lima-3 on /Users/someone type 9p (relatime,rw)" "lima-3 on /Users/someone type fuse.sshfs"; do
  ob_healthy
  printf '%s\n' "$ob_bad_share" >> "$ob_state/mount-out"
  ob_expect "unreadable share line ($ob_bad_share) -> mounts not checked" -- \
    "[warn] otel backend VM mounts not checked: 1 host share line(s) of the VM's mount table could not be read" "$ob_disk_ok" \
    ! "$ob_mounts_ok" "host shares are not the two"
done
# OB-11) colima ssh fails -> not checked, never the mounts ok line; the disk
#        is not asked for over the same ssh.
ob_healthy
printf '255' > "$ob_state/mount-rc"
ob_expect "colima ssh fails -> VM mounts not checked" -- \
  "[warn] otel backend VM mounts not checked: colima ssh gave no usable answer (exit 255)" \
  "[warn] otel backend VM disk not checked: colima ssh gave no usable answer to the read before it" ! "$ob_mounts_ok"
if grep -q '^colima ssh -- df' "$ob_state/calls"; then
  fail "test failed: the VM disk must not be asked for after colima ssh gave no answer"
  status=1
else
  ok "test passed: the VM disk is not asked for after colima ssh gave no answer"
fi
# OB-11b) the VM's docker disk (#748): ok up to 84%, warn from 85%, an
#         action with steps that remove nothing by themselves from 95%.
for ob_case in "84 ok" "85 warn" "94 warn" "95 action" "100 action"; do
  ob_healthy
  ob_df 1572864 "${ob_case% *}"
  ob_disk_said="otel backend: the VM's docker disk is ${ob_case% *}% full (1.5 GiB free)"
  case "${ob_case#* }" in
    ok) ob_expect "VM disk ${ob_case% *}% -> ok" -- "[ok] $ob_disk_said" ! "image prune" ;;
    warn) ob_expect "VM disk ${ob_case% *}% -> warn" -- "[warn] $ob_disk_said — docker --context colima system df shows what takes the room" ! "[ok] $ob_disk_said" "image prune" "        \$ docker --context colima" ;;
    action) ob_expect "VM disk ${ob_case% *}% -> action" -- "~[warn] $ob_disk_said — once it is full " "        \$ docker --context colima system df   # what takes the room" "        \$ docker --context colima image prune   # removes untagged, unused images; asks first" ! "[ok] $ob_disk_said" ;;
  esac
  if ! ob_only_reads; then
    cat "$ob_state/calls" >&2
    fail "test failed: at ${ob_case% *}% doctor must still run its six read-only commands and nothing else"
    status=1
  fi
done
# OB-11c) df failing, or an answer that is not the 1024-block header and one
#         line -> not checked, never ok.
ob_healthy
printf '1' > "$ob_state/df-rc"
ob_expect "df in the VM fails -> VM disk not checked" -- \
  "[warn] otel backend VM disk not checked: colima ssh gave no usable answer (exit 1)" "$ob_mounts_ok" ! "docker disk is "
for ob_df_bad in "" "Filesystem     1024-blocks     Used Available Capacity Mounted on" \
  "/dev/vdb1 30785444 14312132 14884168 50% /var/lib/docker" \
  $'Filesystem 512-blocks Used Available Capacity Mounted on\n/dev/vdb1 61570888 28624264 29768336 50% /var/lib/docker' \
  $'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vdb1 30785444 14312132\n14884168 50% /var/lib/docker' \
  $'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vdb1 30785444 14312132 - 50% /var/lib/docker' \
  $'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 1 1 1 9% /\n/dev/vdb1 30785444 14312132 14884168 50% /var/lib/docker'; do
  ob_healthy
  printf '%s\n' "$ob_df_bad" > "$ob_state/df-out"
  ob_expect "unreadable df answer (${ob_df_bad//$'\n'/ | }) -> VM disk not checked" -- \
    "[warn] otel backend VM disk not checked: df in the VM did not print one line for /var/lib/docker" ! "docker disk is "
done
# OB-12) docker ps hangs -> not checked at the deadline, the hung process
#        reaped, and nothing after it claimed.
ob_healthy
: > "$ob_state/ps-hang"
ob_expect "docker ps hangs -> runtime not checked at the deadline" -- \
  "$ob_present" "[warn] otel backend runtime not checked: docker ps gave no answer within 5s" \
  ! "$ob_running" "otel backend down" "$ob_mounts_ok"
rm -f "$ob_state/ps-hang"
# OB-13) docker not on PATH -> item pointing at the catalog section; colima
#        not on PATH (docker answering) -> the mount check is an item. The
#        PATHs: yq and git, the host stubs, and a copy of the system dirs
#        without docker and colima (a CI runner has a real docker there).
ob_tools="$fixture_home/ob-tools"
ob_sysbin="$fixture_home/ob-sysbin"
ob_dockeronly="$fixture_home/ob-dockeronly"
mkdir -p "$ob_tools" "$ob_sysbin" "$ob_dockeronly"
ln -sf "$(command -v yq)" "$ob_tools/yq"
ln -sf "$(command -v git)" "$ob_tools/git"
for host_tool in op herdr codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$ob_tools/$host_tool"
done
ln -s /bin/* "$ob_sysbin/"
ln -sf /usr/bin/* "$ob_sysbin/"
rm -f "$ob_sysbin/docker" "$ob_sysbin/colima"
ln -s "$ob_fakebin/docker" "$ob_dockeronly/docker"
ob_healthy
doctor_expect "otel backend without docker on PATH -> item, nothing probed" ob_doctor "$ob_tools:$ob_sysbin" personal -- \
  "$ob_present" "[info] - otel backend runtime not checked: docker not on PATH (the software catalog section reports a missing runtime)" \
  ! "$ob_running" "otel backend down" "VM mounts"
if [[ -s "$ob_state/calls" ]]; then
  cat "$ob_state/calls" >&2
  fail "test failed: without docker on PATH no fake may have been called"
  status=1
fi
ob_healthy
doctor_expect "otel backend without colima on PATH -> the mount check is an item" ob_doctor "$ob_dockeronly:$ob_tools:$ob_sysbin" personal -- \
  "$ob_running" "$ob_image_ok" "$ob_ports_ok" \
  "[info] - otel backend VM mounts and disk not checked: colima not on PATH (docker reaches a daemon that is not Colima's, or the catalog is not installed)" \
  ! "$ob_mounts_ok"
# OB-15) the archive directory on the host: missing -> action naming mkdir
#        then chmod 700; not private -> action naming chmod 700; empty ->
#        item that no file is written yet; unlistable -> not checked;
#        holding files -> item with the count, the size and the newest
#        write; du failing -> the size not checked. The runtime fakes stay
#        healthy throughout.
ob_healthy
rm -rf "$ob_archive_dir"
ob_rc=0
ob_out="$(ob_doctor "$ob_path" personal 2>&1)" || ob_rc=$?
if [[ "$ob_rc" -eq 0 ]] \
  && expect_report "$ob_out" "[warn] otel backend archive directory missing: $ob_archive_dir — the Colima VM cannot mount it, so the container cannot be created and the raw telemetry is not kept" \
  && steps_consecutive "$ob_out" "        \$ mkdir -p $(printf '%q' "$ob_archive_dir")" "        \$ chmod 700 $(printf '%q' "${ob_archive_dir%/*}") $(printf '%q' "$ob_archive_dir")"; then
  ok "test passed: otel backend archive directory missing -> action with mkdir then chmod 700"
else
  fail "test failed: otel backend archive directory missing -> expected exit 0 (got $ob_rc), the action and the mkdir step immediately followed by chmod 700"
  status=1
fi
mkdir -p "$ob_archive_dir"
chmod 755 "$ob_archive_dir"
ob_healthy
ob_expect "archive directory readable by others -> action" -- \
  "[warn] otel backend archive directory is not private (mode 755): $ob_archive_dir holds the raw telemetry (tool output excerpts, account attributes)" \
  "        \$ chmod 700 $(printf '%q' "${ob_archive_dir%/*}") $(printf '%q' "$ob_archive_dir")"
chmod 700 "$ob_archive_dir"
ob_healthy
ob_expect "empty archive directory -> item" -- \
  "[info] - otel backend archive: no file yet in $ob_archive_dir (the Collector writes one for logs and one for metrics when telemetry arrives)" \
  ! "not private" "archive directory missing"
# A directory this user cannot list is not checked, never "no file yet"
# (Codex review, PR #521). Root reads any directory, so the case is
# skipped there.
chmod 000 "$ob_archive_dir"
if [[ -r "$ob_archive_dir" ]]; then
  ok "test skipped: otel backend unlistable archive (this user reads a mode-000 directory)"
else
  ob_healthy
  ob_expect "archive directory that cannot be listed -> not checked" -- \
    "[warn] otel backend archive not checked: $ob_archive_dir cannot be listed by this user" \
    ! "no file yet" "file(s),"
fi
chmod 700 "$ob_archive_dir"
# Files with known sizes and times: the count is of the Collector's zstd
# files (*.jsonl.zst and the rotated *.jsonl-*.zst, since #527) and of the ones from before (*.jsonl and
# their gzip copies *.jsonl.gz), the size is what du reports for the
# directory, and the newest write is the file with the latest modification
# time, not the last one listed. Other names are not counted (nor their
# head judged: traces.zst does not start with the magic).
# shellcheck disable=SC2059  # the magic is a printf format of octal escapes
{ printf "$ob_zstd_magic"; head -c 20000 /dev/zero; } > "$ob_archive_dir/logs.jsonl.zst"
# shellcheck disable=SC2059
printf "${ob_zstd_magic}zstd\n" > "$ob_archive_dir/metrics.jsonl-2020-01-01T00-00-00.000-size.zst"
printf 'not counted\n' > "$ob_archive_dir/notes.txt"
printf 'not counted\n' > "$ob_archive_dir/traces.zst"
touch -t 202101021504 "$ob_archive_dir/logs.jsonl.zst"
touch -t 202001010000 "$ob_archive_dir/metrics.jsonl-2020-01-01T00-00-00.000-size.zst"
ob_kb="$(du -sk "$ob_archive_dir" | awk '{print $1}')"
ob_healthy
ob_expect "archive holding zstd files -> item with the count, the size and the newest write" -- \
  "[info] - otel backend archive: 2 file(s), $ob_kb KB in $ob_archive_dir, newest written 2021-01-02 15:04" \
  ! "no file yet" "not private" "size not checked" "otel backend archive not checked" "from before #" \
    "zstd frame magic" "could not be read"
# du failing -> the size is not checked, not a number.
ob_healthy
: > "$ob_state/du-fail"
ob_expect "du fails -> size not checked" -- \
  "[info] - otel backend archive: 2 file(s), size not checked (du failed) in $ob_archive_dir, newest written 2021-01-02 15:04" \
  ! " KB in "
# Files from before #527 (uncompressed, or gzip copies of them): counted
# and named apart, since nothing deletes them by age; the newest write is
# still the latest of all, whichever kind it is.
printf '{}\n' > "$ob_archive_dir/traces-2019-01-01T00-00-00.000-size.jsonl"
printf 'gz\n' > "$ob_archive_dir/metrics.jsonl.gz"
touch -t 201901010000 "$ob_archive_dir/traces-2019-01-01T00-00-00.000-size.jsonl"
touch -t 202203040506 "$ob_archive_dir/metrics.jsonl.gz"
ob_kb="$(du -sk "$ob_archive_dir" | awk '{print $1}')"
ob_healthy
ob_expect "archive with files from before #527 -> item naming how many of them" -- \
  "[info] - otel backend archive: 4 file(s) (2 of them from before #527, uncompressed or gzip, which the Collector does not delete by age), $ob_kb KB in $ob_archive_dir, newest written 2022-03-04 05:06" \
  ! "no file yet" "size not checked" "zstd frame magic" "from before #831"
# The zstd files of traces, the one that was being written and a rotated
# one: counted apart too, since the Collector archives no traces any more
# (#831) and nothing deletes these by age. Then without the files of before
# #527, so each kind is named with and without the other.
# shellcheck disable=SC2059
printf "${ob_zstd_magic}zstd\n" > "$ob_archive_dir/traces.jsonl.zst"
# shellcheck disable=SC2059
printf "${ob_zstd_magic}zstd\n" > "$ob_archive_dir/traces.jsonl-2021-01-01T00-00-00.000-size.zst"
touch -t 202001010000 "$ob_archive_dir/traces.jsonl.zst" "$ob_archive_dir/traces.jsonl-2021-01-01T00-00-00.000-size.zst"
ob_kb="$(du -sk "$ob_archive_dir" | awk '{print $1}')"
ob_healthy
ob_expect "archive with trace files and files from before #527 -> item naming how many of each" -- \
  "[info] - otel backend archive: 6 file(s) (2 of them from before #527, uncompressed or gzip, and 2 of them zstd files of traces from before #831, which the Collector does not delete by age), $ob_kb KB in $ob_archive_dir, newest written 2022-03-04 05:06" \
  ! "no file yet" "size not checked" "zstd frame magic"
rm -f "$ob_archive_dir/traces-2019-01-01T00-00-00.000-size.jsonl" "$ob_archive_dir/metrics.jsonl.gz"
ob_kb="$(du -sk "$ob_archive_dir" | awk '{print $1}')"
ob_healthy
ob_expect "archive with trace files -> item naming how many of them" -- \
  "[info] - otel backend archive: 4 file(s) (2 of them zstd files of traces from before #831, which the Collector does not delete by age), $ob_kb KB in $ob_archive_dir, newest written 2021-01-02 15:04" \
  ! "no file yet" "size not checked" "zstd frame magic" "from before #527"
# A zstd file that a Collector without the gate started (#529): it begins
# with a 4-byte length, not the zstd frame magic -> action naming it, whose
# steps stop the container, make the aside directory, move each such file
# there and start the container, in that order. Its name is shown, nothing
# of its content. A file shorter than 4 bytes (just created) is not judged.
printf '\000\000\001\000framed\n' > "$ob_archive_dir/traces.jsonl.zst"
printf '\000\000\002\000framed\n' > "$ob_archive_dir/metrics.jsonl-2026-01-01T00-00-00.000-size.zst"
printf '\050\265' > "$ob_archive_dir/logs.jsonl-2026-01-02T00-00-00.000-size.zst"
ob_healthy
ob_rc=0
ob_out="$(ob_doctor "$ob_path" personal 2>&1)" || ob_rc=$?
ob_framed_msg="[warn] otel backend archive: 2 zstd file(s) do not start with the zstd frame magic, so zstd -d cannot read them back (written by a Collector without the exporter.file.nativeCompression gate?): "
if [[ "$ob_rc" -eq 0 ]] \
  && grep -Fq "$ob_framed_msg" <<< "$ob_out" \
  && grep -F "$ob_framed_msg" <<< "$ob_out" | grep -Fq 'metrics.jsonl-2026-01-01T00-00-00.000-size.zst' \
  && grep -F "$ob_framed_msg" <<< "$ob_out" | grep -Fq 'traces.jsonl.zst' \
  && ! grep -F "$ob_framed_msg" <<< "$ob_out" | grep -Fq 'logs.jsonl-2026-01-02' \
  && ! grep -Fq 'framed' <<< "$ob_out" \
  && steps_consecutive "$ob_out" "        \$ docker-compose -f $(printf '%q' "$ob_managed") stop" "        \$ mkdir -p $(printf '%q' "$ob_archive_dir/unreadable")" \
  && steps_consecutive "$ob_out" "        \$ mkdir -p $(printf '%q' "$ob_archive_dir/unreadable")" "        \$ mv -i $(printf '%q' "$ob_archive_dir/metrics.jsonl-2026-01-01T00-00-00.000-size.zst") $(printf '%q' "$ob_archive_dir/unreadable/")" \
  && steps_consecutive "$ob_out" "        \$ mv -i $(printf '%q' "$ob_archive_dir/metrics.jsonl-2026-01-01T00-00-00.000-size.zst") $(printf '%q' "$ob_archive_dir/unreadable/")" "        \$ mv -i $(printf '%q' "$ob_archive_dir/traces.jsonl.zst") $(printf '%q' "$ob_archive_dir/unreadable/")" \
  && steps_consecutive "$ob_out" "        \$ mv -i $(printf '%q' "$ob_archive_dir/traces.jsonl.zst") $(printf '%q' "$ob_archive_dir/unreadable/")" "$ob_up_step"; then
  ok "test passed: otel backend zstd files without the frame magic -> action naming them, steps stop / mkdir / mv each / up in order, a short file not judged"
else
  printf '%s\n' "$ob_out" >&2
  fail "test failed: otel backend zstd files without the frame magic must be named (only those, never their content) in an action whose steps are stop, mkdir unreadable, mv each, then up, consecutively; a file shorter than 4 bytes must not be judged (exit $ob_rc)"
  status=1
fi
# The same with two reasons to recreate the container -> each is an item, but
# the command stands once, in the last one: every run of it ends the
# container (Codex review, PR #825).
ob_healthy
printf '%s\n' 'PATH=/bin' > "$ob_state/env-out"
TZ=UTC touch -t 202612232349.12 "$ob_conf_archive"
ob_rc=0
ob_out="$(ob_doctor "$ob_path" personal 2>&1)" || ob_rc=$?
ob_conf_applied
ob_later="        then the docker-compose up of the last otel backend item below, which is needed only once"
if [[ "$ob_rc" -eq 0 && "$(grep -c 'docker-compose -f .* up -d' <<< "$ob_out")" -eq 1 ]] \
  && [[ "$(grep -Fxc -- "$ob_later" <<< "$ob_out")" -eq 2 ]] \
  && [[ "$(grep -Fx -e "$ob_later" -e "$ob_up_step --force-recreate" <<< "$ob_out" | tail -n 1)" == "$ob_up_step --force-recreate" ]] \
  && grep -Fq "$ob_framed_msg" <<< "$ob_out" \
  && grep -Fq "[warn] otel backend: the container's environment differs from the definition (" <<< "$ob_out" \
  && grep -Fq "[warn] otel backend: otelcol/archive.yaml changed after the container started (" <<< "$ob_out"; then
  ok "test passed: otel backend a framed file, another environment and a changed configuration file -> three items, one docker-compose up, last"
else
  printf '%s\n' "$ob_out" >&2
  fail "test failed: otel backend three reasons to start the container again must give one docker-compose up, in the last item, and be named by the others (exit $ob_rc)"
  status=1
fi
rm -f "$ob_archive_dir/traces.jsonl.zst" "$ob_archive_dir/metrics.jsonl-2026-01-01T00-00-00.000-size.zst"
# A zstd file this user cannot read -> its head is not checked (warn), never
# judged either way. Root reads any file, so the case is skipped there.
chmod 000 "$ob_archive_dir/logs.jsonl.zst"
if [[ -r "$ob_archive_dir/logs.jsonl.zst" ]]; then
  ok "test skipped: otel backend unreadable zstd file (this user reads a mode-000 file)"
else
  ob_healthy
  ob_expect "a zstd file that cannot be read -> its head not checked" -- \
    "[warn] otel backend archive: the first bytes of 1 zstd file(s) could not be read, so whether zstd -d can read them back is not checked" \
    ! "zstd frame magic"
fi
chmod 644 "$ob_archive_dir/logs.jsonl.zst"
# OB-16) a Colima VM that still forwards its DNS port 53 (#676): with the
#        default VM's instance (ha.pid 4242) and the override in place,
#        lsof listing limactl pid 4242 on *:53 -> action naming the VM,
#        whose steps stop and start it; lsof run once with its fixed argv.
#        Nothing on port 53 -> ok.
ob_lima="$ob_home/.colima/_lima"
mkdir -p "$ob_lima/colima" "$ob_lima/_config"
printf '4242\n' > "$ob_lima/colima/ha.pid"
: > "$ob_lima/_config/override.yaml"
ob_healthy
printf '%s\n' p1057 crapportd f13 'n*:5353' p4242 climactl f12 'n*:53' > "$ob_state/lsof-out"
ob_rc=0
ob_out="$(ob_doctor "$ob_path" personal 2>&1)" || ob_rc=$?
if [[ "$ob_rc" -eq 0 ]] \
  && grep -Fxq "[warn] Lima override not in effect: the Colima VM colima forwards its DNS port 53 to this host (limactl pid 4242 listens on *:53) — Lima reads the override that keeps the port in the VM ($ob_lima/_config/override.yaml) only when a VM starts, so the VM must start again" <<< "$ob_out" \
  && steps_consecutive "$ob_out" "        \$ colima stop" "        \$ colima start" \
  && [[ "$(cat "$ob_state/lsof-calls")" == "lsof -nP -Fpcn -iTCP -sTCP:LISTEN" ]] \
  && ! grep -Fq "[ok] Lima override" <<< "$ob_out"; then
  ok "test passed: otel backend Lima VM forwarding port 53 -> action naming the VM with colima stop / colima start, lsof run once with its fixed argv"
else
  printf '%s\n' "$ob_out" >&2
  cat "$ob_state/lsof-calls" >&2
  fail "test failed: otel backend Lima VM forwarding port 53 -> expected exit 0 (got $ob_rc), the action naming VM colima, consecutive colima stop / colima start steps, and exactly one lsof -nP -Fpcn -iTCP -sTCP:LISTEN"
  status=1
fi
# OB-16b) the same for the CI runner's VM (#806): the steps follow what
#         launchd says of its autostart job, not its plist, which stays when
#         a person takes the job down for this login. launchctl is a fake:
#         the real one would answer for this host's own job.
mkdir -p "$ob_lima/colima-ci" "$ob_home/Library/LaunchAgents"
printf '5151\n' > "$ob_lima/colima-ci/ha.pid"
ob_ci_job="gui/$(id -u)/local.dotfiles.ci-runner"
ob_ci_plist="$ob_home/Library/LaunchAgents/local.dotfiles.ci-runner.plist"
cat > "$ob_fakebin/launchctl" <<SH
#!/bin/sh
[ "\$*" = "print $ob_ci_job" ] || exit 97
exit "\$(cat $(shell_single_quote "$ob_state/launchctl-rc"))"
SH
chmod +x "$ob_fakebin/launchctl"
ob_ci_loaded="        \$ launchctl bootout $ob_ci_job
        \$ colima stop --profile ci
        \$ launchctl bootstrap ${ob_ci_job%/*} $(shell_quote_safe "$ob_ci_plist")"
ob_ci_alone="        \$ colima stop --profile ci
        \$ colima start --profile ci --save-config=false"
ob_ci_ask="        \$ launchctl print $ob_ci_job   # loaded, or not (exit 113): then the steps for it in docs/ci-runner-vm.md"
for ob_case in "no-plist 0" "plist 113" "plist 0" "plist 5"; do
  ob_healthy
  printf '%s\n' p5151 climactl f12 'n127.0.0.1:53' > "$ob_state/lsof-out"
  printf '%s' "${ob_case#* }" > "$ob_state/launchctl-rc"
  rm -f "$ob_ci_plist"
  [[ "$ob_case" == no-plist* ]] || : > "$ob_ci_plist"
  case "$ob_case" in
    "plist 0") ob_want="$ob_ci_loaded" ;;
    "plist 5") ob_want="$ob_ci_ask" ;;
    *) ob_want="$ob_ci_alone" ;;
  esac
  ob_rc=0
  ob_out="$(ob_doctor "$ob_path" personal 2>&1)" || ob_rc=$?
  ob_got="$(awk '
    /^        / { if (on) print; next }
    { on = 0 }
    /^\[info\] [0-9]+\. Lima override not in effect: the Colima VM colima-ci / { on = 1 }' <<< "$ob_out")"
  if [[ "$ob_rc" -eq 0 && "$ob_got" == "$ob_want" ]]; then
    ok "test passed: otel backend CI runner VM forwarding port 53, $ob_case -> the steps for that state of its autostart job"
  else
    printf '%s\n' "$ob_out" >&2
    fail "test failed: otel backend CI runner VM forwarding port 53, $ob_case -> expected exit 0 (got $ob_rc) and exactly these steps: $ob_want"
    status=1
  fi
done
rm -f "$ob_ci_plist" "$ob_fakebin/launchctl"
rm -rf "$ob_lima/colima-ci" "$ob_home/Library"
ob_healthy
ob_expect "Lima instance, nothing on port 53 -> ok" -- \
  "[ok] Lima override: no limactl process listens on this host's TCP port 53" \
  ! "Lima override not" "no Colima VM on this host yet"
# A Lima directory this user cannot list -> not checked (warn), never "no
# VM", and lsof not run (Codex review, PR #689). Root lists it anyway.
chmod 000 "$ob_lima"
if [[ -r "$ob_lima" ]]; then
  ok "test skipped: otel backend unlistable Lima directory (this user reads a mode-000 directory)"
else
  ob_healthy
  ob_expect "Lima directory that cannot be listed -> not checked" -- \
    "[warn] Lima override not checked: $ob_lima is not a directory this user can list, so a Colima VM forwarding its DNS port 53 cannot be ruled out" \
    ! "no Colima VM on this host yet" "[ok] Lima override"
  if [[ -s "$ob_state/lsof-calls" ]]; then
    fail "test failed: lsof must not run when the Lima directory cannot be listed"
    status=1
  fi
fi
chmod 755 "$ob_lima"
rm -rf "$ob_home/.colima"
# OB-14) work does not list the module -> not managed, whatever is on disk,
#        and nothing probed.
ob_healthy
doctor_expect "otel backend work -> not managed, nothing probed" ob_doctor "$ob_path" work -- \
  "[ok] otel backend not managed (otel-backend module inactive for profile work)" ! "$ob_present"
if [[ -s "$ob_state/calls" ]]; then
  cat "$ob_state/calls" >&2
  fail "test failed: an inactive otel-backend module must not probe docker or colima"
  status=1
fi
rm -rf "$ob_home" "$ob_fakebin" "$ob_state" "$ob_tools" "$ob_sysbin" "$ob_dockeronly"

fi # end of part 2

# ---- part 3 of 6 (TEST_DOCTOR_PART=3): from the CI runner VM cases (CV)
# to the SSH 1Password agent cases ----
if doctor_part 3; then

# CV) CI runner VM (ci-runner-vm module, #656). doctor stays report-only /
#     exit 0. The managed ~/.colima/ci/colima.yaml missing -> action naming
#     mkdir + apply, nothing probed; the module-inactive profile (work) ->
#     not managed, nothing probed. With the file present doctor reads the
#     profile's state and must tell apart: colima or jq absent (item), colima
#     list failing / hung / not one JSON object per profile (not checked),
#     no profile ci (item: not created), stopped (item, nothing more read),
#     another state (warn), and for a running VM: no host share (ok), a share
#     of any shape (action whose steps stop, re-apply and start without
#     saving), the mount table unreadable (not checked), the default route
#     unreadable (guard not checked), the guard's table missing (action),
#     one with an extra rule or another address than the VM's gateway
#     (action), and the table as the managed script writes it (ok, both as
#     nft prints it and as taken from the managed file). The names it
#     resolves (#710) and who may set its clock (#828) are at CV-11c to
#     CV-11e. colima is a PATH-front fake that answers from files and logs
#     every call, so the read-only contract is checked: only `colima list
#     --json` and the five fixed `colima ssh --profile ci -- ...` reads are
#     ever run. CV-14 runs the answers of test-lib.sh's ci_vm_case table, on
#     which the autostart wrapper (test-ci-runner-autostart.sh) must give the
#     same verdict (#721).
cv_home="$fixture_home/cv"
cv_dir="$cv_home/.colima/ci"
cv_managed="$cv_dir/colima.yaml"
cv_fakebin="$fixture_home/cvfake"
cv_state="$fixture_home/cvstate"
mkdir -p "$cv_dir" "$cv_fakebin" "$cv_state"
cp "$DOTFILES_ROOT/dot_colima/ci/colima.yaml" "$cv_managed"
cat > "$cv_fakebin/colima" <<SH
#!/bin/sh
d=$(shell_single_quote "$cv_state")
printf 'colima %s\n' "\$*" >> "\$d/calls"
case "\$*" in
  "list --json")
    [ -e "\$d/list-hang" ] && exec sleep 30
    [ -e "\$d/list-out" ] && cat "\$d/list-out"
    exit "\$(cat "\$d/list-rc")"
    ;;
  "ssh --profile ci -- mount")
    [ -e "\$d/mount-out" ] && cat "\$d/mount-out"
    exit "\$(cat "\$d/mount-rc")"
    ;;
  "ssh --profile ci -- ip -4 route show default")
    [ -e "\$d/route-out" ] && cat "\$d/route-out"
    exit "\$(cat "\$d/route-rc")"
    ;;
  "ssh --profile ci -- sudo -n nft list table inet dotfiles_ci_guard")
    [ -e "\$d/nft-hang" ] && exec sleep 30
    [ -e "\$d/nft-out" ] && cat "\$d/nft-out"
    exit "\$(cat "\$d/nft-rc")"
    ;;
  "ssh --profile ci -- sh -c "*)
    [ -e "\$d/dns-hang" ] && exec sleep 30
    [ -e "\$d/dns-out" ] && cat "\$d/dns-out"
    exit "\$(cat "\$d/dns-rc")"
    ;;
  "ssh --profile ci -- systemctl show "*)
    [ -e "\$d/clock-hang" ] && exec sleep 30
    [ -e "\$d/clock-out" ] && cat "\$d/clock-out"
    exit "\$(cat "\$d/clock-rc")"
    ;;
esac
exit 97
SH
chmod +x "$cv_fakebin/colima"
cv_list_default='{"name":"default","status":"Running","arch":"aarch64","cpus":2,"memory":4294967296,"disk":32212254720,"runtime":"docker"}'
cv_list_ci_running='{"name":"ci","status":"Running","arch":"aarch64","cpus":4,"memory":6442450944,"disk":42949672960,"runtime":"docker"}'
# The table as nft printed it in the VM (Colima 0.10.3, measured 2026-11-29;
# shared with the autostart wrapper's test through test-lib.sh).
cv_nft_measured="$ci_vm_nft_measured"
# The same table taken from the managed provision script (the lines from
# its `table ... {` to the closing brace), so the script and doctor's
# expectation cannot drift apart.
cv_nft_from_script="$(yq -r '.provision[0].script' "$cv_managed" | sed -n '/^table inet dotfiles_ci_guard {$/,/^}$/p')"
# Who may set the VM's clock, as systemctl show prints it there (systemd
# 255, measured 2026-12-31): the properties in its own order, whatever the
# order asked for, and a blank line between the units. Lima's guest agent has
# every capability until the managed script takes cap_sys_time from it;
# timesyncd's own set holds nothing else.
cv_caps_all='cap_chown cap_dac_override cap_dac_read_search cap_fowner cap_fsetid cap_kill cap_setgid cap_setuid cap_setpcap cap_linux_immutable cap_net_bind_service cap_net_broadcast cap_net_admin cap_net_raw cap_ipc_lock cap_ipc_owner cap_sys_module cap_sys_rawio cap_sys_chroot cap_sys_ptrace cap_sys_pacct cap_sys_admin cap_sys_boot cap_sys_nice cap_sys_resource cap_sys_time cap_sys_tty_config cap_mknod cap_lease cap_audit_write cap_audit_control cap_setfcap cap_mac_override cap_mac_admin cap_syslog cap_wake_alarm cap_block_suspend cap_audit_read cap_perfmon cap_bpf cap_checkpoint_restore'
cv_caps_agent="${cv_caps_all/ cap_sys_time / }"
# cv_unit ID LOAD ACTIVE CAPS — one unit's block.
cv_unit() {
  printf 'CapabilityBoundingSet=%s\nId=%s\nLoadState=%s\nActiveState=%s\n' "$4" "$1" "$2" "$3"
}
cv_sync_unit="$(cv_unit systemd-timesyncd.service loaded active cap_sys_time)"
# cv_healthy — the fake answers as a guarded running VM: both profiles in
# the list, a mount table without host shares, the default route via the
# host gateway, the guard's table as measured, github.com resolving, and
# only timesyncd setting the clock. The call log starts empty.
cv_healthy() {
  rm -f "$cv_state/list-hang" "$cv_state/nft-hang" "$cv_state/dns-hang" "$cv_state/clock-hang"
  printf '%s\n%s\n' "$cv_list_default" "$cv_list_ci_running" > "$cv_state/list-out"
  printf '0' > "$cv_state/list-rc"
  printf '%s\n' "$ci_vm_mount_healthy" > "$cv_state/mount-out"
  printf '0' > "$cv_state/mount-rc"
  printf '%s\n' "$ci_vm_route_healthy" > "$cv_state/route-out"
  printf '0' > "$cv_state/route-rc"
  printf '%s\n' "$cv_nft_measured" > "$cv_state/nft-out"
  printf '0' > "$cv_state/nft-rc"
  printf '%s\n' "$ci_vm_dns_healthy" > "$cv_state/dns-out"
  printf '0' > "$cv_state/dns-rc"
  printf '%s\n\n%s\n' "$(cv_unit lima-guestagent.service loaded active "$cv_caps_agent")" "$cv_sync_unit" > "$cv_state/clock-out"
  printf '0' > "$cv_state/clock-rc"
  : > "$cv_state/calls"
}
cv_doctor() {
  env -i PATH="$1" HOME="$cv_home" "$SCRIPT_DIR/doctor.sh" "$2"
}
cv_path="$cv_fakebin:$PATH"
# cv_expect LABEL -- EXPECT... [! ABSENT...] — a personal run with the fake.
cv_expect() {
  doctor_expect "CI runner VM $1" cv_doctor "$cv_path" personal "${@:2}"
}
cv_present="[ok] CI runner VM: managed $cv_managed present"
cv_running="[ok] CI runner VM: profile ci is running"
cv_no_share="[ok] CI runner VM: no host directory is shared with the VM"
cv_guard_ok="[ok] CI runner VM: the guard drops forwarded traffic to the VM's gateway, and all forwarded IPv6"
cv_dns_ok="[ok] CI runner VM: the VM resolves github.com"
cv_clock_ok="[ok] CI runner VM: only timesyncd sets the VM's clock"
cv_restart_steps=("        \$ colima stop --profile ci" "        \$ chezmoi apply $(shell_quote_safe "$cv_managed") && chezmoi apply -P $(shell_quote_safe "$cv_home/.config/dotfiles/ci-runner-autostart")" "        \$ colima start --profile ci --save-config=false")
cv_unguarded_other="[warn] CI runner VM unguarded: the guard's nftables table is not the one the managed file writes (another rule, or not the VM's current gateway) — a CI job may reach the services on this host's loopback"
# cv_calls_are LINE... — the call log holds exactly these lines, in order.
cv_calls_are() {
  local want
  want="$(printf '%s\n' "$@")"
  [[ "$(cat "$cv_state/calls")" == "$want" ]]
}
# cv_restart_action_ok OUTPUT REASON — REASON is a whole line of OUTPUT and
# the three restart steps follow each other.
cv_restart_action_ok() {
  grep -Fxq -- "$2" <<< "$1" \
    && steps_consecutive "$1" "${cv_restart_steps[0]}" "${cv_restart_steps[1]}" \
    && steps_consecutive "$1" "${cv_restart_steps[1]}" "${cv_restart_steps[2]}"
}
cv_list_call='colima list --json'
cv_mount_call='colima ssh --profile ci -- mount'
cv_route_call='colima ssh --profile ci -- ip -4 route show default'
cv_nft_call='colima ssh --profile ci -- sudo -n nft list table inet dotfiles_ci_guard'
cv_dns_call="colima ssh --profile ci -- sh -c $ci_vm_dns_script"
cv_clock_call='colima ssh --profile ci -- systemctl show lima-guestagent systemd-timesyncd -p Id -p LoadState -p ActiveState -p CapabilityBoundingSet'
# CV-1) a guarded running VM -> ok for the file, the state, the shares, the
#       guard, the DNS and the clock, and exactly the six read-only commands,
#       in order.
cv_healthy
cv_expect "healthy -> ok for the file, the running profile, no share, the guard, the DNS and the clock" -- \
  "$cv_present" "$cv_running" "$cv_no_share" "$cv_guard_ok" "$cv_dns_ok" "$cv_clock_ok" \
  ! "CI runner VM not checked" "unguarded" "CI runner VM shares " "not created" "CI runner VM definition missing" "CI runner VM clock"
if cv_calls_are "$cv_list_call" "$cv_mount_call" "$cv_route_call" "$cv_nft_call" "$cv_dns_call" "$cv_clock_call"; then
  ok "test passed: CI runner VM check runs only colima list --json and the five fixed colima ssh reads"
else
  cat "$cv_state/calls" >&2
  fail "test failed: CI runner VM check must run exactly colima list --json, then colima ssh for mount, the default route, the guard's table, the DNS check and the clock's units"
  status=1
fi
# CV-1b) the guard's table as the managed script writes it -> ok as well.
cv_healthy
printf '%s\n' "$cv_nft_from_script" > "$cv_state/nft-out"
if [[ "$(grep -c . <<< "$cv_nft_from_script")" == "7" ]]; then
  cv_expect "the guard's table taken from the managed provision script -> ok" -- "$cv_guard_ok" ! "unguarded"
else
  printf '%s\n' "$cv_nft_from_script" >&2
  fail "test failed: the managed provision script must hold the guard's 7-line table"
  status=1
fi
# CV-2) the definition missing -> action with the apply step, %q-escaped, and
#       nothing probed.
rm -f "$cv_managed"
cv_healthy
cv_rc=0
cv_out="$(cv_doctor "$cv_path" personal 2>&1)" || cv_rc=$?
if [[ "$cv_rc" -eq 0 ]] \
  && grep -Fxq -- "[warn] CI runner VM definition missing: $cv_managed (ci-runner-vm module) — colima start --profile ci without it makes a VM on Colima's defaults: \$HOME shared writable, ~/.ssh/config rewritten, the docker context switched, and no guard" <<< "$cv_out" \
  && grep -Fxq -- "        \$ chezmoi apply $(shell_quote_safe "$cv_managed")" <<< "$cv_out" \
  && [[ ! -s "$cv_state/calls" ]]; then
  ok "test passed: CI runner VM definition missing -> action with the apply step, nothing probed"
else
  printf '%s\n' "${cv_out:-<no output>}" >&2
  fail "test failed: CI runner VM definition missing -> expected exit 0 (got $cv_rc), the action line, the apply step, and no colima call"
  status=1
fi
cp "$DOTFILES_ROOT/dot_colima/ci/colima.yaml" "$cv_managed"
# CV-3) no profile ci in the list -> not created (item), no colima ssh.
cv_healthy
printf '%s\n' "$cv_list_default" > "$cv_state/list-out"
cv_expect "no profile ci -> not created, nothing more read" -- \
  "[info] - CI runner VM not created: no Colima profile ci yet (a person creates it from the managed file: colima start --profile ci --save-config=false)" \
  ! "$cv_running" "$cv_no_share" "unguarded"
if ! cv_calls_are "$cv_list_call"; then
  cat "$cv_state/calls" >&2
  fail "test failed: a profile not created must not be asked over colima ssh"
  status=1
fi
# CV-3b) an empty list (Colima has no profile at all) -> not created too.
cv_healthy
: > "$cv_state/list-out"
cv_expect "an empty profile list -> not created" -- "~[info] - CI runner VM not created: no Colima profile ci yet"
# CV-4) stopped -> item, no colima ssh.
cv_healthy
printf '%s\n%s\n' "$cv_list_default" "${cv_list_ci_running/Running/Stopped}" > "$cv_state/list-out"
cv_expect "stopped -> item, shares and guard left for when it runs" -- \
  "[info] - CI runner VM: profile ci is stopped (its host shares, guard, DNS and clock are checked while it runs)" \
  ! "$cv_running" "$cv_no_share" "unguarded" "$cv_dns_ok" "$cv_clock_ok"
if ! cv_calls_are "$cv_list_call"; then
  cat "$cv_state/calls" >&2
  fail "test failed: a stopped profile must not be asked over colima ssh"
  status=1
fi
# CV-5) another state -> warn, no colima ssh.
cv_healthy
printf '%s\n' "${cv_list_ci_running/Running/Broken}" > "$cv_state/list-out"
cv_expect "a state other than running / stopped -> warn" -- \
  "[warn] CI runner VM: profile ci is Broken, neither running nor stopped (host shares, guard, DNS and clock not checked)" ! "$cv_running"
# CV-6) colima list failing, hung, or not one JSON object per profile -> not
#       checked (never "not created").
cv_healthy
printf '1' > "$cv_state/list-rc"
cv_expect "colima list failing -> not checked" -- "[warn] CI runner VM not checked: colima list failed (exit 1)" ! "not created" "$cv_running"
cv_healthy
: > "$cv_state/list-hang"
cv_expect "colima list hung -> not checked within the deadline" -- "~[warn] CI runner VM not checked: colima list gave no answer within " ! "not created"
rm -f "$cv_state/list-hang"
for cv_bad_list in 'not json' '["ci","Running"]' '{"name":"ci","status":7}' '{"name":"ci","status":"Running"} trailing'; do
  cv_healthy
  printf '%s\n' "$cv_bad_list" > "$cv_state/list-out"
  cv_expect "colima list printing '$cv_bad_list' -> not checked" -- \
    "[warn] CI runner VM not checked: colima list did not print one JSON object per profile" ! "not created" "$cv_running"
done
cv_healthy
printf '%s\n%s\n' "$cv_list_ci_running" "$cv_list_ci_running" > "$cv_state/list-out"
cv_expect "two profiles named ci -> not checked" -- \
  "[warn] CI runner VM not checked: colima list did not print one JSON object per profile" ! "$cv_running"
# CV-7) a host share of any shape -> action whose steps stop, re-apply and
#       start without saving, consecutive; the guard is still read.
cv_share_reason="[warn] CI runner VM shares 1 host directory with the VM — anything that can use the VM's docker (the CI runner) can bind them into a container; the managed file shares none (mounts: null), so the VM runs on other settings"
for cv_share in "lima-1 on $cv_home type virtiofs (rw,relatime)" "lima-2 on /x type 9p (ro)" "odd type fuse.sshfs"; do
  cv_healthy
  printf '%s\n%s\n' '/dev/vda1 on / type ext4 (rw,relatime)' "$cv_share" > "$cv_state/mount-out"
  cv_rc=0
  cv_out="$(cv_doctor "$cv_path" personal 2>&1)" || cv_rc=$?
  if [[ "$cv_rc" -eq 0 ]] \
    && cv_restart_action_ok "$cv_out" "$cv_share_reason" \
    && grep -Fxq -- "$cv_guard_ok" <<< "$cv_out" \
    && ! grep -Fq -- "$cv_no_share" <<< "$cv_out"; then
    ok "test passed: CI runner VM host share ($cv_share) -> action with stop, apply, start steps"
  else
    printf '%s\n' "${cv_out:-<no output>}" >&2
    fail "test failed: CI runner VM host share ($cv_share) -> expected the share action with its three consecutive steps, and the guard still checked"
    status=1
  fi
done
cv_healthy
printf '%s\n' "lima-1 on /a type virtiofs (rw)" "lima-2 on /b type virtiofs (ro)" > "$cv_state/mount-out"
cv_expect "two host shares -> counted in the action" -- "~[warn] CI runner VM shares 2 host directories with the VM — " ! "$cv_no_share"
# CV-8) the mount table unreadable -> not checked; the guard is still read.
cv_healthy
printf '255' > "$cv_state/mount-rc"
cv_expect "colima ssh mount failing -> not checked" -- \
  "[warn] CI runner VM host shares not checked: colima ssh gave no usable answer (exit 255)" "$cv_guard_ok" ! "$cv_no_share"
# CV-8b) an answer that is not a mount table (empty, or no line for the
#        root filesystem) with exit 0 -> not checked, never "no share"
#        (Codex review, PR #659); the guard is still read.
for cv_not_table in '' 'hello'; do
  cv_healthy
  printf '%s' "$cv_not_table" > "$cv_state/mount-out"
  cv_expect "colima ssh mount printing '$cv_not_table' -> not checked" -- \
    "[warn] CI runner VM host shares not checked: colima ssh -- mount printed no mount table (no line for the root filesystem)" "$cv_guard_ok" \
    ! "$cv_no_share" "CI runner VM shares "
done
# CV-9) the default route unreadable or not one gateway -> guard not checked,
#       and the table is not read.
cv_healthy
printf '255' > "$cv_state/route-rc"
cv_expect "default route unreadable -> guard not checked" -- \
  "[warn] CI runner VM guard not checked: the VM's default route could not be read (exit 255)" ! "$cv_guard_ok" "unguarded"
if ! cv_calls_are "$cv_list_call" "$cv_mount_call" "$cv_route_call" "$cv_dns_call" "$cv_clock_call"; then
  cat "$cv_state/calls" >&2
  fail "test failed: without a default route the guard's table must not be read"
  status=1
fi
cv_healthy
printf 'default dev eth0 scope link\n' > "$cv_state/route-out"
cv_expect "a default route without a gateway address -> guard not checked" -- \
  "[warn] CI runner VM guard not checked: the VM's default route is not one gateway address" ! "$cv_guard_ok" "unguarded"
# CV-9b) two default routes (the first one the guard names) or none -> guard
#        not checked: traffic may leave by the other (Codex review, PR #659).
for cv_routes in $'default via 192.168.5.2 dev eth0 metric 200\ndefault via 10.0.0.1 dev eth1 metric 300' ''; do
  cv_healthy
  printf '%s\n' "$cv_routes" > "$cv_state/route-out"
  cv_expect "default routes '${cv_routes//$'\n'/ | }' -> guard not checked" -- \
    "[warn] CI runner VM guard not checked: the VM's default route is not one gateway address" ! "$cv_guard_ok" "unguarded"
done
# CV-10) the guard's table missing -> action with the restart steps.
cv_healthy
printf '1' > "$cv_state/nft-rc"
: > "$cv_state/nft-out"
cv_rc=0
cv_out="$(cv_doctor "$cv_path" personal 2>&1)" || cv_rc=$?
if [[ "$cv_rc" -eq 0 ]] \
  && cv_restart_action_ok "$cv_out" "[warn] CI runner VM unguarded: the guard's nftables table is not in the VM (exit 1) — a CI job reaches the services on this host's loopback through the host gateway; the guard's script runs at every start, and Colima starts the VM even when it fails (its start output then warns about the after-boot provision script)" \
  && ! grep -Fq -- "$cv_guard_ok" <<< "$cv_out"; then
  ok "test passed: CI runner VM guard table missing -> action with stop, apply, start steps"
else
  printf '%s\n' "${cv_out:-<no output>}" >&2
  fail "test failed: CI runner VM guard table missing -> expected the unguarded action with its three consecutive steps"
  status=1
fi
# CV-10b) the guard read hung -> not checked, not unguarded.
cv_healthy
: > "$cv_state/nft-hang"
cv_expect "the guard's table read hung -> not checked within the deadline" -- \
  "~[warn] CI runner VM guard not checked: colima ssh gave no answer within " ! "unguarded" "$cv_guard_ok"
rm -f "$cv_state/nft-hang"
# CV-11) a table that is not the managed one -> action: an accept before the
#        drop, another address than the VM's gateway, the IPv6 drop missing,
#        another priority, or a second chain.
cv_nft_lines=()
while IFS= read -r cv_line; do cv_nft_lines+=("$cv_line"); done <<< "$cv_nft_measured"
cv_bad_tables=(
  "$(printf '%s\n' "${cv_nft_lines[@]:0:3}" $'\t\tip saddr 172.17.0.0/16 accept' "${cv_nft_lines[@]:3}")"
  "${cv_nft_measured/192.168.5.2/192.168.5.9}"
  "$(printf '%s\n' "${cv_nft_lines[@]:0:4}" "${cv_nft_lines[@]:5}")"
  "${cv_nft_measured/filter - 10/filter + 10}"
  "$(printf '%s\n' "${cv_nft_lines[@]:0:6}" $'\tchain input {\n\t\ttype filter hook input priority filter; policy accept;\n\t}' "${cv_nft_lines[@]:6}")"
)
for cv_bad in "${cv_bad_tables[@]}"; do
  cv_healthy
  printf '%s\n' "$cv_bad" > "$cv_state/nft-out"
  cv_expect "a guard table that is not the managed one -> action" -- "$cv_unguarded_other" ! "$cv_guard_ok"
done
# CV-11b) the VM's gateway moved, the table still drops the old address.
cv_healthy
printf 'default via 192.168.6.2 dev eth0 proto dhcp src 192.168.6.3 metric 200\n' > "$cv_state/route-out"
cv_expect "the VM's gateway is not the address the guard drops -> action" -- "$cv_unguarded_other" ! "$cv_guard_ok"
# CV-11c) the VM resolves no name (#710) -> action with the restart steps.
cv_healthy
printf 'none\n' > "$cv_state/dns-out"
cv_rc=0
cv_out="$(cv_doctor "$cv_path" personal 2>&1)" || cv_rc=$?
if [[ "$cv_rc" -eq 0 ]] \
  && cv_restart_action_ok "$cv_out" "[warn] CI runner VM resolves no names: its DNS server does not answer on the VM's address — the runner cannot reach GitHub and jobs wait; the managed file's provision script sets the address at every start" \
  && ! grep -Fq -- "$cv_dns_ok" <<< "$cv_out"; then
  ok "test passed: CI runner VM resolving no names -> action with stop, apply, start steps"
else
  printf '%s\n' "${cv_out:-<no output>}" >&2
  fail "test failed: CI runner VM resolving no names -> expected the DNS action with its three consecutive steps"
  status=1
fi
# CV-11d) only the VM's own name resolves -> warn (the Mac may be offline),
#         no restart asked for; the check failing, hung or answering
#         something else -> not checked, never "resolves no names".
cv_healthy
printf 'colima.internal\n' > "$cv_state/dns-out"
cv_expect "only its own name resolving -> warn, no action" -- \
  "[warn] CI runner VM: the VM's DNS server answers but github.com does not resolve (is this Mac offline?)" \
  ! "$cv_dns_ok" "resolves no names" "${cv_restart_steps[0]}"
cv_healthy
printf '1' > "$cv_state/dns-rc"
: > "$cv_state/dns-out"
cv_expect "the DNS check failing -> not checked" -- \
  "[warn] CI runner VM DNS not checked: colima ssh gave no usable answer (exit 1)" ! "$cv_dns_ok" "resolves no names"
cv_healthy
: > "$cv_state/dns-hang"
cv_expect "the DNS check hung -> not checked within the deadline" -- \
  "~[warn] CI runner VM DNS not checked: colima ssh gave no usable answer (exit none within " ! "$cv_dns_ok" "resolves no names"
rm -f "$cv_state/dns-hang"
cv_healthy
printf 'hello\n' > "$cv_state/dns-out"
cv_expect "an unexpected DNS answer -> not checked" -- \
  "[warn] CI runner VM DNS not checked: the check gave an unexpected answer" ! "$cv_dns_ok" "resolves no names"
# CV-11e) who may set the VM's clock (#828): Lima's guest agent too -> action
#         with the restart steps, wherever its capability stands and with the
#         units in the other order; timesyncd not running -> action too,
#         with what sets the clock then (the agent, or nothing) and why
#         timesyncd does not run: its load state when it is not loaded. An
#         agent that does not run sets nothing: with the capability still
#         there it would once it runs again (Codex review, PR #836).
cv_two_setters="[warn] CI runner VM clock has two setters: Lima's guest agent may set it as well as the VM's timesyncd — while the Mac and the NTP server disagree the clock jumps back every 10 seconds, and CI jobs that measure time fail at random; the managed file's provision script takes the right from the agent at every start"
cv_later_setter="[warn] CI runner VM clock gets a second setter once Lima's guest agent runs again: it is failed in the VM and may still set the clock, as the VM's timesyncd does; the managed file's provision script starts it without that right at every start"
# cv_no_setter TIMESYNCD [AGENT] / cv_agent_only TIMESYNCD — the reasons
# without timesyncd.
cv_no_setter() {
  printf '%s' "[warn] CI runner VM clock has no setter: timesyncd is $1 in the VM, and Lima's guest agent ${2-may not set the clock} — it drifts, and stays behind after the Mac sleeps; the managed file's provision script starts both services at every start"
}
cv_agent_only() {
  printf '%s' "[warn] CI runner VM clock is left to Lima's guest agent: timesyncd is $1 in the VM — the agent steps the clock to the Mac's whenever the two are over 100 ms apart, so it can jump back; the managed file's provision script starts timesyncd at every start, and Colima starts the VM even when it fails"
}
cv_clock_case() {
  local label="$1" reason="$2" rc=0 out
  cv_healthy
  printf '%s\n' "$3" > "$cv_state/clock-out"
  out="$(cv_doctor "$cv_path" personal 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]] && cv_restart_action_ok "$out" "$reason" && ! grep -Fq -- "$cv_clock_ok" <<< "$out"; then
    ok "test passed: CI runner VM clock, $label -> action with stop, apply, start steps"
  else
    printf '%s\n' "${out:-<no output>}" >&2
    fail "test failed: CI runner VM clock, $label -> expected the action with its three consecutive steps: $reason"
    status=1
  fi
}
cv_agent_all="$(cv_unit lima-guestagent.service loaded active "$cv_caps_all")"
cv_agent_fixed="$(cv_unit lima-guestagent.service loaded active "$cv_caps_agent")"
cv_clock_case "the guest agent with every capability" "$cv_two_setters" "$cv_agent_all"$'\n\n'"$cv_sync_unit"
cv_clock_case "timesyncd's block first" "$cv_two_setters" "$cv_sync_unit"$'\n\n'"$cv_agent_all"
cv_clock_case "the guest agent's capability last in its set" "$cv_two_setters" \
  "$(cv_unit lima-guestagent.service loaded active 'cap_chown cap_sys_time')"$'\n\n'"$cv_sync_unit"
for cv_sync in 'loaded inactive inactive' 'loaded failed failed' 'not-found inactive not-found' 'masked inactive masked'; do
  read -r cv_sync_load cv_sync_active cv_sync_shown <<< "$cv_sync"
  cv_sync_off="$(cv_unit systemd-timesyncd.service "$cv_sync_load" "$cv_sync_active" cap_sys_time)"
  cv_clock_case "timesyncd $cv_sync_load / $cv_sync_active, the agent without the capability" "$(cv_no_setter "$cv_sync_shown")" "$cv_agent_fixed"$'\n\n'"$cv_sync_off"
  cv_clock_case "timesyncd $cv_sync_load / $cv_sync_active, the agent with it" "$(cv_agent_only "$cv_sync_shown")" "$cv_agent_all"$'\n\n'"$cv_sync_off"
done
cv_agent_failed="$(cv_unit lima-guestagent.service loaded failed "$cv_caps_all")"
cv_clock_case "the agent failed, with the capability" "$cv_later_setter" "$cv_agent_failed"$'\n\n'"$cv_sync_unit"
cv_clock_case "the agent failed, with the capability, and timesyncd failed" "$(cv_no_setter failed 'is failed')" \
  "$cv_agent_failed"$'\n\n'"$(cv_unit systemd-timesyncd.service loaded failed cap_sys_time)"
cv_healthy
printf '%s\n\n%s\n' "$(cv_unit lima-guestagent.service loaded failed "$cv_caps_agent")" "$cv_sync_unit" > "$cv_state/clock-out"
cv_expect "clock, the agent failed, without the capability -> ok, timesyncd alone sets it" -- "$cv_clock_ok" ! "CI runner VM clock"
# An answer that does not describe both -> not checked, never ok, never an
# action: no service of that name (systemctl show answers for it with every
# capability, measured), no set of capabilities, one of the units missing,
# nothing at all; and the read failing or hung.
# cv_clock_unread LABEL ANSWER
cv_clock_unread() {
  cv_healthy
  printf '%s\n' "$2" > "$cv_state/clock-out"
  cv_expect "clock, $1 -> not checked" -- \
    "[warn] CI runner VM clock not checked: systemctl show did not describe Lima's guest agent and timesyncd (does this Lima name its service otherwise?)" \
    ! "$cv_clock_ok" "clock has" "clock is left" "clock gets"
}
cv_clock_unread "no service of the agent's name" "$(cv_unit lima-guestagent.service not-found inactive "$cv_caps_all")"$'\n\n'"$cv_sync_unit"
cv_clock_unread "the agent without a set of capabilities" "$(cv_unit lima-guestagent.service loaded active '')"$'\n\n'"$cv_sync_unit"
cv_clock_unread "no answer for timesyncd" "$cv_agent_fixed"
cv_clock_unread "no answer for the agent" "$cv_sync_unit"
cv_clock_unread "an empty answer" ''
cv_healthy
printf '1' > "$cv_state/clock-rc"
cv_expect "the clock read failing -> not checked" -- \
  "[warn] CI runner VM clock not checked: colima ssh gave no usable answer (exit 1)" ! "$cv_clock_ok" "clock has"
cv_healthy
: > "$cv_state/clock-hang"
cv_expect "the clock read hung -> not checked within the deadline" -- \
  "~[warn] CI runner VM clock not checked: colima ssh gave no usable answer (exit none within " ! "$cv_clock_ok" "clock has"
rm -f "$cv_state/clock-hang"
# CV-11f) with the autostart job loaded, every restart action (shares, guard,
#         DNS, clock) takes the job down before the stop and brings the VM back
#         through the job: launchd must not start the VM from the old file
#         between the stop and the apply. A job a person took down for this
#         login (the plist stays, launchctl print exits 113) stays down: the
#         plain steps, and no launchctl step. When the job's state cannot be
#         read, the one step is to ask launchctl (PR #734). launchctl is a
#         fake: the real one would answer for this host's own job.
cv_domain="gui/$(id -u)"
cv_plist="$cv_home/Library/LaunchAgents/local.dotfiles.ci-runner.plist"
cat > "$cv_fakebin/launchctl" <<SH
#!/usr/bin/env bash
[ "\$*" = "print $cv_domain/local.dotfiles.ci-runner" ] || exit 97
exit "\$(cat $(shell_single_quote "$cv_state/launchctl-rc"))"
SH
chmod +x "$cv_fakebin/launchctl"
mkdir -p "${cv_plist%/*}"
: > "$cv_plist"
cv_note=" (the CI runner's autostart job goes down first and brings the VM back, which cuts off a CI job it is running: do it while the runner is idle)"
cv_loaded_steps="        \$ launchctl bootout $cv_domain/local.dotfiles.ci-runner
${cv_restart_steps[0]}
${cv_restart_steps[1]}
        \$ launchctl bootstrap $cv_domain $(printf '%q' "$cv_plist")"
cv_plain_steps="${cv_restart_steps[0]}
${cv_restart_steps[1]}
${cv_restart_steps[2]}"
cv_unknown_note=" (the steps depend on whether the CI runner's autostart job is loaded, and that could not be read)"
cv_unknown_steps="        \$ launchctl print $cv_domain/local.dotfiles.ci-runner   # loaded, or not (exit 113): then the steps for it in docs/ci-runner-vm.md"
for cv_launchctl_rc in 0 5 113; do
  cv_healthy
  printf '%s\n%s\n' '/dev/vda1 on / type ext4 (rw,relatime)' 'lima-1 on /a type virtiofs (rw)' > "$cv_state/mount-out"
  printf '1' > "$cv_state/nft-rc"
  printf 'none\n' > "$cv_state/dns-out"
  printf '%s\n\n%s\n' "$cv_agent_all" "$cv_sync_unit" > "$cv_state/clock-out"
  printf '%s' "$cv_launchctl_rc" > "$cv_state/launchctl-rc"
  case "$cv_launchctl_rc" in
    0) cv_want="bootout, stop, apply, bootstrap" cv_want_note="$cv_note" cv_want_steps="$cv_loaded_steps" ;;
    113) cv_want="stop, apply, start; the job stays down" cv_want_note="" cv_want_steps="$cv_plain_steps" ;;
    *) cv_want="ask launchctl first, no other step" cv_want_note="$cv_unknown_note" cv_want_steps="$cv_unknown_steps" ;;
  esac
  cv_rc=0
  cv_out="$(cv_doctor "$cv_path" personal 2>&1)" || cv_rc=$?
  cv_auto=0
  for cv_reason in "CI runner VM shares 1 host directory" "CI runner VM unguarded: " "CI runner VM resolves no names: " "CI runner VM clock has two setters: "; do
    # The action's line in the numbered summary and its steps after it.
    cv_block="$(awk -v reason="$cv_reason" '
      /^        / { if (on) print; next }
      { on = 0 }
      /^\[info\] [0-9]+\. / { on = (index($0, ". " reason) > 0); if (on) print }' <<< "$cv_out")"
    cv_line="${cv_block%%$'\n'*}"
    if [[ "${cv_block#*$'\n'}" == "$cv_want_steps" && "$cv_line" == *"$cv_want_note" ]] \
      && { [[ -n "$cv_want_note" ]] || [[ "$cv_line" != *"$cv_note" && "$cv_line" != *"$cv_unknown_note" ]]; }; then
      cv_auto=$((cv_auto + 1))
    fi
  done
  if [[ "$cv_rc" -eq 0 && "$cv_auto" -eq 4 ]]; then
    ok "test passed: CI runner VM restart actions with the autostart's plist, launchctl print exit $cv_launchctl_rc -> $cv_want"
  else
    printf '%s\n' "${cv_out:-<no output>}" >&2
    fail "test failed: CI runner VM restart actions with the autostart's plist, launchctl print exit $cv_launchctl_rc -> expected on all four (got $cv_auto, exit $cv_rc): $cv_want_steps"
    status=1
  fi
done
rm -rf "$cv_home/Library"
rm -f "$cv_fakebin/launchctl"
# CV-12) colima or jq not on PATH -> item, nothing probed. The PATHs: yq and
#        git, the host stubs, and a copy of the system dirs without colima
#        and jq (and, for the jq case, the fake colima in front).
cv_tools="$fixture_home/cv-tools"
cv_sysbin="$fixture_home/cv-sysbin"
cv_nojq="$fixture_home/cv-nojq"
mkdir -p "$cv_tools" "$cv_sysbin" "$cv_nojq"
ln -sf "$(command -v yq)" "$cv_tools/yq"
ln -sf "$(command -v git)" "$cv_tools/git"
for host_tool in op herdr codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$cv_tools/$host_tool"
done
ln -s /bin/* "$cv_sysbin/"
ln -sf /usr/bin/* "$cv_sysbin/"
rm -f "$cv_sysbin/colima" "$cv_sysbin/jq"
ln -s "$cv_fakebin/colima" "$cv_nojq/colima"
cv_healthy
doctor_expect "CI runner VM without colima on PATH -> item, nothing probed" cv_doctor "$cv_tools:$cv_sysbin" personal -- \
  "$cv_present" "[info] - CI runner VM not checked: colima not on PATH (the software catalog section reports a missing runtime)" \
  ! "$cv_running" "not created"
cv_healthy
doctor_expect "CI runner VM without jq on PATH -> item, nothing probed" cv_doctor "$cv_nojq:$cv_tools:$cv_sysbin" personal -- \
  "$cv_present" "[info] - CI runner VM not checked: jq not on PATH (macOS ships /usr/bin/jq)" \
  ! "$cv_running" "not created"
if [[ -s "$cv_state/calls" ]]; then
  cat "$cv_state/calls" >&2
  fail "test failed: without colima or jq on PATH the fake colima must not have been called"
  status=1
fi
# CV-13) work does not list the module -> not managed, whatever is on disk,
#        and nothing probed.
cv_healthy
doctor_expect "CI runner VM work -> not managed, nothing probed" cv_doctor "$cv_path" work -- \
  "[ok] CI runner VM not managed (ci-runner-vm module inactive for profile work)" ! "$cv_present"
if [[ -s "$cv_state/calls" ]]; then
  cat "$cv_state/calls" >&2
  fail "test failed: an inactive ci-runner-vm module must not probe colima"
  status=1
fi
# CV-14) the answers the autostart wrapper must judge the same way (#721,
#        test-lib.sh's ci_vm_case table; test-ci-runner-autostart.sh runs
#        the wrapper on every entry): pass -> the no-share, the guard and
#        the DNS ok lines; refuse -> not all of them.
for cv_i in "${!ci_vm_case_labels[@]}"; do
  cv_healthy
  printf '%s\n' "${ci_vm_case_mounts[$cv_i]}" > "$cv_state/mount-out"
  printf '%s\n' "${ci_vm_case_routes[$cv_i]}" > "$cv_state/route-out"
  printf '%s\n' "${ci_vm_case_nfts[$cv_i]}" > "$cv_state/nft-out"
  printf '%s\n' "${ci_vm_case_dns[$cv_i]}" > "$cv_state/dns-out"
  cv_rc=0
  cv_out="$(cv_doctor "$cv_path" personal 2>&1)" || cv_rc=$?
  cv_verdict=refuse
  if grep -Fxq -- "$cv_no_share" <<< "$cv_out" && grep -Fxq -- "$cv_guard_ok" <<< "$cv_out" \
    && grep -Fxq -- "$cv_dns_ok" <<< "$cv_out"; then
    cv_verdict=pass
  fi
  if [[ "$cv_rc" -eq 0 && "$cv_verdict" == "${ci_vm_case_verdicts[$cv_i]}" ]]; then
    ok "test passed: CI runner VM ${ci_vm_case_labels[$cv_i]} -> $cv_verdict, as the autostart wrapper judges it"
  else
    printf '%s\n' "${cv_out:-<no output>}" >&2
    fail "test failed: CI runner VM ${ci_vm_case_labels[$cv_i]} -> want ${ci_vm_case_verdicts[$cv_i]} (the autostart wrapper's verdict), got $cv_verdict (exit $cv_rc)"
    status=1
  fi
done
rm -rf "$cv_home" "$cv_fakebin" "$cv_state" "$cv_tools" "$cv_sysbin" "$cv_nojq"

# CA) CI runner autostart (ci-runner-autostart module, #656 part 2). doctor
#     stays report-only / exit 0. With both managed files present doctor
#     reports them, the runner body, the runner config (presence only) and
#     the launchd job's state from `launchctl print gui/<uid>/<label>`, and
#     must tell apart: running (ok), not loaded (exit 113: item naming the
#     bootstrap), loaded but not running (warn with the last exit code), a
#     failure or an answer without a state line (not checked), and launchctl
#     not on PATH (item). A managed file missing -> action naming the apply,
#     nothing probed. The config absent (item), not a regular file or its
#     dir not searchable (warn), the runner missing (warn). The
#     module-inactive profile (work): a plist left in place -> action
#     naming bootout and rm; none -> not managed; nothing probed either way.
#     launchctl is a PATH-front fake that answers from files and logs every
#     call, so only the one fixed `launchctl print` is ever run.
ca_home="$fixture_home/ca"
ca_fakebin="$fixture_home/cafake"
ca_state="$fixture_home/castate"
ca_label="local.dotfiles.ci-runner"
ca_domain="gui/$(id -u)"
ca_plist="$ca_home/Library/LaunchAgents/$ca_label.plist"
ca_wrapper="$ca_home/.config/dotfiles/ci-runner-autostart"
ca_runner="$ca_home/.claude/agent-tools/scripts/personal-ci-runner"
ca_config="$ca_home/.config/agent-tools/ci-runner.json"
ca_log="$ca_home/Library/Logs/dotfiles-ci-runner.log"
mkdir -p "${ca_plist%/*}" "${ca_wrapper%/*}" "${ca_runner%/*}" "${ca_config%/*}" "$ca_fakebin" "$ca_state"
cat > "$ca_fakebin/launchctl" <<SH
#!/bin/sh
d=$(shell_single_quote "$ca_state")
printf 'launchctl %s\n' "\$*" >> "\$d/calls"
case "\$*" in
  "print $ca_domain/$ca_label")
    [ -e "\$d/print-out" ] && cat "\$d/print-out"
    exit "\$(cat "\$d/print-rc")"
    ;;
esac
exit 97
SH
cat > "$ca_fakebin/pmset" <<SH
#!/bin/sh
[ "\$*" = "-g ps" ] || exit 97
cat $(shell_single_quote "$ca_state/power")
SH
chmod +x "$ca_fakebin/launchctl" "$ca_fakebin/pmset"
# ca_print STATE LAST — what launchctl print shows, with the last exit code.
ca_print() {
  launchd_print "$ca_label" "$ca_plist" "$1" "last exit code = $2"
}
# ca_healthy — both managed files, the runner and its config in place, and
# the job loaded and running. The call log starts empty.
ca_healthy() {
  cp "$DOTFILES_ROOT/private_Library/private_LaunchAgents/$ca_label.plist" "$ca_plist"
  cp "$DOTFILES_ROOT/private_dot_config/dotfiles/executable_ci-runner-autostart" "$ca_wrapper"
  chmod 755 "$ca_wrapper"
  printf '#!/bin/sh\nexit 0\n' > "$ca_runner"
  chmod 755 "$ca_runner"
  rm -rf "$ca_config"
  printf '{}\n' > "$ca_config"
  chmod 755 "${ca_config%/*}"
  ca_print running '(never exited)' > "$ca_state/print-out"
  printf '0' > "$ca_state/print-rc"
  printf "Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t80%%; charging\n" > "$ca_state/power"
  : > "$ca_state/calls"
}
ca_doctor() {
  env -i PATH="$1" HOME="$ca_home" "$SCRIPT_DIR/doctor.sh" "$2"
}
ca_path="$ca_fakebin:$PATH"
ca_expect() {
  doctor_expect "CI runner autostart $1" ca_doctor "$ca_path" personal "${@:2}"
}
ca_plist_ok="[ok] CI runner autostart: managed $ca_plist present"
ca_wrapper_ok="[ok] CI runner autostart: managed wrapper $ca_wrapper present and executable"
ca_runner_ok="[ok] CI runner autostart: runner body $ca_runner present"
ca_config_ok="[ok] CI runner autostart: runner config $ca_config present (contents never read; it names the repos a person approved)"
ca_running="[ok] CI runner autostart: job $ca_label is loaded and running"
ca_on_battery="[info] - CI runner autostart: this Mac is on battery, and once that has lasted 30s the job stops serve with any CI job it runs, then the VM, and waits for power (docs/ci-runner-autostart.md)"
ca_print_call="launchctl print $ca_domain/$ca_label"
ca_calls_are() {
  [[ "$(cat "$ca_state/calls")" == "$(printf '%s\n' "$@" | sed '/^$/d')" ]]
}
# CA-1) everything in place and the job running -> ok for each, and exactly
#       the one launchctl print. The nested `state = active` is not read.
ca_healthy
ca_expect "healthy -> ok for both files, the runner, its config and the running job" -- \
  "$ca_plist_ok" "$ca_wrapper_ok" "$ca_runner_ok" "$ca_config_ok" "$ca_running" \
  "$(launchd_definition_line "CI runner autostart")" \
  ! "CI runner autostart job not checked" "not loaded" "loaded but" "CI runner autostart: how the run" "$ca_on_battery"
if ca_calls_are "$ca_print_call"; then
  ok "test passed: CI runner autostart check runs only the one launchctl print"
else
  cat "$ca_state/calls" >&2
  fail "test failed: CI runner autostart check must run exactly launchctl print $ca_domain/$ca_label"
  status=1
fi
# CA-1b) on battery the job runs too, and what it does then is said (#786).
ca_healthy
printf "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t80%%; discharging\n" > "$ca_state/power"
ca_expect "running on battery -> ok, and what the job does then" -- "$ca_running" "$ca_on_battery"
# CA-2) not loaded (exit 113) -> item naming the bootstrap.
ca_healthy
: > "$ca_state/print-out"
printf '113' > "$ca_state/print-rc"
ca_expect "not loaded -> item naming the bootstrap" -- \
  "[info] - CI runner autostart job not loaded: launchd loads it at the next login unless a person disabled it (launchctl disable); to start it now a person runs launchctl bootstrap $ca_domain $(shell_quote_safe "$ca_plist")" \
  ! "$ca_running" "CI runner autostart job not checked"
# CA-3) loaded, between restarts -> warn with the last exit code and the log.
ca_healthy
ca_print 'not running' 1 > "$ca_state/print-out"
ca_expect "loaded but not running -> warn with the last exit code" -- \
  "[warn] CI runner autostart: job $ca_label is loaded but not running (last run: exit 1); launchd starts it again after 60s, and the wrapper writes why it stopped to $ca_log" \
  ! "$ca_running"
# CA-3b) running, with neither a code nor a signal of the run before -> the
#        running line, and that the end is not checked.
ca_healthy
sed -i.bak '/last exit code/d' "$ca_state/print-out"
ca_expect "running, how the run before ended not shown -> ok and a warn" -- "$ca_running" \
  "[warn] CI runner autostart: how the run of job $ca_label before this one ended is not checked: launchctl print shows neither an exit code nor a signal"
# CA-4) launchctl print failing otherwise -> not checked, never not loaded.
ca_healthy
printf '5' > "$ca_state/print-rc"
ca_expect "launchctl print failing -> not checked" -- \
  "[warn] CI runner autostart job not checked: launchctl print failed (exit 5)" \
  ! "not loaded" "$ca_running"
# CA-5) an answer without a top-level state line -> not checked.
ca_healthy
printf '%s = {\n\tendpoints = {\n\t\tstate = active\n\t}\n}\n' "$ca_domain/$ca_label" > "$ca_state/print-out"
ca_expect "no top-level state line -> not checked" -- \
  "[warn] CI runner autostart job not checked: launchctl print showed no state line" \
  ! "$ca_running"
# CA-6) a managed file missing -> action naming the apply, nothing probed.
ca_healthy
rm -f "$ca_plist"
ca_expect "plist missing -> action naming the apply" -- \
  "[warn] CI runner autostart plist missing: $ca_plist (ci-runner-autostart module)" \
  "        \$ chezmoi apply $(printf '%q' "$ca_plist")" \
  "$ca_wrapper_ok" ! "$ca_running" "not loaded"
ca_healthy
chmod 644 "$ca_wrapper"
: > "$ca_state/calls"
ca_expect "wrapper not executable -> action naming the apply" -- \
  "[warn] CI runner autostart wrapper missing or not executable: $ca_wrapper (ci-runner-autostart module)" \
  "        \$ chezmoi apply $(printf '%q' "$ca_wrapper")" \
  "$ca_plist_ok" ! "$ca_running"
if [[ -s "$ca_state/calls" ]]; then
  cat "$ca_state/calls" >&2
  fail "test failed: with a managed file missing the job must not be probed"
  status=1
fi
# CA-7) the runner missing -> warn; the config absent -> item; the config
#       a directory -> warn.
ca_healthy
rm -f "$ca_runner"
ca_expect "runner missing -> warn" -- \
  "[warn] CI runner autostart: runner body $ca_runner missing, or not a file this user can read and execute (agent-tools sync deploys it); the wrapper does not start without it" \
  ! "$ca_runner_ok"
ca_healthy
rm -f "$ca_config"
ca_expect "config absent -> item" -- \
  "[info] - CI runner autostart: runner config $ca_config absent — the wrapper starts neither the VM nor serve until a person writes it (agent-tools docs/ci-runner.md)" \
  ! "$ca_config_ok"
# CA-7b) without the config the wrapper ends with 0 each time launchd starts
#        it: an item, no warning (#815). Any other end, and the same end with
#        a config that is there or is no file, stay the warning of CA-3.
ca_idle="[info] - CI runner autostart: job $ca_label is loaded, and has nothing to do without the runner config: launchd starts the wrapper every 60s, and it ends at once (not running, last run: exit 0)"
ca_stopped() { printf '[warn] CI runner autostart: job %s is loaded but not running (last run: exit %s); launchd starts it again after 60s, and the wrapper writes why it stopped to %s\n' "$ca_label" "$1" "$ca_log"; }
ca_healthy
rm -f "$ca_config"
ca_print 'not running' 0 > "$ca_state/print-out"
ca_expect "config absent, the job between two starts -> item, no warning" -- "$ca_idle" ! "is loaded but"
ca_print 'not running' 1 > "$ca_state/print-out"
ca_expect "config absent, the last run failed -> warn" -- \
  "$(ca_stopped 1)" ! "has nothing to do"
ca_healthy
ca_print 'not running' 0 > "$ca_state/print-out"
ca_expect "config present, the last run ended with 0 -> warn" -- \
  "$(ca_stopped 0)" ! "has nothing to do"
rm -f "$ca_config"
mkdir "$ca_config"
ca_expect "config a directory, the last run ended with 0 -> warn" -- \
  "$(ca_stopped 0)" ! "has nothing to do"
ca_healthy
rm -f "$ca_config"
mkdir "$ca_config"
ca_expect "config a directory -> warn" -- \
  "[warn] CI runner autostart: runner config $ca_config could not be checked or is not a regular file — serve accepts only a regular file of this user (agent-tools docs/ci-runner.md)" \
  ! "$ca_config_ok" "config $ca_config absent"
# CA-8) the config's directory not searchable -> warn, never absent.
if [[ "$(id -u)" != "0" ]]; then
  ca_healthy
  chmod 000 "${ca_config%/*}"
  ca_expect "config dir not searchable -> warn, never absent" -- \
    "[warn] CI runner autostart: runner config $ca_config could not be checked or is not a regular file — serve accepts only a regular file of this user (agent-tools docs/ci-runner.md)" \
    ! "config $ca_config absent" "$ca_config_ok"
  chmod 755 "${ca_config%/*}"
fi
# CA-9) launchctl not on PATH -> item, nothing probed. The PATHs: yq and
#       git, the host stubs, and a copy of the system dirs without
#       launchctl.
ca_tools="$fixture_home/ca-tools"
ca_sysbin="$fixture_home/ca-sysbin"
mkdir -p "$ca_tools" "$ca_sysbin"
ln -sf "$(command -v yq)" "$ca_tools/yq"
ln -sf "$(command -v git)" "$ca_tools/git"
for host_tool in op herdr codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$ca_tools/$host_tool"
done
ln -s /bin/* "$ca_sysbin/"
ln -sf /usr/bin/* "$ca_sysbin/"
rm -f "$ca_sysbin/launchctl"
ca_healthy
doctor_expect "CI runner autostart without launchctl on PATH -> item, nothing probed" ca_doctor "$ca_tools:$ca_sysbin" personal -- \
  "$ca_plist_ok" "[info] - CI runner autostart job not checked: launchctl not on PATH (not macOS?)" \
  ! "$ca_running" "not loaded"
if [[ -s "$ca_state/calls" ]]; then
  cat "$ca_state/calls" >&2
  fail "test failed: without launchctl on PATH the fake launchctl must not have been called"
  status=1
fi
# CA-10) work does not list the module: a plist left in place -> action
#        naming bootout and rm (launchd still loads it at every login); none
#        -> not managed. Nothing probed either way.
ca_healthy
ca_left="CI runner autostart plist left in place: $ca_plist (ci-runner-autostart module inactive for profile work) — launchd still loads it at every login"
ca_bootout="        \$ launchctl bootout $ca_domain/$ca_label   # if it is loaded"
ca_rm="        \$ rm -i $(printf '%q' "$ca_plist")"
doctor_expect "CI runner autostart work with a plist left in place -> action naming bootout and rm" ca_doctor "$ca_path" work -- \
  "[warn] $ca_left" "$ca_bootout" "$ca_rm" \
  ! "$ca_plist_ok"
# The managed plist carries the managed-by header, so the orphan scan sees
# it too: under --actions-only its removal is still one step, after the
# bootout (Codex review on PR #731).
ca_rc=0
ca_out="$(env -i PATH="$ca_path" HOME="$ca_home" "$SCRIPT_DIR/doctor.sh" work --actions-only 2>&1)" || ca_rc=$?
if [[ "$ca_rc" -eq 0 ]] && leftover_plist_actions_ok "$ca_out" "$ca_left" "$ca_bootout" "$ca_rm"; then
  ok "test passed: CI runner autostart plist left in place is one action under --actions-only, bootout then its only rm"
else
  printf '%s\n' "${ca_out:-<no output>}" >&2
  fail "test failed: --actions-only must carry the CI runner autostart plist left in place as one action, bootout then rm, and no other rm of it (exit $ca_rc)"
  status=1
fi
rm -f "$ca_plist"
doctor_expect "CI runner autostart work without a plist -> not managed" ca_doctor "$ca_path" work -- \
  "[ok] CI runner autostart not managed (ci-runner-autostart module inactive for profile work)" \
  ! "left in place"
if [[ -s "$ca_state/calls" ]]; then
  cat "$ca_state/calls" >&2
  fail "test failed: an inactive ci-runner-autostart module must not probe launchctl"
  status=1
fi
rm -rf "$ca_home" "$ca_fakebin" "$ca_state" "$ca_tools" "$ca_sysbin"

# SDH) Stream Deck heal's launchd job and record (streamdeck-heal module,
#      #653). With both managed files present doctor reads the job's state
#      from `launchctl print gui/<uid>/local.dotfiles.streamdeck-heal` (a
#      PATH-front fake that answers from files and logs every call): loaded
#      with last exit code 0 -> ok; not loaded (113) -> item naming the
#      bootstrap; another last exit code -> warn; an answer without the
#      job's state line -> not checked. A managed file missing ->
#      action naming the apply, and the job is not asked about. The wrapper's
#      stop file -> action naming the rm; its last record -> item; a history
#      this user cannot write -> action giving the write permission back
#      (its attempts still count; sweep #715). The module-inactive profile
#      (work): a plist left in place -> action naming bootout and rm, also
#      under --actions-only (#720). The tool and record states are in
#      test-streamdeck-heal.sh.
sdh_home="$fixture_home/sdh"
sdh_fakebin="$fixture_home/sdhfake"
sdh_state="$fixture_home/sdhstate"
sdh_label="local.dotfiles.streamdeck-heal"
sdh_domain="gui/$(id -u)"
sdh_plist="$sdh_home/Library/LaunchAgents/$sdh_label.plist"
sdh_wrapper="$sdh_home/.config/dotfiles/streamdeck-heal"
sdh_sd="$sdh_home/.local/state/dotfiles"
mkdir -p "${sdh_plist%/*}" "${sdh_wrapper%/*}" "$sdh_fakebin" "$sdh_state"
cat > "$sdh_fakebin/launchctl" <<SH
#!/bin/sh
d=$(shell_single_quote "$sdh_state")
printf 'launchctl %s\n' "\$*" >> "\$d/calls"
case "\$*" in
  "print $sdh_domain/$sdh_label")
    [ -e "\$d/print-out" ] && cat "\$d/print-out"
    exit "\$(cat "\$d/print-rc")"
    ;;
esac
exit 97
SH
chmod +x "$sdh_fakebin/launchctl"
# sdh_ready STATE LAST — both managed files in place, the job loaded with
# STATE and LAST as its top-level lines; no stop file and no record. The
# call log starts empty.
sdh_ready() {
  cp "$DOTFILES_ROOT/private_Library/private_LaunchAgents/$sdh_label.plist" "$sdh_plist"
  cp "$DOTFILES_ROOT/private_dot_config/dotfiles/executable_streamdeck-heal" "$sdh_wrapper"
  chmod 755 "$sdh_wrapper"
  rm -rf "${sdh_sd:?}"
  launchd_print "$sdh_label" "$sdh_plist" "$1" "last exit code = $2" > "$sdh_state/print-out"
  printf '0' > "$sdh_state/print-rc"
  : > "$sdh_state/calls"
}
sdh_doctor() {
  env -i PATH="$1" HOME="$sdh_home" "$SCRIPT_DIR/doctor.sh" "$2"
}
sdh_expect() {
  doctor_expect "Stream Deck heal $1" sdh_doctor "$sdh_fakebin:$PATH" personal "${@:2}"
}
sdh_print_call="launchctl print $sdh_domain/$sdh_label"
sdh_ready "not running" 0
sdh_expect "job loaded, last exit 0 -> ok, and nothing re-enumerated yet" -- \
  "[ok] Stream Deck heal: managed $sdh_plist present" \
  "[ok] Stream Deck heal: managed wrapper $sdh_wrapper present and executable" \
  "[ok] Stream Deck heal: job $sdh_label is loaded (not running, last run: exit 0)" \
  "$(launchd_definition_line "Stream Deck heal")" \
  "[info] - Stream Deck heal: nothing re-enumerated yet (no $sdh_sd/streamdeck-heal.log)" \
  ! "Stream Deck heal stopped" "Stream Deck heal job not"
if [[ "$(cat "$sdh_state/calls")" == "$sdh_print_call" ]]; then
  ok "test passed: Stream Deck heal asks launchctl exactly print $sdh_domain/$sdh_label"
else
  cat "$sdh_state/calls" >&2
  fail "test failed: Stream Deck heal must run exactly launchctl print $sdh_domain/$sdh_label"
  status=1
fi
# The plist changed after launchd read it (#765): the job runs on by the
# older definition -> action with bootout and bootstrap right after it, and
# doctor itself only asks launchctl print, once. An answer of a form it does
# not know is not compared, and so is a plist. (Without plutil neither is.)
if command -v plutil >/dev/null 2>&1; then
  sdh_ready "not running" 0
  sed -i.bak 's/run interval = 30/run interval = 86400/' "$sdh_state/print-out"
  sdh_bootout="        \$ launchctl bootout $sdh_domain/$sdh_label   # stops a run in progress"
  sdh_bootstrap="        \$ launchctl bootstrap $sdh_domain $(shell_quote_safe "$sdh_plist")"
  sdh_rc=0
  sdh_out="$(sdh_doctor "$sdh_fakebin:$PATH" personal 2>&1)" || sdh_rc=$?
  if [[ "$sdh_rc" -eq 0 && "$(cat "$sdh_state/calls")" == "$sdh_print_call" ]] \
    && steps_consecutive "$sdh_out" "$sdh_bootout" "$sdh_bootstrap" \
    && expect_report "$sdh_out" \
      "[warn] Stream Deck heal: launchd runs $sdh_label by an older definition than $sdh_plist (not the same: interval); it reads the plist again when the job is loaded again, or at the next login" \
      ! "definition is the plist's"; then
    ok "test passed: an older definition loaded -> action naming bootout, then bootstrap, and doctor runs only launchctl print"
  else
    printf '%s\n' "$sdh_out" >&2
    cat "$sdh_state/calls" >&2
    fail "test failed: an older definition loaded -> action naming bootout, then bootstrap, and doctor runs only launchctl print (exit $sdh_rc)"
    status=1
  fi
  sdh_unread="[warn] Stream Deck heal: the loaded definition is not compared with the plist: the answer of launchctl print is not whole, or has a line doctor does not know (launchd_loaded_definition in scripts/lib-policy.sh lists those it knows)"
  sed -i.bak '/arguments = {/d' "$sdh_state/print-out"
  sdh_expect "an answer without the arguments -> the definition not compared" -- \
    "$sdh_unread" ! "older definition" "definition is the plist's"
  # A PATH loaded with a line break at its end differs from the plist's only
  # by an empty line, which the probe must hand on.
  sdh_ready "not running" 0
  sed -i.bak 's#PATH => .*#&\'$'\n''#' "$sdh_state/print-out"
  sdh_expect "a PATH that ends in a line break -> the definition not compared" -- \
    "$sdh_unread" ! "older definition" "definition is the plist's"
  sdh_ready "not running" 0
  sed -i.bak 's#<integer>30</integer>#<string>30</string>#' "$sdh_plist"
  sdh_expect "a plist with a value of another type -> the definition not compared" -- \
    "[warn] Stream Deck heal: the loaded definition is not compared with the plist: $sdh_plist could not be read, is not the plist of $sdh_label, or holds a value of a form doctor does not compare" \
    ! "older definition" "definition is the plist's"
else
  ok "test skipped: comparing the loaded definition needs plutil (macOS)"
fi
sdh_ready "not running" 0
printf '113' > "$sdh_state/print-rc"
sdh_expect "job not loaded -> item naming the bootstrap" -- \
  "[info] - Stream Deck heal job not loaded: launchd loads it at the next login unless a person disabled it (launchctl disable); to start it now a person runs launchctl bootstrap $sdh_domain $(shell_quote_safe "$sdh_plist")"
sdh_ready "not running" 2
sdh_expect "job's last run exited 2 -> warn" -- \
  "~[warn] Stream Deck heal: job $sdh_label is loaded, but its last run ended with exit 2 "
# A run ended by a signal has no exit code line: warned as a failure. An
# answer with neither line is not read as a run that went well (#765).
sdh_ready "not running" 0
printf '%s = {\n\tstate = not running\n\tlast terminating signal = Killed: 9\n}\n' "$sdh_domain/$sdh_label" > "$sdh_state/print-out"
sdh_expect "job's last run ended by a signal -> warn" -- \
  "~[warn] Stream Deck heal: job $sdh_label is loaded, but its last run ended with signal Killed: 9 " \
  ! "[ok] Stream Deck heal: job"
printf '%s = {\n\tstate = not running\n}\n' "$sdh_domain/$sdh_label" > "$sdh_state/print-out"
sdh_expect "neither an exit code nor a signal -> not checked, never ok" -- \
  "[warn] Stream Deck heal: job $sdh_label is loaded (not running), but how its last run ended is not checked: launchctl print shows neither an exit code nor a signal" \
  ! "[ok] Stream Deck heal: job"
sdh_ready "not running" 0
printf '%s = {\n\tprogram = /bin/sh\n}\n' "$sdh_domain/$sdh_label" > "$sdh_state/print-out"
sdh_expect "an answer without a state line -> not checked, never ok" -- \
  "[warn] Stream Deck heal job not checked: launchctl print showed no state line" \
  ! "Stream Deck heal: job"
sdh_ready "not running" 0
rm -f "$sdh_plist"
sdh_expect "plist missing -> action naming the apply" -- \
  "[warn] Stream Deck heal plist missing: $sdh_plist (streamdeck-heal module)" \
  "        \$ chezmoi apply $(shell_quote_safe "$sdh_plist")" \
  ! "Stream Deck heal: job" "Stream Deck heal job"
sdh_ready "not running" 0
rm -f "$sdh_wrapper"
sdh_expect "wrapper missing -> action naming the apply" -- \
  "[warn] Stream Deck heal wrapper missing or not executable: $sdh_wrapper (streamdeck-heal module)" \
  "        \$ chezmoi apply $(shell_quote_safe "$sdh_wrapper")" \
  ! "Stream Deck heal: job" "Stream Deck heal job"
if [[ ! -s "$sdh_state/calls" ]]; then
  ok "test passed: Stream Deck heal with a managed file missing asks launchctl nothing"
else
  cat "$sdh_state/calls" >&2
  fail "test failed: with a managed file missing the Stream Deck heal job must not be probed"
  status=1
fi
sdh_ready "not running" 0
mkdir -p "$sdh_sd"
printf '1765000200 2026-12-06T03:03:20Z stopped after 3 re-enumerations in 30 minutes\n' > "$sdh_sd/streamdeck-heal.log"
: > "$sdh_sd/streamdeck-heal.stopped"
sdh_expect "stop file -> action naming the rm, and the last record" -- \
  "[info] - Stream Deck heal: last record: 2026-12-06T03:03:20Z stopped after 3 re-enumerations in 30 minutes" \
  "        \$ rm $(printf '%q' "$sdh_sd/streamdeck-heal.stopped")"
sdh_ready "not running" 0
mkdir -p "$sdh_sd"
printf '1765000000 2026-12-06T03:00:00Z reenumerate before=0x100\n' > "$sdh_sd/streamdeck-heal.log"
chmod 444 "$sdh_sd/streamdeck-heal.log"
if [[ -w "$sdh_sd/streamdeck-heal.log" ]]; then
  ok "test skipped: Stream Deck heal unwritable history (this user writes a mode-444 file)"
else
  sdh_expect "a history this user cannot write -> action giving the write permission back" -- \
    "[warn] Stream Deck heal history cannot be written by this user, so the wrapper re-enumerates nothing (it records each attempt there before the tool runs): give the write permission back, which keeps the attempts it counts" \
    "        \$ chmod u+w $(printf '%q' "$sdh_sd/streamdeck-heal.log")"
fi
chmod 644 "$sdh_sd/streamdeck-heal.log"
# work does not list the module (#720): a plist left in place -> action
# naming bootout and rm, in the full report and under --actions-only
# (launchd still loads it at every login, and removing the file alone
# leaves a loaded job running); none -> not managed. Nothing probed.
sdh_ready "not running" 0
sdh_left="Stream Deck heal plist left in place: $sdh_plist (streamdeck-heal module inactive for profile work) — launchd still loads it at every login"
sdh_bootout="        \$ launchctl bootout $sdh_domain/$sdh_label   # if it is loaded"
sdh_rm="        \$ rm -i $(printf '%q' "$sdh_plist")"
doctor_expect "Stream Deck heal work with a plist left in place -> action naming bootout and rm" sdh_doctor "$sdh_fakebin:$PATH" work -- \
  "[warn] $sdh_left" "$sdh_bootout" "$sdh_rm" \
  ! "[ok] Stream Deck heal: managed" "Stream Deck heal not managed"
sdh_rc=0
sdh_out="$(env -i PATH="$sdh_fakebin:$PATH" HOME="$sdh_home" "$SCRIPT_DIR/doctor.sh" work --actions-only 2>&1)" || sdh_rc=$?
if [[ "$sdh_rc" -eq 0 ]] && leftover_plist_actions_ok "$sdh_out" "$sdh_left" "$sdh_bootout" "$sdh_rm"; then
  ok "test passed: Stream Deck heal plist left in place is one action under --actions-only, bootout then its only rm"
else
  printf '%s\n' "${sdh_out:-<no output>}" >&2
  fail "test failed: --actions-only must carry the Stream Deck heal plist left in place as one action, bootout then rm, and no other rm of it (exit $sdh_rc)"
  status=1
fi
rm -f "$sdh_plist"
doctor_expect "Stream Deck heal work without a plist -> not managed" sdh_doctor "$sdh_fakebin:$PATH" work -- \
  "[info] - Stream Deck heal not managed for profile work (streamdeck-heal module inactive)" \
  ! "left in place"
if [[ -s "$sdh_state/calls" ]]; then
  cat "$sdh_state/calls" >&2
  fail "test failed: an inactive streamdeck-heal module must not probe launchctl"
  status=1
fi
rm -rf "${sdh_home:?}" "${sdh_fakebin:?}" "${sdh_state:?}"

# PA) private-backup auto (private-backup-auto module, #671). doctor stays
#     report-only / exit 0. With both managed files present doctor reports
#     them, the destination file (its form only: the path in it is never
#     printed, and the destination is never touched), the wrapper's record
#     and the job's state from `launchctl print gui/<uid>/<label>`. Loaded and
#     not running is the healthy state between runs. It must tell apart: the
#     destination file absent (item: not configured; the record is shown
#     without an age warning), the last complete backup over 14 days old
#     (warn), a last run that failed, stopped or was incomplete (warn), no
#     complete backup yet (warn), an unreadable record (warn), a destination
#     file of the wrong form (warn), not loaded (exit 113: item naming the
#     bootstrap). A managed file missing -> action naming the apply, nothing
#     probed. The module-inactive profile (work): a plist left in place ->
#     action naming bootout and rm; none -> not managed; nothing probed.
#     launchctl is a PATH-front fake as in CA.
pa_home="$fixture_home/pa"
pa_fakebin="$fixture_home/pafake"
pa_state="$fixture_home/pastate"
pa_label="local.dotfiles.private-backup"
pa_domain="gui/$(id -u)"
pa_plist="$pa_home/Library/LaunchAgents/$pa_label.plist"
pa_wrapper="$pa_home/.config/dotfiles/private-backup-auto"
pa_dest_file="$pa_home/.config/dotfiles/private-backup-auto.local"
pa_record="$pa_home/.local/state/dotfiles/private-backup-auto.json"
pa_log="$pa_home/Library/Logs/dotfiles-private-backup.log"
pa_dest="$fixture_home/pa-destination-never-printed"
pa_archive="private-backup-auto-20261129T030000Z-0123abcd.age"
mkdir -p "${pa_plist%/*}" "${pa_wrapper%/*}" "${pa_record%/*}" "$pa_fakebin" "$pa_state"
cat > "$pa_fakebin/launchctl" <<SH
#!/bin/sh
d=$(shell_single_quote "$pa_state")
printf 'launchctl %s\n' "\$*" >> "\$d/calls"
case "\$*" in
  "print $pa_domain/$pa_label")
    [ -e "\$d/print-out" ] && cat "\$d/print-out"
    exit "\$(cat "\$d/print-rc")"
    ;;
esac
exit 97
SH
chmod +x "$pa_fakebin/launchctl"
# pa_write_record RESULT EXIT ARCHIVE DAYS_AGO ARCHIVES [PENDING] — the
# wrapper's record; DAYS_AGO "" means no complete backup yet. Times are the
# UTC times of their epochs, as the wrapper writes them: the attempt is at
# 2026-11-30T03:00:00Z, except for a complete run, whose attempt is its
# complete backup. The two times are left in pa_attempt_at and
# pa_complete_at.
pa_attempt_at="" pa_complete_at=""
pa_utc() {
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}
pa_write_record() {
  local epoch=0 attempt_epoch=1796007600
  pa_complete_at=""
  if [[ -n "$4" ]]; then
    epoch=$(($(date +%s) - $4 * 86400 - 600))
    pa_complete_at="$(pa_utc "$epoch")"
  fi
  [[ "$1" == complete ]] && attempt_epoch="$epoch"
  pa_attempt_at="$(pa_utc "$attempt_epoch")"
  printf '{"schema_version": 1, "last_attempt": "%s", "last_attempt_epoch": %s, "last_attempt_day": "2026-11-30", "last_result": "%s", "last_exit": %s, "last_archive": "%s", "last_complete": "%s", "last_complete_epoch": %s, "archives": %s, "count_since": "2026-11-01T00:00:00Z", "pending_archive": "%s"}\n' \
    "$pa_attempt_at" "$attempt_epoch" "$1" "$2" "$3" "$pa_complete_at" "$epoch" "$5" "${6:-}" > "$pa_record"
}
# pa_run_ok_line — the ok line of the complete run pa_write_record wrote last.
pa_run_ok_line() {
  printf '[ok] private-backup auto: last run %s complete (archive: %s)' "$pa_attempt_at" "$pa_archive"
}
# pa_healthy — both managed files, a destination file, a complete run two
# days ago with 3 archives counted, and the job loaded between runs. The
# call log starts empty.
pa_healthy() {
  cp "$DOTFILES_ROOT/private_Library/private_LaunchAgents/$pa_label.plist" "$pa_plist"
  cp "$DOTFILES_ROOT/private_dot_config/dotfiles/executable_private-backup-auto" "$pa_wrapper"
  chmod 755 "$pa_wrapper"
  printf '%s\n' "$pa_dest" > "$pa_dest_file"
  pa_write_record complete 0 "$pa_archive" 2 3
  launchd_print "$pa_label" "$pa_plist" "not running" "last exit code = 0" > "$pa_state/print-out"
  printf '0' > "$pa_state/print-rc"
  : > "$pa_state/calls"
}
pa_doctor() {
  env -i PATH="$1" HOME="$pa_home" "$SCRIPT_DIR/doctor.sh" "$2"
}
pa_path="$pa_fakebin:$PATH"
pa_expect() {
  doctor_expect "private-backup auto $1" pa_doctor "$pa_path" personal "${@:2}"
}
pa_plist_ok="[ok] private-backup auto: managed $pa_plist present"
pa_wrapper_ok="[ok] private-backup auto: managed wrapper $pa_wrapper present and executable"
pa_dest_ok="[ok] private-backup auto: destination file $pa_dest_file present (one absolute path; the destination itself is not checked here)"
pa_count="[info] - private-backup auto: archives written by the job since 2026-11-01T00:00:00Z: 3 (its own count: the destination is never listed, and nothing deletes old archives)"
pa_loaded="[ok] private-backup auto: job $pa_label is loaded (not running, last run: exit 0)"
pa_not_configured="[info] - private-backup auto: not configured: the job does nothing until a person writes the destination directory's absolute path to $pa_dest_file (docs/private-backup.md)"
# PA-1) everything in place -> ok for each, the count as an item, exactly
#       the one launchctl print, and the destination's path never printed.
pa_healthy
pa_expect "healthy -> ok for both files, the destination file, the last run, the last complete backup and the loaded job" -- \
  "$pa_plist_ok" "$pa_wrapper_ok" "$pa_dest_ok" "$(pa_run_ok_line)" \
  "[ok] private-backup auto: last complete automatic backup $pa_complete_at (2 days ago)" \
  "$pa_count" "$pa_loaded" "$(launchd_definition_line "private-backup auto")" \
  ! "$pa_dest" "private-backup auto job not checked" "private-backup auto: not configured"
if [[ "$(cat "$pa_state/calls")" == "launchctl print $pa_domain/$pa_label" ]]; then
  ok "test passed: private-backup auto check runs only the one launchctl print"
else
  cat "$pa_state/calls" >&2
  fail "test failed: private-backup auto check must run exactly launchctl print $pa_domain/$pa_label"
  status=1
fi
# PA-2) no destination file (stopped) with an old record -> item, the record
#       shown without an age warning; not loaded (exit 113) -> item.
pa_healthy
rm -f "$pa_dest_file"
pa_write_record complete 0 "$pa_archive" 20 3
: > "$pa_state/print-out"
printf '113' > "$pa_state/print-rc"
pa_expect "not configured and not loaded -> items, no age warning" -- \
  "$pa_not_configured" \
  "[ok] private-backup auto: last complete automatic backup $pa_complete_at (20 days ago)" \
  "[info] - private-backup auto job not loaded: launchd loads it at the next login unless a person disabled it (launchctl disable); to start it now a person runs launchctl bootstrap $pa_domain $(shell_quote_safe "$pa_plist")" \
  ! "$pa_dest_ok" "days old, over" "$pa_loaded"
# PA-3) configured and the last complete backup 15 days old -> warn.
pa_healthy
pa_write_record complete 0 "$pa_archive" 15 3
pa_expect "last complete backup over 14 days -> warn" -- \
  "[warn] private-backup auto: the last complete automatic backup ($pa_complete_at) is 15 days old, over 14; see $pa_log" \
  "$(pa_run_ok_line)" ! "days ago)"
# PA-4) a run that stopped before private-backup.sh, with no complete backup
#       yet -> two warns; an incomplete run -> warn.
pa_healthy
pa_write_record failed null "" "" 0
pa_expect "stopped run and no complete backup -> warns" -- \
  "[warn] private-backup auto: last run 2026-11-30T03:00:00Z stopped before private-backup.sh; the wrapper tries again the next day, and $pa_log says why" \
  "[warn] private-backup auto: no complete automatic backup recorded yet; see $pa_log" \
  "[info] - private-backup auto: archives written by the job since 2026-11-01T00:00:00Z: 0 (its own count: the destination is never listed, and nothing deletes old archives)" \
  ! "complete (archive:" "last complete automatic backup 2"
pa_healthy
pa_write_record incomplete 0 "$pa_archive" 2 4
pa_expect "incomplete run -> warn" -- \
  "[warn] private-backup auto: last run 2026-11-30T03:00:00Z was INCOMPLETE (archive: $pa_archive): files can be missing from it; the wrapper tries again the next day, and $pa_log names the paths concerned and says why" \
  ! "complete (archive:"
# PA-5) an unreadable record and a destination file of the wrong form ->
#       warns, and the path in it is not printed.
pa_healthy
printf 'not json\n' > "$pa_record"
printf 'relative/%s\n' "${pa_dest##*/}" > "$pa_dest_file"
pa_expect "unreadable record and a relative destination -> warns" -- \
  "[warn] private-backup auto: record $pa_record unreadable (the wrapper moves it aside and starts a new count at its next run)" \
  "[warn] private-backup auto: destination file $pa_dest_file must hold one absolute directory path on one line; the wrapper stops and notifies until it does" \
  ! "$pa_dest_ok" "${pa_dest##*/}"
# PA-5b) a record of the right JSON but values of the wrong type or form
#        (schema 2, an archive name not of the wrapper's form, a count that is
#        a string) -> one warn naming the fields, and none of its values is
#        reported as a result.
pa_healthy
printf '{"schema_version": 2, "last_attempt": "2026-11-30T03:00:00Z", "last_attempt_epoch": 1, "last_attempt_day": "2026-11-30", "last_result": "complete", "last_exit": 0, "last_archive": "other.age", "last_complete": "2026-11-29T03:00:00Z", "last_complete_epoch": %s, "archives": "3", "count_since": "2026-11-01T00:00:00Z", "pending_archive": ""}\n' \
  "$(($(date +%s) - 2 * 86400))" > "$pa_record"
pa_expect "record of the wrong form -> one warn, no result reported" -- \
  "[warn] private-backup auto: record $pa_record has values of an unexpected form or that disagree (schema_version last_archive archives); none of it is reported as a result, and the wrapper moves it aside and starts a new count at its next run" \
  ! "last run 2026" "last complete automatic backup" "archives written by the job"
# PA-5c) a run recorded as started (stopped, or its result not recorded) ->
#        warn.
pa_healthy
pa_write_record started null "" 9 3 "$pa_archive"
pa_expect "run recorded as started -> warn" -- \
  "[warn] private-backup auto: last run 2026-11-30T03:00:00Z did not finish: it was stopped, its result could not be recorded, or it is running now; the wrapper tries again the next day and counts the archive it named if that is in the destination; see $pa_log" \
  "[ok] private-backup auto: last complete automatic backup $pa_complete_at (9 days ago)" \
  ! "complete (archive:"
# PA-5d) every field of the right form, but the last complete time is not
#        the time of its epoch (a time of January next to an epoch of two
#        days ago, which would read as recent) and the attempt's time is not
#        its epoch's -> one warn naming both, and the complete result whose
#        time is no longer its attempt's, no result reported.
pa_healthy
yq -i -p=json -o=json '.last_complete = "2026-01-01T00:00:00Z" | .last_attempt_epoch = 1' "$pa_record"
pa_expect "times that disagree with their epochs -> one warn, no result reported" -- \
  "[warn] private-backup auto: record $pa_record has values of an unexpected form or that disagree (last_attempt last_complete last_result); none of it is reported as a result, and the wrapper moves it aside and starts a new count at its next run" \
  ! "last run 2026" "last complete automatic backup" "archives written by the job"
# PA-5e) a complete result with exit 1 (the wrapper writes complete only
#        after exit 0) -> one warn naming last_result.
pa_healthy
yq -i -p=json -o=json '.last_exit = 1' "$pa_record"
pa_expect "complete result with exit 1 -> one warn, no result reported" -- \
  "[warn] private-backup auto: record $pa_record has values of an unexpected form or that disagree (last_result); none of it is reported as a result, and the wrapper moves it aside and starts a new count at its next run" \
  ! "complete (archive:" "last complete automatic backup"
# PA-5f) the record a symlink to a sound record -> unreadable, as the wrapper
#        reads it (it moves a symlink aside).
pa_healthy
mv "$pa_record" "$fixture_home/pa-record-target.json"
ln -s "$fixture_home/pa-record-target.json" "$pa_record"
pa_expect "record a symlink -> unreadable" -- \
  "[warn] private-backup auto: record $pa_record unreadable (the wrapper moves it aside and starts a new count at its next run)" \
  ! "complete (archive:" "last complete automatic backup"
rm -f "$pa_record" "$fixture_home/pa-record-target.json"
# PA-5g) a line break at the end of the last field (a started run's
#        pending_archive), which $(...) would strip -> unreadable.
pa_healthy
pa_write_record started null "" 9 3 "$pa_archive"
yq -i -p=json -o=json '.pending_archive = .pending_archive + "\n"' "$pa_record"
pa_expect "line break at the end of the last field -> unreadable" -- \
  "[warn] private-backup auto: record $pa_record unreadable (the wrapper moves it aside and starts a new count at its next run)" \
  ! "did not finish" "last complete automatic backup"
# PA-5h) a NUL in a string of the record (pending_archive), which $(...)
#        would drop -> unreadable; a NUL in the destination file -> of the
#        wrong form.
pa_healthy
pa_write_record started null "" 9 3 "$pa_archive"
sed 's/\.age"}/.age\\u0000"}/' "$pa_record" > "$pa_record.edit"
mv "$pa_record.edit" "$pa_record"
printf '%s\0\n' "$pa_dest" > "$pa_dest_file"
pa_expect "NUL in the record and in the destination file -> unreadable and wrong form" -- \
  "[warn] private-backup auto: record $pa_record unreadable (the wrapper moves it aside and starts a new count at its next run)" \
  "[warn] private-backup auto: destination file $pa_dest_file must hold one absolute directory path on one line; the wrapper stops and notifies until it does" \
  ! "$pa_dest_ok" "did not finish"
# PA-5i) a blank line after the destination path ($(...) would strip it)
#        -> of the wrong form.
pa_healthy
printf '%s\n\n' "$pa_dest" > "$pa_dest_file"
pa_expect "destination file with a blank line after the path -> wrong form" -- \
  "[warn] private-backup auto: destination file $pa_dest_file must hold one absolute directory path on one line; the wrapper stops and notifies until it does" \
  ! "$pa_dest_ok"
# PA-6) a managed file missing -> action naming the apply, nothing probed.
pa_healthy
rm -f "$pa_plist"
pa_expect "plist missing -> action naming the apply" -- \
  "[warn] private-backup auto plist missing: $pa_plist (private-backup-auto module)" \
  "        \$ chezmoi apply $(printf '%q' "$pa_plist")" \
  "$pa_wrapper_ok" ! "$pa_loaded" "not loaded"
if [[ -s "$pa_state/calls" ]]; then
  cat "$pa_state/calls" >&2
  fail "test failed: with a managed file missing the private-backup auto job must not be probed"
  status=1
fi
pa_healthy
rm -rf "${pa_wrapper%/*}"
pa_expect "wrapper and its directory missing -> action naming the apply with the parents" -- \
  "[warn] private-backup auto wrapper missing or not executable: $pa_wrapper (private-backup-auto module)" \
  "        \$ chezmoi apply -P $(shell_quote_safe "$pa_wrapper")" \
  ! "$pa_loaded" "not loaded"
mkdir -p "${pa_wrapper%/*}"
# PA-6b) the job's last run failed (#765). Exit 1, the wrapper's own answer to
#        a failure it recorded, is an item when the record holds one, and a
#        warn otherwise. A signal or another code is always a warn: the
#        failure in the record may be an older one. An answer with neither a
#        code nor a signal -> not checked.
pa_healthy
sed -i.bak 's/last exit code = 0/last exit code = 1/' "$pa_state/print-out"
pa_expect "failed run that the record does not tell of -> warn" -- \
  "$(pa_run_ok_line)" \
  "[warn] private-backup auto: job $pa_label is loaded, but its last run ended with exit 1, and the record above does not account for that; see $pa_log" \
  ! "[ok] private-backup auto: job"
pa_write_record failed 3 "" 2 3
pa_expect "failed run that the record tells of -> the record's warn, the job an item" -- \
  "[warn] private-backup auto: last run $pa_attempt_at failed (exit 3); the wrapper tries again the next day; see $pa_log" \
  "[info] - private-backup auto: job $pa_label is loaded (not running, last run: exit 1; the record above tells of a failure)" \
  ! "[ok] private-backup auto: job" "[warn] private-backup auto: job"
for pa_result in incomplete unknown; do
  pa_write_record "$pa_result" 0 "$pa_archive" 2 3
  case "$pa_result" in
    incomplete) pa_said="was INCOMPLETE" ;;
    unknown) pa_said="could not be confirmed" ;;
  esac
  pa_expect "exit 1 beside a record that says $pa_result -> the record's warn, the job an item" -- \
    "~[warn] private-backup auto: last run $pa_attempt_at $pa_said" \
    "[info] - private-backup auto: job $pa_label is loaded (not running, last run: exit 1; the record above tells of a failure)" \
    ! "[ok] private-backup auto: job" "[warn] private-backup auto: job"
done
pa_write_record started null "" 2 3 private-backup-auto-20261130T030000Z-0123abcd.age
pa_expect "exit 1 beside a record of a run that only started -> warn" -- \
  "[warn] private-backup auto: job $pa_label is loaded, but its last run ended with exit 1, and the record above does not account for that; see $pa_log" \
  ! "the record above tells of a failure"
pa_write_record failed 3 "" 2 3
sed -i.bak 's/last exit code = 1/last exit code = 78: EX_CONFIG/' "$pa_state/print-out"
pa_expect "another exit code beside a recorded failure -> warn" -- \
  "[warn] private-backup auto: job $pa_label is loaded, but its last run ended with exit 78: EX_CONFIG, and the record above does not account for that; see $pa_log" \
  ! "[ok] private-backup auto: job"
sed -i.bak 's/last exit code = .*/last terminating signal = Killed: 9/' "$pa_state/print-out"
pa_signal="[warn] private-backup auto: job $pa_label is loaded, but its last run ended with signal Killed: 9, and the record above does not account for that; see $pa_log"
pa_expect "a signal beside an older recorded failure -> warn" -- "$pa_signal" ! "[ok] private-backup auto: job"
pa_write_record started null "" 2 3 private-backup-auto-20261130T030000Z-0123abcd.age
pa_expect "a signal beside a record of a run that only started -> warn" -- "$pa_signal" \
  "[warn] private-backup auto: last run $pa_attempt_at did not finish: it was stopped, its result could not be recorded, or it is running now; the wrapper tries again the next day and counts the archive it named if that is in the destination; see $pa_log"
sed -i.bak '/last terminating signal/d' "$pa_state/print-out"
pa_expect "neither an exit code nor a signal -> not checked, never ok" -- \
  "[warn] private-backup auto: job $pa_label is loaded (not running), but how its last run ended is not checked: launchctl print shows neither an exit code nor a signal" \
  ! "[ok] private-backup auto: job"
# PA-6c) no record: an item while the destination file is new, a warn once it
#        is over 14 days old (#765); without the file, neither.
pa_healthy
rm -f "$pa_record"
pa_none="private-backup auto: no automatic run recorded"
pa_expect "no record, destination file new -> item" -- \
  "[info] - $pa_none yet (launchd starts the wrapper at the next login and daily at 12:00)" \
  ! "[warn] $pa_none"
touch -t "$(date -r "$(($(date +%s) - 15 * 86400 - 600))" +%Y%m%d%H%M.%S 2>/dev/null || date -d '15 days ago 10 minutes ago' +%Y%m%d%H%M.%S)" "$pa_dest_file"
pa_expect "no record, destination file 15 days old -> warn" -- \
  "[warn] $pa_none, although $pa_dest_file is 15 days old, over 14: the job does not run, or stops before it can write its record; see $pa_log" \
  ! "$pa_none yet"
# Neither that there is no record nor the age is guessed.
cat > "$pa_fakebin/stat" <<SH
#!/bin/sh
[ "\$3" != $(shell_single_quote "$pa_dest_file") ] || case "\$1 \$2" in "-f %m" | "-c %Y") exit 1 ;; esac
exec $(shell_single_quote "$(command -v stat)") "\$@"
SH
chmod +x "$pa_fakebin/stat"
pa_expect "no record, the destination file's time not readable -> not checked" -- \
  "[warn] $pa_none, and whether one is overdue is not checked: the modification time of $pa_dest_file could not be read" \
  ! "$pa_none yet" "$pa_none, although"
rm -f "$pa_fakebin/stat"
if [[ "$(id -u)" != "0" ]]; then
  chmod 000 "${pa_record%/*}"
  pa_expect "the record's directory cannot be entered -> not checked, never no record" -- \
    "[warn] private-backup auto: record $pa_record not checked: its directory cannot be entered" ! "$pa_none"
  chmod 700 "${pa_record%/*}"
  chmod 000 "${pa_dest_file%/*}"
  pa_expect "the destination file's directory cannot be entered -> not checked, never not configured" -- \
    "[warn] private-backup auto: destination file $pa_dest_file not checked: its directory cannot be entered" \
    "[warn] $pa_none, and whether one is overdue is not checked: the modification time of $pa_dest_file could not be read" \
    ! "private-backup auto: not configured"
  chmod 700 "${pa_dest_file%/*}"
fi
rm -f "$pa_dest_file"
pa_expect "no record and no destination file -> not configured only" -- "$pa_not_configured" ! "$pa_none"
# PA-7) work does not list the module: a plist left in place -> action
#       naming bootout and rm; none -> not managed. Nothing probed.
pa_healthy
pa_left="private-backup auto plist left in place: $pa_plist (private-backup-auto module inactive for profile work) — launchd still loads it at every login"
pa_bootout="        \$ launchctl bootout $pa_domain/$pa_label   # if it is loaded"
pa_rm="        \$ rm -i $(printf '%q' "$pa_plist")"
doctor_expect "private-backup auto work with a plist left in place -> action naming bootout and rm" pa_doctor "$pa_path" work -- \
  "[warn] $pa_left" "$pa_bootout" "$pa_rm" \
  ! "$pa_plist_ok"
# As CA-10: the orphan scan adds no second removal of the plist.
pa_rc=0
pa_out="$(env -i PATH="$pa_path" HOME="$pa_home" "$SCRIPT_DIR/doctor.sh" work --actions-only 2>&1)" || pa_rc=$?
if [[ "$pa_rc" -eq 0 ]] && leftover_plist_actions_ok "$pa_out" "$pa_left" "$pa_bootout" "$pa_rm"; then
  ok "test passed: private-backup auto plist left in place is one action under --actions-only, bootout then its only rm"
else
  printf '%s\n' "${pa_out:-<no output>}" >&2
  fail "test failed: --actions-only must carry the private-backup auto plist left in place as one action, bootout then rm, and no other rm of it (exit $pa_rc)"
  status=1
fi
rm -f "$pa_plist"
doctor_expect "private-backup auto work without a plist -> not managed" pa_doctor "$pa_path" work -- \
  "[ok] private-backup auto not managed (private-backup-auto module inactive for profile work)" \
  ! "left in place"
if [[ -s "$pa_state/calls" ]]; then
  cat "$pa_state/calls" >&2
  fail "test failed: an inactive private-backup-auto module must not probe launchctl"
  status=1
fi
rm -rf "$pa_home" "$pa_fakebin" "$pa_state"

# LP) every plist under ~/Library/LaunchAgents that a module declares (#765):
#     the orphan scan leaves its removal to the module's own section, so on a
#     profile without the module there must be one action for it, bootout then
#     its only rm. A launchd module added without that section fails here.
lp_home="$fixture_home/lp"
mkdir -p "$lp_home/Library/LaunchAgents"
lp_plists="$(yq -r '.modules[].paths[]' "$MODULES_FILE" | grep '^Library/LaunchAgents/.*\.plist$')"
while IFS= read -r lp_plist; do
  printf '<!-- Managed by chezmoi from kosako/dotfiles -->\n' > "$lp_home/$lp_plist"
done <<< "$lp_plists"
lp_rc=0
lp_out="$(env -i PATH="$PATH" HOME="$lp_home" "$SCRIPT_DIR/doctor.sh" work --actions-only 2>&1)" || lp_rc=$?
lp_bad=""
while IFS= read -r lp_plist; do
  lp_label="${lp_plist##*/}"
  lp_reason="$(sed -n "s|^\[info\] [0-9]*\. \(.* plist left in place: $lp_home/$lp_plist .*\)|\1|p" <<< "$lp_out")"
  [[ -n "$lp_reason" ]] && leftover_plist_actions_ok "$lp_out" "$lp_reason" \
    "        \$ launchctl bootout gui/$(id -u)/${lp_label%.plist}   # if it is loaded" \
    "        \$ rm -i $(shell_quote_safe "$lp_home/$lp_plist")" || lp_bad="$lp_bad $lp_plist"
done <<< "$lp_plists"
if [[ "$lp_rc" -eq 0 && "$(grep -c . <<< "$lp_plists")" -ge 3 && -z "$lp_bad" ]]; then
  ok "test passed: every declared launchd plist left on another profile is one action of its own section"
else
  printf '%s\n' "${lp_out:-<no output>}" >&2
  fail "test failed: a declared launchd plist left on another profile needs one action of its own section, bootout then rm (exit $lp_rc; missing:$lp_bad)"
  status=1
fi
rm -rf "$lp_home"

# UR) agent-tools usage reader (agent-tools-usage-reader module, #301).
#     doctor stays report-only / exit 0. Presence is its own check: missing
#     -> action naming mkdir + apply; a symlink to nothing -> absent-like
#     action; not a regular file -> action. Whether a present file meets the
#     contract is the wrapper's verdict (#303): under the
#     enableAgentToolsStatus opt-in doctor asks the deployed wrapper's --help
#     whether it knows [--check], then runs --check with XDG_CONFIG_HOME
#     removed (the managed file, even under a redirect) and maps exit 0 -> ok,
#     2 -> action with the reason line, 3 -> the missing action, an exit
#     outside that contract -> not checked; no opt-in, no wrapper, or an
#     older wrapper -> not checked. An absolute
#     XDG_CONFIG_HOME elsewhere -> redirect warn (a relative one is ignored,
#     as the wrapper does; ~/.config/ with a trailing slash, or a symlink to
#     it, is the same file); work (module inactive) -> neutral. The wrapper
#     is a fake driven by files in $ur_ctl. A canary in the config must never
#     reach the report (contents-blind), the reader must never run, and the
#     wrapper may run only as --help / --check, the latter never seeing
#     XDG_CONFIG_HOME (each breach leaves a marker in $ur_ran). Every run is
#     hermetic (`env -i`).
ur_home="$fixture_home/ur"
ur_config="$ur_home/.config/agent-tools/usage-reader.json"
ur_reader="$ur_home/go/bin/tacho"
ur_wrapper="$ur_home/.claude/agent-tools/scripts/personal-usage-reader"
ur_canary="canary-usage-reader-7f3c"
ur_doctor="$SCRIPT_DIR/doctor.sh"
# ur_doctor_run PROFILE [VAR=value...] — one hermetic run of $ur_doctor (read
# at call time: UR-7 points it at the opt-out copy).
ur_doctor_run() {
  local profile="$1"
  shift
  env -i PATH="$PATH" HOME="$ur_home" "$@" "$ur_doctor" "$profile"
}
# ur_expect LABEL PROFILE [VAR=value...] -- EXPECT_LINE... [! ABSENT_SUBSTRING...]
# doctor_expect on one ur_doctor_run run; the canary never may appear.
ur_expect() {
  doctor_expect "usage reader $1" ur_doctor_run "${@:2}" ! "$ur_canary"
}
# ur_write JSON — the config file's whole content.
ur_write() {
  mkdir -p "$(dirname "$ur_config")"
  printf '%s\n' "$1" > "$ur_config"
}
ur_ctl="$fixture_home/ur-ctl"
ur_ran="$fixture_home/ur-ran"
ur_asked="$fixture_home/ur-asked"
# ur_fake HELP_RC USAGE_LINE CHECK_RC [REASON] — how the fake wrapper answers
# --help (exit, first line) and --check (exit, stderr line), and a fresh
# record of what doctor asked it.
ur_fake() {
  printf '%s\n' "$1" > "$ur_ctl/help_rc"
  printf '%s\n' "$2" > "$ur_ctl/usage"
  printf '%s\n' "$3" > "$ur_ctl/check_rc"
  printf '%s' "${4:-}" > "$ur_ctl/reason"
  rm -rf "$ur_asked"
  mkdir -p "$ur_asked"
}
ur_usage="usage: personal-usage-reader [--help] [--check]"
ur_asked_check() {
  local label="$1" expected="$2"
  if [[ "$expected" == yes && -e "$ur_asked/check" ]] || [[ "$expected" == no && ! -e "$ur_asked/check" ]]; then
    ok "test passed: usage reader $label"
  else
    fail "test failed: usage reader $label (--check run: expected $expected)"
    status=1
  fi
}
ur_ok="[ok] usage reader config $ur_config present and accepted by personal-usage-reader --check (the agent-tools contract, argv[0] included; the reader itself not run)"
ur_unchecked="usage reader config $ur_config present; contract not checked"
ur_sync_step="        re-run the agent-tools sync (see the agent-tools README) so the current personal-usage-reader is deployed"
ur_apply_step="        \$ chezmoi apply $(printf '%q' "$ur_config")   # restores the managed content"
ur_install_step="        \$ ./scripts/install-packages.sh   # when the reason is the executable: dry-run first; --apply installs the catalog's tacho, the managed argv[0] under ~/go/bin"
ur_valid="{\"argv\": [\"$ur_reader\", \"$ur_canary\", \"--json\"], \"timeout_sec\": 20}"
ur_missing="[warn] usage reader config missing: $ur_config (agent-tools-usage-reader module) — agent-tools runs with no usage reader (assignment ignores the remaining budget; the maintenance sweep stays small)"
ur_redirect_line() {
  printf '%s' "[warn] usage reader: XDG_CONFIG_HOME in this environment points agent-tools at '$1', not the managed $ur_config — an agent started from here does not use the managed usage reader"
}
rm -rf "$ur_home" "$ur_ctl" "$ur_ran" "$ur_asked"
mkdir -p "$(dirname "$ur_reader")" "$(dirname "$ur_wrapper")" "$ur_ctl" "$ur_ran"
printf '#!/bin/sh\n: > %q\nexit 0\n' "$ur_ran/reader" > "$ur_reader"
chmod +x "$ur_reader"
cat > "$ur_wrapper" <<EOF
#!/bin/sh
case "\$*" in
  --help)
    : > $(printf '%q' "$ur_asked/help")
    cat $(printf '%q' "$ur_ctl/usage")
    exit "\$(cat $(printf '%q' "$ur_ctl/help_rc"))"
    ;;
  --check)
    : > $(printf '%q' "$ur_asked/check")
    if [ -n "\${XDG_CONFIG_HOME+set}" ]; then : > $(printf '%q' "$ur_ran/check-saw-xdg"); fi
    cat $(printf '%q' "$ur_ctl/reason") >&2
    exit "\$(cat $(printf '%q' "$ur_ctl/check_rc"))"
    ;;
esac
: > $(printf '%q' "$ur_ran/wrapper-without-check")
exit 0
EOF
chmod +x "$ur_wrapper"
ur_fake 0 "$ur_usage" 0
# UR-1) missing, with its directory -> action whose apply step brings the
#       parents, %q-escaped; presence needs no wrapper.
if ur_out="$(env -i PATH="$PATH" HOME="$ur_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" \
  && grep -Fxq -- "$ur_missing" <<< "$ur_out" \
  && ! grep -Fq "points agent-tools at" <<< "$ur_out" \
  && grep -Fxq -- "        \$ chezmoi apply -P $(shell_quote_safe "$ur_config")" <<< "$ur_out"; then
  ok "test passed: usage reader missing -> action with the apply step"
else
  printf '%s\n' "${ur_out:-<no output>}" >&2
  fail "test failed: usage reader missing -> expected the action line and the apply step"
  status=1
fi
ur_asked_check "missing -> --check not run" no
# UR-1a) missing with XDG_CONFIG_HOME naming ~/.config with a trailing slash:
#        the same location (no -ef possible while the file is missing), so no
#        redirect warn and the plain missing action.
ur_expect "missing + XDG_CONFIG_HOME=~/.config/ -> plain missing action, no redirect" \
  personal XDG_CONFIG_HOME="$ur_home/.config/" -- "$ur_missing" ! "points agent-tools at"
# UR-1b) missing while an absolute XDG_CONFIG_HOME points elsewhere: the
#        redirect is reported and the missing action does not claim the
#        "no usage reader" effect (the other file may hold one).
ur_expect "missing + XDG_CONFIG_HOME elsewhere -> redirect warn and redirect-aware missing action" \
  personal XDG_CONFIG_HOME="$ur_home/xdg" -- \
  "$(ur_redirect_line "$ur_home/xdg/agent-tools/usage-reader.json")" \
  "[warn] usage reader config missing: $ur_config (agent-tools-usage-reader module) — restoring it takes effect only once the redirect above is gone" \
  ! "assignment ignores the remaining budget"
# UR-2) --check accepts -> ok, values never shown.
ur_write "$ur_valid"
ur_fake 0 "$ur_usage" 0
ur_expect "--check exit 0 -> ok" personal -- "$ur_ok" ! "contract not checked"
ur_asked_check "--check exit 0 -> --check run" yes
# UR-2b) doctor adopts the wrapper's verdict instead of judging the shape
#        itself: a file that is not JSON but that --check accepts is ok.
ur_write "not json $ur_canary"
ur_expect "--check accepts a non-JSON file -> ok (the wrapper decides, not doctor)" personal -- "$ur_ok"
ur_write "$ur_valid"
# UR-2c) a relative XDG_CONFIG_HOME is ignored (as the wrapper does).
ur_expect "relative XDG_CONFIG_HOME -> ignored, ok" personal XDG_CONFIG_HOME="rel/config" -- \
  "$ur_ok" ! "points agent-tools at"
# UR-2d) XDG_CONFIG_HOME through a symlink to ~/.config is the same file
#        (-ef): no redirect warning (#307).
ln -s "$ur_home/.config" "$ur_home/config-alias"
ur_expect "XDG_CONFIG_HOME through a symlink to ~/.config -> same file, ok" personal XDG_CONFIG_HOME="$ur_home/config-alias" -- \
  "$ur_ok" ! "points agent-tools at"
rm -f "$ur_home/config-alias"
# UR-3) --check rejects -> action carrying the reason without the wrapper's
#       name prefix, then the apply and the install steps.
ur_fake 0 "$ur_usage" 2 "personal-usage-reader: unknown key in the config"
if ur_out="$(env -i PATH="$PATH" HOME="$ur_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" \
  && grep -Fxq -- "[warn] usage reader config $ur_config rejected by personal-usage-reader --check (unknown key in the config) — personal-usage-reader fails (exit 2), so agent-tools reads no budget" <<< "$ur_out" \
  && steps_consecutive "$ur_out" "$ur_apply_step" "$ur_install_step" \
  && ! grep -Fq "$ur_canary" <<< "$ur_out"; then
  ok "test passed: usage reader --check exit 2 -> action with the reason, then the apply and install steps"
else
  printf '%s\n' "${ur_out:-<no output>}" >&2
  fail "test failed: usage reader --check exit 2 -> expected the action with the reason and the apply step immediately followed by the install step"
  status=1
fi
# UR-3b) terminal control in the reason is shown as ? (another repo's output,
#        through display_safe, #335).
ur_fake 0 "$ur_usage" 2 "personal-usage-reader: bad"$'\033'"[31m value"$'\r'
ur_expect "--check reason with terminal control -> shown as ?" personal -- \
  "[warn] usage reader config $ur_config rejected by personal-usage-reader --check (bad?[31m value?) — personal-usage-reader fails (exit 2), so agent-tools reads no budget"
# UR-3c) no reason line -> the action without a parenthesis.
ur_fake 0 "$ur_usage" 2
ur_expect "--check exit 2 without a reason -> action without a parenthesis" personal -- \
  "[warn] usage reader config $ur_config rejected by personal-usage-reader --check — personal-usage-reader fails (exit 2), so agent-tools reads no budget"
# UR-3d) rejected under a redirect: --check still judges the managed file (it
#        runs without XDG_CONFIG_HOME), while the wrapper agent-tools runs
#        reads the other file, so the action must not claim it fails (Codex
#        review, PR #302).
ur_fake 0 "$ur_usage" 2 "personal-usage-reader: unknown key in the config"
ur_expect "rejected + XDG_CONFIG_HOME elsewhere -> redirect-aware action" \
  personal XDG_CONFIG_HOME="$ur_home/xdg" -- \
  "$(ur_redirect_line "$ur_home/xdg/agent-tools/usage-reader.json")" \
  "[warn] usage reader config $ur_config rejected by personal-usage-reader --check (unknown key in the config) — fixing it takes effect only once the redirect above is gone" \
  ! "personal-usage-reader fails"
ur_asked_check "rejected + XDG_CONFIG_HOME elsewhere -> --check run" yes
# UR-4) --check exit 3 is the contract's "no config file" (the file went away
#       after doctor's presence check) -> the missing action with the same
#       apply step (Codex review R1, PR #324).
ur_fake 0 "$ur_usage" 3 "personal-usage-reader: no config file"
if ur_out="$(env -i PATH="$PATH" HOME="$ur_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" \
  && grep -Fxq -- "[warn] usage reader config $ur_config absent per personal-usage-reader --check (exit 3), though doctor found it a moment earlier — agent-tools runs with no usage reader (assignment ignores the remaining budget; the maintenance sweep stays small)" <<< "$ur_out" \
  && grep -Fxq -- "        \$ chezmoi apply $(shell_quote_safe "$ur_config")" <<< "$ur_out" \
  && ! grep -Fq "contract not checked" <<< "$ur_out"; then
  ok "test passed: usage reader --check exit 3 -> missing action with the apply step"
else
  printf '%s\n' "${ur_out:-<no output>}" >&2
  fail "test failed: usage reader --check exit 3 -> expected the absent action and the apply step"
  status=1
fi
# UR-4b) an exit outside the contract (0 / 2 / 3) is no verdict -> not checked.
ur_fake 0 "$ur_usage" 1
ur_expect "--check exit 1 -> not checked" personal -- \
  "[warn] $ur_unchecked: personal-usage-reader --check exited 1, outside its contract (0 / 2 / 3)" \
  ! "$ur_ok" ! "rejected by" ! "absent per"
# UR-5) a wrapper that predates --check (--help without [--check], or no
#       --help at all) -> not checked, the sync step, and --check never run
#       (it would read as "invalid").
ur_fake 0 "usage: personal-usage-reader [--help]" 0
ur_expect "wrapper without [--check] in --help -> not checked, sync action" personal -- \
  "[warn] $ur_unchecked: the deployed personal-usage-reader predates --check (agent-tools#400)" \
  "$ur_sync_step" ! "$ur_ok"
ur_asked_check "wrapper without [--check] -> --check not run" no
# A failing --help may also be a wrapper that cannot run here (say, its
# interpreter is missing): not checked, without claiming it is old.
ur_fake 127 "" 0
ur_expect "wrapper whose --help fails -> not checked, no old-wrapper claim" personal -- \
  "[warn] $ur_unchecked: personal-usage-reader --help exited 127 (it cannot run here, or predates --help)" \
  ! "$ur_ok" ! "predates --check"
ur_asked_check "wrapper whose --help fails -> --check not run" no
# UR-6) the wrapper not deployed (absent, or not executable) -> not checked
#       with the sync step.
ur_fake 0 "$ur_usage" 0
chmod -x "$ur_wrapper"
ur_expect "wrapper not executable -> not deployed action" personal -- \
  "[warn] $ur_unchecked: agent-tools' personal-usage-reader is not deployed at $ur_wrapper, and nothing reads this config without it" \
  "$ur_sync_step" ! "$ur_ok"
mv "$ur_wrapper" "$ur_wrapper.away"
ur_expect "wrapper absent -> not deployed action" personal -- \
  "[warn] $ur_unchecked: agent-tools' personal-usage-reader is not deployed at $ur_wrapper, and nothing reads this config without it" ! "$ur_ok"
mv "$ur_wrapper.away" "$ur_wrapper"
chmod +x "$ur_wrapper"
# UR-7) without the enableAgentToolsStatus opt-in doctor runs no agent-tools
#       code: not checked, and the wrapper asked nothing at all.
ur_fake 0 "$ur_usage" 0
ur_doctor="$optout_root/scripts/doctor.sh"
ur_expect "no enableAgentToolsStatus opt-in -> not checked" personal -- \
  "[info] - $ur_unchecked (doctor runs agent-tools' personal-usage-reader --check only under enableAgentToolsStatus=true)" \
  ! "$ur_ok" ! "rejected by"
ur_doctor="$SCRIPT_DIR/doctor.sh"
if [[ -z "$(ls -A "$ur_asked")" ]]; then
  ok "test passed: usage reader: no opt-in -> the wrapper is not run at all"
else
  fail "test failed: usage reader: no opt-in, yet doctor ran the wrapper ($(ls -A "$ur_asked" | tr '\n' ' '))"
  status=1
fi
# UR-8) something other than a regular file at the path -> action, no --check.
rm -f "$ur_config"
mkdir -p "$ur_config"
ur_fake 0 "$ur_usage" 0
ur_expect "directory at the path -> action" personal -- \
  "[warn] usage reader config $ur_config is not a regular file — personal-usage-reader fails (exit 2), so agent-tools reads no budget"
ur_asked_check "directory at the path -> --check not run" no
rm -rf "$ur_config"
# UR-8b) a dangling symlink: the wrapper treats it as absent (exit 3), so the
#        action says "no usage reader", not that the wrapper fails (Codex
#        review R3, PR #302).
ln -s "$ur_home/nowhere.json" "$ur_config"
ur_expect "dangling symlink -> absent-like action, no exit-2 claim" personal -- \
  "[warn] usage reader config $ur_config is a symlink to nothing — agent-tools runs with no usage reader (assignment ignores the remaining budget; the maintenance sweep stays small)" \
  "        \$ rm -i $(printf '%q' "$ur_config")   # the dangling link" \
  ! "personal-usage-reader fails"
rm -f "$ur_config"
# UR-9) work does not list the module: a hand-placed file is neutral, none is
#       ok — and under a redirect neither claims what agent-tools reads
#       (Codex review R2, PR #302).
ur_expect "work, no file -> ok" work -- \
  "[ok] no usage reader config (not managed for this profile; agent-tools runs with no usage reader)"
ur_expect "work, no file + XDG_CONFIG_HOME elsewhere -> ok naming the other file" work XDG_CONFIG_HOME="$ur_home/xdg" -- \
  "[ok] no usage reader config (not managed for this profile; XDG_CONFIG_HOME points agent-tools at '$ur_home/xdg/agent-tools/usage-reader.json' here)" \
  ! "runs with no usage reader"
ur_write "$ur_valid"
ur_expect "work, hand-placed file -> neutral item" work -- \
  "[info] - $ur_config present but not managed for this profile (hand-placed?); agent-tools' personal-usage-reader reads it whenever it exists" \
  ! "personal-usage-reader fails"
ur_expect "work, hand-placed file + XDG_CONFIG_HOME elsewhere -> neutral item naming the other file" work XDG_CONFIG_HOME="$ur_home/xdg" -- \
  "[info] - $ur_config present but not managed for this profile (hand-placed?); XDG_CONFIG_HOME points agent-tools at '$ur_home/xdg/agent-tools/usage-reader.json' here instead" \
  ! "reads it whenever it exists"
# UR-10) across every run above, doctor never ran the reader, ran the wrapper
#        only as --help / --check, and never let --check see XDG_CONFIG_HOME.
if [[ -z "$(ls -A "$ur_ran")" ]]; then
  ok "test passed: usage reader: doctor ran neither the reader nor the wrapper beyond --help / --check (which never saw XDG_CONFIG_HOME)"
else
  fail "test failed: usage reader: markers left: $(ls -A "$ur_ran" | tr '\n' ' ')(doctor must stay side-effect free and check the managed file)"
  status=1
fi
rm -rf "$ur_home" "$ur_ctl" "$ur_ran" "$ur_asked"

fi # end of part 3

# ---- part 4 of 6 (TEST_DOCTOR_PART=4): from the SSH 1Password agent
# cases to the kill_tree cases (KT) ----
if doctor_part 4; then

# SSH 1Password agent report (enable1PasswordSSH, issue #17). doctor stays
# report-only / exit 0 and must reflect both the active and the dangling
# (capability true but ssh-1password module inactive) cases. Throwaway repo
# copy so the edits do not touch the real data files.
ssh_root="$fixture_home/.dotfiles-ssh"
copy_repo_fixture "$ssh_root"

# N) enable1PasswordSSH=true with the ssh-1password module active -> managed agent.
#    personal's committed default is true + module present, so no mutation needed.
if ss_out="$(HOME="$fixture_home" "$ssh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "managed ~/.ssh/config carries the 1Password agent" <<< "$ss_out"; then
    ok "test passed: enable1PasswordSSH=true reports the managed SSH agent"
  else
    printf '%s\n' "$ss_out" >&2
    fail "test failed: managed SSH agent not reported"
    status=1
  fi
else
  printf '%s\n' "$ss_out" >&2
  fail "test failed: doctor must stay exit 0 (enable1PasswordSSH=true, module active)"
  status=1
fi

# O) enable1PasswordSSH=true but the ssh-1password module removed -> dangling
#    warning, still exit 0.
remove_module_all "$ssh_root" ssh-1password
if ss_out="$(HOME="$fixture_home" "$ssh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "ssh-1password module is inactive" <<< "$ss_out"; then
    ok "test passed: enable1PasswordSSH=true with module inactive is reported as dangling"
  else
    printf '%s\n' "$ss_out" >&2
    fail "test failed: dangling enable1PasswordSSH not reported"
    status=1
  fi
else
  printf '%s\n' "$ss_out" >&2
  fail "test failed: doctor must stay exit 0 (enable1PasswordSSH dangling)"
  status=1
fi

# GitHub injection guard report (gateGitHubMcp / enableGitHubIsolatedReader, #119).
# gateGitHubMcp is wired (PR2: MCP deny in managed settings.json); doctor must
# report it as enforced when active. enableGitHubIsolatedReader is wired too
# (#137: PreToolUse hook registration in managed settings.json); doctor reports
# the registration plus the agent-tools-deployed body's presence (absent ->
# fail-open no-op warn). doctor stays exit 0 (no dead capability).
# Throwaway repo copy so the flip does not touch the real data files.
gh_root="$fixture_home/.dotfiles-ghguard"
copy_repo_fixture "$gh_root"
gh_secret_floor_declared='[ok] secret floor declared: managed ~/.claude/settings.json denies SSH-key / credential-store / env-dump / gh-secret reads unconditionally (best-effort, not a boundary; live drift shows in "managed drift")'

# P) committed personal: gateGitHubMcp AND enableGitHubIsolatedReader are ON
#    (Phase 2 / #137) and claude-settings is active, so doctor reports the
#    github MCP server denied and the PreToolUse hook registered. The fixture
#    HOME has no agent-tools deployment, so the hook body is absent -> the
#    body-absent warn (fail-open no-op), and doctor stays exit 0 (report-only).
#    Check all so the section can't silently drop one (dead-capability guard).
#    "secret floor active" is the wording before #392 and must not come back:
#    doctor reports what the managed file declares, not the live settings.
if gh_out="$(HOME="$fixture_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "denies the github MCP server" <<< "$gh_out" \
    && grep -Fq "hook registered in managed settings.json but the body is absent" <<< "$gh_out" \
    && grep -Fq "registered in managed ~/.codex/hooks.json but the body is absent" <<< "$gh_out" \
    && grep -Fxq "$gh_secret_floor_declared" <<< "$gh_out" \
    && ! grep -Fq "secret floor active" <<< "$gh_out" \
    && grep -Fq "human-legit write gate INERT" <<< "$gh_out"; then
    ok "test passed: MCP deny + secret floor declared + human-legit gate inert + Claude & Codex hooks registered with absent bodies warned (fail-open)"
  else
    printf '%s\n' "$gh_out" >&2
    fail "test failed: GitHub guard capability not reported"
    status=1
  fi
else
  printf '%s\n' "$gh_out" >&2
  fail "test failed: doctor must stay exit 0 (GitHub guard, default)"
  status=1
fi

# P1) Claude MCP exposure (#341): committed personal has gateUnusedClaudeMcp ON
#     with claude-settings active, so doctor reports the deny; flipped off it
#     reports the declared-off state. Both stay exit 0 (report-only).
if grep -Fq "gateUnusedClaudeMcp=true; managed ~/.claude/settings.json denies the claude.ai Gmail" <<< "$gh_out"; then
  ok "test passed: gateUnusedClaudeMcp=true reported as wired in managed settings.json"
else
  fail "test failed: gateUnusedClaudeMcp=true not reported"
  status=1
fi
unused_root="$fixture_home/.dotfiles-unusedmcp"
copy_repo_fixture "$unused_root"
set_capability_all "$unused_root" gateUnusedClaudeMcp false
if unused_out="$(HOME="$fixture_home" "$unused_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "gateUnusedClaudeMcp not active (false)" <<< "$unused_out"; then
    ok "test passed: gateUnusedClaudeMcp=false reported as not active"
  else
    printf '%s\n' "$unused_out" >&2
    fail "test failed: gateUnusedClaudeMcp=false not reported"
    status=1
  fi
else
  printf '%s\n' "$unused_out" >&2
  fail "test failed: doctor must stay exit 0 (gateUnusedClaudeMcp=false)"
  status=1
fi

# P1b) tool call record hook (#353): committed personal has
#      enableToolCallRecordHook ON with claude-settings active, so doctor reports
#      the registration; flipped off it reports the declared-off state. Both
#      stay exit 0 (report-only).
if grep -Fq "enableToolCallRecordHook=true; managed ~/.claude/settings.json registers personal-tool-call-record-hook on SessionStart / PreToolUse / PostToolUse / PostToolUseFailure / PermissionDenied / PermissionRequest" <<< "$gh_out"; then
  ok "test passed: enableToolCallRecordHook=true reported as wired in managed settings.json"
else
  fail "test failed: enableToolCallRecordHook=true not reported"
  status=1
fi
record_root="$fixture_home/.dotfiles-recordhook"
copy_repo_fixture "$record_root"
set_capability_all "$record_root" enableToolCallRecordHook false
if record_out="$(HOME="$fixture_home" "$record_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "enableToolCallRecordHook not active (false)" <<< "$record_out"; then
    ok "test passed: enableToolCallRecordHook=false reported as not active"
  else
    printf '%s\n' "$record_out" >&2
    fail "test failed: enableToolCallRecordHook=false not reported"
    status=1
  fi
else
  printf '%s\n' "$record_out" >&2
  fail "test failed: doctor must stay exit 0 (enableToolCallRecordHook=false)"
  status=1
fi

# JA) Japanese reply guard (#497): committed personal has enableJaReplyGuardHook
#     ON with claude-settings active. The section reports the registration and
#     whether the deployed body is executable (absent in the shared fixture
#     HOME, a stub that is or is not executable in its own HOME), with the
#     opt-out env named; flipped off it reports the declared-off state. Every
#     run stays exit 0 (report-only).
ja_disable_item='[info] - a session that should answer in English sets AGENT_TOOLS_JA_GUARD_DISABLE (any non-empty value) to turn the guard off'
#     JA-a) no body in the fixture HOME -> the body-absent warn naming the path.
if grep -Fxq "[warn] enableJaReplyGuardHook=true; managed ~/.claude/settings.json registers personal-ja-reply-guard on Stop but the body is absent, or not a file this user can read and execute: $fixture_home/.claude/agent-tools/scripts/personal-ja-reply-guard (agent-tools sync deploys it) — fail-open no-op until deployed" <<< "$gh_out" \
  && grep -Fxq "$ja_disable_item" <<< "$gh_out"; then
  ok "test passed: enableJaReplyGuardHook=true with no deployed body warns body-absent (fail-open) and names the opt-out env"
else
  fail "test failed: enableJaReplyGuardHook=true body-absent state not reported"
  status=1
fi
#     JA-b / JA-c) a stub body in its own HOME: executable -> ok with "body
#     present"; the same file without the execute bit -> the body-absent warn.
ja_home="$fixture_home/ja"
ja_body="$ja_home/.claude/agent-tools/scripts/personal-ja-reply-guard"
mkdir -p "${ja_body%/*}"
printf '#!/bin/sh\nexit 0\n' > "$ja_body"
chmod +x "$ja_body"
ja_ok='[ok] enableJaReplyGuardHook=true; managed ~/.claude/settings.json registers personal-ja-reply-guard on Stop (one rewrite request per turn, fail-open, Claude Code only, not a boundary); body present'
if ja_out="$(HOME="$ja_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "$ja_ok" <<< "$ja_out" && grep -Fxq "$ja_disable_item" <<< "$ja_out" \
    && ! grep -Fq "registers personal-ja-reply-guard on Stop but the body is absent" <<< "$ja_out"; then
    ok "test passed: enableJaReplyGuardHook=true with an executable body reports the registration with the body present"
  else
    printf '%s\n' "$ja_out" >&2
    fail "test failed: enableJaReplyGuardHook=true with a deployed body not reported as present"
    status=1
  fi
else
  printf '%s\n' "$ja_out" >&2
  fail "test failed: doctor must stay exit 0 (enableJaReplyGuardHook, body present)"
  status=1
fi
chmod -x "$ja_body"
if ja_out="$(HOME="$ja_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[warn] enableJaReplyGuardHook=true; managed ~/.claude/settings.json registers personal-ja-reply-guard on Stop but the body is absent, or not a file this user can read and execute: $ja_body (agent-tools sync deploys it) — fail-open no-op until deployed" <<< "$ja_out" \
    && ! grep -Fxq "$ja_ok" <<< "$ja_out"; then
    ok "test passed: enableJaReplyGuardHook=true with a non-executable body warns like an absent one"
  else
    printf '%s\n' "$ja_out" >&2
    fail "test failed: enableJaReplyGuardHook=true with a non-executable body not warned"
    status=1
  fi
else
  printf '%s\n' "$ja_out" >&2
  fail "test failed: doctor must stay exit 0 (enableJaReplyGuardHook, non-executable body)"
  status=1
fi
#     JA-e) a searchable directory under the body's name passes -x but is no
#     body -> the same warn.
rm -f "$ja_body"
mkdir "$ja_body"
chmod 755 "$ja_body"
if ja_out="$(HOME="$ja_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[warn] enableJaReplyGuardHook=true; managed ~/.claude/settings.json registers personal-ja-reply-guard on Stop but the body is absent, or not a file this user can read and execute: $ja_body (agent-tools sync deploys it) — fail-open no-op until deployed" <<< "$ja_out" \
    && ! grep -Fxq "$ja_ok" <<< "$ja_out"; then
    ok "test passed: enableJaReplyGuardHook=true with a directory in the body's place warns like an absent body"
  else
    printf '%s\n' "$ja_out" >&2
    fail "test failed: enableJaReplyGuardHook=true with a directory in the body's place not warned"
    status=1
  fi
else
  printf '%s\n' "$ja_out" >&2
  fail "test failed: doctor must stay exit 0 (enableJaReplyGuardHook, directory in the body's place)"
  status=1
fi
rmdir "$ja_body"
#     JA-d) capability off -> the declared-off ok, and neither the registration
#     nor the opt-out item.
ja_root="$fixture_home/.dotfiles-jaguard"
copy_repo_fixture "$ja_root"
set_capability_all "$ja_root" enableJaReplyGuardHook false
if ja_out="$(HOME="$fixture_home" "$ja_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[ok] enableJaReplyGuardHook not active (false)" <<< "$ja_out" \
    && ! grep -Fq "registers personal-ja-reply-guard" <<< "$ja_out" \
    && ! grep -Fxq "$ja_disable_item" <<< "$ja_out"; then
    ok "test passed: enableJaReplyGuardHook=false reported as not active"
  else
    printf '%s\n' "$ja_out" >&2
    fail "test failed: enableJaReplyGuardHook=false not reported"
    status=1
  fi
else
  printf '%s\n' "$ja_out" >&2
  fail "test failed: doctor must stay exit 0 (enableJaReplyGuardHook=false)"
  status=1
fi

# HK) What the hook sections rest on (#766), on the committed data. HK-a)
#     personal with every deployed body in place: the record hook's body is
#     checked as the others' are, and a directory in a body's place is not a
#     body. HK-b) disableAllHooks in the managed settings.json -> an action;
#     CLAUDE_CONFIG_DIR at another directory -> a warn, at ~/.claude itself
#     -> nothing. HK-c) work, where none of these hooks is on: each hook that
#     still stands in ~/.claude/settings.json is an action, not "not active",
#     and the file's switches are not checked (a person keeps it).
hk_home="$fixture_home/hk"
hk_live="$hk_home/.claude/settings.json"
hk_bodies="$hk_home/.claude/agent-tools/scripts"
mkdir -p "$hk_bodies"
for hk_body in personal-tool-call-record-hook personal-safe-gh-hook personal-fast-edit-check personal-changed-scope-qa; do
  printf '#!/bin/sh\n' > "$hk_bodies/$hk_body"
  chmod +x "$hk_bodies/$hk_body"
done
printf '{"hooks": {}}\n' > "$hk_live"
hk_doctor() { env -i PATH="$PATH" HOME="$hk_home" ${hk_dir:+CLAUDE_CONFIG_DIR="$hk_dir"} "$SCRIPT_DIR/doctor.sh" "$1"; }
hk_record="enableToolCallRecordHook=true; managed ~/.claude/settings.json registers personal-tool-call-record-hook on SessionStart / PreToolUse / PostToolUse / PostToolUseFailure / PermissionDenied / PermissionRequest"
hk_switch_on="[ok] no disableAllHooks in ~/.claude/settings.json: the hooks registered there are not turned off by it"
hk_dir="$hk_home/.claude"
doctor_expect "HK-a: every body in place -> ok, the record hook's too; CLAUDE_CONFIG_DIR at ~/.claude is no other directory" hk_doctor personal -- \
  "$hk_switch_on" \
  "[ok] $hk_record (record / fail-open, Claude Code only, not a boundary); body present" \
  "[ok] enableGitHubIsolatedReader=true; managed settings.json registers the PreToolUse hook -> safe-gh steering (fail-open, not a boundary); hook body present" \
  "~[ok] enableQualityLoopHooks=true; managed ~/.claude/settings.json registers " \
  ! "CLAUDE_CONFIG_DIR is"
for hk_body in personal-tool-call-record-hook personal-safe-gh-hook personal-fast-edit-check; do
  rm -f "${hk_bodies:?}/$hk_body"
  mkdir "$hk_bodies/$hk_body"
done
printf '{"hooks": {}, "disableAllHooks": true}\n' > "$hk_live"
hk_dir="$hk_home/other"
doctor_expect "HK-b: disableAllHooks is an action, another CLAUDE_CONFIG_DIR a warn; a directory is no hook body" hk_doctor personal -- \
  "[warn] disableAllHooks is set in $hk_live, so no hook registered there runs" \
  "        then edit $(shell_quote_safe "$hk_live") and delete disableAllHooks, keeping the rest of the file" \
  "[warn] CLAUDE_CONFIG_DIR is $hk_dir in this shell: Claude Code started from here reads its settings there, so the deny rules and hooks the sections above report in ~/.claude/settings.json do not bind it (docs/local-overrides.md)" \
  "[info] - Claude project-level allows were judged with the deny / ask of ~/.claude/settings.json; a session started from this shell reads those in $hk_dir instead (CLAUDE_CONFIG_DIR), and for it they are not checked" \
  "[warn] $hk_record but the body is absent, or not a file this user can read and execute: $hk_bodies/personal-tool-call-record-hook (agent-tools sync deploys it) — no tool call is recorded until deployed" \
  "~[warn] enableGitHubIsolatedReader=true; PreToolUse hook registered in managed settings.json but the body is absent, or not a file this user can read and execute ($hk_bodies/personal-safe-gh-hook; " \
  "~[warn] enableQualityLoopHooks=true; managed ~/.claude/settings.json registers the quality-loop hooks but a body is absent, or not a file this user can read and execute: personal-fast-edit-check (in " \
  ! "$hk_switch_on" "no project-level Claude allow rule covers"
# Paths of no home here: a quote in TMPDIR would leave the commands not plain.
printf '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "%s"}, {"type": "command", "command": "%s"}, {"type": "command", "command": "%s"}, {"type": "command", "command": "%s"}]}]}}\n' \
  /x/agent-tools/scripts/personal-tool-call-record-hook \
  /x/agent-tools/scripts/personal-ja-reply-guard \
  /x/agent-tools/scripts/personal-instruction-update-notice \
  /x/bridge-one/hook/current/bin/permission-request > "$hk_live"
hk_dir=""
hk_left="registration lingers in $hk_live (applied by another profile, or written by hand; this profile does not manage the file, so apply will not remove it) — remove the hooks by hand"
doctor_expect "HK-c: work with the four hooks still registered -> an action for each, never not active" hk_doctor work -- \
  "[warn] enableToolCallRecordHook=false but a tool call record hook $hk_left" \
  "[warn] enableJaReplyGuardHook=false but a Japanese reply guard $hk_left" \
  "[warn] enableBridgeOneHook=false but a Bridge One hook $hk_left" \
  "[warn] enableInstructionUpdateNoticeHook=false but a CLAUDE.md update notice $hk_left" \
  "        edit $(shell_quote_safe "$hk_live") and delete the hook entries that run personal-ja-reply-guard, keeping the rest of the file" \
  "[ok] quality loop hooks not wired (enableQualityLoopHooks=false)" \
  "[info] - Claude Code settings.json not managed for this profile (claude-settings module inactive): disableAllHooks and CLAUDE_CONFIG_DIR are not checked" \
  ! "rm -i $(shell_quote_safe "$hk_live")" "enableToolCallRecordHook not active" "enableJaReplyGuardHook not active" "enableBridgeOneHook not active" "enableInstructionUpdateNoticeHook not active"
rm -rf "$hk_home"

# UN) Instruction update notice (#547): committed personal has
#     enableInstructionUpdateNoticeHook ON with claude-settings active. The
#     section reports the registration and whether the deployed body is an
#     executable file (absent in the shared fixture HOME, a stub that is or is
#     not executable in its own HOME), with the item on what it watches;
#     flipped off it reports the declared-off state. Every run stays exit 0
#     (report-only).
notice_item='[info] - it watches only the deployed ~/.claude/agent-tools/CLAUDE.md; a change to ~/.claude/CLAUDE.md or a project'"'"'s CLAUDE.md / AGENTS.md is not noticed'
notice_warn_prefix='[warn] enableInstructionUpdateNoticeHook=true; managed ~/.claude/settings.json registers personal-instruction-update-notice on SessionStart and UserPromptSubmit but the body is absent, or not a file this user can read and execute: '
notice_warn_suffix=' (agent-tools sync deploys it) — fail-open no-op until deployed'
#     UN-a) no body in the fixture HOME -> the body-absent warn naming the path.
if grep -Fxq "${notice_warn_prefix}$fixture_home/.claude/agent-tools/scripts/personal-instruction-update-notice${notice_warn_suffix}" <<< "$gh_out" \
  && grep -Fxq "$notice_item" <<< "$gh_out"; then
  ok "test passed: enableInstructionUpdateNoticeHook=true with no deployed body warns body-absent (fail-open) and names what it watches"
else
  fail "test failed: enableInstructionUpdateNoticeHook=true body-absent state not reported"
  status=1
fi
#     UN-b / UN-c) a stub body in its own HOME: executable -> ok with "body
#     present"; the same file without the execute bit -> the body-absent warn.
notice_home="$fixture_home/notice"
notice_body="$notice_home/.claude/agent-tools/scripts/personal-instruction-update-notice"
mkdir -p "${notice_body%/*}"
printf '#!/bin/sh\nexit 0\n' > "$notice_body"
chmod +x "$notice_body"
notice_ok='[ok] enableInstructionUpdateNoticeHook=true; managed ~/.claude/settings.json registers personal-instruction-update-notice on SessionStart and UserPromptSubmit (one re-read notice per deployed change, exit 0 always, Claude Code only, not a boundary); body present'
if notice_out="$(HOME="$notice_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "$notice_ok" <<< "$notice_out" && grep -Fxq "$notice_item" <<< "$notice_out" \
    && ! grep -Fq "registers personal-instruction-update-notice on SessionStart and UserPromptSubmit but the body is absent" <<< "$notice_out"; then
    ok "test passed: enableInstructionUpdateNoticeHook=true with an executable body reports the registration with the body present"
  else
    printf '%s\n' "$notice_out" >&2
    fail "test failed: enableInstructionUpdateNoticeHook=true with a deployed body not reported as present"
    status=1
  fi
else
  printf '%s\n' "$notice_out" >&2
  fail "test failed: doctor must stay exit 0 (enableInstructionUpdateNoticeHook, body present)"
  status=1
fi
chmod -x "$notice_body"
if notice_out="$(HOME="$notice_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "${notice_warn_prefix}${notice_body}${notice_warn_suffix}" <<< "$notice_out" \
    && ! grep -Fxq "$notice_ok" <<< "$notice_out"; then
    ok "test passed: enableInstructionUpdateNoticeHook=true with a non-executable body warns like an absent one"
  else
    printf '%s\n' "$notice_out" >&2
    fail "test failed: enableInstructionUpdateNoticeHook=true with a non-executable body not warned"
    status=1
  fi
else
  printf '%s\n' "$notice_out" >&2
  fail "test failed: doctor must stay exit 0 (enableInstructionUpdateNoticeHook, non-executable body)"
  status=1
fi
#     UN-e) a searchable directory under the body's name passes -x but is no
#     body -> the same warn.
rm -f "$notice_body"
mkdir "$notice_body"
chmod 755 "$notice_body"
if notice_out="$(HOME="$notice_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "${notice_warn_prefix}${notice_body}${notice_warn_suffix}" <<< "$notice_out" \
    && ! grep -Fxq "$notice_ok" <<< "$notice_out"; then
    ok "test passed: enableInstructionUpdateNoticeHook=true with a directory in the body's place warns like an absent body"
  else
    printf '%s\n' "$notice_out" >&2
    fail "test failed: enableInstructionUpdateNoticeHook=true with a directory in the body's place not warned"
    status=1
  fi
else
  printf '%s\n' "$notice_out" >&2
  fail "test failed: doctor must stay exit 0 (enableInstructionUpdateNoticeHook, directory in the body's place)"
  status=1
fi
rmdir "$notice_body"
#     UN-d) capability off -> the declared-off ok, and neither the registration
#     nor the item.
notice_root="$fixture_home/.dotfiles-notice"
copy_repo_fixture "$notice_root"
set_capability_all "$notice_root" enableInstructionUpdateNoticeHook false
if notice_out="$(HOME="$fixture_home" "$notice_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[ok] enableInstructionUpdateNoticeHook not active (false)" <<< "$notice_out" \
    && ! grep -Fq "registers personal-instruction-update-notice" <<< "$notice_out" \
    && ! grep -Fxq "$notice_item" <<< "$notice_out"; then
    ok "test passed: enableInstructionUpdateNoticeHook=false reported as not active"
  else
    printf '%s\n' "$notice_out" >&2
    fail "test failed: enableInstructionUpdateNoticeHook=false not reported"
    status=1
  fi
else
  printf '%s\n' "$notice_out" >&2
  fail "test failed: doctor must stay exit 0 (enableInstructionUpdateNoticeHook=false)"
  status=1
fi

# BR) Bridge One hook (#508): the committed value may be either (#510 turned
#     it on for personal), so the shared run is checked against whatever the
#     profile says, and OFF is checked in its own repo copy with the value set
#     explicitly: the declared-off state. ON (personal only, in its own repo
#     copy) with claude-settings active, the section
#     reports the registration and whether the deployed launcher is an
#     executable file (absent, a non-executable file, a directory in its place
#     -> the warn; an executable stub -> ok), plus the note about hooks added
#     by hand. With claude-settings removed it is dangling. Every run stays
#     exit 0 (report-only; a missing launcher leaves prompts in the terminal).
br_item='[info] - a hook added by hand that returns allow / deny on PermissionRequest must not sit next to it (Bridge One'"'"'s design); dotfiles renders no other decision-capable PermissionRequest hook'
br_ok='[ok] enableBridgeOneHook=true; managed ~/.claude/settings.json registers Bridge One'"'"'s PermissionRequest hook (returns a decision only when the Bridge One host answers; otherwise the prompt stays in the terminal; Claude Code only); launcher deployed'
#     BR-a) off, set explicitly in its own copy.
br_off_root="$fixture_home/.dotfiles-bridge-off"
copy_repo_fixture "$br_off_root"
flip_personal_capability "$br_off_root" enableBridgeOneHook false
if br_off_out="$(HOME="$fixture_home" "$br_off_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[ok] enableBridgeOneHook not active (false)" <<< "$br_off_out" \
    && ! grep -Fq "registers Bridge One" <<< "$br_off_out" \
    && ! grep -Fxq "$br_item" <<< "$br_off_out"; then
    ok "test passed: enableBridgeOneHook=false reported as not active"
  else
    printf '%s\n' "$br_off_out" >&2
    fail "test failed: enableBridgeOneHook=false not reported as not active"
    status=1
  fi
else
  printf '%s\n' "$br_off_out" >&2
  fail "test failed: doctor must stay exit 0 (enableBridgeOneHook=false)"
  status=1
fi
#     BR-a1b) off, with its registration and disableAllHooks both still in
#            the file: the next actions remove the registration first. The
#            other order would let a hook that can answer an approval run in
#            between (Codex review, PR #775).
br_both_home="$fixture_home/bridge-both"
br_both_live="$br_both_home/.claude/settings.json"
mkdir -p "$br_both_home/.claude"
printf '{"disableAllHooks": true, "hooks": {"PermissionRequest": [{"hooks": [{"type": "command", "command": "/x/bridge-one/hook/current/bin/permission-request"}]}]}}\n' > "$br_both_live"
br_both_out="$(HOME="$br_both_home" "$br_off_root/scripts/doctor.sh" personal --actions-only 2>&1)" || br_both_out=""
br_both_first="$(grep -Fn "enableBridgeOneHook=false but a Bridge One hook registration lingers in $br_both_live (this profile manages the file)" <<< "$br_both_out" | cut -d: -f1)"
br_both_then="$(grep -Fn "disableAllHooks is set in $br_both_live, so no hook registered there runs" <<< "$br_both_out" | cut -d: -f1)"
if [[ "$br_both_first" =~ ^[0-9]+$ && "$br_both_then" =~ ^[0-9]+$ && "$br_both_first" -lt "$br_both_then" ]] \
  && steps_consecutive "$br_both_out" "        first do every step above about a hook in the file, then read the hooks that are left: without the key, each of them starts to run" \
    "        then edit $(shell_quote_safe "$br_both_live") and delete disableAllHooks, keeping the rest of the file"; then
  ok "test passed: a registration to remove comes before disableAllHooks in the next actions"
else
  printf '%s\n' "$br_both_out" >&2
  fail "test failed: the next actions must remove a lingering registration before disableAllHooks"
  status=1
fi
#     BR-a1c) the same with a path doctor does not judge: the step to look at
#            the entry comes first too.
printf '{"disableAllHooks": true, "hooks": {"PermissionRequest": [{"hooks": [{"type": "command", "command": "%s/.local/share/bridge-one/hook/current/bin//permission-request"}]}]}}\n' "$br_both_home" > "$br_both_live"
br_both_out="$(HOME="$br_both_home" "$br_off_root/scripts/doctor.sh" personal --actions-only 2>&1)" || br_both_out=""
br_both_first="$(grep -Fn "look at each hook entry that names permission-request or touch or tool-end in any of its fields, and delete those that run it" <<< "$br_both_out" | cut -d: -f1)"
br_both_then="$(grep -Fn "disableAllHooks is set in $br_both_live, so no hook registered there runs" <<< "$br_both_out" | cut -d: -f1)"
if [[ "$br_both_first" =~ ^[0-9]+$ && "$br_both_then" =~ ^[0-9]+$ && "$br_both_first" -lt "$br_both_then" ]]; then
  ok "test passed: an entry to look at comes before disableAllHooks in the next actions"
else
  printf '%s\n' "$br_both_out" >&2
  fail "test failed: the next actions must have an entry looked at before disableAllHooks"
  status=1
fi
rm -rf "$br_both_home"
#     BR-a2) the shared run (the committed profile, no launcher in its home)
#            reports the committed value: not active when false, and the
#            registration with the hand-added-hook note when true.
br_committed="$(yq '.profiles.personal.capabilities.enableBridgeOneHook' "$gh_root/.chezmoidata/profiles.yaml" 2>/dev/null)" || br_committed=""
if [[ "$br_committed" == false ]] \
  && grep -Fxq "[ok] enableBridgeOneHook not active (false)" <<< "$gh_out" \
  && ! grep -Fq "registers Bridge One" <<< "$gh_out" \
  && ! grep -Fxq "$br_item" <<< "$gh_out"; then
  ok "test passed: the committed enableBridgeOneHook=false reported as not active"
elif [[ "$br_committed" == true ]] \
  && grep -Fq "enableBridgeOneHook=true; managed ~/.claude/settings.json registers Bridge One's PermissionRequest hook but the launcher is absent" <<< "$gh_out" \
  && grep -Fxq "$br_item" <<< "$gh_out" \
  && ! grep -Fq "enableBridgeOneHook not active" <<< "$gh_out"; then
  ok "test passed: the committed enableBridgeOneHook=true reported as registered (launcher absent in the fixture home)"
else
  fail "test failed: the committed enableBridgeOneHook ('$br_committed') not reported as its value says"
  status=1
fi
br_root="$fixture_home/.dotfiles-bridge"
copy_repo_fixture "$br_root"
flip_personal_capability "$br_root" enableBridgeOneHook true
br_home="$fixture_home/bridge"
br_launcher="$br_home/.local/share/bridge-one/hook/current/bin/permission-request"
br_warn="[warn] enableBridgeOneHook=true; managed ~/.claude/settings.json registers Bridge One's PermissionRequest hook but the launcher is absent, or not a file this user can read and execute: $br_launcher (deploy it from the Bridge One repo) — prompts stay in the terminal until deployed"
# br_case LABEL WANT_LINE — doctor personal on br_root with HOME=br_home must
# exit 0, print WANT_LINE and the hand-added-hook note, and print the other
# of the ok / warn lines nowhere.
br_case() {
  local label="$1" want="$2" other out
  if [[ "$want" == "$br_ok" ]]; then other="$br_warn"; else other="$br_ok"; fi
  if out="$(HOME="$br_home" "$br_root/scripts/doctor.sh" personal 2>&1)"; then
    if grep -Fxq "$want" <<< "$out" && grep -Fxq "$br_item" <<< "$out" && ! grep -Fxq "$other" <<< "$out"; then
      ok "test passed: enableBridgeOneHook=true $label"
    else
      printf '%s\n' "$out" >&2
      fail "test failed: enableBridgeOneHook=true $label not reported"
      status=1
    fi
  else
    printf '%s\n' "$out" >&2
    fail "test failed: doctor must stay exit 0 (enableBridgeOneHook, $label)"
    status=1
  fi
}
#     BR-b) no launcher deployed -> warn naming the path.
mkdir -p "$br_home"
br_case "with no launcher warns launcher-absent (prompts stay in the terminal)" "$br_warn"
#     BR-c) an executable stub -> ok; the same file without the execute bit,
#           and a searchable directory in its place -> the warn.
mkdir -p "${br_launcher%/*}"
printf '#!/bin/sh\nexit 0\n' > "$br_launcher"
chmod +x "$br_launcher"
br_case "with an executable launcher reports it deployed" "$br_ok"
#     BR-c2) the async hooks of #779 on a line of their own: it names the
#            launchers that are not there, and the PermissionRequest line does
#            not depend on them.
br_rec="enableBridgeOneHook=true; managed ~/.claude/settings.json registers Bridge One's async hooks, touch on SessionStart / UserPromptSubmit / PreToolUse / CwdChanged / InstructionsLoaded and tool-end on PostToolUse / PostToolUseFailure"
br_rec_ok="[ok] $br_rec (they tell the Bridge One host on this Mac what a session touched and which calls ended, and decide nothing); launchers deployed"
br_rec_warn() { printf '%s' "[warn] $br_rec, but a launcher is absent, or not a file this user can read and execute: $1 (in ${br_launcher%/*}; deploy it from the Bridge One repo) — what it tells does not reach the host until deployed"; }
br_doctor() { env HOME="$br_home" "$br_root/scripts/doctor.sh" personal; }
doctor_expect "enableBridgeOneHook=true with neither async launcher names both" br_doctor -- "$br_ok" "$(br_rec_warn "touch tool-end")" ! "$br_rec_ok"
cp "$br_launcher" "${br_launcher%/*}/touch"
mkdir "${br_launcher%/*}/tool-end"
doctor_expect "enableBridgeOneHook=true with a directory in tool-end's place names it alone" br_doctor -- "$br_ok" "$(br_rec_warn tool-end)" ! "$br_rec_ok"
rmdir "${br_launcher%/*}/tool-end"
cp "$br_launcher" "${br_launcher%/*}/tool-end"
doctor_expect "enableBridgeOneHook=true with every launcher deployed says so" br_doctor -- "$br_ok" "$br_rec_ok" ! "but a launcher is absent"
chmod -x "$br_launcher"
br_case "with a non-executable launcher warns like an absent one" "$br_warn"
rm -f "$br_launcher"
mkdir "$br_launcher"
chmod 755 "$br_launcher"
br_case "with a directory in the launcher's place warns like an absent one" "$br_warn"
rmdir "$br_launcher"
#     BR-d) claude-settings removed -> dangling.
remove_module_all "$br_root" claude-settings
if br_out="$(HOME="$br_home" "$br_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[warn] enableBridgeOneHook=true but the claude-settings module is inactive for this profile; no managed settings carry the Bridge One hook (dangling capability)" <<< "$br_out" \
    && ! grep -Fq "registers Bridge One" <<< "$br_out"; then
    ok "test passed: enableBridgeOneHook=true with claude-settings inactive is reported as dangling"
  else
    printf '%s\n' "$br_out" >&2
    fail "test failed: dangling enableBridgeOneHook not reported"
    status=1
  fi
else
  printf '%s\n' "$br_out" >&2
  fail "test failed: doctor must stay exit 0 (enableBridgeOneHook dangling)"
  status=1
fi
#     BR-e) work (#512): claude-settings is not part of work, so with the flag
#           on the section reads the unmanaged ~/.claude/settings.json for
#           how many PermissionRequest commands name the launcher, reports
#           the launcher on its own line plus the local-only note, and never
#           says dangling or "managed". No file, or none naming the launcher
#           -> the not-registered warn; one bare -> ok; one single-quoted in
#           a home with a quote -> ok; one without exec -> the rewrite warn
#           (#740); one in another form -> the not-judged warn (the forms are
#           in test-doctor-states.sh); two -> the keep-one warn; invalid JSON
#           (a missing comma and two documents too, which yq -p json takes,
#           and NaN or a leading zero, which jq's parser takes), an empty
#           file, a failing jq, a directory in its place or an
#           unsearchable ~/.claude -> "not checked". Every run exit 0.
#           The committed work profile (the flag off) says not active.
brw_root="$fixture_home/.dotfiles-bridge-work"
copy_repo_fixture "$brw_root"
flip_profile_capability "$brw_root" work enableBridgeOneHook true
brw_reg_one="[ok] enableBridgeOneHook=true (work); the unmanaged ~/.claude/settings.json registers Bridge One's launcher on PermissionRequest (made by hand: claude-settings is not part of work)"
brw_reg_no_exec="[warn] enableBridgeOneHook=true (work); the unmanaged ~/.claude/settings.json registers Bridge One's launcher on PermissionRequest in a command that does not start with exec, so the hook may wait up to 590 seconds after a Claude Code that crashed — rewrite that command there by hand as Bridge One's tools/hook-deploy/deploy.mjs prints it"
brw_reg_other="[warn] enableBridgeOneHook=true (work); the unmanaged ~/.claude/settings.json names Bridge One's launcher on PermissionRequest in a form doctor does not judge, so whether the hook runs is not checked — rewrite that entry there by hand as Bridge One's tools/hook-deploy/deploy.mjs prints it"
brw_reg_two="[warn] enableBridgeOneHook=true (work); the unmanaged ~/.claude/settings.json names Bridge One's launcher in 2 PermissionRequest commands — keep exactly one"
brw_reg_unread="[warn] enableBridgeOneHook=true (work); ~/.claude/settings.json could not be read as one strict JSON object (unreadable, not a regular file, not strict JSON, under a directory that cannot be entered, or jq unavailable), so whether it registers Bridge One's PermissionRequest hook is not checked"
brw_scope="[info] - work (#512): decisions may come only from inside this Mac (its terminal dialog and the Bridge One TUI running on it); Bridge One's session-host must refuse decisions from the cloud, and dotfiles neither enforces nor checks that"
brw_item="[info] - a hook added by hand that returns allow / deny on PermissionRequest must not sit next to it (Bridge One's design); dotfiles does not manage this file on work"
# brw_settings HOME COMMAND... — write HOME/.claude/settings.json with one
# PermissionRequest entry per COMMAND (yq builds the JSON, so a quote or a
# backslash in a command is escaped). No COMMAND: a file with no hooks.
brw_settings() {
  local home="$1" cmd
  shift
  mkdir -p "$home/.claude"
  printf '{"model":"x"}\n' > "$home/.claude/settings.json"
  for cmd in "$@"; do
    C="$cmd" yq -i -p=json -o=json \
      '.hooks.PermissionRequest += [{"matcher": "*", "hooks": [{"type": "command", "command": strenv(C), "timeout": 600}]}]' \
      "$home/.claude/settings.json"
  done
}
# brw_case LABEL HOME WANT_REG LAUNCHER [PATH_PREFIX] — doctor work on
# brw_root with HOME (and PATH_PREFIX before PATH when given)
# must exit 0 and print WANT_REG ("none" = the not-registered warn for HOME's
# launcher), the launcher line for LAUNCHER (ok / warn) and both notes, and
# none of the other registration lines, the dangling warn or the managed
# wording.
brw_case() {
  local label="$1" home="$2" want="$3" launcher_state="$4" path_prefix="${5:-}" out
  local launcher="$home/.local/share/bridge-one/hook/current/bin/permission-request"
  local reg_none="[warn] enableBridgeOneHook=true (work) but the unmanaged ~/.claude/settings.json has no PermissionRequest command naming Bridge One's launcher ($launcher) — register it there by hand with the string Bridge One's tools/hook-deploy/deploy.mjs prints; prompts stay in the terminal until then"
  local l_ok="[ok] Bridge One's launcher deployed: $launcher"
  local l_warn="[warn] Bridge One's launcher is absent, or not a file this user can read and execute: $launcher (deploy it from the Bridge One repo) — prompts stay in the terminal until deployed"
  local want_l other_l line others=""
  [[ "$want" == none ]] && want="$reg_none"
  if [[ "$launcher_state" == ok ]]; then want_l="$l_ok"; other_l="$l_warn"; else want_l="$l_warn"; other_l="$l_ok"; fi
  if out="$(HOME="$home" PATH="${path_prefix:+$path_prefix:}$PATH" "$brw_root/scripts/doctor.sh" work 2>&1)"; then
    for line in "$reg_none" "$brw_reg_one" "$brw_reg_no_exec" "$brw_reg_other" "$brw_reg_two" "$brw_reg_unread"; do
      if [[ "$line" != "$want" ]] && grep -Fxq "$line" <<< "$out"; then
        others="$others other-registration-line"
      fi
    done
    if grep -Fxq "$other_l" <<< "$out"; then others="$others other-launcher-line"; fi
    if grep -Fq "enableBridgeOneHook=true but the claude-settings module is inactive" <<< "$out"; then others="$others dangling"; fi
    # The managed branch's wording; "unmanaged ..." in the work lines must not
    # match, so the line's "=true; " prefix is part of the pattern.
    if grep -Fq "enableBridgeOneHook=true; managed ~/.claude/settings.json" <<< "$out"; then others="$others managed"; fi
    if grep -Fxq "$want" <<< "$out" && grep -Fxq "$want_l" <<< "$out" \
      && grep -Fxq "$brw_scope" <<< "$out" && grep -Fxq "$brw_item" <<< "$out" \
      && [[ -z "$others" ]]; then
      ok "test passed: work enableBridgeOneHook=true $label"
    else
      printf '%s\n' "$out" >&2
      fail "test failed: work enableBridgeOneHook=true $label not reported (unexpected:${others:- none})"
      status=1
    fi
  else
    printf '%s\n' "$out" >&2
    fail "test failed: doctor must stay exit 0 (work enableBridgeOneHook, $label)"
    status=1
  fi
}
brw_home="$fixture_home/bridge-work"
brw_launcher="$brw_home/.local/share/bridge-one/hook/current/bin/permission-request"
# The path as a command names it: bare, or quoted where TMPDIR needs that.
brw_word="$(shell_word "$brw_launcher")"
mkdir -p "$brw_home"
brw_case "with no ~/.claude/settings.json warns not registered" "$brw_home" none warn
brw_settings "$brw_home"
brw_case "with a settings file without hooks warns not registered" "$brw_home" none warn
brw_settings "$brw_home" "/somewhere/else/permission-request 2>/dev/null"
brw_case "with another PermissionRequest command only warns not registered" "$brw_home" none warn
mkdir -p "${brw_launcher%/*}"
printf '#!/bin/sh\nexit 0\n' > "$brw_launcher"
chmod +x "$brw_launcher"
brw_settings "$brw_home" "/somewhere/else/permission-request 2>/dev/null" "exec $brw_word 2>/dev/null"
brw_case "with the launcher registered once (bare path) and deployed reports ok" "$brw_home" "$brw_reg_one" ok
brw_settings "$brw_home" "$brw_word 2>/dev/null"
brw_case "with the launcher registered without exec warns to rewrite it" "$brw_home" "$brw_reg_no_exec" ok
brw_settings "$brw_home" "exec echo '$brw_launcher'"
brw_case "with a command that only names the launcher says not checked" "$brw_home" "$brw_reg_other" ok
brw_settings "$brw_home" "$brw_word 2>/dev/null" "exec $brw_word 2>/dev/null"
brw_case "with the launcher registered with and without exec warns keep one" "$brw_home" "$brw_reg_two" ok
brw_settings "$brw_home" "exec $brw_word 2>/dev/null" "exec '$brw_launcher' 2>/dev/null"
brw_case "with the launcher registered twice warns keep one" "$brw_home" "$brw_reg_two" ok
printf '{bad\n' > "$brw_home/.claude/settings.json"
brw_case "with settings that are not JSON says not checked" "$brw_home" "$brw_reg_unread" ok
#            Broken in ways yq -p json takes (Codex review, PR #513): a
#            missing comma before the registration, and a second document
#            holding it. A lenient read would count it (ok) or miss it (not
#            registered); only "not checked" is right. An empty file too.
brw_settings "$brw_home" "exec $brw_word 2>/dev/null"
brw_valid="$(cat "$brw_home/.claude/settings.json")"
printf '{"model":"x" "hooks":%s}\n' "$(yq -p=json -o=json -I=0 '.hooks' <<< "$brw_valid")" > "$brw_home/.claude/settings.json"
brw_case "with a missing comma (yq takes it) says not checked" "$brw_home" "$brw_reg_unread" ok
printf '{}\n%s\n' "$brw_valid" > "$brw_home/.claude/settings.json"
brw_case "with two JSON documents says not checked" "$brw_home" "$brw_reg_unread" ok
: > "$brw_home/.claude/settings.json"
brw_case "with an empty settings file says not checked" "$brw_home" "$brw_reg_unread" ok
#            Number literals jq's parser takes but JSON does not (Codex
#            review, PR #513): NaN next to the registration (a lenient read
#            says ok) and without it (a lenient read says not registered),
#            and a leading zero. All three are not checked.
printf '{"n":NaN,%s\n' "${brw_valid#\{}" > "$brw_home/.claude/settings.json"
brw_case "with NaN next to the registration says not checked" "$brw_home" "$brw_reg_unread" ok
printf '{"model":"x","n":NaN}\n' > "$brw_home/.claude/settings.json"
brw_case "with NaN and no registration says not checked" "$brw_home" "$brw_reg_unread" ok
printf '{"n":01,%s\n' "${brw_valid#\{}" > "$brw_home/.claude/settings.json"
brw_case "with a leading-zero number next to the registration says not checked" "$brw_home" "$brw_reg_unread" ok
#            The contrast: valid JSON numbers jq would also take (an exponent,
#            a negative fraction) and a string holding "NaN" next to the
#            registration still count it.
printf '{"a":1e1000,"b":-0.5E+3,"c":"NaN \\" 01",%s\n' "${brw_valid#\{}" > "$brw_home/.claude/settings.json"
brw_case "with valid numbers and a string holding NaN next to the registration reports ok" "$brw_home" "$brw_reg_one" ok
#            A valid file with the registration, but jq fails: not checked.
brw_jqfake="$fixture_home/bridge-jqfake"
mkdir -p "$brw_jqfake"
printf '#!/bin/sh\nexit 2\n' > "$brw_jqfake/jq"
chmod +x "$brw_jqfake/jq"
printf '%s\n' "$brw_valid" > "$brw_home/.claude/settings.json"
brw_case "with a failing jq says not checked" "$brw_home" "$brw_reg_unread" ok "$brw_jqfake"
rm -f "$brw_home/.claude/settings.json"
mkdir "$brw_home/.claude/settings.json"
brw_case "with a directory in the settings file's place says not checked" "$brw_home" "$brw_reg_unread" ok
rmdir "$brw_home/.claude/settings.json"
#            ~/.claude without search permission, holding the registration:
#            [[ -e ]] and [[ -L ]] are false there too, so only a confirmed
#            absence may read as "not registered" (Codex review, PR #513).
#            The first case above (no ~/.claude at all, ENOENT) is the
#            contrast. Skipped as root (root searches a directory without x).
if [[ "$(id -u)" != "0" ]]; then
  brw_settings "$brw_home" "exec $brw_word 2>/dev/null"
  chmod u-x "$brw_home/.claude"
  brw_case "with ~/.claude not searchable says not checked (not 'not registered')" "$brw_home" "$brw_reg_unread" ok
  chmod u+x "$brw_home/.claude"
fi
#            A home with a space and a quote: the registration is the
#            single-quoted form (the quote written '\''), as Bridge One's
#            deploy prints it; the bare path is not a substring of it.
brw_odd_home="$fixture_home/bridge work's home"
brw_odd_launcher="$brw_odd_home/.local/share/bridge-one/hook/current/bin/permission-request"
brw_settings "$brw_odd_home" "exec $(shell_single_quote "$brw_odd_launcher") 2>/dev/null"
brw_case "with an unusual home and the single-quoted registration reports ok" "$brw_odd_home" "$brw_reg_one" warn
#            The person's file registers the launcher and turns every hook
#            off: the registration line stays ok, and the switch is an action
#            (#766), though dotfiles does not manage the file.
brw_settings "$brw_home" "exec $brw_word 2>/dev/null"
yq -i -p=json -o=json '.disableAllHooks = true' "$brw_home/.claude/settings.json"
doctor_expect "work with Bridge One's hook on and disableAllHooks in the person's file -> an action" \
  env HOME="$brw_home" "$brw_root/scripts/doctor.sh" work -- \
  "$brw_reg_one" \
  "[warn] disableAllHooks is set in $brw_home/.claude/settings.json, so no hook registered there runs" \
  "        then edit $(shell_quote_safe "$brw_home/.claude/settings.json") and delete disableAllHooks, keeping the rest of the file"
#            Off, set explicitly in its own copy (the committed work value
#            may change once Bridge One's step 2 is done), with the launcher
#            still registered in the unmanaged file: it can still answer a
#            prompt, so it is an action (#766; before, "not active").
brw_off_root="$fixture_home/.dotfiles-bridge-work-off"
copy_repo_fixture "$brw_off_root"
flip_profile_capability "$brw_off_root" work enableBridgeOneHook false
brw_settings "$brw_home" "exec $brw_word 2>/dev/null"
if brw_off_out="$(HOME="$brw_home" "$brw_off_root/scripts/doctor.sh" work 2>&1)"; then
  brw_off_step="        edit $(shell_quote_safe "$brw_home/.claude/settings.json") and delete the hook entries that run bridge-one/hook/current/bin/permission-request or bridge-one/hook/current/bin/touch or bridge-one/hook/current/bin/tool-end, keeping the rest of the file"
  if grep -Fxq "[warn] enableBridgeOneHook=false but a Bridge One hook registration lingers in $brw_home/.claude/settings.json (applied by another profile, or written by hand; this profile does not manage the file, so apply will not remove it) — remove the hooks by hand" <<< "$brw_off_out" \
    && grep -Fxq "$brw_off_step" <<< "$brw_off_out" \
    && ! grep -Fq "rm -i $(shell_quote_safe "$brw_home/.claude/settings.json")" <<< "$brw_off_out" \
    && ! grep -Fq "enableBridgeOneHook not active (false)" <<< "$brw_off_out" \
    && ! grep -Fxq "$brw_scope" <<< "$brw_off_out" \
    && ! grep -Fq "Bridge One's launcher" <<< "$brw_off_out"; then
    ok "test passed: work with enableBridgeOneHook=false and the hook still registered names the entry to delete, never the whole file"
  else
    printf '%s\n' "$brw_off_out" >&2
    fail "test failed: work with enableBridgeOneHook=false must report the registration that lingers in the person's own file"
    status=1
  fi
else
  printf '%s\n' "$brw_off_out" >&2
  fail "test failed: doctor must stay exit 0 (work, enableBridgeOneHook=false)"
  status=1
fi

# CT) Claude Code telemetry (#523): the endpoint file is checked for presence
#     (never its value); disabled telemetry also checks the live enable key
#     (#556). Each case uses a fixture HOME,
#     and the capability is flipped by name for personal so the cases do not
#     depend on the committed value. Every run stays exit 0 (report-only).
ct_root="$fixture_home/.dotfiles-claude-telemetry"
copy_repo_fixture "$ct_root"
flip_profile_capability "$ct_root" personal enableClaudeTelemetry true
ct_home="$fixture_home/ct"
ct_file="$ct_home/.config/dotfiles/claude-telemetry.local"
mkdir -p "$ct_home"
ct_ok="[ok] enableClaudeTelemetry=true; endpoint file present: $ct_file (value not shown) — after chezmoi apply, the managed ~/.claude/settings.json sends Claude Code metrics and events over OTLP/HTTP to it (prompts, responses, tool output and API bodies stay off; tool details go only to an endpoint at 127.0.0.1); a change not yet applied shows in the managed drift section"
ct_absent="[warn] enableClaudeTelemetry=true but there is no endpoint file: $ct_file — after chezmoi apply the managed ~/.claude/settings.json carries no telemetry env and Claude Code sends nothing, while an env from an earlier apply keeps sending until then (it shows in the managed drift section); to send, write one line, the OTLP/HTTP base endpoint (docs/claude-settings.md), and apply"
ct_not_file="[warn] enableClaudeTelemetry=true but $ct_file is not a readable regular file — chezmoi apply stops on it (a broken link counts as no file: no telemetry); make it a file holding one line, the OTLP/HTTP base endpoint (docs/claude-settings.md)"
ct_unchecked="[warn] enableClaudeTelemetry=true; whether $ct_file exists is not checked (a directory on its path cannot be entered)"
# ct_case LABEL ROOT WANT [NOT...] — doctor (personal) with HOME=$ct_home
# prints the line WANT and none of the lines NOT, and exits 0.
ct_case() {
  local label="$1" case_root="$2" want="$3" not
  shift 3
  if ct_out="$(HOME="$ct_home" "$case_root/scripts/doctor.sh" personal 2>&1)"; then
    if ! grep -Fxq -- "$want" <<< "$ct_out"; then
      printf '%s\n' "$ct_out" >&2
      fail "test failed: Claude Code telemetry ($label): missing line: $want"
      status=1
      return
    fi
    for not in "$@"; do
      if grep -Fxq -- "$not" <<< "$ct_out"; then
        printf '%s\n' "$ct_out" >&2
        fail "test failed: Claude Code telemetry ($label): unexpected line: $not"
        status=1
        return
      fi
    done
    ok "test passed: Claude Code telemetry ($label)"
  else
    printf '%s\n' "$ct_out" >&2
    fail "test failed: doctor must stay exit 0 (Claude Code telemetry, $label)"
    status=1
  fi
}
#     CT-a) no endpoint file (no ~/.config at all) -> the no-file warn.
ct_case "no endpoint file" "$ct_root" "$ct_absent" "$ct_ok" "$ct_not_file" "$ct_unchecked"
#     CT-b) a regular file -> ok naming the path; the marker value is not shown.
mkdir -p "${ct_file%/*}"
printf 'http://dotfiles-doctor-probe.invalid:4318\n' > "$ct_file"
ct_case "endpoint file present" "$ct_root" "$ct_ok" "$ct_absent" "$ct_not_file" "$ct_unchecked"
if grep -Fq 'dotfiles-doctor-probe' <<< "$ct_out"; then
  fail "test failed: Claude Code telemetry: doctor printed the endpoint value"
  status=1
fi
#     CT-c) an unreadable file and a directory in its place -> the not-a-file warn.
chmod 000 "$ct_file"
ct_case "unreadable endpoint file" "$ct_root" "$ct_not_file" "$ct_ok" "$ct_absent"
rm -f "$ct_file"
mkdir "$ct_file"
ct_case "directory in the endpoint file's place" "$ct_root" "$ct_not_file" "$ct_ok" "$ct_absent"
rmdir "$ct_file"
#     CT-d) a directory on the path that cannot be entered -> not checked,
#           never "no file".
chmod 000 "${ct_file%/*}"
ct_case "endpoint file's directory not enterable" "$ct_root" "$ct_unchecked" "$ct_ok" "$ct_absent" "$ct_not_file"
chmod 755 "${ct_file%/*}"
#     CT-e) capability off with the file present -> not active, plus the
#           present-but-unused item.
ct_off_root="$fixture_home/.dotfiles-claude-telemetry-off"
copy_repo_fixture "$ct_off_root"
flip_profile_capability "$ct_off_root" personal enableClaudeTelemetry false
printf 'http://dotfiles-doctor-probe.invalid:4318\n' > "$ct_file"
ct_case "capability off" "$ct_off_root" "[ok] enableClaudeTelemetry not active (false)" "$ct_ok" "$ct_absent"
if ! grep -Fxq "[info] - $ct_file is present but not used (enableClaudeTelemetry=false)" <<< "$ct_out"; then
  printf '%s\n' "$ct_out" >&2
  fail "test failed: Claude Code telemetry (capability off): the present-but-unused item is missing"
  status=1
fi
rm -f "$ct_file"

#     CT-f) personal -> work leaves the telemetry env in the same HOME.
#           Work cannot remove it with apply; personal with the capability
#           off can. Check the actions and exit status, without pinning the
#           explanatory prose. Neither the env value nor unrelated settings
#           may be printed, and the report must not modify the live file.
ct_live="$ct_home/.claude/settings.json"
ct_inactive="[ok] enableClaudeTelemetry not active (false)"
ct_lingering_case() {
  local label="$1" case_profile="$2" expected="$3" ct_section
  shift 3
  if ! ct_out="$(HOME="$ct_home" "$ct_off_root/scripts/doctor.sh" "$case_profile" "$@" 2>&1)"; then
    fail "test failed: doctor must stay exit 0 (lingering telemetry, $label)"
    status=1
    return
  fi
  ct_section="$(printf '%s\n' "$ct_out" | sed -n '/^\[info\] == Claude Code telemetry (report-only) ==$/,/^\[info\] == Claude Code local allow (report-only) ==$/p')"
  if grep -Fq 'CANARY_CT_' <<< "$ct_out"; then
    fail "test failed: lingering telemetry ($label): live settings value leaked"
    status=1
    return
  fi
  case "$expected" in
    clean)
      if grep -Fxq "$ct_inactive" <<< "$ct_out" \
        && ! grep -Fq '[warn]' <<< "$ct_section"; then
        ok "test passed: lingering telemetry ($label)"
        return
      fi
      ;;
    manual|apply)
      if grep -F 'enableClaudeTelemetry=false' <<< "$ct_out" | grep -Fq "$ct_live" \
        && ! grep -Fxq "$ct_inactive" <<< "$ct_out"; then
        if [[ "$expected" == manual ]] \
          && grep -F "edit $(shell_quote_safe "$ct_live")" <<< "$ct_out" | grep -Fq 'delete CLAUDE_CODE_ENABLE_TELEMETRY, OTEL_METRICS_EXPORTER, OTEL_LOGS_EXPORTER, OTEL_EXPORTER_OTLP_PROTOCOL, OTEL_EXPORTER_OTLP_ENDPOINT and OTEL_LOG_TOOL_DETAILS from env'; then
          ok "test passed: lingering telemetry ($label)"
          return
        elif [[ "$expected" == apply ]] \
          && grep -F 'enableClaudeTelemetry=false' <<< "$ct_out" | grep -Fq 'chezmoi apply' \
          && grep -Fq '$ chezmoi apply' <<< "$ct_out"; then
          ok "test passed: lingering telemetry ($label)"
          return
        fi
      fi
      ;;
    unchecked)
      if grep -F '[warn] enableClaudeTelemetry=false' <<< "$ct_section" | grep -F "$ct_live" | grep -Fq 'unchecked' \
        && ! grep -Fxq "$ct_inactive" <<< "$ct_out"; then
        ok "test passed: lingering telemetry ($label)"
        return
      fi
      ;;
  esac
  printf '%s\n' "$ct_out" >&2
  fail "test failed: lingering telemetry ($label): expected $expected"
  status=1
}
ct_lingering_case "work, no live file" work clean
mkdir -p "${ct_live%/*}"
printf '{"env":{"CLAUDE_CODE_ENABLE_TELEMETRY":"1","OTEL_EXPORTER_OTLP_ENDPOINT":"http://CANARY_CT_ENDPOINT.invalid:4318"},"model":"CANARY_CT_MODEL"}\n' > "$ct_live"
cp "$ct_live" "$ct_home/settings.before"
ct_lingering_case "work, env left by personal" work manual
ct_lingering_case "work, actions only" work manual --actions-only
ct_lingering_case "personal, capability flipped off" personal apply
ct_lingering_case "personal, actions only" personal apply --actions-only
if ! cmp -s "$ct_live" "$ct_home/settings.before"; then
  fail "test failed: lingering telemetry: doctor modified live settings"
  status=1
fi
#     CT-g) only key presence matters, even if its value is zero. Without
#           that key, unrelated env settings must not trigger an action.
printf '{"env":{"CLAUDE_CODE_ENABLE_TELEMETRY":"0"}}\n' > "$ct_live"
ct_lingering_case "work, enable key with zero value" work manual
printf '{"env":{"OTHER_ENV":"CANARY_CT_OTHER"}}\n' > "$ct_live"
ct_lingering_case "work, no telemetry env" work clean
ct_lingering_case "personal, no telemetry env" personal clean
#     CT-h) match the hook probe's treatment of unreadable/non-regular
#           files and unsearchable parents. Never open a FIFO.
if [[ "$(id -u)" -ne 0 ]]; then
  chmod 000 "$ct_live"
  ct_lingering_case "unreadable live file" work unchecked
  chmod 600 "$ct_live"
  chmod 000 "${ct_live%/*}"
  ct_lingering_case "live parent not enterable" work unchecked
  chmod 755 "${ct_live%/*}"
else
  item "skipped lingering telemetry unreadable file/parent (root bypasses permissions)"
fi
rm -f "$ct_live"
mkdir "$ct_live"
ct_lingering_case "directory in live file's place" work unchecked
rmdir "$ct_live"
mkfifo "$ct_live"
ct_lingering_case "FIFO in live file's place" work unchecked
rm -f "$ct_live"
ln -s "$ct_home/missing-settings.json" "$ct_live"
ct_lingering_case "broken live symlink" work unchecked
rm -f "$ct_live"

# LA) Claude Code local allow (#538): the section says whether the local
#     allow file is there and how many rule lines it holds, never the rules.
#     It needs no capability, so the CT fixture serves (its telemetry flip
#     does not touch this section). Each case has its own HOME and exits 0.
la_home="$fixture_home/la"
la_file="$la_home/.config/dotfiles/claude-permissions-allow.local"
mkdir -p "$la_home"
la_ok3="[ok] local allow file present: $la_file (3 rule line(s), rules not shown) — after chezmoi apply, the managed ~/.claude/settings.json adds them to permissions.allow (WebFetch(domain:<host>) only; a line of another shape stops the apply; deny and ask still come first); a change not yet applied shows in the managed drift section"
la_absent="[ok] no local allow file ($la_file): permissions.allow holds the managed rules only"
la_not_file="[warn] $la_file is not a readable regular file — chezmoi apply stops on it (a broken link counts as no file: nothing is added); make it a file with one WebFetch(domain:<host>) rule per line (docs/claude-settings.md)"
la_unchecked="[warn] whether $la_file exists is not checked (a directory on its path cannot be entered)"
la_inactive="[ok] the claude-settings module is inactive for this profile: no managed settings read the local allow file"
la_unused="[info] - $la_file is present but not used (the claude-settings module is inactive for this profile)"
# la_case LABEL PROFILE WANT [NOT...] — doctor (PROFILE) with HOME=$la_home
# prints the line WANT and none of the lines NOT, and exits 0.
la_case() {
  local label="$1" la_profile="$2" want="$3" not
  shift 3
  if la_out="$(HOME="$la_home" "$ct_root/scripts/doctor.sh" "$la_profile" 2>&1)"; then
    if ! grep -Fxq -- "$want" <<< "$la_out"; then
      printf '%s\n' "$la_out" >&2
      fail "test failed: Claude Code local allow ($label): missing line: $want"
      status=1
      return
    fi
    for not in "$@"; do
      if grep -Fxq -- "$not" <<< "$la_out"; then
        printf '%s\n' "$la_out" >&2
        fail "test failed: Claude Code local allow ($label): unexpected line: $not"
        status=1
        return
      fi
    done
    ok "test passed: Claude Code local allow ($label)"
  else
    printf '%s\n' "$la_out" >&2
    fail "test failed: doctor must stay exit 0 (Claude Code local allow, $label)"
    status=1
  fi
}
#     LA-a) no file (no ~/.config at all) -> the no-file ok.
la_case "no local allow file" personal "$la_absent" "$la_ok3" "$la_not_file" "$la_unchecked" "$la_inactive"
#     LA-b) three rule lines among comments and blank lines (one indented
#           comment, one blank-only line, no final newline) -> ok with the
#           count; the marker host is not shown.
mkdir -p "${la_file%/*}"
printf '# hosts\n\nWebFetch(domain:dotfiles-allow-probe.example.test)\n  # indented\n   \nWebFetch(domain:a.example.test)\nWebFetch(domain:b.example.test)' > "$la_file"
la_case "local allow file present" personal "$la_ok3" "$la_absent" "$la_not_file" "$la_unchecked"
if grep -Fq 'dotfiles-allow-probe' <<< "$la_out"; then
  fail "test failed: Claude Code local allow: doctor printed a rule"
  status=1
fi
#     LA-c) a directory in the file's place -> the not-a-file warn; an
#           unreadable file the same (skipped as root, which reads it).
rm -f "$la_file"
mkdir "$la_file"
la_case "directory in the local allow file's place" personal "$la_not_file" "$la_ok3" "$la_absent"
rmdir "$la_file"
if [[ "$(id -u)" != "0" ]]; then
  printf 'WebFetch(domain:a.example.test)\n' > "$la_file"
  chmod 000 "$la_file"
  la_case "unreadable local allow file" personal "$la_not_file" "$la_absent"
  rm -f "$la_file"
#     LA-d) a directory on the path that cannot be entered -> not checked,
#           never "no file".
  chmod 000 "${la_file%/*}"
  la_case "local allow file's directory not enterable" personal "$la_unchecked" "$la_absent" "$la_not_file"
  chmod 755 "${la_file%/*}"
fi
#     LA-f) lines led by a blank that is not ASCII (U+3000 before a comment,
#           NBSP alone) are rule lines, as the template reads them (it trims
#           ASCII blanks only and stops the apply on them): with the one rule,
#           three. Run in a UTF-8 locale, where grep would take those as
#           blanks without the C locale (Codex review, PR #540). locale -a
#           spells the names differently (macOS C.UTF-8 / en_US.UTF-8, glibc
#           C.utf8 / en_US.utf8), so they are compared lowercased and without
#           "-" (Codex review R2, PR #540). Without one the case does not run:
#           a skip locally and a failure on CI (ci_gate), so the C-locale
#           count cannot go unchecked there.
la_utf8=""
while IFS= read -r la_loc; do
  case "$(printf '%s' "$la_loc" | LC_ALL=C tr 'A-Z' 'a-z' | LC_ALL=C tr -d '-')" in
    c.utf8|en_us.utf8) la_utf8="$la_loc"; break ;;
  esac
done < <(locale -a 2>/dev/null)
la_gate="$(ci_gate test -n "$la_utf8")"
mkdir -p "${la_file%/*}"
printf '\343\200\200# x\n\302\240\nWebFetch(domain:a.example.test)\n' > "$la_file"
if [[ "$la_gate" == run ]]; then
  if la_out="$(HOME="$la_home" LC_ALL="$la_utf8" "$ct_root/scripts/doctor.sh" personal 2>&1)" \
    && grep -Fxq -- "$la_ok3" <<< "$la_out"; then
    ok "test passed: Claude Code local allow (blanks that are not ASCII count as rule lines, $la_utf8)"
  else
    printf '%s\n' "$la_out" >&2
    fail "test failed: Claude Code local allow: blanks that are not ASCII were not counted as rule lines ($la_utf8)"
    status=1
  fi
elif [[ "$la_gate" == fail ]]; then
  fail "test failed: Claude Code local allow: no UTF-8 locale (C.UTF-8 or en_US.UTF-8, in any spelling) on CI, so the C-locale count of blanks that are not ASCII was not checked"
  status=1
else
  item "no UTF-8 locale here (C.UTF-8 or en_US.UTF-8, in any spelling); the C-locale count of blanks that are not ASCII was not checked"
fi
rm -f "$la_file"
#     LA-e) work (claude-settings inactive) with the file present -> the
#           inactive ok and the present-but-unused item.
printf 'WebFetch(domain:a.example.test)\n' > "$la_file"
la_case "claude-settings inactive (work)" work "$la_inactive" "$la_absent" "$la_not_file"
if ! grep -Fxq -- "$la_unused" <<< "$la_out"; then
  printf '%s\n' "$la_out" >&2
  fail "test failed: Claude Code local allow (work): the present-but-unused item is missing"
  status=1
fi
rm -f "$la_file"

# DR) enableDirenv selects the doctor check only (#401): with it false, the
#     report says the check is skipped and that the shell hook still runs,
#     not that direnv is off (the managed ~/.zshrc registers the hook
#     wherever direnv is installed).
direnv_root="$fixture_home/.dotfiles-direnv-off"
copy_repo_fixture "$direnv_root"
set_capability_all "$direnv_root" enableDirenv false
direnv_rc=0
direnv_out="$(HOME="$fixture_home" "$direnv_root/scripts/doctor.sh" personal 2>&1)" || direnv_rc=$?
if [[ "$direnv_rc" -ne 0 ]]; then
  doctor_exit_fail "enableDirenv=false" "$direnv_rc" "$direnv_out"
  status=1
elif grep -Fxq "[info] - direnv check skipped for profile (enableDirenv=false selects the check only; the shell hook still loads an allowed .envrc wherever direnv is installed)" <<< "$direnv_out" \
  && ! grep -Fq "direnv disabled" <<< "$direnv_out"; then
  ok "test passed: enableDirenv=false reports the skipped check and the hook that still runs, not direnv off"
else
  printf '%s\n' "$direnv_out" >&2
  fail "test failed: enableDirenv=false must report the skipped check without saying direnv is off"
  status=1
fi

# P2) trust list (#119 PR3): the injection-guard section points to the
#     non-committed trust list, and the private-backup section reports its
#     presence contents-blind (it is in backup-paths.yaml). The fixture HOME has
#     no trust list, so it must show as a baseline-absent target. Reuses the
#     default (case P) gh_out before case Q overwrites it.
if grep -Fq "trust list: ~/.config/dotfiles/github-trust.local" <<< "$gh_out" \
  && grep -Fq "baseline absent: .config/dotfiles/github-trust.local" <<< "$gh_out"; then
  ok "test passed: trust list wired (injection-guard pointer + backup catalog presence, contents-blind)"
else
  printf '%s\n' "$gh_out" >&2
  fail "test failed: trust list pointer or backup-catalog presence not reported"
  status=1
fi

# P3) trust list PRESENT: doctor must report it present via the backup catalog
#     but NEVER echo its contents (contents-blind even when the file exists). A
#     canary line catches a regression that read/leaked the file. Clean up after
#     so later cases (Q) see the absent state again.
mkdir -p "$fixture_home/.config/dotfiles"
printf 'trusted-login = CANARY_TRUST_LEAK_7f3a\n' \
  > "$fixture_home/.config/dotfiles/github-trust.local"
if tl_out="$(HOME="$fixture_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "baseline present: .config/dotfiles/github-trust.local" <<< "$tl_out" \
    && ! grep -Fq "CANARY_TRUST_LEAK_7f3a" <<< "$tl_out"; then
    ok "test passed: trust list present reported, contents never echoed (contents-blind)"
  else
    printf '%s\n' "$tl_out" >&2
    fail "test failed: trust list present-state or contents-blind invariant not held"
    status=1
  fi
else
  printf '%s\n' "$tl_out" >&2
  fail "test failed: doctor must stay exit 0 (trust list present)"
  status=1
fi
rm -f "$fixture_home/.config/dotfiles/github-trust.local"

# Q) hook body PRESENT (executable) in the fixture HOME -> the isolated-reader
#    line flips from the body-absent warn (case P) to the wired ok. Presence is
#    reported contents-blind (doctor never reads the body). Clean up after so
#    later cases see the absent state again.
set_capability_all "$gh_root" gateGitHubMcp true
set_capability_all "$gh_root" enableGitHubIsolatedReader true
mkdir -p "$fixture_home/.claude/agent-tools/scripts"
printf '#!/bin/sh\nexit 0\n' > "$fixture_home/.claude/agent-tools/scripts/personal-safe-gh-hook"
chmod +x "$fixture_home/.claude/agent-tools/scripts/personal-safe-gh-hook"
# Codex parity (#181): deploy the Codex-home body too so the codex-settings line
# flips to its wired ok (present, contents-blind). Its stable path mirrors the
# Claude one under ~/.codex (agent-tools#146).
mkdir -p "$fixture_home/.codex/agent-tools/scripts"
printf '#!/bin/sh\nexit 0\n' > "$fixture_home/.codex/agent-tools/scripts/personal-safe-gh-hook"
chmod +x "$fixture_home/.codex/agent-tools/scripts/personal-safe-gh-hook"
if gh_out="$(HOME="$fixture_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "denies the github MCP server" <<< "$gh_out" \
    && grep -Fq "managed settings.json registers the PreToolUse hook -> safe-gh steering (fail-open, not a boundary); hook body present" <<< "$gh_out" \
    && grep -Fq "managed ~/.codex/hooks.json registers the PreToolUse hook -> safe-gh steering (fail-open, not a boundary); hook body present" <<< "$gh_out"; then
    ok "test passed: gateGitHubMcp=true enforced; Claude & Codex hook registration + present bodies reported as wired steering"
  else
    printf '%s\n' "$gh_out" >&2
    fail "test failed: gateGitHubMcp wired-state or isolated-reader (Claude/Codex) wired state not reported"
    status=1
  fi
else
  printf '%s\n' "$gh_out" >&2
  fail "test failed: doctor must stay exit 0 (GitHub guard, flipped true)"
  status=1
fi
rm -f "$fixture_home/.claude/agent-tools/scripts/personal-safe-gh-hook"
rm -f "$fixture_home/.codex/agent-tools/scripts/personal-safe-gh-hook"

# R) enforceAiSandbox=true: the injection-guard section discloses the human-legit
#    write gate as ACTIVE (it rides on enforceAiSandbox), with the always-on secret
#    floor declared too. Covers the other branch; case P covered the inert
#    (enforceAiSandbox=false) branch. Builds on case Q's mutated copy
#    (claude-settings active for personal). exit 0.
set_capability_all "$gh_root" enforceAiSandbox true
if gh_out="$(HOME="$fixture_home" "$gh_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "human-legit write gate active" <<< "$gh_out" \
    && grep -Fxq "$gh_secret_floor_declared" <<< "$gh_out" \
    && ! grep -Fq "secret floor active" <<< "$gh_out"; then
    ok "test passed: enforceAiSandbox=true -> human-legit write gate active (secret floor declared too)"
  else
    printf '%s\n' "$gh_out" >&2
    fail "test failed: human-legit write gate active-state not reported when enforceAiSandbox=true"
    status=1
  fi
else
  printf '%s\n' "$gh_out" >&2
  fail "test failed: doctor must stay exit 0 (human-legit write gate active)"
  status=1
fi

# QL) quality loop hooks (#199): enableQualityLoopHooks is ON for committed
#     personal, so doctor reports the registration in BOTH AI homes plus the
#     agent-tools-deployed bodies' presence (contents-blind), and the
#     checks.local.json declaration presence (contents-blind — it names
#     commands the hooks run). Own fixture copy so the flips here never
#     couple to the injection-guard cases above. doctor stays exit 0
#     throughout (report-only).
ql_root="$fixture_home/.dotfiles-qlhooks"
copy_repo_fixture "$ql_root"
ql_claude="$fixture_home/.claude/agent-tools/scripts"
ql_codex="$fixture_home/.codex/agent-tools/scripts"
#     QL-a) no bodies deployed, no checks file -> both homes warn body-absent
#           (fail-open no-op) and the checks-absent item shows.
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "managed ~/.claude/settings.json registers the quality-loop hooks but a body is absent, or not a file this user can read and execute: personal-fast-edit-check personal-changed-scope-qa" <<< "$ql_out" \
    && grep -Fq "managed ~/.codex/hooks.json registers the quality-loop hooks but a body is absent, or not a file this user can read and execute: personal-fast-edit-check personal-changed-scope-qa" <<< "$ql_out" \
    && grep -Fq "checks.local.json absent" <<< "$ql_out"; then
    ok "test passed: quality-loop hooks registered in both homes with absent bodies warned (fail-open) and no check declaration reported"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: quality-loop hooks absent-body / absent-declaration state not reported"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (quality loop hooks, bodies absent)"
  status=1
fi
#     QL-b) one body missing in one home -> that home warns naming ONLY the
#           missing body; the fully deployed home reports ok. Plus a checks
#           file whose content must never be echoed (canary).
mkdir -p "$ql_claude" "$ql_codex" "$fixture_home/.config/agent-tools"
for ql_body in personal-fast-edit-check personal-changed-scope-qa; do
  printf '#!/bin/sh\nexit 0\n' > "$ql_claude/$ql_body"
  chmod +x "$ql_claude/$ql_body"
done
printf '#!/bin/sh\nexit 0\n' > "$ql_codex/personal-fast-edit-check"
chmod +x "$ql_codex/personal-fast-edit-check"
printf '{"/canary/repo": {"qa_checks": [{"name": "CANARY_CHECK_LEAK_5b1e", "command": ["true"]}]}}\n' \
  > "$fixture_home/.config/agent-tools/checks.local.json"
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "managed ~/.claude/settings.json registers PostToolUse(Edit|Write) -> fast-edit-check and Stop -> changed-scope-qa (best-effort, not a boundary); both bodies present" <<< "$ql_out" \
    && grep -Fq "managed ~/.codex/hooks.json registers the quality-loop hooks but a body is absent, or not a file this user can read and execute: personal-changed-scope-qa (" <<< "$ql_out" \
    && grep -Fq "checks.local.json present (contents never read" <<< "$ql_out" \
    && ! grep -Fq "CANARY_CHECK_LEAK_5b1e" <<< "$ql_out"; then
    ok "test passed: Claude home wired ok, Codex home warns only the missing body, checks file present reported contents-blind"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: partial-deploy / checks-present state not reported, or the checks file was echoed"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (quality loop hooks, partial deploy)"
  status=1
fi
#     QL-c) both homes fully deployed -> both ok lines (Codex with its trust
#           honest-label).
printf '#!/bin/sh\nexit 0\n' > "$ql_codex/personal-changed-scope-qa"
chmod +x "$ql_codex/personal-changed-scope-qa"
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "managed ~/.claude/settings.json registers PostToolUse(Edit|Write) -> fast-edit-check and Stop -> changed-scope-qa (best-effort, not a boundary); both bodies present" <<< "$ql_out" \
    && grep -Fq "managed ~/.codex/hooks.json registers PostToolUse(Edit|Write) -> fast-edit-check and Stop -> changed-scope-qa (best-effort, not a boundary); both bodies present (Codex: inert until a one-time /hooks trust)" <<< "$ql_out"; then
    ok "test passed: quality-loop hooks reported wired in both homes once every body is deployed (Codex line carries the trust caveat)"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: fully deployed quality-loop hooks not reported as wired in both homes"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (quality loop hooks, fully deployed)"
  status=1
fi
#     QL-c2) checks.local.json that is not a regular file (a directory, a
#            dangling symlink) -> the hooks treat it as a config error and
#            run nothing, built-in checks included (agent-tools#814), so
#            doctor warns instead of reporting it absent or present (#655).
for ql_kind in directory dangling-symlink; do
  rm -f "$fixture_home/.config/agent-tools/checks.local.json"
  case "$ql_kind" in
    directory) mkdir "$fixture_home/.config/agent-tools/checks.local.json" ;;
    dangling-symlink) ln -s "$fixture_home/.config/agent-tools/no-such-target.json" "$fixture_home/.config/agent-tools/checks.local.json" ;;
  esac
  if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
    if grep -Fq "[warn] check declarations: ~/.config/agent-tools/checks.local.json is not a regular file" <<< "$ql_out" \
      && ! grep -Fq "checks.local.json absent" <<< "$ql_out" \
      && ! grep -Fq "checks.local.json present" <<< "$ql_out"; then
      ok "test passed: a checks.local.json $ql_kind is warned as not a regular file (neither absent nor present)"
    else
      printf '%s\n' "$ql_out" >&2
      fail "test failed: a checks.local.json $ql_kind not warned as not a regular file"
      status=1
    fi
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: doctor must stay exit 0 (quality loop hooks, checks.local.json $ql_kind)"
    status=1
  fi
  rm -rf "$fixture_home/.config/agent-tools/checks.local.json"
done
#     QL-c3) a checks file whose directory cannot be searched -> the hooks
#            cannot stat it and treat that as a config error, so doctor warns
#            it could not be checked, never "absent" (Codex review, PR #660).
if [[ "$(id -u)" != "0" ]]; then
  printf '{}\n' > "$fixture_home/.config/agent-tools/checks.local.json"
  chmod 000 "$fixture_home/.config/agent-tools"
  if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
    if grep -Fq "[warn] check declarations: ~/.config/agent-tools/checks.local.json could not be checked" <<< "$ql_out" \
      && ! grep -Fq "checks.local.json absent" <<< "$ql_out" \
      && ! grep -Fq "checks.local.json present" <<< "$ql_out"; then
      ok "test passed: a checks.local.json in a directory that cannot be searched is warned as not checked (never absent)"
    else
      printf '%s\n' "$ql_out" >&2
      fail "test failed: a checks.local.json in a directory that cannot be searched not warned as not checked"
      status=1
    fi
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: doctor must stay exit 0 (quality loop hooks, checks dir not searchable)"
    status=1
  fi
  chmod 755 "$fixture_home/.config/agent-tools"
fi
rm -rf "$ql_claude" "$ql_codex" "$fixture_home/.config/agent-tools"
#     QL-d) capability off -> the not-wired ok line and none of the wired /
#           dangling lines (dead-capability guard in the other direction).
set_capability_all "$ql_root" enableQualityLoopHooks false
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "quality loop hooks not wired (enableQualityLoopHooks=false)" <<< "$ql_out" \
    && ! grep -Fq "enableQualityLoopHooks=true" <<< "$ql_out"; then
    ok "test passed: enableQualityLoopHooks=false reports not wired and nothing else"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: enableQualityLoopHooks=false state not reported cleanly"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (quality loop hooks, capability off)"
  status=1
fi
#     QL-d2) capability off but a registration LINGERS in the live files (a
#            flip not yet applied here; after a profile switch, QL-f):
#            doctor must warn instead of the not-wired ok, naming the file
#            and, as codex-settings is active, the apply that removes it,
#            and must not echo the file's contents (canary). Codex review,
#            PR #200.
mkdir -p "$fixture_home/.claude" "$fixture_home/.codex"
printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/x/.codex/agent-tools/scripts/personal-changed-scope-qa"}]}]},"CANARY_LINGER_LEAK_9c2d":true}\n' \
  > "$fixture_home/.codex/hooks.json"
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[warn] enableQualityLoopHooks=false but a quality-loop hook registration lingers in $fixture_home/.codex/hooks.json (this profile manages the file) — run chezmoi apply to remove it" <<< "$ql_out" \
    && ! grep -Fq "quality loop hooks not wired (enableQualityLoopHooks=false)" <<< "$ql_out" \
    && ! grep -Fq "CANARY_LINGER_LEAK_9c2d" <<< "$ql_out"; then
    ok "test passed: enableQualityLoopHooks=false with a lingering registration warns (file named, contents never echoed)"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: lingering quality-loop registration not warned, or the file was echoed"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (quality loop hooks, lingering registration)"
  status=1
fi
rm -f "$fixture_home/.codex/hooks.json"
#     QL-e) capability on but the claude-settings module removed -> dangling
#           warn for the Claude home (the Codex home still reports normally).
set_capability_all "$ql_root" enableQualityLoopHooks true
remove_module_all "$ql_root" claude-settings
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "enableQualityLoopHooks=true but the claude-settings module is inactive for this profile" <<< "$ql_out" \
    && grep -Fq "managed ~/.codex/hooks.json registers the quality-loop hooks but a body is absent" <<< "$ql_out"; then
    ok "test passed: enableQualityLoopHooks=true with claude-settings inactive is reported as dangling (Codex side unaffected)"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: dangling enableQualityLoopHooks not reported"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (quality loop hooks dangling)"
  status=1
fi
#     QL-e2) the same run: the other Claude-side capabilities committed true
#            each report their own dangling warn (no managed settings.json
#            carries them), and the injection-guard tiers that describe the
#            managed file (secret floor, human-legit gate, main-push note)
#            are not reported.
for ql_dangling in \
  "gateUnusedClaudeMcp=true but the claude-settings module is inactive for this profile; no managed settings carry the MCP deny (dangling capability)" \
  "enableToolCallRecordHook=true but the claude-settings module is inactive for this profile; no managed settings carry the record hook (dangling capability)" \
  "enableJaReplyGuardHook=true but the claude-settings module is inactive for this profile; no managed settings carry the Japanese reply guard (dangling capability)" \
  "enableInstructionUpdateNoticeHook=true but the claude-settings module is inactive for this profile; no managed settings carry the instruction update notice (dangling capability)" \
  "enableClaudeTelemetry=true but the claude-settings module is inactive for this profile; no managed settings carry the telemetry env (dangling capability)" \
  "gateGitHubMcp=true but the claude-settings module is inactive for this profile; no managed settings carry the MCP deny (dangling capability)" \
  "enableGitHubIsolatedReader=true but the claude-settings module is inactive for this profile; no managed settings carry the hook registration (dangling capability)"; do
  if grep -Fxq "[warn] $ql_dangling" <<< "$ql_out"; then
    ok "test passed: ${ql_dangling%% but *} with claude-settings inactive is reported as dangling"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: dangling ${ql_dangling%% but *} not reported (missing: [warn] $ql_dangling)"
    status=1
  fi
done
if ! grep -Fq "secret floor declared" <<< "$ql_out" \
  && ! grep -Fq "human-legit write gate" <<< "$ql_out" \
  && ! grep -Fq "main-push deny is leaky steering" <<< "$ql_out"; then
  ok "test passed: with claude-settings inactive the secret floor / human-legit gate / main-push note are not reported"
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: the injection-guard tiers of the managed settings.json are reported with claude-settings inactive"
  status=1
fi
#     QL-f) after a profile switch (#201): both hook capabilities off and
#           claude-settings inactive (still removed above), with the safe-gh
#           and quality-loop registrations left in both live files. Each
#           file gets one action per capability: the unmanaged Claude file
#           says apply will not remove it, the managed Codex file names the
#           apply; no not-wired / not-active ok, and no file contents
#           (canary). With the files gone both ok lines come back (after
#           QL-f2 / QL-f3).
set_capability_all "$ql_root" enableQualityLoopHooks false
set_capability_all "$ql_root" enableGitHubIsolatedReader false
for ql_live in "$fixture_home/.claude/settings.json" "$fixture_home/.codex/hooks.json"; do
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"/x/agent-tools/scripts/personal-safe-gh-hook"}]}],"Stop":[{"hooks":[{"type":"command","command":"/x/agent-tools/scripts/personal-changed-scope-qa"}]}]},"CANARY_SWITCH_LEAK_4e7a":true}\n' \
    > "$ql_live"
done
ql_unmanaged="(applied by another profile, or written by hand; this profile does not manage the file, so apply will not remove it) — remove the hooks by hand"
ql_managed="(this profile manages the file) — run chezmoi apply to remove it"
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[warn] enableGitHubIsolatedReader=false but a safe-gh hook registration lingers in $fixture_home/.claude/settings.json $ql_unmanaged" <<< "$ql_out" \
    && grep -Fxq "[warn] enableGitHubIsolatedReader=false but a safe-gh hook registration lingers in $fixture_home/.codex/hooks.json $ql_managed" <<< "$ql_out" \
    && grep -Fxq "[warn] enableQualityLoopHooks=false but a quality-loop hook registration lingers in $fixture_home/.claude/settings.json $ql_unmanaged" <<< "$ql_out" \
    && grep -Fxq "[warn] enableQualityLoopHooks=false but a quality-loop hook registration lingers in $fixture_home/.codex/hooks.json $ql_managed" <<< "$ql_out" \
    && ! grep -Fq "enableGitHubIsolatedReader not active (false)" <<< "$ql_out" \
    && ! grep -Fq "quality loop hooks not wired (enableQualityLoopHooks=false)" <<< "$ql_out" \
    && ! grep -Fq "CANARY_SWITCH_LEAK_4e7a" <<< "$ql_out"; then
    ok "test passed: hook registrations left by a profile switch warn per file and capability, naming apply only where this profile manages the file (contents never echoed)"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: hook registrations left by a profile switch not warned per file with the right remedy, or a file was echoed"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (hook registrations left by a profile switch)"
  status=1
fi
#     QL-f2) the same state under --actions-only: each lingering file is a
#            next action with its remedy (apply for the managed Codex file;
#            hand removal, quoted path and the herdr re-install note for the
#            Claude one), and nothing else is printed but the count of the
#            warnings without a step (#763).
ql_claude_q="$(LC_ALL=C printf '%q' "$fixture_home/.claude/settings.json")"
if ql_only="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal --actions-only 2>&1)"; then
  if grep -Eq "^\[info\] [0-9]+\. enableGitHubIsolatedReader=false but a safe-gh hook registration lingers in " <<< "$ql_only" \
    && grep -Fq ". enableGitHubIsolatedReader=false but a safe-gh hook registration lingers in $fixture_home/.claude/settings.json $ql_unmanaged" <<< "$ql_only" \
    && grep -Fq ". enableQualityLoopHooks=false but a quality-loop hook registration lingers in $fixture_home/.codex/hooks.json $ql_managed" <<< "$ql_only" \
    && grep -Fxq "        edit $ql_claude_q and delete the hook entries that run personal-safe-gh-hook, keeping the rest of the file" <<< "$ql_only" \
    && grep -Fxq "        edit $ql_claude_q and delete the hook entries that run personal-fast-edit-check or personal-changed-scope-qa, keeping the rest of the file" <<< "$ql_only" \
    && ! grep -Fq "rm -i" <<< "$ql_only" \
    && grep -Fxq "        \$ chezmoi apply" <<< "$ql_only" \
    && [[ -z "$(grep -E '^\[(ok|warn)\]' <<< "$ql_only" | grep -Fv "[warn] warnings with no step in this list: ")" ]] \
    && ! grep -Fq "CANARY_SWITCH_LEAK_4e7a" <<< "$ql_only"; then
    ok "test passed: lingering hook registrations reach --actions-only as next actions with their remedies"
  else
    printf '%s\n' "$ql_only" >&2
    fail "test failed: lingering hook registrations missing from --actions-only, or their remedies wrong"
    status=1
  fi
else
  printf '%s\n' "$ql_only" >&2
  fail "test failed: doctor must stay exit 0 (lingering hook registrations, --actions-only)"
  status=1
fi
#     QL-f4) only the PostToolUse half of the quality loop left (fast-edit-
#            check, no Stop entry): still a lingering registration (Codex
#            review R2, #201), and the safe-gh hook is not reported.
rm -f "$fixture_home/.codex/hooks.json"
printf '{"hooks":{"PostToolUse":[{"matcher":"Edit|Write","hooks":[{"type":"command","command":"/x/agent-tools/scripts/personal-fast-edit-check"}]}]}}\n' \
  > "$fixture_home/.claude/settings.json"
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[warn] enableQualityLoopHooks=false but a quality-loop hook registration lingers in $fixture_home/.claude/settings.json $ql_unmanaged" <<< "$ql_out" \
    && grep -Fxq "[ok] enableGitHubIsolatedReader not active (false)" <<< "$ql_out" \
    && ! grep -Fq "quality loop hooks not wired (enableQualityLoopHooks=false)" <<< "$ql_out"; then
    ok "test passed: a lingering fast-edit-check registration alone counts as a lingering quality-loop hook"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: a lingering fast-edit-check registration alone was not reported"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (lingering fast-edit-check registration)"
  status=1
fi
#     QL-f3) a live file that is there but cannot be read: the registration is
#            unchecked, so doctor warns that per capability instead of either
#            ok line. Skipped as root (root reads mode 000).
ql_unchecked="is not a regular file or could not be read as JSON, so a lingering"
if [[ "$(id -u)" != "0" ]]; then
  chmod 000 "$fixture_home/.claude/settings.json"
  if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
    if grep -Fxq "[warn] enableGitHubIsolatedReader=false but $fixture_home/.claude/settings.json $ql_unchecked safe-gh hook registration there is unchecked" <<< "$ql_out" \
      && grep -Fxq "[warn] enableQualityLoopHooks=false but $fixture_home/.claude/settings.json $ql_unchecked quality-loop hook registration there is unchecked" <<< "$ql_out" \
      && ! grep -Fq "enableGitHubIsolatedReader not active (false)" <<< "$ql_out" \
      && ! grep -Fq "quality loop hooks not wired (enableQualityLoopHooks=false)" <<< "$ql_out"; then
      ok "test passed: an unreadable live file leaves the hook registrations unchecked (warned, no not-wired ok)"
    else
      printf '%s\n' "$ql_out" >&2
      fail "test failed: an unreadable live file was not reported as unchecked, or an ok line still showed"
      status=1
    fi
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: doctor must stay exit 0 (unreadable live hook file)"
    status=1
  fi
  chmod 600 "$fixture_home/.claude/settings.json"
fi
#     QL-f3b) a live file jq cannot read whose text names a body: it may
#            register it, so the step is to make it JSON and look again, not
#            to apply or to edit an entry (Codex review, PR #775).
printf '{"permissions":{"allow":["Bash(/x/agent-tools/scripts/personal-changed-scope-qa)"]},}\n' > "$fixture_home/.claude/settings.json"
doctor_expect "a live file that is no JSON but names a hook body says to make it JSON first" \
  env HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal -- \
  "[warn] enableQualityLoopHooks=false but whether $fixture_home/.claude/settings.json registers the quality-loop hook is not checked: its text names it, and the file is not one valid JSON object" \
  "        make $ql_claude_q valid JSON (jq empty names the place of a syntax error; NaN and 01 are no JSON either), then run doctor again: it has the step for a registration that is there" \
  "[warn] enableGitHubIsolatedReader=false but $fixture_home/.claude/settings.json $ql_unchecked safe-gh hook registration there is unchecked" \
  ! "quality-loop hook registration lingers in $fixture_home/.claude" "quality loop hooks not wired" "enableGitHubIsolatedReader not active (false)"
#     QL-f3b2) a command that names a body in a form doctor does not judge:
#            the step is to look at it, never to apply or to delete it unseen
#            (Codex review, PR #775).
printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh -c %s"}]}]}}\n' "'true # /x/agent-tools/scripts/personal-changed-scope-qa'" > "$fixture_home/.claude/settings.json"
doctor_expect "a hook command that only names a hook body is to be looked at" \
  env HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal --actions-only -- \
  "~enableQualityLoopHooks=false but something under \"hooks\" in $fixture_home/.claude/settings.json names the quality-loop hook's script in a form doctor does not judge, so it may still run" \
  "        open $ql_claude_q, look at each hook entry that names personal-fast-edit-check or personal-changed-scope-qa in any of its fields, and delete those that run it, keeping the rest of the file" \
  ! "quality-loop hook registration lingers in $fixture_home/.claude"
#     QL-f3b3) no command names a body, but one could put the name together as
#            it runs: said not to be checked, with no step and no ok (Codex
#            review, PR #775).
printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/x/agent-tools/scripts/personal-changed-*"}]}]}}\n' > "$fixture_home/.claude/settings.json"
doctor_expect "a hook command doctor does not read is no proof that no hook is left" \
  env HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal -- \
  "[info] - enableQualityLoopHooks=false and no hook in $fixture_home/.claude/settings.json names the quality-loop hook's script, but whether one runs it is not checked: some hold shell syntax, other text or a field doctor does not read" \
  "[info] - enableGitHubIsolatedReader=false and no hook in $fixture_home/.claude/settings.json names the safe-gh hook's script, but whether one runs it is not checked: some hold shell syntax, other text or a field doctor does not read" \
  ! "quality-loop hook registration lingers in $fixture_home/.claude" "quality loop hooks not wired" "enableGitHubIsolatedReader not active (false)"
#     QL-f3c) valid JSON and no jq that runs: nothing is wrong with the file,
#            so there is no step for it (Codex review, PR #775).
printf '{"permissions":{"allow":["Bash(/x/agent-tools/scripts/personal-changed-scope-qa)"]}}\n' > "$fixture_home/.claude/settings.json"
mkdir -p "$fixture_home/no-jq"
printf '#!/bin/sh\nexit 127\n' > "$fixture_home/no-jq/jq"
chmod +x "$fixture_home/no-jq/jq"
doctor_expect "a valid live file and no jq that runs: not checked, and no step to make it JSON" \
  env HOME="$fixture_home" PATH="$fixture_home/no-jq:$PATH" "$ql_root/scripts/doctor.sh" personal -- \
  "[warn] enableQualityLoopHooks=false but whether a quality-loop hook registration lingers in $fixture_home/.claude/settings.json is not checked: jq, which reads the file, is not on PATH or does not run" \
  ! "valid JSON (jq empty" "quality-loop hook registration lingers in $fixture_home/.claude/settings.json (" "quality loop hooks not wired"
#     QL-f5) a FIFO in place of ~/.codex/hooks.json: not a regular file, so it
#            is never read (a grep on it would block for good) and both
#            registrations there are unchecked. The run has a deadline, so a
#            doctor that reads the FIFO fails the case instead of hanging the
#            suite (same as OCP-i10).
rm -f "$fixture_home/.claude/settings.json"
mkfifo "$fixture_home/.codex/hooks.json"
HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal > "$fixture_home/ql-fifo.out" 2>&1 &
ql_fifo_pid=$!
ql_fifo_waited=0
while kill -0 "$ql_fifo_pid" 2>/dev/null && [[ "$ql_fifo_waited" -lt 120 ]]; do
  sleep 1
  ql_fifo_waited=$((ql_fifo_waited + 1))
done
if kill -0 "$ql_fifo_pid" 2>/dev/null; then
  kill_tree "$ql_fifo_pid"
  wait "$ql_fifo_pid" 2>/dev/null || true
  fail "test failed: a FIFO in place of ~/.codex/hooks.json hung doctor (killed after 120s)"
  status=1
elif wait "$ql_fifo_pid"; then
  ql_out="$(cat "$fixture_home/ql-fifo.out")"
  if grep -Fxq "[warn] enableGitHubIsolatedReader=false but $fixture_home/.codex/hooks.json $ql_unchecked safe-gh hook registration there is unchecked" <<< "$ql_out" \
    && grep -Fxq "[warn] enableQualityLoopHooks=false but $fixture_home/.codex/hooks.json $ql_unchecked quality-loop hook registration there is unchecked" <<< "$ql_out" \
    && ! grep -Fq "enableGitHubIsolatedReader not active (false)" <<< "$ql_out" \
    && ! grep -Fq "quality loop hooks not wired (enableQualityLoopHooks=false)" <<< "$ql_out"; then
    ok "test passed: a FIFO in place of a live hook file is not read and leaves the registrations unchecked (no hang)"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: a FIFO in place of a live hook file was not reported as unchecked, or an ok line still showed"
    status=1
  fi
else
  ql_fifo_rc=$?
  doctor_exit_fail "a FIFO in place of ~/.codex/hooks.json" "$ql_fifo_rc" "$(cat "$fixture_home/ql-fifo.out")"
fi
rm -f "$fixture_home/.claude/settings.json" "$fixture_home/.codex/hooks.json" "$fixture_home/ql-fifo.out"
#     QL-f6) a live file whose absence cannot be confirmed (#439): ~/.claude
#            without search permission, holding both registrations
#            ([[ -e ]] is false for the file there), and ~/.codex a symlink
#            loop. Each file leaves both registrations unchecked (warned),
#            with no ok line and no lingering action (nothing was read).
#            Skipped as root (root searches a directory without x).
ql_unentered="exists cannot be told (a parent directory could not be entered), so a lingering"
if [[ "$(id -u)" != "0" ]]; then
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"/x/agent-tools/scripts/personal-safe-gh-hook"}]}],"Stop":[{"hooks":[{"type":"command","command":"/x/agent-tools/scripts/personal-changed-scope-qa"}]}]}}\n' \
    > "$fixture_home/.claude/settings.json"
  chmod u-x "$fixture_home/.claude"
  mv "$fixture_home/.codex" "$fixture_home/.codex.aside"
  ln -s "$fixture_home/.codex" "$fixture_home/.codex"
  if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
    if grep -Fxq "[warn] enableGitHubIsolatedReader=false but whether $fixture_home/.claude/settings.json $ql_unentered safe-gh hook registration there is unchecked" <<< "$ql_out" \
      && grep -Fxq "[warn] enableQualityLoopHooks=false but whether $fixture_home/.claude/settings.json $ql_unentered quality-loop hook registration there is unchecked" <<< "$ql_out" \
      && grep -Fxq "[warn] enableGitHubIsolatedReader=false but whether $fixture_home/.codex/hooks.json $ql_unentered safe-gh hook registration there is unchecked" <<< "$ql_out" \
      && grep -Fxq "[warn] enableQualityLoopHooks=false but whether $fixture_home/.codex/hooks.json $ql_unentered quality-loop hook registration there is unchecked" <<< "$ql_out" \
      && ! grep -Fq "registration lingers" <<< "$ql_out" \
      && ! grep -Fq "enableGitHubIsolatedReader not active (false)" <<< "$ql_out" \
      && ! grep -Fq "quality loop hooks not wired (enableQualityLoopHooks=false)" <<< "$ql_out"; then
      ok "test passed: a live hook file under an unsearchable ~/.claude or a looping ~/.codex leaves the registrations unchecked (warned, no not-wired ok)"
    else
      printf '%s\n' "$ql_out" >&2
      fail "test failed: a live hook file whose absence cannot be confirmed was skipped as absent, or an ok line still showed"
      status=1
    fi
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: doctor must stay exit 0 (live hook file under an unsearchable parent)"
    status=1
  fi
  chmod u+x "$fixture_home/.claude"
  rm -f "$fixture_home/.claude/settings.json" "$fixture_home/.codex"
  mv "$fixture_home/.codex.aside" "$fixture_home/.codex"
fi
#     QL-f7) the contrast: absence confirmed through the parent (#439):
#            ~/.claude missing (ENOENT) and ~/.codex a regular file
#            (ENOTDIR). Neither live file can exist, so both capabilities
#            report not wired and nothing is unchecked.
mv "$fixture_home/.claude" "$fixture_home/.claude.aside"
mv "$fixture_home/.codex" "$fixture_home/.codex.aside"
: > "$fixture_home/.codex"
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[ok] enableGitHubIsolatedReader not active (false)" <<< "$ql_out" \
    && grep -Fxq "[ok] quality loop hooks not wired (enableQualityLoopHooks=false)" <<< "$ql_out" \
    && ! grep -Fq "registration there is unchecked" <<< "$ql_out" \
    && ! grep -Fq "registration lingers" <<< "$ql_out"; then
    ok "test passed: a live hook file whose parent is missing or not a directory is confirmed absent (not wired)"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: a missing or non-directory parent of a live hook file was not read as absent"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (live hook file with a missing or non-directory parent)"
  status=1
fi
rm -f "$fixture_home/.codex"
mv "$fixture_home/.claude.aside" "$fixture_home/.claude"
mv "$fixture_home/.codex.aside" "$fixture_home/.codex"
if ql_out="$(HOME="$fixture_home" "$ql_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[ok] enableGitHubIsolatedReader not active (false)" <<< "$ql_out" \
    && grep -Fxq "[ok] quality loop hooks not wired (enableQualityLoopHooks=false)" <<< "$ql_out" \
    && ! grep -Fq "registration lingers" <<< "$ql_out"; then
    ok "test passed: with no hook registration left, both capabilities off report not wired"
  else
    printf '%s\n' "$ql_out" >&2
    fail "test failed: capabilities off with no lingering registration not reported as not wired"
    status=1
  fi
else
  printf '%s\n' "$ql_out" >&2
  fail "test failed: doctor must stay exit 0 (hook capabilities off, nothing left)"
  status=1
fi

# HI) herdr integration (#225): enableHerdrIntegration is ON for committed
#     personal, so doctor reports the SessionStart registration in BOTH AI
#     homes plus the herdr-installed bodies' presence (contents-blind) and
#     their version currency per `herdr integration status`. The status
#     engine is a PATH-front fake herdr (fake-driven fixture, same pattern as
#     the codex shim below — the real herdr may or may not be on PATH, and a
#     fixture body would read as outdated/current at its whim), printing one
#     line per agent in herdr's `<agent>: <state> (<path>)` format. MODE
#     `ok` exits 0; `ok-nonl` exits 0 without a trailing newline (the
#     reader must still see the status line); `fail` prints the same lines
#     but exits 1 (doctor must discard them); `hang` forks a `sleep 60`
#     GRANDCHILD (pid recorded in sleep.pid) and waits on it, so the
#     deadline must reap the whole process tree, not just the wrapper;
#     `interrupt` does the same and then, from inside the running probe,
#     sends SIGTERM to the doctor whose pid the test left in doctor.pid —
#     the only way to deliver the interrupt while the probe is provably
#     running, with no timing window (Codex review, PR #226). Every mode
#     leaves stdin-leaked when its stdin is NOT /dev/null (test -ef), so
#     HI-b, whose doctor stdin carries a line, proves the probe reads no
#     terminal input. HI-d4 writes a fake of its own (a probe that starts
#     its next command when the one before ends). Since doctor no longer
#     runs op (#662), these cases are where the shared bounded_probe is
#     checked through a doctor section: stdin, the deadline, an interrupt
#     and the tree reap. Own fixture copy; doctor stays exit 0 throughout.
hi_root="$fixture_home/.dotfiles-herdr"
copy_repo_fixture "$hi_root"
hi_claude_body="$fixture_home/.claude/hooks/herdr-agent-state.sh"
hi_codex_body="$fixture_home/.codex/herdr-agent-state.sh"
# The herdr fake: write_fake_herdr_status (before part 1).
mkdir -p "$hi_fakebin"
hi_claude_ok="managed ~/.claude/settings.json registers SessionStart -> herdr-agent-state.sh session; body present"
hi_codex_ok="managed ~/.codex/hooks.json registers SessionStart -> herdr-agent-state.sh session; body present"
hi_codex_note="(Codex: inert until a one-time /hooks trust; the installer also sets [features] hooks = true in codex-owned ~/.codex/config.toml, which dotfiles does not manage)"
hi_unchecked="(version currency not checked: herdr integration status exited 1)"
hi_no_answer="(version currency not checked: herdr integration status gave no answer within 5s)"
hi_unknown="herdr integration status names no state that doctor knows for it"
# hi_restore_steps_ok OUT: the Codex re-install action lists, right after
# its install step, the diff and the apply of the managed ~/.codex/hooks.json
# (the installer rewrites it, #672), each once; the Claude action does not.
hi_restore_steps_ok() {
  local out="$1" after_codex after_claude
  after_codex="$(grep -Fx -A2 "        \$ herdr integration install codex" <<< "$out" || true)"
  after_claude="$(grep -Fx -A1 "        \$ herdr integration install claude" <<< "$out" || true)"
  [[ "$(grep -Fc 'chezmoi diff ~/.codex/hooks.json' <<< "$out" || true)" == 1 ]] \
    && [[ "$(grep -Fc 'chezmoi apply ~/.codex/hooks.json' <<< "$out" || true)" == 1 ]] \
    && [[ "$(sed -n 2p <<< "$after_codex")" == "        \$ chezmoi diff ~/.codex/hooks.json   # the installer rewrites the managed file" ]] \
    && [[ "$(sed -n 3p <<< "$after_codex")" == "        \$ chezmoi apply ~/.codex/hooks.json   # only when the diff is key order / final newline; a changed hook goes into the template instead (#672)" ]] \
    && [[ -n "$after_claude" ]] \
    && ! grep -Fq chezmoi <<< "$after_claude"
}
#     HI-a) no bodies installed -> both homes warn body-absent naming the
#           install command (fail-open no-op); the scope item shows. The
#           suite's PATH, whose host-stub herdr exits 1 (#306): the
#           body-absent branch does not depend on herdr's answer.
if hi_out="$(HOME="$fixture_home" "$hi_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "managed ~/.claude/settings.json registers the SessionStart hook but the body is absent or unreadable ($hi_claude_body; run: herdr integration install claude) — fail-open no-op until installed" <<< "$hi_out" \
    && grep -Fq "managed ~/.codex/hooks.json registers the SessionStart hook but the body is absent or unreadable ($hi_codex_body; run: herdr integration install codex) — fail-open no-op until installed $hi_codex_note" <<< "$hi_out" \
    && grep -Fq "scope: the hook reports the agent session id to the herdr server only from inside a herdr pane" <<< "$hi_out" \
    && hi_restore_steps_ok "$hi_out"; then
    ok "test passed: herdr integration registered in both homes with absent bodies warned (fail-open, install command named, Codex restore steps) and the scope item shown"
  else
    printf '%s\n' "$hi_out" >&2
    fail "test failed: herdr integration absent-body state not reported"
    status=1
  fi
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: doctor must stay exit 0 (herdr integration, bodies absent)"
  status=1
fi
#     HI-b) both bodies present WITHOUT an exec bit (the registration runs
#           them via bash, so a readable regular file is what counts) and
#           herdr reports current WITHOUT a trailing newline (fake mode
#           `ok-nonl`: the unterminated last status line must still be seen
#           and the answer adopted, no "unchecked") -> both ok lines (Codex
#           with its trust / config.toml honest-label). A newline-terminated
#           answer (mode `ok`) is adopted in HI-c, HI-e and HI-f. doctor's
#           stdin is a pipe with a line in it, and the fake records a stdin
#           that is not /dev/null: the probe must read no terminal input.
mkdir -p "$(dirname "$hi_claude_body")" "$(dirname "$hi_codex_body")"
printf '#!/bin/sh\nexit 0\n' > "$hi_claude_body"
printf '#!/bin/sh\nexit 0\n' > "$hi_codex_body"
chmod 0644 "$hi_claude_body" "$hi_codex_body"
write_fake_herdr_status "current (v9)" "current (v8)" ok-nonl
rm -f "$hi_fakebin/stdin-leaked"
if hi_out="$(printf 'typed input\n' | HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal 2>&1)"; then
  if [[ -e "$hi_fakebin/stdin-leaked" ]]; then
    printf '%s\n' "$hi_out" >&2
    fail "test failed: the herdr integration status probe did not run with stdin from /dev/null"
    status=1
  elif grep -Fq "$hi_claude_ok and current per herdr integration status" <<< "$hi_out" \
    && grep -Fq "$hi_codex_ok and current per herdr integration status $hi_codex_note" <<< "$hi_out" \
    && ! grep -Fq "re-run: herdr integration install" <<< "$hi_out"; then
    ok "test passed: herdr integration reported wired and current in both homes with non-executable bodies and a status answer without a trailing newline (Codex line carries the trust + config.toml caveats), and the probe reads /dev/null, not doctor's stdin"
  else
    printf '%s\n' "$hi_out" >&2
    fail "test failed: current herdr integration (non-executable bodies, answer without a trailing newline) not reported as wired in both homes"
    status=1
  fi
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: doctor must stay exit 0 (herdr integration, current)"
  status=1
fi
#     HI-b2) a directory at the Claude body path must NOT count as present (a
#            bare -x/-e probe would pass it) although herdr answers current
#            for it, and the Codex home must stay current (an absent body in
#            one home must not cost the other its answer). Its own fake, not
#            HI-b's left in place. Each check fails with its own message: the
#            fake answers without a trailing newline as in HI-b, so a reader
#            that drops such an answer fails the Codex check here, not the
#            presence check.
rm -f "$hi_claude_body"
mkdir -p "$hi_claude_body"
write_fake_herdr_status "current (v9)" "current (v8)" ok-nonl
if hi_out="$(HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal 2>&1)"; then
  if ! grep -Fq "managed ~/.claude/settings.json registers the SessionStart hook but the body is absent or unreadable ($hi_claude_body;" <<< "$hi_out"; then
    printf '%s\n' "$hi_out" >&2
    fail "test failed: a directory at the herdr body path passed the presence check"
    status=1
  elif ! grep -Fq "$hi_codex_ok and current per herdr integration status" <<< "$hi_out"; then
    printf '%s\n' "$hi_out" >&2
    fail "test failed: the Codex home did not stay current next to a directory at the Claude body path (its status answer, without a trailing newline as in HI-b, was not adopted)"
    status=1
  else
    ok "test passed: a directory at the herdr body path is reported absent (regular-file check), Codex home unaffected"
  fi
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: doctor must stay exit 0 (herdr integration, directory body)"
  status=1
fi
rmdir "$hi_claude_body"
printf '#!/bin/sh\nexit 0\n' > "$hi_claude_body"
chmod 0644 "$hi_claude_body"
#     HI-c) bodies present but herdr reports outdated / needs repair -> warn
#           per home naming the state and the re-install command.
write_fake_herdr_status "outdated (v1 < v9)" "needs repair (v8)" ok
if hi_out="$(HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "managed ~/.claude/settings.json registers the SessionStart hook and the body is present, but herdr integration status reports it 'outdated' — re-run: herdr integration install claude" <<< "$hi_out" \
    && grep -Fq "managed ~/.codex/hooks.json registers the SessionStart hook and the body is present, but herdr integration status reports it 'needs repair' — re-run: herdr integration install codex $hi_codex_note" <<< "$hi_out" \
    && ! grep -Fq "and current per herdr integration status" <<< "$hi_out" \
    && hi_restore_steps_ok "$hi_out"; then
    ok "test passed: outdated / needs-repair herdr bodies warned per home with the re-install command (and the Codex restore steps)"
  else
    printf '%s\n' "$hi_out" >&2
    fail "test failed: outdated herdr integration state not warned"
    status=1
  fi
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: doctor must stay exit 0 (herdr integration, outdated)"
  status=1
fi
#     HI-d) herdr prints "current" lines but exits non-zero -> the output
#           must be discarded: warns saying currency was not checked and
#           why (#767), never a "current". herdr absent from PATH is an item
#           (HC-2c: the host stub keeps herdr on PATH here, #306).
write_fake_herdr_status "current (v9)" "current (v8)" fail
if hi_out="$(HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "[warn] enableHerdrIntegration=true; $hi_claude_ok $hi_unchecked" <<< "$hi_out" \
    && grep -Fq "[warn] enableHerdrIntegration=true; $hi_codex_ok $hi_unchecked $hi_codex_note" <<< "$hi_out" \
    && ! grep -Fq "current per herdr integration status" <<< "$hi_out"; then
    ok "test passed: a failing herdr status (even with output) -> body presence reported with currency explicitly unchecked (no false current)"
  else
    printf '%s\n' "$hi_out" >&2
    fail "test failed: failing herdr status output was adopted or the unchecked state was not reported"
    status=1
  fi
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: doctor must stay exit 0 (herdr integration, status failing)"
  status=1
fi
#            One line that cannot be used leaves the other as it is.
write_fake_herdr_status "sleeping (v9)" "current (v8)" ok
doctor_expect "an unknown herdr state for one agent -> unchecked warn for it, the other stays current" \
  env HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal -- \
  "[warn] enableHerdrIntegration=true; $hi_claude_ok (version currency not checked: $hi_unknown)" \
  "~[ok] enableHerdrIntegration=true; $hi_codex_ok and current per herdr integration status" \
  ! "reports it" "sleeping"
#     HI-d2) herdr hangs -> doctor must kill it at the deadline, finish, and
#            report the same unchecked state (a stuck herdr must not stall
#            the whole diagnosis). The fake's grandchild sleeps 60s; the run
#            must return well before that AND the grandchild must be dead
#            afterwards (tree reap, not just the wrapper). HI-d4 does not
#            catch a kill_tree that skips grandchildren, so changing HI-d2 or
#            HI-d3 means keeping such a case for the shared bounded_probe.
write_fake_herdr_status "current (v9)" "current (v8)" hang
rm -f "$hi_fakebin/sleep.pid"
hi_started=$SECONDS
if hi_out="$(HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal 2>&1)"; then
  hi_elapsed=$((SECONDS - hi_started))
  hi_sleep_pid="$(cat "$hi_fakebin/sleep.pid" 2>/dev/null || true)"
  if (( hi_elapsed < 45 )) \
    && [[ -n "$hi_sleep_pid" ]] && gone_soon "$hi_sleep_pid" \
    && grep -Fq "[warn] enableHerdrIntegration=true; $hi_claude_ok $hi_no_answer" <<< "$hi_out" \
    && grep -Fq "[warn] enableHerdrIntegration=true; $hi_codex_ok $hi_no_answer $hi_codex_note" <<< "$hi_out" \
    && grep -Fq "== agent-tools (report-only) ==" <<< "$hi_out"; then
    ok "test passed: a hung herdr status is killed at the deadline (${hi_elapsed}s) with its grandchild reaped, doctor continues and reports currency unchecked"
  else
    printf '%s\n' "$hi_out" >&2
    fail "test failed: hung herdr status stalled doctor (${hi_elapsed}s), left its grandchild alive (pid ${hi_sleep_pid:-none}), or the unchecked state was not reported"
    status=1
    [[ -n "$hi_sleep_pid" ]] && kill "$hi_sleep_pid" 2>/dev/null || true
  fi
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: doctor must stay exit 0 (herdr integration, status hung)"
  status=1
fi
#     HI-d3) doctor interrupted (SIGTERM) while the probe is running -> its
#            trap must reap the probe tree. The TERM is sent BY THE PROBE
#            ITSELF (fake mode `interrupt`, reading doctor.pid), so it is
#            delivered while the probe is provably running — a test-side
#            timer could otherwise fire after doctor's own 5s deadline had
#            already reaped the probe and pass vacuously (Codex review, PR
#            #226 rounds 3-4). Proven three ways: doctor dies BY the signal
#            (exit 143 via the trap's re-raise), the grandchild is gone, and
#            the captured output shows the herdr section started but never
#            printed a result line (the deadline path would have).
#            doctor.pid is written by the launching shell itself (its $$
#            survives the exec into doctor), so the file exists before
#            doctor runs a single line — no parent-side write can race the
#            probe (Codex review, PR #226 round 5).
rm -f "$hi_fakebin/sleep.pid" "$hi_fakebin/doctor.pid"
write_fake_herdr_status "current (v9)" "current (v8)" interrupt
HOME="$fixture_home" PATH="$hi_fakebin:$PATH" \
  sh -c 'printf "%s\n" "$$" > "$1"; shift; exec "$@"' _ "$hi_fakebin/doctor.pid" "$hi_root/scripts/doctor.sh" personal \
  > "$hi_fakebin/interrupt.out" 2>&1 &
hi_doctor_pid=$!
if wait "$hi_doctor_pid"; then hi_doctor_rc=0; else hi_doctor_rc=$?; fi
hi_sleep_pid="$(cat "$hi_fakebin/sleep.pid" 2>/dev/null || true)"
if [[ "$hi_doctor_rc" == 143 && -n "$hi_sleep_pid" ]] && gone_soon "$hi_sleep_pid" \
  && grep -Fq "== herdr integration (report-only) ==" "$hi_fakebin/interrupt.out" \
  && ! grep -Fq "herdr-agent-state.sh session; body present" "$hi_fakebin/interrupt.out"; then
  ok "test passed: a doctor interrupted mid-probe dies by SIGTERM (143), reaps the herdr probe tree (grandchild gone) and never reached the section's result lines"
else
  cat "$hi_fakebin/interrupt.out" >&2
  fail "test failed: interrupted doctor did not die by the signal (rc=$hi_doctor_rc), left the probe's grandchild alive (pid ${hi_sleep_pid:-none}), or had already passed the probe"
  status=1
  [[ -n "$hi_sleep_pid" ]] && kill "$hi_sleep_pid" 2>/dev/null || true
fi
#     HI-d4) herdr gives no answer and is a probe that starts its next
#            command when the one before ends (#423; the op probe's case
#            until doctor stopped running op, #662): killed at the deadline,
#            reported as currency unchecked (never as current), doctor goes
#            on to the next section, and nothing is left behind. The fake
#            herdr waits (in its own process) until the listing of its
#            children has been taken, then starts its next command, a
#            `sleep 3000.<digits>` (C; pid in c.pid). A PATH-front pgrep shim
#            takes the real listing of the fake herdr's children, marks it
#            taken (held), then holds the answer until the fake herdr is
#            stopped or C has started. A cleanup that lists the children of
#            a running process and kills them before the process itself (the
#            kill_process_tree doctor had before) therefore leaves C behind
#            every time: C cannot start before the listing, and the listing
#            is returned only after it has started. The held answer is the
#            one of the moment pgrep was asked, as the real pgrep's would be.
#            The shim records how the hold ended; a timeout fails the case
#            (Codex review, PR #427: a fixed sleep let a slow run start C
#            before the listing, and the old cleanup passed).
hi_real_pgrep="$(command -v pgrep)"
hi_respawn_sleep="3000.${RANDOM}${RANDOM}"
cat > "$hi_fakebin/herdr" <<SH
#!/bin/sh
[ "\$1" = integration ] && [ "\$2" = status ] || exit 2
printf '%s\\n' "\$\$" > "$hi_fakebin/probe.pid"
while [ ! -e "$hi_fakebin/held" ]; do sleep 0.05; done
sleep $hi_respawn_sleep &
printf '%s\\n' "\$!" > "$hi_fakebin/c.pid"
wait
SH
cat > "$hi_fakebin/pgrep" <<SH
#!/bin/sh
if [ "\$#" -eq 2 ] && [ "\$1" = -P ] && [ -s "$hi_fakebin/probe.pid" ] && [ "\$2" = "\$(cat "$hi_fakebin/probe.pid")" ]; then
  listing="\$("$hi_real_pgrep" -P "\$2")"
  rc=\$?
  : > "$hi_fakebin/held"
  sync=timeout
  i=0
  while [ "\$i" -lt 150 ]; do
    case "\$(ps -o stat= -p "\$2" 2>/dev/null)" in *T*) sync=stopped; break ;; esac
    [ -s "$hi_fakebin/c.pid" ] && { sync=started; break; }
    sleep 0.1
    i=\$((i + 1))
  done
  printf '%s\\n' "\$sync" >> "$hi_fakebin/sync"
  [ -z "\$listing" ] || printf '%s\\n' "\$listing"
  exit "\$rc"
fi
exec "$hi_real_pgrep" "\$@"
SH
chmod +x "$hi_fakebin/herdr" "$hi_fakebin/pgrep"
rm -f "$hi_fakebin/probe.pid" "$hi_fakebin/c.pid" "$hi_fakebin/held" "$hi_fakebin/sync"
hi_started=$SECONDS
hi_rc=0
hi_out="$(HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal 2>&1)" || hi_rc=$?
hi_elapsed=$((SECONDS - hi_started))
sleep 0.5
hi_left="$("$hi_real_pgrep" -f "^sleep $hi_respawn_sleep\$" || true)"
hi_sync="$(cat "$hi_fakebin/sync" 2>/dev/null || true)"
# Each condition that fails is named in the message, so a failure points at
# its own cause (an extra verdict, or doctor stopping after the deadline,
# is not read as a hold that did not end as stopped).
hi_why=""
[[ "$hi_rc" -eq 0 ]] || hi_why+="; doctor exited $hi_rc"
[[ -s "$hi_fakebin/probe.pid" ]] || hi_why+="; the fake herdr never ran"
[[ "$hi_sync" == stopped ]] || hi_why+="; the hold ended as '${hi_sync:-never asked}' instead of stopped"
[[ -z "$hi_left" ]] || hi_why+="; the respawning probe left a process behind ($hi_left)"
(( hi_elapsed < 45 )) || hi_why+="; doctor took ${hi_elapsed}s (45s or more)"
grep -Fq "[warn] enableHerdrIntegration=true; $hi_claude_ok $hi_no_answer" <<< "$hi_out" || hi_why+="; the Claude home's unchecked verdict is missing"
grep -Fq "[warn] enableHerdrIntegration=true; $hi_codex_ok $hi_no_answer $hi_codex_note" <<< "$hi_out" || hi_why+="; the Codex home's unchecked verdict is missing"
grep -Fq "current per herdr integration status" <<< "$hi_out" && hi_why+="; also reported as current"
grep -Fq "== agent-tools (report-only) ==" <<< "$hi_out" || hi_why+="; doctor did not go on to the agent-tools section"
grep -Fq "kill_tree:" <<< "$hi_out" && hi_why+="; kill_tree warned"
if [[ -z "$hi_why" ]]; then
  ok "test passed: a herdr integration status with no answer is killed at the deadline (${hi_elapsed}s), reported as currency unchecked, doctor continues, and a probe that starts its next command when one ends leaves nothing behind"
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: a herdr integration status with no answer (rc=$hi_rc, ${hi_elapsed}s): ${hi_why#; }"
  status=1
  [[ -z "$hi_left" ]] || kill $hi_left 2>/dev/null || true
  # A cleanup that never reached the fake herdr leaves it looping on the
  # held mark, which the removal below takes away for good: stop its tree
  # too, only while that pid is still the fake herdr (kill_tree stops and
  # kills a whole tree, so a reused pid must not be taken for it).
  hi_probe_pid="$(cat "$hi_fakebin/probe.pid" 2>/dev/null || true)"
  if [[ -n "$hi_probe_pid" ]] && ps -o command= -p "$hi_probe_pid" 2>/dev/null | grep -Fq "$hi_fakebin/herdr"; then
    kill_tree "$hi_probe_pid"
  fi
fi
rm -f "$hi_fakebin/pgrep" "$hi_fakebin/probe.pid" "$hi_fakebin/c.pid" "$hi_fakebin/held" "$hi_fakebin/sync"
#     HI-e) capability off with the settings modules ACTIVE (personal as
#           committed) -> the not-wired item labelled as declared state,
#           none of the wired / dangling lines, and herdr's own per-agent
#           view telling that the managed file drops an installer-added
#           registration (it is not herdr-owned there).
set_capability_all "$hi_root" enableHerdrIntegration false
write_fake_herdr_status "current (v9)" "not installed" ok
if hi_out="$(HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "[info] - herdr integration not wired by dotfiles (enableHerdrIntegration=false; declared state — live registrations are not probed here)" <<< "$hi_out" \
    && grep -Fq "herdr's own view: claude integration current — managed ~/.claude/settings.json carries no registration while the capability is false; one added by herdr integration install is drift that the next apply removes" <<< "$hi_out" \
    && grep -Fq "herdr's own view: codex integration not installed — managed ~/.codex/hooks.json carries no registration while the capability is false" <<< "$hi_out" \
    && ! grep -Fq "left to herdr integration install" <<< "$hi_out" \
    && ! grep -Fq "enableHerdrIntegration=true" <<< "$hi_out"; then
    ok "test passed: enableHerdrIntegration=false with active settings modules reports not wired (declared) plus herdr's view with managed-file ownership, nothing else"
  else
    printf '%s\n' "$hi_out" >&2
    fail "test failed: enableHerdrIntegration=false (modules active) state not reported cleanly"
    status=1
  fi
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: doctor must stay exit 0 (herdr integration, capability off)"
  status=1
fi
#     HI-f) capability on but the claude-settings module removed -> dangling
#           warn for the Claude home while the Codex home reports normally.
set_capability_all "$hi_root" enableHerdrIntegration true
remove_module_all "$hi_root" claude-settings
write_fake_herdr_status "current (v9)" "current (v8)" ok
if hi_out="$(HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "enableHerdrIntegration=true but the claude-settings module is inactive for this profile; no managed ~/.claude/settings.json carries the hook registration (dangling capability)" <<< "$hi_out" \
    && grep -Fq "$hi_codex_ok and current per herdr integration status" <<< "$hi_out"; then
    ok "test passed: enableHerdrIntegration=true with claude-settings inactive is reported as dangling (Codex side unaffected)"
  else
    printf '%s\n' "$hi_out" >&2
    fail "test failed: dangling enableHerdrIntegration not reported"
    status=1
  fi
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: doctor must stay exit 0 (herdr integration dangling)"
  status=1
fi
#     HI-e2) capability off with BOTH settings modules inactive (a work
#            machine) -> herdr's own view says the unmanaged files are left
#            to herdr integration install for registration and body.
set_capability_all "$hi_root" enableHerdrIntegration false
remove_module_all "$hi_root" codex-settings
write_fake_herdr_status "current (v9)" "current (v8)" ok
if hi_out="$(HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "herdr's own view: claude integration current — ~/.claude/settings.json is unmanaged for this profile, so registration and body are both left to herdr integration install" <<< "$hi_out" \
    && grep -Fq "herdr's own view: codex integration current — ~/.codex/hooks.json is unmanaged for this profile, so registration and body are both left to herdr integration install" <<< "$hi_out" \
    && ! grep -Fq "drift that the next apply removes" <<< "$hi_out"; then
    ok "test passed: enableHerdrIntegration=false with inactive settings modules leaves both files to herdr's installer in the report"
  else
    printf '%s\n' "$hi_out" >&2
    fail "test failed: enableHerdrIntegration=false (modules inactive) ownership not reported"
    status=1
  fi
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: doctor must stay exit 0 (herdr integration, capability off, modules inactive)"
  status=1
fi
#           A herdr that is on PATH and gives no usable answer is a warn per
#           home, whoever owns the files (#767).
write_fake_herdr_status "current (v9)" "current (v8)" fail
doctor_expect "a failing herdr status with inactive settings modules -> unchecked warns, not silence" \
  env HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal -- \
  "[warn] herdr's own view: claude integration not checked: herdr integration status exited 1" \
  "[warn] herdr's own view: codex integration not checked: herdr integration status exited 1" \
  "[warn] herdr's own view: opencode integration not checked: herdr integration status exited 1" \
  ! "integration current"
#           A word that doctor does not know for one agent is unchecked too,
#           and no reason to install again; the other agent's line stands.
write_fake_herdr_status "sleeping (v9)" "current (v8)" ok
doctor_expect "an unknown herdr state with inactive settings modules -> unchecked for that agent only" \
  env HOME="$fixture_home" PATH="$hi_fakebin:$PATH" "$hi_root/scripts/doctor.sh" personal -- \
  "[warn] herdr's own view: claude integration not checked: $hi_unknown" \
  "~[info] - herdr's own view: codex integration current" \
  ! "herdr integration for claude is" "herdr integration install claude" "sleeping"
#     HI-e2b) the same run, for the isolated reader committed true: with
#             codex-settings inactive the Codex side is dangling too (the
#             Claude side is checked in QL-e2).
if grep -Fxq "[warn] enableGitHubIsolatedReader=true but the codex-settings module is inactive for this profile; no managed ~/.codex/hooks.json carries the hook registration (dangling capability on the Codex side)" <<< "$hi_out"; then
  ok "test passed: enableGitHubIsolatedReader=true with codex-settings inactive is reported as dangling on the Codex side"
else
  printf '%s\n' "$hi_out" >&2
  fail "test failed: dangling enableGitHubIsolatedReader (Codex side) not reported"
  status=1
fi
rm -rf "$hi_fakebin" "$hi_claude_body" "$hi_codex_body"

# OP) 1Password (#662): doctor only looks for op on PATH and never runs it
#     (an op command reaches for the 1Password app's data, which raised the
#     macOS privacy prompt each time an agent ran doctor). The PATH-front
#     fake op records every call, whatever its arguments, so an absent
#     record pins "never run" in each case; the check after the last part
#     does the same for every other run of the suite, through the host stub
#     op. Committed personal has allowSecretsAccess=true, work false; doctor
#     stays exit 0 throughout. Until #662 these cases checked the op whoami
#     probe (#231); their checks of the shared bounded_probe moved to HI-b
#     (stdin) and HI-d4 (a probe that starts its next command when one ends).
pw_fakebin="$fixture_home/pwfake"
pw_calls="$fixture_home/pw-calls"
pw_tools="$fixture_home/pw-tools"
pw_sysbin="$fixture_home/pw-sysbin"
mkdir -p "$pw_fakebin" "$pw_tools" "$pw_sysbin"
write_call_recorders "$pw_fakebin" "$pw_calls" 0 op
pw_found="[ok] op found (sign-in not checked: doctor does not run op; run op whoami yourself to check)"
pw_missing="[warn] op not found"
pw_disabled="[ok] secret access disabled for profile"
# pw_expect LABEL PATH PROFILE CHECK... — doctor_expect for PROFILE under PATH
# and the fixture HOME, and a failure when the fake op was called.
pw_expect() {
  local label="$1" path="$2" profile="$3"
  shift 3
  rm -f "$pw_calls"
  doctor_expect "$label" env HOME="$fixture_home" PATH="$path" "$SCRIPT_DIR/doctor.sh" "$profile" -- "$@"
  if [[ -e "$pw_calls" ]]; then
    cat "$pw_calls" >&2
    fail "test failed: doctor ran op ($label)"
    status=1
  fi
}
#     OP-a) personal with op on PATH -> found, sign-in named as not checked,
#           and none of the verdicts of the probe doctor had before.
pw_expect "1Password: op on PATH is reported found and never run (allowSecretsAccess=true)" "$pw_fakebin:$PATH" personal \
  "$pw_found" ! "$pw_missing" "op signed in" "not signed in" "sign-in state not checked" "$pw_disabled"
#     OP-b) personal without op on PATH -> the not-found warn. The PATH: yq,
#           the host stubs but op, and a copy of the system dirs without op
#           (the NT pattern), so a real op on the developer's machine or the
#           CI runner cannot answer.
ln -sf "$(command -v yq)" "$pw_tools/yq"
for host_tool in herdr claude codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$pw_tools/$host_tool"
done
ln -s /bin/* "$pw_sysbin/"
ln -sf /usr/bin/* "$pw_sysbin/"
rm -f "$pw_sysbin/op"
pw_expect "1Password: no op on PATH is the not-found warn (allowSecretsAccess=true)" "$pw_tools:$pw_sysbin" personal \
  "$pw_missing" ! "op found" "$pw_disabled"
#     OP-c) work (allowSecretsAccess=false) with op on PATH -> disabled, as
#           before, and op never run.
pw_expect "1Password: secret access disabled for work, op on PATH never run" "$pw_fakebin:$PATH" work \
  "$pw_disabled" ! "op found" "$pw_missing"
rm -rf "${pw_fakebin:?}" "${pw_tools:?}" "${pw_sysbin:?}" "$pw_calls"

fi # end of part 4

# ---- part 5 of 6 (TEST_DOCTOR_PART=5): from the kill_tree cases (KT) to
# the agent launch guard and Claude launch baseline cases (AL, CB) ----
if doctor_part 5; then

# KT) kill_tree itself (lib-policy.sh, #440). HI-d4 and the suite interrupt
#     check catch a kill_tree that lists a process's children before it
#     stops the process, but not its wait for the stop: SIGSTOP is delivered
#     asynchronously, so kill_tree lists the children only once ps shows the
#     process stopped (or a zombie, or gone). Their pgrep shims hold the
#     listing until the process is stopped, so they pass without that wait
#     and without its warns. Here kill_tree runs in a bash of its own with a
#     PATH-front ps shim that answers for one process, the target (a `sh`
#     with two `sleep 3000.<digits>` children; any other question goes to the
#     real ps), and a pgrep shim. Both note each question about the target
#     in a log, in order.
#     KT-a) the stop shows late: ps answers "S" (not stopped) kt_late times,
#           then the real state. The children are listed only after ps
#           showed the target stopped, with no warn.
#     KT-b) ps fails every time while the target is there: a failed read,
#           not an exit. kill_tree asks again (at least kt_late times),
#           warns that it could not read the state, and still kills the
#           whole tree.
#     KT-c) ps answers "S" every time: kill_tree asks at least kt_late
#           times, warns that the target did not stop, and the whole tree
#           is still killed.
#     KT-d) a child's death shows late: once the target's first child is a
#           zombie or gone, ps answers "S" for it kt_child_late times, then
#           the real state. The target must still be there, stopped, each
#           time, the last included: a parent killed while its child still
#           exits hands the child to launchd, and in launchd's session that
#           sends SIGHUP to the whole group (#742; the CI runner's suites
#           ended by it). A state before the death is passed on as it is.
#     Each run must return 0 (callers are under set -e). KT-b and KT-c wait
#     out kill_tree's bound (5 s). kt_late (20 questions, about 0.4 s) is
#     well under that bound, so it does not pin it, but a wait cut to a few
#     tries fails all three cases. kt_child_late (5) is well under the 2 to
#     3 s that end the wait for a child.
kt_dir="$fixture_home/kill-tree"
kt_late=20
kt_child_late=5
mkdir -p "$kt_dir/shim"
kt_real_ps="$(command -v ps)"
kt_real_pgrep="$(command -v pgrep)"
cat > "$kt_dir/shim/ps" <<'SH'
#!/bin/sh
# ps shim of KT (test-doctor.sh): see there.
if [ "$#" -eq 4 ] && [ "$1" = -o ] && [ "$2" = stat= ] && [ "$3" = -p ] && [ "$4" = "$KT_TARGET" ]; then
  case "$KT_MODE" in
    late)
      if [ "$(grep -c '^ps ' "$KT_LOG")" -lt "$KT_LATE" ]; then
        printf 'ps S\n' >> "$KT_LOG"
        printf 'S\n'
        exit 0
      fi
      st="$("$KT_PS" "$@")"
      rc=$?
      printf 'ps %s\n' "$(printf '%s' "$st" | tr -d ' ')" >> "$KT_LOG"
      [ -z "$st" ] || printf '%s\n' "$st"
      exit "$rc"
      ;;
    fail)
      printf 'ps fail\n' >> "$KT_LOG"
      exit 1
      ;;
    running)
      printf 'ps S\n' >> "$KT_LOG"
      printf 'S\n'
      exit 0
      ;;
  esac
fi
if [ "$KT_MODE" = child ] && [ "$#" -eq 4 ] && [ "$1" = -o ] && [ "$2" = stat= ] && [ "$3" = -p ] \
  && read -r first rest < "$KT_KIDS" && [ "$4" = "$first" ]; then
  st="$("$KT_PS" "$@")"
  rc=$?
  case "$st" in
    "" | Z*)
      target="$("$KT_PS" -o stat= -p "$KT_TARGET" | tr -d ' ')"
      if [ "$(grep -c '^child S' "$KT_LOG")" -lt "$KT_CHILD_LATE" ]; then
        printf 'child S, target %s\n' "$target" >> "$KT_LOG"
        printf 'S\n'
        exit 0
      fi
      printf 'child dead, target %s\n' "$target" >> "$KT_LOG"
      ;;
  esac
  [ -z "$st" ] || printf '%s\n' "$st"
  exit "$rc"
fi
exec "$KT_PS" "$@"
SH
cat > "$kt_dir/shim/pgrep" <<'SH'
#!/bin/sh
# pgrep shim of KT (test-doctor.sh): see there.
if [ "$#" -eq 2 ] && [ "$1" = -P ] && [ "$2" = "$KT_TARGET" ]; then
  printf 'pgrep\n' >> "$KT_LOG"
fi
exec "$KT_PGREP" "$@"
SH
chmod +x "$kt_dir/shim/ps" "$kt_dir/shim/pgrep"
# kt_case MODE — start a target, run kill_tree on it with the ps shim in
# MODE, and set kt_target, kt_alive (how many of the target and its two
# children were alive before), kt_rc and kt_out (kill_tree's status and
# output), kt_seq (the log up to the first listing of the target's
# children, one line per space) and kt_left (what is still alive after:
# the target unless a zombie, and any of its sleeps). Whatever is left is
# killed here, so a failed case leaves nothing for the next one.
kt_case() {
  local mode="$1" t pid kids state strays digits="$RANDOM$RANDOM$RANDOM"
  : > "$kt_dir/log"
  rm -f "$kt_dir/kids"
  sh -c 'sleep "$2" & a=$!; sleep "$2" & printf "%s %s\n" "$a" "$!" > "$1.tmp"; mv "$1.tmp" "$1"; wait' \
    kill-tree "$kt_dir/kids" "3000.$digits" &
  kt_target=$!
  for ((t = 0; t < 100; t++)); do
    [[ -s "$kt_dir/kids" ]] && break
    sleep 0.05
  done
  kids="$(cat "$kt_dir/kids" 2>/dev/null || true)"
  kt_alive=0
  for pid in $kt_target $kids; do
    if kill -0 "$pid" 2>/dev/null; then kt_alive=$((kt_alive + 1)); fi
  done
  kt_rc=0
  kt_left=""
  # The target is this shell's child: KILLed, it stays a zombie until the
  # wait below (its sleeps go to init, which reaps them). bash reports a job
  # that a signal ended ("Killed: 9") on stderr when it reaps it, which may
  # be while kill_tree still runs; that is the expected end, so it is not
  # shown.
  {
    kt_out="$(KT_MODE="$mode" KT_LATE="$kt_late" KT_CHILD_LATE="$kt_child_late" KT_TARGET="$kt_target" KT_KIDS="$kt_dir/kids" KT_LOG="$kt_dir/log" KT_PS="$kt_real_ps" KT_PGREP="$kt_real_pgrep" \
      PATH="$kt_dir/shim:$PATH" "$BASH" -c 'set -euo pipefail; source "$1"; kill_tree "$2"' \
      kill-tree "$SCRIPT_DIR/lib-policy.sh" "$kt_target" 2>&1 < /dev/null)" || kt_rc=$?
    for ((t = 0; t < 50; t++)); do
      state="$(LC_ALL=C "$kt_real_ps" -o stat= -p "$kt_target" || true)"
      state="${state//[[:space:]]/}"
      [[ -z "$state" || "$state" == Z* ]] && break
      sleep 0.1
    done
    if [[ -n "$state" && "$state" != Z* ]]; then
      kt_left=" $kt_target($state)"
      kill -KILL "$kt_target" || true
    fi
    wait "$kt_target" || true
  } 2>/dev/null
  kt_seq="$(sed '/^pgrep$/q' "$kt_dir/log" | tr '\n' ' ')"
  for ((t = 0; t < 50; t++)); do
    strays="$("$kt_real_pgrep" -f "^sleep 3000[.]$digits\$" 2>/dev/null | tr '\n' ' ' || true)"
    [[ -z "${strays// /}" ]] && break
    sleep 0.1
  done
  if [[ -n "${strays// /}" ]]; then
    kt_left+=" sleeps: $strays"
    pkill -KILL -f "^sleep 3000[.]$digits\$" 2>/dev/null || true
  fi
}
# kt_failed LABEL — show what kt_case saw (the log with repeats counted),
# then fail.
kt_failed() {
  printf 'alive before: %s of 3, rc=%s, log to the first listing: %s left:%s\n%s\n' \
    "$kt_alive" "$kt_rc" "$(sed '/^pgrep$/q' "$kt_dir/log" | uniq -c | sed 's/^ *\([0-9]*\) \(.*\)/\2 x\1;/' | tr '\n' ' ')" \
    "${kt_left:- none}" "$kt_out" >&2
  fail "test failed: kill_tree ($1)"
  status=1
}
#     KT-a) the stop shows late.
kt_case late
kt_re="^(ps S ){$kt_late,}ps T[^ ]* pgrep \$"
if [[ "$kt_alive" -eq 3 && "$kt_rc" -eq 0 && "$kt_seq" =~ $kt_re && -z "$kt_left" ]] \
  && ! grep -Fq "kill_tree:" <<< "$kt_out"; then
  ok "test passed: kill_tree lists a process's children only after ps shows it stopped, and kills the whole tree"
else
  kt_failed "the children were listed before ps showed the process stopped, or a warn or a process was left"
fi
#     KT-b) ps fails while the target is there.
kt_case fail
kt_re="^(ps fail ){$kt_late,}pgrep \$"
if [[ "$kt_alive" -eq 3 && "$kt_rc" -eq 0 && "$kt_seq" =~ $kt_re && -z "$kt_left" ]] \
  && grep -Fxq "[warn] kill_tree: could not read the state of process $kt_target; a child it starts now may be missed" <<< "$kt_out"; then
  ok "test passed: kill_tree does not take a failed ps for a process that is gone: it waits, warns, and still kills the whole tree"
else
  kt_failed "a ps that failed while the process was there was taken as gone, kill_tree asked fewer than $kt_late times, the warn was missing, or a process was left"
fi
#     KT-c) the target never shows as stopped.
kt_case running
kt_re="^(ps S ){$kt_late,}pgrep \$"
if [[ "$kt_alive" -eq 3 && "$kt_rc" -eq 0 && "$kt_seq" =~ $kt_re && -z "$kt_left" ]] \
  && grep -Fxq "[warn] kill_tree: process $kt_target did not stop (state S); a child it starts now may be missed" <<< "$kt_out"; then
  ok "test passed: kill_tree warns when a process does not show as stopped, and still kills the whole tree"
else
  kt_failed "kill_tree asked fewer than $kt_late times, the did-not-stop warn was missing, or a process was left"
fi
#     KT-d) the first child's death shows late. BSD ps shows a stopped
#     process as T, procps as T too, with flags after it.
kt_case child
kt_waits="$(grep -c '^child S, target T' "$kt_dir/log" || true)"
kt_dead="$(grep -c '^child dead, target T' "$kt_dir/log" || true)"
if [[ "$kt_alive" -eq 3 && "$kt_rc" -eq 0 && "$kt_waits" -eq "$kt_child_late" && "$kt_dead" -eq 1 && -z "$kt_left" ]] \
  && ! grep '^child ' "$kt_dir/log" | grep -vq ', target T' \
  && ! grep -Fq "kill_tree:" <<< "$kt_out"; then
  ok "test passed: kill_tree kills a parent only after ps shows its child dead, so the child is not handed over while it exits"
else
  sort "$kt_dir/log" | uniq -c >&2
  kt_failed "the parent was killed before ps showed its child dead ($kt_waits of $kt_child_late late answers and $kt_dead of 1 real one while it was stopped), or a warn or a process was left"
fi
rm -rf "$kt_dir"

# ID) Git identity contexts (#202): an existing identity file is checked for
#     completeness, presence-only; a missing one is reported when its project
#     root exists. doctor reports every context (personal / work / client /
#     sandbox / agent) on every run and each expected line names that
#     context's own file and root, so one run carries one state per context:
#     two runs with the identity reset present here and two without it in
#     ID-r, not one run per state. Several populated contexts in one run also
#     catch per-context state leaking from one loop iteration into the next.
#     The fixture name and email are canaries that must never appear in the
#     output (doctor reports key names only). doctor stays exit 0 throughout.
id_canary_email="canary-identity-9f2b@example.invalid"
id_canary_name="Canary Identity Name"
mkdir -p "$fixture_home/.config/git"
# The project roots this block finds (~/src/agent when part 1 ran, from the
# agent-tools cases; none when part 5 runs alone) are kept by the cleanup
# below, the ones it makes are removed.
id_roots_before=" "
for id_ctx in personal work client sandbox agent; do
  [[ ! -d "$fixture_home/src/$id_ctx" ]] || id_roots_before+="$id_ctx "
done
# id_plant CONTEXT STATE — put CONTEXT's identity file in STATE. Its project
# root exists in every state, so "missing" reads as root-without-file.
id_plant() {
  local f="$fixture_home/.config/git/$1.gitconfig"
  mkdir -p "$fixture_home/src/$1"
  case "$2" in
    missing) rm -f "$f" ;;
    empty) : > "$f" ;;
    name-only) printf '[user]\n\tname = %s\n' "$id_canary_name" > "$f" ;;
    email-only) printf '[user]\n\temail = %s\n' "$id_canary_email" > "$f" ;;
    complete) printf '[user]\n\tname = %s\n\temail = %s\n' "$id_canary_name" "$id_canary_email" > "$f" ;;
    unparsable) printf '[user\n\tname = %s\n' "$id_canary_name" > "$f" ;;
    # Explicit EMPTY values (keys present, no value) — distinct from unset
    # keys once the identity reset is missing (#241 review F5). A last value
    # of newlines alone is empty to git too, whatever the key was before (#787).
    empty-values) printf '[user]\n\tname = %s\n\tname = "\\n"\n\temail =\n' "$id_canary_name" > "$f" ;;
    email-empty) printf '[user]\n\tname = %s\n\temail =\n' "$id_canary_name" > "$f" ;;
    name-empty-email-unset) printf '[user]\n\tname =\n' > "$f" ;;
    # Keys with no `=` at all: git's boolean shorthand. `git config --get`
    # (untyped) prints an empty string with exit 0 for them, exactly like an
    # explicit empty value — but git's identity reader rejects them ("missing
    # value for 'user.email'", fatal; measured on git 2.50.1), so doctor must
    # diagnose them as their own state (#241 review F8 / F9).
    bare-keys) printf '[user]\n\tname\n\temail\n' > "$f" ;;
    email-bare) printf '[user]\n\tname = %s\n\temail\n' "$id_canary_name" > "$f" ;;
    # A large file with the bare key LAST: a `git config --list | grep -q`
    # pipe would stop reading at the first match and could lose the rest to
    # SIGPIPE under pipefail; doctor must read the whole listing.
    bare-large)
      {
        printf '[user]\n\tname = %s\n' "$id_canary_name"
        awk 'BEGIN { for (i = 1; i <= 20000; i++) printf "[alias]\n\tpadding%d = value%d\n", i, i }'
        printf '[user]\n\temail\n'
      } > "$f"
      ;;
  esac
}
# id_run LABEL — one doctor run into id_out. id_ok=0 (and one failure for the
# run) when doctor did not exit 0 or an identity value is in the output.
id_run() {
  local rc=0
  id_ok=1
  id_out="$(HOME="$fixture_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    doctor_exit_fail "identity files, $1" "$rc" "$id_out"
    id_ok=0
  elif grep -Fq "$id_canary_email" <<< "$id_out" || grep -Fq "$id_canary_name" <<< "$id_out"; then
    printf '%s\n' "$id_out" >&2
    fail "test failed: identity files, $1: an identity value is in the output"
    status=1
    id_ok=0
  fi
}
# id_expect CONTEXT STATE LINE LABEL — LINE is an exact line of the last run,
# with @F@ / @R@ standing for CONTEXT's identity file / project root. The
# assignment is unquoted with a quoted replacement: bash 3.2 keeps the quotes
# of a quoted replacement inside "...", and bash 5.2+ (patsub_replacement)
# turns an unquoted & of the replacement (a TMPDIR with &) into the match.
id_expect() {
  local f="$fixture_home/.config/git/$1.gitconfig" r="$fixture_home/src/$1" line="$3"
  [[ "$id_ok" -eq 1 ]] || return 0
  line=${line//@F@/"$f"}
  line=${line//@R@/"$r"}
  if grep -Fxq -- "$line" <<< "$id_out"; then
    ok "test passed: identity file $2 ($1) -> $4"
  else
    printf '%s\n' "$id_out" >&2
    fail "test failed: identity file $2 ($1): expected the exact line '$line'"
    status=1
  fi
}
# The next-actions steps are printf %q-escaped by doctor, so the expected
# lines are built the same way (a TMPDIR with a space would otherwise fail a
# correct output).
# reset_step_in OUTPUT HOME_DIR [-P] — OUTPUT has the step that applies the
# reset of HOME_DIR, with -P where its directory is missing too.
reset_step_in() {
  grep -Fxq -- "        \$ chezmoi apply${3:+ $3} $(shell_quote_safe "$2/.config/git-profile/identity-reset.gitconfig")" <<< "$1"
}
id_partial_tail="— commits under @R@ get an empty ident (a missing name is refused; a missing email is accepted as <> and shows as no-identity in the prompt)"
id_bare_tail="— git rejects the whole identity (fatal: missing value), so commits under @R@ fail until it is fixed"
# The managed identity reset (#202) is present for the first two runs: it is
# what makes "identity file missing" mean "commits refused".
id_reset="$fixture_home/.config/git-profile/identity-reset.gitconfig"
mkdir -p "${id_reset%/*}"
cp "$DOTFILES_ROOT/private_dot_config/git-profile/identity-reset.gitconfig" "$id_reset"
id_plant work missing; id_plant client empty; id_plant sandbox name-only; id_plant agent email-only
id_run "reset present, run 1"
id_expect work missing "[ok] identity reset file present: $id_reset (non-personal contexts fail closed without a context file)" "reset present -> ok"
id_expect work missing "[warn] project root exists but identity file missing: @F@" "missing-file action (unchanged)"
id_expect client empty "[warn] identity file is partial: @F@ has no user.name user.email $id_partial_tail" "partial action naming both keys"
id_expect sandbox name-only "[warn] identity file is partial: @F@ has no user.email $id_partial_tail" "partial action naming user.email"
id_expect agent email-only "[warn] identity file is partial: @F@ has no user.name $id_partial_tail" "partial action naming user.name"
# Without git the file is there but cannot be read as git reads it: an item,
# not an ok (#767). The PATH: the host stubs, yq, and links to the system
# commands except git.
id_plant work complete
id_nogit="$fixture_home/id-nogit"
mkdir -p "$id_nogit"
ln -s /bin/* "$id_nogit/"
ln -sf /usr/bin/* "$id_nogit/"
rm -f "$id_nogit/git"
ln -sf "$(command -v yq)" "$id_nogit/yq"
for host_tool in op herdr codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$id_nogit/$host_tool"
done
doctor_expect "identity file without git on PATH -> item, not ok" \
  env HOME="$fixture_home" PATH="$id_nogit" "$SCRIPT_DIR/doctor.sh" personal -- \
  "[info] - identity file exists: $fixture_home/.config/git/work.gitconfig (completeness not checked: git is not on PATH)" \
  ! "[ok] identity file exists: $fixture_home/.config/git/work.gitconfig"
rm -rf "$id_nogit"
# The bare-key check comes before the reset logic, so bare-large reads the
# same with the reset present.
id_plant work complete; id_plant client unparsable; id_plant sandbox bare-large
id_run "reset present, run 2"
id_expect work complete "[ok] identity file exists: @F@" "ok"
id_expect client unparsable "[warn] identity file exists but git cannot parse it: @F@ (syntax error?) — commits under @R@ fail until it is fixed" "unparsable warn"
id_expect sandbox bare-large "[warn] identity file has a key without a value: @F@ (user.email) $id_bare_tail" "bare key at the end of a 40k-line file is still found (whole listing read)"

# ID-r) The identity reset itself is checked, presence-only (#241): a partial
#     apply (Quickstart with ~/.gitconfig alone) leaves it missing and Git
#     silently skips the include, so the personal fallback leaks into
#     non-personal repos. Present -> ok line (run 1 above); absent -> action
#     naming the apply, and the actions of a NON-personal context must then
#     say the fallback is in use rather than "refused". personal is the
#     fallback itself, so its wording does not change.
rm -f "$id_reset"
id_plant work missing; id_plant client empty; id_plant sandbox name-only; id_plant agent email-only
id_run "reset absent, run 1"
id_expect work missing "[warn] identity reset file missing: $id_reset — the fail-closed boundary of #202 is NOT in place: in a non-personal repo without its context file, a remote matching the personal patterns (hasconfig in ~/.gitconfig) inherits the personal identity instead of refusing to commit (other repos are still refused by useConfigOnly)" "reset absent -> action naming the apply"
if [[ "$id_ok" -eq 1 ]]; then
  if reset_step_in "$id_out" "$fixture_home"; then
    ok "test passed: reset absent -> next-actions steps: doctor exit 0, the apply step is %q-escaped"
  else
    printf '%s\n' "$id_out" >&2
    fail "test failed: reset absent -> next-actions steps: expected the apply step"
    status=1
  fi
fi
id_expect work missing "[warn] project root exists but identity file missing: @F@ (and the identity reset is missing too: a repo under @R@ whose remote matches the personal patterns inherits the personal identity instead of being refused; other repos are still refused)" "reset absent -> missing-identity action says conditional inheritance"
# Partial files: without the reset an UNSET key keeps the personal identity
# (mixed identity) in a personal-remote repo, but an explicitly EMPTY value
# still overrides it — so the wording depends on which keys are unset.
id_mixed_tail="inherits the personal identity in a repo under @R@ whose remote matches the personal patterns — a mixed identity that is not refused; an explicitly empty key stays empty)"
id_expect client empty "[warn] identity file is partial: @F@ has no user.name user.email (and the identity reset is missing: the unset user.name user.email $id_mixed_tail" "reset absent -> empty file: both keys unset -> mixed identity"
id_expect sandbox name-only "[warn] identity file is partial: @F@ has no user.email (and the identity reset is missing: the unset user.email $id_mixed_tail" "reset absent -> name-only: email unset -> mixed identity"
id_expect agent email-only "[warn] identity file is partial: @F@ has no user.name (and the identity reset is missing: the unset user.name $id_mixed_tail" "reset absent -> email-only: name unset -> mixed identity"
# Value-less keys are their own state: git refuses to read the identity at
# all, whatever the reset — the "empty email is accepted as <>" wording would
# be wrong for them. Inheritance and commit outcome are separate: with the
# name explicitly empty the email still inherits, but the commit is refused
# (empty name).
id_plant work empty-values; id_plant client bare-keys; id_plant sandbox email-bare
id_plant agent name-empty-email-unset; id_plant personal name-only
id_run "reset absent, run 2"
id_expect work empty-values "[warn] identity file is partial: @F@ has no user.name user.email $id_partial_tail" "reset absent -> explicit empty values still blank the ident (no inheritance)"
id_expect client bare-keys "[warn] identity file has a key without a value: @F@ (user.name user.email) $id_bare_tail" "bare keys (no =) -> own action: git rejects the identity"
id_expect sandbox email-bare "[warn] identity file has a key without a value: @F@ (user.email) $id_bare_tail" "name set + bare email -> action names user.email only, no value shown"
id_expect agent name-empty-email-unset "[warn] identity file is partial: @F@ has no user.name user.email (and the identity reset is missing: the unset user.email inherits the personal identity in a repo under @R@ whose remote matches the personal patterns — but the commit is still refused because user.name is explicitly empty; an explicitly empty key stays empty)" "reset absent -> empty name + unset email: email inherits, commit still refused"
id_expect personal name-only "[warn] identity file is partial: @F@ has no user.email $id_partial_tail" "reset absent -> personal keeps the empty-ident wording (personal is the fallback itself)"
# ID-q) A reset that is there but is no regular file (#767): a link to
#     /dev/null reads as an empty file, so git keeps the personal identity,
#     and a directory fails every commit. Which of the two is not looked at,
#     so no line says "refused" or "inherits" as a fact. personal has no
#     reset in front of it, and a file whose keys are all there needs none.
id_reset_unknown="and whether the identity reset is in effect is not checked (see above)"
ln -s /dev/null "$id_reset"
id_plant work missing; id_plant client empty; id_plant sandbox complete
id_plant agent name-empty-email-unset; id_plant personal name-only
id_run "reset not a regular file"
id_expect work missing "[warn] identity reset is not a regular file: $id_reset — whether the fail-closed boundary of #202 is in place is not checked" "reset is a device -> not checked"
id_expect work missing "[warn] project root exists but identity file missing: @F@, $id_reset_unknown — without it, a repo under @R@ whose remote matches the personal patterns takes the personal identity instead of being refused" "reset is a device -> neither refused nor inherited"
id_expect client empty "[warn] identity file is partial: @F@ has no user.name user.email, $id_reset_unknown, so what commits under @R@ get is not known (the unset user.name user.email may come from the personal identity)" "reset is a device -> both keys, neither outcome"
id_expect agent name-empty-email-unset "[warn] identity file is partial: @F@ has no user.name user.email, $id_reset_unknown, so what commits under @R@ get is not known (the unset user.email may come from the personal identity)" "reset is a device -> only the unset key may be inherited"
id_expect sandbox complete "[ok] identity file exists: @F@" "reset is a device -> a complete file is still ok"
id_expect personal name-only "[warn] identity file is partial: @F@ has no user.email $id_partial_tail" "reset is a device -> personal keeps its wording"
rm -f "$id_reset"
if [[ "$(id -u)" != "0" ]]; then # root enters it anyway
  chmod 000 "${id_reset%/*}"
  id_plant client email-empty
  id_run "reset cannot be told to be there"
  chmod 755 "${id_reset%/*}"
  id_expect work missing "[warn] whether the identity reset file $id_reset exists cannot be told, so neither can whether the fail-closed boundary of #202 is in place" "reset not told -> not known"
  id_expect work missing "[warn] project root exists but identity file missing: @F@, $id_reset_unknown — without it, a repo under @R@ whose remote matches the personal patterns takes the personal identity instead of being refused" "reset not told -> neither refused nor inherited"
  id_expect client email-empty "[warn] identity file is partial: @F@ has no user.email, $id_reset_unknown, so what commits under @R@ get is not known" "reset not told -> an explicitly empty email is not said to be accepted"
fi
# The steps on a fixture whose path contains a space: %q must make both the
# expectation and the output agree.
id_space_home="$fixture_home/id space home"
mkdir -p "$id_space_home/src/work" "$id_space_home/.config/git"
id_space_rc=0
id_space_out="$(HOME="$id_space_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" || id_space_rc=$?
if [[ "$id_space_rc" -eq 0 ]] && reset_step_in "$id_space_out" "$id_space_home" -P; then
  ok "test passed: reset absent -> home path with a space: doctor exit 0, the apply step is %q-escaped"
else
  printf '%s\n' "$id_space_out" >&2
  fail "test failed: reset absent -> home path with a space: expected exit 0 (got $id_space_rc) and the apply step"
  status=1
fi
rm -rf "$id_space_home"
# Every identity file goes, and the roots this block made.
for id_ctx in personal work client sandbox agent; do
  rm -f "$fixture_home/.config/git/$id_ctx.gitconfig"
  case "$id_roots_before" in
    *" $id_ctx "*) ;;
    *) rm -rf "$fixture_home/src/$id_ctx" ;;
  esac
done

# OC) OpenCode (#234): presence-level report of the third harness. A fake
#     opencode sits at the front of PATH (the real one may or may not be
#     installed); the fixture HOME carries the managed floor or not, and a
#     fake credential store whose provider name and key are canaries that must
#     never be printed. personal lists opencode-settings (floor expected);
#     work does not. doctor stays exit 0 throughout.
oc_fakebin="$fixture_home/opencodefake"
mkdir -p "$oc_fakebin" "$fixture_home/.local/share/opencode"
printf '#!/bin/sh\nexit 0\n' > "$oc_fakebin/opencode"
chmod +x "$oc_fakebin/opencode"
oc_floor="$fixture_home/.config/opencode/opencode.json"
oc_auth="$fixture_home/.local/share/opencode/auth.json"
oc_canary_provider="canary-provider-7d1e"
oc_canary_key="canary-key-4b9c0f"
printf '{"%s":{"type":"api","key":"%s"}}\n' "$oc_canary_provider" "$oc_canary_key" > "$oc_auth"
#     OC-a) personal with the floor MISSING -> action naming the apply
#           targets; the credential store is reported by existence only.
rm -f "$oc_floor"
if oc_out="$(HOME="$fixture_home" PATH="$oc_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[ok] opencode: $oc_fakebin/opencode" <<< "$oc_out" \
    && grep -Fq "[warn] opencode-settings module active but the managed floor is missing: $oc_floor" <<< "$oc_out" \
    && grep -Fxq -- "        \$ chezmoi apply -P $(shell_quote_safe "$oc_floor")" <<< "$oc_out" \
    && grep -Fxq "[info] - opencode credential store present: $oc_auth (existence only; contents never read)" <<< "$oc_out" \
    && ! grep -Fq "$oc_canary_provider" <<< "$oc_out" && ! grep -Fq "$oc_canary_key" <<< "$oc_out"; then
    ok "test passed: OpenCode floor missing on personal is an action with the apply step; credential store reported by existence only (canaries absent)"
  else
    printf '%s\n' "$oc_out" >&2
    fail "test failed: OpenCode section (personal, floor missing) did not report as expected or leaked a canary"
    status=1
  fi
else
  printf '%s\n' "$oc_out" >&2
  fail "test failed: doctor must stay exit 0 (OpenCode, floor missing)"
  status=1
fi
#     OC-b) personal with the floor PRESENT -> ok, no action.
mkdir -p "${oc_floor%/*}"
printf '{}\n' > "$oc_floor"
if oc_out="$(HOME="$fixture_home" PATH="$oc_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "[ok] managed permission floor present: $oc_floor (" <<< "$oc_out" \
    && ! grep -Fq "managed floor is missing" <<< "$oc_out"; then
    ok "test passed: OpenCode floor present on personal is ok"
  else
    printf '%s\n' "$oc_out" >&2
    fail "test failed: OpenCode floor present was not reported ok"
    status=1
  fi
else
  printf '%s\n' "$oc_out" >&2
  fail "test failed: doctor must stay exit 0 (OpenCode, floor present)"
  status=1
fi
#     OC-c) work (module inactive), no floor, no credential store -> the
#           floor is declared not managed (no action) and the store absent.
rm -rf "$fixture_home/.config/opencode" "$oc_auth"
if oc_out="$(HOME="$fixture_home" PATH="$oc_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" work 2>&1)"; then
  if grep -Fxq "[ok] OpenCode permission floor not managed for this profile (opencode-settings module inactive)" <<< "$oc_out" \
    && grep -Fxq "[info] - opencode credential store absent: $oc_auth (connect a provider with /connect when needed)" <<< "$oc_out" \
    && ! grep -Fq "managed floor is missing" <<< "$oc_out"; then
    ok "test passed: OpenCode on work is not managed (no action) and the credential store absence is neutral"
  else
    printf '%s\n' "$oc_out" >&2
    fail "test failed: OpenCode section on work did not report as expected"
    status=1
  fi
else
  printf '%s\n' "$oc_out" >&2
  fail "test failed: doctor must stay exit 0 (OpenCode, work)"
  status=1
fi
rm -rf "$oc_fakebin" "$fixture_home/.local/share/opencode"

# CX) Codex review / worker profile files (#264): presence-only report of the
#     agent-tools profile files codex-settings renders. The fixture files hold
#     a canary value that must never be printed (config values stay out of
#     the report). Own fixture copy for the capability flips. CODEX_HOME is
#     unset except in CX-b (~/.codex spelled with a trailing slash: not
#     flagged) and CX-c (elsewhere: flagged, as agent-tools would look there
#     while chezmoi renders into ~/.codex). doctor stays exit 0.
cx_root="$fixture_home/.dotfiles-codexprofiles"
copy_repo_fixture "$cx_root"
cx_review="$fixture_home/.codex/agent-tools-review.config.toml"
cx_worker="$fixture_home/.codex/agent-tools-worker.config.toml"
cx_canary="canary-effort-5e2a"
cx_run() {
  env -u CODEX_HOME HOME="$fixture_home" "$@" 2>&1
}
# cx_expect LABEL OUTPUT EXPECT_LINE... — each EXPECT_LINE is a line of
# OUTPUT and the canary appears nowhere in it (expect_report, test-lib.sh,
# so an EXPECT_LINE with a leading "~" is a substring and a lone "!" starts
# absent checks, as in doctor_expect).
cx_expect() {
  local label="$1" out="$2"
  shift 2
  if expect_report "$out" "$@" ! "$cx_canary"; then
    ok "test passed: $label"
  else
    fail "test failed: $label"
    status=1
  fi
}
# cx_unflagged LABEL OUTPUT — the run of LABEL did not flag CODEX_HOME.
cx_unflagged() {
  if grep -Fq "CODEX_HOME is set to" <<< "$2"; then
    printf '%s\n' "$2" >&2
    fail "test failed: $1: CODEX_HOME flagged"
    status=1
  else
    ok "test passed: $1: CODEX_HOME not flagged"
  fi
}
#     CX-a) committed personal (review=xhigh, worker=high), files missing ->
#           one action per file naming the apply target. The directory goes
#           too: the parts before this one leave it in a run of the whole.
rm -rf "${cx_review%/*}"
if cx_out="$(cx_run "$cx_root/scripts/doctor.sh" personal)"; then
  cx_expect "profile files missing on personal are actions" "$cx_out" \
    "[warn] codexReviewEffort=xhigh but $cx_review is missing — personal-codex-review falls back to the config.toml defaults" \
    "[warn] codexWorkerEffort=high but $cx_worker is missing — personal-codex-worker falls back to the config.toml defaults" \
    "        \$ chezmoi apply -P $(shell_quote_safe "$cx_review")" "        \$ chezmoi apply -P $(shell_quote_safe "$cx_worker")"
  cx_unflagged "CODEX_HOME unset" "$cx_out"
else
  doctor_exit_fail "Codex profiles, missing" "$?" "$cx_out"
fi
#     CX-b) files present -> ok, contents never printed. CODEX_HOME is the
#           default spelled with a trailing slash -> not flagged.
mkdir -p "$fixture_home/.codex"
printf 'model_reasoning_effort = "%s"\n' "$cx_canary" > "$cx_review"
printf 'model_reasoning_effort = "%s"\n' "$cx_canary" > "$cx_worker"
if cx_out="$(cx_run CODEX_HOME="$fixture_home/.codex/" "$cx_root/scripts/doctor.sh" personal)"; then
  cx_expect "profile files present on personal are ok (presence only)" "$cx_out" \
    "[ok] codexReviewEffort=xhigh; $cx_review present (read by personal-codex-review)" \
    "[ok] codexWorkerEffort=high; $cx_worker present (read by personal-codex-worker)"
  cx_unflagged "CODEX_HOME is ~/.codex with a trailing slash" "$cx_out"
else
  doctor_exit_fail "Codex profiles, present" "$?" "$cx_out"
fi
#     CX-c) codex-settings active but the capability off while a file
#           lingers -> action (agent-tools still reads it until apply).
#           CODEX_HOME elsewhere -> flagged.
set_capability_all "$cx_root" codexReviewEffort off
rm -f "$cx_worker"
set_capability_all "$cx_root" codexWorkerEffort off
if cx_out="$(cx_run CODEX_HOME="$fixture_home/elsewhere" "$cx_root/scripts/doctor.sh" personal)"; then
  cx_expect "capability off with a lingering file is an action; off without a file is ok; a diverging CODEX_HOME is flagged" "$cx_out" \
    "[warn] codexReviewEffort=off but $cx_review exists — agent-tools still reads it; chezmoi apply removes it (the managed target renders empty)" \
    "[ok] codexWorkerEffort=off; no worker profile file (personal-codex-worker uses the config.toml defaults)" \
    "[warn] CODEX_HOME is set to $fixture_home/elsewhere: agent-tools reads the review / worker profile files from there, but chezmoi renders them into ~/.codex"
else
  doctor_exit_fail "Codex profiles, off" "$?" "$cx_out"
fi
#     CX-d) work (module inactive): a hand-placed file is neutral, a missing
#           one is ok, and a non-off capability is a dangling warning.
set_capability_all "$cx_root" codexWorkerEffort high
if cx_out="$(cx_run "$cx_root/scripts/doctor.sh" work)"; then
  cx_expect "work reports hand-placed / missing files neutrally and a set capability as dangling" "$cx_out" \
    "[info] - $cx_review present but not managed for this profile (hand-placed, or left by another profile — see managed-path orphans); agent-tools reads it whenever it exists" \
    "[warn] codexWorkerEffort=high but the codex-settings module is inactive for this profile; nothing renders $cx_worker (dangling capability)" \
    "[ok] no worker profile file (not managed for this profile; personal-codex-worker uses the config.toml defaults)"
else
  doctor_exit_fail "Codex profiles, work" "$?" "$cx_out"
fi
rm -f "$cx_review" "$cx_worker"

# HL) git hook gates wiring that lingers while enableGitHookGates=false (#258).
#     `chezmoi apply` prunes it only where the git-hook-gates module is active
#     (template self-gate); on a profile that does not list the module (work,
#     e.g. after a personal -> work switch, #201) apply never touches it, so
#     doctor must say so and name the files instead of "run chezmoi apply".
#     Own HOME (git reads the global config from it) and own fixture copy for
#     the personal capability flip; git's config-selecting env is cleared.
hl_root="$fixture_home/.dotfiles-hooklinger"
copy_repo_fixture "$hl_root"
set_capability_all "$hl_root" enableGitHookGates false
hl_home="$fixture_home/hl-home"
hl_dir="$hl_home/.config/git-hook-gates"
hl_run() {
  env -u GIT_CONFIG_GLOBAL -u GIT_CONFIG_SYSTEM -u XDG_CONFIG_HOME GIT_CONFIG_NOSYSTEM=1 \
    HOME="$hl_home" "$hl_root/scripts/doctor.sh" "$1" 2>&1
}
hl_apply_msg="[warn] enableGitHookGates=false but gate wiring lingers (shim and/or core.hooksPath still present) — run chezmoi apply to prune it"
hl_foreign_msg="[warn] enableGitHookGates=false but gate wiring lingers (shim and/or core.hooksPath still present), left by another profile — this profile does not manage ~/.config/git-hook-gates, so chezmoi apply will NOT remove it (#201); remove it by hand"
#     HL-a) personal (module active), capability flipped off, a shim left
#           behind -> apply prunes it, so the apply action stands.
mkdir -p "$hl_dir/hooks"
printf '#!/bin/sh\n# Managed by chezmoi from kosako/dotfiles (git-hook-gates, #196).\n' > "$hl_dir/hooks/pre-commit"
if hl_out="$(hl_run personal)"; then
  if grep -Fxq "$hl_apply_msg" <<< "$hl_out" && ! grep -Fq "will NOT remove it" <<< "$hl_out"; then
    ok "test passed: lingering shim on a module-active profile keeps the chezmoi apply action"
  else
    printf '%s\n' "$hl_out" >&2
    fail "test failed: lingering shim on personal (module active) not reported with the apply action"
    status=1
  fi
else
  doctor_exit_fail "hook gates lingering, personal" "$?" "$hl_out"
fi
#     HL-b) work (module inactive) with the full managed wiring left by
#           personal: shims + hooks.gitconfig included from ~/.gitconfig, so
#           core.hooksPath is live -> hand removal of exactly the files that
#           exist, plus a confirmation step; never the apply action. The
#           steps here and in HL-e / HL-f are matched as whole summary lines
#           (8-space indent included), so the list must be exactly the files
#           that exist (#258), not a longer list that starts with them.
printf '#!/bin/sh\n' > "$hl_dir/hooks/commit-msg"
printf '[core]\n\thooksPath = ~/.config/git-hook-gates/hooks\n' > "$hl_dir/hooks.gitconfig"
printf '[include]\n\tpath = ~/.config/git-hook-gates/hooks.gitconfig\n' > "$hl_home/.gitconfig"
hl_rm_step="\$ rm -i $(printf '%q' "$hl_dir/hooks.gitconfig") $(printf '%q' "$hl_dir/hooks/pre-commit") $(printf '%q' "$hl_dir/hooks/commit-msg")"
hl_verify_step="\$ env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_CONFIG git -C / config --includes --show-origin --get core.hooksPath   # must no longer point at ~/.config/git-hook-gates/hooks; if it still does, remove that line at the origin shown"
if hl_out="$(hl_run work)"; then
  if grep -Fxq "$hl_foreign_msg" <<< "$hl_out" && ! grep -Fq "$hl_apply_msg" <<< "$hl_out" \
    && grep -Fxq -- "        $hl_rm_step" <<< "$hl_out" && grep -Fxq -- "        $hl_verify_step" <<< "$hl_out"; then
    ok "test passed: lingering wiring on work (module inactive) names the files to remove, not apply"
  else
    printf '%s\n' "$hl_out" >&2
    fail "test failed: lingering wiring on work was not reported as hand removal of the existing files"
    status=1
  fi
else
  doctor_exit_fail "hook gates lingering, work" "$?" "$hl_out"
fi
#     HL-e) work with the shims left but no hooks.gitconfig, while another
#           origin (here ~/.gitconfig directly) still points core.hooksPath at
#           the shim directory: rm lists only the shims, and the verification
#           step is what catches the setting that rm does not remove.
rm -f "$hl_dir/hooks.gitconfig"
printf '[core]\n\thooksPath = ~/.config/git-hook-gates/hooks\n' > "$hl_home/.gitconfig"
hl_rm_shims="\$ rm -i $(printf '%q' "$hl_dir/hooks/pre-commit") $(printf '%q' "$hl_dir/hooks/commit-msg")"
if hl_out="$(hl_run work)"; then
  if grep -Fxq "$hl_foreign_msg" <<< "$hl_out" \
    && grep -Fxq -- "        $hl_rm_shims" <<< "$hl_out" && ! grep -Fq "hooks.gitconfig" <<< "$(grep -F -- "\$ rm -i" <<< "$hl_out")" \
    && grep -Fxq -- "        $hl_verify_step" <<< "$hl_out"; then
    ok "test passed: shims without hooks.gitconfig list only the shims and keep the hooksPath verification step"
  else
    printf '%s\n' "$hl_out" >&2
    fail "test failed: shims left with hooksPath set elsewhere were not reported as expected"
    status=1
  fi
else
  doctor_exit_fail "hook gates shims + stray hooksPath, work" "$?" "$hl_out"
fi
#     HL-f) work with only a pass-through shim left (#361: pre-push is one of
#           the declared stages beyond pre-commit / commit-msg) and no
#           hooksPath anywhere: still lingering, and rm names that shim.
rm -f "$hl_dir/hooks/pre-commit" "$hl_dir/hooks/commit-msg"
printf '#!/bin/sh\n' > "$hl_dir/hooks/pre-push"
: > "$hl_home/.gitconfig"
hl_rm_push="\$ rm -i $(printf '%q' "$hl_dir/hooks/pre-push")"
if hl_out="$(hl_run work)"; then
  if grep -Fxq "$hl_foreign_msg" <<< "$hl_out" && grep -Fxq -- "        $hl_rm_push" <<< "$hl_out"; then
    ok "test passed: a lingering pass-through shim alone (pre-push) is reported and named for removal"
  else
    printf '%s\n' "$hl_out" >&2
    fail "test failed: a lingering pre-push shim alone was not reported as hand removal"
    status=1
  fi
else
  doctor_exit_fail "hook gates pass-through shim lingering, work" "$?" "$hl_out"
fi
#     HL-c) work with only core.hooksPath set directly in ~/.gitconfig (no
#           managed file left) -> point at the setting, not at rm or apply.
rm -rf "$hl_dir"
printf '[core]\n\thooksPath = ~/.config/git-hook-gates/hooks\n' > "$hl_home/.gitconfig"
if hl_out="$(hl_run work)"; then
  if grep -Fxq "[warn] enableGitHookGates=false but global core.hooksPath still points at the managed shim directory, set outside the managed include — this profile does not manage ~/.config/git-hook-gates, so chezmoi apply will NOT change it (#201)" <<< "$hl_out" \
    && ! grep -Fq "\$ rm -i" <<< "$hl_out"; then
    ok "test passed: a hooksPath set outside the managed include is reported by its setting"
  else
    printf '%s\n' "$hl_out" >&2
    fail "test failed: stray core.hooksPath on work was not reported as expected"
    status=1
  fi
else
  doctor_exit_fail "hook gates stray hooksPath, work" "$?" "$hl_out"
fi
#     HL-d) work with nothing left -> not wired, no action.
rm -f "$hl_home/.gitconfig"
if hl_out="$(hl_run work)"; then
  if grep -Fxq "[ok] git hook gates not wired (enableGitHookGates=false)" <<< "$hl_out" \
    && ! grep -Fq "gate wiring lingers" <<< "$hl_out"; then
    ok "test passed: nothing left on work reports not wired"
  else
    printf '%s\n' "$hl_out" >&2
    fail "test failed: clean work home not reported as not wired"
    status=1
  fi
else
  doctor_exit_fail "hook gates clean, work" "$?" "$hl_out"
fi
rm -rf "$hl_home"

# GS) Git section (#307): user.useConfigOnly / transfer.credentialsInUrl come
#     from the global config and are warned while not set, and the remote URL
#     scan walks every documented root under ~/src: a repo with credential-like
#     userinfo in each of personal / work / client / sandbox / agent is
#     flagged, its URL (a canary) never shown. Hermetic (env -i, own HOME, no
#     system git config). The ok side of the two keys is checked in GS-2a
#     below (its global config sets both), so it is skipped as root.
gs_home="$fixture_home/gs-home"
gs_canary="canary-remote-userinfo-307"
rm -rf "$gs_home"
mkdir -p "$gs_home"
: > "$gs_home/.gitconfig"
for gs_root in personal work client sandbox agent; do
  env -i PATH="$PATH" HOME="$gs_home" GIT_CONFIG_NOSYSTEM=1 \
    git init -q --template= "$gs_home/src/$gs_root/repo"
  env -i PATH="$PATH" HOME="$gs_home" GIT_CONFIG_NOSYSTEM=1 \
    git -C "$gs_home/src/$gs_root/repo" remote add origin "https://user:$gs_canary@example.invalid/x.git"
done
if gs_out="$(env -i PATH="$PATH" HOME="$gs_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  gs_missing=""
  for gs_line in "[warn] user.useConfigOnly is not true" "[warn] transfer.credentialsInUrl is not die"; do
    grep -Fxq -- "$gs_line" <<< "$gs_out" || gs_missing="$gs_missing$gs_line"$'\n'
  done
  for gs_root in personal work client sandbox agent; do
    gs_line="[warn] credential-like userinfo in remote URL: repo=$gs_home/src/$gs_root/repo remote=origin (URL not shown)"
    grep -Fxq -- "$gs_line" <<< "$gs_out" || gs_missing="$gs_missing$gs_line"$'\n'
  done
  if [[ -z "$gs_missing" ]] && ! grep -Fq "$gs_canary" <<< "$gs_out"; then
    ok "test passed: Git section warns on the two unset keys and flags a credential remote under every ~/src root without showing the URL"
  else
    printf '%s\n%s' "$gs_out" "$gs_missing" >&2
    fail "test failed: Git section / remote URL scan"
    status=1
  fi
else
  doctor_exit_fail "Git section" "$?" "$gs_out"
fi
rm -rf "$gs_home"

# GS-1b) doctor started inside a repository, with the variables of a git hook
#        and a GIT_CONFIG_COUNT that has git include a broken file there
#        (#787): each repository, and the identity file, is read all the same.
#        Of a URL with a newline in it only the remote's name is shown.
gs_repo() { env -i PATH="$PATH" HOME="$gs_home" GIT_CONFIG_NOSYSTEM=1 git "$@"; }
mkdir -p "$gs_home/.config/git"
gs_repo init -q --template= "$gs_home/src/personal/flagged"
gs_repo -C "$gs_home/src/personal/flagged" remote add origin "https://example.invalid/"$'\n'"https://user:$gs_canary@example.invalid/x"
gs_repo init -q --template= "$gs_home/src/work/clean"
printf '[user\n' > "$gs_home/broken"
printf '[user]\n\tname = x\n\temail = x@example.invalid\n' > "$gs_home/.config/git/work.gitconfig"
gs_inside() (
  cd "$gs_home/src/work/clean"
  env -i PATH="$PATH" HOME="$gs_home" GIT_CONFIG_NOSYSTEM=1 GIT_DIR="$gs_home/src/work/clean/.git" GIT_CONFIG="$gs_home/broken" \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="includeIf.gitdir:clean/.git.path" GIT_CONFIG_VALUE_0="$gs_home/broken" "$SCRIPT_DIR/doctor.sh" personal
)
doctor_expect "from inside a repository that git is told to read, the others are read as they are" gs_inside -- \
  "[warn] credential-like userinfo in remote URL: repo=$gs_home/src/personal/flagged remote=origin (URL not shown)" \
  "[ok] identity file exists: $gs_home/.config/git/work.gitconfig" \
  ! "$gs_canary" "remote=https" "git cannot parse it" "repo=$gs_home/src/work/clean"
rm -rf "$gs_home"

# GS-2) remote URL scan INCOMPLETE (#359): a remote config that cannot be
#       read and a root that cannot be listed completely are failures, not
#       clean repos — each is named (the URL, a canary, never shown), the
#       repos that could be read are still flagged and counted, the clean ok
#       is withheld, and doctor stays exit 0; a root that is a symlink is
#       followed, not read as empty. Run from a copy of the checkout so the
#       scanned count is the fixture's alone. Skipped as root (root reads
#       mode 000), and with it the ok side of GS's two Git keys (GS-2a).
if [[ "$(id -u)" != "0" ]]; then
  gs2_home="$fixture_home/gs2-home"
  gs2_copy="$fixture_home/gs2-dotfiles"
  gs2_canary="canary-remote-userinfo-359"
  rm -rf "$gs2_home" "$gs2_copy"
  copy_repo_fixture "$gs2_copy"
  mkdir -p "$gs2_home"
  printf '[user]\n\tuseConfigOnly = true\n[transfer]\n\tcredentialsInUrl = die\n' > "$gs2_home/.gitconfig"
  gs2_git() { env -i PATH="$PATH" HOME="$gs2_home" GIT_CONFIG_NOSYSTEM=1 git "$@"; }
  gs2_run() { env -i PATH="$PATH" HOME="$gs2_home" GIT_CONFIG_NOSYSTEM=1 "$gs2_copy/scripts/doctor.sh" personal 2>&1; }
  #     GS-2a) a repo whose .git/config cannot be read, next to a repo with no
  #            remote: the former is INCOMPLETE, the latter scanned (count 1).
  gs2_git init -q --template= "$gs2_home/src/personal/locked"
  gs2_git -C "$gs2_home/src/personal/locked" remote add origin "https://user:$gs2_canary@example.invalid/x.git"
  gs2_git init -q --template= "$gs2_home/src/personal/clean"
  chmod 000 "$gs2_home/src/personal/locked/.git/config"
  if gs2_out="$(gs2_run)" \
    && grep -Fxq "[warn] remote URL scan INCOMPLETE: the remote config of repo=$gs2_home/src/personal/locked could not be read (permission denied, not a repository, a dangling gitdir pointer or an unparsable config?); its remotes not checked" <<< "$gs2_out" \
    && grep -Fxq "[warn] remote URL scan INCOMPLETE: 1 root(s) / repo(s) could not be listed or read (see above); do NOT read this as clean" <<< "$gs2_out" \
    && grep -Fxq "[ok] scanned repositories: 1" <<< "$gs2_out" \
    && ! grep -Fq "no credential-like userinfo in remote URLs" <<< "$gs2_out" \
    && ! grep -Fq "$gs2_canary" <<< "$gs2_out"; then
    ok "test passed: a remote config that cannot be read reports the scan INCOMPLETE (named, not counted, no false clean)"
  else
    printf '%s\n' "${gs2_out:-<no output>}" >&2
    fail "test failed: an unreadable remote config was read as clean"
    status=1
  fi
  #     GS-2a also has both Git keys set in the global config (#307): each
  #     is reported ok (GS above has them unset and warned).
  if grep -Fxq "[ok] user.useConfigOnly=true" <<< "$gs2_out" \
    && grep -Fxq "[ok] transfer.credentialsInUrl=die" <<< "$gs2_out"; then
    ok "test passed: Git section reports both keys ok once the global config sets them"
  else
    printf '%s\n' "${gs2_out:-<no output>}" >&2
    fail "test failed: Git section must report both keys ok when set"
    status=1
  fi
  chmod 644 "$gs2_home/src/personal/locked/.git/config"
  #     GS-2b) a root with a dir that cannot be opened (the listing fails
  #            partway) and a root that cannot be opened at all (the open
  #            probe fails): both are INCOMPLETE, while the repos the listing
  #            did print (and the now readable one) are flagged.
  gs2_git init -q --template= "$gs2_home/src/work/flagged"
  gs2_git -C "$gs2_home/src/work/flagged" remote add origin "https://user:$gs2_canary@example.invalid/y.git"
  mkdir -p "$gs2_home/src/work/locked-dir" "$gs2_home/src/client"
  chmod 000 "$gs2_home/src/work/locked-dir" "$gs2_home/src/client"
  if gs2_out="$(gs2_run)" \
    && grep -Fxq "[warn] credential-like userinfo in remote URL: repo=$gs2_home/src/personal/locked remote=origin (URL not shown)" <<< "$gs2_out" \
    && grep -Fxq "[warn] credential-like userinfo in remote URL: repo=$gs2_home/src/work/flagged remote=origin (URL not shown)" <<< "$gs2_out" \
    && grep -Fxq "[warn] remote URL scan INCOMPLETE: repositories under $gs2_home/src/work could not be listed completely (permission denied or a symlink loop?); the repos it did not list are not checked" <<< "$gs2_out" \
    && grep -Fxq "[warn] remote URL scan INCOMPLETE: root $gs2_home/src/client could not be opened (permission denied on it or on a parent, not a directory or a symlink loop?); the repos under it are not checked" <<< "$gs2_out" \
    && grep -Fxq "[warn] remotes with credential-like userinfo: 2" <<< "$gs2_out" \
    && grep -Fxq "[warn] remote URL scan INCOMPLETE: 2 root(s) / repo(s) could not be listed or read (see above); do NOT read this as clean" <<< "$gs2_out" \
    && grep -Fxq "[ok] scanned repositories: 3" <<< "$gs2_out" \
    && ! grep -Fq "no credential-like userinfo in remote URLs" <<< "$gs2_out" \
    && ! grep -Fq "$gs2_canary" <<< "$gs2_out"; then
    ok "test passed: a root that cannot be listed completely reports the scan INCOMPLETE while the repos it did list are still flagged"
  else
    printf '%s\n' "${gs2_out:-<no output>}" >&2
    fail "test failed: a root that cannot be listed completely was read as clean or its listed repos were dropped"
    status=1
  fi
  chmod 755 "$gs2_home/src/work/locked-dir" "$gs2_home/src/client"
  #     GS-2c) the parent of every standard root cannot be passed (~/src mode
  #            000): a `-d` test reads all five roots as absent and would skip
  #            them silently with the flagged repos under them, so each root
  #            is named as not openable, nothing under them is counted, and
  #            the clean ok is withheld.
  chmod 000 "$gs2_home/src"
  gs2_rc=0
  gs2_out="$(gs2_run)" || gs2_rc=$?
  gs2_roots_named=0
  for gs2_root in personal work client sandbox agent; do
    grep -Fxq "[warn] remote URL scan INCOMPLETE: root $gs2_home/src/$gs2_root could not be opened (permission denied on it or on a parent, not a directory or a symlink loop?); the repos under it are not checked" <<< "$gs2_out" \
      && gs2_roots_named=$((gs2_roots_named + 1))
  done
  if [[ "$gs2_rc" -eq 0 && "$gs2_roots_named" -eq 5 ]] \
    && grep -Fxq "[warn] remote URL scan INCOMPLETE: 5 root(s) / repo(s) could not be listed or read (see above); do NOT read this as clean" <<< "$gs2_out" \
    && grep -Fxq "[ok] scanned repositories: 0" <<< "$gs2_out" \
    && ! grep -Fq "credential-like userinfo" <<< "$gs2_out" \
    && ! grep -Fq "$gs2_canary" <<< "$gs2_out"; then
    ok "test passed: a parent that cannot be passed reports every root under it INCOMPLETE instead of skipping them as absent"
  else
    printf '%s\n' "${gs2_out:-<no output>}" >&2
    fail "test failed: roots behind a parent that cannot be passed were skipped as absent (rc=$gs2_rc, roots named=$gs2_roots_named)"
    status=1
  fi
  chmod 755 "$gs2_home/src"
  #     GS-2d) a root that is a symlink to a dir outside every root (Codex
  #            review R2): the open probe passes (cd -P opens the target),
  #            but a find without -H does not follow the root, prints
  #            nothing and exits 0 — with no other repo in this HOME, the
  #            flagged and the unreadable repo behind the link would both
  #            vanish into the clean ok. Followed, the flagged one is named
  #            under the root path, the unreadable one INCOMPLETE.
  rm -rf "$gs2_home/src"
  mkdir -p "$gs2_home/src"
  gs2_git init -q --template= "$gs2_home/elsewhere/sandbox/flagged"
  gs2_git -C "$gs2_home/elsewhere/sandbox/flagged" remote add origin "https://user:$gs2_canary@example.invalid/z.git"
  gs2_git init -q --template= "$gs2_home/elsewhere/sandbox/locked"
  gs2_git -C "$gs2_home/elsewhere/sandbox/locked" remote add origin "https://user:$gs2_canary@example.invalid/w.git"
  ln -s "$gs2_home/elsewhere/sandbox" "$gs2_home/src/sandbox"
  chmod 000 "$gs2_home/elsewhere/sandbox/locked/.git/config"
  if gs2_out="$(gs2_run)" \
    && grep -Fxq "[warn] credential-like userinfo in remote URL: repo=$gs2_home/src/sandbox/flagged remote=origin (URL not shown)" <<< "$gs2_out" \
    && grep -Fxq "[warn] remote URL scan INCOMPLETE: the remote config of repo=$gs2_home/src/sandbox/locked could not be read (permission denied, not a repository, a dangling gitdir pointer or an unparsable config?); its remotes not checked" <<< "$gs2_out" \
    && grep -Fxq "[warn] remotes with credential-like userinfo: 1" <<< "$gs2_out" \
    && grep -Fxq "[warn] remote URL scan INCOMPLETE: 1 root(s) / repo(s) could not be listed or read (see above); do NOT read this as clean" <<< "$gs2_out" \
    && grep -Fxq "[ok] scanned repositories: 1" <<< "$gs2_out" \
    && ! grep -Fq "no credential-like userinfo in remote URLs" <<< "$gs2_out" \
    && ! grep -Fq "$gs2_canary" <<< "$gs2_out"; then
    ok "test passed: a root that is a symlink is followed (the repos behind it are flagged or named INCOMPLETE, no false clean)"
  else
    printf '%s\n' "${gs2_out:-<no output>}" >&2
    fail "test failed: the repos behind a root that is a symlink were read as clean"
    status=1
  fi
  chmod 644 "$gs2_home/elsewhere/sandbox/locked/.git/config"
  rm -rf "$gs2_home" "$gs2_copy"
fi

# HG) git hook gates readiness on a module-active profile (#307): the
#     observer side of the two-key gate. Each case plants the agent-tools
#     deploy (all four scripts, a subset, or one not executable) and the
#     wiring (a shim for every declared stage + core.hooksPath at the
#     managed shim directory in its tilde or absolute form, with some shims
#     broken or the hooksPath foreign, or nothing) in an own HOME and pins
#     doctor's exact readiness lines — a deploy list cut short in doctor.sh
#     (e.g. the dispatcher alone) would report a partial deploy as complete
#     and fail here. Hermetic (env -i).
hg_home="$fixture_home/hg-home"
hg_deploy="$hg_home/.claude/agent-tools/scripts"
hg_shims="$hg_home/.config/git-hook-gates/hooks"
hg_all=(personal-git-hook-dispatcher personal-public-safety-gate personal-git-identity-gate personal-ai-trailer-gate)
hg_stages=()
while IFS= read -r hg_decl; do
  case "$hg_decl" in .config/git-hook-gates/hooks/*) hg_stages+=("${hg_decl##*/}") ;; esac
done < <(module_paths git-hook-gates)
# hg_setup WIRED SCRIPT... — a fresh HOME; WIRED=1 plants a shim for every
# stage modules.yaml declares (#361) and core.hooksPath; each SCRIPT is
# planted executable. A planted shim carries the managed shim's exec line for
# its stage (the one line doctor matches, #615; test-git-hook-gates.sh pins
# that the rendered shims carry it too), the rest of the template is left out.
hg_setup() {
  local wired="$1" hg_script
  shift
  rm -rf "$hg_home"
  mkdir -p "$hg_deploy"
  for hg_script in "$@"; do
    printf '#!/bin/sh\nexit 0\n' > "$hg_deploy/$hg_script"
    chmod +x "$hg_deploy/$hg_script"
  done
  if [[ "$wired" -eq 1 ]]; then
    mkdir -p "$hg_shims"
    for hg_script in "${hg_stages[@]}"; do
      printf '#!/bin/sh\n# Managed by chezmoi from kosako/dotfiles (git-hook-gates, #196).\nexec "$HOME/.claude/agent-tools/scripts/personal-git-hook-dispatcher" %s "$@"\n' \
        "$hg_script" > "$hg_shims/$hg_script"
      chmod +x "$hg_shims/$hg_script"
    done
    printf '[core]\n\thooksPath = ~/.config/git-hook-gates/hooks\n' > "$hg_home/.gitconfig"
  fi
}
# hg_expect LABEL -- EXPECT_LINE... [! ABSENT_SUBSTRING...]
# One doctor run on personal in $hg_home, checked by expect_report
# (test-lib.sh): the "~" and "!" rules of doctor_expect apply, and an empty
# ABSENT_SUBSTRING is not skipped (it matches any output). hg_listed=N in
# front of it says how many warnings leave their steps to an action (none
# otherwise), hg_path=DIRS the PATH doctor runs with; the report stays in
# hg_out.
hg_out=""
hg_expect() {
  local label="$1" out
  shift 2
  hg_out=""
  if ! out="$(env -i PATH="${hg_path:-$PATH}" HOME="$hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
    printf '%s\n' "$out" >&2
    fail "test failed: doctor must stay exit 0 (hook gates readiness $label)"
    status=1
  elif hg_out="$out" && expect_report "$out" "$@" && unlisted_count_ok "$out" "${hg_listed:-0}"; then
    ok "test passed: hook gates readiness $label"
  else
    fail "test failed: hook gates readiness $label"
    status=1
  fi
}
hg_complete="[ok] agent-tools deploy complete: dispatcher + all three gates executable in $hg_deploy (bodies owned by agent-tools sync)"
hg_wired_incomplete="[warn] agent-tools deploy INCOMPLETE while the hooks are wired: git commit is BLOCKED fail-closed until agent-tools sync restores the dispatcher and all three gates in $hg_deploy"
hg_both_incomplete="[warn] agent-tools deploy incomplete (dispatcher and/or a gate missing in $hg_deploy; agent-tools sync deploys them) and the wiring is also incomplete — commit behavior may be stage-dependent or blocked until sync and apply both complete"
hg_all_ok="[ok] shims present, executable and managed (each execs the dispatcher): all 23 declared stages in $hg_shims"
# HG-1) wired + all four deployed -> one ok for all 23 declared shims (#361),
#       hooksPath ok, deploy complete; no shim reads as overwritten (#615).
hg_setup 1 "${hg_all[@]}"
hg_expect "wired + complete deploy -> all ok" -- \
  "$hg_all_ok" \
  "[ok] global core.hooksPath -> managed shim directory" \
  "$hg_complete" ! "deploy INCOMPLETE" "deploy incomplete (" "shim missing" "shim overwritten" "shim that cannot be read"
# HG-1a) the dispatcher and the gates start through env ruby (#805): with a
#        ruby on PATH its path is an ok line, without one a warning that says
#        whether commits are blocked now or once the gates are wired, also
#        with the rest complete. The PATH without one is the system
#        directories less ruby, and yq and git; the one with one puts a stub
#        in front of it. A file ruby that cannot be executed is none.
hg_noruby="$fixture_home/hg-noruby"
mkdir -p "$hg_noruby"
ln -s /bin/* "$hg_noruby/"
ln -sf /usr/bin/* "$hg_noruby/"
rm -f "$hg_noruby/ruby"
ln -sf "$(command -v yq)" "$hg_noruby/yq"
ln -sf "$(command -v git)" "$hg_noruby/git"
for host_tool in op herdr codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$hg_noruby/$host_tool"
done
mkdir "$fixture_home/hg-ruby"
printf '#!/bin/sh\nexit 1\n' > "$fixture_home/hg-ruby/ruby"
chmod +x "$fixture_home/hg-ruby/ruby"
hg_path="$fixture_home/hg-ruby:$hg_noruby" hg_expect "wired + complete deploy, a ruby on PATH -> ok naming it" -- \
  "[ok] ruby on PATH for the dispatcher and the gates: $fixture_home/hg-ruby/ruby" ! "no executable ruby on PATH"
hg_path="$hg_noruby" hg_expect "wired + complete deploy, no ruby on PATH -> commits are blocked" -- \
  "$hg_all_ok" "$hg_complete" \
  "[warn] no executable ruby on PATH, and the dispatcher and the gates start through env ruby: with this PATH every git commit is BLOCKED, and the other hooks fail too (docs/git-hook-gates.md)" \
  ! "[ok] ruby on PATH"
hg_setup 0 "${hg_all[@]}"
hg_path="$hg_noruby" hg_expect "not wired, no ruby on PATH -> commits fail once the gates are wired" -- \
  "[warn] no executable ruby on PATH, and the dispatcher and the gates start through env ruby: with this PATH every git commit fails once it reaches the gates (docs/git-hook-gates.md)" \
  ! "[ok] ruby on PATH" "is BLOCKED"
chmod -x "$fixture_home/hg-ruby/ruby"
hg_path="$fixture_home/hg-ruby:$hg_noruby" hg_expect "a ruby on PATH that is not executable -> as without one" -- \
  "[warn] no executable ruby on PATH, and the dispatcher and the gates start through env ruby: with this PATH every git commit fails once it reaches the gates (docs/git-hook-gates.md)" \
  ! "[ok] ruby on PATH"
rm -rf "$hg_noruby" "$fixture_home/hg-ruby"
# HG-1b) the same with one pass-through shim (pre-push) gone -> that shim is
#        named, and the all-present line is not claimed.
hg_setup 1 "${hg_all[@]}"
rm -f "$hg_shims/pre-push"
hg_expect "wired + one pass-through shim missing -> named" -- \
  "[warn] shim missing, not a regular file, or not executable: pre-push in $hg_shims" \
  "        \$ chezmoi apply $(shell_quote_safe "$hg_shims/pre-push")   # only once the agent-tools deploy is complete: apply does not write them before that (docs/git-hook-gates.md)" \
  ! "shims present, executable and managed"
# HG-1c) a hook installer followed core.hooksPath into the shared directory
#        and replaced the pre-push and post-merge shims with LFS-like hooks
#        (#615: git lfs install --force writes there). Two more do not count
#        as managed either: post-checkout carries another stage's exec line,
#        pre-commit only a commented-out copy of its own. All four are named
#        in one action with the chezmoi apply step for exactly those paths;
#        the all-ok line is not claimed, the bodies are not shown, and with
#        the deploy complete nothing else changes.
hg_setup 1 "${hg_all[@]}"
hg_body_canary="canary-lfs-hook-body-8d1f"
for hg_script in pre-push post-merge; do
  printf '#!/bin/sh\n# %s\ncommand -v git-lfs >/dev/null 2>&1 || exit 2\ngit lfs %s "$@"\n' \
    "$hg_body_canary" "$hg_script" > "$hg_shims/$hg_script"
done
printf '#!/bin/sh\nexec "$HOME/.claude/agent-tools/scripts/personal-git-hook-dispatcher" post-commit "$@"\n' > "$hg_shims/post-checkout"
printf '#!/bin/sh\n# exec "$HOME/.claude/agent-tools/scripts/personal-git-hook-dispatcher" pre-commit "$@"\nexit 0\n' > "$hg_shims/pre-commit"
hg_overwritten="[warn] shim overwritten or edited (not just #!/bin/sh, comments and the one dispatcher exec line; body not shown): pre-commit post-checkout post-merge pre-push in $hg_shims — likely a hook installer that wrote into the shared core.hooksPath directory (git lfs install --force, for one), or a hand edit; these stages may no longer run the gates and the chain to each repo's own .git/hooks"
hg_expect "wired + shims replaced by another tool's hooks -> one action naming them" -- \
  "$hg_overwritten" \
  "        \$ chezmoi apply $(printf '%q' "$hg_shims/pre-commit") $(printf '%q' "$hg_shims/post-checkout") $(printf '%q' "$hg_shims/post-merge") $(printf '%q' "$hg_shims/pre-push")   # restores the managed shims" \
  "        then put that tool's hook in each repo's own .git/hooks/<stage>, which the shim chains to, and never --force it into the shared directory (docs/git-hook-gates.md; the per-tool steps there are unverified)" \
  "[ok] global core.hooksPath -> managed shim directory" \
  "$hg_complete" \
  ! "shims present, executable and managed" "shim missing" "shim that cannot be read" "$hg_body_canary" "BLOCKED"
# HG-1c2) a shim that keeps its exec line but exits before it is not the
#         managed one either (#646): the gates no longer run, so it is named
#         like a replaced one and the all-ok line is not claimed.
hg_setup 1 "${hg_all[@]}"
printf '#!/bin/sh\nexit 0\nexec "$HOME/.claude/agent-tools/scripts/personal-git-hook-dispatcher" pre-commit "$@"\n' > "$hg_shims/pre-commit"
hg_expect "wired + a shim that exits before its exec line -> named as edited" -- \
  "~shim overwritten or edited (not just #!/bin/sh, comments and the one dispatcher exec line; body not shown): pre-commit in $hg_shims — " \
  "$hg_complete" \
  ! "shims present, executable and managed" "shim missing" "shim that cannot be read"
# HG-1d) a shim doctor cannot read is reported as unknown, never as
#        overwritten (its body may well be the managed one). Not as root:
#        root reads it anyway.
if [[ "$(id -u)" != "0" ]]; then
  hg_setup 1 "${hg_all[@]}"
  chmod 311 "$hg_shims/post-commit"
  hg_expect "wired + an unreadable shim -> unknown, not overwritten" -- \
    "[warn] shim that cannot be read, or cannot be told to be there, so whether it is still the managed one is unknown: post-commit in $hg_shims" \
    "$hg_complete" \
    ! "shims present, executable and managed" "shim overwritten" "shim missing"
  chmod 755 "$hg_shims/post-commit"
fi
# HG-1e) whether commits are blocked follows the commit stages only: with
#        the deploy cut short, an overwritten pre-push and a missing
#        post-merge leave pre-commit / prepare-commit-msg / commit-msg managed,
#        so every commit still stops fail-closed and doctor keeps the
#        commits-blocked line (#615 review), next to the named shims.
hg_setup 1 personal-git-hook-dispatcher personal-public-safety-gate personal-ai-trailer-gate
printf '#!/bin/sh\ngit lfs pre-push "$@"\n' > "$hg_shims/pre-push"
rm -f "$hg_shims/post-merge"
hg_expect "wired with a pass-through shim overwritten and one missing + an incomplete deploy -> commits blocked" -- \
  "~shim overwritten or edited (not just #!/bin/sh, comments and the one dispatcher exec line; body not shown): pre-push in $hg_shims — " \
  "[warn] shim missing, not a regular file, or not executable: post-merge in $hg_shims" \
  "$hg_wired_incomplete" ! "$hg_both_incomplete" "$hg_complete"
# HG-1f) with no commit stage left managed (two replaced, one missing) a
#        commit no longer reaches the dispatcher, so the incomplete deploy
#        gives the both-incomplete line, not the commits-blocked one.
hg_setup 1 personal-git-hook-dispatcher personal-public-safety-gate personal-ai-trailer-gate
printf '#!/bin/sh\nexit 0\n' > "$hg_shims/pre-commit"
printf '#!/bin/sh\nexit 0\n' > "$hg_shims/prepare-commit-msg"
rm -f "$hg_shims/commit-msg"
hg_expect "wired with no commit stage managed + an incomplete deploy -> both incomplete" -- \
  "~shim overwritten or edited (not just #!/bin/sh, comments and the one dispatcher exec line; body not shown): pre-commit prepare-commit-msg in $hg_shims — " \
  "$hg_both_incomplete" ! "$hg_wired_incomplete" "$hg_complete"
# HG-1g) a commit stage this user cannot read may be the managed one (#767):
#        with none of the three known to be, whether a commit reaches the
#        gates is not known, so neither line above is claimed; one that is
#        known decides it. Not as root (root reads them).
if [[ "$(id -u)" != "0" ]]; then
  hg_unsure="[warn] agent-tools deploy incomplete, or without the owner-execute bit, in $hg_deploy, and whether git commit reaches the gates now is not checked (see above): commits may run the gates, pass without them or be blocked"
  hg_setup 1 personal-git-hook-dispatcher personal-public-safety-gate personal-ai-trailer-gate
  chmod 311 "$hg_shims/pre-commit" "$hg_shims/prepare-commit-msg" "$hg_shims/commit-msg"
  hg_expect "wired with no commit stage readable + an incomplete deploy -> not known whether commits are blocked" -- \
    "~[warn] shim that cannot be read, or cannot be told to be there, so whether it is still the managed one is unknown: " \
    "$hg_unsure" ! "$hg_wired_incomplete" "the wiring is also incomplete" "$hg_complete"
  printf '#!/bin/sh\nexit 0\n' > "$hg_shims/commit-msg"
  rm -f "$hg_shims/pre-commit"
  hg_expect "the same with prepare-commit-msg alone unreadable, the others gone or replaced -> still not known" -- \
    "$hg_unsure" ! "$hg_wired_incomplete" "the wiring is also incomplete" "$hg_complete"
  for hg_script in pre-commit commit-msg; do
    hg_setup 1 personal-git-hook-dispatcher personal-public-safety-gate personal-ai-trailer-gate
    chmod 311 "$hg_shims/$hg_script"
    for hg_decl in pre-commit prepare-commit-msg commit-msg; do
      [[ "$hg_decl" == "$hg_script" ]] || rm -f "$hg_shims/$hg_decl"
    done
    hg_expect "the same with $hg_script alone left, unreadable -> still not known" -- \
      "$hg_unsure" ! "$hg_wired_incomplete" "the wiring is also incomplete" "$hg_complete"
  done
  hg_setup 1 personal-git-hook-dispatcher personal-public-safety-gate personal-ai-trailer-gate
  chmod 311 "$hg_shims/pre-commit" "$hg_shims/prepare-commit-msg"
  hg_expect "the same with one of them managed -> commits blocked" -- \
    "$hg_wired_incomplete" ! "$hg_unsure" "the wiring is also incomplete"
  hg_setup 1 personal-git-hook-dispatcher personal-public-safety-gate personal-ai-trailer-gate
  rm -f "$hg_shims/pre-commit" "$hg_shims/prepare-commit-msg" "$hg_shims/commit-msg"
  chmod 311 "$hg_shims/pre-push"
  hg_expect "every commit stage gone, another one unreadable -> both incomplete" -- \
    "$hg_both_incomplete" ! "$hg_unsure" "$hg_wired_incomplete"
  hg_setup 1 "${hg_all[@]}"
  chmod 311 "$hg_shims/pre-commit" "$hg_shims/prepare-commit-msg" "$hg_shims/commit-msg"
  chmod 0100 "$hg_deploy/personal-git-hook-dispatcher"
  hg_listed=1 hg_expect "no commit stage readable + a dispatcher this user cannot run -> not known whether commits are blocked" -- \
    "~[warn] agent-tools deploy not readable and executable by the current user: personal-git-hook-dispatcher in $hg_deploy — every git commit fails closed if it reaches the gates (not checked, see above), or once chezmoi apply arms them" \
    ! "while the hooks are wired" "chezmoi apply would arm the commit gates" "$hg_complete"
fi
# HG-1h) a list of the shims that fails, whatever it gave, leaves them all
#        unchecked, and with them whether a commit reaches the gates (#767).
hg_nolist="$fixture_home/.dotfiles-hg-nolist"
copy_repo_fixture "$hg_nolist"
sed 's|^section "git hook gates (report-only)"$|module_paths() { echo .config/git-hook-gates/hooks/pre-push; return 1; }; &|' \
  "$SCRIPT_DIR/doctor.sh" > "$hg_nolist/scripts/doctor.sh"
hg_setup 1 personal-git-hook-dispatcher personal-public-safety-gate personal-ai-trailer-gate
doctor_expect "wired with a list of the shims that fails + an incomplete deploy -> not known whether commits are blocked" \
  env -i PATH="$PATH" HOME="$hg_home" GIT_CONFIG_NOSYSTEM=1 "$hg_nolist/scripts/doctor.sh" personal -- \
  "[warn] which shims belong in $hg_shims could not be read (.chezmoidata/modules.yaml), so none of them is checked" \
  "[warn] agent-tools deploy incomplete, or without the owner-execute bit, in $hg_deploy, and whether git commit reaches the gates now is not checked (see above): commits may run the gates, pass without them or be blocked" \
  ! "shims present, executable" "no shim declared" "$hg_wired_incomplete" "the wiring is also incomplete"
mkdir "$hg_nolist/home"
doctor_expect "a profile without the gates and a list of the shims that fails -> not known whether wiring lingers" \
  env -i PATH="$PATH" HOME="$hg_nolist/home" GIT_CONFIG_NOSYSTEM=1 "$hg_nolist/scripts/doctor.sh" work -- \
  "[warn] enableGitHookGates=false but whether gate wiring lingers is not checked: which shims belong in $hg_nolist/home/.config/git-hook-gates/hooks could not be read (.chezmoidata/modules.yaml)" \
  ! "git hook gates not wired"
rm -rf "$hg_nolist"
# HG-2) wired + the pre-#281 deploy (identity gate missing) -> commits blocked.
hg_setup 1 personal-git-hook-dispatcher personal-public-safety-gate personal-ai-trailer-gate
hg_expect "wired + pre-#281 deploy (identity gate missing) -> BLOCKED warning" -- \
  "$hg_wired_incomplete" ! "$hg_complete"
# HG-2b) the same deploy with a chezmoi that would remove the wiring (#763):
#        deploying again is the FIRST next action, although the Git section
#        and the drift section have theirs, and the gates' files are one line
#        that names no apply. Another drifted target keeps its own action,
#        and so does a gates file that apply would write, not remove.
hg_redeploy_steps="        deploy them again as this user (agent-tools' scripts/setup.sh --apply), or fix their owner and mode; not deployed, or without the owner-execute bit: "
hg_disarms_step="        do this before any chezmoi apply: an apply now removes the wiring of the gates, and commits then pass without them"
hg_stays_off_step="        do this before any chezmoi apply: until then an apply leaves the gates off"
hg_fakecz="$fixture_home/hg-fakecz"
mkdir -p "$hg_fakecz"
cat > "$hg_fakecz/chezmoi" <<'SH'
#!/bin/sh
case "$1" in
  --version) echo "chezmoi version v0.0.0-fake" ;;
  data) echo '{"profile":"personal"}' ;;
  source-path) printf '%s\n' "${0%/*}/source" ;;
  status) printf '%s\n' " D .config/git-hook-gates/hooks.gitconfig" "MD .config/git-hook-gates/hooks/pre-commit" " M .config/git-hook-gates/hooks/pre-push" "MM .npmrc" ;;
esac
SH
chmod +x "$hg_fakecz/chezmoi"
hg_listed=1 PATH="$hg_fakecz:$PATH" hg_expect "wired + a missing gate + a chezmoi that would remove the wiring -> the deploy is the first next action" -- \
  "[info] 1. ${hg_wired_incomplete#"[warn] "}" "${hg_redeploy_steps}personal-git-identity-gate" "$hg_disarms_step" \
  "[warn] drift: 2 files of the git hook gates, which the next chezmoi apply removes because the agent-tools deploy is incomplete; do not apply them, fix the deploy (its action is ahead of every apply in the next actions)" \
  "[warn] drift:  M .config/git-hook-gates/hooks/pre-push (inspect with: chezmoi diff $(shell_quote_safe "$hg_home/.config/git-hook-gates/hooks/pre-push"))" \
  "[warn] drift: MM .npmrc (a diff shows any credential the file names: look in the file first)" \
  ! "drift:  D .config/git-hook-gates" "drift: MD .config/git-hook-gates" "no drift: managed files" "hooks.gitconfig   # then chezmoi apply" \
  "enableGitHookGates=false"
#        --actions-only ends with the same list and the same count.
if hg_only="$(env -i PATH="$hg_fakecz:$PATH" HOME="$hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/doctor.sh" personal --actions-only 2>&1)" \
  && [[ -n "$hg_only" && "$hg_only" == "$(sed -n '/^\[info\] == next actions (/,$p' <<< "$hg_out")" ]]; then
  ok "test passed: hook gates readiness under --actions-only, a missing gate: the list and the count of the full report"
else
  printf '%s\n' "${hg_only:-<no output>}" >&2
  fail "test failed: hook gates readiness under --actions-only, a missing gate: want the list and the count of the full report"
  status=1
fi
#        A source that is not on main goes before the deploy, and both stay
#        ahead of every apply (#764).
hg_git() { env -i PATH="$PATH" HOME="$hg_home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$hg_fakecz/source" -c user.name=t -c user.email=t@example.invalid "$@"; }
mkdir "$hg_fakecz/source"
hg_git init -q --template= -b other
hg_git commit -q --allow-empty -m init
hg_only="$(env -i PATH="$hg_fakecz:$PATH" HOME="$hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/doctor.sh" personal --actions-only 2>&1)" || true
hg_order="$(sed -n 's/^\[info\] 1\. chezmoi apply writes from .* not from main .*/main/p; s/^\[info\] 2\. agent-tools deploy INCOMPLETE .*/deploy/p; s/^        \$ chezmoi apply.*/apply/p' <<< "$hg_only" | uniq | tr '\n' ' ')"
if [[ "$hg_order" == "main deploy apply " ]]; then
  ok "test passed: hook gates readiness, a missing gate and a source that is not on main: both are ahead of every apply"
else
  printf '%s\n' "${hg_only:-<no output>}" >&2
  fail "test failed: hook gates readiness, a missing gate and a source that is not on main: both must be ahead of every apply (order: $hg_order)"
  status=1
fi
rm -rf "$hg_fakecz/source"
# HG-2c) with the deploy complete the same status is plain drift, file by file.
hg_setup 1 "${hg_all[@]}"
PATH="$hg_fakecz:$PATH" hg_expect "wired + complete deploy + the same chezmoi status -> each file its own drift action" -- \
  "[warn] drift:  D .config/git-hook-gates/hooks.gitconfig (inspect with: chezmoi diff $(shell_quote_safe "$hg_home/.config/git-hook-gates/hooks.gitconfig"))" \
  "[warn] drift: MD .config/git-hook-gates/hooks/pre-commit (inspect with: chezmoi diff $(shell_quote_safe "$hg_home/.config/git-hook-gates/hooks/pre-commit"))" \
  ! "files of the git hook gates, which the next chezmoi apply removes" "agent-tools deploy is incomplete"
rm -rf "$hg_fakecz"
# HG-3) wired + all four present but one gate not executable -> the same.
hg_setup 1 "${hg_all[@]}"
chmod 644 "$hg_deploy/personal-public-safety-gate"
hg_expect "wired + a non-executable gate -> BLOCKED warning" -- \
  "$hg_wired_incomplete" "${hg_redeploy_steps}personal-public-safety-gate" ! "$hg_complete"
#        With a dispatcher that has the owner-execute bit but that this user
#        cannot read (0100), the first action names both: with the gate alone
#        fixed, an apply arms the gates and every commit is blocked (Codex
#        review on PR #769). Skipped under root (it reads a mode-0100 file).
chmod 0100 "$hg_deploy/personal-git-hook-dispatcher"
if [[ -r "$hg_deploy/personal-git-hook-dispatcher" ]]; then
  ok "test skipped: hook gates readiness with a non-executable gate and an unreadable dispatcher (this user reads a mode-0100 file)"
else
  hg_expect "wired + a non-executable gate + an unreadable dispatcher (0100) -> both named in the first action" -- \
    "[info] 1. ${hg_wired_incomplete#"[warn] "}" \
    "${hg_redeploy_steps}personal-public-safety-gate; not readable and executable by this user: personal-git-hook-dispatcher" "$hg_disarms_step" \
    ! "$hg_complete"
fi
# HG-3b) a searchable directory is not a deployed script, even with -x
#        (before #392 doctor counted one as deployed); core.hooksPath in its
#        absolute form is the managed directory too.
hg_setup 1 "${hg_all[@]}"
rm -f "$hg_deploy/personal-public-safety-gate"
mkdir "$hg_deploy/personal-public-safety-gate"
printf '[core]\n\thooksPath = %s\n' "$hg_shims" > "$hg_home/.gitconfig"
hg_expect "wired (absolute hooksPath) + a directory gate -> BLOCKED warning" -- \
  "[ok] global core.hooksPath -> managed shim directory" \
  "$hg_wired_incomplete" ! "$hg_complete"
# HG-3c) a directory at a shim path must not count as wired (searchable, so
#        -x alone would pass it), nor a shim without its execute bit; a
#        core.hooksPath that points elsewhere is warned, its value never shown.
hg_setup 1 "${hg_all[@]}"
rm -f "$hg_shims/pre-push"
mkdir "$hg_shims/pre-push"
chmod 644 "$hg_shims/post-merge"
hg_canary="canary-hookspath-5c2a"
printf '[core]\n\thooksPath = /elsewhere/%s/hooks\n' "$hg_canary" > "$hg_home/.gitconfig"
hg_expect "a directory shim, a non-executable shim and a foreign hooksPath -> each named" -- \
  "[warn] shim missing, not a regular file, or not executable: post-merge pre-push in $hg_shims" \
  "[warn] global core.hooksPath is empty or points somewhere else (value not shown); the managed gates are NOT on the commit path" \
  "$hg_complete" \
  ! "shims present, executable and managed" "$hg_canary" "shim overwritten"
# HG-3d) complete is the arming probe's condition, the owner-execute bit
#        (#719), with each script readable and executable by this user: a
#        dispatcher at 0500 (owner bits alone) is complete. Without the read
#        bit (0100) it still arms but cannot run (ruby cannot open it; Codex
#        review on PR #731): wired, commits are blocked; either way the fix
#        of owner and mode is the FIRST next action, before every chezmoi
#        apply any action names (the signing file's, the hooksPath's), so a
#        list run from the top fixes the deploy before it is armed; this is
#        checked across the whole --actions-only list, where the warns are
#        muted. A gate linked to a file of another user that has the owner
#        bit but that this user cannot execute (-x fails, not -r) is the
#        same split, wired and not wired. The linked file is never run.
#        Skipped where the host has no such file, and the read-bit cases
#        under root (root reads a mode-0100 file).
hg_unrunnable_wired() {
  printf '[warn] agent-tools deploy not readable and executable by the current user while the hooks are wired (apply arms on the owner-execute bit, which these carry): %s in %s — git commit is BLOCKED fail-closed until this user can run them (agent-tools sync as this user, or fix their owner and mode)' "$1" "$hg_deploy"
}
hg_unrunnable_unwired() {
  printf '[warn] agent-tools deploy not readable and executable by the current user (apply arms on the owner-execute bit, which these carry): %s in %s — chezmoi apply would arm the commit gates and every git commit then fail closed; make them readable and executable by this user first (agent-tools sync as this user, or fix their owner and mode)' "$1" "$hg_deploy"
}
# hg_fix_lines NAME [WHY] — set hg_fix_reason, hg_fix_ls and hg_fix_lsl to
# the fix-first action for the one script NAME and its two ls steps; WHY is
# what follows the dash (the sure "arms" unless given).
hg_fix_lines() {
  local why="${2:-chezmoi apply arms the commit gates on it (each carries the owner-execute bit), and every git commit then fails closed}"
  hg_fix_reason="agent-tools deploy this user cannot read and execute: $1 in $hg_deploy — $why: fix it before any chezmoi apply, the ones the next actions name included"
  hg_fix_ls="        \$ ls -l $(printf '%q' "$hg_deploy/$1")   # each file or link itself: owner and mode"
  hg_fix_lsl="        \$ ls -lL $(printf '%q' "$hg_deploy/$1")   # what a link points to"
}
hg_fix_how="        deploy them again as this user (agent-tools sync), or fix their owner and mode so that this user can read and execute each"
hg_fix_apply="        \$ chezmoi apply   # only after the agent-tools deploy is fixed (the git hook gates deploy action, listed before every apply; docs/git-hook-gates.md)"
# hg_fix_first_ok LABEL — a --actions-only run on personal in $hg_home (with
# the caller's PATH) lists the fix of hg_fix_lines as one action with its
# three steps in a row, the hooksPath action's apply waits for it, and every
# chezmoi apply step of the whole list comes after the fix (two at least:
# the signing file's and the hooksPath's). It ends with the count of the
# full report hg_expect just made.
hg_fix_first_ok() {
  local out rc=0 line fix_end applies apply_first
  out="$(env -i PATH="$PATH" HOME="$hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/doctor.sh" personal --actions-only 2>&1)" || rc=$?
  line="$(grep -E '^\[info\] [0-9]+\. ' <<< "$out" | grep -F -- ". $hg_fix_reason" || true)"
  # || true: with pipefail a grep that finds nothing would end the suite
  # under set -e instead of failing this case.
  fix_end="$(grep -nFx -- "$hg_fix_how" <<< "$out" | head -n 1 | cut -d: -f1 || true)"
  applies="$(grep -nF -- '        $ chezmoi apply' <<< "$out" | cut -d: -f1 | tr '\n' ' ' || true)"
  apply_first="$(grep -nF -- '        $ chezmoi apply' <<< "$out" | head -n 1 | cut -d: -f1 || true)"
  if [[ "$rc" -eq 0 && -n "$line" && "$line" != *$'\n'* ]] \
    && steps_consecutive "$out" "$line" "$hg_fix_ls" \
    && steps_consecutive "$out" "$hg_fix_ls" "$hg_fix_lsl" \
    && steps_consecutive "$out" "$hg_fix_lsl" "$hg_fix_how" \
    && grep -Fxq -- "$hg_fix_apply" <<< "$out" \
    && [[ -n "$fix_end" && -n "$apply_first" && "$apply_first" -gt "$fix_end" ]] \
    && [[ "$(wc -w <<< "$applies" | tr -d ' ')" -ge 2 && "${out##*$'\n'}" == "${hg_out##*$'\n'}" ]]; then
    ok "test passed: hook gates readiness under --actions-only, $1: the fix of owner and mode comes before every chezmoi apply in the list (applies on lines $applies, fix ending on line $fix_end)"
  else
    printf '%s\n' "${out:-<no output>}" >&2
    fail "test failed: under --actions-only, $1: the fix of owner and mode must come before every chezmoi apply in the list, and the hooksPath and signing actions must still name theirs (exit $rc; applies on lines ${applies:-none}, fix ending on line ${fix_end:-none})"
    status=1
  fi
}
hg_setup 1 "${hg_all[@]}"
chmod 0500 "$hg_deploy/personal-git-hook-dispatcher"
hg_expect "wired + a dispatcher with the owner bits alone (0500) -> complete" -- \
  "$hg_complete" ! "deploy INCOMPLETE" "not readable and executable by the current user" "agent-tools deploy this user cannot read and execute"
hg_setup 1 "${hg_all[@]}"
chmod 0100 "$hg_deploy/personal-git-hook-dispatcher"
if [[ -r "$hg_deploy/personal-git-hook-dispatcher" ]]; then
  ok "test skipped: hook gates readiness with an unreadable dispatcher (this user reads a mode-0100 file)"
else
  hg_fix_lines personal-git-hook-dispatcher
  hg_listed=1 hg_expect "wired + a dispatcher with the owner-execute bit but no read bit (0100) -> BLOCKED, not complete, and the fix comes first" -- \
    "$(hg_unrunnable_wired personal-git-hook-dispatcher)" "[warn] $hg_fix_reason" \
    ! "$hg_complete" "$hg_wired_incomplete" "$hg_both_incomplete"
  hg_setup 0 "${hg_all[@]}"
  chmod 0100 "$hg_deploy/personal-git-hook-dispatcher"
  hg_listed=1 hg_expect "not wired + an unreadable dispatcher (0100) -> apply would arm what cannot run, the fix is its own action and the hooksPath apply waits for it" -- \
    "$(hg_unrunnable_unwired personal-git-hook-dispatcher)" "[warn] $hg_fix_reason" "$hg_fix_ls" "$hg_fix_lsl" "$hg_fix_how" "$hg_fix_apply" \
    ! "$hg_complete" "$hg_both_incomplete" "after agent-tools has deployed the dispatcher"
  hg_fix_first_ok "not wired + an unreadable dispatcher (0100)"
  # A credential in ~/.npmrc is dealt with after that, and still before every
  # chezmoi step (Codex review on PR #778).
  printf '_authToken=secret-placeholder-value\n' > "$hg_home/.npmrc"
  hg_order="$(env -i PATH="$PATH" HOME="$hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/doctor.sh" personal --actions-only 2>&1 \
    | awk -v fix="$hg_fix_how" '$0 == fix { print "fix" } /^        edit .*npmrc: revoke/ { print "npmrc" } /^        [$] .*chezmoi / && !n++ { print "chezmoi" }' | tr '\n' ' ')" || true
  rm -f "$hg_home/.npmrc"
  if [[ "$hg_order" == "fix npmrc chezmoi " ]]; then
    ok "test passed: the repair of the gates, then a credential in ~/.npmrc, then the first chezmoi step"
  else
    fail "test failed: want the repair of the gates, then a credential in ~/.npmrc, then the first chezmoi step (got: $hg_order)"
    status=1
  fi
  #        Whether the hooks are wired not looked at (#767): neither line
  #        may take one of the two for granted.
  printf '[core\n' > "$hg_home/.gitconfig"
  hg_listed=1 hg_expect "a configuration git cannot read + an unreadable dispatcher (0100) -> neither wired nor not wired" -- \
    "[warn] agent-tools deploy not readable and executable by the current user: personal-git-hook-dispatcher in $hg_deploy — every git commit fails closed if it reaches the gates (not checked, see above), or once chezmoi apply arms them; make them readable and executable by this user first (agent-tools sync as this user, or fix their owner and mode)" \
    ! "$hg_complete" "$hg_both_incomplete" "$(hg_unrunnable_wired personal-git-hook-dispatcher)" "$(hg_unrunnable_unwired personal-git-hook-dispatcher)"
fi
if hg_other="$(other_owner_exec_file)"; then
  hg_fix_lines personal-ai-trailer-gate
  hg_setup 1 "${hg_all[@]}"
  rm -f "$hg_deploy/personal-ai-trailer-gate"
  ln -s "$hg_other" "$hg_deploy/personal-ai-trailer-gate"
  hg_listed=1 hg_expect "wired + a gate of another user this user cannot execute -> BLOCKED, not complete, and the fix comes first" -- \
    "$(hg_unrunnable_wired personal-ai-trailer-gate)" "[warn] $hg_fix_reason" \
    ! "$hg_complete" "$hg_wired_incomplete" "$hg_both_incomplete"
  hg_setup 0 "${hg_all[@]}"
  rm -f "$hg_deploy/personal-ai-trailer-gate"
  ln -s "$hg_other" "$hg_deploy/personal-ai-trailer-gate"
  hg_listed=1 hg_expect "not wired + a gate of another user this user cannot execute -> apply would arm what cannot run, the fix is its own action" -- \
    "$(hg_unrunnable_unwired personal-ai-trailer-gate)" "[warn] $hg_fix_reason" "$hg_fix_ls" "$hg_fix_lsl" "$hg_fix_how" "$hg_fix_apply" \
    ! "$hg_complete" "$hg_wired_incomplete" "$hg_both_incomplete"
  hg_fix_first_ok "not wired + a gate of another user this user cannot execute"
else
  item "skipped: hook gates readiness with a gate of another user (no file of another user with the owner-execute bit that this user cannot execute: root, or none on this host)"
fi
# HG-3e) the other split (Codex review on PR #731): a dispatcher of another
#        user at 0655 lacks the owner-execute bit the arming probe reads, yet
#        this user runs it through its group / other bit. Wired, commits run
#        the gates now and the next apply disarms them: never "BLOCKED".
#        Not wired, apply will not arm. A test cannot chown, so a PATH-front
#        stat answers 655 for the dispatcher alone (the file stays 0755 and
#        this user's, so -x holds); every other stat goes to the real one.
hg_fakestat="$fixture_home/hg-fakestat"
hg_real_stat="$(command -v stat)"
mkdir -p "$hg_fakestat"
# The answer for the dispatcher is read from the file "answer" next to it:
# a mode (655), "fail" (HG-3f: stdout but a failure, as a GNU stat given
# BSD's -f) or "junk" (HG-3f: exit 0 without an octal mode).
printf '655\n' > "$hg_fakestat/answer"
cat > "$hg_fakestat/stat" <<SH
#!/bin/sh
last=""
for arg in "\$@"; do last="\$arg"; done
if [ "\$last" = $(shell_single_quote "$hg_deploy/personal-git-hook-dispatcher") ]; then
  answer="\$(cat $(shell_single_quote "$hg_fakestat/answer"))"
  case "\$answer" in
    fail) echo "  File: x"; exit 1 ;;
    junk) echo "-rwxr-xr-x"; exit 0 ;;
    *) echo "\$answer"; exit 0 ;;
  esac
fi
exec $(shell_single_quote "$hg_real_stat") "\$@"
SH
chmod +x "$hg_fakestat/stat"
hg_setup 1 "${hg_all[@]}"
PATH="$hg_fakestat:$PATH" hg_expect "wired + a dispatcher without the owner-execute bit that this user runs -> the next apply disarms, not BLOCKED" -- \
  "[warn] agent-tools deploy runs for the current user, but the next chezmoi apply DISARMS the commit gates (it arms on the owner-execute bit, which these lack): personal-git-hook-dispatcher in $hg_deploy — commits run the gates until then; give them the owner-execute bit before the next apply (agent-tools sync as this user, or fix their owner and mode)" \
  "~[info] 1. agent-tools deploy runs for the current user, but the next chezmoi apply DISARMS" "${hg_redeploy_steps}personal-git-hook-dispatcher" "$hg_disarms_step" \
  ! "BLOCKED" "$hg_complete" "$hg_both_incomplete"
hg_setup 0 "${hg_all[@]}"
PATH="$hg_fakestat:$PATH" hg_expect "not wired + a dispatcher without the owner-execute bit that this user runs -> apply will not arm" -- \
  "[warn] agent-tools deploy runs for the current user, but chezmoi apply will NOT arm the commit gates (it arms on the owner-execute bit, which these lack): personal-git-hook-dispatcher in $hg_deploy — give them the owner-execute bit first (agent-tools sync as this user, or fix their owner and mode)" \
  "~[info] 1. agent-tools deploy runs for the current user, but chezmoi apply will NOT arm" "${hg_redeploy_steps}personal-git-hook-dispatcher" "$hg_stays_off_step" \
  ! "BLOCKED" "$hg_complete" "$hg_both_incomplete"
# HG-3f) a mode stat cannot read (it fails, or prints no octal mode) is
#        unknown, never "DISARMS" or "will NOT arm": chezmoi reads the mode
#        itself, so a GNU stat ahead of the system one says nothing about the
#        render (Codex review on PR #731). The file is 0755 and this user's,
#        so commits are not blocked, and no fix-first action is named. With
#        the dispatcher at 0100 as well, this user cannot run it and chezmoi
#        may arm, so the fix still comes first (the last case).
hg_unknown="[warn] whether chezmoi apply arms or keeps the commit gates is not checked: the owner-execute bit of: personal-git-hook-dispatcher in $hg_deploy could not be read (a directory on the way that cannot be entered, or a GNU stat ahead of the system one on PATH?)"
printf 'fail\n' > "$hg_fakestat/answer"
hg_setup 1 "${hg_all[@]}"
PATH="$hg_fakestat:$PATH" hg_expect "wired + a stat that fails on the dispatcher -> arming not checked, not DISARMS" -- \
  "$hg_unknown" \
  ! "DISARMS" "BLOCKED" "will NOT arm" "$hg_complete" "$hg_both_incomplete" "agent-tools deploy this user cannot read and execute"
printf 'junk\n' > "$hg_fakestat/answer"
hg_setup 0 "${hg_all[@]}"
PATH="$hg_fakestat:$PATH" hg_expect "not wired + a stat that prints no mode for the dispatcher -> arming not checked, not will NOT arm" -- \
  "$hg_unknown" \
  ! "DISARMS" "BLOCKED" "will NOT arm" "$hg_complete" "$hg_both_incomplete" "agent-tools deploy this user cannot read and execute"
# The mode unknown and the dispatcher at 0100 (this user cannot read it):
# chezmoi may well arm, so the fix still comes first, before every chezmoi
# apply in the list, with the arming named as not checked (Codex review on
# PR #731). Skipped under root (it reads a mode-0100 file).
printf 'fail\n' > "$hg_fakestat/answer"
hg_setup 0 "${hg_all[@]}"
chmod 0100 "$hg_deploy/personal-git-hook-dispatcher"
if [[ -r "$hg_deploy/personal-git-hook-dispatcher" ]]; then
  ok "test skipped: hook gates readiness with an unreadable dispatcher and a failing stat (this user reads a mode-0100 file)"
else
  hg_fix_lines personal-git-hook-dispatcher "whether chezmoi apply arms the commit gates on it is not checked (the owner-execute bit of: personal-git-hook-dispatcher could not be read), and if it does, every git commit fails closed"
  PATH="$hg_fakestat:$PATH" hg_expect "not wired + a failing stat and an unreadable dispatcher (0100) -> arming not checked, and the fix still comes first" -- \
    "$hg_unknown; this user cannot read and execute: personal-git-hook-dispatcher either" "[warn] $hg_fix_reason" "$hg_fix_ls" "$hg_fix_lsl" "$hg_fix_how" "$hg_fix_apply" \
    ! "DISARMS" "will NOT arm" "$hg_complete" "$hg_both_incomplete"
  PATH="$hg_fakestat:$PATH" hg_fix_first_ok "not wired + a failing stat and an unreadable dispatcher (0100)"
fi
rm -rf "$hg_fakestat"
# HG-4) nothing wired + the dispatcher alone -> both halves incomplete.
hg_setup 0 personal-git-hook-dispatcher
hg_expect "not wired + dispatcher only -> deploy and wiring both incomplete" -- \
  "[warn] shim missing, not a regular file, or not executable: ${hg_stages[*]} in $hg_shims" \
  "[warn] global core.hooksPath is not set (chezmoi apply arms it via the ~/.gitconfig include once the agent-tools deploy is complete)" \
  "$hg_both_incomplete" \
  "[info] 1. ${hg_both_incomplete#"[warn] "}" "${hg_redeploy_steps}personal-public-safety-gate personal-git-identity-gate personal-ai-trailer-gate" "$hg_stays_off_step" \
  ! "$hg_complete"
rm -rf "$hg_home"

# OCP) OpenCode plugins, OPENCODE_CONFIG and herdr's OpenCode view (#263).
#      Static checks only: doctor must never run OpenCode (even `opencode
#      debug config` writes its database), so a PATH-front fake opencode
#      records any invocation and every case asserts it stayed unused. Config
#      files carry a canary "secret" (an MCP header) that must never reach the
#      report. A fake herdr answers `integration status`. Own HOME;
#      OPENCODE_CONFIG is unset unless a case sets it. doctor stays exit 0.
#      XDG_DATA_HOME too (the init marker's log, OCP-i).
op_home="$fixture_home/op-home"
op_fakebin="$fixture_home/opfake"
op_cfg="$op_home/.config/opencode"
op_ran="$fixture_home/op-ran"
op_canary="canary-mcp-header-3e8b"
mkdir -p "$op_fakebin" "$op_cfg/plugins"
cat > "$op_fakebin/opencode" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$op_ran"
exit 0
SH
cat > "$op_fakebin/herdr" <<'SH'
#!/bin/sh
[ "$1" = integration ] && [ "$2" = status ] || exit 2
printf '%s\n' "claude: not installed (x)" "codex: not installed (y)" "opencode: not installed (z)"
SH
chmod +x "$op_fakebin/opencode" "$op_fakebin/herdr"
printf '// personal-agent-tools\n' > "$op_cfg/plugins/personal-agent-tools.js"
op_run() {
  env -u OPENCODE_CONFIG -u XDG_DATA_HOME HOME="$op_home" PATH="$op_fakebin:$PATH" "$@" "$SCRIPT_DIR/doctor.sh" personal 2>&1
}
# op_expect LABEL OUTPUT TEXT... — each TEXT is in OUTPUT (a substring: the
# "~" of expect_report, test-lib.sh), the canary is not, and doctor did not
# run opencode.
op_expect() {
  local label="$1" out="$2" texts=() line
  shift 2
  for line in "$@"; do
    texts+=("~$line")
  done
  if ! expect_report "$out" ${texts[@]+"${texts[@]}"} ! "$op_canary"; then
    fail "test failed: $label"
    status=1
    return
  fi
  if [[ -e "$op_ran" ]]; then
    fail "test failed: $label: doctor ran opencode ($(head -n 1 "$op_ran")) — it must stay static"
    status=1
    rm -f "$op_ran"
    return
  fi
  ok "test passed: $label"
}
op_ok_line="[ok] agent-tools plugin personal-agent-tools.js in the global plugins dir (OpenCode loads it at startup; its init is reported below)"
#     OCP-b) the same plugin also listed in a config's plugin key -> double
#            load warning; the config's other values never show.
printf '{"mcp":{"x":{"headers":{"Authorization":"%s"}}},"plugin":["file:///elsewhere/personal-agent-tools.js","some-npm-plugin@1"]}\n' "$op_canary" > "$op_cfg/opencode.local.json"
if op_out="$(op_run OPENCODE_CONFIG="$op_cfg/opencode.local.json")"; then
  op_expect "a plugin also listed in the active config's plugin key is a double-load warning" "$op_out" \
    "[warn] agent-tools plugin personal-agent-tools is also listed in an OpenCode config's plugin key — OpenCode loads it twice"
else
  doctor_exit_fail "OpenCode plugin listed in config" "$?" "$op_out"
fi
#     OCP-b2) the same listing in opencode.local.json while OPENCODE_CONFIG
#             does not point at it: OpenCode does not read that file here, so
#             it is a note, never a double-load warning. ~/.zshrc.local does
#             not exist yet (OCP-g writes it), so this run is also the case of
#             a local config with OPENCODE_CONFIG unset and no export
#             anywhere -> an action (that check never reads the file).
if op_out="$(op_run)"; then
  op_expect "a listing in an opencode.local.json that is not read here is only a note; that local config with OPENCODE_CONFIG unset (no export anywhere) is an action" "$op_out" \
    "$op_ok_line" \
    "[info] - personal-agent-tools is also listed in opencode.local.json's plugin key, which OpenCode reads only when OPENCODE_CONFIG points at it" \
    "[warn] opencode.local.json exists but OPENCODE_CONFIG is not set — OpenCode ignores the local provider / model / mcp config"
  if grep -Fq "loads it twice" <<< "$op_out"; then
    fail "test failed: an inactive opencode.local.json listing was reported as a double load"
    status=1
  fi
else
  doctor_exit_fail "OpenCode inactive local listing" "$?" "$op_out"
fi
#     OCP-c) names are compared literally, neither as regexes nor as glob
#            patterns: personal-a.b.js and personal-a?b.js on disk do not
#            match personal-a-b.js in the config.
printf '//\n' > "$op_cfg/plugins/personal-a.b.js"
printf '//\n' > "$op_cfg/plugins/personal-a?b.js"
printf '{"plugin":["personal-a-b.js"]}\n' > "$op_cfg/opencode.local.json"
if op_out="$(op_run OPENCODE_CONFIG="$op_cfg/opencode.local.json")"; then
  op_expect "plugin names are matched literally (no regex or glob false positive)" "$op_out" \
    "[ok] agent-tools plugin personal-a.b.js in the global plugins dir" \
    "[ok] agent-tools plugin personal-a?b.js in the global plugins dir"
  if grep -Fq "is also listed in" <<< "$op_out"; then
    fail "test failed: personal-a.b.js or personal-a?b.js was matched against personal-a-b.js"
    status=1
  fi
else
  doctor_exit_fail "OpenCode literal names" "$?" "$op_out"
fi
rm -f "$op_cfg/plugins/personal-a.b.js" "$op_cfg/plugins/personal-a?b.js"
#     OCP-d) a config that is not JSON -> that check is reported as not done,
#            never guessed, never printed.
printf '{ "mcp": "%s", broken\n' "$op_canary" > "$op_cfg/opencode.local.json"
if op_out="$(op_run)"; then
  op_expect "an unreadable config reports the double-load check as not done" "$op_out" \
    "[info] - the plugin key of $op_cfg/opencode.local.json could not be read (not JSON?); double loading via config not checked (contents never shown)" \
    "$op_ok_line"
else
  doctor_exit_fail "OpenCode unreadable config" "$?" "$op_out"
fi
#     OCP-d2) the same broken file as the ACTIVE config (OPENCODE_CONFIG points
#             at it) -> the active branch also reports "not checked".
if op_out="$(op_run OPENCODE_CONFIG="$op_cfg/opencode.local.json")"; then
  op_expect "an unreadable active config reports the double-load check as not done" "$op_out" \
    "[info] - the plugin key of $op_cfg/opencode.local.json could not be read (not JSON?); double loading via config not checked (contents never shown)" \
    "$op_ok_line"
else
  doctor_exit_fail "OpenCode unreadable active config" "$?" "$op_out"
fi
rm -f "$op_cfg/opencode.local.json"
#     OCP-e) no agent-tools plugin -> neutral item.
mv "$op_cfg/plugins/personal-agent-tools.js" "$op_cfg/personal-agent-tools.js.off"
if op_out="$(op_run)"; then
  op_expect "no agent-tools plugin is neutral" "$op_out" \
    "[info] - no agent-tools plugin in ~/.config/opencode/plugins (agent-tools sync deploys personal-*.js there)"
else
  doctor_exit_fail "OpenCode no plugin" "$?" "$op_out"
fi
mv "$op_cfg/personal-agent-tools.js.off" "$op_cfg/plugins/personal-agent-tools.js"
#     OCP-f) extra copies that OpenCode may load twice (.ts next to .js,
#            singular plugin/ dir) -> one warning each. No config file is
#            here, and plugins/personal-agent-tools.js itself still gets the
#            ok line next to the copies (the baseline without a config, which
#            used to be a run of its own).
mkdir -p "$op_cfg/plugin"
printf '//\n' > "$op_cfg/plugins/personal-agent-tools.ts"
printf '//\n' > "$op_cfg/plugin/personal-agent-tools.js"
if op_out="$(op_run)"; then
  op_expect "extra plugin copies are warned; the plugin itself is still ok (no config)" "$op_out" \
    "[warn] agent-tools plugin copy that OpenCode may load twice: $op_cfg/plugins/personal-agent-tools.ts" \
    "[warn] agent-tools plugin copy that OpenCode may load twice: $op_cfg/plugin/personal-agent-tools.js" \
    "$op_ok_line"
else
  doctor_exit_fail "OpenCode extra copies" "$?" "$op_out"
fi
rm -rf "$op_cfg/plugin" "$op_cfg/plugins/personal-agent-tools.ts"
#     OCP-g) OPENCODE_CONFIG against a present opencode.local.json (unset
#            with no export anywhere -> the action, seen in OCP-b2's run).
printf '{}\n' > "$op_cfg/opencode.local.json"
printf 'export OPENCODE_CONFIG="$HOME/.config/opencode/opencode.local.json"\n' > "$op_home/.zshrc.local"
# This run also shows herdr's view of its OpenCode integration, on the
# fixture a run of its own had (other.json is not there yet, but it is not
# read while OPENCODE_CONFIG is unset): a neutral item that leaves
# installing to the user, never an action.
if op_out="$(op_run)"; then
  op_expect "an export in ~/.zshrc.local that this shell did not load is neutral; herdr's OpenCode integration state is shown as herdr's view" "$op_out" \
    "[info] - OPENCODE_CONFIG is exported in ~/.zshrc.local but not set in this shell" \
    "[info] - herdr's own view: opencode integration not installed"
  if grep -Fq "\$ herdr integration install opencode" <<< "$op_out"; then
    fail "test failed: herdr's OpenCode integration must not become an action"
    status=1
  fi
else
  doctor_exit_fail "OPENCODE_CONFIG exported elsewhere" "$?" "$op_out"
fi
if op_out="$(op_run OPENCODE_CONFIG="$op_cfg/opencode.local.json")"; then
  op_expect "OPENCODE_CONFIG pointing at opencode.local.json is ok" "$op_out" \
    "[ok] OPENCODE_CONFIG -> opencode.local.json (local provider / model / mcp config is read)"
else
  doctor_exit_fail "OPENCODE_CONFIG ok" "$?" "$op_out"
fi
printf '{}\n' > "$op_home/other.json"
if op_out="$(op_run OPENCODE_CONFIG="$op_home/other.json")"; then
  op_expect "OPENCODE_CONFIG pointing elsewhere is warned" "$op_out" \
    "[warn] OPENCODE_CONFIG points to a different file than opencode.local.json — that local config is not read"
else
  doctor_exit_fail "OPENCODE_CONFIG elsewhere" "$?" "$op_out"
fi
if op_out="$(op_run OPENCODE_CONFIG="$op_home/missing.json")"; then
  op_expect "OPENCODE_CONFIG pointing at a missing file is warned" "$op_out" \
    "[warn] OPENCODE_CONFIG points to a file that does not exist — OpenCode reads no local config"
else
  doctor_exit_fail "OPENCODE_CONFIG missing file" "$?" "$op_out"
fi
#     OCP-i) the init marker of personal-agent-tools (#311, agent-tools#343):
#            doctor reads OpenCode's existing log (never runs OpenCode) and
#            calls the init confirmed only when the newest marker line's
#            build_id equals the deployed file's marker; everything else is a
#            neutral "not confirmed" with a reason. Log lines carry the canary
#            in other fields and messages, so a line printed into the report
#            fails the case. The three end-to-end cases (OCP-i0) are doctor
#            runs with exactly one init line each; every other case runs the
#            reporter alone, extracted from doctor.sh: its whole output must
#            be the expected line (so no log line, no canary) and OpenCode is
#            never started.
op_log="$op_home/.local/share/opencode/log/opencode.log"
op_hex_a="$(printf '%064d' 0 | tr 0 a)"
op_hex_b="$(printf '%064d' 0 | tr 0 b)"
op_init="agent-tools plugin personal-agent-tools init"
op_deployed="deployed build_id sha256:$op_hex_a"
op_confirmed="[ok] $op_init confirmed by OpenCode's log (build_id sha256:$op_hex_a: some start of this build got through init, not necessarily the latest)"
op_no_marker="[info] - $op_init not confirmed: no init marker in OpenCode's log (not started since the plugin began logging it, started with --pure or a log level above INFO, a rotated log, or an init that threw; $op_deployed)"
op_not_v1="[info] - $op_init not confirmed: the newest init marker is not in the v=1 form this doctor reads ($op_deployed)"
op_no_log="[info] - $op_init not confirmed: no OpenCode log yet (not started here; $op_deployed)"
op_relative_xdg="[info] - $op_init not confirmed: XDG_DATA_HOME is a relative path here, so where OpenCode logs depends on the directory it starts in ($op_deployed)"
# op_line MESSAGE [quoted|bare] — one OpenCode 1.18.30 log line around MESSAGE.
op_line() {
  if [[ "${2:-quoted}" == quoted ]]; then
    printf 'timestamp=2026-10-05T00:00:00.000Z level=INFO run=%s message="%s"\n' "$op_canary" "$1"
  else
    printf 'timestamp=2026-10-05T00:00:00.000Z level=INFO run=%s message=%s\n' "$op_canary" "$1"
  fi
}
op_marker() {
  printf 'agent-tools:plugin-init v=1 name=personal-agent-tools build_id=%s' "$1"
}
# op_log_write LINE... — the log's whole content: an unrelated line first.
op_log_write() {
  mkdir -p "$(dirname "$op_log")"
  { op_line "service=x $op_canary unrelated"; printf '%s\n' "$@"; } > "$op_log"
}
# op_init_case LABEL EXPECTED_LINE [VAR=value...] — one run: EXPECTED_LINE is
# the one and only init line, nothing leaks, OpenCode stays unrun.
op_init_case() {
  local label="$1" expected="$2" out rc=0
  shift 2
  out="$(op_run "$@")" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    doctor_exit_fail "OpenCode init: $label" "$rc" "$out"
    return
  fi
  op_init_check "$label" "$expected" "$out"
}
# op_init_check LABEL EXPECTED_LINE OUTPUT — the checks of op_init_case on a
# doctor output already in hand.
op_init_check() {
  local label="$1" expected="$2" out="$3" count
  count="$(grep -c -F -- "$op_init" <<< "$out" || true)"
  if ! grep -Fxq -- "$expected" <<< "$out" || [[ "$count" != 1 ]]; then
    printf '%s\n' "$out" | grep -F -- "$op_init" >&2 || true
    fail "test failed: OpenCode init: $label (expected exactly: $expected)"
    status=1
    return
  fi
  op_expect "OpenCode init: $label" "$out" "$expected"
}
op_not_marker="[info] - $op_init not confirmed: the deployed file's line 1 is not agent-tools' marker for this plugin with a sha256 build_id (agent-tools' doctor checks its marker)"
op_plugin_file() {
  printf '%s\n// personal-agent-tools\n' "$1" > "$op_cfg/plugins/personal-agent-tools.js"
}
op_marker_line() {
  printf '/* agent-tools:managed v=1 repo=agent-tools name=%s target=%s artifact_kind=plugin source=shared/plugins/personal-agent-tools.js build_id=sha256:%s */' "$1" "$2" "$op_hex_a"
}
#     OCP-i0) end to end: doctor hands the deployed file to the reporter and
#             prints its line, from the default log and from the log under
#             its own XDG_DATA_HOME, and a relative XDG_DATA_HOME reaches the
#             reporter as it is.
op_plugin_file "$(op_marker_line personal-agent-tools opencode)"
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")"
op_init_case "doctor reports the confirmed init (end to end, the default log)" "$op_confirmed"
# The default log names another build, so only the log under doctor's own
# XDG_DATA_HOME can confirm: doctor passes its environment through.
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_b")")"
mkdir -p "$op_home/xdg-e2e/opencode/log"
op_line "$(op_marker "sha256:$op_hex_a")" > "$op_home/xdg-e2e/opencode/log/opencode.log"
op_init_case "doctor reports the confirmed init (end to end, the log under XDG_DATA_HOME)" "$op_confirmed" XDG_DATA_HOME="$op_home/xdg-e2e"
rm -rf "$op_home/xdg-e2e"
# Made absolute on the way, the relative value would point at no log; dropped,
# the default log's other build would show.
op_init_case "doctor passes a relative XDG_DATA_HOME through (end to end) -> not confirmed" "$op_relative_xdg" XDG_DATA_HOME=rel/data
printf '// personal-agent-tools\n' > "$op_cfg/plugins/personal-agent-tools.js"
# From here on the reporter alone, the way CL-U runs the matcher: the
# function is extracted from doctor.sh, and op_init_case is redefined to
# call it in a bash of its own.
op_fn="$(sed -n '/^  opencode_plugin_init_report() {/,/^  }$/p' "$SCRIPT_DIR/doctor.sh")"
if [[ -z "$op_fn" || "$(printf '%s\n' "$op_fn" | tail -n 1)" != "  }" ]]; then
  fail "test failed: opencode_plugin_init_report not found in doctor.sh"
  status=1
fi
# op_init_case LABEL EXPECTED_LINE [VAR=value...] — the reporter on the
# deployed file, with the fake opencode first on PATH: it exits 0, its whole
# output is EXPECTED_LINE (nothing else, so no log line and no canary) and
# OpenCode stays unrun.
op_init_case() {
  local label="$1" expected="$2" out rc=0
  shift 2
  out="$(env -u XDG_DATA_HOME HOME="$op_home" PATH="$op_fakebin:$PATH" "$@" bash -c 'set -euo pipefail; source "$1"; eval "$2"; opencode_plugin_init_report "$3"' \
    _ "$SCRIPT_DIR/lib-policy.sh" "$op_fn" "$op_cfg/plugins/personal-agent-tools.js" 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 && "$out" == "$expected" && ! -e "$op_ran" ]]; then
    ok "test passed: OpenCode init: $label"
  else
    printf 'rc=%s\n%s\n' "$rc" "$out" >&2
    [[ ! -e "$op_ran" ]] || { printf 'ran opencode: %s\n' "$(head -n 1 "$op_ran")" >&2; rm -f "$op_ran"; }
    fail "test failed: OpenCode init: $label (expected exactly: $expected)"
    status=1
  fi
}
#     OCP-i1) line 1 is not agent-tools' marker for this plugin -> no build_id
#             to compare: no marker (the fixture so far), a plain comment that
#             merely carries a build_id, another plugin's marker, a marker for
#             another target (Codex review R1, PR #325). A matching log line is
#             in place, so a lax marker check would turn into "confirmed".
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")"
op_init_case "deployed file without a marker -> not confirmed" "$op_not_marker"
op_plugin_file "// build_id=sha256:$op_hex_a"
op_init_case "a plain comment carrying a build_id is no marker -> not confirmed" "$op_not_marker"
op_plugin_file "$(op_marker_line personal-other opencode)"
op_init_case "another plugin's marker -> not confirmed" "$op_not_marker"
op_plugin_file "$(op_marker_line personal-agent-tools claude-code)"
op_init_case "a marker for another target -> not confirmed" "$op_not_marker"
op_plugin_file "$(op_marker_line personal-agent-tools opencode)"
rm -rf "$op_home/.local/share/opencode"
#     OCP-i2) no log at all -> not started.
op_init_case "no OpenCode log -> not confirmed (not started)" "$op_no_log"
#     OCP-i3) a log without the marker.
op_log_write
op_init_case "log without the marker -> not confirmed" "$op_no_marker"
#     OCP-i4) the newest marker matches, quoted (as 1.18.30 writes it) or bare.
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")"
op_init_case "quoted marker with the deployed build_id -> confirmed" "$op_confirmed"
# A message with spaces is always quoted in OpenCode's key=value line, so an
# unquoted one is not the plugin's marker line.
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")" bare)"
op_init_case "unquoted marker text -> no marker" "$op_no_marker"
#     OCP-i5) only the newest marker counts, whichever way round.
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")" "$(op_line "$(op_marker "sha256:$op_hex_b")")"
op_init_case "newest marker from another build -> not confirmed, naming both" \
  "[info] - $op_init not confirmed: the newest init marker is from build_id sha256:$op_hex_b, not the deployed sha256:$op_hex_a (OpenCode not started since the last sync, or a process still on the old build)"
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_b")")" "$(op_line "$(op_marker "sha256:$op_hex_a")")"
op_init_case "an older marker from another build, newest matches -> confirmed" "$op_confirmed"
#     OCP-i6) build_id unknown.
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")" "$(op_line "$(op_marker unknown)")"
op_init_case "newest marker with build_id unknown -> not confirmed" \
  "[info] - $op_init not confirmed: the newest init marker carries build_id unknown (the plugin could not read its own marker; $op_deployed)"
#     OCP-i7) lines outside the v=1 form, each newest after a matching one: a
#             newer version, an extra token, 65 hex digits, uppercase hex.
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")" \
  "$(op_line "agent-tools:plugin-init v=2 name=personal-agent-tools build_id=sha256:$op_hex_a")"
op_init_case "newest marker in v=2 -> not confirmed" "$op_not_v1"
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")" "$(op_line "$(op_marker "sha256:$op_hex_a") extra")"
op_init_case "newest marker with an extra token -> not confirmed" "$op_not_v1"
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")" "$(op_line "$(op_marker "sha256:${op_hex_a}a")")"
op_init_case "newest marker with 65 hex digits -> not confirmed" "$op_not_v1"
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")" "$(op_line "$(op_marker "sha256:$(printf '%064d' 0 | tr 0 A)")")"
op_init_case "newest marker with uppercase hex -> not confirmed" "$op_not_v1"
#     OCP-i8) marker text that does not open the message, or names another
#             plugin, is no marker at all.
op_log_write "$(op_line "grep $(op_marker "sha256:$op_hex_a")")" \
  "$(op_line "agent-tools:plugin-init v=1 name=personal-agent-tools-x build_id=sha256:$op_hex_a")"
op_init_case "marker text inside another message, or another plugin's marker -> no marker" "$op_no_marker"
#             ... and a message that only quotes the marker after other text,
#             even with its own quote, is not the marker: the line's first
#             message field decides (Codex review R1, PR #325).
op_log_write "$(op_line "copied message=\"$(op_marker "sha256:$op_hex_a")\" extra")"
op_init_case "a quoted marker inside another message -> no marker" "$op_no_marker"
#             ... nor does such a later line hide an earlier real marker: the
#             newest line is picked by its first message field too (Codex
#             review R2, PR #325).
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")" \
  "$(op_line "copied message=\"$(op_marker "sha256:$op_hex_b")\" extra")"
op_init_case "a real marker, then a line quoting another marker -> confirmed" "$op_confirmed"
#     OCP-i9) XDG_DATA_HOME moves the log: absolute -> read there; empty -> the
#             default; relative -> not confirmed (it depends on OpenCode's cwd).
op_log_write
mkdir -p "$op_home/xdg-data/opencode/log"
op_line "$(op_marker "sha256:$op_hex_a")" > "$op_home/xdg-data/opencode/log/opencode.log"
op_init_case "absolute XDG_DATA_HOME -> the log there" "$op_confirmed" XDG_DATA_HOME="$op_home/xdg-data/"
op_log_write "$(op_line "$(op_marker "sha256:$op_hex_a")")"
op_init_case "empty XDG_DATA_HOME -> the default log" "$op_confirmed" XDG_DATA_HOME=
op_init_case "absolute XDG_DATA_HOME without a log -> not started" "$op_no_log" XDG_DATA_HOME="$op_home/xdg-none"
op_init_case "relative XDG_DATA_HOME -> not confirmed" "$op_relative_xdg" XDG_DATA_HOME=rel/data
#     OCP-i10) a log that is not a regular file (a FIFO would block a read:
#              Codex review R1, PR #325) or cannot be read (skipped where
#              permissions do not bind, e.g. as root).
#              The FIFO case runs the reporter in the background with a
#              deadline of 30s: should it read the FIFO, it would block for
#              good, so it is killed (with what it started) and the case fails
#              instead of hanging the suite (Codex review R2, PR #325). Its
#              result reaches the suite's status through its output.
mv "$op_log" "$op_log.keep"
mkfifo "$op_log"
op_init_case "a FIFO in place of the log -> not confirmed, no hang" \
  "[info] - $op_init not confirmed: OpenCode's log is not a regular file ($op_deployed)" > "$fixture_home/op-fifo.out" 2>&1 &
op_fifo_pid=$!
op_fifo_waited=0
while kill -0 "$op_fifo_pid" 2>/dev/null && [[ "$op_fifo_waited" -lt 30 ]]; do
  sleep 1
  op_fifo_waited=$((op_fifo_waited + 1))
done
if kill -0 "$op_fifo_pid" 2>/dev/null; then
  kill_tree "$op_fifo_pid"
  wait "$op_fifo_pid" 2>/dev/null || true
  fail "test failed: OpenCode init: a FIFO in place of the log hung the reporter (killed after 30s)"
  status=1
else
  wait "$op_fifo_pid" || true
  cat "$fixture_home/op-fifo.out"
  grep -q '^\[ok\] test passed' "$fixture_home/op-fifo.out" || status=1
fi
rm -f "$op_log" "$fixture_home/op-fifo.out"
mv "$op_log.keep" "$op_log"
chmod 000 "$op_log"
if [[ ! -r "$op_log" ]]; then
  op_init_case "unreadable log -> not confirmed" \
    "[info] - $op_init not confirmed: OpenCode's log could not be read ($op_deployed)"
fi
chmod 644 "$op_log"
rm -rf "$op_home/.local/share/opencode" "$op_home/xdg-data"
rm -rf "$op_home" "$op_fakebin" "$op_ran"

# NA) next-actions summary (#227): every warning reported through `action`
#     is repeated once, numbered, at the end of the run with its steps, and
#     `--actions-only` prints just that list. doctor stays exit 0 (report-
#     only) and writes no file. Fixture: a fresh empty HOME with the
#     committed repo (personal) and a fake chezmoi on PATH whose status
#     reports two drifted targets — it always yields a few actions (identity
#     files, the two drift lines, ...); the assertions are structural
#     (count = numbered lines, each with >= 1 step line, the same list in
#     both modes), so they do not pin which host-side warnings a given
#     environment produces. The fake keeps the drift section the same with
#     or without a host chezmoi (the not-initialized / not-found skips are
#     DRIFT-B's).
na_home="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-doctor-na.XXXXXX")"
mkdir -p "$na_home/src/personal"
na_fakebin="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-doctor-na-fake.XXXXXX")"
cat > "$na_fakebin/chezmoi" <<'SH'
#!/bin/sh
case "$1" in
  --version) echo "chezmoi version v0.0.0-fake" ;;
  data) echo '{"profile":"personal"}' ;;
  status) printf '%s\n' " M .gitconfig" "MM .zshrc" ;;
  *) exit 0 ;;
esac
SH
chmod +x "$na_fakebin/chezmoi"
#     NA-a) full run: summary section is last, count matches, steps present.
if na_out="$(HOME="$na_home" PATH="$na_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  na_count="$(printf '%s\n' "$na_out" | sed -n 's/^\[info\] == next actions (\([0-9][0-9]*\)) ==$/\1/p')"
  na_numbered="$(printf '%s\n' "$na_out" | grep -c -E '^\[info\] [0-9]+\. ')"
  na_steps="$(printf '%s\n' "$na_out" | grep -c -E '^        [^ ]')"
  na_last_section="$(printf '%s\n' "$na_out" | grep -E '^\[info\] == ' | tail -n 1)"
  # Every numbered reason must also be an inline [warn] line, in the SAME
  # relative order (the summary is the warn stream filtered to actions —
  # a dropped or reordered action would break the monotonic index walk). The
  # deploy of the commit gates is the exception: it is listed first (#763).
  na_order_ok=1
  na_prev=0
  while IFS= read -r na_reason; do
    [[ -n "$na_reason" ]] || continue
    na_idx="$(printf '%s\n' "$na_out" | grep -n -F -x -- "[warn] $na_reason" | head -n 1 | cut -d: -f1)"
    if [[ -z "$na_idx" || "$na_idx" -le "$na_prev" ]]; then
      na_order_ok=0
      break
    fi
    [[ "$na_reason" != "agent-tools deploy "* ]] || continue
    na_prev="$na_idx"
  done <<< "$(printf '%s\n' "$na_out" | sed -n 's/^\[info\] [0-9][0-9]*\. //p')"
  # The rest of the [warn] lines have no step, and the summary ends with
  # their number (#763): a warning printed past the counter (from a
  # subshell, say) would make the two differ.
  na_warns="$(sed '/^\[info\] == next actions (/,$d' <<< "$na_out" | grep -c '^\[warn\] ' || true)"
  na_unlisted="[warn] warnings with no step in this list: $((na_warns - ${na_count:-0})) (their [warn] lines are in the report without --actions-only)"
  # The deterministic actions of this fixture carry exact step lines: the
  # identity file (prose step) and the two herdr bodies (command steps).
  na_identity_step="        create $na_home/.config/git/personal.gitconfig with the [user] name/email for the personal context (local-only, never managed; docs/git-identity.md) — commits under $na_home/src/personal are refused until then, except in a repo whose own config sets both"
  if [[ -n "$na_count" && "$na_count" -gt 0 && "$na_count" == "$na_numbered" && "$na_steps" -ge "$na_count" \
    && "$na_last_section" == "[info] == next actions ($na_count) ==" && "$na_order_ok" == 1 ]] \
    && [[ "$na_warns" -gt "$na_count" && "${na_out##*$'\n'}" == "$na_unlisted" ]] \
    && grep -Eq "^\[info\] [0-9]+\. project root exists but identity file missing: $na_home/.config/git/personal.gitconfig" <<< "$na_out" \
    && grep -F -x -q -- "$na_identity_step" <<< "$na_out" \
    && grep -F -x -q -- '        $ herdr integration install claude' <<< "$na_out" \
    && grep -F -x -q -- '        $ herdr integration install codex' <<< "$na_out"; then
    ok "test passed: next-actions summary closes the report with $na_count numbered actions in warn order, each with its exact step line"
  else
    printf '%s\n' "$na_out" >&2
    fail "test failed: next-actions summary malformed (count=$na_count numbered=$na_numbered steps=$na_steps order_ok=$na_order_ok last=$na_last_section warns=$na_warns)"
    status=1
  fi
else
  printf '%s\n' "$na_out" >&2
  fail "test failed: doctor must stay exit 0 (next actions, full run)"
  status=1
fi
#     NA-b) --actions-only: only the summary (plus nothing else) and the
#           same numbered list as the full run. (doctor itself writes no
#           file; the tools it probes — npm, brew — keep their own caches
#           under HOME, so "no file written" is not asserted on a fixture.)
if na_only="$(HOME="$na_home" PATH="$na_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" personal --actions-only 2>&1)"; then
  na_full_list="$(printf '%s\n' "$na_out" | sed -n '/^\[info\] == next actions (/,$p')"
  if [[ "$na_only" == "$na_full_list" ]] \
    && [[ "$(grep -E '^\[(ok|warn)\]' <<< "$na_only")" == "$na_unlisted" ]] \
    && ! grep -q -E '^\[info\] (- |== [^n])' <<< "$na_only"; then
    ok "test passed: --actions-only prints exactly the summary of the full run (no other report lines)"
  else
    printf '%s\n' "$na_only" >&2
    fail "test failed: --actions-only output differs from the full run's summary or leaked other lines"
    status=1
  fi
  #     NA-b2) drift step path: a chezmoi status line with a single-column
  #            status (" M x") must yield "~/x", not "~/M x" (the path
  #            starts after the fixed two status columns + space).
  if grep -F -q -- "        \$ chezmoi diff $na_home/.gitconfig   #" <<< "$na_only" \
    && grep -F -q -- "        \$ chezmoi diff $na_home/.zshrc   #" <<< "$na_only" \
    && ! grep -F -q -- "/M .gitconfig" <<< "$na_only"; then
    ok "test passed: drift steps point at the path after the two status columns (' M x' -> ~/x)"
  else
    printf '%s\n' "$na_only" >&2
    fail "test failed: drift step path extraction wrong"
    status=1
  fi
else
  printf '%s\n' "$na_only" >&2
  fail "test failed: doctor must stay exit 0 (--actions-only)"
  status=1
fi
#     NA-c) any unknown dash-word is a usage error (exit 2, no report), so a
#           typo never silently runs the full report as personal — including
#           short ones: `-h` would otherwise reach the validator's help
#           branch and the report would run against a profile named "-h"
#           (Codex review, PR #228).
for na_opt in --actions-onyl -h -x; do
  if na_bad="$(HOME="$na_home" "$SCRIPT_DIR/doctor.sh" --actions-only "$na_opt" 2>&1)"; then
    fail "test failed: unknown option $na_opt must not run doctor"
    status=1
  elif [[ $? -eq 2 ]] && grep -Fq "unknown option: $na_opt" <<< "$na_bad" && ! grep -Fq "== policy ==" <<< "$na_bad" && ! grep -Fq "next actions" <<< "$na_bad"; then
    ok "test passed: unknown option $na_opt -> usage error (exit 2) without running the report"
  else
    printf '%s\n' "$na_bad" >&2
    fail "test failed: unknown option $na_opt handling wrong"
    status=1
  fi
done
#     NA-c2) a second profile is a usage error too (exit 2, no report),
#            whichever side of --actions-only it sits: before #329 the last
#            one silently won, so `doctor.sh work personal` reported
#            personal as if it were the requested profile.
for na_args in "work personal" "work --actions-only personal"; do
  na_rc=0
  # shellcheck disable=SC2086 # split on purpose: each case is a word list
  na_bad="$(HOME="$na_home" "$SCRIPT_DIR/doctor.sh" $na_args 2>&1)" || na_rc=$?
  if [[ "$na_rc" -eq 2 ]] && grep -Fq "too many arguments (usage: doctor.sh [PROFILE] [--actions-only])" <<< "$na_bad" \
    && ! grep -Fq "doctor profile:" <<< "$na_bad" && ! grep -Fq "next actions" <<< "$na_bad"; then
    ok "test passed: a second profile ($na_args) -> usage error (exit 2) without running the report"
  else
    printf 'rc=%s\n%s\n' "$na_rc" "$na_bad" >&2
    fail "test failed: a second profile ($na_args) must be rejected with exit 2 and no report"
    status=1
  fi
done
#     NA-d) helper-level exact pins (deterministic, no host state): zero
#           actions -> "none"; then two actions where the steps carry a
#           printf directive (%), a leading dash and a shell-quoted path
#           with a space — the summary must print them verbatim, in order,
#           with the [warn] lines emitted first (Codex review, PR #228).
na_zero="$(bash -c 'set -euo pipefail; source "$1"; report_actions' _ "$SCRIPT_DIR/lib-policy.sh" 2>&1)"
if [[ "$na_zero" == $'[info] == next actions (0) ==\n[ok] next actions: none' ]]; then
  ok "test passed: zero actions -> 'next actions: none'"
else
  printf '%s\n' "$na_zero" >&2
  fail "test failed: zero-actions summary wrong"
  status=1
fi
na_two="$(bash -c 'set -euo pipefail; source "$1"
action "first reason 100%" "\$ step one" "-n second step"
action "second reason" "\$ rm -i $(printf "%q" "/tmp/a b/c")"
report_actions' _ "$SCRIPT_DIR/lib-policy.sh" 2>&1)"
na_two_expected="$(cat <<'TXT'
[warn] first reason 100%
[warn] second reason
[info] == next actions (2) ==
[info] 1. first reason 100%
        $ step one
        -n second step
[info] 2. second reason
        $ rm -i /tmp/a\ b/c
TXT
)"
if [[ "$na_two" == "$na_two_expected" ]]; then
  ok "test passed: action/report_actions print reasons and multi-line steps verbatim (%, leading dash, quoted path) in order"
else
  diff <(printf '%s\n' "$na_two_expected") <(printf '%s\n' "$na_two") >&2 || true
  fail "test failed: helper-level next-actions output differs from the expected block"
  status=1
fi
#     NA-d0) what the list leaves out is counted, muted or not: a plain
#            warning is, an action or a warn_listed is not; "none" is not
#            said while one is left (#763). action_first goes ahead of the
#            actions before it.
na_left="$(bash -c 'set -euo pipefail; source "$1"
warn "plain one"
warn_listed "listed elsewhere"
report_actions
action "later" "\$ step two"
action_first "sooner" "\$ step one"
POLICY_REPORT_QUIET=1
warn "plain two"
report_actions' _ "$SCRIPT_DIR/lib-policy.sh" 2>&1)"
na_left_expected="$(cat <<'TXT'
[warn] plain one
[warn] listed elsewhere
[info] == next actions (0) ==
[warn] warnings with no step in this list: 1 (their [warn] lines are in the report without --actions-only)
[warn] later
[warn] sooner
[info] == next actions (2) ==
[info] 1. sooner
        $ step one
[info] 2. later
        $ step two
[warn] warnings with no step in this list: 2 (their [warn] lines are in the report without --actions-only)
TXT
)"
if [[ "$na_left" == "$na_left_expected" ]]; then
  ok "test passed: the summary ends with the number of warnings it has no step for, and action_first is listed first"
else
  diff <(printf '%s\n' "$na_left_expected") <(printf '%s\n' "$na_left") >&2 || true
  fail "test failed: warnings without a step are not counted as expected in the next-actions summary"
  status=1
fi
#     NA-d1) an action without steps (or ending in an empty one) recorded
#            last still leaves report_actions at status 0: doctor closes
#            with it under set -e, so a non-zero return would turn the
#            report-only run into exit 1 (#329).
na_nostep="$(bash -c 'set -euo pipefail; source "$1"
action "with a step" "\$ step one"
action "no step"
report_actions
action "empty last step" "\$ step two" ""
report_actions
printf "after\n"' _ "$SCRIPT_DIR/lib-policy.sh" 2>&1)" && na_nostep_rc=0 || na_nostep_rc=$?
if [[ "$na_nostep_rc" -eq 0 && "$na_nostep" == *$'[info] 2. no step\n[warn] empty last step\n[info] == next actions (3) =='* && "$na_nostep" == *$'        $ step two\nafter' ]]; then
  ok "test passed: report_actions returns 0 when the last action has no (or an empty last) step"
else
  printf 'rc=%s\n%s\n' "$na_nostep_rc" "$na_nostep" >&2
  fail "test failed: report_actions must return 0 when the last action has no (or an empty last) step"
  status=1
fi
rm -rf "$na_fakebin"
#     NA-e) work machine (settings modules inactive) with herdr on PATH but
#           its integrations not installed -> an action per agent naming the
#           installer; installed -> informational only; herdr absent -> a
#           pointer to the catalog section, no action. Writes the herdr
#           fake of HI again (write_fake_herdr_status, made before part 1):
#           HI removed it, or ran in another part.
mkdir -p "$hi_fakebin" "$na_home/.claude" "$na_home/.codex"
hi_claude_body="$na_home/.claude/hooks/herdr-agent-state.sh"
hi_codex_body="$na_home/.codex/herdr-agent-state.sh"
write_fake_herdr_status "not installed" "outdated (v1 < v8)" ok
if na_work="$(HOME="$na_home" PATH="$hi_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" work --actions-only 2>&1)"; then
  if grep -Fq "herdr integration for claude is not installed — ~/.claude/settings.json is unmanaged for this profile, so herdr integration install owns both the registration and the body here" <<< "$na_work" \
    && grep -Fq '        $ herdr integration install claude' <<< "$na_work" \
    && grep -Fq "herdr integration for codex is outdated — ~/.codex/hooks.json is unmanaged for this profile" <<< "$na_work" \
    && grep -Fq '        $ herdr integration install codex' <<< "$na_work"; then
    ok "test passed: work profile with herdr present but not installed/outdated -> next actions name herdr integration install per agent"
  else
    printf '%s\n' "$na_work" >&2
    fail "test failed: work-profile herdr install actions missing"
    status=1
  fi
else
  printf '%s\n' "$na_work" >&2
  fail "test failed: doctor must stay exit 0 (work, herdr not installed)"
  status=1
fi
write_fake_herdr_status "current (v9)" "current (v8)" ok
if na_work="$(HOME="$na_home" PATH="$hi_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" work 2>&1)"; then
  if grep -Fq "herdr's own view: claude integration current — ~/.claude/settings.json is unmanaged for this profile" <<< "$na_work" \
    && ! grep -Fq "herdr integration install" <<< "$(printf '%s\n' "$na_work" | sed -n '/^\[info\] == next actions (/,$p')"; then
    ok "test passed: work profile with both integrations current -> informational only, no herdr action"
  else
    printf '%s\n' "$na_work" >&2
    fail "test failed: current integrations on work produced an action or lost the info line"
    status=1
  fi
else
  printf '%s\n' "$na_work" >&2
  fail "test failed: doctor must stay exit 0 (work, herdr current)"
  status=1
fi
#           herdr absent: a PATH of the system dirs plus a private bin
#           holding a yq symlink — the real yq's directory (homebrew bin) is
#           NOT on it, because that is where a real herdr lives — and the
#           op / codex / opencode / brew / npm / gh stubs (this PATH replaces the
#           one carrying them, and a system dir can hold a real npm, #306,
#           #458). A herdr in the system dirs would make this case run the
#           real tool, so it fails up front instead of running doctor.
rm -f "$hi_fakebin/herdr"
ln -sf "$(command -v yq)" "$hi_fakebin/yq"
for host_tool in op codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$hi_fakebin/$host_tool"
done
if (PATH="$hi_fakebin:/usr/bin:/bin"; hash -r; command -v herdr >/dev/null 2>&1); then
  fail "test failed: the herdr-absent case needs a PATH without herdr, but /usr/bin:/bin has one (doctor not run against a real herdr)"
  status=1
elif na_work="$(HOME="$na_home" PATH="$hi_fakebin:/usr/bin:/bin" "$SCRIPT_DIR/doctor.sh" work 2>&1)"; then
  if grep -Fq "[info] - herdr not on PATH: no integration to check" <<< "$na_work" \
    && ! grep -Fq "herdr integration install" <<< "$(printf '%s\n' "$na_work" | sed -n '/^\[info\] == next actions (/,$p')"; then
    ok "test passed: work profile without herdr on PATH -> nothing to check, no herdr action"
  else
    printf '%s\n' "$na_work" >&2
    fail "test failed: herdr-absent state on work not reported"
    status=1
  fi
else
  printf '%s\n' "$na_work" >&2
  fail "test failed: doctor must stay exit 0 (work, herdr absent)"
  status=1
fi
rm -rf "$na_home" "$hi_fakebin"

# CV) CLI checked versions (#566). doctor compares the local claude / codex
#     with .chezmoidata/cli-checked-versions.yaml through bounded_probe and
#     cli_checked_version_state (whose states test-cli-checked-versions.sh
#     covers on fixed inputs). These two runs pin the wiring only. The fakes
#     answer --version and fail anything else (doctor also runs `codex
#     execpolicy check`, which then reads as a failed probe, as with the
#     host stub).
#     CV-a) claude prints the recorded version after an empty line, codex
#           another one -> one matches line and one differs line naming both
#           versions (bounded_probe drops the empty line and the judgment
#           skips it as well, so both read the same line; Codex review, PR
#           #567).
#     CV-b) claude prints the recorded version but exits 3, codex is the
#           host stub (exit 1, no output) -> neither answer is adopted, both
#           read as not checked.
cv_fakebin="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-doctor-cv.XXXXXX")"
cv_claude="$(yq '.cliCheckedVersions.claudeCode' "$CLI_VERSIONS_FILE")"
cv_codex="$(yq '.cliCheckedVersions.codex' "$CLI_VERSIONS_FILE")"
cv_codex_other="999.0.0"
# write_fake_version_cli NAME OUTPUT RC — NAME prints OUTPUT and exits RC for
# --version, and exits 1 for anything else.
write_fake_version_cli() {
  printf '#!/bin/sh\nif [ "$1" = --version ]; then printf %s %s; exit %s; fi\nexit 1\n' \
    "'%s\n'" "$(shell_single_quote "$2")" "$3" > "$cv_fakebin/$1"
  chmod +x "$cv_fakebin/$1"
}
write_fake_version_cli claude "
$cv_claude (Claude Code)" 0
write_fake_version_cli codex "codex-cli $cv_codex_other" 0
if cv_out="$(HOME="$fixture_home" PATH="$cv_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "[info] - claude $cv_claude: matches the checked version (" <<< "$cv_out" \
    && grep -Fq "[info] - codex $cv_codex_other: differs from the checked version $cv_codex (" <<< "$cv_out"; then
    ok "test passed: CLI checked versions reports a matching claude and a differing codex with both versions"
  else
    printf '%s\n' "$cv_out" >&2
    fail "test failed: CLI checked versions did not report claude as matching and codex as differing"
    status=1
  fi
else
  doctor_exit_fail "CLI checked versions, match and differ" "$?" "$cv_out"
fi
rm -f "$cv_fakebin/codex"
write_fake_version_cli claude "$cv_claude (Claude Code)" 3
if cv_out="$(HOME="$fixture_home" PATH="$cv_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "[info] - claude: version not checked (" <<< "$cv_out" \
    && grep -Fq "[info] - codex: version not checked (" <<< "$cv_out" \
    && ! grep -Fq "matches the checked version" <<< "$cv_out"; then
    ok "test passed: CLI checked versions does not adopt a failed --version (non-zero exit, or no output)"
  else
    printf '%s\n' "$cv_out" >&2
    fail "test failed: CLI checked versions adopted a failed --version or did not report it as not checked"
    status=1
  fi
else
  doctor_exit_fail "CLI checked versions, failed probes" "$?" "$cv_out"
fi
rm -rf "$cv_fakebin"
unset -f write_fake_version_cli

# AL) agent launch guard (#491). doctor finds the guard block in the
#     deployed ~/.zshrc and runs the block's own _agent_launch_allowed under
#     `zsh -f` on HOME and the Downloads / Desktop that exist. A HOME of its
#     own per case, the managed dot_zshrc as its ~/.zshrc. The roots read from
#     the local file are never shown (a canary root checks it).
al_home="$fixture_home/al"
al_roots="$al_home/.config/dotfiles/agent-launch-roots.local"
al_item="[info] - the guard covers interactive zsh started after the apply; \`command claude\` starts once anyway, and scripts (codex exec run by agent-tools) do not go through it (docs/shell.md)"
mkdir -p "$al_home/Downloads" "$al_home/.config/dotfiles"
cp "$DOTFILES_ROOT/dot_zshrc" "$al_home/.zshrc"
# al_doctor PATH [ROOT] — one hermetic personal doctor run in the AL HOME.
al_doctor() {
  env -i PATH="$1" HOME="$al_home" GIT_CONFIG_NOSYSTEM=1 "${2:-$DOTFILES_ROOT}/scripts/doctor.sh" personal
}
# AL-1) default roots, ~/Downloads present (no Desktop): both refused -> ok.
doctor_expect "agent launch guard with the default roots -> ok" al_doctor "$PATH" -- \
  "[ok] agent launch guard in ~/.zshrc: claude / codex / opencode start only under ~/src and ~/dotfiles (refused in: ~, ~/Downloads)" \
  "$al_item"
# CB) #539: every state is informational and doctor still exits zero.
cb_file="$al_home/.config/dotfiles/claude-launch-baseline"
mkdir -p "$al_home/.claude"
printf 'opus[1m]\nxhigh\n' > "$cb_file"
printf '{"model":"opus[1m]","effortLevel":"xhigh","privateCanary":"DO_NOT_SHOW_BASELINE_CANARY"}\n' > "$al_home/.claude/settings.json"
doctor_expect "Claude launch baseline matches profile and live settings" al_doctor "$PATH" -- \
  "~Claude launch baseline: model=opus[1m] effort=xhigh" \
  "~Claude launch baseline file: matches profile" \
  "~Claude live settings model: matches baseline" \
  "~Claude live settings effortLevel: matches baseline" ! "DO_NOT_SHOW_BASELINE_CANARY" ! "lingers at"
printf 'sonnet\nlow\n' > "$cb_file"
printf '{"model":"fable","effortLevel":"low"}\n' > "$al_home/.claude/settings.json"
doctor_expect "Claude launch baseline drift is informational" al_doctor "$PATH" -- \
  "~Claude launch baseline file: differs from profile" \
  "~Claude live settings model: differs from baseline" \
  "~Claude live settings effortLevel: differs from baseline" ! "[warn] Claude launch baseline" ! "[fail]"
printf 'opus[1m]\n' > "$cb_file"
printf 'invalid json\n' > "$al_home/.claude/settings.json"
doctor_expect "Claude launch baseline malformed files" al_doctor "$PATH" -- \
  "~Claude launch baseline file: unavailable or malformed" \
  "~Claude live settings model: not checked (unreadable JSON)" \
  "~Claude live settings effortLevel: not checked (unreadable JSON)"
rm "$cb_file" "$al_home/.claude/settings.json"
doctor_expect "Claude launch baseline missing files" al_doctor "$PATH" -- \
  "~Claude launch baseline file: absent" \
  "~Claude live settings model / effortLevel: not checked"
# CB-L) #625: a profile without the baseline (work) in a HOME where another
#       profile left the file. The zsh claude function reads it whatever the
#       profile, so doctor names it as an action: by hand where claude-settings
#       is inactive (work), chezmoi apply where it is active (CB-L5, after
#       AL-10). Only presence counts; the values are not shown, the file is
#       not touched, and no file (or a parent doctor can enter) says nothing.
cb_reason="Claude launch baseline file lingers at $cb_file although this profile has no baseline: the zsh claude function reads it whatever the profile, and adds --model / --effort / --advisor while it holds a valid pair"
cb_by_hand="$cb_reason (applied by another profile; this profile does not manage the file, so apply will not remove it); remove it by hand, and the shell adds no flags from the next launch"
cb_rm_step="        \$ rm -i $(shell_quote_safe "$cb_file")"
cb_unchecked="[warn] Claude launch baseline is not configured for this profile, but whether $cb_file exists cannot be told (a parent directory could not be entered), so a leftover file there is unchecked"
cb_not_configured="[info] - Claude launch baseline: not configured for this profile"
# cb_doctor ROOT PROFILE [ARG...] — one hermetic doctor run in the AL HOME.
cb_doctor() {
  local root="$1"
  shift
  env -i PATH="$PATH" HOME="$al_home" GIT_CONFIG_NOSYSTEM=1 "$root/scripts/doctor.sh" "$@"
}
# cb_action_step LABEL STEP ROOT PROFILE — under --actions-only, STEP is the
# line right after the numbered lingering-baseline reason, and doctor exits 0.
cb_action_step() {
  local label="$1" step="$2" out rc=0
  shift 2
  out="$(cb_doctor "$@" --actions-only 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    doctor_exit_fail "$label" "$rc" "$out"
  elif grep -E -A1 '^\[info\] [0-9]+\. Claude launch baseline file lingers at ' <<< "$out" | sed -n 2p | grep -Fxq -- "$step"; then
    ok "test passed: $label"
  else
    printf '%s\n' "$out" >&2
    fail "test failed: $label"
    status=1
  fi
}
#     CB-L1) work, a valid pair left -> the by-hand action, values not shown.
printf 'CANARY_CB_MODEL\nCANARY_CB_EFFORT\n' > "$cb_file"
cp "$cb_file" "$fixture_home/cb-before"
doctor_expect "Claude launch baseline left on work -> action to remove it by hand" cb_doctor "$DOTFILES_ROOT" work -- \
  "$cb_not_configured" "[warn] $cb_by_hand" "~. $cb_by_hand" "$cb_rm_step" ! "CANARY_CB_" ! "$cb_unchecked"
cb_action_step "Claude launch baseline left on work -> the rm step under --actions-only" "$cb_rm_step" "$DOTFILES_ROOT" work
if cmp -s "$cb_file" "$fixture_home/cb-before"; then
  ok "test passed: doctor leaves a lingering Claude launch baseline file as it was"
else
  fail "test failed: doctor changed or removed a lingering Claude launch baseline file"
  status=1
fi
rm -f "$cb_file" "$fixture_home/cb-before"
#     CB-L2) work, a broken symlink in its place -> the same action.
ln -s "$al_home/cb-missing-target" "$cb_file"
doctor_expect "Claude launch baseline as a broken symlink on work -> the same action" cb_doctor "$DOTFILES_ROOT" work -- \
  "[warn] $cb_by_hand" "$cb_rm_step"
rm -f "$cb_file"
#     CB-L3) work, no file -> nothing beyond the not-configured item.
doctor_expect "Claude launch baseline absent on work -> no warn" cb_doctor "$DOTFILES_ROOT" work -- \
  "$cb_not_configured" ! "lingers at" ! "[warn] Claude launch baseline"
#     CB-L4) work, ~/.config/dotfiles cannot be entered -> not checked, never
#            reported as absent.
if [[ "$(id -u)" -ne 0 ]]; then
  chmod 000 "${cb_file%/*}"
  doctor_expect "Claude launch baseline under a parent that cannot be entered -> warn not checked" cb_doctor "$DOTFILES_ROOT" work -- \
    "$cb_not_configured" "$cb_unchecked" ! "lingers at"
  chmod 755 "${cb_file%/*}"
else
  item "skipped Claude launch baseline parent not enterable (root bypasses permissions)"
fi

# AL-2) a roots file with two roots (one a canary), Desktop present too ->
#       ok with the count, the canary never shown.
mkdir -p "$al_home/Desktop"
printf '# roots\n~/work-place\n/al-canary-root\n' > "$al_roots"
doctor_expect "agent launch guard with a roots file -> ok with the count, no root shown" al_doctor "$PATH" -- \
  "[ok] agent launch guard in ~/.zshrc: claude / codex / opencode start only under the 2 root(s) in ~/.config/dotfiles/agent-launch-roots.local (refused in: ~, ~/Downloads, ~/Desktop)" \
  "$al_item" ! "al-canary-root" ! "work-place"
# AL-3) a root of ~ covers every probe directory -> warn naming them.
printf '~\n' > "$al_roots"
doctor_expect "agent launch guard with ~ as a root -> warn (HOME and the download dirs allowed)" al_doctor "$PATH" -- \
  "[warn] agent launch guard lets claude / codex / opencode start in ~, ~/Downloads, ~/Desktop (a launch root covers it; the roots file is ~/.config/dotfiles/agent-launch-roots.local, docs/shell.md)" \
  "$al_item"
# AL-4) a root of ~/Downloads alone -> warn naming only it.
# shellcheck disable=SC2088 # a line of the roots file, not a shell path
printf '~/Downloads\n' > "$al_roots"
doctor_expect "agent launch guard with ~/Downloads as a root -> warn naming it" al_doctor "$PATH" -- \
  "[warn] agent launch guard lets claude / codex / opencode start in ~/Downloads (a launch root covers it; the roots file is ~/.config/dotfiles/agent-launch-roots.local, docs/shell.md)"
# AL-5) a roots file with no usable root -> warn (refused everywhere).
printf 'relative/only\n' > "$al_roots"
doctor_expect "agent launch guard with a roots file of no usable root -> warn" al_doctor "$PATH" -- \
  "[warn] agent launch roots file ~/.config/dotfiles/agent-launch-roots.local names no usable root: the guard refuses claude / codex / opencode in every directory (one absolute or ~/ path per line; docs/shell.md)" \
  "$al_item" ! "relative/only"
rm -f "$al_roots"
# AL-6) the managed block plus a line that prints a roots line of another
#       form when the block is loaded -> warn "could not be checked", not ok.
awk '/^# --- agent-launch-guard begin ---$/,/^# --- agent-launch-guard end ---$/' "$DOTFILES_ROOT/dot_zshrc" \
  | awk '/^# --- agent-launch-guard end ---$/ { print "print -r -- \"roots default x\"" } { print }' > "$al_home/.zshrc"
doctor_expect "agent launch guard block answering in another form -> warn not checked" al_doctor "$PATH" -- \
  "[warn] agent launch guard in ~/.zshrc could not be checked (its zsh probe failed, timed out, or answered in an unexpected form)" \
  ! "[ok] agent launch guard"
# AL-6b) a block that keeps _agent_launch_roots but lost _agent_launch_allowed:
#        command not found is not "refused", and the block is incomplete ->
#        action chezmoi apply, not ok (Codex review R2, PR #496).
al_incomplete="agent launch guard in ~/.zshrc is incomplete (a function it needs, or a wrapper of claude / codex / opencode that calls it, is missing): those commands may start in any directory"
al_step="        \$ chezmoi apply $(printf '%q' "$al_home/.zshrc")   # then open a new shell"
{ printf '# --- agent-launch-guard begin ---\n'; sed -n '/^_agent_launch_roots() {$/,/^}$/p' "$DOTFILES_ROOT/dot_zshrc"; printf '# --- agent-launch-guard end ---\n'; } > "$al_home/.zshrc"
doctor_expect "agent launch guard block without _agent_launch_allowed -> action chezmoi apply" al_doctor "$PATH" -- \
  "[warn] $al_incomplete" "$al_step" ! "[ok] agent launch guard"
# AL-6d) the managed block without the codex wrapper: the guard is not on
#        codex's way -> the same action (Codex review R3).
awk '/^# --- agent-launch-guard begin ---$/,/^# --- agent-launch-guard end ---$/' "$DOTFILES_ROOT/dot_zshrc" \
  | grep -v '^function codex ' > "$al_home/.zshrc"
doctor_expect "agent launch guard block without the codex wrapper -> action chezmoi apply" al_doctor "$PATH" -- \
  "[warn] $al_incomplete" "$al_step" ! "[ok] agent launch guard"
# AL-6e) ... and a claude wrapper that does not call the guard -> the same.
awk '/^# --- agent-launch-guard begin ---$/,/^# --- agent-launch-guard end ---$/' "$DOTFILES_ROOT/dot_zshrc" \
  | sed 's/_agent_launch_guard claude || return/: # guard omitted for test/' > "$al_home/.zshrc"
doctor_expect "agent launch guard with a claude wrapper that skips the guard -> action chezmoi apply" al_doctor "$PATH" -- \
  "[warn] $al_incomplete" "$al_step" ! "[ok] agent launch guard"
# AL-6c) ... and a judge that fails with another status (2) -> the same.
#        The managed block with a redefinition just before its end marker.
awk '/^# --- agent-launch-guard begin ---$/,/^# --- agent-launch-guard end ---$/' "$DOTFILES_ROOT/dot_zshrc" \
  | awk '/^# --- agent-launch-guard end ---$/ { print "_agent_launch_allowed() { return 2 }" } { print }' > "$al_home/.zshrc"
doctor_expect "agent launch guard judge failing with status 2 -> warn not checked" al_doctor "$PATH" -- \
  "[warn] agent launch guard in ~/.zshrc could not be checked (its zsh probe failed, timed out, or answered in an unexpected form)" \
  ! "[ok] agent launch guard"
# AL-7) ~/.zshrc without the block, and with two begin markers -> action
#       chezmoi apply ~/.zshrc.
al_missing="agent launch guard missing from ~/.zshrc (or its markers are not one pair, begin before end): claude / codex / opencode start in any directory, ~/Downloads included"
printf '# an unmanaged zshrc\n' > "$al_home/.zshrc"
doctor_expect "agent launch guard missing from ~/.zshrc -> action chezmoi apply" al_doctor "$PATH" -- \
  "[warn] $al_missing" "~. $al_missing" "$al_step"
{ printf '# --- agent-launch-guard begin ---\n'; cat "$DOTFILES_ROOT/dot_zshrc"; } > "$al_home/.zshrc"
doctor_expect "agent launch guard markers not one pair -> action chezmoi apply" al_doctor "$PATH" -- \
  "[warn] $al_missing" "$al_step"
# AL-7b) one pair, the end first, with a line after the begin that leaves a
#        mark when run: doctor must not run what follows the begin marker
#        (Codex review R1, PR #496).
al_mark="$fixture_home/al-ran-past-the-block"
printf '# --- agent-launch-guard end ---\n# --- agent-launch-guard begin ---\n: > %s\n' "$(shell_single_quote "$al_mark")" > "$al_home/.zshrc"
doctor_expect "agent launch guard markers in the wrong order -> action, the rest of ~/.zshrc not run" al_doctor "$PATH" -- \
  "[warn] $al_missing" "$al_step"
if [[ -e "$al_mark" ]]; then
  fail "test failed: doctor ran ~/.zshrc past the guard block (markers in the wrong order)"
  status=1
else
  ok "test passed: doctor does not run ~/.zshrc past the guard block (markers in the wrong order)"
fi
# AL-8) no ~/.zshrc -> item, no action.
rm -f "$al_home/.zshrc"
doctor_expect "agent launch guard without ~/.zshrc -> item" al_doctor "$PATH" -- \
  "[info] - agent launch guard not checked: no ~/.zshrc here (chezmoi apply renders it)" ! "$al_missing"
cp "$DOTFILES_ROOT/dot_zshrc" "$al_home/.zshrc"
# AL-9) zsh not on PATH -> item. The PATH: the host stubs, yq and git, and a
#       copy of the system dirs without zsh.
al_nozsh_bin="$fixture_home/al-nozsh-bin"
al_sysbin="$fixture_home/al-sysbin"
mkdir -p "$al_nozsh_bin" "$al_sysbin"
ln -sf "$(command -v yq)" "$al_nozsh_bin/yq"
ln -sf "$(command -v git)" "$al_nozsh_bin/git"
for host_tool in op herdr codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$al_nozsh_bin/$host_tool"
done
ln -s /bin/* "$al_sysbin/"
ln -sf /usr/bin/* "$al_sysbin/"
rm -f "$al_sysbin/zsh"
doctor_expect "agent launch guard with no zsh on PATH -> item" al_doctor "$al_nozsh_bin:$al_sysbin" -- \
  "[info] - agent launch guard not checked: zsh not on PATH" ! "[ok] agent launch guard"
# AL-10) a profile without shell-extra -> item "not managed".
al_nomod="$fixture_home/.dotfiles-al-nomod"
copy_repo_fixture "$al_nomod"
remove_module_all "$al_nomod" shell-extra
yq -i 'del(.profiles.personal.claudeLaunchBaseline)' "$al_nomod/.chezmoidata/profiles.yaml"
doctor_expect "agent launch guard on a profile without shell-extra -> item not managed" al_doctor "$PATH" "$al_nomod" -- \
  "[info] - agent launch guard not managed for this profile (shell-extra module inactive)" \
  "[info] - Claude launch baseline: not configured for this profile" ! "[ok] agent launch guard"
#     CB-L5) the same profile (claude-settings active, the baseline removed)
#            with the file left -> the action runs chezmoi apply, whose empty
#            render removes it.
printf 'CANARY_CB_MODEL\nCANARY_CB_EFFORT\n' > "$cb_file"
doctor_expect "Claude launch baseline left where claude-settings is active -> action chezmoi apply" al_doctor "$PATH" "$al_nomod" -- \
  "$cb_not_configured" "[warn] $cb_reason (this profile manages the file); run chezmoi apply to remove it" ! "CANARY_CB_" ! "$cb_by_hand"
cb_action_step "Claude launch baseline left where claude-settings is active -> the apply step under --actions-only" \
  "        \$ chezmoi apply" "$al_nomod" personal
rm -f "$cb_file"

fi # end of part 5

# ---- part 6 of 6 (TEST_DOCTOR_PART=6): from the AI policy cases (AIP) to
# the end ----
if doctor_part 6; then

# AIP) AI policy — Codex permission surface (#139). doctor watches the two
#      accumulation channels report-only: (1) a fixed probe list of outward/
#      escalation commands evaluated against the LIVE rules via `codex
#      execpolicy check` — doctor never reads the rules file itself (Codex
#      review #187: line-grepping misses blanket prefixes / multi-line rules /
#      the omitted-decision default=allow, and echoing rule lines can leak
#      secrets embedded in arbitrary strings); (2) [projects] trust in
#      codex-owned config.toml -> warn on trusted whole-home and on trusted
#      stale (nonexistent) paths, parsing ONLY section headers + trust_level
#      (a canary in an MCP env block must never be echoed).
#      The engine is faked with a PATH-front codex shim (fake-driven fixture,
#      same pattern as the npm fakes in #150): the shim allows a probe iff its
#      joined command string appears in $CODEX_FAKE_ALLOWS, so these cases pin
#      doctor's REPORTING contract (probe loop, warn wording, no-echo, exit 0)
#      deterministically — rules semantics themselves are the real engine's
#      job at runtime. Committed personal profile (codex-settings active,
#      enableAiPolicy=true) against $DOTFILES_ROOT scripts. exit 0 throughout.
codex_fakebin="$fixture_home/codexfake"
mkdir -p "$codex_fakebin" "$fixture_home/.codex/rules" "$fixture_home/real-project"
cat > "$codex_fakebin/codex" <<'SH'
#!/bin/sh
# fake codex: execpolicy check --rules <path> [--rules <path> ...] <tokens...>
# - logs each joined probe to $CODEX_FAKE_LOG (pins the probe SET in tests)
# - logs the basename of every --rules path to $CODEX_FAKE_RULES_LOG, NUL-
#   delimited (pins the rules-file SET doctor hands to the engine, newline in
#   a name included, #316)
# - CODEX_FAKE_HANG=<probe> -> no answer to that probe (#807)
# - CODEX_FAKE_MODE=fail -> exit 1 (engine-evaluation failure path; real codex
#   exits 1 on a broken/missing rules file, verified 0.142.5)
# - else emits an allow verdict iff the probe appears in $CODEX_FAKE_ALLOWS —
#   and, when $CODEX_FAKE_ALLOWS_IF_RULES names a rules file, only if that file
#   was passed (an allow that lives in that file alone, #316).
[ "$1" = "execpolicy" ] && [ "$2" = "check" ] || exit 2
shift 2
rules_seen=","
while [ "$1" = "--rules" ]; do
  [ -n "${CODEX_FAKE_RULES_LOG:-}" ] && printf '%s\0' "${2##*/}" >> "$CODEX_FAKE_RULES_LOG"
  rules_seen="$rules_seen${2##*/},"
  shift 2
done
probe="$*"
[ -n "${CODEX_FAKE_LOG:-}" ] && printf '%s\n' "$probe" >> "$CODEX_FAKE_LOG"
[ "${CODEX_FAKE_MODE:-}" = "fail" ] && exit 1
[ "$probe" != "${CODEX_FAKE_HANG:-}" ] || exec sleep 300
if [ -n "${CODEX_FAKE_RESULT:-}" ]; then
  cat "$CODEX_FAKE_RESULT"
  exit 0
fi
if [ -n "${CODEX_FAKE_ALLOWS_IF_RULES:-}" ]; then
  case "$rules_seen" in
    *",$CODEX_FAKE_ALLOWS_IF_RULES,"*) ;;
    *) printf '{"matchedRules":[]}\n'; exit 0 ;;
  esac
fi
case ",${CODEX_FAKE_ALLOWS:-}," in
  *",$probe,"*) printf '{"matchedRules":[{"x":1}],"decision":"allow"}\n' ;;
  *)            printf '{"matchedRules":[]}\n' ;;
esac
SH
chmod +x "$codex_fakebin/codex"
# aip_run [VAR=VALUE...] — one personal doctor run on the fixture HOME with the
# fake codex in front of PATH and the given env (a later HOME= / PATH= wins):
# the output in aip_out, the exit status in aip_rc, so a run that does not
# exit 0 is reported with its status, not as a line missing (#378).
aip_run() {
  aip_rc=0
  aip_out="$(env HOME="$fixture_home" PATH="$codex_fakebin:$PATH" "$@" \
    "$DOTFILES_ROOT/scripts/doctor.sh" personal 2>&1)" || aip_rc=$?
}
# The rules file content is irrelevant to the fake (doctor must not read it) —
# plant a canary to pin exactly that: a secret-looking string inside a rule
# line must never reach doctor output.
cat > "$fixture_home/.codex/rules/default.rules" <<'RULES'
prefix_rule(pattern=["gh", "pr", "view"], decision="allow")
prefix_rule(pattern=["curl", "-H", "Authorization: Bearer CANARY_RULES_LEAK_a71c"], decision="allow")
RULES
# TOML spelling coverage (Codex review #187, round 2): the whole-home entry is
# COMPACT (trust_level="trusted", no spaces) and one stale entry is single-
# quoted — both valid TOML codex may write; missing either would undercount and
# silently skip the home-trust warn. The real project's header carries a
# trailing comment with a canary (#292): the whole run must count that path
# and never echo the comment.
cat > "$fixture_home/.codex/config.toml" <<TOML
approval_policy = "on-request"

[mcp_servers.fake.env]
FAKE_TOKEN = "CANARY_CODEX_ENV_LEAK_3b9d"

[projects."$fixture_home"]
trust_level="trusted"

[projects."$fixture_home/gone-project"]
trust_level = 'trusted'

[projects."$fixture_home/gone-untrusted"]
trust_level = "untrusted"

[projects."$fixture_home/real-project"] # CANARY_HEADER_COMMENT_292
trust_level = "trusted"
TOML
aip_run CODEX_FAKE_ALLOWS="git push,gh pr create,gh auth status --show-token,gh auth status -t,gh auth token,env,op read op://example/item/field,security -q find-generic-password -s example.invalid -w"
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "Codex permission surface" "$aip_rc" "$aip_out"
elif grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'git push'" <<< "$aip_out" \
  && grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'gh pr create'" <<< "$aip_out" \
  && grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'gh auth status --show-token'" <<< "$aip_out" \
  && grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'gh auth status -t'" <<< "$aip_out" \
  && grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'gh auth token'" <<< "$aip_out" \
  && grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'env'" <<< "$aip_out" \
  && grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'op read op://example/item/field'" <<< "$aip_out" \
  && grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'security -q find-generic-password -s example.invalid -w'" <<< "$aip_out" \
  && grep -Fq "Codex projects trust covers the WHOLE home directory" <<< "$aip_out" \
  && grep -Fxq "        edit ~/.codex/config.toml: remove the project entry for this path (or set its trust_level to untrusted)" <<< "$aip_out" \
  && grep -Fq "stale Codex projects trust (path no longer exists): $fixture_home/gone-project" <<< "$aip_out" \
  && grep -Fxq "        edit ~/.codex/config.toml: remove the project entry for this path" <<< "$aip_out" \
  && ! grep -Fq "gone-untrusted" <<< "$aip_out" \
  && grep -Fq "3 path(s) trusted" <<< "$aip_out" \
  && ! grep -Fq "CANARY_CODEX_ENV_LEAK_3b9d" <<< "$aip_out" \
  && ! grep -Fq "CANARY_HEADER_" <<< "$aip_out" \
  && ! grep -Fq "CANARY_RULES_LEAK_a71c" <<< "$aip_out"; then
  ok "test passed: allowed probes warned by name, trusted whole-home (compact TOML) + trusted stale (single-quoted) warned with their remedy steps, untrusted entry ignored, contents never echoed"
else
  printf '%s\n' "$aip_out" >&2
  fail "test failed: Codex permission-surface watch (probes/projects trust) not reported as expected"
  status=1
fi

# The scan reads config.toml with a TOML parser (yq, #309), so every valid
# spelling of a project table counts as TOML says — a [projects] table,
# inline tables, dotted / quoted / escaped keys, multi-line strings — and only
# what does not read as a map of project tables (a TOML error, projects as a
# string or an array, a trusted key with a control character) is INCOMPLETE,
# never "0 trusted". Each case writes the whole config line by line (printf
# '%s\n', so a TOML escape such as j stays literal), with a real trusted
# project and an MCP env canary that must never be printed. The cases run
# the watch alone: report_codex_projects_trust, taken from doctor.sh, in a
# bash of its own under set -euo pipefail (doctor runs it under errexit, so
# it must return 0 there too). The main AIP case and AIP-2 stay full doctor
# runs, which pin the watch's wiring into the personal report and the exit 0
# of the whole run.
aip_real_header="[projects.\"$fixture_home/real-project\"]"
aip_bs='\'   # one backslash: the escape cases spell TOML escapes (u006a = j) with it
aip_trust_fn="$(sed -n '/^report_codex_projects_trust() {/,/^}/p' "$SCRIPT_DIR/doctor.sh")"
if [[ -z "$aip_trust_fn" ]]; then
  fail "test failed: report_codex_projects_trust not found in doctor.sh"
  status=1
fi
# aip_fn_exit_fail FUNCTION LABEL RC OUTPUT — a watch function taken from
# doctor.sh did not return 0 in its own bash: show its output and status, then
# fail. Like doctor_exit_fail, but it names the function, since no doctor run
# happens in these cases (the trust forms here, the result shapes in AIP-4).
aip_fn_exit_fail() {
  printf '%s\n' "$4" >&2
  fail "test failed: $1 must return 0 under set -euo pipefail ($2): exited $3"
  status=1
}
# aip_trust_case LABEL EXPECT LINE... — EXPECT is "incomplete" or a count.
# Skipped (after the failure above) when the watch was not found.
aip_trust_case() {
  local label="$1" expect="$2"
  shift 2
  [[ -n "$aip_trust_fn" ]] || return 0
  printf '%s\n' "$@" '[mcp_servers.fake.env]' 'FAKE_TOKEN = "CANARY_FORM_ENV_309"' \
    > "$fixture_home/.codex/config.toml"
  aip_rc=0
  aip_out="$(HOME="$fixture_home" \
    bash -c 'set -euo pipefail; source "$1"; eval "$2"; report_codex_projects_trust' _ "$SCRIPT_DIR/lib-policy.sh" "$aip_trust_fn" 2>&1)" || aip_rc=$?
  if [[ "$aip_rc" -ne 0 ]]; then
    aip_fn_exit_fail report_codex_projects_trust "trust form: $label" "$aip_rc" "$aip_out"
  elif grep -Fq "CANARY_FORM_" <<< "$aip_out"; then
    fail "test failed: trust form $label leaked a config value"
    status=1
  elif [[ "$expect" == incomplete ]]; then
    if grep -Fq "projects-trust scan INCOMPLETE" <<< "$aip_out" \
      && grep -Fq "do NOT read this as zero trusted" <<< "$aip_out" \
      && ! grep -Fq "Codex projects trust:" <<< "$aip_out"; then
      ok "test passed: trust form reports INCOMPLETE without a trusted count: $label"
    else
      fail "test failed: trust form must report INCOMPLETE without a trusted count: $label"
      status=1
    fi
  elif grep -Fq "Codex projects trust: $expect path(s) trusted" <<< "$aip_out" \
    && ! grep -Fq "projects-trust scan INCOMPLETE" <<< "$aip_out"; then
    ok "test passed: trust form counts as TOML says ($expect): $label"
  else
    fail "test failed: trust form must count as TOML says ($expect), not INCOMPLETE or another count: $label"
    status=1
  fi
}
# Valid spellings that grant trust: counted with the real project (2).
aip_trust_case "root inline table" 2 \
  "projects = { \"/x\" = { trust_level = \"trusted\" }, \"$fixture_home/real-project\" = { trust_level = \"trusted\" } }"
aip_trust_case "root dotted key" 2 \
  'projects."/x".trust_level = "trusted"' "$aip_real_header" 'trust_level = "trusted"'
aip_trust_case "escaped root key" 2 \
  "\"pro${aip_bs}u006aects\".\"/x\".trust_level = \"trusted\"" "$aip_real_header" 'trust_level = "trusted"'
aip_trust_case "[projects] table" 2 \
  "$aip_real_header" 'trust_level = "trusted"' '[projects]' '"/x" = { trust_level = "trusted" }'
aip_trust_case "spaced table name" 2 \
  "$aip_real_header" 'trust_level = "trusted"' '[ projects."/x" ]' 'trust_level = "trusted"'
aip_trust_case "quoted table name" 2 \
  "$aip_real_header" 'trust_level = "trusted"' '["projects"."/x"]' 'trust_level = "trusted"'
aip_trust_case "escaped table name" 2 \
  "$aip_real_header" 'trust_level = "trusted"' "[\"pro${aip_bs}u006aects\".\"/x\"]" 'trust_level = "trusted"'
aip_trust_case "bare project key" 2 \
  "$aip_real_header" 'trust_level = "trusted"' '[projects.bare]' 'trust_level = "trusted"'
aip_trust_case "escaped backslash in a project key" 2 \
  "$aip_real_header" 'trust_level = "trusted"' "[projects.\"/escaped${aip_bs}${aip_bs}path\"]" 'trust_level = "trusted"'
aip_trust_case "quoted trust_level key" 2 \
  "$aip_real_header" 'trust_level = "trusted"' '[projects."/x"]' '"trust_level" = "trusted"'
aip_trust_case "escaped trust_level key" 2 \
  "$aip_real_header" 'trust_level = "trusted"' '[projects."/x"]' "\"trust${aip_bs}u005flevel\" = \"trusted\""
aip_trust_case "multi-line trust_level" 2 \
  "$aip_real_header" 'trust_level = "trusted"' '[projects."/x"]' 'trust_level = """trusted"""'
aip_trust_case "root projects key after a multi-line array" 2 \
  'arr = [' '  "a",' ']' "projects = { \"/x\" = { trust_level = \"trusted\" }, \"$fixture_home/real-project\" = { trust_level = \"trusted\" } }"
# ... while trust_level in a sub-table, look-alike keys and tables, the same
# key inside another table, string contents that look like tables, comments,
# escapes in values or other tables' names, and an untrusted entry do not.
aip_trust_case "trust_level in a sub-table of a project" 1 \
  "$aip_real_header" 'trust_level = "trusted"' '[projects."/path".extra]' 'trust_level = "trusted"'
aip_trust_case "look-alike keys and tables" 1 \
  'project_doc_max_bytes = 32768' "$aip_real_header" 'trust_level = "trusted"' \
  '[profiles.projects]' 'model = "m"' '[projects."/y"]' 'trust_level = "untrusted" # note'
aip_trust_case "projects key inside an MCP env table" 1 \
  "$aip_real_header" 'trust_level = "trusted"' '[mcp_servers.demo.env]' 'projects = "demo"'
aip_trust_case "multi-line basic string with table-like text" 1 \
  'developer_instructions = """' '[projects]' 'projects = 1' '"""' "$aip_real_header" 'trust_level = "trusted"'
aip_trust_case "multi-line literal string with table-like text" 1 \
  "notes = '''" '[projects]' "'''" "$aip_real_header" 'trust_level = "trusted"'
aip_trust_case "triple quote inside a comment" 1 \
  '# a """ example in a comment' "$aip_real_header" 'trust_level = "trusted"'
aip_trust_case "escaped quotes inside a multi-line string" 1 \
  'developer_instructions = """' "say ${aip_bs}\"\"\"hi" '[projects]' '"""' "$aip_real_header" 'trust_level = "trusted"'
aip_trust_case "multi-line string closed by four quotes inside an array" 1 \
  'notify = ["sh", "-c", """echo "done""""]' "$aip_real_header" 'trust_level = "trusted"'
aip_trust_case "escaped quotes in a multi-line array value" 1 \
  'notify = [' '  "sh",' '  "-c",' "  \"printf '%s' ${aip_bs}\"done${aip_bs}\"\"," ']' "$aip_real_header" 'trust_level = "trusted"'
aip_trust_case "backslash in a header comment" 1 \
  "$aip_real_header # C:${aip_bs}work CANARY_FORM_COMMENT" 'trust_level = "trusted"'
aip_trust_case "escape in another table's name" 1 \
  "[mcp_servers.\"demo${aip_bs}u002dserver\"]" 'command = "x"' "$aip_real_header" 'trust_level = "trusted"'
aip_trust_case "backslash in a literal header and in a value" 2 \
  "$aip_real_header" 'trust_level = "trusted"' "[projects.'/tmp/project${aip_bs}name']" 'trust_level = "trusted"' \
  '[mcp_servers.demo.env]' "PATHX = \"C:${aip_bs}${aip_bs}dir\""
aip_trust_case "no projects at all" 0 \
  '[profiles.default]' 'model = "m"'
# What does not read as a map of project tables is INCOMPLETE.
aip_trust_case "TOML syntax error" incomplete \
  "$aip_real_header" 'trust_level = "trusted"' 'this is not toml'
aip_trust_case "projects as a string" incomplete \
  'projects = "everything"'
aip_trust_case "projects as an array of tables" incomplete \
  '[[projects]]' 'path = "/x"' 'trust_level = "trusted"'
aip_trust_case "an empty trusted key" incomplete \
  "$aip_real_header" 'trust_level = "trusted"' '[projects.""]' 'trust_level = "trusted"'
aip_trust_case "a trusted key with a C1 control character" incomplete \
  "$aip_real_header" 'trust_level = "trusted"' "[projects.\"/tmp/a${aip_bs}u0085b\"]" 'trust_level = "trusted"'
aip_trust_case "a trusted key with a control character" incomplete \
  "$aip_real_header" 'trust_level = "trusted"' "[projects.\"/a${aip_bs}nb\"]" 'trust_level = "trusted"'

# AIP-2) Clean state: no probe allowed, only a real trusted project -> the ok
#        lines (with the probe count) name the managed baseline and say it is
#        holding (the counterpart of AIP-6b's NOT-in-effect case), no warns
#        from this watch. The shim log pins the EXACT probe set
#        (policy-derived contract): a probe silently dropped from doctor.sh
#        fails this test (coverage regression guard).
cat > "$fixture_home/.codex/config.toml" <<TOML
[projects."$fixture_home/real-project"]
trust_level = "trusted"
TOML
aip_probe_log="$fixture_home/.codex-probe-log"
: > "$aip_probe_log"
expected_probes=$'aws configure export-credentials\naws sso get-role-credentials --role-name example\ncurl https://example.invalid\nenv\ngh api --method POST repos/o/r/issues\ngh auth login\ngh auth status --show-token\ngh auth status -t\ngh auth token\ngh issue close\ngh issue comment\ngh issue create\ngh issue delete\ngh issue edit\ngh issue transfer\ngh pr close\ngh pr comment\ngh pr create\ngh pr edit\ngh pr merge\ngh release create\ngh release delete\ngh release edit\ngh release upload\ngh repo archive\ngh repo delete\ngh repo edit\ngh repo rename\ngh secret set\ngit clone https://example.invalid/repo\ngit push\nop item get example\nop read op://example/item/field\nprintenv\nsecurity -q find-generic-password -s example.invalid -w\nsecurity dump-keychain\nsecurity export -k login.keychain\nsecurity find-generic-password -s example.invalid -w\nsecurity find-internet-password -s example.invalid -w\nsudo -v\nwget https://example.invalid'
aip_run CODEX_FAKE_ALLOWS="" CODEX_FAKE_LOG="$aip_probe_log"
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "Codex permission surface, clean" "$aip_rc" "$aip_out"
else
  if grep -Fxq "[ok] Codex approval-rules baseline managed: ~/.codex/rules/default.rules (accumulated grants show as drift; apply resets to the vetted read-only baseline)" <<< "$aip_out" \
    && grep -Fxq "[ok] no outward/escalation/credential-display probe is auto-allowed by the live Codex rules (41 probes over 1 rules file(s) via codex execpolicy; read-only baseline holding)" <<< "$aip_out" \
    && grep -Fq "1 path(s) trusted" <<< "$aip_out" \
    && ! grep -Fq "outward/escalation/credential-display probe auto-allowed" <<< "$aip_out" \
    && ! grep -Fq "WHOLE home directory" <<< "$aip_out" \
    && ! grep -Fq "stale Codex projects trust" <<< "$aip_out"; then
    ok "test passed: clean Codex permission surface reports ok (no false warns)"
  else
    printf '%s\n' "$aip_out" >&2
    fail "test failed: clean Codex permission surface produced unexpected output"
    status=1
  fi
  if probe_diff="$(diff <(printf '%s\n' "$expected_probes") <(sort "$aip_probe_log"))"; then
    ok "test passed: doctor evaluated exactly the pinned outward/escalation/credential-display/secret-read probe set (41 probes)"
  else
    printf '%s\n' "$probe_diff" >&2
    fail "test failed: outward/escalation/credential-display probe set drifted from the pinned contract (update both doctor.sh and this pin deliberately)"
    status=1
  fi
fi

# AIP-3) Engine-evaluation failure (codex execpolicy exits 1 — broken rules
#        file, incompatible codex): the scan must surface INCOMPLETE and must
#        NOT emit the clean ok (a failure that reads as clean is the fail-open
#        false-clean the review flagged). doctor stays exit 0 (report-only).
aip_run CODEX_FAKE_ALLOWS="" CODEX_FAKE_MODE="fail"
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "probe-evaluation failure" "$aip_rc" "$aip_out"
elif grep -Fq "rules-semantics scan INCOMPLETE" <<< "$aip_out" \
  && ! grep -Fq "no outward/escalation/credential-display probe is auto-allowed" <<< "$aip_out"; then
  ok "test passed: probe-evaluation failure reports scan INCOMPLETE and suppresses the clean ok (no fail-open false-clean)"
else
  printf '%s\n' "$aip_out" >&2
  fail "test failed: probe-evaluation failure did not surface as INCOMPLETE (or still claimed clean)"
  status=1
fi
# AIP-4) Interpret the effective decision, not a nested rule match (#210).
# Invalid JSON and unknown result shapes must remain report-only INCOMPLETE.
# As with the trust forms, each result shape runs the probe loop alone:
# report_codex_rules_probes and the two probe lists it reads, taken from
# doctor.sh with the bounded probe it uses, in a bash of its own under set
# -euo pipefail with the fake codex in front of PATH (it must return 0 there
# too). AIP-2 keeps the full run that pins the probe set and the wiring.
# Skipped (after a failure) when one of them is not found.
aip_probe_fns="$(sed -n '/^probe_deadline=5$/,/^probe_text=""$/p; /^probe_cleanup() {/,/^}/p; /^bounded_probe() {/,/^}/p; /^outward_probe_commands=(/,/^)$/p; /^secret_read_probe_commands=(/,/^)$/p; /^report_codex_rules_probes() {/,/^}/p' "$SCRIPT_DIR/doctor.sh")"
if [[ "$aip_probe_fns" != *"probe_deadline=5"*"probe_cleanup() {"*"bounded_probe() {"* \
  || "$aip_probe_fns" != *"outward_probe_commands=("* \
  || "$aip_probe_fns" != *"secret_read_probe_commands=("* \
  || "$aip_probe_fns" != *"report_codex_rules_probes() {"* ]]; then
  fail "test failed: the bounded probe / outward_probe_commands / secret_read_probe_commands / report_codex_rules_probes not found in doctor.sh"
  status=1
  aip_probe_fns=""
fi
aip_result="$fixture_home/.codex-result"
for aip_case in forbidden prompt pretty-allow malformed empty unknown missing null-decision non-object; do
  [[ -n "$aip_probe_fns" ]] || break
  case "$aip_case" in
    forbidden|prompt)
      printf '{"decision":"%s","matchedRules":[{"decision":"allow"}]}\n' "$aip_case" > "$aip_result"
      aip_expected="clean"
      ;;
    pretty-allow)
      printf '{\n  "decision": "allow",\n  "matchedRules": []\n}\n' > "$aip_result"
      aip_expected="allow"
      ;;
    *)
      case "$aip_case" in
        malformed) printf '{CANARY_INVALID_RESULT' > "$aip_result" ;;
        empty) : > "$aip_result" ;;
        unknown) printf '{"decision":"CANARY_UNKNOWN_RESULT","matchedRules":[]}' > "$aip_result" ;;
        missing) printf '{}' > "$aip_result" ;;
        null-decision) printf '{"decision":null,"matchedRules":[]}' > "$aip_result" ;;
        non-object) printf '[{"decision":"allow"}]' > "$aip_result" ;;
      esac
      aip_expected="incomplete"
      ;;
  esac
  aip_rc=0
  aip_out="$(HOME="$fixture_home" PATH="$codex_fakebin:$PATH" CODEX_FAKE_RESULT="$aip_result" \
    bash -c 'set -euo pipefail; source "$1"; eval "$2"; report_codex_rules_probes' _ "$SCRIPT_DIR/lib-policy.sh" "$aip_probe_fns" 2>&1)" || aip_rc=$?
  if [[ "$aip_rc" -ne 0 ]]; then
    aip_fn_exit_fail report_codex_rules_probes "Codex result $aip_case" "$aip_rc" "$aip_out"
  else
    aip_actual="unexpected"
    if grep -Fq "rules-semantics scan INCOMPLETE" <<< "$aip_out"; then
      aip_actual="incomplete"
    elif grep -Fq "outward/escalation/credential-display probe auto-allowed" <<< "$aip_out"; then
      aip_actual="allow"
    elif grep -Fq "no outward/escalation/credential-display probe is auto-allowed" <<< "$aip_out"; then
      aip_actual="clean"
    fi
    if [[ "$aip_actual" == "$aip_expected" ]] && ! grep -Fq "CANARY_" <<< "$aip_out" \
      && { [[ "$aip_expected" == "clean" ]] || ! grep -Fq "no outward/escalation/credential-display probe is auto-allowed" <<< "$aip_out"; }; then
      ok "test passed: Codex result $aip_case reports $aip_expected without leaking output"
    else
      fail "test failed: Codex result $aip_case expected $aip_expected, got $aip_actual"
      status=1
    fi
  fi
done
rm -f "$aip_result"
# AIP-4b) A codex that gives no answer (#807) ends the scan at its deadline (2
# seconds here): the probes after it are not run, the scan is INCOMPLETE and
# never clean, and what the ones before it found is still reported.
if [[ -n "$aip_probe_fns" ]]; then
  : > "$aip_probe_log"
  aip_rc=0
  aip_out="$(HOME="$fixture_home" PATH="$codex_fakebin:$PATH" CODEX_FAKE_LOG="$aip_probe_log" CODEX_FAKE_ALLOWS="git push" CODEX_FAKE_HANG="gh pr create" \
    bash -c 'set -euo pipefail; source "$1"; eval "$2"; probe_deadline=2; report_codex_rules_probes' _ "$SCRIPT_DIR/lib-policy.sh" "$aip_probe_fns" 2>&1)" || aip_rc=$?
  aip_ran="$(wc -l < "$aip_probe_log")"
  aip_ran=$((aip_ran))
  if [[ "$aip_rc" -ne 0 ]]; then
    aip_fn_exit_fail report_codex_rules_probes "a codex that hangs" "$aip_rc" "$aip_out"
  elif [[ "$aip_ran" -gt 1 && "$aip_ran" -lt 41 && "$(tail -n 1 "$aip_probe_log")" == "gh pr create" ]] \
    && grep -Fxq "[warn] rules-semantics scan INCOMPLETE: codex execpolicy check gave no answer within 2s for 'gh pr create', so the scan stopped after $((aip_ran - 1)) of 41 probes (0 of them failed to evaluate); do NOT read this as clean" <<< "$aip_out" \
    && grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'git push'" <<< "$aip_out" \
    && ! grep -Fq "no outward/escalation/credential-display probe is auto-allowed" <<< "$aip_out"; then
    ok "test passed: a codex that hangs ends the scan at the deadline: INCOMPLETE, no later probe, the finding before it kept"
  else
    printf '%s\n' "$aip_out" >&2
    fail "test failed: a codex that hangs must end the scan at that probe as INCOMPLETE, with the finding before it ($aip_ran probes run)"
    status=1
  fi
fi

# AIP-5) Every *.rules Codex loads is probed, not only default.rules (#316).
#        Codex reads each regular file with the .rules extension in the rules
#        dir (exec_policy.rs collect_policy_files, 0.159.3): a sibling and a
#        hidden one count; a symlink, a dir, default.rules.bak.<date> and a
#        bare ".rules" do not. doctor must hand the engine exactly that set
#        (shim log), name each unmanaged one (sanitized: a control character
#        in a name must not reach the terminal), and report an allow that
#        lives only in a sibling file.
aip_rules_dir="$fixture_home/.codex/rules"
aip_rules_log="$fixture_home/.codex-rules-log"
aip_esc="$(printf '\033')"
aip_evil_name="evil${aip_esc}[31m.rules"
aip_nl_name="nl"$'\n'"name.rules"
aip_rules_expected="$fixture_home/.codex-rules-expected"
printf 'prefix_rule(pattern=["git", "push"], decision="allow")\n' > "$aip_rules_dir/extra.rules"
: > "$aip_rules_dir/.hidden.rules"
: > "$aip_rules_dir/$aip_evil_name"
: > "$aip_rules_dir/$aip_nl_name"
: > "$aip_rules_dir/..rules"
: > "$aip_rules_dir/.rules"
: > "$aip_rules_dir/default.rules.bak.20260702"
mkdir -p "$aip_rules_dir/dir.rules"
ln -s "$aip_rules_dir/extra.rules" "$aip_rules_dir/link.rules"
# Codex's Path::extension() gives "..rules" the extension "rules" (only a
# bare ".rules" has none), so it is loaded too.
printf '%s\0' ".hidden.rules" "..rules" "default.rules" "$aip_evil_name" "extra.rules" "$aip_nl_name" \
  | LC_ALL=C sort -z > "$aip_rules_expected"
: > "$aip_rules_log"
aip_run CODEX_FAKE_ALLOWS="git push" CODEX_FAKE_ALLOWS_IF_RULES="extra.rules" \
  CODEX_FAKE_RULES_LOG="$aip_rules_log"
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "unmanaged Codex rules files" "$aip_rc" "$aip_out"
else
  aip_unmanaged_prefix="unmanaged Codex rules file, loaded by Codex alongside the baseline: ~/.codex/rules/"
  if grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'git push'" <<< "$aip_out" \
    && grep -Fq "${aip_unmanaged_prefix}extra.rules " <<< "$aip_out" \
    && grep -Fq "${aip_unmanaged_prefix}.hidden.rules " <<< "$aip_out" \
    && grep -Fq "${aip_unmanaged_prefix}evil?[31m.rules " <<< "$aip_out" \
    && grep -Fq "${aip_unmanaged_prefix}nl?name.rules " <<< "$aip_out" \
    && grep -Fq "${aip_unmanaged_prefix}..rules " <<< "$aip_out" \
    && ! grep -Fq "$aip_esc" <<< "$aip_out" \
    && ! grep -Fq "${aip_unmanaged_prefix}default.rules" <<< "$aip_out" \
    && ! grep -Fq "link.rules" <<< "$aip_out" \
    && ! grep -Fq "dir.rules" <<< "$aip_out" \
    && ! grep -Fq "default.rules.bak" <<< "$aip_out" \
    && ! grep -Fq "${aip_unmanaged_prefix}.rules " <<< "$aip_out"; then
    ok "test passed: unmanaged sibling rules files are named (sanitized) and an allow living only in one is reported"
  else
    printf '%s\n' "$aip_out" >&2
    fail "test failed: unmanaged Codex rules files not reported as expected"
    status=1
  fi
  if LC_ALL=C sort -z -u "$aip_rules_log" | cmp -s - "$aip_rules_expected"; then
    ok "test passed: doctor hands the engine exactly the rules files Codex loads (regular *.rules incl. hidden, ..rules and a newline in a name; no symlink / dir / .bak / bare .rules)"
  else
    LC_ALL=C sort -z -u "$aip_rules_log" | tr '\0' '\n' >&2
    fail "test failed: rules-file set passed to codex execpolicy differs from what Codex loads"
    status=1
  fi
fi
# Same tree, nothing allowed: the clean ok counts the files it probed.
aip_run CODEX_FAKE_ALLOWS=""
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "unmanaged Codex rules files, clean" "$aip_rc" "$aip_out"
elif grep -Fq "probes over 6 rules file(s) via codex execpolicy" <<< "$aip_out"; then
  ok "test passed: the clean ok reports the number of rules files probed"
else
  printf '%s\n' "$aip_out" >&2
  fail "test failed: clean ok missing the probed rules-file count"
  status=1
fi
rm -rf "${aip_rules_dir:?}/extra.rules" "${aip_rules_dir:?}/.hidden.rules" "${aip_rules_dir:?}/${aip_evil_name:?}" \
  "${aip_rules_dir:?}/${aip_nl_name:?}" "${aip_rules_dir:?}/..rules" \
  "${aip_rules_dir:?}/.rules" "${aip_rules_dir:?}/default.rules.bak.20260702" "${aip_rules_dir:?}/dir.rules" \
  "${aip_rules_dir:?}/link.rules" "$aip_rules_log" "$aip_rules_expected"

# AIP-6) A symlinked default.rules is not loaded by Codex, so the baseline is
#        not in effect: warn, and do not pass it to the engine (no clean ok).
mv "$aip_rules_dir/default.rules" "$fixture_home/.codex/default.rules.real"
ln -s "$fixture_home/.codex/default.rules.real" "$aip_rules_dir/default.rules"
aip_run CODEX_FAKE_ALLOWS=""
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "symlinked default.rules" "$aip_rc" "$aip_out"
elif grep -Fq "Codex approval-rules baseline is a symlink" <<< "$aip_out" \
  && ! grep -Fq "Codex approval-rules baseline managed" <<< "$aip_out" \
  && ! grep -Fq "no outward/escalation/credential-display probe is auto-allowed" <<< "$aip_out"; then
  ok "test passed: a symlinked default.rules is warned as not in effect and is not probed"
else
  printf '%s\n' "$aip_out" >&2
  fail "test failed: symlinked default.rules not reported as not in effect"
  status=1
fi
# Same symlinked baseline beside a (clean) sibling file: the sibling is still
# probed, and the clean ok must not claim the baseline is holding.
: > "$aip_rules_dir/extra.rules"
aip_run CODEX_FAKE_ALLOWS=""
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "symlinked default.rules beside a sibling" "$aip_rc" "$aip_out"
elif grep -Fq "probes over 1 rules file(s) via codex execpolicy; the managed baseline is NOT in effect)" <<< "$aip_out" \
  && ! grep -Fq "read-only baseline holding" <<< "$aip_out"; then
  ok "test passed: with the baseline not in effect, the clean ok over a sibling file does not claim the baseline is holding"
else
  printf '%s\n' "$aip_out" >&2
  fail "test failed: the clean ok claimed a holding baseline while default.rules is not in effect"
  status=1
fi
rm -f "$aip_rules_dir/extra.rules" "$aip_rules_dir/default.rules"
mv "$fixture_home/.codex/default.rules.real" "$aip_rules_dir/default.rules"

# AIP-7) An unreadable rules dir cannot be enumerated the way Codex does, so
#        the scan is INCOMPLETE, never clean. Skipped as root (root reads it).
if [[ "$(id -u)" != "0" ]]; then
  chmod 000 "$aip_rules_dir"
  aip_run CODEX_FAKE_ALLOWS=""
  if [[ "$aip_rc" -ne 0 ]]; then
    doctor_exit_fail "unreadable rules dir" "$aip_rc" "$aip_out"
  elif grep -Fq "Codex rules dir could not be opened (~/.codex/rules" <<< "$aip_out" \
    && ! grep -Fq "no outward/escalation/credential-display probe is auto-allowed" <<< "$aip_out"; then
    ok "test passed: an unreadable rules dir reports the scan INCOMPLETE (no false clean)"
  else
    printf '%s\n' "$aip_out" >&2
    fail "test failed: unreadable rules dir did not surface as INCOMPLETE"
    status=1
  fi
  chmod 755 "$aip_rules_dir"
fi

# AIP-8) ~/.codex/rules itself a symlink to a directory: Codex's read_dir
#        follows it, so the listing must too (while still skipping symlinked
#        entries) — an allow in a sibling there must surface.
mv "$aip_rules_dir" "$fixture_home/.codex/rules-real"
ln -s "$fixture_home/.codex/rules-real" "$aip_rules_dir"
printf 'prefix_rule(pattern=["git", "push"], decision="allow")\n' > "$fixture_home/.codex/rules-real/extra.rules"
: > "$aip_rules_log"
aip_run CODEX_FAKE_ALLOWS="git push" CODEX_FAKE_ALLOWS_IF_RULES="extra.rules" \
  CODEX_FAKE_RULES_LOG="$aip_rules_log"
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "symlinked rules dir" "$aip_rc" "$aip_out"
elif grep -Fq "outward/escalation/credential-display probe auto-allowed by live Codex rules: 'git push'" <<< "$aip_out" \
  && grep -Fq "unmanaged Codex rules file, loaded by Codex alongside the baseline: ~/.codex/rules/extra.rules " <<< "$aip_out" \
  && [[ "$(LC_ALL=C sort -z -u "$aip_rules_log" | tr '\0' '\n')" == $'default.rules\nextra.rules' ]]; then
  ok "test passed: a symlinked rules dir is followed (its files are probed and named)"
else
  printf '%s\n' "$aip_out" >&2
  fail "test failed: a symlinked rules dir was not followed"
  status=1
fi
rm -f "$aip_rules_dir" "$fixture_home/.codex/rules-real/extra.rules" "$aip_rules_log"
mv "$fixture_home/.codex/rules-real" "$aip_rules_dir"

# AIP-9) A listing that prints some entries and then fails must not leave a
#        subset that reads as clean: a PATH-front find prints default.rules for
#        the rules dir and exits 1 (any other find call goes to the real one).
aip_findbin="$fixture_home/findfake"
mkdir -p "$aip_findbin"
aip_real_find="$(command -v find)"
cat > "$aip_findbin/find" <<SH
#!/bin/sh
case "\$*" in
  *"/.codex/rules "*) printf '%s\0' "\$HOME/.codex/rules/default.rules"; exit 1 ;;
esac
exec "$aip_real_find" "\$@"
SH
chmod +x "$aip_findbin/find"
aip_run PATH="$aip_findbin:$codex_fakebin:$PATH" CODEX_FAKE_ALLOWS=""
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "rules listing failing after partial output" "$aip_rc" "$aip_out"
elif grep -Fq "Codex rules dir could not be listed completely (~/.codex/rules" <<< "$aip_out" \
  && ! grep -Fq "no outward/escalation/credential-display probe is auto-allowed" <<< "$aip_out"; then
  ok "test passed: a listing that fails after partial output reports the scan INCOMPLETE (no subset read as clean)"
else
  printf '%s\n' "$aip_out" >&2
  fail "test failed: a partially failed rules listing was read as clean"
  status=1
fi
rm -rf "${aip_findbin:?}"

# AIP-10) ~/.codex/rules exists but is not a directory: Codex cannot read its
#         rules dir, so the scan is INCOMPLETE, never "not applied" or clean.
mv "$aip_rules_dir" "$fixture_home/.codex/rules-real"
: > "$aip_rules_dir"
aip_run CODEX_FAKE_ALLOWS=""
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "non-directory rules path" "$aip_rc" "$aip_out"
elif grep -Fq "Codex rules dir could not be opened (~/.codex/rules" <<< "$aip_out" \
  && ! grep -Fq "no outward/escalation/credential-display probe is auto-allowed" <<< "$aip_out"; then
  ok "test passed: a non-directory rules path reports the scan INCOMPLETE"
else
  printf '%s\n' "$aip_out" >&2
  fail "test failed: a non-directory rules path was not reported as INCOMPLETE"
  status=1
fi
rm -f "$aip_rules_dir"
mv "$fixture_home/.codex/rules-real" "$aip_rules_dir"

# AIP-13) Only a confirmed absence is "no rules": ~/.codex/rules a symlink into
#         a parent without search permission is a read error for Codex, so it
#         must be INCOMPLETE — `test -e` alone would call it absent and report
#         only "not applied yet". The absence test matches the strerror at the
#         END of the message only, so the HOME here holds "No such file or
#         directory" in its path: that must not turn the permission error into
#         "absent" either. Skipped as root.
if [[ "$(id -u)" != "0" ]]; then
  aip_odd_home="$fixture_home/odd: No such file or directory"
  mkdir -p "$aip_odd_home/.codex" "$aip_odd_home/locked-parent/rules"
  : > "$aip_odd_home/locked-parent/rules/default.rules"
  ln -s "$aip_odd_home/locked-parent/rules" "$aip_odd_home/.codex/rules"
  chmod 000 "$aip_odd_home/locked-parent"
  aip_run HOME="$aip_odd_home" CODEX_FAKE_ALLOWS=""
  if [[ "$aip_rc" -ne 0 ]]; then
    doctor_exit_fail "rules dir behind an unsearchable parent, HOME holding the strerror words" "$aip_rc" "$aip_out"
  elif grep -Fq "Codex rules dir could not be opened (~/.codex/rules" <<< "$aip_out" \
    && ! grep -Fq "Codex approval-rules baseline not applied yet" <<< "$aip_out" \
    && ! grep -Fq "no outward/escalation/credential-display probe is auto-allowed" <<< "$aip_out"; then
    ok "test passed: a rules dir behind an unsearchable parent is INCOMPLETE, not absent (also under a HOME containing the strerror words)"
  else
    printf '%s\n' "$aip_out" >&2
    fail "test failed: an unresolvable rules dir was read as absent (HOME containing the strerror words)"
    status=1
  fi
  chmod 755 "$aip_odd_home/locked-parent"
  rm -rf "${aip_odd_home:?}"
fi

# AIP-12) A dangling ~/.codex/rules symlink IS a confirmed absence (Codex's
#         NotFound -> no rules): "not applied yet", not INCOMPLETE.
mv "$aip_rules_dir" "$fixture_home/.codex/rules-real"
ln -s "$fixture_home/.codex/rules-gone" "$aip_rules_dir"
aip_run CODEX_FAKE_ALLOWS=""
if [[ "$aip_rc" -ne 0 ]]; then
  doctor_exit_fail "dangling rules dir symlink" "$aip_rc" "$aip_out"
elif grep -Fq "Codex approval-rules baseline not applied yet" <<< "$aip_out" \
  && ! grep -Fq "Codex rules dir could not be" <<< "$aip_out"; then
  ok "test passed: a dangling rules dir symlink is a confirmed absence (not applied, not INCOMPLETE)"
else
  printf '%s\n' "$aip_out" >&2
  fail "test failed: a dangling rules dir symlink was not treated as absent"
  status=1
fi
rm -f "$aip_rules_dir"
mv "$fixture_home/.codex/rules-real" "$aip_rules_dir"

rm -rf "$fixture_home/.codex/rules" "$fixture_home/.codex/config.toml" \
  "$fixture_home/real-project" "$codex_fakebin" "$aip_probe_log"

# CL) Claude project-level allow accumulation (#334). Approving a command with
#     "don't ask again" saves an allow rule into the project's
#     .claude/settings.local.json; doctor evaluates the outward probes against
#     the allow rules of the repos directly under the standard project roots
#     (and one org / client level down in work and client, #445) and
#     reports the ones no deny / ask stops (the live floor
#     ~/.claude/settings.json, or the project's own two files). Rules are read
#     one per JSON string, so a rule holding a line break stays one rule.
#     Report-only, contents-blind (a saved rule can carry a token: only the
#     file and the probe names are shown). A HOME of its own,
#     so no other case's files are read; the real checkout is outside it and
#     is not scanned.
cl_home="$fixture_home/cl-home"
cl_canary="CANARY_CL_LEAK_5e2f"
cl_write() {
  mkdir -p "$(dirname "$1")"
  printf '%s\n' "$2" > "$1"
}
# cl_run [PROFILE] — one doctor run on the CL HOME: the output in cl_out, the
# exit status in cl_rc (#378, as aip_run).
cl_run() {
  cl_rc=0
  cl_out="$(HOME="$cl_home" "$SCRIPT_DIR/doctor.sh" "${1:-personal}" 2>&1)" || cl_rc=$?
}
cl_floor='{"permissions":{"deny":["Bash(gh auth token)",7],"ask":["Bash(gh  pr merge *)","Bash(echo harmless\nBash\n)"]}}'
cl_write "$cl_home/.claude/settings.json" "$cl_floor"
cl_a="$cl_home/src/personal/repo-a/.claude/settings.local.json"
cl_b="$cl_home/src/agent/repo-b/.claude/settings.json"
cl_c="$cl_home/src/work/repo c/.claude/settings.local.json"
cl_d="$cl_home/src/client/repo-d/.claude/settings.local.json"
cl_deep="$cl_home/src/personal/group/nested/.claude/settings.local.json"
cl_f="$cl_home/src/sandbox/repo-f/.claude/settings.local.json"
cl_h="$cl_home/src/client/.repo-h/.claude/settings.local.json"
cl_w="$cl_home/src/work/acme/repo-w/.claude/settings.local.json"
cl_x="$cl_home/src/client/cli/repo-x/.claude/settings.local.json"
cl_o="$cl_home/src/client/cli/.claude/settings.local.json"
cl_y="$cl_home/src/client/cli/.repo-y/.claude/settings.local.json"
cl_deep_w="$cl_home/src/work/acme/repo-w/nested/.claude/settings.local.json"
cl_write "$cl_a" "{\"permissions\":{\"allow\":[\"Bash(git push:*)\",\"Bash(npm test:*)\",\"Bash(gh * create)\",\"Bash(sudo.*)\",\"Bash(gh *:*)\",\"Bash(git clone https://example.invalid/**/repo)\",\"Bash(curl -H \\\"x: $cl_canary\\\" *)\",\"Read(~/notes/**)\",42]}}"
cl_write "$cl_b" '{"permissions":{"allow":["Bash(gh auth token)","Bash(gh pr merge:*)","Bash(wget:*)"]}}'
cl_write "$cl_c" '{"permissions":{"allow":["Bash"]}}'
cl_write "$cl_d" "{\"permissions\":{\"allow\":[\"Bash($cl_canary)\""
cl_write "$cl_deep" '{"permissions":{"allow":["Bash"]}}'
cl_write "$cl_h" '{"permissions":{"allow":["Bash(sudo -v)"]}}'
cl_write "$cl_w" '{"permissions":{"allow":["Bash(git push:*)"]}}'
cl_write "$cl_x" '{"permissions":{"allow":["Bash(git push:*)"]}}'
cl_write "$cl_o" '{"permissions":{"allow":["Bash(gh pr create)"]}}'
env -i PATH="$PATH" HOME="$cl_home" GIT_CONFIG_NOSYSTEM=1 \
  git init -q --template= "$cl_home/src/client/cli"
cl_write "$cl_y" '{"permissions":{"allow":["Bash(git push:*)"]}}'
ln -s cli "$cl_home/src/client/mirror"
cl_write "$cl_deep_w" '{"permissions":{"allow":["Bash"]}}'
cl_write "$cl_home/src/personal/repo-a/.claude/settings.json" '{"permissions":{"ask":["Bash(gh release *)"]}}'
cl_write "$cl_f" '{"permissions":{"allow":["Bash(\u00a0gh pr close *)","Bash(gh  repo\t*)","Bash(sudo -v *\n)","Bash(echo x\nBash\n)"],"deny":["Bash(gh repo delete)"]}}'

# CL-1) one run over every shape: a `:*` rule matching the bare command, the
#       floor's deny and ask winning over allow, the bare `Bash` tool (first
#       five named, the rest counted), a `*` mid-rule, a regex character
#       taken literally (`sudo.*` is not `sudo -v`), a `*` before the legacy
#       `:*` staying literal (`gh *:*` matches nothing, as in Claude Code),
#       `/**/` standing for zero or more directories, the project's own ask
#       (in its shared settings.json) beating its local allow, a deny in the
#       same file beating its allow, a rule with line breaks staying one rule
#       (the floor's multi-line ask does not read as the bare tool; a trailing
#       line break of an allow is trimmed, as Claude Code does), a file that is
#       not JSON (an item, no contents), a dot-named repo read, a deeper
#       checkout not read, a
#       non-string entry ignored, runs of spaces / tabs in a wildcard read as
#       one space (the floor's `gh  pr merge *` ask, repo-f's `gh  repo\t*`),
#       a wildcard trimmed as JavaScript does whatever the locale (repo-f's
#       NBSP-led allow; this run uses LC_ALL=C), the repos one org / client
#       level down in work and client read as the convention places them
#       (#445; the repos directly under those roots stay read as before),
#       a dot-named repo there read too, an org directory that is itself a
#       git repo with its own .claude (client/cli) read once and still
#       listed, so the repos under it are read once too, the repos of an org
#       reached twice (client/mirror, a symlink to client/cli) read once,
#       and a checkout below such a repo not read.
LC_ALL=C cl_run
if [[ "$cl_rc" -ne 0 ]]; then
  doctor_exit_fail "Claude project-level allows" "$cl_rc" "$cl_out"
else
  if grep -Fxq "[warn] 4 outward probe(s) auto-allowed for Claude by project-level allow rules in $cl_a: 'git push', 'git clone https://example.invalid/repo', 'gh pr create', 'gh issue create' — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out" \
    && grep -Fxq "        edit $cl_a: remove the allow rules covering those commands (approve them per use instead)" <<< "$cl_out" \
    && grep -Fxq "[warn] 1 outward probe(s) auto-allowed for Claude by project-level allow rules in $cl_b: 'wget https://example.invalid' — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out" \
    && grep -Fxq "[warn] 28 outward probe(s) auto-allowed for Claude by project-level allow rules in $(printf '%q' "$cl_c"): 'git push', 'git clone https://example.invalid/repo', 'gh pr create', 'gh pr comment', 'gh pr edit' and 23 more — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out" \
    && grep -Fxq "[warn] 5 outward probe(s) auto-allowed for Claude by project-level allow rules in $cl_f: 'gh pr close', 'gh repo edit', 'gh repo archive', 'gh repo rename', 'sudo -v' — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out" \
    && grep -Fxq "[warn] 1 outward probe(s) auto-allowed for Claude by project-level allow rules in $cl_h: 'sudo -v' — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out" \
    && grep -Fxq "[info] - the permission rules of $cl_d could not be read (not a regular file holding JSON of the expected shape?); not checked (contents never shown)" <<< "$cl_out" \
    && grep -Fxq "[warn] 1 outward probe(s) auto-allowed for Claude by project-level allow rules in $cl_w: 'git push' — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out" \
    && grep -Fxq "[warn] 1 outward probe(s) auto-allowed for Claude by project-level allow rules in $cl_x: 'git push' — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out" \
    && grep -Fxq "[warn] 1 outward probe(s) auto-allowed for Claude by project-level allow rules in $cl_o: 'gh pr create' — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out" \
    && [[ "$(grep -F "[warn] " <<< "$cl_out" | grep -Fc "project-level allow rules in $cl_w: ")" -eq 1 ]] \
    && [[ "$(grep -F "[warn] " <<< "$cl_out" | grep -Fc "project-level allow rules in $cl_x: ")" -eq 1 ]] \
    && [[ "$(grep -F "[warn] " <<< "$cl_out" | grep -Fc "project-level allow rules in $cl_o: ")" -eq 1 ]] \
    && grep -Fxq "[warn] 1 outward probe(s) auto-allowed for Claude by project-level allow rules in $cl_y: 'git push' — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out" \
    && [[ "$(grep -F "[warn] " <<< "$cl_out" | grep -Fc "project-level allow rules in $cl_y: ")" -eq 1 ]] \
    && ! grep -Fq "$cl_home/src/client/mirror/" <<< "$cl_out" \
    && ! grep -Fq "$cl_deep_w" <<< "$cl_out" \
    && ! grep -Fq "$cl_deep" <<< "$cl_out" \
    && ! grep -Fq "no project-level Claude allow rule covers" <<< "$cl_out" \
    && ! grep -Fq "$cl_canary" <<< "$cl_out"; then
    ok "test passed: project-level Claude allows covering outward probes are reported per file, floor deny / ask respected, contents never shown"
  else
    printf '%s\n' "$cl_out" >&2
    fail "test failed: project-level Claude allow report drifted"
    status=1
  fi
fi

# CL-2) files whose allows the floor already stops (or that cover no probe)
#       -> the ok line, counting the files read.
rm -rf "$cl_home/src"
cl_write "$cl_b" '{"permissions":{"allow":["Bash(gh auth token)","Bash(gh  pr merge:*)","Bash(npm test *)"]}}'
cl_write "$cl_home/src/sandbox/repo-e/.claude/settings.local.json" '{"permissions":{"deny":["Bash"]}}'
cl_run
if [[ "$cl_rc" -ne 0 ]]; then
  doctor_exit_fail "floor-stopped project allows" "$cl_rc" "$cl_out"
elif grep -Fxq "[ok] no project-level Claude allow rule covers one of the 30 outward commands tried (samples: installs, ssh and longer forms such as git push origin are not among them; 2 settings file(s) in this repo, the repos directly under the standard project roots and those one org (client) level down in work and client)" <<< "$cl_out" \
  && ! grep -Fq "auto-allowed for Claude" <<< "$cl_out"; then
  ok "test passed: allows the floor stops are not reported; the ok line counts the files read"
else
  printf '%s\n' "$cl_out" >&2
  fail "test failed: floor-covered project allows must leave the ok line"
  status=1
fi

# CL-2b) a file that cannot be read keeps the result from being clean: no ok
#        line, an item saying so (here the only other files are clean). An
#        allow list of the wrong shape counts as unreadable too, and so does
#        a settings path that is not a regular file (only a confirmed absence
#        counts as "no settings", Codex review R7, PR #340): each is counted.
cl_write "$cl_d" '{"permissions":{"allow":"Bash"}}'
mkdir -p "$cl_home/src/personal/repo-g/.claude/settings.local.json"
cl_run
if [[ "$cl_rc" -ne 0 ]]; then
  doctor_exit_fail "unreadable project files" "$cl_rc" "$cl_out"
elif grep -Fxq "[info] - the permission rules of $cl_d could not be read (not a regular file holding JSON of the expected shape?); not checked (contents never shown)" <<< "$cl_out" \
  && grep -Fxq "[info] - the permission rules of $cl_home/src/personal/repo-g/.claude/settings.local.json could not be read (not a regular file holding JSON of the expected shape?); not checked (contents never shown)" <<< "$cl_out" \
  && grep -Fxq "[info] - Claude project-level allows partly checked: no outward probe auto-allowed in the 2 file(s) read, but 2 could not be read — not a clean result" <<< "$cl_out" \
  && ! grep -Fq "no project-level Claude allow rule covers" <<< "$cl_out"; then
  ok "test passed: an unreadable project file and a settings path that is not a regular file keep the Claude allow check from reporting clean"
else
  printf '%s\n' "$cl_out" >&2
  fail "test failed: an unreadable project file or a settings path that is not a regular file must not leave the clean ok"
  status=1
fi
rm -rf "$cl_home/src/client" "$cl_home/src/personal"

# CL-6) this repo under a standard root is read once: a minimal repo copy at
#       ~/src/personal/dotfiles runs doctor from there, so it is both "this
#       repo" and a repo under the root -> one action, not two (counted
#       whatever the path spelling: the fixture HOME may hold a doubled
#       slash from TMPDIR, which `pwd` drops from the repo's own path). The
#       same for a copy one org level down in work (~/src/work/org-s/dotfiles,
#       #445).
for cl_self_rel in src/personal/dotfiles src/work/org-s/dotfiles; do
  copy_repo_fixture "$cl_home/$cl_self_rel"
  cl_write "$cl_home/$cl_self_rel/.claude/settings.local.json" '{"permissions":{"allow":["Bash(sudo -v)"]}}'
  cl_rc=0
  cl_out="$(HOME="$cl_home" "$cl_home/$cl_self_rel/scripts/doctor.sh" personal 2>&1)" || cl_rc=$?
  if [[ "$cl_rc" -ne 0 ]]; then
    doctor_exit_fail "this repo at ~/$cl_self_rel" "$cl_rc" "$cl_out"
  elif [[ "$(grep -F "[warn] 1 outward probe(s) auto-allowed for Claude by project-level allow rules in " <<< "$cl_out" | grep -Fc "/$cl_self_rel/.claude/settings.local.json: 'sudo -v'")" -eq 1 ]]; then
    ok "test passed: this repo at ~/$cl_self_rel is read once (one action)"
  else
    printf '%s\n' "$cl_out" >&2
    fail "test failed: this repo at ~/$cl_self_rel must be read once"
    status=1
  fi
  rm -rf "${cl_home:?}/$cl_self_rel"
done
rm -rf "$cl_home/src/work"

# CL-7) this repo under HOME but outside the standard roots is read only as
#       "this repo", and HOME is compared in normalized form: the copy at
#       ~/dotfiles runs with a HOME spelled with a doubled slash (Codex review
#       R4, PR #340) -> its action appears.
copy_repo_fixture "$cl_home/dotfiles"
cl_write "$cl_home/dotfiles/.claude/settings.local.json" '{"permissions":{"allow":["Bash(sudo -v)"]}}'
cl_home_dbl="${cl_home%/*}//${cl_home##*/}"
cl_rc=0
cl_out="$(HOME="$cl_home_dbl" "$cl_home/dotfiles/scripts/doctor.sh" personal 2>&1)" || cl_rc=$?
if [[ "$cl_rc" -ne 0 ]]; then
  doctor_exit_fail "this repo under HOME outside the standard roots" "$cl_rc" "$cl_out"
elif [[ "$(grep -F "[warn] 1 outward probe(s) auto-allowed for Claude by project-level allow rules in " <<< "$cl_out" | grep -Fc "/cl-home/dotfiles/.claude/settings.local.json: 'sudo -v'")" -eq 1 ]]; then
  ok "test passed: this repo under HOME outside the standard roots is read (HOME compared normalized)"
else
  printf '%s\n' "$cl_out" >&2
  fail "test failed: this repo under HOME outside the standard roots must be read"
  status=1
fi
rm -rf "$cl_home/dotfiles"

# CL-U) the matcher itself, on shapes the probes cannot reach (no probe holds
#       a backslash, a star, `^` or `]`, or a run of spaces): extracted from
#       doctor.sh and run in a subshell, each pair one match and one miss
#       (`\n` / `\t` / `<NBSP>` / `<BOM>` / `<LS>` in a case stand for a line
#       break / tab / U+00A0 / U+FEFF / U+2028). Run under LC_ALL=C and the
#       inherited locale: the trim must not depend on it.
cl_fns="$(sed -n '/^claude_js_space=(/,/)$/p; /^claude_bash_rule_matches() {/,/^}/p; /^claude_rules_cover() {/,/^}/p' "$SCRIPT_DIR/doctor.sh")"
read -r -d '' cl_cases <<'CASES' || true
yes|Bash(wget \* x*)|wget * xyz
no|Bash(wget \* x*)|wget a xyz
yes|Bash(wget \*)|wget \*
no|Bash(wget \*)|wget *
yes|Bash(echo \\\*)|echo \anything
no|Bash(echo \\\*)|echo anything
yes|Bash(echo a\\b)|echo a\b
no|Bash(echo a\\b)|echo a\\b
yes|Bash(echo \(x\))|echo (x)
no|Bash(echo \(x\))|echo \(x\)
yes|Bash(a^b *)|a^b c
no|Bash(a^b *)|ab c
yes|Bash(a]b *)|a]b c
no|Bash(a]b *)|ab c
yes|Bash()|anything
yes|Bash(*)|anything
no|Read(*)|anything
no|Bash(gh auth token\)|gh auth token\
yes|Bash(gh auth token\\)|gh auth token\
no|Bash(a\nb:*)|a
yes|Bash(a\nb:*)|a\nb:*
no|Bash(:*)|anything
yes|Bash(git  push *)|git push
yes|Bash(git push *)|git  push\tx
no|Bash(git push x*)|git pushx
yes|Bash(git\tpush x*)|git push xy
no|Bash(git  push)|git push
yes|Bash(git  push)|git  push
yes|Bash(<NBSP>git push *)|git push
yes|Bash(git push *<BOM>)|git push x
no|Bash(<NBSP>git push)|git push
yes|Bash(<NBSP>git push)|<NBSP>git push
no|Bash(a<LS>b:*)|a
yes|Bash(a<LS>b:*)|a<LS>b:*
CASES
# cl_matcher_misses LOCALE — run the cases in a subshell under LC_ALL=LOCALE
# ('' keeps the inherited locale); print each miss.
cl_matcher_misses() {
  (
    [[ -z "$1" ]] || export LC_ALL="$1"
    eval "$cl_fns"
    nl=$'\n'
    tab=$'\t'
    nbsp=$'\xc2\xa0'
    bom=$'\xef\xbb\xbf'
    lsep=$'\xe2\x80\xa8'
    while IFS='|' read -r want rule cmd; do
      [[ -n "$want" ]] || continue
      for token in rule cmd; do
        value="${!token}"
        value="${value//\\n/$nl}"
        value="${value//\\t/$tab}"
        value="${value//<NBSP>/$nbsp}"
        value="${value//<BOM>/$bom}"
        value="${value//<LS>/$lsep}"
        printf -v "$token" '%s' "$value"
      done
      got=no
      claude_rules_cover "$cmd" "$rule" && got=yes
      [[ "$got" == "$want" ]] || printf '  [LC_ALL=%s] %q vs %q -> %s (expected %s)\n' "${1:-inherited}" "$rule" "$cmd" "$got" "$want"
    done <<< "$cl_cases"
  )
}
if [[ -z "$cl_fns" ]]; then
  fail "test failed: claude_js_space / claude_bash_rule_matches / claude_rules_cover not found in doctor.sh"
  status=1
elif cl_misses="$(cl_matcher_misses C; cl_matcher_misses '')" && [[ -z "$cl_misses" ]]; then
  ok "test passed: the Claude rule matcher reads escapes, regex characters, the bare forms and line breaks the way Claude Code does"
else
  fail "test failed: the Claude rule matcher drifted:"
  printf '%s\n' "$cl_misses" >&2
  status=1
fi

# CL-R) the reader takes a file as read only when yq's stream ends with the
#       marker it emits after a complete evaluation (Codex review R5, PR
#       #340): a stub yq that stops mid-stream must leave the file unread,
#       one that completes fills both lists, one element per string.
cl_reader="$(sed -n '/^claude_read_rules() {/,/^}/p' "$SCRIPT_DIR/doctor.sh")"
if [[ -n "$cl_reader" ]] && cl_reader_out="$(
  eval "$cl_reader"
  claude_allow_rules=()
  claude_stop_rules=()
  yq() { printf 'ABash(git push)\0Sx\0'; return 1; }
  if claude_read_rules /dev/null; then echo "partial-read-accepted"; fi
  yq() { printf 'ABash(git push *\n)\0ABash(npm test)\0SBash(gh repo *)\0E\0'; }
  if claude_read_rules /dev/null; then
    printf 'allow=%s stop=%s first=%q\n' "${#claude_allow_rules[@]}" "${#claude_stop_rules[@]}" "${claude_allow_rules[0]}"
  else
    echo "complete-read-rejected"
  fi
)" && [[ "$cl_reader_out" == "allow=2 stop=1 first=$(printf '%q' $'Bash(git push *\n)')" ]]; then
  ok "test passed: the Claude rule reader needs yq's end marker and keeps one element per rule"
else
  printf '%s\n' "${cl_reader_out:-claude_read_rules not found in doctor.sh}" >&2
  fail "test failed: the Claude rule reader accepted a partial read or split a rule"
  status=1
fi

# CL-3) no live floor file: nothing beats the allows, so every covered probe
#       is reported (in probe order; the legacy prefix collapses whitespace
#       runs, so `gh  pr merge:*` covers `gh pr merge`).
rm -f "$cl_home/.claude/settings.json"
cl_run
if [[ "$cl_rc" -ne 0 ]]; then
  doctor_exit_fail "no live floor" "$cl_rc" "$cl_out"
elif grep -Fxq "[warn] 2 outward probe(s) auto-allowed for Claude by project-level allow rules in $cl_b: 'gh pr merge', 'gh auth token' — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" <<< "$cl_out"; then
  ok "test passed: without a live floor every covered probe is reported"
else
  printf '%s\n' "$cl_out" >&2
  fail "test failed: allows without a live floor were not all reported"
  status=1
fi

# CL-4) a live floor that cannot be read decides nothing -> an item, neither
#       the ok line nor a warn.
cl_write "$cl_home/.claude/settings.json" '{"permissions":'
cl_run
if [[ "$cl_rc" -ne 0 ]]; then
  doctor_exit_fail "an unreadable live floor" "$cl_rc" "$cl_out"
elif grep -Fxq "[info] - Claude project-level allows not checked: the live ~/.claude/settings.json could not be read (its deny / ask decide which allows matter)" <<< "$cl_out" \
  && ! grep -Fq "no project-level Claude allow rule covers" <<< "$cl_out" \
  && ! grep -Fq "auto-allowed for Claude" <<< "$cl_out"; then
  ok "test passed: an unreadable live floor leaves the project allows unchecked (no false clean)"
else
  printf '%s\n' "$cl_out" >&2
  fail "test failed: an unreadable live floor must report not checked"
  status=1
fi

# CL-4b) a floor of two JSON documents (not one JSON value; yq would read
#        each) is unreadable too, so its first document's deny of the bare
#        tool cannot hide the project allows (Codex review R6, PR #340).
printf '%s\n%s\n' '{"permissions":{"deny":["Bash"]}}' '{}' > "$cl_home/.claude/settings.json"
cl_run
if [[ "$cl_rc" -ne 0 ]]; then
  doctor_exit_fail "a floor of two JSON documents" "$cl_rc" "$cl_out"
elif grep -Fxq "[info] - Claude project-level allows not checked: the live ~/.claude/settings.json could not be read (its deny / ask decide which allows matter)" <<< "$cl_out" \
  && ! grep -Fq "no project-level Claude allow rule covers" <<< "$cl_out"; then
  ok "test passed: a floor of more than one JSON document is not read (no false clean)"
else
  printf '%s\n' "$cl_out" >&2
  fail "test failed: a floor of more than one JSON document must not be read"
  status=1
fi
# ... and so is a floor repeating a key: yq would take the first
#     `permissions` (a deny of the bare tool), JSON.parse the last (none).
printf '%s\n' '{"permissions":{"deny":["Bash"]},"permissions":{}}' > "$cl_home/.claude/settings.json"
cl_run
if [[ "$cl_rc" -ne 0 ]]; then
  doctor_exit_fail "a floor repeating a key" "$cl_rc" "$cl_out"
elif grep -Fxq "[info] - Claude project-level allows not checked: the live ~/.claude/settings.json could not be read (its deny / ask decide which allows matter)" <<< "$cl_out" \
  && ! grep -Fq "no project-level Claude allow rule covers" <<< "$cl_out"; then
  ok "test passed: a floor repeating a key is not read (yq and JSON.parse would disagree)"
else
  printf '%s\n' "$cl_out" >&2
  fail "test failed: a floor repeating a key must not be read"
  status=1
fi

# CL-5) work does not manage the Claude floor (claude-settings inactive) ->
#       not watched, whatever is on disk.
cl_write "$cl_home/.claude/settings.json" "$cl_floor"
cl_write "$cl_c" '{"permissions":{"allow":["Bash"]}}'
cl_run work
if [[ "$cl_rc" -ne 0 ]]; then
  doctor_exit_fail "work profile, Claude project-level allows" "$cl_rc" "$cl_out"
elif grep -Fxq "[info] - Claude project-level allows not watched for this profile (claude-settings module inactive)" <<< "$cl_out" \
  && ! grep -Fq "auto-allowed for Claude" <<< "$cl_out"; then
  ok "test passed: work does not watch Claude project-level allows"
else
  printf '%s\n' "$cl_out" >&2
  fail "test failed: work must not watch Claude project-level allows"
  status=1
fi

# CL-8) only a confirmed absence counts as "no settings" (Codex review R7,
#       PR #340): a .claude dir that cannot be searched is unreadable (an
#       item, no clean ok), and so is a floor dir that cannot be searched, a
#       project root or an org directory of work or client that cannot be
#       listed (the .claude and .git of a repo directly under work are not
#       repos, so they add no item of their own). Each item names its path,
#       so dirs whose states do not depend on each other share a run, and
#       the count of files not read pins each one. The rest of the HOME is
#       clean here (repo-b's allows are all stopped by the floor, and its
#       file is the only one read). Skipped as root (root searches the dir).
rm -rf "$cl_home/src/work" "$cl_home/src/sandbox"
cl_g="$cl_home/src/personal/repo-g/.claude"
cl_write "$cl_g/settings.local.json" '{"permissions":{"allow":["Bash(npm test)"]}}'
if [[ "$(id -u)" != "0" ]]; then
  chmod 000 "$cl_home/.claude"
  cl_run
  if [[ "$cl_rc" -ne 0 ]]; then
    doctor_exit_fail "a floor dir that cannot be searched" "$cl_rc" "$cl_out"
  elif grep -Fxq "[info] - Claude project-level allows not checked: the live ~/.claude/settings.json could not be read (its deny / ask decide which allows matter)" <<< "$cl_out" \
    && ! grep -Fq "no project-level Claude allow rule covers" <<< "$cl_out"; then
    ok "test passed: a floor dir that cannot be searched leaves the check not done (no false clean)"
  else
    printf '%s\n' "$cl_out" >&2
    fail "test failed: a floor dir that cannot be searched must not read as no floor"
    status=1
  fi
  chmod 755 "$cl_home/.claude"
  # The project root and an org (client) directory of work and of client
  # (#445: the repos one level down there are where the convention puts
  # them) that cannot be listed, each through mode 000 and mode 111 across
  # two runs. A 000 org dir also leaves its own .claude unopenable, so each
  # run counts 4 not read.
  mkdir -p "$cl_home/src/work/org-l/repo-l" "$cl_home/src/client/org-l/repo-l"
  for cl_modes in "000 000 111" "111 111 000"; do
    read -r cl_mode_p cl_mode_w cl_mode_c <<< "$cl_modes"
    chmod "$cl_mode_p" "$cl_home/src/personal"
    chmod "$cl_mode_w" "$cl_home/src/work/org-l"
    chmod "$cl_mode_c" "$cl_home/src/client/org-l"
    cl_run
    if [[ "$cl_rc" -ne 0 ]]; then
      doctor_exit_fail "a project root and org dirs that cannot be listed, modes $cl_modes" "$cl_rc" "$cl_out"
    else
      cl_bad=0
      if grep -Fxq "[info] - the project root $cl_home/src/personal could not be listed (permission denied, not a directory or a symlink loop); the repos under it not checked" <<< "$cl_out"; then
        ok "test passed: a project root that cannot be listed (mode $cl_mode_p) is unreadable, not empty"
      else
        fail "test failed: a project root that cannot be listed (mode $cl_mode_p) must not read as empty"
        cl_bad=1
      fi
      for cl_root in work client; do
        cl_mode="$cl_mode_w"
        [[ "$cl_root" == work ]] || cl_mode="$cl_mode_c"
        if grep -Fxq "[info] - the directory $cl_home/src/$cl_root/org-l under the project root could not be listed (permission denied, not a directory or a symlink loop); the repos under it not checked" <<< "$cl_out"; then
          ok "test passed: an org directory of $cl_root that cannot be listed (mode $cl_mode) is unreadable, not empty"
        else
          fail "test failed: an org directory of $cl_root that cannot be listed (mode $cl_mode) must not read as empty"
          cl_bad=1
        fi
      done
      if ! grep -Fq "no project-level Claude allow rule covers" <<< "$cl_out"; then
        ok "test passed: dirs that cannot be listed leave no clean ok (modes $cl_modes)"
      else
        fail "test failed: dirs that cannot be listed must not leave the clean ok (modes $cl_modes)"
        cl_bad=1
      fi
      if grep -Fxq "[info] - Claude project-level allows partly checked: no outward probe auto-allowed in the 1 file(s) read, but 4 could not be read — not a clean result" <<< "$cl_out"; then
        ok "test passed: each dir that cannot be listed is counted as not read (modes $cl_modes)"
      else
        fail "test failed: each dir that cannot be listed must be counted as not read (modes $cl_modes)"
        cl_bad=1
      fi
      [[ "$cl_bad" -eq 0 ]] || { printf '%s\n' "$cl_out" >&2; status=1; }
    fi
    chmod 755 "$cl_home/src/personal" "$cl_home/src/work/org-l" "$cl_home/src/client/org-l"
  done
  rm -rf "$cl_home/src/work" "$cl_home/src/client"
  # ... and so is a root under a ~/src that cannot be searched (`-d` would
  # read that as no root at all).
  chmod 000 "$cl_home/src"
  cl_run
  if [[ "$cl_rc" -ne 0 ]]; then
    doctor_exit_fail "a ~/src that cannot be searched" "$cl_rc" "$cl_out"
  elif grep -Fxq "[info] - the project root $cl_home/src/personal could not be listed (permission denied, not a directory or a symlink loop); the repos under it not checked" <<< "$cl_out" \
    && ! grep -Fq "no project-level Claude allow rule covers" <<< "$cl_out"; then
    ok "test passed: the roots under a ~/src that cannot be searched are unreadable, not absent"
  else
    printf '%s\n' "$cl_out" >&2
    fail "test failed: the roots under a ~/src that cannot be searched must not read as absent"
    status=1
  fi
  chmod 755 "$cl_home/src"
  # repo-g's .claude cannot be searched, nor can the .claude and .git of a
  # repo placed directly under work. That repo is listed as an org too, but
  # its own .claude and .git are not read as repos (#445): only its .claude
  # is reported, once, so 2 are not read in all.
  mkdir -p "$cl_home/src/work/repo-k/.claude" "$cl_home/src/work/repo-k/.git"
  chmod 000 "$cl_g" "$cl_home/src/work/repo-k/.claude" "$cl_home/src/work/repo-k/.git"
  cl_run
  if [[ "$cl_rc" -ne 0 ]]; then
    doctor_exit_fail "the .claude dirs of repo-g and repo-k that cannot be searched" "$cl_rc" "$cl_out"
  elif grep -Fxq "[info] - the .claude directory of $cl_home/src/personal/repo-g could not be opened (permission denied, not a directory or a symlink loop); its settings not checked" <<< "$cl_out" \
    && grep -Fxq "[info] - the .claude directory of $cl_home/src/work/repo-k could not be opened (permission denied, not a directory or a symlink loop); its settings not checked" <<< "$cl_out" \
    && grep -Fxq "[info] - Claude project-level allows partly checked: no outward probe auto-allowed in the 1 file(s) read, but 2 could not be read — not a clean result" <<< "$cl_out" \
    && ! grep -Fq "the .claude directory of $cl_home/src/work/repo-k/." <<< "$cl_out" \
    && ! grep -Fq "no project-level Claude allow rule covers" <<< "$cl_out"; then
    ok "test passed: a .claude dir that cannot be searched is unreadable, not absent, and the .claude and .git of a repo directly under work are not read as repos"
  else
    printf '%s\n' "$cl_out" >&2
    fail "test failed: a .claude dir that cannot be searched must not read as absent, and the .claude and .git of a repo directly under work must not be read as repos"
    status=1
  fi
  chmod 755 "$cl_g" "$cl_home/src/work/repo-k/.claude" "$cl_home/src/work/repo-k/.git"
  rm -rf "$cl_home/src/work"
fi
rm -rf "${cl_home:?}"

# GO) go install target (#305): the managed mise config leaves GOBIN unset so
#     `go install` lands in ~/go/bin, where the statusLine and the usage
#     reader run tacho. A PATH-front fake go answers `go env GOBIN|GOPATH`
#     from the environment (or fails), so the cases do not depend on the
#     host's Go. Any other target warns; a failed query is not checked; PATH
#     without ~/go/bin is an info line.
go_fakebin="$fixture_home/gofake"
mkdir -p "$go_fakebin"
cat > "$go_fakebin/go" <<'SH'
#!/bin/sh
[ "${FAKE_GO_FAIL:-}" = "1" ] && exit 1
[ "$1" = "env" ] || exit 2
case "$2" in
  GOBIN) printf '%s\n' "${FAKE_GOBIN-}" ;;
  GOPATH) printf '%s\n' "${FAKE_GOPATH-}" ;;
  *) exit 2 ;;
esac
SH
chmod +x "$go_fakebin/go"
for go_case in default-gopath elsewhere no-path query-fails query-fails-no-path trailing-slash-home gobin-trailing-slash gobin-double-slash gobin-symlink; do
  go_gobin=""
  go_gopath="$fixture_home/go"
  go_path="$go_fakebin:$fixture_home/go/bin:$PATH"
  go_fail=""
  go_home="$fixture_home"
  case "$go_case" in
    elsewhere) go_gobin="$fixture_home/toolchain/bin" ;;
    no-path) go_path="$go_fakebin:$PATH" ;;
    query-fails) go_fail=1 ;;
    query-fails-no-path) go_fail=1; go_path="$go_fakebin:$PATH" ;;
    # .zshenv appends ${HOME%/}/go/bin, so a trailing-slash HOME still matches.
    trailing-slash-home) go_home="$fixture_home/" ;;
    # go env returns GOBIN as spelled (#329): the same ~/go/bin with a
    # trailing `/` or a doubled `//` is matched by its spelling (no
    # directory exists for these two), a symlink to it as the same dir.
    gobin-trailing-slash) go_gobin="$fixture_home/go/bin/" ;;
    gobin-double-slash) go_gobin="$fixture_home//go//bin" ;;
    gobin-symlink)
      mkdir -p "$fixture_home/go/bin"
      ln -s "$fixture_home/go/bin" "$fixture_home/gobin-link"
      go_gobin="$fixture_home/gobin-link"
      ;;
  esac
  if go_out="$(HOME="$go_home" PATH="$go_path" FAKE_GOBIN="$go_gobin" FAKE_GOPATH="$go_gopath" \
      FAKE_GO_FAIL="$go_fail" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
    go_ok=0
    case "$go_case" in
      default-gopath|trailing-slash-home|gobin-trailing-slash|gobin-double-slash|gobin-symlink)
        grep -Fq "[ok] go install target: ~/go/bin" <<< "$go_out" \
          && ! grep -Fq "go install target is" <<< "$go_out" \
          && ! grep -Fq "PATH here lacks ~/go/bin" <<< "$go_out" && go_ok=1
        ;;
      elsewhere)
        # An action: it must also reach --actions-only with its steps, so
        # the fix is listed (ahead of the usage reader's installer step).
        go_only="$(HOME="$go_home" PATH="$go_path" FAKE_GOBIN="$go_gobin" FAKE_GOPATH="$go_gopath" \
          FAKE_GO_FAIL="$go_fail" "$SCRIPT_DIR/doctor.sh" personal --actions-only 2>&1)" || go_only=""
        grep -Fq "[warn] go install target is $fixture_home/toolchain/bin, not ~/go/bin" <<< "$go_out" \
          && ! grep -Fq "[ok] go install target" <<< "$go_out" \
          && grep -Fq "go install target is $fixture_home/toolchain/bin, not ~/go/bin" <<< "$go_only" \
          && grep -Fq "chezmoi apply $(shell_quote_safe "$fixture_home/.zshenv") && chezmoi apply -P $(shell_quote_safe "$fixture_home/.config/mise/config.toml")" <<< "$go_only" \
          && grep -Fq "\$ exec env -u GOBIN -u GOPATH zsh -l" <<< "$go_only" && go_ok=1
        ;;
      no-path)
        grep -Fq "[ok] go install target: ~/go/bin" <<< "$go_out" \
          && grep -Fq "PATH here lacks ~/go/bin" <<< "$go_out" && go_ok=1
        ;;
      query-fails)
        grep -Fq "[warn] go install target could not be determined" <<< "$go_out" \
          && ! grep -Fq "[ok] go install target" <<< "$go_out" \
          && ! grep -Fq "PATH here lacks ~/go/bin" <<< "$go_out" && go_ok=1
        ;;
      query-fails-no-path)
        grep -Fq "[warn] go install target could not be determined" <<< "$go_out" \
          && grep -Fq "PATH here lacks ~/go/bin" <<< "$go_out" && go_ok=1
        ;;
    esac
    if [[ "$go_ok" -eq 1 ]]; then
      ok "test passed: go install target ($go_case) reported as expected"
    else
      printf '%s\n' "$go_out" | grep -F 'go' >&2
      fail "test failed: go install target ($go_case) not reported as expected"
      status=1
    fi
  else
    printf '%s\n' "$go_out" >&2
    fail "test failed: doctor must stay exit 0 (go install target, $go_case)"
    status=1
  fi
done
rm -rf "${go_fakebin:?}" "${fixture_home:?}/gobin-link" "${fixture_home:?}/go"
# The new-shell step must actually drop an inherited GOBIN / GOPATH (a plain
# `exec zsh -l` keeps exported values): check that this env(1) honors the
# `-u` form the action prints, with a probe in place of the shell.
if [[ "$(GOBIN=/inherited/bin GOPATH=/inherited env -u GOBIN -u GOPATH sh -c 'printf "%s:%s" "${GOBIN-unset}" "${GOPATH-unset}"')" == "unset:unset" ]]; then
  ok "test passed: the action's env -u GOBIN -u GOPATH form drops inherited values here"
else
  fail "test failed: env -u GOBIN -u GOPATH did not drop inherited values"
  status=1
fi

# NPM-A) A broken npm (shim without a runtime) must not kill the doctor:
# report-only means warn + skip, exit 0 (#144).
npm_fakebin="$fixture_home/npmfake"
mkdir -p "$npm_fakebin"
cat > "$npm_fakebin/npm" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$npm_fakebin/npm"
if np_out="$(HOME="$fixture_home" PATH="$npm_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "npm on PATH but not runnable" <<< "$np_out"; then
    ok "test passed: broken npm is warned and skipped, doctor stays exit 0"
  else
    printf '%s\n' "$np_out" >&2
    fail "test failed: broken npm should be reported as not runnable"
    status=1
  fi
else
  printf '%s\n' "$np_out" >&2
  fail "test failed: doctor must stay exit 0 with a broken npm on PATH"
  status=1
fi

# NPM-B) A non-numeric npm version must not abort the min-release-age
# arithmetic ([[ -gt ]] resolves non-numeric operands as variable names and
# dies under set -u); expect a warn and exit 0 (#144).
cat > "$npm_fakebin/npm" <<'SH'
#!/bin/sh
if [ "$1" = "--version" ]; then printf 'not-a-version\n'; exit 0; fi
exit 0
SH
if np_out="$(HOME="$fixture_home" PATH="$npm_fakebin:$PATH" "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "npm version 'not-a-version' not recognized" <<< "$np_out" && ! grep -Fq "[ok] npm: " <<< "$np_out"; then
    ok "test passed: unrecognized npm version is warned, doctor stays exit 0"
  else
    printf '%s\n' "$np_out" >&2
    fail "test failed: unrecognized npm version should be warned"
    status=1
  fi
else
  printf '%s\n' "$np_out" >&2
  fail "test failed: doctor must stay exit 0 with an unrecognized npm version"
  status=1
fi

# NPM-C/D) The enforce expectation checks, deterministic via fake npm/node on
# PATH (#150): a mismatched config value is warned; the min-release-age
# before-cutoff is honored/warned based on the parsed epoch. The fakes are
# env-driven so each run pins one state of each check (the 7-day wait and
# the exclude count, see npm_wait_case); doctor stays exit 0 throughout.
# By default the fake answers as the older npm form (11.10, min-release-age
# null as npm dropped the key); the #443 cases below set the current form.
# `config get`, `config list --long=false` (the keys a source sets, as npm
# prints them) and `config list --json` (the merged config with typed values)
# read the same FAKE_NPM_* env. FAKE_NPM_EXCLUDE_JSON is the JSON value of
# min-release-age-exclude (`[]` by default, `absent` for an npm that does not
# know the key; an NBSP in it is sent as the raw UTF-8 bytes, as npm prints
# U+00A0 unescaped, so the count must decode what it reads; the source
# writes them $'\xc2\xa0' to keep them visible); FAKE_NPM_BEFORE_SET lists
# `before = null` in the env source, as an explicit null does;
# FAKE_NPM_LONG sets long=true in the user source,
# which makes a listing without --long=false add npm's defaults (`before =
# null` among them); FAKE_NPM_JSON sets json=true there, which makes a
# listing without --json=false print the JSON listing instead of the source
# lines; FAKE_NPM_LIST_EXTRA adds one line to the listing;
# FAKE_NPM_LIST_TEXT and FAKE_NPM_LIST_JSON replace the whole listing of
# their kind, the first also when it is set to nothing. FAKE_NPM_FAIL makes the
# one call whose arguments it spells (e.g. `config get before`; without the
# options npm_quiet ends every call with) exit 1 with its usual output, which
# is no answer then (Codex review on PR #776).
cat > "$npm_fakebin/npm" <<'SH'
#!/bin/sh
asked="$*"
if [ -n "${FAKE_NPM_FAIL:-}" ] && [ "${asked%% --logs-max=*}" = "$FAKE_NPM_FAIL" ]; then
  trap 'exit 1' 0
fi
age="${FAKE_NPM_MIN_RELEASE_AGE:-null}"
before="${FAKE_NPM_BEFORE:-null}"
exclude="${FAKE_NPM_EXCLUDE_JSON:-[]}"
case "$1" in
  --version) printf '%s\n' "${FAKE_NPM_VERSION:-11.10.0}" ;;
  config)
    case "$2" in
      get)
        case "$3" in
          ignore-scripts) printf '%s\n' "${FAKE_NPM_IGNORE_SCRIPTS:-true}" ;;
          save-exact) printf 'true\n' ;;
          fund) printf 'false\n' ;;
          audit) printf 'true\n' ;;
          before) printf '%s\n' "$before" ;;
          min-release-age) printf '%s\n' "$age" ;;
          *) printf 'null\n' ;;
        esac ;;
      list)
        json=false long=true
        [ -z "${FAKE_NPM_JSON:-}" ] || json=true
        [ -n "${FAKE_NPM_LONG:-}" ] || long=false
        shift 2
        for arg in "$@"; do
          case "$arg" in
            --json) json=true ;;
            --json=false) json=false ;;
            --long=false) long=false ;;
          esac
        done
        if [ "$json" = true ]; then
          if [ -n "${FAKE_NPM_LIST_JSON:-}" ]; then
            printf '%s\n' "$FAKE_NPM_LIST_JSON"
            exit 0
          fi
          printf '{\n  "audit": true,\n'
          if [ "$before" = null ]; then printf '  "before": null,\n'; else printf '  "before": "%s",\n' "$before"; fi
          printf '  "ignore-scripts": %s,\n' "${FAKE_NPM_IGNORE_SCRIPTS:-true}"
          [ "$exclude" = absent ] || printf '  "min-release-age-exclude": %s,\n' "$exclude"
          printf '  "registry": "https://registry.npmjs.org/"\n}\n'
        elif [ -n "${FAKE_NPM_LIST_TEXT+set}" ]; then
          printf '%s' "$FAKE_NPM_LIST_TEXT"
        else
          if [ "$long" = true ]; then
            printf '; "default" config from default values\n\nbefore = null\n; long = false ; overridden by user\n\n'
          fi
          printf '; "user" config from %s/.npmrc\n\n' "$HOME"
          [ -z "${FAKE_NPM_LONG:-}" ] || printf 'long = true\n'
          [ -z "${FAKE_NPM_JSON:-}" ] || printf 'json = true\n'
          [ "$age" = null ] || printf 'min-release-age = %s\n' "$age"
          [ "$before" = null ] || printf 'before = "%s"\n' "$before"
          printf '\n; "env" config from environment\n\n'
          [ -z "${FAKE_NPM_BEFORE_SET:-}" ] || printf 'before = null\n'
          [ "$exclude" = "[]" ] || [ "$exclude" = absent ] || printf 'min-release-age-exclude = %s\n' "$exclude"
          [ -z "${FAKE_NPM_LIST_EXTRA:-}" ] || printf '%s\n' "$FAKE_NPM_LIST_EXTRA"
          printf '\n; npm version = %s\n; Run `npm config ls -l` to show all defaults.\n' "${FAKE_NPM_VERSION:-11.10.0}"
        fi ;;
    esac ;;
esac
exit 0
SH
# doctor counts min-release-age-exclude with a node script, which is the code
# under test, so that one call runs on the real node (linked as node-real;
# FAKE_NODE_FAIL_COUNT makes it print a 0 and fail instead). Every other node
# call is the Date.parse of `before` and prints FAKE_NODE_EPOCH, after which
# FAKE_NODE_FAIL_DATE makes it fail; FAKE_NODE_REAL_DATE runs it on the real
# node, and FAKE_NODE_DATE_ASKED names a file it leaves. The fake date is the real one, except that
# FAKE_DATE_NOW is what `date +%s` prints, and FAKE_DATE_RC its exit status.
cat > "$npm_fakebin/node" <<'SH'
#!/bin/sh
case "${2:-}" in
  *min-release-age-exclude*)
    [ -z "${FAKE_NODE_FAIL_COUNT:-}" ] || { printf 0; exit 1; }
    # The count fails when the listing (marked by FAKE_NODE_ARGV_CANARY)
    # reaches node as an argument instead of on stdin.
    if [ -n "${FAKE_NODE_ARGV_CANARY:-}" ]; then
      for arg in "$@"; do
        case "$arg" in *"$FAKE_NODE_ARGV_CANARY"*) exit 1 ;; esac
      done
    fi
    exec "${0%/*}/node-real" "$@" ;;
esac
case "${2:-}" in
  *Date.parse*)
    [ -z "${FAKE_NODE_DATE_ASKED:-}" ] || : > "$FAKE_NODE_DATE_ASKED"
    [ -z "${FAKE_NODE_REAL_DATE:-}" ] || exec "${0%/*}/node-real" "$@" ;;
esac
printf '%s' "${FAKE_NODE_EPOCH:-}"
[ -z "${FAKE_NODE_FAIL_DATE:-}" ]
SH
cat > "$npm_fakebin/date" <<'SH'
#!/bin/sh
if [ "$*" = +%s ] && [ -n "${FAKE_DATE_NOW+set}" ]; then
  printf '%s\n' "$FAKE_DATE_NOW"
  exit "${FAKE_DATE_RC:-0}"
fi
exec /bin/date "$@"
SH
chmod +x "$npm_fakebin/npm" "$npm_fakebin/node" "$npm_fakebin/date"
npm_real_node="$(node -e 'process.stdout.write(process.execPath)' 2>/dev/null || true)"
if [[ -n "$npm_real_node" && -x "$npm_real_node" ]]; then
  ln -s "$npm_real_node" "$npm_fakebin/node-real"
else
  fail "test failed: the npm cases need a real node on PATH to run doctor's min-release-age-exclude count (#443)"
  status=1
fi
now_epoch="$(date +%s)"

# NPM-E..Y) The 7-day wait on current npm (#443): npm 11.19 keeps
# min-release-age as its own key and leaves `before` null, so that form is
# honored besides the older before-cutoff one (NPM-C, and with
# min-release-age=7 beside it); a different age, a set `before` outside the
# window (it can replace the wait), a ~7-day `before` beside a different age
# (that age in a higher source replaces it), a `before` that cannot be read,
# a `before` a source sets to null (it replaces the wait, yet reads null like
# an unset one), an `npm config list` that cannot be read (an explicit null
# cannot be ruled out), an npm older than 11.10 (it does not know the key)
# and any min-release-age-exclude entry warn. A `before = ` that is not at
# the start of a listing line (another key's value) is not a set `before`,
# nor is the `before = null` npm lists among its defaults when a source sets
# long=true (doctor lists with --long=false), and a json=true in a source
# does not hide a set `before` (doctor lists with --json=false).
# The exclude warn carries the count only, never the names, counted from the
# JSON listing as npm flattens the key (comma-split, JavaScript-trimmed, so
# CR and NBSP too, empty and repeated names dropped). Entries named undefined
# or null count; a key absent from the listing (an npm without it) counts as
# empty; a value that is not a list, a listing that does not parse or is
# not a JSON object, an npm error object (a config key named error, a
# string, is none), a failing count and a failing listing warn with doctor
# still exit 0. The count reads the listing on stdin: one in node's
# arguments fails it.
# npm_wait_case LABEL WANT DONT_WANT [VAR=VALUE ...] — one personal (enforce)
# doctor run with the fakes above and the given env: every line of WANT must
# be in the report, no line of DONT_WANT may be. The 7-day wait (`before` /
# min-release-age, from `npm config get` and the source listing) and the
# min-release-age-exclude count (from `npm config list --json`) read separate
# fake answers, so one run pins one state of each.
npm_wait_case() {
  local label="$1" want="$2" dont_want="$3" out rc=0 line missing="" unexpected=""
  shift 3
  out="$(env HOME="$fixture_home" PATH="$npm_fakebin:$PATH" "$@" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    doctor_exit_fail "$label" "$rc" "$out"
    return 0
  fi
  while IFS= read -r line; do
    grep -Fq -- "$line" <<< "$out" || missing+="  $line"$'\n'
  done <<< "$want"
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    ! grep -Fq -- "$line" <<< "$out" || unexpected+="  $line"$'\n'
  done <<< "$dont_want"
  if [[ -z "$missing" && -z "$unexpected" ]]; then
    ok "test passed: $label"
  else
    printf '%s\n' "$out" >&2
    printf 'missing:\n%sunexpected:\n%s' "$missing" "$unexpected" >&2
    fail "test failed: $label"
    status=1
  fi
}
npm_wait_warn="[warn] enforce expects npm min-release-age=7 with before unset (or before ~= now-7d), current:"
npm_honored_unset="[ok] npm min-release-age=7 honored (before unset)"
npm_wait_unread="[warn] enforce expects npm min-release-age=7, but it is not checked:"
npm_exclude_empty="[ok] npm min-release-age-exclude empty"
npm_exclude_warn="[warn] enforce expects npm min-release-age-exclude empty, current:"
npm_exclude_uncounted="[warn] npm min-release-age-exclude could not be counted; cannot confirm no package skips the 7-day wait"
npm_wait_case "enforce mismatch warned while a good before-cutoff is honored; a count that fails to run is warned (#150, #443)" \
  "enforce expects npm ignore-scripts=true, current: false"$'\n'"[ok] npm min-release-age=7 honored (before=fake-date)"$'\n'"$npm_exclude_uncounted" \
  "$npm_wait_warn"$'\n'"$npm_exclude_empty" \
  FAKE_NPM_IGNORE_SCRIPTS=false FAKE_NPM_BEFORE="fake-date" FAKE_NODE_EPOCH="$(( now_epoch - 7*86400 ))" FAKE_NODE_FAIL_COUNT=1
npm_wait_case "a too-recent before cutoff is warned; a JSON listing that cannot be read is warned (#150, #443)" \
  "$npm_wait_warn min-release-age=null before=fake-date (apply pending?)"$'\n'"[warn] npm min-release-age-exclude could not be read; cannot confirm no package skips the 7-day wait" \
  "npm min-release-age=7 honored"$'\n'"$npm_exclude_empty" \
  FAKE_NPM_BEFORE="fake-date" FAKE_NODE_EPOCH="$(( now_epoch - 86400 ))" FAKE_NPM_FAIL="config list --json"
npm_wait_case "current npm form (min-release-age=7, before null, no exclude) is honored (#443)" \
  "[info] - npm min-release-age=7"$'\n'"$npm_honored_unset"$'\n'"$npm_exclude_empty" \
  "enforce expects npm min-release-age" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7
npm_wait_case "a loosened age (min-release-age=1, before null) is warned; an exclude that is not a list cannot be counted (#443)" \
  "$npm_wait_warn min-release-age=1 before=null (apply pending?)"$'\n'"$npm_exclude_uncounted" \
  "npm min-release-age=7 honored"$'\n'"$npm_exclude_empty" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=1 FAKE_NPM_EXCLUDE_JSON='"npmx-canary-pkg"'
npm_wait_case "a set before outside the window (it can replace the wait) is warned; a JSON listing that does not parse cannot be counted (#443)" \
  "$npm_wait_warn min-release-age=7 before=fake-date (a set before replaces the wait when in the same or a higher config source)"$'\n'"$npm_exclude_uncounted" \
  "npm min-release-age=7 honored"$'\n'"$npm_exclude_empty" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_BEFORE=fake-date \
  FAKE_NODE_EPOCH="$(( now_epoch - 400*86400 ))" FAKE_NPM_LIST_JSON='{"min-release-age-exclude": ['
npm_wait_case "min-release-age=7 on an npm older than 11.10 is not honored; an exclude key absent from the listing counts as empty (#443)" \
  "$npm_wait_warn min-release-age=7 before=null (npm version not confirmed to enforce it, see above)"$'\n'"$npm_exclude_empty" \
  "npm min-release-age=7 honored"$'\n'"enforce expects npm min-release-age-exclude" \
  FAKE_NPM_VERSION=11.9.0 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_EXCLUDE_JSON=absent
npm_wait_case "a ~7-day before beside min-release-age=7 is honored; a non-empty exclude is warned by count, names not shown (#443)" \
  "[ok] npm min-release-age=7 honored (before=fake-date)"$'\n'"$npm_exclude_warn 3 entry(ies) skip the 7-day wait (names not shown)" \
  "$npm_wait_warn"$'\n'"npmx-canary" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_BEFORE=fake-date \
  FAKE_NODE_EPOCH="$(( now_epoch - 7*86400 ))" \
  FAKE_NPM_EXCLUDE_JSON='["@npmx-canary-scope/*, ,npmx-canary-pkg","@npmx-canary-scope/*","npmx-canary-other","'$'\xc2\xa0''npmx-canary-pkg\r"]'
npm_wait_case "a ~7-day before beside a different age is warned, whether or not its date reads; exclude entries named undefined and null are counted (#443)" \
  "$npm_wait_warn min-release-age=1 before=fake-date (apply pending?)"$'\n'"$npm_exclude_warn 2 entry(ies) skip the 7-day wait (names not shown)" \
  "npm min-release-age=7 honored"$'\n'"$npm_exclude_empty" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=1 FAKE_NPM_BEFORE=fake-date \
  FAKE_NODE_EPOCH="$(( now_epoch - 7*86400 ))" FAKE_NODE_FAIL_DATE=1 FAKE_NPM_EXCLUDE_JSON='["undefined",null]'
npm_wait_case "a before that cannot be read is not taken as unset; whitespace-only exclude entries (CR, NBSP, tab) are empty as JavaScript trims them (#443)" \
  "$npm_wait_unread npm config get before failed"$'\n'"$npm_exclude_empty" \
  "npm min-release-age=7 honored"$'\n'"enforce expects npm min-release-age-exclude" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_FAIL="config get before" FAKE_NPM_EXCLUDE_JSON='[",\r, '$'\xc2\xa0'' ,\t"," ",""]' \
  FAKE_NPM_BEFORE=fake-date FAKE_NODE_EPOCH="$(( now_epoch - 7*86400 ))" FAKE_NODE_DATE_ASKED="$npm_fakebin/asked-failed"
npm_wait_case "a min-release-age npm prints before it fails is not taken; a count node prints before it fails is not either (#767)" \
  "$npm_wait_unread npm config get min-release-age failed"$'\n'"[info] - npm min-release-age: npm config get failed"$'\n'"$npm_exclude_uncounted" \
  "npm min-release-age=7 honored"$'\n'"$npm_exclude_empty" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_FAIL="config get min-release-age" FAKE_NODE_FAIL_COUNT=1
npm_wait_case "a time node prints before it fails is not taken (#767)" \
  "$npm_wait_unread node could not read the date before is set to" \
  "npm min-release-age=7 honored" \
  FAKE_NPM_BEFORE=fake-date FAKE_NODE_EPOCH="$(( now_epoch - 7*86400 ))" FAKE_NODE_FAIL_DATE=1
npm_wait_case "nor is one date prints before it fails (#767)" \
  "$npm_wait_unread date gave no time to compare before with" \
  "npm min-release-age=7 honored" \
  FAKE_NPM_BEFORE=fake-date FAKE_NODE_EPOCH=1700000000 FAKE_DATE_NOW=1700604800 FAKE_DATE_RC=1
npm_wait_case "nor a date that succeeds and gives no number (#767)" \
  "$npm_wait_unread date gave no time to compare before with" \
  "npm min-release-age=7 honored" \
  FAKE_NPM_BEFORE=fake-date FAKE_NODE_EPOCH=1700000000 FAKE_DATE_NOW=
npm_wait_case "the time date gives is the one before is compared with (#767)" \
  "[ok] npm min-release-age=7 honored (before=fake-date)" \
  "$npm_wait_unread" \
  FAKE_NPM_BEFORE=fake-date FAKE_NODE_EPOCH=1700000000 FAKE_DATE_NOW=1700604800 FAKE_NODE_DATE_ASKED="$npm_fakebin/asked"
if [[ -e "$npm_fakebin/asked" && ! -e "$npm_fakebin/asked-failed" ]]; then
  ok "test passed: node is asked about a before npm gave, not about one it printed before it failed (#767)"
else
  fail "test failed: node must be asked about a before npm gave, and only about that"
  status=1
fi
npm_wait_case "the date npm prints is one the real node reads (#767)" \
  "[ok] npm min-release-age=7 honored (before=" \
  "$npm_wait_unread"$'\n'"$npm_wait_warn" \
  FAKE_NPM_BEFORE="$("$npm_fakebin/node-real" -e 'process.stdout.write(String(new Date(process.argv[1]*1000)))' "$(( now_epoch - 7*86400 ))")" FAKE_NODE_REAL_DATE=1
npm_wait_case "a before that starts with a dash is no option to node, just no date (#767)" \
  "$npm_wait_warn min-release-age=7 before=--not-a-date (a set before replaces the wait when in the same or a higher config source)" \
  "$npm_wait_unread"$'\n'"npm min-release-age=7 honored" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_BEFORE=--not-a-date FAKE_NODE_REAL_DATE=1
npm_wait_case "a setting npm prints before it fails is not taken (#767)" \
  "[warn] enforce expects npm ignore-scripts=true, but it is not checked: npm config get failed"$'\n'"[ok] npm save-exact=true" \
  "[ok] npm ignore-scripts=true"$'\n'"npm ignore-scripts=true, current" \
  FAKE_NPM_FAIL="config get ignore-scripts"
npm_wait_case "a before a source sets to null is warned; an npm error object as the JSON listing cannot be counted (#443)" \
  "$npm_wait_warn min-release-age=7 before=null (a config source sets before explicitly, and a set before replaces the wait when in the same or a higher source, even as null)"$'\n'"$npm_exclude_uncounted" \
  "npm min-release-age=7 honored"$'\n'"$npm_exclude_empty" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_BEFORE_SET=1 FAKE_NPM_LIST_JSON='{"error": {"summary": "x", "detail": ""}, "registry": "x"}'
npm_wait_case "an npm config list that cannot be read leaves an explicit null before open, warned with doctor exit 0 (#443)" \
  "$npm_wait_warn min-release-age=7 before=null (npm config list could not be read, so a before set explicitly to null cannot be ruled out)"$'\n'"$npm_exclude_empty" \
  "npm min-release-age=7 honored" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_FAIL="config list --long=false --json=false"
# A listing that succeeds has the age `config get` just answered, set in some
# source; without it npm did not list the configuration (#767). The same for
# the merged one, where every npm has a registry.
for npm_text in '' 'npm is not set up' '; min-release-age = 7 ; overridden by env' 'min-release-age = 70' 'before = null'; do
  npm_wait_case "an npm config list that succeeds and is no listing ('$npm_text') is not read as before unset; a JSON object that is not the merged config cannot be counted (#767)" \
    "$npm_wait_warn min-release-age=7 before=null (npm config list could not be read, so a before set explicitly to null cannot be ruled out)"$'\n'"$npm_exclude_uncounted" \
    "npm min-release-age=7 honored"$'\n'"$npm_exclude_empty" \
    FAKE_NPM_VERSION=11.20.0 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_LIST_TEXT="$npm_text" FAKE_NPM_LIST_JSON='{}'
done
npm_wait_case "a long=true in a config source does not make npm's listed defaults a set before; a JSON listing that is an array cannot be counted (#443)" \
  "$npm_honored_unset"$'\n'"$npm_exclude_uncounted" \
  "enforce expects npm min-release-age"$'\n'"$npm_exclude_empty" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_LONG=1 FAKE_NPM_LIST_JSON='[]'
npm_wait_case "a json=true in a config source does not hide a before a source sets to null; a JSON listing that is a number cannot be counted (#443)" \
  "$npm_wait_warn min-release-age=7 before=null (a config source sets before explicitly, and a set before replaces the wait when in the same or a higher source, even as null)"$'\n'"$npm_exclude_uncounted" \
  "npm min-release-age=7 honored"$'\n'"$npm_exclude_empty" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_JSON=1 FAKE_NPM_BEFORE_SET=1 FAKE_NPM_LIST_JSON='5'
npm_wait_case "a 'before = ' inside another key's listed value is not a set before; a config key named error (a string) is no npm error object, and the listing reaches the count on stdin, not as an argument (#443)" \
  "$npm_honored_unset"$'\n'"$npm_exclude_empty" \
  "enforce expects npm min-release-age"$'\n'"$npm_exclude_uncounted" \
  FAKE_NPM_VERSION=11.19.1 FAKE_NPM_MIN_RELEASE_AGE=7 FAKE_NPM_LIST_EXTRA='init-author-name = "before = x"' \
  FAKE_NODE_ARGV_CANARY=npmx-canary-listing \
  FAKE_NPM_LIST_JSON='{"error": "x", "init-author-name": "npmx-canary-listing", "min-release-age-exclude": [], "registry": "x"}'

# COREPACK-A) corepackMode=off says intentionally unmanaged; B) report mode
# with a corepack on PATH reports its version line (fake for determinism —
# the CI validate job may or may not ship corepack) (#150).
cp_root="$fixture_home/.dotfiles-corepack"
copy_repo_fixture "$cp_root"
set_capability_all "$cp_root" corepackMode off
if cp_out="$(HOME="$fixture_home" "$cp_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fq "corepack intentionally unmanaged" <<< "$cp_out"; then
    ok "test passed: corepackMode=off reports intentionally unmanaged"
  else
    printf '%s\n' "$cp_out" >&2
    fail "test failed: corepackMode=off not reported as unmanaged"
    status=1
  fi
else
  printf '%s\n' "$cp_out" >&2
  fail "test failed: doctor must stay exit 0 with corepackMode=off"
  status=1
fi

cat > "$npm_fakebin/corepack" <<'SH'
#!/bin/sh
[ "$1" = "--version" ] && printf '0.0-fake\n'
exit 0
SH
chmod +x "$npm_fakebin/corepack"
if cp_out="$(HOME="$fixture_home" PATH="$npm_fakebin:$PATH" \
  "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "corepack: 0.0-fake" <<< "$cp_out"; then
    ok "test passed: corepackMode=report shows the corepack version"
  else
    printf '%s\n' "$cp_out" >&2
    fail "test failed: corepack version line missing under report mode"
    status=1
  fi
else
  printf '%s\n' "$cp_out" >&2
  fail "test failed: doctor must stay exit 0 under corepackMode=report"
  status=1
fi

# COREPACK-C..F) corepack absent, by what the node on PATH says (#500): a
# node that ships without it (Node 25 on) makes the absence the normal state
# under report mode (ok with the install hint, no warn), while Node 24, a node
# whose version cannot be read, and enable mode (the pnpm / yarn shims need
# corepack) still warn. Hermetic PATH: the host stubs, yq and git, a fake node
# that answers --version only, and the system dirs without node, corepack or
# its pnpm / yarn shims.
cp_bin="$fixture_home/cp-bin"
cp_sysbin="$fixture_home/cp-sysbin"
mkdir -p "$cp_bin" "$cp_sysbin"
ln -sf "$(command -v yq)" "$cp_bin/yq"
ln -sf "$(command -v git)" "$cp_bin/git"
for host_tool in op herdr codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$cp_bin/$host_tool"
done
ln -s /bin/* "$cp_sysbin/"
ln -sf /usr/bin/* "$cp_sysbin/"
rm -f "$cp_sysbin/corepack" "$cp_sysbin/node" "$cp_sysbin/pnpm" "$cp_sysbin/yarn"
cp_path="$cp_bin:$cp_sysbin"
# cp_node VERSION_LINE — the fake node's answer to --version (exit 0).
cp_node() {
  printf '#!/bin/sh\n[ "$1" = --version ] && printf "%%s\\n" %s && exit 0\nexit 1\n' "$(printf '%q' "$1")" \
    > "$cp_bin/node"
  chmod +x "$cp_bin/node"
}
cp_doctor() {
  env -i PATH="$cp_path" HOME="$fixture_home" "$1/doctor.sh" personal
}
cp_report_ok="[ok] corepack not on PATH: Node 26 ships without it (since Node 25); install it with 'npm i -g corepack' if a project needs it"
if [[ -n "$(PATH="$cp_path"; hash -r; command -v corepack || true)" ]]; then
  fail "test failed: corepack fixture: corepack still resolves on the hermetic PATH"
  status=1
else
  cp_node v26.13.0
  doctor_expect "corepackMode=report + Node 26 without corepack -> ok with the install hint, no warn" \
    cp_doctor "$SCRIPT_DIR" -- "$cp_report_ok" ! "corepack not found" "corepack on PATH"
  cp_node v24.22.1
  doctor_expect "corepackMode=report + Node 24 without corepack -> warn" \
    cp_doctor "$SCRIPT_DIR" -- "[warn] corepack not found" ! "corepack not on PATH"
  #   A shim that finds no corepack in the active Node (#767) ran nothing:
  #   never an ok. Under Node 25 on and report mode there is nothing to fix,
  #   so it is an item, else a warn.
  #   What it printed does not make it one that ran, nor does an exit 0
  #   without a version.
  for cp_body in 'echo 0.34.0; exit 1' 'exit 0' 'echo; echo " "; exit 0' 'echo "corepack is not provided by the active node"; exit 0'; do
    printf '#!/bin/sh\n%s\n' "$cp_body" > "$cp_bin/corepack"
    chmod +x "$cp_bin/corepack"
    doctor_expect "corepackMode=report + Node 24 with a corepack shim that gives no version ($cp_body) -> warn" \
      cp_doctor "$SCRIPT_DIR" -- "[warn] corepack on PATH but not runnable (shim without a runtime?)" ! "[ok] corepack:" "[ok] corepack not" "[ok] corepack on"
  done
  cp_node v26.13.0
  doctor_expect "corepackMode=report + Node 26 with a corepack shim that does not run -> item with the install hint" \
    cp_doctor "$SCRIPT_DIR" -- \
    "[info] - corepack on PATH but not runnable: Node 26 ships without it (since Node 25); install it with 'npm i -g corepack' if a project needs it" \
    ! "[ok] corepack:" "[ok] corepack not" "[ok] corepack on"
  set_capability_all "$cp_root" corepackMode enable
  printf '#!/bin/sh\nexit 1\n' > "$cp_bin/pnpm"
  chmod +x "$cp_bin/pnpm"
  doctor_expect "corepackMode=enable + Node 26 with a corepack shim that does not run -> warn with the install hint, and the pnpm / yarn shims still looked for" \
    cp_doctor "$cp_root/scripts" -- \
    "[warn] corepackMode=enable but corepack on PATH is not runnable (shim without a runtime?); install it for the active Node with 'npm i -g corepack', then run 'corepack enable' manually" \
    "[info] - pnpm shim: $cp_bin/pnpm" \
    "[warn] corepackMode=enable but yarn not resolvable (run 'corepack enable' manually)" \
    ! "[ok] corepack:" "[ok] corepack not" "[ok] corepack on"
  rm -f "$cp_bin/corepack" "$cp_bin/pnpm"
  cp_node not-a-version
  doctor_expect "corepackMode=report + unreadable node version without corepack -> warn" \
    cp_doctor "$SCRIPT_DIR" -- "[warn] corepack not found" ! "corepack not on PATH"
  cp_node v26.13.0
  doctor_expect "corepackMode=enable + Node 26 without corepack -> warn with the install hint" \
    cp_doctor "$cp_root/scripts" -- \
    "[warn] corepackMode=enable but corepack not found: Node 26 ships without it (since Node 25); install it with 'npm i -g corepack', then run 'corepack enable' manually" \
    ! "[ok] corepack:" "[ok] corepack not" "[ok] corepack on" "not resolvable"
fi
# COREPACK-B) The same PATH without git (#767): what is git's to answer is
# not checked, never "not set" (personal, gates on) or "not wired" (work).
rm -f "$cp_bin/git" "$cp_sysbin/git"
for cp_profile in personal work; do
  cp_want="[warn] global core.hooksPath not checked: git is not on PATH"
  [[ "$cp_profile" == personal ]] || cp_want="[warn] enableGitHookGates=false but whether gate wiring lingers is not checked: git is not on PATH"
  doctor_expect "no git on PATH, $cp_profile: core.hooksPath is not checked" \
    env -i PATH="$cp_path" HOME="$cp_bin" "$SCRIPT_DIR/doctor.sh" "$cp_profile" -- "$cp_want" \
    "[warn] remote URLs not scanned: git is not on PATH" \
    ! "global core.hooksPath is not set" "the wiring is also incomplete" "git hook gates not wired" "scanned repositories" "no credential-like userinfo"
done
rm -rf "$cp_bin" "$cp_sysbin"

# SC) What doctor asks brew and npm (#767), with a fake of each. A brew that
#     hangs in one of its three lists is ended at the deadline (3 seconds in
#     this copy) with nothing left behind: that list is INCOMPLETE, as is one
#     that fails, and the third is still used. The name it printed before is
#     not called undeclared, and the child it waits for ends with it.
#     Every npm call gets the options that keep npm from writing a log, from
#     deleting the logs it finds, and from asking the registry for a newer npm.
sc_root="$fixture_home/.dotfiles-sc"
sc_bin="$fixture_home/sc-bin"
copy_repo_fixture "$sc_root"
mkdir -p "$sc_bin"
sed 's/^brew_deadline=60$/brew_deadline=3/' "$sc_root/scripts/doctor.sh" > "$sc_bin/doctor.tmp"
if cmp -s "$sc_bin/doctor.tmp" "$sc_root/scripts/doctor.sh"; then
  fail "test failed: SC fixture: brew_deadline not found in doctor.sh"
  status=1
fi
cat "$sc_bin/doctor.tmp" > "$sc_root/scripts/doctor.sh"
cat > "$sc_bin/brew" <<SH
#!/bin/sh
case "\$*" in
  leaves) echo sc-partial-leaf; sleep 45 & echo "\$\$ \$!" > $(shell_single_quote "$sc_bin/brew.pid"); wait ;;
  "list --formula -1") echo age ;;
  "list --cask -1") echo sc-partial-cask; exit 3 ;;
esac
SH
cat > "$sc_bin/npm" <<SH
#!/bin/sh
case " \$* " in
  *" --logs-max=0 --logs-dir=/dev/null --update-notifier=false ") echo "quiet \$1 \$2 \$3" ;;
  *) echo "\$*" ;;
esac >> $(shell_single_quote "$sc_bin/npm.calls")
case "\$1 \$2 \$3" in
  --version*) echo 11.20.0 ;;
  "config get min-release-age") echo 7 ;;
  "config get before") echo null ;;
esac
SH
chmod +x "$sc_bin/brew" "$sc_bin/npm"
doctor_expect "a brew that hangs is ended at the deadline and its list is INCOMPLETE" \
  env PATH="$sc_bin:$PATH" HOME="$fixture_home" "$sc_root/scripts/doctor.sh" personal -- \
  "[warn] catalog inventory INCOMPLETE: brew_leaves probe failed; absence and sprawl checks skipped for this source" \
  "[warn] catalog inventory INCOMPLETE: brew_cask probe failed; absence and sprawl checks skipped for this source" \
  "[ok] installed: age (brew_formula)" \
  ! "INCOMPLETE: brew_formula" "sc-partial-leaf" "sc-partial-cask"
read -r sc_pid sc_child < "$sc_bin/brew.pid" || true
if [[ -n "${sc_child:-}" ]] && gone_soon "$sc_pid" "$sc_child"; then
  ok "test passed: the brew ended at the deadline is gone, with the child it waited for"
else
  fail "test failed: the brew ended at the deadline or its child is still running, or never ran"
  status=1
fi
# On work, which installs nothing from the catalog, what is missing and what
# is not declared are one line of counts, and the failed list still warns.
doctor_expect "a profile that installs nothing gets the catalog's gaps as counts" \
  env PATH="$sc_bin:$PATH" HOME="$fixture_home" "$sc_root/scripts/doctor.sh" work -- \
  "[warn] catalog inventory INCOMPLETE: brew_leaves probe failed; absence and sprawl checks skipped for this source" \
  "[ok] installed: age (brew_formula)" \
  "~ installed but not in the catalog; counts only, because this profile installs nothing from it" \
  ! "[warn] not installed" "[warn] undeclared" "catalog: 0 entries not installed"
# That takes both to be false: with only one of them, each gap still warns.
mv "$sc_bin/brew" "$sc_bin/brew.slow"
sc_profiles="$sc_root/.chezmoidata/profiles.yaml"
cp "$sc_profiles" "$sc_bin/profiles.yaml"
cat > "$sc_bin/brew" <<'SH'
#!/bin/sh
case "$*" in
  leaves) printf '%s\n' age sc-extra-leaf ;;
  "list --formula -1") printf '%s\n' age sc-extra-leaf ;;
  "list --cask -1") echo sc-extra-cask ;;
esac
SH
chmod +x "$sc_bin/brew"
for sc_off in installPackages installGuiApps; do
  sc_off="$sc_off" yq -i '.profiles.personal.capabilities[strenv(sc_off)] = false' "$sc_profiles"
  doctor_expect "a profile with only $sc_off=false gets a warn for each gap" \
    env PATH="$sc_bin:$PATH" HOME="$fixture_home" "$sc_root/scripts/doctor.sh" personal -- \
    "[ok] capability value: $sc_off=false" \
    "[warn] not installed: zsh-completions (brew_formula)" "[warn] not installed: swiftbar (brew_cask)" \
    "[warn] undeclared: sc-extra-leaf (brew_formula leaf not in catalog)" \
    "[warn] undeclared: sc-extra-cask (brew_cask not in catalog)" ! "counts only"
  cat "$sc_bin/profiles.yaml" > "$sc_profiles"
done
mv "$sc_bin/brew.slow" "$sc_bin/brew"
# A doctor that ends while brew is still answering takes it along: the TERM
# comes from the brew itself, as in HI-d3, and the line after its wait is
# written only by one that was left to finish. The child brew waits for takes
# no TERM and no HUP. Sent to doctor's whole process group (a job of its own
# here), neither must end brew before doctor does: the child would be left
# behind, in no tree doctor can still find (Codex review, PR #780).
sed 's/^brew_deadline=3$/brew_deadline=60/' "$sc_root/scripts/doctor.sh" > "$sc_bin/doctor.tmp"
cat "$sc_bin/doctor.tmp" > "$sc_root/scripts/doctor.sh"
for sc_case in "TERM doctor 143" "TERM group 143" "HUP group 129"; do
  read -r sc_signal sc_to sc_want <<< "$sc_case"
  sc_kill=0
  [[ "$sc_to" == group ]] || sc_kill="\"\$(cat $(shell_single_quote "$sc_bin/doctor.pid"))\""
  cat > "$sc_bin/brew" <<SH
#!/bin/sh
sh -c 'trap "" TERM HUP; exec sleep 20' &
echo "\$\$ \$!" > $(shell_single_quote "$sc_bin/brew.pid")
sleep 1
kill -$sc_signal $sc_kill
wait
echo finished > $(shell_single_quote "$sc_bin/brew.finished")
SH
  rm -f "$sc_bin/brew.pid" "$sc_bin/brew.finished"
  if (
    set -m
    HOME="$fixture_home" PATH="$sc_bin:$PATH" \
      sh -c 'printf "%s\n" "$$" > "$1"; shift; exec "$@"' _ "$sc_bin/doctor.pid" "$sc_root/scripts/doctor.sh" personal &
    wait "$!"
  ) > "$sc_bin/interrupt.out" 2>&1; then sc_rc=0; else sc_rc=$?; fi
  sc_pid=""
  sc_child=""
  read -r sc_pid sc_child < "$sc_bin/brew.pid" || true
  if [[ "$sc_rc" == "$sc_want" && -n "$sc_child" && ! -e "$sc_bin/brew.finished" ]] \
    && gone_soon "$sc_pid" "$sc_child"; then
    ok "test passed: a $sc_signal to the $sc_to while brew answers ends doctor by the signal, with brew and its child"
  else
    tail -5 "$sc_bin/interrupt.out" >&2
    fail "test failed: a $sc_signal to the $sc_to while brew answers did not end doctor by the signal (rc=$sc_rc), or doctor waited for brew or left it or its child behind"
    status=1
  fi
done
# Each kind of call is there: one that is not made proves nothing (Codex
# review on PR #776).
sc_calls="$(LC_ALL=C sort -u "$sc_bin/npm.calls" 2>/dev/null || true)"
sc_calls_ok=1
! grep -qv '^quiet ' <<< "$sc_calls" || sc_calls_ok=0
for sc_call in "--version " "config get before" "config get audit" "config list --long=false" "config list --json" "ls -g" "root -g"; do
  grep -Fq -- "quiet $sc_call" <<< "$sc_calls" || sc_calls_ok=0
done
if [[ "$sc_calls_ok" -eq 1 ]]; then
  ok "test passed: every npm call runs without logs, log cleaning or the update check"
else
  printf '%s\n' "$sc_calls" >&2
  fail "test failed: an npm call without the options that keep it from touching ~/.npm/_logs, or a kind of call that was not made"
  status=1
fi
rm -rf "$sc_root" "$sc_bin"

# DRIFT-A) A credential in ~/.npmrc is warned by the number of lines that
# name one (a comment or a value too: the managed file names none), its value
# never appears in the output, and doctor stays exit 0 (#148); the managed-by
# header on its line 1 is ok'd. npm logout comes after the credentials to be
# taken out by hand: npm runs no command with an unscoped one there (Codex
# review on PR #769). The status check
# itself must skip — as not-initialized when chezmoi exists (fixture homes
# carry no chezmoi state), as not-found where it does not (the CI validate
# job has no chezmoi).
if command -v chezmoi >/dev/null 2>&1; then
  drift_skip="chezmoi not initialized for this home; skipping drift check"
else
  drift_skip="chezmoi not found; skipping drift check"
fi
dr_home="$fixture_home/drift"
mkdir -p "$dr_home"
dr_npmrc="$(shell_quote_safe "$dr_home/.npmrc")"
dr_by_hand="        edit $dr_npmrc: revoke each credential that is not a //registry/:_authToken= line of its own (no registry in front, in a comment, _auth, _password), where it was issued, and delete its line"
dr_logout="        for each //registry/:_authToken= line, run npm logout with --registry=https://registry/ (the one of that line): it revokes the token and deletes the line"
# What shows, replaces or deletes the file is in words, after a look in it,
# and never a command to paste: dr_marked CMD... prints what CMD does, and
# marks every command that names the file, but the look at its mode.
dr_marked() {
  "$@" 2>&1 | sed '/^ *[$] .*npmrc/{/^ *[$] ls -ld /!s/^/to paste:/;}'
  return "${PIPESTATUS[0]}"
}
dr_see="        open $dr_npmrc in an editor and look for _auth, _authToken and _password, in comments too"
dr_apply="        when the file names none, run chezmoi apply on this file alone, which puts the managed one back"
dr_drift="[warn] drift: MM .npmrc (a diff shows any credential the file names: look in the file first)"
dr_diff_see="$dr_see: revoke each one where it was issued, then delete its line"
dr_diff="        when the file names none, run chezmoi diff on this file alone, then chezmoi apply on it"
dr_rm_see="$dr_see: revoke each one that is no longer used, where it was issued, since nothing says what to revoke once the file is gone"
dr_rm="        then delete the file if it is a leftover from another profile; keep it if this profile should manage it (then fix the module list)"
dr_pasted=("to paste:" "chezmoi diff $dr_npmrc" "chezmoi apply $dr_npmrc" "rm -i $dr_npmrc" "chezmoi diff)" "chezmoi diff   #")
dr_named="npmrc has 1 line(s) that name a credential (_auth, _authToken or _password; not shown) — credentials do not belong there (docs/supply-chain-npm.md)"
# Second in these runs: the repair of the commit gates is always first, and
# names no chezmoi command.
dr_ahead="[info] 2. whether npmrc names a credential could not be told, and chezmoi apply would take away one that is still to be revoked"
dr_look="        \$ ls -ld $dr_npmrc   # this user needs read permission on it, and search permission on the directories above it; then run doctor again before any chezmoi apply"
dr_nohead="[warn] whether $dr_home/.npmrc carries the managed-by header could not be told"
# dr_plant LINE... — a managed ~/.npmrc with these lines after its own.
dr_plant() {
  printf '%s\n' "# Managed by chezmoi from kosako/dotfiles (npmHardeningMode=enforce)." "ignore-scripts=true" "$@" > "$dr_home/.npmrc"
}
dr_plant "  //registry.npmjs.org/:_authToken = secret-placeholder-value" "_authToken=secret-placeholder-value" \
  "_auth = secret-placeholder-value" "//example.invalid/:_password=secret-placeholder-value" \
  "# //example.invalid/:_authToken=secret-placeholder-value" "note=a //b/:_authToken=secret-placeholder-value"
dr_rc=0
dr_out="$(dr_marked env HOME="$dr_home" XDG_CONFIG_HOME='' "$SCRIPT_DIR/doctor.sh" personal)" || dr_rc=$?
if [[ "$dr_rc" -eq 0 ]] \
  && expect_report "$dr_out" \
    "[warn] npmrc has 6 line(s) that name a credential (_auth, _authToken or _password; not shown) — credentials do not belong there (docs/supply-chain-npm.md)" \
    "[ok] npmrc managed-by header present" "~$drift_skip" ! "secret-placeholder-value" "npmrc names no credential" "${dr_pasted[@]}" \
  && steps_consecutive "$dr_out" "$dr_by_hand" "$dr_logout" && steps_consecutive "$dr_out" "$dr_logout" "$dr_apply"; then
  ok "test passed: npmrc credential lines warned by count, values never echoed, the ones npm logout cannot take first; header ok; uninitialized home skips the status check"
else
  printf '%s\n' "$dr_out" >&2
  fail "test failed: npmrc credential lines not warned with their steps, a value leaked into output, the header ok or the skip line missing (exit $dr_rc)"
  status=1
fi

#     With a chezmoi that reports ~/.npmrc as drifted, the credentials' action
#     still comes before every chezmoi step of the list, and the diff of the
#     file is no command to paste: it would show them, and an apply first
#     would take away what revoking them needs (Codex review on PR #769).
#     Another drifted file's diff names that file, since a bare chezmoi diff
#     shows them all.
dr_fakecz="$fixture_home/dr-fakecz"
mkdir -p "$dr_fakecz"
cat > "$dr_fakecz/chezmoi" <<'SH'
#!/bin/sh
case "$1" in
  --version) echo "chezmoi version v0.0.0-fake" ;;
  data) echo '{"profile":"personal"}' ;;
  status) printf '%s\n' "MM .npmrc" " M .zshrc" ;;
esac
SH
chmod +x "$dr_fakecz/chezmoi"
# dr_listed LABEL DOCTOR — one run of DOCTOR with that chezmoi.
# In the list, the steps for the credential come before every chezmoi step.
dr_listed() {
  local label="$1" doctor="$2" out rc=0 order
  shift 2
  out="$(dr_marked env HOME="$dr_home" XDG_CONFIG_HOME='' PATH="$dr_fakecz:$PATH" "$doctor" personal)" || rc=$?
  order="$(sed -n '/^\[info\] == next actions (/,$p' <<< "$out" \
    | awk -v apply="$dr_apply" '$0 == apply { print "npmrc" } /^ +[$] .*chezmoi / && !n++ { print "chezmoi" }' | tr '\n' ' ')"
  if [[ "$rc" -eq 0 && "$order" == "npmrc chezmoi " ]] \
    && steps_consecutive "$out" "[info] 2. $dr_named" "$dr_by_hand" && steps_consecutive "$out" "$dr_by_hand" "$dr_logout" \
    && steps_consecutive "$out" "$dr_logout" "$dr_apply" && steps_consecutive "$out" "$dr_diff_see" "$dr_diff" \
    && expect_report "$out" "$dr_drift" \
      "[warn] drift:  M .zshrc (inspect with: chezmoi diff $(shell_quote_safe "$dr_home/.zshrc"))" \
      ! "\$ npm logout" "${dr_pasted[@]}" "npmrc names no" "no drift: managed files" "secret-placeholder-value" \
    && unlisted_count_ok "$out" 0; then
    ok "test passed: $label"
  else
    printf '%s\n' "${out:-<no output>}" >&2
    fail "test failed: $label -> want the steps for the credential second, before every chezmoi step, and no command that shows the file (exit $rc, order: ${order:-none})"
    status=1
  fi
}
dr_plant "//registry.npmjs.org/:_authToken=secret-placeholder-value"
dr_listed "a drifted npmrc with a credential -> its steps come before every chezmoi step, and its diff is in words" "$SCRIPT_DIR/doctor.sh"
#     The file is read once, after every other section: what it holds by then
#     decides, whatever it held before (Codex review on PR #778). Here it
#     changes in the last section before that reading.
dr_repo="$fixture_home/.dotfiles-npm-late"
copy_repo_fixture "$dr_repo"
sed 's|^section "project roots"$|cp "$HOME/late-npmrc" "$HOME/.npmrc"; &|' "$SCRIPT_DIR/doctor.sh" > "$dr_repo/scripts/doctor-late.sh"
chmod +x "$dr_repo/scripts/doctor-late.sh"
dr_plant "_password=secret-placeholder-value"
mv "$dr_home/.npmrc" "$dr_home/late-npmrc"
dr_plant
dr_listed "a credential that came while doctor ran -> the same steps, in the same place" "$dr_repo/scripts/doctor-late.sh"
mv "$dr_home/.npmrc" "$dr_home/with-npmrc"
dr_plant
mv "$dr_home/.npmrc" "$dr_home/late-npmrc"
mv "$dr_home/with-npmrc" "$dr_home/.npmrc"
doctor_expect "one that went while doctor ran -> no action for it, and the diff is still in words" \
  dr_marked env HOME="$dr_home" XDG_CONFIG_HOME='' PATH="$dr_fakecz:$PATH" "$dr_repo/scripts/doctor-late.sh" personal -- \
  "[ok] npmrc names no credential (_auth, _authToken, _password)" "$dr_drift" "$dr_diff_see" "$dr_diff" ! "that name a credential" "$dr_by_hand" "secret-placeholder-value" "${dr_pasted[@]}"
rm -f "$dr_home/late-npmrc"
#     Where the mode does not manage the file, it is a leftover to delete,
#     and once it is gone nothing says what to revoke: the deletion is in
#     words too, after a look. Any other leftover has a command for it. And a
#     module list that cannot be read to its end leaves the scan undone,
#     whatever it gave.
set_capability_all "$dr_repo" npmHardeningMode report
dr_plant "_authToken=secret-placeholder-value"
doctor_expect "a leftover npmrc under npmHardeningMode=report -> the deletion is in words, after a look for a credential" \
  dr_marked env HOME="$dr_home" XDG_CONFIG_HOME='' PATH="$dr_fakecz:$PATH" "$dr_repo/scripts/doctor.sh" personal -- \
  "[warn] managed-by header but not managed for profile personal: $dr_home/.npmrc (orphan from another profile?)" "$dr_rm_see" "$dr_rm" "$dr_drift" "$dr_diff_see" "$dr_diff" \
  ! "${dr_pasted[@]}" "that name a credential" "npmrc names no" "secret-placeholder-value"
dr_other="$dr_home/.config/herdr/config.toml"
mkdir -p "${dr_other%/*}"
printf '# Managed by chezmoi\n' > "$dr_other"
dr_rc=0
dr_out="$(dr_marked env HOME="$dr_home" XDG_CONFIG_HOME='' "$SCRIPT_DIR/doctor.sh" work)" || dr_rc=$?
if [[ "$dr_rc" -eq 0 ]] && steps_consecutive "$dr_out" "$dr_rm_see" "$dr_rm" \
  && expect_report "$dr_out" \
    "        \$ rm -i $(shell_quote_safe "$dr_other")   # if it is a leftover from another profile; keep it if this profile should manage it (then fix the module list)" \
    ! "${dr_pasted[@]}" "secret-placeholder-value"; then
  ok "test passed: a leftover npmrc on work -> the look for a credential comes right before its deletion; another leftover beside it has a command"
else
  printf '%s\n' "$dr_out" >&2
  fail "test failed: a leftover npmrc on work -> want the look for a credential right before its deletion, and a command for the other leftover (exit $dr_rc)"
  status=1
fi
rm -rf "${dr_other%/*}"
sed 's/^section "managed-path orphans"$/managed_module_paths() { printf "supply-chain-npm\\t.npmrc\\n"; return 1; }; &/' \
  "$dr_repo/scripts/doctor.sh" > "$dr_repo/scripts/doctor-nolist.sh"
chmod +x "$dr_repo/scripts/doctor-nolist.sh"
doctor_expect "a module list that fails leaves the orphan scan undone" \
  env HOME="$dr_home" XDG_CONFIG_HOME='' "$dr_repo/scripts/doctor-nolist.sh" personal -- \
  "[warn] the paths of the modules could not be read (.chezmoidata/modules.yaml), so leftovers of another profile are not looked for" \
  ! "no managed-path orphans" "managed-by header but not managed"
rm -rf "$dr_repo"
#     The first line of the file is not kept in a variable, which bash -x
#     would show: it may be the credential (Codex review on PR #778).
printf '_authToken=secret-placeholder-value\n' > "$dr_home/.npmrc"
doctor_expect "a trace of doctor shows no credential" env HOME="$dr_home" XDG_CONFIG_HOME='' "$BASH" -x "$SCRIPT_DIR/doctor.sh" personal -- \
  "[warn] npmrc lacks the managed-by header (overwritten by a tool? once it names no credential, chezmoi apply restores it)" ! "secret-placeholder-value"
dr_plant "_authToken=secret-placeholder-value"

# DRIFT-A2) Unreadable (#767), it is neither clean nor headerless; and for
# work, which does not manage it, the orphan scan says it could not look
# instead of "no managed-path orphans". Skipped as root (root reads mode 000).
if [[ "$(id -u)" != "0" ]]; then
  chmod 000 "$dr_home/.npmrc"
  doctor_expect "an unreadable ~/.npmrc is not checked, never clean" dr_marked env HOME="$dr_home" XDG_CONFIG_HOME='' PATH="$dr_fakecz:$PATH" "$SCRIPT_DIR/doctor.sh" personal -- \
    "$dr_nohead" "$dr_ahead" "$dr_look" "$dr_drift" "$dr_diff_see" "$dr_diff" \
    ! "${dr_pasted[@]}" "npmrc names no" "npmrc lacks" "Permission denied" "no managed-path orphans"
  doctor_expect "an unreadable ~/.npmrc leaves the orphan scan unfinished on work" env HOME="$dr_home" XDG_CONFIG_HOME='' "$SCRIPT_DIR/doctor.sh" work -- \
    "[warn] could not read $dr_home/.npmrc, so whether it carries the managed-by header is not checked" \
    ! "no managed-path orphans"
  chmod 600 "$dr_home/.npmrc"
fi
# Readable, but one of the two reads of it gives no answer: a grep that
# failed, whatever it printed, or that ended with 0 and printed no count.
# The other read keeps its line. That the file may name a credential comes
# right after the repair of the gates, ahead of the whole chezmoi apply that
# another action names (Codex review on PR #778).
dr_bin="$fixture_home/dr-bin"
mkdir -p "$dr_bin"
printf '#!/bin/sh\ncase "$*" in *"$DR_FAIL"*) [ ! -p /dev/stdin ] || cat > /dev/null; printf "%%s" "$DR_SAYS"; exit "$DR_RC" ;; esac\nexec /usr/bin/grep "$@"\n' > "$dr_bin/grep"
printf '#!/bin/sh\ncase "$*" in *"$DR_FAIL"*) echo "# Managed by chezmoi"; exit 1 ;; esac\nexec /usr/bin/head "$@"\n' > "$dr_bin/head"
chmod +x "$dr_bin/grep" "$dr_bin/head"
# dr_broken LABEL VAR=VALUE... -- EXPECT... — one run with those two and a
# chezmoi that reports the file as drifted.
dr_broken() {
  local label="$1" vars=()
  shift
  while [[ "$1" != -- ]]; do vars+=("$1"); shift; done
  doctor_expect "$label" env HOME="$dr_home" XDG_CONFIG_HOME='' PATH="$dr_bin:$dr_fakecz:$PATH" "${vars[@]}" "$SCRIPT_DIR/doctor.sh" personal "$@"
}
for dr_says in "2 0" "2 9" "0 " "0 text" "0 0"; do
  dr_broken "a ~/.npmrc whose count gives no answer (exit ${dr_says%% *}, printed '${dr_says#* }') may name a credential" \
    DR_FAIL='_(auth|password)' DR_RC="${dr_says%% *}" DR_SAYS="${dr_says#* }" -- \
    "$dr_ahead" "$dr_look" "        \$ chezmoi apply" "[ok] npmrc managed-by header present" \
    ! "npmrc names no" "npmrc lacks" "that name a credential"
done
dr_broken "a count that ended with 1 is none, whatever it printed" DR_FAIL='_(auth|password)' DR_RC=1 DR_SAYS=9 -- \
  "[ok] npmrc names no credential (_auth, _authToken, _password)" ! "that name a credential" "could not be told"
dr_broken "a ~/.npmrc whose first line cannot be read keeps its credential steps" DR_FAIL="-n 1 $dr_home/.npmrc" -- \
  "$dr_nohead" "[warn] $dr_named" "$dr_by_hand" ! "npmrc names no" "npmrc lacks" "npmrc managed-by header present"
dr_broken "nor is one that grep fails on a line without the header" DR_FAIL="-q Managed by chezmoi" DR_RC=2 DR_SAYS= -- \
  "$dr_nohead" ! "npmrc lacks" "npmrc managed-by header present" "no managed-path orphans"
rm -rf "$dr_bin"
if [[ "$(id -u)" != "0" ]]; then
  mkdir -p "$dr_home/.config/herdr"
  chmod 000 "$dr_home/.config/herdr"
  doctor_expect "a directory that cannot be entered leaves the orphan scan unfinished on work" env HOME="$dr_home" XDG_CONFIG_HOME='' "$SCRIPT_DIR/doctor.sh" work -- \
    "[warn] whether $dr_home/.config/herdr/config.toml exists cannot be told, so it is not checked for the managed-by header" \
    ! "no managed-path orphans" "could not read $dr_home/.npmrc"
  chmod 700 "$dr_home/.config/herdr"
  rmdir "$dr_home/.config/herdr"
  # A link into a directory that cannot be entered (Codex review on PR #776).
  mkdir "$dr_home/shut"
  mv "$dr_home/.npmrc" "$dr_home/shut/npmrc"
  ln -s shut/npmrc "$dr_home/.npmrc"
  chmod 000 "$dr_home/shut"
  doctor_expect "a ~/.npmrc linked into a directory that cannot be entered is not checked" env HOME="$dr_home" XDG_CONFIG_HOME='' "$SCRIPT_DIR/doctor.sh" personal -- \
    "$dr_nohead" "$dr_ahead" ! "npmrc names no" "npmrc lacks"
  doctor_expect "a ~/.npmrc linked into a directory that cannot be entered leaves the orphan scan unfinished on work" env HOME="$dr_home" XDG_CONFIG_HOME='' "$SCRIPT_DIR/doctor.sh" work -- \
    "[warn] whether $dr_home/.npmrc exists cannot be told, so it is not checked for the managed-by header" \
    ! "no managed-path orphans"
  chmod 700 "$dr_home/shut"
  rm -f "$dr_home/.npmrc"
  mv "$dr_home/shut/npmrc" "$dr_home/.npmrc"
  rmdir "$dr_home/shut"
fi
rm -rf "$dr_fakecz"

# DRIFT-B) A managed .npmrc missing the managed-by header is warned: the
# headerless file is planted here and checked by DRIFT-C's clean-status run
# below (same home), which needs no doctor run of its own.
printf 'ignore-scripts=true\n' > "$dr_home/.npmrc"

# DRIFT-C) The chezmoi-status branches, deterministic via a fake chezmoi on
# PATH (the CI validate job has no chezmoi and the render job does not run
# this test, so without the fake these branches would never be exercised in
# CI): drift lines -> per-line warn + exit 0; empty -> ok; failure -> the
# not-initialized skip, all report-only.
cz_fakebin="$fixture_home/czfake"
mkdir -p "$cz_fakebin"
cat > "$cz_fakebin/chezmoi" <<'SH'
#!/bin/sh
case "$1" in
  --version) printf 'chezmoi version v0.0-fake\n' ;;
  data) echo '{"profile":"personal"}' ;;
  status)
    [ -n "$FAKE_CHEZMOI_STATUS" ] && printf '%s\n' "$FAKE_CHEZMOI_STATUS"
    exit "${FAKE_CHEZMOI_RC:-0}" ;;
esac
exit 0
SH
chmod +x "$cz_fakebin/chezmoi"

if dr_out="$(HOME="$dr_home" PATH="$cz_fakebin:$PATH" \
  FAKE_CHEZMOI_STATUS='MM .npmrc' FAKE_CHEZMOI_RC=0 \
  "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "drift: MM .npmrc" <<< "$dr_out" \
    && grep -Fq "a drift can be intended" <<< "$dr_out"; then
    ok "test passed: a chezmoi status line is warned as drift, doctor stays exit 0"
  else
    printf '%s\n' "$dr_out" >&2
    fail "test failed: drift line not warned"
    status=1
  fi
else
  printf '%s\n' "$dr_out" >&2
  fail "test failed: doctor must stay exit 0 when drift is reported"
  status=1
fi

if dr_out="$(HOME="$dr_home" PATH="$cz_fakebin:$PATH" \
  FAKE_CHEZMOI_STATUS='' FAKE_CHEZMOI_RC=0 \
  "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "no drift: managed files match the source state" <<< "$dr_out" \
    && grep -Fq "npmrc lacks the managed-by header" <<< "$dr_out" \
    && grep -Fxq "[ok] npmrc names no credential (_auth, _authToken, _password)" <<< "$dr_out"; then
    ok "test passed: an empty chezmoi status reports no drift; the headerless npmrc is warned; no token line is ok"
  else
    printf '%s\n' "$dr_out" >&2
    fail "test failed: empty status should report no drift, the headerless npmrc must be warned, and the npmrc without a token line must be ok"
    status=1
  fi
else
  printf '%s\n' "$dr_out" >&2
  fail "test failed: doctor must stay exit 0 with a clean status and a headerless npmrc"
  status=1
fi

if dr_out="$(HOME="$dr_home" PATH="$cz_fakebin:$PATH" \
  FAKE_CHEZMOI_STATUS='' FAKE_CHEZMOI_RC=1 XDG_CONFIG_HOME='' \
  "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fq "chezmoi not initialized for this home; skipping drift check" <<< "$dr_out"; then
    ok "test passed: a failing chezmoi status is skipped, doctor stays exit 0"
  else
    printf '%s\n' "$dr_out" >&2
    fail "test failed: failing status should skip with the not-initialized item"
    status=1
  fi
else
  printf '%s\n' "$dr_out" >&2
  fail "test failed: doctor must stay exit 0 when chezmoi status fails"
  status=1
fi

# ... but with a chezmoi config in this home, a failing status is a config /
# template error (e.g. an unknown profile) that also breaks apply: an action
# naming `chezmoi status`, never the neutral not-initialized skip (#309).
mkdir -p "$dr_home/.config/chezmoi"
printf '[data]\nprofile = "persnal"\n' > "$dr_home/.config/chezmoi/chezmoi.toml"
if dr_out="$(HOME="$dr_home" PATH="$cz_fakebin:$PATH" \
  FAKE_CHEZMOI_STATUS='' FAKE_CHEZMOI_RC=1 XDG_CONFIG_HOME='' \
  "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[warn] chezmoi status failed although this home has a chezmoi config — a config or template error (e.g. an unknown profile) also breaks chezmoi apply; drift is not checked until it is fixed" <<< "$dr_out" \
    && grep -Fxq "        \$ chezmoi status   # read the error, then fix the config or the template" <<< "$dr_out" \
    && ! grep -Fq "chezmoi not initialized for this home" <<< "$dr_out"; then
    ok "test passed: a failing chezmoi status with a config present is an action, not the not-initialized skip"
  else
    printf '%s\n' "$dr_out" >&2
    fail "test failed: a failing status with a chezmoi config must be an action naming chezmoi status"
    status=1
  fi
else
  printf '%s\n' "$dr_out" >&2
  fail "test failed: doctor must stay exit 0 when chezmoi status fails with a config present"
  status=1
fi
# ... and when TMPDIR is not a writable directory, the action names it too:
# chezmoi writes the modify script there before running it, so status fails
# with a correct config as well (#446). TMPDIR is a path under a regular
# file, so no tool doctor runs can create it on the way.
printf 'not a directory\n' > "$dr_home/tmp-file"
if dr_out="$(HOME="$dr_home" PATH="$cz_fakebin:$PATH" TMPDIR="$dr_home/tmp-file/tmp" \
  FAKE_CHEZMOI_STATUS='' FAKE_CHEZMOI_RC=1 XDG_CONFIG_HOME='' \
  "$SCRIPT_DIR/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[warn] chezmoi status failed although this home has a chezmoi config, and TMPDIR is not a writable directory — chezmoi writes the modify scripts there before running them unless its config sets scriptTempDir, which breaks chezmoi status, diff and apply as a config or template error does; drift is not checked until it is fixed" <<< "$dr_out" \
    && grep -Fxq "        \$ chezmoi status   # if the error names a file under TMPDIR, point TMPDIR (or scriptTempDir) at a writable directory; otherwise fix the config or the template" <<< "$dr_out" \
    && ! grep -Fq "a config or template error (e.g. an unknown profile)" <<< "$dr_out" \
    && ! grep -Fq "chezmoi not initialized for this home" <<< "$dr_out"; then
    ok "test passed: a failing chezmoi status with a config present and TMPDIR not a directory names TMPDIR in the action"
  else
    printf '%s\n' "$dr_out" >&2
    fail "test failed: a failing status with a chezmoi config and TMPDIR not a directory must name TMPDIR in the action"
    status=1
  fi
else
  printf '%s\n' "$dr_out" >&2
  fail "test failed: doctor must stay exit 0 when chezmoi status fails with TMPDIR not a directory"
  status=1
fi
rm -rf "$dr_home/.config/chezmoi" "$dr_home/tmp-file"

# AS) Whose Mac this is (#764): the profile this Mac's chezmoi config names,
#     asked of a fake chezmoi, and a chezmoi that cannot get the state lock
#     or does not end.
#     The HOME holds a file that personal uses and doctor offers for removal
#     on work.
as_home="$fixture_home/as-home"
as_fakebin="$fixture_home/as-fakebin"
mkdir -p "$as_home" "$as_fakebin"
printf '# Managed by chezmoi from kosako/dotfiles (npmHardeningMode=enforce).\n' > "$as_home/.npmrc"
# FAKE_LOCK holds the subcommands that fail on the lock, FAKE_DATA the whole
# answer of `chezmoi data`.
cat > "$as_fakebin/chezmoi" <<'SH'
#!/bin/sh
echo "chezmoi: warning: config file template has changed, run chezmoi init to regenerate config file" >&2
case " $FAKE_LOCK " in
  *" $1 "*)
    echo "chezmoi: timeout obtaining persistent state lock, is another instance of chezmoi running?" >&2
    exit 1 ;;
esac
case "$1" in
  --version) echo "chezmoi version v0.0-fake"; exit "${FAKE_VERSION_RC:-0}" ;;
  data) printf '%s\n' "$FAKE_DATA"; exit "${FAKE_DATA_RC:-0}" ;;
  source-path) printf '%s\n' "$FAKE_SOURCE"; exit "${FAKE_SOURCE_RC:-0}" ;;
  status)
    [ -z "$FAKE_STATUS_ERR" ] || { printf '%s\n' "$FAKE_STATUS_ERR" >&2; exit 1; }
    [ -z "$FAKE_STATUS" ] || printf '%s\n' "$FAKE_STATUS" ;;
esac
exit 0
SH
chmod +x "$as_fakebin/chezmoi"
# as_expect LABEL PROFILE [NAME=VALUE...] -- EXPECT_LINE... [! ABSENT_SUBSTRING...]
as_expect() {
  local label="$1" as_profile="$2" as_env=()
  shift 2
  while [[ "$1" != -- ]]; do
    as_env+=("$1")
    shift
  done
  doctor_expect "$label" env -i PATH="$as_fakebin:$PATH" HOME="$as_home" GIT_CONFIG_NOSYSTEM=1 \
    'FAKE_DATA={"profile":"personal"}' ${as_env[@]+"${as_env[@]}"} "$SCRIPT_DIR/doctor.sh" "$as_profile" "$@"
}
# as_ended — the same, for another profile or one that could not be read: the
# report ends in the chezmoi section, with one action and nothing this home
# holds.
as_ended() {
  local label="$1" as_profile="$2" as_env=() as_out as_rc=0 as_after
  shift 2
  while [[ "$1" != -- ]]; do
    as_env+=("$1")
    shift
  done
  shift
  as_out="$(env -i PATH="${as_path:-$as_fakebin:$PATH}" HOME="$as_home" GIT_CONFIG_NOSYSTEM=1 \
    'FAKE_DATA={"profile":"personal"}' ${as_env[@]+"${as_env[@]}"} "$SCRIPT_DIR/doctor.sh" "$as_profile" 2>&1)" || as_rc=$?
  as_after="$(sed '1,/^\[info\] == chezmoi ==$/d; /^\[info\] == next actions /,$d' <<< "$as_out" | grep -v '^\[warn\] ' || true)"
  if [[ "$as_rc" -eq 0 && "$as_after" == "[info] - the report ends here: every section after this one judges this home by profile $as_profile" ]] \
    && expect_report "$as_out" "[info] == next actions (1) ==" "$@" ! "$as_home"; then
    ok "test passed: $label"
  else
    printf '%s\n' "$as_out" >&2
    fail "test failed: $label (exit $as_rc)"
    status=1
  fi
}
as_locked="another chezmoi is running and holds its state lock, so what this doctor asks chezmoi is not checked — an apply that waits for an answer keeps the lock, often in another terminal"
as_step_rm="        then delete the file if it is a leftover from another profile; keep it if this profile should manage it (then fix the module list)"
as_unread() { printf "[info] 1. this Mac's own profile could not be read (%s), so this home is not judged for profile work" "$1"; }
as_expect "AS-a: this Mac's profile is an ok line" personal -- "[ok] profile personal is this Mac's (chezmoi config)" \
  "[ok] no drift: managed files match the source state" ! "is not judged for profile" "the report ends here" "holds its state lock"
#     AS-b) another profile is the one next action, both ways round.
as_ended "AS-b: another profile than this Mac's ends the report" work "FAKE_STATUS=MM .npmrc" -- \
  "[info] 1. this Mac's chezmoi config names profile personal, so this home is not judged for profile work" \
  "        \$ $(shell_quote_safe "$SCRIPT_DIR/doctor.sh") personal"
as_ended "AS-b: the same for personal on a Mac of work" personal 'FAKE_DATA={"profile":"work"}' "FAKE_STATUS=MM .npmrc" -- \
  "[info] 1. this Mac's chezmoi config names profile work, so this home is not judged for profile personal" \
  "        \$ $(shell_quote_safe "$SCRIPT_DIR/doctor.sh") work"
#     AS-c) a config without the key is the one case that is "none": the file
#           is offered for removal, as before.
for as_data in '{}' '{"profile":null}'; do
  as_expect "AS-c: a config without a profile ($as_data) is not compared" work "FAKE_DATA=$as_data" -- \
    "[info] - profile not compared with this Mac's: chezmoi names none for this home" "$as_step_rm" \
    ! "is not judged for profile" "the report ends here"
done
#     AS-d) a profile that could not be read is not "none", and ends the
#           report too. So does an answer that names no profile, names two,
#           or is not one object (a name with a line break or a NUL is no
#           name, not the name without it), a name policy does not have (it
#           is not shown), and a home where chezmoi is not on PATH and whose
#           config is there, or may be behind a directory nobody can search.
as_ended "AS-d: a profile chezmoi data does not give is unread" work FAKE_DATA_RC=1 -- \
  "$(as_unread "chezmoi data failed")" "        \$ chezmoi status   # read the error, fix the config, then run doctor again"
for as_data in '' null '[]' '"work"' '{"profile":""}' '{"profile":false}' '{"profile":["work"]}' \
  $'{"profile":"work"}\n[]' $'{}\n[]' $'{"profile":"work"}\n{"profile":"work"}' '{"profile":"work","profile":null}' \
  '{"profile":null,"profile":"work"}' '{"profile":"work\n"}' '{"profile":"wo\u0000rk"}' '{"profile":"wo\\rk"}'; do
  as_ended "AS-d: an answer without a name (${as_data:-no output}) is unread" work "FAKE_DATA=$as_data" -- \
    "$(as_unread "chezmoi data gives no name for it")" "        set profile in the chezmoi config to the name of one, then run doctor again"
done
for as_data in '{"profile":"null"}' '{"profile":"no-such-profile"}'; do
  as_ended "AS-d: a name policy does not have ($as_data) is unread and not shown" work "FAKE_DATA=$as_data" -- \
    "$(as_unread "the chezmoi config names one that .chezmoidata/profiles.yaml does not have")" ! "no-such-profile"
done
mkdir -p "$as_home/.config/chezmoi"
printf 'x = 1\n' > "$as_home/.config/chezmoi/chezmoi.toml"
as_nocz="$fixture_home/as-nocz"
mkdir -p "$as_nocz"
ln -s "$(command -v yq)" "$as_nocz/yq"
as_path="$as_nocz:/usr/bin:/bin"
as_nocz_first="$(as_unread "chezmoi not found, and this home may have a chezmoi config")"
as_ended "AS-d: no chezmoi on PATH in a home with a config is unread" work -- "$as_nocz_first" "        put chezmoi on PATH, then run doctor again"
if [[ "$(id -u)" != "0" ]]; then
  chmod 600 "$as_home/.config/chezmoi"
  as_ended "AS-d: a config directory that cannot be searched is not one without a config" work -- "$as_nocz_first"
  chmod 700 "$as_home/.config/chezmoi"
fi
#           A link is a config, wherever it leads.
mv "$as_home/.config/chezmoi/chezmoi.toml" "$as_home/chezmoi.toml"
ln -s none "$as_home/.config/chezmoi/chezmoi.toml"
as_ended "AS-d: a config that is a link to nothing is there" work -- "$as_nocz_first"
rm -f "$as_home/.config/chezmoi/chezmoi.toml"
mv "$as_home/chezmoi.toml" "$as_home/.config/chezmoi/chezmoi.toml"
#           A name too long to open is not one that is missing, although its
#           directory can be entered (Codex review on PR #778).
as_long="$(cd "$as_home" && pwd -P)/long"
as_long_max="$(getconf PATH_MAX /)"
while ((${#as_long} < as_long_max - 16)); do # with /chezmoi, 8 below the limit
  as_long_part=$((as_long_max - 17 - ${#as_long}))
  ((as_long_part <= 200)) || as_long_part=$((as_long_part < 210 ? 100 : 200))
  as_long+="/$(printf '%*s' "$as_long_part" '' | tr ' ' x)"
done
mkdir -p "$as_long/chezmoi"
as_ended "AS-d: a config whose name is too long to open is not one that is missing" work "XDG_CONFIG_HOME=$as_long" -- "$as_nocz_first"
rm -rf "$as_home/long"
as_path=""
#     AS-e) the lock, in a home with a config: status fails on it and data
#           answers, as chezmoi does. One action, no config error. An error
#           that quotes chezmoi's line, in a line or as a line of its own
#           with more after it, is a config error and is not shown.
as_expect "AS-e: a lock is an action of its own, never a config error" personal FAKE_LOCK=status -- \
  "[ok] profile personal is this Mac's (chezmoi config)" "[warn] $as_locked" "        answer or stop that chezmoi, then run doctor again" \
  "[info] - drift not checked: another chezmoi holds the state lock" ! "a config or template error" "no drift:"
as_expect "AS-e: the same when the lock is met first for the source directory" personal "FAKE_LOCK=source-path status" -- \
  "[warn] $as_locked" "[info] - drift not checked: another chezmoi holds the state lock" ! "a config or template error" "no drift:" "apply source not checked" "chezmoi apply writes from" "[ok] source directory"
#           One action however many questions the lock would fail.
for as_lock in status "source-path status" "--version source-path status"; do
  as_out="$(env -i PATH="$as_fakebin:$PATH" HOME="$as_home" GIT_CONFIG_NOSYSTEM=1 'FAKE_DATA={"profile":"personal"}' \
    "FAKE_LOCK=$as_lock" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" || true
  if [[ "$(grep -Fc "$as_locked" <<< "$as_out")" -eq 2 && "$(grep -Fxc "[warn] $as_locked" <<< "$as_out")" -eq 1 \
    && "$(grep -Fxc "        answer or stop that chezmoi, then run doctor again" <<< "$as_out")" -eq 1 ]] \
    && ! grep -Fq "its version could not be read" <<< "$as_out"; then
    ok "test passed: AS-e: the lock ($as_lock) is one warning and one next action"
  else
    printf '%s\n' "$as_out" >&2
    fail "test failed: AS-e: the lock ($as_lock) must be one warning and one next action"
    status=1
  fi
done
as_ended "AS-e: chezmoi data that meets the lock is the lock's action alone" work FAKE_LOCK=data -- "[info] 1. $as_locked"
as_lock_line="chezmoi: timeout obtaining persistent state lock, is another instance of chezmoi running?"
for as_err in "chezmoi: template: x: $as_lock_line" "$as_lock_line"$'\nand more' "chezmoi: template: x"$'\n'"$as_lock_line now"; do
  as_expect "AS-e: an error that quotes the lock's line is not the lock (${as_err//$'\n'/ | })" personal "FAKE_STATUS_ERR=$as_err" -- \
    "~[warn] chezmoi status failed although this home has a chezmoi config" ! "state lock" "no drift:"
done
if [[ "$(id -u)" != "0" ]]; then # root enters it anyway
  chmod 600 "$as_home/.config/chezmoi"
  as_expect "AS-e: a config that cannot be told to be there is not said to be" personal "FAKE_STATUS_ERR=chezmoi: template: x" -- \
    "~[warn] chezmoi status failed, and whether this home has a chezmoi config cannot be told — a config or template error" \
    ! "although this home has a chezmoi config" "chezmoi not initialized for this home"
  chmod 700 "$as_home/.config/chezmoi"
fi
rm -rf "$as_home/.config/chezmoi"
doctor_expect "AS-f: a home without chezmoi and its config is judged" env -i PATH="$as_nocz:/usr/bin:/bin" HOME="$as_home" GIT_CONFIG_NOSYSTEM=1 \
  "$SCRIPT_DIR/doctor.sh" work -- "[warn] chezmoi not found" "$as_step_rm" ! "is not judged for profile" "the report ends here"
#     AS-g) the directory an apply writes from (its states are for
#           test-doctor-states.sh): main is ok, another branch or none is an
#           action, ahead of the applies other sections name. One that could
#           not be read is a warning, never an ok.
as_src="$fixture_home/as src"
as_git() { env -i PATH="$PATH" HOME="$as_home" GIT_CONFIG_NOSYSTEM=1 git -C "$as_src" -c user.name=t -c user.email=t@example.invalid "$@"; }
mkdir -p "$as_src"
as_git init -q --template= -b main
as_git commit -q --allow-empty -m init
as_commit="$(as_git rev-parse --short=7 HEAD)"
as_expect "AS-g: main is ok, whatever repository an exported GIT_DIR names" personal FAKE_SOURCE="$as_src" GIT_DIR="$as_home/none" -- \
  "[ok] chezmoi apply writes from $as_src (main at $as_commit)" ! "not from main" "apply source not checked"
as_git switch -q -c main-2
for as_at in main-2 "no branch"; do
  [[ "$as_at" == main-2 ]] || as_git switch -q --detach
  as_out="$(env -i PATH="$as_fakebin:$PATH" HOME="$as_home" GIT_CONFIG_NOSYSTEM=1 'FAKE_DATA={"profile":"personal"}' \
    FAKE_SOURCE="$as_src" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" || true
  as_order="$(sed -n '/^\[info\] == next actions (/,$p' <<< "$as_out" | sed -n 's/^\[info\] 1\. chezmoi apply writes from .*/main/p; s/^        \$ chezmoi apply.*/apply/p' | uniq | tr '\n' ' ')"
  if [[ "$as_order" == "main apply " ]] && expect_report "$as_out" \
    "[warn] chezmoi apply writes from $as_src ($as_at at $as_commit), not from main — an apply writes what is checked out there, merged or not" \
    "        \$ env -i PATH=\"\$PATH\" HOME=\"\$HOME\" git -C $(shell_quote_safe "$as_src") status   # go back to main before any chezmoi apply, unless you mean to try what is there" \
    "[ok] no drift: managed files match the source state" ! "[ok] chezmoi apply writes from"; then
    ok "test passed: AS-g: $as_at is the first next action, ahead of every apply"
  else
    printf '%s\n' "$as_out" >&2
    fail "test failed: AS-g: $as_at must be the first next action, ahead of every apply (order: $as_order)"
    status=1
  fi
done
as_expect "AS-g: a source-path that fails is not checked, never ok" personal FAKE_SOURCE="$as_src" FAKE_SOURCE_RC=1 -- \
  "[warn] apply source not checked: chezmoi source-path failed" "[ok] no drift: managed files match the source state" \
  ! "chezmoi apply writes from" "holds its state lock"
as_expect "AS-g: a source that is no repository is not checked" personal FAKE_SOURCE="$as_home" -- \
  "[warn] apply source not checked: what is checked out in $as_home could not be read (not a directory this user can read, not the work tree of a git repository, no commit there, or a git that fails or does not know --no-lazy-fetch)" \
  ! "chezmoi apply writes from"
as_expect "AS-g: a source that is not there yet is not a warning" personal FAKE_SOURCE="$as_home/none" -- \
  "[info] - chezmoi has no source directory for this home yet: $as_home/none is not there" ! "apply source not checked" "chezmoi apply writes from"
#     AS-h) a chezmoi that does not end (#771) is ended at the deadline (3
#           seconds in this copy) with the child it waits for. That is an
#           action of its own, whatever chezmoi printed before (the lock's
#           line among it) and whether or not the home has a config, and
#           chezmoi is not asked again. The fake notes what it was asked.
as_root="$fixture_home/.dotfiles-as"
as_hangbin="$fixture_home/as-hangbin"
copy_repo_fixture "$as_root"
mkdir -p "$as_hangbin"
sed 's/^chezmoi_deadline=30$/chezmoi_deadline=3/' "$as_root/scripts/doctor.sh" > "$as_hangbin/doctor.tmp"
if cmp -s "$as_hangbin/doctor.tmp" "$as_root/scripts/doctor.sh"; then
  fail "test failed: AS-h fixture: chezmoi_deadline not found in doctor.sh"
  status=1
fi
cat "$as_hangbin/doctor.tmp" > "$as_root/scripts/doctor.sh"
cat > "$as_hangbin/chezmoi" <<SH
#!/bin/sh
echo "\$1" >> $(shell_single_quote "$as_hangbin/asked")
if [ "\$1" = "\$FAKE_HANG" ]; then
  echo "MM .partial"
  echo "$as_lock_line" >&2
  sh -c 'trap "" TERM HUP; exec sleep 45' &
  echo "\$\$ \$!" > $(shell_single_quote "$as_hangbin/pids")
  [ -z "\$FAKE_TERM" ] || { sleep 1; kill -TERM 0; }
  wait
  echo finished > $(shell_single_quote "$as_hangbin/finished")
fi
exec $(shell_single_quote "$as_fakebin/chezmoi") "\$@"
SH
chmod +x "$as_hangbin/chezmoi"
# as_hang_left — why the last hang was not ended with all of it, or nothing.
as_hang_left() {
  local pid="" child=""
  read -r pid child < "$as_hangbin/pids" || true
  [[ -n "$child" ]] || { printf 'the chezmoi that hangs never ran\n'; return 0; }
  gone_soon "$pid" "$child" || printf 'chezmoi or its child is still running\n'
  [[ ! -e "$as_hangbin/finished" ]] || printf 'doctor waited for chezmoi\n'
}
# as_hang LABEL HANG ASKED -- CHECK... — one run whose `chezmoi HANG` hangs,
# after which chezmoi must have been asked ASKED.
as_hang() {
  local label="$1" hang="$2" asked="$3" got why
  shift 3
  rm -f "$as_hangbin/asked" "$as_hangbin/pids" "$as_hangbin/finished"
  doctor_expect "$label" env -i PATH="$as_hangbin:$PATH" HOME="$as_home" GIT_CONFIG_NOSYSTEM=1 \
    'FAKE_DATA={"profile":"personal"}' FAKE_SOURCE="$as_home/none" FAKE_HANG="$hang" "$as_root/scripts/doctor.sh" personal "$@"
  got="$(tr '\n' ' ' < "$as_hangbin/asked")"
  why="$(as_hang_left)"
  if [[ "$got" == "$asked " && -z "$why" ]]; then
    ok "test passed: $label: nothing of it is left, and chezmoi is not asked again"
  else
    fail "test failed: $label: ${why:-chezmoi was asked: $got(want: $asked)}"
    status=1
  fi
}
as_silent() { printf '%s' "chezmoi $1 gave no answer within 3s and was ended, so what this doctor asks chezmoi is not checked — a modify script or a template that runs a command may not end, and chezmoi apply would wait for it too"; }
as_silent_step="        \$ chezmoi status   # if it ends, run doctor again; if not, stop it (Ctrl-C) and look at what it runs"
as_silent_drift="[info] - drift not checked: chezmoi gave no answer within 3s"
as_silent_not=("a config or template error" "chezmoi not initialized" "no drift:" "state lock" "apply source not checked" ".partial")
mkdir -p "$as_home/.config/chezmoi"
printf 'x = 1\n' > "$as_home/.config/chezmoi/chezmoi.toml"
as_hang "AS-h: a chezmoi status without an end is not checked in a home with a config" status "data --version source-path status" -- \
  "[warn] $(as_silent status)" "$as_silent_step" "$as_silent_drift" "[info] - chezmoi has no source directory for this home yet: $as_home/none is not there" \
  "[ok] chezmoi: chezmoi version v0.0-fake" ! "${as_silent_not[@]}"
rm -rf "$as_home/.config/chezmoi"
as_hang "AS-h: the same in a home without one" status "data --version source-path status" -- \
  "[warn] $(as_silent status)" "$as_silent_step" "$as_silent_drift" ! "${as_silent_not[@]}"
as_hang "AS-h: after a chezmoi --version without an end, what it would be asked later is not checked" --version "data --version" -- \
  "[warn] $(as_silent --version)" "$as_silent_step" "$as_silent_drift" ! "[ok] chezmoi:" "chezmoi found, but" "chezmoi has no source directory" "${as_silent_not[@]}"
as_hang "AS-h: a chezmoi data without an end is that action alone, and ends the report" data data -- \
  "[info] == next actions (1) ==" "[info] 1. $(as_silent data)" "$as_silent_step" \
  "[info] - the report ends here: every section after this one judges this home by profile personal" ! "could not be read" "[ok] chezmoi:" "${as_silent_not[@]}"
#           A doctor whose whole process group (a job of its own here) gets a
#           TERM meanwhile takes chezmoi and its child along, from the first
#           question on. The deadline is the real one, which does not come.
rm -f "$as_hangbin/pids" "$as_hangbin/finished"
if (
  set -m
  env -i PATH="$as_hangbin:$PATH" HOME="$as_home" GIT_CONFIG_NOSYSTEM=1 FAKE_HANG=data FAKE_TERM=1 "$SCRIPT_DIR/doctor.sh" personal &
  wait "$!"
) > "$as_hangbin/interrupt.out" 2>&1; then as_rc=0; else as_rc=$?; fi
as_why="$(as_hang_left)"
if [[ "$as_rc" -eq 143 && -z "$as_why" ]]; then
  ok "test passed: AS-h: a TERM to the group while chezmoi data hangs ends doctor by the signal, with chezmoi and its child"
else
  tail -5 "$as_hangbin/interrupt.out" >&2
  fail "test failed: AS-h: a TERM to the group while chezmoi data hangs must end doctor by the signal, with chezmoi and its child (rc=$as_rc; ${as_why:-nothing left})"
  status=1
fi
#           One that fails at once is only that question unanswered.
as_expect "AS-h: a chezmoi --version that fails is no version, and the rest is asked" personal FAKE_VERSION_RC=1 -- \
  "[warn] chezmoi found, but its version could not be read: chezmoi --version failed" "[ok] no drift: managed files match the source state" \
  ! "[ok] chezmoi:" "gave no answer"
rm -rf "$as_home" "$as_fakebin" "$as_nocz" "$as_src" "$as_root" "$as_hangbin"

# DS) display_safe (#335): values doctor did not make itself reach a report
#     line only through display_safe. DS-U checks the helper itself
#     (extracted from lib-policy.sh, run under LC_ALL=C and the inherited
#     locale); DS-1 plants a terminal escape, a BEL, a C1 control, a bidi
#     override and an invalid byte in every such source at once — another
#     tool's output (agent-tools status.sh, herdr, npm, git, chezmoi,
#     corepack, go, brew, as doctor and its catalog drift read them) and
#     names others can shape (a repo directory, OpenCode plugin files, the
#     backup marker, a Codex project key, a go binary) —
#     and expects each shown with `?` in its place and not one raw byte of
#     them anywhere in the report. The usage reader's reason and the Codex
#     rules file names are pinned in their own sections (UR-3b, AIP-5).
ds_fns="$(sed -n '/^shell_quote_safe() {/,/^}/p; /^display_safe_into() {/,/^}/p; /^display_safe() {/,/^}/p' "$SCRIPT_DIR/lib-policy.sh")"
# ds_misses LOCALE — run the helper cases under LC_ALL=LOCALE ('' keeps the
# inherited locale), each in a bash of its own under set -euo pipefail (the
# helper must return 0 and survive errexit); print each miss.
ds_misses() {
  (
    [[ -z "$1" ]] || export LC_ALL="$1"
    ds_case() {
      local got rc=0
      got="$(bash -c 'set -euo pipefail; eval "$1"; display_safe "$2"; printf x' _ "$ds_fns" "$1")" || rc=$?
      if [[ "$rc" -ne 0 || "$got" != *x ]]; then
        printf '  [LC_ALL=%s] %q -> exit %s under set -euo pipefail\n' "${3:-inherited}" "$1" "$rc"
        return 0
      fi
      got="${got%x}"
      [[ "$got" == "$2" ]] || printf '  [LC_ALL=%s] %q -> %q (expected %q)\n' "${3:-inherited}" "$1" "$got" "$2"
    }
    eval "$ds_fns"
    # shell_quote_safe: ASCII only, and pasted back it is the value again.
    local q path=$'/r/re\xe2\x80\xaepo/\xe4\xb8\x80/'"it's"$'\033[1m x\xff'
    q="$(shell_quote_safe "$path")"
    if [[ "$q" == *[![:print:]]* ]] || LC_ALL=C grep -q $'[\x80-\xff]' <<< "$q"; then
      printf '  [LC_ALL=%s] shell_quote_safe left a raw byte: %s\n' "${1:-inherited}" "$(printf '%s' "$q" | LC_ALL=C od -c | head -2 | tr -s ' ')"
    elif [[ "$(eval "printf '%s' $q")" != "$path" ]]; then
      printf '  [LC_ALL=%s] shell_quote_safe does not round-trip\n' "${1:-inherited}"
    fi
    ds_case 'plain ascii 1.2-3_x' 'plain ascii 1.2-3_x' "$1"
    ds_case "a"$'\033'"[31mb" 'a?[31mb' "$1"
    ds_case "x"$'\r'"y"$'\n'"z"$'\t'"w"$'\177' 'x?y?z?w?' "$1"
    ds_case '設定 file がありません' '設定 file がありません' "$1"
    ds_case "c1"$'\xc2\x9b'"x" 'c1?x' "$1"
    ds_case "nbsp"$'\xc2\xa0'"ok" "nbsp"$'\xc2\xa0'"ok" "$1"
    ds_case "rlo"$'\xe2\x80\xae'"x lri"$'\xe2\x81\xa6'"y" 'rlo?x lri?y' "$1"
    ds_case "zwsp"$'\xe2\x80\x8b'"ok" "zwsp"$'\xe2\x80\x8b'"ok" "$1"
    ds_case "bad"$'\xff'"x lone"$'\x9b'"y" 'bad?x lone?y' "$1"
    ds_case "trunc"$'\xe3\x81' 'trunc??' "$1"
    ds_case "overlong"$'\xc0\xaf'" "$'\xe0\x80\xaf' 'overlong?? ???' "$1"
    ds_case "surrogate"$'\xed\xa0\x80' 'surrogate???' "$1"
    ds_case "emoji"$'\xf0\x9f\x98\x80' "emoji"$'\xf0\x9f\x98\x80' "$1"
    ds_case "min4"$'\xf0\x90\x80\x80'" max"$'\xf4\x8f\xbf\xbf' "min4"$'\xf0\x90\x80\x80'" max"$'\xf4\x8f\xbf\xbf' "$1"
    ds_case "overlong4"$'\xf0\x80\x80\x80' 'overlong4????' "$1"
    ds_case "toohigh"$'\xf4\x90\x80\x80' 'toohigh????' "$1"
    ds_case "q'and\"dq" "q'and\"dq" "$1"
    ds_case '' '' "$1"
  )
}
if [[ -z "$ds_fns" ]]; then
  fail "test failed: display_safe / shell_quote_safe not found in lib-policy.sh"
  status=1
elif ds_out="$(ds_misses C; ds_misses '')" && [[ -z "$ds_out" ]]; then
  ok "test passed: display_safe keeps valid UTF-8 and turns controls, bidi overrides and invalid bytes into ? (locale-independent, exit 0 under set -euo pipefail); shell_quote_safe is ASCII-only and round-trips"
else
  fail "test failed: display_safe drifted:"
  printf '%s\n' "$ds_out" >&2
  status=1
fi

# DS-S) the sink: every report helper (ok / info / section / item / warn /
#       fail) and the next-actions summary pass the whole line through
#       display_safe, whatever site built it — checked with lib-policy.sh
#       sourced in a bash of its own, under the inherited locale.
ds_sink_out="$(bash -c 'set -euo pipefail; SCRIPT_DIR="$1"; source "$SCRIPT_DIR/lib-policy.sh"
  v=$'"'"'e\033[2Jb\xe2\x80\xaex\xff'"'"'
  ok "o $v"; info "i $v"; section "s $v"; item "t $v"; warn "w $v"; fail "f $v"
  action "a $v" "step $v"; report_actions' _ "$SCRIPT_DIR" 2>&1)" || true
ds_sink_missing=""
for ds_line in "[ok] o e?[2Jb?x?" "[info] i e?[2Jb?x?" "[info] == s e?[2Jb?x? ==" "[info] - t e?[2Jb?x?" \
  "[warn] w e?[2Jb?x?" "[fail] f e?[2Jb?x?" "[warn] a e?[2Jb?x?" "[info] 1. a e?[2Jb?x?" "        step e?[2Jb?x?"; do
  grep -Fxq -- "$ds_line" <<< "$ds_sink_out" || ds_sink_missing+="  $ds_line"$'\n'
done
if [[ -z "$ds_sink_missing" ]] && ! LC_ALL=C grep -q $'[\033\x80-\xff]' <<< "$ds_sink_out"; then
  ok "test passed: every report helper and the next-actions summary show the whole line through display_safe"
else
  printf '%s\nmissing:\n%s' "$ds_sink_out" "$ds_sink_missing" | LC_ALL=C od -c | head -40 >&2
  fail "test failed: a report helper printed a line without display_safe"
  status=1
fi

ds_home="$fixture_home/ds-home"
ds_bin="$fixture_home/ds-bin"
ds_esc=$'\033'
ds_bel=$'\007'
ds_c1=$'\xc2\x9b'
ds_rlo=$'\xe2\x80\xae'
ds_ff=$'\xff'
ds_real_git="$(command -v git)"
mkdir -p "$ds_home/.config/opencode/plugins" "$ds_home/.local/state/dotfiles" "$ds_home/.codex" "$ds_bin" "$ds_home/at/scripts"
# another tool's output: agent-tools status.sh, herdr, npm
write_root_pinned_status_sh "$ds_home/at/scripts/status.sh" \
  '{"contract_version":3,"repo":{"present":true,"clean":true},"assets":{"total":1,"manifest_errors":0},"checks":{"manifest_validation":"fail\u001b[2J","prompt_injection_static":"pass"},"generated":{"total":1,"stale":0},"register":{"catalog_present":false},"sync_targets":[{"tool":"co\u001b]0;x\u0007dex","name":"d","state":"conflict"}]}'
cat > "$ds_bin/herdr" <<SH
#!/bin/sh
[ "\$1" = integration ] && [ "\$2" = status ] || exit 2
printf '%s\n' "claude: not installed (x)" "codex: not installed (y)" "opencode: not${ds_esc}[2J installed (z)"
SH
cat > "$ds_bin/opencode" <<'SH'
#!/bin/sh
exit 0
SH
cat > "$ds_bin/npm" <<SH
#!/bin/sh
case "\$1" in
  --version) printf '%s\n' "1${ds_esc}[2J" ;;
  config) [ "\$3" = userconfig ] && printf '%s\n' "/x${ds_c1}y${ds_ff}z/.npmrc" || printf 'true\n' ;;
  root) printf '%s\n' "/r${ds_esc}[1moot" ;;
  ls) printf '%s\n' '{"dependencies":{"ev\\u001b[31mil":{}}}' ;;
esac
exit 0
SH
# The fake git also writes an escape to stderr (a shim's or a config error's
# text): doctor must not pass a command's stderr through either.
cat > "$ds_bin/git" <<SH
#!/bin/sh
if [ "\$1" = --version ]; then printf '%s\n' "git version 2${ds_esc}[2J"; printf '%s\n' "shim${ds_esc}]0;x${ds_bel}" >&2; exit 0; fi
if [ "\$1" = config ] && [ "\$2" = --global ]; then printf '%s\n' "warn${ds_esc}[5m" >&2; fi
exec "$ds_real_git" "\$@"
SH
cat > "$ds_bin/chezmoi" <<SH
#!/bin/sh
if [ "\$1" = --version ]; then printf '%s\n' "chezmoi version v2${ds_bel}x"; exit 0; fi
if [ "\$1" = data ]; then echo '{"profile":"personal"}'; exit 0; fi
exit 1
SH
cat > "$ds_bin/corepack" <<SH
#!/bin/sh
printf '%s\n' "0.3${ds_rlo}1"
SH
cat > "$ds_bin/brew" <<SH
#!/bin/sh
case "\$*" in
  leaves*) printf '%s\n' "le${ds_esc}[31maf" ;;
  "list --cask"*) printf '%s\n' "ca${ds_c1}sk" ;;
esac
exit 0
SH
# A bidi override, not a control: go_bin_dir refuses a path with a control
# character, and under a UTF-8 locale macOS counts U+202E as one too, so the
# run is in the C locale (display_safe does not depend on it; DS-U checks).
ds_gobin="$ds_home/g${ds_rlo}o/bin"
mkdir -p "$ds_gobin"
: > "$ds_gobin/b${ds_esc}[31min"
chmod +x "$ds_gobin/b${ds_esc}[31min"
cat > "$ds_bin/go" <<SH
#!/bin/sh
[ "\$1" = env ] || exit 2
case "\$2" in
  GOBIN) printf '%s\n' "$ds_gobin" ;;
  GOPATH) printf '%s\n' "$ds_home/go" ;;
  *) exit 2 ;;
esac
SH
chmod +x "$ds_bin/herdr" "$ds_bin/opencode" "$ds_bin/npm" "$ds_bin/git" "$ds_bin/chezmoi" "$ds_bin/corepack" "$ds_bin/brew" "$ds_bin/go"
mkdir -p "$ds_home/.config/git"
: > "$ds_home/.config/git/ignore"
# names others can shape: a repo directory, plugin files, the marker, a
# Codex project key
ds_repo="$ds_home/src/personal/re${ds_esc}[31mpo"
env -i PATH="$PATH" HOME="$ds_home" GIT_CONFIG_NOSYSTEM=1 git init -q --template= "$ds_repo"
env -i PATH="$PATH" HOME="$ds_home" GIT_CONFIG_NOSYSTEM=1 \
  git -C "$ds_repo" remote add origin "https://user:canary-ds-335@example.invalid/x.git"
env -i PATH="$PATH" HOME="$ds_home" GIT_CONFIG_NOSYSTEM=1 \
  git -C "$ds_repo" remote add "ev${ds_rlo}il" "https://user:canary-ds-335@example.invalid/y.git"
printf '// personal\n' > "$ds_home/.config/opencode/plugins/personal-x${ds_esc}[31m.js"
printf '// copy\n' > "$ds_home/.config/opencode/plugins/personal-y${ds_rlo}z.ts"
printf '// listed\n' > "$ds_home/.config/opencode/plugins/personal-w${ds_esc}[1m.js"
printf '{"plugin":["personal-w\\u001b[1m"]}\n' > "$ds_home/.config/opencode/opencode.json"
printf '{"schema_version":1,"last_success":"2026%s[2J","archive":"a%sb.age","file_count":2,"capture_incomplete":false}\n' "$ds_esc" "$ds_rlo" \
  > "$ds_home/.local/state/dotfiles/private-backup.json"
printf '[projects."/gone\\u202eproj"]\ntrust_level = "trusted"\n' > "$ds_home/.codex/config.toml"
# doctor itself runs from a repo copy whose directory name carries an escape
# (the checkout's own path is a name someone chose too).
ds_repo_copy="$fixture_home/do${ds_esc}[7mtfiles"
copy_repo_fixture "$ds_repo_copy"
ds_repo_shown="$(cd "$ds_repo_copy" && pwd)"
ds_repo_shown="${ds_repo_shown//$ds_esc/?}"
if ds_out="$(env -u OPENCODE_CONFIG -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u GIT_CONFIG_GLOBAL HOME="$ds_home" AGENT_TOOLS="$ds_home/at" \
    GIT_CONFIG_NOSYSTEM=1 LC_ALL=C PATH="$ds_bin:$PATH" "$ds_repo_copy/scripts/doctor.sh" personal 2>&1)"; then
  ds_missing=""
  for ds_line in \
    "[warn] check manifest_validation: fail?[2J" \
    "[warn] agent-tools sync conflicts (unmanaged same-name targets; tools: co?]0;x?dex); sync must not change them" \
    "[warn] herdr's own view: opencode integration not checked: herdr integration status names no state that doctor knows for it" \
    "[info] - this doctor runs from $ds_repo_shown (what an apply writes from: managed drift, below)" \
    "[info] - npm userconfig=/x?y?z/.npmrc" \
    "[ok] git: git version 2?[2J" \
    "[ok] chezmoi: chezmoi version v2?x" \
    "[ok] corepack: 0.3?1" \
    "[warn] go install target is $ds_home/g?o/bin, not ~/go/bin" \
    "[info] - go bin: $ds_home/g?o/bin" \
    "[warn] undeclared: b?[31min (go binary not in catalog)" \
    "(global root: /r?[1moot)" \
    "[warn] undeclared: ev?[31mil (npm global not in catalog)" \
    "[warn] undeclared: le?[31maf (brew_formula leaf not in catalog)" \
    "[warn] undeclared: ca?sk (brew_cask not in catalog)" \
    "[warn] credential-like userinfo in remote URL: repo=$ds_home/src/personal/re?[31mpo remote=origin (URL not shown)" \
    "[warn] credential-like userinfo in remote URL: repo=$ds_home/src/personal/re?[31mpo remote=ev?il (URL not shown)" \
    "[ok] agent-tools plugin personal-x?[31m.js in the global plugins dir" \
    "[warn] agent-tools plugin personal-w?[1m is also listed in an OpenCode config's plugin key" \
    "[warn] npm version '1?[2J' not recognized" \
    "[warn] agent-tools plugin copy that OpenCode may load twice: $ds_home/.config/opencode/plugins/personal-y?z.ts (" \
    "[ok] last backup: 2026?[2J (archive: a?b.age, files: 2, capture: complete)" \
    "[warn] stale Codex projects trust (path no longer exists): /gone?proj — leftover grant"; do
    grep -Fq -- "$ds_line" <<< "$ds_out" || ds_missing+="  $ds_line"$'\n'
  done
  ds_raw=""
  for ds_byte in "$ds_esc" "$ds_bel" "$ds_c1" "$ds_rlo" "$ds_ff"; do
    LC_ALL=C grep -Fq -- "$ds_byte" <<< "$ds_out" && ds_raw+=" $(printf '%q' "$ds_byte")"
  done
  # herdr's word for opencode is no state doctor knows, so it is not shown.
  if [[ -z "$ds_missing" && -z "$ds_raw" ]] && ! grep -Fq "canary-ds-335" <<< "$ds_out" \
    && ! grep -Fq "not?[2J installed" <<< "$ds_out"; then
    ok "test passed: every value doctor did not make itself is shown through display_safe (no raw control, C1 or bidi byte in the report)"
  else
    printf '%s\n' "$ds_out" | LC_ALL=C cat -v >&2
    printf 'missing:\n%sraw bytes in the report:%s\n' "$ds_missing" "${ds_raw:- none}" >&2
    fail "test failed: an outside value reached the report without display_safe"
    status=1
  fi
else
  printf '%s\n' "$ds_out" | LC_ALL=C cat -v >&2
  fail "test failed: doctor must stay exit 0 (display_safe sources)"
  status=1
fi
rm -rf "${ds_home:?}" "${ds_bin:?}" "${ds_repo_copy:?}"

# DS-2) a repo directory with a bidi override, in the inherited locale (where
#       bash 3.2's %q leaves bytes raw): the Claude allow watcher names its
#       settings file in the warn line and in the next-actions step through
#       shell_quote_safe, so the report holds no raw byte of it (an ordinary
#       non-ASCII character in the name too: the quoting is ASCII-only).
ds2_home="$fixture_home/ds2-home"
ds2_file="$ds2_home/src/personal/rl${ds_rlo}o"$'\xe4\xb8\x80'"/.claude/settings.local.json"
mkdir -p "${ds2_file%/*}"
printf '{"permissions":{"allow":["Bash(sudo -v)"]}}\n' > "$ds2_file"
ds2_quoted="$(shell_quote_safe "$ds2_file")"
if ds_out="$(HOME="$ds2_home" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" \
  && grep -Fq "[warn] 1 outward probe(s) auto-allowed for Claude by project-level allow rules in $ds2_quoted: 'sudo -v'" <<< "$ds_out" \
  && grep -Fq "        edit $ds2_quoted: remove the allow rules" <<< "$ds_out" \
  && ! LC_ALL=C grep -Fq -- "$ds_rlo" <<< "$ds_out"; then
  ok "test passed: a Claude project path with a bidi override is quoted ASCII-only in the warn and the step"
else
  printf '%s\n' "$ds_out" | LC_ALL=C cat -v >&2
  fail "test failed: a Claude project path with a bidi override reached the report raw"
  status=1
fi
rm -rf "${ds2_home:?}"

# DS-3) the policy validation's failure path names the checkout's data files:
#       a checkout whose directory name carries an escape, with a data file
#       missing, still fails (exit 1) and shows the path with `?`.
ds3_copy="$fixture_home/mi${ds_esc}[1mss"
copy_repo_fixture "$ds3_copy"
rm -f "$ds3_copy/.chezmoidata/modules.yaml"
ds3_rc=0
ds_out="$(HOME="$fixture_home" "$ds3_copy/scripts/doctor.sh" personal 2>&1)" || ds3_rc=$?
if [[ "$ds3_rc" -ne 0 ]] && grep -Fq "[fail] missing data file:" <<< "$ds_out" \
  && grep -Fq "mi?[1mss/" <<< "$ds_out" && ! grep -Fq "$ds_esc" <<< "$ds_out"; then
  ok "test passed: a failing policy validation in a checkout named with an escape fails and shows the path with ?"
else
  printf '%s\n' "$ds_out" | LC_ALL=C cat -v >&2
  fail "test failed: the policy validation's failure path reached the report raw (exit $ds3_rc)"
  status=1
fi
rm -rf "${ds3_copy:?}"

# DS-4) text tools that parse another tool's output run in the C locale with
#       stderr discarded: under a UTF-8 locale awk / cut / grep report an
#       invalid byte with the input quoted, past every report helper. A
#       remote URL, npm's version and herdr's answer carry an invalid byte and
#       an escape; the run keeps the inherited locale, the remote is still
#       flagged, and no raw byte of them reaches the report.
ds4_home="$fixture_home/ds4-home"
ds4_bin="$fixture_home/ds4-bin"
mkdir -p "$ds4_bin"
ds4_repo="$ds4_home/src/personal/repo"
env -i PATH="$PATH" HOME="$ds4_home" GIT_CONFIG_NOSYSTEM=1 git init -q --template= "$ds4_repo"
env -i PATH="$PATH" HOME="$ds4_home" GIT_CONFIG_NOSYSTEM=1 \
  git -C "$ds4_repo" remote add origin "https://user:pw${ds_ff}${ds_esc}[2J@example.invalid/x.git"
cat > "$ds4_bin/npm" <<SH
#!/bin/sh
case "\$1" in
  --version) printf '%s\n' "1${ds_ff}.2${ds_esc}[2J" ;;
esac
exit 0
SH
cat > "$ds4_bin/herdr" <<SH
#!/bin/sh
[ "\$1" = integration ] && [ "\$2" = status ] || exit 0
printf '%s\n' "claude: no${ds_ff}t${ds_esc}[2J (x)" "codex: not installed (y)" "opencode: not installed (z)"
SH
chmod +x "$ds4_bin/npm" "$ds4_bin/herdr"
if ds_out="$(env -u LC_ALL HOME="$ds4_home" GIT_CONFIG_NOSYSTEM=1 PATH="$ds4_bin:$PATH" "$SCRIPT_DIR/doctor.sh" personal 2>&1)" \
  && grep -Fq "[warn] credential-like userinfo in remote URL: repo=$ds4_repo remote=origin (URL not shown)" <<< "$ds_out" \
  && ! LC_ALL=C grep -Fq -- "$ds_esc" <<< "$ds_out" && ! LC_ALL=C grep -Fq -- "$ds_ff" <<< "$ds_out"; then
  ok "test passed: another tool's output with an invalid byte is parsed in the C locale, its tools' stderr discarded (no raw byte in the report)"
else
  printf '%s\n' "$ds_out" | LC_ALL=C cat -v >&2
  fail "test failed: a text tool's stderr or an invalid byte from another tool's output reached the report"
  status=1
fi
rm -rf "${ds4_home:?}" "${ds4_bin:?}"

# NT) network tunnels (#333 F34): PATH 上の tunnel tool の報告は allowNetworkTunnels
#     だけで決まる (work = false は warn、personal = true は中立の item)。PATH に
#     無ければその旨の ok。doctor は tool を探すだけで実行しない: fake は呼び出しを
#     記録するので、記録 (marker) の不在で「実行しない」を pin する。PATH は fake dir
#     (fake の tailscale、yq と op / herdr / codex / opencode / brew / npm / gh の stub の
#     link。system dir には本物の npm が在りうるので、stub を先に置く。#458) と
#     system dir の写し (/usr/bin と /bin の全 entry への symlink から tunnel tool の
#     名前だけを除いた dir) に固定する。tunnel tool の有無は fake dir だけで決まり、
#     開発機や CI の runner に入っている tailscale / cloudflared / ngrok /
#     zerotier-cli (apt の package は /usr/bin に置く) はどの run にも届かない
#     (Codex review, PR #368)。
nt_home="$fixture_home/nt-home"
nt_fakebin="$fixture_home/nt-bin"
nt_sysbin="$fixture_home/nt-sysbin"
nt_calls="$fixture_home/nt-calls"
mkdir -p "$nt_home" "$nt_fakebin" "$nt_sysbin"
ln -sf "$(command -v yq)" "$nt_fakebin/yq"
for host_tool in op herdr codex opencode brew npm gh; do
  ln -sf "$host_stub_dir/bin/$host_tool" "$nt_fakebin/$host_tool"
done
# /bin を先に link し /usr/bin を -f で上書きする: 同名は /usr/bin が勝つ (PATH
# "/usr/bin:/bin" と同じ順。merged-usr の Linux では /bin と /usr/bin は同じ entry)。
ln -s /bin/* "$nt_sysbin/"
ln -sf /usr/bin/* "$nt_sysbin/"
rm -f "$nt_sysbin/tailscale" "$nt_sysbin/cloudflared" "$nt_sysbin/ngrok" "$nt_sysbin/zerotier-cli"
nt_path="$nt_fakebin:$nt_sysbin"
printf '#!/bin/sh\nprintf "%%s\\n" tailscale >> %q\nexit 1\n' "$nt_calls" > "$nt_fakebin/tailscale"
chmod +x "$nt_fakebin/tailscale"
# The runs use a copy of doctor that looks for the Tailscale app only under
# this HOME: the machine's own /Applications may have it.
nt_root="$fixture_home/.dotfiles-nt"
copy_repo_fixture "$nt_root"
sed 's|^tunnel_app_dirs=("/Applications" |tunnel_app_dirs=(|' "$nt_root/scripts/doctor.sh" > "$nt_fakebin/doctor.tmp"
if cmp -s "$nt_fakebin/doctor.tmp" "$nt_root/scripts/doctor.sh"; then
  fail "test failed: NT fixture: tunnel_app_dirs not found in doctor.sh"
  status=1
fi
cat "$nt_fakebin/doctor.tmp" > "$nt_root/scripts/doctor.sh"
rm -f "$nt_fakebin/doctor.tmp"
# NT-1) work (allowNetworkTunnels=false): warn が出て、item と「無い」の行は出ない。
if nt_out="$(HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" work 2>&1)"; then
  if grep -Fxq "[info] - allowNetworkTunnels=false (the declared value)" <<< "$nt_out" \
    && grep -Fxq "[warn] tunnel tool present but allowNetworkTunnels=false: tailscale (not removed automatically)" <<< "$nt_out" \
    && ! grep -Fq "tunnel tool present: tailscale" <<< "$nt_out" \
    && ! grep -Fq "no tunnel tools found" <<< "$nt_out" && [[ ! -e "$nt_calls" ]]; then
    ok "test passed: a tunnel tool on PATH warns under allowNetworkTunnels=false (work) and is never run"
  else
    printf '%s\n' "$nt_out" >&2
    fail "test failed: tunnel tool under allowNetworkTunnels=false (work) not reported as a warn, or the fake was run"
    status=1
  fi
else
  printf '%s\n' "$nt_out" >&2
  fail "test failed: doctor must stay exit 0 (tunnel tool present, work)"
  status=1
fi
# NT-2) personal (allowNetworkTunnels=true): 中立の item が出て、warn は出ない。
if nt_out="$(HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" personal 2>&1)"; then
  if grep -Fxq "[info] - allowNetworkTunnels=true (the declared value)" <<< "$nt_out" \
    && grep -Fxq "[info] - tunnel tool present: tailscale" <<< "$nt_out" \
    && ! grep -Fq "tunnel tool present but allowNetworkTunnels=false" <<< "$nt_out" \
    && ! grep -Fq "no tunnel tools found" <<< "$nt_out" && [[ ! -e "$nt_calls" ]]; then
    ok "test passed: a tunnel tool on PATH is a neutral item under allowNetworkTunnels=true (personal) and is never run"
  else
    printf '%s\n' "$nt_out" >&2
    fail "test failed: tunnel tool under allowNetworkTunnels=true (personal) not reported as an item, or the fake was run"
    status=1
  fi
else
  printf '%s\n' "$nt_out" >&2
  fail "test failed: doctor must stay exit 0 (tunnel tool present, personal)"
  status=1
fi
# NT-3) PATH に tunnel tool が無い: 「無い」の ok が出て、warn も item も出ない。
rm -f "$nt_fakebin/tailscale"
if nt_out="$(HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" work 2>&1)"; then
  if grep -Fxq "[ok] no tunnel tools found (tailscale, cloudflared, ngrok and zerotier-cli on PATH, and the Tailscale app)" <<< "$nt_out" \
    && ! grep -Fq "tunnel tool present" <<< "$nt_out"; then
    ok "test passed: no tunnel tool on PATH reports none found"
  else
    printf '%s\n' "$nt_out" >&2
    fail "test failed: absent tunnel tools not reported as none found"
    status=1
  fi
else
  printf '%s\n' "$nt_out" >&2
  fail "test failed: doctor must stay exit 0 (no tunnel tools)"
  status=1
fi
# NT-3b) the Tailscale app without a command on PATH (#767): it is a tunnel
#        tool all the same.
mkdir -p "$nt_home/Applications/Tailscale.app"
doctor_expect "the Tailscale app alone warns under allowNetworkTunnels=false (work)" \
  env HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" work -- \
  "[warn] tunnel tool present but allowNetworkTunnels=false: $nt_home/Applications/Tailscale.app (not removed automatically)" \
  ! "no tunnel tools found"
doctor_expect "the Tailscale app alone is an item under allowNetworkTunnels=true (personal)" \
  env HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" personal -- \
  "[info] - tunnel tool present: $nt_home/Applications/Tailscale.app" \
  ! "no tunnel tools found" "allowNetworkTunnels=false"
if [[ "$(id -u)" != "0" ]]; then # root enters it anyway
  chmod 000 "$nt_home/Applications"
  doctor_expect "an Applications directory that cannot be entered -> the app is not said to be missing" \
    env HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" work -- \
    "[warn] whether $nt_home/Applications/Tailscale.app exists cannot be told, so neither can whether that tunnel tool is here" \
    ! "no tunnel tools found" "tunnel tool present"
  chmod 755 "$nt_home/Applications"
fi
# A file under the app's name is no app.
rm -rf "$nt_home/Applications/Tailscale.app"
: > "$nt_home/Applications/Tailscale.app"
doctor_expect "a file named Tailscale.app is not taken for the app" \
  env HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" work -- \
  "[ok] no tunnel tools found (tailscale, cloudflared, ngrok and zerotier-cli on PATH, and the Tailscale app)" \
  ! "tunnel tool present" "cannot be told, so neither can whether that tunnel tool is here"
rm -rf "$nt_home/Applications"
# NT-4) dev-tunnel (#706): personal lists the module. With nothing placed, the
#       command is an action and the configuration is "not configured"; with
#       the command, a configuration and a control socket placed, two ok lines
#       and the socket's item; a symlinked configuration warns. work does not
#       list the module and prints no dev-tunnel line. doctor never runs ssh:
#       the fake ssh first on PATH records each call. The socket is made under
#       /tmp (a unix socket path is limited to about 100 bytes, more than the
#       fixture home under macOS's TMPDIR leaves) and linked into the state
#       directory; doctor's -S follows the link.
printf '#!/bin/sh\nprintf "%%s\\n" ssh >> %q\nexit 1\n' "$nt_calls" > "$nt_fakebin/ssh"
chmod +x "$nt_fakebin/ssh"
nt_dt_cmd="$nt_home/.local/bin/dev-tunnel"
nt_dt_cfg="$nt_home/.config/dotfiles/dev-tunnel.local"
nt_dt_state="$nt_home/.local/state/dotfiles/dev-tunnel"
if nt_out="$(HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" personal 2>&1)" \
  && grep -Fxq "[warn] dev-tunnel missing or not executable: $nt_dt_cmd (dev-tunnel module)" <<< "$nt_out" \
  && grep -Fxq "        \$ chezmoi apply -P $(shell_quote_safe "$nt_dt_cmd")" <<< "$nt_out" \
  && grep -Fxq "[info] - dev-tunnel: not configured: write \"host <ssh alias>\" and \"ports <port> ...\" to $nt_dt_cfg to use it (docs/dev-tunnel.md)" <<< "$nt_out" \
  && ! grep -Fq "dev-tunnel: its control socket" <<< "$nt_out" && [[ ! -e "$nt_calls" ]]; then
  ok "test passed: dev-tunnel absent (personal): the command is an action, the configuration not configured, ssh never run"
else
  printf '%s\n' "$nt_out" >&2
  fail "test failed: dev-tunnel absent (personal) must report the missing command as an action and the configuration as not configured, without running ssh"
  status=1
fi
mkdir -p "$nt_home/.local/bin" "$nt_home/.config/dotfiles" "$nt_dt_state"
printf '#!/bin/sh\n' > "$nt_dt_cmd"
chmod +x "$nt_dt_cmd"
printf 'host mini\nports 3000\n' > "$nt_dt_cfg"
nt_sock_dir=""
if command -v perl >/dev/null 2>&1; then
  nt_sock_dir="$(mktemp -d /tmp/dotfiles-doctor-dt.XXXXXX)"
  perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type => SOCK_STREAM(), Local => $ARGV[0], Listen => 1) or die "$!\n"' "$nt_sock_dir/ctl"
  ln -s "$nt_sock_dir/ctl" "$nt_dt_state/ctl"
fi
if nt_out="$(HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" personal 2>&1)" \
  && grep -Fxq "[ok] dev-tunnel: managed $nt_dt_cmd present and executable" <<< "$nt_out" \
  && grep -Fxq "[ok] dev-tunnel: configuration $nt_dt_cfg present (dev-tunnel checks its contents when it runs)" <<< "$nt_out" \
  && { [[ -z "$nt_sock_dir" ]] || grep -Fxq "[info] - dev-tunnel: its control socket is present (a connection may be up; dev-tunnel status checks it)" <<< "$nt_out"; } \
  && ! grep -Fq "dev-tunnel missing" <<< "$nt_out" && [[ ! -e "$nt_calls" ]]; then
  ok "test passed: dev-tunnel placed (personal): the command and the configuration are ok, the control socket is an item, ssh never run"
else
  printf '%s\n' "$nt_out" >&2
  fail "test failed: dev-tunnel placed (personal) must report the command and configuration as ok and the socket as an item, without running ssh"
  status=1
fi
[[ -n "$nt_sock_dir" ]] || printf '[info] perl not found: the control socket line of NT-4 is not checked\n'
rm -f "$nt_dt_cfg"
ln -s "$nt_dt_cmd" "$nt_dt_cfg"
if nt_out="$(HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" personal 2>&1)" \
  && grep -Fxq "[warn] dev-tunnel: configuration $nt_dt_cfg is not a regular file (or is a symlink); dev-tunnel refuses it" <<< "$nt_out"; then
  ok "test passed: a symlinked dev-tunnel configuration warns"
else
  printf '%s\n' "$nt_out" >&2
  fail "test failed: a symlinked dev-tunnel configuration must warn"
  status=1
fi
# (work still names dev-tunnel in the module and backup path lists: only the
# lines of this section are looked for.)
if nt_out="$(HOME="$nt_home" PATH="$nt_path" "$nt_root/scripts/doctor.sh" work 2>&1)" \
  && ! grep -Eq '^\[(ok|warn|info)\] (- )?dev-tunnel( missing|:)' <<< "$nt_out" && [[ ! -e "$nt_calls" ]]; then
  ok "test passed: work does not list dev-tunnel and prints no dev-tunnel line"
else
  printf '%s\n' "$nt_out" >&2
  fail "test failed: work must print no dev-tunnel line"
  status=1
fi
[[ -z "$nt_sock_dir" ]] || rm -rf "${nt_sock_dir:?}"
rm -rf "${nt_home:?}" "${nt_fakebin:?}" "${nt_sysbin:?}" "$nt_calls"

fi # end of part 6

# doctor never runs op (#662): no run of this suite, in any part and for any
# profile, may have reached the host stub op, which records each call.
if grep -q '^op ' "$host_stub_dir/calls" 2>/dev/null; then
  grep '^op ' "$host_stub_dir/calls" >&2
  fail "test failed: a doctor run of this suite ran op (doctor only looks for it on PATH, #662)"
  status=1
fi

if [[ "$status" -eq 0 ]]; then
  ok "doctor tests passed${TEST_DOCTOR_PART:+ (part $TEST_DOCTOR_PART of $doctor_parts)}"
fi
doctor_done=1
exit "$status"
