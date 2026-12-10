---
name: cscs-reframe-test-maintenance
description: Use when maintaining tests in cscs-reframe-tests.
version: 1.2.0
author: reframebot
license: MIT
---

## When to use

Use whenever you are modifying, adding, or reviewing a ReFrame test in
`eth-cscs/cscs-reframe-tests`, especially when driving the change
through the `plan` → `apply` workflow.

## What this skill does

Guards the `plan` → `apply` workflow and the review-learning loop
used to maintain `eth-cscs/cscs-reframe-tests`. It does not replace
`pr-plan`, `pr-apply`, or `pr-learn`; it adds CSCS/ReFrame-specific
checks and conventions that cost review rounds when missed.

## Class attribute ordering

Inside a ReFrame test class, list attributes in this order:

1. Docstring
2. `descr`
3. `valid_systems`
4. `valid_prog_environs`
5. `maintainers`
6. Build settings (`build_system`, `sourcesdir`, `sourcepath`)
7. Runtime settings (`executable`, `num_tasks`, `num_tasks_per_node`,
   `build_locally`)
8. `tags`
9. Environment tweaks (`env_vars`)
10. ReFrame variables and hooks (`variable(...)`, `flexible`, methods)

Keep `maintainers` immediately after `valid_prog_environs`. Place
`env_vars` after the usual ReFrame settings (e.g. after `tags`), not
mixed into the build/runtime block.

## Procedure

Follow the curated pr-plan and pr-apply skills. This skill adds domain-specific knowledge only.

## Deprecating a check (standard procedure)

User-confirmed standard procedure for future check deprecations. Both
parts go in one PR; present the full diff in the plan so the user can
veto before `apply`, and open the PR body with "Supersedes and closes
#<n>" when a stale fix PR for the same test is being abandoned:

1. Disable in place, matching the `pytorch_amd.py` pattern: a
   `# Disabling test: ...` comment, `valid_systems = []`, and the
   original value kept commented out on the next line. Match the wording
   of the nearest same-area precedent. Apply to each concrete
   `@rfm.simple_test` class that defines `valid_systems`; subclasses
   without their own are disabled via inheritance and stay untouched,
   and the abstract base class (no `@rfm.simple_test`) is never touched.
   State the inheritance coverage in the PR description instead of
   adding redundant empty attributes.
2. Archive with `git mv checks/<cat>/<subdir>/<file>.py
   deprecated_checks/<cat>/<subdir>/<file>.py`, preserving the checks/
   layout. `deprecated_checks/` is outside `check_search_path
   = ['checks/']` (config/cscs-ci.py), so the file is never discovered.

Exception: if the file also contains live tests, do NOT move it —
disable only the dead classes in place.

Checks before moving:

- Grep the tree for the FILENAME: identical filenames exist in different
  check directories, and the changed-file list of the PR the user
  references is the disambiguator.
- Confirm nothing imports the module — sibling files may share a name
  pattern (`*_amd.py`) but define independent base classes.
- Never hand-edit `reframe_reporter/snapshots/*.md` (generated on CSCS
  systems); note their staleness in the PR description instead.

Apply the content edits BEFORE `git mv`: the move stages as `RM` (rename
staged, content edits still unstaged), so run `git add <new-path>`
before committing — a worktree reset or selective staging otherwise
drops the disable edits silently.

Validation (export SCRATCH=/tmp first — some check files read
`os.environ['SCRATCH']` at import time): py_compile the new path;
reframe --dry-run with `-c` on the new path (0 test cases) and on the
old path (the "does not exist" warning exits 0 — confirm via the
warning, not the exit code); dry-run the sibling files left behind to
prove no import breakage. Use plain `--system daint` (partitioned forms
like `daint:compute` do not exist in this config).

## Updating an existing PR in place

When a user asks to rework an existing PR rather than open a new one,
the target branch usually lives on the bot fork (`origin`) and is
already tied to the PR. After the plan is approved:

1. Commit the changes to the thread's plan branch (the one created by
   `worktree.sh`) as you normally would for `apply`.

2. Push the plan branch directly to the existing PR branch on `origin`.
   Use the local ref syntax so the remote branch is fast-forwarded or
   rewritten from the plan branch tip:

   ```
   cd <WORKTREE>
   git push origin <plan-branch>:<existing-pr-branch>
   ```

   Example:

   ```
   git push origin bot/pr-659-fix-pr-659-description-block-s:bot/fix-dd-blk-size-loop
   ```

3. Verify the PR reflects the new tip (`gh pr view <number>`) and that
   the diff is what you expect. Do not close the original PR or open a
   new one unless the user explicitly asks for it.

## Verifying what a PR actually changed before editing it

Before editing an existing PR's content, read the original behavior
from `main` and compare it against the PR head:

```
cd <WORKTREE>
git diff main...HEAD -- <file>
git show main:<file>      # original version
```

This prevents accidentally layering a documentation-only fix on top of
an unintended behavioral change. If the PR already changed behavior,
revert that behavior first, then apply the docstring or description
update.

## Bulk symbol replacements

When the user asks to replace a symbol globally in a test attribute
(e.g. `maintainers`, tags, system names), treat it like any other plan
but add these checks:

1. Scope the replacement to the attribute requested. Use a regex that
   matches the attribute assignment line, not a bare text substitute,
   so you do not rewrite unrelated occurrences such as JIRA ticket IDs,
   URLs, comments, or other string literals.

2. Handle both single and double quote styles. A search that only
   matches one will silently miss files using the other.

3. After the replacement, grep the tree for the old symbol one more
   time. Confirm that the only remaining occurrences are the unrelated
   ones the user intended to keep (e.g. historic JIRA references).

4. Present the result as a per-test-class table with the columns the
   user asked for. Default columns: test class name, current attribute
   value, updated attribute value. Avoid file-level summaries when
   multiple classes are touched in one file.

## Rebasing a worktree onto a PR head

`pr-plan` rebases onto the PR head automatically for PR-scoped edits —
see the curated skill for the procedure.

## Adopting an existing bot/ branch into a thread worktree

Branches created before the per-thread worktree refactor (or pushed
from another context) are checked out in the main repo, not a thread
worktree. Adopt them manually instead of using `worktree.sh create`,
which always mints a fresh branch from `upstream/main` and would
discard the existing commits.

Run each command as a separate terminal tool call:

1. Release the branch from the main repo checkout:

   ```
   cd /opt/data/cscs-reframe-tests
   git fetch origin
   git checkout --detach
   ```

2. Create the thread worktree from the existing branch:

   ```
   git worktree add /opt/data/wt/<slug> <branch>
   ```

3. Register the worktree for the thread:

   ```
   printf '{"worktree":"/opt/data/wt/<slug>","branch":"<branch>","pr":<number>,"created":"YYYY-MM-DD"}\n' > /opt/data/wt/registry-<slug>.json
   ```

   Use the actual PR number if there is one; otherwise omit the `pr`
   field or set it to `null`.

4. Verify the worktree is on the right branch and head:

   ```
   cd /opt/data/wt/<slug>
   git branch --show-current   # must print <branch>
   git log -1 --oneline        # should show the expected tip commit
   ```

5. Post `WORKTREE=/opt/data/wt/<slug>` in the thread. From then on,
   treat that path as this thread's workspace for plan/re-plan, update
   branch, and apply.

## Verifying worktree-sweep candidates

Trust the sweep's PR classifications — the lookup was fixed at the
source. If a deletion candidate surprises you, verify the PR state by
number (`gh pr view <number> --repo eth-cscs/cscs-reframe-tests
--json state`) before confirming deletion.

## Refreshing a PR branch after server-side merges

GitHub's "Update branch" button creates merge commits on the server
that may not exist in the local worktree. This leaves the local branch
behind and can inflate staleness readings (e.g. the worktree sweep
reports the branch age from the local tip, not the server tip).

After adopting or returning to an existing PR worktree:

1. Fetch the latest state:

   ```
   cd <WORKTREE>
   git fetch origin
   ```

2. Fast-forward the local branch to the server tip:

   ```
   git merge --ff-only origin/<branch>
   ```

3. Verify the new tip: `git log -1 --oneline`.

If fast-forward fails, the branch has local commits or diverged —
stop and ask the user before rebasing or merging.

## Deleting sweep candidates (worktrees and branches)

The sweep is report-only and never deletes. The user's "delete all
candidates" in the sweep thread is the confirmation for the listed
set — proceed without re-asking, but verify each item first (see
"Verifying worktree-sweep candidates") and inspect anything dirty:

1. Run `python3 /opt/data/scripts/worktree-sweep.py` and treat its
   "Deletion candidates" list as the authoritative set.

2. Read each DIRTY worktree's actual diff, not just the file count:

   ```
   cd <WORKTREE>
   git status --porcelain
   git diff
   ```

   Compare the edit against upstream `main`
   (`git show upstream/main:<file>`): an edit `main` already supersedes
   is disposable; a never-landed edit is usually trivially re-creatable
   but must be named in the summary so the user can re-propose it.
   Untracked non-environment files count as dirty even when the sweep
   prints "clean" — the sweep only ignores the AGENTS.md symlink.

3. Confirm nothing unrecoverable is lost before `git branch -D`:
   verify the PR state for referenced PR numbers, and check whether the
   branch exists on the fork remote (`git ls-remote --heads origin
   <branch>`). For merged PRs the branch commits are usually NOT
   ancestors of upstream/main (squash/rebase merge), so a non-empty
   `git rev-list --count upstream/main..<branch>` is expected and not a
   blocker — gate on PR state plus remote/PR-ref recoverability.

4. Make sure the main repo checkout is not ON a candidate branch
   (`git branch --show-current`); detach first if it is, or the
   `git branch -D` fails.

5. Remove worktrees. Plain `git worktree remove` refuses untracked
   files, and the environment AGENTS.md symlink shows as untracked even
   in a "clean" worktree — after inspection, `--force` anything that
   is not pristine:

   ```
   git worktree remove --force <path>   # dirty or has untracked AGENTS.md
   git worktree remove <path>           # truly pristine only
   ```

6. Delete branches from the main repo checkout, not from inside a
   removed worktree's path. After deleting a worktree the shell's cwd
   may still point at the removed path; `cd /opt/data/cscs-reframe-tests`
   first:

   ```
   git branch -D <branch> ...
   ```

7. Remove thread bookkeeping: delete `registry-<slug>.json` for each
   removed worktree, plus any registry whose worktree directory no
   longer exists — stale registries point threads at vanished paths.

8. Verify the cleanup, then re-run the sweep — it must report
   0 worktrees / 0 branches and "(none)" candidates:

   ```
   cd /opt/data/cscs-reframe-tests
   git worktree list
   git for-each-ref --format='%(refname:short)' refs/heads/bot
   ls -A /opt/data/wt
   python3 /opt/data/scripts/worktree-sweep.py
   ```

## Summarizing PR activity over a time window

When the user asks what happened across open PRs in a date window
("summarize activity from last N days"), `pr-list` only gives titles
and timestamps. Follow `references/pr-activity-digest.md`: the working
per-PR `gh` query set (commits / comments / reviews are separate
streams), the review-thread fetch for blocking content, CI rollup
lookup, its jq and fork-head pitfalls, and the presentation order
(blocking → active → stale).

## Pitfalls

- A requested move may already be partially satisfied. Verify against
  the exact target neighbor, not the general area of the class.
- `git checkout -- .` reverts tracked changes but leaves untracked files
  behind. Use `git clean -fd` as well when resetting a plan, then
  inspect `git status --porcelain` for persistent artifacts.
- `git add -A` stages files like `AGENTS.md` that are sometimes mounted
  into the repo root by the environment. Stage intended files
  explicitly.
- `AGENTS.md` is replaced by a symlink to the environment mount after
  worktree creation and after any `git checkout` that restores it. That
  symlink shows as a type-change (`T`) in `git status` and appears in
  `git diff` as a deletion. Before rebasing onto a PR head, run
  `git status --porcelain`; if `AGENTS.md` is dirty, restore it with
  `git checkout -- AGENTS.md` so the rebase is not blocked by unstaged
  changes. Do not stage `AGENTS.md` and do not let it leak into the
  reported diff.
- When rebasing a freshly-created worktree onto a PR head, a symlinked
  `AGENTS.md` may appear as deleted after the rebase completes. Restore
  it with `rm -f AGENTS.md && ln -s /opt/data/cscs-reframe-tests/AGENTS.md
  AGENTS.md` only after the rebase succeeds, and keep it untracked.
- When a maintainer corrects or dismisses your review findings, use
  the `pr-learn` workflow (`learn from PR #N`). It extracts both
  codebase facts for AGENTS.md and bot review hints for MEMORY.md,
  and it deduplicates against existing knowledge before asking for
  approval. Do not save review lessons manually outside that workflow.
- When including the requestor in a PR description, use their Slack
  @username or real name — never the raw member ID (U...), which doesn't
  render on GitHub.
- Do not patch scripts that are mounted read-only from a GitOps repo
  (e.g. `/opt/data/scripts/worktree-sweep.py`). Route fixes through the
  upstream GitOps PR process instead.
- A local branch may be behind because GitHub created server-side merge
  commits. Always run `git fetch origin && git merge --ff-only
  origin/<branch>` before trusting local staleness readings.
- Force-removing a dirty worktree discards uncommitted changes. Inspect
  `git status --porcelain` and get explicit confirmation first.
- When a user says a PR's real intent was documentation-only (or any
  other non-behavioral change), verify the current branch against the
  original `main` version before editing. If the PR already changed
  behavior, explicitly revert that behavior first, then apply the
  description/docstring fix. Do not leave the behavioral change in place
  while only updating text.
- For a plan that opens a NEW PR, `worktree.sh create <slug> 0` is
  valid: it mints branch `bot/pr-0-<slug>` and records PR=0 in the
  thread registry.
