#!/usr/bin/env bash
# Shared helpers for review-pr scripts. Sourced, not executed.
# Exit codes: 0 ok, 1 tool failure, 2 usage, 3 prerequisite.

# An inherited repository-routing variable (set, for example, when invoked from a git hook) would
# redirect every `git -C` below, and the child's git, into the caller's repository and index.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_PREFIX

die() { # die CODE MESSAGE...
  local code="$1"; shift
  printf 'review-pr: %s\n' "$*" >&2
  exit "$code"
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || die 3 "missing required command: $1"; }

validate_ref() { # validate_ref OWNER/REPO N
  local slug="$1" n="$2"
  [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die 2 "first argument must be OWNER/REPO, got '$slug'"
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || die 2 "PR number must be a positive integer, got '$n'"
}

load_adapter() { # load_adapter NAME
  local name="$1" adapter_dir supported_file
  [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die 2 "invalid runner name: $name"
  adapter_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/adapters" >/dev/null 2>&1 && pwd -P)"
  supported_file="$adapter_dir/supported"
  if [ ! -r "$supported_file" ] || ! grep -Fxq -- "$name" "$supported_file"; then
    die 3 "unsupported review runner: $name"
  fi
  [ -f "$adapter_dir/$name.sh" ] || die 3 "supported review runner is missing its adapter: $name"
  unset -f adapter_check adapter_is_policy_path adapter_context_paths adapter_is_skill_path adapter_build_command adapter_normalize adapter_cleanup 2>/dev/null || true
  unset ADAPTER_POLICY_ROOTS ADAPTER_ALWAYS_REMOVE
  # shellcheck disable=SC1090
  . "$adapter_dir/$name.sh"
  declare -F adapter_check adapter_is_policy_path adapter_context_paths adapter_is_skill_path adapter_build_command adapter_normalize >/dev/null \
    || die 3 "runner adapter '$name' does not implement the required interface"
  declare -p ADAPTER_POLICY_ROOTS ADAPTER_ALWAYS_REMOVE >/dev/null 2>&1 \
    || die 3 "runner adapter '$name' does not declare its policy paths"
}

semver_at_least() { # semver_at_least HAVE WANT
  awk -v have="$1" -v want="$2" 'BEGIN {
    nh=split(have, h, "."); nw=split(want, w, "."); n=(nh>nw?nh:nw)
    for (i=1; i<=n; i++) {
      hv=h[i]+0; wv=w[i]+0
      if (hv>wv) exit 0
      if (hv<wv) exit 1
    }
    exit 0
  }'
}

valid_semver() { [[ "$1" =~ ^[0-9]+([.][0-9]+){2}$ ]]; }

# prerelease_suffix SUFFIX: true when a whole dot- or hyphen-separated component of SUFFIX names a prerelease
# (rc, alpha, beta, pre, preview or dev, optionally numbered), so vendor labels such as -prebuilt are not refused.
prerelease_suffix() {
  local component
  local -a components
  IFS='.-' read -r -a components <<<"$1"
  for component in "${components[@]}"; do
    [[ "$(tr '[:upper:]' '[:lower:]' <<<"$component")" =~ ^(rc|alpha|beta|pre|preview|dev)[0-9]*$ ]] && return 0
  done
  return 1
}

# require_jq: utf8bytelength (run-child.sh) needs jq 1.6. Vendor suffixes such as -apple are allowed,
# but a prerelease is rejected rather than coerced, so `jq-1.6rc1` cannot pass as 1.6.
require_jq() {
  need_cmd jq
  local version want=1.6 numeric_version
  version="$(jq --version 2>/dev/null)" || die 3 "cannot run 'jq --version'"
  version="${version#jq-}"
  [[ "$version" =~ ^([0-9]+[.][0-9]+([.][0-9]+)?)(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$ ]] \
    || die 3 "cannot parse jq version: ${version:-empty}"
  numeric_version="${BASH_REMATCH[1]}"
  ! prerelease_suffix "${version#"$numeric_version"}" || die 3 "cannot parse jq version: $version"
  semver_at_least "$numeric_version" "$want" || die 3 "jq $want or newer is required, found $version"
}

# require_gh: the closingIssuesReferences field of `gh pr view --json` needs GitHub CLI 2.72.0.
require_gh() {
  need_cmd gh
  local version want=2.72.0
  version="$(gh --version 2>/dev/null | awk 'NR == 1 && $1 == "gh" && $2 == "version" { print $3 }')" \
    || die 3 "cannot run 'gh --version'"
  valid_semver "$version" || die 3 "cannot parse GitHub CLI version: ${version:-empty}"
  semver_at_least "$version" "$want" || die 3 "GitHub CLI $want or newer is required, found $version"
}

# Exactly one document: jq -e on a stream reports only the last one, and finish reads every document's .result
# while the envelope takes the first, so a second document could validate one review and deliver another.
validate_normalized_result() { # validate_normalized_result FILE
  jq -es '
    length == 1 and (.[0] |
    type == "object" and
    (.engine | type == "string" and length > 0) and
    (.engine_version == null or (.engine_version | type == "string")) and
    (.status == "completed" or .status == "error") and
    (.result | type == "string") and
    (.duration_ms == null or (.duration_ms | type == "number")) and
    (.cost_usd == null or (.cost_usd | type == "number")) and
    (.subtype == null or (.subtype | type == "string")) and
    (.errors | type == "array") and
    (.denials | type == "array"))
  ' "$1" >/dev/null 2>&1
}

keep_requested() { [ "${REVIEW_PR_KEEP:-}" = 1 ]; }

# Working-tree checkouts of untrusted content run without the caller's global or
# system git config, so a PR-supplied .gitattributes cannot select a configured filter driver
# (smudge/process, e.g. git-lfs). The repo-local config of a fresh clone is ours, so it stays.
# GIT_CONFIG_PARAMETERS and GIT_CONFIG_COUNT (with GIT_CONFIG_KEY_n/VALUE_n) inject config through the
# environment and would survive the file overrides, so they are unset too.
git_wt() {
  env -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT -u GIT_CONFIG \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1 git "$@"
}

# pinned_diff CLONE BASE_SHA HEAD_SHA -> the pinned diff on stdout; returns git's status. Implements RC12.
# --ignore-submodules=none: a .gitmodules `ignore` setting, which the pull request controls, would hide a submodule
# update from the diff, and leave a pull request that changes only that submodule with nothing to review.
pinned_diff() {
  git_wt -C "$1" --attr-source="$2" diff --no-ext-diff --no-textconv --ignore-submodules=none "$2...$3"
}

# tree_listing DIR TREEISH [--name-only] -> path of a new temporary file holding TREEISH's `ls-tree -r -z` output.
# Whole-tree loops read this file rather than a pipe: bash reads a pipe one byte per system call but a regular
# file in blocks, which is most of a large tree's walk time. The caller removes the file.
tree_listing() {
  local listing
  listing="$(mktemp "${TMPDIR:-/tmp}/review-pr-tree.XXXXXX")" || die 1 "cannot create a temporary file"
  git -C "$1" ls-tree -r -z ${3:+"$3"} "$2" > "$listing" || { rm -f "$listing"; die 1 "cannot list tree $2"; }
  printf '%s\n' "$listing"
}

# is_standards_path PATH -> success for a runner-neutral standards document (RC14): a coding-standards document at the
# root, `.github/`, or `docs/`, the locations GitHub recognizes for contributing guidelines, or the review guidance
# file `REVIEW.md` at the root alone. Adapters fold it into their policy paths.
is_standards_path() {
  local LC_ALL=C
  [[ "$1" =~ ^(\.github/|docs/)?(CONTRIBUTING|CODING_STANDARDS)\.md$|^REVIEW\.md$ ]]
}

# refuse_standards_alias DIR TREEISH LABEL -> dies when TREEISH has a symlink or submodule at exactly `docs` or `.github`,
# or anything but a regular file at `REVIEW.md`.
# is_standards_path matches literal paths, so a standards document reached through such an alias would escape
# isolation and RC14's reporting. The alias is refused, not resolved: resolving it would restore the whole aliased
# directory and report every edit under it as policy. Callers run it before anything is removed or restored.
# REVIEW.md must be a regular file because the review lens identifies review guidance by that manifest path: a link
# would be listed under its target's name (RC8), and a directory's contents would not be selected at all.
refuse_standards_alias() {
  local modes line mode path
  modes="$(git -C "$1" --literal-pathspecs ls-tree --format='%(objectmode) %(path)' "$2" -- docs .github REVIEW.md)" \
    || die 1 "cannot inspect $3 tree $2 for docs, .github and REVIEW.md"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    mode="${line%% *}"; path="${line#* }"
    if [ "$path" = REVIEW.md ]; then
      case "$mode" in
        100644|100755) ;;
        *) die 1 "the $3 tree has $path as something other than a regular file (mode $mode); review guidance must be a regular file (RC14), so this review is refused";;
      esac
      continue
    fi
    case "$mode" in
      120000|160000) die 1 "the $3 tree has a symlink or submodule at $path; a standards document behind it would escape policy isolation (RC14), so this review is refused";;
    esac
  done <<<"$modes"
}

# write_linked_issues META OUTPUT MAX REPO -> writes RC16's issues.json from the closingIssuesReferences in the PR metadata
# file META, fetching at most MAX issues. A failed fetch is recorded, never fatal: the issues are evidence, not policy,
# and a review without them is still a review. Issue bodies reach jq as files, never as arguments.
# A reference outside REPO, the reviewed OWNER/NAME, is recorded as unavailable without a fetch unless
# REVIEW_PR_CROSS_REPO_ISSUES=1: the fetch runs with the reviewer's credentials, which may read an issue the
# pull-request author cannot, and the child could quote it. GitHub names are case-insensitive, so the match is too.
write_linked_issues() {
  local meta="$1" out="$2" max="$3" repo="$4" work i=0 total slug num rc
  work="$(mktemp -d "${TMPDIR:-/tmp}/review-pr-issues.XXXXXX")" || die 1 "cannot create issue workspace"
  total="$(jq '(.closingIssuesReferences // []) | length' "$meta")" || { rm -rf "$work"; die 1 "cannot read closingIssuesReferences"; }
  while [ "$i" -lt "$total" ] && [ "$i" -lt "$max" ]; do
    # try: a malformed reference (a string where an object belongs) must reach the invalid branch, not abort checkout.
    slug="$(jq -r --argjson i "$i" '.closingIssuesReferences[$i] | try "\(.repository.owner.login // "")/\(.repository.name // "")" catch ""' "$meta")"
    num="$(jq -r --argjson i "$i" '.closingIssuesReferences[$i] | try (.number // "") catch ""' "$meta")"
    if [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$num" =~ ^[1-9][0-9]*$ ]]; then
      rc=0
      # nocasematch in a subshell: no external command whose failure could make two slugs compare equal.
      if [ "${REVIEW_PR_CROSS_REPO_ISSUES:-}" != 1 ] && ! (shopt -s nocasematch; [[ "$slug" == "$repo" ]]); then
        rc=1
      else
        gh issue view "$num" -R "github.com/$slug" --json title,body,state,url > "$work/raw" 2>/dev/null || rc=$?
      fi
      if [ "$rc" = 0 ] && jq -e '(.title | type == "string") and (.body | type == "string")' "$work/raw" >/dev/null 2>&1; then
        jq --arg repo "$slug" --argjson n "$num" '{repository:$repo, number:$n, status:"fetched", url, state, title, body}' "$work/raw" > "$work/$i.json"
      else
        jq -n --arg repo "$slug" --argjson n "$num" '{repository:$repo, number:$n, status:"unavailable"}' > "$work/$i.json"
      fi
    else
      jq -n '{repository:null, number:null, status:"invalid"}' > "$work/$i.json"
    fi
    i=$((i + 1))
  done
  # Glob order is lexical (10 before 2), so the files are named in fetch order explicitly.
  local files=() j=0
  while [ "$j" -lt "$i" ]; do files+=("$work/$j.json"); j=$((j + 1)); done
  if [ "${#files[@]}" -gt 0 ]; then
    jq -s --argjson total "$total" '{version:1, total:$total, issues:.}' "${files[@]}" > "$out"
  else
    jq -n --argjson total "$total" '{version:1, total:$total, issues:[]}' > "$out"
  fi || { rm -rf "$work"; die 1 "cannot write $out"; }
  rm -rf "$work"
}

# policy_paths DIR TREEISH -> NUL-separated tracked policy paths at TREEISH (may be empty).
# Paths stay NUL-delimited end to end (ls-tree -z), so names containing newlines or tabs are
# neither split nor quoted.
policy_paths() {
  # Byte-wise matching (C locale): in a UTF-8 locale a pattern fails to match a name that is not valid UTF-8.
  local p listing LC_ALL=C
  listing="$(tree_listing "$1" "$2" --name-only)" || exit "$?"
  # The listing is unlinked once open, so a die mid-walk leaves nothing behind.
  # if/fi, not `&&`: under pipefail a non-matching final path would otherwise fail the whole loop.
  # shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
  # A failed record write returns: errexit is off wherever nul_capture runs this, so it must not be left to later commands.
  { rm -f "$listing"; while IFS= read -r -d '' p; do if adapter_is_policy_path "$p"; then printf '%s\0' "$p" || return 1; fi; done; } \
    < "$listing" || return 1
}

# policy_link_selected PATH -> success when a symlink at PATH would be read as reviewer policy.
policy_link_selected() {
  adapter_is_policy_path "$1" && return 0
  local root
  if [ "${#ADAPTER_POLICY_ROOTS[@]}" -gt 0 ]; then
    for root in "${ADAPTER_POLICY_ROOTS[@]}"; do [ "$1" != "$root" ] || return 0; done
  fi
  return 1
}

# policy_link_target DIR TREEISH LINK OID -> the path inside TREEISH that symlink LINK (blob OID) names.
# Implements RC11's resolution: the link text is resolved lexically against TREEISH, never through a working
# tree, so a head checkout cannot supply the target. On refusal it prints the reason and returns 1.
policy_link_target() {
  local dir="$1" tree="$2" link="$3" text size part prefix="" mode modes
  local -a parts=()
  # The trailing sentinel keeps trailing newlines that command substitution would strip.
  text="$(git -C "$dir" cat-file blob "$4" && printf x)" || { echo "link text is unreadable"; return 1; }
  text="${text%x}"
  size="$(git -C "$dir" cat-file -s "$4")" || { echo "link text is unreadable"; return 1; }
  # Bash drops NUL bytes from command substitution, so a byte count below the blob size means one.
  [ "$(LC_ALL=C; printf '%s' "${#text}")" = "$size" ] || { echo "link text contains a NUL byte"; return 1; }
  case "$text" in
    '') echo "link text is empty"; return 1;;
    /*) echo "link text is absolute"; return 1;;
    *$'\n'*) echo "link text contains a newline"; return 1;;
  esac
  case "$link" in */*) text="${link%/*}/$text";; esac
  # Split by parameter expansion, not a line-oriented read: a link's parent directory may contain newlines.
  # Check each directory before descending through it or leaving it via '..', so lexical cleanup cannot hide an alias.
  while :; do
    case "$text" in
      */*) part="${text%%/*}"; text="${text#*/}";;
      *) part="$text"; text="";;
    esac
    case "$part" in
      ''|.)
        if [ "${#parts[@]}" -gt 0 ]; then
          mode="$(git -C "$dir" --literal-pathspecs ls-tree --format='%(objectmode)' "$tree" -- "$prefix")" \
            || { echo "target directory cannot be inspected: $prefix"; return 1; }
          [ "$mode" = 040000 ] || { echo "target is not reached through directories only: $prefix"; return 1; }
        fi;;
      ..)
        [ "${#parts[@]}" -gt 0 ] || { echo "target leaves the repository"; return 1; }
        mode="$(git -C "$dir" --literal-pathspecs ls-tree --format='%(objectmode)' "$tree" -- "$prefix")" \
          || { echo "target directory cannot be inspected: $prefix"; return 1; }
        [ "$mode" = 040000 ] || { echo "target is not reached through directories only: $prefix"; return 1; }
        unset "parts[$((${#parts[@]} - 1))]"
        case "$prefix" in */*) prefix="${prefix%/*}";; *) prefix="";; esac;;
      *)
        if [ "${#parts[@]}" -gt 0 ]; then
          mode="$(git -C "$dir" --literal-pathspecs ls-tree --format='%(objectmode)' "$tree" -- "$prefix")" \
            || { echo "target directory cannot be inspected: $prefix"; return 1; }
          [ "$mode" = 040000 ] || { echo "target is not reached through directories only: $prefix"; return 1; }
        fi
        parts+=("$part"); prefix="${prefix:+$prefix/}$part";;
    esac
    [ -n "$text" ] || break
  done
  [ "${#parts[@]}" -gt 0 ] || { echo "target is the repository root"; return 1; }
  mode="$(git -C "$dir" --literal-pathspecs ls-tree --format='%(objectmode)' "$tree" -- "$prefix")" \
    || { echo "target cannot be inspected: $prefix"; return 1; }
  case "$mode" in
    100644|100755) ;;
    040000)
      # A symlink or submodule inside the target would put content outside the base tree at the link path.
      # Capture the listing before matching: under pipefail, `ls-tree | grep -q` fails open when grep's early
      # exit gives a large listing SIGPIPE.
      modes="$(git -C "$dir" --literal-pathspecs ls-tree -r --format='%(objectmode)' "$tree" -- "$prefix/")" \
        || { echo "target directory cannot be listed: $prefix"; return 1; }
      if grep -qE '^(120000|160000)$' <<<"$modes"; then
        echo "target directory contains a symlink or submodule: $prefix"; return 1
      fi;;
    '') echo "target does not exist: $prefix"; return 1;;
    *) echo "target is neither a regular file nor a directory: $prefix"; return 1;;
  esac
  printf '%s\n' "$prefix"
}

# nul_capture CMD... -> the path of a new temporary file holding CMD's stdout. Dies when CMD fails, so a failed
# producer cannot pass for an empty list the way it can through a process substitution, whose status is lost.
# CMD runs in a subshell, so its own `exit` or die is caught here. The caller removes the file, typically by
# unlinking it once open: `{ rm -f "$f"; while ...; done; } < "$f"`.
nul_capture() {
  local f
  f="$(mktemp "${TMPDIR:-/tmp}/review-pr-list.XXXXXX")" || die 1 "cannot create a temporary file"
  ( "$@" ) > "$f" || { rm -f "$f"; die 1 "cannot list ${1}"; }
  printf '%s\n' "$f"
}

# review_include_paths DIR TREEISH -> NUL-separated paths that TREEISH's root REVIEW.md includes with `@path` lines (RC17).
# A directive is a line whose only content, apart from surrounding whitespace, is `@` and a repository-relative path,
# outside fenced code blocks. Paths come from TREEISH alone, so a pull request can neither add nor change an include.
# Dies, before anything is restored, on an include that is missing, not a regular file, outside the repository, or
# executable runner configuration, and when the includes exceed 8 files or, with REVIEW.md, 150,000 bytes.
# Duplicates are listed once and REVIEW.md naming itself is ignored; an included file's own `@` lines are not expanded.
review_include_paths() {
  local dir="$1" tree="$2" line target part mode oid size total fence="" flen=0 run n=0 r blob LC_ALL=C
  local -a seen=() comps=()
  git -C "$dir" cat-file -e "$tree:REVIEW.md" 2>/dev/null || return 0
  total="$(git -C "$dir" cat-file -s "$tree:REVIEW.md")" || die 1 "cannot read REVIEW.md in $tree"
  [ "$total" -le 150000 ] || die 1 "REVIEW.md and its includes exceed 150000 bytes; this review is refused (RC17)"
  # Read into a file first, so a failed read stops here rather than looking like a file with no includes.
  blob="$(mktemp "${TMPDIR:-/tmp}/review-pr-review.XXXXXX")" || die 1 "cannot create a temporary file"
  git -C "$dir" cat-file blob "$tree:REVIEW.md" > "$blob" || { rm -f "$blob"; die 1 "cannot read REVIEW.md in $tree"; }
  # shellcheck disable=SC2094 # Unlinking the open file is deliberate.
  { rm -f "$blob"; while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    # A fence is three or more backticks or tildes; only a run of the same character at least as long closes it.
    if [[ "$line" =~ ^\ {0,3}(\`{3,}|~{3,})(.*)$ ]]; then
      run="${BASH_REMATCH[1]}"
      if [ -z "$fence" ]; then
        # CommonMark does not allow a backtick in a backtick fence's info string; this is inline code, not an opener.
        if [ "${run:0:1}" != '`' ] || [[ "${BASH_REMATCH[2]}" != *'`'* ]]; then
          fence="${run:0:1}"; flen="${#run}"; continue
        fi
      elif [ "${run:0:1}" = "$fence" ] && [ "${#run}" -ge "$flen" ] && [[ "${BASH_REMATCH[2]}" =~ ^[[:space:]]*$ ]]; then
        fence=""; continue
      fi
    fi
    [ -z "$fence" ] || continue
    [[ "$line" =~ ^[[:space:]]*@([^[:space:]]+)[[:space:]]*$ ]] || continue
    target="${BASH_REMATCH[1]}"
    case "$target" in /*) die 1 "REVIEW.md includes @$target, an absolute path; an include must be a file inside the repository (RC17), so this review is refused";; esac
    IFS=/ read -r -a comps <<<"$target"
    target=""
    for part in "${comps[@]}"; do
      case "$part" in
        ''|.) ;;
        ..) die 1 "REVIEW.md includes a path with a '..' component; an include must be a file inside the repository (RC17), so this review is refused";;
        *) target="${target:+$target/}$part";;
      esac
    done
    [ -n "$target" ] || die 1 "REVIEW.md includes @${BASH_REMATCH[1]}, which names the repository root; an include must be a file (RC17), so this review is refused"
    [ "$target" != REVIEW.md ] || continue
    for r in "${seen[@]+"${seen[@]}"}"; do [ "$r" != "$target" ] || continue 2; done
    if [ "${#ADAPTER_ALWAYS_REMOVE[@]}" -gt 0 ]; then
      for r in "${ADAPTER_ALWAYS_REMOVE[@]}"; do
        case "$target" in "$r"|"$r"/*) die 1 "REVIEW.md includes $target, which is runner configuration this runner removes; it cannot be review guidance (RC17), so this review is refused";; esac
      done
    fi
    mode="$(git -C "$dir" --literal-pathspecs ls-tree --format='%(objectmode) %(objectname)' "$tree" -- "$target")" \
      || die 1 "cannot inspect $target in $tree"
    case "${mode%% *}" in
      100644|100755) ;;
      '') die 1 "REVIEW.md includes $target, which is not in the base tree; this review is refused (RC17)";;
      *) die 1 "REVIEW.md includes $target, which is not a regular file in the base tree (mode ${mode%% *}); this review is refused (RC17)";;
    esac
    oid="${mode#* }"
    size="$(git -C "$dir" cat-file -s "$oid")" || die 1 "cannot read $target in $tree"
    n=$((n + 1)); total=$((total + size))
    [ "$n" -le 8 ] || die 1 "REVIEW.md includes more than 8 files; this review is refused (RC17)"
    [ "$total" -le 150000 ] || die 1 "REVIEW.md and its includes exceed 150000 bytes; this review is refused (RC17)"
    seen+=("$target")
    printf '%s\0' "$target" || return 1
  done; } < "$blob"
}

# Directory names under which a subdirectory REVIEW.md is never selected (RC18); matched as whole path components,
# case-sensitively. Changes under them are still reviewed, under any guidance from a directory above them.
REVIEW_SKIP_DIRS=(test tests __tests__ spec vendor third_party node_modules generated)

# review_guidance_entries DIR TREEISH -> NUL-separated `MODE TYPE OID<TAB>PATH` records of every entry of TREEISH below
# the root whose last component is REVIEW.md, whatever its mode (RC18). Directories are listed too, so a tree or
# submodule named REVIEW.md is seen rather than walked past.
review_guidance_entries() {
  local listing entry LC_ALL=C
  listing="$(mktemp "${TMPDIR:-/tmp}/review-pr-tree.XXXXXX")" || die 1 "cannot create a temporary file"
  git -C "$1" ls-tree -r -t -z --format='%(objectmode) %(objecttype) %(objectname)%x09%(path)' "$2" > "$listing" \
    || { rm -f "$listing"; die 1 "cannot list tree $2"; }
  # shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
  { rm -f "$listing"; while IFS= read -r -d '' entry; do
      case "${entry#*$'\t'}" in */REVIEW.md) printf '%s\0' "$entry" || return 1;; esac
    done; } < "$listing" || return 1
}

# review_skipped_dir DIR -> success when DIR is under ADAPTER_ALWAYS_REMOVE or ADAPTER_POLICY_ROOTS or has a REVIEW_SKIP_DIRS component (RC18).
review_skipped_dir() {
  local part rest="$1/" r LC_ALL=C
  # Parameter expansion, not `read`, so a component holding a newline is split like any other.
  while [ -n "$rest" ]; do
    part="${rest%%/*}"; rest="${rest#*/}"
    for r in "${REVIEW_SKIP_DIRS[@]}"; do [ "$part" != "$r" ] || return 0; done
  done
  # The adapter's own isolation owns these trees: it removes them and restores only its policy paths.
  for r in "${ADAPTER_ALWAYS_REMOVE[@]+"${ADAPTER_ALWAYS_REMOVE[@]}"}" "${ADAPTER_POLICY_ROOTS[@]+"${ADAPTER_POLICY_ROOTS[@]}"}"; do
    case "$1" in "$r"|"$r"/*) return 0;; esac
  done
  return 1
}

# scoped_review_paths DIR BASE HEAD -> NUL-separated paths of the subdirectory REVIEW.md files that apply to the pull
# request (RC18): `D/REVIEW.md` in the BASE tree, where D is not skipped and some path the pull request changes,
# from the merge base to HEAD with renames split into deletion and addition, lies under D. The set of files comes from
# the base tree alone; the pull request decides only which of them apply. Dies, before anything is restored, when a
# selected entry is not a regular file in the base tree, or when the selection exceeds 8 files or 150,000 bytes:
# truncating would let the pull request choose which guidance is dropped.
scoped_review_paths() {
  local dir="$1" base="$2" head="$3" mb work entry mode oid p d q n=0 total=0 size LC_ALL=C
  local -a changed=()
  mb="$(git -C "$dir" merge-base "$base" "$head")" || die 1 "no merge base for $base and $head"
  work="$(mktemp -d "${TMPDIR:-/tmp}/review-pr-scoped.XXXXXX")" || die 1 "cannot create a temporary directory"
  ( review_guidance_entries "$dir" "$base" ) > "$work/cand" || { rm -rf "$work"; die 1 "cannot list REVIEW.md files in $base"; }
  # Without candidates the diff is not needed.
  [ -s "$work/cand" ] || { rm -rf "$work"; return 0; }
  # --ignore-submodules=none: a .gitmodules `ignore` setting, which the pull request controls, would hide a submodule
  # update and with it the guidance above that submodule.
  git -C "$dir" diff -z --name-only --no-renames --ignore-submodules=none "$mb" "$head" > "$work/changed" \
    || { rm -rf "$work"; die 1 "git diff failed listing changed paths from merge base $mb to $head"; }
  while IFS= read -r -d '' p; do changed+=("$p"); done < "$work/changed"
  while IFS= read -r -d '' entry; do
    p="${entry#*$'\t'}"; d="${p%/REVIEW.md}"
    review_skipped_dir "$d" && continue
    for q in "${changed[@]+"${changed[@]}"}"; do
      [[ "$q" == "$d/"* ]] || continue
      mode="${entry%% *}"; oid="${entry%%$'\t'*}"; oid="${oid##* }"
      case "$mode" in
        100644|100755) ;;
        *) rm -rf "$work"; die 1 "the pull request changes files under $d, whose $p in the base tree is not a regular file (mode $mode); review guidance must be a regular file (RC18), so this review is refused";;
      esac
      size="$(git -C "$dir" cat-file -s "$oid")" || { rm -rf "$work"; die 1 "cannot read $p in $base"; }
      n=$((n + 1)); total=$((total + size))
      [ "$n" -le 8 ] || { rm -rf "$work"; die 1 "more than 8 subdirectory REVIEW.md files apply to this pull request; this review is refused (RC18)"; }
      [ "$total" -le 150000 ] || { rm -rf "$work"; die 1 "the subdirectory REVIEW.md files that apply to this pull request exceed 150000 bytes; this review is refused (RC18)"; }
      printf '%s\0' "$p" || { rm -rf "$work"; return 1; }
      break
    done
  done < "$work/cand"
  rm -rf "$work"
}

# policy_index DIR TREEISH [LINKS_FILE] -> NUL-separated `git update-index -z --index-info` records of TREEISH's
# policy, from one walk of TREEISH. Each policy symlink is replaced by its target's blobs placed under the link
# path, so restored policy is base content wherever the link pointed; LINKS_FILE, when given, receives the
# NUL-separated LINK TARGET pairs. Dies on a symlink RC11 does not admit, so a caller that must stop on refusal
# runs it in the current shell, not a process substitution, before anything is restored.
policy_index() {
  local entry p oid target listing i LC_ALL=C
  local -a links=() targets=()
  listing="$(tree_listing "$1" "$2")" || exit "$?"
  # shellcheck disable=SC2094 # Unlinking the open listing is deliberate: a die mid-walk leaves nothing behind.
  {
    rm -f "$listing"
    while IFS= read -r -d '' entry; do
      p="${entry#*$'\t'}"
      if [ "${entry%% *}" = 160000 ] && policy_link_selected "$p"; then
        die 1 "base reviewer policy path must not be a submodule: $p"
      fi
      if [ "${entry%% *}" = 120000 ] && policy_link_selected "$p"; then
        oid="${entry%%$'\t'*}"; oid="${oid##* }"
        target="$(policy_link_target "$1" "$2" "$p" "$oid" && printf x)" \
          || die 1 "base reviewer policy symlink must name a file or directory inside the base tree: $p ($target)"
        target="${target%$'\n'x}"
        links+=("$p"); targets+=("$target")
      elif adapter_is_policy_path "$p"; then
        printf '%s\0' "$entry" || return 1
      fi
    done
  } < "$listing" || return 1
  # Root REVIEW.md includes (RC17) are restored like policy; a path the walk already selected is not listed twice.
  local includes
  includes="$(nul_capture review_include_paths "$1" "$2")" || exit "$?"
  # shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
  {
    rm -f "$includes"
    while IFS= read -r -d '' p; do
      adapter_is_policy_path "$p" && continue
      entry="$(git -C "$1" --literal-pathspecs ls-tree --format='%(objectmode) %(objecttype) %(objectname)' "$2" -- "$p")" \
        || return 1
      printf '%s\t%s\0' "$entry" "$p" || return 1
    done
  } < "$includes" || return 1
  [ -z "${3:-}" ] || : > "$3" || return 1
  [ "${#links[@]}" -gt 0 ] || return 0
  for i in "${!links[@]}"; do
    [ -z "${3:-}" ] || printf '%s\0%s\0' "${links[$i]}" "${targets[$i]}" >> "$3" || return 1
    listing="$(nul_capture git -C "$1" --literal-pathspecs ls-tree -r -z "$2" -- "${targets[$i]}")" || exit "$?"
    # shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
    {
      rm -f "$listing"
      while IFS= read -r -d '' entry; do
        p="${entry#*$'\t'}"
        if [ "$p" = "${targets[$i]}" ]; then p="${links[$i]}"; else p="${links[$i]}/${p#"${targets[$i]}"/}"; fi
        printf '%s\t%s\0' "${entry%%$'\t'*}" "$p" || return 1
      done
    } < "$listing" || { rm -f "$listing"; die 1 "cannot read the listing of ${targets[$i]}"; }
  done
}

# restored_policy_paths DIR TREEISH -> NUL-separated paths that policy restoration writes from TREEISH.
# Inside context_paths_json it reads the index that call already built for the same DIR and TREEISH, so the
# adapter's selection does not walk the tree a second time.
restored_policy_paths() {
  local entry
  if [ -n "${_REVIEW_PR_INDEX_FILE:-}" ] && [ "$1" = "$_REVIEW_PR_INDEX_DIR" ] && [ "$2" = "$_REVIEW_PR_INDEX_TREE" ]; then
    while IFS= read -r -d '' entry; do printf '%s\0' "${entry#*$'\t'}" || return 1; done < "$_REVIEW_PR_INDEX_FILE" || return 1
    return 0
  fi
  local listing
  listing="$(nul_capture policy_index "$1" "$2")" || exit "$?"
  # shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
  { rm -f "$listing"; while IFS= read -r -d '' entry; do printf '%s\0' "${entry#*$'\t'}" || return 1; done; } < "$listing" \
    || { rm -f "$listing"; die 1 "cannot read the restored policy listing"; }
}

# nul_paths_json -> JSON array of the NUL-separated paths on stdin, in input order.
# Dies on a path that is not valid UTF-8 (RC11): jq -R replaces such bytes with U+FFFD, so the array would name a
# different file, and two such paths could become one entry. The check is that the JSON decodes back to the input
# bytes exactly, which is the property callers rely on; iconv is not used because macOS iconv accepts sequences
# above U+10FFFF that jq replaces.
nul_paths_json() {
  local paths json p bad=""
  paths="$(mktemp "${TMPDIR:-/tmp}/review-pr-paths.XXXXXX")" || die 1 "cannot create a temporary file"
  cat > "$paths" || { rm -f "$paths"; die 1 "cannot spool policy paths"; }
  json="$(jq -Rs -c 'split("\u0000") | map(select(length > 0))' < "$paths")" || { rm -f "$paths"; die 1 "jq failed"; }
  if ! printf '%s' "$json" | jq -j '.[] | . + "\u0000"' | cmp -s - "$paths"; then
    while IFS= read -r -d '' p; do
      [ "$(printf '%s' "$p" | jq -Rs -j . && printf x)" = "${p}x" ] || { bad="$p"; break; }
    done < "$paths"
    rm -f "$paths"
    [ -z "$bad" ] || die 1 "policy path is not valid UTF-8: $(printf '%q' "$bad")"
    die 1 "policy paths do not round-trip through JSON"
  fi
  rm -f "$paths"
  printf '%s\n' "$json"
}

# policy_selection_json DIR TREEISH -> JSON array of {path, oid, mandatory}: the adapter-selected passive policy
# paths, one per base source and sorted by byte order (RC8), each with the base blob restored there. The base source
# of a path restored under a policy symlink is its path under the link target; any other path is its own source.
# Sources and blobs come from the base tree alone, never from the head. An entry is a skill (mandatory false) only
# when every selected path that reaches its source is one, so a file selected as policy under any name stays policy.
# Paths are validated by nul_paths_json first, so jq sees exact UTF-8 and its string order is byte order; grouping
# is O(n log n), each destination looking up its own ancestors in the link map rather than scanning entries.
policy_selection_json() {
  local work r p entry LC_ALL=C
  work="$(mktemp -d "${TMPDIR:-/tmp}/review-pr-context.XXXXXX")" || die 1 "cannot create a temporary directory"
  # Both are status-checked, never a process substitution, so a refusal or selector failure stops here; the
  # subshell lets policy_index's own exit reach this cleanup instead of leaving the workspace behind.
  ( refuse_standards_alias "$1" "$2" base ) || { local rc=$?; rm -rf "$work"; exit "$rc"; }
  ( policy_index "$1" "$2" "$work/links" ) > "$work/records" || { local rc=$?; rm -rf "$work"; exit "$rc"; }
  local _REVIEW_PR_INDEX_FILE="$work/records" _REVIEW_PR_INDEX_DIR="$1" _REVIEW_PR_INDEX_TREE="$2"
  adapter_context_paths "$1" "$2" > "$work/selected" || { rm -rf "$work"; die 1 "adapter_context_paths failed"; }
  # Root REVIEW.md includes (RC17) are review guidance on every runner, whatever the adapter's own selection.
  ( review_include_paths "$1" "$2" ) > "$work/includes" || { local rc=$?; rm -rf "$work"; exit "$rc"; }
  cat "$work/includes" >> "$work/selected" || { rm -rf "$work"; die 1 "cannot write the policy selection"; }
  _REVIEW_PR_INDEX_FILE=""
  # Every write is checked: this runs under `||`, where errexit is off.
  local wfail="cannot write the policy selection"
  { : > "$work/remove" && : > "$work/skills" && : > "$work/blobs"; } || { rm -rf "$work"; die 1 "$wfail"; }
  if [ "${#ADAPTER_ALWAYS_REMOVE[@]}" -gt 0 ]; then
    for r in "${ADAPTER_ALWAYS_REMOVE[@]}"; do printf '%s\0' "$r" >> "$work/remove" || { rm -rf "$work"; die 1 "$wfail"; }; done
  fi
  # A skill body that REVIEW.md includes is a mandatory read (RC17), so it never enters the skill index.
  local inc included
  while IFS= read -r -d '' p; do
    included=0
    while IFS= read -r -d '' inc; do [ "$inc" != "$p" ] || { included=1; break; }; done < "$work/includes"
    if [ "$included" = 0 ] && adapter_is_skill_path "$p"; then printf '%s\0' "$p" >> "$work/skills" || { rm -rf "$work"; die 1 "$wfail"; }; fi
  done < "$work/selected" || { rm -rf "$work"; die 1 "$wfail"; }
  # Records are `MODE TYPE OID<TAB>PATH`; the pairs file maps each restored path to its base blob.
  while IFS= read -r -d '' entry; do
    p="${entry#*$'\t'}"; entry="${entry%%$'\t'*}"
    printf '%s\0%s\0' "$p" "${entry##* }" >> "$work/blobs" || { rm -rf "$work"; die 1 "$wfail"; }
  done < "$work/records" || { rm -rf "$work"; die 1 "$wfail"; }
  # Subshells, so a die inside nul_paths_json reaches this cleanup instead of leaving the workspace behind.
  ( nul_paths_json < "$work/selected" ) > "$work/selected.json" || { rm -rf "$work"; die 1 "cannot write the selected policy listing"; }
  ( nul_paths_json < "$work/links" ) > "$work/links.json" || { rm -rf "$work"; die 1 "cannot write the links policy listing"; }
  ( nul_paths_json < "$work/remove" ) > "$work/remove.json" || { rm -rf "$work"; die 1 "cannot write the remove policy listing"; }
  ( nul_paths_json < "$work/skills" ) > "$work/skills.json" || { rm -rf "$work"; die 1 "cannot write the skills policy listing"; }
  ( nul_paths_json < "$work/blobs" ) > "$work/blobs.json" || { rm -rf "$work"; die 1 "cannot write the blobs policy listing"; }
  # A destination equal to its source represents it; otherwise the first alias in byte order does.
  jq -n -c --slurpfile sel "$work/selected.json" --slurpfile links "$work/links.json" --slurpfile rm "$work/remove.json" \
    --slurpfile skills "$work/skills.json" --slurpfile blobs "$work/blobs.json" '
    def pairs($a): [range(0; $a | length; 2) | {key: $a[.], value: $a[. + 1]}] | from_entries;
    pairs($links[0]) as $map
    | pairs($blobs[0]) as $oid
    | ($skills[0] | map({key: ., value: true}) | from_entries) as $skill
    | [ $sel[0][] as $d
        | select(all($rm[0][]; . as $r | $d != $r and ($d | startswith($r + "/") | not)))
        | ($d | split("/")) as $c
        | (first(range($c | length; 0; -1) as $n | ($c[:$n] | join("/")) | select($map[.] != null)) // null) as $link
        | {dest: $d, src: (if $link == null then $d else $map[$link] + $d[($link | length):] end), skill: ($skill[$d] == true)} ]
    | group_by(.src)
    | map(((map(select(.dest == .src)) | first) // min_by(.dest)) as $rep
          | {path: $rep.dest, oid: $oid[$rep.dest], mandatory: any(.[]; .skill | not)})
    | sort_by(.path)
  ' || { rm -rf "$work"; die 1 "cannot build the policy manifest"; }
  rm -rf "$work"
}

# context_paths_json DIR TREEISH -> JSON array of the paths policy_selection_json selects, skills included.
context_paths_json() {
  local selection
  selection="$(policy_selection_json "$1" "$2")" || exit "$?"
  jq -c 'map(.path)' <<<"$selection"
}

# json_string_exact FILE -> the JSON string of FILE's bytes, or failure when JSON cannot carry them exactly (bytes
# that are not valid UTF-8, which jq would replace with U+FFFD).
json_string_exact() {
  local json
  json="$(jq -Rs . < "$1")" || return 1
  printf '%s' "$json" | jq -j . | cmp -s - "$1" || return 1
  printf '%s\n' "$json"
}

# skill_frontmatter_json DIR OID -> {"name","description"} from the base blob OID of a SKILL.md, or failure.
# The grammar is deliberately narrow (RC8): a leading `---` fence closed by `---`; top-level `key: value` lines,
# comment lines, and indented continuation lines; `name` a single-line plain or quoted scalar; `description` a
# plain scalar with indented continuation lines, a single-line quoted scalar, or a `>`/`|` block scalar. Other keys
# and their indented children are skipped. Anything else, a duplicate or missing name or description, a double-quoted
# escape, or a description over 1024 characters fails, and the caller lists that skill as a mandatory read instead.
skill_frontmatter_json() {
  local work name desc
  work="$(mktemp -d "${TMPDIR:-/tmp}/review-pr-skill.XXXXXX")" || die 1 "cannot create a temporary directory"
  git -C "$1" cat-file blob "$2" > "$work/skill" 2>/dev/null || { rm -rf "$work"; return 1; }
  # shellcheck disable=SC2016 # awk program, not shell expansions.
  if ! LC_ALL=C awk -v out_name="$work/name" -v out_desc="$work/desc" '
    function fail(code) { err = code; exit }
    function unquote(v,   inner) {
      if (v ~ /^'\''/) {
        if (v !~ /'\''$/ || length(v) < 2) fail(3)
        v = substr(v, 2, length(v) - 2)
        # Inside single quotes only a doubled quote may appear.
        inner = v; gsub(/'\'''\''/, "", inner)
        if (index(inner, "'\''")) fail(3)
        gsub(/'\'''\''/, "'\''", v); return v
      }
      if (v ~ /^"/) {
        if (v !~ /"$/ || length(v) < 2) fail(3)
        v = substr(v, 2, length(v) - 2)
        if (index(v, "\\") || index(v, "\"")) fail(3)
        return v
      }
      sub(/[ \t]+#.*$/, "", v)
      # A plain scalar may not open with a YAML indicator: a flow collection, anchor, alias, tag, block or quote
      # character, directive or reserved character, or a sequence, complex-key or mapping marker before a space.
      if (v ~ /^[][{}&*!|>'\''"%@`,#]/ || v ~ /^[-?:]([ \t]|$)/) fail(3)
      return v
    }
    { sub(/\r$/, "", $0) }
    NR == 1 { if ($0 != "---") fail(2); next }
    $0 == "---" { closed = 1; exit }
    {
      line = $0
      if (line ~ /^[ \t]/ || line == "") {
        if (cur == "name") { if (line != "") fail(3); next }
        if (cur != "description") next
        if (mode == "plain") {
          sub(/^[ \t]+/, "", line)
          if (line == "") next
          # An indented collection is not a continuation: a sequence entry, a mapping key, or (opening the scalar)
          # any indicator unquote() would reject on the key line.
          if (line ~ /^[-?:]([ \t]|$)/ || line ~ /^[^ \t#][^:]*:([ \t]|$)/) fail(3)
          if (desc == "" && line ~ /^[][{}&*!|>'\''"%@`,#]/) fail(3)
          desc = desc (desc == "" ? "" : " ") line; next
        }
        if (mode == "folded" || mode == "literal") {
          if (line == "") { blank++; next }
          # YAML indents with spaces only, and no block line may sit left of the first one.
          match(line, /^[ \t]*/)
          if (index(substr(line, 1, RLENGTH), "\t")) fail(3)
          if (indent == "") indent = RLENGTH
          if (RLENGTH < indent) fail(3)
          line = substr(line, indent + 1)
          if (desc != "") desc = desc (mode == "literal" ? "\n" : (blank ? "\n" : " "))
          while (blank-- > 1) desc = desc "\n"
          blank = 0; desc = desc line; next
        }
        # A quoted scalar closed on its key line: a blank line after it is skipped, an indented line is not.
        if (mode == "quoted" && line == "") next
        fail(3)
      }
      if (line ~ /^#/) { cur = ""; next }
      if (!match(line, /^[A-Za-z0-9_-]+:([ \t]|$)/)) fail(3)
      key = substr(line, 1, index(line, ":") - 1); val = substr(line, index(line, ":") + 1)
      sub(/^[ \t]+/, "", val); sub(/[ \t]+$/, "", val)
      cur = key
      if (key == "name") { if (seen[key]++) fail(3); name = unquote(val); next }
      if (key == "description") {
        if (seen[key]++) fail(3)
        if (val ~ /^[>|][-+]?$/) { mode = (val ~ /^>/) ? "folded" : "literal"; indent = ""; blank = 0; desc = ""; next }
        if (val ~ /^['\''"]/) { mode = "quoted"; desc = unquote(val); next }
        mode = "plain"; desc = unquote(val); next
      }
      cur = "other"
    }
    END {
      if (err) exit err
      if (!closed || name ~ /^[ \t\r\n]*$/ || !seen["description"] || desc ~ /^[ \t\r\n]*$/) exit 4
      printf "%s", name > out_name; printf "%s", desc > out_desc
    }
  ' "$work/skill"; then rm -rf "$work"; return 1; fi
  if ! name="$(json_string_exact "$work/name")" || ! desc="$(json_string_exact "$work/desc")"; then rm -rf "$work"; return 1; fi
  rm -rf "$work"
  jq -n -c --argjson name "$name" --argjson desc "$desc" \
    'if ($name | length) > 64 or ($desc | length) > 1024 then error("too long") else {name: $name, description: $desc} end' \
    2>/dev/null
}

# policy_manifest_json DIR TREEISH [FALLBACK_FILE] [HEAD] -> the policy-manifest.json object (RC8): {"version": 3,
# "policy_files": [...], "skills": [{"path", "name", "description"}, ...], "scoped_policy_files": [{"path", "applies_to"}, ...]},
# each list sorted by path. scoped_policy_files holds the subdirectory REVIEW.md files scoped_review_paths selects for
# the pull request at HEAD (RC18), and is empty without HEAD; a file already listed in policy_files or skills applies
# everywhere, so it is not listed again with a narrower scope. A selected skill whose frontmatter
# skill_frontmatter_json cannot read is listed in policy_files, so its body stays a mandatory read.
# FALLBACK_FILE, when given, receives how many skills were listed in policy_files because their frontmatter could not
# be read. Paths never leave JSON: each skill is addressed by its index, so no shell decoding can alter one.
policy_manifest_json() {
  local selection i oid meta fallback=0 work
  selection="$(policy_selection_json "$1" "$2")" || exit "$?"
  work="$(mktemp -d "${TMPDIR:-/tmp}/review-pr-manifest.XXXXXX")" || die 1 "cannot create a temporary directory"
  : > "$work/scoped" || { rm -rf "$work"; return 1; }
  if [ -n "${4:-}" ]; then
    ( scoped_review_paths "$1" "$2" "$4" ) > "$work/scoped" || { local rc=$?; rm -rf "$work"; exit "$rc"; }
  fi
  ( nul_paths_json < "$work/scoped" ) > "$work/scoped.json" || { rm -rf "$work"; die 1 "cannot write the scoped policy listing"; }
  # Metadata accumulates one object per line in a file read with --slurpfile: passing it as an argument would hit
  # Linux's per-argument limit (MAX_ARG_STRLEN, 128 KiB) well inside REVIEW_PR_MAX_SKILL_INDEX's default.
  if ! jq -r 'to_entries[] | select(.value.mandatory == false) | "\(.key)\t\(.value.oid)"' <<<"$selection" > "$work/pairs" \
    || ! : > "$work/metas"; then
    rm -rf "$work"; return 1
  fi
  while IFS=$'\t' read -r i oid; do
    if meta="$(skill_frontmatter_json "$1" "$oid")"; then
      printf '{"key":"%s","value":%s}\n' "$i" "$meta" >> "$work/metas" || { rm -rf "$work"; return 1; }
    else
      fallback=$((fallback + 1))
    fi
  done < "$work/pairs"
  if [ -n "${3:-}" ] && ! printf '%s\n' "$fallback" > "$3"; then rm -rf "$work"; return 1; fi
  jq -c --slurpfile m "$work/metas" --slurpfile scoped "$work/scoped.json" '
    ($m | from_entries) as $metas
    | (map(.path)) as $global
    | to_entries
    | {version: 3,
       policy_files: ([.[] | select($metas[.key | tostring] == null) | .value.path] | sort),
       skills: ([.[] | select($metas[.key | tostring] != null) | {path: .value.path} + $metas[.key | tostring]] | sort_by(.path)),
       scoped_policy_files: ([$scoped[0][] | . as $p | select($global | index([$p]) | not)
                              | {path: ., applies_to: (.[:-("/REVIEW.md" | length)] + "/")}] | sort_by(.path))}
  ' <<<"$selection" || { rm -rf "$work"; return 1; }
  rm -rf "$work"
}

# write_policy_manifest DIR TREEISH OUTPUT [HEAD] -> writes the manifest and enforces RC9's bounds, so checkout-pr.sh and
# the lens collector prepare the same artifact. HEAD, the pinned pull-request head, selects subdirectory REVIEW.md files (RC18).
write_policy_manifest() {
  local manifest max_files="${REVIEW_PR_MAX_POLICY_FILES:-40}" max_skills="${REVIEW_PR_MAX_SKILL_INDEX:-200}" n_files n_skills n_fallback fallback_file
  [[ "$max_files" =~ ^[0-9]+$ ]] || die 2 "REVIEW_PR_MAX_POLICY_FILES must be a non-negative integer, got '$max_files'"
  [[ "$max_skills" =~ ^[0-9]+$ ]] || die 2 "REVIEW_PR_MAX_SKILL_INDEX must be a non-negative integer, got '$max_skills'"
  fallback_file="$(mktemp "${TMPDIR:-/tmp}/review-pr-fallback.XXXXXX")" || die 1 "cannot create a temporary file"
  manifest="$(policy_manifest_json "$1" "$2" "$fallback_file" "${4:-}")" || { rm -f "$fallback_file"; exit 1; }
  n_fallback="$(cat "$fallback_file")"; rm -f "$fallback_file"
  n_files="$(jq '(.policy_files | length) + (.scoped_policy_files | length)' <<<"$manifest")"
  n_skills="$(jq '.skills | length' <<<"$manifest")"
  [ "$n_files" -le "$max_files" ] \
    || die 1 "base policy manifest has $n_files files, exceeding REVIEW_PR_MAX_POLICY_FILES=$max_files ($n_fallback of them skills whose frontmatter could not be read)"
  [ "$n_skills" -le "$max_skills" ] \
    || die 1 "base skill index has $n_skills skills, exceeding REVIEW_PR_MAX_SKILL_INDEX=$max_skills"
  printf '%s\n' "$manifest" > "$3"
}

# ensure_merge_base CLONE BASE_SHA HEAD_SHA PULL_REF
# Deepens until the merge base is present. Every fetch names PULL_REF as well as the configured
# refspec: without it, `git fetch --deepen origin` follows only refs/heads/* and never deepens the
# PR-only lineage (tests/deepen-test.sh), so only --unshallow would ever recover.
ensure_merge_base() {
  local clone="$1" base="$2" head="$3" pull="$4"
  have() { git -C "$clone" cat-file -e "$base^{commit}" 2>/dev/null && git -C "$clone" merge-base "$base" "$head" >/dev/null 2>&1; }
  have && return 0
  git -C "$clone" fetch --quiet origin "$base" 2>/dev/null || true
  for _ in 1 2 3; do have && return 0; git -C "$clone" fetch --quiet --deepen=200 origin "$pull" || true; done
  have && return 0
  git -C "$clone" fetch --quiet --unshallow origin "$pull" || true
  have
}

# Refuse to delete anything that is not a directory this tool created.
scratch_guard() { # scratch_guard DIR
  local d="$1"
  [ -n "${REVIEW_PR_SCRATCH:-}" ] || die 1 "REVIEW_PR_SCRATCH unset during cleanup"
  case "$d" in "$REVIEW_PR_SCRATCH"/*) ;; *) die 1 "refusing to remove '$d': outside REVIEW_PR_SCRATCH";; esac
  [ -f "$d/.review-pr" ] || die 1 "refusing to remove '$d': no .review-pr marker"
}
