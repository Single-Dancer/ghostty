import AppKit
import GhosttyKit

enum WorkspaceLaunchError: LocalizedError {
    case outsideProject, outsideWorktree, missingExecutable, invalidConfiguration
    case directoryChanged, conversationInUse, cannotCreateTab

    var errorDescription: String? {
        switch self {
        case .outsideProject: return localized("Select the project directory or one of its subdirectories.")
        case .outsideWorktree: return localized("Select the current worktree root or one of its subdirectories.")
        case .missingExecutable: return localized("Cannot find the application executable to receive session events.")
        case .invalidConfiguration: return localized("Cannot configure session events.")
        case .directoryChanged: return localized("The directory changed. Check the project and session directories again.")
        case .conversationInUse: return localized("This conversation is open in another terminal. Go to that session or try again after it exits.")
        case .cannotCreateTab: return localized("Cannot create a tab in this window.")
        }
    }
}

extension WorkspaceProject {
    @MainActor
    func sessionDirectory(
        _ selection: URL?, in catalog: WorkspaceCatalog? = nil, worktree: WorkspaceWorktree? = nil
    ) throws -> URL {
        if let catalog, catalog.projects.first(where: { $0.id == id })?.directory.path != directory.path {
            throw WorkspaceLaunchError.directoryChanged
        }
        // The catalog stores a canonical path. A new link at that path must
        // never silently redefine the project boundary or the saved child.
        let projectRoot = try WorkspaceCatalog.checkedDirectory(directory)
        guard directory.path == projectRoot.path else { throw WorkspaceLaunchError.directoryChanged }
        try worktree?.validate(for: projectRoot)
        let root = worktree?.directory ?? projectRoot
        let child = try selection.map(WorkspaceCatalog.checkedDirectory) ?? root
        guard child.pathComponents.starts(with: root.pathComponents) else {
            throw worktree == nil ? WorkspaceLaunchError.outsideProject : WorkspaceLaunchError.outsideWorktree
        }
        if let selection, selection.path != child.path { throw WorkspaceLaunchError.directoryChanged }
        guard FileManager.default.isReadableFile(atPath: child.path) else {
            throw WorkspaceCatalog.DirectoryError.unavailable
        }
        return child
    }
}

enum WorkspaceAgent: String, CaseIterable, Codable {
    case codex = "Codex"
    case claude = "Claude Code"

    private var events: [String] {
        let common = ["SessionStart", "UserPromptSubmit", "PermissionRequest", "PostToolUse",
                      "Stop", "Interrupt", "SessionEnd"]
        switch self {
        case .codex: return common + ["PreToolUse", "PreModelRequest"]
        case .claude:
            return common + [
                "PostToolUseFailure", "PostToolBatch", "PermissionDenied",
                "Elicitation", "ElicitationResult", "Notification", "StopFailure",
            ]
        }
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func command(
        executable: String, resumeID: UUID? = nil, assigned: Bool = false, expectedRoot: WorkspaceFilesRoot? = nil,
        isolated: Bool = false,
        claudeStatusLine: Bool = UserDefaults.standard.bool(forKey: WorkspaceUsageSample.claudeStatusKey)
    ) throws -> String {
        guard !isolated || assigned, !assigned || expectedRoot != nil, resumeID == nil || expectedRoot == nil else {
            throw WorkspaceLaunchError.invalidConfiguration
        }
        let observer = "\(Self.quote(executable)) +workspace-event"
        let usage = "\(Self.quote(executable)) +workspace-usage \(Self.quote(rawValue))"
        var arguments: [String]
        switch self {
        case .codex:
            // Session flags let Codex review the exact same command on each
            // launch. Keep the per-surface routing ID out of the hook definition.
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            func group(_ handler: String) throws -> String {
                guard let command = String(data: try encoder.encode(handler), encoding: .utf8) else {
                    throw WorkspaceLaunchError.invalidConfiguration
                }
                return #"[{hooks=[{type="command",command=\#(command),timeout=3}]}]"#
            }
            let eventGroup = try group(observer)
            var hooks = events.map { "\($0)=\(eventGroup)" }
            hooks.append("PostModelRequest=\(try group(usage))")
            arguments = ["codex", "--no-daemon", "-c", "hooks={\(hooks.joined(separator: ","))}"]
        case .claude:
            let handler: [String: Any] = ["type": "command", "command": observer, "timeout": 3]
            let hooks = Dictionary(uniqueKeysWithValues: events.map { ($0, [["hooks": [handler]]]) })
            var overrides: [String: Any] = ["hooks": hooks]
            // Never shadow the user's own status line without their opt-in.
            if claudeStatusLine { overrides["statusLine"] = ["type": "command", "command": usage] }
            let json = try JSONSerialization.data(withJSONObject: overrides, options: [.sortedKeys])
            guard let settings = String(data: json, encoding: .utf8) else {
                throw WorkspaceLaunchError.invalidConfiguration
            }
            arguments = ["claude", "--settings", settings]
        }
        if let resumeID {
            // A saved tui.resume_cwd preference can otherwise redirect a
            // relocated conversation back into the old checkout.
            if self == .codex { arguments += ["--cd", "."] }
            arguments += [self == .codex ? "resume" : "--resume", resumeID.uuidString.lowercased()]
        }

        // A GUI launch often lacks the shell's pnpm/nvm PATH. Load it in the
        // new PTY and re-check cwd after the user's startup files have run.
        // macOS login(1) loses the child's exit code. Report it before the
        // wrapper exits, including failures to resolve the directory or CLI.
        let missingTool = localized("Cannot find \(arguments[0]). Check the terminal PATH and installation directory.")
        // A directory can be replaced under the same path while login files run.
        // Check the physical cwd even when a redo has already consumed the prompt.
        let changedRoot = expectedRoot.map {
            " || [[ $(LC_ALL=C /usr/bin/stat -f '%d:%i:%.9FB' .) != '\($0.statIdentity)' ]]"
        } ?? ""
        // Keep arbitrary text out of the shell source and its history. The CLI
        // receives one positional argument. Drop the variable before running helpers.
        let task = assigned ? #"""
          [[ -n "$GHOSTTY_WORKSPACE_TASK" ]] || return 1
          set -- "$@" -- "$GHOSTTY_WORKSPACE_TASK"
          unset GHOSTTY_WORKSPACE_TASK
        """# : ""
        let isolation = isolated ? #"""
          if ! \#(Self.quote(executable)) +workspace-check-isolation </dev/null; then
            print -u2 -- \#(Self.quote(localized("A new worktree changed before launch. Check its branch and files.")))
            return 1
          fi
          unset \#(WorkspaceIsolationCheck.key)
        """# : ""
        let script = #"""
        function ghostty_start_workspace_agent() {
        \#(task)
          builtin cd -P -- "$GHOSTTY_WORKSPACE_DIRECTORY" || return 1
          if [[ "$PWD" != "$GHOSTTY_WORKSPACE_DIRECTORY" ]]\#(changedRoot); then
            print -u2 -- \#(Self.quote(localized("Project directory changed. Locate it again.")))
            return 1
          fi
          unset GHOSTTY_WORKSPACE_DIRECTORY
          if ! whence -p -- "$1" >/dev/null; then
            print -u2 -- \#(Self.quote(missingTool))
            return 127
          fi
        \#(isolation)
          command "$@"
        }
        result=0
        ghostty_start_workspace_agent "$@" || result=$?
        \#(Self.quote(executable)) +workspace-exit "$result" </dev/null
        exit "$result"
        """#
        let values = [script, "ghostty"] + arguments
        // On macOS libghostty already prefixes shell commands with "exec -l".
        return "/bin/zsh -ilc " + values.map(Self.quote).joined(separator: " ")
    }
}

extension TerminalSidebarModel {
    @discardableResult
    func newSession(
        in project: WorkspaceProject,
        agent: WorkspaceAgent? = nil,
        name: String = "",
        directory selection: URL? = nil,
        splitRight: Bool = false,
        resumeID: UUID? = nil,
        groupID: UUID? = nil,
        worktree: WorkspaceWorktree? = nil,
        assignment: WorkspaceAssignment? = nil
    ) throws -> TerminalController? {
        guard assignment == nil || (agent != nil && resumeID == nil) else { throw WorkspaceLaunchError.invalidConfiguration }
        let directory = try project.sessionDirectory(selection, in: .shared, worktree: worktree)
        let catalog = WorkspaceCatalog.shared
        if let groupID, catalog.projects.first(where: { $0.id == project.id })?.group(groupID) == nil {
            throw WorkspaceGroupError.changed
        }
        guard let window = current.window, let controller = window.terminalController else { return nil }
        var config = Ghostty.SurfaceConfiguration()
        config.context = splitRight ? GHOSTTY_SURFACE_CONTEXT_SPLIT : GHOSTTY_SURFACE_CONTEXT_TAB
        config.workingDirectory = directory.path
        config.workspaceSession.groupID = groupID
        config.workspaceProjectDirectory = project.directory
        config.workspaceWorktree = worktree
        if let agent {
            if let resumeID {
                try WorkspaceConversationRegistry.shared.requireAvailable(agent, sessionID: resumeID)
            }
            guard let executable = Bundle.main.executablePath else { throw WorkspaceLaunchError.missingExecutable }
            config.command = try agent.command(executable: executable, resumeID: resumeID)
            config.workspaceAgent = agent
            config.workspaceAssignment = assignment
            config.workspaceResumeID = resumeID
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        config.workspaceTitle = title.isEmpty ? nil : title
        catalog.setCollapsed(false, for: project.id)
        if let groupID { catalog.setGroupCollapsed(false, in: project.id, groupID: groupID) }
        if splitRight {
            config.workspaceSession.projectID = project.id
            guard let focus = focusedSession,
                  controller.newSplit(at: focus, direction: .right, baseConfig: config) != nil else { return nil }
            return controller
        }
        return TerminalController.newTab(
            controller.ghostty,
            from: window,
            withBaseConfig: config,
            projectID: project.id
        )
    }
}
