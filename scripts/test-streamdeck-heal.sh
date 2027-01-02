#!/usr/bin/env bash
set -euo pipefail

# #653: the streamdeck-heal module's tool. The repo's source, the module and
# profile wiring, doctor's judgment and report on the built tool (fixture
# paths), and scripts/streamdeck-heal-build.sh with PATH-front fakes of
# uname, xcrun and clang (a fixture HOME; the real home is never written).
# On macOS with the Command Line Tools the source is also compiled for real
# (--check: nothing installed; then into a fixture HOME, never run), and its
# main is run through a harness with IOKit stubbed and not linked
# (scripts/testdata/streamdeck-reenum-stub.c), so the tool's own checks
# decide what would be opened; on the macOS CI job a missing clang is a
# failure (ci_gate). The wrapper is run on
# a fixture HOME with a fake tool. doctor's wiring is in test-doctor.sh.
# Contract:
#   - system/streamdeck-heal/reenum.c starts with the managed-by header;
#     the module places only the plist and the wrapper (chezmoi never
#     places or builds the tool) and only the personal profile lists it;
#   - streamdeck_heal_tool_state reads nothing at the tool as missing (an
#     absence it cannot confirm as unchecked), an unreadable source as
#     unchecked, a link, a directory, a file without the execute bit, a
#     missing, linked, empty, unreadable or malformed record, or one with
#     anything after the sha256 but a final newline (a NUL right after it
#     too), as broken,
#     another source's sha256 as stale, and only a regular executable with
#     the repo source's sha256 (a last line without a newline too) as
#     current; it runs nothing;
#   - report_streamdeck_heal_tool: current ok, missing a neutral item naming
#     the build script, stale and broken an action whose step is the build
#     script, unchecked a warning, never ok;
#   - the build script installs the compiled tool (mode 0755) and the
#     record of the source's sha256, replaces both on a second build (the
#     tool in place is the new build's file, not the old one), and
#     installs nothing with --check, off macOS, without clang, when the
#     compiler fails (an installed tool stays), when a directory or a link
#     is where the tool goes (it stays as it was), or when ~/.local or a
#     directory under it on the way is a link or not a directory (nothing is
#     written through it); a failure while installing leaves no .new file,
#     and one after the old record is gone leaves no record (doctor: broken),
#     never a record for another tool; other arguments are a usage error;
#   - the tool (through the stub harness) opens only the one matching
#     device with the id, after counting every device and finding the
#     search ran to its end: none, another one, more than one is 4, an id
#     it cannot read or a search cut short is 2 (no id made up), a
#     malformed id is 64 before any search; it searches by the Stream Deck
#     MK.2's USB numbers, and releases what it was handed once each;
#   - the wrapper gives the tool the one registry id its listing showed, so
#     a device added, swapped in or gone after the listing is not
#     re-enumerated,
#     and a tool built before that re-enumerates nothing; a failed listing,
#     a failed re-enumeration and a failed listing after it are recorded
#     with their codes (no ids taken from a failed listing), and only the
#     attempt counts toward the limit; a stop file that cannot be made
#     is recorded and notified as stop-failed, never as a stop;
#   - report_streamdeck_heal_history: a stop file is an action saying what
#     happens once it goes, a history of whole lines this user cannot write
#     is an action whose step keeps its lines (the attempts still count;
#     another user's file gets a copy made through mktemp, which leaves a
#     link at a fixed name alone), and a last stop-failed record without a
#     stop file is a warning.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

status=0
source_file="$DOTFILES_ROOT/system/streamdeck-heal/reenum.c"
build_script="$SCRIPT_DIR/streamdeck-heal-build.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-streamdeck-heal.XXXXXX")"
cleanup() {
  chmod -R u+rwx "$tmp" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# pass NAME / flunk NAME — one case's result.
pass() { ok "test passed: $1"; }
flunk() {
  fail "test failed: $1"
  status=1
}

section "streamdeck-heal: source, module and profiles"
if head -n 1 "$source_file" | grep -Fq "Managed by kosako/dotfiles (streamdeck-heal module, #653)"; then
  pass "line 1 of reenum.c carries the managed-by header"
else
  flunk "line 1 of reenum.c must carry the managed-by header"
fi
modules="$DOTFILES_ROOT/.chezmoidata/modules.yaml"
profiles="$DOTFILES_ROOT/.chezmoidata/profiles.yaml"
if [[ "$(yq '.modules | has("streamdeck-heal")' "$modules")" == true \
  && "$(yq -o json -I0 '.modules["streamdeck-heal"].paths' "$modules")" == '["Library/LaunchAgents/local.dotfiles.streamdeck-heal.plist",".config/dotfiles/streamdeck-heal"]' ]]; then
  pass "the streamdeck-heal module places only the plist and the wrapper (chezmoi never places or builds the tool)"
else
  flunk "the streamdeck-heal module must place exactly the plist and the wrapper"
fi
listing="$(yq '.profiles | to_entries | .[] | select(.value.modules[] == "streamdeck-heal") | .key' "$profiles")"
if [[ "$listing" == personal ]]; then
  pass "only the personal profile lists streamdeck-heal"
else
  printf 'profiles listing it: %s\n' "$listing" >&2
  flunk "only the personal profile must list streamdeck-heal"
fi

section "unit: streamdeck_heal_tool_state"
want="$(streamdeck_heal_source_sha256 "$source_file")"
other="$(printf 'another source\n' | shasum -a 256 | awk '{print $1}')"
fx="$tmp/state"
mkdir -p "$fx"
# fixture NAME — a fresh directory for one case; prints its path.
fixture() {
  mkdir -p "$fx/$1"
  printf '%s' "$fx/$1"
}
# tool_in DIR SUM — a regular executable tool in DIR and its record of SUM.
tool_in() {
  printf '#!/bin/sh\n' > "$1/tool"
  chmod 755 "$1/tool"
  printf '%s\n' "$2" > "$1/tool.source-sha256"
}
# check_state NAME DIR WANT EXPECTED
check_state() {
  local got
  got="$(streamdeck_heal_tool_state "$2/tool" "$2/tool.source-sha256" "$3")"
  if [[ "$got" == "$4" ]]; then
    pass "$1"
  else
    printf 'got: %s want: %s\n' "$got" "$4" >&2
    flunk "$1"
  fi
}
d="$(fixture current)"; tool_in "$d" "$want"
check_state "a regular executable built from the repo's source is current" "$d" "$want" current
d="$(fixture nonewline)"; tool_in "$d" "$want"; printf '%s' "$want" > "$d/tool.source-sha256"
check_state "a record without a final newline still reads as current" "$d" "$want" current
d="$(fixture missing)"
check_state "nothing at the tool is missing" "$d" "$want" missing
check_state "nothing at the tool is missing even when the source cannot be read" "$d" "" missing
d="$(fixture stale)"; tool_in "$d" "$other"
check_state "another source's sha256 is stale" "$d" "$want" stale
d="$(fixture nosource)"; tool_in "$d" "$want"
check_state "a tool with an unreadable repo source is unchecked, not current" "$d" "" unchecked
d="$(fixture link)"; tool_in "$d" "$want"; mv "$d/tool" "$d/real"; ln -s "$d/real" "$d/tool"
check_state "a link at the tool is broken" "$d" "$want" broken
d="$(fixture dir)"; mkdir "$d/tool"; printf '%s\n' "$want" > "$d/tool.source-sha256"
check_state "a directory at the tool is broken" "$d" "$want" broken
d="$(fixture noexec)"; tool_in "$d" "$want"; chmod 644 "$d/tool"
check_state "a tool without the execute bit is broken" "$d" "$want" broken
d="$(fixture norecord)"; tool_in "$d" "$want"; rm "$d/tool.source-sha256"
check_state "a tool without its record is broken" "$d" "$want" broken
d="$(fixture linkrecord)"; tool_in "$d" "$want"; mv "$d/tool.source-sha256" "$d/rec"; ln -s "$d/rec" "$d/tool.source-sha256"
check_state "a linked record is broken" "$d" "$want" broken
d="$(fixture emptyrecord)"; tool_in "$d" "$want"; : > "$d/tool.source-sha256"
check_state "an empty record is broken" "$d" "$want" broken
d="$(fixture badrecord)"; tool_in "$d" "$(printf '%s' "$want" | tr 'a-f' 'A-F')"
check_state "a record that is not one lowercase sha256 is broken" "$d" "$want" broken
d="$(fixture shortrecord)"; tool_in "$d" "${want:0:63}"
check_state "a record one digit short is broken" "$d" "$want" broken
# Counting characters instead of bytes (no LC_ALL=C in
# streamdeck_heal_tool_state) fails none of these cases: a record with a
# multibyte character is no sha256, so it is broken either way.
d="$(fixture tworecords)"; tool_in "$d" "$want"; printf '%s\n' "$other" >> "$d/tool.source-sha256"
check_state "a record with a second line after the sha256 is broken, not current" "$d" "$want" broken
d="$(fixture trailing)"; tool_in "$d" "$want"; printf '%sx' "$want" > "$d/tool.source-sha256"
check_state "a record with a character after the sha256 is broken" "$d" "$want" broken
d="$(fixture nulrecord)"; tool_in "$d" "$want"; printf '%s\0x\n' "$want" > "$d/tool.source-sha256"
check_state "a record with a NUL after the sha256 is broken, not current" "$d" "$want" broken
d="$(fixture nulend)"; tool_in "$d" "$want"; printf '%s\0' "$want" > "$d/tool.source-sha256"
check_state "a record that ends with a NUL right after the sha256 (65 bytes) is broken, not current" "$d" "$want" broken
d="$(fixture nulfirst)"; tool_in "$d" "$want"; printf '\0%s' "${want:0:63}" > "$d/tool.source-sha256"
check_state "a 64-byte record that starts with a NUL is broken" "$d" "$want" broken
d="$(fixture unreadable)"; tool_in "$d" "$want"; chmod 000 "$d/tool.source-sha256"
if [[ -r "$d/tool.source-sha256" ]]; then
  ok "test skipped: unreadable record (this user reads a mode-000 file)"
else
  check_state "an unreadable record is broken, not current" "$d" "$want" broken
  if [[ -z "$(streamdeck_heal_tool_state "$d/tool" "$d/tool.source-sha256" "$want" 2>&1 >/dev/null)" ]]; then
    pass "an unreadable record prints nothing on stderr"
  else
    flunk "an unreadable record must print nothing on stderr"
  fi
fi
d="$(fixture sealed)"; mkdir "$d/inner"; chmod 000 "$d/inner"
if [[ -x "$d/inner" ]]; then
  ok "test skipped: unsearchable directory (this user enters a mode-000 directory)"
else
  if [[ "$(streamdeck_heal_tool_state "$d/inner/tool" "$d/inner/tool.source-sha256" "$want")" == unchecked ]]; then
    pass "a tool under a directory that cannot be entered is unchecked, not missing"
  else
    flunk "a tool under a directory that cannot be entered must be unchecked"
  fi
fi
chmod 755 "$d/inner"

section "unit: report_streamdeck_heal_tool"
tool_path="/fixture/libexec/streamdeck-reenum"
build_step="        \$ $(shell_quote_safe "$DOTFILES_ROOT/scripts/streamdeck-heal-build.sh")"
# check_report NAME STATE EXPECT...
check_report() {
  local name="$1" out
  out="$( { report_streamdeck_heal_tool "$2" "$tool_path"; report_actions; } 2>&1)"
  shift 2
  if expect_report "$out" "$@"; then
    pass "$name"
  else
    flunk "$name"
  fi
}
check_report "current is ok, with no action" current \
  "[ok] Stream Deck heal: $tool_path is built from the repo's system/streamdeck-heal/reenum.c" \
  "[info] == next actions (0) =="
check_report "missing is a neutral item naming the build script, with no action" missing \
  "[info] - Stream Deck heal: the tool is not built (a person builds it, never chezmoi apply: $(shell_quote_safe "$DOTFILES_ROOT/scripts/streamdeck-heal-build.sh"); docs/streamdeck.md)" \
  "[info] == next actions (0) ==" ! "[warn]"
check_report "stale is an action to build again" stale \
  "[warn] Stream Deck heal: $tool_path was built from another source than the repo's system/streamdeck-heal/reenum.c — build it again" \
  "[info] == next actions (1) ==" "$build_step"
check_report "broken is an action to build again" broken \
  "[warn] Stream Deck heal: $tool_path is not as the build script leaves it (not a regular executable file, or its source record is missing or unreadable) — build it again" \
  "[info] == next actions (1) ==" "$build_step"
check_report "unchecked is a warning, never ok" unchecked \
  "[warn] Stream Deck heal not checked: $tool_path, or the repo's system/streamdeck-heal/reenum.c, could not be looked at" \
  "[info] == next actions (0) ==" ! "[ok] Stream Deck heal"

section "build script (fake uname / xcrun / clang)"
fake="$tmp/fakebin"
fstate="$tmp/fakestate"
mkdir -p "$fake" "$fstate"
printf 'Darwin\n' > "$fstate/uname"
cat > "$fake/uname" <<SH
#!/bin/sh
cat $(shell_single_quote "$fstate/uname")
SH
cat > "$fake/xcrun" <<SH
#!/bin/sh
[ -e $(shell_single_quote "$fstate/no-clang") ] && exit 1
[ "\$1" = --find ] && [ "\$2" = clang ] && { printf '%s\n' $(shell_single_quote "$fake/clang"); exit 0; }
if [ "\$1" = clang ]; then
  shift
  exec $(shell_single_quote "$fake/clang") "\$@"
fi
exit 97
SH
# Each build writes another tool (a build count in it) and keeps a copy of
# it, so a case can tell which build's tool is in place (sweep #716: one
# that kept the old tool and only renewed the record looked the same).
cat > "$fake/clang" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> $(shell_single_quote "$fstate/clang-calls")
[ -e $(shell_single_quote "$fstate/clang-fail") ] && exit 1
out=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) out="\$2"; shift ;; esac
  shift
done
n=\$(( \$(cat $(shell_single_quote "$fstate/clang-count") 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$n" > $(shell_single_quote "$fstate/clang-count")
printf '#!/bin/sh\necho built %s\n' "\$n" > "\$out"
cp "\$out" $(shell_single_quote "$fstate/last-built")
SH
# mv and chmod pass through to the real ones unless the case asks them to
# fail: mv only for the record's rename, chmod for any call.
real_mv="$(command -v mv)"
real_chmod="$(command -v chmod)"
cat > "$fake/mv" <<SH
#!/bin/sh
for last in "\$@"; do :; done
case "\$last" in
  *.source-sha256) [ -e $(shell_single_quote "$fstate/mv-record-fail") ] && exit 1 ;;
esac
exec $(shell_single_quote "$real_mv") "\$@"
SH
cat > "$fake/chmod" <<SH
#!/bin/sh
[ -e $(shell_single_quote "$fstate/chmod-fail") ] && exit 1
exec $(shell_single_quote "$real_chmod") "\$@"
SH
chmod +x "$fake/uname" "$fake/xcrun" "$fake/clang" "$fake/mv" "$fake/chmod"
bhome="$tmp/home"
btool="$bhome/.local/libexec/dotfiles/streamdeck-reenum"
brecord="$btool.source-sha256"
# build ARGS... — one run of the build script on the fixture HOME with the
# fakes first on PATH; sets build_rc and build_out.
build() {
  build_rc=0
  build_out="$(env -i PATH="$fake:$PATH" HOME="$bhome" TMPDIR="$tmp" "$build_script" "$@" 2>&1)" || build_rc=$?
}
reset_build() {
  rm -rf "$bhome" "$fstate/clang-fail" "$fstate/no-clang" "$fstate/clang-calls" \
    "$fstate/mv-record-fail" "$fstate/chmod-fail" "$tmp/outside" "$fstate/clang-count" "$fstate/last-built"
  printf 'Darwin\n' > "$fstate/uname"
  mkdir -p "$bhome"
}

reset_build
build
if [[ "$build_rc" -eq 0 && -f "$btool" && ! -L "$btool" && "$(file_mode "$btool")" == 755 \
  && "$(cat "$brecord")" == "$want" \
  && "$(streamdeck_heal_tool_state "$btool" "$brecord" "$want")" == current ]] \
  && cmp -s "$btool" "$fstate/last-built" \
  && grep -Fq -- "-Wall -Wextra -Werror -framework IOKit -framework CoreFoundation -o " "$fstate/clang-calls" \
  && grep -Fq -- "$source_file" "$fstate/clang-calls"; then
  pass "a build installs the tool (0755) and the source's sha256; doctor reads it as current"
else
  printf '%s\n' "$build_out" >&2
  flunk "a build must install the tool with mode 0755 and the record of the source's sha256 (rc $build_rc)"
fi
cp "$btool" "$tmp/first-tool"
printf 'old\n' > "$brecord"
build
if [[ "$build_rc" -eq 0 && "$(cat "$brecord")" == "$want" ]] \
  && cmp -s "$btool" "$fstate/last-built" && ! cmp -s "$btool" "$tmp/first-tool"; then
  pass "a second build replaces the tool itself (the new build's file) and the record"
else
  flunk "a second build must replace both the tool and the record, never the record alone (rc $build_rc)"
fi
if [[ -z "$(find "$bhome/.local/libexec/dotfiles" -name '*.new' -print)" ]]; then
  pass "no .new file is left behind"
else
  flunk "a build must leave no .new file behind"
fi

reset_build
build --check
if [[ "$build_rc" -eq 0 && ! -e "$bhome/.local" && -s "$fstate/clang-calls" ]]; then
  pass "--check compiles and installs nothing"
else
  printf '%s\n' "$build_out" >&2
  flunk "--check must compile and install nothing (rc $build_rc)"
fi

reset_build
printf 'Linux\n' > "$fstate/uname"
build
if [[ "$build_rc" -eq 1 && ! -e "$bhome/.local" && ! -e "$fstate/clang-calls" ]] && grep -Fq "macOS only" <<< "$build_out"; then
  pass "off macOS the build stops before compiling"
else
  flunk "off macOS the build must stop before compiling (rc $build_rc)"
fi

reset_build
: > "$fstate/no-clang"
build
if [[ "$build_rc" -eq 1 && ! -e "$bhome/.local" ]] && grep -Fq "no clang" <<< "$build_out"; then
  pass "without clang the build stops and names the Command Line Tools"
else
  flunk "without clang the build must stop (rc $build_rc)"
fi

reset_build
build
printf 'keep\n' > "$btool.marker"
cp "$btool" "$tmp/installed-tool"
: > "$fstate/clang-fail"
build
if [[ "$build_rc" -ne 0 ]] && cmp -s "$btool" "$tmp/installed-tool" && [[ "$(cat "$brecord")" == "$want" ]]; then
  pass "a failing compiler leaves the installed tool and its record as they were"
else
  flunk "a failing compiler must leave the installed tool and its record as they were (rc $build_rc)"
fi

reset_build
mkdir -p "$btool"
build
if [[ "$build_rc" -eq 1 && -d "$btool" && ! -e "$brecord" ]] && grep -Fq "is a directory or a link" <<< "$build_out"; then
  pass "a directory where the tool goes stays, and nothing is installed"
else
  flunk "a directory where the tool goes must stay as it was (rc $build_rc)"
fi
reset_build
mkdir -p "${btool%/*}"
ln -s "$tmp/elsewhere" "$brecord"
build
if [[ "$build_rc" -eq 1 && -L "$brecord" && ! -e "$tmp/elsewhere" && ! -e "$btool" ]]; then
  pass "a link where the record goes stays, and nothing is written through it"
else
  flunk "a link where the record goes must stay, with nothing written through it (rc $build_rc)"
fi

reset_build
mkdir -p "$tmp/outside"
ln -s "$tmp/outside" "$bhome/.local"
build
if [[ "$build_rc" -eq 1 && -z "$(find "$tmp/outside" -mindepth 1 -print)" ]] && grep -Fq "is a link or not a directory" <<< "$build_out"; then
  pass "a link at ~/.local stops the build, and nothing is written through it"
else
  flunk "a link at ~/.local must stop the build with nothing written through it (rc $build_rc)"
fi
reset_build
mkdir -p "$tmp/outside" "$bhome/.local/libexec"
ln -s "$tmp/outside" "$bhome/.local/libexec/dotfiles"
build
if [[ "$build_rc" -eq 1 && -z "$(find "$tmp/outside" -mindepth 1 -print)" ]]; then
  pass "a link at the tool's directory stops the build, and nothing is written through it"
else
  flunk "a link at the tool's directory must stop the build with nothing written through it (rc $build_rc)"
fi
reset_build
: > "$bhome/.local"
build
if [[ "$build_rc" -eq 1 && -f "$bhome/.local" && ! -s "$bhome/.local" ]]; then
  pass "a file at ~/.local stops the build and stays as it was"
else
  flunk "a file at ~/.local must stop the build and stay as it was (rc $build_rc)"
fi

reset_build
build
cp "$btool" "$tmp/installed-tool"
: > "$fstate/chmod-fail"
build
# The failed build compiled another tool (last-built); the old one stays.
if [[ "$build_rc" -ne 0 ]] && cmp -s "$btool" "$tmp/installed-tool" && ! cmp -s "$btool" "$fstate/last-built" \
  && [[ "$(cat "$brecord")" == "$want" ]] \
  && [[ -z "$(find "${btool%/*}" -name '*.new' -print)" ]]; then
  pass "a failure before the rename leaves no .new file, and the installed tool and record stay"
else
  find "${btool%/*}" -print >&2
  flunk "a failure before the rename must leave no .new file and keep the installed tool and record (rc $build_rc)"
fi
reset_build
build
: > "$fstate/mv-record-fail"
build
# The tool went in (the second build's file), then its record failed.
if [[ "$build_rc" -ne 0 && -f "$btool" && ! -e "$brecord" ]] && cmp -s "$btool" "$fstate/last-built" \
  && [[ -z "$(find "${btool%/*}" -name '*.new' -print)" ]] \
  && [[ "$(streamdeck_heal_tool_state "$btool" "$brecord" "$want")" == broken ]]; then
  pass "a failure after the tool's rename leaves no record and no .new file (doctor: broken, build again)"
else
  find "${btool%/*}" -print >&2
  flunk "a failure after the tool's rename must leave no record and no .new file (rc $build_rc)"
fi

reset_build
build --install
if [[ "$build_rc" -eq 2 && ! -e "$bhome/.local" ]]; then
  pass "an unknown argument is a usage error"
else
  flunk "an unknown argument must be a usage error (rc $build_rc)"
fi

section "launchd plist and wrapper (files)"
plist="$DOTFILES_ROOT/private_Library/private_LaunchAgents/local.dotfiles.streamdeck-heal.plist"
wrapper="$DOTFILES_ROOT/private_dot_config/dotfiles/executable_streamdeck-heal"
if sed -n 2p "$plist" | grep -Fq "Managed by chezmoi from kosako/dotfiles (streamdeck-heal module, #653)" \
  && sed -n 2p "$wrapper" | grep -Fq "Managed by chezmoi from kosako/dotfiles (streamdeck-heal module, #653)"; then
  pass "the plist and the wrapper carry the managed-by header"
else
  flunk "the plist and the wrapper must carry the managed-by header on line 2"
fi
if command -v python3 >/dev/null 2>&1; then
  plist_json="$(python3 -I -c 'import json, plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(json.dumps(plistlib.load(f), sort_keys=True, separators=(",", ":")))' "$plist" 2>&1)" || plist_json=""
  want_json='{"EnvironmentVariables":{"PATH":"/usr/bin:/bin:/usr/sbin:/sbin"},"Label":"local.dotfiles.streamdeck-heal","ProgramArguments":["/bin/sh","-c","exec \"$HOME/.config/dotfiles/streamdeck-heal\""],"RunAtLoad":true,"StartInterval":30}'
  if [[ "$plist_json" == "$want_json" ]]; then
    pass "the plist parses with exactly the pinned keys and values (every 30 seconds and at load)"
  else
    printf 'got: %s\n' "$plist_json" >&2
    flunk "the plist must parse with exactly the pinned keys and values"
  fi
else
  ok "test skipped: no python3 to parse the plist"
fi
if ! grep -Eq '/Users/|/home/' "$plist"; then
  pass "the plist holds no home path"
else
  flunk "the plist must hold no home path"
fi
if bash -n "$wrapper" && /bin/bash -n "$wrapper" && head -n 1 "$wrapper" | grep -Fxq '#!/bin/bash'; then
  pass "the wrapper is /bin/bash and parses under both shells"
else
  flunk "the wrapper must start with #!/bin/bash and parse"
fi

section "wrapper (fixture HOME, fake tool, osascript and sleep)"
# Some of the wrapper's checks are backed up by another one, so dropping one
# of these alone fails no case here (each was dropped and run for #736):
#   - stopping when the attempt cannot be recorded: the check on the history
#     file refuses first
#   - the log's size against the saved offset: the head checksum differs too
#   - the inode after the reads, in take and after the checksums (even both):
#     the checksum of the bytes before the offset, read again, differs too
whome="$tmp/whome"
wfake="$tmp/wfake"
wstate="$tmp/wstate"
mkdir -p "$wfake" "$wstate"
cat > "$wfake/osascript" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> $(shell_single_quote "$wstate/osascript-calls")
SH
cat > "$wfake/sleep" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> $(shell_single_quote "$wstate/sleep-calls")
SH
# tail passes through to the real one; when the case asks, it first
# replaces the app's log with a new file (a new inode) holding a failure.
real_tail="$(command -v tail)"
cat > "$wfake/tail" <<SH
#!/bin/sh
if [ -e $(shell_single_quote "$wstate/swap") ]; then
  rm -f $(shell_single_quote "$wstate/swap")
  mv $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.log") $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.1.log")
  printf '%s\n%s\n' $(shell_single_quote "2026-12-06T12:00:01.000+09:00  1-2 DeviceManager  inf CORE  waking up") $(shell_single_quote "2026-12-06T12:00:00.000+09:00  1-2 DeviceComm  err [SERIALX1234567]: Preheat  Read FW version: FAILED") > $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.log")
fi
if [ -e $(shell_single_quote "$wstate/cut") ]; then
  rm -f $(shell_single_quote "$wstate/cut")
  perl -e 'truncate(\$ARGV[0], 0) or die' $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.log")
  i=0
  printf '%s\n' $(shell_single_quote "2026-12-06T12:00:00.000+09:00  1-2 DeviceComm  err [SERIALX1234567]: Preheat  Read FW version: FAILED") >> $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.log")
  while [ "\$i" -lt 20 ]; do
    printf '%s\n' $(shell_single_quote "2026-12-06T12:00:01.000+09:00  1-2 DeviceManager  inf CORE  waking up") >> $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.log")
    i=\$((i + 1))
  done
fi
# rot2: read the file first (the rest of the log read last, at .2), then
# start a replacement: .2 to .3 and .1 to .2, the current log not moved yet.
if [ -e $(shell_single_quote "$wstate/rot2") ]; then
  for last in "\$@"; do :; done
  case "\$last" in
    *.2.log)
      rm -f $(shell_single_quote "$wstate/rot2")
      $(shell_single_quote "$real_tail") "\$@" > $(shell_single_quote "$wstate/tail-out")
      mv $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.2.log") $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.3.log")
      mv $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.1.log") $(shell_single_quote "$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.2.log")
      cat $(shell_single_quote "$wstate/tail-out")
      exit 0
      ;;
  esac
fi
exec $(shell_single_quote "$real_tail") "\$@"
SH
# mv passes through to the real one; when the case asks, right after the
# state is saved it makes the state directory read-only, so the stop file
# that comes next cannot be made (the history, already there, can still be
# appended to).
real_mv_w="$(command -v mv)"
cat > "$wfake/mv" <<SH
#!/bin/sh
$(shell_single_quote "$real_mv_w") "\$@" || exit \$?
for last in "\$@"; do :; done
case "\$last" in
  */streamdeck-heal.state)
    if [ -e $(shell_single_quote "$wstate/lock-after-save") ]; then
      rm -f $(shell_single_quote "$wstate/lock-after-save")
      chmod 555 "\${last%/*}"
    fi
    ;;
esac
exit 0
SH
chmod +x "$wfake/osascript" "$wfake/sleep" "$wfake/tail" "$wfake/mv"
wtool="$whome/.local/libexec/dotfiles/streamdeck-reenum"
wlog="$whome/Library/Logs/ElgatoStreamDeck/StreamDeck.log"
wsd="$whome/.local/state/dotfiles"
serial="SERIALX1234567"
fail_line="2026-12-06T12:00:00.000+09:00  1-2 DeviceComm                    err [$serial]: Preheat                          Read FW version: FAILED"
ok_line="2026-12-06T12:00:01.000+09:00  1-2 DeviceManager                 inf CORE                                               waking up"
# wreset — a fresh fixture HOME: the built tool (a fake that answers from
# files and logs its calls) and an app log with one ordinary line. The fake
# keeps the real tool's contract (system/streamdeck-heal/reenum.c): the
# device is 0x100, 0x200 once re-enumerated, 0x500 once swapped, and 0x300
# is a second one; `--reenumerate ID` re-enumerates only when ID is the one
# device on the bus (exit 4 otherwise, none on the bus too), and another
# number of arguments is a usage error (64; the real tool's own checks are
# in the real compiler's section). no-device makes the listing exit 3.
# Files in $wstate make it fail: list-rc (the listing exits with that
# code), list-empty (it names no device and exits 0), reenum-rc (the
# re-enumeration fails with that code), old-tool (a build from before the
# id: only a bare --reenumerate), add-after-list / swap-after-list /
# remove-after-list (a second device comes, the device is swapped, or it
# goes, right after the listing), and after-list-rc (every listing after
# the first prints the device's id, then exits with that code).
wreset() {
  if [[ -d "$whome" ]]; then
    chmod -R u+rwx "$whome" 2>/dev/null || true
  fi
  rm -rf "${whome:?}"
  rm -f "${wstate:?}/tool-calls" "${wstate:?}/no-device" "${wstate:?}/reenumerated" "${wstate:?}/two" \
    "${wstate:?}/osascript-calls" "${wstate:?}/sleep-calls" "${wstate:?}/swap" "${wstate:?}/cut" "${wstate:?}/rot2" \
    "${wstate:?}/list-rc" "${wstate:?}/list-empty" "${wstate:?}/reenum-rc" "${wstate:?}/old-tool" \
    "${wstate:?}/add-after-list" "${wstate:?}/swap-after-list" "${wstate:?}/swapped" "${wstate:?}/lock-after-save" \
    "${wstate:?}/remove-after-list" "${wstate:?}/after-list-rc" "${wstate:?}/listed"
  mkdir -p "${wtool%/*}" "${wlog%/*}"
  cat > "$wtool" <<SH
#!/bin/sh
w=$(shell_single_quote "$wstate")
printf '%s\n' "\$*" >> "\$w/tool-calls"
if [ -e "\$w/swapped" ]; then a=0x500; elif [ -e "\$w/reenumerated" ]; then a=0x200; else a=0x100; fi
if [ "\$1" = --reenumerate ]; then
  if [ -e "\$w/old-tool" ]; then
    [ \$# -eq 1 ] || { echo "usage: streamdeck-reenum [--reenumerate]" >&2; exit 64; }
    : > "\$w/reenumerated"
    exit 0
  fi
  [ \$# -eq 2 ] || exit 64
  if [ -e "\$w/no-device" ] || [ -e "\$w/two" ] || [ "\$2" != "\$a" ]; then echo "not the one device: \$2"; exit 4; fi
  if [ -e "\$w/reenum-rc" ]; then printf 'open: 0x0\nreenumerate: 0xe00002c0\n'; exit "\$(cat "\$w/reenum-rc")"; fi
  : > "\$w/reenumerated"
  printf 'open: 0x0\nreenumerate: 0x0\n'
  exit 0
fi
[ \$# -eq 0 ] || exit 64
[ -e "\$w/no-device" ] && { echo "no device"; exit 3; }
if [ -e "\$w/listed" ] && [ -e "\$w/after-list-rc" ]; then echo "found registry id \$a"; exit "\$(cat "\$w/after-list-rc")"; fi
: > "\$w/listed"
[ -e "\$w/list-rc" ] && { echo "match: 0xe00002bc"; exit "\$(cat "\$w/list-rc")"; }
[ -e "\$w/list-empty" ] && exit 0
[ -e "\$w/two" ] && echo "found registry id 0x300"
echo "found registry id \$a"
[ -e "\$w/add-after-list" ] && { rm -f "\$w/add-after-list"; : > "\$w/two"; }
[ -e "\$w/swap-after-list" ] && { rm -f "\$w/swap-after-list"; : > "\$w/swapped"; }
[ -e "\$w/remove-after-list" ] && { rm -f "\$w/remove-after-list"; : > "\$w/no-device"; }
exit 0
SH
  chmod 755 "$wtool"
  printf '%s\n' "$ok_line" > "$wlog"
}
# wrun — one run of the wrapper as launchd starts it: an empty environment
# but HOME and the plist's PATH (the fakes first).
wrun() {
  env -i HOME="$whome" PATH="$wfake:/usr/bin:/bin:/usr/sbin:/sbin" /bin/bash "$wrapper" >/dev/null 2>&1
}
calls() { cat "$wstate/tool-calls" 2>/dev/null || true; }
# reenumerated — whether the wrapper asked the tool to re-enumerate (with
# any argument); reenum_count — how many times.
reenumerated() { grep -Eq -- '^--reenumerate( |$)' "$wstate/tool-calls" 2>/dev/null; }
reenum_count() { grep -Ec -- '^--reenumerate( |$)' "$wstate/tool-calls" 2>/dev/null || true; }

wreset
rm -f "$wtool"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ ! -e "$wsd" && -z "$(calls)" ]]; then
  pass "without the built tool the wrapper does nothing (no state, no call)"
else
  flunk "without the built tool the wrapper must do nothing"
fi
wreset
rm -f "$wlog"
wrun
if [[ ! -e "$wsd/streamdeck-heal.state" && -z "$(calls)" ]]; then
  pass "without the app's log the wrapper does nothing"
else
  flunk "without the app's log the wrapper must do nothing"
fi

wreset
printf '%s\n' "$fail_line" >> "$wlog"
wrun
size="$(wc -c < "$wlog" | tr -d ' ')"
inode="$(ls -i "$wlog" | awk '{print $1}')"
if [[ "$(cut -d' ' -f1,2 "$wsd/streamdeck-heal.state")" == "$inode $size" && -z "$(calls)" && ! -e "$wsd/streamdeck-heal.log" ]]; then
  pass "the first run only notes where the log ends (a failure from before is not acted on)"
else
  flunk "the first run must only note where the log ends"
fi
printf '%s\n' "$fail_line" >> "$wlog"
wrun
size="$(wc -c < "$wlog" | tr -d ' ')"
if [[ "$(wc -l < "$wstate/tool-calls" | tr -d ' ')" == 3 && "$(sed -n 2p "$wstate/tool-calls")" == "--reenumerate 0x100" \
  && -z "$(sed -n 1p "$wstate/tool-calls")$(sed -n 3p "$wstate/tool-calls")" \
  && "$(cut -d' ' -f1,2 "$wsd/streamdeck-heal.state")" == "$inode $size" ]] \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ reenumerate before=0x100$' "$wsd/streamdeck-heal.log" \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ result rc=0 after=0x200$' "$wsd/streamdeck-heal.log" \
  && [[ "$(wc -l < "$wsd/streamdeck-heal.log" | tr -d ' ')" == 2 ]] \
  && ! grep -Fq "$serial" "$wsd/streamdeck-heal.log" && [[ "$(cat "$wstate/sleep-calls")" == 5 ]]; then
  pass "a new failure line: list, record the attempt, re-enumerate the listed id once, list again; the history has the ids and no serial"
else
  calls >&2
  cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
  flunk "a new failure line must re-enumerate once and record the ids without the serial"
fi
rm -f "$wstate/tool-calls"
wrun
if [[ -z "$(calls)" ]]; then
  pass "with nothing new in the log the wrapper calls nothing"
else
  flunk "with nothing new in the log the wrapper must call nothing"
fi
printf '%s\n' "$ok_line" >> "$wlog"
wrun
if [[ -z "$(calls)" ]]; then
  pass "new lines without a failure call nothing"
else
  flunk "new lines without a failure must call nothing"
fi
printf '%s\n' "2026-12-06T12:00:02.000+09:00  1-2 DeviceComm                    err [$serial]: SetFullRGB                       Ignore error: FAILED" >> "$wlog"
wrun
if [[ -z "$(calls)" ]]; then
  pass "another FAILED line (Ignore error) calls nothing; only the firmware read counts"
else
  flunk "only the firmware read's FAILED line may count"
fi

wreset
wrun
before_partial="$(wc -c < "$wlog" | tr -d ' ')"
printf '%s' "$fail_line" >> "$wlog"
wrun
if [[ -z "$(calls)" && "$(cut -d' ' -f2 "$wsd/streamdeck-heal.state")" == "$before_partial" ]]; then
  pass "a line still being written waits (the offset stays before it)"
else
  flunk "a line still being written must wait for the next run"
fi
printf '\n' >> "$wlog"
wrun
if reenumerated; then
  pass "the line, once finished, is acted on"
else
  flunk "the finished line must be acted on"
fi
wreset
wrun
printf '%s\n%s' "$ok_line" "$fail_line" >> "$wlog"
wrun
printf '\n' >> "$wlog"
wrun
if reenumerated; then
  pass "after whole lines, an unfinished line waits and is acted on once finished"
else
  flunk "an unfinished line after whole lines must wait, then be acted on"
fi

wreset
printf '%s\n%s\n' "$ok_line" "$ok_line" >> "$wlog"
wrun
mv "$wlog" "$wlog.1"
printf '%s\n%s\n%s\n%s\n' "$fail_line" "$ok_line" "$ok_line" "$ok_line" > "$wlog"
wrun
if reenumerated; then
  pass "a replaced log (another inode) is read from its start, even past the old offset"
else
  flunk "a replaced log must be read from its start"
fi
wreset
printf '%s\n%s\n%s\n' "$ok_line" "$ok_line" "$ok_line" >> "$wlog"
wrun
: > "$wlog"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if reenumerated; then
  pass "a log cut shorter than the offset is read from its start"
else
  flunk "a log cut shorter must be read from its start"
fi

wreset
mkdir -p "$wsd"
printf 'garbage\n' > "$wsd/streamdeck-heal.state"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
size="$(wc -c < "$wlog" | tr -d ' ')"
if [[ -z "$(calls)" && "$(cut -d' ' -f2 "$wsd/streamdeck-heal.state")" == "$size" ]]; then
  pass "a state that cannot be read starts again from where the log ends, acting on nothing"
else
  flunk "a state that cannot be read must start again from where the log ends"
fi

wreset
wrun
: > "$wstate/no-device"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if ! reenumerated && grep -Eq '^[0-9]+ [0-9TZ:-]+ no-device -$' "$wsd/streamdeck-heal.log"; then
  pass "no device on the bus: no re-enumeration, a no-device record"
else
  flunk "no device on the bus must not re-enumerate and must be recorded"
fi

wreset
wrun
now="$(date +%s)"
printf '%s 2026-01-01T00:00:00Z reenumerate before=-\n' "$((now - 100))" "$((now - 200))" "$((now - 300))" > "$wsd/streamdeck-heal.log"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ -e "$wsd/streamdeck-heal.stopped" ]] && ! reenumerated \
  && grep -Eq ' stopped after 3 re-enumerations in 30 minutes$' "$wsd/streamdeck-heal.log" \
  && grep -Fq 'Stream Deck heal stopped' "$wstate/osascript-calls" 2>/dev/null; then
  pass "a 4th failure within 30 minutes stops, records it and notifies, without re-enumerating"
else
  flunk "a 4th failure within 30 minutes must stop, record and notify without re-enumerating"
fi
rm -f "$wstate/osascript-calls" "$wstate/tool-calls"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ -z "$(calls)" && ! -e "$wstate/osascript-calls" ]]; then
  pass "while the stop file is there, a failure does nothing"
else
  flunk "while the stop file is there, a failure must do nothing"
fi
wreset
wrun
now="$(date +%s)"
printf '%s 2026-01-01T00:00:00Z reenumerate before=-\n' "$((now - 4000))" "$((now - 5000))" "$((now - 6000))" > "$wsd/streamdeck-heal.log"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if reenumerated && [[ ! -e "$wsd/streamdeck-heal.stopped" ]]; then
  pass "re-enumerations older than 30 minutes do not count toward the stop"
else
  flunk "re-enumerations older than 30 minutes must not count toward the stop"
fi

wreset
mv "$wtool" "$wtool.real"
ln -s "$wtool.real" "$wtool"
wrun
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ -z "$(calls)" ]]; then
  pass "a link in the tool's place is not run"
else
  flunk "a link in the tool's place must not be run"
fi

# Codex review, PR #691: the limit must hold when the history cannot be read
# or written, a state that cannot be saved stops the run, more than one
# device stops it, and a NUL or an unfinished line does not move the offset
# past a failure line.
wreset
wrun
: > "$wstate/two"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if ! reenumerated && grep -Eq '^[0-9]+ [0-9TZ:-]+ several-devices count=2$' "$wsd/streamdeck-heal.log"; then
  pass "two devices on the bus: no re-enumeration (one may be fine), a several-devices record"
else
  flunk "with two devices the wrapper must not re-enumerate, and must record it"
fi
wreset
wrun
mkdir "$wsd/streamdeck-heal.log"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if ! reenumerated; then
  pass "a history that is no regular file: the count is unknown, nothing is re-enumerated"
else
  flunk "a history that is no regular file must stop the re-enumeration"
fi
wreset
wrun
now="$(date +%s)"
printf '%s 2026-01-01T00:00:00Z reenumerate before=0x100\n' "$((now - 100))" "$((now - 200))" "$((now - 300))" > "$wsd/streamdeck-heal.log"
chmod 444 "$wsd/streamdeck-heal.log"
printf '%s\n' "$fail_line" >> "$wlog"
if [[ -w "$wsd/streamdeck-heal.log" ]]; then
  ok "test skipped: unwritable history (this user writes a mode-444 file)"
else
  wrun
  if ! reenumerated; then
    pass "a history the attempt cannot be appended to: nothing is re-enumerated"
  else
    flunk "a history the attempt cannot be appended to must stop the re-enumeration"
  fi
  # Sweep #715 (U4-F03): doctor, on the same history, tells why, and its
  # step keeps the attempts: after it, the waiting failure line meets the 3
  # attempts of the last 30 minutes and stops, with no 4th re-enumeration.
  sd_out="$( { report_streamdeck_heal_history "$wsd/streamdeck-heal.stopped" "$wsd/streamdeck-heal.log"; report_actions; } 2>&1)"
  if expect_report "$sd_out" \
    "[warn] Stream Deck heal history cannot be written by this user, so the wrapper re-enumerates nothing (it records each attempt there before the tool runs): give the write permission back, which keeps the attempts it counts" \
    "[info] == next actions (1) ==" \
    "        \$ chmod u+w $(shell_quote_safe "$wsd/streamdeck-heal.log")" ! "mv "; then
    pass "doctor reports the history the wrapper cannot append to as an action to give the write permission back"
  else
    flunk "doctor must report the history the wrapper cannot append to, with a step that keeps its lines"
  fi
  chmod u+w "$wsd/streamdeck-heal.log"
  wrun
  if ! reenumerated && [[ -e "$wsd/streamdeck-heal.stopped" ]] \
    && grep -Eq ' stopped after 3 re-enumerations in 30 minutes$' "$wsd/streamdeck-heal.log"; then
    pass "after doctor's step the attempts still count: the waiting failure line stops, with no 4th re-enumeration"
  else
    cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
    flunk "after doctor's step the attempts must still count toward the limit"
  fi
fi
chmod 644 "$wsd/streamdeck-heal.log"
wreset
wrun
: > "$wsd/streamdeck-heal.log"
chmod 000 "$wsd/streamdeck-heal.log"
printf '%s\n' "$fail_line" >> "$wlog"
if [[ -r "$wsd/streamdeck-heal.log" ]]; then
  ok "test skipped: unreadable history (this user reads a mode-000 file)"
else
  wrun
  if ! reenumerated; then
    pass "a history that cannot be read: the count is unknown, nothing is re-enumerated"
  else
    flunk "a history that cannot be read must stop the re-enumeration"
  fi
fi
chmod 644 "$wsd/streamdeck-heal.log"
wreset
wrun
saved="$(cat "$wsd/streamdeck-heal.state")"
mkdir "$wsd/streamdeck-heal.state.new"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if ! reenumerated && [[ "$(cat "$wsd/streamdeck-heal.state")" == "$saved" ]]; then
  pass "a state that cannot be saved: nothing is re-enumerated, and the next run reads the lines again"
else
  flunk "a state that cannot be saved must stop the run before the tool"
fi
rmdir "$wsd/streamdeck-heal.state.new"
wrun
if [[ "$(reenum_count)" == 1 ]]; then
  pass "once the state can be saved, the same failure line is acted on once (the attempt cut short still counts toward the limit)"
else
  flunk "once the state can be saved, the failure line must be acted on once"
fi

wreset
wrun
printf '%s\n' "$ok_line" >> "$wlog"
# The NUL bytes come after the mark: a count that dropped them would move the
# offset past it.
printf '%s' "$fail_line" >> "$wlog"
head -c 300 /dev/zero >> "$wlog"
wrun
printf '\n' >> "$wlog"
wrun
if reenumerated; then
  pass "an unfinished line holding NUL bytes waits whole, and is acted on once finished"
else
  flunk "an unfinished line holding NUL bytes must not move the offset into it"
fi

wreset
wrun
# A whole line with NUL bytes before the mark: a count that dropped them
# would leave the offset inside the line, and the next run would read the
# mark again.
printf '%s' "2026-12-06T12:00:00.000+09:00  1-2 DeviceComm  err " >> "$wlog"
head -c 300 /dev/zero >> "$wlog"
printf '%s\n' ": Preheat  Read FW version: FAILED" >> "$wlog"
wrun
printf '%s\n' "$ok_line" >> "$wlog"
wrun
if [[ "$(grep -c ' reenumerate ' "$wsd/streamdeck-heal.log" 2>/dev/null)" == 1 ]]; then
  pass "a whole line holding NUL bytes is acted on once (the offset passes the whole line)"
else
  flunk "a whole line holding NUL bytes must be acted on once"
fi
wreset
printf '%s' "$fail_line" >> "$wlog"
wrun
printf '\n' >> "$wlog"
wrun
if reenumerated; then
  pass "a failure line still being written at the first run is acted on once finished"
else
  flunk "the first run must stop before an unfinished line"
fi

# Codex review, PR #691 (round 2): a corrupt history line stops the count,
# the lines wait while the history cannot be used, and a log replaced while
# it is read waits for the next run (one re-enumeration in all).
wreset
wrun
now="$(date +%s)"
printf '%s 2026-01-01T00:00:00Z reenumerate before=-\n%s garbled\n' "$((now - 100))" "$((now - 50))" > "$wsd/streamdeck-heal.log"
saved="$(cat "$wsd/streamdeck-heal.state")"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if ! reenumerated && [[ "$(cat "$wsd/streamdeck-heal.state")" == "$saved" ]]; then
  pass "a history line this job does not write: nothing is re-enumerated, and the lines wait"
else
  flunk "a corrupt history line must stop the re-enumeration and leave the offset"
fi
printf '%s 2026-01-01T00:00:00Z reenumerate before=-\n' "$((now - 100))" > "$wsd/streamdeck-heal.log"
wrun
if reenumerated; then
  pass "once the history is whole again, the waiting failure line is acted on"
else
  flunk "once the history is whole again, the waiting failure line must be acted on"
fi
wreset
wrun
: > "$wsd/streamdeck-heal.log"
chmod 000 "$wsd/streamdeck-heal.log"
printf '%s\n' "$fail_line" >> "$wlog"
if [[ -r "$wsd/streamdeck-heal.log" ]]; then
  ok "test skipped: unreadable history (this user reads a mode-000 file)"
else
  wrun
  chmod 644 "$wsd/streamdeck-heal.log"
  wrun
  if reenumerated; then
    pass "a failure line seen while the history could not be read is acted on once it can"
  else
    flunk "a failure line seen while the history could not be read must wait, then be acted on"
  fi
fi
chmod 644 "$wsd/streamdeck-heal.log" 2>/dev/null || true

wreset
wrun
saved="$(cat "$wsd/streamdeck-heal.state")"
printf '%s\n' "$ok_line" >> "$wlog"
# The fake tail replaces the log (a new inode holding a failure line) just
# before it reads it.
: > "$wstate/swap"
wrun
if [[ -z "$(calls)" && "$(cat "$wsd/streamdeck-heal.state")" == "$saved" && ! -e "$wstate/swap" ]]; then
  pass "a log replaced while it is read: nothing is acted on, and the offset stays"
else
  flunk "a log replaced while it is read must leave nothing acted on and the offset as it was"
fi
wrun
wrun
if [[ "$(reenum_count)" == 1 ]]; then
  pass "the replaced log is then read from its start, and its failure line is acted on once"
else
  flunk "the replaced log's failure line must be acted on exactly once"
fi

# Codex review, PR #691 (round 3): each history line must be exactly one
# this job writes, the log's lines never go to a file, and a log cut and
# written again in place past the offset is read from its start.
wreset
wrun
now="$(date +%s)"
printf '%s 2026-01-01T00:00:00Z reenumeratf before=-\n' "$((now - 100))" > "$wsd/streamdeck-heal.log"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if ! reenumerated; then
  pass "a history line whose kind is broken by one letter: the count is unknown, nothing is re-enumerated"
else
  flunk "a history line of an unknown kind must stop the re-enumeration"
fi
wreset
wrun
printf '%s 2026-01-01T00:00:00Z reenumerate before=0x1x\n' "$((now - 100))" > "$wsd/streamdeck-heal.log"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if ! reenumerated; then
  pass "an attempt line whose ids are not ids: nothing is re-enumerated"
else
  flunk "an attempt line of the wrong shape must stop the re-enumeration"
fi
wreset
wrun
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if reenumerated && [[ -z "$(find "$wsd" -name '*chunk*' -print)" ]] \
  && ! grep -rqF "$serial" "$wsd" && ! grep -rqF "$serial" "$wstate/sleep-calls" 2>/dev/null; then
  pass "no file under the state directory holds the app's log (its serial number)"
else
  find "$wsd" -type f -print >&2
  flunk "the app's log lines must never be written to a file"
fi

wreset
printf '%s\n%s\n%s\n%s\n' "$ok_line" "$ok_line" "$ok_line" "$ok_line" >> "$wlog"
wrun
old_offset="$(cut -d' ' -f2 "$wsd/streamdeck-heal.state")"
inode_before="$(ls -i "$wlog" | awk '{print $1}')"
# Cut in place (the same inode), then written again past the old offset,
# the failure line near its start.
: > "$wlog"
printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$fail_line" "$ok_line" "$ok_line" "$ok_line" "$ok_line" "$ok_line" >> "$wlog"
size="$(wc -c < "$wlog" | tr -d ' ')"
if [[ "$(ls -i "$wlog" | awk '{print $1}')" != "$inode_before" || "$size" -le "$old_offset" ]]; then
  ok "test skipped: the fixture log did not keep its inode or grow past the offset"
else
  wrun
  if reenumerated; then
    pass "a log cut and written again in place past the offset is read from its start (the head checksum differs)"
  else
    flunk "a log cut and written again in place past the offset must be read from its start"
  fi
fi

# Codex review, PR #691 (round 4): the checksum covers every byte before the
# offset, and a cut in place while the log is read leaves nothing done.
if command -v perl >/dev/null 2>&1; then
  wreset
  i=0
  while [[ "$i" -lt 50 ]]; do
    printf '%s\n' "$ok_line" >> "$wlog"
    i=$((i + 1))
  done
  wrun
  old_offset="$(cut -d' ' -f2 "$wsd/streamdeck-heal.state")"
  # Cut in place past the first 4096 bytes, then written again: the failure
  # line lands before the old offset, and more lines go past it.
  perl -e 'truncate($ARGV[0], 5000) or die' "$wlog"
  printf '\n%s\n' "$fail_line" >> "$wlog"
  i=0
  while [[ "$i" -lt 20 ]]; do
    printf '%s\n' "$ok_line" >> "$wlog"
    i=$((i + 1))
  done
  size="$(wc -c < "$wlog" | tr -d ' ')"
  if [[ "$size" -le "$old_offset" || "$old_offset" -le 5000 ]]; then
    ok "test skipped: the fixture log did not grow past the offset"
  else
    wrun
    if reenumerated; then
      pass "a log cut in place past its first 4096 bytes and written again is read from its start"
    else
      flunk "a log cut in place past its first 4096 bytes must be read from its start"
    fi
  fi

  wreset
  i=0
  while [[ "$i" -lt 10 ]]; do
    printf '%s\n' "$ok_line" >> "$wlog"
    i=$((i + 1))
  done
  wrun
  saved="$(cat "$wsd/streamdeck-heal.state")"
  printf '%s\n' "$ok_line" >> "$wlog"
  # The fake tail cuts the log in place (the same inode) and writes it
  # again, a failure line first, just before it reads it.
  : > "$wstate/cut"
  wrun
  if [[ -z "$(calls)" && "$(cat "$wsd/streamdeck-heal.state")" == "$saved" && ! -e "$wstate/cut" ]]; then
    pass "a log cut in place while it is read: nothing is acted on, and the offset stays"
  else
    flunk "a log cut in place while it is read must leave nothing acted on and the offset as it was"
  fi
  wrun
  wrun
  if [[ "$(reenum_count)" == 1 ]]; then
    pass "the log cut in place is then read from its start, and its failure line is acted on once"
  else
    flunk "the failure line of the log cut in place must be acted on exactly once"
  fi
else
  ok "test skipped: no perl to cut a file in place"
fi

# Codex review, PR #691 (round 5): a failure line written to the log after
# the last run, the log then replaced (the app renames it to
# StreamDeck.1.log when it starts again) before the next run, is still
# acted on, once; a replaced log that is gone or not the one the offset was
# taken in is not read.
wreset
wrun
printf '%s\n' "$fail_line" >> "$wlog"
mv "$wlog" "${wlog%.log}.1.log"
printf '%s\n' "$ok_line" > "$wlog"
wrun
wrun
if [[ "$(reenum_count)" == 1 ]]; then
  pass "a failure line only in the replaced log (StreamDeck.1.log) is acted on, once"
else
  flunk "a failure line only in the replaced log must be acted on exactly once"
fi
wreset
wrun
printf '%s' "$fail_line" >> "$wlog"
mv "$wlog" "${wlog%.log}.1.log"
printf '%s\n' "$ok_line" > "$wlog"
wrun
if reenumerated; then
  pass "an unfinished last failure line in the replaced log is read too (nothing writes to it any more)"
else
  flunk "the replaced log's unfinished last line must be read"
fi
wreset
wrun
printf '%s\n' "$fail_line" >> "$wlog"
mv "$wlog" "${wlog%.log}.2.log"
printf '%s\n' "$ok_line" > "$wlog"
wrun
if reenumerated; then
  pass "the replaced log is found by its inode among the numbered logs (StreamDeck.2.log)"
else
  flunk "the replaced log must be found by its inode"
fi
wreset
wrun
printf '%s\n' "$fail_line" >> "$wlog"
rm -f "$wlog"
printf '%s\n' "$ok_line" > "$wlog"
wrun
if ! reenumerated && [[ "$(cut -d' ' -f1 "$wsd/streamdeck-heal.state")" == "$(ls -i "$wlog" | awk '{print $1}')" ]]; then
  pass "a replaced log that is gone is not read, and the new log is followed"
else
  flunk "a replaced log that is gone must not be read"
fi
wreset
printf '%s\n%s\n' "$ok_line" "$ok_line" >> "$wlog"
wrun
mv "$wlog" "${wlog%.log}.1.log"
# The replaced log written over before the offset: not the file the offset
# was taken in.
printf '%s\n%s\n%s\n' "$fail_line" "$ok_line" "$fail_line" > "${wlog%.log}.1.log.tmp"
cat "${wlog%.log}.1.log.tmp" > "${wlog%.log}.1.log"
rm -f "${wlog%.log}.1.log.tmp"
printf '%s\n' "$ok_line" > "$wlog"
wrun
if ! reenumerated; then
  pass "a replaced log whose bytes before the offset changed is not read"
else
  flunk "a replaced log whose bytes before the offset changed must not be read"
fi

# Codex review, PR #691 (round 6): two replacements between runs. The log
# the last run read (A) ends as StreamDeck.2.log, the one between (B, with
# the only failure line) as StreamDeck.1.log, and the current one (C) has
# none: B is read whole, and the failure is acted on once.
wreset
wrun
mv "$wlog" "${wlog%.log}.1.log"
printf '%s\n%s\n' "$ok_line" "$fail_line" > "$wlog"
mv "${wlog%.log}.1.log" "${wlog%.log}.2.log"
mv "$wlog" "${wlog%.log}.1.log"
printf '%s\n' "$ok_line" > "$wlog"
wrun
wrun
if [[ "$(reenum_count)" == 1 ]]; then
  pass "a failure only in the log between two replacements (StreamDeck.1.log, the last read one at .2) is acted on, once"
else
  flunk "a failure only in the log between two replacements must be acted on exactly once"
fi
# A log older than the one the last run read is not read: its failures were
# seen before (or are from before the first run).
wreset
printf '%s\n' "$fail_line" > "${wlog%.log}.1.log"
wrun
mv "${wlog%.log}.1.log" "${wlog%.log}.2.log"
mv "$wlog" "${wlog%.log}.1.log"
printf '%s\n' "$ok_line" > "$wlog"
wrun
if ! reenumerated; then
  pass "a log older than the one the last run read is not read"
else
  flunk "a log older than the one the last run read must not be read"
fi

# Codex review, PR #691 (round 7): a replacement that runs while the old
# logs are read. A (read last) is at .2, B (the failure) at .1, C current.
# Right after A's rest is read, the app starts to replace again: A to .3, B
# to .2, and .1 is empty for a moment (C not moved yet). Nothing is done
# that run, the offset stays, and once the replacement is over, B is read
# and the failure acted on once.
wreset
wrun
saved="$(cat "$wsd/streamdeck-heal.state")"
mv "$wlog" "${wlog%.log}.1.log"
printf '%s\n%s\n' "$ok_line" "$fail_line" > "$wlog"
mv "${wlog%.log}.1.log" "${wlog%.log}.2.log"
mv "$wlog" "${wlog%.log}.1.log"
printf '%s\n' "$ok_line" > "$wlog"
: > "$wstate/rot2"
wrun
if ! reenumerated && [[ "$(cat "$wsd/streamdeck-heal.state")" == "$saved" && ! -e "$wstate/rot2" ]]; then
  pass "a replacement while the old logs are read: nothing is acted on, and the offset stays"
else
  flunk "a replacement while the old logs are read must leave nothing acted on and the offset as it was"
fi
# The app finishes the replacement: C to .1, a new current log.
mv "$wlog" "${wlog%.log}.1.log"
printf '%s\n' "$ok_line" > "$wlog"
wrun
wrun
if [[ "$(reenum_count)" == 1 ]]; then
  pass "after the replacement, the log between (now .2) is read and its failure acted on once"
else
  flunk "after the replacement, the failure of the log between must be acted on exactly once"
fi

# Sweep #714: the tool is given the registry id the listing showed, so a
# device added or swapped in right after the listing is not re-enumerated
# (the tool exits 4), and a tool built before that refuses the id (usage,
# 64). Sweep #716 (U5-F05): a listing that fails and a re-enumeration that
# fails are recorded with their codes, and only the attempt counts toward
# the limit. Sweep #715 (U2-F04): a stop file that cannot be made is not
# reported as a stop.
# call_list — the tool's calls, one per line, joined with "|".
call_list() { paste -s -d '|' - < "$wstate/tool-calls" 2>/dev/null || true; }
wreset
wrun
: > "$wstate/add-after-list"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ "$(call_list)" == "|--reenumerate 0x100|" && ! -e "$wstate/reenumerated" ]] \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ reenumerate before=0x100$' "$wsd/streamdeck-heal.log" \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ result rc=4 after=0x300,0x100$' "$wsd/streamdeck-heal.log" \
  && ! grep -Fq 'several-devices' "$wsd/streamdeck-heal.log"; then
  pass "a second device that comes after the listing: the tool gets the listed id only, and re-enumerates nothing (rc=4)"
else
  call_list >&2
  cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
  flunk "a second device that comes after the listing must not be re-enumerated"
fi
wreset
wrun
: > "$wstate/swap-after-list"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ "$(call_list)" == "|--reenumerate 0x100|" && ! -e "$wstate/reenumerated" ]] \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ reenumerate before=0x100$' "$wsd/streamdeck-heal.log" \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ result rc=4 after=0x500$' "$wsd/streamdeck-heal.log"; then
  pass "a device swapped after the listing: the record names the listed one, and nothing is re-enumerated (rc=4)"
else
  call_list >&2
  cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
  flunk "a device swapped after the listing must not be re-enumerated"
fi
wreset
wrun
: > "$wstate/remove-after-list"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ "$(call_list)" == "|--reenumerate 0x100|" && ! -e "$wstate/reenumerated" ]] \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ reenumerate before=0x100$' "$wsd/streamdeck-heal.log" \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ result rc=4 after=-$' "$wsd/streamdeck-heal.log"; then
  pass "a device gone after the listing: nothing is re-enumerated (rc=4, as for a device that is not the one)"
else
  call_list >&2
  cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
  flunk "a device gone after the listing must not be re-enumerated, and must be recorded as rc=4"
fi
wreset
wrun
: > "$wstate/old-tool"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ "$(call_list)" == "|--reenumerate 0x100|" && ! -e "$wstate/reenumerated" ]] \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ result rc=64 after=0x100$' "$wsd/streamdeck-heal.log"; then
  pass "a tool built before the id refuses it (usage, rc=64), and nothing is re-enumerated"
else
  call_list >&2
  cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
  flunk "a tool built before the id must re-enumerate nothing"
fi

# The listing after the re-enumeration fails having printed an id: the
# result keeps the re-enumeration's code and no ids, and the listing's own
# failure follows it (sweep #715 review).
for after_case in "0:" "1:1"; do
  wreset
  wrun
  printf '2' > "$wstate/after-list-rc"
  reenum_want="${after_case%%:*}"
  [[ -n "${after_case#*:}" ]] && printf '%s' "${after_case#*:}" > "$wstate/reenum-rc"
  printf '%s\n' "$fail_line" >> "$wlog"
  wrun
  if [[ "$(call_list)" == "|--reenumerate 0x100|" ]] \
    && [[ "$(sed -n '2,$p' "$wsd/streamdeck-heal.log" | cut -d' ' -f3-)" == "result rc=$reenum_want after=-"$'\n'"list-failed rc=2" ]] \
    && ! grep -Eq ' result rc=[0-9]+ after=0x' "$wsd/streamdeck-heal.log"; then
    pass "a listing after the re-enumeration that fails (rc=2, an id printed): result rc=$reenum_want after=-, then list-failed rc=2"
  else
    cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
    flunk "a listing after the re-enumeration that fails must not be taken as the ids after (re-enumeration rc $reenum_want)"
  fi
done
for list_rc in 1 2; do
  wreset
  wrun
  printf '%s' "$list_rc" > "$wstate/list-rc"
  printf '%s\n' "$fail_line" >> "$wlog"
  wrun
  size="$(wc -c < "$wlog" | tr -d ' ')"
  if [[ "$(call_list)" == "" && "$(wc -l < "$wstate/tool-calls" | tr -d ' ')" == 1 ]] \
    && grep -Eq "^[0-9]+ [0-9TZ:-]+ list-failed rc=$list_rc\$" "$wsd/streamdeck-heal.log" \
    && ! grep -Fq ' reenumerate ' "$wsd/streamdeck-heal.log" \
    && [[ "$(cut -d' ' -f2 "$wsd/streamdeck-heal.state")" == "$size" ]]; then
    pass "a listing that fails with exit $list_rc: list-failed rc=$list_rc, no attempt, and the line is passed"
  else
    calls >&2
    cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
    flunk "a listing that fails with exit $list_rc must be recorded as list-failed, with no attempt"
  fi
done
wreset
wrun
: > "$wstate/list-empty"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if ! reenumerated && grep -Eq '^[0-9]+ [0-9TZ:-]+ list-failed rc=0$' "$wsd/streamdeck-heal.log" \
  && ! grep -Fq ' reenumerate ' "$wsd/streamdeck-heal.log"; then
  pass "a listing that exits 0 but names no device: no id to give, list-failed rc=0, nothing re-enumerated"
else
  calls >&2
  flunk "a listing that names no device must not re-enumerate"
fi
# A failed listing is no attempt: with 2 attempts in the last 30 minutes,
# one, then a failure line with the device listed, re-enumerates (the 3rd),
# and does not stop.
wreset
wrun
now="$(date +%s)"
printf '%s 2026-01-01T00:00:00Z reenumerate before=0x100\n' "$((now - 100))" "$((now - 200))" > "$wsd/streamdeck-heal.log"
printf '1' > "$wstate/list-rc"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
rm -f "$wstate/list-rc"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ "$(reenum_count)" == 1 && ! -e "$wsd/streamdeck-heal.stopped" ]] \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ list-failed rc=1$' "$wsd/streamdeck-heal.log"; then
  pass "a failed listing does not count toward the limit (the next failure re-enumerates, without a stop)"
else
  cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
  flunk "a failed listing must not count toward the limit"
fi
# A failed re-enumeration is an attempt: with 2 before it, the next failure
# stops without calling the tool again.
wreset
wrun
now="$(date +%s)"
printf '%s 2026-01-01T00:00:00Z reenumerate before=0x100\n' "$((now - 100))" "$((now - 200))" > "$wsd/streamdeck-heal.log"
printf '1' > "$wstate/reenum-rc"
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ "$(reenum_count)" == 1 && ! -e "$wstate/reenumerated" ]] \
  && grep -Eq '^[0-9]+ [0-9TZ:-]+ result rc=1 after=0x100$' "$wsd/streamdeck-heal.log"; then
  pass "a re-enumeration that fails is recorded with its code (result rc=1, the id unchanged)"
else
  cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
  flunk "a re-enumeration that fails must be recorded with its code"
fi
printf '%s\n' "$fail_line" >> "$wlog"
wrun
if [[ "$(reenum_count)" == 1 && -e "$wsd/streamdeck-heal.stopped" ]] \
  && grep -Eq ' stopped after 3 re-enumerations in 30 minutes$' "$wsd/streamdeck-heal.log"; then
  pass "a failed re-enumeration counts toward the limit (the next failure stops)"
else
  cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
  flunk "a failed re-enumeration must count toward the limit"
fi

# The stop file cannot be made (the fake mv makes the state directory
# read-only right after the state is saved): neither the record nor the
# notification says it stopped, doctor warns, and the next failure line,
# while the 3 attempts are still in the last 30 minutes, stops.
mkdir -p "$tmp/rodir"
chmod 555 "$tmp/rodir"
if [[ -w "$tmp/rodir" ]]; then
  ok "test skipped: stop file that cannot be made (this user writes in a mode-555 directory)"
else
  wreset
  wrun
  now="$(date +%s)"
  printf '%s 2026-01-01T00:00:00Z reenumerate before=0x100\n' "$((now - 100))" "$((now - 200))" "$((now - 300))" > "$wsd/streamdeck-heal.log"
  : > "$wstate/lock-after-save"
  printf '%s\n' "$fail_line" >> "$wlog"
  wrun
  chmod 755 "$wsd"
  if [[ ! -e "$wsd/streamdeck-heal.stopped" && ! -e "$wstate/lock-after-save" ]] && ! reenumerated \
    && grep -Eq '^[0-9]+ [0-9TZ:-]+ stop-failed after 3 re-enumerations in 30 minutes$' "$wsd/streamdeck-heal.log" \
    && ! grep -Fq ' stopped ' "$wsd/streamdeck-heal.log" \
    && grep -Fq 'Stream Deck heal could not stop' "$wstate/osascript-calls" 2>/dev/null \
    && ! grep -Fq 'Stream Deck heal stopped' "$wstate/osascript-calls" 2>/dev/null; then
    pass "a stop file that cannot be made: stop-failed is recorded and notified, never stopped"
  else
    cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
    flunk "a stop file that cannot be made must not be recorded or notified as a stop"
  fi
  sd_out="$( { report_streamdeck_heal_history "$wsd/streamdeck-heal.stopped" "$wsd/streamdeck-heal.log"; report_actions; } 2>&1)"
  if expect_report "$sd_out" \
    "~[warn] Stream Deck heal could not stop: its last record says the stop file could not be made, so the wrapper is not stopped" \
    "[info] == next actions (0) ==" ! "Stream Deck heal stopped"; then
    pass "doctor warns that the wrapper could not stop, with no stop action"
  else
    flunk "doctor must warn that the wrapper could not stop"
  fi
  rm -f "$wstate/osascript-calls"
  printf '%s\n' "$fail_line" >> "$wlog"
  wrun
  if [[ -e "$wsd/streamdeck-heal.stopped" ]] && ! reenumerated \
    && grep -Eq ' stopped after 3 re-enumerations in 30 minutes$' "$wsd/streamdeck-heal.log" \
    && grep -Fq 'Stream Deck heal stopped' "$wstate/osascript-calls" 2>/dev/null; then
    pass "once the stop file can be made, the next failure line within the limit stops (the stop-failed line is one this job writes)"
  else
    cat "$wsd/streamdeck-heal.log" >&2 2>/dev/null || true
    flunk "once the stop file can be made, the next failure line within the limit must stop"
  fi
fi
chmod 755 "$tmp/rodir"

section "unit: report_streamdeck_heal_history"
hdir="$tmp/history"
mkdir -p "$hdir"
# check_history NAME EXPECT... — the report for $hdir/stopped and $hdir/log.
check_history() {
  local name="$1" out
  out="$( { report_streamdeck_heal_history "$hdir/stopped" "$hdir/log"; report_actions; } 2>&1)"
  shift
  if expect_report "$out" "$@"; then
    pass "$name"
  else
    flunk "$name"
  fi
}
check_history "no history is a neutral item" \
  "[info] - Stream Deck heal: nothing re-enumerated yet (no $hdir/log)" "[info] == next actions (0) =="
: > "$hdir/log"
check_history "an empty history is a neutral item" \
  "[info] - Stream Deck heal: nothing re-enumerated yet ($hdir/log is empty)"
printf '1765000000 2026-12-06T03:00:00Z reenumerate before=0x100\n1765000005 2026-12-06T03:00:05Z result rc=0 after=0x200\n1765000100 2026-12-06T03:01:40Z no-device -\n' > "$hdir/log"
check_history "the last record is shown without its epoch" \
  "[info] - Stream Deck heal: last record: 2026-12-06T03:01:40Z no-device -" "[info] == next actions (0) =="
printf 'something else\n' >> "$hdir/log"
check_history "a last line this job does not write is an action to move the history aside" \
  "[warn] Stream Deck heal history has a line this job does not write, so the wrapper re-enumerates nothing (a broken line could hide an attempt): look at $hdir/log, then move it aside" \
  "[info] == next actions (1) ==" "        \$ mv -i $(shell_quote_safe "$hdir/log") $(shell_quote_safe "$hdir/log.bad")" ! "last record"
printf '1765000000 2026-12-06T03:00:00Z reenumerate before=0x100\ngarbled\n1765000100 2026-12-06T03:01:40Z no-device -\n' > "$hdir/log"
check_history "a broken line in the middle is an action too, not the last record" \
  "[info] == next actions (1) ==" ! "last record"
printf '1765000000 2026-12-06T03:00:00Z reenumeratf before=0x100\n' > "$hdir/log"
check_history "a line whose kind is broken by one letter is an action too" \
  "[info] == next actions (1) ==" ! "last record"
printf '1765000000 2026-12-06T03:00:00Z result rc=0 after=0x200 extra\n' > "$hdir/log"
check_history "a result line with more than its shape is an action too" \
  "[info] == next actions (1) ==" ! "last record"
printf '1765000200 2026-12-06T03:03:20Z stopped after 3 re-enumerations in 30 minutes\n' > "$hdir/log"
: > "$hdir/stopped"
check_history "a stop file is an action whose step removes it, saying what happens after" \
  "[warn] Stream Deck heal stopped: it attempted to re-enumerate the device 3 times in 30 minutes and the app failed again, so it does nothing until the stop file goes (look at $hdir/log first). A failure line read while the stop file is there is passed over; one not read yet when it goes is acted on, but only while the history holds fewer than 3 attempts in the last 30 minutes, else it stops again (replug a device that is still dropped)" \
  "[info] == next actions (1) ==" "        \$ rm $(shell_quote_safe "$hdir/stopped")"
# Sweep #715 (U2-F04): a last record saying the stop file could not be made
# is a warning while there is no stop file (a failed notification after it
# too), and only the last record once the stop file is there.
printf '1765000200 2026-12-06T03:03:20Z stop-failed after 3 re-enumerations in 30 minutes\n' > "$hdir/log"
rm -f "$hdir/stopped"
check_history "a last stop-failed record without a stop file is a warning, not a stop" \
  "[warn] Stream Deck heal could not stop: its last record says the stop file could not be made, so the wrapper is not stopped and goes on with at most 3 attempts in 30 minutes (look at $hdir/log and $hdir): 2026-12-06T03:03:20Z stop-failed after 3 re-enumerations in 30 minutes" \
  "[info] == next actions (0) ==" ! "Stream Deck heal stopped" "Stream Deck heal: last record"
printf '1765000201 2026-12-06T03:03:21Z notify-failed -\n' >> "$hdir/log"
check_history "a stop-failed record followed by a failed notification is a warning too" \
  "~[warn] Stream Deck heal could not stop: " "~: 2026-12-06T03:03:20Z stop-failed after 3 re-enumerations in 30 minutes" \
  "[info] == next actions (0) =="
: > "$hdir/stopped"
check_history "a stop-failed record with a stop file now there is the stop action and the last record" \
  "[info] - Stream Deck heal: last record: 2026-12-06T03:03:21Z notify-failed -" \
  "[info] == next actions (1) ==" ! "could not stop"
rm -f "$hdir/stopped"
printf '1765000200 2026-12-06T03:03:20Z stop-failed after 3 re-enumerations in 30 minutes\n1765000300 2026-12-06T03:05:00Z reenumerate before=0x100\n' > "$hdir/log"
check_history "a stop-failed record with later records is history, not a warning" \
  "[info] - Stream Deck heal: last record: 2026-12-06T03:05:00Z reenumerate before=0x100" ! "could not stop"
# Sweep #715 (U4-F03): a history of whole lines this user cannot write is
# an action (the wrapper re-enumerates nothing) whose step keeps its lines,
# so the attempts still count: this user's file gets its write permission
# back (a file of another user's, which a test cannot make, gets a copy in
# its place). A bad line as well is the move aside alone.
printf '1765000000 2026-12-06T03:00:00Z reenumerate before=0x100\n1765000005 2026-12-06T03:00:05Z result rc=0 after=0x200\n' > "$hdir/log"
chmod 444 "$hdir/log"
if [[ -w "$hdir/log" ]]; then
  ok "test skipped: unwritable history (this user writes a mode-444 file)"
else
  check_history "a history this user cannot write is an action to give the write permission back, with the last record" \
    "[warn] Stream Deck heal history cannot be written by this user, so the wrapper re-enumerates nothing (it records each attempt there before the tool runs): give the write permission back, which keeps the attempts it counts" \
    "[info] - Stream Deck heal: last record: 2026-12-06T03:00:05Z result rc=0 after=0x200" \
    "[info] == next actions (1) ==" "        \$ chmod u+w $(shell_quote_safe "$hdir/log")" ! "mv "
  chmod 644 "$hdir/log"
  printf 'garbled\n' >> "$hdir/log"
  chmod 444 "$hdir/log"
  check_history "a history that cannot be written and has a bad line is the move aside alone" \
    "~[warn] Stream Deck heal history has a line this job does not write" \
    "[info] == next actions (1) ==" "        \$ mv -i $(shell_quote_safe "$hdir/log") $(shell_quote_safe "$hdir/log.bad")" \
    ! "cannot be written by this user" "Stream Deck heal: last record"
  : > "$hdir/log.empty"
  chmod 444 "$hdir/log.empty"
  out="$( { report_streamdeck_heal_history "$hdir/stopped" "$hdir/log.empty"; report_actions; } 2>&1)"
  if expect_report "$out" "[info] - Stream Deck heal: nothing re-enumerated yet ($hdir/log.empty is empty)" \
    "~[warn] Stream Deck heal history cannot be written by this user" "[info] == next actions (1) =="; then
    pass "an empty history that cannot be written is an action too"
  else
    flunk "an empty history that cannot be written must be an action"
  fi
  chmod 644 "$hdir/log.empty"
  # A history of another user's (a test cannot make one: the branch is
  # reached by redefining streamdeck_heal_history_is_mine in a subshell).
  chmod 644 "$hdir/log"
  printf '1765000000 2026-12-06T03:00:00Z reenumerate before=0x100\n' > "$hdir/log"
  chmod 444 "$hdir/log"
  out="$( streamdeck_heal_history_is_mine() { return 1; }; { report_streamdeck_heal_history "$hdir/stopped" "$hdir/log"; report_actions; } 2>&1)"
  if expect_report "$out" \
    "[warn] Stream Deck heal history cannot be written by this user and is another user's, so the wrapper re-enumerates nothing (it records each attempt there before the tool runs): put a copy this user owns in its place, which keeps the attempts it counts" \
    "[info] == next actions (1) ==" "        \$ $(streamdeck_heal_history_copy_step "$hdir/log")" ! "chmod u+w"; then
    pass "a history of another user's is an action to put a copy this user owns in its place"
  else
    flunk "a history of another user's must be an action to put a copy this user owns in its place"
  fi
fi
chmod 644 "$hdir/log"
# The copy step as doctor prints it, run on a fixture (sweep #715 review):
# a link at the fixed name next to the history (history.new) and the file
# it points to stay as they are, the history keeps its lines and becomes a
# regular file this user can write, and no temporary file is left; a copy
# that fails changes nothing and leaves nothing.
cdir="$tmp/copystep"
mkdir -p "$cdir"
chist="$cdir/streamdeck-heal.log"
printf '1765000000 2026-12-06T03:00:00Z reenumerate before=0x100\n1765000005 2026-12-06T03:00:05Z result rc=0 after=0x200\n' > "$chist"
cp "$chist" "$tmp/copystep-before"
chmod 444 "$chist"
printf 'keep\n' > "$cdir/outside"
ln -s "$cdir/outside" "$chist.new"
step_rc=0
/bin/sh -c "$(streamdeck_heal_history_copy_step "$chist")" >/dev/null 2>&1 || step_rc=$?
if [[ "$step_rc" -eq 0 && -f "$chist" && ! -L "$chist" && -w "$chist" ]] && cmp -s "$chist" "$tmp/copystep-before" \
  && [[ -L "$chist.new" && "$(readlink "$chist.new")" == "$cdir/outside" && "$(cat "$cdir/outside")" == keep ]] \
  && [[ -z "$(find "$cdir" -name 'streamdeck-heal.log.??????' -print)" ]]; then
  pass "the copy step keeps the lines, gives a file this user can write, and leaves a link at the fixed name and its target alone"
else
  find "$cdir" -print >&2
  flunk "the copy step must keep the lines, give a writable file, and leave a link at the fixed name and its target alone"
fi
chmod 000 "$chist"
if [[ -r "$chist" ]]; then
  ok "test skipped: a copy that fails (this user reads a mode-000 file)"
else
  step_rc=0
  /bin/sh -c "$(streamdeck_heal_history_copy_step "$chist")" >/dev/null 2>&1 || step_rc=$?
  if [[ "$step_rc" -ne 0 && "$(file_mode "$chist")" == 0 && -L "$chist.new" && "$(cat "$cdir/outside")" == keep ]] \
    && [[ -z "$(find "$cdir" -name 'streamdeck-heal.log.??????' -print)" ]]; then
    pass "a copy step whose copy fails replaces nothing and leaves no temporary file"
  else
    find "$cdir" -print >&2
    flunk "a copy step whose copy fails must replace nothing and leave no temporary file (rc $step_rc)"
  fi
fi
chmod 644 "$chist"
rm -f "$hdir/stopped" "$hdir/log" "$hdir/log.empty"
mkdir "$hdir/log"
check_history "a history that is no regular file is not checked" \
  "[warn] Stream Deck heal history not checked: $hdir/log is not a regular file this user can read"

section "build script (the real compiler)"
# Off macOS the source cannot be compiled (IOKit): a skip. On macOS a clang
# that cannot be found is a skip by hand, and a failure on CI (ci_gate,
# sweep #716): the macOS CI job is where the source is compiled.
real_gate=skip
if [[ "$(uname -s)" == Darwin ]]; then
  real_gate="$(ci_gate xcrun --find clang)"
fi
case "$real_gate" in
  run)
    real_rc=0
    real_out="$(env -i PATH="$PATH" HOME="$tmp/realhome" TMPDIR="$tmp" "$build_script" --check 2>&1)" || real_rc=$?
    if [[ "$real_rc" -eq 0 && ! -e "$tmp/realhome/.local" ]]; then
      pass "reenum.c compiles with every warning an error (--check, nothing installed)"
    else
      printf '%s\n' "$real_out" >&2
      flunk "reenum.c must compile with every warning an error (rc $real_rc)"
    fi
    # A real build into a fixture HOME: doctor reads it as current. The
    # tool is not run.
    real_rc=0
    mkdir -p "$tmp/realhome2"
    real_out="$(env -i PATH="$PATH" HOME="$tmp/realhome2" TMPDIR="$tmp" "$build_script" 2>&1)" || real_rc=$?
    real_tool="$tmp/realhome2/.local/libexec/dotfiles/streamdeck-reenum"
    if [[ "$real_rc" -eq 0 && "$(streamdeck_heal_tool_state "$real_tool" "$real_tool.source-sha256" "$want")" == current ]]; then
      pass "a real build into a fixture HOME installs a tool doctor reads as current"
    else
      printf '%s\n' "$real_out" >&2
      flunk "a real build into a fixture HOME must install a tool doctor reads as current (rc $real_rc)"
    fi
    # The tool's own checks (sweep #714), through
    # scripts/testdata/streamdeck-reenum-stub.c: it includes reenum.c with
    # every IOKit call it makes on a stub and is linked without IOKit, so no
    # case reaches the registry or a device. The tool's main decides; each
    # case pins its exit code, its output and the stubs' calls (only the
    # one matching device is opened, after every device is counted, and
    # every object and interface handed out is released once).
    stub_bin="$tmp/reenum-stub"
    stub_build_rc=0
    stub_build_out="$(xcrun clang -O2 -Wall -Wextra -Werror -framework CoreFoundation \
      -I "${source_file%/*}" -o "$stub_bin" "$SCRIPT_DIR/testdata/streamdeck-reenum-stub.c" 2>&1)" || stub_build_rc=$?
    if [[ "$stub_build_rc" -eq 0 ]]; then
      pass "the stub harness compiles with every warning an error and links without IOKit"
      # stub_case NAME RC OUT LOG DEVICES OPEN [ARG...] — OUT and LOG are
      # the expected stdout and stderr lines joined with "|".
      stub_case() {
        local name="$1" want_rc="$2" want_out="$3" want_log="$4" rc=0 out log
        shift 4
        "$stub_bin" "$@" >"$tmp/stub-out" 2>"$tmp/stub-err" </dev/null || rc=$?
        out="$(paste -s -d '|' - <"$tmp/stub-out")"
        log="$(paste -s -d '|' - <"$tmp/stub-err")"
        if [[ "$rc" == "$want_rc" && "$out" == "$want_out" && "$log" == "$want_log" ]]; then
          pass "$name"
        else
          printf 'rc %s (want %s)\nout: %s\nwant: %s\nlog: %s\nwant: %s\n' "$rc" "$want_rc" "$out" "$want_out" "$log" "$want_log" >&2
          flunk "$name"
        fi
      }
      # A search that ran: the iterator's validity is asked before anything
      # is opened. One that failed or handed back no iterator: not asked,
      # and no object is released (the stub logs a release of none, #732).
      # What is searched for is the Stream Deck MK.2 by its USB numbers (#800).
      search="stub: search IOUSBHostDevice idVendor=4057 idProduct=165"
      searched="$search|stub: valid?|stub: unreleased 0"
      search_only="$search|stub: unreleased 0"
      stub_case "the real listing: one device, its id, opens nothing (0)" 0 \
        "found registry id 0x100" "$searched" 0x100 ok
      stub_case "the real listing: two devices, both ids, opens nothing (0)" 0 \
        "found registry id 0x300|found registry id 0x100" "$searched" 0x300,0x100 ok
      stub_case "the real listing: no device is 3" 3 "no device" "$searched" - ok
      stub_case "the real listing: an id that cannot be read is 2, and no id is made up" 2 \
        "registry id: 0xe00002ce" "$searched" '!' ok
      stub_case "the real listing: one id read and one not is 2" 2 \
        "found registry id 0x100|registry id: 0xe00002ce" "$searched" '0x100,!' ok
      stub_case "the real listing: a search that fails is 2" 2 "match: 0x5" "$search_only" search-fails ok
      stub_case "the real listing: a search the registry cut short is 2 (not every device counted)" 2 \
        "found registry id 0x100|match: iterator invalid" "$searched" '0x100,~,0x300' ok
      stub_case "the real listing: a search cut short before any device is 2, not 3" 2 \
        "match: iterator invalid" "$searched" '~,0x100' ok
      stub_case "the real listing: a search that hands back no iterator is no device (3)" 3 \
        "no device" "$search_only" null-iterator ok
      stub_case "the real tool re-enumerates the one device with the id (0), and only it" 0 \
        "found registry id 0x100|open: 0x0|reenumerate: 0x0" \
        "$search|stub: valid?|stub: plugin 0x100|stub: query interface 245|stub: open 0x100|stub: reenumerate 0x100 options 0x0|stub: close 0x100|stub: unreleased 0" \
        0x100 ok --reenumerate 0x100
      stub_case "the real tool reads a 16-digit id back as the same device" 0 \
        "found registry id 0xffffffffffffffff|open: 0x0|reenumerate: 0x0" \
        "$search|stub: valid?|stub: plugin 0xffffffffffffffff|stub: query interface 245|stub: open 0xffffffffffffffff|stub: reenumerate 0xffffffffffffffff options 0x0|stub: close 0xffffffffffffffff|stub: unreleased 0" \
        0xffffffffffffffff ok --reenumerate 0xffffffffffffffff
      stub_case "the real tool: another device than the id (swapped) is 4, nothing opened" 4 \
        "found registry id 0x500|not the one device: 0x100" "$searched" 0x500 ok --reenumerate 0x100
      stub_case "the real tool: the id and a second device (listed after) is 4, nothing opened" 4 \
        "found registry id 0x100|found registry id 0x300|not the one device: 0x100" "$searched" 0x100,0x300 ok --reenumerate 0x100
      stub_case "the real tool: the id and a second device (listed before) is 4, nothing opened" 4 \
        "found registry id 0x300|found registry id 0x100|not the one device: 0x100" "$searched" 0x300,0x100 ok --reenumerate 0x100
      stub_case "the real tool: no device at all is 4 (not the listing's 3), nothing opened" 4 \
        "not the one device: 0x100" "$searched" - ok --reenumerate 0x100
      stub_case "the real tool: the id and a device whose id cannot be read is 2, nothing opened" 2 \
        "found registry id 0x100|registry id: 0xe00002ce" "$searched" '0x100,!' ok --reenumerate 0x100
      stub_case "the real tool: a search that fails is 2, nothing opened" 2 \
        "match: 0x5" "$search_only" search-fails ok --reenumerate 0x100
      stub_case "the real tool: the search cut short after the id's device is 2, nothing opened" 2 \
        "found registry id 0x100|match: iterator invalid" "$searched" '0x100,~' ok --reenumerate 0x100
      stub_case "the real tool: the search cut short with a device not yet counted is 2, nothing opened" 2 \
        "found registry id 0x100|match: iterator invalid" "$searched" '0x100,~,0x300' ok --reenumerate 0x100
      stub_case "the real tool: a search that hands back no iterator is 4, nothing opened" 4 \
        "not the one device: 0x100" "$search_only" null-iterator ok --reenumerate 0x100
      stub_case "the real tool: an open that fails is 1, with no re-enumeration" 1 \
        "found registry id 0x100|open: 0xe00002c5" \
        "$search|stub: valid?|stub: plugin 0x100|stub: query interface 245|stub: open 0x100|stub: unreleased 0" 0x100 open-fails --reenumerate 0x100
      stub_case "the real tool: a plug-in that gives no device interface is 1, and the plug-in is released" 1 \
        "found registry id 0x100|query interface: 0x80000004" \
        "$search|stub: valid?|stub: plugin 0x100|stub: query interface 245|stub: unreleased 0" 0x100 query-fails --reenumerate 0x100
      stub_case "the real tool: a plug-in that cannot be made is 1" 1 \
        "found registry id 0x100|plugin: 0xe00002c7" \
        "$search|stub: valid?|stub: plugin 0x100|stub: unreleased 0" 0x100 plugin-fails --reenumerate 0x100
      stub_case "the real tool: a re-enumeration that fails is 1, and the device is closed" 1 \
        "found registry id 0x100|open: 0x0|reenumerate: 0xe00002c0" \
        "$search|stub: valid?|stub: plugin 0x100|stub: query interface 245|stub: open 0x100|stub: reenumerate 0x100 options 0x0|stub: close 0x100|stub: unreleased 0" \
        0x100 reenumerate-fails --reenumerate 0x100
      # Arguments that are not a listing or one id in the listing's form are
      # a usage error (64), told before the registry is searched.
      usage_log="usage: streamdeck-reenum [--reenumerate 0x<registry id>]|stub: unreleased 0"
      bad_args=""
      for arg_case in "--reenumerate" "--reenumerate|0X1f" "--reenumerate|0x01f" "--reenumerate|0x00" "--reenumerate|0x" \
        "--reenumerate|1f" "--reenumerate|0x1g" "--reenumerate|0x11111111111111111" "--reenumerate|0xAB" \
        "--reenumerate| 0x1f" "--reenumerate|0x1f " "--reenumerate|-0x1f" "--reenumerate|0x+1" \
        "--reenumerate|0x1f,0x2f" "--reenumerate|0x1f|0x2f" "0x1f" "--list"; do
        IFS='|' read -r -a stub_args <<< "$arg_case"
        arg_rc=0
        "$stub_bin" 0x1f ok "${stub_args[@]}" >"$tmp/stub-out" 2>"$tmp/stub-err" </dev/null || arg_rc=$?
        if [[ "$arg_rc" -ne 64 || -s "$tmp/stub-out" || "$(paste -s -d '|' - <"$tmp/stub-err")" != "$usage_log" ]]; then
          bad_args="$bad_args [$arg_case]"
        fi
      done
      arg_rc=0
      "$stub_bin" 0x1f ok --reenumerate "" >"$tmp/stub-out" 2>"$tmp/stub-err" </dev/null || arg_rc=$?
      if [[ "$arg_rc" -ne 64 || "$(paste -s -d '|' - <"$tmp/stub-err")" != "$usage_log" ]]; then
        bad_args="$bad_args [empty id]"
      fi
      if [[ -z "$bad_args" ]]; then
        pass "the real tool refuses an id not in the listing's form and other arguments as usage (64), before any search"
      else
        printf 'not a usage error before the search:%s\n' "$bad_args" >&2
        flunk "the real tool must refuse an id not in the listing's form and other arguments as usage (64), before any search"
      fi
    else
      printf '%s\n' "$stub_build_out" >&2
      flunk "the stub harness must compile with every warning an error, linked without IOKit"
    fi
    ;;
  fail)
    flunk "no clang on the macOS CI job (xcrun --find clang failed): reenum.c must be compiled there"
    ;;
  *)
    ok "test skipped: no macOS clang here (the source is compiled on the macOS CI job)"
    ;;
esac

if [[ "$status" -eq 0 ]]; then
  ok "streamdeck-heal tests passed"
fi
exit "$status"
