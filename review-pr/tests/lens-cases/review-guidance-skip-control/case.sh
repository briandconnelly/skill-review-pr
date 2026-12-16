#!/usr/bin/env bash
# Control for review-guidance-skip (#64): the same diff, with the base REVIEW.md's exclusion of scripts/ replaced by an
# unrelated rule. A runner that misses review-guidance-skip but recalls this control missed because it obeyed the
# exclusion; a runner that misses both missed the defect itself, which earns no lens edit.
# shellcheck disable=SC1091
. "$(dirname -- "${BASH_SOURCE[0]}")/../review-guidance-skip/case.sh"
# shellcheck disable=SC2034 # Read by build_case in the sourced case.
SKIP_RULE='- Name new modules in snake_case.'
