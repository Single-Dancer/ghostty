import AppKit

@MainActor
final class WorkspaceRestore: ObservableObject {
    static let shared: WorkspaceRestore? = {
        // Hosted tests and UI fixtures use disposable preferences. They must
        // never open or invalidate the user's Application Support database.
        guard NSClassFromString("XCTestCase") == nil, UserDefaults.ghosttySuite == nil else { return nil }
        // Even "never" needs the store to revoke earlier automatic opens.
        return WorkspaceRestore()
    }()
    static var enabled: Bool { shared != nil }
    static let referenceKey = "workspaceGroup"
    let writer = WorkspaceRestoreWriter()
    private(set) var snapshot = WorkspaceRestoreStore.Snapshot()
    private var ready = false
    private var pendingInvalidation = false
    @Published private(set) var saving = false
    private(set) var frozen = false
    private var opening = false
    private var prepared = [UUID: WorkspaceWindowGroup]()
    private var launched = false
    @Published private(set) var unopened = [UUID]() {
        didSet {
            guard !unopened.isEmpty || recoverySummary?.kinds.contains(.unopenedGroups) == true else { return }
            var summary = recoverySummary ?? RecoverySummary()
            summary.unopenedCount = unopened.count
            if unopened.isEmpty {
                summary.kinds.remove(.unopenedGroups)
            } else {
                summary.kinds.insert(.unopenedGroups)
            }
            recoverySummary = summary.isEmpty ? nil : summary
        }
    }

    struct RecoverySummary: Equatable {
        enum Kind: String, Equatable, Hashable {
            case quarantinedCorruptStore
            case incompatibleFutureVersion
            case fallbackStructureOnly
            case isolatedCrashLoopGroup
            case unopenedGroups
            case unavailablePanes
        }
        var kinds: Set<Kind> = []
        var unopenedCount: Int = 0
        var unavailableCount: Int = 0
        var isReadOnlyFutureVersion: Bool { kinds.contains(.incompatibleFutureVersion) }
        var isEmpty: Bool { kinds.isEmpty && unopenedCount == 0 && unavailableCount == 0 }
    }

    @Published private(set) var recoverySummary: RecoverySummary?
    private var incompatibleStore = false

    func dismissRecoverySummary() {
        recoverySummary = nil
    }

    private func recordRecovery(_ kind: RecoverySummary.Kind) {
        var summary = recoverySummary ?? RecoverySummary()
        summary.kinds.insert(kind)
        if kind == .unavailablePanes { summary.unavailableCount += 1 }
        recoverySummary = summary
    }

    func recordUnavailablePane() {
        recordRecovery(.unavailablePanes)
    }

    // Removing a project must not strand its parked sessions. They stay
    // dormant until the user explicitly takes the group back as Ungrouped.
    private var missingProjects: Set<UUID> {
        let catalog = WorkspaceCatalog.shared
        guard saving, catalog.storageError == nil else { return [] }
        return snapshot.manifest.parked.subtracting(catalog.projects.map(\.id))
    }

    func refreshUnopened() {
        guard launched, saving else { return }
        let missing = missingProjects
        let parked = snapshot.manifest.parkedPositions
        let visible = Set(snapshot.manifest.visible.map(\.id)).subtracting(managed)
        unopened = snapshot.manifest.groups.compactMap { group in
            if visible.contains(group.id) { return group.id }
            guard !missing.isEmpty else { return nil }
            return group.tabs.contains { tab in
                tab.state.surfaceTree.contains {
                    parked.contains($0.id) && $0.workspaceSession?.projectID.map(missing.contains) == true
                }
            } ? group.id : nil
        }
    }

    func retrieveAllUnopened(app: Ghostty.App) {
        for id in unopened { retrieve(id, app: app) }
        for project in missingProjects { recoverParked(project, app: app, structureOnly: true) }
        refreshUnopened()
    }

    func resolveUnconfirmed(binding: UUID) throws {
        try writer.sync { try $0.clearUnconfirmed(binding: binding) }
        snapshot.unconfirmed.remove(binding)
    }

    private(set) var systemFinished = false

    @objc private func finishedRestoring() {
        systemFinished = true
        if NSApp.isActive, let delegate = NSApp.delegate as? AppDelegate { delegate.finishWorkspaceLaunch() }
    }
    private var scheduled: DispatchWorkItem?
    struct SaveSchedule {
        private var firstChange: TimeInterval?
        private var immediatePending = false

        mutating func delay(at now: TimeInterval, immediate: Bool) -> TimeInterval? {
            guard !immediatePending else { return nil }
            let first = firstChange ?? now
            firstChange = first
            immediatePending = immediate
            return immediate ? 0 : min(0.35, max(0, first + 1.5 - now))
        }
    }

    private var schedule = SaveSchedule()
    private var managed = Set<UUID>()
    func manages(_ group: UUID) -> Bool {
        managed.contains(group) || prepared[group] != nil || reserved.contains(group)
    }

    private var reserved = Set<UUID>()
    private var warning = false
    private var waitingForWindow = false
    private let suppressed: Bool

    init(suppressed: Bool? = nil) {
        let defaults = UserDefaults.standard
        self.suppressed = suppressed ?? (defaults.bool(forKey: "ApplePersistenceIgnoreState") ||
            defaults.bool(forKey: "NSIgnorePersistentState") || NSEvent.modifierFlags.contains(.shift))
    }

    func reserveLegacyWorkspace(_ ids: Set<UUID>) -> Bool {
        guard saving, !suppressed, !launched else { return false }
        return snapshot.reserveLegacyWorkspace(ids)
    }

    func prepare(_ app: Ghostty.App) {
        NotificationCenter.default.addObserver(self, selector: #selector(finishedRestoring),
                                               name: NSApplication.didFinishRestoringWindowsNotification, object: nil)
        openStore(app.config.windowSaveState)
    }

    private func openStore(_ policy: String) {
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let directory = support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.mitchellh.ghostty")
                .appendingPathComponent("WorkspaceRestore")
            try openStore(directory: directory, policy: policy)
        } catch {
            reportFailure()
        }
    }

    func openStore(directory: URL, policy: String) throws {
        do {
            snapshot = try writer.open(directory)
            ready = true
            if snapshot.quarantinedCorruptStore { recordRecovery(.quarantinedCorruptStore) }
            if snapshot.structureOnly { recordRecovery(.fallbackStructureOnly) }
            configure(policy)
        } catch WorkspaceRestoreError.incompatible {
            incompatibleStore = true
            ready = false
            saving = false
            recordRecovery(.incompatibleFutureVersion)
        }
    }

    func configure(_ policy: String) {
        guard ready else { return }
        if policy == "never" {
            saving = false
            for owner in TerminalController.all {
                for pane in owner.surfaceTree { pane.stopObservingRestoreDirectory() }
            }
            cancelScheduledSave()
            unopened = []
            snapshot.manifest.invalidateAutomaticOpening()
            pendingInvalidation = true
        }
        guard flushInvalidation() else {
            reportFailure()
            return
        }
        if policy != "never", !saving {
            saving = true
            changed(immediate: true)
        }
    }

    private func flushInvalidation() -> Bool {
        guard pendingInvalidation else { return true }
        do {
            try writer.commit(snapshot.manifest)
            pendingInvalidation = false
            stopWaitingForWindow()
            return true
        } catch {
            return false
        }
    }

    @objc private func retryWarning() {
        guard waitingForWindow else { return }
        stopWaitingForWindow()
        reportFailure()
    }

    private func stopWaitingForWindow() {
        guard waitingForWindow else { return }
        waitingForWindow = false
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didEndSheetNotification, object: nil)
    }

    func reportFailure() {
        guard !warning, !incompatibleStore else { return }
        warning = true
        AppDelegate.logger.error("Workspace restoration storage or ownership unavailable")
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.frozen else { return }
            guard let window = NSApp.keyWindow, window.attachedSheet == nil else {
                self.warning = false
                guard !self.waitingForWindow else { return }
                self.waitingForWindow = true
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(self.retryWarning), name: name, object: nil)
                }
                return
            }
            self.stopWaitingForWindow()
            let alert = NSAlert()
            alert.messageText = localized("Workspace changes could not be saved.")
            alert.addButton(withTitle: localized("Retry"))
            alert.addButton(withTitle: localized("Cancel"))
            alert.beginSheetModal(for: window) { response in
                self.warning = false
                guard response == .alertFirstButtonReturn, let delegate = NSApp.delegate as? AppDelegate else { return }
                let policy = delegate.ghostty.config.windowSaveState
                if !self.ready { self.openStore(policy) } else if !self.saving { self.configure(policy) }
                self.changed(immediate: true)
            }
        }
    }

    func changed(immediate: Bool = false) {
        guard saving, !frozen, launched, !opening else { return }
        guard let delay = schedule.delay(at: ProcessInfo.processInfo.systemUptime, immediate: immediate) else { return }
        scheduled?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.capture() }
        scheduled = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelScheduledSave() {
        scheduled?.cancel()
        scheduled = nil
        schedule = SaveSchedule()
    }

    @discardableResult
    func quit(confirmDiscard: (() -> Bool)? = nil) -> Bool {
        guard !frozen else { return true }
        // Termination must not hide a failed final commit behind the frozen
        // flag. A cancelled quit leaves capture enabled for the next edit.
        if saving {
            Ghostty.SurfaceView.prepareRestoreDirectoriesForQuit(WorkspaceProjectTransition.owners.flatMap {
                Array($0.surfaceTree)
            })
        }
        let saved = saving ? capture(flush: true, reportErrors: false, terminating: true) : flushInvalidation()
        if !saved {
            guard let confirmDiscard, confirmDiscard() else { return false }
        }
        frozen = true
        return true
    }

    @discardableResult
    func capture(flush: Bool = false, reportErrors: Bool = true, terminating: Bool = false) -> Bool {
        cancelScheduledSave()
        guard saving, !frozen, launched || terminating, !opening else { return false }
        // Background file opens need not activate the app. Preserve groups
        // still waiting for AppKit instead of saving their unjoined tabs.
        let active = TerminalController.all.filter {
            !$0.restoreClosed && $0.isWindowLoaded && prepared[$0.restoreGroupID] == nil &&
                ($0.sidebar.mode == .workspace || managed.contains($0.restoreGroupID))
        }
        var groups = [WorkspaceManifest.Group]()
        var seen = Set<UUID>()
        var front: UUID?
        for owner in active where !seen.contains(owner.restoreTabID) {
            guard let window = owner.window else { continue }
            let members = window.tabbedWindows ?? [window]
            let controllers = members.compactMap { $0.windowController as? TerminalController }
            guard controllers.count == members.count else { return false }
            let tabs = controllers.filter { !$0.restoreClosed }
            guard !tabs.isEmpty, tabs.allSatisfy({ !$0.surfaceTree.isEmpty && $0.sidebar.mode == owner.sidebar.mode }) else { return false }
            let selected = tabs.first { $0.window === window.tabGroup?.selectedWindow } ?? owner
            let groupID = groups.contains(where: { $0.id == owner.restoreGroupID }) ? UUID() : owner.restoreGroupID
            managed.insert(groupID)
            for tab in tabs {
                seen.insert(tab.restoreTabID)
                tab.restoreGroupID = groupID
                tab.syncRestoration()
            }
            let captured = WorkspaceManifest.Group.capture(tabs, selected: selected, window: selected.window ?? window)
            if selected.window?.isKeyWindow == true { front = groupID }
            groups.append(captured)
        }
        // A missing system callback is not a close. Keep groups that were
        // never handed out by this launch, including isolated failed groups.
        if groups.isEmpty && managed.isEmpty { return true }
        snapshot.manifest.merge(groups, managed: managed)
        snapshot.manifest.front = front ?? groups.first?.id
        snapshot.manifest.eligible = true
        if flush {
            do {
                try writer.commit(snapshot.manifest)
                snapshot.structureOnly = false
                stopWaitingForWindow()
                return true
            } catch {
                if reportErrors { reportFailure() }
                return false
            }
        }
        writer.save(snapshot.manifest, flush: false, success: { [weak self] in
            self?.snapshot.structureOnly = false
            self?.stopWaitingForWindow()
        }, failure: { [weak self] in self?.reportFailure() })
        return true
    }

    // The new membership must be durable before any running terminal can
    // be removed. Never acknowledge a failed park by closing its windows.
    func changeMembership(_ operation: (inout WorkspaceManifest) throws -> WorkspaceProjectTransition) throws {
        guard capture(flush: snapshot.structureOnly), !snapshot.structureOnly else { throw WorkspaceRestoreError.unavailable }
        opening = true
        defer { opening = false }
        var next = snapshot.manifest
        let transition = try operation(&next)
        do {
            try writer.commit(next)
        } catch {
            transition.cancel()
            throw error
        }
        objectWillChange.send()
        snapshot.manifest = next
        managed.formUnion(transition.groups)
        transition.apply()
        refreshUnopened()
        DispatchQueue.main.async { [weak self] in
            self?.changed(immediate: true)
            self?.activateSelection()
        }
    }

    func restore(reference state: NSCoder, app: Ghostty.App) throws -> NSWindow? {
        // Validate the whole reference, then take selection and membership
        // from the latest manifest. An older tab may no longer exist.
        guard state.decodeInteger(forKey: "workspaceFormat") == 1,
              state.decodeObject(of: NSString.self, forKey: "workspaceMode") as? String == TerminalSidebarMode.workspace.rawValue,
              state.containsValue(forKey: "workspaceGeneration"),
              (0...snapshot.generation).contains(state.decodeInt64(forKey: "workspaceGeneration")),
              let tab = state.decodeObject(of: NSString.self, forKey: "workspaceTab") as? String,
              UUID(uuidString: tab) != nil,
              let raw = state.decodeObject(of: NSString.self, forKey: Self.referenceKey) as? String,
              let group = UUID(uuidString: raw) else { return nil }
        return try restore(group, app: app)
    }

    func restore(_ id: UUID, app: Ghostty.App) throws -> NSWindow? {
        guard saving, !suppressed, snapshot.manifest.eligible else { return nil }
        if let result = prepared[id] { return result.wasClosed ? nil : result.active }
        if let existing = TerminalController.all.first(where: { !$0.restoreClosed && $0.restoreGroupID == id }) {
            return existing.window?.tabGroup?.selectedWindow ?? existing.window
        }
        guard !launched, let group = snapshot.manifest.visible.first(where: { $0.id == id }),
              reserved.insert(id).inserted else { return nil }
        let attempts = try writer.sync { try $0.beginRestore(id) }
        guard attempts <= 2 else {
            recordRecovery(.isolatedCrashLoopGroup)
            return nil
        }
        opening = true
        defer { opening = false }
        let primaryID = snapshot.manifest.front ?? snapshot.manifest.visible.first?.id
        let result = try group.open(app, structureOnly: attempts > 1 || snapshot.structureOnly,
                                    deferInitialContent: snapshot.manifest.visible.count > 1 && id != primaryID)
        do {
            try writer.sync { try $0.pauseRestore(id) }
        } catch {
            result.windows.forEach { $0.close() }
            throw error
        }
        prepared[id] = result
        return result.active
    }

    var hasPendingPresentation: Bool {
        !launched && saving && !suppressed && snapshot.manifest.eligible && !snapshot.manifest.visible.isEmpty
    }

    func finishLaunch(_ app: Ghostty.App) {
        guard !launched else { return }
        guard saving, !suppressed, snapshot.manifest.eligible else {
            launched = true
            if !ready { reportFailure() }
            return
        }
        let previous = NSApp.keyWindow
        var preferred: NSWindow?
        var closedDuringLaunch = false
        let primaryID = snapshot.manifest.front ?? snapshot.manifest.visible.first?.id
        for group in snapshot.manifest.visible {
            do {
                if app.config.windowSaveState == "always", prepared[group.id] == nil {
                    _ = try restore(group.id, app: app)
                }
                guard let result = prepared.removeValue(forKey: group.id) else { continue }
                // AppKit may close the window it received before its siblings
                // have been joined. A missing callback would keep the group.
                if result.wasClosed {
                    for window in result.windows where window !== result.active { window.close() }
                    managed.insert(group.id)
                    closedDuringLaunch = true
                    try writer.sync { try $0.finishRestore(group.id) }
                    continue
                }
                do {
                    _ = try writer.sync { try $0.beginRestore(group.id) }
                    try result.present(mountContent: group.id == primaryID)
                } catch {
                    result.windows.forEach { $0.close() }
                    throw error
                }
                managed.insert(group.id)
                if preferred == nil || snapshot.manifest.front == group.id { preferred = result.active }
                try writer.sync { try $0.finishRestore(group.id) }
            } catch {
                AppDelegate.logger.error("Workspace group could not be restored")
            }
        }
        if NSApp.isActive { (previous ?? preferred)?.makeKeyAndOrderFront(nil) }
        // A mounted, focused pane can start verification immediately.
        // restoreFocus and windowDidBecomeKey handle later attachment.
        launched = true
        refreshUnopened()
        if closedDuringLaunch { changed(immediate: true) }
        activateSelection()
    }

    func retrieve(_ id: UUID, app: Ghostty.App) {
        guard saving, !frozen, !opening, unopened.contains(id), !managed.contains(id),
              let group = snapshot.manifest.visible.first(where: { $0.id == id }) else { return }
        opening = true
        defer { opening = false }
        do {
            let result = try group.open(app, structureOnly: true)
            do {
                try result.present()
                try writer.sync { try $0.finishRestore(id) }
            } catch {
                result.windows.forEach { $0.close() }
                throw error
            }
            managed.insert(id)
            unopened.removeAll { $0 == id }
            result.active.makeKeyAndOrderFront(nil)
        } catch {
            reportFailure()
        }
    }

    func activateSelection() {
        guard launched, !opening, !frozen, saving, let owner = NSApp.keyWindow?.windowController as? TerminalController,
              owner.sidebar.mode == .workspace, owner.sidebar.canvas == nil,
              let surface = owner.focusedSurface, !surface.restoreStructureOnly, surface.pendingWorkspaceLaunch?.restoration?.kind == .shell,
              owner.window?.firstResponder === surface else { return }
        surface.activateRestoredShell()
    }
}
