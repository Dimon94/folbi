# 延后加固清单

用途：登记当前阶段不执行的加固工作，让延后成为可检查的记录。阶段定义、延后边界和退出提醒归根 repo://AGENTS.md `<stage>`，本文件只承载条目。

## 维护规则

- 仅在当前任务授权写入，且有新增条目或既有条目的证据、严重度、状态变化时更新；授权判定见 repo://docs/agents/development-workflow.md 第 8 节。无变化时保持文件不变；只读任务把待登记项留在报告里。
- 一条条目只登记一个可独立执行的加固动作。“补测试”“做安全审计”这类整体愿望必须拆开。
- 严重度用 repo://docs/agents/quality-standards.md 第 2 节的 P0-P3，由影响和可触发性决定。
- 证据坐标写文件加可搜索符号，或可复跑的命令与运行证据。没有证据时写 Unknown，不写猜测影响。
- 条目在本阶段被用户要求执行后，状态改 Done 并写验证命令；判定为不需要时改 Dropped 并写理由。两种都不删行。
- 清单出现 P0 或 P1 条目是阶段退出信号，按根 repo://AGENTS.md `<stage>` 处理。

## 类别

深度测试、安全扫描、网络安全、生产加固、性能与容量、可观测性、合规。类别之外的延后项先确认它是否属于本清单职责，不扩表。

## 条目

| 日期 | 条目 | 类别 | 触发场景与影响 | 证据坐标 | 严重度 | 状态 |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-08-28 | 为公开安装包配置 Developer ID 签名与 Apple 公证 | 生产加固 | 用户从 GitHub 下载后，Gatekeeper 会拒绝普通双击启动，需要右键打开或手工放行。 | `security find-identity -v -p codesigning` 返回 0 个身份；`codesign --verify --deep --strict Folbi.app` 返回 `code object is not signed at all`；GitHub Release `v0.1.2` | P2 | Open |
| 2026-12-11 | 将 Git 历史测试中的异步初始化移出 XCTest 自动闭包 | 深度测试 | `XCTUnwrap(await …)` 导致测试目标编译失败。 | repo://FolbiTests/DetailViewModeStateTests.swift:31、repo://FolbiTests/GitHistoryModelTests.swift:39、repo://FolbiTests/GitHistoryViewTests.swift:461 | P2 | Open |
| 2026-12-11 | 将 5 MiB 文档测试改为异步等待 | 深度测试 | 同步等待阻塞主 actor，测试任务延迟执行并弹出待保存对话框。 | repo://FolbiTests/FolbiCoreTests.swift 的 `testMainThreadBlockingBenchmarkFor5MiBDocument` 和 `measureMainThreadDispatchWhilePumpingRunLoop` | P2 | Open |

## 收口记录

- 2026-12-01：无新增。#60 侧边栏多根文件夹合入 main 并发布本地 0.1.5；全量测试 116/116 通过，Merge Review 无 P0/P1。审查得到的两项 P2（模块地图未同步、根被删后新建文件提示有误）不属于加固类别，已转 follow-up issue #66。S5 取消分支、根 B 内图片预览、新建文件落点为人工检查，证据 Unknown。
- 2026-12-01：无新增。#66 修复根文件夹被删后新建提示“没有权限”（改为说明文件夹已不存在）并同步模块地图；全量测试 117/117 通过。
- 2026-09-01：无新增。Folbi 0.1.3 发布候选已清除上游 framework 的失效嵌套签名，并通过全量测试、Universal 2 干净 Release 构建、ZIP 完整性、解包复检和 SHA-256 校验；仍未使用 Developer ID 签名或 Apple 公证。
- 2026-08-31：无新增。移除品牌升级新增的编辑器主题跨启动持久化；浅色和深色启动时恢复 Default，奶油色固定主题与品牌色不变。
- 2026-08-30：无新增。内容空态收紧角色图透明画布的布局 viewport，只修正插图与说明文案的视觉分组；不改变空态状态、文案、动效或辅助功能语义。
- 2026-08-30：无新增。Spec #49 品牌升级把 Debug/Release 版本元数据同步更新为 0.1.3（构建号 4）；本次不创建发布产物，不改变既有签名与公证 P2。
- 2026-08-30：无新增。#58 repair 只补齐奶油色窗口壳层投影与非奶油色系统表面恢复；focused test 和真实四外观窗口 smoke 覆盖当前正确性。
- 2026-08-30：无新增。#58 完成品牌升级跨模块集成验证；稳定测试、真实应用 smoke、App Icon 原生解析和持久手工 QA 证据覆盖当前正确性。Reduce Motion 的系统开关真机切换和 Spotlight 搜索面板截图仍为 Unknown，已在 repo://docs/qa/2026-08-30-brand-upgrade-smoke.md 记录，不属于延后加固项。
- 2026-08-30：无新增。#56 把 Git 历史三栏容器与差异非语义表面接入既有品牌皮肤；不改变 Git 只读、分页、选中与错误语义。
- 2026-08-30：无新增。#57 只接入两类空态角色图与一次性进入动效；focused test、build 和稳定测试覆盖当前正确性。
- 2026-08-30：无新增。#55 只给 Markdown 预览和图片面板接入现有品牌皮肤；focused tests、build 和稳定测试覆盖当前正确性。
- 2026-08-30：无新增。#54 只新增固定 Folbi 编辑器主题、主题选择器投影与既有主题偏好持久化；focused tests、build 和稳定测试覆盖当前正确性。
- 2026-08-30：无新增。#53 只新增奶油色外观与基础品牌表面；focused tests、build 和稳定测试覆盖当前正确性。
- 2026-08-28：新增 P2「公开安装包缺少 Developer ID 签名与 Apple 公证」。Folbi 0.1.2 已发布；全量测试、Universal 2 Release 构建、ZIP 完整性和远程下载校验通过。
- 2026-08-26：无新增。本次只打 0.1.2 Release zip，未跑测试套件，未做 Developer ID 签名与公证。
- 2026-08-26：无新增。历史视图差异栏从并排改为统一单列内联；解析合同测试已绿，未做窗口内手工 smoke。
