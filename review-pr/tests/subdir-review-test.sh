#!/usr/bin/env bash
# Offline: subdirectory REVIEW.md files (RC18) are isolated everywhere, selected only where the pull request changes
# files, skipped under test, vendor and generated directories, and bounded by a refusal rather than truncation.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
FAIL=0
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P)/scripts"
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
# shellcheck disable=SC1091
. "$SRC/lib.sh"

fixture() { # fixture NAME -> creates $S/NAME as an empty repository and prints its path
  local fx="$S/$1"
  mkdir -p "$fx"; git -C "$fx" init -q -b main; git -C "$fx" config user.email t@example.com; git -C "$fx" config user.name t
  printf '%s\n' "$fx"
}
commit() { git -C "$1" add -A; git -C "$1" commit -qm "$2"; git -C "$1" rev-parse HEAD; }
scoped() { # scoped RUNNER DIR BASE HEAD -> the manifest's scoped_policy_files paths, comma-joined
  ( load_adapter "$1"; policy_manifest_json "$2" "$3" "" "$4" ) | jq -r '[.scoped_policy_files[].path] | join(",")'
}

# Selection, skipping and isolation.
F="$(fixture main)"
mkdir -p "$F/pkg/sub" "$F/pkg/tests" "$F/other" "$F/tests" "$F/quiet"
for d in pkg pkg/sub pkg/tests other tests quiet; do echo "base $d" > "$F/$d/REVIEW.md"; done
echo a > "$F/pkg/sub/a.py"; echo t > "$F/pkg/tests/t.py"; echo r > "$F/README"
FB="$(commit "$F" base)"
echo b > "$F/pkg/sub/a.py"; echo u > "$F/pkg/tests/t.py"                 # touch pkg/sub and pkg/tests
echo 'head other' > "$F/other/REVIEW.md"                                  # change a REVIEW.md itself
echo 'head tests' > "$F/tests/REVIEW.md"                                  # change one under a skipped directory
mkdir -p "$F/new"; echo 'head new' > "$F/new/REVIEW.md"; echo x > "$F/new/x.py"  # add one at head
FH="$(commit "$F" head)"
for runner in claude codex pi; do
  git -C "$F" checkout -q -f --detach "$FH"
  got="$(scoped "$runner" "$F" "$FB" "$FH")"
  [ "$got" = 'other/REVIEW.md,pkg/REVIEW.md,pkg/sub/REVIEW.md' ] || { echo "FAIL: main/$runner selected $got"; FAIL=1; }
  out="$("$SRC/isolate-policy.sh" "$runner" "$F" "$FB" "$FH")" || { echo "FAIL: main/$runner exited $?"; FAIL=1; continue; }
  [ "$out" = '["new/REVIEW.md","other/REVIEW.md","tests/REVIEW.md"]' ] || { echo "FAIL: main/$runner policy_changes $out"; FAIL=1; }
  [ "$(cat "$F/other/REVIEW.md")" = 'base other' ] || { echo "FAIL: main/$runner: other/REVIEW.md not restored"; FAIL=1; }
  [ "$(cat "$F/tests/REVIEW.md")" = 'base tests' ] || { echo "FAIL: main/$runner: skipped tests/REVIEW.md kept head text"; FAIL=1; }
  [ ! -e "$F/new/REVIEW.md" ] || { echo "FAIL: main/$runner: head-only new/REVIEW.md left in the checkout"; FAIL=1; }
  [ "$(cat "$F/new/x.py")" = x ] && [ "$(cat "$F/pkg/sub/a.py")" = b ] || { echo "FAIL: main/$runner: ordinary content touched"; FAIL=1; }
done
# Without a head, nothing is scoped: the manifest stays base-only.
got="$( ( load_adapter claude; policy_manifest_json "$F" "$FB" ) | jq -c .scoped_policy_files)"
[ "$got" = '[]' ] || { echo "FAIL: manifest without head scoped $got"; FAIL=1; }
got="$( ( load_adapter claude; policy_manifest_json "$F" "$FB" "" "$FH" ) | jq -r '.version, (.scoped_policy_files[0] | .applies_to)' | paste -sd, -)"
[ "$got" = '3,other/' ] || { echo "FAIL: manifest version or applies_to: $got"; FAIL=1; }

# A newline inside a component does not hide a skipped component after it.
F="$(fixture newline)"; NLD="$F/"$'a\nb'"/tests"; mkdir -p "$NLD"; echo r > "$NLD/REVIEW.md"; echo 0 > "$NLD/f"
FB="$(commit "$F" base)"; echo 1 > "$NLD/f"; FH="$(commit "$F" head)"
got="$(scoped claude "$F" "$FB" "$FH")"
[ -z "$got" ] || { echo "FAIL: newline: skipped tests/REVIEW.md selected: $(printf '%q' "$got")"; FAIL=1; }

# Both sides of a rename select their guidance.
F="$(fixture rename)"; mkdir -p "$F/a" "$F/b"
echo A > "$F/a/REVIEW.md"; echo B > "$F/b/REVIEW.md"; echo code > "$F/a/f.py"
FB="$(commit "$F" base)"; git -C "$F" mv a/f.py b/f.py; FH="$(commit "$F" head)"
got="$(scoped claude "$F" "$FB" "$FH")"
[ "$got" = 'a/REVIEW.md,b/REVIEW.md' ] || { echo "FAIL: rename selected $got"; FAIL=1; }

# A submodule update selects the guidance above it, even when .gitmodules says ignore = all, which hides it from a
# default git diff.
F="$(fixture submodule)"; mkdir -p "$F/billing"; echo r > "$F/billing/REVIEW.md"
printf '[submodule "x"]\n\tpath = billing/x\n\turl = ./x\n\tignore = all\n' > "$F/.gitmodules"
git -C "$F" add -A; git -C "$F" update-index --add --cacheinfo "160000,$(printf '1%.0s' {1..40}),billing/x"
git -C "$F" commit -qm base; FB="$(git -C "$F" rev-parse HEAD)"
# Not commit(): its `git add -A` would drop the gitlink, which has no directory, and make this a deletion.
git -C "$F" update-index --cacheinfo "160000,$(printf '2%.0s' {1..40}),billing/x"; git -C "$F" commit -qm head
FH="$(git -C "$F" rev-parse HEAD)"
[ -z "$(git -C "$F" diff --name-only "$FB" "$FH")" ] || { echo "FAIL: known positive — a default diff already shows the update"; FAIL=1; }
got="$(scoped claude "$F" "$FB" "$FH")"
[ "$got" = 'billing/REVIEW.md' ] || { echo "FAIL: submodule update with ignore = all selected '$got'"; FAIL=1; }
# The pinned diff shows the same update, so a pull request that changes only a submodule is not "nothing to review"
# (#89), whether .gitmodules or repository config asks to ignore it.
ONE="$(printf '1%.0s' {1..40})"; TWO="$(printf '2%.0s' {1..40})"
# The config cases give the fixture a working-tree .gitmodules without `ignore`, which git reads ahead of the commit's,
# so each source alone hides the update.
printf '[submodule "x"]\n\tpath = billing/x\n\turl = ./x\n' > "$S/gitmodules-plain"
for how in gitmodules diff-config submodule-config; do
  case "$how" in
    diff-config) cp "$S/gitmodules-plain" "$F/.gitmodules"; git -C "$F" config diff.ignoreSubmodules all;;
    submodule-config) git -C "$F" config --unset diff.ignoreSubmodules; git -C "$F" config submodule.x.ignore all;;
  esac
  [ -z "$(git -C "$F" diff --name-only "$FB" "$FH")" ] || { echo "FAIL: pinned_diff/$how: known positive failed"; FAIL=1; }
  d="$(pinned_diff "$F" "$FB" "$FH")" || { echo "FAIL: pinned_diff/$how failed"; FAIL=1; }
  { grep -qF 'diff --git a/billing/x b/billing/x' <<<"$d" && grep -qxF -e "-Subproject commit $ONE" <<<"$d" \
    && grep -qxF -e "+Subproject commit $TWO" <<<"$d"; } || { echo "FAIL: pinned_diff/$how hid the submodule update: '$d'"; FAIL=1; }
done
git -C "$F" config --unset submodule.x.ignore; git -C "$F" checkout -q -- .gitmodules

# A file the root REVIEW.md includes applies everywhere, so it is not listed again with a narrower scope.
F="$(fixture included)"; mkdir -p "$F/pkg"
echo '@pkg/REVIEW.md' > "$F/REVIEW.md"; echo P > "$F/pkg/REVIEW.md"; echo 1 > "$F/pkg/x"
FB="$(commit "$F" base)"; echo 2 > "$F/pkg/x"; FH="$(commit "$F" head)"
got="$( ( load_adapter claude; policy_manifest_json "$F" "$FB" "" "$FH" ) | jq -c '[.policy_files, .scoped_policy_files]')"
[ "$got" = '[["REVIEW.md","pkg/REVIEW.md"],[]]' ] || { echo "FAIL: included file also scoped: $got"; FAIL=1; }

# Refusals stop isolation before the tree is touched, and stop the manifest.
# Selection refusals stop the manifest too; a head-content conflict is isolation's alone, and checkout-pr.sh isolates
# before it writes the manifest.
reject() { # reject NAME NEEDLE BASE_SETUP HEAD_SETUP
  local fx b h runner rc err
  # keep is ordinary content; AGENTS.md is policy on every runner, so a removal or restore before the refusal shows.
  fx="$(fixture "rej-$1")"; echo keep > "$fx/keep"; echo base > "$fx/AGENTS.md"
  (cd "$fx" && eval "$3"); b="$(commit "$fx" base)"
  (cd "$fx" && eval "$4"); echo changed > "$fx/keep"; echo head > "$fx/AGENTS.md"; h="$(commit "$fx" head)"
  for runner in claude codex pi; do
    git -C "$fx" checkout -q -f --detach "$h"
    rc=0; err="$("$SRC/isolate-policy.sh" "$runner" "$fx" "$b" "$h" 2>&1 >/dev/null)" || rc=$?
    { [ "$rc" = 1 ] && grep -qF -- "$2" <<<"$err"; } || { echo "FAIL: rej-$1/$runner exit $rc: $err"; FAIL=1; }
    [ "$(cat "$fx/keep")" = changed ] || { echo "FAIL: rej-$1/$runner touched the tree"; FAIL=1; }
    [ "$(cat "$fx/AGENTS.md" 2>/dev/null)" = head ] || { echo "FAIL: rej-$1/$runner isolated policy before refusing"; FAIL=1; }
    case "$1" in head-*) continue;; esac
    rc=0; ( load_adapter "$runner"; policy_manifest_json "$fx" "$b" "" "$h" ) >/dev/null 2>&1 || rc=$?
    [ "$rc" != 0 ] || { echo "FAIL: rej-$1/$runner manifest accepted it"; FAIL=1; }
  done
}
# shellcheck disable=SC2016 # Setup steps are evaluated inside the fixture.
reject count 'more than 8' 'for i in 1 2 3 4 5 6 7 8 9; do mkdir d$i; echo r > d$i/REVIEW.md; echo 0 > d$i/f; done' \
  'for i in 1 2 3 4 5 6 7 8 9; do echo 1 > d$i/f; done'
reject bytes '150000 bytes' 'mkdir d && head -c 150001 /dev/zero | tr "\\0" x > d/REVIEW.md && echo 0 > d/f' 'echo 1 > d/f'
reject link 'not a regular file' 'mkdir d && echo r > real.md && ln -s ../real.md d/REVIEW.md && echo 0 > d/f' 'echo 1 > d/f'
reject head-dir 'would delete head content' 'mkdir d && echo r > d/REVIEW.md' 'rm d/REVIEW.md && mkdir d/REVIEW.md && echo x > d/REVIEW.md/x'
reject head-ancestor 'would delete head content' 'mkdir d && echo r > d/REVIEW.md' 'rm -r d && echo file > d'

# Known negatives: an unselected symlink is not refused, and 8 files at exactly 150,000 bytes pass.
F="$(fixture quiet-link)"; mkdir -p "$F/d" "$F/e"; echo r > "$F/real.md"; ln -s ../real.md "$F/d/REVIEW.md"; echo 0 > "$F/e/f"
FB="$(commit "$F" base)"; echo 1 > "$F/e/f"; FH="$(commit "$F" head)"
git -C "$F" checkout -q -f --detach "$FH"
rc=0; err="$("$SRC/isolate-policy.sh" claude "$F" "$FB" "$FH" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 0 ] || { echo "FAIL: quiet-link: an unselected symlink was refused: $err"; FAIL=1; }
F="$(fixture bounds)"
for i in 1 2 3 4 5 6 7 8; do mkdir "$F/d$i"; echo 0 > "$F/d$i/f"; done
for i in 1 2 3 4 5 6 7; do echo r > "$F/d$i/REVIEW.md"; done
head -c $((150000 - 14)) /dev/zero | tr '\0' x > "$F/d8/REVIEW.md"
FB="$(commit "$F" base)"; for i in 1 2 3 4 5 6 7 8; do echo 1 > "$F/d$i/f"; done; FH="$(commit "$F" head)"
git -C "$F" checkout -q -f --detach "$FH"
rc=0; err="$("$SRC/isolate-policy.sh" claude "$F" "$FB" "$FH" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 0 ] || { echo "FAIL: bounds: 8 files at exactly 150000 bytes refused: $err"; FAIL=1; }
[ "$(scoped claude "$F" "$FB" "$FH" | tr ',' '\n' | wc -l | tr -d ' ')" = 8 ] || { echo "FAIL: bounds: not all 8 selected"; FAIL=1; }

[ "$FAIL" = 0 ] && echo "subdir-review-test: OK"
exit "$FAIL"
