# Git 只读能力改为进程内 libgit2 Actor，取代 git CLI 子进程

Status: proposed

Related: ADR 0002、ADR 0003、repo://docs/research/2026-08-24-git-library-selection.md、repo://Folbi/GitRepositoryReader.swift、repo://Folbi/GitHistoryModel.swift

## Context

ADR 0003 选择经 `/usr/bin/git` 子进程实现只读 Git 历史查看，并假定每次查询进程开销可忽略（≈8.6 ms）。实际演化中暴露出三类问题：

1. **进程启动与外部环境依赖**：`/usr/bin/git` 在未安装 Xcode Command Line Tools 的干净 macOS 上是触发系统安装弹窗的 shim；不同机器上的 git 版本、配置与环境变量存在漂移风险。
2. **主线程阻塞与流式边界成本**：仓库发现（`WorkspaceModel.refreshGitHistory` / `GitHistoryModel.init`）仍在 `@MainActor` 同步执行；基于子进程管道的字节截断与终止机制复杂，且无法在差异生成内部逐行协同取消。
3. **解析层维护负担**：`GitOutputParser` 仅服务于 CLI NUL 文本协议，存在额外解析面与错误映射层。

已锁定的事实锚点：

- ADR 0002 冻结了 `GitHistoryModel` 作为 Git 会话状态的唯一 owner、`GitRepositoryReader` 作为具体类型只读门面 seam，以及严格只读、零磁盘写副作用不变量。
- `ibrahimcetin/libgit2` tag `1.9.2`（revision `52287b0914f300f916b58fec80e13d8dd8f6824f`）提供原生 SwiftPM C target，macOS 侧使用 CommonCrypto 与内建 zlib/pcre/xdiff，无需 cmake，可直接 `import libgit2` 精确锁定版本。
- 直接调用 `libgit2` C API 避开了 `SwiftGitX 0.4.0` 的已知缺口（无向上仓库发现、根提交 diff 疑似缺陷、`Diff.init` 一次性全量物化）。

## Decision

### 1. 用进程内 Swift `actor` + `libgit2` 1.9.2 取代 `/usr/bin/git` 子进程

`GitRepositoryReader` 改为 Swift `actor`，直接链接 SwiftPM 精确锁定的 `ibrahimcetin/libgit2` `1.9.2`，全部四个只读入口均为 `async` 并在 `@MainActor` 之外执行，运行期零 `/usr/bin/git` 子进程：

- **向上仓库发现**：`git_repository_discover` + `git_repository_open` + `git_repository_workdir`，保留调用方符号链接前缀语义；裸仓库或非仓库返回 `nil`。
- **分页提交遍历**：`git_revwalk_new` + `GIT_SORT_TOPOLOGICAL | GIT_SORT_TIME` + `git_revwalk_push_head`；显式检查 `git_repository_head_unborn`（及 `GIT_EUNBORNBRANCH`），未诞生 HEAD 返回空数组 `[]` 而非 `GitError.notRepository`。
- **根提交感知与重命名检测**：单父提交比对父树与当前树，根提交以 `NULL` 为旧树，合并提交（`parentCount > 1`）返回空变更列表以保持现有合并提交占位语义；`changedFiles` 启用 `GIT_DIFF_INCLUDE_TYPECHANGE` 与 `git_diff_find_similar`（`GIT_DIFF_FIND_RENAMES`）。
- **单文件 patch 与 1 MiB 回调中止**：`path` 非空时启用 `GIT_DIFF_DISABLE_PATHSPEC_MATCH` 字面量路径匹配；在 `git_diff_print`（`GIT_DIFF_FORMAT_PATCH`）行回调中累计字节数，一旦超过 1 MiB（`1_048_576` 字节）立即返回 `GIT_EUSER` 中止生成并抛出 `GitError.exceedsLimit`。
- **协同取消与 C 指针生命周期**：在 revwalk 步进、delta 遍历与 `git_diff_print` 回调中检查 `Task.isCancelled` / `Task.checkCancellation()`；所有 `git_buf`、`git_repository`、`git_revwalk`、`git_commit`、`git_tree`、`git_diff` 均在 actor 方法内部用 `defer` 严格配对释放，不泄漏出 actor 边界。

被否方案（经 `SwiftGitX 0.4.0` 包装层）：`SwiftGitX` 不提供向上仓库发现、根提交 diff 存在已知缺口且 `Diff.init` 会一次性全量物化所有 patch，无法在 1 MiB 处提前中止回调。直接调用 `libgit2` C API 体积更小、行为完全可控。

### 2. 异步化发现与三栏内联加载态

- `GitHistoryModel.init?(rootFolderURL:pageSize:reader:)` 改为 `async`，并暴露 `isLoadingCommits`、`isLoadingChangedFiles`、`isLoadingPatch` 状态。
- `WorkspaceModel.refreshGitHistory(previousRootURL:)` 改为可取消的异步任务 + 代际号校验，避免根切换阻塞 `@MainActor` 或回写过期结果。
- `GitHistoryView` 为提交列表、变更文件、差异三栏补充内联加载态占位与分页加载提示。
- 严格保留 ADR 0002 的状态归属与只读不变量，不引入任何 Git 写操作或文件树工作区状态徽标。

### 3. 退役 `GitOutputParser`，测试迁移至 `libgit2` 集成测试

删除 `Folbi/GitOutputParser.swift` 与 `FolbiTests/GitOutputParserTests.swift`，将原解析层覆盖的边界（嵌套子目录发现、分页、根提交、重命名、Unicode/空格/换行路径、字面量 `:path`、二进制文件、合并提交、未诞生 HEAD、1 MiB 回调中止、任务取消）迁入 `FolbiTests/GitRepositoryReaderTests.swift`。

### 4. `libgit2` 许可证审查（需合并前显式批准）

`libgit2` 采用 **GPLv2 with Linking Exception**（COPYING 原文："In addition to the permissions in the GNU General Public License, the authors give you unlimited permission to link the compiled version of this library into combinations with other programs, and to distribute those combinations without any restriction coming from the use of this file."）：

- Folbi 未修改 `libgit2` 源码，仅按原样经 SwiftPM 编译链接进应用，受 Linking Exception 豁免，不触发 GPLv2 对 Folbi MIT 源码的传染。
- 若未来需修改 `libgit2` 本身源码，修改部分仍受 GPLv2 约束，需按 GPLv2 公开补丁。
- 因本决定取代 ADR 0003 并变更许可证边界，本 ADR 初始状态为 `proposed`，合并前需项目维护者显式批准并更新为 `accepted`。

## Consequences

### 正面

- 彻底消除 `/usr/bin/git` 子进程启动开销、Xcode CLT shim 弹窗风险与外部 git 配置干扰。
- 仓库发现、提交分页、变更文件与 patch 生成全部异步运行在后台 actor，零 `@MainActor` 阻塞。
- 超过 1 MiB 的大差异在 `libgit2` 回调中即时中止，避免内存峰值。
- 退役 `GitOutputParser`，删除整层 CLI 文本协议解析代码。

### 负面 / 成本

- 新增 SwiftPM 源码依赖 `ibrahimcetin/libgit2` `1.9.2`，首次构建需编译 `libgit2` C 源码，增加二进制体积与编译耗时。
- `GitRepositoryReader` 直接管理 C 指针与回调，需要严格遵守 `defer` 释放与边界校验。
- 集成测试在临时仓库中运行，测试夹具构建仍依赖测试环境准备仓库。

### 边界

- 本 ADR 取代 ADR 0003（`docs/adr/0003-git-cli-over-binding-library.md`）。
- 本 ADR 不变更 ADR 0002 冻结的状态归属（`GitHistoryModel`）、四条依赖边与只读不变量。
- 未来若引入 Git 写操作或更换 Git 引擎，需另立新 ADR supersede 本记录。
