# Visual Testing

UI 功能验收、视觉回归或端到端交互测试时阅读。

## 1. 执行原则

- 必须使用项目确定性脚本 runner 复跑并留下可复用回归用例；禁止用浏览器 MCP / computer-use 手工点按或 LLM 看图打分作为自动化通过标准。
- 复用或扩展现有关键用户旅程用例，不为每次小修堆砌一次性脚本；一次性截图/trace 不得提交入库。

## 2. 锚点优先级与稳定性

- 锚点优先顺序：业务结果断言 → 语义锚点（`role`/`label`/accessibility ID）→ 几何/布局测量 → 像素基线（最后手段）。
- 避免脆弱 CSS/XPath、硬编码坐标和合成 DOM 事件；确需坐标缝时注明原因。
- 固定 viewport、locale、timezone 与动画开关，隔离可重置 fixture；禁止固定 `sleep` 等待，禁止在 CI 中自动 `--update-snapshots`，动态区域做最小遮罩且不掩盖真实回归。
- 新增 `test.skip` 必须关联明确 issue；真机缺口如实报告，不伪造通过。
