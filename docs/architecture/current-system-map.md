# Current System Map

Status: active

## 当前事实

- 产品、仓库、Xcode 工程、scheme 和 Swift 模块：Folbi。
- 平台：macOS 13+；Swift 5 语言模式；SwiftUI + AppKit。
- 编辑器：CodeEditSourceEditor 0.15.2，经 Swift Package Manager 精确锁定。
- Markdown 渲染库：MarkdownUI 2.4.1，经 Swift Package Manager 精确锁定；传递依赖 NetworkImage、swift-cmark。
- Git 只读引擎：libgit2 1.9.2（`ibrahimcetin/libgit2`），经 Swift Package Manager 精确锁定（ADR 0006）。
- 入口：`FolbiApp` 的单窗口 SwiftUI scene；`WindowSurfaceBridge` 把唯一外观选择投影到 AppKit 窗口壳层。
- 本地运行：`script/build_and_run.sh` 统一执行关闭旧进程、构建和启动；`.codex/environments/environment.toml` 将 Codex `Run` 动作指向该脚本。
- 持久状态：用户打开的本地文件；外观模式设置存于 UserDefaults（键 `appearanceMode`）；最近文件夹列表以标准化路径数组存于 UserDefaults（键 `recentFolderPaths`）；应用不维护数据库或配置服务。编辑器主题选择只在当前会话生效，启动时使用 Default。
- 权限边界：首版为未沙盒化本地应用，直接访问用户选择的根文件夹。
- 外部系统：GitHub 远程仓库 `Dimon94/folbi`（2026-08-20 创建，public，issue tracker 与 wayfinding 编排所在）；CI 尚未创建。

## 链路

    FolbiApp -> WindowSurfaceBridge -> NSWindow 背景与标题栏投影
      |
      +-> ContentView / FolderTreeView / FolbiCommands -> WorkspaceModel（经 WorkspaceTreeState / DocumentStatusState / DocumentBufferState 只读子存储按域投影） -> DirectoryScannerActor / FileManager / FSEvents -> 本地文件夹
                                      |
                                      +-> EditorPane -> CodeEditSourceEditor -> CodeEditLanguages
                                      +-> ImagePanel（当前图片，内容源 = 图片文件；品牌皮肤只换承载表面） -> ImageOpenPolicy 判定 -> GIF 走 AnimatedImageView（NSImageView 包装，按帧时长播放）；其余格式走 ImageIO 降采样
                                      +-> FilePreviewView（只读文件预览，内容源 = 选中的文件 URL） -> PDFKit / Quick Look
                                      +-> MarkdownPreviewView（预览模式，内容源 = 编辑缓冲区；品牌皮肤换 Folbi Markdown 主题与承载表面） -> FenceAwareChunker 分块（后台线程） -> 每块一个 MarkdownUI 视图（LazyVStack 懒渲染） -> PreviewImageProvider -> ImagePathResolver（本地）/ MarkdownUI 默认网络加载（http(s)）
                                      +-> GitHistoryView（历史模式，内容源 = GitHistoryModel） -> GitRepositoryReader（actor） -> libgit2（进程内只读）

## 模块

| Module | Owns | Does not own | Public interface | Verification |
| --- | --- | --- | --- | --- |
| `FolbiApp` / `WindowSurfaceBridge` | `appearanceMode` UserDefaults 偏好、单窗口入口与窗口壳层投影 | 工作区、编辑器主题、内容状态、第二份外观状态 | `FolbiApp` scene、`WindowSurfaceBridge.update` | `AppearanceModeTests` + repo://docs/qa/2026-08-30-brand-upgrade-smoke.md |
| `WorkspaceModel` | 有序根文件夹组（`roots`，由模型集中写入）、最近文件夹、启动恢复、内容选中、编辑缓冲区（活跃输入期延迟同步，见 ADR 0007）、当前会话的编辑器主题选择、选中分流、自动保存与显式保存、冲突裁决、文件树差异应用与定向更新载荷（`treeUpdate` / `treeRevision`）、根代次取消令牌与 Git 历史模型句柄（活动根 URL 变化时重建，活动根 = 选中项所在根，无选中时为首个根）；并持有三个 `@MainActor` `ObservableObject` 只读子存储（`WorkspaceTreeState`、`DocumentStatusState`、`DocumentBufferState`，`fileprivate(set)`）按域向视图与命令投影 | 编辑器颜色、图片和文件预览渲染、Git 会话状态、后台目录扫描执行细节 | `tree`、`status`、`buffer`、`roots`、`openRootFolder`、`restoreRootFoldersAtLaunch`、`addRootFolder`、`chooseFolderToAdd`、`removeRootFolder`、`root(containing:)`、`openFile`、`noteCommittedEdit`、`flushLiveEditorText`、`loadChildrenIfNeeded`、`treeUpdateKind(since:)` 与转发属性 / `$text` / `$hasExternalConflict` | `MultiRootScenarioTests`、`FolbiCoreTests`、`WorkspaceStateIsolationTests`、`DirectoryScannerTests`、`FilePreviewScenarioTests`、`WorkspaceModelImageRoutingTests`、`WorkspaceModelRecentFoldersTests`、`EditorThemesTests`、`GitHistoryModelTests` + app build |
| `DirectoryScannerActor`（repo://Folbi/DirectoryScannerActor.swift） | 后台目录枚举、符号链接解析、资源属性读取与 `localizedStandardCompare` 排序，输出无状态 `Sendable` 快照（`DirectoryEntrySnapshot` / `DirectoryScanResult`） | 工作区根列表、选中状态、磁盘写操作、文件树长期缓存 | `readEntries`、`readChildren`、`scan` | `DirectoryScannerTests` |
| `WorkspaceContent`（repo://Folbi/WorkspaceContent.swift） | 内容选中的互斥类型与文件分流，先复用 `ImageOpenPolicy`，再判断预览扩展名，最后走文档路径 | 内容选中的当前值、渲染与文件写入 | `WorkspaceContent(fileURL:)`、`FilePreviewFormat` | `FilePreviewScenarioTests`、`WorkspaceModelImageRoutingTests` |
| `RecentFolderList` | 最近文件夹的路径标准化、MRU 去重、10 条上限、移除、清空和菜单条目投影 | 持久读写与根文件夹打开 | `record`、`remove`、`clear`、`paths`、`menuItems` | `RecentFolderListTests` |
| `RecentFoldersStore` | 分别读写 UserDefaults 的 `recentFolderPaths` 和 `rootFolderPaths`。后者保存有序路径，区分缺少记录（`nil`）和空组（`[]`） | MRU 规则与工作区状态 | `load`、`save`、`loadRootFolderPaths`、`saveRootFolderPaths` | `RecentFoldersStoreTests`、`MultiRootScenarioTests` |
| `FileNode` | 一个目录的惰性子节点快照与增量快照应用 | 全局选择、磁盘写入 | `loadChildren`、`applyChildrenSnapshot`、`setLoadedChildren`、`loadedDirectoryDescriptor` | `FolbiCoreTests`、`DirectoryScannerTests` |
| `GitHistoryModel` | 当前 Git 仓库、提交列表分页、选中提交、选中文件、patch 结果与三栏加载态 | 工作区状态、UI、Git 写操作 | 异步 `init?(rootFolderURL:)`、`enterHistory`、`loadNextPage`、`selectCommit`、`selectFile` 与可观察状态 | `GitHistoryModelTests` |
| `GitRepositoryReader` | 基于 `libgit2` 的进程内只读 Swift `actor`（向上发现、分页 revwalk、根提交感知与重命名检测、1 MiB 回调中止 patch、协同取消与错误映射） | Git 会话状态、UI、Git 写操作 | 异步 `repositoryTopLevel`、`commits`、`changedFiles`、`patch` | `GitRepositoryReaderTests` |
| `FolderTreeView` | `NSOutlineView` 按顺序把 `roots` 全部投影为顶层项、按定向更新载荷对已挂接节点调用 `reloadItem(_:reloadChildren: true)`（仅根列表或品牌皮肤变更时回退 `reloadData()`）、展开未加载目录时请求异步加载，以及右键菜单（仅根节点有「从侧边栏移除」） | 文件树真相、后台磁盘扫描 | SwiftUI representable | `MultiRootScenarioTests` S10–S11、`DirectoryScannerTests` / 手工交互 |
| `ContentView` / `EditorPane` | 窗口布局、工具栏、基础品牌表面投影、编辑器绑定（提交已确认编辑通知并注册实时正文拉取闭包）、主题选择器可见性、内容选中投影、Markdown 预览（切换前同步拉取最新正文）和历史模式切换、历史期间保持文档编辑器栈挂载、两类空态角色图与一次性进入动效 | 外观选择、主题偏好、磁盘状态、互斥不变量 | SwiftUI views | `FilePreviewScenarioTests`、`EmptyStateEntrancePolicyTests`、`FolbiCoreTests` + app build / repo://docs/qa/2026-08-30-brand-upgrade-smoke.md |
| `GitHistoryView` | 三栏历史视图布局（HSplitView 可拖分隔线）与选中联动（提交 → 变更文件 → 单文件差异，List 原生选中）、提交列表滚动分页（List 末项 anchor 触发）、品牌皮肤的三栏容器、表头、列表选中态、分隔线与差异 hunk/gutter 表面投影、变更文件状态徽标（新增/修改/删除/重命名）、统一单列内联差异行解析与双 gutter 行号、行级懒渲染（`InlineDiffView`）、合并/二进制/超限/失败内联占位 | Git 会话状态、Git 写操作、外观选择 | `GitHistoryView`、`InlineDiffView` | `GitHistoryViewTests` + app build / 手工交互 |
| `MarkdownPreviewView` | Markdown 预览的分块懒渲染、「是否可预览」判定与品牌主题投影 | 磁盘状态、编辑缓冲区内容、外观选择 | `MarkdownPreviewView`、`MarkdownPreviewability.isPreviewable` | `MarkdownPreviewabilityTests` + app build / 手工设计 QA |
| `FenceAwareChunker` | Markdown 源文本按顶层块边界的 fence 感知切分（纯函数） | 磁盘状态、缓冲区状态 | `FenceAwareChunker.split` | `FenceAwareChunkerTests` |
| `ImagePathResolver` | Markdown 本地图片路径的文档目录解析、根文件夹边界与可读性判定 | 网络加载、图片解码与渲染 | `ImagePathResolver.resolve` | `ImagePathResolverTests` |
| `ImageOpenPolicy` | 图片打开策略的内容白名单与 1 亿像素上限 | 图片解码、展示与选中分流 | `ImageOpenPolicy.evaluate` | `ImageOpenPolicyTests` |
| `ImagePanel` | 当前图片的 GIF 动画播放（`AnimatedImageView` 包装 `NSImageView`）、非 GIF 的 ImageIO 降采样、适应窗口布局、品牌承载表面与超限/解码失败占位 | 白名单与像素上限（复用 `ImageOpenPolicy`）、选中分流、图片像素语义 | `ImagePanel`、`ImagePanel.load` | `ImagePanelTests` + app build / 手工设计 QA |
| `FilePreviewView` / `PreviewShellView`（repo://Folbi/FilePreviewView.swift） | 异步载入 PDF 与 Office 只读预览、内联 PDF 密码解锁卡片（不持久化密码）、缺失/损坏占位、底部 `PreviewStatusBar` 与手动重新载入，以及在修订更新或切换时刷新与释放 `PDFView` / `QLPreviewView` | 内容选中、文件分流、密码持久化、磁盘监控与磁盘写入 | `PreviewShellView`、`PreviewStatusBar`、`FilePreviewView`、`FilePreviewView.load`、`FilePreviewView.loadAsync`、`FilePreviewView.unlockPDF` | `FilePreviewScenarioTests` |
| `PreviewImageProvider` | 预览图片的本地、http(s) 与占位分支；本地图片解码 | 本地路径边界规则、远程网络传输 | `PreviewImageProvider.makeImage`、`PreviewImageProvider.classify` | `PreviewImageProviderTests` + app build / 手工交互 |
| `EditorThemes` | Default、GitHub、Solarized 明暗映射，以及奶油色固定 Folbi 编辑器主题 | 主题偏好、文档内容 | `EditorThemes.effectiveTheme`、`EditorThemes.theme` | `EditorThemesTests` + app build / 手工设计 QA |
| `AppearanceMode` | 外观模式四态、到 `ColorScheme` 的映射、菜单展示名和品牌皮肤判定；持久 owner 为 `FolbiApp` 的 `@AppStorage("appearanceMode")` | 具体品牌配色、工作区与磁盘状态 | `AppearanceMode` enum、SwiftUI environment 只读投影 | `AppearanceModeTests` |
| `BrandPalette` | 已确认奶油色品牌色板的 canonical 语义颜色 | 外观选择、代码/Git/错误语义颜色 | `BrandPalette` 静态颜色 | app build / 手工设计 QA |

多根文件夹（[#60](https://github.com/Dimon94/folbi/issues/60)）：`openRootFolder` 以单个新根替换 `roots`，`addRootFolder` 追加不重叠的根，`removeRootFolder` 只移出侧边栏不动磁盘。`restoreRootFoldersAtLaunch` 按 `rootFolderPaths` 整组恢复并丢弃已失效的根；无该记录时沿用最近文件夹首条。相对路径、预览图片边界和新建落点都按 `root(containing:)` 找到的所在根计算。

## 不变量

- 文件树不隐藏点文件，只加载已展开目录，并让文件夹排在文件之前。
- 只编辑普通 UTF-8 文本文件；单文件不超过 5 MiB。
- 不静默丢弃未保存修改，也不静默覆盖外部修改。
- `WorkspaceModel` 是工作区状态和磁盘写副作用的唯一 owner；`WorkspaceTreeState`、`DocumentStatusState`、`DocumentBufferState` 是其 `fileprivate(set)` 只读投影，UI 与命令只订阅所需切片，不能绕过 `WorkspaceModel` 写入。活跃输入期间允许编辑器正文在最多 600 ms 的自动保存窗口内暂留于 `NSTextView`，并在保存、自动保存、切换/放弃文档、进入预览与退出应用前由 `flushLiveEditorText()` 同步拉回（ADR 0007）。Git 会话状态归 Git 历史模型（ADR 0002，#36），只读且无磁盘副作用。
- 符号链接目录不按目录递归，避免循环遍历。

选择只读文件时，`WorkspaceModel.openFile` 先完成现有待保存修改处理，再切换内容选中。保存与外部冲突检测只读取 `documentURL`，该 URL 只由文档类型投影。移除当前内容所在根时清空内容选中。

## 文件系统事件

- `FSEventsWatcher` 把每批文件事件合并为受影响的目录。目录重命名、创建或系统要求重扫时，同时刷新受影响的已加载子树。丢失事件或事件 ID 回卷时重扫所有已加载的根。
- `WorkspaceModel` 在主线程立即触发当前文档的外部修改检查，合并重叠的 `DirectoryChanges` 批次，把符号链接解析、路径匹配、目录遍历与排序委派给后台 `DirectoryScannerActor`（在独立 `autoreleasepool` 中执行）；根变更或新的 `.allRoots` 事件取消在途扫描并递增代次令牌，阻断过时快照。扫描完成后回到主线程复用未变更的 `FileNode` 节点完成对账，仅当子项列表实际变化时才发布 `treeRevision` 与定向 `TreeUpdate`，由 `FolderTreeView` 校验节点挂接后执行 `reloadItem(_:reloadChildren: true)`。

## 验证

稳定构建和测试命令见根 repo://AGENTS.md。本地启动检查使用 `./script/build_and_run.sh --verify`。品牌升级跨模块真实 smoke 与手工设计 QA 见 repo://docs/qa/2026-08-30-brand-upgrade-smoke.md；编辑器光标、撤销栈等交互仍需手工 smoke test。

## PROTOCOL

根合同变化时同步更新 repo://GLOSSARY.md、根 repo://AGENTS.md 和本文件。难回退且存在真实取舍的决定另写 repo://docs/adr/。
