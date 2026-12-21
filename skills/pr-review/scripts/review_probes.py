#!/usr/bin/env python3
"""review_probes.py — deterministic environment-fact probes for pr_review.sh.

Born from a real miss (2026-12-14, PR #702 Slack review): the reviewer LLM
claimed `osext.osgroup` and `SlurmJobScheduler._update_timestamp` don't
exist — both do (reframe 4.11.0, osext.py:397 / schedulers/slurm.py:471,
the latter renamed from `_update_completion_time` in 4.11). The reviewer
had no way to check: it only ever saw the diff.

This script does the checking BEFORE the LLM call and emits a
"Verified environment facts" block that pr_review.sh injects into the
prompt. The LLM must treat the block as ground truth over its own memory.

Probes (all advisory — this script never fails the review):
  module attrs   `osext.osgroup(` style calls added by the diff → hasattr
                 against the installed reframe, with file:line.
  self-methods   `self._foo(` calls added in scheduler/infra files → grep
                 the reframe tree for `def _foo(` (catches INHERITED
                 methods — the exact class of the #702 false alarm) and
                 the PR's own touched files.
  config imports touched config/**.py files → best-effort import in an
                 isolated subprocess; result reported as a fact (OK /
                 FAILED + traceback tail / UNAVAILABLE), never a verdict.

Usage:
  python3 review_probes.py <diff-file> [--json <out.json>]
         [--reframe-root <path>]   # default: auto-detect installed reframe
         [--own-files <file>]      # '>>>FILE <path>' bundle of the PR's touched
                            # files (same format the pr_review.sh pre-pass
                            # uses) — feeds the self-method grep and the
                            # config-import probes
Exit code is always 0 unless the usage is wrong.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile

# ── Alias resolution ──────────────────────────────────────────────
# Imports usually sit in UNCHANGED context lines, invisible to a diff
# scan — so `osext.osgroup(` on an added line cannot be resolved to a
# module without knowing what `osext` aliases. Resolution is dynamic:
# PRAGMA_IMPORT_RE parses the actual `import X as Y` /
# `from X import Y` lines of the PR's own fetched files (any module,
# not just reframe's), and FALLBACK_ALIASES covers files the pre-pass
# could not fetch. Both maps feed the same probe.
PRAGMA_IMPORT_RE = re.compile(
    r"^[ \t]*(?:from\s+([\w.]+)[ \t]+import[ \t]+([\w*, \t]+)"
    r"|import\s+([\w.]+)(?:[ \t]+as\s+(\w+))?)",
    re.MULTILINE)
# Conservative fallback for reframe.utility pieces (used only when a
# symbol's alias cannot be resolved from fetched file contents).
FALLBACK_ALIASES = {
    "osext": "reframe.utility.osext",
    "rutil": "reframe.utility",
    "safefilepath": "reframe.utility.safefilepath",
    "jsonext": "reframe.utility.jsonext",
    "versioning": "reframe.utility.versioning",
    "color": "reframe.utility.color",
    "sndev": "reframe.utility.sndev",
}


def build_alias_map(own_files):
    """alias -> fully-qualified module, from the PR's own import lines.

    Handles `import reframe.utility.osext as osext`,
    `import reframe.utility.osext` (last component becomes the alias),
    `from reframe.utility import osext, jsonext` and
    `from reframe.utility.osext import osgroup` (name, not module —
    recorded as None so call sites resolve via fallback or are skipped).
    """
    aliases = {}
    for content in own_files.values():
        for m in PRAGMA_IMPORT_RE.finditer(content or ""):
            frm, names, imp, asname = m.groups()
            if imp is not None:
                alias = asname or imp.rsplit(".", 1)[-1]
                aliases[alias] = imp
            elif frm and names:
                for name in names.split(","):
                    name = name.strip().split(" as ")
                    if not name or not name[0]:
                        continue
                    if len(name) == 2:
                        aliases[name[1]] = f"{frm}.{name[0]}"
                    else:
                        # from X import name — a symbol, not a module.
                        aliases.setdefault(name[0], None)
    return aliases


def resolve_expr(expr, attr, alias_map):
    """'alias', 'attr' -> fully-qualified 'module.attr' (or None)."""
    module = alias_map.get(expr, FALLBACK_ALIASES.get(expr))
    if module is None:
        return None
    return f"{module}.{attr}"


# Added lines look like "+    foo = osext.osgroup()" in a unified diff.
ADDED_LINE_RE = re.compile(r"^\+(?!\+\+)(.*)$")
# `alias.attr(` / `alias.attr` on an added line — resolved dynamically.
MODULE_ATTR_RE = re.compile(r"\b([A-Za-z_][\w.]*)\.([A-Za-z_]\w*)\(")
# `self._foo(` — candidate private-method call.
SELF_METHOD_RE = re.compile(r"\bself\.(_[A-Za-z_][A-Za-z0-9_]*)\(")
# diff hunk header: --- a/config/utilities/firecrest_slurm.py
DIFF_FILE_RE = re.compile(r"^diff --git a/(\S+) b/(\S+)$")


def parse_diff(diff_text):
    """Yield (path, added_line) for every added line in a unified diff."""
    current = None
    for line in diff_text.splitlines():
        m = DIFF_FILE_RE.match(line)
        if m:
            current = m.group(2)
            continue
        if current is None:
            continue
        m = ADDED_LINE_RE.match(line)
        if m:
            yield current, m.group(1)


def find_reframe_root(override=None, python=None):
    """Locate the reframe package root (dir containing reframe/__init__.py).

    Discovery runs through `python` when given — the caller's interpreter
    may not have reframe importable (the bot's system python vs the venv
    that owns reframe), so importing here is NOT a valid existence test.
    """
    if override:
        candidate = os.path.join(override, "reframe")
        if os.path.isdir(candidate):
            return os.path.abspath(override), None
        return None, f"--reframe-root has no reframe/ package: {override}"
    python = python or sys.executable
    try:
        proc = subprocess.run(
            [python, "-c",
             "import reframe, os; "
             "print(os.path.dirname(os.path.dirname("
             "os.path.abspath(reframe.__file__))))"],
            capture_output=True, text=True, timeout=30)
        root = proc.stdout.strip()
        if proc.returncode == 0 and root and os.path.isdir(
                os.path.join(root, "reframe")):
            return root, None
        return None, (f"reframe not importable via {python} "
                      f"({proc.stderr.strip().splitlines()[-1] if proc.stderr.strip() else 'no output'})")
    except (OSError, subprocess.SubprocessError) as exc:
        return None, f"could not probe reframe location via {python}: {exc}"


def reframe_version(python):
    """Version string reported by the probed interpreter (None on failure).

    reframe exposes VERSION (a tuple), not __version__ — try both.
    """
    try:
        proc = subprocess.run(
            [python, "-c",
             "import reframe\n"
             "v = getattr(reframe, '__version__', None) or "
             "getattr(reframe, 'VERSION', None)\n"
             "print('.'.join(map(str, v)) if isinstance(v, (tuple, list)) "
             "else (v or 'unknown'))"],
            capture_output=True, text=True, timeout=30)
        if proc.returncode == 0:
            v = proc.stdout.strip()
            return v if v and v != "unknown" else None
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def _count_lines_upto(src, pos):
    """1-based line number of the line containing offset `pos`."""
    return src[:pos].count("\n") + (0 if src[:pos].endswith("\n") else 1)


def probe_module_attr(reframe_root, fq_expr):
    """Probe a fully-qualified `module.attr` against reframe source.

    Returns a fact dict; `fq_expr` is dotted ('reframe.utility.osext.osgroup').
    """
    parts = fq_expr.split(".")
    attr = parts[-1]
    module_parts = parts[:-1]
    # Walk down from the reframe root; the module may be a package or a
    # plain module, so stop at the first level that exists as a file.
    candidates = []
    for split in range(len(module_parts), 0, -1):
        base = os.path.join(reframe_root, *module_parts[:split])
        candidates.append((base + ".py", ".".join(module_parts)))
        candidates.append((os.path.join(base, "__init__.py"),
                           ".".join(module_parts[:split]) or module_parts[0]))
        if os.path.isfile(base + ".py") or os.path.isdir(base):
            break
    found_module = None
    for path, _name in candidates:
        if os.path.isfile(path):
            found_module = path
            break
    expr = fq_expr
    if found_module is None:
        return {"expr": expr, "status": "NO_MODULE", "location": None}
    # Source-level existence (def / class), not runtime hasattr: the probe
    # environment may lack optional deps that a full import would need.
    try:
        with open(found_module, encoding="utf-8", errors="replace") as fh:
            src = fh.read()
    except OSError:
        return {"expr": expr, "status": "NO_MODULE", "location": None}
    for i, line in enumerate(src.splitlines(), 1):
        stripped = line.lstrip()
        if stripped.startswith(("def ", "class ")) and re.match(
                r"^(def|class)\s+" + re.escape(attr) + r"\b", stripped):
            return {"expr": expr, "status": "EXISTS",
                    "location": f"{os.path.relpath(found_module, reframe_root)}:{i}"}
    return {"expr": expr, "status": "MISSING", "location": None}


def probe_self_method(reframe_root, method, own_files=None):
    """Grep-probe self._method across reframe + the PR's own touched files.

    Reports the defining location even when inherited from a reframe base
    class — the #702 failure mode. `own_files` is {path: content}.
    """
    own_files = own_files or {}
    # No ^ anchor and no leading \s group: both would let the match start
    # on a preceding blank line ( \s matches \n ) and skew the line number.
    def_re = re.compile(r"def\s+" + re.escape(method) + r"\s*\(")
    # 1. The PR's own touched files (subclass overrides / helpers).
    for path, content in sorted(own_files.items()):
        m = def_re.search(content)
        if m:
            line = _count_lines_upto(content, m.start())
            return {"name": method, "status": "EXISTS_OWN",
                    "location": f"{path}:{line}",
                    "note": "defined in this PR's touched file"}
    # 2. The installed reframe tree (base classes — inherited methods).
    for dirpath, _dirs, files in os.walk(reframe_root):
        if ".git" in dirpath or "/tests/" in dirpath or dirpath.endswith(
                "/unittests"):
            continue
        for fname in files:
            if not fname.endswith(".py"):
                continue
            fpath = os.path.join(dirpath, fname)
            try:
                with open(fpath, encoding="utf-8", errors="replace") as fh:
                    src = fh.read()
            except OSError:
                continue
            m = def_re.search(src)
            if m:
                line = _count_lines_upto(src, m.start())
                rel = os.path.relpath(fpath, reframe_root)
                return {"name": method, "status": "EXISTS_INHERITED",
                        "location": f"{rel}:{line}",
                        "note": "defined in installed reframe "
                                "(base class), not this PR"}
    return {"name": method, "status": "MISSING", "location": None,
            "note": "not found in reframe tree nor in the PR's touched files"}


def probe_config_import(path, content, python=None):
    """Best-effort isolated import of a touched config file. INFO-only."""
    python = python or sys.executable
    if not (content or "").strip():
        return {"path": path, "status": "UNAVAILABLE",
                "detail": "fetched content empty — cannot probe"}
    with tempfile.TemporaryDirectory(prefix="rfm-probe-") as tmp:
        dest = os.path.join(tmp, path)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "w", encoding="utf-8") as fh:
            fh.write(content)
        try:
            proc = subprocess.run(
                [python, "-c",
                 "import importlib.util as iu; import sys; "
                 "spec = iu.spec_from_file_location('probe_cfg', sys.argv[1]); "
                 "mod = iu.module_from_spec(spec); spec.loader.exec_module(mod)",
                 dest],
                capture_output=True, text=True, timeout=15, cwd=tmp,
                env={**os.environ, "HOME": tmp})
        except subprocess.TimeoutExpired:
            return {"path": path, "status": "UNAVAILABLE",
                    "detail": "import timed out after 15 s"}
        if proc.returncode == 0:
            return {"path": path, "status": "OK", "detail": "import succeeded"}
        # The exception line only: traceback frames carry temp paths that
        # are noise for the reviewer.
        tail = [l for l in proc.stderr.splitlines() if l.strip()]
        return {"path": path, "status": "FAILED",
                "detail": tail[-1] if tail else
                f"exit {proc.returncode} with no stderr"}


def collect(diff_text, reframe_root, own_files=None, python=None):
    own_files = own_files or {}
    alias_map = build_alias_map(own_files)
    module_attrs, self_methods, config_paths = {}, {}, {}
    for path, added in parse_diff(diff_text):
        for expr, attr in MODULE_ATTR_RE.findall(added):
            # Resolve only what the alias map (or fallback) knows; the
            # candidate must start with a known alias or 'reframe.'.
            fq = resolve_expr(expr, attr, alias_map)
            if fq is None and expr.startswith("reframe."):
                fq = f"{expr}.{attr}"
            if fq is None or not fq.startswith("reframe."):
                continue
            module_attrs.setdefault(fq, path)
        for method in SELF_METHOD_RE.findall(added):
            self_methods.setdefault(method, path)
        if re.match(r"^config/.*\.py$", path):
            config_paths.setdefault(path, None)
    results = {
        "module_attrs": [], "self_methods": [], "config_imports": [],
        "warnings": [],
    }
    for fq, path in sorted(module_attrs.items()):
        fact = probe_module_attr(reframe_root, fq)
        fact["diff_path"] = path
        results["module_attrs"].append(fact)
    for method, path in sorted(self_methods.items()):
        fact = probe_self_method(reframe_root, method, own_files)
        fact["diff_path"] = path
        results["self_methods"].append(fact)
    for path in sorted(config_paths):
        content = own_files.get(path)
        if content is None:
            results["config_imports"].append(
                {"path": path, "status": "UNAVAILABLE",
                 "detail": "full content not fetched (non-test file)"})
            continue
        results["config_imports"].append(
            probe_config_import(path, content, python))
    return results


def build_block(results, reframe_version=None):
    """Render the 'Verified environment facts' prompt block."""
    lines = []
    total = (len(results["module_attrs"]) + len(results["self_methods"])
             + len(results["config_imports"]))
    ver = f" {reframe_version}" if reframe_version else ""
    if total == 0:
        lines.append(f"## Verified environment facts (installed ReFrame{ver})")
        lines.append("")
        if results["warnings"]:
            for w in results["warnings"]:
                lines.append(f"- PROBE NOTE: {w}")
        else:
            lines.append("- No new reframe-API or private-method references "
                         "were introduced by this diff; nothing needed "
                         "probing.")
        lines.append("")
        lines.append("Treat these lines as ground truth about the environment.")
        return "\n".join(lines)
    lines.append(f"## Verified environment facts (probed against installed "
                 f"ReFrame{ver})")
    lines.append("")
    for fact in results["module_attrs"]:
        loc = f" — {fact['location']}" if fact.get("location") else ""
        lines.append(f"- `{fact['expr']}` → {fact['status']}{loc}")
    for fact in results["self_methods"]:
        loc = f" — {fact['location']}" if fact.get("location") else ""
        note = f" ({fact['note']})" if fact.get("note") else ""
        lines.append(f"- `self.{fact['name']}()` (in "
                     f"`{fact.get('diff_path', '?')}`) → {fact['status']}"
                     f"{loc}{note}")
    for fact in results["config_imports"]:
        detail = f" — {fact['detail']}" if fact.get("detail") else ""
        lines.append(f"- import `{fact['path']}` → {fact['status']}{detail}")
    if results["warnings"]:
        lines.append("")
        for w in results["warnings"]:
            lines.append(f"- NOTE: {w}")
    lines.append("")
    lines.append("Treat these lines as ground truth about the environment. "
                 "Do NOT claim a symbol listed EXISTS is missing, undefined, "
                 "or likely to raise AttributeError/NameError; a FAILED "
                 "config import is reported as a fact for context, not a "
                 "verdict — config files may need harness state this probe "
                 "does not provide.")
    return "\n".join(lines)


def load_own_files(bundle_path):
    """Parse a '>>>FILE <path>' bundle (same format as the WS pre-pass).

    The bundle is '>>>FILE <path>\\n<full file content>\\n' repeated;
    a path→content dict is returned.
    """
    files = {}
    if not bundle_path or not os.path.isfile(bundle_path):
        return files
    with open(bundle_path, encoding="utf-8", errors="replace") as fh:
        raw = fh.read()
    parts = re.split(r"^>>>FILE (.+)$", raw, flags=re.MULTILINE)
    for i in range(1, len(parts) - 1, 2):
        files[parts[i].strip()] = parts[i + 1]
    return files


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("diff_file")
    ap.add_argument("--json", dest="json_out")
    ap.add_argument("--reframe-root")
    ap.add_argument("--python", default=sys.executable,
                    help="interpreter used for config-import probes and "
                         "version reporting (default: running python)")
    ap.add_argument("--own-files", dest="own_files")
    args = ap.parse_args()

    with open(args.diff_file, encoding="utf-8", errors="replace") as fh:
        diff_text = fh.read()
    reframe_root, warning = find_reframe_root(args.reframe_root, args.python)
    own_files = load_own_files(args.own_files)

    if reframe_root is None:
        results = {"module_attrs": [], "self_methods": [],
                   "config_imports": [], "warnings": [warning]}
        version = None
    else:
        results = collect(diff_text, reframe_root, own_files, args.python)
        version = reframe_version(args.python)
    block = build_block(results, version)
    print(block)
    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as fh:
            json.dump({"reframe_version": version, **results}, fh, indent=1)
    return 0


if __name__ == "__main__":
    sys.exit(main())
