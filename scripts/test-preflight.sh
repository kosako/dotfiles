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

# 1. An empty home stays report-only: exit 0, no apply-impact warnings, and
#    ~/.config itself is reported absent (apply creates it at 0700). The
#    absent lines of 5b / 5c / 5d run on this home later, each in its own run
#    (5b under env -i; 5c / 5d after the earlier runs on it, so a run that
#    seeds a config into HOME fails there), and case 7 checks that no run
#    left anything in it.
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
    && ! grep -Fq "replaces it" <<< "$pf_out"; then
    pass "empty home: exit 0 and no apply-impact warnings"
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
  if grep -Fq "exists: $unmanaged_home/.ssh/config — not managed for profile work (left as-is)" <<< "$pf_out" \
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
if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" "[warn] exists: $perm_home/.npmrc" "[ok] absent: $perm_home/.gitconfig"; then
  pass "a link that leads nowhere is there, a missing file is absent"
else
  miss "a link that leads nowhere should be reported as there (exit $pf_rc)"
fi
rm -f "$perm_home/.npmrc"
# A file that comes in between the two looks at its path is there, and a
# ~/.config that is a file is neither absent nor a directory (Codex review on
# PR #778).
pf_late="$fixture_home/.dotfiles-late"
copy_repo_fixture "$pf_late"
sed 's/^section "existing home files"$/path_state() { echo file; }; &/' "$SCRIPT_DIR/preflight.sh" > "$pf_late/scripts/preflight.sh"
rmdir "$perm_home/.config"
: > "$perm_home/.config"
pf_rc=0
pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
pf_late_out="$(HOME="$perm_home" "$pf_late/scripts/preflight.sh" personal 2>&1)" || pf_rc=$?
if [[ "$pf_rc" -eq 0 ]] \
  && expect_report "$pf_out" "[warn] $perm_home/.config is not a directory, and apply needs one there: move it away first" ! "$perm_home/.config absent" \
  && expect_report "$pf_late_out" "[warn] exists: $perm_home/.npmrc" ! "[ok] absent: $perm_home/.npmrc"; then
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
rm -rf "$pf_late"
[[ -d "$perm_home/.config" ]] || mkdir -m 700 "$perm_home/.config"
# A file in a directory that cannot be entered is not "absent" (#767).
if [[ "$(id -u)" != "0" ]]; then # root enters it anyway
  chmod 000 "$perm_home"
  pf_rc=0
  pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
  chmod 700 "$perm_home"
  if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" \
    "[warn] whether $perm_home/.config exists cannot be told" \
    "[warn] whether $perm_home/.gitconfig exists cannot be told" \
    ! "$perm_home/.config absent" "absent: $perm_home/.gitconfig"; then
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
    "[warn] whether $perm_home/.config/git/ignore exists cannot be told" \
    "[warn] whether the identity file $perm_home/.config/git/work.gitconfig exists cannot be told" \
    "[ok] absent: $perm_home/.npmrc" ! "absent: $perm_home/.config/git/"; then
    pass "files in a directory that cannot be entered are not called absent"
  else
    miss "files in a directory that cannot be entered must not be called absent (exit $pf_rc)"
  fi
  # work does not manage ~/.config/git/ignore: only its presence is told.
  pf_rc=0
  pf_out="$(HOME="$perm_home" "$SCRIPT_DIR/preflight.sh" work 2>&1)" || pf_rc=$?
  if [[ "$pf_rc" -eq 0 ]] && expect_report "$pf_out" \
    "[warn] whether $perm_home/.config/git/ignore exists cannot be told (not managed for profile work)"; then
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
  if grep -Fq "$gi_home/.config/git/ignore — not managed for profile work (left as-is)" <<< "$pf_out" \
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
# The absent line on the empty home, under env -i like the other 5b runs (so
# not folded into case 1, which runs in the suite's environment).
if pf_out="$(env -i PATH="$PATH" HOME="$empty_home" GIT_CONFIG_NOSYSTEM=1 "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fq "absent: $empty_home/.config/git/ignore (apply creates the managed global gitignore)" <<< "$pf_out"; then
  pass "git-ignore: absent global ignore is an ok line (apply creates it)"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "personal with no global ignore must report the absent/creates ok line"
fi

# 5c. herdr-config apply impact (#261): personal manages
#     ~/.config/herdr/config.toml, so an existing one warns (herdr reads one
#     file, no .local: fold host-only settings into the managed file); work
#     does not list the module: left-as-is item; absent: ok line.
hc_home="$fixture_home/herdr"
mkdir -p "$hc_home/.config/herdr"
printf '[ui]\nagent_panel_sort = "spaces"\n' > "$hc_home/.config/herdr/config.toml"
if pf_out="$(HOME="$hc_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fq "exists: $hc_home/.config/herdr/config.toml — apply (herdr-config) replaces it; herdr reads one config file (no .local), so diff first and fold host-only settings into the managed file" <<< "$pf_out"; then
  pass "herdr-config: an existing herdr config warns that apply replaces it (no .local)"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "personal with an existing herdr config must warn that apply replaces it"
fi
if pf_out="$(HOME="$hc_home" "$SCRIPT_DIR/preflight.sh" work 2>&1)" \
  && grep -Fq "exists: $hc_home/.config/herdr/config.toml — not managed for profile work (left as-is)" <<< "$pf_out" \
  && ! grep -Fq "apply (herdr-config) replaces it" <<< "$pf_out"; then
  pass "herdr-config: work leaves an existing herdr config as-is"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "work must report the existing herdr config as left-as-is, not replaced"
fi
# The absent line on the empty home, in its own run after the earlier runs on
# that home (so not folded into case 1, which runs on it first: a config
# seeded into HOME by an earlier run fails here).
if pf_out="$(HOME="$empty_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fq "absent: $empty_home/.config/herdr/config.toml (apply creates the managed herdr config)" <<< "$pf_out"; then
  pass "herdr-config: absent herdr config is an ok line (apply creates it)"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "personal with no herdr config must report the absent/creates ok line"
fi

# 5c1b. Lima override apply impact (#658): personal (otel-backend) manages
#       ~/.colima/_lima/_config/override.yaml, so an existing one warns (Lima
#       reads one override for every Colima VM: diff first); work does not
#       list the module: left-as-is item; absent: ok line. Each line is
#       matched with its kind ([warn] / [info] - / [ok]).
lo_pf_home="$fixture_home/lima-override"
mkdir -p "$lo_pf_home/.colima/_lima/_config"
printf 'mounts: []\n' > "$lo_pf_home/.colima/_lima/_config/override.yaml"
if pf_out="$(HOME="$lo_pf_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fq "[warn] exists: $lo_pf_home/.colima/_lima/_config/override.yaml — apply (otel-backend) replaces it; Lima reads this one override for every Colima VM, so diff first" <<< "$pf_out"; then
  pass "lima override: an existing Lima override warns that apply replaces it"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "personal with an existing ~/.colima/_lima/_config/override.yaml must warn that apply replaces it"
fi
if pf_out="$(HOME="$lo_pf_home" "$SCRIPT_DIR/preflight.sh" work 2>&1)" \
  && grep -Fxq "[info] - exists: $lo_pf_home/.colima/_lima/_config/override.yaml — not managed for profile work (left as-is)" <<< "$pf_out" \
  && ! grep -Fq "apply (otel-backend) replaces it" <<< "$pf_out"; then
  pass "lima override: work leaves an existing Lima override as-is"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "work must report the existing ~/.colima/_lima/_config/override.yaml as left-as-is, not replaced"
fi
if pf_out="$(HOME="$empty_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fxq "[ok] absent: $empty_home/.colima/_lima/_config/override.yaml (apply creates the managed Lima override)" <<< "$pf_out"; then
  pass "lima override: an absent Lima override is an ok line (apply creates it)"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "personal with no ~/.colima/_lima/_config/override.yaml must report the absent/creates ok line"
fi

# 5c2. ci-runner-vm apply impact (#656): personal manages
#      ~/.colima/ci/colima.yaml (the Colima profile ci), so an existing one
#      warns (Colima reads that one file for the profile, no .local: diff
#      first); work does not list the module: left-as-is item; absent: ok
#      line.
cv_pf_home="$fixture_home/ci-runner-vm"
mkdir -p "$cv_pf_home/.colima/ci"
printf 'cpu: 8\n' > "$cv_pf_home/.colima/ci/colima.yaml"
if pf_out="$(HOME="$cv_pf_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fq "exists: $cv_pf_home/.colima/ci/colima.yaml — apply (ci-runner-vm) replaces it; Colima reads this one file for the profile ci (no .local), so diff first" <<< "$pf_out"; then
  pass "ci-runner-vm: an existing Colima profile ci warns that apply replaces it (no .local)"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "personal with an existing ~/.colima/ci/colima.yaml must warn that apply replaces it"
fi
if pf_out="$(HOME="$cv_pf_home" "$SCRIPT_DIR/preflight.sh" work 2>&1)" \
  && grep -Fq "exists: $cv_pf_home/.colima/ci/colima.yaml — not managed for profile work (left as-is)" <<< "$pf_out" \
  && ! grep -Fq "apply (ci-runner-vm) replaces it" <<< "$pf_out"; then
  pass "ci-runner-vm: work leaves an existing Colima profile ci as-is"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "work must report the existing ~/.colima/ci/colima.yaml as left-as-is, not replaced"
fi
if pf_out="$(HOME="$empty_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fq "absent: $empty_home/.colima/ci/colima.yaml (apply creates the managed Colima profile ci)" <<< "$pf_out"; then
  pass "ci-runner-vm: an absent Colima profile ci is an ok line (apply creates it)"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "personal with no ~/.colima/ci/colima.yaml must report the absent/creates ok line"
fi

# 5c3. The managed files of the launchd and CLI modules (#720): personal
#      manages the plist and wrapper of ci-runner-autostart,
#      private-backup-auto and streamdeck-heal, and the dev-tunnel command,
#      so an existing file at any of them (a symlink to nothing included)
#      warns that apply replaces it; work does not list these modules:
#      left-as-is item; absent: an ok line naming the creation. Every run
#      exits 0 (report-only).
lm_pf_home="$fixture_home/launchd-modules"
lm_pf_targets=(
  "ci-runner-autostart|Library/LaunchAgents/local.dotfiles.ci-runner.plist|docs/ci-runner-autostart.md"
  "ci-runner-autostart|.config/dotfiles/ci-runner-autostart|docs/ci-runner-autostart.md"
  "private-backup-auto|Library/LaunchAgents/local.dotfiles.private-backup.plist|docs/private-backup.md"
  "private-backup-auto|.config/dotfiles/private-backup-auto|docs/private-backup.md"
  "streamdeck-heal|Library/LaunchAgents/local.dotfiles.streamdeck-heal.plist|docs/streamdeck.md"
  "streamdeck-heal|.config/dotfiles/streamdeck-heal|docs/streamdeck.md"
  "dev-tunnel|.local/bin/dev-tunnel|docs/dev-tunnel.md"
)
mkdir -p "$lm_pf_home/Library/LaunchAgents" "$lm_pf_home/.config/dotfiles" "$lm_pf_home/.local/bin"
for lm_pf_target in "${lm_pf_targets[@]}"; do
  lm_pf_rel="${lm_pf_target#*|}"
  lm_pf_rel="${lm_pf_rel%%|*}"
  printf 'own\n' > "$lm_pf_home/$lm_pf_rel"
done
# The dev-tunnel command as a symlink to nothing: existence counts a link too.
rm -f "$lm_pf_home/.local/bin/dev-tunnel"
ln -s "$lm_pf_home/no-such-command" "$lm_pf_home/.local/bin/dev-tunnel"
# Each run is report-only: exit 0 whatever exists (its status is kept and
# checked with every target).
lm_pf_rc_personal=0
lm_pf_personal="$(HOME="$lm_pf_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || lm_pf_rc_personal=$?
lm_pf_rc_work=0
lm_pf_work="$(HOME="$lm_pf_home" "$SCRIPT_DIR/preflight.sh" work 2>&1)" || lm_pf_rc_work=$?
lm_pf_rc_empty=0
lm_pf_empty="$(HOME="$empty_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || lm_pf_rc_empty=$?
for lm_pf_target in "${lm_pf_targets[@]}"; do
  lm_pf_module="${lm_pf_target%%|*}"
  lm_pf_rel="${lm_pf_target#*|}"
  lm_pf_doc="${lm_pf_rel#*|}"
  lm_pf_rel="${lm_pf_rel%%|*}"
  if [[ "$lm_pf_rc_personal $lm_pf_rc_work $lm_pf_rc_empty" == "0 0 0" ]] \
    && grep -Fxq "[warn] exists: $lm_pf_home/$lm_pf_rel — apply ($lm_pf_module) replaces it, so diff first (see $lm_pf_doc)" <<< "$lm_pf_personal" \
    && grep -Fxq "[info] - exists: $lm_pf_home/$lm_pf_rel — not managed for profile work (left as-is)" <<< "$lm_pf_work" \
    && ! grep -Fq "apply ($lm_pf_module) replaces it" <<< "$lm_pf_work" \
    && grep -Fq "[ok] absent: $empty_home/$lm_pf_rel (apply creates " <<< "$lm_pf_empty"; then
    pass "$lm_pf_module: an existing ~/$lm_pf_rel warns that apply replaces it, work leaves it as-is, absent is an ok line"
  else
    printf 'personal (exit %s):\n%s\nwork (exit %s):\n%s\nempty (exit %s):\n%s\n' "$lm_pf_rc_personal" "$lm_pf_personal" \
      "$lm_pf_rc_work" "$lm_pf_work" "$lm_pf_rc_empty" "$lm_pf_empty" >&2
    miss "$lm_pf_module: ~/$lm_pf_rel must warn on personal when it exists, be left as-is on work, and be an ok line when absent, every run exiting 0"
  fi
done

# 5d. agent-tools-usage-reader apply impact (#301): personal manages
#     ~/.config/agent-tools/usage-reader.json, so an existing one warns
#     (agent-tools reads that one file, no .local: diff first); work does not
#     list the module: left-as-is item; absent: ok line.
ur_home="$fixture_home/usage-reader"
mkdir -p "$ur_home/.config/agent-tools"
printf '{"argv": ["/usr/bin/true"]}\n' > "$ur_home/.config/agent-tools/usage-reader.json"
if pf_out="$(HOME="$ur_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fq "exists: $ur_home/.config/agent-tools/usage-reader.json — apply (agent-tools-usage-reader) replaces it; agent-tools reads this one file (no .local), so diff first" <<< "$pf_out"; then
  pass "agent-tools-usage-reader: an existing usage reader config warns that apply replaces it"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "personal with an existing usage reader config must warn that apply replaces it"
fi
if pf_out="$(HOME="$ur_home" "$SCRIPT_DIR/preflight.sh" work 2>&1)" \
  && grep -Fq "exists: $ur_home/.config/agent-tools/usage-reader.json — not managed for profile work (left as-is)" <<< "$pf_out" \
  && ! grep -Fq "apply (agent-tools-usage-reader) replaces it" <<< "$pf_out"; then
  pass "agent-tools-usage-reader: work leaves an existing usage reader config as-is"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "work must report the existing usage reader config as left-as-is, not replaced"
fi
# The absent line on the empty home, in its own run after the earlier runs on
# that home, as in 5c.
if pf_out="$(HOME="$empty_home" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" \
  && grep -Fq "absent: $empty_home/.config/agent-tools/usage-reader.json (apply creates the managed usage reader config)" <<< "$pf_out"; then
  pass "agent-tools-usage-reader: absent usage reader config is an ok line (apply creates it)"
else
  printf '%s\n' "${pf_out:-<no output>}" >&2
  miss "personal with no usage reader config must report the absent/creates ok line"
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
  && grep -Fq "exists: $pf_cv_home/.config/agent-tools/usage-reader.json — apply (agent-tools-usage-reader) replaces it" <<< "$pf_out" \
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
    "[warn] whether core.excludesFile is set is not checked: git cannot read it, or its global or system configuration — fix that before apply (see docs/git-ignore.md)" \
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
  pf_out="$(env -i PATH="$pf_cv_bin:$PATH" HOME="$pf_cv_home" GIT_CONFIG_NOSYSTEM=1 "${vars[@]}" "$SCRIPT_DIR/preflight.sh" personal 2>&1)" || pf_rc=$?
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
  "~[warn] whether core.excludesFile is set is not checked: " ! "user.name not set" "user.email not set"
pf_cv_case "a git that does not run answers nothing" PF_GIT_FAIL= PF_GIT_RC=1 -- \
  "$pf_cv_unread git is on PATH but does not run" ! "user.name not set" "user.email not set"
pf_cv_case "a relative XDG_CONFIG_HOME is not checked" PF_GIT_RC=0 XDG_CONFIG_HOME=.config -- \
  "$pf_cv_unread XDG_CONFIG_HOME is a relative path, so which file git reads depends on the directory it runs in" \
  ! "user.name not set" "user.email not set"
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
#    (the reports of case 1 / 5b / 5c / 5d, the arguments rejected in 5e and
#    the failing policy validation of case 6) left it empty. A file written
#    after the report escapes that run's own checks, and 5c / 5d look for two
#    named files only; this sees any file.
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
