import Foundation

/// Only structured reads require UTF-8. The checkout summary written by
/// worktree add may use an arbitrary i18n.logOutputEncoding.
enum WorkspaceGit {
    private static let runner = WorkspaceGitRunner(limit: 4, timeout: .seconds(10))

    /// Resolve the effective checkout even when the caller is inside a subdirectory.
    static func worktreePaths(in directory: URL) async throws -> (root: URL, git: URL, common: URL) {
        let result = try await read(
            in: directory, "rev-parse", "--is-inside-work-tree", "--show-toplevel",
            "--absolute-git-dir", "--path-format=absolute", "--git-common-dir"
        )
        let fields = result.components(separatedBy: "\n")
        guard fields.count == 4, fields.first == "true", fields.dropFirst().allSatisfy({ $0.hasPrefix("/") }) else {
            throw WorkspaceGitError.invalidWorktree
        }
        let paths = fields.dropFirst().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
        return (paths[0], paths[1], paths[2])
    }

    static func read(in directory: URL, _ arguments: String...) async throws -> String {
        let data = try await runner.read(command(in: directory, arguments))
        guard var text = String(data: data, encoding: .utf8) else {
            throw WorkspaceGitError.git("无法读取 Git 的输出。")
        }
        if text.last == "\n" { text.removeLast() }
        return text
    }

    static func write(in directory: URL, _ arguments: String...) async throws {
        try await runner.write(command(in: directory, arguments))
    }

    private static func command(in directory: URL, _ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path, "-c", "core.hooksPath=/dev/null",
                             "-c", "core.fsmonitor=false", "-c", "color.ui=false"] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "",
                               "GIT_NO_LAZY_FETCH": "1", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        return process
    }
}

/// Serialize launch and cancellation, but let independent queries run concurrently.
/// Claim a slot before opening pipes so stalled volumes cannot exhaust file descriptors.
actor WorkspaceGitRunner {
    private var slots: Int
    private var waiting: [(process: Process, ready: CheckedContinuation<Void, Error>)] = []
    private let timeout: Duration

    init(limit: Int, timeout: Duration) {
        slots = limit
        self.timeout = timeout
    }

    func read(_ process: Process) async throws -> Data {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if slots > 0 {
                slots -= 1
            } else {
                try await withCheckedThrowingContinuation { waiting.append((process, $0)) }
            }
            defer {
                if waiting.isEmpty { slots += 1 } else { waiting.removeFirst().ready.resume() }
            }
            try Task.checkCancellation()
            return try await run(process, output: Pipe())
        } onCancel: {
            Task { await self.cancel(process) }
        }
    }

    // Worktree creation can leave partial state. Let Git finish even if the UI goes away.
    func write(_ process: Process) async throws {
        _ = try await run(process, output: nil)
    }

    private func cancel(_ process: Process) {
        if let index = waiting.firstIndex(where: { $0.process === process }) {
            waiting.remove(at: index).ready.resume(throwing: CancellationError())
        } else {
            _ = stop(process)
        }
    }

    private func stop(_ process: Process) -> Bool {
        guard process.isRunning else { return false }
        process.terminate()
        // Keep the slot until the termination handler confirms the child exited.
        Task { [weak process] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let process, process.isRunning, process.processIdentifier > 0 else { return }
            kill(process.processIdentifier, SIGKILL)
        }
        return true
    }

    private func run(_ process: Process, output: Pipe?) async throws -> Data {
        process.standardOutput = output ?? FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        // A full pipe blocks Git. Drain both concurrently, retaining only
        // the tail of diagnostics regardless of the amount of progress text.
        async let response = Self.drain(output)
        async let messages = Self.drain(errors, limit: 4096)
        let timer = output.map { _ in
            Task {
                do { try await Task.sleep(for: timeout) } catch { return false }
                return stop(process)
            }
        }
        defer { timer?.cancel() }
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in completion.resume() }
            do {
                if output != nil { try Task.checkCancellation() }
                try process.run()
            } catch {
                // No child was started to close the write ends of the pipes.
                output?.fileHandleForWriting.closeFile()
                errors.fileHandleForWriting.closeFile()
                completion.resume(throwing: error)
            }
        }
        timer?.cancel()
        let (data, diagnostics) = await (response, messages)
        if let timer {
            try Task.checkCancellation()
            if await timer.value { throw WorkspaceGitError.git("读取 Git 信息超时。") }
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let message = String(data: diagnostics, encoding: .utf8) ?? String(data: diagnostics, encoding: .isoLatin1)
            guard let text = message?.trimmingCharacters(in: .newlines), !text.isEmpty else {
                throw WorkspaceGitError.git("退出码 \(process.terminationStatus)。")
            }
            throw WorkspaceGitError.git(String(text.suffix(320)))
        }
        return data
    }

    private static func drain(_ pipe: Pipe?, limit: Int? = nil) async -> Data {
        guard let pipe else { return Data() }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var data = Data()
                while true {
                    let chunk = pipe.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    data.append(chunk)
                    if let limit, data.count > limit { data = data.suffix(limit) }
                }
                continuation.resume(returning: data)
            }
        }
    }
}
