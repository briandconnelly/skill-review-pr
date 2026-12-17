#!/usr/bin/env bash
# Implements references/runners/codex.md.

# shellcheck disable=SC2034 # Consumed by isolate-policy.sh after this adapter is sourced.
ADAPTER_POLICY_ROOTS=(.codex .agents)
# shellcheck disable=SC2034 # Consumed by isolate-policy.sh after this adapter is sourced.
ADAPTER_ALWAYS_REMOVE=(.codex)

adapter_check() {
  need_cmd codex
  local version want=0.151.0
  version="$(codex --version 2>/dev/null | awk '{print $2}')" || die 3 "cannot run 'codex --version'"
  valid_semver "$version" || die 3 "cannot parse Codex CLI version: ${version:-empty}"
  semver_at_least "$version" "$want" || die 3 "Codex CLI $want or newer is required, found $version"
}

adapter_is_policy_path() {
  [[ "$1" =~ (^|/)(AGENTS\.md|AGENTS\.override\.md)$|^\.codex/|^\.agents/ ]] || is_standards_path "$1"
}

adapter_context_paths() {
  local paths=() p peer q shadowed listing
  # return, not exit: the caller cleans up its workspace on failure. The caller's `||` disables errexit here,
  # so a failed reopen of the listing is checked explicitly rather than read as no policy.
  listing="$(nul_capture restored_policy_paths "$1" "$2")" || return 1
  # shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
  { rm -f "$listing"; while IFS= read -r -d '' p; do paths+=("$p"); done; } < "$listing" || { rm -f "$listing"; return 1; }
  [ "${#paths[@]}" -gt 0 ] || return 0
  for p in "${paths[@]}"; do
    if is_standards_path "$p"; then printf '%s\0' "$p" || return 1; continue; fi
    case "$p" in
      .agents/skills/*/SKILL.md) printf '%s\0' "$p" || return 1 ;;
      AGENTS.override.md|*/AGENTS.override.md) printf '%s\0' "$p" || return 1 ;;
      AGENTS.md|*/AGENTS.md)
        peer="${p%AGENTS.md}AGENTS.override.md"
        shadowed=""
        for q in "${paths[@]}"; do
          if [ "$q" = "$peer" ]; then shadowed=1; break; fi
        done
        [ -n "$shadowed" ] || printf '%s\0' "$p" || return 1
        ;;
    esac
  done
}

# A selected Codex skill body (CO5): listed in the manifest's skill index rather than read unconditionally.
adapter_is_skill_path() {
  case "$1" in .agents/skills/*/SKILL.md) return 0;; esac
  return 1
}

adapter_build_command() {
  local prompt="$1" level="$2"
  case "$level" in ''|low|medium|high|xhigh) ;; *) die 2 "LEVEL must be one of low|medium|high|xhigh, got '$level'";; esac
  ADAPTER_COMMAND=(
    codex exec
    --json --ephemeral --ignore-user-config --ignore-rules
    --sandbox read-only --color never --strict-config
    -c 'approval_policy="never"'
    -c 'project_doc_max_bytes=0'
    -c 'skills.include_instructions=false'
    --disable multi_agent
    --disable apps
    --disable browser_use
    --disable in_app_browser
    --disable computer_use
    --disable image_generation
    --disable hooks
    --disable plugins
    --disable skill_search
    --disable goals
  )
  [ -n "$level" ] && ADAPTER_COMMAND+=(-c "model_reasoning_effort=\"$level\"")
  ADAPTER_COMMAND+=("$prompt")
  # CO10: the budget ($3) and turn limit ($4) have no Codex flag. The notice goes to the command's own stderr, not
  # the runner stderr file, where later runner output could push it out of stderr_tail; the relay footer is the
  # durable signal.
  printf '%s\n' 'review-pr: REVIEW_PR_BUDGET and REVIEW_PR_MAX_TURNS are not enforced by the codex runner; spend is bounded only by REVIEW_PR_TIMEOUT' >&2
  return 0
}

# Streams the JSONL so memory does not grow with the number of records: it is bounded by the largest record plus
# the last completed agent_message and at most 20 error texts (each at most 16384 characters) plus a count of the rest.
# Dropped errors still make the status "error". A malformed line stays fatal: jq exits nonzero and writes nothing.
# A completed status also requires turn.completed after the selected final agent_message.
adapter_normalize() {
  local raw="$1" child_exit="$2" output="$3" version
  version="$(codex --version 2>/dev/null | awk '{print $2}')" || version=""
  jq -n --arg version "$version" --argjson child_exit "$child_exit" --argjson cap 20 --argjson maxlen 16384 '
    def clip: "...[truncated]" as $m | if length > $maxlen then .[0:($maxlen - ($m | length))] + $m else . end;
    reduce inputs as $e ({message: null, completed: false, errors: [], count: 0};
      if $e.type == "item.completed" and $e.item.type == "agent_message" then
        .message = $e.item.text
        | .completed = false
      elif $e.type == "turn.completed" and .message != null then
        .completed = true
      else
        ([$e
          | if .type == "error" then
              (.message // (if (.error | type) == "object" then .error.message else .error end) // "Codex error")
            elif .type == "turn.failed" then
              ((if (.error | type) == "object" then (.error.message // (.error | tostring)) else .error end) // "Codex turn failed")
            else empty
            end][0]) as $text
        | if $text == null then . else
            .count += 1
            | if (.errors | length) < $cap then .errors += [($text | tostring | clip)] else . end
          end
      end)
    | . as $s
    | ($s.errors + (if $s.count > $cap then ["\($s.count - $cap) more Codex errors omitted"] else [] end)) as $errors
    | {
        engine: "codex",
        engine_version: (if ($version | length) > 0 then $version else null end),
        status: (if $child_exit != 0 or $s.count > 0 or $s.message == null or $s.completed != true then "error" else "completed" end),
        result: ($s.message // ""),
        duration_ms: null,
        cost_usd: null,
        subtype: null,
        errors: $errors,
        denials: []
      }
  ' "$raw" > "$output"
}
