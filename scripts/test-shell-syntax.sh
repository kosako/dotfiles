#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"

require_yq
command -v zsh >/dev/null || { fail "zsh is required for syntax gate tests"; exit 1; }

fixture="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-shell-syntax.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/scripts"

# Exercise the actual CI commands: multiple operands to shell -n parse only
# the first file, and a valid final file must not hide an earlier failure
# (#211).
# The bash32 job keeps its own copy of the bash check (the only place the
# 3.2 parser reads every script), so it is pinned the same way.
workflow="$DOTFILES_ROOT/.github/workflows/validate.yml"
for gate in bash zsh bash32; do
  case "$gate" in
    bash)
      job=validate
      step="bash syntax check"
      files=(scripts/a.sh scripts/b.sh scripts/c.sh)
      ;;
    zsh)
      job=validate
      step="zsh syntax check (managed shell files)"
      files=(dot_zshenv dot_zshrc dot_zprofile)
      ;;
    bash32)
      job=bash32
      step="bash syntax check (bash 3.2)"
      files=(scripts/a.sh scripts/b.sh scripts/c.sh)
      ;;
  esac
  check="$(JOB="$job" STEP="$step" yq -r '.jobs[strenv(JOB)].steps[] | select(.name == strenv(STEP)) | .run' "$workflow")"
  [[ -n "$check" && "$check" != "null" ]] || { fail "missing CI syntax step: $job / $step"; exit 1; }
  for file in "${files[@]}"; do
    printf ':\n' > "$fixture/$file"
  done
  if ! (cd "$fixture" && bash -e -c "$check"); then
    fail "$gate syntax gate rejected valid files"
    exit 1
  fi
  for file in "${files[@]}"; do
    printf 'if then\n' > "$fixture/$file"
    if (cd "$fixture" && bash -e -c "$check") >/dev/null 2>&1; then
      fail "$gate syntax gate missed invalid $file"
      exit 1
    fi
    printf ':\n' > "$fixture/$file"
    ok "$gate syntax gate rejects invalid $file"
  done
done

# CI wiring: the suite list is kept by hand in the validate job's tests
# step (its SUITES) and the render job's steps, the bash32 job's matrix,
# docs/github-workflow.md and scripts/. A suite left out of the bash32
# matrix silently loses its /bin/bash 3.2 run (the contract in
# scripts/README.md), so the lists must stay equal. Per job, not as one
# union: test-npmrc runs in both jobs (and in both bash32 groups), and
# dropping it from one of them must still show. A suite cut into parts
# (NAME_parts=N in test-NAME.sh: test-doctor, test-policy) runs in each of
# them whole once, or as each part 1..N once (#456, #694); in the bash32
# groups other than render, as its parts.
wiring="$fixture/wiring"
mkdir -p "$wiring"
wiring_failed=0

# suites_of_job JOB [WORKFLOW] — the ./scripts/test-*.sh the job's run steps
# call: a run line whose command is the suite. A commented-out call does not
# run, so it must not count (the compares below would pass while CI skips it).
# Nor does a step with an `if:`: it may not run (#722), and the runner step
# below is held to no `if:` the same way.
suites_of_job() {
  J="$1" yq -r '.jobs[strenv(J)].steps[] | select(has("if") | not) | .run // ""' "${2:-$workflow}" \
    | awk '$1 ~ /^\.\/scripts\/test-[a-z0-9-]+\.sh$/ { print $1 }' \
    | sed 's|^\./scripts/||' | LC_ALL=C sort
}

# spec_words — the words of a suite list on stdin (a step's env.SUITES, a
# matrix entry's suites), one per line: SUITE or SUITE@PART as given, any
# other word as "?WORD", so a check below fails on it instead of skipping
# it (a "#" does not comment anything out of the runner's argument list).
spec_words() {
  tr -s ' \t' '\n\n' | awk 'NF { if ($0 ~ /^test-[a-z0-9-]+\.sh(@[1-9][0-9]*)?$/) print; else print "?" $0 }' \
    | LC_ALL=C sort
}

# runner_suites_of_job JOB [WORKFLOW] — the suite list of the job's steps
# that run scripts/ci-run-suites.sh, read from their env.SUITES.
runner_suites_of_job() {
  J="$1" yq -r '.jobs[strenv(J)].steps[] | select((.run // "") | test("ci-run-suites\.sh")) | .env.SUITES // ""' \
    "${2:-$workflow}" | spec_words
}

# calls_inventory FILE — FILE runs test-inventory.sh: a line whose command is
# the call, not a commented-out one.
calls_inventory() {
  grep -Eq '^[[:space:]]*"\$SCRIPT_DIR/test-inventory\.sh"([[:space:]]|$)' "$1"
}

# parts_of SUITE [DIR] — the part count SUITE declares (a line NAME_parts=N
# in test-NAME.sh, NAME with - as _), or nothing when it has no parts.
parts_of() {
  local name="${1#test-}"
  name="${name%.sh}"
  name="${name//-/_}"
  sed -n "s/^${name}_parts=\([1-9][0-9]*\)\$/\1/p" "${2:-$DOTFILES_ROOT/scripts}/$1" 2>/dev/null | head -n 1
}

# runs_once LIST [split] [DIR] — the specs in file LIST (one per line,
# repeats kept) run each suite exactly once: whole once, or, for a suite
# that declares parts, each part 1..N once and not whole; with split, a
# suite that declares parts must run as its parts. Prints one line per
# problem; returns 1 when there is any.
runs_once() {
  local list="$1" mode="${2:-}" dir="${3:-}" suite word whole got want n part bad=0
  if grep -q '^?' "$list"; then
    printf 'not SUITE or SUITE@PART: %s\n' "$(sed -n 's/^?//p' "$list" | tr '\n' ' ')"
    bad=1
  fi
  for suite in $(grep -v '^?' "$list" | sed 's/@.*//' | LC_ALL=C sort -u); do
    n="$(parts_of "$suite" ${dir:+"$dir"})"
    whole="$(grep -cxF -- "$suite" "$list" || true)"
    got=""
    for word in $(grep -E "^${suite//./[.]}@" "$list" | sed 's/^.*@//' | LC_ALL=C sort -n); do
      got+="$word "
    done
    want=""
    if [[ -n "$n" ]]; then
      for ((part = 1; part <= n; part++)); do
        want+="$part "
      done
    fi
    if [[ -z "$n" && -n "$got" ]]; then
      printf '%s: parts %s given, but it declares none\n' "$suite" "${got% }"
      bad=1
    elif [[ -n "$got" && "$whole" -ne 0 ]]; then
      printf '%s: run whole and as parts %s\n' "$suite" "${got% }"
      bad=1
    elif [[ -n "$got" && "$got" != "$want" ]]; then
      printf '%s: parts %s, want each of %s once\n' "$suite" "${got% }" "${want% }"
      bad=1
    elif [[ -z "$got" && "$whole" -ne 1 ]]; then
      printf '%s: run %s times, want once\n' "$suite" "$whole"
      bad=1
    elif [[ -z "$got" && -n "$n" && "$mode" == split ]]; then
      printf '%s: run whole, want its parts %s\n' "$suite" "${want% }"
      bad=1
    fi
  done
  return "$bad"
}

# The readers above against inputs that must not count or must not pass.
printf '%s\n' 'jobs:' '  j:' '    steps:' '      - run: |' '          ./scripts/test-a.sh' \
  '          # ./scripts/test-b.sh' "      - run: '# ./scripts/test-c.sh'" \
  '      - env:' '          SUITES: >-' '            test-d.sh test-e.sh@2' '            #test-f.sh ./scripts/test-g.sh' \
  '        run: exec ./scripts/ci-run-suites.sh $SUITES' \
  '      - env:' '          SUITES: test-h.sh' '        run: ./scripts/other.sh' > "$wiring/commented.yml"
commented_suites="$(suites_of_job j "$wiring/commented.yml" | tr '\n' ' ')"
if [[ "$commented_suites" == "test-a.sh " ]]; then
  ok "CI wiring: a commented-out suite call in a run step is not counted"
else
  fail "CI wiring: suites read from run steps with commented-out calls: '${commented_suites% }', want 'test-a.sh'"
  wiring_failed=1
fi
printf '%s\n' 'jobs:' '  j:' '    steps:' '      - run: ./scripts/test-a.sh' \
  "      - if: \${{ false }}" '        run: ./scripts/test-i.sh' > "$wiring/conditional.yml"
conditional_suites="$(suites_of_job j "$wiring/conditional.yml" | tr '\n' ' ')"
if [[ "$conditional_suites" == "test-a.sh " ]]; then
  ok "CI wiring: a suite called from a step with an if: is not counted"
else
  fail "CI wiring: suites read from steps with an if:: '${conditional_suites% }', want 'test-a.sh'"
  wiring_failed=1
fi
runner_words="$(runner_suites_of_job j "$wiring/commented.yml" | tr '\n' ' ')"
if [[ "$runner_words" == "?#test-f.sh ?./scripts/test-g.sh test-d.sh test-e.sh@2 " ]]; then
  ok "CI wiring: a runner step's SUITES is read word by word, and a word that is no suite is kept as one"
else
  fail "CI wiring: SUITES of the runner steps read as '${runner_words% }', want '?#test-f.sh ?./scripts/test-g.sh test-d.sh test-e.sh@2'"
  wiring_failed=1
fi
printf '%s\n' '# "$SCRIPT_DIR/test-inventory.sh" || miss "x"' > "$wiring/commented.sh"
if calls_inventory "$wiring/commented.sh"; then
  fail "CI wiring: a commented-out test-inventory.sh call is counted as a call"
  wiring_failed=1
else
  ok "CI wiring: a commented-out test-inventory.sh call is not counted"
fi
# runs_once against suites with parts (test-x: 2) and without (test-y).
mkdir -p "$wiring/parts"
printf 'x_parts=2\n' > "$wiring/parts/test-x.sh"
: > "$wiring/parts/test-y.sh"
for runs_case in \
  "ok::test-x.sh test-y.sh" \
  "ok::test-x.sh@2 test-x.sh@1 test-y.sh" \
  "ok:split:test-x.sh@1 test-x.sh@2" \
  "bad:split:test-x.sh" \
  "bad::test-x.sh@1" \
  "bad::test-x.sh@1 test-x.sh@1 test-x.sh@2" \
  "bad::test-x.sh test-x.sh@1 test-x.sh@2" \
  "bad::test-x.sh@1 test-x.sh@2 test-x.sh@3" \
  "bad::test-y.sh@1" \
  "bad::test-y.sh test-y.sh" \
  "bad::test-y.sh #test-x.sh"; do
  runs_want="${runs_case%%:*}"
  runs_mode="${runs_case#*:}"
  runs_list="${runs_mode#*:}"
  runs_mode="${runs_mode%%:*}"
  printf '%s\n' "$runs_list" | spec_words > "$wiring/runs"
  if runs_once "$wiring/runs" "$runs_mode" "$wiring/parts" > /dev/null; then runs_got=ok; else runs_got=bad; fi
  if [[ "$runs_got" == "$runs_want" ]]; then
    ok "CI wiring: runs_once ${runs_mode:-any} on '$runs_list' is $runs_want"
  else
    fail "CI wiring: runs_once ${runs_mode:-any} on '$runs_list' is $runs_got, want $runs_want"
    wiring_failed=1
  fi
done

# bash32_specs render|others — the suite list of the bash32 render group, or
# of every other group.
bash32_specs() {
  G="$1" yq -r '.jobs.bash32.strategy.matrix.include[]
      | select((.group == "render") == (strenv(G) == "render")) | .suites // ""' "$workflow" \
    | spec_words
}

# same_list NAME A B — the sorted lists in files A and B must be equal and
# not empty: a renamed job, group or heading must not compare two empty
# lists as equal.
same_list() {
  local name="$1" a="$2" b="$3"
  if [[ ! -s "$a" || ! -s "$b" ]]; then
    fail "CI wiring: $name: a list is empty (a job, group or heading renamed?)"
    wiring_failed=1
  elif ! diff "$a" "$b" > "$wiring/diff"; then
    fail "CI wiring: $name differ (< the first, > the second):"
    cat "$wiring/diff" >&2
    wiring_failed=1
  else
    ok "CI wiring: $name match"
  fi
}

# runs_once_ok NAME LIST [split] — runs_once on a CI list, as a check.
runs_once_ok() {
  if runs_once "$2" "${3:-}" > "$wiring/runs-why"; then
    ok "CI wiring: $1: each suite runs once${3:+ (a suite with parts as its parts)}"
  else
    fail "CI wiring: $1: a suite does not run exactly once:"
    cat "$wiring/runs-why" >&2
    wiring_failed=1
  fi
}

{ suites_of_job validate; runner_suites_of_job validate; } | LC_ALL=C sort > "$wiring/validate-specs"
{ suites_of_job render; runner_suites_of_job render; } | LC_ALL=C sort > "$wiring/render-specs"
bash32_specs others > "$wiring/bash32-others-specs"
bash32_specs render > "$wiring/bash32-render-specs"
runs_once_ok "the validate job" "$wiring/validate-specs"
runs_once_ok "the render job" "$wiring/render-specs"
runs_once_ok "the bash32 groups other than render" "$wiring/bash32-others-specs" split
runs_once_ok "the bash32 render group" "$wiring/bash32-render-specs"
# The compares below are by suite: a part counts as its suite.
for list in validate render bash32-others bash32-render; do
  sed 's/@.*//' "$wiring/$list-specs" | LC_ALL=C sort -u > "$wiring/$list"
done
LC_ALL=C sort -u "$wiring/validate" "$wiring/render" > "$wiring/ci"
# Only the first ```sh block after the heading is the list: a later block of
# per-change commands repeats test-gitconfig.sh.
awk '$0 == "## 最低限の validation" { s = 1; next } s && $0 == "```sh" { b = 1; next } b && $0 == "```" { exit } b' \
  "$DOTFILES_ROOT/docs/github-workflow.md" \
  | { grep -oE '^\./scripts/test-[a-z0-9-]+\.sh$' || true; } \
  | sed 's|^\./scripts/||' | LC_ALL=C sort -u > "$wiring/docs"
# test-lib.sh is source-only; test-inventory.sh runs inside
# test-install-packages.sh (checked below).
for suite in "$DOTFILES_ROOT"/scripts/test-*.sh; do
  suite="${suite##*/}"
  case "$suite" in
    test-lib.sh | test-inventory.sh) ;;
    *) printf '%s\n' "$suite" ;;
  esac
done | LC_ALL=C sort -u > "$wiring/files"

same_list "validate job and bash32 groups other than render" "$wiring/validate" "$wiring/bash32-others"
same_list "render job and bash32 render group" "$wiring/render" "$wiring/bash32-render"
same_list "CI jobs and docs/github-workflow.md" "$wiring/ci" "$wiring/docs"
same_list "CI jobs and scripts/test-*.sh" "$wiring/ci" "$wiring/files"

# The runner steps run what the lists above hold: in the validate job one
# step, in the bash32 job its tests step, with no `if:`, passing exactly
# $SUITES (in bash32, SUITES and the --jobs count from the matrix entry:
# PARALLEL, so a group's parallel count is the one used), and every bash32
# group has a list and a parallel count (from 1). A step that ran something
# else, or only for some group, would leave the compares above true while
# CI skipped the suites. The call is `exec ./scripts/ci-run-suites.sh`: a
# cancel's SIGINT goes to the step's entry process only, so without exec it
# would not reach the runner, which stops the suites on it.
runner_step_ok() {
  local job="$1" want_env="$2" want_jobs="$3" steps
  steps="$(J="$job" yq -r '[.jobs[strenv(J)].steps[] | select((.run // "") | test("ci-run-suites\.sh"))] | length' "$workflow")"
  [[ "$steps" == 1 ]] || return 1
  J="$job" yq -r '.jobs[strenv(J)].steps[] | select((.run // "") | test("ci-run-suites\.sh"))
      | (has("if") | tostring) + " " + (.env.SUITES // "" | test("^[ \n]*$") | not | tostring)' "$workflow" \
    | grep -qx 'false true' || return 1
  if [[ -n "$want_env" ]]; then
    [[ "$(J="$job" yq -r '.jobs[strenv(J)].steps[] | select((.run // "") | test("ci-run-suites\.sh"))
        | (.env.SUITES // "") + "|" + (.env.PARALLEL // "" | tostring)' "$workflow")" == "$want_env" ]] \
      || return 1
  fi
  # The one line that names the runner starts with exec, its words after
  # the options are exactly $SUITES, and its --jobs count is WANT_JOBS when
  # given.
  J="$job" yq -r '.jobs[strenv(J)].steps[] | select((.run // "") | test("ci-run-suites\.sh")) | .run' "$workflow" \
    | awk -v want_jobs="$want_jobs" '/ci-run-suites\.sh/ {
          calls++
          if ($1 != "exec" || $2 != "./scripts/ci-run-suites.sh") { bad = 1; next }
          for (i = 3; i <= NF; i++) { if ($i == "--jobs" || $i == "-j") { i++; jobs = $i; continue } args = args " " $i }
        }
        END { exit !(calls == 1 && !bad && args == " $SUITES" && (want_jobs == "" || jobs == want_jobs)) }'
}
for runner_job in validate bash32; do
  runner_env="" runner_jobs=""
  if [[ "$runner_job" == bash32 ]]; then
    runner_env='${{ matrix.suites }}|${{ matrix.parallel }}'
    runner_jobs='"$PARALLEL"'
  fi
  if runner_step_ok "$runner_job" "$runner_env" "$runner_jobs"; then
    ok "CI wiring: the $runner_job job runs its suite list through one ci-run-suites.sh step with no if"
  else
    fail "CI wiring: the $runner_job job must have one step, with no if:, that runs exec ./scripts/ci-run-suites.sh on \$SUITES${runner_jobs:+ with --jobs $runner_jobs (SUITES and PARALLEL from the matrix)}"
    wiring_failed=1
  fi
done
bad_groups="$(yq -r '.jobs.bash32.strategy.matrix.include[]
    | select((.suites // "" | test("[^ \n]")) and (.parallel // "" | tostring | test("^[1-9][0-9]*$")) | not) | .group' "$workflow" | tr '\n' ' ')"
if [[ -z "$bad_groups" ]]; then
  ok "CI wiring: every bash32 group has a suite list and a parallel count"
else
  fail "CI wiring: bash32 groups without a suite list or a parallel count from 1: ${bad_groups% }"
  wiring_failed=1
fi

# The checks this workflow reports are the required checks of
# .github/repo-baseline.json (#487, #694): a job or bash32 group renamed or
# dropped leaves a required check that never reports, which every later
# merge then waits on, and a new one must be required as well. A job other
# than bash32 is named after its key, and in a draft PR, where it is skipped,
# differently (#783): a skipped check of the required name would count as a
# pass on GitHub and as a failure in personal-merge-preflight. Any other name
# is listed as it is written, so the compare fails on it.
{
  # shellcheck disable=SC2016 # the literal job name template, not an expansion
  yq -r '.jobs | to_entries | .[] | select(.key != "bash32") | .key + " " + (.value.name // .key)' "$workflow" \
    | while read -r job name; do
        if [[ "$name" == '${{ github.event.pull_request.draft && '"'$job (draft, not run)' || '$job'"' }}' ]]; then
          printf '%s\n' "$job"
        else
          printf '%s named %s\n' "$job" "$name"
        fi
      done
  # shellcheck disable=SC2016 # the literal job name template, not an expansion
  if [[ "$(yq -r '.jobs.bash32.name' "$workflow")" == 'bash32 (${{ matrix.group }})' ]]; then
    yq -r '.jobs.bash32.strategy.matrix.include[].group | "bash32 (" + . + ")"' "$workflow"
  else
    printf '%s\n' "bash32 named $(yq -r '.jobs.bash32.name' "$workflow")"
  fi
} | LC_ALL=C sort > "$wiring/checks"
yq -p json -o yaml -r '.required_checks[]' "$DOTFILES_ROOT/.github/repo-baseline.json" | LC_ALL=C sort > "$wiring/required"
same_list "the checks CI reports and the required_checks of .github/repo-baseline.json" "$wiring/checks" "$wiring/required"

# No job runs in a draft PR, and marking it ready starts them all (#783): a
# job without the `if` takes a runner on every push to a draft.
# shellcheck disable=SC2016 # the literal condition, not an expansion
draft_jobs="$(yq -r '.jobs | to_entries | .[] | .key + " " + (.value.if // "none")' "$workflow" \
  | { grep -vxE '[a-z0-9-]+ \$\{\{ !github\.event\.pull_request\.draft \}\}' || true; } | sed 's/ .*//' | tr '\n' ' ')"
if [[ -z "$draft_jobs" ]]; then
  ok "CI wiring: no job runs in a draft PR"
else
  fail "CI wiring: jobs without exactly 'if: \${{ !github.event.pull_request.draft }}': ${draft_jobs% }"
  wiring_failed=1
fi

# trigger_is KEY JSON WHAT — the top-level KEY of the workflow is exactly
# JSON. Whole, since what is added matters as much as what is dropped: a
# branches or paths filter leaves a PR without its required checks.
trigger_is() {
  local got
  got="$(K="$1" yq -o json -I 0 '.[strenv(K)]' "$workflow")"
  if [[ "$got" == "$2" ]]; then
    ok "CI wiring: $3"
  else
    fail "CI wiring: $1 of the workflow is $got, want $2 ($3)"
    wiring_failed=1
  fi
}
# Naming any type replaces the default three, so they are listed with
# ready_for_review, without which nothing runs on the commit that was reviewed.
trigger_is on \
  '{"pull_request":{"types":["opened","reopened","synchronize","ready_for_review"]},"push":{"branches":["main"]}}' \
  "every PR starts the jobs when opened, reopened, pushed to or marked ready, and so does a push to main"
# A run cancelled at the commit that is merged leaves cancelled checks there,
# and personal-merge-preflight wants every check of a required name to be a
# success: only a push (synchronize), which brings another commit, cancels,
# and a run that is run again stays out of the PR's group. The two kinds of
# group have their own prefix: a branch can be named like a run's ID.
# shellcheck disable=SC2016 # the literal expressions, not expansions
trigger_is concurrency \
  '{"group":"${{ github.workflow }}-${{ github.run_attempt == 1 && github.event.pull_request && format('"'"'pr-{0}'"'"', github.event.pull_request.number) || format('"'"'run-{0}'"'"', github.run_id) }}","cancel-in-progress":"${{ github.event.action == '"'synchronize'"' }}"}' \
  "only a new commit cancels the run still going in a PR, and a rerun is on its own"

# A bash32 step gated on one group (`if: matrix.group == '<group>'`) runs in
# no group once that group is renamed, and the compares above only tell the
# render group from the others: the bash 3.2 parse of every script and
# validate-policy run in the others group alone. Every group a step names
# must be in the matrix.
yq -r '.jobs.bash32.steps[].if // ""' "$workflow" \
  | { grep -oE "matrix\.group == '[a-z0-9-]+'" || true; } \
  | sed "s/^matrix\.group == '\(.*\)'\$/\1/" | LC_ALL=C sort -u > "$wiring/step-groups"
yq -r '.jobs.bash32.strategy.matrix.include[].group' "$workflow" | LC_ALL=C sort -u > "$wiring/groups"
unknown_groups="$(LC_ALL=C comm -23 "$wiring/step-groups" "$wiring/groups" | tr '\n' ' ')"
if [[ ! -s "$wiring/step-groups" || ! -s "$wiring/groups" ]]; then
  fail "CI wiring: no bash32 step is gated on a matrix group, or the matrix has no group (renamed?)"
  wiring_failed=1
elif [[ -n "$unknown_groups" ]]; then
  fail "CI wiring: bash32 steps are gated on groups the matrix does not have: ${unknown_groups% }"
  wiring_failed=1
else
  ok "CI wiring: every group a bash32 step is gated on is in the matrix"
fi

if calls_inventory "$DOTFILES_ROOT/scripts/test-install-packages.sh"; then
  ok "CI wiring: test-install-packages.sh runs test-inventory.sh"
else
  fail "CI wiring: test-install-packages.sh no longer runs test-inventory.sh; wire it into CI and the docs"
  wiring_failed=1
fi

if [[ "$wiring_failed" -ne 0 ]]; then
  exit 1
fi

# Every scripts/*.sh (the glob of the CI bash syntax step) starts with
# `#!/usr/bin/env bash`, the source-only libraries included. The agent-tools
# quality-loop hook picks `/bin/bash -O extglob -n` over `/bin/sh -n` by the
# shebang alone (agent-tools#821): a script without one is parsed by sh,
# which cannot read process substitution, so every edit to it reports a
# false syntax error (#663). `|| true` keeps a last line with no newline.
shebang_bad=()
for script in "$DOTFILES_ROOT"/scripts/*.sh; do
  first_line=""
  IFS= read -r first_line < "$script" || true
  [[ "$first_line" == '#!/usr/bin/env bash' ]] || shebang_bad+=("${script##*/}")
done
if [[ "${#shebang_bad[@]}" -eq 0 ]]; then
  ok "every scripts/*.sh starts with #!/usr/bin/env bash"
else
  fail "scripts/*.sh whose first line is not #!/usr/bin/env bash (the quality-loop hook parses them with sh): ${shebang_bad[*]}"
  exit 1
fi

ok "shell syntax gate tests passed"
