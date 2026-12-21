---
name: pr-review
description: >
  Fetches the diff for a cscs-reframe-tests PR, generates a review comment
  via the LLM, and posts it on GitHub. Use when the user says "review",
  "slack review", or asks to review a PR. "slack review" (e.g. "slack
  review pr 659") asks for the review to be shown in Slack only, without
  posting to GitHub. The reasoning effort defaults to low; the user
  can request "effort low", "effort medium", or "effort high" per review.
  After a review, the user can publish selected remarks to GitHub by ID.
---

## Procedure (follow exactly)

1. Run the review script, replacing `<PR-number>`:

   ```
   bash ${HERMES_SKILL_DIR}/scripts/pr_review.sh <PR-number>
   ```

2. Post the script's **complete stdout** to Slack verbatim. The actual review
   comment lives on GitHub; Slack only gets a confirmation.

## How to run the script (timeout, no execute_code)

Run the script through the **terminal tool directly** — e.g.
`terminal(command="bash ${HERMES_SKILL_DIR}/scripts/pr_review.sh --dry-run <PR-number>", timeout=590)`.
Do **NOT** wrap it in `execute_code`: on a Slack session Hermes puts the
whole `execute_code` script behind a human approval card (the script can
spawn subprocesses), so every review would stop and wait for someone to
click Allow. The script call itself matches **no** dangerous-command rule
(verified against the Hermes 1.0.3 detectors), so the terminal path runs
prompt-free. A review can take a few minutes (LLM read timeout is 300 s) —
pass `timeout=590` (the foreground cap is 600 s); never chain other
commands into the same call, so output stays verbatim.

## Slack-only mode ("slack review")

Use when the user says **"slack review"** (e.g. "slack review pr 659") or
otherwise clearly asks to see the review in Slack without posting it
("preview the review", "review here in Slack only", "review without
posting"). This is also the mode to use when the user wants to curate
before anything reaches GitHub.

1. Run the review script in dry-run mode, replacing `<PR-number>`:

   ```
   bash ${HERMES_SKILL_DIR}/scripts/pr_review.sh --dry-run <PR-number>
   ```

2. Post the script's **complete stdout** (the assembled review) to the
   Slack thread verbatim. **Verbatim means byte-for-byte**: keep the
   order (working-structure block first, then `---`, then the review)
   and keep every line break. Do NOT collapse the working-structure
   block into a sentence, do not move it after the review, and do not
   re-format bullets — put the raw stdout in a fenced code block or
   as-is; a one-paragraph "Working structures & maintainers: ..." is a
   rewrite, not verbatim.

3. Tell the user they can publish any subset of the remarks to GitHub
   by saying e.g. **"publish F1 and F3"** — the findings are tagged
   [high]/[medium]/[low] confidence, and every review (dry-run or not)
   is archived under `$HERMES_HOME/reviews/<PR>/` with machine-readable
   `findings.json`.

Rules for this mode:

- **Do not post a review comment to GitHub.** No `gh pr comment`, no PR
  text edits. The label pass DOES run in dry-run mode (see "Working-structure
  labels"): keeping the `ws-*` labels in sync is idempotent and derived from
  the PR's own diff — "Slack-only" only withholds the review comment. The
  dry-run still performs `gh` calls and one LLM call — that is expected.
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

## Working-structure labels (automatic on EVERY PR interaction)

`pr_review.sh` runs the label pass (`skills/lib/ws_labels.py --apply`)
after collecting the working-structure data, before the LLM call — in
normal and `--dry-run` mode alike, and `--publish` runs it too. The same
pass runs from `pr-greet`, `pr-status`, and after `pr-apply`'s `gh pr
create`. The bot is a Triage collaborator: it applies the derived `ws-*`
labels that exist upstream, and removes a stray `ws-*` or a superseded
`ws-not-set-!` only when a derived replacement is added in the same pass.
With nothing derivable it adds `ws-not-set-!` and keeps any human-set
`ws-*`. Triage cannot create labels. The label pass never aborts the
command — failures go to stderr and the review still posts; its one-line
`summary` appears in the WS block.

## Publishing selected remarks ("publish F1 and F3", "publish high and medium")

Use when the user picks specific findings from a review **in the same
channel where the review ran** (the archive is per-PR under
`$HERMES_HOME/reviews/<PR>/`, shared across dry-run and full mode).
Both forms are supported:

```
bash ${HERMES_SKILL_DIR}/scripts/pr_review.sh --publish <PR-number> F1 F3
bash ${HERMES_SKILL_DIR}/scripts/pr_review.sh --publish <PR-number> --min medium
```

- `--min <level>` publishes every finding at that confidence or above
  ("publish high and medium" → `--min medium`); explicit IDs are
  always allowed and can be combined (`--min low F3`).
- IDs must come from the review the user is reacting to — re-list the
  findings with their confidence if the user is vague ("the tolerance
  one" → find the matching ID in `findings.json` via a quick read and
  confirm before publishing). Never invent IDs; if an ID is not in the
  archive the posted comment says so.
- This mode never calls the LLM and never regenerates the review; it
  posts exactly the selected sections, headed "curated".
- This mode posts to GitHub — only run it on an explicit user request
  naming the remarks (by ID or by confidence threshold).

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

## Diff coverage

The script never shows the reviewer a blind truncation of the diff. It
splits the diff per file, omits `snapshots/` and data files (listing
them by name), and shares a fixed budget across the remaining source
files (none is starved). The posted review opens with a line like
`_Diff coverage: 8 of 33 file(s) in full, 13 partial, 12 data/snapshot
omitted._` — the reviewer only ever saw the files it lists; do not
claim the review covered more than that.

## Verified environment facts

The script probes every reframe API and private-method reference the
diff introduces against the installed ReFrame *before* the LLM call
(`review_probes.py`) and injects a "Verified environment facts" block
into the prompt, together with the PR title/body (validation runs).
Findings are tagged with confidence levels; treat [high] tags backed
by the facts block as verified, and expect the reviewer to ask instead
of asserting when it cannot verify. If the probe block reports
`PROBE NOTE` (reframe unavailable), the review still runs — facts are
simply absent that time.

## Critical rules

- **Post the review on GitHub, not in Slack** — except in Slack-only mode,
  where the dry-run output is the deliverable and GitHub is not touched.
  In normal mode the script calls `gh pr comment` and returns a
  confirmation URL; post only that confirmation in Slack.
- **Do not rewrite or summarize the review in Slack.** The LLM-generated
  review is already on GitHub. The working-structure block, the `_Diff
  coverage: ..._` line and the Label pass line are deterministic script
  output — reproduce them exactly, in the order printed (WS block first,
  `---`, then the review); never merge or relocate them.
- **If the script exits non-zero**, post the exact stderr to Slack and
  stop. Do not hand-generate a review as a fallback — the script is the
  only source of the deterministic working-structure block.
- **If the user has not explicitly asked for a review**, do not run the script.

## Manual override

To post a review you have drafted yourself, save it to a file and run:

```
bash ${HERMES_SKILL_DIR}/scripts/pr_review.sh <PR-number> /path/to/review.txt
```
