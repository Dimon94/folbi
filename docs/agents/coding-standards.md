# Coding Standards

Status: canonical coding standard

用途：约束当前变更的局部正确性、清晰度、类型、错误、副作用和测试。所有权和依赖方向由 repo://docs/agents/architecture-standards.md 约束。

## 1. 适用范围与优先级

本规范适用于新增或修改的应用代码、脚本、配置和测试，执行受根 repo://AGENTS.md `<execution_priority>` 约束。第三方代码、生成产物和冻结样本按最近的 AGENTS.md 处理。

规则强度：

- MUST：违反会破坏正确性、安全、持久状态、外部合同或恢复能力。
- SHOULD：默认执行。偏离时提供当前需求、测试或合同证据。
- HEURISTIC：坏味道信号。必须结合具体代码和扩散风险判断。

判断现状的事实证据顺序归根 repo://AGENTS.md `<project>`。先执行其 `<execution_priority>`；其余工程规范冲突时按以下顺序裁决：

1. accepted 外部合同、ADR 和最近的 AGENTS.md。
2. Architecture Standards。
3. 本规范。
4. 通用经验。

事实与已接受合同不一致时，报告偏差和证据，不把现有行为自动当作正确行为。任务授权与 skill 冲突按 repo://docs/agents/development-workflow.md 第 8 节处理；修改已接受合同仍需相应授权。

规范只约束当前变更和会阻断当前正确性的既有问题。

## 2. 第一原则：最少实体

如无必要，不新增 helper、class、type、schema、adapter、registry、manager、facade、config、feature flag 或文档规则。

新增前依次检查：

1. 最近 caller、同目录 helper 和现有 module pattern。
2. public export、共享 type/schema、脚本和合同。
3. 标准库、运行时原生能力和已安装依赖。判断依赖能力前先查其文档和类型定义。
4. 前三层不适用时：通用能力引入成熟且活跃维护的依赖；业务专属逻辑写最少新代码。

每个新增实体必须有当前需求职责。以下理由不能单独证明必要性：

- 以后可能复用。
- 方便 mock。
- 看起来更符合模式。
- 文件较长。
- 其他项目这样做。

DRY、SOLID、KISS 和 YAGNI 用来减少重复意义、特殊情况和无效间接层。它们不授权预建扩展点。

直接实现已确认的输入、状态和失败路径。内部代码信任责任边界已校验的合同；假想的空值、类型漂移或依赖故障不构成新增分支、捕获、fallback、重试或兼容代码的理由。

抽象在第二个真实 caller 出现时提取；单一场景直接实现。保留的相似代码注释说明它为何独立演进。

## 3. 命名与语言

- 使用 repo://GLOSSARY.md 的 canonical term。
- 名称表达保存的事实或执行的动作。
- 身份、展示名、外部 ID 和内部引用使用不同类型或明确后缀。
- 布尔名表达可判定事实。避免 status、data、item、handle 等无边界名称。
- 单位进入名称或类型。时间、金额、容量和百分比不能依赖猜测。

## 4. 函数与控制流

- 一个函数承担一个可命名职责。
- 读取、裁决、外部副作用、持久写入和响应塑形混在一起时，先检查 owner 是否混杂。
- 优先 guard clause、明确状态分支和现有 helper。
- 三层以上缩进、重复 switch 和跨文件同步分支是复查信号。
- 单个代码文件不超过 500 行（MUST，生成产物除外）。接近上限时重划模块边界；拆分必须提升 locality，并通过 deletion test。
- 确定性转换、路由、重试和状态迁移由代码完成。

## 5. 类型、输入与 schema

- 不可信输入在 transport 或持久化 seam 解析一次。
- 解析后的 typed value 进入内部 module。Caller 不重复猜字段。
- 权限、身份、当前状态和业务不变量由执行动作的 owner 校验；内部 caller 复用该责任边界，不逐层重复校验。
- Schema 用于跨进程、跨语言、外部输入、持久数据或有污染风险的边界。
- 同一合同只有一个 canonical type/schema owner。
- 禁止用 Any、any、unchecked cast、宽松 coercion 或双重断言绕过关键校验。
- 互斥状态优先用可判别联合或明确状态类型表达。

## 6. 错误与日志

- 错误在 owner module 形成稳定、可测试的语义。
- 捕获具体错误。缩小 try 范围。
- 只有在能够恢复、补充稳定上下文或翻译 interface 错误时才捕获。
- 重新抛出时保留原始因果。
- 失败语义 fail-close：达不到成功标准的操作明确失败。默认值、缓存旧值和降级结果冒充成功是隐藏失败，不是恢复。
- 每个 catch、fallback 和默认值分支点名它防的真实失败场景；“以防万一”和“更安全”不成立，答不出来的删除。
- 身份、权限、安全、金额和持久状态失败时拒绝默认动作。
- 每个 blocked 或失败结果给出自然恢复动作。
- Transport 成功不等于业务成功。调用方还需断言业务 outcome。
- 日志只作证，不拥有状态。日志和错误带定位故障所需的标识（请求或任务 ID、owner、操作）。
- 代码、日志和响应不得包含 secret、token、完整敏感 payload 或用户隐私。

## 7. 副作用、并发与恢复

- 副作用集中到明确 owning module。
- 只读路径不顺带修改持久状态。
- 重试、超时、取消、并发、背压、速率和幂等策略具名表达。重试有上限和退避。
- 连接、句柄、锁和订阅在成功、失败和取消路径上都释放。
- 影响成本、容量或恢复的默认值必须有 L5 合同和测试。
- 不用 sleep、固定轮询次数或进程内布尔值伪装 durable state。
- 幂等不能替代正常调度和并发控制。
- 需要原子性的写入必须使用数据库事务、原子替换、锁或同等受验证机制。
- UI 流程覆盖加载、空、错误、重试和操作反馈状态；交互元素可键盘操作并有可访问名称。
- UI 取消或丢弃过期请求的结果；组件只在依赖数据变化时重渲染。

## 8. 注释与文档

- 优先自解释的代码：用清晰名称和结构表达意图；注释只补充代码无法表达的内容。
- 注释只记录非显然不变量、假设、取舍理由、安全约束、外部系统怪癖和失败教训，不复述代码行为。
- 保留的每条注释必须与所描述代码同步更新；发现过时注释即修正或删除。
- 临时方案、兼容约束和已知缺陷的注释写明原因、影响范围、风险和移除条件。每个 TODO 带 issue 坐标。
- Doc comment 只用于公开 API，且仅在行为非显然或名称与签名无法表达合同时添加。
- 公开 API 文档描述可观察合同，不记录偶然实现细节。
- L3–L6 的落点与存量迁移见根 AGENTS.md。它们是 agent 的定位索引，清理普通注释时不删除；只查是否过期或逐句翻译代码，命中即按 repo://docs/agents/layer-contracts.md 第 6 节重写。
- 文档引用使用 repo:// 坐标。
- Unknown 保持 Unknown。不要把猜想写入合同。

## 9. 测试

- 非琐碎逻辑至少有一个错误实现会失败的检查。
- 缺陷修复锁定根因或共享 public seam。
- 测试默认是端到端测试，穿过真实公开入口；选择规则见 repo://docs/agents/quality-standards.md 第 6 节。
- 断言可观察结果、失败语义和不变量。
- 隔离测试只用于端到端够不到的边界：adapter 测试证明 transport、鉴权、校验和错误映射，owner 测试证明业务行为。
- 测试不为方便而扩大 public surface。
- 外部网络、付费服务和生产数据默认使用 fake、fixture 或隔离环境。
- 时间、随机数和 ID 只有在成为可观察输入时才注入或固定。
- Snapshot 不能替代关键字段和状态断言。

## 10. 技术栈规则

- 应用最低支持 macOS 13，使用 Swift 5 语言模式、SwiftUI 和必要的 AppKit seam。
- 优先使用 macOS 原生控件；文件树由 `NSOutlineView` 承担，不引入跨平台 UI 运行时。
- 可观察 UI 状态和文件副作用留在 `@MainActor` 的 `WorkspaceModel`。
- CodeEditSourceEditor 固定为 0.15.2；新增依赖前必须证明标准库、AppKit 和现有依赖均不能满足需求。
- 当前 Xcode 26.6 的 XCTest bundle 最低目标为 macOS 14；应用目标仍为 macOS 13。
- CLI 验证需要 `-skipPackagePluginValidation` 允许依赖附带的 SwiftLint build tool plugin。

维护本节规则时：

1. 以 manifest、compiler、formatter、linter 和 CI 配置为真相。
2. 把语言和框架特有规则写入最近的模块 AGENTS.md 或独立栈文档。
3. 只记录配置无法表达的约束、取舍和陷阱。
4. 不在根规范复制可以从脚本和 --help 直接发现的命令。
5. 技术栈有成熟工具时，可把函数复杂度（如 CRAP）、结构重复率和变异测试接入 CI，作为确定性门禁，阈值写在工具配置里。是否在当前阶段接入按根 repo://AGENTS.md `<stage>` 判断；接入前第 11 节坏味道仍按 HEURISTIC 判断。第 4 节结构阈值不受阶段限制，按该节接入。

## 11. 坏味道

以下为 HEURISTIC：

| Smell | 检查问题 |
| --- | --- |
| Mysterious Name | 名称是否隐藏身份、单位、owner 或状态？ |
| Duplicated Code | 是否复制同一规则和失败语义，而非仅语法相似？ |
| Feature Envy | 逻辑是否持续读取另一 module 的内部数据？ |
| Data Clumps | 同组字段是否反复一起传递，并已有领域概念？ |
| Primitive Obsession | string/number 是否冒充身份、金额、时长或状态？ |
| Repeated Switches | 同一分支规则是否散落多个 caller？ |
| Shotgun Surgery | 一条规则变化是否迫使多个无关目录同步修改？ |
| Divergent Change | 一个文件是否因多个无关原因变化？ |
| Speculative Generality | 是否新增当前需求不需要的配置、hook 或 interface？ |
| Message Chains | Caller 是否了解过多内部导航？ |
| Middle Man | 删除转发层后复杂度是否不会扩散？ |

## 12. Checklist

仅按当前 diff 的实际影响选择适用项；已有结果直接复用，不把本表变成逐项运行或重复验证的流程。

- [ ] 当前变更是满足需求的最小实现。
- [ ] 每个新增实体均有必要性证据。
- [ ] 使用统一语言和明确单位。
- [ ] 外部输入只在 seam 解析，owner 重查业务不变量。
- [ ] 失败语义 fail-close：错误显式、稳定、可测试，catch 和 fallback 点名真实失败场景。
- [ ] 副作用和状态由明确 owner 管理。
- [ ] 注释和公开 API 文档满足第 8 节。
- [ ] 测试走端到端入口，并会在错误实现下失败；隔离测试先写失败方式再写代码。
- [ ] 没有引入平行机制或假想扩展点。
- [ ] 变更命中根 repo://AGENTS.md `<architecture>` 触发面时，已检查 Architecture Standards 中所有适用规则。
