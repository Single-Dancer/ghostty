# 按改动目录选验证

从 [Launch](../SKILL.md#launch) 的仓库根目录和变量开始。下列过滤器和文件名都是本仓库的示例。先在变更文件及相邻测试中查实际的 `test "..."`、`@Test` 或 XCTest 方法。替换为命中本次改动的项，跨模块改动扩大到相邻调用方。需要留存输出时在命令前加 `"$V/session" record 标签`，标签用字母、数字、短横线或下划线。Swift 构建脚本自行记录。不要为了验证运行会自动改写文件的格式化或翻译更新命令。

## Zig、CLI 与跨语言接口

```sh
"$V/session" record zig-fmt zig fmt --check src/cli/args.zig src/terminal/c/terminal.zig
"$V/session" record zig-test zig build test -Dtest-filter='parse: diagnostic location' -Demit-macos-app=false -Demit-xcframework=false -j3 --summary all
"$V/session" record zig-vt zig build test-lib-vt -Dtest-filter='scroll_viewport delta_prompt' -Demit-macos-app=false -Demit-xcframework=false -j3 --summary all
```

| 改动范围                                                                          | 追加命令或替换上面的过滤器                                                                                                                                                        | 通过证据                                                                         |
| --------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------- |
| `src/cli/`、`src/config/`                                                         | `zig-test` 用 `parse: diagnostic location` 或 `handle bom in config files`。重新构建后走[配置校验](../features/validate-config.md)，另测改动的实际子命令                          | 有效、失败、恢复各自的 stdout、stderr、退出码和输入文件                          |
| `src/termio/`、`src/input/`                                                       | `zig-test` 用 `macOS line kill` 或 `ctrlOrSuper`。再在真实终端输入受影响的按键及宽字符                                                                                            | 终端输入、回显、光标和提交后输出，含边界例                                       |
| `src/renderer/`、`src/font/`、着色器                                              | `zig-test` 用 `preedit range` 或 `variable set variation`，重建对应平台应用                                                                                                       | 实际后端、字体、缩放及中英文输入前后同尺寸截图。性能改动另存相同负载下的测量数据 |
| `src/terminal/`、`src/terminal/c/`、`include/ghostty/vt.h`、`include/ghostty/vt/` | `zig-vt` 用 `Terminal setScrollbackMaxLines` 或 `scroll_viewport delta_prompt`。C API 再跑下节；终端行为再在 GUI 重放                                                             | 终端或 C API 测试计数和对应的回滚、选择、解析结果                                |
| `include/ghostty.h`、`src/apprt/embedded.zig`、`macos/Sources/Ghostty/`           | `zig build -Demit-macos-app=false` 后 `"$V/macos-build" build`，运行受影响宿主套件、分屏及输入                                                                                    | 新 GhosttyKit 可链接，焦点、实际输入和返回值正确                                 |
| `src/shell-integration/`                                                          | 对应文件运行 `bash -n src/shell-integration/bash/ghostty.bash` 或 `zsh -n src/shell-integration/zsh/ghostty-integration`。重建后用对应 shell 在应用中执行 `pwd`、`cd /tmp`、`pwd` | 语法检查退出 0，提示符、当前目录和窗口上下文一致                                 |
| `build.zig`、`src/build/`、`pkg/`、共享依赖                                       | 按目标重建，扩大到 `zig build test -Demit-macos-app=false --summary all`，涉及 VT 再跑 `zig build test-lib-vt --summary all`                                                      | 目标、优化级别、`Build Summary`、执行和跳过数、目标产物及启动结果                |

`zig fmt --check` 只传本次改动的 Zig 文件。`--summary all` 里核对目标测试步骤、用例数和失败日志。筛选可能带出公共用例，不能从非零总数推断某一项运行过。删除过滤器可以扩大覆盖。`test-lib-vt-build` 只编译。`-Demit-xcframework=false` 仅用于单测，不用于准备 macOS 库。

## libghostty-vt 的真实调用方

原生 ABI 需要 `python3 -c 'import jsonschema'` 成功。缺少时用仓库提供的 `nix develop` 环境或已有且包含该包的 Python，记录所选解释器。下列 C 示例在 macOS 用本地动态库，Linux 使用同一编译命令和本机产物。

```sh
"$V/session" record vt-build zig build -Demit-lib-vt -Demit-macos-app=false -Demit-xcframework=false -p "$W/vt" -j3 --summary all
"$V/session" record vt-schema zig build test-lib-vt-schema -Demit-macos-app=false -Demit-xcframework=false -j3 --summary all
"$V/session" record cc cc -Iinclude example/c-vt/src/main.c -L"$W/vt/lib" -lghostty-vt -Wl,-rpath,"$W/vt/lib" -o "$W/c-vt"
"$V/session" record c-vt "$W/c-vt"
```

必须看到 `validated … ABI manifest` 和类型数、示例退出 0 并输出 `Command type: 1` 与 `Extracted title: hello`。确认使用仓库头文件和产物，新增 VT C 枚举末尾保留 `_MAX_VALUE = GHOSTTY_ENUM_MAX_VALUE`。改动其他接口还要进相应 `example/` 子目录按其 README 运行，例如 `(cd example/c-vt-encode-key && zig build run)`，对比真实编码。涉及 WASM 加跑 `zig build -Demit-lib-vt -Dtarget=wasm32-freestanding -Doptimize=ReleaseSmall` 并用相应 WASM 示例验证导出。

macOS 原生 C 检查显式关闭 XCFramework。若改到 Apple 打包，还要另跑 `zig build -Demit-lib-vt --summary all`，包含 iOS 真机及模拟器切片。在 Zig 0.17.0 下若遇到 `Io.Threaded.NullFile` 缺少 `fd`，保留报错的目标与日志，单独报告跨平台打包失败。原生 C 示例不能证明这些切片可用。

## 本地提交检查

仓库根目录的 [pre-commit](../../../../.githooks/pre-commit) 可直接运行。用 `git config --local core.hooksPath .githooks` 在当前仓库启用，先确认没有自定义钩子。恢复默认用 `git config --local --unset core.hooksPath`。不依赖发布工作流。

检查暂存差异中的空白错误。在 macOS 上还会从索引提取改动的 Swift 文件和配置，执行严格 SwiftLint。涉及钩子中列出的侧栏、标题栏和反馈控件时，在全新的隔离副本里对暂存内容运行 `ControlFeedbackTests`、`WorkspaceGlassToolbarTests` 和 `TerminalDisplayOptionsTests`。需要完整 Xcode、匹配的 GhosttyKit 和 zig-out。修改底层库或资源后须先按 Launch 重建。

在 macOS 27 及以上，钩子启用 `--require-glass`。手动重跑用 `"$V/macos-build" test --require-glass ControlFeedbackTests WorkspaceGlassToolbarTests`。检查 `glass.json` 的系统版本和 `missing` 列表，包含搜索、分隔线、调整窗口宽度以及参数化的玻璃分支。旧系统用普通模式列出缺测项，单独报告未验证的玻璃效果。

弹窗和命令时间线搜索都依赖当前窗口焦点。钩子在控件测试结束后单独运行 `"$V/macos-build" test TerminalDisplayOptionsTests`，避免模拟点击关闭弹窗。涉及时间线时，另行执行 `"$V/macos-build" test CommandTimelineTests CommandTimelineFocusTests`。若同一宿主内出现过失败，保留原始结果并分别报告。

## macOS 宿主、UI 与本地化

```sh
"$V/session" record swiftlint sh -c 'cd macos && swiftlint lint --strict --config .swiftlint.yml --no-cache Sources Tests GhosttyUITests'
"$V/macos-build" test WorkspaceGlobalSearchTests WorkspaceAgentActivityTests WorkspaceCommandPaletteTests WorkspaceAgentChannelTests ScriptKeyEventCommandTests
```

按下表选用 `"$V/macos-build" test` 后的**类型名**，可一次传多个。`macos/Tests/` 改动至少运行改到的套件。宿主公共生命周期、默认值、跨窗口共享状态等改动需考虑完整非 UI 测试。检查 `xcode.log` 命中每个套件、`summary.json` 的顶层计数、`tests.json` 的逐项记录（或者用 `--keep-result-bundle` 保留的 `tests.xcresult`）和 SwiftLint 的文件数及零违规。启动失败、0 个用例或目标被跳过都不能算通过。

| `macos/` 下的范围                                                    | 套件名                                                                                                                   | 还需留证                                                                                                                   |
| -------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------- |
| `Sources/Features/Command Palette/`                                  | `CommandPaletteFilterTests CommandPaletteInputTests WorkspaceCommandPaletteTests`                                        | [菜单、键盘、退出后输入](../features/command-palette.md)                                                                   |
| `Sources/Features/Terminal/`、`Sidebar/`                             | `TerminalSidebarTests TerminalWorkspaceTests WorkspaceFocusTests WorkspaceSessionSearchTests WorkspaceGlobalSearchTests` | [双窗口切换](../features/session-switcher.md)、隐藏侧栏和轻量模式对照                                                      |
| `Sidebar/WorkspaceGit*`                                              | `WorkspaceGitChangesTests WorkspaceGitPreviewTests WorkspaceGitHistoryTests`                                             | [改动与历史](../features/git-preview.md)、工作区与索引前后对比                                                             |
| `Sidebar/WorkspaceAgent*`                                            | `WorkspaceAgentActivityTests WorkspaceAgentChannelTests`，按需增加 `WorkspaceAgentLaunchTests`                           | 工作区会话启动、事件、状态、焦点、结束和轻量模式对照。只在获准的测试账户使用真实外部 CLI，日志脱敏；模拟事件只覆盖对应边界 |
| `Ghostty.sdef`、AppleScript 处理器                                   | `ScriptKeyEventCommandTests`，另跑 `xmllint --noout macos/Ghostty.sdef`                                                  | [实际脚本调用与终端状态](../features/split-terminal.md)，同时检查禁用情况                                                  |
| `Sources/Features/QuickTerminal/`、`Sources/App/`、`GhosttyUITests/` | `QuickTerminalScreenStateCacheTests` 或对应宿主套件，按[桌面流程](macos.md)运行实际 UI 用例                              | 实际窗口出现、隐藏、恢复、焦点及 Xcode 报告                                                                                |
| `Sources/App/*.lproj/`、菜单资源                                     | `InterfaceLanguageTests NativeMenuLanguageTests` 和下方 `plutil` 命令                                                    | 每个文件的 `OK`、切换目标语言后的菜单和界面截图，检查截断和占位符                                                          |

```sh
"$V/session" record strings plutil -lint macos/Sources/App/zh-*.lproj/*.strings
"$V/session" record po-zh msgfmt --check -o /dev/null po/zh_CN.po
```

`po/` 对每个修改的 PO 文件分别跑 `msgfmt`，保留诊断和退出码，再在使用该译文的平台切换语言复核。

## GTK、文档与工具

- `src/apprt/gtk/` 在有图形会话、GTK 开发依赖及 `blueprint-compiler` ≥ 0.16 的 Linux 上执行。保留原显示授权，使用独立 D-Bus 会话和临时配置。记录 `+version` 显示 GTK、窗口输入 `printf 'gtk-ok\n'` 的输出、受影响菜单或分屏截图。关闭本次窗口，等前台命令退出。没有 Linux 图形环境时明确列为未验证。

```sh
"$V/session" record gtk-build zig build -Dapp-runtime=gtk -p "$W/gtk" --summary all
"$V/session" record gtk-version "$W/gtk/bin/ghostty" +version
mkdir -p "$W/gtk-home"
dbus-run-session -- env HOME="$W/gtk-home" XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}" \
  XDG_CONFIG_HOME="$W/gtk-home/.config" XDG_STATE_HOME="$W/gtk-home/.local/state" \
  XDG_CACHE_HOME="$W/gtk-home/.cache" XDG_DATA_HOME="$W/gtk-home/.local/share" \
  "$W/gtk/bin/ghostty" > "$E/gtk.log" 2>&1
```

- `docs/`、`.agents/skills/`、普通 Markdown 和仓库工具按实际文件跑 `prettier --check .agents/skills/verify-ghostty` 或 `nix develop -c prettier --check .agents/skills/verify-ghostty`，核验本地链接、可执行权限和脚本真实路径。改验证脚本要用新 RUN 执行一次完整流程，确认清理后证据可读。产物清理逻辑的独立回归测试：`PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .agents/skills/verify-ghostty/scripts/tests -v`（不并发触发真实 Xcode 构建）。`git diff --check` 和 `git diff --cached --check` 只覆盖对应的已跟踪改动，新文件另查。保留检查日志，不为文档改动捏造 UI 截图。
- `.github/workflows/`、`dist/` 或打包脚本按所改文件检查语法和本地构建产物，不在验证中触发发布、上传或签名身份变更。
