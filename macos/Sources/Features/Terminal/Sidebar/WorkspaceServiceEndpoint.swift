import Foundation

enum WorkspaceServiceProtocol: String, Codable, CaseIterable {
    case tcp, http, https
}

enum WorkspaceServiceBind: String, Codable, CaseIterable {
    case loopback = "127.0.0.1"
    case ipv6 = "::1"
    case anyIPv4 = "0.0.0.0"
    case anyIPv6 = "::"
}

/// Keep the address family of a wildcard. A loopback listener on one
/// interface does not reserve a different interface on the same port.
struct WorkspaceServiceEndpoint: Hashable, Sendable {
    let host: String
    let port: Int
    // An IPv6 wildcard is dual-stack only when the kernel reports both flags.
    // An expected address or lsof's "*" alone cannot establish IPv4 coverage.
    var dualStack = false

    var ipv6: Bool { host.contains(":") }
    var wildcard: Bool { host == "::" || host == "0.0.0.0" }
    var address: String { ipv6 ? "[\(host)]:\(port)" : "\(host):\(port)" }

    func conflicts(with other: Self) -> Bool {
        guard port == other.port else { return false }
        if ipv6 != other.ipv6 { return dualStack || other.dualStack }
        return wildcard || other.wildcard || host == other.host
    }

    func covers(_ expected: Self) -> Bool {
        port == expected.port && (host == expected.host || (wildcard && (ipv6 == expected.ipv6 || dualStack)))
    }

    func webURL(for command: WorkspaceCommand) -> URL? {
        guard let kind = command.serviceProtocol, kind != .tcp,
              let expected = command.expectedEndpoint, covers(expected) else { return nil }
        let local = wildcard ? (expected.ipv6 ? "[::1]:\(port)" : "127.0.0.1:\(port)") : address
        guard let http = WorkspaceSmartLink.parseLocalWeb(local) else { return nil }
        if kind == .http { return http }
        var parts = URLComponents(url: http, resolvingAgainstBaseURL: false)
        parts?.scheme = "https"
        return parts?.url
    }
}

extension WorkspaceCommand {
    var expectedEndpoint: WorkspaceServiceEndpoint? {
        guard kind == .start, let expectedPort else { return nil }
        return .init(host: (serviceBind ?? .loopback).rawValue, port: expectedPort)
    }

    func matches(_ other: Self) -> Bool {
        self == other && text.utf8.elementsEqual(other.text.utf8)
    }
}

enum WorkspaceServiceError: LocalizedError {
    case invalidPort
    case observation, occupied(Int), identity, notReady, stopped, invalidDependencies, unverified, privateOutput

    var errorDescription: String? {
        switch self {
        case .invalidPort: return localized("Enter a port from 1 to 65535, or leave it empty.")
        case .observation: return localized("Could not read TCP listeners. Check permissions and refresh.")
        case .occupied(let port): return localized("Port \(String(port)) is in use")
        case .identity: return localized("The service or terminal changed. Refresh and select it again.")
        case .notReady: return localized("The service did not become ready in time.")
        case .stopped: return localized("The service exited before it was ready.")
        case .invalidDependencies: return localized("Check for missing, duplicate or circular service dependencies.")
        case .unverified: return localized("Cannot verify the managed process. No signal was sent.")
        case .privateOutput: return localized("Terminal output is hidden.")
        }
    }
}
