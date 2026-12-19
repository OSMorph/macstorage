import Foundation

/// One step of a cleanup: an item, the targets the user approved, and how it's bound.
public struct CleanupStep: Codable, Equatable, Identifiable, Sendable {
    public var item: Item
    public var ownerName: String
    /// Exactly what this step removes. For picked Review items, only the picked entries.
    public var approvedTargets: [Target]
    public var expectedBytes: Int64
    public var destination: Destination

    public var id: String { item.id }

    /// "≤ " when the expected figure is an upper bound, "≥ " when it's a lower bound (even
    /// of zero: a walk that read nothing isn't an exact zero).
    public var boundPrefix: String {
        if case .atLeast = item.reclaimable, item.action != .pickToTrash { return "≥ " }
        return item.reclaimableIsUpperBound && expectedBytes > 0 ? "≤ " : ""
    }

    /// The expected figure with its bound: "≤ 7.5 GB".
    public var expectedText: String { boundPrefix + ByteFormat.string(expectedBytes) }

    public init(item: Item, ownerName: String, approvedTargets: [Target], expectedBytes: Int64, destination: Destination) {
        self.item = item
        self.ownerName = ownerName
        self.approvedTargets = approvedTargets
        self.expectedBytes = expectedBytes
        self.destination = destination
    }
}

private extension Array where Element == CleanupStep {
    /// Opposing bounds do not establish a total.
    var combinedEstimate: String? {
        let prefixes = Set(map(\.boundPrefix))
        if prefixes.contains("≤ ") && prefixes.contains("≥ ") { return nil }
        guard let total = lazy.map(\.expectedBytes).byteTotal else {
            return prefixes.contains("≤ ") ? nil : "≥ " + ByteFormat.string(.max)
        }
        return (prefixes.contains("≤ ") ? "≤ " : prefixes.contains("≥ ") ? "≥ " : "") + ByteFormat.string(total)
    }
}

/// What the user is asked to approve. Built only from what the rules allow.
public struct CleanupPlan: Codable, Equatable, Sendable {
    public var steps: [CleanupStep]
    public var previewTime: Date

    /// - Parameters:
    ///   - selected: IDs of automatic items the user ticked.
    ///   - picks: Review items with the entries the user picked, by item ID.
    public init(snapshot: Snapshot, selected: Set<String>, picks: [String: [Target]], cleaned: Set<String> = [], previewTime: Date = .now) {
        var steps: [CleanupStep] = []
        for owner in snapshot.owners {
            for item in owner.items where !cleaned.contains(item.id) {
                if item.isAutomaticCleanup, selected.contains(item.id), let d = item.action.destination {
                    steps.append(CleanupStep(item: item, ownerName: owner.name, approvedTargets: item.targets,
                                             expectedBytes: item.reclaimable.bytes ?? 0, destination: d))
                } else if item.action == .pickToTrash, let picked = picks[item.id], !picked.isEmpty {
                    // Only the item's own entries, with the sizes the scan measured.
                    let ids = Set(picked.map(\.id))
                    let allowed = item.targets.filter { ids.contains($0.id) }
                    guard !allowed.isEmpty else { continue }
                    steps.append(CleanupStep(item: item, ownerName: owner.name, approvedTargets: allowed,
                                             expectedBytes: allowed.compactMap(\.bytes).reduce(0, +), destination: .trash))
                }
            }
        }
        // By tier, keeping scan order within a tier.
        self.steps = steps.enumerated().sorted { ($0.element.item.tier, $0.offset) < ($1.element.item.tier, $1.offset) }.map(\.element)
        self.previewTime = previewTime
    }

    /// A destination's expected total with its bound ("≤ 7.5 GB"), or "Mixed estimates".
    public func expectedText(_ d: Destination) -> String { steps.filter { $0.destination == d }.combinedEstimate ?? "Mixed estimates" }

    /// Steps holding files the user picked themselves. They need an extra confirmation.
    public var pickedSteps: [CleanupStep] { steps.filter { $0.item.tier == .review } }
}

/// What actually happened to one step.
public enum StepOutcome: Codable, Equatable, Sendable {
    /// Everything approved was removed. `measured` is what the app re-measured afterwards,
    /// or nil when the space can't be re-measured (it then shows the prediction as such).
    case done(measured: Int64?)
    /// Some targets were removed and some weren't; `problems` says which and why.
    case partial(measured: Int64?, problems: [String])
    /// The re-check found the scope changed (or a guard refused); nothing was removed.
    case skipped(reason: String)
    /// The step never started: the run was stopped, or an earlier step failed.
    case notRun(reason: String)
    case failed(error: String)

    /// The journal stores this failure until the step's outcome is known.
    package static let interruptedMessage = "The app quit while this step was running, so its outcome wasn't recorded. Scan again to see what's left."

    /// Start the app's advice on a new line after the tool's diagnostic.
    public static func failedWithPossibleRemovals(_ diagnostic: String) -> Self {
        .failed(error: diagnostic + "\nThe tool may have removed some targets before it failed. Scan again to see what's left.")
    }

    /// True when the step removed something (all or part of what was approved).
    public var didRun: Bool {
        switch self {
        case .done, .partial: true
        default: false
        }
    }

    public var measured: Int64? {
        switch self {
        case .done(let m), .partial(let m, _): m
        default: nil
        }
    }

    public var isDone: Bool { if case .done = self { true } else { false } }
    public var isPartial: Bool { if case .partial = self { true } else { false } }

    /// The run stops after a step that failed or only partly succeeded.
    public var stopsRun: Bool {
        switch self {
        case .failed, .partial: true
        default: false
        }
    }
}

/// One entry moved to the Trash: where it was, where it landed, and what it was.
public struct TrashEntry: Codable, Equatable, Sendable {
    public var original: String
    public var landed: String
    /// The landed object's identity, so only this exact object can be deleted later.
    public var identity: FileIdentity?
    public var bytes: Int64
    /// True for files the user picked themselves (Review items).
    public var picked: Bool
    /// True when `bytes` couldn't be measured completely (the scan's figure stands in).
    public var isEstimate: Bool {
        get { estimate ?? false }
        set { estimate = newValue ? true : nil }
    }
    private var estimate: Bool?

    public init(original: String, landed: String, identity: FileIdentity?, bytes: Int64, picked: Bool, isEstimate: Bool = false) {
        self.original = original
        self.landed = landed
        self.identity = identity
        self.bytes = bytes
        self.picked = picked
        self.isEstimate = isEstimate
    }
}

extension Array where Element == TrashEntry {
    /// Their total, with "≈ " when any size is an estimate.
    public var bytesText: String {
        (contains(where: \.isEstimate) ? "≈ " : "") + ByteFormat.string(map(\.bytes).reduce(0, +))
    }
}

/// Free space on the Mac's own disk, read once before and once after a cleanup run or a
/// later deletion from the Trash. nil is a reading that failed or wasn't taken; 0 is a real
/// reading. The change includes everything else happening on the Mac at the time.
public struct FreeSpace: Codable, Equatable, Sendable {
    public var before: Int64?
    public var after: Int64?

    public init(before: Int64?, after: Int64?) {
        self.before = before
        self.after = after
    }

    /// after − before, when both were read.
    public var change: Int64? {
        guard let before = Self.reading(self.before), let after = Self.reading(self.after) else { return nil }
        return after - before
    }

    /// "Free space on your Mac rose by 3.0 GB", "… fell by …", "… was unchanged", or
    /// "Free space change wasn't measured" when either reading is missing.
    public var headline: String {
        guard let change else { return "Free space change wasn't measured" }
        if change == 0 { return "Free space on your Mac was unchanged" }
        return "Free space on your Mac \(change > 0 ? "rose" : "fell") by \(ByteFormat.string(abs(change)))"
    }

    /// "24.0 GB before · 27.0 GB after", a single reading in its place ("24.0 GB before ·
    /// not measured after"), or nil when neither was read.
    public var readingsText: String? {
        let readings = [(Self.reading(before), "before"), (Self.reading(after), "after")]
        guard readings.contains(where: { $0.0 != nil }) else { return nil }
        return readings
            .map { reading, when in reading.map { "\(ByteFormat.string($0)) \(when)" } ?? "not measured \(when)" }
            .joined(separator: " · ")
    }

    /// Said with every measured change, whatever its size: the readings can't attribute it.
    func caveat(cause: String) -> String? {
        change.map { _ in "Other activity on this Mac affects free space. We can't tell how much of the change came from \(cause)." }
    }

    /// A negative reading isn't one.
    fileprivate static func reading(_ bytes: Int64?) -> Int64? { bytes.flatMap { $0 >= 0 ? $0 : nil } }
}

/// Allocated bytes at the same resolved folder before and after a complete measurement.
/// The step's measured reduction still uses private bytes.
public struct CacheSizes: Codable, Equatable, Sendable {
    public var before: Int64
    public var after: Int64
    public var resolvedRoot: String

    public init(before: Int64, after: Int64, resolvedRoot: String) {
        self.before = before
        self.after = after
        self.resolvedRoot = resolvedRoot
    }
}

/// The single record of a cleanup run. Results, the receipt and History all read it.
public struct RunRecord: Codable, Equatable, Identifiable, Sendable {
    public struct StepResult: Codable, Equatable, Sendable {
        public var step: CleanupStep
        public var outcome: StepOutcome
        /// Every command the app started, in order, including one that failed (its
        /// failure is noted after it). Empty for Trash moves.
        public var executed: [String]
        /// What actually went to the Trash.
        public var trashed: [TrashEntry]
        /// Approved targets the app deliberately didn't touch, and why (changed since the
        /// scan, already gone, its checkout is in use again…). Not a failure: the run goes on.
        public var leftAlone: [String]
        public var cacheSizes: CacheSizes?

        public init(step: CleanupStep, outcome: StepOutcome, executed: [String] = [], trashed: [TrashEntry] = [],
                    leftAlone: [String] = [], cacheSizes: CacheSizes? = nil) {
            self.step = step
            self.outcome = outcome
            self.executed = executed
            self.trashed = trashed
            self.leftAlone = leftAlone
            self.cacheSizes = cacheSizes
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            step = try c.decode(CleanupStep.self, forKey: .step)
            outcome = try c.decode(StepOutcome.self, forKey: .outcome)
            executed = try c.decode([String].self, forKey: .executed)
            trashed = try c.decode([TrashEntry].self, forKey: .trashed)
            leftAlone = try c.decodeIfPresent([String].self, forKey: .leftAlone) ?? []
            cacheSizes = try c.decodeIfPresent(CacheSizes.self, forKey: .cacheSizes)
        }

        /// The command evidence retained in History's compact copy.
        package var compactCommands: [String] {
            guard executed.count > 3 || executed.contains(where: { $0.count > 2_000 }) else { return executed }
            return executed.prefix(3).map { $0.count > 2_000 ? String($0.prefix(2_000)) + " …" : $0 }
                + (executed.count > 3 ? ["… and \(plural(executed.count - 3, "more command")) (see the receipt)"] : [])
        }

        /// "Done", "Partly done", "Partly done (some left alone)", "Skipped", "Not run" or "Failed".
        public var outcomeLabel: String {
            switch outcome {
            case .done: leftAlone.isEmpty ? "Done" : "Partly done (some left alone)"
            case .partial: "Partly done"
            case .skipped: "Skipped"
            case .notRun: "Not run"
            case .failed: "Failed"
            }
        }

        /// What the step did to space, beside its prediction: "2.9 GB measured reduction ·
        /// predicted 3.0 GB", "Not re-measured · …", "8.0 GB moved · …" (what actually went
        /// to the Trash), "Effect unknown · …" for a failure, "Nothing removed" or "Not started".
        public var effectText: String {
            let predicted = "predicted \(step.expectedText)"
            switch outcome {
            case .skipped: return "Nothing removed"
            case .notRun: return "Not started"
            case .failed: return "Effect unknown · \(predicted)"
            case .done(let measured), .partial(let measured, _):
                if step.destination == .trash { return "\(trashed.bytesText) moved · \(predicted)" }
                return (measured.map { "\(ByteFormat.string($0)) measured reduction" } ?? "Not re-measured") + " · \(predicted)"
            }
        }

        /// What a measured reduction covers when it's wider than the step's own targets:
        /// "Measured across the whole /nix volume".
        public var scopeText: String? {
            outcome.measured == nil || step.destination == .trash ? nil : step.item.kind.measurementScope
        }

        var isFailed: Bool { if case .failed = outcome { true } else { false } }
    }

    /// Permanently deleting some of this run's Trash entries, after the run. Its own event,
    /// with its own date and free-space readings: it never changes what the run reported.
    public struct TrashDeletion: Codable, Equatable, Sendable {
        public var date: Date
        /// The entries deleted, with their sizes when deleted (which may differ from when moved).
        public var deleted: [TrashEntry]
        /// Entries the app couldn't verify or delete.
        public var refused: [String]
        public var freeSpace: FreeSpace?

        public init(date: Date, deleted: [TrashEntry], refused: [String], freeSpace: FreeSpace? = nil) {
            self.date = date
            self.deleted = deleted
            self.refused = refused
            self.freeSpace = freeSpace
        }

        public var includedPickedFiles: Bool { deleted.contains(where: \.picked) }

        /// "Deleted later from the Trash · 6.0 GB", or "No confirmed deletions from the Trash":
        /// a removal that failed may still have removed part of an entry.
        public var title: String {
            deleted.isEmpty ? "No confirmed deletions from the Trash" : "Deleted later from the Trash · \(deleted.bytesText)"
        }

        /// Free space read for this deletion alone; a record without readings has two missing ones.
        public var freeSpaceReadings: FreeSpace { freeSpace ?? FreeSpace(before: nil, after: nil) }
        public var freeSpaceCaveat: String? { freeSpaceReadings.caveat(cause: "this deletion") }
    }

    public var id: UUID
    public var started: Date
    public var finished: Date
    public var steps: [StepResult]
    public var trashDeletions: [TrashDeletion]
    /// Read before the first step and after the last. A journal written before a step has
    /// only `before`; records saved before 0.2.0 have none.
    public var freeSpace: FreeSpace?
    /// True for the compact copy History keeps (target lists and commands shortened).
    /// The full record is stored separately.
    public var isCompact: Bool {
        get { compact ?? false }
        set { compact = newValue ? true : nil }
    }
    private var compact: Bool?

    /// Without an end reading, `finished` may only be a journal checkpoint.
    public var endReadingDate: Date? {
        FreeSpace.reading(freeSpace?.after) == nil ? nil : finished
    }

    public init(id: UUID = UUID(), started: Date, finished: Date, steps: [StepResult], trashDeletions: [TrashDeletion] = [], freeSpace: FreeSpace? = nil) {
        self.id = id
        self.started = started
        self.finished = finished
        self.steps = steps
        self.trashDeletions = trashDeletions
        self.freeSpace = freeSpace
    }

    /// Steps that removed everything approved.
    public var doneCount: Int { steps.filter { $0.outcome.isDone && $0.leftAlone.isEmpty }.count }
    /// Steps that removed part of what was approved: stopped by a problem, or with targets left alone.
    public var partialCount: Int { steps.filter { $0.outcome.isPartial || ($0.outcome.isDone && !$0.leftAlone.isEmpty) }.count }

    /// "3 of 5 steps done, 1 partly done"
    public var progressText: String {
        "\(doneCount) of \(plural(steps.count, "step")) done" + (partialCount > 0 ? ", \(partialCount) partly done" : "")
    }

    /// "11 of 13 steps done, 1 partly done, 1 skipped." The same everywhere a run is summed up.
    public var summaryText: String {
        func count(_ match: (StepOutcome) -> Bool) -> Int { steps.filter { match($0.outcome) }.count }
        let skipped = count { if case .skipped = $0 { true } else { false } }
        let failed = count { if case .failed = $0 { true } else { false } }
        let notRun = count { if case .notRun = $0 { true } else { false } }
        return progressText + (skipped > 0 ? ", \(skipped) skipped" : "") + (failed > 0 ? ", \(failed) failed" : "")
            + (notRun > 0 ? ", \(notRun) not run" : "") + "."
    }

    /// Everything this run put in the Trash, the user's own files first.
    public var trashed: [TrashEntry] {
        steps.flatMap(\.trashed).sorted { $0.picked && !$1.picked }
    }

    /// This run's entries that are still in the Trash, as far as this record knows.
    public var stillInTrash: [TrashEntry] {
        let gone = Set(trashDeletions.flatMap(\.deleted).map(\.landed))
        return trashed.filter { !gone.contains($0.landed) }
    }

    /// What Results, History and the receipt say about the run.
    public var summary: RunSummary { RunSummary(self) }
}

/// A run summed up once for every place that shows it: the outcome first, then free space
/// on the Mac, then each destination on its own. Nothing here adds destinations together,
/// adds the free-space change to them, or changes when something is later deleted from the Trash
/// (except `remaining`).
public struct RunSummary: Equatable, Sendable {
    /// One destination's result. Never summed with another.
    public struct Column: Equatable, Sendable {
        public var destination: Destination
        /// "Mac tool measurements", "Moved to the Trash" or "Inside container VMs".
        public var title: String
        /// "5.0 GB reduction", "8.0 GB moved", "0 bytes measured reduction", "Not re-measured",
        /// "Failed · effect unknown" or "No steps ran".
        public var amount: String
        /// What the amount can and can't say ("Moved items still take space until deleted.").
        public var note: String?
        /// In order: "Predicted ≤ 5.5 GB for steps that ran", "1 step not re-measured",
        /// "1 failed step not included · effect unknown".
        public var details: [String]
    }

    /// "11 of 13 steps done, 1 partly done, 1 skipped."
    public var outcome: String
    public var freeSpace: FreeSpace
    /// Said with every measured change.
    public var freeSpaceCaveat: String?
    /// Destinations the run had steps for, in a fixed order.
    public var columns: [Column]
    /// "2.0 GB remaining in this record" once anything was deleted later: entries this record
    /// still lists, at their sizes when moved. Finder may have moved them since.
    public var remaining: String?

    init(_ run: RunRecord) {
        outcome = run.summaryText
        freeSpace = run.freeSpace ?? FreeSpace(before: nil, after: nil)
        freeSpaceCaveat = freeSpace.caveat(cause: "this cleanup")
        columns = Destination.allCases.compactMap { d in Self.column(d, run.steps.filter { $0.step.destination == d }) }
        remaining = run.trashDeletions.isEmpty ? nil : "\(run.stillInTrash.bytesText) remaining in this record"
    }

    /// The figures cover steps that removed something (done or partly done). Failed steps
    /// are named outside them: a failure's effect is unknown, not zero.
    private static func column(_ d: Destination, _ results: [RunRecord.StepResult]) -> Column? {
        guard !results.isEmpty else { return nil }
        let ran = results.filter(\.outcome.didRun), failed = results.filter(\.isFailed).count
        let measured = ran.compactMap(\.outcome.measured)
        let amount: String
        if ran.isEmpty {
            // A skipped Trash step may have tried to move every target and moved none.
            if failed > 0 { amount = "Failed · effect unknown" }
            else if results.contains(where: { if case .skipped = $0.outcome { true } else { false } }) { amount = "Nothing removed" }
            else { amount = "No steps ran" }
        }
        else if d == .trash { amount = "\(ran.flatMap(\.trashed).bytesText) moved" }
        else if measured.isEmpty { amount = "Not re-measured" }
        else if let total = measured.byteTotal { amount = total == 0 ? "0 bytes measured reduction" : "\(ByteFormat.string(total)) reduction" }
        else { amount = "Total reduction too large to display" }

        var details: [String] = []
        if !ran.isEmpty {
            let predicted = ran.map(\.step).combinedEstimate
            details.append(predicted.map { "Predicted \($0) for steps that ran" } ?? "Predicted for steps that ran: mixed estimates")
            if d != .trash, !measured.isEmpty, measured.count < ran.count { details.append("\(plural(ran.count - measured.count, "step")) not re-measured") }
            if failed > 0 { details.append("\(plural(failed, "failed step")) not included · effect unknown") }
        }
        let title: String, note: String?
        switch d {
        case .mac:
            title = "Mac tool measurements"
            if ran.isEmpty { note = nil }
            else if measured.isEmpty { note = "No tool measurement available." }
            else if measured.count < ran.count || failed > 0 { note = "Only measured reductions are shown." }
            else { note = "Measured after each step" }
        case .trash:
            title = "Moved to the Trash"
            note = ran.isEmpty ? nil : "Moved items still take space until deleted."
        case .containerDisk:
            title = "Inside container VMs"
            note = ran.isEmpty ? nil : "Space inside a VM may stay in its disk file."
        }
        return Column(destination: d, title: title, amount: amount, note: note, details: details)
    }
}

extension ItemKind {
    /// What a measured reduction covers, when it's wider than the step's own targets.
    public var measurementScope: String? {
        switch self {
        case .nixDeadPaths: "Measured across the whole /nix volume"
        case .dockerBuildCache: "Measured across the engine's whole build cache"
        case .dockerUnusedImages, .podmanUnusedImages: "Measured across all images in this engine"
        default: nil
        }
    }
}

public enum Receipt {
    /// Said when only History's compact copy of a run is left.
    static let partialNote = "Partial receipt. The full list isn't available."

    /// The plain-text receipt, the same in History and in the saved file: the run's
    /// outcome, free space and destinations, then each step (outcome, what ran, what moved,
    /// what was left alone and the approved list), then each later deletion from the Trash.
    public static func text(_ run: RunRecord) -> String {
        let summary = run.summary
        var timing = "Started \(run.started.formatted(date: .abbreviated, time: .shortened))"
        if let end = run.endReadingDate {
            timing += " · finished \(end.formatted(date: .abbreviated, time: .shortened))"
        }
        var lines = ["macstorage cleanup receipt", "\(timing): \(summary.outcome)"]
        if run.isCompact { lines.append(partialNote) }
        lines += freeSpaceLines(summary.freeSpace, caveat: summary.freeSpaceCaveat)
        for c in summary.columns {
            lines.append("\(c.title): \(c.amount)")
            if let note = c.note { lines.append("  " + note) }
            lines += c.details.map { "  " + $0 }
        }
        lines.append("")
        for r in run.steps {
            let s = r.step
            lines.append("\(r.outcomeLabel.uppercased()) · \(s.ownerName) · \(s.item.name) · \(r.effectText)")
            if let scope = r.scopeText { lines.append("  " + scope) }
            switch r.outcome {
            case .done: break
            case .partial(_, let problems): lines += problems.map { "  Problem: \($0)" }
            case .skipped(let why), .notRun(let why): lines.append("  " + why)
            case .failed(let error): lines.append("  Error: " + error.replacingOccurrences(of: "\n", with: "\n  "))
            }
            if !r.executed.isEmpty {
                lines.append("  Commands run:")
                lines += r.executed.map { "    \($0)" }
            }
            if !r.trashed.isEmpty {
                lines.append("  Moved to the Trash:")
                lines += r.trashed.map { "    \($0.original)" }
            }
            if !r.leftAlone.isEmpty {
                lines.append("  Left alone:")
                lines += r.leftAlone.map { "    \($0)" }
            }
            // The approved list, always: a folder-clearing command doesn't name what it removed.
            if !s.approvedTargets.isEmpty {
                let approved = run.isCompact ? "Approved targets still on record" : "Approved (\(plural(s.approvedTargets.count, s.item.targetUnit)))"
                // The journal can lack an execution record even when the command started.
                // A skipped Trash step can mean every move was attempted and failed.
                let label: String
                switch r.outcome {
                case .failed where r.executed.isEmpty && r.trashed.isEmpty && r.leftAlone.isEmpty:
                    label = approved + " · execution unknown"
                case .notRun:
                    label = "Planned, not executed"
                case .skipped where s.destination != .trash:
                    label = "Planned, not executed"
                default:
                    label = approved
                }
                lines.append("  \(label):")
                lines += s.approvedTargets.map { "    \($0.id)" }
            }
            lines.append("")
        }
        for d in run.trashDeletions {
            lines.append(d.title)
            lines.append("  \(d.date.formatted(date: .abbreviated, time: .shortened)) · \(plural(d.deleted.count, "item"))\(d.includedPickedFiles ? ", including your picked files" : "")")
            lines += d.deleted.map { "    \($0.original)" }
            lines += freeSpaceLines(d.freeSpaceReadings, caveat: d.freeSpaceCaveat).map { "  " + $0 }
            if !d.refused.isEmpty {
                lines.append("  Couldn't verify or finish deleting:")
                lines += d.refused.map { "    \($0)" }
            }
            lines.append("")
        }
        if let remaining = summary.remaining { lines.append(remaining) }
        return lines.joined(separator: "\n")
    }

    private static func freeSpaceLines(_ f: FreeSpace, caveat: String?) -> [String] {
        [f.headline, f.readingsText, caveat].compactMap { $0 }
    }
}

/// What runs after a snapshot changed about its items, so the UI can mark them without a
/// new scan. Derived from History, so it survives relaunches.
public struct CleanupState: Equatable, Sendable {
    /// Items whose step finished completely, with the run that did it.
    public var cleaned: [String: UUID] = [:]
    /// Items whose step removed only part of what was approved, or left some alone. Like
    /// cleaned items, they leave the totals and Cleanup until a new scan.
    public var partlyCleaned: [String: UUID] = [:]
    /// Entries of pickable items that are already in the Trash.
    public var removedPicks: [String: Set<String>] = [:]
    /// Items whose step was skipped because their list changed: not ticked again until a new scan.
    public var skipped: Set<String> = []

    public init() {}

    public init(runs: [RunRecord], after date: Date) {
        for run in runs.sorted(by: { $0.started < $1.started }) where run.started > date {
            for r in run.steps { record(r, run: run.id) }
        }
    }

    public mutating func record(_ r: RunRecord.StepResult, run: UUID) {
        let id = r.step.item.id
        // A changed list stays unticked until a new scan. Trash steps skip for reasons that
        // pass (a running app), so they stay ticked.
        if case .skipped = r.outcome {
            // A Trash step skipped because an app was running stays ticked; one whose targets
            // all changed can't succeed until a new scan.
            if r.step.destination != .trash || !r.leftAlone.isEmpty { skipped.insert(id) }
            return
        }
        guard r.outcome.didRun else { return }
        if r.step.item.action == .pickToTrash {
            removedPicks[id, default: []].formUnion(r.trashed.map(\.original))
        } else if r.outcome.isDone && r.leftAlone.isEmpty {
            cleaned[id] = run
            partlyCleaned[id] = nil
        } else {
            // Partly done, or done with some left alone: what's left is unknown until a new
            // scan, so the item leaves the totals and Cleanup, marked partly cleaned.
            partlyCleaned[id] = run
        }
    }
}
