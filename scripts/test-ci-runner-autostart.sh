#!/usr/bin/env bash
set -euo pipefail

# Gating, content and behavior tests for the ci-runner-autostart module
# (#656 part 2): the launchd user agent
# ~/Library/LaunchAgents/local.dotfiles.ci-runner.plist and its wrapper
# ~/.config/dotfiles/ci-runner-autostart, the login start of agent-tools'
# personal-ci-runner serve. They must (1) be applied for personal and not
# for work, (2) carry the managed-by header (the doctor orphan scan keys on
# it), (3) parse as a plist with exactly the pinned keys and values (the
# launchd values were measured on 2026-11-29, docs/ci-runner-autostart.md),
# (4) keep the properties the plist is trusted for whatever the values say:
# no home path written in it, PATH with the system dirs before Homebrew (the
# runner's `env ruby` stays /usr/bin/ruby), no GH_REPO / GH_HOST, (5) leave
# ~/Library 0700 and the other agents in ~/Library/LaunchAgents untouched,
# and (6) the wrapper starts serve only after the VM's file, the runner, the
# start, the mount table, the default route, the guard's table and the VM's
# DNS check out, with the same answers doctor's CI runner VM section reads (test-lib.sh),
# and (7) a Mac on battery runs neither the VM nor serve, while a Mac
# without a battery runs serve alone, as before (#786).
# Renders into throwaway destinations; never touches the real home, never
# talks to launchd or Colima (colima and the runner are fakes).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

if ! command -v chezmoi >/dev/null 2>&1; then
  fail "chezmoi not found; ci-runner-autostart tests require it"
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  fail "python3 not found; the plist is parsed with plistlib on both CI OSes"
  exit 1
fi

# The modes below are what a stock umask gives; pin it (#332 F38).
umask 022

status=0
tmp_roots=()

# Stop every process the suite started and reap it before the fixtures go
# (#722, as #413 did for test-private-backup and test-doctor). The hang
# cases start the wrapper in the background (w_start_bg) and reap it only on
# their normal path; a background job of a non-interactive shell ignores the
# suite's INT, and the fake `colima start` of start-hang ignores TERM, so an
# interrupted run left the wrapper running (up to its 600 s start deadline)
# against a removed fixture.
#
# A fake can also outlive its parent: the fake colima of case 6o2 starts
# `stubborn` (which ignores TERM) in the background and exits, so `stubborn`
# is no longer a descendant anything here can walk, and only the wrapper's
# Perl ends it (TERM to the group, then KILL 0.2 s later). So the background
# wrapper is first asked to stop and given time to finish that, then every
# child is stopped, then whatever still runs from a fixture root (by its path
# on the command line) before the root goes (Codex review, PR #728). Each
# step goes on when the one before fails (set -e must not cut the cleanup or
# the signal re-sent after it).
# ere_escape TEXT — TEXT with the characters an ERE gives meaning to escaped,
# for a pgrep / pkill -f pattern built from a fixture path (a TMPDIR may hold
# "+" or "|"; Codex review, PR #728).
# Fails (and prints nothing) when the escape fails or comes out empty: an
# empty pattern would match every command line, so callers skip the search.
ere_escape() {
  local escaped
  escaped="$(printf '%s' "$1" | sed 's#[][\\.*^$+?(){}|]#\\&#g')" || return 1
  [[ -n "$escaped" ]] || return 1
  printf '%s' "$escaped"
}
w_pid=""
# PIDs a case recorded when it started something it detaches from (the
# orphan case below), stopped by PID too, in case pgrep cannot list them.
known_pids=()
cleanup() {
  local dir tries pid pattern
  # TERM only a wrapper that is still a running job of this shell (w_pid is
  # cleared when a case reaps it, and set here before the traps, so an
  # inherited or stale value is never signalled). jobs -p needs no pgrep, so
  # the wrapper gets its TERM (and ends its fakes' group itself) even where
  # pgrep cannot list processes (Codex review, PR #728).
  if [[ -n "$w_pid" ]] && jobs -p 2>/dev/null | grep -Fxq -- "$w_pid"; then
    kill -TERM "$w_pid" 2>/dev/null || true
    for ((tries = 0; tries < 25; tries++)); do
      kill -0 "$w_pid" 2>/dev/null || break
      sleep 0.2 || break
    done
  fi
  stop_child_trees || true
  for pid in "${known_pids[@]:-}"; do
    [[ -n "$pid" && "$pid" != "$$" ]] && { kill_tree "$pid" || true; }
  done
  for dir in "${tmp_roots[@]:-}"; do
    [[ -n "$dir" ]] || continue
    if pattern="$(ere_escape "$dir/")"; then
      for pid in $(pgrep -f "$pattern" 2>/dev/null || true); do
        [[ "$pid" == "$$" ]] || kill_tree "$pid" || true
      done
    fi
    chmod -R u+rwx "$dir" 2>/dev/null || true
    rm -rf "$dir" 2>/dev/null || true
  done
  return 0
}
interrupt_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-runner-autostart-interrupt.XXXXXX")"
tmp_roots+=("$interrupt_root")
on_suite_exit 'trap "" INT TERM; cleanup'
trap 'trap "" INT TERM; cleanup; trap - INT; kill -INT $$' INT
trap 'trap "" INT TERM; cleanup; trap - TERM; kill -TERM $$' TERM
[[ -z "${SUITE_INTERRUPT_CUE:-}" ]] || suite_interrupt_inner "$SUITE_INTERRUPT_CUE" "$interrupt_root"
# The traps above, checked by interrupting a run of this suite (#722). Run
# once, from the outer run only (an inner run stops at the line above).
if [[ -z "${CI_RUNNER_AUTOSTART_TEST_INNER:-}" ]]; then
  if check_suite_interrupt "${BASH_SOURCE[0]}" "$interrupt_root" CI_RUNNER_AUTOSTART_TEST_INNER=1; then
    ok "test passed: a suite interrupted while background cases run stops their whole trees and removes its fixture"
  else
    fail "test failed: an interrupted suite left processes behind or kept its fixture"
    status=1
  fi
fi

# The cleanup also stops a fake that outlived its parent (case 6o2's
# `stubborn`, reparented when the fake colima exits): run it in a shell of its
# own on a root that holds such an orphan, which ignores TERM.
orphan_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-runner-autostart-orphan.XXXXXX")"
tmp_roots+=("$orphan_root")
orphan_sleep="3000.$RANDOM$RANDOM"
# The orphan records its PID and its child's, so they can be stopped by PID
# when pgrep cannot list processes (Codex review, PR #728).
cat > "$orphan_root/stubborn" <<'SH'
#!/bin/sh
trap '' TERM
printf '%s\n' "$$" > "$1.pid"
while :; do
  sleep "$2" &
  printf '%s\n' "$!" > "$1.child"
  : > "$1"
  wait "$!"
done
SH
chmod +x "$orphan_root/stubborn"
# From the start until both PIDs are known, an INT or TERM is held and sent
# again right after: the detached pair is no descendant of the suite, so a
# cleanup in that window could not find them where pgrep fails.
orphan_held=""
trap 'orphan_held=INT' INT
trap 'orphan_held=TERM' TERM
# The starter's status is kept: when it is interrupted too (Ctrl-C reaches
# the whole foreground group), set -e must not leave before the PIDs are
# recorded and the held signal is sent again (Codex review, PR #728).
orphan_start_rc=0
sh -c '"$1" "$2" "$3" & exit 0' sh "$orphan_root/stubborn" "$orphan_root/ready" "$orphan_sleep" || orphan_start_rc=$?
# The PIDs are read with the read builtin, not a command substitution: a
# TERM to the whole group would end that subshell too, and set -e would then
# leave before the PIDs are recorded (Codex review, PR #728).
orphan_pid="" orphan_child=""
for ((orphan_try = 0; orphan_try < 50; orphan_try++)); do
  if [[ -e "$orphan_root/ready" ]]; then
    [[ -n "$orphan_pid" ]] || read -r orphan_pid < "$orphan_root/ready.pid" 2>/dev/null || true
    [[ -n "$orphan_child" ]] || read -r orphan_child < "$orphan_root/ready.child" 2>/dev/null || true
    [[ -n "$orphan_pid" && -n "$orphan_child" ]] && break
  fi
  sleep 0.1 || true
done
known_pids+=("$orphan_pid" "$orphan_child")
trap 'trap "" INT TERM; cleanup; trap - INT; kill -INT $$' INT
trap 'trap "" INT TERM; cleanup; trap - TERM; kill -TERM $$' TERM
[[ -z "$orphan_held" ]] || kill "-$orphan_held" "$$"
# pgrep_absent PATTERN — pgrep found no match (exit 1), not that it failed.
pgrep_absent() {
  local rc=0
  pgrep -f "$1" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 1 ]]
}
orphan_ok=0
if orphan_pattern="$(ere_escape "$orphan_root/stubborn")" \
  && orphan_sleep_pattern="^sleep $(ere_escape "$orphan_sleep")\$" \
  && [[ "$orphan_pid" =~ ^[0-9]+$ && "$orphan_child" =~ ^[0-9]+$ ]] \
  && kill -0 "$orphan_pid" 2>/dev/null && kill -0 "$orphan_child" 2>/dev/null \
  && pgrep -f "$orphan_pattern" >/dev/null 2>&1 && pgrep -f "$orphan_sleep_pattern" >/dev/null 2>&1; then
  # The cleanup runs in a shell of its own, without the recorded PIDs: it
  # must find the orphan by its path and stop it with its child.
  if env LIB="$SCRIPT_DIR/lib-policy.sh" TESTLIB="$SCRIPT_DIR/test-lib.sh" ROOT="$orphan_root" \
      CLEANUP_DEF="$(declare -f ere_escape cleanup)" bash -c '
        source "$LIB"; source "$TESTLIB"; eval "$CLEANUP_DEF"
        tmp_roots=("$ROOT"); w_pid=""; known_pids=(); cleanup' \
    && [[ ! -e "$orphan_root" ]]; then
    # A KILLed process is a zombie until it is reaped, and kill -0 still
    # finds a zombie: give that a moment (as check_suite_interrupt does).
    for ((orphan_try = 0; orphan_try < 50; orphan_try++)); do
      if ! kill -0 "$orphan_pid" 2>/dev/null && ! kill -0 "$orphan_child" 2>/dev/null \
        && pgrep_absent "$orphan_pattern" && pgrep_absent "$orphan_sleep_pattern"; then
        orphan_ok=1
        break
      fi
      sleep 0.1 || true
    done
  fi
fi
if [[ "$orphan_ok" -eq 1 ]]; then
  ok "test passed: the cleanup stops a fake that outlived its parent, with its child, and removes the fixture root"
else
  for pid in "$orphan_pid" "$orphan_child"; do
    [[ "$pid" =~ ^[0-9]+$ ]] && { kill -KILL "$pid" 2>/dev/null || true; }
  done
  printf 'starter exit %s, pids %s %s\n' "$orphan_start_rc" "${orphan_pid:-?}" "${orphan_child:-?}" >&2
  fail "test failed: the cleanup left a fake that outlived its parent (or its child), or kept the fixture root"
  status=1
fi
# Both are gone now (stopped above either way): forget the PIDs, which the
# system may hand to another process before the suite ends.
known_pids=()

plist_rel="Library/LaunchAgents/local.dotfiles.ci-runner.plist"
wrapper_rel=".config/dotfiles/ci-runner-autostart"
expected_plist='{"AbandonProcessGroup": true, "EnvironmentVariables": {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"}, "ExitTimeOut": 90, "KeepAlive": true, "Label": "local.dotfiles.ci-runner", "ProgramArguments": ["/bin/sh", "-c", "exec \"$HOME/.config/dotfiles/ci-runner-autostart\""], "RunAtLoad": true, "ThrottleInterval": 60}'

# plist_json FILE — the plist as one JSON line with sorted keys.
plist_json() {
  python3 -I -c 'import json, plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(json.dumps(plistlib.load(f), sort_keys=True))' "$1"
}

section "ci-runner-autostart: managed set per profile"

# 1) personal applies both files over a home whose ~/Library is 0700 with
#    another agent in LaunchAgents (0755 here, as many Macs have it); work
#    does not, and files of its own at the same paths stay byte-identical.
personal_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-runner-autostart-personal.XXXXXX")"
tmp_roots+=("$personal_root")
personal_home="$personal_root/home"
mkdir -p "$personal_home/Library/LaunchAgents" "$personal_root/seed"
chmod 700 "$personal_home/Library"
chmod 755 "$personal_home/Library/LaunchAgents"
printf '<plist version="1.0"><dict/></plist>\n' > "$personal_root/seed/other.plist"
cp "$personal_root/seed/other.plist" "$personal_home/Library/LaunchAgents/com.example.other.plist"
if ! render_profile_into "$DOTFILES_ROOT" "$personal_root" personal; then
  fail "test failed: personal apply did not render"
  exit 1
fi
plist="$personal_home/$plist_rel"
wrapper="$personal_home/$wrapper_rel"
if [[ -f "$plist" && -f "$wrapper" ]]; then
  ok "test passed: personal applies $plist_rel and $wrapper_rel"
else
  fail "test failed: personal did not apply $plist_rel and $wrapper_rel"
  exit 1
fi

work_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-runner-autostart-work.XXXXXX")"
tmp_roots+=("$work_root")
mkdir -p "$work_root/home/Library/LaunchAgents" "$work_root/home/.config/dotfiles"
printf 'own plist\n' > "$work_root/own-plist"
printf 'own wrapper\n' > "$work_root/own-wrapper"
cp "$work_root/own-plist" "$work_root/home/$plist_rel"
cp "$work_root/own-wrapper" "$work_root/home/$wrapper_rel"
if ! render_profile_into "$DOTFILES_ROOT" "$work_root" work; then
  fail "test failed: work apply did not render"
  exit 1
fi
if cmp -s "$work_root/own-plist" "$work_root/home/$plist_rel" \
  && cmp -s "$work_root/own-wrapper" "$work_root/home/$wrapper_rel"; then
  ok "test passed: work leaves files of its own at both paths untouched (module not listed)"
else
  fail "test failed: work apply changed an unmanaged plist or wrapper although it does not list ci-runner-autostart"
  status=1
fi

section "ci-runner-autostart: plist content"

# 2) The header (doctor's orphan scan searches the whole file; an XML
#    comment cannot come before the XML declaration, so it is on line 2).
if sed -n 2p "$plist" | grep -Fq "Managed by chezmoi"; then
  ok "test passed: the plist carries the managed-by header after the XML declaration"
else
  fail "test failed: the plist must carry the managed-by header on line 2 (doctor orphan scan)"
  status=1
fi

# 3) Exactly the pinned keys and values. A change here is a change of the
#    launchd job; measure it first (docs/ci-runner-autostart.md).
if got="$(plist_json "$plist" 2>&1)" && [[ "$got" == "$expected_plist" ]]; then
  ok "test passed: parses as a plist with exactly the pinned keys (KeepAlive, ThrottleInterval 60, ExitTimeOut 90, AbandonProcessGroup)"
else
  printf 'expected:\n%s\nactual:\n%s\n' "$expected_plist" "${got:-<no output>}" >&2
  fail "test failed: the plist does not parse or drifted from the pinned keys"
  status=1
fi
if command -v plutil >/dev/null 2>&1; then
  if plutil -lint "$plist" >/dev/null; then
    ok "test passed: plutil -lint accepts the plist"
  else
    fail "test failed: plutil -lint rejects the plist"
    status=1
  fi
fi

# 4) The properties the plist is trusted for, each on its own.
# 4a) No home path: launchd gives the agent its HOME, so the file is the
#     same on every machine and needs no XML escaping of a path.
if ! grep -Fq "$personal_home" "$plist"; then
  ok "test passed: the plist holds no home path"
else
  fail "test failed: the plist must not hold the home path (the wrapper path is built from launchd's HOME)"
  status=1
fi
# 4b) PATH: the system dirs come before Homebrew, so the runner's
#     `#!/usr/bin/env ruby` stays /usr/bin/ruby (the Ruby it runs with today)
#     while gh, docker and colima come from Homebrew.
path_value="$(python3 -I -c 'import plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(plistlib.load(f)["EnvironmentVariables"]["PATH"])' "$plist")"
case ":$path_value:" in
  *:/usr/bin:*:/opt/homebrew/bin:*)
    ok "test passed: PATH puts /usr/bin before /opt/homebrew/bin"
    ;;
  *)
    fail "test failed: PATH must put /usr/bin before /opt/homebrew/bin (got $path_value)"
    status=1
    ;;
esac
# 4c) No GH_REPO / GH_HOST: serve refuses to run with either set, and
#     neither may point gh at another repository.
if ! grep -Eq 'GH_REPO|GH_HOST' "$plist"; then
  ok "test passed: the plist sets neither GH_REPO nor GH_HOST"
else
  fail "test failed: the plist must not set GH_REPO or GH_HOST"
  status=1
fi

section "ci-runner-autostart: modes and neighbours"

# 5) ~/Library stays 0700 (macOS's own mode; a plain source directory would
#    make chezmoi loosen it to 0755, measured). LaunchAgents is 0700 after
#    apply (private_), the plist 0644, the wrapper 0755, and the other agent
#    is byte-identical.
if [[ "$(file_mode "$personal_home/Library")" == "700" \
  && "$(file_mode "$personal_home/Library/LaunchAgents")" == "700" \
  && "$(file_mode "$plist")" == "644" \
  && "$(file_mode "$wrapper")" == "755" ]]; then
  ok "test passed: ~/Library and LaunchAgents 0700, the plist 0644, the wrapper 0755"
else
  fail "test failed: modes Library/LaunchAgents/plist/wrapper = $(file_mode "$personal_home/Library")/$(file_mode "$personal_home/Library/LaunchAgents")/$(file_mode "$plist")/$(file_mode "$wrapper"), want 700/700/644/755"
  status=1
fi
if cmp -s "$personal_root/seed/other.plist" "$personal_home/Library/LaunchAgents/com.example.other.plist"; then
  ok "test passed: another agent in LaunchAgents survives apply byte-identical"
else
  fail "test failed: apply touched another agent in ~/Library/LaunchAgents"
  status=1
fi
fresh_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-runner-autostart-fresh.XXXXXX")"
tmp_roots+=("$fresh_root")
if render_profile_into "$DOTFILES_ROOT" "$fresh_root" personal \
  && [[ "$(file_mode "$fresh_root/home/Library")" == "700" ]]; then
  ok "test passed: a home without ~/Library gets it 0700"
else
  fail "test failed: a home without ~/Library must get it 0700"
  status=1
fi

section "ci-runner-autostart: wrapper"

# 6) The wrapper, as applied, against a fake colima (answers from files,
#    logs every call) and a fake runner (records its argv). The HOME holds
#    the managed VM file from the same render, so the guard's table can also
#    be taken from the managed provision script.
w_home="$personal_home"
w_state="$personal_root/wstate"
w_bin="$personal_root/wbin"
w_runner="$w_home/.claude/agent-tools/scripts/personal-ci-runner"
w_log="$w_home/Library/Logs/dotfiles-ci-runner.log"
w_tmp="$personal_root/wtmp"
mkdir -p "$w_state" "$w_bin" "${w_runner%/*}" "$w_home/Library/Logs" "$w_tmp"
cat > "$w_bin/colima" <<SH
#!/bin/sh
d=$(shell_single_quote "$w_state")
printf 'colima %s\n' "\$*" >> "\$d/calls"
case "\$*" in
  "start --profile ci --save-config=false")
    [ -e "\$d/start-hang" ] && { trap '' TERM; while :; do sleep 1; done; }
    # The plug is pulled while the VM starts.
    [ -e "\$d/start-unplugs" ] && mv "\$d/start-unplugs" "\$d/power"
    exit "\$(cat "\$d/start-rc")"
    ;;
  "stop --profile ci") exit "\$(cat "\$d/stop-rc")" ;;
  "ssh --profile ci -- mount") n=mount ;;
  "ssh --profile ci -- ip -4 route show default") n=route ;;
  "ssh --profile ci -- sudo -n nft list table inet dotfiles_ci_guard") n=nft ;;
  "ssh --profile ci -- sh -c "*) n=dns ;;
  *) exit 97 ;;
esac
# A hung read that, like colima (a Go program), shrugs off ALRM and TERM:
# only the KILL to its process group ends it.
[ -e "\$d/\$n-hang" ] && { trap '' ALRM TERM; while :; do sleep 1; done; }
# A read that leaves a grandchild holding its output open.
[ -e "\$d/\$n-linger" ] && $(shell_single_quote "$w_bin/linger") &
# ... and one whose grandchild also shrugs off TERM (the read waits until
# the grandchild has set its trap, so the TERM cannot come first).
if [ -e "\$d/\$n-stubborn" ]; then
  rm -f "\$d/stubborn-ready"
  $(shell_single_quote "$w_bin/stubborn") "\$d/stubborn-ready" &
  i=0
  while [ ! -e "\$d/stubborn-ready" ] && [ "\$i" -lt 50 ]; do sleep 0.1; i=\$((i + 1)); done
fi
[ -e "\$d/\$n-out" ] && cat "\$d/\$n-out"
exit "\$(cat "\$d/\$n-rc")"
SH
chmod +x "$w_bin/colima"
printf '#!/bin/sh\nsleep 30\n' > "$w_bin/linger"
printf '#!/bin/sh\ntrap "" TERM\n: > "$1"\nwhile :; do sleep 1; done\n' > "$w_bin/stubborn"
chmod +x "$w_bin/linger" "$w_bin/stubborn"
# With serve-hold there, serve runs until its TERM (the shell takes it
# within 0.2s) and records it, as the real one ends in order.
cat > "$w_runner" <<SH
#!/bin/sh
d=$(shell_single_quote "$w_state")
printf '%s\n' "\$\$" > "\$d/runner-pid"
printf '%s\n' "\$*" > "\$d/runner-argv"
[ -e "\$d/serve-hold" ] || exit 0
trap 'echo TERM >> "\$d/serve-end"; exit 0' TERM
while [ -e "\$d/serve-hold" ]; do sleep 0.2; done
SH
chmod +x "$w_runner"
mkdir -p "$w_home/.config/agent-tools"
printf '{}\n' > "$w_home/.config/agent-tools/ci-runner.json"
# What pmset -g ps prints: a desktop, a laptop on power, one on battery.
w_power_none="Now drawing from 'AC Power'"
w_power_ac="$w_power_none"$'\n'" -InternalBattery-0 (id=1234567)	80%; charging; 1:02 remaining present: true"
w_power_battery="Now drawing from 'Battery Power'"$'\n'" -InternalBattery-0 (id=1234567)	80%; discharging; 5:02 remaining present: true"
cat > "$w_bin/pmset" <<SH
#!/bin/sh
d=$(shell_single_quote "$w_state")
[ "\$*" = "-g ps" ] || exit 97
echo x >> "\$d/power-reads"
[ -e "\$d/power" ] || exit 1
cat "\$d/power"
SH
cat > "$w_bin/caffeinate" <<SH
#!/bin/sh
printf '%s\n' "\$*" > $(shell_single_quote "$w_state/caffeinate-argv")
SH
chmod +x "$w_bin/pmset" "$w_bin/caffeinate"
# w_power TEXT — what pmset answers from now on (put in place at once).
w_power() {
  printf '%s\n' "$1" > "$w_state/power.new"
  mv "$w_state/power.new" "$w_state/power"
}
w_nft_from_script="$(yq -r '.provision[0].script' "$w_home/.colima/ci/colima.yaml" | sed -n '/^table inet dotfiles_ci_guard {$/,/^}$/p')"
w_start_call='colima start --profile ci --save-config=false'
w_stop_call='colima stop --profile ci'
w_mount_call='colima ssh --profile ci -- mount'
w_route_call='colima ssh --profile ci -- ip -4 route show default'
w_nft_call='colima ssh --profile ci -- sudo -n nft list table inet dotfiles_ci_guard'
w_dns_call="colima ssh --profile ci -- sh -c $ci_vm_dns_script"

# w_healthy — a guarded VM, the same answers as doctor's CV-1 (test-lib.sh).
w_healthy() {
  printf '0' > "$w_state/start-rc"
  printf '0' > "$w_state/stop-rc"
  w_power "$w_power_none"
  printf '%s\n' "$ci_vm_mount_healthy" > "$w_state/mount-out"
  printf '0' > "$w_state/mount-rc"
  printf '%s\n' "$ci_vm_route_healthy" > "$w_state/route-out"
  printf '0' > "$w_state/route-rc"
  printf '%s\n' "$ci_vm_nft_measured" > "$w_state/nft-out"
  printf '0' > "$w_state/nft-rc"
  printf '%s\n' "$ci_vm_dns_healthy" > "$w_state/dns-out"
  printf '0' > "$w_state/dns-rc"
  : > "$w_state/calls"
  rm -f "$w_state/runner-argv" "$w_log" "$w_state/mount-hang" "$w_state/start-hang" "$w_state/mount-linger" "$w_state/mount-stubborn" \
    "$w_state/runner-pid" "$w_state/serve-hold" "$w_state/serve-end" "$w_state/caffeinate-argv" "$w_state/power-reads" "$w_state/start-unplugs"
}
# w_run — the applied wrapper with the fake colima first on PATH.
w_run() {
  HOME="$w_home" TMPDIR="$w_tmp" PATH="$w_bin:/usr/bin:/bin:/usr/sbin:/sbin" /bin/bash "$wrapper" </dev/null
}
# w_start_bg — the same in the background as a simple command, so that $!
# is the wrapper itself (a signal sent to $! reaches the wrapper).
# w_path_first goes before the fakes on its PATH ("dir:" or empty).
w_path_first=""
w_start_bg() {
  HOME="$w_home" TMPDIR="$w_tmp" PATH="$w_path_first$w_bin:/usr/bin:/bin:/usr/sbin:/sbin" /bin/bash "$wrapper" </dev/null &
  w_pid=$!
}
# w_watch SECONDS — wait for the background wrapper at most SECONDS; set
# w_rc to its exit status, or to "hung" (then KILL it and the fakes).
w_watch() {
  local limit="$1" from=$SECONDS
  while kill -0 "$w_pid" 2>/dev/null && (( SECONDS - from < limit )); do
    sleep 1
  done
  w_rc=0
  if kill -0 "$w_pid" 2>/dev/null; then
    kill -KILL "$w_pid" 2>/dev/null || true
    wait "$w_pid" 2>/dev/null || true
    w_rc=hung
  else
    wait "$w_pid" || w_rc=$?
  fi
  w_pid=""
}
# w_leftovers — KILL what is left of the fakes; 0 when nothing was left.
# A pattern that could not be built, or a pkill that failed (exit 2 or more),
# counts as "something may be left": the check could not be made (Codex
# review, PR #728).
w_leftovers() {
  local left=0 pattern name rc
  for name in colima linger stubborn; do
    if ! pattern="$(ere_escape "$w_bin/$name")"; then
      left=1
      continue
    fi
    rc=0
    pkill -KILL -f "$pattern" 2>/dev/null || rc=$?
    [[ "$rc" -eq 1 ]] || left=1
  done
  return "$left"
}
# w_calls_are LINE... — the fake colima saw exactly these calls, in order.
w_calls_are() {
  [[ "$(cat "$w_state/calls")" == "$(printf '%s\n' "$@" | sed '/^$/d')" ]]
}
# w_refuses LABEL LOG_TEXT CALL... — the wrapper exits 1 without starting
# the runner, logs LOG_TEXT, and made exactly CALL... (none when empty).
w_refuses() {
  local label="$1" text="$2" rc=0
  shift 2
  w_run || rc=$?
  if [[ "$rc" -eq 1 && ! -e "$w_state/runner-argv" ]] \
    && grep -Fq "ci-runner-autostart: $text" "$w_log" \
    && w_calls_are "$@"; then
    ok "test passed: wrapper $label -> exit 1, serve not started"
  else
    printf 'rc=%s\ncalls:\n%s\nlog:\n%s\n' "$rc" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
    fail "test failed: wrapper $label must exit 1 without starting serve, logging: $text"
    status=1
  fi
}

# 6a) A guarded VM that resolves names -> start, the four reads in order,
#     then exec serve.
w_healthy
w_rc=0
w_run || w_rc=$?
if [[ "$w_rc" -eq 0 && "$(cat "$w_state/runner-argv" 2>/dev/null)" == "serve" ]] \
  && w_calls_are "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call" "$w_dns_call" \
  && [[ ! -e "$w_state/caffeinate-argv" && "$(grep -c . "$w_state/power-reads")" -eq 1 ]] \
  && grep -Fq "starting personal-ci-runner serve" "$w_log"; then
  ok "test passed: wrapper on a guarded VM -> colima start, the four reads, then exec personal-ci-runner serve"
else
  printf 'rc=%s\ncalls:\n%s\nlog:\n%s\n' "$w_rc" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
  fail "test failed: wrapper on a guarded VM must start the VM, read it four times and exec serve"
  status=1
fi
# 6b) The guard's table as the managed provision script writes it -> serve.
w_healthy
printf '%s\n' "$w_nft_from_script" > "$w_state/nft-out"
w_rc=0
w_run || w_rc=$?
if [[ "$(grep -c . <<< "$w_nft_from_script")" == "7" && "$w_rc" -eq 0 \
  && "$(cat "$w_state/runner-argv" 2>/dev/null)" == "serve" ]]; then
  ok "test passed: wrapper accepts the guard's table as the managed provision script writes it"
else
  fail "test failed: wrapper must accept the guard's 7-line table from the managed provision script"
  status=1
fi
# 6c) The managed VM file missing -> nothing started (a start without it
#     makes a VM on Colima's defaults, $HOME shared writable).
w_healthy
mv "$w_home/.colima/ci/colima.yaml" "$w_state/colima.yaml.aside"
w_refuses "without the managed VM file" "not starting: the managed VM file"
mv "$w_state/colima.yaml.aside" "$w_home/.colima/ci/colima.yaml"
# 6d) The runner missing -> nothing started.
w_healthy
mv "$w_runner" "$w_state/runner.aside"
w_refuses "without the runner" "not starting: the runner"
mv "$w_state/runner.aside" "$w_runner"
# 6d2) No runner config -> nothing started, exit 0 and not a line in the log:
#      the VM of a Mac that serves no repo stays down (#786), and launchd
#      starts the wrapper every 60s there (#815). The same when the other two
#      files, or the config's directory, are missing as well. A config that is
#      no regular file, or whose directory cannot be searched or is a file,
#      is refused with a reason (Codex review, PR #824).
w_config="$w_home/.config/agent-tools/ci-runner.json"
mv "$w_config" "$w_state/config.aside"
for w_label in alone "with the managed VM file and the runner gone too" "with its directory gone too"; do
  w_healthy
  case "$w_label" in
    *"the runner"*)
      mv "$w_home/.colima/ci/colima.yaml" "$w_state/colima.yaml.aside"
      mv "$w_runner" "$w_state/runner.aside"
      ;;
    *directory*) mv "${w_config%/*}" "$w_state/config-dir.aside" ;;
  esac
  w_rc=0
  w_run || w_rc=$?
  case "$w_label" in
    *"the runner"*)
      mv "$w_state/colima.yaml.aside" "$w_home/.colima/ci/colima.yaml"
      mv "$w_state/runner.aside" "$w_runner"
      ;;
    *directory*) mv "$w_state/config-dir.aside" "${w_config%/*}" ;;
  esac
  if [[ "$w_rc" -eq 0 && ! -e "$w_state/runner-argv" && ! -s "$w_log" ]] && w_calls_are ""; then
    ok "test passed: wrapper without the runner's config, $w_label -> exit 0, nothing started, nothing logged"
  else
    printf 'rc=%s\ncalls:\n%s\nlog:\n%s\n' "$w_rc" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
    fail "test failed: wrapper without the runner's config, $w_label, must exit 0 without a start or a log line"
    status=1
  fi
done
w_unreachable="not starting: the runner's config $w_config is not a regular file this user can reach"
for w_label in directory "dangling symlink"; do
  w_healthy
  if [[ "$w_label" == directory ]]; then mkdir "$w_config"; else ln -s "$w_state/nowhere" "$w_config"; fi
  w_refuses "with a $w_label for the runner's config" "$w_unreachable"
  if [[ "$w_label" == directory ]]; then rmdir "$w_config"; else rm -f "$w_config"; fi
done
w_healthy
mv "${w_config%/*}" "$w_state/config-dir.aside"
: > "${w_config%/*}"
w_refuses "with a file where the config's directory belongs" "$w_unreachable"
rm -f "${w_config%/*}"
mv "$w_state/config-dir.aside" "${w_config%/*}"
if [[ "$(id -u)" != 0 ]]; then # root searches it anyway
  w_healthy
  chmod 000 "${w_config%/*}"
  w_refuses "with a config directory it cannot search" "$w_unreachable"
  chmod 755 "${w_config%/*}"
fi
mv "$w_state/config.aside" "$w_config"
# 6e) colima start fails -> no read, no serve.
w_healthy
printf '1' > "$w_state/start-rc"
w_refuses "when colima start fails" "not starting serve: colima start --profile ci failed (exit 1)" "$w_start_call"
# 6f) A host share of any shape -> no serve.
w_healthy
printf '%s\n%s\n' "$ci_vm_mount_healthy" 'mount0 on /Users/someone type virtiofs (rw,relatime)' > "$w_state/mount-out"
w_refuses "with a host share" "not starting serve: the VM shares 1 host directory" "$w_start_call" "$w_mount_call"
# 6g) A mount table without the root filesystem's line -> no serve.
w_healthy
: > "$w_state/mount-out"
w_refuses "with an empty mount table" "not starting serve: the VM's mount table has no root filesystem line" "$w_start_call" "$w_mount_call"
# 6h) The mount table unreadable -> no serve.
w_healthy
printf '255' > "$w_state/mount-rc"
w_refuses "when the mount table cannot be read" "not starting serve: the VM's mount table could not be read" "$w_start_call" "$w_mount_call"
# 6i) Two default routes -> no serve (traffic may leave by the other).
w_healthy
printf '%s\n%s\n' "$ci_vm_route_healthy" 'default via 10.0.0.1 dev eth1' > "$w_state/route-out"
w_refuses "with two default routes" "not starting serve: the VM's default route is not one gateway address" "$w_start_call" "$w_mount_call" "$w_route_call"
# 6j) The guard's table missing -> no serve.
w_healthy
printf '1' > "$w_state/nft-rc"
: > "$w_state/nft-out"
w_refuses "without the guard's table" "not starting serve: the guard's nftables table is not in the VM" "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call"
# 6k) A table with an accept before the drop -> no serve.
w_healthy
printf '%s\n' "$ci_vm_nft_measured" | awk '/ip daddr/ { print "\t\tip daddr 192.168.5.2 accept" } { print }' > "$w_state/nft-out"
w_refuses "with another rule in the guard's table" "not starting serve: the guard's nftables table is not the one the managed file writes" "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call"
# 6l) The VM's gateway moved, the table still drops the old address.
w_healthy
printf '%s\n' 'default via 192.168.5.9 dev eth0 proto dhcp' > "$w_state/route-out"
w_refuses "when the table drops another address than the gateway" "not starting serve: the guard's nftables table is not the one the managed file writes" "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call"
# 6l2) The VM resolves no name, or only its own (#710) -> no serve, and the
#      log says which side is down.
w_healthy
printf 'none\n' > "$w_state/dns-out"
w_refuses "when the VM resolves no names" "not starting serve: the VM resolves no names" "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call" "$w_dns_call"
w_healthy
printf 'colima.internal\n' > "$w_state/dns-out"
w_refuses "when only the VM's own name resolves" "not starting serve: the VM's DNS server answers but github.com does not resolve" "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call" "$w_dns_call"
# 6l3) The DNS check itself failing or answering something else -> no serve,
#      and the log does not claim the DNS is down.
w_healthy
printf '1' > "$w_state/dns-rc"
: > "$w_state/dns-out"
w_refuses "when the DNS check cannot be run" "not starting serve: the VM's DNS could not be read (exit 1)" "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call" "$w_dns_call"
w_healthy
printf 'hello\n' > "$w_state/dns-out"
w_refuses "with an unexpected DNS answer" "not starting serve: the VM's DNS check gave an unexpected answer" "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call" "$w_dns_call"
# 6x) The answers doctor must judge the same way (#721, test-lib.sh's
#     ci_vm_case table; test-doctor.sh CV-14 runs doctor on every entry):
#     pass -> exit 0 and serve; refuse -> exit 1 and no serve.
for w_i in "${!ci_vm_case_labels[@]}"; do
  w_healthy
  printf '%s\n' "${ci_vm_case_mounts[$w_i]}" > "$w_state/mount-out"
  printf '%s\n' "${ci_vm_case_routes[$w_i]}" > "$w_state/route-out"
  printf '%s\n' "${ci_vm_case_nfts[$w_i]}" > "$w_state/nft-out"
  printf '%s\n' "${ci_vm_case_dns[$w_i]}" > "$w_state/dns-out"
  w_rc=0
  w_run || w_rc=$?
  if [[ "$w_rc" -eq 0 && "$(cat "$w_state/runner-argv" 2>/dev/null)" == "serve" ]]; then
    w_verdict=pass
  elif [[ "$w_rc" -eq 1 && ! -e "$w_state/runner-argv" ]]; then
    w_verdict=refuse
  else
    w_verdict="exit $w_rc"
  fi
  if [[ "$w_verdict" == "${ci_vm_case_verdicts[$w_i]}" ]]; then
    ok "test passed: wrapper ${ci_vm_case_labels[$w_i]} -> $w_verdict, as doctor judges it"
  else
    printf 'calls:\n%s\nlog:\n%s\n' "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
    fail "test failed: wrapper ${ci_vm_case_labels[$w_i]} -> want ${ci_vm_case_verdicts[$w_i]} (doctor's verdict), got $w_verdict"
    status=1
  fi
done
# 6m) A read that hangs and ignores ALRM and TERM -> the 60s deadline (held
#     by bounded_pl's perl parent, which KILLs the read's process group)
#     ends it: exit 1, serve not started, and no read left running. alarm
#     alone would not do: colima carries on through a SIGALRM (measured).
#     The wrapper runs under a 120s watch, so a deadline that does not fire
#     fails the case instead of hanging the suite.
w_healthy
: > "$w_state/mount-hang"
w_started=$SECONDS
w_start_bg
w_watch 120
w_took=$((SECONDS - w_started))
w_left=0
w_leftovers || w_left=1
if [[ "$w_rc" == "1" && ! -e "$w_state/runner-argv" && "$w_left" -eq 0 ]] \
  && [[ "$w_took" -ge 60 && "$w_took" -le 90 ]] \
  && grep -Fq "ci-runner-autostart: not starting serve: the VM's mount table did not answer within 60s" "$w_log" \
  && w_calls_are "$w_start_call" "$w_mount_call"; then
  ok "test passed: wrapper with a hung mount read -> the deadline ends it (${w_took}s), exit 1, serve not started, no process left"
else
  printf 'rc=%s took=%ss left=%s\ncalls:\n%s\nlog:\n%s\n' "$w_rc" "$w_took" "$w_left" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
  fail "test failed: a hung mount read must end at its 60s deadline with exit 1, no serve and no process left"
  status=1
fi
# 6n) TERM to the wrapper while colima start hangs (and ignores TERM): the
#     wrapper passes the signal to perl, which TERMs and then KILLs the
#     start's group. The wrapper ends with 143 within seconds, serve not
#     started, nothing of the start left (a bootout must not leave a start
#     running into the next bootstrap; Codex review, PR #664).
w_healthy
: > "$w_state/start-hang"
w_start_bg
w_from=$SECONDS
until grep -Fq "$w_start_call" "$w_state/calls" 2>/dev/null || (( SECONDS - w_from >= 10 )); do
  sleep 0.1
done
w_started=$SECONDS
kill -TERM "$w_pid" 2>/dev/null || true
w_watch 30
w_took=$((SECONDS - w_started))
w_left=0
w_leftovers || w_left=1
if [[ "$w_rc" == "143" && ! -e "$w_state/runner-argv" && "$w_left" -eq 0 && "$w_took" -le 10 ]] \
  && grep -Fq "ci-runner-autostart: stopped by a signal before serve started" "$w_log" \
  && w_calls_are "$w_start_call"; then
  ok "test passed: TERM during a hung colima start -> the wrapper ends (${w_took}s) with 143, serve not started, nothing left"
else
  printf 'rc=%s took=%ss left=%s\ncalls:\n%s\nlog:\n%s\n' "$w_rc" "$w_took" "$w_left" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
  fail "test failed: TERM during colima start must end the wrapper with 143 within seconds and leave nothing of the start"
  status=1
fi
# 6o) A read whose grandchild keeps its output open past the read's end:
#     the answer is a file, so the wrapper goes on as soon as the read
#     exits (not at the deadline), starts serve, and the grandchild left in
#     the read's group is stopped.
w_healthy
: > "$w_state/mount-linger"
w_started=$SECONDS
w_start_bg
w_watch 30
w_took=$((SECONDS - w_started))
sleep 1
w_left=0
w_leftovers || w_left=1
if [[ "$w_rc" == "0" && "$(cat "$w_state/runner-argv" 2>/dev/null)" == "serve" && "$w_left" -eq 0 && "$w_took" -le 10 ]]; then
  ok "test passed: a read whose grandchild holds its output -> the wrapper goes on (${w_took}s), serve started, the grandchild stopped"
else
  printf 'rc=%s took=%ss left=%s\ncalls:\n%s\nlog:\n%s\n' "$w_rc" "$w_took" "$w_left" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
  fail "test failed: a read's grandchild holding its output must not hold the wrapper, and must not be left running"
  status=1
fi
# 6n2) TERM at several moments right after the wrapper starts, the start
#      hanging. Each time the wrapper ends with 143 within seconds, serve
#      is not started, and nothing of the start is left; at least one of
#      the moments falls while the start runs. Fixed delays cannot aim at
#      the gap between the `&` that starts perl and the next command (that
#      is 6n3's job); these cover the moments around it.
w_early_ok=1
w_early_reached=0
for w_delay in 0 0.05 0.1 0.2 0.3 0.5; do
  w_healthy
  : > "$w_state/start-hang"
  w_start_bg
  sleep "$w_delay"
  kill -TERM "$w_pid" 2>/dev/null || true
  w_watch 15
  w_left=0
  w_leftovers || w_left=1
  grep -Fq "$w_start_call" "$w_state/calls" && w_early_reached=1
  if [[ "$w_rc" != "143" || -e "$w_state/runner-argv" || "$w_left" -ne 0 ]]; then
    printf 'delay=%s rc=%s left=%s\ncalls:\n%s\n' "$w_delay" "$w_rc" "$w_left" "$(cat "$w_state/calls")" >&2
    w_early_ok=0
  fi
done
if [[ "$w_early_ok" -eq 1 && "$w_early_reached" -eq 1 ]]; then
  ok "test passed: TERM at 0-0.5s after the wrapper starts -> 143 each time, serve not started, nothing of the start left"
else
  fail "test failed: an early TERM must end the wrapper with 143 and leave nothing of the start (and one moment must fall in the start)"
  status=1
fi
# 6n3) The trap itself, taken from the applied wrapper: with a background
#      job started just before the signal and its pid in no variable (as
#      in the gap between `&` and `$!`), the trap stops the job and ends
#      with 143. A trap that looked for a pid kept in a variable would
#      leave the job running, or wait for it: the job sleeps 30s, so the
#      trap must end within 5s (Codex review, PR #664 rounds 2 to 4).
w_trap_harness="$personal_root/trap-harness.sh"
{
  printf '%s\n' 'say() { :; }'
  printf '%s\n' 'tmp=""'
  awk '/^cleanup\(\) \{$/ { f = 1 } f { print } f && /^}$/ { exit }' "$wrapper"
  awk '/^on_signal\(\) \{$/ { f = 1 } f { print } f && /^}$/ { exit }' "$wrapper"
  printf '%s\n' 'trap on_signal TERM INT HUP' '"$1" &' 'kill -TERM $$' 'wait' 'exit 0'
} > "$w_trap_harness"
w_rc=0
w_started=$SECONDS
/bin/bash "$w_trap_harness" "$w_bin/linger" </dev/null >/dev/null 2>&1 || w_rc=$?
w_took=$((SECONDS - w_started))
sleep 0.5
w_left=0
w_leftovers || w_left=1
if [[ "$w_rc" == "143" && "$w_left" -eq 0 && "$w_took" -le 5 ]] && grep -q '^on_signal() {$' "$w_trap_harness"; then
  ok "test passed: the trap stops a job started just before the signal whose pid no variable holds (143, ${w_took}s)"
else
  fail "test failed: the trap must stop a background job whose pid no variable holds within 5s (rc=$w_rc took=${w_took}s left=$w_left)"
  status=1
fi
# 6n4) bounded_pl itself, taken from the applied wrapper, with a 600s
#      deadline over a 30s job, and a TERM at moments from 0 to 0.3s after
#      it starts, around where its wait begins. Each time it ends with 143
#      within seconds and leaves nothing. perl runs a signal handler at its
#      next safe point, so a TERM that lands between the look at the mark
#      and a select does not wake that select (Codex review, PR #664 round
#      5); the wait is cut into 0.1s selects, so it ends within 0.1s
#      wherever the TERM lands. The moments cannot aim at that gap from
#      outside; a wait that is not cut would hang here whenever one lands
#      in it, and the watch fails the case instead of hanging the suite.
w_pl_harness="$personal_root/pl-harness.sh"
{
  sed -n "/^bounded_pl='/,/^'\$/p" "$wrapper"
  printf '%s\n' 'exec /usr/bin/perl -e "$bounded_pl" "$@" </dev/null'
} > "$w_pl_harness"
w_pl_ok=1
for w_delay in 0 0.001 0.002 0.005 0.01 0.02 0.03 0.05 0.07 0.1 0.15 0.2 0.3; do
  /bin/bash "$w_pl_harness" 600 - "$w_bin/linger" &
  w_pid=$!
  sleep "$w_delay"
  kill -TERM "$w_pid" 2>/dev/null || true
  w_started=$SECONDS
  w_watch 10
  w_took=$((SECONDS - w_started))
  w_left=0
  w_leftovers || w_left=1
  if [[ "$w_rc" != "143" || "$w_left" -ne 0 || "$w_took" -gt 5 ]]; then
    printf 'delay=%s rc=%s took=%ss left=%s\n' "$w_delay" "$w_rc" "$w_took" "$w_left" >&2
    w_pl_ok=0
  fi
done
if [[ "$w_pl_ok" -eq 1 ]] && grep -q "^bounded_pl='" "$w_pl_harness"; then
  ok "test passed: bounded_pl ends with 143 within seconds for a TERM at 0-0.3s, nothing left"
else
  fail "test failed: bounded_pl must end with 143 within seconds for a TERM at any moment, and leave nothing"
  status=1
fi
# 6n5) The property 6n4 cannot reach from outside, checked in the code:
#      every select in bounded_pl that waits on the holder's pipe waits at
#      most 0.1s before it looks at the signal mark again. A wait that is
#      not cut passes 6n4 (tried: the gap between the look and the select
#      is too short to hit), so this is what keeps it cut.
w_pl_selects="$(grep -c 'select(\$rout = \$rin' "$w_pl_harness" || true)"
w_pl_cut="$(grep -c 'select(\$rout = \$rin, undef, undef, \$left < 0\.1 ? \$left : 0\.1)' "$w_pl_harness" || true)"
if [[ "$w_pl_selects" -ge 1 && "$w_pl_selects" == "$w_pl_cut" ]]; then
  ok "test passed: every select of bounded_pl on the holder's pipe waits at most 0.1s ($w_pl_cut of $w_pl_selects)"
else
  fail "test failed: every select of bounded_pl on the holder's pipe must wait at most 0.1s before it looks at the signal mark ($w_pl_cut of $w_pl_selects)"
  status=1
fi
# 6o2) A read that succeeds while its grandchild shrugs off TERM: after the
#      read, its group gets TERM, then KILL 2s later, so nothing outlives
#      the read (bootout would not stop it: AbandonProcessGroup), and the
#      wrapper goes on to serve.
w_healthy
: > "$w_state/mount-stubborn"
w_started=$SECONDS
w_start_bg
w_watch 30
w_took=$((SECONDS - w_started))
sleep 1
w_left=0
w_leftovers || w_left=1
if [[ "$w_rc" == "0" && "$(cat "$w_state/runner-argv" 2>/dev/null)" == "serve" && "$w_left" -eq 0 && "$w_took" -le 10 ]] \
  && [[ -e "$w_state/stubborn-ready" ]]; then
  ok "test passed: a read whose grandchild ignores TERM -> the leftover group is KILLed (${w_took}s), serve started, nothing left"
else
  printf 'rc=%s took=%ss left=%s\ncalls:\n%s\nlog:\n%s\n' "$w_rc" "$w_took" "$w_left" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
  fail "test failed: a read's grandchild that ignores TERM must not outlive the read"
  status=1
fi
rm -f "$w_state/mount-hang" "$w_state/start-hang" "$w_state/mount-linger" "$w_state/mount-stubborn"

section "ci-runner-autostart: power (#786)"

# w_until SECONDS COMMAND... — wait until COMMAND succeeds; 1 when it never did.
w_until() {
  local limit="$1" from=$SECONDS
  shift
  until "$@"; do
    (( SECONDS - from < limit )) || return 1
    sleep 0.1
  done
}
w_logged() { grep -Fq "ci-runner-autostart: $1" "$w_log" 2>/dev/null; }
w_read_more_than() { [[ "$(grep -c . "$w_state/power-reads" 2>/dev/null)" -gt "$1" ]]; }
w_gone() { ! kill -0 "$1" 2>/dev/null; }
# w_ended PID — gone, or a zombie its parent (serve) has yet to collect.
w_ended() { w_gone "$1" || [[ "$(ps -o stat= -p "$1" 2>/dev/null)" == Z* ]]; }
# w_sees_watcher — the watcher beside serve into w_watcher. It is started
# along with serve, so it may take a moment to be there.
w_watcher=""
w_sees_watcher() { w_watcher="$(pgrep -P "$w_pid" perl)"; }
# 7a) A whole round of a laptop: on battery the VM goes down and nothing
#     starts, on power it serves with the watcher and caffeinate beside it,
#     and 30s after the plug is pulled serve gets one TERM. This run uses the
#     wrapper's own numbers; the cases below use shorter ones. The limits
#     are wide: on a loaded machine each step takes many times longer.
w_healthy
w_power "$w_power_battery"
: > "$w_state/serve-hold"
w_why=""
w_start_bg
w_until 90 w_read_more_than 1 || w_why+=" no second read while waiting;"
w_calls_are "$w_stop_call" || w_why+=" on battery the calls are not one colima stop;"
w_power "$w_power_ac"
w_until 120 test -s "$w_state/runner-argv" || w_why+=" serve did not start on power;"
w_calls_are "$w_stop_call" "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call" "$w_dns_call" || w_why+=" wrong calls on power;"
[[ "$(cat "$w_state/runner-pid" 2>/dev/null)" == "$w_pid" ]] || w_why+=" serve is not the process launchd started;"
w_until 30 test -s "$w_state/caffeinate-argv" || true
[[ "$(cat "$w_state/caffeinate-argv" 2>/dev/null)" == "-s -w $w_pid" ]] || w_why+=" caffeinate was not started for serve;"
w_until 30 w_sees_watcher || true
[[ "$w_watcher" =~ ^[0-9]+$ ]] || w_why+=" not one watcher beside serve ($w_watcher);"
w_power "$w_power_battery"
w_started=$SECONDS
w_watch 180
w_took=$((SECONDS - w_started))
[[ "$w_rc" == 0 && "$(cat "$w_state/serve-end" 2>/dev/null)" == TERM ]] || w_why+=" serve did not end with one TERM (rc $w_rc);"
[[ "$w_took" -ge 29 ]] || w_why+=" serve ended after ${w_took}s;"
w_logged "on battery: stopping VM ci and waiting for power" && w_logged "on power again" \
  && w_logged "on battery: stopping serve and any job it runs" || w_why+=" a log line is missing;"
[[ ! "$w_watcher" =~ ^[0-9]+$ ]] || w_until 30 w_gone "$w_watcher" || w_why+=" the watcher outlived serve;"
if [[ -z "$w_why" ]]; then
  ok "test passed: a laptop waits on battery with the VM down, serves on power, and stops ${w_took}s after the plug is pulled"
else
  printf 'why:%s\ncalls:\n%s\nlog:\n%s\n' "$w_why" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
  fail "test failed: a laptop must run the VM and serve on power only"
  status=1
fi
# 7b) TERM (bootout) while it waits for power -> 143, nothing left, the VM
#     not started.
w_healthy
w_power "$w_power_battery"
w_start_bg
w_child=""
w_waits_for_power() { w_child="$(pgrep -P "$w_pid" sleep)"; }
w_until 60 w_waits_for_power || true
kill -TERM "$w_pid" 2>/dev/null || true
# Less than the 15s the sleep takes: the trap must not wait for it.
w_watch 12
if [[ "$w_rc" == 143 && ! -e "$w_state/runner-argv" && "$w_child" =~ ^[0-9]+$ ]] && w_gone "$w_child" && w_calls_are "$w_stop_call"; then
  ok "test passed: TERM while it waits for power -> 143, nothing left, the VM not started"
else
  printf 'rc=%s child=%s\ncalls:\n%s\n' "$w_rc" "$w_child" "$(cat "$w_state/calls")" >&2
  fail "test failed: a TERM must end the wait for power with 143 and leave nothing"
  status=1
fi
# 7c) The VM cannot be stopped -> exit 1 (launchd tries again), no serve.
w_healthy
w_power "$w_power_battery"
printf '1' > "$w_state/stop-rc"
w_start_bg
w_watch 60
if [[ "$w_rc" == 1 && ! -e "$w_state/runner-argv" ]] && w_calls_are "$w_stop_call" \
  && w_logged "colima stop --profile ci failed (exit 1), so the VM may still run on battery"; then
  ok "test passed: wrapper on battery when the VM does not stop -> exit 1, serve not started"
else
  printf 'rc=%s\ncalls:\n%s\nlog:\n%s\n' "$w_rc" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
  fail "test failed: a VM that does not stop on battery must end the wrapper with 1, not leave it waiting"
  status=1
fi
# 7d) Power that cannot be read at the start -> it serves (a desktop's CI
#     must not stop over a failed read), with the watcher beside it, and
#     the watcher ends when serve ends on its own.
w_healthy
rm -f "$w_state/power"
: > "$w_state/serve-hold"
w_start_bg
w_until 120 test -s "$w_state/runner-argv" || true
w_until 30 w_sees_watcher || true
w_until 30 test -s "$w_state/caffeinate-argv" || true
rm -f "$w_state/serve-hold"
w_watch 60
w_left=0
if [[ "$w_watcher" =~ ^[0-9]+$ ]] && ! w_until 30 w_gone "$w_watcher"; then
  w_left=1
  kill -KILL "$w_watcher" 2>/dev/null || true
fi
if [[ "$w_rc" == 0 && "$(cat "$w_state/runner-argv" 2>/dev/null)" == serve && -s "$w_state/caffeinate-argv" && "$w_watcher" =~ ^[0-9]+$ && "$w_left" -eq 0 ]]; then
  ok "test passed: power that cannot be read -> serve runs, with the watcher and caffeinate, and the watcher ends with it"
else
  printf 'rc=%s watcher=%s left=%s\nlog:\n%s\n' "$w_rc" "$w_watcher" "$w_left" "$(cat "$w_log" 2>/dev/null)" >&2
  fail "test failed: power that cannot be read must not keep serve from running, without a watcher or with one left behind"
  status=1
fi
# 7d2) The plug pulled while the VM starts -> no serve (it would take a
#      job), and an end that lets launchd start the wrapper again; that one
#      finds the battery and stops the VM (7a).
w_healthy
w_power "$w_power_ac"
printf '%s\n' "$w_power_battery" > "$w_state/start-unplugs"
w_start_bg
w_watch 60
if [[ "$w_rc" == 0 && ! -e "$w_state/runner-argv" && ! -e "$w_state/start-unplugs" ]] \
  && w_calls_are "$w_start_call" "$w_mount_call" "$w_route_call" "$w_nft_call" "$w_dns_call" \
  && w_logged "not starting serve: on battery since the VM was started"; then
  ok "test passed: the plug pulled while the VM starts -> exit 0, serve not started"
else
  printf 'rc=%s\ncalls:\n%s\nlog:\n%s\n' "$w_rc" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
  fail "test failed: serve must not start when the Mac went on battery while the VM started"
  status=1
fi
# 7d3) A file the start needs is missing, from the beginning or gone while
#      the wrapper waits for power -> on battery the VM is stopped all the
#      same, and on power the VM is not started (without colima.yaml it would
#      share $HOME). The wait's 15s are cut to 0.2s here. Without the
#      runner's config that is no failure, and no file is named (#815).
mkdir -p "$personal_root/fastbin"
cat > "$personal_root/fastbin/sleep" <<'SH'
#!/bin/sh
[ "$1" = 15 ] && exec /bin/sleep 0.2
exec /bin/sleep "$@"
SH
chmod +x "$personal_root/fastbin/sleep"
for w_when in before while; do
  for w_file in "$w_home/.colima/ci/colima.yaml" "$w_runner" "$w_home/.config/agent-tools/ci-runner.json"; do
    w_healthy
    w_power "$w_power_battery"
    w_why=""
    [[ "$w_when" == while ]] || mv "$w_file" "$w_file.away"
    w_path_first="$personal_root/fastbin:"
    w_start_bg
    w_path_first=""
    w_until 60 w_read_more_than 2 || w_why+=" it does not wait for power;"
    [[ "$w_when" == before ]] || mv "$w_file" "$w_file.away"
    w_power "$w_power_ac"
    w_watch 60
    mv "$w_file.away" "$w_file"
    w_want_rc=1
    [[ "$w_file" != "$w_config" ]] || w_want_rc=0
    [[ "$w_rc" == "$w_want_rc" && ! -e "$w_state/runner-argv" ]] || w_why+=" rc $w_rc;"
    w_calls_are "$w_stop_call" || w_why+=" the calls are not one colima stop;"
    if [[ "$w_want_rc" -eq 0 ]]; then
      ! grep -Fq 'not starting' "$w_log" 2>/dev/null || w_why+=" a reason is logged;"
    else
      grep -F 'ci-runner-autostart: not starting: ' "$w_log" 2>/dev/null | grep -Fq "$w_file" || w_why+=" the file is not named;"
    fi
    if [[ -z "$w_why" ]]; then
      ok "test passed: ${w_file##*/} missing ($w_when the wait for power) -> the VM stopped on battery, not started on power"
    else
      printf 'why:%s\ncalls:\n%s\nlog:\n%s\n' "$w_why" "$(cat "$w_state/calls")" "$(cat "$w_log" 2>/dev/null)" >&2
      fail "test failed: with ${w_file##*/} missing ($w_when the wait for power) the VM must be stopped on battery and not started on power"
      status=1
    fi
  done
done
# 7e) The watcher itself, taken from the applied wrapper, over answers in a
#     row, 0.3s apart, with 3 in a row to stop. w_watcher_run ANSWERS — one
#     letter per read (b battery, a on power, x a read that fails, f one that
#     says battery and fails, s one that does not end, cut after 10s, c one
#     that says battery, closes its output and does not end; the last one repeats);
#     prints "TERM <reads>"
#     when it stopped the process it stands beside, "none" when that ran on
#     over 12 reads. "outlived" is added when the watcher is still there
#     after that process ended (it is stopped then, never left behind).
w_harness="$personal_root/watch-harness.sh"
{
  sed -n "/^watch_pl='/,/^'\$/p" "$wrapper"
  printf '%s\n' '/usr/bin/perl -e "$watch_pl" "$$" 0.3 3 </dev/null >/dev/null &' 'echo "$!" > "$2"' 'exec "$1"'
} > "$w_harness"
mkdir -p "$personal_root/seqbin"
cat > "$personal_root/seqbin/pmset" <<SH
#!/bin/sh
d=$(shell_single_quote "$w_state")
echo x >> "\$d/seq-reads"
n=\$(grep -c x "\$d/seq-reads")
s=\$(cat "\$d/seq")
[ "\$n" -le "\${#s}" ] || n=\${#s}
case "\$(printf '%s' "\$s" | cut -c"\$n")" in
  b) printf "Now drawing from 'Battery Power'\n -InternalBattery-0\n" ;;
  a) printf "Now drawing from 'AC Power'\n -InternalBattery-0 was on 'Battery Power'\n" ;;
  f) printf "Now drawing from 'Battery Power'\n"; exit 1 ;;
  s) echo "\$\$" > "\$d/seq-slow"; trap '' ALRM TERM; exec sleep 300 ;;
  c) printf "Now drawing from 'Battery Power'\n"; echo "\$\$" > "\$d/seq-slow"; trap '' ALRM TERM; exec sleep 300 >&- ;;
  *) exit 1 ;;
esac
SH
chmod +x "$personal_root/seqbin/pmset"
w_watcher_run() {
  local pid watcher=""
  w_seq_read_12() { [[ -e "$w_state/serve-end" ]] || [[ "$(grep -c x "$w_state/seq-reads" 2>/dev/null)" -ge 12 ]]; }
  w_seq_watcher() { watcher="$(cat "$w_state/seq-watcher" 2>/dev/null)"; [[ -n "$watcher" ]]; }
  printf '%s' "$1" > "$w_state/seq"
  rm -f "$w_state/seq-reads" "$w_state/serve-end" "$w_state/seq-watcher"
  : > "$w_state/serve-hold"
  PATH="$personal_root/seqbin:/usr/bin:/bin" /bin/bash "$w_harness" "$w_runner" "$w_state/seq-watcher" >/dev/null 2>&1 </dev/null &
  pid=$!
  w_until 30 w_seq_watcher || printf 'no watcher '
  w_until 60 w_seq_read_12 || printf 'too few reads '
  if [[ -e "$w_state/serve-end" ]]; then
    printf 'TERM %s' "$(grep -c x "$w_state/seq-reads")"
  else
    printf 'none'
  fi
  rm -f "$w_state/serve-hold"
  wait "$pid" 2>/dev/null || true
  if [[ -n "$watcher" ]] && ! w_until 10 w_gone "$watcher"; then
    kill -KILL "$watcher" 2>/dev/null || true
    printf ' outlived'
  fi
}
w_healthy
for w_case in "bbb=TERM 3" "aabbb=TERM 5" "bbabbb=TERM 6" "bbxbbb=TERM 6" "bbfbbb=TERM 6" "sbbb=TERM 4" "a=none" "x=none" "f=none" "bba=none"; do
  w_got="$(w_watcher_run "${w_case%%=*}")"
  if [[ "$w_got" == "${w_case#*=}" ]]; then
    ok "test passed: the watcher over the reads ${w_case%%=*} -> $w_got"
  else
    fail "test failed: the watcher over the reads ${w_case%%=*}: want ${w_case#*=}, got $w_got"
    status=1
  fi
done
# 7f) A read that does not end (s), also one that has closed its output (c):
#     the watcher ends at once, and takes the read with it, when serve ends
#     and when the watcher itself gets a TERM (from the wrapper's trap).
for w_case in "s serve" "c serve" "s watcher"; do
  w_healthy
  printf '%s' "${w_case%% *}" > "$w_state/seq"
  rm -f "$w_state/seq-reads" "$w_state/seq-watcher" "$w_state/seq-slow"
  : > "$w_state/serve-hold"
  PATH="$personal_root/seqbin:/usr/bin:/bin" /bin/bash "$w_harness" "$w_runner" "$w_state/seq-watcher" >/dev/null 2>&1 </dev/null &
  w_pid=$!
  # Two processes write the two pids, in either order.
  w_until 60 test -s "$w_state/seq-slow" || true
  w_until 60 test -s "$w_state/seq-watcher" || true
  w_left=""
  if [[ "${w_case#* }" == serve ]]; then
    rm -f "$w_state/serve-hold"
    w_watch 30
  else
    kill -TERM "$(cat "$w_state/seq-watcher" 2>/dev/null)" 2>/dev/null || w_left+=" the TERM did not reach the watcher"
  fi
  for w_name in seq-watcher seq-slow; do
    w_child="$(cat "$w_state/$w_name" 2>/dev/null || true)"
    if [[ ! "$w_child" =~ ^[0-9]+$ ]]; then
      w_left+=" $w_name not started"
    elif ! w_until 6 w_ended "$w_child"; then
      w_left+=" $w_name"
      kill -KILL "$w_child" 2>/dev/null || true
    fi
  done
  if [[ "${w_case#* }" == watcher ]]; then
    rm -f "$w_state/serve-hold"
    w_watch 30
  fi
  if [[ "$w_rc" == 0 && -z "$w_left" ]]; then
    ok "test passed: the ${w_case#* } ends in the middle of a read (${w_case%% *}) -> the watcher and the read end"
  else
    fail "test failed: a read that does not end (${w_case%% *}) must not stay, nor keep the watcher, when the ${w_case#* } ends (rc $w_rc, left:$w_left)"
    status=1
  fi
done
# 6p) Whatever way the wrapper ended above (serve, a refusal, the deadline,
#     a signal), it left no directory for the VM's answers behind.
if [[ -z "$(ls -A "$w_tmp")" ]]; then
  ok "test passed: the wrapper leaves no temporary directory behind"
else
  ls -la "$w_tmp" >&2
  fail "test failed: the wrapper left a temporary directory behind"
  status=1
fi

suite_end "$status"
