# tools

L2 模块地图。上级地图：repo://AGENTS.md。

## 成员清单

- `install-hooks.sh`：配置 `core.hooksPath=.githooks`，校验 `.githooks/pre-commit` 执行权限并检测本地 Python 运行时；提交前自动串联 `git diff --cached --check`、`bash tools/check-git.sh`、`python3 -B tools/check-governance.py` 与 `tools/comment-lint/pre-commit`。
- `install-hooks.test.sh`：`install-hooks.sh`、`.githooks/pre-commit` 与 `comment-lint/pre-commit` 回退行为合同测试。
- `check-git.sh`：分支前缀、禁止 `main` 直提与 `wip:` 提交拦截。
- `check-git.test.sh`：`check-git.sh` 合同测试。
- `check-governance.py`：治理不变量检查（`CLAUDE.md` 配对、指针、ADR、延后加固表、词汇表与禁注释）。
- `check-governance.test.py`：`check-governance.py` 合同测试。
- `check-structure.sh`：结构阈值报告（默认只报告 warn，不纳入阻塞型 pre-commit）。
- `check-structure.test.sh`：结构阈值行为检查。
- `comment-lint/check.py`：检查暂存区新增或修改的注释（由 `comment-lint/pre-commit` 调用，优先使用 `uv`，缺省回退至 `python3`）。

## 测试锚点

- `bash -n .githooks/pre-commit tools/comment-lint/pre-commit tools/install-hooks.sh tools/install-hooks.test.sh`
- `bash tools/install-hooks.sh`
- `bash tools/install-hooks.test.sh`
- `bash tools/check-git.test.sh`
- `python3 -B tools/check-governance.test.py`
- `python3 -B tools/check-governance.py`
- `bash tools/check-structure.test.sh`

脚本直接运行；结构检查默认只报告 warn，Skill 缺失明确失败。
