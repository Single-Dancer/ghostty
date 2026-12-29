# 右分屏与脚本输入

用户可以在当前标签页右侧打开独立终端，向它输入命令，切回原终端并关闭刚创建的分屏。

## Sub-features

- `split-right` 创建同一标签页内的第二个终端。
- `split-input` 仅向指定分屏输入，再切回原终端。
- `split-deny` 禁用脚本后不能枚举或操纵终端。

## How to get to it (user POV)

通过 `File → Split Right`、`⌘D`、命令面板的 `Split Right` 或 AppleScript 的 `split … direction right` 操作。

## Driving it with AppleScript and native menus

Preconditions: [桌面准备](../references/macos.md)完成，独占 Debug 包，空闲标签页只有一个分屏，原终端 `tty` 和 ID 已记录。按顺序执行，先等新提示符，再发送输入。

- **界面** 对三个界面入口逐个从单分屏开始。看到两个 `Terminal pane`，在右侧执行 `tty` 得到不同的设备。截图，输入 `exit` 回车回到单分屏，再测下一入口。
- **脚本创建** 执行以下命令。记录两个不同的 ID 和新增的右侧终端，等它显示提示符。

```sh
osascript > "$E/split-ids.txt" <<EOF
tell application "$APP"
    set originalPane to focused terminal of selected tab of front window
    set originalID to id of originalPane
    set newPane to split originalPane direction right
    return {originalID, id of newPane}
end tell
EOF
cat "$E/split-ids.txt"
```

- **定向输入** 由上一步保存的 ID 找到两个终端。保持新分屏空闲，执行下面的命令。仅右边应出现 `split-731`，两个 TTY 不同，当前标签有两个终端。保存脚本结果和同屏截图。

```sh
RIGHT_ID=$(awk -F ', ' '{print $2}' "$E/split-ids.txt")
osascript > "$E/split-input.txt" <<EOF
tell application "$APP"
    set targetPane to terminal id "$RIGHT_ID"
    input text "echo split-731" to targetPane
    send key "enter" to targetPane
    return {id of targetPane, tty of targetPane, count of terminals of selected tab of front window}
end tell
EOF
cat "$E/split-input.txt"
```

- **焦点与退出** 点击原分屏执行 `tty`，应与最初相同。再次点击右侧，输入 `exit` 回车，只剩原分屏，核对 ID 和 TTY。
- **禁用** 退出本轮实例。仅将本轮配置中的 `macos-applescript` 改为 `false`，以相同参数重新启动并记录新 PID。用界面确认终端可用，再执行 `osascript -e "tell application \"$APP\" to count terminals"`。记录拒绝或 0 个可见终端。尝试上述分屏脚本时另存输出，不能新建分屏。用菜单退出。

## Gotchas

- 发送前要核对 ID 非空且与新增终端一致。用 ID 寻址，前台终端会随点击变化。
- 无系统自动化权限、脚本编译失败、首个终端未就绪都不能证明应用拒绝访问。须先有成功的启用对照。
