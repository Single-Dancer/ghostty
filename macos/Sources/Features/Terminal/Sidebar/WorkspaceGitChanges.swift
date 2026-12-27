import Foundation

enum GitChangeGroup: String, CaseIterable, Sendable {
    case unstaged, staged, untracked, conflict, committed

    var title: String {
        switch self {
        case .unstaged: return localized("Unstaged")
        case .staged: return localized("Staged")
        case .untracked: return localized("Untracked")
        case .conflict: return localized("Conflicts")
        case .committed: return localized("Changed Files")
        }
    }
}

struct GitChangeFile: Identifiable, Hashable, Sendable {
    let group: GitChangeGroup
    let path: String
    let oldPath: String?
    let status: String
    var id: String {
        // Both an index and a commit may contain byte-distinct paths that
        // Swift would otherwise compare equal by Unicode normalization.
        "\(group.rawValue)/\(Data(path.utf8).base64EncodedString())"
    }

    // Preserve the object IDs from status even if HEAD or the index subsequently moves.
    var oldBlob: String?
    var newBlob: String?
    var oldMode: String?
    var newMode: String?
    var readsWorkingFile = false
}

struct GitChangeSnapshot: Sendable {
    let root: URL
    let branch: String
    let head: String
    let upstream: String?
    let files: [GitChangeFile]
    var settings: [(String, String)] = []
    var revisions: GitRevisionReview?

    func containsCommittedFile(_ file: GitChangeFile) -> Bool {
        file.group == .committed && files.contains { $0.path.utf8.elementsEqual(file.path.utf8) && $0 == file }
    }
}

enum GitChangeReadError: LocalizedError {
    case indexChanged

    var errorDescription: String? { localized("The index or worktree changed. Refresh and try again.") }
}

enum GitChangeContent: Sendable {
    case text(old: String, new: String)
    case image(old: Data?, new: Data?)
    case binary(oldSize: Int, newSize: Int)
    case large(oldSize: Int, newSize: Int)
}

enum WorkspaceGitChanges {
    static let checkout = WorkspaceGit.previewCheckout

    static func snapshot(
        in directory: URL, environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> GitChangeSnapshot {
        let root = try await root(in: directory)
        let settings = try await WorkspaceGit.previewSettings(in: root, environment: environment)
        return try await status(in: root, settings: settings)
    }

    static func root(in directory: URL) async throws -> URL {
        guard directory.isFileURL,
              try directory.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw WorkspaceGitError.gitMessage("Only local worktrees can be previewed.")
        }
        // Read this field alone so even a newline inside the root is unambiguous.
        let path = try await WorkspaceGit.preview(in: directory, ["rev-parse", "--show-toplevel"], maxBytes: 8192)
        guard path.last == UInt8(ascii: "\n"),
              let name = String(data: path.dropLast(), encoding: .utf8), name.hasPrefix("/") else {
            throw WorkspaceGitError.invalidWorktree
        }
        let root = URL(fileURLWithPath: name, isDirectory: true).resolvingSymlinksInPath()
        guard directory.resolvingSymlinksInPath().pathComponents.starts(with: root.pathComponents) else {
            throw WorkspaceGitError.invalidWorktree
        }
        return root
    }

    // A staged comparison has two immutable objects. A live worktree comparison
    // must still have the same index side, including stage 2 for a conflict.
    static func validateIndex(of file: GitChangeFile, in snapshot: GitChangeSnapshot) async throws {
        guard file.group != .staged, file.group != .committed else { return }
        let current = try await status(in: snapshot.root, settings: snapshot.settings, path: file.path)
        guard let entry = current.files.first(where: { $0.id == file.id }),
              entry.oldBlob == file.oldBlob, entry.oldMode == file.oldMode, entry.newMode == file.newMode,
              entry.status == file.status else {
            throw GitChangeReadError.indexChanged
        }
    }

    static func status(
        in root: URL, settings: [(String, String)], path: String? = nil, index: URL? = nil
    ) async throws -> GitChangeSnapshot {
        let overrides = try await settings + disabledFilters(in: root)
        let paths = path.map { ["--", $0] } ?? []
        let data = try await WorkspaceGit.preview(
            in: root, checkout + ["--literal-pathspecs", "-c", "status.submoduleSummary=false",
                                  "-c", "status.verbose=false", "status", "--porcelain=v2", "-z", "--branch",
                                  "--no-ahead-behind", "--untracked-files=all", "--ignore-submodules=dirty",
                                  path == nil ? "--renames" : "--no-renames"] + paths,
            maxBytes: 4 * 1_024 * 1_024, overrides: overrides, index: index
        )
        var snapshot = try parse(data, in: root)
        snapshot.settings = settings
        return snapshot
    }

    // Even porcelain status may invoke clean/process filters for a same-size edit.
    // Read only key names, including conditional includes and worktree-local config.
    static func disabledFilters(in root: URL) async throws -> [(String, String)] {
        let data = try await WorkspaceGit.preview(
            in: root, checkout + ["config", "--includes", "--null", "--name-only", "--list"], maxBytes: 128 * 1_024
        )
        guard let names = String(data: data, encoding: .utf8) else { throw invalidOutput }
        return names.split(separator: "\0").compactMap { key in
            guard key.utf8.starts(with: "filter.".utf8) else { return nil }
            if key.hasSuffix(".required") { return (String(key), "false") }
            guard key.hasSuffix(".clean") || key.hasSuffix(".process") || key.hasSuffix(".smudge") else { return nil }
            return (String(key), "")
        }
    }

    private static var invalidOutput: WorkspaceGitError { .gitMessage("Cannot parse Git status or filenames.") }

    private static func parse(_ data: Data, in root: URL) throws -> GitChangeSnapshot {
        guard let text = String(data: data, encoding: .utf8) else { throw invalidOutput }
        let records = text.split(separator: "\0", maxSplits: 20_000)
        guard records.count <= 20_000 else { throw WorkspaceGitError.gitMessage("Too many files for a full preview.") }
        var entries = records.makeIterator()
        var files: [GitChangeFile] = []
        var head = ""
        var branch = ""
        var upstream: String?
        while let record = entries.next() {
            try Task.checkCancellation()
            if record.hasPrefix("# branch.head ") {
                branch = String(record.dropFirst("# branch.head ".count))
            } else if record.hasPrefix("# branch.upstream ") {
                upstream = String(record.dropFirst("# branch.upstream ".count))
            } else if record.hasPrefix("# branch.oid ") {
                head = String(record.dropFirst("# branch.oid ".count))
            } else if record.first == "?" {
                // The record is already valid UTF-8. A leading U+FEFF belongs to the path.
                guard let path = String(record.utf8.dropFirst(2)) else { throw invalidOutput }
                files.append(.init(group: .untracked, path: path, oldPath: nil, status: "?", readsWorkingFile: true))
            } else if record.first != "#" {
                let original = record.first == "2" ? entries.next() : nil
                try append(record, original: original.map(String.init), to: &files)
            }
        }
        guard !branch.isEmpty, !head.isEmpty else { throw invalidOutput }
        if branch == "(detached)" { branch = "HEAD · \(head.prefix(7))" }
        return GitChangeSnapshot(root: root, branch: branch, head: head, upstream: upstream, files: files)
    }

    private static func append(_ record: Substring, original: String?, to files: inout [GitChangeFile]) throws {
        // Porcelain v2 has 8 fields before an ordinary path, 9 for a move and
        // 10 for conflicts. Split only the ASCII metadata, never the path itself.
        let count: Int
        switch record.first {
        case "1": count = 8
        case "2" where original != nil: count = 9
        case "u": count = 10
        default: throw invalidOutput
        }
        let fields = record.utf8.split(separator: UInt8(ascii: " "), maxSplits: count, omittingEmptySubsequences: false)
            .compactMap { String($0) }
        guard fields.count == count + 1, fields[1].count == 2 else { throw invalidOutput }
        let path = fields[count]
        func blob(_ hash: String) -> String? { hash.allSatisfy { $0 == "0" } ? nil : hash }
        func mode(_ value: String) -> String? { value == "000000" ? nil : value }
        if record.first == "u" {
            // Stage 2 is ours. A delete/modify conflict can have no stage 2 at all.
            files.append(.init(group: .conflict, path: path, oldPath: nil, status: "U",
                               oldBlob: blob(fields[8]), oldMode: mode(fields[4]), newMode: mode(fields[6]),
                               readsWorkingFile: fields[6] != "000000"))
            return
        }
        let index = blob(fields[7])
        let staged = String(fields[1].prefix(1))
        let unstaged = String(fields[1].suffix(1))
        if staged != "." {
            files.append(.init(group: .staged, path: path, oldPath: staged == "R" || staged == "C" ? original : nil,
                               status: staged, oldBlob: blob(fields[6]), newBlob: index,
                               oldMode: mode(fields[3]), newMode: mode(fields[4])))
        }
        if unstaged != "." {
            files.append(.init(group: .unstaged, path: path, oldPath: unstaged == "R" || unstaged == "C" ? original : nil,
                               status: unstaged, oldBlob: index, oldMode: mode(fields[4]), newMode: mode(fields[5]),
                               readsWorkingFile: fields[5] != "000000"))
        }
    }
}
