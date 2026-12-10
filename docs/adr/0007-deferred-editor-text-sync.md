# 活跃输入期延迟同步编辑器正文

Status: accepted

Related: repo://docs/architecture/current-system-map.md、repo://Folbi/WorkspaceModel.swift、repo://Folbi/ContentView.swift、repo://Folbi/FolbiApp.swift

## Context

Folbi 支持最大 5 MiB 的 UTF-8 文本文件（`DocumentIO.maximumDocumentBytes`）。原有链路在每次已提交按键后通过 `EditorPane.committedText` 读取 `textView.string`，与 `WorkspaceModel.text` 和 `savedText` 做全量字符串比较，并经 `@Published var text` 广播 `objectWillChange`。

在 5 MiB 文档与数百行已展开文件树下，单次按键会在主线程触发整份缓冲区桥接拷贝、全量字符串比较，以及窗口内所有观察 `WorkspaceModel` 的 SwiftUI 视图与菜单重建。

这里存在真实架构取舍：严格单拷贝规则要求 `WorkspaceModel.text` 始终与编辑器正文逐键同步，但这会直接引入 O(N) 主线程按键开销；延迟同步可把单键开销降为 O(1)，但允许活跃输入期存在最多 600 ms 的临时缓冲区滞后，并要求全部退出与读取路径显式拉取最新正文。

## Decision

### 1. 活跃输入期仅通知脏状态，正文留在编辑器缓冲区

已提交按键在确认 `!textView.hasMarkedText()` 后调用 `WorkspaceModel.noteCommittedEdit(for:revision:)`，不再逐键读取 `textView.string` 或写入 `model.text`。`noteCommittedEdit` 标记存在未落库编辑、仅在 `isDirty` 从 `false` 变为 `true` 时触发 `objectWillChange`，并重置 600 ms 自动保存计时器。

被否方案：在每次按键时使用防抖拷贝但保留 `@Published var text`。该方案在防抖落盘或直接写入时仍会触发全窗口 `objectWillChange`，无法消除菜单与侧栏重建。

### 2. 通过按文档修订号绑定的只读闭包按需拉取正文

`EditorInput` 在 `prepareCoordinator` 注册 `registerLiveTextProvider(_:forDocumentRevision:)`，在 `destroy` 按修订号清理。`WorkspaceModel.flushLiveEditorText()` 按当前 `documentRevision` 拉取 `textView.string`，通过 `CurrentValueSubject` 封装的 `@LiveTextBuffer` 静默更新 `text`（不触发 `objectWillChange`，同时保留 `model.text` 读写与 `model.$text` 观察），并以 O(1) `utf8.count` 预检重算 `isDirty`。

以下路径必须在读取或持久化正文前同步调用 `flushLiveEditorText()`：
- `WorkspaceModel.save()`
- `WorkspaceModel.overwriteDiskFromBuffer(presentsError:)`
- `WorkspaceModel.saveAutomatically()`
- `WorkspaceModel.confirmCanAbandonCurrentDocument()`（覆盖切文件、切根、移除根）
- `ContentView.resignEditorFocus()`（覆盖进入 Markdown 预览与 Git 历史）
- `AppDelegate.handleTermination(for:reply:)`（`applicationShouldTerminate`）

被否方案：把正文真相完全迁出 `WorkspaceModel` 或迁移到 macOS 14+ `@Observable`。前者会破坏现有程序化读写与外部重载契约；后者违反 macOS 13+ 平台约束。

### 3. 配套消除非必要视图重建开销

`EditorThemes` 缓存不可变 `EditorTheme` 静态实例；`EditorPane` 按 `(documentURL, documentRevision)` 记忆 `CodeLanguage`；`FolderTreeView.Coordinator` 在树修订号、根列表、皮肤与选中 URL 未变时跳过 `synchronizeSelection(to:)` 的线性行扫描。

## Consequences

### 正面

- 连续打字期间逐键零 `textView.string` 拷贝、零 `model.text` 写入、稳态零 `objectWillChange` 广播。
- 保留 `model.text` 直接读写、`model.$text` 观察、IME 组合态隔离与外部修改冲突检测。
- 所有保存、预览、切换与退出路径均同步拉取最新正文，不丢字。

### 负面 / 成本

- 若用户在 600 ms 窗口内输入字符后立即删回与 `savedText` 一致，状态栏 `isDirty` 会保持 `true` 直到空闲刷新或显式操作执行 `flushLiveEditorText()` 后清除。
- 任何未来新增读取 `model.text` 的交互入口都必须先调用 `flushLiveEditorText()`。

### 边界

- 本 ADR 冻结：活跃输入期延迟同步协议、600 ms 自动保存刷新窗口、全部退出路径同步拉取不变量，以及 `WorkspaceModel` 继续作为磁盘写入与脏状态唯一 owner 的边界。
- 本 ADR 不裁决：文件大小上限调整、增量文档存储结构或放弃 macOS 13 兼容；若未来切换最低系统版本至 macOS 14+ 并采用细粒度 `@Observable`，应立新 ADR supersede 本记录。
