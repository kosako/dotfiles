#!/usr/bin/env bash
set -euo pipefail

# Behaviour tests for the parts of dot_zshrc that must not leak out of the
# terminal the user types in (#745). The managed file is the rc of a real
# interactive zsh on a pseudo-terminal (`env -i`, a fixture HOME, a PATH of
# symlinks plus a fake eza and bat); lines are typed into it, and one of them
# sources the cases. The fake eza does what eza 0.23.5 does without a path and
# without a terminal on stdin: it reads stdin to the end and lists nothing.
# Given "." (the list after a cd), it records a stdin that is a terminal or
# holds a line.
# Contract under test:
#   - `command   # note` typed at the prompt runs without the note, also when
#     the note holds a quote, parentheses and a semicolon;
#   - ls and cat use eza / bat when stdin and stdout are the terminal, and the
#     originals when either is not (a redirect, a pipe, `$(ls)`);
#   - the two functions work on their own, as in the shell of Claude Code's
#     Bash tool, which gets a copy of them and has no terminal;
#   - a cd lists the directory; a cd in a subshell lists nothing, so the tar
#     copy pipe copies and `$(cd dir && pwd)` is the path alone;
#   - the list does not read the stdin of a `while read` loop that cds;
#   - sourced with ERR_RETURN set, the file is still read to the agent guards.
# The herdr pane name in a subshell is test-herdr-pane-name.sh's case.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

zsh_bin="$(command -v zsh || true)"
[[ -n "$zsh_bin" ]] || { fail "zsh is required for the interactive zshrc tests"; exit 1; }
python_bin="$(command -v python3 || true)"
[[ -n "$python_bin" ]] || { fail "python3 is required for the pseudo-terminal"; exit 1; }

status=0
fixture="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-zshrc-interactive.XXXXXX")"
on_suite_exit 'rm -rf "$fixture"'
# The path as a shell in it shows it (TMPDIR may end in a slash).
fixture="$(cd "$fixture" && pwd)"
work="$fixture/work"
out="$fixture/out"
mkdir -p "$fixture/bin" "$fixture/home" "$fixture/zdot" "$fixture/brew" "$out" "$work/src" "$work/dest" "$work/loop/one" "$work/loop/two"
printf 'alpha\n' > "$work/src/a"
printf 'beta\n' > "$work/src/b"
printf 'one\ntwo\n' > "$work/dirs.txt"
cp "$DOTFILES_ROOT/dot_zshrc" "$fixture/zdot/.zshrc"

for tool in ls cat tar touch mv; do
  tool_path="$(command -v "$tool" || true)"
  [[ -n "$tool_path" ]] || { fail "required tool not found: $tool"; exit 1; }
  ln -s "$tool_path" "$fixture/bin/$tool"
done
cat > "$fixture/bin/eza" <<'SH'
#!/bin/sh
printf 'eza %s\n' "$*" >> "$ZI_OUT/calls"
path=no
for arg in "$@"; do
  case "$arg" in -*) ;; .) path=here ;; *) path=yes ;; esac
done
if [ "$path" = here ] && { [ -t 0 ] || read -r line; }; then
  echo 'eza: stdin is not empty' >> "$ZI_OUT/calls"
fi
if [ "$path" = no ] && [ ! -t 0 ]; then
  cat > /dev/null
  exit 0
fi
echo EZA-LIST
SH
cat > "$fixture/bin/bat" <<'SH'
#!/bin/sh
printf 'bat %s\n' "$*" >> "$ZI_OUT/calls"
SH
chmod +x "$fixture/bin/eza" "$fixture/bin/bat"

# ~/.zshrc.local: a prompt the driver can wait for, and a function that
# records what it was given.
cat > "$fixture/home/.zshrc.local" <<'ZSH'
PS1='ZI-READY> '
zi_args() { print -r -- "$# $*" >> "$ZI_OUT/args" }
ZSH

cat > "$fixture/cases.zsh" <<'ZSH'
zi_mark() { print -r -- "-- $1" >> "$ZI_OUT/calls" }
cd -q "$ZI_WORK"
zi_mark terminal
ls
ls -l src
cat src/a
zi_mark not-a-terminal
ls src > "$ZI_OUT/ls-redirect"
ls </dev/null > "$ZI_OUT/ls-cwd"
ls -t src </dev/null > "$ZI_OUT/ls-t"
print -r -- "$?" > "$ZI_OUT/ls-t-rc"
print -r -- "$(ls src)" > "$ZI_OUT/ls-substitution"
cat < src/a > "$ZI_OUT/cat-redirect"
ls < dirs.txt
cat < src/a
cat src/a > "$ZI_OUT/cat-out"
zi_mark cd
cd src
cd -q ..
zi_mark subshell
print -r -- "$(cd src && pwd)" > "$ZI_OUT/pwd"
tar cf - -C src . | (cd dest && tar xf -)
print -r -- "$pipestatus" > "$ZI_OUT/tar-rc"
zi_mark loop
while read -r dir; do
  cd "$ZI_WORK/loop/$dir"
  print -r -- "$dir" >> "$ZI_OUT/loop"
done < dirs.txt
zi_mark end
typeset -f ls cat > "$ZI_OUT/functions.zsh"
ZSH

# Type each line once the prompt is back, then read until zsh has exited; 20 s
# at most (a note taken as an open quote never gives the prompt back). Fails
# unless zsh ended by itself with status 0.
cat > "$fixture/pty.py" <<'PY'
import os, pty, select, signal, sys, time
log, zsh, lines = sys.argv[1], sys.argv[2], sys.argv[3:]
pid, fd = pty.fork()
if pid == 0:
    os.execv(zsh, [zsh, "-d", "-i"])
buf, end, typed = b"", time.time() + 20, 0
while time.time() < end:
    if typed < len(lines) and buf.count(b"ZI-READY> ") > typed:
        os.write(fd, lines[typed].encode() + b"\n")
        typed += 1
    if not select.select([fd], [], [], 0.05)[0]:
        continue
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    buf += data
while time.time() < end:
    done, ended = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    time.sleep(0.05)
else:
    os.kill(pid, signal.SIGKILL)
    ended = os.waitpid(pid, 0)[1]
with open(log, "wb") as f:
    f.write(buf)
if ended != 0:
    sys.exit("zsh did not end by itself with status 0 (wait status %d)" % ended)
PY
env -i HOME="$fixture/home" PATH="$fixture/bin" ZDOTDIR="$fixture/zdot" HOMEBREW_PREFIX="$fixture/brew" TERM=dumb \
  ZI_OUT="$out" ZI_WORK="$work" ZI_CASES="$fixture/cases.zsh" \
  "$python_bin" -I "$fixture/pty.py" "$fixture/pty.log" "$zsh_bin" \
  'zi_args one   # keep it aside' \
  'source "$ZI_CASES"' \
  "zi_args two   # it's a note (exit 113): x; zi_args three" \
  'exit' < /dev/null || { fail "test failed: the zsh on the pseudo-terminal did not end normally"; status=1; }

read_out() { cat "$out/$1" 2>/dev/null || printf '<missing>'; }
# expect NAME WANT MESSAGE — out/NAME holds exactly WANT.
expect() {
  local got
  got="$(read_out "$1")"
  if [[ "$got" == "$2" ]]; then
    ok "test passed: $3"
  else
    printf 'got:\n%s\nwant:\n%s\n' "$got" "$2" >&2
    fail "test failed: $3"
    status=1
  fi
}

expect args $'1 one\n1 two' "a # note after a typed command is not passed as arguments (one with a quote, parentheses and a semicolon too)"
eza_args="eza --group-directories-first --icons=auto"
expect calls "-- terminal
$eza_args
$eza_args -l src
bat --paging=never src/a
-- not-a-terminal
-- cd
$eza_args .
-- subshell
-- loop
$eza_args .
$eza_args .
-- end" "ls / cat use eza / bat on the terminal only, and a cd lists the directory except in a subshell"
expect ls-redirect $'a\nb' "ls into a file is the original ls"
expect ls-cwd $'dest\ndirs.txt\nloop\nsrc' "ls without a path and without a terminal lists the directory"
expect ls-t-rc 0 "ls -t without a terminal works"
expect ls-substitution $'a\nb' "\$(ls dir) is the original ls"
expect cat-redirect alpha "cat with redirected input and output is the original cat"
expect cat-out alpha "cat into a file is the original cat"
expect pwd "$work/src" "\$(cd dir && pwd) is the path alone"
expect tar-rc "0 0" "the tar copy pipe exits 0"
if cmp -s "$work/src/a" "$work/dest/a" && cmp -s "$work/src/b" "$work/dest/b"; then
  ok "test passed: the tar copy pipe with a cd in its subshell copies the files"
else
  fail "test failed: the tar copy pipe with a cd in its subshell copied nothing"
  status=1
fi
expect loop $'one\ntwo' "a while read loop that cds sees every line"

# The two functions alone, in a non-interactive zsh without a terminal: how
# Claude Code's Bash tool gets them.
agent_out="$(cd "$work/src" && env -i PATH="$fixture/bin" ZI_OUT="$out" ZI_FUNCTIONS="$out/functions.zsh" \
  "$zsh_bin" -f -c 'source "$ZI_FUNCTIONS"; ls; ls -t > /dev/null && cat a' < /dev/null 2>&1)" || agent_out="failed: $agent_out"
if [[ "$agent_out" == $'a\nb\nalpha' ]]; then
  ok "test passed: the ls and cat functions copied into a shell without a terminal are the originals"
else
  printf 'got:\n%s\n' "$agent_out" >&2
  fail "test failed: the ls and cat functions copied into a shell without a terminal must be the originals"
  status=1
fi

# Sourced in a shell with ERR_RETURN set and no ls / cat alias: a command that
# fails would end the file there, before the agent guards near its end. (The
# trap: the file's own last line may return 1, which ends the command list.)
guards="$(env -i HOME="$fixture/home" PATH="$fixture/bin" ZDOTDIR="$fixture/zdot" HOMEBREW_PREFIX="$fixture/brew" TERM=dumb \
  ZI_OUT="$out" "$zsh_bin" -f -i -c 'trap "whence -w claude codex opencode" EXIT; setopt ERR_RETURN; source "$ZDOTDIR/.zshrc"' < /dev/null 2>/dev/null)" || true
if [[ "$guards" == $'claude: function\ncodex: function\nopencode: function' ]]; then
  ok "test passed: the agent guards are defined when the file is sourced with ERR_RETURN set and no ls / cat alias"
else
  printf 'got:\n%s\n' "$guards" >&2
  fail "test failed: the agent guards must be defined when the file is sourced with ERR_RETURN set and no ls / cat alias"
  status=1
fi

if [[ "$status" -ne 0 ]]; then
  printf -- '--- terminal ---\n' >&2
  cat -v "$fixture/pty.log" >&2
else
  ok "interactive zshrc tests passed"
fi
suite_end "$status"
