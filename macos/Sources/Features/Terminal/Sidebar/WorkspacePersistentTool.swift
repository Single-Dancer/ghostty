import Foundation

struct WorkspacePersistentTool: Sendable {
    private static let runner = WorkspaceGitRunner(limit: 3, timeout: .seconds(4))
    let executable: URL
    private let environment: [String: String]

    init(environment: [String: String] = ProcessInfo.processInfo.environment, additionalPaths: [String] = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]) throws {
        let paths = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + additionalPaths
        guard let path = paths.filter({ $0.hasPrefix("/") }).map({ $0 + "/tmux" }).first(where: {
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0, isDirectory: &directory) && !directory.boolValue &&
                FileManager.default.isExecutableFile(atPath: $0)
        }) else { throw WorkspacePersistentError.missing }
        executable = URL(fileURLWithPath: path)
        // Do not hand a new server the app's environment or PTY capabilities.
        let allowed = ["HOME", "USER", "LOGNAME", "SHELL", "PATH", "TMPDIR", "TERMINFO", "ZDOTDIR"]
        var shell = environment.filter { allowed.contains($0.key) }
        shell["LANG"] = "en_US.UTF-8"
        shell["TERM"] = "xterm-256color"
        self.environment = shell
    }

    func run(_ arguments: [String], in directory: URL? = nil) async throws -> String {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory ?? FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice
        do {
            let data = try await Self.runner.read(process, maxBytes: 2048)
            guard let value = String(data: data, encoding: .utf8) else { throw WorkspacePersistentError.unavailable }
            return value.trimmingCharacters(in: .newlines)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WorkspacePersistentError.unavailable
        }
    }
}
