#!/usr/bin/env bash
# scripts/publish-runtime.sh against a local bare remote: a stale rerun never
# moves `main`, the current revision still publishes, and lookup failures
# stop the run. See issue #42.
set -uo pipefail

PUB="$(cd "$(dirname "$0")/.." && pwd)/publish-runtime.sh"
REAL_GIT=$(command -v git)
export ORIG_PATH=$PATH
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
FAIL=0
fail() { echo "FAIL: $*"; FAIL=1; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1 HOME="$T/home"
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_CONFIG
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
grep -q "already on main" <<<"$out" || fail "rerun of B did not report its release as already published: $out"
[ "$(main_oid)" = "$after_b" ] || fail "rerun of B moved main"

# A newer revision publishes on top.
set_dev "$C"
bash "$PUB" "$T/relC" "$ORIGIN" "$C" >/dev/null || fail "publishing C exited nonzero"
[ "$(main_file)" = "runtime C" ] || fail "main does not hold C's tree after publishing C"
[ "$(git --git-dir="$ORIGIN" rev-parse refs/heads/main~1)" = "$after_b" ] || fail "C's release is not a child of B's"
after_c=$(main_oid)

# Races: another run moves main (and maybe dev) just before this run's first
# push. The non-force push is rejected, and the run starts over from a fresh
# clone and a fresh dev check. The shim applies a queued move once.
mkdir -p "$T/shim"
cat >"$T/shim/git" <<SHIM
#!/usr/bin/env bash
if [ "\$1" = push ] && [ -f "$T/race-main" ]; then
  "$REAL_GIT" --git-dir="$ORIGIN" update-ref refs/heads/main "\$(cat "$T/race-main")"
  if [ -f "$T/race-dev" ]; then
    "$REAL_GIT" --git-dir="$ORIGIN" update-ref refs/heads/dev "\$(cat "$T/race-dev")"
  fi
  rm -f "$T/race-main" "$T/race-dev"
fi
if [ "\$1" = push ] && [ -f "$T/race-cmd" ]; then
  cmd=\$(cat "$T/race-cmd"); rm -f "$T/race-cmd"
  PATH="$ORIG_PATH" bash -c "\$cmd" >/dev/null
fi
if [ "\$1" = push ] && [ -n "\${PUSH_ALWAYS_RACES:-}" ]; then
  cur=\$("$REAL_GIT" --git-dir="$ORIGIN" rev-parse refs/heads/main)
  "$REAL_GIT" --git-dir="$ORIGIN" update-ref refs/heads/main "\$("$REAL_GIT" --git-dir="$ORIGIN" commit-tree "\$cur^{tree}" -p "\$cur" -m racer)"
fi
if [ "\$1" = ls-remote ] && [ -n "\${LSREMOTE_FAIL:-}" ]; then exit 128; fi
exec "$REAL_GIT" "\$@"
SHIM
chmod +x "$T/shim/git"
racer() { git --git-dir="$ORIGIN" commit-tree "$(git --git-dir="$ORIGIN" rev-parse "$1^{tree}")" -p "$1" -m racer; }

# Only main moved and this run is still the dev tip: it publishes on top.
set_dev "$A"
race_main=$(racer "$after_c")
echo "$race_main" >"$T/race-main"
out=$(PATH="$T/shim:$PATH" bash "$PUB" "$T/relA" "$ORIGIN" "$A" 2>&1) || fail "a tip run that lost one race exited nonzero: $out"
grep -q "push rejected" <<<"$out" || fail "the race did not reject the first push: $out"
[ "$(main_file)" = "runtime A" ] || fail "a tip run that lost one race did not publish"
[ "$(git --git-dir="$ORIGIN" rev-parse refs/heads/main~1)" = "$race_main" ] || fail "the retried release is not a child of the racing release"
after_a=$(main_oid)

# Main and dev both moved: the retry sees the new tip and skips.
race_main=$(racer "$after_a")
echo "$race_main" >"$T/race-main"
echo "$C" >"$T/race-dev"
set_dev "$B"
out=$(PATH="$T/shim:$PATH" bash "$PUB" "$T/relB" "$ORIGIN" "$B" 2>&1) || fail "a run overtaken during a race exited nonzero: $out"
grep -q "not publishing $B" <<<"$out" || fail "a run overtaken during a race did not skip: $out"
[ "$(main_oid)" = "$race_main" ] || fail "a run overtaken during a race moved main"

# Main never stops moving: the run gives up with an error and never
# publishes its tree.
set_dev "$C"
PATH="$T/shim:$PATH" PUSH_ALWAYS_RACES=1 bash "$PUB" "$T/relC" "$ORIGIN" "$C" >/dev/null 2>&1 \
  && fail "a run that never won the race exited zero"
[ "$(main_file)" = "runtime A" ] || fail "a run that never won the race published its tree"
race_main=$(main_oid)
set_dev "$A"

# A newer run whose tree matches main still moves main, so an older run that
# passed its dev check before the newer one started cannot fast-forward over
# it. Here dev moves to D, whose tree equals main's, and D publishes, all
# between A's dev check and A's push.
(cd "$T/src" && git commit -q --allow-empty -m D && git rev-parse HEAD >"$T/shaD")
D=$(cat "$T/shaD")
mkdir -p "$T/relD/review-pr"
main_file >"$T/relD/review-pr/SKILL.md"
before=$(main_oid)
set_dev "$C"
printf '%s\n' "git -C '$T/src' push -q -f origin '$D:refs/heads/dev' && bash '$PUB' '$T/relD' '$ORIGIN' '$D'" >"$T/race-cmd"
out=$(PATH="$T/shim:$PATH" bash "$PUB" "$T/relC" "$ORIGIN" "$C" 2>&1) || fail "an older run overtaken by a same-tree run exited nonzero: $out"
grep -q "not publishing $C" <<<"$out" || fail "an older run overtaken by a same-tree run did not skip: $out"
[ "$(main_file)" = "$(cat "$T/relD/review-pr/SKILL.md")" ] || fail "an older run restored its tree over a newer same-tree release"
[ "$(git --git-dir="$ORIGIN" log -1 --format=%s refs/heads/main)" = "chore(release): runtime tree for $D" ] || fail "the same-tree run did not record its release"
[ "$(git --git-dir="$ORIGIN" rev-parse refs/heads/main~1)" = "$before" ] || fail "the same-tree release is not a child of the prior release"
race_main=$(main_oid)
set_dev "$A"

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
