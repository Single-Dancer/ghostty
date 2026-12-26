import Foundation

/// Only structured reads require UTF-8. The checkout summary written by
/// worktree add may use an arbitrary i18n.logOutputEncoding.
enum WorkspaceGit {
    static func read(in directory: URL, _ arguments: String...) async throws -> String {
        let data = try await run(in: directory, arguments, output: Pipe())
        guard var text = String(data: data, encoding: .utf8) else {
            throw WorkspaceGitError.git("无法读取 Git 的输出。")
        }
        if text.last == "\n" { text.removeLast() }
        return text
    }

    static func write(in directory: URL, _ arguments: String...) async throws {
        _ = try await run(in: directory, arguments, output: nil)
    }

    private static func run(in directory: URL, _ arguments: [String], output: Pipe?) async throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path, "-c", "core.hooksPath=/dev/null",
                             "-c", "core.fsmonitor=false", "-c", "color.ui=false"] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "",
                               "GIT_NO_LAZY_FETCH": "1", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output ?? FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        // A full pipe blocks Git. Drain both concurrently, retaining only
        // the tail of diagnostics regardless of the amount of progress text.
        async let response = drain(output)
        async let messages = drain(errors, limit: 4096)
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in completion.resume() }
            do {
                try process.run()
            } catch {
                // No child was started to close the write ends of the pipes.
                output?.fileHandleForWriting.closeFile()
                errors.fileHandleForWriting.closeFile()
                completion.resume(throwing: error)
            }
        }
        let (data, diagnostics) = await (response, messages)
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
