# Folbi 品牌升级集成验证

日期：2026-08-30

范围：Spec #49 / work item #58。验证当前 worktree 中已集成的 #50-#57，不重设计功能。

## 运行身份

- 构建入口：`./script/build_and_run.sh --verify`
- 应用：`repo://.build/DerivedData/Build/Products/Debug/Folbi.app`
- 验证时按完整 bundle 路径连接应用。只按显示名连接会命中 `/Applications/Folbi.app` 的旧安装副本，不能作为当前 worktree 证据。
- 四种外观使用同一内容空态和 `1224 × 768` 视口。

## 四种外观

| 外观 | 持久证据 | 结论 |
| --- | --- | --- |
| 跟随系统 | [截图](2026-08-30-brand-appearance-system.jpg) | 通过；窗口壳层恢复系统表面 |
| 浅色 | [截图](2026-08-30-brand-appearance-light.jpg) | 通过；窗口壳层恢复浅色系统表面 |
| 深色 | [截图](2026-08-30-brand-appearance-dark.jpg) | 通过；窗口壳层恢复深色系统表面 |
| Folbi 奶油色 | [截图](2026-08-30-brand-appearance-cream.jpg) | 通过；标题栏、toolbar 与内容表面连续 |

## 奶油色跨模块 smoke

| 检查 | 运行证据 | 结论 |
| --- | --- | --- |
| 打开空态 | 清空最近文件夹后启动当前 bundle；出现打开文件夹角色图、说明和“打开文件夹”按钮 | 通过 |
| 内容空态 | 打开当前仓库且未选文件；出现内容空态角色图和“从左侧选择一个文件” | 通过 |
| 编辑器与语法 | 打开 `Folbi/ContentView.swift`；奶油色代码表面与 Swift 语法颜色可读 | 通过 |
| 固定主题与恢复 | 浅色选择 Solarized 后进入奶油色；主题选择器隐藏且编辑器切到固定 Folbi 主题；离开奶油色后选择器与 Solarized 恢复 | 通过 |
| Markdown | 打开 `README.md` 并切换预览；标题、正文、列表和代码块使用奶油色承载表面 | 通过 |
| 图片像素 | 打开 `FolbiTests/Fixtures/ImageOpenPolicy/jpeg.png`；源图为 `16 × 16`，界面不放大位图；`ImagePanelTests.testDisplayableImageDownsamplesWithoutUpscaling` 覆盖同一不变量 | 通过 |
| 图片错误态 | 打开 `over-limit.png`（`10001 × 10000`）；稳定显示“图片像素超过 1 亿上限，无法显示。” | 通过 |
| Git 增删语义 | 历史视图选择 #57 提交；新增测试文件显示绿色新增行，修改 `ContentView.swift` 同时显示绿色新增行和红色删除行 | 通过 |
| 历史覆盖与恢复 | 修复前：图片错误态点击“历史”后工具栏已变“编辑”，内容仍停留图片错误；修复后：同一路径显示 Git 三栏，退出后恢复原图片错误态 | 先失败后通过 |
| 窗口壳层与恢复 | 修复前：奶油色内容树已着色，但标题栏/toolbar 仍是独立近白色；修复后：同列顶栏与内容取样一致（侧栏约 `246/239/230`，主内容约 `253/250/243`），切到跟随系统、浅色、深色均恢复原生表面 | 先失败后通过 |
| 最小窗口 | 连续缩小到系统实际夹紧值 `885 × 583`；Git 三栏仍可操作，长文本截断，无重叠 | 通过 |
| 空态动效 | 正常环境实机显示两类空态；`EmptyStateEntrancePolicyTests` 证明每个空态实例只消费一次进入机会 | 通过 |
| Reduce Motion | `EmptyStateEntrancePolicyTests.testEntryAnimationPlaysOnceAndReduceMotionConsumesEntry` 证明 Reduce Motion 下首次和后续都不启动动画 | 通过；系统设置为 true 的实机切换 Unknown |

## App Icon

- bundle 的 `CFBundleIconFile` 和 `CFBundleIconName` 都是 `AppIcon`。
- Finder 原生解析 `NSWorkspace.shared.icon(forFile:)` 返回 `16/32/128/256/512/1024` 代表尺寸及 Retina 表示。
- 当前运行进程的 Dock 图标 `NSRunningApplication.icon` 返回同一组代表尺寸。
- Spotlight 元数据返回 `kMDItemDisplayName = Folbi`、`kMDItemKind = 应用程序` 和应用 bundle content type。
- 对当前 bundle 调用 `QLThumbnailGenerator` 的 `.icon` 表示，请求 `128 pt @2x` 得到 `256 × 256` 原生缩略图；实看为当前 Folbi 角色图标。该检查覆盖 Spotlight 使用的等价原生缩略图投影。

## 自动验证

- 稳定测试：`xcodebuild test -quiet -project Folbi.xcodeproj -scheme Folbi -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/DerivedData -skipPackagePluginValidation CODE_SIGNING_ALLOWED=NO`；101 项通过，0 失败，0 跳过。
- 本地构建与启动：`./script/build_and_run.sh --verify`；通过，当前 bundle 启动成功。
- 静态检查：`git diff --check`；通过。

## 合同回环

- L1：更新 repo://docs/architecture/current-system-map.md，记录 `BrandPalette`、`AppearanceMode`、`EditorThemes`、历史覆盖、窗口壳层投影、退出恢复和编辑器栈保持挂载的运行时事实。
- L2：命中。`BrandPalette` 模块与 `FolbiApp` / `WindowSurfaceBridge` 入口变化应更新最近模块地图；canonical 落点是本 repair 明确禁止修改的 repo://AGENTS.md，因此本次不写入。实际代码坐标为 repo://Folbi/BrandPalette.swift 与 repo://Folbi/FolbiApp.swift。
- L3：repo://Folbi/ContentView.swift 记录历史覆盖合同；repo://Folbi/FolbiApp.swift 记录窗口入口、外观 owner 与窗口壳层输出。
- L4：repo://Folbi/WorkspaceModel.swift 的 `selectedTheme` 属性记录 UserDefaults 持久写入与奶油色不修改偏好；repo://Folbi/FolbiApp.swift 的 `WindowSurfaceBridge.update` 记录窗口壳层投影与恢复不变量。
- L5：repo://Folbi/WorkspaceModel.swift 的 `selectedThemeKey` 和 repo://Folbi/FolbiApp.swift 的 `@AppStorage("appearanceMode")` 记录稳定 UserDefaults 键。
- L6：未命中。没有新增阶段顺序、fallback、恢复、取消或并发协议。

## 剩余风险与 Unknown

- Reduce Motion 静态分支有确定性测试；本次没有通过系统设置界面切到 true 后再次录制真实应用。
- Spotlight 的 bundle 元数据和等价原生缩略图已验证；搜索面板截图未录制。
- 未新增截图测试框架。四张截图仅作为手工设计 QA 基线，不参与自动测试。
