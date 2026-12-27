import AppKit
import Testing
@testable import Ghostty

struct WorkspaceDispatchTests {
    @MainActor
    @Test func assignmentsHaveIndependentPromptsAndNeverReplayOnRedo() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let project = WorkspaceProject(id: UUID(), directory: directory, name: "Orchid")
        let draft = WorkspaceTaskDraft(name: "Tests", instruction: "Check formatting")
        let plan = try WorkspaceDispatch(
            project: project, groupID: nil, trees: [],
            drafts: [draft, .init(tool: .claude, instruction: "Review diff")], context: "shared branch"
        )
        #expect(plan.sharesDirectory)
        #expect(plan.recipients.map(\.tool) == [.codex, .claude])
        #expect(plan.recipients.allSatisfy { $0.prompt.hasSuffix("shared branch") })
        #expect(!plan.recipients[1].prompt.contains(draft.instruction))
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceAssignment = WorkspaceAssignment(plan.recipients[0].prompt, root: plan.recipients[0].root)
        let retained = config
        #expect(config.workspaceAssignment?.take() == plan.recipients[0].prompt)
        #expect(retained.workspaceAssignment?.take() == nil)
        #expect(retained.workspaceAssignment?.root == plan.recipients[0].root)
    }

    @MainActor
    @Test func changedTargetsAndInvalidPromptsBlockTheWholeBatch() throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo.root)
        func plan(_ draft: WorkspaceTaskDraft) throws -> WorkspaceDispatch {
            try WorkspaceDispatch(
                project: project, groupID: nil, trees: [], drafts: [.init(instruction: "first"), draft], context: ""
            )
        }
        for text in ["   ", "body\0payload", String(repeating: "测", count: 12_000)] {
            #expect(throws: WorkspaceDispatchError.self) { try plan(.init(instruction: text)) }
        }
        #expect(throws: WorkspaceGitError.self) { try plan(.init(instruction: "check", checkout: repo.folder)) }
        let dispatch = try plan(.init(instruction: "second"))
        try dispatch.check(in: catalog)
        try FileManager.default.moveItem(at: repo.root, to: repo.folder.appendingPathComponent("other"))
        try FileManager.default.createDirectory(at: repo.root, withIntermediateDirectories: true)
        #expect(throws: WorkspaceLaunchError.self) { try dispatch.check(in: catalog) }
    }

    @MainActor
    @Test func sharedRecipientsKeepTheSamePrelaunchRevision() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "before")
        var dispatch = try WorkspaceDispatch(
            project: .init(id: UUID(), directory: repo.root, name: "Example"), groupID: nil,
            trees: [], drafts: [.init(instruction: "A"), .init(instruction: "B")], context: ""
        )
        try await dispatch.captureBases()
        #expect(dispatch.bases.count == 1)
        try repo.git("commit", "--allow-empty", "-m", "during")
        for recipient in dispatch.recipients {
            let base = try #require(dispatch.bases[recipient.root]).get()
            let review = try await WorkspaceAgentReview.read(from: base)
            #expect(review.commits.map(\.subject) == ["during"])
        }
    }

    @Test(arguments: WorkspaceAgent.allCases)
    func cliReceivesOneLiteralPositionalArgument(tool: WorkspaceAgent) throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let name = tool == .codex ? "codex" : "claude"
        let script = """
        #!/bin/zsh -f
        [[ "${@[-2]}" == -- && -z "${GHOSTTY_WORKSPACE_TASK+x}" ]] || exit 75
        print -rn -- "${@[-1]}"
        """
        try repo.write(script, name)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: repo.root.appendingPathComponent(name).path)
        let payload = "--help ' \"$(echo unexpected)\"\n中文 \u{1F4AC}"
        let root = try WorkspaceFilesRoot(repo.root)
        let command = try tool.command(executable: "/usr/bin/true", assigned: true, expectedRoot: root)
        #expect(!command.contains(payload))
        #expect(throws: WorkspaceLaunchError.invalidConfiguration) {
            try tool.command(executable: "/usr/bin/true", assigned: true)
        }
        #expect(throws: WorkspaceLaunchError.self) {
            try tool.command(executable: "/usr/bin/true", resumeID: UUID(), assigned: true, expectedRoot: root)
        }
        let (status, bytes) = try run(command, in: repo.root, path: repo.root, prompt: payload)
        #expect(status == 0)
        #expect(bytes == Data(payload.utf8))
    }

    @MainActor
    @Test func replacingTheDirectoryAfterConfirmationBlocksLaunchRetryAndRedo() throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo.root)
        let root = try WorkspaceFilesRoot(project.directory)
        // Keep the fake executable outside the directory being replaced.
        let executable = repo.folder.appendingPathComponent("codex")
        let script = """
        #!/bin/zsh -f
        [[ -z "${GHOSTTY_WORKSPACE_TASK+x}" ]] || exit 75
        if [[ "${@[-2]}" == -- ]]; then print -rn -- "${@[-1]}"; else print -rn -- redo; fi
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceAgent = .codex
        config.workspaceSession.projectID = project.id
        config.workspaceProjectDirectory = project.directory
        config.workingDirectory = project.directory.path
        config.workspaceAssignment = WorkspaceAssignment("check", root: root)
        var redo = config
        try config.prepareWorkspaceDirectory(in: catalog)
        let first = try WorkspaceAgent.codex.command(executable: "/usr/bin/true", assigned: true, expectedRoot: root)
        let again = try WorkspaceAgent.codex.command(executable: "/usr/bin/true", expectedRoot: root)
        let prompt = try #require(config.workspaceAssignment?.take())
        #expect(try run(first, in: repo.root, path: repo.folder, prompt: prompt).1 == Data("check".utf8))
        #expect(redo.workspaceAssignment?.take() == nil)
        #expect(try run(again, in: repo.root, path: repo.folder, prompt: nil).1 == Data("redo".utf8))

        try FileManager.default.moveItem(at: repo.root, to: repo.folder.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: repo.root, withIntermediateDirectories: false)
        #expect(throws: WorkspaceLaunchError.directoryChanged) {
            try config.prepareWorkspaceDirectory(in: catalog, selection: repo.root)
        }
        #expect(throws: WorkspaceLaunchError.directoryChanged) { try redo.prepareWorkspaceDirectory(in: catalog) }
        for (command, input) in [(first, Optional(prompt)), (again, nil)] {
            let (status, bytes) = try run(command, in: repo.root, path: repo.folder, prompt: input)
            #expect(status != 0)
            #expect(bytes.isEmpty)
        }
    }

    private func run(_ command: String, in directory: URL, path: URL, prompt: String?) throws -> (Int32, Data) {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Never run user shell profiles or an installed CLI in this test.
        child.arguments = ["-fc", command.replacingOccurrences(of: "/bin/zsh -ilc ", with: "/bin/zsh -fc ")]
        let physical = try #require(realpath(directory.path, nil))
        defer { free(physical) }
        child.environment = [
            "PATH": path.path,
            "GHOSTTY_WORKSPACE_DIRECTORY": String(cString: physical),
        ]
        child.environment?["GHOSTTY_WORKSPACE_TASK"] = prompt
        let pipe = Pipe()
        child.standardOutput = pipe
        try child.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        return (child.terminationStatus, bytes)
    }
}
