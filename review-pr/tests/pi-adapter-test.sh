#!/usr/bin/env bash
# Offline: pi adapter flags, model and level checks, private agent directory, policy selection, and JSON normalization.
# The event streams under fixtures/pi-events were recorded from pi 1.8.0 against a local stub provider (stub/stub-1).
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
FAIL=0
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P)"
SRC="$ROOT/scripts"
EV="$ROOT/tests/fixtures/pi-events"
# shellcheck disable=SC1091
. "$SRC/lib.sh"

S="$(mktemp -d)"
trap 'rm -rf "$S"' EXIT
FAKEBIN="$S/bin"
mkdir -p "$FAKEBIN"
write_fake_pi() { # write_fake_pi VERSION
  cat > "$FAKEBIN/pi" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" --version "*) echo '$1' ;;
  *" --list-models "*)
    [ -z "\${FAKE_LIST_STDERR:-}" ] || printf '%s' "\$FAKE_LIST_STDERR" >&2
    [ -z "\${FAKE_LIST_STDERR_FILE:-}" ] || cat "\$FAKE_LIST_STDERR_FILE" >&2
    [ -z "\${FAKE_LIST_HANG:-}" ] || exec sleep "\${FAKE_LIST_HANG_SECS:-30}"
    # A hung credential helper: a child process the listing waits on.
    if [ -n "\${FAKE_LIST_HELPER:-}" ]; then sleep 348 & wait; fi
    # Ignores TERM, as a stalled process can; only KILL ends it.
    if [ -n "\${FAKE_LIST_TERM_IGNORER:-}" ]; then trap '' TERM; sleep 30; fi
    printf '%s\n' 'provider  model    context  max-out  thinking  images' \
      'stub      stub-1   100K     4K       yes       no' \
      'stub      plain-1  100K     4K       no        no'
    # A large listing after the match, as OpenRouter's is: the adapter must read it to the end.
    [ -z "\${FAKE_BIG_LISTING:-}" ] || seq 1 200000 | sed 's/^/filler  m/; s/\$/  1K  1K  no  no/'
    exit "\${FAKE_LIST_EXIT:-0}" ;;
  *" --print "*)
    printf '%s\n' '{"type":"message_end","message":{"role":"assistant","provider":"stub","model":"stub-1","thinkingLevel":"high","stopReason":"stop","content":[{"type":"text","text":"REVIEW"}]}}' '{"type":"agent_end","willRetry":false}' ;;
esac
EOF
  chmod +x "$FAKEBIN/pi"
}
write_fake_pi 1.8.0
PATH="$FAKEBIN:$PATH"
export PATH
export REVIEW_PR_PI_MODEL=stub/stub-1

load_adapter pi
declare -F adapter_check adapter_is_policy_path adapter_context_paths adapter_is_skill_path adapter_build_command adapter_normalize >/dev/null \
  || { echo "FAIL: pi adapter does not implement the interface"; FAIL=1; }
adapter_check

for case_data in '1.7.9|pi 1.8.0 or newer' '1.8.0-beta|cannot parse pi version' 'unexpected|cannot parse pi version'; do
  write_fake_pi "${case_data%%|*}"
  rc=0
  (adapter_check) >/dev/null 2>"$S/version.err" || rc=$?
  [ "$rc" = 3 ] || { echo "FAIL: pi version ${case_data%%|*} was accepted"; FAIL=1; }
  grep -qF "${case_data#*|}" "$S/version.err" || { echo "FAIL: pi version ${case_data%%|*} has the wrong error"; FAIL=1; }
done
write_fake_pi 1.8.0

# PI6: the model must be an exact provider/id without a thinking suffix.
for case_data in '|3|REVIEW_PR_PI_MODEL must name' 'stub-1|2|exact provider/id' 'stub/stub-1:off|2|thinking-level suffix' \
  'stub/stub-1:minimal|2|thinking-level suffix' 'stub/stub-1:low|2|thinking-level suffix' 'stub/stub-1:medium|2|thinking-level suffix' \
  'stub/stub-1:high|2|thinking-level suffix' 'stub/stub-1:xhigh|2|thinking-level suffix' 'stub/stub-1:max|2|thinking-level suffix'; do
  IFS='|' read -r m want_rc want_err <<<"$case_data"
  rc=0
  (REVIEW_PR_PI_MODEL="$m" adapter_check) >/dev/null 2>"$S/model.err" || rc=$?
  [ "$rc" = "$want_rc" ] || { echo "FAIL: model '$m' exited $rc, want $want_rc"; FAIL=1; }
  grep -qF "$want_err" "$S/model.err" || { echo "FAIL: model '$m' has the wrong error: $(cat "$S/model.err")"; FAIL=1; }
done

[ "${ADAPTER_POLICY_ROOTS[*]}" = '.pi .agents' ] || { echo "FAIL: pi policy roots changed"; FAIL=1; }
[ "${ADAPTER_ALWAYS_REMOVE[*]}" = '.pi' ] || { echo "FAIL: .pi is not removed after restoration"; FAIL=1; }

# PI4: the private agent directory receives auth.json and models.json only.
USERAGENT="$S/user-agent"
mkdir -p "$USERAGENT/extensions"
echo '{"k":"auth"}' > "$USERAGENT/auth.json"
echo '{"providers":{}}' > "$USERAGENT/models.json"
echo 'LEAK' > "$USERAGENT/APPEND_SYSTEM.md"
echo 'LEAK' > "$USERAGENT/SYSTEM.md"
# Every call reads this fixture, never the developer's own ~/.pi/agent credentials.
export PI_CODING_AGENT_DIR="$USERAGENT"
echo '{}' > "$USERAGENT/settings.json"
echo 'LEAK' > "$USERAGENT/AGENTS.md"
mkdir -p "$S/ev"
PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command 'PROMPT-SENTINEL' high 9 17 "$S/ev" 2>/dev/null
[ "$(cd "$S/ev/pi-agent" && find . -mindepth 1 | sort | tr '\n' ' ')" = './auth.json ./models.json ' ] \
  || { echo "FAIL: private agent directory holds more than credentials: $(ls -A "$S/ev/pi-agent")"; FAIL=1; }
# GNU stat first: on Linux `stat -f` is filesystem status, which succeeds and prints something else.
[ "$(stat -c %a "$S/ev/pi-agent" 2>/dev/null || stat -f %Lp "$S/ev/pi-agent")" = 700 ] \
  || { echo "FAIL: private agent directory is not mode 700"; FAIL=1; }
for f in auth.json models.json; do
  [ "$(stat -c %a "$S/ev/pi-agent/$f" 2>/dev/null || stat -f %Lp "$S/ev/pi-agent/$f")" = 600 ] \
    || { echo "FAIL: copied $f is not mode 600"; FAIL=1; }
done

args="$(printf '<%s>\n' "${ADAPTER_COMMAND[@]}")"
for arg in '<pi>' "<--agent-dir>" "<PI_CODING_AGENT_DIR=$S/ev/pi-agent>" '<PI_OFFLINE=1>' '<--print>' '<--mode>' '<json>' \
  '<--offline>' '<--no-session>' '<--no-approve>' '<--no-context-files>' '<--no-skills>' '<--no-extensions>' '<--no-mcp>' \
  '<--no-prompt-templates>' '<--no-themes>' '<--tools>' '<read,grep,find,ls>' '<--model>' '<stub/stub-1>' '<--thinking>' '<high>'; do
  grep -qxF -- "$arg" <<<"$args" || { echo "FAIL: pi command lacks $arg"; FAIL=1; }
done
[ "${ADAPTER_COMMAND[${#ADAPTER_COMMAND[@]}-2]}" = '--' ] && [ "${ADAPTER_COMMAND[${#ADAPTER_COMMAND[@]}-1]}" = 'PROMPT-SENTINEL' ] \
  || { echo "FAIL: prompt is not the final pi argument after --"; FAIL=1; }
grep -qE '<(bash|edit|write)>' <<<"$args" && { echo "FAIL: pi command grants a mutating tool"; FAIL=1; }
grep -qxF '<9>' <<<"$args" && { echo "FAIL: unsupported budget leaked into pi command"; FAIL=1; }
grep -qxF '<17>' <<<"$args" && { echo "FAIL: unsupported turn limit leaked into pi command"; FAIL=1; }

adapter_build_command p '' 1 1 "$S/ev" 2>/dev/null
grep -qxF '<--thinking>' < <(printf '<%s>\n' "${ADAPTER_COMMAND[@]}") && { echo "FAIL: empty level passed --thinking"; FAIL=1; }

# RC5/PI6: unsupported levels, unlisted models, and a level on a model without thinking are refused.
rc=0; (adapter_build_command p minimal 1 1 "$S/ev") >/dev/null 2>"$S/level.err" || rc=$?
{ [ "$rc" = 2 ] && grep -qF 'low|medium|high,' "$S/level.err"; } || { echo "FAIL: pi accepted level minimal (rc=$rc)"; FAIL=1; }
# PI2: xhigh and max are refused before any spend, since pi clamps them silently.
for lv in xhigh max; do
  rc=0; (PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p "$lv" 1 1 "$S/ev") >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || { echo "FAIL: pi accepted level $lv (rc=$rc)"; FAIL=1; }
done
rc=0; (REVIEW_PR_PI_MODEL=stub/nope-9 adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/list.err" || rc=$?
{ [ "$rc" = 3 ] && grep -qF 'does not list' "$S/list.err"; } || { echo "FAIL: unlisted model was accepted (rc=$rc)"; FAIL=1; }
rc=0; (REVIEW_PR_PI_MODEL=stub/stub adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>&1 || rc=$?
[ "$rc" = 3 ] || { echo "FAIL: model prefix matched a listed model (rc=$rc)"; FAIL=1; }
rc=0; (REVIEW_PR_PI_MODEL=stub/plain-1 adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/think.err" || rc=$?
{ [ "$rc" = 3 ] && grep -qF 'does not support thinking' "$S/think.err"; } || { echo "FAIL: level on a non-thinking model was accepted (rc=$rc)"; FAIL=1; }
(REVIEW_PR_PI_MODEL=stub/plain-1 adapter_build_command p '' 1 1 "$S/ev") >/dev/null 2>&1 \
  || { echo "FAIL: non-thinking model without a level was refused"; FAIL=1; }

# Regression: the model check reads the whole listing, so pi is not killed by SIGPIPE under pipefail.
(FAKE_BIG_LISTING=1 adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/big.err" \
  || { echo "FAIL: a listed model was refused when the listing is large: $(cat "$S/big.err")"; FAIL=1; }

# PI6: the model listing has its own limit, and a refused model leaves no copied credentials behind.
rc=0
(FAKE_LIST_HANG=1 FAKE_LIST_STDERR='credential helper timed out' REVIEW_PR_PI_LIST_TIMEOUT=1 PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/hang.err" || rc=$?
{ [ "$rc" = 3 ] && grep -qxF "review-pr: 'pi --list-models' did not finish within 1s: credential helper timed out" "$S/hang.err"; } || { echo "FAIL: a stalled model listing was not bounded (rc=$rc): $(cat "$S/hang.err")"; FAIL=1; }
[ ! -e "$S/ev/pi-agent" ] && [ ! -e "$S/ev/pi-models.stderr" ] || { echo "FAIL: a stalled model listing left private files"; FAIL=1; }
# Regression: a listing that ignores TERM is killed, so the preflight still ends within its limit plus the grace.
start=$SECONDS; rc=0
(FAKE_LIST_TERM_IGNORER=1 REVIEW_PR_PI_LIST_TIMEOUT=1 PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>&1 || rc=$?
{ [ "$rc" = 3 ] && [ $((SECONDS - start)) -le 10 ]; } || { echo "FAIL: a TERM-ignoring model listing was not killed (rc=$rc, $((SECONDS - start))s)"; FAIL=1; }
# Regression: a timed-out listing's child processes, such as a models.json credential helper, are killed too.
(FAKE_LIST_HELPER=1 REVIEW_PR_PI_LIST_TIMEOUT=1 adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>&1 || true
sleep 0.3
if pgrep -f 'sleep 348' > /dev/null; then echo "FAIL: a timed-out listing left its child process running"; FAIL=1; pkill -f 'sleep 348' || true; fi
# Regression: a listing that prints the model and then fails is a failed preflight.
rc=0
(FAKE_LIST_EXIT=1 FAKE_LIST_STDERR='provider configuration is invalid' PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/listfail.err" || rc=$?
{ [ "$rc" = 3 ] && grep -qxF "review-pr: 'pi --list-models' failed with exit status 1: provider configuration is invalid" "$S/listfail.err"; } || { echo "FAIL: a failed model listing hid its diagnostic (rc=$rc): $(cat "$S/listfail.err")"; FAIL=1; }
[ ! -e "$S/ev/pi-agent" ] && [ ! -e "$S/ev/pi-models.stderr" ] || { echo "FAIL: a failed model listing left private files"; FAIL=1; }
# Empty stderr preserves the original error, without an empty diagnostic suffix.
rc=0
(FAKE_LIST_EXIT=1 PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/listfail-empty.err" || rc=$?
{ [ "$rc" = 3 ] && grep -qxF "review-pr: 'pi --list-models' failed with exit status 1" "$S/listfail-empty.err"; } || { echo "FAIL: empty listing stderr changed the clean error (rc=$rc): $(cat "$S/listfail-empty.err")"; FAIL=1; }
# Oversized, multiline diagnostics become one bounded line with no control characters.
{
  printf 'first line\nsecond\003line\t'
  head -c 2000 /dev/zero | tr '\0' x
  printf '\n'
} > "$S/noisy-list.stderr"
rc=0
(FAKE_LIST_EXIT=1 FAKE_LIST_STDERR_FILE="$S/noisy-list.stderr" PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/noisy-list.err" || rc=$?
{ [ "$rc" = 3 ] && [ "$(wc -l < "$S/noisy-list.err" | tr -d ' ')" = 1 ] && [ "$(wc -c < "$S/noisy-list.err")" -le 512 ] \
  && grep -qF "failed with exit status 1: first line second line xxx" "$S/noisy-list.err"; } \
  || { echo "FAIL: listing stderr was not bounded and sanitized: $(cat "$S/noisy-list.err")"; FAIL=1; }
if LC_ALL=C grep -q '[[:cntrl:]]' "$S/noisy-list.err"; then echo "FAIL: listing stderr retained a control character"; FAIL=1; fi
# Obvious inline credentials are redacted while the listing error remains readable.
rc=0
fake_bearer="secret-token-123"
(FAKE_LIST_EXIT=1 FAKE_LIST_STDERR="Authorization: Bearer ${fake_bearer} \"apiKey\":\"sk-test-secret\" token=token-secret password=pass-secret" PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/secret-list.err" || rc=$?
[ "$rc" = 3 ] || { echo "FAIL: secret-stderr listing exited $rc"; FAIL=1; }
{ grep -qF 'failed with exit status 1:' "$S/secret-list.err" && grep -qF '[REDACTED]' "$S/secret-list.err"; } \
  || { echo "FAIL: redaction hid the listing error: $(cat "$S/secret-list.err")"; FAIL=1; }
for secret in secret-token-123 sk-test-secret token-secret pass-secret; do
  grep -qF "$secret" "$S/secret-list.err" && { echo "FAIL: listing diagnostic leaked $secret"; FAIL=1; }
done
[ ! -e "$S/ev/pi-models.stderr" ] || { echo "FAIL: listing stderr file was not cleaned up"; FAIL=1; }
# JSON-quoted credential values are redacted whole, including spaces and escaped quotes.
rc=0
(FAKE_LIST_EXIT=1 FAKE_LIST_STDERR='bad config {"token":"oauth-secret","password": "password-secret","apiKey":"Basic credential-secret","client_secret":"esc\"aped-secret","accessToken":"camel-secret"} still readable' PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/json-list.err" || rc=$?
{ [ "$rc" = 3 ] && grep -qF 'failed with exit status 1: bad config' "$S/json-list.err" && grep -qF 'still readable' "$S/json-list.err"; } \
  || { echo "FAIL: JSON redaction hid the listing error (rc=$rc): $(cat "$S/json-list.err")"; FAIL=1; }
for secret in oauth-secret password-secret credential-secret aped-secret camel-secret; do
  grep -qF "$secret" "$S/json-list.err" && { echo "FAIL: listing diagnostic leaked JSON $secret: $(cat "$S/json-list.err")"; FAIL=1; }
done
# The timeout path uses the same redaction.
rc=0
(FAKE_LIST_HANG=1 REVIEW_PR_PI_LIST_TIMEOUT=1 FAKE_LIST_STDERR='{"token":"timeout-secret"}' PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>"$S/json-timeout.err" || rc=$?
{ [ "$rc" = 3 ] && grep -qF 'did not finish within 1s' "$S/json-timeout.err"; } || { echo "FAIL: timed-out listing exited $rc: $(cat "$S/json-timeout.err")"; FAIL=1; }
grep -qF timeout-secret "$S/json-timeout.err" && { echo "FAIL: timed-out listing leaked its credential"; FAIL=1; }
(REVIEW_PR_PI_MODEL=stub/nope-9 PI_CODING_AGENT_DIR="$USERAGENT" adapter_build_command p high 1 1 "$S/ev") >/dev/null 2>&1 || true
[ ! -e "$S/ev/pi-agent" ] || { echo "FAIL: a refused model left the copied credentials"; FAIL=1; }

# PI4: run-child.sh calls adapter_cleanup, so a kept scratch directory holds no copied credentials.
JOB="$(mktemp -d "$S/review-pr.XXXXXX")"
: > "$JOB/.review-pr"
mkdir -p "$JOB/repo"
git -C "$JOB/repo" init -q
echo '{"number":12}' > "$JOB/pr.json"
echo 'diff data' > "$JOB/pr.diff"
echo '{"version":2,"policy_files":[],"skills":[]}' > "$JOB/policy-manifest.json"
jq -n --arg d "$JOB" '{dir:$d, runner:"pi", base_sha:"b", head_sha:"h", head_repo:"o/r", policy_changes:[],
  diff_path:($d+"/pr.diff"), meta_path:($d+"/pr.json"), policy_manifest_path:($d+"/policy-manifest.json")}' > "$S/job.json"
out="$(REVIEW_PR_SCRATCH="$S" REVIEW_PR_KEEP=1 PI_CODING_AGENT_DIR="$USERAGENT" "$SRC/run-child.sh" high < "$S/job.json" 2>/dev/null)" || true
jq -e '.kept == true and .review.status == "completed"' <<<"$out" >/dev/null || { echo "FAIL: run-child did not complete a kept pi run: $out"; FAIL=1; }
[ -d "$JOB" ] && [ ! -e "$JOB/pi-agent" ] && [ ! -e "$JOB/pi-models.txt" ] && [ ! -e "$JOB/pi-models.stderr" ] \
  || { echo "FAIL: a kept pi scratch directory still holds private pi files"; FAIL=1; }

# Regression: interrupting run-child.sh during the model listing kills the listing and removes the credentials.
JOB2="$(mktemp -d "$S/review-pr.XXXXXX")"
: > "$JOB2/.review-pr"
mkdir -p "$JOB2/repo"
git -C "$JOB2/repo" init -q
cp "$JOB/pr.json" "$JOB/pr.diff" "$JOB/policy-manifest.json" "$JOB2/"
jq --arg d "$JOB2" '.dir = $d | .diff_path = ($d+"/pr.diff") | .meta_path = ($d+"/pr.json") | .policy_manifest_path = ($d+"/policy-manifest.json")' \
  "$S/job.json" > "$S/job2.json"
REVIEW_PR_SCRATCH="$S" REVIEW_PR_KEEP=1 FAKE_LIST_HANG=1 FAKE_LIST_HANG_SECS=347 PI_CODING_AGENT_DIR="$USERAGENT" \
  "$SRC/run-child.sh" high < "$S/job2.json" > /dev/null 2>&1 &
rcpid=$!
for _ in $(seq 1 50); do pgrep -f 'sleep 347' > /dev/null && break; sleep 0.1; done
pgrep -f 'sleep 347' > /dev/null || { echo "FAIL: known positive: the stalled listing never started"; FAIL=1; }
kill -TERM "$rcpid"
wait "$rcpid" 2>/dev/null || true
sleep 0.5
if pgrep -f 'sleep 347' > /dev/null; then
  echo "FAIL: an interrupted run left the model listing running"; FAIL=1; pkill -f 'sleep 347' || true
fi
[ ! -e "$JOB2/pi-agent" ] && [ ! -e "$JOB2/pi-models.stderr" ] || { echo "FAIL: an interrupted run left private pi files"; FAIL=1; }

# PI9: the unenforced-limits notice is one line on the adapter's own stderr.
adapter_build_command p high 9 17 "$S/ev" 2> "$S/notice"
grep -qF 'not enforced by the pi runner' "$S/notice" && [ "$(wc -l < "$S/notice" | tr -d ' ')" = 1 ] \
  || { echo "FAIL: pi adapter did not print a one-line unenforced-limits notice"; FAIL=1; }

# PI3/PI5: policy paths and context precedence.
R="$S/repo"
git -C "$S" init -q repo
git -C "$R" config user.email t@example.com
git -C "$R" config user.name t
mkdir -p "$R/pkg" "$R/other" "$R/third" "$R/.agents/skills/reviewer" "$R/.pi/skills/pionly" "$R/nested/.agents/skills/ignored"
echo root > "$R/AGENTS.md"
echo root-claude > "$R/CLAUDE.md"
echo pkg > "$R/pkg/AGENTS.md"
echo other > "$R/other/AGENTS.md"
echo other-override > "$R/other/AGENTS.override.md"
echo third > "$R/third/CLAUDE.md"
echo skill > "$R/.agents/skills/reviewer/SKILL.md"
echo pi-skill > "$R/.pi/skills/pionly/SKILL.md"
echo sys > "$R/.pi/SYSTEM.md"
echo nested-skill > "$R/nested/.agents/skills/ignored/SKILL.md"
git -C "$R" add -A
git -C "$R" commit -qm base
sha="$(git -C "$R" rev-parse HEAD)"
got="$(context_paths_json "$R" "$sha" | jq -c sort)"
want="$(jq -nc '[".agents/skills/reviewer/SKILL.md","AGENTS.md","other/AGENTS.override.md","pkg/AGENTS.md","third/CLAUDE.md"] | sort')"
[ "$got" = "$want" ] || { echo "FAIL: pi context precedence is wrong: $got"; FAIL=1; }
# Regression: the byte-order-last context path is shadowed, which once made the selector return failure.
L="$S/last-shadowed"
git -C "$S" init -q last-shadowed
git -C "$L" config user.email t@example.com
git -C "$L" config user.name t
mkdir -p "$L/z"
echo agents > "$L/z/AGENTS.md"
echo claude > "$L/z/CLAUDE.md"
git -C "$L" add -A
git -C "$L" commit -qm base
got="$(context_paths_json "$L" "$(git -C "$L" rev-parse HEAD)")" || { echo "FAIL: selector failed when the last path is shadowed"; FAIL=1; }
[ "$got" = '["z/AGENTS.md"]' ] || { echo "FAIL: last-shadowed selection is wrong: $got"; FAIL=1; }
# Regression: a directory whose name ends in a newline is not the directory without it.
N="$S/newline-dir"
git -C "$S" init -q newline-dir
git -C "$N" config user.email t@example.com
git -C "$N" config user.name t
mkdir -p "$N/pkg" "$N/pkg"$'\n'
echo override > "$N/pkg/AGENTS.override.md"
echo agents > "$N/pkg"$'\n'"/AGENTS.md"
git -C "$N" add -A
git -C "$N" commit -qm base
got="$(context_paths_json "$N" "$(git -C "$N" rev-parse HEAD)")"
[ "$got" = '["pkg\n/AGENTS.md","pkg/AGENTS.override.md"]' ] || { echo "FAIL: newline-suffixed directory was shadowed: $got"; FAIL=1; }

for p in .pi/SYSTEM.md .pi/skills/pionly/SKILL.md .pi/settings.json CLAUDE.md x/AGENTS.override.md .agents/skills/a/SKILL.md CONTRIBUTING.md REVIEW.md; do
  adapter_is_policy_path "$p" || { echo "FAIL: $p is not pi policy"; FAIL=1; }
done
adapter_is_policy_path nested/.agents/skills/ignored/SKILL.md && { echo "FAIL: nested .agents skill was treated as pi policy"; FAIL=1; }
for p in docs/REVIEW.md .github/REVIEW.md sub/REVIEW.md REVIEW.markdown; do adapter_is_policy_path "$p" && { echo "FAIL: $p was treated as review guidance"; FAIL=1; }; done
adapter_is_skill_path .agents/skills/a/SKILL.md || { echo "FAIL: .agents skill body is not a skill path"; FAIL=1; }
adapter_is_skill_path .pi/skills/a/SKILL.md && { echo "FAIL: .pi skill body is a skill path, but .pi is removed (Option A)"; FAIL=1; }

# PI10: normalization of recorded pi 1.8.0 streams.
norm() { # norm FIXTURE LEVEL [EXIT] -> compact envelope
  PI_REQUESTED_MODEL=stub/stub-1 PI_REQUESTED_LEVEL="$2" adapter_normalize "$1" "${3:-0}" "$S/n.json"
  validate_normalized_result "$S/n.json" >/dev/null || echo "FAIL: invalid envelope for $1"
  jq -c . "$S/n.json"
}
check() { # check NAME JQ-FILTER FIXTURE LEVEL [EXIT]
  local out; out="$(norm "$3" "$4" "${5:-0}")"
  jq -e "$2" <<<"$out" >/dev/null || { echo "FAIL: $1: $out"; FAIL=1; }
}
check 'recovered retry' '.engine == "pi" and .engine_version == "1.8.0" and .status == "completed" and .result == "STUB-REVIEW-TEXT" and .errors == [] and .denials == [] and .subtype == "stop" and .cost_usd == null' "$EV/retry.jsonl" ''
check 'exhausted 500 retries' '.status == "error" and .result == "" and (.errors | length) == 4 and (.errors[0] | test("500"))' "$EV/e500.jsonl" ''
check '401 without retry' '.status == "error" and .errors == ["401: {\"message\":\"stub 401\"}"]' "$EV/e401.jsonl" ''
check 'truncated stream keeps no partial text' '.status == "error" and .result == "" and (.errors[0] | test("finish_reason"))' "$EV/trunc.jsonl" ''
check 'length limit' '.status == "error" and .result == "" and .subtype == "length" and (.errors | any(test("length limit")))' "$EV/length.jsonl" ''
check 'clamped level' '.status == "error" and (.errors | any(test("thinking level high, not the requested xhigh")))' "$EV/stub-xhigh.jsonl" xhigh
check 'matching level' '.status == "completed"' "$EV/stub-xhigh.jsonl" high
check 'substituted model' '.status == "error" and (.errors | any(test("stub/nope-9, not the requested stub/stub-1")))' "$EV/unknown.jsonl" ''
check 'nonzero exit' '.status == "error" and (.errors | any(test("exited with status 1")))' "$EV/retry.jsonl" '' 1

# A run still retrying, or with no agent_end, is not complete.
grep -v '"agent_end"' "$EV/retry.jsonl" > "$S/noend.jsonl"
check 'missing agent_end' '.status == "error" and (.errors | any(test("did not finish")))' "$S/noend.jsonl" ''
: > "$S/empty.jsonl"
check 'empty stream' '.status == "error" and (.errors | any(test("no assistant message")))' "$S/empty.jsonl" ''

# Tool-use turns before the final answer: the final message wins, and priced usage is summed.
msg() { # msg STOP TEXT COST FROMPROVIDER
  jq -nc --arg s "$1" --arg t "$2" --argjson c "$3" --argjson f "$4" '{type:"message_end",message:{role:"assistant",provider:"stub",model:"stub-1",thinkingLevel:"high",stopReason:$s,content:[{type:"text",text:$t}],usage:{cost:{total:$c,totalFromProvider:$f}}}}'
}
{ msg toolUse 'looking' 0.25 false; msg stop 'final review' 0.5 true; echo '{"type":"agent_end","willRetry":false}'; } > "$S/multi.jsonl"
check 'multi-turn' '.status == "completed" and .result == "final review" and .cost_usd == 0.75' "$S/multi.jsonl" high
{ msg stop '' 0 false; echo '{"type":"agent_end","willRetry":false}'; } > "$S/blank.jsonl"
check 'blank final text' '.status == "error" and .result == ""' "$S/blank.jsonl" ''
{ msg stop 'x' 0 false; echo '{"type":"agent_end","willRetry":true}'; } > "$S/retrying.jsonl"
check 'agent_end still retrying' '.status == "error"' "$S/retrying.jsonl" ''
# PI10: a run that ends on a tool call is not a final answer, and the error says so.
{ msg toolUse 'calling a tool' 0 false; echo '{"type":"agent_end","willRetry":false}'; } > "$S/tooluse.jsonl"
check 'ends on toolUse' '.status == "error" and (.errors | any(test("stop reason toolUse")))' "$S/tooluse.jsonl" ''
# Only assistant messages count: a later user message_end does not become the answer.
{ msg stop 'REAL' 0 false; jq -nc '{type:"message_end",message:{role:"user",content:[{type:"text",text:"INJECTED"}]}}'
  echo '{"type":"agent_end","willRetry":false}'; } > "$S/userlast.jsonl"
check 'user message after the answer' '.status == "completed" and .result == "REAL"' "$S/userlast.jsonl" ''
# PI10: only an explicit willRetry false ends the run, and only on an agent_end after the last assistant message.
{ msg stop 'x' 0 false; echo '{"type":"agent_end"}'; } > "$S/noflag.jsonl"
check 'agent_end without willRetry' '.status == "error" and (.errors | any(test("did not finish")))' "$S/noflag.jsonl" ''
{ msg stop 'first' 0 false; echo '{"type":"agent_end","willRetry":false}'; msg stop 'second' 0 false; } > "$S/stale.jsonl"
check 'stale agent_end before the last message' '.status == "error" and (.errors | any(test("did not finish")))' "$S/stale.jsonl" ''

# More errors than the cap: bounded list, long entries truncated, a count of the rest.
{
  long="$(head -c 40000 /dev/zero | tr '\0' x)"
  jq -nc --arg e "$long" '{type:"message_end",message:{role:"assistant",stopReason:"error",errorMessage:$e,content:[]}}'
  for i in $(seq 1 100); do jq -nc --arg e "err $i" '{type:"message_end",message:{role:"assistant",stopReason:"error",errorMessage:$e,content:[]}}'; done
  echo '{"type":"agent_end","willRetry":false}'
} > "$S/manyerr.jsonl"
check 'bounded errors' '.status == "error" and (.errors | all(type == "string" and length <= 16384)) and .errors[1] == "err 1" and (.errors | any(test("81 more pi errors omitted")))' "$S/manyerr.jsonl" ''

# Malformed JSON stays fatal.
{ head -n 3 "$EV/retry.jsonl"; printf '%s\n' '{"type":"agent_e'; } > "$S/bad.jsonl"
rc=0
PI_REQUESTED_MODEL=stub/stub-1 adapter_normalize "$S/bad.jsonl" 0 "$S/bad.json" 2>/dev/null || rc=$?
[ "$rc" != 0 ] || { echo "FAIL: malformed pi JSON line did not fail normalization"; FAIL=1; }

[ "$FAIL" = 0 ] && echo "pi-adapter-test: OK"
exit "$FAIL"
