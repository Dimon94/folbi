# Architecture Decision Records

仅在以下三条**全部满足**时创建 ADR，缺一即跳过：
1. 难回退，或涉及跨模块边界、外部合同、许可证与安全合规；
2. 存在真实被否决的替代方案，且仅读代码与 `git log` 无法还原“为什么不选它”；
3. 能写清推翻前提（什么条件变化时需要新 ADR supersede）。

禁止入 ADR：可机械化的约束（改写 linter/测试/`tools/check-*`）、单票实现规格（字段/格式/命令细节）、复述现有代码状态、可逆局部重构。

## 命名

使用四位编号和短标题（严禁重号）：

    0001-short-decision-title.md

## 模板

    # 决定标题（不带 ADR 编号前缀）

    Status: proposed | accepted | superseded (by ADR NNNN) | rejected

    Related: #issue、其他 ADR 编号、repo:// 证据链接

    ## Context

    写已确认事实、约束和问题。未知项写 Unknown，并写清已锁定的事实锚点。

    ## Decision

    用编号小节（### 1. ### 2.）逐条写选择和边界，使用可验证陈述。
    被否决的替代方案及理由写在对应小节内，不单列 Alternatives 节。

    ## Consequences

    ### 正面
    ### 负面 / 成本
    ### 边界

    写收益、成本，以及本 ADR 冻结什么、不裁决什么（归后续票据）、
    什么前提下否决是终审、什么变化需要立新 ADR supersede 本记录。

证据（调研、spike、实测）以 `repo://` 链接内联引用，不单列 Verification 节。

若提案与 accepted ADR 冲突，明确指出冲突、证据和重开决定的理由，不静默覆盖。修改 accepted ADR 时保留历史：新建 ADR 并把旧记录标为 superseded。
