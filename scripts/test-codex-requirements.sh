#!/usr/bin/env bash
set -euo pipefail

# #641: the codex-requirements module. Codex's managed requirements file
# (system/codex/requirements.toml, installed by a person with sudo at
# /etc/codex/requirements.toml) and doctor's judgment and report, on fixed
# inputs and fixture paths (doctor integration is in test-doctor.sh; this
# test does not read /etc). Contract:
#   - the repo's file holds exactly the deny_read list for ~/.ssh, ~/.aws,
#     ~/Library/Containers and ~/Library/Group Containers (#686; each
#     directory and everything under it), nothing else, and starts with the
#     managed-by header;
#   - the module has no paths (chezmoi never places the file) and only the
#     personal profile lists it;
#   - codex_requirements_state reads a missing file as missing, anything it
#     could not look at as unchecked (never ok), a link or a non-file as
#     not-regular, a file or directory not owned by root as not-root, group
#     or other write bits on either as writable, different bytes as
#     differs, and only a root-owned unwritable file in a root-owned
#     unwritable directory with the repo's bytes as ok;
#   - path_facts reports a fixture file, directory and link with their kind,
#     owner and mode, a confirmed missing path as absent, and a path under a
#     directory it cannot enter as unknown;
#   - every state reports the right level and message, and action states
#     carry the install or repair command.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

status=0
requirements="$DOTFILES_ROOT/system/codex/requirements.toml"

section "codex-requirements: the repo's file"
expected='{"permissions":{"filesystem":{"deny_read":["~/.ssh","~/.ssh/**","~/.aws","~/.aws/**","~/Library/Containers","~/Library/Containers/**","~/Library/Group Containers","~/Library/Group Containers/**"]}}}'
if got="$(yq -p toml -o json -I0 'sort_keys(..)' "$requirements" 2>/dev/null)" && [[ "$got" == "$expected" ]]; then
  ok "test passed: the requirements file only denies reading ~/.ssh, ~/.aws and the two app data directories (each directory and everything under it)"
else
  printf 'got: %s\n' "${got:-<unreadable>}" >&2
  fail "test failed: the requirements file is not exactly the deny_read list for ~/.ssh, ~/.aws and the two app data directories"
  status=1
fi
if head -n 1 "$requirements" | grep -Fq "Managed by kosako/dotfiles (codex-requirements module, #641)"; then
  ok "test passed: line 1 of the requirements file carries the managed-by header"
else
  fail "test failed: line 1 of the requirements file must carry the managed-by header"
  status=1
fi

section "codex-requirements: module and profiles"
modules="$DOTFILES_ROOT/.chezmoidata/modules.yaml"
profiles="$DOTFILES_ROOT/.chezmoidata/profiles.yaml"
if [[ "$(yq '.modules | has("codex-requirements")' "$modules")" == true \
  && "$(yq '.modules["codex-requirements"] | has("paths")' "$modules")" == false ]]; then
  ok "test passed: the codex-requirements module exists and has no paths (chezmoi never places the file)"
else
  fail "test failed: the codex-requirements module must exist without paths"
  status=1
fi
listing="$(yq '.profiles | to_entries | .[] | select(.value.modules[] == "codex-requirements") | .key' "$profiles")"
if [[ "$listing" == personal ]]; then
  ok "test passed: only the personal profile lists codex-requirements"
else
  printf 'listed by: %s\n' "${listing:-<none>}" >&2
  fail "test failed: only the personal profile must list codex-requirements"
  status=1
fi

section "unit: codex_requirements_state (#641)"
# check_state NAME WANT FILE DIR SAME
check_state() {
  local name="$1" want="$2" actual
  actual="$(codex_requirements_state "$3" "$4" "$5")"
  if [[ "$actual" == "$want" ]]; then
    ok "test passed: $name"
  else
    fail "test failed: $name (got: $actual, want: $want)"
    status=1
  fi
}
check_state "root-owned 0644 file in a root-owned 0755 directory with the repo's bytes" ok "file 0 644" "dir 0 755" 1
check_state "a 0444 file in a 0555 directory" ok "file 0 444" "dir 0 555" 1
check_state "no file, directory there or not" missing absent "dir 0 755" unknown
check_state "no file, no directory" missing absent absent unknown
check_state "the file could not be looked at" unchecked unknown "dir 0 755" unknown
check_state "the directory could not be looked at" unchecked "file 0 644" unknown 1
check_state "a file without its directory is not read as ok" unchecked "file 0 644" absent 1
check_state "the bytes could not be compared" unchecked "file 0 644" "dir 0 755" unknown
check_state "a malformed owner is not read as root" unchecked "file root 644" "dir 0 755" 1
check_state "a malformed mode is not read as unwritable" unchecked "file 0 rw-r--r--" "dir 0 755" 1
check_state "a link (to anywhere) is not-regular" not-regular "link 0 755" "dir 0 755" 1
check_state "a directory at the file's path is not-regular" not-regular "dir 0 755" "dir 0 755" 1
check_state "a file where the directory should be is not-regular" not-regular "file 0 644" "file 0 644" 1
check_state "a file owned by the user is not-root" not-root "file 501 644" "dir 0 755" 1
check_state "a directory owned by the user is not-root" not-root "file 0 644" "dir 501 755" 1
check_state "a group-writable file is writable" writable "file 0 664" "dir 0 755" 1
check_state "an other-writable file is writable" writable "file 0 646" "dir 0 755" 1
check_state "an other-writable directory is writable" writable "file 0 644" "dir 0 757" 1
check_state "a sticky other-writable directory is writable" writable "file 0 644" "dir 0 1777" 1
check_state "root-owned and unwritable but different bytes" differs "file 0 644" "dir 0 755" 0

section "unit: codex requirements report (#677)"
report_file="/fixture/codex/requirements.toml"
report_dir="/fixture/codex"
report_src="$requirements"
install_step="\$ sudo mkdir -p $report_dir && sudo install -m 0644 -o root -g wheel $(shell_quote_safe "$report_src") $report_file"
repair_step="\$ sudo chown root:wheel $report_dir $report_file && sudo chmod 0755 $report_dir && sudo chmod 0644 $report_file"
# check_report NAME FILE_FACTS DIR_FACTS SAME WANT_LINE WANT_STEP
# A warning without a step is counted at the end, and "none" is not said (#763).
check_report() {
  local name="$1" state out want_step="$6"
  local -a want_end=("[ok] next actions: none")
  [[ "$5" != "[warn] "* ]] \
    || want_end=("~[warn] warnings with no step in this list: 1 (" ! "next actions: none")
  state="$(codex_requirements_state "$2" "$3" "$4")"
  out="$( { report_codex_requirements_state "$state" "$report_file" "$report_dir" "$report_src"; report_actions; } 2>&1)"
  if [[ -n "$want_step" ]]; then
    if expect_report "$out" "$5" "[info] == next actions (1) ==" "        $want_step"; then
      ok "test passed: $name"
    else
      fail "test failed: $name"
      status=1
    fi
  elif expect_report "$out" "$5" "[info] == next actions (0) ==" "${want_end[@]}"; then
    ok "test passed: $name"
  else
    fail "test failed: $name"
    status=1
  fi
}
check_report "ok reports the installed file" "file 0 644" "dir 0 755" 1 \
  "[ok] Codex managed requirements: $report_file is the repo's system/codex/requirements.toml, root-owned and not writable by others (deny_read keeps ~/.ssh, ~/.aws and other apps' data in ~/Library/Containers and ~/Library/Group Containers from Codex's sandboxed commands)" ""
check_report "missing reports an install action" absent "dir 0 755" unknown \
  "[warn] Codex managed requirements not installed: $report_file is absent, so Codex's sandboxed commands can read ~/.ssh, ~/.aws and other apps' data (docs/ai-environment-boundary.md)" "$install_step"
check_report "different bytes report an install action" "file 0 644" "dir 0 755" 0 \
  "[warn] Codex managed requirements differ from the repo: $report_file is not the repo's system/codex/requirements.toml (contents not shown; diff them, then reinstall)" "$install_step"
check_report "a non-root owner reports a repair action" "file 501 644" "dir 0 755" 1 \
  "[warn] Codex managed requirements can be weakened: $report_file or $report_dir is not owned by root, so someone other than root can change what Codex enforces" "$repair_step"
check_report "a writable file reports a repair action" "file 0 664" "dir 0 755" 1 \
  "[warn] Codex managed requirements can be weakened: $report_file or $report_dir is writable by group or others" "$repair_step"
check_report "a link reports not-regular" "link 0 755" "dir 0 755" 1 \
  "[warn] Codex managed requirements not checked as installed: $report_file is not a regular file in a directory (a link or anything else). Look at what is there, remove it, then install (docs/ai-environment-boundary.md)" ""
check_report "an unreadable path reports unchecked" unknown "dir 0 755" unknown \
  "[warn] Codex managed requirements not checked: $report_file or its directory could not be looked at, or its bytes could not be compared with the repo's file" ""

section "unit: path_facts on fixtures (#641)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-requirements.XXXXXX")"
on_suite_exit 'chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"'
mkdir -p "$fixture/dir" "$fixture/locked"
printf 'x\n' > "$fixture/dir/file"
chmod 0640 "$fixture/dir/file"
chmod 0750 "$fixture/dir"
ln -s "$fixture/dir/file" "$fixture/link"
printf 'x\n' > "$fixture/locked/file"
uid="$(id -u)"
# check_facts NAME WANT PATH
check_facts() {
  local name="$1" want="$2" actual
  actual="$(path_facts "$3")"
  if [[ "$actual" == "$want" ]]; then
    ok "test passed: $name"
  else
    fail "test failed: $name (got: $actual, want: $want)"
    status=1
  fi
}
check_facts "a file: kind, owner and mode" "file $uid 640" "$fixture/dir/file"
check_facts "a directory: kind, owner and mode" "dir $uid 750" "$fixture/dir"
check_facts "a link is reported as a link, not followed" "link $uid $(file_mode "$fixture/link")" "$fixture/link"
check_facts "a missing path with its directory there is absent" absent "$fixture/dir/none"
if [[ "$(id -u)" -ne 0 ]]; then
  chmod 000 "$fixture/locked"
  check_facts "a path under a directory that cannot be entered is unknown, never absent" unknown "$fixture/locked/file"
  chmod 755 "$fixture/locked"
else
  ok "test skipped: running as root, a mode-000 directory can be entered"
fi

section "unit: requirements_bytes_same on fixtures (#641)"
printf 'x\n' > "$fixture/src"
printf 'x\n' > "$fixture/same"
printf 'y\n' > "$fixture/other"
mkfifo "$fixture/fifo"
ln -s "$fixture/same" "$fixture/same-link"
# check_same NAME WANT FILE (the facts come from path_facts, as in doctor)
check_same() {
  local name="$1" want="$2" file="$3" actual
  actual="$(requirements_bytes_same "$(path_facts "$file")" "$(path_facts "$fixture")" "$file" "$fixture/src")"
  if [[ "$actual" == "$want" ]]; then
    ok "test passed: $name"
  else
    fail "test failed: $name (got: $actual, want: $want)"
    status=1
  fi
}
check_same "the same bytes" 1 "$fixture/same"
check_same "different bytes" 0 "$fixture/other"
check_same "a link to the same bytes is not followed" unknown "$fixture/same-link"
check_same "a FIFO is not read (cmp would block)" unknown "$fixture/fifo"
check_same "a missing file" unknown "$fixture/none"
if [[ "$(id -u)" -ne 0 ]]; then
  printf 'x\n' > "$fixture/unreadable"
  chmod 000 "$fixture/unreadable"
  check_same "an unreadable file is unknown (cmp exits 2), never different" unknown "$fixture/unreadable"
  chmod 644 "$fixture/unreadable"
else
  ok "test skipped: running as root, a mode-000 file can be read"
fi
if [[ "$(requirements_bytes_same "$(path_facts "$fixture/same")" "$(path_facts "$fixture")" "$fixture/same" "$fixture/same-link")" == unknown ]]; then
  ok "test passed: a link as the repo's file is not compared"
else
  fail "test failed: a link as the repo's file must not be compared"
  status=1
fi

if [[ "$status" -eq 0 ]]; then
  ok "codex-requirements tests passed"
fi
suite_end "$status"
