#!/usr/bin/env bash
set -euo pipefail

# Content + behavior tests for the commit-boundary git hook gates wiring
# (#196). test-render.sh fixes the managed *set* per profile; this fixes the
# *content* and *arming semantics* the enableGitHookGates capability drives,
# and proves the wiring actually routes `git commit` through the shims (the
# #121 lesson: text equality alone missed a real ssh Include-scope bug, so
# drive the rendered artifacts for real).
#
# The wiring is a TWO-KEY gate (Codex review must-1 on PR #197): the
# capability is the INTENT, and a COMPLETE agent-tools deploy in the
# destination (dispatcher + all three gates: public-safety, git-identity,
# ai-trailer; .chezmoitemplates/git-hook-gates-armed) is the READINESS. The
# dispatcher is fail-closed (exit 2) when a gate next to it is missing, so:
#   - bare destination (fresh machine): apply must succeed and must NOT render
#     any wiring — bootstrap-safe by NOT arming, never by arming a brick.
#   - partial deploy (dispatcher only): must NOT arm either (must-2: arming on
#     the dispatcher alone would still block every commit).
#   - full deploy: shims + hooks.gitconfig render with exact pinned bytes, and
#     end to end a commit runs pre-commit / prepare-commit-msg / commit-msg /
#     post-commit through the shims, a failing dispatcher blocks the commit,
#     and --no-verify bypasses it (documented best-effort limit) but not the
#     git-identity verdict in prepare-commit-msg (agent-tools#449).
#   - enableGitHookGates=false: already-applied wiring is REMOVED on the next
#     apply (template self-gate renders empty -> chezmoi prunes; a `requires:`
#     gate would leave a fail-closed shim lingering, the #184 lesson).
#   - 武装後に deploy が消えた: 同じ source の再 apply でも配線を prune する
#     (readiness 側の鍵。docs/git-hook-gates.md「配備が消えた場合」)。
#   - enableGitSigning=false must NOT disturb the gates: they live OUTSIDE
#     ~/.config/git on purpose, because chezmoiignore drops a disabled
#     module's directory subtree wholesale (.config/git belongs to
#     git-signing), which would silently unwire the gates.
# Renders into throwaway destinations; never touches the real home directory.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

# The shim stages: the git-hook-gates module's declared hooks/* paths
# (modules.yaml is the one list; #361 grew it from pre-commit / commit-msg to
# every stage the dispatcher passes through, minus the five it must not).
gate_stages=()
while IFS= read -r gate_decl; do
  case "$gate_decl" in .config/git-hook-gates/hooks/*) gate_stages+=("${gate_decl##*/}") ;; esac
done < <(module_paths git-hook-gates)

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

# The complete deploy — four scripts since agent-tools#281 added the
# git-identity gate to the pre-commit stage (#239). Must match the probe list
# in .chezmoitemplates/git-hook-gates-armed, doctor.sh and preflight.sh.
GATE_SCRIPTS=(personal-git-hook-dispatcher personal-public-safety-gate personal-git-identity-gate personal-ai-trailer-gate)
# What a machine deployed before #281 has: everything but the identity gate.
PRE_281_SCRIPTS=(personal-git-hook-dispatcher personal-public-safety-gate personal-ai-trailer-gate)

# plant_gate_deploy HOME_DIR SCRIPT...
# Simulate the agent-tools deploy in a throwaway destination home: executable
# no-op stubs at the contract path. Callers pass a subset to simulate a
# partial deploy.
plant_gate_deploy() {
  local home_dir="$1"
  shift
  local script
  mkdir -p "$home_dir/.claude/agent-tools/scripts"
  for script in "$@"; do
    printf '#!/bin/sh\nexit 0\n' > "$home_dir/.claude/agent-tools/scripts/$script"
    chmod +x "$home_dir/.claude/agent-tools/scripts/$script"
  done
}

gate_files_absent() {
  local home_dir="$1" stage
  for stage in "${gate_stages[@]}"; do
    [[ ! -e "$home_dir/.config/git-hook-gates/hooks/$stage" ]] || return 1
  done
  [[ ! -e "$home_dir/.config/git-hook-gates/hooks.gitconfig" ]]
}

section "git hook gates arming (two-key gate, #196)"

# 1) Bare destination (fresh machine, no agent-tools): apply succeeds and no
#    wiring renders. This is the must-1 fix pinned as behavior — the OLD
#    (dangerous) behavior rendered fail-closed wiring here.
bare_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-bare.XXXXXX")"
tmp_roots+=("$bare_root")
if ! render_personal_into "$DOTFILES_ROOT" "$bare_root"; then
  fail "test failed: personal apply into a bare destination did not render"
  exit 1
fi
if gate_files_absent "$bare_root/home"; then
  ok "test passed: bare destination stays unarmed (no shims, no hooks.gitconfig — a fresh machine cannot be bricked)"
else
  fail "test failed: bare destination rendered gate wiring (fail-closed brick on fresh machines — must-1 regression)"
  status=1
fi

# 2) Partial deploy (dispatcher present, gates missing): must NOT arm. The
#    dispatcher fails closed when a gate next to it is missing, so arming on
#    the dispatcher alone still bricks commits (must-2, render side).
partial_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-partial.XXXXXX")"
tmp_roots+=("$partial_root")
mkdir -p "$partial_root/home"
plant_gate_deploy "$partial_root/home" personal-git-hook-dispatcher
if ! render_personal_into "$DOTFILES_ROOT" "$partial_root"; then
  fail "test failed: personal apply with a partial deploy did not render"
  status=1
elif gate_files_absent "$partial_root/home"; then
  ok "test passed: partial deploy (dispatcher only) stays unarmed (readiness requires all four scripts)"
else
  fail "test failed: partial deploy armed the wiring (dispatcher-only readiness — must-2 regression)"
  status=1
fi

# 2a) Pre-#281 deploy (dispatcher + public-safety + ai-trailer, identity gate
#     missing): must NOT arm. A dispatcher that expects the identity gate is
#     fail-closed without it, so arming on the old three would brick every
#     commit while doctor / preflight showed green (#239).
pre281_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-pre281.XXXXXX")"
tmp_roots+=("$pre281_root")
mkdir -p "$pre281_root/home"
plant_gate_deploy "$pre281_root/home" "${PRE_281_SCRIPTS[@]}"
if ! render_personal_into "$DOTFILES_ROOT" "$pre281_root"; then
  fail "test failed: personal apply with a pre-#281 deploy did not render"
  status=1
elif gate_files_absent "$pre281_root/home"; then
  ok "test passed: pre-#281 deploy (identity gate missing) stays unarmed (readiness counts four scripts)"
else
  fail "test failed: a deploy without personal-git-identity-gate armed the wiring (three-script readiness — #239 regression)"
  status=1
fi

# 2b) Non-executable deploy (all four present, dispatcher chmod 644): must
#     NOT arm. The probe requires the owner-execute bit, the condition
#     doctor and preflight judge arming on too (#719) — a presence-only probe
#     would arm here while preflight says "will NOT arm", and the armed shim
#     then bricks every commit (Codex re-review on PR #197).
nonexec_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-nonexec.XXXXXX")"
tmp_roots+=("$nonexec_root")
mkdir -p "$nonexec_root/home"
plant_gate_deploy "$nonexec_root/home" "${GATE_SCRIPTS[@]}"
chmod 644 "$nonexec_root/home/.claude/agent-tools/scripts/personal-git-hook-dispatcher"
if ! render_personal_into "$DOTFILES_ROOT" "$nonexec_root"; then
  fail "test failed: personal apply with a non-executable dispatcher did not render"
  status=1
elif gate_files_absent "$nonexec_root/home"; then
  ok "test passed: non-executable dispatcher stays unarmed (probe requires the owner-execute bit, as doctor/preflight judge arming)"
else
  fail "test failed: non-executable dispatcher armed the wiring (presence-only probe regression)"
  status=1
fi

section "git hook gates rendered content (full deploy)"

# 3) Full deploy planted BEFORE apply: every declared shim (#361) and
#    hooks.gitconfig render with the exact expected bytes and the shims are
#    executable. The dispatcher path pins the ~/.claude deploy (the dotfiles
#    pick of record; agent-tools deploys the same bytes to both tool homes).
home_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates.XXXXXX")"
tmp_roots+=("$home_root")
mkdir -p "$home_root/home"
plant_gate_deploy "$home_root/home" "${GATE_SCRIPTS[@]}"
if ! render_personal_into "$DOTFILES_ROOT" "$home_root"; then
  fail "test failed: personal apply with a full deploy did not render"
  exit 1
fi
home="$home_root/home"
gates_dir="$home/.config/git-hook-gates"

shim_body() {
  local stage="$1"
  printf '%s\n' \
    '#!/bin/sh' \
    '# Managed by chezmoi from kosako/dotfiles (git-hook-gates, #196).' \
    '# Thin shim: gate logic lives in agent-tools (contract: docs/git-hook-gates.md' \
    '# there). Best-effort guardrail — a repo-local core.hooksPath bypasses it,' \
    '# --no-verify skips every gate but the git-identity one in prepare-commit-msg,' \
    '# and git am / an apply-backend rebase run no gate.' \
    "exec \"\$HOME/.claude/agent-tools/scripts/personal-git-hook-dispatcher\" $stage \"\$@\""
}

# Exactly the declared stages render: 23 (#361), and none of the five that
# must not have a shim (docs/git-hook-gates.md).
rendered_stages="$(cd "$gates_dir/hooks" 2>/dev/null && ls | sort)"
declared_stages="$(printf '%s\n' "${gate_stages[@]}" | sort)"
if [[ "${#gate_stages[@]}" -eq 23 && "$rendered_stages" == "$declared_stages" ]]; then
  ok "test passed: full deploy arms exactly the 23 declared shims"
else
  fail "test failed: rendered shims differ from the 23 declared stages (declared ${#gate_stages[@]}); rendered: $(tr '\n' ' ' <<< "$rendered_stages")"
  status=1
fi
for stage in reference-transaction post-index-change push-to-checkout proc-receive fsmonitor-watchman; do
  if [[ -e "$gates_dir/hooks/$stage" ]] || printf '%s\n' "${gate_stages[@]}" | grep -Fxq -- "$stage"; then
    fail "test failed: $stage must have no shim (docs/git-hook-gates.md)"
    status=1
  fi
done
for stage in "${gate_stages[@]}"; do
  shim="$gates_dir/hooks/$stage"
  if [[ ! -f "$shim" ]]; then
    fail "test failed: full deploy did not arm the $stage shim (enableGitHookGates is ON)"
    status=1
    continue
  fi
  if [[ ! -x "$shim" ]]; then
    fail "test failed: $stage shim is not executable (git silently skips a non-executable hook)"
    status=1
  fi
  if ! sh -n "$shim"; then
    fail "test failed: $stage shim does not parse as sh"
    status=1
  fi
  if diff <(shim_body "$stage") "$shim" >/dev/null; then
    ok "test passed: $stage shim renders the exact expected bytes (thin exec to the ~/.claude dispatcher, stage=$stage)"
  else
    fail "test failed: $stage shim content mismatch; rendered was:"
    cat "$shim" >&2
    status=1
  fi
done
# doctor tells an overwritten shim from the managed one by its shape
# (git_hook_shim_managed in lib-policy.sh, #615, #646): it must recognize every
# rendered shim, so a change to the template's exec line cannot turn every
# shim into "overwritten" in doctor unnoticed. A shim rendered for another
# stage must not count, so the check stays per stage.
shim_check_misses=""
for stage in "${gate_stages[@]}"; do
  git_hook_shim_managed "$gates_dir/hooks/$stage" "$stage" || shim_check_misses+=" $stage"
done
if [[ -n "$shim_check_misses" ]]; then
  fail "test failed: doctor's managed-shim check does not recognize the rendered shim of:$shim_check_misses (keep git_hook_shim_managed in lib-policy.sh in step with .chezmoitemplates/git-hook-shim)"
  status=1
elif git_hook_shim_managed "$gates_dir/hooks/pre-push" pre-commit; then
  fail "test failed: doctor's managed-shim check accepts the pre-push shim as the pre-commit one"
  status=1
else
  ok "test passed: doctor's managed-shim check recognizes all ${#gate_stages[@]} rendered shims, each for its own stage only"
fi
# The check reads the shape, not just the exec line (#646): a shim that
# keeps the line but runs anything else (an exit above it, a command after
# it, a second exec, another interpreter) is not the managed one, while
# added comments and blank lines are; an unreadable shim is 2, never 1. Only
# a space or a tab may sit before a comment's `#`: sh runs a line that starts
# with a vertical tab or a CR (Codex review on PR #651).
shape_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-shape.XXXXXX")"
tmp_roots+=("$shape_root")
shape_exec='exec "$HOME/.claude/agent-tools/scripts/personal-git-hook-dispatcher" pre-commit "$@"'
shape_misses=""
shape_case() {
  local want="$1" label="$2" got=0
  shift 2
  printf '%s\n' "$@" > "$shape_root/pre-commit"
  git_hook_shim_managed "$shape_root/pre-commit" pre-commit || got=$?
  [[ "$got" == "$want" ]] || shape_misses+="  $label -> $got (expected $want)"$'\n'
}
shape_case 0 "comments and blank lines added" '#!/bin/sh' '# a note' '' '   # indented note' "$shape_exec" ''
shape_case 1 "exit 0 above the exec line" '#!/bin/sh' 'exit 0' "$shape_exec"
shape_case 1 "a command after the exec line" '#!/bin/sh' "$shape_exec" 'echo after'
shape_case 1 "the exec line twice" '#!/bin/sh' "$shape_exec" "$shape_exec"
shape_case 1 "another interpreter line" '#!/usr/bin/false' "$shape_exec"
shape_case 1 "no interpreter line" "$shape_exec"
shape_case 1 "the exec line indented" '#!/bin/sh' "  $shape_exec"
shape_case 0 "a comment after spaces and a tab" '#!/bin/sh' $' \t# note' "$shape_exec"
shape_case 1 "a vertical tab before a #" '#!/bin/sh' $'\v# 2>/dev/null; exit 0' "$shape_exec"
shape_case 1 "a CR before a #" '#!/bin/sh' $'\r# 2>/dev/null; exit 0' "$shape_exec"
printf '#!/bin/sh\n%s' "$shape_exec" > "$shape_root/pre-commit"
shape_got=0
git_hook_shim_managed "$shape_root/pre-commit" pre-commit || shape_got=$?
[[ "$shape_got" == 0 ]] || shape_misses+="  no newline after the exec line -> $shape_got (expected 0)"$'\n'
shape_got=0
git_hook_shim_managed "$shape_root/absent" pre-commit || shape_got=$?
[[ "$shape_got" == 2 ]] || shape_misses+="  a missing file -> $shape_got (expected 2)"$'\n'
# Not as root: root reads it anyway.
if [[ "$(id -u)" != "0" ]]; then
  printf '#!/bin/sh\n%s\n' "$shape_exec" > "$shape_root/pre-commit"
  chmod 311 "$shape_root/pre-commit"
  shape_got=0
  shape_err="$(git_hook_shim_managed "$shape_root/pre-commit" pre-commit 2>&1)" || shape_got=$?
  [[ "$shape_got" == 2 && -z "$shape_err" ]] || shape_misses+="  an unreadable shim -> $shape_got, stderr '$shape_err' (expected 2, silent)"$'\n'
  chmod 644 "$shape_root/pre-commit"
fi
if [[ -z "$shape_misses" ]]; then
  ok "test passed: doctor's managed-shim check takes only #!/bin/sh, comments, blank lines and one exec line, and reports an unreadable shim as unreadable"
else
  fail "test failed: doctor's managed-shim check misreads a shim's shape:"
  printf '%s' "$shape_misses" >&2
  status=1
fi

hooks_gitconfig="$gates_dir/hooks.gitconfig"
expected_gitconfig="$(printf '%s\n' \
  '# Managed by chezmoi from kosako/dotfiles (git-hook-gates, #196).' \
  "# Read via the unconditional [include] in ~/.gitconfig. Points every repo's" \
  '# hooks at the managed shim directory; the shims run the personal gates' \
  '# (pre-commit / commit-msg, and git-identity alone in pre-merge-commit /' \
  '# prepare-commit-msg) and chain to the repo'"'"'s own .git/hooks/<stage>.' \
  '# Of the stages without a shim, the repo hooks of reference-transaction,' \
  '# post-index-change, push-to-checkout and proc-receive do not run while this' \
  '# is set (git looks for them only in the core.hooksPath directory).' \
  '# fsmonitor-watchman is unaffected: git runs it from the path in' \
  '# core.fsmonitor, not from the hooks directory (docs/git-hook-gates.md).' \
  '[core]' \
  $'\thooksPath = ~/.config/git-hook-gates/hooks')"
if [[ ! -f "$hooks_gitconfig" ]]; then
  fail "test failed: full deploy did not arm hooks.gitconfig (enableGitHookGates is ON)"
  status=1
elif [[ "$(cat "$hooks_gitconfig")" == "$expected_gitconfig" ]]; then
  ok "test passed: hooks.gitconfig renders exactly core.hooksPath -> ~/.config/git-hook-gates/hooks"
else
  fail "test failed: hooks.gitconfig content mismatch; rendered was:"
  cat "$hooks_gitconfig" >&2
  status=1
fi

# gate_wiring_armed HOME_DIR
# The fully armed state exactly as pinned above (every declared shim present,
# executable and byte-exact; hooks.gitconfig byte-exact), as a predicate for
# later cases whose precondition is "armed". `! gate_files_absent` is NOT that
# predicate: it accepts a single lingering file as armed.
gate_wiring_armed() {
  local home_dir="$1" stage shim
  for stage in "${gate_stages[@]}"; do
    shim="$home_dir/.config/git-hook-gates/hooks/$stage"
    [[ -f "$shim" && -x "$shim" ]] || return 1
    diff <(shim_body "$stage") "$shim" >/dev/null || return 1
  done
  [[ -f "$home_dir/.config/git-hook-gates/hooks.gitconfig" ]] || return 1
  [[ "$(cat "$home_dir/.config/git-hook-gates/hooks.gitconfig")" == "$expected_gitconfig" ]]
}

section "git hook gates end to end (rendered ~/.gitconfig drives the shims)"

# 4) Drive a real commit through the RENDERED artifacts: HOME is the armed
#    render home, the rendered ~/.gitconfig is the global config (its
#    unconditional include pulls hooks.gitconfig, which sets core.hooksPath),
#    and the planted dispatcher stub is swapped for a logging fake. A passing
#    dispatcher must see the four commit stages; a failing one must block the
#    commit; --no-verify must bypass pre-commit / commit-msg (the documented
#    best-effort limit), yet a failing git-identity verdict in
#    prepare-commit-msg must still block it.
if ! command -v git >/dev/null 2>&1; then
  warn "git not found, skipping end-to-end checks"
else
  # includeIf "gitdir:~/..." compares physical paths, so HOME must be the
  # physical path too (same as test-gitconfig.sh).
  home="$(cd "$home" && pwd -P)"
  fake_dispatcher="$home/.claude/agent-tools/scripts/personal-git-hook-dispatcher"
  dispatcher_log="$home/dispatcher-invocations.log"
  # FAKE_DISPATCHER_EXIT stands for the verdict of the diff / message gates
  # (public-safety, ai-trailer), so it applies to pre-commit and commit-msg;
  # FAKE_IDENTITY_EXIT stands for git-identity's, which the real dispatcher
  # also runs in pre-merge-commit and prepare-commit-msg (agent-tools#449).
  # Every other stage is a pass-through with no repo hook here, which the
  # real dispatcher ends with 0.
  cat > "$fake_dispatcher" <<EOF
#!/bin/sh
printf '%s\n' "\$1" >> "$dispatcher_log"
case "\$1" in
  pre-commit)
    [ "\${FAKE_DISPATCHER_EXIT:-0}" = 0 ] || exit "\$FAKE_DISPATCHER_EXIT"
    exit "\${FAKE_IDENTITY_EXIT:-0}" ;;
  commit-msg) exit "\${FAKE_DISPATCHER_EXIT:-0}" ;;
  pre-merge-commit | prepare-commit-msg) exit "\${FAKE_IDENTITY_EXIT:-0}" ;;
esac
exit 0
EOF
  chmod +x "$fake_dispatcher"

  # Identity so useConfigOnly resolves inside ~/src/personal (the managed
  # global config is fail-closed on identity; same fixture as test-gitconfig).
  mkdir -p "$home/.config/git" "$home/src/personal/demo"
  cat > "$home/.config/git/personal.gitconfig" <<'EOF'
[user]
	name = Dotfiles Test
	email = dotfiles-test@example.invalid
EOF

  run_git() {
    local repo="$1"
    shift
    fixture_git_env "$home" "$home/.gitconfig" \
      FAKE_DISPATCHER_EXIT="${FAKE_DISPATCHER_EXIT:-0}" \
      FAKE_IDENTITY_EXIT="${FAKE_IDENTITY_EXIT:-0}" \
      -- git -C "$repo" "$@"
  }

  # The #389 self-check (test-lib.sh) of this run_git: under a hook's
  # inherited Git environment the fixture calls stay in the fixture. Kept
  # although test-gitconfig.sh runs the same check: that one guards its own
  # run_git, and no other case here runs under an inherited environment.
  check_git_env_isolation run_git "$home" || status=1

  : > "$dispatcher_log"

  repo="$home/src/personal/demo"
  run_git "$repo" init --quiet --initial-branch=main

  if output="$(FAKE_DISPATCHER_EXIT=0 run_git "$repo" commit --allow-empty -m test 2>&1)"; then
    if [[ "$(cat "$dispatcher_log" 2>/dev/null)" == $'pre-commit\nprepare-commit-msg\ncommit-msg\npost-commit' ]]; then
      ok "test passed: a commit routes through the shims: pre-commit, prepare-commit-msg, commit-msg, post-commit (no reference-transaction)"
    else
      fail "test failed: dispatcher invocations unexpected; log was:"
      cat "$dispatcher_log" >&2 || true
      status=1
    fi
  else
    printf '%s\n' "$output" >&2
    fail "test failed: commit did not succeed with a passing dispatcher"
    status=1
  fi

  : > "$dispatcher_log"
  if output="$(FAKE_DISPATCHER_EXIT=2 run_git "$repo" commit --allow-empty -m test 2>&1)"; then
    fail "test failed: commit succeeded although the dispatcher failed (gate not on the commit path?)"
    status=1
  else
    ok "test passed: a failing dispatcher blocks the commit (fail-closed on the normal path)"
  fi

  : > "$dispatcher_log"
  if output="$(FAKE_DISPATCHER_EXIT=2 run_git "$repo" commit --no-verify --allow-empty -m test 2>&1)"; then
    if [[ "$(cat "$dispatcher_log" 2>/dev/null)" == $'prepare-commit-msg\npost-commit' ]]; then
      ok "test passed: --no-verify bypasses the diff / message gates (pre-commit / commit-msg); prepare-commit-msg and the pass-through ones still run (documented best-effort limit)"
    else
      fail "test failed: --no-verify did not skip exactly pre-commit / commit-msg; log was:"
      cat "$dispatcher_log" >&2
      status=1
    fi
  else
    printf '%s\n' "$output" >&2
    fail "test failed: --no-verify commit did not succeed"
    status=1
  fi

  # prepare-commit-msg is not skipped by --no-verify, so the git-identity gate
  # the dispatcher runs there still stops the commit (agent-tools#449, #431).
  : > "$dispatcher_log"
  if output="$(FAKE_IDENTITY_EXIT=1 run_git "$repo" commit --no-verify --allow-empty -m test 2>&1)"; then
    fail "test failed: --no-verify commit succeeded although the git-identity verdict in prepare-commit-msg failed"
    status=1
  elif [[ "$(cat "$dispatcher_log" 2>/dev/null)" == "prepare-commit-msg" ]]; then
    ok "test passed: a failing git-identity verdict in prepare-commit-msg blocks a --no-verify commit"
  else
    fail "test failed: a --no-verify commit with a failing git-identity verdict did not stop at prepare-commit-msg; log was: $(tr '\n' ' ' < "$dispatcher_log" 2>/dev/null)"
    status=1
  fi

  # A pass-through stage is on the path as well (#361): a checkout runs
  # post-checkout through its shim, and nothing else.
  : > "$dispatcher_log"
  if output="$(run_git "$repo" checkout -q -b topic 2>&1)" \
    && [[ "$(cat "$dispatcher_log" 2>/dev/null)" == "post-checkout" ]]; then
    ok "test passed: a checkout routes post-checkout through its pass-through shim"
  else
    printf '%s\n' "$output" >&2
    fail "test failed: a checkout did not run exactly post-checkout through the shims; log was: $(tr '\n' ' ' < "$dispatcher_log" 2>/dev/null)"
    status=1
  fi
fi

section "git hook gates gating (#196)"

# 5) enableGitHookGates=false REMOVES already-applied wiring on the next apply
#    — not just "does not newly create it". A lingering shim + hooksPath after
#    a cap flip would keep commits pointed at a fail-closed dispatcher, so
#    drive both applies into the SAME (fully deployed) home: cap ON renders
#    the files, cap OFF must delete every shim and hooks.gitconfig (template
#    self-gate renders empty and chezmoi prunes; a `requires:` gate would
#    miss this, #184). The cap-on precondition is gate_wiring_armed, the same
#    exact pin as case 3 (5a uses it too).
off_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-off-src.XXXXXX")"
tmp_roots+=("$off_src")
make_flipped_source "$off_src"
flip_personal_capability "$off_src/src" enableGitHookGates false

removal_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-removal.XXXXXX")"
tmp_roots+=("$removal_root")
mkdir -p "$removal_root/home"
plant_gate_deploy "$removal_root/home" "${GATE_SCRIPTS[@]}"
printf '[data]\nprofile = "personal"\n' > "$removal_root/chezmoi.toml"
apply_into_removal_home() {
  chezmoi --config "$removal_root/chezmoi.toml" \
    --source "$1" --destination "$removal_root/home" apply >/dev/null 2>&1
}
if ! apply_into_removal_home "$DOTFILES_ROOT"; then
  fail "test failed: cap-on apply into removal home did not render"
  status=1
elif ! gate_wiring_armed "$removal_root/home"; then
  fail "test failed: cap-on apply did not arm the gate wiring (removal test precondition; deploy was planted)"
  status=1
elif ! apply_into_removal_home "$off_src/src"; then
  fail "test failed: cap-off apply into removal home did not run"
  status=1
elif gate_files_absent "$removal_root/home"; then
  ok "test passed: enableGitHookGates=false removes already-applied shims and hooks.gitconfig (no lingering fail-closed wiring)"
else
  fail "test failed: enableGitHookGates=false left gate wiring lingering (a requires: gate regression?)"
  status=1
fi

# 5a) 配備が消えたら次の apply が配線を disarm する (docs/git-hook-gates.md
#     「配備が消えた場合」)。2 段 gate のもう片方: case 5 は intent (capability)
#     を落とし、ここは readiness (deploy) を落とす。source は同じまま、cap ON で
#     武装した home から agent-tools の scripts を消して再 apply すると、probe が
#     unmet → 空 render → chezmoi が全 shim と hooks.gitconfig を prune する。消えるまでの commit は
#     無い dispatcher を exec して止まるので残置は許されない。source を変えない
#     のは意図的: source が変わったときだけ再評価する probe や、render 済み target
#     を readiness と見なす probe は case 5 を通って、ここだけで落ちる。武装の
#     前提確認は gate_wiring_armed (全 shim と hooks.gitconfig を case 3 と同じ exact pin で) で取る:
#     1 file の残置を armed と誤認すると、この case の disarm 判定が空になる。
disarm_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-disarm.XXXXXX")"
tmp_roots+=("$disarm_root")
mkdir -p "$disarm_root/home"
plant_gate_deploy "$disarm_root/home" "${GATE_SCRIPTS[@]}"
if ! render_personal_into "$DOTFILES_ROOT" "$disarm_root"; then
  fail "test failed: cap-on apply into disarm home did not render"
  status=1
elif ! gate_wiring_armed "$disarm_root/home"; then
  fail "test failed: cap-on apply did not fully arm the gate wiring (disarm test precondition; deploy was planted)"
  status=1
elif ! rm -rf "$disarm_root/home/.claude/agent-tools/scripts"; then
  fail "test failed: could not remove the planted deploy (disarm test fixture)"
  status=1
elif ! render_personal_into "$DOTFILES_ROOT" "$disarm_root"; then
  fail "test failed: re-apply after the deploy removal did not render"
  status=1
elif gate_files_absent "$disarm_root/home"; then
  ok "test passed: a removed agent-tools deploy disarms already-applied shims and hooks.gitconfig on the next apply (readiness alone un-arms, same source)"
else
  fail "test failed: re-apply after the deploy removal left gate wiring lingering (sticky readiness probe or prune regression?)"
  status=1
fi

# 6) Independence from git-signing: the gates live OUTSIDE ~/.config/git on
#    purpose — that directory belongs to the git-signing module, and
#    chezmoiignore drops a disabled module's directory subtree WHOLESALE, so
#    gates placed under it would silently unwire when signing is off. Pin the
#    placement: with enableGitSigning=false (and a full deploy) the gates must
#    still arm, fully: gate_wiring_armed checks every declared shim and
#    hooks.gitconfig against case 3's exact bytes, so one shim lost to the
#    flip fails here.
signing_off_src="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-signoff.XXXXXX")"
tmp_roots+=("$signing_off_src")
make_flipped_source "$signing_off_src"
flip_personal_capability "$signing_off_src/src" enableGitSigning false

signing_off_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-signoff-home.XXXXXX")"
tmp_roots+=("$signing_off_root")
mkdir -p "$signing_off_root/home"
plant_gate_deploy "$signing_off_root/home" "${GATE_SCRIPTS[@]}"
if ! render_personal_into "$signing_off_src/src" "$signing_off_root"; then
  fail "test failed: enableGitSigning=false apply did not render"
  status=1
elif gate_wiring_armed "$signing_off_root/home" \
  && [[ ! -e "$signing_off_root/home/.config/git/signing.gitconfig" ]]; then
  ok "test passed: enableGitSigning=false keeps the gates armed (placement outside ~/.config/git is load-bearing)"
else
  fail "test failed: enableGitSigning=false disturbed the gate wiring (were the gates moved under ~/.config/git?)"
  status=1
fi

section "observer read form (doctor / preflight)"

# 7) doctor and preflight read core.hooksPath as git does, with the includes.
#    The managed value lives in the INCLUDED hooks.gitconfig, and a
#    `git config --get` that names a scope skips the includes by default, so
#    a correctly wired machine then misreports as unwired (found in the #196
#    live smoke: wiring worked, the observers said "not set"). The read is
#    git_config_outside_repo's (#767), through git_path_setting: pinned here
#    are that both observers use it, that it follows an include, and that no
#    read of their own is left.
for observer in doctor preflight; do
  if grep -Fq 'git_path_setting core.hooksPath' "$SCRIPT_DIR/$observer.sh" \
    && ! grep -Eq '^[^#]*git(_config_outside_repo| config) .*core\.hooksPath' "$SCRIPT_DIR/$observer.sh"; then
    ok "test passed: $observer reads core.hooksPath through git_path_setting"
  else
    fail "test failed: $observer must read core.hooksPath through git_path_setting (another read misses the include and misreports a wired machine as unwired)"
    status=1
  fi
done
hp_home="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-hooks-path.XXXXXX")"
printf '[include]\n\tpath = included.gitconfig\n' > "$hp_home/.gitconfig"
printf '[core]\n\thooksPath = /included/hooks\n' > "$hp_home/included.gitconfig"
# hp_reads [VAR=value] — git's exit status, and what it answered, whatever
# variables of git's this test was started with.
hp_reads() (
  unset XDG_CONFIG_HOME ${!GIT_@}
  export HOME="$hp_home" GIT_CONFIG_GLOBAL="$hp_home/.gitconfig" GIT_CONFIG_NOSYSTEM=1
  [[ $# -eq 0 ]] || export "${1?}"
  git_config_outside_repo --get core.hooksPath
  printf '%s\n' "$git_config_rc:${git_config_records[*]-}"
)
if [[ "$(hp_reads)" == 0:/included/hooks ]]; then
  ok "test passed: git_config_outside_repo follows an include"
else
  fail "test failed: git_config_outside_repo must follow an include"
  status=1
fi
# GIT_CONFIG makes `git config`, and no other git command, read another file.
printf '[core]\n\thooksPath = /only/git-config/hooks\n' > "$hp_home/other.gitconfig"
if [[ "$(hp_reads GIT_CONFIG="$hp_home/other.gitconfig")" == 0:/included/hooks ]]; then
  ok "test passed: git_config_outside_repo reads what git reads, not the file GIT_CONFIG names"
else
  fail "test failed: git_config_outside_repo must not read the file GIT_CONFIG names"
  status=1
fi
rm -rf "$hp_home"

# 7b) preflight judges "apply arms" on the arming probe's own condition
#     (git_hook_gate_script_armable: a regular file with the owner-execute
#     bit, #719), so for each deploy shape its verdict before apply must be
#     what the render then does. The shapes sit where the owner-execute bit
#     and running the file could part ways: the dispatcher at 0500 (owner
#     bits only: arms), at 0100 (owner execute without read: arms, and
#     preflight says commits would then fail, since ruby cannot read it;
#     root reads it, so there it is complete), at 0611 (execute for group
#     and other only: does not arm, even for root, who could run it), and
#     linked to a file of another user that has the owner bit but that this
#     user cannot execute (arms, and commits would fail; skipped where the
#     host has no such file). The linked file is never run: nothing here
#     commits.
# arming_prediction HOME — preflight's apply-impact verdict on HOME: "arm"
# (deploy complete), "arm-unrunnable" (apply arms what this user cannot
# run), "no" (apply will NOT arm), or "unclear" (none or several of them, or
# a failed run).
arming_prediction() {
  local out rc=0 said="" n=0
  out="$(env -i PATH="$PATH" HOME="$1" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || rc=$?
  if grep -Fq "[ok] agent-tools deploy complete: apply arms the commit gates" <<< "$out"; then
    said=arm
    n=$((n + 1))
  fi
  if grep -Fq "[warn] agent-tools deploy not readable and executable by the current user: apply WILL arm the commit gates" <<< "$out"; then
    said=arm-unrunnable
    n=$((n + 1))
  fi
  if grep -Fq "[warn] agent-tools deploy incomplete: apply will NOT arm the commit gates" <<< "$out"; then
    said=no
    n=$((n + 1))
  fi
  if [[ "$rc" -ne 0 || "$n" -ne 1 ]]; then
    printf '%s\n' "$out" >&2
    said=unclear
  fi
  printf '%s\n' "$said"
}
for arm_case in complete owner-only owner-exec-only group-other-only other-owner; do
  arm_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-git-hook-gates-arm.XXXXXX")"
  tmp_roots+=("$arm_root")
  mkdir -p "$arm_root/home"
  plant_gate_deploy "$arm_root/home" "${GATE_SCRIPTS[@]}"
  arm_dispatcher="$arm_root/home/.claude/agent-tools/scripts/personal-git-hook-dispatcher"
  case "$arm_case" in
    complete) arm_want=arm ;;
    owner-only)
      chmod 0500 "$arm_dispatcher"
      arm_want=arm
      ;;
    owner-exec-only)
      chmod 0100 "$arm_dispatcher"
      if [[ -r "$arm_dispatcher" ]]; then
        arm_want=arm
      else
        arm_want=arm-unrunnable
      fi
      ;;
    group-other-only)
      chmod 0611 "$arm_dispatcher"
      arm_want=no
      ;;
    other-owner)
      if ! arm_target="$(other_owner_exec_file)"; then
        item "skipped: arming prediction with a dispatcher of another user (no file of another user with the owner-execute bit that this user cannot execute: root, or none on this host)"
        continue
      fi
      rm -f "$arm_dispatcher"
      ln -s "$arm_target" "$arm_dispatcher"
      arm_want=arm-unrunnable
      ;;
  esac
  arm_said="$(arming_prediction "$arm_root/home")"
  if ! render_personal_into "$DOTFILES_ROOT" "$arm_root"; then
    fail "test failed: personal apply with the $arm_case deploy did not render"
    status=1
    continue
  fi
  if gate_wiring_armed "$arm_root/home"; then
    arm_rendered=arm
  elif gate_files_absent "$arm_root/home"; then
    arm_rendered=no
  else
    arm_rendered=partial
  fi
  if [[ "$arm_said" == "$arm_want" && "${arm_said%-unrunnable}" == "$arm_rendered" ]]; then
    ok "test passed: $arm_case deploy -> preflight says $arm_said and the render is $arm_rendered"
  else
    fail "test failed: $arm_case deploy -> preflight said $arm_said (want $arm_want), the render is $arm_rendered"
    status=1
  fi
done

# 8) The four-script readiness list must stay identical in the arming
#    template, doctor.sh, preflight.sh and this test's GATE_SCRIPTS (#307):
#    a list cut short in one observer would report a partial deploy as ready
#    while the template refuses to arm (or the reverse). Static pin; doctor's
#    and preflight's behaviour on partial deploys is pinned in test-doctor.sh
#    (HG) and test-preflight.sh.
parity_template="$(grep -F 'range list "personal-' "$DOTFILES_ROOT/.chezmoitemplates/git-hook-gates-armed" | grep -o 'personal-[a-z-]*' | tr '\n' ' ')"
parity_doctor="$(grep -E '^hook_gates_scripts=\(' "$SCRIPT_DIR/doctor.sh" | grep -o 'personal-[a-z-]*' | tr '\n' ' ')"
parity_preflight="$(grep -E '^  for hook_gates_script in personal-' "$SCRIPT_DIR/preflight.sh" | grep -o 'personal-[a-z-]*' | tr '\n' ' ')"
parity_test="${GATE_SCRIPTS[*]} "
if [[ -n "$parity_template" && "$parity_template" == "$parity_doctor" \
  && "$parity_template" == "$parity_preflight" && "$parity_template" == "$parity_test" ]]; then
  ok "test passed: the four-script readiness list is identical in the template, doctor, preflight and this test"
else
  printf 'template:  %s\ndoctor:    %s\npreflight: %s\ntest:      %s\n' \
    "$parity_template" "$parity_doctor" "$parity_preflight" "$parity_test" >&2
  fail "test failed: the readiness list differs between the template, doctor, preflight and this test"
  status=1
fi

if [[ "$status" -eq 0 ]]; then
  ok "git hook gates tests passed"
fi
suite_end "$status"
