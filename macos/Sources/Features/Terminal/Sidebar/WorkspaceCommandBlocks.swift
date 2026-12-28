import AppKit
import GhosttyKit

struct WorkspaceCommandBlock: Equatable, Sendable {
    let command: String
    let output: String

    var isEmpty: Bool {
        command.isEmpty && output.isEmpty
    }

    var clipboardText: String {
        output.isEmpty ? command : output
    }

    func handoff(
        state: SurfaceCommandState, cwd: String?, checkout: URL?
    ) -> (context: String, draft: WorkspaceTaskDraft) {
        let completed = !state.isRunning && state.finishedAt != nil
        let exitCode = completed ? state.lastExitCode : nil
        return (
            agentContext(cwd: cwd, exitCode: exitCode, duration: completed ? state.lastDuration : nil),
            defaultAgentDraft(exitCode: exitCode, checkout: checkout)
        )
    }

    /// Build a bounded diagnostic context suitable for `WorkspaceDispatch` (32 KiB prompt limit).
    func agentContext(
        cwd: String?,
        exitCode: Int32?,
        duration: Duration?,
        maxBytes: Int = 24_576
    ) -> String {
        var headerLines: [String] = []
        if !command.isEmpty {
            headerLines.append("Command: \(command)")
        }
        if let cwd, !cwd.isEmpty {
            headerLines.append("Directory: \(cwd)")
        }
        if let exitCode {
            if let duration {
                headerLines.append("Exit Code: \(exitCode) (\(SurfaceCommandState.compactDuration(duration)))")
            } else {
                headerLines.append("Exit Code: \(exitCode)")
            }
        } else if let duration {
            headerLines.append("Duration: \(SurfaceCommandState.compactDuration(duration))")
        }

        let sanitizedHeader = Self.stripNulls(headerLines.joined(separator: "\n"))
        let sanitizedOutput = Self.stripNulls(output)
        guard !sanitizedOutput.isEmpty else {
            return Self.tailTruncated(sanitizedHeader, maxBytes: maxBytes)
        }

        let separator = sanitizedHeader.isEmpty ? "" : "\n\nOutput:\n"
        let overhead = sanitizedHeader.utf8.count + separator.utf8.count
        guard maxBytes > overhead else {
            return Self.tailTruncated(sanitizedOutput, maxBytes: maxBytes)
        }
        let body = Self.tailTruncated(sanitizedOutput, maxBytes: maxBytes - overhead)
        return sanitizedHeader + separator + body
    }

    func defaultAgentDraft(exitCode: Int32?, checkout: URL? = nil) -> WorkspaceTaskDraft {
        var draft = WorkspaceTaskDraft()
        draft.checkout = checkout
        let failed = (exitCode ?? 0) != 0
        if !command.isEmpty {
            let shortCommand = command
                .split(whereSeparator: \.isWhitespace)
                .prefix(3)
                .joined(separator: " ")
            let clipped = shortCommand.count > 36 ? String(shortCommand.prefix(36)) + "…" : shortCommand
            draft.name = failed
                ? localized("Fix: \(clipped)")
                : localized("Inspect: \(clipped)")
        } else {
            draft.name = failed
                ? localized("Fix Failed Command")
                : localized("Inspect Command Output")
        }
        draft.instruction = failed
            ? localized("Investigate why this command failed based on the shared terminal output and fix the root cause.")
            : localized("Inspect the shared terminal command output and summarize key findings or next steps.")
        return draft
    }

    private static func stripNulls(_ text: String) -> String {
        text.replacingOccurrences(of: "\0", with: "")
    }

    static func tailTruncated(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0, text.utf8.count > maxBytes else { return text }
        let marker = "…\n"
        let budget = max(0, maxBytes - marker.utf8.count)
        guard budget > 0 else { return "" }
        let utf8 = text.utf8
        var index = utf8.index(utf8.endIndex, offsetBy: -budget)
        // Walk forward to the next valid UTF-8 scalar boundary.
        while index < utf8.endIndex, (utf8[index] & 0xC0) == 0x80 {
            index = utf8.index(after: index)
        }
        return marker + String(text[index...])
    }
}

extension Ghostty.SurfaceView {
    /// Read the most recent command and its output from OSC 133 semantic prompt marks.
    func readLastCommandBlock() -> WorkspaceCommandBlock? {
        guard !passwordInput, let surface = self.surface else { return nil }
        var rawCommand = ghostty_string_s()
        var rawOutput = ghostty_string_s()
        guard ghostty_surface_read_last_command_output(surface, &rawCommand, &rawOutput) else {
            return nil
        }
        defer {
            ghostty_string_free(rawCommand)
            ghostty_string_free(rawOutput)
        }
        let command = rawCommand.ptr.map { String(cString: $0) } ?? ""
        let output = rawOutput.ptr.map { String(cString: $0) } ?? ""
        let block = WorkspaceCommandBlock(command: command, output: output)
        return block.isEmpty ? nil : block
    }

    @IBAction func copyLastCommandOutput(_ sender: Any?) {
        guard let block = readLastCommandBlock() else {
            NSSound.beep()
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(block.clipboardText, forType: .string)
    }

    @IBAction func sendLastCommandOutputToAgent(_ sender: Any?) {
        guard let owner = BaseTerminalController.controller(owning: self) as? TerminalController,
              let window = owner.window else {
            NSSound.beep()
            return
        }
        guard owner.sidebar.mode.canDispatchAgentTasks else {
            LocalizedAlert(message: WorkspaceDispatchError.workspaceRequired.localizedDescription)
                .beginSheetModal(for: window)
            return
        }
        guard let block = readLastCommandBlock() else {
            LocalizedAlert(message: localized("No recent command output is available on this terminal."))
                .beginSheetModal(for: window)
            return
        }
        guard let project = resolveWorkspaceProject(in: .shared) else {
            LocalizedAlert(message: localized("Assign this terminal to a project in the workspace sidebar before sending command output to an agent."))
                .beginSheetModal(for: window)
            return
        }

        let checkout = workspaceCheckout?.projectID == project.id ? workspaceCheckout?.worktree.directory : nil
        let (context, draft) = block.handoff(state: commandState, cwd: pwd, checkout: checkout)
        owner.sidebar.toolRequest = .init(
            page: .dispatch(project, context: context, initialDraft: draft)
        )
    }

    @IBAction func jumpToPreviousPrompt(_ sender: Any?) {
        guard let surface = self.surface else { return }
        let action = "jump_to_prompt:-1"
        _ = ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8)))
    }

    @IBAction func jumpToNextPrompt(_ sender: Any?) {
        guard let surface = self.surface else { return }
        let action = "jump_to_prompt:1"
        _ = ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8)))
    }

    func resolveWorkspaceProject(in catalog: WorkspaceCatalog) -> WorkspaceProject? {
        if let projectID = workspaceSession.projectID,
           let project = catalog.projects.first(where: { $0.id == projectID }) {
            return project
        }
        if let checkout = workspaceCheckout,
           let project = catalog.projects.first(where: { $0.id == checkout.projectID }) {
            return project
        }
        guard let pwd, pwd.hasPrefix("/") else { return nil }
        let normalized = URL(fileURLWithPath: pwd).standardizedFileURL.resolvingSymlinksInPath().path
        return catalog.projects
            .filter { project in
                let root = project.directory.standardizedFileURL.resolvingSymlinksInPath().path
                return normalized == root || normalized.hasPrefix(root + "/")
            }
            .max { $0.directory.path.count < $1.directory.path.count }
    }
}
