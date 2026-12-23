#!/usr/bin/env bash
set -euo pipefail

# private-backup.sh — capture curated private config into a single
# age-encrypted archive, verify such an archive, and restore it. Disaster
# recovery only (one-way backup -> restore). See docs/private-backup.md
# and issue #60.
#
# Encryption uses an age identity (X25519). backup encrypts to the public
# recipient (no secret needed to back up); verify/restore decrypt with the
# identity, supplied from 1Password (#51) via --identity-command so the
# secret never touches disk. The whole tar is encrypted, so the archive
# may safely contain secrets that leak into config files.
#
# Never wired into `chezmoi apply`. backup runs by hand or from the
# private-backup-auto module's launchd job (#671); verify and restore run
# by hand only. Refuses to run unless the host's real profile grants
# allowSecretsAccess.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-policy.sh
source "$SCRIPT_DIR/lib-policy.sh"

TOOL_NAME="private-backup.sh"
TOOL_VERSION="1"
MANIFEST_SCHEMA_VERSION="1"
# Canonical home-relative location of the local supplement. backup captures
# the supplement itself as ordinary payload at this path (whatever path
# --local-supplement named), so restore lands it here and the next backup
# from the restored home reads it without any flag (#208).
SUPPLEMENT_HOME_PATH=".config/dotfiles/backup-paths.local"
DEFAULT_LOCAL_SUPPLEMENT="$HOME/$SUPPLEMENT_HOME_PATH"
DEFAULT_RECIPIENT_FILE="$HOME/.config/dotfiles/private-backup.recipient"
MARKER_FILE="$HOME/.local/state/dotfiles/private-backup.json"
# The temps a run may make, script-global (not local) so cleanup_temps,
# registered once at the bottom, sees them after the function that made
# them returned; empty until made, so the cleanup can run before that
# under set -u (#358). backup: the 0700 staging (plaintext config), the
# self-check dir (the tar and its extracted copy) and three list files, the
# run's own partial-output dir next to --out and the marker temp (#398).
# verify / restore: the 0700 workdir the archive is decrypted and extracted
# into.
staging="" selfcheck="" declared="" seen_paths="" dir_listing="" workdir=""
partial_dir="" marker_tmp=""

usage() {
  cat >&2 <<EOF
usage:
  $TOOL_NAME backup --out PATH [--recipient AGE1... | --recipients-file PATH]
                    [--local-supplement PATH] [--yes]
  $TOOL_NAME verify --in PATH (--identity PATH | --identity-command CMD)
  $TOOL_NAME restore --in PATH (--identity PATH | --identity-command CMD)
                     [--apply] [--skip-existing] [--target-home DIR]

backup: resolve the public baseline (.chezmoidata/backup-paths.yaml) plus the
  local supplement, capture the files into a machine-neutral, age-encrypted
  archive at --out, and update the state marker. Recipient defaults to
  $DEFAULT_RECIPIENT_FILE when no flag is given.
  The supplement itself is captured as $SUPPLEMENT_HOME_PATH (its
  --local-supplement path is backup-time input only, never recorded), so
  restore lands it there. Before encrypting, the tar is self-checked: it is
  extracted into a 0700 temp and put through the same tests verify/restore
  apply; on failure nothing is written and the marker is left unchanged.
verify: decrypt --in into a 0700 temp dir and check it against its manifest
  (checksums, modes, no extra files, safe home-relative paths). Read-only;
  never writes into \$HOME.
restore: verify --in, then restore its files into \$HOME (or --target-home).
  Dry-run by default; --apply performs it, moving any displaced file into a
  timestamped backup dir first. --skip-existing leaves existing files
  untouched. Refuses to write through a symlinked parent directory.

All refuse unless the host profile grants allowSecretsAccess.
EOF
}

# require_option_value OPTION ARGC [NEXT] — a usage error (2) unless OPTION
# is followed by a value. Called with the parser's $# and $2: without the
# check, `shift 2` past the end ended the run under set -e with no message,
# and `--out --yes` took "--yes" as the archive path (#330). A value that
# starts with "-" is refused too, as the next option or a path that rm / mv
# would read as one (write such a path as ./-name).
require_option_value() {
  if [[ "$2" -lt 2 || "${3:-}" == -* ]]; then
    fail "$1 needs a value"
    usage
    return 2
  fi
}

sha256_of() {
  shasum -a 256 < "$1" | awk '{print $1}'
}

# stage_file SRC REL MANIFEST STAGING
# Copy the regular file SRC into STAGING/files/REL (mode preserved) and
# append its {path, mode, size, sha256} row to MANIFEST's files[]. REL is
# the home-relative manifest path; the caller has already safety-checked it
# and deduplicated it against seen_paths. The parent is cut with parameter
# expansion, not dirname: dirname reads a REL that starts with "-" as an
# option and fails, so the file under it could not be staged (#414; restore
# had the same problem, #397).
stage_file() {
  local src="$1" rel="$2" manifest="$3" staging="$4" mode size hash
  mode="$(file_mode "$src")"
  size="$(wc -c < "$src" | tr -d ' ')"
  hash="$(sha256_of "$src")"
  case "$rel" in
    */*) mkdir -p "$staging/files/${rel%/*}" ;;
  esac
  cp -p "$src" "$staging/files/$rel"
  P="$rel" M="$mode" SZ="$size" H="$hash" \
    yq -i -p=json -o=json '.files += [{"path": strenv(P), "mode": strenv(M), "size": (strenv(SZ) | tonumber), "sha256": strenv(H)}]' "$manifest"
}

# name_is_dropped_by_tar REL — whether macOS's tar leaves the file REL out of
# an archive without a word (#751): it takes a name that starts with "._",
# and everything below such a directory, for the metadata of another file.
# Refused on every platform, so that an archive does not depend on where it
# was made.
name_is_dropped_by_tar() {
  [[ "/$1" == */._* ]]
}

# Whether HOME/REL is absent for certain (absence_confirmed in lib-policy):
# under a directory without search permission [[ -e ]] is false for a file
# that may exist (#414), and backup must not report it as an absent optional
# file. The local supplement, which --local-supplement may name anywhere,
# calls absence_confirmed directly (#421). REL is a validated relative path
# (backup_path_is_safe). Returns 0 when absence is confirmed.
path_absence_confirmed() {
  absence_confirmed "$HOME/$1"
}

# physical_dir DIR — DIR as an absolute path with symlinks and ".." resolved
# through its longest existing directory prefix (cd -P, CDPATH cleared); the
# components below that prefix, which do not exist yet, follow as written
# with "." and ".." folded. Printed with a trailing "/" so that a command
# substitution keeps a name that ends in a newline. Only for comparing two
# paths (#717); every step is parameter expansion, not dirname / basename.
physical_dir() {
  local dir="$1" head rest="" comp resolved
  [[ "$dir" == /* ]] || dir="$PWD/$dir"
  head="$dir"
  while [[ ! -d "$head" ]]; do
    comp="${head##*/}"
    rest="$comp${rest:+/$rest}"
    head="${head%/*}"
    [[ -n "$head" ]] || head="/"
  done
  if ! resolved="$(CDPATH='' cd -P -- "$head" 2>/dev/null && pwd -P && printf x)"; then
    printf '%s/' "${dir%/}"
    return 0
  fi
  resolved="${resolved%x}"
  resolved="${resolved%$'\n'}"
  resolved="${resolved%/}"
  while [[ -n "$rest" ]]; do
    comp="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    case "$comp" in
      "" | .) ;;
      ..) resolved="${resolved%/*}" ;;
      *) resolved="$resolved/$comp" ;;
    esac
  done
  printf '%s/' "$resolved"
}

# lower_name NAME — NAME in ASCII lower case, with a trailing "_" so that a
# command substitution keeps a trailing newline of NAME.
lower_name() {
  local lowered
  lowered="$(printf '%s_' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  printf '%s' "$lowered"
}

# paths_fold_equal A B — whether paths A and B are equal when compared the
# way a case-insensitive file system compares names (APFS, the macOS
# default): Unicode case folding of the NFD form, so that the Kelvin sign
# U+212A matches "k" (Codex review, PR #727). A path that is not valid UTF-8
# is compared with ASCII case folding only. Without a working perl the
# comparison falls back to ASCII case folding; the check before the marker
# rename still keeps the archive then.
paths_fold_equal() {
  local rc=0
  # perl's own environment could change how it reads the arguments: a
  # PERL_UNICODE that decodes them already makes the decode below fail and
  # fall back to ASCII (Codex review, PR #727), and PERL5OPT / PERL5LIB /
  # PERLLIB (read when PERL5LIB is unset) could load other code. Clear them,
  # and -C0 turns the decoding of @ARGV off.
  env -u PERL_UNICODE -u PERL5OPT -u PERL5LIB -u PERLLIB perl -C0 -e '
    use strict; use warnings; use feature "fc";
    use Unicode::Normalize qw(NFD);
    use Encode qw(decode);
    sub key {
      my $bytes = shift;
      my $text = eval { decode("UTF-8", $bytes, Encode::FB_CROAK | Encode::LEAVE_SRC) };
      return lc($bytes) unless defined $text;
      return NFD(fc(NFD($text)));
    }
    exit(key($ARGV[0]) eq key($ARGV[1]) ? 0 : 1);
  ' -- "$1" "$2" 2>/dev/null || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  [[ "$(lower_name "$1")" == "$(lower_name "$2")" ]]
}

# split_dir DIR — set split_head to the deepest existing directory on DIR's
# path (DIR made absolute) and split_rest to the components below it, as
# written. The two globals keep a name that ends in a newline intact.
split_dir() {
  local comp
  split_head="$1"
  [[ "$split_head" == /* ]] || split_head="$PWD/$split_head"
  split_rest=""
  while [[ ! -d "$split_head" ]]; do
    comp="${split_head##*/}"
    split_rest="$comp${split_rest:+/$split_rest}"
    split_head="${split_head%/*}"
    [[ -n "$split_head" ]] || split_head="/"
  done
}

# fold_rest REST — REST with "." dropped and ".." folded into the component
# before it (a ".." with nothing before it is kept), each component followed
# by "/" (so a command substitution keeps a trailing newline of a name).
fold_rest() {
  local rest="$1" comp out=""
  while [[ -n "$rest" ]]; do
    comp="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    case "$comp" in
      "" | .) ;;
      ..)
        if [[ -n "$out" && "$out" != ../ && "$out" != */../ ]]; then
          out="${out%/}"
          if [[ "$out" == */* ]]; then out="${out%/*}/"; else out=""; fi
        else
          out="$out../"
        fi
        ;;
      *) out="$out$comp/" ;;
    esac
  done
  printf '%s' "$out"
}

# out_names_marker OUT — whether OUT is (or would create) the backup marker,
# for the check before staging (#717). Equal when:
# - the same file (-ef, also through a symlink);
# - the same path once both directories are resolved as physical_dir does,
#   the whole paths compared the way a case-insensitive file system compares
#   names (paths_fold_equal);
# - or the deepest existing directories on both paths are the same (-ef: a
#   path that cd -P does not rewrite, such as a firmlink) and the components
#   below them, with the names, compare equal the same way.
# On a case-sensitive file system that also refuses a path that differs only
# by case, which is harmless: name the archive differently.
out_names_marker() {
  local out="$1" out_dir out_base marker_dir marker_base out_head out_rest
  [[ "$out" -ef "$MARKER_FILE" ]] && return 0
  if [[ "$out" == */* ]]; then
    out_dir="${out%/*}"
    out_base="${out##*/}"
    [[ -n "$out_dir" ]] || out_dir="/"
  else
    out_dir="."
    out_base="$out"
  fi
  marker_dir="${MARKER_FILE%/*}"
  marker_base="${MARKER_FILE##*/}"
  paths_fold_equal "$(physical_dir "$out_dir")$out_base" "$(physical_dir "$marker_dir")$marker_base" && return 0
  split_dir "$out_dir"
  out_head="$split_head" out_rest="$split_rest"
  split_dir "$marker_dir"
  [[ "$out_head" -ef "$split_head" ]] \
    && paths_fold_equal "$(fold_rest "$out_rest")$out_base" "$(fold_rest "$split_rest")$marker_base"
}

# Whether a single tar member NAME is allowed in a private-backup archive.
# Members carry a leading "./"; after stripping it (and any trailing "/"
# on directory entries) only manifest.json, backup-paths.local, the files/
# tree, and the implied directories are permitted. Rejects absolute paths,
# "..", control characters, and anything outside that set. Returns 0/1;
# prints nothing. A top-level backup-paths.local is the pre-#208 archive
# layout: still accepted so old archives verify and restore, but it is
# neither verified nor restored (the supplement now travels inside files/);
# new archives do not emit it.
member_name_is_allowed() {
  local n="${1#./}"
  n="${n%/}"
  [[ -z "$n" || "$n" == "." ]] && return 0
  case "$n" in
    /* | *..* | *[[:cntrl:]]*) return 1 ;;
  esac
  case "$n" in
    manifest.json | backup-paths.local | files) return 0 ;;
    files/*) backup_path_is_safe "${n#files/}" ;;
    *) return 1 ;;
  esac
}

# Validate every member of a tar BEFORE extracting it. The backup
# recipient is a public key, so anyone holding it can craft an archive
# that decrypts cleanly; tar would otherwise process path traversal,
# absolute paths, and symlink-write-through during extraction, before any
# manifest check runs. Reject the whole archive on (a) any member whose
# type is not a regular file or directory (symlink / hardlink / device /
# fifo), or (b) any disallowed or unsafe member name. Returns 0 if every
# member is safe to extract into an isolated temp.
validate_tar_members() {
  local archive="$1" listdir
  listdir="$(dirname "$archive")"
  local tlist="$listdir/.tlist" vlist="$listdir/.tvlist"
  # Capture the listings to files (not via a process substitution) so a
  # `tar` that fails to even list a corrupt archive fails closed here,
  # rather than its non-zero status being swallowed by the pipe.
  if ! tar -tf "$archive" > "$tlist" 2>/dev/null; then
    fail "could not list archive members; rejected before extraction"
    return 1
  fi
  if ! tar -tvf "$archive" > "$vlist" 2>/dev/null; then
    fail "could not list archive members; rejected before extraction"
    return 1
  fi
  # Type pass: the ls-style first character of `tar -tvf` is portable
  # across BSD (macOS) and GNU tar. Anything but "-" (regular) or "d"
  # (directory) is rejected (symlink "l", hardlink "h", device/fifo). This
  # is the listing, not the header: bsdtar takes the column from the
  # header's mode, so a hardlink header carrying a regular file's mode
  # lists as "-" (GNU tar goes by the type flag). What tar actually made is
  # checked again after extraction (validate_extracted_tree, #335).
  local tc
  while IFS= read -r tc; do
    [[ -z "$tc" ]] && continue
    if [[ "$tc" != "-" && "$tc" != "d" ]]; then
      fail "archive has a non-regular member (symlink/hardlink/special); rejected before extraction"
      return 1
    fi
  done < <(awk '{print substr($1,1,1)}' "$vlist")
  # Name pass: reject traversal / absolute / disallowed members. A member
  # name containing a newline is split across lines here, but that cannot
  # cause an escape: the type pass already excludes symlinks, every line
  # fragment is still checked (a "../" fragment is rejected), and any
  # surviving odd name is caught downstream as a file not in the manifest.
  # Backup itself never emits such names (control chars are rejected at
  # capture time).
  local name
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    if ! member_name_is_allowed "$name"; then
      fail "archive has a disallowed member name; rejected before extraction"
      return 1
    fi
  done < "$tlist"
  return 0
}

# validate_extracted_tree DIR — the second check on the member types, on
# what tar actually made in the 0700 temp rather than on its listing (#335):
# every entry must be a regular file or a directory, and no regular file
# may carry a second link (a hardlink to another member, or to anything
# outside the temp). Backup never writes either (it stages each file with
# `cp -p`), so any of them means a crafted archive. Runs before anything is
# read or copied out of the temp; names are not printed (they are archive
# data). A tree find cannot fully walk (a directory the archive left
# unreadable) is rejected too.
validate_extracted_tree() {
  local dir="$1" found
  if ! found="$(find "$dir" -mindepth 1 ! -type f ! -type d -print 2>/dev/null)"; then
    fail "could not inspect the extracted archive; rejected before anything is restored"
    return 1
  fi
  if [[ -n "$found" ]]; then
    fail "archive extracted a non-regular member (symlink/special); rejected after extraction, before anything is restored"
    return 1
  fi
  if ! found="$(find "$dir" -type f -links +1 -print 2>/dev/null)"; then
    fail "could not inspect the extracted archive; rejected before anything is restored"
    return 1
  fi
  if [[ -n "$found" ]]; then
    fail "archive extracted a hardlinked member; rejected after extraction, before anything is restored"
    return 1
  fi
  return 0
}

# remove_workdir DIR — the cleanup of a 0700 temp that holds plaintext:
# backup's staging and self-check dir, and the one a foreign archive was
# extracted into (verify / restore). `tar -xp` restores the archive's
# modes, so a crafted archive can leave a directory without permissions
# (mode 000) that a plain `rm -rf` cannot empty as a non-root user, keeping
# decrypted content on disk. Directories are opened first, without following
# symlinks (find does not follow them, and -type d never matches one), then
# removed; errors stay quiet (they would carry archive-derived names). What
# still could not be removed is named by the temp's own path (#335).
# On macOS `cp -p` and `tar -xp` also copy the file flags and the ACL, and a
# copy that is immutable (uchg), append-only (uappnd) or denied deletion
# cannot be removed either, so those are cleared first (#751). Only on a
# file whose every link is in the temp: a crafted archive can hold a
# hardlink to a file outside, whose flags are not ours to change. A file
# with more links than names found here is such a one and stays. find picks
# each file for the same reason: "chmod -RN" follows a symlink to its target.
# The names of files with more than one link go through a pipe, NUL-ended:
# their number is the archive's choice, and an argument or the environment
# has a size limit. Without perl such a file stays and is warned about.
# The flags go before the ACL, in one shell: chmod -N fails on an immutable
# file, and macOS's find may run a second "-exec ... +" before the first.
remove_workdir() {
  local dir="$1"
  [[ -n "$dir" && -e "$dir" ]] || return 0
  if [[ "$(uname)" == "Darwin" ]]; then
    find "$dir" -type d -exec /bin/sh -c \
      '/usr/bin/chflags nouchg,nouappnd "$1"; /bin/chmod -N "$1"; /bin/chmod u+rwx "$1"' sh {} \; 2>/dev/null || true
    find "$dir" -type f -links 1 -exec /bin/sh -c \
      '/usr/bin/chflags nouchg,nouappnd "$@"; /bin/chmod -N "$@"' sh {} + 2>/dev/null || true
    find "$dir" -type f -links +1 -print0 2>/dev/null \
      | env -u PERL_UNICODE -u PERL5OPT -u PERL5LIB -u PERLLIB perl -0 -ne '
          chomp;
          my @st = lstat $_ or next;
          my $id = "$st[0]:$st[1]";
          $links{$id} = $st[3];
          push @{ $names{$id} }, $_;
          END {
            for my $id (keys %names) {
              next if @{ $names{$id} } != $links{$id};
              print map { "$_\0" } @{ $names{$id} };
            }
          }' 2>/dev/null \
      | xargs -0 /bin/sh -c \
        '/usr/bin/chflags nouchg,nouappnd "$@"; /bin/chmod -N "$@"' sh 2>/dev/null || true
  else
    find "$dir" -type d -exec chmod u+rwx {} \; 2>/dev/null || true
  fi
  rm -rf "$dir" 2>/dev/null || true
  if [[ -e "$dir" ]]; then
    warn "could not remove the temp $dir completely; remove it by hand (it may hold private config in clear)"
  fi
  return 0
}

# cleanup_temps — remove whatever temp the run made (the variables above):
# backup's list files, and through remove_workdir its staging and self-check
# dir and the workdir of verify / restore. Registered once, at the bottom,
# for EXIT and for INT / TERM (#358): with an EXIT trap alone, a second
# Ctrl-C arriving while that trap was already removing the temp ended the
# script half-way through it and left the plaintext behind (bash 3.2 and 5
# alike). On INT / TERM the cleanup runs first; then the trap is dropped and
# the same signal ends the script, so the caller still sees an interrupted
# run, and the EXIT trap runs the cleanup once more, which is harmless:
# every step skips what is unset or already gone. Each trap ignores INT
# and TERM while it cleans up (see the bottom), so no further signal kills
# an rm half-way; a removal that fails all the same is warned about, not
# left to errexit, which would skip the removals after it and end the run
# by an exit before an INT / TERM trap re-sends its signal (#358 review).
# Returns 0 like remove_workdir (a trap body runs under set -e).
cleanup_temps() {
  local t
  for t in "$staging" "$selfcheck" "$workdir"; do
    remove_workdir "$t"
  done
  for t in "$declared" "$seen_paths" "$dir_listing" "$marker_tmp"; do
    [[ -z "$t" ]] || rm -f "$t" || warn "could not remove the temp $t; remove it by hand"
  done
  [[ -z "$partial_dir" ]] || rm -rf "$partial_dir" || warn "could not remove the temp $partial_dir; remove it by hand"
  return 0
}

# Require age and yq up front; both are fail-closed dependencies.
require_tools() {
  local missing=0
  if ! command -v age >/dev/null 2>&1; then
    fail "age not found; install it (brew install age). See docs/private-backup.md"
    missing=1
  fi
  if ! require_yq; then
    missing=1
  fi
  [[ "$missing" -eq 0 ]]
}

# Append the declared paths of a backup-paths file to a staging list as
# "origin|type|category|path" rows. Fails closed on a parse error so a
# broken supplement never silently captures nothing. A missing optional
# file is not an error (returns 0, emits nothing); the baseline catalog is
# not optional, and cmd_backup checks it before calling this (#575).
collect_declared() {
  local file="$1" origin="$2" out="$3"
  [[ -f "$file" ]] || return 0
  local rows
  if ! rows="$(backup_paths_in "$file")"; then
    fail "could not parse backup paths from $file"
    return 1
  fi
  # A valid file with no entries declares nothing (an empty here-string would
  # otherwise read as one blank row).
  [[ -n "$rows" ]] || return 0
  local line type category path known_types
  known_types="$(known_backup_path_types)"
  while IFS= read -r line; do
    type="${line%%|*}"; line="${line#*|}"
    category="${line%%|*}"; line="${line#*|}"
    path="$line"
    # backup_paths_in validated the whole file (#246): an entry without a
    # path can no longer reach here, so treat one as a broken invariant
    # rather than skipping it silently.
    if [[ -z "$path" ]]; then
      fail "internal: empty backup path row after validation in $file"
      return 1
    fi
    # The shared parser only checks that a type is a plain string, so an
    # unknown one (`directory`) reached the manifest and stopped the backup
    # at the self-check with an unexplained "invalid manifest schema" (#330).
    # Name the entry here instead, by the rule validate-policy applies to
    # the baseline.
    if [[ -n "$type" ]] && ! grep -Fxq -- "$type" <<< "$known_types"; then
      fail "unknown backup path type in $file: $path: $type (known: ${known_types//$'\n'/, })"
      return 1
    fi
    printf '%s|%s|%s|%s\n' "$origin" "$type" "$category" "$path" >> "$out"
  done <<< "$rows"
  return 0
}

cmd_backup() {
  local out="" recipient="" recipients_file="" local_supplement="$DEFAULT_LOCAL_SUPPLEMENT"
  local assume_yes=0 supplement_named=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --out) require_option_value --out "$#" "${2:-}" || return 2; out="$2"; shift 2 ;;
      --recipient) require_option_value --recipient "$#" "${2:-}" || return 2; recipient="$2"; shift 2 ;;
      --recipients-file) require_option_value --recipients-file "$#" "${2:-}" || return 2; recipients_file="$2"; shift 2 ;;
      --local-supplement) require_option_value --local-supplement "$#" "${2:-}" || return 2; local_supplement="$2"; supplement_named=1; shift 2 ;;
      --yes) assume_yes=1; shift ;;
      *) fail "unknown backup argument: $1"; usage; return 2 ;;
    esac
  done

  if [[ -z "$out" ]]; then
    fail "backup requires --out PATH"
    usage
    return 2
  fi
  if [[ -d "$out" ]]; then
    fail "backup --out must be a file path, not an existing directory: $out"
    return 2
  fi
  # The marker is renamed over its path after the archive is renamed over
  # --out, so an --out that names the marker would end with the archive
  # replaced by the record and exit 0 (#717). out_names_marker compares the
  # same file, another spelling, a relative path, a not yet existing marker
  # dir and a name that differs only by case. A check before the marker
  # rename backs this up.
  if out_names_marker "$out"; then
    fail "backup --out must not be the backup marker: $out"
    return 2
  fi

  # Runtime gate first: refuse outright where the profile forbids secrets.
  require_secrets_access || return 1
  require_tools || return 1

  # Resolve the recipient: explicit flag wins, then the recipients file,
  # then the default recipient file. The public key is not secret, but it
  # is not committed to the repo either; absence is a fail-closed usage
  # error (we never silently produce an unencryptable/unaddressed archive).
  local age_recipient_args=()
  if [[ -n "$recipient" && -n "$recipients_file" ]]; then
    fail "use only one of --recipient / --recipients-file"
    return 2
  fi
  if [[ -n "$recipient" ]]; then
    age_recipient_args=(-r "$recipient")
  elif [[ -n "$recipients_file" ]]; then
    [[ -f "$recipients_file" ]] || { fail "recipients file not found: $recipients_file"; return 2; }
    age_recipient_args=(-R "$recipients_file")
  elif [[ -f "$DEFAULT_RECIPIENT_FILE" ]]; then
    age_recipient_args=(-R "$DEFAULT_RECIPIENT_FILE")
  else
    fail "no recipient: pass --recipient/--recipients-file or create $DEFAULT_RECIPIENT_FILE"
    return 2
  fi

  # The local supplement lists the private paths, so a backup without it
  # misses every one of them (#421). None at the default location is normal
  # (no supplement kept); one named with --local-supplement must be there,
  # like a recipients file (a mistyped path dropped them all). Absence must
  # also be certain: under a directory without search permission [[ -f ]] is
  # false for a supplement that exists (#414), and then what is missing
  # cannot be told, so the backup stops, as it does for an unreadable one. A
  # symlink that leads to no regular file (dangling, or through such a
  # directory; its own parent is searchable) stops it too (Codex review, PR
  # #426).
  local supplement_present=0
  if [[ -f "$local_supplement" ]]; then
    supplement_present=1
  elif [[ -L "$local_supplement" ]]; then
    fail "local supplement is a symlink that leads to no regular file (dangling, or through a directory without search permission): $local_supplement"
    return 1
  elif ! absence_confirmed "$local_supplement"; then
    fail "cannot tell whether the local supplement exists, a parent directory is not searchable: $local_supplement"
    return 1
  elif [[ "$supplement_named" -eq 1 ]]; then
    fail "local supplement not found or not a regular file: $local_supplement"
    return 2
  fi

  # The baseline catalog is tracked in the repo, not optional like the
  # supplement. collect_declared skips a missing file, so a checkout without
  # it backed up only what the supplement lists, recorded that as complete
  # and replaced the previous archive (#575). Stop before anything is written.
  if [[ ! -f "$BACKUP_PATHS_FILE" ]]; then
    fail "backup catalog not found or not a regular file: $BACKUP_PATHS_FILE (it is tracked in the repo; restore the checkout)"
    return 1
  fi

  section "private-backup: resolve targets"

  # Script-global; cleanup_temps removes them (the 0700 staging holds
  # plaintext config). Each is made from a template under TMPDIR, as
  # the staging is: BSD mktemp (macOS) without a template ignores TMPDIR
  # and uses the per-user temp dir (#372).
  declared="$(mktemp "${TMPDIR:-/tmp}/private-backup-declared.XXXXXX")"
  seen_paths="$(mktemp "${TMPDIR:-/tmp}/private-backup-seen.XXXXXX")"
  # Per-directory find listing (NUL-delimited), outside the staging so it
  # never lands in the archive; reused for every declared directory.
  dir_listing="$(mktemp "${TMPDIR:-/tmp}/private-backup-listing.XXXXXX")"
  staging="$(mktemp -d "${TMPDIR:-/tmp}/private-backup.XXXXXX")"
  chmod 700 "$staging"

  collect_declared "$BACKUP_PATHS_FILE" baseline "$declared" || return 1
  # A catalog that declares nothing drops the baseline the same way
  # (validate-policy refuses one too).
  if ! grep -q '^baseline|' "$declared"; then
    fail "backup catalog declares no paths: $BACKUP_PATHS_FILE"
    return 1
  fi
  if [[ "$supplement_present" -eq 1 ]]; then
    collect_declared "$local_supplement" local "$declared" || return 1
    item "local supplement present (captured as $SUPPLEMENT_HOME_PATH; entries not listed)"
  else
    item "no local supplement at $local_supplement"
  fi

  mkdir -p "$staging/files"
  local manifest="$staging/manifest.json"
  TV="$TOOL_VERSION" SV="$MANIFEST_SCHEMA_VERSION" TN="$TOOL_NAME" \
    CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    yq -n -o=json '{
      "schema_version": (strenv(SV) | tonumber),
      "tool": strenv(TN),
      "tool_version": strenv(TV),
      "created_at": strenv(CREATED),
      "entries": [],
      "files": []
    }' > "$manifest"

  local line origin type category path target captured=0 skipped=0 supplement_captured=0
  # Set when a declared directory could not be enumerated completely (#242);
  # recorded in the marker so doctor can show it after the fact. Also set when
  # a file that exists could not be read (#398): unlike an absent optional
  # file, real configuration is then missing from the archive.
  local capture_incomplete=0 incomplete_dirs=0 unreadable_files=0 unchecked_paths=0 unnamable_files=0
  local refused_paths=0 find_rc
  # The supplement itself goes in first, as ordinary payload at its canonical
  # path (#208): restore then lands it with the same dry-run / skip-existing /
  # displace / symlink rules as every other file, verify hashes it, and the
  # next backup from the restored home finds it at the default location.
  # Recording the canonical path in seen_paths first means a baseline / local
  # declaration of that same path is deduplicated below (this copy wins; no
  # second entry or file). The --local-supplement source path is never
  # recorded.
  if [[ "$supplement_present" -eq 1 ]]; then
    printf '%s\n' "$SUPPLEMENT_HOME_PATH" >> "$seen_paths"
    P="$SUPPLEMENT_HOME_PATH" \
      yq -i -p=json -o=json '.entries += [{"path": strenv(P), "type": "file", "category": "supplement", "origin": "supplement"}]' "$manifest"
    stage_file "$local_supplement" "$SUPPLEMENT_HOME_PATH" "$manifest" "$staging"
    captured=$((captured + 1))
    supplement_captured=1
  fi
  while IFS= read -r line; do
    origin="${line%%|*}"; line="${line#*|}"
    type="${line%%|*}"; line="${line#*|}"
    category="${line%%|*}"; line="${line#*|}"
    path="$line"
    [[ -z "$path" ]] && continue
    # Defence in depth: the catalog is validated, but the (non-committed)
    # local supplement is not, so re-check every path at runtime. What a
    # refused line names can be missing from the archive (unless another
    # line covers it), so the capture is incomplete (#751); whether it
    # exists is not looked up, since the path may lead out of the home.
    if ! backup_path_is_safe "$path"; then
      warn "skip unsafe path (origin=$origin): $path"
      skipped=$((skipped + 1))
      refused_paths=$((refused_paths + 1))
      capture_incomplete=1
      continue
    fi
    if grep -Fxq -- "$path" "$seen_paths"; then
      continue
    fi
    printf '%s\n' "$path" >> "$seen_paths"

    # Record the declared entry (metadata) regardless of capture outcome.
    P="$path" T="$type" C="$category" O="$origin" \
      yq -i -p=json -o=json '.entries += [{"path": strenv(P), "type": strenv(T), "category": strenv(C), "origin": strenv(O)}]' "$manifest"

    target="$HOME/$path"
    if [[ -L "$target" ]]; then
      warn "skip symlink (not captured): $path"
      skipped=$((skipped + 1))
      continue
    fi
    if [[ ! -e "$target" ]]; then
      skipped=$((skipped + 1))
      if path_absence_confirmed "$path"; then
        warn "declared but absent (skipped): $path"
      else
        # It may exist and hold configuration this archive lacks, so the
        # capture is incomplete, like an existing unreadable file (#414).
        warn "cannot tell whether it exists, a parent directory is not searchable (skipped): $path"
        unchecked_paths=$((unchecked_paths + 1))
        capture_incomplete=1
      fi
      continue
    fi

    if [[ "$type" == "dir" || ( -z "$type" && -d "$target" ) ]]; then
      if [[ ! -d "$target" ]]; then
        warn "declared dir is not a directory (skipped): $path"
        skipped=$((skipped + 1))
        continue
      fi
      # Capture regular files only (find -type f excludes symlinks and
      # special files), preserving the home-relative path layout. NUL
      # delimiting tolerates odd names; each captured path still gets the
      # same safety checks as a declared entry (a control character or a
      # ".." segment would otherwise corrupt the manifest or trip verify).
      # The listing goes through a file, not a process substitution, so
      # find's exit status is kept (#242): an unreadable subdirectory makes
      # find exit 1 AFTER listing what it could, and a `< <(find ...)` loop
      # would swallow that and report a complete backup. The partial listing
      # is still captured (the unreadable-file contract: warn + skip and
      # continue), but the run is marked incomplete below.
      local f rel
      find_rc=0
      find "$target" -type f -print0 > "$dir_listing" 2>/dev/null || find_rc=$?
      while IFS= read -r -d '' f; do
        rel="${f#"$HOME"/}"
        # A file that exists and is left out makes the capture incomplete,
        # like an unreadable one, and is named (#751).
        if ! backup_path_is_safe "$rel" || name_is_dropped_by_tar "$rel"; then
          warn "skip a file whose name the archive cannot carry under $path: $rel"
          skipped=$((skipped + 1))
          unnamable_files=$((unnamable_files + 1))
          capture_incomplete=1
          continue
        fi
        # Deduplicate against paths already captured (a declared file inside
        # this dir, or an overlapping dir declaration) so the manifest never
        # lists the same file twice; restore would otherwise process it
        # twice and misreport created/displaced counts.
        if grep -Fxq -- "$rel" "$seen_paths"; then
          continue
        fi
        printf '%s\n' "$rel" >> "$seen_paths"
        if [[ ! -r "$f" ]]; then
          warn "skip unreadable file under $path: $rel"
          skipped=$((skipped + 1))
          unreadable_files=$((unreadable_files + 1))
          capture_incomplete=1
          continue
        fi
        stage_file "$f" "$rel" "$manifest" "$staging"
        captured=$((captured + 1))
      done < "$dir_listing"
      if [[ "$find_rc" -ne 0 ]]; then
        # One skipped entry per directory whose enumeration failed — not a
        # count of the files it could not list (that number is unknowable).
        warn "directory enumeration incomplete (find exit $find_rc; entries under it could not all be listed): $path"
        skipped=$((skipped + 1))
        incomplete_dirs=$((incomplete_dirs + 1))
        capture_incomplete=1
      fi
    else
      if [[ ! -f "$target" ]]; then
        warn "declared file is not a regular file (skipped): $path"
        skipped=$((skipped + 1))
        continue
      fi
      if [[ ! -r "$target" ]]; then
        warn "unreadable (skipped): $path"
        skipped=$((skipped + 1))
        unreadable_files=$((unreadable_files + 1))
        capture_incomplete=1
        continue
      fi
      if name_is_dropped_by_tar "$path"; then
        warn "skip a file whose name the archive cannot carry: $path"
        skipped=$((skipped + 1))
        unnamable_files=$((unnamable_files + 1))
        capture_incomplete=1
        continue
      fi
      stage_file "$target" "$path" "$manifest" "$staging"
      captured=$((captured + 1))
    fi
  done < "$declared"

  # The supplement alone is not a backup: an archive that carries the list
  # but none of the files it lists is as empty as before #208.
  if [[ "$captured" -le "$supplement_captured" ]]; then
    fail "no files captured; refusing to write an empty archive"
    return 1
  fi

  section "private-backup: self-check manifest"
  # Pack the staging, extract that tar and run the exact acceptance test
  # verify / restore will run on it (#224, #751): an archive they would
  # reject is never written as a success. Checking the staging itself missed
  # what tar does to a name. The very tar checked here is the one encrypted
  # below; only the decryption is left to `verify`, since it needs the
  # identity, which backup does not hold. "-C staging ." keeps the archive
  # paths relative (no absolute home path in the archive). A failed
  # self-check writes no new archive (an existing --out is kept untouched);
  # the marker is only written after a successful write below.
  # Script-global for cleanup_temps, like staging; as private as that one.
  selfcheck="$(mktemp -d "${TMPDIR:-/tmp}/private-backup-check.XXXXXX")"
  chmod 700 "$selfcheck"
  local packed="$selfcheck/archive.tar"
  mkdir "$selfcheck/extract"
  if ! TMPDIR="$selfcheck" tar -cf "$packed" -C "$staging" .; then
    fail "could not pack the staging; no archive written"
    return 1
  fi
  if ! extract_checked "$packed" "$selfcheck/extract" || ! check_manifest "$selfcheck/extract" "$selfcheck"; then
    fail "staging failed self-check; no archive written"
    return 1
  fi

  section "private-backup: confirm"
  ok "captured files: $captured"
  [[ "$skipped" -gt 0 ]] && warn "skipped entries: $skipped"
  # Incomplete is distinct from ordinary skips (an optional baseline file
  # being absent is normal); the marker records it so doctor can still tell
  # later. The self-check above proves the tar and manifest agree — it
  # cannot prove the capture was complete, which is what this flag is for.
  if [[ "$capture_incomplete" -eq 1 ]]; then
    local incomplete_what=""
    [[ "$incomplete_dirs" -eq 0 ]] || incomplete_what="enumeration failed for $incomplete_dirs declared director(y/ies)"
    if [[ "$unreadable_files" -gt 0 ]]; then
      [[ -z "$incomplete_what" ]] || incomplete_what+=" and "
      incomplete_what+="$unreadable_files existing file(s) could not be read"
    fi
    if [[ "$unchecked_paths" -gt 0 ]]; then
      [[ -z "$incomplete_what" ]] || incomplete_what+=" and "
      incomplete_what+="$unchecked_paths declared path(s) could not be checked (a parent directory is not searchable)"
    fi
    if [[ "$unnamable_files" -gt 0 ]]; then
      [[ -z "$incomplete_what" ]] || incomplete_what+=" and "
      incomplete_what+="$unnamable_files existing file(s) have a name the archive cannot carry"
    fi
    if [[ "$refused_paths" -gt 0 ]]; then
      [[ -z "$incomplete_what" ]] || incomplete_what+=" and "
      incomplete_what+="$refused_paths declared path(s) were refused as unsafe or not canonical"
    fi
    warn "capture INCOMPLETE: $incomplete_what; files can be missing from this archive (fix the entries warned about above and back up again)"
  fi
  item "destination: $out"
  if [[ "$assume_yes" -ne 1 ]]; then
    printf '[info] - proceed and write the encrypted archive? [y/N] ' >&2
    local reply=""
    # Both no-TTY and a declined prompt return non-zero: a run that wrote no
    # archive must not exit 0, or unattended runs (cron/CI without --yes)
    # would report success while backups silently never happen.
    if ! read -r reply < /dev/tty 2>/dev/null; then
      printf '\n' >&2
      fail "no TTY for confirmation; pass --yes for unattended runs"
      return 1
    fi
    case "$reply" in
      y | Y | yes | YES) ;;
      *) warn "aborted by user; nothing written"; return 1 ;;
    esac
  fi

  section "private-backup: write archive"
  # Encrypt the tar the self-check accepted.
  # age writes into this run's own dir next to --out (mktemp -d), and the
  # file is then renamed onto --out within the same file system. A fixed
  # "$out.partial" was shared by every run with the same --out: one run
  # removing and re-creating it while another was still encrypting made
  # the other run move a half-written file into place and record success
  # (#398). The dir is script-global, so cleanup_temps removes it when the
  # write fails or the run is interrupted.
  partial_dir="$(mktemp -d "$out.partial.XXXXXX")"
  if ! age "${age_recipient_args[@]}" -o "$partial_dir/archive" < "$packed"; then
    fail "failed to create encrypted archive"
    return 1
  fi

  # Marker: repo-external, minimal, machine-neutral (basename only; no
  # absolute path, no hostname, no entry contents). capture_incomplete is a
  # boolean (#242): true when a declared directory could not be fully
  # enumerated; doctor treats a marker without the field as unknown.
  # The record is written to a temp next to the marker BEFORE --out is
  # replaced, then the archive and the record are each renamed into place
  # (#398): a redirect straight into the marker truncated it before yq ran,
  # and a record made only after the archive replacement lost the previous
  # archive when making it failed. A failure or interrupt up to the archive
  # rename leaves --out and the marker as they were; one after the archive
  # rename and before the record's rename is done (a failed rename or
  # removal of the partial dir, INT / TERM) leaves the new archive with the
  # previous marker, and the run exits non-zero. A marker path that is a
  # directory is refused: mv would move the record into it and report
  # success. Nothing locks the two renames together, so concurrent runs to
  # the same --out are not supported: the last archive and the last marker
  # can come from different runs (#414, docs/private-backup.md).
  mkdir -p "$(dirname "$MARKER_FILE")"
  if [[ -d "$MARKER_FILE" ]]; then
    fail "backup marker path is a directory: $MARKER_FILE"
    return 1
  fi
  marker_tmp="$(mktemp "$MARKER_FILE.XXXXXX")"
  SV="$MANIFEST_SCHEMA_VERSION" TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    AB="$(basename "$out")" FC="$captured" CI="$capture_incomplete" \
    yq -n -o=json '{
      "schema_version": (strenv(SV) | tonumber),
      "last_success": strenv(TS),
      "archive": strenv(AB),
      "file_count": (strenv(FC) | tonumber),
      "capture_incomplete": (strenv(CI) == "1")
    }' > "$marker_tmp"

  mv -f "$partial_dir/archive" "$out"
  rmdir "$partial_dir"
  partial_dir=""
  if [[ ! -f "$out" ]]; then
    fail "encrypted archive is not a regular file at the requested path: $out"
    return 1
  fi
  ok "wrote encrypted archive: $out"

  # Back up the check at the start (#717): if --out reached the marker's file
  # some other way, keep the archive and leave the marker alone.
  if [[ "$out" -ef "$MARKER_FILE" ]]; then
    fail "backup --out is the backup marker; the archive stays at $out and the marker was not updated"
    return 1
  fi
  mv -f "$marker_tmp" "$MARKER_FILE"
  if [[ -d "$MARKER_FILE" ]]; then
    # It turned into a directory after the check above, and mv moved the
    # record into it: name the moved file so cleanup_temps removes it.
    marker_tmp="$MARKER_FILE/${marker_tmp##*/}"
    fail "backup marker path is a directory: $MARKER_FILE"
    return 1
  fi
  marker_tmp=""
  ok "updated marker: $MARKER_FILE"
  return 0
}

# extract_checked TAR EXTRACT — check every member of TAR, extract it into
# EXTRACT (inside a 0700 temp) and check what came out. Shared by
# decrypt_and_extract and backup's self-check, so that backup accepts exactly
# what verify and restore accept (#751). TMPDIR: macOS's tar keeps the
# metadata of a file with flags or an ACL in a temp of its own and leaves it
# behind when it cannot remove it; next to TAR, our cleanup takes it.
extract_checked() {
  validate_tar_members "$1" || return 1
  # -p: restore the modes recorded in the archive. Without it bsdtar applies
  # the umask on extraction, so group/other-writable files (664/775) come out
  # as 644/755 and the manifest mode comparison below rejects a good archive.
  if ! TMPDIR="$(dirname "$1")" tar -xpf "$1" -C "$2" 2>/dev/null; then
    fail "could not extract archive"
    return 1
  fi
  validate_extracted_tree "$2" || return 1
  ok "members validated, extracted to 0700 temp and checked again there (regular files and directories only, no hardlinks)"
}

# Resolve the identity, decrypt --in to a plaintext tar inside the 0700
# temp, validate every member, and extract into <extract>. Shared by
# verify and restore. Args: in identity identity_command workdir extract.
# Returns 0 on success, 2 on a usage error (missing identity file), 1 on a
# decrypt/extract failure. The --identity-command output is fed through a
# process substitution so the secret key never touches disk; its exit
# status is checked first so a failed `op read` fails closed. The command
# is a user-supplied shell command line (e.g. `op read op://...`), run via
# the shell on purpose so quoting works; the caller controls it (it is not
# archive-derived), so this is not an injection surface. See README.
decrypt_and_extract() {
  local in="$1" identity="$2" identity_command="$3" workdir="$4" extract="$5"
  local identity_material="" cipher_tar="$workdir/archive.tar" decrypt_ok=1

  section "private-backup: decrypt"
  # Decrypt to a plaintext tar inside the 0700 temp (never piped straight
  # into extraction): members must be validated before tar touches the
  # filesystem, so the archive cannot escape the temp via traversal or a
  # symlink. The tar is wiped by the EXIT trap with everything else.
  if [[ -n "$identity" ]]; then
    [[ -f "$identity" ]] || { fail "identity file not found: $identity"; return 2; }
    age -d -i "$identity" -o "$cipher_tar" "$in" 2>/dev/null || decrypt_ok=0
  else
    if ! identity_material="$(eval "$identity_command")" || [[ -z "$identity_material" ]]; then
      fail "identity command produced no key; refusing"
      return 1
    fi
    age -d -i <(printf '%s' "$identity_material") -o "$cipher_tar" "$in" 2>/dev/null || decrypt_ok=0
    identity_material=""
  fi
  if [[ "$decrypt_ok" -ne 1 ]]; then
    fail "could not decrypt archive (wrong identity or corrupt archive)"
    return 1
  fi
  ok "decrypted to 0700 temp"

  extract_checked "$cipher_tar" "$extract"
}

# nfd_lines FILE OUT — write FILE's lines to OUT in Unicode NFD, sorted by
# byte, to compare names the way APFS does (#751): macOS's tar extracts a
# composed name ("が" as one character) decomposed, and the file system takes
# the two for the same name. A line that is not valid UTF-8 stays as it is,
# and without a working perl every line does (perl is run as in
# paths_fold_equal).
nfd_lines() {
  if ! env -u PERL_UNICODE -u PERL5OPT -u PERL5LIB -u PERLLIB perl -C0 -e '
    use strict; use warnings;
    use Unicode::Normalize qw(NFD);
    use Encode qw(decode encode);
    while (my $line = <STDIN>) {
      my $text = eval { decode("UTF-8", $line, Encode::FB_CROAK | Encode::LEAVE_SRC) };
      print defined $text ? encode("UTF-8", NFD($text)) : $line;
    }
  ' < "$1" > "$2.unsorted" 2>/dev/null; then
    cat "$1" > "$2.unsorted" || return 1
  fi
  LC_ALL=C sort "$2.unsorted" > "$2"
}

# Validate types before emitting TSV: missing/empty fields and embedded
# separators must not make read collapse columns or silently skip entries.
# Emit joined scalars: the TSV array encoder adds CSV quotes that Bash read
# does not decode (e.g. filenames with double quotes or leading spaces).
# Every query is checked explicitly because restore calls this under ||,
# where Bash disables errexit throughout the function.
check_manifest() {
  local extract="$1" workdir="$2"
  local manifest="$extract/manifest.json"
  [[ -f "$manifest" ]] || { fail "archive has no manifest.json"; return 1; }
  if ! yq -e -p=json '
    (tag == "!!map") and
    ((.schema_version | tag) == "!!int") and (.schema_version == 1) and
    ((.tool | tag) == "!!str") and (.tool == "private-backup.sh") and
    ((.tool_version | tag) == "!!str") and (.tool_version != "") and
    ((.created_at | tag) == "!!str") and (.created_at != "") and
    ((.entries | tag) == "!!seq") and
    ([.entries[] | ((tag == "!!map") and
      ((.path | tag) == "!!str") and (.path != "") and
      (.path | test("^[^\\x00-\\x1f\\x7f]+$")) and
      ((.type | tag) == "!!str") and
      (.type == "" or .type == "file" or .type == "dir") and
      ((.category | tag) == "!!str") and
      ((.origin | tag) == "!!str") and (.origin == "baseline" or .origin == "local" or .origin == "supplement")
    )] | all) and
    ((.files | tag) == "!!seq") and ((.files | length) > 0) and
    ([.files[] | ((tag == "!!map") and
      ((.path | tag) == "!!str") and (.path != "") and
      (.path | test("^[^\\x00-\\x1f\\x7f]+$")) and
      ((.sha256 | tag) == "!!str") and (.sha256 | test("^[0-9a-f]{64}$")) and
      ((.mode | tag) == "!!str") and (.mode | test("^[0-7]{1,4}$")) and
      ((.size | tag) == "!!int") and (.size >= 0)
    )] | all)
  ' "$manifest" >/dev/null 2>&1; then
    fail "invalid manifest schema or file metadata"
    return 1
  fi

  local manifest_paths="$workdir/manifest_paths" rows="$workdir/manifest_rows"
  local entry_paths="$workdir/entry_paths" archive_files="$workdir/archive_files"
  local archive_paths="$workdir/archive_paths" extra unmatched
  if ! yq -p=json -o=tsv '.entries[].path' "$manifest" > "$entry_paths" \
    || ! yq -p=json -o=tsv '.files[] | [.sha256, .mode, (.size | tostring), .path] | join("\t")' "$manifest" > "$rows"; then
    fail "could not read manifest entries"
    return 1
  fi
  : > "$manifest_paths" || return 1
  local path sha mode size actual actual_mode actual_size f count=0 status=0
  while IFS= read -r path; do
    if ! backup_path_is_safe "$path"; then
      fail "manifest entry path is unsafe or non-canonical"
      return 1
    fi
  done < "$entry_paths"

  while IFS=$'\t' read -r sha mode size path; do
    if ! backup_path_is_safe "$path"; then
      fail "manifest path is unsafe or non-canonical"
      return 1
    fi
    if grep -Fxq -- "$path" "$manifest_paths"; then
      fail "duplicate manifest path: $path"
      return 1
    fi
    printf '%s\n' "$path" >> "$manifest_paths" || return 1
    count=$((count + 1))
    f="$extract/files/$path"
    if [[ -L "$f" || ! -f "$f" ]]; then
      fail "manifest file missing or not regular: $path"
      status=1
      continue
    fi
    actual="$(sha256_of "$f")" || return 1
    if [[ "$actual" != "$sha" ]]; then
      fail "checksum mismatch: $path"
      status=1
      continue
    fi
    actual_mode="$(file_mode "$f")" || return 1
    if [[ "$actual_mode" != "$mode" ]]; then
      fail "mode mismatch: $path (manifest $mode, archive $actual_mode)"
      status=1
      continue
    fi
    actual_size="$(wc -c < "$f" | tr -d ' ')" || return 1
    if [[ "$actual_size" != "$size" ]]; then
      fail "size mismatch: $path"
      status=1
    fi
  done < "$rows"
  if [[ "$count" -eq 0 ]]; then
    fail "manifest contains no files"
    return 1
  fi

  if ! (cd "$extract/files" && find . -type f -print0) > "$archive_files" 2>/dev/null; then
    fail "could not enumerate archive files"
    return 1
  fi
  local rel
  : > "$archive_paths" || return 1
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    if ! backup_path_is_safe "$rel"; then
      fail "archive file not in manifest or unsafe"
      status=1
      continue
    fi
    printf '%s\n' "$rel" >> "$archive_paths" || return 1
  done < "$archive_files"
  # Compared as sorted lists, both ways: two files whose names differ only in
  # form (possible on Linux) need two manifest rows, and two rows need two
  # files. On a file system that takes both names for one file, each row
  # passes the checks above, and restore would write that file twice.
  if ! nfd_lines "$manifest_paths" "$manifest_paths.nfd" || ! nfd_lines "$archive_paths" "$archive_paths.nfd" \
    || ! extra="$(LC_ALL=C comm -13 "$manifest_paths.nfd" "$archive_paths.nfd")" \
    || ! unmatched="$(LC_ALL=C comm -23 "$manifest_paths.nfd" "$archive_paths.nfd")"; then
    fail "could not compare the archive files with the manifest"
    return 1
  fi
  if [[ -n "$extra" ]]; then
    fail "archive file not in manifest or unsafe"
    status=1
  elif [[ "$status" -eq 0 && -n "$unmatched" ]]; then
    fail "the manifest names one file twice, in two forms: ${unmatched%%$'\n'*}"
    status=1
  fi

  if [[ "$status" -eq 0 ]]; then
    ok "verified $count file(s); manifest and archive agree"
  else
    fail "verification failed"
  fi
  return "$status"
}

# Whether any existing ancestor directory of <base>/<rel> (below <base>)
# is a symlink. Restore refuses such targets so a symlinked parent cannot
# redirect a write outside the intended tree. <base> itself is trusted
# (it is $HOME or an explicit --target-home). Returns 0 if a symlinked
# parent exists.
# The parent is cut with parameter expansion, not dirname: dirname reads a
# <rel> that starts with "-" as an option, fails with no output, and the
# check was left with no component to test, so a write went through the
# symlink (#397). <rel> is a validated relative path (backup_path_is_safe),
# so a "/" in it always leaves a non-empty parent.
path_has_symlinked_parent() {
  local rel="$2" cur="$1" comp dir
  case "$rel" in
    */*) dir="${rel%/*}" ;;
    *) return 1 ;;
  esac
  local IFS='/' comps=()
  read -ra comps <<< "$dir"
  for comp in "${comps[@]}"; do
    [[ -z "$comp" ]] && continue
    cur="$cur/$comp"
    [[ -L "$cur" ]] && return 0
  done
  return 1
}

cmd_verify() {
  local in="" identity="" identity_command=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --in) require_option_value --in "$#" "${2:-}" || return 2; in="$2"; shift 2 ;;
      --identity) require_option_value --identity "$#" "${2:-}" || return 2; identity="$2"; shift 2 ;;
      --identity-command) require_option_value --identity-command "$#" "${2:-}" || return 2; identity_command="$2"; shift 2 ;;
      *) fail "unknown verify argument: $1"; usage; return 2 ;;
    esac
  done

  if [[ -z "$in" ]]; then
    fail "verify requires --in PATH"
    usage
    return 2
  fi
  if [[ -n "$identity" && -n "$identity_command" ]]; then
    fail "use only one of --identity / --identity-command"
    return 2
  fi
  if [[ -z "$identity" && -z "$identity_command" ]]; then
    fail "verify requires --identity PATH or --identity-command CMD"
    return 2
  fi
  [[ -f "$in" ]] || { fail "archive not found: $in"; return 2; }

  require_secrets_access || return 1
  require_tools || return 1

  # Script-global; cleanup_temps removes it.
  workdir="$(mktemp -d "${TMPDIR:-/tmp}/private-verify.XXXXXX")"
  chmod 700 "$workdir"
  local extract="$workdir/extract"
  mkdir -p "$extract"

  local rc=0
  decrypt_and_extract "$in" "$identity" "$identity_command" "$workdir" "$extract" || rc=$?
  [[ "$rc" -eq 0 ]] || return "$rc"

  section "private-backup: verify manifest"
  check_manifest "$extract" "$workdir"
}

cmd_restore() {
  local in="" identity="" identity_command="" apply=0 skip_existing=0
  local target_home="$HOME"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --in) require_option_value --in "$#" "${2:-}" || return 2; in="$2"; shift 2 ;;
      --identity) require_option_value --identity "$#" "${2:-}" || return 2; identity="$2"; shift 2 ;;
      --identity-command) require_option_value --identity-command "$#" "${2:-}" || return 2; identity_command="$2"; shift 2 ;;
      --apply) apply=1; shift ;;
      --skip-existing) skip_existing=1; shift ;;
      --target-home) require_option_value --target-home "$#" "${2:-}" || return 2; target_home="$2"; shift 2 ;;
      *) fail "unknown restore argument: $1"; usage; return 2 ;;
    esac
  done

  if [[ -z "$in" ]]; then
    fail "restore requires --in PATH"
    usage
    return 2
  fi
  if [[ -n "$identity" && -n "$identity_command" ]]; then
    fail "use only one of --identity / --identity-command"
    return 2
  fi
  if [[ -z "$identity" && -z "$identity_command" ]]; then
    fail "restore requires --identity PATH or --identity-command CMD"
    return 2
  fi
  [[ -f "$in" ]] || { fail "archive not found: $in"; return 2; }
  [[ -d "$target_home" ]] || { fail "target home is not a directory: $target_home"; return 2; }

  require_secrets_access || return 1
  require_tools || return 1

  workdir="$(mktemp -d "${TMPDIR:-/tmp}/private-restore.XXXXXX")"
  chmod 700 "$workdir"
  local extract="$workdir/extract"
  mkdir -p "$extract"

  local rc=0
  decrypt_and_extract "$in" "$identity" "$identity_command" "$workdir" "$extract" || rc=$?
  [[ "$rc" -eq 0 ]] || return "$rc"

  # Never restore from an archive that fails its own integrity check.
  section "private-backup: verify before restore"
  check_manifest "$extract" "$workdir" || {
    fail "archive failed verification; refusing to restore"
    return 1
  }

  local label="dry-run"
  [[ "$apply" -eq 1 ]] && label="apply"
  section "private-backup: restore ($label)"
  if [[ "$apply" -ne 1 ]]; then
    item "dry-run: no files will be written (pass --apply to perform)"
  fi

  # On apply, displaced files move here (repo-external) before being
  # overwritten, so a restore is reversible and never silently destroys
  # content. The backup root's own path must be symlink-free for the same
  # reason payload targets are: a symlinked ~/.local (or state/dotfiles)
  # would otherwise redirect the displaced file outside the target tree.
  # mktemp -d gives a unique dir (no same-second collision) at mode 0700.
  # Scope umask to each mkdir: all new parents must be 0700, while existing
  # directory modes and the rest of the script's umask stay unchanged.
  local backup_dir=""
  if [[ "$apply" -eq 1 ]]; then
    if path_has_symlinked_parent "$target_home" ".local/state/dotfiles/x"; then
      fail "refusing: backup state path contains a symlink ($target_home/.local/state/dotfiles)"
      return 1
    fi
    (umask 077; mkdir -p "$target_home/.local/state/dotfiles")
    backup_dir="$(mktemp -d "$target_home/.local/state/dotfiles/restore-backup-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")"
  fi

  local created=0 overwritten=0 skipped=0 status=0 path f target
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    # Defence in depth (the manifest was already validated above).
    if ! backup_path_is_safe "$path"; then
      warn "skip unsafe path: $path"; skipped=$((skipped + 1)); status=1; continue
    fi
    f="$extract/files/$path"
    target="$target_home/$path"
    # Refuse to write through a symlinked parent (escape prevention).
    if path_has_symlinked_parent "$target_home" "$path"; then
      warn "skip (symlinked parent in target path): $path"; skipped=$((skipped + 1)); status=1; continue
    fi

    if [[ -e "$target" || -L "$target" ]]; then
      if [[ "$skip_existing" -eq 1 ]]; then
        item "skip (exists): $path"
        skipped=$((skipped + 1))
        continue
      fi
      if [[ "$apply" -eq 1 ]]; then
        # Before the first move: a restore that stops half-way must have said
        # where the originals went (#751). A second try gets its own dir and
        # finds this run's files in place, so only this line leads to them.
        [[ "$overwritten" -gt 0 ]] || item "existing files are moved to: $backup_dir"
        (umask 077; mkdir -p "$(dirname "$backup_dir/$path")")
        if [[ -e "$backup_dir/$path" || -L "$backup_dir/$path" ]]; then
          fail "refusing to overwrite a displaced file: $path"
          return 1
        fi
        # -n preserves a displaced file even if another target aliases it on
        # a case-insensitive filesystem; a skipped move must abort the copy.
        mv -n "$target" "$backup_dir/$path"
        if [[ -e "$target" || -L "$target" ]]; then
          fail "could not displace existing target: $path"
          return 1
        fi
        (umask 077; mkdir -p "$(dirname "$target")")
        cp -p "$f" "$target"
      else
        item "would overwrite (existing backed up first): $path"
      fi
      overwritten=$((overwritten + 1))
    else
      if [[ "$apply" -eq 1 ]]; then
        (umask 077; mkdir -p "$(dirname "$target")")
        cp -p "$f" "$target"
      else
        item "would create: $path"
      fi
      created=$((created + 1))
    fi
  done < "$workdir/manifest_paths"

  if [[ "$apply" -eq 1 ]]; then
    ok "restored: $created created, $overwritten overwritten, $skipped skipped"
    [[ "$overwritten" -gt 0 ]] && item "displaced files saved under: $backup_dir"
  else
    ok "dry-run: $created would be created, $overwritten would be overwritten, $skipped skipped"
  fi
  return "$status"
}

main() {
  local command="${1:-}"
  shift || true
  case "$command" in
    backup) cmd_backup "$@" ;;
    verify) cmd_verify "$@" ;;
    restore) cmd_restore "$@" ;;
    -h | --help | help | "") usage; [[ -z "$command" ]] && return 2 || return 0 ;;
    *) fail "unknown command: $command"; usage; return 2 ;;
  esac
}

# Registered before any temp exists, so there is no moment in which a temp
# has been made but no cleanup is set (see cleanup_temps; the form of
# doctor.sh, plus the first step). Each trap first ignores INT and TERM,
# and the rm / find / chmod it runs inherit that, so no further Ctrl-C or
# TERM (a second press, a held key) can cut the removal short; the INT /
# TERM traps then restore their signal and end the script by it. A signal
# arriving while the EXIT trap cleans up after a normal end is dropped, and
# that run ends with its own status. Without the first step (#358 review)
# a second signal killed the rm under way and errexit ended the run by an
# exit instead of the signal (bash 3.2), and a signal at every removal kept
# the plaintext: bash 3.2 ended with it left, and bash 5 re-ran the trap
# without finishing for as long as the signals came. Each trap also ends a
# report write in flight (report_write_stop, #378), so a run ended by a
# signal while its reader had stopped reading leaves no writer behind.
trap 'trap "" INT TERM; report_write_stop; cleanup_temps' EXIT
trap 'trap "" INT TERM; report_write_stop; cleanup_temps; trap - INT; kill -INT $$' INT
trap 'trap "" INT TERM; report_write_stop; cleanup_temps; trap - TERM; kill -TERM $$' TERM
main "$@"
