#!/usr/bin/env bash
set -euo pipefail

# #676: doctor's check that no Colima VM still forwards its DNS port 53 to
# the host (Lima reads the otel-backend module's override only when a VM
# starts, #658). The judgment and the report run here on fixed lsof output
# and a fixture Lima directory, without lsof, Colima or doctor (the doctor
# wiring is in test-doctor.sh's otel backend cases). Contract:
#   - lima_dns_forward_state reads a full lsof listing (exit 0, at least one
#     process) with a limactl socket on TCP port 53 as forwarded (one line
#     per process, its addresses in order), a listing without one as clear
#     (port 53 of another command, a limactl on another port and ports that
#     only end in 53 do not count), and anything else as unchecked: no
#     answer, a non-zero exit (lsof's 1 is both "nothing" and "failed"),
#     nothing listed, a line that is no lsof field, a field before any
#     process, a pid that is not a number, and anything that is not the
#     exact shape of a listing (Codex review, PR #689): a process without
#     its command line or without any socket, an empty command line, a
#     second one or one inside a socket's record, a name without its
#     descriptor line, a descriptor without its name, an empty or non-numeric
#     descriptor, a name that is empty, has no port, is no address, has a
#     space or names a peer ("->");
#   - lima_instance_presence finds an instance directory, reads an absent
#     Lima directory or one without an instance as none, and a directory it
#     cannot list, a file in its place or an absence it cannot confirm as
#     unchecked (never none);
#   - lima_instance_for_pid names the Colima instance whose ha.pid holds the
#     pid (a last line without a newline too), and nothing for another pid,
#     a directory that is not colima / colima-<profile>, a link to a
#     directory or to a pid file;
#   - lima_vm_restart_steps gives the steps of docs/otel-backend.md for the
#     default VM with and without brew services, the CI runner's VM by the
#     state of its autostart job (loaded: bootout, stop, bootstrap; down: the
#     VM alone, whether or not the plist is there; unknown: ask launchctl and
#     nothing else, #806), any other profile (quoted), and `colima list` when
#     no VM is named;
#   - report_lima_dns_forward reports clear as ok, forwarded as one action
#     per process (the apply of the override first when it is missing; the
#     CI runner's VM under its autostart says a running job is cut off, and
#     the default VM says nothing of that job), and
#     unchecked as a warning with lsof's exit, never as ok.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

status=0
tmp="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-lima-dns.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# lsof -Fpcn fields for one process: PID COMMAND then FD NAME pairs.
lsof_proc() {
  local pid="$1" cmd="$2"
  shift 2
  printf 'p%s\nc%s\n' "$pid" "$cmd"
  while [[ "$#" -gt 1 ]]; do
    printf 'f%s\nn%s\n' "$1" "$2"
    shift 2
  done
}
rapportd="$(lsof_proc 1057 rapportd 13 '*:50124' 15 '*:5353')"
usernet="$(lsof_proc 31309 limactl 9 127.0.0.1:53223 10 127.0.0.1:153 11 '*:530')"
dnsmasq="$(lsof_proc 777 dnsmasq 5 '*:53')"
agent="$(lsof_proc 4242 limactl 12 '*:53' 13 '[::]:53')"
agent_ci="$(lsof_proc 5151 limactl 7 127.0.0.1:53)"

# check_state NAME RC LINES WANT
check_state() {
  local got
  got="$(lima_dns_forward_state "$2" "$3")"
  if [[ "$got" == "$4" ]]; then
    ok "test passed: $1"
  else
    printf 'got:\n%s\nwant:\n%s\n' "$got" "$4" >&2
    fail "test failed: $1"
    status=1
  fi
}

section "unit: lima_dns_forward_state"
check_state "a limactl on *:53 and [::]:53 is one forwarding process" 0 \
  "$rapportd"$'\n'"$agent"$'\n'"$usernet" $'forwarded\n4242 *:53 [::]:53'
check_state "two limactl processes on port 53 are two lines, in listing order" 0 \
  "$agent_ci"$'\n'"$rapportd"$'\n'"$agent" $'forwarded\n5151 127.0.0.1:53\n4242 *:53 [::]:53'
check_state "port 53 of another command, a limactl on 53223, 153 and 530, and 5353 are clear" 0 \
  "$rapportd"$'\n'"$dnsmasq"$'\n'"$usernet" clear
check_state "a process with no socket on port 53 is clear" 0 "$rapportd" clear
check_state "no answer in time is unchecked" "" "$agent" unchecked
check_state "exit 1 with nothing listed is unchecked (nothing, or failed)" 1 "" unchecked
check_state "a non-zero exit is unchecked even with a forwarding line" 1 "$agent" unchecked
check_state "exit 0 with nothing listed is unchecked" 0 "" unchecked
check_state "a line that is no lsof field is unchecked" 0 "$rapportd"$'\n''x*:53' unchecked
check_state "a field before any process is unchecked" 0 $'climactl\nf12\nn*:53\n'"$rapportd" unchecked
check_state "a pid that is not a number is unchecked" 0 $'p12a\nclimactl\nf12\nn*:53' unchecked
check_state "a process without its command line is unchecked, not clear" 0 \
  "$rapportd"$'\np4242\nf12\nn*:53' unchecked
check_state "a name without its descriptor line is unchecked, not forwarded" 0 \
  "$rapportd"$'\np4242\nclimactl\nn*:53' unchecked
check_state "a descriptor without its name is unchecked" 0 \
  $'p4242\nclimactl\nf12\nf13\nn*:53\n'"$rapportd" unchecked
check_state "a last process without its command line is unchecked" 0 "$rapportd"$'\np999' unchecked
check_state "a last descriptor without its name is unchecked" 0 "$rapportd"$'\np999\ncfoo\nf3' unchecked
check_state "a process before its command line ends is unchecked" 0 $'p4242\np1057\ncrapportd\nf13\nn*:5353' unchecked
check_state "an empty command line is unchecked, not clear" 0 "$rapportd"$'\np4242\nc\nf12\nn*:53' unchecked
check_state "a command line inside a socket's record is unchecked, not clear" 0 \
  "$rapportd"$'\np4242\nclimactl\nf12\ncother\nn*:53' unchecked
check_state "a second command line after a socket is unchecked" 0 \
  $'p4242\nclimactl\nf11\nn*:5000\ncother\nf12\nn*:53\n'"$rapportd" unchecked
check_state "a last process with no socket is unchecked, not clear" 0 "$rapportd"$'\np4242\nclimactl' unchecked
check_state "a process with no socket before the next is unchecked" 0 $'p4242\nclimactl\n'"$rapportd" unchecked
check_state "an empty name is unchecked, not clear" 0 $'p4242\nclimactl\nf12\nn\n'"$rapportd" unchecked
check_state "an empty descriptor before a port-53 name is unchecked, not forwarded" 0 \
  "$rapportd"$'\np4242\nclimactl\nf\nn*:53' unchecked
check_state "a descriptor that is not a number is unchecked" 0 "$rapportd"$'\np4242\nclimactl\nfcwd\nn*:53' unchecked
check_state "a name without a port is unchecked" 0 "$rapportd"$'\np4242\nclimactl\nf12\nn*:' unchecked
check_state "a name that is no address is unchecked" 0 "$rapportd"$'\np4242\nclimactl\nf12\nn/tmp/sock' unchecked
check_state "a connected socket's name is unchecked" 0 \
  "$rapportd"$'\np4242\nclimactl\nf12\nn127.0.0.1:53->127.0.0.1:50000' unchecked
check_state "a name with a space is unchecked" 0 "$rapportd"$'\np4242\nclimactl\nf12\nn* :53' unchecked
check_state "port 053 and 530 are not 53" 0 "$rapportd"$'\np4242\nclimactl\nf12\nn*:053\nf13\nn*:530' clear

section "unit: lima_instance_presence"
# check_presence NAME HOME WANT
check_presence() {
  local got
  got="$(lima_instance_presence "$2")"
  if [[ "$got" == "$3" ]]; then
    ok "test passed: $1"
  else
    printf 'got: %s want: %s\n' "$got" "$3" >&2
    fail "test failed: $1"
    status=1
  fi
}
pres="$tmp/presence"
mkdir -p "$pres/with/colima-ci" "$pres/with/_config" "$pres/without/_config" "$pres/fileonly" "$pres/sealed/_lima/colima" "$pres/closed/_lima/colima"
: > "$pres/fileonly/colima"
: > "$pres/file-home"
check_presence "an instance directory is present" "$pres/with" present
check_presence "only _config is none" "$pres/without" none
check_presence "a file named colima is no instance" "$pres/fileonly" none
check_presence "an absent Lima directory is none" "$pres/absent" none
check_presence "a file in the Lima directory's place is unchecked" "$pres/file-home" unchecked
chmod 000 "$pres/closed/_lima" "$pres/sealed"
if [[ -r "$pres/closed/_lima" ]]; then
  ok "test skipped: unlistable Lima directory (this user reads a mode-000 directory)"
else
  check_presence "a Lima directory this user cannot list is unchecked, not none" "$pres/closed/_lima" unchecked
  check_presence "an absence that cannot be confirmed is unchecked, not none" "$pres/sealed/_lima" unchecked
fi
chmod 755 "$pres/closed/_lima" "$pres/sealed"

section "unit: lima_instance_for_pid"
lima="$tmp/lima"
mkdir -p "$lima/_config" "$lima/colima" "$lima/colima-ci" "$lima/other" "$tmp/outside" "$lima/colima-dir"
printf '4242\n' > "$lima/colima/ha.pid"
printf '5151' > "$lima/colima-ci/ha.pid"
printf '7171\n' > "$lima/other/ha.pid"
printf '8181\n' > "$tmp/outside/ha.pid"
ln -s "$tmp/outside" "$lima/colima-link"
printf '9191\n' > "$tmp/pidfile"
ln -s "$tmp/pidfile" "$lima/colima-dir/ha.pid"
# check_instance NAME PID WANT
check_instance() {
  local got
  got="$(lima_instance_for_pid "$2" "$lima")"
  if [[ "$got" == "$3" ]]; then
    ok "test passed: $1"
  else
    printf 'got: %s want: %s\n' "$got" "$3" >&2
    fail "test failed: $1"
    status=1
  fi
}
check_instance "the default VM's host agent is colima" 4242 colima
check_instance "a pid file without a newline still names colima-ci" 5151 colima-ci
check_instance "a pid no ha.pid holds names nothing" 9999 ""
check_instance "a directory that is not colima or colima-<profile> is not taken" 7171 ""
check_instance "a link to an instance directory is not followed" 8181 ""
check_instance "a link to a pid file is not read" 9191 ""

section "unit: lima_vm_restart_steps"
ci_plist="$tmp/LaunchAgents/local.dotfiles.ci-runner.plist"
# check_steps NAME INSTANCE SERVICE CI_JOB WANT
check_steps() {
  local got
  got="$(lima_vm_restart_steps "$2" "$3" "$4" "$ci_plist" gui/501)"
  if [[ "$got" == "$5" ]]; then
    ok "test passed: $1"
  else
    printf 'got:\n%s\nwant:\n%s\n' "$got" "$5" >&2
    fail "test failed: $1"
    status=1
  fi
}
check_steps "the default VM under brew services stops the service first" colima 1 loaded \
  $'$ brew services stop colima\n$ colima stop\n$ brew services start colima'
check_steps "the default VM started by hand" colima 0 down $'$ colima stop\n$ colima start'
check_steps "the CI runner's VM with its autostart job down: the VM alone, with --save-config=false" colima-ci 1 down \
  $'$ colima stop --profile ci\n$ colima start --profile ci --save-config=false'
ci_ask='$ launchctl print gui/501/local.dotfiles.ci-runner   # loaded, or not (exit 113): then the steps for it in docs/ci-runner-vm.md'
check_steps "the CI runner's VM, its autostart job's state not read: ask launchctl, nothing else" colima-ci 0 unknown "$ci_ask"
check_steps "the CI runner's VM under its autostart: bootout, stop, bootstrap" colima-ci 0 loaded \
  "\$ launchctl bootout gui/501/local.dotfiles.ci-runner"$'\n$ colima stop --profile ci\n'"\$ launchctl bootstrap gui/501 $(shell_quote_safe "$ci_plist")"
check_steps "another profile is named in both steps" colima-dev 0 loaded \
  $'$ colima stop --profile dev\n$ colima start --profile dev'
check_steps "a profile name is quoted for the shell" 'colima-a b' 0 down \
  $'$ colima stop --profile a\\ b\n$ colima start --profile a\\ b'
check_steps "no VM named gives colima list" "" 1 loaded '$ colima list'

section "unit: report_lima_dns_forward"
override="$tmp/override.yaml"
printf 'portForwards: []\n' > "$override"
missing_override="$tmp/no-override.yaml"
named_why="Lima reads the override that keeps the port in the VM ($override) only when a VM starts, so the VM must start again"
# check_report NAME JUDGMENT RC OVERRIDE SERVICE CI_JOB EXPECT...
check_report() {
  local name="$1" out
  out="$( { report_lima_dns_forward "$2" "$3" 10 "$lima" "$4" "$5" "$6" "$ci_plist" gui/501; report_actions; } 2>&1)"
  shift 6
  if expect_report "$out" "$@"; then
    ok "test passed: $name"
  else
    fail "test failed: $name"
    status=1
  fi
}
check_report "clear is ok, with no action" clear 0 "$override" 0 down \
  "[ok] Lima override: no limactl process listens on this host's TCP port 53" \
  "[info] == next actions (0) ==" "[ok] next actions: none" ! "[warn]"
check_report "the default VM forwarding is an action with its restart steps" $'forwarded\n4242 *:53 [::]:53' 0 "$override" 0 loaded \
  "[warn] Lima override not in effect: the Colima VM colima forwards its DNS port 53 to this host (limactl pid 4242 listens on *:53, [::]:53) — $named_why" \
  "[info] == next actions (1) ==" '        $ colima stop' '        $ colima start' ! "chezmoi apply" "brew services" "autostart" "launchctl"
check_report "a missing override comes first, then the CI runner VM's steps" $'forwarded\n5151 127.0.0.1:53' 0 "$missing_override" 1 down \
  "[warn] Lima override not in effect: the Colima VM colima-ci forwards its DNS port 53 to this host (limactl pid 5151 listens on 127.0.0.1:53) — the Lima override that keeps the port in the VM ($missing_override) is missing; apply it, then start the VM again" \
  "[info] == next actions (1) ==" "        \$ chezmoi apply $(shell_quote_safe "$missing_override")" \
  '        $ colima stop --profile ci' '        $ colima start --profile ci --save-config=false' ! "autostart" "launchctl"
check_report "the CI runner's VM, its autostart job's state not read: one step, to ask" $'forwarded\n5151 127.0.0.1:53' 0 "$override" 0 unknown \
  "[warn] Lima override not in effect: the Colima VM colima-ci forwards its DNS port 53 to this host (limactl pid 5151 listens on 127.0.0.1:53) — $named_why (the steps depend on whether the CI runner's autostart job is loaded, and that could not be read)" \
  "        $ci_ask" ! "colima stop" "colima start" "bootstrap"
out="$( { report_lima_dns_forward $'forwarded\n5151 127.0.0.1:53' 0 10 "$lima" "$missing_override" 1 down "$ci_plist" gui/501; report_actions; } 2>&1)"
if [[ "$(grep -n -F -e 'chezmoi apply' -e 'colima stop --profile ci' <<< "$out" | cut -d: -f1 | tr '\n' ' ')" =~ ^([0-9]+)\ ([0-9]+)\ $ ]] \
  && (( BASH_REMATCH[1] < BASH_REMATCH[2] )); then
  ok "test passed: the apply of a missing override is the first step"
else
  printf '%s\n' "$out" >&2
  fail "test failed: the apply of a missing override must come before the restart"
  status=1
fi
check_report "a limactl no ha.pid names is an action pointing at colima list" $'forwarded\n31337 *:53' 0 "$override" 0 loaded \
  "[warn] Lima override not in effect: a limactl process (pid 31337) listens on this host's TCP port 53 (*:53), and no Colima VM's ha.pid names it (colima list shows which VMs run) — $named_why" \
  "[info] == next actions (1) ==" '        $ colima list'
check_report "two forwarding processes are two actions" $'forwarded\n4242 *:53\n5151 127.0.0.1:53' 0 "$override" 1 down \
  "[info] == next actions (2) ==" '        $ brew services stop colima' '        $ colima stop --profile ci'
check_report "the CI runner's VM under its autostart says a running job is cut off" $'forwarded\n5151 127.0.0.1:53' 0 "$override" 0 loaded \
  "[warn] Lima override not in effect: the Colima VM colima-ci forwards its DNS port 53 to this host (limactl pid 5151 listens on 127.0.0.1:53) — $named_why (the CI runner's autostart job goes down first and brings the VM back, which cuts off a CI job it is running: do it while the runner is idle)" \
  '        $ launchctl bootout gui/501/local.dotfiles.ci-runner' "        \$ launchctl bootstrap gui/501 $(shell_quote_safe "$ci_plist")" \
  ! '--save-config=false'
check_report "an unchecked listing is a warning with lsof's exit, not ok" unchecked 1 "$override" 0 down \
  "[warn] Lima override not checked: lsof did not list this host's listening TCP sockets in a form doctor reads (exit 1), so a VM forwarding its DNS port 53 cannot be ruled out" \
  "[info] == next actions (0) ==" ! "[ok] Lima override"
check_report "no answer in time names the limit" unchecked "" "$override" 0 down \
  "[warn] Lima override not checked: lsof did not list this host's listening TCP sockets in a form doctor reads (exit none within 10s), so a VM forwarding its DNS port 53 cannot be ruled out"

exit "$status"
