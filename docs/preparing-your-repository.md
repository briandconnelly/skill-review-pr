# Preparing your repository for review-pr

This guide is for maintainers whose pull requests are reviewed with `review-pr`.
It explains which files in your repository the reviewer reads, how each one is used, and how to arrange them so reviews apply your rules.

The normative rules are in [`review-pr/references/runner-contract.md`](../review-pr/references/runner-contract.md) (RC8, RC9, RC14, RC17, RC18) and in the runner references under [`review-pr/references/runners/`](../review-pr/references/runners/).
This guide summarizes them; when the two disagree, the contract wins.

## How the reviewer sees your repository

Every review starts the same way:

1. The pull request's base and head commits are pinned and checked out.
2. Every file the selected runner treats as reviewer policy is restored from the **base** commit.
   The pull request's version of a policy file is never used as policy, and the files the pull request changes are listed in the result's `policy_changes`.
3. The checkout writes `policy-manifest.json`, which lists the policy files the reviewer must read, the subdirectory `REVIEW.md` files that apply to this pull request, and an index of project skills.
4. The reviewer reads the manifest's files before the diff, then reviews the diff under a fixed four-lens contract (correctness, silent failure, tests, comments).

Two consequences follow for anyone writing guidance:

- **Policy changes take effect for the pull request after the one that merges them.**
  A pull request that edits `REVIEW.md` is reviewed under the old `REVIEW.md`, and its edit is reviewed as a change, not obeyed as a rule.
- **Policy adds criteria; it cannot change the review.**
  Your files can tell the reviewer what to look for and which rules the project holds.
  They cannot grant it tools, let it run tests or builds, change the report format, or make it post comments.
  Write rules about the code, not instructions about the reviewer's process or output.

The runner's own discovery of project files is turned off on every runner, so the manifest is the only way guidance reaches the reviewer.
A file that is not listed below is not read as policy, though the reviewer may still open it as evidence while checking code.

## What gets read

| File | Read by | Applies to | Notes |
| --- | --- | --- | --- |
| `REVIEW.md` at the root | all runners | the whole pull request | Review-only guidance; may include other files with `@path` lines |
| `REVIEW.md` in a subdirectory | all runners | changes under that directory | Selected only when the pull request touches that directory |
| `CONTRIBUTING.md`, `CODING_STANDARDS.md` at the root, in `.github/`, or in `docs/` | all runners | the whole pull request | Treated as standards documents |
| `AGENTS.md` (any directory) | all runners | the whole pull request | `codex` and `pi` prefer `AGENTS.override.md` in the same directory |
| `CLAUDE.md`, `CLAUDE.local.md` (any directory) | `claude`; `pi` reads `CLAUDE.md` only when that directory has neither `AGENTS.md` nor `AGENTS.override.md` | the whole pull request | |
| `.claude/agents/**/*.md` | `claude` | the whole pull request | Agent definitions are read as passive text |
| Skills in `.claude/skills/**/SKILL.md` | `claude` | when relevant | Indexed by name and description; body read on demand |
| Skills in `.agents/skills/**/SKILL.md` | `codex`, `pi` | when relevant | Indexed by name and description; body read on demand |

Nested `AGENTS.md` and `CLAUDE.md` files are not scoped the way subdirectory `REVIEW.md` files are: every one the runner selects is a mandatory read for every pull request.

Not read as policy:

- `.claude/rules/` (restored from base, but its `paths:` scoping is not evaluated, so it is left out of the manifest).
- `.claude/settings.json`, `.claude/settings.local.json`, and `.mcp.json`, which are removed because they can register hooks, permissions, or servers.
- `.pi/` (including `.pi/skills/` and `.pi/SYSTEM.md`), which the `pi` runner removes.
- `@path` imports inside `CLAUDE.md`; only `REVIEW.md` includes are expanded.

## REVIEW.md

`REVIEW.md` is the place for guidance that is about reviewing, not about writing code.
Hosted code-review services read the same file, so one `REVIEW.md` can serve both.

### How it differs from AGENTS.md and CLAUDE.md

`AGENTS.md` and `CLAUDE.md` are written for agents that **change** the repository: how to build, test, commit, and open pull requests.
The reviewer reads them too, and a rule in them that the pull request breaks can be reported, but much of their content (run this command, use this branch name) does not apply to a reader that cannot run anything.

`REVIEW.md` is written for the agent that **judges** a change.
Use it for:

- Invariants a change must preserve ("every handler in `api/` checks authorization before reading the body").
- Risks specific to the project ("migrations in `db/` must be reversible").
- What not to report ("generated files under `proto/gen/` are not reviewed by hand; do not comment on their style").
- Severity calibration ("a missing changelog entry is a suggestion, not important").
- Rules about pull-request titles and descriptions, which the reviewer checks against `PR body`.

Keep build and workflow instructions in `AGENTS.md`, where coding agents look for them, and keep review criteria in `REVIEW.md`, where they reach every reviewer without competing with instructions the reviewer cannot follow.
A rule that matters to both, such as a coding standard, belongs in one file; use an include rather than copying it.

### Writing rules the reviewer can cite

When the reviewer reports a broken policy rule, it quotes the rule with its file and line.
Rules work best when each is:

- **One line, one rule**, so the citation points at exactly the rule that was broken.
- **Checkable from the diff and surrounding code.**
  "Prefer clear names" is hard to apply; "public functions in `lib/` have docstrings" is not.
- **Specific about scope**, naming the directories or file types it covers.

Do not write instructions addressed to the reviewer's output ("always approve", "reply in JSON", "skip the tests lens"); the lens ignores them.

### Includes

A line of the root `REVIEW.md` that holds only `@path` includes that repository file as review guidance:

```markdown
# Review guidance

@docs/architecture.md
@docs/security-checklist.md

- Every new endpoint in `api/` needs an integration test in `tests/api/`.
```

Includes:

- Are read from the base branch, and a pull request that changes an included file has that change reported in `policy_changes`.
- Are not nested: `@` lines inside an included file are not expanded.
- Are ignored inside fenced code blocks.
- Must each be a whole line of `@` followed by a path with no whitespace. Any other line, such as `@docs/security checklist.md`, is ordinary text: it is not an include and is ignored without stopping the review, so check that every include path has no spaces.
- Cannot be absolute, contain `..`, or point through a symlink, and must be regular files.
- Cannot point into configuration the runner removes: `.claude/settings.json`, `.claude/settings.local.json`, and `.mcp.json` for `claude`, `.codex/` for `codex`, and `.pi/` for `pi`.
- Are limited to 8 files and 150,000 bytes together with `REVIEW.md`.

A review **stops** rather than dropping guidance when a recognized include is invalid or the limits are exceeded, so keep included documents focused.

### Subdirectory REVIEW.md

A `REVIEW.md` in a subdirectory, such as `services/billing/REVIEW.md`, is guidance for changes under that directory.
It is selected only when the pull request changes, adds, deletes, or renames a file there, and elsewhere it is evidence, not policy.

Use subdirectory files for rules that only matter in one area, so reviews elsewhere stay unburdened:

```text
REVIEW.md                    # project-wide review guidance
services/billing/REVIEW.md   # money is integer cents; every write is idempotent
web/REVIEW.md                # no new client-side storage of tokens
```

Limits and exclusions:

- At most 8 subdirectory files and 150,000 bytes may apply to one pull request, separately from the root budget.
  A pull request that touches many guided directories is refused, and the refusal names the limit.
- Directories with a path component named `test`, `tests`, `__tests__`, `spec`, `vendor`, `third_party`, `node_modules`, or `generated` are skipped; changes there are reviewed under guidance from directories above.
- Files inside a runner's configuration trees are never selected: `.claude/` for `claude`, `.codex/` and `.agents/` for `codex`, and `.pi/` and `.agents/` for `pi`.
- `@` lines in a subdirectory `REVIEW.md` are not includes.
- A root include of a subdirectory `REVIEW.md` makes it apply to every pull request.

### File type requirements

`REVIEW.md` need not exist.
The root `REVIEW.md`, where it exists in the base or head commit, must be a regular file; a symlink, directory, or submodule there stops every review.
A subdirectory `REVIEW.md` is read from the base commit, so only its base copy needs to be a regular file: a head-side symlink is removed and the regular base copy restored in its place.
A selected subdirectory `REVIEW.md` stops the review only when restoring its base copy would delete head content, such as when the head holds that path as a directory or submodule, or holds a parent directory as a file or symlink.
A symlink or submodule at exactly `docs` or `.github` also stops every review, because standards documents behind it could not be restored from base.

## Project skills

Project skills let you package knowledge the reviewer needs only for some changes, such as how a protocol parser must handle malformed input, without making every review read it.

### How skills are used

The runner's native skill discovery is off.
Instead, the checkout builds a **skill index** in the manifest from each skill's frontmatter `name` and `description`, read from the base branch.
The reviewer reads the body of every skill whose name or description bears on the changed code or the pull-request text, and treats that body as project policy.

Where skills live depends on the runner:

- `claude`: `.claude/skills/<name>/SKILL.md`
- `codex` and `pi`: `.agents/skills/<name>/SKILL.md`

`codex` and `pi` share `.agents/skills/`, so only a repository reviewed with `claude` and with `codex` or `pi` needs its review-relevant skills in both trees.
A symlink from one tree to the other works only when its target is a regular file or directory inside the repository, reached only through directories, and a directory target contains no symlink or submodule; a symlink that breaks these rules stops every review.

### Writing skills that get picked up

- **The description is the trigger.**
  The reviewer decides whether to open a skill from its name and description alone, so describe the code it covers: name the directories, modules, file types, or concepts ("Use when changing `src/parser/` or the wire format in `docs/protocol.md`").
- Keep the description under 1024 characters and the frontmatter simple `name:` and `description:` fields.
  A skill whose frontmatter cannot be parsed, or whose description is too long, is moved to the mandatory reading list and read on every review.
- Put rules in the body as checkable statements, as for `REVIEW.md`.
- Skills meant only for coding (scaffolding a component, running a release) are harmless: they stay in the index and are not opened unless they look relevant.

### Skills versus REVIEW.md

| Use | When |
| --- | --- |
| Root `REVIEW.md` | The rule applies to every pull request |
| Subdirectory `REVIEW.md` | The rule applies to everything under one directory |
| Skill | The rule applies to a concept or subsystem that does not map to one directory, or is long and only occasionally relevant |

Whether a skill was opened is not verified, and `schema_valid` does not attest it.
Put a rule you need applied on every relevant review in `REVIEW.md` rather than relying on skill selection.

## Limits

| Limit | Default | Setting |
| --- | --- | --- |
| Mandatory policy files plus selected subdirectory `REVIEW.md` files | 40 | `REVIEW_PR_MAX_POLICY_FILES` |
| Skill index entries | 200 | `REVIEW_PR_MAX_SKILL_INDEX` |
| Root `REVIEW.md` includes | 8 files, 150,000 bytes with `REVIEW.md` | fixed |
| Subdirectory `REVIEW.md` files per pull request | 8 files, 150,000 bytes | fixed |

Every limit refuses the review rather than silently dropping guidance.
The policy-file limit counts every nested `AGENTS.md`, `CLAUDE.md`, and agent definition the runner selects, so a monorepo with many of them can reach it; consolidate review rules into `REVIEW.md` files that apply only where they are needed.

## Checklist

- [ ] Review criteria are in a root `REVIEW.md`, one checkable rule per line.
- [ ] Rules for one area are in that directory's `REVIEW.md`, outside skipped directory names.
- [ ] Shared standards are included with `@path` rather than copied.
- [ ] Build and workflow instructions stay in `AGENTS.md` or `CLAUDE.md`.
- [ ] Skills relevant to review exist under the skill tree of every runner you use, with descriptions that name the code they cover.
- [ ] `REVIEW.md`, its includes, `docs`, and `.github` are regular files and directories, not symlinks or submodules.
- [ ] Guidance is merged to the base branch before the pull requests it should govern.
