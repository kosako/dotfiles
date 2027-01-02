#!/usr/bin/env bash
set -euo pipefail

# Content test for the managed ~/.codex/hooks.json hook registrations (#181,
# the Codex parity of the Claude side in #137 / test-claude-settings.sh section
# 8; #199 adds the quality-loop pair). test-render.sh fixes the managed *set*
# per profile (that personal manages .codex/hooks.json and work does not); this
# fixes the *content* the three hook capabilities drive on the Codex side:
#   - enableGitHubIsolatedReader=true (personal): EXACTLY one PreToolUse/Bash
#     command hook pointing at the agent-tools-deployed
#     ~/.codex/agent-tools/scripts/personal-safe-gh-hook (absolute path), timeout 10.
#   - enableQualityLoopHooks=true (personal): EXACTLY one PostToolUse/Edit|Write
#     command hook -> personal-fast-edit-check and one matcher-less Stop command
#     hook -> personal-changed-scope-qa (absolute paths, no timeout; Codex
#     ignores a Stop matcher, so none is emitted).
#   - enableHerdrIntegration=true (personal, #225): EXACTLY one matcher-less
#     SessionStart command hook in the shape herdr's installer emits
#     (bash '<home>/.codex/herdr-agent-state.sh' session, timeout 10).
#   - each capability false drops exactly its own events; ALL false: no
#     ~/.codex/hooks.json at all, AND an already-applied file is REMOVED on the
#     next apply (template self-gate renders empty -> chezmoi prunes the managed
#     target). This is why the module uses a template self-gate instead of a
#     `requires:` gate: chezmoiignore would drop the source but leave a live
#     hook lingering (Codex review #184).
# The registration is declarative and must render without the body deployed
# (bootstrap-safe); runtime is fail-open (missing body / non-2 exit / bad JSON /
# timeout continue the tool call — only exit 2 blocks), and Codex adds an inert
# stage (skipped, with a startup warning in current Codex, until a one-time
# `/hooks` trust). Steering, NOT an
# enforcement boundary — see docs/ai-environment-boundary.md.
# Also covered: the approval-rules baseline (#139) and the agent-tools Codex
# review / worker profile files (#264: header, effort-only content in the
# worker preflight's top-level shape, value from the enum capability, off
# removes an applied file independently).
# Renders into throwaway destinations; never touches the real home directory.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

if ! command -v jq >/dev/null 2>&1; then
  fail "jq not found; the JSON validity checks (strict_json_object) need it"
  exit 1
fi

if ! command -v chezmoi >/dev/null 2>&1; then
  fail "chezmoi not found; render tests require it"
  exit 1
fi

status=0
tmp_roots=()

cleanup() {
  local dir
  for dir in "${tmp_roots[@]:-}"; do
    [[ -n "$dir" ]] && rm -rf "$dir"
  done
}
on_suite_exit cleanup

# Renders use render_personal_into (test-lib.sh): the caller mktemps the
# root and registers it in tmp_roots, then inspects ROOT/home
# (caller-creates-root contract; see the #150 leak note in test-lib.sh).

section "codex settings hook registration (#181 / #199 / #225 / #497 / #508)"

# 1) Committed personal: enableGitHubIsolatedReader, enableQualityLoopHooks and
#    enableHerdrIntegration are ON, so ~/.codex/hooks.json exists and registers
#    EXACTLY four events:
#    PreToolUse / matcher Bash / one command hook pointing at the agent-tools-
#    deployed safe-gh body (absolute path per the agent-tools#146 stable-path
#    contract), timeout 10; PostToolUse / matcher Edit|Write / one command hook
#    -> personal-fast-edit-check; matcher-less Stop / one command hook ->
#    personal-changed-scope-qa (no timeout on the quality pair); matcher-less
#    SessionStart / one command hook in the exact shape herdr's installer emits
#    (`bash '<home>/.codex/herdr-agent-state.sh' session`, timeout 10 — #225;
#    herdr matches an existing hook by the command string, so a deviation would
#    make `herdr integration install codex` add a duplicate). Pinned as an
#    exact set (event set, matcher, hook count, type, command, timeout), not
#    just "a hook exists": this is security / gate wiring, so a swapped matcher /
#    extra event / wrong path must fail the test.
home_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings.XXXXXX")"
tmp_roots+=("$home_root")
if ! render_personal_into "$DOTFILES_ROOT" "$home_root"; then
  fail "test failed: personal apply (default) did not render"
  exit 1
fi
home="$home_root/home"
hooks_file="$home/.codex/hooks.json"
expected_hook_cmd="$(shell_word "$HOME/.codex/agent-tools/scripts/personal-safe-gh-hook")"
expected_edit_cmd="$(shell_word "$HOME/.codex/agent-tools/scripts/personal-fast-edit-check")"
expected_stop_cmd="$(shell_word "$HOME/.codex/agent-tools/scripts/personal-changed-scope-qa")"
expected_session_cmd="bash $(shell_single_quote "$HOME/.codex/herdr-agent-state.sh") session"
if [[ ! -f "$hooks_file" ]]; then
  fail "test failed: committed personal did not render ~/.codex/hooks.json (enableGitHubIsolatedReader is ON)"
  status=1
elif ! strict_json_object "$hooks_file"; then
  fail "test failed: ~/.codex/hooks.json is not valid JSON"
  status=1
else
  # 0.142.5 parse-safety: the top-level object must be EXACTLY {hooks} — Codex
  # 0.142.5 rejects unknown top-level keys (a top-level "description" is a parse
  # error and the hook fails to load), so pin the key set, not just "hooks
  # exists" (#185).
  top_keys="$(yq -p json -o json '[keys[]] | sort' "$hooks_file" 2>/dev/null | tr -d ' \n')"
  if [[ "$top_keys" == '["hooks"]' ]]; then
    ok "test passed: top-level keys are exactly {hooks} (no description/unknown key — Codex 0.142.5 parse-safe)"
  else
    fail "test failed: unexpected top-level key(s) in ~/.codex/hooks.json: $top_keys (Codex 0.142.5 rejects unknown top-level keys — #185)"
    status=1
  fi
  events="$(yq -p json -o json '.hooks | keys | sort' "$hooks_file" | tr -d ' \n')"
  pre_len="$(yq -p json '.hooks.PreToolUse | length' "$hooks_file")"
  matcher="$(yq -p json '.hooks.PreToolUse[0].matcher' "$hooks_file")"
  inner_len="$(yq -p json '.hooks.PreToolUse[0].hooks | length' "$hooks_file")"
  inner_type="$(yq -p json '.hooks.PreToolUse[0].hooks[0].type' "$hooks_file")"
  inner_cmd="$(yq -p json '.hooks.PreToolUse[0].hooks[0].command' "$hooks_file")"
  inner_timeout="$(yq -p json '.hooks.PreToolUse[0].hooks[0].timeout' "$hooks_file")"
  if [[ "$events" == '["PostToolUse","PreToolUse","SessionStart","Stop"]' && "$pre_len" == "1" && "$matcher" == "Bash" \
    && "$inner_len" == "1" && "$inner_type" == "command" \
    && "$inner_cmd" == "$expected_hook_cmd" && "$inner_timeout" == "10" ]]; then
    ok "test passed: committed personal registers exactly {PreToolUse, PostToolUse, Stop, SessionStart}, with one PreToolUse/Bash command hook -> personal-safe-gh-hook (absolute path, timeout 10)"
  else
    fail "test failed: codex hook registration wrong (events=$events pre_len=$pre_len matcher=$matcher inner_len=$inner_len type=$inner_type cmd=$inner_cmd timeout=$inner_timeout)"
    status=1
  fi
  post_len="$(yq -p json '.hooks.PostToolUse | length' "$hooks_file")"
  post_matcher="$(yq -p json '.hooks.PostToolUse[0].matcher' "$hooks_file")"
  post_inner_len="$(yq -p json '.hooks.PostToolUse[0].hooks | length' "$hooks_file")"
  post_type="$(yq -p json '.hooks.PostToolUse[0].hooks[0].type' "$hooks_file")"
  post_cmd="$(yq -p json '.hooks.PostToolUse[0].hooks[0].command' "$hooks_file")"
  post_timeout="$(yq -p json '.hooks.PostToolUse[0].hooks[0].timeout // "absent"' "$hooks_file")"
  stop_len="$(yq -p json '.hooks.Stop | length' "$hooks_file")"
  stop_matcher="$(yq -p json '.hooks.Stop[0].matcher // "absent"' "$hooks_file")"
  stop_inner_len="$(yq -p json '.hooks.Stop[0].hooks | length' "$hooks_file")"
  stop_type="$(yq -p json '.hooks.Stop[0].hooks[0].type' "$hooks_file")"
  stop_cmd="$(yq -p json '.hooks.Stop[0].hooks[0].command' "$hooks_file")"
  stop_timeout="$(yq -p json '.hooks.Stop[0].hooks[0].timeout // "absent"' "$hooks_file")"
  if [[ "$post_len" == "1" && "$post_matcher" == "Edit|Write" && "$post_inner_len" == "1" \
    && "$post_type" == "command" && "$post_cmd" == "$expected_edit_cmd" && "$post_timeout" == "absent" \
    && "$stop_len" == "1" && "$stop_matcher" == "absent" && "$stop_inner_len" == "1" \
    && "$stop_type" == "command" && "$stop_cmd" == "$expected_stop_cmd" && "$stop_timeout" == "absent" ]]; then
    ok "test passed: committed personal registers one PostToolUse/Edit|Write hook -> personal-fast-edit-check and one matcher-less Stop hook -> personal-changed-scope-qa (absolute paths, no timeout)"
  else
    fail "test failed: codex quality-loop hook registration wrong (post_len=$post_len matcher=$post_matcher inner=$post_inner_len type=$post_type cmd=$post_cmd timeout=$post_timeout | stop_len=$stop_len matcher=$stop_matcher inner=$stop_inner_len type=$stop_type cmd=$stop_cmd timeout=$stop_timeout)"
    status=1
  fi
  session_len="$(yq -p json '.hooks.SessionStart | length' "$hooks_file")"
  session_matcher="$(yq -p json '.hooks.SessionStart[0].matcher // "absent"' "$hooks_file")"
  session_inner_len="$(yq -p json '.hooks.SessionStart[0].hooks | length' "$hooks_file")"
  session_type="$(yq -p json '.hooks.SessionStart[0].hooks[0].type' "$hooks_file")"
  session_cmd="$(yq -p json '.hooks.SessionStart[0].hooks[0].command' "$hooks_file")"
  session_timeout="$(yq -p json '.hooks.SessionStart[0].hooks[0].timeout // "absent"' "$hooks_file")"
  if [[ "$session_len" == "1" && "$session_matcher" == "absent" && "$session_inner_len" == "1" \
    && "$session_type" == "command" && "$session_cmd" == "$expected_session_cmd" && "$session_timeout" == "10" ]]; then
    ok "test passed: committed personal registers one matcher-less SessionStart hook in herdr's installer shape (bash '<home>/.codex/herdr-agent-state.sh' session, timeout 10)"
  else
    fail "test failed: codex herdr SessionStart registration wrong (len=$session_len matcher=$session_matcher inner=$session_inner_len type=$session_type cmd=$session_cmd timeout=$session_timeout)"
    status=1
  fi
fi

# 2) Bootstrap order is safe: the throwaway render home has NO agent-tools scripts,
#    yet the apply succeeded and rendered the registration. The registration is
#    declarative — it must not depend on the body being deployed. At runtime a
#    missing body is fail-open, and doctor reports the absent body (plus the Codex
#    /hooks trust requirement).
if [[ -n "${home:-}" && ! -e "$home/.codex/agent-tools/scripts/personal-safe-gh-hook" \
  && ! -e "$home/.codex/agent-tools/scripts/personal-fast-edit-check" \
  && ! -e "$home/.codex/agent-tools/scripts/personal-changed-scope-qa" \
  && ! -e "$home/.codex/herdr-agent-state.sh" ]]; then
  ok "test passed: registration renders without any hook body present (agent-tools sync / herdr integration install can come later; runtime is fail-open)"
else
  fail "test failed: throwaway render home unexpectedly contains a codex hook body (fixture assumption broken)"
  status=1
fi

# 2b) Each capability drops exactly its own events (parity with the Claude
#     side, test-claude-settings.sh 8c): reader off -> exactly {PostToolUse,
#     Stop, SessionStart} and the on-render minus PreToolUse; quality off ->
#     exactly {PreToolUse, SessionStart} and the on-render minus PostToolUse/
#     Stop; herdr off -> exactly {PreToolUse, PostToolUse, Stop} and the
#     on-render minus SessionStart (normalized JSON compare, so a gate that
#     dropped another capability's events or leaked anything else would fail).
# render_codex_hook_flip LABEL CAP...
# Flip every CAP to false in a throwaway source copy, render personal, and set
# hook_flip_file to the rendered hooks.json. Called as a plain statement and
# returning through a variable ON PURPOSE: inside $(...) the function would
# run in a subshell and its tmp_roots+= registrations would never reach the
# parent's EXIT trap, leaking every source/render root (the #150 lesson in
# test-lib.sh; Codex review on PR #200).
render_codex_hook_flip() {
  local label="$1" src root cap
  shift
  src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-$label.XXXXXX")"
  tmp_roots+=("$src")
  make_flipped_source "$src"
  for cap in "$@"; do
    flip_personal_capability "$src/src" "$cap" false
  done
  root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings.XXXXXX")"
  tmp_roots+=("$root")
  if ! render_personal_into "$src/src" "$root"; then
    fail "test failed: personal apply ($label) did not render"
    exit 1
  fi
  hook_flip_file="$root/home/.codex/hooks.json"
}
render_codex_hook_flip reader-off enableGitHubIsolatedReader
reader_off_hooks="$hook_flip_file"
render_codex_hook_flip quality-off enableQualityLoopHooks
quality_off_hooks="$hook_flip_file"
render_codex_hook_flip herdr-off enableHerdrIntegration
herdr_off_hooks="$hook_flip_file"
if [[ -f "$reader_off_hooks" ]] && strict_json_object "$reader_off_hooks" \
  && [[ "$(yq -p json -o json '.hooks | keys | sort' "$reader_off_hooks" | tr -d ' \n')" == '["PostToolUse","SessionStart","Stop"]' ]] \
  && [[ "$(yq -p json -o json 'del(.hooks.PreToolUse)' "$hooks_file")" == "$(yq -p json -o json '.' "$reader_off_hooks")" ]]; then
  ok "test passed: enableGitHubIsolatedReader=false keeps ~/.codex/hooks.json with exactly {PostToolUse, Stop, SessionStart} (on-render minus PreToolUse)"
else
  fail "test failed: enableGitHubIsolatedReader=false render is not the on-render minus PreToolUse (file missing or not one JSON object, quality pair dropped, or another change leaked)"
  status=1
fi
if [[ -f "$quality_off_hooks" ]] && strict_json_object "$quality_off_hooks" \
  && [[ "$(yq -p json -o json '.hooks | keys | sort' "$quality_off_hooks" | tr -d ' \n')" == '["PreToolUse","SessionStart"]' ]] \
  && [[ "$(yq -p json -o json 'del(.hooks.PostToolUse) | del(.hooks.Stop)' "$hooks_file")" == "$(yq -p json -o json '.' "$quality_off_hooks")" ]]; then
  ok "test passed: enableQualityLoopHooks=false keeps ~/.codex/hooks.json with exactly {PreToolUse, SessionStart} (on-render minus PostToolUse/Stop)"
else
  fail "test failed: enableQualityLoopHooks=false render is not the on-render minus PostToolUse/Stop (file missing or not one JSON object, safe-gh hook dropped, or another change leaked)"
  status=1
fi
if [[ -f "$herdr_off_hooks" ]] && strict_json_object "$herdr_off_hooks" \
  && [[ "$(yq -p json -o json '.hooks | keys | sort' "$herdr_off_hooks" | tr -d ' \n')" == '["PostToolUse","PreToolUse","Stop"]' ]] \
  && [[ "$(yq -p json -o json 'del(.hooks.SessionStart)' "$hooks_file")" == "$(yq -p json -o json '.' "$herdr_off_hooks")" ]]; then
  ok "test passed: enableHerdrIntegration=false keeps ~/.codex/hooks.json with exactly {PreToolUse, PostToolUse, Stop} (on-render minus SessionStart)"
else
  fail "test failed: enableHerdrIntegration=false render is not the on-render minus SessionStart (file missing or not one JSON object, another hook dropped, or another change leaked)"
  status=1
fi

# 2c) Single-capability renders (the other two flipped false), parity with
#     test-claude-settings.sh 8d: valid JSON with exactly its own events and
#     equal to the on-render minus the other capabilities' events. herdr-only
#     is the path where SessionStart is the FIRST event emitted (empty
#     separator) (Codex review, PR #226).
render_codex_hook_flip reader-only enableQualityLoopHooks enableHerdrIntegration
reader_only_hooks="$hook_flip_file"
render_codex_hook_flip quality-only enableGitHubIsolatedReader enableHerdrIntegration
quality_only_hooks="$hook_flip_file"
render_codex_hook_flip herdr-only enableGitHubIsolatedReader enableQualityLoopHooks
herdr_only_hooks="$hook_flip_file"
# check_codex_hook_single_on LABEL FILE EXPECTED_EVENTS DEL_FILTER
check_codex_hook_single_on() {
  local label="$1" file="$2" expected_events="$3" del_filter="$4" events norm on_minus
  if [[ ! -f "$file" ]]; then
    fail "test failed: $label did not render ~/.codex/hooks.json"
    status=1
    return
  fi
  if ! strict_json_object "$file"; then
    fail "test failed: $label ~/.codex/hooks.json is not exactly one JSON object"
    status=1
    return
  fi
  events="$(yq -p json -o json '.hooks | keys | sort' "$file" 2>/dev/null | tr -d ' \n')"
  norm="$(yq -p json -o json '.' "$file" 2>/dev/null)"
  on_minus="$(yq -p json -o json "$del_filter" "$hooks_file")"
  if [[ "$events" == "$expected_events" && -n "$norm" && "$on_minus" == "$norm" ]]; then
    ok "test passed: $label keeps ~/.codex/hooks.json with exactly $expected_events (on-render minus the other capabilities' events)"
  else
    fail "test failed: $label render is not the on-render minus the other capabilities' events (events=$events; gate leaked, dropped its own event, or invalid JSON)"
    status=1
  fi
}
check_codex_hook_single_on "only enableGitHubIsolatedReader" "$reader_only_hooks" '["PreToolUse"]' 'del(.hooks.PostToolUse) | del(.hooks.Stop) | del(.hooks.SessionStart)'
check_codex_hook_single_on "only enableQualityLoopHooks" "$quality_only_hooks" '["PostToolUse","Stop"]' 'del(.hooks.PreToolUse) | del(.hooks.SessionStart)'
check_codex_hook_single_on "only enableHerdrIntegration" "$herdr_only_hooks" '["SessionStart"]' 'del(.hooks.PreToolUse) | del(.hooks.PostToolUse) | del(.hooks.Stop)'

# 2d) enableJaReplyGuardHook (#497, agent-tools#588) is Claude-only: the
#     agent-tools body targets claude-code, so the Codex render must not carry
#     it and must not change with it. Committed personal (the guard ON) names
#     no personal-ja-reply-guard, flipping the guard off leaves hooks.json
#     byte-identical, and the guard alone (the three Codex hook capabilities
#     off) renders no ~/.codex/hooks.json at all.
render_codex_hook_flip ja-off enableJaReplyGuardHook
ja_off_hooks="$hook_flip_file"
render_codex_hook_flip ja-alone enableGitHubIsolatedReader enableQualityLoopHooks enableHerdrIntegration
ja_alone_hooks="$hook_flip_file"
if [[ -f "$hooks_file" && -f "$ja_off_hooks" ]] \
  && ! grep -Fq "personal-ja-reply-guard" "$hooks_file" \
  && cmp -s "$hooks_file" "$ja_off_hooks" \
  && [[ ! -e "$ja_alone_hooks" && ! -L "$ja_alone_hooks" ]]; then
  ok "test passed: enableJaReplyGuardHook never reaches ~/.codex/hooks.json (absent from the committed render, byte-identical when flipped off, no file when it is the only one on)"
else
  fail "test failed: enableJaReplyGuardHook leaked into the Codex render (named in hooks.json, the render changed with it, or the guard alone rendered a file)"
  status=1
fi

# 2d') enableInstructionUpdateNoticeHook (#547, agent-tools#688) is
#     Claude-only: Codex reads the global AGENTS.md per request, so the Codex
#     render must not carry it and must not change with it. Committed personal
#     (the notice ON) names no personal-instruction-update-notice, flipping it
#     off leaves hooks.json byte-identical, and the notice as the only hook
#     capability on (every other one off) renders no ~/.codex/hooks.json.
render_codex_hook_flip notice-off enableInstructionUpdateNoticeHook
notice_off_hooks="$hook_flip_file"
render_codex_hook_flip notice-alone enableGitHubIsolatedReader enableQualityLoopHooks enableHerdrIntegration \
  enableToolCallRecordHook enableJaReplyGuardHook enableBridgeOneHook
notice_alone_hooks="$hook_flip_file"
if [[ -f "$hooks_file" && -f "$notice_off_hooks" ]] \
  && ! grep -Fq "personal-instruction-update-notice" "$hooks_file" \
  && cmp -s "$hooks_file" "$notice_off_hooks" \
  && [[ ! -e "$notice_alone_hooks" && ! -L "$notice_alone_hooks" ]]; then
  ok "test passed: enableInstructionUpdateNoticeHook never reaches ~/.codex/hooks.json (absent from the committed render, byte-identical when flipped off, no file when it is the only one on)"
else
  fail "test failed: enableInstructionUpdateNoticeHook leaked into the Codex render (named in hooks.json, the render changed with it, or the notice alone rendered a file)"
  status=1
fi

# 2e) enableBridgeOneHook (#508) is Claude-only: Bridge One connects to
#     Claude Code's hooks, not to Codex's, so the Codex render must not
#     carry it and must not change with it. It is set explicitly both ways
#     (the committed value may be either; #510 turned it on for personal):
#     hooks.json with it on and with it off is byte-identical to the
#     committed render and names no Bridge One launcher, and the Bridge hook
#     alone (the three Codex hook capabilities off) renders no
#     ~/.codex/hooks.json at all.
# render_codex_bridge LABEL VALUE CAP... — the personal render with
# enableBridgeOneHook set to VALUE and each CAP flipped false; sets
# bridge_flip_file to its ~/.codex/hooks.json (a plain statement, not $(...),
# so the tmp_roots registrations reach the EXIT trap).
render_codex_bridge() {
  local label="$1" value="$2" src root cap
  shift 2
  src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-$label.XXXXXX")"
  tmp_roots+=("$src")
  make_flipped_source "$src"
  flip_personal_capability "$src/src" enableBridgeOneHook "$value"
  for cap in "$@"; do
    flip_personal_capability "$src/src" "$cap" false
  done
  root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings.XXXXXX")"
  tmp_roots+=("$root")
  if ! render_personal_into "$src/src" "$root"; then
    fail "test failed: personal apply ($label) did not render"
    exit 1
  fi
  bridge_flip_file="$root/home/.codex/hooks.json"
}
render_codex_bridge bridge-on true
bridge_on_hooks="$bridge_flip_file"
render_codex_bridge bridge-off false
bridge_off_hooks="$bridge_flip_file"
render_codex_bridge bridge-alone true enableGitHubIsolatedReader enableQualityLoopHooks enableHerdrIntegration
bridge_alone_hooks="$bridge_flip_file"
if [[ -f "$hooks_file" && -f "$bridge_on_hooks" && -f "$bridge_off_hooks" ]] \
  && ! grep -Fq "bridge-one" "$hooks_file" \
  && ! grep -Fq "bridge-one" "$bridge_on_hooks" \
  && cmp -s "$hooks_file" "$bridge_on_hooks" \
  && cmp -s "$hooks_file" "$bridge_off_hooks" \
  && [[ ! -e "$bridge_alone_hooks" && ! -L "$bridge_alone_hooks" ]]; then
  ok "test passed: enableBridgeOneHook never reaches ~/.codex/hooks.json (byte-identical on and off, no file when it is the only one on)"
else
  fail "test failed: enableBridgeOneHook leaked into the Codex render (named in hooks.json, the render changed with it, or the Bridge hook alone rendered a file)"
  status=1
fi

# 2f) Byte-exact render (#508): 2e compares within this branch, so a template
#     change that reformats hooks.json in every render would pass it. For the
#     fixed plain home RENDER_TEST_HOME (test-lib.sh, shared with
#     test-render.sh and test-claude-settings.sh) the committed personal
#     ~/.codex/hooks.json must equal scripts/testdata/codex-hooks.personal.json
#     BYTE for byte, and so must the renders with enableBridgeOneHook on and
#     off (Claude-only). The file was rendered from main's template before
#     #508. To update it after an INTENDED template change, render personal as
#     this case does (HOME set to RENDER_TEST_HOME, a throwaway destination)
#     and copy its .codex/hooks.json over the file.
golden_home="$RENDER_TEST_HOME"
golden_hooks="$DOTFILES_ROOT/scripts/testdata/codex-hooks.personal.json"
golden_hint="if the template change is intended, render personal with HOME=$golden_home into a throwaway destination and copy its .codex/hooks.json over scripts/testdata/codex-hooks.personal.json (see 2f)"
for golden_case in committed bridge-on bridge-off; do
  golden_case_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings.XXXXXX")"
  tmp_roots+=("$golden_case_root")
  if [[ "$golden_case" == committed ]]; then
    golden_src="$DOTFILES_ROOT"
  else
    golden_case_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-golden-$golden_case.XXXXXX")"
    tmp_roots+=("$golden_case_src")
    make_flipped_source "$golden_case_src"
    if [[ "$golden_case" == bridge-on ]]; then golden_value=true; else golden_value=false; fi
    flip_personal_capability "$golden_case_src/src" enableBridgeOneHook "$golden_value"
    golden_src="$golden_case_src/src"
  fi
  if HOME="$golden_home" render_personal_into "$golden_src" "$golden_case_root" \
    && cmp -s "$golden_hooks" "$golden_case_root/home/.codex/hooks.json"; then
    ok "test passed: the $golden_case personal ~/.codex/hooks.json equals scripts/testdata/codex-hooks.personal.json byte for byte"
  else
    fail "test failed: the $golden_case personal ~/.codex/hooks.json differs byte-wise from scripts/testdata/codex-hooks.personal.json ($golden_hint)"
    diff "$golden_hooks" "$golden_case_root/home/.codex/hooks.json" >&2 || true
    status=1
  fi
done

# 3) ALL hook capabilities false REMOVES an ALREADY-APPLIED ~/.codex/hooks.json
#    on the next apply — not just "does not newly create it". This is the exact
#    lingering scenario a `requires:` module gate would miss (chezmoiignore drops
#    the source but never prunes an existing target), so we drive both applies into
#    the SAME home: caps ON render the file, then caps OFF must delete it (the
#    template self-gate renders empty and chezmoi prunes the managed target).
off_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-off-src.XXXXXX")"
tmp_roots+=("$off_src")
make_flipped_source "$off_src"
flip_personal_capability "$off_src/src" enableGitHubIsolatedReader false
flip_personal_capability "$off_src/src" enableQualityLoopHooks false
flip_personal_capability "$off_src/src" enableHerdrIntegration false

removal_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-removal.XXXXXX")"
tmp_roots+=("$removal_root")
mkdir -p "$removal_root/home"
printf '[data]\nprofile = "personal"\n' > "$removal_root/chezmoi.toml"
apply_into_removal_home() {
  chezmoi --config "$removal_root/chezmoi.toml" \
    --source "$1" --destination "$removal_root/home" apply >/dev/null 2>&1
}
if ! apply_into_removal_home "$DOTFILES_ROOT"; then
  fail "test failed: cap-on apply into removal home did not render"
  status=1
elif [[ ! -f "$removal_root/home/.codex/hooks.json" ]]; then
  fail "test failed: cap-on apply did not create ~/.codex/hooks.json (removal test precondition)"
  status=1
elif ! apply_into_removal_home "$off_src/src"; then
  fail "test failed: cap-off apply into removal home did not run"
  status=1
elif [[ ! -e "$removal_root/home/.codex/hooks.json" ]]; then
  ok "test passed: all hook capabilities false removes an already-applied ~/.codex/hooks.json (template self-gate prunes the target — no lingering hook)"
else
  fail "test failed: all hook capabilities false left a lingering ~/.codex/hooks.json (a requires: gate regression?)"
  status=1
fi

section "codex approval-rules baseline (#139)"

# 4) Committed personal: enableAiPolicy is ON, so ~/.codex/rules/default.rules
#    renders the vetted READ-ONLY baseline, followed by #304's prompt rules
#    for work-discarding git, forbidden rules for hook skips right after
#    commit / push, and a prompt for --no-verify right after merge / rebase
#    / am / pull, then #334's secret floor (forbidden for env dumps, gh
#    token display and keychain password read / dump / export, also behind
#    `security -q` / `-v`; prompt for the whole security program, the whole
#    `gh auth` and the 1Password CLI), then #639's AWS rules (forbidden for
#    the credential display right after `aws`, prompt for the whole AWS
#    CLI). They only tighten:
#    no new allow. #502 adds read-only allows after the gh reads: the
#    deployed personal-safe-gh (absolute path) and herdr status / agent
#    list / pane current / list / process-info / read. Pinned as the EXACT ordered file
#    content (same spirit as the settings.json deny exact-set test): this is a
#    security baseline, so an outward/escalation/credential-display allow
#    sneaking in — or a read rule silently swapped — must fail the test, not
#    just "some rules exist".
rules_file="${home:-}/.codex/rules/default.rules"
expected_rules_head=$'prefix_rule(pattern=["git", "commit"], decision="allow")\nprefix_rule(pattern=["git", "add"], decision="allow")\nprefix_rule(pattern=["git", "checkout"], decision="allow")\nprefix_rule(pattern=["gh", "pr", "view"], decision="allow")\nprefix_rule(pattern=["gh", "pr", "list"], decision="allow")\nprefix_rule(pattern=["gh", "pr", "diff"], decision="allow")\nprefix_rule(pattern=["gh", "pr", "checks"], decision="allow")\nprefix_rule(pattern=["gh", "issue", "view"], decision="allow")\nprefix_rule(pattern=["gh", "issue", "list"], decision="allow")'
expected_rules_tail=$'prefix_rule(pattern=["herdr", "status"], decision="allow")\nprefix_rule(pattern=["herdr", "agent", "list"], decision="allow")\nprefix_rule(pattern=["herdr", "pane", ["current", "list", "process-info", "read"]], decision="allow")\nprefix_rule(pattern=["git", "reset", "--hard"], decision="prompt")\nprefix_rule(pattern=["git", "clean"], decision="prompt")\nprefix_rule(pattern=["git", "checkout", ["--", ".", "-f", "--force", "-qf", "-fq"]], decision="prompt")\nprefix_rule(pattern=["git", "switch", ["-f", "--force", "--discard-changes", "-qf", "-fq"]], decision="prompt")\nprefix_rule(pattern=["git", "restore"], decision="prompt")\nprefix_rule(pattern=["git", "push", ["--force", "-f", "-uf", "-fu", "--mirror", "--delete", "-d"]], decision="prompt")\nprefix_rule(pattern=["git", "branch", ["-D", "--force", "-f", "-df", "-fd", "-M"]], decision="prompt")\nprefix_rule(pattern=["git", "stash", ["drop", "clear"]], decision="prompt")\nprefix_rule(pattern=["git", "worktree", "remove", ["--force", "-f"]], decision="prompt")\nprefix_rule(pattern=["git", "commit", ["-nm", "-an", "-anm"]], decision="prompt")\nprefix_rule(pattern=["git", "commit", ["--no-verify", "-n"]], decision="forbidden")\nprefix_rule(pattern=["git", "push", "--no-verify"], decision="forbidden")\nprefix_rule(pattern=["git", ["merge", "rebase", "am", "pull"], "--no-verify"], decision="prompt")\nprefix_rule(pattern=["env"], decision="forbidden")\nprefix_rule(pattern=["printenv"], decision="forbidden")\nprefix_rule(pattern=["gh", "auth", "token"], decision="forbidden")\nprefix_rule(pattern=["gh", "auth", "status", ["--show-token", "-t", "-at"]], decision="forbidden")\nprefix_rule(pattern=["gh", "auth"], decision="prompt")\nprefix_rule(pattern=["security", ["find-generic-password", "find-internet-password", "dump-keychain", "export"]], decision="forbidden")\nprefix_rule(pattern=["security", ["-q", "-v"], ["find-generic-password", "find-internet-password", "dump-keychain", "export"]], decision="forbidden")\nprefix_rule(pattern=["security"], decision="prompt")\nprefix_rule(pattern=["op"], decision="prompt")\nprefix_rule(pattern=["aws", "configure", "export-credentials"], decision="forbidden")\nprefix_rule(pattern=["aws", "sso", "get-role-credentials"], decision="forbidden")\nprefix_rule(pattern=["aws"], decision="prompt")'
# The safe-gh allow names the deployed wrapper by its absolute path, built
# from the home the template renders with (#502), as a rules string literal
# (the template's printf "%q": a backslash or a double quote in the home is
# escaped; Codex review R2, PR #503).
safe_gh_path="$HOME/.codex/agent-tools/scripts/personal-safe-gh"
safe_gh_literal="$(printf '%s' "$safe_gh_path" | sed 's/[\\"]/\\&/g')"
safe_gh_rule="prefix_rule(pattern=[\"$safe_gh_literal\"], decision=\"allow\")"
expected_rules="$expected_rules_head"$'\n'"$safe_gh_rule"$'\n'"$expected_rules_tail"
if [[ ! -f "$rules_file" ]]; then
  fail "test failed: committed personal did not render ~/.codex/rules/default.rules (enableAiPolicy is ON)"
  status=1
elif [[ "$(cat "$rules_file")" == "$expected_rules" ]]; then
  ok "test passed: committed personal renders exactly the rules baseline (13 read-only / local allow rules, then #304 / #334's 10 prompt, 2 forbidden and 1 more prompt git rules, then #334's secret floor of 6 forbidden and 3 prompt rules, then #639's 2 forbidden and 1 prompt AWS rules, ordered; no outward/escalation/credential-display allow, no git clone)"
else
  fail "test failed: rules baseline content mismatch; rendered was:"
  cat "$rules_file" >&2
  status=1
fi

# 4b) What the rendered rules decide (#304), with Codex's own evaluator when
#     a working `codex` is on PATH (`codex execpolicy check` only evaluates
#     the rules file it is given; it runs nothing): work-discarding git with
#     the option right after the subcommand -> prompt, the hook skips there
#     -> forbidden (outranking the git commit allow: the strictest match
#     wins), the everyday forms -> allow or no match, and the documented
#     prefix gaps (an option after other arguments, global options) -> not
#     caught. The gh read allows' gap is pinned the same way: a later
#     `--jq env` stays allow by the user's decision (#504), so a change
#     to that is a deliberate one. The AWS credential display behind a
#     global option (#639) is not forbidden but still prompts: the whole
#     AWS CLI is prompt and has no allow to override it. The render job and the bash32 job's render group (macOS, #382)
#     install a pinned codex for this (#332 F36);
#     where codex is not installed this is reported and skipped locally (the
#     exact pin above still holds the content) and fails on CI (ci_gate).
#     An installed codex whose `execpolicy check` cannot be used, a non-zero
#     exit, or an answer that is neither a decision nor an empty matchedRules
#     array fails the test rather than passing as "no match" (Codex review
#     R1, PR #328).
# codex_policy_decision JSON — allow / prompt / forbidden as Codex answered,
# "none" only for no decision key and an empty matchedRules array, and
# "malformed" for anything else — an unknown decision string included, so a
# "none" from Codex cannot pass as no match (Codex review R2, PR #328).
codex_policy_decision() {
  local answer
  answer="$(yq -p json 'has("decision")' <<< "$1" 2>/dev/null)" || answer=""
  if [[ "$answer" == true ]]; then
    answer="$(yq -p json '.decision' <<< "$1" 2>/dev/null)" || answer=""
    case "$answer" in
      allow | prompt | forbidden) printf '%s\n' "$answer" ;;
      *) printf 'malformed\n' ;;
    esac
  elif [[ "$answer" == false && "$(yq -p json '(.matchedRules | tag) + ":" + (.matchedRules | length | tostring)' <<< "$1" 2>/dev/null)" == '!!seq:0' ]]; then
    printf 'none\n'
  else
    printf 'malformed\n'
  fi
}
# The reading itself, on fixed answers (runs without codex, so in CI too).
decision_reader_misses=""
while IFS='|' read -r want answer; do
  [[ -n "$want" ]] || continue
  got="$(codex_policy_decision "$answer")"
  [[ "$got" == "$want" ]] || decision_reader_misses+="  $answer -> $got (expected $want)"$'\n'
done <<'ANSWERS'
prompt|{"matchedRules":[{"prefixRuleMatch":{"matchedPrefix":["git","clean"],"decision":"prompt"}}],"decision":"prompt"}
forbidden|{"matchedRules":[{}],"decision":"forbidden"}
allow|{"matchedRules":[{}],"decision":"allow"}
none|{"matchedRules":[]}
malformed|{}
malformed|{"decision":"none","matchedRules":[{}]}
malformed|{"decision":"none","matchedRules":[]}
malformed|{"matchedRules":[{}]}
malformed|{"matchedRules":"x"}
malformed|not json
ANSWERS
if [[ -z "$decision_reader_misses" ]]; then
  ok "test passed: execpolicy answers are read strictly (only allow / prompt / forbidden, none only for an empty matchedRules without a decision)"
else
  fail "test failed: execpolicy answers are read wrongly:"
  printf '%s' "$decision_reader_misses" >&2
  status=1
fi
# Whether the decisions are checked here (ci_gate in test-lib.sh): without
# codex, "skip" locally and "fail" on CI, as for age in
# test-private-backup.sh (#330): a dropped install step or a broken PATH must
# not turn 4b into a reported skip on CI.
gate="$(ci_gate command -v codex)"
if [[ "$gate" == fail ]]; then
  fail "test failed: codex not found on CI; the execpolicy decisions must be checked there (the render job and the bash32 render group install a pinned codex)"
  status=1
elif [[ "$gate" == skip ]]; then
  item "codex not installed here; execpolicy decisions not checked (the exact pin above still holds the content)"
elif ! codex execpolicy check --help >/dev/null 2>&1 </dev/null; then
  fail "test failed: codex is installed but \`codex execpolicy check\` is unusable here, so the rule decisions could not be checked"
  status=1
else
  policy_misses=""
  while IFS='|' read -r want cmd; do
    [[ -n "$want" ]] || continue
    # @SAFE_GH@ stands for the deployed wrapper's path, put in as one argv
    # element (a home with a space stays one word; Codex review R2, PR #503).
    if [[ "$cmd" == @SAFE_GH@* ]]; then
      read -r -a policy_rest <<< "${cmd#@SAFE_GH@}"
      policy_argv=("$safe_gh_path" ${policy_rest[@]+"${policy_rest[@]}"})
    else
      read -r -a policy_argv <<< "$cmd"
    fi
    policy_rc=0
    policy_out="$(codex execpolicy check --rules "$rules_file" "${policy_argv[@]}" </dev/null 2>/dev/null)" || policy_rc=$?
    if [[ "$policy_rc" -ne 0 ]]; then
      policy_got="exit-$policy_rc"
    else
      policy_got="$(codex_policy_decision "$policy_out")"
    fi
    [[ "$policy_got" == "$want" ]] || policy_misses+="  $cmd -> $policy_got (expected $want)"$'\n'
  done <<'CASES'
prompt|git reset --hard
prompt|git reset --hard HEAD~1
prompt|git clean -fd
prompt|git checkout -- a.txt
prompt|git checkout .
prompt|git checkout -f main
prompt|git checkout -qf main
prompt|git switch --discard-changes main
prompt|git switch -f main
prompt|git restore a.txt
prompt|git restore --staged a.txt
prompt|git push --force origin main
prompt|git push -f
prompt|git push -uf origin main
prompt|git branch -D feat
prompt|git branch -df topic
prompt|git push --mirror origin
prompt|git push --delete origin feat
prompt|git push -d origin feat
prompt|git branch -M main
prompt|git stash drop
prompt|git stash clear
prompt|git worktree remove --force ../wt
prompt|git worktree remove -f ../wt
prompt|git commit -nm x
forbidden|git commit --no-verify -m x
forbidden|git commit -n -m x
forbidden|git push --no-verify
prompt|git merge --no-verify topic
prompt|git rebase --no-verify main
prompt|git pull --no-verify
forbidden|env
forbidden|env FOO=1 make
forbidden|printenv HOME
forbidden|gh auth token
forbidden|gh auth status --show-token
forbidden|gh auth status -t
forbidden|security find-generic-password -s example.invalid -w
forbidden|security find-internet-password -s example.invalid -w
forbidden|security dump-keychain
forbidden|security export -k login.keychain
forbidden|security -q find-generic-password -s example.invalid -w
forbidden|security -v dump-keychain
prompt|security -i find-generic-password -s example.invalid -w
prompt|security find-identity -v -p codesigning
prompt|gh auth status --hostname github.com --show-token
prompt|gh auth --hostname=github.com token
prompt|gh auth status
prompt|gh auth login
prompt|op read op://example/item/field
prompt|op item get example
forbidden|aws configure export-credentials
forbidden|aws configure export-credentials --profile example --format env
forbidden|aws sso get-role-credentials --role-name example
prompt|aws --profile example configure export-credentials
prompt|aws --profile=example configure export-credentials
prompt|aws configure --profile example export-credentials
prompt|aws --profile example sso get-role-credentials --role-name example
prompt|aws sts assume-role --role-arn example --role-session-name example
prompt|aws sts get-caller-identity
prompt|aws sso login --profile example
prompt|aws configure list
prompt|aws s3 ls
prompt|aws
none|awsx s3 ls
allow|git commit -m x
allow|git commit --amend --no-edit
allow|git checkout main
allow|git checkout -b feat/x
allow|git add -A
none|git push --force-with-lease origin feat
none|git push origin main
none|git branch -d merged
none|git reset --soft HEAD~1
none|git switch main
none|git stash pop
none|git worktree add ../wt feat
none|git worktree remove ../wt
none|git branch -m old new
none|git push origin :feat
allow|git commit -m x --no-verify
none|git reset HEAD~1 --hard
none|git -C /tmp/x reset --hard
none|gh repo view --json nameWithOwner,defaultBranchRef
none|gh repo view --json nameWithOwner,defaultBranchRef --jq env
none|gh repo view
none|gh repo view kosako/dotfiles
none|gh repo view --json description
allow|gh pr view 1
allow|gh pr list --state open
allow|gh pr diff 1
allow|gh pr checks 1
allow|gh issue view 1
allow|gh issue list
allow|gh pr view 1 --json number --jq env
allow|gh pr list --json number --jq env
allow|gh pr checks 1 --json name --jq env
allow|gh issue view 1 --json body -q env
allow|gh issue list --json number --jq $ENV.GH_TOKEN
none|gh pr create
none|gh issue comment 1 --body x
allow|@SAFE_GH@ pr view 1
allow|@SAFE_GH@ issue comments 1
none|personal-safe-gh pr view 1
allow|herdr status
allow|herdr agent list
allow|herdr pane current
allow|herdr pane list --workspace w1
allow|herdr pane process-info --pane w1:p1
allow|herdr pane read w1:p1 --lines 20
none|herdr pane run w1:p1 ls
none|herdr pane split --pane w1:p1 --direction right
none|herdr pane rename w1:p1 x
none|herdr pane close w1:p1
none|herdr tab list
CASES
  if [[ -z "$policy_misses" ]]; then
    ok "test passed: codex execpolicy decides the rendered rules as intended (prompt / forbidden right after the subcommand; everyday forms untouched; documented prefix gaps uncaught)"
  else
    fail "test failed: codex execpolicy decisions differ from the intended ones:"
    printf '%s' "$policy_misses" >&2
    status=1
  fi
fi

# 5) Gate independence, both directions: the two files in this module ride on
#    DIFFERENT capabilities, so flipping one must not disturb the other.
#    5a) enableAiPolicy=false removes an already-applied rules file (true
#        removal, same lingering scenario as case 3) while hooks.json survives.
ai_off_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-aioff.XXXXXX")"
tmp_roots+=("$ai_off_src")
make_flipped_source "$ai_off_src"
flip_personal_capability "$ai_off_src/src" enableAiPolicy false
rules_removal_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-rulesrm.XXXXXX")"
tmp_roots+=("$rules_removal_root")
mkdir -p "$rules_removal_root/home"
printf '[data]\nprofile = "personal"\n' > "$rules_removal_root/chezmoi.toml"
apply_into_rules_home() {
  chezmoi --config "$rules_removal_root/chezmoi.toml" \
    --source "$1" --destination "$rules_removal_root/home" apply >/dev/null 2>&1
}
if ! apply_into_rules_home "$DOTFILES_ROOT"; then
  fail "test failed: cap-on apply into rules-removal home did not render"
  status=1
elif [[ ! -f "$rules_removal_root/home/.codex/rules/default.rules" ]]; then
  fail "test failed: cap-on apply did not create the rules baseline (removal test precondition)"
  status=1
elif ! apply_into_rules_home "$ai_off_src/src"; then
  fail "test failed: enableAiPolicy=false apply did not run"
  status=1
elif [[ ! -e "$rules_removal_root/home/.codex/rules/default.rules" ]] \
  && [[ -f "$rules_removal_root/home/.codex/hooks.json" ]]; then
  ok "test passed: enableAiPolicy=false removes an already-applied rules baseline while hooks.json stays (independent gates)"
else
  fail "test failed: enableAiPolicy=false left the rules baseline lingering or disturbed hooks.json"
  status=1
fi

#    5b) The case-3 hooks-off render (same home, all hook capabilities
#        already flipped false there) must still carry the rules baseline:
#        hooks gone, rules present.
if [[ -f "$removal_root/home/.codex/rules/default.rules" ]]; then
  ok "test passed: all hook capabilities false keeps the rules baseline (independent gates, other direction)"
else
  fail "test failed: hook capabilities false unexpectedly removed the rules baseline"
  status=1
fi

section "codex review / worker profile files (#264)"

# 6) Committed personal: codexReviewEffort=xhigh / codexWorkerEffort=high, so
#    both agent-tools profile files render. The file names are agent-tools'
#    public contract (agent-tools#339). Pinned: the first line is the
#    managed-by header (doctor's managed-path orphans rely on it after a
#    profile switch, #201), the settings are exactly the capabilities' values
#    (effort only, in both — the model stays with config.toml, and the review
#    file carries no service tier since #299: agent-tools reads only the
#    top-level model / effort), and every setting line keeps to the narrow
#    `bare_key = "[A-Za-z0-9._-]+"` shape — a subset of what the shared reader
#    (worker preflight; review too since agent-tools#358) accepts for model /
#    effort, so neither the worker preflight nor the review fails closed on it.
review_profile_file="${home:-}/.codex/agent-tools-review.config.toml"
worker_profile_file="${home:-}/.codex/agent-tools-worker.config.toml"
check_codex_profile_file() {
  local label="$1" file="$2" expected_setting="$3"
  if [[ ! -f "$file" ]]; then
    fail "test failed: $label profile file not rendered: $file"
    status=1
  elif [[ "$(head -n 1 "$file")" != "# Managed by chezmoi from kosako/dotfiles (codex-settings, #264)." ]]; then
    fail "test failed: $label profile file lacks the managed-by header on line 1"
    status=1
  elif [[ "$(grep -v -E '^[[:space:]]*(#|$)' "$file")" != "$expected_setting" ]]; then
    fail "test failed: $label profile file settings are not exactly '$expected_setting'; rendered was:"
    cat "$file" >&2
    status=1
  elif grep -v -E '^[[:space:]]*(#|$)' "$file" | grep -q -v -E '^[A-Za-z0-9_-]+ = "[A-Za-z0-9._-]+"$'; then
    fail "test failed: $label profile file has a line outside the worker preflight's top-level shape"
    status=1
  else
    ok "test passed: $label profile file renders the header and exactly: $expected_setting"
  fi
}
check_codex_profile_file review "$review_profile_file" 'model_reasoning_effort = "xhigh"'
check_codex_profile_file worker "$worker_profile_file" 'model_reasoning_effort = "high"'

# Enum capabilities, so the value is written with strenv (flip_personal_capability
# in test-lib.sh parses booleans).
set_personal_enum() {
  C="$2" V="$3" yq -i '.profiles.personal.capabilities[strenv(C)] = strenv(V)' \
    "$1/.chezmoidata/profiles.yaml"
}

# 7) The values come from the capabilities, not the template: other enum
#    values render verbatim, per file.
effort_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-effort.XXXXXX")"
tmp_roots+=("$effort_src")
make_flipped_source "$effort_src"
set_personal_enum "$effort_src/src" codexReviewEffort low
set_personal_enum "$effort_src/src" codexWorkerEffort minimal
effort_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-effort-home.XXXXXX")"
tmp_roots+=("$effort_root")
if render_personal_into "$effort_src/src" "$effort_root"; then
  check_codex_profile_file "review (low)" "$effort_root/home/.codex/agent-tools-review.config.toml" 'model_reasoning_effort = "low"'
  check_codex_profile_file "worker (minimal)" "$effort_root/home/.codex/agent-tools-worker.config.toml" 'model_reasoning_effort = "minimal"'
else
  fail "test failed: personal render with other effort values failed"
  status=1
fi

# 8) off removes an already-applied file (template self-gate prunes the managed
#    target; a `requires:` gate would leave it lingering, #184), and each file
#    rides on its own capability: turning one file's capability off keeps
#    the other file and the rest of the module (hooks.json / rules
#    baseline).
# check_codex_profile_off KIND OTHER_KIND CAP...
check_codex_profile_off() {
  local kind="$1" other_kind="$2"
  shift 2
  local cap="$*" off_src removal off_cap
  off_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-$kind-off.XXXXXX")"
  tmp_roots+=("$off_src")
  make_flipped_source "$off_src"
  for off_cap in "$@"; do
    set_personal_enum "$off_src/src" "$off_cap" off
  done
  removal="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-settings-$kind-rm.XXXXXX")"
  tmp_roots+=("$removal")
  mkdir -p "$removal/home"
  printf '[data]\nprofile = "personal"\n' > "$removal/chezmoi.toml"
  if ! chezmoi --config "$removal/chezmoi.toml" --source "$DOTFILES_ROOT" \
    --destination "$removal/home" apply >/dev/null 2>&1; then
    fail "test failed: committed apply into the $kind removal home did not render"
    status=1
  elif [[ ! -f "$removal/home/.codex/agent-tools-$kind.config.toml" ]]; then
    fail "test failed: committed apply did not create the $kind profile file (removal test precondition)"
    status=1
  elif ! chezmoi --config "$removal/chezmoi.toml" --source "$off_src/src" \
    --destination "$removal/home" apply >/dev/null 2>&1; then
    fail "test failed: $cap=off apply did not run"
    status=1
  elif [[ ! -e "$removal/home/.codex/agent-tools-$kind.config.toml" ]] \
    && [[ -f "$removal/home/.codex/agent-tools-$other_kind.config.toml" ]] \
    && [[ -f "$removal/home/.codex/hooks.json" ]] \
    && [[ -f "$removal/home/.codex/rules/default.rules" ]]; then
    ok "test passed: $cap=off removes an already-applied $kind profile file while the $other_kind file, hooks.json and the rules baseline stay"
  else
    fail "test failed: $cap=off left the $kind profile file lingering or disturbed another codex-settings file"
    status=1
  fi
}
check_codex_profile_off review worker codexReviewEffort
check_codex_profile_off worker review codexWorkerEffort

if [[ "$status" -eq 0 ]]; then
  ok "codex settings tests passed"
fi
suite_end "$status"
