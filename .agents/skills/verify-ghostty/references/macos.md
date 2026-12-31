# macOS 原生界面与 AppleScript

## 确认目标

先在本轮完成 [Launch 和 Doctor](../SKILL.md#launch)。需要登录的图形桌面，按任务检查辅助功能、自动化和录屏授权。涉及 UI 时先遵守项目的 UI 工作流。CLI 和 C 示例无需桌面权限。

```sh
ps -axww -o pid=,comm= | grep -i '/Ghostty.app/Contents/MacOS/ghostty$'
```

**发现已运行的 Ghostty 时先核对路径与包标识。** 同一登录会话中已有 Debug 实例、另一个 XCUITest 或归属不清时，换独立测试用户或记录阻塞，保持其窗口不动。不同目录的包也可能共享同一标识。Debug 的 `GHOSTTY_USER_DEFAULTS_SUITE` 只隔离部分偏好，工作区还有 `UserDefaults.standard` 和应用支持目录。使用空白测试账户或可还原的临时用户环境进行工作区写操作。不删除用户配置或设置 `GHOSTTY_CLEAR_USER_DEFAULTS`。

## 手动窗口与脚本

在上述独占环境执行。需要测试 Git 时先按[样例库步骤](../features/git-preview.md)准备目录。直接启动本轮可执行文件可记录真实 PID。AppleScript 始终指向绝对包路径。

```sh
APP="$W/build/Debug/Ghostty.app"
EXE="$APP/Contents/MacOS/$(plutil -extract CFBundleExecutable raw "$APP/Contents/Info.plist")"
SUITE="org.ghostty.verify.$(basename "$RUN")"
mkdir -p "$W/terminal" "$W/tmp"
cat > "$W/ui.ghostty" <<EOF
working-directory = $W/terminal
window-save-state = never
auto-update = off
macos-applescript = true
EOF
GHOSTTY_CONFIG_PATH="$W/ui.ghostty" GHOSTTY_USER_DEFAULTS_SUITE="$SUITE" \
  TMPDIR="$W/tmp/" LLVM_PROFILE_FILE="$W/tmp/%p.profraw" \
  "$EXE" -ApplePersistenceIgnoreState YES -InterfaceLanguage en > "$E/app.log" 2>&1 &
APP_PID=$!
printf '%s\n' "$APP_PID" > "$E/app.pid"
ps -p "$APP_PID" -o pid=,comm= > "$E/app-process.txt"
```

核对记录中 PID 对应 `$EXE`。确认仍属本轮后，按 `macos/AGENTS.md` 用脚本激活该包。等待首个窗口和提示符，再读实际终端。首次可能需要允许自动化。每次重新启动都重新确认归属，避免 AppleScript 意外拉起另一个实例。

```sh
osascript -e "tell application \"$APP\" to activate"
osascript > "$E/terminal-ready.txt" <<EOF
tell application "$APP"
    set t to focused terminal of selected tab of front window
    return {count of windows, id of t, tty of t, pid of t, working directory of t}
end tell
EOF
cat "$E/terminal-ready.txt"
```

首个窗口应有可用的终端 ID、TTY 和前台 PID。在该终端键入 `pwd`、`tty`、`printf 'ready-%s\n' 731` 并回车，确认路径为 `$W/terminal` 的实际绝对路径、TTY 与脚本一致并出现 `ready-731`。看不到提示符或输出、脚本返回空对象、配置加载报错都需先排查。UI 操作优先用可访问性名称、菜单项和快捷键。键入终端的命令使用实际路径，启动 shell 中的 `W` 等变量不会自动传入终端。

## 液态玻璃标题栏截图

在 macOS 27+ 的已解锁桌面上，用 [macos-capture](../scripts/macos-capture) 检查工作区标题栏搜索按钮。先完成 Launch 的会话初始化和工具链检查。预检只读取录屏权限、锁屏状态、系统版本和 Debug 实例。保持主屏有足够空间（至少 1140 × 400 点），截图期间不要切换窗口。

```sh
"$V/macos-capture" preflight
"$V/session" isolate --reuse-kit
(cd "$W/repo" && "$V/macos-build" build && "$V/macos-capture" before)
```

上例假定已有匹配的 GhosttyKit 和 zig-out。若 HEAD 中的 `macos/build.nu` 尚不支持隔离参数，在首次构建前从原仓库执行 `"$V/session" sync macos/build.nu`，两轮使用同一份构建脚本。否则省略 `--reuse-kit`，在隔离仓库按 Launch 先完成 Zig 构建。从原仓库用 `"$V/session" sync 文件路径…` 同步本轮 Swift 改动，保留同一基线、壁纸和显示缩放，再执行以下命令。

```sh
(cd "$W/repo" && "$V/macos-build" build && "$V/macos-capture" after)
"$V/macos-capture" compare
```

工具只在 `$W/repo` 临时加入[原生测试](../scripts/CaptureTitlebarTests.swift)，用本轮 Debug 宿主的真实标题栏、独立空工作区和样例壁纸。它核对进程绝对路径后激活宿主，向测试窗口发送悬停、按下、拖出和松开事件，不移动系统指针。每次在 `screencapture -R` 前后核对窗口 PID、前台、关键窗口、屏幕范围和遮挡，只保留系统合成后的标题栏区域。锁屏、权限不足、失焦、裁切或遮挡时记录「视觉验收未完成」，排除阻塞后重跑。视图缓存和单窗口截图无法验证系统合成的玻璃效果。

核对 `$E/capture-before`、`$E/capture-after` 各 16 张 PNG 和 `windows.jsonl`。深色窗口宽 1100、768、390 点，浅色宽 768 点，高均为 360 点。若两轮分属不同会话，用 `"$V/macos-capture" compare "$BEFORE_DIR" "$AFTER_DIR"` 指定对应截图目录。打开 `$E/compare.html`，逐项检查 `idle` 默认、`hover` 悬停、`pressed` 按下和 `cancel` 取消。确认按压沿原玻璃轮廓变深、无额外内圈、移出松开后复原。对比命令只校验文件和像素尺寸，仍需人工检查状态变化。该流程不覆盖真实终端输入、其他按钮或物理鼠标操作。

### 原生全屏进退

验证原生全屏时，在上面的 `before`、`after`、`compare` 三条命令中都加上 `--fullscreen`，例如 `"$V/macos-capture" after --fullscreen`。将指针停在主屏中央，允许测试窗口短暂切换桌面空间。该选项复用录屏和激活权限，不会移动指针。

每轮多保存两张图。1100 点深色窗口由真实 `TerminalController` 进入主屏原生全屏（`fullscreen-idle.png`），再退出并恢复原窗口（`restored-1100-idle.png`）。使用空终端树和隔离侧栏，等待控制器收到系统回调。允许本窗口自己的全屏标题栏子窗口覆盖主窗口，仍检查其他遮挡。

`windows.jsonl` 的 `positions` 以点记录各控件的水平边距、距标题栏顶部的距离、宽和高。搜索和标题从主窗口左侧量起，操作按钮组、时间线和显示选项从右侧量起。系统菜单栏出现时，AppKit 可能将整条标题栏下移，截图和垂直对齐检查都从实际标题栏顶部开始。

`before` 允许记录已有偏移，`after` 在保留截图后自动检查进退全屏的两组位置是否与 `dark-1100-idle` 一致。全屏图宽度随主屏变化，目测请用相同缩放比例。该流程核对布局稳定后的结果，不会主动唤出菜单栏。

## XCUITest 与截图

- 单独跑 UI 自动化前先退出手动实例。用 `open -a Xcode macos/Ghostty.xcodeproj` 打开工程，选择 `Ghostty` scheme 和 My Mac，在 Test Navigator 逐项运行 `GhosttyUITests`。命令面板选 `GhosttyCommandPaletteTests/testDismissingCommandPalette`，焦点选 `GhosttyMouseStateTests/testSearchFocusState` 及 `testSelectionFocusChange`。`testSelectCommandWithMouse` 会关闭全部窗口，只在完全隔离的测试会话中使用。
- `macos/build.nu --action test` 明确跳过 `GhosttyUITests`。`GhosttyCustomConfigCase` 还检查 Xcode IDE 环境，使用英文标签、临时配置和共享的 `GHOSTTY_UI_TESTS` 偏好域。确认 Report Navigator 实际列出预期用例及结果，将对应 `.xcresult` 和附件导出到 `$E`。空套件、缺失权限、别的窗口抢焦点均须注明。
- 界面改动先在原版本获取基线，用独立构建目录或原有基线包，禁止重置当前工作区。变更后在相同数据、主题、缩放和窗口大小复测。按项目要求覆盖桌面、平板、手机对应尺寸。原生窗口记录实际点数与最小尺寸限制；不可达尺寸单列。对比图标明「变更前」「变更后」，必要时另录短视频和性能数据。
- 截图可执行 `screencapture -i -w "$E/palette-menu-before.png"`，手动选中本轮窗口，另存打开中、关闭后等状态。自动化使用 XCUITest 附件。检查图像能打开且不含其他应用或隐私内容。用动作记录和状态回读证明焦点、导航及副作用。

## 退出与回收

在仍可识别本次应用时先从 UI 撤销测试项目、关闭临时会话，恢复本轮切换的偏好。确认当前 PID 与包路径仍匹配，且只有本轮测试窗口，才能执行以下命令。

```sh
if [ "$(ps -p "$APP_PID" -o comm=)" = "$EXE" ]; then
  osascript -e "tell application \"$APP\" to quit"
  wait "$APP_PID"
fi
ps -p "$APP_PID" -o pid=,comm=
```

退出确认框要在本轮窗口处理。禁用脚本时用菜单退出。卡住时核对 PID、启动时间及绝对路径，确认没有用户任务再 `kill -TERM "$APP_PID"` 并 `wait "$APP_PID"`，进程应消失。Xcode 管理的测试用 Stop 停止，等测试宿主退出。只清理本次新建的私有偏好域，核对名称后执行。

```sh
if [ "$SUITE" = "org.ghostty.verify.$(basename "$RUN")" ] && defaults read "$SUITE" >/dev/null 2>&1; then
  defaults delete "$SUITE"
fi
```

不要清空共享的 Debug、标准或 UI 测试偏好域。最后返回 [Cleanup](../SKILL.md#cleanup) 回收本轮工作目录。

即使只跑宿主单测，Dock 也可能在测试退出后继续映射临时包内的 `DockTilePlugin.plugin`。若清理被拦截，先用 `lsof -nP +D "$W"` 看文件路径，再按返回的 PID 运行 `ps -p "$PID" -o pid=,etime=,comm=`。若仅有系统的 `com.apple.dock.external.extra` 映射本轮插件，等待系统释放后重试 `"$V/session" cleanup`，不要终止 Dock 或其他应用。若仍被占用，记录 PID 和保留的工作目录，不能声称已清理。
