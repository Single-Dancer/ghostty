import Darwin
import Foundation
import Testing
@testable import Ghostty

extension WorkspaceIntegrationTests {
    @MainActor
    @Test(arguments: [Int32(0), Int32(17)])
    func checksRejectAndStopJobsLeftBehindByTheShell(exitCode: Int32) async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let source = try await task("feature", file: "a", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [source])
        let test = WorkspaceCommand(name: "Background", text: """
            /bin/zsh -f -c 'trap "" TERM HUP; touch ready; sleep 5; exit 17' >/dev/null 2>&1 &
            child=$!
            for attempt in {1..100}; do
                [[ -e ready ]] && break
                sleep 0.02
            done
            [[ -e ready ]] || exit 2
            echo "$$ $child"
            exit \(exitCode)
            """, kind: .test)
        let request = WorkspaceIntegrationChecks.Request(plan: plan, projectID: UUID(), commands: [test])
        let checks = WorkspaceIntegrationChecks()
        let attempt = try #require(checks.start(request) {})
        await attempt.value
        let run = try #require(checks.runs.first)
        let identifiers = run.output.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        try #require(identifiers.count == 2)
        #expect(checks.failureSummary != nil)
        #expect(!checks.allowsMerge(request, hasTests: true))
        if exitCode != 0 { #expect(run.state == .exited(exitCode)) }
        #expect(kill(identifiers[1], 0) == -1)
        #expect(kill(-identifiers[0], 0) == -1)
        #expect(!FileManager.default.fileExists(atPath: run.root.directory.path))
    }

    @MainActor
    @Test func checksRunOnCombinedTreeInAnIndependentRepository() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let first = try await task("first", file: "a", in: repo)
        let second = try await task("second", file: "b", in: repo)
        try repo.write("target", "c")
        try repo.git("add", "c")
        try repo.git("commit", "-m", "diverge")
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [first, second])
        let tree = try #require(plan.preview.steps.last?.tree)
        let build = WorkspaceCommand(name: "Build", text: "cat a b c > result", kind: .build)
        let test = WorkspaceCommand(name: "Test", text: """
            set -e
            test "$(cat result)" = firstsecondtarget
            test "$(git rev-parse HEAD^{tree})" = \(tree)
            test "$(git rev-parse --git-common-dir)" = .git
            test ! -e .git/objects/info/alternates
            test -z "$(git remote)"
            test -z "$(git branch --list main first second)"
            echo combined
            """, kind: .test)
        let request = WorkspaceIntegrationChecks.Request(plan: plan, projectID: UUID(), commands: [build, test])
        let checks = WorkspaceIntegrationChecks()
        #expect(!checks.allowsMerge(request, hasTests: true))
        let run = try #require(checks.start(request) {})
        await run.value
        #expect(checks.phase == .passed)
        #expect(checks.allowsMerge(request, hasTests: true))
        #expect(checks.runs.map(\.state) == [.exited(0), .exited(0)])
        #expect(checks.runs.last?.output.contains("combined") == true)
        let checkout = try #require(checks.runs.first?.root.directory)
        #expect(!FileManager.default.fileExists(atPath: checkout.path))
        #expect(try await WorkspaceReviewBase.head(in: repo.root) == plan.target.head)
        for root in [repo.root, first.directory, second.directory] {
            #expect(try await WorkspaceGitChanges.snapshot(in: root).files.isEmpty)
        }
        var edited = test
        edited.text = "echo different"
        #expect(!checks.allowsMerge(.init(plan: plan, projectID: request.projectID, commands: [build, edited]), hasTests: true))
        let refreshed = try await WorkspaceIntegration.prepare(in: repo.root, trees: [second, first])
        #expect(!checks.allowsMerge(.init(plan: refreshed, projectID: request.projectID, commands: [build, test]), hasTests: true))
        checks.selectionChanged(to: .init(plan: plan, projectID: request.projectID, commands: [test]))
        #expect(checks.phase == .stale)
        #expect(!checks.allowsMerge(request, hasTests: true))
    }

    @MainActor
    @Test(arguments: ["printf changed > a", "git update-index --assume-unchanged a && printf changed > a"])
    func checksCannotPassWithRewrittenTrackedFiles(edit: String) async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let source = try await task("feature", file: "a", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [source])
        let build = WorkspaceCommand(name: "Rewrite", text: edit, kind: .build)
        let test = WorkspaceCommand(name: "Test", text: "exit 0", kind: .test)
        let request = WorkspaceIntegrationChecks.Request(plan: plan, projectID: UUID(), commands: [build, test])
        let checks = WorkspaceIntegrationChecks()
        let run = try #require(checks.start(request) {})
        await run.value
        #expect(!checks.allowsMerge(request, hasTests: true))
        #expect(checks.runs.map(\.state) == [.exited(0)])
        #expect(checks.failureSummary != nil)
        #expect(try String(contentsOf: source.directory.appendingPathComponent("a"), encoding: .utf8) == "feature")
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent("a").path))
    }

    @MainActor
    @Test func checksRejectServicesAndRevokedConfirmationBeforeLaunch() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let source = try await task("feature", file: "a", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [source])
        let checks = WorkspaceIntegrationChecks()
        let service = WorkspaceCommand(name: "Service", text: "exit 0", kind: .start)
        let projectID = UUID()
        let invalid = WorkspaceIntegrationChecks.Request(plan: plan, projectID: projectID, commands: [service])
        #expect(checks.start(invalid) {} == nil)
        let test = WorkspaceCommand(name: "Test", text: "exit 0", kind: .test)
        let request = WorkspaceIntegrationChecks.Request(plan: plan, projectID: projectID, commands: [test])
        var confirmations = 0
        let attempt = checks.start(request) {
            confirmations += 1
            if confirmations == 2 { throw WorkspaceCommandsError.changed }
        }
        await attempt?.value
        #expect(confirmations == 2)
        #expect(checks.runs.isEmpty)
        #expect(!checks.allowsMerge(request, hasTests: true))
    }

    @MainActor
    @Test func failureStopsSequenceAndSummaryIdentifiesThePreview() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let source = try await task("feature", file: "a", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [source])
        let checks = WorkspaceIntegrationChecks()
        let empty = WorkspaceIntegrationChecks.Request(plan: plan, projectID: UUID(), commands: [])
        #expect(checks.allowsMerge(empty, hasTests: false))
        #expect(!checks.allowsMerge(empty, hasTests: true))
        let build = WorkspaceCommand(name: "Compile", text: "echo diagnostic >&2; exit 17", kind: .build)
        let test = WorkspaceCommand(name: "Test", text: "exit 0", kind: .test)
        let request = WorkspaceIntegrationChecks.Request(plan: plan, projectID: empty.projectID, commands: [build, test])
        let run = try #require(checks.start(request) {})
        await run.value
        #expect(checks.runs.map(\.state) == [.exited(17)])
        #expect(!checks.allowsMerge(request, hasTests: true))
        #expect(!checks.allowsMerge(empty, hasTests: false))
        let summary = try #require(checks.failureSummary)
        #expect(summary.contains("diagnostic"))
        #expect(summary.contains("Compile"))
        #expect(summary.contains(plan.target.head))
        #expect(summary.contains(plan.sources[0].snapshot.head))
        let tree = try #require(plan.preview.steps.last?.tree)
        #expect(summary.contains(tree))
        let checkout = try #require(checks.runs.first?.root.directory)
        #expect(!FileManager.default.fileExists(atPath: checkout.path))
        let retry = WorkspaceIntegrationChecks.Request(plan: plan, projectID: empty.projectID, commands: [test])
        let project = WorkspaceProject(id: request.projectID, directory: plan.target.root, name: "Repair")
        let draft = try checks.repairHandoff("Reviewed summary", for: request, in: project)
        #expect(draft.context == "Reviewed summary")
        #expect(draft.initialDraft == nil)
        #expect(throws: WorkspaceCommandsError.self) {
            try checks.repairHandoff(summary, for: retry, in: project)
        }
        var moved = project
        moved.directory = source.directory
        #expect(throws: WorkspaceCommandsError.self) {
            try checks.repairHandoff(summary, for: request, in: moved)
        }
        var edited = try #require(checks.reviewFailure(for: request))
        edited.summary = "Edited before the selection changed"
        checks.selectionChanged(to: retry)
        #expect(checks.phase == .stale)
        #expect(checks.failureSummary == nil)
        #expect(checks.reviewFailure(for: retry) == nil)
        #expect(throws: WorkspaceCommandsError.self) {
            try checks.repairHandoff(edited.summary, for: edited.request, in: project)
        }
        #expect(edited.summary == "Edited before the selection changed")
        #expect(!checks.allowsMerge(empty, hasTests: false))
        let attempt = try #require(checks.start(retry) {})
        await attempt.value
        #expect(checks.allowsMerge(retry, hasTests: true))
        #expect(checks.failureSummary == nil)
        #expect(throws: WorkspaceCommandsError.self) {
            try checks.repairHandoff(summary, for: request, in: project)
        }
    }

    @MainActor
    @Test(arguments: [false, true])
    func cancellingOrChangingTheSourceDuringChecksCannotPass(cancel: Bool) async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let source = try await task("feature", file: "a", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [source])
        let test = WorkspaceCommand(name: "Slow", text: """
            echo ready
            for attempt in {1..150}; do
                test -f finish && exit 0
                sleep 0.1
            done
            exit 1
            """, kind: .test)
        let request = WorkspaceIntegrationChecks.Request(plan: plan, projectID: UUID(), commands: [test])
        let checks = WorkspaceIntegrationChecks()
        let attempt = try #require(checks.start(request) {})
        defer { checks.cancel(immediately: true) }
        for _ in 0..<500 where checks.runs.first?.output.contains("ready") != true && checks.phase.active {
            try await Task.sleep(for: .milliseconds(20))
        }
        let run = try #require(checks.runs.first)
        try #require(run.output.contains("ready"))
        if cancel {
            checks.cancel()
        } else {
            let linked = Repository(folder: repo.folder, root: source.directory)
            try linked.git("commit", "--allow-empty", "-m", "changed after confirmation")
            try Data().write(to: run.root.directory.appendingPathComponent("finish"))
        }
        await attempt.value
        #expect(!checks.allowsMerge(request, hasTests: true))
        #expect(checks.phase == (cancel ? .stopped : .stale))
        #expect(!FileManager.default.fileExists(atPath: run.root.directory.path))
        #expect(try await WorkspaceReviewBase.head(in: repo.root) == plan.target.head)
    }
}
