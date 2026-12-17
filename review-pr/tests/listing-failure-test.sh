#!/usr/bin/env bash
# Offline: a failed tree listing stops policy isolation and selection instead of passing for an empty list (#18).
# shellcheck disable=SC2016 # The shim_sweep bodies are eval-ed by an inner shell, so their expansions are deliberate.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
FAIL=0
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P)/scripts"
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export TMPDIR="$S/tmp"; mkdir -p "$TMPDIR"                             # private, so leftovers are attributable
REAL_GIT="$(command -v git)"

# A git shim that fails `ls-tree -z` (the NUL listings) when an argument equals FAIL_LSTREE_ARG, or an RC17 object-mode
# lookup when an argument equals FAIL_LSTREE_LOOKUP_ARG, and passes everything else through.
mkdir -p "$S/bin"
cat > "$S/bin/git" <<EOF
#!/usr/bin/env bash
lstree=0; nul=0; lookup=0; hit=0; lookup_hit=0
for a in "\$@"; do
  [ "\$a" = ls-tree ] && lstree=1
  [ "\$a" = -z ] && nul=1
  [ "\$a" = '--format=%(objectmode)' ] && lookup=1
  [ -n "\${FAIL_LSTREE_ARG:-}" ] && [ "\$a" = "\$FAIL_LSTREE_ARG" ] && hit=1
  [ -n "\${FAIL_LSTREE_LOOKUP_ARG:-}" ] && [ "\$a" = "\$FAIL_LSTREE_LOOKUP_ARG" ] && lookup_hit=1
done
if [ "\$lstree" = 1 ] && [ "\$nul" = 1 ] && [ "\$hit" = 1 ]; then echo 'injected ls-tree failure' >&2; exit 128; fi
if [ "\$lstree" = 1 ] && [ "\$lookup" = 1 ] && [ "\$lookup_hit" = 1 ]; then echo 'injected ls-tree failure' >&2; exit 128; fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$S/bin/git"

R="$S/repo"; mkdir -p "$R/shared"
git -C "$R" init -q -b main
git -C "$R" config user.email t@example.com; git -C "$R" config user.name t
echo 'base policy' > "$R/shared/CLAUDE.md"
ln -s shared/CLAUDE.md "$R/CLAUDE.md"                                  # policy symlink: its target is listed separately
mkdir -p "$R/docs"
printf '@docs/rules.md\n' > "$R/REVIEW.md"
echo 'base rules' > "$R/docs/rules.md"
echo x > "$R/src.txt"
git -C "$R" add -A && git -C "$R" commit -qm base
BASE="$(git -C "$R" rev-parse HEAD)"
git -C "$R" checkout -q -b pr-head
echo 'head-only policy' > "$R/AGENTS.md"
echo 'head rules' > "$R/docs/rules.md"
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

expect_lookup_fail() { # expect_lookup_fail NAME FAIL_LSTREE_LOOKUP_ARG CMD...
  local name="$1" arg="$2" rc=0 before after; shift 2
  git -C "$R" checkout -q --force "$HEAD"
  before="$(git -C "$R" status --porcelain=v1 --untracked-files=all; git -C "$R" diff --no-ext-diff --binary HEAD --)"
  FAIL_LSTREE_LOOKUP_ARG="$arg" PATH="$S/bin:$PATH" "$@" > "$S/out" 2> "$S/err" || rc=$?
  after="$(git -C "$R" status --porcelain=v1 --untracked-files=all; git -C "$R" diff --no-ext-diff --binary HEAD --)"
  if [ "$rc" = 0 ]; then echo "FAIL [$name]: exited 0 despite the injected ls-tree failure"; FAIL=1; fi
  grep -qF 'injected ls-tree failure' "$S/err" || { echo "FAIL [$name]: failed without reaching the injected failure"; FAIL=1; }
  [ "$before" = "$after" ] || { echo "FAIL [$name]: checkout changed despite the refusal"; FAIL=1; }
}

# The shim must be able to fail: without injection the same commands succeed.
git -C "$R" checkout -q --force "$HEAD"
PATH="$S/bin:$PATH" "$SRC/isolate-policy.sh" claude "$R" "$BASE" "$HEAD" > /dev/null \
  || { echo "FAIL [control]: isolate-policy.sh failed without injection"; FAIL=1; }

# isolate-policy.sh: head policy enumeration (`ls-tree ... HEAD`).
expect_fail head-policy "$HEAD" "$SRC/isolate-policy.sh" claude "$R" "$BASE" "$HEAD"
# policy_index: expansion of a policy symlink's target (`ls-tree ... -- shared/CLAUDE.md`).
expect_fail link-target shared/CLAUDE.md "$SRC/isolate-policy.sh" claude "$R" "$BASE" "$HEAD"
# RC17 head-displacement checks: both the include itself and an ancestor must fail closed before changing the checkout.
expect_lookup_fail include-destination docs/rules.md "$SRC/isolate-policy.sh" claude "$R" "$BASE" "$HEAD"
expect_lookup_fail include-ancestor docs "$SRC/isolate-policy.sh" claude "$R" "$BASE" "$HEAD"

# restored_policy_paths outside policy_selection_json, through each adapter's context paths.
for runner in claude codex pi; do
  # shellcheck disable=SC2016 # The inner script expands its own positional arguments.
  expect_fail "context-$runner" "$BASE" bash -c '. "$1/lib.sh"; load_adapter "$2"; adapter_context_paths "$3" "$4"' _ \
    "$SRC" "$runner" "$R" "$BASE"
done

# The manifest path: a failed link-target listing inside policy_selection_json, which owns a workspace.
# shellcheck disable=SC2016 # The inner script expands its own positional arguments.
expect_fail manifest-link-target shared/CLAUDE.md bash -c '. "$1/lib.sh"; load_adapter claude; context_paths_json "$2" "$3"' _ \
  "$SRC" "$R" "$BASE"

# A failed record write inside a captured producer (#29). The producers run under `||`, where errexit is off, so
# an unchecked printf that fails while later writes succeed would pass for a complete list. The shim is a bash
# function overriding printf: it counts the NUL-record writes (formats containing \0) in a file shared across
# subshells and fails exactly the FAIL_AT-th one, so every later write still succeeds.
cat > "$S/shim.sh" <<'SHIM'
shim_on() { : > "$COUNTER"; SHIM_ON=1; }
printf() {
  if [ -n "${SHIM_ON:-}" ] && [[ "${1:-}" == *'\0'* ]]; then
    echo x >> "$COUNTER"
    [ "$(( $(wc -l < "$COUNTER") ))" != "${FAIL_AT:-0}" ] || return 1
  fi
  builtin printf "$@"
}
SHIM
export R BASE HEAD SRC S COUNTER="$S/counter"
# shim_sweep NAME RUNNER BODY: BODY (bash) runs with the shim armed by shim_on. First without a failure, to count the
# record writes K (a control: K must be positive and the run must succeed), then once per write with that write failing.
shim_sweep() {
  local name="$1" runner="$2" body="$3" k n rc=0
  SHIM_BODY="$body" FAIL_AT=0 bash -c '. "$S/shim.sh"; . "$SRC/lib.sh"; load_adapter "$1"; eval "$SHIM_BODY"' _ "$runner" \
    > "$S/out" 2> "$S/err" || rc=$?
  k="$(( $(wc -l < "$COUNTER") ))"
  if [ "$rc" != 0 ] || [ "$k" -lt 1 ]; then echo "FAIL [$name]: control run rc=$rc with $k record writes: $(cat "$S/err")"; FAIL=1; return; fi
  for n in $(seq 1 "$k"); do
    rc=0
    SHIM_BODY="$body" FAIL_AT="$n" bash -c '. "$S/shim.sh"; . "$SRC/lib.sh"; load_adapter "$1"; eval "$SHIM_BODY"' _ "$runner" \
      > "$S/out" 2> "$S/err" || rc=$?
    if [ "$rc" = 0 ]; then echo "FAIL [$name]: exited 0 although record write $n of $k failed"; FAIL=1; fi
    # No partial listing is accepted: the marker is printed only after the capture returned a file.
    if grep -q '^ACCEPTED' "$S/out"; then echo "FAIL [$name]: accepted a listing after write $n of $k failed"; FAIL=1; fi
  done
}
shim_sweep policy_paths claude 'shim_on; f="$(nul_capture policy_paths "$R" "$HEAD")" || exit 1; rm -f "$f"; echo ACCEPTED'
shim_sweep policy_paths-codex codex 'shim_on; f="$(nul_capture policy_paths "$R" "$HEAD")" || exit 1; rm -f "$f"; echo ACCEPTED'
shim_sweep policy_index claude 'shim_on; f="$(nul_capture policy_index "$R" "$BASE" "$S/links")" || exit 1; rm -f "$f"; echo ACCEPTED'
# The LINKS_FILE writes happen inside policy_index, whose caller in policy_selection_json is a checked context.
shim_sweep policy_index-links claude 'shim_on; ( policy_index "$R" "$BASE" "$S/links" ) > "$S/records" || exit 1; rm -f "$f"; echo ACCEPTED'
# restored_policy_paths, branch without a prebuilt index.
shim_sweep restored-noindex claude 'shim_on; f="$(nul_capture restored_policy_paths "$R" "$BASE")" || exit 1; rm -f "$f"; echo ACCEPTED'
# restored_policy_paths, branch reading the index policy_selection_json already built.
shim_sweep restored-index claude '( policy_index "$R" "$BASE" "$S/links" ) > "$S/records" || exit 1
  _REVIEW_PR_INDEX_FILE="$S/records" _REVIEW_PR_INDEX_DIR="$R" _REVIEW_PR_INDEX_TREE="$BASE"
  shim_on; f="$(nul_capture restored_policy_paths "$R" "$BASE")" || exit 1; rm -f "$f"; echo ACCEPTED'
# adapter_context_paths and the whole manifest selection, for each adapter.
for runner in claude codex pi; do
  shim_sweep "context-$runner" "$runner" 'shim_on; context_paths_json "$R" "$HEAD" > "$S/ctx" || exit 1; rm -f "$f"; echo ACCEPTED'
  shim_sweep "adapter-$runner" "$runner" 'shim_on; f="$(nul_capture adapter_context_paths "$R" "$HEAD")" || exit 1; rm -f "$f"; echo ACCEPTED'
done
# The LINKS_FILE truncation itself (`: > FILE`) failing: an unwritable path, inside a checked context.
rc=0
bash -c '. "$1/lib.sh"; load_adapter claude; ( policy_index "$2" "$3" "$4/missing-dir/links" ) > "$4/records" || exit 1; echo ACCEPTED' _ \
  "$SRC" "$R" "$BASE" "$S" > "$S/out" 2> "$S/err" || rc=$?
{ [ "$rc" != 0 ] && ! grep -q '^ACCEPTED' "$S/out"; } || { echo "FAIL [links-truncate]: unwritable LINKS_FILE accepted (rc=$rc)"; FAIL=1; }

# No temporary file or directory is left behind by a failure.
leftover="$(find "$TMPDIR" -mindepth 1 -maxdepth 1 -name 'review-pr-*' | head -1)"
[ -z "$leftover" ] || { echo "FAIL [cleanup]: left $leftover"; FAIL=1; }

[ "$FAIL" = 0 ] && echo "listing-failure-test: ok"
exit "$FAIL"
