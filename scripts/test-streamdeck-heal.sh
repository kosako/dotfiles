#!/usr/bin/env bash
set -euo pipefail

# #653: the streamdeck-heal module's tool. The repo's source, the module and
# profile wiring, doctor's judgment and report on the built tool (fixture
# paths), and scripts/streamdeck-heal-build.sh with PATH-front fakes of
# uname, xcrun and clang (a fixture HOME; the real home is never written).
# On macOS with the Command Line Tools the source is also compiled for real
# (--check: nothing installed). doctor's wiring is in test-doctor.sh.
# Contract:
#   - system/streamdeck-heal/reenum.c starts with the managed-by header;
#     the module exists without paths (chezmoi never places or builds the
#     tool) and only the personal profile lists it;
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
#     record of the source's sha256, replaces both on a second build, and
#     installs nothing with --check, off macOS, without clang, when the
#     compiler fails (an installed tool stays), when a directory or a link
#     is where the tool goes (it stays as it was), or when ~/.local or a
#     directory under it on the way is a link or not a directory (nothing is
#     written through it); a failure while installing leaves no .new file,
#     and one after the old record is gone leaves no record (doctor: broken),
#     never a record for another tool; other arguments are a usage error.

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
  && "$(yq '.modules["streamdeck-heal"] | has("paths")' "$modules")" == false ]]; then
  pass "the streamdeck-heal module exists and has no paths (chezmoi never places or builds the tool)"
else
  flunk "the streamdeck-heal module must exist without paths"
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
cat > "$fake/clang" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> $(shell_single_quote "$fstate/clang-calls")
[ -e $(shell_single_quote "$fstate/clang-fail") ] && exit 1
out=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) out="\$2"; shift ;; esac
  shift
done
printf '#!/bin/sh\necho built\n' > "\$out"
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
    "$fstate/mv-record-fail" "$fstate/chmod-fail" "$tmp/outside"
  printf 'Darwin\n' > "$fstate/uname"
  mkdir -p "$bhome"
}

reset_build
build
if [[ "$build_rc" -eq 0 && -f "$btool" && ! -L "$btool" && "$(file_mode "$btool")" == 755 \
  && "$(cat "$brecord")" == "$want" \
  && "$(streamdeck_heal_tool_state "$btool" "$brecord" "$want")" == current ]] \
  && grep -Fq -- "-Wall -Wextra -Werror -framework IOKit -framework CoreFoundation -o " "$fstate/clang-calls" \
  && grep -Fq -- "$source_file" "$fstate/clang-calls"; then
  pass "a build installs the tool (0755) and the source's sha256; doctor reads it as current"
else
  printf '%s\n' "$build_out" >&2
  flunk "a build must install the tool with mode 0755 and the record of the source's sha256 (rc $build_rc)"
fi
printf 'old\n' > "$brecord"
build
if [[ "$build_rc" -eq 0 && "$(cat "$brecord")" == "$want" ]]; then
  pass "a second build replaces the record"
else
  flunk "a second build must replace the record (rc $build_rc)"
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
if [[ "$build_rc" -ne 0 ]] && cmp -s "$btool" "$tmp/installed-tool" && [[ "$(cat "$brecord")" == "$want" ]] \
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
if [[ "$build_rc" -ne 0 && -f "$btool" && ! -e "$brecord" ]] \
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

section "build script (the real compiler)"
if [[ "$(uname -s)" == Darwin ]] && xcrun --find clang >/dev/null 2>&1; then
  real_rc=0
  real_out="$(env -i PATH="$PATH" HOME="$tmp/realhome" TMPDIR="$tmp" "$build_script" --check 2>&1)" || real_rc=$?
  if [[ "$real_rc" -eq 0 && ! -e "$tmp/realhome/.local" ]]; then
    pass "reenum.c compiles with every warning an error (--check, nothing installed)"
  else
    printf '%s\n' "$real_out" >&2
    flunk "reenum.c must compile with every warning an error (rc $real_rc)"
  fi
else
  ok "test skipped: no macOS clang here (the source is compiled on the macOS CI job)"
fi

if [[ "$status" -eq 0 ]]; then
  ok "streamdeck-heal tests passed"
fi
exit "$status"
