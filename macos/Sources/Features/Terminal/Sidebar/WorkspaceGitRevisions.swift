import Foundation

/// Commit IDs compare the exact endpoints. A branch asks what HEAD introduced
/// since the two histories diverged, even if the target moved independently.
enum GitRevisionComparison: Equatable, Sendable {
    case commit(String)
    case range(from: String, to: String)
    case branch(String)
    case upstream(String)

    static func isCommitID(_ input: String) -> Bool {
        (4...64).contains(input.utf8.count) && input.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
}

/// Keep full immutable IDs for progress, labels and all subsequent blob reads.
struct GitRevisionReview: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case commit(subject: String, merge: Bool)
        case range
        case branch(name: String, target: String, ahead: Int, behind: Int)
    }

    let base: String?
    let tip: String
    let kind: Kind

    var oldLabel: String { base.map { String($0.prefix(8)) } ?? localized("Empty") }
    var newLabel: String { String(tip.prefix(8)) }
}

struct WorkspaceGitRevisions {
    let root: URL

    func snapshot(_ comparison: GitRevisionComparison) async throws -> GitChangeSnapshot {
        let pair: GitRevisionReview
        switch comparison {
        case .commit(let id):
            pair = try await commit(id)
        case .range(let from, let to):
            async let base = resolve(from)
            async let tip = resolve(to)
            pair = try await GitRevisionReview(base: base, tip: tip, kind: .range)
        case .branch(let name):
            pair = try await branch(name, ref: "refs/heads/\(name)")
        case .upstream(let name):
            pair = try await branch(name, ref: "refs/remotes/\(name)")
        }
        let endpoints = pair.base.map { [$0, pair.tip] } ?? ["--root", pair.tip]
        let output = try await WorkspaceGit.preview(
            in: root, WorkspaceGit.previewCheckout + [
                "diff-tree", "-r", "--raw", "-z", "--no-commit-id", "--no-abbrev", "--find-renames",
                "--no-ext-diff", "--no-textconv", "--ignore-submodules=none",
            ] + endpoints + ["--"], maxBytes: 4 * 1_024 * 1_024
        )
        return try GitChangeSnapshot(root: root, branch: pair.newLabel, head: pair.tip, upstream: nil,
                                     files: Self.files(output), revisions: pair)
    }

    private func commit(_ input: String) async throws -> GitRevisionReview {
        let tip = try await resolve(input)
        // Raw pretty-printing keeps the original parent headers even at a
        // shallow boundary, while Git transcodes the declared message encoding.
        let raw = try await WorkspaceGit.preview(
            in: root, WorkspaceGit.previewCheckout + [
                "-c", "log.showSignature=false", "log", "-1", "--no-patch", "--no-notes", "--no-decorate",
                "--no-abbrev-commit", "--pretty=raw", "--encoding=UTF-8", tip, "--",
            ], maxBytes: 2 * 1_024 * 1_024
        )
        guard let text = String(bytes: raw, encoding: .utf8) else { throw Self.invalid }
        let lines = text.components(separatedBy: "\n")
        guard lines.first == "commit \(tip)", lines.dropFirst().first?.hasPrefix("tree ") == true,
              let divider = lines.firstIndex(of: "") else { throw Self.invalid }
        let parents = lines[..<divider].dropFirst(2).prefix { $0.hasPrefix("parent ") }
        let base = parents.first.map { String($0.dropFirst("parent ".count)) }
        if let base, !Self.isFullID(base) { throw Self.invalid }
        // Git indents each message line in the raw format by four spaces.
        let firstLine = lines.dropFirst(divider + 1).first { !$0.isEmpty } ?? ""
        let subject = String(firstLine.dropFirst(4).prefix(512))
        return .init(base: base, tip: tip, kind: .commit(subject: subject, merge: parents.count > 1))
    }

    private func branch(_ name: String, ref: String) async throws -> GitRevisionReview {
        async let targetQuery = line(["show-ref", "--verify", "--hash", ref])
        async let headQuery = line(["rev-parse", "--verify", "HEAD^{commit}"])
        let (target, tip) = try await (targetQuery, headQuery)
        guard Self.isFullID(target), Self.isFullID(tip) else { throw Self.invalid }
        let range = "\(tip)...\(target)"
        // A symmetric range expands to both tips and all excluded merge bases.
        // Do not silently pick one in a criss-cross history.
        let revisions = try await line(["rev-parse", "--revs-only", range]).split(separator: "\n")
        guard revisions.count == 3, revisions[2].first == "^" else {
            throw WorkspaceGitError.gitMessage("These branches have no unique common ancestor.")
        }
        let base = String(revisions[2].dropFirst())
        guard Self.isFullID(base) else { throw Self.invalid }
        let counts = try await line(["rev-list", "--left-right", "--count", range, "--"]).split(separator: "\t")
        guard counts.count == 2, let ahead = Int(counts[0]), let behind = Int(counts[1]) else { throw Self.invalid }
        return .init(base: base, tip: tip, kind: .branch(name: name, target: target, ahead: ahead, behind: behind))
    }

    private func resolve(_ input: String) async throws -> String {
        let invalid = WorkspaceGitError.gitMessage("Enter a valid, unambiguous commit ID.")
        guard GitRevisionComparison.isCommitID(input) else { throw invalid }
        let id = try await line(["rev-parse", "--verify", "--end-of-options", "\(input)^{commit}"])
        guard Self.isFullID(id), id.hasPrefix(input.lowercased()) else { throw invalid }
        return id
    }

    private func line(_ arguments: [String]) async throws -> String {
        let data = try await WorkspaceGit.preview(in: root, WorkspaceGit.previewCheckout + arguments, maxBytes: 8192)
        guard data.last == 10, let text = String(data: data.dropLast(), encoding: .utf8) else { throw Self.invalid }
        return text
    }

    private static var invalid: WorkspaceGitError { .gitMessage("Cannot read Git output.") }

    private static func isFullID(_ id: String) -> Bool {
        [40, 64].contains(id.utf8.count) && GitRevisionComparison.isCommitID(id)
    }

    // A raw -z record has a metadata field followed by one or two path fields.
    // Never split paths on whitespace, quotes or the rename display arrow.
    private static func files(_ output: Data) throws -> [GitChangeFile] {
        guard !output.isEmpty else { return [] }
        guard output.last == 0 else { throw invalid }
        var fields = output.dropLast().split(separator: 0, maxSplits: 60_000, omittingEmptySubsequences: false).makeIterator()
        func next() throws -> String {
            guard let field = fields.next(), !field.isEmpty, let text = WorkspaceGitChanges.text(field) else {
                throw invalid
            }
            return text
        }
        var result = [GitChangeFile]()
        while let header = fields.next() {
            try Task.checkCancellation()
            guard result.count < 20_000 else { throw WorkspaceGitError.gitMessage("Too many files for a full preview.") }
            guard let metadata = String(bytes: header, encoding: .utf8) else { throw invalid }
            let values = metadata.split(separator: " ").map(String.init)
            guard values.count == 5, values[0].hasPrefix(":"), Self.isFullID(values[2]), Self.isFullID(values[3]),
                  let code = values[4].first, "ADMTRC".contains(code) else { throw invalid }
            let previous = (code == "R" || code == "C") ? try next() : nil
            let path = try next()
            result.append(.init(group: .committed, path: path, oldPath: previous, status: String(code),
                                oldBlob: code == "A" ? nil : values[2], newBlob: code == "D" ? nil : values[3],
                                oldMode: code == "A" ? nil : String(values[0].dropFirst()), newMode: code == "D" ? nil : values[1]))
        }
        return result
    }
}
