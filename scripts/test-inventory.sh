#!/usr/bin/env bash
set -euo pipefail

# Inventory regressions (#205/#209/#213), reached by test-install-packages.sh.
# Only fake managers are on PATH and HOME is an empty fixture dir. Installs and
# attempted toolchain downloads become fixture markers; no real manager or user
# configuration is consulted.
# installer 本体の経路 (track-only / manager 不在 / install 失敗。#333) も末尾で通す。
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

fixture="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-inventory-test.XXXXXX")"
# The #576 case takes search permission away from a dir; give it back first
# so an interrupted run still removes the whole fixture.
on_suite_exit 'chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"'
mkdir -p "$fixture/bin" "$fixture/repo/scripts" "$fixture/repo/.chezmoidata" \
  "$fixture/gobin" "$fixture/gopath/bin" "$fixture/caller" "$fixture/home"
cp "$SCRIPT_DIR/lib-policy.sh" "$SCRIPT_DIR/install-packages.sh" "$fixture/repo/scripts/"
cp "$PROFILES_FILE" "$fixture/repo/.chezmoidata/profiles.yaml"
cat > "$fixture/repo/.chezmoidata/packages.yaml" <<'YAML'
packages:
  - {name: fixture-formula, source: brew_formula}
  - {name: fixture-cask, source: brew_cask}
  - {name: fixture-npm, source: npm_global}
  - {name: fixture-go, source: go_install, pkg: example.invalid/fixture/cli}
  - {name: fixture-mas, source: mas, pkg: "10101010"}
YAML
cat > "$fixture/caller/go.mod" <<'MOD'
module example.invalid/caller

go 99.0.0
toolchain go99.0.0
MOD
cat > "$fixture/caller/go.work" <<'WORK'
go 99.0.0
toolchain go99.0.0
use .
WORK
printf '#!/bin/sh\nexit 0\n' > "$fixture/gobin/fixture-go"
chmod +x "$fixture/gobin/fixture-go"

write_fake_chezmoi "$fixture/bin" '{"profile":"personal"}' 0
for manager in brew npm mas; do
  cat > "$fixture/bin/$manager" <<'FAKE'
#!/bin/sh
# A manager that reads its stdin to the end (#329) must find no catalog rows
# there (INVENTORY_TEST_READ_STDIN; the test's own stdin is /dev/null).
[ -z "${INVENTORY_TEST_READ_STDIN:-}" ] || cat > /dev/null
manager="${0##*/}"
if [ "$1" = install ]; then
  printf '%s %s\n' "$manager" "$*" >> "$INVENTORY_TEST_ROOT/installs"
  # INVENTORY_TEST_INSTALL_FAIL で名指しした manager の install は、記録してから失敗する (#333)。
  [ "${INVENTORY_TEST_INSTALL_FAIL:-}" != "$manager" ] || exit 1
  exit 0
fi
# An npm that waits without end, as for a ~/.gitconfig that is a pipe (#787).
[ "${INVENTORY_TEST_STATE:-present}:$manager:$1" != npm-waits:npm:ls ] || exec /bin/sleep 60
if [ "${INVENTORY_TEST_STATE:-present}" = fail ]; then
  # A partially printed inventory with a failure is still unknown.
  if [ "$manager" = npm ]; then
    case "$1" in
      root) printf '%s/npm-root\n' "$INVENTORY_TEST_ROOT" ;;
      *) printf '{"dependencies":{"partial-entry":{}}}\n' ;;
    esac
    printf 'FIXTURE_NPM_PRIVATE_DIAGNOSTIC\n' >&2
    exit 42
  fi
  exit 1
fi
case "${INVENTORY_TEST_STATE:-present}:$manager:$*" in
  partial:brew:list\ --formula*) exit 1 ;;
  partial:brew:leaves) printf 'fixture-formula\nfixture-stray\n'; exit 0 ;;
  formula-only:brew:list\ --cask*) exit 0 ;;
  # brew gives a formula of a tap its full name here, its bare one in list.
  tapped:brew:list\ --formula*) printf 'fixture-formula\nfixture-tapped\n'; exit 0 ;;
  tapped:brew:leaves) printf 'example/tap/fixture-tapped\nfixture-formula\n'; exit 0 ;;
esac
case "$manager:$*" in
  npm:root*) printf '%b\n' "${INVENTORY_TEST_NPM_ROOT-$INVENTORY_TEST_ROOT/npm-root}"; exit 0 ;;
  npm:ls*)
    case "${INVENTORY_TEST_STATE:-present}" in
      malformed) printf 'invalid-json\n' ;;
      wrong-shape) printf '{"dependencies":[]}\n' ;;
      empty|partial|formula-only) printf '{}\n' ;;
      *) printf '{"dependencies":{"fixture-npm":{}}}\n' ;;
    esac
    exit 0 ;;
esac
[ "${INVENTORY_TEST_STATE:-present}" = empty ] && exit 0
case "$manager:$*" in
  brew:list\ --formula*) printf 'fixture-formula\n' ;;
  brew:leaves) printf 'fixture-formula\n' ;;
  brew:list\ --cask*) printf 'fixture-cask\n' ;;
  mas:list) printf '10101010 Fixture App (1.0)\n' ;;
  *) exit 97 ;;
esac
FAKE
  chmod +x "$fixture/bin/$manager"
done
cat > "$fixture/bin/go" <<'FAKE'
#!/bin/sh
# A manager that reads its stdin to the end (#329) must find no catalog rows
# there (INVENTORY_TEST_READ_STDIN; the test's own stdin is /dev/null).
[ -z "${INVENTORY_TEST_READ_STDIN:-}" ] || cat > /dev/null
if [ "$1" = install ]; then
  printf 'go %s\n' "$*" >> "$INVENTORY_TEST_ROOT/installs"
  exit 0
fi
[ "$1" = env ] || exit 97
if [ "${GOTOOLCHAIN:-}" != local ] || [ "${GO111MODULE:-}" != off ] || [ "${GOWORK:-}" != off ]; then
  : > "$INVENTORY_TEST_ROOT/toolchain-download-attempt"
  exit 98
fi
[ "${INVENTORY_TEST_STATE:-present}" = fail ] && exit 1
case "$2:${INVENTORY_TEST_GO_STATE:-gobin}" in
  GOBIN:failure) exit 1 ;;
  GOBIN:gobin) printf '%s/gobin\n' "$INVENTORY_TEST_ROOT" ;;
  GOBIN:relative) printf 'relative/bin\n' ;;
  GOBIN:locked) printf '%s/locked/gobin\n' "$INVENTORY_TEST_ROOT" ;;
  GOBIN:*) printf '\n' ;;
  GOPATH:gopath-failure) exit 1 ;;
  GOPATH:empty-gopath) printf '\n' ;;
  GOPATH:relative-gopath) printf 'relative\n' ;;
  GOPATH:*) printf '%s/gopath:%s/other-gopath\n' "$INVENTORY_TEST_ROOT" "$INVENTORY_TEST_ROOT" ;;
  *) exit 97 ;;
esac
FAKE
chmod +x "$fixture/bin/go"
for tool in bash sh dirname cat grep find basename awk mktemp rm yq; do
  ln -s "$(command -v "$tool")" "$fixture/bin/$tool"
done

run_fixture() {
  (
    cd "$fixture/caller"
    env PATH="$fixture/bin" HOME="$fixture/home" INVENTORY_TEST_ROOT="$fixture" \
      GOTOOLCHAIN=go99.0.0 GO111MODULE=on GOWORK="$fixture/caller/go.work" "$@"
  )
}
probe_go() {
  run_fixture bash -c 'source "$1"; go_bin_dir' _ "$fixture/repo/scripts/lib-policy.sh"
}
# expect_ok LABEL CMD...: run CMD through run_fixture into $output (stderr
# included). A step that must succeed and exits non-zero prints that output
# and fails naming LABEL and the exit code, instead of ending the suite
# without a word under set -e. Env prefixes reach run_fixture
# (INVENTORY_TEST_STATE=empty expect_ok ...), and so does a redirect.
expect_ok() {
  local label="$1" rc=0
  shift
  output="$(run_fixture "$@" 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    printf '%s\n' "$output" >&2
    fail "$label: exited $rc, expected 0"
    exit 1
  fi
}
installer="$fixture/repo/scripts/install-packages.sh"

if [[ "$(probe_go)" != "$fixture/gobin" ]] || [[ -e "$fixture/toolchain-download-attempt" ]]; then
  fail "Go inventory must ignore caller toolchain requests without downloading"
  exit 1
fi
ok "Go probe suppresses toolchain/module/workspace selection from the caller"
if [[ "$(INVENTORY_TEST_GO_STATE=gopath probe_go)" != "$fixture/gopath/bin" ]]; then
  fail "empty GOBIN must use the first valid GOPATH entry"
  exit 1
fi
for state in failure gopath-failure empty-gopath relative relative-gopath; do
  if result="$(INVENTORY_TEST_GO_STATE="$state" probe_go)" || [[ -n "$result" ]]; then
    fail "Go probe must fail without a guessed path: $state"
    exit 1
  fi
done
ok "failed or invalid Go env never falls back to /bin"

: > "$fixture/installs"
expect_ok "installer --apply with fixture-go in GOBIN" "$installer" --apply
if ! grep -Fq 'already installed: fixture-go' <<< "$output" || [[ -s "$fixture/installs" ]]; then
  fail "GOBIN executable outside PATH must be skipped without reinstalling"
  printf '%s\n' "$output" >&2
  exit 1
fi
ok "installed Go executable outside PATH is not reinstalled"

# #724: a symlink in the Go bin dir to an executable file counts as installed,
# so --apply never replaces a version put there by hand. A link whose target
# is missing is not counted (go install is called for it when it may install).
mv "$fixture/gobin/fixture-go" "$fixture/linked-fixture-go"
ln -s "$fixture/linked-fixture-go" "$fixture/gobin/fixture-go"
: > "$fixture/installs"
expect_ok "installer --apply with fixture-go linked into GOBIN" "$installer" --apply
if ! grep -Fq 'already installed: fixture-go' <<< "$output" || [[ -s "$fixture/installs" ]] \
  || [[ ! -L "$fixture/gobin/fixture-go" ]]; then
  printf '%s\n' "$output" >&2
  fail "a GOBIN symlink to an executable file must count as installed and be left as it is"
  exit 1
fi
rm "$fixture/gobin/fixture-go"
ln -s "$fixture/missing-fixture-go" "$fixture/gobin/fixture-go"
: > "$fixture/installs"
expect_ok "installer --apply with a dangling fixture-go link in GOBIN" "$installer" --apply
if ! grep -Fxq 'go install example.invalid/fixture/cli@latest' "$fixture/installs" \
  || grep -Fq 'already installed: fixture-go' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "a dangling GOBIN symlink must not count as installed"
  exit 1
fi
rm "$fixture/gobin/fixture-go"
mv "$fixture/linked-fixture-go" "$fixture/gobin/fixture-go"
: > "$fixture/installs"
ok "a GOBIN symlink to an executable counts as installed; a dangling one does not"

# #724 review: find -L can list a path as a regular file that bash's test
# then cannot stat (a link chain past the resolution limit, which differs
# between find and the shell). Such a name is not dropped as "not
# installed": the Go inventory is unknown and nothing is planned. A fake
# find stands in for that (it lists a path that is not there).
mv "$fixture/bin/find" "$fixture/bin/real-find"
printf '#!/bin/sh\nfor last; do :; done\nprintf "%%s\\n" "$INVENTORY_TEST_ROOT/gobin/fixture-go-unseen"\nexit 0\n' > "$fixture/bin/find"
chmod +x "$fixture/bin/find"
: > "$fixture/installs"
if output="$(run_fixture "$installer" --apply 2>&1)" || [[ -s "$fixture/installs" ]] \
  || ! grep -Fq 'go_install inventory unavailable' <<< "$output"; then
  rm -f "$fixture/bin/find"
  mv "$fixture/bin/real-find" "$fixture/bin/find"
  printf '%s\n' "$output" >&2
  fail "a path find lists as a regular file that cannot be checked must leave the Go inventory unknown"
  exit 1
fi
rm -f "$fixture/bin/find"
mv "$fixture/bin/real-find" "$fixture/bin/find"
: > "$fixture/installs"
ok "a path find lists that bash cannot check leaves the Go inventory unknown; nothing is installed"
# INVENTORY_RUNNER is doctor's own (#767): one from the environment (`true`
# would make every brew entry read as absent) is never run.
INVENTORY_RUNNER=true expect_ok "installer --apply with INVENTORY_RUNNER in the environment" "$installer" --apply
if ! grep -Fq 'already installed: fixture-formula' <<< "$output" || [[ -s "$fixture/installs" ]]; then
  printf '%s\n' "$output" >&2
  fail "INVENTORY_RUNNER from the environment must not replace the inventory probes"
  exit 1
fi
cp "$fixture/gobin/fixture-go" "$fixture/gopath/bin/fixture-go"
INVENTORY_TEST_GO_STATE=gopath expect_ok "installer --apply with fixture-go in GOPATH/bin" "$installer" --apply
if ! grep -Fq 'already installed: fixture-go' <<< "$output" || [[ -s "$fixture/installs" ]]; then
  fail "GOPATH executable outside PATH must also be skipped"
  exit 1
fi
mv "$fixture/gobin" "$fixture/saved-gobin"
: > "$fixture/gobin"
if output="$(run_fixture "$installer" --apply 2>&1)" || [[ -s "$fixture/installs" ]] \
  || ! grep -Fq 'go_install inventory unavailable' <<< "$output"; then
  fail "an uninspectable Go bin location must not trigger installation"
  exit 1
fi
rm "$fixture/gobin"
mv "$fixture/saved-gobin" "$fixture/gobin"
ok "GOPATH presence and uninspectable Go bin locations are handled safely"

# #576: a Go bin dir under a parent without search permission looks absent
# ([[ -e ]] is false there too), and was read as an empty inventory, so the
# installer planned and ran `go install`. It is unknown: nothing is planned
# or installed. The control reads the same dir with the parent searchable.
# Skipped where permissions do not bind (root).
mkdir -p "$fixture/locked/gobin"
cp "$fixture/gobin/fixture-go" "$fixture/locked/gobin/fixture-go"
: > "$fixture/installs"
INVENTORY_TEST_GO_STATE=locked expect_ok "installer --apply with fixture-go under a searchable parent" "$installer" --apply
if ! grep -Fq 'already installed: fixture-go' <<< "$output" || [[ -s "$fixture/installs" ]]; then
  printf '%s\n' "$output" >&2
  fail "control: a Go bin dir under a searchable parent must be read"
  exit 1
fi
chmod 600 "$fixture/locked"
if [[ -e "$fixture/locked/gobin" ]]; then
  chmod 700 "$fixture/locked"
  warn "a directory without search permission is still searchable here (root?); the unsearchable Go bin case is skipped"
else
  for mode in dry-run apply; do
    args=("$installer")
    [[ "$mode" = apply ]] && args+=(--apply)
    if output="$(INVENTORY_TEST_GO_STATE=locked run_fixture "${args[@]}" 2>&1)" || [[ -s "$fixture/installs" ]] \
      || ! grep -Fq 'go_install inventory unavailable' <<< "$output" \
      || grep -Fq 'install: fixture-go' <<< "$output"; then
      chmod 700 "$fixture/locked"
      printf '%s\n' "$output" >&2
      fail "a Go bin dir under a parent without search permission must be unknown, never an empty inventory ($mode)"
      exit 1
    fi
  done
  chmod 700 "$fixture/locked"
  ok "a Go bin dir under a parent without search permission is unknown: no install is planned or run"
fi

# #305: a copy only on PATH (e.g. in a toolchain dir that used to be GOBIN)
# is not "installed": the Go bin dir is, so the installer puts it there.
mv "$fixture/gobin/fixture-go" "$fixture/saved-fixture-go"
printf '#!/bin/sh\nexit 0\n' > "$fixture/bin/fixture-go"
chmod +x "$fixture/bin/fixture-go"
: > "$fixture/installs"
expect_ok "installer --apply with fixture-go only on PATH" "$installer" --apply
if ! grep -Fxq 'go install example.invalid/fixture/cli@latest' "$fixture/installs" \
  || grep -Fq 'already installed: fixture-go' <<< "$output"; then
  fail "a Go executable only on PATH (outside the Go bin dir) must be installed into the Go bin dir"
  printf '%s\n' "$output" >&2
  exit 1
fi
rm "$fixture/bin/fixture-go"
mv "$fixture/saved-fixture-go" "$fixture/gobin/fixture-go"
: > "$fixture/installs"
ok "a Go executable only on PATH (outside the Go bin dir) is installed into the Go bin dir"

for mode in dry-run apply; do
  args=("$installer")
  [[ "$mode" = apply ]] && args+=(--apply)
  if output="$(INVENTORY_TEST_STATE=fail run_fixture "${args[@]}" 2>&1)"; then
    fail "inventory errors must fail the installer ($mode)"
    exit 1
  else
    inventory_exit=$?
  fi
  if [[ "$inventory_exit" -ne 1 ]] || ! grep -Fq 'query failed (exit 42)' <<< "$output" \
    || ! grep -Fq "run 'npm ls -g --depth=0' manually" <<< "$output" \
    || grep -Fq 'FIXTURE_NPM_PRIVATE_DIAGNOSTIC' <<< "$output"; then
    fail "npm failure must report its exit code and fixed hint without raw diagnostics ($mode)"
    exit 1
  fi
  if [[ -s "$fixture/installs" ]] || ! grep -Fq '0 skipped, 5 failed' <<< "$output" \
    || grep -Fq 'would install:' <<< "$output"; then
    fail "unknown inventory must never plan or perform installs ($mode)"
    printf '%s\n' "$output" >&2
    exit 1
  fi
done
ok "failed inventories prevent dry-run plans and --apply installs for all sources"
for state in malformed wrong-shape; do
  if output="$(INVENTORY_TEST_STATE="$state" run_fixture "$installer" --apply 2>&1)" \
    || [[ -s "$fixture/installs" ]] || ! grep -Fq 'npm_global inventory unavailable' <<< "$output"; then
    fail "invalid npm inventory must not trigger an install ($state)"
    exit 1
  fi
done
ok "npm parse and shape errors remain unknown"

INVENTORY_TEST_STATE=fail expect_ok "catalog drift with failed inventories" bash -c \
  'set -euo pipefail; source "$1"; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh"
for source in brew_formula brew_leaves brew_cask npm_global go_install mas; do
  if ! grep -Fq "catalog inventory INCOMPLETE: $source" <<< "$output"; then
    fail "drift must disclose the failed $source inventory"
    exit 1
  fi
done
if grep -Eq 'no catalog drift|not installed:|undeclared:' <<< "$output"; then
  fail "failed inventory must not become a clean or absent/sprawl report"
  exit 1
fi
if ! grep -Fq '(global root: unknown)' <<< "$output"; then
  fail "what npm printed before it failed must not be shown as its global root"
  exit 1
fi
ok "catalog drift stays exit 0 and reports INCOMPLETE for failed sources"
INVENTORY_TEST_STATE=partial expect_ok "catalog drift with one failed probe" bash -c \
  'set -euo pipefail; source "$1"; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh"
if ! grep -Fq 'catalog inventory INCOMPLETE: brew_formula' <<< "$output" \
  || ! grep -Fq 'not installed: fixture-npm' <<< "$output" \
  || ! grep -Fq 'undeclared: fixture-stray (brew_formula leaf not in catalog)' <<< "$output" \
  || grep -Eq 'not installed: fixture-formula|undeclared: fixture-formula|no catalog drift' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "a failed source must not suppress successful sources or become clean"
  exit 1
fi
ok "catalog drift continues inspecting successful sources after a probe failure"
INVENTORY_TEST_STATE=npm-waits expect_ok "catalog drift with an npm that waits" bash -c \
  'set -euo pipefail; source "$1"; npm_deadline_seconds=1; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh"
if ! grep -Fq 'npm global inventory query did not end within 1s and was ended' <<< "$output" \
  || ! grep -Fq 'catalog inventory INCOMPLETE: npm_global' <<< "$output" \
  || grep -Eq 'not installed: fixture-npm|no catalog drift' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "an npm that waits must be ended, and its packages not be called missing"
  exit 1
fi
ok "an npm that waits is ended at the deadline, and its inventory is INCOMPLETE"
expect_ok "catalog drift without the perl of the deadline" bash -c \
  'set -euo pipefail; source "$1"; deadline_perl=/no-perl-787; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh"
if ! grep -Fq 'npm was not asked for its global inventory: /no-perl-787, which ends an npm that waits without end, is not there' <<< "$output" \
  || ! grep -Fq 'catalog inventory INCOMPLETE: npm_global' <<< "$output" \
  || grep -Eq "npm ls -g|not installed: fixture-npm|no catalog drift" <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "without perl npm must not be asked, and no step may be shown that waits as it would"
  exit 1
fi
ok "without the perl of the deadline npm is not asked, and its inventory is INCOMPLETE"
# npm root -g: one absolute path is the root, also with a blank in it. What
# else a successful call prints is no path to show (Codex review, PR #780).
for npm_root_case in '/x y/lib/node_modules:/x y/lib/node_modules' ':unknown' '  :unknown' 'npm says hello:unknown' \
  'lib/node_modules:unknown' '/x/lib\nnpm says hello:unknown' 'npm says hello\n/x/lib:unknown'; do
  INVENTORY_TEST_NPM_ROOT="${npm_root_case%%:*}" expect_ok "catalog drift with npm root -g printing '${npm_root_case%%:*}'" bash -c \
    'set -euo pipefail; source "$1"; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh"
  if ! grep -Fq "(global root: ${npm_root_case#*:})" <<< "$output"; then
    printf '%s\n' "$output" >&2
    fail "npm root -g printing '${npm_root_case%%:*}' must be shown as '${npm_root_case#*:}'"
    exit 1
  fi
done
ok "only one absolute path is shown as npm's global root"
# #329: the inventories and declared sets live in variables, so a run creates
# no temp file an interrupt (Ctrl-C while brew / npm answer) could leave
# behind. A normal run used to clean its files up, so the fixture's mktemp
# is swapped for one that leaves a marker and fails, and TMPDIR (an empty
# fixture dir) must stay empty; the drift report must still see every
# source.
mkdir "$fixture/tmpdir"
rm "$fixture/bin/mktemp"
printf '#!/bin/sh\n: > "$INVENTORY_TEST_ROOT/mktemp-called"\nexit 1\n' > "$fixture/bin/mktemp"
chmod +x "$fixture/bin/mktemp"
output="$(TMPDIR="$fixture/tmpdir" run_fixture bash -c \
  'set -euo pipefail; source "$1"; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh" 2>&1)" || true
rm "$fixture/bin/mktemp"
ln -s "$(command -v mktemp)" "$fixture/bin/mktemp"
for drift_name in fixture-formula:brew_formula fixture-cask:brew_cask fixture-npm:npm_global fixture-go:go_install fixture-mas:mas; do
  if ! grep -Fxq "[ok] installed: ${drift_name%%:*} (${drift_name#*:})" <<< "$output"; then
    printf '%s\n' "$output" >&2
    fail "catalog drift must report ${drift_name%%:*} installed from the fixture inventories"
    exit 1
  fi
done
if ! grep -Fxq '[ok] no catalog drift' <<< "$output" || [[ -e "$fixture/mktemp-called" ]] \
  || [[ -n "$(ls -A "$fixture/tmpdir")" ]]; then
  printf '%s\n' "$output" >&2
  ls -A "$fixture/tmpdir" >&2
  fail "catalog drift must not call mktemp, must leave TMPDIR empty and report no drift for a matching inventory"
  exit 1
fi
ok "catalog drift writes no temp file (inventories held in variables)"

# #837: a formula of a tap is declared track_only under the full name that
# brew leaves prints. It is then neither undeclared nor "not installed";
# without the entry the same inventory reads as undeclared.
INVENTORY_TEST_STATE=tapped expect_ok "catalog drift with an undeclared formula of a tap" bash -c \
  'set -euo pipefail; source "$1"; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh"
if ! grep -Fxq '[warn] undeclared: example/tap/fixture-tapped (brew_formula leaf not in catalog)' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "fixture: a formula of a tap outside the catalog must read as undeclared"
  exit 1
fi
cp "$fixture/repo/.chezmoidata/packages.yaml" "$fixture/packages-837"
cat >> "$fixture/repo/.chezmoidata/packages.yaml" <<'YAML'
  - {name: fixture-tapped, source: brew_formula, pkg: "example/tap/fixture-tapped", track_only: true}
YAML
INVENTORY_TEST_STATE=tapped expect_ok "catalog drift with a declared formula of a tap" bash -c \
  'set -euo pipefail; source "$1"; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh"
cp "$fixture/packages-837" "$fixture/repo/.chezmoidata/packages.yaml"
if ! grep -Fxq '[info] - track-only, not present: fixture-tapped (brew_formula)' <<< "$output" \
  || ! grep -Fxq '[ok] no catalog drift' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "a formula of a tap declared track_only under its full name must be no drift"
  exit 1
fi
ok "a formula of a tap is declared track_only under its full name"
# The repo's own catalog writes its formulae of a tap so, terraform among them.
tap_rows="$(bash -c 'source "$1"; catalog_packages' _ "$SCRIPT_DIR/lib-policy.sh" \
  | awk -F'|' '$2 == "brew_formula" && $3 ~ /\//')"
if ! grep -Fxq 'terraform|brew_formula|hashicorp/tap/terraform||true' <<< "$tap_rows" \
  || grep -Evq '^[^|]+\|brew_formula\|[^|/]+/[^|/]+/[^|/]+\|[^|]*\|true$' <<< "$tap_rows"; then
  printf '%s\n' "$tap_rows" >&2
  fail "the catalog must declare terraform, and every formula of a tap, track_only under the full name"
  exit 1
fi
ok "the catalog declares terraform, and every formula of a tap, track_only under the full name"

rm "$fixture/gobin/fixture-go"
INVENTORY_TEST_STATE=empty expect_ok "installer dry-run with empty inventories" "$installer"
if ! grep -Fq '5 would be installed' <<< "$output" || [[ -s "$fixture/installs" ]]; then
  fail "successful empty inventories must plan installs without side effects"
  exit 1
fi
INVENTORY_TEST_STATE=empty expect_ok "installer --apply with empty inventories" "$installer" --apply
if ! grep -Fq '5 installed, 0 skipped, 0 failed' <<< "$output" \
  || [[ "$(awk 'END { print NR }' "$fixture/installs")" != 5 ]]; then
  fail "successful empty inventories must reach all five fake installers"
  exit 1
fi
ok "confirmed absence still permits installation (fake managers only)"
# #329: the catalog rows are not the probes' and installers' stdin. With
# fakes that read their stdin to the end on every call, all five entries are
# still probed and installed; before, the first call swallowed the remaining
# rows and the run closed as "1 installed, 0 skipped, 0 failed".
: > "$fixture/installs"
INVENTORY_TEST_STATE=empty INVENTORY_TEST_READ_STDIN=1 expect_ok "installer --apply with managers that read stdin" \
  "$installer" --apply </dev/null
if ! grep -Fq '5 installed, 0 skipped, 0 failed' <<< "$output" \
  || [[ "$(awk 'END { print NR }' "$fixture/installs")" != 5 ]]; then
  printf '%s\n' "$output" >&2
  fail "a probe or installer that reads its stdin must not swallow the remaining catalog rows"
  exit 1
fi
ok "catalog rows reach every entry even when the managers read their stdin"

# #333: docs が約束する installer の契約を、installer 本体の経路で固定する:
# track-only / manual の entry は inventory のみで install しない、manager が PATH に
# 無い source は warn して skip (exit 0)、install の失敗は計上・報告して run を exit 1
# にする (他の entry は install される)。ここから先の fixture catalog は track-only の
# 2 entry を足した 7 entry。npm は最初の run の間だけ fixture の PATH から外す。
cat >> "$fixture/repo/.chezmoidata/packages.yaml" <<'YAML'
  - {name: fixture-tracked, source: brew_formula, track_only: true}
  - {name: fixture-manual, source: manual}
YAML
mv "$fixture/bin/npm" "$fixture/saved-npm"
: > "$fixture/installs"
if ! output="$(INVENTORY_TEST_STATE=empty run_fixture "$installer" --apply 2>&1)" \
  || ! grep -Fxq '[info] - skip fixture-tracked: track-only (brew_formula)' <<< "$output" \
  || ! grep -Fxq '[info] - skip fixture-manual: track-only (manual)' <<< "$output" \
  || ! grep -Fxq '[warn] skip fixture-npm: manager for npm_global not on PATH (runtime not ready?)' <<< "$output" \
  || ! grep -Fxq '[ok] done: 4 installed, 3 skipped, 0 failed' <<< "$output" \
  || grep -Eq 'fixture-tracked|fixture-manual|^npm ' "$fixture/installs" \
  || [[ "$(awk 'END { print NR }' "$fixture/installs")" != 4 ]]; then
  printf '%s\n' "$output" >&2
  fail "track-only / manual entries and a source without its manager must be skipped (exit 0) while the rest install"
  exit 1
fi
mv "$fixture/saved-npm" "$fixture/bin/npm"
ok "track-only / manual entries and a manager-less source are skipped, never installed"
: > "$fixture/installs"
if output="$(INVENTORY_TEST_STATE=empty INVENTORY_TEST_INSTALL_FAIL=mas run_fixture "$installer" --apply 2>&1)"; then
  fail "a failed install must fail the installer"
  exit 1
else
  install_exit=$?
fi
if [[ "$install_exit" -ne 1 ]] || ! grep -Fxq '[warn] install failed: fixture-mas (mas)' <<< "$output" \
  || ! grep -Fxq '[ok] done: 4 installed, 2 skipped, 1 failed' <<< "$output" \
  || [[ "$(awk 'END { print NR }' "$fixture/installs")" != 5 ]]; then
  printf '%s\n' "$output" >&2
  fail "a failed install must be counted, reported and exit 1 while the other entries still install"
  exit 1
fi
ok "a failed install is reported, counted and fails the run after the other entries install"

# #577: validate-policy refuses a track_only that is not true or false, but the
# installer read every other value as "not track-only" and installed the
# entry. A mistyped value in an uncommitted edit (tru) is now refused there
# too: neither planned nor installed, counted as failed (exit 1), while the
# other entries still install.
cat >> "$fixture/repo/.chezmoidata/packages.yaml" <<'YAML'
  - {name: fixture-typo, source: brew_formula, track_only: tru}
YAML
for mode in dry-run apply; do
  args=("$installer")
  [[ "$mode" = apply ]] && args+=(--apply)
  : > "$fixture/installs"
  if output="$(INVENTORY_TEST_STATE=empty run_fixture "${args[@]}" 2>&1)"; then
    typo_exit=0
  else
    typo_exit=$?
  fi
  if [[ "$typo_exit" -ne 1 ]] \
    || ! grep -Fxq "[warn] skip fixture-typo: track_only must be true or false, not 'tru'; refusing to install (run validate-policy)" <<< "$output" \
    || grep -Fq 'install: fixture-typo' <<< "$output" || grep -Fq 'fixture-typo' "$fixture/installs"; then
    printf '%s\n' "$output" >&2
    fail "an entry whose track_only is not true or false must be refused, never planned or installed ($mode)"
    exit 1
  fi
done
if ! grep -Fxq '[ok] done: 5 installed, 2 skipped, 1 failed' <<< "$output" \
  || [[ "$(awk 'END { print NR }' "$fixture/installs")" != 5 ]]; then
  printf '%s\n' "$output" >&2
  fail "the other entries must still install next to a refused track_only"
  exit 1
fi
ok "an entry with a mistyped track_only is refused (exit 1) and never planned or installed; the others install"

# #724: an explicit empty string or null in track_only was read as "not
# track-only" (the yq default covers only an absent key), so validate-policy
# accepted it and the installer installed the entry. Both are refused now,
# like the typo above; an absent track_only still means false.
cat >> "$fixture/repo/.chezmoidata/packages.yaml" <<'YAML'
  - {name: fixture-empty-track, source: brew_formula, track_only: ""}
  - {name: fixture-null-track, source: brew_formula, track_only: null}
  - {track_only: ""}
YAML
for mode in dry-run apply; do
  args=("$installer")
  [[ "$mode" = apply ]] && args+=(--apply)
  : > "$fixture/installs"
  if output="$(INVENTORY_TEST_STATE=empty run_fixture "${args[@]}" 2>&1)"; then
    empty_exit=0
  else
    empty_exit=$?
  fi
  if [[ "$empty_exit" -ne 1 ]] \
    || ! grep -Fxq "[warn] skip fixture-empty-track: track_only must be true or false, not ''; refusing to install (run validate-policy)" <<< "$output" \
    || ! grep -Fxq "[warn] skip fixture-null-track: track_only must be true or false, not 'null'; refusing to install (run validate-policy)" <<< "$output" \
    || ! grep -Fxq "[warn] skip (no name): track_only must be true or false, not ''; refusing to install (run validate-policy)" <<< "$output" \
    || grep -Fq 'install: fixture-empty-track' <<< "$output" || grep -Fq 'install: fixture-null-track' <<< "$output" \
    || grep -Fq 'fixture-empty-track' "$fixture/installs" || grep -Fq 'fixture-null-track' "$fixture/installs"; then
    printf '%s\n' "$output" >&2
    fail "an entry whose track_only is an empty string or null must be refused, never planned or installed ($mode)"
    exit 1
  fi
done
if ! grep -Fxq '[ok] done: 5 installed, 2 skipped, 4 failed' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "the other entries must still install next to the refused empty and null track_only"
  exit 1
fi
ok "an entry with an empty or null track_only is refused (exit 1) and never planned or installed"

# #837: track_only written trackonly read as absent, so the entry was one to
# install. A key the catalog does not take refuses its entry, like a mistyped
# value, also when a | and a newline in a value would end its row before the
# mark (the row then read as an entry to install).
cp "$fixture/repo/.chezmoidata/packages.yaml" "$fixture/packages-before-837"
cat >> "$fixture/repo/.chezmoidata/packages.yaml" <<'YAML'
  - {name: fixture-unknown-key, source: brew_formula, trackonly: true}
  - {name: fixture-split-row, source: brew_formula, bin: "fixture-split-row|false\n", trackonly: true}
  - {name: fixture-split-value, source: brew_formula, bin: "fixture-split-value|false\n"}
  - {pkg: fixture-unnamed, trackonly: true}
  - {name: fixture-unlisted, source: brew_formula, pkg: [fixture-unlisted]}
YAML
for mode in dry-run apply; do
  args=("$installer")
  [[ "$mode" = apply ]] && args+=(--apply)
  : > "$fixture/installs"
  key_exit=0
  output="$(INVENTORY_TEST_STATE=empty run_fixture "${args[@]}" 2>&1)" || key_exit=$?
  if [[ "$key_exit" -ne 1 ]] \
    || ! grep -Fxq "[warn] skip fixture-unknown-key: the catalog entry has a key other than name, source, pkg, bin and track_only; refusing to install (run validate-policy)" <<< "$output" \
    || ! grep -Fxq "[warn] skip fixture-split-row: the catalog entry has a key other than name, source, pkg, bin and track_only; refusing to install (run validate-policy)" <<< "$output" \
    || ! grep -Fxq "[warn] skip fixture-split-value: the catalog entry has a | or a control character in a value; refusing to install (run validate-policy)" <<< "$output" \
    || ! grep -Fxq "[warn] skip fixture-unlisted: the catalog entry has a value that is a list, a map or tagged !!null; refusing to install (run validate-policy)" <<< "$output" \
    || ! grep -Fxq "[warn] skip (no name): the catalog entry has a key other than name, source, pkg, bin and track_only; refusing to install (run validate-policy)" <<< "$output" \
    || grep -Eq 'install: fixture-(un|split)' <<< "$output" || grep -Eq 'fixture-(un|split)' "$fixture/installs"; then
    printf '%s\n' "$output" >&2
    fail "an entry with a key the catalog does not take must be refused, never planned or installed ($mode)"
    exit 1
  fi
done
if ! grep -Fxq '[ok] done: 5 installed, 2 skipped, 9 failed' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "the other entries must still install next to the refused unknown keys"
  exit 1
fi
ok "an entry with a key the catalog does not take is refused (exit 1) and never planned or installed; the others install"
# doctor's catalog drift does not judge such an entry: a track-only one would
# read as "not installed". Nothing else differs here, so that only the entries
# passed over keep the report from saying "no catalog drift". The first one
# is no undeclared formula either.
printf '%s\n' 'packages:' '  - {name: fixture-formula, source: brew_formula, trackonly: true}' \
  '  - {pkg: fixture-unnamed, trackonly: true}' '  - {track_only: ""}' \
  '  - {name: fixture-unlisted, source: brew_formula, pkg: [fixture-unlisted]}' > "$fixture/repo/.chezmoidata/packages.yaml"
INVENTORY_TEST_STATE=formula-only expect_ok "catalog drift with an unknown key in an entry" bash -c \
  'set -euo pipefail; source "$1"; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh"
cp "$fixture/packages-before-837" "$fixture/repo/.chezmoidata/packages.yaml"
if ! grep -Fxq '[warn] catalog entry fixture-formula cannot be used as written; not judged (run validate-policy)' <<< "$output" \
  || ! grep -Fxq '[warn] catalog entry fixture-unlisted cannot be used as written; not judged (run validate-policy)' <<< "$output" \
  || [[ "$(grep -Fxc '[warn] catalog entry (no name) cannot be used as written; not judged (run validate-policy)' <<< "$output")" -ne 2 ]] \
  || grep -Eq 'installed: |undeclared: |no catalog drift' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "catalog drift must warn and judge nothing of an entry with an unknown key"
  exit 1
fi
ok "catalog drift warns and judges nothing of an entry with an unknown key (exit 0)"
# A catalog without entries is none to refuse.
printf 'packages: []\n' > "$fixture/repo/.chezmoidata/packages.yaml"
expect_ok "installer with a catalog without entries" "$installer"
cp "$fixture/packages-before-837" "$fixture/repo/.chezmoidata/packages.yaml"
if ! grep -Fxq '[ok] dry-run: 0 would be installed, 0 skipped, 0 failed (pass --apply to perform)' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "a catalog without entries must install, skip and refuse nothing"
  exit 1
fi
ok "a catalog without entries installs and refuses nothing (exit 0)"

# #724 review: yq resolves a merge key (<<) differently by version and flag
# (whether the entry's own keys or the merged ones win), so a catalog that
# uses one anywhere cannot be trusted for track_only: every entry is refused
# (counted failed, never planned or installed), the one that sits on the
# anchor and has no merge key too.
cat >> "$fixture/repo/.chezmoidata/packages.yaml" <<'YAML'
  - &fixture-tracked-base {name: fixture-tracked-base, source: brew_formula, track_only: true}
  - {<<: *fixture-tracked-base, name: fixture-merge-tracked}
YAML
merge_entries="$(grep -c '^  - ' "$fixture/repo/.chezmoidata/packages.yaml")"
for mode in dry-run apply; do
  args=("$installer")
  [[ "$mode" = apply ]] && args+=(--apply)
  : > "$fixture/installs"
  if output="$(INVENTORY_TEST_STATE=empty run_fixture "${args[@]}" 2>&1)"; then
    merge_exit=0
  else
    merge_exit=$?
  fi
  if [[ "$merge_exit" -ne 1 ]] \
    || ! grep -Fxq "[warn] skip fixture-merge-tracked: the catalog uses YAML anchors, aliases or merge keys (<<); refusing to install (run validate-policy)" <<< "$output" \
    || ! grep -Fxq "[warn] skip fixture-formula: the catalog uses YAML anchors, aliases or merge keys (<<); refusing to install (run validate-policy)" <<< "$output" \
    || [[ "$(grep -c 'the catalog uses YAML anchors, aliases or merge keys' <<< "$output")" -ne "$merge_entries" ]] \
    || grep -Fq 'install: ' <<< "$output" || [[ -s "$fixture/installs" ]]; then
    printf 'exit %s, entries %s\n%s\n' "$merge_exit" "$merge_entries" "$output" >&2
    fail "a catalog with a merge key must refuse every entry, never planning or installing one ($mode)"
    exit 1
  fi
done
ok "a catalog with a merge key refuses every entry (exit 1); nothing is planned or installed"
# doctor's catalog drift reads the same rows: with the catalog refused it warns
# and judges no entry (a track-only one would read as "not installed").
INVENTORY_TEST_STATE=empty expect_ok "catalog drift with a merge key in the catalog" bash -c \
  'set -euo pipefail; source "$1"; report_catalog_drift' _ "$fixture/repo/scripts/lib-policy.sh"
if ! grep -Fq 'catalog uses YAML anchors, aliases or merge keys (<<); skipping drift (run validate-policy)' <<< "$output" \
  || grep -Eq 'not installed:|undeclared:|no catalog drift' <<< "$output"; then
  printf '%s\n' "$output" >&2
  fail "catalog drift must warn and judge no entry when the catalog uses a merge key"
  exit 1
fi
ok "catalog drift warns and judges no entry when the catalog uses a merge key (exit 0)"
suite_end
