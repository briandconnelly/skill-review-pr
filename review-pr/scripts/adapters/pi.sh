#!/usr/bin/env bash
# Implements references/runners/pi.md.

# shellcheck disable=SC2034 # Consumed by isolate-policy.sh after this adapter is sourced.
ADAPTER_POLICY_ROOTS=(.pi .agents)
# shellcheck disable=SC2034 # Consumed by isolate-policy.sh after this adapter is sourced.
ADAPTER_ALWAYS_REMOVE=(.pi)

# PI2: the review levels this adapter accepts. pi clamps xhigh and max to what the model supports, and its listing
# says only whether a model thinks, so those levels would run a paid review that PI10 then has to discard.
PI_LEVELS='low|medium|high'

adapter_check() {
  need_cmd pi
  need_cmd pgrep # pi_kill_tree
  local version want=1.8.0
  version="$(pi --version 2>/dev/null | awk 'NR == 1 { print $NF }')" || die 3 "cannot run 'pi --version'"
  valid_semver "$version" || die 3 "cannot parse pi version: ${version:-empty}"
  semver_at_least "$version" "$want" || die 3 "pi $want or newer is required, found $version"
  pi_model >/dev/null
}

# PI6: an exact provider/id, never a fuzzy pattern or a :level suffix.
pi_model() {
  local model="${REVIEW_PR_PI_MODEL:-}"
  [ -n "$model" ] || die 3 "REVIEW_PR_PI_MODEL must name the model as an exact provider/id"
  [[ "$model" =~ ^[A-Za-z0-9._-]+/[^[:space:]]+$ ]] || die 2 "REVIEW_PR_PI_MODEL must be an exact provider/id, got '$model'"
  [[ "$model" =~ :(off|minimal|low|medium|high|xhigh|max)$ ]] \
    && die 2 "REVIEW_PR_PI_MODEL must not carry a thinking-level suffix; pass the review level instead, got '$model'"
  printf '%s\n' "$model"
}

adapter_is_policy_path() {
  [[ "$1" =~ (^|/)(AGENTS\.md|AGENTS\.override\.md|CLAUDE\.md)$|^\.pi/|^\.agents/ ]] || is_standards_path "$1"
}

# PI3: a context file's precedence within its directory; 0 is not a context file.
pi_context_rank() {
  case "$1" in
    AGENTS.override.md|*/AGENTS.override.md) echo 1 ;;
    AGENTS.md|*/AGENTS.md) echo 2 ;;
    CLAUDE.md|*/CLAUDE.md) echo 3 ;;
    *) echo 0 ;;
  esac
}

# PI3: per directory, AGENTS.override.md shadows AGENTS.md, which shadows CLAUDE.md.
adapter_context_paths() {
  local paths=() p q dir qdir rank qrank shadowed listing
  listing="$(nul_capture restored_policy_paths "$1" "$2")" || return 1
  # shellcheck disable=SC2094 # Unlinking the open listing is deliberate.
  { rm -f "$listing"; while IFS= read -r -d '' p; do paths+=("$p"); done; } < "$listing" || { rm -f "$listing"; return 1; }
  [ "${#paths[@]}" -gt 0 ] || return 0
  for p in "${paths[@]}"; do
    if is_standards_path "$p"; then printf '%s\0' "$p" || return 1; continue; fi
    case "$p" in .agents/skills/*/SKILL.md) printf '%s\0' "$p" || return 1; continue ;; esac
    rank="$(pi_context_rank "$p")"
    if [ "$rank" = 0 ]; then continue; fi
    # Parameter expansion, not command substitution, so a directory name ending in a newline is kept whole.
    case "$p" in */*) dir="${p%/*}/" ;; *) dir="" ;; esac
    shadowed=""
    for q in "${paths[@]}"; do
      case "$q" in */*) qdir="${q%/*}/" ;; *) qdir="" ;; esac
      if [ "$qdir" != "$dir" ]; then continue; fi
      qrank="$(pi_context_rank "$q")"
      if [ "$qrank" != 0 ] && [ "$qrank" -lt "$rank" ]; then shadowed=1; break; fi
    done
    if [ -z "$shadowed" ]; then printf '%s\0' "$p" || return 1; fi
  done
  return 0
}

# A selected skill body (PI5): listed in the manifest's skill index rather than read unconditionally.
adapter_is_skill_path() {
  case "$1" in .agents/skills/*/SKILL.md) return 0;; esac
  return 1
}

# PI4: a private agent directory holding only the reviewer's credentials and provider definitions.
pi_prepare_agent_dir() {
  local agent="$1" src="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}" f
  { rm -rf "$agent" && mkdir -m 700 "$agent"; } || die 1 "cannot create pi agent directory: $agent"
  for f in auth.json models.json; do
    if [ -f "$src/$f" ]; then
      { cp "$src/$f" "$agent/$f" && chmod 600 "$agent/$f"; } || die 1 "cannot copy pi $f into the private agent directory"
    fi
  done
}

# Signals PID and every descendant, children first, so a credential helper that pi started from models.json does not
# outlive a killed listing.
pi_kill_tree() { # pi_kill_tree SIGNAL PID
  local child
  for child in $(pgrep -P "$2" 2>/dev/null); do pi_kill_tree "$1" "$child"; done
  kill "-$1" "$2" 2>/dev/null || true
}

# PI6: list pi's models with closed stdin, bounded by REVIEW_PR_PI_LIST_TIMEOUT seconds (default 60), because it runs
# before the review watchdog starts. Writing to a file, not a pipe, also lets pi finish however long the listing is.
pi_list_models() { # pi_list_models AGENT_DIR OUTPUT STDERR
  local limit="${REVIEW_PR_PI_LIST_TIMEOUT:-60}" pid ticks=0
  [[ "$limit" =~ ^[1-9][0-9]*$ ]] || die 2 "REVIEW_PR_PI_LIST_TIMEOUT must be a positive integer, got '$limit'"
  PI_CODING_AGENT_DIR="$1" pi --agent-dir "$1" --offline --list-models < /dev/null > "$2" 2>"$3" &
  pid=$!
  # Recorded so adapter_cleanup can kill it if the caller is interrupted mid-listing.
  PI_LIST_PID="$pid"
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$ticks" -ge $((limit * 10)) ]; then
      # TERM, then KILL after two seconds, so a pi that ignores TERM cannot hold the wait open.
      pi_kill_tree TERM "$pid"
      ticks=0
      while kill -0 "$pid" 2>/dev/null && [ "$ticks" -lt 20 ]; do sleep 0.1; ticks=$((ticks + 1)); done
      pi_kill_tree KILL "$pid"
      wait "$pid" 2>/dev/null || true
      PI_LIST_PID=""
      return 124
    fi
    sleep 0.1
    ticks=$((ticks + 1))
  done
  local rc=0
  wait "$pid" || rc=$?
  PI_LIST_PID=""
  return "$rc"
}

# Return one bounded, single-line diagnostic without copying inline credentials into the error message.
pi_models_stderr() { # pi_models_stderr STDERR
  [ -f "$1" ] || return 0
  LC_ALL=C head -c 16384 "$1" | LC_ALL=C tr '[:cntrl:]' ' ' | LC_ALL=C awk '
    # Case-insensitive bracket pattern, since POSIX awk has no IGNORECASE.
    function ci(word,   i, c, out) {
      out = ""
      for (i = 1; i <= length(word); i++) {
        c = substr(word, i, 1)
        out = out (c ~ /[a-z]/ ? "[" c toupper(c) "]" : c)
      }
      return out
    }
    BEGIN {
      # Any key that names a credential, quoted or not, with = or : before its value.
      key = "\"?[A-Za-z0-9_.-]*(" ci("token") "|" ci("passw") "[A-Za-z]*|" ci("secret") "|" ci("api") "[-_]?" ci("key") "|" \
        ci("access") "[-_]?" ci("key") "|" ci("credential") "[A-Za-z]*|" ci("auth") "[A-Za-z]*)[A-Za-z0-9_.-]*\"?[[:space:]]*[:=][[:space:]]*"
      # The whole value: a quoted string, escapes included, or a run up to a delimiter.
      quoted = key "\"([^\"\\\\]|\\\\.)*\"?"
      bare = key "[^\",[:space:]}]+"
    }
    {
      gsub(/[Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn][[:space:]]*:[[:space:]]*[^[:space:]]+([[:space:]]+[^[:space:]]+)?/, "Authorization: [REDACTED]")
      gsub(/[Bb][Ee][Aa][Rr][Ee][Rr][[:space:]]+[^[:space:]]+/, "Bearer [REDACTED]")
      gsub(quoted, "[REDACTED]")
      gsub(bare, "[REDACTED]")
      gsub(/sk-[A-Za-z0-9._-]+/, "sk-[REDACTED]")
      gsub(/[[:space:]]+/, " ")
      sub(/^ /, "")
      sub(/ $/, "")
      if (length($0) > 384) printf "%s...", substr($0, 1, 381)
      else printf "%s", $0
    }
  '
}

# PI4: the copied credentials never outlive the run, even when the scratch directory is kept.
adapter_cleanup() { # adapter_cleanup EVIDENCE_DIR
  # An interrupted preflight leaves its model listing running; it must not outlive the run.
  if [ -n "${PI_LIST_PID:-}" ]; then pi_kill_tree KILL "$PI_LIST_PID"; PI_LIST_PID=""; fi
  rm -rf "$1/pi-agent" "$1/pi-models.txt" "$1/pi-models.stderr"
}

adapter_build_command() {
  local prompt="$1" level="$2" budget="$3" turns="$4" evidence_dir="$5" model agent row diagnostic
  case "$level" in '') ;; low|medium|high) ;; *) die 2 "LEVEL must be one of ${PI_LEVELS}, got '$level'";; esac
  model="$(pi_model)"
  agent="$evidence_dir/pi-agent"
  pi_prepare_agent_dir "$agent"
  # PI6: refuse a model pi does not list exactly, and a level on a model without thinking support.
  local rc=0
  pi_list_models "$agent" "$evidence_dir/pi-models.txt" "$evidence_dir/pi-models.stderr" || rc=$?
  if [ "$rc" = 124 ]; then
    diagnostic="$(pi_models_stderr "$evidence_dir/pi-models.stderr")"
    adapter_cleanup "$evidence_dir"
    die 3 "'pi --list-models' did not finish within ${REVIEW_PR_PI_LIST_TIMEOUT:-60}s${diagnostic:+: $diagnostic}"
  fi
  # Any other failure is a failed preflight too, even when the listing printed the model's row first.
  if [ "$rc" != 0 ]; then
    diagnostic="$(pi_models_stderr "$evidence_dir/pi-models.stderr")"
    adapter_cleanup "$evidence_dir"
    die 3 "'pi --list-models' failed with exit status $rc${diagnostic:+: $diagnostic}"
  fi
  row="$(awk -v want="$model" 'NR > 1 && !found && ($1 "/" $2) == want { thinking = $5; found = 1 }
        END { if (!found) exit 1; print thinking }' "$evidence_dir/pi-models.txt")" \
    || { adapter_cleanup "$evidence_dir"; die 3 "pi does not list REVIEW_PR_PI_MODEL '$model' exactly; see 'pi --list-models'"; }
  [ -z "$level" ] || [ "$row" = yes ] || { adapter_cleanup "$evidence_dir"; die 3 "pi model '$model' does not support thinking, so review level '$level' cannot be honored"; }
  PI_REQUESTED_MODEL="$model"
  PI_REQUESTED_LEVEL="$level"
  # shellcheck disable=SC2054 # read,grep,find,ls is one comma-separated pi argument.
  ADAPTER_COMMAND=(
    env "PI_CODING_AGENT_DIR=$agent" PI_OFFLINE=1
    pi --agent-dir "$agent"
    --print --mode json --offline --no-session --no-approve
    --no-context-files --no-skills --no-extensions --no-mcp --no-prompt-templates --no-themes
    --tools read,grep,find,ls
    --model "$model"
  )
  [ -n "$level" ] && ADAPTER_COMMAND+=(--thinking "$level")
  ADAPTER_COMMAND+=(-- "$prompt")
  # PI9: pi has no budget or turn-limit flag.
  printf '%s\n' 'review-pr: REVIEW_PR_BUDGET and REVIEW_PR_MAX_TURNS are not enforced by the pi runner; spend is bounded only by REVIEW_PR_TIMEOUT' >&2
  return 0
}

# PI10: success needs a final, non-retrying agent_end whose last assistant message stopped normally with text,
# on the requested provider/model and thinking level. pi exits 0 on provider failure, so the exit is not enough.
adapter_normalize() {
  local raw="$1" child_exit="$2" output="$3" version
  version="$(pi --version 2>/dev/null | awk 'NR == 1 { print $NF }')" || version=""
  jq -n --arg version "$version" --argjson child_exit "$child_exit" --argjson cap 20 --argjson maxlen 16384 \
    --arg model "${PI_REQUESTED_MODEL:-${REVIEW_PR_PI_MODEL:-}}" --arg level "${PI_REQUESTED_LEVEL:-}" '
    def clip: "...[truncated]" as $m | if length > $maxlen then .[0:($maxlen - ($m | length))] + $m else . end;
    reduce inputs as $e ({last: null, ended: false, retry: false, errors: [], count: 0, cost: null};
      if $e.type == "message_end" and ($e.message.role // "") == "assistant" then
        .ended = false
        | .last = ($e.message | {stopReason, errorMessage, provider, model, thinkingLevel,
                               text: ([.content[]? | select(.type == "text") | .text] | join(""))})
        # An unpriced model reports total 0 with totalFromProvider false: unknown, not free.
        | ($e.message.usage.cost // {}) as $c
        | .cost = (if ($c.total | type) == "number" and ($c.total > 0 or $c.totalFromProvider == true)
                   then (.cost // 0) + $c.total else .cost end)
        | if $e.message.stopReason == "error" then
            .count += 1 | if (.errors | length) < $cap then .errors += [(($e.message.errorMessage // "pi provider error") | tostring | clip)] else . end
          else . end
      # Only an explicit false ends the run: a missing or non-boolean willRetry is not a completion.
      elif $e.type == "agent_end" then .ended = true | .retry = ($e.willRetry != false)
      elif $e.type == "auto_retry_end" and $e.success == true then .errors = [] | .count = 0
      else . end)
    | . as $s
    | ($s.last) as $l
    | ([ if $child_exit != 0 then "pi exited with status \($child_exit)" else empty end,
         if ($s.ended | not) or $s.retry then "pi did not finish its run" else empty end,
         if $l == null then "pi produced no assistant message" else empty end,
         if $l != null and $l.stopReason == "stop" and ($l.text | length) == 0 then "pi gave an empty final answer"
         elif $l != null and $l.stopReason == "length" then "pi stopped at the output length limit"
         elif $l != null and ($l.stopReason | IN("stop", "error", "length") | not) then "pi ended on stop reason \($l.stopReason // "none"), not a final answer"
         else empty end,
         if $l != null and ($l.provider + "/" + $l.model) != $model then "pi ran \($l.provider)/\($l.model), not the requested \($model)" else empty end,
         if $l != null and $level != "" and $l.thinkingLevel != $level then "pi ran thinking level \($l.thinkingLevel), not the requested \($level)" else empty end
       ]) as $problems
    | ($s.errors + (if $s.count > $cap then ["\($s.count - $cap) more pi errors omitted"] else [] end) + $problems) as $errors
    | ($l != null and $l.stopReason == "stop" and ($l.text | length) > 0 and ($errors | length) == 0) as $ok
    | {
        engine: "pi",
        engine_version: (if ($version | length) > 0 then $version else null end),
        status: (if $ok then "completed" else "error" end),
        result: (if $ok then $l.text else "" end),
        duration_ms: null,
        cost_usd: $s.cost,
        subtype: ($l.stopReason // null),
        errors: $errors,
        denials: []
      }
  ' "$raw" > "$output"
}
