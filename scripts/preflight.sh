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

# report_existing FILE [EXISTS_NOTE [ABSENT_NOTE]] — whether there is a file,
# or a link, that apply would replace; "absent" only when that is certain.
report_existing() {
  local state=link
  [[ -L "$1" ]] || state="$(path_state "$1")"
  case "$state" in
    absent) ok "absent: $1${3:-}" ;;
    unknown) warn "whether $1 exists cannot be told" ;;
    *) warn "exists: $1${2:-}" ;;
  esac
}

section "existing home files"
report_existing "$HOME/.gitconfig"
report_existing "$HOME/.npmrc"

section "shell config (apply impact)"
# When shell-extra is active for this profile, apply replaces ~/.zshenv,
# ~/.zshrc and ~/.zprofile with managed versions. Surface that, and point
# to the local-override files so machine-specific lines are not lost.
if module_active_for_profile "$profile" "shell-extra"; then
  shell_managed=1
else
  shell_managed=0
fi
for file in "$HOME/.zshenv" "$HOME/.zshrc" "$HOME/.zprofile" "$HOME/.config/starship.toml"; do
  base="$(basename "$file")"
  if [[ ! -e "$file" ]]; then
    ok "absent: $file"
  elif [[ "$shell_managed" -eq 1 ]]; then
    if [[ "$base" == ".zshenv" ]]; then
      # .zshenv has no ~/.zshenv.local override (it must stay minimal), so do
      # not tell users to move lines there — they would be lost. See docs/shell.md.
      warn "exists: $file — apply (shell-extra) replaces it; back up and diff first. .zshenv has no ~/.zshenv.local: move interactive lines to ~/.zshrc.local; non-interactive needs must go into managed .zshenv (see docs/shell.md)"
    elif [[ "$base" == "starship.toml" ]]; then
      # starship has no local-override file; the managed config is the whole file.
      warn "exists: $file — apply (shell-extra) replaces it; back up and diff first. starship has no local override: fold custom prompt config into the managed ~/.config/starship.toml (see docs/shell.md)"
    else
      warn "exists: $file — apply (shell-extra) replaces it; move machine-specific lines to ~/$base.local first (see docs/shell.md)"
    fi
  else
    item "exists: $file — not managed for profile $profile (left as-is)"
  fi
done

section "ssh config (apply impact)"
# When ssh-1password is active, apply replaces ~/.ssh/config with the managed
# version. Machine-specific hosts (and the 1Password agent for them) must move
# to ~/.ssh/config.local first, or they are lost. The local file is reported by
# existence only — never read (docs/local-overrides.md). See docs/ssh.md.
if module_active_for_profile "$profile" "ssh-1password"; then
  if [[ -e "$HOME/.ssh/config" ]]; then
    warn "exists: $HOME/.ssh/config — apply (ssh-1password) replaces it; move machine-specific hosts to ~/.ssh/config.local first, then diff (see docs/ssh.md)"
  else
    ok "absent: $HOME/.ssh/config"
  fi
  if [[ -e "$HOME/.ssh/config.local" ]]; then
    item "local override present: $HOME/.ssh/config.local (contents not read)"
  fi
elif [[ -e "$HOME/.ssh/config" ]]; then
  item "exists: $HOME/.ssh/config — not managed for profile $profile (left as-is)"
else
  ok "absent: $HOME/.ssh/config"
fi

section "herdr config (apply impact)"
# When herdr-config is active (#261), apply replaces ~/.config/herdr/config.toml
# with the managed version. herdr reads exactly one config file — no include
# or .local layer — so a host-only setting must be folded into the managed
# file (or dropped) before apply. Existence only; the file is never read
# here. See docs/herdr-config.md.
herdr_config="$HOME/.config/herdr/config.toml"
if module_active_for_profile "$profile" herdr-config; then
  if [[ -e "$herdr_config" ]]; then
    warn "exists: $herdr_config — apply (herdr-config) replaces it; herdr reads one config file (no .local), so diff first and fold host-only settings into the managed file (see docs/herdr-config.md)"
  else
    ok "absent: $herdr_config (apply creates the managed herdr config)"
  fi
elif [[ -e "$herdr_config" ]]; then
  item "exists: $herdr_config — not managed for profile $profile (left as-is)"
fi

section "Lima override (apply impact)"
# When otel-backend is active (#658), apply places Lima's global override
# ~/.colima/_lima/_config/override.yaml (the rule that keeps a VM's port 53
# off the host). Lima reads one override file for every Colima VM, so an
# existing one (other overrides of one's own) is replaced: diff first.
# Existence only; the file is never read here. See docs/otel-backend.md.
lima_override="$HOME/.colima/_lima/_config/override.yaml"
if module_active_for_profile "$profile" otel-backend; then
  if [[ -e "$lima_override" || -L "$lima_override" ]]; then
    warn "exists: $lima_override — apply (otel-backend) replaces it; Lima reads this one override for every Colima VM, so diff first and fold other overrides into the managed file (see docs/otel-backend.md)"
  else
    ok "absent: $lima_override (apply creates the managed Lima override)"
  fi
elif [[ -e "$lima_override" || -L "$lima_override" ]]; then
  item "exists: $lima_override — not managed for profile $profile (left as-is)"
fi

section "CI runner VM (apply impact)"
# When ci-runner-vm is active (#656), apply replaces ~/.colima/ci/colima.yaml
# (the Colima profile `ci`) with the managed version. Colima reads that one
# file for the profile (no .local layer), and a profile created by hand may
# hold other settings, so compare before apply. Existence only; the file is
# never read here. See docs/ci-runner-vm.md.
ci_vm_config="$HOME/.colima/ci/colima.yaml"
if module_active_for_profile "$profile" ci-runner-vm; then
  if [[ -e "$ci_vm_config" || -L "$ci_vm_config" ]]; then
    warn "exists: $ci_vm_config — apply (ci-runner-vm) replaces it; Colima reads this one file for the profile ci (no .local), so diff first (see docs/ci-runner-vm.md)"
  else
    ok "absent: $ci_vm_config (apply creates the managed Colima profile ci)"
  fi
elif [[ -e "$ci_vm_config" || -L "$ci_vm_config" ]]; then
  item "exists: $ci_vm_config — not managed for profile $profile (left as-is)"
fi

section "CI runner autostart (apply impact)"
# When ci-runner-autostart is active (#656 part 2), apply places the launchd
# user agent and its wrapper. launchd reads ~/Library/LaunchAgents at the
# next login, so placing the plist installs the autostart; an existing file
# at either path is replaced. Existence only; neither file is read here, and
# nothing asks launchd. See docs/ci-runner-autostart.md.
for ci_autostart_target in \
  "$HOME/Library/LaunchAgents/local.dotfiles.ci-runner.plist" \
  "$HOME/.config/dotfiles/ci-runner-autostart"; do
  if module_active_for_profile "$profile" ci-runner-autostart; then
    if [[ -e "$ci_autostart_target" || -L "$ci_autostart_target" ]]; then
      warn "exists: $ci_autostart_target — apply (ci-runner-autostart) replaces it, so diff first (see docs/ci-runner-autostart.md)"
    else
      ok "absent: $ci_autostart_target (apply creates it; launchd starts the CI runner from the next login)"
    fi
  elif [[ -e "$ci_autostart_target" || -L "$ci_autostart_target" ]]; then
    item "exists: $ci_autostart_target — not managed for profile $profile (left as-is)"
  fi
done

section "private-backup auto (apply impact)"
# When private-backup-auto is active (#671), apply places the launchd user
# agent and its wrapper. launchd reads ~/Library/LaunchAgents at the next
# login, so placing the plist installs the job; it backs up nothing until a
# person writes the destination file. An existing file at either path is
# replaced. Existence only; neither file is read here, and nothing asks
# launchd. See docs/private-backup.md.
for pba_target in \
  "$HOME/Library/LaunchAgents/local.dotfiles.private-backup.plist" \
  "$HOME/.config/dotfiles/private-backup-auto"; do
  if module_active_for_profile "$profile" private-backup-auto; then
    if [[ -e "$pba_target" || -L "$pba_target" ]]; then
      warn "exists: $pba_target — apply (private-backup-auto) replaces it, so diff first (see docs/private-backup.md)"
    else
      ok "absent: $pba_target (apply creates it; launchd starts the job from the next login, and it backs up once the destination file is written)"
    fi
  elif [[ -e "$pba_target" || -L "$pba_target" ]]; then
    item "exists: $pba_target — not managed for profile $profile (left as-is)"
  fi
done

section "Stream Deck heal (apply impact)"
# When streamdeck-heal is active (#653), apply places the launchd user agent
# and its wrapper. launchd reads ~/Library/LaunchAgents at the next login, so
# placing the plist installs the job; it re-enumerates nothing until a
# person builds the tool. An existing file at either path is replaced.
# Existence only; neither file is read here, and nothing asks launchd. See
# docs/streamdeck.md.
for streamdeck_heal_target in \
  "$HOME/Library/LaunchAgents/local.dotfiles.streamdeck-heal.plist" \
  "$HOME/.config/dotfiles/streamdeck-heal"; do
  if module_active_for_profile "$profile" streamdeck-heal; then
    if [[ -e "$streamdeck_heal_target" || -L "$streamdeck_heal_target" ]]; then
      warn "exists: $streamdeck_heal_target — apply (streamdeck-heal) replaces it, so diff first (see docs/streamdeck.md)"
    else
      ok "absent: $streamdeck_heal_target (apply creates it; launchd starts the job from the next login, and it acts once a person builds the tool)"
    fi
  elif [[ -e "$streamdeck_heal_target" || -L "$streamdeck_heal_target" ]]; then
    item "exists: $streamdeck_heal_target — not managed for profile $profile (left as-is)"
  fi
done

section "dev-tunnel (apply impact)"
# When dev-tunnel is active (#706), apply places the command
# ~/.local/bin/dev-tunnel. An existing file there (a command of one's own of
# the same name) is replaced. Existence only; the file is never read or run
# here. The per-Mac settings file ~/.config/dotfiles/dev-tunnel.local is not
# managed and is left alone. See docs/dev-tunnel.md.
dev_tunnel_command="$HOME/.local/bin/dev-tunnel"
if module_active_for_profile "$profile" dev-tunnel; then
  if [[ -e "$dev_tunnel_command" || -L "$dev_tunnel_command" ]]; then
    warn "exists: $dev_tunnel_command — apply (dev-tunnel) replaces it, so diff first (see docs/dev-tunnel.md)"
  else
    ok "absent: $dev_tunnel_command (apply creates the managed dev-tunnel command)"
  fi
elif [[ -e "$dev_tunnel_command" || -L "$dev_tunnel_command" ]]; then
  item "exists: $dev_tunnel_command — not managed for profile $profile (left as-is)"
fi

section "agent-tools usage reader (apply impact)"
# When agent-tools-usage-reader is active (#301), apply replaces
# ~/.config/agent-tools/usage-reader.json with the managed version. agent-tools'
# wrapper reads that one file (no .local layer), so a hand-placed reader
# should be compared before apply. Existence only; the file is never read
# here. See docs/agent-tools-usage-reader.md.
usage_reader_config="$HOME/.config/agent-tools/usage-reader.json"
if module_active_for_profile "$profile" agent-tools-usage-reader; then
  if [[ -e "$usage_reader_config" || -L "$usage_reader_config" ]]; then
    warn "exists: $usage_reader_config — apply (agent-tools-usage-reader) replaces it; agent-tools reads this one file (no .local), so diff first (see docs/agent-tools-usage-reader.md)"
  else
    ok "absent: $usage_reader_config (apply creates the managed usage reader config)"
  fi
elif [[ -e "$usage_reader_config" || -L "$usage_reader_config" ]]; then
  item "exists: $usage_reader_config — not managed for profile $profile (left as-is)"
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
report_existing "$HOME/.config/git/config"
for context in personal work client sandbox agent; do
  identity_file="$HOME/.config/git/$context.gitconfig"
  case "$(path_state "$identity_file")" in
    absent) ;;
    unknown) warn "whether the identity file $identity_file exists cannot be told" ;;
    *) item "identity file already present: $identity_file" ;;
  esac
done
# git-ignore apply impact (#248): with the module active, apply replaces
# ~/.config/git/ignore — git's default global excludes file — with the
# managed one. Git reads exactly ONE global excludes file, so there is no
# .local companion: host-specific patterns must move to each repo's
# .git/info/exclude before apply (or be diffed first). Existence only; the
# file is never read here. A core.excludesFile set in the global OR system
# scope makes git read a different file than the managed one (an explicitly
# empty one makes it read none), so report the state (value not shown) —
# the managed ~/.gitconfig does not pin it (docs/git-ignore.md).
global_ignore="$HOME/.config/git/ignore"
if module_active_for_profile "$profile" git-ignore; then
  report_existing "$global_ignore" \
    " — apply (git-ignore) replaces it; git reads one global excludes file (no .local), so move host-specific patterns to each repo's .git/info/exclude first, then diff (see docs/git-ignore.md)" \
    " (apply creates the managed global gitignore)"
  if command -v git >/dev/null 2>&1; then
    excludes_setting="$(git_path_setting core.excludesFile)"
    case "$excludes_setting" in
      path\ *)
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
        warn "whether core.excludesFile is set is not checked: git cannot read it, or its global or system configuration — fix that before apply (see docs/git-ignore.md)"
        ;;
    esac
  fi
else
  case "$(path_state "$global_ignore")" in
    absent) ;;
    unknown) warn "whether $global_ignore exists cannot be told (not managed for profile $profile)" ;;
    *) item "exists: $global_ignore — not managed for profile $profile (left as-is)" ;;
  esac
fi
git_config_answer="$(git_config_state)"
if [[ "$git_config_answer" == ok ]]; then
  for git_key in user.name user.email; do
    git_rc=0
    git_config_outside_repo --get "$git_key" >/dev/null 2>&1 || git_rc=$?
    case "$git_rc" in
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
if [[ "$(capability_value "$profile" enableGitHookGates)" == "true" ]] \
  && ! module_active_for_profile "$profile" git-hook-gates; then
  warn "enableGitHookGates=true but the git-hook-gates module is inactive for this profile (apply manages no shims or hooksPath — dangling capability)"
elif [[ "$(capability_value "$profile" enableGitHookGates)" == "true" ]]; then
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
