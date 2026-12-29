# 命令面板

用户可以从当前终端查找并执行命令，取消后继续在原来的分屏输入。

## Sub-features

- `palette-open` 打开后可搜索。
- `palette-dismiss` 点击空白或 Escape 取消并恢复焦点。
- `palette-run` 键盘和鼠标均可执行 Clear Screen。

## How to get to it (user POV)

用 `View → Command Palette`、`⌘⇧P`，或对当前终端执行 AppleScript 动作 `toggle_command_palette`。

## Driving it with XCUITest and AppleScript

Preconditions: 已完成[桌面准备](../references/macos.md)，只有可丢弃的测试终端。每轮先执行 `printf 'before-%s\n' 341`，记录原终端的 `tty`。在 Xcode 中对应 `GhosttyCommandPaletteTests/testDismissingCommandPalette`。

- **菜单** 点击 `app.menuItems["Command Palette"].firstMatch`，等待按钮谓词 `label CONTAINS[c] 'Clear Screen'` 命中。保存展开截图。点击面板以外的终端空白，检查按钮消失，原输出仍在。
- **键盘** 用 `app.typeKey("p", modifierFlags: [.command, .shift])` 打开，键入 `Clear Screen`，按 Escape。按钮消失后直接输入 `tty` 回车，不再点击终端，结果应匹配原 TTY。
- **脚本** 在本轮手动实例上执行 `osascript -e "tell application \"$APP\" to perform action \"toggle_command_palette\" on focused terminal of selected tab of front window"`。保存返回值 `true` 和面板截图，按 Escape 关闭。
- **执行** 重新打开，搜索 `Clear Screen` 并回车。再写入标记、重新打开并用鼠标点击同名按钮。两次都要看到面板消失、可见屏幕上的标记清除，新输入 `printf 'after-%s\n' 341` 能直接产生 `after-341`。

## Gotchas

- 先清空残留查询并确认选中项，避免空查询时触发其他动作。不要在真实会话执行清屏或关闭所有窗口。
- 只断言面板消失会漏掉焦点问题。涉及工作区命令时还需隐藏侧栏，重复打开、取消、执行和输入，并检查轻量模式。
