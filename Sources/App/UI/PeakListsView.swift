import SwiftUI

/// The "Saved" / "Been" lists, in the template's language: a pill
/// segmented control (active segment = black capsule), then light rows —
/// name in Space Grotesk, elevation and facts in mono — separated by
/// hairlines. Tap a peak to select it; swipe to remove or promote.
struct PeakListsView: View {
    @ObservedObject var store: PeakListStore
    let viewpoint: PanoramaViewModel.Viewpoint?
    /// Owned by RootScreen so the chosen tab survives the panel closing —
    /// picking a peak opens its card, and closing that returns here with the
    /// same list showing.
    @Binding var selection: PeakListKind
    let onPick: (Peak) -> Void

    @Environment(\.dismiss) private var dismiss

    /// Saved first, as the template orders the tabs.
    private static let tabs: [PeakListKind] = [.wantToClimb, .climbed]

    enum Sort: String, CaseIterable, Identifiable {
        case date = "Date"
        case elevation = "Elevation"
        case distance = "Distance"
        var id: String { rawValue }
    }

    /// Date (newest first) is the store's natural order — the default.
    @State private var sort: Sort = .date

    // Card-embedded only (the hosting PanelCard owns the chrome + grabber +
    // title row).
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                segmentedPill
                sortMenu
            }
            .padding(.horizontal, 20)
            // The store's own count — `rows` maps and sorts the whole list,
            // and rowsList builds it again.
            if store.count(in: selection) == 0 {
                emptyState
            } else {
                rowsList
            }
        }
    }

    /// Same quiet sort control as the Search sheet: a bare ink glyph opening
    /// a checkmarked menu (Elevation / Date / Distance).
    private var sortMenu: some View {
        Menu {
            ForEach(Sort.allCases) { option in
                Button {
                    sort = option
                } label: {
                    if sort == option {
                        Label(option.rawValue, systemImage: "checkmark")
                    } else {
                        Text(option.rawValue)
                    }
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(TopoStyle.inkColor.opacity(0.65))
                .frame(width: 26, height: 30)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("Sort by \(sort.rawValue)")
    }

    /// The template's segmented pill: hairline-gray track, black active capsule.
    private var segmentedPill: some View {
        HStack(spacing: 0) {
            ForEach(Self.tabs) { kind in
                let active = selection == kind
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { selection = kind }
                } label: {
                    Text(kind.title)
                        .font(PPFont.ui(13, .semibold))
                        .foregroundStyle(active ? TopoStyle.paperColor : TopoStyle.inkColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background {
                            if active {
                                Capsule().fill(TopoStyle.inkColor)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(3)
        .background(TopoStyle.inkColor.opacity(0.06), in: Capsule())
    }

    private var rowsList: some View {
        List {
            ForEach(entries) { entry in
                switch entry {
                case .year(let year):
                    // Quiet year boundary (date sort spanning years): mono
                    // year + a dashed hairline across — the year you're
                    // scrolling INTO, newest first.
                    HStack(spacing: 10) {
                        Text(String(year))
                            .font(PPFont.mono(10))
                            .tracking(0.8)
                            .foregroundStyle(TopoStyle.inkColor.opacity(0.4))
                        DashedHairline()
                            .stroke(TopoStyle.hairline(0.25),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .frame(height: 1)
                    }
                    .frame(height: 26)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .listRowSeparator(.hidden, edges: .all)
                case .peak(let row):
                    Button {
                        onPick(row.saved.peak)
                        dismiss()
                    } label: {
                        PeakListRow(row: row, kind: selection)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .listRowSeparatorTint(TopoStyle.hairline(0.08))
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.remove(row.saved.peak, from: selection)
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }
                    }
                    // Saved: swipe right to promote straight to Completed.
                    .swipeActions(edge: .leading) {
                        if selection == .wantToClimb {
                            Button {
                                if !store.contains(row.saved.peak, in: .climbed) {
                                    store.toggle(row.saved.peak, in: .climbed)
                                }
                                store.remove(row.saved.peak, from: .wantToClimb)
                            } label: {
                                Label("Been", systemImage: "checkmark.seal.fill")
                            }
                            .tint(TopoStyle.visibleColor)
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    /// Rows, with dashed year boundaries woven in — only under the date sort,
    /// and only when the entries actually span more than one year. Each line
    /// carries the year of the (older) section below it; the newest year at
    /// the top needs no label.
    private var entries: [ListEntry] {
        let rows = self.rows
        guard sort == .date else { return rows.map(ListEntry.peak) }
        func year(of row: PeakListRowModel) -> Int {
            Calendar.current.component(.year,
                                       from: row.saved.date(for: selection) ?? .distantPast)
        }
        guard let first = rows.first, let last = rows.last,
              year(of: first) != year(of: last) else { return rows.map(ListEntry.peak) }
        var out: [ListEntry] = []
        var previousYear: Int?
        for row in rows {
            let y = year(of: row)
            if let previousYear, y != previousYear { out.append(.year(y)) }
            out.append(.peak(row))
            previousYear = y
        }
        return out
    }

    private enum ListEntry: Identifiable {
        case peak(PeakListRowModel)
        case year(Int)

        var id: String {
            switch self {
            case .peak(let row): return row.id
            case .year(let year): return "year-\(year)"
            }
        }
    }

    private var rows: [PeakListRowModel] {
        let mapped = store.peaks(in: selection).map { saved in
            PeakListRowModel(
                saved: saved,
                distanceMeters: viewpoint.map {
                    GeoMath.distanceMeters(
                        fromLatitude: $0.latitude, fromLongitude: $0.longitude,
                        toLatitude: saved.peak.latitude, toLongitude: saved.peak.longitude
                    )
                },
                bearingDeg: viewpoint.map {
                    GeoMath.bearingRad(
                        fromLatitude: $0.latitude, fromLongitude: $0.longitude,
                        toLatitude: saved.peak.latitude, toLongitude: saved.peak.longitude
                    ) * 180 / .pi
                }
            )
        }
        switch sort {
        case .date:
            return mapped   // the store's order IS newest-first
        case .elevation:
            return mapped.sorted {
                $0.saved.peak.elevationMeters > $1.saved.peak.elevationMeters
            }
        case .distance:
            return mapped.sorted {
                ($0.distanceMeters ?? .infinity) < ($1.distanceMeters ?? .infinity)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: selection.systemImage)
                .font(.system(size: 34, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(selection == .climbed ? TopoStyle.visibleColor : TopoStyle.goldColor)
            Text("Nothing here yet")
                .font(PPFont.ui(15, .semibold))
                .foregroundStyle(TopoStyle.inkColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 40)
    }
}

/// A 1 pt horizontal line, stroked dashed by the caller — the year boundary.
private struct DashedHairline: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return p
    }
}

private struct PeakListRowModel: Identifiable {
    let saved: SavedPeak
    let distanceMeters: Double?
    let bearingDeg: Double?

    var id: String { saved.id }
}

/// A template list row: name over the quiet when-added/-been date on the
/// left, elevation on the right — the tab itself already says which list
/// this is, so the date needs no prefix. Hairline below (List supplies it).
private struct PeakListRow: View {
    let row: PeakListRowModel
    let kind: PeakListKind

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.saved.peak.displayName)
                    .font(PPFont.ui(15, .medium))
                    .foregroundStyle(TopoStyle.inkColor)
                    .lineLimit(1)
                if let date = row.saved.date(for: kind) {
                    // A step quieter than the mono facts (11 pt / 0.5) — it's
                    // context, not a fact you scan for.
                    Text(Self.dateText(date))
                        .font(PPFont.mono(10))
                        .foregroundStyle(TopoStyle.inkColor.opacity(0.35))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            if row.saved.peak.elevationMeters > 0 {
                Text(UnitText.elevation(meters: row.saved.peak.elevationMeters))
                    .font(PPFont.mono(11))
                    .foregroundStyle(TopoStyle.inkColor.opacity(0.5))
                    .lineLimit(1)
            }
        }
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }

    /// "Jun 12", with the year only once it isn't this year's entry.
    private static func dateText(_ date: Date) -> String {
        if Calendar.current.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }
}
