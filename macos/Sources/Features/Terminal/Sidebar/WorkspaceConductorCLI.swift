import Foundation

/// The routing ID locates the supervising app. Only the app can prove PTY
/// ownership, and only an explicit grant creates this second endpoint.
enum WorkspaceConductorCLI {
    enum Request: Codable {
        case list
        case status(UUID)
        case watch
        case plan(Data)
    }

    static func path(_ route: UUID) -> String {
        "/tmp/ghostty-batch-\(route.uuidString).sock"
    }

    static func run(_ arguments: [String]) -> Never {
        let request: Request
        var watching = false
        switch Array(arguments.dropFirst(2)) {
        case ["list"]: request = .list
        case ["plan"]:
            guard let data = try? readPlan(),
                  (try? WorkspaceConductorPlan.parse(data)) != nil else { fail("Invalid workspace plan.") }
            request = .plan(data)
        case ["watch"]:
            request = .watch
            watching = true
        default:
            guard arguments.count == 4, arguments[2] == "status", let id = UUID(uuidString: arguments[3]) else {
                fail("Usage: +workspace-batch list | status <task-id> | watch | plan < plan.json")
            }
            request = .status(id)
        }
        guard let route = ProcessInfo.processInfo.environment[WorkspaceAgentHook.route].flatMap(UUID.init(uuidString:)),
              let socket = WorkspaceLocalSocket.connect(to: path(route)),
              var data = try? JSONEncoder().encode(request) else { fail() }
        data.append(10)
        guard data.withUnsafeBytes({ send(socket, $0.baseAddress, $0.count, 0) }) == data.count else { fail() }
        var timeout = timeval(tv_sec: watching ? 0 : 30, tv_usec: 0)
        guard setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { fail() }
        var bytes = [UInt8](repeating: 0, count: 8192)
        var buffer = Data()
        while true {
            let count = recv(socket, &bytes, bytes.count, 0)
            guard count > 0 else { fail() }
            buffer.append(contentsOf: bytes.prefix(count))
            guard buffer.count <= 131_072 else { fail() }
            while let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[...end])
                FileHandle.standardOutput.write(line)
                if !watching {
                    guard let result = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          result["error"] == nil else { exit(EXIT_FAILURE) }
                    exit(EXIT_SUCCESS)
                }
                buffer.removeSubrange(...end)
            }
        }
    }

    private static func readPlan() throws -> Data {
        var data = Data()
        while data.count <= 65_536, let piece = try FileHandle.standardInput.read(upToCount: 8192), !piece.isEmpty {
            data.append(piece)
        }
        return data
    }

    private static func fail(_ text: String = "Workspace batch unavailable.") -> Never {
        FileHandle.standardError.write(Data((text + "\n").utf8))
        exit(EXIT_FAILURE)
    }
}

final class WorkspaceConductorClient {
    private let socket: Int32
    private let process: WorkspaceProcessID

    init?(socket: Int32, pid: pid_t) {
        guard let process = WorkspaceProcessID.read(pid) else { close(socket); return nil }
        self.socket = socket
        self.process = process
    }

    private var disconnect: DispatchSourceRead?

    func watchDisconnect(_ handler: @escaping @MainActor () -> Void) {
        let monitor = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
        monitor.setEventHandler { MainActor.assumeIsolated { handler() } }
        monitor.setCancelHandler { [socket] in close(socket) }
        disconnect = monitor
        monitor.resume()
    }

    deinit {
        if let disconnect { disconnect.cancel() } else { close(socket) }
    }

    func belongs(to group: pid_t) -> Bool {
        WorkspaceProcessID.read(process.pid) == process &&
            WorkspaceLocalSocket.peer(socket) == process.pid &&
            WorkspaceLocalSocket.processGroups(of: process.pid).contains(group)
    }

    func read() -> WorkspaceConductorCLI.Request? {
        var bytes = [UInt8](repeating: 0, count: 8192)
        var data = Data()
        while data.count < 131_072 {
            let size = recv(socket, &bytes, bytes.count, 0)
            guard size > 0 else { return nil }
            data.append(contentsOf: bytes.prefix(size))
            if data.last == 10, data.count <= 131_072 {
                return try? JSONDecoder().decode(WorkspaceConductorCLI.Request.self, from: data)
            }
        }
        return nil
    }

    // Disconnect a slow consumer instead of blocking the main thread or
    // retaining a backlog of data after authorization is withdrawn.
    func send(_ report: WorkspaceConductorReport) -> Bool {
        guard var data = try? JSONEncoder().encode(report) else { return false }
        data.append(10)
        return data.withUnsafeBytes { Darwin.send(socket, $0.baseAddress, $0.count, MSG_DONTWAIT) == $0.count }
    }
}
