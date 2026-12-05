#!/usr/bin/env bash
# Offline: a failed tree listing stops policy isolation and selection instead of passing for an empty list (#18).
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
FAIL=0
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P)/scripts"
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export TMPDIR="$S/tmp"; mkdir -p "$TMPDIR"                             # private, so leftovers are attributable
REAL_GIT="$(command -v git)"

# A git shim that fails `ls-tree -z` (the NUL listings) when an argument equals FAIL_LSTREE_ARG, and passes everything
# else through, so checked mode lookups on the same path still succeed and only the listing under test fails.
mkdir -p "$S/bin"
cat > "$S/bin/git" <<EOF
#!/usr/bin/env bash
lstree=0; nul=0; hit=0
for a in "\$@"; do
  [ "\$a" = ls-tree ] && lstree=1
  [ "\$a" = -z ] && nul=1
  [ -n "\${FAIL_LSTREE_ARG:-}" ] && [ "\$a" = "\$FAIL_LSTREE_ARG" ] && hit=1
done
if [ "\$lstree" = 1 ] && [ "\$nul" = 1 ] && [ "\$hit" = 1 ]; then echo 'injected ls-tree failure' >&2; exit 128; fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$S/bin/git"

R="$S/repo"; mkdir -p "$R/shared"
git -C "$R" init -q -b main
git -C "$R" config user.email t@example.com; git -C "$R" config user.name t
echo 'base policy' > "$R/shared/CLAUDE.md"
ln -s shared/CLAUDE.md "$R/CLAUDE.md"                                  # policy symlink: its target is listed separately
echo x > "$R/src.txt"
git -C "$R" add -A && git -C "$R" commit -qm base
BASE="$(git -C "$R" rev-parse HEAD)"
git -C "$R" checkout -q -b pr-head
echo 'head-only policy' > "$R/AGENTS.md"
echo y > "$R/src.txt"
git -C "$R" add -A && git -C "$R" commit -qm head
HEAD="$(git -C "$R" rev-parse HEAD)"

expect_fail() { # expect_fail NAME FAIL_LSTREE_ARG CMD...
  local name="$1" arg="$2" rc=0; shift 2
  git -C "$R" checkout -q --force "$HEAD"
  FAIL_LSTREE_ARG="$arg" PATH="$S/bin:$PATH" "$@" > "$S/out" 2> "$S/err" || rc=$?
  if [ "$rc" = 0 ]; then echo "FAIL [$name]: exited 0 despite the injected ls-tree failure"; FAIL=1; fi
  grep -qF 'injected ls-tree failure' "$S/err" || { echo "FAIL [$name]: failed without reaching the injected failure"; FAIL=1; }
}

# The shim must be able to fail: without injection the same commands succeed.
git -C "$R" checkout -q --force "$HEAD"
PATH="$S/bin:$PATH" "$SRC/isolate-policy.sh" claude "$R" "$BASE" "$HEAD" > /dev/null \
  || { echo "FAIL [control]: isolate-policy.sh failed without injection"; FAIL=1; }

# isolate-policy.sh: head policy enumeration (`ls-tree ... HEAD`).
expect_fail head-policy "$HEAD" "$SRC/isolate-policy.sh" claude "$R" "$BASE" "$HEAD"
# policy_index: expansion of a policy symlink's target (`ls-tree ... -- shared/CLAUDE.md`).
expect_fail link-target shared/CLAUDE.md "$SRC/isolate-policy.sh" claude "$R" "$BASE" "$HEAD"

# restored_policy_paths outside policy_selection_json, through each adapter's context paths.
for runner in claude codex; do
  # shellcheck disable=SC2016 # The inner script expands its own positional arguments.
  expect_fail "context-$runner" "$BASE" bash -c '. "$1/lib.sh"; load_adapter "$2"; adapter_context_paths "$3" "$4"' _ \
    "$SRC" "$runner" "$R" "$BASE"
done

# The manifest path: a failed link-target listing inside policy_selection_json, which owns a workspace.
# shellcheck disable=SC2016 # The inner script expands its own positional arguments.
expect_fail manifest-link-target shared/CLAUDE.md bash -c '. "$1/lib.sh"; load_adapter claude; context_paths_json "$2" "$3"' _ \
  "$SRC" "$R" "$BASE"

# No temporary file or directory is left behind by a failure.
leftover="$(find "$TMPDIR" -mindepth 1 -maxdepth 1 -name 'review-pr-*' | head -1)"
[ -z "$leftover" ] || { echo "FAIL [cleanup]: left $leftover"; FAIL=1; }

[ "$FAIL" = 0 ] && echo "listing-failure-test: ok"
exit "$FAIL"
