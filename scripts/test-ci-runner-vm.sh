#!/usr/bin/env bash
set -euo pipefail

# Gating and content tests for the ci-runner-vm module (#656): the managed
# Colima profile `ci` at ~/.colima/ci/colima.yaml, the VM in which
# agent-tools' personal-ci-runner runs the CI jobs of private repos. It must
# (1) be applied for personal and not for work, (2) carry the managed-by
# header (the doctor orphan scan keys on it), (3) parse as YAML with exactly
# the pinned settings — every key Colima 0.10.3 writes, since a key left out
# takes Colima's default — (4) keep the properties the profile is trusted
# for whatever the values say: no host share (`mounts: null`; `[]` is
# Colima's default and shares $HOME writable), the active docker context
# left alone, no port forwarded to the host, ~/.ssh/config left alone, one
# after-boot provision script whose guard drops the address the file names
# as the host gateway, one that sets the VM's DNS to its address at every
# start (#710), and one that leaves the VM's clock to timesyncd alone (#828;
# these two run here against fakes), (5) land 0644 in 0755 directories, and
# (6) leave the rest of ~/.colima (the default profile, Colima's state)
# untouched. Renders into throwaway destinations; never touches the real
# home and never talks to Colima.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

if ! command -v chezmoi >/dev/null 2>&1; then
  fail "chezmoi not found; ci-runner-vm tests require it"
  exit 1
fi

# chezmoi creates targets under the umask of the process that applies.
# Section 5's 0644 / 0755 is what a stock umask gives; pin it so the result
# does not depend on the shell that runs this test (#332 F38).
umask 022

status=0
tmp_roots=()

cleanup() {
  local dir
  for dir in "${tmp_roots[@]:-}"; do
    [[ -n "$dir" ]] && rm -rf "$dir"
  done
}
on_suite_exit cleanup

managed_rel=".colima/ci/colima.yaml"
# The guard the provision script loads: its own nftables table, the drop of
# forwarded traffic to the host gateway (lima maps it to the host's
# loopback), and of all forwarded IPv6. doctor compares the VM's table with
# the same lines (test-doctor.sh feeds it this script's table).
expected_script="set -eu
sudo nft -f - <<'NFT'
table inet dotfiles_ci_guard
delete table inet dotfiles_ci_guard
table inet dotfiles_ci_guard {
  chain forward {
    type filter hook forward priority filter - 10; policy accept;
    ip daddr 192.168.5.2 drop
    meta nfproto ipv6 drop
  }
}
NFT
"
# The DNS script (#710): dnsmasq's address and resolv.conf from the VM's
# address of this start, before Lima's apt-get update (dependency). Run
# below against fakes. read, not $(cat <<...): bash 3.2 takes the `)` of
# the case pattern for the end of the substitution.
IFS= read -r -d '' expected_dns_script <<'SH' || true
#!/bin/sh
set -eu
conf=/etc/dnsmasq.d/01-colima.conf
[ -f "$conf" ] || exit 0
route="$(ip -4 route show default)"
ip="$(printf '%s\n' "$route" | sed -n 's/^default via .* src \([0-9.]*\)\( .*\)*$/\1/p')"
[ "$(printf '%s\n' "$route" | wc -l)" -eq 1 ] || ip=""
case "$ip" in
  "" | *[!0-9.]*) echo "ci VM DNS: no single address on the default route" >&2; exit 1 ;;
esac
sed -i -e "s/^listen-address=.*/listen-address=$ip/" -e "s|^address=/colima\.internal/.*|address=/colima.internal/$ip|" "$conf"
printf 'nameserver %s\n' "$ip" > /etc/resolv.conf
systemctl restart dnsmasq
SH
# The clock script (#828): timesyncd gets the Mac's NTP server and a short
# poll interval, and once it runs Lima's guest agent loses the right to set
# the clock; it gets it back when a step fails. Run below against fakes.
IFS= read -r -d '' expected_clock_script <<'SH' || true
set -eu
agent=/etc/systemd/system/lima-guestagent.service.d
sync=/etc/systemd/timesyncd.conf.d
give_back() {
  sudo rm -f "$agent/dotfiles.conf" && sudo systemctl daemon-reload && sudo systemctl restart lima-guestagent
}
trap '[ "$?" -eq 0 ] || give_back' EXIT
sudo mkdir -p "$agent" "$sync"
sudo tee "$sync/dotfiles.conf" >/dev/null <<'CONF'
[Time]
NTP=time.apple.com
PollIntervalMaxSec=64
CONF
sudo systemctl restart systemd-timesyncd
sudo systemctl is-active --quiet systemd-timesyncd
sudo tee "$agent/dotfiles.conf" >/dev/null <<'CONF'
[Service]
CapabilityBoundingSet=~CAP_SYS_TIME
CONF
sudo systemctl daemon-reload
sudo systemctl restart lima-guestagent
SH
# The two go in as one JSON string each, so their text is pinned once, above.
expected_dns_json="$(v="$expected_dns_script" yq -n -o json -I0 'strenv(v)')"
expected_clock_json="$(v="$expected_clock_script" yq -n -o json -I0 'strenv(v)')"
expected_settings='{"arch":"aarch64","autoActivate":false,"binfmt":true,"cpu":4,"cpuType":"","disk":40,"diskImage":"","docker":{},"env":{},"forceDiskImage":false,"forwardAgent":false,"hostname":"colima-ci","kubernetes":{"enabled":false,"k3sArgs":["--disable=traefik"],"port":0,"version":"v1.35.0+k3s1"},"memory":6,"modelRunner":"docker","mountInotify":false,"mountType":"virtiofs","mounts":null,"nestedVirtualization":false,"network":{"address":false,"dns":null,"dnsHosts":{},"gatewayAddress":"192.168.5.2","hostAddresses":false,"interface":"en0","mode":"shared","preferredRoute":false},"portForwarder":"none","provision":[{"mode":"after-boot","script":"set -eu\nsudo nft -f - <<'"'"'NFT'"'"'\ntable inet dotfiles_ci_guard\ndelete table inet dotfiles_ci_guard\ntable inet dotfiles_ci_guard {\n  chain forward {\n    type filter hook forward priority filter - 10; policy accept;\n    ip daddr 192.168.5.2 drop\n    meta nfproto ipv6 drop\n  }\n}\nNFT\n"},{"mode":"dependency","script":'"$expected_dns_json"'},{"mode":"after-boot","script":'"$expected_clock_json"'}],"rootDisk":20,"rosetta":false,"runtime":"docker","sshConfig":false,"sshPort":0,"vmType":"vz"}'

# seed_colima_state HOME_DIR — Colima's own files next to the managed one:
# the default profile's config and the lima state. The same bytes go to
# HOME_DIR/../seed/ as the reference for cmp.
seed_colima_state() {
  mkdir -p "$1/.colima/default" "$1/.colima/_lima/colima" "$1/../seed"
  printf 'cpu: 2\nmounts: []\n' > "$1/../seed/default.yaml"
  printf 'lima state\n' > "$1/../seed/lima.yaml"
  cp "$1/../seed/default.yaml" "$1/.colima/default/colima.yaml"
  cp "$1/../seed/lima.yaml" "$1/.colima/_lima/colima/lima.yaml"
}

section "ci-runner-vm: managed set per profile"

# 1) personal applies the file (over pre-seeded Colima state); work does not,
#    and a file of its own at the same path stays byte-identical.
personal_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-runner-vm-personal.XXXXXX")"
tmp_roots+=("$personal_root")
seed_colima_state "$personal_root/home"
if ! render_profile_into "$DOTFILES_ROOT" "$personal_root" personal; then
  fail "test failed: personal apply did not render"
  exit 1
fi
managed="$personal_root/home/$managed_rel"
if [[ -f "$managed" ]]; then
  ok "test passed: personal applies $managed_rel"
else
  fail "test failed: personal did not apply $managed_rel"
  exit 1
fi

work_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-runner-vm-work.XXXXXX")"
tmp_roots+=("$work_root")
mkdir -p "$work_root/home/.colima/ci"
printf 'cpu: 8\n' > "$work_root/work-own.yaml"
cp "$work_root/work-own.yaml" "$work_root/home/$managed_rel"
if ! render_profile_into "$DOTFILES_ROOT" "$work_root" work; then
  fail "test failed: work apply did not render"
  exit 1
fi
if cmp -s "$work_root/work-own.yaml" "$work_root/home/$managed_rel"; then
  ok "test passed: work leaves a Colima ci profile of its own untouched (module not listed)"
else
  fail "test failed: work apply changed an unmanaged ~/.colima/ci/colima.yaml although it does not list ci-runner-vm"
  status=1
fi

section "ci-runner-vm: managed content"

# 2) Header on line 1 (doctor's managed-path orphan scan keys on it).
if head -n 1 "$managed" | grep -Fq "Managed by chezmoi"; then
  ok "test passed: line 1 carries the managed-by header"
else
  fail "test failed: line 1 must carry the managed-by header (doctor orphan scan)"
  status=1
fi

# 3) Exactly the pinned settings (keys sorted, so only a value or key change
#    trips it). Every key Colima 0.10.3 writes is there: a key left out would
#    take Colima's default. A change here is a change of the VM — check it on
#    a throwaway profile first (docs/ci-runner-vm.md).
if settings="$(yq -o json -I0 'sort_keys(..)' "$managed" 2>&1)" \
  && [[ "$settings" == "$expected_settings" ]]; then
  ok "test passed: parses as YAML with exactly the pinned settings (CPU 4, 6 GiB, 40 GiB, every key written out)"
else
  printf 'expected:\n%s\nactual:\n%s\n' "$expected_settings" "${settings:-<no output>}" >&2
  fail "test failed: the ci profile does not parse or drifted from the pinned settings"
  status=1
fi

# 4) The properties the profile is trusted for, each on its own so a later
#    change to the pinned values cannot drop one unnoticed.
# 4a) mounts is null, not an empty list: Colima reads [] (its default) as
#     "mount $HOME writable" (measured), null as no share.
if [[ "$(yq '.mounts | tag' "$managed")" == "!!null" ]]; then
  ok "test passed: mounts is null (no host share; [] would share \$HOME writable)"
else
  fail "test failed: mounts must be null — an empty list is Colima's default and shares \$HOME writable with the VM"
  status=1
fi
# 4b) The docker context, the host's ports and ~/.ssh/config are left alone.
if [[ "$(yq '.autoActivate' "$managed")" == "false" \
  && "$(yq '.portForwarder' "$managed")" == "none" \
  && "$(yq '.sshConfig' "$managed")" == "false" \
  && "$(yq '.forwardAgent' "$managed")" == "false" ]]; then
  ok "test passed: autoActivate false, portForwarder none, sshConfig false, forwardAgent false"
else
  fail "test failed: the ci profile must not switch the docker context, forward ports to the host, rewrite ~/.ssh/config or forward the SSH agent"
  status=1
fi
# 4c) The guard: the first provision script, after-boot (every start, before
#     docker), drops exactly the address the file names as the host gateway.
gateway="$(yq -r '.network.gatewayAddress' "$managed")"
# Command substitution drops the trailing newlines on both sides; the exact
# bytes are pinned by the settings check above.
script="$(yq -r '.provision[0].script' "$managed")"
if [[ "$(yq '.provision | length' "$managed")" == "3" \
  && "$(yq -r '.provision[0].mode' "$managed")" == "after-boot" \
  && "$script" == "${expected_script%$'\n'}" ]] \
  && grep -Fxq "    ip daddr $gateway drop" <<< "$script"; then
  ok "test passed: the after-boot provision script's guard drops the file's gateway address ($gateway)"
else
  printf 'expected script:\n%s\nactual:\n%s\n' "$expected_script" "$script" >&2
  fail "test failed: the guard must be the first of three provision scripts, after-boot, dropping forwarded traffic to network.gatewayAddress"
  status=1
fi

# 4d) The DNS script (#710): the second provision script, in dependency mode
#     (as root at every start, before Lima's apt-get update). Run here with
#     its /etc moved into a fixture and `ip` and `systemctl` faked: `sed -i`
#     goes through a fake too, since BSD sed reads its option differently.
dns_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-runner-vm-dns.XXXXXX")"
tmp_roots+=("$dns_root")
dns_conf="$dns_root/etc/dnsmasq.d/01-colima.conf"
mkdir -p "$dns_root/bin" "$dns_root/etc/dnsmasq.d"
# $dns_root goes in as a variable the script quotes, not as text: a TMPDIR
# with a space or an & must not become shell syntax or a sed replacement.
# shellcheck disable=SC2016
yq -r '.provision[1].script' "$managed" | sed 's#/etc/#"$DNS_TEST_ROOT"/etc/#g' > "$dns_root/script"
real_sed="$(command -v sed)"
cat > "$dns_root/bin/sed" <<SH
#!/bin/sh
if [ "\$1" = -i ]; then
  shift
  for file do :; done
  $(shell_single_quote "$real_sed") "\$@" > "\$file.new" && mv "\$file.new" "\$file"
else
  exec $(shell_single_quote "$real_sed") "\$@"
fi
SH
cat > "$dns_root/bin/ip" <<SH
#!/bin/sh
[ "\$*" = "-4 route show default" ] || exit 97
cat $(shell_single_quote "$dns_root/route")
[ ! -e $(shell_single_quote "$dns_root/ip-fails") ]
SH
cat > "$dns_root/bin/systemctl" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> $(shell_single_quote "$dns_root/systemctl-calls")
SH
cat > "$dns_root/bin/getent" <<SH
#!/bin/sh
[ "\$1" = ahostsv4 ] && [ "\$RES_OPTIONS" = "timeout:1 attempts:2" ] || exit 97
grep -Fxq -- "\$2" $(shell_single_quote "$dns_root/names") || exit 2
printf '192.0.2.1 STREAM %s\n' "\$2"
SH
chmod +x "$dns_root/bin/"*
# Nothing below may reach the host's own tools: a TMPDIR with a ":" splits
# the PATH entry, and on Linux the real systemctl and getent would answer.
for dns_tool in sed ip systemctl getent; do
  if [[ "$(PATH="$dns_root/bin:$PATH" command -v "$dns_tool")" != "$dns_root/bin/$dns_tool" ]]; then
    fail "test stopped: the fake $dns_tool is not first on PATH (a ':' in TMPDIR?)"
    exit 1
  fi
done
# dnsmasq's config as Colima 0.10.3 writes it, for the address $1.
dns_conf_for() {
  printf '%s\n' '# Generated by Colima' '# Do not edit this file manually' '' \
    'address=/host.docker.internal/192.168.5.2' "address=/colima.internal/$1" 'address=/colima-ci/127.0.0.1' '' \
    'server=192.168.5.2' '' 'interface=eth0' "listen-address=$1" 'bind-interfaces'
}
# dns_run ROUTE — a VM whose DNS was written for 192.168.5.4, started with
# the default route ROUTE; sets dns_rc.
dns_run() {
  printf '%s\n' "$1" > "$dns_root/route"
  printf '# Generated by Colima\n\nnameserver 192.168.5.4\n' > "$dns_root/etc/resolv.conf"
  : > "$dns_root/systemctl-calls"
  dns_rc=0
  DNS_TEST_ROOT="$dns_root" PATH="$dns_root/bin:$PATH" sh "$dns_root/script" 2>/dev/null || dns_rc=$?
}
if [[ "$(yq -r '.provision[1].mode' "$managed")" == "dependency" ]]; then
  ok "test passed: the DNS script is the second provision script, in dependency mode"
else
  fail "test failed: the DNS script must be the second provision script, in dependency mode (before Lima's apt-get update)"
  status=1
fi
# Another address than last time, with and without words after it; and the
# same address again.
for dns_ip in 192.168.5.3 192.168.5.30 192.168.5.4; do
  for dns_tail in ' metric 200 ' ''; do
    dns_conf_for 192.168.5.4 > "$dns_conf"
    dns_run "default via 192.168.5.2 dev eth0 proto dhcp src $dns_ip$dns_tail"
    if [[ "$dns_rc" -eq 0 && "$(cat "$dns_conf")" == "$(dns_conf_for "$dns_ip")" \
      && "$(cat "$dns_root/etc/resolv.conf")" == "nameserver $dns_ip" \
      && "$(cat "$dns_root/systemctl-calls")" == "restart dnsmasq" ]]; then
      ok "test passed: DNS written for 192.168.5.4, the VM now at $dns_ip (route tail '$dns_tail') -> dnsmasq and resolv.conf at $dns_ip, dnsmasq restarted"
    else
      printf 'rc=%s\nconf:\n%s\nresolv.conf:\n%s\nsystemctl:\n%s\n' "$dns_rc" "$(cat "$dns_conf")" "$(cat "$dns_root/etc/resolv.conf")" "$(cat "$dns_root/systemctl-calls")" >&2
      fail "test failed: the DNS script must move dnsmasq and resolv.conf from 192.168.5.4 to the VM's address $dns_ip"
      status=1
    fi
  done
done
# Not one default route with an address (also when only one of two has it),
# or ip itself failing -> nothing written, the script fails.
for dns_route in '' 'default via 192.168.5.2 dev eth0' \
  $'default via 192.168.5.2 dev eth0 src 192.168.5.3\ndefault via 10.0.0.1 dev eth1 src 10.0.0.2' \
  $'default via 192.168.5.2 dev eth0 proto dhcp src 192.168.5.3 metric 200\ndefault via 10.0.0.1 dev eth1' \
  $'default via 10.0.0.1 dev eth1\ndefault via 192.168.5.2 dev eth0 proto dhcp src 192.168.5.3 metric 200' \
  'ip fails: default via 192.168.5.2 dev eth0 src 192.168.5.3'; do
  rm -f "$dns_root/ip-fails"
  [[ "$dns_route" != 'ip fails: '* ]] || : > "$dns_root/ip-fails"
  dns_conf_for 192.168.5.4 > "$dns_conf"
  dns_run "${dns_route#ip fails: }"
  if [[ "$dns_rc" -ne 0 && "$(cat "$dns_conf")" == "$(dns_conf_for 192.168.5.4)" \
    && "$(tail -n 1 "$dns_root/etc/resolv.conf")" == "nameserver 192.168.5.4" && ! -s "$dns_root/systemctl-calls" ]]; then
    ok "test passed: default routes '${dns_route//$'\n'/ | }' -> the DNS script fails and writes nothing"
  else
    fail "test failed: without one address on the default route ('${dns_route//$'\n'/ | }') the DNS script must fail and write nothing (exit $dns_rc)"
    status=1
  fi
done
# The first start: Colima has not written its config yet -> left alone.
rm -f "$dns_conf" "$dns_root/ip-fails"
dns_run 'default via 192.168.5.2 dev eth0 proto dhcp src 192.168.5.3 metric 200 '
if [[ "$dns_rc" -eq 0 && ! -e "$dns_conf" && "$(tail -n 1 "$dns_root/etc/resolv.conf")" == "nameserver 192.168.5.4" \
  && ! -s "$dns_root/systemctl-calls" ]]; then
  ok "test passed: without Colima's dnsmasq config (the first start) the DNS script leaves everything alone"
else
  fail "test failed: without Colima's dnsmasq config the DNS script must exit 0 and change nothing (exit $dns_rc)"
  status=1
fi

# 4e) The DNS check the autostart wrapper and doctor run in the VM (their
#     tests pin the call to this text, test-lib.sh): the first of github.com
#     and colima.internal that resolves, else none; a getent that fails for
#     another reason than a name not found (2) is a failed check, not none.
for dns_case in 'github.com colima.internal=github.com' 'github.com=github.com' 'colima.internal=colima.internal' '=none'; do
  printf '%s\n' "${dns_case%=*}" | tr ' ' '\n' > "$dns_root/names"
  dns_rc=0
  dns_out="$(PATH="$dns_root/bin:$PATH" sh -c "$ci_vm_dns_script")" || dns_rc=$?
  if [[ "$dns_rc" -eq 0 && "$dns_out" == "${dns_case#*=}" ]]; then
    ok "test passed: the DNS check with '${dns_case%=*}' resolving -> ${dns_case#*=}"
  else
    fail "test failed: the DNS check with '${dns_case%=*}' resolving must print ${dns_case#*=} and exit 0, got '$dns_out' (exit $dns_rc)"
    status=1
  fi
done
printf '#!/bin/sh\nexit 1\n' > "$dns_root/bin/getent"
mkdir "$dns_root/empty"
for dns_path in "$dns_root/bin:$PATH" "$dns_root/empty"; do
  dns_rc=0
  dns_out="$(PATH="$dns_path" /bin/sh -c "$ci_vm_dns_script" 2>/dev/null)" || dns_rc=$?
  if [[ "$dns_rc" -ne 0 && -z "$dns_out" ]]; then
    ok "test passed: the DNS check with getent $([[ "$dns_path" == "$dns_root/empty" ]] && echo missing || echo failing) -> fails, does not say none"
  else
    fail "test failed: the DNS check must fail when getent cannot answer, got '$dns_out' (exit $dns_rc)"
    status=1
  fi
done

# 4f) The clock script (#828): the third provision script, after-boot. Run
#     here with its /etc moved into a fixture, a sudo that only runs its
#     command, and a systemctl that only logs, or fails for the arguments it
#     is told to. Lima's guest agent may lose the clock only while timesyncd
#     runs: any failing step must take the agent's file away again, also one
#     an earlier start left, and fail the script, or Colima's start output
#     says nothing (Codex review, PR #836).
clock_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ci-runner-vm-clock.XXXXXX")"
tmp_roots+=("$clock_root")
clock_agent="$clock_root/etc/systemd/system/lima-guestagent.service.d/dotfiles.conf"
clock_sync="$clock_root/etc/systemd/timesyncd.conf.d/dotfiles.conf"
mkdir -p "$clock_root/bin" "$clock_root/etc"
# shellcheck disable=SC2016
yq -r '.provision[2].script' "$managed" | sed 's#/etc/#"$CLOCK_TEST_ROOT"/etc/#g' > "$clock_root/script"
cat > "$clock_root/bin/sudo" <<'SH'
#!/bin/sh
exec "$@"
SH
cat > "$clock_root/bin/systemctl" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> $(shell_single_quote "$clock_root/systemctl-calls")
[ "\$*" != "\$(cat $(shell_single_quote "$clock_root/systemctl-fails"))" ]
SH
chmod +x "$clock_root/bin/"*
for clock_tool in sudo systemctl; do
  if [[ "$(PATH="$clock_root/bin:$PATH" command -v "$clock_tool")" != "$clock_root/bin/$clock_tool" ]]; then
    fail "test stopped: the fake $clock_tool is not first on PATH (a ':' in TMPDIR?)"
    exit 1
  fi
done
# clock_run FAILING — run the script with `systemctl FAILING` failing (none
# for an empty word); sets clock_rc.
clock_run() {
  printf '%s\n' "$1" > "$clock_root/systemctl-fails"
  : > "$clock_root/systemctl-calls"
  clock_rc=0
  CLOCK_TEST_ROOT="$clock_root" PATH="$clock_root/bin:$PATH" sh "$clock_root/script" 2>/dev/null || clock_rc=$?
}
# clock_state none|kept|old — /etc as before the first start, after a start
# that went through, or with other text in the two files.
clock_state() {
  rm -rf "$clock_root/etc/systemd"
  [[ "$1" != none ]] || return 0
  mkdir -p "${clock_agent%/*}" "${clock_sync%/*}"
  if [[ "$1" == kept ]]; then
    printf '[Service]\nCapabilityBoundingSet=~CAP_SYS_TIME\n' > "$clock_agent"
    printf '[Time]\nNTP=time.apple.com\nPollIntervalMaxSec=64\n' > "$clock_sync"
  else
    printf 'old\n' | tee "$clock_agent" > "$clock_sync"
  fi
}
# clock_report — what the last run left, for a failed case.
clock_report() {
  printf 'rc=%s\nsystemctl:\n%s\n' "$clock_rc" "$(cat "$clock_root/systemctl-calls")" >&2
  find "$clock_root/etc" -type f -exec sh -c 'printf "%s:\n" "$1"; cat "$1"' sh {} \; >&2
}
if [[ "$(yq -r '.provision[2].mode' "$managed")" == "after-boot" ]]; then
  ok "test passed: the clock script is the third provision script, in after-boot mode"
else
  fail "test failed: the clock script must be the third provision script, in after-boot mode"
  status=1
fi
clock_give_back=$'daemon-reload\nrestart lima-guestagent'
for clock_before in none kept old; do
  clock_state "$clock_before"
  clock_run ''
  if [[ "$clock_rc" -eq 0 \
    && "$(cat "$clock_agent")" == $'[Service]\nCapabilityBoundingSet=~CAP_SYS_TIME' \
    && "$(cat "$clock_sync")" == $'[Time]\nNTP=time.apple.com\nPollIntervalMaxSec=64' \
    && "$(cat "$clock_root/systemctl-calls")" == $'restart systemd-timesyncd\nis-active --quiet systemd-timesyncd\n'"$clock_give_back" ]]; then
    ok "test passed: the clock script with its files before the start: $clock_before -> timesyncd restarted and running, then the agent without the clock"
  else
    clock_report
    fail "test failed: the clock script (files before the start: $clock_before) must write both files, and restart the agent only after timesyncd runs"
    status=1
  fi
done
# Each step failing, at the first start and at one that finds the agent's
# file there. `restart lima-guestagent` fails again while giving back: the
# file must be gone even so.
for clock_before in none kept; do
  for clock_failing in 'restart systemd-timesyncd' 'is-active --quiet systemd-timesyncd' daemon-reload 'restart lima-guestagent'; do
    clock_state "$clock_before"
    clock_run "$clock_failing"
    clock_want="$clock_give_back"
    [[ "$clock_failing" != daemon-reload ]] || clock_want=daemon-reload
    if [[ "$clock_rc" -ne 0 && ! -e "$clock_agent" && "$(cat "$clock_root/systemctl-calls")" == *$'\n'"$clock_want" ]]; then
      ok "test passed: the clock script, systemctl $clock_failing failing (files before the start: $clock_before) -> fails, and the agent's file is gone"
    else
      clock_report
      fail "test failed: with systemctl $clock_failing failing (files before the start: $clock_before) the clock script must fail and take the agent's file away again"
      status=1
    fi
  done
  # A file that cannot be written: a directory is in its place.
  clock_state "$clock_before"
  rm -f "$clock_sync"
  mkdir -p "$clock_sync"
  clock_run ''
  if [[ "$clock_rc" -ne 0 && ! -e "$clock_agent" && "$(cat "$clock_root/systemctl-calls")" == "$clock_give_back" ]]; then
    ok "test passed: the clock script, timesyncd's file not writable (files before the start: $clock_before) -> fails, and the agent's file is gone"
  else
    clock_report
    fail "test failed: with timesyncd's file not writable (files before the start: $clock_before) the clock script must fail and take the agent's file away again"
    status=1
  fi
done
# After a start that failed, the next one goes through.
clock_state kept
clock_run 'restart systemd-timesyncd'
clock_run ''
if [[ "$clock_rc" -eq 0 && "$(cat "$clock_agent")" == $'[Service]\nCapabilityBoundingSet=~CAP_SYS_TIME' ]]; then
  ok "test passed: the clock script after a start at which timesyncd failed -> the agent without the clock again"
else
  clock_report
  fail "test failed: the clock script must take the clock from the agent again once timesyncd runs"
  status=1
fi

# 5) Modes: a stock Colima home is 0755 with 0644 configs; apply changes no
#    permission on such a host.
file_mode_got="$(file_mode "$managed")"
dir_mode_got="$(file_mode "$personal_root/home/.colima/ci")"
if [[ "$file_mode_got" == "644" && "$dir_mode_got" == "755" ]]; then
  ok "test passed: colima.yaml 0644 in a 0755 directory"
else
  fail "test failed: expected colima.yaml 0644 / directory 0755, got $file_mode_got / $dir_mode_got"
  status=1
fi

# 6) The rest of ~/.colima is Colima's: the default profile (the otel
#    backend's VM) and the lima state survive apply byte-identical.
if cmp -s "$personal_root/seed/default.yaml" "$personal_root/home/.colima/default/colima.yaml" \
  && cmp -s "$personal_root/seed/lima.yaml" "$personal_root/home/.colima/_lima/colima/lima.yaml"; then
  ok "test passed: the default profile and Colima's state next to the managed file survive apply"
else
  fail "test failed: apply touched Colima's own files next to the managed ci profile"
  status=1
fi

suite_end "$status"
