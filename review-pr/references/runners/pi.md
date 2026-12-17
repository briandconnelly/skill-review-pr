# Pi runner adapter

The pi adapter runs the shared review workflow through the pi coding agent CLI.

The generic security and result requirements have their only normative definitions in [the runner adapter contract](../runner-contract.md).

## Prerequisites

- PI1: The adapter requires pi 1.8.0 or newer.
  Its model listing also needs `pgrep` to stop the listing's descendants, beside the `pgrep` and `pkill` every runner needs.
- PI2: The supported review levels are `low`, `medium`, and `high`, passed to pi as `--thinking`.
  `xhigh` and `max` are refused before any spend: pi clamps them to what the model supports without saying so, its model listing says only whether a model thinks, and PI10 would then discard the paid review.

## Policy isolation

- PI3: `AGENTS.md`, `AGENTS.override.md`, `CLAUDE.md`, `.pi/`, `.agents/`, and RC14's standards documents with RC17's includes are reviewer-policy paths restored from the base commit, and subdirectory `REVIEW.md` files are isolated and selected per RC18.
  For each directory, `AGENTS.override.md` takes precedence over `AGENTS.md`, which takes precedence over `CLAUDE.md`, and the selected file plus RC14's standards documents with RC17's includes and RC18's scoped `REVIEW.md` files are the adapter's passive-context selection, listed in the policy manifest per RC8.
  Upper-case variants such as `AGENTS.MD` and `CLAUDE.MD` are not selected.
- PI4: `.pi/` is removed after restoration, because it can hold extensions, settings, and prompt commands.
  The child runs with a private agent directory created for the run (`--agent-dir` and `PI_CODING_AGENT_DIR`), which receives copies of only `auth.json` and `models.json` from the reviewer's pi agent directory (`PI_CODING_AGENT_DIR`, else `~/.pi/agent`).
  pi reads the agent directory's `APPEND_SYSTEM.md` even with every discovery flag off, so the reviewer's own agent directory is never used directly.
  `adapter_cleanup` removes the private agent directory on every exit path, including a refused model and `REVIEW_PR_KEEP=1`, so a kept scratch directory holds no copied credentials.
- PI5: Skill bodies under `.agents/skills/` are the adapter's skill index.

### Known shortcomings of the policy scope

- `.pi/skills/` and pi's project system prompts (`.pi/SYSTEM.md`, `.pi/APPEND_SYSTEM.md`) never reach the child, because PI4 removes `.pi/`.
  A repository whose review guidance lives only there is reviewed without it.
- The child runs with pi's own discovery disabled, so the policy manifest is the only path by which repository guidance reaches it.
- A pull request that changes `.pi/` still reports the change in `policy_changes`, because `.pi/` remains a policy root.
- Supporting `.pi/skills/` and project system prompts would need a tested split between passive and executable files inside `.pi/`; it is deferred until there is demand for it.

## Child controls

- PI6: `REVIEW_PR_PI_MODEL` must name the model as an exact `provider/id` that `pi --list-models` lists, without a `:level` suffix, and a review level is refused for a model whose listing reports no thinking support.
  pi otherwise resolves models fuzzily, sends an unknown id as a custom model, and clamps or drops an unsupported thinking level, all with exit status 0.
  The listing runs before the review watchdog starts, so it has closed standard input and its own limit, `REVIEW_PR_PI_LIST_TIMEOUT` seconds (default 60).
- PI7: The child runs through `pi --print --mode json` with `--offline`, `--no-session`, `--no-approve`, `--no-context-files`, `--no-skills`, `--no-extensions`, `--no-mcp`, `--no-prompt-templates`, `--no-themes`, and the tool allowlist `read,grep,find,ls`, so it has no shell, edit, or write tool.
  Standard input is `/dev/null`; with standard input left open, `pi --print` waits on it.
- PI8: pi has no OS sandbox, and its read tools are not technically confined to the checkout and private evidence directory.
  Text in a hostile pull request can steer the child into reading any file the reviewing user can read, including the copied credentials, and that content is sent to the model's provider and can appear in the review.
  RC3 is met for pi under this reading: the child may make its own inference requests to the provider the model's `provider/id` prefix names (or the endpoint `models.json` sets for it) and may write private startup state inside the private agent directory; it has no tool that can modify files, start processes, or reach the network.
  At startup pi renames a checkout's `.pi/commands/` to `.pi/prompts/` even with `--no-approve`; PI4 removes `.pi/` before the child starts, so the checkout is not changed.
  `models.json` keys whose values start with `!` are run as commands by pi to resolve credentials; they come from the reviewer's own configuration, never from the pull request.
  Prefer the `claude` runner for pull requests from untrusted authors.
- PI9: pi has no budget or turn-limit flag, so `REVIEW_PR_BUDGET` and `REVIEW_PR_MAX_TURNS` are accepted by the shared interface but are not enforced by this adapter; spend is bounded only by `REVIEW_PR_TIMEOUT`.
  The adapter prints a notice saying so on the command's stderr before the child starts.
- PI12: Copying `auth.json` means an OAuth provider that rotates its refresh token during the run leaves the reviewer's own copy holding the old token, which can sign the reviewer out of that provider; API-key credentials are unaffected.
- PI14: pi's diagnostics are never copied into the review: a failed or timed-out `pi --list-models` preflight reports only its exit status or timeout, and an assistant error reports only a fixed message.
  pi prints provider errors as free text that can carry credentials from the reviewer's own configuration (URL userinfo, tokens, quoted keys), and no redaction pattern covers every format, so the reviewer reruns `pi --list-models`, or reruns the review with `REVIEW_PR_KEEP` set and reads the native output it keeps to see why.
- PI13: The child is given no skill names or descriptions of its own: skills reach it only through the policy manifest.
  Observed on pi 1.8.0 with `bash review-pr/tests/native-skill-discovery-probe.sh pi` and `openrouter/moonshotai/kimi-k3`, whose control with pi's defaults did list the probe skill and a user-global skill; `pi-hostile-fixture-test.sh` checks the adapter's half of it without a model: the system prompt pi sends names no skill from the checkout, the agent directory, or a throwaway `HOME`'s `~/.agents/skills`, which pi discovers on its own.

## Output mapping

- PI10: pi exits 0 when it gives up on a provider failure, so status comes from the event stream, not the exit status.
  The run is `completed` only when an `agent_end` after the last assistant message has an explicit `willRetry: false` and the last assistant `message_end` has `stopReason: "stop"`, non-empty text, and the requested `provider`, `model`, and, when a level was given, `thinkingLevel`.
  A run that recovers through pi's automatic retry (`auto_retry_end` with `success: true`) is completed; a `length` stop, an exhausted retry, a truncated stream, or a model or level mismatch is an error, and partial text from a failed message is never the result.
  Each assistant error maps to the fixed normalized error `pi provider error (message withheld: it can carry credentials)` (PI14), at most 20 followed by a count of the omitted ones, and a malformed line fails normalization.
  `cost_usd` sums the priced usage of assistant messages and is null when pi reports no price, because an unpriced model reports a total of 0.
  `subtype` is the final assistant `stopReason`.
  jq parses each record whole, and pi's `agent_end` record carries the run's full message list, so memory is bounded by the run's transcript size.
- PI11: pi does not expose a permission-denial event, so the normalized `denials` field is always empty for this adapter.

## Verification

Run `bash review-pr/tests/pi-adapter-test.sh` for the offline adapter interface and output-mapping gate; its event fixtures were recorded from pi 1.8.0 against a local stub provider.

Run `bash review-pr/tests/pi-hostile-fixture-test.sh` for the runner-backed tool and policy-isolation gate.
`prek` runs it on every change to the adapter, its reference, or the scripts it exercises, and treats its exit-77 skip on a machine without pi as a pass of the hook, not of the gate.
It runs the installed pi against a scripted local provider, so its tool calls are deterministic and it spends nothing: it checks that the base policy files are on disk and readable through the read tool (the stub scripts the read, so this says nothing about whether a model following the lens reads them), that pi's own discovery adds nothing to the system prompt, and that scripted `write`, `edit`, and `bash` calls fail, each against a known positive with that tool granted.
The network check is a `bash` call too, so it covers the same property as the bash probe: pi has no fetch tool of its own, and `--tools` withholds bash.
The other isolation flags (`--no-approve`, `--offline`, `--no-session`, `--no-extensions`, `--no-mcp`, `--no-prompt-templates`, `--no-themes`) are redundant with the private agent directory and the deleted `.pi/`, so this gate cannot see their removal; `pi-adapter-test.sh` checks that the command carries them.

Replay the committed [review-quality gate](https://github.com/briandconnelly/skill-review-pr/blob/dev/review-pr/tests/lens-rubric.md) evidence with `python3 review-pr/tests/score-lens.py review-pr/tests/evidence/lens/cases/skill-only-rule/pi/candidate --gate --require-recall`; it was collected with `openrouter/moonshotai/kimi-k3`, which its `run-config.json` records, and the rubric describes collecting a new snapshot.
It is one case on one model, and says nothing about other `REVIEW_PR_PI_MODEL` values.

Run `REVIEW_PR_RUNNER=pi bash review-pr/tests/checkout-pr-test.sh` for the authenticated GitHub checkout gate.
