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

section "unit: what a chezmoi apply writes (#764)"
check_state "main with nothing uncommitted" main apply_source_state main 0a1b2c3 0
check_state "main with an uncommitted change" dirty apply_source_state main 0a1b2c3 1
check_state "another branch" other apply_source_state fix/x 0a1b2c3 0
check_state "another branch comes before its changes" other apply_source_state fix/x 0a1b2c3 2
check_state "a branch whose name starts with main is another" other apply_source_state main-2 0a1b2c3 0
check_state "no branch (detached HEAD)" detached apply_source_state "" 0a1b2c3 0
check_state "changes nobody counted are not 0" uncounted apply_source_state main 0a1b2c3 uncounted
check_state "another branch comes before changes nobody counted" other apply_source_state fix/x 0a1b2c3 uncounted
check_state "no commit is unreadable, never main" unreadable apply_source_state main "" 0
check_state "an unreadable number of changes is not 0" unreadable apply_source_state main 0a1b2c3 ""

exit "$status"
