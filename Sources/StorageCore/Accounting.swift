import Foundation

extension Sequence where Element == Int64 {
    /// Return nil if any addition overflows Int64. Legacy summary matching also uses signed readings.
    var byteTotal: Int64? {
        var total: Int64 = 0
        for bytes in self {
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow else { return nil }
            total = sum
        }
        return total
    }
}

/// Reclaimable space split by where it comes back. The three parts are never added
/// into one "freed" number in the UI, because they mean different things.
public struct Reclaimable: Equatable, Sendable {
    public var byDestination: [Destination: Int64] = [:]
    /// Destinations whose figure is partly an upper bound (unused Docker images share layers).
    public var upperBound: Set<Destination> = []
    /// Includes totals too large to represent, for which we know at least Int64.max.
    public var lowerBound: Set<Destination> = []

    /// True when part of the total is an upper bound.
    public var includesUpperBound: Bool { !upperBound.isEmpty }

    /// "≤ " or "≥ " for a destination whose figure isn't exact, "" otherwise.
    public func boundPrefix(_ d: Destination) -> String {
        if lowerBound.contains(d) { return "≥ " }
        return upperBound.contains(d) && self[d] > 0 ? "≤ " : ""
    }

    public func text(_ d: Destination) -> String {
        if upperBound.contains(d) && lowerBound.contains(d) { return "Mixed estimates" }
        return boundPrefix(d) + ByteFormat.string(self[d])
    }

    /// Even a zero lower bound represents work the app can still perform.
    public var visibleDestinations: [Destination] {
        Destination.allCases.filter { self[$0] > 0 || lowerBound.contains($0) }
    }

    public init() {}

    public subscript(_ d: Destination) -> Int64 { byDestination[d, default: 0] }

    /// Bars and map hatching cover Mac tools and Trash moves. A nil sum is larger
    /// than any bar's measured host size. Reductions inside a VM don't count.
    public var onHost: Int64? { Destination.allCases.filter(\.isOnHost).map { self[$0] }.byteTotal }

    mutating func add(_ item: Item) {
        guard let bytes = item.reclaimable.bytes, let d = item.action.destination else { return }
        let (sum, overflow) = self[d].addingReportingOverflow(bytes)
        byDestination[d] = overflow ? .max : sum
        if overflow { lowerBound.insert(d) }
        if item.reclaimableIsUpperBound && bytes > 0 { upperBound.insert(d) }
        if case .atLeast = item.reclaimable { lowerBound.insert(d) }
    }
}

/// Totals the Overview and the owner tables show, computed one way for every view.
public struct Accounting: Sendable {
    public let snapshot: Snapshot
    /// Items a cleanup acted on since the snapshot was taken (fully or partly): they no
    /// longer count as reclaimable.
    public let cleaned: Set<String>
    /// Of those, the ones only partly cleaned.
    public let partlyCleaned: Set<String>

    public init(_ snapshot: Snapshot, cleaned: Set<String> = [], partlyCleaned: Set<String> = []) {
        self.snapshot = snapshot
        self.cleaned = cleaned.union(partlyCleaned)
        self.partlyCleaned = partlyCleaned
    }

    /// What the app could clean in a tier, split by destination.
    public func reclaimable(tier: Tier) -> Reclaimable {
        var r = Reclaimable()
        for item in automaticItems where item.tier == tier { r.add(item) }
        return r
    }

    /// Safe items the user has to run themselves (they're not in the app's totals).
    public func userRunItems(tier: Tier) -> [Item] {
        allItems.filter { $0.tier == tier && !$0.action.isAutomatic && !cleaned.contains($0.id) }
    }

    /// Items with an unknown or unmeasured reclaimable size in a tier.
    public func unmeasuredCount(tier: Tier) -> Int {
        allItems.filter {
            $0.tier == tier && !cleaned.contains($0.id) && ($0.reclaimable.bytes == nil || $0.reclaimable == .atLeast(0))
        }.count
    }

    /// Review data on the Mac, excluding VM contents and their disk files. Nil if none was listed.
    public var reviewOnDisk: Measure? {
        var sizes: [Measure] = []
        for owner in snapshot.owners where owner.hostBytes == nil && owner.hostSizeUnknown != true {
            for item in owner.hostItems where item.tier == .review { sizes.append(item.onDisk) }
        }
        guard !sizes.isEmpty else { return nil }
        let known = sizes.compactMap(\.bytes)
        guard !known.isEmpty else { return sizes.contains(.unknown) ? .unknown : .notMeasured }
        guard let total = known.byteTotal else { return .atLeast(.max) }
        return known.count == sizes.count && sizes.allSatisfy(\.isExact) ? .bytes(total) : .atLeast(total)
    }

    /// Reclaimable bytes for one owner, excluding cleaned items.
    public func reclaimable(owner: Owner) -> Reclaimable {
        var r = Reclaimable()
        for item in owner.items where item.tier.isCleanable && !cleaned.contains(item.id) { r.add(item) }
        return r
    }

    /// How an owner's reclaimable column reads: sizes per destination (never added up),
    /// "Unknown", "0 bytes" or "Cleaned today".
    public func reclaimableLabel(owner: Owner) -> ReclaimableLabel {
        let r = reclaimable(owner: owner)
        if !r.visibleDestinations.isEmpty { return .bytes(r) }
        if owner.items.contains(where: { partlyCleaned.contains($0.id) }) { return .partlyCleaned }
        if owner.items.contains(where: { cleaned.contains($0.id) }) { return .cleaned }
        let undecided = owner.items.contains { $0.reclaimable == .unknown && $0.tier != .leaveAlone && $0.tier != .notRemovable }
        return undecided ? .unknown : .none
    }

    /// Every kind has a total (zero if absent) unless the sum exceeds Int64.
    public var onDiskByKind: [OwnerKind: Int64] {
        OwnerKind.allCases.reduce(into: [:]) { totals, kind in
            totals[kind] = snapshot.owners.lazy.filter { $0.kind == kind }.flatMap(\.hostParts).byteTotal
        }
    }

    public var attributedOnDisk: Int64? { snapshot.owners.lazy.flatMap(\.hostParts).byteTotal }

    private var lowerBoundKinds: Set<OwnerKind> {
        Set(snapshot.owners.compactMap { owner in
            switch owner.onDiskMeasure {
            case .atLeast: owner.kind
            case .notMeasured where owner.isMissingParts: owner.kind
            default: nil
            }
        })
    }

    public var attributedText: String {
        let bytes = attributedOnDisk
        return (bytes == nil || !lowerBoundKinds.isEmpty ? "≥ " : "") + ByteFormat.string(bytes ?? .max)
    }

    /// Unaccounted space on the Data volume, falling back to the whole disk.
    /// Neither figure is available without valid disk capacity.
    public var unattributedOnDisk: Int64? {
        snapshot.unattributed ?? remainingOnDisk
    }

    private var remainingOnDisk: Int64? {
        guard snapshot.disk.isValid else { return nil }
        // A sum beyond Int64 exceeds every possible reading of used space.
        guard let accounted = attributedOnDisk else { return 0 }
        return max(0, snapshot.disk.used - accounted)
    }

    /// The disk bar: owners by kind, then what no owner accounts for, then free space.
    /// Together they add up to the disk's capacity (unless owners overlap, which the
    /// accounting avoids).
    public var diskSegments: [DiskSegment] {
        guard let remaining = remainingOnDisk else { return [] }
        let byKind = onDiskByKind, partial = lowerBoundKinds
        var segments = OwnerKind.allCases.map {
            DiskSegment(id: $0.rawValue, label: $0.label, kind: $0, bytes: byKind[$0] ?? .max,
                        isLowerBound: byKind[$0] == nil || partial.contains($0))
        }
        let unattributed = snapshot.unattributed
        segments.append(DiskSegment(id: "unattributed", label: "Not attributed yet", bytes: unattributed ?? remaining))
        // Space used outside the Data volume that no owner accounts for: Recovery, other
        // volumes, the container's own reserve. (APFS charges a local snapshot to its volume,
        // so the Data volume's snapshots are in its used space.) Without the Data volume's
        // size, it's all unattributed.
        if let unattributed {
            segments.append(DiskSegment(id: "other", label: "Other volumes", bytes: max(0, remaining - unattributed)))
        }
        segments.append(DiskSegment(id: "free", label: "Free", bytes: snapshot.disk.free))
        return segments
    }

    private var allItems: [Item] { snapshot.owners.flatMap(\.items) }
    private var automaticItems: [Item] { allItems.filter { $0.isAutomaticCleanup && !cleaned.contains($0.id) } }
}

public struct DiskSegment: Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    /// The owner kind it stands for, or nil for unattributed, other and free space.
    public var kind: OwnerKind?
    public var bytes: Int64
    public var isLowerBound: Bool
    public var bytesText: String { (isLowerBound ? "≥ " : "") + ByteFormat.string(bytes) }

    public init(id: String, label: String, kind: OwnerKind? = nil, bytes: Int64, isLowerBound: Bool = false) {
        self.id = id
        self.label = label
        self.kind = kind
        self.bytes = bytes
        self.isLowerBound = isLowerBound
    }
}

public enum ReclaimableLabel: Equatable, Sendable {
    case bytes(Reclaimable)
    case unknown
    case cleaned
    case partlyCleaned
    case none
}
