import StorageCore
import SwiftUI

struct OverviewView: View {
    let model: AppModel

    var body: some View {
        if let s = model.snapshot, let acc = model.accounting {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    hero(s)
                    if s.disk.isValid {
                        DiskBar(snapshot: s, accounting: acc)
                    }
                    HStack(alignment: .top, spacing: 12) {
                        TierTile(tier: .safe, accounting: acc) { model.section = .cleanup }
                        TierTile(tier: .probablySafe, accounting: acc, action: nil)
                        Tile(title: { TierBadge(tier: .review) }, value: acc.reviewOnDisk?.sizeText ?? "None listed", unit: "on this Mac",
                             note: "Excludes data inside VMs. You decide what goes.")
                        let unattributed = acc.unattributedOnDisk
                        Tile(title: { Text(s.isPartial ? "Not scanned or attributed yet" : "Not attributed yet") },
                             value: unattributed.map(formatBytes) ?? "Not measured", unit: unattributed == nil ? "" : "on disk",
                             note: attributionNote(s),
                             link: ("See scan coverage", { model.section = .coverage }))
                    }
                    sinceLastScan
                    Text("Biggest owners").font(.headline)
                    OwnerRanking(model: model, snapshot: s, accounting: acc)
                    Text("The solid part of each bar estimates what Mac tools could remove or the app could move to the Trash. It covers Safe and Probably safe items. Items in the Trash still take space until deleted. The bars exclude cleanup inside VMs because that space may stay in the VM's disk file. On disk counts hard links once per folder measured. Each APFS clone includes shared blocks, shown in the item details.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(20)
            }
        }
    }

    @ViewBuilder private var sinceLastScan: some View {
        let pair = model.latestComparison
        if model.isFirstSavedScan || pair != nil {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Since the last scan").font(.headline).accessibilityAddTraits(.isHeader)
                    if let pair {
                        Text("\(pair.earlierLabel) to \(pair.laterLabel)").font(.callout)
                        Spacer()
                        Button("Compare scans", action: model.compareScans)
                            .buttonStyle(.link).fixedSize()
                            .snapshotMarker("scan-compare", evidence: .comparison(pair.earlier.date, pair.later.date))
                    }
                }
                if let pair {
                    let digest = pair.digest
                    let disk = Text(pair.diskText).font(.title3.weight(.semibold))
                    if pair.diskDelta == nil { disk.snapshotMarker("scan-disk-gap") } else { disk }
                    if let legacy = pair.legacyText {
                        Text(legacy).snapshotMarker("scan-legacy")
                    } else if let empty = digest.emptyText {
                        Text(empty)
                    }
                    ForEach(digest.findings) { finding in
                        let row = Text(finding.text)
                        if finding.id == digest.findings.first?.id, pair.diskDelta != nil, pair.legacyText == nil {
                            row.snapshotMarker("scan-digest", evidence: .digest(pair.earlier.date, pair.later.date, pair.diskDelta, digest))
                        } else { row }
                    }
                    if let overflow = digest.overflowText { Text(overflow).font(.callout) }
                    if let gaps = digest.gapText { Text(gaps).font(.callout) }
                } else {
                    Text(ScanDigest.firstScanText).snapshotMarker("scan-first")
                }
            }
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
        }
    }

    private func attributionNote(_ s: Snapshot) -> String {
        guard s.disk.isValid else { return "This scan has no reliable disk capacity reading." }
        let otherVolumes = " This includes other volumes because the Data volume reading was missing or inconsistent."
        if s.isPartial {
            let areas = s.unfinishedAreas.filter { $0 != "Folder sizes" }
            return "Includes " + (areas.isEmpty ? "folders this stopped scan didn't size" : "what this stopped scan didn't reach (\(areas.joined(separator: ", ")))")
                + (model.fullDiskAccess || model.demo ? ", and anything outside your home folder." : ", folders macOS hides without Full Disk Access, and anything outside your home folder.")
                + (s.unattributed == nil ? otherVolumes : "")
        }
        if s.unattributed == nil { return "Everything no owner accounts for." + otherVolumes }
        return model.fullDiskAccess || model.demo
            ? "Mostly outside your home folder (/Applications, /Library, /private), which this scan didn't measure, and local snapshots."
            : "Folders macOS hides without Full Disk Access, plus places outside your home folder this scan didn't measure."
    }

    /// Disk figures as the scan measured them, dated so they aren't read as current.
    private func hero(_ s: Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if s.disk.isValid {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(formatBytes(s.disk.used)).font(.system(size: 34, weight: .semibold)).monospacedDigit()
                    Text("used of \(formatBytes(s.disk.total))").foregroundStyle(.secondary)
                    let purgeable = s.disk.purgeable > 0 && s.disk.purgeable <= s.disk.used
                        ? ", plus \(formatBytes(s.disk.purgeable)) macOS can purge on its own" : ""
                    Text("· \(formatBytes(s.disk.free)) free\(purgeable)").foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if let f = model.scanForecast {
                        Button(forecastText(f)) { model.section = .history }.buttonStyle(.link)
                    }
                }
            } else {
                Text("Disk usage unavailable").font(.title2.weight(.semibold))
            }
            Text("As of the scan on \(s.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct DiskBar: View {
    let snapshot: Snapshot
    let accounting: Accounting

    var body: some View {
        // Scaled to the disk's capacity; the segments add up to it.
        let segments: [(String, DiskSegment, Color)] = accounting.diskSegments.filter { $0.bytes > 0 || $0.kind != nil }.map { s in
            (s.id == "unattributed" && snapshot.isPartial ? "Not scanned or attributed yet" : s.label, s,
             s.kind?.color ?? (s.id == "free" ? .clear : s.id == "other" ? .secondary.opacity(0.2) : .secondary.opacity(0.4)))
        }
        let total = max(Double(snapshot.disk.total), segments.reduce(0.0) { $0 + Double($1.1.bytes) })
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(segments, id: \.0) { name, value, color in
                        RoundedRectangle(cornerRadius: 3).fill(color)
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.quaternary, lineWidth: color == .clear ? 1 : 0))
                            .frame(width: max(0, geo.size.width * Double(value.bytes) / max(total, 1) - 2))
                            .help("\(name): \(value.bytesText)")
                    }
                }
            }
            .frame(height: 28)
            .accessibilityElement()
            .accessibilityLabel("Disk usage: " + segments.map { "\($0.0) \($0.1.bytesText)" }.joined(separator: ", "))
            // Wraps at narrow widths instead of clipping.
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(segments, id: \.0) { name, value, color in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(color).overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(.quaternary)).frame(width: 10, height: 10)
                        Text(name).foregroundStyle(.secondary)
                        Text(value.bytesText).fontWeight(.semibold).monospacedDigit()
                    }
                }
            }
            .font(.callout)
        }
    }
}

struct Tile<Title: View>: View {
    @ViewBuilder var title: Title
    var value: String
    var unit: String
    var secondary: String? = nil
    var note: String
    var link: (String, () -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            title
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.title2.weight(.semibold)).monospacedDigit().layoutPriority(1)
                Text(unit).foregroundStyle(.secondary)
            }
            if let secondary { Text(secondary).font(.callout.weight(.medium)).monospacedDigit() }
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let link { Button(link.0, action: link.1).buttonStyle(.link).font(.caption) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }
}

/// Safe and Probably safe: Mac tools and the Trash at the same weight, container VMs apart.
struct TierTile: View {
    let tier: Tier
    let accounting: Accounting
    let action: (() -> Void)?

    var body: some View {
        let r = accounting.reclaimable(tier: tier)
        let userRun = accounting.userRunItems(tier: tier).count
        let unmeasured = accounting.unmeasuredCount(tier: tier)
        // Lead with the largest destination; the others follow, never added to it.
        let order = r.visibleDestinations.sorted { r[$0] > r[$1] }
        let phrase: [Destination: String] = [.mac: "by Mac tools", .trash: "to move to the Trash", .containerDisk: "inside container VMs"]
        let extras = (userRun > 0 ? " \(plural(userRun, "item")) you run yourself." : "") + (unmeasured > 0 ? " \(unmeasured) not measured yet." : "")
        if let first = order.first ?? Destination.allCases.first(where: { r.byDestination[$0] != nil }) {
            Tile(title: { TierBadge(tier: tier) }, value: r.text(first), unit: phrase[first]!,
                 secondary: order.count > 1 ? "+ \(r.text(order[1])) \(phrase[order[1]]!)" : nil,
                 note: (order.count > 2 ? "+ \(r.text(order[2])) \(phrase[order[2]]!)." : "") + extras,
                 link: action.map { ("Review cleanup", $0) })
        } else {
            Tile(title: { TierBadge(tier: tier) }, value: "Nothing", unit: "for the app to clean", note: "No item in this tier is left for a cleanup." + extras)
        }
    }
}

/// Return or a double-click opens the owner, like any macOS table.
struct OwnerRanking: View {
    let model: AppModel
    let snapshot: Snapshot
    let accounting: Accounting
    @State private var selection: Owner.ID?

    var body: some View {
        let top = Array(snapshot.owners.sorted { $0.hostOnDisk > $1.hostOnDisk }.prefix(12))
        let maxValue = Double(max(top.first?.hostOnDisk ?? 1, 1))
        Table(top, selection: $selection) {
            TableColumn("Owner") { o in
                Label { Text(o.name) } icon: { RoundedRectangle(cornerRadius: 2).fill(o.kind.color).frame(width: 8, height: 8) }
            }
            TableColumn("Kind") { o in Text(o.kind.label).foregroundStyle(.secondary) }.width(130)
            TableColumn("On disk") { o in MeasureText(measure: o.onDiskMeasure) }.width(80)
            TableColumn("") { o in
                let r = min(o.hostOnDisk, accounting.reclaimable(owner: o).onHost ?? o.hostOnDisk)
                GeometryReader { g in
                    HStack(spacing: 1) {
                        Rectangle().fill(o.kind.color).frame(width: g.size.width * Double(r) / maxValue)
                        Rectangle().fill(o.kind.color.opacity(0.35)).frame(width: g.size.width * Double(max(0, o.hostOnDisk - r)) / maxValue)
                    }
                }.frame(height: 10).accessibilityHidden(true)
            }
            TableColumn("Reclaimable") { o in ReclaimableText(label: accounting.reclaimableLabel(owner: o)) }.width(170)
        }
        .frame(height: CGFloat(top.count) * 26 + 32)
        .contextMenu(forSelectionType: Owner.ID.self) { _ in } primaryAction: { ids in
            if let id = ids.first { model.show(owner: id) }
        }
    }
}
