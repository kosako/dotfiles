#!/usr/bin/env bash
set -euo pipefail

# Gating + safety test for the ssh-1password module (issue #17). The managed
# ~/.ssh/config is applied for the personal profile (module membership), and the
# 1Password SSH agent setting inside it is gated by enable1PasswordSSH. Both the
# on and off capability states are exercised (off is forced in a throwaway
# source copy so the test is independent of the committed default). The test
# also fixes the safety contract: the managed config carries no host names, no
# keys, and never an agent/forwarding setting on Host * (machine-specific hosts
# live in the Include'd ~/.ssh/config.local; see docs/ssh.md).
# Renders into throwaway destinations; never touches the real home directory.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

if ! command -v chezmoi >/dev/null 2>&1; then
  fail "chezmoi not found; render tests require it"
  exit 1
fi

status=0

# One throwaway base dir holds every source copy and rendered home, so cleanup
# is a single rm and nothing leaks. Created in this (parent) scope on purpose:
# mktemp inside a $(...) helper would run in a subshell and never be cleaned.
base="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-ssh.XXXXXX")"
cleanup() {
  rm -rf "$base"
}
trap cleanup EXIT

# Renders use render_personal_into (test-lib.sh): each call gets its own
# root (config + home) under base, which the single trap cleans up.

section "ssh-1password gating"

# 1) enable1PasswordSSH=true: managed config carries the 1Password agent for
#    github.com (scoped) and the local Include. personal's committed default is
#    true, so render from the real source.
on_root="$base/on"
if ! render_personal_into "$DOTFILES_ROOT" "$on_root"; then
  fail "test failed: personal apply (enable1PasswordSSH=true) did not render"
  exit 1
fi
on_cfg="$on_root/home/.ssh/config"
if [[ ! -f "$on_cfg" ]]; then
  fail "test failed: ~/.ssh/config not applied for personal (module membership)"
  status=1
elif grep -q '^Host github.com$' "$on_cfg" \
  && grep -Fqx '    IdentityAgent "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"' "$on_cfg" \
  && grep -q '^Match all$' "$on_cfg" \
  && grep -q '^Include config.local$' "$on_cfg"; then
  ok "test passed: enable1PasswordSSH=true emits scoped github.com agent + Match all + Include config.local"
else
  fail "test failed: enable1PasswordSSH=true config missing github.com agent or Include"
  status=1
fi

# 2) enable1PasswordSSH=false: the config is still applied (module membership),
#    but the agent setting is NOT emitted; the Include escape hatch remains.
#    Force the value in a copy so the test is independent of the committed default.
off_fixture="$base/off-fixture"
mkdir -p "$off_fixture"
make_flipped_source "$off_fixture"
flip_personal_capability "$off_fixture/src" enable1PasswordSSH false
off_root="$base/off"
if ! render_personal_into "$off_fixture/src" "$off_root"; then
  fail "test failed: personal apply (enable1PasswordSSH=false) did not render"
  exit 1
fi
off_cfg="$off_root/home/.ssh/config"
if [[ ! -f "$off_cfg" ]]; then
  fail "test failed: ~/.ssh/config not applied when enable1PasswordSSH=false"
  status=1
elif grep -q 'IdentityAgent' "$off_cfg" || grep -q 'github.com' "$off_cfg"; then
  fail "test failed: agent setting emitted while enable1PasswordSSH=false"
  status=1
elif grep -q '^Include config.local$' "$off_cfg"; then
  ok "test passed: enable1PasswordSSH=false emits no agent setting, keeps Include config.local"
else
  fail "test failed: enable1PasswordSSH=false config missing Include config.local"
  status=1
fi

section "ssh safety contract"

# 3) The managed config must never carry host names, keys, or a broad
#    agent/forwarding setting on Host *. github.com (a public host) is the only
#    allowed Host; everything machine-specific belongs in ~/.ssh/config.local.
if [[ -f "$on_cfg" ]]; then
  host_lines="$(grep -c '^Host ' "$on_cfg" || true)"
  if grep -qE '^Host \*' "$on_cfg"; then
    fail "test failed: managed config has a Host * block (agent/forwarding must not be broad)"
    status=1
  elif grep -q 'ForwardAgent' "$on_cfg"; then
    fail "test failed: managed config sets ForwardAgent (out of scope; never broadly enabled)"
    status=1
  elif grep -q 'IdentityFile' "$on_cfg"; then
    fail "test failed: managed config references a key file (keys are never managed)"
    status=1
  elif [[ "$host_lines" -ne 1 ]]; then
    fail "test failed: managed config has $host_lines Host blocks; only Host github.com is allowed"
    status=1
  else
    ok "test passed: managed config carries no Host *, no keys, only the public github.com host"
  fi
fi

section "ssh -G resolution (Include is global, managed-wins)"

# 4) Behavioral check with the real ssh parser. A text match alone missed the
#    bug where `Include config.local` sat inside the Host github.com block and
#    was only read when connecting to github.com (#121). Point the Include at a
#    throwaway config.local that defines a host the managed config does NOT, and
#    assert ssh resolves it (proves the Include is global) and that github.com
#    still gets the managed agent (proves managed-wins). Relative Include paths
#    resolve under ~/.ssh, so rewrite to an absolute path for an isolated test.
#    The config.local host must also get config.local's own agent, not the
#    1Password one: the agent is scoped to github.com (docs/ssh.md), and moving
#    IdentityAgent out of that block (under Match all, say) passed every check
#    above, because they only look at the text and at github.com (#578).
if ! command -v ssh >/dev/null 2>&1; then
  item "ssh not found; skipping ssh -G resolution check"
elif [[ -f "$on_cfg" ]]; then
  probe_local="$base/config.local"
  cat > "$probe_local" <<EOF
Host probe-vm
  HostName 10.9.8.7
  User probeuser
Host *
  IdentityAgent /tmp/probe-local.sock
EOF
  probe_cfg="$base/probe-config"
  sed "s#^Include config.local\$#Include $probe_local#" "$on_cfg" > "$probe_cfg"

  # IdentityAgent paths contain a space ("Group Containers"), so capture the
  # whole value after the keyword rather than a single field.
  probe_host="$(ssh -G -F "$probe_cfg" probe-vm 2>/dev/null | sed -n 's/^hostname //p')"
  probe_agent="$(ssh -G -F "$probe_cfg" probe-vm 2>/dev/null | sed -n 's/^identityagent //p')"
  gh_agent="$(ssh -G -F "$probe_cfg" github.com 2>/dev/null | sed -n 's/^identityagent //p')"

  if [[ "$probe_host" != "10.9.8.7" ]]; then
    fail "test failed: config.local host not resolved (Include is not global): hostname=$probe_host"
    status=1
  elif [[ "$gh_agent" != *"1password/t/agent.sock" ]]; then
    fail "test failed: github.com did not keep the managed agent (managed-wins broken): identityagent=$gh_agent"
    status=1
  elif [[ "$probe_agent" != "/tmp/probe-local.sock" ]]; then
    fail "test failed: a config.local host did not get config.local's agent (the 1Password agent is not scoped to github.com): identityagent=$probe_agent"
    status=1
  else
    ok "test passed: ssh resolves a config.local-only host (global Include) with its own agent, and github.com keeps the managed agent (managed-wins, agent scoped)"
  fi
fi

section "moving an existing ~/.ssh/config (docs/ssh.md)"

# 5) The copy of the migration steps, as the doc writes it, run in a HOME of
#    its own (#793). It copies the hosts once, and leaves a config.local that
#    is already there alone. The managed config copied to config.local would
#    include itself, and ssh then fails for every host.
move_block="$(sed -n '/^## 既存 `~\/.ssh\/config` からの移行$/,/^## /p' "$DOTFILES_ROOT/docs/ssh.md" \
  | sed -n '/^ *```sh$/,/^ *```$/p' | sed '/^ *```/d')"
move_case() {
  local name="$1" home="$base/move-$2" config="$3" local_before="$4" local_after="$5" got
  mkdir -p "$home/.ssh"
  cp "$config" "$home/.ssh/config"
  [[ -z "$local_before" ]] || printf '%s\n' "$local_before" > "$home/.ssh/config.local"
  HOME="$home" sh -c "$move_block" >/dev/null
  got="$(cat "$home/.ssh/config.local" 2>/dev/null || true)"
  if [[ "$got" == "$local_after" ]] && cmp -s "$config" "$home/.ssh/config"; then
    ok "test passed: migration copy: $name"
  else
    fail "test failed: migration copy: $name: config.local must be '$local_after', got '$got'"
    status=1
  fi
}
if [[ "$move_block" != *"cp ~/.ssh/config ~/.ssh/config.local"* ]]; then
  fail "test failed: docs/ssh.md no longer holds the copy of the migration steps"
  status=1
else
  printf 'Host old-vm\n  HostName 10.1.2.3\n' > "$base/conf-old"
  move_case "no config.local yet -> the hosts are copied" first "$base/conf-old" "" "$(cat "$base/conf-old")"
  move_case "a config.local is there -> not overwritten" kept "$base/conf-old" "Host mine" "Host mine"
  move_case "the managed config -> not copied into the file it includes" managed "$on_cfg" "" ""
  move_case "the managed config and a config.local -> not overwritten" both "$on_cfg" "Host mine" "Host mine"
  # An Include that reads config.local without naming it, in the forms ssh
  # takes: a pattern, and a keyword in another case joined by "=".
  printf 'Include config.*\nHost old-vm\n  HostName 10.1.2.3\n' > "$base/conf-glob"
  move_case "an Include with a pattern -> not copied" glob "$base/conf-glob" "" ""
  printf 'Host old-vm\n  HostName 10.1.2.3\n\tinclude="config.local"\n' > "$base/conf-equals"
  move_case "an include=... -> not copied" equals "$base/conf-equals" "" ""
  printf '# Include nothing here\nHost include-vm\n  HostName 10.1.2.3\n' > "$base/conf-comment"
  move_case "the word in a comment or a host name -> the hosts are copied" comment "$base/conf-comment" "" "$(cat "$base/conf-comment")"
fi

if [[ "$status" -eq 0 ]]; then
  ok "ssh tests passed"
fi
exit "$status"
