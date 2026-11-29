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
# left alone, no port forwarded to the host, ~/.ssh/config left alone, and
# one after-boot provision script whose guard drops the address the file
# names as the host gateway, (5) land 0644 in 0755 directories, and (6)
# leave the rest of ~/.colima (the default profile, Colima's state)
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
trap cleanup EXIT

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
expected_settings='{"arch":"aarch64","autoActivate":false,"binfmt":true,"cpu":4,"cpuType":"","disk":40,"diskImage":"","docker":{},"env":{},"forceDiskImage":false,"forwardAgent":false,"hostname":"colima-ci","kubernetes":{"enabled":false,"k3sArgs":["--disable=traefik"],"port":0,"version":"v1.35.0+k3s1"},"memory":6,"modelRunner":"docker","mountInotify":false,"mountType":"virtiofs","mounts":null,"nestedVirtualization":false,"network":{"address":false,"dns":null,"dnsHosts":{},"gatewayAddress":"192.168.5.2","hostAddresses":false,"interface":"en0","mode":"shared","preferredRoute":false},"portForwarder":"none","provision":[{"mode":"after-boot","script":"set -eu\nsudo nft -f - <<'"'"'NFT'"'"'\ntable inet dotfiles_ci_guard\ndelete table inet dotfiles_ci_guard\ntable inet dotfiles_ci_guard {\n  chain forward {\n    type filter hook forward priority filter - 10; policy accept;\n    ip daddr 192.168.5.2 drop\n    meta nfproto ipv6 drop\n  }\n}\nNFT\n"}],"rootDisk":20,"rosetta":false,"runtime":"docker","sshConfig":false,"sshPort":0,"vmType":"vz"}'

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
# 4c) One provision script, after-boot (every start, before docker), whose
#     guard drops exactly the address the file names as the host gateway.
gateway="$(yq -r '.network.gatewayAddress' "$managed")"
# Command substitution drops the trailing newlines on both sides; the exact
# bytes are pinned by the settings check above.
script="$(yq -r '.provision[0].script' "$managed")"
if [[ "$(yq '.provision | length' "$managed")" == "1" \
  && "$(yq -r '.provision[0].mode' "$managed")" == "after-boot" \
  && "$script" == "${expected_script%$'\n'}" ]] \
  && grep -Fxq "    ip daddr $gateway drop" <<< "$script"; then
  ok "test passed: one after-boot provision script, and its guard drops the file's gateway address ($gateway)"
else
  printf 'expected script:\n%s\nactual:\n%s\n' "$expected_script" "$script" >&2
  fail "test failed: the guard must be the one after-boot provision script, dropping forwarded traffic to network.gatewayAddress"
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

exit "$status"
