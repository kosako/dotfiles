#!/usr/bin/env bash
set -euo pipefail

# Gating, content and behavior tests for the dev-tunnel module (#706): the
# command ~/.local/bin/dev-tunnel, which forwards a remote Mac's development
# servers to the same localhost ports here over one SSH connection of its
# own. It must (1) be applied for personal and not for work, (2) carry the
# managed-by header and the rendered allowNetworkTunnels, (3) refuse a
# configuration of any other form before running ssh, (4) start one master
# with a control socket of its own and forward each port on 127.0.0.1 and
# ::1 only, both or neither, (5) keep fixed and temporary ports apart, with
# no temporary port carried into a new connection, (6) close only its own
# connection, (7) report a lost connection, a port in use and a failed
# connect as failures, and (8) connect nothing when allowNetworkTunnels is
# false.
# Renders into throwaway destinations; never touches the real home or runs
# a real ssh: a fake ssh (below) keeps a master's state in files and copies
# what OpenSSH 10 was measured to do (#706): a repeated forward is accepted,
# a port in use fails with exit 255, a cancel of a forward that is not there
# prints an error and exits 0, and -O check prints "Master running (pid=N)".

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

if ! command -v chezmoi >/dev/null 2>&1; then
  fail "chezmoi not found; dev-tunnel tests require it"
  exit 1
fi
python3_bin="$(command -v python3 || true)"
if [[ -z "$python3_bin" ]]; then
  fail "python3 not found; the fake ssh makes the master's unix socket with it"
  exit 1
fi
if ! command -v perl >/dev/null 2>&1; then
  fail "perl not found; dev-tunnel status bounds its remote check with it"
  exit 1
fi

umask 022

status=0
# Under /tmp, not TMPDIR: dev-tunnel refuses a control socket path over 86
# characters (a unix socket path, plus the 17 characters ssh adds while it
# creates one), and macOS's TMPDIR (/var/folders/...) alone takes about 50.
base="$(mktemp -d /tmp/dotfiles-dt.XXXXXX)"
cleanup() {
  chmod -R u+rwx "$base" 2>/dev/null || true
  rm -rf "$base"
}
trap cleanup EXIT

rel=".local/bin/dev-tunnel"

pass() {
  ok "test passed: $1"
}
failed() {
  printf '%s\n' "${out-}" >&2
  fail "test failed: $1"
  status=1
}

section "dev-tunnel: managed set per profile"

# 1) personal applies the command, executable; work does not, and a file of
#    its own at the path stays byte-identical.
personal_root="$base/personal"
if ! render_profile_into "$DOTFILES_ROOT" "$personal_root" personal; then
  fail "test failed: personal apply did not render"
  exit 1
fi
dt_on="$personal_root/home/$rel"
if [[ -f "$dt_on" && -x "$dt_on" ]]; then
  pass "personal applies $rel, executable"
else
  fail "test failed: personal did not apply an executable $rel"
  exit 1
fi
work_root="$base/work"
mkdir -p "$work_root/home/.local/bin"
printf 'own dev-tunnel\n' >"$work_root/own"
cp "$work_root/own" "$work_root/home/$rel"
if ! render_profile_into "$DOTFILES_ROOT" "$work_root" work; then
  fail "test failed: work apply did not render"
  exit 1
fi
if cmp -s "$work_root/own" "$work_root/home/$rel"; then
  pass "work leaves a file of its own at $rel untouched (module not listed)"
else
  failed "work apply changed $rel although it does not list dev-tunnel"
fi

section "dev-tunnel: rendered content"

# 2) The header (doctor's orphan scan) on line 2 after the shebang, the
#    capability rendered as a literal, and no home path baked in.
if sed -n 1p "$dt_on" | grep -Fxq '#!/bin/bash' && sed -n 2p "$dt_on" | grep -Fq "Managed by chezmoi"; then
  pass "the command starts with #!/bin/bash and carries the managed-by header on line 2"
else
  failed "the command must start with #!/bin/bash and carry the managed-by header on line 2"
fi
if [[ "$(grep -c '^allow_tunnels=' "$dt_on")" -eq 1 ]] && grep -Fxq 'allow_tunnels=true' "$dt_on"; then
  pass "personal renders allow_tunnels=true (allowNetworkTunnels)"
else
  failed "personal must render exactly one allow_tunnels=true line"
fi
if ! grep -Fq "$personal_root" "$dt_on" && ! grep -Fq '{{' "$dt_on"; then
  pass "the rendered command holds no home path and no template left over"
else
  failed "the rendered command holds the render's home path or template text"
fi
off_parent="$base/off"
mkdir -p "$off_parent"
make_flipped_source "$off_parent"
flip_personal_capability "$off_parent/src" allowNetworkTunnels false
if ! render_profile_into "$off_parent/src" "$off_parent/root" personal; then
  fail "test failed: personal apply with allowNetworkTunnels=false did not render"
  exit 1
fi
dt_off="$off_parent/root/home/$rel"
if [[ -x "$dt_off" ]] && grep -Fxq 'allow_tunnels=false' "$dt_off"; then
  pass "allowNetworkTunnels=false renders allow_tunnels=false"
else
  failed "allowNetworkTunnels=false must render allow_tunnels=false"
fi

# ---- the fake ssh and the runs

fakebin="$base/bin"
fake="$base/fake"
mkdir -p "$fakebin"
cat >"$fakebin/ssh" <<'EOF'
#!/usr/bin/env bash
# The fake ssh of test-dev-tunnel.sh. FAKE_SSH_DIR keeps the master's state:
# master (its pid), forwards (one -L spec per line), calls (every argv).
# Flags in the same directory: connect_fail, no_socket_answer, probe_fail,
# busy (binds in use, "127.0.0.1:PORT" or "[::1]:PORT"), apps (ports that
# answer on the remote).
set -u
f="$FAKE_SSH_DIR"
printf '%s\n' "$*" >>"$f/calls"
ctl="" op="" master=0 host="" specs=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -S) ctl="$2"; shift 2 ;;
    -O) op="$2"; shift 2 ;;
    -L) specs+=("$2"); shift 2 ;;
    -o | -F | -p | -l | -i) shift 2 ;;
    -M) master=1; shift ;;
    -f | -N | -T | -n) shift ;;
    -*) printf 'fake ssh: unexpected option %s\n' "$1" >&2; exit 254 ;;
    *) host="$1"; shift; break ;;
  esac
done
alive() {
  [[ -f "$f/master" && -S "$ctl" ]]
}
if [[ "$master" -eq 1 ]]; then
  if [[ -f "$f/connect_fail" ]]; then
    printf 'ssh: Could not resolve hostname %s: nodename nor servname provided\n' "$host" >&2
    exit 255
  fi
  if [[ -e "$ctl" ]]; then
    # OpenSSH goes on without a socket: a connection nothing controls.
    printf 'ControlSocket %s already exists, disabling multiplexing\n' "$ctl" >&2
    printf 'uncontrolled\n' >>"$f/uncontrolled"
    exit 0
  fi
  "$FAKE_PY" -I -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$ctl" || exit 255
  pid=$(($(cat "$f/next_pid" 2>/dev/null || echo 4000) + 1))
  printf '%s\n' "$pid" >"$f/next_pid"
  [[ -f "$f/no_socket_answer" ]] || printf '%s\n' "$pid" >"$f/master"
  : >"$f/forwards"
  exit 0
fi
case "$op" in
  check)
    if alive; then
      printf 'Master running (pid=%s)\r\n' "$(cat "$f/master")" >&2
      exit 0
    fi
    printf 'Control socket connect(%s): No such file or directory\r\n' "$ctl" >&2
    exit 255
    ;;
  forward)
    alive || exit 255
    for spec in "${specs[@]}"; do
      if grep -Fxq "${spec%%:localhost:*}" "$f/busy" 2>/dev/null; then
        printf 'mux_client_forward: forwarding request failed: Port forwarding failed\r\n' >&2
        printf 'muxclient: master forward request failed\r\n' >&2
        exit 255
      fi
      grep -Fxq "$spec" "$f/forwards" || printf '%s\n' "$spec" >>"$f/forwards"
    done
    exit 0
    ;;
  cancel)
    alive || exit 255
    for spec in "${specs[@]}"; do
      if grep -Fxq "$spec" "$f/forwards"; then
        grep -Fxv "$spec" "$f/forwards" >"$f/forwards.new" || true
        mv "$f/forwards.new" "$f/forwards"
      else
        printf 'mux_client_forward: forwarding request failed: port not forwarded\r\n' >&2
        printf 'muxclient: master cancel forward request failed\r\n' >&2
      fi
    done
    exit 0
    ;;
  exit)
    alive || exit 255
    rm -f "$f/master" "$f/forwards" "$ctl"
    printf 'Exit request sent.\r\n' >&2
    exit 0
    ;;
  "")
    # A remote command through the master: dev-tunnel status's check.
    alive || exit 255
    [[ -f "$f/probe_fail" ]] && exit 255
    ports="${1#*for p in }"
    ports="${ports%%;*}"
    for p in $ports; do
      if grep -Fxq "$p" "$f/apps" 2>/dev/null; then
        printf '%s up\n' "$p"
      else
        printf '%s down\n' "$p"
      fi
    done
    exit 0
    ;;
esac
printf 'fake ssh: unexpected -O %s\n' "$op" >&2
exit 254
EOF
chmod +x "$fakebin/ssh"

dt_home="$base/h"
cfg="$dt_home/.config/dotfiles/dev-tunnel.local"
state="$dt_home/.local/state/dotfiles/dev-tunnel"
ctl="$state/ctl"
mkdir -p "$dt_home/.config/dotfiles"

# fresh — no master, no state, no flags.
fresh() {
  rm -rf "$fake" "$dt_home/.local"
  mkdir -p "$fake"
}
# dt [ARG...] — run the command under test (dt_bin, the personal render
# unless set) with the fixture home and the fake ssh; out holds stdout and
# stderr, rc the exit code.
dt_bin="$dt_on"
dt() {
  out="$(HOME="$dt_home" FAKE_SSH_DIR="$fake" FAKE_PY="$python3_bin" PATH="$fakebin:/usr/bin:/bin" "$dt_bin" "$@" 2>&1)" && rc=0 || rc=$?
}
calls() {
  cat "$fake/calls" 2>/dev/null || true
}
masters_started() {
  grep -c '^-f -N -M ' "$fake/calls" 2>/dev/null || true
}
has_forward() {
  grep -Fxq "$1" "$fake/forwards" 2>/dev/null
}
fwd_lines() {
  grep -c ":$1:localhost:$1\$" "$fake/forwards" 2>/dev/null || true
}

section "dev-tunnel: configuration"

# 3) A missing, symlinked or malformed configuration stops before ssh runs
#    (exit 2), with the line and the reason.
fresh
rm -f "$cfg"
dt up
if [[ "$rc" -eq 2 ]] && grep -Fq "not configured: $cfg is absent" <<<"$out" && [[ -z "$(calls)" ]]; then
  pass "a missing configuration is reported (exit 2) and ssh is not run"
else
  failed "a missing configuration must be reported with exit 2 before ssh runs"
fi
bad_config() {
  local desc="$1" want="$2"
  shift 2
  fresh
  rm -f "$cfg"
  printf '%s\n' "$@" >"$cfg"
  dt up
  if [[ "$rc" -eq 2 ]] && grep -Fq "$want" <<<"$out" && [[ -z "$(calls)" ]]; then
    pass "configuration refused before ssh runs: $desc"
  else
    failed "configuration must be refused with exit 2 before ssh runs: $desc"
  fi
}
bad_config "an unknown key" "line 2: unknown key: hosts" "# comment" "hosts mini"
bad_config "a port over 65535" "line 2: not a port (1-65535): 70000" "host mini" "ports 3000 70000"
bad_config "a port that is not a number" "line 2: not a port (1-65535): 30x0" "host mini" "ports 30x0"
bad_config "a port listed twice (across lines)" "line 3: port 3000 is listed twice" "host mini" "ports 3000" "ports 3000"
bad_config "a port with a leading zero" "line 2: not a port (1-65535): 03000" "host mini" "ports 03000"
bad_config "host given twice" "line 2: host is given twice" "host mini" "host other"
bad_config "a host of two words" "host must be one SSH alias" "host mini extra"
bad_config "a host that would be an ssh option" "host must be one SSH alias" "host -oProxyCommand=x"
bad_config "a host with a user part" "host must be one SSH alias" "host me@mini"
bad_config "no host line" "has no \"host <ssh alias>\" line" "ports 3000"
bad_config "a control character" "line 1: a control character" $'host mini\r'
fresh
rm -f "$cfg"
printf 'host mini\n' >"$base/real-config"
ln -s "$base/real-config" "$cfg"
dt up
if [[ "$rc" -eq 2 ]] && grep -Fq "must be a readable regular file (not a symlink)" <<<"$out" && [[ -z "$(calls)" ]]; then
  pass "a symlinked configuration is refused before ssh runs"
else
  failed "a symlinked configuration must be refused with exit 2"
fi
rm -f "$cfg"
printf '# dev-tunnel\n\nhost mini\nports\t3000 3001\n  ports 5173\n' >"$cfg"

section "dev-tunnel: up"

# 4) up starts one master with a socket of its own, then forwards each fixed
#    port on 127.0.0.1 and ::1 to localhost there; nothing else is bound.
fresh
dt up
if [[ "$rc" -eq 0 ]] && [[ "$(masters_started)" -eq 1 ]] \
  && grep -Fq "connected to mini (master pid 4001)" <<<"$out" \
  && grep -Fq "forwarded: http://localhost:3000" <<<"$out" \
  && grep -Fq "forwarded: http://localhost:5173" <<<"$out"; then
  pass "up connects once and forwards every fixed port"
else
  failed "up must connect once and forward every fixed port (exit 0)"
fi
# master_opts_ok LINE — the master's argv as the fake logged it: in the
# background with the dedicated socket, every pinned option, the alias last.
master_opts_ok() {
  local line="$1" opt
  [[ "$line" == "-f -N -M -S $ctl "* && "$line" == *" mini" ]] || return 1
  for opt in ControlPersist=no ClearAllForwardings=yes ExitOnForwardFailure=yes GatewayPorts=no \
    RemoteCommand=none RequestTTY=no PermitLocalCommand=no ForwardAgent=no ForwardX11=no \
    ConnectTimeout=15 ServerAliveInterval=15 ServerAliveCountMax=3; do
    [[ "$line" == *" -o $opt "* ]] || return 1
  done
}
master_line="$(grep '^-f -N -M ' "$fake/calls" || true)"
if master_opts_ok "$master_line"; then
  pass "the master runs in the background with its own control socket, no forward from the SSH config and keepalives"
else
  out="$master_line"
  failed "the master must be started as -f -N -M -S <socket> with the pinned options"
fi
expected_forwards="$(for p in 3000 3001 5173; do
  printf '127.0.0.1:%s:localhost:%s\n[::1]:%s:localhost:%s\n' "$p" "$p" "$p" "$p"
done)"
if [[ "$(cat "$fake/forwards")" == "$expected_forwards" ]]; then
  pass "each fixed port listens on 127.0.0.1 and ::1 only and goes to localhost there"
else
  out="$(cat "$fake/forwards")"
  failed "the forwards must be exactly 127.0.0.1 and [::1] to localhost for each fixed port"
fi
if grep -v -- "-S $ctl " "$fake/calls" >/dev/null; then
  out="$(calls)"
  failed "every ssh run must go through the dedicated control socket"
else
  pass "every ssh run goes through the dedicated control socket"
fi
if [[ "$(LC_ALL=C ls -ld "$state" | cut -c1-10)" == "drwx------" ]]; then
  pass "the state directory is private (0700)"
else
  out="$(ls -ld "$state")"
  failed "the state directory must be 0700"
fi
dt up
if [[ "$rc" -eq 0 ]] && [[ "$(masters_started)" -eq 1 ]] \
  && grep -Fq "already connected to mini (master pid 4001)" <<<"$out" \
  && [[ "$(grep -c '^-S .* -O forward ' "$fake/calls")" -eq 6 ]]; then
  pass "a second up keeps the one connection and forwards nothing again"
else
  failed "a second up must not start another master or forward again"
fi

section "dev-tunnel: status"

# 5) status tells the forward and the remote app apart.
printf '3000\n' >"$fake/apps"
dt status
if [[ "$rc" -eq 0 ]] && grep -Fq "connection: up (master pid 4001)" <<<"$out" \
  && grep -Eq '^  3000  fixed +forwarded +responding$' <<<"$out" \
  && grep -Eq '^  3001  fixed +forwarded +not responding$' <<<"$out"; then
  pass "status shows each port's forward and whether the app answers on the remote"
else
  failed "status must show the forward and the remote app separately"
fi
: >"$fake/probe_fail"
dt status
if [[ "$rc" -eq 0 ]] && grep -Eq '^  3000  fixed +forwarded +unknown$' <<<"$out"; then
  pass "status shows the app as unknown when the remote check fails"
else
  failed "a failed remote check must show the app as unknown"
fi
rm -f "$fake/probe_fail"

section "dev-tunnel: add and remove"

# 6) add forwards a temporary port; remove cancels it, and only it.
dt add 4321
if [[ "$rc" -eq 0 ]] && grep -Fq "4321  temporary  forwarded: http://localhost:4321" <<<"$out" \
  && has_forward "127.0.0.1:4321:localhost:4321" && has_forward "[::1]:4321:localhost:4321"; then
  pass "add forwards a temporary port on both loopbacks"
else
  failed "add must forward the port on 127.0.0.1 and ::1"
fi
dt add 4321 3000
if [[ "$rc" -eq 0 ]] && grep -Fq "4321  temporary  forwarded (already)" <<<"$out" \
  && grep -Fq "3000  fixed      forwarded (already)" <<<"$out" \
  && [[ "$(grep -c -- '-O forward -L .*:4321:' "$fake/calls")" -eq 2 ]]; then
  pass "add of a port already forwarded (temporary or fixed) changes nothing"
else
  failed "add of a port already forwarded must not forward it again"
fi
dt status
if grep -Eq '^  4321  temporary +forwarded ' <<<"$out"; then
  pass "status lists the temporary port as temporary"
else
  failed "status must list 4321 as temporary"
fi
dt add 12ab
if [[ "$rc" -eq 2 ]] && grep -Fq "not a port (1-65535): 12ab" <<<"$out"; then
  pass "add refuses a value that is not a port (exit 2)"
else
  failed "add must refuse a value that is not a port with exit 2"
fi
dt remove 4321
if [[ "$rc" -eq 0 ]] && grep -Fq "4321  temporary  removed" <<<"$out" \
  && [[ "$(fwd_lines 4321)" -eq 0 && "$(fwd_lines 3000)" -eq 2 ]]; then
  pass "remove cancels both binds of the temporary port and leaves the others"
else
  failed "remove must cancel only the temporary port"
fi
dt remove 3000
if [[ "$rc" -eq 1 ]] && grep -Fq "3000 is a fixed port of the configuration" <<<"$out" && [[ "$(fwd_lines 3000)" -eq 2 ]]; then
  pass "remove refuses a fixed port and keeps it forwarded"
else
  failed "remove must refuse a fixed port (exit 1)"
fi
dt remove 9999
if [[ "$rc" -eq 1 ]] && grep -Fq "9999 is not forwarded by dev-tunnel" <<<"$out"; then
  pass "remove of a port dev-tunnel does not forward fails (exit 1)"
else
  failed "remove of an unknown port must fail with exit 1"
fi

section "dev-tunnel: down"

# 7) down closes its own master only; a new connection has no temporary
#    port.
dt add 4321
dt down
if [[ "$rc" -eq 0 ]] && grep -Fq "closed the dev-tunnel connection to mini" <<<"$out" \
  && grep -Fq -- "-S $ctl -o ControlMaster=no -O exit mini" "$fake/calls" \
  && [[ ! -e "$ctl" && ! -e "$state/forwards" && ! -e "$fake/master" ]]; then
  pass "down asks its own master to exit and removes its state"
else
  failed "down must close the dedicated master and remove the state"
fi
dt down
if [[ "$rc" -eq 0 ]] && grep -Fxq "not connected" <<<"$out"; then
  pass "down when not connected says so (exit 0)"
else
  failed "down when not connected must say not connected with exit 0"
fi
dt up
dt status
if [[ "$rc" -eq 0 ]] && ! grep -Fq "4321" <<<"$out" && [[ "$(fwd_lines 4321)" -eq 0 ]]; then
  pass "a temporary port is not carried into the next connection"
else
  failed "after down and up, 4321 must not be forwarded"
fi
dt add 4321
dt status
if grep -Eq '^  4321  temporary ' <<<"$out"; then
  pass "add works again on the new connection"
else
  failed "add after a new up must forward the port"
fi

section "dev-tunnel: failures"

# 8) A port in use here: reported with its cause; the other ports go on;
#    the half that was bound is cancelled.
fresh
printf '127.0.0.1:3001\n[::1]:5173\n' >"$fake/busy"
dt up
if [[ "$rc" -eq 1 ]] && grep -Fq "3001  fixed      NOT forwarded" <<<"$out" \
  && grep -Fq "port 3001 is in use here on 127.0.0.1" <<<"$out" \
  && grep -Fq "port 5173 is in use here on ::1" <<<"$out" \
  && grep -Fq "lsof -nP -iTCP:3001 -sTCP:LISTEN" <<<"$out" \
  && [[ "$(fwd_lines 3000)" -eq 2 && "$(fwd_lines 3001)" -eq 0 && "$(fwd_lines 5173)" -eq 0 ]]; then
  pass "a port in use is NOT forwarded (exit 1), with its cause, and no half of it is left bound"
else
  out="$out"$'\n'"$(cat "$fake/forwards")"
  failed "a port in use must fail with its cause, the other ports forwarded, no half left"
fi
dt status
if grep -Eq '^  3001  fixed +not forwarded +-$' <<<"$out" && grep -Eq '^  3000  fixed +forwarded ' <<<"$out"; then
  pass "status shows the fixed port that could not be forwarded"
else
  failed "status must show 3001 as not forwarded"
fi
rm -f "$fake/busy"

# 9) The master is gone (killed, network lost): status says the connection
#    ended, add refuses, and up replaces the stale socket with a new master.
rm -f "$fake/master"
dt status
if [[ "$rc" -eq 1 ]] && grep -Fq "connection: down (the connection ended" <<<"$out"; then
  pass "status reports a connection that ended (exit 1)"
else
  failed "status must report a connection that ended with exit 1"
fi
dt add 4321
if [[ "$rc" -eq 1 ]] && grep -Fq "not connected: run dev-tunnel up first" <<<"$out"; then
  pass "add on a connection that ended asks for up (exit 1)"
else
  failed "add without a connection must fail with exit 1"
fi
dt up
if [[ "$rc" -eq 0 ]] && [[ "$(masters_started)" -eq 2 ]] && [[ ! -e "$fake/uncontrolled" ]] \
  && grep -Fq "connected to mini (master pid 4002)" <<<"$out"; then
  pass "up after a lost connection removes the stale socket and starts a controlled master"
else
  failed "up must remove a stale socket before it starts a master"
fi

# 10) A connect that fails, and a master whose socket does not answer.
fresh
: >"$fake/connect_fail"
dt up
if [[ "$rc" -eq 1 ]] && grep -Fq "could not connect to mini" <<<"$out" \
  && grep -Fq "Could not resolve hostname mini" <<<"$out" && [[ ! -e "$state/forwards" ]] \
  && [[ "$(grep -c -- '-O forward' "$fake/calls")" -eq 0 ]]; then
  pass "a failed connect is reported with ssh's message (exit 1) and forwards nothing"
else
  failed "a failed connect must fail with exit 1 and forward nothing"
fi
fresh
: >"$fake/no_socket_answer"
dt up
if [[ "$rc" -eq 1 ]] && grep -Fq "its control socket does not answer" <<<"$out"; then
  pass "a master whose control socket does not answer is a failure"
else
  failed "a master whose control socket does not answer must fail with exit 1"
fi

# 11) A state file of another form is ignored, not trusted.
fresh
dt up
printf 'garbage\n' >"$state/forwards"
dt status
if grep -Fq "ignoring $state/forwards" <<<"$out" && grep -Eq '^  3000  fixed +not forwarded' <<<"$out"; then
  pass "a state file of another form is ignored"
else
  failed "a state file of another form must be ignored"
fi

section "dev-tunnel: policy, lock, paths, usage"

# 12) allowNetworkTunnels=false: up and add connect nothing; status and down
#     still work.
fresh
dt_bin="$dt_off"
dt up
up_rc="$rc"
up_out="$out"
dt add 4321
if [[ "$up_rc" -eq 1 && "$rc" -eq 1 ]] && grep -Fq "allowNetworkTunnels is false" <<<"$up_out" \
  && grep -Fq "allowNetworkTunnels is false" <<<"$out" && [[ "$(masters_started)" -eq 0 ]]; then
  pass "allowNetworkTunnels=false: up and add refuse and start no connection"
else
  out="$up_out"$'\n'"$out"
  failed "allowNetworkTunnels=false must refuse up and add without starting ssh"
fi
dt down
if [[ "$rc" -eq 0 ]]; then
  pass "allowNetworkTunnels=false: down still works"
else
  failed "allowNetworkTunnels=false must not stop down"
fi
dt_bin="$dt_on"

# 13) The lock: a live holder stops the command; a dead one is taken over.
fresh
mkdir -p "$state"
chmod 700 "$state"
sleep 30 &
holder=$!
ln -s "$holder" "$state/lock"
dt up
if [[ "$rc" -eq 1 ]] && grep -Fq "another dev-tunnel (pid $holder) is running" <<<"$out" && [[ "$(masters_started)" -eq 0 ]]; then
  pass "a running dev-tunnel holds the lock"
else
  failed "a live lock must stop up"
fi
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
dt up
if [[ "$rc" -eq 0 ]] && [[ "$(masters_started)" -eq 1 ]] && [[ ! -e "$state/lock" && ! -L "$state/lock" ]]; then
  pass "a lock whose holder is gone is taken over and released"
else
  failed "a stale lock must be taken over, and the lock released at the end"
fi

# 14) A control socket path longer than a unix socket can hold.
fresh
long_home="$base/$(printf 'x%.0s' $(seq 1 60))"
mkdir -p "$long_home/.config/dotfiles"
cp "$cfg" "$long_home/.config/dotfiles/dev-tunnel.local"
out="$(HOME="$long_home" FAKE_SSH_DIR="$fake" FAKE_PY="$python3_bin" PATH="$fakebin:/usr/bin:/bin" "$dt_on" up 2>&1)" && rc=0 || rc=$?
if [[ "$rc" -eq 1 ]] && grep -Fq "the control socket path is too long" <<<"$out" && [[ -z "$(calls)" ]]; then
  pass "a control socket path that is too long is refused before ssh runs"
else
  failed "a control socket path over the limit must be refused"
fi

# 15) Usage.
dt
usage_rc="$rc"
dt up extra
extra_rc="$rc"
dt bogus
bogus_rc="$rc"
dt help
if [[ "$usage_rc" -eq 2 && "$extra_rc" -eq 2 && "$bogus_rc" -eq 2 && "$rc" -eq 0 ]] && grep -Fq "usage: dev-tunnel" <<<"$out"; then
  pass "usage: no command, an extra argument and an unknown command exit 2; help exits 0"
else
  failed "usage exits must be 2 for errors and 0 for help"
fi

if [[ "$status" -eq 0 ]]; then
  ok "dev-tunnel tests passed"
fi
exit "$status"
