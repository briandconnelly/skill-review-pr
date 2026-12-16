#!/usr/bin/env bash
# isolate-policy.sh RUNNER DIR BASE_SHA HEAD_SHA
# Implements RC4 from references/runner-contract.md with runner-owned policy definitions.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
# shellcheck disable=SC1091
. "$HERE/lib.sh"
need_cmd jq; need_cmd cmp

[ "$#" -eq 4 ] || die 2 "usage: isolate-policy.sh RUNNER DIR BASE_SHA HEAD_SHA"
RUNNER="$1"; DIR="$2"; BASE="$3"; HEAD="$4"
load_adapter "$RUNNER"
[ -d "$DIR/.git" ] || die 2 "not a git repository: $DIR"
g() { git -C "$DIR" "$@"; }

# Refuse before anything is removed or restored: a symlink or submodule at docs or .github in either tree hides
# standards documents from this isolation (RC14).
refuse_standards_alias "$DIR" "$BASE" base
refuse_standards_alias "$DIR" "$HEAD" head

# One walk of the base tree resolves its policy symlinks from tree objects and builds the restore records, before
# anything is removed (RC11): following a link through the working tree would read its target from the head checkout.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/review-pr-policy.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
policy_index "$DIR" "$BASE" "$WORK/links" > "$WORK/records"
LINK_TARGETS=()
while IFS= read -r -d '' _link && IFS= read -r -d '' target; do LINK_TARGETS+=("$target"); done < "$WORK/links"

# Files the base root REVIEW.md includes (RC17) are policy too: a change to one is reported like a policy change.
INCLUDES=()
while IFS= read -r -d '' p; do INCLUDES+=("$p"); done < <(review_include_paths "$DIR" "$BASE"; printf 'x\0')
[ "${INCLUDES[${#INCLUDES[@]}-1]}" = x ] || die 1 "cannot list the files REVIEW.md includes"
unset 'INCLUDES[${#INCLUDES[@]}-1]'
# Restoring an include must not delete head content: a head directory at its path, or a head file or symlink at one of
# its ancestors, would be removed to make room. Nothing has been removed yet.
for p in "${INCLUDES[@]+"${INCLUDES[@]}"}"; do
  case "$(g --literal-pathspecs ls-tree --format='%(objectmode)' "$HEAD" -- "$p")" in 040000|160000) false;; esac \
    || die 1 "REVIEW.md includes $p, which the head tree holds as a directory or submodule; restoring it would delete head content (RC17), so this review is refused"
  a="$p"
  while [[ "$a" == */* ]]; do
    a="${a%/*}"
    case "$(g --literal-pathspecs ls-tree --format='%(objectmode)' "$HEAD" -- "$a")" in
      ''|040000) ;;
      *) die 1 "REVIEW.md includes $p, but the head tree holds $a as a file or symlink; restoring it would delete head content (RC17), so this review is refused";;
    esac
  done
done

# Compare from the merge base, like pr.diff: a policy file changed only on the base branch is not a PR change.
# Resolve it first so a missing merge base fails here instead of yielding an empty list.
MERGE_BASE="$(g merge-base "$BASE" "$HEAD")" || die 1 "no merge base for $BASE and $HEAD"
# A path under a base policy symlink's target is policy too: the reviewer reads its base copy at the link.
is_policy_change() {
  local t LC_ALL=C
  adapter_is_policy_path "$1" && return 0
  if [ "${#INCLUDES[@]}" -gt 0 ]; then
    for t in "${INCLUDES[@]}"; do [ "$1" != "$t" ] || return 0; done
  fi
  if [ "${#LINK_TARGETS[@]}" -gt 0 ]; then
    for t in "${LINK_TARGETS[@]}"; do case "$1" in "$t"|"$t"/*) return 0;; esac; done
  fi
  return 1
}
# --no-renames: a rename reports only its destination, which would hide a policy file renamed out of policy.
# The diff goes to a file, not a process substitution, so its exit status is not lost.
g diff -z --name-only --no-renames "$MERGE_BASE" "$HEAD" > "$WORK/changed" \
  || die 1 "git diff failed listing changed paths from merge base $MERGE_BASE to $HEAD"
changes="$(
  while IFS= read -r -d '' p; do if is_policy_change "$p"; then printf '%s\0' "$p"; fi; done < "$WORK/changed" \
    | nul_paths_json
)"

# Policy paths match case-sensitively, but on a case-insensitive checkout a changed path such as `sub/claude.md` or
# `.Claude/settings.json` opens under its policy name, carrying head text past isolation and policy_changes. Such a
# path is refused, not admitted: matching case-insensitively would leave two Git paths naming one file to remove and
# restore. Unchanged paths hold base text, so only changed ones are checked. Nothing has been removed yet.
if [ "$(g config --bool core.ignorecase 2>/dev/null)" = true ]; then
  while IFS= read -r -d '' p; do
    is_policy_change "$p" && continue
    if (shopt -s nocasematch; adapter_is_policy_path "$p"); then
      die 1 "the pull request changes $p, which this case-insensitive checkout would open as a policy file; it would escape policy isolation, so this review is refused"
    fi
  done < "$WORK/changed"
fi

HEAD_POLICY="$(nul_capture policy_paths "$DIR" "$HEAD")" || exit "$?"
# shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
{ rm -f "$HEAD_POLICY"; while IFS= read -r -d '' p; do rm -f "${DIR:?}/$p"; done; } < "$HEAD_POLICY"
if [ "${#ADAPTER_POLICY_ROOTS[@]}" -gt 0 ]; then
  for p in "${ADAPTER_POLICY_ROOTS[@]}"; do rm -rf "${DIR:?}/$p"; done
fi
# Restore through a private index so a symlinked policy path receives its target's base blobs; the
# repository's own index is left as checked out.
if [ -s "$WORK/records" ]; then
  GIT_INDEX_FILE="$WORK/index" git -C "$DIR" update-index -z --index-info < "$WORK/records"
  GIT_INDEX_FILE="$WORK/index" git_wt -C "$DIR" checkout-index -f -a
fi

if [ "${#ADAPTER_ALWAYS_REMOVE[@]}" -gt 0 ]; then
  for p in "${ADAPTER_ALWAYS_REMOVE[@]}"; do rm -rf "${DIR:?}/$p"; done
fi

printf '%s\n' "$changes"
