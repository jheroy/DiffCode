# AGENTS.md

## 构建与测试环境约束（macOS / CommandLineTools）

1. **SDK 与构建系统回退**：
   - 若本机仅激活了 CommandLineTools（`xcode-select -p` 为 `/Library/Developer/CommandLineTools`，无完整 `Xcode.app`），直接运行 `swift build` 会触发两处环境问题：
     1. SwiftPM 默认 `swiftbuild` 后端会尝试调用 `metal` 编译 SwiftTerm 的 `Shaders.metal`（CLT 不包含 `metal`）；
     2. `MacOSX27.0.sdk` 的 SwiftUI `@State` 宏依赖 `SwiftUIMacros`（CLT 插件缺失）。
   - **本地构建必须显式指定 `MacOSX26*.sdk`（如 `MacOSX26.5.sdk`）和 `--build-system native`**：
     ```bash
     SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swift build --build-system native
     ```
2. **关于 `XCTest` / `swift test`**：
   - CommandLineTools 不包含 `XCTest.framework`，仅在 CLT 环境下 `swift test` 无法编译依赖 `XCTest` 的 `Tests/DifTests` 目标（需安装并切换至 `Xcode.app` 方可运行）。
   - 仅 CLT 环境下：仍须按规范将单元测试补充进 `Tests/DifTests`，同时可通过链接已编译的 `DifKit` 模块（`.build/arm64-apple-macosx/debug/Modules` 与 `DifAppStore.product/Objects.LinkFileList` 去除 `DifAppStore.build/main.swift.o`）运行临时独立 Swift 验证脚本对新增逻辑做真实运行时断言，不可只看编译通过。
3. t3code 相关的可以参考 `~/my/t3code/` 下的代码

## 代码质量约定

- **严格并发零警告**：`DifKit` 开启了 `StrictConcurrency`，改动后须保持编译 **0 错误、0 警告**。
- **双语界面文案**：所有面向用户的 UI 文本必须使用 `L("English", "简体中文")`。
- **只读原则**：刷新与 diff 检查不得修改用户仓库或持有 `index.lock`。

## 执行完后增量打包

- 代码修改并完成验证后，必须执行增量打包更新应用包：
  ```bash
  Scripts/build-app.sh --dev
  ```
- 若需要将本次增量构建同步安装到 `/Applications/DiffCode.app`（注意确认未影响当前正在运行的应用实例），可执行：
  ```bash
  Scripts/build-app.sh --dev --install
  ```
- `Scripts/build-app.sh` 内部已自动处理 `MacOSX26*.sdk` 回退与 `--build-system native`，可直接执行。
