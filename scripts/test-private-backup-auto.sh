#!/usr/bin/env bash
set -euo pipefail

# Gating, content and behavior tests for the private-backup-auto module
# (#671): the launchd user agent
# ~/Library/LaunchAgents/local.dotfiles.private-backup.plist and its wrapper
# ~/.config/dotfiles/private-backup-auto, the automatic private-backup. They
# must (1) be applied for personal and not for work, (2) carry the
# managed-by header (the doctor orphan scan keys on it), (3) parse as a plist
# with exactly the pinned keys and values (docs/private-backup.md), (4) keep
# no home path in the plist and the system dirs before Homebrew on PATH,
# (5) leave ~/Library 0700 and the other agents in LaunchAgents untouched,
# and (6) the wrapper backs up only when configured and due, at most once a
# day, with private-backup.sh taken out of the local main branch (a feature
# branch or an uncommitted edit never runs), into a destination it can write
# but not list, and counts a run as complete only when the shared marker
# names that run's archive with capture_incomplete false.
# Renders into throwaway destinations; never touches the real home or
# launchd. chezmoi (for the wrapper) and osascript are fakes; the real
# private-backup.sh runs against a fixture home with throwaway age keys.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

if ! command -v chezmoi >/dev/null 2>&1; then
  fail "chezmoi not found; private-backup-auto tests require it"
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  fail "python3 not found; the plist is parsed with plistlib on both CI OSes"
  exit 1
fi
if ! command -v git >/dev/null 2>&1; then
  fail "git not found; the wrapper takes private-backup.sh out of main with git archive"
  exit 1
fi

# The modes below are what a stock umask gives; pin it (#332 F38).
umask 022

status=0
tmp_roots=()

cleanup() {
  local dir
  for dir in "${tmp_roots[@]:-}"; do
    [[ -n "$dir" ]] && chmod -R u+rwx "$dir" 2>/dev/null
    [[ -n "$dir" ]] && rm -rf "$dir"
  done
}
trap cleanup EXIT

plist_rel="Library/LaunchAgents/local.dotfiles.private-backup.plist"
wrapper_rel=".config/dotfiles/private-backup-auto"
expected_plist='{"EnvironmentVariables": {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"}, "Label": "local.dotfiles.private-backup", "ProgramArguments": ["/bin/sh", "-c", "exec \"$HOME/.config/dotfiles/private-backup-auto\""], "RunAtLoad": true, "StartCalendarInterval": {"Hour": 12, "Minute": 0}}'

# plist_json FILE — the plist as one JSON line with sorted keys.
plist_json() {
  python3 -I -c 'import json, plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(json.dumps(plistlib.load(f), sort_keys=True))' "$1"
}

section "private-backup-auto: managed set per profile"

# 1) personal applies both files over a home whose ~/Library is 0700 with
#    another agent in LaunchAgents; work does not, and files of its own at
#    the same paths stay byte-identical.
personal_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-private-backup-auto-personal.XXXXXX")"
tmp_roots+=("$personal_root")
personal_home="$personal_root/home"
mkdir -p "$personal_home/Library/LaunchAgents" "$personal_root/seed"
chmod 700 "$personal_home/Library"
chmod 755 "$personal_home/Library/LaunchAgents"
printf '<plist version="1.0"><dict/></plist>\n' > "$personal_root/seed/other.plist"
cp "$personal_root/seed/other.plist" "$personal_home/Library/LaunchAgents/com.example.other.plist"
if ! render_profile_into "$DOTFILES_ROOT" "$personal_root" personal; then
  fail "test failed: personal apply did not render"
  exit 1
fi
plist="$personal_home/$plist_rel"
wrapper="$personal_home/$wrapper_rel"
if [[ -f "$plist" && -f "$wrapper" ]]; then
  ok "test passed: personal applies $plist_rel and $wrapper_rel"
else
  fail "test failed: personal did not apply $plist_rel and $wrapper_rel"
  exit 1
fi

work_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-private-backup-auto-work.XXXXXX")"
tmp_roots+=("$work_root")
mkdir -p "$work_root/home/Library/LaunchAgents" "$work_root/home/.config/dotfiles"
printf 'own plist\n' > "$work_root/own-plist"
printf 'own wrapper\n' > "$work_root/own-wrapper"
cp "$work_root/own-plist" "$work_root/home/$plist_rel"
cp "$work_root/own-wrapper" "$work_root/home/$wrapper_rel"
if ! render_profile_into "$DOTFILES_ROOT" "$work_root" work; then
  fail "test failed: work apply did not render"
  exit 1
fi
if cmp -s "$work_root/own-plist" "$work_root/home/$plist_rel" \
  && cmp -s "$work_root/own-wrapper" "$work_root/home/$wrapper_rel"; then
  ok "test passed: work leaves files of its own at both paths untouched (module not listed)"
else
  fail "test failed: work apply changed an unmanaged plist or wrapper although it does not list private-backup-auto"
  status=1
fi

section "private-backup-auto: plist content"

# 2) The header (doctor's orphan scan searches the whole file; an XML
#    comment cannot come before the XML declaration, so it is on line 2).
if sed -n 2p "$plist" | grep -Fq "Managed by chezmoi"; then
  ok "test passed: the plist carries the managed-by header after the XML declaration"
else
  fail "test failed: the plist must carry the managed-by header on line 2 (doctor orphan scan)"
  status=1
fi

# 3) Exactly the pinned keys and values: a run at login and daily at 12:00,
#    no KeepAlive (the wrapper runs once and exits). A change here is a
#    change of the launchd job (docs/private-backup.md).
if got="$(plist_json "$plist" 2>&1)" && [[ "$got" == "$expected_plist" ]]; then
  ok "test passed: parses as a plist with exactly the pinned keys (RunAtLoad, StartCalendarInterval 12:00, no KeepAlive)"
else
  printf 'expected:\n%s\nactual:\n%s\n' "$expected_plist" "${got:-<no output>}" >&2
  fail "test failed: the plist does not parse or drifted from the pinned keys"
  status=1
fi
if command -v plutil >/dev/null 2>&1; then
  if plutil -lint "$plist" >/dev/null; then
    ok "test passed: plutil -lint accepts the plist"
  else
    fail "test failed: plutil -lint rejects the plist"
    status=1
  fi
fi

# 4) No home path (launchd gives the agent its HOME), and the system dirs
#    before Homebrew on PATH (bash is /bin/bash, the 3.2 the scripts are
#    written for, while yq, age and chezmoi come from Homebrew).
if ! grep -Fq "$personal_home" "$plist"; then
  ok "test passed: the plist holds no home path"
else
  fail "test failed: the plist must not hold the home path (the wrapper path is built from launchd's HOME)"
  status=1
fi
path_value="$(python3 -I -c 'import plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(plistlib.load(f)["EnvironmentVariables"]["PATH"])' "$plist")"
case ":$path_value:" in
  *:/bin:*:/opt/homebrew/bin:*)
    ok "test passed: PATH puts /bin before /opt/homebrew/bin"
    ;;
  *)
    fail "test failed: PATH must put /bin before /opt/homebrew/bin (got $path_value)"
    status=1
    ;;
esac

section "private-backup-auto: modes and neighbours"

# 5) ~/Library stays 0700, LaunchAgents is 0700 after apply (private_), the
#    plist 0644, the wrapper 0755, and the other agent is byte-identical.
if [[ "$(file_mode "$personal_home/Library")" == "700" \
  && "$(file_mode "$personal_home/Library/LaunchAgents")" == "700" \
  && "$(file_mode "$plist")" == "644" \
  && "$(file_mode "$wrapper")" == "755" ]]; then
  ok "test passed: ~/Library and LaunchAgents 0700, the plist 0644, the wrapper 0755"
else
  fail "test failed: modes Library/LaunchAgents/plist/wrapper = $(file_mode "$personal_home/Library")/$(file_mode "$personal_home/Library/LaunchAgents")/$(file_mode "$plist")/$(file_mode "$wrapper"), want 700/700/644/755"
  status=1
fi
if cmp -s "$personal_root/seed/other.plist" "$personal_home/Library/LaunchAgents/com.example.other.plist"; then
  ok "test passed: another agent in LaunchAgents survives apply byte-identical"
else
  fail "test failed: apply touched another agent in ~/Library/LaunchAgents"
  status=1
fi

section "private-backup-auto: wrapper"

# 6) The wrapper, as applied, in a fixture home of its own. A fake chezmoi
#    answers `source-path` from a file (so a case can point it at another
#    repo) and `data` with the personal profile; a fake osascript records the
#    notification's text. The destination is mode 0300 during the runs:
#    writable and searchable but not listable, as an existing iCloud Drive
#    folder is to a launchd job (measured 2026-12-01), so a listing anywhere
#    in the wrapper or private-backup.sh fails the run.
w_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-private-backup-auto-wrapper.XXXXXX")"
tmp_roots+=("$w_root")
w_home="$w_root/home"
w_bin="$w_root/bin"
w_dest="$w_root/dest"
w_wrapper="$w_home/$wrapper_rel"
w_dest_file="$w_home/.config/dotfiles/private-backup-auto.local"
w_state="$w_home/.local/state/dotfiles/private-backup-auto.json"
w_marker="$w_home/.local/state/dotfiles/private-backup.json"
w_log="$w_home/Library/Logs/dotfiles-private-backup.log"
w_notes="$w_root/notes"
mkdir -p "$w_home/.config/dotfiles" "$w_home/Library/Logs" "$w_bin" "$w_dest" "$w_root/tmp" "$w_root/githome"
cp "$wrapper" "$w_wrapper"
chmod 755 "$w_wrapper"
cat > "$w_bin/chezmoi" <<SH
#!/bin/sh
case "\$1" in
  source-path) cat $(shell_single_quote "$w_root/source-path") ;;
  data) printf '%s\n' '{"profile":"personal"}' ;;
  *) exit 97 ;;
esac
SH
cat > "$w_bin/osascript" <<SH
#!/bin/sh
for a in "\$@"; do last="\$a"; done
printf '%s\n' "\$last" >> $(shell_single_quote "$w_notes")
SH
chmod 755 "$w_bin/chezmoi" "$w_bin/osascript"

# run_git REPO ARGS... — git on a fixture repo with no host config.
run_git() {
  local repo="$1"
  shift
  fixture_git_env "$w_root/githome" /dev/null \
    GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid \
    GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid \
    -- git -C "$repo" "$@"
}
# w_run — run the wrapper as launchd would (a bare environment). Sets w_rc.
w_run() {
  w_rc=0
  chmod 300 "$w_dest"
  env -i HOME="$w_home" PATH="$w_bin:$PATH" TMPDIR="$w_root/tmp" \
    /bin/bash "$w_wrapper" </dev/null >/dev/null 2>&1 || w_rc=$?
  chmod 700 "$w_dest"
}
# w_archives — the archives in the destination, one name per line.
w_archives() {
  find "$w_dest" -type f -name 'private-backup-auto-*' | sed 's|.*/||' | LC_ALL=C sort
}
w_field() { yq -p=json -o=tsv "$1" "$w_state"; }
w_logged() { grep -Fq "$1" "$w_log"; }
w_notes_count() { if [[ -f "$w_notes" ]]; then wc -l < "$w_notes" | tr -d ' '; else echo 0; fi; }
# w_utc EPOCH — EPOCH as the wrapper writes a time.
w_utc() {
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}
# w_set_state LAST_COMPLETE_EPOCH LAST_ATTEMPT_DAY ARCHIVES [PENDING] — a
# record as the wrapper writes it, after a failed attempt on
# LAST_ATTEMPT_DAY (empty: 2026-11-30, not today), or with PENDING after an
# attempt that was stopped, with the last complete backup at
# LAST_COMPLETE_EPOCH (0: none). ARCHIVES is written as given, so a case can
# make it a string. The count runs since 2026-11-01.
w_since="2026-11-01T00:00:00Z"
w_set_state() {
  local complete="" result=failed code=4
  [[ "$1" -gt 0 ]] && complete="$(w_utc "$1")"
  [[ -n "${4:-}" ]] && result=started code=null
  mkdir -p "${w_state%/*}"
  printf '{"schema_version": 1, "last_attempt": "2026-11-30T03:00:00Z", "last_attempt_epoch": 1796007600, "last_attempt_day": "%s", "last_result": "%s", "last_exit": %s, "last_archive": "", "last_complete": "%s", "last_complete_epoch": %s, "archives": %s, "count_since": "%s", "pending_archive": "%s"}\n' \
    "${2:-2026-11-30}" "$result" "$code" "$complete" "$1" "$3" "$w_since" "${4:-}" > "$w_state"
}
# w_edit EXPR — change the record in place with a yq expression.
w_edit() { yq -i -p=json -o=json "$1" "$w_state"; }
# w_asides — the records the wrapper moved aside, one per line.
w_asides() { find "${w_state%/*}" -name "${w_state##*/}.unreadable-*" | LC_ALL=C sort; }
name_re='^private-backup-auto-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.age$'

# 6a) Not configured: no destination file -> exit 0, nothing run or recorded.
printf '%s\n' "$w_root/none" > "$w_root/source-path"
w_run
if [[ "$w_rc" -eq 0 ]] && w_logged "not configured" && [[ ! -e "$w_state" && "$(w_notes_count)" -eq 0 && -z "$(w_archives)" ]]; then
  pass "without the destination file the wrapper exits 0 and records nothing"
else
  miss "without the destination file the wrapper must exit 0 and record nothing (rc $w_rc)"
fi

# The real private-backup.sh, from a throwaway repo's main.
age_gate="$(ci_gate command -v age-keygen)"
if [[ "$age_gate" == run ]] && ! command -v age >/dev/null 2>&1; then
  age_gate="$(ci_gate command -v age)"
fi
case "$age_gate" in
  fail) miss "age/age-keygen not found on CI; the wrapper's real backup cases must run there" ;;
  skip) warn "age/age-keygen not found; skipping the wrapper's real backup cases" ;;
esac
if [[ "$age_gate" == run ]]; then
  real_repo="$w_root/real-repo"
  mkdir -p "$real_repo"
  cp -R "$DOTFILES_ROOT/scripts" "$DOTFILES_ROOT/.chezmoidata" "$real_repo/"
  run_git "$real_repo" init --quiet --initial-branch=main
  run_git "$real_repo" add -A
  run_git "$real_repo" commit --quiet -m main
  main_commit="$(run_git "$real_repo" rev-parse HEAD)"
  # The checkout sits on a feature branch whose private-backup.sh is poison,
  # with a poisoned uncommitted lib-policy.sh on top: neither may run.
  run_git "$real_repo" checkout --quiet -b feature
  printf '#!/bin/sh\n: > %s\n' "$(shell_single_quote "$w_root/poisoned-branch")" > "$real_repo/scripts/private-backup.sh"
  run_git "$real_repo" commit --quiet -am poison
  printf ': > %s\n' "$(shell_single_quote "$w_root/poisoned-dirty")" >> "$real_repo/scripts/lib-policy.sh"
  printf '%s\n' "$real_repo" > "$w_root/source-path"
  age-keygen -o "$w_root/id.txt" 2>/dev/null
  age-keygen -y "$w_root/id.txt" > "$w_home/.config/dotfiles/private-backup.recipient"
  printf 'export FIXTURE=1\n' > "$w_home/.zshrc.local"
  printf '%s/\n' "$w_dest" > "$w_dest_file"

  # 6b) Configured and never backed up: one archive of the fixed name form,
  #     from main, complete, recorded, nothing notified.
  w_run
  first="$(w_archives)"
  if [[ "$w_rc" -eq 0 && "$first" =~ $name_re ]] \
    && [[ "$(w_field .last_result)" == complete && "$(w_field .archives)" == 1 \
      && "$(w_field .last_archive)" == "$first" && "$(w_field .last_exit)" == 0 \
      && "$(w_field .last_complete_epoch)" =~ ^[1-9][0-9]*$ \
      && "$(w_field .last_attempt_day)" == "$(date +%Y-%m-%d)" \
      && "$(w_field .count_since)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    && [[ -z "$(w_asides)" && "$(yq -p=json -o=tsv '.archive' "$w_marker")" == "$first" ]] \
    && w_logged "backing up from main ($main_commit) as $first" && w_logged "complete: $first" \
    && [[ "$(w_notes_count)" -eq 0 ]]; then
    pass "a due run writes one archive of the fixed name form from main, records it complete and notifies nothing"
  else
    cat "$w_log" >&2
    miss "a due run must write one archive from main and record it complete (rc $w_rc, archives: ${first:-none})"
  fi
  if [[ ! -e "$w_root/poisoned-branch" && ! -e "$w_root/poisoned-dirty" ]]; then
    pass "neither the checked-out feature branch's script nor an uncommitted edit ran"
  else
    miss "the wrapper ran a feature branch's script or an uncommitted edit; it must take main's"
  fi
  extract="$w_root/extract"
  mkdir -p "$extract"
  if [[ -n "$first" ]] && age -d -i "$w_root/id.txt" "$w_dest/$first" | { tar -xf - -C "$extract" && cat > /dev/null; } \
    && [[ -f "$extract/manifest.json" ]] && cmp -s "$w_home/.zshrc.local" "$extract/files/.zshrc.local"; then
    pass "the archive decrypts with the fixture identity and holds the captured file"
  else
    miss "the archive must decrypt with the fixture identity and hold .zshrc.local"
  fi
  if [[ -z "$(find "$w_root/tmp" -mindepth 1 -maxdepth 1 -name 'dotfiles-private-backup-auto.*')" ]]; then
    pass "the taken-out tree is removed after the run"
  else
    miss "the wrapper left its temporary tree behind"
  fi

  # 6c) Run again at once: not due, nothing new.
  w_run
  if [[ "$w_rc" -eq 0 ]] && w_logged "not due" && [[ "$(w_archives)" == "$first" && "$(w_notes_count)" -eq 0 ]]; then
    pass "a run within 7 days of the last complete backup exits 0 and writes nothing"
  else
    miss "a run within 7 days must not back up (rc $w_rc)"
  fi

  # 6d) Due (8 days) but already tried today: nothing; tried yesterday: runs.
  w_set_state "$(($(date +%s) - 8 * 86400))" "$(date +%Y-%m-%d)" 1
  w_run
  if [[ "$w_rc" -eq 0 ]] && tail -n 1 "$w_log" | grep -Fq "due, but already tried today" && [[ "$(w_archives)" == "$first" ]]; then
    pass "a due run that was already tried today waits for tomorrow"
  else
    miss "a due run already tried today must not back up again (rc $w_rc)"
  fi
  w_set_state "$(($(date +%s) - 8 * 86400))" "" 1
  w_run
  if [[ "$w_rc" -eq 0 && "$(w_archives | wc -l | tr -d ' ')" -eq 2 && "$(w_field .archives)" == 2 ]] \
    && [[ "$(w_field .last_result)" == complete ]]; then
    pass "a run 8 days after the last complete backup backs up again and counts 2 archives"
  else
    miss "a run 8 days after the last complete backup must back up again (rc $w_rc)"
  fi
fi

# A fake private-backup.sh on main, told what to do per case, for the
# outcomes the real one does not give on demand.
fake_repo="$w_root/fake-repo"
mkdir -p "$fake_repo/scripts" "$fake_repo/.chezmoidata"
printf 'x: 1\n' > "$fake_repo/.chezmoidata/x.yaml"
cat > "$fake_repo/scripts/private-backup.sh" <<SH
#!/bin/sh
printf '%s\n' "\$*" > $(shell_single_quote "$w_root/fake-argv")
out="\$3"
name="\${out##*/}"
marker="\$HOME/.local/state/dotfiles/private-backup.json"
mkdir -p "\${marker%/*}"
case "\$(cat $(shell_single_quote "$w_root/fake-mode"))" in
  incomplete) : > "\$out"; printf '{"archive":"%s","capture_incomplete":true}\n' "\$name" > "\$marker" ;;
  other) : > "\$out"; printf '{"archive":"manual.age","capture_incomplete":false}\n' > "\$marker" ;;
  nofield) : > "\$out"; printf '{"archive":"%s"}\n' "\$name" > "\$marker" ;;
  fail-written) : > "\$out"; exit 3 ;;
  fail) exit 4 ;;
  zero-nofile) printf '{"archive":"%s","capture_incomplete":false}\n' "\$name" > "\$marker" ;;
  complete) : > "\$out"; printf '{"archive":"%s","capture_incomplete":false}\n' "\$name" > "\$marker" ;;
  nularchive) : > "\$out"; printf '{"archive":"%s%s","capture_incomplete":false}\n' "\$name" '\u0000' > "\$marker" ;;
  strfalse) : > "\$out"; printf '{"archive":"%s","capture_incomplete":"false"}\n' "\$name" > "\$marker" ;;
  lock-state) : > "\$out"; printf '{"archive":"%s","capture_incomplete":false}\n' "\$name" > "\$marker"; chmod 500 "\${marker%/*}" ;;
  term) : > "\$out"; printf '{"archive":"%s","capture_incomplete":false}\n' "\$name" > "\$marker"; kill -TERM "\$PPID" ;;
esac
exit 0
SH
run_git "$fake_repo" init --quiet --initial-branch=main
run_git "$fake_repo" add -A
run_git "$fake_repo" commit --quiet -m fake
printf '%s\n' "$fake_repo" > "$w_root/source-path"
printf '%s\n' "$w_dest" > "$w_dest_file"

# w_fake_case MODE — run the wrapper with the fake in MODE from a due record
# that counted 5 archives. Sets before_notes.
w_fake_case() {
  printf '%s\n' "$1" > "$w_root/fake-mode"
  w_set_state 0 "" 5
  before_notes="$(w_notes_count)"
  w_run
}
# w_outcome RESULT EXIT ARCHIVES NOTE — the record and the one new note.
w_outcome() {
  [[ "$w_rc" -eq 1 && "$(w_field .last_result)" == "$1" && "$(w_field .last_exit)" == "$2" \
    && "$(w_field .archives)" == "$3" && "$(w_field .last_complete_epoch)" == 0 \
    && "$(w_notes_count)" -eq $((before_notes + 1)) ]] \
    && tail -n 1 "$w_notes" | grep -Fxq "$4"
}

# 6e) The arguments private-backup.sh gets.
w_fake_case incomplete
argv="$(cat "$w_root/fake-argv" 2>/dev/null || true)"
argv_re="^backup --out $w_dest/private-backup-auto-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\\.age --yes\$"
if [[ "$argv" =~ $argv_re ]]; then
  pass "private-backup.sh gets backup --out DEST/NAME --yes"
else
  miss "private-backup.sh must get backup --out DEST/NAME --yes (got: $argv)"
fi
# 6f) Incomplete: counted as an archive, not as a complete backup, notified.
if w_outcome incomplete 0 6 "Automatic backup was incomplete. See ~/Library/Logs/dotfiles-private-backup.log" \
  && w_logged "INCOMPLETE: files can be missing from "; then
  pass "an incomplete capture is not counted complete and is notified"
else
  miss "an incomplete capture must be recorded incomplete and notified (rc $w_rc)"
fi
# 6g) The marker names another archive (a manual run in between), or has no
#     capture_incomplete: unknown, not counted, notified.
for mode in other nofield strfalse nularchive; do
  w_fake_case "$mode"
  if w_outcome unknown 0 6 "Automatic backup could not be confirmed. See ~/Library/Logs/dotfiles-private-backup.log"; then
    pass "a marker that does not speak for this run ($mode) is not counted complete and is notified"
  else
    miss "a marker that does not speak for this run ($mode) must be recorded unknown and notified (rc $w_rc)"
  fi
done
# 6h) Failures: the archive is counted when it is there, never when not.
w_fake_case fail-written
if w_outcome failed 3 6 "Automatic backup failed (exit 3). See ~/Library/Logs/dotfiles-private-backup.log"; then
  pass "a failed run that left its archive is recorded failed with the archive counted"
else
  miss "a failed run that left its archive must be recorded failed (exit 3) with the archive counted (rc $w_rc)"
fi
w_fake_case fail
if w_outcome failed 4 5 "Automatic backup failed (exit 4). See ~/Library/Logs/dotfiles-private-backup.log" \
  && [[ -z "$(w_field .last_archive)" ]]; then
  pass "a failed run without an archive is recorded failed and counts nothing"
else
  miss "a failed run without an archive must be recorded failed (exit 4) and count nothing (rc $w_rc)"
fi
w_fake_case zero-nofile
if w_outcome failed 0 5 "Automatic backup failed (exit 0). See ~/Library/Logs/dotfiles-private-backup.log"; then
  pass "exit 0 without the archive at --out is a failure"
else
  miss "exit 0 without the archive at --out must be recorded failed (rc $w_rc)"
fi
# 6h-2) A yq older than 4.54.1 has no if in its expressions and could read
#       neither the record nor the marker: nothing is backed up, the record
#       stays as it is (not moved aside, no new count), the log names the yq,
#       one note that says why (#798). Once yq is up to date the same record
#       is read again.
w_yq_old="$w_root/yq-old"
mkdir -p "$w_yq_old"
write_old_yq "$w_yq_old/yq"
printf 'complete\n' > "$w_root/fake-mode"
: > "$w_root/fake-argv"
w_set_state 0 "" 5
w_before="$(cksum < "$w_state")"
before_notes="$(w_notes_count)"
w_bin_kept="$w_bin"
w_bin="$w_yq_old:$w_bin"
w_run
w_bin="$w_bin_kept"
if [[ "$w_rc" -eq 1 && "$(cksum < "$w_state")" == "$w_before" && -z "$(w_asides)" && ! -s "$w_root/fake-argv" \
  && "$(w_notes_count)" -eq $((before_notes + 1)) ]] \
  && tail -n 1 "$w_log" | grep -Fq "not backing up: this yq cannot read the record; yq 4.54.1 or later is needed ($w_yq_old/yq: yq (https://github.com/mikefarah/yq/) version v4.53.6)" \
  && tail -n 1 "$w_notes" | grep -Fxq "Automatic backup did not run: yq 4.54.1 or later is needed. See ~/Library/Logs/dotfiles-private-backup.log"; then
  pass "a yq without if stops the run before the record is touched, and the log and the note say why"
else
  miss "a yq without if must stop the run and leave the record as it is (rc $w_rc, asides: $(w_asides))"
fi
w_run
if [[ "$w_rc" -eq 0 && "$(w_field .last_result)" == complete && "$(w_field .archives)" == 6 && -z "$(w_asides)" ]]; then
  pass "with a yq that has if the same record is read and its count goes on"
else
  miss "with a yq that has if the same record must be read and its count go on (rc $w_rc)"
fi
w_set_state 0 "" 5
w_edit '.last_attempt_day = "'"$(date +%Y-%m-%d)"'"'
# 6i) Tried today: the next start waits for tomorrow, without a new note.
before_notes="$(w_notes_count)"
w_run
if [[ "$w_rc" -eq 0 ]] && [[ "$(w_notes_count)" -eq "$before_notes" ]] && tail -n 1 "$w_log" | grep -Fq "already tried today"; then
  pass "after a failure the next start the same day does nothing and notifies nothing"
else
  miss "after a failure the next start the same day must wait for tomorrow (rc $w_rc)"
fi

# 6j) Stops before private-backup.sh: recorded failed with exit null, the
#     record's count kept, notified once.
# w_stop_case TEXT — run from a due record of 5 archives, expect TEXT logged.
w_stop_case() {
  : > "$w_root/fake-argv"
  w_set_state 0 "" 5
  before_notes="$(w_notes_count)"
  w_run
  [[ "$w_rc" -eq 1 && "$(w_field .last_result)" == failed && "$(w_field .last_exit)" == null \
    && "$(w_field .archives)" == 5 && ! -s "$w_root/fake-argv" \
    && "$(w_notes_count)" -eq $((before_notes + 1)) ]] \
    && w_logged "not backing up: $1" \
    && tail -n 1 "$w_notes" | grep -Fxq "Automatic backup did not run. See ~/Library/Logs/dotfiles-private-backup.log"
}
printf 'relative/dir\n' > "$w_dest_file"
if w_stop_case "$w_dest_file must hold one absolute directory path on one line"; then
  pass "a relative destination stops the run, recorded and notified"
else
  miss "a relative destination must stop the run (rc $w_rc)"
fi
printf '%s\n%s\n' "$w_dest" "$w_dest" > "$w_dest_file"
if w_stop_case "$w_dest_file must hold one absolute directory path on one line"; then
  pass "a destination file of two lines stops the run"
else
  miss "a destination file of two lines must stop the run (rc $w_rc)"
fi
printf '%s\n\n' "$w_dest" > "$w_dest_file"
if w_stop_case "$w_dest_file must hold one absolute directory path on one line"; then
  pass "a destination file with a blank line after the path stops the run"
else
  miss "a destination file with a blank line after the path must stop the run (rc $w_rc)"
fi
printf '%s' "$w_dest" > "$w_dest_file"
printf 'complete\n' > "$w_root/fake-mode"
w_set_state 0 "" 5
w_run
if [[ "$w_rc" -eq 0 && "$(w_field .last_result)" == complete ]]; then
  pass "a destination file without a final line break is read as its one line"
else
  miss "a destination file without a final line break must be read as its one line (rc $w_rc)"
fi
printf '%s\0\n' "$w_dest" > "$w_dest_file"
if w_stop_case "$w_dest_file must hold one absolute directory path on one line"; then
  pass "a destination file holding a NUL byte stops the run"
else
  miss "a destination file holding a NUL byte must stop the run (rc $w_rc)"
fi
printf '%s\n' "$w_root/missing" > "$w_dest_file"
if w_stop_case "the destination directory named in $w_dest_file does not exist"; then
  pass "a missing destination directory stops the run"
else
  miss "a missing destination directory must stop the run (rc $w_rc)"
fi
rm -f "$w_dest_file"
mkdir "$w_dest_file"
if w_stop_case "$w_dest_file is not a regular file"; then
  pass "a destination file that is a directory stops the run"
else
  miss "a destination file that is a directory must stop the run (rc $w_rc)"
fi
rmdir "$w_dest_file"
printf '%s\n' "$w_dest" > "$w_dest_file"
run_git "$fake_repo" branch --quiet -m main other
if w_stop_case "the repository has no local main branch"; then
  pass "a repository without a local main stops the run"
else
  miss "a repository without a local main must stop the run (rc $w_rc)"
fi
run_git "$fake_repo" branch --quiet -m other main
run_git "$fake_repo" rm --quiet -r .chezmoidata
run_git "$fake_repo" commit --quiet -m "no data"
if w_stop_case "scripts/ and .chezmoidata/ could not be taken out of main"; then
  pass "a main without .chezmoidata/ stops the run"
else
  miss "a main without .chezmoidata/ must stop the run (rc $w_rc)"
fi
run_git "$fake_repo" revert --quiet --no-edit HEAD >/dev/null

# 6k) A record that cannot be read (not JSON, or a count that is a string
#     such as "08", which bash arithmetic would read as octal) is moved aside,
#     never overwritten, and a new count starts from now; the run goes ahead.
# Also a record whose result is not one of the wrapper's words, and one
#     whose last complete time disagrees with its epoch (an epoch of
#     yesterday, which would read as not due, with a time of January).
# A line break inside a field (count_since here), a complete result with
#     exit 1, and a complete result that still names a pending archive (it
#     would be counted twice) are refused the same way.
#     A line break at the end of the last field (pending_archive), which
#     $(...) would strip, is refused too.
#     A NUL in a string (pending_archive here), which $(...) would drop
#     without a trace, is refused too.
for bad in json string result mismatch newline trailing nul exit pending; do
  rm -f "$w_state" "$w_state".unreadable-*
  case "$bad" in
    json) printf 'not json\n' > "$w_state" ;;
    string) w_set_state 0 "" '"08"' ;;
    result)
      w_set_state 0 "" 5
      w_edit '.last_result = "bogus"'
      ;;
    mismatch)
      w_set_state "$(($(date +%s) - 86400))" "" 5
      w_edit '.last_complete = "2026-01-01T00:00:00Z"'
      ;;
    newline)
      # A run that stopped before private-backup.sh keeps a pending name;
      # read would stop at the line break and drop it, leaving a record
      # that passes every other rule.
      w_set_state 0 "" 5
      w_edit '.last_exit = null | .pending_archive = "private-backup-auto-20261130T030000Z-0123abcd.age" | .count_since = "2026-11-01T00:00:00Z\nx"'
      ;;
    trailing)
      w_set_state 0 "" 5 "private-backup-auto-20261130T030000Z-0123abcd.age"
      w_edit '.pending_archive = .pending_archive + "\n"'
      ;;
    nul)
      w_set_state 0 "" 5 "private-backup-auto-20261130T030000Z-0123abcd.age"
      sed 's/0123abcd\.age"}/0123abcd.age\\u0000"}/' "$w_state" > "$w_state.edit"
      mv "$w_state.edit" "$w_state"
      ;;
    exit | pending)
      w_set_state "$(($(date +%s) - 86400))" "" 5
      w_edit '.last_result = "complete" | .last_exit = 0 | .last_archive = "private-backup-auto-20261130T030000Z-0123abcd.age" | .last_attempt = .last_complete | .last_attempt_epoch = .last_complete_epoch'
      if [[ "$bad" == exit ]]; then
        w_edit '.last_exit = 1'
      else
        w_edit '.pending_archive = "private-backup-auto-20261130T030000Z-0123abcd.age"'
      fi
      ;;
  esac
  cp "$w_state" "$w_root/bad-record"
  printf 'other\n' > "$w_root/fake-mode"
  w_run
  aside="$(w_asides)"
  if [[ "$w_rc" -eq 1 && -n "$aside" ]] && cmp -s "$w_root/bad-record" "$aside" \
    && w_logged "could not be read; moved it to $aside and started a new count" \
    && [[ "$(w_field .archives)" == 1 && "$(w_field .last_result)" == unknown && "$(w_field .count_since)" != "$w_since" ]]; then
    pass "an unreadable record ($bad) is moved aside unchanged and a new count starts"
  else
    miss "an unreadable record ($bad) must be moved aside and a new count started (rc $w_rc)"
  fi
done
rm -f "$w_state".unreadable-*
w_set_state "$(($(date +%s) + 86400))" "" 7
w_run
if [[ "$(w_field .archives)" == 8 && "$(w_field .last_attempt_day)" == "$(date +%Y-%m-%d)" ]]; then
  pass "a last complete backup dated in the future is due"
else
  miss "a last complete backup dated in the future must be due (rc $w_rc)"
fi

# 6l) The record cannot be written: before the backup -> nothing backed up;
#     after it -> exit 1, notified, the record still says the run started
#     (so the next start today waits for tomorrow).
#     Skipped as root, whom a 0500 directory does not stop.
if [[ "$(id -u)" != "0" ]]; then
  w_state_dir="${w_state%/*}"
  : > "$w_root/fake-argv"
  w_set_state 0 "" 5
  chmod 500 "$w_state_dir"
  before_notes="$(w_notes_count)"
  w_run
  chmod 700 "$w_state_dir"
  if [[ "$w_rc" -eq 1 && ! -s "$w_root/fake-argv" && "$(w_field .archives)" == 5 ]] \
    && w_logged "not backing up: the record $w_state could not be written" \
    && [[ "$(w_notes_count)" -eq $((before_notes + 1)) ]]; then
    pass "a record that cannot be written before the backup stops the run before private-backup.sh"
  else
    miss "a record that cannot be written before the backup must stop the run (rc $w_rc)"
  fi
  printf 'lock-state\n' > "$w_root/fake-mode"
  w_set_state 0 "" 5
  before_notes="$(w_notes_count)"
  w_run
  chmod 700 "$w_state_dir"
  pending_name="$(w_field .pending_archive)"
  if [[ "$w_rc" -eq 1 && "$(w_field .last_result)" == started && "$(w_field .last_attempt_day)" == "$(date +%Y-%m-%d)" ]] \
    && [[ "$pending_name" =~ $name_re && -f "$w_dest/$pending_name" && "$(w_field .archives)" == 5 ]] \
    && w_logged "could not be recorded in $w_state; the record still says this run started" \
    && tail -n 1 "$w_notes" | grep -Fxq "Automatic backup result could not be recorded. See ~/Library/Logs/dotfiles-private-backup.log" \
    && [[ "$(w_notes_count)" -eq $((before_notes + 1)) ]]; then
    pass "a result that cannot be recorded exits 1, is notified, and leaves the run recorded as started"
  else
    miss "a result that cannot be recorded must exit 1 and leave the run recorded as started (rc $w_rc)"
  fi
  # The next day's run counts that archive by its name, then its own.
  w_edit '.last_attempt_day = "2026-11-30"'
  printf 'complete\n' > "$w_root/fake-mode"
  w_run
  if [[ "$w_rc" -eq 0 && "$(w_field .archives)" == 7 && -z "$(w_field .pending_archive)" ]] \
    && w_logged "counted $pending_name, written by a run whose result was not recorded"; then
    pass "the next run counts the archive of a run whose result was not recorded, then its own"
  else
    miss "the next run must count the archive of a run whose result was not recorded (rc $w_rc, archives $(w_field .archives))"
  fi
fi

# 6m) Stopped by TERM during the backup: the record says started, and the
#     next start the same day waits for tomorrow.
printf 'term\n' > "$w_root/fake-mode"
w_set_state 0 "" 5
w_run
term_rc="$w_rc"
w_run
if [[ "$term_rc" -eq 143 && "$(w_field .last_result)" == started && "$w_rc" -eq 0 ]] \
  && tail -n 1 "$w_log" | grep -Fq "due, but already tried today" \
  && [[ -z "$(find "$w_root/tmp" -mindepth 1 -maxdepth 1 -name 'dotfiles-private-backup-auto.*')" ]]; then
  pass "a run stopped by TERM stays recorded as started, removes its tree, and is not retried the same day"
else
  miss "a run stopped by TERM must stay recorded as started and not be retried the same day (rc $term_rc, then $w_rc)"
fi
w_edit '.last_attempt_day = "2026-11-30"'
printf 'complete\n' > "$w_root/fake-mode"
w_run
if [[ "$w_rc" -eq 0 && "$(w_field .archives)" == 7 ]]; then
  pass "the archive of a run stopped by TERM is counted by the next run"
else
  miss "the archive of a run stopped by TERM must be counted by the next run (archives $(w_field .archives))"
fi
# A pending name that is not in the destination is not counted.
w_set_state 0 "" 5 "private-backup-auto-20261130T030000Z-0123abcd.age"
w_run
if [[ "$w_rc" -eq 0 && "$(w_field .archives)" == 6 ]] \
  && w_logged "private-backup-auto-20261130T030000Z-0123abcd.age, named by a run whose result was not recorded, is not in the destination; not counted"; then
  pass "a pending archive that is not in the destination is not counted"
else
  miss "a pending archive that is not in the destination must not be counted (archives $(w_field .archives))"
fi

# 6n) A symbolic link in main's scripts/ (here private-backup.sh pointing at
#     a script outside the archive) stops the run; the target never runs.
printf '#!/bin/sh\n: > %s\n' "$(shell_single_quote "$w_root/poisoned-link")" > "$w_root/outside.sh"
chmod 755 "$w_root/outside.sh"
run_git "$fake_repo" rm --quiet scripts/private-backup.sh
mkdir -p "$fake_repo/scripts"
ln -s "$w_root/outside.sh" "$fake_repo/scripts/private-backup.sh"
run_git "$fake_repo" add scripts/private-backup.sh
run_git "$fake_repo" commit --quiet -m link
if w_stop_case "main ($(run_git "$fake_repo" rev-parse HEAD)) has a symbolic link under scripts/ or .chezmoidata/" \
  && [[ ! -e "$w_root/poisoned-link" ]]; then
  pass "a symbolic link in main's scripts/ stops the run and its target never runs"
else
  miss "a symbolic link in main's scripts/ must stop the run before anything runs (rc $w_rc)"
fi
run_git "$fake_repo" revert --quiet --no-edit HEAD >/dev/null

if [[ "$status" -eq 0 ]]; then
  ok "private-backup-auto tests passed"
fi
exit "$status"
