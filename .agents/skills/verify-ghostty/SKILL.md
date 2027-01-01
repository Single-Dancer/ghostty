---
name: verify-ghostty
description: 在 Ghostty 仓库修改 Zig 内核、macOS 工作区与终端、CLI、AppleScript、GTK 或 libghostty-vt 后使用。按目录选择构建、单测与 Lint，驱动真实界面或接口，保存验证证据并清理本次测试环境。
---

# 验证 Ghostty

先读仓库及目标目录的 `AGENTS.md`，检查 `git status -sb -uall`。按[目录验证表](references/checks.md)选择受影响的行，跨层改动取并集。这个项目以原生终端为主，无需启动 HTTP 服务、数据库或登录。CLI 每次启动独立进程。只改文档、库或 GTK 时可跳过 macOS 构建。

## Launch

在仓库根目录的同一个 shell 中执行。需要 Python 3.9+、`lsof` 和与 `build.zig.zon` 匹配的 Zig。每次运行用一个新目录，记录绝对路径以便中断后找回。逐条检查退出码，失败先保留日志，结束或放弃该轮都执行 Cleanup。如果期间 HEAD 变化，重新建目录、构建并核对版本，分开报告不同提交的结果。

```sh
V="$PWD/.agents/skills/verify-ghostty/scripts"
RUN=$("$V/session" start) && export RUN
E="$RUN/evidence"
W="$RUN/work"
printf '%s\n' "$RUN"
{ git rev-parse HEAD; git status -sb -uall; zig version; } > "$E/baseline.txt"
```

macOS 需要完整 Xcode、macOS SDK、Metal Toolchain、Nushell 和 SwiftLint。先检查 `xcode-select -p`。若选中 Command Line Tools，以下环境变量只影响本 shell。Xcode 路径按实际安装调整。首次构建可能需要下载已声明的 Zig 或 Swift 包，缺包或锁文件不匹配时记录原因，不更新依赖。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
{ xcodebuild -version; xcrun -sdk macosx metal --version; nu --version; swiftlint version; } >> "$E/baseline.txt"
"$V/session" record zig-build zig build -Demit-macos-app=false -j3 --summary all
"$V/macos-build" build
APP="$W/build/Debug/Ghostty.app"
```

首次、`GhosttyKit.xcframework` 缺失或改过 `macos/` 外的库和资源时运行 Zig 这步。它会更新仓库共享产物，同一 checkout 不要并发执行。已有匹配产物的纯 Swift 迭代可直接构建 Debug。检查 `Build Summary`、`** BUILD SUCCEEDED **` 和实际的应用包。命令行验证到这里即可，不启动桌面窗口。

## Doctor

```sh
"$V/session" record doctor "$V/cli-smoke" doctor
```

这条只读检查验证本轮 Debug 包标识、签名和可执行文件，在空 HOME 的 PTY 里运行 `+version`。要求退出 0、版本与当前源码对应、模式为 `.debug`，若输出含提交哈希还须匹配 HEAD。核对 `baseline.txt` 中的工作区改动，版本号无法证明未提交代码已重编。异常时先重跑 Doctor。桌面操作另须通过[窗口归属与终端就绪检查](references/macos.md)，禁止驱动已存在的用户实例。

## Drive

打开[功能索引](features/README.md)，按受影响的用户入口操作。最小可重放路径是配置校验，直接使用刚构建的应用，无需打开 GUI。

```sh
"$V/session" record cli "$V/cli-smoke" validate
```

逐次打开新 PTY，同一配置从有效改为非法再修正，预期退出码 `0 → 1 → 0`，非法值须定位到文件、行号和配置项，文件内容应保持原样。其他功能使用[原生窗口、XCUITest 与 AppleScript](references/macos.md)或[VT、GTK 与目录命令](references/checks.md)。单测通过只覆盖对应单测。每个实际入口单列结果，前置条件不足就记录阻塞原因。

## Evidence

- 证据统一保存在 `$E`。按功能 ID、入口和状态命名，附基线、命令、退出码、实际断言、失败和重跑结果。先确认筛选确实命中目标，检查跳过数。保留原始失败，注明未执行项。
- `session record` 的结果看 `command.txt`、`output.log` 和 `exit.txt`。macOS 构建与测试另存 `arguments.json`、`xcode.log` 和 `xcode.exit`。核对产物或用例后才写入 `verified.txt`，缺失时不能仅凭 Xcode 退出码判定通过。
- 使用真实公开入口。记录操作前、操作动作、结果及独立复查，例如 CLI 输入文件逐字节对比、焦点终端 ID、Git 索引和 HEAD。只在已有外部边界使用替身并声明局限。遇到 dry-run 或预览，实际检查文件、引用、网络或外部进程等相关副作用。
- 界面变更要有同场景、同尺寸的变更前后真图，以及关键交互中间态和日志。具体取证见[桌面流程](references/macos.md)。敏感内容用合成数据替代，原始日志、截图与测试结果仅本地留存，分享前脱敏。成功的 `macos-build test` 导出原始 `summary.json`、`tests.json`（含逐用例和参数化结果），验证通过后自动删除大型 `tests.xcresult`；失败或验收未通过（包括严格模式缺测）时保留原始测试包。需要 Xcode Result Navigator、附件或诊断细节时显式加 `--keep-result-bundle`。不要记录凭证或整个环境。

## Cleanup

先按对应流程退出本轮 GUI、测试宿主和临时 shell，等待子进程结束。CLI 会自动回收 PTY 和临时 HOME。若中断，恢复之前打印的 `RUN` 和上面的路径变量，回到仓库根目录执行。

```sh
git status -sb -uall > "$E/after.txt"
"$V/session" cleanup
test ! -e "$W" && test -s "$E/baseline.txt" && ls -la "$E"
```

清理工作区只移除本次带所有权标记的 `work/`，包括 DerivedData、临时应用、配置和样例库。Xcode 构建结束后，允许 `ibtoold` 仅保留副本 `macos/` 的线程工作目录引用。若有其他占用，用 `lsof -nP +D "$W"` 核实 PID、路径、启动记录，结束自己创建的进程后重试。禁止按名称杀进程或清空用户偏好、`.zig-cache`、`zig-out`、`macos/build`、GhosttyKit 及其他任务的目录。对照基线检查工作区，确认关键日志、截图、JSON 测试报告或保留的测试包仍可读取。返回 `$E` 的绝对路径，需长期保留时复制到指定归档处，系统可能定期清理临时目录。

## Helpers

- `"$V/session" start` 分配私有目录。`"$V/session" record fmt zig fmt --check src/cli/args.zig` 将命令、合并输出和退出码放入独立子目录，并透传结果。`"$V/session" cleanup` 保留同级证据。`"$V/session" prune` 只回收当前 RUN 的 work 目录顶层中超过两小时且未被打开的 Instruments 原始录制。所有命令都保留系统临时目录中的其他录制。
- `"$V/session" isolate` 在 `$W/repo` 检出当前 HEAD。可追加指定文件或 `--staged` 导入暂存区。仅在底层库和资源匹配时加 `--reuse-kit` 复制 GhosttyKit 与 zig-out。后续从原仓库运行 `"$V/session" sync macos/build.nu` 等命令同步指定的普通文件。删除或重命名用新会话的 `--staged`。用 `(cd "$W/repo" && "$V/macos-build" build)` 在副本构建，Doctor 和测试也在副本执行，清理前回原仓库。
- `"$V/macos-build" build` 和 `"$V/macos-build" test WorkspaceGlobalSearchTests` 直接调用 `macos/build.nu`，传入独立的 `--build-dir`、`--derived-data` 和锁定包选项。测试另传 `--result-bundle`，可用 `--test-suites` 指定逗号分隔的套件。省略套件时执行全部非 UI 测试。成功后保留 JSON 和日志并回收原始测试包；`--keep-result-bundle` 可保留原包。玻璃控件用[严格模式](references/checks.md#本地提交检查)和[真机截图](references/macos.md#液态玻璃标题栏截图)。
- `"$V/cli-smoke" doctor` 与 `"$V/cli-smoke" validate` 只针对本次 macOS Debug 包。按上文套用 `session record` 保留完整控制台记录。
