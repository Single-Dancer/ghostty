import Foundation

/// Only the redacted destinations belong in the confirmation or diagnostics.
struct GitPushTarget: Sendable {
    fileprivate let branch: GitLocalBranch
    fileprivate let addresses: Data
    let destinations: [String]

    var confirmationMessage: String {
        let destination = "\(branch.remote)/\(branch.remoteRef.dropFirst("refs/heads/".count))"
        let head = String(branch.commit.prefix(8))
        return localized("Push \(branch.id) at \(head) to \(destination)?") + "\n\n" + destinations.joined(separator: "\n")
    }

    fileprivate func matches(_ other: Self) -> Bool {
        // Swift String equality treats different Unicode encodings of a ref as equal.
        addresses == other.addresses && branch.commit == other.branch.commit &&
            branch.id.utf8.elementsEqual(other.branch.id.utf8) &&
            branch.remote.utf8.elementsEqual(other.branch.remote.utf8) &&
            branch.remoteRef.utf8.elementsEqual(other.branch.remoteRef.utf8) &&
            branch.upstream.utf8.elementsEqual(other.branch.upstream.utf8)
    }

    fileprivate func overrides() throws -> [(String, String)] {
        let key = "remote.\(branch.remote).pushurl"
        // Reset the multi-valued list before binding it. Appending would also
        // push to any URLs added since the user reviewed the destinations.
        var bindings = [(key, "")]
        for bytes in addresses.split(separator: 10) {
            guard let url = String(data: bytes, encoding: .utf8) else { throw Self.unverified }
            // Git rewrites a URL once. An exact, per-command alias prevents
            // insteadOf rules from rewriting an already resolved URL again.
            let alias = "ghostty-push-\(UUID().uuidString)"
            bindings.append((key, alias))
            bindings.append(("url.\(url).insteadOf", alias))
        }
        return bindings
    }

    fileprivate static var unverified: WorkspaceGitError {
        .gitMessage("Cannot verify the push destinations. Check the remote configuration and try again.")
    }

    fileprivate static func redact(_ bytes: Data) throws -> String {
        guard let address = String(data: bytes, encoding: .utf8), !address.isEmpty,
              address.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil else { throw unverified }
        if address.contains("://") {
            guard var url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
                  ["https", "ssh", "file"].contains(scheme),
                  scheme == "file" || url.host?.isEmpty == false else { throw unverified }
            url.password = nil
            url.user = nil
            url.query = nil
            url.fragment = nil
            guard let display = url.string else { throw unverified }
            return display
        }
        // Git also accepts scp-style user@host:path and local file paths.
        let endpoint = address.prefix { $0 != "?" && $0 != "#" }
        let server = endpoint.prefix { $0 != "/" }
        guard server.contains(":") else { return address }
        let start = server.lastIndex(of: "@").map { server.index(after: $0) } ?? server.startIndex
        let display = endpoint[start...]
        guard let colon = display.firstIndex(of: ":"), colon != display.startIndex,
              !display[colon...].hasPrefix("::") || display.hasPrefix("[") else { throw unverified }
        return String(display)
    }
}

extension WorkspaceGitOperations {
    func pushTarget() async throws -> GitPushTarget {
        try await resolvePushTarget(validate())
    }

    func push(_ target: GitPushTarget, current: GitChangeSnapshot) async throws {
        guard try await target.matches(resolvePushTarget(current)) else {
            throw WorkspaceGitError.gitMessage("The push destination changed. Review the destinations and confirm again.")
        }
        let branch = target.branch
        let overrides = try target.overrides()
        // Check Git's actual interpretation, including URL rewrites and whether
        // this Git version supports resetting a multi-valued pushurl.
        guard try await pushAddresses(branch.remote, overrides: overrides) == target.addresses else {
            throw GitPushTarget.unverified
        }
        do {
            try await write(["push", "--no-follow-tags", "--recurse-submodules=no", "--",
                             branch.remote, "\(branch.commit):\(branch.remoteRef)"], overrides: overrides)
        } catch WorkspaceGitError.git {
            // Transport and hook diagnostics can contain credentials.
            throw WorkspaceGitError.gitMessage("Push failed. Check the remote branch and credentials in the terminal before retrying.")
        }
    }

    private func resolvePushTarget(_ current: GitChangeSnapshot) async throws -> GitPushTarget {
        let branch = try await upstreamBranch(current)
        guard branch.remote.rangeOfCharacter(from: .controlCharacters) == nil,
              !branch.remote.contains("@"), !branch.remote.contains(":") else { throw GitPushTarget.unverified }
        try await verifyAddressRecords(branch.remote)
        let addresses = try await pushAddresses(branch.remote)
        let lines = addresses.dropLast().split(separator: 10, omittingEmptySubsequences: false)
        guard addresses.last == 10, !lines.isEmpty else { throw GitPushTarget.unverified }
        return try GitPushTarget(branch: branch, addresses: addresses, destinations: lines.map(GitPushTarget.redact))
    }

    // get-url uses newlines and pushInsteadOf can select a subset of the URLs.
    // Validate the underlying records in Git's unambiguous NUL format first.
    private func verifyAddressRecords(_ remote: String) async throws {
        let config = try await pushConfig([
            "config", "--null", "--get-regexp", #"^(remote\..*\.(url|pushurl)|url\..*\.(push)?insteadof)$"#,
        ])
        let url = Data("remote.\(remote).url".utf8)
        let pushURL = Data("remote.\(remote).pushurl".utf8)
        var configured = false
        for entry in config.split(separator: 0) {
            let fields = entry.split(separator: 10, maxSplits: 1, omittingEmptySubsequences: false)
            let isRemote = fields[0] == url || fields[0] == pushURL
            guard isRemote || fields[0].starts(with: "url.".utf8) else { continue }
            guard fields.count == 2, !fields[1].contains(10) else { throw GitPushTarget.unverified }
            if isRemote { configured = true }
        }
        guard configured else { throw GitPushTarget.unverified }
    }

    private func pushAddresses(_ remote: String, overrides: [(String, String)] = []) async throws -> Data {
        try await pushConfig(["remote", "get-url", "--push", "--all", "--", remote], overrides: overrides)
    }

    private func pushConfig(_ arguments: [String], overrides: [(String, String)] = []) async throws -> Data {
        // Unlike a files preview, this read must honor the same global URL
        // rewrites as the write. Keep credential-bearing values out of argv.
        let process = writeCommand(["--no-optional-locks"] + arguments, overrides: overrides)
        do {
            return try await Self.writer.read(process, maxBytes: 128 * 1_024)
        } catch WorkspaceGitError.git {
            throw GitPushTarget.unverified
        }
    }
}
