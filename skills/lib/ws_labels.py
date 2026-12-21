#!/usr/bin/env python3
"""ws_labels.py — derive and apply working-structure labels on a PR.

Contract (decided 2026-12-18):

  * expected = the `ws-<abbr>` labels derived from the `maintainers`
    attributes of the PR's touched test files (checks/*.py,
    uenv_checks/*.py) against the closed WS vocabulary.
  * add-only by default: the bot only ever adds labels it derived.
  * removal is allowed in exactly two cases, and only when the bot has
    a replacement set (expected non-empty):
      - a stray `ws-*` label not in expected ("unmatched by maintainers"),
      - `ws-not-set-!` once real `ws-*` labels are derived (superseded).
    With expected empty the bot never removes anything — a human-set
    `ws-*` is kept (reported as `kept_human`).
  * labels that do not exist in the repo are never created (Triage
    cannot create labels) — reported in `unknown`.
  * with expected empty and no `ws-not-set-!` on the PR, `ws-not-set-!`
    is added (if it exists in the repo).

Usage:
  ws_labels.py --pr N [--repo OWNER/REPO] [--gh GH_BIN]
               [--bundle WS_BUNDLE] [--apply]

Prints a JSON plan on stdout. --apply performs the POST/DELETE calls;
without it nothing is changed (dry run). Failures never abort the
caller: they land in the JSON (`errors`) and on stderr; exit status
is 0 unless the arguments are wrong.
"""
import argparse
import base64
import json
import os
import re
import subprocess
import sys
import urllib.parse

DEFAULT_REPO = "eth-cscs/cscs-reframe-tests"
NOT_SET = "ws-not-set-!"

WS_VOCAB = {
    "dwdi": "DWDI", "dps": "DPS", "fm": "FM", "iam": "IAM", "is": "IS",
    "iram": "IRAM", "netc": "NETC", "pa": "PA", "ssa": "SSA", "srm": "SRM",
    "sdv": "SDV", "stor": "STOR", "sysm": "SYSM", "ue": "UE",
}


def _run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True)


def _names(value):
    """Accept a JSON list of names, list of label dicts, or a
    `gh pr view --json labels` object. Tolerant of test stubs."""
    if isinstance(value, dict):
        value = value.get("labels", [])
    out = []
    for item in value or []:
        if isinstance(item, str):
            out.append(item)
        elif isinstance(item, dict) and item.get("name"):
            out.append(item["name"])
    return out


def _maintainers(content):
    vals = []
    for m in re.findall(r"maintainers\s*=\s*\[(.*?)\]", content, re.DOTALL):
        vals += re.findall(r"['\"]([^'\"]+)['\"]", m)
    return vals


def _bundle_files(path):
    """Parse the pr_review.sh WS bundle ('>>>FILE <path>' sections)."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        raw = fh.read()
    parts = re.split(r"^>>>FILE (.+)$", raw, flags=re.MULTILINE)
    return {parts[i]: parts[i + 1] for i in range(1, len(parts) - 1, 2)}


def _fetch_touched(gh, repo, pr, errors):
    """Changed checks/*.py + uenv_checks/*.py contents at the PR head."""
    names = []
    p = _run([gh, "pr", "diff", str(pr), "--repo", repo, "--name-only"])
    if p.returncode != 0:
        errors.append(f"changed files: {p.stderr.strip()[:200]}")
        return {}
    names = [ln.strip() for ln in p.stdout.splitlines() if ln.strip()]
    p = _run([gh, "pr", "view", str(pr), "--repo", repo,
              "--json", "headRefOid", "--jq", ".headRefOid"])
    sha = p.stdout.strip()
    touched = {}
    for path in names:
        if not (path.startswith("checks/") or path.startswith("uenv_checks/")):
            continue
        if not path.endswith(".py"):
            continue
        r = _run([gh, "api", f"repos/{repo}/contents/{path}?ref={sha}"])
        if r.returncode != 0:
            touched[path] = ""
            continue
        try:
            touched[path] = base64.b64decode(
                json.loads(r.stdout).get("content", "")).decode(
                    "utf-8", errors="replace")
        except Exception as exc:  # noqa: BLE001 - degrade, never abort
            errors.append(f"contents {path}: {exc}")
            touched[path] = ""
    return touched


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pr", required=True)
    ap.add_argument("--repo", default=DEFAULT_REPO)
    ap.add_argument("--gh", default=os.environ.get("GH_BIN", "gh"))
    ap.add_argument("--bundle", default="")
    ap.add_argument("--apply", action="store_true")
    a = ap.parse_args()
    gh, repo, pr = a.gh, a.repo, str(a.pr)
    errors = []

    # ── derive expected ws-* labels from touched test files ──
    if a.bundle and os.path.exists(a.bundle):
        touched = _bundle_files(a.bundle)
    else:
        touched = _fetch_touched(gh, repo, pr, errors)

    expected, stale = set(), []
    for path in sorted(touched):
        content = touched[path]
        if not content.strip():
            continue
        for v in _maintainers(content):
            lv = v.lower()
            if lv == "vcue":
                stale.append((path, v))
            elif lv in WS_VOCAB:
                expected.add(f"ws-{lv}")

    # ── PR state: never touch merged/closed PRs ──
    p = _run([gh, "pr", "view", pr, "--repo", repo, "--json", "state"])
    try:
        pr_state = (json.loads(p.stdout) or {}).get("state", "OPEN").upper()
    except (ValueError, AttributeError):
        pr_state = "OPEN"
    if pr_state != "OPEN":
        plan = {
            "pr": int(pr) if pr.isdigit() else pr, "repo": repo,
            "apply": a.apply, "pr_state": pr_state,
            "expected": [], "to_add": [], "to_remove": [],
            "applied_add": [], "applied_remove": [],
            "unknown": [], "kept_human": [], "strays": [],
            "stale": [], "errors": [],
            "summary": f"skipped (PR is {pr_state.lower()})",
        }
        print(json.dumps(plan, indent=1))
        return 0

    # ── current label state ──
    p = _run([gh, "pr", "view", pr, "--repo", repo, "--json", "labels"])
    try:
        pr_labels = _names(json.loads(p.stdout))
    except ValueError:
        pr_labels = []
    p = _run([gh, "api", f"repos/{repo}/labels?per_page=100"])
    try:
        repo_labels = set(_names(json.loads(p.stdout)))
    except ValueError:
        repo_labels = set()
    if not repo_labels:
        # unknown repo label set: no writes at all (never guess)
        errors.append("repo labels list unavailable — no label writes")

    pr_set = set(pr_labels)
    strays = sorted(l for l in pr_labels
                    if l.startswith("ws-") and l != NOT_SET
                    and l not in expected)

    to_add, to_remove, unknown, kept_human = [], [], [], []
    if expected:
        to_add = sorted(l for l in expected
                        if l in repo_labels and l not in pr_set)
        unknown = sorted(l for l in expected if l not in repo_labels)
        if repo_labels:
            to_remove = list(strays)
            if NOT_SET in pr_set:
                to_remove.append(NOT_SET)
    else:
        kept_human = list(strays)
        if repo_labels and NOT_SET in repo_labels and NOT_SET not in pr_set:
            to_add = [NOT_SET]

    # ── apply (only with --apply; never fatal) ──
    applied_add, applied_remove = [], []
    if a.apply and repo_labels:
        if to_add:
            cmd = [gh, "api", "-X", "POST",
                   f"repos/{repo}/issues/{pr}/labels"]
            for lab in to_add:
                cmd += ["-f", f"labels[]={lab}"]
            r = _run(cmd)
            if r.returncode == 0:
                applied_add = list(to_add)
            else:
                errors.append(
                    f"add {','.join(to_add)}: {r.stderr.strip()[:200]}")
        for lab in to_remove:
            enc = urllib.parse.quote(lab, safe="")
            r = _run([gh, "api", "-X", "DELETE",
                      f"repos/{repo}/issues/{pr}/labels/{enc}"])
            if r.returncode == 0:
                applied_remove.append(lab)
            else:
                errors.append(
                    f"remove {lab}: {r.stderr.strip()[:200]}")

    if a.apply and repo_labels:
        bits = []
        if applied_add:
            bits.append("applied " + ", ".join(applied_add))
        if applied_remove:
            bits.append("removed " + ", ".join(applied_remove))
        summary = "; ".join(bits) if bits else "no label changes"
    elif to_add or to_remove:
        parts = []
        if to_add:
            parts.append("would add " + ", ".join(to_add))
        if to_remove:
            parts.append("would remove " + ", ".join(to_remove))
        summary = "; ".join(parts)
    else:
        summary = "no label changes"

    plan = {
        "pr": int(pr) if pr.isdigit() else pr,
        "repo": repo,
        "apply": a.apply,
        "expected": sorted(expected),
        "to_add": to_add,
        "to_remove": to_remove,
        "applied_add": applied_add,
        "applied_remove": applied_remove,
        "unknown": unknown,
        "kept_human": kept_human,
        "strays": strays,
        "stale": [{"path": pth, "value": v} for pth, v in stale],
        "errors": errors,
        "summary": summary,
    }
    for e in errors:
        sys.stderr.write(f"ws_labels: {e}\n")
    print(json.dumps(plan, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
