#!/usr/bin/env bash
# Offline: input validation, adapter selection, and prerequisite errors.
set -euo pipefail
FAIL=0
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P)/scripts"
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export REVIEW_PR_SCRATCH="$S"

expect_exit() { # expect_exit CODE PATTERN -- cmd...
  local code="$1" pat="$2"; shift 2
  local out rc=0
  out="$("$@" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" = "$code" ] || { echo "FAIL: '$*' exit $rc, want $code"; FAIL=1; }
  grep -q -- "$pat" <<<"$out" || { echo "FAIL: '$*' stderr lacks '$pat': $out"; FAIL=1; }
}

# Input errors.
expect_exit 2 'usage' "$SRC/checkout-pr.sh"
expect_exit 2 'usage' "$SRC/checkout-pr.sh" 'owner/repo'
expect_exit 2 'OWNER/REPO' "$SRC/checkout-pr.sh" 'not-a-slug' 12
expect_exit 2 'OWNER/REPO' "$SRC/checkout-pr.sh" 'own er/repo' 12
expect_exit 2 'positive integer' "$SRC/checkout-pr.sh" 'owner/repo' 0
expect_exit 2 'positive integer' "$SRC/checkout-pr.sh" 'owner/repo' 12x
expect_exit 2 'REVIEW_PR_SCRATCH' env -u REVIEW_PR_SCRATCH "$SRC/checkout-pr.sh" 'owner/repo' 12
expect_exit 2 'REVIEW_PR_MAX_POLICY_FILES' env REVIEW_PR_SCRATCH="$S" REVIEW_PR_MAX_POLICY_FILES=bad "$SRC/checkout-pr.sh" 'owner/repo' 12
# Host validation also rejects a URL passed directly to the script.
expect_exit 2 'OWNER/REPO' "$SRC/checkout-pr.sh" 'https://gitlab.com/o/r' 12

# Missing generic prerequisites have distinct errors.
FAKEBIN="$S/bin"; mkdir -p "$FAKEBIN"
for c in git jq bash dirname grep; do ln -s "$(command -v "$c")" "$FAKEBIN/$c"; done
expect_exit 3 'missing required command: gh' env PATH="$FAKEBIN" "$SRC/checkout-pr.sh" 'owner/repo' 12

# The pinned diff needs git 2.41 (RC12); an older git fails before network access.
OLDGIT="$S/oldgit"; mkdir -p "$OLDGIT"
for c in jq bash cmp; do ln -s "$(command -v "$c")" "$OLDGIT/$c"; done
printf '#!/usr/bin/env bash\necho "git version 2.39.5"\n' > "$OLDGIT/git"; chmod +x "$OLDGIT/git"
cat > "$OLDGIT/gh" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" != --version ] || { echo "gh version 2.72.0 (2025-04-29)"; exit 0; }
exit 1
EOF
chmod +x "$OLDGIT/gh"
expect_exit 3 'git 2.41 or newer is required, found 2.39.5' env PATH="$OLDGIT:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
# 2.40 has `check-attr --source` but not the global option, so it is rejected too.
printf '#!/usr/bin/env bash\necho "git version 2.40.4"\n' > "$OLDGIT/git"
expect_exit 3 'git 2.41 or newer is required, found 2.40.4' env PATH="$OLDGIT:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
printf '#!/usr/bin/env bash\necho "git version 2.40.9"\n' > "$OLDGIT/git"
expect_exit 3 'git 2.41 or newer is required, found 2.40.9' env PATH="$OLDGIT:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
printf '#!/usr/bin/env bash\nexit 1\n' > "$OLDGIT/git"
expect_exit 3 "cannot run 'git --version'" env PATH="$OLDGIT:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
printf '#!/usr/bin/env bash\necho "git version 2.41garbage"\n' > "$OLDGIT/git"
expect_exit 3 'cannot parse git version: git version 2.41garbage' env PATH="$OLDGIT:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
# Standard vendor formats pass the git gate and reach authentication.
printf '#!/usr/bin/env bash\necho "git version 2.47.1 (Apple Git-154)"\n' > "$OLDGIT/git"
expect_exit 3 'gh is not authenticated' env PATH="$OLDGIT:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
printf '#!/usr/bin/env bash\necho "git version 2.45.2.windows.1"\n' > "$OLDGIT/git"
expect_exit 3 'gh is not authenticated' env PATH="$OLDGIT:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
# Prerelease components are refused whole; a vendor label that only starts with one is not.
for v in 2.45.2.prebuilt 2.45.2.development; do
  printf '#!/usr/bin/env bash\necho "git version %s"\n' "$v" > "$OLDGIT/git"
  expect_exit 3 'gh is not authenticated' env PATH="$OLDGIT:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
done
for v in 2.45.0.rc1 2.45.0.RC2 2.45.0.preview.1; do
  printf '#!/usr/bin/env bash\necho "git version %s"\n' "$v" > "$OLDGIT/git"
  expect_exit 3 "cannot parse git version: git version $v" env PATH="$OLDGIT:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
done

# gh and jq floors (closingIssuesReferences: gh 2.72.0; utf8bytelength: jq 1.6) fail before network access.
VBIN="$S/vbin"; mkdir -p "$VBIN"
for c in git bash cmp; do ln -s "$(command -v "$c")" "$VBIN/$c"; done
fake() { printf '#!/usr/bin/env bash\necho "%s"\n' "$2" > "$VBIN/$1"; chmod +x "$VBIN/$1"; }
gh_stub() { # gh_stub RC: a gh at the version floor that exits RC for every other call
  cat <<EOF
#!/usr/bin/env bash
[ "\$1" != --version ] || { echo "gh version 2.72.0 (2025-04-29)"; exit 0; }
exit $1
EOF
}
fake jq 'jq-1.5'; fake gh 'gh version 2.72.0 (2025-04-29)'
expect_exit 3 'jq 1.6 or newer is required, found 1.5' env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
fake jq 'jq-1.6rc1'
expect_exit 3 'cannot parse jq version: 1.6rc1' env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
fake jq 'jq-1.6'; fake gh 'gh version 2.71.2 (2025-04-15)'
expect_exit 3 'GitHub CLI 2.72.0 or newer is required, found 2.71.2' env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
fake gh 'gh version DEV'
expect_exit 3 'cannot parse GitHub CLI version: DEV' env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
# Known positive: versions at both floors pass the version gates and reach authentication.
gh_stub 1 > "$VBIN/gh"
expect_exit 3 'gh is not authenticated' env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
fake jq 'jq-1.7.1-apple'
expect_exit 3 'gh is not authenticated' env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
fake jq 'jq-1.5-apple'
expect_exit 3 'jq 1.6 or newer is required, found 1.5-apple' env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
fake jq 'jq-1.6-rc1'
expect_exit 3 'cannot parse jq version: 1.6-rc1' env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
for v in 1.7.1-prebuilt 1.7.1-development 1.7.1-apple.devtools; do
  fake jq "jq-$v"
  expect_exit 3 'gh is not authenticated' env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
done
for v in 1.7.1-beta.2 1.7.1-Preview1 1.7.1-apple-dev; do
  fake jq "jq-$v"
  expect_exit 3 "cannot parse jq version: $v" env PATH="$VBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12
done
# run-child.sh checks jq itself, since it can be invoked without checkout.
fake jq 'jq-1.5'
expect_exit 3 'jq 1.6 or newer is required, found 1.5' env PATH="$VBIN:/usr/bin:/bin" "$SRC/run-child.sh" </dev/null

# Unsupported adapters fail before network access.
expect_exit 3 'unsupported review runner: missing' env REVIEW_PR_RUNNER=missing PATH="$FAKEBIN:/usr/bin:/bin" "$SRC/checkout-pr.sh" 'owner/repo' 12

# Claude prerequisites belong to the Claude adapter and are checked by the wrapper.
printf '#!/usr/bin/env bash\necho "2.1.250 (Claude Code)"\n' > "$FAKEBIN/claude"; chmod +x "$FAKEBIN/claude"
gh_stub 0 > "$FAKEBIN/gh"; chmod +x "$FAKEBIN/gh"
expect_exit 3 'Claude Code 2.1.251 or newer' env PATH="$FAKEBIN:/usr/bin:/bin" "$SRC/review-pr.sh" 'owner/repo' 12

# Malformed version output cannot pass through numeric coercion.
printf '#!/usr/bin/env bash\necho "999.invalid (Claude Code)"\n' > "$FAKEBIN/claude"
expect_exit 3 'cannot parse Claude Code version' env PATH="$FAKEBIN:/usr/bin:/bin" "$SRC/review-pr.sh" 'owner/repo' 12

# A passing version gets past the adapter gate.
printf '#!/usr/bin/env bash\necho "2.1.251 (Claude Code)"\n' > "$FAKEBIN/claude"
rc=0; out="$(env PATH="$FAKEBIN:/usr/bin:/bin" "$SRC/review-pr.sh" 'owner/repo' 12 2>&1 >/dev/null)" || rc=$?
grep -q 'Claude Code 2.1.251 or newer' <<<"$out" && { echo "FAIL: version gate rejected 2.1.251"; FAIL=1; }
# Known positive: the wrapper got past every prerequisite gate to the (stubbed, empty) PR lookup.
grep -q 'gh returned a pull request outside github.com' <<<"$out" || { echo "FAIL: passing versions did not reach the PR lookup: $out"; FAIL=1; }

[ "$FAIL" = 0 ] && echo "validate-test: OK"
exit "$FAIL"
