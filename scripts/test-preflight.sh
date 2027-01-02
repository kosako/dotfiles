#!/usr/bin/env bash
set -euo pipefail

# Behavior tests for preflight.sh (#150 — it had none and never ran in CI).
# Hermetic: a fixture HOME per case; the repo itself is only copied for the
# one case that needs broken policy data. Contract under test: report-only
# (exit 0 whatever the host looks like) except a failing policy validation,
# plus the apply-impact warnings that protect an existing host from a
# surprising first apply.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

status=0

fixture_home="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-preflight-test.XXXXXX")"
trap 'rm -rf "$fixture_home"' EXIT

# profile_paths PROFILE — "MODULE PATH" for every path its active modules
# declare; profile_path_count PROFILE — how many.
profile_paths() {
  local module path
  while IFS= read -r module; do
    [[ -n "$module" ]] || continue
    module_active_for_profile "$1" "$module" || continue
    while IFS= read -r path; do
      [[ -z "$path" ]] || printf '%s %s\n' "$module" "$path"
    done < <(module_paths "$module")
  done < <(known_modules)
}
profile_path_count() {
  profile_paths "$1" | wc -l | tr -d ' '
}
# hook_files_line — the files of git-hook-gates, as preflight lists them.
hook_files_line() {
  module_paths git-hook-gates | sed 's|^\.config/git-hook-gates/||' | paste -s -d , - | sed 's/,/, /g'
}

# 1. An empty home stays report-only: exit 0, no apply-impact warnings, and
#    ~/.config itself is reported absent (apply creates it at 0700). Case 7
#    checks that no run on this home left anything in it.
#    The yq in front counts the run's yq processes (kept outside the empty
#    home): preflight's lookups read the policy memo loaded after its
#    policy gate (#695), 20 in #695 with its validate-policy child; without
#    the memo, 43.
empty_home="$fixture_home/empty"
mkdir -p "$empty_home"
write_count_yq "$fixture_home/count-yq"
: > "$fixture_home/yq-calls"
if pf_out="$(PATH="$fixture_home/count-yq:$PATH" YQ_CALLS="$fixture_home/yq-calls" HOME="$empty_home" \
  "$SCRIPT_DIR/preflight.sh" personal 2>&1)"; then
  if grep -Fq "preflight profile: personal" <<< "$pf_out" \
    && grep -Fxq "[ok] no file of your own at the $(profile_path_count personal) paths apply manages for profile personal (0 already placed by this repo)" <<< "$pf_out" \
    && ! grep -Fq "replaces" <<< "$(sed 's/files apply replaces//' <<< "$pf_out")"; then
    pass "empty home: exit 0, no apply-impact warnings, and the paths looked at are counted"
  else
    printf '%s\n' "$pf_out" >&2
    miss "empty home should report cleanly without replace warnings"
  fi
  if grep -Fxq "[info] - $empty_home/.config absent; apply will create it at 0700" <<< "$pf_out"; then
    pass "empty home: an absent ~/.config is reported as created at 0700"
  else
    printf '%s\n' "$pf_out" >&2
    miss "empty home must report that apply creates ~/.config at 0700"
  fi
else
  printf '%s\n' "$pf_out" >&2
  miss "preflight must exit 0 on an empty home (report-only)"
fi
pf_yq_gate="$(ci_gate yq_batch_ready)"
pf_yq_calls="$(wc -c < "$fixture_home/yq-calls" | tr -d ' ')"
if [[ "$pf_yq_gate" == fail ]]; then
  miss "yq $(yq_version_text) is older than 4.54.1 on CI, so preflight's yq count was not checked (#695)"
elif [[ "$pf_yq_gate" == skip ]]; then
  item "yq $(yq_version_text) is older than 4.54.1: the batched policy reads fall back to per-entry reads, and preflight's yq count was not checked (#695)"
elif [[ "$pf_yq_calls" -le 24 ]]; then
  pass "empty home: preflight personal starts $pf_yq_calls yq processes (at most 24), its lookups reading the policy memo"
else
  miss "empty home: preflight personal started $pf_yq_calls yq processes (want at most 24): its lookups did not read the policy memo (#695)"
fi

# 2. shell-extra apply impact (personal manages the shell files): an existing
#    ~/.zshrc warns with the .local pointer; .zshenv and starship.toml carry
#    their special no-local-override wording.
shell_home="$fixture_home/shell"
mkdir -p "$shell_home/.config"
printf '# existing\n' > "$shell_home/.zshrc"
printf '# existing\n' > "$shell_home/.zshenv"
printf '# existing\n' > "$shell_home/.config/starship.toml"
if pf_out="$(HOME="$shell_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)"; then
  if grep -Fq ".zshrc — apply (shell-extra) replaces it; move machine-specific lines to ~/.zshrc.local" <<< "$pf_out" \
    && grep -Fq ".zshenv has no ~/.zshenv.local" <<< "$pf_out" \
    && grep -Fq "starship has no local override" <<< "$pf_out"; then
    pass "shell-extra: existing shell files warn with the right override pointers"
  else
    printf '%s\n' "$pf_out" >&2
    miss "shell-extra apply-impact warnings missing or wrong"
  fi
else
  printf '%s\n' "$pf_out" >&2
  miss "preflight must exit 0 with existing shell files"
fi

# 3. A path whose module the profile does not carry is a left-as-is item,
#    not a replace warning. work has no ssh-1password module, so an existing
#    ~/.ssh/config exercises the unmanaged branch (shell files are managed by
#    work since the #146 profile merge, so they no longer fit this case).
unmanaged_home="$fixture_home/unmanaged"
mkdir -p "$unmanaged_home/.ssh"
printf 'Host canary-host\n' > "$unmanaged_home/.ssh/config"
if pf_out="$(HOME="$unmanaged_home" "$SCRIPT_DIR/preflight.sh" work 2>&1)"; then
  if grep -Fxq "[info] - not managed for profile work, left as they are: $unmanaged_home/.ssh/config" <<< "$pf_out" \
    && ! grep -Fq "apply (ssh-1password) replaces it" <<< "$pf_out"; then
    pass "unmanaged module path: existing ssh config is a left-as-is item"
  else
    printf '%s\n' "$pf_out" >&2
    miss "unmanaged module path must not warn about replacing ssh config"
  fi
else
  printf '%s\n' "$pf_out" >&2
  miss "preflight must exit 0 for work"
fi

# 4. ssh-1password apply impact: an existing ~/.ssh/config warns with the
#    config.local pointer; a present config.local is reported by existence
#    only (its contents never echo).
ssh_home="$fixture_home/ssh"
mkdir -p "$ssh_home/.ssh"
printf 'Host canary-host\n  User canary-user\n' > "$ssh_home/.ssh/config"
printf 'Host secret-canary\n' > "$ssh_home/.ssh/config.local"
if pf_out="$(HOME="$ssh_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)"; then
  if grep -Fq "apply (ssh-1password) replaces it; move machine-specific hosts to ~/.ssh/config.local" <<< "$pf_out" \
    && grep -Fq "local override present" <<< "$pf_out" \
    && ! grep -Fq "secret-canary" <<< "$pf_out"; then
    pass "ssh: replace warning + local-override presence, contents never echoed"
  else
    printf '%s\n' "$pf_out" >&2
    miss "ssh apply-impact warning wrong, or config.local contents leaked"
  fi
else
  printf '%s\n' "$pf_out" >&2
  miss "preflight must exit 0 with an existing ssh config"
fi

# 5. ~/.config permission: 0755 warns about the 0700 change; 0700 is ok.
perm_home="$fixture_home/perm"
mkdir -p "$perm_home/.config"
chmod 755 "$perm_home/.config"
if pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)"; then
  if grep -Fq "mode is 755; apply manages it at 0700" <<< "$pf_out"; then
    pass "config dir at 0755 warns about the 0700 change"
  else
    printf '%s\n' "$pf_out" >&2
    miss "0755 config dir should warn about the mode change"
  fi
else
  printf '%s\n' "$pf_out" >&2
  miss "preflight must exit 0 with a 0755 config dir"
fi
chmod 700 "$perm_home/.config"
if pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)"; then
  if grep -Fq "mode already 0700" <<< "$pf_out"; then
    pass "config dir at 0700 reports ok"
  else
    printf '%s\n' "$pf_out" >&2
    miss "0700 config dir should report ok"
  fi
else
  printf '%s\n' "$pf_out" >&2
  miss "preflight must exit 0 with a 0700 config dir"
fi
# A symlink: the diff it names is of that directory alone. A bare chezmoi diff
# shows every drifted file, a ~/.npmrc with a credential among them (#767).
mv "$perm_home/.config" "$perm_home/config-target"
ln -s "$perm_home/config-target" "$perm_home/.config"
pf_rc=0
pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] \
  && grep -Fxq "[warn] $perm_home/.config is a symlink; apply may replace or follow it (verify with: chezmoi diff $(shell_quote_safe "$perm_home/.config"))" <<< "$pf_out"; then
  pass "a symlinked config dir is warned, with a diff of that directory alone"
else
  printf '%s\n' "$pf_out" >&2
  miss "a symlinked config dir should be warned with a diff of that directory alone (exit $pf_rc)"
fi
rm -f "$perm_home/.config"
mv "$perm_home/config-target" "$perm_home/.config"
# A stat that fails gave no mode, whatever it printed (Codex review on PR
# #778).
pf_badstat="$fixture_home/bad-stat"
mkdir "$pf_badstat"
printf '#!/bin/sh\necho 700\nexit 1\n' > "$pf_badstat/stat"
chmod +x "$pf_badstat/stat"
pf_rc=0
pf_out="$(HOME="$perm_home" PATH="$pf_badstat:$PATH" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" \
  "[warn] the mode of $perm_home/.config could not be read; apply manages it at 0700 (private_dot_config)" ! "mode already 0700" "mode is 700"; then
  pass "a mode that stat printed before it failed is not used"
else
  miss "a stat that fails must leave the mode of ~/.config unread (exit $pf_rc)"
fi
rm -rf "$pf_badstat"
# A link that leads nowhere is not "absent" either: apply replaces it (#767).
ln -s none "$perm_home/.npmrc"
pf_rc=0
pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" "[warn] exists: $perm_home/.npmrc — apply (supply-chain-npm) replaces it; registry credentials and settings of your own do not stay (see docs/supply-chain-npm.md); open the file yourself rather than its diff, which shows them" ! "$perm_home/.gitconfig"; then
  pass "a link that leads nowhere is there, a missing file is not named"
else
  miss "a link that leads nowhere should be reported as there (exit $pf_rc)"
fi
rm -f "$perm_home/.npmrc"
# A file that comes in between the two looks at its path is there, and a
# ~/.config that is a file is neither absent nor a directory (Codex review on
# PR #778).
pf_late="$fixture_home/.dotfiles-late"
copy_repo_fixture "$pf_late"
sed 's/^section "files apply replaces"$/path_state() { echo file; }; &/' "$SCRIPT_DIR/preflight.sh" > "$pf_late/scripts/preflight.sh"
rmdir "$perm_home/.config"
: > "$perm_home/.config"
pf_rc=0
pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
pf_late_out="$(HOME="$perm_home" "$pf_late/scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] \
  && expect_report "$pf_out" "[warn] $perm_home/.config is not a directory, and apply needs one there: move it away first" ! "$perm_home/.config absent" \
  && expect_report "$pf_late_out" "~[warn] exists: $perm_home/.npmrc — " ! "no file of your own"; then
  pass "a file in the place of ~/.config, and one that is there at the second look, are not absent"
else
  miss "a file in the place of ~/.config or one found at the second look was called absent (exit $pf_rc)"
fi
rm -f "$perm_home/.config"
# So is a pipe. What ~/.config is comes from one look: a directory that goes
# after it has no mode to read, and is not called something else.
mkfifo "$perm_home/.config"
pf_rc=0
pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
rm -f "$perm_home/.config"
sed 's/^config_dir="$HOME\/.config"$/&; path_state() { echo directory; }/' "$SCRIPT_DIR/preflight.sh" > "$pf_late/scripts/preflight.sh"
pf_late_out="$(HOME="$perm_home" "$pf_late/scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] \
  && expect_report "$pf_out" "[warn] $perm_home/.config is not a directory, and apply needs one there: move it away first" ! "the mode of $perm_home/.config" \
  && expect_report "$pf_late_out" "[warn] the mode of $perm_home/.config could not be read; apply manages it at 0700 (private_dot_config)" ! "is not a directory" "$perm_home/.config absent"; then
  pass "a pipe in the place of ~/.config is no directory, and a directory that goes after the look is not called something else"
else
  miss "a pipe in the place of ~/.config must be told, and a directory that went after the look must not be called something else (exit $pf_rc)"
fi
[[ -d "$perm_home/.config" ]] || mkdir -m 700 "$perm_home/.config"
# A list of the managed paths that breaks off is no list: nothing of it is
# used, and no ok is said (#768).
sed 's/^section "files apply replaces"$/managed_module_paths() { printf "supply-chain-npm\\t.npmrc\\n"; return 1; }; &/' "$SCRIPT_DIR/preflight.sh" > "$pf_late/scripts/preflight.sh"
pf_rc=0
pf_out="$(HOME="$perm_home" "$pf_late/scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" \
  "[warn] the list of the paths apply manages could not be read, so which files it replaces is not checked" ! "no file of your own" "paths apply manages for profile"; then
  pass "a list of the managed paths that cannot be read leaves no ok"
else
  miss "a list of the managed paths that cannot be read must be reported as not checked (exit $pf_rc)"
fi
# What placed_by_this_repo and module_active_for_profile answer when a read
# fails: no header, whatever came before the failure, and 2 (not told), never
# 1 (not active); a match needs no other program.
printf '# Managed by chezmoi from kosako/dotfiles (test).\n' > "$fixture_home/header-file"
pf_told=""
placed_by_this_repo "$fixture_home/header-file" || pf_told="$pf_told header"
(head() { command head "$@"; return 1; }; placed_by_this_repo "$fixture_home/header-file") && pf_told="$pf_told head"
# pf_active RC MODULE — module_active_for_profile, with the functions the
# subshell around it has replaced, returns RC for personal.
pf_active() {
  local rc=0
  module_active_for_profile personal "$2" || rc=$?
  [[ "$rc" -eq "$1" ]]
}
(grep() { return 2; }; pf_active 0 git-profile && pf_active 1 no-such-module) || pf_told="$pf_told grep"
(profile_modules() { printf 'git-profile\n'; return 1; }; pf_active 2 git-profile) || pf_told="$pf_told modules"
(module_requires() { return 1; }; pf_active 2 git-profile) || pf_told="$pf_told requires"
(capability_value() { return 1; }; pf_active 2 supply-chain-npm) || pf_told="$pf_told capability"
rm -f "$fixture_home/header-file"
if [[ -z "$pf_told" ]]; then
  pass "a read that fails gives no header and no inactive module"
else
  miss "a read that fails must give neither a header nor an inactive module:$pf_told"
fi
# Nor is a module whose policy cannot be read one the profile does not use:
# it is named, its file is not called left as it is, and no ok is said, with
# or without another file to tell.
printf 'own\n' > "$perm_home/.gitconfig"
sed 's/^section "files apply replaces"$/capability_value() { [[ "$2" != npmHardeningMode ]] || return 1; printf "true\\n"; }; &/' "$SCRIPT_DIR/preflight.sh" > "$pf_late/scripts/preflight.sh"
printf 'own\n' > "$perm_home/.npmrc"
pf_rc=0
pf_out="$(HOME="$perm_home" "$pf_late/scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
rm -f "$perm_home/.gitconfig"
pf_late_out="$(HOME="$perm_home" "$pf_late/scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
rm -f "$perm_home/.npmrc"
pf_unread="[warn] whether profile personal uses these modules could not be read, so which of their files apply replaces is not checked: supply-chain-npm"
if [[ "$pf_rc" -eq 0 ]] \
  && expect_report "$pf_out" "$pf_unread" "~[warn] exists: $perm_home/.gitconfig — apply (git-profile) replaces it; " ! "left as they are" "$perm_home/.npmrc" "no file of your own" \
  && expect_report "$pf_late_out" "$pf_unread" ! "left as they are" "$perm_home/.npmrc" "no file of your own"; then
  pass "a module whose policy cannot be read is not called inactive, and leaves no ok"
else
  miss "a module whose policy cannot be read must be reported as not checked (exit $pf_rc)"
fi
# The sections on the global gitignore and the git hook gates say so too,
# and do not call the module inactive or the gates off.
sed 's/^section "files apply replaces"$/module_requires() { [[ "$1" != git-hook-gates ]] || return 1; }; &/; s/^git_ignore_rc=0$/module_requires() { return 1; }; &/' "$SCRIPT_DIR/preflight.sh" > "$pf_late/scripts/preflight.sh"
pf_rc=0
pf_out="$(HOME="$perm_home" "$pf_late/scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
sed 's/^hook_gates_module=0$/&; capability_value() { return 1; }/; s/^corepack_mode=.*/corepack_mode=""/' "$SCRIPT_DIR/preflight.sh" > "$pf_late/scripts/preflight.sh"
pf_late_out="$(HOME="$perm_home" "$pf_late/scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
pf_unread="[warn] whether apply arms the commit gates is not checked: what profile personal says about git-hook-gates could not be read"
if [[ "$pf_rc" -eq 0 ]] \
  && expect_report "$pf_out" "$pf_unread" \
    "[warn] whether core.excludesFile leads git away from the managed $perm_home/.config/git/ignore is not checked: whether profile personal uses git-ignore could not be read" \
    ! "dangling capability" "git hook gates disabled" "agent-tools deploy" \
  && expect_report "$pf_late_out" "$pf_unread" ! "dangling capability" "git hook gates disabled" "agent-tools deploy"; then
  pass "a policy that cannot be read is not checked in the sections on the gitignore and the git hook gates"
else
  miss "the sections on the gitignore and the git hook gates must say that the policy could not be read (exit $pf_rc)"
fi
rm -rf "$pf_late"
# A file in a directory that cannot be entered is not "absent" (#767).
if [[ "$(id -u)" != "0" ]]; then # root enters it anyway
  chmod 000 "$perm_home"
  pf_rc=0
  pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
  chmod 700 "$perm_home"
  if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" \
    "[warn] whether $perm_home/.config exists cannot be told" \
    "[warn] whether $perm_home/.gitconfig exists cannot be told — apply (git-profile) replaces a file there" \
    "[warn] whether these exist under $perm_home/.config/git-hook-gates cannot be told: $(hook_files_line) — apply (git-hook-gates) replaces a file there (see docs/git-hook-gates.md)" \
    "[info] - paths apply manages for profile personal: $(profile_path_count personal), of which already placed by this repo: 0, not told: $(profile_path_count personal)" \
    ! "$perm_home/.config absent" "no file of your own" "exists: $perm_home"; then
    pass "a ~/.config in a home that cannot be entered is not called absent"
  else
    miss "a ~/.config in a home that cannot be entered should be reported as unknown (exit $pf_rc)"
  fi
  mkdir "$perm_home/.config/git"
  chmod 000 "$perm_home/.config/git"
  pf_rc=0
  pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" \
    "[warn] whether $perm_home/.config/git/config exists cannot be told" \
    "[warn] whether $perm_home/.config/git/ignore exists cannot be told — apply (git-ignore) replaces a file there" \
    "[warn] whether the identity file $perm_home/.config/git/work.gitconfig exists cannot be told" \
    "[info] - paths apply manages for profile personal: $(profile_path_count personal), of which already placed by this repo: 0, not told: $(profile_paths personal | grep -c ' \.config/git/')" \
    ! "absent: $perm_home/.config/git/" "no file of your own" "$perm_home/.npmrc"; then
    pass "files in a directory that cannot be entered are not called absent"
  else
    miss "files in a directory that cannot be entered must not be called absent (exit $pf_rc)"
  fi
  # work does not manage ~/.config/git/ignore: only its presence is told.
  pf_rc=0
  pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" work 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" \
    "~[warn] whether these exist cannot be told (not managed for profile work): $perm_home/.config/git/ignore, " \
    ! "no file of your own" "whether $perm_home/.config/git/ignore exists"; then
    pass "a gitignore this profile does not manage, in a directory that cannot be entered, is reported as unknown"
  else
    miss "work should report that it cannot tell whether the gitignore exists (exit $pf_rc)"
  fi
  chmod 700 "$perm_home/.config/git"
  rmdir "$perm_home/.config/git"
fi

# 5b. git-ignore apply impact (#248): personal manages ~/.config/git/ignore
#     (git's default global excludes file), so an existing one warns with the
#     .git/info/exclude pointer, and a redirected core.excludesFile warns
#     WITHOUT showing its value; an explicitly empty one has its own wording. work
#     does not list the module: left-as-is item. The runs are hermetic
#     (`env -i` with PATH, HOME and GIT_CONFIG_NOSYSTEM only), so the
#     developer shell's GIT_CONFIG_GLOBAL / XDG_CONFIG_HOME and the host's
#     system gitconfig cannot leak into the fixture (Codex review).
gi_home="$fixture_home/gitignore"
mkdir -p "$gi_home/.config/git"
printf '# host patterns\n' > "$gi_home/.config/git/ignore"
gi_canary="$gi_home/canary-excludes-7c1d"
printf '[core]\n\texcludesFile = %s\n' "$gi_canary" > "$gi_home/.gitconfig"
if pf_out="$(env -i PATH="$PATH" HOME="$gi_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)"; then
  if grep -Fq "$gi_home/.config/git/ignore — apply (git-ignore) replaces it; git reads one global excludes file (no .local), so move host-specific patterns to each repo's .git/info/exclude first" <<< "$pf_out" \
    && grep -Fq "core.excludesFile is set (value not shown; global or system config)" <<< "$pf_out" \
    && ! grep -Fq "$gi_canary" <<< "$pf_out"; then
    pass "git-ignore: existing global ignore warns with the exclude pointer; a set core.excludesFile warns without its value"
  else
    printf '%s\n' "$pf_out" >&2
    miss "git-ignore apply-impact warnings missing, wrong, or leaking the excludesFile value"
  fi
else
  printf '%s\n' "$pf_out" >&2
  miss "preflight must exit 0 with an existing global gitignore"
fi
# The managed path itself and an alias of the same file must not redirect
# (#392). The exact path is already named by the apply-impact report; pin
# the entire config-status line to prove that it does not disclose the
# setting again.
ln -s "$gi_home/.config/git/ignore" "$gi_home/canary-managed-alias-392"
for gi_same in "$gi_home/.config/git/ignore" "$gi_home/canary-managed-alias-392"; do
  printf '[core]\n\texcludesFile = %s\n' "$gi_same" > "$gi_home/.gitconfig"
  if pf_out="$(env -i PATH="$PATH" HOME="$gi_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
    && grep -Fxq "[ok] core.excludesFile points at the managed global gitignore (value not shown)" <<< "$pf_out" \
    && ! grep -Fq "core.excludesFile is set (value not shown" <<< "$pf_out" \
    && ! grep -Fq "canary-managed-alias-392" <<< "$pf_out"; then
    pass "git-ignore: managed path or same-file alias does not warn about redirecting"
  else
    printf '%s\n' "${pf_out:-<no output>}" >&2
    miss "git-ignore: managed path and same-file alias must not redirect or disclose the setting"
  fi
done
printf '[core]\n\texcludesFile =\n' > "$gi_home/.gitconfig"
if pf_out="$(env -i PATH="$PATH" HOME="$gi_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fq "core.excludesFile is explicitly empty (global or system config) — git reads no global excludes file" <<< "$pf_out" \
  && ! grep -Fq "core.excludesFile is set (value not shown" <<< "$pf_out"; then
  pass "git-ignore: an explicitly empty core.excludesFile gets its own warning (not the set/redirect one)"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "explicitly empty core.excludesFile must warn that git reads no global excludes file"
fi
rm -f "$gi_home/.gitconfig"
if pf_out="$(env -i PATH="$PATH" HOME="$gi_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" work 2>&1)"; then
  if grep -Fxq "[info] - not managed for profile work, left as they are: $gi_home/.config/git/ignore" <<< "$pf_out" \
    && ! grep -Fq "apply (git-ignore) replaces it" <<< "$pf_out"; then
    pass "git-ignore: work leaves an existing global ignore as-is"
  else
    printf '%s\n' "$pf_out" >&2
    miss "work must report the existing global ignore as left-as-is, not replaced"
  fi
else
  printf '%s\n' "$pf_out" >&2
  miss "preflight must exit 0 for work with an existing global gitignore"
fi

# 5c. Every path an active module declares (#768): a file of one's own at
#     each is named once, with its module, on personal and on work, so a new
#     module needs no code in preflight; the files of the git hook gates are
#     one line that names each. A link to nothing counts as a file (dev-tunnel here).
for rp_profile in personal work; do
  rp_home="$fixture_home/replace-$rp_profile"
  rp_paths="$(profile_paths "$rp_profile")"
  while read -r rp_module rp_path; do
    mkdir -p "$rp_home/$(dirname "$rp_path")"
    if [[ "$rp_module" == dev-tunnel ]]; then
      ln -s "$rp_home/no-such-command" "$rp_home/$rp_path"
    else
      printf 'own canary-5c\n' > "$rp_home/$rp_path"
    fi
  done <<< "$rp_paths"
  if ! rp_out="$(HOME="$rp_home" "$SCRIPT_DIR/preflight.sh" "$rp_profile" 2>&1)"; then
    printf '%s\n' "$rp_out" >&2
    miss "$rp_profile: preflight must exit 0 with a file at every managed path"
    continue
  fi
  rp_silent=""
  rp_named=0
  rp_shims=0
  while read -r rp_module rp_path; do
    rp_line="$(grep -F "[warn] exists: $rp_home/$rp_path — " <<< "$rp_out" || true)"
    if [[ "$rp_module" == git-hook-gates ]]; then
      rp_shims=$((rp_shims + 1))
    elif [[ "$rp_line" == *"apply ($rp_module) replaces "* && "$rp_line" != *$'\n'* ]]; then
      rp_named=$((rp_named + 1))
    else
      rp_silent="$rp_silent $rp_path"
    fi
  done <<< "$rp_paths"
  if [[ "$rp_shims" -gt 0 ]] \
    && ! grep -Fxq "[warn] exists under $rp_home/.config/git-hook-gates, without the managed-by header: $(hook_files_line) — apply (git-hook-gates) replaces them; diff first (see docs/git-hook-gates.md)" <<< "$rp_out"; then
    rp_silent="$rp_silent (the $rp_shims git hook files, by name)"
  fi
  if [[ -z "$rp_silent" && "$rp_named" -gt 0 ]] && ! grep -Fq "canary-5c" <<< "$rp_out" \
    && grep -Fxq "[info] - paths apply manages for profile $rp_profile: $((rp_named + rp_shims)), of which already placed by this repo: 0" <<< "$rp_out"; then
    pass "$rp_profile: a file at each of the $((rp_named + rp_shims)) managed paths is named, and nothing of its contents"
  else
    printf '%s\n' "$rp_out" >&2
    miss "$rp_profile: not named, or named more than once:$rp_silent"
  fi
  [[ "$rp_profile" == personal ]] || continue
  # The note of a file, none where there is nothing to add, and the wording
  # for a file that cannot say whose it is.
  if grep -Fxq "[warn] exists: $rp_home/.config/herdr/config.toml — apply (herdr-config) replaces it; herdr reads one config file (no .local): fold host-only settings into the managed file (see docs/herdr-config.md); diff first" <<< "$rp_out" \
    && grep -Fxq "[warn] exists: $rp_home/.local/bin/dev-tunnel — apply (dev-tunnel) replaces it; diff first" <<< "$rp_out" \
    && grep -Fxq "[warn] exists: $rp_home/.codex/rules/default.rules — this repo's file or your own (it cannot carry the managed-by header); apply (codex-settings) replaces your own; the approvals Codex saved there do not stay; diff first" <<< "$rp_out"; then
    pass "personal: a line has the file's note, and says when the file cannot tell whose it is"
  else
    printf '%s\n' "$rp_out" >&2
    miss "personal: the note of herdr, dev-tunnel or the Codex rules is wrong"
  fi
done

# 5d. The same paths with this repo's header (on the second line, as in the
#     shims) are counted, not warned about. Not this repo's: a link, even to
#     a file with the header; the header of another repo, also one whose name
#     starts like this one's; and text that quotes the header, in a comment or
#     far down. A file that cannot carry one is asked about whatever it holds.
#     Of the git hook files, the one without it is named alone. On work, what belongs to the modules it does not have is one line.
pl_home="$fixture_home/placed"
pl_count=0
while read -r _ pl_path; do
  pl_count=$((pl_count + 1))
  mkdir -p "$pl_home/$(dirname "$pl_path")"
  case "$pl_path" in
    .zshrc)
      printf '# Managed by chezmoi from kosako/dotfiles (test).\n' > "$pl_home/zshrc-elsewhere"
      ln -s "$pl_home/zshrc-elsewhere" "$pl_home/$pl_path"
      ;;
    .zprofile) printf '# Managed by chezmoi from someone/dotfiles\n' > "$pl_home/$pl_path" ;;
    .zshenv) printf '# Managed by chezmoi from kosako/dotfiles-old (test).\n' > "$pl_home/$pl_path" ;;
    .npmrc) printf '# Managed by chezmoi from kosako/dotfiles.old\n' > "$pl_home/$pl_path" ;;
    .gitconfig) printf '# once: # Managed by chezmoi from kosako/dotfiles (test).\n' > "$pl_home/$pl_path" ;;
    .ssh/config) printf '#\n#\n#\n#\n#\n# Managed by chezmoi from kosako/dotfiles.\n' > "$pl_home/$pl_path" ;;
    .config/git-hook-gates/hooks/pre-commit) printf '#!/bin/sh\n# own canary-5d\n' > "$pl_home/$pl_path" ;;
    *) printf '#!/bin/sh\n# Managed by chezmoi from kosako/dotfiles (test).\n' > "$pl_home/$pl_path" ;;
  esac
done < <(profile_paths personal)
if pl_out="$(HOME="$pl_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && [[ "$(grep -F "[warn] exists: $pl_home/" <<< "$pl_out" | grep -Fv "this repo's file or your own (it cannot carry the managed-by header)" \
    | sed "s|^.*exists: $pl_home/||; s| — .*||" | LC_ALL=C sort | tr '\n' ' ')" == ".gitconfig .npmrc .ssh/config .zprofile .zshenv .zshrc " ]] \
  && [[ "$(grep -F "this repo's file or your own (it cannot carry the managed-by header)" <<< "$pl_out" | sed "s|^.*exists: $pl_home/||; s| — .*||" | LC_ALL=C sort | tr '\n' ' ')" \
    == ".claude/settings.json .codex/hooks.json .codex/rules/default.rules .config/agent-tools/usage-reader.json .config/dotfiles/claude-launch-baseline .config/opencode/opencode.json " ]] \
  && grep -Fxq "[warn] exists under $pl_home/.config/git-hook-gates, without the managed-by header: hooks/pre-commit — apply (git-hook-gates) replaces them; diff first (see docs/git-hook-gates.md)" <<< "$pl_out" \
  && grep -Fxq "[info] - paths apply manages for profile personal: $pl_count, of which already placed by this repo: $((pl_count - 13))" <<< "$pl_out"; then
  pass "a file with this repo's header is counted, not warned about; a link, another repo's header and a quoted one are one's own"
else
  printf '%s\n' "${pl_out:-<no output>}" >&2
  miss "the managed-by header must separate this repo's files from one's own"
fi
if pl_out="$(HOME="$pl_home" "$SCRIPT_DIR/preflight.sh" work 2>&1)" \
  && pl_left="$(grep -F "[info] - not managed for profile work, left as they are: " <<< "$pl_out")" \
  && [[ "$(tr ',' '\n' <<< "$pl_left" | wc -l | tr -d ' ')" -ge 50 ]] \
  && grep -Fq "$pl_home/.config/herdr/config.toml, " <<< "$pl_left" \
  && ! grep -Fq "$pl_home/.zshrc" <<< "$pl_left" \
  && ! grep -Fq "apply (herdr-config)" <<< "$pl_out"; then
  pass "work: files of the modules it does not have are left as they are, in one line"
else
  printf '%s\n' "${pl_out:-<no output>}" >&2
  miss "work: files of the modules it does not have must be one line, not warnings"
fi

# 5e. Arguments (#309): a dash-word reaches validate-policy as its own option
#     (-h / --all / --list-profiles exit 0 there), after which the report would
#     run against a profile named "-h" and close as a false clean. preflight
#     must reject it up front with exit 2 and run no report; a second
#     argument is rejected the same way instead of being dropped.
for pf_bad in -h --all --list-profiles --bogus; do
  pf_rc=0
  pf_out="$(HOME="$empty_home" "$SCRIPT_DIR/preflight.sh" "$pf_bad" 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 2 ]] \
    && grep -Fq "unknown option: $pf_bad (usage: preflight.sh [PROFILE])" <<< "$pf_out" \
    && ! grep -Fq "preflight profile:" <<< "$pf_out"; then
    pass "arguments: $pf_bad is rejected with exit 2 before any report"
  else
    printf 'rc=%s\n%s\n' "$pf_rc" "$pf_out" >&2
    miss "arguments: $pf_bad must be rejected with exit 2 and no report"
  fi
done
pf_rc=0
pf_out="$(HOME="$empty_home" "$SCRIPT_DIR/preflight.sh" personal work 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 2 ]] \
  && grep -Fq "too many arguments (usage: preflight.sh [PROFILE])" <<< "$pf_out" \
  && ! grep -Fq "preflight profile:" <<< "$pf_out"; then
  pass "arguments: a second argument is rejected with exit 2 before any report"
else
  printf 'rc=%s\n%s\n' "$pf_rc" "$pf_out" >&2
  miss "arguments: a second argument must be rejected with exit 2 and no report"
fi

# 5f. git hook gates apply impact (#307): readiness is judged on all FOUR
#     agent-tools scripts. A complete deploy with the managed hooksPath reports
#     ok for each script, the arming and the path; the pre-#281 deploy (the
#     identity gate missing) names that script and the "will NOT arm" warning
#     — a deploy list cut short in preflight.sh would call it complete. The
#     managed hooksPath is read both when set directly in ~/.gitconfig and
#     when set in the included hooks.gitconfig, as apply wires it (last run
#     of 5f). env -i: no developer git config leaks in.
pf_hg_home="$fixture_home/hook-gates"
pf_hg_deploy="$pf_hg_home/.claude/agent-tools/scripts"
mkdir -p "$pf_hg_deploy"
for pf_hg_script in personal-git-hook-dispatcher personal-public-safety-gate personal-git-identity-gate personal-ai-trailer-gate; do
  printf '#!/bin/sh\nexit 0\n' > "$pf_hg_deploy/$pf_hg_script"
  chmod +x "$pf_hg_deploy/$pf_hg_script"
done
# pf_hg_reported_ready: $pf_rc / $pf_out are the report of a complete deploy
# with the managed hooksPath: rc 0, an [ok] deployed line for each script, the
# arming line and the managed-path line. Leaves the scripts it missed in
# $pf_missing for the dump.
pf_hg_reported_ready() {
  local script
  pf_missing=""
  for script in personal-git-hook-dispatcher personal-public-safety-gate personal-git-identity-gate personal-ai-trailer-gate; do
    grep -Fxq "[ok] deployed: $pf_hg_deploy/$script" <<< "$pf_out" || pf_missing="$pf_missing $script"
  done
  [[ "$pf_rc" -eq 0 && -z "$pf_missing" ]] \
    && grep -Fxq "[ok] agent-tools deploy complete: apply arms the commit gates (fail-closed on the normal git commit path)" <<< "$pf_out" \
    && grep -Fxq "[ok] global core.hooksPath already points at the managed shim directory" <<< "$pf_out"
}
printf '[core]\n\thooksPath = ~/.config/git-hook-gates/hooks\n' > "$pf_hg_home/.gitconfig"
# The dispatcher and the gates start through env ruby (#805): a ruby on PATH
# is an ok line, none a warning, whatever the deploy. The PATH without one is
# the system directories less ruby, and yq and git; the others put a stub in
# front of it, which counts only when it can be executed, and only where env
# finds it: env does not expand a ~ in PATH, as bash does.
pf_noruby="$pf_hg_home/noruby-bin" pf_ruby="$pf_hg_home/ruby-bin"
mkdir -p "$pf_noruby" "$pf_ruby"
ln -s /bin/* "$pf_noruby/"
ln -sf /usr/bin/* "$pf_noruby/"
rm -f "$pf_noruby/ruby"
ln -sf "$(command -v yq)" "$pf_noruby/yq"
ln -sf "$(command -v git)" "$pf_noruby/git"
printf '#!/bin/sh\nexit 1\n' > "$pf_ruby/ruby"
pf_ruby_ok="[ok] ruby on PATH for the dispatcher and the gates: "
pf_ruby_warn="[warn] no executable ruby on PATH, and the dispatcher and the gates start through env ruby: once apply arms them, every git commit run with this PATH fails; put a ruby on PATH before apply (docs/git-hook-gates.md)"
for pf_case in "no ruby" "a ruby that is not executable" "a ruby" "a ruby in a directory with a literal ~"; do
  pf_path="$pf_ruby:$pf_noruby" pf_want="$pf_ruby_warn" pf_not="$pf_ruby_ok"
  # shellcheck disable=SC2088 # the ~ stays as it is
  case "$pf_case" in
    "no ruby") pf_path="$pf_noruby" ;;
    *"literal ~") pf_path="~/ruby-bin:$pf_noruby" ;;
    "a ruby") chmod +x "$pf_ruby/ruby"; pf_want="$pf_ruby_ok$pf_ruby/ruby" pf_not="$pf_ruby_warn" ;;
  esac
  pf_rc=0
  pf_out="$(env -i PATH="$pf_path" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] && grep -Fxq -- "$pf_want" <<< "$pf_out" && ! grep -Fq -- "$pf_not" <<< "$pf_out" \
    && grep -Fxq "[ok] agent-tools deploy complete: apply arms the commit gates (fail-closed on the normal git commit path)" <<< "$pf_out"; then
    pass "git hook gates: $pf_case on PATH, preflight says so"
  else
    printf '%s\n' "$pf_out" >&2
    miss "git hook gates: $pf_case on PATH, preflight must say so (exit $pf_rc)"
  fi
done
rm -rf "$pf_noruby" "$pf_ruby"
pf_rc=0
pf_out="$(env -i PATH="$PATH" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if pf_hg_reported_ready; then
  pass "git hook gates: a complete deploy with the managed hooksPath is reported ready"
else
  printf 'rc=%s\n%s\nmissing:%s\n' "$pf_rc" "$pf_out" "$pf_missing" >&2
  miss "git hook gates: a complete deploy must report each script, the arming and the managed hooksPath"
fi
rm -f "$pf_hg_deploy/personal-git-identity-gate"
pf_rc=0
pf_out="$(env -i PATH="$PATH" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] && grep -Fxq "[warn] missing, not a regular file, or without the owner-execute bit: $pf_hg_deploy/personal-git-identity-gate" <<< "$pf_out" \
  && grep -Fxq "[warn] agent-tools deploy incomplete: apply will NOT arm the commit gates (two-key gate); run agent-tools sync first, then apply again. Do not arm a partial deploy — the dispatcher fails closed and would block every git commit" <<< "$pf_out" \
  && ! grep -Fq "agent-tools deploy complete" <<< "$pf_out"; then
  pass "git hook gates: the pre-#281 deploy (identity gate missing) names it and will not arm"
else
  printf '%s\n' "$pf_out" >&2
  miss "git hook gates: a deploy without the identity gate must not be reported as complete"
fi
#     A searchable directory must not count as an executable deploy script
#     (#392).
mkdir "$pf_hg_deploy/personal-git-identity-gate"
pf_rc=0
pf_out="$(env -i PATH="$PATH" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] \
  && grep -Fxq "[warn] missing, not a regular file, or without the owner-execute bit: $pf_hg_deploy/personal-git-identity-gate" <<< "$pf_out" \
  && grep -Fq "[warn] agent-tools deploy incomplete:" <<< "$pf_out" \
  && ! grep -Fq "[ok] deployed: $pf_hg_deploy/personal-git-identity-gate" <<< "$pf_out" \
  && ! grep -Fq "apply arms the commit gates" <<< "$pf_out"; then
  pass "git hook gates: a directory script is an incomplete deploy and will not arm"
else
  printf '%s\n' "$pf_out" >&2
  miss "git hook gates: a directory must not count as a deployed script"
fi
rmdir "$pf_hg_deploy/personal-git-identity-gate"
pf_hg_unrunnable_script="[warn] has the owner-execute bit, but the current user cannot read and execute it (another owner, or no read bit?): $pf_hg_deploy/personal-git-identity-gate"
pf_hg_unrunnable_summary="[warn] agent-tools deploy not readable and executable by the current user: apply WILL arm the commit gates (it reads the owner-execute bit, not who can run the file), and every git commit then fails closed; make the four scripts readable and executable by this user first (agent-tools sync as this user, or fix their owner and mode)"
#     A gate with the owner-execute bit but no read bit (0100) arms, and its
#     interpreter cannot read it, so it is named and apply is reported as
#     arming with every commit then failing closed (Codex review on PR #731).
#     Skipped under root, which reads a mode-0100 file.
printf '#!/bin/sh\nexit 0\n' > "$pf_hg_deploy/personal-git-identity-gate"
chmod 0100 "$pf_hg_deploy/personal-git-identity-gate"
if [[ -r "$pf_hg_deploy/personal-git-identity-gate" ]]; then
  item "skipped: git hook gates with an unreadable gate (this user reads a mode-0100 file)"
else
  pf_rc=0
  pf_out="$(env -i PATH="$PATH" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] \
    && grep -Fxq "$pf_hg_unrunnable_script" <<< "$pf_out" \
    && grep -Fxq "$pf_hg_unrunnable_summary" <<< "$pf_out" \
    && ! grep -Fq "apply will NOT arm" <<< "$pf_out" \
    && ! grep -Fq "agent-tools deploy complete" <<< "$pf_out"; then
    pass "git hook gates: a gate with the owner-execute bit and no read bit is reported as armed by apply, with commits then failing"
  else
    printf 'rc=%s\n%s\n' "$pf_rc" "$pf_out" >&2
    miss "git hook gates: a gate at 0100 must be reported as armed by apply and not runnable"
  fi
fi
rm -f "$pf_hg_deploy/personal-git-identity-gate"
#     A mode stat cannot read (it fails, as a GNU stat given BSD's -f, or
#     prints no octal mode) makes "apply arms" unknown, never "will NOT arm":
#     chezmoi reads the mode itself (Codex review on PR #731). A PATH-front
#     stat answers so for the identity gate alone (the file is 0755 and this
#     user's); every other stat goes to the real one. With the gate at 0100
#     as well, chezmoi may arm what this user cannot run, so that is named
#     too, and apply is to wait for the fix (skipped under root).
printf '#!/bin/sh\nexit 0\n' > "$pf_hg_deploy/personal-git-identity-gate"
chmod 0755 "$pf_hg_deploy/personal-git-identity-gate"
pf_hg_fakestat="$fixture_home/hook-gates-fakestat"
mkdir -p "$pf_hg_fakestat"
cat > "$pf_hg_fakestat/stat" <<SH
#!/bin/sh
last=""
for arg in "\$@"; do last="\$arg"; done
if [ "\$last" = $(shell_single_quote "$pf_hg_deploy/personal-git-identity-gate") ]; then
  case "\$(cat $(shell_single_quote "$pf_hg_fakestat/answer"))" in
    fail) echo "  File: x"; exit 1 ;;
    *) echo "-rwxr-xr-x"; exit 0 ;;
  esac
fi
exec $(shell_single_quote "$(command -v stat)") "\$@"
SH
chmod +x "$pf_hg_fakestat/stat"
for pf_hg_answer in fail junk; do
  pf_hg_what="fails"
  [[ "$pf_hg_answer" == junk ]] && pf_hg_what="prints no mode"
  printf '%s\n' "$pf_hg_answer" > "$pf_hg_fakestat/answer"
  pf_rc=0
  pf_out="$(env -i PATH="$pf_hg_fakestat:$PATH" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] \
    && grep -Fxq "[warn] its owner-execute bit could not be read (a directory on the way that cannot be entered, or a GNU stat ahead of the system one on PATH?): $pf_hg_deploy/personal-git-identity-gate" <<< "$pf_out" \
    && grep -Fxq "[warn] whether apply arms the commit gates is not checked: the owner-execute bit of a deploy script could not be read (chezmoi reads it itself, so the render does not depend on this stat)" <<< "$pf_out" \
    && grep -Fxq "[ok] deployed: $pf_hg_deploy/personal-git-hook-dispatcher" <<< "$pf_out" \
    && ! grep -Fq "apply will NOT arm" <<< "$pf_out" \
    && ! grep -Fq "apply WILL arm" <<< "$pf_out" \
    && ! grep -Fq "cannot read and execute" <<< "$pf_out" \
    && ! grep -Fq "agent-tools deploy complete" <<< "$pf_out"; then
    pass "git hook gates: a stat that $pf_hg_what on a gate leaves the arming unknown, not will NOT arm"
  else
    printf 'rc=%s\n%s\n' "$pf_rc" "$pf_out" >&2
    miss "git hook gates: a stat that $pf_hg_what on a gate must report the arming as not checked"
  fi
done
printf 'fail\n' > "$pf_hg_fakestat/answer"
chmod 0100 "$pf_hg_deploy/personal-git-identity-gate"
if [[ -r "$pf_hg_deploy/personal-git-identity-gate" ]]; then
  item "skipped: git hook gates with a failing stat and an unreadable gate (this user reads a mode-0100 file)"
else
  pf_rc=0
  pf_out="$(env -i PATH="$pf_hg_fakestat:$PATH" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] \
    && grep -Fxq "[warn] its owner-execute bit could not be read (a directory on the way that cannot be entered, or a GNU stat ahead of the system one on PATH?): $pf_hg_deploy/personal-git-identity-gate" <<< "$pf_out" \
    && grep -Fxq "[warn] the current user cannot read and execute it either: $pf_hg_deploy/personal-git-identity-gate" <<< "$pf_out" \
    && grep -Fxq "[warn] whether apply arms the commit gates is not checked (the owner-execute bit of a deploy script could not be read), and the current user cannot read and execute a deploy script: if apply arms them, every git commit fails closed; make the four scripts readable and executable by this user before apply (agent-tools sync as this user, or fix their owner and mode)" <<< "$pf_out" \
    && ! grep -Fq "apply will NOT arm" <<< "$pf_out" \
    && ! grep -Fq "agent-tools deploy complete" <<< "$pf_out"; then
    pass "git hook gates: a failing stat on a gate this user cannot read leaves the arming unknown and asks for the fix before apply"
  else
    printf 'rc=%s\n%s\n' "$pf_rc" "$pf_out" >&2
    miss "git hook gates: a failing stat on a gate at 0100 must report the arming as not checked and the gate as not runnable, the fix before apply"
  fi
fi
rm -rf "$pf_hg_fakestat"
rm -f "$pf_hg_deploy/personal-git-identity-gate"
#     Whether apply arms is the arming probe's condition, the owner-execute
#     bit, not whether this user can run the file (#719). A gate linked to a
#     file of another user that has the owner bit but that this user cannot
#     execute is named, and apply is reported as arming with every commit
#     then failing closed, never as "will NOT arm" (the render arms there,
#     test-git-hook-gates.sh 7b). The linked file is never run. Skipped
#     where the host has no such file (root, or none found).
if pf_hg_other="$(other_owner_exec_file)"; then
  ln -s "$pf_hg_other" "$pf_hg_deploy/personal-git-identity-gate"
  pf_rc=0
  pf_out="$(env -i PATH="$PATH" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] \
    && grep -Fxq "$pf_hg_unrunnable_script" <<< "$pf_out" \
    && grep -Fxq "$pf_hg_unrunnable_summary" <<< "$pf_out" \
    && grep -Fxq "[ok] deployed: $pf_hg_deploy/personal-git-hook-dispatcher" <<< "$pf_out" \
    && ! grep -Fq "apply will NOT arm" <<< "$pf_out" \
    && ! grep -Fq "agent-tools deploy complete" <<< "$pf_out"; then
    pass "git hook gates: a gate of another user this user cannot execute is reported as armed by apply, with commits then failing"
  else
    printf 'rc=%s\n%s\n' "$pf_rc" "$pf_out" >&2
    miss "git hook gates: a gate with the owner-execute bit that this user cannot execute must be reported as armed by apply and not runnable"
  fi
  rm -f "$pf_hg_deploy/personal-git-identity-gate"
else
  item "skipped: git hook gates with a gate of another user (no file of another user with the owner-execute bit that this user cannot execute: root, or none on this host)"
fi
#     The capability alone arms nothing (#329): with the git-hook-gates module
#     taken out of the profile, .chezmoiignore keeps the shims and
#     hooks.gitconfig out of apply, so a complete deploy must be reported as a
#     dangling capability, never as "apply arms the commit gates" (doctor
#     reports the same case the same way). The deploy is complete again here,
#     so only the module check can tell the two apart.
printf '#!/bin/sh\nexit 0\n' > "$pf_hg_deploy/personal-git-identity-gate"
chmod +x "$pf_hg_deploy/personal-git-identity-gate"
pf_hg_root="$fixture_home/hook-gates-root"
copy_repo_fixture "$pf_hg_root"
remove_module_all "$pf_hg_root" git-hook-gates
pf_rc=0
pf_out="$(env -i PATH="$PATH" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$pf_hg_root/scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] && grep -Fxq "[warn] enableGitHookGates=true but the git-hook-gates module is inactive for this profile (apply manages no shims or hooksPath — dangling capability)" <<< "$pf_out" \
  && ! grep -Fq "apply arms the commit gates" <<< "$pf_out" \
  && ! grep -Fq "[ok] deployed: $pf_hg_deploy/" <<< "$pf_out"; then
  pass "git hook gates: the capability without the module is a dangling capability, not an armed apply"
else
  printf 'rc=%s\n%s\n' "$pf_rc" "$pf_out" >&2
  miss "git hook gates: the capability without the module must be reported as dangling"
fi
#     The managed wiring does not set hooksPath in ~/.gitconfig itself: it
#     sits in ~/.config/git-hook-gates/hooks.gitconfig, which ~/.gitconfig
#     pulls in through its unconditional [include] (dot_gitconfig). Reading it
#     needs `git config --includes` (the #196 live smoke: without the flag a
#     wired machine read as unwired). Same complete deploy as the first 5f
#     run, now with that include layout; the first run keeps the direct shape,
#     so both layouts stay covered. Added last so that every earlier 5f run
#     keeps its input.
mkdir -p "$pf_hg_home/.config/git-hook-gates"
printf '[include]\n\tpath = ~/.config/git-hook-gates/hooks.gitconfig\n' > "$pf_hg_home/.gitconfig"
printf '[core]\n\thooksPath = ~/.config/git-hook-gates/hooks\n' > "$pf_hg_home/.config/git-hook-gates/hooks.gitconfig"
pf_rc=0
pf_out="$(env -i PATH="$PATH" HOME="$pf_hg_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if pf_hg_reported_ready; then
  pass "git hook gates: the managed hooksPath set in the included hooks.gitconfig is read (--includes) and reported ready"
else
  printf 'rc=%s\n%s\nmissing:%s\n' "$pf_rc" "$pf_out" "$pf_missing" >&2
  miss "git hook gates: a complete deploy with the managed hooksPath in the included hooks.gitconfig must be reported ready (read with --includes)"
fi

# 5g. Values are never shown (#307): with a global identity, hooksPath and
#     excludesFile set, and a usage-reader.json / herdr config present, the
#     report warns about each — and no canary from any of them appears.
#     env -i, no system git config.
pf_cv_home="$fixture_home/canary-values"
pf_cv_canary="canary-value-307"
mkdir -p "$pf_cv_home/.config/agent-tools" "$pf_cv_home/.config/herdr"
printf '[user]\n\tname = %s-name\n\temail = %s@example.invalid\n[core]\n\thooksPath = /%s/hooks\n\texcludesFile = /%s/excludes\n' \
  "$pf_cv_canary" "$pf_cv_canary" "$pf_cv_canary" "$pf_cv_canary" > "$pf_cv_home/.gitconfig"
printf '{"argv": ["/%s/reader"]}\n' "$pf_cv_canary" > "$pf_cv_home/.config/agent-tools/usage-reader.json"
printf '[ui]\nagent_panel_sort = "%s"\n' "$pf_cv_canary" > "$pf_cv_home/.config/herdr/config.toml"
pf_rc=0
pf_out="$(env -i PATH="$PATH" HOME="$pf_cv_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] && grep -Fxq "[warn] global user.name is set (value not shown)" <<< "$pf_out" \
  && grep -Fxq "[warn] global user.email is set (value not shown)" <<< "$pf_out" \
  && grep -Fxq "[warn] global core.hooksPath is set to something else (value not shown) — apply replaces ~/.gitconfig and the managed include takes over; diff first" <<< "$pf_out" \
  && grep -Fq "core.excludesFile is set (value not shown; global or system config)" <<< "$pf_out" \
  && grep -Fq "exists: $pf_cv_home/.config/agent-tools/usage-reader.json — this repo's file or your own" <<< "$pf_out" \
  && grep -Fq "exists: $pf_cv_home/.config/herdr/config.toml — apply (herdr-config) replaces it" <<< "$pf_out" \
  && ! grep -Fq "$pf_cv_canary" <<< "$pf_out"; then
  pass "values: identity / hooksPath / excludesFile / usage-reader / herdr config are reported without their values"
else
  printf '%s\n' "$pf_out" >&2
  miss "values: a preflight warning must not show the value it is about"
fi

#     The same keys set only in ~/.config/git/config, next to a ~/.gitconfig
#     without them: git reads both files, `git config --global --get` the
#     first alone (#767).
mv "$pf_cv_home/.gitconfig" "$pf_cv_home/.config/git-config.tmp"
mkdir -p "$pf_cv_home/.config/git"
mv "$pf_cv_home/.config/git-config.tmp" "$pf_cv_home/.config/git/config"
printf '[alias]\n\tst = status\n' > "$pf_cv_home/.gitconfig"
pf_rc=0
pf_out="$(env -i PATH="$PATH" HOME="$pf_cv_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] && grep -Fxq "[warn] global user.name is set (value not shown)" <<< "$pf_out" \
  && grep -Fxq "[warn] global user.email is set (value not shown)" <<< "$pf_out" \
  && grep -Fq "[warn] global core.hooksPath is set to something else (value not shown)" <<< "$pf_out" \
  && grep -Fq "[warn] core.excludesFile is set (value not shown; global or system config)" <<< "$pf_out"; then
  pass "values: keys set only in ~/.config/git/config, next to a ~/.gitconfig, are reported"
else
  printf '%s\n' "$pf_out" >&2
  miss "values: keys set only in ~/.config/git/config must be reported"
fi
#     A syntax error in either file fails every question, so nothing is
#     "not set", and git's own message, which names the file, is not shown.
printf '[core\n' > "$pf_cv_home/.gitconfig"
pf_rc=0
pf_out="$(env -i PATH="$PATH" HOME="$pf_cv_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] \
  && grep -Fxq "[warn] whether global user.name, user.email and core.hooksPath are set is not checked: git cannot read its global or system configuration (a syntax error, or no permission), so most git commands fail — env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_CONFIG git -C / config --includes --list > /dev/null names the file" <<< "$pf_out" \
  && ! grep -Eq "global user\.(name|email) (is|not) set|bad config" <<< "$pf_out"; then
  pass "values: a configuration git cannot read is not checked, never not set"
else
  printf '%s\n' "$pf_out" >&2
  miss "values: a configuration git cannot read must be reported as not checked"
fi
#     A file git may not read, which git skips without a word: nothing is
#     "not set" either. A core.hooksPath without a value is not "not set".
if [[ "$(id -u)" != "0" ]]; then # root reads it anyway
  chmod 000 "$pf_cv_home/.gitconfig"
  pf_rc=0
  pf_out="$(env -i PATH="$PATH" HOME="$pf_cv_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" \
    "[warn] whether global user.name, user.email and core.hooksPath are set is not checked: git may not read $pf_cv_home/.gitconfig and goes on without it, with no message, so what it sets is not in effect" \
    "[warn] whether core.excludesFile is set is not checked: git may not read $pf_cv_home/.gitconfig and goes on without it, with no message, so what it sets is not in effect" \
    ! "global user.name not set" "global user.name is set" "global user.email not set" "global user.email is set" "global core.hooksPath already" "global core.hooksPath is set"; then
    pass "values: a configuration file git may not read is not checked, never not set"
  else
    miss "values: a configuration file git may not read must be reported as not checked"
  fi
  chmod 600 "$pf_cv_home/.gitconfig"
fi
printf '[core]\n\thooksPath\n' > "$pf_cv_home/.gitconfig"
pf_rc=0
pf_out="$(env -i PATH="$PATH" HOME="$pf_cv_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" \
  "[warn] whether global core.hooksPath is set is not checked: git cannot read its value (none, or a ~user that is not there)"; then
  pass "values: a core.hooksPath without a value is not checked"
else
  miss "values: a core.hooksPath without a value must be reported as not checked"
fi
#     Nor is a key "not set" when git fails that one question (128) after it
#     read the listing, when the git on PATH does not run, or when a variable
#     names a place that depends on the directory git runs in (Codex review
#     on PR #776).
rm -f "$pf_cv_home/.gitconfig" "$pf_cv_home/.config/git/config"
pf_cv_bin="$fixture_home/canary-bin"
mkdir -p "$pf_cv_bin"
printf '#!/bin/sh\ncase " $* " in *"${PF_GIT_FAIL-<none>}"*) exit "$PF_GIT_RC" ;; esac\nexec %s "$@"\n' \
  "$(shell_single_quote "$(command -v git)")" > "$pf_cv_bin/git"
chmod +x "$pf_cv_bin/git"
pf_cv_scripts="$SCRIPT_DIR"
# pf_cv_case LABEL VAR=value... -- EXPECT... [! ABSENT...]
pf_cv_case() {
  local label="$1" vars=()
  shift
  while [[ "$1" != -- ]]; do
    vars+=("$1")
    shift
  done
  shift
  pf_rc=0
  pf_out="$(ends_within 120 env -i PATH="$pf_cv_bin:$PATH" HOME="$pf_cv_home" GIT_CONFIG_NOSYSTEM=1 "${vars[@]}" "$pf_cv_scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" "$@"; then
    pass "values: $label"
  else
    miss "values: $label (exit $pf_rc)"
  fi
}
pf_cv_unread="[warn] whether global user.name, user.email and core.hooksPath are set is not checked:"
pf_cv_case "with nothing set, the keys are not set" PF_GIT_RC=0 -- \
  "[ok] global user.name not set" "[ok] global user.email not set" "[ok] absent: $pf_cv_home/.config/git/config" ! "not checked"
pf_cv_case "a key git fails to read is not checked, never not set" PF_GIT_FAIL=" --get " PF_GIT_RC=128 -- \
  "[warn] whether global user.name is set is not checked: git cannot read it" \
  "[warn] whether global user.email is set is not checked: git cannot read it" \
  "[warn] whether global core.hooksPath is set is not checked: git cannot read its value (none, or a ~user that is not there)" \
  "[warn] whether core.excludesFile is set is not checked: git cannot read its value (none, or a ~user that is not there) — fix that before apply (see docs/git-ignore.md)" \
  ! "user.name not set" "user.email not set"
pf_cv_case "a git that does not run answers nothing" PF_GIT_FAIL= PF_GIT_RC=1 -- \
  "$pf_cv_unread git is on PATH but does not run" ! "user.name not set" "user.email not set"
pf_cv_case "a relative XDG_CONFIG_HOME is not checked" PF_GIT_RC=0 XDG_CONFIG_HOME=.config -- \
  "$pf_cv_unread XDG_CONFIG_HOME is a relative path, so which file git reads depends on the directory it runs in" \
  ! "user.name not set" "user.email not set"
#     A pipe in place of ~/.gitconfig is not asked about: git waits for it
#     without end (#787). /dev/null, which is no regular file either, is how
#     GIT_CONFIG_GLOBAL says that there is none.
mkfifo "$pf_cv_home/.gitconfig"
pf_cv_case "a pipe in place of ~/.gitconfig is not checked, and does not stop preflight" PF_GIT_RC=0 -- \
  "$pf_cv_unread $pf_cv_home/.gitconfig is not a regular file, so git was not asked: when that is a pipe, every git command waits there without end" \
  "[warn] whether core.excludesFile is set is not checked: $pf_cv_home/.gitconfig is not a regular file, so git was not asked: when that is a pipe, every git command waits there without end" \
  "[info] == commands ==" ! "user.name not set" "core.hooksPath is set to"
#     Without the perl that keeps the deadline git is not asked, and nothing
#     calls that a configuration to fix.
pf_cv_root="$fixture_home/no-perl"
copy_repo_fixture "$pf_cv_root"
sed 's|^deadline_perl=/usr/bin/perl$|deadline_perl=/no-perl-787|' "$SCRIPT_DIR/lib-policy.sh" > "$pf_cv_root/scripts/lib-policy.sh"
pf_cv_scripts="$pf_cv_root/scripts"
pf_cv_case "without perl git is not asked" PF_GIT_RC=0 -- \
  "$pf_cv_unread git was not asked: /no-perl-787, which ends a git that waits without end, is not there" \
  "[warn] whether core.excludesFile is set is not checked: git was not asked: /no-perl-787, which ends a git that waits without end, is not there" \
  "[info] == commands ==" ! "user.name not set" "fix that before apply"
pf_cv_scripts="$SCRIPT_DIR"
rm -rf "$pf_cv_root"
pf_cv_case "GIT_CONFIG_GLOBAL=/dev/null means no file" PF_GIT_RC=0 GIT_CONFIG_GLOBAL=/dev/null -- \
  "[ok] global user.name not set" "[ok] global user.email not set" ! "not checked"
rm -f "$pf_cv_home/.gitconfig"
#     The managed path with a newline behind it is another path (#787).
printf '[core]\n\thooksPath = "%s\\n"\n\texcludesFile = "%s\\n"\n' "$pf_cv_home/.config/git-hook-gates/hooks" "$pf_cv_home/.config/git/ignore" > "$pf_cv_home/.gitconfig"
pf_cv_case "a managed path with a newline at its end is not the managed one" PF_GIT_RC=0 -- \
  "[warn] global core.hooksPath is set to something else (value not shown) — apply replaces ~/.gitconfig and the managed include takes over; diff first" \
  "~[warn] core.excludesFile is set (value not shown; global or system config)" ! "already points at the managed" "points at the managed global gitignore"
rm -f "$pf_cv_home/.gitconfig"
rm -rf "$pf_cv_bin"

# 6. The only non-zero path: a failing policy validation aborts (a broken
#    profiles.yaml in a repo copy — the mutation is fail-closed because the
#    exit-1 assertion itself would fail on a no-op).
broken_root="$fixture_home/broken"
copy_repo_fixture "$broken_root"
printf 'profiles: {}\n' > "$broken_root/.chezmoidata/profiles.yaml"
if HOME="$empty_home" "$broken_root/scripts/preflight.sh" personal >/dev/null 2>&1; then
  miss "preflight must exit non-zero when policy validation fails"
else
  pass "broken policy data makes preflight exit non-zero (fail-closed)"
fi

# 7. report-only writes nothing into HOME: every run above on the empty home
#    (the report of case 1, the arguments rejected in 5e and the failing
#    policy validation of case 6) left it empty.
if pf_left="$(find "$empty_home" -mindepth 1 -print 2>&1)" \
  && [[ -d "$empty_home" && -z "$pf_left" ]]; then
  pass "report-only: the runs on the empty home left nothing in it"
else
  printf '%s\n' "${pf_left:-<no output>}" >&2
  miss "preflight must not write into HOME (report-only); the empty home is no longer empty"
fi

# Commands section, corepack (#500): a node that ships without corepack (Node
# 25 on) makes its absence the normal state, so the line is an ok with the
# install hint; Node 24, a node whose version cannot be read, and
# corepackMode=enable (the pnpm / yarn shims need corepack; a repo copy with
# the capability set) keep a warn. Hermetic PATH: yq and git, a fake node that answers
# --version only, and the system dirs without node or corepack.
pf_cp_home="$fixture_home/corepack"
pf_cp_bin="$fixture_home/corepack-bin"
pf_cp_sysbin="$fixture_home/corepack-sysbin"
mkdir -p "$pf_cp_home" "$pf_cp_bin" "$pf_cp_sysbin"
ln -sf "$(command -v yq)" "$pf_cp_bin/yq"
ln -sf "$(command -v git)" "$pf_cp_bin/git"
ln -s /bin/* "$pf_cp_sysbin/"
ln -sf /usr/bin/* "$pf_cp_sysbin/"
rm -f "$pf_cp_sysbin/corepack" "$pf_cp_sysbin/node"
pf_cp_path="$pf_cp_bin:$pf_cp_sysbin"
# pf_cp_case LABEL NODE_VERSION_LINE EXPECT... [! ABSENT...] — one preflight
# run (of $pf_cp_preflight) with a fake node answering NODE_VERSION_LINE to
# --version.
pf_cp_preflight="$SCRIPT_DIR/preflight.sh"
pf_cp_case() {
  local label="$1" out rc=0
  printf '#!/bin/sh\n[ "$1" = --version ] && printf "%%s\\n" %s && exit 0\nexit 1\n' "$(printf '%q' "$2")" \
    > "$pf_cp_bin/node"
  chmod +x "$pf_cp_bin/node"
  shift 2
  out="$(env -i PATH="$pf_cp_path" HOME="$pf_cp_home" GIT_CONFIG_NOSYSTEM=1 "$pf_cp_preflight" personal 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    printf '%s\n' "$out" >&2
    miss "corepack: $label: preflight must stay exit 0, exited $rc"
  elif expect_report "$out" "$@"; then
    pass "corepack: $label"
  else
    miss "corepack: $label"
  fi
}
if [[ -n "$(PATH="$pf_cp_path"; hash -r; command -v corepack || true)" ]]; then
  miss "corepack: corepack still resolves on the hermetic PATH"
else
  pf_cp_case "Node 26 without corepack -> ok with the install hint, no warn" v26.13.0 \
    "[ok] corepack: not on PATH, as Node 26 ships without it (since Node 25); install it with 'npm i -g corepack' if a project needs it" \
    ! "corepack: not found"
  pf_cp_case "Node 24 without corepack -> warn" v24.22.1 "[warn] corepack: not found" ! "corepack: not on PATH"
  pf_cp_case "unreadable node version without corepack -> warn" not-a-version \
    "[warn] corepack: not found" ! "corepack: not on PATH"
  #   A shim that does not run (#767) is never an ok, whatever it printed: an
  #   item where the Node ships without corepack, else a warn.
  #   So is one that exits 0 without a version.
  for pf_cp_body in 'echo 0.34.0; exit 1' 'exit 0' 'echo; echo " "; exit 0' 'echo "corepack is not provided by the active node"; exit 0'; do
    printf '#!/bin/sh\n%s\n' "$pf_cp_body" > "$pf_cp_bin/corepack"
    chmod +x "$pf_cp_bin/corepack"
    pf_cp_case "Node 26 with a corepack shim that gives no version ($pf_cp_body) -> item" v26.13.0 \
      "[info] - corepack: on PATH but not runnable: Node 26 ships without it (since Node 25)" ! "[ok] corepack"
    pf_cp_case "Node 24 with a corepack shim that gives no version ($pf_cp_body) -> warn" v24.22.1 \
      "[warn] corepack: on PATH but not runnable (shim without a runtime?)" ! "[ok] corepack"
  done
  pf_cp_root="$fixture_home/corepack-enable-repo"
  copy_repo_fixture "$pf_cp_root"
  set_capability_all "$pf_cp_root" corepackMode enable
  pf_cp_preflight="$pf_cp_root/scripts/preflight.sh"
  pf_cp_case "corepackMode=enable + Node 26 with a corepack shim that does not run -> warn" v26.13.0 \
    "[warn] corepack: on PATH but not runnable (shim without a runtime?)" ! "[ok] corepack"
  set_capability_all "$pf_cp_root" corepackMode off
  pf_cp_case "corepackMode=off + Node 26 with a corepack shim that does not run -> item" v26.13.0 \
    "[info] - corepack: on PATH but not runnable: Node 26 ships without it (since Node 25)" ! "[ok] corepack" "[warn] corepack"
  set_capability_all "$pf_cp_root" corepackMode enable
  rm -f "$pf_cp_bin/corepack"
  pf_cp_case "corepackMode=enable + Node 26 without corepack -> warn with the install hint" v26.13.0 \
    "[warn] corepack: not found, and corepackMode=enable needs it: Node 26 ships without it (since Node 25); install it with 'npm i -g corepack', then run 'corepack enable' manually" \
    ! "corepack: not on PATH"
  pf_cp_preflight="$SCRIPT_DIR/preflight.sh"
fi

# Homebrew section (#703): a brew on PATH whose `brew --prefix` fails or
# prints nothing is a warn, not an ok with an empty prefix. Same hermetic
# PATH as the corepack cases, with a fake brew in a bin of its own.
pf_br_bin="$fixture_home/brew-bin"
mkdir -p "$pf_br_bin"
ln -sf "$(command -v yq)" "$pf_br_bin/yq"
ln -sf "$(command -v git)" "$pf_br_bin/git"
# pf_br_case LABEL BREW_BODY EXPECT... [! ABSENT...] — one preflight run with
# a fake brew whose script body is BREW_BODY. The fake records each call's
# arguments and runs BREW_BODY only for `brew --prefix`, so the case fails
# when preflight asks brew for something else (#722); the run must make
# exactly that one call.
pf_br_calls="$fixture_home/brew-calls"
pf_br_case() {
  local label="$1" out rc=0
  {
    printf '#!/bin/sh\n'
    printf '%s\n' 'printf "%s\n" "$*" >> "$PF_BR_CALLS"'
    printf '[ "$#" -eq 1 ] && [ "$1" = --prefix ] || exit 64\n'
    printf '%s\n' "$2"
  } > "$pf_br_bin/brew"
  chmod +x "$pf_br_bin/brew"
  : > "$pf_br_calls"
  shift 2
  out="$(env -i PATH="$pf_br_bin:$pf_cp_sysbin" HOME="$pf_cp_home" GIT_CONFIG_NOSYSTEM=1 PF_BR_CALLS="$pf_br_calls" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    printf '%s\n' "$out" >&2
    miss "homebrew: $label: preflight must stay exit 0, exited $rc"
  elif ! printf '%s\n' --prefix | cmp -s - "$pf_br_calls"; then
    printf 'brew calls:\n%s\n' "$(cat "$pf_br_calls")" >&2
    miss "homebrew: $label: preflight must call brew exactly once, as 'brew --prefix'"
  elif expect_report "$out" "$@"; then
    pass "homebrew: $label"
  else
    miss "homebrew: $label"
  fi
}
pf_br_warn="[warn] brew prefix: 'brew --prefix' failed or printed nothing; the Homebrew install may be broken"
pf_br_case "a prefix -> ok with it" 'printf "%s\n" /opt/fake-brew' \
  "[ok] brew prefix: /opt/fake-brew" ! "$pf_br_warn"
# The failing brew prints a prefix too: the exit status alone must make the
# warn, not an empty output (Codex review, PR #704).
pf_br_case "a failing brew --prefix -> warn" 'printf "%s\n" /opt/fake-brew-failed; exit 1' \
  "$pf_br_warn" ! "[ok] brew prefix:"
pf_br_case "an empty prefix -> warn" 'exit 0' "$pf_br_warn" ! "[ok] brew prefix:"

# Commands section (#259): every tool preflight checks is declared in the
# software catalog (name / pkg / bin) or is one of the named prerequisites
# outside it, so a tool dropped from the catalog (shfmt, #53) cannot keep
# warning "not found" on every machine installed from the catalog.
require_yq || exit 1
commands_lines="$(grep -E '^for command_name in .*; do$' "$SCRIPT_DIR/preflight.sh" || true)"
if [[ "$(grep -c . <<< "$commands_lines")" -ne 1 ]]; then
  miss "commands section: expected exactly one 'for command_name in ...; do' loop in preflight.sh"
else
  commands_list="${commands_lines#for command_name in }"
  commands_list="${commands_list%; do}"
  prereqs_outside_catalog=" git brew node npm corepack "
  commands_checked=0
  commands_bad=""
  for command_name in $commands_list; do
    commands_checked=$((commands_checked + 1))
    [[ "$prereqs_outside_catalog" == *" $command_name "* ]] && continue
    declared="$(C="$command_name" yq '[.packages[] | select(.name == strenv(C) or .pkg == strenv(C) or .bin == strenv(C))] | length' "$DOTFILES_ROOT/.chezmoidata/packages.yaml")"
    [[ "$declared" == "0" ]] && commands_bad+=" $command_name"
  done
  if [[ "$commands_checked" -eq 0 ]]; then
    miss "commands section: parsed an empty command list"
  elif [[ -n "$commands_bad" ]]; then
    miss "commands section checks tools that are neither in the catalog nor a named prerequisite:$commands_bad"
  else
    pass "commands section: all $commands_checked checked tools are in the catalog or named prerequisites"
  fi
fi

if [[ "$status" -eq 0 ]]; then
  ok "preflight tests passed"
fi
exit "$status"
