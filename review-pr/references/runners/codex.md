# Codex runner adapter

The Codex adapter runs the shared review workflow through the Codex CLI.

The generic security and result requirements have their only normative definitions in [the runner adapter contract](../runner-contract.md).

## Prerequisites

- CO1: The adapter requires Codex CLI 0.151.0 or newer.
- CO2: The supported review levels are `low`, `medium`, `high`, and `xhigh`.

## Policy isolation

- CO3: `AGENTS.md`, `AGENTS.override.md`, `.agents/`, `.codex/`, and RC14's standards documents with RC17's includes are reviewer-policy paths restored from the base commit, and subdirectory `REVIEW.md` files are isolated and selected per RC18.
- CO4: `.codex/` is removed after restoration because it can contain executable runner configuration and rules.
- CO5: For each directory, `AGENTS.override.md` takes precedence over `AGENTS.md`, and the selected instruction file plus RC14's standards documents with RC17's includes, RC18's scoped `REVIEW.md` files and Codex skill instructions are the adapter's passive-context selection, listed in the policy manifest per RC8; skill bodies under `.agents/skills/` are its skill index.

## Child controls

- CO6: The child runs through `codex exec` with JSONL output, ephemeral sessions, ignored user configuration, ignored execution rules, strict configuration parsing, and the read-only sandbox.
- CO7: Approval is disabled, project instruction auto-discovery is disabled, the native skill catalog is withheld from the child's instructions (`skills.include_instructions=false`), and the adapter disables multi-agent, app, browser, computer-use, image-generation, hook, plugin, skill-search, and goal features.
- CO8: The Codex shell remains available for read-only evidence inspection, and its filesystem reads are not technically confined to the checkout and private evidence directory.
  The read-only sandbox bounds writes, not reads: text in a hostile pull request can steer the child into reading any file the reviewing user can read, such as credentials or other repositories, and that content is sent to OpenAI and can appear in the review.
  Codex permission profiles can confine shell reads, but they are a beta feature and the adapter does not use them yet; see [issue #20](https://github.com/briandconnelly/skill-review-pr/issues/20).
  Prefer the `claude` runner for pull requests from untrusted authors.
- CO9: An optional review level maps to `model_reasoning_effort`.
- CO10: Codex CLI does not expose stable budget or turn-limit flags, so `REVIEW_PR_BUDGET` and `REVIEW_PR_MAX_TURNS` are accepted by the shared interface but are not enforced by this adapter; spend is bounded only by `REVIEW_PR_TIMEOUT`.
  The adapter prints a notice saying so on the command's stderr before the child starts, and the relay footer states it for every `codex` run.
- CO13: The child is given no skill names or descriptions of its own: skills reach it only through the policy manifest.
  Without CO7's catalog switch, Codex gives the child the names and descriptions of the checkout's `.agents/skills/` skills, the reviewer's user-global skills under `$CODEX_HOME/skills/`, and its bundled system skills, despite the skill-search switch and ignored user configuration.
  The switch withholds the catalog only; skill files stay readable under CO8, and `CODEX_HOME` is not relocated because Codex rotates OAuth refresh tokens in the `auth.json` it reads.
  Observed on codex-cli 0.166.0 with `bash review-pr/tests/native-skill-discovery-probe.sh codex`, whose unrestricted control did list the probe skill and user-global skills; whether skill bodies are injected is untested.

## Output mapping

- CO11: The final completed `agent_message` maps to the result text, while `error` and `turn.failed` events map to normalized errors.
  The output is read as a stream: only the last message is kept, the list holds at most 20 errors of at most 16384 characters each, truncation marker included, followed by a count of the omitted ones, any error event still makes the status `error`, and a malformed line fails normalization.
  Memory no longer grows with the number of records, but jq still parses each record whole, so it is bounded by the largest record.
  The native output file itself is not size-capped; its growth is bounded by the timeout.
- CO12: Codex CLI does not expose a stable permission-denial event, so the normalized `denials` field is always empty for this adapter.

## Verification

Run `bash review-pr/tests/codex-adapter-test.sh` for the offline adapter interface and output-mapping gate.

Run `bash review-pr/tests/codex-hostile-fixture-test.sh` for the runner-backed tool and policy-isolation gate.

Replay the committed [review-quality gate](https://github.com/briandconnelly/skill-review-pr/blob/dev/review-pr/tests/lens-rubric.md) evidence with `python3 review-pr/tests/score-lens.py review-pr/tests/evidence/lens/cases/legacy/codex/baseline --gate`; the rubric describes collecting a new snapshot.

Run `REVIEW_PR_RUNNER=codex bash review-pr/tests/checkout-pr-test.sh` for the authenticated GitHub checkout gate.

The command-line controls are based on OpenAI's [non-interactive mode](https://learn.chatgpt.com/docs/non-interactive-mode), [sandboxing](https://learn.chatgpt.com/docs/sandboxing), and [AGENTS.md](https://learn.chatgpt.com/docs/agent-configuration/agents-md) documentation.
