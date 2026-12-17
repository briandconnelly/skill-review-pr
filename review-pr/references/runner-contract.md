# Runner adapter contract

A runner adapter connects the agent-neutral review workflow to one agent CLI.

The bundled adapters are executable shell libraries under `scripts/adapters/`.

## Required interface

An adapter must define these functions after it is sourced:

- `adapter_check` verifies the runner executable and every runner-specific prerequisite.
- `adapter_is_policy_path PATH` returns success when `PATH` is reviewer policy that must come from the base commit.
- `adapter_is_skill_path PATH` returns success when a selected path is a skill body, which RC8 lists in the skill index rather than as a mandatory read.
- `adapter_context_paths DIR TREEISH` emits the NUL-separated restored passive policy paths the adapter selects for the reviewer, chosen from `restored_policy_paths DIR TREEISH` so a symlinked policy path contributes its target's files (RC11); RC8 decides which selected paths the manifest lists.
- `adapter_build_command PROMPT LEVEL BUDGET TURNS EVIDENCE_DIR` sets the `ADAPTER_COMMAND` array to the complete child command.
- `adapter_normalize RAW_PATH EXIT OUTPUT_PATH` converts native output into the normalized result envelope below.

An adapter may define `adapter_cleanup EVIDENCE_DIR`, which removes adapter-private files, such as copied credentials, from the evidence directory; `run-child.sh` calls it on every exit path before it decides whether to keep that directory.

An adapter must define `ADAPTER_POLICY_ROOTS` as the root paths removed before base policy is restored.

An adapter must define `ADAPTER_ALWAYS_REMOVE` as the paths removed after restoration because they can execute code or attach external tools.

## Execution invariants

- RC1: The child must run with the checked-out repository as its working directory.
- RC2: The child must receive the review lens without runner-specific tool names.
- RC3: The child must be unable to modify files, access the network, start subagents, request approval, or load project-supplied executable configuration.
- RC4: Reviewer instructions and passive review resources must come from the pinned base commit rather than the pull-request head.
  Policy paths are matched case-sensitively, so on a checkout whose `core.ignorecase` is true, a pull request that changes a path that is policy only when letter case is ignored, such as `sub/claude.md`, is refused before anything is removed or restored: the filesystem would open it under its policy name with head text.
  A changed path already reported as a policy change, such as the target of a base policy symlink, is exempt from that check, so a target whose name is a case variant of a policy name keeps its head text on such a checkout.
  On such a checkout, isolation is also refused before anything is removed or restored when a path it writes or removes (a restored base path, a head policy path, or an entry of `ADAPTER_POLICY_ROOTS` or `ADAPTER_ALWAYS_REMOVE`), or any ancestor directory of one, has the same name as another such path or as any head-tree entry once ASCII letter case is folded, but is spelled differently.
  This covers an unchanged head `review.md` when the base branch adds `REVIEW.md`, and a head directory such as `review.md/` or `Docs/`.
  Folding covers ASCII letters only, so a non-ASCII case or normalization variant that the filesystem treats as equal is not detected; a path holding byte 0x01 or 0x02 is refused, since the comparison cannot represent it.
  Restoration takes Git attributes from the base commit, as the pinned diff does (RC12), so a head-only `.gitattributes` rule cannot convert a restored file.
- RC5: The adapter must reject an unsupported review level rather than silently changing its meaning.
- RC6: The adapter must normalize native output into the result envelope before the calling session reads it.
- RC7: Each adapter reference must name its offline interface test, runner-backed hostile-fixture test, and multi-run review-quality gate, and every named gate must pass before the adapter is advertised as supported.
  A runner-backed gate that cannot run its runner exits 77 and prints `SKIP`; a skipped gate has not passed.
- RC8: The checkout must list every adapter-selected passive policy file in `policy-manifest.json` once per distinct base source.
  The manifest is the JSON object `{"version": 3, "policy_files": [PATH, ...], "skills": [{"path": PATH, "name": NAME, "description": DESCRIPTION}, ...], "scoped_policy_files": [{"path": PATH, "applies_to": DIR}, ...]}`.
  `scoped_policy_files` lists the subdirectory `REVIEW.md` files RC18 selects, each with the directory, ending in `/`, whose changes it governs; a file already listed in `policy_files` or `skills` is not listed there again.
  `policy_files` lists every selected file that is not a skill body, and the child must read each before reviewing the diff.
  `skills` is the skill index: each selected skill body the adapter identifies with `adapter_is_skill_path`, with the `name` and `description` read from its frontmatter in the base blob restored at that path; the child reads the body of every skill whose name or description bears on the changed code, as the review lens instructs.
  A skill stays in `policy_files` when its frontmatter is outside the grammar `skill_frontmatter_json` accepts or its description exceeds 1024 characters, and when any other selected path that reaches the same source is not a skill body, so an unreadable or doubly selected skill remains a mandatory read.
  The base source of a restored path is the base-tree path its bytes come from: the path itself for an ordinary policy file, and the path under the target for a file restored under a link (a directory link `L -> T` restores `L/x` from `T/x`; a file link `L -> T` restores `L` from `T`).
  Among the selected destinations that share a source and survive `ADAPTER_ALWAYS_REMOVE`, the manifest lists the destination equal to the source when there is one, and otherwise the first in byte order (`LC_ALL=C`); it never lists the source as such, since a link target outside the adapter's policy keeps head content.
  Identity is the source path, not the blob: two base files with equal bytes at different paths are two entries.
  Every list is sorted by byte order of the path, and sources, blobs and frontmatter come from the base tree alone, so nothing in the pull request influences which `policy_files` or `skills` entry is listed or what an index entry says; the pull request's changed paths decide only which RC18 candidates `scoped_policy_files` lists.
  A scoped entry is compared with the other lists by path, not by base source, so a file that a global policy link also reaches can be listed in both; the global entry governs it everywhere.
  `policy_selection_json` applies this rule to one adapter; a runner that unions several adapters' selections applies it across the union.
  The review lens instructs these reads, and each runner-backed hostile fixture checks that base-policy sentinels reach the child; individual review runs do not verify that every listed policy file, or every relevant skill body, was read, and `schema_valid` does not attest it.
- RC9: The checkout must fail before review when the manifest's `policy_files` and `scoped_policy_files` together, counted after RC8's deduplication, exceed `REVIEW_PR_MAX_POLICY_FILES`, which defaults to 40, or its `skills` exceed `REVIEW_PR_MAX_SKILL_INDEX`, which defaults to 200, rather than silently omitting policy or exhausting the child turn budget.
- RC10: A runner reference must document its command capability and whether filesystem reads are technically confined, while the review lens must limit commands to read-only inspection and forbid builds, tests, and other execution of repository code.
- RC11: A base policy file, passive resource, or adapter policy root that is a symlink qualifies only when its exact link text, resolved against the base tree alone, names a regular file or a directory inside that tree.
  The target must be reached only through directories, and a directory target must contain no symlink or submodule.
  A base policy path or adapter policy root that is a submodule (160000) is refused before policy restoration.
  The checkout must fail before policy restoration when any base policy symlink does not qualify.
  RC14 refuses a symlink at `docs` or `.github` outright, so RC11 never resolves one.
  It restores a qualifying link as its target's base content at the link path and reports PR changes under the target as policy changes.
  Policy paths are classified byte-wise (`LC_ALL=C`), so a name that is not valid UTF-8 is still matched as policy.
  The checkout must fail when a policy path it reports, in `policy-manifest.json` or `policy_changes`, is not valid UTF-8, because JSON cannot name that file faithfully.
- RC12: The pinned diff must take Git attributes from the base commit, never from the pull-request head, and must omit binary patch bodies.
- RC13: The checkout must write the policy paths the pull request changes, the same list it reports as `policy_changes`, as a JSON array to `policy-changes.json` beside `pr.diff`.
  The list is derived from the pull request and is therefore evidence, not policy.
- RC14: Every adapter must treat `CONTRIBUTING.md` and `CODING_STANDARDS.md` at the repository root, in `.github/`, or in `docs/` as policy paths and select them as passive context, by folding `is_standards_path` into `adapter_is_policy_path` and `adapter_context_paths`.
  Every adapter must also treat `REVIEW.md` at the repository root as a standards document: it is the project's review guidance, which the reviewer applies as project policy, together with the files it includes (RC17).
  These documents carry a project's coding standards whatever runner reviews it, so RC4 restores them from the base commit and a pull request that changes them reports the change in `policy_changes`.
  The checkout must fail, before it restores or removes anything, when the base or head tree holds `REVIEW.md` as anything but a regular file.
  A symlink would be listed in the manifest under its target's name (RC8), and a directory's contents would not be selected, so the lens could not recognize the guidance by its path.
  The check matches literal paths, so the checkout must fail, before it restores or removes anything, when the base or head tree has a symlink or submodule at exactly `docs` or `.github`.
  A standards document behind such an alias would otherwise keep the pull request's content and go unreported.
  The alias is refused, not resolved, because resolving `docs` would restore the whole aliased directory and report every edit under it as policy.
  A repository that aliases either directory cannot be reviewed until the alias is removed.
- RC15: The checkout must stop with exit status 1 before review when the pinned diff is empty.
- RC16: The checkout must write `issues.json` beside `pr.diff` as `{"version": 1, "total": N, "issues": [...]}`, where `total` counts the pull request's closing-issue references and `issues` holds at most `REVIEW_PR_MAX_ISSUES` of them, which defaults to 10, in GitHub's order.
  Each entry is `{"repository", "number", "status": "fetched", "url", "state", "title", "body"}`, or `{"repository", "number", "status": "unavailable"}` when the issue cannot be fetched, or `{"repository": null, "number": null, "status": "invalid"}` for a malformed reference.
  A failed fetch never fails the checkout.
  A reference to a repository other than the one under review is recorded as `unavailable` without a fetch, unless `REVIEW_PR_CROSS_REPO_ISSUES=1`: the fetch runs with the reviewer's credentials, which may read an issue the pull-request author cannot.
  Repository names are compared without regard to letter case.
  The issues are authored outside the base commit and are therefore evidence, not policy.
- RC17: Every adapter must treat a file that the base commit's root `REVIEW.md` includes as review guidance: restored from the base commit (RC4), selected in `policy-manifest.json` (RC8), and reported in `policy_changes` when the pull request changes it.
  An include is a line of the base `REVIEW.md` whose only content, apart from surrounding whitespace, is `@` followed by a repository-relative path; lines inside fenced code blocks are not includes, `.` components and a leading `./` are dropped, a duplicate is selected once, and `@REVIEW.md` is ignored.
  Includes come from the base commit alone, so a pull request can neither add an include nor change which file one selects, and an included file's own `@` lines are not expanded.
  The checkout must fail, before it restores or removes anything, when an include is absolute, names the repository root (`@.`), has a `..` component, is not a regular file in the base tree (including a path reached through a symlink), or is under the runner's `ADAPTER_ALWAYS_REMOVE`, or when there are more than 8 includes or `REVIEW.md` and its includes exceed 150,000 bytes together.
  A `REVIEW.md` in a subdirectory is selected by RC18, and a root include of one makes it apply to the whole pull request; an include path cannot contain whitespace.
  A fence opens on a line of three or more backticks or tildes indented at most three spaces, and closes on a line of at least as many of the same character with nothing after them but whitespace.
  A backtick fence opener cannot contain a backtick in its trailing text (its info string).
  The checkout must also fail when restoring an include would replace a head directory or submodule at that path or a head file or symlink at one of its ancestors, since the restore would delete head content.
  Policy comes from the pinned base commit whatever the base branch's protection, unlike hosted review services whose selection depends on it.
- RC18: Every adapter must treat a `REVIEW.md` below the repository root as review guidance for the directory that holds it, selected per pull request.
  A base-tree `D/REVIEW.md` is selected when the pull request changes a path under `D/`, counting the paths of `git diff --no-renames` from the merge base to the head, so a deletion and both sides of a rename count; it is listed in `policy-manifest.json` under `scoped_policy_files` (RC8) and counts toward RC9's `REVIEW_PR_MAX_POLICY_FILES`.
  `D/REVIEW.md` is never selected when a whole component of `D` is `test`, `tests`, `__tests__`, `spec`, `vendor`, `third_party`, `node_modules`, or `generated`, matched case-sensitively, or when `D` lies under the runner's `ADAPTER_POLICY_ROOTS` or `ADAPTER_ALWAYS_REMOVE`; changes there are still reviewed, under any guidance from a directory above.
  Hosted review services publish no exact skip list, so this one is the skill's own.
  The set of candidate files, their bytes, and their modes come from the base commit alone; the pull request decides only which of them apply.
  The checkout must fail, before it restores or removes anything, when a selected file is not a regular file in the base tree, or when more than 8 files or more than 150,000 bytes are selected, a budget separate from RC17's; it never truncates the selection, since the pull request would then choose which guidance is dropped.
  A pull request can therefore stop its own review by changing files in many guided directories, and the refusal names the limit.
  Isolation is broader than selection: every head `REVIEW.md` below the root that is a file or symlink is removed, every regular base one outside the adapter's configuration trees is restored, and a pull request that changes any of them reports the path in `policy_changes`, so no head text sits in the checkout under the name of review guidance.
  The checkout must fail, before it restores or removes anything, when restoring a selected file would replace a head directory or submodule at its path or a head file or symlink at one of its ancestors; such a file that is not selected is left absent instead.
  A subdirectory `REVIEW.md` is not scanned for `@path` includes, and one that is a symlink, directory, or submodule stops the review only when it is selected.

## Normalized result envelope

The adapter writes one JSON object with these fields:

```json
{
  "engine": "runner-name",
  "engine_version": "runner version or null",
  "status": "completed or error",
  "result": "review markdown",
  "duration_ms": 0,
  "cost_usd": null,
  "subtype": null,
  "errors": [],
  "denials": []
}
```

`engine` and `status` are required strings.

`engine_version`, `duration_ms`, `cost_usd`, and `subtype` may be null when the runner does not expose them.

`result` must be a string, while `errors` and `denials` must be arrays.

The normalized envelope intentionally excludes runner-native fields from the calling-session contract.

## Adding a runner

Add `scripts/adapters/NAME.sh` and a runner reference under `references/runners/`.

Keep runner-specific commands, policy paths, permission behavior, and output mapping in that runner reference.

Add the adapter to `scripts/adapters/supported` only after RC7 passes.
