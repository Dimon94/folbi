#!/usr/bin/env python3
"""Enforce mechanically checkable template governance invariants."""

from __future__ import annotations

import io
import os
import re
import subprocess
import sys
import tokenize
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
IGNORED_DIRS = {
    ".git",
    ".worktrees",
    ".ruff_cache",
    "__pycache__",
    "node_modules",
    ".venv",
    "venv",
    "dist",
    "build",
    ".next",
    ".turbo",
}


def iter_files(root: Path, *, name: str | None = None, suffix: str | None = None) -> list[Path]:
    if (root / ".git").exists():
        raw = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
            capture_output=True,
            check=False,
        )
        if raw.returncode == 0:
            matches: list[Path] = []
            for entry in raw.stdout.split(b"\0"):
                if not entry:
                    continue
                path = root / os.fsdecode(entry)
                if not path.is_file() or path.is_symlink():
                    continue
                if any(part in IGNORED_DIRS for part in path.relative_to(root).parts):
                    continue
                if name is not None and path.name != name:
                    continue
                if suffix is not None and not path.name.endswith(suffix):
                    continue
                matches.append(path)
            return sorted(set(matches))
    matches = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in IGNORED_DIRS)
        base = Path(dirpath)
        for fname in sorted(filenames):
            if name is not None and fname != name:
                continue
            if suffix is not None and not fname.endswith(suffix):
                continue
            matches.append(base / fname)
    return matches

PRINCIPLE_LINE_RE = re.compile(r"^- (principle-[a-z-]+)：.+$")
ADR_NAME_RE = re.compile(r"^(\d{4})-[a-z0-9-]+\.md$")
ADR_STATUS_RE = re.compile(r"^Status:\s*(proposed|accepted|superseded(?:\s*\([^)]+\))?|rejected)\s*$", re.MULTILINE)
PLACEHOLDER_RE = re.compile(r"__[A-Z0-9_]+__")
ON_DEMAND_BLOCK_RE = re.compile(r"^<on_demand_docs>\s*\n(.*?)\n^</on_demand_docs>", re.MULTILINE | re.DOTALL)
REPO_RE = re.compile(
    r"repo://([A-Za-z0-9_./-]+?\.(?:md|sh|yml|yaml|json|py|toml))"
    r"(?:\s*第\s*(\d+)\s*节|\s*`?<([a-z_]+)>`?)?"
)
LINK_RE = re.compile(r"\[[^\]]*\]\(([^)]+)\)")
HEADING_RE = re.compile(r"^## ", re.MULTILINE)
HARDENING_CATEGORIES = {
    "深度测试",
    "安全扫描",
    "网络安全",
    "生产加固",
    "性能与容量",
    "可观测性",
    "合规",
    "—",
}
CODE_SUFFIXES = {
    ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".vue", ".svelte", ".py", ".go", ".rs",
    ".swift", ".kt", ".java", ".rb", ".c", ".h", ".cc", ".cpp", ".m", ".mm", ".sh",
}
MEMBERS_SECTION_RE = re.compile(r"^## 成员清单\s*\n(.*?)(?=^## |\Z)", re.MULTILINE | re.DOTALL)
MEMBER_RE = re.compile(r"`([A-Za-z0-9_./-]+)`")
PARENT_MAP_LABEL = "上级地图："
HARDENING_SEVERITIES = {"P0", "P1", "P2", "P3", "—"}
HARDENING_STATUSES = {"Open", "Done", "Dropped", "—"}


def check_claude_parity(root: Path) -> list[str]:
    failures: list[str] = []
    for agents_file in iter_files(root, name="AGENTS.md"):
        claude_file = agents_file.with_name("CLAUDE.md")
        rel = agents_file.relative_to(root)
        if not claude_file.is_file():
            failures.append(f"{rel}: missing sibling CLAUDE.md")
            continue
        if claude_file.read_text(encoding="utf-8").strip() != "@AGENTS.md":
            failures.append(f"{claude_file.relative_to(root)}: must contain only '@AGENTS.md'")
    return failures


def check_pointers(root: Path) -> list[str]:
    failures: list[str] = []
    for doc in iter_files(root, suffix=".md"):
        rel = doc.relative_to(root)
        for lineno, line in enumerate(doc.read_text(encoding="utf-8").splitlines(), start=1):
            for match in REPO_RE.finditer(line):
                target, section, tag = match.groups()
                resolved = root / target
                if not resolved.is_file():
                    failures.append(f"{rel}:{lineno}: repo://{target} not found")
                elif section and len(HEADING_RE.findall(resolved.read_text(encoding="utf-8"))) < int(section):
                    failures.append(f"{rel}:{lineno}: repo://{target} missing section {section}")
                elif tag and f"<{tag}>" not in resolved.read_text(encoding="utf-8"):
                    failures.append(f"{rel}:{lineno}: repo://{target} missing <{tag}>")
            for match in LINK_RE.finditer(line):
                target = match.group(1).split("#")[0]
                if not target or re.match(r"[a-z][a-z0-9+.-]*:", target):
                    continue
                resolved = (doc.parent / target).resolve()
                if not (resolved.is_file() or resolved.is_dir()):
                    failures.append(f"{rel}:{lineno}: broken link {target}")
    return failures


def check_principle_index(root: Path) -> list[str]:
    agents = root / "AGENTS.md"
    if not agents.is_file():
        return []
    match = re.search(r"^<principle_index>\s*\n(.*?)\n^</principle_index>", agents.read_text(encoding="utf-8"), re.MULTILINE | re.DOTALL)
    if not match:
        return []
    failures: list[str] = []
    seen: set[str] = set()
    for line in match.group(1).splitlines():
        stripped = line.strip()
        if not stripped.startswith("-"):
            continue
        m = PRINCIPLE_LINE_RE.match(stripped)
        if not m:
            failures.append(f"AGENTS.md: malformed principle_index bullet: {stripped}")
            continue
        if m.group(1) in seen:
            failures.append(f"AGENTS.md: duplicate principle_index entry: {m.group(1)}")
        seen.add(m.group(1))
    return failures


def owning_module(path: Path, root: Path, module_dirs: set[Path]) -> Path:
    for parent in path.parents:
        if parent in module_dirs or parent == root:
            return parent
    return root


def check_module_inventory(root: Path) -> list[str]:
    module_agents = [p for p in iter_files(root, name="AGENTS.md") if p.parent != root]
    module_dirs = {p.parent for p in module_agents}
    code_files = [p for p in iter_files(root) if p.suffix in CODE_SUFFIXES]
    failures: list[str] = []
    for agents in module_agents:
        text = agents.read_text(encoding="utf-8")
        section_match = MEMBERS_SECTION_RE.search(text)
        if not section_match:
            continue
        module = agents.parent
        rel = agents.relative_to(root)
        if PARENT_MAP_LABEL not in text:
            failures.append(f"{rel}: missing parent map line '{PARENT_MAP_LABEL}repo://...'")
        listed = {m for m in MEMBER_RE.findall(section_match.group(1)) if Path(m).suffix in CODE_SUFFIXES}
        owned = {
            p.relative_to(module).as_posix()
            for p in code_files
            if owning_module(p, root, module_dirs) == module
        }
        for missing in sorted(owned - listed):
            failures.append(f"{rel}: missing member in 成员清单: {missing}")
        for extra in sorted(listed - owned):
            failures.append(f"{rel}: listed member does not exist: {extra}")
    return failures


def check_adrs(root: Path) -> list[str]:
    adr_dir = root / "docs/adr"
    if not adr_dir.is_dir():
        return []
    failures: list[str] = []
    seen_ids: set[str] = set()
    for path in sorted(adr_dir.glob("*.md")):
        if path.name == "README.md":
            continue
        rel = path.relative_to(root)
        m = ADR_NAME_RE.match(path.name)
        if not m:
            failures.append(f"{rel}: ADR filename must match NNNN-lowercase-title.md")
        else:
            if m.group(1) in seen_ids:
                failures.append(f"{rel}: duplicate ADR number {m.group(1)}")
            seen_ids.add(m.group(1))
        text = path.read_text(encoding="utf-8")
        lines = text.splitlines()
        if not lines or not lines[0].startswith("# "):
            failures.append(f"{rel}: missing H1 title")
        elif re.match(r"^#\s+(?:ADR[- ]?)?\d+", lines[0]):
            failures.append(f"{rel}: H1 must not include numeric prefix")
        if not ADR_STATUS_RE.search(text):
            failures.append(f"{rel}: missing valid Status")
        for req in ("## Context", "## Decision", "## Consequences"):
            if req not in text:
                failures.append(f"{rel}: missing section {req}")
        for bad in ("## Alternatives", "## Verification"):
            if bad in text:
                failures.append(f"{rel}: forbidden standalone section {bad}")
    return failures


def check_deferred_hardening(root: Path) -> list[str]:
    path = root / "docs/deferred-hardening.md"
    if not path.is_file():
        return []
    failures: list[str] = []
    table = [line for line in path.read_text(encoding="utf-8").splitlines() if line.strip().startswith("|")]
    if len(table) < 2:
        return ["docs/deferred-hardening.md: missing markdown table"]
    for idx, row in enumerate(table[2:], start=1):
        cells = [c.strip() for c in row.strip().strip("|").split("|")]
        if len(cells) != 7:
            failures.append(f"docs/deferred-hardening.md: row {idx} has {len(cells)} columns, expected 7")
            continue
        _, _, cat, _, _, sev, status = cells
        if cat not in HARDENING_CATEGORIES:
            failures.append(f"docs/deferred-hardening.md: row {idx} invalid category {cat!r}")
        if sev not in HARDENING_SEVERITIES:
            failures.append(f"docs/deferred-hardening.md: row {idx} invalid severity {sev!r}")
        if status not in HARDENING_STATUSES:
            failures.append(f"docs/deferred-hardening.md: row {idx} invalid status {status!r}")
        if sev in {"P0", "P1"} and status not in {"Done", "Dropped"}:
            failures.append(f"docs/deferred-hardening.md: row {idx} has open {sev} entry (stage exit triggered)")
    return failures


def check_glossary(root: Path) -> list[str]:
    path = root / "GLOSSARY.md"
    if not path.is_file():
        return []
    text = path.read_text(encoding="utf-8")
    idx_m = re.search(r"^## 词汇索引\s*\n(.*?)(?=^## |\Z)", text, re.MULTILINE | re.DOTALL)
    det_m = re.search(r"^## 词条详情\s*\n(.*?)(?=^## |\Z)", text, re.MULTILINE | re.DOTALL)
    if not idx_m or not det_m:
        return []
    idx_terms = {m.group(1).strip() for m in re.finditer(r"^- \*\*([^*]+)\*\*：", idx_m.group(1), re.MULTILINE)}
    det_terms = {m.group(1).strip() for m in re.finditer(r"^\*\*([^*]+)\*\*\s*$", det_m.group(1), re.MULTILINE)}
    failures: list[str] = []
    for t in sorted(idx_terms - det_terms):
        failures.append(f"GLOSSARY.md: index term missing in 词条详情: {t}")
    for t in sorted(det_terms - idx_terms):
        failures.append(f"GLOSSARY.md: detail term missing in 词汇索引: {t}")
    return failures


def check_bootstrap_consistency(root: Path) -> list[str]:
    agents = root / "AGENTS.md"
    sysmap = root / "docs/architecture/current-system-map.md"
    if not agents.is_file() or not sysmap.is_file():
        return []
    has_init = "<initialization>" in agents.read_text(encoding="utf-8")
    has_boot = "Status: bootstrap" in sysmap.read_text(encoding="utf-8")
    failures: list[str] = []
    if has_init and not has_boot:
        failures.append("docs/architecture/current-system-map.md: missing 'Status: bootstrap' while <initialization> exists")
    if not has_init:
        if has_boot:
            failures.append("docs/architecture/current-system-map.md: 'Status: bootstrap' remains after <initialization> removed")
        for doc in iter_files(root, suffix=".md"):
            if PLACEHOLDER_RE.search(doc.read_text(encoding="utf-8")):
                failures.append(f"{doc.relative_to(root)}: unresolved placeholder token")
    return failures


def check_on_demand_reachability(root: Path) -> list[str]:
    agents = root / "AGENTS.md"
    docs_dir = root / "docs/agents"
    if not agents.is_file() or not docs_dir.is_dir():
        return []
    match = ON_DEMAND_BLOCK_RE.search(agents.read_text(encoding="utf-8"))
    if not match:
        return []
    reachable: set[str] = set()
    queue: list[str] = [
        m.group(1)
        for m in REPO_RE.finditer(match.group(1))
        if m.group(1).startswith("docs/agents/")
    ]
    while queue:
        rel = queue.pop()
        if rel in reachable:
            continue
        target = root / rel
        if not target.is_file():
            continue
        reachable.add(rel)
        for m in REPO_RE.finditer(target.read_text(encoding="utf-8")):
            nxt = m.group(1)
            if nxt.startswith("docs/agents/") and nxt not in reachable:
                queue.append(nxt)
    failures: list[str] = []
    for doc in sorted(docs_dir.glob("*.md")):
        rel = doc.relative_to(root).as_posix()
        if rel not in reachable:
            failures.append(f"{rel}: unreachable from AGENTS.md <on_demand_docs>; route it or delete dead doc")
    return failures


def check_comments(root: Path) -> list[str]:
    failures: list[str] = []
    for path in iter_files(root, suffix=".py"):
        tokens = tokenize.generate_tokens(io.StringIO(path.read_text(encoding="utf-8")).readline)
        for tok_type, tok_str, (row, col), _, _ in tokens:
            if tok_type == tokenize.COMMENT:
                if row == 1 and col == 0 and tok_str.startswith("#!"):
                    continue
                failures.append(f"{path.relative_to(root)}:{row}: comment forbidden: {tok_str}")
    for path in iter_files(root, name=".gitignore"):
        for row, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            if line.lstrip().startswith("#"):
                failures.append(f"{path.relative_to(root)}:{row}: comment forbidden: {line}")
    for ext in (".yml", ".yaml"):
        for path in iter_files(root, suffix=ext):
            for row, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
                if line.lstrip().startswith("#"):
                    failures.append(f"{path.relative_to(root)}:{row}: comment forbidden: {line}")
    return failures


def run_all(root: Path = ROOT) -> list[str]:
    failures: list[str] = []
    failures.extend(check_claude_parity(root))
    failures.extend(check_pointers(root))
    failures.extend(check_principle_index(root))
    failures.extend(check_on_demand_reachability(root))
    failures.extend(check_module_inventory(root))
    failures.extend(check_adrs(root))
    failures.extend(check_deferred_hardening(root))
    failures.extend(check_glossary(root))
    failures.extend(check_bootstrap_consistency(root))
    failures.extend(check_comments(root))
    return failures


def main() -> int:
    target = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT
    failures = run_all(target)
    if failures:
        print("template governance check failed:")
        for item in failures:
            print(f"  {item}")
        return 1
    print("ok: template governance checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
