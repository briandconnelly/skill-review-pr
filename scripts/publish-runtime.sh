#!/usr/bin/env bash
# Commit a built release tree onto `main`, only while SOURCE_SHA is still the
# tip of `dev`.
#
# usage: publish-runtime.sh RELEASE_DIR REMOTE_URL SOURCE_SHA
#
# A rerun of an older workflow keeps its original SHA; without the guard it
# would fast-forward `main` to that older tree after a newer one shipped.
# Order matters: `main` is cloned first, then `dev` is checked, then the
# commit is pushed without force onto the cloned parent. If a newer run
# publishes after the clone, the push is non-fast-forward and is rejected;
# the script then starts over from a fresh clone and a fresh dev check, so a
# stale run ends by skipping and never restores an older tree. Runs need no
# concurrency group, which could evict the dev tip's pending run.
#
# REMOTE_URL carries no credentials: the caller supplies them through the
# environment (GIT_CONFIG_COUNT/GIT_CONFIG_KEY_n/GIT_CONFIG_VALUE_n), so the
# token appears in neither argv nor the clone's remote config.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: publish-runtime.sh RELEASE_DIR REMOTE_URL SOURCE_SHA" >&2
  exit 2
fi
release=$1 url=$2 sha=$3

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

dev_tip() {
  local out
  out=$(git ls-remote --exit-code --refs "$url" refs/heads/dev) || {
    echo "publish-runtime: could not read refs/heads/dev from the remote" >&2
    return 1
  }
  out=${out%%[[:space:]]*}
  case "$out" in
    *[!0-9a-f]* | "") echo "publish-runtime: malformed dev tip: $out" >&2; return 1 ;;
  esac
  printf '%s\n' "$out"
}

attempts=5
for attempt in $(seq 1 "$attempts"); do
  rm -rf "$work/repo"
  # A missing `main` is an error, not a first publish: starting a fresh
  # branch would orphan its history.
  git clone -q --branch main --single-branch "$url" "$work/repo"
  cd "$work/repo"

  # Check freshness after taking the `main` snapshot; see the header.
  tip=$(dev_tip)
  if [ "$tip" != "$sha" ]; then
    echo "::notice::not publishing $sha: dev is now at $tip, whose run publishes it"
    exit 0
  fi

  git rm -rq --quiet . 2>/dev/null || true
  find . -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
  cp -R "$release/." .
  rm -f .skill-review-pr-release
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git add -A
  subject="chore(release): runtime tree for $sha"
  if git diff --cached --quiet; then
    if [ "$(git log -1 --format=%s)" = "$subject" ]; then
      echo "release for $sha already on main; nothing to publish"
      exit 0
    fi
    # Commit even an unchanged tree for a new source, so main moves and an
    # older run that already passed its dev check has its push rejected
    # instead of fast-forwarding its tree over this one.
    git commit -q --allow-empty -m "$subject"
  else
    git commit -q -m "$subject"
  fi
  if git push -q "$url" HEAD:refs/heads/main; then
    exit 0
  fi
  echo "publish-runtime: push rejected on attempt $attempt of $attempts; main moved, starting over" >&2
  cd "$work"
done
echo "publish-runtime: main kept moving; gave up after $attempts attempts" >&2
exit 1
