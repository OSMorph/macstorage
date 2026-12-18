import Foundation

/// The past scans and cleanups, oldest scan first.
public struct History: Codable, Equatable, Sendable {
    public var scans: [ScanSummary]
    public var runs: [RunRecord]

    public init(scans: [ScanSummary] = [], runs: [RunRecord] = []) {
        self.scans = scans.sorted { $0.date < $1.date }
        self.runs = runs
    }

    /// Growth history exists once there are two scans.
    public var hasComparison: Bool { scans.count >= 2 }

    /// Per-owner change between two scans, largest change first. An explanation is only
    /// attached when the event it describes happened inside the interval.
    public func changes(from: Int, to: Int) -> [OwnerChange] {
        guard from != to, scans.indices.contains(from), scans.indices.contains(to) else { return [] }
        let (a, b) = (min(from, to), max(from, to))
        let ids = Set(scans[a].owners.keys).union(scans[b].owners.keys)
        // An owner unmeasured at either end has no comparable change.
        return ids.compactMap { id in
            guard let end = scans[b].size(id), let start = scans[a].size(id) else { return nil }
            let notes = scans[(a + 1)...b].flatMap { s in s.events.filter { $0.ownerID == id }.map(\.text) }
            return OwnerChange(ownerID: id, name: scans[b].names[id] ?? scans[a].names[id] ?? id, delta: end - start,
                               series: scans.map { $0.size(id) }, notes: notes)
        }
        .filter { $0.delta != 0 }
        .sorted { abs($0.delta) > abs($1.delta) }
    }

    /// Days until the disk is full, from the trend over the most recent scans.
    /// Needs at least four weeks of scans; returns nil otherwise or if usage isn't growing.
    public func forecast(window: Int = 5, minimumSpan: TimeInterval = 28 * 86_400) -> Forecast? {
        let recent = Array(scans.suffix(window))
        guard let first = recent.first, let last = recent.last,
              last.date.timeIntervalSince(first.date) >= minimumSpan else { return nil }
        let days = last.date.timeIntervalSince(first.date) / 86_400
        let perDay = Double(last.used - first.used) / days
        guard perDay > 0 else { return nil }
        return Forecast(daysUntilFull: Double(last.free) / perDay, bytesPerDay: perDay, basedOn: first.date...last.date)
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
    /// Pass the saved snapshot, never a refreshed item list. A snapshot can have reached
    /// disk without its summary if saving stopped between the two writes.
    public func cacheChanges(for snapshot: Snapshot, unsavedRunIDs: Set<UUID> = []) -> [CacheChange] {
        let scanDate = snapshot.date.savedSecond
        guard !runs.isEmpty, !snapshot.isPartial, let latest = scans.max(by: { $0.date < $1.date }),
              latest.date.savedSecond == scanDate, scans.filter({ $0.date.savedSecond == scanDate }).count == 1,
              Set(snapshot.owners.map(\.id)).count == snapshot.owners.count else { return [] }
        var summary = ScanSummary(snapshot, events: latest.events)
        summary.date = latest.date
        guard summary == latest else { return [] }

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

/// What History keeps of each scan: totals per owner, not every item.
public struct ScanSummary: Codable, Equatable, Sendable {
    public var date: Date
    public var used: Int64
    public var free: Int64
    /// On-disk bytes by owner ID.
    public var owners: [String: Int64]
    public var names: [String: String]
    /// Things noticed in this scan that explain a change ("2 disk images added").
    public var events: [ScanEvent]
    /// Owners whose size on the Mac couldn't be measured in this scan (a VM disk not found):
    /// a gap in their history, not a zero.
    public var unmeasured: Set<String>? = nil

    /// How sizes were measured; nil for a scan recorded by version 0.1.0.
    public var format: Int? = Snapshot.currentFormat

    /// The owner's size in this scan, or nil when it wasn't measured. An owner that didn't
    /// exist is 0. Version 0.1.0 read the macOS and Nix volumes as the whole APFS
    /// container, so its sizes for them count as unmeasured.
    public func size(_ ownerID: String) -> Int64? {
        if unmeasured?.contains(ownerID) == true || (format == nil && Snapshot.legacyVolumeOwners.contains(ownerID)) { return nil }
        return owners[ownerID] ?? 0
    }

    public init(date: Date, used: Int64, free: Int64, owners: [String: Int64], names: [String: String], events: [ScanEvent] = []) {
        self.date = date
        self.used = used
        self.free = free
        self.owners = owners
        self.names = names
        self.events = events
    }

    public init(_ snapshot: Snapshot, events: [ScanEvent] = []) {
        self.init(date: snapshot.date, used: snapshot.disk.used, free: snapshot.disk.free,
                  owners: Dictionary(snapshot.owners.filter { $0.hostSizeUnknown != true }.map { ($0.id, $0.hostOnDisk) }, uniquingKeysWith: +),
                  names: Dictionary(snapshot.owners.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }), events: events)
        // A total that leaves out a whole item would read as a change once it's measured.
        let unknown = Set(snapshot.owners.filter { $0.hostSizeUnknown == true || $0.onDiskMeasure == .notMeasured || $0.isMissingParts }.map(\.id))
        unmeasured = unknown.isEmpty ? nil : unknown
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

public func segmented(_ values: [Int64?]) -> [SeriesPoint] {
    var points: [SeriesPoint] = [], segment = 0
    for (i, v) in values.enumerated() {
        guard let v else { segment += 1; continue }
        points.append(SeriesPoint(index: i, value: v, segment: segment, isAlone: false))
    }
    let sizes = Dictionary(grouping: points, by: \.segment).mapValues(\.count)
    return points.map { var p = $0; p.isAlone = sizes[p.segment] == 1; return p }
}
