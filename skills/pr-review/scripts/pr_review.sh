#!/usr/bin/env bash
# pr_review.sh — Review a cscs-reframe-tests PR and post the comment on GitHub.
# Usage:
#   pr_review.sh <PR-number>              # auto-generate review via LLM and post
#   pr_review.sh --grumpy <PR-number>     # use the grumpy-reviewer personality
#   pr_review.sh --dry-run <PR-number>    # Slack-only mode: generate and
#                                         # print the review, do NOT post
#   pr_review.sh --effort <level> <PR-number>  # reasoning effort low|medium|high
#                                         # (default low — the only level that
#                                         # fits the 300s read timeout; medium/high
#                                         # time out on complex PRs, deferred)
#   pr_review.sh <PR-number> <file>       # post the review text from <file>
set -euo pipefail

REPO="eth-cscs/cscs-reframe-tests"
GRUMPY=false
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --grumpy)
      GRUMPY=true
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --effort)
      case "${2:-}" in
        low|medium|high) REASONING_EFFORT="${2:-}" ;;
        *)
          echo "ERROR: --effort expects low, medium, or high (got '${2:-}')" >&2
          echo "Usage: $0 [--grumpy] [--dry-run] [--effort <low|medium|high>] <PR-number> [comment-file]" >&2
          exit 1
          ;;
      esac
      shift 2
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "ERROR: unknown option: $1" >&2
      echo "Usage: $0 [--grumpy] [--dry-run] [--effort <low|medium|high>] <PR-number> [comment-file]" >&2
      exit 1
      ;;
    *)
      break
      ;;
  esac
done

PR_NUMBER="${1:?Usage: $0 [--grumpy] <PR-number> [comment-file]}"
COMMENT_FILE="${2:-}"

API_BASE="${OPENAI_API_BASE:-https://api.inference.cscs.ch/v1}"
# OPENAI_API_KEY is stripped from terminal subprocesses by Hermes
# (_ALWAYS_STRIP_KEYS / _HERMES_PROVIDER_ENV_BLOCKLIST), same as
# GITHUB_TOKEN. Read it from /opt/data/.env (written by the init
# container) when the env var is not set.
API_KEY="${OPENAI_API_KEY:-}"
if [ -z "$API_KEY" ]; then
    API_KEY=$(grep '^OPENAI_API_KEY=' /opt/data/.env 2>/dev/null | cut -d= -f2-)
fi
MODEL="${OPENAI_MODEL:-zai-org/GLM-5.3}"
# Reasoning effort for the review LLM call. GLM-5.3 reasons by
# default and consumes the whole output budget on the reasoning
# chain. Probe 2026-10-29 (api.inference.cscs.ch, vllm-0.31.0):
# flat reasoning_effort is honored — low → 0 reasoning tokens
# (0.26s), medium → 11 (0.44s on a trivial prompt). But the
# side-by-side on PR #659 (2026-10-29) showed the trivial-prompt
# numbers are the floor, not the profile: low completed a real
# review in about a minute; medium exceeded the 300s LLM read
# timeout and produced no review at all. Low is therefore the
# default — the only level that fits the window. Medium/high
# stay selectable via --effort but time out on complex PRs
# until streaming lands (deferred). Precedence: --effort flag
# > REVIEW_REASONING_EFFORT env > default low.
REASONING_EFFORT="${REASONING_EFFORT:-${REVIEW_REASONING_EFFORT:-low}}"
# Output token budget — a safety cap, not a target: with effort
# bounded the model no longer reasons toward the cap. Back at the
# 16k baseline per team decision.
MAX_TOKENS="${REVIEW_MAX_TOKENS:-16384}"
GRUMPY_PERSONALITY="${GRUMPY_PERSONALITY:-/opt/data/cscs-reframe-tests/.opencode/agents/grumpy-reviewer.md}"

# Use the Hermes-managed gh wrapper if available.
GH_BIN="${HERMES_HOME:-/opt/data}/.local/bin/gh"
if [ ! -x "$GH_BIN" ]; then
    GH_BIN="gh"
fi

# ── Manual mode: post the provided file ────────────────────────────
if [ -n "$COMMENT_FILE" ]; then
    if [ ! -f "$COMMENT_FILE" ]; then
        echo "ERROR: comment file not found: $COMMENT_FILE" >&2
        exit 1
    fi
    if ! "$GH_BIN" pr comment "$PR_NUMBER" --repo "$REPO" --body-file "$COMMENT_FILE"; then
        echo "ERROR: failed to post review comment to PR #$PR_NUMBER" >&2
        exit 1
    fi
    echo "Review comment posted to https://github.com/$REPO/pull/$PR_NUMBER"
    exit 0
fi

# ── Auto mode: fetch diff, ask LLM, post comment ───────────────────
if [ -z "$API_KEY" ]; then
    echo "ERROR: OPENAI_API_KEY is not set. Set it in .env.local or pass a comment file." >&2
    exit 1
fi

echo "Fetching diff for PR #$PR_NUMBER ..." >&2
DIFF=$("$GH_BIN" pr diff "$PR_NUMBER" --repo "$REPO")

if [ -z "$DIFF" ]; then
    echo "ERROR: empty diff for PR #$PR_NUMBER" >&2
    exit 1
fi

# ── Working-structure pre-pass (deterministic, flag-only) ────────
# Collect the PR's labels, the repo's label list, and the full
# content of every touched test file (checks/, uenv_checks/). The
# python stage below turns these into the WS & maintainers block
# prepended to the review. Tolerant of gh failures: a failed fetch
# degrades to no block, never a dead review.
echo "Collecting working-structure data ..." >&2
CHANGED_FILES=$("$GH_BIN" pr diff "$PR_NUMBER" --repo "$REPO" --name-only 2>/dev/null || true)
HEAD_SHA=$("$GH_BIN" pr view "$PR_NUMBER" --repo "$REPO" --json headRefOid --jq '.headRefOid' 2>/dev/null || true)
PR_LABELS=$("$GH_BIN" pr view "$PR_NUMBER" --repo "$REPO" --json labels --jq '[.labels[].name]' 2>/dev/null || echo '[]')
REPO_LABELS=$("$GH_BIN" api "repos/$REPO/labels?per_page=100" --jq '[.[].name]' 2>/dev/null || echo '[]')
WS_BUNDLE="$(mktemp)"
while IFS= read -r f; do
    case "$f" in
        checks/*.py|uenv_checks/*.py)
            printf '>>>FILE %s\n' "$f" >> "$WS_BUNDLE"
            "$GH_BIN" api "repos/$REPO/contents/$f?ref=$HEAD_SHA" --jq '.content' 2>/dev/null \
                | tr -d '\n' | base64 -d >> "$WS_BUNDLE" 2>/dev/null || true
            printf '\n' >> "$WS_BUNDLE"
            ;;
    esac
done <<< "$CHANGED_FILES"

# Session-unique temp file (plain mktemp, the pattern pr_status.sh
# uses): concurrent reviews of the same PR from different Slack
# threads must not clobber each other's generated text.
GENERATED_FILE="$(mktemp)"

echo "Generating review via $MODEL (budget $MAX_TOKENS tokens, effort $REASONING_EFFORT) ..." >&2
PY_RC=0
API_BASE="$API_BASE" API_KEY="$API_KEY" MODEL="$MODEL" MAX_TOKENS="$MAX_TOKENS" \
REASONING_EFFORT="$REASONING_EFFORT" \
GRUMPY="$GRUMPY" GRUMPY_PERSONALITY="$GRUMPY_PERSONALITY" \
DRY_RUN="$DRY_RUN" \
PR_LABELS="$PR_LABELS" REPO_LABELS="$REPO_LABELS" WS_BUNDLE="$WS_BUNDLE" \
python3 - "$DIFF" "$PR_NUMBER" "$REPO" "$GENERATED_FILE" << 'PYEOF' || PY_RC=$?
import json, os, re, sys, urllib.request

diff, pr_number, repo, out_path = sys.argv[1:5]
api_base = os.environ["API_BASE"]
api_key = os.environ["API_KEY"]
model = os.environ["MODEL"]
max_tokens = int(os.environ.get("MAX_TOKENS", "16384"))
reasoning_effort = os.environ.get("REASONING_EFFORT", "low")
grumpy = os.environ.get("GRUMPY", "false").lower() == "true"
grumpy_path = os.environ.get("GRUMPY_PERSONALITY", "")

# Truncate very large diffs to stay within context limits.
MAX_DIFF_CHARS = 30000
if len(diff) > MAX_DIFF_CHARS:
    diff = diff[:MAX_DIFF_CHARS] + "\n\n... [diff truncated] ...\n"

if grumpy:
    if grumpy_path and os.path.exists(grumpy_path):
        with open(grumpy_path, encoding="utf-8") as f:
            personality = f.read()
        # Strip YAML frontmatter.
        personality = re.sub(r"^---\n.*?\n---\n", "", personality, count=1, flags=re.DOTALL)
        system_msg = personality.strip()
    else:
        system_msg = (
            "You are a grumpy senior developer with 40+ years of experience. "
            "You are sarcastic and thorough, but your feedback is constructive."
        )
    user_prefix = "Review this diff in your grumpy, sarcastic style.\n\n"
    header = f"🤖 Grumpy bot review for PR #{pr_number}\n\n"
else:
    system_msg = "You are a thorough, concise, constructive code reviewer."
    user_prefix = ""
    header = f"🤖 Bot-generated review for PR #{pr_number}\n\n"

# Include lessons from previous reviews (Hermes memory). The bot
# saves generalizable rules here via the `memory` tool when a
# maintainer corrects or dismisses findings (SOUL.md rule 9).
# This prevents the LLM from repeating the same false positives.
hermes_home = os.environ.get("HERMES_HOME", "/opt/data")
memory_path = os.path.join(hermes_home, "memories", "MEMORY.md")
if os.path.exists(memory_path):
    with open(memory_path, encoding="utf-8") as f:
        memory_content = f.read().strip()
    if memory_content:
        system_msg += (
            "\n\n## Lessons from previous reviews\n"
            "The following lessons have been learned from previous "
            "review corrections. Do NOT repeat findings that "
            "contradict these lessons:\n\n"
            + memory_content
        )

# ── Stage A: deterministic working-structure block ─────────────
# The bash pre-pass collected the PR's labels, the repo's label
# list, and the full content of every touched test file. Parse
# maintainers, classify entries against the WS vocabulary (closed
# set — anything else is a username), and derive expected ws-*
# labels. Flag-only: the bot proposes, maintainers apply.

WS_VOCAB = {
    "DWDI": "Data Warehousing and Data Intelligence",
    "DPS": "DevOps Pipelines Solutions",
    "FM": "Facility Management",
    "IAM": "Identity and Access Management",
    "IS": "Information Security",
    "IRAM": "Innovative Resource Access Methods",
    "NETC": "Network and Cloud",
    "PA": "Platform Automation",
    "SSA": "Scientific Software and Applications",
    "SRM": "Service Reliability Management",
    "SDV": "Solutions Delivery",
    "STOR": "Storage",
    "SYSM": "System Management",
    "UE": "User Environments",
}
WS_LOWER = {k.lower(): k for k in WS_VOCAB}

try:
    pr_labels = json.loads(os.environ.get("PR_LABELS", "[]"))
    repo_labels = json.loads(os.environ.get("REPO_LABELS", "[]"))
except ValueError:
    pr_labels, repo_labels = [], []

touched = {}
bundle_path = os.environ.get("WS_BUNDLE", "")
if bundle_path and os.path.exists(bundle_path):
    with open(bundle_path, encoding="utf-8", errors="replace") as fh:
        raw = fh.read()
    parts = re.split(r"^>>>FILE (.+)$", raw, flags=re.MULTILINE)
    for i in range(1, len(parts) - 1, 2):
        touched[parts[i]] = parts[i + 1]


def _maintainers(content):
    vals = []
    for m in re.findall(r"maintainers\s*=\s*\[(.*?)\]", content, re.DOTALL):
        vals += re.findall(r"['\"]([^'\"]+)['\"]", m)
    return vals


ws_block = ""
if touched:
    expected = set()
    stale = []
    missing = []
    rows = []
    for path in sorted(touched):
        content = touched[path]
        if not content.strip():
            continue  # deleted or unfetchable — not a maintainer source
        vals = _maintainers(content)
        if not vals:
            missing.append(path)
            continue
        ws, users = [], []
        for v in vals:
            lv = v.lower()
            if lv == "vcue":
                stale.append((path, v))
            elif lv in WS_LOWER:
                ws.append(WS_LOWER[lv])
                expected.add(f"ws-{lv}")
            else:
                users.append(v)
        rows.append((path, ws, users))

    block = ["## Working structures & maintainers", ""]
    if rows or missing or stale:
        block.append("**Maintainers of touched tests:**")
        for path, ws, users in rows:
            entries = [f"**{w}**" for w in ws] + users
            block.append(f"- `{path}` — {', '.join(entries) if entries else '(none)'}")
        for path in missing:
            block.append(f"- `{path}` — no maintainers attribute found")
        for path, v in stale:
            block.append(f"- `{path}` — stale `{v}` (pre-re-org; migrate to `UE`)")
        block.append("")
    block.append("**Working-structure labels:**")
    if expected:
        for lab in sorted(expected):
            if lab in pr_labels:
                block.append(f"- `{lab}` — set")
            elif lab in repo_labels:
                block.append(f"- `{lab}` — missing, please apply")
            else:
                block.append(f"- `{lab}` — label does not exist upstream (create it?)")
        stray = [l for l in pr_labels
                 if l.startswith("ws-") and l != "ws-not-set-!" and l not in expected]
        for lab in stray:
            block.append(f"- `{lab}` — set but unmatched by maintainers (verify)")
    else:
        if "ws-not-set-!" in pr_labels:
            block.append("- `ws-not-set-!` — set")
        else:
            block.append("- No working structure in maintainers — suggest `ws-not-set-!` (not set)")
    if "ws-not-set-!" in pr_labels and expected:
        block.append("- `ws-not-set-!` — set; remove once a WS label is applied")
    block.append("")
    block.append("*Flag-only: the bot contributes via fork PRs and cannot set labels; maintainers apply.*")
    ws_block = "\n".join(block)

prompt = f"""{user_prefix}You are reviewing a pull request for the {repo} repository.
Provide a concise, actionable code review based on the diff below.

Focus on:
- Correctness issues or potential bugs
- Code clarity and maintainability
- Whether the change matches the PR description / intent
- Suggested improvements or questions

Keep the review brief. Start with a one-line summary, then list specific
findings as bullet points. If the change looks good overall, say so.

PR diff:
```diff
{diff}
```
"""

req = urllib.request.Request(
    f"{api_base}/chat/completions",
    data=json.dumps({
        "model": model,
        "messages": [
            {"role": "system", "content": system_msg},
            {"role": "user", "content": prompt}
        ],
        "temperature": 0.4,
        "max_tokens": max_tokens,
        "reasoning_effort": reasoning_effort
    }).encode(),
    headers={
        "Content-Type": "application/json",
        "Authorization": f"Bearer {api_key}"
    },
    method="POST"
)

# Write the deterministic working-structure block BEFORE the LLM
# request: an LLM failure must not lose the WS findings — the
# dry-run path still delivers them.
with open(out_path, "w", encoding="utf-8") as f:
    f.write(ws_block)

with urllib.request.urlopen(req, timeout=300) as resp:
    result = json.loads(resp.read())

# Reasoning models (e.g. GLM-5.3) spend max_tokens on the reasoning
# chain first; if the budget runs out during reasoning, content is
# null and finish_reason is "length". Fail with diagnostics instead
# of crashing on .strip().
choice = result["choices"][0]
message = choice.get("message") or {}
content = message.get("content")
reasoning = message.get("reasoning") or message.get("reasoning_content")
if not content or not content.strip():
    if ws_block:
        with open(out_path, "a", encoding="utf-8") as f:
            f.write(
                "\n\n---\n\n"
                "_LLM review generation failed — the deterministic "
                "working-structure findings above still stand._\n"
            )
    sys.exit(
        "ERROR: model returned no review content "
        f"(finish_reason={choice.get('finish_reason')!r}, "
        f"completion_tokens={result.get('usage', {}).get('completion_tokens')}, "
        f"reasoning_present={bool(reasoning)}). "
        "Output budget likely consumed by reasoning - retry "
        "(raise REVIEW_MAX_TOKENS if needed), or set OPENAI_MODEL "
        "to another model."
    )
review = content.strip()

review = header + review

with open(out_path, "a", encoding="utf-8") as f:
    if ws_block:
        f.write("\n\n---\n\n" + review + "\n")
    else:
        f.write(review + "\n")

# Slack-only (dry-run) mode: the review is delivered to the Slack
# thread via stdout — keep it clean, no temp-path noise.
if os.environ.get("DRY_RUN", "false").lower() != "true":
    print(out_path)
PYEOF

if [ "$PY_RC" -ne 0 ]; then
    # LLM generation failed. The deterministic working-structure
    # block was written to the output file before the request, so
    # it survives. Never post a partial comment to GitHub; in
    # dry-run, deliver the block along with the failure.
    if [ "$DRY_RUN" = true ]; then
        echo "ERROR: LLM review generation failed — deterministic block only:" >&2
        cat "$GENERATED_FILE"
        rm -f "$GENERATED_FILE" "$WS_BUNDLE"
        exit 1
    fi
    rm -f "$GENERATED_FILE" "$WS_BUNDLE"
    echo "ERROR: LLM review generation failed for PR #$PR_NUMBER" >&2
    exit 1
fi

if [ "$DRY_RUN" = true ]; then
    echo "--- dry run: review generated, not posted ---" >&2
    cat "$GENERATED_FILE"
    rm -f "$GENERATED_FILE" "$WS_BUNDLE"
    exit 0
fi

echo "Posting review comment ..." >&2
if ! "$GH_BIN" pr comment "$PR_NUMBER" --repo "$REPO" --body-file "$GENERATED_FILE"; then
    echo "ERROR: failed to post review comment to PR #$PR_NUMBER" >&2
    exit 1
fi

echo "Review comment posted to https://github.com/$REPO/pull/$PR_NUMBER"
