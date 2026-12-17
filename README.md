# review-pr

An agent skill that reviews a GitHub pull request from any directory through a tested runner adapter (Claude Code, Codex, or pi), with pinned evidence, a fixed four-lens contract, and no posted comments or applied fixes.

It reads the reviewed repository's agent instructions, standards documents, and root `REVIEW.md`, with the files it includes, from the base branch as review policy, and a subdirectory `REVIEW.md` as policy for the changes under its directory.

See [`review-pr/SKILL.md`](review-pr/SKILL.md) for how it works, and [Preparing your repository](docs/preparing-your-repository.md) for how to arrange `REVIEW.md`, agent instructions, and project skills so reviews apply your rules.

## Requirements

- Bash, Git 2.41 or newer, `cmp`, `pgrep` and `pkill`
- [GitHub CLI](https://cli.github.com/) 2.72.0 or newer, authenticated to github.com
- [jq](https://jqlang.org/) 1.6 or newer
- A supported runner: Claude Code, Codex CLI, or pi (with `REVIEW_PR_PI_MODEL` set to an exact `provider/id`), at the versions listed under Prerequisites in [`review-pr/references/runners/`](review-pr/references/runners/)

The scripts check these versions at startup and stop with exit code 3 if one is missing or too old.

## Installation


```bash
# GitHub CLI 2.90.0+ (for `gh skill install`)
gh skill install briandconnelly/skill-review-pr --agent claude-code --scope user

# Vercel Labs skills CLI
npx skills add briandconnelly/skill-review-pr
```

## Development

`main` holds only the files an install needs and is published automatically from `dev`.
Each publish commits the runtime tree for the current `dev` tip on top of `main`; a rerun of a run whose commit is no longer the `dev` tip publishes nothing.
Tests, fixtures, and evidence live on [`dev`](https://github.com/briandconnelly/skill-review-pr/tree/dev); open pull requests against it.
Run the checks with `prek run --all-files`.

## License

MIT
