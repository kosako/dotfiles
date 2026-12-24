#!/usr/bin/env bash
set -euo pipefail

# The pure judgments in lib-policy.sh that doctor's sections use, on fixed
# inputs: no doctor run and no real tool, so it ends in seconds (#565, #761).
# Whether the collected values reach them is for the wiring cases in
# test-doctor.sh.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

status=0

# check_state NAME WANT FUNCTION [ARG...]
check_state() {
  local name="$1" want="$2" actual
  shift 2
  actual="$("$@")"
  if [[ "$actual" == "$want" ]]; then
    ok "test passed: $name"
  else
    fail "test failed: $name (got: $actual, want: $want)"
    status=1
  fi
}

section "unit: agent-tools check result (#761)"
injection=prompt_injection_static
check_state "a passing check passes" pass agent_tools_check_state manifest_validation pass true 0 0 0
check_state "pass does not depend on the register" pass agent_tools_check_state "$injection" pass null null null ""
check_state "human_review with nothing waiting is reviewed" reviewed agent_tools_check_state "$injection" human_review true 0 0 0
check_state "an entry waiting for review needs attention" attention agent_tools_check_state "$injection" human_review true 1 0 0
check_state "no catalog needs attention (its counts are zero then)" attention agent_tools_check_state "$injection" human_review false 0 0 0
check_state "a missing catalog field needs attention" attention agent_tools_check_state "$injection" human_review null 0 0 0
check_state "a missing review count is not 0" attention agent_tools_check_state "$injection" human_review true null 0 0
check_state "an unreadable review count is not 0" attention agent_tools_check_state "$injection" human_review true "" 0 0
check_state "a stale generated artifact needs attention" attention agent_tools_check_state "$injection" human_review true 0 1 0
check_state "a missing generated count is not 0" attention agent_tools_check_state "$injection" human_review true 0 null 0
check_state "a stale target needs attention" attention agent_tools_check_state "$injection" human_review true 0 0 1
check_state "an unreadable target count is not 0" attention agent_tools_check_state "$injection" human_review true 0 0 ""
check_state "a failing injection check needs attention" attention agent_tools_check_state "$injection" fail true 0 0 0
check_state "a check that did not run needs attention" attention agent_tools_check_state "$injection" not_run true 0 0 0
check_state "human_review of another check needs attention" attention agent_tools_check_state manifest_validation human_review true 0 0 0

section "unit: the step that applies one target (#764)"
step_dir="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-doctor-states.XXXXXX")"
trap 'rm -rf "$step_dir"' EXIT
mkdir -p "$step_dir/there"
check_state "the parent is there: no -P, which would change its mode" "\$ chezmoi apply $(shell_quote_safe "$step_dir/there/f")" chezmoi_apply_step "$step_dir/there/f"
check_state "the parent is missing" "\$ chezmoi apply -P $(shell_quote_safe "$step_dir/none/f")" chezmoi_apply_step "$step_dir/none/f"
check_state "the parent of one of two is missing: -P for that one only, and a space is quoted" \
  "\$ chezmoi apply $(shell_quote_safe "$step_dir/there/a b") && chezmoi apply -P $(shell_quote_safe "$step_dir/none/f")" \
  chezmoi_apply_step "$step_dir/none/f" "$step_dir/there/a b"
# A targeted step written out by hand would miss the parents, so after
# `$ chezmoi apply` only the end of the string or a comment may follow. The
# one exception names a file that its own first step has just written.
if by_hand="$(grep -n '\$ chezmoi apply' "$SCRIPT_DIR/doctor.sh" "$SCRIPT_DIR/lib-policy.sh" "$SCRIPT_DIR/preflight.sh" \
    | grep -vE "\\$ chezmoi apply(\"|'|   #| ~/\.codex/hooks\.json )")"; then
  printf '%s\n' "$by_hand" >&2
  fail "test failed: every step that applies one target comes from chezmoi_apply_step"
  status=1
else
  ok "test passed: every step that applies one target comes from chezmoi_apply_step"
fi

section "unit: agent-tools targets that are not deployed (#761)"
check_state "nothing missing" none agent_tools_missing_state 0 0 0
check_state "nothing missing does not depend on the register" none agent_tools_missing_state 0 null 2
check_state "missing with no held-back entry is pending" pending agent_tools_missing_state 3 0 0
check_state "an entry waiting for review makes it mixed" mixed agent_tools_missing_state 3 1 0
check_state "an unsupported entry makes it mixed" mixed agent_tools_missing_state 3 0 1
check_state "a missing review count is neither 0 nor more" uncounted agent_tools_missing_state 3 null 0
check_state "a missing unsupported count is neither 0 nor more" uncounted agent_tools_missing_state 3 0 null
check_state "an unreadable count comes before a held-back entry" uncounted agent_tools_missing_state 3 1 ""
check_state "an empty count is unreadable" unreadable agent_tools_missing_state "" 0 0
check_state "a null count is unreadable" unreadable agent_tools_missing_state null 0 0

exit "$status"
