#!/usr/bin/env bash
set -euo pipefail

# The pure judgments in lib-policy.sh that doctor's sections use, on fixed
# inputs: no doctor run and no real tool, so it ends in seconds (#565, #761).
# Whether the collected values reach them is for the wiring cases in
# test-doctor.sh.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"
# shellcheck source=scripts/test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

status=0

# check_state NAME WANT FUNCTION [ARG...]
check_state() {
  local name="$1" want="$2" actual
  shift 2
  actual="$("$@")"
  if [[ "$actual" == "$want" ]]; then
    ok "test passed: $name"
  else
    fail "test failed: $name (got: $actual, want: $want)"
    status=1
  fi
}

section "unit: agent-tools check result (#761)"
injection=prompt_injection_static
check_state "a passing check passes" pass agent_tools_check_state manifest_validation pass true 0 0 0
check_state "pass does not depend on the register" pass agent_tools_check_state "$injection" pass null null null ""
check_state "human_review with nothing waiting is reviewed" reviewed agent_tools_check_state "$injection" human_review true 0 0 0
check_state "an entry waiting for review needs attention" attention agent_tools_check_state "$injection" human_review true 1 0 0
check_state "no catalog needs attention (its counts are zero then)" attention agent_tools_check_state "$injection" human_review false 0 0 0
check_state "a missing catalog field needs attention" attention agent_tools_check_state "$injection" human_review null 0 0 0
check_state "a missing review count is not 0" attention agent_tools_check_state "$injection" human_review true null 0 0
check_state "an unreadable review count is not 0" attention agent_tools_check_state "$injection" human_review true "" 0 0
check_state "a stale generated artifact needs attention" attention agent_tools_check_state "$injection" human_review true 0 1 0
check_state "a missing generated count is not 0" attention agent_tools_check_state "$injection" human_review true 0 null 0
check_state "a stale target needs attention" attention agent_tools_check_state "$injection" human_review true 0 0 1
check_state "an unreadable target count is not 0" attention agent_tools_check_state "$injection" human_review true 0 0 ""
check_state "a failing injection check needs attention" attention agent_tools_check_state "$injection" fail true 0 0 0
check_state "a check that did not run needs attention" attention agent_tools_check_state "$injection" not_run true 0 0 0
check_state "human_review of another check needs attention" attention agent_tools_check_state manifest_validation human_review true 0 0 0

section "unit: the step that applies one target (#764)"
step_dir="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-doctor-states.XXXXXX")"
on_suite_exit 'rm -rf "$step_dir"'
mkdir -p "$step_dir/there"
check_state "the parent is there: no -P, which would change its mode" "\$ chezmoi apply $(shell_quote_safe "$step_dir/there/f")" chezmoi_apply_step "$step_dir/there/f"
check_state "the parent is missing" "\$ chezmoi apply -P $(shell_quote_safe "$step_dir/none/f")" chezmoi_apply_step "$step_dir/none/f"
check_state "the parent of one of two is missing: -P for that one only, and a space is quoted" \
  "\$ chezmoi apply $(shell_quote_safe "$step_dir/there/a b") && chezmoi apply -P $(shell_quote_safe "$step_dir/none/f")" \
  chezmoi_apply_step "$step_dir/none/f" "$step_dir/there/a b"
# A targeted step written out by hand would miss the parents, so after
# `$ chezmoi apply` only the end of the string or a comment may follow. The
# one exception names a file that its own first step has just written.
if by_hand="$(grep -n '\$ chezmoi apply' "$SCRIPT_DIR/doctor.sh" "$SCRIPT_DIR/lib-policy.sh" "$SCRIPT_DIR/preflight.sh" \
    | grep -vE "\\$ chezmoi apply(\"|'|   #| ~/\.codex/hooks\.json )")"; then
  printf '%s\n' "$by_hand" >&2
  fail "test failed: every step that applies one target comes from chezmoi_apply_step"
  status=1
else
  ok "test passed: every step that applies one target comes from chezmoi_apply_step"
fi

section "unit: a place in the list of actions that is filled last (#767)"
# slot_list [REASON STEP...] — the list with an action before the place, one
# after it, one that goes first, and this one in it.
slot_list() {
  ACTION_REASONS=()
  ACTION_STEPS=()
  {
    action before b1
    action_slot
    action after a1 a2
    action_first first f1
    action_in_slot "$@"
  } 2>/dev/null
  report_actions | sed -e 1d -e 's/^\[info\] //' -e 's/^        /  /' | tr '\n' '/'
}
check_state "filled" "1. first/  f1/2. before/  b1/3. in it/  s1/  s2/4. after/  a1/  a2/" slot_list "in it" s1 s2
check_state "left empty, it is gone" "1. first/  f1/2. before/  b1/3. after/  a1/  a2/" slot_list

section "unit: what is at a path, and what cannot be told (#767)"
at_dir="$step_dir/at"
mkdir -p "$at_dir/dir" "$at_dir/shut"
: > "$at_dir/file"
: > "$at_dir/shut/file"
ln -s file "$at_dir/link"
ln -s none "$at_dir/dangling"
ln -s loop "$at_dir/loop"
ln -s shut/file "$at_dir/link-shut"
check_state "a file" file path_state "$at_dir/file"
check_state "a link to one" file path_state "$at_dir/link"
check_state "a directory" directory path_state "$at_dir/dir"
check_state "a device" other path_state /dev/null
mkfifo "$at_dir/pipe"
check_state "a pipe, which it does not open" other path_state "$at_dir/pipe"
# state_late PATH — path_state when its first look did not see a file there.
state_late() {
  local first='[[ -f "$1" ]]' body
  body="$(declare -f path_state)"
  [[ "$body" == *"$first"* ]] || { echo "no first look"; return 0; }
  eval "${body%%"$first"*}false${body#*"$first"}"
  path_state "$1"
}
check_state "a file that came after the first look" unknown state_late "$at_dir/file"
check_state "nothing there at any look" absent state_late "$at_dir/none"
check_state "nothing at a path" absent path_state "$at_dir/none"
check_state "nor in a directory that is not there" absent path_state "$at_dir/none/x"
check_state "nothing at the end of a link" absent path_state "$at_dir/dangling"
check_state "a file where a directory should be" absent path_state "$at_dir/file/x"
check_state "a link to itself cannot be told" unknown path_state "$at_dir/loop"
# path_seen PATH — target_unknown's answer in a word.
path_seen() { if target_unknown "$1"; then echo unknown; else echo told; fi; }
check_state "only that is unknown" unknown path_seen "$at_dir/loop"
check_state "a file is told" told path_seen "$at_dir/file"
check_state "and so is a missing one" told path_seen "$at_dir/none"
if [[ "$(id -u)" != "0" ]]; then # root enters it anyway
  chmod 000 "$at_dir/shut"
  check_state "a file in a directory that cannot be entered" unknown path_state "$at_dir/shut/file"
  check_state "one that is not there cannot be told either" unknown path_state "$at_dir/shut/none"
  check_state "a link into such a directory" unknown path_state "$at_dir/link-shut"
  chmod 700 "$at_dir/shut"
fi
chmod 000 "$at_dir/file"
check_state "a file that cannot be read is there" file path_state "$at_dir/file"

section "unit: whether an npmrc names a credential (#767)"
rc_file="$at_dir/npmrc"
printf 'ignore-scripts=true\n' > "$rc_file"
check_state "an npmrc without one" no npmrc_credentials "$rc_file"
: > "$rc_file"
check_state "an empty one" no npmrc_credentials "$rc_file"
printf 'a=b\n//r/:_authToken=x\n# _auth\n_password = y\n' > "$rc_file"
check_state "every line that names one, in a comment too" "yes 3" npmrc_credentials "$rc_file"
check_state "no npmrc names none" no npmrc_credentials "$at_dir/none"
check_state "nor does a directory" no npmrc_credentials "$at_dir/dir"
check_state "a link to itself may" unknown npmrc_credentials "$at_dir/loop"
# rc_grep RC TEXT — the answer with a grep that prints TEXT and exits RC.
rc_grep() {
  local grep_rc="$1" grep_says="$2"
  # shellcheck disable=SC2329
  grep() { printf '%s' "$grep_says"; return "$grep_rc"; }
  npmrc_credentials "$rc_file"
  unset -f grep
}
check_state "a count that failed is no count" unknown rc_grep 2 3
check_state "nor is one that ended with 1" no rc_grep 1 3
check_state "nor a 0 that ended with 0" unknown rc_grep 0 0
check_state "nor no text" unknown rc_grep 0 ""
if [[ "$(id -u)" != "0" ]]; then # root reads it anyway
  chmod 000 "$rc_file"
  check_state "one that cannot be read may name one" unknown npmrc_credentials "$rc_file"
  chmod 600 "$rc_file"
fi

section "unit: the paths of every module, or none of them (#767)"
# paths_seen MODULES_RC PATHS_RC — managed_module_paths with two modules, in
# one line; the list of modules and that of the second one end with these.
paths_seen() {
  local modules_rc="$1" paths_rc="$2" listed
  if listed="$(
    known_modules() { printf 'one\ntwo\n'; return "$modules_rc"; }
    module_paths() {
      [[ "$1" != one ]] || { printf 'a\nb c\n'; return 0; }
      printf 'd\n'
      return "$paths_rc"
    }
    managed_module_paths
  )"; then
    printf '%s\n' "${listed//$'\n'/;}"
  else
    echo failed
  fi
}
check_state "both lists are read" $'one\ta;one\tb c;two\td' paths_seen 0 0
check_state "the list of modules fails after it printed them" failed paths_seen 1 0
check_state "the paths of one module fail after they were printed" failed paths_seen 0 1
# paths_of TEXT — managed_module_paths with a module file that holds TEXT.
paths_of() {
  local MODULES_FILE="$at_dir/modules.yaml"
  printf '%s\n' "$1" > "$MODULES_FILE"
  if managed_module_paths; then echo read; else echo failed; fi
}
check_state "a file without a module lists nothing to look for" failed paths_of ""
check_state "nor does one whose modules have no path" failed paths_of "modules: {no-such-module: {}}"
check_state "a path is listed" $'no-such-module\ta b\nread' paths_of "modules: {no-such-module: {paths: [a b]}}"

section "unit: agent-tools targets that are not deployed (#761)"
check_state "nothing missing" none agent_tools_missing_state 0 0 0
check_state "nothing missing does not depend on the register" none agent_tools_missing_state 0 null 2
check_state "missing with no held-back entry is pending" pending agent_tools_missing_state 3 0 0
check_state "an entry waiting for review makes it mixed" mixed agent_tools_missing_state 3 1 0
check_state "an unsupported entry makes it mixed" mixed agent_tools_missing_state 3 0 1
check_state "a missing review count is neither 0 nor more" uncounted agent_tools_missing_state 3 null 0
check_state "a missing unsupported count is neither 0 nor more" uncounted agent_tools_missing_state 3 0 null
check_state "an unreadable count comes before a held-back entry" uncounted agent_tools_missing_state 3 1 ""
check_state "an empty count is unreadable" unreadable agent_tools_missing_state "" 0 0
check_state "a null count is unreadable" unreadable agent_tools_missing_state null 0 0

section "unit: whether npm waits 7 days before it installs a new version (#443, #767)"
npm_now=1781000000
npm_week=$((npm_now - 7 * 86400))
check_state "current npm: the age, and no source sets before" age npm_wait_verdict 7 null true no "" ""
for npm_age in 0 1 5 6 8 14 70 07 "7 " "" null undefined; do
  check_state "no other age is the wait ('$npm_age')" off npm_wait_verdict "$npm_age" null true no "" ""
done
check_state "an npm not known to enforce the age" npm-too-old npm_wait_verdict 7 null false no "" ""
check_state "nor is one no answer was taken from" npm-too-old npm_wait_verdict 7 null "" no "" ""
check_state "a source sets before to null" before-null npm_wait_verdict 7 null true yes "" ""
check_state "whether one does is not known" before-unknown npm_wait_verdict 7 null true unknown "" ""
check_state "an empty answer to that is not no" before-unknown npm_wait_verdict 7 null true "" "" ""
check_state "older npm: before 7 days ago, the age gone" before npm_wait_verdict null some-date true unknown "$npm_week" "$npm_now"
check_state "also on an npm not known to enforce the age" before npm_wait_verdict null some-date false unknown "$npm_week" "$npm_now"
check_state "the same before beside the age" before npm_wait_verdict 7 some-date true unknown "$npm_week" "$npm_now"
check_state "beside another age, which can replace it" off npm_wait_verdict 1 some-date true unknown "$npm_week" "$npm_now"
check_state "12 hours early is in the window" before npm_wait_verdict null some-date true unknown "$((npm_week - 43200))" "$npm_now"
check_state "a second more is not" off npm_wait_verdict null some-date true unknown "$((npm_week - 43201))" "$npm_now"
check_state "12 hours late is in the window" before npm_wait_verdict null some-date true unknown "$((npm_week + 43200))" "$npm_now"
check_state "a second more is not either" off npm_wait_verdict null some-date true unknown "$((npm_week + 43201))" "$npm_now"
check_state "a before at another time can replace the age" before-other npm_wait_verdict 7 some-date true unknown "$((npm_now - 86400))" "$npm_now"
check_state "so can one that is no date" before-other npm_wait_verdict 7 some-date true unknown "" "$npm_now"
check_state "without a time to compare with there is no window" before-other npm_wait_verdict 7 some-date true unknown "$npm_week" ""
check_state "an empty before is not an unset one" off npm_wait_verdict 7 "" true no "" ""

section "unit: whether what a command printed is a version (#767)"
# version_seen TEXT — version_shaped's answer in a word.
version_seen() { if version_shaped "$1"; then echo version; else echo none; fi; }
check_state "corepack's version" version version_seen 0.34.0
check_state "a version with a tag" version version_seen 11.10.0-pre.1
check_state "no text is no version" none version_seen ""
check_state "nor is a blank line" none version_seen $'\n '
check_state "nor is one number" none version_seen 1
check_state "nor is a message" none version_seen "no version is set for shim: corepack"
check_state "also one that starts with a version" none version_seen "0.34.0 is not installed"

section "unit: what an apply writes from (#764)"
as_home="$step_dir/as-home"
as_src="$step_dir/as src"
mkdir -p "$as_home" "$as_src/below"
# as_git — git in the repository, without the host's config and hooks.
as_git() { env -i PATH="$PATH" HOME="$as_home" GIT_CONFIG_NOSYSTEM=1 git -C "$as_src" -c user.name=t -c user.email=t@example.invalid "$@"; }
# as_says [VAR=value...] DIR — the state of DIR, with these variables.
as_says() (
  export HOME="$as_home"
  while [[ $# -gt 1 ]]; do
    export "${1?}"
    shift
  done
  apply_source_state "$1"
)
as_git init -q --template= -b main
check_state "a branch without a commit" unread as_says "$as_src"
#   git reads the short name HEAD as a tag where the branch has no commit.
as_git switch -q -c other
as_git commit -q --allow-empty -m init
as_git update-ref refs/tags/HEAD HEAD # git tag refuses the name
as_git symbolic-ref HEAD refs/heads/main
check_state "a tag HEAD is not the commit of a main without one" "unread refs/heads/main" \
  eval 'echo "$(as_says "$as_src") $(as_git symbolic-ref HEAD)"'
as_git update-ref -d refs/tags/HEAD
as_git update-ref refs/heads/main refs/heads/other
as_full="$(as_git rev-parse HEAD)"
as_commit="${as_full:0:7}"
as_git config core.abbrev no # git shows the whole id then
check_state "main" "main $as_commit" as_says "$as_src"
check_state "main, from a directory below the top" "main $as_commit" as_says "$as_src/below"
as_git tag main
check_state "main beside a tag of its name" "main $as_commit" as_says "$as_src"
as_git tag -d main > /dev/null
check_state "an exported GIT_DIR names no other repository" "main $as_commit" as_says GIT_DIR="$as_home/none" GIT_WORK_TREE="$as_home" "$as_src"
as_git switch -q -c main-2
check_state "another branch, although its name starts with main" "branch $as_commit main-2" as_says "$as_src"
as_git switch -q -c team/main
check_state "another branch, although its name ends with main" "branch $as_commit team/main" as_says "$as_src"
as_git switch -q --detach
check_state "no branch" "detached $as_commit" as_says "$as_src"
as_git switch -q main
#   Changes that are not committed do not count, and nothing git starts to
#   compare a file runs. The last case is the control: git status starts both.
printf 'f filter=ran\n' > "$as_src/.gitattributes"
printf 'one\n' > "$as_src/f"
as_git add .gitattributes f
as_git commit -q -m f
as_full="$(as_git rev-parse HEAD)"
as_commit="${as_full:0:7}"
as_ran="$step_dir/ran"
printf '#!/bin/sh\ntouch %s\n' "$(shell_quote_safe "$as_ran-fsmonitor")" > "$step_dir/fsmonitor"
chmod +x "$step_dir/fsmonitor"
as_git config filter.ran.clean "touch $(shell_quote_safe "$as_ran-filter"); cat"
as_git config core.fsmonitor "$step_dir/fsmonitor"
printf 'two\n' > "$as_src/f" # of the same size: git tells another one without a look inside
# as_started — which of the two ran since the last call.
as_started() {
  local name
  for name in filter fsmonitor; do [[ ! -e "$as_ran-$name" ]] || printf '%s ' "$name"; done
  rm -f "$as_ran-filter" "$as_ran-fsmonitor"
}
check_state "a changed file" "main $as_commit, started: " eval 'echo "$(as_says "$as_src"), started: $(as_started)"'
as_git status --short > /dev/null 2>&1
check_state "which git status compares, and starts both for" "filter fsmonitor " as_started
as_git config --unset core.fsmonitor
#   Where a ref main can be read, and yet it is not told what an apply writes.
check_state "a git directory is no work tree" unread as_says "$as_src/.git"
check_state "a directory that is no repository" unread as_says "$as_home"
check_state "a file" unread as_says "$as_src/.git/HEAD"
#   Inside this repository, one that git cannot read and passes over: .git
#   without a HEAD, and a link to nothing. The one around it is on main.
mkdir -p "$as_src/broken/.git" "$as_src/broken/sub/deeper" "$as_src/dangling"
ln -s none "$as_src/dangling/.git"
check_state "a repository git cannot read, in one that is on main" unread as_says "$as_src/broken"
check_state "a directory in it" unread as_says "$as_src/broken/sub/deeper"
check_state "a .git that is a link to nothing" unread as_says "$as_src/dangling"
ln -s "$as_src/broken/sub" "$step_dir/as-link"
check_state "a link that leads into it" unread as_says "$step_dir/as-link"
check_state "no answer to where it is, although the current directory is a repository" unread eval 'cd "$as_src" && as_says ""'
check_state "one that is not there" absent as_says "$as_home/none"
if [[ "$(id -u)" != "0" ]]; then # root reads them anyway
  chmod 311 "$as_src"
  check_state "a directory whose names cannot be read" unread as_says "$as_src"
  chmod 600 "$as_src"
  check_state "one behind a directory that cannot be searched is not one that is not there" unread as_says "$as_src/below"
  chmod 755 "$as_src"
fi
#   A commit whose object is gone. git would fetch it from the remote of a
#   partial clone, and starts what this one names for that: nothing may run.
as_object="$as_src/.git/objects/${as_full:0:2}/${as_full:2}"
mv "$as_object" "$step_dir/object"
check_state "a commit that is gone" unread as_says "$as_src"
printf '%s\n' "$as_full" > "$as_src/.git/HEAD"
check_state "a commit that is gone, on no branch" unread as_says "$as_src"
printf 'ref: refs/heads/main\n' > "$as_src/.git/HEAD"
as_git config core.repositoryFormatVersion 1
as_git config extensions.partialClone origin
as_git config remote.origin.promisor true
as_git config remote.origin.url "$as_home"
as_git config remote.origin.uploadPack "touch $(shell_quote_safe "$step_dir/fetched"); false"
check_state "nor one that a partial clone could fetch" "unread, nothing ran" \
  eval 'echo "$(as_says "$as_src"), $([[ -e "$step_dir/fetched" ]] && echo fetched || echo nothing ran)"'
mv "$step_dir/object" "$as_object"
#   A git that fails one question, after it printed an answer. ASK names the
#   question; an old git fails the option that keeps it from fetching.
mkdir "$step_dir/as-bin"
as_real="$(shell_quote_safe "$(command -v git)")"
# as_fails WORD RC — git, but a call with WORD among its arguments ends with
# RC after its answer.
as_fails() {
  printf '#!/bin/sh\ncase " $* " in *" %s "*) %s "$@"; exit %s ;; esac\nexec %s "$@"\n' "$1" "$as_real" "$2" "$as_real" > "$step_dir/as-bin/git"
  chmod +x "$step_dir/as-bin/git"
}
as_fails no-such-word 1
check_state "the git of the next cases answers as git does" "main $as_commit" as_says PATH="$step_dir/as-bin:$PATH" "$as_src"
for as_ask in --is-inside-work-tree --show-cdup symbolic-ref show-ref --short=7 --no-lazy-fetch; do
  as_fails "$as_ask" 129
  check_state "a git that answers and then fails ($as_ask)" unread as_says PATH="$step_dir/as-bin:$PATH" "$as_src"
done
printf '#!/bin/sh\ncase "$*" in *--show-cdup) ;; *) echo true ;; esac\n' > "$step_dir/as-bin/git"
check_state "what is on PATH as git is not git" unread as_says PATH="$step_dir/as-bin:$PATH" "$as_src"

section "unit: git's configuration, as git reads it (#767)"
git_home="$step_dir/git"
# git_says [VAR=value...] FUNCTION [ARG...] — its answer in $git_home, with
# these variables alone.
git_says() (
  unset XDG_CONFIG_HOME ${!GIT_@}
  export HOME="$git_home" GIT_CONFIG_NOSYSTEM=1
  while [[ "$1" == *=* ]]; do
    export "${1?}"
    shift
  done
  "$@"
)
git_new() {
  rm -rf "$git_home"
  mkdir -p "$git_home/.config/git" "$git_home/shut"
}
git_new
main="$git_home/.gitconfig"
second="$git_home/.config/git/config"
check_state "no file at all" ok git_says git_config_state
check_state "and no key" unset git_says git_path_setting core.hooksPath
printf '[alias]\n\tst = status\n' > "$main"
printf '[core]\n\thooksPath = ~/hooks\n' > "$second"
check_state "two files" ok git_says git_config_state
check_state "a key in the second file, its ~ expanded" "path $git_home/hooks" git_says git_path_setting core.hooksPath
check_state "GIT_CONFIG_GLOBAL set to nothing reads neither" unset git_says GIT_CONFIG_GLOBAL= git_path_setting core.hooksPath
check_state "XDG_CONFIG_HOME moves the second" unset git_says XDG_CONFIG_HOME="$git_home/xdg" git_path_setting core.hooksPath
printf '[core]\n\thooksPath = /main\n' > "$main"
check_state "the first file wins over the second" "path /main" git_says git_path_setting core.hooksPath
printf '[core]\n\thooksPath = /system\n\texcludesFile = /system\n' > "$git_home/system"
check_state "a global value wins over a system one" "path /main" git_says GIT_CONFIG_NOSYSTEM= GIT_CONFIG_SYSTEM="$git_home/system" git_path_setting core.hooksPath
check_state "a system value counts" "path /system" git_says GIT_CONFIG_NOSYSTEM= GIT_CONFIG_SYSTEM="$git_home/system" git_path_setting core.excludesFile
printf '[core]\n\thooksPath =\n' > "$main"
check_state "a key set to nothing is not an unset one" empty git_says git_path_setting core.hooksPath
printf '[core]\n\thooksPath\n' > "$main"
check_state "a key without a value" error git_says git_path_setting core.hooksPath
printf '[core]\n\thooksPath = ~no-such-user-767/hooks\n' > "$main"
check_state "a ~user that is not there" error git_says git_path_setting core.hooksPath
check_state "leaves the rest readable" ok git_says git_config_state
printf '[core\n' > "$main"
check_state "a syntax error" error git_says git_config_state
check_state "takes every key with it, also one the other file sets" error git_says git_path_setting core.excludesFile
check_state "no git on PATH" none git_says PATH="$git_home" git_config_state
check_state "no git on PATH is not an unset key" error git_says PATH="$git_home" git_path_setting core.hooksPath
mkdir "$git_home/bin"
printf '#!/bin/sh\necho no developer tools >&2\nexit 1\n' > "$git_home/bin/git"
chmod +x "$git_home/bin/git"
check_state "a git that does not run" norun git_says PATH="$git_home/bin" git_config_state
check_state "answers no key" error git_says PATH="$git_home/bin" git_path_setting core.hooksPath
#   One that ends with 0 and prints no version is not git.
for git_body in 'exit 0' 'echo no developer tools' 'echo git version' 'echo git version 2.54.0; exit 1'; do
  printf '#!/bin/sh\n%s\n' "$git_body" > "$git_home/bin/git"
  check_state "nor does one that gives no version ($git_body)" norun git_says PATH="$git_home/bin" git_config_state
done
# With -C / git would read another file than it does where it runs.
check_state "a relative GIT_CONFIG_GLOBAL" "relative GIT_CONFIG_GLOBAL" git_says GIT_CONFIG_GLOBAL=system git_config_state
check_state "a relative XDG_CONFIG_HOME" "relative XDG_CONFIG_HOME" git_says XDG_CONFIG_HOME=.config git_config_state
check_state "a relative GIT_CONFIG_SYSTEM" "relative GIT_CONFIG_SYSTEM" git_says GIT_CONFIG_SYSTEM=system git_config_state
check_state "a relative place answers no key" error git_says XDG_CONFIG_HOME=.config git_path_setting core.hooksPath
rm -f "$main"
ln -s "$git_home/none" "$main"
check_state "a link to nothing is no file" ok git_says git_config_state
check_state "nor is one where a directory should be" ok git_says XDG_CONFIG_HOME="$git_home/system" git_config_state
# setting_is SETTING PATH — git_path_setting_is' answer in a word.
setting_is() { if git_path_setting_is "$1" "$2"; then echo same; else echo other; fi; }
ln -s "$git_home/system" "$git_home/alias"
check_state "a setting spelled as the path" same setting_is "path /none/x" /none/x
check_state "a setting that names the same file" same setting_is "path $git_home/alias" "$git_home/system"
check_state "a setting that names another" other setting_is "path $git_home/system" "$git_home/none"
check_state "an unset key names nothing" other setting_is unset "$git_home/system"
# git takes a relative one from each repository, not from where doctor runs.
cd "$git_home"
check_state "a relative setting names no one file" other setting_is "path system" "$git_home/system"
cd "$OLDPWD"
if [[ "$(id -u)" != "0" ]]; then # root reads them anyway
  # A global file git may not read is skipped without a word and with exit 0.
  git_new
  printf '[core]\n\thooksPath = /shut\n' > "$main"
  chmod 000 "$main"
  check_state "a file git may not read" "shut $main" git_says git_config_state
  check_state "leaves every key unknown" error git_says git_path_setting core.hooksPath
  check_state "GIT_CONFIG_GLOBAL set to nothing leaves it out" ok git_says GIT_CONFIG_GLOBAL= git_config_state
  printf '[core]\n\thooksPath = /other\n' > "$git_home/other"
  check_state "and so does another file" "path /other" git_says GIT_CONFIG_GLOBAL="$git_home/other" git_path_setting core.hooksPath
  check_state "that git may not read" "shut $main" git_says GIT_CONFIG_GLOBAL="$main" git_config_state
  rm -f "$main"
  printf '[core]\n\thooksPath = /shut\n' > "$second"
  chmod 000 "$second"
  check_state "the second file" "shut $second" git_says git_config_state
  chmod 000 "$git_home/.config/git"
  check_state "the directory of the second" "shut $second" git_says git_config_state
  chmod 700 "$git_home/.config/git"
  rm -f "$second"
  mkdir -p "$git_home/xdg/git"
  : > "$git_home/xdg/git/config"
  chmod 000 "$git_home/xdg/git/config"
  check_state "the second in XDG_CONFIG_HOME" "shut $git_home/xdg/git/config" git_says XDG_CONFIG_HOME="$git_home/xdg" git_config_state
  : > "$git_home/shut/f"
  ln -s shut/f "$main"
  chmod 000 "$git_home/shut"
  check_state "a link into a directory that cannot be entered" "shut $main" git_says git_config_state
  # gate_script PATH — git_hook_gate_script_armable's exit status.
  gate_script() { local rc=0; git_hook_gate_script_armable "$1" || rc=$?; echo "$rc"; }
  check_state "nor does it leave a gate script unarmed for certain" 2 gate_script "$main"
  check_state "as one that is not there is" 1 gate_script "$git_home/none"
  rm -f "$main"
  # A system or an included file it may not read stops git with an error.
  check_state "a system file git may not read" error git_says GIT_CONFIG_NOSYSTEM= GIT_CONFIG_SYSTEM="$git_home/xdg/git/config" git_config_state
  printf '[include]\n\tpath = shut/f\n' > "$main"
  check_state "an included file git may not read" error git_says git_config_state
  chmod 700 "$git_home/shut"
fi

section "unit: a file that git would wait for (#787)"
# status_of COMMAND... — its exit status.
status_of() { local rc=0; "$@" > /dev/null 2>&1 || rc=$?; echo "$rc"; }
check_state "a program that ends by the deadline keeps its exit status" 3 status_of with_deadline 20 sh -c 'exit 3'
check_state "one that does not is ended" 142 status_of ends_within 30 with_deadline 1 sleep 60
alarm_ignored() ( trap '' ALRM; "$@" )
check_state "also where the caller ignores the signal" 142 alarm_ignored status_of ends_within 30 with_deadline 1 sleep 60
check_state "one that is not there" 127 status_of with_deadline 20 no-such-program-787
no_perl() ( deadline_perl="$step_dir/no-perl"; "$@" )
check_state "without perl nothing is started" 127 status_of no_perl with_deadline 20 true
# soon COMMAND... — with the deadline after 2 seconds. A git that is not ended
# there is stopped by ends_within.
soon() (
  git_deadline_seconds=2
  ends_within 30 "$@"
)
git_new
mkfifo "$git_home/pipe"
ln -s "$git_home/pipe" "$main"
check_state "a pipe in place of ~/.gitconfig" "special $main" soon git_says git_config_state
check_state "answers no key" error soon git_says git_path_setting core.hooksPath
check_state "one that GIT_CONFIG_GLOBAL names" "special $git_home/pipe" soon git_says GIT_CONFIG_GLOBAL="$git_home/pipe" git_config_state
check_state "GIT_CONFIG_GLOBAL leaves out the one in place of ~/.gitconfig" ok soon git_says GIT_CONFIG_GLOBAL=/dev/null git_config_state
mv "$main" "$second"
check_state "a pipe in place of the second file" "special $second" soon git_says git_config_state
check_state "XDG_CONFIG_HOME leaves it out" ok soon git_says XDG_CONFIG_HOME="$git_home/xdg" git_config_state
rm -f "$second"
ln -s /dev/null "$main"
check_state "a link to /dev/null is an empty file" ok soon git_says git_config_state
rm -f "$main"
printf '[include]\n\tpath = pipe\n' > "$main"
check_state "a pipe that is included" silent soon git_says git_config_state
check_state "answers no key either" error soon git_says git_path_setting core.hooksPath
rm -f "$main"
check_state "a pipe in place of the system file" silent soon git_says GIT_CONFIG_NOSYSTEM= GIT_CONFIG_SYSTEM="$git_home/pipe" git_config_state
check_state "GIT_CONFIG_NOSYSTEM leaves it out" ok soon git_says GIT_CONFIG_SYSTEM="$git_home/pipe" git_config_state
ln -s "$git_home/pipe" "$as_home/.gitconfig"
check_state "nor does git tell what an apply writes from then" unread soon as_says "$as_src"
rm -f "$as_home/.gitconfig"
mkdir "$git_home/bin"
printf '#!/bin/sh\nexec /bin/sleep 60\n' > "$git_home/bin/git"
chmod +x "$git_home/bin/git"
check_state "a git that does not even tell its version" norun soon git_says PATH="$git_home/bin:$PATH" git_config_state
rm -f "$git_home/bin/git"
check_state "without the perl of the deadline git is not asked" unasked no_perl git_says git_config_state
check_state "so no key is answered" error no_perl git_says git_path_setting core.hooksPath

section "unit: git's answers, whole and from the place asked about (#787)"
# asked COMMAND... — git_config_ask's exit status and records.
asked() {
  git_config_ask "$@"
  printf '%s' "$git_config_rc"
  [[ ${#git_config_records[@]} -eq 0 ]] || printf ' [%s]' "${git_config_records[@]}"
  echo
}
check_state "a value with a newline at its end, no value, and an empty one" $'0 [k\nv\n] [k] [k\n]' asked printf 'k\nv\n\0k\0k\n\0'
check_state "an answer that looks like an exit status" "0 [128]" asked printf '128\0'
check_state "no answer" 0 asked true
check_state "an answer that ends in the middle of a value" "128 [a]" asked printf 'a\0b'
check_state "a git that fails after a part of its answer" "128 [a]" asked sh -c 'printf "a\0b"; exit 128'
utf8_asked() ( export LC_ALL=en_US.UTF-8; asked "$@" )
check_state "a byte that starts a character, at the end of a value" $'0 [\343] [x]' utf8_asked printf '\343\0x\0'
git_new
printf '[core]\n\thooksPath = "%s\\n"\n\texcludesFile = "/a\\n/b"\n' "$git_home/system" > "$main"
: > "$git_home/system"
check_state "a path with a newline at its end is another one" other git_says git_path_setting core.hooksPath
check_state "and one with a newline in it" other git_says git_path_setting core.excludesFile
check_state "which names no managed file" other setting_is other "$git_home/system"
#   A question about one file, from a repository that these variables name or
#   that includes a broken file for them (GIT_CONFIG_COUNT).
repo="$git_home/repo"
repo_git() { env -i PATH="$PATH" HOME="$git_home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$repo" "$@"; }
mkdir "$repo" "$git_home/around"
repo_git init -q --template=
repo_git remote add origin https://user:pass@example.invalid/x
printf '[user\n' > "$git_home/broken"
printf '[user]\n\tname = "a\\nb"\n' > "$git_home/one"
here=(GIT_DIR="$repo/.git" GIT_CONFIG="$git_home/one" GIT_CONFIG_COUNT=1 "GIT_CONFIG_KEY_0=includeIf.gitdir:repo/.git.path" GIT_CONFIG_VALUE_0="$git_home/broken")
in_repo() ( cd "$repo" && "$@" )
one_file() {
  git_config_in_file "$git_home/one" --list
  printf '%s [%s]\n' "$git_config_rc" "${git_config_records[*]-}"
}
plain_git() { git config --file "$git_home/one" --list > /dev/null 2>&1; echo "$?"; }
check_state "git itself fails that question there" 128 in_repo git_says "${here[@]}" plain_git
check_state "one file is read by itself there" $'0 [user.name\na\nb]' in_repo git_says "${here[@]}" one_file
mkfifo "$main.pipe"
mv "$main.pipe" "$main"
check_state "and beside a pipe in place of ~/.gitconfig" $'0 [user.name\na\nb]' soon git_says one_file
# remotes_of REPO — git_remotes_with_credentials' exit status and names.
remotes_of() {
  local names rc=0
  names="$(git_remotes_with_credentials "$1")" || rc=$?
  printf '%s\n' "$rc:${names//$'\n'/ }"
}
check_state "so are the remotes of a repository" 0:origin soon git_says remotes_of "$repo"
rm -f "$main"
printf '[broken\n' > "$main"
check_state "beside a ~/.gitconfig with a syntax error" 0:origin git_says remotes_of "$repo"
rm -f "$main"
mv "$repo" "$git_home/around/repo"
mkdir "$repo"
repo_git init -q --template=
check_state "a repository without remotes" 0: git_says remotes_of "$repo"
check_state "GIT_DIR and the rest name another one" 0:origin in_repo git_says "${here[@]}" remotes_of "$git_home/around/repo"
check_state "so do these, for git itself" 128 git_says GIT_OBJECT_DIRECTORY="$git_home/none" \
  status_of git --git-dir="$git_home/around/repo/.git" config --local --list
check_state "but not here" 0:origin git_says GIT_OBJECT_DIRECTORY="$git_home/none" GIT_REFERENCE_BACKEND=none GIT_COMMON_DIR=x remotes_of "$git_home/around/repo"
check_state "nor for one file" $'0 [user.name\na\nb]' git_says GIT_REFERENCE_BACKEND=none GIT_DISCOVERY_ACROSS_FILESYSTEM=x one_file
printf 'gitdir: ../around/repo/.git\n' > "$git_home/around/link"
mkdir "$git_home/linked" "$repo/inner" "$repo/inner/.git"
mv "$git_home/around/link" "$git_home/linked/.git"
check_state "a .git file with a relative path" 0:origin git_says remotes_of "$git_home/linked"
repo_git remote add origin https://user:pass@example.invalid/x
check_state "a .git that is no repository, in one that has remotes" 1: git_says remotes_of "$repo/inner"
#   The second line of the first URL looks like the answer for another remote.
cat > "$repo/.git/config" <<'EOF'
[remote "two lines"]
	url = "https://example.invalid/\nremote.none.url https://user:pass@example.invalid/x"
	pushurl = https://user:pass@example.invalid/y
[remote "https://user:pass@example.invalid"]
	url
[remote "clean.url"]
	url = https://example.invalid/x@y:z
[remote "a.b"]
	pushurl = https://user:pass@example.invalid/x
EOF
printf '[remote "byte"]\n\turl = https://us\377er:pass@example.invalid/x\n' >> "$repo/.git/config"
check_state "each remote is named once, by its name alone" "0:two lines a.b byte" git_says LC_ALL=en_US.UTF-8 remotes_of "$repo"
#   Only LC_ALL is taken away from the locale the caller has: git has to be
#   told the other one, or it finds no key with a byte that is no character.
printf '[remote "by\377te"]\n\turl = https://user:pass@example.invalid/x\n' > "$repo/.git/config"
by_lang() ( unset LC_ALL; export LANG=en_US.UTF-8; "$@" )
check_state "a remote with an invalid byte in its name" $'0:by\377te' by_lang git_says remotes_of "$repo"
rm -f "$repo/.git/config"
mkfifo "$repo/.git/config"
check_state "a pipe in place of a repository's config" 1: soon git_says remotes_of "$repo"

section "unit: whether settings.json turns every hook off (#766)"
hooks_dir="$step_dir/hooks" # step_dir is removed at the end
mkdir "$hooks_dir"
# hooks_switch TEXT — claude_hooks_switch_state of a file holding TEXT.
hooks_switch() {
  printf '%s\n' "$1" > "$hooks_dir/settings.json"
  claude_hooks_switch_state "$hooks_dir/settings.json"
}
check_state "no such key" on hooks_switch '{"hooks": {"Stop": [{"command": "disableAllHooks"}]}}'
check_state "false keeps the hooks" on hooks_switch '{"disableAllHooks": false}'
check_state "null keeps the hooks" on hooks_switch '{"disableAllHooks": null}'
check_state "true turns them off" off hooks_switch '{"model": "x", "disableAllHooks": true}'
check_state "a string is neither on nor off" unreadable hooks_switch '{"disableAllHooks": "true"}'
check_state "nor is the string false" unreadable hooks_switch '{"disableAllHooks": "false"}'
check_state "broken JSON is unreadable, never on" unreadable hooks_switch '{"disableAllHooks": true'
check_state "an empty file is unreadable" unreadable hooks_switch ''
check_state "a value that is no object is unreadable" unreadable hooks_switch '["disableAllHooks"]'
# What jq's own parser takes and Claude Code's does not.
check_state "NaN beside the key is no JSON" unreadable hooks_switch '{"disableAllHooks": false, "n": NaN}'
check_state "nor is a number with a leading zero" unreadable hooks_switch '{"n": 01}'
check_state "nor are two objects" unreadable hooks_switch '{} {"disableAllHooks": true}'
check_state "nor a byte order mark" unreadable hooks_switch "$(printf '\357\273\277{}')"
check_state "a string that says NaN, and valid numbers, are JSON" on hooks_switch '{"a": "NaN \" 01", "b": -0.5E+3}'
check_state "a directory is unreadable" unreadable claude_hooks_switch_state "$hooks_dir"
check_state "no file" absent claude_hooks_switch_state "$hooks_dir/none.json"
if [[ "$(id -u)" != "0" ]]; then # root enters it anyway
  mkdir "$hooks_dir/shut"
  chmod 000 "$hooks_dir/shut"
  check_state "under a directory that cannot be entered, not absent" unreadable claude_hooks_switch_state "$hooks_dir/shut/settings.json"
  chmod 700 "$hooks_dir/shut"
fi

section "unit: whether a file registers a hook (#766)"
# hook_left TEXT [PATH_DIR] — hook_registration_state of a file holding TEXT
# for two bodies, with PATH set to PATH_DIR when given.
hook_left() (
  printf '%s\n' "$1" > "$hooks_dir/settings.json"
  [[ $# -lt 2 ]] || PATH="$2"
  hook_registration_state "$hooks_dir/settings.json" scripts/personal-a-hook scripts/personal-b-hook
)
hook_reg() { hook_left "{\"hooks\": {\"Stop\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"$1\"}]}]}}"; }
# hook_entry FILTER — the same with a plain command hook changed by the jq FILTER.
hook_entry() { hook_left "$(jq -n '{type: "command", command: "true"} | '"$1"' | {hooks: {Stop: [{hooks: [.]}]}}')"; }
# The form the templates render, for a home as it is and for one that needs
# quotes (test-render.sh).
check_state "the first body" registered hook_reg "/x/scripts/personal-a-hook"
check_state "the second body, quoted and with its errors dropped" registered hook_reg "'/x y/scripts/personal-b-hook' 2>/dev/null"
check_state "a home with a quote" registered hook_reg "'/x'\\\\''s y/scripts/personal-b-hook' 2>/dev/null"
check_state "slashes written as \\/ are the same path" registered hook_reg '\/x\/scripts\/personal-a-hook'
check_state "with exec, and its errors dropped" registered hook_reg "exec '/x y/scripts/personal-b-hook' 2>/dev/null"
check_state "with exec, and all it prints dropped" registered hook_reg "exec '/x y/scripts/personal-b-hook' >/dev/null 2>&1"
check_state "with exec and a bare path" registered hook_reg "exec /x/scripts/personal-a-hook >/dev/null 2>&1"
check_state "bare, with all it prints dropped" registered hook_reg "/x/scripts/personal-a-hook >/dev/null 2>&1"
check_state "next to a command that only names it" registered hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "true # /x/scripts/personal-a-hook"}, {"type": "command", "command": "/x/scripts/personal-b-hook"}]}]}}'
# Any other form that holds the name is not judged, whether it runs the body
# (the first ones) or not (the last ones).
check_state "with an argument" mentioned hook_reg "/x/scripts/personal-a-hook --flag"
check_state "with exec and an argument" mentioned hook_reg "exec /x/scripts/personal-a-hook --flag >/dev/null 2>&1"
check_state "with a redirect the templates do not write" mentioned hook_reg "/x/scripts/personal-a-hook > /tmp/log"
check_state "in double quotes" mentioned hook_reg '\"$HOME/x/scripts/personal-a-hook\"'
check_state "quotes in the middle of the path" mentioned hook_reg '/x/\"scripts\"/personal-a-hook'
check_state "a line that goes on in the middle of the path" mentioned hook_reg '/x/scripts/\\\npersonal-a-hook'
check_state "quotes in the middle of the name" mentioned hook_reg '/x/scripts/personal-\"a\"-hook'
check_state "a backslash in the name" mentioned hook_reg '/x/scripts/personal-\\a-hook'
check_state "a line that goes on in the middle of the name" mentioned hook_reg '/x/scripts/personal-a-\\\nhook'
check_state "with a doubled slash" mentioned hook_reg "/x/scripts//personal-a-hook"
check_state "with a dot directory" mentioned hook_reg "/x/scripts/./personal-a-hook"
check_state "by way of another directory" mentioned hook_reg "/x/scripts/y/../personal-a-hook"
check_state "in capitals, one file to the file system" mentioned hook_reg "/x/Scripts/Personal-A-Hook"
check_state "also in a text that is not plain" mentioned hook_reg '$HOME/Scripts/Personal-A-Hook'
check_state "by its name alone, found on PATH" mentioned hook_reg "personal-a-hook"
check_state "after a cd to its directory" mentioned hook_reg "cd /x/scripts && ./personal-a-hook"
check_state "with its directory in another field" mentioned hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "$D/personal-a-hook", "env": {"D": "/x/scripts"}}]}]}}'
check_state "a relative path" mentioned hook_reg "scripts/personal-a-hook"
check_state "a relative path after another command" mentioned hook_reg "cd /x; scripts/personal-a-hook; true"
check_state "on the second line" mentioned hook_reg 'true\n/x/scripts/personal-a-hook'
check_state "in a script for a shell" mentioned hook_reg 'bash -ce \"exec \\\"/x/scripts/personal-a-hook\\\"\"'
check_state "in a command substitution" mentioned hook_reg 'X=\"$(/x/scripts/personal-a-hook 2>&1)\"'
check_state "as a variable's default" mentioned hook_reg 'cd /x && exec \"${HOOK:-scripts/personal-a-hook}\"'
check_state "in the arguments" mentioned hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"command": "sh", "args": ["-ec", "exec /x/scripts/personal-a-hook --flag"]}]}]}}'
check_state "the body with arguments of its own" mentioned hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "/x/scripts/personal-a-hook", "args": ["--flag"]}]}]}}'
check_state "in a hook that is no command" mentioned hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"type": "prompt", "command": "/x/scripts/personal-a-hook"}]}]}}'
check_state "in a hook of no type" mentioned hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"command": "/x/scripts/personal-a-hook"}]}]}}'
check_state "in a hook where a list of them belongs" mentioned hook_left \
  '{"hooks": {"Stop": [{"hooks": {"type": "command", "command": "/x/scripts/personal-a-hook"}}]}}'
check_state "in hooks that are no object" mentioned hook_left '{"hooks": ["/x/scripts/personal-a-hook"]}'
check_state "nor a list" mentioned hook_left '{"hooks": "/x/scripts/personal-a-hook"}'
check_state "in a field doctor does not know" mentioned hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"command": "$HOOK", "env": {"HOOK": "/x/scripts/personal-a-hook"}}]}]}}'
check_state "before a newline written as an escape" mentioned hook_reg "printf 'scripts/personal-a-hook\\\\n' | sh"
check_state "after a newline written as an escape" mentioned hook_reg "printf 'cd /x\\\\nscripts/personal-a-hook --flag' | sh"
check_state "a name that goes on after its quotes" mentioned hook_reg '\"/x/scripts/personal-a-hook\"-local'
check_state "also when only the name is quoted" mentioned hook_reg '/x/scripts/\"personal-a-hook\"-local'
check_state "a name that goes on with a variable" mentioned hook_reg '/x/scripts/personal-a-hook$SUFFIX'
check_state "a name that goes on with a blank in quotes" mentioned hook_reg "'/x/scripts/personal-a-hook copy'"
check_state "the same after a command substitution" mentioned hook_reg '\"$(pwd)/scripts/personal-a-hook copy\"'
check_state "a name that goes on with an escaped blank" mentioned hook_reg '/x/scripts/personal-a-hook\\ copy'
check_state "a name that goes on with a comma" mentioned hook_reg "/x/scripts/personal-a-hook,local"
check_state "in a comment after another command" mentioned hook_reg "/usr/bin/true # /x/scripts/personal-a-hook"
check_state "as what another command prints" mentioned hook_reg "'/bin/echo' '/x/scripts/personal-a-hook'"
check_state "in a comment of a script for a shell" mentioned hook_reg "sh -c 'true # /x/scripts/personal-a-hook'"
check_state "in a matcher that is no string" mentioned hook_left \
  '{"hooks": {"Stop": [{"matcher": {"command": "/x/scripts/personal-a-hook"}}]}}'
check_state "next to a text that is not read" mentioned hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"command": "a && b"}, {"command": "personal-a-hook"}]}]}}'
# Where none holds the name, "none" is only for a file doctor knows in full:
# plain commands in hooks with no field but those the templates write and a
# status message.
check_state "a pattern for the name" unread hook_reg "/x/scripts/personal-a-*"
check_state "a pattern for one character of it" unread hook_reg "/x/scripts/personal-a-hoo?"
check_state "a name put together from a variable" unread hook_reg 'A=personal-a; /x/scripts/$A-hook'
check_state "a name another command prints" unread hook_reg '/x/scripts/personal-a-$(echo hook)'
check_state "a name put together in a script for a shell" unread hook_reg "sh -c 'for f in a b; do personal-\$f-hook; done'"
check_state "a name in escapes" unread hook_reg "printf '/x/scripts/personal-a-hoo\\\\153' | sh"
check_state "any other shell syntax" unread hook_reg "true && true"
check_state "in the arguments, too" unread hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"command": "sh", "args": ["-c", "/x/scripts/personal-?-hook"]}]}]}}'
check_state "a name another language puts together from strings" unread hook_reg "ruby -e 'exec \\\"/x/scripts/personal-a-\\\" \\\"hook\\\"'"
check_state "the same with the quotes the other way round" unread hook_reg "perl -e \\\"exec '/x/scripts/personal-a-'.'hook'\\\""
check_state "the same in arguments, which no shell reads" unread hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"command": "perl", "args": ["-e", "exec \"/x/scripts/personal-a\".\"-hook\""]}]}]}}'
check_state "also with single quotes" unread hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"command": "perl", "args": ["-e", "exec '"'/x/scripts/personal-a'.'-hook'"'"]}]}]}}'
check_state "in an env whose name is that of a command" unread hook_entry \
  '.command = "ruby" | .args = ["-e", "eval ENV.fetch ARGV.first", "command"] | .env = {command: "exec \"/x/scripts/personal-a\" \"-hook\""}'
# A hook that runs a body, but not in a form doctor knows: not registered.
hook_body() { hook_entry '.command = "/x/scripts/personal-a-hook" | '"$1"; }
check_state "a body with every known field" registered hook_body '.timeout = 5 | .async = true | .statusMessage = "x"'
check_state "a body for another shell" mentioned hook_body '.shell = "powershell"'
check_state "a body with an env" mentioned hook_body '.env = {}'
check_state "a body with a timeout that is no number" mentioned hook_body '.timeout = "5"'
check_state "a body in a group with another field" mentioned hook_left \
  '{"hooks": {"Stop": [{"if": 1, "hooks": [{"type": "command", "command": "/x/scripts/personal-a-hook"}]}]}}'
check_state "a body named in an env called type" mentioned hook_entry '.env = {type: "/x/scripts/personal-a-hook"}'
check_state "a body that names a field" mentioned hook_entry '.env = {"/x/scripts/personal-a-hook": "x"}'
check_state "every field the templates write, and a status message" none hook_entry '.timeout = 5 | .async = true | .statusMessage = "personal-a-hook"'
check_state "arguments, even with nothing in them" unread hook_entry '.args = []'
check_state "any other field" unread hook_entry '.shell = "bash"'
check_state "a hook of another type" unread hook_entry '.type = "prompt"'
check_state "a hook of no type" unread hook_entry 'del(.type)'
check_state "a hook without a command" unread hook_entry 'del(.command)'
check_state "a timeout that is no number" unread hook_entry '.timeout = "5"'
check_state "an async that is no boolean" unread hook_entry '.async = "x"'
check_state "a status message that is no string" unread hook_entry '.statusMessage = ["x"]'
check_state "null for a timeout" unread hook_entry '.timeout = null'
check_state "null for an async" unread hook_entry '.async = null'
check_state "null for a status message" unread hook_entry '.statusMessage = null'
check_state "a hook that is no object" unread hook_left '{"hooks": {"Stop": [{"hooks": [1]}]}}'
check_state "a group with another field" unread hook_left '{"hooks": {"Stop": [{"hooks": [], "if": 1}]}}'
check_state "a group whose matcher is no string" unread hook_left '{"hooks": {"Stop": [{"matcher": 1, "hooks": []}]}}'
check_state "null for a matcher" unread hook_left '{"hooks": {"Stop": [{"matcher": null, "hooks": []}]}}'
check_state "a group without a list of hooks" unread hook_left '{"hooks": {"Stop": [{"matcher": "*"}]}}'
check_state "a group that is no object" unread hook_left '{"hooks": {"Stop": [1]}}'
check_state "an event that holds no list" unread hook_left '{"hooks": {"Stop": {}}}'
check_state "an event whose name is no word" unread hook_left '{"hooks": {"a b": []}}'
check_state "a body named as an event" mentioned hook_left '{"hooks": {"/x/scripts/personal-a-hook": []}}'
check_state "hooks that are no object" unread hook_left '{"hooks": false}'
check_state "null for the hooks" unread hook_left '{"hooks": null}'
check_state "events and groups with no hook in them" none hook_left '{"hooks": {"Stop": [], "SubagentStop": [{"hooks": []}]}}'
check_state "a quote that is not closed" unread hook_reg "true 'x"
check_state "a second line" unread hook_reg 'true\ntrue'
check_state "dropped errors before the end" unread hook_reg "true 2>/dev/null x"
check_state "another redirect" unread hook_reg "true >/tmp/log 2>&1"
check_state "a command after the redirect" unread hook_reg "true >/dev/null 2>&1& x"
check_state "text that is not ASCII" unread hook_reg "/x/旧/hook"
check_state "another hook" none hook_reg "/x/scripts/personal-c-hook"
check_state "as the templates render it" none hook_reg "'/x y/scripts/personal-c-hook' 2>/dev/null"
check_state "as the templates render the async ones" none hook_reg "exec '/x y/scripts/personal-c-hook' >/dev/null 2>&1"
check_state "a word and an argument" none hook_reg "bash '/x/hook.sh' session"
check_state "a matcher runs nothing" none hook_left \
  '{"hooks": {"Stop": [{"matcher": "*|personal-a-hook", "hooks": [{"type": "command", "command": "true"}]}]}}'
check_state "a longer name is another file" none hook_reg "/x/scripts/personal-a-hook-local"
check_state "also in quotes" none hook_reg '\"/x y/scripts/personal-a-hook-local\" --flag'
check_state "but not judged with a variable in the text" mentioned hook_reg '$HOME/scripts/personal-a-hook-local'
check_state "so is one with a suffix" none hook_reg "/x/scripts/personal-a-hook.bak"
check_state "and an editor's copy" none hook_reg "/x/scripts/personal-a-hook~"
check_state "a directory of that name is another file" none hook_reg "/x/personal-a-hook/notify"
check_state "a directory whose name ends the same is not judged" mentioned hook_reg "/x/my-scripts/personal-a-hook"
check_state "a status message naming the body is no registration" none hook_left \
  '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "true", "statusMessage": "/x/scripts/personal-a-hook"}]}]}}'
check_state "nor is a permission rule" none hook_left \
  '{"permissions": {"allow": ["Bash(/x/scripts/personal-a-hook)"]}, "hooks": {}}'
check_state "no hooks at all" none hook_left '{}'
check_state "text that is no JSON but names the body" no-json hook_left '{"hooks": /x/scripts/personal-a-hook'
check_state "text that is no JSON and does not" unreadable hook_left '{"hooks": '
check_state "a value that is no object" unreadable hook_left '[]'
check_state "null instead of an object" unreadable hook_left 'null'
check_state "an empty file" unreadable hook_left ''
mkdir "$hooks_dir/no-jq"
ln -s "$(command -v grep)" "$hooks_dir/no-jq/grep"
check_state "without jq a file that names the body is not judged" no-jq hook_left \
  '{"permissions": {"allow": ["Bash(/x/scripts/personal-a-hook)"]}}' "$hooks_dir/no-jq"
check_state "nor is one that names none" no-jq hook_left '{"hooks": {}}' "$hooks_dir/no-jq"
# A body whose file name is a common word (Bridge One's touch, #779).
hook_left_word() (
  printf '%s\n' "$1" > "$hooks_dir/settings.json"
  hook_registration_state "$hooks_dir/settings.json" one/bin/end-hook one/bin/touch
)
hook_word() { hook_left_word "{\"hooks\": {\"Stop\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"$1\"}]}]}}"; }
check_state "a common word in its own place" registered hook_word "exec '/x/one/bin/touch' >/dev/null 2>&1"
check_state "a common word with an argument" mentioned hook_word "/x/one/bin/touch now"
check_state "a common word with a doubled slash" mentioned hook_word "/x/one/bin//touch"
check_state "a common word on the line after its directory" mentioned hook_word 'cd /x/one/bin\n./touch'
check_state "the same word of another tool is another file" none hook_word "/usr/bin/touch /x/done"
check_state "not judged where the text names the directory too" mentioned hook_word "/usr/bin/touch /x/one/bin/log"
check_state "a common word looked up in its directory" mentioned hook_word "/usr/bin/env -P '/x/one/bin' touch"
check_state "the same with the directory written onto the option" mentioned hook_word "env -P/x/one/bin touch"
check_state "a common word after its directory without a slash" mentioned hook_word "env -C /x/one bin/touch"
check_state "a common word with its directory in another field" mentioned hook_left_word \
  '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "env", "args": ["-P", "/x/one/bin", "touch"]}]}]}}'
check_state "a directory whose name goes on is another one" none hook_word "/x/one-tools/bin/touch"
check_state "so is one whose name ends the same" none hook_word "/x/my-one/bin/touch"
check_state "a word that ends the same is another file" none hook_word "/x/one/bin/retouch"
check_state "but not judged where the text is not plain" unread hook_word 'touch \"$D\"'
check_state "a longer name after its directory is another file" none hook_word "/x/one/bin/touch-local"
check_state "the other name counts by itself" mentioned hook_word "end-hook"
check_state "a name that ends the same is another file" none hook_word "/x/one/bin/my-end-hook"
check_state "but not where it is written onto an option" mentioned hook_word "env -Send-hook"
check_state "nor where the text is not plain" mentioned hook_word '$HOME/my-end-hook'
check_state "a directory" unreadable hook_registration_state "$hooks_dir" scripts/personal-a-hook
check_state "no file" unreadable hook_registration_state "$hooks_dir/none.json" scripts/personal-a-hook

section "unit: permission hooks that name a launcher (#740)"
# ask_file TEXT [LAUNCHER] — permission_hooks_naming of a file holding TEXT.
ask_file() (
  printf '%s\n' "$1" > "$hooks_dir/settings.json"
  permission_hooks_naming "$hooks_dir/settings.json" "${2:-/x/bin/ask}" || printf 'failed\n'
)
# ask_hook COMMAND [LAUNCHER] — the same for the entry Bridge One prints, with
# COMMAND, a JSON string.
ask_hook() { ask_file "{\"hooks\": {\"PermissionRequest\": [{\"matcher\": \"*\", \"hooks\": [{\"type\": \"command\", \"command\": $1, \"timeout\": 600}]}]}}" "${2:-}"; }
# ask_entry FILTER — the same with the entry changed by the jq FILTER.
ask_entry() {
  ask_file "$(jq -n '{matcher: "*", hooks: [{type: "command", command: "exec /x/bin/ask", timeout: 600}]}
    | '"$1"' | {hooks: {PermissionRequest: [.]}}')"
}
ask_two='{"hooks": [{"type": "command", "command": "/x/bin/ask"}]}'
check_state "as Bridge One prints it" "1 exec" ask_hook "\"exec '/x/bin/ask' 2>/dev/null\""
check_state "with its errors shown" "1 exec" ask_hook "\"exec '/x/bin/ask'\""
check_state "a bare path that needs no quotes" "1 exec" ask_hook '"exec /x/bin/ask 2>/dev/null"'
check_state "every character a bare path may hold" "1 exec" ask_hook '"exec /x_@%+=:,.-/ask"' "/x_@%+=:,.-/ask"
check_state "a home with a blank and a quote" "1 exec" ask_hook "\"exec '/x y'\\\\''s/ask' 2>/dev/null\"" "/x y's/ask"
check_state "the keys in another order" "1 exec" ask_entry '{hooks, matcher}'
check_state "without exec, as it was printed before" "1 shell" ask_hook "\"'/x/bin/ask' 2>/dev/null\""
check_state "without exec, and bare" "1 shell" ask_hook '"/x/bin/ask"'
check_state "a bare path with a blank is two words" "1 other" ask_hook '"exec /x y/ask"' "/x y/ask"
check_state "the path as what another command prints" "1 other" ask_hook "\"exec echo '/x/bin/ask'\""
check_state "exec alone on the line before" "1 other" ask_hook "\"exec\\n'/x/bin/ask' 2>/dev/null\""
check_state "a second line" "1 other" ask_hook "\"exec '/x/bin/ask' 2>/dev/null\\ntrue\""
check_state "in a script for a shell" "1 other" ask_hook "\"/bin/sh -c 'exec /x/bin/ask'\""
check_state "with its answer dropped" "1 other" ask_hook "\"exec '/x/bin/ask' >/dev/null 2>&1\""
check_state "a longer path" "1 other" ask_hook '"exec /x/bin/ask-local"'
check_state "with args, which run no shell" "1 other" ask_entry '.hooks[0].args = []'
check_state "an async hook decides nothing" "1 other" ask_entry '.hooks[0].async = true'
check_state "nor does one that wakes the session later" "1 other" ask_entry '.hooks[0].asyncRewake = true'
check_state "a key doctor does not know" "1 other" ask_entry '.hooks[0].other = 1'
check_state "a hook of another type" "1 other" ask_entry '.hooks[0].type = "prompt"'
check_state "a time too short to answer" "1 other" ask_entry '.hooks[0].timeout = 5'
check_state "for one tool only" "1 other" ask_entry '.matcher = "Bash"'
check_state "with a condition on the entry" "1 other" ask_entry '.other = 1'
check_state "next to another hook in its entry" "1 other" ask_entry '.hooks += [{type: "command", command: "true"}]'
check_state "two hooks" "2 several" ask_file "{\"hooks\": {\"PermissionRequest\": [$ask_two, $ask_two]}}"
check_state "another launcher" "0 none" ask_hook '"exec /y/bin/ask"'
check_state "on another event" "0 none" ask_file "{\"hooks\": {\"Stop\": [$ask_two]}}"
check_state "no hooks" "0 none" ask_file '{}'
check_state "hooks of another shape" "0 none" ask_file '{"hooks": {"PermissionRequest": ["/x/bin/ask", {"hooks": {"command": 1}}]}}'
check_state "text that is no JSON" failed ask_file '{"hooks": '
check_state "a value that is no object" failed ask_file '[]'
check_state "null instead of an object" failed ask_file 'null'

section "unit: whether a deployed script can run (#766)"
# can_run PATH — deployed_executable's answer as a word.
can_run() { if deployed_executable "$1"; then echo yes; else echo no; fi; }
printf '#!/bin/sh\n' > "$hooks_dir/body"
check_state "no execute bit" no can_run "$hooks_dir/body"
chmod 700 "$hooks_dir/body"
check_state "readable and executable" yes can_run "$hooks_dir/body"
ln -s body "$hooks_dir/body-link"
check_state "a link to it" yes can_run "$hooks_dir/body-link"
if [[ "$(id -u)" != "0" ]]; then # root reads it anyway
  chmod 100 "$hooks_dir/body"
  check_state "executable but not readable: the interpreter cannot open it" no can_run "$hooks_dir/body"
fi
check_state "a directory" no can_run "$hooks_dir"
check_state "nothing there" no can_run "$hooks_dir/none"

section "unit: how old a recorded UTC time is (#765)"
check_state "a UTC time as its epoch" 1781827200 utc_epoch_of 2026-06-19T00:00:00Z
check_state "a day the month does not have has no epoch" "" utc_epoch_of 2026-02-30T00:00:00Z
check_state "three days and a bit" ", 3 days ago" utc_time_age 2026-06-19T00:00:00Z 1782090000
check_state "under a day" ", 0 days ago" utc_time_age 2026-06-19T00:00:00Z 1781827200
check_state "later than now" ", dated in the future" utc_time_age 2026-06-19T00:00:00Z 1781827199
check_state "a text that is not such a time adds nothing" "" utc_time_age "2026?[2J" 1781827200
check_state "a time no calendar has adds nothing" "" utc_time_age 2026-13-45T00:00:00Z 1781827200
check_state "a day the month does not have adds nothing (BSD date gives 2 March)" "" utc_time_age 2026-02-30T00:00:00Z 1781827200
check_state "the 29th of February of a leap year is a day" ", 1 days ago" utc_time_age 2028-02-29T00:00:00Z 1835481600

section "unit: what launchctl print says about a job (#765)"
# job_answer RC LINE... — launchd_job_answer's three lines joined by "|",
# for LINE as the job's own lines, after a nested block whose deeper lines
# must not be read. The text is a here-string, as doctor gives it: for an RC
# other than 0 the function ends without reading, and a writer in a pipe is
# then killed by SIGPIPE when it is late.
job_answer() {
  local rc="$1" text
  shift
  text="$(printf 'gui/501/local.x = {\n\tendpoints = {\n\t\tstate = active\n\t\tlast exit code = 9\n\t}\n'
    [[ $# -eq 0 ]] || printf '\t%s\n' "$@"
    printf '}\n')"
  launchd_job_answer "$rc" <<< "$text" | paste -s -d '|' -
}
check_state "a run that exited 0" "loaded|not running|exit 0" job_answer 0 "state = not running" "last exit code = 0"
check_state "a code comes with launchctl's name for it" "loaded|not running|exit 78: EX_CONFIG" job_answer 0 "state = not running" "last exit code = 78: EX_CONFIG"
check_state "no run has ended" "loaded|running|none" job_answer 0 "state = running" "last exit code = (never exited)"
check_state "a run ended by a signal has no exit code line" "loaded|not running|signal Killed: 9" job_answer 0 "state = not running" "last terminating signal = Killed: 9"
check_state "a signal comes before a code" "loaded|not running|signal Killed: 9" job_answer 0 "state = not running" "last exit code = 0" "last terminating signal = Killed: 9"
check_state "neither a code nor a signal is unknown, never exit 0" "loaded|not running|unknown" job_answer 0 "state = not running" "last exit reason = JETSAM_REASON_MEMORY_IDLE_EXIT"
check_state "the job's first own line counts" "loaded|running|exit 1" job_answer 0 "state = running" "last exit code = 1" "state = other" "last exit code = 0"
check_state "only a nested state is no state" "no-state|-|-" job_answer 0
check_state "exit 113 is not loaded" "not-loaded|-|-" job_answer 113 "state = running"
check_state "another failure is not not-loaded" "failed|-|-" job_answer 5 "state = running"
check_state "no answer in time" "no-answer|-|-" job_answer "" "state = running"

section "unit: the definition launchd loaded, against the plist (#765)"
# job_print ARGUMENT PATH INTERVAL HOUR — launchctl print's lines of a job
# with that definition ("" leaves the line out), among lines that must not be
# read: another environment, a nested block, the coalitions.
job_print() {
  printf 'gui/501/local.x = {\n\tpath = /x.plist\n\tstate = running\n\n\tprogram = /bin/sh\n'
  printf '\targuments = {\n\t\t/bin/sh\n\t\t-c\n\t\t%s\n\t}\n\n' "$1"
  printf '\tdefault environment = {\n\t\tPATH => /default\n\t}\n\n\tenvironment = {\n\t\tOSLogRateLimit => 64\n\t\tPATH => %s\n\t}\n' "$2"
  [[ -z "$4" ]] || printf '\tevent triggers = {\n\t\tlocal.x.1 => {\n\t\t\tkeepalive = 0\n\t\t\tstream = com.apple.launchd.calendarinterval\n\t\t\tdescriptor = {\n\t\t\t\t"Minute" => 0\n\t\t\t\t"Hour" => %s\n\t\t\t}\n\t\t}\n\t}\n' "$4"
  [[ -z "$3" ]] || printf '\trun interval = %s seconds\n' "$3"
  printf '\tresource coalition = {\n\t\tID = 1\n\t\tname = local.x\n\t}\n}\n'
}
loaded_form() { job_print "$@" | launchd_loaded_definition gui/501/local.x | paste -s -d '|' -; }
check_state "arguments in order, PATH and interval" "PATH /bin|argument 0 /bin/sh|argument 1 -c|argument 2 exec x|interval 30|program /bin/sh" loaded_form "exec x" /bin 30 ""
check_state "the calendar time, sorted" "PATH /bin|argument 0 /bin/sh|argument 1 -c|argument 2 exec x|at Hour=12|at Minute=0|program /bin/sh" loaded_form "exec x" /bin "" 12
# changed SED... — the definition read from an answer with an interval and a
# calendar time after sed changed it: "" for a form that is not known.
changed() { job_print "exec x" /bin 30 12 | sed "$@" | launchd_loaded_definition gui/501/local.x; }
known() { if [[ -n "$(changed "$@")" ]]; then echo read; else echo "not read"; fi; }
check_state "the answer the changes below are made to is read" read known -e ''
tab=$'\t'
check_state "an answer without arguments has no definition" "" changed "/^${tab}arguments/,/^${tab}}/d"
check_state "an answer without the program has none" "" changed "/^${tab}program/d"
check_state "an answer without the environment has none" "" changed "/^${tab}environment/,/^${tab}}/d"
check_state "an interval in another form is not left out" "" changed 's/run interval = 30 seconds/run interval = 30 sec/'
for name in "start interval" "Run Interval" "run  interval" "interval"; do
  check_state "an interval by another name is not left out ($name)" "" changed "s/run interval/$name/"
done
check_state "a calendar value in another form is not left out" "" changed 's/"Hour" => 12/"Hour" => noon/'
check_state "a trigger without a time is not left out" "" changed '/"Hour"/d; /"Minute"/d'
check_state "two calendar times are not one time with both keys" "" changed "s/^\\($tab*\\)\"Hour\"/${tab}${tab}${tab}}\\"$'\n'"${tab}${tab}${tab}descriptor = {\\"$'\n'"\\1\"Hour\"/"
check_state "one key of a time twice" "" changed "s/^$tab*\"Hour\".*/&\\"$'\n'"&/"
check_state "a key launchd does not have" "" changed 's/"Hour"/"Second"/'
check_state "a trigger that is not a time" "" changed 's/calendarinterval/fsevents.matching/'
for name in "event  triggers" "Event Triggers" "timers" "event channels" "inherited environment" "jetsam coalition"; do
  check_state "a block by another name is not left out ($name)" "" changed "s/event triggers/$name/"
done
check_state "a line doctor does not know is not left out" "" changed "s/^${tab}state = running/&\\"$'\n'"${tab}start calendar = noon/"
check_state "a line without a value is not left out" "" changed "s/^${tab}state = running/${tab}state/"
check_state "a line of a trigger doctor does not know" "" changed "s/^\\($tab*\\)keepalive = 0/&\\"$'\n'"\\1repeats = daily/"
check_state "a trigger that does not say what it is" "" changed '/stream = /d'
check_state "a block closed at another depth" "" changed "s/^$tab$tab}\$/$tab&/"
check_state "a program that is not a path" "" changed 's/program = \//program = /'
for line in "PATH => .bin" "OSLogRateLimit => 64" "PATH => .default"; do
  check_state "a variable with a space in its name ($line)" "" changed "s/^$tab$tab\\($line\\)\$/$tab${tab}new \\1/"
done
check_state "a line told twice" "" changed "s/^${tab}state = running/&\\"$'\n'"&/"
check_state "a line where a block should open" "" changed 's/resource coalition = {/resource coalition = 1/'
check_state "a block where a line should be" "" changed 's/state = running/state = {/'
for line in "PATH => .default" "ID = 1"; do
  check_state "a line of a block that is not compared, in a form it does not have ($line)" "" changed "s/^${tab}${tab}$line\$/&\\"$'\n'"${tab}${tab}start calendar = noon/"
done
channels="$(printf '\\\n\t%s' "event channels = {" "${tab}\"com.apple.launchd.calendarinterval\" = {" "${tab}${tab}port = 0x1" "${tab}${tab}active = 0" "${tab}${tab}managed = 1" "${tab}${tab}reset = 0" "${tab}${tab}hide = 0" "${tab}${tab}watching = 1" "${tab}}" "}")"
check_state "the channel of a calendar time is known" read known "s/^${tab}state = running/&$channels/"
check_state "another channel is not" "" changed "s/^${tab}state = running/&${channels/calendarinterval/other}/"
check_state "nor another line in one" "" changed "s/^${tab}state = running/&${channels/watching/hour}/"
# The rules for a line hold in the blocks that are not compared too: closed
# where it opened, told once, no control character.
for line in "port = 0x1" "active = 0" "watching = 1"; do
  check_state "a line of a channel told twice ($line)" "" changed "s/^${tab}state = running/&${channels/$line/$line\\$'\n'${tab}${tab}${tab}$line}/"
done
check_state "a channel that does not close" "" changed "s/^${tab}state = running/&${channels/\\$'\n'$tab$tab\}/}/"
for line in "PATH => .default" "OSLogRateLimit => 64" "ID = 1" "name = local.x" "keepalive = 0"; do
  check_state "a line of any block told twice ($line)" "" changed "s/^$tab$tab*$line\$/&\\"$'\n'"&/"
  check_state "a control character in any block ($line)" "" changed "s/^$tab$tab*$line\$/&$tab/"
  check_state "a line of any block with another indent ($line)" "" changed "s/^$tab$tab*$line\$/$tab&/"
done
check_state "a control character in a line that is not compared" "" changed "s/^${tab}state = running/&$tab/"
check_state "a block not read must close too" "" changed "/^${tab}default/,/^${tab}}/ { /^${tab}}/d; }"
for line in "exec x" "PATH => .bin" "PATH => .default" '.*"Hour" => 12' "ID = 1"; do
  check_state "an empty line in a block is a line break in a value ($line)" "" changed "s/^${tab}${tab}$line\$/&\\"$'\n'"/"
done
check_state "an empty line between blocks is not" read known "s/^${tab}state = running/&\\"$'\n'"/"
check_state "nor one after the answer" read known '$s/$/\'$'\n''/'
# What launchctl adds for a job that crashed, or runs: none of it is a part
# of the definition, and none stops it from being read.
crashed="$(printf '\\\n\t%s' "job state = exited" "successive crashes = 2" "last terminating signal = Killed: 9" "last exit reason = (0)" "spawn role = (null) (0)" \
  "last exit code = 1: Operation not permitted" "pid = 1" "immediate reason = speculative" "checked allocations = 0 (queried = 1)" "sanitizer flags = 0x0" "jetsam memory limit (inactive, soft) = (unlimited)")"
check_state "the lines of a job that crashed or runs are known" read known "s/^${tab}state = running/&$crashed/"
check_state "a PATH line in another form is not left out" "" changed 's/PATH => \/bin/PATH = \/bin/'
for number in 's/run interval = 30/run interval = 030/' 's/"Minute" => 0/"Minute" => 00/' 's/"Hour" => 12/"Hour" => 08/'; do
  check_state "a number with a leading zero is not read ($number)" "" changed "$number"
done
for value in "exec x" "PATH => .bin" "program = .bin.sh"; do
  check_state "a control character in a value is not read ($value)" "" changed "s/^${tab}.*$value\$/&${tab}/"
done
check_state "an answer without its first line" "" changed 1d
check_state "the answer for another job" "" changed '1s/local.x/local.y/'
check_state "something before the answer" "" changed "1s/^/x\\"$'\n'"/"
check_state "something after its end" "" changed '$s/$/\'$'\n''x/'
check_state "a value with a line break does not end its block" "" changed "s/^${tab}${tab}exec x/${tab}${tab}exec\\"$'\n'"x/"
check_state "nor does one that looks like the end of the block" "" changed "s/^${tab}${tab}-c/${tab}${tab}-c\\"$'\n'"${tab}}/"
check_state "nor at the end of the last value" "" changed "s/^${tab}${tab}exec x/&\\"$'\n'"${tab}}/"
# cut_read — the lines after which the answer, cut there, is still read.
cut_read() {
  local text n total
  text="$(job_print "exec x" /bin 30 12)"
  total="$(wc -l <<< "$text")"
  for ((n = 1; n <= total; n++)); do
    [[ -z "$(head -n "$n" <<< "$text" | launchd_loaded_definition gui/501/local.x)" ]] || printf '%s of %s\n' "$n" "$((total))"
  done
}
last_line="$(job_print "exec x" /bin 30 12 | wc -l | tr -d ' ')"
check_state "an answer cut short after any line but its last has none" "$last_line of $last_line" cut_read
check_state "an answer cut short inside a block has none" "" changed "/^${tab}resource/,\$ { /^${tab}}/d; }"
check_state "a second PATH line has none" "" changed "s/^\\(${tab}${tab}PATH => \\)\\/bin/&\\"$'\n'"\\1\\/usr/"
# definition_of A B C D E F G H — job_print's four for the installed one, and
# the four for the loaded one.
definition_of() { launchd_definition_state "$(job_print "$1" "$2" "$3" "$4" | launchd_loaded_definition gui/501/local.x)" "$(job_print "$5" "$6" "$7" "$8" | launchd_loaded_definition gui/501/local.x)"; }
check_state "the same definition" same definition_of x /bin 30 "" x /bin 30 ""
check_state "another interval" "differs interval" definition_of x /bin 30 "" x /bin 60 ""
check_state "an interval that became a calendar time" "differs interval, at" definition_of x /bin "" 12 x /bin 30 ""
check_state "another program" "differs program" launchd_definition_state $'argument 0 x\nprogram /a' $'argument 0 x\nprogram /b'
check_state "other arguments and PATH" "differs argument, PATH" definition_of x /bin "" 12 y /usr/bin "" 12
check_state "no installed definition is not a difference" no-installed launchd_definition_state "" "argument 0 x"
check_state "no loaded definition is not a difference" no-loaded launchd_definition_state "argument 0 x" ""
# The three plists, read by plutil (macOS only), against what launchctl
# print showed for each of them loaded (2026-12-24, macOS 26.7).
if command -v plutil >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  brew_path=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin
  plist_state() {
    launchd_definition_state "$(launchd_plist_definition "$DOTFILES_ROOT/private_Library/private_LaunchAgents/local.dotfiles.$1.plist" "local.dotfiles.$1")" \
      "$(job_print "exec \"\$HOME/.config/dotfiles/$2\"" "$3" "$4" "$5" | launchd_loaded_definition gui/501/local.x)"
  }
  check_state "ci-runner's plist" same plist_state ci-runner ci-runner-autostart "$brew_path" "" ""
  check_state "private-backup's plist" same plist_state private-backup private-backup-auto "$brew_path" "" 12
  check_state "streamdeck-heal's plist" same plist_state streamdeck-heal streamdeck-heal /usr/bin:/bin:/usr/sbin:/sbin 30 ""
  check_state "a file that is no plist has no definition" "" launchd_plist_definition "$DOTFILES_ROOT/README.md" local.x
  # plist_of KEYS [LABEL] — the definition of local.x from a plist with KEYS
  # as its content, whose Label is LABEL (local.x; "-" for none).
  plist_of() {
    local file label="<key>Label</key><string>${2:-local.x}</string>"
    [[ "${2:-}" != - ]] || label=""
    file="$(mktemp "${TMPDIR:-/tmp}/doctor-states.XXXXXX")" || return 1
    printf '<plist version="1.0"><dict>%s%b</dict></plist>\n' "$label" "$1" > "$file"
    launchd_plist_definition "$file" local.x | paste -s -d '|' -
    rm -f "$file"
  }
  one_argument='<key>ProgramArguments</key><array><string>/bin/sh</string></array>'
  a_time='<dict><key>Hour</key><integer>1</integer></dict>'
  check_state "the plist of another job is not read" "" plist_of "$one_argument" local.y
  check_state "a plist without a Label is not read" "" plist_of "$one_argument" -
  check_state "a key twice in a time is not read" "" plist_of "$one_argument<key>StartCalendarInterval</key><dict><key>Hour</key><integer>18</integer><key>Hour</key><integer>12</integer></dict>"
  check_state "nor one twice in the plist" "" plist_of "<key>StartInterval</key><integer>30</integer>$one_argument<key>StartInterval</key><integer>60</integer>"
  check_state "one calendar time is read" "argument 0 /bin/sh|at Hour=1|program /bin/sh" plist_of "$one_argument<key>StartCalendarInterval</key>$a_time"
  check_state "a list of calendar times is not read, never a difference" "" plist_of "$one_argument<key>StartCalendarInterval</key><array>$a_time$a_time</array>"
  check_state "a plist without arguments has no definition" "" plist_of "<key>StartInterval</key><integer>30</integer>"
  check_state "an interval is a whole number" "argument 0 /bin/sh|interval 30|program /bin/sh" plist_of "$one_argument<key>StartInterval</key><integer>30</integer>"
  for wrong in '<string>30</string>' '<real>30</real>' '<true/>' '<integer>-30</integer>'; do
    check_state "an interval of $wrong is not read" "" plist_of "$one_argument<key>StartInterval</key>$wrong"
  done
  check_state "a calendar time of a string is not read" "" plist_of "$one_argument<key>StartCalendarInterval</key><dict><key>Hour</key><string>1</string></dict>"
  check_state "a calendar time without a key, which is every minute, is not read" "" plist_of "$one_argument<key>StartCalendarInterval</key><dict></dict>"
  check_state "a calendar key launchd does not have is not read" "" plist_of "$one_argument<key>StartCalendarInterval</key><dict><key>Second</key><integer>1</integer></dict>"
  check_state "arguments in a dictionary are not a list" "" plist_of "<key>ProgramArguments</key><dict><key>0</key><string>/bin/sh</string></dict>"
  check_state "an empty list of arguments has no program" "" plist_of "<key>ProgramArguments</key><array></array>"
  check_state "a program that is not a path is not read" "" plist_of "<key>ProgramArguments</key><array><string>sh</string></array>"
  check_state "an argument that is a number is not read" "" plist_of "<key>ProgramArguments</key><array><string>/bin/sh</string><integer>1</integer></array>"
  check_state "an argument with a line break is not two" "" plist_of "<key>ProgramArguments</key><array><string>/bin/sh</string><string>echo a\\nargument 2 b</string></array>"
  check_state "a PATH with a line break is not read" "" plist_of "$one_argument<key>EnvironmentVariables</key><dict><key>PATH</key><string>/bin\\ninterval 30</string></dict>"
  check_state "a Program of its own is not read" "" plist_of "$one_argument<key>Program</key><string>/bin/ls</string>"
  check_state "an escape is read as its character" "argument 0 /bin/sh|argument 1 a && b|program /bin/sh" plist_of "<key>ProgramArguments</key><array><string>/bin/sh</string><string>a &amp;&amp; b</string></array>"
else
  ok "test skipped: reading a plist needs plutil (macOS) and jq"
fi

suite_end "$status"
