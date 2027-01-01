#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

# The suite runs in parts on CI (#694), as test-doctor.sh does:
# TEST_POLICY_PART=N runs the setup below and part N only; unset or empty
# runs every part, as locally. CI runs each part alone, side by side with
# other suites (scripts/ci-run-suites.sh), so no part may rely on what a
# case of another part made. Each part is one contiguous range of cases
# inside `if policy_part N; then` ... `fi`; a helper more than one part uses
# belongs to the setup before part 1. Any other value stops the suite before
# it runs a case, so a typo cannot pass with nothing tested.
policy_parts=2
if [[ -n "${TEST_POLICY_PART-}" ]] \
  && ! [[ "$TEST_POLICY_PART" =~ ^[1-9]$ && "$TEST_POLICY_PART" -le "$policy_parts" ]]; then
  printf 'TEST_POLICY_PART must be empty or 1 to %s, got: %s\n' "$policy_parts" "$(display_safe "$TEST_POLICY_PART")" >&2
  exit 2
fi
policy_part() {
  [[ -z "${TEST_POLICY_PART-}" || "$TEST_POLICY_PART" == "$1" ]]
}

tmp_roots=()

cleanup() {
  local dir
  if [[ "${#tmp_roots[@]}" -eq 0 ]]; then
    return 0
  fi
  for dir in "${tmp_roots[@]}"; do
    rm -rf "$dir"
  done
}
# bash 3.2 exits 0 when set -u stops a script that has an EXIT trap (the trap
# sees $? = 0), so a part that reads a variable only another part sets would
# end early and still pass. The suite fails unless it reached its last line
# (policy_done) or is already failing (#694). Not in cleanup: it returns
# early when no fixture was made.
policy_done="" policy_exit_rc=0
trap 'policy_exit_rc=$?; cleanup; [[ -n "$policy_done" || "$policy_exit_rc" -ne 0 ]] || exit 1' EXIT

make_fixture() {
  fixture="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-policy-test.XXXXXX")"
  tmp_roots+=("$fixture")
  copy_repo_fixture "$fixture"
}

insert_once() {
  local file="$1"
  local target="$2"
  local insert="$3"
  local tmp="$file.tmp"

  if ! awk -v target="$target" -v insert="$insert" '
    {
      print
      if ($0 == target && !done) {
        print insert
        done = 1
      }
    }
    END { if (!done) exit 1 }
  ' "$file" > "$tmp"; then
    rm -f "$tmp"
    fail "insert_once: target line not found in $file: $target"
    return 1
  fi
  mv "$tmp" "$file"
}

replace_once() {
  local file="$1"
  local target="$2"
  local replacement="$3"
  local tmp="$file.tmp"

  if ! awk -v target="$target" -v replacement="$replacement" '
    $0 == target && !done {
      print replacement
      done = 1
      next
    }
    { print }
    END { if (!done) exit 1 }
  ' "$file" > "$tmp"; then
    rm -f "$tmp"
    fail "replace_once: target line not found in $file: $target"
    return 1
  fi
  mv "$tmp" "$file"
}

run_ok() {
  local name="$1"
  shift
  local output

  if output="$("$@" 2>&1)"; then
    ok "test passed: $name"
  else
    printf '%s\n' "$output" >&2
    fail "test failed: $name"
    return 1
  fi
}

run_ok_contains() {
  local name="$1"
  local expected="$2"
  shift 2
  local output

  if ! output="$("$@" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail "test failed: $name"
    return 1
  fi

  if grep -Fq "$expected" <<< "$output"; then
    ok "test passed: $name"
  else
    printf '%s\n' "$output" >&2
    fail "missing expected output for $name: $expected"
    return 1
  fi
}

run_fail_contains() {
  local name="$1"
  local expected="$2"
  shift 2
  local output

  if output="$("$@" 2>&1)"; then
    printf '%s\n' "$output" >&2
    fail "test unexpectedly passed: $name"
    return 1
  fi

  if grep -Fq "$expected" <<< "$output"; then
    ok "test passed: $name"
  else
    printf '%s\n' "$output" >&2
    fail "missing expected failure for $name: $expected"
    return 1
  fi
}

# prepend_text FILE TEXT — TEXT (one or more lines) before the first line
# of FILE. For YAML yq -i cannot write: an anchor and its merge key (<<).
prepend_text() {
  { printf '%s\n' "$2"; cat "$1"; } > "$1.tmp"
  mv "$1.tmp" "$1"
}

# add_entries FILE MAP TEXT — TEXT (one or more lines, written as they are)
# as the first entries of the top-level MAP of FILE. For entries yq -i cannot
# write: an alias, a merge key, a tagged key.
add_entries() {
  if ! ADD_TEXT="$3" awk -v head="$2:" '
    { print }
    $0 == head && !done { print ENVIRON["ADD_TEXT"]; done = 1 }
    END { if (!done) exit 1 }
  ' "$1" > "$1.tmp"; then
    rm -f "$1.tmp"
    fail "add_entries: no line $2: in $1"
    return 1
  fi
  mv "$1.tmp" "$1"
}

# expect_fails NAME LINES ARGS... — in the current fixture, validate-policy
# ARGS exits 1, and what it refuses is LINES (without "[fail] ", in any
# order) and nothing else, so a case cannot pass on a failure it does not
# mean. The report is left in $fixture/fails-out.
expect_fails() {
  local name="$1" lines="$2" rc=0 got want
  shift 2
  "$fixture/scripts/validate-policy.sh" "$@" > "$fixture/fails-out" 2>&1 || rc=$?
  got="$(sed -n 's/^\[fail\] //p' "$fixture/fails-out" | LC_ALL=C sort)"
  want="$(LC_ALL=C sort <<< "$lines")"
  if [[ "$rc" -ne 1 || "$got" != "$want" ]]; then
    diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") >&2 || true
    fail "test failed: $name: validate-policy $* must exit 1 with exactly the lines above (exit $rc)"
    exit 1
  fi
  ok "test passed: $name"
}

# expect_batch_same NAME RC LINES ARGS... — in the current fixture,
# validate-policy ARGS prints the same with the batched reads (#695) and
# with every batch failing, each entry then read per entry as before #695:
# stdout, stderr (the time of yq's warnings masked) and the exit code,
# which must be RC. Each line of LINES is on stderr exactly once. For data
# the batches must leave to the per-entry reads. Fails the suite.
expect_batch_same() {
  local name="$1" want_rc="$2" lines="$3" off rc line
  shift 3
  write_count_yq "$fixture/batch-yq"
  for off in 0 1; do
    rc=0
    env PATH="$fixture/batch-yq:$PATH" YQ_BATCH_OFF="$off" \
      "$fixture/scripts/validate-policy.sh" "$@" > "$fixture/batch-out-$off" 2> "$fixture/batch-raw-$off" || rc=$?
    printf '%s\n' "$rc" > "$fixture/batch-rc-$off"
    sed -E 's/^time=[^ ]+ level=WARN /time=T level=WARN /' "$fixture/batch-raw-$off" > "$fixture/batch-err-$off"
  done
  if ! cmp -s "$fixture/batch-out-0" "$fixture/batch-out-1" || ! cmp -s "$fixture/batch-err-0" "$fixture/batch-err-1" \
    || ! cmp -s "$fixture/batch-rc-0" "$fixture/batch-rc-1"; then
    diff "$fixture/batch-out-0" "$fixture/batch-out-1" >&2 || true
    diff "$fixture/batch-err-0" "$fixture/batch-err-1" >&2 || true
    fail "test failed: $name: validate-policy $* differs without the batched reads (exit $(cat "$fixture/batch-rc-0") / $(cat "$fixture/batch-rc-1"))"
    exit 1
  fi
  rc="$(cat "$fixture/batch-rc-0")"
  if [[ "$rc" != "$want_rc" ]]; then
    cat "$fixture/batch-out-0" "$fixture/batch-err-0" >&2
    fail "test failed: $name: validate-policy $* must exit $want_rc (exit $rc)"
    exit 1
  fi
  while IFS= read -r line; do
    if [[ -n "$line" && "$(grep -Fxc -- "$line" "$fixture/batch-err-0" || true)" != 1 ]]; then
      cat "$fixture/batch-err-0" >&2
      fail "test failed: $name: validate-policy $* must print once: $line"
      exit 1
    fi
  done <<< "$lines"
  ok "test passed: $name (the same with and without the batched reads)"
}

fixture=""

# ---- part 1 of 2 (TEST_POLICY_PART=1): from here to the requires whitespace
# cases (#430) ----
if policy_part 1; then

make_fixture
run_ok "validates all profiles" "$fixture/scripts/validate-policy.sh" --all
run_ok_contains "lists profiles" "work" "$fixture/scripts/validate-policy.sh" --list-profiles

# #329: validate-policy holds its lists in variables, so a run writes no temp
# file that an interrupt could leave behind: a second signal landing while an
# EXIT trap removes the files ends that cleanup half-way (#358). A normal
# run used to clean its files up, so an empty TMPDIR alone proves
# nothing: a PATH-front mktemp leaves a marker and fails, and TMPDIR (an
# empty fixture dir) must stay empty too.
mkdir "$fixture/tmpdir" "$fixture/no-mktemp"
printf '#!/bin/sh\n: > "%s/mktemp-called"\nexit 1\n' "$fixture" > "$fixture/no-mktemp/mktemp"
chmod +x "$fixture/no-mktemp/mktemp"
run_ok "validates all profiles without mktemp" \
  env PATH="$fixture/no-mktemp:$PATH" TMPDIR="$fixture/tmpdir" "$fixture/scripts/validate-policy.sh" --all
if [[ -e "$fixture/mktemp-called" || -n "$(ls -A "$fixture/tmpdir")" ]]; then
  ls -A "$fixture/tmpdir" >&2
  fail "test failed: validate-policy --all called mktemp or left files in TMPDIR"
  exit 1
fi
ok "test passed: validate-policy --all writes no temp file"

make_fixture
replace_once "$fixture/.chezmoidata/profiles.yaml" "      corepackMode: report" "      corepackMode: off"
run_ok "accepts first enum capability value" "$fixture/scripts/validate-policy.sh" personal

make_fixture
run_fail_contains \
  "rejects unknown profile" \
  "unknown profile: unknown-profile" \
  "$fixture/scripts/validate-policy.sh" unknown-profile

# environmentKind は後段の cross-check を駆動するので、無い profile や表に無い kind は
# 「制約なし」として通さず fail closed にする。yq の del は key が無いと no-op になるが、
# その場合は validate が通って run_fail_contains が落ちるので、変異の検証は assertion
# 自身が担う (#151 の capability registry case と同じ論理)。
make_fixture
yq -i 'del(.profiles.personal.environmentKind)' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects a profile without environmentKind" \
  "profile has no environmentKind: personal" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
replace_once "$fixture/.chezmoidata/profiles.yaml" "    environmentKind: personal" "    environmentKind: bogus"
run_fail_contains \
  "rejects unknown environmentKind" \
  "unknown environmentKind for personal: bogus" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
insert_once "$fixture/.chezmoidata/profiles.yaml" "      - base" "      - missing-module"
run_fail_contains \
  "rejects unknown module" \
  "unknown module in personal: missing-module" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
insert_once "$fixture/.chezmoidata/profiles.yaml" "      installPackages: true" "      missingCapability: true"
run_fail_contains \
  "rejects unknown capability" \
  "unknown capability in personal: missingCapability" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
replace_once "$fixture/.chezmoidata/profiles.yaml" "      npmHardeningMode: enforce" "      npmHardeningMode: strict"
run_fail_contains \
  "rejects invalid enum capability" \
  "capability enum invalid: npmHardeningMode=strict" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
replace_once "$fixture/.chezmoidata/profiles.yaml" "      npmHardeningMode: enforce" "      npmHardeningMode: strict"
run_fail_contains \
  "all profiles rejects invalid enum capability" \
  "policy validation failed for profile: personal" \
  "$fixture/scripts/validate-policy.sh" --all

make_fixture
insert_once "$fixture/.chezmoidata/profiles.yaml" "      installPackages: true" "      bad-cap: true"
run_fail_contains \
  "rejects unknown kebab-case capability" \
  "unknown capability in personal: bad-cap" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
insert_once "$fixture/.chezmoidata/profiles.yaml" "      installPackages: true" "      installPackages: true"
run_fail_contains \
  "rejects duplicate capability" \
  "duplicate capability in personal: installPackages" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
insert_once "$fixture/.chezmoidata/profiles.yaml" "      - base" "      - base"
run_fail_contains \
  "rejects duplicate module" \
  "duplicate module in personal: base" \
  "$fixture/scripts/validate-policy.sh" personal

# schema が宣言する capability は全 profile が明示的に持つ。key の欠落は暗黙の既定値ではなく
# hard fail (del が no-op なら validate が通って test が落ちる)。
make_fixture
yq -i 'del(.profiles.personal.capabilities.enableDirenv)' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects a profile missing a declared capability" \
  "missing capability in personal: enableDirenv" \
  "$fixture/scripts/validate-policy.sh" personal

# #391: the requires container is a map, not a boolean capability value.
# Pin exit 1 as well as the diagnostic, and test the runtime gate directly.
for invalid_requires in false true '"yes"' 42 '[]' '[true]'; do
  make_fixture
  V="$invalid_requires" yq -i '.modules.runtime.requires = env(V)' "$fixture/.chezmoidata/modules.yaml"
  requires_rc=0
  requires_output="$("$fixture/scripts/validate-policy.sh" personal 2>&1)" || requires_rc=$?
  if [[ "$requires_rc" -ne 1 ]] ||
    ! grep -Fq 'module requires must be a map or null: runtime' <<< "$requires_output"; then
    printf '%s\n' "$requires_output" >&2
    fail "test failed: requires=$invalid_requires must fail validation with exit 1 (got $requires_rc)"
    exit 1
  fi
  ok "test passed: rejects requires=$invalid_requires with exit 1 and module diagnostic"
  run_ok "requires=$invalid_requires cannot activate runtime" \
    env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" bash -c '
      source "$FIXTURE_LIB"
      ! module_active_for_profile personal runtime
    '
done

for empty_requires in absent null '{}'; do
  make_fixture
  if [[ "$empty_requires" == absent ]]; then
    yq -i 'del(.modules.runtime.requires)' "$fixture/.chezmoidata/modules.yaml"
  else
    V="$empty_requires" yq -i '.modules.runtime.requires = env(V)' "$fixture/.chezmoidata/modules.yaml"
  fi
  run_ok_contains "accepts requires=$empty_requires" "module validation passed" \
    "$fixture/scripts/validate-policy.sh" personal
  run_ok "requires=$empty_requires keeps runtime active" \
    env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" bash -c '
      source "$FIXTURE_LIB"
      module_active_for_profile personal runtime
    '
done

# A yq failure must propagate even when the container is a valid map and
# the failed enumeration prints a matching condition before exiting. The
# batched reads fail too (#695), so the module is read per entry.
make_fixture
cat >> "$fixture/scripts/lib-policy.sh" <<'SH'
yq() {
  case "$*" in
    *POLICY_BATCH*) return 1 ;;
    *'.modules[strenv(m)].requires'*'to_entries'*)
      printf 'enableRuntimeManagement true\n'
      return 1
      ;;
  esac
  command yq "$@"
}
SH
run_fail_contains "rejects failed requires enumeration with partial output" \
  "cannot enumerate module requires: runtime" "$fixture/scripts/validate-policy.sh" personal
run_ok "failed requires enumeration cannot activate runtime" \
  env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" bash -c '
    source "$FIXTURE_LIB"
    ! module_active_for_profile personal runtime
  '

# --all reads the profile list before validating any profile: a yq that
# prints one profile and then fails must stop the run, not validate only
# the profiles printed so far and pass (#718).
make_fixture
cat >> "$fixture/scripts/lib-policy.sh" <<'SH'
yq() {
  case "$*" in
    *'.profiles // {} | keys | .[]'*)
      printf 'personal\n'
      return 1
      ;;
  esac
  command yq "$@"
}
SH
run_fail_contains "--all rejects failed profile enumeration with partial output" \
  "cannot enumerate profiles from" "$fixture/scripts/validate-policy.sh" --all

make_fixture
insert_once "$fixture/.chezmoidata/modules.yaml" "      enableRuntimeManagement: true" "      notACapability: true"
run_fail_contains \
  "rejects unknown capability in module requires" \
  "unknown capability in runtime requires: notACapability" \
  "$fixture/scripts/validate-policy.sh" personal
# yq looks a key up as a glob (`*` and `?` match any characters): the
# batched reads' verdict for the key npm* came out once more for
# npmHardeningMode, and the failure was reported twice. The batch leaves a
# module whose requires key matches another key to the per-entry reads
# (#695).
make_fixture
insert_once "$fixture/.chezmoidata/modules.yaml" "      npmHardeningMode: enforce" '      "npm*": true'
expect_batch_same "reports a requires key that yq reads as a glob once" 1 \
  "[fail] unknown capability in supply-chain-npm requires: npm*" personal

make_fixture
replace_once "$fixture/.chezmoidata/modules.yaml" "      npmHardeningMode: enforce" "      npmHardeningMode: strict"
run_fail_contains \
  "rejects invalid enum in module requires" \
  "module requires enum invalid: supply-chain-npm: npmHardeningMode=strict" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
insert_once "$fixture/.chezmoidata/modules.yaml" "      - .npmrc" "      - .gitconfig"
run_fail_contains \
  "rejects path declared by multiple modules" \
  "path declared by multiple modules: .gitconfig" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
insert_once "$fixture/.chezmoidata/modules.yaml" "    description: 全環境共通の最小設定。" "    requires:"
insert_once "$fixture/.chezmoidata/modules.yaml" "    requires:" "      enableDirenv: true"
run_fail_contains \
  "rejects module requires without paths" \
  "module has requires but no paths: base" \
  "$fixture/scripts/validate-policy.sh" personal

# Module paths become literal "!<path>" allowlist lines (#207): anything
# that would read as a pattern, or match nothing, must fail closed. The
# tilde is a deliberate literal (a home-relative path never starts with ~).
# shellcheck disable=SC2088
for bad_path in '.config/*.toml' '.config/mise/' "'!.zshrc'" '.config/my dir' '~/.zshrc'; do
  make_fixture
  insert_once "$fixture/.chezmoidata/modules.yaml" "      - .npmrc" "      - $bad_path"
  run_fail_contains \
    "rejects non-literal module path $bad_path" \
    "module path must be a literal path (no pattern characters, whitespace, or trailing slash): supply-chain-npm: " \
    "$fixture/scripts/validate-policy.sh" personal
done

# A module path must stay under the home (#207): an absolute path or a ".."
# would let its "!<path>" allowlist line admit a file outside the home or
# above the declared directory. The literal-path check above catches
# neither, so both pin the message, and the module check must fail as a
# whole.
make_fixture
yq -i '.modules["supply-chain-npm"].paths += ["/etc/passwd", ".config/../x"]' "$fixture/.chezmoidata/modules.yaml"
home_rc=0
home_output="$("$fixture/scripts/validate-policy.sh" personal 2>&1)" || home_rc=$?
home_missing=""
for home_want in \
  "module path must be home-relative: supply-chain-npm: /etc/passwd" \
  "module path must be home-relative: supply-chain-npm: .config/../x" \
  "module validation failed"; do
  grep -Fq -- "$home_want" <<< "$home_output" || home_missing="$home_missing [$home_want]"
done
if [[ "$home_rc" -eq 0 || -n "$home_missing" ]]; then
  printf '%s\n' "$home_output" >&2
  fail "test failed: rejects a module path that is not home-relative (exit $home_rc, missing:$home_missing)"
  exit 1
fi
ok "test passed: rejects a module path that is not home-relative"

# A capability type that is neither boolean nor enum (a typo in the schema)
# must fail closed, not skip the value check. git-signing requires
# enableGitSigning, so the module check and the profile check each read the
# type and each must fail on it.
make_fixture
yq -i '.capabilities.enableGitSigning.type = "bogus"' "$fixture/.chezmoidata/capabilities.schema.yaml"
type_rc=0
type_output="$("$fixture/scripts/validate-policy.sh" personal 2>&1)" || type_rc=$?
type_missing=""
for type_want in \
  "unknown capability type for enableGitSigning: bogus" \
  "module validation failed" \
  "policy validation failed for profile: personal"; do
  grep -Fq -- "$type_want" <<< "$type_output" || type_missing="$type_missing [$type_want]"
done
if [[ "$type_rc" -eq 0 || -n "$type_missing" ]]; then
  printf '%s\n' "$type_output" >&2
  fail "test failed: rejects an unknown capability type (exit $type_rc, missing:$type_missing)"
  exit 1
fi
ok "test passed: rejects an unknown capability type"

# A profile's modules: and a module's paths: must be absent / null or a list
# of strings (#412). The readers enumerate with `[]?`, so a scalar listed as
# nothing and a map listed its values; both passed before the shape check.
# claude-settings has no requires:, so "requires but no paths" cannot catch
# its paths.
for bad_list in '"base"' false 42 '{entry: base}' '[base, 1]' '[base, ~]'; do
  make_fixture
  V="$bad_list" yq -i '.profiles.personal.modules = env(V)' "$fixture/.chezmoidata/profiles.yaml"
  run_fail_contains \
    "rejects profile modules=$bad_list" \
    "profile modules must be a list of module names (non-empty strings without control characters): personal" \
    "$fixture/scripts/validate-policy.sh" personal
done
for bad_list in '".claude/settings.json"' true 7 '{p: .claude/settings.json}' '[.claude/settings.json, true]'; do
  make_fixture
  V="$bad_list" yq -i '.modules["claude-settings"].paths = env(V)' "$fixture/.chezmoidata/modules.yaml"
  run_fail_contains \
    "rejects module paths=$bad_list" \
    "module paths must be a list of paths (non-empty strings without control characters): claude-settings" \
    "$fixture/scripts/validate-policy.sh" personal
done
# A merge key (<<) brings the keys of its map into an entry, which the
# per-entry reads see and has() does not: the batched reads leave an entry
# holding one to the per-entry reads (#695), which reject each merged value
# below. A batch that read the entry as a plain map accepted each: an empty
# path (#438), a padded requires value (#430), an empty allowed value, an
# unknown module. yq -i cannot write <<, so the anchors go in as text.
make_fixture
prepend_text "$fixture/.chezmoidata/modules.yaml" $'x-anchors:\n  zz: &ZZ {paths: [".zz-merged", ""]}'
insert_once "$fixture/.chezmoidata/modules.yaml" "modules:" "  zz-merge: {<<: *ZZ, description: merged}"
expect_batch_same "rejects module paths a merge key brings in" 1 \
  "[fail] module paths must be a list of paths (non-empty strings without control characters): zz-merge" personal
make_fixture
prepend_text "$fixture/.chezmoidata/modules.yaml" $'x-anchors:\n  rq: &RQ {requires: {npmHardeningMode: " enforce"}}'
insert_once "$fixture/.chezmoidata/modules.yaml" "modules:" "  zz-merge: {<<: *RQ, paths: [.zz-merged]}"
expect_batch_same "rejects module requires a merge key brings in" 1 \
  "[fail] module requires must map non-empty capability names without whitespace to values without leading or trailing whitespace: zz-merge" personal
make_fixture
yq -i 'del(.capabilities.npmHardeningMode.values)' "$fixture/.chezmoidata/capabilities.schema.yaml"
prepend_text "$fixture/.chezmoidata/capabilities.schema.yaml" $'x-anchors:\n  vv: &VV {values: ["off", "report", "enforce", ""]}'
insert_once "$fixture/.chezmoidata/capabilities.schema.yaml" "  npmHardeningMode:" "    <<: *VV"
expect_batch_same "rejects capability values a merge key brings in" 1 \
  "[fail] capability registry: npmHardeningMode values must be a list of non-empty strings without control characters" personal
make_fixture
merged_modules="$(yq -o=json -I=0 '.profiles.personal.modules + ["no-such-module"]' "$fixture/.chezmoidata/profiles.yaml")"
yq -i 'del(.profiles.personal.modules)' "$fixture/.chezmoidata/profiles.yaml"
prepend_text "$fixture/.chezmoidata/profiles.yaml" "x-anchors:"$'\n'"  pm: &PM {modules: $merged_modules}"
insert_once "$fixture/.chezmoidata/profiles.yaml" "  personal:" "    <<: *PM"
expect_batch_same "rejects profile modules a merge key brings in" 1 \
  "[fail] unknown module in personal: no-such-module" personal
# An element must not hold a control character (#422): the listing prints one
# line per element, so a newline split one entry into two names that each
# passed, while .chezmoiignore matches the element itself (`has`) and enables
# neither. The joined element replaces two valid entries, so without the
# check the run passes; the tab case has no such twin and fails as unknown.
make_fixture
V=$'git-profile\nsupply-chain-git' yq -i '
  (.profiles.personal.modules[] | select(. == "git-profile")) = strenv(V) |
  del(.profiles.personal.modules[] | select(. == "supply-chain-git"))' \
  "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects a profile module name holding a newline" \
  "profile modules must be a list of module names (non-empty strings without control characters): personal" \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
V=$'base\tx' yq -i '(.profiles.personal.modules[] | select(. == "base")) = strenv(V)' \
  "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects a profile module name holding a tab" \
  "profile modules must be a list of module names (non-empty strings without control characters): personal" \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
V=$'.gitconfig\n.config/git-profile/identity-reset.gitconfig' yq -i '.modules["git-profile"].paths = [strenv(V)]' \
  "$fixture/.chezmoidata/modules.yaml"
run_fail_contains \
  "rejects a module path holding a newline" \
  "module paths must be a list of paths (non-empty strings without control characters): git-profile" \
  "$fixture/scripts/validate-policy.sh" personal
# A C1 control character (U+009B, CSI) passes ASCII's [[:cntrl:]] and the
# literal path check (Codex review, PR #425); the control is a non-ASCII
# name, which the shape check still takes (the names are checked later).
make_fixture
V='[".config/\u009bfile"]' yq -i '.modules["claude-settings"].paths = env(V)' "$fixture/.chezmoidata/modules.yaml"
run_fail_contains \
  "rejects a module path holding a C1 control character" \
  "module paths must be a list of paths (non-empty strings without control characters): claude-settings" \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
V='["ü-名前", "base"]' yq -n '.list = env(V)' > "$fixture/non-ascii.yaml"
run_ok "yaml_string_list takes non-ASCII strings (only control characters are refused)" \
  env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" FIXTURE_YAML="$fixture/non-ascii.yaml" bash -c '
    source "$FIXTURE_LIB"
    yaml_string_list ".list" "$FIXTURE_YAML"
  '

# A failed read is reported, not taken as an empty list: of the shape, and of
# the listing after a valid shape. Each case fails only its own read, so the
# run cannot fail through another branch.
# fail_fixture_yq_on TEXT — the fixture's yq exits 1 with no output for the
# calls whose arguments contain TEXT (a literal without a single quote), and
# for the batched reads (#695), so every entry is read per entry, with the
# read the case fails among them.
fail_fixture_yq_on() {
  printf "yq() {\n  case \"\$*\" in\n    *POLICY_BATCH* | *'%s'*) return 1 ;;\n  esac\n  command yq \"\$@\"\n}\n" "$1" \
    >> "$fixture/scripts/lib-policy.sh"
}
# expect_read_failure NAME TEXT MESSAGE — in a fresh fixture whose yq fails
# only on TEXT, validate-policy must exit non-zero with MESSAGE.
expect_read_failure() {
  make_fixture
  fail_fixture_yq_on "$2"
  run_fail_contains "rejects a failed read of the $1" "$3" "$fixture/scripts/validate-policy.sh" personal
}
expect_read_failure "profile modules shape" '.profiles[strenv(p)].modules | ' \
  "cannot read the modules of profile personal"
expect_read_failure "profile modules listing" '.profiles[strenv(p)].modules[]?' \
  "cannot read the modules of profile personal"
expect_read_failure "module paths shape" '.modules[strenv(m)].paths | ' \
  "cannot read the paths of module claude-settings"
expect_read_failure "module paths listing" '.modules[strenv(m)].paths[]?' \
  "cannot read the paths of module claude-settings"

# The keys of the profile, module and capability maps, the keys and values of
# a module's requires, and an enum's values are also listed one per line
# (#428). A newline in one of them read as two names or conditions, and each
# case below passed before the check (the joined name stands for names or
# values that exist); the C1 and tab cases have no such twin and failed for
# another reason, so they pin the message.
make_fixture
V='"enforce\ncorepackMode report"' yq -i '.modules["supply-chain-npm"].requires.npmHardeningMode = env(V)' \
  "$fixture/.chezmoidata/modules.yaml"
run_fail_contains \
  "rejects a module requires value holding a newline" \
  "module requires must map non-empty capability names to values without control characters: supply-chain-npm" \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
V='"enforce\u009b"' yq -i '.modules["supply-chain-npm"].requires.npmHardeningMode = env(V)' \
  "$fixture/.chezmoidata/modules.yaml"
run_fail_contains \
  "rejects a module requires value holding a C1 control character" \
  "module requires must map non-empty capability names to values without control characters: supply-chain-npm" \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
V='{"corepackMode report\nnpmHardeningMode": enforce}' yq -i '.modules["supply-chain-npm"].requires = env(V)' \
  "$fixture/.chezmoidata/modules.yaml"
run_fail_contains \
  "rejects a module requires key holding a newline" \
  "module requires must map non-empty capability names to values without control characters: supply-chain-npm" \
  "$fixture/scripts/validate-policy.sh" personal
# A map under values: listed its values as the allowed ones, the shape hole
# #412 closed for modules and paths.
for bad_values in '[off, "report\nenforce"]' '{a: off, b: report, c: enforce}' '[off, "report\tx", enforce]'; do
  make_fixture
  V="$bad_values" yq -i '.capabilities.npmHardeningMode.values = env(V)' \
    "$fixture/.chezmoidata/capabilities.schema.yaml"
  run_fail_contains \
    "rejects capability values=$bad_values" \
    "capability registry: npmHardeningMode values must be a list of non-empty strings without control characters" \
    "$fixture/scripts/validate-policy.sh" personal
done
make_fixture
yq -i '.modules["base\nzz-extra"] = .modules.base' "$fixture/.chezmoidata/modules.yaml"
run_fail_contains \
  "rejects a module name holding a newline" \
  "modules must be a map keyed by names (non-empty strings without control characters): " \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
yq -i '.capabilities["corepackMode\nnpmHardeningMode"] = .capabilities.corepackMode' \
  "$fixture/.chezmoidata/capabilities.schema.yaml"
run_fail_contains \
  "rejects a capability name holding a newline" \
  "capabilities must be a map keyed by names (non-empty strings without control characters): " \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
yq -i '.profiles["work\npersonal"] = .profiles.work' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects a profile name holding a newline" \
  "profiles must be a map keyed by names (non-empty strings without control characters): " \
  "$fixture/scripts/validate-policy.sh" --all
run_fail_contains \
  "--list-profiles refuses a profile name holding a newline" \
  "profiles must be a map keyed by names (non-empty strings without control characters): " \
  "$fixture/scripts/validate-policy.sh" --list-profiles
make_fixture
V='"corepackMode\tzz"' yq -i '.profiles.personal.capabilities[env(V)] = "report"' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects a profile capability name holding a tab" \
  "profile capabilities must be a map keyed by capability names (non-empty strings without control characters): personal" \
  "$fixture/scripts/validate-policy.sh" personal
# A profile value is read through a command substitution, which drops a
# trailing newline, so "enforce\n" passed as enforce (Codex review, PR #429).
for bad_value in '"enforce\n"' '"enforce\u009b"'; do
  make_fixture
  V="$bad_value" yq -i '.profiles.personal.capabilities.npmHardeningMode = env(V)' "$fixture/.chezmoidata/profiles.yaml"
  run_fail_contains \
    "rejects a profile capability value $bad_value" \
    "profile capability values must not hold control characters: personal" \
    "$fixture/scripts/validate-policy.sh" personal
done
# A sequence or a map tagged !!str has yq's string tag, but it prints as
# itself and its tostring is empty: the batched reads leave it to the
# per-entry read (#695). A batch that read it took the value for an empty
# one, a missing capability, instead of the value the checks report, or
# accept when the schema lists its text.
make_fixture
replace_once "$fixture/.chezmoidata/profiles.yaml" "      npmHardeningMode: enforce" "      npmHardeningMode: !!str [enforce]"
replace_once "$fixture/.chezmoidata/profiles.yaml" "      installPackages: true" "      installPackages: !!str {a: b}"
expect_batch_same "reports !!str-tagged collections as profile capability values" 1 \
  "[fail] capability enum invalid: npmHardeningMode=!!str [enforce]"$'\n'"[fail] capability must be boolean: installPackages=!!str {a: b}" personal
make_fixture
insert_once "$fixture/.chezmoidata/capabilities.schema.yaml" "      - xhigh" '      - "!!str [x]"'
replace_once "$fixture/.chezmoidata/profiles.yaml" "      codexReviewEffort: xhigh" "      codexReviewEffort: !!str [x]"
expect_batch_same "accepts a !!str-tagged sequence whose text the schema lists" 0 "" personal
make_fixture
yq -i '.profiles.personal.capabilities = ["installPackages"]' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects profile capabilities that are a list" \
  "profile capabilities must be a map keyed by capability names (non-empty strings without control characters): personal" \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
V='{"ü-名前": "値", "base": true, "n": 1}' yq -n '.map = env(V)' > "$fixture/non-ascii-map.yaml"
run_ok "yaml_name_map and yaml_plain_string_values take non-ASCII keys and values" \
  env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" FIXTURE_YAML="$fixture/non-ascii-map.yaml" bash -c '
    source "$FIXTURE_LIB"
    yaml_name_map ".map" "$FIXTURE_YAML" && yaml_plain_string_values ".map" "$FIXTURE_YAML"
  '
# A key that is not a string (a number, a boolean) lists as text that names
# nothing chezmoi reads by that name; the shape check refuses it with 1.
V='{1: a, true: b}' yq -n '.map = env(V)' > "$fixture/non-string-keys.yaml"
run_ok "yaml_name_map refuses keys that are not strings" \
  env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" FIXTURE_YAML="$fixture/non-string-keys.yaml" bash -c '
    source "$FIXTURE_LIB"
    rc=0
    yaml_name_map ".map" "$FIXTURE_YAML" || rc=$?
    [[ "$rc" -eq 1 ]]
  '
expect_read_failure "module requires keys" '.modules[strenv(m)].requires | ((tag' \
  "cannot read the requires of module supply-chain-npm"
expect_read_failure "module requires values" '.modules[strenv(m)].requires | (([.[]' \
  "cannot read the requires of module supply-chain-npm"
expect_read_failure "capability values" '.capabilities[strenv(c)].values | ' \
  "cannot read the values of capability npmHardeningMode"
expect_read_failure "profile capabilities keys" '.profiles[strenv(p)].capabilities | ((tag' \
  "cannot read the capabilities of profile personal"
expect_read_failure "profile capability values" '.profiles[strenv(p)].capabilities | (([' \
  "cannot read the capability values of profile personal"
# The top-level reads are picked by the start of the expression: the
# profile-level reads of modules: and capabilities: hold the same text after
# a prefix, and failing them too would fail the run another way.
# expect_name_read_failure NAME MAP MESSAGE — the fixture yq fails only on an
# expression that starts with "MAP | ((".
expect_name_read_failure() {
  make_fixture
  printf "yq() {\n  case \"\$1\" in\n    '%s'*) return 1 ;;\n  esac\n  command yq \"\$@\"\n}\n" "$2 | ((" \
    >> "$fixture/scripts/lib-policy.sh"
  run_fail_contains "rejects a failed read of the $1" "$3" "$fixture/scripts/validate-policy.sh" personal
}
expect_name_read_failure "profile names" .profiles "cannot read the profiles in "
expect_name_read_failure "module names" .modules "cannot read the modules in "
expect_name_read_failure "capability names" .capabilities "cannot read the capabilities in "

# A requires line also splits at its first run of whitespace, and `read`
# drops what pads it, so each of these passed as npmHardeningMode=enforce
# while .chezmoiignore, comparing the key and the value themselves, left the
# module off (#430). The empty keys (Codex review, PR #432) now meet the
# name check first and are pinned with the other empty names in part 2
# (#438).
for bad_requires in '{npmHardeningMode: "enforce "}' '{npmHardeningMode: " enforce"}' \
  '{"npmHardeningMode ": enforce}' '{" npmHardeningMode": enforce}' '{"npmHardeningMode enforce": ""}'; do
  make_fixture
  V="$bad_requires" yq -i '.modules["supply-chain-npm"].requires = env(V)' "$fixture/.chezmoidata/modules.yaml"
  run_fail_contains \
    "rejects module requires=$bad_requires" \
    "module requires must map non-empty capability names without whitespace to values without leading or trailing whitespace: supply-chain-npm" \
    "$fixture/scripts/validate-policy.sh" personal
done
# Whitespace inside a value survives the split; non-string values and an
# absent map have nothing to pad.
V='{a: "x y", b: true, c: 1}' yq -n '.map = env(V)' > "$fixture/inner-space-map.yaml"
run_ok "yaml_read_safe_entries takes inner whitespace, non-string values and an absent map" \
  env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" FIXTURE_YAML="$fixture/inner-space-map.yaml" bash -c '
    source "$FIXTURE_LIB"
    yaml_read_safe_entries ".map" "$FIXTURE_YAML" && yaml_read_safe_entries ".absent" "$FIXTURE_YAML"
  '
expect_read_failure "module requires entries" '.modules[strenv(m)].requires | (([to_entries' \
  "cannot read the requires of module supply-chain-npm"

# environmentKinds (#837): a profile may list a module only when the module
# allows the profile's kind. work gets one module for personal alone and one
# that work may have too: only the first is refused, and the report does not
# call the constraints of the kind satisfied.
make_fixture
yq -i '.profiles.work.modules += ["otel-backend", "git-ignore"]' "$fixture/.chezmoidata/profiles.yaml"
expect_fails "rejects a module the profile's environmentKind is not allowed" \
  "environmentKind work does not allow module otel-backend (profile work)
policy validation failed for profile: work" work
if grep -Fq 'environmentKind constraints satisfied' "$fixture/fails-out" \
  || ! grep -Fxq '[ok] module allowed: git-ignore' "$fixture/fails-out"; then
  cat "$fixture/fails-out" >&2
  fail "test failed: a refused module must not read as satisfied constraints, nor an allowed one as refused"
  exit 1
fi
ok "test passed: a refused module leaves the constraints unsatisfied, and git-ignore is allowed for work"

# Every module says which kinds it may be put in, in a list written there:
# what says it another way, or not at all, is refused, and not read as "any".
# The profile lists none of these modules, so the declaration itself is
# what fails. zz-none has one in the profiles' file, which the readers of the
# modules do not read, so it does not count.
make_fixture
printf '%s\n' 'modules:' '  zz-none: {environmentKinds: [personal]}' >> "$fixture/.chezmoidata/profiles.yaml"
prepend_text "$fixture/.chezmoidata/modules.yaml" 'x-kinds: &KINDS [personal]'
add_entries "$fixture/.chezmoidata/modules.yaml" modules '  zz-none: {description: x}
  zz-word: {environmentKinds: personal}
  zz-null: {environmentKinds: null}
  zz-empty: {environmentKinds: []}
  zz-map: {environmentKinds: {a: personal}}
  zz-alias: {environmentKinds: *KINDS}
  zz-typo: {environmentKinds: [personal, persnal]}
  zz-space: {environmentKinds: ["personal "]}
  zz-lines: {environmentKinds: ["personal\nwork"]}
  zz-number: {environmentKinds: [personal, 1]}
  zz-tagged: {environmentKinds: [!x personal]}
  zz-tag-line: {environmentKinds: [!!str%0Aextra personal]}
  zz-not-a-list: {environmentKinds: !!seq {a: personal}}
  zz-alias-item: {environmentKinds: [&P personal, *P]}'
kinds_want="module environmentKinds must be a list of personal, work, client, sandbox or agent, with one at least:"
expect_fails "rejects a module without a list of known environment kinds" \
  "$kinds_want zz-none
$kinds_want zz-word
$kinds_want zz-null
$kinds_want zz-empty
$kinds_want zz-map
$kinds_want zz-alias
$kinds_want zz-not-a-list
unknown environment kind in module zz-typo: \"persnal\"
unknown environment kind in module zz-space: \"personal \"
unknown environment kind in module zz-lines: \"personal\\nwork\"
unknown environment kind in module zz-number: \"1\"
unknown environment kind in module zz-tagged: \"personal\"
unknown environment kind in module zz-tag-line: \"personal\"
unknown environment kind in module zz-alias-item: \"*P\"
module validation failed" personal

# A key no reader takes is refused in every entry (#837): requires: written
# require: left a module without its condition. A key that is not a plain
# string, an alias in place of a key or of the entry, and a merge key hide a
# key from this check or from the readers, so they are refused as well. So is
# a key or an entry written twice: yq gives the readers the last one.
make_fixture
prepend_text "$fixture/.chezmoidata/modules.yaml" 'x-entry: &ENTRY {environmentKinds: [personal]}
x-key: &KEY paths'
add_entries "$fixture/.chezmoidata/modules.yaml" modules '  zz-typo: {environmentKinds: [personal], require: {installPackages: true}}
  zz-glob: {environmentKinds: [personal], "path?": [.zz]}
  zz-lines: {environmentKinds: [personal], "a\nb": x}
  zz-number: {environmentKinds: [personal], 3: x}
  zz-tagged: {environmentKinds: [personal], !x description: x}
  zz-alias-key: {environmentKinds: [personal], *KEY : []}
  zz-merge: {environmentKinds: [personal], <<: *ENTRY}
  zz-tag-line: {environmentKinds: [personal], !!str%0Aextra description: x}
  zz-twice: {environmentKinds: [work], "environmentKinds": [personal]}
  zz-not-a-map: !!map [environmentKinds]
  zz-alias: *ENTRY
  zz-entry: {environmentKinds: [work]}
  zz-entry: {environmentKinds: [personal]}'
yq -i '.capabilities.enableDirenv.valus = ["x"]' "$fixture/.chezmoidata/capabilities.schema.yaml"
yq -i '.profiles.work.module = ["base"]' "$fixture/.chezmoidata/profiles.yaml"
keys_want='module zz-typo: unknown key "require"
module zz-glob: unknown key "path?"
module zz-lines: unknown key "a\nb"
module zz-number: unknown key "3"
module zz-tagged: unknown key "description"
module zz-tag-line: unknown key "description"
module zz-alias-key: unknown key "*KEY"
module zz-merge: unknown key "<<"
module zz-twice: repeated key "environmentKinds"
module is written more than once: zz-entry
module is written more than once: zz-entry
module must be a map written in place (no YAML alias): zz-not-a-map
module environmentKinds must be a list of personal, work, client, sandbox or agent, with one at least: zz-not-a-map
cannot enumerate module requires: zz-not-a-map
cannot read the paths of module zz-not-a-map
module must be a map written in place (no YAML alias): zz-alias
module environmentKinds must be a list of personal, work, client, sandbox or agent, with one at least: zz-alias
module validation failed
capability enableDirenv: unknown key "valus"
capability registry validation failed'
expect_fails "rejects unknown keys of modules and capabilities, and leaves another profile's alone" "$keys_want" personal
expect_fails "rejects an unknown key of a profile" "$keys_want
profile work: unknown key \"module\"
policy validation failed for profile: work" --all

entries_unread="cannot read the entries of the modules, capabilities and profiles"
expect_read_failure "entries" 'environmentKinds' "$entries_unread"
# So is a read that answers with a line that is no record: what the line says
# would otherwise go unchecked.
for odd_line in extra entry 'extra\tmodules\tbase\t"map !!map"' 'entry\tothers\tbase\t"map !!map"' \
  'entry\tmodules\tzz-odd\t' 'entry\tmodules\t\t"map !!map"' 'entry\tmodules\tzz-odd\t"map !!map"\t"x"' \
  'key\tmodules\tbase\t"scalar !!str"' 'key\tmodules\tbase\t"scalar !!str"\t' \
  'kind\tmodules\tbase\t"scalar !!str"\t"work"\tx' 'kind\tprofiles\totel-backend\t"scalar !!str"\t"work"' \
  'kind\tmodules\totel-backend\t"scalar !!str"\twork' 'kind\tmodules\totel-backend\t"scalar !!str"\t"work' \
  'entry\tmodules\tzz-odd\tmap !!map'; do
  make_fixture
  printf "yq() {\n  command yq \"\$@\" || return 1\n  case \"\$*\" in *environmentKinds*) printf '%s\\\\n' ;; esac\n}\n" "$odd_line" \
    >> "$fixture/scripts/lib-policy.sh"
  expect_fails "rejects a read of the entries with the line $odd_line" "$entries_unread" personal
done

fi # end of part 1

# ---- part 2 of 2 (TEST_POLICY_PART=2): from the empty names (#438) to the
# end ----
if policy_part 2; then

# An empty name, element or key lists as a blank line, which every loop skips
# like the blank line of an empty listing, so each case below passed (#438).
# A module named "" skipped its paths and requires checks while
# .chezmoiignore, matching the name itself with `has`, enabled it: with
# paths ["**"] every file of the repo became managed. Its non-empty twin
# fails on that path, so the empty name is what let it through. An empty path
# rendered a bare "!" line that chezmoi refuses; the empty profile,
# capability, profile capability and enum value checked nothing.
make_fixture
yq -i '.modules["zz"] = {"description": "x", "paths": ["**"]}' "$fixture/.chezmoidata/modules.yaml"
yq -i '.profiles.personal.modules += ["zz"]' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects the non-empty twin of the empty module name on its path" \
  "module path must be a literal path (no pattern characters, whitespace, or trailing slash): zz: **" \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
yq -i '.modules[""] = {"description": "x", "paths": ["**"]}' "$fixture/.chezmoidata/modules.yaml"
yq -i '.profiles.personal.modules += [""]' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects an empty module name" \
  "modules must be a map keyed by names (non-empty strings without control characters): " \
  "$fixture/scripts/validate-policy.sh" personal
for bad_paths in '[""]' '[.claude/settings.json, ""]'; do
  make_fixture
  V="$bad_paths" yq -i '.modules["claude-settings"].paths = env(V)' "$fixture/.chezmoidata/modules.yaml"
  run_fail_contains \
    "rejects module paths=$bad_paths" \
    "module paths must be a list of paths (non-empty strings without control characters): claude-settings" \
    "$fixture/scripts/validate-policy.sh" personal
done
make_fixture
yq -i '.profiles.personal.modules += [""]' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects an empty profile module name" \
  "profile modules must be a list of module names (non-empty strings without control characters): personal" \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
yq -i '.profiles[""] = .profiles.personal' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects an empty profile name" \
  "profiles must be a map keyed by names (non-empty strings without control characters): " \
  "$fixture/scripts/validate-policy.sh" --all
run_fail_contains \
  "--list-profiles refuses an empty profile name" \
  "profiles must be a map keyed by names (non-empty strings without control characters): " \
  "$fixture/scripts/validate-policy.sh" --list-profiles
make_fixture
yq -i '.capabilities[""] = .capabilities.enableDirenv' "$fixture/.chezmoidata/capabilities.schema.yaml"
run_fail_contains \
  "rejects an empty capability name" \
  "capabilities must be a map keyed by names (non-empty strings without control characters): " \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
yq -i '.profiles.personal.capabilities[""] = false' "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "rejects an empty profile capability name" \
  "profile capabilities must be a map keyed by capability names (non-empty strings without control characters): personal" \
  "$fixture/scripts/validate-policy.sh" personal
make_fixture
yq -i '.capabilities.npmHardeningMode.values += [""]' "$fixture/.chezmoidata/capabilities.schema.yaml"
run_fail_contains \
  "rejects an empty capability value" \
  "capability registry: npmHardeningMode values must be a list of non-empty strings without control characters" \
  "$fixture/scripts/validate-policy.sh" personal
for bad_requires in '{"": "npmHardeningMode enforce"}' '{"": ""}'; do
  make_fixture
  V="$bad_requires" yq -i '.modules["supply-chain-npm"].requires = env(V)' "$fixture/.chezmoidata/modules.yaml"
  run_fail_contains \
    "rejects module requires=$bad_requires" \
    "module requires must map non-empty capability names to values without control characters: supply-chain-npm" \
    "$fixture/scripts/validate-policy.sh" personal
done
# yaml_read_safe_entries keeps refusing the empty key on its own, now that
# validate-policy meets it in yaml_name_map first.
V='{"": x}' yq -n '.map = env(V)' > "$fixture/empty-key-map.yaml"
run_ok "yaml_read_safe_entries refuses an empty key on its own" \
  env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" FIXTURE_YAML="$fixture/empty-key-map.yaml" bash -c '
    source "$FIXTURE_LIB"
    rc=0
    yaml_read_safe_entries ".map" "$FIXTURE_YAML" || rc=$?
    [[ "$rc" -eq 1 ]]
  '

# Require both the YAML boolean type and canonical lowercase spelling (#206).
# Quoted "false" is truthy in templates; uppercase booleans bypass lowercase
# comparisons in registry disclosure and environmentKind checks.
for invalid_bool in '"true"' '"false"' 0 null '[]' '{}' True TRUE False FALSE; do
  make_fixture
  V="$invalid_bool" yq -i '.profiles.personal.capabilities.enableQualityLoopHooks = env(V)' \
    "$fixture/.chezmoidata/profiles.yaml"
  run_fail_contains \
    "rejects profile boolean with YAML value $invalid_bool" \
    "capability must be boolean: enableQualityLoopHooks=" \
    "$fixture/scripts/validate-policy.sh" personal

  make_fixture
  V="$invalid_bool" yq -i '.modules.runtime.requires.enableRuntimeManagement = env(V)' \
    "$fixture/.chezmoidata/modules.yaml"
  run_fail_contains \
    "rejects module requirement with YAML value $invalid_bool" \
    "module requires must be boolean: runtime: enableRuntimeManagement=" \
    "$fixture/scripts/validate-policy.sh" personal

  make_fixture
  V="$invalid_bool" yq -i '.capabilities.enableQualityLoopHooks.implemented = env(V)' \
    "$fixture/.chezmoidata/capabilities.schema.yaml"
  run_fail_contains \
    "rejects registry implemented with YAML value $invalid_bool" \
    "enableQualityLoopHooks lacks implemented: true|false" \
    "$fixture/scripts/validate-policy.sh" personal

  make_fixture
  V="$invalid_bool" yq -i '
    .profiles.personal.capabilities.installPackages = env(V) |
    .profiles.personal.capabilities.installGuiApps = env(V) |
    .profiles.personal.capabilities.allowSecretsAccess = env(V)' \
    "$fixture/.chezmoidata/profiles.yaml"
  run_ok "runtime gates refuse YAML value $invalid_bool without prior validation" \
    env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" bash -c '
      source "$FIXTURE_LIB"
      for source in brew_formula npm_global go_install brew_cask mas; do
        if profile_installs_source personal "$source"; then
          fail "invalid boolean granted $source install"; exit 1
        fi
      done
      if profile_allows_secrets_access personal; then
        fail "invalid boolean granted secret access"; exit 1
      fi
    '
done

for invalid_true in True TRUE; do
  make_fixture
  V="$invalid_true" yq -i '.profiles.work.capabilities.enableAiTools = env(V)' \
    "$fixture/.chezmoidata/profiles.yaml"
  run_fail_contains \
    "uppercase $invalid_true cannot bypass work environmentKind restrictions" \
    "capability must be boolean: enableAiTools=$invalid_true" \
    "$fixture/scripts/validate-policy.sh" work
done

make_fixture
run_ok "runtime gates grant boolean true and refuse boolean false" \
  env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" bash -c '
    source "$FIXTURE_LIB"
    for source in brew_formula npm_global go_install brew_cask mas; do
      profile_installs_source personal "$source" || exit 1
      if profile_installs_source work "$source"; then exit 1; fi
    done
    profile_allows_secrets_access personal || exit 1
    ! profile_allows_secrets_access work
  '
yq -i '.modules.runtime.requires.enableRuntimeManagement = false' \
  "$fixture/.chezmoidata/modules.yaml"
run_ok "accepts a boolean false module requirement" "$fixture/scripts/validate-policy.sh" --all

# Software catalog (packages.yaml) validation.
make_fixture
replace_once "$fixture/.chezmoidata/packages.yaml" \
  "  - { name: chezmoi, source: brew_formula }" \
  "  - { name: chezmoi, source: bogus_source }"
run_fail_contains \
  "rejects unknown package source" \
  "unknown package source: chezmoi: bogus_source" \
  "$fixture/scripts/validate-policy.sh" personal

# An entry without its name or its source. The second runs under --all too
# (#819): no profile is at fault there, so only the exit code of the checks
# of the shared data can fail the run; the cases with a profile name hold
# each of those checks.
make_fixture
replace_once "$fixture/.chezmoidata/packages.yaml" \
  "  - { name: chezmoi, source: brew_formula }" \
  "  - { source: brew_formula }"
run_fail_contains \
  "rejects a package without a name" \
  "package missing name (source=brew_formula)" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
replace_once "$fixture/.chezmoidata/packages.yaml" \
  "  - { name: chezmoi, source: brew_formula }" \
  "  - { name: chezmoi }"
run_fail_contains \
  "rejects a package without a source" \
  "package missing source: chezmoi" \
  "$fixture/scripts/validate-policy.sh" personal
run_fail_contains \
  "all profiles rejects invalid data every profile shares" \
  "package missing source: chezmoi" \
  "$fixture/scripts/validate-policy.sh" --all
run_fail_contains \
  "all profiles still validates each profile after invalid shared data" \
  "validating profile: work" \
  "$fixture/scripts/validate-policy.sh" --all

make_fixture
replace_once "$fixture/.chezmoidata/packages.yaml" \
  '  - { name: tacho, source: go_install, pkg: "github.com/kosako/tachograph/cmd/tacho" }' \
  "  - { name: tacho, source: go_install }"
run_fail_contains \
  "rejects go_install package without a canonical pkg" \
  "go_install package needs an explicit pkg (canonical id): tacho" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
insert_once "$fixture/.chezmoidata/packages.yaml" \
  "  - { name: chezmoi, source: brew_formula }" \
  "  - { name: chezmoi, source: brew_cask }"
run_fail_contains \
  "rejects duplicate package name" \
  "duplicate package name: chezmoi" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
replace_once "$fixture/.chezmoidata/packages.yaml" \
  "  - { name: chezmoi, source: brew_formula }" \
  "  - { name: chezmoi, source: brew_formula, track_only: tru }"
run_fail_contains \
  "rejects invalid track_only value" \
  "package track_only must be true or false: chezmoi: tru" \
  "$fixture/scripts/validate-policy.sh" personal

# An explicit empty string or null is not "absent" (#724): only a missing key
# means false.
for bad in '""' 'null'; do
  make_fixture
  replace_once "$fixture/.chezmoidata/packages.yaml" \
    "  - { name: chezmoi, source: brew_formula }" \
    "  - { name: chezmoi, source: brew_formula, track_only: $bad }"
  run_fail_contains \
    "rejects explicit track_only: $bad" \
    "package track_only must be true or false: chezmoi:" \
    "$fixture/scripts/validate-policy.sh" personal
done

# track_only written another way would read as absent, and the package as one
# to install (#837); the entry is named, its key is not. Of a key written
# twice yq gives the last, and a | or a newline in a value ends the field or
# the row early, so that the entry would read as one without the odd key. A
# list or a map as a value would become text: a package named [a]. An entry
# that is not a map fails the read of the catalog.
make_fixture
replace_once "$fixture/.chezmoidata/packages.yaml" \
  "  - { name: chezmoi, source: brew_formula }" \
  "  - { name: chezmoi, source: brew_formula, trackonly: true }"
expect_fails "rejects an unknown key of a package" \
  "package has a key other than name, source, pkg, bin and track_only: chezmoi
package validation failed" personal
for bad_entry in \
  'track_only: true, track_only: false|has the same key twice' \
  'bin: "zz|false"|has a | or a control character in a value' \
  'bin: "zz\n"|has a | or a control character in a value' \
  'track_only: "true\nx"|has a | or a control character in a value' \
  'pkg: [a]|has a value that is a list, a map or tagged !!null' \
  'pkg: []|has a value that is a list, a map or tagged !!null' \
  'pkg: !!str [a]|has a value that is a list, a map or tagged !!null' \
  'pkg: !!null [a]|has a value that is a list, a map or tagged !!null' \
  'bin: !!null {a: b}|has a value that is a list, a map or tagged !!null' \
  'bin: {a: b}|has a value that is a list, a map or tagged !!null' \
  'bin: "zz|false\n", trackonly: true|has a key other than name, source, pkg, bin and track_only'; do
  bad_why="has ${bad_entry#*|has }"
  bad_keys="${bad_entry%"|$bad_why"}"
  make_fixture
  printf '%s\n' "  - { name: zz-odd, source: brew_formula, $bad_keys }" >> "$fixture/.chezmoidata/packages.yaml"
  expect_fails "rejects a package with $bad_keys" \
    "package $bad_why: zz-odd
package validation failed" personal
done
# An entry that says nothing is an entry all the same. The row of the first
# one has only empty fields.
expect_nameless() {
  make_fixture
  printf '%s\n' "  - $1" >> "$fixture/.chezmoidata/packages.yaml"
  expect_fails "rejects the package $1" "package missing name (source=none)
package validation failed" personal
}
expect_nameless '{track_only: ""}'
expect_nameless '{}'
# The name itself: a list of one name is no name.
for bad_name in '[zz-odd]' '{zz-odd: x}'; do
  make_fixture
  printf '%s\n' "  - { name: $bad_name, source: brew_formula }" >> "$fixture/.chezmoidata/packages.yaml"
  expect_fails "rejects a package with the name $bad_name" \
    "package has a value that is a list, a map or tagged !!null: $bad_name
package validation failed" personal
done
# A value left out as a plain null is still one left out; a number is a name.
make_fixture
cat >> "$fixture/.chezmoidata/packages.yaml" <<'YAML'
  - { name: zz-null, source: brew_formula, pkg: null, bin: ~ }
  - { name: zz-nothing, source: brew_formula, pkg: , bin: "" }
  - { name: 12, source: mas, pkg: 34 }
YAML
run_ok "accepts a package with null, empty and number values" "$fixture/scripts/validate-policy.sh" personal
make_fixture
replace_once "$fixture/.chezmoidata/packages.yaml" "  - { name: chezmoi, source: brew_formula }" "  - chezmoi"
expect_fails "rejects a package that is not a map" \
  "could not parse packages from $(cd "$fixture" && pwd)/.chezmoidata/packages.yaml" personal

# The catalog uses no YAML anchors, aliases or merge keys (#724 review): yq
# resolves a merge key differently by version and flag, and each new way of
# writing one slipped past a check for the one before. Any of them anywhere
# marks every entry "merge-key", which validate-policy and the installer
# refuse. Read straight from catalog_packages; a catalog without them reads
# as written.
make_fixture
printf '%s\n' 'packages:' '  - {name: tracked, source: brew_formula, track_only: true}' '  - {name: plain, source: brew_formula}' \
  > "$fixture/plain-packages.yaml"
ref_cases="alias anchor-only entry-first inline alias-merge tagged complex complex-quoted complex-plain-quoted complex-lines alias-key"
for ref_case in $ref_cases; do
  case "$ref_case" in
    alias) printf '%s\n' 'presets:' '  t: &t {name: m, source: brew_formula, track_only: true}' 'packages:' '  - *t' '  - {name: plain, source: brew_formula}' ;;
    anchor-only) printf '%s\n' 'packages:' '  - &t {name: m, source: brew_formula, track_only: true}' '  - {name: plain, source: brew_formula}' ;;
    entry-first) printf '%s\n' 'defaults: &d {track_only: false}' 'packages:' '  - {name: m, source: brew_formula, track_only: null, <<: *d}' '  - {name: plain, source: brew_formula}' ;;
    inline) printf '%s\n' 'packages:' '  - {name: m, source: brew_formula, <<: {track_only: true}}' '  - {name: plain, source: brew_formula}' ;;
    alias-merge) printf '%s\n' 'd: &d {track_only: false}' 'p: &p {name: m, source: brew_formula, track_only: null, <<: *d}' 'packages:' '  - *p' '  - {name: plain, source: brew_formula}' ;;
    tagged) printf '%s\n' 'd: &d {track_only: false}' 'p: &p !pkg {name: m, source: brew_formula, track_only: null, <<: *d}' 'packages:' '  - *p' '  - {name: plain, source: brew_formula}' ;;
    complex) printf '%s\n' 'd: &d {track_only: false}' '? &p {name: m, source: brew_formula, track_only: null, <<: *d}' ': value' 'packages:' '  - *p' '  - {name: plain, source: brew_formula}' ;;
    complex-quoted) printf '%s\n' 'd: &d {track_only: false}' '? &p {name: m, source: brew_formula, track_only: null, !!merge "<<": *d}' ': value' 'packages:' '  - *p' '  - {name: plain, source: brew_formula}' ;;
    complex-plain-quoted) printf '%s\n' 'd: &d {track_only: false}' '? &p {name: m, source: brew_formula, track_only: null, "<<": *d}' ': value' 'packages:' '  - *p' '  - {name: plain, source: brew_formula}' ;;
    complex-lines) printf '%s\n' 'd: &d {track_only: false}' '? &p' '  name: m' '  source: brew_formula' '  track_only: null' '  ? <<' '  : *d' ': value' 'packages:' '  - *p' '  - {name: plain, source: brew_formula}' ;;
    alias-key) printf '%s\n' 'key: &k "<<"' 'd: &d {track_only: true}' 'packages:' '  - {name: m, source: brew_formula, *k : *d}' '  - {name: plain, source: brew_formula}' ;;
  esac > "$fixture/ref-$ref_case.yaml"
done
run_ok "a catalog with any YAML anchor, alias or merge key marks every entry; one without reads as written" \
  env FIXTURE_LIB="$fixture/scripts/lib-policy.sh" FIXTURE_DIR="$fixture" REF_CASES="$ref_cases" bash -c '
    source "$FIXTURE_LIB"
    PACKAGES_FILE="$FIXTURE_DIR/plain-packages.yaml"
    rows="$(catalog_packages 2>/dev/null)"
    grep -Fxq "tracked|brew_formula|||true" <<< "$rows" \
      && grep -Fxq "plain|brew_formula|||false" <<< "$rows" || exit 1
    for ref_case in $REF_CASES; do
      PACKAGES_FILE="$FIXTURE_DIR/ref-$ref_case.yaml"
      rows="$(catalog_packages 2>/dev/null)"
      grep -Fxq "m|brew_formula|||merge-key" <<< "$rows" \
        && grep -Fxq "plain|brew_formula|||merge-key" <<< "$rows" || { echo "case $ref_case: $rows"; exit 1; }
    done
  '
make_fixture
replace_once "$fixture/.chezmoidata/packages.yaml" \
  "  - { name: chezmoi, source: brew_formula }" \
  "  - { name: chezmoi, source: brew_formula, <<: { track_only: true } }"
run_fail_contains \
  "rejects a package catalog with a merge key" \
  "package catalog must not use YAML anchors, aliases or merge keys (<<): chezmoi" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
: > "$fixture/.chezmoidata/packages.yaml"
run_fail_contains \
  "fails closed on empty packages catalog" \
  "no packages parsed" \
  "$fixture/scripts/validate-policy.sh" personal

# Private-backup catalog (backup-paths.yaml) validation.
# reject_backup_entry NAME ENTRY MESSAGE — in a fresh fixture, ENTRY (one
# YAML line) is inserted after the .zshrc.local row of backup-paths.yaml, and
# validate-policy must exit non-zero with MESSAGE. The duplicate case reuses
# that row's path. ENTRY goes through awk -v (insert_once), which processes
# backslash escapes, so a YAML escape is written \\n to arrive as the two
# characters \n — a real newline inside a double-quoted YAML scalar folds
# into a space and the entry would be valid.
reject_backup_entry() {
  make_fixture
  insert_once "$fixture/.chezmoidata/backup-paths.yaml" \
    "  - { path: .zshrc.local, type: file, category: shell }" "$2"
  run_fail_contains "$1" "$3" "$fixture/scripts/validate-policy.sh" personal
}
reject_backup_entry "rejects an absolute backup path" \
  "  - { path: /etc/passwd, type: file }" \
  "backup path must be home-relative (no leading /): /etc/passwd"
reject_backup_entry "rejects a backup path with .." \
  "  - { path: ../evil, type: file }" \
  "backup path must not contain ..: ../evil"
reject_backup_entry "rejects a backup path with glob metacharacters" \
  '  - { path: ".config/x*", type: file }' \
  "backup path must not contain glob metacharacters: .config/x*"
reject_backup_entry "rejects an unknown backup path type" \
  "  - { path: somefile, type: socket }" \
  "unknown backup path type: somefile: socket"
reject_backup_entry "rejects a duplicate backup path" \
  "  - { path: .zshrc.local, type: file }" \
  "duplicate backup path: .zshrc.local"

# Distinct paths must stay distinct, including a single trailing pipe (#390).
make_fixture
printf 'backup_paths:\n  - { path: cfg, type: file }\n  - { path: "cfg|", type: file }\n' \
  > "$fixture/.chezmoidata/backup-paths.yaml"
run_ok_contains \
  "preserves a trailing pipe without a false duplicate" \
  "[ok] backup path: cfg|" \
  "$fixture/scripts/validate-policy.sh" personal
printf '  - { path: "cfg|", type: file }\n' >> "$fixture/.chezmoidata/backup-paths.yaml"
run_fail_contains \
  "reports the full duplicate path including its trailing pipe" \
  "duplicate backup path: cfg|" \
  "$fixture/scripts/validate-policy.sh" personal

# Structural validation happens in the shared parser before any row is
# emitted (#246): a missing path, a "|" in a free-form label (which would
# shift the fields and corrupt the path), or a control character in any
# field (a newline in a path would split into two plausible rows) are all
# rejected with one message — for the baseline here and, through the same
# function, for the local supplement at backup time.
reject_backup_entry "rejects an empty backup path entry (no vacuous pass)" \
  "  - {}" \
  "backup-paths entry invalid in"
reject_backup_entry "rejects a backup path category containing the field delimiter |" \
  '  - { path: only-in-supplement, type: file, category: "shell|override" }' \
  "backup-paths entry invalid in"
# \\n: see reject_backup_entry.
reject_backup_entry "rejects a backup path containing a newline (would split into two rows)" \
  '  - { path: "one\\nfile|other|two", type: file }' \
  "backup-paths entry invalid in"
reject_backup_entry "rejects a non-string backup path type" \
  "  - { path: somefile, type: 1 }" \
  "backup-paths entry invalid in"

# A scalar in place of the list: yq's `// []` would turn `false` into an
# empty list and every per-entry rule would pass vacuously, so the sequence
# check must not go through `//` (Codex review, PR #254).
make_fixture
printf 'backup_paths: false\n' > "$fixture/.chezmoidata/backup-paths.yaml"
run_fail_contains \
  "rejects a scalar false in place of the backup path list" \
  "backup-paths entry invalid in" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
: > "$fixture/.chezmoidata/backup-paths.yaml"
run_fail_contains \
  "fails closed on empty backup-paths catalog" \
  "no backup paths parsed" \
  "$fixture/scripts/validate-policy.sh" personal

# environmentKind cross-check. work / client / agent の deny 表 (lib-policy の
# environment_kind_forbidden_capabilities) の行が kind ごとに全部発火することを
# 確かめる: personal (元から elevated) を各 kind に付け替え、false の enableAiTools と
# enableBridgeOneHook (#508。commit された値に依らないよう personal を名指しで替える。#510)、
# enableClaudeTelemetry (#523。同じく名指しで替える) も true にして、行の文言をすべて assert する。client / agent に profile はまだ無い
# ので、この付け替えが表の行の証明になる。cap 名は表から導かず test に固定する (表から
# 行が落ちる退行を検出するため)。docs/policy-model.md の契約は hard fail なので、
# 文言だけでなく exit code も pin する。client / agent は 7 つ。work は enableBridgeOneHook を
# 除く 6 つで (#512。Mac の中からだけ決定を受ける形を許す)、true にした enableBridgeOneHook が
# work の違反として出ないことも pin する (行に戻る退行と、client / agent の行から落ちる退行の両方を見る)。
for ek_kind in work client agent; do
  make_fixture
  replace_once "$fixture/.chezmoidata/profiles.yaml" "    environmentKind: personal" "    environmentKind: $ek_kind"
  replace_once "$fixture/.chezmoidata/profiles.yaml" "      enableAiTools: false" "      enableAiTools: true"
  flip_personal_capability "$fixture" enableBridgeOneHook true
  flip_personal_capability "$fixture" enableClaudeTelemetry true
  ek_rc=0
  ek_output="$("$fixture/scripts/validate-policy.sh" personal 2>&1)" || ek_rc=$?
  if [[ "$ek_rc" -eq 0 ]]; then
    printf '%s\n' "$ek_output" >&2
    fail "test unexpectedly passed: $ek_kind deny must hard-fail"
    exit 1
  fi
  if [[ "$ek_kind" == work ]]; then
    ek_caps="installPackages installGuiApps allowSecretsAccess allowNetworkTunnels enableAiTools enableClaudeTelemetry"
  else
    ek_caps="installPackages installGuiApps allowSecretsAccess allowNetworkTunnels enableAiTools enableBridgeOneHook enableClaudeTelemetry"
  fi
  ek_missing=""
  for cap in $ek_caps; do
    grep -Fq "environmentKind $ek_kind forbids $cap=true" <<< "$ek_output" || ek_missing="$ek_missing $cap"
  done
  if [[ -z "$ek_missing" ]]; then
    ok "test passed: every $ek_kind deny capability is enforced"
  else
    printf '%s\n' "$ek_output" >&2
    fail "test failed: $ek_kind deny not enforced for:$ek_missing"
    exit 1
  fi
  if [[ "$ek_kind" == work ]]; then
    if grep -Fq "forbids enableBridgeOneHook" <<< "$ek_output"; then
      printf '%s\n' "$ek_output" >&2
      fail "test failed: work must not forbid enableBridgeOneHook (#512)"
      exit 1
    fi
    ok "test passed: work does not forbid enableBridgeOneHook (#512)"
  fi
done

# sandbox が禁止するのは allowSecretsAccess だけ。sandbox にも profile はまだ無いので、
# personal (elevated) を付け替えてこの行が発火することを証明する。module は base だけにする
# (personal だけの module も、sandbox では違反になるため。#837)。
make_fixture
replace_once "$fixture/.chezmoidata/profiles.yaml" "    environmentKind: personal" "    environmentKind: sandbox"
yq -i '.profiles.personal.modules = ["base"]' "$fixture/.chezmoidata/profiles.yaml"
expect_fails "sandbox environmentKind forbids allowSecretsAccess" \
  "environmentKind sandbox forbids allowSecretsAccess=true (profile personal)
policy validation failed for profile: personal" personal

# enum cross-check (#45): work / client / agent forbid npmHardeningMode=off
# (report is the floor; off drops the install-script defenses). Retag the
# committed work profile (npmHardeningMode: report, every forbidden boolean
# false) to each kind, leave it the base module alone (client and agent are
# not allowed every module of work, #837) and force off: the enum row is then
# the only violation, so the hard fail (exit code), not just the message, is
# pinned for every constrained kind. personal would not do for that: its forbidden
# booleans are true, and those rows alone already exit 1. personal is still
# retagged to each kind with off, to pin that the enum row is reported
# alongside the boolean rows (every violation is reported, the check does
# not stop at the first).
for ek_kind in work client agent; do
  make_fixture
  replace_once "$fixture/.chezmoidata/profiles.yaml" "    environmentKind: work" "    environmentKind: $ek_kind"
  replace_once "$fixture/.chezmoidata/profiles.yaml" "      npmHardeningMode: report" "      npmHardeningMode: off"
  yq -i '.profiles.work.modules = ["base"]' "$fixture/.chezmoidata/profiles.yaml"
  expect_fails "$ek_kind environmentKind forbids npmHardeningMode=off" \
    "environmentKind $ek_kind forbids npmHardeningMode=off (profile work)
policy validation failed for profile: work" work

  make_fixture
  replace_once "$fixture/.chezmoidata/profiles.yaml" "    environmentKind: personal" "    environmentKind: $ek_kind"
  replace_once "$fixture/.chezmoidata/profiles.yaml" "      npmHardeningMode: enforce" "      npmHardeningMode: off"
  run_fail_contains \
    "$ek_kind environmentKind reports npmHardeningMode=off alongside the boolean rows" \
    "environmentKind $ek_kind forbids npmHardeningMode=off" \
    "$fixture/scripts/validate-policy.sh" personal
done

# Only the off value is forbidden — a required value ("work must be enforce")
# is deliberately not modeled (the committed work profile runs report for
# company-npm reasons and must keep validating). enforce must also pass for
# every kind: flip all profiles to enforce and assert --all still validates.
# This case and the ones below named "for every environmentKind" run only the
# defined profiles (personal and work), so they do not see a value or a
# capability added to the client, agent or sandbox row alone.
make_fixture
set_capability_all "$fixture" npmHardeningMode enforce
run_ok \
  "npmHardeningMode=enforce is allowed for every environmentKind (only off is forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# The forbidden-enum table itself is validated fail-closed: a row naming a
# value the schema does not declare (a typo would otherwise be a silently
# dead constraint) and a row without '=' both hard-fail. Mutate the fixture's
# lib-policy table to prove each branch fires.
make_fixture
replace_once "$fixture/scripts/lib-policy.sh" \
  "      printf '%s\\\\n' 'npmHardeningMode=off'" \
  "      printf '%s\\\\n' 'npmHardeningMode=typo'"
run_fail_contains \
  "a forbidden-enum row with an undeclared value fails closed" \
  "forbidden-enum row invalid" \
  "$fixture/scripts/validate-policy.sh" work

make_fixture
replace_once "$fixture/scripts/lib-policy.sh" \
  "      printf '%s\\\\n' 'npmHardeningMode=off'" \
  "      printf '%s\\\\n' 'npmHardeningMode off'"
run_fail_contains \
  "a forbidden-enum row without = fails closed" \
  "forbidden-enum row malformed" \
  "$fixture/scripts/validate-policy.sh" work

# An empty value is not a declared one either (#695): the allowed values
# come from the batched reads' memo, and a listing served through a
# here-string would end in an empty line, which allowed the empty value.
make_fixture
replace_once "$fixture/scripts/lib-policy.sh" \
  "      printf '%s\\\\n' 'npmHardeningMode=off'" \
  "      printf '%s\\\\n' 'npmHardeningMode='"
run_fail_contains \
  "a forbidden-enum row with an empty value fails closed" \
  "forbidden-enum row invalid" \
  "$fixture/scripts/validate-policy.sh" work

# enforceAiSandbox is a safety-hardening capability (opposite polarity to the
# install / secret / network / AI-tool capabilities), so it must NOT be in the
# environmentKind forbidden table: a restrictive kind (work) may set it true.
# Flip every profile's value to true and assert --all (personal + work) still
# validates; a regression that forbade it would hard-fail the work profile
# here.
make_fixture
set_capability_all "$fixture" enforceAiSandbox true
run_ok \
  "enforceAiSandbox=true is allowed for every environmentKind (not forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# gateGitHubMcp / enableGitHubIsolatedReader (#119 Phase 1) are also
# safety-hardening capabilities, so they must NOT be in the forbidden table
# either: a restrictive kind (work) may set them true. Flip both across every
# profile and assert --all still validates.
make_fixture
set_capability_all "$fixture" gateGitHubMcp true
set_capability_all "$fixture" enableGitHubIsolatedReader true
run_ok \
  "GitHub guard capabilities are allowed for every environmentKind (not forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# gateUnusedClaudeMcp (#341) only removes MCP exposure from Claude Code (a
# deny), so it must NOT be in the forbidden table either.
make_fixture
set_capability_all "$fixture" gateUnusedClaudeMcp true
run_ok \
  "gateUnusedClaudeMcp=true is allowed for every environmentKind (not forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# enableQualityLoopHooks (#199) only adds gates on the agent (a lint steer and
# a once-per-scope Stop block) and grants no install / secret / network
# privilege, so it must NOT be in the forbidden table either.
make_fixture
set_capability_all "$fixture" enableQualityLoopHooks true
run_ok \
  "enableQualityLoopHooks=true is allowed for every environmentKind (not forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# enableHerdrIntegration (#225) only registers herdr's session-report hook and
# grants no install / secret / network privilege, so it must NOT be in the
# forbidden table either.
make_fixture
set_capability_all "$fixture" enableHerdrIntegration true
run_ok \
  "enableHerdrIntegration=true is allowed for every environmentKind (not forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# enableToolCallRecordHook (#353) only registers agent-tools' tool-call record
# hook (a local JSONL of argument keys) and grants no install / secret /
# network privilege, so it must NOT be in the forbidden table either.
make_fixture
set_capability_all "$fixture" enableToolCallRecordHook true
run_ok \
  "enableToolCallRecordHook=true is allowed for every environmentKind (not forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# enableJaReplyGuardHook (#497) only registers agent-tools' Stop hook that asks
# for a Japanese rewrite once, and grants no install / secret / network
# privilege, so it must NOT be in the forbidden table either.
make_fixture
set_capability_all "$fixture" enableJaReplyGuardHook true
run_ok \
  "enableJaReplyGuardHook=true is allowed for every environmentKind (not forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# enableInstructionUpdateNoticeHook (#547) only registers agent-tools' hook
# that asks a running session to re-read the deployed operating instruction
# (exit 0 always), and grants no install / secret / network privilege, so it
# must NOT be in the forbidden table either.
make_fixture
set_capability_all "$fixture" enableInstructionUpdateNoticeHook true
run_ok \
  "enableInstructionUpdateNoticeHook=true is allowed for every environmentKind (not forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# enableBridgeOneHook (#508) lets a personal Bridge One host answer the AI
# agent's permission prompts (it can return allow / deny), so client / agent
# forbid it (the loop above pins that). personal and sandbox may set it.
# For sandbox the personal profile's allowSecretsAccess is turned off first and
# its modules are cut to base: sandbox forbids that one and the modules for
# personal alone (#837), and the case must fail only on the Bridge hook.
for bridge_kind in personal sandbox; do
  make_fixture
  if [[ "$bridge_kind" != personal ]]; then
    replace_once "$fixture/.chezmoidata/profiles.yaml" "    environmentKind: personal" "    environmentKind: $bridge_kind"
    replace_once "$fixture/.chezmoidata/profiles.yaml" "      allowSecretsAccess: true" "      allowSecretsAccess: false"
    yq -i '.profiles.personal.modules = ["base"]' "$fixture/.chezmoidata/profiles.yaml"
  fi
  flip_personal_capability "$fixture" enableBridgeOneHook true
  run_ok \
    "enableBridgeOneHook=true is allowed for the $bridge_kind environmentKind" \
    "$fixture/scripts/validate-policy.sh" personal
done
# work may set it too (#512: the hook takes decisions only from inside that
# Mac; Bridge One's session-host keeps that limit). The committed work
# profile, whose other forbidden booleans are false, validates with it on.
make_fixture
flip_profile_capability "$fixture" work enableBridgeOneHook true
run_ok \
  "enableBridgeOneHook=true is allowed for the committed work profile (#512)" \
  "$fixture/scripts/validate-policy.sh" work

# codexReviewEffort / codexWorkerEffort (#264) only pick the reasoning effort
# agent-tools' Codex review / worker run with and grant no install / secret /
# network privilege, so no value is forbidden for any environmentKind.
make_fixture
set_capability_all "$fixture" codexReviewEffort xhigh
set_capability_all "$fixture" codexWorkerEffort xhigh
run_ok \
  "codexReviewEffort / codexWorkerEffort are allowed at any value for every environmentKind (not forbidden)" \
  "$fixture/scripts/validate-policy.sh" --all

# The fixture helpers themselves must fail closed: a typo'd capability or
# module silently no-oped in the old awk shape, leaving the following
# assertion to pass against an unflipped fixture (#149). flip_personal_capability
# had no guard until #332: a typo'd capability added a new key instead.
make_fixture
if set_capability_all "$fixture" noSuchCapability true 2>/dev/null; then
  fail "test failed: set_capability_all must reject an undeclared capability"
  exit 1
fi
ok "test passed: set_capability_all fails closed on an undeclared capability"
if remove_module_all "$fixture" no-such-module 2>/dev/null; then
  fail "test failed: remove_module_all must reject an unlisted module"
  exit 1
fi
ok "test passed: remove_module_all fails closed on an unlisted module"
if flip_personal_capability "$fixture" noSuchCapability true 2>/dev/null; then
  fail "test failed: flip_personal_capability must reject a capability the personal profile does not declare"
  exit 1
fi
ok "test passed: flip_personal_capability fails closed on an undeclared capability"
# An empty profiles map must fail too: `[] | all` is vacuously true in yq,
# so without the length guard the helper would "succeed" while setting
# nothing (Codex review, #149).
printf 'profiles: {}\n' > "$fixture/.chezmoidata/profiles.yaml"
if set_capability_all "$fixture" enforceAiSandbox true 2>/dev/null; then
  fail "test failed: set_capability_all must reject an empty profiles map"
  exit 1
fi
ok "test passed: set_capability_all fails closed on an empty profiles map"
if flip_personal_capability "$fixture" enforceAiSandbox true 2>/dev/null; then
  fail "test failed: flip_personal_capability must reject a profiles map without personal"
  exit 1
fi
ok "test passed: flip_personal_capability fails closed when the personal profile is absent"

# ci_gate (#484), checked once here for every suite that uses it: a probe
# that fails answers "fail" on CI and "skip" elsewhere (an empty bin dir
# stands in for a PATH without the tool), a probe that succeeds answers
# "run", and the probe's output reaches neither the answer (the callers
# compare it whole) nor the log. Its stdin is /dev/null, so a probe that
# reads stdin cannot pass on the caller's input.
gate_bin="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-policy-gate.XXXXXX")"
tmp_roots+=("$gate_bin")
gate_ci="$(PATH="$gate_bin" CI=true ci_gate command -v python3 2>&1)"
gate_local="$(PATH="$gate_bin" CI='' ci_gate command -v python3 2>&1)"
gate_run="$(CI=true ci_gate sh -c 'echo probe-out; echo probe-err >&2' 2>&1)"
gate_rc3="$(CI='' ci_gate sh -c 'echo probe-out; echo probe-err >&2; exit 3' 2>&1)"
gate_stdin="$(CI='' ci_gate sh -c 'read -r line' <<< 'caller input' 2>&1)"
if [[ "$gate_ci" != fail || "$gate_local" != skip || "$gate_run" != run || "$gate_rc3" != skip || "$gate_stdin" != skip ]]; then
  fail "test failed: ci_gate answered '$gate_ci' on CI and '$gate_local' elsewhere without the tool (expected fail / skip), '$gate_run' for a probe that prints and succeeds (expected run), '$gate_rc3' for one that prints and exits 3 (expected skip) and '$gate_stdin' for one that reads stdin (expected skip)"
  exit 1
fi
ok "test passed: ci_gate runs on a passing probe, fails on CI and skips elsewhere on a failing one, and keeps the probe's output and stdin out"

# pass / miss (#485), checked once here for the suites that use them: the
# exact case lines, and miss sets the suite's status (a miss that forgot it
# would let a suite exit 0 over a failed case).
pm_out="$(status=0; pass "self-check case" 2>&1; miss "self-check case" 2>&1; printf 'status=%s\n' "$status")"
if [[ "$pm_out" != $'[ok] test passed: self-check case\n[fail] test failed: self-check case\nstatus=1' ]]; then
  printf '%s\n' "$pm_out" >&2
  fail "test failed: pass / miss must print the case lines and miss must set the suite's status to 1"
  exit 1
fi
ok "test passed: pass / miss print the case lines and miss sets the suite's status"

# write_fake_chezmoi / write_call_recorders (#485): a payload with a quote is
# printed as given, the exit code is the one asked for and must be digits,
# and a spy appends "NAME ARGS" to a log that does not exist until it runs.
stub_bin="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-policy-stubs.XXXXXX")"
tmp_roots+=("$stub_bin")
stub_payload=$'{"profile":"it\'s $HOME `x`"}'
write_fake_chezmoi "$stub_bin" "$stub_payload" 3
write_call_recorders "$stub_bin" "$stub_bin/calls" 4 brew npm
stub_rc=0
stub_out="$("$stub_bin/chezmoi" data --format json)" || stub_rc=$?
stub_log_before="absent"
[[ ! -e "$stub_bin/calls" ]] || stub_log_before="present"
spy_rc=0
"$stub_bin/brew" install "a b" || spy_rc=$?
"$stub_bin/npm" >/dev/null 2>&1 || true
if [[ "$stub_out" != "$stub_payload" || "$stub_rc" -ne 3 || "$stub_log_before" != absent || "$spy_rc" -ne 4 ]] \
  || [[ "$(cat "$stub_bin/calls")" != $'brew install a b\nnpm ' ]] \
  || write_fake_chezmoi "$stub_bin" x '1;x' 2>/dev/null \
  || write_call_recorders "$stub_bin" "$stub_bin/calls" '' brew 2>/dev/null; then
  fail "test failed: the stub helpers printed '$stub_out' (exit $stub_rc), the log was $stub_log_before before the spies ran, the spy exited $spy_rc, or a non-digit exit code was accepted"
  exit 1
fi
ok "test passed: write_fake_chezmoi prints a quoted payload as given with its exit code, and write_call_recorders logs NAME ARGS only once called"

# Capability registry (#151): a capability without implemented: true|false
# fails closed, and implemented: false without a doctor disclosure (the
# static proxy: doctor.sh mentions the name) fails. The mutations are
# verified by the failure assertions themselves — a no-op mutation would
# make validate pass and the test fail loudly.
make_fixture
yq -i 'del(.capabilities.enableGitSigning.implemented)' \
  "$fixture/.chezmoidata/capabilities.schema.yaml"
run_fail_contains \
  "capability without an implemented flag fails closed" \
  "enableGitSigning lacks implemented" \
  "$fixture/scripts/validate-policy.sh" personal

# doctor.sh names every capability by now (#767), so the fixture's copy
# loses the one under test.
make_fixture
yq -i '.capabilities.installGuiApps.implemented = false' \
  "$fixture/.chezmoidata/capabilities.schema.yaml"
sed 's/installGuiApps/anotherName/g' "$fixture/scripts/doctor.sh" > "$fixture/doctor.tmp"
cat "$fixture/doctor.tmp" > "$fixture/scripts/doctor.sh"
run_fail_contains \
  "implemented=false without a doctor mention fails (undisclosed dormant)" \
  "installGuiApps is implemented=false but doctor.sh never mentions it" \
  "$fixture/scripts/validate-policy.sh" personal

# Anchor on the LAST capability line so the bogus section lands after the whole
# capabilities block (update this if a later capability is added below). That
# line belongs to the last profile (work), so validate that profile — checking
# another one would not see the inserted section at all (Codex review, PR #272).
# It is an unknown key of the profile (#837; it was ignored before), and its
# own key is not read as a capability.
make_fixture
insert_once "$fixture/.chezmoidata/profiles.yaml" "      codexWorkerEffort: off" "    extraSection:"
insert_once "$fixture/.chezmoidata/profiles.yaml" "    extraSection:" "      sneakyKey: true"
expect_fails "rejects a section after capabilities, and reads no capability in it" \
  'profile work: unknown key "extraSection"
policy validation failed for profile: work' work

make_fixture
: > "$fixture/.chezmoidata/profiles.yaml"
run_fail_contains \
  "fails closed on empty profiles for --list-profiles" \
  "no profiles parsed" \
  "$fixture/scripts/validate-policy.sh" --list-profiles

make_fixture
: > "$fixture/.chezmoidata/capabilities.schema.yaml"
run_fail_contains \
  "fails closed on empty capability schema" \
  "no capabilities parsed" \
  "$fixture/scripts/validate-policy.sh" personal

make_fixture
run_fail_contains \
  "rejects single-dash option as usage error" \
  "unknown option: -x" \
  "$fixture/scripts/validate-policy.sh" -x

# ---- Batched policy reads (#695) ----
# validate-policy, doctor and preflight read each policy file in one yq
# process (lib-policy.sh) and answer the per-entry lookups from what it
# printed (the memo); an entry the memo does not hold is read per entry, as
# every case above does through its failing data. The memo checks run in a
# bash of their own with the fixture lib sourced, so the bash32 job runs
# the parser on 3.2, and print one line per miss.
# The batches need yq 4.54.1 or later (lib-policy.sh). An older v4 reads
# every entry per entry with the same results, so the cases that compare
# the two run on it too, but the memo check and the yq-count bounds do not
# hold there: on CI (which pins 4.54.1) such a yq fails the suite, and
# elsewhere they are skipped with a line naming its version (ci_gate and
# yq_batch_ready in test-lib.sh).
batch_gate="$(ci_gate yq_batch_ready)"
if [[ "$batch_gate" == fail ]]; then
  fail "test failed: yq $(yq_version_text) is older than 4.54.1 on CI, so the batched policy reads (#695) were not checked"
  exit 1
elif [[ "$batch_gate" == skip ]]; then
  item "yq $(yq_version_text) is older than 4.54.1: the batched policy reads fall back to per-entry reads, and their memo check and yq-count bounds were not run (#695)"
fi
if [[ "$batch_gate" == run ]]; then
make_fixture
cat > "$fixture/memo-check.sh" <<'SH'
set -euo pipefail
source "$1"
work_dir="$2"
miss() { printf '  %s\n' "$*"; }
real_mods="$(known_modules)"
real_caps="$(known_capabilities)"
mods_count=0
caps_count=0
while IFS= read -r name; do [[ -z "$name" ]] || mods_count=$((mods_count + 1)); done <<< "$real_mods"
while IFS= read -r name; do [[ -z "$name" ]] || caps_count=$((caps_count + 1)); done <<< "$real_caps"

# The batch output reaches the parser changed as memo_mode says: the line
# chosen is the first whose kind (field 1) is memo_kind (missinglast drops
# the last one and every line after it but END: a record and its child
# lines); memo_field and memo_extra are the field and the text a mode sets
# or adds.
memo_mode=ok
memo_kind=""
memo_field=0
memo_extra=""
yq() {
  local out
  case "$*" in
    *POLICY_BATCH*) ;;
    *)
      command yq "$@"
      return
      ;;
  esac
  [[ "$memo_mode" != fail ]] || return 1
  out="$(command yq "$@")"
  case "$memo_mode" in
    ok) printf '%s\n' "$out" ;;
    partial)
      printf '%s\n' "$out" | sed -n '1,3p'
      return 1
      ;;
    *)
      printf '%s\n' "$out" | awk -F '\t' -v mode="$memo_mode" -v k="$memo_kind" -v f="$memo_field" -v extra="$memo_extra" '
        function join(a, n,   s, j) { s = a[1]; for (j = 2; j <= n; j++) s = s "\t" a[j]; return s }
        { line[NR] = $0; split($0, a, "\t"); if (a[1] == k) { last = NR; if (!first) first = NR; else if (!second) second = NR; if (a[4] == "true" && !firsttrue) firsttrue = NR }
          if (a[1] == "E" && a[2] == "true" && !firstetrue) firstetrue = NR
          if (a[1] == "V" && a[5] != "" && !firstvalue) firstvalue = NR }
        END {
          for (i = 1; i <= NR; i++) {
            l = line[i]
            if (mode == "cut" && l == "END") continue
            if (mode == "missing" && i == first) continue
            if (mode == "tofront" && i == first) continue
            if (mode == "tofront" && i == 1) print line[first]
            if (mode == "swap" && i == first) l = line[second]
            else if (mode == "swap" && i == second) l = line[first]
            if (mode == "set" && i == first) { n = split(l, a, "\t"); a[f] = extra; l = join(a, n) }
            if (mode == "settrue" && i == firsttrue) { n = split(l, a, "\t"); a[f] = extra; l = join(a, n) }
            if (mode == "etruevalue" && i == firstetrue) { n = split(l, a, "\t"); sub(/ .*/, " zz-not-a-bool", a[3]); l = join(a, n) }
            if (mode == "absentvalue" && i == firstvalue) { n = split(l, a, "\t"); a[3] = "0"; a[4] = "false"; l = join(a, n) }
            if (mode == "xvalue" && i == firstvalue) { n = split(l, a, "\t"); a[3] = "x"; a[4] = ""; l = join(a, n) }
            if (mode == "dropfield" && i == first) { n = split(l, a, "\t"); l = join(a, n - 1) }
            if (mode == "addfield" && i == first) l = l "\tzz"
            if (mode == "missinglast" && i >= last && l != "END") continue
            if (mode == "kind" && i == first) l = "Z" substr(l, 2)
            if (mode == "extra" && l == "END") print extra
            if (mode == "stray" && i == 1) print extra
            print l
            if (mode == "dup" && i == first) print l
            if (mode == "trail" && l == "END") print line[1]
            if (mode == "after" && l == "END") print extra
            if (mode == "emptyline" && i == 1) print ""
          }
        }'
      ;;
  esac
}
memo_alter() { memo_mode="$1" memo_kind="${2:-}" memo_field="${3:-0}" memo_extra="${4:-}"; }
mods_held() { printf '%s' "${#POLICY_MEMO_MOD_NAMES[@]}"; }
caps_held() { printf '%s' "${#POLICY_MEMO_CAP_NAMES[@]}"; }
profile_held() {
  if [[ "$POLICY_MEMO_PROFILE_SET" == 1 ]]; then printf '%s' "${#POLICY_MEMO_PV_NAMES[@]}"; else printf none; fi
}
load_all() {
  policy_memo_load_modules "$real_mods"
  policy_memo_load_caps "$real_caps"
  policy_memo_load_profile personal "$real_caps"
}

# Unchanged, every entry of the committed data is fast: the memo holds every
# module, every capability, and the profile with a value for each.
memo_alter ok
load_all
[[ "$(mods_held)" == "$mods_count" ]] || miss "ok: the memo holds $(mods_held) of $mods_count modules"
[[ "$(caps_held)" == "$caps_count" ]] || miss "ok: the memo holds $(caps_held) of $caps_count capabilities"
[[ "$(profile_held)" == "$caps_count" ]] || miss "ok: the profile memo holds $(profile_held) of $caps_count values"

# Any other output keeps no memo, and a reload that fails drops the memo
# loaded before it (each case starts from a full memo).
# expect_no_memo FAMILY LABEL MODE [KIND FIELD EXTRA]
expect_no_memo() {
  local family="$1" label="$2" held
  shift 2
  memo_alter ok
  load_all
  memo_alter "$@"
  case "$family" in
    modules) policy_memo_load_modules "$real_mods"; held="$(mods_held)" ;;
    caps) policy_memo_load_caps "$real_caps"; held="$(caps_held)" ;;
    profile) policy_memo_load_profile personal "$real_caps"; held="$(profile_held)" ;;
  esac
  memo_alter ok
  case "$held" in
    0 | none) ;;
    *) miss "$family: $label: the memo kept $held entries" ;;
  esac
}
for family in modules caps profile; do
  case "$family" in
    modules) key=M extra_record=$'M\tzz-extra\tfast' ;;
    caps) key=C extra_record=$'C\tzz-extra\tslow' ;;
    profile) key=V extra_record=$'V\tzz-extra\t0\tfalse\t' ;;
  esac
  expect_no_memo "$family" "yq fails" fail
  expect_no_memo "$family" "partial output, then yq fails" partial
  expect_no_memo "$family" "END cut off" cut
  expect_no_memo "$family" "a line after END" trail
  expect_no_memo "$family" "a record for a name not asked" extra "" 0 "$extra_record"
  expect_no_memo "$family" "a record renamed" set "$key" 2 zz-renamed
  expect_no_memo "$family" "two records swapped" swap "$key"
  expect_no_memo "$family" "a record missing" missing "$key"
  expect_no_memo "$family" "the last record missing" missinglast "$key"
  expect_no_memo "$family" "an unknown record kind" kind "$key"
  expect_no_memo "$family" "an empty line" emptyline
done
expect_no_memo modules "a kind neither fast nor slow" set M 3 maybe
expect_no_memo modules "a verdict neither true nor false" set E 2 maybe
expect_no_memo modules "a path before any module" stray "" 0 $'P\t.stray'
expect_no_memo caps "an implemented flag neither true nor false" set C 4 maybe
expect_no_memo caps "a slow record with fields" set C 3 slow
expect_no_memo caps "a value before any capability" stray "" 0 $'V\tstray'
expect_no_memo profile "R slow" set R 2 slow
expect_no_memo profile "R twice" dup R
expect_no_memo profile "no S record" missing S
expect_no_memo profile "no N record" missing N
expect_no_memo profile "no Q record while N is true" missing Q
expect_no_memo profile "state x with a bool" set V 3 x
expect_no_memo profile "no R record" missing R
# The records come in the batch's order, each of R, S, N and Q once, and a
# listed name or value is never empty (the shape checks refuse an empty
# one): anything else is not what the batch prints (Codex review, PR #697).
expect_no_memo modules "an empty path" set P 2 ""
expect_no_memo modules "a requires line with an empty key" set E 3 ""
expect_no_memo caps "an empty allowed value" set V 2 ""
expect_no_memo profile "S twice" dup S
expect_no_memo profile "N twice" dup N
expect_no_memo profile "Q twice" dup Q
expect_no_memo profile "a value before R" tofront V
expect_no_memo profile "an N record before S" tofront N
expect_no_memo profile "a module after S false" set S 2 false
expect_no_memo profile "a capability key after N false" set N 2 false
expect_no_memo profile "a true bool with a value other than true or false" settrue V 5 zz-not-a-bool
expect_no_memo profile "an absent value that carries a value" absentvalue V
expect_no_memo profile "a value read per entry that carries a value" xvalue V
expect_no_memo modules "a true verdict with a value other than true or false" etruevalue E
expect_no_memo modules "a requires line without its value" set E 3 zz-key-only
expect_no_memo profile "an empty module name" set L 2 ""
expect_no_memo profile "an empty capability key" set A 2 ""
# A child line after END would join the last record.
expect_no_memo modules "a path after END" after "" 0 $'P\t.zz-after'
expect_no_memo caps "a value after END" after "" 0 $'V\tzz-after'
expect_no_memo profile "a module after END" after "" 0 $'L\tzz-after'
# Every record has its number of fields: one missing or one too many would
# shift the fields left (a fast C record's type read as implemented) or
# join a tab to the last one.
for field_case in modules:M modules:P modules:E caps:C caps:V profile:V profile:L profile:A; do
  expect_no_memo "${field_case%%:*}" "a ${field_case##*:} record without its last field" dropfield "${field_case##*:}"
  expect_no_memo "${field_case%%:*}" "a ${field_case##*:} record with a field too many" addfield "${field_case##*:}"
done

# Every answer from the memo is the per-entry read, byte for byte (stdout
# and stderr) and with its exit code (the per-entry side runs in a subshell
# with the memo set aside): the modules and capabilities of the committed
# data, and both profiles. The memo holds personal while work is read, so
# work must not be answered from personal's memo; the two must differ
# somewhere for that to show, which is checked too.
memo_alter ok
load_all
# exact CMD... — CMD's exit code, output and a closing `|`: the caller's
# command substitution then keeps every trailing newline of the output.
exact() {
  local __out __rc=0
  __out="$(__r=0; "$@" 2>&1 || __r=$?; printf x; exit "$__r")" || __rc=$?
  printf '%s:%s|' "$__rc" "${__out%x}"
}
# memo_off — the memo emptied in this shell (each caller runs it in a
# subshell), so no reader can answer from it even without its file or
# profile check.
memo_off() { POLICY_MEMO_MOD_NAMES=(); POLICY_MEMO_CAP_NAMES=(); POLICY_MEMO_PV_NAMES=(); POLICY_MEMO_PROFILE_SET=0; }
same_read() {
  local got want
  got="$(exact "$@")"
  want="$(memo_off; exact "$@")"
  [[ "$got" == "$want" ]] || miss "$* from the memo: $(printf '%q' "$got"), per entry: $(printf '%q' "$want")"
}
while IFS= read -r module; do
  [[ -n "$module" ]] || continue
  same_read module_paths "$module"
  same_read module_requires "$module"
  while read -r capability _; do
    [[ -z "$capability" ]] || same_read module_requires_is_bool "$module" "$capability"
  done <<< "$(memo_off; module_requires "$module")"
done <<< "$real_mods"
while IFS= read -r capability; do
  [[ -n "$capability" ]] || continue
  same_read capability_type "$capability"
  same_read capability_allowed_values "$capability"
  same_read capability_implemented "$capability"
done <<< "$real_caps"
profiles_differ=0
for profile in personal work; do
  same_read profile_modules "$profile"
  same_read profile_capabilities "$profile"
  while IFS= read -r capability; do
    [[ -n "$capability" ]] || continue
    same_read capability_value "$profile" "$capability"
    same_read profile_capability_is_bool "$profile" "$capability"
    if [[ "$profile" == work ]] \
      && [[ "$(memo_off; capability_value personal "$capability")" != "$(memo_off; capability_value work "$capability")" ]]; then
      profiles_differ=1
    fi
  done <<< "$real_caps"
done
[[ "$profiles_differ" -eq 1 ]] || miss "personal and work hold the same values, so a memo answering for the wrong profile would not show"
policy_memo_load_profile work "$real_caps"
[[ "$POLICY_MEMO_PROFILE" == work ]] || miss "the work profile memo did not load"
while IFS= read -r capability; do
  [[ -z "$capability" ]] || same_read capability_value work "$capability"
done <<< "$real_caps"

# The memo answers only for the file it was read from.
first_module="${real_mods%%$'\n'*}"
memo_modules_file="$MODULES_FILE"
cp "$MODULES_FILE" "$work_dir/other-modules.yaml"
M="$first_module" command yq -i '.modules[strenv(M)].paths = [".zz-other"]' "$work_dir/other-modules.yaml"
MODULES_FILE="$work_dir/other-modules.yaml"
[[ "$(module_paths "$first_module")" == .zz-other ]] || miss "module_paths answered from the memo of another modules file"
MODULES_FILE="$memo_modules_file"
policy_memo_mod_index "$first_module" || miss "the memo no longer answers for its own modules file"
first_cap="${real_caps%%$'\n'*}"
memo_caps_file="$CAPABILITIES_FILE"
cp "$CAPABILITIES_FILE" "$work_dir/other-caps.yaml"
C="$first_cap" command yq -i '.capabilities[strenv(C)].type = "zz-other"' "$work_dir/other-caps.yaml"
CAPABILITIES_FILE="$work_dir/other-caps.yaml"
[[ "$(capability_type "$first_cap")" == zz-other ]] || miss "capability_type answered from the memo of another capabilities file"
CAPABILITIES_FILE="$memo_caps_file"
policy_memo_cap_index "$first_cap" || miss "the memo no longer answers for its own capabilities file"
# The profile memo holds work (loaded above).
memo_profiles_file="$PROFILES_FILE"
cp "$PROFILES_FILE" "$work_dir/other-profiles.yaml"
C="$first_cap" command yq -i '.profiles.work.capabilities[strenv(C)] = "zz-other"' "$work_dir/other-profiles.yaml"
PROFILES_FILE="$work_dir/other-profiles.yaml"
[[ "$(capability_value work "$first_cap")" == zz-other ]] || miss "capability_value answered from the memo of another profiles file"
PROFILES_FILE="$memo_profiles_file"
policy_memo_profile_is work || miss "the profile memo no longer answers for its own profiles file"
# yq 4.54.1 prints a Q record after N false too: a profile whose
# capabilities fail their shape (a list here, which validate-policy rejects
# per entry all the same) keeps its memo, and the memo answers none of
# their shapes (Codex review, PR #697).
cp "$PROFILES_FILE" "$work_dir/list-caps-profiles.yaml"
command yq -i '.profiles.work.capabilities = ["zz-list"]' "$work_dir/list-caps-profiles.yaml"
PROFILES_FILE="$work_dir/list-caps-profiles.yaml"
policy_memo_load_profile work "$real_caps"
policy_memo_profile_is work || miss "a profile whose capabilities are a list kept no memo"
[[ "$POLICY_MEMO_P_CAPS_SHAPE" == 1 ]] || miss "the memo of a profile whose capabilities are a list holds their shape as $POLICY_MEMO_P_CAPS_SHAPE"
PROFILES_FILE="$memo_profiles_file"
policy_memo_load_profile work "$real_caps"

# module_requires_is_bool walks whole lines only: a memo line without its
# newline (the loader never stores one) ends the walk and yq answers, where
# the walk used to stay on that line for ever. Bounded at 10 seconds.
(
  POLICY_MEMO_MOD_REQ[0]="zz-none true"
  POLICY_MEMO_MOD_REQBOOL[0]="false"
  module_requires_is_bool "${POLICY_MEMO_MOD_NAMES[0]}" zz-other > /dev/null 2>&1 || true
) &
walk_pid=$!
walk_ticks=0
while kill -0 "$walk_pid" 2>/dev/null && ((walk_ticks < 100)); do
  sleep 0.1
  walk_ticks=$((walk_ticks + 1))
done
if kill -0 "$walk_pid" 2>/dev/null; then
  kill "$walk_pid" 2>/dev/null || true
  miss "module_requires_is_bool did not return for a memo line without its newline"
fi
wait "$walk_pid" 2>/dev/null || true
SH
memo_check_rc=0
memo_check_out="$(bash "$fixture/memo-check.sh" "$fixture/scripts/lib-policy.sh" "$fixture" 2>&1)" || memo_check_rc=$?
if [[ "$memo_check_rc" -eq 0 && -z "$memo_check_out" ]]; then
  ok "test passed: the batched reads keep a memo only from output that parses whole, and every memo answer is the per-entry read"
else
  printf '%s\n' "$memo_check_out" >&2
  fail "test failed: batched read memo (exit $memo_check_rc)"
  exit 1
fi
fi # batch_gate run

# End to end: every line, its stream and the exit code of validate-policy are
# the same with the batched reads and with every batch failing (each entry
# then read per entry, as before #695). The yq in front counts its calls, so
# a silent fall back to the per-entry reads shows (for one, a yq update that
# changes what a batch expression means): the bounds are the counts of the
# committed data (16 / 22 / 28 in #695) with a small margin, checked on a
# yq the batches run on (batch_gate above).
make_fixture
write_count_yq "$fixture/count-yq"
for batch_case in personal:20 work:26 --all:32; do
  batch_args="${batch_case%:*}"
  batch_bound="${batch_case##*:}"
  for batch_off in 0 1; do
    : > "$fixture/calls-$batch_off"
    batch_rc=0
    env PATH="$fixture/count-yq:$PATH" YQ_CALLS="$fixture/calls-$batch_off" YQ_BATCH_OFF="$batch_off" \
      "$fixture/scripts/validate-policy.sh" "$batch_args" \
      > "$fixture/out-$batch_off" 2> "$fixture/err-$batch_off" || batch_rc=$?
    printf '%s' "$batch_rc" > "$fixture/rc-$batch_off"
  done
  batch_on_calls="$(wc -c < "$fixture/calls-0" | tr -d ' ')"
  batch_off_calls="$(wc -c < "$fixture/calls-1" | tr -d ' ')"
  if cmp -s "$fixture/out-0" "$fixture/out-1" && cmp -s "$fixture/err-0" "$fixture/err-1" \
    && cmp -s "$fixture/rc-0" "$fixture/rc-1"; then
    ok "test passed: validate-policy $batch_args prints the same with and without the batched reads"
  else
    diff "$fixture/out-0" "$fixture/out-1" >&2 || true
    diff "$fixture/err-0" "$fixture/err-1" >&2 || true
    fail "test failed: validate-policy $batch_args differs without the batched reads (exit $(cat "$fixture/rc-0") / $(cat "$fixture/rc-1"))"
    exit 1
  fi
  if [[ "$batch_gate" != run ]]; then
    :
  elif [[ "$batch_on_calls" -le "$batch_bound" && "$batch_off_calls" -gt "$batch_on_calls" ]]; then
    ok "test passed: validate-policy $batch_args starts $batch_on_calls yq processes (at most $batch_bound; $batch_off_calls read per entry)"
  else
    fail "test failed: validate-policy $batch_args started $batch_on_calls yq processes (want at most $batch_bound, and fewer than the $batch_off_calls of the per-entry reads)"
    exit 1
  fi
done

# A merge key at the document root makes yq warn on stderr at every read
# from the root: the batches leave every entry of such a file to the
# per-entry reads, which print those warnings as before. Each of the three
# files has one, so a batch that read its file anyway would print fewer.
make_fixture
for root_file in profiles modules capabilities.schema; do
  prepend_text "$fixture/.chezmoidata/$root_file.yaml" $'zzroot: &ZZ {zz: 1}\n<<: *ZZ'
done
expect_batch_same "keeps yq's warnings for a merge key at the root of each policy file" 0 "" personal
# On a yq the batches run on (batch_gate above), the warning must be there,
# or the case checked nothing; an older v4 may not print it.
if [[ "$batch_gate" == run ]] && ! grep -q 'level=WARN' "$fixture/batch-err-1"; then
  fail "test failed: yq printed no warning for a merge key at the root, so the case above checked nothing"
  exit 1
fi

# yq_batch_ready (test-lib.sh): 4.54.1 and later only, compared as numbers.
make_fixture
mkdir -p "$fixture/fakebin"
batch_ready_misses=""
for batch_version in v4.53.6:no v4.54.0:no v4.9.99:no v3.99.99:no v4.54:no unknown:no \
  v4.54.1:yes 4.54.1:yes v4.54.10:yes v4.55.0:yes v4.100.0:yes v5.0.0:yes; do
  printf '#!/bin/sh\necho "yq (https://github.com/mikefarah/yq/) version %s"\n' "${batch_version%:*}" > "$fixture/fakebin/yq"
  chmod +x "$fixture/fakebin/yq"
  batch_ready=no
  if (PATH="$fixture/fakebin:$PATH" yq_batch_ready); then
    batch_ready=yes
  fi
  [[ "$batch_ready" == "${batch_version##*:}" ]] || batch_ready_misses+=" ${batch_version%:*}"
done
if [[ -n "$batch_ready_misses" ]]; then
  fail "test failed: yq_batch_ready answered wrongly for:$batch_ready_misses"
  exit 1
fi
ok "test passed: yq_batch_ready takes yq 4.54.1 and later only"

# require_yq must reject a wrong yq, not just a missing one. Shadow yq
# with a fake earlier in PATH so the test is independent of whatever yq
# the host has (CI runners ship one in /usr/bin). The version text is
# another tool's output: shown through display_safe (#335), so a terminal
# escape in it is a `?`, never a raw byte.
# fake_yq_case NAME VERSION_CMD MESSAGE — in a fresh fixture whose fake yq
# runs the sh command VERSION_CMD, validate-policy must exit non-zero with
# MESSAGE and no raw ESC in its output.
fake_yq_case() {
  local name="$1" version_cmd="$2" expected="$3" output rc=0
  make_fixture
  mkdir -p "$fixture/fakebin"
  printf '#!/bin/sh\n%s\n' "$version_cmd" > "$fixture/fakebin/yq"
  chmod +x "$fixture/fakebin/yq"
  output="$(env PATH="$fixture/fakebin:$PATH" "$fixture/scripts/validate-policy.sh" personal 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]] && grep -Fq -- "$expected" <<< "$output" && ! grep -Fq $'\033' <<< "$output"; then
    ok "test passed: $name"
  else
    printf '%s\n' "$output" | LC_ALL=C cat -v >&2
    fail "test failed: $name (exit $rc; want non-zero, $expected, no raw ESC)"
    return 1
  fi
}
fake_yq_case "fails closed on a non-mikefarah yq" \
  'echo "yq 3.4.3 (python)"' \
  "wrong yq variant"
fake_yq_case "fails closed on yq older than v4" \
  'echo "yq (https://github.com/mikefarah/yq/) version v3.4.0"' \
  "yq v4+ required"
fake_yq_case "a yq version with a terminal escape is shown with ? (variant)" \
  'printf "yq 3\033[2J (python)\n"' \
  "wrong yq variant: need mikefarah/yq v4, got: yq 3?[2J (python)"
fake_yq_case "a yq version with a terminal escape is shown with ? (old)" \
  'printf "yq (https://github.com/mikefarah/yq/) version v3\033[2J\n"' \
  "yq v4+ required, got: yq (https://github.com/mikefarah/yq/) version v3?[2J"

# ---- Software catalog drift (report_catalog_drift) ----
# report_catalog_drift probes real package managers, so tests run it against
# fake brew / npm / go on a minimal PATH (only the fakes, a symlinked yq,
# and coreutils). This keeps the inventory fully controlled and independent
# of whatever is installed on the host or CI runner. Every assertion also
# proves the report-only contract: run_ok_contains requires exit 0, so the
# drift cases confirm drift never changes the exit code.

# Globals set by setup_drift: drift_dir (fake inventory + go bin),
# drift_fakebin (fake managers + yq symlink). Reuses `fixture` from
# make_fixture for the sourced lib-policy.sh and packages.yaml.
#
# shell_env_formulae mirrors the #96 interactive-shell brew formulae now in the
# catalog so the reality-seed stays drift-free; reused by the override cases
# below so each still introduces exactly one drift.
shell_env_formulae=(starship zoxide fzf fzf-tab zsh-autosuggestions \
  zsh-syntax-highlighting zsh-completions ripgrep fd eza bat direnv)
setup_drift() {
  make_fixture
  drift_dir="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-drift.XXXXXX")"
  tmp_roots+=("$drift_dir")
  drift_fakebin="$drift_dir/bin"
  mkdir -p "$drift_fakebin" "$drift_dir/go/bin"

  cat > "$drift_fakebin/brew" <<'EOF'
#!/bin/sh
case "$*" in
  "list --formula"*) cat "$DRIFT_DIR/brew_formulae" 2>/dev/null ;;
  "leaves"*) cat "$DRIFT_DIR/brew_leaves" 2>/dev/null ;;
  "list --cask"*) cat "$DRIFT_DIR/brew_casks" 2>/dev/null ;;
esac
exit 0
EOF
  cat > "$drift_fakebin/npm" <<'EOF'
#!/bin/sh
case "$*" in
  "ls -g"*) cat "$DRIFT_DIR/npm.json" 2>/dev/null ;;
  "root -g"*) echo "$DRIFT_DIR/npm-global" ;;
esac
exit 0
EOF
  cat > "$drift_fakebin/go" <<'EOF'
#!/bin/sh
if [ "$1" = "env" ] && [ "$2" = "GOBIN" ]; then echo ""; exit 0; fi
if [ "$1" = "env" ] && [ "$2" = "GOPATH" ]; then echo "$FAKE_GOPATH"; exit 0; fi
exit 0
EOF
  chmod +x "$drift_fakebin/brew" "$drift_fakebin/npm" "$drift_fakebin/go"
  # Make the fake bin fully self-contained so report_catalog_drift runs with
  # PATH=$drift_fakebin only. A minimal PATH that still included /usr/bin
  # would leak host tools: GitHub's ubuntu runner ships a real `go` in
  # /usr/bin, which would defeat the go-absent test. Symlinking the few real
  # tools the function needs keeps manager presence controlled by the fakes
  # alone (and host-independent).
  local tool
  for tool in bash sh cat dirname mktemp sort grep find basename awk rm yq; do
    ln -s "$(command -v "$tool")" "$drift_fakebin/$tool"
  done

  # Default inventory == the reality-seed catalog (drift-free baseline).
  printf '%s\n' age awscli chezmoi colima docker docker-compose gh herdr mise opencode shellcheck tmux yq zstd "${shell_env_formulae[@]}" \
    > "$drift_dir/brew_formulae"
  printf '%s\n' age awscli chezmoi colima docker docker-compose gh herdr mise opencode shellcheck tmux yq zstd "${shell_env_formulae[@]}" \
    > "$drift_dir/brew_leaves"
  printf '%s\n' 1password-cli iterm2 swiftbar > "$drift_dir/brew_casks"
  # npm and corepack are node-bundled; including them proves they are
  # filtered out and never reported as undeclared.
  printf '%s' '{"dependencies":{"@openai/codex":{},"npm":{},"corepack":{}}}' \
    > "$drift_dir/npm.json"
  touch "$drift_dir/go/bin/goreleaser" "$drift_dir/go/bin/tacho"
  chmod +x "$drift_dir/go/bin/goreleaser" "$drift_dir/go/bin/tacho"
}

# drift_report [count] — the report itself, on the fake managers.
drift_report() {
  env "PATH=$drift_fakebin" \
      "DRIFT_DIR=$drift_dir" \
      "FAKE_GOPATH=$drift_dir/go" \
      "LIBPOLICY=$fixture/scripts/lib-policy.sh" \
      bash -c 'set -euo pipefail; source "$LIBPOLICY"; report_catalog_drift "$@"' _ "$@"
}

run_drift() {
  run_ok_contains "$1" "$2" drift_report "${@:3}"
}

# Drop one entry from the seeded brew inventory to simulate a declared-but-
# absent package. Mutating the seed (rather than re-listing it) keeps each
# override case inheriting the full reality-seed, so it introduces exactly one
# drift and can never silently diverge from shell_env_formulae.
drift_seed_remove() {
  local entry="$1" f
  for f in brew_formulae brew_leaves; do
    grep -vx "$entry" "$drift_dir/$f" > "$drift_dir/$f.tmp"
    mv "$drift_dir/$f.tmp" "$drift_dir/$f"
  done
}

setup_drift
run_drift "catalog drift: clean when reality matches the catalog" "no catalog drift"

setup_drift
printf 'librsvg\n' >> "$drift_dir/brew_leaves"
run_drift "catalog drift: flags an undeclared brew leaf" \
  "undeclared: librsvg (brew_formula leaf not in catalog)"

setup_drift
drift_seed_remove chezmoi
run_drift "catalog drift: flags a declared package that is not installed" \
  "not installed: chezmoi (brew_formula)"

setup_drift
# Declared via brew but absent from brew, while the command resolves on
# PATH -> source drift (info), not "not installed".
drift_seed_remove gh
printf '#!/bin/sh\nexit 0\n' > "$drift_fakebin/gh"
chmod +x "$drift_fakebin/gh"
run_drift "catalog drift: source mismatch is info when the command is on PATH" \
  "source drift: gh declared brew_formula"

setup_drift
touch "$drift_dir/go/bin/stray-tool"
chmod +x "$drift_dir/go/bin/stray-tool"
run_drift "catalog drift: flags an undeclared go binary" \
  "undeclared: stray-tool (go binary not in catalog)"

# The Go toolchain's own binaries (go, gofmt) sit in the scanned bin dir when
# the toolchain manager points GOBIN at $GOROOT/bin (mise does). They are not
# catalog-managed go_install packages, so they must not surface as undeclared
# sprawl -- the seed already declares goreleaser/tacho, so adding only go/gofmt
# must leave the catalog drift-free.
setup_drift
touch "$drift_dir/go/bin/go" "$drift_dir/go/bin/gofmt"
chmod +x "$drift_dir/go/bin/go" "$drift_dir/go/bin/gofmt"
run_drift "catalog drift: go toolchain binaries are not undeclared sprawl" \
  "no catalog drift"

# With none of the managers there is nothing to compare, which is not the
# same as no drift (#767). mas alone is the same: no entry of the catalog is
# of it, and it has no check for undeclared apps. An entry of it is compared.
setup_drift
rm -f "$drift_fakebin/brew" "$drift_fakebin/npm" "$drift_fakebin/go"
drift_compared="[info] - catalog: nothing was compared: no package manager that its entries need is on PATH"
for drift_managers in none mas; do
  if [[ "$drift_managers" == mas ]]; then
    printf '#!/bin/sh\necho "497799835  Xcode  (26.0)"\n' > "$drift_fakebin/mas"
    chmod +x "$drift_fakebin/mas"
  fi
  for drift_mode in "" count; do
    drift_out="$(drift_report ${drift_mode:+"$drift_mode"} 2>&1)"
    if grep -Fxq "$drift_compared" <<< "$drift_out" \
      && ! grep -Fq "no catalog drift" <<< "$drift_out" && ! grep -Fq "[warn]" <<< "$drift_out"; then
      ok "test passed: catalog drift: nothing compared is not clean (managers: $drift_managers, ${drift_mode:-each})"
    else
      printf '%s\n' "$drift_out" >&2
      fail "test failed: catalog drift: the report must say that nothing was compared (managers: $drift_managers, ${drift_mode:-each})"
      exit 1
    fi
  done
done
yq -i '.packages += [{"name": "xcode", "source": "mas", "pkg": "497799835"}]' "$fixture/.chezmoidata/packages.yaml"
drift_out="$(drift_report 2>&1)"
if grep -Fxq "[ok] installed: xcode (mas)" <<< "$drift_out" && grep -Fxq "[ok] no catalog drift" <<< "$drift_out"; then
  ok "test passed: catalog drift: an entry of mas alone is a comparison"
else
  printf '%s\n' "$drift_out" >&2
  fail "test failed: catalog drift: an entry of mas must count as compared"
  exit 1
fi

# `count` (#767): the two kinds of gap are numbers in one line, not warns; a
# source drift is still named, and no gap is still "no catalog drift".
setup_drift
drift_seed_remove chezmoi
drift_seed_remove tmux
printf 'librsvg\n' >> "$drift_dir/brew_leaves"
drift_out="$(drift_report count 2>&1)"
if grep -Fq "[info] - catalog: 2 entries not installed, 1 installed but not in the catalog; counts only" <<< "$drift_out" \
  && ! grep -Fq "[warn]" <<< "$drift_out" && ! grep -Fq "no catalog drift" <<< "$drift_out"; then
  ok "test passed: catalog drift: count reports the gaps as numbers, without a warn"
else
  printf '%s\n' "$drift_out" >&2
  fail "test failed: catalog drift: count must be one line of numbers"
  exit 1
fi

setup_drift
drift_out="$(drift_report count 2>&1)"
if grep -Fq "[ok] no catalog drift" <<< "$drift_out" && ! grep -Fq "counts only" <<< "$drift_out"; then
  ok "test passed: catalog drift: count with nothing missing is clean, without a line of zeros"
else
  printf '%s\n' "$drift_out" >&2
  fail "test failed: catalog drift: count with nothing missing must be clean"
  exit 1
fi

setup_drift
rm -f "$drift_fakebin/brew"
run_drift "catalog drift: skips a missing package manager (report-only)" \
  "brew: not found (brew sources skipped)"

setup_drift
# go absent must be a skip, not "not installed": a go-built binary can linger
# in GOPATH/bin without go, but the contract treats an absent manager as skip.
rm -f "$drift_fakebin/go"
run_drift "catalog drift: skips go_install when go is absent" \
  "skip goreleaser: go not available"

# Report writes survive EINTR (#378). bash 3.2 installs its SIGCHLD handler
# without SA_RESTART: a child that exits while a report write to a full pipe
# is blocked failed the printf builtin with EINTR, and under set -e the
# script stopped half-way (doctor on the macOS bash32 CI job). The scripts
# run under this suite's bash ($BASH). Each step waits on a cue, not on a
# clock (#378 review): the reader reads only once the test releases it; the
# writer notes the index of each line before writing it, and an index that
# has stood still for a second with the writer unfinished is a writer
# blocked on the full pipe (the lines far outgrow any pipe, and nothing
# reads them yet). Only then are the writer's children let go; they end
# over a second, so even a writer that stood still for another reason is
# blocked when the later ones end, and the index must not have moved by the
# time all have ended. The reader is released after that. Every [info] /
# [warn] line — some longer than any stdio buffer — must then arrive exactly
# once and in order. A control run writes the same lines with the bare
# builtin: under bash 3.2 it must stop short, or the fixture did not
# reproduce the condition and the case would pass vacuously (bash 4+
# restarts the write by itself, so there the control is only reported).
# Every process these cases leave waiting also stops waiting once the temp
# dir is gone, so an interrupted suite (whose EXIT trap removes it) leaves
# none behind (#378 review).
eintr_dir="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-policy-eintr.XXXXXX")"
tmp_roots+=("$eintr_dir")
cat > "$eintr_dir/writer.sh" <<'SH'
set -euo pipefail
source "$EINTR_LIB"
emit() {
  if [[ "$EINTR_MODE" == bare ]]; then
    if (($1 % 2)); then printf '[warn] %s\n' "$2" >&2; else printf '[info] - %s\n' "$2"; fi
  elif (($1 % 2)); then
    warn "$2"
  else
    item "$2"
  fi
}
for delay in 0 0.25 0.5 0.75 1; do
  (
    until [[ -e "$EINTR_DIR/go" || ! -d "$EINTR_DIR" || "$SECONDS" -ge 120 ]]; do sleep 0.05; done
    sleep "$delay"
  ) &
  printf '%s\n' "$!" >> "$EINTR_DIR/kids"
done
for ((i = 0; i < 3000; i++)); do
  if ((i % 500 == 250)); then printf -v line '%070000d' "$i"; else printf -v line '%095d' "$i"; fi
  printf '%s\n' "$i" > "$EINTR_DIR/at"
  emit "$i" "$line"
done
wait
printf 'writer finished\n' > "$EINTR_DIR/done"
SH
for ((i = 0; i < 3000; i++)); do
  if ((i % 500 == 250)); then printf -v line '%070000d' "$i"; else printf -v line '%095d' "$i"; fi
  if ((i % 2)); then printf '[warn] %s\n' "$line"; else printf '[info] - %s\n' "$line"; fi
done > "$eintr_dir/want"
# eintr_hold FILE — wait until FILE exists, its dir is gone, or two minutes
# pass: how the readers below wait for their release.
eintr_hold() {
  local t
  for ((t = 0; t < 2400; t++)); do
    [[ ! -e "$1" && -d "${1%/*}" ]] || return 0
    sleep 0.05
  done
}
# eintr_wait_blocked — wait (up to 30 s) until the writer's line index has
# stood still for a second with the writer unfinished. Returns 1 at the
# deadline, or when the writer finished (it cannot have blocked).
eintr_wait_blocked() {
  local last="" now still=0 tries
  for ((tries = 0; tries < 300; tries++)); do
    sleep 0.1
    [[ ! -e "$eintr_dir/done" ]] || return 1
    now="$(cat "$eintr_dir/at" 2>/dev/null || true)"
    if [[ -n "$now" && "$now" == "$last" ]]; then
      still=$((still + 1))
      [[ "$still" -lt 10 ]] || return 0
    else
      still=0
      last="$now"
    fi
  done
  return 1
}
# eintr_wait_gone FILE TENTHS — wait (up to TENTHS tenths of a second) until
# no pid listed in FILE is alive. Returns 1 at the deadline, or when FILE
# lists no pid.
eintr_wait_gone() {
  local pid alive listed tries
  for ((tries = 0; tries < $2; tries++)); do
    alive=0 listed=0
    while IFS= read -r pid; do
      [[ -n "$pid" ]] || continue
      listed=1
      if kill -0 "$pid" 2>/dev/null; then alive=1; fi
    done < "$1"
    [[ "$listed" -eq 1 ]] || return 1
    [[ "$alive" -eq 1 ]] || return 0
    sleep 0.1
  done
  return 1
}
# eintr_run MODE — run the writer through the cued steps; leaves got / done,
# and eintr_cued=0 when a cue was not met (the run then proves nothing).
# The children and the reader are let go whatever happened, so the run
# always ends.
eintr_run() {
  local pipeline at
  rm -f "$eintr_dir/got" "$eintr_dir/done" "$eintr_dir/at" "$eintr_dir/kids" \
    "$eintr_dir/go" "$eintr_dir/release"
  EINTR_LIB="$SCRIPT_DIR/lib-policy.sh" EINTR_DIR="$eintr_dir" EINTR_MODE="$1" \
    "$BASH" "$eintr_dir/writer.sh" 2>&1 \
    | { eintr_hold "$eintr_dir/release"; cat; } > "$eintr_dir/got" &
  pipeline=$!
  eintr_cued=0
  if eintr_wait_blocked; then
    at="$(cat "$eintr_dir/at")"
    : > "$eintr_dir/go"
    if eintr_wait_gone "$eintr_dir/kids" 100 && [[ "$(cat "$eintr_dir/at")" == "$at" ]]; then
      eintr_cued=1
    fi
  fi
  : > "$eintr_dir/go"
  : > "$eintr_dir/release"
  wait "$pipeline" || true
}
# The control's failure shows as a writer that did not finish (set -e ends it
# at the failed write), not as bash's "write error" message: that message is
# written to the same blocked pipe, and the next child's SIGCHLD can cut it
# too.
eintr_run bare
if [[ "$eintr_cued" -ne 1 ]]; then
  fail "test failed: in the EINTR fixture's control run the writer did not stay blocked on the full pipe until its children had ended, within the deadline"
  exit 1
fi
eintr_bare_lines="$(wc -l < "$eintr_dir/got" | tr -d ' ')"
if [[ "$(cat "$eintr_dir/done" 2>/dev/null)" == "writer finished" ]] && cmp -s "$eintr_dir/want" "$eintr_dir/got"; then
  eintr_bare_whole=1
else
  eintr_bare_whole=0
fi
if [[ "${BASH_VERSINFO[0]}" -lt 4 && "$eintr_bare_whole" -eq 1 ]]; then
  fail "test failed: the EINTR fixture did not reproduce under bash $BASH_VERSION (the bare builtin wrote every line), so the report case below would pass vacuously"
  exit 1
fi
info "EINTR fixture: the bare builtin wrote $eintr_bare_lines of 3000 lines under bash $BASH_VERSION (finished whole: $eintr_bare_whole)"
eintr_run report
if [[ "$eintr_cued" -ne 1 ]]; then
  fail "test failed: in the EINTR fixture's report run the writer did not stay blocked on the full pipe until its children had ended, within the deadline"
  exit 1
fi
if [[ "$(cat "$eintr_dir/done" 2>/dev/null)" == "writer finished" ]] && cmp -s "$eintr_dir/want" "$eintr_dir/got"; then
  ok "test passed: report lines survive an EINTR on a blocked write (each line once, in order, long lines whole, no write error)"
else
  fail "test failed: a report write interrupted by SIGCHLD lost, repeated or broke the output, or stopped the script (got $(wc -l < "$eintr_dir/got" | tr -d ' ') of 3000 lines; $(grep -c 'write error' "$eintr_dir/got" || true) write error(s))"
  exit 1
fi
# A write that cannot be made at all still fails (it is not turned into a
# success): stdout or stderr closed.
if (source "$SCRIPT_DIR/lib-policy.sh"; report_write 1 'x') >&- 2>/dev/null \
  || (source "$SCRIPT_DIR/lib-policy.sh"; report_write 2 'x' 2>&-) 2>/dev/null; then
  fail "test failed: report_write must fail when its fd is closed"
  exit 1
fi
ok "test passed: report_write still fails when its fd is closed"
# A TERM sent to the script alone while a report write is blocked (the
# reader stopped reading) runs the script's trap at once (#378 review):
# waiting on the write in the foreground would hold the trap — doctor's
# probe cleanup, private-backup's removal of its plaintext temps — until the
# reader came back. The trap ends the writer in flight with
# report_write_stop, as the reporting scripts' traps do, so no writer is
# left behind on the pipe. The reader is released only after both are
# judged, so a trap held until the reader came back cannot pass, and the
# line being written when the TERM landed must not have arrived: a write
# that was not blocked would have finished it, and the case would prove
# nothing. A second run lands another signal (HUP) on the script while its
# TERM trap is inside report_write_stop (from a pgrep shim), whose own trap
# must still find and end the writer (#378 review). Only the bash 3.2 path
# (the background writer) is held to this: bash 4+ writes with the builtin
# in place and restarts the write after the trap's signal, as it always
# did, so the cases are skipped there.
if [[ "${BASH_VERSINFO[0]}" -ge 4 ]]; then
  info "skipped the blocked-write TERM cases under bash $BASH_VERSION (the builtin write is restarted; unchanged by #378)"
else
cat > "$eintr_dir/term.sh" <<'SH'
set -euo pipefail
source "$EINTR_LIB"
trap 'printf "trapped\n" > "$EINTR_DIR/trapped"; report_write_stop; trap - TERM; kill -TERM $$' TERM
trap 'report_write_stop; trap - HUP; kill -HUP $$' HUP
printf '%s\n' "$$" > "$EINTR_DIR/term.pid"
for ((i = 0; i < 3000; i++)); do
  printf -v line '%095d' "$i"
  printf '%s\n' "$i" > "$EINTR_DIR/at"
  item "$line"
done
SH
mkdir "$eintr_dir/shim"
cat > "$eintr_dir/shim/pgrep" <<'SH'
#!/bin/sh
# The first call lands a HUP on the script, then answers as pgrep does.
if [ ! -e "$EINTR_DIR/second" ]; then
  : > "$EINTR_DIR/second"
  kill -HUP "$(cat "$EINTR_DIR/term.pid")"
fi
exec "$EINTR_PGREP" "$@"
SH
chmod +x "$eintr_dir/shim/pgrep"
eintr_pgrep="$(command -v pgrep)"
# term_case MODE — run the TERM case (MODE plain, or reenter for the second
# signal); sets term_failure, empty when it passed.
term_case() {
  local pipeline at path="$PATH" line
  rm -f "$eintr_dir/done" "$eintr_dir/at" "$eintr_dir/release" "$eintr_dir/term.pid" \
    "$eintr_dir/term.writer" "$eintr_dir/term.got" "$eintr_dir/trapped" "$eintr_dir/second"
  [[ "$1" != reenter ]] || path="$eintr_dir/shim:$PATH"
  PATH="$path" EINTR_LIB="$SCRIPT_DIR/lib-policy.sh" EINTR_DIR="$eintr_dir" EINTR_PGREP="$eintr_pgrep" \
    "$BASH" "$eintr_dir/term.sh" \
    | { eintr_hold "$eintr_dir/release"; cat; } > "$eintr_dir/term.got" &
  pipeline=$!
  term_failure=""
  if eintr_wait_blocked; then
    at="$(cat "$eintr_dir/at")"
    # The writer blocked on the pipe is term.sh's one child.
    pgrep -P "$(cat "$eintr_dir/term.pid")" > "$eintr_dir/term.writer" 2>/dev/null || true
    kill -TERM "$(cat "$eintr_dir/term.pid")" 2>/dev/null || true
    term_trapped=0
    for ((i = 0; i < 30; i++)); do
      if [[ -s "$eintr_dir/trapped" ]]; then
        term_trapped=1
        break
      fi
      sleep 0.1
    done
    if [[ "$term_trapped" -ne 1 ]]; then
      term_failure="a TERM to the script while a report write was blocked did not run its trap within 3 seconds (the trap waited for the reader)"
    elif ! eintr_wait_gone "$eintr_dir/term.writer" 30; then
      term_failure="the blocked report writer was still alive 3 seconds after the trap, or none was found (report_write_stop did not end it)"
    elif [[ "$1" == reenter && ! -e "$eintr_dir/second" ]]; then
      term_failure="the pgrep shim did not land the second signal (the case proves nothing)"
    fi
  else
    term_failure="the writer did not block on the full pipe within the deadline"
  fi
  : > "$eintr_dir/release"
  # bash 3.2 reports the script that the TERM / HUP ended ("Terminated: 15",
  # "Hangup: 1") on stderr when it reaps the pipeline; that is the expected
  # end here, so it is not shown (as in check_suite_interrupt).
  wait "$pipeline" 2>/dev/null || true
  if [[ -z "$term_failure" ]]; then
    printf -v line '[info] - %095d' "$at"
    if grep -Fqx -- "$line" "$eintr_dir/term.got"; then
      term_failure="the line being written when the TERM landed arrived whole: the write was not blocked (the case proves nothing) or the trap waited for it"
    elif [[ "$(cat "$eintr_dir/at")" != "$at" ]]; then
      term_failure="the script went on writing after the TERM"
    fi
  fi
}
term_case plain
if [[ -n "$term_failure" ]]; then
  fail "test failed: $term_failure"
  exit 1
fi
ok "test passed: a TERM to the script while a report write is blocked runs its trap at once, and the trap leaves no writer behind"
term_case reenter
if [[ -n "$term_failure" ]]; then
  fail "test failed (second signal inside report_write_stop): $term_failure"
  exit 1
fi
ok "test passed: a second signal landing inside report_write_stop still ends the writer"
fi
# Every script that reports ends a report write in flight from its EXIT trap
# (doctor and private-backup from their INT / TERM traps too), the call the
# TERM cases above hold to its effect (#378 review).
for script in doctor preflight validate-policy install-packages private-backup; do
  for sig in EXIT INT TERM; do
    case "$script:$sig" in
      doctor:* | private-backup:* | *:EXIT) ;;
      *) continue ;;
    esac
    if ! grep -Eq "^[[:space:]]*trap .*report_write_stop.* $sig\$" "$SCRIPT_DIR/$script.sh"; then
      fail "test failed: $script.sh must call report_write_stop from its $sig trap"
      exit 1
    fi
  done
done
ok "test passed: the reporting scripts end a report write in flight from their traps"

# node_without_corepack (#500): succeeds with the major only for one
# `vMAJOR[.rest]` word whose major is 25 or more (read in base 10); a node
# that is missing, fails or prints anything else gives no answer. PATH holds
# only the fake node's directory (the function runs nothing else).
nwc_bin="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-policy-nwc.XXXXXX")"
tmp_roots+=("$nwc_bin")
nwc_case() {
  local label="$1" body="$2" expected="$3" got rc=0
  if [[ -n "$body" ]]; then
    printf '#!/bin/sh\n%s\n' "$body" > "$nwc_bin/node"
    chmod +x "$nwc_bin/node"
  else
    rm -f "$nwc_bin/node"
  fi
  got="$(PATH="$nwc_bin" node_without_corepack)" || rc=$?
  if [[ "$expected" == fail && "$rc" -ne 0 && -z "$got" ]] \
    || [[ "$expected" != fail && "$rc" -eq 0 && "$got" == "$expected" ]]; then
    ok "test passed: node_without_corepack $label"
  else
    fail "test failed: node_without_corepack $label: expected $expected, got rc=$rc '$got'"
    exit 1
  fi
}
nwc_case "Node 26 -> 26" "echo v26.13.0" 26
nwc_case "Node 25 (major only) -> 25" "echo v25" 25
nwc_case "a leading zero is base 10 -> 25" "echo v025.1.0" 25
nwc_case "a pre-release Node 27 -> 27" "echo v27.0.0-alpha.0" 27
nwc_case "Node 24 still bundles corepack -> fail" "echo v24.22.1" fail
nwc_case "no leading v -> fail" "echo 26.13.0" fail
nwc_case "a second line -> fail" "printf 'v26.13.0\nv24.22.1\n'" fail
nwc_case "a second word -> fail" "echo v26.13.0 x" fail
nwc_case "empty output -> fail" ":" fail
nwc_case "node fails -> fail" "echo v26.13.0; exit 1" fail
nwc_case "no node on PATH -> fail" "" fail

fi # end of part 2

# A case belongs inside a part: what is here runs in every part.
ok "policy tests passed${TEST_POLICY_PART:+ (part $TEST_POLICY_PART of $policy_parts)}"
policy_done=1
