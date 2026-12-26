import SwiftUI

struct WorkspaceNewSessionView: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    @Environment(\.dismiss) private var dismiss
    @State private var tool: WorkspaceAgent? = .codex
    @State private var name = ""
    @State private var directory: URL?
    @State private var splitRight = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Text("新建会话").font(.title2.weight(.semibold))
                Label(project.name, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                GridRow {
                    Text("类型")
                    Picker("类型", selection: $tool) {
                        ForEach(WorkspaceAgent.allCases, id: \.self) { agent in
                            Text(verbatim: agent.rawValue).tag(Optional(agent))
                        }
                        Text("Shell").tag(WorkspaceAgent?.none)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                GridRow {
                    Text("名称")
                    TextField("可选，留空时使用终端标题", text: $name)
                        .accessibilityLabel("会话名称")
                }
                GridRow {
                    Text("位置")
                    Picker("打开位置", selection: $splitRight) {
                        Text("新标签").tag(false)
                        Text("右侧分屏").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                GridRow {
                    Text("目录")
                    Button(action: chooseDirectory) {
                        HStack {
                            Image(systemName: "folder")
                            Text(verbatim: (directory ?? project.directory).path)
                                .lineLimit(1).truncationMode(.head)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    .help("选择项目目录或子目录")
                }
            }
            if let failure {
                Text(verbatim: failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if tool == .codex {
                Text("首次在 Codex 的 /hooks 中信任事件钩子后，侧栏才会显示状态。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("创建会话", action: create).keyboardShortcut(.defaultAction)
            }
        }
        .buttonStyle(.automatic)
        .padding(22)
        .frame(width: 424)
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = directory ?? project.directory
        panel.prompt = "选择目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            directory = try project.sessionDirectory(url, in: .shared)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func create() {
        do {
            guard try model.newSession(
                in: project, agent: tool, name: name, directory: directory, splitRight: splitRight
            ) != nil else {
                failure = "无法在当前窗口新建标签。"
                return
            }
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }
}
