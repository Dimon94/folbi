<p align="center">
  <img src="design/logo/folbi-logo.png" alt="Folbi Logo" width="180">
</p>

# Folbi

Folbi 是一个轻量、原生的 macOS 文件夹编辑器。它保留日常 Agent 工作真正需要的部分：完整文件树、文本编辑、语法高亮和基础文件操作。

产品、仓库、Xcode 工程、scheme 和 Swift 模块统一使用 Folbi。

圆角方形主 Logo 采用森林绿到暖陶土渐变的液态玻璃文件夹「F」造型。原图位于 `design/logo/folbi-logo.png`，macOS App Icon 位于 `Folbi/Assets.xcassets/AppIcon.appiconset`。

## 首版能力

- 打开一个本地文件夹，以惰性树展示全部内容，包括点文件。
- 新建、内联重命名文件或文件夹，以及直接移到废纸篓并支持应用内撤销恢复；右键复制绝对路径、根目录相对路径，或在 Finder 中显示。
- 编辑不超过 5 MiB 的普通 UTF-8 文本文件。停笔后自动保存，也可按 ⌘S 立即保存。
- 在文件树中点击 PDF、Word、Excel 或 PowerPoint，直接在右侧只读预览。
- 自动识别多种语言并高亮，提供 Default、GitHub、Solarized 三种主题。
- 监控外部文件修改；未保存内容发生冲突时不静默覆盖。

首版不包含 LSP、终端和插件。Git 仅提供只读历史。

## 开发

要求 Xcode 26.6 或兼容版本。首次打开 [Folbi.xcodeproj](Folbi.xcodeproj) 时，Xcode 可能要求信任 SwiftLint package plugin。

在 Codex App 中使用 `Run` 动作，或直接运行：

```bash
./script/build_and_run.sh
./script/build_and_run.sh --verify
```

安装一份仅供本机使用的 Release App：

```bash
./script/build_and_run.sh --install
```

安装位置是 `~/Applications/Folbi.app`。该本地包未签名、未公证，不用于公开分发。

```bash
xcodebuild test -quiet \
  -project Folbi.xcodeproj \
  -scheme Folbi \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/DerivedData \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO
```

测试完成后，调试应用位于 `.build/DerivedData/Build/Products/Debug/Folbi.app`。

## GitHub

目标仓库为 `Dimon94/folbi`。远程仓库尚未创建。
