import Foundation

struct WorkspacePendingPanelState {
    private(set) var snapshot: WorkspacePendingSnapshot
    private(set) var showingSnoozed = false
    private(set) var selectedID: UUID?
    private var selectedRequests = Set<UUID>()
    private(set) var previewID: UUID?
    private(set) var output: String?
    var message: String?

    var rows: [WorkspacePendingRow] { showingSnoozed ? snapshot.snoozed : snapshot.pending }
    var selected: WorkspacePendingRow? {
        guard var row = rows.first(where: { $0.id == selectedID }) else { return nil }
        // Activation revalidates these IDs after closing the panel. Requests
        // that arrived after selection cannot rescue an expired target.
        row.requestIDs.formIntersection(selectedRequests)
        return row.requestIDs.isEmpty ? nil : row
    }

    init(snapshot: WorkspacePendingSnapshot) {
        self.snapshot = snapshot
        select(rows.first)
    }

    mutating func update(_ snapshot: WorkspacePendingSnapshot) {
        self.snapshot = snapshot
        guard selectedID != nil else { return }
        guard let selected else {
            select(nil)
            return
        }
        // A later request may arrive before the original one is resolved.
        // Do not let a series of overlapping requests inherit an old Return.
        selectedRequests = selected.requestIDs
        if selected.isPrivate { closePreview() }
    }

    mutating func toggleSnoozed() {
        showingSnoozed.toggle()
        select(rows.first)
    }

    mutating func move(_ direction: Int) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selectedID } ?? (direction > 0 ? -1 : rows.count)
        let next = max(0, min(rows.count - 1, index + direction))
        if next != index { select(rows[next]) }
    }

    mutating func togglePreview() {
        guard previewID == nil, let selected, !selected.isPrivate else {
            closePreview()
            return
        }
        previewID = UUID()
        message = nil
    }

    mutating func acceptPreview(_ text: String?, for id: UUID) {
        guard previewID == id, selected?.isPrivate == false else { return }
        output = text
    }

    mutating func closePreview() {
        previewID = nil
        output = nil
    }

    private mutating func select(_ row: WorkspacePendingRow?) {
        closePreview()
        selectedID = row?.id
        selectedRequests = row?.requestIDs ?? []
        message = nil
    }
}
