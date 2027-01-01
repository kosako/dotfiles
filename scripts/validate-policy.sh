#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# A signal that ends the run mid-report leaves no report writer behind
# (#378, lib-policy.sh); INT and TERM are ignored first, so a second signal
# cannot cut that short.
trap 'trap "" INT TERM; report_write_stop' EXIT

usage() {
  cat <<EOF
Usage:
  $0 [profile]      (default: personal)
  $0 --all
  $0 --list-profiles

Validate the policy data: modules, the capability registry, the software
catalog (packages.yaml), the backup-paths catalog, and the given profile
(--all: every profile).
EOF
}

# Report every line on stdin (a `sort | uniq -d` stream) as a duplicate,
# prefixed with $1. Returns non-zero when any duplicate was seen; callers
# fold that into their status with `fail_duplicates "..." < <(...) ||
# status=1` (keep the `||` — a bare call would trip set -e).
fail_duplicates() {
  local d found=0
  while IFS= read -r d; do
    [[ -z "$d" ]] && continue
    fail "$1$d"
    found=1
  done
  [[ "$found" -eq 0 ]]
}

# The profiles, modules and capabilities are listed by their keys, one per
# line, so a key holding a newline would be validated as two names while
# chezmoi reads the one real key (#428), and an empty key lists as a blank
# line, which the loops skip, so a module named "" passed without its paths
# or requires being checked while .chezmoiignore still enabled it (#438).
# Checked before anything is listed. Args: label yq-path file.
check_name_map() {
  local rc=0
  yaml_name_map "$2" "$3" || rc=$?
  case "$rc" in
    0) return 0 ;;
    2) fail "cannot read the $1 in $3" ;;
    *) fail "$1 must be a map keyed by names (non-empty strings without control characters): $3" ;;
  esac
  return 1
}

# has_line LINE LIST — whether LINE is one of the lines of LIST. No process,
# unlike grep -Fxq: it runs for every module of every profile.
has_line() {
  [[ $'\n'"$2"$'\n' == *$'\n'"$1"$'\n'* ]]
}

# entry_takes_key MAP KEY — whether an entry of MAP takes KEY, written as
# policy_entry_records prints it. A key nobody reads is a typo or a
# declaration that drives nothing, so a new key is added here together with
# its reader (#837). The keys of a package are in catalog_packages.
entry_takes_key() {
  case "$1 $2" in
    'modules "description"' | 'modules "environmentKinds"' | 'modules "paths"' | 'modules "requires"') ;;
    'capabilities "type"' | 'capabilities "implemented"' | 'capabilities "values"') ;;
    'profiles "environmentKind"' | 'profiles "claudeLaunchBaseline"' | 'profiles "modules"' | 'profiles "capabilities"') ;;
    *) return 1 ;;
  esac
}

# load_entry_records — read policy_entry_records once, into the lists
# the checks below look up (lines of tab-separated fields; the names hold no
# control character, check_name_map). Returns 1 when the read fails.
#   entry_maps        MAP NAME of each entry that is a map
#   entry_twice       MAP NAME of each entry written more than once
#   entry_bad         MAP NAME WHAT of each thing wrong with an entry's keys
#   module_kinds      NAME KIND of each environment kind a module allows
#   module_kinds_bad  NAME TEXT of each element that is not one
# A line that is no record of policy_entry_records is a failed read as well:
# left out, what it says would go unchecked.
entry_maps="" entry_twice="" entry_bad="" module_kinds="" module_kinds_bad=""
load_entry_records() {
  local records line record map name node text fields kind entries="" keys="" t=$'\t'
  records="$(policy_entry_records)" || return 1
  while IFS= read -r line; do
    case "$line" in
      "entry${t}modules$t"* | "entry${t}capabilities$t"* | "entry${t}profiles$t"*) fields=4 ;;
      "key${t}modules$t"* | "key${t}capabilities$t"* | "key${t}profiles$t"*) fields=5 ;;
      "kind${t}modules$t"*) fields=5 ;;
      *) return 1 ;;
    esac
    policy_record_fields "$line" "$fields" || return 1
    # read takes a run of tabs as one, so an empty field leaves the last one
    # empty.
    IFS=$'\t' read -r record map name node text <<< "$line"
    [[ -n "$node" && ("$fields" -eq 4 || -n "$text") ]] || return 1
    case "$record" in
      entry)
        if has_line "$map$t$name" "$entries"; then entry_twice+="$map$t$name"$'\n'; fi
        entries+="$map$t$name"$'\n'
        if [[ "$node" == '"map !!map"' ]]; then entry_maps+="$map$t$name"$'\n'; fi
        ;;
      key)
        if has_line "$map$t$name$t$text" "$keys"; then entry_bad+="$map$t$name${t}repeated key $text"$'\n'; fi
        keys+="$map$t$name$t$text"$'\n'
        if [[ "$node" != '"scalar !!str"' ]] || ! entry_takes_key "$map" "$text"; then
          entry_bad+="$map$t$name${t}unknown key $text"$'\n'
        fi
        ;;
      kind)
        kind="${text#\"}"
        kind="${kind%\"}"
        if [[ "$node" == '"scalar !!str"' ]] && is_allowed_environment_kind "$kind"; then
          module_kinds+="$name$t$kind"$'\n'
        else
          module_kinds_bad+="$name$t$text"$'\n'
        fi
        ;;
    esac
  done <<< "$records"
}

# check_entry MAP NAME LABEL — whether the entry NAME of MAP is written once,
# as a map that holds only the keys it takes, each once; LABEL names it in
# the report. An alias in place of an entry is refused, since the keys behind
# it are not seen here, and so is a merge key (<<), which is no key an entry
# takes. Of a key written twice yq gives the readers the last.
check_entry() {
  local map="$1" name="$2" label="$3" in_map in_name what found=0
  if ! has_line "$map"$'\t'"$name" "$entry_maps"; then
    fail "$label must be a map written in place (no YAML alias): $name"
    return 1
  fi
  if has_line "$map"$'\t'"$name" "$entry_twice"; then
    fail "$label is written more than once: $name"
    return 1
  fi
  while IFS=$'\t' read -r in_map in_name what; do
    [[ "$in_map" == "$map" && "$in_name" == "$name" ]] || continue
    fail "$label $name: $what"
    found=1
  done <<< "$entry_bad"
  [[ "$found" -eq 0 ]]
}

# check_module_kinds MODULE — whether MODULE says which kinds of environment
# it may be put in, as a list of known ones (#837). What else stands there
# (nothing, a word, a map, an alias, an empty list) allows no profile.
check_module_kinds() {
  local module="$1" in_name text found=0
  while IFS=$'\t' read -r in_name text; do
    [[ -n "$text" && "$in_name" == "$module" ]] || continue
    fail "unknown environment kind in module $module: $text"
    found=1
  done <<< "$module_kinds_bad"
  [[ "$found" -eq 0 ]] || return 1
  if [[ $'\n'"$module_kinds" != *$'\n'"$module"$'\t'* ]]; then
    fail "module environmentKinds must be a list of personal, work, client, sandbox or agent, with one at least: $module"
    return 1
  fi
}

# Modules that declare paths drive .chezmoiignore generation, so their
# declarations must be valid on their own (independent of any profile).
validate_modules() {
  local status=0
  local module path capability value type paths_count paths_shape paths_list requires_count requires requires_shape requires_padding
  # Collected in a variable, not a temp file, so an interrupt leaves nothing
  # behind (#329; the same holds for the lists in validate_packages and
  # validate_backup_paths).
  local all_paths=""

  while IFS= read -r module; do
    [[ -z "$module" ]] && continue

    check_entry modules "$module" module || status=1
    check_module_kinds "$module" || status=1

    paths_count=0
    # Same shape check as a profile's modules (#412, #422): a string, bool or
    # number under paths: lists as nothing and passes when the module has no
    # requires, and a newline in one path lists as two. An empty path lists
    # as the blank line skipped below, while .chezmoiignore renders it as a
    # bare "!" line that chezmoi refuses (#438).
    paths_shape=0
    module_paths_shape "$module" || paths_shape=$?
    # Captured, not read through a process substitution, so a failed listing
    # after the shape check is reported too.
    if [[ "$paths_shape" -eq 0 ]] && ! paths_list="$(module_paths "$module")"; then
      paths_shape=2
    fi
    case "$paths_shape" in
      0)
        while IFS= read -r path; do
          [[ -z "$path" ]] && continue
          paths_count=$((paths_count + 1))
          case "$path" in
            /*|*..*)
              fail "module path must be home-relative: $module: $path"
              status=1
              ;;
            # Each declared path becomes a literal "!<path>" line of the
            # .chezmoiignore allowlist (#207). Pattern characters, whitespace,
            # a leading "~" / "./" or a trailing "/" would change what that line
            # admits (or match nothing), so they are rejected here.
            *[][*?{}!#\\]*|*[[:space:]]*|~*|.|./*|*/.|*/./*|*//*|*/)
              fail "module path must be a literal path (no pattern characters, whitespace, or trailing slash): $module: $path"
              status=1
              ;;
            *)
              ok "module path: $module: $path"
              all_paths+="$path"$'\n'
              ;;
          esac
        done <<< "$paths_list"
        ;;
      2)
        fail "cannot read the paths of module $module"
        status=1
        ;;
      *)
        fail "module paths must be a list of paths (non-empty strings without control characters): $module"
        status=1
        ;;
    esac

    # Capture the status before consuming entries; a failed enumeration is
    # not an empty set of conditions, even if yq emitted partial output.
    if ! requires="$(module_requires "$module")"; then
      fail "cannot enumerate module requires: $module"
      status=1
      continue
    fi
    # The listing has one `capability value` line per condition, so a key or
    # a value holding a newline would read as two conditions, each of which
    # could pass, while .chezmoiignore compares the value itself (#428); an
    # empty key reads as no condition at all (#438).
    # module_requires has already refused a requires that is not a map.
    requires_shape=0
    module_requires_shape "$module" || requires_shape=$?
    case "$requires_shape" in
      0) ;;
      2)
        fail "cannot read the requires of module $module"
        status=1
        continue
        ;;
      *)
        fail "module requires must map non-empty capability names to values without control characters: $module"
        status=1
        continue
        ;;
    esac
    # Each line also splits at its first run of whitespace, and `read` drops
    # what pads it, so an empty name, a name holding whitespace or a padded
    # value would be validated as another condition, or as none (#430).
    requires_padding=0
    module_requires_padding "$module" || requires_padding=$?
    case "$requires_padding" in
      0) ;;
      2)
        fail "cannot read the requires of module $module"
        status=1
        continue
        ;;
      *)
        fail "module requires must map non-empty capability names without whitespace to values without leading or trailing whitespace: $module"
        status=1
        continue
        ;;
    esac
    requires_count=0
    while read -r capability value; do
      [[ -z "$capability" ]] && continue
      requires_count=$((requires_count + 1))
      if ! grep -Fxq -- "$capability" <<< "$known_caps_list"; then
        fail "unknown capability in $module requires: $capability"
        status=1
        continue
      fi
      if [[ -z "$value" ]]; then
        fail "missing value in $module requires: $capability"
        status=1
        continue
      fi
      type="$(capability_type "$capability")"
      case "$type" in
        boolean)
          if module_requires_is_bool "$module" "$capability"; then
            ok "module requires: $module: $capability=$value"
          else
            fail "module requires must be boolean: $module: $capability=$value"
            status=1
          fi
          ;;
        enum)
          if capability_value_is_allowed "$capability" "$value"; then
            ok "module requires: $module: $capability=$value"
          else
            fail "module requires enum invalid: $module: $capability=$value"
            status=1
          fi
          ;;
        *)
          fail "unknown capability type for $capability: $type"
          status=1
          ;;
      esac
    done <<< "$requires"

    if [[ "$paths_shape" -eq 0 && "$requires_count" -gt 0 && "$paths_count" -eq 0 ]]; then
      fail "module has requires but no paths: $module"
      status=1
    fi
  done <<< "$known_modules_list"

  # A path claimed by two modules would make the ignore gate ambiguous.
  fail_duplicates "path declared by multiple modules: " \
    < <(sort <<< "$all_paths" | uniq -d) || status=1

  if [[ "$status" -eq 0 ]]; then
    ok "module validation passed"
  else
    fail "module validation failed"
  fi

  return "$status"
}

# Capability registry (#151): every capability must declare
# implemented: true|false (fail closed — an unlabeled capability cannot claim
# honest-labeling). implemented: false additionally requires a doctor
# disclosure; the static proxy is that doctor.sh mentions the capability name
# at all. This is a source-text check, not a behavior check (a mention inside
# a comment would satisfy it), but it catches exactly the failure #145
# removed: a capability living in schema + profiles with zero doctor
# references. The keep-criterion for implemented: false entries is in
# docs/policy-model.md.
validate_capability_registry() {
  local status=0 capability impl values_shape
  local doctor_script="$DOTFILES_ROOT/scripts/doctor.sh"
  while IFS= read -r capability; do
    [[ -z "$capability" ]] && continue
    check_entry capabilities "$capability" capability || status=1
    # An enum's values are listed one per line (capability_allowed_values),
    # so a value holding a newline would allow two values (#428), and an
    # empty value lists as a blank line and could never be set (#438).
    values_shape=0
    capability_values_shape "$capability" || values_shape=$?
    case "$values_shape" in
      0) ;;
      2)
        fail "cannot read the values of capability $capability"
        status=1
        ;;
      *)
        fail "capability registry: $capability values must be a list of non-empty strings without control characters"
        status=1
        ;;
    esac
    impl="$(capability_implemented "$capability")"
    if ! capability_implemented_is_bool "$capability"; then
      fail "capability registry: $capability lacks implemented: true|false (must be a YAML boolean)"
      status=1
      continue
    fi
    case "$impl" in
      true)
        ok "capability registry: $capability implemented=true"
        ;;
      false)
        if grep -Fq -- "$capability" "$doctor_script"; then
          ok "capability registry: $capability implemented=false, doctor discloses it"
        else
          fail "capability registry: $capability is implemented=false but doctor.sh never mentions it (undisclosed dormant declaration)"
          status=1
        fi
        ;;
      *)
        fail "capability registry: $capability lacks implemented: true|false"
        status=1
        ;;
    esac
  done <<< "$known_caps_list"

  if [[ "$status" -eq 0 ]]; then
    ok "capability registry validation passed"
  else
    fail "capability registry validation failed"
  fi

  return "$status"
}

# The software catalog (packages.yaml) is profile-independent data, like
# modules: every entry must name a known source, go_install / mas need an
# explicit canonical pkg id (a bare name cannot reconstruct a module path
# or app id), and names must be unique.
validate_packages() {
  local status=0
  local name source pkg bin track_only entry_ok rows problem
  local sources names=""
  sources="$(known_package_sources)"

  # Fail closed: a yq error or a missing/empty packages list must not pass
  # vacuously (mirrors the profiles / modules / capabilities guards).
  if ! rows="$(catalog_packages)"; then
    fail "could not parse packages from $PACKAGES_FILE"
    return 1
  fi
  if [[ -z "$rows" ]]; then
    fail "no packages parsed from $PACKAGES_FILE"
    return 1
  fi

  while IFS='|' read -r name source pkg bin track_only; do
    [[ -z "$name$source$pkg$bin$track_only" ]] && continue
    entry_ok=1
    if [[ -z "$name" ]]; then
      fail "package missing name (source=${source:-none})"
      status=1
      continue
    fi
    if [[ -z "$source" ]]; then
      fail "package missing source: $name"
      status=1
      continue
    fi
    if ! grep -Fxq -- "$source" <<< "$sources"; then
      fail "unknown package source: $name: $source"
      status=1
      continue
    fi
    names+="$name"$'\n'
    if [[ "$track_only" == merge-key ]]; then
      # catalog_packages marks every entry when the catalog uses a merge key
      # (<<): yq versions resolve it differently, so track_only cannot be
      # trusted (#724).
      fail "package catalog must not use YAML anchors, aliases or merge keys (<<): $name"
      status=1
      entry_ok=0
    elif problem="$(catalog_entry_problem "$track_only")"; then
      # catalog_packages marks the entry instead of giving its track_only
      # (#837).
      fail "package $problem: $name"
      status=1
      entry_ok=0
    elif ! catalog_track_only_valid "$track_only"; then
      fail "package track_only must be true or false: $name: $track_only"
      status=1
      entry_ok=0
    fi
    if [[ "$track_only" != "true" && -z "$pkg" ]]; then
      case "$source" in
        go_install | mas)
          fail "$source package needs an explicit pkg (canonical id): $name"
          status=1
          entry_ok=0
          ;;
      esac
    fi
    [[ "$entry_ok" -eq 1 ]] && ok "package: $name ($source)"
  done <<< "$rows"

  fail_duplicates "duplicate package name: " \
    < <(sort <<< "$names" | uniq -d) || status=1

  if [[ "$status" -eq 0 ]]; then
    ok "package validation passed"
  else
    fail "package validation failed"
  fi

  return "$status"
}

# The private-backup catalog (backup-paths.yaml) is profile-independent
# data. Every entry needs a home-relative path (no leading "/", no "..",
# no glob metacharacters), an optional type from a known set, and paths
# must be unique. Public-safety of the listed paths is a human review
# concern (this file is committed to a public repo); validation enforces
# the mechanical safety rules only.
validate_backup_paths() {
  local status=0
  local line path type _category entry_ok rows
  local types paths=""
  types="$(known_backup_path_types)"

  # Fail closed: a yq error or a missing/empty list must not pass vacuously.
  if ! rows="$(backup_paths)"; then
    fail "could not parse backup paths from $BACKUP_PATHS_FILE"
    return 1
  fi
  if [[ -z "$rows" ]]; then
    fail "no backup paths parsed from $BACKUP_PATHS_FILE"
    return 1
  fi

  # Strip only the two leading fields, preserving any "|" in the path. An
  # entry that resolves to an empty path (a null/empty list item, or a
  # missing path: key) must fail closed, not be silently skipped: backup_paths
  # always emits at least two "|" per entry, so there are no blank rows to skip.
  # _category is a field-splitting placeholder: backup_paths emits
  # type|category|path but validation has no category rule (the leading
  # underscore marks it intentionally unused for SC2034).
  while IFS= read -r line; do
    type="${line%%|*}"; line="${line#*|}"
    _category="${line%%|*}"; path="${line#*|}"
    entry_ok=1
    if [[ -z "$path" ]]; then
      fail "backup path entry missing path"
      status=1
      continue
    fi
    # backup_path_is_safe (lib-policy.sh) is the single authority on
    # whether a path is accepted; the case below only derives a specific
    # message for the rejection. Keeping the decision in one place stops
    # the safety rule from drifting between validation and the runtime.
    if ! backup_path_is_safe "$path"; then
      status=1
      entry_ok=0
      case "$path" in
        /*) fail "backup path must be home-relative (no leading /): $path" ;;
        *..*) fail "backup path must not contain ..: $path" ;;
        *[*?[]*) fail "backup path must not contain glob metacharacters: $path" ;;
        *) fail "unsafe backup path: $path" ;;
      esac
    fi
    if [[ -n "$type" ]] && ! grep -Fxq -- "$type" <<< "$types"; then
      fail "unknown backup path type: $path: $type"
      status=1
      entry_ok=0
    fi
    paths+="$path"$'\n'
    [[ "$entry_ok" -eq 1 ]] && ok "backup path: $path"
  done <<< "$rows"

  fail_duplicates "duplicate backup path: " \
    < <(sort <<< "$paths" | uniq -d) || status=1

  if [[ "$status" -eq 0 ]]; then
    ok "backup path validation passed"
  else
    fail "backup path validation failed"
  fi

  return "$status"
}

validate_profile() {
  local profile="$1"
  local status=0
  local environment_kind module capability value type forbidden ek_violations=0 ek_list modules_shape modules_list caps_shape cap_values_shape

  if ! profile_exists "$profile"; then
    fail "unknown profile: $profile"
    return 1
  fi

  ok "profile exists: $profile"

  check_entry profiles "$profile" profile || status=1

  # One yq process reads this profile's shapes, listings and values (#695);
  # under --all each profile replaces the memo of the one before.
  policy_memo_load_profile "$profile" "$known_caps_list"

  environment_kind="$(profile_environment_kind "$profile")"
  if [[ -z "$environment_kind" ]]; then
    fail "profile has no environmentKind: $profile"
    status=1
  elif is_allowed_environment_kind "$environment_kind"; then
    ok "environmentKind: $environment_kind"
  else
    fail "unknown environmentKind for $profile: $environment_kind"
    status=1
  fi

  # A string, bool, number or map under modules: would list as nothing or as
  # the map's values (#412), a newline in one name as two names (#422), and
  # an empty name as a blank line skipped below (#438), so the shape is
  # checked before the names.
  modules_shape=0
  profile_modules_shape "$profile" || modules_shape=$?
  # Captured once (a failed listing is reported too) and reused below.
  if [[ "$modules_shape" -eq 0 ]] && ! modules_list="$(profile_modules "$profile")"; then
    modules_shape=2
  fi
  case "$modules_shape" in
    0)
      while IFS= read -r module; do
        [[ -z "$module" ]] && continue
        if ! has_line "$module" "$known_modules_list"; then
          fail "unknown module in $profile: $module"
          status=1
        elif is_allowed_environment_kind "$environment_kind" \
          && ! has_line "$module"$'\t'"$environment_kind" "$module_kinds"; then
          # The module's own environmentKinds leave this kind out (#837). An
          # unknown kind has failed above, and no module could name it.
          fail "environmentKind $environment_kind does not allow module $module (profile $profile)"
          status=1
          ek_violations=$((ek_violations + 1))
        else
          ok "module allowed: $module"
        fi
      done <<< "$modules_list"
      ;;
    2)
      fail "cannot read the modules of profile $profile"
      status=1
      ;;
    *)
      fail "profile modules must be a list of module names (non-empty strings without control characters): $profile"
      status=1
      ;;
  esac

  # The capabilities are listed by key, so a key holding a newline would read
  # as two names (#428), and an empty key as none (#438). The value checks
  # below look each known capability up by name and run either way.
  caps_shape=0
  profile_capabilities_shape "$profile" || caps_shape=$?
  case "$caps_shape" in
    0)
      while IFS= read -r capability; do
        [[ -z "$capability" ]] && continue
        if grep -Fxq -- "$capability" <<< "$known_caps_list"; then
          ok "capability allowed: $capability"
        else
          fail "unknown capability in $profile: $capability"
          status=1
        fi
      done < <(profile_capabilities "$profile")

      fail_duplicates "duplicate capability in $profile: " \
        < <(profile_capabilities "$profile" | sort | uniq -d) || status=1
      ;;
    2)
      fail "cannot read the capabilities of profile $profile"
      status=1
      ;;
    *)
      fail "profile capabilities must be a map keyed by capability names (non-empty strings without control characters): $profile"
      status=1
      ;;
  esac

  # The value checks below read each value through a command substitution,
  # which drops a trailing newline, so "enforce\n" would pass as enforce while
  # chezmoi compares the value itself (#428, Codex review PR #429).
  if [[ "$caps_shape" -eq 0 ]]; then
    cap_values_shape=0
    profile_capability_values_shape "$profile" || cap_values_shape=$?
    case "$cap_values_shape" in
      0) ;;
      2)
        fail "cannot read the capability values of profile $profile"
        status=1
        ;;
      *)
        fail "profile capability values must not hold control characters: $profile"
        status=1
        ;;
    esac
  fi

  if [[ "$modules_shape" -eq 0 ]]; then
    fail_duplicates "duplicate module in $profile: " \
      < <(sort <<< "$modules_list" | uniq -d) || status=1
  fi

  while IFS= read -r capability; do
    [[ -z "$capability" ]] && continue
    value="$(capability_value "$profile" "$capability")"
    if [[ -z "$value" ]]; then
      fail "missing capability in $profile: $capability"
      status=1
      continue
    fi

    type="$(capability_type "$capability")"
    case "$type" in
      boolean)
        if profile_capability_is_bool "$profile" "$capability"; then
          ok "capability value: $capability=$value"
        else
          fail "capability must be boolean: $capability=$value"
          status=1
        fi
        ;;
      enum)
        if capability_value_is_allowed "$capability" "$value"; then
          ok "capability value: $capability=$value"
        else
          fail "capability enum invalid: $capability=$value"
          status=1
        fi
        ;;
      *)
        fail "unknown capability type for $capability: $type"
        status=1
        ;;
    esac
  done <<< "$known_caps_list"

  # environmentKind cross-check: boolean capabilities the environmentKind
  # forbids must be false, and enum capabilities must not carry a forbidden
  # value (#45: npmHardeningMode=off is below the work/client/agent floor).
  # This makes the work/client/agent/sandbox restrictions a hard invariant
  # rather than a convention (see docs/policy-model.md). Only meaningful for
  # a valid kind; an unknown/missing environmentKind has already failed
  # above, and must not print "satisfied".
  # ek_violations already counts the modules the kind is not allowed (above).
  if is_allowed_environment_kind "$environment_kind"; then
    # The boolean rows go through the listing the runtime gates refuse on
    # (profile_environment_kind_violations, #357), so the static check and
    # install / private-backup cannot apply the table differently. A failed
    # read is a failure, never "no violations".
    if ek_list="$(profile_environment_kind_violations "$profile")"; then
      while IFS= read -r forbidden; do
        [[ -z "$forbidden" ]] && continue
        fail "environmentKind $environment_kind forbids $forbidden=true (profile $profile)"
        status=1
        ek_violations=$((ek_violations + 1))
      done <<< "$ek_list"
    else
      fail "could not read the environmentKind constraints of profile $profile"
      status=1
      ek_violations=$((ek_violations + 1))
    fi
    while IFS= read -r pair; do
      [[ -z "$pair" ]] && continue
      # The table row itself is checked fail-closed: a malformed pair or a
      # capability/value that the schema does not know would otherwise be a
      # silently dead constraint — the exact failure mode this cross-check
      # exists to prevent (#45).
      if [[ "$pair" != *=* ]]; then
        fail "forbidden-enum row malformed for $environment_kind: '$pair' (expected capability=value)"
        status=1
        ek_violations=$((ek_violations + 1))
        continue
      fi
      enum_cap="${pair%%=*}"
      forbidden_value="${pair#*=}"
      if [[ "$(capability_type "$enum_cap")" != "enum" ]] \
        || ! capability_value_is_allowed "$enum_cap" "$forbidden_value"; then
        fail "forbidden-enum row invalid for $environment_kind: $pair (not a declared enum value)"
        status=1
        ek_violations=$((ek_violations + 1))
        continue
      fi
      value="$(capability_value "$profile" "$enum_cap")"
      if [[ "$value" == "$forbidden_value" ]]; then
        fail "environmentKind $environment_kind forbids $enum_cap=$forbidden_value (profile $profile)"
        status=1
        ek_violations=$((ek_violations + 1))
      fi
    done < <(environment_kind_forbidden_enum_values "$environment_kind")
    if [[ "$ek_violations" -eq 0 ]]; then
      ok "environmentKind constraints satisfied: $environment_kind"
    fi
  fi

  if [[ "$status" -eq 0 ]]; then
    ok "policy validation passed for profile: $profile"
  else
    fail "policy validation failed for profile: $profile"
  fi

  return "$status"
}

if [[ "$#" -gt 1 ]]; then
  usage >&2
  exit 2
fi

command="${1:-personal}"

case "$command" in
  -h|--help)
    usage
    exit 0
    ;;
esac

require_yq || exit 1
require_data_files || exit 1

# The profile names are listed by --list-profiles and --all; the module and
# capability names feed every check below (#428).
check_name_map profiles '.profiles' "$PROFILES_FILE" || exit 1

case "$command" in
  --list-profiles)
    profiles="$(known_profiles)"
    # Fail closed: an empty parse must not look like "no profiles, all fine".
    if [[ -z "$profiles" ]]; then
      fail "no profiles parsed from $PROFILES_FILE"
      exit 1
    fi
    printf '%s\n' "$profiles"
    exit 0
    ;;
esac

names_status=0
check_name_map modules '.modules' "$MODULES_FILE" || names_status=1
check_name_map capabilities '.capabilities' "$CAPABILITIES_FILE" || names_status=1
[[ "$names_status" -eq 0 ]] || exit 1

# The known lists are held in variables, not temp files behind an EXIT
# trap: a second signal landing while the trap removes them ends that
# cleanup half-way and leaves the files in TMPDIR (#329, #358).
known_modules_list="$(known_modules | sort)"
known_caps_list="$(known_capabilities | sort)"

# Fail closed if the parsers return nothing: an empty known list would
# otherwise validate zero items and pass vacuously.
if [[ -z "$known_modules_list" ]]; then
  fail "no modules parsed from $MODULES_FILE"
  exit 1
fi
if [[ -z "$known_caps_list" ]]; then
  fail "no capabilities parsed from $CAPABILITIES_FILE"
  exit 1
fi

# The keys of every entry and the environmentKinds of every module (#837).
if ! load_entry_records; then
  fail "cannot read the entries of the modules, capabilities and profiles"
  exit 1
fi

# One yq process reads every module and one every capability for the checks
# below (#695, lib-policy.sh); an entry the memo does not hold is read per
# entry as before. Loaded here, in the main shell: most lookups run in a
# command substitution, where a fill would be lost.
policy_memo_load_modules "$known_modules_list"
policy_memo_load_caps "$known_caps_list"

# validate_shared_data HEADING — the checks of the data every profile shares,
# for --all and for one profile alike: written once, so that a check whose
# failure is dropped fails the cases of both (#819). HEADING is the command
# that prints the line before each: section, or : for none. A line that
# cannot be written ends the run, as set -e would outside the `||` this is
# called with.
validate_shared_data() {
  local heading="$1" status=0
  "$heading" "validating modules" || exit
  validate_modules || status=1
  "$heading" "validating capability registry" || exit
  validate_capability_registry || status=1
  "$heading" "validating packages" || exit
  validate_packages || status=1
  "$heading" "validating backup paths" || exit
  validate_backup_paths || status=1
  return "$status"
}

case "$command" in
  --all)
    status=0
    validate_shared_data section || status=1
    # Read the list first: a process substitution drops yq's exit status, so
    # a failure after printing some profiles would validate only those and
    # still pass (#718). The module list and requires check theirs the same way.
    if ! profiles_list="$(known_profiles)"; then
      fail "cannot enumerate profiles from $PROFILES_FILE"
      exit 1
    fi
    profiles_found=0
    while IFS= read -r profile; do
      [[ -z "$profile" ]] && continue
      profiles_found=1
      section "validating profile: $profile"
      validate_profile "$profile" || status=1
    done < <(printf '%s\n' "$profiles_list")
    if [[ "$profiles_found" -eq 0 ]]; then
      fail "no profiles parsed from $PROFILES_FILE"
      exit 1
    fi
    exit "$status"
    ;;
  -*)
    fail "unknown option: $command"
    usage >&2
    exit 2
    ;;
  *)
    status=0
    validate_shared_data : || status=1
    validate_profile "$command" || status=1
    exit "$status"
    ;;
esac
