import SwiftUI

/// Crossings assume two neighboring rows moving in opposite directions.
/// Other permutations and restored tabs must start at their final positions.
struct WorkspaceSessionOrder: Equatable {
    let ids: [UUID]
    let reactivation: UInt64?

    func swappedRows(from previous: Self) -> ClosedRange<Int>? {
        guard let reactivation, reactivation == previous.reactivation,
              ids.count == previous.ids.count,
              let first = ids.indices.first(where: { ids[$0] != previous.ids[$0] }),
              first + 1 < ids.count,
              ids[first] == previous.ids[first + 1],
              ids[first + 1] == previous.ids[first],
              ids[(first + 2)...] == previous.ids[(first + 2)...] else { return nil }
        return first...(first + 1)
    }
}

struct WorkspaceSessionSelection: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

struct WorkspaceSessionList<Entry: Identifiable, Row: View>: View where Entry.ID == UUID {
    @Environment(\.workspaceMetrics) private var metrics
    private let entries: [Entry]
    private let selection: UUID?
    private let usesGlass: Bool
    private let row: (Entry, Bool) -> Row
    private let order: WorkspaceSessionOrder
    @State private var previous: WorkspaceSessionOrder
    @State private var lastSwap: ClosedRange<Int>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        _ entries: [Entry], model: TerminalSidebarModel, selection: UUID?,
        @ViewBuilder row: @escaping (Entry, Bool) -> Row
    ) {
        self.entries = entries
        self.selection = model.showsServices ? nil : selection
        self.usesGlass = model.usesGlass
        self.row = row
        order = WorkspaceSessionOrder(
            ids: entries.map(\.id), reactivation: model.tabs.isEmpty ? nil : model.workspaceReactivation
        )
        _previous = State(initialValue: order)
    }

    var body: some View {
        let spacing: CGFloat = usesGlass ? 0 : 2
        let height = metrics.sessionHeight
        let spring = reduceMotion || order.reactivation == nil ? nil : WorkspaceMotion.spring(extent: height)
        let swappedRows = order == previous ? lastSwap : order.swappedRows(from: previous)
        let selectedIndex = selection.flatMap { order.ids.firstIndex(of: $0) }.map { CGFloat($0) }
        LazyVStack(spacing: spacing) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                row(entry, entry.id == selection)
                    .transaction { $0.animation = nil }
                    .modifier(WorkspaceSessionPosition(
                        index: CGFloat(index), stride: height + spacing, selectedIndex: selectedIndex,
                        swappedRows: reduceMotion ? nil : swappedRows
                    ))
                    .zIndex(entry.id == selection ? 1 : 0)
                    .animation(swappedRows == nil ? nil : spring, value: index)
            }
        }
        .backgroundPreferenceValue(WorkspaceSessionSelection.self) { anchor in
            if let anchor {
                GeometryReader { proxy in
                    let frame = proxy[anchor]
                    highlight
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                        .animation(order == previous ? spring : nil, value: selection)
                }
                .allowsHitTesting(false)
            }
        }
        .onChange(of: order) { newOrder in
            lastSwap = newOrder.swappedRows(from: previous)
            previous = newOrder
        }
    }

    @ViewBuilder private var highlight: some View {
        if usesGlass {
            GlassSidebarSelection(selected: true, hovered: false)
        } else {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.accentColor.opacity(0.23))
        }
    }
}

/// Recompute the offset at the displayed position so a click during a swap
/// hits the visible row rather than the button at its final position.
struct WorkspaceSessionPosition: ViewModifier, Animatable {
    let index: CGFloat
    let stride: CGFloat
    let selectedIndex: CGFloat?
    let swappedRows: ClosedRange<Int>?
    var presentation: CGFloat?

    var animatableData: CGFloat {
        get { presentation ?? index }
        set { presentation = newValue }
    }

    var displayedIndex: CGFloat {
        // A second swap can interrupt the first. Settle the old neighbor
        // and keep the moving row inside the two slots it now shares.
        guard let swappedRows, swappedRows.contains(Int(index)) else { return index }
        return min(CGFloat(swappedRows.upperBound), max(CGFloat(swappedRows.lowerBound), animatableData))
    }

    var rowOpacity: CGFloat {
        // In an adjacent swap the selected row passes in front. Otherwise
        // VStack draws the later row on top. Hide the other label when the
        // two centers are less than half a row apart.
        guard index != selectedIndex, displayedIndex > index || index - 1 == selectedIndex else { return 1 }
        let separation = abs(1 - 2 * abs(displayedIndex - index))
        return min(1, max(0, 2 * separation - 1))
    }

    func body(content: Content) -> some View {
        let opacity = rowOpacity
        content
            .opacity(opacity)
            .allowsHitTesting(opacity > 0)
            .offset(y: (displayedIndex - index) * stride)
    }
}
