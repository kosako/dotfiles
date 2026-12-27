#!/usr/bin/env bash
set -euo pipefail

# Gating and content tests for the otel-backend module (#514, #517, #525):
# the managed files under ~/.config/otel-lgtm that define the local
# OpenTelemetry backend (grafana/otel-lgtm): the compose file, the extra
# Collector config that archives the raw telemetry, and the Grafana
# dashboard provider and dashboards (Codex, Claude Code, and the five on
# tokens and output of #541). They must (1) be applied for personal
# and not for work, (2) carry the managed-by header (the doctor orphan scan
# keys on it; the dashboard, strict JSON, carries it in its description),
# (3) parse with exactly the pinned compose definition, (4) keep the
# properties the compose definition is trusted for whatever the pin says —
# the image fixed by version AND digest, every port published on 127.0.0.1
# only (Grafana answers its API without a login, and Colima forwards a port
# published without an address to every interface of the host), host paths
# reaching the container only through the allowlisted binds (read-only
# ones from the compose file's own directory, and the one writable archive
# directory), every bind failing instead of being created in the VM, and
# none of the keys that widen what the container can touch — (5) keep the
# archive config to added */archive pipelines writing replayable files
# kept for one year, to the transform that drops the agents' tool content
# from the logs before both Loki and the archive (#564), and to the one
# that drops the path a Codex span worked in before both Tempo and the
# archive (#571), (6) keep
# the dashboard provider pointed at the bound dashboards and closed to UI
# edits, (7) keep each dashboard on the bundled datasources under its own
# uid, with no other dashboard in the bound directory, and counting
# commands by the transform's attributes, and (8) land 0644 in 0755
# directories. Renders into
# throwaway destinations; never touches the real home and never talks to a
# container runtime.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

require_yq || exit 1

if ! command -v chezmoi >/dev/null 2>&1; then
  fail "chezmoi not found; otel-backend tests require it"
  exit 1
fi

# chezmoi creates targets under the umask of the process that applies.
# Section 5's 0644 / 0755 is what a stock umask gives; pin it so the result
# does not depend on the shell that runs this test (#332 F38).
umask 022

status=0
tmp_roots=()

cleanup() {
  local dir
  for dir in "${tmp_roots[@]:-}"; do
    [[ -n "$dir" ]] && rm -rf "$dir"
  done
}
trap cleanup EXIT

managed_rel=".config/otel-lgtm/compose.yaml"
lima_override_rel=".colima/_lima/_config/override.yaml"
archive_rel=".config/otel-lgtm/otelcol/archive.yaml"
provider_rel=".config/otel-lgtm/grafana/provisioning/agents.yaml"
dashboards_rel=".config/otel-lgtm/grafana/dashboards"
# Every managed dashboard as "<file> <uid>", in LC_ALL=C order: the provider
# serves every file in the bound directory, so this list is also the pin of
# that directory (#517 Codex, #525 Claude Code, #541 tokens and output).
dashboard_cases=(
  "agents.json ai-agents-codex"
  "claude-code.json ai-agents-claude-code"
  "efficiency.json ai-agents-efficiency"
  "output.json ai-agents-output"
  "sessions.json ai-agents-sessions"
  "tokens.json ai-agents-tokens"
  "usage.json ai-agents-usage"
)
dashboard_rels=()
dashboard_listing=""
for dash_case in "${dashboard_cases[@]}"; do
  dashboard_rels+=("$dashboards_rel/${dash_case%% *}")
  dashboard_listing+="${dash_case%% *} "
done
expected_definition='{"name":"otel-lgtm","services":{"lgtm":{"container_name":"otel-lgtm","environment":{"GF_DATAPROXY_TIMEOUT":"300","LOKI_EXTRA_ARGS":"-store.retention=365d -compactor.retention-enabled=true -compactor.delete-request-store=filesystem -store.max-query-length=366d1h -querier.query-timeout=5m -server.http-write-timeout=5m","OTELCOL_EXTRA_ARGS":"--feature-gates=exporter.file.nativeCompression --config=file:/otel-lgtm/otelcol-archive.yaml","PROMETHEUS_EXTRA_ARGS":"--enable-feature=otlp-deltatocumulative --storage.tsdb.retention.time=30d","PYROSCOPE_EXTRA_ARGS":"-self-profiling.disable-push=true","TEMPO_EXTRA_ARGS":"-backend-scheduler.provider.work.compaction.block-retention=720h -backend-worker.compaction.block-retention=720h"},"image":"grafana/otel-lgtm:0.39.0@sha256:4c8056c9c05fcb3c8fd93800e85334bfd79b4d0271b47a54a121a64af41fe1fe","ports":["127.0.0.1:3000:3000","127.0.0.1:4317:4317","127.0.0.1:4318:4318"],"restart":"unless-stopped","volumes":["data:/data",{"bind":{"create_host_path":false},"read_only":true,"source":"./otelcol/archive.yaml","target":"/otel-lgtm/otelcol-archive.yaml","type":"bind"},{"bind":{"create_host_path":false},"read_only":true,"source":"./grafana/provisioning/agents.yaml","target":"/otel-lgtm/grafana/conf/provisioning/dashboards/agents.yaml","type":"bind"},{"bind":{"create_host_path":false},"read_only":true,"source":"./grafana/dashboards","target":"/otel-lgtm/agent-dashboards","type":"bind"},{"bind":{"create_host_path":false},"source":"${HOME}/.local/share/otel-lgtm/archive","target":"/archive","type":"bind"}]}},"volumes":{"data":null}}'

section "otel-backend: managed set per profile"

# 1) personal applies the file; work does not, and a file of its own at the
#    same path stays byte-identical.
personal_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-otel-backend-personal.XXXXXX")"
tmp_roots+=("$personal_root")
if ! render_profile_into "$DOTFILES_ROOT" "$personal_root" personal; then
  fail "test failed: personal apply did not render"
  exit 1
fi
managed="$personal_root/home/$managed_rel"
archive_cfg="$personal_root/home/$archive_rel"
provider_cfg="$personal_root/home/$provider_rel"
for rel in "$managed_rel" "$archive_rel" "$provider_rel" "$lima_override_rel" "${dashboard_rels[@]}"; do
  if [[ -f "$personal_root/home/$rel" ]]; then
    ok "test passed: personal applies $rel"
  else
    fail "test failed: personal did not apply $rel"
    exit 1
  fi
done

work_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-otel-backend-work.XXXXXX")"
tmp_roots+=("$work_root")
mkdir -p "$work_root/home/.config/otel-lgtm"
printf 'services: {}\n' > "$work_root/work-own.yaml"
cp "$work_root/work-own.yaml" "$work_root/home/$managed_rel"
if ! render_profile_into "$DOTFILES_ROOT" "$work_root" work; then
  fail "test failed: work apply did not render"
  exit 1
fi
if cmp -s "$work_root/work-own.yaml" "$work_root/home/$managed_rel" \
  && [[ ! -e "$work_root/home/.config/otel-lgtm/otelcol" && ! -e "$work_root/home/.config/otel-lgtm/grafana" ]] \
  && [[ ! -e "$work_root/home/$lima_override_rel" ]]; then
  ok "test passed: work leaves a compose file of its own untouched and applies none of the module's files"
else
  fail "test failed: work apply changed an unmanaged compose file or applied otel-backend files although it does not list the module"
  status=1
fi

section "otel-backend: Lima override (#658)"

# The override holds exactly one rule: the VM's port 53, any protocol,
# ignored, with no guestIP (its default 127.0.0.1 also matches 0.0.0.0, ::
# and ::1; a rule with guestIP 0.0.0.0 did not match 127.0.0.1:53, measured)
# and no hostIP / hostPort (an ignore rule forwards nothing). Nothing else is
# overridden, since the file applies to every Colima VM.
lima_override="$personal_root/home/$lima_override_rel"
expected_override='{"portForwards":[{"guestPort":53,"ignore":true,"proto":"any"}]}'
if got_override="$(yq -o=json -I=0 'sort_keys(..)' "$lima_override" 2>/dev/null)" \
  && [[ "$got_override" == "$expected_override" ]]; then
  ok "test passed: the Lima override only ignores the VM's port 53 (any protocol, no guestIP)"
else
  printf 'got: %s\n' "${got_override:-<unreadable>}" >&2
  fail "test failed: the Lima override is not exactly the port 53 ignore rule"
  status=1
fi

section "otel-backend: managed content"

# 2) Header on line 1 (doctor's managed-path orphan scan keys on it). A
#    dashboard is strict JSON, so it carries the header in its description
#    (the scan searches the whole file).
for f in "$managed" "$archive_cfg" "$provider_cfg" "$lima_override"; do
  if head -n 1 "$f" | grep -Fq "Managed by chezmoi"; then
    ok "test passed: line 1 of ${f#"$personal_root/home/"} carries the managed-by header"
  else
    fail "test failed: line 1 of ${f#"$personal_root/home/"} must carry the managed-by header (doctor orphan scan)"
    status=1
  fi
done
for rel in "${dashboard_rels[@]}"; do
  if [[ "$(yq -p json -r '.description // ""' "$personal_root/home/$rel" 2>/dev/null)" == "Managed by chezmoi"* ]]; then
    ok "test passed: the description of $rel carries the managed-by header"
  else
    fail "test failed: the description of $rel must start with the managed-by header (doctor orphan scan)"
    status=1
  fi
done

# 3) Parses as YAML and is exactly the pinned definition (keys sorted, so
#    only a value or key change trips it). An image update changes the
#    version and the digest here on purpose, in the same PR as the file.
if definition="$(yq -o json -I0 'sort_keys(..)' "$managed" 2>&1)" \
  && [[ "$definition" == "$expected_definition" ]]; then
  ok "test passed: parses as YAML with exactly the pinned definition"
else
  printf 'expected:\n%s\nactual:\n%s\n' "$expected_definition" "${definition:-<no output>}" >&2
  fail "test failed: compose file does not parse or drifted from the pinned definition"
  status=1
fi

# 4) The properties the definition is trusted for, checked on their own so
#    that a careless update of the pin above still fails here.
# every_line_matches REGEX — stdin has at least one line and each matches.
every_line_matches() {
  local re="$1" line seen=0
  while IFS= read -r line; do
    seen=1
    [[ "$line" =~ $re ]] || return 1
  done
  [[ "$seen" -eq 1 ]]
}

# 4a) Each image is name:version@sha256:<64 hex>: a tag alone can be moved
#     upstream, and a digest alone does not say which release it is.
image_re='^[a-z0-9][a-z0-9./-]*:[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$'
if yq -r '.services[] | .image // ""' "$managed" | every_line_matches "$image_re"; then
  ok "test passed: every image is pinned by version and sha256 digest"
else
  fail "test failed: every service image must be name:X.Y.Z@sha256:<64 hex>"
  status=1
fi

# 4b) Each published port is a string starting with 127.0.0.1: (the long
#     map syntax and a missing address both fail: the tag is printed first
#     and only !!str passes).
port_re='^!!str 127\.0\.0\.1:[0-9]+:[0-9]+$'
if yq -r '.services[] | .ports[] | (tag + " " + (. | tostring))' "$managed" 2>/dev/null | every_line_matches "$port_re"; then
  ok "test passed: every port is published on 127.0.0.1 only"
else
  fail "test failed: every port must be the string 127.0.0.1:<host port>:<container port>"
  status=1
fi

# 4c) Host paths reach the container only through the allowlisted binds.
#     A short-syntax entry must be a named volume declared at the top level
#     with an empty declaration (null or {}): one with driver_opts (type:
#     none, o: bind, device: /...) binds a path under a name that still
#     reads as a named volume, and external / name point at a volume
#     defined elsewhere (Codex review, PR #516). A long-syntax entry must be
#     a bind with create_host_path false (a source the VM does not mount
#     then fails the start instead of being created inside the VM) and only
#     the keys below, and its source is either a path under the compose
#     file's own directory (./..., no ..), mounted read-only, or exactly the
#     archive directory on /archive — the one writable bind (#517).
volume_re='^str\|[a-z][a-z0-9_-]*:/[^:]*$'
archive_source='${HOME}/.local/share/otel-lgtm/archive'
mounts_ok=1
writable_binds=0
# A top-level volumes that is not a map makes yq fail: no declared names
# then, so every named mount below is undeclared and the check fails with
# its own message instead of the script stopping here.
declared_volumes="$(yq -r '.volumes // {} | keys | .[]' "$managed" 2>/dev/null)" || declared_volumes=""
if ! nonempty_volume_decls="$(yq -r '.volumes // {} | to_entries | .[]
    | select((.value | tag) != "!!null" and ((.value | tag) != "!!map" or (.value | length) != 0)) | .key' "$managed" 2>/dev/null)" \
  || [[ -n "$nonempty_volume_decls" ]]; then
  mounts_ok=0
fi
# One line per mount: str|<entry>, or map|type|source|target|read_only|
# create_host_path|keys|bind keys (keys sorted: yq lists them in document
# order). The separator is not whitespace, so an empty field stays a field
# for `read` (a tab would be folded). tostring keeps false apart from an
# absent key, which prints as an empty field (the // operator would fold
# false into the default). A value holding "|" shifts the fields and fails.
if ! mount_lines="$(yq -r '.services[] | .volumes[] |
    (tag) as $t |
    if $t == "!!str" then "str|" + .
    elif $t == "!!map" then "map|" + (.type | tostring) + "|" + (.source | tostring) + "|" + (.target | tostring) + "|" + (.read_only | tostring) + "|" + (.bind.create_host_path | tostring) + "|" + (keys | sort | join(",")) + "|" + ((.bind // {}) | keys | sort | join(","))
    else "other|" + $t end' "$managed" 2>/dev/null)" || [[ -z "$mount_lines" ]]; then
  mounts_ok=0
fi
while IFS= read -r mount_line; do
  [[ -n "$mount_line" ]] || continue
  case "$mount_line" in
    str\|*)
      [[ "$mount_line" =~ $volume_re ]] || { mounts_ok=0; continue; }
      mount_source="${mount_line#str|}"
      mount_source="${mount_source%%:*}"
      grep -Fxq -- "$mount_source" <<< "$declared_volumes" || mounts_ok=0
      ;;
    map\|*)
      IFS='|' read -r _ m_type m_source m_target m_ro m_chp m_keys m_bind_keys <<< "$mount_line"
      [[ "$m_type" == "bind" && "$m_chp" == "false" && "$m_bind_keys" == "create_host_path" ]] || { mounts_ok=0; continue; }
      if [[ "$m_source" == "$archive_source" ]]; then
        [[ "$m_target" == "/archive" && "$m_ro" != "true" && "$m_keys" == "bind,source,target,type" ]] || { mounts_ok=0; continue; }
        writable_binds=$((writable_binds + 1))
      elif [[ "$m_source" =~ ^\./[A-Za-z0-9._/-]+$ && "/$m_source/" != */../* ]]; then
        [[ "$m_ro" == "true" && "$m_keys" == "bind,read_only,source,target,type" ]] || mounts_ok=0
      else
        mounts_ok=0
      fi
      ;;
    *) mounts_ok=0 ;;
  esac
done <<< "$mount_lines"
# Exactly one writable bind, the archive one: without it the raw telemetry
# never reaches the host (Codex review, PR #519).
[[ "$writable_binds" -eq 1 ]] || mounts_ok=0
if [[ "$mounts_ok" -eq 1 ]]; then
  ok "test passed: host paths reach the container only through the allowlisted binds (read-only from the compose directory, the archive directory writable), every bind with create_host_path false"
else
  printf '%s\n' "${mount_lines:-<no mounts read>}" >&2
  fail "test failed: every mount must be a declared named volume with an empty declaration, a read-only ./ bind, or the archive bind on /archive (exactly once), each bind with create_host_path false and no other key"
  status=1
fi

# 4d) None of the keys that hand the container more of the VM or the
#     network than a published loopback port.
widening="$(yq -r '.services[] | keys | .[] | select(. == "privileged" or . == "network_mode" or . == "pid" or . == "ipc" or . == "cap_add" or . == "devices" or . == "extra_hosts" or . == "security_opt")' "$managed")"
if [[ -z "$widening" ]]; then
  ok "test passed: no privileged / host-namespace / capability keys"
else
  fail "test failed: the definition must not use: $(tr '\n' ' ' <<< "$widening")"
  status=1
fi

# 4e) The restart policy that brings the container back with the daemon
#     (docs/otel-backend.md relies on it for the always-on setup).
if [[ "$(yq -r '[.services[] | .restart // ""] | unique | join(",")' "$managed")" == "unless-stopped" ]]; then
  ok "test passed: restart policy is unless-stopped"
else
  fail "test failed: every service must use restart: unless-stopped"
  status=1
fi

# 4f) Prometheus converts delta metrics on OTLP ingestion. Codex sends every
#     metric as delta, which Prometheus rejects without this flag ("invalid
#     temporality and type combination", #517), so dropping it loses all of
#     Codex's metrics while logs and traces keep arriving. The value is
#     split as the image's run-prometheus.sh does (on whitespace), and the
#     feature must be one of the comma-separated names of an
#     --enable-feature= argument exactly: a substring match would take
#     otlp-deltatocumulative-typo for it (Codex review, PR #518).
# extra_args_of VAR — set extra_args to the arguments the image's run-*.sh
# scripts make of VAR: they read the value with `read -ra`, which splits on
# whitespace and keeps the FIRST LINE only. So VAR must be one string on
# one line: a YAML list, or a multi-line string whose later lines the image
# would drop, returns 1 with no arguments (Codex review, PR #522).
extra_args=()
extra_args_of() {
  local value
  extra_args=()
  [[ "$(V="$1" yq -r '.services.lgtm.environment[strenv(V)] | tag' "$managed" 2>/dev/null)" == "!!str" ]] || return 1
  value="$(V="$1" yq -r '.services.lgtm.environment[strenv(V)]' "$managed" 2>/dev/null)" || return 1
  [[ "$value" != *$'\n'* ]] || return 1
  read -ra extra_args <<< "$value"
}
delta_feature=0
prom_args=()
if extra_args_of PROMETHEUS_EXTRA_ARGS; then
  prom_args=(${extra_args[@]+"${extra_args[@]}"})
fi
for prom_arg in ${prom_args[@]+"${prom_args[@]}"}; do
  case "$prom_arg" in
    --enable-feature=*)
      prom_features=()
      IFS=',' read -ra prom_features <<< "${prom_arg#--enable-feature=}"
      for prom_feature in ${prom_features[@]+"${prom_features[@]}"}; do
        [[ "$prom_feature" == "otlp-deltatocumulative" ]] && delta_feature=1
      done
      ;;
  esac
done
if [[ "$delta_feature" -eq 1 ]]; then
  ok "test passed: Prometheus converts delta metrics on OTLP ingestion"
else
  fail "test failed: PROMETHEUS_EXTRA_ARGS must carry --enable-feature=otlp-deltatocumulative (Codex sends delta metrics)"
  status=1
fi

# 4h) Each backend keeps data for what it is used for (#520, #528): Loki,
#     which the dashboards read, one year; Prometheus and Tempo 30 days (the
#     dashboards read neither for long ranges, and the archive keeps the raw
#     telemetry for a year). Checked per argument the way the image's
#     run-*.sh scripts split each *_EXTRA_ARGS (on whitespace), so a value
#     that only contains the flag as a substring does not pass. Prometheus:
#     its retention flag (deprecated in 3.15 in favour of the config file,
#     but honoured). Loki: retention needs the compactor's retention switched
#     on and a delete-request store, and the period. Tempo: the block
#     retention of both the backend scheduler and the backend worker (both
#     are set rather than guessing which one prunes), the same 720h in both.
#     The archive's max_days (section 5) is Loki's year.
# extra_args_have VAR NAME=VALUE... — VAR is one one-line string
# (extra_args_of), and each option NAME appears in it exactly once, as
# exactly NAME=VALUE. An option is matched by its name however it is
# spelled (one or two leading dashes, `=value` or the value in the next
# argument, which both Prometheus' kingpin and Go's flag package accept),
# so a second, conflicting spelling (-store.retention=1d after
# -store.retention=365d, or --store.retention 1d) fails instead of being
# ignored (Codex review, PR #522).
extra_args_have() {
  local var="$1" want want_name have have_name count matched
  shift
  extra_args_of "$var" || return 1
  for want in "$@"; do
    want_name="${want%%=*}"
    want_name="${want_name#-}"
    want_name="${want_name#-}"
    count=0
    matched=0
    for have in ${extra_args[@]+"${extra_args[@]}"}; do
      [[ "$have" == -* ]] || continue
      have_name="${have%%=*}"
      have_name="${have_name#-}"
      have_name="${have_name#-}"
      [[ "$have_name" == "$want_name" ]] || continue
      count=$((count + 1))
      [[ "$have" == "$want" ]] && matched=1
    done
    [[ "$count" -eq 1 && "$matched" -eq 1 ]] || return 1
  done
}
if extra_args_have PROMETHEUS_EXTRA_ARGS --storage.tsdb.retention.time=30d \
  && extra_args_have LOKI_EXTRA_ARGS -store.retention=365d -compactor.retention-enabled=true -compactor.delete-request-store=filesystem \
  && extra_args_have TEMPO_EXTRA_ARGS -backend-scheduler.provider.work.compaction.block-retention=720h -backend-worker.compaction.block-retention=720h; then
  ok "test passed: Loki keeps one year of data, Prometheus and Tempo 30 days"
else
  fail "test failed: the backends must keep their periods: PROMETHEUS_EXTRA_ARGS --storage.tsdb.retention.time=30d, LOKI_EXTRA_ARGS -store.retention=365d -compactor.retention-enabled=true -compactor.delete-request-store=filesystem, TEMPO_EXTRA_ARGS both block-retention=720h flags"
  status=1
fi

# 4j) Pyroscope does not push its own profiles (#528). They were the only
#     profiles it held (service_name "pyroscope" alone), at about 128MB in
#     3.5 days, so about 1GB of the VM's disk within its default 31-day
#     retention. Checked the same way as 4h. A Pyroscope from this image
#     without the option received its own profiles within seconds, and one
#     with it received none (measured, #528).
if extra_args_have PYROSCOPE_EXTRA_ARGS -self-profiling.disable-push=true; then
  ok "test passed: Pyroscope does not push its own profiles"
else
  fail "test failed: PYROSCOPE_EXTRA_ARGS must carry -self-profiling.disable-push=true exactly once (#528)"
  status=1
fi

# 4i) Loki answers one query over a whole year (#532). The dashboards read
#     Loki, and its default limit on the length of one query (30d1h; the
#     image sets no limits_config) refused a dashboard range of a year
#     ("the query time range exceeds the limit"). 366d1h covers a leap
#     year's "Last 1 year" with the same hour of slack as the default.
#     Checked the same way as 4h, so a second spelling of the option fails.
if extra_args_have LOKI_EXTRA_ARGS -store.max-query-length=366d1h; then
  ok "test passed: Loki answers one query over a whole year, the dashboards' longest range"
else
  fail "test failed: LOKI_EXTRA_ARGS must carry -store.max-query-length=366d1h exactly once (#532)"
  status=1
fi

# 4k) One query may take five minutes (#741). The shortest of three limits
#     ends it: Loki's HTTP write timeout, Loki's query timeout and Grafana's
#     proxy timeout. The first and the last are 30s by default, and panels
#     over a year ended there. Raising only some of them changes nothing.
gf_proxy_timeout="$(yq -r '.services.lgtm.environment.GF_DATAPROXY_TIMEOUT | select(tag == "!!str")' "$managed" 2>/dev/null || true)"
if extra_args_have LOKI_EXTRA_ARGS -querier.query-timeout=5m -server.http-write-timeout=5m && [[ "$gf_proxy_timeout" == 300 ]]; then
  ok "test passed: Loki and Grafana's proxy all let one query run for five minutes"
else
  fail "test failed: LOKI_EXTRA_ARGS must carry -querier.query-timeout=5m and -server.http-write-timeout=5m exactly once each, and GF_DATAPROXY_TIMEOUT must be the string 300 (#741)"
  status=1
fi

# 4g) The Collector reads the archive config from the read-only bind of
#     ./otelcol/archive.yaml: OTELCOL_EXTRA_ARGS names exactly that bind's
#     target (another path would start the Collector without the archive
#     pipelines, or not at all), after the exporter.file.nativeCompression
#     feature gate the archive's zstd files need (#527: without it the
#     exporter length-prefixes each compressed batch, which `zstd -d`
#     cannot read). The image's start script splits the value on blanks
#     and appends the words to its own `--feature-gates
#     service.profilesSupport --config=...`; a second --feature-gates word
#     was measured to work on this image's Collector.
collector_cfg_target="$(yq -r '.services.lgtm.volumes[] | select(tag == "!!map" and .source == "./otelcol/archive.yaml") | .target' "$managed" 2>/dev/null | head -n 1)"
if [[ -n "$collector_cfg_target" \
  && "$(yq -r '.services.lgtm.environment.OTELCOL_EXTRA_ARGS // ""' "$managed")" == "--feature-gates=exporter.file.nativeCompression --config=file:$collector_cfg_target" ]]; then
  ok "test passed: OTELCOL_EXTRA_ARGS enables the native zstd gate and layers the bound archive config on the Collector"
else
  fail "test failed: OTELCOL_EXTRA_ARGS must be --feature-gates=exporter.file.nativeCompression --config=file:<the target of the ./otelcol/archive.yaml bind>"
  status=1
fi

section "otel-backend: archive config"

# 5) The archive config ADDS */archive pipelines (it must not replace the
#    image's own traces / metrics / logs ones), one per signal, each taking
#    the otlp receiver's data into a file exporter: metrics unprocessed,
#    logs through the transform of 5b only and traces through the one of
#    5c only. Of the image's own pipelines it sets only the processors of
#    logs (#564) and of traces (#571), so what Loki and Tempo keep goes
#    through the same transform: each of the two holds processors and no
#    other key (receivers or exporters there would replace the image's
#    lists, as the Collector replaces lists when it layers configs), and
#    the list is its transform, then the image's own batch.
#    Every exporter writes newline-delimited OTLP JSON in zstd under
#    /archive as <signal>.jsonl.zst (#527; `zstd -d` gives back what a
#    later Collector's otlpjsonfile receiver reads, with the gate of 4g),
#    keeps one year (#520): max_days 365, the same year as Loki's,
#    and max_backups 0, which keeps every rotated file on this image's
#    Collector (measured, #517; any other count deletes the oldest ones
#    sooner), and max_megabytes an integer in 1..1024. receivers and exporters must be real lists: a string "[otlp]"
#    is not one (Codex review, PR #519).
archive_ok=1
# yq lists keys (and unique values) in document order, so every list is
# sorted before it is compared.
[[ "$(yq -r 'keys | sort | join(",")' "$archive_cfg" 2>/dev/null)" == "exporters,processors,service" ]] || archive_ok=0
[[ "$(yq -r '.service | keys | sort | join(",")' "$archive_cfg" 2>/dev/null)" == "pipelines" ]] || archive_ok=0
[[ "$(yq -r '.service.pipelines | keys | sort | join(",")' "$archive_cfg" 2>/dev/null)" == "logs,logs/archive,metrics/archive,traces,traces/archive" ]] || archive_ok=0
# Each list as "<keys of the pipeline>|<its tag>|<its items' tags>|<items>":
# a string "[a, b]" is not a list, and a list of maps is not one of names.
[[ "$(yq -r '.service.pipelines.logs | (keys | sort | join(",")) + "|" + (.processors | tag) + "|" + ([.processors[] | tag] | unique | join(",")) + "|" + (.processors | join(","))' "$archive_cfg" 2>/dev/null)" \
  == "processors|!!seq|!!str|transform/agent-tool-content,batch" ]] || archive_ok=0
[[ "$(yq -r '.service.pipelines.traces | (keys | sort | join(",")) + "|" + (.processors | tag) + "|" + ([.processors[] | tag] | unique | join(",")) + "|" + (.processors | join(","))' "$archive_cfg" 2>/dev/null)" \
  == "processors|!!seq|!!str|transform/agent-trace-paths,batch" ]] || archive_ok=0
[[ "$(yq -r '.service.pipelines["logs/archive"].processors | (tag) + "|" + ([.[] | tag] | unique | join(",")) + "|" + (. | join(","))' "$archive_cfg" 2>/dev/null)" \
  == "!!seq|!!str|transform/agent-tool-content" ]] || archive_ok=0
[[ "$(yq -r '.service.pipelines["traces/archive"].processors | (tag) + "|" + ([.[] | tag] | unique | join(",")) + "|" + (. | join(","))' "$archive_cfg" 2>/dev/null)" \
  == "!!seq|!!str|transform/agent-trace-paths" ]] || archive_ok=0
if ! bad_pipelines="$(yq -r '.service.pipelines | to_entries | .[] | select(.key != "logs" and .key != "traces")
    | select(((.value | keys | sort | join(",")) != "exporters,receivers" and .key == "metrics/archive")
      or ((.value | keys | sort | join(",")) != "exporters,processors,receivers" and .key != "metrics/archive")
      or (.value.receivers | tag) != "!!seq" or (.value.receivers | length) != 1
      or (.value.receivers[0] | tag) != "!!str" or .value.receivers[0] != "otlp"
      or (.value.exporters | tag) != "!!seq" or (.value.exporters | length) != 1
      or (.value.exporters[0] | tag) != "!!str"
      or (.value.exporters[0] | test("^file/") | not)) | .key' "$archive_cfg" 2>/dev/null)" || [[ -n "$bad_pipelines" ]]; then
  archive_ok=0
fi
used_exporters="$(yq -r '[.service.pipelines[].exporters[]] | unique | sort | join(",")' "$archive_cfg" 2>/dev/null || true)"
[[ -n "$used_exporters" && "$(yq -r '.exporters | keys | sort | join(",")' "$archive_cfg" 2>/dev/null)" == "$used_exporters" ]] || archive_ok=0
if ! bad_exporters="$(yq -r '.exporters | to_entries | .[]
    | select((.key | test("^file/") | not)
      or (.value | keys | sort | join(",")) != "compression,format,path,rotation"
      or (.value.format | tag) != "!!str" or .value.format != "json"
      or (.value.compression | tag) != "!!str" or .value.compression != "zstd"
      or (.value.path | test("^/archive/[a-z]+\\.jsonl\\.zst$") | not)
      or (.value.rotation | keys | sort | join(",")) != "max_backups,max_days,max_megabytes"
      or (.value.rotation.max_days | tag) != "!!int" or .value.rotation.max_days != 365
      or (.value.rotation.max_megabytes | tag) != "!!int"
      or .value.rotation.max_megabytes < 1 or .value.rotation.max_megabytes > 1024
      or (.value.rotation.max_backups | tag) != "!!int" or .value.rotation.max_backups != 0) | .key' "$archive_cfg" 2>/dev/null)" || [[ -n "$bad_exporters" ]]; then
  archive_ok=0
fi
[[ "$(yq -r '[.exporters[].path] | unique | length' "$archive_cfg" 2>/dev/null)" == "3" ]] || archive_ok=0
# Each */archive pipeline writes its own signal's file. The checks above hold
# for any wiring, so swapping the exporters of two pipelines, or the paths of
# two exporters, still passed, while docs/otel-backend.md names the file of
# each signal and reading the archive back picks a file by that name (#579).
# So the pipeline, its exporter and that exporter's path are pinned as one
# row each.
archive_wiring="$(yq -r '. as $root | .service.pipelines | to_entries | .[] | select(.key | test("/archive$"))
    | .key + "|" + (.value.exporters | join(",")) + "|" + ([.value.exporters[] as $e | $root.exporters[$e].path] | join(","))' \
  "$archive_cfg" 2>/dev/null | LC_ALL=C sort || true)"
[[ "$archive_wiring" == "$(printf '%s\n' \
  'logs/archive|file/archive-logs|/archive/logs.jsonl.zst' \
  'metrics/archive|file/archive-metrics|/archive/metrics.jsonl.zst' \
  'traces/archive|file/archive-traces|/archive/traces.jsonl.zst')" ]] || archive_ok=0
if [[ "$archive_ok" -eq 1 ]]; then
  ok "test passed: the archive config adds one */archive pipeline per signal (logs through the tool-content transform, traces through the trace-paths one, metrics unprocessed), each to its own zstd JSON file under /archive (<signal>.jsonl.zst through file/archive-<signal>) kept for one year, and sets the image's logs and traces processors to their transform then batch"
else
  fail "test failed: the archive config must hold only processors, exporters and the pipelines logs (processors [transform/agent-tool-content, batch] and no other key), traces (processors [transform/agent-trace-paths, batch] and no other key) and three */archive ones (otlp -> one file exporter each, as lists; logs/archive with processors [transform/agent-tool-content], traces/archive with processors [transform/agent-trace-paths], metrics/archive with none), with json files in zstd under /archive (each */archive pipeline writing its own signal: <signal>/archive -> file/archive-<signal> -> /archive/<signal>.jsonl.zst), rotation by size (max_megabytes an integer in 1..1024), max_days 365 and max_backups 0"
  status=1
fi

# 5b) The logs processor is the transform that drops what the agents put in
#     their tool events before Loki and the archive keep it (#564), after
#     marking the Bash calls the dashboards count (7b). The statements are
#     pinned in order: the marks read tool_input and tool_parameters (the
#     first is cut in a long command, #741), so they come before those go;
#     tool_input, tool_parameters and arguments go from every record,
#     error only from Claude Code's tool_result (api_error keeps the API's
#     message) and output only from Codex's tool_result. A change here is
#     measured again on the image's Collector with synthetic events (the
#     steps are in docs/otel-backend.md). error_mode ignore keeps a record
#     whose statement fails, where propagate would drop the whole payload.
expected_statements='set(log.attributes["command.git_commit"], true) where log.attributes["event.name"] == "tool_result" and log.attributes["tool_name"] == "Bash" and (IsMatch(log.attributes["tool_input"], "git( -C [^ ]+)? commit") or IsMatch(log.attributes["tool_parameters"], "git( -C [^ ]+)? commit"))
set(log.attributes["command.gh_pr_create"], true) where log.attributes["event.name"] == "tool_result" and log.attributes["tool_name"] == "Bash" and (IsMatch(log.attributes["tool_input"], "gh pr create") or IsMatch(log.attributes["tool_parameters"], "gh pr create"))
set(log.attributes["command.gh_pr_merge"], true) where log.attributes["event.name"] == "tool_result" and log.attributes["tool_name"] == "Bash" and (IsMatch(log.attributes["tool_input"], "gh pr merge") or IsMatch(log.attributes["tool_parameters"], "gh pr merge"))
delete_key(log.attributes, "error") where log.attributes["event.name"] == "tool_result"
delete_key(log.attributes, "output") where log.attributes["event.name"] == "codex.tool_result"
delete_key(log.attributes, "tool_input")
delete_key(log.attributes, "tool_parameters")
delete_key(log.attributes, "arguments")'
transform_ok=1
[[ "$(yq -r '.processors | keys | sort | join(",")' "$archive_cfg" 2>/dev/null)" == "transform/agent-tool-content,transform/agent-trace-paths" ]] || transform_ok=0
[[ "$(yq -r '.processors["transform/agent-tool-content"] | keys | sort | join(",")' "$archive_cfg" 2>/dev/null)" == "error_mode,log_statements" ]] || transform_ok=0
[[ "$(yq -r '.processors["transform/agent-tool-content"].error_mode | (tag) + "|" + .' "$archive_cfg" 2>/dev/null)" == "!!str|ignore" ]] || transform_ok=0
[[ "$(yq -r '.processors["transform/agent-tool-content"].log_statements | (tag) + "|" + ([.[] | tag] | unique | join(","))' "$archive_cfg" 2>/dev/null)" == "!!seq|!!str" ]] || transform_ok=0
[[ "$(yq -r '.processors["transform/agent-tool-content"].log_statements[]' "$archive_cfg" 2>/dev/null)" == "$expected_statements" ]] || transform_ok=0
if [[ "$transform_ok" -eq 1 ]]; then
  ok "test passed: the logs processor marks the counted Bash calls, then drops tool_input, tool_parameters, arguments and the tool events' error and output, keeping a record whose statement fails"
else
  fail "test failed: the processors must be exactly transform/agent-tool-content and transform/agent-trace-paths, the first with error_mode ignore and exactly the pinned log_statements, in order (marks first, then the deletes)"
  status=1
fi

# 5c) The traces processor drops the span attribute cwd (#571): the path a
#     Codex span worked in, under the home directory and naming the
#     repository (Codex's run_sampling_request spans carry it; in the
#     archive, no other trace attribute held a path of this Mac). It goes
#     from every span, and is the only statement. It is its own transform,
#     so 5b's logs one stays as #564 pinned it. A change here is measured
#     again on the image's Collector with a synthetic trace (the steps are
#     in docs/otel-backend.md).
trace_transform_ok=1
[[ "$(yq -r '.processors["transform/agent-trace-paths"] | keys | sort | join(",")' "$archive_cfg" 2>/dev/null)" == "error_mode,trace_statements" ]] || trace_transform_ok=0
[[ "$(yq -r '.processors["transform/agent-trace-paths"].error_mode | (tag) + "|" + .' "$archive_cfg" 2>/dev/null)" == "!!str|ignore" ]] || trace_transform_ok=0
[[ "$(yq -r '.processors["transform/agent-trace-paths"].trace_statements | (tag) + "|" + ([.[] | tag] | unique | join(","))' "$archive_cfg" 2>/dev/null)" == "!!seq|!!str" ]] || trace_transform_ok=0
[[ "$(yq -r '.processors["transform/agent-trace-paths"].trace_statements[]' "$archive_cfg" 2>/dev/null)" == 'delete_key(span.attributes, "cwd")' ]] || trace_transform_ok=0
if [[ "$trace_transform_ok" -eq 1 ]]; then
  ok "test passed: the traces processor drops the span attribute cwd and nothing else, keeping a span whose statement fails"
else
  fail "test failed: transform/agent-trace-paths must have error_mode ignore and exactly one trace_statement, delete_key(span.attributes, \"cwd\")"
  status=1
fi

section "otel-backend: Grafana dashboards"

# 6) The provider serves the bound dashboards directory and refuses UI
#    edits (the JSON in dotfiles is the source of truth). providers must be
#    a list of exactly one object: a map of the same entries enumerates the
#    same values under .providers[] (Codex review, PR #519).
dash_target="$(yq -r '.services.lgtm.volumes[] | select(tag == "!!map" and .source == "./grafana/dashboards") | .target' "$managed" 2>/dev/null | head -n 1)"
provider_target="$(yq -r '.services.lgtm.volumes[] | select(tag == "!!map" and .source == "./grafana/provisioning/agents.yaml") | .target' "$managed" 2>/dev/null | head -n 1)"
if [[ -n "$dash_target" && "$provider_target" == /otel-lgtm/grafana/conf/provisioning/dashboards/*.yaml \
  && "$(yq -r '(.providers | tag) + "|" + (.providers | length | tostring) + "|" + ([.providers[] | tag] | unique | join(","))' "$provider_cfg" 2>/dev/null)" == "!!seq|1|!!map" \
  && "$(yq -r '[.providers[] | .options.path] | join(",")' "$provider_cfg" 2>/dev/null)" == "$dash_target" \
  && "$(yq -r '[.providers[] | (.allowUiUpdates | tostring)] | unique | join(",")' "$provider_cfg" 2>/dev/null)" == "false" ]]; then
  ok "test passed: the dashboard provider is bound into Grafana's provisioning, serves the bound dashboards and refuses UI edits"
else
  fail "test failed: the provider must be bound into /otel-lgtm/grafana/conf/provisioning/dashboards/, be a list of one object, point at the ./grafana/dashboards bind target and set allowUiUpdates: false"
  status=1
fi

# 7) Each dashboard is one JSON object (jq, as strict_json_object: yq's JSON
#    reader accepts a trailing comma), keeps its uid (links and bookmarks
#    use it; each differs, as Grafana needs), and every datasource
#    reference anywhere in it (panels, queries, variables) is an object
#    naming one of the bundled datasources by its provisioned uid: a bare
#    string (a datasource name) is refused, not skipped (Codex review, PR
#    #519). Every panel that queries names one: a row and a text panel
#    (the notes at the top of the #541 dashboards) do not query. Grafana's
#    server-side expressions (__expr__) and the mixed datasource are not
#    bundled datasources, so a ratio is divided inside one query (#541).
for dash_case in "${dashboard_cases[@]}"; do
  dash_file="$personal_root/home/$dashboards_rel/${dash_case%% *}"
  dash_uid="${dash_case##* }"
  if strict_json_object "$dash_file" \
    && [[ "$(jq -r '.uid' "$dash_file")" == "$dash_uid" ]] \
    && [[ "$(jq -r '[.. | objects | select(has("datasource")) | .datasource | if type == "object" then (.uid // "<none>") else "<\(type)>" end] | map(select(. != "loki" and . != "prometheus" and . != "tempo")) | length' "$dash_file")" == "0" ]] \
    && [[ "$(jq -r '[.panels[] | select(.type != "row" and .type != "text") | .datasource.uid] | map(select(. == null)) | length' "$dash_file")" == "0" ]]; then
    ok "test passed: ${dash_case%% *} is a strict JSON object with uid $dash_uid, on the loki / prometheus / tempo datasources only"
  else
    fail "test failed: ${dash_case%% *} must be one strict JSON object with uid $dash_uid whose every datasource is an object with uid loki, prometheus or tempo"
    status=1
  fi
done
#    The provider serves every file in the bound directory, so the render
#    holds exactly the dashboards of dashboard_cases: a new one must be
#    listed there too.
dash_listing="$(cd "$personal_root/home/.config/otel-lgtm/grafana/dashboards" && ls -A | LC_ALL=C sort | tr '\n' ' ')"
if [[ "$dash_listing" == "$dashboard_listing" ]]; then
  ok "test passed: the bound dashboards directory holds exactly the listed dashboards ($dashboard_listing)"
else
  fail "test failed: the bound dashboards directory holds $dash_listing, not $dashboard_listing"
  status=1
fi

# 7b) The Collector drops tool_input, tool_parameters and arguments (5b), so
#     a query reads them only to count the data Loki kept from before that
#     (#564, up to a year), always with the transform's mark beside it:
#     each read of tool_input is one of the three counts below, as written,
#     and no query reads tool_parameters or arguments (a line_format of
#     {{.tool_input}} is a read too). There must be such counts to check,
#     so the rule cannot pass by losing them.
count_forms=(
  'tool_input=~".*git commit.*" or command_git_commit="true"'
  'tool_input=~".*gh pr create.*" or command_gh_pr_create="true"'
  'tool_input=~".*gh pr merge.*" or command_gh_pr_merge="true"'
)
reads_bad=""
form_counts=(0 0 0)
for dash_case in "${dashboard_cases[@]}"; do
  dash_file="$personal_root/home/$dashboards_rel/${dash_case%% *}"
  left="$(jq -r --arg f1 "${count_forms[0]}" --arg f2 "${count_forms[1]}" --arg f3 "${count_forms[2]}" \
    '[.. | objects | select(has("expr")) | .expr | strings
      | split($f1) | join("") | split($f2) | join("") | split($f3) | join("")
      | select(test("tool_input|tool_parameters|arguments"))] | length' "$dash_file" 2>/dev/null || echo x)"
  [[ "$left" == 0 ]] || reads_bad+="${dash_case%% *} "
  for i in 0 1 2; do
    n="$(jq -r --arg f "${count_forms[$i]}" '[.. | objects | select(has("expr")) | .expr | strings | select(contains($f))] | length' "$dash_file" 2>/dev/null || echo 0)"
    form_counts[i]=$(( form_counts[i] + n ))
  done
done
if [[ -z "$reads_bad" && "${form_counts[0]}" -gt 0 && "${form_counts[1]}" -gt 0 && "${form_counts[2]}" -gt 0 ]]; then
  ok "test passed: the dashboards read tool_input only in the commit / PR counts that also take the Collector's marks (${form_counts[0]}, ${form_counts[1]}, ${form_counts[2]}), and never tool_parameters or arguments"
else
  fail "test failed: a dashboard query may read tool_input only as one of the three counts with the command_* mark beside it, and never tool_parameters or arguments (offending: ${reads_bad:-none}; counts found: ${form_counts[*]})"
  status=1
fi

#    The table of Codex runs keeps the 50 heaviest (#741): Loki refuses an
#    answer of more than 500 series, and a week has more runs than that, so
#    the whole table stayed empty. One query reads all four columns and ranks
#    once: ranked per column, runs tied at the 50th place can differ from
#    column to column (Codex review, PR #754). So the table has that one
#    query, written out here, and the pivot that makes its "col" label the
#    columns, heaviest first; and no other query names conversation_id,
#    whatever its spacing.
codex_run='{service_name=~"codex.*"} | event_name="codex.sse_event" | event_kind="response.completed"'
codex_tokens="sum by (conversation_id) (sum_over_time($codex_run | label_format total=\`{{add (int .input_token_count) (int .output_token_count)}}\` | unwrap total [\$__range]))"
runs_want="(label_replace($codex_tokens, \"col\", \"token\", \"\", \"\")"
runs_want+=" or label_replace(sum by (conversation_id) (sum_over_time($codex_run | unwrap output_token_count [\$__range])), \"col\", \"output\", \"\", \"\")"
runs_want+=" or label_replace(sum by (conversation_id) (count_over_time($codex_run [\$__range])), \"col\", \"responses\", \"\", \"\")"
runs_want+=" or label_replace(sum by (conversation_id) (count_over_time({service_name=~\"codex.*\"} | event_name=\"codex.tool_result\" | tool_name!=\"exec\" [\$__range])), \"col\", \"tools\", \"\", \"\"))"
runs_want+=" and on (conversation_id) topk(50, $codex_tokens)"
runs_bad=""
runs_panel="$(jq -c '[.panels[] | select(any(.targets[]?; (.expr // "") | contains("conversation_id")))]' \
  "$personal_root/home/$dashboards_rel/sessions.json" 2>/dev/null || true)"
jq -e --arg want "$runs_want" 'length == 1 and .[0].type == "table"
  and (.[0].targets | length == 1 and .[0].expr == $want and .[0].queryType == "instant" and .[0].refId == "A")' \
  <<< "$runs_panel" >/dev/null 2>&1 || runs_bad+="query "
jq -e '.[0].transformations
  | (map(.id) | index("groupingToMatrix")) as $pivot | (map(.id) | index("organize")) as $names
  | $pivot != null and $names != null and $pivot < $names
    and .[$pivot].options == {columnField: "col", rowField: "conversation_id", valueField: "Value #A", emptyValue: "null"}
    and (.[$names].options.indexByName == {"conversation_id\\col": 0, token: 1, output: 2, responses: 3, tools: 4})
    and .[$names].options.renameByName.token == "token (全部)"
    and (.[-1] | .id == "sortBy" and .options.sort == [{field: "token (全部)", desc: true}])' \
  <<< "$runs_panel" >/dev/null 2>&1 || runs_bad+="pivot "
runs_reads=0
for dash_case in "${dashboard_cases[@]}"; do
  n="$(jq '[.. | objects | select(has("expr")) | .expr | strings | select(contains("conversation_id"))] | length' \
    "$personal_root/home/$dashboards_rel/${dash_case%% *}" 2>/dev/null || echo 99)"
  runs_reads=$(( runs_reads + n ))
done
[[ "$runs_reads" -eq 1 ]] || runs_bad+="reads=$runs_reads "
if [[ -z "$runs_bad" ]]; then
  ok "test passed: the table of Codex runs reads its four columns in one query, for 50 runs ranked once, and is the only one per run"
else
  printf '%s\n' "$runs_panel" >&2
  fail "test failed: the table of Codex runs must be the one query that ranks its 50 runs once, pivoted on \"col\" and sorted by tokens, with no other query per run (wrong: $runs_bad; #741)"
  status=1
fi

#    A daily panel (interval 1d) counts one Japan-time day per point: its
#    window is [1d] offset -15h, which ends at 00:00 JST after the point's
#    UTC midnight, so today's partial day is the last point. A window of
#    $__interval aligns to UTC midnight and leaves today out until 09:00
#    JST the next day (found while building #541). Points still sit on
#    UTC midnights, so between 00:00 and 09:00 JST today's point lies
#    after "now": a dashboard with daily panels ends its default range at
#    the end of today (now/d) in Asia/Tokyo, the zone the offset assumes
#    (Codex review, PR #543). There must be daily panels to check, so the
#    rule cannot pass by losing them.
#    Every range window of a daily expr is checked, not just one (#589): a
#    ratio has several, and one missing offset left the others to pass the
#    old "contains [1d] offset -15h" test. The windows are the [...] outside
#    the quoted strings (double, single or backtick, removed in one
#    left-to-right pass so a quote inside another kind of string is not
#    taken as a delimiter: a regex such as "git( -C [^ ]+)?" has brackets
#    too). Each is [1d] with offset exactly -15h (-15h30m is not).
daily_panels=0
daily_bad=""
for dash_case in "${dashboard_cases[@]}"; do
  dash_file="$personal_root/home/$dashboards_rel/${dash_case%% *}"
  n="$(jq -r '[.panels[] | select(.interval == "1d")] | length' "$dash_file" 2>/dev/null || echo x)"
  bad="$(jq -r '[.panels[] | select(.interval == "1d") | .targets[] | (.expr // "")
      | gsub("\"(\\\\.|[^\"\\\\])*\"|\u0027(\\\\.|[^\u0027\\\\])*\u0027|`[^`]*`"; "\"\"") as $s
      | select(test("\\$__interval")
        or (([$s | match("\\[[^\\]]*\\]"; "g")] | length) as $windows
          | ([$s | match("\\[1d\\] offset -15h(?![0-9A-Za-z])"; "g")] | length) as $daily
          | $windows == 0 or $windows != $daily))] | length' "$dash_file" 2>/dev/null || echo x)"
  zone_end="$(jq -r '"\(.timezone) \(.time.to)"' "$dash_file" 2>/dev/null || echo x)"
  if [[ "$n" == x || "$bad" != 0 ]] || [[ "$n" != 0 && "$zone_end" != "Asia/Tokyo now/d" ]]; then
    daily_bad+="${dash_case%% *} "
  else
    daily_panels=$((daily_panels + n))
  fi
done
if [[ -z "$daily_bad" && "$daily_panels" -gt 0 ]]; then
  ok "test passed: every daily panel ($daily_panels) counts Japan-time days: each range window is [1d] offset -15h, on dashboards in Asia/Tokyo that end at now/d"
else
  fail "test failed: every range window of a daily panel must be [1d] offset -15h, never \$__interval, on a dashboard in Asia/Tokyo ending at now/d (offending: ${daily_bad:-none}; daily panels found: $daily_panels)"
  status=1
fi

#    A counter of Claude Code's metrics is read only as increase(): the
#    collector restarts a series' count when it loses its state, so the
#    largest value of a series dropped what came before a restart, and the
#    lines of 30 days showed 78,827 of 304,553 (#816). A total is over the
#    range shown; a daily panel's window is checked above. And Codex's outer
#    exec is left out wherever its tools are put into kinds: the tools it
#    runs arrive as events of their own.
count_bad=""
counters=0
kinds=0
for dash_case in "${dashboard_cases[@]}"; do
  dash_file="$personal_root/home/$dashboards_rel/${dash_case%% *}"
  read -r n bad kind kind_bad <<< "$(jq -r '[.panels[] | .targets[]? | (.expr // "")] as $e
    | [.panels[] | (.interval == "1d") as $daily | .targets[]? | (.expr // "")
        | select(contains("claude_code_")) | {expr: ., daily: $daily}] as $c
    | [$e[] | select(contains("codex.tool_result") and contains("label_format kind="))] as $k
    | "\($c | length) \([$c[] | (if .daily then "1d\\] offset -15h" else "\\$__range\\]" end) as $window
        | select(.expr | test("^sum( by \\([a-z_]+\\) )?\\(increase\\(claude_code_[a-z_]+(\\{[^{}]*\\})?\\[" + $window + "\\)\\)$") | not)] | length) \($k | length) \([$k[] | select(contains("| tool_name!=\"exec\" |") | not)] | length)"' \
    "$dash_file" 2>/dev/null || echo 'x x x x')"
  if [[ "$bad" != 0 || "$kind_bad" != 0 ]]; then
    count_bad+="${dash_case%% *} "
  else
    counters=$((counters + n))
    kinds=$((kinds + kind))
  fi
done
if [[ -z "$count_bad" && "$counters" -gt 0 && "$kinds" -gt 0 ]]; then
  ok "test passed: every panel on Claude Code's metrics ($counters) sums increase() over the range shown or its day, and Codex's tools put into kinds ($kinds) leave the outer exec out"
else
  fail "test failed: a panel on Claude Code's metrics must sum increase() of one counter, over \$__range or its day, and Codex's tools put into kinds must leave the outer exec out (offending: ${count_bad:-none}; found: $counters counters, $kinds kinds)"
  status=1
fi

#    A stacked panel that shows both Codex's output and reasoning tokens
#    must stack output minus reasoning: reasoning_token_count is part of
#    output_token_count, so stacking both counted the reasoning twice
#    (#588). Every target there that unwraps output_token_count subtracts
#    a sum that unwraps reasoning_token_count ("- sum ... unwrap
#    reasoning_token_count"). One grouped by a label ("sum by (...)") must
#    also fall back to the output alone ("... or sum by (...) (... unwrap
#    output_token_count"): a group whose interval has no reasoning value
#    has no right-hand series, and the subtraction alone drops its point.
#    There must be such a panel to check, so the rule cannot pass by losing
#    them.
stack_panels=0
stack_bad=""
for dash_case in "${dashboard_cases[@]}"; do
  dash_file="$personal_root/home/$dashboards_rel/${dash_case%% *}"
  counts="$(jq -r '[.panels[] | select(.targets != null)
      | select((.fieldConfig.defaults.custom.stacking.mode // "none") != "none")
      | [.targets[] | (.expr // "")] as $exprs
      | select(($exprs | any(test("unwrap reasoning_token_count"))) and ($exprs | any(test("unwrap output_token_count"))))
      | [$exprs[] | select(test("unwrap output_token_count"))
        | select((test("- *sum( by \\([^)]*\\))? \\(sum_over_time\\([^\\[]*unwrap reasoning_token_count") | not)
          or (test("sum by \\(") and (test("\\) or sum by \\([^)]*\\) \\(sum_over_time\\([^\\[]*unwrap output_token_count") | not)))]
      | length]
    | "\(length) \(map(select(. > 0)) | length)"' "$dash_file" 2>/dev/null || echo "x x")"
  if [[ "${counts#* }" != 0 ]]; then
    stack_bad+="${dash_case%% *} "
  elif [[ "${counts%% *}" != x ]]; then
    stack_panels=$((stack_panels + ${counts%% *}))
  fi
done
if [[ -z "$stack_bad" && "$stack_panels" -gt 0 ]]; then
  ok "test passed: the stacked panels with Codex's output and reasoning tokens ($stack_panels) stack output minus reasoning (with the output as the fallback where grouped), so reasoning is not counted twice"
else
  fail "test failed: a stacked panel with Codex's reasoning tokens must subtract them from output, and fall back to the output where grouped by a label (offending: ${stack_bad:-none}; such panels found: $stack_panels)"
  status=1
fi

# 8) Modes under the stock umask pinned above: files 0644 in 0755 directories.
modes_ok=1
for rel in "$managed_rel" "$archive_rel" "$provider_rel" "$lima_override_rel" "${dashboard_rels[@]}"; do
  [[ "$(file_mode "$personal_root/home/$rel")" == "644" ]] || modes_ok=0
done
for rel in .config/otel-lgtm .config/otel-lgtm/otelcol .config/otel-lgtm/grafana .config/otel-lgtm/grafana/provisioning .config/otel-lgtm/grafana/dashboards .colima/_lima .colima/_lima/_config; do
  [[ "$(file_mode "$personal_root/home/$rel")" == "755" ]] || modes_ok=0
done
if [[ "$modes_ok" -eq 1 ]]; then
  ok "test passed: the module's files are 0644 in 0755 directories"
else
  fail "test failed: expected the module's files 0644 and their directories 0755"
  status=1
fi

exit "$status"
