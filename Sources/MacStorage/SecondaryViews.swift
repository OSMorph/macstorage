import Charts
import StorageCore
import StorageMac
import SwiftUI

struct FoldersView: View {
    @Bindable var model: AppModel
    @State private var order = [KeyPathComparator(\FolderEntry.sortBytes, order: .reverse)]
    @State private var filter = ""

    /// The table shows this many entries at most, the largest first: a folder can hold a
    /// hundred thousand.
    static let rowLimit = 2_000

    var body: some View {
        if let s = model.snapshot {
            let level = model.folderLevel(model.folderPath)
            let entries = level?.entries ?? []
            // An exact name comes first, so it's listed however many others match.
            let all = filter.isEmpty ? entries
                : entries.filter { $0.name.localizedCaseInsensitiveCompare(filter) == .orderedSame }
                + entries.filter { $0.name.localizedCaseInsensitiveContains(filter) && $0.name.localizedCaseInsensitiveCompare(filter) != .orderedSame }
            // Entries come largest first, so the limit keeps the largest without sorting them all.
            let rows = Array(all.prefix(Self.rowLimit)).sorted(using: order)
            HSplitView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        breadcrumbs
                        Spacer()
                        TextField("Filter by name", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                    }
                    Text("Select a folder to see its owners; double-click or Return opens it.").font(.caption).foregroundStyle(.secondary)
                    if s.folders[model.folderPath] == nil, let level {
                        levelStatus(level)
                    }
                    Treemap(nodes: treemapNodes(all), selected: model.selectedFolder) { model.selectedFolder = $0 }
                        .frame(height: 260)
                    if entries.isEmpty, level?.isMeasuring != true, level?.problem == nil {
                        Callout(s.isPartial && model.folderPath == "~" ? "Folder sizes weren't measured: the scan stopped before they were." : "Nothing here takes space.")
                    } else if all.isEmpty, !filter.isEmpty {
                        Callout("Nothing here matches “\(filter)”.")
                    }
                    Table(rows, selection: $model.selectedFolder, sortOrder: $order) {
                        TableColumn("Name", value: \.name) { r in
                            Label(r.name, systemImage: model.isFolder(r) ? "folder" : "doc")
                        }
                        TableColumn("Mostly", value: \.kind.label) { r in Text(r.bytes == nil ? "Unknown" : r.kind.label).foregroundStyle(.secondary) }.width(140)
                        TableColumn("On disk", value: \.sortBytes) { r in
                            if r.bytes == 0, r.isPartial {
                                Text("Couldn't be read").foregroundStyle(.secondary)
                            } else if let b = r.bytes {
                                HStack(spacing: 4) { Text(formatBytes(b)).monospacedDigit(); if r.isPartial { Text("partial").font(.caption2).foregroundStyle(.secondary) } }
                            } else {
                                Text(model.fullDiskAccess || model.demo ? "Not read by the scan" : "Needs Full Disk Access").foregroundStyle(.secondary)
                            }
                        }.width(170)
                    }
                    .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                        if let id = ids.first, let row = rows.first(where: { $0.name == id }), model.canOpen(row) {
                            model.openFolder(model.folderPath + "/" + id)
                        }
                    }
                    if all.count > rows.count {
                        let rest = all.count - rows.count
                        Text(filter.isEmpty
                             ? "The \(Self.rowLimit.formatted()) largest are listed; \(rest.formatted()) smaller ones aren't. Filter by name to find one."
                             : "\(Self.rowLimit.formatted()) matches are listed, exact names first; \(rest.formatted()) more match. Type more of the name.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(16).frame(minWidth: 480)
                .onChange(of: model.folderPath) { filter = "" }
                FolderDetail(model: model, snapshot: s, folder: rows.first { $0.name == model.selectedFolder })
                    .frame(minWidth: 280, idealWidth: 320)
            }
        }
    }

    /// The largest 200 entries, and the rest as one cell: the treemap folds slivers anyway.
    private func treemapNodes(_ entries: [FolderEntry]) -> [TreemapNode] {
        func amount(_ entry: FolderEntry) -> TreemapNode.Amount {
            let bytes = entry.bytes ?? 0
            return .init(entry.isPartial ? .atLeast(bytes) : .bytes(bytes))
        }
        let sized = entries.filter { ($0.bytes ?? 0) > 0 }
        let nodes = sized.prefix(200).map { TreemapNode(id: $0.name, label: $0.name, disk: amount($0), color: $0.kind.color) }
        let rest = sized.dropFirst(200)
        guard !rest.isEmpty else { return nodes }
        return nodes + [Treemap.smaller(rest.count, disk: .sum(rest.lazy.map(amount)))]
    }

    /// Home › Library › Caches: every folder above this one opens with a click.
    private var breadcrumbs: some View {
        let parts = model.folderPath.split(separator: "/").map(String.init)
        return HStack(spacing: 4) {
            ForEach(parts.indices, id: \.self) { i in
                let name = i == 0 ? "Home" : parts[i]
                if i > 0 { Image(systemName: "chevron.right").foregroundStyle(.tertiary).accessibilityHidden(true) }
                if i == parts.count - 1 {
                    Text(name)
                } else {
                    Button(name) { model.openFolder(parts[...i].joined(separator: "/")) }.buttonStyle(.link)
                }
            }
        }
    }

    /// For a level measured after the scan: progress, or why it wasn't listed.
    @ViewBuilder private func levelStatus(_ level: FolderLevel) -> some View {
        switch level.problem {
        case .needsFullDiskAccess?:
            Callout("macOS protects this folder: the app reads it only with Full Disk Access.") {
                Button("Open Privacy & Security…", action: FullDiskAccess.openSettings).buttonStyle(.link)
            }
        case .throughLink?:
            Callout("This folder is reached through a link now. The app doesn't follow links; scan again to see where things are.")
        case .notAFolder?:
            Callout("This isn't a folder anymore. Scan again to see what's here now.")
        case .otherVolume?:
            Callout("This is another volume. The app measures the startup disk only.")
        case .unreadable?:
            Callout("macOS didn't let the app list this folder.")
        case nil where level.isMeasuring:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(level.listing ? "Listing this folder…" : "Measured \(level.measured.formatted()) of \(level.total.formatted())…").foregroundStyle(.secondary)
            }
        case nil:
            Text("Measured when you opened it, after the scan. Owners are matched to the scan's items.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension FolderEntry {
    /// For sorting: unknown sizes last.
    var sortBytes: Int64 { bytes ?? -1 }
}

struct FolderDetail: View {
    let model: AppModel
    let snapshot: Snapshot
    let folder: FolderEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let f = folder {
                Text(f.name).font(.title3.weight(.semibold))
                Text("\(model.folderPath)/\(f.name)").font(.caption).foregroundStyle(.secondary)
                if let b = f.bytes {
                    let (shares, attributed) = snapshot.folderAttribution(f, in: model.folderPath, using: model.savedFolders)
                    HStack {
                        SizeBox(value: Text(formatBytes(b)), caption: f.isPartial ? "on disk, at least (some folders inside couldn't be read)" : "on disk")
                        SizeBox(value: Text(attributed.sizeText), caption: "attributed to owners")
                    }
                    ForEach(shares, id: \.ownerID) { share in
                        if let o = snapshot.owner(share.ownerID) {
                            HStack {
                                Button(o.name) { model.show(owner: o.id) }.buttonStyle(.link)
                                Spacer()
                                Text(formatBytes(share.bytes)).monospacedDigit()
                            }
                        }
                    }
                    if shares.isEmpty, attributed == .bytes(0) {
                        let detail = snapshot.disk.isValid ? " It counts as personal files or “Not attributed yet”." : ""
                        Callout("No owner claims this \(model.isFolder(f) ? "folder" : "file")." + detail)
                    }
                    HStack {
                        Button("Reveal in Finder") { revealInFinder("\(model.folderPath)/\(f.name)") }
                        if model.canOpen(f) { Button("Open") { model.openFolder(model.folderPath + "/" + f.name) } }
                    }
                    if model.demo, !model.canOpen(f), model.isFolder(f) {
                        Text("Sample data has no levels below this one.").font(.caption).foregroundStyle(.secondary)
                    }
                } else if model.canOpen(f) {
                    // Protected when the scan ran; readable now that Full Disk Access is on.
                    Callout("The scan couldn't read this folder. Open it to measure it now.")
                    Button("Open") { model.openFolder(model.folderPath + "/" + f.name) }
                } else {
                    let detail = snapshot.disk.isValid ? ", so its size is part of “Not attributed yet”." : "."
                    Callout("macOS doesn't let the app read this folder without Full Disk Access" + detail)
                    Button("Open Privacy & Security…", action: FullDiskAccess.openSettings)
                }
            } else {
                Text(model.folderPath == "~" ? "Home folder" : model.folderPath).font(.title3.weight(.semibold))
                Callout("Select a folder to see which owners hold space in it.")
            }
            Spacer()
        }
        .padding(16)
    }
}

struct HistoryView: View {
    @Bindable var model: AppModel
    @State private var ownerSeries: String?

    var body: some View {
        let h = model.history
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if h.hasComparison {
                        comparison(h)
                    } else {
                        VStack(spacing: 6) {
                            Text(h.scans.isEmpty ? "No saved scans yet" : ScanDigest.firstScanText).font(.headline)
                            Text("A forecast needs at least four weeks of disk readings.").foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity).padding(28)
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4])).foregroundStyle(.quaternary))
                    }
                    CleanupsLog(model: model, scroll: proxy)
                }
                .padding(20)
                .id("history-top")
            }
        }
    }

    @ViewBuilder
    private func comparison(_ h: History) -> some View {
        let pickers = Group {
            scanPicker("Compare", selection: $model.scanFrom, scans: h.scans)
                .accessibilityLabel("First scan to compare")
            scanPicker("with", selection: $model.scanTo, scans: h.scans)
                .accessibilityLabel("Second scan to compare")
        }
        ViewThatFits(in: .horizontal) {
            HStack { pickers }.fixedSize()
            VStack(alignment: .leading) { pickers }
        }
        if let pair = model.historyComparison {
            VStack(alignment: .leading, spacing: 4) {
                Text(pair.diskText).font(.title.weight(.semibold)).monospacedDigit()
                    .accessibilityAddTraits(.isHeader)
                Text("\(pair.earlierLabel) → \(pair.laterLabel)").foregroundStyle(.secondary)
                if let legacy = pair.legacyText { Text(legacy) }
                let details = [pair.digest.emptyText, pair.digest.gapText].compactMap { $0 }.joined(separator: " · ")
                if !details.isEmpty {
                    let summary = Text(details).foregroundStyle(.secondary)
                    if pair.diskDelta == nil, pair.digest.emptyText != nil {
                        summary.snapshotMarker("scan-incomparable")
                    } else { summary }
                }
            }
            .snapshotMarker("scan-history", evidence: .comparison(pair.earlier.date, pair.later.date))
        } else {
            Text(model.scanFrom == model.scanTo ? "Choose two different scans."
                 : "More than one scan was saved at the same time. Choose two scans with unique times.")
                .font(.headline)
        }
        if let f = model.scanForecast {
            Text("Disk forecast · \(forecastText(f)), based on \(f.basedOn.lowerBound.formatted(date: .abbreviated, time: .omitted)) to \(f.basedOn.upperBound.formatted(date: .abbreviated, time: .omitted)).")
                .foregroundStyle(.secondary)
        }
        let names = h.scans.reduce(into: [String: String]()) { $0.merge($1.names) { _, latest in latest } }
        let missingOwner = ownerSeries.map { names[$0] == nil } ?? false
        let series = missingOwner ? Binding<String?>.constant(nil) : $ownerSeries
        HStack {
            Picker("Space used by", selection: series) {
                Text("the whole disk").tag(String?.none)
                ForEach(names.keys.sorted(), id: \.self) { id in Text(names[id] ?? "Unknown owner").tag(String?.some(id)) }
            }
            .frame(maxWidth: 300)
            .onChange(of: missingOwner, initial: true) {
                if missingOwner { ownerSeries = nil }
            }
            .onAppear {
                // Seed the same picker the user operates for the screenshot tour.
                if SnapshotTour.isActive, let id = model.selectedOwnerID, names[id] != nil { ownerSeries = id }
            }
            Spacer()
            Text("All saved scans · Lines break at gaps or changes in what was measured.")
                .font(.caption).foregroundStyle(.secondary)
        }
        chart(h, ownerID: series.wrappedValue)
        if let pair = model.historyComparison {
            evidence(pair)
        }
    }

    private func scanPicker(_ title: String, selection: Binding<Int>, scans: [ScanSummary]) -> some View {
        // The UTC offset distinguishes repeated local hours. The number distinguishes even tied saves.
        let style = Date.FormatStyle(date: .abbreviated, time: .standard).timeZone(.localizedGMT(.short))
        return Picker(title, selection: selection) {
            ForEach(scans.indices, id: \.self) { i in
                Text("\(i + 1) · \(scans[i].date.formatted(style))").tag(i)
            }
        }
    }

    @ViewBuilder
    private func chart(_ h: History, ownerID: String?, miniature: Bool = false) -> some View {
        let points = h.series(ownerID: ownerID)
        if let first = h.scans.first, let last = h.scans.last, first.date < last.date, !points.isEmpty {
            let from = model.scanFrom, to = model.scanTo
            let plot = Chart(points, id: \.index) { p in
                let date = h.scans[p.index].date
                let gb = Double(p.value) / 1e9
                if !p.isAlone {
                    LineMark(x: .value("Scan", date), y: .value("GB", gb), series: .value("Segment", p.segment))
                }
                if p.isAlone || (!miniature && (p.index == from || p.index == to)) {
                    PointMark(x: .value("Scan", date), y: .value("GB", gb)).symbolSize(miniature ? 12 : 40)
                }
            }
            .chartXScale(domain: first.date...last.date)
            if miniature {
                plot.chartXAxis(.hidden).chartYAxis(.hidden)
            } else {
                let main = plot.chartYAxisLabel("GB used").frame(height: 180)
                if ownerID == "go", points.first?.segment != points.last?.segment {
                    main.snapshotMarker("scan-owner-gap")
                } else { main }
            }
        } else {
            Text(miniature ? "—" : "No exact readings with unique scan times to plot.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func evidence(_ pair: ScanComparison) -> some View {
        let owners = Dictionary(uniqueKeysWithValues: pair.owners.map { ($0.id, $0.name) })
        if !pair.owners.isEmpty {
            changes(pair, owners: owners, items: false)
        }
        if !pair.notes.isEmpty {
            let lines = noteLines(pair, owners: owners)
            VStack(alignment: .leading, spacing: 6) {
                Text("During this interval").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(pair.notes.indices, id: \.self) { i in
                    let line = Text(lines[i]).fixedSize(horizontal: false, vertical: true)
                    if pair.notes[i].itemID == "go/goBuildCache" {
                        line.snapshotMarker("scan-event", evidence: .event(pair.notes[i]))
                    } else { line }
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
        if !pair.itemChanges.isEmpty {
            Text("Items that changed most").font(.headline).accessibilityAddTraits(.isHeader)
            changes(pair, owners: owners, items: true)
        }
    }

    private func noteLines(_ pair: ScanComparison, owners: [String: String]) -> [String] {
        let sameYear = Calendar.current.isDate(pair.earlier.date, equalTo: pair.later.date, toGranularity: .year)
        var lines = pair.notes.map { note in
            let owner = owners[note.ownerID] ?? "Unknown owner"
            let line = "\(owner) · \(note.text)"
            // Only cleanup notes already include their day and month.
            if note.itemID == nil { return "\(note.date.formatted(date: .abbreviated, time: .standard)) · \(line)" }
            return sameYear ? line : "\(line) \(note.date.formatted(.dateTime.year()))"
        }
        let groups = Dictionary(grouping: lines.indices) { lines[$0] }
        for indices in groups.values where indices.count > 1 {
            var time = Date.FormatStyle(date: .omitted, time: .standard)
            let offsets = Set(indices.map { TimeZone.current.secondsFromGMT(for: pair.notes[$0].date) })
            if offsets.count > 1 { time = time.timeZone(.localizedGMT(.short)) }
            for i in indices { lines[i] += " · \(pair.notes[i].date.formatted(time))" }
        }
        return lines
    }

    // Wrapping columns keep the dates and precision qualifications visible at the minimum window size.
    private func changes(_ pair: ScanComparison, owners: [String: String], items: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                cell(items ? "Item category" : "Owner")
                cell(pair.earlierLabel)
                cell(pair.laterLabel)
                cell("Change")
                if !items { Text("All scans").frame(width: 90) }
            }
            .font(.caption.weight(.semibold))
            Divider()
            ForEach(items ? pair.itemChanges : pair.owners) { row in
                let owner = owners[row.ownerID] ?? "Unknown owner"
                let name = items && owner != row.name ? "\(owner) · \(row.name)" : row.name
                let change = if case .exact = row.before, case .exact = row.after { row.changeText } else { "" }
                let line = HStack(spacing: 12) {
                    cell(name).fontWeight(.medium)
                    cell(row.before.text)
                    cell(row.after.text)
                    cell(change.isEmpty ? "—" : change)
                    if !items {
                        chart(model.history, ownerID: row.id, miniature: true)
                            .frame(width: 90, height: 20).accessibilityHidden(true)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(name). \(pair.earlierLabel), \(row.before.text). \(pair.laterLabel), \(row.after.text). \(change)")
                if row.id == "node/npmCache", let delta = row.delta, delta != 0 {
                    line.snapshotMarker("scan-items", evidence: .item(pair.earlier.date, pair.later.date, row))
                } else { line }
            }
        }
        .monospacedDigit()
    }

    private func cell(_ text: String) -> some View {
        Text(text).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Cache observations and every cleanup run, with its receipt. Shown in every History state.
struct CleanupsLog: View {
    @Bindable var model: AppModel
    let scroll: ScrollViewProxy
    @State private var expandedCaches: Set<String> = []
    @State private var open: Set<UUID> = []
    /// Only the latest request may scroll after layout or receipt loading.
    private enum Reveal: Equatable { case cache(String), receipt(UUID) }
    @State private var revealing: Reveal?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let growth = model.cacheChanges.filter { $0.advice != nil }
            if !growth.isEmpty {
                Text("Caches that grew back").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(growth) { change in
                    DisclosureGroup(isExpanded: Binding(
                        get: { expandedCaches.contains(change.id) },
                        set: { if $0 { expandedCaches.insert(change.id) } else { expandedCaches.remove(change.id) } }
                    )) {
                        CacheIntervals(model: model, change: change)
                    } label: {
                        Text(change.headline ?? change.name).monospacedDigit()
                    }
                    .id(change.id)
                }
            }
            let other = model.cacheChanges.filter { $0.advice == nil }
            if !other.isEmpty {
                Text("Cache changes").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(other) { change in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(change.name).fontWeight(.medium)
                        CacheIntervals(model: model, change: change)
                    }
                    .id(change.id)
                }
            }
            if !model.history.runs.isEmpty {
                Text("Cleanups").font(.headline)
                ForEach(model.history.runs) { run in
                    VStack(alignment: .leading, spacing: 6) {
                        let summary = row(run)
                        if run.id == model.history.runs.first?.id {
                            summary.snapshotMarker("scan-latest-run", evidence: .run(run.id))
                        } else { summary }
                        if open.contains(run.id) {
                            ReceiptView(model: model, run: run) {
                                guard revealing == .receipt(run.id) else { return }
                                revealing = nil
                                scroll.scrollTo(run.id, anchor: .top)
                            }
                        }
                    }
                    .id(run.id)
                    Divider()
                }
            }
        }
        // A link can arrive while History is already showing, even for an open row.
        .onChange(of: model.openComparison, initial: true) {
            guard model.openComparison else { return }
            model.openComparison = false
            revealing = nil
            scroll.scrollTo("history-top", anchor: .top)
        }
        .onChange(of: model.openCacheID, initial: true) {
            guard let id = model.openCacheID else { return }
            model.openCacheID = nil
            guard model.cacheChanges.contains(where: { $0.id == id }) else { return }
            revealing = .cache(id)
            expandedCaches.insert(id)
            Task { @MainActor in
                guard revealing == .cache(id) else { return }
                revealing = nil
                scroll.scrollTo(id, anchor: .center)
            }
        }
        .onChange(of: model.openRunID, initial: true) { reveal() }
    }

    /// The run alone: its outcome, free space read before and after it, and each destination.
    /// Later deletions from the Trash are other intervals, so they're only counted here.
    private func row(_ run: RunRecord) -> some View {
        let s = run.summary
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(readingInterval(run)).fontWeight(.medium)
                Text(s.outcome).foregroundStyle(.secondary)
                Spacer()
                Button(open.contains(run.id) ? "Hide receipt" : "View receipt") { toggle(run.id) }.buttonStyle(.link)
            }
            Text([s.freeSpace.headline, s.freeSpace.readingsText].compactMap { $0 }.joined(separator: " · "))
            if let caveat = s.freeSpaceCaveat { Text(caveat).font(.caption).foregroundStyle(.secondary) }
            Text(s.columns.map { "\($0.title): \($0.amount)" }.joined(separator: " · ")).foregroundStyle(.secondary)
            if !run.trashDeletions.isEmpty {
                Text("See the receipt for \(plural(run.trashDeletions.count, "later Trash event")).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
    }

    private func reveal() {
        guard let id = model.openRunID else { return }
        model.openRunID = nil
        guard model.history.runs.contains(where: { $0.id == id }) else { return }
        open.insert(id)
        revealing = .receipt(id)
        // Once the row is laid out; again when its receipt has rendered (above).
        Task { @MainActor in
            guard revealing == .receipt(id) else { return }
            scroll.scrollTo(id, anchor: .top)
        }
    }

    private func toggle(_ id: UUID) { if open.contains(id) { open.remove(id) } else { open.insert(id) } }
}

private struct CacheIntervals: View {
    let model: AppModel
    let change: CacheChange

    var body: some View {
        let style = dateStyle
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Folder size on disk").fontWeight(.medium)
                Spacer()
                if case .atScan = change.intervals.last?.next {
                    Button("View cache") { model.show(owner: change.ownerID, item: change.id) }
                        .buttonStyle(.link).accessibilityLabel("View cache for \(change.name)")
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text("Cleanup")
                    Text("Before → after cleanup")
                    Text("Next observation")
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.primary)
                // Keep the run UUID as a scroll target only on the receipt below.
                ForEach(change.intervals, id: \.date) { interval in
                    let date = interval.date.formatted(style)
                    let before = formatBytes(interval.before), after = formatBytes(interval.after)
                    GridRow(alignment: .firstTextBaseline) {
                        Text(date)
                        Text("\(before) → \(after)")
                            .accessibilityLabel("Before cleanup, \(before). After cleanup, \(after).")
                        observation(interval.next, style: style)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("View receipt") { model.openRunID = interval.id }
                            .buttonStyle(.link).accessibilityLabel("View receipt for \(change.name), \(date)")
                    }
                }
            }
            if change.advice != nil {
                Text(Rules.cacheGrowthExplanation).font(.callout).foregroundStyle(.primary)
                    .snapshotMarker("cache-growth")
            }
        }
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private var dateStyle: Date.FormatStyle {
        let sameDay = change.intervals.contains { interval in
            switch interval.next {
            case .pending: false
            case .beforeCleanup(let date, _), .atScan(let date, _), .unmeasured(let date), .relocated(let date):
                Calendar.current.isDate(interval.date, inSameDayAs: date)
            }
        }
        return .init(date: .abbreviated, time: sameDay ? .standard : .omitted)
    }

    @ViewBuilder
    private func observation(_ next: CacheChange.Observation, style: Date.FormatStyle) -> some View {
        switch next {
        case .beforeCleanup(let date, let bytes), .atScan(let date, let bytes):
            let text = Text("\(date.formatted(style)), \(next.label) · \(formatBytes(bytes))")
            if change.intervals.count == 1 { text.snapshotMarker("cache-single") } else { text }
        case .pending:
            Text(next.label).snapshotMarker("cache-pending")
        case .unmeasured(let date):
            Text("\(date.formatted(style)) · \(next.label)").snapshotMarker("cache-unmeasured")
        case .relocated(let date):
            Text("\(date.formatted(style)) · \(next.label)")
        }
    }
}

/// A run's receipt, the same text as the saved file, read from the full record (History
/// keeps a compact copy). A record that only survives compact says so in its first lines.
struct ReceiptView: View {
    let model: AppModel
    let run: RunRecord
    /// Called once the text is shown.
    var onRendered: () -> Void = {}
    @State private var loaded: Loaded?

    /// What the text was built from: a later deletion from the Trash changes it. Cheap to
    /// compare, unlike the run with its target lists.
    struct Key: Equatable {
        var id: UUID
        var deletions: Int
        var compact: Bool
    }

    struct Loaded {
        var key: Key
        /// The text in pieces, so a receipt with tens of thousands of lines lays out only
        /// what's on screen.
        var chunks: [String]
        var partial: Bool
    }

    private var key: Key { Key(id: run.id, deletions: run.trashDeletions.count, compact: run.isCompact) }

    var body: some View {
        Group {
            // A receipt loaded for an earlier version of the run is never shown for this one.
            if let loaded, loaded.key == key {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(loaded.chunks.indices, id: \.self) { i in
                        Text(loaded.chunks[i]).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .snapshotMarker(loaded.partial ? "receipt-partial" : "receipt-open")
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading the receipt…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
        .task(id: key) {
            let key = key
            let full = await model.fullRun(run)
            let chunks = await Task.detached(priority: .userInitiated) { Self.chunks(Receipt.text(full)) }.value
            // Replaced by a newer load (the run changed or the receipt was closed).
            guard !Task.isCancelled else { return }
            loaded = Loaded(key: key, chunks: chunks, partial: full.isCompact)
            onRendered()
        }
    }

    nonisolated static func chunks(_ text: String, lines: Int = 200) -> [String] {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        return stride(from: 0, to: all.count, by: lines).map { all[$0..<min($0 + lines, all.count)].joined(separator: "\n") }
    }
}

struct CleanupView: View {
    @Bindable var model: AppModel

    var body: some View {
        if let s = model.snapshot, let plan = model.currentPlan {
            let acc = Accounting(s, cleaned: model.actedOn)   // only which items remain matters here
            VStack(spacing: 0) {
                List {
                    Text("Safe items are ticked for you. Probably-safe items start unticked. Review items only appear here once you've picked files in their details, and they only ever go to the Trash.")
                        .foregroundStyle(.secondary)
                    ForEach([Tier.safe, .probablySafe], id: \.self) { tier in
                        let items = s.owners.flatMap { o in o.items.filter { $0.tier == tier && $0.isAutomaticCleanup && !acc.cleaned.contains($0.id) }.map { (o, $0) } }
                        SwiftUI.Section {
                            ForEach(items, id: \.1.id) { owner, item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Toggle(isOn: Binding(get: { model.selected.contains(item.id) },
                                                         set: { on in if on { model.selected.insert(item.id) } else { model.selected.remove(item.id) } })) {
                                        HStack {
                                            VStack(alignment: .leading) {
                                                Text("\(owner.name) · \(item.name)")
                                                Text(commandText(item)).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                            Spacer()
                                            if model.cleanupState.partlyCleaned[item.id] != nil {
                                                Text("partly cleaned since this scan").font(.caption).foregroundStyle(.secondary)
                                            }
                                            Text(item.action.destination?.label ?? "").font(.caption).foregroundStyle(.secondary)
                                            HStack(spacing: 2) { if item.reclaimableIsUpperBound { Text("≤").accessibilityLabel("At most") }; MeasureText(measure: item.reclaimable) }
                                                .frame(width: 90, alignment: .trailing)
                                        }
                                    }
                                    .toggleStyle(.checkbox)
                                    CacheSuggestion(model: model, itemID: item.id, marker: "cleanup-growth")
                                }
                            }
                        } header: {
                            HStack {
                                TierBadge(tier: tier)
                                Text(plural(items.count, "item")).foregroundStyle(.secondary)
                                Spacer()
                                Button("Select all") { items.forEach { model.selected.insert($0.1.id) } }.buttonStyle(.link)
                                Button("Select none") { items.forEach { model.selected.remove($0.1.id) } }.buttonStyle(.link)
                            }
                        }
                    }
                    SwiftUI.Section {
                        ForEach(s.owners.flatMap { o in o.items.filter { $0.action == .pickToTrash }.map { (o, $0) } }, id: \.1.id) { owner, item in
                            let n = model.picks[item.id]?.count ?? 0
                            HStack {
                                VStack(alignment: .leading) {
                                    Text("\(owner.name) · \(item.name)")
                                    Text(n > 0 ? "\(plural(n, "file")) picked; they will go to the Trash when you run cleanup" : "Nothing picked").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(n > 0 ? "Edit picks" : "Pick files…") { model.show(owner: owner.id, item: item.id) }.buttonStyle(.link)
                            }
                        }
                    } header: {
                        HStack { TierBadge(tier: .review); Text("only what you pick in an item's details").foregroundStyle(.secondary) }
                    }
                }
                Divider()
                // Both texts wrap in the height the footer is given. Fixing their height would make
                // the window's minimum tall enough to push this footer and the sidebar off screen.
                HStack {
                    Text(footerText(plan)).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    if let why = model.cleanupBlocked {
                        Text(why).font(.caption).foregroundStyle(Color.warningText)
                    }
                    Button("Preview cleanup…", action: model.openPreview).buttonStyle(.borderedProminent)
                        .disabled(plan.steps.isEmpty || model.cleanupBlocked != nil).keyboardShortcut(.defaultAction)
                        .fixedSize()
                        .snapshotMarker("cleanup-preview-button")
                }
                .padding(12)
            }
        }
    }

    /// Predictions only, each destination on its own: none of them promises free space.
    private func footerText(_ plan: CleanupPlan) -> String {
        let parts = Destination.allCases.filter { d in plan.steps.contains { $0.destination == d } }.map { d in
            "\(d.shortLabel) \(plan.expectedText(d))"
        }
        return ([plural(plan.steps.count, "step")] + (parts.isEmpty ? [] : ["predicted: " + parts.joined(separator: " · ")])).joined(separator: " · ")
    }

    private func commandText(_ item: Item) -> String {
        switch item.action {
        case .runOnTargets(let c, _): c.display(targets: item.targets.count, unit: item.targetUnit)
        case .runAfterRecheck(let c, _): c.display()
        case .clearFolder(let c, _, _): c.display()
        case .moveToTrash: "Move to Trash: \(plural(item.targets.count, item.targetUnit))"
        default: ""
        }
    }
}

struct CoverageView: View {
    let model: AppModel

    var body: some View {
        if let s = model.snapshot {
            VStack(alignment: .trailing, spacing: 0) {
                // A list, not a table: details wrap instead of being cut off.
                List(s.coverage) { c in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        status(c.status).frame(width: 120, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.area).fontWeight(.medium)
                            Text(c.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            if c.status == .noAccess, !model.fullDiskAccess {
                                Button("Open Privacy & Security…", action: FullDiskAccess.openSettings).buttonStyle(.link)
                            }
                        }
                        Spacer()
                        Text(c.seconds.map { String(format: "%.1f s", $0) } ?? "").monospacedDigit().foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                Divider()
                Button("Export diagnostics…", action: model.openDiagnostics)
                    .disabled(!model.canOpenDiagnostics)
                    .fixedSize()
                    .snapshotMarker("diagnostics-button", evidence: .coverage(partial: s.isPartial))
                    .padding(12)
            }
        }
    }

    @ViewBuilder
    private func status(_ s: CoverageEntry.Status) -> some View {
        switch s {
        case .measured: Label { Text("Measured") } icon: { Image(systemName: "checkmark").foregroundStyle(.green) }
        case .skipped: Label("Skipped", systemImage: "minus").foregroundStyle(.secondary)
        case .noAccess: Label { Text("No access") } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        case .notMeasured: Label("Not measured", systemImage: "minus").foregroundStyle(.secondary)
        case .stopped: Label("Not finished", systemImage: "pause.circle").foregroundStyle(.secondary)
        case .failed: Label { Text("Failed") } icon: { Image(systemName: "xmark.octagon.fill").foregroundStyle(.red) }
        }
    }
}

struct WelcomeView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Text("See where your disk space went").font(.title.weight(.semibold))
            Text("macstorage measures what each tool, app and project uses and estimates how much you could remove. You review the exact items before cleanup. Your scans and records stay on this Mac.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 560)
            VStack(alignment: .leading, spacing: 8) {
                if model.fullDiskAccess {
                    Label { Text("**Full Disk Access is on**, so Downloads, Documents and other apps' data are included.") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                } else {
                    Label { Text("**Give it Full Disk Access** (recommended). Without it, macOS hides Downloads, Documents, Mail and other apps' data.") } icon: { Text("1.") }
                    Button("Open Privacy & Security…", action: FullDiskAccess.openSettings).buttonStyle(.link).padding(.leading, 22)
                }
                Label { Text("**Run the first scan.** It reads sizes and asks your tools what they hold. A full scan takes a few minutes; results appear as each area finishes.") } icon: { Text(model.fullDiskAccess ? "1." : "2.") }
                Label { Text("**Nothing is deleted** until you've reviewed a cleanup preview.") } icon: { Text(model.fullDiskAccess ? "2." : "3.") }
            }
            .frame(maxWidth: 520, alignment: .leading)
            if let p = model.scanning {
                ProgressView(value: Double(p.finished.count), total: Double(max(p.total, 1))) {
                    Text("Scanning \(p.running.first ?? "…")")
                }
                .frame(maxWidth: 360)
                Button("Stop scan", action: model.stopScan)
            } else {
                Button("Scan this Mac", action: model.scan).buttonStyle(.borderedProminent).controlSize(.large).disabled(model.demo)
            }
            Text("Container engines that aren't running are left alone. The app never asks for your admin password.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

