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
        (root / "tools/AGENTS.md").write_text(
            "上级地图：repo://docs/architecture/current-system-map.md\n\n## 成员清单\n- `a.sh`：ok\n", encoding="utf-8"
        )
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

        (root / "tools/sub").mkdir()
        (root / "tools/sub/b.py").write_text("", encoding="utf-8")
        assert "tools/AGENTS.md: missing member in 成员清单: sub/b.py" in MOD.check_module_inventory(root)
        (root / "tools/sub/AGENTS.md").write_text("## 成员清单\n- `b.py`：ok\n- `gone.py`：old\n", encoding="utf-8")
        inventory = MOD.check_module_inventory(root)
        assert not any(f.startswith("tools/AGENTS.md") for f in inventory), inventory
        assert "tools/sub/AGENTS.md: listed member does not exist: gone.py" in inventory, inventory
        assert any(f.startswith("tools/sub/AGENTS.md: missing parent map line") for f in inventory), inventory
        for path in ("tools/sub/AGENTS.md", "tools/sub/b.py"):
            (root / path).unlink()
        (root / "tools/sub").rmdir()
        assert MOD.check_module_inventory(root) == []

        (root / "docs/deferred-hardening.md").write_text(
            "| 日期 | 条目 | 类别 | 触发场景与影响 | 证据坐标 | 严重度 | 状态 |\n"
            "| --- | --- | --- | --- | --- | --- | --- |\n"
            "| 2026-12-01 | x | 安全扫描 | y | z | P1 | Open |\n",
            encoding="utf-8",
        )
        assert any("open P1 entry" in f for f in MOD.check_deferred_hardening(root))

        (root / "docs/agents").mkdir(parents=True)
        (root / "AGENTS.md").write_text(
            "<initialization></initialization>\n"
            "<on_demand_docs>\n- x → repo://docs/agents/routed.md\n</on_demand_docs>\n",
            encoding="utf-8",
        )
        (root / "docs/agents/routed.md").write_text("# Routed\n", encoding="utf-8")
        (root / "docs/agents/orphan.md").write_text("# Orphan\n", encoding="utf-8")
        reach = MOD.check_on_demand_reachability(root)
        assert any("docs/agents/orphan.md: unreachable" in f for f in reach), reach
        assert not any("routed.md" in f for f in reach), reach
        (root / "docs/agents/orphan.md").unlink()
        assert MOD.check_on_demand_reachability(root) == []

        (root / ".gitignore").write_text("# comment\n*.tmp\n", encoding="utf-8")
        (root / "ci.yml").write_text("# yaml comment\nname: ci\n", encoding="utf-8")
        comments = MOD.check_comments(root)
        assert any(".gitignore:1: comment forbidden" in f for f in comments), comments
        assert any("ci.yml:1: comment forbidden" in f for f in comments), comments
        (root / ".gitignore").write_text("*.tmp\n", encoding="utf-8")
        (root / "ci.yml").write_text("name: ci\n", encoding="utf-8")
        assert MOD.check_comments(root) == []

        (root / "Folbi.xcodeproj").mkdir()
        (root / "README.md").write_text("[Folbi.xcodeproj](Folbi.xcodeproj)\n", encoding="utf-8")
        assert MOD.check_pointers(root) == []
        (root / "README.md").write_text("[missing](does-not-exist.md)\n", encoding="utf-8")
        assert any("README.md:1: broken link does-not-exist.md" in f for f in MOD.check_pointers(root))
        (root / "README.md").unlink()
        (root / "Folbi.xcodeproj").rmdir()

        (root / "docs/adr/0002-old.md").write_text(
            "# Old\n\nStatus: superseded (by ADR 0001)\n\n## Context\nx\n\n## Decision\ny\n\n## Consequences\nz\n",
            encoding="utf-8",
        )
        assert MOD.check_adrs(root) == []
        (root / "docs/adr/0003-bad.md").write_text(
            "# Bad\n\nStatus: draft\n\n## Context\nx\n\n## Decision\ny\n\n## Consequences\nz\n",
            encoding="utf-8",
        )
        assert any("0003-bad.md: missing valid Status" in f for f in MOD.check_adrs(root))

    print("ok: template check-governance unit tests passed")


if __name__ == "__main__":
    main()
