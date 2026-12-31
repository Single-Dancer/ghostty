# macOS 工作区控件

沿用 Apple HIG 的原生 macOS 窗口、标题栏和按钮交互。尺寸单位为点。图标按钮采用 [Apple 为 macOS 列出的默认控件尺寸](https://developer.apple.com/design/human-interface-guidelines/accessibility)。行高和字号为 Ghostty 的布局取值。

## 标题栏

- 由 AppKit 布局窗口控件和标题栏附件。通过 [TerminalInterfaceTheme](Sources/Features/Terminal/TerminalInterfaceTheme.swift) 判断是否支持液态玻璃，保留经典主题和旧系统路径。
- 液态玻璃主题使用 AppKit 的紧凑工具栏。按当前系统实测，标题栏高 40，玻璃高 24，垂直居中，上下各留 8。折叠侧栏时保持高度，经典主题沿用原有窗口布局。
- 液态玻璃工作区的搜索按钮点击区域右缘距侧栏分界线 11 点。进入和退出原生全屏时保持对齐，窄窗口空间不足时优先避让右侧按钮。
- [显示选项](Sources/Features/Terminal/Sidebar/TerminalDisplayOptions.swift)、时间线、[搜索和分段按钮](Sources/Features/Terminal/Sidebar/WorkspaceGlassToolbar.swift) 的点击区域统一为 28 × 28。玻璃轮廓从点击区域外缘向内收 2，圆角半径 9。独立按钮的点击区域之间留 6。分隔线独立，点它不会触发任何一侧。
- 时间线、切换侧栏和显示选项按钮的上下留白、按钮间隙与右侧余白均可拖动窗口。玻璃轮廓外的 2 点仍属于按钮。
- [玻璃按钮](Sources/Features/Terminal/TerminalPanelGlass.swift) 保留系统材质和原有轮廓。悬停和按下时，黑色背景的不透明度分别为 7.5% 和 18%。不再画内圈、内缩底板或第二层描边。按下时图标位置、外形尺寸和相邻按钮保持不变。
- 禁用状态不响应鼠标。拖出松开后恢复，保留键盘焦点、辅助功能名称和减少动态效果设置。

## 侧栏

[WorkspaceMetrics](Sources/Features/Terminal/Sidebar/WorkspaceMetrics.swift) 从 SwiftUI 的 [sidebarRowSize](https://developer.apple.com/documentation/swiftui/environmentvalues/sidebarrowsize) 读取系统设置中的侧边栏图标大小。选择不同尺寸时，同级入口的文字与图标同步缩放。会话列表按相同的双行高度计算重排位移。

| 系统设置 | 单行高度 | 主字号 | 双行高度 |
| --- | --- | --- | --- |
| 小 | 28 | 13 | 40 |
| 中 | 30 | 14 | 42 |
| 大 | 34 | 16 | 48 |

- [项目行](Sources/Features/Terminal/Sidebar/TerminalWorkspaceView.swift) 从展开箭头到名称共用整行反馈。更多、添加等图标按钮各占 28 × 28 的正方形，独立响应。
- 同级行、添加项目、返回和快捷入口统一使用 [workspaceRowInset](Sources/Features/Terminal/Sidebar/TerminalSidebarModel.swift)。玻璃侧栏内容宽度达到 200 时左右各留 14，其余情况各留 7。层级缩进放在内容内，悬停背景和点击边界对齐。
- 玻璃与经典主题共用同一套行高。项目、返回、快捷入口、本地任务、待处理和添加项目均按单行高度显示。「添加项目」上下的留白放在按钮外，保持图标和文字的中心位置。
- 复用已有的主题前景色、选中背景与系统强调色。文字允许截断，图标和可点击区域保持原位。

## Git 预览

[Git 预览](Sources/Features/Terminal/Sidebar/WorkspaceGitPreviewView.swift)顶部共用一行高 44 点的导航。返回在左，刷新和仓库操作在右。「变更 / 提交历史」分段控件相对整个预览区域居中，两侧各预留 72 点，容纳两个 28 点按钮、间距和边距。切换页面、展开文件或收起文件栏时，分段控件的位置和尺寸保持不变。

导航下方按页面布局。变更在宽度达到 680 点时使用 236 点文件栏和差异视图，窄窗口逐级查看。提交历史使用全宽，分支筛选和比较放在提交图工具栏里。

窄窗口查看文件详情时，左上角只有一个返回箭头，点击后回到当前文件列表，保留提交草稿和比较上下文。退出预览使用独立的关闭按钮，工作区变更详情放在右下角，提交比较放在右上角。

## 验收

用 [ControlFeedbackTests](Tests/Terminal/ControlFeedbackTests.swift) 检查边缘、分隔线、禁用、拖出取消与连续调整宽度，包含 199 和 200 两侧。按[真机截图流程](../.agents/skills/verify-ghostty/references/macos.md#液态玻璃标题栏截图)核对系统合成的明暗外观。视图像素测试只用于检查反馈边界与状态。

## 会话画布

画布仅在项目工作区按需打开。保留原分屏的布局空间，巡视时用系统窗口背景和文本背景区分画布与卡片，沿用系统强调色表示选择。实线选框代表画布选择，只有进入终端后才显示原生输入光标。所有定位直接完成，不用过渡动画。标题栏与侧栏沿用现有玻璃和经典主题。

- 工具栏高 44 点，图标按钮 28 × 28 点。宽度不足时将缩放移入更多菜单。终端区不足 310 点或输出受保护时，画布覆盖侧栏，保留工具栏里的返回按钮。
- 初次按工作区顺序放置 460 × 274 点的终端，间隔 28 点。标题区高 52 点，右侧和下沿各 14 点可调整尺寸。手动移动在 7 屏幕点内对齐，按住 Option 可临时取消吸附。
- 预览至少 232 × 132 点时显示可见输出摘录，缩小时优先保留名称、归属和状态。离屏卡片不读取输出。受保护时移除输出、自动标题与便签正文。
- 空白拖动平移，Shift 拖动框选，触控板捏合或 Command 加滚轮围绕指针缩放。双击或回车进入，菜单与侧栏提供返回。仅在画布巡视时用 Esc 离开，终端和便签编辑器保留自己的键盘处理。
