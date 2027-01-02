#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# A signal that ends doctor mid-report leaves no report writer behind
# (#378, lib-policy.sh); the INT / TERM / EXIT traps set with
# probe_cleanup below keep doing so. Each trap first ignores INT and TERM,
# so a second signal cannot cut its cleanup short (the form of
# private-backup.sh).
trap 'trap "" INT TERM; report_write_stop' EXIT

# Arguments: [PROFILE] [--actions-only]. --actions-only mutes every report
# line except [fail] and the closing next-actions summary (#227), so the
# list of things to run can be read (or redirected) without scanning the
# full report. doctor writes no file itself: it stays report-only.
profile=""
profile_given=0
actions_only=0
for doctor_arg in "$@"; do
  case "$doctor_arg" in
    --actions-only) actions_only=1 ;;
    -*)
      # Any other dash-word is rejected HERE, before the validator sees it:
      # a `-h` would otherwise reach validate-policy's help branch, skip the
      # validation and run the report against a profile named "-h" (Codex
      # review, PR #228).
      fail "unknown option: $doctor_arg (usage: doctor.sh [PROFILE] [--actions-only])"
      exit 2
      ;;
    *)
      # A second profile is rejected rather than silently replacing the
      # first, so a typo never reads as the intended profile's report
      # (preflight does the same, #309; #329).
      if [[ "$profile_given" -eq 1 ]]; then
        fail "too many arguments (usage: doctor.sh [PROFILE] [--actions-only])"
        exit 2
      fi
      profile="$doctor_arg"
      profile_given=1
      ;;
  esac
done
profile="${profile:-personal}"
if [[ "$actions_only" -eq 1 ]]; then
  # Read by the report helpers in lib-policy.sh (ok / item / warn ...).
  export POLICY_REPORT_QUIET=1
fi

section "doctor profile: $profile"

section "policy"
# Under --actions-only the validator's own [ok] lines are muted too; its
# [fail] lines go to stderr and stay visible, and a failure still exits 1.
if [[ "$actions_only" -eq 1 ]]; then
  run_policy_validation "$profile" >/dev/null || exit 1
else
  run_policy_validation "$profile" || exit 1
fi
# One yq process per policy file for the lookups below (#695, lib-policy.sh);
# what the memo does not hold is read per entry as before.
policy_memo_preload "$profile"

environment_kind="$(profile_environment_kind "$profile")"
ok "environmentKind: $environment_kind"

section "modules"
while IFS= read -r module; do
  item "$module"
done < <(profile_modules "$profile")

section "capabilities"
profile_capabilities "$profile" | while IFS= read -r capability; do
  item "$capability=$(capability_value "$profile" "$capability")"
done

# claude_config_elsewhere — the directory a Claude Code started from this
# shell reads its user settings from, when CLAUDE_CONFIG_DIR names another one
# than ~/.claude (docs/local-overrides.md); else empty. What doctor reads in
# ~/.claude/settings.json then says nothing about that session (#766).
claude_config_elsewhere=""
if [[ -n "${CLAUDE_CONFIG_DIR:-}" && "${CLAUDE_CONFIG_DIR%/}" != "$HOME/.claude" \
  && ! "$CLAUDE_CONFIG_DIR" -ef "$HOME/.claude" ]]; then
  claude_config_elsewhere="$CLAUDE_CONFIG_DIR"
fi

# ---- bounded external-command probe ----
# doctor asks a few external commands for an answer it wants but must not
# wait for forever: a broken herdr could block (#225), as a signed-out
# `op whoami` did on the 1Password app's unlock prompt (#231; doctor no
# longer runs op, #662). The rule, set by the herdr section under Codex
# review (PR #226) and shared here since #231: every such probe runs under
# one deadline, reads no terminal input, uses no temp file (a failing mktemp
# must not break the report-only contract), and its output is adopted only
# on a clean exit 0 (or an exit status whose output the probed command's
# contract defines).
# A command that gives no exit status in time (hung, so killed at the
# deadline) is reported as "not checked", never as a partial answer read as
# a definite one; what a prompt non-zero exit means is the caller's call
# (herdr: currency not checked). At the deadline, and
# when doctor itself is interrupted, the probe's whole process tree is
# reaped.
#
# bounded_probe CMD [ARG...]
# Run CMD with stdin from /dev/null and stderr discarded for at most
# $probe_deadline seconds. On return, probe_rc holds CMD's exit status ("" when
# none arrived in time: killed at the deadline), probe_lines its stdout
# (newline-terminated lines, blank lines dropped) and probe_text the same with
# the blank lines, one more of them at its end — complete only when probe_rc
# is set; callers adopt it on 0 (the usage reader also reads the
# reason line of its contract's exit 2).
probe_deadline=5
probe_job=""
probe_launching=0
probe_rc=""
probe_lines=""
probe_text=""
# probe_cleanup — reap the probe's process substitution (and thus the probe
# and anything it forked) if it is still alive; also the INT / TERM / EXIT
# handler below, so an interrupted doctor leaves no probe behind. The probe
# is identified by the substitution's pid, which bash exposes as $! the
# moment `exec 3< <(...)` returns, so there is no window in which the probe
# exists but is unknown: an interrupt landing before `probe_job` is
# assigned finds it through $! — trusted only while the launch is in flight
# AND it is a live child of this doctor, because a stale $! from an earlier
# process substitution could have been reused by an unrelated process. bash
# 3.2 errors on an unset $! under set -u, so it is read in a subshell with
# -u off (Codex review, PR #226 rounds 3-4). The traps also end a report
# write in flight (report_write_stop, #378), after ignoring INT and TERM so
# a second signal cannot cut that short.
probe_cleanup() {
  local job
  job="$probe_job"
  if [[ -z "$job" && "$probe_launching" == 1 ]]; then
    job="$( ( set +u; printf '%s' "$!" ) 2>/dev/null || true)"
    if [[ -n "$job" ]] && ! pgrep -P $$ 2>/dev/null | grep -qx "$job"; then
      job=""
    fi
  fi
  if [[ -n "$job" ]] && kill -0 "$job" 2>/dev/null; then
    # The whole tree, each process stopped before its children are listed
    # (lib-policy.sh): a wrapper on PATH that starts its next command when
    # the one before is killed would otherwise leave that one behind (#423).
    kill_tree "$job"
  fi
  probe_job=""
  return 0
}
trap 'trap "" INT TERM; report_write_stop; probe_cleanup' EXIT
trap 'trap "" INT TERM; report_write_stop; probe_cleanup; trap - INT; kill -INT $$' INT
trap 'trap "" INT TERM; report_write_stop; probe_cleanup; trap - TERM; kill -TERM $$' TERM
# Bounded run WITHOUT a temp file: the probe's stdout comes through a
# process substitution whose subshell appends the probe's exit status as a
# status line (a per-call nonce, then the status), preceded by a newline of
# its own so an output that ends
# without one cannot swallow it (the blank line that adds is dropped); each
# read carries the remaining deadline. A read that fails while the deadline
# has not produced the status line is the deadline (bash 3.2's read -t
# returns 1 there, 4+ returns >128, so neither status is relied on): the
# tree is killed and nothing is adopted. Only output whose status line was
# seen is adopted: a clean exit 0, or a non-zero exit whose output the probed
# command's contract defines (the usage reader's exit 2 reason line).
bounded_probe() {
  local started remaining line sentinel
  probe_rc=""
  probe_lines=""
  probe_text=""
  started=$SECONDS
  # The exit-status line carries a per-call nonce the probed command never
  # sees (it is not exported), so a line it prints cannot pass for its own
  # exit status (#335; a forged `__rc=0` read as a pass, any other text was
  # shown raw).
  sentinel="__doctor_probe_rc_${RANDOM}${RANDOM}${RANDOM}_$$="
  probe_launching=1
  exec 3< <({ if "$@" 2>/dev/null </dev/null; then printf '\n%s0\n' "$sentinel"; else printf '\n%s%s\n' "$sentinel" "$?"; fi; } 2>/dev/null)
  probe_job=$!
  probe_launching=0
  while :; do
    remaining=$(( probe_deadline - (SECONDS - started) ))
    (( remaining > 0 )) || break
    IFS= read -r -t "$remaining" line <&3 || break
    case "$line" in
      "$sentinel"*) probe_rc="${line#"$sentinel"}"; break ;;
      "") ;;
      *) probe_lines+="$line"$'\n' ;;
    esac
    probe_text+="$line"$'\n'
  done
  probe_cleanup
  exec 3<&-
}

# chezmoi_ask ARG... — run `chezmoi ARG...` once (#764) through bounded_probe
# (#771). chezmoi_out is its stdout, chezmoi_rc 0, 1 when it failed, or a word:
# "locked" when it failed because another chezmoi holds the state lock (an
# apply keeps it while it waits for an answer; chezmoi itself gives up after a
# second), "no-answer" when it did not end by the deadline. Both have their
# action here, and after either (chezmoi_stopped) chezmoi is not asked again:
# each question would wait as long, or give the action twice.
# The deadline ends a wait that would never end (a modify script or a
# template that runs a command), so it is far above what a correct chezmoi
# takes: on a Mac with 10 CPUs and 60 busy processes `chezmoi status`
# took 0.7 seconds at most (2.73.0; a slow disk was not measured). One that
# is too short would leave the drift of a busy Mac unchecked.
chezmoi_deadline=30
chezmoi_lock_error="chezmoi: timeout obtaining persistent state lock, is another instance of chezmoi running?"
chezmoi_out=""
chezmoi_rc=0
# chezmoi_run ARG... — in the probe's own subshell: exit 0, 1 for any failure,
# 2 for the lock. That error is the last line of stderr, whole: another error
# can quote it. The text can hold what the config holds, so it is compared
# here and goes no further. TERM and HUP are ignored as for brew below, but
# chezmoi, a Go program, takes a TERM all the same: of a TERM sent to the whole
# group, only a child of it that refuses one is left.
chezmoi_run() {
  local err nl=$'\n'
  trap '' TERM HUP
  if err="$(chezmoi "$@" 2>&1 >&3 3>&-)"; then return 0; fi
  [[ "${err##*"$nl"}" != "$chezmoi_lock_error" ]] || return 2
  return 1
} 3>&1
chezmoi_stopped() { [[ "$chezmoi_rc" == locked || "$chezmoi_rc" == no-answer ]]; }
chezmoi_ask() {
  local probe_deadline="$chezmoi_deadline" nl=$'\n'
  ! chezmoi_stopped || return 1
  bounded_probe chezmoi_run "$@"
  chezmoi_out="${probe_text%"$nl"}" # without the blank line at its end
  chezmoi_out="${chezmoi_out%"$nl"}"
  chezmoi_rc="$probe_rc"
  case "$chezmoi_rc" in
    2)
      chezmoi_rc=locked
      action "another chezmoi is running and holds its state lock, so what this doctor asks chezmoi is not checked — an apply that waits for an answer keeps the lock, often in another terminal" \
        "answer or stop that chezmoi, then run doctor again"
      ;;
    "")
      chezmoi_rc=no-answer
      action "chezmoi $1 gave no answer within ${chezmoi_deadline}s and was ended, so what this doctor asks chezmoi is not checked — a modify script or a template that runs a command may not end, and chezmoi apply would wait for it too" \
        "\$ chezmoi status   # if it ends, run doctor again; if not, stop it (Ctrl-C) and look at what it runs"
      ;;
  esac
  [[ "$chezmoi_rc" == 0 ]]
}

# chezmoi_config_state — whether this home has a chezmoi config file, in a
# word: present, absent, or unknown when one cannot be told to be missing.
chezmoi_config_state() {
  local dir="$HOME/.config/chezmoi" ext state=absent
  [[ "${XDG_CONFIG_HOME:-}" == /* ]] && dir="$XDG_CONFIG_HOME/chezmoi"
  for ext in toml yaml yml json jsonc; do
    if [[ ! -L "$dir/chezmoi.$ext" ]]; then # a link is one, wherever it leads
      case "$(path_state "$dir/chezmoi.$ext")" in
        absent) continue ;;
        unknown) state=unknown; continue ;;
      esac
    fi
    printf 'present\n'
    return 0
  done
  printf '%s\n' "$state"
}

# report_runtime_profile — whether PROFILE is this Mac's own. Non-zero when it
# is another or could not be read: every section after this one judges the
# files of this home by PROFILE, so it would call what the Mac uses left over
# and name steps that take it away. A home whose chezmoi config names no
# profile has nothing to compare with. A name that policy does not have is
# not shown.
profile_unread() {
  action "this Mac's own profile could not be read ($1), so this home is not judged for profile $profile" "$2"
  return 1
}
report_runtime_profile() {
  local runtime
  if ! command -v chezmoi >/dev/null 2>&1; then
    [[ "$(chezmoi_config_state)" == absent ]] \
      || profile_unread "chezmoi not found, and this home may have a chezmoi config" "put chezmoi on PATH, then run doctor again"
  elif ! chezmoi_ask data --format=json; then
    ! chezmoi_stopped || return 1 # it has its own action (chezmoi_ask)
    profile_unread "chezmoi data failed" "\$ chezmoi status   # read the error, fix the config, then run doctor again"
  elif ! runtime="$(chezmoi_data_profile "$chezmoi_out")"; then
    profile_unread "chezmoi data gives no name for it" "set profile in the chezmoi config to the name of one, then run doctor again"
  elif [[ -z "$runtime" ]]; then
    item "profile not compared with this Mac's: chezmoi names none for this home"
  elif [[ "$runtime" == "$profile" ]]; then
    ok "profile $profile is this Mac's (chezmoi config)"
  elif ! profile_exists "$runtime"; then
    profile_unread "the chezmoi config names one that .chezmoidata/profiles.yaml does not have" "set profile in the chezmoi config to the name of one, then run doctor again"
  else
    action "this Mac's chezmoi config names profile $runtime, so this home is not judged for profile $profile" \
      "\$ $(shell_quote_safe "$DOTFILES_ROOT/scripts/doctor.sh") $(shell_quote_safe "$runtime")"
    return 1
  fi
}

section "chezmoi"
if ! report_runtime_profile; then
  item "the report ends here: every section after this one judges this home by profile $profile"
  report_actions
  exit 0
fi
if ! command -v chezmoi >/dev/null 2>&1; then
  warn "chezmoi not found"
elif chezmoi_ask --version; then
  ok "chezmoi: $(display_safe "${chezmoi_out%%$'\n'*}")"
elif ! chezmoi_stopped; then
  warn "chezmoi found, but its version could not be read: chezmoi --version failed"
fi
item "this doctor runs from $(display_safe "$DOTFILES_ROOT") (what an apply writes from: managed drift, below)"

# The commit gates' agent-tools deploy is read here, before any section can
# name a chezmoi apply (the git hook gates section below reports it). Two
# counts, kept apart (#719). Armable is the arming probe's own condition (a
# regular file with the owner-execute bit, git_hook_gate_script_armable):
# what apply arms on, so the next apply keeps or prunes the wiring by it; a
# mode stat could not read is unknown (chezmoi reads it itself). Runnable is
# what a commit needs now: a regular file this user can execute and read
# (each is a script its interpreter opens: a dispatcher at 0100 execs, and
# ruby then cannot read it). A script can carry the owner bit and not run for
# this user (another owner, or no read bit: apply arms, and every commit is
# blocked), or lack the owner bit and still run for this user through its
# group or other bits (commits run the gates, and the next apply disarms
# them; Codex review on PR #731).
hook_gates_dir="$HOME/.config/git-hook-gates"
hook_gates_deploy_dir="$HOME/.claude/agent-tools/scripts"
hook_gates_scripts=(personal-git-hook-dispatcher personal-public-safety-gate personal-git-identity-gate personal-ai-trailer-gate)
hook_gates_unarmable=""
hook_gates_armunknown=""
hook_gates_unrunnable=""
for hook_gates_script in "${hook_gates_scripts[@]}"; do
  hook_gates_armable=0
  git_hook_gate_script_armable "$hook_gates_deploy_dir/$hook_gates_script" || hook_gates_armable=$?
  case "$hook_gates_armable" in
    0) ;;
    1) hook_gates_unarmable+=" $hook_gates_script" ;;
    *) hook_gates_armunknown+=" $hook_gates_script" ;;
  esac
  [[ -f "$hook_gates_deploy_dir/$hook_gates_script" && -x "$hook_gates_deploy_dir/$hook_gates_script" \
    && -r "$hook_gates_deploy_dir/$hook_gates_script" ]] \
    || hook_gates_unrunnable+=" $hook_gates_script"
done
# When a chezmoi apply would arm (or may arm) the gates on scripts this user
# cannot run, the fix comes before them among the next actions: report_actions
# lists them in the order they are registered, and the sections below name a
# whole chezmoi apply for other reasons (the signing file, the gh credential
# helper, the hooksPath). An apply before the fix arms gates that block
# every commit (Codex review on PR #731). "May arm" is a mode stat could not
# read: chezmoi reads it itself and may well arm, so a script this user
# cannot run is still fixed first. Only a script that is sure not to arm
# (no owner-execute bit, missing) keeps the apply from arming, and then
# nothing is named here.
hook_gates_fix_first=0
hook_gates_deploy_listed=0
if [[ "$(capability_value "$profile" enableGitHookGates)" == "true" ]] \
  && module_active_for_profile "$profile" git-hook-gates \
  && [[ -z "$hook_gates_unarmable" && -n "$hook_gates_unrunnable" ]]; then
  hook_gates_fix_first=1
  section "git hook gates deploy (before any chezmoi apply)"
  hook_gates_fix_paths=""
  for hook_gates_script in $hook_gates_unrunnable; do
    hook_gates_fix_paths+=" $(shell_quote_safe "$hook_gates_deploy_dir/$hook_gates_script")"
  done
  if [[ -z "$hook_gates_armunknown" ]]; then
    hook_gates_fix_reason="chezmoi apply arms the commit gates on it (each carries the owner-execute bit), and every git commit then fails closed"
  else
    hook_gates_fix_reason="whether chezmoi apply arms the commit gates on it is not checked (the owner-execute bit of:$hook_gates_armunknown could not be read), and if it does, every git commit fails closed"
  fi
  action "agent-tools deploy this user cannot read and execute:$hook_gates_unrunnable in $hook_gates_deploy_dir — $hook_gates_fix_reason: fix it before any chezmoi apply, the ones the next actions name included" \
    "\$ ls -l$hook_gates_fix_paths   # each file or link itself: owner and mode" \
    "\$ ls -lL$hook_gates_fix_paths   # what a link points to" \
    "deploy them again as this user (agent-tools sync), or fix their owner and mode so that this user can read and execute each"
fi

# A credential in ~/.npmrc comes before them too: revoking it needs the line,
# and an apply that writes the file takes the line away (Codex review on PR
# #769). Only its place in the list is taken here: the file is read once, last
# of all (the npmrc section at the end). No other section says anything that
# depends on whether it names one, for that can change while doctor runs, and
# until the steps are run. For the same reason no step that shows, replaces or
# deletes the file is a command to paste: it is in words, after a look in the
# file. A command that looks first is no better, since the aliases and options
# of the shell it is pasted into change what it does (#767, Codex reviews on
# PR #778).
npm_mode="$(capability_value "$profile" npmHardeningMode)"
npmrc_path="$(shell_quote_safe "$HOME/.npmrc")"
npmrc_look="open $npmrc_path in an editor and look for _auth, _authToken and _password, in comments too"
action_slot

section "Git"
# Why git's configuration cannot be asked, "" when it can: this section and
# the ones below that ask about it then say "not checked", never "not set"
# (#767). git_file_why is the same for the identity files, the signing file
# and the repositories: where every git command fails, or waits, that is what
# to fix first.
git_config_answer="$(git_config_state)"
git_config_why=""
git_file_why=""
case "$git_config_answer" in
  ok) ;;
  none | norun | unasked) git_config_why="$(git_config_problem "$git_config_answer")" ;;
  *) git_config_why="git does not read all of its configuration (see the Git action)" ;;
esac
case "$git_config_answer" in
  ok | shut\ * | relative\ *) ;;
  *) git_file_why="$git_config_why" ;;
esac
# report_git_value KEY WANT [OPTION] — whether git's KEY is WANT.
report_git_value() {
  git_config_outside_repo ${3:+"$3"} --get "$1"
  if [[ "$git_config_rc" -gt 1 ]]; then
    warn "$1 not checked: git cannot read its value"
  elif [[ "$git_config_rc" -eq 0 && "${git_config_records[0]}" == "$2" ]]; then
    ok "$1=$2"
  else
    warn "$1 is not $2"
  fi
}
if command -v git >/dev/null 2>&1; then
  if [[ "$git_config_answer" == unasked ]]; then
    warn "git not checked: $git_config_why"
  elif [[ "$git_config_answer" == norun ]] || ! git_version="$(git_version_line)"; then
    warn "git on PATH but not runnable (macOS: xcode-select --install); its configuration is not checked"
  else
    ok "git: $(display_safe "$git_version")"
  fi
  if [[ -z "$git_config_why" ]]; then
    report_git_value user.useConfigOnly true --type=bool
    report_git_value transfer.credentialsInUrl die
  elif [[ "$git_config_answer" != norun && "$git_config_answer" != unasked ]]; then
    case "$git_config_answer" in
      relative\ *) git_config_step="set ${git_config_answer#relative } to an absolute path, or unset it" ;;
      special\ *) git_config_step="\$ ls -ld $(shell_quote_safe "${git_config_answer#special }")   # move what is there out of the way" ;;
      silent) git_config_step="look at the files the global and the system configuration include (path, under [include] and [includeIf]), and move the one that is not a regular file out of the way" ;;
      shut\ *) git_config_step="\$ ls -ld $(shell_quote_safe "${git_config_answer#shut }")   # give this user read permission on it, and search permission on the directories above it" ;;
      *) git_config_step="\$ ${git_config_outside[*]} --list > /dev/null   # names the file, and the line when it is a syntax error" ;;
    esac
    action "$(git_config_problem "$git_config_answer"); user.useConfigOnly, transfer.credentialsInUrl, the credential helper, core.excludesFile and core.hooksPath are not checked" \
      "$git_config_step"
  fi
  # enableGitSigning gates the managed SSH-signing mechanism
  # (~/.config/git/signing.gitconfig: gpg.format=ssh + 1Password signer).
  # AGENTS.md requires a capability to drive a doctor section. The signing KEY
  # (user.signingkey) and the per-context commit.gpgsign opt-in live in the
  # local identity files (docs/git-identity.md), never in the managed mechanism.
  # The managed file fixes the signer (gpg.ssh.program) at the 1Password
  # app's op-ssh-sign, and the software catalog does not install the app
  # (#621): where it is missing or elsewhere, every commit or tag that asks
  # for signing fails. So doctor reads the signer from the deployed file, the
  # one the ~/.gitconfig include gives git, rather than keep a copy of the
  # path here, and only tests it; the signer is never run. The value is read
  # as written, not with --type=path: git 2.51 and later expand a leading ~
  # in gpg.ssh.program, but earlier git runs it as written, so a ~ value is
  # left unchecked rather than reported ok for a git that would fail. A managed change not yet applied shows in the
  # managed drift section. A context's local file (includeIf gitdir) or a
  # repository's config can set another gpg.ssh.program; doctor reads
  # neither. A missing file is reported only when its absence is confirmed
  # (absence_confirmed, #414).
  git_sign_file="$HOME/.config/git/signing.gitconfig"
  if [[ "$(capability_value "$profile" enableGitSigning)" == "true" ]]; then
    if module_active_for_profile "$profile" git-signing; then
      ok "enableGitSigning=true; SSH signing mechanism managed (signing.gitconfig); commit.gpgsign defaults off (managed), opt in per repo/context (local key + commit.gpgsign=true)"
      if [[ -n "$git_file_why" ]]; then
        warn "SSH signer not checked: $git_file_why"
      elif [[ -f "$git_sign_file" && -r "$git_sign_file" ]]; then
        git_config_in_file "$git_sign_file" --get gpg.ssh.program
        git_sign_program=""
        [[ "$git_config_rc" -ne 0 ]] || git_sign_program="${git_config_records[0]}"
        if [[ "$git_config_rc" -gt 1 ]]; then
          warn "SSH signer not checked: git cannot read gpg.ssh.program from $git_sign_file (value not shown)"
        elif [[ "$git_sign_program" == "~"* ]]; then
          warn "SSH signer not checked: gpg.ssh.program in $git_sign_file starts with ~, which git 2.51 and later expand but earlier git runs as written (value not shown; the managed file sets an absolute path, and a change shows in the managed drift section)"
        elif [[ "$git_sign_program" != /* ]]; then
          warn "SSH signer not checked: $git_sign_file sets no gpg.ssh.program, or one that is not an absolute path (the managed file sets an absolute one; a change shows in the managed drift section)"
        elif [[ -f "$git_sign_program" && -x "$git_sign_program" ]]; then
          ok "SSH signer is an executable file: $(display_safe "$git_sign_program") (gpg.ssh.program in $git_sign_file)"
        elif [[ -e "$git_sign_program" || -L "$git_sign_program" ]]; then
          warn "SSH signer is not an executable file: $(display_safe "$git_sign_program") (gpg.ssh.program in $git_sign_file) — a commit or tag that asks for signing (commit.gpgsign=true, -S) fails"
        elif absence_confirmed "$git_sign_program"; then
          warn "SSH signer not found: $(display_safe "$git_sign_program") (gpg.ssh.program in $git_sign_file) — a commit or tag that asks for signing (commit.gpgsign=true, -S) fails until it is there; the managed file names the 1Password app's op-ssh-sign, which the software catalog does not install (docs/git-identity.md)"
        else
          warn "whether the SSH signer $(display_safe "$git_sign_program") exists cannot be told"
        fi
      elif [[ -e "$git_sign_file" || -L "$git_sign_file" ]]; then
        warn "SSH signer not checked: $git_sign_file is not a readable regular file"
      elif absence_confirmed "$git_sign_file"; then
        action "SSH signing mechanism not deployed yet: $git_sign_file missing (git-signing module), so a commit that asks for signing does not use the SSH signer" \
          "\$ chezmoi apply"
      else
        warn "whether $git_sign_file exists cannot be told, so the SSH signer is not checked"
      fi
    else
      warn "enableGitSigning=true but the git-signing module is inactive for this profile (signing mechanism not managed)"
    fi
  else
    ok "Git signing mechanism not managed (enableGitSigning=false)"
  fi
  # enableGhCredentialHelper (#492) gates the managed gh credential helper for
  # GitHub's HTTPS (~/.config/git/gh-credential.gitconfig, read via the
  # unconditional include in ~/.gitconfig). The template renders only while
  # gh is on PATH at apply time at an absolute path that needs no quoting, so
  # a missing file is told apart with doctor's own gh lookup. The include is
  # unconditional, so a file left after the capability was turned off keeps
  # GitHub on gh until it is removed. The helper value is a command line and
  # is not shown.
  # Git builds the helper list for a URL from every matching entry in config
  # order (an empty value clears it) and asks the helpers in that order, so
  # the check walks the same entries the same way and compares the FIRST
  # helper left with the managed one. A most-specific lookup (--get-urlmatch)
  # would miss a later generic reset (Codex review R1, PR #495). The entries
  # are every scope git reads, not only the global one: the managed
  # `helper =` normally clears the system helper (osxkeychain), but a file
  # that lost its reset leaves that helper first (R4). On macOS that helper
  # comes from the Command Line Tools' own gitconfig, which `--system` does
  # not read, so the read names no scope; it runs from / with the repository
  # variables dropped, so no repository's config is read. Only the generic
  # section and https://github.com itself are matched; a github.com section
  # with a path, a user or a wildcard is not, and leaves the result
  # unconfirmed until a later reset that every github.com URL sees clears it. An entry with no
  # value at all (`helper`, no `=`) is not a reset: git stops its credential
  # lookup with an error wherever it sits, so a later reset does not clear it
  # (Codex review R2), in an unmatched section too (R3). Git matches the
  # protocol too, so a section for another scheme (http://github.com) does
  # not count (R5). The check is an approximation of the machine-wide
  # settings: reading from outside any repository, it does not follow a
  # context's local file (an includeIf gitdir), which only a repository under
  # that context would load; doctor says so in an item line (R5, by the
  # user's decision).
  gh_cred_file="$HOME/.config/git/gh-credential.gitconfig"
  gh_cred_path=""
  gh_cred_plain='^/[A-Za-z0-9_@%+=:,./-]+$'
  if [[ "$(capability_value "$profile" enableGhCredentialHelper)" == "true" ]]; then
    if ! module_active_for_profile "$profile" gh-credential-helper; then
      warn "enableGhCredentialHelper=true but the gh-credential-helper module is inactive for this profile (GitHub HTTPS credential helper not managed — dangling capability)"
    elif [[ -f "$gh_cred_file" ]]; then
      # Two answers. 1 is "no such entry": what was printed is none either.
      gh_cred_managed=""
      gh_cred_entries=()
      if [[ -z "$git_config_why" ]]; then
        git_config_in_file "$gh_cred_file" --get-urlmatch credential.helper https://github.com
        [[ "$git_config_rc" -ne 0 ]] || gh_cred_managed="${git_config_records[0]}"
        if [[ "$git_config_rc" -le 1 ]]; then
          git_config_outside_repo --get-regexp '^credential\.(.*\.)?helper$'
          [[ "$git_config_rc" -ne 0 ]] || gh_cred_entries=("${git_config_records[@]}")
        fi
      fi
      gh_cred_first=""
      gh_cred_count=0
      gh_cred_unmatched=0
      gh_cred_valueless=0
      for gh_cred_entry in ${gh_cred_entries[@]+"${gh_cred_entries[@]}"}; do
        # KEY and VALUE, in two lines, or KEY alone for an entry without `=`.
        gh_cred_key="${gh_cred_entry%%$'\n'*}"
        gh_cred_value=""
        gh_cred_has_value=0
        if [[ "$gh_cred_entry" == *$'\n'* ]]; then
          gh_cred_value="${gh_cred_entry#*$'\n'}"
          gh_cred_has_value=1
        fi
        if [[ "$gh_cred_key" != credential.helper ]]; then
          gh_cred_url="${gh_cred_key#credential.}"
          # tr stops at an invalid byte outside the C locale (#787).
          gh_cred_url="$(printf '%s' "${gh_cred_url%.helper}" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
          # A URL that names its protocol counts only for https; a partial one
          # without a protocol (`github.com`) matches https too (Codex review
          # R6), so both are compared from the host on. One without a host
          # (`https://`) covers every https URL, like the generic section (R7).
          if [[ "$gh_cred_url" == *://* ]]; then
            [[ "$gh_cred_url" == https://* ]] || continue
            gh_cred_url="${gh_cred_url#*://}"
          fi
          if [[ -n "${gh_cred_url%/}" && "${gh_cred_url%/}" != github.com ]]; then
            # Another URL counts only when its host could be github.com: the
            # host itself with a path, a user or the default port, no host
            # but a path (it applies to that path on every host, R8), or a
            # wildcard that matches it (git's `*` stands for one dot-separated
            # part). Another port is another URL, which https://github.com
            # never matches (R8).
            gh_cred_host="${gh_cred_url%%/*}"
            gh_cred_host="${gh_cred_host##*@}"
            if [[ "$gh_cred_host" == *:* ]]; then
              # Git compares the port without its leading zeros, and an empty
              # one is the default (R9).
              gh_cred_port="${gh_cred_host##*:}"
              while [[ "$gh_cred_port" == 0?* ]]; do gh_cred_port="${gh_cred_port#0}"; done
              [[ -z "$gh_cred_port" || "$gh_cred_port" == 443 ]] || continue
              gh_cred_host="${gh_cred_host%:*}"
            fi
            gh_cred_part1="" gh_cred_part2="" gh_cred_part3=""
            IFS=. read -r gh_cred_part1 gh_cred_part2 gh_cred_part3 <<< "$gh_cred_host"
            # shellcheck disable=SC2053 # the parts are git's host patterns: glob on purpose
            if [[ -z "$gh_cred_host" || "$gh_cred_host" == github.com ]] \
              || [[ "$gh_cred_host" == *'*'* && -z "$gh_cred_part3" && -n "$gh_cred_part2" && github == $gh_cred_part1 && com == $gh_cred_part2 ]]; then
              if [[ "$gh_cred_has_value" -eq 0 ]]; then
                gh_cred_valueless=1
              else
                gh_cred_unmatched=1
              fi
            fi
            continue
          fi
        fi
        if [[ "$gh_cred_has_value" -eq 0 ]]; then
          gh_cred_valueless=1
        elif [[ -z "$gh_cred_value" ]]; then
          gh_cred_first=""
          gh_cred_count=0
          gh_cred_unmatched=0
        else
          [[ "$gh_cred_count" -gt 0 ]] || gh_cred_first="$gh_cred_value"
          gh_cred_count=$((gh_cred_count + 1))
        fi
      done
      # The managed line is `!<gh path> auth git-credential`, rendered with the
      # gh found at apply time: a gh moved or removed since then leaves git
      # running a command that is not there.
      gh_cred_bin="${gh_cred_managed#!}"
      gh_cred_bin="${gh_cred_bin% auth git-credential}"
      if [[ -n "$git_config_why" ]]; then
        warn "GitHub HTTPS credential helper not checked: $git_config_why"
      elif [[ "$git_config_rc" -gt 1 || ! -r "$gh_cred_file" ]]; then
        # 1 is "no such entry", which the lines below tell apart, but also
        # what git config --file --get ends with on a file it may not read.
        warn "GitHub HTTPS credential helper not checked: git cannot read $gh_cred_file, or list the helpers it is set to ask"
      elif [[ "$gh_cred_valueless" -eq 1 ]]; then
        warn "GitHub HTTPS credential helper broken: a global credential helper entry for github.com (or a URL under it) has no value (\`helper\` without \`=\`), and git stops its credential lookup there with an error"
      elif [[ "$gh_cred_unmatched" -eq 1 ]]; then
        warn "GitHub HTTPS credential helper not confirmed: a global credential section whose URL may cover github.com (a path, a user, the default port, no host or a wildcard) also sets a helper, which doctor does not match (value not shown)"
      elif [[ -n "$gh_cred_managed" && "$gh_cred_first" == "$gh_cred_managed" ]]; then
        if [[ -f "$gh_cred_bin" && -x "$gh_cred_bin" ]]; then
          ok "GitHub HTTPS credential helper -> gh (managed $gh_cred_file)"
        else
          action "GitHub HTTPS credential helper in $gh_cred_file runs a gh this user cannot run, or that is not there (value not shown); git cannot get GitHub's token from it — run chezmoi apply to render the gh on PATH now" \
            "\$ chezmoi apply"
        fi
      else
        warn "GitHub HTTPS credential helper is not the managed gh helper in $gh_cred_file (git asks another helper first: a later setting clears the list, or the file lost its reset or its helper for https://github.com; value not shown)"
      fi
      item "approximate check: doctor reads the machine-wide settings from outside any repository, so a context's local file read by an includeIf gitdir (~/.config/git/<context>.gitconfig) is not followed, and only https URLs count (docs/git-identity.md)"
    elif [[ -e "$gh_cred_file" ]]; then
      warn "GitHub HTTPS credential helper not checked: $gh_cred_file is not a regular file"
    elif target_unknown "$gh_cred_file"; then
      warn "whether $gh_cred_file exists cannot be told, so the GitHub HTTPS credential helper is not checked"
    elif gh_cred_path="$(command -v gh 2>/dev/null)" && [[ "$gh_cred_path" =~ $gh_cred_plain ]]; then
      action "GitHub HTTPS credential helper not managed yet: $gh_cred_file missing (gh-credential-helper module)" \
        "\$ chezmoi apply"
    elif [[ -n "$gh_cred_path" ]]; then
      warn "gh is on PATH at a path the managed helper line cannot carry unquoted (value not shown); GitHub HTTPS uses the system credential helper"
    else
      warn "gh not on PATH: GitHub HTTPS uses the system credential helper (once gh is installed, chezmoi apply renders the managed one)"
    fi
  elif [[ -f "$gh_cred_file" ]]; then
    if module_active_for_profile "$profile" gh-credential-helper; then
      action "enableGhCredentialHelper=false but $gh_cred_file lingers; the managed ~/.gitconfig includes it, so where git reads that, a helper it sets stays in effect (not checked) — run chezmoi apply to prune it" \
        "\$ chezmoi apply"
    else
      action "enableGhCredentialHelper=false but $gh_cred_file lingers, left by another profile; the managed ~/.gitconfig includes it, so where git reads that, a helper it sets stays in effect (not checked), and this profile does not manage the file, so chezmoi apply will NOT remove it; remove it by hand" \
        "\$ rm -i $(shell_quote_safe "$gh_cred_file")"
    fi
  elif [[ -e "$gh_cred_file" || -L "$gh_cred_file" ]]; then
    action "enableGhCredentialHelper=false but $gh_cred_file lingers, and it is not a regular file doctor can reach (a directory, or a link that leads nowhere?), so whether git takes a helper from it is not checked" \
      "\$ ls -ld $(shell_quote_safe "$gh_cred_file")   # then remove it by hand"
  elif target_unknown "$gh_cred_file"; then
    warn "enableGhCredentialHelper=false but whether $gh_cred_file lingers cannot be told"
  else
    ok "GitHub HTTPS credential helper not managed (enableGhCredentialHelper=false)"
  fi
  # git-ignore module (#248): the managed global gitignore sits at git's
  # DEFAULT excludes location (~/.config/git/ignore), which git reads only
  # while core.excludesFile is unset — in the global AND the system scope
  # (system-only values count; Codex review) — and XDG_CONFIG_HOME does not
  # redirect it. An explicitly EMPTY core.excludesFile is not "unset": git
  # then reads no global excludes file at all. The managed ~/.gitconfig
  # deliberately does not pin core.excludesFile: an explicit value would
  # silently override a host's own excludesFile (an unmanaged
  # ~/.config/git/config on a work machine). So doctor reports whether the
  # managed file is the one git actually reads (git_path_setting,
  # shared with preflight), and whether it still carries the agent
  # local-only patterns. Patterns are checked as exact lines: `git
  # check-ignore` needs a repository and doctor creates nothing; the real
  # ignore behaviour is pinned by test-git-ignore.sh.
  if module_active_for_profile "$profile" git-ignore; then
    managed_ignore="$HOME/.config/git/ignore"
    excludes_setting="$(git_path_setting core.excludesFile)"
    # Unset, git reads its default place.
    [[ "$excludes_setting" != unset ]] || excludes_setting="path $(git_default_excludes_file)"
    managed_ignore_state="$(path_state "$managed_ignore")"
    if [[ "$managed_ignore_state" == unknown ]]; then
      warn "global gitignore: whether the managed $managed_ignore exists cannot be told"
    elif [[ "$managed_ignore_state" == directory || "$managed_ignore_state" == other ]]; then
      action "global gitignore: $managed_ignore is not a regular file, so the managed patterns are not in it" \
        "\$ ls -ld $(shell_quote_safe "$managed_ignore")   # move what is there out of the way first" \
        "$(chezmoi_apply_step "$managed_ignore")"
    elif [[ "$managed_ignore_state" == absent ]]; then
      action "global gitignore missing: $managed_ignore (git-ignore module) — agent local-only files (.agent-packets/, .agent-session-progress/, .claude/settings.local.json) are excluded only where a repo's own .gitignore says so" \
        "$(chezmoi_apply_step "$managed_ignore")"
    elif [[ "$excludes_setting" == error ]]; then
      warn "global gitignore: whether the managed $managed_ignore is in effect is not checked: ${git_config_why:-git cannot read core.excludesFile (no value, or a ~user that is not there)}"
    elif [[ "$excludes_setting" == empty ]]; then
      warn "global gitignore: core.excludesFile is explicitly empty (global or system config), so git reads NO global excludes file — the managed $managed_ignore is not in effect; unset the key to restore git's default location"
    elif ! git_path_setting_is "$excludes_setting" "$managed_ignore"; then
      # The value may be a URL with a credential in it, set there by mistake.
      warn "global gitignore: git reads another file, not the managed $managed_ignore (core.excludesFile in the global or system config, value not shown, or XDG_CONFIG_HOME, redirects it) — the managed agent local-only patterns are not in effect"
    elif ! ignore_lines="$(cat "$managed_ignore" 2>/dev/null)"; then
      warn "global gitignore: $managed_ignore cannot be read, so its patterns are not checked, and git skips it too"
    else
      missing_ignore_patterns=""
      for ignore_pattern in '.agent-packets/' '.agent-session-progress/' '**/.claude/settings.local.json'; do
        [[ $'\n'"$ignore_lines"$'\n' == *$'\n'"$ignore_pattern"$'\n'* ]] \
          || missing_ignore_patterns="${missing_ignore_patterns:+$missing_ignore_patterns }$ignore_pattern"
      done
      if [[ -z "$missing_ignore_patterns" ]]; then
        ok "global gitignore: managed $managed_ignore is what git reads; excludes .agent-packets/, .agent-session-progress/ and **/.claude/settings.local.json in every repo"
      else
        action "global gitignore: $managed_ignore lacks: $missing_ignore_patterns (drifted from the managed file)" \
          "$(chezmoi_apply_step "$managed_ignore")"
      fi
    fi
  else
    ok "global gitignore not managed (git-ignore module inactive for profile $profile)"
  fi
else
  warn "git not found"
fi

# enableGitHookGates wires the commit-boundary git hook gates (#196): thin
# shims in ~/.config/git-hook-gates/hooks exec agent-tools'
# personal-git-hook-dispatcher (pre-commit -> public-safety gate then
# git-identity gate, commit-msg -> public-safety gate on the message then AI
# trailer gate, pre-merge-commit / prepare-commit-msg -> git-identity gate
# alone (agent-tools#449), then chain to the repo's own .git/hooks; every
# other declared stage only chains, #361), and global
# core.hooksPath points at the shim directory via the unconditional include in
# the managed ~/.gitconfig. The wiring is a TWO-KEY gate: the capability
# (intent) AND a complete agent-tools deploy in the destination (readiness;
# the templates render empty otherwise). Report the whole chain honestly:
# shims + hooksPath are dotfiles' side, the four gate scripts are
# agent-tools'. The dispatcher is FAIL-CLOSED (exit 2) when a gate NEXT TO IT
# is missing — the readiness check must cover all four scripts, not just the
# dispatcher, or a partial deploy shows green while commits are blocked
# (Codex review, PR #197; the pre-commit stage gained personal-git-identity-
# gate in agent-tools#281, so the list grew from three to four in #239 —
# keep it identical to .chezmoitemplates/git-hook-gates-armed and
# preflight.sh). Best-effort guardrail, NOT an enforcement boundary: a
# repo-local core.hooksPath (husky etc.) bypasses it, --no-verify skips every
# gate but the git-identity one in prepare-commit-msg (agent-tools#449), and
# git am runs none (docs/git-hook-gates.md).
section "git hook gates (report-only)"
# The shim stages are the module's declared .config/git-hook-gates/hooks/*
# paths (modules.yaml is the one list; #361 grew it from pre-commit /
# commit-msg to every stage the dispatcher passes through).
hook_gates_stages=()
hook_gates_unlisted=0
hook_gates_decls="$(module_paths git-hook-gates)" || { hook_gates_decls=""; hook_gates_unlisted=1; }
while IFS= read -r hook_gates_decl; do
  case "$hook_gates_decl" in
    .config/git-hook-gates/hooks/*) hook_gates_stages+=("${hook_gates_decl##*/}") ;;
  esac
done <<< "$hook_gates_decls"
if [[ "$(capability_value "$profile" enableGitHookGates)" == "true" ]]; then
  if module_active_for_profile "$profile" git-hook-gates; then
    # Two separate questions. hook_gates_wired: is the global core.hooksPath
    # at the managed shim directory. hook_gates_commit_armed: does git commit
    # still reach a managed shim, i.e. is one of the stages every commit runs
    # (pre-commit, prepare-commit-msg, commit-msg) present, executable and
    # managed. With the deploy incomplete, both together mean commits are
    # blocked fail-closed, however many other shims are missing or replaced
    # (#615 review: an overwritten pre-push must not soften that warning).
    # Either can be 2, not known: a value git cannot read, a shim this user
    # cannot. hook_gates_reached joins the two for the deploy lines below.
    hook_gates_wired=1
    hook_gates_commit_armed=0
    hook_gates_all_shims_ok=1
    hook_gates_present=0
    # A shim that is there can still have been replaced (#615): a hook
    # installer follows the global core.hooksPath into this shared directory
    # (git lfs install --force writes its pre-push / post-checkout /
    # post-commit / post-merge hooks there), and every repo then runs that
    # hook for the stage instead of the gates and the chain to its own
    # .git/hooks. git_hook_shim_managed (lib-policy.sh) checks the shape
    # every rendered shim has (#!/bin/sh, comments and the one dispatcher
    # exec line), so a hand edit that exits or runs something else before
    # the exec line counts too (#646); the body is never shown, only the
    # stage names. A shim it cannot read is reported as such, not as
    # overwritten.
    hook_gates_missing=""
    hook_gates_missing_files=()
    hook_gates_overwritten=""
    hook_gates_overwritten_files=()
    hook_gates_unreadable=""
    for hook_stage in ${hook_gates_stages[@]+"${hook_gates_stages[@]}"}; do
      if [[ -f "$hook_gates_dir/hooks/$hook_stage" && -x "$hook_gates_dir/hooks/$hook_stage" ]]; then
        hook_gates_present=$((hook_gates_present + 1))
        hook_gates_shim_state=0
        git_hook_shim_managed "$hook_gates_dir/hooks/$hook_stage" "$hook_stage" || hook_gates_shim_state=$?
        case "$hook_gates_shim_state" in
          0)
            case "$hook_stage" in
              pre-commit | prepare-commit-msg | commit-msg) hook_gates_commit_armed=1 ;;
            esac
            ;;
          1)
            hook_gates_overwritten+=" $hook_stage"
            hook_gates_overwritten_files+=("$hook_gates_dir/hooks/$hook_stage")
            ;;
          *) hook_gates_unreadable+=" $hook_stage" ;;
        esac
      elif target_unknown "$hook_gates_dir/hooks/$hook_stage"; then
        hook_gates_unreadable+=" $hook_stage"
      else
        hook_gates_missing+=" $hook_stage"
        hook_gates_missing_files+=("$hook_gates_dir/hooks/$hook_stage")
      fi
    done
    if [[ "$hook_gates_unlisted" -eq 1 ]]; then
      warn "which shims belong in $hook_gates_dir/hooks could not be read (.chezmoidata/modules.yaml), so none of them is checked"
      hook_gates_all_shims_ok=0
      hook_gates_commit_armed=2
    fi
    if [[ -n "$hook_gates_missing" ]]; then
      action "shim missing, not a regular file, or not executable:$hook_gates_missing in $hook_gates_dir/hooks" \
        "$(chezmoi_apply_step "${hook_gates_missing_files[@]}")   # only once the agent-tools deploy is complete: apply does not write them before that (docs/git-hook-gates.md)"
      hook_gates_all_shims_ok=0
    fi
    if [[ -n "$hook_gates_overwritten" ]]; then
      action "shim overwritten or edited (not just #!/bin/sh, comments and the one dispatcher exec line; body not shown):$hook_gates_overwritten in $hook_gates_dir/hooks — likely a hook installer that wrote into the shared core.hooksPath directory (git lfs install --force, for one), or a hand edit; these stages may no longer run the gates and the chain to each repo's own .git/hooks" \
        "$(chezmoi_apply_step "${hook_gates_overwritten_files[@]}")   # restores the managed shims" \
        "then put that tool's hook in each repo's own .git/hooks/<stage>, which the shim chains to, and never --force it into the shared directory (docs/git-hook-gates.md; the per-tool steps there are unverified)"
      hook_gates_all_shims_ok=0
    fi
    if [[ -n "$hook_gates_unreadable" ]]; then
      if [[ "$hook_gates_commit_armed" -eq 0 ]]; then
        case "$hook_gates_unreadable " in
          *" pre-commit "* | *" prepare-commit-msg "* | *" commit-msg "*) hook_gates_commit_armed=2 ;;
        esac
      fi
      warn "shim that cannot be read, or cannot be told to be there, so whether it is still the managed one is unknown:$hook_gates_unreadable in $hook_gates_dir/hooks"
      hook_gates_all_shims_ok=0
    fi
    if [[ "${#hook_gates_stages[@]}" -eq 0 && "$hook_gates_unlisted" -eq 0 ]]; then
      warn "no shim declared for the git-hook-gates module in modules.yaml; the hooks are not wired"
    elif [[ "$hook_gates_all_shims_ok" -eq 1 ]]; then
      ok "shims present, executable and managed (each execs the dispatcher): all $hook_gates_present declared stages in $hook_gates_dir/hooks"
    fi
    # The value lives in the INCLUDED hooks.gitconfig (#196). Without git,
    # git_path_setting cannot ask: that is an error too, never "not set".
    hook_gates_setting="$(git_path_setting core.hooksPath)"
    if [[ "$hook_gates_setting" == error ]]; then
      warn "global core.hooksPath not checked: ${git_config_why:-git cannot read it (no value, or a ~user that is not there), and stops with an error where it looks for a hook}"
      hook_gates_wired=2
    elif git_path_setting_is "$hook_gates_setting" "$hook_gates_dir/hooks"; then
      ok "global core.hooksPath -> managed shim directory"
    elif [[ "$hook_gates_setting" == unset ]]; then
      if [[ "$hook_gates_fix_first" -eq 1 ]]; then
        # --actions-only drops the warns that say this apply would arm
        # scripts this user cannot run; the fix is a next action before this
        # one (registered before the Git section), and the step says so.
        action "global core.hooksPath is not set (chezmoi apply arms it via the ~/.gitconfig include once the agent-tools deploy is complete)" \
          "\$ chezmoi apply   # only after the agent-tools deploy is fixed (the git hook gates deploy action, listed before every apply; docs/git-hook-gates.md)"
      else
        action "global core.hooksPath is not set (chezmoi apply arms it via the ~/.gitconfig include once the agent-tools deploy is complete)" \
          "\$ chezmoi apply   # after agent-tools has deployed the dispatcher + gates (docs/git-hook-gates.md)"
      fi
      hook_gates_wired=0
    else
      warn "global core.hooksPath is empty or points somewhere else (value not shown); the managed gates are NOT on the commit path"
      hook_gates_wired=0
    fi
    # Whether a git commit reaches the gates now.
    if [[ "$hook_gates_wired" -eq 1 && "$hook_gates_commit_armed" -eq 1 ]]; then
      hook_gates_reached=yes
    elif [[ "$hook_gates_wired" -eq 0 || ( "$hook_gates_wired" -eq 1 && "$hook_gates_commit_armed" -eq 0 ) ]]; then
      hook_gates_reached=no
    else
      hook_gates_reached=unknown
    fi
    # A script apply does not arm on: the next apply removes the wiring that
    # is there, or leaves the gates off, whatever it was run for. So the
    # deploy comes before every apply in the next actions (#763).
    hook_gates_redeploy="deploy them again as this user (agent-tools' scripts/setup.sh --apply), or fix their owner and mode; not deployed, or without the owner-execute bit:$hook_gates_unarmable"
    # With only those fixed, an apply would arm the gates on the others.
    hook_gates_unrunnable_only=""
    for hook_gates_script in $hook_gates_unrunnable; do
      [[ " $hook_gates_unarmable " == *" $hook_gates_script "* ]] || hook_gates_unrunnable_only+=" $hook_gates_script"
    done
    [[ -z "$hook_gates_unrunnable_only" ]] \
      || hook_gates_redeploy+="; not readable and executable by this user:$hook_gates_unrunnable_only"
    hook_gates_disarms="do this before any chezmoi apply: an apply now removes the wiring of the gates, and commits then pass without them"
    hook_gates_stays_off="do this before any chezmoi apply: until then an apply leaves the gates off"
    [[ -z "$hook_gates_unarmable" ]] || hook_gates_deploy_listed=1
    if [[ -z "$hook_gates_unarmable" && -n "$hook_gates_armunknown" ]]; then
      # The mode could not be read (git_hook_gate_script_armable): whether
      # apply arms or keeps the gates is unknown, never "DISARMS" or "will
      # NOT arm" (Codex review on PR #731). Whether commits are blocked now
      # only needs -r and -x, so that is still said.
      hook_gates_unknown_tail=""
      if [[ -n "$hook_gates_unrunnable" && "$hook_gates_reached" == yes ]]; then
        hook_gates_unknown_tail="; this user cannot read and execute:$hook_gates_unrunnable, so git commit is BLOCKED fail-closed now"
      elif [[ -n "$hook_gates_unrunnable" ]]; then
        hook_gates_unknown_tail="; this user cannot read and execute:$hook_gates_unrunnable either"
      fi
      warn "whether chezmoi apply arms or keeps the commit gates is not checked: the owner-execute bit of:$hook_gates_armunknown in $hook_gates_deploy_dir could not be read (a directory on the way that cannot be entered, or a GNU stat ahead of the system one on PATH?)$hook_gates_unknown_tail"
    elif [[ -z "$hook_gates_unarmable" && -z "$hook_gates_unrunnable" ]]; then
      ok "agent-tools deploy complete: dispatcher + all three gates executable in $hook_gates_deploy_dir (bodies owned by agent-tools sync)"
    elif [[ "$hook_gates_reached" == unknown && -z "$hook_gates_unarmable" ]]; then
      warn_listed "agent-tools deploy not readable and executable by the current user:$hook_gates_unrunnable in $hook_gates_deploy_dir — every git commit fails closed if it reaches the gates (not checked, see above), or once chezmoi apply arms them; make them readable and executable by this user first (agent-tools sync as this user, or fix their owner and mode)"
    elif [[ "$hook_gates_reached" == unknown ]]; then
      action_first "agent-tools deploy incomplete, or without the owner-execute bit, in $hook_gates_deploy_dir, and whether git commit reaches the gates now is not checked (see above): commits may run the gates, pass without them or be blocked" \
        "$hook_gates_redeploy" "do this before any chezmoi apply: an apply now removes the wiring of the gates, or leaves them off"
    elif [[ -z "$hook_gates_unarmable" && "$hook_gates_reached" == yes ]]; then
      warn_listed "agent-tools deploy not readable and executable by the current user while the hooks are wired (apply arms on the owner-execute bit, which these carry):$hook_gates_unrunnable in $hook_gates_deploy_dir — git commit is BLOCKED fail-closed until this user can run them (agent-tools sync as this user, or fix their owner and mode)"
    elif [[ -z "$hook_gates_unarmable" ]]; then
      warn_listed "agent-tools deploy not readable and executable by the current user (apply arms on the owner-execute bit, which these carry):$hook_gates_unrunnable in $hook_gates_deploy_dir — chezmoi apply would arm the commit gates and every git commit then fail closed; make them readable and executable by this user first (agent-tools sync as this user, or fix their owner and mode)"
    elif [[ -z "$hook_gates_unrunnable" && "$hook_gates_reached" == yes ]]; then
      action_first "agent-tools deploy runs for the current user, but the next chezmoi apply DISARMS the commit gates (it arms on the owner-execute bit, which these lack):$hook_gates_unarmable in $hook_gates_deploy_dir — commits run the gates until then; give them the owner-execute bit before the next apply (agent-tools sync as this user, or fix their owner and mode)" \
        "$hook_gates_redeploy" "$hook_gates_disarms"
    elif [[ -z "$hook_gates_unrunnable" ]]; then
      action_first "agent-tools deploy runs for the current user, but chezmoi apply will NOT arm the commit gates (it arms on the owner-execute bit, which these lack):$hook_gates_unarmable in $hook_gates_deploy_dir — give them the owner-execute bit first (agent-tools sync as this user, or fix their owner and mode)" \
        "$hook_gates_redeploy" "$hook_gates_stays_off"
    elif [[ "$hook_gates_reached" == yes ]]; then
      action_first "agent-tools deploy INCOMPLETE while the hooks are wired: git commit is BLOCKED fail-closed until agent-tools sync restores the dispatcher and all three gates in $hook_gates_deploy_dir" \
        "$hook_gates_redeploy" "$hook_gates_disarms"
    else
      action_first "agent-tools deploy incomplete (dispatcher and/or a gate missing in $hook_gates_deploy_dir; agent-tools sync deploys them) and the wiring is also incomplete — commit behavior may be stage-dependent or blocked until sync and apply both complete" \
        "$hook_gates_redeploy" "$hook_gates_stays_off"
    fi
    # The dispatcher and the gates start through `#!/usr/bin/env ruby` (#805).
    # Only whether this PATH has one is looked at, and it is not run: git
    # started elsewhere can have another PATH (docs/git-hook-gates.md).
    if hook_gates_ruby="$(ruby_on_path)"; then
      ok "ruby on PATH for the dispatcher and the gates: $(display_safe "$hook_gates_ruby")"
    elif [[ "$hook_gates_reached" == yes ]]; then
      warn "no executable ruby on PATH, and the dispatcher and the gates start through env ruby: with this PATH every git commit is BLOCKED, and the other hooks fail too (docs/git-hook-gates.md)"
    else
      warn "no executable ruby on PATH, and the dispatcher and the gates start through env ruby: with this PATH every git commit fails once it reaches the gates (docs/git-hook-gates.md)"
    fi
    item "best-effort guardrail: a repo-local core.hooksPath (husky etc.) bypasses the gates, --no-verify skips all but the git-identity check in prepare-commit-msg, and git am / an apply-backend rebase run none (docs/git-hook-gates.md)"
  else
    warn "enableGitHookGates=true but the git-hook-gates module is inactive for this profile (shims and hooksPath not managed — dangling capability)"
  fi
else
  # Disabled is only honest if no wiring lingers from before the flip: a
  # leftover hooksPath/shim pair still routes (or blocks) every commit until
  # it is removed (Codex review, PR #197). The next apply prunes it only where
  # the git-hook-gates module is active (template self-gate); after a profile
  # switch the module is unlisted, .chezmoiignore skips the targets and apply
  # never touches them, so the remedy is removing them by hand (#201, #258).
  hook_gates_lingering=0
  hook_gates_unread=""
  [[ "$hook_gates_unlisted" -eq 0 ]] || hook_gates_unread="which shims belong in $hook_gates_dir/hooks could not be read (.chezmoidata/modules.yaml)"
  for hook_stage in ${hook_gates_stages[@]+"${hook_gates_stages[@]}"}; do
    if [[ -e "$hook_gates_dir/hooks/$hook_stage" ]]; then
      hook_gates_lingering=1
    elif target_unknown "$hook_gates_dir/hooks/$hook_stage"; then
      hook_gates_unread="whether $hook_gates_dir/hooks holds a shim cannot be told"
    fi
  done
  hook_gates_setting="$(git_path_setting core.hooksPath)"
  if [[ "$hook_gates_setting" == error ]]; then
    hook_gates_unread+="${hook_gates_unread:+, and }${git_config_why:-git cannot read core.hooksPath (no value, or a ~user that is not there)}"
  elif git_path_setting_is "$hook_gates_setting" "$hook_gates_dir/hooks"; then
    hook_gates_lingering=1
  fi
  if [[ "$hook_gates_lingering" -eq 1 ]] && module_active_for_profile "$profile" git-hook-gates; then
    action "enableGitHookGates=false but gate wiring lingers (shim and/or core.hooksPath still present) — run chezmoi apply to prune it" \
      "\$ chezmoi apply"
  elif [[ "$hook_gates_lingering" -eq 1 ]]; then
    hook_gates_leftovers=""
    [[ -e "$hook_gates_dir/hooks.gitconfig" ]] && hook_gates_leftovers+=" $(shell_quote_safe "$hook_gates_dir/hooks.gitconfig")"
    for hook_stage in ${hook_gates_stages[@]+"${hook_gates_stages[@]}"}; do
      [[ -e "$hook_gates_dir/hooks/$hook_stage" ]] && hook_gates_leftovers+=" $(shell_quote_safe "$hook_gates_dir/hooks/$hook_stage")"
    done
    if [[ -n "$hook_gates_leftovers" ]]; then
      action "enableGitHookGates=false but gate wiring lingers (shim and/or core.hooksPath still present), left by another profile — this profile does not manage ~/.config/git-hook-gates, so chezmoi apply will NOT remove it (#201); remove it by hand" \
        "\$ rm -i$hook_gates_leftovers" \
        "\$ ${git_config_outside[*]} --show-origin --get core.hooksPath   # must no longer point at ~/.config/git-hook-gates/hooks; if it still does, remove that line at the origin shown"
    else
      action "enableGitHookGates=false but global core.hooksPath still points at the managed shim directory, set outside the managed include — this profile does not manage ~/.config/git-hook-gates, so chezmoi apply will NOT change it (#201)" \
        "\$ ${git_config_outside[*]} --show-origin --get core.hooksPath   # find where it is set, then remove that line"
    fi
  elif [[ -n "$hook_gates_unread" ]]; then
    warn "enableGitHookGates=false but whether gate wiring lingers is not checked: $hook_gates_unread"
  else
    ok "git hook gates not wired (enableGitHookGates=false)"
  fi
fi

section "Git identity contexts"
# The managed identity reset (#202) is what makes a missing / empty context
# file fail closed: ~/.gitconfig includes it before each non-personal context
# file, and Git silently ignores a missing include. A partial apply (README
# Quickstart step 3 used to apply ~/.gitconfig alone, #241) therefore leaves
# the personal remote fallback leaking into work / client / sandbox / agent
# repos without any error. Presence-only check; the remedy is the same apply
# the Quickstart names (the parent directory target is required).
identity_reset_file="$HOME/.config/git-profile/identity-reset.gitconfig"
# Whether it is there: 1, 0, or 2 when that cannot be told or it is no regular
# file. git reads a link to /dev/null as an empty file, which resets nothing,
# and fails on a directory: 2 says neither "refused" nor "inherits" (#767).
identity_reset_present=1
if module_active_for_profile "$profile" git-profile; then
  identity_reset_state="$(path_state "$identity_reset_file")"
  if [[ "$identity_reset_state" == file ]]; then
    ok "identity reset file present: $identity_reset_file (non-personal contexts fail closed without a context file)"
  elif [[ "$identity_reset_state" == unknown ]]; then
    identity_reset_present=2
    warn "whether the identity reset file $identity_reset_file exists cannot be told, so neither can whether the fail-closed boundary of #202 is in place"
  elif [[ "$identity_reset_state" == directory || "$identity_reset_state" == other ]]; then
    identity_reset_present=2
    action "identity reset is not a regular file: $identity_reset_file — whether the fail-closed boundary of #202 is in place is not checked" \
      "\$ ls -ld $(shell_quote_safe "$identity_reset_file")   # move what is there out of the way first" \
      "$(chezmoi_apply_step "$identity_reset_file")"
  else
    identity_reset_present=0
    action "identity reset file missing: $identity_reset_file — the fail-closed boundary of #202 is NOT in place: in a non-personal repo without its context file, a remote matching the personal patterns (hasconfig in ~/.gitconfig) inherits the personal identity instead of refusing to commit (other repos are still refused by useConfigOnly)" \
      "$(chezmoi_apply_step "$identity_reset_file")"
  fi
else
  item "identity reset not managed for this profile (git-profile module inactive)"
fi
# An existing identity file is also checked for COMPLETENESS, presence-only:
# git lists it, which tells whether user.name / user.email are set and
# non-empty; the values are never printed. A partial file is the one state the
# managed identity reset (#202) cannot fail close — Git refuses an empty name
# but accepts an empty email (the action below describes Git itself). doctor
# reports it before any commit; at commit time only the git hook gates'
# git-identity gate refuses it, where those gates are armed (#239). Elsewhere
# commits under that root carry an empty ident, visibly broken rather than
# another context's identity. A file git cannot parse is reported as such, not
# as partial.
for context in personal work client sandbox agent; do
  identity_file="$HOME/.config/git/$context.gitconfig"
  project_root="$HOME/src/$context"
  identity_state="$(path_state "$identity_file")"
  if [[ "$identity_state" == file ]]; then
    if [[ -n "$git_file_why" ]]; then
      item "identity file exists: $identity_file (completeness not checked: $git_file_why)"
    elif git_config_in_file "$identity_file" --list; [[ "$git_config_rc" -ne 0 ]]; then
      warn "identity file exists but git cannot parse it: $identity_file (syntax error?) — commits under $project_root fail until it is fixed"
    else
      # Two kinds of "no value": a key that is UNSET and a key set to an
      # explicit EMPTY value (the last entry of a key counts).
      # With the reset in place both yield an empty ident. Without it they
      # differ: an explicit empty value still overrides whatever applied
      # before, but an unset key keeps it — the personal identity, in a repo
      # whose remote matches the personal patterns. The value itself is never
      # printed (key names only).
      # A third kind: a key with NO value at all (`name` on a line by itself,
      # git's boolean shorthand). git's identity reader rejects it outright
      # ("missing value for 'user.email'", fatal), so it is neither empty nor
      # unset — it breaks every commit under the root regardless of the reset
      # and of the entries after it. The listing has the key alone there (it
      # is only matched, never printed).
      identity_missing=""
      identity_unset=""
      identity_bare=""
      for identity_key in user.name user.email; do
        identity_value="unset"
        for identity_entry in ${git_config_records[@]+"${git_config_records[@]}"}; do
          case "$identity_entry" in
            "$identity_key") identity_value="bare"; break ;;
            # git takes the newlines at the ends of a value away.
            "$identity_key"$'\n'*[!$'\n']*) identity_value="set" ;;
            "$identity_key"$'\n'*) identity_value="empty" ;;
          esac
        done
        case "$identity_value" in
          bare) identity_bare+="${identity_bare:+ }$identity_key" ;;
          empty) identity_missing+="${identity_missing:+ }$identity_key" ;;
          unset)
            identity_missing+="${identity_missing:+ }$identity_key"
            identity_unset+="${identity_unset:+ }$identity_key"
            ;;
        esac
      done
      identity_entry=""
      git_config_records=()
      if [[ -n "$identity_bare" ]]; then
        action "identity file has a key without a value: $identity_file ($identity_bare) — git rejects the whole identity (fatal: missing value), so commits under $project_root fail until it is fixed" \
          "give $identity_bare a value in $identity_file, or remove the line (local-only, never managed; docs/git-identity.md)"
      elif [[ -z "$identity_missing" ]]; then
        ok "identity file exists: $identity_file"
      elif [[ "$identity_reset_present" -eq 2 && "$context" != "personal" ]]; then
        # An explicitly empty key too: with a directory there git fails first.
        action "identity file is partial: $identity_file has no $identity_missing, and whether the identity reset is in effect is not checked (see above), so what commits under $project_root get is not known${identity_unset:+ (the unset $identity_unset may come from the personal identity)}" \
          "set $identity_missing in $identity_file (local-only, never managed; docs/git-identity.md) and fix the identity reset (see above)"
      elif [[ "$identity_reset_present" -eq 1 || "$context" == "personal" || -z "$identity_unset" ]]; then
        action "identity file is partial: $identity_file has no $identity_missing — commits under $project_root get an empty ident (a missing name is refused; a missing email is accepted as <> and shows as no-identity in the prompt)" \
          "set $identity_missing in $identity_file (local-only, never managed; docs/git-identity.md); until then a missing email is refused at commit time only where the git hook gates' git-identity gate is armed (#239)"
      else
        # Inheritance and the commit outcome are separate facts: an unset
        # key inherits, but an explicitly empty NAME still refuses the commit
        # (Git rejects an empty name; an empty email is accepted as <>).
        identity_outcome="a mixed identity that is not refused"
        case " $identity_missing " in
          *" user.name "*)
            case " $identity_unset " in
              *" user.name "*) ;;
              *) identity_outcome="but the commit is still refused because user.name is explicitly empty" ;;
            esac
            ;;
        esac
        action "identity file is partial: $identity_file has no $identity_missing (and the identity reset is missing: the unset $identity_unset inherits the personal identity in a repo under $project_root whose remote matches the personal patterns — $identity_outcome; an explicitly empty key stays empty)" \
          "set $identity_missing in $identity_file (local-only, never managed; docs/git-identity.md) and apply the identity reset (see above)"
      fi
    fi
  elif [[ "$identity_state" == unknown ]]; then
    warn "whether the identity file $identity_file exists cannot be told"
  elif [[ "$identity_state" == directory || "$identity_state" == other ]]; then
    action "identity file is not a regular file: $identity_file — which identity commits under $project_root get is not checked" \
      "\$ ls -ld $(shell_quote_safe "$identity_file")   # move what is there out of the way, then create the file if the context is used (local-only, never managed; docs/git-identity.md)"
  elif target_unknown "$project_root"; then
    warn "identity file missing: $identity_file, and whether the project root $project_root exists cannot be told"
  elif [[ -d "$project_root" ]]; then
    if [[ "$identity_reset_present" -eq 1 || "$context" == "personal" ]]; then
      action "project root exists but identity file missing: $identity_file" \
        "create $identity_file with the [user] name/email for the $context context (local-only, never managed; docs/git-identity.md) — commits under $project_root are refused until then, except in a repo whose own config sets both"
    elif [[ "$identity_reset_present" -eq 2 ]]; then
      action "project root exists but identity file missing: $identity_file, and whether the identity reset is in effect is not checked (see above) — without it, a repo under $project_root whose remote matches the personal patterns takes the personal identity instead of being refused" \
        "create $identity_file with the [user] name/email for the $context context (local-only, never managed; docs/git-identity.md) and fix the identity reset (see above)"
    else
      action "project root exists but identity file missing: $identity_file (and the identity reset is missing too: a repo under $project_root whose remote matches the personal patterns inherits the personal identity instead of being refused; other repos are still refused)" \
        "create $identity_file with the [user] name/email for the $context context (local-only, never managed; docs/git-identity.md) and apply the identity reset (see above)"
    fi
  else
    item "context unused, identity file not configured: $context"
  fi
done

section "Git remote URLs"
if [[ -n "$git_file_why" ]]; then
  # A git that does not run fails every question, and 1 would read as "no
  # remote". An error in its global or system configuration fails every
  # question too (2.54.0): one line here, not one that blames each repo.
  warn "remote URLs not scanned: $git_file_why"
else
  scanned_repos=0
  flagged_remotes=0
  remote_scan_failures=0
  for root in "$DOTFILES_ROOT" "$HOME/src/personal" "$HOME/src/work" "$HOME/src/client" "$HOME/src/sandbox" "$HOME/src/agent"; do
    # Only a CONFIRMED absence is "no root here": `-d` reads every failure to
    # stat as absence, so a root that exists but cannot be entered (permission
    # denied on it or on a parent such as ~/src, not a directory, a symlink
    # loop) would be skipped silently and its repos never named as not
    # checked. The errno is taken from the builtin cd in a subshell, as for
    # the Codex rules dir: the C locale keeps the message stable, the
    # strerror is matched at the END only (the message embeds the path), and
    # the raw error is never echoed (#359).
    if ! root_error="$( (LC_ALL=C; cd -P -- "$root") 2>&1 )"; then
      case "$root_error" in
        *": No such file or directory") continue ;;
      esac
      remote_scan_failures=$((remote_scan_failures + 1))
      warn "remote URL scan INCOMPLETE: root $(display_safe "$root") could not be opened (permission denied on it or on a parent, not a directory or a symlink loop?); the repos under it are not checked"
      continue
    fi
    # A listing that fails partway (a dir under the root cannot be opened)
    # is INCOMPLETE, not empty: the markers it did print are still scanned,
    # the rest is named as not checked. -H follows the root itself when it
    # is a symlink (the probe above opened its target; without -H find would
    # print nothing and exit 0, a false clean) but still not a symlinked
    # entry below it, as for the Codex rules dir (#359).
    if ! repo_markers="$(find -H "$root" -maxdepth 4 -name .git -prune -print 2>/dev/null)"; then
      remote_scan_failures=$((remote_scan_failures + 1))
      warn "remote URL scan INCOMPLETE: repositories under $(display_safe "$root") could not be listed completely (permission denied or a symlink loop?); the repos it did not list are not checked"
    fi
    while IFS= read -r git_marker; do
      [[ -z "$git_marker" ]] && continue
      repo="$(dirname "$git_marker")"
      # A remote config that cannot be read is not a scan result: the repo is
      # named as not checked and left out of the scanned count (#359).
      if ! remote_hits="$(git_remotes_with_credentials "$repo")"; then
        remote_scan_failures=$((remote_scan_failures + 1))
        warn "remote URL scan INCOMPLETE: the remote config of repo=$(display_safe "$repo") could not be read (permission denied, not a repository, a dangling gitdir pointer or an unparsable config?); its remotes not checked"
        continue
      fi
      scanned_repos=$((scanned_repos + 1))
      while IFS= read -r remote_name; do
        [[ -z "$remote_name" ]] && continue
        flagged_remotes=$((flagged_remotes + 1))
        warn "credential-like userinfo in remote URL: repo=$(display_safe "$repo") remote=$(display_safe "$remote_name") (URL not shown)"
      done <<< "$remote_hits"
    done <<< "$repo_markers"
  done
  ok "scanned repositories: $scanned_repos"
  if [[ "$flagged_remotes" -gt 0 ]]; then
    warn "remotes with credential-like userinfo: $flagged_remotes"
  fi
  if [[ "$remote_scan_failures" -gt 0 ]]; then
    warn "remote URL scan INCOMPLETE: $remote_scan_failures root(s) / repo(s) could not be listed or read (see above); do NOT read this as clean"
  elif [[ "$flagged_remotes" -eq 0 ]]; then
    ok "no credential-like userinfo in remote URLs"
  fi
fi

section "npm hardening"
ok "npmHardeningMode=$npm_mode"
if [[ "$npm_mode" == "off" ]]; then
  ok "npm hardening intentionally unmanaged"
elif ! command -v npm >/dev/null 2>&1; then
  warn "npm not found"
elif [[ ! -x "$deadline_perl" ]]; then
  warn "npm not checked: $deadline_perl, which ends an npm that waits without end, is not there"
elif ! npm_version="$(npm_quiet --version 2>/dev/null)" || [[ -z "$npm_version" ]]; then
  # A mise shim resolves on PATH even when no node runtime is installed; the
  # unguarded probe used to kill the whole doctor here via set -e, breaking
  # the report-only contract (#144).
  warn "npm on PATH but not runnable (shim without a runtime?); skipping npm checks"
else
  ! version_shaped "$npm_version" || ok "npm: $(display_safe "$npm_version")"
  for key in min-release-age before ignore-scripts save-exact fund audit userconfig globalconfig; do
    if value="$(npm_quiet config get "$key" 2>/dev/null)"; then
      item "npm $key=$(display_safe "$value")"
    else
      item "npm $key: npm config get failed"
    fi
  done
  npm_major="${npm_version%%.*}"
  npm_minor="$(printf '%s' "$npm_version" | LC_ALL=C cut -d. -f2 2>/dev/null)"
  npm_age_supported=false
  # Guard before the arithmetic test: [[ -gt ]] evaluates its operands as
  # arithmetic, so a non-numeric component resolves as a variable name and
  # aborts the shell under set -u (the old 2>/dev/null hid even that) (#144).
  if ! version_shaped "$npm_version" || [[ ! "$npm_major" =~ ^[0-9]+$ || ! "$npm_minor" =~ ^[0-9]+$ ]]; then
    warn "npm version '$(display_safe "$npm_version")' not recognized; cannot check min-release-age support"
  elif [[ "$npm_major" -gt 11 || ( "$npm_major" -eq 11 && "$npm_minor" -ge 10 ) ]]; then
    npm_age_supported=true
    ok "npm supports min-release-age (>= 11.10)"
  else
    warn "npm older than 11.10, min-release-age is not enforced"
  fi
  if [[ "$npm_mode" == "enforce" ]]; then
    while IFS='=' read -r key expected; do
      [[ -z "$key" ]] && continue
      # What a failed npm printed before it failed is no answer.
      if ! actual="$(npm_quiet config get "$key" 2>/dev/null)"; then
        warn "enforce expects npm $key=$expected, but it is not checked: npm config get failed"
      elif [[ "$actual" == "$expected" ]]; then
        ok "npm $key=$expected"
      else
        warn "enforce expects npm $key=$expected, current: $(display_safe "$actual") (apply pending?)"
      fi
    done <<'EOF'
ignore-scripts=true
save-exact=true
fund=false
audit=true
EOF
    # The 7-day wait has two forms, by npm version (#443). Current npm (11.19
    # checked) keeps min-release-age as its own key and computes the cutoff
    # only when flattening, so `npm config get min-release-age` reads 7 and
    # `before` stays null. Older npm (the #91 era) flattened the age into
    # `before` (now - <days>) and deleted the key. npm_wait_verdict (lib)
    # tells the two and what is neither; every answer it rests on is asked
    # for here first, and one that did not come ends as "not checked" (#767).
    # `npm config get before` prints null both for an unset `before` and for
    # one a source sets to null, and that null replaces the wait like any set
    # `before`. `npm config list` prints only the keys a source sets, a
    # `key = value` line each (one a higher source overrides is commented out
    # with `;`), so unset means the listing reads and has no uncommented
    # `before = ` line in any source. It reads when it has the age just
    # answered, which some source sets (11.20.0); without that line it is no
    # listing, whatever else it says.
    # `--long=false` keeps a `long=true` in some source from adding npm's
    # defaults, `before = null` among them, and
    # `--json=false` keeps a `json=true` from turning the listing into the
    # merged JSON config, which has no such line even for a set `before`.
    # Inside a package npm also lists its package.json publishConfig (used at
    # publish time only) without `;`, so a publishConfig `before` warns too,
    # as does a null `before` in a source below the age's, which leaves the
    # wait on: the sources are not compared here. The match runs on the shell
    # variable: a here-string needs a temp file on bash 3.2 (doctor must not
    # need TMPDIR, #446), and `printf | grep -q` under pipefail reads a match
    # as a miss when grep exits early and printf dies of SIGPIPE.
    # node ships with npm, so it is there to parse npm's Date string portably;
    # one it cannot parse yields no epoch, which is no time ~7 days ago.
    npm_wait_gap=""
    npm_before_listed=unknown
    npm_before_epoch=""
    npm_now=""
    if ! npm_age="$(npm_quiet config get min-release-age 2>/dev/null)"; then
      npm_wait_gap="npm config get min-release-age failed"
    elif ! npm_before="$(npm_quiet config get before 2>/dev/null)"; then
      npm_wait_gap="npm config get before failed"
    elif [[ "$npm_age" != 7 && "$npm_age" != null ]]; then
      : # whatever before is, the wait is another one
    elif [[ -n "$npm_before" && "$npm_before" != null ]]; then
      if ! npm_before_epoch="$(node -e 'const t=Date.parse(process.argv[1]||"");process.stdout.write(Number.isNaN(t)?"":String(Math.floor(t/1000)))' -- "$npm_before" 2>/dev/null)"; then
        npm_wait_gap="node could not read the date before is set to"
      elif ! npm_now="$(date +%s 2>/dev/null)" || [[ ! "$npm_now" =~ ^[0-9]+$ ]]; then
        npm_wait_gap="date gave no time to compare before with"
      fi
    elif [[ "$npm_age" == 7 && "$npm_before" == null && "$npm_age_supported" == true ]] \
      && npm_listing=$'\n'"$(npm_quiet config list --long=false --json=false 2>/dev/null)"$'\n' \
      && [[ "$npm_listing" == *$'\n''min-release-age = 7'$'\n'* ]]; then
      npm_before_listed=no
      [[ "$npm_listing" != *$'\n''before = '* ]] || npm_before_listed=yes
    fi
    if [[ -n "$npm_wait_gap" ]]; then
      warn "enforce expects npm min-release-age=7, but it is not checked: $npm_wait_gap"
    else
      npm_wait="$(npm_wait_verdict "$npm_age" "$npm_before" "$npm_age_supported" "$npm_before_listed" "$npm_before_epoch" "$npm_now")"
      case "$npm_wait" in
        age) ok "npm min-release-age=7 honored (before unset)" ;;
        before) ok "npm min-release-age=7 honored (before=$(display_safe "$npm_before"))" ;;
        *)
          case "$npm_wait" in
            npm-too-old) npm_age_hint="npm version not confirmed to enforce it, see above" ;;
            before-null) npm_age_hint="a config source sets before explicitly, and a set before replaces the wait when in the same or a higher source, even as null" ;;
            before-unknown) npm_age_hint="npm config list could not be read, so a before set explicitly to null cannot be ruled out" ;;
            before-other) npm_age_hint="a set before replaces the wait when in the same or a higher config source" ;;
            *) npm_age_hint="apply pending?" ;;
          esac
          warn "enforce expects npm min-release-age=7 with before unset (or before ~= now-7d), current: min-release-age=$(display_safe "${npm_age:-(no value)}") before=$(display_safe "${npm_before:-(no value)}") ($npm_age_hint)"
          ;;
      esac
    fi
    # min-release-age-exclude names packages (or globs) the wait and `before`
    # skip; the managed ~/.npmrc sets none, so any entry loosens the wait.
    # `npm config get` prints the list comma-joined, where an entry named
    # undefined or null reads the same as a key the npm does not know or one
    # left unset. `npm config list --json` prints the merged config with typed
    # values instead (a key this npm does not know is absent), and node counts
    # the entries the way npm flattens the key (11.19 checked): each entry as a
    # string, split on commas, trimmed with JavaScript's trim (CR and NBSP
    # too), empty and repeated names dropped. An absent key counts as empty,
    # as that npm excludes nothing. A value that is not a list, a listing that
    # is not a JSON object, one without `registry` (every npm has a value for
    # it, so that is not the merged config) or an npm error object (an `error`
    # key holding an object; a config key named error holds a string and is
    # no error) cannot
    # be counted, and an npm that fails cannot be read (it still prints an
    # error object, so its status is checked before node runs): both warn.
    # The listing reaches node on stdin, never in argv (it holds the whole
    # config); node reads it to the end before it writes the count, so the
    # pipe cannot cut a count short. Only the count is shown: the names can
    # be private package names.
    if npm_list_json="$(npm_quiet config list --json 2>/dev/null)"; then
      npm_exclude_count="$(printf '%s' "$npm_list_json" | node -e '
        let s = ""
        process.stdin.setEncoding("utf8")
        process.stdin.on("data", d => { s += d })
        process.stdin.on("end", () => {
          let c
          try { c = JSON.parse(s) } catch (e) { process.exit(1) }
          const has = k => Object.prototype.hasOwnProperty.call(c, k)
          if (c === null || typeof c !== "object" || Array.isArray(c)) process.exit(1)
          if (has("error") && c.error !== null && typeof c.error === "object") process.exit(1)
          if (!has("registry")) process.exit(1)
          if (!has("min-release-age-exclude")) { process.stdout.write("0"); return }
          const v = c["min-release-age-exclude"]
          if (!Array.isArray(v)) process.exit(1)
          const names = v.flatMap(e => String(e).split(",")).map(e => e.trim()).filter(Boolean)
          process.stdout.write(String(new Set(names).size))
        })' 2>/dev/null)" || npm_exclude_count=""
      if [[ ! "$npm_exclude_count" =~ ^[0-9]+$ ]]; then
        warn "npm min-release-age-exclude could not be counted; cannot confirm no package skips the 7-day wait"
      elif [[ "$npm_exclude_count" -eq 0 ]]; then
        ok "npm min-release-age-exclude empty"
      else
        warn "enforce expects npm min-release-age-exclude empty, current: $npm_exclude_count entry(ies) skip the 7-day wait (names not shown)"
      fi
    else
      warn "npm min-release-age-exclude could not be read; cannot confirm no package skips the 7-day wait"
    fi
  fi
fi

section "Corepack"
corepack_mode="$(capability_value "$profile" corepackMode)"
ok "corepackMode=$corepack_mode"
if [[ "$corepack_mode" == "off" ]]; then
  ok "corepack intentionally unmanaged"
elif ! command -v corepack >/dev/null 2>&1; then
  # Node 25 ships without corepack (#500): there, report mode has nothing to
  # report, while enable mode still needs it for the pnpm / yarn shims.
  if corepack_node_major="$(node_without_corepack)"; then
    if [[ "$corepack_mode" == "enable" ]]; then
      warn "corepackMode=enable but corepack not found: Node $corepack_node_major ships without it (since Node 25); install it with 'npm i -g corepack', then run 'corepack enable' manually"
    else
      ok "corepack not on PATH: Node $corepack_node_major ships without it (since Node 25); install it with 'npm i -g corepack' if a project needs it"
    fi
  else
    warn "corepack not found"
  fi
elif ! corepack_version="$(corepack --version 2>/dev/null)" || ! version_shaped "$corepack_version"; then
  # As for npm above: a mise shim resolves on PATH though the active Node has
  # no corepack (#767). From Node 25 on that is how mise leaves it as long as
  # an older Node is installed too; still, nothing ran, so it is no ok.
  if [[ "$corepack_mode" == "enable" ]]; then
    warn "corepackMode=enable but corepack on PATH is not runnable (shim without a runtime?); install it for the active Node with 'npm i -g corepack', then run 'corepack enable' manually"
  elif corepack_node_major="$(node_without_corepack)"; then
    item "corepack on PATH but not runnable: Node $corepack_node_major ships without it (since Node 25); install it with 'npm i -g corepack' if a project needs it"
  else
    warn "corepack on PATH but not runnable (shim without a runtime?)"
  fi
else
  ok "corepack: $(display_safe "$corepack_version")"
fi
if [[ "$corepack_mode" == "enable" ]] && command -v corepack >/dev/null 2>&1; then
  for pm in pnpm yarn; do
    pm_path="$(command -v "$pm" 2>/dev/null || true)"
    if [[ -n "$pm_path" ]]; then
      item "$pm shim: $pm_path"
    else
      warn "corepackMode=enable but $pm not resolvable (run 'corepack enable' manually)"
    fi
  done
fi

section "software catalog (report-only)"
# Drift between packages.yaml and what is actually installed. report_catalog_drift
# is report-only (always returns 0) and skips any missing package manager;
# the only fail path in doctor stays the policy validation at the top.
# brew fetches its API data when its copy is older than 7 days (41 MB, some
# 20 seconds), and nothing else ended a brew that hangs: it gets a deadline of
# its own here, and no answer in time is an INCOMPLETE inventory (#767).
# The lists are asked for here, before the $(...) installed_inventory reads
# them in: the handlers that end a probe together with doctor are those of
# this shell, and a Ctrl-C would leave one started in a subshell behind.
# brew runs with TERM and HUP ignored, as every probe does with INT (bash
# starts a process substitution that way): sent to doctor's whole process
# group, either would otherwise end the probe first and leave a child of it
# that lives on where probe_cleanup, which goes from parent to child, does not
# find it (Codex review, PR #780).
brew_deadline=60
brew_asked=()
brew_rcs=()
brew_lists=()
brew_run() { trap '' TERM HUP; brew "$@"; } # in the probe's own subshell
brew_ask() {
  local probe_deadline="$brew_deadline"
  bounded_probe brew_run "$@"
  brew_asked+=("brew $*")
  brew_rcs+=("$probe_rc")
  brew_lists+=("$probe_lines")
}
# brew_answered brew ARG... — the answer brew_ask got to that call.
brew_answered() {
  local i
  for ((i = 0; i < ${#brew_asked[@]}; i++)); do
    [[ "${brew_asked[$i]}" == "$*" ]] || continue
    [[ -n "${brew_rcs[$i]}" ]] || return 124
    printf '%s' "${brew_lists[$i]}"
    return "${brew_rcs[$i]}"
  done
  return 1
}
if manager_present brew_formula; then
  brew_ask list --formula -1
  brew_ask leaves
  brew_ask list --cask -1
fi
INVENTORY_RUNNER=brew_answered
# Counts only for a profile that says false to both: anything else, a value
# that could not be read included, hides no warning.
if [[ "$(capability_value "$profile" installPackages)" == "false" && "$(capability_value "$profile" installGuiApps)" == "false" ]]; then
  report_catalog_drift count || true
else
  report_catalog_drift || true
fi

section "runtime and shell"
# report_go_install_target — where `go install` puts binaries here. The
# managed mise config leaves GOBIN unset (go.set_gobin = false) so the
# software catalog's go_install tools land in ~/go/bin, the path the managed
# statusLine and agent-tools usage reader run tacho from (#305). Anything
# else (a GOBIN exported by a shell activated before the config was applied,
# or GOBIN / GOPATH set elsewhere) means install-packages.sh installs where
# those never look. Report-only.
# fold_slashes PATH — print PATH with each run of `/` folded to one and a
# trailing `/` dropped, so two spellings of one directory compare equal
# without touching the filesystem. The replacement is a variable: bash 3.2
# keeps the backslash of a literal `\/` in it.
fold_slashes() {
  local dir="$1" slash=/
  while [[ "$dir" == *//* ]]; do
    dir="${dir//\/\//$slash}"
  done
  printf '%s' "${dir%/}"
}
report_go_install_target() {
  local target home_dir
  home_dir="${HOME%/}"
  # PATH first: it matters (go-installed tools by name) whether or not Go
  # itself is here or answers.
  case ":$PATH:" in
    *":$home_dir/go/bin:"*) ;;
    *) item "PATH here lacks ~/go/bin, so go-installed tools do not resolve by name (the managed ~/.zshenv appends it; open a new shell)" ;;
  esac
  if ! command -v go >/dev/null 2>&1; then
    item "go not on PATH; go install target not checked"
    return 0
  fi
  if ! target="$(go_bin_dir)"; then
    warn "go install target could not be determined (go env failed or gave an unusable path); not checked against ~/go/bin"
    return 0
  fi
  # go env returns GOBIN as spelled, so the same directory can come back with
  # a trailing `/` or a doubled `//` (#329): compare the two with those
  # folded away, or as the same directory (-ef), like the other sections.
  if [[ "$(fold_slashes "$target")" == "$(fold_slashes "$home_dir/go/bin")" || "$target" -ef "$home_dir/go/bin" ]]; then
    ok "go install target: ~/go/bin (catalog go_install tools land where the managed statusLine and usage reader run them)"
  else
    # An action, not a warn: it must reach --actions-only, and ahead of the
    # usage reader's install-packages step (later section), because the
    # installer judges "installed" by this same target and would skip a
    # tool already sitting in the old one.
    action "go install target is $(display_safe "$target"), not ~/go/bin — catalog go_install tools (e.g. tacho for the statusLine and the usage reader) land outside the managed path, and install-packages.sh judges them installed there" \
      "$(chezmoi_apply_step "$home_dir/.config/mise/config.toml" "$home_dir/.zshenv")   # leaves GOBIN unset; ~/go/bin on PATH" \
      "\$ exec env -u GOBIN -u GOPATH zsh -l   # a new shell: an exported GOBIN / GOPATH is inherited otherwise (go.set_gobin only stops mise from setting it)" \
      "# and do not set GOBIN / GOPATH elsewhere (e.g. ~/.zshrc.local); then re-run doctor"
  fi
}
if [[ "$(capability_value "$profile" enableRuntimeManagement)" == "true" ]]; then
  command_status mise || true
  report_go_install_target
else
  ok "runtime management disabled for profile"
fi
# enableDirenv selects this check only (#401): the managed ~/.zshrc registers
# the direnv hook wherever direnv is installed, whatever the capability says,
# so the off branch must not read as "direnv is off".
if [[ "$(capability_value "$profile" enableDirenv)" == "true" ]]; then
  command_status direnv || true
else
  item "direnv check skipped for profile (enableDirenv=false selects the check only; the shell hook still loads an allowed .envrc wherever direnv is installed)"
fi
for command_name in zsh starship; do
  command_status "$command_name" || true
done

# report_launchd_definition NAME LABEL PLIST — whether the job LABEL, whose
# `launchctl print` output is in probe_text, was loaded from what PLIST says
# now (#765): launchd keeps the definition it read, so a plist changed since
# then has no effect until a person loads it again.
report_launchd_definition() {
  local name="$1" label="$2" plist="$3" domain state
  if ! command -v plutil >/dev/null 2>&1; then
    item "$name: the loaded definition is not compared with the plist: plutil not on PATH (not macOS?)"
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1; then
    item "$name: the loaded definition is not compared with the plist: jq not on PATH"
    return 0
  fi
  domain="gui/$(id -u)"
  state="$(launchd_definition_state "$(launchd_plist_definition "$plist" "$label")" "$(printf '%s' "$probe_text" | launchd_loaded_definition "$domain/$label")")"
  case "$state" in
    same) ok "$name: the loaded definition is the plist's (program, PATH, times)" ;;
    "differs "*)
      action "$name: launchd runs $label by an older definition than $plist (not the same: ${state#differs }); it reads the plist again when the job is loaded again, or at the next login" \
        "\$ launchctl bootout $domain/$label   # stops a run in progress" \
        "\$ launchctl bootstrap $domain $(shell_quote_safe "$plist")"
      ;;
    no-installed) warn "$name: the loaded definition is not compared with the plist: $plist could not be read, is not the plist of $label, or holds a value of a form doctor does not compare" ;;
    *) warn "$name: the loaded definition is not compared with the plist: the answer of launchctl print is not whole, or has a line doctor does not know (launchd_loaded_definition in scripts/lib-policy.sh lists those it knows)" ;;
  esac
}

# launchd_job_loaded NAME LABEL PLIST — asks `launchctl print` about the
# managed job LABEL of this login session and reports every answer that does
# not say it is loaded, under NAME (#765). Returns 0 only when it is loaded,
# with launchd_job_state and launchd_job_end set for the caller, which knows
# what they mean for its job: one that always runs, or one that runs now and
# then. A loaded job is compared with PLIST too. It starts and stops nothing.
launchd_job_state=""
launchd_job_end=""
launchd_job_loaded() {
  local name="$1" label="$2" plist="$3" domain kind
  if ! command -v launchctl >/dev/null 2>&1; then
    item "$name job not checked: launchctl not on PATH (not macOS?)"
    return 1
  fi
  domain="gui/$(id -u)"
  bounded_probe launchctl print "$domain/$label"
  { read -r kind; IFS= read -r launchd_job_state; IFS= read -r launchd_job_end; } \
    <<< "$(launchd_job_answer "$probe_rc" <<< "$probe_lines")"
  launchd_job_state="$(display_safe "$launchd_job_state")"
  launchd_job_end="$(display_safe "$launchd_job_end")"
  case "$kind" in
    loaded)
      report_launchd_definition "$name" "$label" "$plist"
      return 0
      ;;
    not-loaded)
      item "$name job not loaded: launchd loads it at the next login unless a person disabled it (launchctl disable); to start it now a person runs launchctl bootstrap $domain $(shell_quote_safe "$plist")"
      ;;
    no-state) warn "$name job not checked: launchctl print showed no state line" ;;
    no-answer) warn "$name job not checked: launchctl print gave no answer within ${probe_deadline}s" ;;
    *) warn "$name job not checked: launchctl print failed (exit $probe_rc)" ;;
  esac
  return 1
}

section "1Password"
if [[ "$(capability_value "$profile" allowSecretsAccess)" == "true" ]]; then
  # Presence only: doctor never runs op (#662). An op command reaches for
  # the 1Password app's data, so each doctor run an agent started raised
  # the macOS privacy prompt for the terminal app; granting it would let
  # every agent in that terminal read other apps' data. The sign-in state
  # is the user's to check by running op whoami. (Before #662 doctor ran
  # op whoami under bounded_probe, #231.)
  if command -v op >/dev/null 2>&1; then
    ok "op found (sign-in not checked: doctor does not run op; run op whoami yourself to check)"
  else
    warn "op not found"
  fi
else
  ok "secret access disabled for profile"
fi

section "SSH (1Password agent)"
# enable1PasswordSSH gates the agent setting in the managed ~/.ssh/config
# (scoped to github.com, never Host *; the op socket path is public-safe).
# AGENTS.md requires a capability to drive a doctor section. Report-only and
# contents-blind: doctor never reads ~/.ssh/config or probes the agent socket.
# Machine-specific hosts/keys live in ~/.ssh/config.local (docs/ssh.md).
if [[ "$(capability_value "$profile" enable1PasswordSSH)" == "true" ]]; then
  if module_active_for_profile "$profile" ssh-1password; then
    ok "enable1PasswordSSH=true; managed ~/.ssh/config carries the 1Password agent for github.com (scoped, not Host *); machine-specific hosts go in ~/.ssh/config.local"
  else
    warn "enable1PasswordSSH=true but the ssh-1password module is inactive for this profile (no managed SSH config carries the agent setting; dangling capability)"
  fi
else
  ok "1Password SSH agent not managed (enable1PasswordSSH=false)"
fi

section "private-backup (report-only)"
# Report-only and contents-blind (issue #60). Resolve the PUBLIC baseline
# (backup-paths.yaml) and show whether each target exists; the local
# supplement is reported by EXISTENCE ONLY — never parsed, counted, or
# read, per docs/local-overrides.md. The state marker (repo-external)
# gives backup presence and last-success time. doctor never reads any
# captured file, the archive, or the supplement's contents.
if [[ ! -f "$BACKUP_PATHS_FILE" ]]; then
  warn "backup catalog missing: $BACKUP_PATHS_FILE"
elif ! baseline_rows="$(backup_paths 2>/dev/null)"; then
  # Capture first so a yq/parse failure becomes a warning instead of a
  # healthy-looking "0/0 present" (a failed process substitution would not
  # fail the while loop).
  warn "could not read backup catalog; skipping baseline resolution"
else
  baseline_present=0
  baseline_total=0
  while IFS= read -r bp_line; do
    bp_line="${bp_line#*|}"
    bp_path="${bp_line#*|}"
    [[ -z "$bp_path" ]] && continue
    baseline_total=$((baseline_total + 1))
    if [[ -e "$HOME/$bp_path" ]]; then
      item "baseline present: $bp_path"
      baseline_present=$((baseline_present + 1))
    else
      item "baseline absent: $bp_path"
    fi
  done <<< "$baseline_rows"
  ok "baseline targets: $baseline_present/$baseline_total present"
fi

# Local supplement: existence only. Do not parse, count, or read it.
backup_supplement="$HOME/.config/dotfiles/backup-paths.local"
if [[ -f "$backup_supplement" ]]; then
  item "local supplement present (contents not inspected)"
else
  item "local supplement absent"
fi

# State marker: presence + last success + archive name + count, nothing else.
# The marker is repo-external and could be stale or hand-edited, so treat
# its fields as untrusted: display_safe them, keep only the archive's file
# name, and require a numeric count — anything odd is shown as "unknown"
# rather than echoed verbatim to the terminal.
backup_marker="$HOME/.local/state/dotfiles/private-backup.json"
if [[ -f "$backup_marker" ]]; then
  bm() { display_safe "$(yq -p=json -o=tsv "$1" "$backup_marker" 2>/dev/null || true)"; }
  marker_last="$(bm '.last_success // ""')"
  marker_archive_raw="$(bm '.archive // ""')"
  marker_count="$(bm '.file_count // ""')"
  # capture_incomplete (#242): a boolean, so `// "unknown"` would turn false
  # into unknown — read it as a string instead. Absent (a marker written
  # before #242) is UNKNOWN, never assumed complete.
  marker_incomplete_raw="$(bm '.capture_incomplete | tostring')"
  # The archive's last path component is cut with parameter expansion, not
  # basename: basename reads a name that starts with "-" (what backup --out
  # ./-name records) as an option and fails, and as the last command of an
  # && list that failure ended doctor under set -e (#444). A value that
  # leaves no component (empty, or ending in "/") is unknown.
  marker_archive="${marker_archive_raw##*/}"
  [[ -n "$marker_archive" ]] || marker_archive="unknown"
  [[ "$marker_count" =~ ^[0-9]+$ ]] || marker_count="unknown"
  case "$marker_incomplete_raw" in
    true) marker_capture="INCOMPLETE" ;;
    false) marker_capture="complete" ;;
    *) marker_capture="unknown" ;;
  esac
  if [[ -z "$marker_last" ]]; then
    warn "backup marker present but unreadable"
  elif [[ "$marker_capture" == "INCOMPLETE" ]]; then
    action "last backup: $marker_last (archive: $marker_archive, files: $marker_count) was INCOMPLETE: a declared directory could not be fully enumerated, an existing file could not be read or has a name the archive cannot carry, or a declared path was refused or could not be checked, so files can be missing from that archive" \
      "fix the entries the backup run warned about, then run ./scripts/private-backup.sh backup again with --out PATH"
  else
    ok "last backup: $marker_last (archive: $marker_archive, files: $marker_count, capture: $marker_capture)$(utc_time_age "$marker_last" "$(date +%s)")"
  fi
  unset -f bm
elif profile_allows_secrets_access "$profile"; then
  warn "no backup recorded yet (run ./scripts/private-backup.sh backup --out PATH; see docs/private-backup.md)"
else
  # The backup runtime gate refuses profiles without allowSecretsAccess, so
  # "never ran" is the designed steady state here, not an actionable warning.
  item "no backup recorded (backup requires allowSecretsAccess=true; refused for profile $profile by design)"
fi

section "private-backup auto (report-only)"
# private-backup-auto module (#671): a launchd user agent
# (~/Library/LaunchAgents/local.dotfiles.private-backup.plist) starts the
# managed wrapper (~/.config/dotfiles/private-backup-auto) at login and daily
# at 12:00; the wrapper backs up to the directory a person named in
# ~/.config/dotfiles/private-backup-auto.local when its last complete backup
# is 7 days old, and keeps a record of its own. This section reports the two
# files, the destination file (its form only: the path is never printed and
# the destination is never touched, since a stat of an iCloud Drive path from
# an agent's shell can raise a permission prompt, #662), the record and the
# job's state from `launchctl print` through bounded_probe. The record is
# repo-external and could be hand-edited, so every field is checked for its
# type and form, and a record with anything odd is reported as such, never
# as a result. It starts and stops nothing.
pba_label="local.dotfiles.private-backup"
pba_plist="$HOME/Library/LaunchAgents/$pba_label.plist"
pba_wrapper="$HOME/.config/dotfiles/private-backup-auto"
pba_dest_file="$HOME/.config/dotfiles/private-backup-auto.local"
pba_record="$HOME/.local/state/dotfiles/private-backup-auto.json"
pba_log="$HOME/Library/Logs/dotfiles-private-backup.log"
pba_stale_days=14
pba_time_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
pba_day_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
pba_int_re='^(0|[1-9][0-9]{0,14})$'
pba_name_re='^private-backup-auto-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.age$'
# report_pba_record CONFIGURED — the wrapper's record. With CONFIGURED 0 (no
# destination file: the job is stopped) nothing is warned about its age.
# Every field must have the JSON type and the form the wrapper writes, and
# the fields must agree (a time is the UTC time of the epoch next to it; a
# complete run names its archive and its time): the wrapper's
# record_fields_ok rules, kept equal to these. A record that fails is
# reported as such, and none of its values is shown as a result (the
# wrapper moves it aside and starts a new count at its next run).
# pba_result is the last run's result once the record is found sound, and
# empty otherwise. No record at all, when the destination file has been there
# for longer than a backup may be old, is a warning (#765): the job never ran,
# or stopped each time before it could write one. That there is none, and how
# long the file has been there, are each read or said to be not checked.
pba_result=""
report_pba_record() {
  local configured="$1" fields pipes schema attempt attempt_epoch day result code archive complete epoch archives since pending bad="" age days
  if [[ ! -e "$pba_record" && ! -L "$pba_record" ]]; then
    if ! absence_confirmed "$pba_record"; then
      warn "private-backup auto: record $pba_record not checked: its directory cannot be entered"
      return 0
    fi
    [[ "$configured" -eq 1 ]] || return 0
    age="$(file_mtime "$pba_dest_file" 2>/dev/null)" || age=""
    if [[ ! "$age" =~ ^[0-9]+$ ]]; then
      warn "private-backup auto: no automatic run recorded, and whether one is overdue is not checked: the modification time of $pba_dest_file could not be read"
      return 0
    fi
    age=$(($(date +%s) - age))
    if [[ "$age" -gt $((pba_stale_days * 86400)) ]]; then
      warn "private-backup auto: no automatic run recorded, although $pba_dest_file is $((age / 86400)) days old, over $pba_stale_days: the job does not run, or stops before it can write its record; see $pba_log"
    else
      item "private-backup auto: no automatic run recorded yet (launchd starts the wrapper at the next login and daily at 12:00)"
    fi
    return 0
  fi
  # Joined by "|": read splits a run of tabs as one, so an empty field would
  # shift the ones after it. A wrong type becomes "x", which no form accepts.
  # A symlink is unreadable, as to the wrapper, which moves it aside.
  if [[ ! -f "$pba_record" || -L "$pba_record" ]] || ! fields="$(yq -p=json -o=tsv '[
      ([.. | select(tag == "!!str") | select(test("[[:cntrl:]]"))] | length | tostring),
      (if (.schema_version | tag) == "!!int" then (.schema_version | tostring) else "x" end),
      (if (.last_attempt | tag) == "!!str" then .last_attempt else "x" end),
      (if (.last_attempt_epoch | tag) == "!!int" then (.last_attempt_epoch | tostring) else "x" end),
      (if (.last_attempt_day | tag) == "!!str" then .last_attempt_day else "x" end),
      (if (.last_result | tag) == "!!str" then .last_result else "x" end),
      (if (.last_exit | tag) == "!!int" or (.last_exit | tag) == "!!null" then (.last_exit | tostring) else "x" end),
      (if (.last_archive | tag) == "!!str" then .last_archive else "x" end),
      (if (.last_complete | tag) == "!!str" then .last_complete else "x" end),
      (if (.last_complete_epoch | tag) == "!!int" then (.last_complete_epoch | tostring) else "x" end),
      (if (.archives | tag) == "!!int" then (.archives | tostring) else "x" end),
      (if (.count_since | tag) == "!!str" then .count_since else "x" end),
      (if (.pending_archive | tag) == "!!str" then .pending_archive else "x" end),
      "."
    ] | join("|")' "$pba_record" 2>/dev/null)"; then
    warn "private-backup auto: record $pba_record unreadable (the wrapper moves it aside and starts a new count at its next run)"
    return 0
  fi
  # No string in the record holds a control character (yq counts them first:
  # $(...) drops a NUL byte without a trace), the fields are closed by the
  # "|." mark ($(...) strips trailing line breaks; the mark keeps one at the
  # end of the last field in view), none holds a control character (a line
  # break would end read early and drop the fields after it), and there are
  # exactly twelve.
  if [[ "$fields" != '0|'*'|.' ]]; then
    warn "private-backup auto: record $pba_record unreadable (the wrapper moves it aside and starts a new count at its next run)"
    return 0
  fi
  fields="${fields#0|}"
  fields="${fields%|.}"
  pipes="${fields//[!|]/}"
  if [[ "$fields" == *[[:cntrl:]]* || ${#pipes} -ne 11 ]]; then
    warn "private-backup auto: record $pba_record unreadable (the wrapper moves it aside and starts a new count at its next run)"
    return 0
  fi
  IFS='|' read -r schema attempt attempt_epoch day result code archive complete epoch archives since pending <<< "$fields"
  [[ "$schema" == 1 ]] || bad="$bad schema_version"
  [[ "$attempt" =~ $pba_time_re ]] || bad="$bad last_attempt"
  [[ "$attempt_epoch" =~ $pba_int_re ]] || bad="$bad last_attempt_epoch"
  [[ "$day" =~ $pba_day_re ]] || bad="$bad last_attempt_day"
  case "$result" in
    started | complete | incomplete | unknown | failed) ;;
    *) bad="$bad last_result" ;;
  esac
  [[ "$code" =~ ^(0|[1-9][0-9]{0,2}|null)$ ]] || bad="$bad last_exit"
  [[ -z "$archive" || "$archive" =~ $pba_name_re ]] || bad="$bad last_archive"
  [[ -z "$complete" || "$complete" =~ $pba_time_re ]] || bad="$bad last_complete"
  [[ "$epoch" =~ $pba_int_re ]] || bad="$bad last_complete_epoch"
  [[ "$archives" =~ $pba_int_re ]] || bad="$bad archives"
  [[ "$since" =~ $pba_time_re ]] || bad="$bad count_since"
  [[ -z "$pending" || "$pending" =~ $pba_name_re ]] || bad="$bad pending_archive"
  # The fields must agree: each time is the UTC time of its epoch (none
  # without a complete backup), and a complete run names its archive and
  # that time.
  if [[ -z "$bad" ]]; then
    [[ "$(utc_time_of "$attempt_epoch")" == "$attempt" ]] || bad="$bad last_attempt"
    if [[ "$epoch" == 0 ]]; then
      [[ -z "$complete" ]] || bad="$bad last_complete"
    elif [[ "$(utc_time_of "$epoch")" != "$complete" ]]; then
      bad="$bad last_complete"
    fi
    # Each result with the fields the wrapper writes with it.
    case "$result" in
      started) [[ "$code" == null && -z "$archive" && -n "$pending" ]] || bad="$bad last_result" ;;
      complete) [[ "$code" == 0 && -n "$archive" && -z "$pending" && "$complete" == "$attempt" ]] || bad="$bad last_result" ;;
      incomplete | unknown) [[ "$code" == 0 && -n "$archive" && -z "$pending" ]] || bad="$bad last_result" ;;
      failed)
        if [[ "$code" == null ]]; then
          [[ -z "$archive" ]] || bad="$bad last_result"
        else
          [[ -z "$pending" ]] || bad="$bad last_result"
        fi
        ;;
    esac
  fi
  if [[ -n "$bad" ]]; then
    warn "private-backup auto: record $pba_record has values of an unexpected form or that disagree (${bad# }); none of it is reported as a result, and the wrapper moves it aside and starts a new count at its next run"
    return 0
  fi
  pba_result="$result"
  case "$result" in
    complete)
      ok "private-backup auto: last run $attempt complete (archive: $archive)"
      ;;
    started)
      warn "private-backup auto: last run $attempt did not finish: it was stopped, its result could not be recorded, or it is running now; the wrapper tries again the next day and counts the archive it named if that is in the destination; see $pba_log"
      ;;
    incomplete)
      warn "private-backup auto: last run $attempt was INCOMPLETE (archive: ${archive:-none}): files can be missing from it; the wrapper tries again the next day, and $pba_log names the paths concerned and says why"
      ;;
    unknown)
      warn "private-backup auto: last run $attempt could not be confirmed (the shared marker did not name its archive with a capture state); the wrapper tries again the next day; see $pba_log"
      ;;
    failed)
      if [[ "$code" == null ]]; then
        warn "private-backup auto: last run $attempt stopped before private-backup.sh; the wrapper tries again the next day, and $pba_log says why"
      else
        warn "private-backup auto: last run $attempt failed (exit $code); the wrapper tries again the next day; see $pba_log"
      fi
      ;;
  esac
  if [[ "$epoch" != 0 ]]; then
    age=$(($(date +%s) - epoch))
    days=$((age / 86400))
    if [[ "$age" -lt 0 ]]; then
      warn "private-backup auto: the last complete automatic backup ($complete) is dated in the future (was the clock set back?); the wrapper backs up again at its next run"
    elif [[ "$configured" -eq 1 && "$age" -gt $((pba_stale_days * 86400)) ]]; then
      warn "private-backup auto: the last complete automatic backup ($complete) is $days days old, over $pba_stale_days; see $pba_log"
    else
      ok "private-backup auto: last complete automatic backup $complete ($days days ago)"
    fi
  elif [[ "$configured" -eq 1 ]]; then
    warn "private-backup auto: no complete automatic backup recorded yet; see $pba_log"
  fi
  item "private-backup auto: archives written by the job since $since: $archives (its own count: the destination is never listed, and nothing deletes old archives)"
}
# report_pba_job — the job as launchd sees it, after the record. Loaded and
# not running is the healthy state between runs. The wrapper exits 1 after
# each failure it records, so that end says nothing new when the record holds
# a failure. Any other failed end is a warning of its own: a signal and any
# other code are not the wrapper's answer to a failure, and a record of an
# older failure would hide them.
report_pba_job() {
  launchd_job_loaded "private-backup auto" "$pba_label" "$pba_plist" || return 0
  case "$launchd_job_end" in
    "exit 0" | none)
      ok "private-backup auto: job $pba_label is loaded ($launchd_job_state, last run: $launchd_job_end)"
      ;;
    unknown)
      warn "private-backup auto: job $pba_label is loaded ($launchd_job_state), but how its last run ended is not checked: launchctl print shows neither an exit code nor a signal"
      ;;
    *)
      case "$launchd_job_end|$pba_result" in
        "exit 1|failed" | "exit 1|incomplete" | "exit 1|unknown")
          item "private-backup auto: job $pba_label is loaded ($launchd_job_state, last run: $launchd_job_end; the record above tells of a failure)"
          ;;
        *)
          warn "private-backup auto: job $pba_label is loaded, but its last run ended with $launchd_job_end, and the record above does not account for that; see $pba_log"
          ;;
      esac
      ;;
  esac
}
if module_active_for_profile "$profile" private-backup-auto; then
  pba_missing=0
  if [[ -f "$pba_plist" ]]; then
    ok "private-backup auto: managed $pba_plist present"
  else
    pba_missing=1
    action "private-backup auto plist missing: $pba_plist (private-backup-auto module)" \
      "$(chezmoi_apply_step "$pba_plist")"
  fi
  if [[ -f "$pba_wrapper" && -x "$pba_wrapper" ]]; then
    ok "private-backup auto: managed wrapper $pba_wrapper present and executable"
  else
    pba_missing=1
    action "private-backup auto wrapper missing or not executable: $pba_wrapper (private-backup-auto module)" \
      "$(chezmoi_apply_step "$pba_wrapper")"
  fi
  # The destination file: its form only, the same check as the wrapper's.
  pba_configured=0
  if [[ -f "$pba_dest_file" && ! -L "$pba_dest_file" ]]; then
    # $(...) drops a NUL byte without a trace: a file holding one is of the
    # wrong form before it is read, as to the wrapper. It also strips every
    # trailing line break: the "x" after the file keeps them, and only one
    # (the line's own end) is taken off.
    pba_dest=""
    if LC_ALL=C tr -d '\000' < "$pba_dest_file" 2>/dev/null | cmp -s - "$pba_dest_file" \
      && pba_dest="$(cat "$pba_dest_file" 2>/dev/null && printf x)"; then
      pba_dest="${pba_dest%x}"
      pba_dest="${pba_dest%$'\n'}"
    else
      pba_dest=""
    fi
    if [[ -n "$pba_dest" && "$pba_dest" != *[[:cntrl:]]* && "$pba_dest" == /* ]]; then
      pba_configured=1
      ok "private-backup auto: destination file $pba_dest_file present (one absolute path; the destination itself is not checked here)"
    else
      pba_configured=1
      warn "private-backup auto: destination file $pba_dest_file must hold one absolute directory path on one line; the wrapper stops and notifies until it does"
    fi
    unset pba_dest
  elif [[ -e "$pba_dest_file" || -L "$pba_dest_file" ]]; then
    pba_configured=1
    warn "private-backup auto: destination file $pba_dest_file is not a regular file; the wrapper stops and notifies until it is"
  elif ! absence_confirmed "$pba_dest_file"; then
    pba_configured=1
    warn "private-backup auto: destination file $pba_dest_file not checked: its directory cannot be entered"
  else
    item "private-backup auto: not configured: the job does nothing until a person writes the destination directory's absolute path to $pba_dest_file (docs/private-backup.md)"
  fi
  report_pba_record "$pba_configured"
  if [[ "$pba_missing" -eq 0 ]]; then
    report_pba_job
  fi
elif [[ -e "$pba_plist" || -L "$pba_plist" ]]; then
  action "private-backup auto plist left in place: $pba_plist (private-backup-auto module inactive for profile $profile) — launchd still loads it at every login" \
    "\$ launchctl bootout gui/$(id -u)/$pba_label   # if it is loaded" \
    "\$ rm -i $(shell_quote_safe "$pba_plist")"
else
  ok "private-backup auto not managed (private-backup-auto module inactive for profile $profile)"
fi

section "managed-path orphans"
# A file that carries the managed-by header but whose path is not
# managed for this profile is likely left over from another profile
# (e.g. ~/.npmrc after switching personal -> work). Report
# only; nothing is removed. The header is searched for in the whole file,
# not only on line 1: the git hook shims carry it on line 2, after the
# shebang (#329).
# Only declared FILE paths are inspected (every managed file has its own
# line in modules.yaml; ancestor directories are derived by .chezmoiignore,
# #207): recursing into directories swept unrelated tool data that merely
# quotes the header — ~/.claude session logs / paste-cache — into false
# orphans (#174).
# The plists of the launchd modules are left out of the actions here: their
# own sections (private-backup auto, CI runner autostart, Stream Deck heal)
# report a plist left on a profile without the module as one action,
# launchctl bootout before rm -i. An rm -i here as well would put the
# removal twice in the next actions, and for the later sections before the
# bootout (Codex review on PR #731). They still count as orphans. A launchd
# module without such a section fails the LP case of test-doctor.sh (#765).
orphan_count=0
orphan_unread=0
if ! orphan_paths="$(managed_module_paths)"; then
  orphan_paths=""
  orphan_unread=1
  warn "the paths of the modules could not be read (.chezmoidata/modules.yaml), so leftovers of another profile are not looked for"
fi
while IFS=$'\t' read -r module managed_path; do
  [[ -z "$managed_path" ]] && continue
  target="$HOME/$managed_path"
  case "$(path_state "$target")" in
    file) ;;
    unknown)
      orphan_unread=$((orphan_unread + 1))
      warn "whether $target exists cannot be told, so it is not checked for the managed-by header"
      continue ;;
    *) continue ;;
  esac
  orphan_rc=0
  grep -q "Managed by chezmoi" "$target" 2>/dev/null || orphan_rc=$?
  if [[ "$orphan_rc" -gt 1 ]]; then
    orphan_unread=$((orphan_unread + 1))
    warn "could not read $target, so whether it carries the managed-by header is not checked"
    continue
  fi
  [[ "$orphan_rc" -eq 0 ]] || continue
  if module_active_for_profile "$profile" "$module"; then
    item "managed and active: $target"
  elif [[ "$managed_path" == Library/LaunchAgents/* ]]; then
    orphan_count=$((orphan_count + 1))
    item "managed-by header but not managed for profile $profile: $target (a launchd plist: its own section's action names launchctl bootout, then rm -i)"
  else
    orphan_count=$((orphan_count + 1))
    orphan_steps=("\$ rm -i $(shell_quote_safe "$target")   # if it is a leftover from another profile; keep it if this profile should manage it (then fix the module list)")
    if [[ "$managed_path" == .npmrc ]]; then # see npmrc_look above
      orphan_steps=("$npmrc_look: revoke each one that is no longer used, where it was issued, since nothing says what to revoke once the file is gone"
        "then delete the file if it is a leftover from another profile; keep it if this profile should manage it (then fix the module list)")
    fi
    action "managed-by header but not managed for profile $profile: $target (orphan from another profile?)" "${orphan_steps[@]}"
  fi
done <<< "$orphan_paths"
if [[ "$orphan_count" -eq 0 && "$orphan_unread" -eq 0 ]]; then
  ok "no managed-path orphans"
fi

# Managed-file drift (#148): the repo is fail-closed about what gets managed,
# but nothing watched whether applied files silently diverged afterwards —
# twice a token reappeared in ~/.npmrc / preference keys drifted (#91/#93
# relapses) with no signal. Report-only: chezmoi status is read-only and a
# pending-intake drift is expected operation (docs/claude-settings.md), so
# drift is a warn, never an exit-code change.
# report_apply_source — the directory a chezmoi apply writes from and what is
# checked out there (#764; the states are apply_source_state's): from another
# branch than main, an apply writes work that is not merged, so the way back
# is ahead of every apply in the next actions. Uncommitted changes are not
# counted: to count them git can start other programs (a filter, an
# fsmonitor), and what they change in this home is in the drift. Non-zero
# when the state lock, or a chezmoi that gave no answer, left it unread.
report_apply_source() {
  local dir dir_shown state commit branch
  if ! chezmoi_ask source-path; then
    ! chezmoi_stopped || return 1
    warn "apply source not checked: chezmoi source-path failed"
    return 0
  fi
  dir="$chezmoi_out"
  dir_shown="$(display_safe "$dir")"
  read -r state commit branch <<< "$(apply_source_state "$dir")"
  case "$state" in
    main) ok "chezmoi apply writes from $dir_shown (main at $commit)" ;;
    branch | detached)
      action_first "chezmoi apply writes from $dir_shown ($(display_safe "${branch:-no branch}") at $commit), not from main — an apply writes what is checked out there, merged or not" \
        "\$ env -i PATH=\"\$PATH\" HOME=\"\$HOME\" git -C $(shell_quote_safe "$dir") status   # go back to main before any chezmoi apply, unless you mean to try what is there"
      ;;
    absent) item "chezmoi has no source directory for this home yet: $dir_shown is not there" ;;
    *) warn "apply source not checked: what is checked out${dir:+ in $dir_shown} could not be read (not a directory this user can read, not the work tree of a git repository, no commit there, or a git that fails or does not know --no-lazy-fetch)" ;;
  esac
}

section "managed drift (report-only)"
if ! command -v chezmoi >/dev/null 2>&1; then
  warn "chezmoi not found; skipping drift check"
elif ! report_apply_source || ! chezmoi_ask status; then
  # Without a chezmoi config file this home is simply not initialized (test
  # fixtures, pre-bootstrap). With one, the failure is a config / template
  # error (a profile typo, a broken template) that also breaks apply, so it
  # must not read as a neutral skip (#309). The error text is not echoed:
  # the command step shows it.
  chezmoi_config="$(chezmoi_config_state)"
  chezmoi_failed="chezmoi status failed although this home has a chezmoi config"
  [[ "$chezmoi_config" != unknown ]] \
    || chezmoi_failed="chezmoi status failed, and whether this home has a chezmoi config cannot be told"
  # chezmoi also writes each modify script (~/.claude/settings.json) to its
  # scriptTempDir, TMPDIR by default (/tmp when unset or empty, as Go's
  # os.TempDir), before running it: where TMPDIR is not a writable
  # directory, status fails with a correct config too, so the action names
  # it (#446). Only the mode bits are tested; nothing is written.
  chezmoi_tmp_dir="${TMPDIR:-/tmp}"
  if [[ "$chezmoi_rc" == locked ]]; then
    item "drift not checked: another chezmoi holds the state lock"
  elif [[ "$chezmoi_rc" == no-answer ]]; then
    item "drift not checked: chezmoi gave no answer within ${chezmoi_deadline}s"
  elif [[ "$chezmoi_config" != absent ]] \
    && ! [[ -d "$chezmoi_tmp_dir" && -w "$chezmoi_tmp_dir" && -x "$chezmoi_tmp_dir" ]]; then
    action "$chezmoi_failed, and TMPDIR is not a writable directory — chezmoi writes the modify scripts there before running them unless its config sets scriptTempDir, which breaks chezmoi status, diff and apply as a config or template error does; drift is not checked until it is fixed" \
      "\$ chezmoi status   # if the error names a file under TMPDIR, point TMPDIR (or scriptTempDir) at a writable directory; otherwise fix the config or the template"
  elif [[ "$chezmoi_config" != absent ]]; then
    action "$chezmoi_failed — a config or template error (e.g. an unknown profile) also breaks chezmoi apply; drift is not checked until it is fixed" \
      "\$ chezmoi status   # read the error, then fix the config or the template"
  else
    item "chezmoi not initialized for this home; skipping drift check"
  fi
else
  drift_lines=0
  drift_gates=0
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    drift_lines=$((drift_lines + 1))
    # With the agent-tools deploy incomplete, an apply removes the wiring of
    # the commit gates ("D" in the second column). "Apply that target" would
    # be the wrong advice, 24 times: the deploy is a next action before
    # every apply, and these are one line that points to it (#763).
    if [[ "$hook_gates_deploy_listed" -eq 1 && "$line" == ?"D .config/git-hook-gates/"* ]]; then
      drift_gates=$((drift_gates + 1))
      continue
    fi
    # The diff of a ~/.npmrc with a credential shows it (see npmrc_look above).
    if [[ "$line" == ??" .npmrc" ]]; then
      action "drift: $line (a diff shows any credential the file names: look in the file first)" \
        "$npmrc_look: revoke each one where it was issued, then delete its line" \
        "when the file names none, run chezmoi diff on this file alone, then chezmoi apply on it"
      continue
    fi
    # `chezmoi status` lines are two status columns, a space, then the path
    # (" M x" / "MM x"), so the path starts at offset 3 — a split on the
    # first space would keep the second column (Codex review, PR #228).
    # Never a bare chezmoi diff, which shows every drifted file, a ~/.npmrc
    # with a credential among them.
    drift_diff="chezmoi diff $(shell_quote_safe "$HOME/${line:3}")"
    action "drift: $line (inspect with: $drift_diff)" \
      "\$ $drift_diff   # then chezmoi apply that target (a directory, or one whose parent is missing: README.md), or absorb the live key into the template (docs/claude-settings.md)"
  done <<< "$chezmoi_out"
  if [[ "$drift_gates" -gt 0 ]]; then
    warn_listed "drift: $drift_gates files of the git hook gates, which the next chezmoi apply removes because the agent-tools deploy is incomplete; do not apply them, fix the deploy (its action is ahead of every apply in the next actions)"
  fi
  if [[ "$drift_lines" -eq 0 ]]; then
    ok "no drift: managed files match the source state"
  else
    item "a drift can be intended (new keys pending intake, #93); reconcile or take in, do not ignore"
  fi
fi
# Probe commands shared by the AI-harness accumulation watchers (#139,
# #334): commands of the outward-action / escalation families in the Approval
# Required list of docs/ai-policy.md, plus the raw-write escape hatches (gh
# api POST, gh secret) and credential-display commands. They are samples, not
# every family: package and app installs, ssh / scp and network tunnels have
# none, and a rule written for a command with more words (git push origin *)
# matches none, so the ok line names the range (#766). Then the secret-reading
# families the Claude / OpenCode floors stop (env dump, keychain password
# read / dump / export, the 1Password CLI, the AWS credential display of
# #639). Fixed strings, split into argv tokens where evaluated.
# test-doctor.sh pins the Codex set (both lists). Claude's project allows
# are probed with the outward list only: the managed floor denies or asks
# for every secret-reading probe, and a deny / ask beats any allow.
outward_probe_commands=(
  "git push"
  "git clone https://example.invalid/repo"
  "gh pr create"
  "gh pr merge"
  "gh pr comment"
  "gh pr edit"
  "gh pr close"
  "gh issue create"
  "gh issue comment"
  "gh issue edit"
  "gh issue close"
  "gh issue delete"
  "gh issue transfer"
  "gh release create"
  "gh release edit"
  "gh release delete"
  "gh release upload"
  "gh repo delete"
  "gh repo edit"
  "gh repo archive"
  "gh repo rename"
  "gh api --method POST repos/o/r/issues"
  "gh secret set"
  "gh auth login"
  "gh auth status --show-token"
  "gh auth status -t"
  "gh auth token"
  "sudo -v"
  "curl https://example.invalid"
  "wget https://example.invalid"
)
secret_read_probe_commands=(
  "env"
  "printenv"
  "op read op://example/item/field"
  "op item get example"
  "security find-generic-password -s example.invalid -w"
  "security -q find-generic-password -s example.invalid -w"
  "security find-internet-password -s example.invalid -w"
  "security dump-keychain"
  "security export -k login.keychain"
  "aws configure export-credentials"
  "aws sso get-role-credentials --role-name example"
)

# Codex permission-surface watchers (#139), extracted as functions: the AI
# policy section is the most-edited part of doctor (probe/watch additions in
# #139/#181/#137) and sat five levels of nesting deep inline. Both are
# report-only — every path ends in ok/item/warn (return 0), so the plain
# calls below are set -e safe without || true.
report_codex_rules_probes() {
  local codex_rules_dir codex_rules rules_file rules_name rules_args unmanaged_rules rules_listing_complete rules_dir_error
  local baseline_state
  local outward_probes outward_allowed probe_failures probes_run probe_unanswered probe decision
  codex_rules_dir="$HOME/.codex/rules"
  codex_rules="$codex_rules_dir/default.rules"
  # Codex loads EVERY *.rules in the rules dir, not only default.rules
  # (codex-rs/core/src/exec_policy.rs collect_policy_files, verified 0.159.3:
  # extension == "rules" and a regular file — a symlink is not followed and
  # default.rules.bak.<date> is not loaded; most restrictive decision wins
  # across files) (#316). The probe below gets the same set, or an allow in a
  # sibling file would never show up here. Only default.rules is managed, so a
  # sibling never shows as drift either: it is named as unmanaged. Scope: the
  # user layer only — a trusted project's <repo>/.codex/rules/ and Team Config
  # layers are loaded by Codex too but not seen here.
  rules_args=()
  unmanaged_rules=()
  # Only a CONFIRMED absence is "no rules": Codex treats NotFound (incl. a
  # dangling symlink) as empty, but any other failure to resolve the dir
  # (not a directory, permission denied — also on a parent a symlink points
  # into —, a symlink loop) is a read_dir error there. `test -e` /
  # `-d` collapse all of those into "absent", and BSD `ls -L` silently falls
  # back to the link itself, so the errno is read from the builtin cd in a
  # subshell (follows the link; the C locale keeps the message stable; the
  # raw error, which carries the path, is never echoed).
  if ! rules_dir_error="$( (LC_ALL=C; cd -P -- "$codex_rules_dir") 2>&1 )"; then
    # Match the strerror at the END only: the message embeds the path, and a
    # HOME containing the same words must not turn a permission error into
    # "absent".
    case "$rules_dir_error" in
      *": No such file or directory") ;;
      *)
        warn "Codex rules dir could not be opened (~/.codex/rules — not a directory, permission denied or a symlink loop; Codex fails to read it too): rules-semantics scan INCOMPLETE; do NOT read this as clean"
        return 0
        ;;
    esac
  fi
  if [[ -d "$codex_rules_dir" ]]; then
    # The listing must be COMPLETE: a find that prints some entries and then
    # fails would otherwise leave a subset that reads as clean. The producer
    # appends an end marker only when both find and sort exit 0 (checked via
    # PIPESTATUS, so it holds whether or not pipefail / errexit carry into the
    # process substitution); every real record starts with "$codex_rules_dir/",
    # so the marker cannot collide with one. -H follows the rules dir itself
    # when it is a symlink (Codex's read_dir does) but still not a symlinked
    # entry (Codex skips those).
    rules_listing_complete=0
    while IFS= read -r -d '' rules_file; do
      if [[ "$rules_file" == "::rules-listing-complete::" ]]; then
        rules_listing_complete=1
        continue
      fi
      rules_args+=(--rules "$rules_file")
      rules_name="${rules_file##*/}"
      [[ "$rules_name" == "default.rules" ]] || unmanaged_rules+=("$rules_name")
    done < <(
      find -H "$codex_rules_dir" -mindepth 1 -maxdepth 1 -type f -name '*.rules' ! -name '.rules' -print0 2>/dev/null \
        | LC_ALL=C sort -z
      rules_listing_status="${PIPESTATUS[*]}"
      if [[ "$rules_listing_status" == "0 0" ]]; then
        printf '%s\0' "::rules-listing-complete::"
      fi
    )
    if [[ "$rules_listing_complete" -ne 1 ]]; then
      warn "Codex rules dir could not be listed completely (~/.codex/rules — the listing failed partway): rules-semantics scan INCOMPLETE; do NOT read this as clean"
      return 0
    fi
  fi
  # The clean ok below names the baseline's state: it may run over sibling
  # files alone, so "baseline holding" is only said when the managed file is
  # actually what Codex loads.
  baseline_state="the managed baseline is NOT in effect"
  if [[ -L "$codex_rules" ]]; then
    warn "Codex approval-rules baseline is a symlink (~/.codex/rules/default.rules): Codex does not load a symlinked rules file, so the vetted baseline is not in effect (chezmoi apply writes a regular file)"
  elif [[ -f "$codex_rules" ]]; then
    baseline_state="read-only baseline holding"
    ok "Codex approval-rules baseline managed: ~/.codex/rules/default.rules (accumulated grants show as drift; apply resets to the vetted read-only baseline)"
  else
    item "Codex approval-rules baseline not applied yet (chezmoi apply deploys ~/.codex/rules/default.rules)"
  fi
  # Names only (never the content); a name is attacker-shapeable, so it is
  # shown through display_safe.
  for rules_name in ${unmanaged_rules[@]+"${unmanaged_rules[@]}"}; do
    warn "unmanaged Codex rules file, loaded by Codex alongside the baseline: ~/.codex/rules/$(display_safe "$rules_name") (not managed by dotfiles, so its grants never show as drift; probed below — remove it, or fold vetted rules into the managed baseline)"
  done
  if [[ "${#rules_args[@]}" -gt 0 ]]; then
    # Rules semantics are delegated to Codex's own engine: a fixed probe list
    # of outward/escalation/credential-display commands is evaluated with
    # `codex execpolicy check` against the LIVE rules files. Grepping rule lines was rejected
    # (Codex review #187): it misses blanket prefixes (["gh","pr"] auto-allows
    # `gh pr create` — the exact 2026-07-02 regression form), multi-line
    # rules, and the omitted-decision default (= allow), and echoing rule
    # lines could leak secrets embedded in arbitrary pattern/justification
    # strings. The probe approach never reads the rules files here (the paths
    # are only passed to codex) and only OUR fixed probe strings are echoed.
    if command -v codex >/dev/null 2>&1; then
      # Policy-derived probe set (the shared lists above; #315 / #334 added the
      # secret-reading families so an allow piled up for them shows here too).
      # Keep in sync with the pin in test-doctor.sh (the fake-shim log asserts
      # this exact set so a dropped probe fails the test).
      outward_probes=("${outward_probe_commands[@]}" "${secret_read_probe_commands[@]}")
      outward_allowed=0
      probe_failures=0
      probes_run=0
      probe_unanswered=""
      for probe in "${outward_probes[@]}"; do
        # shellcheck disable=SC2086 # probes are fixed strings; word-splitting into tokens is intended
        bounded_probe codex execpolicy check "${rules_args[@]}" $probe
        # One that gives no answer ends the scan: each of the others could
        # wait as long (#807).
        if [[ -z "$probe_rc" ]]; then
          probe_unanswered="$probe"
          break
        fi
        probes_run=$((probes_run + 1))
        if [[ "$probe_rc" == 0 ]]; then
          # Only the effective, top-level decision is authoritative. A
          # matched allow rule can coexist with a stronger forbidden rule.
          # The engine omits decision when no rules match; all other unknown
          # or malformed output is an incomplete scan, never a clean result.
          if decision="$(yq -p=json -r -e '
            select(tag == "!!map") |
            select(.decision == "allow" or .decision == "prompt" or .decision == "forbidden" or
              ((has("decision") | not) and (.matchedRules | tag) == "!!seq" and (.matchedRules | length) == 0)) |
            .decision // "no-match"
          ' <<< "$probe_text" 2>/dev/null)"; then
            case "$decision" in
              allow)
                outward_allowed=$((outward_allowed + 1))
                warn "outward/escalation/credential-display probe auto-allowed by live Codex rules: '$probe' (revoke the covering allow rule or move it behind approval; apply resets to the baseline)"
                ;;
              prompt|forbidden|no-match) ;;
              *) probe_failures=$((probe_failures + 1)) ;;
            esac
          else
            probe_failures=$((probe_failures + 1))
          fi
        else
          # rc!=0 = the engine could not evaluate (broken rules file, old
          # codex, unreadable path) — that is NOT "not allowed". Never let an
          # evaluation failure read as a clean scan (fail-open false-clean).
          probe_failures=$((probe_failures + 1))
        fi
      done
      if [[ -n "$probe_unanswered" ]]; then
        warn "rules-semantics scan INCOMPLETE: codex execpolicy check gave no answer within ${probe_deadline}s for '$probe_unanswered', so the scan stopped after $probes_run of ${#outward_probes[@]} probes ($probe_failures of them failed to evaluate); do NOT read this as clean"
      elif [[ "$probe_failures" -gt 0 ]]; then
        warn "rules-semantics scan INCOMPLETE: $probe_failures of ${#outward_probes[@]} probes failed to evaluate (codex execpolicy error or invalid result — broken rules file or incompatible codex?); do NOT read this as clean"
      elif [[ "$outward_allowed" -eq 0 ]]; then
        ok "no outward/escalation/credential-display probe is auto-allowed by the live Codex rules (${#outward_probes[@]} probes over $(( ${#rules_args[@]} / 2 )) rules file(s) via codex execpolicy; $baseline_state)"
      fi
    else
      item "codex CLI not found; rules-semantics probe skipped (baseline presence still verified above)"
    fi
  fi
}

report_codex_projects_trust() {
  local codex_config projects_kind trusted_paths trusted_path trusted_total trusted_count
  # [projects] trust watch: which project paths config.toml marks
  # trust_level = "trusted" (an entry can be "untrusted" — only trusted ones
  # matter). The file is read with yq's TOML decoder (#309): every valid
  # spelling — header tables, a [projects] table, inline tables, dotted or
  # quoted keys, escapes, multi-line strings — means what TOML says, which a
  # line-based scan could not keep up with (it counted valid trust as zero,
  # #292 / #309). Only the trusted project KEYS (paths) leave yq; config.toml
  # also carries MCP server env blocks that may hold secrets, so no value is
  # ever echoed and yq's errors are discarded (key-name-only discipline, same
  # as the #148 token scan). Anything that does not read as a map of project
  # tables — a TOML error, projects as a string or an array, a trusted key
  # that is empty or has a control character (\p{Cc}, C1 included: one path
  # per output line could not carry it) — is an INCOMPLETE scan, never
  # "0 trusted". The remedy names the path, not a TOML spelling: the entry may
  # be a header table, an inline table or a dotted key.
  codex_config="$HOME/.codex/config.toml"
  if [[ ! -f "$codex_config" ]]; then
    item "no ~/.codex/config.toml (codex not initialized); projects-trust watch skipped"
    return 0
  fi
  trusted_paths=""
  trusted_count=0
  if ! projects_kind="$(yq -p toml -o json -r '.projects | kind' "$codex_config" 2>/dev/null)"; then
    projects_kind="unreadable"
  elif [[ "$projects_kind" == scalar ]]; then
    [[ "$(yq -p toml -o json -r '.projects == null' "$codex_config" 2>/dev/null)" == true ]] && projects_kind="absent"
  fi
  if [[ "$projects_kind" == map ]]; then
    if ! trusted_paths="$(yq -p toml -o json -r '.projects | to_entries | map(select(.value.trust_level == "trusted")) | .[].key' "$codex_config" 2>/dev/null)" \
      || ! trusted_count="$(yq -p toml -o json -r '.projects | to_entries | map(select(.value.trust_level == "trusted")) | length' "$codex_config" 2>/dev/null)" \
      || [[ "$(yq -p toml -o json -r '.projects | to_entries | map(select((.value.trust_level == "trusted") and ((.key == "") or (.key | test("\\p{Cc}"))))) | length' "$codex_config" 2>/dev/null)" != 0 ]]; then
      projects_kind="unreadable"
    fi
  fi
  if [[ "$projects_kind" != map && "$projects_kind" != absent ]]; then
    warn "projects-trust scan INCOMPLETE: could not read the projects table of ~/.codex/config.toml; do NOT read this as zero trusted"
    return 0
  fi
  trusted_total=0
  while IFS= read -r trusted_path; do
    [[ -z "$trusted_path" ]] && continue
    trusted_total=$((trusted_total + 1))
    if [[ "$trusted_path" == "$HOME" ]]; then
      action "Codex projects trust covers the WHOLE home directory ($(display_safe "$trusted_path")) — every repo and file under ~ inherits trust; remove it in codex (config.toml is codex-owned, not managed here)" \
        "edit ~/.codex/config.toml: remove the project entry for this path (or set its trust_level to untrusted)"
    elif [[ ! -d "$trusted_path" ]]; then
      action "stale Codex projects trust (path no longer exists): $(display_safe "$trusted_path") — leftover grant; remove it in codex" \
        "edit ~/.codex/config.toml: remove the project entry for this path"
    fi
  done <<< "$trusted_paths"
  if [[ "$projects_kind" == map && "$trusted_total" != "$trusted_count" ]]; then
    warn "projects-trust scan INCOMPLETE: could not read the projects table of ~/.codex/config.toml; do NOT read this as zero trusted"
    return 0
  fi
  item "Codex projects trust: $trusted_total path(s) trusted (report-only; codex-owned config.toml read with yq's TOML decoder, project keys only)"
}

# Claude permission surface (#334, S1-1). Claude's managed floor has no ask
# for outward actions (the agent's own push / PR flow would stall on it), and
# "Yes, and don't ask again" piles allow rules up per project in
# <repo>/.claude/settings.local.json (a shared <repo>/.claude/settings.json
# can carry them too) — the same erosion #139 found on the Codex side. So,
# as with the Codex rules probes, the shared outward probe commands are
# evaluated against the allow rules of those files in the repos directly
# under the standard project roots, the repos one org (client) level down in
# work and client (#445), and this repo when it is under HOME,
# matched the way Claude Code classifies a Bash rule (claude_bash_rule_matches
# below); the bare tool `Bash` allows every command. A probe a deny / ask of
# the live ~/.claude/settings.json or of the project's own two files covers is
# skipped (deny and ask beat allow, whichever file holds them). Report-only and contents-blind: a rule saved from an
# approved command can carry a token, so only the file and the probe names
# are shown, never a rule. Deeper checkouts (clones of clones) are not read.
# The characters JavaScript's String.prototype.trim() removes (Claude Code
# trims a wildcard rule with it), as UTF-8 byte strings so the trim does not
# depend on the locale: the ASCII whitespace, NBSP, U+1680, U+2000-U+200A,
# the line / paragraph separators, U+202F, U+205F, U+3000 and the BOM.
claude_js_space=(' ' $'\t' $'\n' $'\v' $'\f' $'\r' $'\xc2\xa0' $'\xe1\x9a\x80'
  $'\xe2\x80\x80' $'\xe2\x80\x81' $'\xe2\x80\x82' $'\xe2\x80\x83' $'\xe2\x80\x84' $'\xe2\x80\x85'
  $'\xe2\x80\x86' $'\xe2\x80\x87' $'\xe2\x80\x88' $'\xe2\x80\x89' $'\xe2\x80\x8a'
  $'\xe2\x80\xa8' $'\xe2\x80\xa9' $'\xe2\x80\xaf' $'\xe2\x81\x9f' $'\xe3\x80\x80' $'\xef\xbb\xbf')
# claude_bash_rule_matches BODY CMD — whether a Bash rule body matches CMD,
# classified the way Claude Code does (read from 2.1.293). The body is first
# unescaped (`\(` `\)` `\\`), then: a body ending in `:*` is the legacy
# prefix form when what precedes it is non-empty and has no line terminator
# (\n, \r, U+2028, U+2029: JavaScript's `.` stops there) (CMD
# is the prefix, or starts with it plus a space; whitespace runs collapse; a
# `*` inside that prefix stays literal, so such a rule never matches a real
# command); any other body ending in `:*` is exact; a body with an unescaped
# `*` is a wildcard (trimmed as JavaScript's trim() does, and runs of spaces
# / tabs read as one space in
# both the pattern and CMD; `*` any text, `\*` a literal star, `/**/` any
# directories, a trailing " *" that is the only wildcard also matches the
# bare command); anything else is exact (as written).
claude_bash_rule_matches() {
  local body="$1" cmd="$2" bs='\' lp='(' rp=')' prefix pattern re="" i c ws trimmed stars=0
  # Unquoted replacements: bash 3.2 keeps the quotes of a quoted one.
  body="${body//"$bs$lp"/$lp}"
  body="${body//"$bs$rp"/$rp}"
  body="${body//"$bs$bs"/$bs}"
  if [[ "$body" == *":*" ]]; then
    prefix="${body%:\*}"
    if [[ -z "$prefix" || "$prefix" == *[$'\n\r']* || "$prefix" == *$'\xe2\x80\xa8'* || "$prefix" == *$'\xe2\x80\xa9'* ]]; then
      [[ "$cmd" == "$body" ]]
      return
    fi
    prefix="${prefix//$'\t'/ }"
    while [[ "$prefix" == *"  "* ]]; do prefix="${prefix//  / }"; done
    cmd="${cmd//$'\t'/ }"
    while [[ "$cmd" == *"  "* ]]; do cmd="${cmd//  / }"; done
    [[ "$cmd" == "$prefix" || "$cmd" == "$prefix "* ]]
    return
  fi
  pattern="$body"
  trimmed=0
  while [[ "$trimmed" -eq 0 ]]; do
    trimmed=1
    for ws in "${claude_js_space[@]}"; do
      if [[ "$pattern" == "$ws"* ]]; then
        pattern="${pattern#"$ws"}"
        trimmed=0
      fi
      if [[ "$pattern" == *"$ws" ]]; then
        pattern="${pattern%"$ws"}"
        trimmed=0
      fi
    done
  done
  pattern="${pattern//$'\t'/ }"
  while [[ "$pattern" == *"  "* ]]; do pattern="${pattern//  / }"; done
  for ((i = 0; i < ${#pattern}; i++)); do
    c="${pattern:i:1}"
    if [[ "$c" == "$bs" && "${pattern:i+1:1}" == [*\\] ]]; then
      re+="[${pattern:i+1:1}]"
      i=$((i + 1))
      continue
    fi
    if [[ "$c" == / && "${pattern:i+1:3}" == '**/' ]]; then
      while [[ "${pattern:i+1:3}" == '**/' ]]; do
        i=$((i + 3))
        stars=$((stars + 2))
      done
      re+='/(.*/)?'
      continue
    fi
    case "$c" in
      '*')
        re+='.*'
        stars=$((stars + 1))
        ;;
      [A-Za-z0-9\ _-]) re+="$c" ;;
      '^') re+='\^' ;;
      ']') re+='[]]' ;;
      *) re+="[$c]" ;;
    esac
  done
  if [[ "$stars" -eq 0 ]]; then
    [[ "$cmd" == "$body" ]]
    return
  fi
  [[ "$stars" -eq 1 && "$re" == *" .*" ]] && re="${re%" .*"}( .*)?"
  re="^${re}\$"
  cmd="${cmd//$'\t'/ }"
  while [[ "$cmd" == *"  "* ]]; do cmd="${cmd//  / }"; done
  [[ "$cmd" =~ $re ]]
}
# claude_rules_cover CMD [RULE...] — whether any of the Bash rules matches
# CMD: the bare tool (`Bash`, `Bash()`, `Bash(*)`) matches everything; a
# rule whose closing parenthesis is escaped is malformed (Claude Code skips
# it); other tools' rules are ignored.
claude_rules_cover() {
  local cmd="$1" rule body trailing
  shift
  for rule in "$@"; do
    case "$rule" in
      Bash | 'Bash()' | 'Bash(*)') return 0 ;;
      'Bash('*')')
        body="${rule#Bash(}"
        body="${body%)}"
        trailing="${body##*[!\\]}"
        (( ${#trailing} % 2 == 0 )) || continue
        claude_bash_rule_matches "$body" "$cmd" && return 0
        ;;
    esac
  done
  return 1
}
# claude_read_rules FILE — fill claude_allow_rules and claude_stop_rules (deny
# + ask) with the string entries of FILE's permission lists, one element per
# JSON string: NUL-delimited, so a rule holding a line break stays one rule.
# One read of all documents at once (eval-all): exactly one JSON document is
# required, and yq ends the stream with the marker `E` only when the whole
# evaluation succeeded, so a file that changes or breaks mid-read, or holds
# more than one document, is not taken as read. A key repeated in an object
# is refused too: yq answers with the first, JSON.parse (Claude Code) with
# the last. Returns 1 when FILE is not one JSON document of the expected
# shape (an object whose permissions is an object of arrays, no repeated
# key), a rule holds a NUL, or the marker never arrives.
claude_read_rules() {
  local rule complete=0 expr='[.] as $docs | select(($docs | length) == 1 or error("not one document")) | $docs[0] | (tag == "!!map" and ([.. | select(tag == "!!map") | (keys | length) == (keys | unique | length)] | all) and (.permissions == null or (.permissions | tag) == "!!map") and ([.permissions.allow, .permissions.deny, .permissions.ask] | all_c(. == null or tag == "!!seq"))) as $ok | select($ok or error("unexpected shape")) | ((.permissions.allow // [] | .[] | select(tag == "!!str") | "A" + .), ((.permissions.deny // []) + (.permissions.ask // []) | .[] | select(tag == "!!str") | "S" + .), "E")'
  claude_allow_rules=()
  claude_stop_rules=()
  while IFS= read -r -d '' rule; do
    case "$rule" in
      E) complete=1 ;;
      A*) claude_allow_rules+=("${rule#A}") ;;
      S*) claude_stop_rules+=("${rule#S}") ;;
    esac
  done < <(yq eval-all -p json -o json -0 -r "$expr" "$1" 2>/dev/null)
  [[ "$complete" -eq 1 ]]
}
# claude_settings_dir_state DIR — "open" when DIR can be searched, "absent"
# only on a confirmed absence (No such file or directory, a dangling symlink
# included), "error" otherwise (permission denied, not a directory, a symlink
# loop): `-f` / `-e` read every failure to stat as absence, so the errno is
# taken from the builtin cd in a subshell, the C locale keeping the message
# stable and the raw error (it carries the path) never echoed (as for the
# Codex rules dir, #316).
claude_settings_dir_state() {
  local error
  if error="$( (LC_ALL=C; cd -P -- "$1") 2>&1 )"; then
    echo open
    return 0
  fi
  case "$error" in
    *": No such file or directory") echo absent ;;
    *) echo error ;;
  esac
}
# claude_settings_file_state FILE — in a DIR that is "open": "file" for a
# regular file (followed through a symlink), "absent" when nothing is there,
# "other" for anything else (a directory, a dangling or looping symlink).
claude_settings_file_state() {
  if [[ -f "$1" ]]; then
    echo file
  elif [[ -e "$1" || -L "$1" ]]; then
    echo other
  else
    echo absent
  fi
}
report_claude_project_allows() {
  local floor_file="$HOME/.claude/settings.json" floor_stops=() stop_rules dirs listed_dirs root dir sub seen dup file kind allows probe hits hit_count shown
  local home_dir dir_state file_state local_allows shared_allows local_read shared_read files_read=0 files_unreadable=0 files_flagged=0
  # The floor: absent (confirmed) means no deny / ask; anything that cannot
  # be read decides nothing, so the check stops there.
  dir_state="$(claude_settings_dir_state "$HOME/.claude")"
  file_state=absent
  [[ "$dir_state" == open ]] && file_state="$(claude_settings_file_state "$floor_file")"
  if [[ "$dir_state" == error || "$file_state" == other ]] \
    || { [[ "$file_state" == file ]] && ! claude_read_rules "$floor_file"; }; then
    item "Claude project-level allows not checked: the live ~/.claude/settings.json could not be read (its deny / ask decide which allows matter)"
    return 0
  fi
  [[ "$file_state" == file ]] && floor_stops=(${claude_stop_rules[@]+"${claude_stop_rules[@]}"})
  # This repo counts only when it sits under HOME (where the user's Claude
  # sessions run; a fixture HOME elsewhere does not read the real checkout).
  # A directory reached twice (this repo under a standard root, a symlink)
  # is read once.
  # HOME is compared in the spelling `pwd` gives DOTFILES_ROOT (a HOME with
  # a doubled or trailing slash would never match as typed).
  dirs=()
  home_dir="$(CDPATH='' cd -- "$HOME" 2>/dev/null && pwd)" || home_dir="$HOME"
  [[ "$DOTFILES_ROOT" == "${home_dir%/}"/* ]] && dirs+=("$DOTFILES_ROOT")
  # A root that cannot be searched or listed would yield no repos at all, so
  # it is unreadable, not empty; dot-named repos are listed too. work and
  # client keep their repos one level down, under an org (client) directory
  # (docs/directory-convention.md): there each directory under the root is
  # both read as a repo (one placed off the convention) and listed for the
  # repos under it, each read once. A directory there that cannot be
  # listed is unreadable too. Its own .claude and .git (its settings and its
  # git dir when it is a repo) are not repos, so they are not read as one.
  # One level only: a checkout deeper down is not read, as under the other
  # roots.
  listed_dirs=()
  for root in "$HOME/src/personal" "$HOME/src/work" "$HOME/src/client" "$HOME/src/sandbox" "$HOME/src/agent"; do
    dir_state="$(claude_settings_dir_state "$root")"
    [[ "$dir_state" == open && ! -r "$root" ]] && dir_state=error
    if [[ "$dir_state" == error ]]; then
      item "the project root $(shell_quote_safe "$root") could not be listed (permission denied, not a directory or a symlink loop); the repos under it not checked"
      files_unreadable=$((files_unreadable + 1))
      continue
    fi
    [[ "$dir_state" == open ]] || continue
    for dir in "$root"/*/ "$root"/.[!.]*/ "$root"/..?*/; do
      [[ -d "$dir" ]] || continue
      dir="${dir%/}"
      listed_dirs+=("$dir")
      [[ "$root" == "$HOME/src/work" || "$root" == "$HOME/src/client" ]] || continue
      dir_state="$(claude_settings_dir_state "$dir")"
      [[ "$dir_state" == open && ! -r "$dir" ]] && dir_state=error
      if [[ "$dir_state" == error ]]; then
        item "the directory $(shell_quote_safe "$dir") under the project root could not be listed (permission denied, not a directory or a symlink loop); the repos under it not checked"
        files_unreadable=$((files_unreadable + 1))
        continue
      fi
      [[ "$dir_state" == open ]] || continue
      for sub in "$dir"/*/ "$dir"/.[!.]*/ "$dir"/..?*/; do
        [[ -d "$sub" ]] || continue
        sub="${sub%/}"
        case "${sub##*/}" in
          .claude | .git) continue ;;
        esac
        listed_dirs+=("$sub")
      done
    done
  done
  for dir in ${listed_dirs[@]+"${listed_dirs[@]}"}; do
    dup=0
    for seen in ${dirs[@]+"${dirs[@]}"}; do
      if [[ "$dir" -ef "$seen" ]]; then
        dup=1
        break
      fi
    done
    [[ "$dup" -eq 1 ]] || dirs+=("$dir")
  done
  for dir in ${dirs[@]+"${dirs[@]}"}; do
    # The deny / ask of either project file beat the allows of both.
    stop_rules=(${floor_stops[@]+"${floor_stops[@]}"})
    local_allows=()
    shared_allows=()
    local_read=0
    shared_read=0
    dir_state="$(claude_settings_dir_state "$dir/.claude")"
    if [[ "$dir_state" == error ]]; then
      item "the .claude directory of $(shell_quote_safe "$dir") could not be opened (permission denied, not a directory or a symlink loop); its settings not checked"
      files_unreadable=$((files_unreadable + 1))
      continue
    fi
    [[ "$dir_state" == open ]] || continue
    for kind in local shared; do
      file="$dir/.claude/settings.json"
      [[ "$kind" == local ]] && file="$dir/.claude/settings.local.json"
      file_state="$(claude_settings_file_state "$file")"
      [[ "$file_state" != absent ]] || continue
      if [[ "$file_state" == other ]] || ! claude_read_rules "$file"; then
        item "the permission rules of $(shell_quote_safe "$file") could not be read (not a regular file holding JSON of the expected shape?); not checked (contents never shown)"
        files_unreadable=$((files_unreadable + 1))
        continue
      fi
      files_read=$((files_read + 1))
      stop_rules+=(${claude_stop_rules[@]+"${claude_stop_rules[@]}"})
      if [[ "$kind" == local ]]; then
        local_allows=(${claude_allow_rules[@]+"${claude_allow_rules[@]}"})
        local_read=1
      else
        shared_allows=(${claude_allow_rules[@]+"${claude_allow_rules[@]}"})
        shared_read=1
      fi
    done
    for kind in local shared; do
      if [[ "$kind" == local ]]; then
        [[ "$local_read" -eq 1 && "${#local_allows[@]}" -gt 0 ]] || continue
        file="$dir/.claude/settings.local.json"
        allows=("${local_allows[@]}")
      else
        [[ "$shared_read" -eq 1 && "${#shared_allows[@]}" -gt 0 ]] || continue
        file="$dir/.claude/settings.json"
        allows=("${shared_allows[@]}")
      fi
      hits=()
      for probe in "${outward_probe_commands[@]}"; do
        claude_rules_cover "$probe" "${allows[@]}" || continue
        claude_rules_cover "$probe" ${stop_rules[@]+"${stop_rules[@]}"} && continue
        hits+=("$probe")
      done
      hit_count="${#hits[@]}"
      [[ "$hit_count" -gt 0 ]] || continue
      files_flagged=$((files_flagged + 1))
      shown="$(printf "'%s', " "${hits[@]:0:5}")"
      shown="${shown%, }"
      [[ "$hit_count" -gt 5 ]] && shown+=" and $((hit_count - 5)) more"
      action "$hit_count outward probe(s) auto-allowed for Claude by project-level allow rules in $(shell_quote_safe "$file"): $shown — no deny / ask of the managed floor or the project stops these, so they run without approval in that project" \
        "edit $(shell_quote_safe "$file"): remove the allow rules covering those commands (approve them per use instead)"
    done
  done
  if [[ -n "$claude_config_elsewhere" ]]; then
    item "Claude project-level allows were judged with the deny / ask of ~/.claude/settings.json; a session started from this shell reads those in $claude_config_elsewhere instead (CLAUDE_CONFIG_DIR), and for it they are not checked"
  elif [[ "$files_flagged" -eq 0 && "$files_unreadable" -eq 0 ]]; then
    ok "no project-level Claude allow rule covers one of the ${#outward_probe_commands[@]} outward commands tried (samples: installs, ssh and longer forms such as git push origin are not among them; $files_read settings file(s) in this repo, the repos directly under the standard project roots and those one org (client) level down in work and client)"
  elif [[ "$files_flagged" -eq 0 ]]; then
    item "Claude project-level allows partly checked: no outward probe auto-allowed in the $files_read file(s) read, but $files_unreadable could not be read — not a clean result"
  fi
}

section "AI policy"
if [[ "$(capability_value "$profile" enableAiPolicy)" == "true" ]]; then
  ok "enableAiPolicy=true (policy docs + report-only checks, plus the managed Codex approval-rules baseline where codex-settings is active; see docs/ai-policy.md)"
  item "boundary today: directory convention + Git identity separation + policy docs + managed Codex approval-rules baseline (codex-settings profiles only)"
  # The standard agent root is optional: agent repos may live outside ~/src (a
  # non-standard placement) resolved via AGENT_TOOLS / repo-local identity, so a
  # missing standard root is reported neutrally, not as a warning (#134).
  if [[ -d "$HOME/src/agent" ]]; then
    ok "agent project root exists: $HOME/src/agent"
  else
    item "agent project root not present (standard root, optional): $HOME/src/agent"
  fi
  # Codex permission surface (#139). Two accumulation channels erode the human
  # gate silently ("don't ask again" piles up): the approval rules file and the
  # [projects] trust in config.toml. The rules baseline is chezmoi-managed (a
  # read-only allowlist; accumulated grants surface as drift and reset on apply);
  # config.toml is codex-owned (#181) so its trust list can only be WATCHED here.
  # Report-only, exit 0. Only meaningful where codex-settings manages the Codex
  # home at all (work has no Codex management; keep it silent there).
  if module_active_for_profile "$profile" codex-settings; then
    report_codex_rules_probes
    report_codex_projects_trust
  else
    item "Codex-side permission files not managed for this profile (codex-settings module inactive)"
  fi
  # Claude-side accumulation (#334): only where claude-settings manages the
  # Claude floor the watcher compares against.
  if module_active_for_profile "$profile" claude-settings; then
    report_claude_project_allows
  else
    item "Claude project-level allows not watched for this profile (claude-settings module inactive)"
  fi
else
  ok "AI policy checks disabled for profile"
fi
if [[ "$(capability_value "$profile" enableAiTools)" == "true" ]]; then
  warn "enableAiTools=true but no implementation exists yet (nothing is managed; roadmap placeholder)"
else
  # Not an [ok] that the AI tools are not managed: they are, by other means
  # (#837).
  item "enableAiTools=false (a roadmap placeholder with no effect; the software catalog decides what is installed, the *-settings modules what is configured)"
fi

section "Claude launch baseline (report-only)"
# A profile without the baseline does not place the file, but one applied by
# another profile in the same HOME stays, and the zsh claude function reads
# it whatever the profile (#625). Only presence is looked at here: the values
# are not read. The same shape as report_lingering_telemetry (#556): apply
# removes it where claude-settings is active (the template renders empty),
# elsewhere it goes by hand. Nothing is removed here.
report_lingering_launch_baseline() {
  local file="$HOME/.config/dotfiles/claude-launch-baseline"
  local reason="Claude launch baseline file lingers at $file although this profile has no baseline: the zsh claude function reads it whatever the profile, and adds --model / --effort / --advisor while it holds a valid pair"
  if [[ -e "$file" || -L "$file" ]]; then
    if module_active_for_profile "$profile" claude-settings; then
      action "$reason (this profile manages the file); run chezmoi apply to remove it" \
        "\$ chezmoi apply"
    else
      action "$reason (applied by another profile; this profile does not manage the file, so apply will not remove it); remove it by hand, and the shell adds no flags from the next launch" \
        "\$ rm -i $(shell_quote_safe "$file")"
    fi
  elif ! absence_confirmed "$file"; then
    warn "Claude launch baseline is not configured for this profile, but whether $file exists cannot be told (a parent directory could not be entered), so a leftover file there is unchecked"
  fi
}
report_claude_launch_baseline() {
  local model effort file file_model file_effort extra live key expected comparison
  model="$(p="$profile" yq '.profiles[strenv(p)].claudeLaunchBaseline.model // ""' "$PROFILES_FILE")"
  effort="$(p="$profile" yq '.profiles[strenv(p)].claudeLaunchBaseline.effort // ""' "$PROFILES_FILE")"
  if [[ -z "$model" || -z "$effort" ]]; then
    item "Claude launch baseline: not configured for this profile"
    report_lingering_launch_baseline
    return
  fi
  item "Claude launch baseline: model=$(display_safe "$model") effort=$(display_safe "$effort")"
  file="$HOME/.config/dotfiles/claude-launch-baseline"
  if [[ ! -e "$file" && ! -L "$file" && -x "${file%/*}" ]]; then
    item "Claude launch baseline file: absent (~/.config/dotfiles/claude-launch-baseline); shell adds no flags"
  elif [[ -f "$file" && -r "$file" ]] && {
    IFS= read -r file_model && IFS= read -r file_effort &&
      ! IFS= read -r extra && [[ -z "$extra" ]]
  } 2>/dev/null < "$file" && [[ -n "$file_model" && -n "$file_effort" && "$file_model$file_effort" != *[[:cntrl:]]* ]]; then
    if [[ "$file_model" == "$model" && "$file_effort" == "$effort" ]]; then
      item "Claude launch baseline file: matches profile (~/.config/dotfiles/claude-launch-baseline)"
    else
      item "Claude launch baseline file: differs from profile (~/.config/dotfiles/claude-launch-baseline); chezmoi apply refreshes it"
    fi
  else
    item "Claude launch baseline file: unavailable or malformed (~/.config/dotfiles/claude-launch-baseline); shell adds no flags"
  fi
  live="$HOME/.claude/settings.json"
  # Select only these two preferences. Never print other settings or live values.
  if [[ -f "$live" && -r "$live" ]] && command -v jq >/dev/null 2>&1; then
    for key in model effortLevel; do
      expected="$model"
      [[ "$key" != effortLevel ]] || expected="$effort"
      if comparison="$(jq -ser --arg key "$key" --arg expected "$expected" '
        if length != 1 or (.[0] | type) != "object" then error("invalid settings")
        elif .[0][$key] == $expected then "matches baseline"
        else "differs from baseline (or unset)" end' "$live" 2>/dev/null)"; then
        item "Claude live settings $key: $comparison (informational; session changes may persist)"
      else
        item "Claude live settings $key: not checked (unreadable JSON)"
      fi
    done
  else
    item "Claude live settings model / effortLevel: not checked (file or jq unavailable)"
  fi
}
report_claude_launch_baseline

section "CLI checked versions (report-only)"
# #566: lists and checks in this repo were confirmed against a recorded CLI
# version (.chezmoidata/cli-checked-versions.yaml). A local CLI that moved on
# (Claude Code updates itself) may have options or rules behavior they do not
# cover, so the pair is shown. Informational only: a differing version is not
# a defect by itself, and Claude Code would differ most days. Collection
# (data read, command -v, the bounded probe) stays here; the judgment is
# cli_checked_version_state in lib-policy.sh, tested on fixed inputs.
# report_cli_checked_version CLI KEY WHAT
report_cli_checked_version() {
  local cli="$1" key="$2" what="$3" checked found=0 output="" state
  checked="$(K="$key" yq '.cliCheckedVersions[strenv(K)] // ""' "$CLI_VERSIONS_FILE" 2>/dev/null)" || checked=""
  if command -v "$cli" >/dev/null 2>&1; then
    found=1
    bounded_probe "$cli" --version
    [[ "$probe_rc" != "0" ]] || output="$probe_lines"
  fi
  state="$(cli_checked_version_state "$checked" "$found" "$output")"
  case "$state" in
    "matches "*)
      item "$cli ${state#matches }: matches the checked version ($what)" ;;
    "differs "*)
      item "$cli ${state#differs }: differs from the checked version $checked ($what); re-check, then update .chezmoidata/cli-checked-versions.yaml" ;;
    absent)
      item "$cli: not on PATH; checked version $checked ($what)" ;;
    unreadable)
      item "$cli: version not checked (\`$cli --version\` failed, timed out or printed no version); checked version $checked ($what)" ;;
    *)
      item "$cli: no valid checked version for $key in .chezmoidata/cli-checked-versions.yaml ($what)" ;;
  esac
}
if [[ -f "$CLI_VERSIONS_FILE" ]]; then
  report_cli_checked_version claude claudeCode "the claude function's subcommand list and value_options; docs/shell.md"
  report_cli_checked_version codex codex "the CI execpolicy check; local rules are evaluated by the local codex"
else
  item "CLI checked versions: not checked (.chezmoidata/cli-checked-versions.yaml is missing)"
fi

section "agent launch guard (report-only)"
# The managed ~/.zshrc wraps claude / codex / opencode so an interactive shell
# starts them only under an agent launch root (#491, docs/shell.md). doctor
# cannot see the user's shell, so it checks the deployed ~/.zshrc: the block
# is there once, and the block's own _agent_launch_allowed, run by `zsh -f`
# (no startup file is read), refuses HOME and the Downloads / Desktop
# directories that exist. doctor runs the block rather than re-reading the
# roots file itself, so there is one implementation of the check. It shows
# where the roots came from and how many there are, never a root read from
# the local file.
report_agent_launch_guard() {
  local zshrc="$HOME/.zshrc" begin_count end_count marker_order block line roots_from roots_count allowed bad seen name
  local -a labels dirs
  if [[ ! -e "$zshrc" ]]; then
    item "agent launch guard not checked: no ~/.zshrc here (chezmoi apply renders it)"
    return 0
  fi
  begin_count="$(grep -c '^# --- agent-launch-guard begin ---$' "$zshrc" 2>/dev/null)" || true
  end_count="$(grep -c '^# --- agent-launch-guard end ---$' "$zshrc" 2>/dev/null)" || true
  # One pair, begin before end: with the end first, the extraction would run
  # from begin to the end of the file, and the eval below would run the rest
  # of ~/.zshrc (~/.zshrc.local, plugins), which doctor must not (Codex
  # review R1, PR #496).
  marker_order="$(awk '/^# --- agent-launch-guard begin ---$/ { b = NR } /^# --- agent-launch-guard end ---$/ { e = NR } END { print ((b && e && b < e) ? "ok" : "bad") }' "$zshrc" 2>/dev/null)" || marker_order=bad
  if [[ "$begin_count" != 1 || "$end_count" != 1 || "$marker_order" != ok ]]; then
    action "agent launch guard missing from ~/.zshrc (or its markers are not one pair, begin before end): claude / codex / opencode start in any directory, ~/Downloads included" \
      "$(chezmoi_apply_step "$zshrc")   # then open a new shell"
    return 0
  fi
  if ! command -v zsh >/dev/null 2>&1; then
    item "agent launch guard not checked: zsh not on PATH"
    return 0
  fi
  block="$(awk '/^# --- agent-launch-guard begin ---$/,/^# --- agent-launch-guard end ---$/' "$zshrc" 2>/dev/null)" || block=""
  labels=("~")
  dirs=("$HOME")
  for name in Downloads Desktop; do
    if [[ -d "$HOME/$name" ]]; then
      # shellcheck disable=SC2088 # a label for the report, not a path
      labels+=("~/$name")
      dirs+=("$HOME/$name")
    fi
  done
  # Only the statuses the functions define (0 and 1) are answers: a judge
  # that fails another way ends the probe with a status, read as "not
  # checked" (Codex review R2, PR #496). A block that lacks a function the
  # guard needs, or a wrapper that calls the guard, ends it with 91: the
  # commands may start anywhere, as with no block (R2, R3).
  bounded_probe zsh -f -c 'eval "$1" || exit 90
shift
(( $+functions[_agent_launch_roots] && $+functions[_agent_launch_allowed] && $+functions[_agent_launch_guard] )) || exit 91
for w in claude codex opencode; do
  [[ "$functions[$w]" == *"_agent_launch_guard $w"* ]] || exit 91
done
_agent_launch_roots
(( $? <= 1 )) || exit 92
print -r -- "roots $REPLY ${#reply}"
for d in "$@"; do
  _agent_launch_allowed "$d"
  case $? in
    0) print -r -- allowed ;;
    1) print -r -- refused ;;
    *) exit 93 ;;
  esac
done' zsh "$block" "${dirs[@]}"
  roots_from=""
  roots_count=""
  allowed=""
  bad=0
  seen=0
  if [[ "$probe_rc" == 0 ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      if [[ -z "$roots_from" && "$bad" == 0 && "$seen" == 0 ]]; then
        case "$line" in
          "roots default "* | "roots file "* | "roots unusable "*)
            roots_from="${line#roots }"
            roots_count="${roots_from#* }"
            roots_from="${roots_from%% *}"
            [[ "$roots_count" =~ ^[0-9]+$ ]] || bad=1
            ;;
          *) bad=1 ;;
        esac
        continue
      fi
      seen=$((seen + 1))
      if (( seen > ${#dirs[@]} )); then
        bad=1
        continue
      fi
      case "$line" in
        allowed) allowed="$allowed, ${labels[seen - 1]}" ;;
        refused) ;;
        *) bad=1 ;;
      esac
    done <<< "$probe_lines"
  fi
  if [[ "$probe_rc" == 91 ]]; then
    action "agent launch guard in ~/.zshrc is incomplete (a function it needs, or a wrapper of claude / codex / opencode that calls it, is missing): those commands may start in any directory" \
      "$(chezmoi_apply_step "$zshrc")   # then open a new shell"
    return 0
  fi
  if [[ "$probe_rc" != 0 || "$bad" != 0 || -z "$roots_from" || "$seen" != "${#dirs[@]}" ]]; then
    warn "agent launch guard in ~/.zshrc could not be checked (its zsh probe failed, timed out, or answered in an unexpected form)"
    return 0
  fi
  if [[ "$roots_from" == unusable ]]; then
    warn "agent launch roots file ~/.config/dotfiles/agent-launch-roots.local names no usable root: the guard refuses claude / codex / opencode in every directory (one absolute or ~/ path per line; docs/shell.md)"
  elif [[ -n "$allowed" ]]; then
    warn "agent launch guard lets claude / codex / opencode start in ${allowed#, } (a launch root covers it; the roots file is ~/.config/dotfiles/agent-launch-roots.local, docs/shell.md)"
  elif [[ "$roots_from" == file ]]; then
    ok "agent launch guard in ~/.zshrc: claude / codex / opencode start only under the $roots_count root(s) in ~/.config/dotfiles/agent-launch-roots.local (refused in: $(IFS=,; printf '%s' "${labels[*]}" | sed 's/,/, /g'))"
  else
    ok "agent launch guard in ~/.zshrc: claude / codex / opencode start only under ~/src and ~/dotfiles (refused in: $(IFS=,; printf '%s' "${labels[*]}" | sed 's/,/, /g'))"
  fi
  item "the guard covers interactive zsh started after the apply; \`command claude\` starts once anyway, and scripts (codex exec run by agent-tools) do not go through it (docs/shell.md)"
}
if module_active_for_profile "$profile" shell-extra; then
  report_agent_launch_guard
else
  item "agent launch guard not managed for this profile (shell-extra module inactive)"
fi

section "OpenCode (report-only)"
# Third AI harness (#234). Its permission floor is a managed file under the
# opencode-settings module (personal only). Presence-level report: the binary
# (catalog: opencode), the managed floor, and the credential store
# ~/.local/share/opencode/auth.json — EXISTENCE only, never its contents or
# provider names (it holds API keys / OAuth tokens; the Claude secret floor
# denies reading it). Drift of the floor is the managed-drift section's job.
# Where the module is inactive (work) the floor is declared not managed; a
# locally installed opencode is still shown.
opencode_floor="$HOME/.config/opencode/opencode.json"
opencode_auth="$HOME/.local/share/opencode/auth.json"
if command -v opencode >/dev/null 2>&1; then
  ok "opencode: $(command -v opencode)"
else
  item "opencode not installed (catalog: opencode via brew; docs/opencode-settings.md)"
fi
if module_active_for_profile "$profile" opencode-settings; then
  if [[ -f "$opencode_floor" ]]; then
    ok "managed permission floor present: $opencode_floor (secret-floor deny, outward/escalation ask, autoupdate off, share disabled; drift shows in the managed drift section)"
  else
    action "opencode-settings module active but the managed floor is missing: $opencode_floor — OpenCode defaults to allow-all without it" \
      "$(chezmoi_apply_step "$opencode_floor")"
  fi
else
  ok "OpenCode permission floor not managed for this profile (opencode-settings module inactive)"
fi
if [[ -f "$opencode_auth" ]]; then
  item "opencode credential store present: $opencode_auth (existence only; contents never read)"
else
  item "opencode credential store absent: $opencode_auth (connect a provider with /connect when needed)"
fi

# agent-tools' OpenCode plugins (#263, agent-tools#295). A file in the
# global plugins dir IS the registration (no config entry, no trust gate), so
# agent-tools owns plugins/personal-*.js end to end and its own doctor checks
# the files and their marker line; this side checks the layout OpenCode will
# load from (docs/config-ownership.md). Static only: doctor never runs
# OpenCode — even `opencode debug config` writes its database
# (~/.local/share/opencode/opencode.db, measured on 1.18.30), which would
# break doctor's no-side-effects rule. So presence in the global plugins dir
# is reported, not a successful load; an init that throws is invisible to
# the user (agent-tools probe M2) and 1.18.30 logs nothing about plugin
# loading. personal-agent-tools logs its own init marker instead (#311,
# agent-tools#343), read from OpenCode's existing log below.
# Double loading: a copy OpenCode would also pick up (.ts / .mjs next to the
# .js, the singular plugin/ dir) or the same plugin name listed in a config
# file's `plugin` key. Config files can hold secrets (provider options, MCP
# headers), so only that key is read and nothing from them is printed.
opencode_config_dir="$HOME/.config/opencode"
opencode_plugins=()
for opencode_plugin_file in "$opencode_config_dir"/plugins/personal-*.js; do
  [[ -f "$opencode_plugin_file" ]] && opencode_plugins+=("${opencode_plugin_file##*/}")
done
for opencode_plugin_file in "$opencode_config_dir"/plugins/personal-*.ts "$opencode_config_dir"/plugins/personal-*.mjs "$opencode_config_dir"/plugin/personal-*; do
  [[ -e "$opencode_plugin_file" ]] || continue
  warn "agent-tools plugin copy that OpenCode may load twice: $(display_safe "$opencode_plugin_file") (agent-tools deploys only plugins/personal-*.js; remove the extra copy)"
done
if [[ "${#opencode_plugins[@]}" -eq 0 ]]; then
  item "no agent-tools plugin in ~/.config/opencode/plugins (agent-tools sync deploys personal-*.js there)"
else
  # Plugin names listed in the `plugin` key of the config files OpenCode
  # actually reads from this shell: the managed floor (always) and the file
  # OPENCODE_CONFIG points at. opencode.local.json counts only when
  # OPENCODE_CONFIG points at it; a listing in it that is not active here is
  # shown as a note, never as a double load (Codex review, PR #270).
  # opencode_plugin_names FILE — print the basenames in FILE's plugin key,
  # one per line; fail (and print nothing) when FILE cannot be parsed.
  opencode_plugin_names() {
    local names
    names="$(yq -p json -o json '.plugin // [] | map(select(type == "!!str") | sub(".*/"; ""))' "$1" 2>/dev/null)" || return 1
    yq -p json '.[]' <<< "$names" 2>/dev/null
  }
  opencode_listed_active=""
  opencode_listed_inactive=""
  opencode_local_cfg="$opencode_config_dir/opencode.local.json"
  for opencode_cfg_file in "$opencode_config_dir/opencode.json" "${OPENCODE_CONFIG:-}"; do
    [[ -n "$opencode_cfg_file" && -f "$opencode_cfg_file" ]] || continue
    if opencode_cfg_plugins="$(opencode_plugin_names "$opencode_cfg_file")"; then
      opencode_listed_active+="$opencode_cfg_plugins"$'\n'
    else
      item "the plugin key of $opencode_cfg_file could not be read (not JSON?); double loading via config not checked (contents never shown)"
    fi
  done
  if [[ -f "$opencode_local_cfg" ]] && ! [[ -n "${OPENCODE_CONFIG:-}" && "$OPENCODE_CONFIG" -ef "$opencode_local_cfg" ]]; then
    if opencode_cfg_plugins="$(opencode_plugin_names "$opencode_local_cfg")"; then
      opencode_listed_inactive+="$opencode_cfg_plugins"$'\n'
    else
      item "the plugin key of $opencode_local_cfg could not be read (not JSON?); double loading via config not checked (contents never shown)"
    fi
  fi
  # plugin_listed_in NAMES STEM — true when a name in NAMES (one per line)
  # equals STEM once its extension is dropped (literal, not a pattern).
  plugin_listed_in() {
    local listed_name
    while IFS= read -r listed_name; do
      [[ -n "$listed_name" && "${listed_name%.*}" == "$2" ]] && return 0
    done <<< "$1"
    return 1
  }
  # opencode_plugin_init_report FILE — whether OpenCode's log shows that the
  # personal-agent-tools plugin deployed as FILE got through its init. The
  # plugin logs `agent-tools:plugin-init v=1 name=personal-agent-tools
  # build_id=<sha256:64 hex | unknown>` once its init returns (agent-tools'
  # docs/boundary-with-dotfiles.md, a public contract). Confirmed only when
  # the newest such line's build_id equals the one in FILE's marker (line 1);
  # anything else is "not confirmed", never a failure: no log (OpenCode not
  # started here yet), no line (--pure, a log level above INFO, a rotated
  # log, an init that threw), another build, or a line outside the v=1 form
  # (a newer v= included). The line proves that some past start of this
  # build got through init, not that the latest one did. Only the verdict,
  # the build_id and a short reason are shown, never a log line. Where the
  # log lives and how its line wraps the message are OpenCode's (1.18.30:
  # <data>/opencode/log/opencode.log, data = ${XDG_DATA_HOME:-~/.local/share};
  # `timestamp=… level=… run=… message="…"`, the message quoted since it has
  # spaces). So only a line's own message field — its first ` message=` —
  # counts, both for picking the newest marker line and for its form, which
  # must be exactly the marker closed by its quote: marker text further
  # inside a message is not the plugin's line (Codex review R1 / R2, PR #325),
  # and the build_id is cut by that form, not by the end of the line. FILE's line 1
  # must be agent-tools' marker for this plugin (prefix and identity fields;
  # its full check is agent-tools' doctor's), and the log is read only as a
  # regular file (a FIFO would block grep).
  opencode_plugin_init_report() {
    local plugin_file="$1" label="agent-tools plugin personal-agent-tools init" first deployed data_home log rc=0 field
    # Lowercase hex spelled out: a range like a-f may take in other letters
    # under some locales' collation.
    local sha='sha256:[0123456789abcdef]{64}'
    local marker_re='^/\* agent-tools:managed v=1 repo=agent-tools name=personal-agent-tools target=opencode artifact_kind=plugin source=[^ /][^ ]* build_id=('"${sha}"') \*/$'
    # Prints the message field (from its opening quote to the end of the
    # line) of the last line whose FIRST message field opens with the marker
    # prefix and names this plugin (any v=, any build_id: the form is judged
    # below); exit 1 when there is none. Picking by the first field keeps a
    # later line that merely quotes a marker from hiding an earlier real one
    # (Codex review R2, PR #325).
    local pick='{ s = " " $0; i = index(s, " message="); if (i == 0) next
      f = substr(s, i + 9)
      if (f ~ /^"agent-tools:plugin-init ([^"]* )?name=personal-agent-tools[ "]/) last = f }
      END { if (last == "") exit 1; print last }'
    local v1_re='^"agent-tools:plugin-init v=1 name=personal-agent-tools build_id=('"${sha}"'|unknown)"([[:space:]]|$)'
    first="$(head -n 1 "$plugin_file" 2>/dev/null)" || first=""
    if [[ "$first" =~ $marker_re ]]; then
      deployed="${BASH_REMATCH[1]}"
    else
      item "$label not confirmed: the deployed file's line 1 is not agent-tools' marker for this plugin with a sha256 build_id (agent-tools' doctor checks its marker)"
      return 0
    fi
    data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
    if [[ "$data_home" != /* ]]; then
      item "$label not confirmed: XDG_DATA_HOME is a relative path here, so where OpenCode logs depends on the directory it starts in (deployed build_id $deployed)"
      return 0
    fi
    log="${data_home%/}/opencode/log/opencode.log"
    if [[ ! -e "$log" && ! -L "$log" ]]; then
      item "$label not confirmed: no OpenCode log yet (not started here; deployed build_id $deployed)"
      return 0
    fi
    if [[ ! -f "$log" ]]; then
      item "$label not confirmed: OpenCode's log is not a regular file (deployed build_id $deployed)"
      return 0
    fi
    # Checked before awk: gawk warns about a file it cannot open yet still
    # runs END, whose `exit 1` would read as "no marker".
    if [[ ! -r "$log" ]]; then
      item "$label not confirmed: OpenCode's log could not be read (deployed build_id $deployed)"
      return 0
    fi
    field="$(LC_ALL=C awk "$pick" "$log" 2>/dev/null)" || rc=$?
    if [[ "$rc" -eq 1 ]]; then
      item "$label not confirmed: no init marker in OpenCode's log (not started since the plugin began logging it, started with --pure or a log level above INFO, a rotated log, or an init that threw; deployed build_id $deployed)"
    elif [[ "$rc" -ne 0 ]]; then
      item "$label not confirmed: OpenCode's log could not be read (deployed build_id $deployed)"
    elif ! [[ "$field" =~ $v1_re ]]; then
      item "$label not confirmed: the newest init marker is not in the v=1 form this doctor reads (deployed build_id $deployed)"
    elif [[ "${BASH_REMATCH[1]}" == unknown ]]; then
      item "$label not confirmed: the newest init marker carries build_id unknown (the plugin could not read its own marker; deployed build_id $deployed)"
    elif [[ "${BASH_REMATCH[1]}" != "$deployed" ]]; then
      item "$label not confirmed: the newest init marker is from build_id ${BASH_REMATCH[1]}, not the deployed $deployed (OpenCode not started since the last sync, or a process still on the old build)"
    else
      ok "$label confirmed by OpenCode's log (build_id $deployed: some start of this build got through init, not necessarily the latest)"
    fi
  }
  for opencode_plugin_name in "${opencode_plugins[@]}"; do
    opencode_stem="${opencode_plugin_name%.js}"
    if [[ "$opencode_stem" == personal-agent-tools ]]; then
      opencode_init_note="its init is reported below"
    else
      opencode_init_note="its init is not verifiable: only personal-agent-tools logs an init marker, and doctor does not run OpenCode"
    fi
    if plugin_listed_in "$opencode_listed_active" "$opencode_stem"; then
      warn "agent-tools plugin $(display_safe "$opencode_stem") is also listed in an OpenCode config's plugin key — OpenCode loads it twice; drop the config entry (the plugins dir already registers it)"
    else
      ok "agent-tools plugin $(display_safe "$opencode_plugin_name") in the global plugins dir (OpenCode loads it at startup; $opencode_init_note)"
      if plugin_listed_in "$opencode_listed_inactive" "$opencode_stem"; then
        item "$(display_safe "$opencode_stem") is also listed in opencode.local.json's plugin key, which OpenCode reads only when OPENCODE_CONFIG points at it — it would then load twice"
      fi
    fi
    if [[ "$opencode_stem" == personal-agent-tools ]]; then
      opencode_plugin_init_report "$opencode_config_dir/plugins/$opencode_plugin_name"
    fi
  done
  unset -f plugin_listed_in opencode_plugin_names opencode_plugin_init_report
fi

# The local (non-managed) config — provider / model / plugin / mcp — lives in
# opencode.local.json and is only read when OPENCODE_CONFIG points at it
# (docs/opencode-settings.md). The export sits in ~/.zshrc.local, so a shell
# that did not load it starts OpenCode without the local config. Checked
# against doctor's own environment; the variable's key is looked up in
# ~/.zshrc.local by name only (the file is never printed).
opencode_local="$opencode_config_dir/opencode.local.json"
if [[ -f "$opencode_local" ]]; then
  if [[ -z "${OPENCODE_CONFIG:-}" ]]; then
    if grep -q 'OPENCODE_CONFIG' "$HOME/.zshrc.local" 2>/dev/null; then
      item "OPENCODE_CONFIG is exported in ~/.zshrc.local but not set in this shell — OpenCode started from here would not read opencode.local.json (normal for a non-interactive shell; run doctor from an interactive one to check)"
    else
      action "opencode.local.json exists but OPENCODE_CONFIG is not set — OpenCode ignores the local provider / model / mcp config" \
        "add export OPENCODE_CONFIG=\"\$HOME/.config/opencode/opencode.local.json\" to ~/.zshrc.local (docs/opencode-settings.md)"
    fi
  elif [[ "$OPENCODE_CONFIG" -ef "$opencode_local" ]]; then
    ok "OPENCODE_CONFIG -> opencode.local.json (local provider / model / mcp config is read)"
  elif [[ -f "$OPENCODE_CONFIG" ]]; then
    warn "OPENCODE_CONFIG points to a different file than opencode.local.json — that local config is not read"
  else
    warn "OPENCODE_CONFIG points to a file that does not exist — OpenCode reads no local config"
  fi
elif [[ -n "${OPENCODE_CONFIG:-}" && ! -f "$OPENCODE_CONFIG" ]]; then
  warn "OPENCODE_CONFIG points to a file that does not exist — OpenCode reads no local config"
fi

# enforceAiSandbox drives the Claude Code native sandbox block in the managed
# ~/.claude/settings.json (Bash tool fs+network only; see
# docs/ai-environment-boundary.md). Reported here because AGENTS.md requires a
# capability to drive a doctor section, never a placeholder. It is a
# safety-hardening capability (opposite polarity to the install / secret /
# network / AI-tool capabilities), so it is intentionally absent from
# environment_kind_forbidden_capabilities. The sandbox block only reaches a
# real settings.json where the claude-settings module is active (personal
# today), so a true value without that module is reported as dangling.
# Captured once and reused by the injection-guard section below (the same
# single-read pattern as npm_mode near the top).
enforce_ai_sandbox="$(capability_value "$profile" enforceAiSandbox)"
if [[ "$enforce_ai_sandbox" == "true" ]]; then
  if module_active_for_profile "$profile" claude-settings; then
    ok "enforceAiSandbox=true; managed ~/.claude/settings.json carries the native sandbox (Bash fs+network) and the human-legit GitHub write gate (main-push + .env-read deny, release/protection ask; best-effort — the never-legit secret floor is unconditional, see the injection guard section)"
  else
    warn "enforceAiSandbox=true but the claude-settings module is inactive for this profile; no managed settings carry the sandbox block (dangling capability)"
  fi
else
  ok "Claude Code native sandbox not enforced via managed settings (enforceAiSandbox=false)"
fi

section "Claude MCP exposure (report-only)"
# gateUnusedClaudeMcp (#341) denies, in the managed ~/.claude/settings.json, the
# MCP that Claude Code is connected to but does not use day to day: the
# claude.ai hosted connectors Gmail / Google Calendar / Google Drive / Claude
# Docs / Notion (whole servers; Notion since #530) and the Notion plugin's write
# tools with no or rare use. The Notion tools come from the server and grow
# there, so the ok line claims only what the template lists (#744).
# Exposure reduction only — it binds Claude Code, not the web / mobile chat, and
# is best-effort / steering, not an enforcement boundary. Safety-hardening
# polarity like gateGitHubMcp, so it is absent from the forbidden table.
# Report-only and contents-blind (the live file is not probed here).
if [[ "$(capability_value "$profile" gateUnusedClaudeMcp)" == "true" ]]; then
  if module_active_for_profile "$profile" claude-settings; then
    ok "gateUnusedClaudeMcp=true; managed ~/.claude/settings.json denies the claude.ai Gmail / Google Calendar / Google Drive / Claude Docs / Notion connectors and the Notion write tools listed in the template (new ones on the server are not checked; exposure reduction for Claude Code only, not a boundary)"
  else
    warn "gateUnusedClaudeMcp=true but the claude-settings module is inactive for this profile; no managed settings carry the MCP deny (dangling capability)"
  fi
else
  ok "gateUnusedClaudeMcp not active (false)"
fi

# report_lingering_hook CAPABILITY LABEL HOMES BODY...
# Called while CAPABILITY is off. HOMES is where it registers hooks (".claude",
# or ".claude .codex"), BODY the end of the path of each body it registers.
# Disabled is only honest if no registration lingers from before the flip: a
# home that applied a profile with the capability on keeps its
# ~/.claude/settings.json / ~/.codex/hooks.json until something rewrites
# them, so the hook keeps running while the report says "not wired" (Codex
# review, PR #200 — same shape as the git-hook-gates lingering check). The
# next apply drops the registration where this profile manages the file (its
# settings module active); after a profile switch the module is unlisted,
# chezmoiignore drops the source but never prunes the target, so it is
# removed by hand (#201). Report each such file as an action (it must reach
# --actions-only), as hook_registration_state in lib-policy.sh reads it;
# never echo its contents. An entry that names a body in a form not judged
# there is an action to look at it, not to delete it. Where no entry names one
# but some hold text doctor does not read, that is told instead of the ok. A
# file jq cannot read as JSON but whose text names a body is an action too:
# made JSON first, then looked at again (Codex review, PR #775). Any other
# that is there but not a regular file, or cannot
# be read, leaves the registration unchecked: warn that instead of a
# not-wired ok (Codex review, #201). So does a file that cannot be told to be
# absent: under a ~/.claude or ~/.codex that cannot be searched, [[ -e ]] is
# false for a file that is there, so seeing nothing skips the file only when
# absence_confirmed (lib-policy) confirms it (#439).
# Succeeds when at least one file was reported.
report_lingering_hook() {
  local capability="$1" label="$2" homes="$3" home module live body found=0
  local bodies="" names=""
  shift 3
  for body in "$@"; do
    bodies+="${bodies:+ or }${body#agent-tools/scripts/}"
    names+="${names:+ or }${body##*/}"
  done
  for home in $homes; do
    case "$home" in
      .claude) module=claude-settings live="$HOME/.claude/settings.json" ;;
      .codex) module=codex-settings live="$HOME/.codex/hooks.json" ;;
    esac
    if [[ ! -e "$live" && ! -L "$live" ]]; then
      absence_confirmed "$live" && continue
      found=1
      warn "$capability=false but whether $live exists cannot be told (a parent directory could not be entered), so a lingering $label registration there is unchecked"
      continue
    fi
    case "$(hook_registration_state "$live" "$@")" in
      registered) found=1 ;;
      none) continue ;;
      mentioned)
        found=1
        action "$capability=false but something under \"hooks\" in $live names the $label's script in a form doctor does not judge, so it may still run" \
          "open $(shell_quote_safe "$live"), look at each hook entry that names $names in any of its fields, and delete those that run it, keeping the rest of the file"
        continue
        ;;
      unread)
        found=1
        item "$capability=false and no hook in $live names the $label's script, but whether one runs it is not checked: some hold shell syntax, other text or a field doctor does not read"
        continue
        ;;
      no-json)
        found=1
        action "$capability=false but whether $live registers the $label is not checked: its text names it, and the file is not one valid JSON object" \
          "make $(shell_quote_safe "$live") valid JSON (jq empty names the place of a syntax error; NaN and 01 are no JSON either), then run doctor again: it has the step for a registration that is there"
        continue
        ;;
      no-jq)
        found=1
        warn "$capability=false but whether a $label registration lingers in $live is not checked: jq, which reads the file, is not on PATH or does not run"
        continue
        ;;
      *)
        found=1
        warn "$capability=false but $live is not a regular file or could not be read as JSON, so a lingering $label registration there is unchecked"
        continue
        ;;
    esac
    if module_active_for_profile "$profile" "$module"; then
      action "$capability=false but a $label registration lingers in $live (this profile manages the file) — run chezmoi apply to remove it" \
        "\$ chezmoi apply"
    else
      # Only the entries: doctor cannot tell a file another profile applied
      # from one a person writes, so it never says to remove the file.
      action "$capability=false but a $label registration lingers in $live (applied by another profile, or written by hand; this profile does not manage the file, so apply will not remove it) — remove the hooks by hand" \
        "edit $(shell_quote_safe "$live") and delete the hook entries that run $bodies, keeping the rest of the file"
    fi
  done
  [[ "$found" -eq 1 ]]
}

section "tool call record hook (report-only)"
# enableToolCallRecordHook (#353, agent-tools#454) registers, in the managed
# ~/.claude/settings.json, agent-tools' personal-tool-call-record-hook on
# SessionStart / PreToolUse / PostToolUse / PostToolUseFailure / PermissionDenied /
# PermissionRequest (matcher "*", async, timeout 10) so each Claude Code tool call leaves one JSON
# line (argument keys only) in the user state dir. Record / fail-open: a missing
# body is a non-blocking hook error, the subject is the client self-report and
# the JSONL is writable by the same OS user — a guardrail, not a boundary. Claude
# only (no Codex registration). Report registration + body presence; the live
# settings file is read only while the capability is off.
if [[ "$(capability_value "$profile" enableToolCallRecordHook)" == "true" ]]; then
  if module_active_for_profile "$profile" claude-settings; then
    record_hook_body="$HOME/.claude/agent-tools/scripts/personal-tool-call-record-hook"
    record_hook_on="enableToolCallRecordHook=true; managed ~/.claude/settings.json registers personal-tool-call-record-hook on SessionStart / PreToolUse / PostToolUse / PostToolUseFailure / PermissionDenied / PermissionRequest"
    if deployed_executable "$record_hook_body"; then
      ok "$record_hook_on (record / fail-open, Claude Code only, not a boundary); body present"
    else
      warn "$record_hook_on but the body is absent, or not a file this user can read and execute: $record_hook_body (agent-tools sync deploys it) — no tool call is recorded until deployed"
    fi
  else
    warn "enableToolCallRecordHook=true but the claude-settings module is inactive for this profile; no managed settings carry the record hook (dangling capability)"
  fi
elif ! report_lingering_hook enableToolCallRecordHook "tool call record hook" .claude agent-tools/scripts/personal-tool-call-record-hook; then
  ok "enableToolCallRecordHook not active (false)"
fi

section "Japanese reply guard (report-only)"
# enableJaReplyGuardHook (#497, agent-tools#588) registers, in the managed
# ~/.claude/settings.json, agent-tools' personal-ja-reply-guard on Stop (no
# matcher, timeout 10), after changed-scope-qa as a second entry. It stops a
# turn whose final answer drifted into English once and asks for a Japanese
# rewrite; never when stop_hook_active, fail-open otherwise. Claude only (the
# body targets claude-code). Report registration + body presence; the live
# settings file is not probed here.
if [[ "$(capability_value "$profile" enableJaReplyGuardHook)" == "true" ]]; then
  if module_active_for_profile "$profile" claude-settings; then
    ja_guard_body="$HOME/.claude/agent-tools/scripts/personal-ja-reply-guard"
    if deployed_executable "$ja_guard_body"; then
      ok "enableJaReplyGuardHook=true; managed ~/.claude/settings.json registers personal-ja-reply-guard on Stop (one rewrite request per turn, fail-open, Claude Code only, not a boundary); body present"
    else
      warn "enableJaReplyGuardHook=true; managed ~/.claude/settings.json registers personal-ja-reply-guard on Stop but the body is absent, or not a file this user can read and execute: $ja_guard_body (agent-tools sync deploys it) — fail-open no-op until deployed"
    fi
    item "a session that should answer in English sets AGENT_TOOLS_JA_GUARD_DISABLE (any non-empty value) to turn the guard off"
  else
    warn "enableJaReplyGuardHook=true but the claude-settings module is inactive for this profile; no managed settings carry the Japanese reply guard (dangling capability)"
  fi
elif ! report_lingering_hook enableJaReplyGuardHook "Japanese reply guard" .claude agent-tools/scripts/personal-ja-reply-guard; then
  ok "enableJaReplyGuardHook not active (false)"
fi

section "Bridge One hook (report-only)"
# enableBridgeOneHook (#508) registers, in the managed ~/.claude/settings.json,
# Bridge One's PermissionRequest hook (matcher "*", timeout 600, no async, no
# onFailure) after the record hook as a second entry. Unlike the other hooks it
# can return a decision (allow / deny) when the Bridge One host answers; with no
# host running it prints nothing and the prompt goes back to the terminal
# dialog. Beside it are the async hooks of #779 (touch on five events, tool-end
# on two), which tell that host what a session touched and which calls ended.
# The Bridge One repo deploys the launchers (tools/hook-deploy/deploy.mjs);
# a missing one also prints nothing, so this is a warn, not a fail. Report
# registration + launcher presence; the managed settings file is not probed.
# work (#512) has no claude-settings module: its ~/.claude/settings.json is
# unmanaged and the registration is made there by hand, outside dotfiles. So
# on work the flag is the declared intent, and the section reads that file
# for the one fact it can check: how many PermissionRequest hooks name the
# launcher, and, for a single one, whether its entry is the one Bridge One's
# deploy prints (permission_hooks_naming in lib-policy.sh). Without the exec of #740
# /bin/sh stays as the hook's parent, and the hook, which ends itself when its
# parent is gone, waits up to 590 seconds after a Claude Code that crashed.
# Nothing else of the file is shown, and the async hooks are not looked for
# there. A file that is not a readable regular file or not exactly one strict
# JSON object, or whose absence cannot be confirmed (absence_confirmed), is
# "not checked", never "not registered". That decisions come only from inside
# the Mac is Bridge One's session-host's limit; doctor neither checks nor
# enforces it.
# Elsewhere a missing claude-settings stays dangling.
bridge_launcher="$HOME/.local/share/bridge-one/hook/current/bin/permission-request"
bridge_bodies=("${bridge_launcher#"$HOME/.local/share/"}" bridge-one/hook/current/bin/touch bridge-one/hook/current/bin/tool-end)
if [[ "$(capability_value "$profile" enableBridgeOneHook)" == "true" ]]; then
  if module_active_for_profile "$profile" claude-settings; then
    if deployed_executable "$bridge_launcher"; then
      ok "enableBridgeOneHook=true; managed ~/.claude/settings.json registers Bridge One's PermissionRequest hook (returns a decision only when the Bridge One host answers; otherwise the prompt stays in the terminal; Claude Code only); launcher deployed"
    else
      warn "enableBridgeOneHook=true; managed ~/.claude/settings.json registers Bridge One's PermissionRequest hook but the launcher is absent, or not a file this user can read and execute: $bridge_launcher (deploy it from the Bridge One repo) — prompts stay in the terminal until deployed"
    fi
    item "a hook added by hand that returns allow / deny on PermissionRequest must not sit next to it (Bridge One's design); dotfiles renders no other decision-capable PermissionRequest hook"
    bridge_recorders="managed ~/.claude/settings.json registers Bridge One's async hooks, touch on SessionStart / UserPromptSubmit / PreToolUse / CwdChanged / InstructionsLoaded and tool-end on PostToolUse / PostToolUseFailure"
    bridge_missing=""
    for bridge_name in touch tool-end; do
      deployed_executable "${bridge_launcher%/*}/$bridge_name" || bridge_missing+="${bridge_missing:+ }$bridge_name"
    done
    if [[ -z "$bridge_missing" ]]; then
      ok "enableBridgeOneHook=true; $bridge_recorders (they tell the Bridge One host on this Mac what a session touched and which calls ended, and decide nothing); launchers deployed"
    else
      warn "enableBridgeOneHook=true; $bridge_recorders, but a launcher is absent, or not a file this user can read and execute: $bridge_missing (in ${bridge_launcher%/*}; deploy it from the Bridge One repo) — what it tells does not reach the host until deployed"
    fi
  elif [[ "$environment_kind" == work ]]; then
    bridge_settings="$HOME/.claude/settings.json"
    bridge_count=""
    if [[ ! -e "$bridge_settings" && ! -L "$bridge_settings" ]]; then
      # Both tests are false under a directory that cannot be entered too,
      # where the file may exist (#414): only a confirmed absence counts as
      # "no registration"; anything else stays "not checked" (Codex review,
      # PR #513).
      if absence_confirmed "$bridge_settings"; then
        bridge_count="0 none"
      fi
    elif [[ -f "$bridge_settings" && -r "$bridge_settings" ]]; then
      bridge_count="$(permission_hooks_naming "$bridge_settings" "$bridge_launcher")" || bridge_count=""
    fi
    case "$bridge_count" in
      "")
        warn "enableBridgeOneHook=true (work); ~/.claude/settings.json could not be read as one strict JSON object (unreadable, not a regular file, not strict JSON, under a directory that cannot be entered, or jq unavailable), so whether it registers Bridge One's PermissionRequest hook is not checked"
        ;;
      "0 "*)
        warn "enableBridgeOneHook=true (work) but the unmanaged ~/.claude/settings.json has no PermissionRequest command naming Bridge One's launcher ($bridge_launcher) — register it there by hand with the string Bridge One's tools/hook-deploy/deploy.mjs prints; prompts stay in the terminal until then"
        ;;
      "1 exec")
        ok "enableBridgeOneHook=true (work); the unmanaged ~/.claude/settings.json registers Bridge One's launcher on PermissionRequest (made by hand: claude-settings is not part of work)"
        ;;
      "1 shell")
        warn "enableBridgeOneHook=true (work); the unmanaged ~/.claude/settings.json registers Bridge One's launcher on PermissionRequest in a command that does not start with exec, so the hook may wait up to 590 seconds after a Claude Code that crashed — rewrite that command there by hand as Bridge One's tools/hook-deploy/deploy.mjs prints it"
        ;;
      "1 "*)
        warn "enableBridgeOneHook=true (work); the unmanaged ~/.claude/settings.json names Bridge One's launcher on PermissionRequest in a form doctor does not judge, so whether the hook runs is not checked — rewrite that entry there by hand as Bridge One's tools/hook-deploy/deploy.mjs prints it"
        ;;
      *)
        warn "enableBridgeOneHook=true (work); the unmanaged ~/.claude/settings.json names Bridge One's launcher in ${bridge_count% *} PermissionRequest commands — keep exactly one"
        ;;
    esac
    if deployed_executable "$bridge_launcher"; then
      ok "Bridge One's launcher deployed: $bridge_launcher"
    else
      warn "Bridge One's launcher is absent, or not a file this user can read and execute: $bridge_launcher (deploy it from the Bridge One repo) — prompts stay in the terminal until deployed"
    fi
    item "work (#512): decisions may come only from inside this Mac (its terminal dialog and the Bridge One TUI running on it); Bridge One's session-host must refuse decisions from the cloud, and dotfiles neither enforces nor checks that"
    item "a hook added by hand that returns allow / deny on PermissionRequest must not sit next to it (Bridge One's design); dotfiles does not manage this file on work"
  else
    warn "enableBridgeOneHook=true but the claude-settings module is inactive for this profile; no managed settings carry the Bridge One hook (dangling capability)"
  fi
elif ! report_lingering_hook enableBridgeOneHook "Bridge One hook" .claude "${bridge_bodies[@]}"; then
  ok "enableBridgeOneHook not active (false)"
fi

section "Instruction update notice (report-only)"
# enableInstructionUpdateNoticeHook (#547, agent-tools#688) registers, in the
# managed ~/.claude/settings.json, agent-tools' personal-instruction-update-
# notice on SessionStart and UserPromptSubmit, timeout 10. SessionStart records the section hashes of the
# deployed ~/.claude/agent-tools/CLAUDE.md for the session; UserPromptSubmit
# names the changed sections once the file changed after the session read it.
# Exit 0 always, Claude only (Codex reads AGENTS.md per request). Report
# registration + body presence; the live settings file is not probed here.
if [[ "$(capability_value "$profile" enableInstructionUpdateNoticeHook)" == "true" ]]; then
  if module_active_for_profile "$profile" claude-settings; then
    notice_body="$HOME/.claude/agent-tools/scripts/personal-instruction-update-notice"
    if deployed_executable "$notice_body"; then
      ok "enableInstructionUpdateNoticeHook=true; managed ~/.claude/settings.json registers personal-instruction-update-notice on SessionStart and UserPromptSubmit (one re-read notice per deployed change, exit 0 always, Claude Code only, not a boundary); body present"
    else
      warn "enableInstructionUpdateNoticeHook=true; managed ~/.claude/settings.json registers personal-instruction-update-notice on SessionStart and UserPromptSubmit but the body is absent, or not a file this user can read and execute: $notice_body (agent-tools sync deploys it) — fail-open no-op until deployed"
    fi
    item "it watches only the deployed ~/.claude/agent-tools/CLAUDE.md; a change to ~/.claude/CLAUDE.md or a project's CLAUDE.md / AGENTS.md is not noticed"
  else
    warn "enableInstructionUpdateNoticeHook=true but the claude-settings module is inactive for this profile; no managed settings carry the instruction update notice (dangling capability)"
  fi
elif ! report_lingering_hook enableInstructionUpdateNoticeHook "CLAUDE.md update notice" .claude agent-tools/scripts/personal-instruction-update-notice; then
  ok "enableInstructionUpdateNoticeHook not active (false)"
fi

section "Claude Code telemetry (report-only)"
# Match the enable key without reading its value, as report_lingering_hook
# matches registrations. A disabled profile may no longer manage this file
# after a profile switch (#556). Report an unchecked file instead of an ok.
# Return success when an action or warning was reported.
report_lingering_telemetry() {
  local live="$HOME/.claude/settings.json" rc=2
  if [[ ! -e "$live" && ! -L "$live" ]]; then
    absence_confirmed "$live" && return 1
    warn "enableClaudeTelemetry=false but whether $live exists cannot be told (a parent directory could not be entered), so lingering telemetry env there is unchecked"
    return 0
  fi
  if [[ -f "$live" ]]; then
    rc=0
    grep -Fq '"CLAUDE_CODE_ENABLE_TELEMETRY"' "$live" 2>/dev/null || rc=$?
  fi
  case "$rc" in
    0) ;;
    1) return 1 ;;
    *)
      warn "enableClaudeTelemetry=false but $live is not a regular file or could not be read, so lingering telemetry env there is unchecked"
      return 0
      ;;
  esac
  if module_active_for_profile "$profile" claude-settings; then
    action "enableClaudeTelemetry=false but telemetry env lingers in $live (this profile manages the file); run chezmoi apply to remove it" \
      "\$ chezmoi apply"
  else
    action "enableClaudeTelemetry=false but telemetry env lingers in $live (applied by another profile; this profile does not manage the file, so apply will not remove it); remove the telemetry env by hand" \
      "edit $(shell_quote_safe "$live") and delete CLAUDE_CODE_ENABLE_TELEMETRY, OTEL_METRICS_EXPORTER, OTEL_LOGS_EXPORTER, OTEL_EXPORTER_OTLP_PROTOCOL, OTEL_EXPORTER_OTLP_ENDPOINT and OTEL_LOG_TOOL_DETAILS from env, keeping the rest of the file"
  fi
  return 0
}
# enableClaudeTelemetry (#523) emits, in the managed ~/.claude/settings.json,
# an env block that turns on Claude Code's OpenTelemetry (metrics and events
# over OTLP/HTTP; prompts, responses, tool output, API bodies and traces
# off; tool details only when the endpoint's host is 127.0.0.1, #573). The
# line says that rule, not which side of it the value is on: the value is
# never read here. The destination comes from the untracked
# ~/.config/dotfiles/claude-telemetry.local, read at apply time; without it
# the env block is not emitted and nothing is sent. Like the other local
# files (docs/local-overrides.md) only its presence is looked at here: the
# value is never read or shown. So the lines say what the managed file does
# after chezmoi apply: until then an env from an earlier apply stays (and
# keeps sending), which shows as drift of settings.json in the managed drift
# section when managed (Codex review, PR #524). While disabled, also probe
# the live file for the enable key even if unmanaged. A malformed endpoint
# file stops chezmoi apply.
# Whether the backend answers is the otel backend section's job.
claude_telemetry_file="$HOME/.config/dotfiles/claude-telemetry.local"
if [[ "$(capability_value "$profile" enableClaudeTelemetry)" == "true" ]]; then
  if module_active_for_profile "$profile" claude-settings; then
    if [[ -f "$claude_telemetry_file" && -r "$claude_telemetry_file" ]]; then
      ok "enableClaudeTelemetry=true; endpoint file present: $claude_telemetry_file (value not shown) — after chezmoi apply, the managed ~/.claude/settings.json sends Claude Code metrics and events over OTLP/HTTP to it (prompts, responses, tool output and API bodies stay off; tool details go only to an endpoint at 127.0.0.1); a change not yet applied shows in the managed drift section"
    elif [[ -e "$claude_telemetry_file" || -L "$claude_telemetry_file" ]]; then
      warn "enableClaudeTelemetry=true but $claude_telemetry_file is not a readable regular file — chezmoi apply stops on it (a broken link counts as no file: no telemetry); make it a file holding one line, the OTLP/HTTP base endpoint (docs/claude-settings.md)"
    elif absence_confirmed "$claude_telemetry_file"; then
      warn "enableClaudeTelemetry=true but there is no endpoint file: $claude_telemetry_file — after chezmoi apply the managed ~/.claude/settings.json carries no telemetry env and Claude Code sends nothing, while an env from an earlier apply keeps sending until then (it shows in the managed drift section); to send, write one line, the OTLP/HTTP base endpoint (docs/claude-settings.md), and apply"
    else
      warn "enableClaudeTelemetry=true; whether $claude_telemetry_file exists is not checked (a directory on its path cannot be entered)"
    fi
  else
    warn "enableClaudeTelemetry=true but the claude-settings module is inactive for this profile; no managed settings carry the telemetry env (dangling capability)"
  fi
else
  if ! report_lingering_telemetry; then
    ok "enableClaudeTelemetry not active (false)"
  fi
  if [[ -e "$claude_telemetry_file" || -L "$claude_telemetry_file" ]]; then
    item "$claude_telemetry_file is present but not used (enableClaudeTelemetry=false)"
  fi
fi

section "Claude Code local allow (report-only)"
# The managed ~/.claude/settings.json adds to permissions.allow the rules in
# the untracked ~/.config/dotfiles/claude-permissions-allow.local, read at
# apply time (#538). Only WebFetch(domain:<host>) rules are accepted; the
# template alone checks the shape, and any other line stops chezmoi apply.
# Like the other local files the rules are never shown here: the lines say
# whether the file is there and how many rule lines it holds (lines that
# are not blank and do not start with #, as the template reads them). The
# count runs grep in the C locale, whose [[:space:]] is the ASCII set the
# template trims (space, tab, CR, VT, FF): in a UTF-8 locale grep would
# also take U+3000 and NBSP as blanks, which the template does not (Codex
# review, PR #540). Until
# chezmoi apply a change shows as drift of settings.json in the managed
# drift section.
claude_allow_file="$HOME/.config/dotfiles/claude-permissions-allow.local"
if module_active_for_profile "$profile" claude-settings; then
  if [[ -f "$claude_allow_file" && -r "$claude_allow_file" ]]; then
    claude_allow_rc=0
    claude_allow_count="$(LC_ALL=C grep -c -v -E '^[[:space:]]*(#|$)' "$claude_allow_file" 2>/dev/null)" || claude_allow_rc=$?
    if [[ "$claude_allow_rc" -le 1 ]]; then
      ok "local allow file present: $claude_allow_file ($claude_allow_count rule line(s), rules not shown) — after chezmoi apply, the managed ~/.claude/settings.json adds them to permissions.allow (WebFetch(domain:<host>) only; a line of another shape stops the apply; deny and ask still come first); a change not yet applied shows in the managed drift section"
    else
      warn "local allow file present but its rule lines could not be counted: $claude_allow_file (rules not shown)"
    fi
  elif [[ -e "$claude_allow_file" || -L "$claude_allow_file" ]]; then
    warn "$claude_allow_file is not a readable regular file — chezmoi apply stops on it (a broken link counts as no file: nothing is added); make it a file with one WebFetch(domain:<host>) rule per line (docs/claude-settings.md)"
  elif absence_confirmed "$claude_allow_file"; then
    ok "no local allow file ($claude_allow_file): permissions.allow holds the managed rules only"
  else
    warn "whether $claude_allow_file exists is not checked (a directory on its path cannot be entered)"
  fi
else
  ok "the claude-settings module is inactive for this profile: no managed settings read the local allow file"
  if [[ -e "$claude_allow_file" || -L "$claude_allow_file" ]]; then
    item "$claude_allow_file is present but not used (the claude-settings module is inactive for this profile)"
  fi
fi

section "GitHub injection guard (report-only)"
# gateGitHubMcp / enableGitHubIsolatedReader are safety-hardening capabilities for
# the GitHub runtime prompt-injection defense (epic #119). Like enforceAiSandbox
# they are opposite polarity to the install / secret / network capabilities, so
# they are intentionally absent from environment_kind_forbidden_capabilities (a
# restrictive kind may set them true). All matchers are best-effort / steering,
# NOT an enforcement boundary (see docs/ai-environment-boundary.md). Report-only
# and contents-blind. AGENTS.md requires each capability to drive a section.
#
# gateGitHubMcp is wired (PR2): it denies the github MCP server in the managed
# ~/.claude/settings.json (when claude-settings is active for the profile).
if [[ "$(capability_value "$profile" gateGitHubMcp)" == "true" ]]; then
  if module_active_for_profile "$profile" claude-settings; then
    ok "gateGitHubMcp=true; managed ~/.claude/settings.json denies the github MCP server (best-effort, not a boundary)"
  else
    warn "gateGitHubMcp=true but the claude-settings module is inactive for this profile; no managed settings carry the MCP deny (dangling capability)"
  fi
else
  ok "gateGitHubMcp not active (false)"
fi
# The #119 write/secret deny is split into two tiers (Phase 2 task B). Only
# meaningful where claude-settings manages the file at all.
if module_active_for_profile "$profile" claude-settings; then
  # Tier 1 — never-legit secret floor: unconditional in the managed
  # settings.json (SSH-key / credential-store / env-dump / gh-secret reads;
  # credential stores — aws, gh OAuth, netrc, codex auth — joined in #136).
  # The human never legitimately asks Claude to do these and the deny binds
  # only Claude's own tool calls. This reports the managed declaration, not
  # the live settings; no enforceAiSandbox needed.
  ok 'secret floor declared: managed ~/.claude/settings.json denies SSH-key / credential-store / env-dump / gh-secret reads unconditionally (best-effort, not a boundary; live drift shows in "managed drift")'
  # Tier 2 — human-legit write gate: main-push deny, .env read deny, and the
  # release/branch-protection ask still ride on enforceAiSandbox, which personal
  # keeps false (its egress block is unusable on a daily driver). A restricted
  # context for these is not built (#131 closed without it; no tracking issue) —
  # disclose the live state so the green line above is not read as a complete
  # injection guard.
  if [[ "$enforce_ai_sandbox" == "true" ]]; then
    item "human-legit write gate active (enforceAiSandbox): main-push + .env-read deny, release/protection ask"
  else
    item "human-legit write gate INERT (enforceAiSandbox=false): main-push / .env-read deny and release/protection ask are not rendered — needs a restricted context (not built: #131 closed without it; no tracking issue), not the daily-driver egress block"
  fi
  # The main-push deny is leaky steering even where it renders: the matcher
  # `git push * main|master` only catches the explicit trailing-`main` form and
  # misses bare `git push`, `git push origin HEAD`, and refspecs (`HEAD:main`).
  # Verified against Claude Code matcher semantics (#119). Disclosed so the deny
  # is not mistaken for a real main-push boundary — the real block is
  # server-side branch protection (the isolated reader / safe-gh are steering,
  # not a block).
  item "note: the main-push deny is leaky steering — catches 'git push … main', misses bare 'git push' / HEAD / refspec; the real block is server-side branch protection"
fi
# enableGitHubIsolatedReader wires the isolated-reader steering (#137 + #181): one
# capability registers the PreToolUse hook (matcher Bash) that steers raw `gh`
# reads of untrusted GitHub content to the safe-gh reader, in BOTH AI homes — the
# managed ~/.claude/settings.json (claude-settings) and the user-layer
# ~/.codex/hooks.json (codex-settings). Steering / fail-open (a missing body,
# non-2 exit, bad JSON or timeout all let the tool call continue; only exit 2
# blocks) — NOT an enforcement boundary. The hook body is agent-tools-deployed
# (registration=dotfiles, body=agent-tools; agent-tools#146 pins the path);
# report its presence only, contents-blind.
if [[ "$(capability_value "$profile" enableGitHubIsolatedReader)" == "true" ]]; then
  if module_active_for_profile "$profile" claude-settings; then
    hook_body="$HOME/.claude/agent-tools/scripts/personal-safe-gh-hook"
    if deployed_executable "$hook_body"; then
      ok "enableGitHubIsolatedReader=true; managed settings.json registers the PreToolUse hook -> safe-gh steering (fail-open, not a boundary); hook body present"
    else
      warn "enableGitHubIsolatedReader=true; PreToolUse hook registered in managed settings.json but the body is absent, or not a file this user can read and execute ($hook_body; agent-tools sync deploys it) — fail-open no-op until deployed"
    fi
  else
    warn "enableGitHubIsolatedReader=true but the claude-settings module is inactive for this profile; no managed settings carry the hook registration (dangling capability)"
  fi
  # Codex parity (#181): the same capability registers the hook in the user-layer
  # ~/.codex/hooks.json (codex-settings module). Codex has an EXTRA inert stage vs
  # Claude — even a registered+present hook is skipped (current Codex shows a
  # startup warning; it was silent at #181) until a one-time
  # interactive `/hooks` trust (trust recorded in ~/.codex/config.toml
  # [hooks.state]). Report registration + body presence contents-blind and honest-
  # label the trust requirement; never read config.toml here.
  if module_active_for_profile "$profile" codex-settings; then
    codex_hook_body="$HOME/.codex/agent-tools/scripts/personal-safe-gh-hook"
    if deployed_executable "$codex_hook_body"; then
      ok "enableGitHubIsolatedReader=true; managed ~/.codex/hooks.json registers the PreToolUse hook -> safe-gh steering (fail-open, not a boundary); hook body present (Codex: inert until a one-time /hooks trust)"
    else
      warn "enableGitHubIsolatedReader=true; PreToolUse hook registered in managed ~/.codex/hooks.json but the body is absent, or not a file this user can read and execute ($codex_hook_body; agent-tools sync deploys it) — fail-open no-op until deployed (Codex also needs a one-time /hooks trust)"
    fi
  else
    warn "enableGitHubIsolatedReader=true but the codex-settings module is inactive for this profile; no managed ~/.codex/hooks.json carries the hook registration (dangling capability on the Codex side)"
  fi
elif ! report_lingering_hook enableGitHubIsolatedReader "safe-gh hook" ".claude .codex" agent-tools/scripts/personal-safe-gh-hook; then
  ok "enableGitHubIsolatedReader not active (false)"
fi
# Trust list (#119 PR3): the self trust basis only (GitHub login + numeric id;
# no collaborator entries) lives in a non-committed local file read by
# agent-tools' personal-safe-gh (env SAFE_GH_TRUST_FILE overrides the path).
# Pointer only — never read here. Its existence is reported contents-blind by the
# private-backup section (it is in backup-paths.yaml). Absent ⇒ safe-gh resolves
# self via `gh api user`; if that also fails, every author is untrusted (fail closed).
item "trust list: ~/.config/dotfiles/github-trust.local (#119; contents never read; absent ⇒ only self trusted)"

section "quality loop hooks (report-only)"
# enableQualityLoopHooks wires the two quality-loop lifecycle hooks of
# agent-tools#203 (hook plan Phase 2; dotfiles #199) in BOTH AI homes, with the
# same registration=dotfiles / body=agent-tools split as the safe-gh hook above:
# PostToolUse (Edit|Write) -> personal-fast-edit-check (steering, never blocks)
# and Stop -> personal-changed-scope-qa (best-effort gate: blocks once per new
# dirty scope, never when stop_hook_active; bypassable). Declared checks run
# only in repos the user declares in the untracked ~/.config/agent-tools/
# checks.local.json; elsewhere changed-scope-qa is a silent no-op and
# fast-edit-check runs only its built-in .rb / .sh syntax checks (agent-tools
# #814; contract: agent-tools docs/quality-loop-hooks.md). Report
# registration + body presence contents-blind; the checks file names commands
# the hooks will RUN, so doctor reports only whether it is absent, a regular
# file, something else (a directory, a dangling or looping symlink) or cannot
# be checked (a parent cannot be searched) — the last two the hooks treat as
# a config error that stops every check — and never reads it.
quality_hooks_bodies=(personal-fast-edit-check personal-changed-scope-qa)
if [[ "$(capability_value "$profile" enableQualityLoopHooks)" == "true" ]]; then
  for quality_hooks_home in .claude .codex; do
    case "$quality_hooks_home" in
      .claude)
        quality_hooks_module=claude-settings
        quality_hooks_target="managed ~/.claude/settings.json"
        quality_hooks_note=""
        ;;
      .codex)
        quality_hooks_module=codex-settings
        quality_hooks_target="managed ~/.codex/hooks.json"
        # The #199-era caveat (codex-cli 0.145.0: apply_patch carries no
        # file_path, so the edit check never ran on Codex) was lifted by
        # agent-tools#232: the body now reads apply_patch's tool_input.command.
        # Only the trust requirement is left to disclose.
        quality_hooks_note=" (Codex: inert until a one-time /hooks trust)"
        ;;
    esac
    if module_active_for_profile "$profile" "$quality_hooks_module"; then
      quality_hooks_deploy_dir="$HOME/$quality_hooks_home/agent-tools/scripts"
      quality_hooks_missing=()
      for quality_hooks_body in "${quality_hooks_bodies[@]}"; do
        deployed_executable "$quality_hooks_deploy_dir/$quality_hooks_body" || quality_hooks_missing+=("$quality_hooks_body")
      done
      if [[ "${#quality_hooks_missing[@]}" -eq 0 ]]; then
        ok "enableQualityLoopHooks=true; $quality_hooks_target registers PostToolUse(Edit|Write) -> fast-edit-check and Stop -> changed-scope-qa (best-effort, not a boundary); both bodies present$quality_hooks_note"
      else
        warn "enableQualityLoopHooks=true; $quality_hooks_target registers the quality-loop hooks but a body is absent, or not a file this user can read and execute: ${quality_hooks_missing[*]} (in $quality_hooks_deploy_dir; agent-tools sync deploys them) — fail-open no-op until deployed$quality_hooks_note"
      fi
    else
      warn "enableQualityLoopHooks=true but the $quality_hooks_module module is inactive for this profile; no $quality_hooks_target carries the hook registration (dangling capability)"
    fi
  done
  # The hooks treat the checks file as absent only on ENOENT; `-f` / `-e`
  # alone would also read a parent that cannot be searched as absence, so
  # the dir is classified first with the same helpers as the Claude project
  # settings (#655).
  quality_hooks_checks_state="$(claude_settings_dir_state "$HOME/.config/agent-tools")"
  [[ "$quality_hooks_checks_state" == open ]] \
    && quality_hooks_checks_state="$(claude_settings_file_state "$HOME/.config/agent-tools/checks.local.json")"
  case "$quality_hooks_checks_state" in
    file)
      item "check declarations: ~/.config/agent-tools/checks.local.json present (contents never read; declared checks run only in the repos declared there, fast-edit-check's built-in .rb / .sh syntax checks run unless the file sets \"default_edit_checks\": false, and a file the hooks cannot read or parse stops every check; agent-tools docs/quality-loop-hooks.md)"
      ;;
    other)
      warn "check declarations: ~/.config/agent-tools/checks.local.json is not a regular file (a directory, a dangling or looping symlink) — fast-edit-check reports a config error and runs no checks, built-in ones included, and changed-scope-qa does nothing (agent-tools docs/quality-loop-hooks.md)"
      ;;
    absent)
      item "check declarations: ~/.config/agent-tools/checks.local.json absent — changed-scope-qa is a silent no-op in every repo, and fast-edit-check runs only its built-in .rb / .sh syntax checks (never executing the file) on files edited inside a git repo (declared checks are per-repo opt-in; agent-tools docs/quality-loop-hooks.md)"
      ;;
    *)
      warn "check declarations: ~/.config/agent-tools/checks.local.json could not be checked (~/.config/agent-tools or a parent cannot be searched, is not a directory, or is a symlink loop) — the hooks treat that as a config error: fast-edit-check runs no checks, built-in ones included, and changed-scope-qa does nothing (agent-tools docs/quality-loop-hooks.md)"
      ;;
  esac
  item "best-effort: fast-edit-check never blocks; changed-scope-qa blocks once per new dirty scope and is bypassable (hook disabled, stop_hook_active) — not an enforcement boundary"
# Off: a lingering registration would keep running the user-declared checks.
elif ! report_lingering_hook enableQualityLoopHooks "quality-loop hook" ".claude .codex" \
  agent-tools/scripts/personal-fast-edit-check agent-tools/scripts/personal-changed-scope-qa; then
  ok "quality loop hooks not wired (enableQualityLoopHooks=false)"
fi

section "herdr integration (report-only)"
# enableHerdrIntegration (#225, agent-tools#252 hand-off) registers herdr's
# SessionStart integration hook in BOTH AI homes so an agent started inside a
# herdr pane reports its session id to herdr (native session restore). Same
# registration=dotfiles split as the hooks above, with the body owned by
# herdr instead of agent-tools: `herdr integration install <agent>` writes
# the versioned body and dotfiles renders exactly the entry shape that
# installer emits. The body exits 0 outside a herdr pane and a missing body
# is a non-blocking hook error (fail-open), so the registration is safe
# before the install. Body presence is checked contents-blind: the
# registration runs it as `bash '<path>' session`, so a readable regular
# file is what matters, not an exec bit. Version currency comes from `herdr
# integration status`, which only reads the body header under $HOME (no
# server, no writes — herdr v0.9.0 src/integration). It runs through
# bounded_probe (the shared deadline / no-temp-file / tree-reaping helper
# defined before the 1Password section) and its output is adopted only on
# exit 0, so doctor neither stalls nor reports a partial answer as current
# (Codex review, PR #226). Without herdr there is nothing to ask, and the
# currency is an item; a herdr that is here and gives no answer is a warn
# (#767).
herdr_status=""
herdr_unchecked_as=item
herdr_unchecked="herdr not on PATH"
if command -v herdr >/dev/null 2>&1; then
  herdr_unchecked_as=warn
  bounded_probe herdr integration status
  case "$probe_rc" in
    0)
      herdr_status="$probe_lines"
      herdr_unchecked="herdr integration status names no state that doctor knows for it"
      ;;
    "") herdr_unchecked="herdr integration status gave no answer within ${probe_deadline}s" ;;
    *) herdr_unchecked="herdr integration status exited $probe_rc" ;;
  esac
fi
# herdr_integration_state AGENT
# Print the state herdr reports for AGENT, or nothing when herdr gave no line
# for it or one with another word: what that means for the user is not known,
# so it is no reason to install again (#767).
herdr_integration_state() {
  local line
  line="$(LC_ALL=C grep -E "^$1: " <<< "$herdr_status" 2>/dev/null | head -n 1 || true)"
  [[ -n "$line" ]] || return 0
  line="${line#"$1: "}"
  line="${line%% (*}"
  case "$line" in
    current | outdated | "needs repair" | "not installed") printf '%s\n' "$line" ;;
  esac
}
# herdr_integration_home DIR
# Set the per-home facts for .claude / .codex: agent, settings module, the
# managed live file (and its bare name), herdr's body path (its per-agent
# layout) and the Codex honest-label.
herdr_integration_home() {
  case "$1" in
    .claude)
      herdr_agent=claude
      herdr_module=claude-settings
      herdr_target="managed ~/.claude/settings.json"
      herdr_body="$HOME/.claude/hooks/herdr-agent-state.sh"
      herdr_note=""
      ;;
    .codex)
      herdr_agent=codex
      herdr_module=codex-settings
      herdr_target="managed ~/.codex/hooks.json"
      herdr_body="$HOME/.codex/herdr-agent-state.sh"
      herdr_note=" (Codex: inert until a one-time /hooks trust; the installer also sets [features] hooks = true in codex-owned ~/.codex/config.toml, which dotfiles does not manage)"
      ;;
  esac
  herdr_file="${herdr_target#managed }"
}
# herdr_install_action REASON
# The re-install action of the managed branch. `herdr integration install
# codex` also rewrites the managed ~/.codex/hooks.json (2026-11-30, codex v8
# -> v10: the same hooks with the keys reordered and no final newline), so
# chezmoi diff shows drift until the managed bytes are put back. Compare
# first: only order and format go back with apply; a changed hook is herdr's
# new registration for the template (#672). The Claude installer left the
# managed settings.json as it was.
herdr_install_action() {
  if [[ "$herdr_agent" == codex ]]; then
    action "$1" \
      "\$ herdr integration install codex" \
      "\$ chezmoi diff ~/.codex/hooks.json   # the installer rewrites the managed file" \
      "\$ chezmoi apply ~/.codex/hooks.json   # only when the diff is key order / final newline; a changed hook goes into the template instead (#672)"
  else
    action "$1" "\$ herdr integration install $herdr_agent"
  fi
}
if [[ "$(capability_value "$profile" enableHerdrIntegration)" == "true" ]]; then
  for herdr_home in .claude .codex; do
    herdr_integration_home "$herdr_home"
    if module_active_for_profile "$profile" "$herdr_module"; then
      if [[ -f "$herdr_body" && -r "$herdr_body" ]]; then
        herdr_state="$(herdr_integration_state "$herdr_agent")"
        case "$herdr_state" in
          current)
            ok "enableHerdrIntegration=true; $herdr_target registers SessionStart -> herdr-agent-state.sh session; body present and current per herdr integration status$herdr_note"
            ;;
          "")
            "$herdr_unchecked_as" "enableHerdrIntegration=true; $herdr_target registers SessionStart -> herdr-agent-state.sh session; body present (version currency not checked: $herdr_unchecked)$herdr_note"
            ;;
          *)
            herdr_install_action "enableHerdrIntegration=true; $herdr_target registers the SessionStart hook and the body is present, but herdr integration status reports it '$herdr_state' — re-run: herdr integration install $herdr_agent$herdr_note"
            ;;
        esac
      else
        herdr_install_action "enableHerdrIntegration=true; $herdr_target registers the SessionStart hook but the body is absent or unreadable ($herdr_body; run: herdr integration install $herdr_agent) — fail-open no-op until installed$herdr_note"
      fi
    else
      warn "enableHerdrIntegration=true but the $herdr_module module is inactive for this profile; no $herdr_target carries the hook registration (dangling capability)"
    fi
  done
  item "scope: the hook reports the agent session id to the herdr server only from inside a herdr pane (HERDR_ENV / HERDR_SOCKET_PATH / HERDR_PANE_ID set) and exits 0 elsewhere — session restore only, not a boundary; agent state stays screen-detected"
else
  item "herdr integration not wired by dotfiles (enableHerdrIntegration=false; declared state — live registrations are not probed here)"
  # Ownership of the live file differs per home: where the settings module is
  # active the file is managed, so a registration added by herdr's installer
  # is drift that the next apply removes (the managed-drift section reports
  # it); where it is inactive the file is unmanaged and both registration and
  # body are left to `herdr integration install` (a work machine). Show
  # herdr's own per-agent view either way, contents-blind.
  # Where dotfiles does not manage the file (a work machine) the installer is
  # the whole story, so "not installed" or "outdated" there is the one thing
  # a fresh machine would otherwise never be told (#227): report it as an
  # action naming the command. Where the file IS managed the capability is
  # simply off by choice, so herdr's view stays informational.
  for herdr_home in .claude .codex; do
    herdr_integration_home "$herdr_home"
    herdr_state="$(herdr_integration_state "$herdr_agent")"
    if [[ -z "$herdr_state" ]]; then
      [[ "$herdr_unchecked_as" != warn ]] \
        || warn "herdr's own view: $herdr_agent integration not checked: $herdr_unchecked"
      continue
    fi
    if module_active_for_profile "$profile" "$herdr_module"; then
      item "herdr's own view: $herdr_agent integration $herdr_state — $herdr_target carries no registration while the capability is false; one added by herdr integration install is drift that the next apply removes"
    elif [[ "$herdr_state" == "current" ]]; then
      item "herdr's own view: $herdr_agent integration current — $herdr_file is unmanaged for this profile, so registration and body are both left to herdr integration install"
    else
      action "herdr integration for $herdr_agent is $herdr_state — $herdr_file is unmanaged for this profile, so herdr integration install owns both the registration and the body here (dotfiles does nothing on this profile)$herdr_note" \
        "\$ herdr integration install $herdr_agent"
    fi
  done
  if ! command -v herdr >/dev/null 2>&1; then
    item "herdr not on PATH: no integration to check"
  fi
fi
# OpenCode (#263): herdr's installer drops its own plugin into OpenCode's
# global plugins dir (placing the file IS the registration), so dotfiles has
# no registration to render and enableHerdrIntegration does not reach it.
# Shown as herdr's view only, where OpenCode is installed; installing it is
# the user's call (session restore for OpenCode started in herdr panes).
if command -v opencode >/dev/null 2>&1; then
  opencode_herdr_state="$(herdr_integration_state opencode)"
  if [[ -n "$opencode_herdr_state" ]]; then
    item "herdr's own view: opencode integration $opencode_herdr_state (~/.config/opencode/plugins/herdr-agent-state.js is placed by herdr integration install opencode and not managed by dotfiles; install it if you run OpenCode in herdr panes)"
  elif [[ "$herdr_unchecked_as" == warn ]]; then
    warn "herdr's own view: opencode integration not checked: $herdr_unchecked"
  fi
fi

section "Claude Code settings in effect (report-only)"
# Two switches make the ok lines of the sections above untrue without any
# drift of the managed file (#766): disableAllHooks in it stops every hook
# (the modify script keeps a top-level key it does not know, #360), and
# CLAUDE_CONFIG_DIR makes Claude Code read another directory. Only that one
# key is read from the file. The variable is seen only when it is set in the
# shell doctor runs in. On work, where a person keeps the file, they matter
# only to the Bridge One hook the capability expects there (#512).
# It comes after every section that reports a hook registration to remove:
# while the key is there none of those hooks runs, and deleting it first would
# start one that is meant to be off (Bridge One's can answer an approval;
# Codex review, PR #775). The next actions keep this order.
if module_active_for_profile "$profile" claude-settings \
  || [[ "$(capability_value "$profile" enableBridgeOneHook)" == "true" ]]; then
  claude_live="$HOME/.claude/settings.json"
  if [[ -n "$claude_config_elsewhere" ]]; then
    warn "CLAUDE_CONFIG_DIR is $claude_config_elsewhere in this shell: Claude Code started from here reads its settings there, so the deny rules and hooks the sections above report in ~/.claude/settings.json do not bind it (docs/local-overrides.md)"
  fi
  case "$(claude_hooks_switch_state "$claude_live")" in
    on) ok "no disableAllHooks in ~/.claude/settings.json: the hooks registered there are not turned off by it" ;;
    off)
      action "disableAllHooks is set in $claude_live, so no hook registered there runs" \
        "first do every step above about a hook in the file, then read the hooks that are left: without the key, each of them starts to run" \
        "then edit $(shell_quote_safe "$claude_live") and delete disableAllHooks, keeping the rest of the file"
      ;;
    absent) item "no ~/.claude/settings.json yet: no hook is registered there" ;;
    *) warn "whether $claude_live sets disableAllHooks, which stops every hook, is not checked: jq is not there, the file could not be read as JSON, or the key is neither true nor false" ;;
  esac
else
  item "Claude Code settings.json not managed for this profile (claude-settings module inactive): disableAllHooks and CLAUDE_CONFIG_DIR are not checked"
fi

section "herdr config (report-only)"
# herdr-config module (#261): the managed ~/.config/herdr/config.toml carries
# the UI preferences and the built-in notification delivery ([ui.toast]
# delivery; herdr's own default is off) that agent-tools' herdr operations
# count on to hear about a finished worker. herdr reads exactly one file:
# HERDR_CONFIG_PATH if SET (even empty: then none, all defaults), else
# $XDG_CONFIG_HOME/herdr/config.toml if SET (even empty: then herdr/config.toml
# relative to herdr's cwd), else this one
# (measured, herdr 0.9.0) — so a variable in this environment can leave the
# managed file unread. The redirect is judged on its own, BEFORE presence: a
# missing managed file under a redirect does not mean "all defaults" (the
# other file may set delivery), and restoring it alone does not bring it
# into effect (Codex review, PR #273). Same file means the same spelling
# (trailing slashes of XDG_CONFIG_HOME dropped) or, when both exist, -ef.
# Validity comes from herdr itself: on a parse error (a value a newer herdr
# no longer accepts) it silently runs on ALL defaults, and `herdr config
# check` exits non-zero for that and for unknown keys (measured: it reads
# the file and writes nothing). It runs through bounded_probe, so an absent
# or hung herdr is "not checked"; its output is not shown (contents-blind).
# Drift of the managed file is the managed drift section's job. The rest of
# ~/.config/herdr (session.json, logs, sockets) is herdr's runtime state
# and never managed.
herdr_config="$HOME/.config/herdr/config.toml"
if module_active_for_profile "$profile" herdr-config; then
  if [[ -n "${HERDR_CONFIG_PATH+set}" ]]; then
    herdr_config_read="$HERDR_CONFIG_PATH"
  elif [[ -n "${XDG_CONFIG_HOME+set}" ]]; then
    if [[ -z "$XDG_CONFIG_HOME" ]]; then
      # Empty: herdr joins onto it, i.e. a path relative to its cwd (measured).
      herdr_config_read="herdr/config.toml"
    else
      herdr_xdg="$XDG_CONFIG_HOME"
      while [[ "$herdr_xdg" == */ ]]; do herdr_xdg="${herdr_xdg%/}"; done
      herdr_config_read="$herdr_xdg/herdr/config.toml"
    fi
  else
    herdr_config_read="$herdr_config"
  fi
  if [[ "$herdr_config_read" == "$herdr_config" || "$herdr_config_read" -ef "$herdr_config" ]]; then
    herdr_config_redirected=0
  else
    herdr_config_redirected=1
    warn "herdr config: HERDR_CONFIG_PATH or XDG_CONFIG_HOME in this environment points herdr at '$herdr_config_read', not the managed $herdr_config — the managed settings (including [ui.toast] delivery) are not in effect for a herdr started from here"
  fi
  if [[ ! -f "$herdr_config" ]]; then
    if [[ "$herdr_config_redirected" -eq 0 ]]; then
      herdr_config_missing_effect="herdr runs on its built-in defaults, so agent state changes raise no OS notification ([ui.toast] delivery defaults to off)"
    else
      herdr_config_missing_effect="restoring it takes effect only once the redirect above is gone"
    fi
    action "herdr config missing: $herdr_config (herdr-config module) — $herdr_config_missing_effect" \
      "$(chezmoi_apply_step "$herdr_config")"
  elif [[ "$herdr_config_redirected" -eq 1 ]]; then
    # herdr config check would validate the other file, not the managed one.
    item "herdr config: managed $herdr_config present (validity not checked: herdr reads another file here)"
  elif ! command -v herdr >/dev/null 2>&1; then
    item "herdr config: managed $herdr_config present (validity not checked: herdr not on PATH)"
  else
    bounded_probe herdr config check
    case "$probe_rc" in
      0)
        ok "herdr config: managed $herdr_config present and accepted by herdr config check"
        ;;
      "")
        warn "herdr config: managed $herdr_config present, but its validity is not checked: herdr config check gave no answer within ${probe_deadline}s"
        ;;
      *)
        action "herdr config: herdr config check did not pass for the managed $herdr_config (exit $probe_rc) — on a parse error herdr runs on ALL defaults, so agent state changes raise no OS notification; read its diagnostics, then fix the managed file" \
          "\$ herdr config check"
        ;;
    esac
  fi
else
  item "herdr config not managed (herdr-config module inactive for profile $profile)"
fi

section "otel backend (report-only)"
# otel-backend module (#514, #517): the managed files under
# ~/.config/otel-lgtm define the local OpenTelemetry backend (grafana/
# otel-lgtm pinned by version and digest, its three ports on 127.0.0.1
# only) that receives the telemetry of the AI agents on this machine, keeps
# a raw copy of its logs and metrics under
# ~/.local/share/otel-lgtm/archive on the host, and
# serves an agent dashboard. Apply only places the files: starting Colima,
# registering it as a login service and starting the container are explicit
# manual steps (docs/otel-backend.md), so a present file says nothing about
# a working backend. With the compose file present this section therefore
# also reads the runtime state — is the docker daemon (Colima) reachable,
# is the container running, on the image the definition pins, with the
# environment the definition sets (#527) and every published port on
# 127.0.0.1, in a VM that mounts exactly the two host
# directories the binds need (the config directory read-only, the archive
# writable), with room left on its docker disk (#748) — whether Colima is registered as a login service, and the
# archive directory on the host. A configuration file changed after the
# container started is not in use yet (#817). Whether a Colima VM still forwards its DNS
# port 53 to the host (the module's Lima override not yet read, #676) is
# read with or without the definition. It only reads: `docker ps` / `docker
# inspect` / `colima ssh -- mount` / `colima ssh -- df` / `lsof`, each
# through bounded_probe, so an absent, failing or hung runtime is an action or "not checked", never a
# pass, and doctor neither starts nor changes anything. Drift of the
# managed files is the managed drift section's job.
otel_compose="$HOME/.config/otel-lgtm/compose.yaml"
otel_config_dir="$HOME/.config/otel-lgtm"
otel_archive_dir="$HOME/.local/share/otel-lgtm/archive"
otel_container="otel-lgtm"
# The files the definition binds that the container reads only when it starts
# (the Collector's archive configuration and Grafana's dashboard provider).
# test-doctor.sh compares them with the definition's file binds.
otel_config_files=(otelcol/archive.yaml grafana/provisioning/agents.yaml)
otel_lima_home="$HOME/.colima/_lima"
# The steps that (re)start Colima with the two mounts the binds need. On an
# existing VM `colima start` with --mount replaces the saved mounts (and
# keeps the disk); on a new one the flags avoid Colima's defaults ($HOME
# mounted writable, ~/.ssh/config rewritten). The archive directory must
# exist and be private BEFORE the VM mounts it: the container comes back
# with the VM (restart policy) and resumes writing at once (Codex review,
# PR #521), so chmod comes before colima start.
otel_archive_private_step="\$ chmod 700 $(shell_quote_safe "${otel_archive_dir%/*}") $(shell_quote_safe "$otel_archive_dir")"
otel_colima_steps=(
  "\$ mkdir -p $(shell_quote_safe "$otel_archive_dir")"
  "$otel_archive_private_step"
  "\$ colima start --mount $(shell_quote_safe "$otel_config_dir") --mount $(shell_quote_safe "$otel_archive_dir:w") --ssh-config=false"
)
otel_up_step="\$ docker-compose -f $(shell_quote_safe "$otel_compose") up -d"
# The command stands in one item only, the last: with --force-recreate each
# run ends the container, and telemetry sent meanwhile is lost (Codex review,
# PR #825). The items before it that need it say so.
otel_up_later="then the docker-compose up of the last otel backend item below, which is needed only once"
# Without the VM those steps create it, in Colima's default size, and a disk
# only grows (#817): the first start is docs/otel-backend.md's.
otel_first_vm_step="follow the first-time steps in docs/otel-backend.md (「初回の手順」, from step 2): they create the VM with its size and its two mounts"
# Reasons for an action whose step is `docker-compose up`, emitted after
# every other otel backend action (report_otel_backend_up_actions): the
# container is (re)created from binds that need the VM's two mounts and a
# private archive directory, so the steps that fix those must come first in
# the next-actions list, which keeps the order actions are raised in (Codex
# review, PR #521).
otel_up_reasons=()
# Colima is registered as a login service (brew services) when either
# LaunchAgent name Homebrew has used over time is there.
colima_login_service_registered() {
  [[ -f "$HOME/Library/LaunchAgents/sh.brew.colima.plist" || -f "$HOME/Library/LaunchAgents/homebrew.mxcl.colima.plist" ]]
}
# report_otel_backend_dns_forward — Lima's global override (#658, a file of
# this module) keeps every Colima VM's DNS port 53 off the host, but Lima
# reads it only when a VM starts: a VM started before the file was placed
# or changed still forwards the port, and no other check here shows it
# (#676). The host's listening TCP sockets are read with lsof through
# bounded_probe (a fixed argv, no value in it) and judged by
# lima_dns_forward_state in lib-policy.sh; the VM is named from the
# instances' ha.pid files. Lima's directory has an instance (colima,
# colima-<profile>) for every VM ever created, so without one no VM can
# forward and nothing is probed; a directory that cannot be listed is "not
# checked" (lima_instance_presence). lsof reads the kernel's socket table:
# it opens no file and raised no privacy prompt (measured, 2026-12-06).
otel_lima_override="$otel_lima_home/_config/override.yaml"
# ci_autostart_job_read — ci_autostart_job is whether launchd has the CI
# runner's autostart job loaded: "loaded", "down" (no plist, or launchctl
# print exits 113: a person can take the job down for this login and the plist
# stays) or "unknown" for any other answer. The steps that restart the VM
# follow it (lima_vm_restart_steps), here and in the CI runner VM section.
ci_autostart_label="local.dotfiles.ci-runner"
ci_autostart_plist="$HOME/Library/LaunchAgents/$ci_autostart_label.plist"
ci_autostart_job=down
ci_autostart_job_read() {
  ci_autostart_job=down
  [[ -f "$ci_autostart_plist" ]] || return 0
  bounded_probe launchctl print "gui/$(id -u)/$ci_autostart_label"
  case "$probe_rc" in
    0) ci_autostart_job=loaded ;;
    113) ;;
    *) ci_autostart_job=unknown ;;
  esac
}
report_otel_backend_dns_forward() {
  local service=0 judgment rc
  case "$(lima_instance_presence "$otel_lima_home")" in
    present) ;;
    none)
      item "Lima override: no Colima VM on this host yet (no instance under $otel_lima_home), so none forwards its DNS port"
      return 0
      ;;
    *)
      warn "Lima override not checked: $otel_lima_home is not a directory this user can list, so a Colima VM forwarding its DNS port 53 cannot be ruled out"
      return 0
      ;;
  esac
  if ! command -v lsof >/dev/null 2>&1; then
    item "Lima override not checked: lsof not on PATH (macOS ships /usr/sbin/lsof)"
    return 0
  fi
  colima_login_service_registered && service=1
  bounded_probe lsof -nP -Fpcn -iTCP -sTCP:LISTEN
  rc="$probe_rc"
  judgment="$(lima_dns_forward_state "$rc" "$probe_lines")"
  # Only a VM to restart makes the job's state matter.
  [[ "$judgment" != forwarded* ]] || ci_autostart_job_read
  report_lima_dns_forward "$judgment" "$rc" "$probe_deadline" "$otel_lima_home" "$otel_lima_override" "$service" \
    "$ci_autostart_job" "$ci_autostart_plist" "gui/$(id -u)"
}
# report_otel_backend_runtime — the runtime checks, run only when the
# managed definition is present. Without docker or a daemon nothing else
# can be read, so it stops there. A missing or stopped container skips only
# the image and port checks: the VM mounts and the login service are read
# anyway, since a VM without the two mounts is exactly why a container
# cannot be created (Codex review, PR #521).
report_otel_backend_runtime() {
  local state image ports_json want_image host_ips ip published=0 beyond=0 running=0
  if ! command -v docker >/dev/null 2>&1; then
    item "otel backend runtime not checked: docker not on PATH (the software catalog section reports a missing runtime)"
    return 0
  fi
  # `docker ps`, not `docker inspect`: it tells "no such container" (exit 0,
  # no line) from "no daemon" (non-zero), where inspect exits 1 for both.
  bounded_probe docker ps -a --no-trunc --filter "name=^/${otel_container}\$" --format '{{.State}}'
  case "$probe_rc" in
    0) ;;
    "")
      warn "otel backend runtime not checked: docker ps gave no answer within ${probe_deadline}s"
      return 0
      ;;
    *)
      # A bare `colima start` is right for an existing VM (it reuses the
      # saved settings) but would create a new one with Colima's defaults;
      # the steps carry the mounts and --ssh-config=false, which on an
      # existing VM repeat what is saved. Only a directory of instances that
      # can be listed says that the default VM is not there: the CI runner's
      # VM is another instance.
      if [[ "$(lima_instance_presence "$otel_lima_home")" != unchecked && ! -d "$otel_lima_home/colima" ]]; then
        action "otel backend down: docker cannot reach its daemon (docker ps exit $probe_rc), and Colima's default VM does not exist yet — nothing receives telemetry on 127.0.0.1" \
          "$otel_first_vm_step"
        return 0
      fi
      action "otel backend down: docker cannot reach its daemon (docker ps exit $probe_rc) — Colima is not running, so nothing receives telemetry on 127.0.0.1" \
        "${otel_colima_steps[@]}"
      return 0
      ;;
  esac
  state="${probe_lines%%$'\n'*}"
  if [[ -z "$state" ]]; then
    otel_up_reasons+=("otel backend down: no container named $otel_container — nothing receives telemetry on 127.0.0.1")
  elif [[ "$state" != "running" ]]; then
    otel_up_reasons+=("otel backend down: container $otel_container is $state, not running")
  else
    running=1
    ok "otel backend: container $otel_container is running"
  fi

  # The image and the published ports, in one read, for a running container. .Config.Image is the
  # reference the container was created from (version@digest as written in
  # the definition), so comparing it to the definition tells a container
  # left on an older pin after the managed file moved on.
  if [[ "$running" -eq 0 ]]; then
    :
  elif ! bounded_probe docker inspect --format '{{.Config.Image}}{{"\n"}}{{json .NetworkSettings.Ports}}' "$otel_container" || [[ "$probe_rc" != "0" ]]; then
    warn "otel backend image and ports not checked: docker inspect gave no usable answer (exit ${probe_rc:-none within ${probe_deadline}s})"
  else
    image="${probe_lines%%$'\n'*}"
    # Everything after the image line: one JSON line is expected, and a
    # second line is not dropped but makes the bindings unreadable below.
    ports_json="${probe_lines#*$'\n'}"
    want_image="$(yq -r '.services[] | .image // ""' "$otel_compose" 2>/dev/null | head -n 1 || true)"
    if [[ -z "$want_image" ]]; then
      warn "otel backend image not checked: no image could be read from $otel_compose"
    elif [[ "$image" == "$want_image" ]]; then
      ok "otel backend: the container runs the image the definition pins"
    else
      otel_up_reasons+=("otel backend: the container runs another image than the definition pins (version or digest differs) — it was created before the managed file changed, or from another definition")
    fi
    # Every published binding must be on 127.0.0.1: Grafana answers its API
    # without a login, and Colima forwards a port published on any other
    # address to every interface of the host. An unpublished port is null
    # in the JSON and is skipped. Each binding is printed as `ip=<HostIp>`
    # so one with an empty HostIp (every interface) is a line of its own,
    # not an empty output read as "no binding". The JSON is adopted only as
    # exactly one strict JSON object (strict_json_def in lib-policy.sh; Codex
    # review, PR #521), so a line after the object is not skipped. A value of
    # the wrong type fails the extraction. Unreadable, or without jq, nothing
    # is claimed.
    if command -v jq >/dev/null 2>&1 \
      && host_ips="$(printf '%s' "$ports_json" | jq -R -s -r "$strict_json_def"'
          strict_json
          | if type == "object" then
              .[] | select(. != null) | .[] | "ip=" + (.HostIp // "")
            else
              error("not one JSON object")
            end
        ' 2>/dev/null)"; then
      while IFS= read -r ip; do
        [[ -n "$ip" ]] || continue
        published=$((published + 1))
        [[ "$ip" == "ip=127.0.0.1" ]] || beyond=1
      done <<< "$host_ips"
      if [[ "$beyond" -eq 1 ]]; then
        otel_up_reasons+=("otel backend exposed: the container publishes a port on an address other than 127.0.0.1 — Grafana answers its API without a login, and Colima forwards such a port to every interface of this host")
      elif [[ "$published" -eq 0 ]]; then
        warn "otel backend: the container publishes no port, so nothing on this host can send it telemetry"
      else
        ok "otel backend: every published port is on 127.0.0.1"
      fi
    else
      warn "otel backend ports not checked: the port bindings docker inspect printed could not be read as one strict JSON object (or jq is not on PATH)"
    fi
  fi

  # The environment of a running container (#527), in a read of its own so
  # the image / ports read above keeps its exact two-line shape.
  if [[ "$running" -eq 1 ]]; then
    report_otel_backend_env
    report_otel_backend_config_age
  fi

  # The VM must mount exactly the two host directories the binds need: the
  # config directory read-only and the archive directory writable (#517).
  # Any other host share (Colima's default is $HOME, writable) is reachable
  # by anything that can use the docker socket; the config directory
  # mounted writable would let a container rewrite the Collector config and
  # the dashboards; a missing or read-only archive keeps the raw telemetry
  # off the host (and with create_host_path false the container cannot be
  # created). Colima's saved settings cannot tell every case apart, so the
  # VM is asked. No value goes into the remote command: the mount table is
  # read whole and matched here, line by line.
  if ! command -v colima >/dev/null 2>&1; then
    item "otel backend VM mounts and disk not checked: colima not on PATH (docker reaches a daemon that is not Colima's, or the catalog is not installed)"
  else
    bounded_probe colima ssh -- mount
    case "$probe_rc" in
      0)
        report_otel_backend_mounts "$probe_lines"
        bounded_probe colima ssh -- df -Pk "$otel_docker_dir"
        report_otel_backend_disk
        ;;
      *)
        # The disk read would wait for the same ssh again.
        warn "otel backend VM mounts not checked: colima ssh gave no usable answer (exit ${probe_rc:-none within ${probe_deadline}s})"
        warn "otel backend VM disk not checked: colima ssh gave no usable answer to the read before it"
        ;;
    esac
  fi

  # The login service is the user's choice (always-on or started by hand),
  # so either state is a neutral item. Homebrew has named the LaunchAgent
  # both ways over time.
  if colima_login_service_registered; then
    item "otel backend: Colima is registered as a login service (brew services)"
  else
    item "otel backend: Colima is not registered as a login service — after a login the backend stays down until Colima is started (brew services start colima registers it)"
  fi
}
# report_otel_backend_env — every variable the definition sets must be in
# the running container's environment with the same value (#527). Compose
# passes the environment only when it creates the container, so one left
# from before the managed file changed keeps the old values, as with the
# image. Since #527 that is more than a missed setting: the archive config
# is a bind, read again at every start, and it writes zstd, which needs the
# Collector's feature gate in OTELCOL_EXTRA_ARGS. Without the gate the
# exporter writes each batch in its own length-prefixed framing, which
# `zstd -d` and a later Collector cannot read. The definition's environment
# is adopted only as a map of single-line strings with plain names, so
# each one is exactly one `NAME=value` line to look for among the lines
# docker prints (extra variables of the image are fine). Only the names
# that differ are shown, never a value.
report_otel_backend_env() {
  local want line differ="" gate_hint=""
  if ! want="$(yq -r '[.services[]][0].environment
      | (if tag != "!!map" then error("environment is not a map") else . end)
      | to_entries[]
      | (if (.key | test("^[A-Za-z_][A-Za-z0-9_]*$") | not) or (.value | tag) != "!!str" or (.value | test("\n"))
          then error("not a plain NAME: single-line string")
          else .key + "=" + .value
        end)' "$otel_compose" 2>/dev/null)" || [[ -z "$want" ]]; then
    warn "otel backend environment not checked: $otel_compose does not set its environment as a map of single-line strings"
    return 0
  fi
  if ! bounded_probe docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$otel_container" || [[ "$probe_rc" != "0" ]]; then
    warn "otel backend environment not checked: docker inspect gave no usable answer (exit ${probe_rc:-none within ${probe_deadline}s})"
    return 0
  fi
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if ! grep -Fxq -e "$line" <<< "$probe_lines"; then
      differ+="${differ:+, }${line%%=*}"
      if [[ "${line%%=*}" == "OTELCOL_EXTRA_ARGS" ]]; then
        gate_hint=" (without the definition's OTELCOL_EXTRA_ARGS the Collector writes the archive in a framing zstd -d cannot read)"
      fi
    fi
  done <<< "$want"
  if [[ -n "$differ" ]]; then
    otel_up_reasons+=("otel backend: the container's environment differs from the definition ($differ) — it was created before the managed file changed, or from another definition$gate_hint")
  else
    ok "otel backend: the container's environment matches the definition"
  fi
}
# report_otel_backend_config_age — the files of otel_config_files are read
# when the container starts, and a change of their content is no change of the
# definition, so neither `up -d` nor the reads above notice a file applied
# after the start (#817). Each is compared by its modification time, which
# chezmoi apply sets, with the container's start, in whole seconds: the start
# is of the VM's clock, so what comes first within a second cannot be told.
# chezmoi writes a regular file; a symlink there is not checked, since the
# time read would be the link's own (Codex review, PR #825). Only names and
# times are shown.
report_otel_backend_config_age() {
  local text started="" started_epoch="" name file mtime newer="" same="" unread="" iso_re
  iso_re='^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?Z$'
  if ! bounded_probe docker inspect --format '{{.State.StartedAt}}' "$otel_container" || [[ "$probe_rc" != "0" ]]; then
    warn "otel backend configuration files not checked: docker inspect gave no usable answer (exit ${probe_rc:-none within ${probe_deadline}s})"
    return 0
  fi
  # One line and nothing else: its own newline and the one before the
  # probe's status line go, and a blank line left over is no time.
  text="${probe_text%$'\n'}"
  text="${text%$'\n'}"
  if [[ "$text" =~ $iso_re ]]; then
    started="${BASH_REMATCH[1]}Z"
    started_epoch="$(utc_epoch_of "$started")"
  fi
  if [[ -z "$started_epoch" ]]; then
    warn "otel backend configuration files not checked: the container's start time could not be read"
    return 0
  fi
  for name in "${otel_config_files[@]}"; do
    file="$otel_config_dir/$name"
    mtime=""
    if [[ -f "$file" && ! -L "$file" ]]; then
      mtime="$(file_mtime "$file" 2>/dev/null)" || mtime=""
    fi
    if ! [[ "$mtime" =~ ^[0-9]+$ ]]; then
      unread+="${unread:+, }$name"
    elif [[ "$mtime" -gt "$started_epoch" ]]; then
      newer+="${newer:+, }$name"
    elif [[ "$mtime" -eq "$started_epoch" ]]; then
      same+="${same:+, }$name"
    fi
  done
  if [[ -n "$newer" ]]; then
    otel_up_step+=" --force-recreate"
    otel_up_reasons+=("otel backend: $newer changed after the container started ($started), and the container reads it only when it starts, so it still runs on the old content")
  fi
  if [[ -n "$unread" ]]; then
    warn "otel backend configuration not checked: $unread in $(display_safe "$otel_config_dir") is no regular file, or its modification time could not be read"
  fi
  if [[ -n "$same" ]]; then
    warn "otel backend configuration not checked: $same changed in the second the container started ($started), so which came first cannot be told"
  fi
  if [[ -z "$newer$unread$same" ]]; then
    ok "otel backend: the container started after its configuration files last changed"
  fi
}
# report_otel_backend_mounts MOUNT_TABLE — judge the VM's host shares
# (virtiofs / 9p / sshfs lines of `mount`, "<src> on <dir> type <fs>
# (<opts>)"): each must be the config directory read-only or the archive
# directory writable, and both must be there. A line that names one of
# those types but does not read as that shape, or whose options do not
# start with ro / rw, makes the whole table "not checked": skipping it
# could hide a third share behind the ok line (Codex review, PR #521).
# Every departure (another share, the config writable, the archive
# read-only, one of the two missing) is ONE action with the same steps:
# `colima start --mount` replaces the VM's mounts with exactly the ones
# given (measured), so stopping Colima and starting it with the two mounts
# fixes each of them, and an action puts the fix in the next-actions list
# (a warn alone would not; Codex review, PR #521).
report_otel_backend_mounts() {
  local line dir opts mode config_mode="" archive_mode="" others="" unread=0 share_re share_hint_re
  local problems="" missing=0
  share_re='^.* on (.*) type (virtiofs|9p|fuse\.sshfs) \(([^)]*)\)$'
  share_hint_re=' type (virtiofs|9p|fuse\.sshfs)( |$)'
  while IFS= read -r line; do
    [[ "$line" =~ $share_hint_re ]] || continue
    if ! [[ "$line" =~ $share_re ]]; then
      unread=$((unread + 1))
      continue
    fi
    dir="${BASH_REMATCH[1]}"
    opts="${BASH_REMATCH[3]}"
    mode="${opts%%,*}"
    if [[ "$mode" != "ro" && "$mode" != "rw" ]]; then
      unread=$((unread + 1))
      continue
    fi
    case "$dir" in
      "$otel_config_dir") config_mode="$mode" ;;
      "$otel_archive_dir") archive_mode="$mode" ;;
      *) others+="${others:+, }$dir" ;;
    esac
  done <<< "$1"
  if [[ "$unread" -gt 0 ]]; then
    warn "otel backend VM mounts not checked: $unread host share line(s) of the VM's mount table could not be read"
    return 0
  fi
  if [[ -n "$others" ]]; then
    problems+="${problems:+; }it also mounts $others, which a container can reach through the docker socket"
  fi
  if [[ "$config_mode" == "rw" ]]; then
    problems+="${problems:+; }$otel_config_dir is writable, so a container could rewrite the Collector config and the dashboards"
  fi
  if [[ "$archive_mode" == "ro" ]]; then
    problems+="${problems:+; }$otel_archive_dir is read-only, so the Collector cannot write the raw telemetry"
  fi
  if [[ -z "$config_mode" ]]; then
    problems+="${problems:+; }$otel_config_dir is not mounted"
    missing=1
  fi
  if [[ -z "$archive_mode" ]]; then
    problems+="${problems:+; }$otel_archive_dir is not mounted"
    missing=1
  fi
  if [[ -n "$problems" ]]; then
    if [[ "$missing" -eq 1 ]]; then
      problems+=" — the container cannot be created from the definition (its binds need both), and the raw telemetry is not kept on the host"
    fi
    action "otel backend: the Colima VM's host shares are not the two the definition needs: $problems" \
      "\$ colima stop" "${otel_colima_steps[@]}"
  else
    ok "otel backend: the Colima VM mounts only $otel_config_dir (read-only) and $otel_archive_dir (writable)"
  fi
}
# report_otel_backend_disk — how full the VM's docker disk is (#748), from
# the probe just made: the POSIX `df -Pk` table, a header and one line. The
# disk holds the backend's volume and the images of every project that uses
# this VM; when it is full, Loki, Tempo and Prometheus stop recording and the
# other projects' docker work fails. An answer of another shape is "not
# checked". The steps only show what takes the room and offer docker's own
# prune of untagged images, which asks first; which images to give up is the
# user's choice. They name the docker context of the VM that was read: the
# current one can be another VM's (colima-ci) (Codex review, PR #750).
otel_docker_dir="/var/lib/docker"
report_otel_backend_disk() {
  local header row more used_pct free_kb free header_re row_re
  if [[ "$probe_rc" != "0" ]]; then
    warn "otel backend VM disk not checked: colima ssh gave no usable answer (exit ${probe_rc:-none within ${probe_deadline}s})"
    return 0
  fi
  # Line by line, with the header's unit and columns: the numbers mean
  # nothing without them.
  header_re='^Filesystem +1024-blocks +Used +Available +Capacity +Mounted on$'
  row_re='^[^ ]+ +[0-9]+ +[0-9]+ +([0-9]{1,15}) +([0-9]{1,3})% +/[^ ]*$'
  { IFS= read -r header; IFS= read -r row; IFS= read -r more; } <<< "${probe_lines%$'\n'}" || :
  if ! [[ "$header" =~ $header_re && -z "$more" && "$row" =~ $row_re ]]; then
    warn "otel backend VM disk not checked: df in the VM did not print one line for $otel_docker_dir"
    return 0
  fi
  free_kb=$((10#${BASH_REMATCH[1]}))
  used_pct=$((10#${BASH_REMATCH[2]}))
  free="$((free_kb / 1048576)).$((free_kb % 1048576 * 10 / 1048576)) GiB free"
  if [[ "$used_pct" -ge 95 ]]; then
    action "otel backend: the VM's docker disk is $used_pct% full ($free) — once it is full the backend records nothing and other projects' docker work in this VM fails (docs/otel-backend.md)" \
      "\$ docker --context colima system df   # what takes the room" \
      "\$ docker --context colima image prune   # removes untagged, unused images; asks first"
  elif [[ "$used_pct" -ge 85 ]]; then
    warn "otel backend: the VM's docker disk is $used_pct% full ($free) — docker --context colima system df shows what takes the room"
  else
    ok "otel backend: the VM's docker disk is $used_pct% full ($free)"
  fi
}
# report_otel_backend_archive — the raw telemetry kept on the host for
# re-ingesting into another backend later: the directory must exist (the
# VM mounts it) and be private (it holds what Loki holds: tool output
# excerpts, account attributes). Its size and newest write are shown so a
# stalled archive is visible. A directory that cannot be listed, or a size
# or time that cannot be read, is "not checked" rather than a number or
# "no file yet" (Codex review, PR #521). Since #527 the Collector writes
# zstd (*.jsonl.zst, rotated *.jsonl-*.zst); the uncompressed *.jsonl of
# before, and their gzip
# copies (*.jsonl.gz, the step docs/otel-backend.md gives), are counted
# apart: the Collector's rotation does not match their names, so nothing
# deletes them by age. So are the zstd files of traces (traces.jsonl.zst,
# traces.jsonl-*.zst): since #831 the Collector archives no traces, and
# only the exporter that wrote them deleted the rotated ones by age. Of
# each zstd file only the first 4 bytes are read
# (Codex review, PR #529): a Collector without the
# exporter.file.nativeCompression gate length-prefixes every compressed
# batch, so a file it started begins with a length, not the zstd frame
# magic, and stays unreadable by `zstd -d` even after the container is
# recreated with the gate (the environment check then matches again).
# Such files are named in an action whose steps stop the container, move
# them aside and start it, so the Collector begins a new file (of logs or
# metrics; it writes no traces since #831). A file
# shorter than 4 bytes (just created) is not judged. Report-only; nothing
# else is read from the files.
report_otel_backend_archive() {
  local files=0 legacy=0 traces=0 kb="" du_out="" newest="" newest_at="" kept="" f mode head4 unread=0
  local framed=() framed_steps=() name
  if [[ ! -d "$otel_archive_dir" ]]; then
    action "otel backend archive directory missing: $otel_archive_dir — the Colima VM cannot mount it, so the container cannot be created and the raw telemetry is not kept" \
      "\$ mkdir -p $(shell_quote_safe "$otel_archive_dir")" \
      "$otel_archive_private_step"
    return 0
  fi
  mode="$(file_mode "$otel_archive_dir" 2>/dev/null || true)"
  if [[ "$mode" != "700" ]]; then
    action "otel backend archive directory is not private (mode ${mode:-unknown}): $otel_archive_dir holds the raw telemetry (tool output excerpts, account attributes)" \
      "$otel_archive_private_step"
  fi
  if [[ ! -r "$otel_archive_dir" || ! -x "$otel_archive_dir" ]]; then
    warn "otel backend archive not checked: $otel_archive_dir cannot be listed by this user"
    return 0
  fi
  # The zstd files are the one being written (<signal>.jsonl.zst) and the
  # rotated ones (<signal>.jsonl-<time>-size.zst: the rotation puts the time
  # before the last extension); another *.zst is not counted. The three
  # globs end differently, so no file is listed twice.
  for f in "$otel_archive_dir"/*.zst "$otel_archive_dir"/*.jsonl "$otel_archive_dir"/*.jsonl.gz; do
    [[ -f "$f" ]] || continue
    case "${f##*/}" in
      *.jsonl.zst | *.jsonl-*.zst)
        # Nothing read from a file that is not empty means it could not be
        # read (permissions, a failing head / od).
        head4="$(head -c 4 "$f" 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')" || head4=""
        if [[ "${#head4}" -eq 8 && "$head4" != "28b52ffd" ]]; then
          framed+=("$f")
        elif [[ -z "$head4" && -s "$f" ]]; then
          unread=$((unread + 1))
        fi
        case "${f##*/}" in
          traces.jsonl*) traces=$((traces + 1)) ;;
        esac
        ;;
      *.zst) continue ;;
      *) legacy=$((legacy + 1)) ;;
    esac
    files=$((files + 1))
    if [[ -z "$newest" || "$f" -nt "$newest" ]]; then
      newest="$f"
    fi
  done
  if [[ "${#framed[@]}" -gt 0 ]]; then
    name=""
    framed_steps=("\$ docker-compose -f $(shell_quote_safe "$otel_compose") stop" "\$ mkdir -p $(shell_quote_safe "$otel_archive_dir/unreadable")")
    for f in "${framed[@]}"; do
      name+="${name:+, }$(display_safe "${f##*/}")"
      framed_steps+=("\$ mv -i $(shell_quote_safe "$f") $(shell_quote_safe "$otel_archive_dir/unreadable/")")
    done
    if [[ "${#otel_up_reasons[@]}" -gt 0 ]]; then
      framed_steps+=("$otel_up_later")
    else
      framed_steps+=("$otel_up_step")
    fi
    action "otel backend archive: ${#framed[@]} zstd file(s) do not start with the zstd frame magic, so zstd -d cannot read them back (written by a Collector without the exporter.file.nativeCompression gate?): $name — stop the container, move them aside (kept for a hand-made recovery), then start it; the Collector begins new files for logs and metrics (it archives no traces since #831)" \
      "${framed_steps[@]}"
  fi
  if [[ "$unread" -gt 0 ]]; then
    warn "otel backend archive: the first bytes of $unread zstd file(s) could not be read, so whether zstd -d can read them back is not checked"
  fi
  if [[ "$legacy" -gt 0 ]]; then
    kept="$legacy of them from before #527, uncompressed or gzip"
  fi
  if [[ "$traces" -gt 0 ]]; then
    kept+="${kept:+, and }$traces of them zstd files of traces from before #831"
  fi
  if [[ -n "$kept" ]]; then
    kept=" ($kept, which the Collector does not delete by age)"
  fi
  if [[ "$files" -eq 0 ]]; then
    item "otel backend archive: no file yet in $otel_archive_dir (the Collector writes one for logs and one for metrics when telemetry arrives)"
    return 0
  fi
  if du_out="$(du -sk "$otel_archive_dir" 2>/dev/null)" && [[ "${du_out%%[[:space:]]*}" =~ ^[0-9]+$ ]]; then
    kb="${du_out%%[[:space:]]*} KB"
  else
    kb="size not checked (du failed)"
  fi
  newest_at="$(date -r "$newest" '+%Y-%m-%d %H:%M' 2>/dev/null)" || newest_at="not checked (date -r failed)"
  item "otel backend archive: $files file(s)$kept, $kb in $otel_archive_dir, newest written $newest_at"
}
# report_otel_backend_up_actions — the actions whose step is `docker-compose
# up`, last (see otel_up_reasons), with the command in the last of them.
report_otel_backend_up_actions() {
  local reason left="${#otel_up_reasons[@]}"
  for reason in ${otel_up_reasons[@]+"${otel_up_reasons[@]}"}; do
    left=$((left - 1))
    if [[ "$left" -gt 0 ]]; then
      action "$reason" "$otel_up_later"
    else
      action "$reason" "$otel_up_step"
    fi
  done
}
if module_active_for_profile "$profile" otel-backend; then
  if [[ -f "$otel_compose" ]]; then
    ok "otel backend: managed $otel_compose present"
    report_otel_backend_runtime
    # Before the archive and the compose-up actions: the VM's restart comes
    # ahead of `docker-compose up` in the next actions.
    report_otel_backend_dns_forward
    report_otel_backend_archive
    report_otel_backend_up_actions
  else
    action "otel backend definition missing: $otel_compose (otel-backend module) — the container cannot be created or updated from the pinned definition (a container already running keeps running)" \
      "$(chezmoi_apply_step "${otel_compose%/*}")"
    # A VM (the CI runner's among them) can forward the port without the
    # definition.
    report_otel_backend_dns_forward
  fi
else
  ok "otel backend not managed (otel-backend module inactive for profile $profile)"
fi

section "CI runner VM (report-only)"
# ci-runner-vm module (#656): the managed ~/.colima/ci/colima.yaml defines
# the Colima profile `ci`, the VM in which agent-tools' personal-ci-runner
# runs the CI jobs of private repos (docker context colima-ci), apart from
# the otel backend's VM. Apply only places the file; a person starts the VM
# (`colima start --profile ci --save-config=false`, docs/ci-runner-vm.md).
# Measured on Colima 0.10.3, a VM can come up without what the file sets:
# a failing provision script (the guard) does not stop the start, and a
# start from other settings (`mounts: []`, Colima's default) shares $HOME
# writable. A present file therefore says nothing about a guarded VM, so
# with the file present this section also reads the runtime state: the
# profile's state (`colima list --json`) and, for a running VM, its host
# shares (`colima ssh --profile ci -- mount`), its default route and the
# guard's nftables table (`... ip -4 route show default`, `... sudo -n nft
# list table inet dotfiles_ci_guard`), whether it resolves names (`... sh -c`
# with two `getent` lookups, #710), and who may set its clock (`... systemctl
# show` for Lima's guest agent and timesyncd, #828). Each read goes through
# bounded_probe with a fixed argv, and doctor neither starts nor changes
# anything. No value of the file or the VM is printed (no address, no
# share path). Drift of the managed file — a start without
# --save-config=false rewrites it in Colima's layout — is the managed drift
# section's job. The login service comes with the autostart (#656 part 2,
# after agent-tools#803 PR 2).
ci_vm_profile="ci"
ci_vm_config="$HOME/.colima/ci/colima.yaml"
ci_vm_table="dotfiles_ci_guard"
# Stop, put the managed file back, start from it: each start applies the
# file's mounts (measured: a VM started from another share list keeps none
# after a start from `mounts: null`) and runs the provision scripts again.
# ci_vm_restart_action REASON — record REASON as an action with those steps.
# The autostart's wrapper is applied with the VM's file: the new file must
# not meet an old wrapper, now or at the next login. What the steps do with
# the autostart job (the next section) follows its state
# (ci_autostart_job_read, lima_vm_restart_steps): while it is loaded, launchd
# would also start the VM from the old file between the stop and the apply.
ci_autostart_wrapper="$HOME/.config/dotfiles/ci-runner-autostart"
ci_vm_restart_action() {
  local reason="$1" step steps=() targets=("$ci_vm_config")
  if module_active_for_profile "$profile" ci-runner-autostart; then
    targets+=("$ci_autostart_wrapper")
  fi
  ci_autostart_job_read
  reason+="$(lima_vm_restart_note "colima-$ci_vm_profile" "$ci_autostart_job")"
  while IFS= read -r step; do
    steps+=("$step")
    if [[ "$step" == "\$ colima stop --profile $ci_vm_profile" ]]; then
      steps+=("$(chezmoi_apply_step "${targets[@]}")")
    fi
  done < <(lima_vm_restart_steps "colima-$ci_vm_profile" 0 "$ci_autostart_job" "$ci_autostart_plist" "gui/$(id -u)")
  action "$reason" "${steps[@]}"
}
# report_ci_vm_runtime — the profile's state, then the running VM's checks.
# `colima list --json` prints one JSON object per profile; a profile that
# was never started has no line. An answer that is not that shape is "not
# checked", never "not created".
report_ci_vm_runtime() {
  local state
  if ! command -v colima >/dev/null 2>&1; then
    item "CI runner VM not checked: colima not on PATH (the software catalog section reports a missing runtime)"
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1; then
    item "CI runner VM not checked: jq not on PATH (macOS ships /usr/bin/jq)"
    return 0
  fi
  bounded_probe colima list --json
  case "$probe_rc" in
    0) ;;
    "")
      warn "CI runner VM not checked: colima list gave no answer within ${probe_deadline}s"
      return 0
      ;;
    *)
      warn "CI runner VM not checked: colima list failed (exit $probe_rc)"
      return 0
      ;;
  esac
  if ! state="$(printf '%s\n' "$probe_lines" | jq -r --arg name "$ci_vm_profile" '
        if type == "object" and (.name | type) == "string" and (.status | type) == "string" then
          select(.name == $name) | .status
        else
          error("not a profile")
        end' 2>/dev/null)" \
    || [[ "$state" == *$'\n'* ]]; then
    warn "CI runner VM not checked: colima list did not print one JSON object per profile"
    return 0
  fi
  case "$state" in
    "")
      item "CI runner VM not created: no Colima profile $ci_vm_profile yet (a person creates it from the managed file: colima start --profile $ci_vm_profile --save-config=false)"
      ;;
    Running)
      ok "CI runner VM: profile $ci_vm_profile is running"
      report_ci_vm_shares
      report_ci_vm_guard
      report_ci_vm_dns
      report_ci_vm_clock
      ;;
    Stopped)
      item "CI runner VM: profile $ci_vm_profile is stopped (its host shares, guard, DNS and clock are checked while it runs)"
      ;;
    *)
      warn "CI runner VM: profile $ci_vm_profile is $(display_safe "$state"), neither running nor stopped (host shares, guard, DNS and clock not checked)"
      ;;
  esac
}
# report_ci_vm_shares — the VM must share no host directory (`mounts:
# null`). Any virtiofs / 9p / sshfs line of the mount table counts as a
# share, whatever its shape, so an odd line cannot pass for "none":
# anything that can use the VM's docker can bind a share into a container.
# "None" needs a mount table to stand on: an answer without the root
# filesystem's line (empty, or not a mount table) is "not checked", never
# "no share" (Codex review, PR #659).
report_ci_vm_shares() {
  local line shares=0 root=0 share_hint_re root_re
  share_hint_re=' type (virtiofs|9p|fuse\.sshfs)( |$)'
  root_re='^[^ ]+ on / type [^ ]+ \('
  bounded_probe colima ssh --profile "$ci_vm_profile" -- mount
  if [[ "$probe_rc" != "0" ]]; then
    warn "CI runner VM host shares not checked: colima ssh gave no usable answer (exit ${probe_rc:-none within ${probe_deadline}s})"
    return 0
  fi
  while IFS= read -r line; do
    [[ "$line" =~ $share_hint_re ]] && shares=$((shares + 1))
    [[ "$line" =~ $root_re ]] && root=1
  done <<< "$probe_lines"
  if [[ "$shares" -eq 0 && "$root" -eq 0 ]]; then
    warn "CI runner VM host shares not checked: colima ssh -- mount printed no mount table (no line for the root filesystem)"
    return 0
  fi
  if [[ "$shares" -gt 0 ]]; then
    ci_vm_restart_action "CI runner VM shares $shares host director$([[ "$shares" -eq 1 ]] && echo y || echo ies) with the VM — anything that can use the VM's docker (the CI runner) can bind them into a container; the managed file shares none (mounts: null), so the VM runs on other settings"
  else
    ok "CI runner VM: no host directory is shared with the VM"
  fi
}
# report_ci_vm_guard — the guard's table must be in the VM exactly as the
# managed provision script writes it, with the drop on the VM's current
# one default gateway (lima maps it to the host's loopback; the file's
# gatewayAddress and the script's address must stay equal). The table is
# compared line by line after trimming: an extra rule (an accept before the
# drop) or another address is a departure. A missing table is an action,
# since Colima starts the VM even when the script fails.
report_ci_vm_guard() {
  local line gw="" routes route_re got="" want
  route_re='^default via ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)( |$)'
  bounded_probe colima ssh --profile "$ci_vm_profile" -- ip -4 route show default
  if [[ "$probe_rc" != "0" ]]; then
    warn "CI runner VM guard not checked: the VM's default route could not be read (exit ${probe_rc:-none within ${probe_deadline}s})"
    return 0
  fi
  # Exactly one default route, with a gateway: with two, traffic may leave
  # by the one the guard does not name (Codex review, PR #659).
  routes=0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    routes=$((routes + 1))
    [[ "$line" =~ $route_re ]] && gw="${BASH_REMATCH[1]}"
  done <<< "$probe_lines"
  if [[ "$routes" -ne 1 || -z "$gw" ]]; then
    warn "CI runner VM guard not checked: the VM's default route is not one gateway address"
    return 0
  fi
  bounded_probe colima ssh --profile "$ci_vm_profile" -- sudo -n nft list table inet "$ci_vm_table"
  case "$probe_rc" in
    0) ;;
    "")
      warn "CI runner VM guard not checked: colima ssh gave no answer within ${probe_deadline}s"
      return 0
      ;;
    *)
      ci_vm_restart_action "CI runner VM unguarded: the guard's nftables table is not in the VM (exit $probe_rc) — a CI job reaches the services on this host's loopback through the host gateway; the guard's script runs at every start, and Colima starts the VM even when it fails (its start output then warns about the after-boot provision script)"
      return 0
      ;;
  esac
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -n "$line" ]] && got+="$line"$'\n'
  done <<< "$probe_lines"
  want="table inet $ci_vm_table {"$'\n'"chain forward {"$'\n'"type filter hook forward priority filter - 10; policy accept;"$'\n'"ip daddr $gw drop"$'\n'"meta nfproto ipv6 drop"$'\n'"}"$'\n'"}"$'\n'
  if [[ "$got" == "$want" ]]; then
    ok "CI runner VM: the guard drops forwarded traffic to the VM's gateway, and all forwarded IPv6"
  else
    ci_vm_restart_action "CI runner VM unguarded: the guard's nftables table is not the one the managed file writes (another rule, or not the VM's current gateway) — a CI job may reach the services on this host's loopback"
  fi
}
# report_ci_vm_dns — the VM must resolve names, or the runner in it cannot
# reach GitHub and jobs wait (#710: Colima left dnsmasq on an address the VM
# no longer had). The same read as the autostart wrapper: it prints the
# first name that resolves, so a failed read is "not checked", never a
# failed lookup (colima ssh turns every failure into exit 1; getent exits 2
# for a name it cannot resolve, and any other failure of it ends the check).
# colima.internal, a name only the VM's own dnsmasq answers, tells a broken
# VM (action) from a Mac that is offline (warn). The resolver options keep
# the two lookups within the probe's deadline.
# shellcheck disable=SC2016  # the VM's shell expands it
ci_vm_dns_script='export RES_OPTIONS="timeout:1 attempts:2"; for name in github.com colima.internal; do getent ahostsv4 "$name" >/dev/null; case $? in 0) echo "$name"; exit 0 ;; 2) ;; *) exit 1 ;; esac; done; echo none'
report_ci_vm_dns() {
  bounded_probe colima ssh --profile "$ci_vm_profile" -- sh -c "$ci_vm_dns_script"
  if [[ "$probe_rc" != "0" ]]; then
    warn "CI runner VM DNS not checked: colima ssh gave no usable answer (exit ${probe_rc:-none within ${probe_deadline}s})"
    return 0
  fi
  case "${probe_lines%$'\n'}" in
    github.com)
      ok "CI runner VM: the VM resolves github.com"
      ;;
    colima.internal)
      warn "CI runner VM: the VM's DNS server answers but github.com does not resolve (is this Mac offline?)"
      ;;
    none)
      ci_vm_restart_action "CI runner VM resolves no names: its DNS server does not answer on the VM's address — the runner cannot reach GitHub and jobs wait; the managed file's provision script sets the address at every start"
      ;;
    *)
      warn "CI runner VM DNS not checked: the check gave an unexpected answer"
      ;;
  esac
}
# report_ci_vm_clock — only the VM's timesyncd may set its clock (#828):
# with Lima's guest agent setting it too, it jumps back while the Mac and the
# NTP server disagree, and CI jobs that measure time fail at random. The
# autostart wrapper does not check this: a VM started before the file changed
# would then run no job at all. `systemctl show` prints one block per unit,
# its properties in systemd's own order and a blank line after it, so the
# blocks come from probe_text (probe_lines has no blank lines). It answers
# for a unit that does not exist too, with every capability: only a loaded
# agent counts, and only a set that names some capability is one. The
# agent keeps the clock when timesyncd does not run (the provision script
# sees to it), and one that does not run sets nothing, whatever it may do
# (Codex review, PR #836): what is wrong depends on both.
report_ci_vm_clock() {
  local line id="" load="" active="" caps="" agent_load="" agent="" agent_caps="" may_set=0 agent_not="may not set the clock" sync=""
  bounded_probe colima ssh --profile "$ci_vm_profile" -- systemctl show lima-guestagent systemd-timesyncd -p Id -p LoadState -p ActiveState -p CapabilityBoundingSet
  if [[ "$probe_rc" != "0" ]]; then
    warn "CI runner VM clock not checked: colima ssh gave no usable answer (exit ${probe_rc:-none within ${probe_deadline}s})"
    return 0
  fi
  while IFS= read -r line; do
    case "$line" in
      Id=*) id="${line#*=}" ;;
      LoadState=*) load="${line#*=}" ;;
      ActiveState=*) active="${line#*=}" ;;
      CapabilityBoundingSet=*) caps=" ${line#*=} " ;;
      "")
        case "$id" in
          lima-guestagent.service) agent_load="$load" agent="$active" agent_caps="$caps" ;;
          systemd-timesyncd.service)
            # active, or why it is not: not-found and masked are load states.
            sync="$active"
            [[ "$active" == active || "$load" == loaded ]] || sync="$load"
            ;;
        esac
        id="" load="" active="" caps=""
        ;;
    esac
  done <<< "$probe_text"
  if [[ "$agent_caps" == *" cap_sys_time "* ]]; then
    may_set=1
    agent_not="is $(display_safe "$agent")"
  fi
  if [[ "$agent_load" != loaded || -z "$agent" || "$agent_caps" != *" cap_"* || -z "$sync" ]]; then
    warn "CI runner VM clock not checked: systemctl show did not describe Lima's guest agent and timesyncd (does this Lima name its service otherwise?)"
  elif [[ "$sync" != active && "$agent" == active && "$may_set" -eq 1 ]]; then
    ci_vm_restart_action "CI runner VM clock is left to Lima's guest agent: timesyncd is $(display_safe "$sync") in the VM — the agent steps the clock to the Mac's whenever the two are over 100 ms apart, so it can jump back; the managed file's provision script starts timesyncd at every start, and Colima starts the VM even when it fails"
  elif [[ "$sync" != active ]]; then
    ci_vm_restart_action "CI runner VM clock has no setter: timesyncd is $(display_safe "$sync") in the VM, and Lima's guest agent $agent_not — it drifts, and stays behind after the Mac sleeps; the managed file's provision script starts both services at every start"
  elif [[ "$may_set" -eq 1 && "$agent" != active ]]; then
    ci_vm_restart_action "CI runner VM clock gets a second setter once Lima's guest agent runs again: it is $(display_safe "$agent") in the VM and may still set the clock, as the VM's timesyncd does; the managed file's provision script starts it without that right at every start"
  elif [[ "$may_set" -eq 1 ]]; then
    ci_vm_restart_action "CI runner VM clock has two setters: Lima's guest agent may set it as well as the VM's timesyncd — while the Mac and the NTP server disagree the clock jumps back every 10 seconds, and CI jobs that measure time fail at random; the managed file's provision script takes the right from the agent at every start"
  else
    ok "CI runner VM: only timesyncd sets the VM's clock"
  fi
}
if module_active_for_profile "$profile" ci-runner-vm; then
  if [[ -f "$ci_vm_config" ]]; then
    ok "CI runner VM: managed $ci_vm_config present"
    report_ci_vm_runtime
  else
    action "CI runner VM definition missing: $ci_vm_config (ci-runner-vm module) — colima start --profile $ci_vm_profile without it makes a VM on Colima's defaults: \$HOME shared writable, ~/.ssh/config rewritten, the docker context switched, and no guard" \
      "$(chezmoi_apply_step "$ci_vm_config")"
  fi
else
  ok "CI runner VM not managed (ci-runner-vm module inactive for profile $profile)"
fi

section "CI runner autostart (report-only)"
# ci-runner-autostart module (#656 part 2): a launchd user agent
# (~/Library/LaunchAgents/local.dotfiles.ci-runner.plist) runs the managed
# wrapper (~/.config/dotfiles/ci-runner-autostart), which starts the ci VM,
# confirms its guard and execs agent-tools' personal-ci-runner serve. Apply
# only places the two files; launchd reads the plist at the next login. This
# section reports the two files, the runner body and its config (presence
# only: the config names the repos a person approved, agent-tools
# docs/ci-runner.md), and the job's state from `launchctl print` through
# bounded_probe. It starts and stops nothing. The VM's own checks are the
# section above; the wrapper repeats them before every serve.
ci_autostart_runner="$HOME/.claude/agent-tools/scripts/personal-ci-runner"
ci_autostart_config="$HOME/.config/agent-tools/ci-runner.json"
ci_autostart_log="$HOME/Library/Logs/dotfiles-ci-runner.log"
# report_ci_autostart_job CONFIG_STATE — the job as launchd sees it. It serves
# all the time, so loaded and not running is a stop, except on a Mac without
# the runner's config (CONFIG_STATE absent), where the wrapper has nothing to
# do and ends with 0 (#815). How the run before this one ended is not a
# verdict on a running job, but not knowing it is said.
report_ci_autostart_job() {
  launchd_job_loaded "CI runner autostart" "$ci_autostart_label" "$ci_autostart_plist" || return 0
  if [[ "$launchd_job_state" == running ]]; then
    ok "CI runner autostart: job $ci_autostart_label is loaded and running"
    # The job runs on battery too (#786). Whether it already waits for power
    # is not visible here, so this says what it does, not where it is.
    bounded_probe pmset -g ps
    if [[ "$probe_rc" == 0 && "$probe_lines" == "Now drawing from 'Battery Power'"* ]]; then
      item "CI runner autostart: this Mac is on battery, and once that has lasted 30s the job stops serve with any CI job it runs, then the VM, and waits for power (docs/ci-runner-autostart.md)"
    fi
    if [[ "$launchd_job_end" == unknown ]]; then
      warn "CI runner autostart: how the run of job $ci_autostart_label before this one ended is not checked: launchctl print shows neither an exit code nor a signal"
    fi
  elif [[ "$1" == absent && "$launchd_job_end" == "exit 0" ]]; then
    item "CI runner autostart: job $ci_autostart_label is loaded, and has nothing to do without the runner config: launchd starts the wrapper every 60s, and it ends at once ($launchd_job_state, last run: $launchd_job_end)"
  else
    warn "CI runner autostart: job $ci_autostart_label is loaded but $launchd_job_state (last run: $launchd_job_end); launchd starts it again after 60s, and the wrapper writes why it stopped to $ci_autostart_log"
  fi
}
if module_active_for_profile "$profile" ci-runner-autostart; then
  ci_autostart_missing=0
  if [[ -f "$ci_autostart_plist" ]]; then
    ok "CI runner autostart: managed $ci_autostart_plist present"
  else
    ci_autostart_missing=1
    action "CI runner autostart plist missing: $ci_autostart_plist (ci-runner-autostart module)" \
      "$(chezmoi_apply_step "$ci_autostart_plist")"
  fi
  if [[ -f "$ci_autostart_wrapper" && -x "$ci_autostart_wrapper" ]]; then
    ok "CI runner autostart: managed wrapper $ci_autostart_wrapper present and executable"
  else
    ci_autostart_missing=1
    action "CI runner autostart wrapper missing or not executable: $ci_autostart_wrapper (ci-runner-autostart module)" \
      "$(chezmoi_apply_step "$ci_autostart_wrapper")"
  fi
  if ! module_active_for_profile "$profile" ci-runner-vm; then
    warn "CI runner autostart without the ci-runner-vm module: the wrapper refuses to start without ~/.colima/ci/colima.yaml (list ci-runner-vm for profile $profile)"
  fi
  if deployed_executable "$ci_autostart_runner"; then
    ok "CI runner autostart: runner body $ci_autostart_runner present"
  else
    warn "CI runner autostart: runner body $ci_autostart_runner missing, or not a file this user can read and execute (agent-tools sync deploys it); the wrapper does not start without it"
  fi
  ci_autostart_config_state="$(claude_settings_dir_state "$HOME/.config/agent-tools")"
  [[ "$ci_autostart_config_state" == open ]] \
    && ci_autostart_config_state="$(claude_settings_file_state "$ci_autostart_config")"
  case "$ci_autostart_config_state" in
    file)
      ok "CI runner autostart: runner config $ci_autostart_config present (contents never read; it names the repos a person approved)"
      ;;
    absent)
      item "CI runner autostart: runner config $ci_autostart_config absent — the wrapper starts neither the VM nor serve until a person writes it (agent-tools docs/ci-runner.md)"
      ;;
    *)
      warn "CI runner autostart: runner config $ci_autostart_config could not be checked or is not a regular file — serve accepts only a regular file of this user (agent-tools docs/ci-runner.md)"
      ;;
  esac
  if [[ "$ci_autostart_missing" -eq 0 ]]; then
    report_ci_autostart_job "$ci_autostart_config_state"
  fi
elif [[ -e "$ci_autostart_plist" || -L "$ci_autostart_plist" ]]; then
  action "CI runner autostart plist left in place: $ci_autostart_plist (ci-runner-autostart module inactive for profile $profile) — launchd still loads it at every login" \
    "\$ launchctl bootout gui/$(id -u)/$ci_autostart_label   # if it is loaded" \
    "\$ rm -i $(shell_quote_safe "$ci_autostart_plist")"
else
  ok "CI runner autostart not managed (ci-runner-autostart module inactive for profile $profile)"
fi

section "Codex managed requirements (report-only)"
# #641: the codex-requirements module's file is installed by a person with
# sudo at /etc/codex/requirements.toml (outside $HOME, so chezmoi does not
# place it): Codex's managed requirements, whose deny_read keeps ~/.ssh,
# ~/.aws and other apps' data (~/Library/Containers, ~/Library/Group
# Containers, #686) unreadable to the commands Codex runs in its sandbox.
# The facts of the file and its directory (kind, owner, mode) come from
# path_facts and the judgment from codex_requirements_state, the byte compare
# from requirements_bytes_same, and the report from
# report_codex_requirements_state are in lib-policy.sh and tested on fixtures
# (test-codex-requirements.sh).
# The contents are never shown.
codex_req_src="$DOTFILES_ROOT/system/codex/requirements.toml"
codex_req_dir="/etc/codex"
codex_req_file="$codex_req_dir/requirements.toml"
codex_req_file_facts="$(path_facts "$codex_req_file")"
if module_active_for_profile "$profile" codex-requirements; then
  codex_req_dir_facts="$(path_facts "$codex_req_dir")"
  codex_req_same="$(requirements_bytes_same "$codex_req_file_facts" "$codex_req_dir_facts" "$codex_req_file" "$codex_req_src")"
  codex_req_state="$(codex_requirements_state "$codex_req_file_facts" "$codex_req_dir_facts" "$codex_req_same")"
  report_codex_requirements_state "$codex_req_state" "$codex_req_file" "$codex_req_dir" "$codex_req_src"
elif [[ "$codex_req_file_facts" != absent ]]; then
  item "Codex managed requirements: $codex_req_file is there, but codex-requirements is not active for profile $profile (left as-is; Codex still reads it)"
else
  item "Codex managed requirements not managed for profile $profile (codex-requirements module inactive)"
fi

section "Stream Deck heal (report-only)"
# streamdeck-heal module (#653): a Stream Deck MK.2 whose control channel has
# gone out of step is dropped by its app at the next wake ("Read FW version:
# FAILED") until it is replugged; a software re-enumeration brings it back
# (docs/streamdeck.md). The tool for that is built by a person from the
# repo's system/streamdeck-heal/reenum.c (scripts/streamdeck-heal-build.sh);
# chezmoi apply never builds. A launchd user agent
# (~/Library/LaunchAgents/local.dotfiles.streamdeck-heal.plist) runs the
# managed wrapper (~/.config/dotfiles/streamdeck-heal) every 30 seconds; it
# does nothing until the tool is built, and stops itself after 3
# re-enumerations in 30 minutes. This section reports the built tool and the
# sha256 of the source it was built from, the two managed files, the job's
# state from `launchctl print` (bounded_probe), the wrapper's stop file, its
# last history line, and whether the history can be written: the wrapper
# re-enumerates nothing when it cannot append an attempt (sweep #715). The
# judgments are streamdeck_heal_tool_state, report_streamdeck_heal_tool and
# report_streamdeck_heal_history in lib-policy.sh, tested on fixtures in
# test-streamdeck-heal.sh. On a profile without the module, a plist left in
# place is an action naming bootout and rm (#720). The tool is never run,
# nothing is written (the history is only asked about with test -w), and
# nothing is started or stopped.
streamdeck_heal_tool="$HOME/.local/libexec/dotfiles/$STREAMDECK_HEAL_TOOL_NAME"
streamdeck_heal_label="local.dotfiles.streamdeck-heal"
streamdeck_heal_plist="$HOME/Library/LaunchAgents/$streamdeck_heal_label.plist"
streamdeck_heal_wrapper="$HOME/.config/dotfiles/streamdeck-heal"
streamdeck_heal_state_dir="$HOME/.local/state/dotfiles"
# report_streamdeck_heal_job — the job as launchd sees it. It runs for a
# moment every 30 seconds, so between runs it is loaded and not running.
report_streamdeck_heal_job() {
  launchd_job_loaded "Stream Deck heal" "$streamdeck_heal_label" "$streamdeck_heal_plist" || return 0
  case "$launchd_job_end" in
    "exit 0" | none)
      ok "Stream Deck heal: job $streamdeck_heal_label is loaded ($launchd_job_state, last run: $launchd_job_end)"
      ;;
    unknown)
      warn "Stream Deck heal: job $streamdeck_heal_label is loaded ($launchd_job_state), but how its last run ended is not checked: launchctl print shows neither an exit code nor a signal"
      ;;
    *)
      warn "Stream Deck heal: job $streamdeck_heal_label is loaded, but its last run ended with $launchd_job_end (the wrapper exits 0 on every path it takes; look at the job with launchctl print gui/$(id -u)/$streamdeck_heal_label)"
      ;;
  esac
}
if module_active_for_profile "$profile" streamdeck-heal; then
  streamdeck_heal_src="$DOTFILES_ROOT/system/streamdeck-heal/reenum.c"
  streamdeck_heal_want=""
  if [[ -f "$streamdeck_heal_src" && -r "$streamdeck_heal_src" ]]; then
    streamdeck_heal_want="$(streamdeck_heal_source_sha256 "$streamdeck_heal_src" 2>/dev/null || true)"
  fi
  report_streamdeck_heal_tool \
    "$(streamdeck_heal_tool_state "$streamdeck_heal_tool" "$streamdeck_heal_tool.source-sha256" "$streamdeck_heal_want")" \
    "$streamdeck_heal_tool"
  streamdeck_heal_missing=0
  if [[ -f "$streamdeck_heal_plist" ]]; then
    ok "Stream Deck heal: managed $streamdeck_heal_plist present"
  else
    streamdeck_heal_missing=1
    action "Stream Deck heal plist missing: $streamdeck_heal_plist (streamdeck-heal module)" \
      "$(chezmoi_apply_step "$streamdeck_heal_plist")"
  fi
  if [[ -f "$streamdeck_heal_wrapper" && -x "$streamdeck_heal_wrapper" ]]; then
    ok "Stream Deck heal: managed wrapper $streamdeck_heal_wrapper present and executable"
  else
    streamdeck_heal_missing=1
    action "Stream Deck heal wrapper missing or not executable: $streamdeck_heal_wrapper (streamdeck-heal module)" \
      "$(chezmoi_apply_step "$streamdeck_heal_wrapper")"
  fi
  # As the CI runner autostart section: the job is asked about only when both
  # managed files are in place (the actions above come first otherwise).
  if [[ "$streamdeck_heal_missing" -eq 0 ]]; then
    report_streamdeck_heal_job
  fi
  report_streamdeck_heal_history "$streamdeck_heal_state_dir/streamdeck-heal.stopped" "$streamdeck_heal_state_dir/streamdeck-heal.log"
elif [[ -e "$streamdeck_heal_plist" || -L "$streamdeck_heal_plist" ]]; then
  # As the CI runner autostart and private-backup auto sections: apply never
  # removes the plist of a module the profile does not list, and removing
  # the file alone leaves a loaded job running for the rest of the login.
  action "Stream Deck heal plist left in place: $streamdeck_heal_plist (streamdeck-heal module inactive for profile $profile) — launchd still loads it at every login" \
    "\$ launchctl bootout gui/$(id -u)/$streamdeck_heal_label   # if it is loaded" \
    "\$ rm -i $(shell_quote_safe "$streamdeck_heal_plist")"
else
  item "Stream Deck heal not managed for profile $profile (streamdeck-heal module inactive)"
fi

section "Codex review / worker profiles (report-only)"
# #264 (agent-tools#339 hand-off): codex-settings renders the Codex profile
# files that agent-tools' personal-codex-review and personal-codex-worker pick
# up whenever they exist (both read only the top-level model / effort and
# re-pass them with -c, agent-tools#358); without them both use the
# config.toml defaults. PRESENCE only — the contents are config values
# and stay out of the report; drift of a managed file is the managed drift
# section's job. agent-tools looks in $CODEX_HOME when it is set, while
# chezmoi always renders into ~/.codex, so a diverging CODEX_HOME is flagged.
# Each file carries the effort only, from its own capability (the review
# file's service tier went with #299: nothing reads it any more).
for codex_profile_kind in review worker; do
  case "$codex_profile_kind" in
    review) codex_profile_caps=(codexReviewEffort) ;;
    worker) codex_profile_caps=(codexWorkerEffort) ;;
  esac
  codex_profile_state=""
  codex_profile_set=""
  for codex_profile_cap in "${codex_profile_caps[@]}"; do
    codex_profile_value="$(capability_value "$profile" "$codex_profile_cap")"
    codex_profile_state+="${codex_profile_state:+, }$codex_profile_cap=$codex_profile_value"
    [[ "$codex_profile_value" != "off" ]] && codex_profile_set+="${codex_profile_set:+, }$codex_profile_cap=$codex_profile_value"
  done
  codex_profile_file="$HOME/.codex/agent-tools-$codex_profile_kind.config.toml"
  if module_active_for_profile "$profile" codex-settings; then
    if [[ -z "$codex_profile_set" ]]; then
      if [[ -e "$codex_profile_file" ]]; then
        action "$codex_profile_state but $codex_profile_file exists — agent-tools still reads it; chezmoi apply removes it (the managed target renders empty)" \
          "$(chezmoi_apply_step "$codex_profile_file")"
      else
        ok "$codex_profile_state; no $codex_profile_kind profile file (personal-codex-$codex_profile_kind uses the config.toml defaults)"
      fi
    elif [[ -f "$codex_profile_file" ]]; then
      ok "$codex_profile_state; $codex_profile_file present (read by personal-codex-$codex_profile_kind)"
    else
      action "$codex_profile_state but $codex_profile_file is missing — personal-codex-$codex_profile_kind falls back to the config.toml defaults" \
        "$(chezmoi_apply_step "$codex_profile_file")"
    fi
  else
    if [[ -n "$codex_profile_set" ]]; then
      warn "$codex_profile_set but the codex-settings module is inactive for this profile; nothing renders $codex_profile_file (dangling capability)"
    fi
    if [[ -e "$codex_profile_file" ]]; then
      item "$codex_profile_file present but not managed for this profile (hand-placed, or left by another profile — see managed-path orphans); agent-tools reads it whenever it exists"
    else
      ok "no $codex_profile_kind profile file (not managed for this profile; personal-codex-$codex_profile_kind uses the config.toml defaults)"
    fi
  fi
done
if [[ -n "${CODEX_HOME:-}" && "${CODEX_HOME%/}" != "$HOME/.codex" ]]; then
  warn "CODEX_HOME is set to $CODEX_HOME: agent-tools reads the review / worker profile files from there, but chezmoi renders them into ~/.codex"
fi

section "agent-tools usage reader (report-only)"
# agent-tools-usage-reader module (#301, agent-tools#385 hand-off): the managed
# ~/.config/agent-tools/usage-reader.json holds the argv that agent-tools'
# fixed wrapper personal-usage-reader runs (no shell, cwd /) to read the
# remaining usage budget; without the file agent-tools runs with "no usage
# reader" (assignment ignores the budget, the maintenance sweep stays small).
# The wrapper reads ${XDG_CONFIG_HOME:-$HOME/.config}/agent-tools/... but uses
# XDG_CONFIG_HOME only when it is an absolute path, while chezmoi renders into
# ~/.config — so an absolute XDG_CONFIG_HOME elsewhere is a redirect (same
# file: same spelling after dropping trailing slashes, or -ef).
# Presence (missing / a symlink to nothing / not a regular file) is
# dotfiles' own check. Whether a present file meets the contract is the
# wrapper's call (#303, agent-tools#400): doctor runs its --check, which
# validates the file and argv[0] with the wrapper's own code and never runs
# the reader (no file written, no child, no network), instead of copying its
# rules here. That is code from another repo, so it runs only under the
# enableAgentToolsStatus opt-in (as status.sh in the next section), through
# bounded_probe, and only once --help's usage line advertises [--check] (an
# older wrapper takes --check as a usage error, exit 2, indistinguishable
# from "invalid"; agent-tools' docs/boundary-with-dotfiles.md). "ok" means
# --check accepted the file, not that a read succeeded. Contents-blind: the
# contract keeps the config's values and paths out of the wrapper's one-line
# reason, the only thing of its output shown. The file is strict JSON with no
# room for a managed-by header, so the managed-path orphan scan cannot see it.
usage_reader_config="$HOME/.config/agent-tools/usage-reader.json"
usage_reader_wrapper="$HOME/.claude/agent-tools/scripts/personal-usage-reader"
# usage_reader_run_check — the wrapper's --check on the managed file: without
# XDG_CONFIG_HOME it reads ~/.config even where a redirect points it
# elsewhere. Its stdout is empty by contract, so its stderr (the reason line)
# is what bounded_probe collects.
usage_reader_run_check() {
  env -u XDG_CONFIG_HOME "$usage_reader_wrapper" --check 2>&1
}
# Where the wrapper reads, whatever the profile (it does not know profiles).
usage_reader_read="$usage_reader_config"
if [[ "${XDG_CONFIG_HOME:-}" == /* ]]; then
  usage_reader_xdg="$XDG_CONFIG_HOME"
  while [[ "$usage_reader_xdg" == */ ]]; do usage_reader_xdg="${usage_reader_xdg%/}"; done
  usage_reader_read="$usage_reader_xdg/agent-tools/usage-reader.json"
fi
if [[ "$usage_reader_read" == "$usage_reader_config" || "$usage_reader_read" -ef "$usage_reader_config" ]]; then
  usage_reader_redirected=0
else
  usage_reader_redirected=1
fi
if module_active_for_profile "$profile" agent-tools-usage-reader; then
  if [[ "$usage_reader_redirected" -eq 1 ]]; then
    warn "usage reader: XDG_CONFIG_HOME in this environment points agent-tools at '$usage_reader_read', not the managed $usage_reader_config — an agent started from here does not use the managed usage reader"
  fi
  # Under a redirect the wrapper reads the other file, so a broken or missing
  # managed file says nothing about what agent-tools reads (Codex review,
  # PR #302): the effect is only "takes effect once the redirect is gone".
  if [[ "$usage_reader_redirected" -eq 0 ]]; then
    usage_reader_broken_effect="personal-usage-reader fails (exit 2), so agent-tools reads no budget"
    usage_reader_missing_effect="agent-tools runs with no usage reader (assignment ignores the remaining budget; the maintenance sweep stays small)"
  else
    usage_reader_broken_effect="fixing it takes effect only once the redirect above is gone"
    usage_reader_missing_effect="restoring it takes effect only once the redirect above is gone"
  fi
  # Restores a missing file; also where --check finds none (exit 3).
  usage_reader_restore_steps=(
    "$(chezmoi_apply_step "$usage_reader_config")"
  )
  if [[ ! -e "$usage_reader_config" && ! -L "$usage_reader_config" ]]; then
    action "usage reader config missing: $usage_reader_config (agent-tools-usage-reader module) — $usage_reader_missing_effect" \
      "${usage_reader_restore_steps[@]}"
  elif [[ ! -e "$usage_reader_config" ]]; then
    # A dangling symlink: the wrapper follows it, finds nothing and treats
    # the config as absent (exit 3), not as invalid (Codex review R3, PR #302).
    action "usage reader config $usage_reader_config is a symlink to nothing — $usage_reader_missing_effect" \
      "\$ rm -i $(shell_quote_safe "$usage_reader_config")   # the dangling link" \
      "$(chezmoi_apply_step "$usage_reader_config")"
  elif [[ ! -f "$usage_reader_config" ]]; then
    action "usage reader config $usage_reader_config is not a regular file — $usage_reader_broken_effect" \
      "\$ mv -i $(shell_quote_safe "$usage_reader_config") $(shell_quote_safe "$usage_reader_config.bak")   # keep it aside" \
      "$(chezmoi_apply_step "$usage_reader_config")"
  else
    usage_reader_unchecked="usage reader config $usage_reader_config present; contract not checked"
    usage_reader_sync_step="re-run the agent-tools sync (see the agent-tools README) so the current personal-usage-reader is deployed"
    if [[ "$(capability_value "$profile" enableAgentToolsStatus)" != "true" ]]; then
      item "$usage_reader_unchecked (doctor runs agent-tools' personal-usage-reader --check only under enableAgentToolsStatus=true)"
    elif [[ ! -f "$usage_reader_wrapper" || ! -x "$usage_reader_wrapper" ]]; then
      action "$usage_reader_unchecked: agent-tools' personal-usage-reader is not deployed at $usage_reader_wrapper, and nothing reads this config without it" \
        "$usage_reader_sync_step"
    else
      bounded_probe "$usage_reader_wrapper" --help
      if [[ -z "$probe_rc" ]]; then
        warn "$usage_reader_unchecked: personal-usage-reader --help gave no answer within ${probe_deadline}s (the probe was killed)"
      elif [[ "$probe_rc" != 0 ]]; then
        # Not necessarily an old wrapper: one that cannot run here (its
        # interpreter missing, say) fails too, and a sync would not help.
        warn "$usage_reader_unchecked: personal-usage-reader --help exited $probe_rc (it cannot run here, or predates --help)"
      elif [[ "${probe_lines%%$'\n'*}" != *"[--check]"* ]]; then
        action "$usage_reader_unchecked: the deployed personal-usage-reader predates --check (agent-tools#400)" \
          "$usage_reader_sync_step"
      else
        bounded_probe usage_reader_run_check
        case "$probe_rc" in
          0)
            ok "usage reader config $usage_reader_config present and accepted by personal-usage-reader --check (the agent-tools contract, argv[0] included; the reader itself not run)"
            ;;
          2)
            # The reason without the wrapper's name prefix, through
            # display_safe: it is another repo's output.
            usage_reader_reason="$(display_safe "${probe_lines%%$'\n'*}")"
            usage_reader_reason="${usage_reader_reason#personal-usage-reader: }"
            if [[ -n "$usage_reader_reason" ]]; then
              usage_reader_reason=" ($usage_reader_reason)"
            fi
            action "usage reader config $usage_reader_config rejected by personal-usage-reader --check$usage_reader_reason — $usage_reader_broken_effect" \
              "$(chezmoi_apply_step "$usage_reader_config")   # restores the managed content" \
              "\$ ./scripts/install-packages.sh   # when the reason is the executable: dry-run first; --apply installs the catalog's tacho, the managed argv[0] under ~/go/bin"
            ;;
          3)
            # The contract's "no config file" (Codex review R1, PR #324): the
            # file went away after the presence check above, so it is missing.
            action "usage reader config $usage_reader_config absent per personal-usage-reader --check (exit 3), though doctor found it a moment earlier — $usage_reader_missing_effect" \
              "${usage_reader_restore_steps[@]}"
            ;;
          "")
            warn "$usage_reader_unchecked: personal-usage-reader --check gave no answer within ${probe_deadline}s (the probe was killed)"
            ;;
          *)
            warn "$usage_reader_unchecked: personal-usage-reader --check exited $probe_rc, outside its contract (0 / 2 / 3)"
            ;;
        esac
      fi
    fi
  fi
else
  # Not managed here: report what is on disk, and claim what agent-tools
  # reads only when no redirect makes that another file (Codex review, PR #302).
  if [[ "$usage_reader_redirected" -eq 0 ]]; then
    usage_reader_reads_note="agent-tools' personal-usage-reader reads it whenever it exists"
    usage_reader_none_note="agent-tools runs with no usage reader"
  else
    usage_reader_reads_note="XDG_CONFIG_HOME points agent-tools at '$usage_reader_read' here instead"
    usage_reader_none_note="XDG_CONFIG_HOME points agent-tools at '$usage_reader_read' here"
  fi
  if [[ -e "$usage_reader_config" || -L "$usage_reader_config" ]]; then
    item "$usage_reader_config present but not managed for this profile (hand-placed?); $usage_reader_reads_note"
  else
    ok "no usage reader config (not managed for this profile; $usage_reader_none_note)"
  fi
fi

section "agent-tools (report-only)"
# Report-only companion check. dotfiles never clones/pulls/syncs
# agent-tools. Presence is reported whenever enableAiPolicy=true, but running
# its status.sh (executing code from another repo) is opt-in via
# enableAgentToolsStatus so doctor's no-side-effects invariant is never
# delegated implicitly.
# See docs/ai-environment-boundary.md and the agent-tools
# status-manifest-contract (contract_version 3).
# The expected path defaults to the dotfiles directory convention
# (~/src/agent/agent-tools) but is overridable via the AGENT_TOOLS env so a
# non-standard checkout can still be reported. presence only; never cloned.
# status.sh used to default its inspection root to its own cwd and falsely
# report an empty repo (#73); since agent-tools#305 it defaults to its own
# repo, but doctor still pins --root to the resolved checkout so the
# inspected tree is explicit on older checkouts too.
# status.sh is run through bounded_probe (#807). It took 2.5 seconds on a Mac
# with 10 CPUs at load 28, so its deadline is far above that, as chezmoi's.
agent_tools_status_deadline=30
agent_tools_status_ask() {
  local probe_deadline="$agent_tools_status_deadline"
  bounded_probe "$agent_tools_status" --root "$agent_tools_dir" --json
}
if [[ "$(capability_value "$profile" enableAiPolicy)" != "true" ]]; then
  ok "AI policy disabled; skipping agent-tools check"
else
  agent_tools_dir="${AGENT_TOOLS:-$HOME/src/agent/agent-tools}"
  agent_tools_status="$agent_tools_dir/scripts/status.sh"
  agent_tools_status_opt_in="$(capability_value "$profile" enableAgentToolsStatus)"
  # Absence is only a warning where the profile opted in to agent-tools'
  # status (it expects a checkout). Elsewhere it is the declared state — work
  # does not deploy agent-tools at all (profiles.yaml) — so a warn on every run
  # would bury real warnings (#258).
  if [[ ! -d "$agent_tools_dir" && "$agent_tools_status_opt_in" == "true" ]]; then
    warn "agent-tools not present at $agent_tools_dir (not auto-cloned)"
  elif [[ ! -d "$agent_tools_dir" ]]; then
    item "agent-tools not present at $agent_tools_dir (not expected by this profile: enableAgentToolsStatus=false; not auto-cloned)"
  elif [[ "$agent_tools_status_opt_in" != "true" ]]; then
    ok "agent-tools present; status read disabled (set enableAgentToolsStatus=true to let doctor run its status.sh)"
  elif [[ ! -x "$agent_tools_status" ]]; then
    warn "agent-tools present but scripts/status.sh is missing or not executable"
  elif agent_tools_status_ask; [[ -z "$probe_rc" ]]; then
    warn "agent-tools status.sh gave no answer within ${agent_tools_status_deadline}s (skipping summary)"
  elif [[ "$probe_rc" != 0 || -z "$probe_lines" ]]; then
    warn "agent-tools status.sh produced no usable output (skipping summary)"
  else
    status_json="$probe_lines"
    # Null-safe queries plus `|| true` keep doctor report-only even if
    # the JSON is malformed (a failed substitution would trip set -e).
    sj() { display_safe "$(printf '%s' "$status_json" | yq -p json "$1" 2>/dev/null || true)"; }
    # tj: the same for the rows of sync_targets, made below.
    tj() { display_safe "$(printf '%s' "$agent_tools_target_rows" | yq -p json "$1" 2>/dev/null || true)"; }
    contract_version="$(sj '.contract_version // ""')"
    if [[ "$contract_version" != "3" ]]; then
      warn "agent-tools status contract_version=${contract_version:-unknown}, expected 3 (not interpreting fields)"
    else
      ok "agent-tools present; status contract v3"

      if [[ "$(sj '.repo.clean // false')" == "true" ]]; then
        ok "agent-tools working tree clean"
      else
        action "agent-tools working tree not clean" \
          "\$ git -C $(shell_quote_safe "$agent_tools_dir") status   # commit or discard, then re-run its sync"
      fi

      item "assets: $(sj '.assets.total // 0') (manifest errors: $(sj '.assets.manifest_errors // 0'))"
      if [[ "$(sj '.assets.manifest_errors // 0')" != "0" ]]; then
        warn "agent-tools manifest validation errors present"
      fi

      agent_tools_review="$(sj '.register.human_review_required')"
      # A list that is not there would be counted as 0 targets, so the list
      # itself is checked first. Then every row is made of three strings, once:
      # a value that is not a string, or has no letter, digit or sign in it,
      # becomes "unknown". The queries below read these rows (tj), so one odd
      # row cannot fail a query and hide the others.
      agent_tools_targets_tag="$(sj '.sync_targets | tag')"
      agent_tools_target_rows="[]" agent_tools_stale_targets=""
      if [[ "$agent_tools_targets_tag" == '!!seq' ]]; then
        # shellcheck disable=SC2016 # yq's own expression, not the shell's
        agent_tools_row='{"tool": ((.tool | select(tag == "!!str") | select(test("[\pL\pN\pP\pS]"))) // "unknown"), "name": ((.name | select(tag == "!!str") | select(test("[\pL\pN\pP\pS]"))) // "unknown"), "state": ((.state | select(tag == "!!str") | select(test("[\pL\pN\pP\pS]"))) // "unknown")}'
        if agent_tools_target_rows="$(printf '%s' "$status_json" | yq -p json -o json -I0 "[.sync_targets[] | (select(tag == \"!!map\") // {}) | $agent_tools_row]" 2>/dev/null)"; then
          agent_tools_stale_targets="$(tj '[.[] | select(.state == "stale")] | length')"
        else
          agent_tools_targets_tag="" # a failed query is not an empty list
        fi
      fi
      for check in manifest_validation prompt_injection_static; do
        result="$(sj ".checks.$check // \"not_run\"")"
        case "$(agent_tools_check_state "$check" "$result" "$(sj '.register.catalog_present')" \
          "$agent_tools_review" "$(sj '.generated.stale')" "$agent_tools_stale_targets")" in
          pass)
            ok "check $check: pass"
            ;;
          reviewed)
            item "check $check: $result, and the register has no asset waiting for review (it matches these findings against the approvals)"
            ;;
          *)
            warn "check $check: $result"
            ;;
        esac
      done

      item "generated: $(sj '.generated.total // 0') (stale: $(sj '.generated.stale // 0'))"
      if [[ "$(sj '.generated.stale // 0')" != "0" ]]; then
        action "agent-tools has stale generated artifacts" \
          "regenerate in $agent_tools_dir (its build / sync; see the agent-tools README)"
      fi

      if [[ "$(sj '.register.catalog_present // false')" == "true" ]]; then
        item "register: registered=$(sj '.register.registered // 0') human_review=$(sj '.register.human_review_required // 0') unsupported=$(sj '.register.unsupported // 0')"
        if [[ "$(sj '.register.human_review_required // 0')" != "0" ]]; then
          warn "agent-tools assets require human review"
        fi
      else
        item "register: catalog not present"
      fi

      # Rows carry the target tool (claude-code / codex / opencode since
      # agent-tools#295; the contract stays v3), so counts and the tools a
      # finding touches are shown per tool (#263), and the counts per state
      # say how many of them are deployed (#761).
      if [[ "$agent_tools_targets_tag" != '!!seq' ]]; then
        warn "agent-tools sync targets not checked: the status has no list of them this doctor can read (sync_targets)"
      else
        sync_target_count="$(tj 'length')"
        if [[ "$sync_target_count" == "0" ]]; then
          item "sync targets: 0"
        else
          item "sync targets: $sync_target_count ($(tj '[.[] | .tool] | sort | group_by(.) | map(.[0] + " " + (length | tostring)) | join(", ")'); $(tj '[.[] | .state] | sort | group_by(.) | map(.[0] + " " + (length | tostring)) | join(", ")'))"
        fi
        sync_unknown_states="$(tj '[.[] | .state | select(. != "managed" and . != "stale" and . != "conflict" and . != "missing" and . != "deployed_but_inactive")] | sort | unique | join(", ")')"
        if [[ -n "$sync_unknown_states" ]]; then
          warn "agent-tools sync targets in a state this doctor does not know: $sync_unknown_states (not checked)"
        fi
        sync_missing="$(tj '[.[] | select(.state == "missing")] | length')"
        sync_missing_names="$(tj '[.[] | select(.state == "missing") | .tool + "/" + .name] | sort | .[0:5] | join(", ")')"
        if [[ "$sync_missing" =~ ^[0-9]+$ ]] && ((sync_missing > 5)); then
          sync_missing_names+=", and $((sync_missing - 5)) more"
        fi
        sync_missing_reason="agent-tools sync targets not deployed (state missing): $sync_missing ($sync_missing_names)"
        case "$(agent_tools_missing_state "$sync_missing" "$agent_tools_review" "$(sj '.register.unsupported')")" in
          none) ;;
          pending)
            action "$sync_missing_reason" \
              "\$ $(shell_quote_safe "$agent_tools_dir/scripts/setup.sh")   # shows what each one needs; --apply deploys the ones that are ready"
            ;;
          mixed)
            item "$sync_missing_reason; some may wait for review or be unsupported (the register line above)"
            ;;
          uncounted)
            warn "$sync_missing_reason; whether any is held back is not known (the register counts could not be read)"
            ;;
          *)
            warn "agent-tools sync targets: the number that are not deployed could not be read"
            ;;
        esac
        if [[ "$(tj '[.[] | select(.state == "conflict")] | length')" != "0" ]]; then
          warn "agent-tools sync conflicts (unmanaged same-name targets; tools: $(tj '[.[] | select(.state == "conflict") | .tool] | sort | unique | join(", ")')); sync must not change them"
        fi
        if [[ "$agent_tools_stale_targets" != "0" ]]; then
          action "agent-tools has stale sync targets (generated artifact newer than target; tools: $(tj '[.[] | select(.state == "stale") | .tool] | sort | unique | join(", ")'))" \
            "re-run the agent-tools sync from $agent_tools_dir (see its README) so the deployed copies match"
        fi
        # v3 (#194): gated-but-still-deployed leftovers are cleanup candidates.
        if [[ "$(tj '[.[] | select(.state == "deployed_but_inactive")] | length')" != "0" ]]; then
          warn "agent-tools has deployed-but-inactive sync targets (gated entries still on disk; tools: $(tj '[.[] | select(.state == "deployed_but_inactive") | .tool] | sort | unique | join(", ")'); clean up or re-approve)"
        fi
      fi
    fi
    unset -f sj tj
  fi
fi

section "network tunnels"
allow_tunnels="$(capability_value "$profile" allowNetworkTunnels)"
item "allowNetworkTunnels=$allow_tunnels (the declared value)"
tunnel_tools_found=0
for tunnel_tool in tailscale cloudflared ngrok zerotier-cli; do
  command -v "$tunnel_tool" >/dev/null 2>&1 || continue
  tunnel_tools_found=$((tunnel_tools_found + 1))
  if [[ "$allow_tunnels" == "true" ]]; then
    item "tunnel tool present: $tunnel_tool"
  else
    warn "tunnel tool present but allowNetworkTunnels=false: $tunnel_tool (not removed automatically)"
  fi
done
# Tailscale on macOS is an app that needs no command on PATH: its command
# there is an option of the app (#767). An app is a directory: anything else
# under that name is none.
tunnel_app_dirs=("/Applications" "$HOME/Applications")
for tunnel_app_dir in "${tunnel_app_dirs[@]}"; do
  tunnel_app_state="$(path_state "$tunnel_app_dir/Tailscale.app")"
  [[ "$tunnel_app_state" == directory || "$tunnel_app_state" == unknown ]] || continue
  tunnel_tools_found=$((tunnel_tools_found + 1))
  if [[ "$tunnel_app_state" == unknown ]]; then
    warn "whether $tunnel_app_dir/Tailscale.app exists cannot be told, so neither can whether that tunnel tool is here"
  elif [[ "$allow_tunnels" == "true" ]]; then
    item "tunnel tool present: $tunnel_app_dir/Tailscale.app"
  else
    warn "tunnel tool present but allowNetworkTunnels=false: $tunnel_app_dir/Tailscale.app (not removed automatically)"
  fi
done
if [[ "$tunnel_tools_found" -eq 0 ]]; then
  ok "no tunnel tools found (tailscale, cloudflared, ngrok and zerotier-cli on PATH, and the Tailscale app)"
fi
# dev-tunnel module (#706): the command that forwards a remote Mac's
# development servers to the same localhost ports here over one SSH
# connection of its own. Reported here: the command, its per-Mac
# configuration (presence and type only; dev-tunnel itself checks the
# contents) and whether its control socket is there. ssh is never run, so
# doctor neither connects nor asks the master anything.
dt_cmd="$HOME/.local/bin/dev-tunnel"
dt_config="$HOME/.config/dotfiles/dev-tunnel.local"
dt_ctl="$HOME/.local/state/dotfiles/dev-tunnel/ctl"
if module_active_for_profile "$profile" dev-tunnel; then
  if [[ -f "$dt_cmd" && -x "$dt_cmd" ]]; then
    ok "dev-tunnel: managed $dt_cmd present and executable"
  else
    action "dev-tunnel missing or not executable: $dt_cmd (dev-tunnel module)" \
      "$(chezmoi_apply_step "$dt_cmd")"
  fi
  if [[ -f "$dt_config" && ! -L "$dt_config" ]]; then
    ok "dev-tunnel: configuration $dt_config present (dev-tunnel checks its contents when it runs)"
  elif [[ -e "$dt_config" || -L "$dt_config" ]]; then
    warn "dev-tunnel: configuration $dt_config is not a regular file (or is a symlink); dev-tunnel refuses it"
  else
    item "dev-tunnel: not configured: write \"host <ssh alias>\" and \"ports <port> ...\" to $dt_config to use it (docs/dev-tunnel.md)"
  fi
  if [[ -S "$dt_ctl" ]]; then
    item "dev-tunnel: its control socket is present (a connection may be up; dev-tunnel status checks it)"
  fi
fi

section "project roots"
report_standard_project_roots

# ~/.npmrc must never carry a credential (docs/supply-chain-npm.md), and the
# managed file names none, not even in a comment: any mention counts, by the
# name of the key only — values are never read or printed. Gated on enforce:
# profiles that do not manage the file (report/off) would get false alarms;
# leftovers there are the orphan section's job. The last section, so that
# nothing but the list comes after this one reading (see action_slot above).
npmrc_action=()
npmrc_state="$(path_state "$HOME/.npmrc")"
if [[ "$npm_mode" == "enforce" && ( "$npmrc_state" == file || "$npmrc_state" == unknown ) ]]; then
  section "npmrc"
  # Not through a variable: bash -x would show a credential on that line.
  npmrc_header="0 0"
  head -n 1 "$HOME/.npmrc" 2>/dev/null | grep -q "Managed by chezmoi" 2>/dev/null || npmrc_header="${PIPESTATUS[*]}"
  case "$npmrc_header" in
    "0 0") ok "npmrc managed-by header present" ;;
    "0 1") warn "npmrc lacks the managed-by header (overwritten by a tool? once it names no credential, chezmoi apply restores it)" ;;
    *) warn "whether $HOME/.npmrc carries the managed-by header could not be told" ;;
  esac
  npmrc_answer="$(npmrc_credentials "$HOME/.npmrc")"
  case "$npmrc_answer" in
    no) ok "npmrc names no credential (_auth, _authToken, _password)" ;;
    yes\ *)
      # npm logout revokes a token with its registry in front and nothing
      # else, and with an unscoped credential in the file npm runs no command
      # at all (ERR_INVALID_AUTH; npm 11.20.0): so it comes second. It is not
      # a command to paste: without --registry npm logs out of the default
      # one, whose token may be none of these, and a registry is not shown.
      npmrc_action=("npmrc has ${npmrc_answer#yes } line(s) that name a credential (_auth, _authToken or _password; not shown) — credentials do not belong there (docs/supply-chain-npm.md)"
        "edit $npmrc_path: revoke each credential that is not a //registry/:_authToken= line of its own (no registry in front, in a comment, _auth, _password), where it was issued, and delete its line"
        "for each //registry/:_authToken= line, run npm logout with --registry=https://registry/ (the one of that line): it revokes the token and deletes the line"
        "when the file names none, run chezmoi apply on this file alone, which puts the managed one back") ;;
    *)
      npmrc_action=("whether npmrc names a credential could not be told, and chezmoi apply would take away one that is still to be revoked"
        "\$ ls -ld $npmrc_path   # this user needs read permission on it, and search permission on the directories above it; then run doctor again before any chezmoi apply") ;;
  esac
fi
action_in_slot ${npmrc_action[@]+"${npmrc_action[@]}"}

# Close with the numbered list of everything reported through `action`
# (#227): what to run, and why, without re-reading the report. Printed even
# under --actions-only.
report_actions

# doctor is report-only: warnings never change the exit code.
# The only non-zero path is the policy validation at the top.
exit 0
