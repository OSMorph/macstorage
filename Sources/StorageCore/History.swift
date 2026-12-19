import Foundation

/// The past scans and cleanups, oldest scan first.
public struct History: Codable, Equatable, Sendable {
    public var scans: [ScanSummary]
    public var runs: [RunRecord]

    public init(scans: [ScanSummary] = [], runs: [RunRecord] = []) {
        self.scans = scans.sorted { $0.date.savedSecond < $1.date.savedSecond }
        self.runs = runs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(scans: try c.decode([ScanSummary].self, forKey: .scans), runs: try c.decode([RunRecord].self, forKey: .runs))
    }

    /// Growth history exists once there are two scans.
    public var hasComparison: Bool { scans.count >= 2 }

    /// Build once for the selected pair. A persisted timestamp must identify a unique scan.
    public func comparison(from: Int, to: Int, unsavedRunIDs: Set<UUID> = []) -> ScanComparison? {
        guard from != to, scans.indices.contains(from), scans.indices.contains(to) else { return nil }
        let (a, b) = scans[from].date < scans[to].date ? (scans[from], scans[to]) : (scans[to], scans[from])
        let start = a.date.savedSecond, end = b.date.savedSecond
        guard start < end, !scans.indices.contains(where: { i in
            i != from && i != to && (scans[i].date.savedSecond == start || scans[i].date.savedSecond == end)
        }) else { return nil }
        return ScanComparison(earlier: a, later: b, history: self, unsavedRunIDs: unsavedRunIDs)
    }

    /// Compatibility projection for callers that only want nonzero owner deltas.
    public func changes(from: Int, to: Int, unsavedRunIDs: Set<UUID> = []) -> [OwnerChange] {
        guard let pair = comparison(from: from, to: to, unsavedRunIDs: unsavedRunIDs) else { return [] }
        return pair.owners.compactMap { row in
            guard let delta = row.delta, delta != 0 else { return nil }
            return OwnerChange(ownerID: row.id, name: row.name, delta: delta, series: scans.map { $0.size(row.id) },
                               notes: pair.notes.filter { $0.ownerID == row.id }.map(\.text))
        }
    }

    /// Use these same points for both chart sizes. Only like-for-like measurements share a line.
    public func series(ownerID: String? = nil) -> [SeriesPoint] {
        let values = scans.indices.map { i -> Int64? in
            guard isOrdered(i) else { return nil }
            if let ownerID { return scans[i].size(ownerID) }
            return scans[i].hasValidDisk ? scans[i].used : nil
        }
        return segmented(values) { i in
            guard let ownerID else { return false }
            return scans[i - 1].memberIDs(ownerID) != scans[i].memberIDs(ownerID)
        }
    }

    private func isOrdered(_ i: Int) -> Bool {
        let date = scans[i].date.savedSecond
        return (i == 0 || scans[i - 1].date.savedSecond < date)
            && (i + 1 == scans.count || date < scans[i + 1].date.savedSecond)
    }

    /// Days until the disk is full, from the trend over the most recent scans.
    /// Needs at least four weeks of scans; returns nil otherwise or if usage isn't growing.
    public func forecast(window: Int = 5, minimumSpan: TimeInterval = 28 * 86_400) -> Forecast? {
        guard window > 1, let last = scans.last, last.free > 0 else { return nil }
        var first = last
        for i in scans.indices.suffix(window).reversed() {
            guard isOrdered(i), scans[i].hasValidDisk else { break }
            first = scans[i]
        }
        let span = last.date.timeIntervalSince(first.date)
        guard span > 0, span >= minimumSpan, last.used > first.used else { return nil }
        let perDay = Double(last.used - first.used) / (span / 86_400)
        let remaining = Double(last.free) / perDay
        guard remaining > 0, remaining < Double(Int.max) else { return nil }
        return Forecast(daysUntilFull: remaining, bytesPerDay: perDay, basedOn: first.date...last.date)
    }
}

/// One cache's latest measured drops, oldest first. Only a repeated increase has advice.
public struct CacheChange: Identifiable, Equatable, Sendable {
    public let id: String
    public let ownerID: String
    public let name: String
    public let intervals: [Interval]
    public let advice: String?

    public var headline: String? {
        guard advice != nil, let increase = intervals.last?.increase else { return nil }
        return "\(name) grew by \(ByteFormat.string(increase)) since the last cleanup."
    }

    public struct Interval: Identifiable, Equatable, Sendable {
        /// The receipt's run ID and start time.
        public let id: UUID
        public let date: Date
        public let before: Int64
        public let after: Int64
        public let next: Observation

        public var increase: Int64? {
            switch next {
            case .beforeCleanup(_, let bytes), .atScan(_, let bytes): bytes - after
            default: nil
            }
        }
    }

    public enum Observation: Equatable, Sendable {
        case beforeCleanup(date: Date, bytes: Int64)
        case atScan(date: Date, bytes: Int64)
        case pending
        case unmeasured(date: Date)
        case relocated(date: Date)

        public var label: String {
            switch self {
            case .beforeCleanup: "before cleanup"
            case .atScan: "at scan"
            case .pending: "Scan again to check this cache."
            case .unmeasured: "This scan couldn’t measure this cache."
            case .relocated: "The cache folder changed."
            }
        }
    }
}

// HistoryStore's ISO timestamps discard fractions of a second.
private extension Date {
    var savedSecond: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded(.down)) }
}

extension History {
    /// A snapshot can have reached disk without its summary if saving stopped between
    /// the two writes. Only a unique latest save can supply an endpoint.
    public func matchingScanIndex(for snapshot: Snapshot) -> Int? {
        let scanDate = snapshot.date.savedSecond
        guard !snapshot.isPartial, let index = scans.indices.max(by: { scans[$0].date < scans[$1].date }),
              scans[index].date.savedSecond == scanDate,
              !scans.indices.contains(where: { $0 != index && scans[$0].date.savedSecond == scanDate }),
              Set(snapshot.owners.map(\.id)).count == snapshot.owners.count else { return nil }
        let latest = scans[index]
        if latest.items == nil { return latest.matchesPriorRelease(snapshot) ? index : nil }
        var summary = ScanSummary(snapshot, events: latest.events)
        summary.date = latest.date
        return summary == latest ? index : nil
    }

    /// Pass the saved snapshot, never a refreshed item list.
    public func cacheChanges(for snapshot: Snapshot, unsavedRunIDs: Set<UUID> = []) -> [CacheChange] {
        guard !runs.isEmpty, matchingScanIndex(for: snapshot) != nil else { return [] }
        let scanDate = snapshot.date.savedSecond

        // Group planned steps before looking at outcomes. A failed attempt must still
        // occupy its place, even if it has no samples or a different folder.
        var runCounts: [UUID: Int] = [:]
        var byItem: [String: [(run: RunRecord, result: RunRecord.StepResult)]] = [:]
        for run in runs.sorted(by: { $0.started > $1.started }) {
            runCounts[run.id, default: 0] += 1
            for result in run.steps { byItem[result.step.id, default: []].append((run, result)) }
        }
        return byItem.compactMap { id, steps -> CacheChange? in
            let step = steps[0].result.step, item = step.item
            let parts = id.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard let advice = Rules.cacheAdvice(for: item.kind), parts.count == 2, !parts[0].isEmpty,
                  parts[1] == item.kind.rawValue || parts[1].hasPrefix(item.kind.rawValue + ":"),
                  !steps.contains(where: { unsavedRunIDs.contains($0.run.id) }) else { return nil }
            let ownerID = String(parts[0])
            var endpoint: Item?
            for owner in snapshot.owners {
                for candidate in owner.items where candidate.id == id {
                    guard endpoint == nil, owner.id == ownerID, candidate.kind == item.kind else { return nil }
                    endpoint = candidate
                }
            }

            // A third attempt can tie or overlap the second one, making the pair ambiguous.
            func drop(at i: Int) -> CacheDrop? {
                let (run, result) = steps[i], planned = result.step.item
                guard runCounts[run.id] == 1, run.started <= run.finished,
                      steps.dropFirst(i + 1).allSatisfy({ max($0.run.started, $0.run.finished).savedSecond < run.started.savedSecond }),
                      planned.kind == item.kind, result.step.destination == .mac, let root = Rules.cacheRoot(planned),
                      result.outcome.isDone, result.leftAlone.isEmpty, planned.targetsComplete,
                      case .bytes(let measured) = planned.onDisk, measured >= 0,
                      let sizes = result.cacheSizes, sizes.before > sizes.after, sizes.after >= 0,
                      // Canonically equivalent strings can name different folders.
                      !sizes.resolvedRoot.isEmpty, let resolved = planned.resolvedPath,
                      resolved.utf8.elementsEqual(sizes.resolvedRoot.utf8) else { return nil }
                return CacheDrop(run: run, root: root, sizes: sizes)
            }
            guard let last = drop(at: 0) else { return nil }
            var intervals: [CacheChange.Interval] = []
            if steps.count > 1, let previous = drop(at: 1) {
                let date = last.run.started.savedSecond
                let same = previous.root.utf8.elementsEqual(last.root.utf8)
                    && previous.sizes.resolvedRoot.utf8.elementsEqual(last.sizes.resolvedRoot.utf8)
                intervals.append(previous.interval(next: same ? .beforeCleanup(date: date, bytes: last.sizes.before) : .relocated(date: date)))
            }
            intervals.append(last.interval(next: last.observation(at: scanDate, item: endpoint)))
            let repeated = intervals.count == 2 && intervals.allSatisfy { interval in
                guard let increase = interval.increase else { return false }
                return Rules.significantGrowth(increase, drop: interval.before - interval.after)
            }
            return CacheChange(id: id, ownerID: ownerID, name: "\(step.ownerName) · \(item.name)",
                               intervals: intervals, advice: repeated ? advice : nil)
        }.sorted { $0.id < $1.id }
    }
}

private struct CacheDrop {
    let run: RunRecord
    let root: String
    let sizes: CacheSizes

    func interval(next: CacheChange.Observation) -> CacheChange.Interval {
        .init(id: run.id, date: run.started.savedSecond, before: sizes.before, after: sizes.after, next: next)
    }

    func observation(at date: Date, item: Item?) -> CacheChange.Observation {
        guard run.finished.savedSecond < date else { return .pending }
        guard let item, let reported = Rules.cacheRoot(item) else { return .unmeasured(date: date) }
        guard reported.utf8.elementsEqual(root.utf8) else { return .relocated(date: date) }
        guard let resolved = item.resolvedPath, !resolved.isEmpty else { return .unmeasured(date: date) }
        guard resolved.utf8.elementsEqual(sizes.resolvedRoot.utf8) else { return .relocated(date: date) }
        guard item.targetsComplete, case .bytes(let bytes) = item.onDisk, bytes >= 0 else { return .unmeasured(date: date) }
        return .atScan(date: date, bytes: bytes)
    }
}

/// One stable category, never a folder, target list or VM connection. Keep the raw
/// kind and scope so an unfamiliar record can round-trip without becoming evidence.
public struct ItemRecord: Codable, Equatable, Sendable {
    public let kind: String
    /// "w" for one allocated-size walk, "e" for a sum of direct entry walks
    /// (hard links count once per walk), or the fixed role of an APFS volume.
    public let scope: String
    /// Use ScanSummary.itemSize to validate the identity and scope on read.
    public var bytes: Int64?

    private enum CodingKeys: String, CodingKey { case kind = "k", scope = "s", bytes = "b" }

    /// Derive the fixed display text instead of saving an item's possibly private name.
    public var name: String {
        guard let kind = ItemKind(rawValue: kind) else { return "Unknown item" }
        if kind == .macOSVolume, Self.volumes.contains(scope) { return scope }
        return Rules.rule(for: Fact(kind, onDisk: .notMeasured)).name
    }

    fileprivate static let volumes = ["System volume", "Preboot", "Swap and sleep image", "Staged updates"]
}

/// The dated measurements History keeps, without the detailed snapshot.
public struct ScanSummary: Codable, Equatable, Sendable {
    public var date: Date
    public var used: Int64
    public var free: Int64
    /// On-disk bytes by owner ID.
    public var owners: [String: Int64]
    public var names: [String: String]
    /// Observations recorded with this scan ("2 disk images added").
    public var events: [ScanEvent]
    /// A listed owner without a reliable total is a gap in its history.
    public var unmeasured: Set<String>? = nil
    /// Nil before item history was recorded. An empty map is a scan with no eligible categories.
    public var items: [String: ItemRecord]?
    public var scanDuration: TimeInterval?
    public var diskValid: Bool?

    /// How sizes were measured; nil for a scan recorded by version 0.1.0.
    public var format: Int? = Snapshot.currentFormat

    public var hasValidDisk: Bool {
        used >= 0 && free >= 0 && used <= Int64.max - free && used + free > 0 && (diskValid ?? (free > 0))
    }

    public var ownerIDs: Set<String> { Set(owners.keys).union(names.keys).union(unmeasured ?? []) }

    /// Earlier totals have unknown precision. Version 0.1.0 also read whole-container
    /// usage in place of the macOS and Nix volumes.
    public func legacySize(_ ownerID: String) -> Int64? {
        guard items == nil, unmeasured?.contains(ownerID) != true,
              format == Snapshot.currentFormat || !Snapshot.legacyVolumeOwners.contains(ownerID),
              let bytes = owners[ownerID], bytes >= 0 else { return nil }
        return bytes
    }

    public func memberIDs(_ ownerID: String) -> Set<String>? {
        items.map { Set($0.keys.filter { $0.hasPrefix(ownerID + "/") }) }
    }

    /// Require a known pairing of the ID, kind and measurement scope even on reload.
    public func itemSize(_ id: String) -> Int64? {
        guard let record = items?[id], let expected = Self.categories[id],
              record.kind == expected.kind, record.scope == expected.scope,
              record.kind != ItemKind.macOSVolume.rawValue || format == Snapshot.currentFormat,
              let bytes = record.bytes, bytes >= 0 else { return nil }
        return bytes
    }

    /// Exact allocation only. Comparisons must also match the contributing member IDs.
    public func size(_ ownerID: String) -> Int64? {
        guard let total = owners[ownerID], unmeasured?.contains(ownerID) != true,
              let ids = memberIDs(ownerID), !ids.isEmpty else { return nil }
        let sizes = ids.compactMap(itemSize)
        return sizes.count == ids.count && sizes.byteTotal == total ? total : nil
    }

    public init(date: Date, used: Int64, free: Int64, owners: [String: Int64], names: [String: String], events: [ScanEvent] = []) {
        self.date = date
        self.used = used
        self.free = free
        self.owners = owners
        self.names = names
        self.events = events
    }

    // These providers have fixed owner identities. Nix and Homebrew report estimates,
    // Git discovery can stop early, and service cache keys include private folder names.
    // Xcode's device support and unavailable simulators depend on changing selections.
    private static let providers: [String: (name: String, kind: OwnerKind, items: [ItemKind])] = [
        "go": ("Go", .developerTools, [.goModuleCache, .goBuildCache]),
        "node": ("Node.js", .developerTools, [.npmCache, .pnpmStore, .voltaToolchains]),
        "python": ("Python", .developerTools, [.uvCache, .pipCache, .poetryCache, .pyenvVersions]),
        "rust": ("Rust", .developerTools, [.cargoRegistry, .rustupToolchains]),
        "jvm": ("Java (Gradle, Maven)", .developerTools, [.gradleCaches, .mavenRepository]),
        "xcode": ("Xcode", .developerTools, [.xcodeDerivedData, .xcodeArchives]),
        "clt": ("Command Line Tools", .system, [.commandLineTools]),
        "logs": ("Logs", .system, [.appLogs]),
        "downloads": ("Downloads", .personalFiles, [.downloads]),
        "documents": ("Documents", .personalFiles, [.documents]),
        "macos": ("macOS", .system, []),
        "macos-services": ("macOS services' caches", .system, []),
        "git": ("Git checkouts", .developerTools, []),
        "homebrew": ("Homebrew", .developerTools, []),
        "nix": ("Nix store", .developerTools, [])
    ]

    fileprivate static let categories: [String: ItemRecord] = {
        var records: [String: ItemRecord] = [:]
        for (id, provider) in providers {
            for kind in provider.items {
                let entries = [.downloads, .appLogs, .xcodeDerivedData, .xcodeArchives].contains(kind)
                records[id + "/" + kind.rawValue] = ItemRecord(kind: kind.rawValue, scope: entries ? "e" : "w")
            }
        }
        for volume in ItemRecord.volumes {
            records["macos/macOSVolume:" + volume] = ItemRecord(kind: ItemKind.macOSVolume.rawValue, scope: volume)
        }
        return records
    }()

    public init(_ snapshot: Snapshot, events: [ScanEvent] = []) {
        self.init(date: snapshot.date, used: snapshot.disk.used, free: snapshot.disk.free, owners: [:], names: [:], events: events)
        format = snapshot.format
        diskValid = snapshot.disk.isValid
        if snapshot.scanDuration.isFinite && snapshot.scanDuration >= 0 { scanDuration = snapshot.scanDuration }

        let groups = Dictionary(grouping: snapshot.owners, by: \.id)
        var records: [String: ItemRecord] = [:]
        for owner in snapshot.owners {
            let id = owner.id
            let eligible = groups[id]?.count == 1 && owner.kind == Self.providers[id]?.kind
                && owner.hostBytes == nil && owner.hostSizeUnknown != true && owner.isOwnVolume == (id == "macos")
                && (!owner.isOwnVolume || format == Snapshot.currentFormat)
            for item in owner.items {
                // A conflicting kind or namespace can implicate two stable categories.
                // Keep their presence, never the unexpected key or either measurement.
                let expected = id + "/" + item.kind.rawValue
                if item.id != expected, let category = Self.categories[expected] { records[expected] = category }
                guard var record = Self.categories[item.id] else { continue }
                if eligible, item.id.hasPrefix(id + "/"), record.kind == item.kind.rawValue, records[item.id] == nil,
                   item.targetsComplete, case .bytes(let bytes) = item.onDisk, bytes >= 0 {
                    record.bytes = bytes
                }
                records[item.id] = record
            }
        }
        items = records
        var unknown = Set<String>()
        for (id, provider) in Self.providers {
            let ids = records.keys.filter { $0.hasPrefix(id + "/") }
            guard groups[id] != nil || !ids.isEmpty else { continue }
            names[id] = provider.name
            let sizes = ids.compactMap { records[$0]?.bytes }
            if !sizes.isEmpty, sizes.count == ids.count, sizes.count == groups[id]?.first?.items.count, let total = sizes.byteTotal {
                owners[id] = total
            } else {
                unknown.insert(id)
            }
        }
        unmeasured = unknown.isEmpty ? nil : unknown
    }

    /// R2–R4 saved all owner labels and raw totals, including partial sums. Reproduce
    /// that projection only for matching the saved detail, never for a comparison.
    fileprivate func matchesPriorRelease(_ snapshot: Snapshot) -> Bool {
        let disk = snapshot.disk
        guard disk.capacityMeasured == nil, diskValid == nil, scanDuration == nil,
              format == Snapshot.currentFormat, snapshot.format == format,
              free == disk.free, [used, free].byteTotal == disk.total,
              ownerIDs == Set(snapshot.owners.map(\.id)) else { return false }
        return snapshot.owners.allSatisfy { owner in
            names[owner.id] == owner.name
                && owner.matchesPriorRelease(total: owners[owner.id], unmeasured: unmeasured?.contains(owner.id) == true)
        }
    }
}

public struct ScanEvent: Codable, Equatable, Sendable {
    public var ownerID: String
    public var text: String

    public init(ownerID: String, text: String) {
        self.ownerID = ownerID
        self.text = text
    }
}

/// One owner or stable item category in the two History tables.
public struct ScanChange: Identifiable, Equatable, Sendable {
    public enum Reading: Equatable, Sendable {
        case exact(Int64)
        case legacy(Int64)
        case notListed
        case unmeasured
        case noDetails

        public var text: String {
            switch self {
            case .exact(let bytes): ByteFormat.string(bytes)
            case .legacy(let bytes): "\(ByteFormat.string(bytes)) · Earlier total · precision unknown"
            case .notListed: "Not listed in this scan"
            case .unmeasured: "Not measured exactly"
            case .noDetails: "Item details weren’t saved"
            }
        }
    }

    public let id: String
    public let ownerID: String
    public let name: String
    public let before: Reading
    public let after: Reading
    public let delta: Int64?

    fileprivate init(id: String, ownerID: String, name: String, before: Reading, after: Reading, sameMembers: Bool = true) {
        self.id = id
        self.ownerID = ownerID
        self.name = name
        self.before = before
        self.after = after
        if sameMembers, case .exact(let a) = before, case .exact(let b) = after { delta = b - a }
        else { delta = nil }
    }

    public var listedBytes: Int64? {
        switch (before, after) {
        case (.exact(let bytes), .notListed), (.notListed, .exact(let bytes)): bytes
        default: nil
        }
    }

    public var changeText: String {
        changeText(inSentence: false)
    }

    fileprivate func changeText(inSentence: Bool) -> String {
        if let delta {
            if delta == 0 { return "Unchanged" }
            let verb = delta > 0 ? "Grew" : "Shrank"
            return "\(inSentence ? verb.lowercased() : verb) by \(ByteFormat.string(abs(delta)))"
        }
        if case .exact = before, case .exact = after { return "Different items measured" }
        if listedBytes != nil { return before == .notListed ? "Not listed in the earlier scan" : "Not listed in this scan" }
        if before == .noDetails || after == .noDetails { return "Item details weren’t saved" }
        return "Not measured exactly"
    }

    fileprivate static func largestFirst(_ a: Self, _ b: Self) -> Bool {
        let left = abs(a.delta ?? 0), right = abs(b.delta ?? 0)
        if left != right { return left > right }
        let x = a.listedBytes ?? -1, y = b.listedBytes ?? -1
        return x != y ? x > y : a.id < b.id
    }

    fileprivate var isFinding: Bool {
        if let delta { return abs(delta) >= 100_000_000 }
        return (listedBytes ?? 0) >= 1_000_000_000
    }
}

public struct ScanComparison: Equatable, Sendable {
    public let earlier: ScanSummary
    public let later: ScanSummary
    public let earlierLabel: String
    public let laterLabel: String
    public let diskDelta: Int64?
    public let owners: [ScanChange]
    public let itemChanges: [ScanChange]
    public let notes: [IntervalNote]
    public let digest: ScanDigest

    public var diskText: String {
        guard let diskDelta else { return "Disk usage couldn’t be compared." }
        if diskDelta == 0 { return "Disk usage on your Mac was unchanged." }
        return "\(ByteFormat.string(abs(diskDelta))) \(diskDelta > 0 ? "more" : "less") used on your Mac"
    }

    public var legacyText: String? {
        if earlier.items == nil { return "The earlier scan didn’t save item details." }
        if later.items == nil { return "The later scan didn’t save item details." }
        return nil
    }

    fileprivate init(earlier: ScanSummary, later: ScanSummary, history: History, unsavedRunIDs: Set<UUID>) {
        self.earlier = earlier
        self.later = later
        let sameDay = Calendar.current.isDate(earlier.date, inSameDayAs: later.date)
        var style = Date.FormatStyle(date: .abbreviated, time: sameDay ? .standard : .omitted)
        let zone = TimeZone.current
        if sameDay, zone.secondsFromGMT(for: earlier.date) != zone.secondsFromGMT(for: later.date) {
            style = style.timeZone(.localizedGMT(.short))
        }
        earlierLabel = earlier.date.formatted(style)
        laterLabel = later.date.formatted(style)
        diskDelta = earlier.hasValidDisk && later.hasValidDisk ? later.used - earlier.used : nil

        var totals: [ScanChange] = [], children: [ScanChange] = []
        let firstIDs = earlier.ownerIDs, lastIDs = later.ownerIDs
        for owner in firstIDs.union(lastIDs) {
            let a = earlier.memberIDs(owner), b = later.memberIDs(owner)
            let before = earlier.reading(owner), after = later.reading(owner)
            let name = later.names[owner] ?? earlier.names[owner] ?? owner
            totals.append(ScanChange(id: owner, ownerID: owner, name: name, before: before, after: after, sameMembers: a == b))
            for id in (a ?? []).union(b ?? []) {
                let category = ScanSummary.categories[id]?.name ?? "Unknown item"
                let first = earlier.itemReading(id, parent: before, listed: firstIDs.contains(owner))
                let last = later.itemReading(id, parent: after, listed: lastIDs.contains(owner))
                children.append(ScanChange(id: id, ownerID: owner, name: category, before: first, after: last))
            }
        }
        owners = totals.sorted(by: ScanChange.largestFirst)
        itemChanges = children.sorted(by: ScanChange.largestFirst)
        notes = history.intervalNotes(earlier, later, unsavedRunIDs: unsavedRunIDs)
        digest = ScanDigest(owners: owners, items: itemChanges, earlier: earlierLabel, later: laterLabel)
    }
}

private extension ScanSummary {
    func listsCategory(for note: IntervalNote) -> Bool {
        guard let id = note.itemID, let record = items?[id], let expected = Self.categories[id] else { return false }
        return ownerIDs.contains(note.ownerID) && record.kind == expected.kind && record.scope == expected.scope
    }

    func reading(_ owner: String) -> ScanChange.Reading {
        if let value = size(owner) { return .exact(value) }
        if let value = legacySize(owner) { return .legacy(value) }
        if ownerIDs.contains(owner) || memberIDs(owner)?.isEmpty == false { return .unmeasured }
        guard items != nil else { return .noDetails }
        return Self.providers[owner] == nil ? .unmeasured : .notListed
    }

    func itemReading(_ id: String, parent: ScanChange.Reading, listed: Bool) -> ScanChange.Reading {
        guard let items else { return .noDetails }
        guard Self.categories[id] != nil else { return .unmeasured }
        guard items[id] != nil else { return parent == .unmeasured ? .unmeasured : .notListed }
        if listed, let bytes = itemSize(id) { return .exact(bytes) }
        return .unmeasured
    }
}

/// An observed event during the interval, independent of any measured change.
public struct IntervalNote: Equatable, Sendable {
    public let ownerID: String
    public let itemID: String?
    public let date: Date
    public let text: String
}

private extension RunRecord {
    /// Compare the actual work, ignoring display names, shortened target lists and later Trash events.
    func matchesExecution(of copy: RunRecord) -> Bool {
        guard started.savedSecond == copy.started.savedSecond, finished.savedSecond == copy.finished.savedSecond else { return false }
        return steps.elementsEqual(copy.steps) { a, b in
            // The compact execution line can omit a suffix still present in both plans.
            if case .clearFolder(let left, let root, _) = a.step.item.action,
               case .clearFolder(let right, let otherRoot, _) = b.step.item.action {
                guard root.utf8.elementsEqual(otherRoot.utf8), left.tool.utf8.elementsEqual(right.tool.utf8),
                      left.arguments.elementsEqual(right.arguments, by: { $0.utf8.elementsEqual($1.utf8) }) else { return false }
            }
            let commands = copy.isCompact && !isCompact ? a.compactCommands : a.executed
            return a.step.id == b.step.id && a.step.item.kind == b.step.item.kind
                && a.step.item.action == b.step.item.action && a.step.destination == b.step.destination
                && a.outcome == b.outcome && a.leftAlone == b.leftAlone && a.trashed == b.trashed
                && commands.elementsEqual(b.executed) { $0.utf8.elementsEqual($1.utf8) }
        }
    }
}

private extension RunRecord.StepResult {
    func observation(on date: Date) -> IntervalNote? {
        guard let record = ScanSummary.categories[step.id], record.kind == step.item.kind.rawValue,
              let owner = step.id.split(separator: "/").first.map(String.init) else { return nil }
        var status = outcome.isPartial || !leftAlone.isEmpty ? " · Partly cleaned" : ""
        if step.item.action == .pickToTrash {
            status += " · \(plural(trashed.count, "selected item")) moved to the Trash"
        } else if status.isEmpty {
            status = " cleaned"
        }
        let day = date.formatted(.dateTime.month(.abbreviated).day())
        return IntervalNote(ownerID: owner, itemID: step.id, date: date, text: "\(record.name)\(status) on \(day)")
    }

    func confirmsWork(compact: Bool) -> Bool {
        guard outcome.didRun, step.item.action.destination == step.destination, step.destination != .containerDisk else { return false }
        switch step.item.action {
        case .clearFolder(let command, _, _):
            // The executor records one joined line. Only the compact copy can shorten it.
            guard step.destination == .mac, !command.tool.isEmpty, executed.count == 1 else { return false }
            var planned = self
            planned.executed = [([command.tool] + command.arguments).joined(separator: " ")]
            let expected = compact ? planned.compactCommands : planned.executed
            return executed[0].utf8.elementsEqual(expected[0].utf8)
        case .moveToTrash, .pickToTrash:
            return !trashed.isEmpty
        default:
            return false
        }
    }
}

private extension History {
    func intervalNotes(_ earlier: ScanSummary, _ later: ScanSummary, unsavedRunIDs: Set<UUID>) -> [IntervalNote] {
        let start = earlier.date.savedSecond, end = later.date.savedSecond
        let ownerIDs = earlier.ownerIDs.union(later.ownerIDs)
        let eventScans = scans.filter { !$0.events.isEmpty && start < $0.date.savedSecond && $0.date.savedSecond <= end }
        // The saved start can lose almost a second. Exclude any second the scan could have occupied.
        let scanEnd = earlier.scanDuration.flatMap { duration in
            duration.isFinite && duration >= 0 ? start.addingTimeInterval(duration.rounded(.up)) : nil
        }
        var notes: [IntervalNote] = []
        var seen: [String: Set<String>] = [:]
        // An exact echo must stay excluded even if neither selected scan lists the category.
        if !eventScans.isEmpty {
            for run in runs {
                for result in run.steps {
                    guard let note = result.observation(on: run.started.savedSecond) else { continue }
                    seen[note.ownerID, default: []].insert(note.text)
                }
            }
        }
        for (id, copies) in Dictionary(grouping: runs, by: \.id) {
            // Prefer a full record so two full copies must also agree beyond the compact prefix.
            let run = copies.first(where: { !$0.isCompact }) ?? copies[0]
            let date = run.started.savedSecond, finish = run.finished.savedSecond
            let inInterval = scanEnd.map { $0 < date && date < finish && finish < end } ?? false
            guard inInterval, !unsavedRunIDs.contains(id),
                  !run.steps.contains(where: { $0.outcome == .failed(error: StepOutcome.interruptedMessage) }),
                  copies.count == 1 || copies.allSatisfy(run.matchesExecution) else { continue }
            for (index, result) in run.steps.enumerated() {
                guard copies.allSatisfy({ $0.steps[index].confirmsWork(compact: $0.isCompact) }),
                      let note = result.observation(on: date),
                      earlier.listsCategory(for: note) || later.listsCategory(for: note) else { continue }
                if !notes.contains(note) { notes.append(note) }
            }
        }
        // Older explicit scan observations have no item or cleanup identity.
        for scan in eventScans {
            for event in scan.events where ownerIDs.contains(event.ownerID) {
                guard seen[event.ownerID, default: []].insert(event.text).inserted else { continue }
                notes.append(IntervalNote(ownerID: event.ownerID, itemID: nil, date: scan.date, text: event.text))
            }
        }
        return notes.sorted { ($0.date, $0.ownerID, $0.text) < ($1.date, $1.ownerID, $1.text) }
    }
}

public struct ScanDigest: Equatable, Sendable {
    public static let firstScanText = "The next scan will show what changed."
    public struct Finding: Identifiable, Equatable, Sendable {
        public var id: String { change.id }
        public let change: ScanChange
        public let child: ScanChange?
        public let text: String
    }

    public let findings: [Finding]
    public let overflowCount: Int
    public let gapCount: Int

    public var overflowText: String? { overflowCount > 0 ? plural(overflowCount, "more change") : nil }
    public var gapText: String? { gapCount > 0 ? "\(plural(gapCount, "item")) couldn’t be compared" : nil }
    public var emptyText: String? {
        findings.contains(where: { $0.change.delta != nil }) ? nil : "No measured changes of 100 MB or more"
    }

    fileprivate init(owners: [ScanChange], items: [ScanChange], earlier: String, later: String) {
        let groups = Dictionary(grouping: items, by: \.ownerID)
        var rows: [Finding] = []
        for owner in owners {
            let children = groups[owner.id] ?? []
            // The owner represents the group when it qualifies. A surviving category
            // can still be significant when its parent cannot be compared or changes cancel.
            for row in owner.isFinding ? [owner] : children.filter(\.isFinding) {
                let name = row.id == owner.id ? owner.name : "\(owner.name) · \(row.name)"
                var text: String
                var child: ScanChange?
                if let bytes = row.listedBytes {
                    let size = ByteFormat.string(bytes)
                    text = row.after == .notListed
                        ? "\(name) was listed at \(size) on \(earlier). It wasn’t listed in this scan."
                        : "\(name) wasn’t listed on \(earlier). It was listed at \(size) on \(later)."
                } else {
                    text = "\(name) \(row.changeText(inSentence: true))."
                    if row.id == owner.id, children.count > 1, let largest = children.first, largest.isFinding, largest.delta != nil {
                        child = largest
                        text += " Its \(largest.name.lowercased()) \(largest.changeText(inSentence: true))."
                    }
                }
                rows.append(Finding(change: row, child: child, text: text))
            }
        }
        findings = Array(rows.sorted { ScanChange.largestFirst($0.change, $1.change) }.prefix(6))
        overflowCount = rows.count - findings.count
        // Count an unavailable total once, without counting its missing parts all over again.
        gapCount = owners.filter { $0.delta == nil && $0.listedBytes == nil }.count
    }
}

public struct OwnerChange: Equatable, Identifiable, Sendable {
    public var id: String { ownerID }
    public var ownerID: String
    public var name: String
    public var delta: Int64
    /// The owner's size in each scan; nil where it couldn't be measured.
    public var series: [Int64?]
    public var notes: [String]
}

public struct Forecast: Equatable, Sendable {
    public var daysUntilFull: Double
    public var bytesPerDay: Double
    /// The scans the trend is computed from, so the UI can say so.
    public var basedOn: ClosedRange<Date>
}

/// "1 item", "2 items", "30,496 store paths".
public func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String {
    "\(n.formatted()) \(n == 1 ? one : many ?? one + "s")"
}

/// Decimal sizes as Finder shows them ("16.7 GB", "240 MB", "0 bytes").
public enum ByteFormat {
    public static func string(_ bytes: Int64) -> String {
        let b = Double(abs(bytes))
        let sign = bytes < 0 ? "−" : ""
        switch b {
        case 0: return "0 bytes"
        case ..<1_000: return "\(sign)\(Int(b)) bytes"
        case ..<1_000_000: return "\(sign)\(Int((b / 1_000).rounded())) KB"
        case ..<1_000_000_000: return "\(sign)\(Int((b / 1_000_000).rounded())) MB"
        case ..<100_000_000_000: return sign + String(format: "%.1f GB", b / 1_000_000_000)
        case ..<1_000_000_000_000: return "\(sign)\(Int((b / 1_000_000_000).rounded())) GB"
        default: return sign + String(format: "%.1f TB", b / 1_000_000_000_000)
        }
    }
}

/// A measured value in a series, with the segment it belongs to: a nil value (not
/// measured) ends a segment, so charts don't draw a line across it.
public struct SeriesPoint: Equatable, Sendable {
    public var index: Int
    public var value: Int64
    public var segment: Int
    /// The only measured value in its segment: drawn as a point.
    public var isAlone: Bool
}

public func segmented(_ values: [Int64?], breakBefore: (Int) -> Bool = { _ in false }) -> [SeriesPoint] {
    var points: [SeriesPoint] = [], segment = 0
    for (i, v) in values.enumerated() {
        guard let v else { segment += 1; continue }
        if i > 0 && values[i - 1] != nil && breakBefore(i) { segment += 1 }
        points.append(SeriesPoint(index: i, value: v, segment: segment, isAlone: false))
    }
    let sizes = Dictionary(grouping: points, by: \.segment).mapValues(\.count)
    return points.map { var p = $0; p.isAlone = sizes[p.segment] == 1; return p }
}
