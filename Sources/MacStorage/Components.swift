import AppKit
import StorageCore
import SwiftUI
import UniformTypeIdentifiers

extension OwnerKind {
    var color: Color {
        switch self {
        case .developerTools: Color(red: 0.16, green: 0.47, blue: 0.84)
        case .apps: Color(red: 0.92, green: 0.41, blue: 0.20)
        case .personalFiles: Color(red: 0.11, green: 0.69, blue: 0.48)
        case .system: Color.gray
        }
    }
}

extension Tier {
    var symbol: String {
        switch self {
        case .safe: "checkmark.circle.fill"
        case .probablySafe: "checkmark.circle"
        case .review: "exclamationmark.triangle.fill"
        case .leaveAlone: "lock.fill"
        case .notRemovable: "info.circle"
        }
    }

    var tint: Color {
        switch self {
        case .safe: .green
        case .probablySafe: .teal
        case .review: .orange
        case .leaveAlone, .notRemovable: .secondary
        }
    }
}

/// A tier is always shown with its icon and its name, never by color alone. The tint is
/// on the icon; the text stays at full contrast.
struct TierBadge: View {
    let tier: Tier

    var body: some View {
        Label { Text(tier.label).foregroundStyle(.primary) } icon: { Image(systemName: tier.symbol).foregroundStyle(tier.tint) }
            .font(.caption)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(.quaternary))
    }
}

extension Color {
    /// Warning text that stays readable on light backgrounds (orange alone is about 2.5:1).
    static let warningText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .systemOrange : NSColor(srgbRed: 0.62, green: 0.29, blue: 0, alpha: 1)
    })
    /// Error text, same reasoning.
    static let errorText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .systemRed : NSColor(srgbRed: 0.70, green: 0.10, blue: 0.10, alpha: 1)
    })
    /// Success text, same reasoning.
    static let successText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .systemGreen : NSColor(srgbRed: 0.10, green: 0.45, blue: 0.18, alpha: 1)
    })
}


func formatBytes(_ b: Int64) -> String { ByteFormat.string(b) }

extension Destination {
    /// Short tag next to a number, so destinations stay distinguishable without adding them up.
    var shortLabel: String {
        switch self {
        case .mac: "Mac tools"
        case .trash: "Trash"
        case .containerDisk: "inside VM"
        }
    }
}

/// "Full in about 10 months", or days when it's closer than a month.
func forecastText(_ f: Forecast) -> String {
    f.daysUntilFull < 45 ? "Full in about \(plural(max(1, Int(f.daysUntilFull)), "day")) at this rate"
        : "Full in about \(plural(Int((f.daysUntilFull / 30).rounded()), "month")) at this rate"
}

extension Measure {
    var sizeText: String {
        switch self {
        case .bytes(let b): formatBytes(b)
        case .atLeast(let b): "≥ " + formatBytes(b)
        case .notMeasured: "Not measured"
        case .unknown: "Unknown"
        }
    }
}

struct MeasureText: View {
    let measure: Measure

    var body: some View {
        switch measure {
        case .bytes: Text(measure.sizeText).monospacedDigit()
        case .atLeast: Text(measure.sizeText).monospacedDigit().help("At least this much. The actual size may be larger.")
        case .notMeasured, .unknown: Text(measure.sizeText).foregroundStyle(.secondary)
        }
    }
}

struct ReclaimableText: View {
    let label: ReclaimableLabel

    var body: some View {
        switch label {
        case .bytes(let r):
            // Never added together: each destination is its own figure.
            HStack(spacing: 6) {
                ForEach(r.visibleDestinations, id: \.self) { d in
                    HStack(spacing: 2) {
                        Text(r.text(d)).monospacedDigit()
                        Text(d.shortLabel).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        case .unknown: Text("Unknown").foregroundStyle(.secondary)
        case .cleaned: Text("Cleaned since this scan").foregroundStyle(.secondary)
        case .partlyCleaned: Text("Partly cleaned since this scan").foregroundStyle(.secondary)
        case .none: Text("0 bytes").foregroundStyle(.secondary)
        }
    }
}

// MARK: - Treemap

struct TreemapNode: Identifiable {
    struct Amount {
        // Even Int.max entries of Int64.max bytes fit, so a fold keeps its true area and hatch ratio.
        var bytes: Int128
        var lowerBound = false
        var upperBound: Bool

        init(_ measure: Measure = .bytes(0), upperBound: Bool = false) {
            bytes = Int128(measure.bytes ?? 0)
            if case .atLeast = measure { lowerBound = true }
            self.upperBound = upperBound && bytes > 0
        }

        static func sum(_ amounts: some Sequence<Amount>) -> Amount {
            var total = Amount()
            for amount in amounts {
                total.bytes += amount.bytes
                total.lowerBound = total.lowerBound || amount.lowerBound
                total.upperBound = total.upperBound || amount.upperBound
            }
            return total
        }

        var text: String {
            let lower = lowerBound || bytes > Int64.max
            if lower && upperBound { return "Mixed estimates" }
            return (lower ? "≥ " : upperBound ? "≤ " : "") + formatBytes(Int64(clamping: bytes))
        }
    }

    var id: String
    var label: String
    var disk: Amount
    var reclaimable = Amount()
    /// Hatching can combine host destinations. Descriptions keep them separate.
    var cleanup: [(Destination, Amount)] = []
    var color: Color
    /// How many entries the cell stands for (more than one for a "smaller" cell).
    var count = 1

    var weight: Double { Double(disk.bytes) }

    var summary: String {
        var text = "\(label), \(disk.text)"
        for (destination, amount) in cleanup {
            text += ", \(amount.text) " + (destination == .trash ? "to move to the Trash" : "of reclaimable space on your Mac")
        }
        return text
    }
}

/// A squarified treemap. Cells are buttons with their own accessibility labels; slivers
/// too small to label or click are folded into one "smaller" cell.
struct Treemap: View {
    let nodes: [TreemapNode]
    var selected: String?
    let onSelect: (String) -> Void

    var body: some View {
        GeometryReader { geo in
            let cells = Self.layout(Self.fold(nodes, area: geo.size.width * geo.size.height), in: CGRect(origin: .zero, size: geo.size))
            ZStack(alignment: .topLeading) {
                ForEach(cells, id: \.node.id) { cell in
                    let description = cell.node.summary + (cell.node.id == Self.smallerID ? ". See the table below." : "")
                    Group {
                        if cell.node.id == Self.smallerID {
                            // Not a control: the small entries are in the table below.
                            CellView(node: cell.node, size: cell.rect.size, isSelected: false)
                        } else {
                            Button { onSelect(cell.node.id) } label: {
                                CellView(node: cell.node, size: cell.rect.size, isSelected: cell.node.id == selected)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(cell.node.id == selected ? .isSelected : [])
                        }
                    }
                    .help(description)
                    .accessibilityLabel(description)
                    .frame(width: max(0, cell.rect.width - 2), height: max(0, cell.rect.height - 2))
                    .offset(x: cell.rect.minX + 1, y: cell.rect.minY + 1)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Treemap. The table below has the same data.")
    }

    static let smallerID = "__smaller"

    static func smaller(_ count: Int, disk: TreemapNode.Amount, reclaimable: TreemapNode.Amount = .init()) -> TreemapNode {
        TreemapNode(id: smallerID, label: "\(count.formatted()) smaller", disk: disk, reclaimable: reclaimable, color: .gray, count: count)
    }

    /// Folds nodes that would be smaller than about 40×40 points into one cell.
    static func fold(_ nodes: [TreemapNode], area: Double) -> [TreemapNode] {
        let live = nodes.filter { $0.disk.bytes > 0 }
        let total = live.reduce(0.0) { $0 + $1.weight }
        guard total > 0, area > 0 else { return [] }
        // One pass each way: a folder can have a hundred thousand entries.
        let threshold = total * 1_600 / area
        // A "smaller" cell passed in joins the folded one, so there's only ever one.
        let isSmall = { (n: TreemapNode) in n.weight < threshold || n.id == smallerID }
        let small = live.filter(isSmall)
        guard small.count > 1 else { return live }
        let count = small.reduce(0) { $0 + $1.count }
        return live.filter { !isSmall($0) }
            + [smaller(count, disk: .sum(small.lazy.map(\.disk)), reclaimable: .sum(small.lazy.map(\.reclaimable)))]
    }

    /// Squarified layout (Bruls, Huizing, van Wijk).
    static func layout(_ nodes: [TreemapNode], in rect: CGRect) -> [(node: TreemapNode, rect: CGRect)] {
        let total = nodes.reduce(0.0) { $0 + $1.weight }
        guard total > 0, rect.width > 0, rect.height > 0 else { return [] }
        let scale = rect.width * rect.height / total
        var items = nodes.sorted { $0.disk.bytes > $1.disk.bytes }.map { ($0, $0.weight * scale) }
        var out: [(TreemapNode, CGRect)] = []
        var free = rect, row: [(TreemapNode, Double)] = []

        func worst(_ r: [(TreemapNode, Double)], _ side: Double) -> Double {
            guard !r.isEmpty else { return .infinity }
            let s = r.map(\.1).reduce(0, +), mx = r.map(\.1).max()!, mn = r.map(\.1).min()!
            return max(side * side * mx / (s * s), s * s / (side * side * mn))
        }
        func place(_ r: [(TreemapNode, Double)]) {
            guard free.width > 0, free.height > 0 else { return }
            let s = r.map(\.1).reduce(0, +)
            if free.width >= free.height {
                let w = s / free.height
                var y = free.minY
                for (n, a) in r { out.append((n, CGRect(x: free.minX, y: y, width: w, height: a / w))); y += a / w }
                free = CGRect(x: free.minX + w, y: free.minY, width: free.width - w, height: free.height)
            } else {
                let h = s / free.width
                var x = free.minX
                for (n, a) in r { out.append((n, CGRect(x: x, y: free.minY, width: a / h, height: h))); x += a / h }
                free = CGRect(x: free.minX, y: free.minY + h, width: free.width, height: free.height - h)
            }
        }
        while !items.isEmpty {
            let side = min(free.width, free.height)
            if row.isEmpty || worst(row + [items[0]], side) <= worst(row, side) { row.append(items.removeFirst()) } else { place(row); row = [] }
        }
        if !row.isEmpty { place(row) }
        return out
    }

    struct CellView: View {
        let node: TreemapNode
        let size: CGSize
        let isSelected: Bool

        var body: some View {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 4).fill(node.color)
                if node.reclaimable.bytes > 0 {
                    // Hatched band for the reclaimable share, anchored to the bottom.
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Hatch().fill(.white.opacity(0.45)).frame(height: size.height * min(1, Double(node.reclaimable.bytes) / node.weight))
                    }.clipShape(RoundedRectangle(cornerRadius: 4))
                }
                if size.width > 74, size.height > 40 {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(node.label).fontWeight(.semibold).lineLimit(1)
                        Text(node.disk.text).font(.caption).monospacedDigit()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                    .padding(5)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(isSelected ? Color.primary : .clear, lineWidth: 2))
            .contentShape(Rectangle())
        }
    }

    struct Hatch: Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            var x = -rect.height
            while x < rect.width {
                p.move(to: CGPoint(x: x, y: rect.maxY)); p.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
                p.addLine(to: CGPoint(x: x + rect.height + 3, y: rect.minY)); p.addLine(to: CGPoint(x: x + 3, y: rect.maxY))
                x += 7
            }
            return p
        }
    }
}

// MARK: - Target list

/// Exactly what a step removes: filterable, shown in full on request, exportable.
struct TargetList: View {
    let targets: [Target]
    let unit: String
    @State private var filter = ""
    @State private var showAll = false
    @State private var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("Filter \(plural(targets.count, unit))", text: $filter).textFieldStyle(.roundedBorder)
            // Source indices stay stable across filters even when distinct path spellings compare equal.
            let filtered = filter.isEmpty ? nil : targets.indices.filter { targets[$0].id.localizedCaseInsensitiveContains(filter) }
            let count = filtered?.count ?? targets.count
            let limit = showAll ? count : 300
            let shown = (0..<min(limit, count)).lazy.map { filtered?[$0] ?? $0 }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(shown, id: \.self) { i in
                        let t = targets[i]
                        HStack {
                            Text(t.id).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                                .help(t.id)
                                .contextMenu {
                                    Button("Copy Path") { copyToPasteboard(t.id) }
                                    Button("Reveal in Finder") { revealInFinder(t.id) }
                                }
                            Spacer()
                            if let b = t.bytes { Text(formatBytes(b)).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                        }
                    }
                    if count == 0 { Text("Nothing matches “\(filter)”.").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .frame(maxHeight: 160)
            HStack(spacing: 12) {
                if count > shown.count {
                    Button("Show all \(plural(count, filter.isEmpty ? unit : "match", filter.isEmpty ? nil : "matches"))") { showAll = true }.buttonStyle(.link)
                }
                Button("Export list…") { export() }.buttonStyle(.link)
                Text("Export always writes all \(plural(targets.count, unit)).").font(.caption).foregroundStyle(.secondary)
            }.font(.caption)
        }
        .padding(8)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
        .alert("The list couldn't be exported", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK") { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "macstorage-\(unit.replacingOccurrences(of: " ", with: "-"))s.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try targets.map { [$0.id, $0.bytes.map(formatBytes) ?? ""].joined(separator: "\t") }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            exportError = error.localizedDescription
        }
    }
}

func revealInFinder(_ path: String?) {
    guard let path else { return }
    let expanded = path.hasPrefix("~") ? NSHomeDirectory() + path.dropFirst() : path
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: expanded)])
}

func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
