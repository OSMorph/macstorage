import StorageCore
import SwiftUI

struct OwnersView: View {
    @Bindable var model: AppModel

    var body: some View {
        if let s = model.snapshot, let acc = model.accounting {
            HSplitView {
                VStack(alignment: .leading, spacing: 8) {
                    breadcrumb(s)
                    if let owner = model.selectedOwnerID.flatMap(s.owner) {
                        Treemap(nodes: owner.items.map { node($0, owner.kind, acc) }, selected: model.selectedItemID) { model.selectedItemID = $0 }
                            .frame(height: 150)
                        ItemTable(model: model, owner: owner, accounting: acc)
                    } else {
                        Treemap(nodes: s.owners.map { o in
                            let disk = o.onDiskMeasure
                            let r = acc.reclaimable(owner: o)
                            let host = r.onHost
                            let bytes = min(disk.bytes ?? 0, host ?? .max)
                            let lower = host == nil || r.lowerBound.contains(where: \.isOnHost)
                            let upper = r.upperBound.contains(where: \.isOnHost)
                            let cleanup = r.visibleDestinations.filter(\.isOnHost).map { d in
                                let size = min(r[d], bytes)
                                let measure: Measure = r.lowerBound.contains(d) ? .atLeast(size) : .bytes(size)
                                return (d, TreemapNode.Amount(measure, upperBound: r.upperBound.contains(d)))
                            }
                            return TreemapNode(id: o.id, label: o.name, disk: .init(disk),
                                               reclaimable: .init(lower ? .atLeast(bytes) : .bytes(bytes), upperBound: upper),
                                               cleanup: cleanup, color: o.kind.color)
                        }, selected: nil) { model.show(owner: $0) }
                        .frame(height: 300)
                        OwnerTable(model: model, snapshot: s, accounting: acc)
                    }
                }
                .padding(16)
                .frame(minWidth: 480)
                Inspector(model: model, snapshot: s, accounting: acc)
                    .frame(minWidth: 300, idealWidth: 340, maxWidth: 420)
                    .background {
                        if SnapshotTour.isActive, let check = model.nixRoots, !check.query.isEmpty, !check.expanded.isEmpty {
                            Color.clear.snapshotMarker("owners-nix-width")
                        }
                    }
            }
        }
    }

    private func node(_ item: Item, _ kind: OwnerKind, _ acc: Accounting) -> TreemapNode {
        // Hatch automatic Mac tool removals and Trash moves only.
        let counts = item.isAutomaticCleanup && item.action.destination?.isOnHost == true && !acc.cleaned.contains(item.id)
        let amount = TreemapNode.Amount(counts ? item.reclaimable : .bytes(0), upperBound: item.reclaimableIsUpperBound)
        var node = TreemapNode(id: item.id, label: item.name, disk: .init(item.onDisk), reclaimable: amount, color: kind.color)
        if let destination = item.action.destination, amount.bytes > 0 || amount.lowerBound {
            node.cleanup = [(destination, amount)]
        }
        return node
    }

    private func breadcrumb(_ s: Snapshot) -> some View {
        HStack {
            if let owner = model.selectedOwnerID.flatMap(s.owner) {
                Button("All owners") { model.selectedOwnerID = nil; model.selectedItemID = nil }.buttonStyle(.link)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary).accessibilityHidden(true)
                Text(owner.name)
                Spacer()
                Text(owner.note ?? owner.location).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Text("All owners")
                Spacer()
                Label("Hatched areas show Mac cleanup or moves to Trash", systemImage: "line.diagonal").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct OwnerTable: View {
    let model: AppModel
    let snapshot: Snapshot
    let accounting: Accounting
    @State private var selection: Owner.ID?
    @State private var order = [KeyPathComparator(\Owner.onDisk, order: .reverse)]

    var body: some View {
        Table(snapshot.owners.sorted(using: order), selection: $selection, sortOrder: $order) {
            TableColumn("Owner", value: \.name) { o in
                Label { Text(o.name) } icon: { RoundedRectangle(cornerRadius: 2).fill(o.kind.color).frame(width: 8, height: 8) }
            }
            TableColumn("Kind", value: \.kind.label) { o in Text(o.kind.label).foregroundStyle(.secondary) }.width(130)
            TableColumn("On disk", value: \.onDisk) { o in MeasureText(measure: o.onDiskMeasure) }.width(90)
            TableColumn("Reclaimable") { o in ReclaimableText(label: accounting.reclaimableLabel(owner: o)) }.width(170)
        }
        .contextMenu(forSelectionType: Owner.ID.self) { _ in } primaryAction: { ids in
            if let id = ids.first { model.show(owner: id) }
        }
    }
}

struct ItemTable: View {
    @Bindable var model: AppModel
    let owner: Owner
    let accounting: Accounting

    var body: some View {
        Table(owner.items, selection: $model.selectedItemID) {
            TableColumn("Item") { i in Text(i.name) }
            TableColumn("On disk") { i in MeasureText(measure: i.onDisk) }.width(100)
            TableColumn("Reclaimable") { i in
                if accounting.partlyCleaned.contains(i.id) {
                    Text("Partly cleaned since this scan").foregroundStyle(.secondary)
                } else if accounting.cleaned.contains(i.id) {
                    Text("Cleaned since this scan").foregroundStyle(.secondary)
                } else if i.tier == .leaveAlone || i.tier == .notRemovable {
                    Text("0 bytes").foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 4) {
                        if i.reclaimableIsUpperBound { Text("≤").accessibilityLabel("At most") }
                        MeasureText(measure: i.reclaimable)
                        if i.action.destination == .containerDisk { Text(Destination.containerDisk.shortLabel).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }.width(170)
            TableColumn("Recommendation") { i in TierBadge(tier: i.tier) }.width(130)
        }
    }
}

struct Inspector: View {
    @Bindable var model: AppModel
    let snapshot: Snapshot
    let accounting: Accounting
    @State private var showTargets = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let owner = model.selectedOwnerID.flatMap(snapshot.owner) {
                    if let item = owner.items.first(where: { $0.id == model.selectedItemID }) {
                        details(owner, item)
                    } else {
                        Text(owner.name).font(.title3.weight(.semibold))
                        HStack(spacing: 4) {
                            Text("\(owner.kind.label) ·"); MeasureText(measure: owner.onDiskMeasure); Text("on disk · \(plural(owner.items.count, "item"))")
                        }.foregroundStyle(.secondary)
                        if let note = owner.note { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        Callout("Pick an item in the map or the list to see its recommendation and the exact command or action.")
                        Text(owner.location).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("All owners").font(.title3.weight(.semibold))
                    Text("\(plural(snapshot.owners.count, "owner")) · \(accounting.attributedText) attributed").foregroundStyle(.secondary)
                    Callout("Pick an owner in the map or the list (Return opens it) to see what it's made of, the recommendation, and the exact command or action.")
                    Callout(attributionNote) {
                        Button("See scan coverage") { model.section = .coverage }.buttonStyle(.link)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: model.selectedItemID) { showTargets = false }
    }

    private var attributionNote: String {
        guard let bytes = accounting.unattributedOnDisk else {
            return "Unattributed space is unknown because this scan has no reliable disk capacity reading."
        }
        let size = formatBytes(bytes)
        let otherVolumes = " This includes other volumes because the Data volume reading was missing or inconsistent."
        if snapshot.isPartial {
            return "\(size) not scanned or attributed yet: this scan stopped before \(snapshot.unfinishedAreas.joined(separator: ", ")) finished, and it doesn't look outside your home folder."
                + (snapshot.unattributed == nil ? otherVolumes : "")
        }
        if snapshot.unattributed == nil { return "\(size) not attributed yet." + otherVolumes }
        return "\(size) not attributed yet: space on the Data volume no owner accounts for, mostly because this scan didn't look outside your home folder, plus local snapshots."
    }

    @ViewBuilder
    private func details(_ owner: Owner, _ item: Item) -> some View {
        let title = Text(item.name).font(.title3.weight(.semibold))
        if SnapshotTour.isActive, owner.id == "docker" {
            title.snapshotMarker("docker-item", evidence: .inspector(item.id))
        } else { title }
        Text("\(owner.name) · \(owner.kind.label)").foregroundStyle(.secondary)
        let retired = item.kind == .nixDeadPaths && !item.action.isLocalNixDelete
        if retired {
            Text(Rules.nixRescanMessage).fixedSize(horizontal: false, vertical: true)
                .snapshotMarker("owners-nix-rescan")
        }
        if let runID = model.cleaned[item.id] {
            Callout("Cleaned since this scan. The on-disk size shown is from the scan before the cleanup; scan again to re-measure.") {
                Button("View its receipt") { model.section = .history; model.openRunID = runID }.buttonStyle(.link)
            }
        } else {
            if let runID = model.cleanupState.partlyCleaned[item.id] {
                Callout("Partly cleaned since this scan: some of the list was removed, and the rest was left alone or stopped by a problem (the receipt says which). Sizes are from before; scan again for a current list.") {
                    Button("View its receipt") { model.section = .history; model.openRunID = runID }.buttonStyle(.link)
                }
            }
            TierBadge(tier: item.tier)
            HStack(spacing: 8) {
                SizeBox(value: MeasureText(measure: item.onDisk), caption: item.sharedBytes.map { "on disk, including \(formatBytes($0)) shared with clones elsewhere" } ?? "on disk")
                SizeBox(value: reclaimValue(item), caption: reclaimCaption(item))
            }
            CacheSuggestion(model: model, itemID: item.id, marker: "owner-growth")
            if !retired { Text(item.explanation).fixedSize(horizontal: false, vertical: true) }
            if let basis = item.basis { Text(basis).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if owner.id == "nix", item.kind == .nixLive {
                Divider()
                Text(Rules.nixRootsExplanation).fixedSize(horizontal: false, vertical: true)
                if let check = model.nixRoots {
                    NixRootsInspector(model: model, check: check)
                } else {
                    Button("Show Nix roots", action: model.checkNixRoots).disabled(!model.canCheckNixRoots)
                }
            }
            ActionBox(item: item)
            if item.action == .pickToTrash {
                PickerList(model: model, item: item)
            } else if !item.targets.isEmpty {
                Button(showTargets ? "Hide the list" : "Show all \(plural(item.targets.count, item.targetUnit))") { showTargets.toggle() }
                if showTargets { TargetList(targets: item.targets, unit: item.targetUnit) }
            }
            HStack {
                if let path = item.path { Button("Reveal in Finder") { revealInFinder(path) } }
            }
            if item.isAutomaticCleanup, model.cleanupState.partlyCleaned[item.id] == nil, let d = item.action.destination {
                Toggle(isOn: Binding(get: { model.selected.contains(item.id) },
                                     set: { on in if on { model.selected.insert(item.id) } else { model.selected.remove(item.id) } })) {
                    HStack { Text("Include in cleanup"); Spacer(); Text(d.label).font(.caption).foregroundStyle(.secondary) }
                }
                .toggleStyle(.checkbox)
                .padding(8).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            }
        }
        Text(owner.location).font(.caption).foregroundStyle(.secondary)
    }

    private func reclaimValue(_ item: Item) -> some View {
        Group {
            if item.action == .pickToTrash {
                Text(formatBytes(pickedBytes(item))).monospacedDigit()
            } else if item.tier == .leaveAlone || item.tier == .notRemovable {
                Text("0 bytes").foregroundStyle(.secondary)
            } else {
                HStack(spacing: 2) { if item.reclaimableIsUpperBound { Text("≤").accessibilityLabel("At most") }; MeasureText(measure: item.reclaimable) }
            }
        }
    }

    private func reclaimCaption(_ item: Item) -> String {
        if item.action == .pickToTrash { return "selected to move to the Trash" }
        if item.tier == .leaveAlone || item.tier == .notRemovable { return "not removable" }
        return item.action.destination?.label ?? "depends on what you decide"
    }

    private func pickedBytes(_ item: Item) -> Int64 {
        let ids = model.picks[item.id] ?? []
        return item.targets.filter { ids.contains($0.id) }.compactMap(\.bytes).reduce(0, +)
    }
}

private struct NixRootsInspector: View {
    let model: AppModel
    @Bindable var check: NixRootsCheck

    var body: some View {
        if let result = check.result {
            let failed = result.value == .unsupportedLocalStore || result.value == .listing(.unavailable)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Kept by Nix roots").font(.headline).accessibilityAddTraits(.isHeader)
                        Text("Checked at \(result.checkedAt.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(failed ? "Retry" : "Check again", action: model.checkNixRoots)
                        .disabled(!model.canCheckNixRoots)
                }
                switch result.value {
                case .unsupportedLocalStore:
                    Text("Couldn’t open the local Nix store.")
                case .listing(let roots):
                    switch roots.status {
                    case .unavailable:
                        Text("Couldn’t list Nix roots. Your scan results haven’t changed.")
                            .snapshotMarker("owners-nix-failed")
                    case .empty:
                        Text("Nix reported no roots").snapshotMarker("owners-nix-empty")
                    case .complete, .partial:
                        references(roots)
                    }
                }
            }
        } else {
            HStack {
                ProgressView().controlSize(.small)
                Text("Checking Nix roots…")
                Spacer()
                Button("Cancel", action: model.cancelNixRoots)
            }
            .snapshotMarker("owners-nix-checking")
        }
    }

    private func references(_ roots: NixRoots) -> some View {
        let groups = roots.filtered(check.query)
        return LazyVStack(alignment: .leading, spacing: 8, pinnedViews: [.sectionHeaders]) {
            Section {
                if groups.isEmpty {
                    Text("No matching references").snapshotMarker("owners-nix-no-match")
                }
                ForEach(groups) { group in
                    NixRootGroup(group: group, check: check,
                                 firstComplete: roots.status == .complete && group.id == groups.first?.id)
                }
            } header: {
                VStack(alignment: .leading, spacing: 6) {
                    if roots.status == .partial {
                        Text("Some references couldn’t be read. Showing the ones Nix reported clearly.")
                            .fixedSize(horizontal: false, vertical: true).snapshotMarker("owners-nix-partial")
                    }
                    Text(Rules.nixRootsCaveat).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    TextField("Filter by root or store path", text: $check.query).textFieldStyle(.roundedBorder)
                }
                .padding(.vertical, 4).background(Color(nsColor: .windowBackgroundColor))
            }
        }
    }
}

private struct NixRootGroup: View {
    let group: NixRoots.Group
    let check: NixRootsCheck
    let firstComplete: Bool

    var body: some View {
        DisclosureGroup(isExpanded: Binding(
            get: { check.expanded.contains(group.id) },
            set: { if $0 { check.expanded.insert(group.id) } else { check.expanded.remove(group.id) } }
        )) {
            LazyVStack(alignment: .leading, spacing: 6) {
                path("Store path", group.target)
                ForEach(group.roots) { root in path(root.kind.rawValue, root.link) }
            }
            .background {
                if SnapshotTour.isActive, firstComplete, !check.query.isEmpty, check.expanded.contains(group.id) {
                    Color.clear.snapshotMarker("owners-nix-filtered")
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: group.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(plural(group.directReferences, "direct reference")).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                if !check.expanded.contains(group.id) {
                    ForEach(group.roots.prefix(2)) { root in
                        HStack(spacing: 6) {
                            Text(root.kind.rawValue).foregroundStyle(.secondary).fixedSize()
                            Text(verbatim: root.link).lineLimit(1).truncationMode(.middle)
                        }.font(.caption)
                    }
                }
            }
            .background {
                if SnapshotTour.isActive, firstComplete, check.query.isEmpty, group.directReferences > 1 {
                    Color.clear.snapshotMarker("owners-nix-roots")
                }
            }
        }
    }

    private func path(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CacheSuggestion: View {
    let model: AppModel
    let itemID: String
    let marker: String

    var body: some View {
        if let change = model.cacheChanges.first(where: { $0.id == itemID }),
           let headline = change.headline, let advice = change.advice {
            Callout(headline) {
                Text(advice).fixedSize(horizontal: false, vertical: true)
                Button("See history") { model.showCacheHistory(itemID) }
                    .buttonStyle(.link).accessibilityLabel("See history for \(change.name)")
            }
            .font(.callout).monospacedDigit()
            .snapshotMarker(marker)
        }
    }
}

/// What the app would run, or what the user has to do, for an item.
struct ActionBox: View {
    let item: Item

    var body: some View {
        switch item.action {
        case .runOnTargets(let c, _):
            if item.kind != .nixDeadPaths || !item.targets.isEmpty {
                command("When you run cleanup, the app runs:", c.display(targets: item.targets.count, unit: item.targetUnit))
            }
        case .runAfterRecheck(let c, _):
            command("When you run cleanup, the app runs:", c.display())
            Text("Only if a fresh listing still matches the \(plural(item.targets.count, item.targetUnit)) below.").font(.caption).foregroundStyle(.secondary)
        case .clearFolder(let c, let root, _):
            command("When you run cleanup, the app runs:", c.display())
            CacheFolderPaths(reported: root, resolved: item.resolvedPath)
        case .moveToTrash:
            command("When you run cleanup, the app moves to the Trash:", plural(item.targets.count, item.targetUnit) + (item.path.map { " in \($0)" } ?? ""))
        case .userRunsCommand(let c, let admin):
            command(admin ? "Needs admin rights, so the app never runs it. Copy it into Terminal:" : "The app never runs this. Check the list, then copy the command and run it yourself:", c)
            Button("Copy command") { copyToPasteboard(c) }
        case .userActsInApp(let text):
            Callout(text)
        case .pickToTrash:
            Text("Pick what to move to the Trash:").font(.caption).foregroundStyle(.secondary)
        case .none:
            EmptyView()
        }
    }

    private func command(_ caption: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(caption).font(.caption).foregroundStyle(.secondary)
            Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .padding(6).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

struct CacheFolderPaths: View {
    let reported: String
    let resolved: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Reported folder · \(reported)")
            if let resolved, !resolved.isEmpty {
                if !resolved.utf8.elementsEqual(reported.utf8) { Text("Resolved folder · \(resolved)") }
            } else {
                Text("No resolved path was recorded.")
            }
        }
        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
    }
}

/// The user's own files: picked one by one, never in bulk.
struct PickerList: View {
    @Bindable var model: AppModel
    let item: Item

    var body: some View {
        let removed = model.removedPicks[item.id] ?? []
        let rows = item.targets.filter { !removed.contains($0.id) }
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows, id: \.id) { t in
                HStack {
                    Toggle(isOn: binding(t.id)) { Text((t.id as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle) }
                        .toggleStyle(.checkbox).help(t.id)
                    Spacer()
                    Text(t.bytes.map(formatBytes) ?? "").monospacedDigit().foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
                    Button("Reveal") { revealInFinder(t.id) }.buttonStyle(.link).font(.caption).frame(width: 44, alignment: .trailing)
                }
                .padding(.vertical, 4)
                Divider()
            }
            if rows.isEmpty { Text("Nothing left to pick here.").foregroundStyle(.secondary).padding(.vertical, 4) }
        }
        .padding(8).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(get: { model.picks[item.id]?.contains(id) ?? false },
                set: { on in if on { model.picks[item.id, default: []].insert(id) } else { model.picks[item.id]?.remove(id) } })
    }
}

struct SizeBox<V: View>: View {
    let value: V
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            value.font(.title3.weight(.semibold))
            Text(caption).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }
}

struct Callout<Extra: View>: View {
    let text: String
    @ViewBuilder var extra: Extra

    init(_ text: String, @ViewBuilder extra: () -> Extra) {
        self.text = text
        self.extra = extra()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).fixedSize(horizontal: false, vertical: true)
            extra
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
}

extension Callout where Extra == EmptyView {
    init(_ text: String) { self.init(text) { EmptyView() } }
}
