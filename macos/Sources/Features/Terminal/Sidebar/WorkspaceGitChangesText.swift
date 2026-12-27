import CoreFoundation
import Foundation

extension WorkspaceGitChanges {
    /// The index is already in Git's canonical encoding. Apply the built-in
    /// conversions only to the bytes obtained from the checked worktree handle.
    static func normalized(
        _ bytes: Data, comparedTo original: Data, path: String, in snapshot: GitChangeSnapshot
    ) async throws -> Data {
        let names = ["text", "crlf", "eol", "working-tree-encoding", "ident"]
        let data = try await WorkspaceGit.preview(
            in: snapshot.root, checkout + ["check-attr", "-z"] + names + ["--", path],
            maxBytes: 32 * 1_024, overrides: snapshot.settings
        )
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count == names.count * 3 + 1 else {
            throw WorkspaceGitError.gitMessage("Cannot parse Git file attributes.")
        }
        var attributes: [String: String] = [:]
        for (index, name) in names.enumerated() {
            guard fields[index * 3 + 1].elementsEqual(name.utf8),
                  let value = String(data: fields[index * 3 + 2], encoding: .utf8) else {
                throw WorkspaceGitError.gitMessage("Cannot parse Git file attributes.")
            }
            if value != "unspecified" { attributes[name] = value }
        }
        let content = try recoded(bytes, from: attributes["working-tree-encoding"])
        let lines = normalizedLineEndings(content, comparedTo: original, attributes: attributes, in: snapshot)
        return attributes["ident"] == "set" ? collapsedIdentifiers(lines) : lines
    }

    private static func normalizedLineEndings(
        _ content: Data, comparedTo original: Data, attributes: [String: String], in snapshot: GitChangeSnapshot
    ) -> Data {
        guard content.contains(13) else { return content }
        let text = attributes["text"] ?? attributes["crlf"]
        if text == "unset" { return content }
        let forced = text == "set" || text == "input" || (text != "auto" && ["lf", "crlf"].contains(attributes["eol"]))
        if !forced {
            let autoCRLF = snapshot.settings.first { $0.0 == "core.autocrlf" }?.1.lowercased()
            guard text == "auto" || autoCRLF == "true" || autoCRLF == "input",
                  original.range(of: Data([13, 10])) == nil, !isBinaryForAutoCRLF(content) else {
                return content
            }
        }
        // Remove exactly the CR in a CRLF pair, retaining lone CR and absent final LF.
        var result = Data()
        result.reserveCapacity(content.count)
        for byte in content {
            if byte == 10, result.last == 13 { result.removeLast() }
            result.append(byte)
        }
        return result
    }

    // Git stops at the first dollar or LF. Work on bytes so an unfinished
    // marker and all unrelated bytes survive unchanged, including a UTF-8 BOM.
    private static func collapsedIdentifiers(_ data: Data) -> Data {
        let prefix = Data("$Id:".utf8)
        var result = Data()
        var cursor = data.startIndex
        var copyFrom = cursor
        while let match = data.range(of: prefix, in: cursor..<data.endIndex) {
            guard let end = data[match.upperBound...].firstIndex(where: { $0 == 10 || $0 == 36 }) else { break }
            cursor = end + 1
            guard data[end] == 36 else { continue }
            result.append(data[copyFrom..<match.lowerBound])
            result.append(contentsOf: "$Id$".utf8)
            copyFrom = cursor
        }
        if copyFrom == data.startIndex { return data }
        result.append(data[copyFrom...])
        return result
    }

    private static func recoded(_ data: Data, from encoding: String?) throws -> Data {
        guard let encoding, encoding != "unset", !data.isEmpty else { return data }
        // Core Foundation loses the byte order of UTF16LE and doesn't recognize
        // UTF32LE. The BOM-aware decoder instead takes its order from the marker.
        let name: String
        switch encoding.uppercased() {
        case "UTF16LE", "UTF16BE", "UTF32LE", "UTF32BE": name = "UTF-" + encoding.dropFirst(3)
        case "UTF-16LE-BOM", "UTF-16BE-BOM": name = "UTF-16"
        default: name = encoding
        }
        let charset = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard charset != kCFStringEncodingInvalidId else {
            throw WorkspaceGitError.gitMessage("Unknown worktree encoding \(encoding).")
        }
        let source = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(charset))
        // Foundation silently drops partial code units at the end of a buffer.
        let width: Int
        switch source {
        case .utf8: return data
        case .utf16, .utf16LittleEndian, .utf16BigEndian: width = 2
        case .utf32, .utf32LittleEndian, .utf32BigEndian: width = 4
        default: width = 1
        }
        guard data.count.isMultiple(of: width), let value = String(data: data, encoding: source) else {
            throw WorkspaceGitError.gitMessage("Cannot read the file using worktree encoding \(encoding).")
        }
        guard value.utf8.count <= 8 * 1_024 * 1_024 else {
            throw WorkspaceGitError.gitMessage("The converted file exceeds the 8 MiB preview limit.")
        }
        return Data(value.utf8)
    }

    // Git's automatic conversion leaves binary data and bare CRs intact.
    private static func isBinaryForAutoCRLF(_ data: Data) -> Bool {
        var printable = 0
        var nonprintable = 0
        var carriageReturn = false
        for byte in data {
            if byte == 0 || (carriageReturn && byte != 10) { return true }
            carriageReturn = byte == 13
            switch byte {
            case 10, 13: break
            case 8, 9, 12, 27: printable += 1
            case 0..<32, 127: nonprintable += 1
            default: printable += 1
            }
        }
        if data.last == 26 { nonprintable -= 1 }
        return carriageReturn || nonprintable > printable / 128
    }
}
