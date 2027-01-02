#!/usr/bin/env bash
set -euo pipefail

# Content test for the managed ~/.claude/settings.json sandbox block
# (issue #50). test-render.sh fixes the managed *set* per profile; this fixes
# the *content* the enforceAiSandbox capability drives:
#   - default (enforceAiSandbox=false): no "sandbox" key; settings unchanged.
#   - enforceAiSandbox=true: a sandbox block with enabled=true,
#     failIfUnavailable=true (hard-fail rather than silently run unsandboxed),
#     allowUnsandboxedCommands=false (no per-command escape hatch), and a
#     public-safe empty network allowlist.
# It also fixes the GitHub injection guard content (issue #119) in three deny
# tiers (Phase 2 task B): (1) an UNCONDITIONAL never-legit secret floor
# (ssh-key / env-dump / gh-secret reads) that is always rendered; (2) gateGitHubMcp
# -> deny the github MCP server (ON for personal); (3) enforceAiSandbox -> the
# human-legit write gate (main-push + .env-read deny, release/protection ask),
# which stays default false (absent until flipped). The matchers are
# best-effort/steering; a bypass negative test keeps that visible. See
# docs/ai-environment-boundary.md.
# It also fixes the hook registrations (#137 / #199): enableGitHubIsolatedReader
# (ON for personal) -> exactly one PreToolUse/Bash command hook pointing at the
# agent-tools-deployed personal-safe-gh-hook; enableQualityLoopHooks (ON for
# personal) -> exactly one PostToolUse/Edit|Write hook (personal-fast-edit-check)
# and one matcher-less Stop hook (personal-changed-scope-qa); enableHerdrIntegration
# (ON for personal, #225) -> exactly one SessionStart command hook in the
# shape herdr's installer emits (matcher ^(startup|resume|clear|compact|fork)$, herdr 0.9.3 / #274) (bash '<home>/.claude/hooks/herdr-agent-state.sh'
# session, timeout 10); enableToolCallRecordHook (ON for personal, #353) ->
# the record hook on SessionStart and PreToolUse / PostToolUse /
# PostToolUseFailure / PermissionDenied / PermissionRequest (Claude only);
# enableJaReplyGuardHook
# (ON for personal, #497) -> personal-ja-reply-guard as a second Stop entry
# (timeout 10, Claude only); enableBridgeOneHook (#508; ON for personal since
# #510, and the cases take either committed value) ->
# Bridge One's launchers as the last entry of eight events (#779): one that
# can decide on PermissionRequest (timeout 600, no async, the only decision-
# capable PermissionRequest hook) and async ones that only tell, Claude only;
# enableInstructionUpdateNoticeHook (#547; ON for personal, and the cases take
# either committed value) -> personal-instruction-update-notice on
# SessionStart after herdr's and the record hook's entries, and on
# UserPromptSubmit (timeout 10, no matcher, no async, Claude only);
# each capability adds exactly its own
# entries, and all seven false -> no hooks key at all.
# It also fixes the telemetry env (#523): enableClaudeTelemetry with an
# endpoint file under the destination -> exactly the telemetry variables,
# the endpoint as the file holds it, and OTEL_LOG_TOOL_DETAILS only for an
# endpoint at 127.0.0.1, the local Collector (#573); no file, the capability off,
# or an apply over a stale env -> no env key; a malformed file -> the apply
# fails and the live file is left as it was; the endpoint never reaches
# jq's arguments.
# Renders into throwaway destinations; never touches the real home directory.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

# jq runs inside the managed settings.json modify script whenever a live
# file exists (#360), and section 9 builds its live files with it.
if ! command -v jq >/dev/null 2>&1; then
  fail "jq not found; the settings.json modify script and section 9 need it"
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
# root and registers it in tmp_roots, then reads the rendered
# ~/.claude/settings.json out of ROOT/home (caller-creates-root contract;
# see the #150 leak note in test-lib.sh).

# render_flip LABEL CAP=VALUE...
# Set every CAP to VALUE for the personal profile (flip_personal_capability,
# which fails closed on an undeclared CAP) in a throwaway source copy, render
# personal, and set flip_file to the rendered settings.json and flip_src to
# the flipped source (9e applies it again with apply_over). Called as a plain
# statement and returning through variables ON PURPOSE: inside $(...) the
# function would run in a subshell and its tmp_roots+= registrations would
# never reach the parent's EXIT trap, leaking every source/render root (the
# #150 lesson in test-lib.sh; Codex review on PR #200).
render_flip() {
  local label="$1" src root arg
  shift
  src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings-$label.XXXXXX")"
  tmp_roots+=("$src")
  make_flipped_source "$src"
  for arg in "$@"; do
    if [[ "$arg" != *=* ]]; then
      fail "test failed: render_flip ($label) takes CAP=VALUE, got '$arg'"
      exit 1
    fi
    flip_personal_capability "$src/src" "${arg%%=*}" "${arg#*=}"
  done
  root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings.XXXXXX")"
  tmp_roots+=("$root")
  if ! render_personal_into "$src/src" "$root"; then
    fail "test failed: personal apply ($label) did not render"
    exit 1
  fi
  flip_src="$src/src"
  flip_file="$root/home/.claude/settings.json"
}

section "claude settings sandbox content"

# 1) Committed default: enforceAiSandbox=false -> no sandbox block, and the
#    file is still valid JSON (the conditional must not corrupt it).
off_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings.XXXXXX")"
tmp_roots+=("$off_root")
if ! render_personal_into "$DOTFILES_ROOT" "$off_root"; then
  fail "test failed: personal apply (default) did not render"
  exit 1
fi
off_file="$off_root/home/.claude/settings.json"
if ! yq -p json -o yaml '.' "$off_file" >/dev/null 2>&1; then
  fail "test failed: default settings.json is not valid JSON"
  status=1
elif [[ "$(yq -p json -o yaml '.sandbox // "absent"' "$off_file")" == "absent" ]]; then
  ok "test passed: default (enforceAiSandbox=false) emits no sandbox block"
else
  fail "test failed: default settings.json unexpectedly contains a sandbox block"
  status=1
fi

# #539: profile data drives both consumers; the existing golden below stays
# byte-identical. A changed pair and an absent pair exercise the data path.
baseline_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-baseline-src.XXXXXX")"
tmp_roots+=("$baseline_src")
make_flipped_source "$baseline_src"
for variant in changed absent empty; do
  case "$variant" in
    changed) yq -i '.profiles.personal.claudeLaunchBaseline = {"model": "sonnet", "effort": "low"}' "$baseline_src/src/.chezmoidata/profiles.yaml" ;;
    absent) yq -i 'del(.profiles.personal.claudeLaunchBaseline)' "$baseline_src/src/.chezmoidata/profiles.yaml" ;;
    empty) yq -i '.profiles.personal.claudeLaunchBaseline = {"model": "", "effort": ""}' "$baseline_src/src/.chezmoidata/profiles.yaml" ;;
  esac
  baseline_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-baseline.XXXXXX")"
  tmp_roots+=("$baseline_root")
  if ! render_personal_into "$baseline_src/src" "$baseline_root"; then
    fail "baseline $variant render failed"
    exit 1
  fi
  baseline_settings="$baseline_root/home/.claude/settings.json"
  baseline_file="$baseline_root/home/.config/dotfiles/claude-launch-baseline"
  if [[ "$variant" == changed ]]; then
    if jq -e '.model == "sonnet" and .effortLevel == "low"' "$baseline_settings" >/dev/null \
      && cmp -s "$baseline_file" <(printf 'sonnet\nlow\n'); then
      ok "profile baseline changes both settings defaults and shell data"
    else
      fail "profile baseline did not reach both consumers"
      status=1
    fi
  elif jq -e 'has("model") == false and has("effortLevel") == false' "$baseline_settings" >/dev/null \
    && [[ ! -s "$baseline_file" ]]; then
    ok "baseline $variant adds no settings defaults or shell data"
  else
    fail "baseline $variant unexpectedly adds defaults"
    status=1
  fi
done
if ! cmp -s "$off_root/home/.config/dotfiles/claude-launch-baseline" <(printf 'opus[1m]\nxhigh\n'); then
  fail "personal shell baseline differs from expected pair"
  status=1
fi
for invalid_baseline in false '"sonnet\nextra"'; do
  value="$invalid_baseline" yq -i '.profiles.personal.claudeLaunchBaseline = {"model": env(value), "effort": "low"}' "$baseline_src/src/.chezmoidata/profiles.yaml"
  baseline_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-baseline-invalid.XXXXXX")"
  tmp_roots+=("$baseline_root")
  mkdir -p "$baseline_root/home"
  printf '[data]\nprofile = "personal"\n' > "$baseline_root/chezmoi.toml"
  if chezmoi --config "$baseline_root/chezmoi.toml" --source "$baseline_src/src" \
    --destination "$baseline_root/home" apply > "$baseline_root/output" 2>&1; then
    fail "invalid baseline unexpectedly rendered"
    status=1
  elif grep -q 'claudeLaunchBaseline values must' "$baseline_root/output"; then
    ok "baseline rejects non-string or control-character data"
  else
    fail "invalid baseline failed for an unexpected reason"
    status=1
  fi
done

# 2) enforceAiSandbox=true (personal only) -> strict, public-safe sandbox
#    block. Flip the capability in a throwaway source copy so the committed
#    default stays false.
render_flip sandbox-on enforceAiSandbox=true
on_file="$flip_file"
if ! yq -p json -o yaml '.' "$on_file" >/dev/null 2>&1; then
  fail "test failed: enabled settings.json is not valid JSON"
  status=1
else
  enabled="$(yq -p json -o yaml '.sandbox.enabled' "$on_file")"
  fail_if="$(yq -p json -o yaml '.sandbox.failIfUnavailable' "$on_file")"
  unsandboxed="$(yq -p json -o yaml '.sandbox.allowUnsandboxedCommands' "$on_file")"
  domains_len="$(yq -p json -o yaml '.sandbox.network.allowedDomains | length' "$on_file")"
  if [[ "$enabled" == "true" && "$fail_if" == "true" && "$unsandboxed" == "false" && "$domains_len" == "0" ]]; then
    ok "test passed: enforceAiSandbox=true emits enabled, hard-fail, no-escape, empty-allowlist sandbox"
  else
    fail "test failed: sandbox block wrong (enabled=$enabled failIfUnavailable=$fail_if allowUnsandboxedCommands=$unsandboxed allowedDomains.len=$domains_len)"
    status=1
  fi
fi

section "claude settings managed global prefs"

# 3) issue #93, option (a): stable, public-safe global preferences that Claude
#    Code persists to settings.json (NOT settings.local.json) are absorbed into
#    the managed template, so `chezmoi apply` is a no-op for them and the live
#    file does not drift. off_file is the committed-default personal render from
#    section 1; lock the two currently-absorbed keys there.
skip_warn="$(yq -p json -o yaml '.skipWorkflowUsageWarning // "absent"' "$off_file")"
tui_mode="$(yq -p json -o yaml '.tui // "absent"' "$off_file")"
# `//` would read false as absent, so presence is asked separately.
switch_models="$(yq -p json -o yaml 'select(has("switchModelsOnFlag")) | .switchModelsOnFlag' "$off_file")"
if [[ "$skip_warn" == "true" && "$tui_mode" == "fullscreen" && "$switch_models" == "false" ]]; then
  ok "test passed: managed template carries skipWorkflowUsageWarning=true, tui=fullscreen and switchModelsOnFlag=false"
else
  fail "test failed: managed global prefs missing (skipWorkflowUsageWarning=$skip_warn tui=$tui_mode switchModelsOnFlag=$switch_models)"
  status=1
fi

# 3b) Third-party plugin marketplaces (#317): every extraKnownMarketplaces entry
#     pins its source to a version tag (Claude Code's marketplace source takes
#     no commit sha) and sets autoUpdate false explicitly (the settings value
#     wins over the /plugin toggle). If upstream uses another tag format,
#     update this check in the PR that moves the ref. The name cannot distinguish a
#     tag from a branch; a human verifies the tag exists when updating it
#     (docs/update-policy.md).
mkt_count="$(yq -p json -o yaml '.extraKnownMarketplaces // {} | length' "$off_file")"
mkt_bad_refs="$(yq -p json -o json -r '.extraKnownMarketplaces // {} | to_entries | .[] | select(.value.source.ref // "" | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$") | not) | .key + " (ref=" + (.value.source.ref // "" | tostring) + ")"' "$off_file")"
mkt_auto_updating="$(yq -p json -o json -r '.extraKnownMarketplaces // {} | to_entries | .[] | select(.value.autoUpdate != false) | .key' "$off_file")"
if [[ "$mkt_count" -ge 1 && -z "$mkt_bad_refs" && -z "$mkt_auto_updating" ]]; then
  ok "test passed: every third-party plugin marketplace ($mkt_count) pins source.ref and sets autoUpdate=false"
else
  fail "test failed: plugin marketplace invalid (count=$mkt_count): refs=${mkt_bad_refs:-<none>}; autoUpdate=${mkt_auto_updating:-<none>}"
  status=1
fi

# 3c) statusLine (#305 / #333): the managed status line runs the catalog's
#     tacho from <home>/go/bin — the path doctor and install-packages.sh take
#     as the managed argv[0] and the usage reader shares — as a command-type
#     status line with no padding. Pinned per key against the home chezmoi
#     rendered for (render_personal_into leaves HOME to chezmoi, as 8a's hook
#     pins do; shell_word keeps a home with a space or quote comparable, #329;
#     -o json -r because the YAML printer would quote a command that starts
#     with a quote). test-render.sh pins the command's shell splitting for
#     homes with special characters and the plain-home string.
status_type="$(yq -p json -o yaml '.statusLine.type // "absent"' "$off_file")"
status_cmd="$(yq -p json -o json -r '.statusLine.command // "absent"' "$off_file")"
status_pad="$(yq -p json -o yaml '.statusLine.padding // "absent"' "$off_file")"
if [[ "$status_type" == "command" && "$status_cmd" == "$(shell_word "$HOME/go/bin/tacho") statusline" && "$status_pad" == "0" ]]; then
  ok "test passed: statusLine is a command-type status line running <home>/go/bin/tacho statusline with padding 0"
else
  fail "test failed: statusLine unexpected (type=$status_type command=$status_cmd padding=$status_pad)"
  status=1
fi

section "claude settings GitHub injection guard (#119)"

# 4) Committed personal render: the never-legit secret floor is UNCONDITIONAL
#    (34 entries: ssh-key / credential-store / env-dump / gh-secret reads; the
#    credential-store files — gh OAuth token, AWS keys, ~/.netrc, Codex
#    auth.json — joined in #136, OpenCode auth.json in #234; the credential
#    display forms `gh auth token` / `gh auth status --show-token|-t|-at`
#    plus `gh auth` with options before or right after `auth`, `gh auth
#    git-credential` (it prints the same token, #744), and the
#    keychain password read / dump / export, each also behind leading
#    `security` options, in #315, symmetric with OpenCode; `cat *~/.aws/*`
#    and the AWS credential display `aws configure export-credentials` /
#    `aws sso get-role-credentials`, global options before or between the
#    words included, in #639; the ssh cat took the shape of the aws one,
#    `cat *~/.ssh/*`, in #641) and gateGitHubMcp is ON (Phase 2). #304 adds, unconditionally, the hook-skip deny in the
#    one position argument data cannot take (--no-verify or -n right after
#    `git commit`, --no-verify right after `git push`) and the Edit deny on
#    any .agent-context.local.md, #530 the two MCP login tools of every
#    server (mcp__*__authenticate / mcp__*__complete_authentication), and
#    #642 the find that starts from / or the home directory (4, then 2
#    naming the home by its absolute path, rendered only for a home of
#    letters, digits, `.`, `_`, `-` and `/`; the check below applies the
#    same test to the home chezmoi rendered for), so the
#    deny is those 46 + mcp__github = 47, followed by gateUnusedClaudeMcp's
#    37 (#341, ON for personal: the five claude.ai connectors as whole
#    servers, Notion joining in #530, then the Notion write tools: 29 names
#    and 3 verb globs, #744) = 84
#    (the floor present even with enforceAiSandbox off is
#    the core of Phase 2 task B). The ask block is the whole 1Password CLI
#    (`op *`: global options can sit anywhere, so the program is the unit;
#    #315: human-directed uses exist, so approval rather than deny) and the
#    whole AWS CLI (`aws *`, #639: an SSO session lets every aws command act
#    on the account, and its global options also sit anywhere) followed
#    by #334's asks for reading the config files that may hold secrets (4)
#    and the git asks of #304 / #334 (71): the work-discarding git forms,
#    each option as a word of its own after its subcommand, and the hook
#    skips in any other position. Beside the two lists, permissions holds
#    only allow, and allow is exactly mcp__pencil and the merged-branch
#    cleanup script of #505 (an added "Bash(*)" would
#    approve every Bash command neither list catches); that pin does not
#    depend on the key order under permissions (9c reorders it).
#    We pin the EXACT ordered
#    arrays, not length + a few representatives: this is a security-boundary
#    regression test, so it must catch a floor matcher being swapped for
#    another (which would keep the length). What the rules decide for real
#    commands is pinned separately (4c).
expected_allow='{"allow":["mcp__pencil","Bash(~/.claude/agent-tools/scripts/personal-merged-branch-cleanup *)"]}'
expected_git_deny=$'Bash(git commit --no-verify *)\nBash(git push --no-verify *)\nBash(git commit -n *)\nEdit(//**/.agent-context.local.md)'
expected_login_deny=$'mcp__*__authenticate\nmcp__*__complete_authentication'
expected_find_deny=$'Bash(find / *)\nBash(find ~ *)\nBash(find ~/ *)\nBash(find $HOME *)'
# The home chezmoi rendered for, asked from chezmoi with the same config:
# it cleans $HOME first (no trailing slash, `//`, `.` or `..`), so the raw
# $HOME would expect rules a correct render does not hold (Codex review on
# PR #645).
find_home=""
if ! find_home="$(chezmoi --config "$off_root/chezmoi.toml" --source "$DOTFILES_ROOT" \
  --destination "$off_root/home" execute-template '{{ .chezmoi.homeDir }}' 2>/dev/null)" || [[ -z "$find_home" ]]; then
  fail "test failed: could not read the home chezmoi renders for, so the find pins below use \$HOME as it is"
  status=1
  find_home="$HOME"
fi
find_home_plain=no
if [[ "$find_home" =~ ^(/[A-Za-z0-9._-]+)+$ ]]; then
  find_home_plain=yes
  expected_find_deny+=$'\nBash(find '"$find_home"$' *)\nBash(find '"$find_home"$'/ *)'
fi
expected_git_ask=$'Bash(git clean *)\nBash(git * clean *)\nBash(git restore *)\nBash(git * restore *)\nBash(git *checkout* -- *)\nBash(git *checkout* .)\nBash(git *push* +*)\nBash(git *push* :**)\nBash(git *reset* --hard)\nBash(git *reset* --hard *)\nBash(git *checkout* --force)\nBash(git *checkout* --force *)\nBash(git *checkout* -f)\nBash(git *checkout* -f *)\nBash(git *checkout* -qf)\nBash(git *checkout* -qf *)\nBash(git *checkout* -fq)\nBash(git *checkout* -fq *)\nBash(git *switch* --force)\nBash(git *switch* --force *)\nBash(git *switch* --discard-changes)\nBash(git *switch* --discard-changes *)\nBash(git *switch* -f)\nBash(git *switch* -f *)\nBash(git *switch* -qf)\nBash(git *switch* -qf *)\nBash(git *switch* -fq)\nBash(git *switch* -fq *)\nBash(git *push* --force)\nBash(git *push* --force *)\nBash(git *push* -f)\nBash(git *push* -f *)\nBash(git *push* -uf)\nBash(git *push* -uf *)\nBash(git *push* -fu)\nBash(git *push* -fu *)\nBash(git *branch* -D)\nBash(git *branch* -D *)\nBash(git *branch* --force)\nBash(git *branch* --force *)\nBash(git *branch* -f)\nBash(git *branch* -f *)\nBash(git *branch* -df)\nBash(git *branch* -df *)\nBash(git *branch* -fd)\nBash(git *branch* -fd *)\nBash(git *commit* -n)\nBash(git *commit* -n *)\nBash(git *commit* -nm)\nBash(git *commit* -nm *)\nBash(git *commit* -an)\nBash(git *commit* -an *)\nBash(git *commit* -anm)\nBash(git *commit* -anm *)\nBash(git *push* --mirror)\nBash(git *push* --mirror *)\nBash(git *push* --delete)\nBash(git *push* --delete *)\nBash(git *push* -d)\nBash(git *push* -d *)\nBash(git *branch* -M)\nBash(git *branch* -M *)\nBash(git *stash* drop)\nBash(git *stash* drop *)\nBash(git *stash* clear)\nBash(git *stash* clear *)\nBash(git *worktree remove* --force)\nBash(git *worktree remove* --force *)\nBash(git *worktree remove* -f)\nBash(git *worktree remove* -f *)\nBash(git *--no-verify*)'
expected_unused_mcp=$'mcp__claude_ai_Gmail\nmcp__claude_ai_Google_Calendar\nmcp__claude_ai_Google_Drive\nmcp__claude_ai_Claude_Docs\nmcp__claude_ai_Notion'
for notion_tool in notion-create-comment notion-create-attachment notion-create-database notion-create-view notion-update-view notion-update-data-source notion-create-folder notion-update-folder notion-restore-pages notion-convert-page-to-skill notion-upload-skill notion-spawn-session notion-send-message-to-session notion-stop-session notion-move-pages notion-duplicate-page notion-create-file-upload "notion-delete-*" "notion-restore-*" "notion-set-*" notion-update-comment notion-update-page-favorites notion-update-sidebar-tabs notion-update-skill-settings notion-create-suggested-edit notion-resolve-suggested-edit notion-create-meeting-note notion-convert-to-meetings-database notion-link-meeting-note-to-calendar-event notion-calendar-create-events notion-calendar-update-events notion-calendar-cancel-events; do
  expected_unused_mcp+=$'\nmcp__plugin_Notion_notion__'"$notion_tool"
done
expected_deny=$'Read(~/.ssh/**)\nRead(~/.aws/**)\nRead(~/.config/gh/**)\nRead(~/.netrc)\nRead(~/.codex/auth.json)\nRead(~/.local/share/opencode/auth.json)\nBash(cat *~/.ssh/*)\nBash(cat *~/.aws/*)\nBash(gh secret *)\nBash(gh api *secrets*)\nBash(env)\nBash(env *)\nBash(printenv)\nBash(printenv *)\nBash(gh auth token)\nBash(gh auth token *)\nBash(gh auth status *--show-token*)\nBash(gh auth status -t*)\nBash(gh auth status * -t*)\nBash(gh auth status -at*)\nBash(gh auth status * -at*)\nBash(gh -* auth *)\nBash(gh auth -*)\nBash(gh auth git-credential *)\nBash(security find-generic-password *)\nBash(security * find-generic-password *)\nBash(security find-internet-password *)\nBash(security * find-internet-password *)\nBash(security dump-keychain*)\nBash(security * dump-keychain*)\nBash(security export *)\nBash(security * export *)\nBash(aws *configure* export-credentials*)\nBash(aws *sso* get-role-credentials*)\n'"$expected_git_deny"$'\n'"$expected_login_deny"$'\n'"$expected_find_deny"$'\nmcp__github\n'"$expected_unused_mcp"
actual_deny="$(yq -p json -o yaml '.permissions.deny[]' "$off_file")"
expected_ask=$'Bash(op *)\nBash(aws *)\nRead(~/.codex/config.toml*)\nRead(~/.zshrc.local)\nRead(~/.zprofile.local)\nRead(~/.config/opencode/opencode.local.json)\n'"$expected_git_ask"
ask_default="$(yq -p json -o yaml '.permissions.ask[]' "$off_file" 2>/dev/null || true)"
rest_default="$(yq -p json -o json -I0 '.permissions | del(.deny, .ask)' "$off_file" 2>/dev/null || true)"
if [[ "$actual_deny" == "$expected_deny" && "$ask_default" == "$expected_ask" && "$rest_default" == "$expected_allow" ]]; then
  ok "test passed: committed personal deny is exactly the secret floor + #304 hook-skip / note deny + #530 MCP login tools + #642's find from / or home + github MCP + #341's unused MCP (84 with a plain home path, ordered); ask is exactly the whole 1Password and AWS CLIs, #334's reads of secret-bearing config files, and the work-discarding git and hook skips of #304 / #334 (77, ordered); allow is exactly mcp__pencil and the merged-branch cleanup script, and permissions holds nothing else (enforceAiSandbox off)"
else
  fail "test failed: committed personal permissions unexpected (allow and the rest=$rest_default ask=$ask_default); deny was:"
  printf '%s\n' "$actual_deny" >&2
  status=1
fi

# 4b) ALL four human-legit gate matchers must be absent from the committed render
#     (enforceAiSandbox off): main/master push and both .env read paths ride on
#     enforceAiSandbox, so none appear until it is flipped (the tier split).
if grep -Fq '"Bash(git push * main)"' "$off_file" \
  || grep -Fq '"Bash(git push * master)"' "$off_file" \
  || grep -Fq '"Bash(cat *.env*)"' "$off_file" \
  || grep -Fq '"Read(//**/.env*)"' "$off_file"; then
  fail "test failed: a human-legit gate matcher leaked into committed render with enforceAiSandbox off"
  status=1
else
  ok "test passed: all human-legit gate matchers (main/master push, .env reads) absent until enforceAiSandbox (committed render)"
fi

# 4c) What the committed rules decide for real git commands (#304): the
#     work-discarding forms ask (an option counts as a word of its own, so a
#     branch name merely containing -f / -D does not; representative short
#     bundles such as -uf / -df / -qf do), a hook skip denies where argument
#     data cannot be (right after `git commit` / `git push`) and asks anywhere
#     else (global options, later or last words, or a quoted mention — Codex
#     review R1 / R2, PR #326), and everyday git (plain commit /
#     push, --force-with-lease, branch switching and creation, -d of a
#     merged branch, soft resets) is left to the harness. The rules
#     are evaluated the way Claude Code documents Bash rule matching
#     (code.claude.com/docs/en/permissions, "Wildcard patterns"): `*` stands
#     for any text, spaces included, everything else is literal, a trailing
#     " *" that is the rule's only wildcard also matches the bare command, and
#     deny is checked before ask. A body ending in `:*` is the legacy prefix
#     form instead (the command is the prefix or starts with it plus a
#     space, runs of spaces / tabs in both read as one space), where a `*`
#     inside the prefix stays literal — read from Claude Code 2.1.293 (#334),
#     and the reason a rule may not mix the two (4e).
#     This pins the rule TEXT against that reading; it does not prove the
#     harness — the matchers stay steering. A commit message with a
#     rule's word on its own ("add clean support") may ask too; no case pins
#     that.
# claude_rule_regex BODY — sets claude_rule_re to the anchored regex of a
# wildcard Bash rule body (inside Bash(...)). A body with a regex-special
# character other than `*`, `.`, `+` and `$` returns 2 instead of being
# guessed at.
claude_rule_regex() {
  local body="$1" re="" i c
  for ((i = 0; i < ${#body}; i++)); do
    c="${body:i:1}"
    case "$c" in
      '*') re+='.*' ;;
      '.' | '+' | '$') re+="\\$c" ;;
      '[' | ']' | '(' | ')' | '{' | '}' | '|' | '^' | '?' | '\') return 2 ;;
      *) re+="$c" ;;
    esac
  done
  claude_rule_re="^${re}\$"
}
# claude_rule_matches BODY CMD — whether a Bash rule body matches CMD
# (2 when claude_rule_regex cannot read it).
claude_rule_matches() {
  local body="$1" cmd="$2" prefix
  if [[ "$body" =~ $claude_legacy_re ]]; then
    prefix="${BASH_REMATCH[1]//$'\t'/ }"
    while [[ "$prefix" == *"  "* ]]; do prefix="${prefix//  / }"; done
    cmd="${cmd//$'\t'/ }"
    while [[ "$cmd" == *"  "* ]]; do cmd="${cmd//  / }"; done
    [[ "$cmd" == "$prefix" || "$cmd" == "$prefix "* ]]
    return
  fi
  if [[ "$body" == *" *" && "${body%" *"}" != *"*"* && "$cmd" == "${body%" *"}" ]]; then
    return 0
  fi
  claude_rule_regex "$body" || return 2
  [[ "$cmd" =~ $claude_rule_re ]]
}
# The committed deny then ask Bash rules, read once: the kind, the body and
# its regex (empty for a legacy `:*` body, which claude_rule_matches reads;
# "unsupported" when claude_rule_regex cannot read it — reported only when a
# command reaches the rule, as before).
claude_legacy_re='^(.+):\*$'
claude_bash_kinds=()
claude_bash_bodies=()
claude_bash_res=()
for kind in deny ask; do
  while IFS= read -r rule; do
    [[ "$rule" == 'Bash('*')' ]] || continue
    rule="${rule#Bash(}"
    rule="${rule%)}"
    claude_rule_re=""
    if ! [[ "$rule" =~ $claude_legacy_re ]]; then
      claude_rule_regex "$rule" || claude_rule_re=unsupported
    fi
    claude_bash_kinds+=("$kind")
    claude_bash_bodies+=("$rule")
    claude_bash_res+=("$claude_rule_re")
  done < <(yq -p json -o yaml ".permissions.${kind}[]" "$off_file")
done
# claude_decision CMD — deny / ask / none for CMD under the committed rules.
claude_decision() {
  local i body re
  for ((i = 0; i < ${#claude_bash_bodies[@]}; i++)); do
    body="${claude_bash_bodies[i]}"
    re="${claude_bash_res[i]}"
    if [[ -z "$re" ]]; then
      claude_rule_matches "$body" "$1" || continue
    elif [[ "$body" == *" *" && "${body%" *"}" != *"*"* && "$1" == "${body%" *"}" ]]; then
      :
    elif [[ "$re" == unsupported ]]; then
      printf 'unsupported:%s\n' "$body"
      return 0
    elif ! [[ "$1" =~ $re ]]; then
      continue
    fi
    printf '%s\n' "${claude_bash_kinds[i]}"
    return 0
  done
  printf 'none\n'
}
decision_misses=""
while IFS='|' read -r want cmd; do
  [[ -n "$want" ]] || continue
  got="$(claude_decision "$cmd")"
  [[ "$got" == "$want" ]] || decision_misses+="  $cmd -> $got (expected $want)"$'\n'
done <<'CASES'
ask|git reset --hard
ask|git reset --hard HEAD~1
ask|git reset HEAD~1 --hard
ask|git -C /tmp/x reset --hard
ask|git clean -fd
ask|git clean -fdx
ask|git clean -f
ask|git -C /tmp/x clean -fd
ask|git checkout -- a.txt
ask|git checkout HEAD -- a.txt
ask|git checkout .
ask|git checkout HEAD~1 .
ask|git -C /tmp/x checkout -- a.txt
ask|git checkout -f main
ask|git checkout main -f
ask|git checkout --force main
ask|git switch --discard-changes main
ask|git switch -f main
ask|git switch main --force
ask|git restore a.txt
ask|git restore --staged --worktree a.txt
ask|git -C /tmp/x restore .
ask|git push --force
ask|git push -f
ask|git push origin main --force
ask|git push origin -f main
ask|git push origin +main
ask|git push +main
ask|git -C /tmp/x push --force origin main
ask|git branch -D feat
ask|git branch --delete --force feat
ask|git branch -d -f feat
ask|git -C /tmp/x branch -D feat
ask|git push --mirror origin
ask|git push origin --delete feat
ask|git push -d origin feat
ask|git push origin :feat
ask|git branch -M main
ask|git stash drop
ask|git stash drop stash@{0}
ask|git stash clear
ask|git worktree remove --force ../wt
ask|git worktree remove -f ../wt
ask|git -C /tmp/x stash clear
ask|git push -uf origin main
ask|git push -fu
ask|git branch -df topic
ask|git checkout -qf main
ask|git switch -qf main
deny|git commit --no-verify -m x
deny|git commit --no-verify
deny|git push --no-verify
deny|git push --no-verify origin main
deny|git commit -n
deny|git commit -n -m x
ask|git commit -m x --no-verify
ask|git push origin main --no-verify
ask|git merge topic --no-verify
ask|git commit -m x -n
ask|git grep -e --no-verify
ask|git commit -m -n
ask|git -C /tmp/x commit --no-verify -m x
ask|git merge --no-verify topic
ask|git commit --amend --no-verify -m x
ask|git -C /tmp/x commit -n -m x
ask|git commit -a -n -m x
ask|git commit -nm x
ask|git commit -an -m x
ask|git log --grep=--no-verify
ask|git commit -m "document --no-verify"
ask|git commit -m "document -n option"
none|git status
none|git commit -m x
none|git commit -m "tidy cleanup"
none|git commit -m "checkouts restored"
none|git commit --amend --no-edit
none|git commit -am x
none|git push
none|git push origin main
none|git push -u origin feat/x-fix
none|git push --force-with-lease
none|git push --force-with-lease origin feat
none|git push --follow-tags
none|git push --force-with-lease origin feature-f
none|git branch -d feature-Draft
none|git checkout -b feat/conf
none|git checkout main
none|git checkout -b feat/foo-fix
none|git checkout -
none|git switch main
none|git switch -c feat/x
none|git branch -d merged
none|git branch feat-foo
none|git reset HEAD~1
none|git reset --soft HEAD~1
none|git log --oneline
none|git diff
none|git add -A
none|git fetch
none|git pull --ff-only
none|git rebase main
none|git stash
none|git stash pop
none|git stash list
none|git worktree add ../wt feat
none|git worktree remove ../wt
none|git worktree add --force ../wt main
none|git worktree add -f ../wt main
none|git branch -m old new
none|git push origin main:main
none|git -C /tmp/x status
none|~/.claude/agent-tools/scripts/personal-merged-branch-cleanup --remote feat/x
CASES
if [[ -z "$decision_misses" ]]; then
  ok "test passed: the committed rules ask for work-discarding git, deny hook skips right after commit / push and ask elsewhere, and leave everyday git alone (per the documented matching)"
else
  fail "test failed: committed rules decide git commands unexpectedly:"
  printf '%s' "$decision_misses" >&2
  status=1
fi

# 4c-gh) The gh forms that print the token deny, `gh auth git-credential`
#     (#744) among them, and an everyday gh command is left alone. git calls
#     the credential helper itself; no Bash rule sees that.
gh_misses=""
while IFS='|' read -r want cmd; do
  [[ -n "$want" ]] || continue
  got="$(claude_decision "$cmd")"
  [[ "$got" == "$want" ]] || gh_misses+="  $cmd -> $got (expected $want)"$'\n'
done <<'CASES'
deny|gh auth git-credential
deny|gh auth git-credential get
deny|gh auth token
deny|gh auth token --hostname github.com
deny|gh auth status --show-token
deny|gh auth status -t
deny|gh auth status -at
deny|gh --hostname github.com auth git-credential get
none|gh auth status
none|gh pr view 1
CASES
if [[ -z "$gh_misses" ]]; then
  ok "test passed: the committed rules deny the listed gh forms that print the token (git-credential too) and leave gh auth status and gh pr alone"
else
  fail "test failed: committed rules decide gh commands unexpectedly:"
  printf '%s' "$gh_misses" >&2
  status=1
fi

# 4c-aws) What the committed rules decide for the AWS CLI and ~/.aws (#639),
#     read the same way: printing credentials denies, with global options
#     before the first word or between the two (the AWS CLI takes them
#     anywhere), and so does cat of a file under ~/.aws, with options
#     (`-n`, `--`) or other files before it too (Codex review, PR #640);
#     every other aws command asks (sts assume-role included), whatever
#     the profile; a look-alike program or path is left alone. Intended
#     over-match: the `*` spans spaces, so a command that only names
#     export-credentials / get-role-credentials as a value (`aws configure
#     list --profile export-credentials`, `aws sso login --profile
#     get-role-credentials`) is denied as well, on the safe side.
aws_misses=""
while IFS='|' read -r want cmd; do
  [[ -n "$want" ]] || continue
  got="$(claude_decision "$cmd")"
  [[ "$got" == "$want" ]] || aws_misses+="  $cmd -> $got (expected $want)"$'\n'
done <<'CASES'
deny|aws configure export-credentials
deny|aws configure export-credentials --profile example --format env
deny|aws --profile example configure export-credentials
deny|aws --profile=example --region us-east-1 configure export-credentials --format process
deny|aws configure --profile example export-credentials
deny|aws sso get-role-credentials --role-name example
deny|aws --profile example sso get-role-credentials --role-name example
deny|cat ~/.aws/credentials
deny|cat ~/.aws/sso/cache/example.json
deny|cat -n ~/.aws/credentials
deny|cat -- ~/.aws/credentials
deny|cat README.md ~/.aws/credentials
deny|aws configure list --profile export-credentials
deny|aws sso login --profile get-role-credentials
ask|aws
ask|aws sts get-caller-identity
ask|aws sts assume-role --role-arn example --role-session-name example
ask|aws sso login --profile example
ask|aws configure list
ask|aws configure get region
ask|aws s3 ls
ask|aws --profile example s3 ls
none|awsx s3 ls
none|cat ~/.awsrc
none|cat ~/.awsx/config
none|cat README.md
CASES
if [[ -z "$aws_misses" ]]; then
  ok "test passed: the committed rules deny the AWS credential display (options before or between the words too) and cat under ~/.aws (options or other files before the path too), ask for every other aws command, and leave look-alikes alone; the over-match on a value named export-credentials / get-role-credentials is deny (per the documented matching)"
else
  fail "test failed: committed rules decide aws commands unexpectedly:"
  printf '%s' "$aws_misses" >&2
  status=1
fi

# 4c-ssh) What the committed rules decide for cat under ~/.ssh (#641), read
#     the same way: deny with nothing, options (`-n`, `--`) or other files
#     before the path, as under ~/.aws above; a look-alike path is left
#     alone.
ssh_misses=""
while IFS='|' read -r want cmd; do
  [[ -n "$want" ]] || continue
  got="$(claude_decision "$cmd")"
  [[ "$got" == "$want" ]] || ssh_misses+="  $cmd -> $got (expected $want)"$'\n'
done <<'CASES'
deny|cat ~/.ssh/id_ed25519
deny|cat -n ~/.ssh/id_ed25519
deny|cat -- ~/.ssh/id_ed25519
deny|cat README.md ~/.ssh/id_ed25519
none|cat ~/.sshrc
none|cat ~/.sshx/config
none|cat README.md
CASES
if [[ -z "$ssh_misses" ]]; then
  ok "test passed: the committed rules deny cat under ~/.ssh (options or other files before the path too) and leave look-alikes alone"
else
  fail "test failed: committed rules decide cat under ~/.ssh unexpectedly:"
  printf '%s' "$ssh_misses" >&2
  status=1
fi

# 4c-find) What the committed rules decide for find (#642), read the same
#     way: deny when it starts from / or the home directory, leave a find
#     from any narrower directory and look-alikes alone. Only the rule text
#     is read here. Claude Code 2.1.332 was also seen to deny the same
#     command behind cd, a pipe, $(...) and the like, as /usr/bin/find and
#     with the start point quoted (docs/claude-settings.md); this reading
#     does not split commands or drop quotes, so those forms are not pinned.
#     <home> stands for the home chezmoi rendered for (find_home above); a
#     home that is not plain gets no rule of its own (the pin above), so its
#     absolute path is expected to pass.
#     The last group is what the rules do not reach.
find_misses=""
while IFS='|' read -r want cmd; do
  [[ -n "$want" ]] || continue
  if [[ "$cmd" == *'<home>'* ]]; then
    cmd="${cmd//<home>/$find_home}"
    [[ "$find_home_plain" == yes ]] || want=none
  fi
  got="$(claude_decision "$cmd")"
  [[ "$got" == "$want" ]] || find_misses+="  $cmd -> $got (expected $want)"$'\n'
done <<'CASES'
deny|find /
deny|find / -maxdepth 6 -type d -name undici
deny|find / -path /System -prune -o -name x -print
deny|find / /opt -name x
deny|find ~
deny|find ~ -maxdepth 4 -type d -name x
deny|find ~/
deny|find ~/ -name x
deny|find $HOME
deny|find $HOME -maxdepth 2 -type f
deny|find <home>
deny|find <home> -maxdepth 4 -name x -path *agent-tools*
deny|find <home>/
deny|find <home>/ -name x
none|find .
none|find . -name x
none|find src -name x
none|find /opt -name x
none|find /private/tmp/x -name y
none|find ~/src -name x
none|find ~/.claude -name x
none|find $HOME/src -name x
none|find <home>/.claude -name x
none|find <home>/src -name x
none|find <home>x -name x
none|find $HOMEX -name x
none|find ~other -name x
none|findx / -name y
none|find -L / -name x
none|find . / -name x
none|find ${HOME} -name x
none|find /Users -name x
CASES
if [[ -z "$find_misses" ]]; then
  ok "test passed: the committed rules deny find from / or the home directory (also by its absolute path when plain) and leave find from a narrower directory and look-alikes alone"
else
  fail "test failed: committed rules decide find unexpectedly:"
  printf '%s' "$find_misses" >&2
  status=1
fi

# 4c-allow) The one Bash rule in allow (#505, agent-tools#640), read the same
#     way. Ask comes before allow, so the deny / ask rules must leave the
#     script's own invocation alone (the last case above). The rule itself
#     must reach the deployed path only, up to a word boundary: not a longer
#     file name, not another copy of the script, and not the git forms it
#     replaces, which stay ask (cases above). Compound commands are outside
#     this reading: Claude Code splits them first and each part has to be
#     allowed (code.claude.com/docs/en/permissions, "Compound commands").
allow_bash_body=""
while IFS= read -r rule; do
  [[ "$rule" == 'Bash('*')' ]] || continue
  allow_bash_body="${rule#Bash(}"
  allow_bash_body="${allow_bash_body%)}"
done < <(yq -p json -o yaml '.permissions.allow[]' "$off_file")
allow_misses=""
while IFS='|' read -r want cmd; do
  [[ -n "$want" ]] || continue
  got=no
  claude_rule_matches "$allow_bash_body" "$cmd" && got=yes
  [[ "$got" == "$want" ]] || allow_misses+="  Bash($allow_bash_body) vs '$cmd' -> $got (expected $want)"$'\n'
done <<'CASES'
yes|~/.claude/agent-tools/scripts/personal-merged-branch-cleanup feat/x
yes|~/.claude/agent-tools/scripts/personal-merged-branch-cleanup --remote --dry-run feat/x
yes|~/.claude/agent-tools/scripts/personal-merged-branch-cleanup
no|~/.claude/agent-tools/scripts/personal-merged-branch-cleanup-other feat/x
no|~/.claude/agent-tools/scripts/personal-merged-branch-cleanupx feat/x
no|./personal-merged-branch-cleanup feat/x
no|/tmp/x/.claude/agent-tools/scripts/personal-merged-branch-cleanup feat/x
no|git branch -D feat/x
no|git push origin --delete feat/x
CASES
if [[ -n "$allow_bash_body" && -z "$allow_misses" ]]; then
  ok "test passed: the allow rule reaches only the deployed merged-branch cleanup script, up to a word boundary (not a longer name, another copy, or the git forms it replaces)"
else
  fail "test failed: the allow rule decides commands unexpectedly (body='$allow_bash_body'):"
  printf '%s' "$allow_misses" >&2
  status=1
fi

# 4d) What the committed Read rules decide for real paths (#334, Codex review
#     R2, PR #338), per the documented path rules: `~/path` is from the home
#     directory, a trailing `/**` covers everything under it, a `*` at the
#     end of a file name stands for the rest of that name (gitignore
#     patterns: it does not cross a `/`), and deny is checked before ask.
#     Only those shapes are evaluated; any other Read rule fails the test
#     instead of being guessed at. A made-up home keeps the real one out of
#     it.
claude_read_home="/fixture-home"
# The committed deny then ask Read rules, read once (kind and body).
claude_read_kinds=()
claude_read_bodies=()
for kind in deny ask; do
  while IFS= read -r rule; do
    [[ "$rule" == 'Read('*')' ]] || continue
    body="${rule#Read(}"
    claude_read_kinds+=("$kind")
    claude_read_bodies+=("${body%)}")
  done < <(yq -p json -o yaml ".permissions.${kind}[]" "$off_file")
done
# claude_read_decision PATH -> deny / ask / none under the committed Read rules.
claude_read_decision() {
  local i body base rest
  for ((i = 0; i < ${#claude_read_bodies[@]}; i++)); do
    body="${claude_read_bodies[i]}"
    # Only `~/<path>`, `~/<path>/**` and `~/<path>*` (no other wildcard) are
    # evaluated.
    rest="${body%/\*\*}"
    [[ "$rest" != "$body" ]] || rest="${body%\*}"
    if [[ "$body" != \~/* || "$rest" == *"*"* || "$rest" == */ ]]; then
      printf 'unsupported:%s\n' "$body"
      return 0
    fi
    base="$claude_read_home/${body#\~/}"
    if [[ "$body" == *"/**" ]]; then
      base="${base%/\*\*}"
      [[ "$1" == "$base"/* ]] && { printf '%s\n' "${claude_read_kinds[i]}"; return 0; }
    elif [[ "$body" == *"*" ]]; then
      base="${base%\*}"
      if [[ "$1" == "$base"* && "${1#"$base"}" != */* ]]; then
        printf '%s\n' "${claude_read_kinds[i]}"
        return 0
      fi
    elif [[ "$1" == "$base" ]]; then
      printf '%s\n' "${claude_read_kinds[i]}"
      return 0
    fi
  done
  printf 'none\n'
}
read_misses=""
while IFS='|' read -r want path; do
  [[ -n "$want" ]] || continue
  got="$(claude_read_decision "$path")"
  [[ "$got" == "$want" ]] || read_misses+="  $path -> $got (expected $want)"$'\n'
done <<CASES
ask|$claude_read_home/.codex/config.toml
ask|$claude_read_home/.zshrc.local
ask|$claude_read_home/.zprofile.local
ask|$claude_read_home/.config/opencode/opencode.local.json
ask|$claude_read_home/.codex/config.toml.bak
ask|$claude_read_home/.codex/config.toml.bak-example
none|$claude_read_home/.codex/config.json
none|$claude_read_home/src/repo/.codex/config.toml
none|$claude_read_home/.zshrc
none|$claude_read_home/.config/opencode/opencode.json
none|$claude_read_home/src/repo/.zshrc.local
none|$claude_read_home/.zprofile
none|$claude_read_home/src/repo/.zprofile.local
deny|$claude_read_home/.ssh/id_ed25519
deny|$claude_read_home/.codex/auth.json
deny|$claude_read_home/.config/gh/hosts.yml
deny|$claude_read_home/.netrc
deny|$claude_read_home/.aws/sso/cache/example.json
CASES
if [[ -z "$read_misses" ]]; then
  ok "test passed: the committed Read rules ask for the secret-bearing config files, deny the credential stores, and leave look-alikes alone (per the documented path rules)"
else
  fail "test failed: committed Read rules decide paths unexpectedly:"
  printf '%s' "$read_misses" >&2
  status=1
fi

# 4e) No Bash rule mixes `*` with the trailing `:*` (#334): Claude Code reads
#     such a body as the legacy prefix form with the `*` kept literal, so the
#     rule never matches a real command (`git *push* :*` was one, PR #338).
#     Both renders, every list.
dead_rules=""
legacy_tab=$'\t'
for rendered in "$off_file" "$on_file"; do
  while IFS= read -r rule; do
    [[ "$rule" == 'Bash('*':*)' ]] || continue
    body="${rule#Bash(}"
    body="${body%:\*)}"
    [[ "$body" == *'*'* ]] && dead_rules+="  $rule"$'\n'
  done < <(yq -p json -o yaml '(.permissions.deny // []) + (.permissions.ask // []) + (.permissions.allow // []) | .[]' "$rendered")
done
if [[ -z "$dead_rules" ]]; then
  ok "test passed: no Bash rule mixes * with the trailing :* (Claude Code would keep that * literal and never match)"
else
  fail "test failed: Bash rules that mix * with the trailing :* never match in Claude Code:"
  printf '%s' "$dead_rules" >&2
  status=1
fi
# The emulator's own legacy-prefix reading (no committed rule uses the form,
# so the decision cases above cannot pin it; Codex review R1, PR #339).
legacy_misses=""
while IFS='|' read -r want body cmd; do
  [[ -n "$want" ]] || continue
  got=no
  claude_rule_matches "$body" "$cmd" && got=yes
  [[ "$got" == "$want" ]] || legacy_misses+="  Bash($body) vs '$cmd' -> $got (expected $want)"$'\n'
done <<CASES
yes|git push:*|git push
yes|git push:*|git push origin main
yes|git push:*|git  push origin main
yes|gh${legacy_tab}pr merge:*|gh pr merge 12
yes|gh  pr merge:*|gh pr${legacy_tab}merge
no|git push:*|git pushx
no|git push:*|git -C x push
no|git *push* :*|git push origin :feat
no|git *push* :*|git push
CASES
if [[ -z "$legacy_misses" ]]; then
  ok "test passed: the emulator reads the legacy :* prefix the way Claude Code does (prefix or prefix + space, whitespace runs as one, * literal)"
else
  fail "test failed: the emulator's legacy :* prefix reading drifted:"
  printf '%s' "$legacy_misses" >&2
  status=1
fi

# 5) enforceAiSandbox=true: the human-legit write gate is ADDED on top of the
#    unconditional floor (on_file from section 2). main push + .env read become
#    deny; release and branch-protection need approval (ask). The floor entries
#    (ssh / env reads) are present regardless. Context-gated writes (merge/PR/
#    comment/label/push ai/*) are intentionally NOT here (Phase 2 hook).
#    Pinned as the EXACT ordered arrays (the unconditional floor of section 4
#    followed by the gated entries), so losing a floor entry or the 1Password
#    ask in this state is caught too, not only in the committed render.
expected_deny_on="$expected_deny"$'\nBash(cat *.env*)\nRead(//**/.env*)\nBash(git push * main)\nBash(git push * master)'
expected_ask_on="$expected_ask"$'\nBash(gh release create *)\nBash(gh release delete *)\nBash(gh release edit *)\nBash(gh api *protection*)\nBash(gh api *rulesets*)'
actual_deny_on="$(yq -p json -o yaml '.permissions.deny[]' "$on_file")"
actual_ask_on="$(yq -p json -o yaml '.permissions.ask[]' "$on_file" 2>/dev/null || true)"
actual_rest_on="$(yq -p json -o json -I0 '.permissions | del(.deny, .ask)' "$on_file" 2>/dev/null || true)"
if [[ "$actual_deny_on" == "$expected_deny_on" && "$actual_ask_on" == "$expected_ask_on" && "$actual_rest_on" == "$expected_allow" ]]; then
  ok "test passed: enforceAiSandbox=true is exactly the secret floor + github MCP + human-legit gate (main/master push, .env read) as deny, and the whole 1Password and AWS CLIs + release/protection as ask (ordered), and allow is exactly mcp__pencil and the merged-branch cleanup script"
else
  fail "test failed: enforceAiSandbox=true permissions unexpected; deny / ask / allow and the rest were:"
  printf '%s\n' "$actual_deny_on" "---" "$actual_ask_on" "---" "$actual_rest_on" >&2
  status=1
fi
# merge/PR/comment/label must NOT be statically gated in Phase 1 (left to the hook).
if grep -Fq 'gh pr merge' "$on_file" || grep -Fq 'gh pr create' "$on_file" || grep -Fq 'gh label create' "$on_file"; then
  fail "test failed: context-gated writes are statically gated (should be deferred to the Phase 2 hook)"
  status=1
else
  ok "test passed: context-gated writes (merge/PR/comment/label) are not statically gated"
fi

# 6) gateGitHubMcp=false: the gate adds exactly the github MCP deny, so the
#    render is the committed one (gateGitHubMcp is ON for personal; 4 pins
#    mcp__github in place) minus that one entry, still valid JSON. The true
#    direction is the committed render itself (4 / 5 / 6c); flipping true was
#    a no-op (#332).
#    Validity is checked first in its own branch: a command substitution in
#    a plain assignment would abort the suite under set -e on invalid JSON,
#    and yq prints the first document before failing on trailing garbage, so
#    a `|| true` would let the comparison pass on it.
render_flip mcp-off gateGitHubMcp=false
mcp_file="$flip_file"
if ! yq -p json -o yaml '.' "$mcp_file" >/dev/null 2>&1; then
  fail "test failed: gateGitHubMcp=false settings.json is not valid JSON"
  status=1
elif [[ "$(yq -p json -o json '.' "$mcp_file")" == "$(yq -p json -o json 'del(.permissions.deny[] | select(. == "mcp__github"))' "$off_file")" ]] \
  && ! grep -Fq 'mcp__github' "$mcp_file"; then
  ok "test passed: gateGitHubMcp=false drops the github MCP deny and nothing else (valid JSON)"
else
  fail "test failed: gateGitHubMcp=false render is not the committed render minus the github MCP deny (mcp__github still denied or another change leaked)"
  status=1
fi

# 6b) gateGitHubMcp=false with enforceAiSandbox=true: the two capabilities
#     touch separate entries, so this render is exactly the sum of the two
#     separate differences: the enforceAiSandbox=true render (on_file, pinned
#     by 5) minus the github MCP deny (6). Compared as the whole JSON, so an
#     entry dropped or added only in this combination is caught too.
#     Validity is checked first in its own branch, for the reason given in 6.
render_flip mcp-off-sandbox-on gateGitHubMcp=false enforceAiSandbox=true
both_file="$flip_file"
if ! yq -p json -o yaml '.' "$both_file" >/dev/null 2>&1; then
  fail "test failed: gate off + sandbox on settings.json is not valid JSON"
  status=1
elif [[ "$(yq -p json -o json '.' "$both_file")" == "$(yq -p json -o json 'del(.permissions.deny[] | select(. == "mcp__github"))' "$on_file")" ]] \
  && ! grep -Fq 'mcp__github' "$both_file"; then
  ok "test passed: gate off + sandbox on is exactly the enforceAiSandbox=true render minus the github MCP deny (valid JSON, write gate kept)"
else
  fail "test failed: gate off + sandbox on is not the enforceAiSandbox=true render minus the github MCP deny (MCP deny kept, write gate lost, or another change leaked)"
  status=1
fi

# 6c) gateUnusedClaudeMcp=false (#341): the render is the committed one (4)
#     minus its 37 denies and nothing else, compared as the whole JSON (an
#     unrelated entry lost with the flip is caught too); validity first, as
#     in 6. The daily Notion writes are never denied either way.
render_flip unused-mcp-off gateUnusedClaudeMcp=false
unused_file="$flip_file"
if ! yq -p json -o yaml '.' "$unused_file" >/dev/null 2>&1; then
  fail "test failed: gateUnusedClaudeMcp=false settings.json is not valid JSON"
  status=1
elif [[ "$(yq -p json -o json '.' "$unused_file")" == "$(yq -p json -o json 'del(.permissions.deny[] | select(test("^mcp__(claude_ai_|plugin_Notion_notion__)")))' "$off_file")" ]] \
  && ! grep -Fq 'mcp__claude_ai_' "$unused_file" \
  && ! grep -Fq 'mcp__plugin_Notion_notion__' "$unused_file"; then
  ok "test passed: gateUnusedClaudeMcp=false drops its 37 denies and nothing else (valid JSON, github MCP deny kept)"
else
  fail "test failed: gateUnusedClaudeMcp=false render is not the committed render minus its 37 denies (one still renders or another change leaked)"
  status=1
fi
if grep -Fq 'notion-update-page"' "$off_file" || grep -Fq 'notion-create-pages"' "$off_file"; then
  fail "test failed: a daily Notion write (notion-update-page / notion-create-pages) is denied"
  status=1
else
  ok "test passed: the daily Notion writes (notion-update-page / notion-create-pages) are not denied"
fi

# 6d) What the committed deny decides for the Notion plugin's tools (#744),
#     read the way Claude Code documents MCP rules: `mcp__<server>` takes every
#     tool of the server, `*` stands for any text. The list is the plugin's
#     tools as a session saw them on 2026-12-23 (the write tools first, then
#     the ones that must stay), plus three names no server has yet, for the
#     verb globs. A tool added later is not in it: the sweep compares the
#     list, not this test.
notion_misses=""
notion_deny="$(yq -p json -o yaml '.permissions.deny[]' "$off_file" | grep '^mcp__')"
notion_decision() {
  local tool="mcp__plugin_Notion_notion__$1" rule
  while IFS= read -r rule; do
    # shellcheck disable=SC2254  # the rule's * is the pattern
    case "$tool" in
      $rule | "$rule"__*) printf 'deny'; return 0 ;;
    esac
  done <<< "$notion_deny"
  printf 'none'
}
while IFS='|' read -r want tools; do
  [[ -n "$want" ]] || continue
  for tool in $tools; do
    got="$(notion_decision "notion-$tool")"
    [[ "$got" == "$want" ]] || notion_misses+="  notion-$tool -> $got (expected $want)"$'\n'
  done
done <<'CASES'
deny|delete-pages delete-databases delete-comment restore-version restore-pages set-comment-reaction set-discussion-resolved
deny|delete-future-thing restore-future-thing set-future-thing
deny|update-comment update-page-favorites update-sidebar-tabs update-skill-settings create-suggested-edit resolve-suggested-edit
deny|create-meeting-note convert-to-meetings-database link-meeting-note-to-calendar-event
deny|calendar-create-events calendar-update-events calendar-cancel-events
deny|create-comment create-attachment create-database create-view update-view update-data-source create-folder update-folder
deny|convert-page-to-skill upload-skill spawn-session send-message-to-session stop-session move-pages duplicate-page create-file-upload
none|create-pages update-page
none|fetch search get-context get-async-task get-comments get-enabled-skills get-file-content get-file-download-urls get-groups
none|get-self get-setup-guide get-sidebar-tabs get-suggested-edit get-teams get-tool-access get-users get-version-changes
none|list-page-backlinks list-pages memory-search query-data-sources query-meeting-notes view-version
none|calendar-list-calendar-resources calendar-list-calendars calendar-list-contacts calendar-list-coworkers-events calendar-list-events
none|download-attachment download-skill complete-mcp-setup
CASES
if [[ -z "$notion_misses" ]]; then
  ok "test passed: the committed deny takes the Notion plugin's unused write tools (a new delete / restore / set tool too) and leaves the two daily writes and the read tools"
else
  fail "test failed: the committed deny decides Notion tools unexpectedly:"
  printf '%s' "$notion_misses" >&2
  status=1
fi

# 7) Bypass negative test. The static command-string matchers are steering, NOT
#    an enforcement boundary: equivalent read/exfil paths are deliberately not
#    covered. Assert their absence (in the max-deny enforceAiSandbox render) so
#    the limitation stays visible and nobody mistakes this for a boundary. If a
#    future change "covers" one of these, re-check the honest labeling first.
bypass_hit=0
for bypass in 'git fetch' 'gh api *contents' 'gh issue view' 'WebFetch'; do
  if grep -Fq "$bypass" "$on_file"; then
    fail "test failed: matcher unexpectedly covers '$bypass' — re-check honest labeling / update the bypass test"
    bypass_hit=1
    status=1
  fi
done
if [[ "$bypass_hit" -eq 0 ]]; then
  ok "test passed: known equivalent read/exfil paths are NOT covered (matchers are steering, not a boundary)"
fi

section "claude settings hook registration (#137 / #199 / #225 / #353 / #497 / #508 / #547)"

# 8a) Committed personal: enableGitHubIsolatedReader, enableQualityLoopHooks,
#     enableHerdrIntegration, enableToolCallRecordHook AND
#     enableJaReplyGuardHook are ON, so the managed settings.json registers
#     EXACTLY seven events:
#     PreToolUse / matcher Bash / one command hook -> personal-safe-gh-hook
#     (#137); PostToolUse / matcher Edit|Write / one command hook ->
#     personal-fast-edit-check and a matcher-less Stop / one command hook ->
#     personal-changed-scope-qa (#199; Stop takes no matcher in Claude Code);
#     SessionStart / matcher "^(startup|resume|clear|compact|fork)$" / one command hook in
#     the exact shape herdr's installer emits — `bash
#     '<home>/.claude/hooks/herdr-agent-state.sh' session`, timeout 10 (#225;
#     since herdr 0.9.3 / integration v10 the installer compares the WHOLE
#     entry with its canonical one and replaces a legacy "*" entry, so any
#     deviation — the matcher included — makes `herdr integration install
#     claude` rewrite the managed registration; #274).
#     #353 (agent-tools#454) appends personal-tool-call-record-hook as the
#     SECOND entry of PreToolUse / PostToolUse (matcher "*") and SessionStart
#     (no matcher), and adds PostToolUseFailure / PermissionDenied (matcher
#     "*"), and #505 (agent-tools#639) PermissionRequest (matcher "*")
#     — every record entry "async": true, timeout 10 — so the three
#     pre-existing entries stay at index 0, byte-identical (8e pins that).
#     #497 (agent-tools#588) appends personal-ja-reply-guard as the SECOND
#     entry of Stop (no matcher, timeout 10, no async: it must be able to
#     stop the turn), after scope-qa at index 0.
#     Every agent-tools body is the agent-tools-deployed absolute path
#     (agent-tools#146 stable-path contract). Pinned as the WHOLE hooks
#     object (key-sorted; entry order kept), not just "a hooks key exists":
#     this is security / gate wiring, so a swapped matcher, an extra event or
#     entry, or a key added to an entry (an "async" on safe-gh would take its
#     steer out of the pre-call path; a "timeout" on it is Codex-only) must
#     fail the test (#129 lesson).
#     enableBridgeOneHook (#508) is pinned in 8g and
#     enableInstructionUpdateNoticeHook (#547) in 8j; the shape above is the
#     one with both OFF. The committed values may be either (#510 turned the
#     Bridge hook on for personal, #547 the notice), so the matrix below
#     renders both OFF explicitly (hook_base) and the committed render must be
#     hook_base plus exactly the entries the committed profile turns on.
expected_hook_cmd="$(shell_word "$HOME/.claude/agent-tools/scripts/personal-safe-gh-hook")"
expected_edit_cmd="$(shell_word "$HOME/.claude/agent-tools/scripts/personal-fast-edit-check")"
expected_stop_cmd="$(shell_word "$HOME/.claude/agent-tools/scripts/personal-changed-scope-qa")"
expected_session_cmd="bash $(shell_single_quote "$HOME/.claude/hooks/herdr-agent-state.sh") session"
expected_record_cmd="$(shell_word "$HOME/.claude/agent-tools/scripts/personal-tool-call-record-hook")"
expected_ja_cmd="$(shell_word "$HOME/.claude/agent-tools/scripts/personal-ja-reply-guard")"
expected_hooks="$(jq -n -S --arg gh "$expected_hook_cmd" --arg edit "$expected_edit_cmd" \
  --arg stop "$expected_stop_cmd" --arg session "$expected_session_cmd" \
  --arg record "$expected_record_cmd" --arg ja "$expected_ja_cmd" '
  def hook($cmd): {type: "command", command: $cmd};
  def record: {hooks: [hook($record) + {async: true, timeout: 10}]};
  {
    PreToolUse: [{matcher: "Bash", hooks: [hook($gh)]}, record + {matcher: "*"}],
    PostToolUse: [{matcher: "Edit|Write", hooks: [hook($edit)]}, record + {matcher: "*"}],
    Stop: [{hooks: [hook($stop)]}, {hooks: [hook($ja) + {timeout: 10}]}],
    SessionStart: [{matcher: "^(startup|resume|clear|compact|fork)$",
      hooks: [hook($session) + {timeout: 10}]}, record],
    PostToolUseFailure: [record + {matcher: "*"}],
    PermissionDenied: [record + {matcher: "*"}],
    PermissionRequest: [record + {matcher: "*"}]
  }')"
expected_bridge_bin="$HOME/.local/share/bridge-one/hook/current/bin"
expected_bridge_cmd="exec $(shell_single_quote "$expected_bridge_bin/permission-request") 2>/dev/null"
# with_bridge — the hooks object on stdin plus Bridge One's entries, each the
# last of its event (#508, #740, #779).
with_bridge() {
  jq -S --arg ask "$expected_bridge_cmd" \
    --arg touch "exec $(shell_single_quote "$expected_bridge_bin/touch") >/dev/null 2>&1" \
    --arg ended "exec $(shell_single_quote "$expected_bridge_bin/tool-end") >/dev/null 2>&1" '
    def async($cmd): {hooks: [{type: "command", command: $cmd, async: true, timeout: 10}]};
    reduce ("SessionStart", "UserPromptSubmit", "PreToolUse", "CwdChanged", "InstructionsLoaded") as $e (.; .[$e] += [async($touch)])
    | reduce ("PostToolUse", "PostToolUseFailure") as $e (.; .[$e] += [async($ended) + {matcher: "AskUserQuestion|Bash"}])
    | .PermissionRequest += [{matcher: "*", hooks: [{type: "command", command: $ask, timeout: 600}]}]'
}
expected_notice_cmd="$(shell_word "$HOME/.claude/agent-tools/scripts/personal-instruction-update-notice")"
expected_notice_entry="$(jq -n -S --arg cmd "$expected_notice_cmd" '{hooks: [{type: "command", command: $cmd, timeout: 10}]}')"
committed_bridge="$(yq '.profiles.personal.capabilities.enableBridgeOneHook' "$DOTFILES_ROOT/.chezmoidata/profiles.yaml" 2>/dev/null)" || committed_bridge=""
case "$committed_bridge" in
  true | false) ;;
  *)
    fail "test failed: the committed personal enableBridgeOneHook is neither true nor false ('$committed_bridge')"
    exit 1
    ;;
esac
committed_notice="$(yq '.profiles.personal.capabilities.enableInstructionUpdateNoticeHook' "$DOTFILES_ROOT/.chezmoidata/profiles.yaml" 2>/dev/null)" || committed_notice=""
case "$committed_notice" in
  true) expected_committed_hooks="$(jq -S --argjson e "$expected_notice_entry" '.SessionStart += [$e] | .UserPromptSubmit = [$e]' <<< "$expected_hooks")" ;;
  false) expected_committed_hooks="$expected_hooks" ;;
  *)
    fail "test failed: the committed personal enableInstructionUpdateNoticeHook is neither true nor false ('$committed_notice')"
    exit 1
    ;;
esac
[[ "$committed_bridge" == false ]] || expected_committed_hooks="$(with_bridge <<< "$expected_committed_hooks")"
render_flip hook-base enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
hook_base_file="$flip_file"
render_flip bridge-on enableBridgeOneHook=true enableInstructionUpdateNoticeHook=false
bridge_on_file="$flip_file"
render_flip committed-twin enableBridgeOneHook="$committed_bridge" enableInstructionUpdateNoticeHook="$committed_notice"
committed_twin="$flip_file"
base_hooks="$(jq -S '.hooks' "$hook_base_file" 2>/dev/null)" || base_hooks=""
if [[ -n "$base_hooks" && "$base_hooks" == "$expected_hooks" ]]; then
  ok "test passed: personal with enableBridgeOneHook and enableInstructionUpdateNoticeHook off registers exactly the pinned hooks object (seven events; safe-gh / fast-edit-check / scope-qa / herdr first, the record hook second or alone, async + timeout 10; the ja guard second in Stop, timeout 10; absolute paths; no other key)"
else
  fail "test failed: hook registration (enableBridgeOneHook and enableInstructionUpdateNoticeHook off) differs from the pinned hooks object (diff on stderr: expected, then rendered)"
  diff <(printf '%s\n' "$expected_hooks") <(printf '%s\n' "$base_hooks") >&2 || true
  status=1
fi
actual_hooks="$(jq -S '.hooks' "$off_file" 2>/dev/null)" || actual_hooks=""
if [[ -n "$actual_hooks" && "$actual_hooks" == "$expected_committed_hooks" ]]; then
  ok "test passed: committed personal (enableBridgeOneHook=$committed_bridge, enableInstructionUpdateNoticeHook=$committed_notice) registers exactly the pinned hooks object"
else
  fail "test failed: committed hook registration (enableBridgeOneHook=$committed_bridge, enableInstructionUpdateNoticeHook=$committed_notice) differs from the pinned hooks object (diff on stderr: expected, then rendered)"
  diff <(printf '%s\n' "$expected_committed_hooks") <(printf '%s\n' "$actual_hooks") >&2 || true
  status=1
fi
# The committed render equals, as a whole and not only in its hooks, the
# render with both values set explicitly (normalized compare; 8i compares
# bytes).
committed_whole="$(jq -S '.' "$off_file" 2>/dev/null)" || committed_whole=""
if [[ -n "$committed_whole" && "$committed_whole" == "$(jq -S '.' "$committed_twin" 2>/dev/null)" ]]; then
  ok "test passed: the committed personal render equals the render with enableBridgeOneHook=$committed_bridge and enableInstructionUpdateNoticeHook=$committed_notice set explicitly"
else
  fail "test failed: the committed personal render differs from the render with enableBridgeOneHook=$committed_bridge and enableInstructionUpdateNoticeHook=$committed_notice set explicitly"
  status=1
fi

# 8b) Bootstrap order is safe: the throwaway render home has NO agent-tools
#     scripts, yet the apply succeeded and rendered the registration. The
#     registration is declarative — it must not depend on the body being
#     deployed. At runtime a missing body is fail-open (exit 127 is a
#     non-blocking hook error; only exit 2 blocks — Claude Code hook
#     semantics, verified 2026-06-25), and doctor reports the absent body.
off_home="$(dirname "$(dirname "$off_file")")"
if [[ ! -e "$off_home/.claude/agent-tools/scripts/personal-safe-gh-hook" \
  && ! -e "$off_home/.claude/agent-tools/scripts/personal-fast-edit-check" \
  && ! -e "$off_home/.claude/agent-tools/scripts/personal-changed-scope-qa" \
  && ! -e "$off_home/.claude/agent-tools/scripts/personal-tool-call-record-hook" \
  && ! -e "$off_home/.claude/agent-tools/scripts/personal-ja-reply-guard" \
  && ! -e "$off_home/.claude/agent-tools/scripts/personal-instruction-update-notice" \
  && ! -e "$off_home/.claude/hooks/herdr-agent-state.sh" ]]; then
  ok "test passed: registration renders without any hook body present (agent-tools sync / herdr integration install can come later; runtime is fail-open)"
else
  fail "test failed: throwaway render home unexpectedly contains a hook body (fixture assumption broken)"
  status=1
fi

# 8c) Each capability adds EXACTLY its own events and nothing else: deleting
#     that capability's events from the both-on render must equal the render
#     with only that capability flipped false (normalized JSON compare, so a
#     gate that leaked any other key/content — or dropped the other
#     capability's events — would fail; the same exact-set spirit as the deny
#     test, without a fixture that drifts). Since #353 three events hold two
#     entries, so "that capability's events" means its ENTRIES: the first
#     element of PreToolUse / PostToolUse / SessionStart belongs to the
#     pre-existing capability and the second to the record hook; since
#     #497 the second element of Stop belongs to the ja guard. All five
#     false (and enableBridgeOneHook, #508) -> no hooks key at all (an empty
#     "hooks": {} must never be emitted), and the all-off render is the
#     all-on render minus the whole hooks key. Here and in 8d every render
#     sets enableBridgeOneHook=false and enableInstructionUpdateNoticeHook=
#     false and the "on-render" is 8a's hook_base, so the matrix holds
#     whatever the committed values are (8g covers the Bridge One entry, 8j
#     the notice).
render_flip reader-off enableGitHubIsolatedReader=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
reader_off_file="$flip_file"
render_flip quality-off enableQualityLoopHooks=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
quality_off_file="$flip_file"
render_flip herdr-off enableHerdrIntegration=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
herdr_off_file="$flip_file"
render_flip record-off enableToolCallRecordHook=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
record_off_file="$flip_file"
render_flip ja-off enableJaReplyGuardHook=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
ja_off_file="$flip_file"
render_flip hooks-off enableGitHubIsolatedReader=false enableQualityLoopHooks=false \
  enableHerdrIntegration=false enableToolCallRecordHook=false enableJaReplyGuardHook=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
both_off_file="$flip_file"
hooks_off_src="$flip_src"
# check_hook_flip_off LABEL FILE EXPECTED_EVENTS DEL_FILTER
# The flipped-off render must keep exactly EXPECTED_EVENTS and equal the
# on-render with DEL_FILTER applied (that capability's entries removed).
check_hook_flip_off() {
  local label="$1" file="$2" expected_events="$3" del_filter="$4" events norm on_minus
  # A render without a hooks key makes yq fail; under pipefail that must
  # become a reported mismatch, not an abort of the whole suite.
  events="$(yq -p json -o json '.hooks | keys | sort' "$file" 2>/dev/null | tr -d ' \n')" || events=""
  # yq takes a stray leading comma that the hand-joined template could emit;
  # jq does not (test-lib.sh strict_json_object).
  if strict_json_object "$file"; then
    norm="$(yq -p json -o json '.' "$file" 2>/dev/null)"
  else
    norm=""
  fi
  on_minus="$(yq -p json -o json "$del_filter" "$hook_base_file")"
  if [[ "$events" == "$expected_events" && -n "$norm" && "$on_minus" == "$norm" ]]; then
    ok "test passed: $label keeps exactly $expected_events and differs from the on-render by exactly its own entries"
  else
    fail "test failed: $label render is not the on-render minus its own entries (events=$events; gate leaked another change, dropped another capability's entry, or invalid JSON)"
    status=1
  fi
}
check_hook_flip_off "enableGitHubIsolatedReader=false" "$reader_off_file" \
  '["PermissionDenied","PermissionRequest","PostToolUse","PostToolUseFailure","PreToolUse","SessionStart","Stop"]' \
  'del(.hooks.PreToolUse[0])'
check_hook_flip_off "enableQualityLoopHooks=false" "$quality_off_file" \
  '["PermissionDenied","PermissionRequest","PostToolUse","PostToolUseFailure","PreToolUse","SessionStart","Stop"]' \
  'del(.hooks.PostToolUse[0]) | del(.hooks.Stop[0])'
check_hook_flip_off "enableHerdrIntegration=false" "$herdr_off_file" \
  '["PermissionDenied","PermissionRequest","PostToolUse","PostToolUseFailure","PreToolUse","SessionStart","Stop"]' \
  'del(.hooks.SessionStart[0])'
check_hook_flip_off "enableToolCallRecordHook=false" "$record_off_file" \
  '["PostToolUse","PreToolUse","SessionStart","Stop"]' \
  'del(.hooks.PreToolUse[1]) | del(.hooks.PostToolUse[1]) | del(.hooks.SessionStart[1]) | del(.hooks.PostToolUseFailure) | del(.hooks.PermissionDenied) | del(.hooks.PermissionRequest)'
check_hook_flip_off "enableJaReplyGuardHook=false" "$ja_off_file" \
  '["PermissionDenied","PermissionRequest","PostToolUse","PostToolUseFailure","PreToolUse","SessionStart","Stop"]' \
  'del(.hooks.Stop[1])'
on_minus_hooks="$(yq -p json -o json 'del(.hooks)' "$hook_base_file")"
both_off_norm="$(yq -p json -o json '.' "$both_off_file")"
if [[ "$(yq -p json -o yaml '.hooks // "absent"' "$both_off_file")" == "absent" ]] \
  && [[ -n "$both_off_norm" && "$on_minus_hooks" == "$both_off_norm" ]]; then
  ok "test passed: all five hook capabilities false emits no hooks key (no empty object) and differs from the on-render by exactly the hooks key"
else
  fail "test failed: all-off render is not the on-render minus the hooks key (gate leaked another change, emitted an empty hooks object, or invalid JSON)"
  status=1
fi

# 8d) Single-capability renders (the other three flipped false): each must be
#     valid JSON with exactly its own events and equal the on-render minus
#     the other capabilities' entries. herdr-only is the path where
#     SessionStart is the FIRST event emitted (empty separator), which no
#     other combination exercises (Codex review, PR #226); record-only is
#     the path where every record entry is the FIRST (and only) element of
#     its event and PostToolUseFailure / PermissionDenied / PermissionRequest
#     are preceded by a
#     separator from SessionStart (#353); ja-only is the path where the ja
#     entry is the FIRST (and only) element of Stop and Stop is the first
#     event emitted (#497).
render_flip reader-only enableQualityLoopHooks=false enableHerdrIntegration=false enableToolCallRecordHook=false enableJaReplyGuardHook=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
reader_only_file="$flip_file"
render_flip quality-only enableGitHubIsolatedReader=false enableHerdrIntegration=false enableToolCallRecordHook=false enableJaReplyGuardHook=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
quality_only_file="$flip_file"
render_flip herdr-only enableGitHubIsolatedReader=false enableQualityLoopHooks=false enableToolCallRecordHook=false enableJaReplyGuardHook=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
herdr_only_file="$flip_file"
render_flip record-only enableGitHubIsolatedReader=false enableQualityLoopHooks=false enableHerdrIntegration=false enableJaReplyGuardHook=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
record_only_file="$flip_file"
render_flip ja-only enableGitHubIsolatedReader=false enableQualityLoopHooks=false enableHerdrIntegration=false enableToolCallRecordHook=false enableBridgeOneHook=false enableInstructionUpdateNoticeHook=false
ja_only_file="$flip_file"
# check_hook_single_on LABEL FILE EXPECTED_EVENTS DEL_FILTER
check_hook_single_on() {
  local label="$1" file="$2" expected_events="$3" del_filter="$4" events norm on_minus
  # A render without a hooks key makes yq fail; under pipefail that must
  # become a reported mismatch, not an abort of the whole suite.
  events="$(yq -p json -o json '.hooks | keys | sort' "$file" 2>/dev/null | tr -d ' \n')" || events=""
  # yq takes a stray leading comma that the hand-joined template could emit;
  # jq does not (test-lib.sh strict_json_object).
  if strict_json_object "$file"; then
    norm="$(yq -p json -o json '.' "$file" 2>/dev/null)"
  else
    norm=""
  fi
  on_minus="$(yq -p json -o json "$del_filter" "$hook_base_file")"
  if [[ "$events" == "$expected_events" && -n "$norm" && "$on_minus" == "$norm" ]]; then
    ok "test passed: $label keeps exactly $expected_events and differs from the on-render by exactly the other capabilities' events"
  else
    fail "test failed: $label render is not the on-render minus the other capabilities' events (events=$events; gate leaked, dropped its own event, or invalid JSON)"
    status=1
  fi
}
check_hook_single_on "only enableGitHubIsolatedReader" "$reader_only_file" '["PreToolUse"]' 'del(.hooks.PreToolUse[1]) | del(.hooks.PostToolUse) | del(.hooks.Stop) | del(.hooks.SessionStart) | del(.hooks.PostToolUseFailure) | del(.hooks.PermissionDenied) | del(.hooks.PermissionRequest)'
check_hook_single_on "only enableQualityLoopHooks" "$quality_only_file" '["PostToolUse","Stop"]' 'del(.hooks.PreToolUse) | del(.hooks.PostToolUse[1]) | del(.hooks.Stop[1]) | del(.hooks.SessionStart) | del(.hooks.PostToolUseFailure) | del(.hooks.PermissionDenied) | del(.hooks.PermissionRequest)'
check_hook_single_on "only enableHerdrIntegration" "$herdr_only_file" '["SessionStart"]' 'del(.hooks.PreToolUse) | del(.hooks.PostToolUse) | del(.hooks.Stop) | del(.hooks.SessionStart[1]) | del(.hooks.PostToolUseFailure) | del(.hooks.PermissionDenied) | del(.hooks.PermissionRequest)'
check_hook_single_on "only enableToolCallRecordHook" "$record_only_file" '["PermissionDenied","PermissionRequest","PostToolUse","PostToolUseFailure","PreToolUse","SessionStart"]' 'del(.hooks.PreToolUse[0]) | del(.hooks.PostToolUse[0]) | del(.hooks.Stop) | del(.hooks.SessionStart[0])'
check_hook_single_on "only enableJaReplyGuardHook" "$ja_only_file" '["Stop"]' 'del(.hooks.PreToolUse) | del(.hooks.PostToolUse) | del(.hooks.Stop[0]) | del(.hooks.SessionStart) | del(.hooks.PostToolUseFailure) | del(.hooks.PermissionDenied) | del(.hooks.PermissionRequest)'

# 8e) #353 must not disturb the pre-existing registrations: with the record
#     hook flipped false, the rendered file is BYTE-identical to what the
#     template produced before #353 for the same three capabilities — i.e.
#     the record-off render and the on-render agree on every byte outside
#     the record entries. Pinned by comparing the record-off render with the
#     on-render after the record entries are deleted (normalized), plus the
#     exact pins above; the one-time byte diff against the pre-#353 render
#     was done at the #353 PR.
if [[ "$(yq -p json -o yaml '.hooks.PreToolUse | length' "$record_off_file")" == "1" \
  && "$(yq -p json -o yaml '.hooks.PostToolUse | length' "$record_off_file")" == "1" \
  && "$(yq -p json -o yaml '.hooks.SessionStart | length' "$record_off_file")" == "1" ]]; then
  ok "test passed: enableToolCallRecordHook=false leaves one entry in PreToolUse / PostToolUse / SessionStart (the pre-#353 shape)"
else
  fail "test failed: enableToolCallRecordHook=false render still carries a second entry in PreToolUse / PostToolUse / SessionStart"
  status=1
fi
# 8f) The same for #497: with the ja guard flipped false, Stop is back to the
#     single scope-qa entry of the pre-#497 shape (the normalized compare in
#     8c covers the rest).
if [[ "$(yq -p json -o yaml '.hooks.Stop | length' "$ja_off_file")" == "1" \
  && "$(yq -p json -o yaml '.hooks.Stop[0].hooks[0].command' "$ja_off_file")" == "$expected_stop_cmd" ]]; then
  ok "test passed: enableJaReplyGuardHook=false leaves Stop with the one scope-qa entry (the pre-#497 shape)"
else
  fail "test failed: enableJaReplyGuardHook=false render does not leave Stop with only the scope-qa entry"
  status=1
fi

# 8g) enableBridgeOneHook (#508, #740, #779): set explicitly in both
#     directions (8a renders hook_base with it off and bridge_on with it on;
#     the committed render is one of the two). On, the render is the off
#     render plus exactly the entries of with_bridge (8a), each the last of its
#     event: permission-request on PermissionRequest (matcher "*", timeout
#     600, no "async" and no "onFailure": it must be able to return a
#     decision, and a failure must leave the prompt in the terminal), touch on
#     five events and tool-end on two (async, timeout 10). Each command is the
#     exact string Bridge One's tools/hook-deploy/deploy.mjs prints: exec, the
#     launcher path ALWAYS single-quoted, and the redirect. With the record
#     hook off, with all the other hook capabilities off, and next to the record
#     hook or the update notice alone, the same holds: the separator paths of
#     every list, and an event of its own. Bridge One's
#     design forbids a second decision-capable PermissionRequest hook, so in
#     every render at most one PermissionRequest hook lacks "async": true, and
#     that one is Bridge One's.
render_flip bridge-record-off enableBridgeOneHook=true enableToolCallRecordHook=false enableInstructionUpdateNoticeHook=false
bridge_record_off_file="$flip_file"
render_flip bridge-only enableBridgeOneHook=true enableGitHubIsolatedReader=false enableQualityLoopHooks=false \
  enableHerdrIntegration=false enableToolCallRecordHook=false enableJaReplyGuardHook=false enableInstructionUpdateNoticeHook=false
bridge_only_file="$flip_file"
# Next to one other hook each: the separators between two entries of a list.
bridge_pair_files=()
for bridge_pair in enableToolCallRecordHook enableInstructionUpdateNoticeHook; do
  for bridge_value in true false; do
    bridge_caps=(enableBridgeOneHook="$bridge_value")
    for bridge_cap in enableGitHubIsolatedReader enableQualityLoopHooks enableHerdrIntegration \
      enableToolCallRecordHook enableJaReplyGuardHook enableInstructionUpdateNoticeHook; do
      if [[ "$bridge_cap" == "$bridge_pair" ]]; then bridge_caps+=("$bridge_cap=true"); else bridge_caps+=("$bridge_cap=false"); fi
    done
    render_flip "bridge-$bridge_value-$bridge_pair" "${bridge_caps[@]}"
    bridge_pair_files+=("$flip_file")
  done
done
# json_or_empty FILTER FILE — jq -S FILTER of FILE when FILE is one strict JSON
# object, else empty (a broken render must fail the compare, not the suite).
json_or_empty() {
  if strict_json_object "$2"; then
    jq -S "$1" "$2" 2>/dev/null || true
  fi
}
base_norm="$(json_or_empty '.' "$hook_base_file")"
# check_bridge_on LABEL FILE OFF_FILE — FILE must be OFF_FILE, the render of
# the same capabilities with Bridge One off, plus Bridge One's entries.
check_bridge_on() {
  local label="$1" file="$2" off_file="$3" rest hooks
  rest="$(json_or_empty 'del(.hooks)' "$off_file")"
  hooks="$(json_or_empty '.hooks // {}' "$off_file")"
  if [[ -n "$rest" && -n "$hooks" \
    && "$(json_or_empty 'del(.hooks)' "$file")" == "$rest" \
    && "$(json_or_empty '.hooks' "$file")" == "$(with_bridge <<< "$hooks")" ]]; then
    ok "test passed: enableBridgeOneHook=true $label adds exactly Bridge One's entries, each the last of its event, and nothing else"
  else
    fail "test failed: enableBridgeOneHook=true $label is not the render with it off plus Bridge One's entries (diff on stderr: expected hooks, then rendered)"
    diff <(with_bridge <<< "$hooks") <(json_or_empty '.hooks' "$file") >&2 || true
    status=1
  fi
}
check_bridge_on "next to the other hooks" "$bridge_on_file" "$hook_base_file"
check_bridge_on "with the record hook off" "$bridge_record_off_file" "$record_off_file"
check_bridge_on "as the only hook capability" "$bridge_only_file" "$both_off_file"
check_bridge_on "next to the record hook alone" "${bridge_pair_files[0]}" "${bridge_pair_files[1]}"
check_bridge_on "next to the update notice alone" "${bridge_pair_files[2]}" "${bridge_pair_files[3]}"
bridge_decision_misses=""
for bridge_file in "$off_file" "$hook_base_file" "$bridge_on_file" "$bridge_record_off_file" "$bridge_only_file" "${bridge_pair_files[@]}"; do
  if ! strict_json_object "$bridge_file" \
    || ! jq -e --arg cmd "$expected_bridge_cmd" \
      '[.hooks.PermissionRequest[]?.hooks[] | select(.async != true)] | length <= 1 and all(.command == $cmd)' \
      "$bridge_file" >/dev/null 2>&1; then
    bridge_decision_misses+=" $bridge_file"
  fi
done
if [[ -z "$bridge_decision_misses" ]]; then
  ok "test passed: every render holds at most one decision-capable PermissionRequest hook, and it is Bridge One's (the record hook is async)"
else
  fail "test failed: a render carries a second decision-capable PermissionRequest hook or one that is not Bridge One's:$bridge_decision_misses"
  status=1
fi
# 8h) A home with a space, quotes, `&` and `$` (#329's case): each of Bridge
#     One's commands still comes back from a shell as exec and ONE word, the
#     launcher path (the redirects are no arguments). /bin/sh, which Claude
#     Code runs them with, becomes the launcher (#740: a shell left between
#     would hide from the hook that Claude Code is gone); what the async ones
#     print is dropped, and so is the shell's error without a launcher.
#     Rendered with that HOME so chezmoi's homeDir carries it. The same render
#     turns the notice (#547) on, whose command must come back as the one body
#     path as well.
bridge_odd_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings-bridge-odd.XXXXXX")"
tmp_roots+=("$bridge_odd_src")
make_flipped_source "$bridge_odd_src"
flip_personal_capability "$bridge_odd_src/src" enableBridgeOneHook true
flip_personal_capability "$bridge_odd_src/src" enableInstructionUpdateNoticeHook true
bridge_odd_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings.XXXXXX")"
tmp_roots+=("$bridge_odd_root")
# chezmoi cleans the home path (a TMPDIR with a trailing slash leaves `//`).
bridge_odd_home="${bridge_odd_root//\/\//\/}/h\"o\\me & <x> 'q' \$v"
mkdir -p "$bridge_odd_home"
if HOME="$bridge_odd_home" render_personal_into "$bridge_odd_src/src" "$bridge_odd_root"; then
  bridge_odd_bin="$bridge_odd_home/.local/share/bridge-one/hook/current/bin"
  mkdir -p "$bridge_odd_bin"
  bridge_odd_misses=""
  for bridge_odd_pair in PermissionRequest:permission-request SessionStart:touch UserPromptSubmit:touch PreToolUse:touch \
    CwdChanged:touch InstructionsLoaded:touch PostToolUse:tool-end PostToolUseFailure:tool-end; do
    bridge_odd_event="${bridge_odd_pair%:*}"
    bridge_odd_name="${bridge_odd_pair#*:}"
    bridge_odd_cmd="$(json_or_empty ".hooks.${bridge_odd_event}[-1].hooks[0].command" "$bridge_odd_root/home/.claude/settings.json" | jq -r '.' 2>/dev/null)" || bridge_odd_cmd=""
    bridge_odd_words="$(bash -c 'eval "set -- $1" && printf "%s|" "$@"' _ "$bridge_odd_cmd" 2>/dev/null)" || bridge_odd_words="<shell error>"
    [[ "$bridge_odd_words" == "exec|$bridge_odd_bin/$bridge_odd_name|" ]] || bridge_odd_misses+=" $bridge_odd_event:words"
    rm -f "$bridge_odd_bin/$bridge_odd_name"
    [[ -z "$(/bin/sh -c "$bridge_odd_cmd" 2>&1)" ]] || bridge_odd_misses+=" $bridge_odd_event:error-shown"
    printf '#!/bin/sh\nprintf "%%s" "$$" > "${0%%/*}/pid"\necho out\necho err >&2\n' > "$bridge_odd_bin/$bridge_odd_name"
    chmod +x "$bridge_odd_bin/$bridge_odd_name"
    /bin/sh -c "$bridge_odd_cmd" > "$bridge_odd_bin/printed" 2>&1 &
    bridge_odd_pid=$!
    wait "$bridge_odd_pid" || true
    [[ "$(cat "$bridge_odd_bin/pid" 2>/dev/null)" == "$bridge_odd_pid" ]] || bridge_odd_misses+=" $bridge_odd_event:shell-left"
    bridge_odd_want=""
    [[ "$bridge_odd_name" != permission-request ]] || bridge_odd_want=out
    [[ "$(cat "$bridge_odd_bin/printed")" == "$bridge_odd_want" ]] || bridge_odd_misses+=" $bridge_odd_event:printed"
    rm -f "$bridge_odd_bin/pid"
  done
  if [[ -z "$bridge_odd_misses" ]]; then
    ok "test passed: with an unusual home each Bridge One command runs its launcher in place of the shell, and shows no more than it should"
  else
    printf 'last command: %s\nits words: %s\n' "$bridge_odd_cmd" "$bridge_odd_words" >&2
    fail "test failed: with an unusual home a Bridge One command does not run its launcher as it should:$bridge_odd_misses"
    status=1
  fi
  notice_odd_words=""
  for notice_event in SessionStart UserPromptSubmit; do
    notice_odd_cmd="$(json_or_empty ".hooks.${notice_event}[-2].hooks[0].command" "$bridge_odd_root/home/.claude/settings.json" | jq -r '.' 2>/dev/null)" || notice_odd_cmd=""
    notice_odd_words+="$(bash -c 'eval "set -- $1" && printf "%s|" "$@"' _ "$notice_odd_cmd" 2>/dev/null || printf '<shell error>')"
  done
  notice_odd_path="$bridge_odd_home/.claude/agent-tools/scripts/personal-instruction-update-notice"
  if [[ "$notice_odd_words" == "$notice_odd_path|$notice_odd_path|" ]]; then
    ok "test passed: with an unusual home the notice command on SessionStart and UserPromptSubmit is one shell word, the body path"
  else
    printf 'words: %s\n' "$notice_odd_words" >&2
    fail "test failed: with an unusual home the notice command does not split into the one body path"
    status=1
  fi
else
  fail "test failed: personal apply with enableBridgeOneHook=true and an unusual home path did not render"
  status=1
fi

# 8i) Byte-exact render (#508): the compares above normalize the JSON (key
#     order, whitespace, line breaks), so a template change that only
#     reformats the output would still pass them. For the fixed plain home
#     RENDER_TEST_HOME (test-lib.sh, shared with test-render.sh and
#     test-codex-settings.sh) the personal render with enableBridgeOneHook
#     and enableInstructionUpdateNoticeHook OFF must equal
#     scripts/testdata/claude-settings.personal.json BYTE for byte: the file
#     is the render of the current template with Bridge One and the notice
#     off. Its history is a separate matter. #508 first rendered it from
#     main's template before #508, so the case also showed that the new
#     capability left off does not change the output (#547 kept the file as
#     it was, the same check for the notice). Intended template changes have
#     re-rendered it since (#530 added the MCP login denies). With Bridge
#     One's hooks ON, the render must equal that file with exactly the lines
#     of its entries added at the end of their events, and those of the events
#     only it uses in their places (golden_add_bridge: built as text, not by a
#     JSON tool). With the notice ON the render must equal it with exactly the
#     notice entry's lines appended to SessionStart and a UserPromptSubmit
#     event holding the same entry right after SessionStart (golden_add_notice,
#     as text too). With both on, Bridge One's come after the notice's. The
#     committed render must
#     equal the one of the four its profile selects (both on for personal
#     since #510 / #547). To update the file after an INTENDED template
#     change, render personal as this case does
#     (HOME set to RENDER_TEST_HOME, enableBridgeOneHook=false,
#     enableInstructionUpdateNoticeHook=false, a throwaway destination) and
#     copy its .claude/settings.json over the file. Set the two capabilities
#     in a copy of the source (make_flipped_source and
#     flip_personal_capability), since the committed personal profile has
#     both on. Only the off file is rendered: the on files come from the awk
#     in the two functions, so a template change to the shape of the Bridge One
#     or notice entries must change that awk too.
golden_home="$RENDER_TEST_HOME"
golden_settings="$DOTFILES_ROOT/scripts/testdata/claude-settings.personal.json"
golden_hint="if the template change is intended, render personal with HOME=$golden_home, enableBridgeOneHook=false and enableInstructionUpdateNoticeHook=false (set in a copy of the source) into a throwaway destination and copy its .claude/settings.json over scripts/testdata/claude-settings.personal.json; if the change alters a Bridge One or notice entry, also update the awk that builds the on files from that file (see 8i)"
golden_bridge_expected_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings.XXXXXX")"
tmp_roots+=("$golden_bridge_expected_root")
golden_bridge_expected="$golden_bridge_expected_root/expected.json"
# golden_add_bridge IN OUT — IN plus Bridge One's entries: in each event that
# has one, the last entry's closing "}" gets a comma and the lines follow;
# UserPromptSubmit, unless IN has it, comes after SessionStart, CwdChanged and
# InstructionsLoaded after PermissionDenied. Fails (exit 1) when IN lacks an
# event they belong in. The commands are written as chezmoi's toJson writes
# them: Go's JSON encoder escapes ">" as \u003e and "&" as \u0026 (the decoded
# string is the same; 8g compares decoded values). They reach awk through the
# environment, which awk does not escape-process (an -v value would turn the
# backslash into an escape sequence).
golden_add_bridge() {
  local bin="$golden_home/.local/share/bridge-one/hook/current/bin" has_prompt=0
  if grep -Fxq '    "UserPromptSubmit": [' "$1"; then has_prompt=1; fi
  ASK_CMD="exec '$bin/permission-request' 2\\u003e/dev/null" \
    TOUCH_CMD="exec '$bin/touch' \\u003e/dev/null 2\\u003e\\u00261" \
    END_CMD="exec '$bin/tool-end' \\u003e/dev/null 2\\u003e\\u00261" awk -v has_prompt="$has_prompt" '
    function kind(ev) {
      if (ev == "PermissionRequest") return "ASK_CMD"
      if (ev == "PostToolUse" || ev == "PostToolUseFailure") return "END_CMD"
      if (ev ~ /^(SessionStart|UserPromptSubmit|PreToolUse|CwdChanged|InstructionsLoaded)$/) return "TOUCH_CMD"
      return ""
    }
    function entry(ev) {
      print "      {"
      if (kind(ev) == "ASK_CMD") print "        \"matcher\": \"*\","
      if (kind(ev) == "END_CMD") print "        \"matcher\": \"AskUserQuestion|Bash\","
      print "        \"hooks\": ["
      print "          {"
      print "            \"type\": \"command\","
      print "            \"command\": \"" ENVIRON[kind(ev)] "\","
      if (kind(ev) != "ASK_CMD") print "            \"async\": true,"
      print "            \"timeout\": " (kind(ev) == "ASK_CMD" ? 600 : 10)
      print "          }"
      print "        ]"
      print "      }"
    }
    function event(ev) {
      print "    \"" ev "\": ["
      entry(ev)
      print "    ],"
    }
    function flush() {
      print prev
      if (closed == "SessionStart" && !has_prompt) event("UserPromptSubmit")
      if (closed == "PermissionDenied") { event("CwdChanged"); event("InstructionsLoaded"); placed++ }
      closed = ""
    }
    {
      if ($0 ~ /^    \],?$/ && kind(ev) != "") {
        prev = prev ","
        flush()
        entry(ev)
        placed++
      } else if (NR > 1) {
        flush()
      }
      if ($0 ~ /^    \],?$/) { closed = ev; ev = "" }
      if ($0 ~ /^    "[A-Za-z]+": \[$/) { ev = $1; gsub(/[":]/, "", ev) }
      prev = $0
    }
    END { flush(); if (placed != 6 + has_prompt) exit 1 }
  ' "$1" > "$2"
}
if ! golden_add_bridge "$golden_settings" "$golden_bridge_expected"; then
  fail "test failed: could not build the expected enableBridgeOneHook=true file from scripts/testdata/claude-settings.personal.json (an event Bridge One's entries belong in is not there; $golden_hint)"
  status=1
  : > "$golden_bridge_expected"
fi
# golden_case LABEL SRC EXPECTED — render personal from SRC with the golden
# home and compare it byte for byte with EXPECTED.
golden_case() {
  local label="$1" src="$2" expected="$3" root
  root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings.XXXXXX")"
  tmp_roots+=("$root")
  if [[ -s "$expected" ]] \
    && HOME="$golden_home" render_personal_into "$src" "$root" \
    && cmp -s "$expected" "$root/home/.claude/settings.json"; then
    ok "test passed: the $label personal render equals the expected file byte for byte (no reformatting)"
  else
    fail "test failed: the $label personal render differs byte-wise from the expected file ($golden_hint)"
    diff "$expected" "$root/home/.claude/settings.json" >&2 || true
    status=1
  fi
}
# golden_add_notice IN OUT — IN plus the notice entry (#547): the last
# SessionStart entry's closing "}" gets a comma and the entry's lines follow,
# and a UserPromptSubmit event holding the same entry follows SessionStart's
# closing "],". Fails (exit 1) when IN has no SessionStart followed by
# another event. The command needs no JSON escape for the plain golden home.
golden_notice_cmd="$golden_home/.claude/agent-tools/scripts/personal-instruction-update-notice"
golden_add_notice() {
  NOTICE_CMD="$golden_notice_cmd" awk '
    function entry() {
      print "      {"
      print "        \"hooks\": ["
      print "          {"
      print "            \"type\": \"command\","
      print "            \"command\": \"" ENVIRON["NOTICE_CMD"] "\","
      print "            \"timeout\": 10"
      print "          }"
      print "        ]"
      print "      }"
    }
    NR > 1 {
      if (in_ss && $0 == "    ],") {
        print prev ","
        entry()
        in_ss = 0
        ups = 1
      } else {
        print prev
        if (ups) {
          print "    \"UserPromptSubmit\": ["
          entry()
          print "    ],"
          ups = 0
          inserted = 1
        }
      }
    }
    { if ($0 == "    \"SessionStart\": [") in_ss = 1; prev = $0 }
    END { print prev; if (!inserted) exit 1 }
  ' "$1" > "$2"
}
golden_notice_expected="$golden_bridge_expected_root/expected-notice.json"
golden_both_expected="$golden_bridge_expected_root/expected-bridge-notice.json"
if ! golden_add_notice "$golden_settings" "$golden_notice_expected"; then
  fail "test failed: could not build the expected enableInstructionUpdateNoticeHook=true file from scripts/testdata/claude-settings.personal.json (no SessionStart followed by another event; $golden_hint)"
  status=1
  : > "$golden_notice_expected"
fi
if [[ ! -s "$golden_notice_expected" ]] || ! golden_add_bridge "$golden_notice_expected" "$golden_both_expected"; then
  fail "test failed: could not build the expected file with both enableBridgeOneHook and enableInstructionUpdateNoticeHook on ($golden_hint)"
  status=1
  : > "$golden_both_expected"
fi
# golden_expected_for BRIDGE NOTICE — the expected file for that pair of values.
golden_expected_for() {
  case "$1/$2" in
    false/false) printf '%s\n' "$golden_settings" ;;
    true/false) printf '%s\n' "$golden_bridge_expected" ;;
    false/true) printf '%s\n' "$golden_notice_expected" ;;
    true/true) printf '%s\n' "$golden_both_expected" ;;
  esac
}
for golden_pair in false/false true/false false/true true/true; do
  golden_bridge_value="${golden_pair%/*}"
  golden_notice_value="${golden_pair#*/}"
  golden_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings-golden-${golden_bridge_value}-${golden_notice_value}.XXXXXX")"
  tmp_roots+=("$golden_src")
  make_flipped_source "$golden_src"
  flip_personal_capability "$golden_src/src" enableBridgeOneHook "$golden_bridge_value"
  flip_personal_capability "$golden_src/src" enableInstructionUpdateNoticeHook "$golden_notice_value"
  golden_case "enableBridgeOneHook=$golden_bridge_value enableInstructionUpdateNoticeHook=$golden_notice_value" \
    "$golden_src/src" "$(golden_expected_for "$golden_bridge_value" "$golden_notice_value")"
done
golden_case "committed (enableBridgeOneHook=$committed_bridge, enableInstructionUpdateNoticeHook=$committed_notice)" \
  "$DOTFILES_ROOT" "$(golden_expected_for "$committed_bridge" "$committed_notice")"

# 8j) enableInstructionUpdateNoticeHook (#547, agent-tools#688): set
#     explicitly (8a renders hook_base with it off; the committed render is
#     pinned there too). On, SessionStart gains
#     personal-instruction-update-notice as its LAST entry (no matcher, so
#     every SessionStart source records; timeout 10; no async: the
#     UserPromptSubmit side must run in the prompt's path for its
#     additionalContext to reach the turn) and UserPromptSubmit holds the same
#     entry as its only one, and nothing else changes. With the record hook
#     off it follows herdr's entry, with herdr off it follows the record
#     entry, and alone (the other six off) SessionStart and UserPromptSubmit
#     are the only events, each with just the notice: the three separator
#     paths of the SessionStart list and the first-event path.
render_flip notice-on enableInstructionUpdateNoticeHook=true enableBridgeOneHook=false
notice_on_file="$flip_file"
render_flip notice-record-off enableInstructionUpdateNoticeHook=true enableToolCallRecordHook=false enableBridgeOneHook=false
notice_record_off_file="$flip_file"
render_flip notice-herdr-off enableInstructionUpdateNoticeHook=true enableHerdrIntegration=false enableBridgeOneHook=false
notice_herdr_off_file="$flip_file"
render_flip notice-only enableInstructionUpdateNoticeHook=true enableGitHubIsolatedReader=false enableQualityLoopHooks=false \
  enableHerdrIntegration=false enableToolCallRecordHook=false enableJaReplyGuardHook=false enableBridgeOneHook=false
notice_only_file="$flip_file"
notice_list="$(jq -S -n --argjson e "$expected_notice_entry" '[$e]')"
# check_notice_on LABEL FILE BASE_FILE SESSION_LEN — FILE must be BASE_FILE
# plus the notice as the last of SESSION_LEN SessionStart entries and as the
# one UserPromptSubmit entry, and nothing else.
check_notice_on() {
  local label="$1" file="$2" base_file="$3" session_len="$4" base
  base="$(json_or_empty '.' "$base_file")"
  if [[ -n "$base" \
    && "$(json_or_empty '.hooks.SessionStart | length' "$file")" == "$session_len" \
    && "$(json_or_empty '.hooks.SessionStart[-1]' "$file")" == "$expected_notice_entry" \
    && "$(json_or_empty '.hooks.UserPromptSubmit' "$file")" == "$notice_list" \
    && "$(json_or_empty 'del(.hooks.SessionStart[-1]) | del(.hooks.UserPromptSubmit)' "$file")" == "$base" ]]; then
    ok "test passed: $label adds exactly the notice as the last of $session_len SessionStart entries and the one UserPromptSubmit entry (timeout 10, no matcher, no async) and nothing else"
  else
    fail "test failed: $label render is not its base render plus the notice on SessionStart (last of $session_len) and UserPromptSubmit"
    diff <(printf '%s\n' "$expected_notice_entry") <(json_or_empty '.hooks.SessionStart[-1]' "$file") >&2 || true
    status=1
  fi
}
check_notice_on "enableInstructionUpdateNoticeHook=true" "$notice_on_file" "$hook_base_file" 3
check_notice_on "enableInstructionUpdateNoticeHook=true with the record hook off" "$notice_record_off_file" "$record_off_file" 2
check_notice_on "enableInstructionUpdateNoticeHook=true with herdr off" "$notice_herdr_off_file" "$herdr_off_file" 2
if [[ "$(json_or_empty '.hooks | keys' "$notice_only_file" | tr -d ' \n')" == '["SessionStart","UserPromptSubmit"]' \
  && "$(json_or_empty '.hooks.SessionStart' "$notice_only_file")" == "$notice_list" \
  && "$(json_or_empty '.hooks.UserPromptSubmit' "$notice_only_file")" == "$notice_list" \
  && -n "$base_norm" \
  && "$(json_or_empty 'del(.hooks)' "$notice_only_file")" == "$(json_or_empty 'del(.hooks)' "$hook_base_file")" ]]; then
  ok "test passed: the notice alone renders SessionStart and UserPromptSubmit as the only events, each with just the notice (valid JSON, nothing else changes)"
else
  fail "test failed: enableInstructionUpdateNoticeHook as the only hook capability does not render SessionStart and UserPromptSubmit with just the notice (or the JSON is broken)"
  status=1
fi

section "claude settings keep the keys the template does not manage (#360)"

# 9) ~/.claude/settings.json is a chezmoi modify script: with no live file it
#    prints the managed JSON (sections 1-8), with one it changes only what the
#    template manages. Each case applies onto a home whose settings.json is
#    already there. The live files are printed by jq, the formatter the script
#    re-prints with, so "unchanged" can be checked byte for byte.
# apply_over LABEL SOURCE SEED — apply SOURCE (personal) onto a fresh home
# whose ~/.claude/settings.json is SEED; sets over_root, over_file and over_rc
# (the apply's exit status). Called as a plain statement for the same
# tmp_roots reason as render_flip.
apply_over() {
  local label="$1" source_dir="$2" seed="$3"
  over_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings-$label.XXXXXX")"
  tmp_roots+=("$over_root")
  mkdir -p "$over_root/home/.claude"
  over_file="$over_root/home/.claude/settings.json"
  printf '%s\n' "$seed" > "$over_file"
  cp "$over_file" "$over_root/seed.json"
  over_rc=0
  render_personal_into "$source_dir" "$over_root" || over_rc=$?
}
# norm FILE [FILTER] — FILE as key-sorted one-line JSON after FILTER.
norm() {
  yq -p json -o json -I0 "${2:-.} | sort_keys(..)" "$1" 2>/dev/null
}

# 9a) A live file with the hand-kept keys, a /model choice, stale managed
#     values and a stale sandbox block (enforceAiSandbox is false here): the
#     hand-kept keys and the model stay as they were and where they were
#     (autoMode first), the managed keys come back to the render, the sandbox
#     block goes.
local_seed="$(jq '{autoMode: {environment: ["Trusted repo: example/example"]}} + .
  | .model = "sonnet"
  | .modelSettings = {"claude-sonnet-x": {effortLevel: "high"}}
  | .futureKey = {nested: [1, 2]}
  | .switchModelsOnFlag = true
  | .tui = "default"
  | .permissions.deny |= .[1:]
  | .sandbox = {enabled: false}' "$off_file")"
apply_over local "$DOTFILES_ROOT" "$local_seed"
local_file="$over_file"
local_root="$over_root"
kept="$(yq -p json -o json -I0 '[.autoMode, .modelSettings, .futureKey, .model]' "$local_file" 2>/dev/null)"
want_kept="$(printf '%s\n' "$local_seed" | yq -p json -o json -I0 '[.autoMode, .modelSettings, .futureKey, .model]')"
if [[ "$over_rc" -eq 0 && -n "$kept" && "$kept" == "$want_kept" \
  && "$(yq -p json -o yaml 'keys | .[0]' "$local_file")" == "autoMode" ]]; then
  ok "test passed: apply keeps autoMode, modelSettings, an unknown key and the /model choice, in place"
else
  fail "test failed: apply over a live file lost or moved a key the template does not manage (rc=$over_rc kept=$kept)"
  status=1
fi
if [[ -n "$(norm "$off_file")" \
  && "$(norm "$local_file" 'del(.autoMode, .modelSettings, .futureKey, .model)')" == "$(norm "$off_file" 'del(.model)')" ]]; then
  ok "test passed: every managed key comes back to the render (stale deny, switchModelsOnFlag and tui restored; the stale sandbox block removed)"
else
  fail "test failed: apply over a live file left a managed key different from the render"
  status=1
fi

# 9b) Applying again changes nothing, and chezmoi diff is empty. Both run:
#     chezmoi tells the modify script which command runs it
#     (CHEZMOI_COMMAND), so a diff does not stand for a second apply.
cp "$local_file" "$local_root/before-second-apply.json"
second_rc=0
render_personal_into "$DOTFILES_ROOT" "$local_root" || second_rc=$?
local_diff="$(chezmoi --config "$local_root/chezmoi.toml" --source "$DOTFILES_ROOT" \
  --destination "$local_root/home" diff 2>/dev/null)" || local_diff="<chezmoi diff failed>"
if [[ "$second_rc" -eq 0 ]] && cmp -s "$local_root/before-second-apply.json" "$local_file" \
  && [[ -z "$local_diff" ]]; then
  ok "test passed: a second apply leaves the file byte-identical and chezmoi diff is empty"
else
  fail "test failed: the second apply changed the file or chezmoi diff is not empty (rc=$second_rc)"
  status=1
fi

# 9c) A managed value equal to the render up to object key order (as a hand
#     edit or Claude Code may leave it) keeps its live bytes: no diff for a
#     reordering alone.
reordered_seed="$(jq '.permissions = ({allow: .permissions.allow} + .permissions)
  | .hooks.PreToolUse[0].hooks[0] |= ({command: .command} + .)' "$off_file")"
apply_over reordered "$DOTFILES_ROOT" "$reordered_seed"
if [[ "$over_rc" -eq 0 ]] && [[ "$(cat "$over_file")" == "$reordered_seed" ]] \
  && [[ "$(yq -p json -o yaml '.permissions | keys | .[0]' "$over_file")" == "allow" ]] \
  && [[ "$(yq -p json -o yaml '.hooks.PreToolUse[0].hooks[0] | keys | .[0]' "$over_file")" == "command" ]]; then
  ok "test passed: a managed value equal up to key order keeps its live bytes"
else
  fail "test failed: a reordering alone rewrote the live file (rc=$over_rc)"
  status=1
fi

# 9d) No model in the live file: the template's model is the default.
no_model_seed="$(jq 'del(.model) | .autoMode = {environment: ["x"]}' "$off_file")"
apply_over no-model "$DOTFILES_ROOT" "$no_model_seed"
if [[ "$over_rc" -eq 0 && "$(yq -p json -o yaml '.model' "$over_file")" == "$(yq -p json -o yaml '.model' "$off_file")" \
  && "$(yq -p json -o json -I0 '.autoMode' "$over_file")" == '{"environment":["x"]}' ]]; then
  ok "test passed: a live file without model gets the template's model as the default"
else
  fail "test failed: model was not defaulted for a live file without one (rc=$over_rc)"
  status=1
fi

# 9e) All five hook capabilities false: the live hooks key goes (it would
#     otherwise keep a hook the capabilities turned off), the rest equals the
#     all-off render plus the hand-kept key. The source is 8c's hooks-off
#     copy (a render leaves its source as it was).
apply_over hooks-off "$hooks_off_src" "$(jq '.autoMode = {environment: ["x"]}' "$off_file")"
if [[ "$over_rc" -eq 0 && "$(yq -p json -o yaml '.hooks // "absent"' "$over_file")" == "absent" \
  && -n "$(norm "$both_off_file")" \
  && "$(norm "$over_file" 'del(.autoMode)')" == "$(norm "$both_off_file")" ]]; then
  ok "test passed: with the hook capabilities off, apply removes the live hooks key and keeps the hand-kept key"
else
  fail "test failed: apply kept a hooks key the capabilities turned off, or changed another key (rc=$over_rc)"
  status=1
fi

# 9f) The keys the script removes when the template does not emit them are
#     exactly the keys a capability adds: the all-on render (sandbox + hooks)
#     minus the all-off render. A new capability-gated top-level key must be
#     added to the script's list as well. env (#523) also needs the endpoint
#     file, so its part is pinned in the telemetry section (T7).
gated_keys="$(yq -p json -o json -I0 '[keys[]]' "$on_file" 2>/dev/null)"
off_keys="$(yq -p json -o json -I0 '[keys[]]' "$both_off_file" 2>/dev/null)"
gated_diff="$(GATED="$gated_keys" OFF="$off_keys" yq -n -o json -I0 '(env(GATED) - env(OFF)) | sort')"
if [[ -n "$gated_keys" && -n "$off_keys" && "$gated_diff" == '["hooks","sandbox"]' ]]; then
  ok "test passed: the capability-gated top-level keys are exactly hooks and sandbox (the modify script's removal list)"
else
  fail "test failed: capability-gated top-level keys are $gated_diff, not [hooks, sandbox]; update the modify script's removal list"
  status=1
fi

# 9g) A live file that is not exactly one JSON object stops the apply and is
#     left byte for byte as it was, rather than being replaced: an array,
#     broken JSON, whitespace only (jq would run no filter and print
#     nothing), two objects, and a lone newline (not 0 bytes, so not the
#     no-file case) (Codex review R1, PR #377).
for bad_seed in '[]' 'true' 'null' '1' '"text"' '{"model": ' '   ' '{} {}' ''; do
  apply_over bad "$DOTFILES_ROOT" "$bad_seed"
  if [[ "$over_rc" -ne 0 ]] && cmp -s "$over_root/seed.json" "$over_file"; then
    ok "test passed: a live file of '$bad_seed' (plus a newline) stops the apply and stays byte-identical"
  else
    fail "test failed: a live file of '$bad_seed' (plus a newline) was changed or the apply did not fail (rc=$over_rc)"
    status=1
  fi
done
# Valid raw spellings survive the stricter check, both when the managed
# values are equal (keep every byte) and when they need adding. Tokens in
# strings, escaped quotes/backslashes and nested literals are not numbers
# to reject. Keep the number spellings raw until apply runs.
strict_probe='{"numbers":[0,-0,1,-12,0.5,-0.25,1e2,1E+2,1e-2],"literals":[true,false,null],"text":"NaN Infinity 01 .5 +1 {} [] : , \" \\ \n \u0041"}'
strict_seed="$(printf '{"probe":%s,' "$strict_probe"; tail -c +2 "$off_file")"
apply_over strict-valid-unchanged "$DOTFILES_ROOT" "$strict_seed"
if [[ "$over_rc" -eq 0 ]] && cmp -s "$over_root/seed.json" "$over_file"; then
  ok "test passed: valid JSON numbers, literals and escaped strings keep every byte when managed values match"
else
  fail "test failed: strict JSON validation rejected or changed a valid live file (rc=$over_rc)"
  status=1
fi
apply_over strict-valid-merge "$DOTFILES_ROOT" "$(printf '{"probe":%s}' "$strict_probe")"
if [[ "$over_rc" -eq 0 && "$(jq -S '.probe' "$over_file")" == "$(printf '%s' "$strict_probe" | jq -S '.')" ]] \
  && [[ "$(jq -S 'del(.probe)' "$over_file")" == "$(jq -S '.' "$off_file")" ]]; then
  ok "test passed: valid JSON numbers, literals and escaped strings survive a managed merge"
else
  fail "test failed: strict JSON validation rejected valid JSON or changed the merged values (rc=$over_rc)"
  status=1
fi
# jq 1.7.1 accepts these non-JSON numbers and normalizes them when a
# managed key changes (#557). Keep the raw spelling in the seed: building
# it with jq would hide the bug. Each seed is missing managed keys, so an
# accepted seed would be rewritten. A live-only marker must not leak in
# the error, including a fromjson error for structurally broken JSON.
for bad_value in 'NaN' 'Infinity' '01' '.5' '+1' \
  '[true false]' '{"x":1,}' '"\q"' 'true false'; do
  bad_seed="$(printf '{"probe":"dotfiles-live-error-probe","value":%s}' "$bad_value")"
  apply_over strict-json "$DOTFILES_ROOT" "$bad_seed"
  strict_rc=0
  chezmoi --config "$over_root/chezmoi.toml" --source "$DOTFILES_ROOT" \
    --destination "$over_root/home" apply >"$over_root/apply.log" 2>&1 || strict_rc=$?
  if [[ "$over_rc" -ne 0 && "$strict_rc" -ne 0 ]] \
    && cmp -s "$over_root/seed.json" "$over_file" \
    && ! grep -Fq 'dotfiles-live-error-probe' "$over_root/apply.log"; then
    ok "test passed: non-JSON value $bad_value stops apply, keeps every byte and hides live content"
  else
    fail "test failed: non-JSON value $bad_value was accepted, changed or exposed (rc=$over_rc/$strict_rc)"
    status=1
  fi
done
# A NUL byte (never in JSON) stops the apply as well, both alone (dropped,
# it would leave 0 bytes: the no-file case) and after the render (dropped,
# the rest is the render), also as the last byte, which jq reading the file
# itself lets pass: the script keeps the live file in a shell variable,
# which cannot hold NUL, so it must not drop the byte (#446). The seeds are
# written directly, as a bash variable cannot carry NUL either.
nul_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings-nul.XXXXXX")"
tmp_roots+=("$nul_root")
mkdir -p "$nul_root/home/.claude"
nul_file="$nul_root/home/.claude/settings.json"
for nul_case in 'NUL only' 'the render then NUL' 'the render then a last NUL'; do
  if [[ "$nul_case" == 'NUL only' ]]; then
    printf '\000\000' > "$nul_file"
  elif [[ "$nul_case" == 'the render then NUL' ]]; then
    { cat "$off_file"; printf '\000\n'; } > "$nul_file"
  else
    { cat "$off_file"; printf '\000'; } > "$nul_file"
  fi
  cp "$nul_file" "$nul_root/seed.json"
  nul_rc=0
  render_personal_into "$DOTFILES_ROOT" "$nul_root" || nul_rc=$?
  if [[ "$nul_rc" -ne 0 ]] && cmp -s "$nul_root/seed.json" "$nul_file"; then
    ok "test passed: a live file of $nul_case stops the apply and stays byte-identical"
  else
    fail "test failed: a live file of $nul_case was changed or the apply did not fail (rc=$nul_rc)"
    status=1
  fi
done
# A byte that is not UTF-8 inside a JSON string does not stop the apply: jq
# reads it, and a file that is otherwise the render comes back byte for
# byte. The apply runs in a UTF-8 locale, where BSD tr would stop on that
# byte without the script's LC_ALL=C (#446); GNU tr reads bytes either way.
{ printf '{"probe": "\377\201",'; tail -c +2 "$off_file"; } > "$nul_file"
cp "$nul_file" "$nul_root/seed.json"
u8_rc=0
LC_ALL=C.UTF-8 chezmoi --config "$nul_root/chezmoi.toml" --source "$DOTFILES_ROOT" \
  --destination "$nul_root/home" apply >/dev/null 2>&1 || u8_rc=$?
if [[ "$u8_rc" -eq 0 ]] && cmp -s "$nul_root/seed.json" "$nul_file"; then
  ok "test passed: a live file with a byte that is not UTF-8 in a string applies in a UTF-8 locale and stays byte-identical"
else
  fail "test failed: a live file with a byte that is not UTF-8 in a string was changed or did not apply in a UTF-8 locale (rc=$u8_rc)"
  status=1
fi

# 9h) Section 1's off_root is a first apply on a home without the file
#     (nothing writes there before this case): the managed JSON as the
#     template prints it (one-line deny / ask arrays). Right after it,
#     chezmoi diff is empty and a second apply changes no byte: an unchanged
#     file comes back as it was, not re-printed (Codex review R1, PR #377).
#     Both run, as in 9b (CHEZMOI_COMMAND). off_file is put back after the
#     second apply, as 9j reads it.
cp "$off_file" "$off_root/after-first-apply.json" 2>/dev/null || true
first_diff="$(chezmoi --config "$off_root/chezmoi.toml" --source "$DOTFILES_ROOT" \
  --destination "$off_root/home" diff 2>/dev/null)" || first_diff="<chezmoi diff failed>"
first_rc=0
render_personal_into "$DOTFILES_ROOT" "$off_root" || first_rc=$?
if [[ "$first_rc" -eq 0 && -z "$first_diff" ]] \
  && cmp -s "$off_root/after-first-apply.json" "$off_file"; then
  ok "test passed: after a first apply chezmoi diff is empty and a second apply changes no byte"
else
  fail "test failed: right after a first apply chezmoi diff is not empty or a second apply re-printed the file (rc=$first_rc)"
  status=1
fi
cp "$off_root/after-first-apply.json" "$off_file" 2>/dev/null || true

# 9i) The script makes no temp file of its own for the live file (#446).
#     With TMPDIR at a directory that does not exist, chezmoi diff
#     over the 9a seed prints what it prints with a working TMPDIR, apply
#     writes what 9a wrote, and chezmoi status is empty afterwards (chezmoi
#     itself writes the script to a temp file before running it, so its
#     scriptTempDir is a directory that exists). Shims first on PATH for
#     those three runs log that mktemp never runs (BSD mktemp falls back to
#     another directory when TMPDIR is missing) and that jq reads the live
#     file from a pipe (bash as /bin/sh keeps a here-document in a temp
#     file). A write to a fixed path is not looked for.
notmp_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings-notmp.XXXXXX")"
tmp_roots+=("$notmp_root")
mkdir -p "$notmp_root/home/.claude" "$notmp_root/script-tmp" "$notmp_root/bin"
cat > "$notmp_root/bin/mktemp" <<'MKTEMP_SHIM'
#!/bin/sh
printf 'mktemp ran\n' >> "$SHIM_LOG"
exec "$MKTEMP_REAL" "$@"
MKTEMP_SHIM
cat > "$notmp_root/bin/jq" <<'JQ_SHIM'
#!/bin/sh
if [ -p /dev/stdin ]; then
  printf 'jq read a pipe\n' >> "$SHIM_LOG"
else
  printf 'jq read no pipe\n' >> "$SHIM_LOG"
fi
exec "$JQ_REAL" "$@"
JQ_SHIM
chmod +x "$notmp_root/bin/mktemp" "$notmp_root/bin/jq"
notmp_log="$notmp_root/shim.log"
: > "$notmp_log"
notmp_env=(TMPDIR="$notmp_root/missing" SHIM_LOG="$notmp_log" JQ_REAL="$(command -v jq)"
  MKTEMP_REAL="$(command -v mktemp)" PATH="$notmp_root/bin:$PATH")
jq -n --arg dir "$notmp_root/script-tmp" '{scriptTempDir: $dir, data: {profile: "personal"}}' \
  > "$notmp_root/chezmoi.json"
notmp_file="$notmp_root/home/.claude/settings.json"
printf '%s\n' "$local_seed" > "$notmp_file"
notmp_rc=0
notmp_want_diff="$(chezmoi --config "$notmp_root/chezmoi.json" --source "$DOTFILES_ROOT" \
  --destination "$notmp_root/home" diff "$notmp_file" 2>/dev/null)" || notmp_rc=1
notmp_diff="$(env "${notmp_env[@]}" chezmoi --config "$notmp_root/chezmoi.json" \
  --source "$DOTFILES_ROOT" --destination "$notmp_root/home" diff "$notmp_file" 2>/dev/null)" || notmp_rc=1
env "${notmp_env[@]}" chezmoi --config "$notmp_root/chezmoi.json" --source "$DOTFILES_ROOT" \
  --destination "$notmp_root/home" apply >/dev/null 2>&1 || notmp_rc=1
notmp_status="$(env "${notmp_env[@]}" chezmoi --config "$notmp_root/chezmoi.json" \
  --source "$DOTFILES_ROOT" --destination "$notmp_root/home" status 2>/dev/null)" || notmp_rc=1
if [[ "$notmp_rc" -eq 0 && -n "$notmp_want_diff" && "$notmp_diff" == "$notmp_want_diff" \
  && -z "$notmp_status" && ! -e "$notmp_root/missing" ]] && cmp -s "$local_file" "$notmp_file"; then
  ok "test passed: with TMPDIR at a missing directory, chezmoi diff, apply and status over a live file work as with a working one"
else
  fail "test failed: with TMPDIR at a missing directory, chezmoi diff, apply or status over a live file failed or differed (rc=$notmp_rc status=$notmp_status)"
  status=1
fi
if grep -Fqx 'jq read a pipe' "$notmp_log" && ! grep -Fvqx 'jq read a pipe' "$notmp_log"; then
  ok "test passed: no mktemp ran and jq read the live file from a pipe (diff, apply and status)"
else
  fail "test failed: mktemp ran, jq read the live file from no pipe, or jq did not run: $(sort "$notmp_log" | uniq -c | tr -s ' \n' ' ')"
  status=1
fi

# 9j) No live value reaches jq's arguments (#446): a jq shim first on PATH
#     logs every argument it gets and runs the real jq. A value that only
#     the live file's autoMode holds is kept by apply and never shows in the
#     log, while the log shows that jq ran (-s); the managed JSON does not
#     show either, since it goes through stdin too (#523): chezmoi diff
#     over a live file with a stale managed key, the apply that merges it,
#     and chezmoi diff over the merged file (the unchanged case).
argv_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-settings-argv.XXXXXX")"
tmp_roots+=("$argv_root")
mkdir -p "$argv_root/bin" "$argv_root/home/.claude"
cat > "$argv_root/bin/jq" <<'JQ_SHIM'
#!/bin/sh
printf '%s\n' "$@" >> "$JQ_ARGV_LOG"
exec "$JQ_REAL" "$@"
JQ_SHIM
chmod +x "$argv_root/bin/jq"
printf '[data]\nprofile = "personal"\n' > "$argv_root/chezmoi.toml"
argv_marker="dotfiles-argv-probe-$$-$RANDOM"
argv_file="$argv_root/home/.claude/settings.json"
jq --arg marker "$argv_marker" '{autoMode: {environment: [$marker]}} + . | .tui = "default"' \
  "$off_file" > "$argv_file"
argv_log="$argv_root/jq-argv.log"
: > "$argv_log"
argv_real_jq="$(command -v jq)"
argv_rc=0
for argv_step in diff apply diff; do
  JQ_ARGV_LOG="$argv_log" JQ_REAL="$argv_real_jq" PATH="$argv_root/bin:$PATH" \
    chezmoi --config "$argv_root/chezmoi.toml" --source "$DOTFILES_ROOT" \
    --destination "$argv_root/home" "$argv_step" >/dev/null 2>&1 || argv_rc=1
done
if [[ "$argv_rc" -eq 0 ]] && grep -Fqx -- '-s' "$argv_log" \
  && ! grep -Fq '"permissions"' "$argv_log" && ! grep -Fq -- "$argv_marker" "$argv_log" \
  && [[ "$(yq -p json -o yaml '.autoMode.environment[0]' "$argv_file")" == "$argv_marker" \
    && "$(yq -p json -o yaml '.tui' "$argv_file")" == "$(yq -p json -o yaml '.tui' "$off_file")" ]]; then
  ok "test passed: a value only the live file holds never reaches jq's arguments (diff, apply and diff again)"
else
  fail "test failed: a live-only value reached jq's arguments, the jq shim did not run, or the apply failed (rc=$argv_rc)"
  status=1
fi

section "claude settings telemetry env (#523)"

# Two flipped sources pin enableClaudeTelemetry either way, so the cases do
# not depend on the committed value. tel_apply renders one of them into a
# fresh destination, with the endpoint file (CONTENT, written as given plus a
# newline; the default <none> writes no file) and a live settings.json (SEED,
# none by default) placed first.
tel_on_parent="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-telemetry-on.XXXXXX")"
tmp_roots+=("$tel_on_parent")
make_flipped_source "$tel_on_parent"
flip_personal_capability "$tel_on_parent/src" enableClaudeTelemetry true
tel_on_src="$tel_on_parent/src"
tel_off_parent="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-telemetry-off.XXXXXX")"
tmp_roots+=("$tel_off_parent")
make_flipped_source "$tel_off_parent"
flip_personal_capability "$tel_off_parent/src" enableClaudeTelemetry false
tel_off_src="$tel_off_parent/src"
tel_apply() {
  local label="$1" source_dir="$2" content="${3-<none>}" seed="${4-}"
  tel_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-telemetry-$label.XXXXXX")"
  tmp_roots+=("$tel_root")
  mkdir -p "$tel_root/home/.claude" "$tel_root/home/.config/dotfiles"
  tel_file="$tel_root/home/.claude/settings.json"
  tel_local="$tel_root/home/.config/dotfiles/claude-telemetry.local"
  if [[ "$content" != "<none>" ]]; then
    printf '%s\n' "$content" > "$tel_local"
  fi
  if [[ -n "$seed" ]]; then
    printf '%s\n' "$seed" > "$tel_file"
    cp "$tel_file" "$tel_root/seed.json"
  fi
  tel_rc=0
  render_personal_into "$source_dir" "$tel_root" || tel_rc=$?
}
# The env for an endpoint that is not the local Collector (no tool details,
# #573), and for one at 127.0.0.1 (the five and OTEL_LOG_TOOL_DETAILS).
tel_want="$(jq -cS -n --arg e 'https://otlp.example.test:4318/otlp' '{
  CLAUDE_CODE_ENABLE_TELEMETRY: "1",
  OTEL_METRICS_EXPORTER: "otlp",
  OTEL_LOGS_EXPORTER: "otlp",
  OTEL_EXPORTER_OTLP_PROTOCOL: "http/protobuf",
  OTEL_EXPORTER_OTLP_ENDPOINT: $e}')"
tel_want_local="$(jq -cS -n --arg e 'http://127.0.0.1:4318' '{
  CLAUDE_CODE_ENABLE_TELEMETRY: "1",
  OTEL_METRICS_EXPORTER: "otlp",
  OTEL_LOGS_EXPORTER: "otlp",
  OTEL_EXPORTER_OTLP_PROTOCOL: "http/protobuf",
  OTEL_EXPORTER_OTLP_ENDPOINT: $e,
  OTEL_LOG_TOOL_DETAILS: "1"}')"

# T1) The committed source with no endpoint file: no env key (whatever the
#     committed value of the capability is).
tel_apply committed "$DOTFILES_ROOT"
if [[ "$tel_rc" -eq 0 && "$(jq -r 'has("env")' "$tel_file" 2>/dev/null)" == "false" ]]; then
  ok "test passed: no endpoint file -> no env key (nothing is sent)"
else
  fail "test failed: a render with no endpoint file emitted an env key or failed (rc=$tel_rc)"
  status=1
fi

# T2) Capability on and an endpoint file with a comment, a blank line and
#     surrounding blanks: exactly the five variables of an endpoint that is
#     not the local Collector (T2c), the endpoint as the file holds it
#     (trimmed), and every other key as in the default render.
tel_apply on "$tel_on_src" $'# the local otel-lgtm for now\n\n  https://otlp.example.test:4318/otlp  '
tel_on_file="$tel_file"
if [[ "$tel_rc" -eq 0 && "$(jq -cS '.env' "$tel_on_file" 2>/dev/null)" == "$tel_want" ]]; then
  ok "test passed: an endpoint file -> exactly the five telemetry variables, endpoint from the file (prompts, responses, tool details, tool output, API bodies and traces stay off for an endpoint that is not the local Collector)"
else
  fail "test failed: telemetry env wrong (rc=$tel_rc env=$(jq -cS '.env' "$tel_on_file" 2>/dev/null))"
  status=1
fi
if [[ -n "$(norm "$off_file")" && "$(norm "$tel_on_file" 'del(.env)')" == "$(norm "$off_file")" ]]; then
  ok "test passed: the telemetry env changes no other key"
else
  fail "test failed: turning telemetry on changed a key other than env"
  status=1
fi

# T3) Capability off with a valid endpoint file: the file is ignored.
tel_apply off "$tel_off_src" 'https://otlp.example.test:4318/otlp'
if [[ "$tel_rc" -eq 0 && "$(jq -r 'has("env")' "$tel_file" 2>/dev/null)" == "false" ]]; then
  ok "test passed: enableClaudeTelemetry=false ignores the endpoint file (no env key)"
else
  fail "test failed: enableClaudeTelemetry=false emitted an env key or failed (rc=$tel_rc)"
  status=1
fi

# T2b) The edges of the accepted shape: the highest port, a hyphen inside a
#      label, an IPv4 host, no port, a path with a trailing slash.
for tel_good in 'http://127.0.0.1:65535' 'https://otlp-1.example.test' 'http://10.0.0.1:1/otlp/'; do
  tel_apply good "$tel_on_src" "$tel_good"
  if [[ "$tel_rc" -eq 0 && "$(jq -r '.env.OTEL_EXPORTER_OTLP_ENDPOINT' "$tel_file" 2>/dev/null)" == "$tel_good" ]]; then
    ok "test passed: an endpoint of the accepted shape is used as written ($tel_good)"
  else
    fail "test failed: an endpoint of the accepted shape was refused or changed (rc=$tel_rc: $tel_good)"
    status=1
  fi
done

# T2c) Tool details only for the local Collector (#573). The Collector at
#      127.0.0.1 drops the commands and the tool input before Loki and the
#      archive (#564); an endpoint elsewhere would get them as they are. So an
#      endpoint at 127.0.0.1 (any port, with or without a path) gets
#      OTEL_LOG_TOOL_DETAILS next to the five, and a host that only looks like
#      it, another address, a DNS name or localhost does not.
tel_apply local "$tel_on_src" 'http://127.0.0.1:4318'
if [[ "$tel_rc" -eq 0 && "$(jq -cS '.env' "$tel_file" 2>/dev/null)" == "$tel_want_local" ]]; then
  ok "test passed: an endpoint at 127.0.0.1 (the local Collector) -> the five telemetry variables and OTEL_LOG_TOOL_DETAILS"
else
  fail "test failed: the env for an endpoint at 127.0.0.1 is wrong (rc=$tel_rc env=$(jq -cS '.env' "$tel_file" 2>/dev/null))"
  status=1
fi
for tel_ep in 'https://127.0.0.1' 'http://127.0.0.1:65535/otlp/'; do
  tel_apply local "$tel_on_src" "$tel_ep"
  if [[ "$tel_rc" -eq 0 && "$(jq -r '.env.OTEL_LOG_TOOL_DETAILS' "$tel_file" 2>/dev/null)" == "1" ]]; then
    ok "test passed: an endpoint at 127.0.0.1 keeps the tool details ($tel_ep)"
  else
    fail "test failed: an endpoint at 127.0.0.1 lost the tool details or failed (rc=$tel_rc: $tel_ep)"
    status=1
  fi
done
for tel_ep in 'http://127.0.0.10:4318' 'http://127.0.0.1.example.test:4318' 'http://10.0.0.1:1/otlp/' 'https://otlp-1.example.test' 'http://localhost:4318'; do
  tel_apply remote "$tel_on_src" "$tel_ep"
  if [[ "$tel_rc" -eq 0 && "$(jq -r '.env | has("OTEL_LOG_TOOL_DETAILS")' "$tel_file" 2>/dev/null)" == "false" \
    && "$(jq -r '.env.OTEL_EXPORTER_OTLP_ENDPOINT' "$tel_file" 2>/dev/null)" == "$tel_ep" ]]; then
    ok "test passed: an endpoint that is not the local Collector gets no tool details ($tel_ep)"
  else
    fail "test failed: an endpoint that is not the local Collector got the tool details or failed (rc=$tel_rc: $tel_ep)"
    status=1
  fi
done

# T4) A malformed endpoint file fails the apply, and the live file stays as
#     it was (byte for byte, compared with cmp: a command substitution would
#     drop trailing newlines; Codex review, PR #524). Each value is one
#     file's content.
tel_seed="$(cat "$off_file")"
tel_long="#$(printf '%04100d' 0)"
for tel_bad in \
  '' \
  '# only a comment' \
  $'https://a.example.test\nhttps://b.example.test' \
  'https://user:secret@otlp.example.test' \
  'https://otlp.example.test:4318?token=x' \
  'https://otlp.example.test:4318#x' \
  'http://127.0.0.1:4318/v1/logs' \
  'http://127.0.0.1:4318/v1/metrics/' \
  'ftp://otlp.example.test' \
  'http://[::1]:4318' \
  'http://otlp example.test:4318' \
  'http://127.0.0.1:99999' \
  'http://127.0.0.1:65536' \
  'http://127.0.0.1:0' \
  'http://127.0.0.1:04318' \
  'http://127.0.0.1:' \
  'http://-otlp.example.test:4318' \
  'http://otlp-.example.test:4318' \
  'http://otlp..example.test:4318' \
  'http://.otlp.example.test' \
  "$tel_long"$'\nhttps://otlp.example.test'; do
  tel_apply bad "$tel_on_src" "$tel_bad" "$tel_seed"
  if [[ "$tel_rc" -ne 0 ]] && cmp -s "$tel_root/seed.json" "$tel_file"; then
    ok "test passed: a malformed endpoint file fails the apply and leaves settings.json alone ($(printf '%s' "$tel_bad" | head -c 40 | tr '\n' '|'))"
  else
    fail "test failed: a malformed endpoint file was accepted or settings.json changed (rc=$tel_rc: $(printf '%s' "$tel_bad" | head -c 40 | tr '\n' '|'))"
    status=1
  fi
done
#     A directory in the file's place fails the same way.
tel_apply dir "$tel_on_src" '<none>' "$tel_seed"
mkdir "$tel_local"
tel_rc=0
render_personal_into "$tel_on_src" "$tel_root" || tel_rc=$?
if [[ "$tel_rc" -ne 0 ]] && cmp -s "$tel_root/seed.json" "$tel_file"; then
  ok "test passed: a directory in the endpoint file's place fails the apply and leaves settings.json alone"
else
  fail "test failed: a directory in the endpoint file's place was accepted (rc=$tel_rc)"
  status=1
fi

# T5) A live file with an env from an earlier apply (telemetry on), and now
#     no endpoint file: the env key goes, so nothing keeps sending; every
#     other key matches the default render.
tel_stale="$(jq --argjson env "$tel_want" '. + {env: $env}' "$off_file")"
tel_apply stale "$tel_on_src" '<none>' "$tel_stale"
if [[ "$tel_rc" -eq 0 && "$(jq -r 'has("env")' "$tel_file" 2>/dev/null)" == "false" \
  && "$(norm "$tel_file")" == "$(norm "$off_file")" ]]; then
  ok "test passed: with the endpoint file gone, apply removes the env key of an earlier apply"
else
  fail "test failed: a stale env survived the apply, or another key changed (rc=$tel_rc)"
  status=1
fi

# T6) env is managed as a whole: a hand-added variable and a changed value in
#     the live env go back to the render, and a second apply and chezmoi diff
#     change nothing.
tel_hand="$(jq --argjson env "$tel_want" '. + {env: ($env + {OTEL_LOG_USER_PROMPTS: "1", OTEL_LOG_TOOL_DETAILS: "0"})}' "$off_file")"
tel_apply hand "$tel_on_src" 'https://otlp.example.test:4318/otlp' "$tel_hand"
tel_hand_rc="$tel_rc"
cp "$tel_file" "$tel_root/after-first-apply.json"
tel_rc=0
render_personal_into "$tel_on_src" "$tel_root" || tel_rc=$?
tel_diff="$(chezmoi --config "$tel_root/chezmoi.toml" --source "$tel_on_src" \
  --destination "$tel_root/home" diff 2>/dev/null)" || tel_diff="<chezmoi diff failed>"
if [[ "$tel_hand_rc" -eq 0 && "$tel_rc" -eq 0 && "$(jq -cS '.env' "$tel_file" 2>/dev/null)" == "$tel_want" \
  && -z "$tel_diff" ]] && cmp -s "$tel_file" "$tel_root/after-first-apply.json"; then
  ok "test passed: env is managed as a whole (hand-added and changed variables go back), and applying again changes nothing"
else
  fail "test failed: the live env was not brought back to the render, or a second apply / diff was not a no-op (rc=$tel_hand_rc/$tel_rc)"
  status=1
fi

# T7) env is the third capability-gated top-level key (9f has the other
#     two): the telemetry-on render minus the default render is exactly env,
#     and the modify script's removal list names sandbox, hooks and env.
tel_gated="$(GATED="$(yq -p json -o json -I0 '[keys[]]' "$tel_on_file" 2>/dev/null)" \
  OFF="$(yq -p json -o json -I0 '[keys[]]' "$off_file" 2>/dev/null)" \
  yq -n -o json -I0 '(env(GATED) - env(OFF)) | sort' 2>/dev/null)"
if [[ "$tel_gated" == '["env"]' ]] \
  && grep -Fq 'reduce ("sandbox", "hooks", "env") as $key' "$DOTFILES_ROOT/dot_claude/modify_settings.json.tmpl"; then
  ok "test passed: env is capability-gated and in the modify script's removal list"
else
  fail "test failed: the telemetry render adds $tel_gated, not [env], or the modify script's removal list does not name env"
  status=1
fi

# T8) The endpoint never reaches jq's arguments: the 9j shim, over a live
#     file with a stale managed key, with an endpoint only the local file
#     holds (diff, apply, diff again). The merged file carries it.
tel_apply argv "$tel_on_src" '<none>' "$(jq '.tui = "default"' "$off_file")"
mkdir -p "$tel_root/bin"
cp "$argv_root/bin/jq" "$tel_root/bin/jq"
tel_marker="dotfiles-argv-probe-$$-$RANDOM.invalid"
printf 'http://%s:4318\n' "$tel_marker" > "$tel_local"
tel_log="$tel_root/jq-argv.log"
: > "$tel_log"
tel_rc=0
for tel_step in diff apply diff; do
  JQ_ARGV_LOG="$tel_log" JQ_REAL="$argv_real_jq" PATH="$tel_root/bin:$PATH" \
    chezmoi --config "$tel_root/chezmoi.toml" --source "$tel_on_src" \
    --destination "$tel_root/home" "$tel_step" >/dev/null 2>&1 || tel_rc=1
done
if [[ "$tel_rc" -eq 0 ]] && grep -Fqx -- '-s' "$tel_log" && ! grep -Fq -- "$tel_marker" "$tel_log" \
  && [[ "$(jq -r '.env.OTEL_EXPORTER_OTLP_ENDPOINT' "$tel_file")" == "http://$tel_marker:4318" ]]; then
  ok "test passed: the endpoint from the local file never reaches jq's arguments (diff, apply and diff again)"
else
  fail "test failed: the endpoint reached jq's arguments, the jq shim did not run, or the apply failed (rc=$tel_rc)"
  status=1
fi

section "claude settings local allow (#538)"

# la_apply renders the committed source into a fresh destination, with the
# local allow file (CONTENT, written as given plus a newline; the default
# <none> writes no file) and a live settings.json (SEED, none by default)
# placed first. The file needs no capability: claude-settings is personal
# only, and the file being there is the opt-in.
la_apply() {
  local label="$1" content="${2-<none>}" seed="${3-}"
  la_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-allow-$label.XXXXXX")"
  tmp_roots+=("$la_root")
  mkdir -p "$la_root/home/.claude" "$la_root/home/.config/dotfiles"
  la_file="$la_root/home/.claude/settings.json"
  la_local="$la_root/home/.config/dotfiles/claude-permissions-allow.local"
  if [[ "$content" != "<none>" ]]; then
    printf '%s\n' "$content" > "$la_local"
  fi
  if [[ -n "$seed" ]]; then
    printf '%s\n' "$seed" > "$la_file"
    cp "$la_file" "$la_root/seed.json"
  fi
  la_rc=0
  render_personal_into "$DOTFILES_ROOT" "$la_root" || la_rc=$?
}
la_managed='["mcp__pencil","Bash(~/.claude/agent-tools/scripts/personal-merged-branch-cleanup *)"]'

# LA1) No file is the default render (4 pins its allow). A file with only a
#      comment and blank lines adds nothing: settings.json is the default
#      render byte for byte.
la_apply comments $'# nothing allowed yet\n\n   '
if [[ "$la_rc" -eq 0 ]] && cmp -s "$la_file" "$off_file"; then
  ok "test passed: a local allow file with only comments and blank lines leaves settings.json as the default render (byte for byte)"
else
  fail "test failed: a comment-only local allow file changed settings.json or failed (rc=$la_rc)"
  status=1
fi

# LA2) Two rules among comments, blank lines and surrounding ASCII blanks
#      (space, tab, CR, VT, FF; a CRLF line end): allow is the managed two
#      and then the rules as written (trimmed), in order; deny, ask and every
#      other key are as in the default render.
la_apply two $'# hosts I read\n\t# indented\n\t\r\nWebFetch(domain:docs.example.test)\r\n \t WebFetch(domain:Api.Example.test) \v\f'
la_want="$(jq -c -n --argjson m "$la_managed" '$m + ["WebFetch(domain:docs.example.test)", "WebFetch(domain:Api.Example.test)"]')"
if [[ "$la_rc" -eq 0 && "$(jq -c '.permissions.allow' "$la_file" 2>/dev/null)" == "$la_want" \
  && -n "$(norm "$off_file")" \
  && "$(norm "$la_file" 'del(.permissions.allow)')" == "$(norm "$off_file" 'del(.permissions.allow)')" ]]; then
  ok "test passed: the local rules follow the managed allow in file order, and deny, ask and every other key stay as in the default render"
else
  fail "test failed: local allow wrong, or another key changed (rc=$la_rc allow=$(jq -c '.permissions.allow' "$la_file" 2>/dev/null))"
  status=1
fi

# LA3) The edges of the accepted shape are used as written: an IPv4 host, a
#      hyphen inside a label, digits, a 63-character label.
la_label63="a$(printf '%061d' 0)z"
for la_good in 'WebFetch(domain:10.0.0.1)' 'WebFetch(domain:docs-1.example.test)' 'WebFetch(domain:1a.example.test)' "WebFetch(domain:$la_label63.example.test)"; do
  la_apply good "$la_good"
  if [[ "$la_rc" -eq 0 && "$(jq -r '.permissions.allow[2]' "$la_file" 2>/dev/null)" == "$la_good" \
    && "$(jq -r '.permissions.allow | length' "$la_file" 2>/dev/null)" == "3" ]]; then
    ok "test passed: a rule of the accepted shape is added as written ($(printf '%s' "$la_good" | head -c 48))"
  else
    fail "test failed: a rule of the accepted shape was refused or changed (rc=$la_rc: $(printf '%s' "$la_good" | head -c 48))"
    status=1
  fi
done

# LA4) Any other line fails the apply, and the live file stays as it was
#      (byte for byte, with cmp). Each value is one file's content: other
#      tools and broad rules (the ai-policy reason for the narrow shape), any
#      *, a single label, a trailing dot, a port, broken labels, blanks
#      inside, trailing text, the tool name in another case, a good line
#      before a bad one, a file over 4096 bytes, and blanks that are not
#      ASCII (U+3000, NBSP) around a rule or before a comment: only ASCII
#      blanks are trimmed, the set doctor counts with (Codex review, PR #540).
la_seed="$(cat "$off_file")"
la_long="#$(printf '%04100d' 0)"
for la_bad in \
  'Bash(git push *)' \
  'Bash(*)' \
  'Bash' \
  'mcp__pencil__*' \
  'Read(~/.ssh/**)' \
  'WebFetch' \
  'WebFetch(*)' \
  'WebFetch(domain:*)' \
  'WebFetch(domain:*.example.test)' \
  'WebFetch(domain:example.*)' \
  'WebFetch(domain:ex*mple.test)' \
  'WebFetch(domain:example)' \
  'WebFetch(domain:example.test.)' \
  'WebFetch(domain:.example.test)' \
  'WebFetch(domain:example.test:443)' \
  'WebFetch(domain:-docs.example.test)' \
  'WebFetch(domain:docs-.example.test)' \
  'WebFetch(domain:docs..example.test)' \
  "WebFetch(domain:a${la_label63}.example.test)" \
  'WebFetch(domain:[::1])' \
  'WebFetch(domain: example.test)' \
  'WebFetch(domain:example.test) extra' \
  'WebFetch(domain:example.test)WebFetch(domain:b.test)' \
  'WebFetch(url:https://example.test/*)' \
  'webfetch(domain:example.test)' \
  $'WebFetch(domain:ok.example.test)\nBash(git push *)' \
  "$la_long"$'\nWebFetch(domain:ok.example.test)' \
  $'\343\200\200# a comment led by U+3000' \
  $'\343\200\200WebFetch(domain:ok.example.test)' \
  $'WebFetch(domain:ok.example.test)\302\240'; do
  la_apply bad "$la_bad" "$la_seed"
  if [[ "$la_rc" -ne 0 ]] && cmp -s "$la_root/seed.json" "$la_file"; then
    ok "test passed: a line of another shape fails the apply and leaves settings.json alone ($(printf '%s' "$la_bad" | head -c 48 | tr '\n' '|'))"
  else
    fail "test failed: a line of another shape was accepted or settings.json changed (rc=$la_rc: $(printf '%s' "$la_bad" | head -c 48 | tr '\n' '|'))"
    status=1
  fi
done
#      A directory in the file's place fails the same way.
la_apply dir '<none>' "$la_seed"
mkdir "$la_local"
la_rc=0
render_personal_into "$DOTFILES_ROOT" "$la_root" || la_rc=$?
if [[ "$la_rc" -ne 0 ]] && cmp -s "$la_root/seed.json" "$la_file"; then
  ok "test passed: a directory in the local allow file's place fails the apply and leaves settings.json alone"
else
  fail "test failed: a directory in the local allow file's place was accepted (rc=$la_rc)"
  status=1
fi

# LA5) The error names the file and the line, never the rule: a refused
#      rule that holds a marker host, on the third line.
la_apply message '<none>'
la_marker="dotfiles-allow-probe-$$-$RANDOM"
printf '# c\nWebFetch(domain:ok.example.test)\nWebFetch(domain:*.%s.test)\n' "$la_marker" > "$la_local"
la_err="$(chezmoi --config "$la_root/chezmoi.toml" --source "$DOTFILES_ROOT" \
  --destination "$la_root/home" apply 2>&1 >/dev/null)" && la_rc=0 || la_rc=$?
if [[ "$la_rc" -ne 0 ]] && grep -Fq "claude-permissions-allow.local line 3: must be" <<< "$la_err" \
  && ! grep -Fq "$la_marker" <<< "$la_err"; then
  ok "test passed: the error names the local allow file and the line number, not the rule"
else
  fail "test failed: the error does not name the file and line, or it shows the rule (rc=$la_rc)"
  status=1
fi

# LA6) permissions is managed as a whole: a live allow with a rule from an
#      earlier apply (and one added by hand), and now no file, comes back to
#      the managed two; every other key matches the default render.
la_stale="$(jq '.permissions.allow += ["WebFetch(domain:old.example.test)", "Bash(git push *)"]' "$off_file")"
la_apply stale '<none>' "$la_stale"
if [[ "$la_rc" -eq 0 && "$(jq -c '.permissions.allow' "$la_file" 2>/dev/null)" == "$la_managed" \
  && "$(norm "$la_file")" == "$(norm "$off_file")" ]]; then
  ok "test passed: with the local allow file gone, apply brings allow back to the managed rules"
else
  fail "test failed: a stale or hand-added allow rule survived the apply, or another key changed (rc=$la_rc)"
  status=1
fi

# LA7) A local rule never reaches jq's arguments: the 9j shim, over a live
#      file with a stale managed key (diff, apply, diff again). The merged
#      file carries the rule.
la_apply argv '<none>' "$(jq '.tui = "default"' "$off_file")"
mkdir -p "$la_root/bin"
cp "$argv_root/bin/jq" "$la_root/bin/jq"
la_marker="dotfiles-allow-argv-$$-$RANDOM"
printf 'WebFetch(domain:%s.example.test)\n' "$la_marker" > "$la_local"
la_log="$la_root/jq-argv.log"
: > "$la_log"
la_rc=0
for la_step in diff apply diff; do
  JQ_ARGV_LOG="$la_log" JQ_REAL="$argv_real_jq" PATH="$la_root/bin:$PATH" \
    chezmoi --config "$la_root/chezmoi.toml" --source "$DOTFILES_ROOT" \
    --destination "$la_root/home" "$la_step" >/dev/null 2>&1 || la_rc=1
done
if [[ "$la_rc" -eq 0 ]] && grep -Fqx -- '-s' "$la_log" && ! grep -Fq -- "$la_marker" "$la_log" \
  && [[ "$(jq -r '.permissions.allow[2]' "$la_file")" == "WebFetch(domain:$la_marker.example.test)" ]]; then
  ok "test passed: a rule from the local allow file never reaches jq's arguments (diff, apply and diff again)"
else
  fail "test failed: a local rule reached jq's arguments, the jq shim did not run, or the apply failed (rc=$la_rc)"
  status=1
fi

if [[ "$status" -eq 0 ]]; then
  ok "claude settings tests passed"
fi
suite_end "$status"
