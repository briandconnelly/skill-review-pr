#!/usr/bin/env bash
# scripts/publish-runtime.sh against a local bare remote: a stale rerun never
# moves `main`, the current revision still publishes, and lookup failures
# stop the run. See issue #42.
set -uo pipefail

PUB="$(cd "$(dirname "$0")/.." && pwd)/publish-runtime.sh"
REAL_GIT=$(command -v git)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
FAIL=0
fail() { echo "FAIL: $*"; FAIL=1; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_NOSYSTEM=1 HOME="$T/home"
mkdir -p "$HOME"

# Fixture release trees, each different from the others.
for r in A B C; do
  mkdir -p "$T/rel$r/review-pr"
  echo "runtime $r" >"$T/rel$r/review-pr/SKILL.md"
  touch "$T/rel$r/.skill-review-pr-release"
done

ORIGIN="$T/origin.git"
git init -q --bare "$ORIGIN"
git clone -q "$ORIGIN" "$T/src" 2>/dev/null
(
  cd "$T/src" || exit 1
  git commit -q --allow-empty -m init && git push -q origin HEAD:refs/heads/main
  git commit -q --allow-empty -m A && git rev-parse HEAD >"$T/shaA"
  git commit -q --allow-empty -m B && git rev-parse HEAD >"$T/shaB"
  git commit -q --allow-empty -m C && git rev-parse HEAD >"$T/shaC"
)
A=$(cat "$T/shaA") B=$(cat "$T/shaB") C=$(cat "$T/shaC")
set_dev() { git -C "$T/src" push -q -f origin "$1:refs/heads/dev"; }
main_oid() { git --git-dir="$ORIGIN" rev-parse refs/heads/main; }
main_file() { git --git-dir="$ORIGIN" show refs/heads/main:review-pr/SKILL.md; }

# Current revision publishes.
set_dev "$B"
bash "$PUB" "$T/relB" "$ORIGIN" "$B" >/dev/null || fail "publishing the dev tip B exited nonzero"
[ "$(main_file)" = "runtime B" ] || fail "main does not hold B's tree after publishing B"
after_b=$(main_oid)

# Stale rerun of A skips and leaves main at B.
out=$(bash "$PUB" "$T/relA" "$ORIGIN" "$A") || fail "stale rerun of A exited nonzero"
grep -q "not publishing $A" <<<"$out" || fail "stale rerun of A did not report the skip: $out"
[ "$(main_oid)" = "$after_b" ] || fail "stale rerun of A moved main"

# Rerun of the current revision still succeeds, as an unchanged no-op.
out=$(bash "$PUB" "$T/relB" "$ORIGIN" "$B") || fail "rerun of B exited nonzero"
grep -q "nothing to publish" <<<"$out" || fail "rerun of B did not report an unchanged tree: $out"
[ "$(main_oid)" = "$after_b" ] || fail "rerun of B moved main"

# A newer revision publishes on top.
set_dev "$C"
bash "$PUB" "$T/relC" "$ORIGIN" "$C" >/dev/null || fail "publishing C exited nonzero"
[ "$(main_file)" = "runtime C" ] || fail "main does not hold C's tree after publishing C"
[ "$(git --git-dir="$ORIGIN" rev-parse refs/heads/main~1)" = "$after_b" ] || fail "C's release is not a child of B's"
after_c=$(main_oid)

# Race: A is the tip and commits, but another run moves main just before A
# pushes. A's non-force push must be rejected and main must keep that release.
mkdir -p "$T/shim"
cat >"$T/shim/git" <<EOF
#!/usr/bin/env bash
if [ "\$1" = push ] && [ -n "\${RACE_MAIN:-}" ]; then
  "$REAL_GIT" --git-dir="$ORIGIN" update-ref refs/heads/main "\$RACE_MAIN"
fi
if [ "\$1" = ls-remote ] && [ -n "\${LSREMOTE_FAIL:-}" ]; then exit 128; fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$T/shim/git"
race_main=$(git --git-dir="$ORIGIN" commit-tree "$(git --git-dir="$ORIGIN" rev-parse "$after_c^{tree}")" -p "$after_c" -m racer)
set_dev "$A"
out=$(PATH="$T/shim:$PATH" RACE_MAIN="$race_main" bash "$PUB" "$T/relA" "$ORIGIN" "$A" 2>&1) \
  && fail "a run whose main snapshot went stale pushed successfully"
grep -qE "rejected|non-fast-forward|fetch first" <<<"$out" || fail "a stale main snapshot was not stopped by a rejected push: $out"
[ "$(main_oid)" = "$race_main" ] || fail "a run whose main snapshot went stale moved main"

# A failed dev lookup stops the run without touching main.
PATH="$T/shim:$PATH" LSREMOTE_FAIL=1 bash "$PUB" "$T/relA" "$ORIGIN" "$A" >/dev/null 2>&1 \
  && fail "a failed dev lookup exited zero"
[ "$(main_oid)" = "$race_main" ] || fail "a failed dev lookup moved main"

# A missing dev ref is an error, not a skip.
git --git-dir="$ORIGIN" update-ref -d refs/heads/dev
bash "$PUB" "$T/relA" "$ORIGIN" "$A" >/dev/null 2>&1 && fail "a missing dev ref exited zero"
[ "$(main_oid)" = "$race_main" ] || fail "a missing dev ref moved main"

# A missing main is an error, not a first publish.
set_dev "$A"
git --git-dir="$ORIGIN" update-ref -d refs/heads/main
bash "$PUB" "$T/relA" "$ORIGIN" "$A" >/dev/null 2>&1 && fail "a missing main exited zero"
git --git-dir="$ORIGIN" rev-parse -q --verify refs/heads/main >/dev/null && fail "a missing main was created"

[ "$FAIL" = 0 ] && echo "publish-runtime: all checks passed"
exit "$FAIL"
