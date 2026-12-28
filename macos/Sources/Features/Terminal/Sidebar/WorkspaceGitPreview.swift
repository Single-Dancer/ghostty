import AppKit
import Combine
import CoreServices

/// One presentation belongs to a particular split and checkout. A shell's
/// subsequent cd or an unrelated tab becoming key must never retarget a review.
@MainActor
final class WorkspaceGitPreview: ObservableObject {
    enum Detail {
        case loading, diff(WorkspaceDiff), image(Data?, Data?), binary(Int, Int), large(Int, Int), indexChanged, failed(Error)
    }

    enum Focus { case files, search, code, commit }
    enum Section {
        case changes, history
        var title: String { self == .changes ? localized("Git Changes") : localized("Commit History") }
    }

    let source: UUID
    let directory: URL
    let navigation = WorkspaceDiffNavigation()
    let history = WorkspaceGitHistory()
    @Published private(set) var section: Section = .changes
    var showingHistory: Bool { section == .history && comparison == nil }
    var reviewOrigin: WorkspaceReviewTarget.Origin?
    @Published private(set) var reviewTarget: WorkspaceReviewTarget?
    @Published var notesSheet: NotesSheet?
    @Published var referenceSheet: GitReferenceSheet.Page?
    var openNotesAfterRefresh = false
    var openWorktreesAfterRefresh = false
    var returnToAgent = false
    @Published private(set) var snapshot: GitChangeSnapshot?
    @Published private(set) var isLinked = false
    @Published private(set) var loading = false
    @Published private var scanError: Error?
    @Published private(set) var stale = false
    @Published private(set) var watchFailed = false
    @Published private(set) var selected: GitChangeFile?
    @Published private(set) var detail: Detail = .loading
    private(set) var canApplyHunks = false
    @Published private(set) var revision = 0
    @Published var showDetail = false
    @Published var hideFiles = false
    @Published var focus: Focus = .files
    @Published var search: String? {
        didSet { navigation.find(search ?? "", direction: 0) }
    }
    // The field editor can write an empty value while being removed by Esc.
    // Only an explicit Find command can reopen the bar.
    var searchText: String {
        get { search ?? "" }
        set { if search != nil { search = newValue } }
    }
    var failure: String? {
        guard let scanError else { return nil }
        if case WorkspaceGitError.git(let message) = scanError,
           message.hasPrefix("fatal: not a git repository (or any ") {
            return localized("The current directory is not in a Git worktree.")
        }
        return scanError.localizedDescription
    }
    var canFind: Bool {
        guard !showingHistory, !loading, scanError == nil, case .diff(let diff) = detail else { return false }
        return diff.hunkCount > 0
    }
    var canCompare: Bool { text != nil }
    var byteOrderMarkChange: String? {
        guard let text else { return nil }
        let before = text.old.unicodeScalars.first == "\u{feff}"
        let after = text.new.unicodeScalars.first == "\u{feff}"
        guard before != after else { return nil }
        return after ? localized("Added UTF-8 BOM") : localized("Removed UTF-8 BOM")
    }
    @Published var filter = "" {
        didSet { applyFilter() }
    }
    @Published private(set) var groups: [GitChangeGroup: [GitChangeFile]] = [:]
    @Published var collapsed: Set<GitChangeGroup> = []
    @Published var ignoringWhitespace = false { didSet { compare() } }
    @Published var granularity = WorkspaceDiffGranularity.word { didSet { compare() } }

    static let order: [GitChangeGroup] = [.conflict, .unstaged, .staged, .untracked, .committed]
    @Published private(set) var comparison: GitRevisionComparison?
    @Published private var reviewed: [GitRevisionReview: Set<String>] = [:]
    @Published var commitMessage = ""
    @Published var operationError: Error?
    @Published var result: String.LocalizationValue?
    @Published var busy = false
    private(set) var stopped = false
    private(set) var identity: WorkspaceCheckoutIdentity?
    private var root: URL?
    private var scan: Task<Void, Never>?
    private var read: Task<Void, Never>?
    private var watch: WorkspaceGitPreviewWatch?
    private(set) var text: (old: String, new: String)?

    init(
        source: UUID, directory: URL, root: URL? = nil, comparison: GitRevisionComparison? = nil,
        identity: WorkspaceCheckoutIdentity? = nil
    ) {
        self.source = source
        self.directory = directory
        self.root = root
        self.comparison = comparison
        self.identity = identity
    }

    var reviewedFiles: Set<String> {
        guard let pair = snapshot?.revisions else { return [] }
        return reviewed[pair] ?? []
    }

    func toggleReviewed(_ file: GitChangeFile) {
        guard let snapshot, let pair = snapshot.revisions, !loading, failure == nil, !stopped,
              snapshot.containsCommittedFile(file) else { return }
        if reviewedFiles.contains(file.id) {
            reviewed[pair]?.remove(file.id)
        } else {
            reviewed[pair, default: []].insert(file.id)
        }
    }

    func showWorktree() {
        showComparison(nil)
    }

    func selectSection(_ section: Section) {
        guard section != self.section, let operations else { return }
        showFileList()
        self.section = section
        switch section {
        case .history:
            read?.cancel()
            history.load(operations, allBranches: history.allBranches)
        case .changes:
            history.stop()
            applyFilter(reload: true)
        }
    }

    func showComparison(_ comparison: GitRevisionComparison?) {
        guard !busy, !stopped else { return }
        // Never expose the previous mode's list as writable while reloading.
        snapshot = nil
        selected = nil
        text = nil
        detail = .loading
        canApplyHunks = false
        groups = [:]
        collapsed.removeAll()
        filter = ""
        result = nil
        showFileList()
        self.comparison = comparison
        refresh(restoringHistory: showingHistory)
    }

    func stop() {
        stopped = true
        scan?.cancel()
        read?.cancel()
        history.stop()
        watch = nil
    }

    func refresh() {
        refresh(restoringHistory: false)
    }

    private func refresh(restoringHistory: Bool) {
        guard !busy else { return }
        let flushed = watch?.flush() ?? 0
        stop()
        stopped = false
        loading = true
        reviewTarget = nil
        stale = false
        watchFailed = false
        if focus == .search { focus = .code }
        search = nil
        scanError = nil
        let location = identity == nil ? directory : root ?? directory
        scan = Task { [weak self, identity, comparison, reviewOrigin] in
            do {
                // The actual checkout paths are only known after status returns.
                let since = max(flushed, FSEventsGetCurrentEventId())
                let (snapshot, checked) = try await Self.inspect(location, expected: identity, comparison: comparison)
                if let reviewOrigin {
                    do {
                        let target = try await WorkspaceReviewTarget.capture(reviewOrigin, snapshot: snapshot, identity: checked)
                        guard !Task.isCancelled else { return }
                        self?.reviewTarget = target
                    } catch {
                        guard !Task.isCancelled else { return }
                        self?.operationError = error
                    }
                }
                guard !Task.isCancelled, let self else { return }
                if let root, snapshot.root.path != root.path { throw WorkspaceGitError.invalidWorktree }
                if self.identity == nil, comparison == nil, reviewOrigin?.base == nil,
                   snapshot.files.isEmpty, commitMessage.isEmpty {
                    section = .history
                }
                if restoringHistory, showingHistory {
                    // The detail view has no worktree watch. Recheck refs before
                    // enabling actions on any rows saved from the previous visit.
                    await history.restore(WorkspaceGitOperations(snapshot: snapshot, identity: checked))
                    guard !Task.isCancelled else { return }
                }
                root = snapshot.root
                self.identity = checked
                self.isLinked = checked.gitDirectory != checked.commonDirectory
                self.snapshot = snapshot
                loading = false
                if !showingHistory {
                    applyFilter(reload: true)
                } else if !restoringHistory, let operations {
                    history.load(operations, allBranches: history.allBranches)
                }
                if openNotesAfterRefresh, let reviewTarget {
                    openNotesAfterRefresh = false
                    notesSheet = .init(target: reviewTarget)
                } else if openWorktreesAfterRefresh, operations != nil {
                    openWorktreesAfterRefresh = false
                    referenceSheet = .worktrees
                }
                guard comparison == nil else { return }
                watch = WorkspaceGitPreviewWatch(root: snapshot.root, checkout: checked, since: since) { [weak self] in
                    self?.stale = true
                }
                watchFailed = watch == nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                loading = false
                scanError = error
            }
        }
    }

    private nonisolated static func inspect(
        _ location: URL, expected: WorkspaceCheckoutIdentity?, comparison: GitRevisionComparison?
    ) async throws -> (GitChangeSnapshot, WorkspaceCheckoutIdentity) {
        if let expected, try WorkspaceCheckoutIdentity(location) != expected {
            throw WorkspaceGitError.invalidWorktree
        }
        if let comparison {
            let root = try await WorkspaceGitChanges.root(in: location)
            let checkout = try WorkspaceCheckoutIdentity(root)
            if let expected, expected != checkout { throw WorkspaceGitError.invalidWorktree }
            let snapshot = try await WorkspaceGitRevisions(root: root).snapshot(comparison)
            guard try WorkspaceCheckoutIdentity(root) == checkout else { throw WorkspaceGitError.invalidWorktree }
            return (snapshot, checkout)
        }
        let snapshot = try await WorkspaceGitChanges.snapshot(in: location)
        let checkout = try WorkspaceCheckoutIdentity(snapshot.root)
        if let expected, expected != checkout { throw WorkspaceGitError.invalidWorktree }
        return (snapshot, checkout)
    }

    private func applyFilter(reload: Bool = false) {
        guard let snapshot else { return }
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? snapshot.files : snapshot.files.filter {
            $0.path.localizedStandardContains(query) || $0.oldPath?.localizedStandardContains(query) == true
        }
        groups = Dictionary(grouping: matches, by: \.group)
        if !query.isEmpty { collapsed.removeAll() }
        let kept = matches.first { $0.id == selected?.id }
        if !reload, kept != nil { return }
        // An untracked file may contain private material. Read its bytes only
        // after an explicit selection, never just because the list was opened.
        let moved = matches.first { $0.group != .untracked && $0.path == selected?.path }
        let next = kept ?? moved ?? Self.order.lazy.filter { $0 != .untracked }
            .compactMap { self.groups[$0]?.first }.first
        if let next {
            select(next)
        } else {
            read?.cancel()
            search = nil
            text = nil
            selected = nil
            canApplyHunks = false
            detail = .loading
            showDetail = false
            hideFiles = false
        }
    }

    func move(_ offset: Int) {
        let files = Self.order.filter { !collapsed.contains($0) }.flatMap { groups[$0] ?? [] }
        guard !files.isEmpty else { return }
        let current = files.firstIndex { $0.id == selected?.id } ?? (offset > 0 ? -1 : files.count)
        let index = min(files.count - 1, max(0, current + offset))
        if files[index].id != selected?.id { select(files[index]) }
    }

    func select(_ file: GitChangeFile, expanded: Bool = false) {
        guard let snapshot, let identity, !loading, scanError == nil, !stopped,
              (file.group == .committed) == (comparison != nil) else { return }
        if comparison != nil, !snapshot.containsCommittedFile(file) { return }
        read?.cancel()
        if focus == .search { focus = .code }
        search = nil
        selected = file
        text = nil
        canApplyHunks = false
        detail = .loading
        read = Task { [weak self] in
            do {
                let value = try await Self.load(file, snapshot: snapshot, identity: identity, expanded: expanded)
                guard !Task.isCancelled, let self else { return }
                switch value {
                case .text(let old, let new):
                    let allowed = try await file.canApplyHunks(in: snapshot)
                    guard !Task.isCancelled else { return }
                    canApplyHunks = allowed
                    text = (old, new)
                    compare()
                case .image(let old, let new): detail = .image(old, new)
                case .large(let old, let new): detail = .large(old, new)
                case .binary(let old, let new): detail = .binary(old, new)
                }
            } catch GitChangeReadError.indexChanged {
                guard !Task.isCancelled, let self else { return }
                stale = true
                detail = .indexChanged
            } catch {
                if !Task.isCancelled { self?.detail = .failed(error) }
            }
        }
    }

    private nonisolated static func load(
        _ file: GitChangeFile, snapshot: GitChangeSnapshot, identity: WorkspaceCheckoutIdentity, expanded: Bool
    ) async throws -> GitChangeContent {
        guard try WorkspaceCheckoutIdentity(snapshot.root) == identity else { throw WorkspaceGitError.invalidWorktree }
        let value = try await WorkspaceGitChanges.content(of: file, in: snapshot, expanded: expanded)
        // A save and git add can both finish before FSEvents delivers a notice.
        // Check after reading so an index update during the read is caught too.
        try await WorkspaceGitChanges.validateIndex(of: file, in: snapshot)
        guard try WorkspaceCheckoutIdentity(snapshot.root) == identity else { throw WorkspaceGitError.invalidWorktree }
        return value
    }

    private func compare() {
        guard let text else { return }
        read?.cancel()
        detail = .loading
        read = Task { [weak self, ignoringWhitespace, granularity] in
            do {
                let result = try await Self.diff(text, ignoringWhitespace: ignoringWhitespace, granularity: granularity)
                guard !Task.isCancelled, let self else { return }
                revision += 1
                detail = .diff(result)
            } catch {
                guard !Task.isCancelled else { return }
                self?.detail = .failed(error)
            }
            guard let self, !canFind, search != nil else { return }
            search = nil
            if focus == .search { focus = .code }
        }
    }

    private nonisolated static func diff(
        _ text: (old: String, new: String), ignoringWhitespace: Bool, granularity: WorkspaceDiffGranularity
    ) async throws -> WorkspaceDiff {
        try WorkspaceDiff.make(old: text.old, new: text.new, ignoringWhitespace: ignoringWhitespace, granularity: granularity)
    }
}
