#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

NPMRC_TEMPLATE="$DOTFILES_ROOT/dot_npmrc.tmpl"
CHEZMOIIGNORE="$DOTFILES_ROOT/.chezmoiignore"

status=0

check_file_contains() {
  local name="$1"
  local file="$2"
  local needle="$3"
  if grep -Fq "$needle" "$file"; then
    ok "test passed: $name"
  else
    fail "test failed: $name (missing in $file: $needle)"
    status=1
  fi
}

# Whole-line match: substring matches (e.g. a comment that mentions the
# entry) must not satisfy ignore-entry presence checks.
check_file_has_line() {
  local name="$1"
  local file="$2"
  local line="$3"
  if grep -Fxq "$line" "$file"; then
    ok "test passed: $name"
  else
    fail "test failed: $name (missing exact line in $file: $line)"
    status=1
  fi
}

section "static checks: dot_npmrc.tmpl"

if [[ ! -f "$NPMRC_TEMPLATE" ]]; then
  fail "missing template: $NPMRC_TEMPLATE"
  exit 1
fi

check_file_contains "gated on enforce mode" "$NPMRC_TEMPLATE" 'eq $caps.npmHardeningMode "enforce"'
for needle in "ignore-scripts=true" "save-exact=true" "fund=false" "audit=true" "min-release-age=7"; do
  check_file_contains "hardening setting: $needle" "$NPMRC_TEMPLATE" "$needle"
done

if grep -Eq '_authToken|registry=|^//' "$NPMRC_TEMPLATE"; then
  fail "test failed: template contains token or registry configuration"
  status=1
else
  ok "test passed: no token or registry configuration in template"
fi

# min-release-age-exclude names packages the 7-day wait skips: the managed
# npmrc sets none, and doctor warns on any entry (#443).
if grep -Eq '^[[:space:]]*min-release-age-exclude' "$NPMRC_TEMPLATE"; then
  fail "test failed: template sets min-release-age-exclude (packages skipping the 7-day wait)"
  status=1
else
  ok "test passed: template sets no min-release-age-exclude"
fi

section "static checks: .chezmoiignore"

if [[ ! -f "$CHEZMOIIGNORE" ]]; then
  fail "missing file: $CHEZMOIIGNORE"
  exit 1
fi

check_file_contains "ignore generated from module paths" "$CHEZMOIIGNORE" 'range $module.paths'

# Allowlist (#207): repo files (README.md, docs, scripts, ...) are never
# applied because nothing declares them — the "**" root ignores every
# target that is not un-ignored by a module path. test-render.sh pins the
# resulting managed set per profile and scans the source for undeclared
# entries; here only the allowlist root is pinned statically.
check_file_has_line "allowlist root: every undeclared target is ignored" "$CHEZMOIIGNORE" '**'

section "consistency: module path gates (modules.yaml)"

check_module_gate() {
  local name="$1"
  local module="$2"
  local expected_paths="$3"
  local expected_requires="$4"
  if [[ "$(module_paths "$module")" == "$expected_paths" \
     && "$(module_requires "$module")" == "$expected_requires" ]]; then
    ok "test passed: $name"
  else
    fail "test failed: $name (paths/requires mismatch for $module)"
    status=1
  fi
}

check_module_gate ".npmrc managed only with npmHardeningMode=enforce" \
  "supply-chain-npm" ".npmrc" "npmHardeningMode enforce"
check_module_gate "mise config managed only with enableRuntimeManagement" \
  "runtime" ".config/mise/config.toml" "enableRuntimeManagement true"

section "consistency: doctor enforce expectations"

# npm_honor_age_check — the age term of the current npm form. doctor honors
# min-release-age with `before` unset in the branch that prints
# `ok "npm min-release-age=7 honored (before unset)"`, and test-doctor runs
# that form only at ages 1 (warned) and 7 (honored), so a condition loosened
# to take other ages as well (e.g. `-ge 5`) passes those runs. Each such
# branch's condition (the if/elif statement just before the ok line, its
# backslash continuations joined, so a reflow still matches) must test the
# age only as `"$npm_age" == "7"`, at least once, and hold no `||`. Its other
# terms are pinned by behavior in test-doctor.sh. Prints why on failure.
npm_honor_age_check() {
  awk -v marker='ok "npm min-release-age=7 honored (before unset)"' -v term='"$npm_age" == "7"' '
    {
      if (cont) { stmt = stmt " " $0 } else { prev = stmt; stmt = $0 }
      cont = (stmt ~ /\\$/)
      if (cont) sub(/\\$/, "", stmt)
      if (cont || !index($0, marker)) next
      found++
      why = ""
      if (prev !~ /^[[:space:]]*(if|elif)[[:space:]].*[[:space:]]then[[:space:]]*$/) why = "no if/elif condition just before it"
      else if (index(prev, "||")) why = "its condition has ||"
      n = 0
      rest = prev
      while (why == "" && (i = index(rest, "npm_age")) > 0) {
        if (substr(rest, i + 7, 1) !~ /[A-Za-z0-9_]/) {
          n++
          if (i < 3 || substr(rest, i - 2, length(term)) != term ||
            substr(rest, i - 2 + length(term), 1) !~ /[[:space:]]/) why = "its condition tests npm_age other than as " term
        }
        rest = substr(rest, i + 7)
      }
      if (why == "" && n == 0) why = "its condition does not test npm_age"
      if (why != "") { print "the ok on line " NR ": " why ": " prev; bad = 1 }
    }
    END {
      if (!found) { print "no line " marker; exit 1 }
      exit bad
    }' "$SCRIPT_DIR/doctor.sh"
}

while IFS= read -r line; do
  key="${line%%=*}"
  if [[ "$key" == "min-release-age" ]]; then
    # The 7-day wait has two forms by npm version (#443), and doctor accepts
    # both. The current form (min-release-age=7 with `before` unset) and the
    # min-release-age-exclude count are pinned by behavior in test-doctor.sh
    # (NPM-E..Y), except the age of the current form, which those runs set
    # only to 1 and 7: npm_honor_age_check (above) pins it. Older npm
    # flattened the age into `before` (now - <days>): doctor verifies that
    # cutoff is ~7 days ago through npm_before_within_age_window (exercised
    # below). test-doctor's runs do not tell a loosened tolerance from the
    # real one, so require the exact call args (days=7, tolerance=43200): a
    # wrong age (e.g. `1 43200`) or a loosened window (e.g. `7 90000`) must
    # break this test, locking the 7-day (+/-12h) contract.
    if npm_age_why="$(npm_honor_age_check)"; then
      ok "test passed: doctor honors min-release-age with before unset only at 7 (current npm)"
    else
      fail "test failed: doctor.sh must honor min-release-age with before unset only when \"\$npm_age\" == \"7\" ($npm_age_why)"
      status=1
    fi
    if grep -Eq 'npm_before_within_age_window .* 7 43200([[:space:]]|;|$)' "$SCRIPT_DIR/doctor.sh"; then
      ok "test passed: doctor verifies min-release-age via before cutoff (7d +/-12h, older npm)"
    else
      fail "test failed: doctor.sh must call npm_before_within_age_window with '7 43200'"
      status=1
    fi
    continue
  fi
  if grep -Fq "$line" "$SCRIPT_DIR/doctor.sh"; then
    ok "test passed: doctor expects $line"
  else
    fail "test failed: doctor.sh does not expect template setting: $line"
    status=1
  fi
done < <(grep -E '^[a-z-]+=' "$NPMRC_TEMPLATE")

# doctor counts min-release-age-exclude in `npm config list --json`; the count
# is pinned by behavior in test-doctor.sh, whose fake npm writes nothing to
# stderr and ignores the arguments it does not know, so those runs see
# neither whether npm's own stderr is kept out of the report nor an argument
# added to the call (e.g. `--location=global`, which lists one source only).
# The whole command substitution is pinned here, on a line that is not a
# comment; npm_quiet adds its three options to every call (#767).
if awk -v call='"$(npm_quiet config list --json 2>/dev/null)"' \
  '$0 !~ /^[[:space:]]*#/ && index($0, call) { found = 1 } END { exit !found }' "$SCRIPT_DIR/doctor.sh"; then
  ok "test passed: doctor reads npm config list --json with no other argument and npm's stderr discarded"
else
  fail "test failed: doctor.sh must read \"\$(npm_quiet config list --json 2>/dev/null)\""
  status=1
fi

section "unit: npm before cutoff window (min-release-age=7, older npm form)"

check_window() {
  local name="$1" expected_rc="$2"; shift 2
  local actual_rc=0
  npm_before_within_age_window "$@" || actual_rc=1
  if [[ "$actual_rc" == "$expected_rc" ]]; then
    ok "test passed: $name"
  else
    fail "test failed: $name (rc=$actual_rc, want $expected_rc)"
    status=1
  fi
}

# Fixed reference instant so the assertions are deterministic.
now=1781000000
day=86400
tol=43200
# Honored: cutoff exactly 7 days ago, and a few seconds inside the window.
check_window "exactly 7 days ago is honored"        0 $(( now - 7*day ))       "$now" 7 "$tol"
check_window "7 days minus 30s still honored"       0 $(( now - 7*day + 30 ))  "$now" 7 "$tol"
# Rejected: a shorter age (Codex's min-release-age=1 case) is not the 7d policy.
check_window "1 day ago is rejected (too short)"    1 $(( now - 1*day ))       "$now" 7 "$tol"
check_window "6 days ago is rejected (off by 1d)"   1 $(( now - 6*day ))       "$now" 7 "$tol"
check_window "8 days ago is rejected (off by 1d)"   1 $(( now - 8*day ))       "$now" 7 "$tol"
# Rejected: a hand-set far-future before disables the cooldown.
check_window "far-future before is rejected"        1 $(( now + 1000*day ))    "$now" 7 "$tol"
# Rejected: unset / non-numeric before (current npm leaves it null and doctor
# checks that form on its own, #443; parse failure).
check_window "empty before is rejected"             1 ""                       "$now" 7 "$tol"
check_window "non-numeric before is rejected"       1 "abc"                    "$now" 7 "$tol"
# Rejected: non-numeric now / days / tolerance fail closed (no coercion to 0).
check_window "non-numeric now is rejected"          1 $(( now - 7*day ))      "abc" 7 "$tol"
check_window "non-numeric days is rejected"         1 $(( now - 7*day ))      "$now" abc "$tol"
check_window "non-numeric tolerance is rejected"    1 $(( now - 7*day ))      "$now" 7 abc
# Honored: leading zeros are read base-10, not octal (no arithmetic error).
check_window "leading-zero before is honored"       0 "0$(( now - 7*day ))"   "$now" 7 "$tol"
check_window "leading-zero days=07 is honored"      0 $(( now - 7*day ))      "$now" 07 "$tol"

# Rendered content (#150): the static grep above pins the template SOURCE,
# not what a profile actually renders — a flipped gate condition would keep
# every static check green. Render for real when chezmoi is available (the
# render job runs this; the validate job has no chezmoi and skips).
section "rendered content (chezmoi)"
if ! command -v chezmoi >/dev/null 2>&1; then
  warn "chezmoi not found; skipping rendered-content checks (the CI render job runs them)"
else
  tmp_roots=()
  cleanup() {
    for dir in "${tmp_roots[@]:-}"; do
      [[ -n "$dir" ]] && rm -rf "$dir"
    done
  }
  trap cleanup EXIT

  # render_personal_into comes from test-lib.sh (caller-creates-root
  # contract; see the #150 leak note there).

  # enforce (personal default): every hardening line renders, tokens never do.
  enforce_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-npmrc-render.XXXXXX")"
  tmp_roots+=("$enforce_root")
  if render_personal_into "$DOTFILES_ROOT" "$enforce_root" \
    && [[ -f "$enforce_root/home/.npmrc" ]]; then
    for line in "ignore-scripts=true" "save-exact=true" "fund=false" "audit=true" "min-release-age=7"; do
      check_file_has_line "rendered enforce npmrc has: $line" "$enforce_root/home/.npmrc" "$line"
    done
    if grep -Eq '_authToken|registry=|^//' "$enforce_root/home/.npmrc"; then
      fail "test failed: rendered npmrc contains token or registry configuration"
      status=1
    else
      ok "test passed: rendered npmrc carries no token or registry configuration"
    fi
  else
    fail "test failed: personal (enforce) did not render ~/.npmrc"
    status=1
  fi

  # report: the supply-chain-npm module requires enforce, so ~/.npmrc must
  # leave the managed set entirely (not render as an empty file).
  flip_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-npmrc-flip.XXXXXX")"
  tmp_roots+=("$flip_root")
  # make_flipped_source, not a copy of the whole tree: .git and the ignored
  # local files of the working tree stay out of temp space (#647).
  make_flipped_source "$flip_root"
  set_capability_all "$flip_root/src" npmHardeningMode report
  report_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-npmrc-render.XXXXXX")"
  tmp_roots+=("$report_root")
  if render_personal_into "$flip_root/src" "$report_root"; then
    if [[ -e "$report_root/home/.npmrc" ]]; then
      fail "test failed: npmHardeningMode=report must not manage ~/.npmrc"
      status=1
    else
      ok "test passed: npmHardeningMode=report leaves ~/.npmrc unmanaged"
    fi
  else
    fail "test failed: apply failed with npmHardeningMode=report"
    status=1
  fi
fi

if [[ "$status" -eq 0 ]]; then
  ok "npmrc tests passed"
fi
exit "$status"
