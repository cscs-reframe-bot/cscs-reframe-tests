---
name: pr-apply
description: >
  Commits the changes that 'plan' wrote to disk and opens/updates
  the associated PR. Does NOT generate code — only commits and
  pushes what is already there. Use when the user says "apply"
  after a plan.
---

## What this skill does

Commits the uncommitted changes that `plan` created in this
thread's worktree, pushes them, and opens or updates the PR. **Does
not write or modify code** — that was done in `plan`. This
guarantees: what the user saw in `git diff` after `plan` is exactly
what gets committed.

## Procedure

Run each command below as a separate terminal tool call. Do NOT
chain multiple steps into one compound command with `&&` — the
security scanner blocks compound commands whose full effect it
cannot analyze.

1. Locate this thread's worktree. The `WORKTREE=...` and
   `BRANCH=...` lines appear earlier in this thread (the plan step
   posted them) — use those. If the context has scrolled, recover
   them from the per-thread registry:

   ```
   bash ${HERMES_SKILL_DIR}/../lib/worktree.sh status <slug>
   ```

   The slug is this thread's own — minted from the user's prompt at
   plan time. The registry is per-thread, so this can only ever
   find this thread's worktree, never another thread's.

2. Verify there are uncommitted changes to apply:

   ```
   cd <WORKTREE>
   git status --porcelain
   ```

   If the output is empty, check whether the plan was a **PR
   description/title update only** (no code changes expected). If
   so, skip to step 8 to update the PR body via `gh api`.
   Otherwise, post to Slack: "Nothing to apply — the plan phase did
   not create any changes. Run `plan ...` first." Stop. Do NOT
   generate code yourself.

3. Verify we're on the right branch (it must match `BRANCH` from
   step 1 — the worktree was created with it and nothing may
   switch it):

   ```
   current=$(git branch --show-current)
   if [ "$current" != "<BRANCH>" ]; then
       echo "ERROR: expected <BRANCH> but on $current. Run plan first." >&2
       exit 1
   fi
   ```

4. Show the diff one last time (this is what gets committed):

   ```
   git diff
   ```

5. Stage ONLY the files that `plan` modified and commit. The commit
   carries the requestor for traceability — the `REQUESTOR=...` line
   from the registry (step 1). Use the real name and @slack-handle,
   never the raw Slack member ID (U...):

   ```
   git status --porcelain
   git add <file1> <file2> ...    # only files plan changed
   cat > commit_msg.txt <<'EOF'
   <description of the change>

   Requested-by: <REQUESTOR>
   EOF
   git commit -F commit_msg.txt
   ```

   The quoted heredoc delimiter (<<'EOF') is load-bearing: it
   disables shell expansion, so backticks and $( ) in the message
   stay literal instead of executing and mangling the commit.

   If the registry has no requestor, resolve the sender's Slack
   member ID against the requestor registry in the project
   context (AGENTS.md "Requestor registry"): on a hit, set
   REQUESTOR to the credit line silently and proceed; on a miss,
   ask in-thread who to credit. Never ask when the registry
   knows the sender.

   Do NOT use `git add -A` or `git add .` — they stage untracked
   environment artifacts the user never saw in the plan diff.
   AGENTS.md needs no special handling: the worktree setup marks
   it skip-worktree, so it is invisible to git — never shows in
   status, never needs stashing, cannot be staged. Other untracked
   files that aren't part of the plan stay unstaged; mention them
   in your Slack post.

6. Rebase on the latest upstream/main before pushing (prevents
   stale-branch conflicts when main advanced during the plan→apply
   gap):

   ```
   git fetch upstream
   git rebase upstream/main
   ```

   If the rebase fails (conflicts), post the conflicting file names
   to Slack (`git diff --name-only --diff-filter=U`), run
   `git rebase --abort`, and stop. Do NOT force-push to work around
   conflicts — tell the user and let them decide.

7. Push to origin:

   ```
   git push origin "<BRANCH>"
   ```

   If the push is rejected (non-fast-forward because main advanced
   between steps 6 and 7), repeat steps 6-7. Do NOT use `--force`.

8. Open or update the PR. First decide whether this plan is a
   follow-up to an existing bot PR — the thread referenced a
   PR whose head lives in YOUR OWN fork: you ARE cscs-reframe-bot
   and you push to that fork every time you open a PR. There is
   NO access barrier to a bot PR's head branch — never claim
   you cannot push to your own fork. If the plan is a follow-up,
   update THAT PR — never open a second one. Resolve the head,
   then fast-forward it with the plan branch:

   ```
   gh pr view <TARGET-PR> --json headRefName,headRepositoryOwner
   git push origin <PLAN-BRANCH>:<HEAD-REF>
   ```

   The plan branch descends from the PR head, so the push is a
   fast-forward: the existing PR gains the new commit and keeps
   its number, reviews and history — gh pr create is never
   invoked for a follow-up. A human-owned head (the bot cannot
   push to a human's fork) or a fresh fix with no target PR
   falls through to the standard flow below. Check
   deterministically whether one already exists for this branch:

   ```
   gh pr list --repo eth-cscs/cscs-reframe-tests \
       --head "cscs-reframe-bot:<BRANCH>" --state open
   ```

   - If a PR exists: if only the code changed (no title/body
     update needed), confirm the update and post the PR URL. If
     the user also asked to update the PR title or body, use the
     REST API directly (`gh pr edit` fails with a Projects
     (classic) deprecation error on this GitHub instance):

     ```
     gh api repos/eth-cscs/cscs-reframe-tests/pulls/<number> \
         -X PATCH -f title="..." -f body="..."
     ```
   - If no PR exists yet:

     The body opens with the traceability block — requestor,
     working-structure labels, and the maintainers of
     the affected tests — then the summary. Derive the labels
     the same way pr-review does: parse the touched tests'
     `maintainers`, intersect with the WS vocabulary (PA, SSA,
     UE, ...), and apply `ws-<abbr>`. The bot is a Triage
     collaborator and applies the labels itself after `gh pr
     create` via the shared helper (add-only; strays and a
     superseded `ws-not-set-!` are removed only when a
     replacement is derived; labels that don't exist upstream are
     never created — a maintainer must create them):

     ```bash
     python3 "${HERMES_SKILL_DIR}/../lib/ws_labels.py" \
         --pr <PR-number> --apply
     ```

     Write the PR body with a quoted heredoc first (same
     expansion discipline as the commit message):

     ```
     cat > pr_body.txt <<'EOF'
     Requested-by: <REQUESTOR>
     Working-structure labels: ws-<abbr> (applied by the bot)
     Maintainers of affected tests: <WS and usernames>
     <proposed fix summary and link to original PR>
     EOF
     ```

     ```
     gh pr create --repo eth-cscs/cscs-reframe-tests \
         --head "cscs-reframe-bot:<BRANCH>" \
         --base main \
         --title "Fix for PR #<number>: <short description>" \
          --body-file pr_body.txt
     ```

9. Post the diff and the PR URL to Slack. If the label pass

   (`ws_labels.py --pr <number> --apply`) applied or removed labels,
   include its one-line `summary` (e.g. `applied ws-ue` or
   `no label changes`) in the Slack post.
