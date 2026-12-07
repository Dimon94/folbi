#!/usr/bin/env python3
"""Unit tests for template/tools/check-governance.py."""

from __future__ import annotations

import importlib.util
import tempfile
from pathlib import Path

SPEC = importlib.util.spec_from_file_location(
    "check_governance", Path(__file__).with_name("check-governance.py")
)
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="tpl-gov-") as tmp:
        root = Path(tmp)
        (root / "tools").mkdir()
        (root / "docs/adr").mkdir(parents=True)
        (root / "docs/architecture").mkdir(parents=True)
        (root / "AGENTS.md").write_text(
            "<initialization></initialization>\n<principle_index>\n- principle-a：desc\n</principle_index>\n",
            encoding="utf-8",
        )
        (root / "CLAUDE.md").write_text("@AGENTS.md\n", encoding="utf-8")
        (root / "tools/AGENTS.md").write_text("## 成员清单\n- `a.sh`：ok\n", encoding="utf-8")
        (root / "tools/CLAUDE.md").write_text("@AGENTS.md\n", encoding="utf-8")
        (root / "tools/a.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
        (root / "docs/architecture/current-system-map.md").write_text("Status: bootstrap\n", encoding="utf-8")
        (root / "docs/deferred-hardening.md").write_text(
            "| 日期 | 条目 | 类别 | 触发场景与影响 | 证据坐标 | 严重度 | 状态 |\n"
            "| --- | --- | --- | --- | --- | --- | --- |\n"
            "| — | — | — | — | — | — | — |\n",
            encoding="utf-8",
        )
        (root / "GLOSSARY.md").write_text(
            "## 词汇索引\n- **Foo**：one\n\n## 词条详情\n**Foo**\n: def\n",
            encoding="utf-8",
        )
        (root / "docs/adr/0001-ok.md").write_text(
            "# Ok\n\nStatus: accepted\n\n## Context\nx\n\n## Decision\ny\n\n## Consequences\nz\n",
            encoding="utf-8",
        )
        (root / "node_modules/pkg").mkdir(parents=True)
        (root / "node_modules/pkg/README.md").write_text("[broken](nope.md)\n", encoding="utf-8")
        (root / ".venv/lib").mkdir(parents=True)
        (root / ".venv/lib/bad.py").write_bytes(b"\xff\xfe# ignored\n")
        assert MOD.run_all(root) == [], MOD.run_all(root)

        (root / "CLAUDE.md").unlink()
        assert any("missing sibling CLAUDE.md" in f for f in MOD.check_claude_parity(root))
        (root / "CLAUDE.md").write_text("@AGENTS.md\n", encoding="utf-8")

        (root / "docs/deferred-hardening.md").write_text(
            "| 日期 | 条目 | 类别 | 触发场景与影响 | 证据坐标 | 严重度 | 状态 |\n"
            "| --- | --- | --- | --- | --- | --- | --- |\n"
            "| 2026-12-01 | x | 安全扫描 | y | z | P1 | Open |\n",
            encoding="utf-8",
        )
        assert any("open P1 entry" in f for f in MOD.check_deferred_hardening(root))

    print("ok: template check-governance unit tests passed")


if __name__ == "__main__":
    main()
