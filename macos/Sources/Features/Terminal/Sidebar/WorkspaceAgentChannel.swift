import Foundation
import os

/// One local socket per PTY. Only the same executable in the owning terminal's
/// foreground process tree can submit a message. No metadata is broadcast.
final class WorkspaceAgentChannel {
    enum Message: Codable, Equatable {
        case event(WorkspaceAgentEvent)
        case usage(WorkspaceUsageSample)
        case exit(UInt8)
    }

    let token = UUID()
    private let endpoint: WorkspaceLocalSocket
    private static let limit = 8_192

    init(receive: @escaping @MainActor (Message, Set<pid_t>) -> Bool) throws {
        endpoint = try WorkspaceLocalSocket(path: Self.path(for: token)) { client, pid in
            guard let message = Self.readMessage(client) else {
                close(client)
                return
            }

            // Hook subprocesses can have their own process group. Keep their
            // foreground ancestors until the main thread verifies PTY ownership.
            let groups = WorkspaceLocalSocket.processGroups(of: pid)
            DispatchQueue.main.async {
                defer { close(client) }
                guard receive(message, groups) else { return }
                // Keep the helper alive until the event is committed. In
                // particular, Stop must not race native PTY teardown.
                var ack: UInt8 = 1
                _ = Darwin.send(client, &ack, 1, 0)
            }
        }
    }

    static func deliver(_ message: Message, to token: UUID) -> Bool {
        guard let data = try? JSONEncoder().encode(message), data.count <= limit,
              let socket = WorkspaceLocalSocket.connect(to: path(for: token)) else { return false }
        defer { close(socket) }
        let written = data.withUnsafeBytes { Darwin.send(socket, $0.baseAddress, $0.count, 0) }
        guard written == data.count, shutdown(socket, SHUT_WR) == 0 else { return false }
        var ack: UInt8 = 0
        return recv(socket, &ack, 1, 0) == 1 && ack == 1
    }

    private static func readMessage(_ client: Int32) -> Message? {
        var bytes = [UInt8](repeating: 0, count: limit + 1)
        let count = recv(client, &bytes, limit + 1, MSG_WAITALL)
        guard count > 0, count <= limit else { return nil }
        return try? JSONDecoder().decode(Message.self, from: Data(bytes.prefix(count)))
    }

    private static func path(for token: UUID) -> String {
        // A fixed short prefix works across CLI-specific TMPDIRs and fits sun_path.
        "/tmp/ghostty-\(token.uuidString).sock"
    }
}

/// Event and batch endpoints share peer validation, never a message decoder or a listener.
final class WorkspaceLocalSocket {
    private let listener: DispatchSourceRead
    private let path: String
    // Quitting the app does not necessarily deallocate open terminal tabs.
    // Only unlink sockets created by this process, never scan the temp folder.
    private static let paths: OSAllocatedUnfairLock<Set<String>> = {
        let paths = OSAllocatedUnfairLock(initialState: Set<String>())
        let owner = getpid()
        atexit_b {
            // A PTY child whose exec failed inherits our exit handlers.
            guard getpid() == owner else { return }
            paths.withLock { active in
                for path in active { unlink(path) }
            }
        }
        return paths
    }()

    init(path: String, receive: @escaping (Int32, pid_t) -> Void) throws {
        self.path = path
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        let socket = try Self.makeSocket()
        guard Self.withAddress(path, { bind(socket, $0, $1) }) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(socket)
            throw error
        }
        guard chmod(path, 0o600) == 0, listen(socket, 16) == 0,
              fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(socket)
            unlink(path)
            throw error
        }

        let queue = DispatchQueue(label: "Ghostty.WorkspaceAgentChannel", qos: .userInitiated)
        listener = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        _ = Self.paths.withLock { $0.insert(path) }
        listener.setCancelHandler { close(socket) }
        listener.setEventHandler {
            let client = accept(socket, nil, nil)
            guard client >= 0 else { return }
            guard Self.configure(client), let pid = Self.peer(client) else {
                close(client)
                return
            }
            receive(client, pid)
        }
        listener.resume()
    }

    deinit {
        _ = Self.paths.withLock { $0.remove(path) }
        unlink(path)
        listener.cancel()
    }

    static func connect(to path: String) -> Int32? {
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path),
              let socket = try? makeSocket() else { return nil }
        guard configure(socket),
              withAddress(path, { Darwin.connect(socket, $0, $1) }) == 0,
              peer(socket) != nil else {
            close(socket)
            return nil
        }
        return socket
    }

    static func peer(_ socket: Int32) -> pid_t? {
        var user: uid_t = 0
        var group: gid_t = 0
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout.size(ofValue: pid))
        guard getpeereid(socket, &user, &group) == 0, user == geteuid(),
              getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0,
              let executable = executablePath(getpid()), executablePath(pid) == executable else { return nil }
        return pid
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func processGroups(of peer: pid_t) -> Set<pid_t> {
        var pid = peer
        var groups = Set<pid_t>()
        // login(1) runs with a different effective uid. Its full BSD info
        // is restricted, but the short record exposes the parent and group.
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        for _ in 0..<64 {
            var info = proc_bsdshortinfo()
            guard pid > 1, proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { break }
            groups.insert(pid_t(bitPattern: info.pbsi_pgid))
            pid = pid_t(bitPattern: info.pbsi_ppid)
            if pid == getpid() { return groups }
        }
        return []
    }

    private static func withAddress(
        _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let length = socklen_t(address.sun_len)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }

    private static func makeSocket() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(descriptor)
            throw error
        }
        return descriptor
    }

    private static func configure(_ socket: Int32) -> Bool {
        var ignore: Int32 = 1
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        let size = socklen_t(MemoryLayout.size(ofValue: timeout))
        // Darwin accepts inherit O_NONBLOCK from the listener. Read with
        // the timeout below, even if the peer hasn't started writing yet.
        return fcntl(socket, F_SETFL, 0) == 0 &&
            fcntl(socket, F_SETFD, FD_CLOEXEC) == 0 &&
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &ignore, socklen_t(MemoryLayout.size(ofValue: ignore))) == 0 &&
            setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0 &&
            setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0
    }
}
