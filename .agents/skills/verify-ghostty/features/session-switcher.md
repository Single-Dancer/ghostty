# 跨窗口切换与输出搜索

用户可以在当前窗口或所有工作区窗口中定位已有会话，并从可见的终端输出找到目标分屏。

## Sub-features

- `switch-scope` 在本窗和所有窗口中区分同一查询。
- `switch-output` 从输出片段回到正确的窗口与分屏。
- `switch-privacy` 隐藏输出后收起敏感范围，轻量模式保持普通终端行为。

## How to get to it (user POV)

按 `⌘P`、点击侧栏的 `Quick Switch Session`，或在命令面板选择 `Workspace: Quick Switch Session…`。工作区中的范围选择器为 `Search in`。

## Driving it with native controls and AppleScript

Preconditions: 从[桌面准备](../references/macos.md)开始。用 `File → New Window` 建立两个独立的工作区窗口 A、B。通过会话行右键的 `Rename Session…` 分别命名 `alpha-731` 和 `beta-824`。在 B 执行 `printf 'verify-%s\n' 824`。记录各自的 `tty` 和终端 ID，回到 A，关闭其他弹层。

- **窗口范围** 从 A 依次测试三个入口。聚焦名为 `Quick Switch Session` 的输入框，在 `This Window` 里搜索 `beta-824`，应无 B。切到 `All Windows`，用相同查询只出现一个匹配项。记录两种状态，按回车或点击该行，窗口 B 前置。直接执行 `tty`，必须匹配 B。再次读 `osascript -e "tell application \"$APP\" to get id of focused terminal of selected tab of front window"`。
- **隐藏侧栏** 在 A 用 `Workspace: Hide Sidebar` 隐藏侧栏，通过 `⌘P` 和面板分别重复。按 Escape 应回到 A，选择 B 应聚焦 B。检查没有额外创建同名会话。
- **输出** 在 A 打开切换器，选择 `Terminal Output`，输入 `verify-824`，等待搜索完成。片段应包含 B 的真实输出。选择后应定位到 B 并高亮匹配行，保存片段和目标截图。退出搜索后确认 TTY。
- **隐私** 记录初始状态。通过 `Workspace: Agent Overview` 中的 `Hide Terminal Output` 隐藏输出，关闭概览并重新打开切换器。只剩 `This Window` 与 `All Windows`，不显示 `Terminal Output` 及 `Task History`。用 `Show Terminal Output` 恢复原设置。
- **轻量模式** 切换到 `Compact Mode`，再次打开切换器，确认没有工作区范围选择器、项目、Agent 或 Git 预览项。退出后输入 `printf 'plain-%s\n' 731`，保留输出。

## Gotchas

- 两个标签页可能属于同一窗口。通过 `count of windows` 和不同 TTY 确认前置条件。名称搜索与输出搜索用不同标记，避免标题或键入的命令造成假命中。
- 输出被隐藏、密码输入、备用屏幕或模态窗口可能使目标不可读。缺少所需前置数据时记录阻塞，不改用当前窗口的结果。
