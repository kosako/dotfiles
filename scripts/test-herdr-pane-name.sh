#!/usr/bin/env bash
set -euo pipefail

# Behaviour tests for the herdr pane naming hook in dot_zshrc (#657). The block
# between its markers is extracted from the managed file and sourced into an
# isolated zsh (`zsh -f`, `env -i`) with a fixture HOME and TMPDIR and a PATH
# that holds only the tools the hook uses (symlinks) plus a fake `herdr`. The
# fake keeps the panes of one workspace in a JSON file, answers `pane list
# --workspace <id>` and `pane get <id>` from it, applies `pane rename <id>
# <label>` to it and logs every call, so no real herdr server is touched. A
# gate holds the first list call until a release mark (a get gate does the same
# for the first `pane get`), and a steal mark makes the next `pane get` rename
# the pane first (someone renaming it between the hook's list and its rename).
# Contract under test:
#   - nothing is registered (and herdr is never run) outside a herdr pane, or
#     without herdr or jq on PATH;
#   - the first prompt names the pane after the directory (~ for home) and
#     each cd renames it; the first-prompt hook removes itself;
#   - a name another pane has gets -2, -3, ...;
#   - a name this shell did not set (by hand before a cd, or by a launcher
#     before the first prompt, or a cleared one) is kept and naming stops:
#     no rename afterwards, the chpwd hook removed;
#   - DOTFILES_HERDR_PANE_NAME=0 (read on each run, as ~/.zshrc.local sets it
#     after this block) and a non-interactive shell never run herdr;
#   - a cd in a subshell (`(cd dir && ...)`, `$(cd dir && pwd)`) renames
#     nothing: this shell did not move (#745);
#   - control characters in a directory name do not reach the label;
#   - a cd while the first run is held in herdr, also for longer than the
#     old lock wait (2 s), ends with the newer directory's name, and the
#     older name is never set (the held run sees the newer request);
#   - a name set between the hook's list and its rename is kept (the name is
#     read once more right before the rename), and naming stops;
#   - a cd while the first run is held right before its rename does not make
#     this shell's own two runs race (one run at a time): only the newer name
#     is set and naming does not stop;
#   - a herdr pane get that prints nothing (exit 1 or 0) renames nothing;
#   - in a real interactive zsh on a pseudo-terminal, the first prompt comes
#     while herdr is held (the calls run in the background), no job notice is
#     printed, and the pane gets its name once herdr is released.
#
# A zsh started as `zsh -f -i FILE` is interactive and runs chpwd hooks, but
# prints no prompt, so precmd hooks do not run: the cases call the first-prompt
# hook themselves, and the pty case covers the real prompt. Values reach the
# case scripts through environment variables, never embedded in a `-c` string.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"

zsh_bin="$(command -v zsh || true)"
[[ -n "$zsh_bin" ]] || { fail "zsh is required for the herdr pane name tests"; exit 1; }
python_bin="$(command -v python3 || true)"
[[ -n "$python_bin" ]] || { fail "python3 is required for the pseudo-terminal case"; exit 1; }

ZSHRC_SOURCE="$DOTFILES_ROOT/dot_zshrc"
status=0
fixture="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-herdr-pane-name.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/nojq" "$fixture/noherdr" "$fixture/home" "$fixture/cases" "$fixture/work"

# Extract the block. Each marker must be there exactly once, and the block must
# hold the hook, so a moved marker cannot leave the cases testing nothing.
begin_markers="$(grep -c '^# --- herdr-pane-name begin ---$' "$ZSHRC_SOURCE" || true)"
end_markers="$(grep -c '^# --- herdr-pane-name end ---$' "$ZSHRC_SOURCE" || true)"
if [[ "$begin_markers" != 1 || "$end_markers" != 1 ]]; then
  fail "herdr-pane-name markers must appear exactly once in $ZSHRC_SOURCE (begin x$begin_markers, end x$end_markers)"
  exit 1
fi
awk '/^# --- herdr-pane-name begin ---$/ { on = 1 } on { print } /^# --- herdr-pane-name end ---$/ { on = 0 }' \
  "$ZSHRC_SOURCE" > "$fixture/block.zsh"
if ! grep -q '^  _herdr_pane_name() {$' "$fixture/block.zsh"; then
  fail "could not extract _herdr_pane_name from $ZSHRC_SOURCE (layout changed? update the markers)"
  exit 1
fi
ok "extracted the herdr pane name block from dot_zshrc (markers present exactly once)"

# Tool-only PATHs: the hook runs herdr, jq, mkdir, rmdir and sleep; the fake
# herdr also uses cat and mv. nojq lacks jq, noherdr lacks herdr.
for tool in jq mkdir rmdir sleep cat mv; do
  tool_path="$(command -v "$tool" || true)"
  [[ -n "$tool_path" ]] || { fail "required tool not found: $tool"; exit 1; }
  ln -s "$tool_path" "$fixture/bin/$tool"
  [[ "$tool" == jq ]] || ln -s "$tool_path" "$fixture/nojq/$tool"
  ln -s "$tool_path" "$fixture/noherdr/$tool"
done
cat > "$fixture/bin/herdr" <<'SH'
#!/bin/sh
# fake herdr of test-herdr-pane-name.sh: see there.
st="$HERDR_FAKE"
printf '%s\n' "$*" >> "$st/calls"
if [ "$#" -eq 4 ] && [ "$1" = pane ] && [ "$2" = list ] && [ "$3" = --workspace ]; then
  # gate: the first list call to take the gate waits until release exists.
  if [ -e "$st/gate" ] && mv "$st/gate" "$st/gate-held" 2>/dev/null; then
    i=0
    while [ ! -e "$st/release" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
  fi
  [ "$4" = "$(cat "$st/workspace")" ] || exit 1
  printf '{"id":"cli:pane:list","result":{"panes":%s}}\n' "$(cat "$st/panes.json")"
  exit 0
fi
if [ "$#" -eq 3 ] && [ "$1" = pane ] && [ "$2" = get ]; then
  # get-empty: the next get prints nothing and exits with the mark's content.
  if [ -e "$st/get-empty" ] && mv "$st/get-empty" "$st/get-empty-taken" 2>/dev/null; then
    exit "$(cat "$st/get-empty-taken")"
  fi
  # get gate: the first get call to take it waits until release-get exists.
  if [ -e "$st/gate-get" ] && mv "$st/gate-get" "$st/gate-get-held" 2>/dev/null; then
    i=0
    while [ ! -e "$st/release-get" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
  fi
  # steal: someone renames the pane to the mark's content just before this get.
  if [ -e "$st/steal" ] && mv "$st/steal" "$st/steal-taken" 2>/dev/null; then
    jq --arg id "$3" --arg l "$(cat "$st/steal-taken")" 'map(if .pane_id == $id then .label = $l else . end)' "$st/panes.json" > "$st/panes.json.new" &&
      mv "$st/panes.json.new" "$st/panes.json"
  fi
  jq --arg id "$3" '{id: "cli:pane:get", result: {pane: (map(select(.pane_id == $id)) | .[0]), type: "pane_info"}}' "$st/panes.json"
  exit
fi
if [ "$#" -eq 4 ] && [ "$1" = pane ] && [ "$2" = rename ]; then
  jq --arg id "$3" --arg l "$4" 'map(if .pane_id == $id then .label = $l else . end)' "$st/panes.json" > "$st/panes.json.new" &&
    mv "$st/panes.json.new" "$st/panes.json"
  exit
fi
exit 2
SH
chmod +x "$fixture/bin/herdr"
cp "$fixture/bin/herdr" "$fixture/nojq/herdr"

# Directories to cd into. ctl holds a control character in its name.
mkdir -p "$fixture/work/proj" "$fixture/work/other" "$fixture/work/a/proj" "$fixture/work/b/proj"
ctl_dir="$fixture/work/$(printf 'bad\033name')"
mkdir -p "$ctl_dir"

# Case scripts read HP_BLOCK (the block), HP_DIR2 and HP_LOG from the
# environment; the shell starts in the case's first directory (run_case), so
# the first-prompt hook, not a cd, names it first.
# The prelude wraps the background run: it starts HP_START_DELAY seconds late
# when that is set, and leaves one line in HP_DONE when it is over (#847).
cat > "$fixture/cases/prelude.zsh" <<'ZSH'
source "$HP_BLOCK"
if (( $+functions[_herdr_pane_name_set] )); then
  functions[hp_real_set]=$functions[_herdr_pane_name_set]
  _herdr_pane_name_set() {
    [[ -z ${HP_START_DELAY-} ]] || sleep "$HP_START_DELAY"
    hp_real_set "$@"
    print -r -- done >> "$HP_DONE"
  }
fi
hp_registered() {
  # add-zsh-hook -d unsets an array it empties, so an absent index reads 0.
  print -r -- "chpwd=${${chpwd_functions[(Ie)_herdr_pane_name]}:-0} precmd=${${precmd_functions[(Ie)_herdr_pane_name_first]}:-0}"
}
# hp_wait: let this shell's background runs finish before the next step: one
# run for each request it made (bounded; the driver settles and judges by the
# result). No lock does not say that: a run that has not started has none.
# The 0.2 s are for a run that must not come.
hp_wait() {
  local i=0 line
  local -a over
  sleep 0.2
  while (( i++ < 200 )); do
    over=()
    [[ ! -e $HP_DONE ]] || while read -r line; do over+=("$line"); done < "$HP_DONE"
    (( $#over < ${_herdr_pane_name_seq:-0} )) || return 0
    sleep 0.05
  done
}
ZSH
cat > "$fixture/cases/first_then_cd.zsh" <<'ZSH'
source "$HP_BLOCK_PRELUDE"
print -r -- "before-first $(hp_registered)" >> "$HP_LOG"
_herdr_pane_name_first
hp_wait
print -r -- "after-first $(hp_registered)" >> "$HP_LOG"
cd "$HP_DIR2"
hp_wait
cd ~
hp_wait
ZSH
cat > "$fixture/cases/first_only.zsh" <<'ZSH'
source "$HP_BLOCK_PRELUDE"
_herdr_pane_name_first
hp_wait
ZSH
cat > "$fixture/cases/subshell.zsh" <<'ZSH'
source "$HP_BLOCK_PRELUDE"
_herdr_pane_name_first
hp_wait
(cd "$HP_DIR2" && true)
hp_wait
print -r -- "${$(cd "$HP_DIR2" && pwd):t}" >> "$HP_LOG"
hp_wait
ZSH
cat > "$fixture/cases/registered.zsh" <<'ZSH'
source "$HP_BLOCK_PRELUDE"
print -r -- "$(hp_registered)" >> "$HP_LOG"
cd "$HP_DIR2"
_herdr_pane_name_first 2>/dev/null || true
sleep 0.3
ZSH
# A rename by someone else between this shell's runs: HP_RELABEL is the label
# the "user" sets before the cd (empty: clear the label).
cat > "$fixture/cases/manual.zsh" <<'ZSH'
source "$HP_BLOCK_PRELUDE"
_herdr_pane_name_first
hp_wait
jq --arg id "$HERDR_PANE_ID" --arg l "$HP_RELABEL" 'map(if .pane_id == $id then (if $l == "" then del(.label) else .label = $l end) else . end)' \
  "$HERDR_FAKE/panes.json" > "$HERDR_FAKE/panes.json.new" && mv "$HERDR_FAKE/panes.json.new" "$HERDR_FAKE/panes.json"
cd "$HP_DIR2"
hp_wait
cd ~
hp_wait
print -r -- "after-manual $(hp_registered)" >> "$HP_LOG"
ZSH
# The first run is held in its get (right before its rename) while a cd
# comes; then home, to see whether naming still runs.
cat > "$fixture/cases/held_get.zsh" <<'ZSH'
source "$HP_BLOCK_PRELUDE"
_herdr_pane_name_first
i=0
while [[ ! -e $HERDR_FAKE/gate-get-held ]] && (( i++ < 100 )); do sleep 0.05; done
cd "$HP_DIR2"
sleep 0.5
: >| "$HERDR_FAKE/release-get"
hp_wait
cd ~
hp_wait
ZSH
cat > "$fixture/cases/quick.zsh" <<'ZSH'
source "$HP_BLOCK_PRELUDE"
_herdr_pane_name_first
i=0
while [[ ! -e $HERDR_FAKE/gate-held ]] && (( i++ < 100 )); do sleep 0.05; done
cd "$HP_DIR2"
sleep "$HP_HOLD"
: >| "$HERDR_FAKE/release"
ZSH

# reset_panes OWN_LABEL [OTHER_LABEL...] — this pane (w1:p1) and one other
# pane per OTHER_LABEL in workspace w1, and a pane of another workspace named
# "proj" (not in w1's list: the fake answers per workspace), fresh call log.
reset_panes() {
  local own="$1" i=2 json label
  shift
  if [[ -n "$own" ]]; then
    json="[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"label\":\"$own\"}"
  else
    json='[{"pane_id":"w1:p1","workspace_id":"w1"}'
  fi
  for label in "$@"; do
    json="$json,{\"pane_id\":\"w1:p$i\",\"workspace_id\":\"w1\",\"label\":\"$label\"}"
    i=$((i + 1))
  done
  printf '%s]\n' "$json" > "$fixture/state/panes.json"
  printf 'w1\n' > "$fixture/state/workspace"
  rm -f "$fixture/state/calls" "$fixture/state/gate" "$fixture/state/gate-held" "$fixture/state/release" \
    "$fixture/state/steal" "$fixture/state/steal-taken" "$fixture/state/gate-get" "$fixture/state/gate-get-held" \
    "$fixture/state/release-get" "$fixture/state/get-empty" "$fixture/state/get-empty-taken" "$fixture/log"
  rm -rf "$fixture/tmp"
  mkdir -p "$fixture/tmp"
}
own_label() {
  jq -r '.[] | select(.pane_id == "w1:p1") | .label // ""' "$fixture/state/panes.json"
}
renames() {
  grep -c '^pane rename ' "$fixture/state/calls" 2>/dev/null || true
}
# runs_over — whether as many background runs are over (HP_DONE) as the newest
# request's number says were started.
runs_over() {
  local req started=0 over=0
  for req in "$fixture"/tmp/dotfiles-herdr-pane-name/*.req; do
    [[ ! -e "$req" ]] || started="$(cut -f1 "$req")"
  done
  [[ ! -e "$fixture/tmp/done" ]] || over="$(grep -c . "$fixture/tmp/done" || true)"
  [[ "$over" -ge "$started" ]]
}
# settle — wait (up to 10 s) until the disowned background runs are over: one
# for each request, no lock, and the call log unchanged for half a second.
settle() {
  local i=0 before after
  while (( i < 100 )); do
    before="$(cat "$fixture/state/calls" 2>/dev/null || true)"
    sleep 0.5
    after="$(cat "$fixture/state/calls" 2>/dev/null || true)"
    if [[ "$before" == "$after" ]] && runs_over && ! ls "$fixture"/tmp/dotfiles-herdr-pane-name/*.lock >/dev/null 2>&1; then
      return 0
    fi
    i=$((i + 5))
  done
}

# run_case CASE START_DIR PATH [NAME=VALUE...] — run a case script in an
# isolated interactive zsh started in START_DIR, inside a herdr pane (w1:p1 of
# w1) unless the extra assignments override that, then settle. Output goes to
# $fixture/out.
run_case() {
  local case_name="$1" start_dir="$2" path="$3"
  shift 3
  (
    cd "$start_dir"
    env -i HOME="$fixture/home" PATH="$path" TMPDIR="$fixture/tmp" \
      HERDR_PANE_ID=w1:p1 HERDR_WORKSPACE_ID=w1 HERDR_FAKE="$fixture/state" \
      HP_BLOCK="$fixture/block.zsh" HP_BLOCK_PRELUDE="$fixture/cases/prelude.zsh" HP_LOG="$fixture/log" HP_DONE="$fixture/tmp/done" \
      "$@" "$zsh_bin" -f -i "$fixture/cases/$case_name.zsh" > "$fixture/out" 2>&1 < /dev/null
  ) || true
  settle
}
mkdir -p "$fixture/state"

# 1) first prompt, cd, home: proj -> other -> ~; the first-prompt hook is
#    registered before and gone after; no output from the hook. Once more with
#    each background run starting late, as on a busy Mac (#847).
for delay in "" 0.6; do
  reset_panes ""
  run_case first_then_cd "$fixture/work/proj" "$fixture/bin" HP_DIR2="$fixture/work/other" HP_START_DELAY="$delay"
  first_log="$(cat "$fixture/log" 2>/dev/null || true)"
  if [[ "$(own_label)" == "~" && "$(renames)" == 3 ]] \
    && grep -Fq 'pane rename w1:p1 proj' "$fixture/state/calls" \
    && grep -Fq 'pane rename w1:p1 other' "$fixture/state/calls" \
    && [[ "$first_log" == $'before-first chpwd=1 precmd=1\nafter-first chpwd=1 precmd=0' ]] \
    && [[ ! -s "$fixture/out" ]]; then
    ok "test passed: the first prompt names the pane after the directory, each cd renames it (~ for home), the first-prompt hook removes itself, nothing is printed${delay:+ (runs starting ${delay}s late)}"
  else
    printf 'label=%s\nlog:\n%s\ncalls:\n%s\nout:\n%s\n' "$(own_label)" "$first_log" "$(cat "$fixture/state/calls" 2>/dev/null)" "$(cat "$fixture/out")" >&2
    fail "test failed: first prompt / cd / home naming${delay:+ (runs starting ${delay}s late)}"
    status=1
  fi
done

# 2) duplicates in the workspace: proj and proj-2 taken -> proj-3; a pane of
#    another workspace is not in the list, so it does not count.
reset_panes "" proj proj-2
run_case first_only "$fixture/work/a/proj" "$fixture/bin"
if [[ "$(own_label)" == proj-3 && "$(renames)" == 1 ]]; then
  ok "test passed: a name other panes of the workspace have gets the next free number (proj-3)"
else
  printf 'label=%s\ncalls:\n%s\n' "$(own_label)" "$(cat "$fixture/state/calls" 2>/dev/null)" >&2
  fail "test failed: duplicate names in the workspace"
  status=1
fi

# 3) a name set by someone else between two cds is kept: the cd after it
#    marks the stop and renames nothing, the next cd removes the chpwd hook
#    (the shell sees the mark there); the same for a cleared name.
for relabel in mine ""; do
  reset_panes ""
  run_case manual "$fixture/work/proj" "$fixture/bin" HP_DIR2="$fixture/work/other" HP_RELABEL="$relabel"
  if [[ "$(own_label)" == "$relabel" && "$(renames)" == 1 ]] \
    && grep -Fq 'after-manual chpwd=0' "$fixture/log" 2>/dev/null; then
    ok "test passed: a name set by someone else (${relabel:-cleared}) is kept, naming stops and the chpwd hook is removed"
  else
    printf 'label=%s\nlog:\n%s\ncalls:\n%s\n' "$(own_label)" "$(cat "$fixture/log" 2>/dev/null)" "$(cat "$fixture/state/calls" 2>/dev/null)" >&2
    fail "test failed: a name set by someone else (${relabel:-cleared}) was not kept"
    status=1
  fi
done

# 4) a launcher named the pane before the first prompt: kept, never renamed.
reset_panes review-12
run_case first_only "$fixture/work/proj" "$fixture/bin"
if [[ "$(own_label)" == review-12 && "$(renames)" == 0 && -e "$(echo "$fixture"/tmp/dotfiles-herdr-pane-name/w1_p1.*.stop)" ]]; then
  ok "test passed: a name set before the first prompt (a launcher's) is kept and naming stops"
else
  printf 'label=%s\ncalls:\n%s\n' "$(own_label)" "$(cat "$fixture/state/calls" 2>/dev/null)" >&2
  fail "test failed: a launcher's name before the first prompt was not kept"
  status=1
fi

# 5) herdr is never run: outside a herdr pane, without jq, without herdr,
#    when switched off, and in a non-interactive shell. Nothing registered in
#    the first three.
reset_panes ""
run_case registered "$fixture/work/proj" "$fixture/bin" HP_DIR2="$fixture/work/other" HERDR_PANE_ID=
outside="$(cat "$fixture/log" 2>/dev/null || true)"; outside_calls="$(cat "$fixture/state/calls" 2>/dev/null || true)"
reset_panes ""
run_case registered "$fixture/work/proj" "$fixture/nojq" HP_DIR2="$fixture/work/other"
nojq="$(cat "$fixture/log" 2>/dev/null || true)"; nojq_calls="$(cat "$fixture/state/calls" 2>/dev/null || true)"
reset_panes ""
run_case registered "$fixture/work/proj" "$fixture/noherdr" HP_DIR2="$fixture/work/other"
noherdr="$(cat "$fixture/log" 2>/dev/null || true)"
reset_panes ""
run_case first_then_cd "$fixture/work/proj" "$fixture/bin" HP_DIR2="$fixture/work/other" DOTFILES_HERDR_PANE_NAME=0
off_calls="$(cat "$fixture/state/calls" 2>/dev/null || true)"
reset_panes ""
(
  cd "$fixture/work/proj"
  env -i HOME="$fixture/home" PATH="$fixture/bin" TMPDIR="$fixture/tmp" \
    HERDR_PANE_ID=w1:p1 HERDR_WORKSPACE_ID=w1 HERDR_FAKE="$fixture/state" \
    HP_BLOCK="$fixture/block.zsh" HP_BLOCK_PRELUDE="$fixture/cases/prelude.zsh" HP_LOG="$fixture/log" HP_DONE="$fixture/tmp/done" \
    HP_DIR2="$fixture/work/other" "$zsh_bin" -f "$fixture/cases/first_then_cd.zsh" > "$fixture/out" 2>&1 < /dev/null
) || true
settle
noninteractive_calls="$(cat "$fixture/state/calls" 2>/dev/null || true)"
if [[ "$outside" == "chpwd=0 precmd=0" && -z "$outside_calls" && "$nojq" == "chpwd=0 precmd=0" && -z "$nojq_calls" \
  && "$noherdr" == "chpwd=0 precmd=0" && -z "$off_calls" && -z "$noninteractive_calls" ]]; then
  ok "test passed: herdr is never run outside a herdr pane, without jq or herdr (nothing registered), when switched off, or in a non-interactive shell"
else
  printf 'outside=%s calls=%s\nnojq=%s calls=%s\nnoherdr=%s\noff calls=%s\nnon-interactive calls=%s\n' \
    "$outside" "$outside_calls" "$nojq" "$nojq_calls" "$noherdr" "$off_calls" "$noninteractive_calls" >&2
  fail "test failed: herdr was run (or the hook registered) where it must not be"
  status=1
fi

# 6) a control character in the directory name does not reach the label.
reset_panes ""
run_case first_only "$ctl_dir" "$fixture/bin"
if [[ "$(own_label)" == 'bad?name' ]]; then
  ok "test passed: a control character in the directory name is replaced in the label"
else
  printf 'label=%q\n' "$(own_label)" >&2
  fail "test failed: a control character in the directory name reached the label"
  status=1
fi

# 7) a cd while the first run is held in herdr: the fake holds the first list
#    call (the gate) until release, the case cds once the first run is held
#    there and releases later. Held for half a second, and for 2.5 s, longer
#    than the lock wait the hook had before (2 s, after which the cd's run gave
#    up and the held run set the older name). The newer directory's name is
#    the one set, and the older one never is: the held run sees the newer
#    request after herdr answers, sets nothing for its own, and takes the
#    newer one.
for hold in 0.5 2.5; do
  reset_panes ""
  : > "$fixture/state/gate"
  run_case quick "$fixture/work/proj" "$fixture/bin" HP_DIR2="$fixture/work/other" HP_HOLD="$hold"
  if [[ "$(own_label)" == other && -e "$fixture/state/gate-held" && "$(renames)" == 1 ]] \
    && grep -Fxq 'pane rename w1:p1 other' "$fixture/state/calls"; then
    ok "test passed: a cd while the first run is held in herdr for ${hold}s ends with the newer directory's name, and the older one is never set"
  else
    printf 'label=%s\ncalls:\n%s\n' "$(own_label)" "$(cat "$fixture/state/calls" 2>/dev/null)" >&2
    fail "test failed: a cd while the first run is held in herdr for ${hold}s (newer name not the one set, or the older one set too)"
    status=1
  fi
done

# 9) a name set between the hook's list and its rename (the steal mark makes
#    the next pane get rename the pane first) is kept: no rename, naming
#    stops.
reset_panes ""
printf 'mine\n' > "$fixture/state/steal"
run_case first_only "$fixture/work/proj" "$fixture/bin"
if [[ "$(own_label)" == mine && "$(renames)" == 0 && -e "$fixture/state/steal-taken" \
  && -e "$(echo "$fixture"/tmp/dotfiles-herdr-pane-name/w1_p1.*.stop)" ]]; then
  ok "test passed: a name set between the list and the rename is kept (read once more before the rename) and naming stops"
else
  printf 'label=%s\ncalls:\n%s\n' "$(own_label)" "$(cat "$fixture/state/calls" 2>/dev/null)" >&2
  fail "test failed: a name set between the list and the rename was overwritten"
  status=1
fi

# 10) a cd while the first run is held in its get, right before its rename:
#     with one run at a time, the cd's run leaves the work to the held run,
#     which sees the newer request after the get, sets nothing for its own
#     and then sets the newer name (the older name is never set), and a later
#     cd to home still renames.
#     Two runs of this shell at once would race: the cd's run would rename
#     while the held one waits, and the held one would then read that name as
#     one set by someone else and stop naming.
reset_panes ""
: > "$fixture/state/gate-get"
run_case held_get "$fixture/work/proj" "$fixture/bin" HP_DIR2="$fixture/work/other"
if [[ "$(own_label)" == "~" && -e "$fixture/state/gate-get-held" && "$(renames)" == 2 ]] \
  && grep -Fxq 'pane rename w1:p1 other' "$fixture/state/calls" \
  && ! grep -Fxq 'pane rename w1:p1 proj' "$fixture/state/calls" \
  && ! ls "$fixture"/tmp/dotfiles-herdr-pane-name/*.stop >/dev/null 2>&1; then
  ok "test passed: a cd while the first run is held before its rename does not make this shell's runs race (only the newer name is set, naming goes on)"
else
  printf 'label=%s\ncalls:\n%s\n' "$(own_label)" "$(cat "$fixture/state/calls" 2>/dev/null)" >&2
  fail "test failed: a cd while the first run is held before its rename made this shell's runs race"
  status=1
fi

# 11) herdr pane get printing nothing (exiting 1, and exiting 0): the answer
#     is not taken as "no name", nothing is renamed, and naming does not stop
#     (a later cd tries again).
for get_rc in 1 0; do
  reset_panes ""
  printf '%s\n' "$get_rc" > "$fixture/state/get-empty"
  run_case first_only "$fixture/work/proj" "$fixture/bin"
  if [[ "$(own_label)" == "" && "$(renames)" == 0 && -e "$fixture/state/get-empty-taken" ]] \
    && ! ls "$fixture"/tmp/dotfiles-herdr-pane-name/*.stop >/dev/null 2>&1; then
    ok "test passed: herdr pane get printing nothing (exit $get_rc) renames nothing and does not stop naming"
  else
    printf 'label=%s\ncalls:\n%s\n' "$(own_label)" "$(cat "$fixture/state/calls" 2>/dev/null)" >&2
    fail "test failed: herdr pane get printing nothing (exit $get_rc) was taken as an answer"
    status=1
  fi
done

# 12) a cd in a subshell does not move this shell: the name stays (#745).
reset_panes ""
run_case subshell "$fixture/work/proj" "$fixture/bin" HP_DIR2="$fixture/work/other"
if [[ "$(own_label)" == proj && "$(renames)" == 1 && "$(cat "$fixture/log" 2>/dev/null)" == other ]]; then
  ok "test passed: a cd in a subshell leaves the pane's name alone"
else
  printf 'label=%s\ncalls:\n%s\nout:\n%s\n' "$(own_label)" "$(cat "$fixture/state/calls" 2>/dev/null)" "$(cat "$fixture/out")" >&2
  fail "test failed: a cd in a subshell renamed the pane"
  status=1
fi

# 8) a real interactive zsh on a pseudo-terminal, with the block as its rc,
#    and the first list call held by the gate: the driver releases herdr only
#    after the first prompt (a fixed marker) has come, so a hook that waited
#    for herdr would show no prompt (the prelude only tells when the run is
#    over); no job notice ("[1] <pid>") is printed,
#    and the pane gets its name once released.
reset_panes ""
: > "$fixture/state/gate"
mkdir -p "$fixture/zdot"
printf 'source "$HP_BLOCK_PRELUDE"\nPS1="HP-PROMPT> "\n' > "$fixture/zdot/.zshrc"
cat > "$fixture/pty.py" <<'PY'
import os, pty, select, sys, time
out_path, zsh, start_dir, release = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
pid, fd = pty.fork()
if pid == 0:
    os.chdir(start_dir)
    os.execv(zsh, [zsh, "-d", "-i"])
buf, prompt = b"", False
def pump(seconds, stop_at_prompt):
    global buf, prompt
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if not r:
            continue
        try:
            buf += os.read(fd, 4096)
        except OSError:
            return
        if b"HP-PROMPT> " in buf:
            prompt = True
            if stop_at_prompt:
                return
pump(5.0, True)
if prompt:
    open(release, "w").close()
pump(1.5, False)
os.write(fd, b"exit\n")
pump(1.0, False)
with open(out_path, "w") as f:
    f.write("prompt_before_release=%s\n" % ("yes" if prompt else "no"))
    f.write(buf.decode(errors="replace"))
PY
env -i HOME="$fixture/home" PATH="$fixture/bin" TMPDIR="$fixture/tmp" ZDOTDIR="$fixture/zdot" TERM=dumb \
  HERDR_PANE_ID=w1:p1 HERDR_WORKSPACE_ID=w1 HERDR_FAKE="$fixture/state" HP_BLOCK="$fixture/block.zsh" \
  HP_BLOCK_PRELUDE="$fixture/cases/prelude.zsh" HP_DONE="$fixture/tmp/done" \
  "$python_bin" -I "$fixture/pty.py" "$fixture/pty.out" "$zsh_bin" "$fixture/work/proj" "$fixture/state/release" < /dev/null || true
settle
if grep -Fxq 'prompt_before_release=yes' "$fixture/pty.out" 2>/dev/null \
  && ! grep -Eq '\[[0-9]+\] [0-9]+' "$fixture/pty.out" && [[ "$(own_label)" == proj ]]; then
  ok "test passed: on a pseudo-terminal the first prompt comes while herdr is held, no job notice is printed, and the pane is named once herdr is released"
else
  printf 'label=%s\n' "$(own_label)" >&2
  command cat -v "$fixture/pty.out" >&2 || true
  fail "test failed: the real prompt waited for herdr, printed a job notice, or the pane was not named"
  status=1
fi

if [[ "$status" -eq 0 ]]; then
  ok "herdr pane name tests passed"
fi
exit "$status"
