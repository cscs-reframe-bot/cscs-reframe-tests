---
name: pr-review
description: >
  Fetches the diff for a cscs-reframe-tests PR, generates a review comment
  via the LLM, and posts it on GitHub. Use when the user says "review",
  "slack review", or asks to review a PR. "slack review" (e.g. "slack
  review pr 659") asks for the review to be shown in Slack only, without
  posting to GitHub. The reasoning effort defaults to low; the user
  can request "effort low", "effort medium", or "effort high" per review.
---

## Procedure (follow exactly)

1. Run the review script, replacing `<PR-number>`:

   ```
   bash ${HERMES_SKILL_DIR}/scripts/pr_review.sh <PR-number>
   ```

2. Post the script's **complete stdout** to Slack verbatim. The actual review
   comment lives on GitHub; Slack only gets a confirmation.

## Slack-only mode ("slack review")

Use when the user says **"slack review"** (e.g. "slack review pr 659") or
otherwise clearly asks to see the review in Slack without posting it
("preview the review", "review here in Slack only", "review without
posting"). The review is delivered to the Slack thread and GitHub is
not touched.

1. Run the review script in dry-run mode, replacing `<PR-number>`:

   ```
   bash ${HERMES_SKILL_DIR}/scripts/pr_review.sh --dry-run <PR-number>
   ```

2. Post the script's **complete stdout** (the assembled review) to the
   Slack thread verbatim.

Rules for this mode:

- **Do not post anything to GitHub.** No `gh pr comment`, no PR edits, no
  labels. The dry-run still performs read-only `gh` calls and one LLM
  call — that is expected and not a leak.
- If the request mixes both signals (e.g. "review pr 659 but show me
  here first"), ask in-thread which mode the user wants before running.
- If no PR number is given, ask which PR before running.
- **On script failure, report and stop.** Post the exact stderr to the
  thread and stop — do NOT hand-generate a review as a fallback. The
  deterministic working-structure block is part of the deliverable and
  only the script produces it; on LLM failure the script still emits
  that block, so post it along with the error.
- The review stays in Slack unless the user explicitly asks to post it
  to GitHub later — do not offer GitHub as a closing question.

## Reasoning effort

The review runs at effort **low** by default — the only level that
fits the script's 300-second LLM read timeout (empirically verified
2026-10-29: low completed a real review in about a minute; medium
timed out and produced no review). The user can ask for another
level per review by saying "effort <level>":

- "slack review pr 659 effort low" → run with `--dry-run --effort low`
  (the default — fast and safe)
- "review pr 659 effort medium" → run with `--effort medium`
  (deeper analysis, but can exceed the read timeout on complex
  PRs — streaming support is deferred)

Valid levels are low, medium, and high — anything else is a usage
error; report the script's error message and stop. The script's
LLM read timeout is fixed; report the failure, do not promise a
retry with a longer timeout.

## Critical rules

- **Post the review on GitHub, not in Slack** — except in Slack-only mode,
  where the dry-run output is the deliverable and GitHub is not touched.
  In normal mode the script calls `gh pr comment` and returns a
  confirmation URL; post only that confirmation in Slack.
- **Do not rewrite or summarize the review in Slack.** The LLM-generated
  review is already on GitHub.
- **If the script exits non-zero**, post the exact stderr to Slack and
  stop. Do not hand-generate a review as a fallback — the script is the
  only source of the deterministic working-structure block.
- **If the user has not explicitly asked for a review**, do not run the script.

## Manual override

To post a review you have drafted yourself, save it to a file and run:

```
bash ${HERMES_SKILL_DIR}/scripts/pr_review.sh <PR-number> /path/to/review.txt
```
