#!/usr/bin/env bash
# Offline: normalized runner lifecycle, Claude adapter flags, watchdog, and cleanup.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
FAIL=0
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P)/scripts"
export REVIEW_PR_SCRATCH
REVIEW_PR_SCRATCH="$(mktemp -d)"
trap 'rm -rf "$REVIEW_PR_SCRATCH"' EXIT
FAKEBIN="$REVIEW_PR_SCRATCH/bin"
mkdir -p "$FAKEBIN"
for c in jq git bash; do
  picked=""
  while IFS= read -r p; do
    if PATH="" "$p" --version >/dev/null 2>&1; then picked="$p"; break; fi
  done < <(type -a -p "$c")
  ln -sf "${picked:-$(command -v "$c")}" "$FAKEBIN/$c"
done
export PATH="$FAKEBIN:/usr/bin:/bin"

mkjob() {
  local job
  job="$(mktemp -d "$REVIEW_PR_SCRATCH/review-pr.XXXXXX")"
  : > "$job/.review-pr"
  mkdir -p "$job/repo"
  git -C "$job/repo" init -q
  echo '{"number":12}' > "$job/pr.json"
  echo 'diff data' > "$job/pr.diff"
  echo '{"version":3,"policy_files":[],"skills":[],"scoped_policy_files":[]}' > "$job/policy-manifest.json"
  jq -n --arg d "$job" '{dir:$d, runner:"claude", base_sha:"b", head_sha:"h", merge_base_sha:"m", head_repo:"o/r", policy_changes:[".claude/x"],
    pr_state:"OPEN", pr_is_draft:false, pr_merged_at:null, pr_author:"octocat", pr_author_is_bot:false, pr_base_ref:"main", pr_base_is_default:true,
    diff_path:($d+"/pr.diff"), meta_path:($d+"/pr.json"), policy_manifest_path:($d+"/policy-manifest.json")}'
}
STATUS_FIELDS='.pr_state == "OPEN" and .pr_is_draft == false and .pr_merged_at == null and .pr_author == "octocat" and .pr_author_is_bot == false and .merge_base_sha == "m" and .pr_base_ref == "main" and .pr_base_is_default == true'

cat > "$FAKEBIN/claude" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo "2.1.251 (Claude Code)"; exit 0; fi
printf '%s\n' "$@" > "$FAKE_ARGV"
pwd -P > "$FAKE_CWD"
[ -t 0 ] && echo "stdin is a tty" >&2
if [ -n "${FAKE_SLEEP:-}" ]; then sleep "$FAKE_SLEEP" & echo $! > "$FAKE_GRANDCHILD"; wait; exit 0; fi
# A descendant that ignores TERM, as a runner's tool subprocess can.
if [ -n "${FAKE_TERM_IGNORER:-}" ]; then ( trap '' TERM; exec sleep 60 ) & echo $! > "$FAKE_GRANDCHILD"; sleep 20; exit 0; fi
# A runner held open until the test releases it, so the test decides when the child exits.
if [ -n "${FAKE_GATE:-}" ]; then
  while [ ! -e "$FAKE_GATE" ]; do sleep 0.05; done
  printf '{"type":"result","is_error":false,"result":"REVIEW TEXT","total_cost_usd":1.5,"duration_ms":60000,"permission_denials":[]}\n'
  # With FAKE_GATE_LINGER, a descendant keeps the process group alive after the leader exits, ignoring the reap TERM.
  if [ -n "${FAKE_GATE_LINGER:-}" ]; then ( trap "" TERM; exec sleep 60 ) >/dev/null 2>&1 & echo $! > "$FAKE_GRANDCHILD"; fi
  exit 0
fi
# A runner that traps the watchdog's TERM, still prints its report, and exits 0.
if [ -n "${FAKE_TERM_GRACEFUL:-}" ]; then
  graceful_term() { printf '{"type":"result","is_error":false,"result":"REVIEW TEXT","total_cost_usd":1.5,"duration_ms":60000,"permission_denials":[]}\n'; exit 0; }
  trap graceful_term TERM
  sleep 60 & echo $! > "$FAKE_GRANDCHILD"; wait; exit 0
fi
# A background process left behind by a runner that otherwise exits cleanly.
if [ -n "${FAKE_LINGER:-}" ]; then sleep 60 & echo $! > "$FAKE_GRANDCHILD"; fi
# Output larger than one argument's limit (128 KiB on Linux, 1 MiB in all on macOS).
if [ -n "${FAKE_BIG_STDERR:-}" ]; then head -c 3000000 /dev/zero | tr '\0' x >&2; printf '\n' >&2; exit 1; fi
if [ -n "${FAKE_BIG_RESULT:-}" ]; then
  head -c 2000000 /dev/zero | tr '\0' x | jq -Rs '{type:"result",is_error:false,result:.,total_cost_usd:0,duration_ms:1,permission_denials:[]}'
  exit 0
fi
echo "diag line" >&2
[ -n "${FAKE_EMPTY:-}" ] && exit 0
# The state a watchdog kill leaves when it wins the race with the child's output redirection.
if [ -n "${FAKE_NO_OUTPUT_FILE:-}" ]; then rm -f ../runner-output.tmp; exit 0; fi
if [ -n "${FAKE_NATIVE:-}" ]; then printf '%s\n' "$FAKE_NATIVE"; exit "${FAKE_EXIT:-0}"; fi
if [ -n "${FAKE_RESULT:-}" ]; then
  jq -n --arg r "$(printf "$FAKE_RESULT")" '{type:"result",is_error:false,result:$r,total_cost_usd:1.5,duration_ms:60000,permission_denials:[]}'
else
  printf '{"type":"result","is_error":false,"result":"REVIEW TEXT","total_cost_usd":1.5,"duration_ms":60000,"permission_denials":[]}\n'
fi
exit "${FAKE_EXIT:-0}"
EOF
chmod +x "$FAKEBIN/claude"

export FAKE_ARGV="$REVIEW_PR_SCRATCH/argv" FAKE_CWD="$REVIEW_PR_SCRATCH/cwd" FAKE_GRANDCHILD="$REVIEW_PR_SCRATCH/grandchild"

# Happy path validates the adapter command, normalization, and embedded diagnostics.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
expected_cwd="$(cd "$dir/repo" && pwd -P)"
out="$(printf '%s' "$J" | "$SRC/run-child.sh" high)"
argv="$(cat "$FAKE_ARGV")"
prompt="$(awk '/^-p$/{p=1;next} /^--output-format$/{exit} p' "$FAKE_ARGV")"
for h in '## Summary' '## Changes' '## Critical' '## Important' '## Suggestions' '## Not reviewed'; do
  grep -qF -- "$h" <<<"$prompt" || { echo "FAIL: prompt lacks heading $h"; FAIL=1; }
done
grep -qF -- '## Strengths' <<<"$prompt" && { echo "FAIL: prompt still names the removed Strengths heading"; FAIL=1; }
grep -qF -- '../policy-manifest.json' <<<"$prompt" || { echo "FAIL: prompt does not require the policy manifest"; FAIL=1; }
grep -qF -- '../pr.diff' <<<"$prompt" || { echo "FAIL: prompt does not require the pinned diff file"; FAIL=1; }
# shellcheck disable=SC2016 # The backquotes are literal lens text.
grep -qF -- 'Read the absolute path to `../policy-changes.json`' <<<"$prompt" || { echo "FAIL: prompt does not have the child read the policy-change list (#46)"; FAIL=1; }
grep -q 'git diff' <<<"$prompt" && { echo "FAIL: prompt still asks the child to run git diff"; FAIL=1; }
grep -q '{{' <<<"$prompt" && { echo "FAIL: prompt contains an unsubstituted placeholder"; FAIL=1; }
for f in --output-format json --no-session-persistence --permission-mode dontAsk --restricted --strict-mcp-config \
         --max-budget-usd 5 --max-turns 60 --effort high --tools --add-dir \
         Read Grep Glob "$dir"; do
  grep -qxF -- "$f" <<<"$argv" || { echo "FAIL: adapter argv lacks '$f'"; FAIL=1; }
done
for forbidden in Bash Agent Edit Write WebFetch WebSearch 'Bash(git diff:*)' 'Bash(git log:*)' 'Bash(git show:*)'; do
  grep -qxF -- "$forbidden" <<<"$argv" && { echo "FAIL: write-capable shell pattern remains: $forbidden"; FAIL=1; }
done
[ "$(cat "$FAKE_CWD")" = "$expected_cwd" ] || { echo "FAIL: child cwd is not the clone"; FAIL=1; }
[ "$(jq -r .review.engine <<<"$out")" = claude ] || { echo "FAIL: normalized engine missing: $out"; FAIL=1; }
[ "$(jq -r .review.result <<<"$out")" = 'REVIEW TEXT' ] || { echo "FAIL: normalized result missing: $out"; FAIL=1; }
[ "$(jq -r .review.cost_usd <<<"$out")" = 1.5 ] || { echo "FAIL: normalized cost missing: $out"; FAIL=1; }
[ "$(jq -r .schema_valid <<<"$out")" = false ] || { echo "FAIL: malformed review should fail schema validation"; FAIL=1; }
grep -q 'diag line' <<<"$(jq -r .stderr_tail <<<"$out")" || { echo "FAIL: stderr tail not embedded"; FAIL=1; }
jq -e "$STATUS_FIELDS" <<<"$out" >/dev/null || { echo "FAIL: checkout status fields not relayed: $out"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: job directory survived normal cleanup"; FAIL=1; }

# Omitted level does not add an effort flag.
J="$(mkjob)"
out="$(printf '%s' "$J" | "$SRC/run-child.sh")"
grep -qx -- '--effort' "$FAKE_ARGV" && { echo "FAIL: --effort passed without a level"; FAIL=1; }

# Only the exact keep value preserves native artifacts.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | REVIEW_PR_KEEP=0 "$SRC/run-child.sh")"
[ "$(jq -r .kept <<<"$out")" = false ] || { echo "FAIL: REVIEW_PR_KEEP=0 reported kept"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: REVIEW_PR_KEEP=0 preserved the job"; FAIL=1; }
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | REVIEW_PR_KEEP=1 "$SRC/run-child.sh")"
[ "$(jq -r .kept <<<"$out")" = true ] || { echo "FAIL: REVIEW_PR_KEEP=1 did not report kept"; FAIL=1; }
[ -s "$dir/result.json" ] || { echo "FAIL: normalized result was not kept"; FAIL=1; }
grep -q 'diag line' "$dir/runner.stderr" || { echo "FAIL: native stderr was not kept"; FAIL=1; }
grep -q 'stdin is a tty' "$dir/runner.stderr" && { echo "FAIL: runner stdin was a tty"; FAIL=1; }

# Nonzero runner exits map to an error result without leaking the job directory.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | FAKE_EXIT=7 "$SRC/run-child.sh")"
[ "$(jq -r .exit <<<"$out")" = 7 ] || { echo "FAIL: runner exit 7 not reported"; FAIL=1; }
[ "$(jq -r .review.status <<<"$out")" = error ] || { echo "FAIL: runner exit 7 not normalized as error"; FAIL=1; }
jq -e "$STATUS_FIELDS" <<<"$out" >/dev/null || { echo "FAIL: status fields lost on a failed runner: $out"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: failed runner job was not removed"; FAIL=1; }

# A checkout object without status fields yields nulls, not a missing or failed envelope.
J="$(mkjob | jq -c 'del(.pr_state, .pr_is_draft, .pr_merged_at, .pr_author, .pr_author_is_bot, .merge_base_sha, .pr_base_ref, .pr_base_is_default)')"
out="$(printf '%s' "$J" | "$SRC/run-child.sh")"
jq -e '.exit == 0 and has("pr_state") and .pr_state == null and .pr_is_draft == null and .pr_merged_at == null and .pr_author == null and .pr_author_is_bot == null and .merge_base_sha == null and .pr_base_ref == null and .pr_base_is_default == null' <<<"$out" >/dev/null \
  || { echo "FAIL: absent status fields are not relayed as null: $out"; FAIL=1; }

# The watchdog terminates the runner process group.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
start="$(date +%s)"
out="$(printf '%s' "$J" | FAKE_SLEEP=20 REVIEW_PR_TIMEOUT=2 "$SRC/run-child.sh")"
elapsed=$(( $(date +%s) - start ))
[ "$elapsed" -lt 15 ] || { echo "FAIL: watchdog took ${elapsed}s"; FAIL=1; }
[ "$(jq -r .exit <<<"$out")" -gt 128 ] || { echo "FAIL: watchdog exit is not signal-derived"; FAIL=1; }
gc="$(cat "$FAKE_GRANDCHILD")"
if kill -0 "$gc" 2>/dev/null; then echo "FAIL: grandchild $gc survived"; FAIL=1; kill "$gc" 2>/dev/null || true; fi
# timeout is named: the relay reads stderr_tail, so the timeout and its setting must appear there.
grep -qF 'runner timed out after 2s (REVIEW_PR_TIMEOUT)' < <(jq -r .stderr_tail <<<"$out") \
  || { echo "FAIL: timeout is named: stderr_tail does not name the timeout: $out"; FAIL=1; }
if grep -qF 'did not match the normalized adapter contract' < <(jq -r .stderr_tail <<<"$out"); then
  echo "FAIL: timeout is named: a timeout is reported as a contract mismatch: $out"; FAIL=1
fi

# A runner that handles TERM and exits 0 still timed out: the envelope exit is nonzero, so the relay's state 1
# ("did not complete") matches, and stderr_tail still names the timeout.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | FAKE_TERM_GRACEFUL=1 REVIEW_PR_TIMEOUT=2 "$SRC/run-child.sh")"
[ "$(jq -r .exit <<<"$out")" = 124 ] || { echo "FAIL: graceful TERM timeout reported exit $(jq -r .exit <<<"$out"): $out"; FAIL=1; }
[ "$(jq -r .review.status <<<"$out")" = error ] || { echo "FAIL: graceful TERM timeout review not an error: $out"; FAIL=1; }
grep -qF 'runner timed out after 2s (REVIEW_PR_TIMEOUT)' < <(jq -r .stderr_tail <<<"$out") \
  || { echo "FAIL: graceful TERM timeout is named: stderr_tail does not name the timeout: $out"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: graceful TERM timeout leaked the job"; FAIL=1; }

# A child that exits between the watchdog's liveness probe and its TERM was not timed out: the TERM finds no
# process, so the review stands. The hook (REVIEW_PR_TEST_PROBE_HOOK) runs in the watchdog right after the
# probe; it releases the fake runner and waits for it to be gone, forcing that exact interleaving.
cat > "$REVIEW_PR_SCRATCH/probe-hook.sh" <<'HOOK'
#!/usr/bin/env bash
: > "$FAKE_GATE"
for _ in $(seq 200); do kill -0 "$1" 2>/dev/null || exit 0; sleep 0.05; done
HOOK
chmod +x "$REVIEW_PR_SCRATCH/probe-hook.sh"
# A descendant left in the group (FAKE_GATE_LINGER) must not make the group signal count as a timeout of the leader.
for linger in "" 1; do
  rm -f "$REVIEW_PR_SCRATCH/gate" "$FAKE_GRANDCHILD"
  J="$(mkjob)"
  out="$(printf '%s' "$J" | FAKE_GATE="$REVIEW_PR_SCRATCH/gate" FAKE_GATE_LINGER="$linger" REVIEW_PR_TEST_PROBE_HOOK="$REVIEW_PR_SCRATCH/probe-hook.sh" REVIEW_PR_TIMEOUT=0 "$SRC/run-child.sh" 2>/dev/null)" || true
  [ "$(jq -r .exit <<<"$out")" = 0 ] || { echo "FAIL: exit between probe and TERM (linger=$linger) forced exit $(jq -r .exit <<<"$out"): $out"; FAIL=1; }
  [ "$(jq -r '.review.status + "|" + .review.result' <<<"$out")" = "completed|REVIEW TEXT" ] \
    || { echo "FAIL: exit between probe and TERM (linger=$linger) discarded the review: $out"; FAIL=1; }
  tail_text="$(jq -r .stderr_tail <<<"$out")"
  if grep -qF 'timed out' <<<"$tail_text"; then
    echo "FAIL: exit between probe and TERM (linger=$linger) reported a timeout: $out"; FAIL=1
  fi
  gc="$(cat "$FAKE_GRANDCHILD" 2>/dev/null || true)"
  if [ -n "$gc" ] && kill -0 "$gc" 2>/dev/null; then echo "FAIL: lingering descendant survived (linger=$linger)"; kill "$gc"; FAIL=1; fi
done

# TERM-ignoring descendant is reaped: a timeout ends with KILL to the whole group, not only TERM to its leader.
J="$(mkjob)"
rm -f "$FAKE_GRANDCHILD"
out="$(printf '%s' "$J" | FAKE_TERM_IGNORER=1 REVIEW_PR_TIMEOUT=2 "$SRC/run-child.sh" 2>/dev/null)" || true
gc="$(cat "$FAKE_GRANDCHILD" 2>/dev/null || true)"
[ -n "$gc" ] || { echo "FAIL: TERM-ignoring descendant is reaped: the fake runner never started it"; FAIL=1; }
if [ -n "$gc" ] && kill -0 "$gc" 2>/dev/null; then
  echo "FAIL: TERM-ignoring descendant is reaped: $gc outlived run-child.sh"; FAIL=1; kill -KILL "$gc" 2>/dev/null || true
fi

# A signal after the runner spawns but before CHILD_PID is assigned is held until both background PIDs are
# recorded. The launch hook forces that handoff, then signals only run-child.sh; the whole runner group must be
# reaped before the interrupted envelope is emitted.
cat > "$REVIEW_PR_SCRATCH/launch-hook.sh" <<'HOOK'
#!/usr/bin/env bash
for _ in $(seq 200); do [ -s "$FAKE_GRANDCHILD" ] && break; sleep 0.05; done
printf '%s\n' "$2" > "$FAKE_RUNNER_PID"
kill -TERM "$1"
HOOK
chmod +x "$REVIEW_PR_SCRATCH/launch-hook.sh"
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
rm -f "$FAKE_GRANDCHILD" "$REVIEW_PR_SCRATCH/runner.pid"
printf '%s' "$J" | FAKE_SLEEP=60 FAKE_RUNNER_PID="$REVIEW_PR_SCRATCH/runner.pid" \
  REVIEW_PR_TEST_LAUNCH_HOOK="$REVIEW_PR_SCRATCH/launch-hook.sh" "$SRC/run-child.sh" \
  > "$REVIEW_PR_SCRATCH/launch.out" 2>/dev/null &
rc_pid=$!
wait "$rc_pid" 2>/dev/null || true
runner_pid="$(cat "$REVIEW_PR_SCRATCH/runner.pid" 2>/dev/null || true)"
[ -n "$runner_pid" ] || { echo "FAIL: launch handoff: the fake runner never started"; FAIL=1; }
if [ -n "$runner_pid" ] && kill -0 -- "-$runner_pid" 2>/dev/null; then
  echo "FAIL: launch handoff: runner group $runner_pid outlived run-child.sh"; FAIL=1
  kill -KILL -- "-$runner_pid" 2>/dev/null || true
fi
jq -e '.exit == 130' "$REVIEW_PR_SCRATCH/launch.out" >/dev/null 2>&1 \
  || { echo "FAIL: launch handoff: no interrupted envelope: $(cat "$REVIEW_PR_SCRATCH/launch.out")"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: launch handoff leaked the job"; FAIL=1; }

# A second signal during the reap must not end the script before the group is killed and the envelope emitted.
J="$(mkjob)"
rm -f "$FAKE_GRANDCHILD"
printf '%s' "$J" | FAKE_TERM_IGNORER=1 REVIEW_PR_TIMEOUT=60 "$SRC/run-child.sh" > "$REVIEW_PR_SCRATCH/twice.out" 2>/dev/null &
rc_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$FAKE_GRANDCHILD" ] && break; sleep 1; done
kill -TERM "$rc_pid" 2>/dev/null || true
sleep 2
kill -TERM "$rc_pid" 2>/dev/null || true
wait "$rc_pid" 2>/dev/null || true
gc="$(cat "$FAKE_GRANDCHILD" 2>/dev/null || true)"
[ -n "$gc" ] || { echo "FAIL: second signal: the fake runner never started its descendant"; FAIL=1; }
if [ -n "$gc" ] && kill -0 "$gc" 2>/dev/null; then
  echo "FAIL: second signal: descendant $gc outlived run-child.sh"; FAIL=1; kill -KILL "$gc" 2>/dev/null || true
fi
jq -e '.exit == 130' "$REVIEW_PR_SCRATCH/twice.out" >/dev/null 2>&1 \
  || { echo "FAIL: second signal: no interrupted envelope: $(cat "$REVIEW_PR_SCRATCH/twice.out")"; FAIL=1; }

# A child killed before its output file exists still yields an error envelope and cleanup, not a set -e abort.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
rc=0; out="$(printf '%s' "$J" | FAKE_NO_OUTPUT_FILE=1 "$SRC/run-child.sh" 2>/dev/null)" || rc=$?
if [ "$rc" != 0 ] || ! jq -e '.review == null and .schema_valid == false and .schema_errors == ["no result"]' >/dev/null 2>&1 <<<"$out"; then
  echo "FAIL: missing output file gave no missing-result envelope (exit $rc): $out"; FAIL=1
fi
[ ! -e "$dir" ] || { echo "FAIL: missing output file leaked the job"; FAIL=1; }

# A watchdog that exits before the parent reaches kill must not suppress cleanup or output under set -e.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | REVIEW_PR_TIMEOUT=0 "$SRC/run-child.sh")"
jq -e . >/dev/null 2>&1 <<<"$out" || { echo "FAIL: TIMEOUT=0 produced invalid JSON: $out"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: TIMEOUT=0 leaked the job"; FAIL=1; }

# long stderr line: the envelope is built from files, so runner output never rides an argument.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | FAKE_BIG_STDERR=1 "$SRC/run-child.sh" 2>"$REVIEW_PR_SCRATCH/big-stderr.stderr")" || true
jq -e '.exit == 1 and (.stderr_tail | utf8bytelength <= 16384)' <<<"${out:-null}" >/dev/null 2>&1 \
  || { echo "FAIL: long stderr line gave no bounded envelope: $(tail -c 300 "$REVIEW_PR_SCRATCH/big-stderr.stderr")"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: long stderr line leaked the job"; FAIL=1; }

# large review: a review past one argument's limit arrives intact.
J="$(mkjob)"
out="$(printf '%s' "$J" | FAKE_BIG_RESULT=1 "$SRC/run-child.sh" 2>"$REVIEW_PR_SCRATCH/big-result.stderr")" || true
jq -e '.review.result | length == 2000000' <<<"${out:-null}" >/dev/null 2>&1 \
  || { echo "FAIL: large review did not arrive intact: $(tail -c 300 "$REVIEW_PR_SCRATCH/big-result.stderr")"; FAIL=1; }

# Cleanup refuses an unmarked directory.
bad="$(mktemp -d "$REVIEW_PR_SCRATCH/review-pr.XXXXXX")"
mkdir -p "$bad/repo"
git -C "$bad/repo" init -q
J="$(jq -n --arg d "$bad" '{dir:$d,runner:"claude",base_sha:"b",head_sha:"h",policy_changes:[]}')"
rc=0
err="$(printf '%s' "$J" | "$SRC/run-child.sh" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 1 ] || { echo "FAIL: unmarked directory exit $rc"; FAIL=1; }
[ -d "$bad" ] || { echo "FAIL: unmarked directory was deleted"; FAIL=1; }
grep -qF 'no .review-pr marker' <<<"$err" || { echo "FAIL: guard reason missing"; FAIL=1; }

# Invalid inputs still emit a cleanup envelope after ownership is established.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | REVIEW_PR_TIMEOUT=abc "$SRC/run-child.sh" 2>"$REVIEW_PR_SCRATCH/bad.stderr")" || true
[ "$(jq -r .exit <<<"$out")" = 2 ] || { echo "FAIL: invalid timeout envelope missing"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: invalid timeout leaked the job"; FAIL=1; }
grep -qF 'REVIEW_PR_TIMEOUT' "$REVIEW_PR_SCRATCH/bad.stderr" \
  || { echo "FAIL: invalid timeout diagnostic missing"; FAIL=1; }
# The relay shows stderr_tail, not this script's stderr, once an envelope exists.
grep -qF 'REVIEW_PR_TIMEOUT must be' < <(jq -r .stderr_tail <<<"$out") \
  || { echo "FAIL: invalid timeout diagnostic missing from stderr_tail: $out"; FAIL=1; }
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | "$SRC/run-child.sh" bogus 2>"$REVIEW_PR_SCRATCH/bad-level.stderr")" || true
[ "$(jq -r .exit <<<"$out")" = 2 ] || { echo "FAIL: invalid level envelope missing"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: invalid level leaked the job"; FAIL=1; }
grep -qF 'LEVEL must be one of' "$REVIEW_PR_SCRATCH/bad-level.stderr" \
  || { echo "FAIL: invalid level diagnostic missing"; FAIL=1; }
grep -qF 'LEVEL must be one of' < <(jq -r .stderr_tail <<<"$out") \
  || { echo "FAIL: invalid level diagnostic missing from stderr_tail: $out"; FAIL=1; }

# An absent pr.json and pr-N branch reaches the explicit error instead of aborting in the grep pipeline.
job="$(mktemp -d "$REVIEW_PR_SCRATCH/review-pr.XXXXXX")"
: > "$job/.review-pr"
mkdir -p "$job/repo"
git -C "$job/repo" init -q
J="$(jq -n --arg d "$job" '{dir:$d,runner:"claude",base_sha:"b",head_sha:"h",policy_changes:[]}')"
rc=0
out="$(printf '%s' "$J" | "$SRC/run-child.sh" 2>"$REVIEW_PR_SCRATCH/no-pr.stderr")" || rc=$?
err="$(cat "$REVIEW_PR_SCRATCH/no-pr.stderr")"
[ "$rc" = 1 ] || { echo "FAIL: missing PR number exit $rc"; FAIL=1; }
# A failure before the runner starts reports this script's own status, not a usage error (#47).
jq -e '.exit == 1' <<<"${out:-null}" >/dev/null 2>&1 || { echo "FAIL: missing PR number envelope exit is not 1: $out"; FAIL=1; }
[ ! -e "$job" ] || { echo "FAIL: missing PR number leaked the job"; FAIL=1; }
grep -qF 'cannot determine PR number' <<<"$err" \
  || { echo "FAIL: missing PR number diagnostic absent: $err"; FAIL=1; }

# pgrep and pkill are prerequisites: without them the runner is not launched, and the envelope reports 3 (#48).
for missing in pgrep pkill; do
  NOBIN="$REVIEW_PR_SCRATCH/no-$missing"; mkdir -p "$NOBIN"
  for d in "$FAKEBIN" /usr/bin /bin; do
    for f in "$d"/*; do
      b="${f##*/}"; [ "$b" = "$missing" ] || [ -e "$NOBIN/$b" ] || [ -L "$NOBIN/$b" ] || ln -s "$f" "$NOBIN/$b"
    done
  done
  J="$(mkjob)"
  dir="$(jq -r .dir <<<"$J")"
  rc=0
  out="$(printf '%s' "$J" | PATH="$NOBIN" FAKE_ARGV="$REVIEW_PR_SCRATCH/no-$missing.argv" "$SRC/run-child.sh" 2>/dev/null)" || rc=$?
  [ "$rc" = 3 ] || { echo "FAIL: missing $missing exit $rc"; FAIL=1; }
  jq -e --arg m "$missing" '.exit == 3 and (.stderr_tail | contains("missing required command: " + $m))' <<<"${out:-null}" >/dev/null 2>&1 \
    || { echo "FAIL: missing $missing envelope: $out"; FAIL=1; }
  [ ! -e "$REVIEW_PR_SCRATCH/no-$missing.argv" ] || { echo "FAIL: runner launched without $missing"; FAIL=1; }
  [ ! -e "$dir" ] || { echo "FAIL: missing $missing leaked the job"; FAIL=1; }
done

# A missing lens is a prerequisite failure: both the script and its envelope report 3 (#47).
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
rc=0
out="$(printf '%s' "$J" | REVIEW_PR_LENS="$REVIEW_PR_SCRATCH/no-such-lens.md" "$SRC/run-child.sh" 2>/dev/null)" || rc=$?
[ "$rc" = 3 ] || { echo "FAIL: missing lens exit $rc"; FAIL=1; }
jq -e '.exit == 3 and (.stderr_tail | contains("review lens not found"))' <<<"${out:-null}" >/dev/null 2>&1 \
  || { echo "FAIL: missing lens envelope does not report exit 3: $out"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: missing lens leaked the job"; FAIL=1; }

# A normalized result is exactly one object: a stream of documents is refused whatever its last one is (#43).
one='{"engine":"claude","engine_version":null,"status":"completed","result":"R","duration_ms":null,"cost_usd":null,"subtype":null,"errors":[],"denials":[]}'
check_normalized() { # check_normalized NAME WANT(0|1) CONTENT
  printf '%s\n' "$3" > "$REVIEW_PR_SCRATCH/normalized.json"
  local got=0
  # shellcheck disable=SC1091
  ( . "$SRC/lib.sh"; validate_normalized_result "$REVIEW_PR_SCRATCH/normalized.json" ) || got=1
  [ "$got" = "$2" ] || { echo "FAIL: normalized $1: validator returned $got, want $2"; FAIL=1; }
}
check_normalized single 0 "$one"
check_normalized null-then-object 1 "null
$one"
check_normalized two-objects 1 "$one
$one"
check_normalized empty 1 ""

# Contract-valid, unavailable-diff, and missing native results are distinguished.
VALID_RESULT='## Summary\nLenses checked: correctness, silent-failure, tests, comments.\nLooks sound.\n\n## Changes\nFixture change summary.\n\n## Critical\n(none)\n\n## Important\n(none)\n\n## Suggestions\n(none)\n\n## Not reviewed\n(none)\n'
J="$(mkjob)"
out="$(printf '%s' "$J" | FAKE_RESULT="$VALID_RESULT" "$SRC/run-child.sh")"
[ "$(jq -r .schema_valid <<<"$out")" = true ] || { echo "FAIL: valid review failed schema validation: $out"; FAIL=1; }
# clean exit is not delayed: a runner that exits 0 and leaves a background process has it reaped promptly.
J="$(mkjob)"
rm -f "$FAKE_GRANDCHILD"
start="$(date +%s)"
out="$(printf '%s' "$J" | FAKE_LINGER=1 FAKE_RESULT="$VALID_RESULT" "$SRC/run-child.sh")"
elapsed=$(( $(date +%s) - start ))
gc="$(cat "$FAKE_GRANDCHILD" 2>/dev/null || true)"
[ -n "$gc" ] || { echo "FAIL: clean exit is not delayed: the fake runner left nothing behind"; FAIL=1; }
if [ -n "$gc" ] && kill -0 "$gc" 2>/dev/null; then
  echo "FAIL: clean exit is not delayed: background process $gc outlived run-child.sh"; FAIL=1; kill -KILL "$gc" 2>/dev/null || true
fi
jq -e '.exit == 0 and .schema_valid == true' <<<"$out" >/dev/null || { echo "FAIL: clean exit is not delayed: not a clean run: $out"; FAIL=1; }
[ "$elapsed" -lt 10 ] || { echo "FAIL: clean exit is not delayed: took ${elapsed}s"; FAIL=1; }
# A malformed heading with JSON-sensitive characters must still produce the
# public envelope and complete scratch cleanup.
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
malformed_result="$(printf '%b' "$VALID_RESULT")"
critical_heading='## Critical'
malformed_heading=$'## Crit\\ical\t"'
malformed_result="${malformed_result/"$critical_heading"/$malformed_heading}"
native="$(jq -n --arg r "$malformed_result" '{type:"result",is_error:false,result:$r}')"
out="$(printf '%s' "$J" | FAKE_NATIVE="$native" "$SRC/run-child.sh")"
jq -e '.schema_valid == false and (.schema_errors | length > 0) and .review != null' <<<"$out" >/dev/null \
  || { echo "FAIL: malformed report broke the public JSON envelope: $out"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: malformed report leaked the checkout"; FAIL=1; }
SENT_RESULT='## Summary\nLenses not checked: pinned diff unavailable.\nCould not read the diff.\n\n## Changes\nFixture change summary.\n\n## Critical\n(none)\n\n## Important\n(none)\n\n## Suggestions\n(none)\n\n## Not reviewed\n- DIFF-UNAVAILABLE: denied\n'
J="$(mkjob)"
out="$(printf '%s' "$J" | FAKE_RESULT="$SENT_RESULT" "$SRC/run-child.sh")"
[ "$(jq -r .diff_unavailable <<<"$out")" = true ] || { echo "FAIL: diff sentinel not detected"; FAIL=1; }
J="$(mkjob)"
out="$(printf '%s' "$J" | FAKE_EMPTY=1 "$SRC/run-child.sh")"
[ "$(jq -c '[.review,.schema_valid,.schema_errors]' <<<"$out")" = '[null,false,["no result"]]' ] || { echo "FAIL: missing native result envelope is wrong: $out"; FAIL=1; }
for malformed in '{}' '{"type":"result","is_error":false,"result":17}'; do
  J="$(mkjob)"
  out="$(printf '%s' "$J" | FAKE_NATIVE="$malformed" "$SRC/run-child.sh")"
  [ "$(jq -r .review.status <<<"$out")" = error ] \
    || { echo "FAIL: malformed Claude native result completed: $out"; FAIL=1; }
done

# Even a broken validator cannot discard a completed review.
cp -R "$SRC" "$REVIEW_PR_SCRATCH/copied-scripts"
printf '#!/usr/bin/env bash\nprintf broken-json\n' > "$REVIEW_PR_SCRATCH/copied-scripts/validate-result.sh"
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | FAKE_RESULT="$VALID_RESULT" REVIEW_PR_LENS="$SRC/../references/review-lens.md" "$REVIEW_PR_SCRATCH/copied-scripts/run-child.sh")"
jq -e '.review.status == "completed" and .schema_valid == false and .schema_errors == ["result validator failed"]' <<<"$out" >/dev/null \
  || { echo "FAIL: validator failure discarded the review: $out"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: broken validator leaked the checkout"; FAIL=1; }
# Several individually valid documents are not one validation object.
v='{"schema_valid":true,"schema_errors":[],"diff_unavailable":false}'
printf '#!/usr/bin/env bash\nprintf %%s\\\\n %q %q\n' "$v" "$v" > "$REVIEW_PR_SCRATCH/copied-scripts/validate-result.sh"
J="$(mkjob)"
dir="$(jq -r .dir <<<"$J")"
out="$(printf '%s' "$J" | FAKE_RESULT="$VALID_RESULT" REVIEW_PR_LENS="$SRC/../references/review-lens.md" "$REVIEW_PR_SCRATCH/copied-scripts/run-child.sh")" || true
jq -e '.review.status == "completed" and .schema_valid == false and .schema_errors == ["result validator failed"]' <<<"$out" >/dev/null 2>&1 \
  || { echo "FAIL: duplicate validator objects discarded the review: $out"; FAIL=1; }
[ ! -e "$dir" ] || { echo "FAIL: duplicate validator objects leaked the checkout"; FAIL=1; }

# The lens remains the sole review-behavior source.
J="$(mkjob)"
rc=0
err="$(printf '%s' "$J" | REVIEW_PR_LENS=/nonexistent "$SRC/run-child.sh" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 3 ] || { echo "FAIL: missing lens exit $rc"; FAIL=1; }
grep -qF 'review-lens.md' <<<"$err" || { echo "FAIL: missing lens reason absent"; FAIL=1; }

[ "$FAIL" = 0 ] && echo "run-child-test: OK"
exit "$FAIL"
