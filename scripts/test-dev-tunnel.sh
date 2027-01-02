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
# connect as failures, (8) connect nothing when allowNetworkTunnels is
# false, also on a connection made before, (9) never hand the lock's
# descriptor to an ssh, (10) refuse add when the configuration's host
# changed while connected, (11) show the connection from status when the
# configuration has an error (or why it cannot be checked), then that
# error, exit 2, and (12) not read a state directory that cannot be checked
# as no connection.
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
on_suite_exit cleanup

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
#    its own at the path stays byte-identical. The personal render runs with
#    a home of its own (.chezmoi.homeDir follows HOME), so 2) can look for
#    it in the command.
personal_root="$base/personal"
render_home="$base/render-home"
if ! HOME="$render_home" render_profile_into "$DOTFILES_ROOT" "$personal_root" personal; then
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
if ! grep -Fq "$render_home" "$dt_on" && ! grep -Fq "$personal_root" "$dt_on" && ! grep -Fq '{{' "$dt_on"; then
  pass "the rendered command holds neither the render's home nor its destination, and no template left over"
else
  failed "the rendered command holds the render's home path, its destination or template text"
fi
# The CI step that runs shellcheck cannot read a template, so the rendered
# command is checked here (#818). The Linux runner has shellcheck; there it
# must not be skipped.
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S warning "$dt_on" >&2; then
    pass "shellcheck has no warning about the rendered command"
  else
    failed "shellcheck warns about the rendered command (above)"
  fi
elif [[ "${CI:-}" == true && "$(uname -s)" == Linux ]]; then
  failed "shellcheck not found on the Linux CI runner: the rendered command must be checked there"
else
  item "shellcheck not installed here; the rendered command is not checked with it"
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
# Flags in the same directory: connect_fail, probe_fail (a remote command
# fails), check_bad_interp (this ssh cannot even start: "bad interpreter:
# No such file or directory"), check_other_255 (ssh exits 255 with a "No
# such file or directory" about another file), no_socket_answer (the master's
# socket is made but never answers), check_garbage (-O check fails with an
# unknown message), exit_keeps_socket (-O exit answers but the socket
# stays), cancel_refuse (binds whose cancel is refused, "127.0.0.1:PORT" or
# "[::1]:PORT"), busy (binds in use, same form), apps (ports that answer on
# the remote, for the fake nc), forward_dies (binds whose forward is set up
# but whose ssh ends before the answer, exit 143, no output), cancel_odd
# (binds whose cancel prints an unknown answer and exits 0), cancel_half
# (binds whose cancel prints only the first line of the "not forwarded"
# answer and exits 0, removing nothing), busy_half (binds whose forward
# fails with only the first line of the measured refusal, exit 255).
# fd9 lists every run that found descriptor 9 (dev-tunnel's lock) open: a
# master that kept it would hold the lock for as long as it runs.
set -u
f="$FAKE_SSH_DIR"
printf '%s\n' "$*" >>"$f/calls"
if { true >&9; } 2>/dev/null; then
  printf '%s\n' "$*" >>"$f/fd9"
fi
ctl="" op="" master=0 specs=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -S) ctl="$2"; shift 2 ;;
    -O) op="$2"; shift 2 ;;
    -L) specs+=("$2"); shift 2 ;;
    -o | -F | -p | -l | -i) shift 2 ;;
    -M) master=1; shift ;;
    -f | -N | -T | -n) shift ;;
    -*) printf 'fake ssh: unexpected option %s\n' "$1" >&2; exit 254 ;;
    *) break ;;
  esac
done
host="${1-}"
shift || true
alive() {
  [[ -f "$f/master" && -S "$ctl" ]]
}
dead_socket() {
  printf 'Control socket connect(%s): %s\r\n' "$ctl" "$1" >&2
  exit 255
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
if [[ -f "$f/check_other_255" ]]; then
  printf 'Warning: Identity file /nonexistent/key not accessible: No such file or directory.\r\n' >&2
  exit 255
fi
if [[ -f "$f/check_bad_interp" ]]; then
  printf '%s: /nonexistent/interpreter: bad interpreter: No such file or directory\n' "$0" >&2
  exit 126
fi
[[ -e "$ctl" ]] || dead_socket "No such file or directory"
if [[ -f "$f/check_garbage" ]]; then
  printf 'command-line line 0: garbage\r\n' >&2
  exit 255
fi
alive || dead_socket "Connection refused"
case "$op" in
  check)
    printf 'Master running (pid=%s)\r\n' "$(cat "$f/master")" >&2
    exit 0
    ;;
  forward)
    for spec in "${specs[@]}"; do
      if grep -Fxq "${spec%%:localhost:*}" "$f/busy_half" 2>/dev/null; then
        printf 'mux_client_forward: forwarding request failed: Port forwarding failed\r\n' >&2
        exit 255
      fi
      if grep -Fxq "${spec%%:localhost:*}" "$f/busy" 2>/dev/null; then
        printf 'mux_client_forward: forwarding request failed: Port forwarding failed\r\n' >&2
        printf 'muxclient: master forward request failed\r\n' >&2
        exit 255
      fi
      grep -Fxq "$spec" "$f/forwards" || printf '%s\n' "$spec" >>"$f/forwards"
      grep -Fxq "${spec%%:localhost:*}" "$f/forward_dies" 2>/dev/null && exit 143
    done
    exit 0
    ;;
  cancel)
    for spec in "${specs[@]}"; do
      if grep -Fxq "${spec%%:localhost:*}" "$f/cancel_odd" 2>/dev/null; then
        printf 'Unable to cancel\r\n' >&2
      elif grep -Fxq "${spec%%:localhost:*}" "$f/cancel_half" 2>/dev/null; then
        printf 'mux_client_forward: forwarding request failed: port not forwarded\r\n' >&2
      elif grep -Fxq "${spec%%:localhost:*}" "$f/cancel_refuse" 2>/dev/null; then
        printf 'mux_client_forward: forwarding request failed: Unable to cancel\r\n' >&2
        printf 'muxclient: master cancel forward request failed\r\n' >&2
      elif grep -Fxq "$spec" "$f/forwards"; then
        grep -Fxv "$spec" "$f/forwards" >"$f/forwards.new" || true
        /bin/mv "$f/forwards.new" "$f/forwards"
      else
        printf 'mux_client_forward: forwarding request failed: port not forwarded\r\n' >&2
        printf 'muxclient: master cancel forward request failed\r\n' >&2
      fi
    done
    exit 0
    ;;
  exit)
    rm -f "$f/master" "$f/forwards"
    [[ -f "$f/exit_keeps_socket" ]] || rm -f "$ctl"
    printf 'Exit request sent.\r\n' >&2
    exit 0
    ;;
  "")
    # A remote command through the master (dev-tunnel status's check): run
    # by a shell as the remote end would, with the fake nc first on PATH.
    [[ -f "$f/probe_fail" ]] && exit 255
    PATH="$FAKE_NC_DIR:/usr/bin:/bin" /bin/sh -c "$1"
    exit
    ;;
esac
printf 'fake ssh: unexpected -O %s\n' "$op" >&2
exit 254
EOF
chmod +x "$fakebin/ssh"
ncbin="$base/ncbin"
mkdir -p "$ncbin"
cat >"$ncbin/nc" <<'EOF'
#!/bin/sh
# The fake nc on the "remote": only nc -z localhost PORT is expected; a port
# listed in FAKE_SSH_DIR/apps answers.
printf '%s\n' "$*" >>"$FAKE_SSH_DIR/nc-calls"
[ "$#" -eq 3 ] && [ "$1" = -z ] && [ "$2" = localhost ] || exit 9
grep -Fxq "$3" "$FAKE_SSH_DIR/apps" 2>/dev/null
EOF
chmod +x "$ncbin/nc"
# The fake mv on dev-tunnel's PATH: /bin/mv, except that with
# FAKE_SSH_DIR/mv_fail_at holding N, its Nth run fails (the state's rename).
cat >"$fakebin/mv" <<'EOF'
#!/bin/sh
f="$FAKE_SSH_DIR"
if [ -f "$f/mv_fail_at" ]; then
  n=$(($(cat "$f/mv_count" 2>/dev/null || echo 0) + 1))
  printf '%s\n' "$n" >"$f/mv_count"
  if [ "$n" -eq "$(cat "$f/mv_fail_at")" ]; then
    printf 'mv: fake failure\n' >&2
    exit 1
  fi
fi
exec /bin/mv "$@"
EOF
chmod +x "$fakebin/mv"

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
  out="$(HOME="$dt_home" FAKE_SSH_DIR="$fake" FAKE_PY="$python3_bin" FAKE_NC_DIR="$ncbin" PATH="$fakebin:/usr/bin:/bin" "$dt_bin" "$@" 2>&1)" && rc=0 || rc=$?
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
# Only the master reads the SSH configuration; every other run has -F none
# (no LocalForward of the configuration rides along) and ProxyCommand=false
# (no connection of its own if the socket is gone).
ctl_prefix="-F none -S $ctl -o ControlMaster=no -o ProxyCommand=false "
if ! grep -Fq -- "-F none" <<<"$master_line" \
  && ! grep -v '^-f -N -M ' "$fake/calls" | grep -Fv -- "$ctl_prefix" >/dev/null \
  && ! grep -v '^-f -N -M ' "$fake/calls" | grep -v ' dev-tunnel$' >/dev/null; then
  pass "every run but the master's has -F none and ProxyCommand=false and names no host"
else
  out="$(calls)"
  failed "every run but the master's must have -F none, ProxyCommand=false and the fixed destination"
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
  && [[ "$(grep -c -- ' -O forward ' "$fake/calls")" -eq 6 ]]; then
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
  && grep -Eq '^  3001  fixed +forwarded +not responding$' <<<"$out" \
  && [[ "$(cat "$fake/nc-calls")" == $'-z localhost 3000\n-z localhost 3001\n-z localhost 5173' ]] \
  && grep -Fq -- "${ctl_prefix}-o BatchMode=yes -T dev-tunnel sh -c " "$fake/calls"; then
  pass "status shows each port's forward and whether the app answers on the remote (nc -z localhost there, through the master)"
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
  && grep -Fxq -- "${ctl_prefix}-O exit dev-tunnel" "$fake/calls" \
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
# The lock's descriptor reaches no ssh: masters started, forwards, cancels,
# the exit and the remote check all ran since 4) without fd 9. The fake
# notices it when it is there (a run of its own with fd 9 open).
fd9_probe="$base/fd9-probe"
mkdir -p "$fd9_probe"
FAKE_SSH_DIR="$fd9_probe" "$fakebin/ssh" -O check dev-tunnel 9>>"$fd9_probe/lock" 2>/dev/null || true
if [[ ! -e "$fake/fd9" && -s "$fd9_probe/fd9" ]] && [[ "$(masters_started)" -eq 2 ]] \
  && grep -Fq -- " -O cancel " "$fake/calls" && grep -Fq -- " -O exit " "$fake/calls" \
  && grep -Fq -- "-o BatchMode=yes -T dev-tunnel sh -c " "$fake/calls"; then
  pass "no ssh run (master, forward, cancel, exit, remote check) inherits the lock's descriptor"
else
  out="$(cat "$fake/fd9" 2>/dev/null || true)"
  failed "every ssh must run with the lock's descriptor (fd 9) closed"
fi

section "dev-tunnel: failures"

# 8) A port in use here: reported with its cause; the other ports go on;
#    the half that was bound is cancelled.
fresh
printf '127.0.0.1:3001\n[::1]:5173\n' >"$fake/busy"
dt up
if [[ "$rc" -eq 1 ]] && grep -Fq "3001  fixed      NOT forwarded" <<<"$out" \
  && grep -Fq "could not listen on port 3001 here on 127.0.0.1 (in use, or not allowed)" <<<"$out" \
  && grep -Fq "could not listen on port 5173 here on ::1" <<<"$out" \
  && grep -Fq "lsof -nP -iTCP:3001 -sTCP:LISTEN" <<<"$out" \
  && [[ "$(fwd_lines 3000)" -eq 2 && "$(fwd_lines 3001)" -eq 0 && "$(fwd_lines 5173)" -eq 0 ]]; then
  pass "a port in use is NOT forwarded (exit 1), with its cause, and no half of it is left bound"
else
  out="$out"$'\n'"$(cat "$fake/forwards")"
  failed "a port in use must fail with its cause, the other ports forwarded, no half left"
fi
dt status
if [[ "$rc" -eq 0 ]] && grep -Eq '^  3001  fixed +not forwarded +-$' <<<"$out" && grep -Eq '^  3000  fixed +forwarded ' <<<"$out"; then
  pass "status shows the fixed port that could not be forwarded, and exits 0 (it could show the connection)"
else
  failed "status must show 3001 as not forwarded, with exit 0"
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
if [[ "$rc" -eq 1 ]] && [[ "$(grep -c "ignoring $state/forwards" <<<"$out")" -eq 1 ]] \
  && grep -Fq "but its state is missing or from another connection" <<<"$out"; then
  pass "a state file of another form is ignored, and status says the connection's state is not known"
else
  failed "a state file of another form must be ignored (reported once) and status must say the state is not known"
fi

# 12) The state is another master's (its pid differs): up and add refuse
#     (the host and forwards of this master are not known), down still
#     closes it.
fresh
dt up
sed -e 's/^master .*/master 9999/' -e 's/^host .*/host elsewhere/' "$state/forwards" >"$base/other-state"
cp "$base/other-state" "$state/forwards"
dt up
up_rc="$rc"
up_out="$out"
dt add 4321
add_rc="$rc"
add_out="$out"
dt remove 3000
remove_rc="$rc"
remove_out="$out"
forwards_before_down="$(grep -c -- ' -O forward ' "$fake/calls")"
cancels_before_down="$(grep -c -- ' -O cancel ' "$fake/calls" || true)"
dt down
if [[ "$up_rc" -eq 1 && "$add_rc" -eq 1 && "$remove_rc" -eq 1 && "$rc" -eq 0 ]] \
  && grep -Fq "state is missing or from another connection; run dev-tunnel down, then dev-tunnel up" <<<"$up_out" \
  && grep -Fq "state is missing or from another connection" <<<"$add_out" \
  && grep -Fq "state is missing or from another connection" <<<"$remove_out" \
  && grep -Fq "closed the dev-tunnel connection to an unrecorded host" <<<"$out" \
  && [[ "$forwards_before_down" -eq 6 && "$cancels_before_down" -eq 0 && "$(masters_started)" -eq 1 && ! -e "$ctl" ]]; then
  pass "a state of another master stops up, add and remove (no forward or cancel is sent); down closes the connection and names no recorded host"
else
  out="$up_out"$'\n'"$add_out"$'\n'"$out"
  failed "a state of another master must stop up and add, and down must still close it"
fi

# 12b) The configuration's host changed while connected (the master and its
#      pid are the same): add, like up, refuses with the same advice and
#      sends no forward, so nothing of the Mac recorded shows up here; the
#      state stays as it was.
cp "$cfg" "$base/cfg.saved"
fresh
dt up
sed -e 's/^host .*/host other/' "$base/cfg.saved" >"$cfg"
cp "$state/forwards" "$base/state.before"
forwards_before="$(grep -c -- ' -O forward ' "$fake/calls")"
dt add 4321
add_rc="$rc"
add_out="$out"
dt up
if [[ "$add_rc" -eq 1 && "$rc" -eq 1 ]] \
  && grep -Fq "connected to mini, not other of the configuration: run dev-tunnel down, then dev-tunnel up" <<<"$add_out" \
  && grep -Fq "connected to mini, not other of the configuration: run dev-tunnel down, then dev-tunnel up" <<<"$out" \
  && [[ "$(grep -c -- ' -O forward ' "$fake/calls")" -eq "$forwards_before" && "$(fwd_lines 4321)" -eq 0 ]] \
  && cmp -s "$base/state.before" "$state/forwards"; then
  pass "add on a connection to another host than the configured one refuses (exit 1), like up, and sends no forward"
else
  out="$add_out"$'\n'"$out"
  failed "add must refuse when the configuration's host is not the one connected, before any forward"
fi
cp "$base/cfg.saved" "$cfg"

# 12c) status with an error in the configuration: the file is read once, so
#      the error names the right line, the one up reports, once and last;
#      no half-read value is used (no fixed port shown as no longer listed,
#      6000, a valid port before the error that is not forwarded, never
#      shown as a fixed port not forwarded, the kind of a pending port
#      unknown); the connection is still shown, and status exits 2 whether
#      connected or not.
fresh
dt up
printf 'pending 4500\n' >>"$state/forwards"
printf '# dev-tunnel\n\nhost mini\nports\t3000 3001 6000 70000\n  ports 5173\n' >"$cfg"
want_err="dev-tunnel: $cfg line 4: not a port (1-65535): 70000"
dt status
status_rc="$rc"
status_out="$out"
dt up
up_err="$out"
if [[ "$status_rc" -eq 2 && "$rc" -eq 2 && "$up_err" == "$want_err" ]] \
  && [[ "$(grep -cFx "$want_err" <<<"$status_out")" -eq 1 && "$(tail -n 1 <<<"$status_out")" == "$want_err" ]] \
  && grep -Fq "connection: up (master pid 4001)" <<<"$status_out" \
  && grep -Eq '^  3000  fixed +forwarded ' <<<"$status_out" \
  && grep -Eq '^  5173  fixed +forwarded ' <<<"$status_out" \
  && grep -Eq '^  4500  unknown +pending +-$' <<<"$status_out" \
  && ! grep -Eq '^  6000 ' <<<"$status_out" \
  && ! grep -Fq 'fixed*' <<<"$status_out" && ! grep -Fq "no longer in" <<<"$status_out" \
  && grep -Fq "the configuration could not be read (its error follows)" <<<"$status_out"; then
  pass "status on a connection with an error in the configuration: the connection as recorded, nothing compared with half a file, the right line last, exit 2"
else
  out="$status_out"
  failed "status with a broken configuration must show the connection, use nothing of the file, name the right line and exit 2"
fi
dt down
dt status
if [[ "$rc" -eq 2 ]] && grep -Fq "connection: down. Fix the configuration (its error follows), then run  dev-tunnel up" <<<"$out" \
  && [[ "$(tail -n 1 <<<"$out")" == "$want_err" ]] && ! grep -Fq "host is given twice" <<<"$out" \
  && ! grep -Eq '^  [0-9]+ ' <<<"$out"; then
  pass "status after down with an error in the configuration names the right line and lists no port of the file (exit 2)"
else
  failed "status after down with a broken configuration must name the right line and exit 2"
fi
fresh
printf 'host mini\nports 3000 70000\n' >"$cfg"
dt status
no_state_rc="$rc"
no_state_out="$out"
printf 'ports 3000\nhost mini\nports 70000\n' >"$cfg"
dt status
if [[ "$no_state_rc" -eq 2 && "$rc" -eq 2 ]] \
  && [[ "$(tail -n 1 <<<"$no_state_out")" == "dev-tunnel: $cfg line 2: not a port (1-65535): 70000" ]] \
  && [[ "$(tail -n 1 <<<"$out")" == "dev-tunnel: $cfg line 3: not a port (1-65535): 70000" ]] \
  && grep -Fq "host: unknown" <<<"$out" && grep -Fq "connection: down. Fix the configuration" <<<"$out" \
  && ! grep -Eq "given twice|listed twice" <<<"$no_state_out$out" \
  && ! grep -Eq '^  [0-9]+ ' <<<"$no_state_out"$'\n'"$out" && [[ -z "$(calls)" ]]; then
  pass "status with no state and an error in the configuration names the line up would (exit 2), lists no port of the file and runs no ssh"
else
  out="$no_state_out"$'\n'"$out"
  failed "status with no state and a broken configuration must name the right line and exit 2"
fi
fresh
cp "$base/cfg.saved" "$cfg"
dt up
printf 'pending 4500\n' >>"$state/forwards"
dt status
if [[ "$rc" -eq 0 ]] && grep -Eq '^  4500  temporary +pending +-$' <<<"$out" \
  && ! grep -Fq "could not be read" <<<"$out"; then
  pass "with the configuration read, a pending port not in it is shown as temporary"
else
  failed "a pending port not in a configuration that was read must be shown as temporary"
fi

# 13) A check that fails for another reason than "no master" removes nothing:
#     the master may be alive.
fresh
dt up
: >"$fake/check_garbage"
dt up
up_rc="$rc"
up_out="$out"
dt down
down_rc="$rc"
down_out="$out"
dt status
if [[ "$up_rc" -eq 1 && "$down_rc" -eq 1 && "$rc" -eq 1 ]] \
  && grep -Fq "could not check the dev-tunnel connection: ssh -O check failed" <<<"$up_out" \
  && grep -Fq "could not check the dev-tunnel connection" <<<"$down_out" \
  && grep -Fq "connection: unknown (ssh -O check failed" <<<"$out" \
  && [[ -S "$ctl" && -e "$state/forwards" && "$(masters_started)" -eq 1 ]]; then
  pass "a check that fails for another reason removes neither the socket nor the state"
else
  out="$up_out"$'\n'"$down_out"$'\n'"$out"
  failed "an unknown check failure must leave the socket and the state"
fi
rm -f "$fake/check_garbage"
: >"$fake/check_bad_interp"
dt down
if [[ "$rc" -eq 1 ]] && grep -Fq "could not check the dev-tunnel connection: ssh -O check failed (exit 126)" <<<"$out" \
  && [[ -S "$ctl" && -e "$state/forwards" ]]; then
  pass "an ssh that cannot start (\"No such file or directory\" from the shell) is not read as no master"
else
  failed "an ssh that cannot start must not be read as no master"
fi
rm -f "$fake/check_bad_interp"
: >"$fake/check_other_255"
dt down
if [[ "$rc" -eq 1 ]] && grep -Fq "could not check the dev-tunnel connection: ssh -O check failed (exit 255)" <<<"$out" \
  && [[ -S "$ctl" && -e "$state/forwards" ]]; then
  pass "an exit 255 whose \"No such file or directory\" is about another file is not read as no master"
else
  failed "only a refused or missing connect to this socket may be read as no master"
fi
rm -f "$fake/check_other_255"
fresh
mkdir -p "$state"
chmod 700 "$state"
: >"$ctl"
dt up
if [[ "$rc" -eq 1 ]] && grep -Fq "$ctl is not a socket; remove it by hand" <<<"$out" && [[ -f "$ctl" && "$(masters_started)" -eq 0 ]]; then
  pass "a file at the socket's name that is not a socket is left alone, and nothing connects"
else
  failed "a non-socket file at the socket's name must be left alone"
fi
fresh
mkdir -p "$state/forwards"
chmod 700 "$state"
dt up
if [[ "$rc" -eq 1 ]] && grep -Fq "could not remove $state/forwards" <<<"$out" && [[ "$(masters_started)" -eq 0 ]]; then
  pass "a state that cannot be removed stops up before it connects"
else
  failed "a state that cannot be removed must stop up before it connects"
fi
rm -rf "$state/forwards"
fresh
dt up

# 14) down whose master answers but leaves its socket is not a success.
: >"$fake/exit_keeps_socket"
dt down
if [[ "$rc" -eq 1 ]] && grep -Fq "its control socket is still there" <<<"$out" && [[ -e "$state/forwards" ]]; then
  pass "down reports a socket that stayed after the exit request and keeps the state"
else
  failed "down must fail when the socket stays after the exit request"
fi
rm -f "$fake/exit_keeps_socket"

# 15) Pending: a half that could not be cancelled leaves the port pending,
#     never forwarded; remove clears it once the cancel goes through.
fresh
printf '[::1]:3001\n' >"$fake/busy"
printf '127.0.0.1:3001\n' >"$fake/cancel_refuse"
dt up
up_rc="$rc"
up_out="$out"
dt status
if [[ "$up_rc" -eq 1 && "$rc" -eq 0 ]] && grep -Fq "its 127.0.0.1 half could not be cancelled" <<<"$up_out" \
  && grep -Fq "run  dev-tunnel remove 3001" <<<"$up_out" && grep -Fxq "pending 3001" "$state/forwards" \
  && grep -Eq '^  3001  fixed +pending +-$' <<<"$out" && grep -Fq "pending: cut short" <<<"$out"; then
  pass "a forward whose first half could not be undone is pending, not forwarded"
else
  out="$up_out"$'\n'"$out"
  failed "a half left bound must leave the port pending"
fi
rm -f "$fake/busy"
dt remove 3001
if [[ "$rc" -eq 1 ]] && grep -Fq "it stays pending: run  dev-tunnel remove 3001  again" <<<"$out" && grep -Fxq "pending 3001" "$state/forwards"; then
  pass "remove whose cancel is refused keeps the port pending (exit 1)"
else
  failed "a refused cancel must keep the port pending"
fi
rm -f "$fake/cancel_refuse"
dt remove 3001
if [[ "$rc" -eq 0 ]] && ! grep -Fq " 3001" "$state/forwards" && [[ "$(fwd_lines 3001)" -eq 0 ]]; then
  pass "remove clears a pending port once the cancel goes through"
else
  failed "remove must clear a pending port"
fi
# A remove cut short after one half: the port stays pending, add forwards
# it again (the half still bound is accepted again), and remove then works.
dt add 4321
printf '[::1]:4321\n' >"$fake/cancel_refuse"
dt remove 4321
remove_rc="$rc"
dt status
status_out="$out"
printf '127.0.0.1:4321\n' >"$fake/busy"
dt add 4321
if [[ "$rc" -eq 1 ]] && grep -Fxq "pending 4321" "$state/forwards" && has_forward "[::1]:4321:localhost:4321"; then
  pass "a pending port whose forward fails again stays pending (a half of it is still bound)"
else
  failed "a pending port must stay pending when forwarding it again fails"
fi
rm -f "$fake/busy"
dt add 4321
if [[ "$remove_rc" -eq 1 ]] && grep -Eq '^  4321  temporary +pending ' <<<"$status_out" \
  && [[ "$rc" -eq 0 && "$(fwd_lines 4321)" -eq 2 ]] && grep -Fxq "temp 4321" "$state/forwards"; then
  pass "a port left pending by a partial remove is forwarded again by add"
else
  out="$status_out"$'\n'"$out"
  failed "add must forward a pending port again"
fi
rm -f "$fake/cancel_refuse"
# A cancel whose answer is unknown (exit 0, no measured text) keeps it pending.
printf '[::1]:4321\n' >"$fake/cancel_odd"
dt remove 4321
if [[ "$rc" -eq 1 ]] && grep -Fq "it stays pending" <<<"$out" && grep -Fxq "pending 4321" "$state/forwards"; then
  pass "a cancel with an unknown answer (exit 0) keeps the port pending"
else
  failed "a cancel with an unknown answer must keep the port pending"
fi
rm -f "$fake/cancel_odd"
# Only one of the two lines of the "not forwarded" answer is another answer.
printf '[::1]:4321\n' >"$fake/cancel_half"
dt remove 4321
if [[ "$rc" -eq 1 ]] && grep -Fxq "pending 4321" "$state/forwards"; then
  pass "a cancel answering with one of the two measured lines keeps the port pending"
else
  failed "a cancel answering with part of the measured answer must keep the port pending"
fi
rm -f "$fake/cancel_half"
dt remove 4321
# A first forward whose ssh ends before the answer: its result is unknown, so
# the half is cancelled; when that cancel is confirmed nothing is left and
# nothing is recorded, else the port stays pending.
printf '127.0.0.1:4400\n' >"$fake/forward_dies"
dt add 4400
if [[ "$rc" -eq 1 ]] && grep -Fq "ssh did not confirm the forward of 4400 on 127.0.0.1 (exit 143)" <<<"$out" \
  && [[ "$(fwd_lines 4400)" -eq 0 ]] && ! grep -Fq " 4400" "$state/forwards"; then
  pass "a forward with an unknown result is cancelled, and nothing is recorded once the cancel is confirmed"
else
  failed "a forward with an unknown result must be cancelled before it is dropped"
fi
printf '127.0.0.1:4400\n' >"$fake/cancel_refuse"
dt add 4400
if [[ "$rc" -eq 1 ]] && grep -Fq "its 127.0.0.1 half could not be cancelled" <<<"$out" && grep -Fq "may still listen" <<<"$out" \
  && grep -Fxq "pending 4400" "$state/forwards" && has_forward "127.0.0.1:4400:localhost:4400"; then
  pass "a forward with an unknown result whose cancel is not confirmed stays pending"
else
  failed "a forward with an unknown result must stay pending when its cancel is not confirmed"
fi
rm -f "$fake/forward_dies" "$fake/cancel_refuse"
dt remove 4400
# A refusal with only one of the two measured lines is not taken as a
# refusal: the half is cancelled as one whose result is unknown.
printf '127.0.0.1:4402\n' >"$fake/busy_half"
dt add 4402
if [[ "$rc" -eq 1 ]] && grep -Fq "ssh did not confirm the forward of 4402 on 127.0.0.1 (exit 255)" <<<"$out" \
  && grep -Fxq -- "${ctl_prefix}-O cancel -L 127.0.0.1:4402:localhost:4402 dev-tunnel" "$fake/calls" \
  && ! grep -Fq " 4402" "$state/forwards"; then
  pass "a refusal with part of the measured answer is handled as an unknown result (cancelled, then dropped)"
else
  failed "a refusal with part of the measured answer must be handled as an unknown result"
fi
rm -f "$fake/busy_half"
# The same on the ::1 half: both halves may be there, so both are cancelled;
# when one cancel is refused, the port stays pending.
printf '[::1]:4401\n' >"$fake/forward_dies"
dt add 4401
if [[ "$rc" -eq 1 ]] && grep -Fq "ssh did not confirm the forward of 4401 on ::1 (exit 143)" <<<"$out" \
  && [[ "$(fwd_lines 4401)" -eq 0 ]] && ! grep -Fq " 4401" "$state/forwards"; then
  pass "a ::1 forward with an unknown result cancels both halves, and nothing is recorded"
else
  failed "a ::1 forward with an unknown result must cancel both halves"
fi
printf '[::1]:4401\n' >"$fake/cancel_refuse"
dt add 4401
if [[ "$rc" -eq 1 ]] && grep -Fq "its ::1 half could not be cancelled" <<<"$out" \
  && grep -Fxq "pending 4401" "$state/forwards" && has_forward "[::1]:4401:localhost:4401" \
  && ! has_forward "127.0.0.1:4401:localhost:4401"; then
  pass "a ::1 forward with an unknown result whose cancel is refused stays pending"
else
  failed "a ::1 forward with an unknown result must stay pending when its cancel is refused"
fi
rm -f "$fake/forward_dies" "$fake/cancel_refuse"
dt remove 4401
# The state cannot be written after a forward went through: the port is
# shown as forwarded but not recorded, it stays pending, and the ports after
# it are not touched.
rm -f "$fake/mv_count"
printf '2\n' >"$fake/mv_fail_at"
dt add 4500 4501
if [[ "$rc" -eq 1 ]] && grep -Fq "4500  temporary  forwarded, but NOT recorded" <<<"$out" && grep -Fq "stopping here" <<<"$out" \
  && grep -Fxq "pending 4500" "$state/forwards" && [[ "$(fwd_lines 4500)" -eq 2 && "$(fwd_lines 4501)" -eq 0 ]]; then
  pass "a state that cannot be written after a forward: shown as not recorded, kept pending, and the next port is not touched"
else
  failed "a state write failure after a forward must be shown, keep the port pending and stop"
fi
rm -f "$fake/mv_fail_at" "$fake/mv_count"

# 16) Symlinks in the state directory are not followed.
fresh
dt up
"$python3_bin" -I -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$base/other.sock"
mv "$ctl" "$base/ctl.real"
ln -s "$base/other.sock" "$ctl"
dt status
status_rc="$rc"
status_out="$out"
dt down
if [[ "$status_rc" -eq 1 && "$rc" -eq 1 ]] && grep -Fq "is a symlink, not dev-tunnel's socket" <<<"$status_out" \
  && ! grep -Fq -- "-O exit" "$fake/calls"; then
  pass "a symlinked control socket is not used: status says unknown and down sends no exit"
else
  out="$status_out"$'\n'"$out"
  failed "a symlinked control socket must not be used"
fi
rm -f "$ctl"
mv "$base/ctl.real" "$ctl"
cp "$state/forwards" "$base/forwards.real"
rm -f "$state/forwards"
ln -s "$base/forwards.real" "$state/forwards"
dt status
if grep -Fq "ignoring $state/forwards" <<<"$out"; then
  pass "a symlinked state file is ignored"
else
  failed "a symlinked state file must be ignored"
fi
fresh
mkdir -p "$base/elsewhere" "$dt_home/.local/state/dotfiles"
ln -s "$base/elsewhere" "$state"
dt up
if [[ "$rc" -eq 1 ]] && grep -Fq "must be a directory of this user, not a symlink" <<<"$out" && [[ "$(masters_started)" -eq 0 ]]; then
  pass "a symlinked state directory is refused before ssh connects"
else
  failed "a symlinked state directory must be refused"
fi
rm -f "$state"

# 16b) A state directory that cannot be checked (its parent cannot be
#      searched) may hold a connection: down does not call it "not
#      connected", status and remove give the reason, all exit 1 and no ssh
#      runs; with an error in the configuration too, status gives the
#      reason, then that error, exit 2. Absent for certain, down is still 0
#      and status says down.
state_parent="$dt_home/.local/state/dotfiles"
if [[ "$(id -u)" == 0 ]]; then
  ok "skipped (running as root): a state directory behind an unsearchable parent"
else
  fresh
  dt up
  calls_before="$(calls | wc -l | tr -d ' ')"
  want_err="dev-tunnel: could not tell whether a dev-tunnel connection is up: $state cannot be checked (Permission denied)"
  chmod 600 "$state_parent"
  dt down
  down_rc="$rc"
  down_out="$out"
  dt status
  status_rc="$rc"
  status_out="$out"
  dt remove 3000
  remove_rc="$rc"
  remove_out="$out"
  printf 'host mini\nports 3000 70000\n' >"$cfg"
  dt status
  both_rc="$rc"
  both_out="$out"
  cp "$base/cfg.saved" "$cfg"
  chmod 700 "$state_parent"
  if [[ "$down_rc" -eq 1 && "$status_rc" -eq 1 && "$remove_rc" -eq 1 ]] \
    && [[ "$down_out" == "$want_err" && "$status_out" == "$want_err" && "$remove_out" == "$want_err" ]] \
    && [[ "$(calls | wc -l | tr -d ' ')" -eq "$calls_before" && -f "$fake/master" && "$(fwd_lines 3000)" -eq 2 ]]; then
    pass "a state directory behind an unsearchable parent is not read as no connection: down, status and remove say why (exit 1) and run no ssh"
  else
    out="$down_out"$'\n'"$status_out"$'\n'"$remove_out"
    failed "a state directory that cannot be checked must not be read as absent"
  fi
  if [[ "$both_rc" -eq 2 && "$both_out" == "$want_err"$'\n'"dev-tunnel: $cfg line 2: not a port (1-65535): 70000" ]]; then
    pass "status with both a state directory that cannot be checked and an error in the configuration: the reason, then that error last (exit 2)"
  else
    out="$both_out"
    failed "status must give why the connection cannot be checked, then the configuration's error, and exit 2"
  fi
  dt down
  if [[ "$rc" -eq 0 ]] && grep -Fq "closed the dev-tunnel connection to mini" <<<"$out"; then
    pass "once the parent can be searched again, down closes the connection"
  else
    failed "down must close the connection once its state directory can be checked again"
  fi
fi
fresh
dt down
nothing_rc="$rc"
nothing_out="$out"
mkdir -p "$state_parent"
dt down
parent_rc="$rc"
parent_out="$out"
dt status
if [[ "$nothing_rc" -eq 0 && "$parent_rc" -eq 0 && "$rc" -eq 1 ]] \
  && [[ "$nothing_out" == "not connected" && "$parent_out" == "not connected" ]] \
  && grep -Fq "connection: down. Run  dev-tunnel up" <<<"$out" && [[ -z "$(calls)" ]]; then
  pass "a state directory absent for certain (no .local, or its parent there without it): down says not connected (exit 0), status says down"
else
  out="$nothing_out"$'\n'"$parent_out"$'\n'"$out"
  failed "an absent state directory must still read as not connected"
fi

section "dev-tunnel: policy, lock, paths, usage"

# 17) allowNetworkTunnels=false: up and add connect and forward nothing, also
#     on a connection made before the profile turned it off; status, remove
#     and down still work on that connection.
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
fresh
dt_bin="$dt_on"
dt up
dt add 4321
forwards_before="$(grep -c -- ' -O forward ' "$fake/calls")"
dt_bin="$dt_off"
dt up
up_rc="$rc"
up_out="$out"
dt add 5555
if [[ "$up_rc" -eq 1 && "$rc" -eq 1 ]] && grep -Fq "allowNetworkTunnels is false" <<<"$up_out" \
  && grep -Fq "allowNetworkTunnels is false" <<<"$out" && [[ "$(masters_started)" -eq 1 ]] \
  && [[ "$(grep -c -- ' -O forward ' "$fake/calls")" -eq "$forwards_before" && "$(fwd_lines 5555)" -eq 0 ]]; then
  pass "allowNetworkTunnels=false on a connection made before: up and add forward nothing more"
else
  out="$up_out"$'\n'"$out"
  failed "allowNetworkTunnels=false must stop up and add on an existing connection before any forward"
fi
dt status
status_rc="$rc"
status_out="$out"
dt remove 4321
remove_rc="$rc"
remove_out="$out"
# Counted before down, whose exit removes the fake master's forwards file.
removed_lines="$(fwd_lines 4321)"
kept_lines="$(fwd_lines 3000)"
dt down
if [[ "$status_rc" -eq 0 && "$remove_rc" -eq 0 && "$rc" -eq 0 ]] \
  && grep -Fq "connection: up (master pid 4001)" <<<"$status_out" \
  && grep -Eq '^  4321  temporary +forwarded ' <<<"$status_out" \
  && grep -Fq "4321  temporary  removed" <<<"$remove_out" \
  && [[ "$(grep -c -- ' -O cancel -L .*:4321:' "$fake/calls")" -eq 2 ]] \
  && [[ "$removed_lines" == 0 && "$kept_lines" == 2 ]] \
  && grep -Fq "closed the dev-tunnel connection to mini" <<<"$out" \
  && grep -Fxq -- "${ctl_prefix}-O exit dev-tunnel" "$fake/calls" && [[ ! -e "$ctl" && ! -e "$fake/master" ]]; then
  pass "allowNetworkTunnels=false on a connection made before: status shows it, remove cancels a port and down closes it"
else
  out="$status_out"$'\n'"$remove_out"$'\n'"$out"
  failed "allowNetworkTunnels=false must leave status, remove and down working on an existing connection"
fi
dt_bin="$dt_on"

# 18) The lock: an flock held by another process stops the command; once
#     that process is gone, the next run takes it, and it is free again when
#     the run ends.
fresh
mkdir -p "$state"
chmod 700 "$state"
perl -e 'use Fcntl qw(:flock); open(my $fh, ">>", $ARGV[0]) or die; flock($fh, LOCK_EX) or die; $| = 1; print "locked\n"; sleep 30' \
  "$state/lock" >"$base/holder.out" &
holder=$!
for _ in $(seq 1 100); do
  grep -Fxq locked "$base/holder.out" 2>/dev/null && break
  sleep 0.1
done
dt up
dt status
status_rc="$rc"
status_out="$out"
dt up
if [[ "$rc" -eq 1 && "$status_rc" -eq 1 ]] && grep -Fq "another dev-tunnel command is running" <<<"$out" \
  && grep -Fq "another dev-tunnel command is running" <<<"$status_out" && [[ "$(masters_started)" -eq 0 ]]; then
  pass "a running dev-tunnel (an flock on the lock) stops up and status"
else
  failed "a held lock must stop up"
fi
# With an error in the configuration as well: the reason, then that error
# last, exit 2.
printf 'host mini\nports 3000 70000\n' >"$cfg"
dt status
cp "$base/cfg.saved" "$cfg"
if [[ "$rc" -eq 2 ]] && [[ "$out" == "dev-tunnel: another dev-tunnel command is running; try again when it has finished"$'\n'"dev-tunnel: $cfg line 2: not a port (1-65535): 70000" ]]; then
  pass "status with both a held lock and an error in the configuration: the reason, then that error last (exit 2)"
else
  failed "status must give why it could not check (the lock), then the configuration's error, and exit 2"
fi
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
dt up
if [[ "$rc" -eq 0 ]] && [[ "$(masters_started)" -eq 1 ]] \
  && perl -e 'use Fcntl qw(:flock); open(my $fh, ">>", $ARGV[0]) or exit 2; flock($fh, LOCK_EX | LOCK_NB) or exit 1' "$state/lock"; then
  pass "the lock of a process that is gone is taken, and free again when the run ends"
else
  failed "the lock must be taken once its holder is gone, and released at the end"
fi
# A status in progress (a shared lock) lets another status run and stops up.
rm -f "$base/holder.out"
perl -e 'use Fcntl qw(:flock); open(my $fh, ">>", $ARGV[0]) or die; flock($fh, LOCK_SH) or die; $| = 1; print "locked\n"; sleep 30' \
  "$state/lock" >"$base/holder.out" &
holder=$!
for _ in $(seq 1 100); do
  grep -Fxq locked "$base/holder.out" 2>/dev/null && break
  sleep 0.1
done
dt status
status_rc="$rc"
dt add 4321
if [[ "$status_rc" -eq 0 && "$rc" -eq 1 ]] && grep -Fq "another dev-tunnel command is running" <<<"$out"; then
  pass "a status in progress lets another status run and stops a change"
else
  failed "a shared lock must let status run and stop a change"
fi
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true

# 19) A control socket path longer than a unix socket can hold, counted in
#     bytes: a home whose name is short in characters but long in UTF-8.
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
utf8_locale="$(locale -a 2>/dev/null | grep -i -m 1 -E '^(c|en_us)\.utf-?8$' || true)"
wide_home="$base/$(printf '\343\201\202%.0s' $(seq 1 15))"
mkdir -p "$wide_home/.config/dotfiles"
cp "$cfg" "$wide_home/.config/dotfiles/dev-tunnel.local"
out="$(LC_ALL="${utf8_locale:-C}" HOME="$wide_home" FAKE_SSH_DIR="$fake" FAKE_PY="$python3_bin" PATH="$fakebin:/usr/bin:/bin" "$dt_on" up 2>&1)" && rc=0 || rc=$?
if [[ "$rc" -eq 1 ]] && grep -Fq "the control socket path is too long" <<<"$out" && grep -Fq "bytes" <<<"$out" && [[ -z "$(calls)" ]]; then
  pass "the socket path limit counts bytes (a UTF-8 home within 86 characters is still refused)"
else
  failed "the socket path limit must count bytes, not characters"
fi

# 20) Usage.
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
suite_end "$status"
