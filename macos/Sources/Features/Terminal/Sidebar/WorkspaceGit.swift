import Foundation

/// Only structured reads require UTF-8. The checkout summary written by
/// worktree add may use an arbitrary i18n.logOutputEncoding.
enum WorkspaceGit {
    private static let runner = WorkspaceGitRunner(limit: 4, timeout: .seconds(10))
    // Never discover an ancestor if this checkout disappears during preview.
    static let previewCheckout = ["--git-dir=.git", "--work-tree=."]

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
            throw WorkspaceGitError.gitMessage("Cannot read Git output.")
        }
        if text.last == "\n" { text.removeLast() }
        return text
    }

    /// A preview can contain arbitrary bytes. Do not refresh the index or honor
    /// replacement objects, and pass config keys separately from their values.
    static func preview(
        in directory: URL, _ arguments: [String], maxBytes: Int, overrides: [(String, String)] = []
    ) async throws -> Data {
        let process = command(in: directory, ["--no-optional-locks", "--no-replace-objects"] + arguments)
        var environment = process.environment ?? [:]
        // Even rev-parse needs HOME to expand a repository's ~/... config paths.
        environment["HOME"] = ProcessInfo.processInfo.environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_COUNT"] = String(overrides.count)
        for (index, pair) in overrides.enumerated() {
            environment["GIT_CONFIG_KEY_\(index)"] = pair.0
            environment["GIT_CONFIG_VALUE_\(index)"] = pair.1
        }
        process.environment = environment
        return try await runner.read(process, maxBytes: maxBytes)
    }

    /// Only the config reader sees global config. Resolve includes and tilde paths
    /// in Git, then pass the three declarative settings to isolated preview commands.
    static func previewSettings(in root: URL, environment: [String: String]) async throws -> [(String, String)] {
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        let configHome = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(home)/.config"
        @Sendable func setting(_ key: String, type: String, fallback: String) async throws -> (String, String) {
            let process = command(in: root, previewCheckout + [
                "config", "--includes", "--null", "--type=\(type)", "--default", fallback, "--get", key,
            ])
            process.environment?["HOME"] = home
            process.environment?["XDG_CONFIG_HOME"] = configHome
            process.environment?["GIT_CONFIG_NOSYSTEM"] = "1"
            process.environment?["GIT_CONFIG_GLOBAL"] = environment["GIT_CONFIG_GLOBAL"]
            let data = try await runner.read(process, maxBytes: 8192)
            guard data.last == 0, let value = String(data: data.dropLast(), encoding: .utf8) else {
                throw WorkspaceGitError.gitMessage("Cannot parse Git configuration.")
            }
            return (key, value)
        }
        async let excludes = setting("core.excludesFile", type: "path", fallback: "\(configHome)/git/ignore")
        async let attributes = setting("core.attributesFile", type: "path", fallback: "\(configHome)/git/attributes")
        async let autoCRLF = setting("core.autocrlf", type: "bool-or-str", fallback: "false")
        return try await [excludes, attributes, autoCRLF]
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

    func read(_ process: Process, maxBytes: Int? = nil) async throws -> Data {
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
            return try await run(process, output: Pipe(), maxBytes: maxBytes)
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

    private func run(_ process: Process, output: Pipe?, maxBytes: Int? = nil) async throws -> Data {
        process.standardOutput = output ?? FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        // A full pipe blocks Git. Drain both concurrently, retaining only
        // the tail of diagnostics regardless of the amount of progress text.
        async let response = Self.drain(output, maxBytes: maxBytes)
        async let messages = Self.drain(errors, tailBytes: 4096)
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
            if await timer.value { throw WorkspaceGitError.gitMessage("Timed out reading Git information.") }
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let message = String(data: diagnostics, encoding: .utf8) ?? String(data: diagnostics, encoding: .isoLatin1)
            guard let text = message?.trimmingCharacters(in: .newlines), !text.isEmpty else {
                throw WorkspaceGitError.gitMessage("Exit code \(process.terminationStatus).")
            }
            throw WorkspaceGitError.git(String(text.suffix(320)))
        }
        if let maxBytes, data.count > maxBytes {
            throw WorkspaceGitError.gitMessage("Output is too large for a full preview.")
        }
        return data
    }

    private static func drain(_ pipe: Pipe?, tailBytes: Int? = nil, maxBytes: Int? = nil) async -> Data {
        guard let pipe else { return Data() }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var data = Data()
                while true {
                    let chunk = pipe.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    // Keep the first overflowing chunk as a signal, then discard
                    // additional bytes while still draining the pipe to EOF.
                    if let maxBytes, data.count > maxBytes { continue }
                    data.append(chunk)
                    if let tailBytes, data.count > tailBytes { data = data.suffix(tailBytes) }
                }
                continuation.resume(returning: data)
            }
        }
    }
}
