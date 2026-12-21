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
    --publish)
      # Handled after arg parsing: consumes the PR number + finding ids.
      break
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

# ── Publish mode: post a user-selected subset of an archived review ──
# pr_review.sh --publish <PR-number> F1 F3 [F4 ...]      # explicit ids
# pr_review.sh --publish <PR-number> --min medium        # by confidence
# (--min takes low|medium|high; high+medium for "medium", all for "low";
#  combine with explicit ids: --min low F3 publishes everything.)
# Reads $HERMES_HOME/reviews/<PR>/{review.md,findings.json} (written by
# the generation run), extracts the selected findings' bullet sections
# from the review, and posts them. Never generates an LLM review.
if [ "${1:-}" = "--publish" ]; then
    shift
    PR_NUMBER="${1:?usage: $0 --publish <PR-number> (<finding-id>... | --min <low|medium|high> [finding-id...])}"
    shift
    MIN_CONF=""
    if [ "${1:-}" = "--min" ]; then
        shift
        case "${1:-}" in
            low|medium|high) MIN_CONF="$1"; shift ;;
            *) echo "ERROR: --min expects low, medium, or high (got '${1:-}')" >&2; exit 1 ;;
        esac
    fi
    IDS=("$@")
    if [ -z "$MIN_CONF" ] && [ ${#IDS[@]} -eq 0 ]; then
        echo "ERROR: --publish needs finding ids or --min <level>" >&2
        exit 1
    fi
    REV_DIR="${HERMES_HOME:-/opt/data}/reviews/$PR_NUMBER"
    REVIEW_MD="$REV_DIR/review.md"
    FINDINGS_JSON="$REV_DIR/findings.json"
    [ -f "$REVIEW_MD" ] && [ -f "$FINDINGS_JSON" ] || {
        echo "ERROR: no archived review for PR #$PR_NUMBER under $REV_DIR — run the review first" >&2; exit 1; }
    GH_BIN="${HERMES_HOME:-/opt/data}/.local/bin/gh"
    [ -x "$GH_BIN" ] || GH_BIN="gh"
    REVIEW_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    PUBLISH_FILE="$(mktemp)"
    {
        echo "🤖 Bot review (curated) for PR #$PR_NUMBER — selected remarks, $REVIEW_TS"
        echo
        python3 - "$REVIEW_MD" "$FINDINGS_JSON" "$MIN_CONF" "${IDS[@]}" << 'PUBEOF'
import json, re, sys
review_path, findings_path, min_conf, *ids = sys.argv[1:]
review = open(review_path, encoding="utf-8").read()
findings = json.load(open(findings_path, encoding="utf-8"))["findings"]
by_id = {f["id"]: f for f in findings}
sections = {}
# A finding's section = its '[Fx]' heading line (optionally bulleted and
# bolded: '- **[F1]** ...') up to the next '[Fy]' heading.
marks = [(mm.start(), mm.group(1))
         for mm in re.finditer(
             r"(?m)^\s*(?:[-*]\s+)?\*{0,2}\[(F\d+)\]\*{0,2}", review)]
for i, (pos, fid) in enumerate(marks):
    end = marks[i + 1][0] if i + 1 < len(marks) else len(review)
    sections.setdefault(fid, review[pos:end].rstrip())
RANK = {"low": 1, "medium": 2, "high": 3}
if min_conf:
    floor = RANK[min_conf]
    selected = [f["id"] for f in findings
                if RANK.get(f.get("confidence", "low"), 1) >= floor]
    # explicit ids extend the confidence filter
    selected += [i for i in ids if i not in selected]
else:
    selected = list(ids)
selected = sorted(set(selected), key=lambda x: int(re.sub(r"\D", "", x) or 0))
missing = [i for i in selected if i not in by_id]
if missing:
    print(f"_(requested but not present in the archived findings: "
          f"{', '.join(missing)})_\n")
if not [i for i in selected if i in by_id]:
    print("_(no findings matched the selection)_\n")
for fid in selected:
    f = by_id.get(fid)
    if not f:
        continue
    body = sections.get(fid) or f"- **[{fid}]** ({f['confidence']}) {f['text']}"
    print(body)
    print()
PUBEOF
    } > "$PUBLISH_FILE"
    if ! "$GH_BIN" pr comment "$PR_NUMBER" --repo "$REPO" --body-file "$PUBLISH_FILE"; then
        rm -f "$PUBLISH_FILE"
        echo "ERROR: failed to publish selected remarks to PR #$PR_NUMBER" >&2
        exit 1
    fi
    rm -f "$PUBLISH_FILE"
    echo "Published selected remarks to https://github.com/$REPO/pull/$PR_NUMBER"
    # Label pass on publish too: any PR interaction keeps labels in sync.
    WS_LABELS_BIN="$(dirname "$0")/../../lib/ws_labels.py"
    if [ -f "$WS_LABELS_BIN" ]; then
        python3 "$WS_LABELS_BIN" --pr "$PR_NUMBER" --repo "$REPO" --gh "$GH_BIN" --apply 2>/dev/null \
            | python3 -c 'import json,sys; print("Label pass:", json.load(sys.stdin).get("summary",""))' 2>/dev/null || true
    fi
    exit 0
fi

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

# Large PRs (e.g. 33 files, +2857/-8086) exceed the 128 KiB Linux
# MAX_ARG_STRLEN: passing the diff as ONE argv string (or keeping it in an
# exported env var) dies with "Argument list too long". Stream the diff
# straight to a file and pass the PATH everywhere downstream.
DIFF_FILE="$(mktemp)"
if ! "$GH_BIN" pr diff "$PR_NUMBER" --repo "$REPO" > "$DIFF_FILE"; then
    echo "ERROR: could not fetch diff for PR #$PR_NUMBER" >&2
    exit 1
fi

if [ ! -s "$DIFF_FILE" ]; then
    echo "ERROR: empty diff for PR #$PR_NUMBER" >&2
    exit 1
fi

# Cleanup for the staged big-string temp files (see "Argument list too
# long" note above). Also trap so an early exit doesn't leak them.
cleanup_staged() {
    rm -f "$DIFF_FILE" "${PROBE_BLOCK_FILE:-}" "${PR_BODY_FILE:-}" "${PR_TITLE_FILE:-}"
}
trap cleanup_staged EXIT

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
# PR title + body: the body typically records validation runs ("17/17
# lys PASS") — the strongest ground truth the reviewer LLM can be given.
PR_TITLE=$("$GH_BIN" pr view "$PR_NUMBER" --repo "$REPO" --json title --jq '.title' 2>/dev/null || true)
PR_BODY=$("$GH_BIN" pr view "$PR_NUMBER" --repo "$REPO" --json body --jq '.body' 2>/dev/null || true)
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

# ── Working-structure label pass (Triage collaborator) ──
# Runs on EVERY PR interaction — including --dry-run (Slack-only): the
# label pass is idempotent and derived from the PR's own diff, so keeping
# labels in sync is not part of what "dry-run / Slack-only" withholds
# (that only means: no review comment is posted). Contract in
# ws_labels.py: add only derived `ws-*` labels that exist upstream; remove
# strays / superseded `ws-not-set-!` ONLY when a replacement set is
# derived; never create labels. Failures never abort the review.
WS_LABELS_BIN="$(dirname "$0")/../../lib/ws_labels.py"
WS_LABELS_SUMMARY=""
if [ -f "$WS_LABELS_BIN" ]; then
    echo "Applying working-structure labels ..." >&2
    WS_LABEL_ARGS=(--pr "$PR_NUMBER" --repo "$REPO" --gh "$GH_BIN" --bundle "$WS_BUNDLE" --apply)
    WS_LABELS_ERR="$(mktemp)"
    if WS_LABELS_JSON=$(python3 "$WS_LABELS_BIN" "${WS_LABEL_ARGS[@]}" 2>"$WS_LABELS_ERR"); then
        WS_LABELS_SUMMARY=$(printf '%s' "$WS_LABELS_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("summary",""))' 2>/dev/null || true)
        [ -s "$WS_LABELS_ERR" ] && cat "$WS_LABELS_ERR" >&2
        # Re-read the labels so the review block shows the post-pass state.
        PR_LABELS=$("$GH_BIN" pr view "$PR_NUMBER" --repo "$REPO" --json labels --jq '[.labels[].name]' 2>/dev/null || printf '%s' "$PR_LABELS")
    else
        echo "WARNING: ws_labels.py failed — labels not touched" >&2
        cat "$WS_LABELS_ERR" >&2
    fi
    rm -f "$WS_LABELS_ERR"
else
    echo "NOTE: ws_labels.py not found at $WS_LABELS_BIN — skipping label pass" >&2
fi

# ── Probe pre-pass (deterministic, born 2026-12-14 from PR #702) ──
# A previous review claimed `osext.osgroup` and
# `SlurmJobScheduler._update_timestamp` don't exist — both do
# (osext.py:397, schedulers/slurm.py:471). The reviewer only ever saw
# the diff. review_probes.py checks such claims against the installed
# reframe BEFORE the LLM call and emits a "Verified environment facts"
# block the prompt treats as ground truth. Advisory only: on any
# failure the review proceeds without the block.
PROBE_BIN="$(dirname "$0")/review_probes.py"
PROBE_BLOCK=""
PROBE_BUNDLE=""
if [ -f "$PROBE_BIN" ]; then
    echo "Probing environment facts ..." >&2
    # $DIFF holds the diff TEXT (a shell variable); the probe reads a
    # file, so stage it. A silent skip here would silently disable the
    # whole feature — write errors must be loud.
    PROBE_DIFF="$DIFF_FILE"
    # Extend the bundle with EVERY touched .py file, not just checks/ and
    # config/ — a PR can add its own module (PR #703 touched
    # reframe_reporter/matrix.py, html_renderer.py, uenv_coverage.py …)
    # and the self-method probe greps this bundle for `def _name(`. With
    # only checks/ + config/ in the bundle those files were invisible and
    # every symbol they define came back "not found in reframe tree nor
    # in the PR's touched files" — noise the reviewer had to second-guess.
    PROBE_BUNDLE="$(mktemp)"
    cp "$WS_BUNDLE" "$PROBE_BUNDLE"
    while IFS= read -r f; do
        case "$f" in
            *.py)
                printf '>>>FILE %s\n' "$f" >> "$PROBE_BUNDLE"
                "$GH_BIN" api "repos/$REPO/contents/$f?ref=$HEAD_SHA" --jq '.content' 2>/dev/null \
                    | tr -d '\n' | base64 -d >> "$PROBE_BUNDLE" 2>/dev/null || true
                printf '\n' >> "$PROBE_BUNDLE"
                ;;
        esac
    done <<< "$CHANGED_FILES"
    PROBE_ERR="$(mktemp)"
    if PROBE_BLOCK=$(python3 "$PROBE_BIN" "$PROBE_DIFF" --own-files "$PROBE_BUNDLE" \
        --python "${REFRAME_PYTHON:-/opt/hermes/.venv/bin/python}" 2>"$PROBE_ERR"); then
        [ -n "$PROBE_BLOCK" ] || echo "WARNING: probe pre-pass produced an empty block" >&2
    else
        echo "WARNING: probe pre-pass failed — review proceeds without facts block" >&2
        cat "$PROBE_ERR" >&2
    fi
    rm -f "$PROBE_BUNDLE" "$PROBE_ERR"
else
    echo "NOTE: review_probes.py not found next to pr_review.sh — skipping probe pre-pass" >&2
fi

# Session-unique temp file (plain mktemp, the pattern pr_status.sh
# uses): concurrent reviews of the same PR from different Slack
# threads must not clobber each other's generated text.
GENERATED_FILE="$(mktemp)"

# Same 128 KiB per-argument cap applies to environment variables: stage the
# big strings so a long PR body or a large probe block can't kill the call.
PROBE_BLOCK_FILE="$(mktemp)"
PR_BODY_FILE="$(mktemp)"
PR_TITLE_FILE="$(mktemp)"
printf '%s' "$PROBE_BLOCK" > "$PROBE_BLOCK_FILE"
printf '%s' "$PR_BODY" > "$PR_BODY_FILE"
printf '%s' "$PR_TITLE" > "$PR_TITLE_FILE"

echo "Generating review via $MODEL (budget $MAX_TOKENS tokens, effort $REASONING_EFFORT) ..." >&2
PY_RC=0
API_BASE="$API_BASE" API_KEY="$API_KEY" MODEL="$MODEL" MAX_TOKENS="$MAX_TOKENS" \
REASONING_EFFORT="$REASONING_EFFORT" \
GRUMPY="$GRUMPY" GRUMPY_PERSONALITY="$GRUMPY_PERSONALITY" \
DRY_RUN="$DRY_RUN" \
PR_LABELS="$PR_LABELS" REPO_LABELS="$REPO_LABELS" WS_BUNDLE="$WS_BUNDLE" \
PROBE_BLOCK_FILE="$PROBE_BLOCK_FILE" PR_TITLE_FILE="$PR_TITLE_FILE" PR_BODY_FILE="$PR_BODY_FILE" \
WS_LABELS_SUMMARY="$WS_LABELS_SUMMARY" \
python3 - "$DIFF_FILE" "$PR_NUMBER" "$REPO" "$GENERATED_FILE" << 'PYEOF' || PY_RC=$?
import json, os, re, sys, urllib.request

diff_path, pr_number, repo, out_path = sys.argv[1:5]
with open(diff_path, encoding="utf-8", errors="replace") as f:
    diff = f.read()

api_base = os.environ["API_BASE"]
api_key = os.environ["API_KEY"]
model = os.environ["MODEL"]
max_tokens = int(os.environ.get("MAX_TOKENS", "16384"))
reasoning_effort = os.environ.get("REASONING_EFFORT", "low")
grumpy = os.environ.get("GRUMPY", "false").lower() == "true"
grumpy_path = os.environ.get("GRUMPY_PERSONALITY", "")

def _read_env_file(name):
    path = os.environ.get(name, "")
    if not path:
        return ""
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


# ── Diff budget: spend it on CODE, not on generated snapshot data ──
# A plain head-truncation (the old 30 000-char cut) silently dropped the
# real code when the PR also carried big data files: PR #703's diff is
# 471 304 chars, 67% of it reframe_reporter/snapshots/*.json|*.md, and
# the first 30 000 chars covered only 4 of its 33 files (uenv.py,
# CHANGELOG.md, README.md, test_uenv_inventory.py) — html_renderer.py,
# matrix.py, uenv_coverage.py, results.py and every test file never
# reached the reviewer, which then reported the missing symbols as
# findings. Instead: drop data/snapshot diffs (list them by name), and
# give every source file a fair share of a fixed budget. The reviewer
# also gets an explicit coverage header so it never implies it saw
# everything.
TOTAL_CODE_BUDGET = 90000
MIN_PER_FILE = 4000
MAX_PER_FILE = 16000
DATA_SUFFIXES = (".json", ".lock", ".csv", ".tsv", ".svg", ".snap",
                 ".parquet", ".html", ".pdf")
DATA_BASENAMES = {"uv.lock", "pnpm-lock.yaml", "flake.lock"}


def _is_data_path(path):
    base = path.rsplit("/", 1)[-1]
    return ("/snapshots/" in path or path.startswith("snapshots/")
            or path.endswith(DATA_SUFFIXES) or base in DATA_BASENAMES)


def _split_diff(text):
    """[(path, chunk_text)] in diff order."""
    out = []
    for m in re.finditer(r"(?m)^diff --git a/(\S+) b/", text):
        start = m.start()
        end = text.find("\ndiff --git a/", m.end())
        chunk = text[start:] if end == -1 else text[start:end + 1]
        out.append((m.group(1), chunk))
    return out or [("(diff)", text)]


def _build_diff_bundle(text):
    """Return (prompt_diff_text, coverage_note). Code first; data omitted."""
    chunks = _split_diff(text)
    code = [(p, t) for p, t in chunks if not _is_data_path(p)]
    data = [(p, t) for p, t in chunks if _is_data_path(p)]
    if not code:
        code, data = data, []
    per_file = max(MIN_PER_FILE, min(MAX_PER_FILE,
                   TOTAL_CODE_BUDGET // max(1, len(code))))
    remaining = TOTAL_CODE_BUDGET
    full, partial, dropped, pieces = [], [], [], []
    for path, chunk in code:
        if remaining <= 0:
            dropped.append((path, len(chunk)))
            continue
        cap = min(len(chunk), per_file, remaining)
        if cap >= len(chunk):
            full.append(path)
            pieces.append(chunk)
        else:
            partial.append((path, len(chunk), cap))
            pieces.append(chunk[:cap] +
                          f"\n... [truncated: {len(chunk) - cap} of {len(chunk)}"
                          " chars of this file not shown] ...\n")
        remaining -= cap
    note_lines = [
        "## Diff coverage (computed by the review script — trust it)",
        f"This PR touches {len(chunks)} file(s); the diff below is what you can",
        "review. Findings must be based on what is shown here.",
    ]
    note_lines.append("Shown in full: " + (", ".join(full) if full else "(none)"))
    if partial:
        note_lines.append("Partially shown (per-file cap %d chars): " % per_file
                          + ", ".join(f"{p} ({shown}/{total})"
                                      for p, total, shown in partial))
    if data:
        note_lines.append("Omitted — data/snapshot files, not code "
                          f"({len(data)}): "
                          + ", ".join(f"{p} ({len(t)} chars)"
                                      for p, t in data[:12])
                          + (" …" if len(data) > 12 else ""))
    if dropped:
        note_lines.append("Omitted — code budget exhausted, NOT reviewed: "
                          + ", ".join(f"{p} ({n} chars)" for p, n in dropped))
    note_lines.append(
        "Do NOT raise a finding about a file you were not shown. If a"
        " partially-shown file raises a concern, say it is based on the"
        " shown part only; if a symbol is reported as not found in the"
        " environment facts, treat it as unverified, not as a bug.")
    total_files = len(chunks)
    flat = not partial and not dropped and not data
    if flat:
        summary = f"Diff coverage: all {total_files} file(s) shown in full."
    else:
        bits = [f"{len(full)} of {total_files} file(s) in full"]
        if partial:
            bits.append(f"{len(partial)} partial")
        if data:
            bits.append(f"{len(data)} data/snapshot omitted")
        if dropped:
            bits.append(f"{len(dropped)} not reviewed (budget)")
        summary = "Diff coverage: " + ", ".join(bits) + "."
    return "\n\n".join(pieces) + "\n", "\n".join(note_lines), summary


diff, coverage_note, coverage_summary = _build_diff_bundle(diff)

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
    # Grumpy is a persona, not a license to hallucinate: the same
    # ground-truth contract applies to the personality path (both the
    # personality file and the built-in fallback above).
    if _read_env_file("PROBE_BLOCK_FILE").strip():
        system_msg += (
            " Even in character: the 'Verified environment facts' section"
            " was probed against the installed ReFrame and is ground"
            " truth. Never claim a symbol it marks EXISTS is missing or"
            " undefined, and never enumerate APIs from memory. Keep the"
            " confidence tagging and the findings-json block — grumpiness"
            " changes the tone, not the epistemics.")
else:
    system_msg = "You are a thorough, concise, constructive code reviewer."
    user_prefix = ""
    header = f"🤖 Bot-generated review for PR #{pr_number}\n\n"
    # The probe pre-pass exists because a diff-only reviewer once
    # hallucinated two missing-API blockers (PR #702). The system side
    # carries the same contract as the in-prompt verification rules.
    if _read_env_file("PROBE_BLOCK_FILE").strip():
        system_msg += (
            " You have been given a 'Verified environment facts' section:"
            " it was probed against the installed ReFrame and is ground"
            " truth. Never claim a symbol it marks EXISTS is missing or"
            " undefined, and never enumerate APIs from memory — check the"
            " facts block first. Report FAILED imports as environment"
            " facts, not blockers.")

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
# labels. The bash label pass above has already applied them
# (ws_labels.py, --apply on every PR interaction); this block only
# reports the post-pass state.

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
# The block must render even when NO test file is touched: the label pass
# still runs then (it adds ws-not-set-! and reports its summary), and a
# silent block hid that on PR #703 (2026-12-21 14:28 run: the bot had
# applied ws-not-set-! but the Slack output showed no WS section at all).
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
else:
    block.append("**Maintainers of touched tests:**")
    block.append("- no test files (`checks/*.py`, `uenv_checks/*.py`) touched")
    block.append("")
block.append("**Working-structure labels:**")
if expected:
    for lab in sorted(expected):
        if lab in pr_labels:
            block.append(f"- `{lab}` — set")
        elif lab in repo_labels:
            block.append(f"- `{lab}` — not on the PR (label pass did not apply it)")
        else:
            block.append(f"- `{lab}` — does not exist upstream (a maintainer must create it)")
    stray = [l for l in pr_labels
             if l.startswith("ws-") and l != "ws-not-set-!" and l not in expected]
    for lab in stray:
        block.append(f"- `{lab}` — unmatched by maintainers")
else:
    if "ws-not-set-!" in pr_labels:
        block.append("- no WS derivable — `ws-not-set-!` set")
    else:
        block.append("- no WS derivable — `ws-not-set-!` not set")
if "ws-not-set-!" in pr_labels and expected:
    block.append("- `ws-not-set-!` — superseded by the derived label(s)")
labels_summary = os.environ.get("WS_LABELS_SUMMARY", "").strip()
if labels_summary:
    block.append("")
    block.append(f"*Label pass: {labels_summary}.*")
ws_block = "\n".join(block)

# ── Verified environment facts + PR context, injected into the prompt ──
# PROBE_BLOCK is deterministic output of review_probes.py (hasattr /
# source-grep / config-import probes against the installed reframe).
# The reviewer's only other source is the diff — which is how the
# #702 false blockers happened. The rules below are the contract.
probe_block = _read_env_file("PROBE_BLOCK_FILE").strip()
pr_title = _read_env_file("PR_TITLE_FILE").strip()
pr_body = _read_env_file("PR_BODY_FILE").strip()

MAX_BODY_CHARS = 8000
if len(pr_body) > MAX_BODY_CHARS:
    pr_body = pr_body[:MAX_BODY_CHARS] + "\n... [PR body truncated] ..."

verification_rules = ""
if probe_block:
    verification_rules = """
## Verification rules (mandatory)

- The "Verified environment facts" section below was produced by
  deterministic probes against the installed ReFrame in this
  environment. Treat it as ground truth about the environment.
- NEVER claim that a symbol marked EXISTS there is missing, undefined,
  renamed-away, or likely to raise AttributeError/NameError. If you
  believed otherwise from the diff alone, drop the claim or convert it
  into a question for the author.
- An import reported FAILED there is a fact about this probe
  environment (e.g. a missing optional dependency), NOT a verdict on
  the PR — do not raise it as a blocker.
- Do not enumerate a module's or class's API from memory. Every
  "this doesn't exist / is undefined" claim must be consistent with
  the probed facts, otherwise omit it.
- Validation results recorded in the PR body (e.g. "17/17 test cases
  PASS") are empirical evidence: a claim that a code path crashes
  (AttributeError, import failure) is contradicted by a passing run
  that executes that path, unless you can explain the divergence.
"""

pr_context = ""
if pr_title or pr_body:
    pr_context = f"""
## PR title

{pr_title or "(unavailable)"}
"""
    if pr_body:
        pr_context += f"""
## PR description (author-stated context and validation results)

{pr_body}
"""

prompt = f"""{user_prefix}You are reviewing a pull request for the {repo} repository.
Provide a concise, actionable code review based on the diff below.

Focus on:
- Correctness issues or potential bugs
- Code clarity and maintainability
- Whether the change matches the PR description / intent
- Suggested improvements or questions

Confidence tagging (mandatory): tag every finding with [high],
[medium], or [low] — how sure you are the finding is real and worth
acting on. Rules of thumb:
- [high]: verified against the facts in this prompt (probed symbols,
  validation runs in the PR body) or self-evident from the diff.
- [medium]: plausible, consistent with the diff, but not verifiable
  from the material you were given.
- [low]: a hunch, a question, or anything you would need the runtime
  or repo history to confirm.
Never present an unverified claim without [low] or [medium].

Keep the review brief. Start with a one-line summary, then list specific
findings as bullet points. If the change looks good overall, say so.

Machine-readable findings list (mandatory): after the human review
text, append an HTML-comment block listing every finding, one JSON
object per line, wrapped like this example:

<!-- findings-json
{{"id": "F1", "confidence": "high", "text": "one-line finding summary"}}
{{"id": "F2", "confidence": "low", "text": "..."}}
findings-json -->

IDs must match the [F1], [F2]... labels you put on the bullet points
(label every bullet with its ID). The block is stripped before
posting; it drives per-remark publishing.
{verification_rules}{pr_context}
{coverage_note}

PR diff:
```diff
{diff}
```
{chr(10) + probe_block + chr(10) if probe_block else ""}"""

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

os.environ["REVIEW_TS"] = __import__("datetime").datetime.now(
    __import__("datetime").timezone.utc).isoformat(timespec="seconds")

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

# ── Findings extraction + review archiving ──────────────────────
# The model appends a '<!-- findings-json ... -->' block listing every
# finding with an ID and confidence. It is stripped from the review
# text and archived next to it so a later --publish run can post a
# user-selected subset.
import shutil as _shutil  # local import: only used on this path

FINDINGS_RE = re.compile(
    r"<!--\s*findings-json\s*\n(.*?)findings-json\s*-->", re.DOTALL)
findings = []
m = FINDINGS_RE.search(review)
if m:
    for line in m.group(1).splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
            if isinstance(obj, dict) and obj.get("id"):
                findings.append({
                    "id": str(obj["id"]),
                    "confidence": str(obj.get("confidence", "unknown")),
                    "text": str(obj.get("text", ""))[:200],
                })
        except ValueError:
            continue
    review = (review[:m.start()] + review[m.end():]).rstrip() + "\n"

# Archive review + findings under $HERMES_HOME/reviews/<PR>/ so the
# dry-run/Slack path and a later publish stay decoupled. Never fatal:
# archiving failure must not kill a finished review.
reviews_dir = os.path.join(
    os.environ.get("HERMES_HOME", "/opt/data"), "reviews", str(pr_number))
try:
    os.makedirs(reviews_dir, exist_ok=True)
    with open(os.path.join(reviews_dir, "review.md"), "w",
              encoding="utf-8") as f:
        f.write(review)
    with open(os.path.join(reviews_dir, "findings.json"), "w",
              encoding="utf-8") as f:
        json.dump({
            "pr": pr_number,
            "repo": repo,
            "generated_at": os.environ.get("REVIEW_TS", ""),
            "findings": findings,
        }, f, indent=1)
except OSError as exc:
    sys.stderr.write(f"WARNING: could not archive review: {exc}\n")

if coverage_summary:
    review = header + f"_{coverage_summary}_\n\n" + review
else:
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
        rm -f "$GENERATED_FILE" "$WS_BUNDLE" "$PROBE_BUNDLE" "$DIFF_FILE" "$PROBE_BLOCK_FILE" "$PR_BODY_FILE" "$PR_TITLE_FILE"
        exit 1
    fi
    rm -f "$GENERATED_FILE" "$WS_BUNDLE" "$PROBE_BUNDLE" "$DIFF_FILE" "$PROBE_BLOCK_FILE" "$PR_BODY_FILE" "$PR_TITLE_FILE"
    echo "ERROR: LLM review generation failed for PR #$PR_NUMBER" >&2
    exit 1
fi

if [ "$DRY_RUN" = true ]; then
    echo "--- dry run: review generated, not posted ---" >&2
    cat "$GENERATED_FILE"
    rm -f "$GENERATED_FILE" "$WS_BUNDLE" "$PROBE_BUNDLE" "$DIFF_FILE" "$PROBE_BLOCK_FILE" "$PR_BODY_FILE" "$PR_TITLE_FILE"
    exit 0
fi

echo "Posting review comment ..." >&2
if ! "$GH_BIN" pr comment "$PR_NUMBER" --repo "$REPO" --body-file "$GENERATED_FILE"; then
    rm -f "$GENERATED_FILE" "$WS_BUNDLE" "$PROBE_BUNDLE" "$DIFF_FILE" "$PROBE_BLOCK_FILE" "$PR_BODY_FILE" "$PR_TITLE_FILE"
    echo "ERROR: failed to post review comment to PR #$PR_NUMBER" >&2
    exit 1
fi
rm -f "$GENERATED_FILE" "$WS_BUNDLE" "$PROBE_BUNDLE" "$DIFF_FILE" "$PROBE_BLOCK_FILE" "$PR_BODY_FILE" "$PR_TITLE_FILE"

echo "Review comment posted to https://github.com/$REPO/pull/$PR_NUMBER"
