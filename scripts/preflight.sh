#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# A signal that ends the run mid-report leaves no report writer behind
# (#378, lib-policy.sh); INT and TERM are ignored first, so a second signal
# cannot cut that short.
trap 'trap "" INT TERM; report_write_stop' EXIT

# Arguments: [PROFILE]. A dash-word is rejected HERE, before the validator
# sees it: validate-policy takes -h / --all / --list-profiles as its own
# options and exits 0, after which the report would run against a profile
# named "-h" and close as a false clean (#309; doctor guards the same way,
# PR #228). A second argument is rejected too rather than silently dropped.
if [[ $# -gt 1 ]]; then
  fail "too many arguments (usage: preflight.sh [PROFILE])"
  exit 2
fi
case "${1:-}" in
  -*)
    fail "unknown option: $1 (usage: preflight.sh [PROFILE])"
    exit 2
    ;;
esac
profile="${1:-personal}"

section "preflight profile: $profile"

section "policy"
run_policy_validation "$profile" || exit 1
# One yq process per policy file for the lookups below (#695, lib-policy.sh);
# what the memo does not hold is read per entry as before.
policy_memo_preload "$profile"

section "system"
ok "arch: $(uname -m)"
if command -v sw_vers >/dev/null 2>&1; then
  ok "macOS: $(sw_vers -productVersion)"
fi

if xcode-select -p >/dev/null 2>&1; then
  ok "Xcode Command Line Tools: $(xcode-select -p)"
else
  warn "Xcode Command Line Tools: not configured"
fi

# entry_state PATH — path_state (lib-policy.sh), but `link` for a symlink
# itself: apply replaces one that leads nowhere too.
entry_state() {
  if [[ -L "$1" ]]; then printf 'link\n'; else path_state "$1"; fi
}

section "files apply replaces"
# One loop over every path the profile's active modules declare
# (.chezmoidata/modules.yaml): a file that is there and was not placed by this
# repo is replaced by the first apply, which without --less-interactive asks
# nothing. A module needs no code of its own here (#720 and #768 were modules
# without it); replace_note holds what is worth knowing about one
# file. Whether this repo placed a file is read from its managed-by header
# only (placed_by_this_repo; a file that cannot be read counts as one's own):
# nothing of a file is shown, and none is run. A path that cannot be told to
# be missing, and a module that cannot be told to be active, is said to be so
# and leaves no ok.
#
# replace_note PATH — what to do about PATH before apply, or nothing.
replace_note() {
  case "$1" in
    .gitconfig) printf '%s' "per-context name and email go to ~/.config/git/<context>.gitconfig (see docs/git-identity.md)" ;;
    .npmrc) printf '%s' "registry credentials and settings of your own do not stay (see docs/supply-chain-npm.md); open the file yourself rather than its diff, which shows them" ;;
    # .zshenv has no ~/.zshenv.local: it must stay minimal.
    .zshenv) printf '%s' "back it up first: .zshenv has no ~/.zshenv.local: move interactive lines to ~/.zshrc.local; non-interactive needs must go into managed .zshenv (see docs/shell.md)" ;;
    .zshrc | .zprofile) printf '%s' "move machine-specific lines to ~/$1.local first (see docs/shell.md)" ;;
    .config/starship.toml) printf '%s' "back it up first: starship has no local override: fold custom prompt config into the managed file (see docs/shell.md)" ;;
    .ssh/config) printf '%s' "move machine-specific hosts to ~/.ssh/config.local first (see docs/ssh.md)" ;;
    .config/git/ignore) printf '%s' "git reads one global excludes file (no .local), so move host-specific patterns to each repo's .git/info/exclude first (see docs/git-ignore.md)" ;;
    .config/herdr/config.toml) printf '%s' "herdr reads one config file (no .local): fold host-only settings into the managed file (see docs/herdr-config.md)" ;;
    .colima/_lima/_config/override.yaml) printf '%s' "Lima reads this one override for every Colima VM: fold other overrides into the managed file (see docs/otel-backend.md)" ;;
    .colima/ci/colima.yaml) printf '%s' "Colima reads this one file for the profile ci (see docs/ci-runner-vm.md)" ;;
    .config/agent-tools/usage-reader.json) printf '%s' "agent-tools reads this one file (no .local; see docs/agent-tools-usage-reader.md)" ;;
    .claude/settings.json) printf '%s' "the model and the keys it does not manage stay, your own permissions, hooks and env do not (see docs/claude-settings.md)" ;;
    .codex/rules/default.rules) printf '%s' "the approvals Codex saved there do not stay" ;;
    .config/opencode/opencode.json) printf '%s' "settings of your own go to ~/.config/opencode/opencode.local.json (see docs/opencode-settings.md)" ;;
    .config/mise/config.toml) printf '%s' "global tool versions of your own do not stay (see docs/runtime.md)" ;;
  esac
}
replace_paths=0
replace_placed=0
replace_found=0
replace_shims=""
replace_shims_unknown=""
replace_unread=""
replace_unknown=0
replace_left=""
replace_left_unknown=""
replace_module=""
module_active=0
module_rc=0
replace_list="$(managed_module_paths)" || replace_list=""
while IFS=$'\t' read -r module managed_path; do
  [[ -n "$managed_path" ]] || continue
  if [[ "$module" != "$replace_module" ]]; then
    replace_module="$module"
    module_active=0
    module_rc=0
    module_active_for_profile "$profile" "$module" || module_rc=$?
    case "$module_rc" in
      0) module_active=1 ;;
      1) ;;
      *) replace_unread="$replace_unread, $module" ;;
    esac
  fi
  [[ "$module_rc" -le 1 ]] || continue
  replace_paths=$((replace_paths + module_active))
  target="$HOME/$managed_path"
  target_state="$(entry_state "$target")"
  [[ "$target_state" != absent ]] || continue
  if [[ "$module_active" -eq 0 ]]; then
    if [[ "$target_state" == unknown ]]; then
      replace_left_unknown="$replace_left_unknown, $target"
    else
      replace_left="$replace_left, $target"
    fi
    continue
  fi
  if [[ "$target_state" == unknown ]]; then
    replace_unknown=$((replace_unknown + 1))
    if [[ "$module" == git-hook-gates ]]; then
      replace_shims_unknown="$replace_shims_unknown, ${managed_path#.config/git-hook-gates/}"
    else
      warn "whether $target exists cannot be told — apply ($module) replaces a file there"
    fi
    continue
  fi
  if [[ "$target_state" == file ]] && ! no_header_possible "$managed_path" \
    && placed_by_this_repo "$target"; then
    replace_placed=$((replace_placed + 1))
    continue
  fi
  replace_found=$((replace_found + 1))
  if [[ "$module" == git-hook-gates ]]; then
    # Two dozen files with one answer: one line, below, with their names.
    replace_shims="$replace_shims, ${managed_path#.config/git-hook-gates/}"
    continue
  fi
  note="$(replace_note "$managed_path")"
  # A diff of ~/.npmrc shows its credential lines (#767).
  [[ "$managed_path" == .npmrc ]] || note="${note:+$note; }diff first"
  if no_header_possible "$managed_path"; then
    warn "exists: $target — this repo's file or your own (it cannot carry the managed-by header); apply ($module) replaces your own; $note"
  else
    warn "exists: $target — apply ($module) replaces it; $note"
  fi
done <<< "$replace_list"
if [[ -n "$replace_shims" ]]; then
  warn "exists under $HOME/.config/git-hook-gates, without the managed-by header: ${replace_shims#, } — apply (git-hook-gates) replaces them; diff first (see docs/git-hook-gates.md)"
fi
if [[ -n "$replace_shims_unknown" ]]; then
  warn "whether these exist under $HOME/.config/git-hook-gates cannot be told: ${replace_shims_unknown#, } — apply (git-hook-gates) replaces a file there (see docs/git-hook-gates.md)"
fi
if [[ -n "$replace_unread" ]]; then
  warn "whether profile $profile uses these modules could not be read, so which of their files apply replaces is not checked: ${replace_unread#, }"
fi
replace_untold=""
[[ "$replace_unknown" -eq 0 ]] || replace_untold=", not told: $replace_unknown"
if [[ -z "$replace_list" ]]; then
  warn "the list of the paths apply manages could not be read, so which files it replaces is not checked"
elif [[ "$replace_found" -eq 0 && "$replace_unknown" -eq 0 && -z "$replace_unread" ]]; then
  ok "no file of your own at the $replace_paths paths apply manages for profile $profile ($replace_placed already placed by this repo)"
else
  item "paths apply manages for profile $profile: $replace_paths, of which already placed by this repo: $replace_placed$replace_untold"
fi
if [[ -n "$replace_left" ]]; then
  item "not managed for profile $profile, left as they are: ${replace_left#, }"
fi
if [[ -n "$replace_left_unknown" ]]; then
  warn "whether these exist cannot be told (not managed for profile $profile): ${replace_left_unknown#, }"
fi
if [[ -e "$HOME/.ssh/config.local" ]] && module_active_for_profile "$profile" ssh-1password; then
  item "local override present: $HOME/.ssh/config.local (contents not read)"
fi

section "config directory permission"
# private_dot_config makes chezmoi manage ~/.config itself at 0700.
# On an existing host where ~/.config is 0755, the first apply changes
# it. Surface that here so it is never a surprise (see
# docs/directory-convention.md).
config_dir="$HOME/.config"
if [[ -L "$config_dir" ]]; then
  warn "$config_dir is a symlink; apply may replace or follow it (verify with: chezmoi diff $(shell_quote_safe "$config_dir"))"
else
  case "$(path_state "$config_dir")" in
    absent) item "$config_dir absent; apply will create it at 0700" ;;
    unknown) warn "whether $config_dir exists cannot be told" ;;
    directory)
      # A stat that fails gave no mode, whatever it printed.
      config_mode="$(file_mode "$config_dir" 2>/dev/null)" || config_mode=""
      if [[ ! "$config_mode" =~ ^[0-7]+$ ]]; then
        warn "the mode of $config_dir could not be read; apply manages it at 0700 (private_dot_config)"
      elif [[ "$config_mode" == "700" ]]; then
        ok "$config_dir mode already 0700"
      else
        warn "$config_dir mode is $config_mode; apply manages it at 0700 (private_dot_config)"
      fi ;;
    *) warn "$config_dir is not a directory, and apply needs one there: move it away first" ;;
  esac
fi

section "existing Git config"
case "$(entry_state "$HOME/.config/git/config")" in
  absent) ok "absent: $HOME/.config/git/config" ;;
  unknown) warn "whether $HOME/.config/git/config exists cannot be told" ;;
  *) warn "exists: $HOME/.config/git/config" ;;
esac
for context in personal work client sandbox agent; do
  identity_file="$HOME/.config/git/$context.gitconfig"
  case "$(path_state "$identity_file")" in
    absent) ;;
    unknown) warn "whether the identity file $identity_file exists cannot be told" ;;
    *) item "identity file already present: $identity_file" ;;
  esac
done
git_config_answer="$(git_config_state)"
# With git-ignore active, apply places ~/.config/git/ignore, git's default
# global excludes file. A core.excludesFile set in the global OR system scope
# makes git read a different file than the managed one (an explicitly empty
# one makes it read none), so report the state (value not shown): the managed
# ~/.gitconfig does not pin it (docs/git-ignore.md).
global_ignore="$HOME/.config/git/ignore"
git_ignore_rc=0
module_active_for_profile "$profile" git-ignore || git_ignore_rc=$?
if [[ "$git_ignore_rc" -gt 1 ]]; then
  warn "whether core.excludesFile leads git away from the managed $global_ignore is not checked: whether profile $profile uses git-ignore could not be read"
elif [[ "$git_ignore_rc" -eq 0 ]]; then
  if command -v git >/dev/null 2>&1; then
    excludes_setting="$(git_path_setting core.excludesFile)"
    case "$excludes_setting" in
      path\ * | other)
        if git_path_setting_is "$excludes_setting" "$global_ignore"; then
          ok "core.excludesFile points at the managed global gitignore (value not shown)"
        else
          warn "core.excludesFile is set (value not shown; global or system config) — git reads that file instead of the managed $global_ignore; unset it and fold its patterns into per-repo .git/info/exclude (see docs/git-ignore.md)"
        fi
        ;;
      empty)
        warn "core.excludesFile is explicitly empty (global or system config) — git reads no global excludes file, so the managed $global_ignore would not be in effect; unset the key (see docs/git-ignore.md)"
        ;;
      error)
        if [[ "$git_config_answer" == ok ]]; then
          warn "whether core.excludesFile is set is not checked: git cannot read its value (none, or a ~user that is not there) — fix that before apply (see docs/git-ignore.md)"
        else
          warn "whether core.excludesFile is set is not checked: $(git_config_problem "$git_config_answer")"
        fi
        ;;
    esac
  fi
fi
if [[ "$git_config_answer" == ok ]]; then
  for git_key in user.name user.email; do
    git_config_outside_repo --get "$git_key"
    case "$git_config_rc" in
      0) warn "global $git_key is set (value not shown)" ;;
      1) ok "global $git_key not set" ;;
      *) warn "whether global $git_key is set is not checked: git cannot read it" ;;
    esac
  done
else
  git_config_hint=""
  [[ "$git_config_answer" != error ]] || git_config_hint=" — ${git_config_outside[*]} --list > /dev/null names the file"
  warn "whether global user.name, user.email and core.hooksPath are set is not checked: $(git_config_problem "$git_config_answer")$git_config_hint"
fi

# Apply impact of the git hook gates (#196): with enableGitHookGates on,
# apply wires global core.hooksPath at thin shims that exec agent-tools'
# personal-git-hook-dispatcher. The templates only render when the
# agent-tools deploy is COMPLETE in the destination (two-key gate), so a
# fresh machine does not get bricked — but readiness must be judged on ALL
# FOUR scripts (dispatcher + public-safety / git-identity / ai-trailer gates;
# the identity gate joined the pre-commit stage in agent-tools#281, #239):
# the dispatcher is FAIL-CLOSED (exit 2) when a gate next to it is missing,
# so "dispatcher present, gate missing" would arm the wiring and then block
# every commit (Codex review, PR #197). This list must stay identical to
# .chezmoitemplates/git-hook-gates-armed and doctor.sh. Report-only, like
# everything here. The capability alone arms nothing: without the
# git-hook-gates module, .chezmoiignore keeps the shims and hooks.gitconfig
# out of apply, so that case is a dangling capability as in doctor (#329).
section "git hook gates (apply impact)"
hook_gates_module=0
hook_gates_on="$(capability_value "$profile" enableGitHookGates)" || hook_gates_module=2
if [[ "$hook_gates_on" == "true" && "$hook_gates_module" -eq 0 ]]; then
  module_active_for_profile "$profile" git-hook-gates || hook_gates_module=$?
fi
if [[ "$hook_gates_module" -gt 1 ]]; then
  warn "whether apply arms the commit gates is not checked: what profile $profile says about git-hook-gates could not be read"
elif [[ "$hook_gates_module" -eq 1 ]]; then
  warn "enableGitHookGates=true but the git-hook-gates module is inactive for this profile (apply manages no shims or hooksPath — dangling capability)"
elif [[ "$hook_gates_on" == "true" ]]; then
  hook_gates_deploy_dir="$HOME/.claude/agent-tools/scripts"
  hook_gates_missing=0
  hook_gates_unrunnable=0
  hook_gates_unknown=0
  # Whether apply arms is the template's own condition (a regular file with
  # the owner-execute bit, git_hook_gate_script_armable), so this predicts
  # the render. Whether this user can run what it arms is -x and -r (its
  # interpreter reads it), asked apart: a script can carry the owner bit and
  # still not run for this user (another owner, or no read bit), and the
  # armed shims then block every commit (#719, Codex review on PR #731). A
  # mode stat could not read is unknown, never "will NOT arm": chezmoi reads
  # the mode itself, and may arm, so whether this user can run that script
  # is still asked.
  for hook_gates_script in personal-git-hook-dispatcher personal-public-safety-gate personal-git-identity-gate personal-ai-trailer-gate; do
    hook_gates_armable=0
    git_hook_gate_script_armable "$hook_gates_deploy_dir/$hook_gates_script" || hook_gates_armable=$?
    if [[ "$hook_gates_armable" -eq 1 ]]; then
      warn "missing, not a regular file, or without the owner-execute bit: $hook_gates_deploy_dir/$hook_gates_script"
      hook_gates_missing=1
    elif [[ "$hook_gates_armable" -ne 0 ]]; then
      warn "its owner-execute bit could not be read (a directory on the way that cannot be entered, or a GNU stat ahead of the system one on PATH?): $hook_gates_deploy_dir/$hook_gates_script"
      hook_gates_unknown=1
      if [[ ! -x "$hook_gates_deploy_dir/$hook_gates_script" || ! -r "$hook_gates_deploy_dir/$hook_gates_script" ]]; then
        warn "the current user cannot read and execute it either: $hook_gates_deploy_dir/$hook_gates_script"
        hook_gates_unrunnable=1
      fi
    elif [[ -x "$hook_gates_deploy_dir/$hook_gates_script" && -r "$hook_gates_deploy_dir/$hook_gates_script" ]]; then
      ok "deployed: $hook_gates_deploy_dir/$hook_gates_script"
    else
      warn "has the owner-execute bit, but the current user cannot read and execute it (another owner, or no read bit?): $hook_gates_deploy_dir/$hook_gates_script"
      hook_gates_unrunnable=1
    fi
  done
  if [[ "$hook_gates_missing" -eq 1 ]]; then
    warn "agent-tools deploy incomplete: apply will NOT arm the commit gates (two-key gate); run agent-tools sync first, then apply again. Do not arm a partial deploy — the dispatcher fails closed and would block every git commit"
  elif [[ "$hook_gates_unknown" -eq 1 && "$hook_gates_unrunnable" -eq 1 ]]; then
    warn "whether apply arms the commit gates is not checked (the owner-execute bit of a deploy script could not be read), and the current user cannot read and execute a deploy script: if apply arms them, every git commit fails closed; make the four scripts readable and executable by this user before apply (agent-tools sync as this user, or fix their owner and mode)"
  elif [[ "$hook_gates_unknown" -eq 1 ]]; then
    warn "whether apply arms the commit gates is not checked: the owner-execute bit of a deploy script could not be read (chezmoi reads it itself, so the render does not depend on this stat)"
  elif [[ "$hook_gates_unrunnable" -eq 1 ]]; then
    warn "agent-tools deploy not readable and executable by the current user: apply WILL arm the commit gates (it reads the owner-execute bit, not who can run the file), and every git commit then fails closed; make the four scripts readable and executable by this user first (agent-tools sync as this user, or fix their owner and mode)"
  else
    ok "agent-tools deploy complete: apply arms the commit gates (fail-closed on the normal git commit path)"
  fi
  # The dispatcher and the gates start through `#!/usr/bin/env ruby` (#805).
  # Only whether this PATH has one is looked at, as in doctor.
  if hook_gates_ruby="$(ruby_on_path)"; then
    ok "ruby on PATH for the dispatcher and the gates: $(display_safe "$hook_gates_ruby")"
  else
    warn "no executable ruby on PATH, and the dispatcher and the gates start through env ruby: once apply arms them, every git commit run with this PATH fails; put a ruby on PATH before apply (docs/git-hook-gates.md)"
  fi
  if command -v git >/dev/null 2>&1; then
    # The managed value lives in the INCLUDED hooks.gitconfig (#196).
    hook_gates_setting="$(git_path_setting core.hooksPath)"
    if [[ "$hook_gates_setting" == error ]]; then
      # A configuration git cannot read is warned about above (#767).
      [[ "$git_config_answer" != ok ]] \
        || warn "whether global core.hooksPath is set is not checked: git cannot read its value (none, or a ~user that is not there)"
    elif git_path_setting_is "$hook_gates_setting" "$HOME/.config/git-hook-gates/hooks"; then
      ok "global core.hooksPath already points at the managed shim directory"
    elif [[ "$hook_gates_setting" != unset ]]; then
      warn "global core.hooksPath is set to something else (value not shown) — apply replaces ~/.gitconfig and the managed include takes over; diff first"
    fi
  fi
else
  ok "git hook gates disabled for this profile (enableGitHookGates=false)"
fi

section "commands"
# Tools this repo's scripts / apply depend on. Each is declared in the
# software catalog (.chezmoidata/packages.yaml: name / pkg / bin) or is a
# prerequisite outside it — git (Xcode Command Line Tools), brew (the
# bootstrap), node / npm / corepack (runtime via mise). test-preflight.sh
# pins that, so a tool dropped from the catalog cannot keep warning here (#259).
# corepack comes with node only up to Node 24: a node that ships without it
# (Node 25 on, #500) makes its absence the normal state, not a missing tool,
# except under corepackMode=enable, whose pnpm / yarn shims need it (as in
# doctor's Corepack section).
corepack_mode="$(capability_value "$profile" corepackMode)"
for command_name in git chezmoi brew op node npm corepack mise direnv yq shellcheck; do
  if [[ "$command_name" == corepack ]] && command -v corepack >/dev/null 2>&1 \
    && { ! corepack_version="$(corepack --version 2>/dev/null)" || ! version_shaped "$corepack_version"; }; then
    # A mise shim with no corepack in the active Node (#767), as in doctor.
    if [[ "$corepack_mode" != "enable" ]] && corepack_node_major="$(node_without_corepack)"; then
      item "corepack: on PATH but not runnable: Node $corepack_node_major ships without it (since Node 25)"
    else
      warn "corepack: on PATH but not runnable (shim without a runtime?)"
    fi
    continue
  fi
  if [[ "$command_name" == corepack ]] && ! command -v corepack >/dev/null 2>&1 \
    && corepack_node_major="$(node_without_corepack)"; then
    if [[ "$corepack_mode" == "enable" ]]; then
      warn "corepack: not found, and corepackMode=enable needs it: Node $corepack_node_major ships without it (since Node 25); install it with 'npm i -g corepack', then run 'corepack enable' manually"
    else
      ok "corepack: not on PATH, as Node $corepack_node_major ships without it (since Node 25); install it with 'npm i -g corepack' if a project needs it"
    fi
    continue
  fi
  command_status "$command_name" || true
done

section "Homebrew"
if command -v brew >/dev/null 2>&1; then
  # The prefix is taken first: a substitution inside ok's argument would
  # report a failed `brew --prefix` as ok (#703).
  if brew_prefix="$(brew --prefix)" && [[ -n "$brew_prefix" ]]; then
    ok "brew prefix: $brew_prefix"
  else
    warn "brew prefix: 'brew --prefix' failed or printed nothing; the Homebrew install may be broken"
  fi
else
  warn "brew unavailable"
fi

section "source directory"
# DOTFILES_ROOT is resolved by lib-policy.sh at source time, so it
# always exists here; report it for the record.
ok "dotfiles root exists: $DOTFILES_ROOT"

if [[ -w "$DOTFILES_ROOT" ]]; then
  ok "dotfiles root writable"
else
  warn "dotfiles root is not writable"
fi

section "known project roots"
report_standard_project_roots

# preflight is report-only: warnings never change the exit code.
# The only non-zero path is the policy validation at the top.
exit 0
