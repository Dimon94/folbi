# Issue tracker

本仓的代码和 issue 目标归个人 GitHub 仓库 `Dimon94/folbi`：

```text
https://github.com/Dimon94/folbi
```

远程仓库已创建（2026-08-20，public，MIT License），上述坐标是事实。

## 约定

- **建 issue**：走 GitHub Web UI；任务明确授权自动化时才用 `gh`。用户已明确选定含建单和打标的调试或 wayfinding 工作流时，复用该授权；批量建票须覆盖实际目标集合。授权判断归 repo://docs/agents/development-workflow.md 第 8 节。
- **读 issue**：按项目坐标打开对应 issue 页面。
- **列 issue**：项目 issue 列表按 label 过滤。
- **评论/关闭/打标**：用 GitHub issue 操作。
- **triage 标签**：五个 canonical 角色与本仓 label 的映射见 repo://docs/agents/issue-tracker.md 第 2 节。
- **PR 关联修复**：PR 描述写 `Closes #<number>`。

## 当 skill 说 "publish to the issue tracker"

当前任务已授权 issue 写入时，在本仓 issue tracker 创建 issue；否则先给可审阅正文。Skill 的发布步骤本身不授予写入权限。

## 当 skill 说 "fetch the relevant ticket"

按编号打开 issue，读描述、labels 和评论。

## 阻断与依赖

阻断语义以 issue body 里的 `Blocked by: #x #y` 文字为准，平台原生链接只做导航。判断“是否解除阻断”要读被引用 issue 的状态是否 closed。

## Wayfinding 编排

/wayfinder 地图与 ticket 在 issue tracker 的表达约定；以下写动作受当前任务授权约束，查询不授权认领或关闭：

- **map（地图）**：一个 issue，label `wayfinder:map`。
- **子 ticket**：普通 issue，label `wayfinder:map-<number>`（归属哪张图）+ `wayfinder:research|prototype|grilling|task`（类型）；body 首行写 `Map: #<number>`。
- **查某图的 frontier**：按 label `wayfinder:map-<number>` 过滤 open issue，再排除带 `wayfinder:claimed` 的、以及 body 中 `Blocked by` 未闭合的。阻断判定规则见上节。
- **认领**：会话开工前给 ticket 加 label `wayfinder:claimed`；做完在 resolution comment 写结论、close issue、回 map 的 Decisions-so-far 追加一行索引。
- `wayfinder:map-<number>` 标签随地图创建即时新建；静态标签（map/claimed/四种类型）在初始化时预建。

## 程序化访问

任务范围内的 issue、GitHub Actions workflow run 与 job 日志查询可用 `gh`，不要求远程写入授权。创建或修改仓库、issue、PR、label、评论以及触发或重跑 Actions 都是写动作；Web UI 与 `gh` 同样按 repo://docs/agents/development-workflow.md 第 8 节判断授权。写后必须回读目标确认；不要把命令退出码当成最终事实。

## 2. Triage 标签

初始化时按目标托管平台替换为实际标签名，并在平台确认标签已存在：

| 语义 | 默认标签 |
| --- | --- |
| 待分诊 | `needs-triage` |
| 缺信息待补充 | `needs-info` |
| 可交由代理执行 | `ready-for-agent` |
| 需人工决策/处理 | `ready-for-human` |
| 不处理 | `wontfix` |
