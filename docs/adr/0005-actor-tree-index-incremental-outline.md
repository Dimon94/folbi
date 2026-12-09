# 文件树后台扫描归无状态 Actor，侧边栏采用定向增量刷新

Status: accepted

Related: repo://Folbi/DirectoryScannerActor.swift、repo://Folbi/WorkspaceModel.swift、repo://Folbi/FolderTreeView.swift、repo://docs/architecture/current-system-map.md、ADR 0002

## Context

`WorkspaceModel` 此前在 `@MainActor` 同步执行 FSEvents 路径符号链接解析、`FileManager.contentsOfDirectory`、`resourceValues` 检查和 `localizedStandardCompare` 排序；`FolderTreeView.Coordinator` 在每次 `treeRevision` 递增时无条件调用 `outlineView?.reloadData()` 并展开所有根。在大型多根工作区执行构建、切分支或展开大目录时，这两条链路会同时阻塞主线程。

已锁定的事实锚点：

- 平台为 macOS 13+、Swift 5、SwiftUI + AppKit，不引入第三方依赖。
- `WorkspaceModel` 是 `roots`、文件树状态、选中状态与外部文档冲突检查的唯一 canonical owner（repo://docs/architecture/current-system-map.md）。
- 目录列表不变量：不隐藏点文件、不递归符号链接目录、文件夹排在文件前、按 `localizedStandardCompare` 排序。

## Decision

### 1. 引入无状态 `DirectoryScannerActor` 承担全部后台目录 I/O

新增 `DirectoryScannerActor`（repo://Folbi/DirectoryScannerActor.swift），负责符号链接解析、目录枚举、资源属性读取与排序，只返回 `Sendable` 值快照（`DirectoryEntrySnapshot`、`DirectoryScanResult`）。

被否方案（由后台 actor 持有独立目录索引树缓存）：会制造第二份文件树真相，违反单 owner 不变量，并增加与 `WorkspaceModel` 的状态同步复杂度。

### 2. `WorkspaceModel` 维持唯一真相并发布定向更新载荷

`WorkspaceModel` 保留 `roots` 与 `FileNode` 树的唯一写入权：

- 在 `@MainActor` 合并重叠的 `DirectoryChanges` 批次，按 `rootGeneration` 与 `refreshGeneration` 取消被根切换或更新 `.allRoots` 取代的在途扫描任务。
- 收到扫描快照后仅在子项实际变化时更新对应 `FileNode`，递增 `treeRevision` 并记录定向 `TreeUpdate`（`.fullReload` 或 `.reloadNodes([FileNode])`）。
- 文件夹展开与 `createItem` 走异步子节点加载，读错误统一回到 `@MainActor` 经 `presentError` 展示。

### 3. `FolderTreeView.Coordinator` 执行带挂接校验的定向 `reloadItem`

`FolderTreeView.Coordinator` 通过 `model.treeUpdateKind(since:)` 读取自上次同步以来的合并更新：

- 仅当 `roots` 或 `usesBrandSkin` 变化（或更新历史要求 `.fullReload`）时执行 `outlineView?.reloadData()`。
- 收到 `.reloadNodes` 时先按对象身份（`===`）校验目标节点仍挂接在当前 `roots` 下、去重已被祖先覆盖的后代节点，并仅对可见行（`outlineView.row(forItem:) >= 0`）调用 `reloadItem(node, reloadChildren: true)`。

被否方案（仅发布单个最新 `TreeUpdate` 而不保留按版本号合并的历史）：SwiftUI 合并多次 `@Published` 变更后，`updateNSView` 会漏掉中间批次的目标目录。

## Consequences

### 正面

- 后台扫描与主线程 UI 渲染彻底解耦，单目录变动不再触发全表 `reloadData()`。
- `WorkspaceModel` 仍是唯一状态 owner，`DirectoryScannerActor` 无共享可变状态、易于并发取消与回归测试。
- 挂接校验与代次令牌阻断根切换期间的过时快照，防止 `NSOutlineView` 失步或异常。

### 负面 / 成本

- 新增 `Folbi/DirectoryScannerActor.swift` 模块文件，以及 `WorkspaceModel` 中的更新历史队列与任务取消状态机。
- 首次展开未缓存大目录时变为异步填充，UI 先返回 0 子项待后台快照回填后触发定向刷新。

### 边界

- 本 ADR 冻结：`DirectoryScannerActor` 的无状态 worker 边界、`WorkspaceModel` 的单 owner 地位与代次取消机制、`FolderTreeView` 的挂接校验定向刷新策略。
- 本 ADR 不裁决：虚拟滚动、目录项分页或跨进程文件索引服务。若未来需要持久化全仓全文索引，需另立 ADR。
