import AppKit
import CryptoKit
import SQLite3
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceRestoreStoreTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func damage(_ sql: String) throws {
        var database: OpaquePointer?
        try #require(sqlite3_open(directory.appendingPathComponent("workspace.sqlite").path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func example(kind: String = "layout") throws -> WorkspaceManifest {
        let project = UUID()
        let evidence = kind == "shell" ? """
        "pwd":"/private/tmp","directory":{"path":"/private/tmp","identity":{"volume":"test","inode":1,"birthSeconds":1,"birthNanoseconds":0}},
        """ : ""
        func leaf(_ membership: String) -> String {
            """
            {"view":{\(evidence)"uuid":"\(UUID())","kind":"\(kind)","binding":"\(UUID())","workspaceSession":{\(membership)}}}
            """
        }
        let first = leaf("\"projectID\":\"\(project)\"")
        let data = Data("""
        {"sidebarMode":"workspace","surfaceTree":{"version":1,"root":{"split":{"ratio":0.4,
        "direction":{"horizontal":{}},"left":\(first),"right":\(leaf(""))}}}}
        """.utf8)
        var state = try JSONDecoder().decode(WorkspaceManifest.State.self, from: data)
        state.focusedSurface = state.surfaceTree.first?.id.uuidString
        let tab = WorkspaceManifest.Tab(id: UUID(), state: state)
        let group = WorkspaceManifest.Group(id: UUID(), tabs: [tab], selected: tab.id, frame: .zero,
                                            screen: .zero, canvas: nil, browsing: false)
        return WorkspaceManifest(groups: [group])
    }

    @Test func twoPanesCannotShareOneExecutionReceipt() throws {
        var manifest = try example(kind: "shell")
        let tree = manifest.groups[0].tabs[0].state.surfaceTree
        let binding = try #require(tree.first?.binding)
        manifest.groups[0].tabs[0].state.surfaceTree = tree.mappingLeaves {
            WorkspacePaneRecord(layoutOf: $0, binding: binding)
        }
        #expect(throws: WorkspaceRestoreError.invalid) { try manifest.ownership() }
    }

    @Test func repeatedCallbacksAndCrashIsolationAreScopedToOneGroup() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var manifest = try example()
        let other = try example().groups[0]
        manifest.groups.append(other)
        let isolated = manifest.groups[0].id
        do {
            let store = try WorkspaceRestoreStore(directory: directory)
            try store.commit(manifest, replacing: 0)
            _ = try store.beginRestore(isolated)
            _ = try store.beginRestore(isolated)
        }
        let restore = WorkspaceRestore(suppressed: false)
        try restore.openStore(directory: directory, policy: "default")
        #expect(try restore.restore(isolated, app: app) == nil)
        func callback(_ generation: Int64?, tab: String = UUID().uuidString) throws -> NSWindow? {
            let writer = NSKeyedArchiver(requiringSecureCoding: true)
            writer.encode(other.id.uuidString as NSString, forKey: WorkspaceRestore.referenceKey)
            writer.encode(tab as NSString, forKey: "workspaceTab")
            writer.encode(1, forKey: "workspaceFormat")
            writer.encode(TerminalSidebarMode.workspace.rawValue as NSString, forKey: "workspaceMode")
            if let generation { writer.encode(generation, forKey: "workspaceGeneration") }
            let reader = try NSKeyedUnarchiver(forReadingFrom: writer.encodedData)
            defer { reader.finishDecoding() }
            return try restore.restore(reference: reader, app: app)
        }
        #expect(try callback(nil) == nil)
        #expect(try callback(-1) == nil)
        #expect(try callback(2) == nil)
        #expect(try callback(1, tab: "invalid") == nil)
        // The old selected tab may have moved or closed since the system archive.
        let window = try #require(try callback(0))
        defer { window.close() }
        #expect(try callback(1) === window)
        restore.finishLaunch(app)
        #expect(try callback(0) === window)
        #expect(restore.unopened == [isolated])
        #expect(restore.recoverySummary?.kinds.contains(.isolatedCrashLoopGroup) == true)
        #expect(window.windowController is TerminalController)
    }

    @Test func closingTheWindowReturnedToAppKitBeforeLaunchCompletesIsFinal() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var manifest = try example()
        let front = manifest.groups[0].id
        var background = try example().groups[0]
        background.tabs.append(try example().groups[0].tabs[0])
        manifest.groups.append(background)
        manifest.front = front
        try WorkspaceRestoreStore(directory: directory).commit(manifest, replacing: 0)
        let restore = WorkspaceRestore(suppressed: false)
        try restore.openStore(directory: directory, policy: "default")
        let first = try #require(try restore.restore(background.id, app: app))
        let second = try #require(try restore.restore(front, app: app))
        defer { second.close() }
        #expect(try restore.restore(background.id, app: app) === first)
        first.close()
        #expect(try restore.restore(background.id, app: app) == nil)
        restore.finishLaunch(app)
        #expect(!first.isVisible)
        #expect(try restore.restore(background.id, app: app) == nil)
        #expect(try restore.restore(front, app: app) === second)
        #expect(restore.unopened.isEmpty)
        #expect(restore.capture(flush: true))
        #expect(!restore.snapshot.manifest.visible.contains { $0.id == background.id })
    }

    @Test func lightModeRetainsEveryUnstartedWorkspaceTab() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var manifest = try example()
        manifest.groups[0].tabs.append(try example(kind: "shell").groups[0].tabs[0])
        let original = manifest.groups[0]
        try WorkspaceRestoreStore(directory: directory).commit(manifest, replacing: 0)
        let restore = WorkspaceRestore(suppressed: false)
        try restore.openStore(directory: directory, policy: "default")
        let window = try #require(try restore.restore(original.id, app: app))
        restore.finishLaunch(app)
        let tabs = try #require(window.tabbedWindows)
        defer { tabs.forEach { $0.close() } }
        for tab in tabs {
            let owner = try #require(tab.windowController as? TerminalController)
            owner.sidebar.setMode(.light)
        }
        #expect(restore.capture(flush: true))
        let saved = try restore.writer.sync { try $0.read().manifest.groups.first { $0.id == original.id } }
        let group = try #require(saved)
        #expect(group.light == true)
        #expect(group.tabs.map(\.id) == original.tabs.map(\.id))
        let first = try #require(group.tabs[1].state.surfaceTree.first)
        #expect(first.kind == .shell)
        #expect(first.directory != nil)
        #expect(first.binding == original.tabs[1].state.surfaceTree.first?.binding)
    }

    @Test func quitBeforeActivationPreservesUnopenedGroupsAndExternalWindows() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let initial = try example()
        try WorkspaceRestoreStore(directory: directory).commit(initial, replacing: 0)
        let restore = WorkspaceRestore(suppressed: false)
        try restore.openStore(directory: directory, policy: "default")
        let external = try example().groups[0].open(app, structureOnly: false)
        defer { external.windows.forEach { $0.close() } }
        external.active.orderBack(nil)
        #expect(restore.quit { false })
        let groups = try restore.writer.sync { try $0.read().manifest.groups }
        #expect(groups.contains { $0.id == external.group.id })
        #expect(groups.contains { $0.id == initial.groups[0].id })
    }

    @Test func cancelledQuitAfterWriteFailureKeepsWorkspaceEditable() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let manifest = try example()
        let group = manifest.groups[0]
        try WorkspaceRestoreStore(directory: directory).commit(manifest, replacing: 0)
        let restore = WorkspaceRestore(suppressed: false)
        try restore.openStore(directory: directory, policy: "default")
        let window = try #require(try restore.restore(group.id, app: app) as? TerminalWindow)
        defer { window.close() }
        restore.finishLaunch(app)
        try damage("CREATE TRIGGER rejectSave BEFORE INSERT ON layouts BEGIN SELECT RAISE(ABORT,'full'); END")
        window.terminalController?.titleOverride = "Before cancel"
        var prompted = false
        let accepted = restore.quit {
            prompted = true
            return false
        }
        #expect(prompted && !accepted && !restore.frozen)
        #expect(try restore.writer.sync { try $0.read().generation } == 1)
        try damage("DROP TRIGGER rejectSave")
        window.terminalController?.titleOverride = "After cancel"
        #expect(restore.quit { false })
        #expect(restore.frozen)
        let saved = try restore.writer.sync { try $0.read().manifest.groups.first { $0.id == group.id } }
        #expect(saved?.tabs.first?.state.titleOverride == "After cancel")
    }

    @Test func corruptGenerationsAreQuarantinedBeforeSavingAgain() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let store = try WorkspaceRestoreStore(directory: directory)
            try store.commit(example(), replacing: 0)
            try store.commit(.init(), replacing: 1)
            try damage("UPDATE layouts SET payload=x'00'")
        }
        try verifyQuarantine()
    }

    @Test func corruptSQLiteHeaderPreservesSidecars() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        for name in ["workspace.sqlite", "workspace.sqlite-wal", "workspace.sqlite-shm"] {
            try Data(repeating: 42, count: 512).write(to: directory.appendingPathComponent(name))
        }
        try verifyQuarantine()
    }

    private func verifyQuarantine() throws {
        let files = FileManager.default
        let names = try files.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("workspace.sqlite") }
        let originals = try names.map { try Data(contentsOf: directory.appendingPathComponent($0)) }
        let restore = WorkspaceRestore()
        try restore.openStore(directory: directory, policy: "always")
        #expect(restore.saving)
        #expect(restore.recoverySummary?.kinds == [.quarantinedCorruptStore])
        #expect(restore.snapshot.generation == 0)
        try restore.writer.commit(example())
        #expect(restore.writer.committedGeneration == 1)
        let folders = try files.contentsOfDirectory(at: directory.appendingPathComponent("Quarantine"),
                                                    includingPropertiesForKeys: nil)
        try #require(folders.count == 1)
        let attributes = try files.attributesOfItem(atPath: folders[0].path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
        for (name, original) in zip(names, originals) {
            #expect(try Data(contentsOf: folders[0].appendingPathComponent(name)) == original)
        }
    }

    @Test(arguments: ["PRAGMA user_version=3", "UPDATE layouts SET version=20 WHERE generation=1",
                      "UPDATE layouts SET version=20 WHERE generation=2"])
    func futureVersionsRemainUntouched(sql: String) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let store = try WorkspaceRestoreStore(directory: directory)
            try store.commit(example(), replacing: 0)
            try store.commit(.init(), replacing: 1)
            try damage(sql)
        }
        let url = directory.appendingPathComponent("workspace.sqlite")
        let original = try Data(contentsOf: url)
        let restore = WorkspaceRestore()
        try restore.openStore(directory: directory, policy: "never")
        #expect(!restore.saving)
        #expect(restore.recoverySummary?.isReadOnlyFutureVersion == true)
        #expect(throws: WorkspaceRestoreError.unavailable) { try restore.writer.commit(.init()) }
        #expect(try Data(contentsOf: url) == original)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Quarantine").path))
    }

    @Test func resolvingOneUnconfirmedLaunchPreservesOthers() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = try example(kind: "shell")
        let panes = Array(manifest.groups[0].tabs[0].state.surfaceTree)
        let first = try #require(panes[0].binding)
        let second = try #require(panes[1].binding)
        do {
            let store = try WorkspaceRestoreStore(directory: directory)
            try store.commit(manifest, replacing: 0)
            try store.claim(pane: panes[0].id, binding: first, request: UUID())
            try store.claim(pane: panes[1].id, binding: second, request: UUID())
        }
        let restore = WorkspaceRestore()
        try restore.openStore(directory: directory, policy: "always")
        #expect(restore.snapshot.unconfirmed == [first, second])
        try restore.resolveUnconfirmed(binding: first)
        try restore.resolveUnconfirmed(binding: first)
        #expect(restore.snapshot.unconfirmed == [second])
        #expect(try restore.writer.sync { try $0.outstandingBindings() } == [second])
    }

    @Test func invalidRatiosKeepBothPanesButDuplicateIDsFail() throws {
        var manifest = try example()
        let tree = manifest.groups[0].tabs[0].state.surfaceTree
        guard case .split(let split) = tree.root else { Issue.record("Expected a split"); return }
        for (ratio, expected) in [(0.0, 0.1), (1.5, 0.9), (-0.2, 0.1), (Double.nan, 0.5), (0.01, 0.01)] {
            let root = SplitTree<WorkspacePaneRecord>.Node.split(.init(
                direction: split.direction, ratio: ratio, left: split.left, right: split.right))
            manifest.groups[0].tabs[0].state.surfaceTree = .init(root: root, zoomed: split.right)
            let data = try PropertyListEncoder().encode(manifest)
            let decoded = try PropertyListDecoder().decode(WorkspaceManifest.self, from: data)
            let restored = decoded.groups[0].tabs[0].state.surfaceTree
            guard case .split(let result) = restored.root else { Issue.record("Lost split"); return }
            #expect(result.ratio == expected)
            #expect(restored.map(\.id) == tree.map(\.id))
            #expect(restored.zoomed == result.right)
            #expect(try decoded.ownership().locations.count == 2)
        }
        manifest.groups[0].tabs[0].state.surfaceTree = .init(root: .split(.init(
            direction: split.direction, ratio: 0, left: split.left, right: split.left)), zoomed: nil)
        let data = try PropertyListEncoder().encode(manifest)
        let decoded = try PropertyListDecoder().decode(WorkspaceManifest.self, from: data)
        #expect(throws: (any Error).self) { try decoded.ownership() }
    }

    @Test func recoverySummaryAggregatesAndDismisses() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let store = try WorkspaceRestoreStore(directory: directory)
            var manifest = try example()
            try store.commit(manifest, replacing: 0)
            manifest.front = manifest.groups[0].id
            try store.commit(manifest, replacing: 1)
            try damage("UPDATE layouts SET payload=x'00' WHERE generation=2")
        }
        let restore = WorkspaceRestore()
        try restore.openStore(directory: directory, policy: "always")
        restore.recordUnavailablePane()
        restore.recordUnavailablePane()
        #expect(restore.recoverySummary?.kinds == [.fallbackStructureOnly, .unavailablePanes])
        #expect(restore.recoverySummary?.unavailableCount == 2)
        restore.dismissRecoverySummary()
        #expect(restore.recoverySummary == nil)
    }

    @Test func parkedMemberKeepsItsSplitAndCanvasAcrossLiveSaves() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var manifest = try example()
        let original = manifest.groups[0]
        let first = try #require(original.tabs[0].state.surfaceTree.first)
        let project = try #require(first.workspaceSession?.projectID)
        let frame = CGRect(x: 140, y: 100, width: 600, height: 340)
        manifest.groups[0].canvas = .init(frames: [first.id: frame], resized: [first.id])
        try manifest.park(project, panes: [first.id])
        var live = try #require(manifest.visible.first)
        live.canvas = .init(center: CGPoint(x: 7, y: 9), scale: 0.65)
        manifest.merge([live], managed: [live.id])
        let store = try WorkspaceRestoreStore(directory: directory)
        try store.commit(manifest, replacing: 0)
        var reopened = try store.read().manifest
        #expect(reopened.visible.first?.tabs.first?.state.surfaceTree.count == 1)
        #expect(try reopened.takeBack(project) == [first.id])
        #expect(try reopened.takeBack(project).isEmpty)
        let result = try #require(reopened.visible.first)
        #expect(result.tabs.map(\.id) == original.tabs.map(\.id))
        #expect(result.tabs[0].state.surfaceTree.map(\.id) == original.tabs[0].state.surfaceTree.map(\.id))
        #expect(result.canvas?.frames[first.id] == frame)
        #expect(result.canvas?.resized.contains(first.id) == true)
        #expect(result.canvas?.scale == 0.65)
    }

    private final class UndoController: TerminalController {
        let history = ExpiringUndoManager()
        override var undoManager: ExpiringUndoManager? { history }
        override var undoExpiration: Duration { .seconds(30) }
    }

    @Test func parkingInvalidatesThePreviousWholeTreeUndo() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        let pair = try example().groups[0].tabs[0].state.surfaceTree.mappingLeaves {
            $0.makeView(handle, deferred: true)
        }
        let parked = try #require(pair.first)
        let extra = try example()
        let third = try #require(extra.groups[0].tabs[0].state.surfaceTree.first)
        let tree = try pair.inserting(view: third.makeView(handle, deferred: true), at: parked, direction: .right)
        let owner = UndoController(app, withSurfaceTree: tree)
        defer { owner.window?.close() }
        owner.sidebar.setMode(.workspace)
        owner.history.groupsByEvent = false
        owner.history.beginUndoGrouping()
        owner.replaceSurfaceTree(pair, undoAction: "Close Terminal")
        owner.history.endUndoGrouping()
        try #require(owner.history.canUndo)
        WorkspaceProjectTransition(removing: [parked.id]).apply()
        #expect(!owner.history.canUndo)
        #expect(owner.surfaceTree.count == 1)
        #expect(!owner.surfaceTree.contains(parked))
    }

    @Test func parkedPositionsOfRemovedProjectsRemainManuallyRecoverable() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var manifest = try example()
        let group = manifest.groups[0]
        let pane = try #require(group.tabs[0].state.surfaceTree.first)
        let project = try #require(pane.workspaceSession?.projectID)
        try manifest.park(project, panes: [pane.id])
        try WorkspaceRestoreStore(directory: directory).commit(manifest, replacing: 0)
        let restore = WorkspaceRestore(suppressed: false)
        try restore.openStore(directory: directory, policy: "default")
        let window = try #require(try restore.restore(group.id, app: app) as? TerminalWindow)
        defer { window.close() }
        restore.finishLaunch(app)
        #expect(restore.unopened.contains(group.id))
        restore.retrieveAllUnopened(app: app)
        let recovered = try #require(window.terminalController?.surfaceTree.first { $0.id == pane.id })
        #expect(recovered.workspaceSession.projectID == nil)
        #expect(recovered.restoreStructureOnly)
        #expect(restore.snapshot.manifest.parked.isEmpty)
        #expect(restore.unopened.isEmpty)
    }

    @Test func retrievingAParkedSplitDoesNotAdoptItsUnopenedSiblings() throws {
        var manifest = try example()
        let group = manifest.groups[0]
        let panes = Array(group.tabs[0].state.surfaceTree)
        let project = try #require(panes[0].workspaceSession?.projectID)
        try manifest.park(project, panes: [panes[0].id])
        let returned = try manifest.takeBack(project, liveGroups: [])
        let taken = try #require(manifest.visible.first { $0.id != group.id })
        #expect(returned == [panes[0].id])
        #expect(taken.tabs[0].state.surfaceTree.map(\.id) == [panes[0].id])
        manifest.merge([taken], managed: [taken.id])
        let locations = try manifest.ownership().locations
        #expect(locations[panes[1].id]?.group == group.id)
        #expect(locations[panes[0].id]?.group == taken.id)
    }

    @Test func neverRetriesItsFailedInvalidationBeforeQuit() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try WorkspaceRestoreStore(directory: directory).commit(example(), replacing: 0)
        let restore = WorkspaceRestore()
        try restore.openStore(directory: directory, policy: "default")
        try damage("CREATE TRIGGER rejectSave BEFORE INSERT ON layouts BEGIN SELECT RAISE(ABORT,'full'); END")
        restore.configure("never")
        #expect(!restore.quit { false })
        #expect(!restore.frozen)
        try damage("DROP TRIGGER rejectSave")
        #expect(restore.quit { false })
        let saved = try restore.writer.sync { try $0.read() }
        #expect(!saved.manifest.eligible)
        #expect(saved.manifest.visible.isEmpty)
    }

    @Test func preparingOneWindowDoesNotCountACrashInTheNextWindowAgainstIt() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WorkspaceRestoreStore(directory: directory)
        let first = UUID()
        let next = UUID()
        for attempt in 1...2 {
            #expect(try store.beginRestore(first) == 1)
            try store.pauseRestore(first)
            #expect(try store.beginRestore(next) == attempt)
        }
        #expect(try store.beginRestore(first) == 1)
        #expect(try store.beginRestore(next) > 2)
        // A previous presentation crash is still counted across a successful preparation.
        #expect(try store.beginRestore(first) == 2)
        try store.pauseRestore(first)
        #expect(try store.beginRestore(first) == 2)
    }

    @Test func editedLayoutGetsSeparateReturnTabWithoutResurrectingClosedSiblings() throws {
        var manifest = try example()
        let first = try #require(manifest.groups[0].tabs[0].state.surfaceTree.first)
        let project = try #require(first.workspaceSession?.projectID)
        try manifest.park(project, panes: [first.id])
        var live = try #require(manifest.visible.first)
        live.tabs[0].state = try example().groups[0].tabs[0].state
        let edited = live.tabs[0].state.surfaceTree.map(\.id)
        manifest.merge([live], managed: [live.id])
        manifest.merge([live], managed: [live.id])
        _ = try manifest.takeBack(project)
        let tabs = try #require(manifest.visible.first?.tabs)
        try #require(tabs.count == 2)
        #expect(tabs[0].state.surfaceTree.map(\.id) == edited)
        #expect(tabs[1].state.surfaceTree.map(\.id) == [first.id])
        #expect(try manifest.ownership().locations.count == 3)
    }

    @Test func missingDisplayPreservesRelativeCenterAndClampsOversizedWindows() throws {
        var group = try example().groups[0]
        group.screen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        group.frame = CGRect(x: -1360, y: 270, width: 800, height: 540)
        let available = CGRect(x: 0, y: 60, width: 1280, height: 720)
        #expect(group.placement(on: group.screen, sameDisplay: true) == group.frame)
        #expect(group.placement(on: available, sameDisplay: false) == CGRect(x: 240, y: 150, width: 800, height: 540))
        group.frame = group.screen
        #expect(group.placement(on: available, sameDisplay: false) == available)
        group.frame = CGRect(x: 8000, y: -500, width: 600, height: 200)
        #expect(group.placement(on: available, sameDisplay: true) == CGRect(x: 680, y: 60, width: 600, height: 200))
    }

    @Test func disablingRestorationPreservesOnlyParkedPositions() throws {
        var manifest = try example()
        let project = try #require(manifest.groups[0].tabs[0].state.surfaceTree.first?.workspaceSession?.projectID)
        manifest.parked = [project]
        manifest.front = manifest.groups.first?.id
        manifest.invalidateAutomaticOpening()
        #expect(manifest.front == nil)
        #expect(!manifest.eligible)
        manifest.eligible = true
        #expect(manifest.visible.isEmpty)
        #expect(try manifest.ownership().locations.count == 1)
    }

    @Test func layoutOnlyCannotClaimExecution() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WorkspaceRestoreStore(directory: directory)
        let manifest = try example()
        let pane = try #require(manifest.groups[0].tabs[0].state.surfaceTree.first)
        let binding = try #require(pane.binding)
        try store.commit(manifest, replacing: 0)
        #expect(throws: WorkspaceRestoreError.stale) {
            try store.claim(pane: pane.id, binding: binding, request: UUID())
        }
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func nativeGroupIsCompleteBeforeAnyTerminalStarts() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var group = try example().groups[0]
        group.tabs.append(try example().groups[0].tabs[0])
        group.tabs.append(try example().groups[0].tabs[0])
        group.selected = group.tabs[1].id
        group.frame = CGRect(x: 80, y: 100, width: 720, height: 460)
        let restored = try autoreleasepool {
            let prepared = try group.open(app, structureOnly: false)
            #expect(prepared.windows.allSatisfy { !($0.contentView is TerminalViewContainer) })
            try prepared.present()
            return prepared
        }
        defer { restored.windows.forEach { $0.close() } }
        #expect(restored.active.tabGroup?.selectedWindow === restored.active)
        #expect(restored.active.tabbedWindows == restored.windows)
        #expect(restored.active.contentView is TerminalViewContainer)
        let controls: NSWindow.StyleMask = [.closable, .miniaturizable, .resizable]
        let usesSidebar = restored.active.terminalController?.sidebar.isVisible == true
        if usesSidebar {
            #expect(restored.active.styleMask.isSuperset(of: controls))
        }
        for window in restored.windows where window !== restored.active {
            if usesSidebar {
                #expect(window.styleMask.contains(.titled))
                #expect(window.styleMask.isDisjoint(with: controls))
            }
            #expect(!(window.contentView is TerminalViewContainer))
            #expect(window.displayOptionsView == nil)
            #expect(window.workspaceContextView == nil)
            #expect(window.workspaceControls == nil)
        }
        let active = try #require(restored.active.terminalController)
        let saved = WorkspaceManifest.Group.capture(restored.windows.compactMap(\.terminalController),
                                                    selected: active, window: restored.active)
        #expect(saved.tabs.map(\.id) == group.tabs.map(\.id))
        let last = try #require(restored.windows.last)
        restored.active.tabGroup?.selectedWindow = last
        last.terminalController?.sidebar.refresh()
        #expect(last.contentView is TerminalViewContainer)
        if usesSidebar {
            #expect(last.styleMask.isSuperset(of: controls))
            #expect(last.tabbedWindows == restored.windows)
            #expect(last.frame.size == restored.active.frame.size)
        }
        if last.terminalController?.sidebar.isAvailable == true {
            #expect(last.displayOptionsView != nil)
            #expect(last.workspaceContextView != nil)
        }
        let mounted = last.titlebarAccessoryViewControllers
        last.terminalController?.sidebar.refresh()
        #expect(last.titlebarAccessoryViewControllers == mounted)
        let first = try #require(restored.windows.first)
        last.setFrame(NSRect(x: 100, y: 100, width: 810, height: 510), display: true)
        let resized = last.frame
        first.makeKeyAndOrderFront(nil)
        #expect(first.frame == resized)
        for (window, tab) in zip(restored.windows, group.tabs) {
            let owner = try #require(window.terminalController)
            #expect(owner.restoreTabID == tab.id)
            #expect(owner.surfaceTree.map(\.id) == tab.state.surfaceTree.map(\.id))
            #expect(owner.focusedSurface?.id.uuidString == tab.state.focusedSurface)
            #expect(owner.surfaceTree.allSatisfy { $0.surface == nil })
        }
    }

    @Test func legacyCallbacksCannotDuplicatePanesOrReviveAClosedWorkspace() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = UUID()
        let second = UUID()
        let store = try WorkspaceRestoreStore(directory: directory)
        var initial = try store.read()
        let acceptedFirst = initial.reserveLegacyWorkspace([first])
        let acceptedOverlap = initial.reserveLegacyWorkspace([first, second])
        let acceptedSecond = initial.reserveLegacyWorkspace([second])
        #expect(acceptedFirst)
        #expect(!acceptedOverlap)
        #expect(acceptedSecond)
        try store.commit(WorkspaceManifest(), replacing: 0)
        var reopened = try store.read()
        let acceptedDuplicate = reopened.reserveLegacyWorkspace([first])
        let acceptedUnknown = reopened.reserveLegacyWorkspace([UUID()])
        #expect(!acceptedDuplicate)
        #expect(!acceptedUnknown)
    }

    @Test func hundredPaneSaveFitsContinuousEditingBudget() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WorkspaceRestoreStore(directory: directory)
        var model = try example()
        let project = UUID()
        var layout = WorkspaceCanvasLayout()
        let tabs = try (0..<100).map { index -> WorkspaceManifest.Tab in
            let pane = UUID()
            let kind: String
            let reference: String
            switch index % 5 {
            case 2, 3:
                kind = "agent"
                let tool = index % 5 == 2 ? "Codex" : "Claude Code"
                reference = """
                "agent":{"tool":"\(tool)","sessionID":"\(UUID())","projectID":"\(project)"},
                """
            case 4:
                kind = "persistent"
                reference = """
                "workspacePersistent":{"id":"\(UUID())","user":501,"server":123,"started":1,"number":0,"created":2},
                """
            default:
                kind = "shell"
                reference = ""
            }
            let data = Data("""
            {"sidebarMode":"workspace","focusedSurface":"\(pane)","surfaceTree":{"version":1,"root":{"view":{
            \(reference)"uuid":"\(pane)","kind":"\(kind)","binding":"\(UUID())","workspaceSession":{"projectID":"\(project)"},
            "pwd":"/private/tmp","directory":{"path":"/private/tmp","identity":{"volume":"test","inode":1,"birthSeconds":1,"birthNanoseconds":0}}
            }}}}
            """.utf8)
            layout.frames[pane] = CGRect(x: index * 420, y: 80, width: 400, height: 300)
            layout.resized.insert(pane)
            return .init(id: UUID(), state: try JSONDecoder().decode(WorkspaceManifest.State.self, from: data))
        }
        model.groups[0].tabs = tabs
        model.groups[0].selected = tabs[0].id
        model.groups[0].canvas = layout
        // Advance the production scheduler with a virtual clock. Each due
        // save performs a real SQLite transaction and counts actual bytes.
        try damage("""
            CREATE TABLE budget (bytes INTEGER NOT NULL);
            CREATE TRIGGER countWrites AFTER INSERT ON layouts BEGIN
              INSERT INTO budget VALUES (length(NEW.payload) + length(NEW.ownership) +
                                        length(NEW.digest) + length(NEW.ownershipDigest));
            END
            """)
        var schedule = WorkspaceRestore.SaveSchedule()
        var deadline = TimeInterval.infinity
        var generation: Int64 = 0
        for event in 0..<438 {
            let now = Double(event) * 60 / 438
            if now >= deadline {
                generation = try store.commit(model, replacing: generation)
                schedule = .init()
            }
            model.groups[0].frame.origin.x = CGFloat(event)
            let delay = schedule.delay(at: now, immediate: false)
            deadline = now + (try #require(delay))
        }
        generation = try store.commit(model, replacing: generation)
        #expect((36...40).contains(generation))
        var database: OpaquePointer?
        try #require(sqlite3_open(directory.appendingPathComponent("workspace.sqlite").path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        var query: OpaquePointer?
        try #require(sqlite3_prepare_v2(database, "SELECT count(*),sum(bytes),max(bytes) FROM budget", -1, &query, nil) == SQLITE_OK)
        defer { sqlite3_finalize(query) }
        try #require(sqlite3_step(query) == SQLITE_ROW)
        let bytes = sqlite3_column_int64(query, 1)
        print("438 changes: \(generation) commits, \(bytes) logical bytes")
        #expect(sqlite3_column_int64(query, 0) == generation)
        #expect(bytes <= 1048576)
        #expect(sqlite3_column_int64(query, 2) <= 131072)
        let saved = try store.read().manifest
        #expect(saved.groups.first?.canvas == layout)
        #expect(try saved.ownership() == model.ownership())
    }

    @Test func unchangedCanvasDoesNotCreateASecondGeneration() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WorkspaceRestoreStore(directory: directory)
        var manifest = try example()
        var layout = WorkspaceCanvasLayout()
        for index in 0..<32 {
            let id = UUID()
            layout.frames[id] = CGRect(x: index * 500, y: 0, width: 480, height: 240)
            layout.resized.insert(id)
        }
        manifest.groups[0].canvas = layout
        try store.commit(manifest, replacing: 0)
        let reread = try store.read().manifest
        #expect(try store.commit(reread, replacing: 1) == 1)
    }

    @Test func staleOrRepeatedSavesAndConcurrentWriters() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WorkspaceRestoreStore(directory: directory)
        #expect(throws: WorkspaceRestoreError.unavailable) { try WorkspaceRestoreStore(directory: directory) }
        #expect(throws: WorkspaceRestoreError.unavailable) { try WorkspaceRestoreWriter().open(directory) }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Quarantine").path))
        let data = try example()
        #expect(try store.commit(data, replacing: 0) == 1)
        #expect(try store.commit(data, replacing: 1) == 1)
        #expect(throws: WorkspaceRestoreError.stale) { try store.commit(.init(), replacing: 0) }
        #expect(try store.read().manifest.groups.count == 1)
        try damage("CREATE TRIGGER full BEFORE INSERT ON layouts BEGIN SELECT RAISE(ABORT,'full'); END")
        #expect(throws: WorkspaceRestoreError.unavailable) { try store.commit(.init(), replacing: 1) }
        #expect(try store.read().generation == 1)
    }

    @Test(arguments: [1, 2])
    func compactIndexReadsLegacyGenerationsAndCanFallBackToThem(version: Int) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WorkspaceRestoreStore(directory: directory)
        var manifest = try example(kind: "shell")
        func legacyColumns<Value: Encodable>(_ value: Value) throws -> String {
            let data = try PropertyListEncoder().encode(value)
            let bytes = version == 1 ? data : try (data as NSData).compressed(using: .lzfse) as Data
            let digest = SHA256.hash(data: Data("1".utf8) + bytes)
            let blob = bytes.map { String(format: "%02x", $0) }.joined()
            let checksum = digest.map { String(format: "%02x", $0) }.joined()
            return "x'\(blob)',x'\(checksum)'"
        }
        let layout = try legacyColumns(manifest)
        let index = try legacyColumns(manifest.ownership())
        try damage("INSERT INTO layouts VALUES (1,\(version),\(layout),\(index))")
        let legacy = try store.read()
        #expect(!legacy.structureOnly)
        #expect(try legacy.manifest.ownership() == manifest.ownership())
        manifest.front = manifest.groups[0].id
        try store.commit(manifest, replacing: 1)
        #expect(try store.read().manifest.front == manifest.front)
        try damage("UPDATE layouts SET payload=x'00' WHERE generation=2")
        let recovered = try store.read()
        #expect(recovered.structureOnly)
        #expect(recovered.manifest.groups[0].tabs[0].state.surfaceTree.first?.kind == .layout)
    }

    @Test func savingAfterFallbackCannotAuthorizeTheOlderLaunchAgain() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WorkspaceRestoreStore(directory: directory)
        var manifest = try example(kind: "shell")
        try store.commit(manifest, replacing: 0)
        manifest.groups[0].frame = CGRect(x: 10, y: 20, width: 800, height: 500)
        try store.commit(manifest, replacing: 1)
        try damage("UPDATE layouts SET payload=x'00' WHERE generation=2")
        let restored = try store.read()
        try #require(restored.structureOnly)
        try store.commit(restored.manifest, replacing: restored.generation)
        let saved = try store.read().manifest
        let pane = try #require(saved.groups[0].tabs[0].state.surfaceTree.first)
        let binding = try #require(pane.binding)
        #expect(throws: WorkspaceRestoreError.stale) {
            try store.claim(pane: pane.id, binding: binding, request: UUID())
        }
        try damage("UPDATE layouts SET payload=x'00' WHERE generation=3")
        let secondFallback = try store.read()
        #expect(secondFallback.structureOnly)
        #expect(try secondFallback.manifest.ownership() == saved.ownership())
    }

    @Test func corruptLatestCannotResurrectClosedOrParkedSplits() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WorkspaceRestoreStore(directory: directory)
        var manifest = try example()
        try store.commit(manifest, replacing: 0)
        let group = manifest.groups[0]
        let project = try #require(group.tabs[0].state.surfaceTree.first?.workspaceSession?.projectID)
        manifest.parked = [project]
        #expect(manifest.visible.first?.tabs.first?.state.surfaceTree.count == 1)
        manifest.groups = [try #require(group.keeping { $0.workspaceSession?.projectID == project })]
        try store.commit(manifest, replacing: 1)
        try damage("UPDATE layouts SET payload=x'00' WHERE generation=2")
        let fallback = try store.read()
        #expect(fallback.structureOnly)
        #expect(fallback.manifest.visible.isEmpty)
        #expect(fallback.manifest.groups.first?.tabs.first?.state.surfaceTree.count == 1)
        try damage("UPDATE layouts SET payload=x'00'")
        #expect(throws: (any Error).self) { try store.commit(.init(), replacing: 2) }
    }

    @Test func unfinishedClaimsSurviveReopenAndRequireTheMatchingReceipt() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = try example(kind: "shell")
        let pane = try #require(manifest.groups[0].tabs[0].state.surfaceTree.first)
        let binding = try #require(pane.binding)
        let request = UUID()
        do {
            let store = try WorkspaceRestoreStore(directory: directory)
            try store.commit(manifest, replacing: 0)
            try store.claim(pane: pane.id, binding: binding, request: request)
            #expect(try store.beginRestore(manifest.groups[0].id) == 1)
        }
        let store = try WorkspaceRestoreStore(directory: directory)
        #expect(try store.beginRestore(manifest.groups[0].id) == 2)
        #expect(try store.outstandingBindings() == [binding])
        #expect(throws: WorkspaceRestoreError.uncertain) {
            try store.claim(pane: pane.id, binding: binding, request: UUID())
        }
        #expect(throws: WorkspaceRestoreError.stale) { try store.confirm(binding: binding, request: UUID()) }
        try store.confirm(binding: binding, request: request)
        #expect(try store.outstandingBindings().isEmpty)
        try store.commit(.init(), replacing: 1)
        #expect(throws: WorkspaceRestoreError.stale) { try store.claim(pane: pane.id, binding: binding, request: UUID()) }
        try damage("UPDATE layouts SET version=20 WHERE generation=2")
        #expect(throws: WorkspaceRestoreError.incompatible) { try store.commit(.init(), replacing: 2) }
    }
}
