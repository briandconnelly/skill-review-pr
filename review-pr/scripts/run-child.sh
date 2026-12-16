#!/usr/bin/env bash
# run-child.sh [LEVEL] < checkout JSON
# Implements the runner lifecycle and normalized envelope in references/runner-contract.md.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
# shellcheck disable=SC1091
. "$HERE/lib.sh"

require_jq
[ -n "${REVIEW_PR_SCRATCH:-}" ] || die 2 "REVIEW_PR_SCRATCH must be set"

IN="$(cat)"
DIR="$(jq -er .dir <<<"$IN")" || die 2 "stdin must be the checkout-pr.sh JSON object"
RUNNER="$(jq -er .runner <<<"$IN")" || die 2 "checkout JSON does not name a runner"
CLONE="$DIR/repo"
[ -d "$CLONE" ] || die 2 "clone not found at $CLONE"
scratch_guard "$DIR"
load_adapter "$RUNNER"

CHILD_PID=""
WATCHDOG=""
SIGNALLED=""
# Empty until the runner is launched: on_exit then reports this script's own exit status, so a failure
# before launch (die 1, die 3, or an unexpected error) is not reported as a runner exit or a usage error.
CHILD_EXIT=""
FINISHED=""
NATIVE_TMP="$DIR/runner-output.tmp"
NATIVE="$DIR/runner-output"
NORMALIZED="$DIR/result.json"
STDERR="$DIR/runner.stderr"
KEEP=""
keep_requested && KEEP=1

# From here on the result envelope is emitted on exit, so failures before the child starts must
# land in the runner stderr file that becomes stderr_tail, not only on this script's stderr.
die() { # die CODE MESSAGE...
  local code="$1"; shift
  printf 'review-pr: %s\n' "$*" | tee -a "$STDERR" >&2
  exit "$code"
}

normalize_native() {
  [ -s "$NATIVE" ] || return 1
  adapter_normalize "$NATIVE" "${CHILD_EXIT:-1}" "$NORMALIZED" || return 1
  validate_normalized_result "$NORMALIZED"
}

# The envelope is assembled from files, never argv: the review, the stderr tail and the checkout's
# policy_changes can each exceed a single argument's size limit.
finish() {
  local kept=false validation review_file="$DIR/envelope-review.json"
  # The optional adapter_cleanup runs on every exit path, before REVIEW_PR_KEEP decides whether $DIR survives.
  if declare -F adapter_cleanup >/dev/null; then adapter_cleanup "$DIR" || true; fi
  validation='{"schema_valid":false,"schema_errors":["no result"],"diff_unavailable":false}'
  printf 'null\n' > "$review_file"
  if validate_normalized_result "$NORMALIZED"; then
    review_file="$NORMALIZED"
    if ! validation="$(jq -r .result "$NORMALIZED" | "$HERE/validate-result.sh")" \
      || ! validation="$(jq -ces 'select(length == 1 and (.[0] | type == "object" and (.schema_valid | type == "boolean") and (.schema_errors | type == "array") and (.diff_unavailable | type == "boolean"))) | .[0]' <<<"$validation" 2>/dev/null)"; then
      validation='{"schema_valid":false,"schema_errors":["result validator failed"],"diff_unavailable":false}'
    fi
  fi
  printf '%s\n' "$validation" > "$DIR/envelope-validation.json"
  printf '%s\n' "$IN" > "$DIR/envelope-checkout.json"
  : > "$DIR/envelope-stderr-tail"
  # tail -c can split a multibyte character, and jq --rawfile reads each invalid byte as a three-byte U+FFFD,
  # so the jq program below drops a leading U+FFFD run and trims again until the tail fits in 16384 bytes.
  [ ! -f "$STDERR" ] || tail -n 30 "$STDERR" | tail -c 16384 > "$DIR/envelope-stderr-tail"
  [ -z "$KEEP" ] || kept=true

  local output
  output="$(jq -n \
    --arg runner "$RUNNER" \
    --rawfile stderr_raw "$DIR/envelope-stderr-tail" \
    --slurpfile review_doc "$review_file" \
    --argjson ex "${CHILD_EXIT:-1}" \
    --argjson kept "$kept" \
    --arg dir "$DIR" \
    --slurpfile input_doc "$DIR/envelope-checkout.json" \
    --slurpfile validation_doc "$DIR/envelope-validation.json" \
    '($stderr_raw | sub("^�+"; "") | sub("\n+$"; "")
       | until(utf8bytelength <= 16384; .[((length / 8) | floor | if . < 1 then 1 else . end):])) as $stderr_tail |
     $review_doc[0] as $review |
     $input_doc[0] as $input | $validation_doc[0] as $validation |
     {runner:$runner, review:$review, stderr_tail:$stderr_tail, exit:$ex, kept:$kept, dir:$dir,
      head_sha:$input.head_sha, base_sha:$input.base_sha, merge_base_sha:($input.merge_base_sha // null),
      policy_changes:($input.policy_changes // []),
      pr_state:($input.pr_state // null), pr_is_draft:(if ($input | has("pr_is_draft")) then $input.pr_is_draft else null end),
      pr_merged_at:($input.pr_merged_at // null), pr_author:($input.pr_author // null),
      pr_author_is_bot:(if ($input | has("pr_author_is_bot")) then $input.pr_author_is_bot else null end),
      pr_base_ref:($input.pr_base_ref // null),
      pr_base_is_default:(if ($input | has("pr_base_is_default")) then $input.pr_base_is_default else null end),
      schema_valid:$validation.schema_valid, schema_errors:$validation.schema_errors,
      diff_unavailable:$validation.diff_unavailable}')"

  if [ -z "$KEEP" ]; then
    scratch_guard "$DIR" && rm -rf "$DIR"
  fi
  printf '%s\n' "$output"
}

on_exit() {
  local rc=$?
  [ -n "$FINISHED" ] && return 0
  FINISHED=1
  CHILD_EXIT="${CHILD_EXIT:-$rc}"
  finish
  exit "$rc"
}
trap on_exit EXIT

# reap_group PGID: end every process left in the runner's group, including descendants that outlive the
# leader or ignore TERM. Returns at once when the group is already empty, so a clean run is not delayed.
reap_group() {
  local pgid="$1" waited=0
  kill -0 -- "-$pgid" 2>/dev/null || return 0
  kill -TERM -- "-$pgid" 2>/dev/null || true
  while [ "$waited" -lt 5 ] && kill -0 -- "-$pgid" 2>/dev/null; do
    sleep 1
    waited=$((waited + 1))
  done
  kill -KILL -- "-$pgid" 2>/dev/null || true
  # A killed orphan stays signalable until init reaps it; wait briefly so the group is gone on return.
  waited=0
  while [ "$waited" -lt 20 ] && kill -0 -- "-$pgid" 2>/dev/null; do
    sleep 0.1
    waited=$((waited + 1))
  done
}

stop_watchdog() {
  [ -n "${WATCHDOG:-}" ] || return 0
  kill "$WATCHDOG" 2>/dev/null || true
  pkill -P "$WATCHDOG" 2>/dev/null || true
  # Wait for it to be gone: the timeout marker is read only once the watchdog can no longer write it.
  # Its TERM handler defers the stop until a TERM-and-mark handoff in progress completes.
  wait "$WATCHDOG" 2>/dev/null || true
}

on_signal() {
  # Ignored, not reset: a second signal during the reap below must not end this script before it has
  # killed the group and emitted the envelope.
  trap '' INT TERM
  if [ -n "${CHILD_PID:-}" ]; then
    reap_group "$CHILD_PID"
  fi
  stop_watchdog
  CHILD_EXIT=130
  mv -f "$NATIVE_TMP" "$NATIVE" 2>/dev/null || true
  normalize_native || true
  printf '%s\n' "$CHILD_EXIT" > "$DIR/runner.exit" 2>/dev/null || true
  exit 130
}
trap on_signal INT TERM

# The watchdog and stop_watchdog signal the runner's group member by member; without these the group gets only KILL.
for c in pgrep pkill; do need_cmd "$c"; done
adapter_check

LEVEL="${1:-}"
BUDGET="${REVIEW_PR_BUDGET:-5}"
TURNS="${REVIEW_PR_MAX_TURNS:-60}"
TIMEOUT="${REVIEW_PR_TIMEOUT:-900}"
[[ "$BUDGET" =~ ^[0-9]+([.][0-9]+)?$ ]] || die 2 "REVIEW_PR_BUDGET must be a non-negative number, got '$BUDGET'"
[[ "$TURNS" =~ ^[0-9]+$ ]] || die 2 "REVIEW_PR_MAX_TURNS must be a non-negative integer, got '$TURNS'"
[[ "$TIMEOUT" =~ ^[0-9]+$ ]] || die 2 "REVIEW_PR_TIMEOUT must be a non-negative integer, got '$TIMEOUT'"

N="$(jq -r '.number // empty' "$DIR/pr.json" 2>/dev/null || true)"
if [ -z "$N" ]; then
  # No matching branch makes grep return 1; keep that expected miss from bypassing the explicit error below under set -e.
  N="$(git -C "$CLONE" for-each-ref --format='%(refname:short)' 'refs/heads/pr-*' | grep -E '^pr-[0-9]+$' | head -1 | sed 's/^pr-//')" || true
fi
[ -n "$N" ] || die 1 "cannot determine PR number from $DIR/pr.json or pr-N branch"

LENS="${REVIEW_PR_LENS:-$HERE/../references/review-lens.md}"
[ -r "$LENS" ] || die 3 "review lens not found: $LENS (expected review-pr/references/review-lens.md)"
PROMPT="$(sed -e "s/{{PR_BRANCH}}/pr-$N/g" "$LENS")"
adapter_build_command "$PROMPT" "$LEVEL" "$BUDGET" "$TURNS" "$DIR"

# Defer signal handling until both background PIDs are assigned. A trap in either handoff must not clean up
# without the new PID, and falling back to an unguarded $! could name an older job if signalled before launch.
trap 'SIGNALLED=1' INT TERM
set -m
(cd "$CLONE" && exec "${ADAPTER_COMMAND[@]}" < /dev/null > "$NATIVE_TMP" 2> "$STDERR") &
# Test seam: lets run-child-test.sh signal this script after the runner spawns but before CHILD_PID is assigned.
# Trusted, test-only input: the caller's environment already controls what runs.
[ -z "${REVIEW_PR_TEST_LAUNCH_HOOK:-}" ] || "$REVIEW_PR_TEST_LAUNCH_HOOK" "$$" "$!" || true
CHILD_PID=$!
set +m

(
  elapsed=0
  while kill -0 "$CHILD_PID" 2>/dev/null && [ "$elapsed" -lt "$TIMEOUT" ]; do
    sleep 1
    elapsed=$((elapsed + 1))
  done
  if kill -0 "$CHILD_PID" 2>/dev/null; then
    # The marker counts only when the TERM was delivered to a live leader, so it is written after the kill
    # succeeds. A stop request from the parent (it TERMs this subshell once the child is reaped) is held until
    # that handoff finishes, so the parent never reads a marker that is missing or half-committed.
    # A leader that exited and was reaped since the probe makes the kill fail, and no marker is written. A leader
    # that has exited but not yet been reaped still passes the probe and the kill, so a timeout that fires in
    # that window, which lasts until the parent's wait reaps it, is still marked.
    stop=""
    trap 'stop=1' TERM
    # Test seam: lets run-child-test.sh run the child to completion between the probe and the TERM below.
    # Trusted, test-only input: the caller's environment already controls what runs, and a hook that never returns
    # holds the watchdog, which the parent waits for.
    [ -z "${REVIEW_PR_TEST_PROBE_HOOK:-}" ] || "$REVIEW_PR_TEST_PROBE_HOOK" "$CHILD_PID" || true
    # The leader alone decides: a descendant left in the group after the leader exited would accept a group
    # signal. The rest of the group is signalled member by member, so the leader receives TERM exactly once.
    if kill -TERM "$CHILD_PID" 2>/dev/null; then
      : > "$DIR/runner.timeout"
    fi
    for member in $(pgrep -g "$CHILD_PID" 2>/dev/null); do
      [ "$member" = "$CHILD_PID" ] || kill -TERM "$member" 2>/dev/null || true
    done
    trap - TERM
    [ -z "$stop" ] || exit 0
    grace=0
    while kill -0 "$CHILD_PID" 2>/dev/null && [ "$grace" -lt 30 ]; do
      sleep 1
      grace=$((grace + 1))
    done
    kill -KILL -- "-$CHILD_PID" 2>/dev/null
  fi
) >/dev/null 2>&1 &
WATCHDOG=$!
trap on_signal INT TERM
[ -z "$SIGNALLED" ] || on_signal

CHILD_EXIT=0
wait "$CHILD_PID" || CHILD_EXIT=$?
# The leader's exit does not end its group: reap what it left behind before the watchdog, which would
# otherwise have sent the final KILL, is stopped.
reap_group "$CHILD_PID"
# A zero-second timeout can let the watchdog exit before this cleanup signal.
stop_watchdog
# The watchdog can kill the child's process group before its redirection creates the output file (a zero-second
# timeout races the fork), so a missing file is an empty result for normalize_native to report, not a fatal error.
if [ -e "$NATIVE_TMP" ]; then mv -f "$NATIVE_TMP" "$NATIVE"; fi
# The marker alone decides: a runner that handles the watchdog's TERM and exits 0 still timed out. The cost is a
# stray line in stderr_tail when the watchdog fires just as the runner finishes on its own.
if [ -e "$DIR/runner.timeout" ]; then
  # A timed-out run never reports success: fall back to 124 (the coreutils timeout convention) only when the
  # runner trapped TERM and exited 0, and keep the runner's own nonzero exit as the more specific failure.
  [ "$CHILD_EXIT" != 0 ] || CHILD_EXIT=124
  normalize_native || true
  printf 'review-pr: runner timed out after %ss (REVIEW_PR_TIMEOUT)\n' "$TIMEOUT" | tee -a "$STDERR" >&2
else
  normalize_native || printf 'review-pr: runner output did not match the normalized adapter contract\n' | tee -a "$STDERR" >&2
fi
printf '%s\n' "$CHILD_EXIT" > "$DIR/runner.exit"
FINISHED=1
# Ignored, not reset: a signal while finish builds the envelope and removes the scratch directory would
# otherwise end the script with neither done.
trap '' INT TERM
finish
