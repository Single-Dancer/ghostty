import Combine
import Foundation

struct WorkspaceProject: Identifiable, Codable, Equatable {
    let id: UUID
    var directory: URL
    var name: String
    var isCollapsed = false
}

/// Stored with the native surface, so moving a split or undoing a close keeps
/// its membership. A shell changing directories never reassigns a session.
struct WorkspaceSession: Codable, Equatable {
    var projectID: UUID?
    var order: Int?
    var lastFocused: Date?
}

/// Projects are shared between windows. Live terminals belong exclusively to
/// their native tab groups and are never retained in the catalog.
@MainActor
final class WorkspaceCatalog: ObservableObject {
    static let shared = WorkspaceCatalog(defaults: .standard)

    enum DirectoryError: LocalizedError {
        case unavailable, duplicate, storageUnavailable

        var errorDescription: String? {
            switch self {
            case .unavailable: return "无法访问项目目录，请检查磁盘连接和目录权限。"
            case .duplicate: return "该目录已属于另一个项目。"
            case .storageUnavailable: return "项目列表无法写入。"
            }
        }
    }

    private let defaults: UserDefaults
    private let key = "TerminalWorkspaceProjects"
    @Published private(set) var storageError: String?
    @Published private(set) var projects: [WorkspaceProject] = [] {
        didSet {
            guard storageError == nil else { return }
            do {
                defaults.set(try PropertyListEncoder().encode(projects), forKey: key)
            } catch {
                storageError = "无法保存项目列表。\(error.localizedDescription)"
            }
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let stored = defaults.object(forKey: key) else { return }
        guard let data = stored as? Data else {
            storageError = "项目列表格式无效，原数据已保留。"
            return
        }
        do {
            projects = try PropertyListDecoder().decode([WorkspaceProject].self, from: data)
        } catch {
            // Never replace an unreadable catalog with an empty list.
            storageError = "无法读取项目列表，原数据已保留。\(error.localizedDescription)"
        }
    }

    static func checkedDirectory(_ url: URL) throws -> URL {
        let directory = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        let files = FileManager.default
        guard url.isFileURL,
              files.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, files.isExecutableFile(atPath: directory.path) else {
            throw DirectoryError.unavailable
        }
        return directory
    }

    @discardableResult
    func add(_ url: URL) throws -> WorkspaceProject {
        guard storageError == nil else { throw DirectoryError.storageUnavailable }
        let directory = try Self.checkedDirectory(url)
        if let existing = projects.first(where: { $0.directory.path == directory.path }) {
            return existing
        }
        let project = WorkspaceProject(id: UUID(), directory: directory, name: directory.lastPathComponent)
        projects.append(project)
        return project
    }

    func relocate(_ id: UUID, to url: URL) throws {
        let directory = try Self.checkedDirectory(url)
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        guard !projects.contains(where: { $0.id != id && $0.directory.path == directory.path }) else {
            throw DirectoryError.duplicate
        }
        projects[index].directory = directory
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[index].name = trimmed
    }

    func setCollapsed(_ collapsed: Bool, for id: UUID) {
        guard let index = projects.firstIndex(where: { $0.id == id }),
              projects[index].isCollapsed != collapsed else { return }
        projects[index].isCollapsed = collapsed
    }

    func move(_ id: UUID, by offset: Int) {
        guard let index = projects.firstIndex(where: { $0.id == id }),
              projects.indices.contains(index + offset) else { return }
        projects.swapAt(index, index + offset)
    }

    func remove(_ id: UUID) {
        projects.removeAll { $0.id == id }
    }
}
