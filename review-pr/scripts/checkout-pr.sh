#!/usr/bin/env bash
# checkout-pr.sh OWNER/REPO N
# Implements RC4, RC12, RC13, RC15, RC16 and RC17 in references/runner-contract.md.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
# shellcheck disable=SC1091
. "$HERE/lib.sh"

[ "$#" -eq 2 ] || die 2 "usage: checkout-pr.sh OWNER/REPO N"
SLUG="$1"; N="$2"
validate_ref "$SLUG" "$N"
[ -n "${REVIEW_PR_SCRATCH:-}" ] || die 2 "REVIEW_PR_SCRATCH must be set to a writable directory"
RUNNER="${REVIEW_PR_RUNNER:-claude}"
load_adapter "$RUNNER"
MAX_POLICY_FILES="${REVIEW_PR_MAX_POLICY_FILES:-40}"
[[ "$MAX_POLICY_FILES" =~ ^[0-9]+$ ]] || die 2 "REVIEW_PR_MAX_POLICY_FILES must be a non-negative integer, got '$MAX_POLICY_FILES'"
MAX_ISSUES="${REVIEW_PR_MAX_ISSUES:-10}"
[[ "$MAX_ISSUES" =~ ^[0-9]+$ ]] || die 2 "REVIEW_PR_MAX_ISSUES must be a non-negative integer, got '$MAX_ISSUES'"
MAX_SKILL_INDEX="${REVIEW_PR_MAX_SKILL_INDEX:-200}"
[[ "$MAX_SKILL_INDEX" =~ ^[0-9]+$ ]] || die 2 "REVIEW_PR_MAX_SKILL_INDEX must be a non-negative integer, got '$MAX_SKILL_INDEX'"

for c in git jq gh cmp; do need_cmd "$c"; done
# pinned_diff needs --attr-source (RC12), which git 2.41 added.
GIT_VERSION_OUTPUT="$(git --version 2>/dev/null)" || die 3 "cannot run 'git --version'"
[[ "$GIT_VERSION_OUTPUT" == "git version "* ]] || die 3 "cannot parse git version: ${GIT_VERSION_OUTPUT:-empty}"
GIT_VERSION_TOKEN="$(awk 'NR == 1 { print $3 }' <<<"$GIT_VERSION_OUTPUT")"
if [[ "$GIT_VERSION_TOKEN" =~ ^([0-9]+[.][0-9]+([.][0-9]+)?)(([.][0-9A-Za-z]+)*)$ ]]; then
  GIT_VERSION="${BASH_REMATCH[1]}"
  GIT_VERSION_SUFFIX="${BASH_REMATCH[3]}"
else
  die 3 "cannot parse git version: ${GIT_VERSION_OUTPUT:-empty}"
fi
case "$GIT_VERSION_SUFFIX" in
  *[.][rR][cC]*|*[.][aA][lL][pP][hH][aA]*|*[.][bB][eE][tT][aA]*|*[.][pP][rR][eE]*|*[.][dD][eE][vV]*)
    die 3 "cannot parse git version: $GIT_VERSION_OUTPUT";;
esac
semver_at_least "$GIT_VERSION" 2.41 || die 3 "git 2.41 or newer is required, found $GIT_VERSION"
require_jq
require_gh

# gh's stderr is left on this script's stderr, never captured: on a successful call a warning there would corrupt
# the JSON metadata. Only github.com is supported: qualify every gh call with the host so GH_HOST cannot redirect it.
REPO="github.com/$SLUG"
gh auth status --hostname github.com >/dev/null 2>&1 || die 3 "gh is not authenticated to github.com (run: gh auth login)"

META="$(gh pr view "$N" -R "$REPO" --json number,title,body,baseRefName,baseRefOid,headRefOid,headRepository,headRefName,isCrossRepository,url,state,isDraft,mergedAt,author,closingIssuesReferences)" \
  || die 1 "gh pr view failed for $SLUG#$N (gh's message is above)"
BASE_SHA="$(jq -r .baseRefOid <<<"$META")"
HEAD_SHA="$(jq -r .headRefOid <<<"$META")"
PR_URL="$(jq -r '.url' <<<"$META")"
[[ "$PR_URL" == "https://github.com/"* ]] || die 1 "gh returned a pull request outside github.com: $PR_URL"
[[ "$BASE_SHA" =~ ^[0-9a-f]{40}$ && "$HEAD_SHA" =~ ^[0-9a-f]{40}$ ]] || die 1 "could not resolve base/head SHAs from gh: $META"

mkdir -p "$REVIEW_PR_SCRATCH"
JOB="$(mktemp -d "$REVIEW_PR_SCRATCH/review-pr.XXXXXX")"
chmod 700 "$JOB"
: > "$JOB/.review-pr"
CLONE="$JOB/repo"
cleanup_on_fail() { keep_requested || { scratch_guard "$JOB" && rm -rf "$JOB"; }; }
# shellcheck disable=SC2154 # rc is assigned by this same trap string; shellcheck doesn't track it.
trap 'rc=$?; if [ $rc -ne 0 ]; then cleanup_on_fail; fi; exit $rc' EXIT
# Trapping INT and TERM, rather than dying on them, defers the exit until the foreground command finishes, so the
# EXIT trap never removes the job while a clone, fetch or isolation step is still writing into it.
trap 'trap "" INT TERM; exit 130' INT
trap 'trap "" INT TERM; exit 143' TERM

# --no-checkout: the default branch of a third-party repository is untrusted too, so only the
# git_wt checkout below may populate the working tree (and run any .gitattributes filters).
gh repo clone "$REPO" "$CLONE" -- --depth 50 --quiet --no-checkout >&2 || die 1 "gh repo clone failed for $SLUG"
g() { git -C "$CLONE" "$@"; }
# The clone's origin/HEAD names the default branch; empty when the remote does not advertise one, which the
# checkout reports as an unknown (null) pr_base_is_default rather than guessing.
DEFAULT_REF="$(g symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)"
DEFAULT_REF="${DEFAULT_REF#origin/}"
g fetch --quiet --depth 50 origin "refs/pull/$N/head" || die 1 "git fetch refs/pull/$N/head failed"
g cat-file -e "$HEAD_SHA^{commit}" 2>/dev/null || die 1 "pinned head $HEAD_SHA is not the current refs/pull/$N/head (PR moved?)"
# The head commit is untrusted: git_wt keeps its .gitattributes from selecting caller-configured filters.
git_wt -C "$CLONE" checkout -q --detach "$HEAD_SHA" || die 1 "git checkout --detach $HEAD_SHA failed"

ensure_merge_base "$CLONE" "$BASE_SHA" "$HEAD_SHA" "refs/pull/$N/head" \
  || die 1 "merge base of $BASE_SHA and $HEAD_SHA not found after unshallow"
# The pinned diff and the lens's [base] citations refer to this commit, not to the base-branch tip.
MERGE_BASE_SHA="$(g merge-base "$BASE_SHA" "$HEAD_SHA")" || die 1 "git merge-base $BASE_SHA $HEAD_SHA failed"

g branch -q -f "pr-$N" "$HEAD_SHA" || die 1 "git branch pr-$N failed"
g branch -q -f "pr-$N-base" "$BASE_SHA" || die 1 "git branch pr-$N-base failed"

# The child reads this pinned diff as data and receives no capability to modify it.
pinned_diff "$CLONE" "$BASE_SHA" "$HEAD_SHA" > "$JOB/pr.diff" \
  || die 1 "git diff failed for pinned base/head"
# An empty diff leaves nothing to review; stopping here spends no runner budget on it.
[ -s "$JOB/pr.diff" ] || die 1 "the pinned diff from merge base $MERGE_BASE_SHA to $HEAD_SHA is empty; nothing to review"
printf '%s\n' "$META" > "$JOB/pr.json"
write_linked_issues "$JOB/pr.json" "$JOB/issues.json" "$MAX_ISSUES" "$SLUG"
# gh's stderr is not captured: a warning on a successful call would otherwise read as a moved head.
NOW_HEAD="$(gh pr view "$N" -R "$REPO" --json headRefOid -q .headRefOid)" \
  || die 1 "gh pr view failed re-checking the head of $SLUG#$N (gh's message is above)"
[ "$NOW_HEAD" = "$HEAD_SHA" ] || die 1 "PR head changed during checkout ($HEAD_SHA -> $NOW_HEAD); re-run"

# The policy-changes array is PR-sized, so it reaches jq as a file, never as an argument.
"$HERE/isolate-policy.sh" "$RUNNER" "$CLONE" "$BASE_SHA" "$HEAD_SHA" > "$JOB/policy-changes.json" \
  || die 1 "isolate-policy.sh failed (exit $?)"
write_policy_manifest "$CLONE" "$BASE_SHA" "$JOB/policy-manifest.json"

# Status is as observed at checkout. Booleans are copied with has(), since jq's // would turn false into null.
# The metadata comes from pr.json on disk, never from argv: a PR body can exceed a single argument's size limit.
jq -n --arg dir "$JOB" --arg runner "$RUNNER" --arg base "$BASE_SHA" --arg head "$HEAD_SHA" --arg mb "$MERGE_BASE_SHA" --arg default_ref "$DEFAULT_REF" \
  --arg diff "$JOB/pr.diff" --arg meta "$JOB/pr.json" --arg context "$JOB/policy-manifest.json" --arg issues "$JOB/issues.json" \
  --slurpfile changes_doc "$JOB/policy-changes.json" --slurpfile meta_doc "$JOB/pr.json" \
  '$meta_doc[0] as $pr |
   {dir:$dir, runner:$runner, base_sha:$base, head_sha:$head, merge_base_sha:$mb, head_repo:($pr.headRepository.nameWithOwner // null), policy_changes:$changes_doc[0],
    pr_state:($pr.state // null), pr_is_draft:(if ($pr | has("isDraft")) then $pr.isDraft else null end), pr_merged_at:($pr.mergedAt // null),
    pr_author:($pr.author.login // null), pr_author_is_bot:(if (($pr.author | type) == "object" and ($pr.author | has("is_bot"))) then $pr.author.is_bot else null end),
    pr_base_ref:(($pr.baseRefName // "") | if . == "" then null else . end),
    pr_base_is_default:(if (($pr.baseRefName // "") == "" or $default_ref == "") then null else $pr.baseRefName == $default_ref end),
    diff_path:$diff, meta_path:$meta, policy_manifest_path:$context, issues_path:$issues}'
