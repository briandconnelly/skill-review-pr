#!/usr/bin/env bash
# review-pr.sh OWNER/REPO N [LEVEL]
# Implements the calling-session procedure in SKILL.md.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
# shellcheck disable=SC1091
. "$HERE/lib.sh"

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  die 2 "usage: review-pr.sh OWNER/REPO N [LEVEL]"
fi
SLUG="$1"
N="$2"
LEVEL="${3:-}"
validate_ref "$SLUG" "$N"

RUNNER="${REVIEW_PR_RUNNER:-claude}"
load_adapter "$RUNNER"
# run-child.sh checks these too; checking here stops before checkout spends a clone.
for c in pgrep pkill; do need_cmd "$c"; done
adapter_check

REVIEW_PR_SCRATCH="${REVIEW_PR_SCRATCH:-${TMPDIR:-/tmp}}"
mkdir -p "$REVIEW_PR_SCRATCH"
REVIEW_PR_SCRATCH="$(cd -- "$REVIEW_PR_SCRATCH" >/dev/null 2>&1 && pwd -P)" \
  || die 2 "REVIEW_PR_SCRATCH is not an accessible directory"
export REVIEW_PR_SCRATCH REVIEW_PR_RUNNER="$RUNNER"

JOB=""
STAGE=""
CHECKOUT_OUT=""
cleanup() {
  local rc=$?
  # A signal between checkout's exit and the JOB assignment below leaves the job named only in checkout's output.
  if [ -z "$JOB" ] && [ -s "$CHECKOUT_OUT" ]; then JOB="$(jq -r '.dir // empty' "$CHECKOUT_OUT" 2>/dev/null || true)"; fi
  [ -z "$CHECKOUT_OUT" ] || rm -f "$CHECKOUT_OUT"
  if [ -n "$JOB" ] && [ -d "$JOB" ] && ! keep_requested; then
    scratch_guard "$JOB" && rm -rf "$JOB"
  fi
  exit "$rc"
}
trap cleanup EXIT

# A signal sent to this script alone must stop the running stage before cleanup removes its scratch directory.
# Both stages run in the background so this script can forward the signal and wait. TERM is forwarded for INT
# too: a non-interactive shell starts background commands with INT ignored. Each stage handles TERM itself:
# run-child.sh reaps the runner and emits an interrupted envelope, and checkout-pr.sh removes its partial job.
on_signal() { # on_signal STATUS
  trap '' INT TERM
  # $! covers a signal that lands after a stage starts but before STAGE is assigned; it is unset before the first stage.
  local pid="${STAGE:-${!:-}}"
  if [ -n "$pid" ]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  exit "$1"
}
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

# run_stage CMD... -> runs CMD in the background as the current stage and returns its exit status.
run_stage() {
  local rc=0
  # An explicit redirection: a background command's stdin is otherwise /dev/null.
  "$@" <&0 &
  STAGE=$!
  wait "$STAGE" || rc=$?
  STAGE=""
  return "$rc"
}

CHECKOUT_OUT="$(mktemp "$REVIEW_PR_SCRATCH/review-pr-checkout.XXXXXX")"
run_stage "$HERE/checkout-pr.sh" "$SLUG" "$N" > "$CHECKOUT_OUT"
JOB="$(jq -er .dir "$CHECKOUT_OUT")"
run_stage "$HERE/run-child.sh" "$LEVEL" < "$CHECKOUT_OUT"
