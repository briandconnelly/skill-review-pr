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
INCLUDES_FILE="$(nul_capture review_include_paths "$DIR" "$BASE")" || exit "$?"
# shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
{ rm -f "$INCLUDES_FILE"; while IFS= read -r -d '' p; do INCLUDES+=("$p"); done; } < "$INCLUDES_FILE"
# Restoring an include must not delete head content: a head directory at its path, or a head file or symlink at one of
# its ancestors, would be removed to make room. Nothing has been removed yet.
for p in "${INCLUDES[@]+"${INCLUDES[@]}"}"; do
  mode="$(g --literal-pathspecs ls-tree --format='%(objectmode)' "$HEAD" -- "$p")" \
    || die 1 "cannot inspect $p in head tree $HEAD"
  case "$mode" in 040000|160000) false;; esac \
    || die 1 "REVIEW.md includes $p, which the head tree holds as a directory or submodule; restoring it would delete head content (RC17), so this review is refused"
  a="$p"
  while [[ "$a" == */* ]]; do
    a="${a%/*}"
    mode="$(g --literal-pathspecs ls-tree --format='%(objectmode)' "$HEAD" -- "$a")" \
      || die 1 "cannot inspect $a in head tree $HEAD"
    case "$mode" in
      ''|040000) ;;
      *) die 1 "REVIEW.md includes $p, but the head tree holds $a as a file or symlink; restoring it would delete head content (RC17), so this review is refused";;
    esac
  done
done

# Subdirectory REVIEW.md files (RC18). Every head copy at a path that can hold one is set aside, and every base copy is
# restored, whether or not it applies to this pull request, so no head text sits in the checkout under the name of review
# guidance. Only the files scoped_review_paths selects are review guidance in the manifest. A restore that would delete
# head content (a head directory or submodule at the path, or a head file or symlink at an ancestor) is refused for a
# selected file and skipped for any other, which then stays absent. Nothing has been removed yet.
scoped_review_paths "$DIR" "$BASE" "$HEAD" > "$WORK/scoped"
review_guidance_entries "$DIR" "$BASE" > "$WORK/guide.base"
review_guidance_entries "$DIR" "$HEAD" > "$WORK/guide.head"
restore_conflict() { # restore_conflict PATH -> prints why restoring PATH from the base would delete head content, or nothing;
  # fails only when a lookup fails, so a conflict is never confused with an inspection error
  local a="$1" m
  # Each lookup is status-checked: a failed one must not read as an absent entry.
  m="$(g --literal-pathspecs ls-tree --format='%(objectmode)' "$HEAD" -- "$1")" || die 1 "cannot inspect $1 in $HEAD"
  case "$m" in
    040000|160000) printf 'the head tree holds %s as a directory or submodule' "$1"; return 0;;
  esac
  while [[ "$a" == */* ]]; do
    a="${a%/*}"
    m="$(g --literal-pathspecs ls-tree --format='%(objectmode)' "$HEAD" -- "$a")" || die 1 "cannot inspect $a in $HEAD"
    case "$m" in
      ''|040000) ;;
      *) printf 'the head tree holds %s as a file or symlink' "$a"; return 0;;
    esac
  done
}
: > "$WORK/guide.rm"
while IFS= read -r -d '' rec; do
  p="${rec#*$'\t'}"
  case "${rec%% *}" in 100644|100755|120000) printf '%s\0' "$p" >> "$WORK/guide.rm";; esac
done < "$WORK/guide.head"
while IFS= read -r -d '' rec; do
  p="${rec#*$'\t'}"
  case "${rec%% *}" in 100644|100755) ;; *) continue;; esac
  selected=0
  while IFS= read -r -d '' s; do [ "$s" != "$p" ] || { selected=1; break; }; done < "$WORK/scoped"
  why="$(restore_conflict "$p")" || exit 1
  if [ -n "$why" ]; then
    [ "$selected" = 0 ] || die 1 "$p applies to this pull request, but $why; restoring it would delete head content (RC18), so this review is refused"
    continue
  fi
  # A path the adapter already restores is not written twice, and the adapter alone decides what returns under the
  # configuration trees it removes.
  adapter_is_policy_path "$p" && continue
  owned=0
  for r in "${ADAPTER_ALWAYS_REMOVE[@]+"${ADAPTER_ALWAYS_REMOVE[@]}"}" "${ADAPTER_POLICY_ROOTS[@]+"${ADAPTER_POLICY_ROOTS[@]}"}"; do
    case "$p" in "$r"/*) owned=1;; esac
  done
  [ "$owned" = 0 ] || continue
  printf '%s\0' "$rec" >> "$WORK/records"
done < "$WORK/guide.base"

# Compare from the merge base, like pr.diff: a policy file changed only on the base branch is not a PR change.
# Resolve it first so a missing merge base fails here instead of yielding an empty list.
MERGE_BASE="$(g merge-base "$BASE" "$HEAD")" || die 1 "no merge base for $BASE and $HEAD"
# A path under a base policy symlink's target is policy too: the reviewer reads its base copy at the link.
is_policy_change() {
  local t LC_ALL=C
  adapter_is_policy_path "$1" && return 0
  # Every subdirectory REVIEW.md is isolated (RC18), so a change to one is reported whether or not it applies.
  [[ "$1" != */REVIEW.md ]] || return 0
  if [ "${#INCLUDES[@]}" -gt 0 ]; then
    for t in "${INCLUDES[@]}"; do [ "$1" != "$t" ] || return 0; done
  fi
  if [ "${#LINK_TARGETS[@]}" -gt 0 ]; then
    for t in "${LINK_TARGETS[@]}"; do case "$1" in "$t"|"$t"/*) return 0;; esac; done
  fi
  return 1
}
# --no-renames: a rename reports only its destination, which would hide a policy file renamed out of policy.
# --ignore-submodules=none: a .gitmodules `ignore` setting, which the pull request controls, would hide a submodule
# update from policy_changes and from the case-insensitive alias check below.
# The diff goes to a file, not a process substitution, so its exit status is not lost.
g diff -z --name-only --no-renames --ignore-submodules=none "$MERGE_BASE" "$HEAD" > "$WORK/changed" \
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
    if (shopt -s nocasematch; adapter_is_policy_path "$p" || [[ "$p" == */REVIEW.md ]]); then
      die 1 "the pull request changes $p, which this case-insensitive checkout would open as a policy file; it would escape policy isolation, so this review is refused"
    fi
  done < "$WORK/changed"
fi

HEAD_POLICY="$(nul_capture policy_paths "$DIR" "$HEAD")" || exit "$?"

# On a case-insensitive checkout, a path that isolation writes or removes must not share its letter-case-folded name,
# or that of any ancestor directory, with a differently spelled path: restoring base `REVIEW.md` would overwrite an
# unchanged head `review.md` or collide with a head directory `review.md/`, and removing `.claude` would remove
# `.Claude`. Destinations are the restore targets, the head policy paths, and both adapter removal lists; each is
# checked against the others and against every head entry, directories included. Folding is ASCII only (tr, byte-wise),
# matching what the checks above treat as a case variant. Nothing has been removed yet.
if [ "$(g config --bool core.ignorecase 2>/dev/null)" = true ]; then
  {
    while IFS= read -r -d '' rec; do printf '%s\0' "${rec#*$'\t'}"; done < "$WORK/records"
    cat "$HEAD_POLICY" "$WORK/guide.rm"
    for p in "${ADAPTER_POLICY_ROOTS[@]+"${ADAPTER_POLICY_ROOTS[@]}"}" "${ADAPTER_ALWAYS_REMOVE[@]+"${ADAPTER_ALWAYS_REMOVE[@]}"}"; do
      printf '%s\0' "$p"
    done
  } | while IFS= read -r -d '' p; do
    # Every ancestor directory and the path itself: a case alias at any component lands on the same file.
    prefix=""
    while :; do
      case "$p" in */*) part="${p%%/*}"; p="${p#*/}";; *) part="$p"; p="";; esac
      prefix="${prefix:+$prefix/}$part"; printf '%s\0' "$prefix"
      [ -n "$p" ] || break
    done
  done > "$WORK/dest"
  g ls-tree -r -t -z --name-only "$HEAD" > "$WORK/head" || die 1 "cannot list head tree $HEAD"
  LC_ALL=C tr '[:upper:]' '[:lower:]' < "$WORK/dest" > "$WORK/dest.fold"
  LC_ALL=C tr '[:upper:]' '[:lower:]' < "$WORK/head" > "$WORK/head.fold"
  # Each path becomes one record FOLD SEP EXACT SEP KIND (d: isolation writes or removes it; h: a head entry). Sorted
  # bytewise, records sharing a folded name are adjacent, because SEP sorts below every byte a path may hold, so one
  # pass finds every group with two spellings, in O(n log n). A path holding SEP or byte 1 is refused, since it could
  # fake a record boundary.
  SEP=$'\002'
  emit_records() { # emit_records EXACT_FILE FOLD_FILE KIND
    local e f
    while IFS= read -r -d '' e <&3 && IFS= read -r -d '' f <&4; do
      case "$e" in *"$SEP"*|*$'\001'*) die 1 "a path contains a control byte this case-insensitive checkout cannot compare safely; this review is refused";; esac
      printf '%s\0' "$f$SEP$e$SEP$3"
    done 3< "$1" 4< "$2"
  }
  { emit_records "$WORK/dest" "$WORK/dest.fold" d; emit_records "$WORK/head" "$WORK/head.fold" h; } > "$WORK/fold.records"
  LC_ALL=C sort -z -u "$WORK/fold.records" > "$WORK/fold.sorted" || die 1 "cannot sort the case-folded path listing"
  # Per group: the first spelling, whether another spelling appears, and whether any record is a destination.
  gfold=""; gexact=""; gdest=0; gother=""; started=0
  check_group() {
    [ "$started" = 1 ] && [ -n "$gother" ] && [ "$gdest" = 1 ] || return 0
    die 1 "the paths $gexact and $gother name the same file on this case-insensitive checkout, and policy isolation writes or removes one of them; this review is refused"
  }
  while IFS= read -r -d '' rec; do
    kind="${rec##*"$SEP"}"; rec="${rec%"$SEP"*}"
    # FOLD and EXACT have equal length, since folding maps byte to byte.
    len=$(( (${#rec} - 1) / 2 )); f="${rec:0:len}"; e="${rec:len+1}"
    if [ "$started" = 0 ] || [ "$f" != "$gfold" ]; then
      check_group; gfold="$f"; gexact="$e"; gdest=0; gother=""; started=1
    elif [ "$e" != "$gexact" ]; then
      gother="$e"
    fi
    [ "$kind" != d ] || gdest=1
  done < "$WORK/fold.sorted"
  check_group
fi

# shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
{ rm -f "$HEAD_POLICY"; while IFS= read -r -d '' p; do rm -f "${DIR:?}/$p"; done; } < "$HEAD_POLICY"
while IFS= read -r -d '' p; do rm -f "${DIR:?}/$p"; done < "$WORK/guide.rm"
if [ "${#ADAPTER_POLICY_ROOTS[@]}" -gt 0 ]; then
  for p in "${ADAPTER_POLICY_ROOTS[@]}"; do rm -rf "${DIR:?}/$p"; done
fi
# Restore through a private index so a symlinked policy path receives its target's base blobs; the
# repository's own index is left as checked out. Attributes come from the base commit, as in the pinned diff (RC12):
# the private index holds no .gitattributes, so Git would otherwise read the head checkout's, and a head-only rule
# such as working-tree-encoding would re-encode the base text.
if [ -s "$WORK/records" ]; then
  GIT_INDEX_FILE="$WORK/index" git -C "$DIR" update-index -z --index-info < "$WORK/records"
  GIT_INDEX_FILE="$WORK/index" git_wt -C "$DIR" --attr-source="$BASE" checkout-index -f -a
fi

if [ "${#ADAPTER_ALWAYS_REMOVE[@]}" -gt 0 ]; then
  for p in "${ADAPTER_ALWAYS_REMOVE[@]}"; do rm -rf "${DIR:?}/$p"; done
fi

printf '%s\n' "$changes"
