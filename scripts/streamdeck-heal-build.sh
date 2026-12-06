#!/usr/bin/env bash
set -euo pipefail

# streamdeck-heal-build.sh — build the streamdeck-heal module's tool (#653)
# from the repo's system/streamdeck-heal/reenum.c into
# ~/.local/libexec/dotfiles/streamdeck-reenum, the one step that turns the
# module on: chezmoi apply never builds, and the background job does
# nothing until the tool is there (docs/streamdeck.md). A person runs it,
# again after the source changes (doctor's "Stream Deck heal" section says
# when).
#
# Usage: scripts/streamdeck-heal-build.sh [--check]
#   --check  build into a temporary directory only, and install nothing
#
# macOS only (IOKit). The compiler is the Command Line Tools' clang (xcrun),
# with every warning an error. The tool goes in place in one rename, next
# to a record of the source's sha256 (streamdeck-reenum.source-sha256) that
# doctor compares with the repo's source. Nothing is downloaded, nothing
# runs as root, and the tool itself is not run.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOTFILES_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"

check=0
case "$#:${1-}" in
  0:) ;;
  1:--check) check=1 ;;
  *)
    printf 'usage: %s [--check]\n' "${0##*/}" >&2
    exit 2
    ;;
esac

source_file="$DOTFILES_ROOT/system/streamdeck-heal/reenum.c"
dest_dir="$HOME/.local/libexec/dotfiles"
tool="$dest_dir/$STREAMDECK_HEAL_TOOL_NAME"
record="$tool.source-sha256"

if [[ "$(uname -s)" != Darwin ]]; then
  fail "streamdeck-heal build: macOS only (the tool uses IOKit)"
  exit 1
fi
if [[ ! -f "$source_file" ]]; then
  fail "streamdeck-heal build: source not found: $source_file"
  exit 1
fi
# Through xcrun, which hands the compiler the SDK's headers (clang run by
# its path alone found no <stdio.h> under an empty environment).
if ! xcrun --find clang >/dev/null 2>&1; then
  fail "streamdeck-heal build: no clang (install the Command Line Tools: xcode-select --install)"
  exit 1
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/streamdeck-heal-build.XXXXXX")"
trap 'rm -rf "$work"' EXIT
sum="$(streamdeck_heal_source_sha256 "$source_file")"
xcrun clang -O2 -Wall -Wextra -Werror -framework IOKit -framework CoreFoundation \
  -o "$work/$STREAMDECK_HEAL_TOOL_NAME" "$source_file"
if [[ "$check" -eq 1 ]]; then
  ok "streamdeck-heal build: the source compiles (--check: nothing installed)"
  exit 0
fi

# The place is $HOME/.local/libexec/dotfiles and nowhere else: each step
# from ~/.local down must be a directory, not a link (a link would send the
# writes outside it; Codex review, PR #690), and a missing one is made one
# level at a time.
step_dir="$HOME"
for part in .local libexec dotfiles; do
  step_dir="$step_dir/$part"
  if [[ -L "$step_dir" || ( -e "$step_dir" && ! -d "$step_dir" ) ]]; then
    fail "streamdeck-heal build: $step_dir is a link or not a directory; the tool goes only into $dest_dir itself"
    exit 1
  fi
  if [[ ! -d "$step_dir" ]]; then
    mkdir -- "$step_dir"
  fi
done
# A directory or a link where the tool or its record goes is not replaced
# (mv would move into it, or follow it): a person looks at it first.
for target in "$tool" "$record" "$tool.new" "$record.new"; do
  if [[ -d "$target" || -L "$target" ]]; then
    fail "streamdeck-heal build: $target is a directory or a link; look at it, remove it, then build again"
    exit 1
  fi
done
# The new files go into the destination directory first, then one rename
# each: a tool that is running keeps its file, and nothing half-written is
# ever in place. On any failure the .new files go (Codex review, PR #690).
# The old record goes before the tool is replaced, so a build cut short
# leaves no record, which doctor reports as broken (build again), never a
# record that speaks for another tool.
trap 'rm -rf "$work"; rm -f "$tool.new" "$record.new"' EXIT
cp "$work/$STREAMDECK_HEAL_TOOL_NAME" "$tool.new"
chmod 0755 "$tool.new"
printf '%s\n' "$sum" > "$record.new"
rm -f "$record"
mv -f "$tool.new" "$tool"
mv -f "$record.new" "$record"
ok "streamdeck-heal build: installed $tool (source sha256 $sum)"
