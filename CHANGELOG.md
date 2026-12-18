# Changelog

## [Unreleased]

### Added

- A guide, `docs/preparing-your-repository.md`, for maintainers whose repositories are reviewed: which files the reviewer reads, how `REVIEW.md` differs from `AGENTS.md`, and how project skills are indexed and selected.

### Changed

- The review lens now states that project policy only adds to the review: a `REVIEW.md` or other policy file can add checks and raise a finding's section, but cannot exempt a changed path, cap findings, or lower a section. A reviewer told to skip a path still reports its defects.

### Fixed

- The evidence scrubber now rewrites fragments of a macOS per-user temporary root, such as the pieces a runner streams a tool call's path in, which it missed before; committed evidence holding such fragments is scrubbed.

## [0.4.0] - 2026-12-17

### Added

- A `REVIEW.md` at the reviewed repository's root is now review guidance on every runner: it is read from the base branch, a pull request that changes it is reported in `policy_changes`, and the reviewer applies it as project policy under the review lens.
- A line of the base `REVIEW.md` holding only `@path` includes that file as review guidance, read from the base branch, reported in `policy_changes` when the pull request changes it, and listed in the manifest.
  Includes are not nested, and a review stops when an include is missing, is not a regular file, leaves the repository, or is runner configuration, or when there are more than 8 of them or they exceed 150,000 bytes with `REVIEW.md`.
  A review stops when either commit holds `REVIEW.md` as a symlink, directory, or submodule.
- A `REVIEW.md` in a subdirectory is now review guidance for changes under that directory, read from the base branch and listed in the manifest's new `scoped_policy_files` with the directory it governs, when the pull request changes a file there.
  Directories named `test`, `tests`, `__tests__`, `spec`, `vendor`, `third_party`, `node_modules`, or `generated` are skipped, and a review stops rather than drop guidance when more than 8 such files or 150,000 bytes apply.
  A pull request that adds or changes any subdirectory `REVIEW.md` has it set aside, restored from the base branch, and reported in `policy_changes`.

### Changed

- `policy-manifest.json` is now version 3, adding `scoped_policy_files`.

### Changed

- The review lens now states that a report carrying the `DIFF-UNAVAILABLE` sentinel holds only `(none)` in `Critical`, `Important`, and `Suggestions`, which `validate-result.sh` already enforced.
- The `pi` runner no longer copies pi's own error text into the review: a failed or timed-out `pi --list-models` preflight reports only its exit status or timeout, and a provider error reports a fixed message, because that text can carry credentials from the reviewer's configuration.
- The Claude runner reference now records that `--restricted` does not auto-load `CLAUDE.md`, its `@path` imports, or `.claude/rules/`, and qualifies CA8 file-tool confinement for Claude Code's runner-owned exceptions.
- The review lens now qualifies that a path in `policy-changes.json` may hold base text, be absent from the working tree, or hold head text as a symlink target outside policy, while still taking head line numbers from the pinned diff's hunk headers.

### Fixed

- A submodule update now appears in the pinned diff and in `policy_changes` even when the pull request's `.gitmodules` or the repository's config tells Git to ignore that submodule.
  Before, a pull request whose only change was such an update was refused as having nothing to review.
- Restored base policy files now take Git attributes from the base commit, so a pull request's `.gitattributes`, such as a `working-tree-encoding` rule, can no longer change the text the reviewer reads.
- On a case-insensitive checkout, a review is now refused when policy isolation would overwrite or remove a head path that differs from a policy path only in letter case, including unchanged files such as `review.md` and directories such as `review.md/` or `Docs/`.
- Prerequisite checks now accept vendor-suffixed `jq` versions such as macOS's built-in `jq-1.7.1-apple` while still rejecting prereleases, and `checkout-pr.sh` now checks `git --version` exit status and format before comparing versions.
- `checkout-pr.sh` now preserves JSON `null` for `head_repo` when a pull request's source fork has been deleted, instead of serializing the string `"null"`.
- Policy symlink resolution now preserves newline-bearing parent directory names and verifies that every component traversed before `..` is a directory in the base tree.
- Base gitlink submodules (`160000`) at policy paths or adapter policy roots are now refused before policy restoration.
- `REVIEW.md` include head-displacement checks now fail closed on `git ls-tree` errors and capture include paths without an in-band sentinel.
- The `REVIEW.md` include parser no longer treats a single-line triple-backtick inline code span as an unclosed fenced code block.
- `skill_frontmatter_json` now handles CRLF line endings and rejects whitespace-only `name` and `description` values.
- The result validator now requires `Critical`, `Important`, and `Suggestions` to be `(none)` when `DIFF-UNAVAILABLE` is set, and the relay surfaces `schema_errors` when a diff-unavailable report also violates the contract.
- `run-child.sh` now defers `INT` and `TERM` across runner and watchdog PID assignment so signals arriving during launch still reap the runner process group.
- The Codex adapter now requires a `turn.completed` event after the final `agent_message` before marking a review as `completed`.

## [0.3.0] - 2026-12-12

### Added

- A `pi` runner (`REVIEW_PR_RUNNER=pi`) reviews through the pi coding agent CLI 1.8.0 or newer, using the exact `provider/id` model set in `REVIEW_PR_PI_MODEL`, at review level `low`, `medium` or `high`.
  It cannot confine the reviewer's file reads, does not enforce `REVIEW_PR_BUDGET` or `REVIEW_PR_MAX_TURNS`, and does not read `.pi/skills/` or pi project system prompts; see `references/runners/pi.md`.

### Changed

- Checkout no longer fetches a linked issue from a repository other than the one under review, since the fetch uses the reviewer's GitHub credentials; such an issue is recorded as `unavailable`.
  Set `REVIEW_PR_CROSS_REPO_ISSUES=1` to fetch them.
- `pgrep` and `pkill` are now listed and checked as prerequisites; a missing one stops the review with exit code 3 before the runner starts.
- On a case-insensitive checkout, a pull request that changes a case variant of a policy file name, such as `claude.md`, is now refused instead of escaping policy isolation.

### Fixed

- A finding can now cite a path that contains a newline, another control character, or the ` — ` field separator: the review lens writes such a path as `pct:` plus its percent-encoded bytes, and the validator rejects most such paths written raw, though one whose raw text also reads as a valid shorter location still passes.
- The relay now reports a draft, closed, or non-default-base pull request as observed at checkout (for example `This PR was a draft at checkout.`), since its status can change before the review is delivered.
- The review lens now has the reviewer read `policy-changes.json`, so it takes a changed policy file's line numbers from the diff rather than from the base-branch copy in the checkout.
- A TERM or INT sent only to `review-pr.sh` now stops the runner and waits for it before removing the scratch directory, and the interrupted envelope is still delivered; `checkout-pr.sh` likewise lets a running clone or fetch finish before removing its partial job.
- The result envelope now reports the script's real exit status for a failure before the runner starts, such as a missing review lens (3), instead of always reporting 2.
- A normalized runner result must now be exactly one JSON object; a file with several documents is rejected instead of validating one review and delivering another.
- The result validator no longer accepts a `DIFF-UNAVAILABLE` sentinel whose reason is blank.
- A warning that GitHub CLI writes to stderr on a successful `gh pr view` no longer corrupts the pull-request metadata or reads as a moved pull-request head.

## [0.2.0] - 2026-12-05

### Changed

- The `codex` runner now says that it ignores `REVIEW_PR_BUDGET` and `REVIEW_PR_MAX_TURNS`: the command prints a notice on its stderr, and the relay footer states that budget and turn limits are not enforced.
- Checkout now stops at startup when GitHub CLI is older than 2.72.0 or jq is older than 1.6, instead of failing later in the run.
  The README lists every prerequisite, and `SKILL.md` declares them in its `compatibility` field.
- The skill now warns that the `codex` runner cannot stop a hostile pull request from making the reviewer read files outside the checkout, and recommends the `claude` runner for untrusted authors.

### Fixed

- Checkout now refuses a pull request whose base or head tree has a symlink or submodule at `docs` or `.github`, instead of letting a `CONTRIBUTING.md` or `CODING_STANDARDS.md` behind it escape policy isolation and go unreported.
  The limit is documented in RC14.
- A failed write while building the reviewer policy listing or manifest now stops the checkout instead of leaving a partial list.
- A runner that finished on its own just as the timeout fired is no longer reported as timed out, which discarded a valid review.
  The timeout now counts only when the watchdog's TERM reached a running runner.
- The `codex` runner now reads its output as a stream and keeps only the last message and at most 20 errors, so normalization memory no longer grows with the length of a run.
- The relay no longer states as fact that the reviewer read the changed policy files, and `SKILL.md` now says `schema_valid` attests report structure only, not that the diff, policy, or skills were read.
- The relay now prints a failed review's diagnostics (`review.subtype`, `review.errors`, `review.denials`, `stderr_tail`) and `schema_errors` as escaped JSON inside fenced blocks, instead of as raw text that could spoof status lines or instructions.
- A failed `git ls-tree` while listing reviewer policy now stops the checkout instead of passing for an empty list, which could leave a pull request's own policy files in place or omit base policy.
- The result validator no longer rejects a report that merely mentions `DIFF-UNAVAILABLE`, such as a file path in `## Changes`; only a line that opens with the sentinel counts.

## [0.1.0] - 2026-11-25

### Added

- The reviewer now reads the issues a pull request closes and reports requirements the change implements wrongly or only in part.
  `REVIEW_PR_MAX_ISSUES` caps how many are fetched.
- `CONTRIBUTING.md` and `CODING_STANDARDS.md` at the repository root, in `.github/`, or in `docs/` are now reviewer policy, read from the base branch.

### Changed

- Moved from [briandconnelly/skills](https://github.com/briandconnelly/skills) into its own repository, with history.
  Install from this repository's `main` branch, which carries only the runtime files.
- A pull request with an empty diff now fails at checkout instead of starting a review.

### Fixed

- A review that could not read the pinned diff no longer claims lens coverage: its summary now opens with `Lenses not checked: pinned diff unavailable.` instead of the lenses-checked line, and the result validator rejects either line when it contradicts the `DIFF-UNAVAILABLE` sentinel.
- A runner that trapped the watchdog's TERM on timeout and exited 0 no longer reports a completed review: the envelope `exit` is forced to a nonzero value, so the relay treats the run as did not complete.
- A failed `git diff` while listing a pull request's changed policy files now fails checkout instead of reporting an empty list, which silently dropped the notice that the PR modifies reviewer policy.
- Checkout no longer aborts on Linux when the base branch's skill index is large but within its documented limits: skill metadata now passes to `jq` through a file instead of a single command-line argument, which Linux caps at 128 KiB.

[Unreleased]: https://github.com/briandconnelly/skill-review-pr/compare/v0.4.0...dev
[0.4.0]: https://github.com/briandconnelly/skill-review-pr/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/briandconnelly/skill-review-pr/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/briandconnelly/skill-review-pr/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/briandconnelly/skill-review-pr/releases/tag/v0.1.0
