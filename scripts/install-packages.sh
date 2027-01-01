#!/usr/bin/env bash
set -euo pipefail

# Catalog installer (#53 stage 2). Installs catalog entries
# (.chezmoidata/packages.yaml) that are declared installable and not yet
# present, gated by the host profile's install capabilities (installPackages
# / installGuiApps, resolved fail-closed from the real chezmoi profile).
#
# Manual invocation only — never wired into `chezmoi apply`. Dry-run by
# default; --apply performs installs. Install and update are separate (see
# docs/update-policy.md): an entry already present is skipped, never
# reinstalled or upgraded, so `go install ...@latest` / `npm install -g`
# never run for something already there.
#
# Language runtimes (node/go/uv) are mise's domain and are not in the catalog;
# this tool needs the source's manager (brew / npm / go) on PATH to install,
# and skips with a warning when it is absent (fail-safe, no capability added).

TOOL_NAME="install-packages.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"

usage() {
  cat >&2 <<EOF
usage:
  $TOOL_NAME [--apply]

Installs catalog entries (.chezmoidata/packages.yaml) that are declared
installable and not yet present, gated by the host profile's installPackages
/ installGuiApps capabilities. Dry-run by default; --apply performs installs.
Never upgrades an already-installed entry. Manual only; not wired into
chezmoi apply.
EOF
}

# Presence is tri-state: 0 installed, 1 confirmed absent, 2 unknown.
# Inventory failures cannot authorize installation (#213). Capture before
# matching to preserve the large-inventory/SIGPIPE guard (#143).
is_installed() {
  local source="$1" canonical="$2" bincmd="$3" inv=""
  inv="$(installed_inventory "$source")" || return 2
  case "$source" in
    brew_formula | npm_global)
      grep -Fxq -- "$canonical" <<< "$inv" && return 0
      command -v "$bincmd" >/dev/null 2>&1 ;;
    brew_cask | mas)
      grep -Fxq -- "$canonical" <<< "$inv" ;;
    go_install)
      # Installed means an executable in the Go bin dir (GOBIN, else the
      # first GOPATH entry's bin), even when that dir is outside PATH (#209).
      # A copy elsewhere on PATH does not count (#305): after the bin dir
      # moves (mise's toolchain dir -> ~/go/bin), an old copy would keep the
      # catalog from installing where the managed statusLine and usage
      # reader run it.
      grep -Fxq -- "$bincmd" <<< "$inv" ;;
    *) return 2 ;;
  esac
}

# manager_present (source -> required manager mapping) lives in
# lib-policy.sh so the catalog drift report shares the same table.

# Build the install command for SOURCE into the INSTALL_CMD array (global),
# using CANONICAL (= pkg, defaulting to name) as the install id. Returns 1
# for an unsupported source.
build_install_cmd() {
  local source="$1" canonical="$2"
  case "$source" in
    brew_formula) INSTALL_CMD=(brew install "$canonical") ;;
    brew_cask) INSTALL_CMD=(brew install --cask "$canonical") ;;
    npm_global) INSTALL_CMD=(npm install -g "$canonical") ;;
    go_install) INSTALL_CMD=(go install "${canonical}@latest") ;;
    mas) INSTALL_CMD=(mas install "$canonical") ;;
    *) return 1 ;;
  esac
}

main() {
  local apply=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --apply) apply=1; shift ;;
      -h | --help) usage; return 0 ;;
      *) fail "unknown argument: $1"; usage; return 2 ;;
    esac
  done

  require_yq || return 1
  [[ -f "$PACKAGES_FILE" ]] || { fail "catalog missing: $PACKAGES_FILE"; return 1; }

  # Fail-closed profile resolution: never assume a default. A profile that
  # breaks its environmentKind (a capability its kind forbids set true) is
  # refused before any manager is probed or run, whether or not
  # validate-policy ran first (#357). work / client / agent then gate out via
  # installPackages / installGuiApps, which their kind forbids; sandbox
  # forbids only secret access, so it installs iff its profile sets them true.
  local profile
  if ! profile="$(resolve_runtime_profile)"; then
    fail "cannot resolve the machine profile from chezmoi config; refusing. Run: chezmoi init --source ~/dotfiles"
    return 1
  fi
  if ! profile_exists "$profile"; then
    fail "machine profile '$profile' is not defined in profiles.yaml; refusing"
    return 1
  fi
  require_environment_kind_limits "$profile" "refusing" || return 1

  section "catalog install (profile: $profile)"
  if [[ "$apply" -eq 1 ]]; then
    item "apply mode: missing installable entries will be installed"
  else
    item "dry-run: nothing will be installed (pass --apply to perform)"
  fi

  local rows
  rows="$(catalog_packages)" || { fail "could not read catalog packages"; return 1; }

  local name source pkg bin track_only canonical bincmd cap problem
  local planned=0 installed_now=0 skipped=0 failed=0 presence_status
  local INSTALL_CMD=()
  # The catalog rows come in on fd 3, not stdin: the inventory probes and the
  # installers run inside this loop, and one that reads stdin would otherwise
  # swallow the remaining rows, which then go unprocessed while the run
  # still closes as "failed 0" (#329). They get this script's own stdin.
  while IFS='|' read -r -u 3 name source pkg bin track_only; do
    # Of a catalog without entries <<< makes one blank line. An entry always
    # has its row, |||| at the least, and none is passed over (#837).
    [[ -n "$rows" ]] || break
    canonical="${pkg:-$name}"
    bincmd="${bin:-$name}"

    # validate-policy refuses a track_only that is not true or false. Check it
    # again here, whether or not the validator ran first (as the profile is,
    # #357): a mistyped value is not "false", so the entry is never installed
    # on it (#577).
    if [[ "$track_only" == merge-key ]]; then
      # The catalog uses a merge key (<<): yq versions resolve it
      # differently, so whether an entry is track-only cannot be trusted
      # (#724).
      warn "skip $name: the catalog uses YAML anchors, aliases or merge keys (<<); refusing to install (run validate-policy)"
      failed=$((failed + 1)); continue
    fi
    if problem="$(catalog_entry_problem "$track_only")"; then
      # A mistyped track_only, say, would read as absent (#837).
      warn "skip ${name:-(no name)}: the catalog entry $problem; refusing to install (run validate-policy)"
      failed=$((failed + 1)); continue
    fi
    if ! catalog_track_only_valid "$track_only"; then
      warn "skip ${name:-(no name)}: track_only must be true or false, not '$track_only'; refusing to install (run validate-policy)"
      failed=$((failed + 1)); continue
    fi

    # track-only / manual: inventory only, never installed by tooling.
    if [[ "$track_only" == "true" || "$source" == "manual" ]]; then
      item "skip $name: track-only ($source)"
      skipped=$((skipped + 1)); continue
    fi

    # Capability gate (fail-closed per source; profile_grants_capability, so
    # the environmentKind table applies here too). Keeps work / client / agent
    # from installing anything.
    if ! profile_installs_source "$profile" "$source"; then
      cap="$(source_install_capability "$source" 2>/dev/null || echo '?')"
      item "skip $name: $cap not granted for '$profile' ($source)"
      skipped=$((skipped + 1)); continue
    fi

    # Manager must be present (npm/go come from mise). Absent -> skip, not fail.
    if ! manager_present "$source"; then
      warn "skip $name: manager for $source not on PATH (runtime not ready?)"
      skipped=$((skipped + 1)); continue
    fi

    # Idempotent: never touch an already-installed entry (install != update).
    if is_installed "$source" "$canonical" "$bincmd"; then
      ok "already installed: $name ($source)"
      skipped=$((skipped + 1)); continue
    else
      presence_status=$?
    fi
    if [[ "$presence_status" -ne 1 ]]; then
      warn "skip $name: $source inventory unavailable; refusing to install an entry with unknown presence"
      failed=$((failed + 1)); continue
    fi

    if ! build_install_cmd "$source" "$canonical"; then
      warn "skip $name: unsupported source '$source'"
      skipped=$((skipped + 1)); continue
    fi

    planned=$((planned + 1))
    if [[ "$apply" -eq 1 ]]; then
      item "installing: $name -> ${INSTALL_CMD[*]}"
      if "${INSTALL_CMD[@]}"; then
        ok "installed: $name ($source)"
        installed_now=$((installed_now + 1))
      else
        warn "install failed: $name ($source)"
        failed=$((failed + 1))
      fi
    else
      item "would install: $name -> ${INSTALL_CMD[*]}"
    fi
  done 3<<< "$rows"

  if [[ "$apply" -eq 1 ]]; then
    ok "done: $installed_now installed, $skipped skipped, $failed failed"
    [[ "$failed" -eq 0 ]]
  else
    ok "dry-run: $planned would be installed, $skipped skipped, $failed failed (pass --apply to perform)"
    [[ "$failed" -eq 0 ]]
  fi
}

# Run only when executed, not when sourced (test-install-packages.sh sources
# this to unit-test build_install_cmd without performing installs).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  # A signal that ends the run mid-report leaves no report writer behind
  # (#378, lib-policy.sh); INT and TERM are ignored first, so a second
  # signal cannot cut that short. Set here, not at the top, so sourcing
  # this file does not replace the sourcing script's own EXIT trap.
  trap 'trap "" INT TERM; report_write_stop' EXIT
  main "$@"
fi
