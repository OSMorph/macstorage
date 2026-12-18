import Foundation
import StorageCore

/// Keeps the latest snapshot, the history and every cleanup run as files in
/// ~/Library/Application Support/macstorage. Nothing leaves the Mac.
///
/// - `history.json`: scan summaries and a compact copy of each run, small enough to load
///   at launch.
/// - `Runs/<id>.json`: each run in full, the authoritative record.
/// - `Receipts/*.txt`: each run's receipt, written from the full record.
///
/// Methods do file I/O synchronously; call them off the main actor.
public struct HistoryStore: Sendable {
    public let folder: URL
    /// Read-modify-write of history.json happens from the run journal and the app at once.
    private static let lock = NSLock()

    public init(folder: URL = URL.applicationSupportDirectory.appending(path: "macstorage", directoryHint: .isDirectory)) {
        self.folder = folder
    }

    private var snapshotURL: URL { folder.appending(path: "latest-scan.json") }
    private var historyURL: URL { folder.appending(path: "history.json") }
    private func runURL(_ id: UUID) -> URL { folder.appending(path: "Runs/\(id.uuidString).json") }

    /// The latest scan. One saved by version 0.1.0 has its misread volume sizes marked not measured.
    public func loadSnapshot() -> Snapshot? { (load(snapshotURL) as Snapshot?)?.migrated() }

    public enum StoreError: Error, LocalizedError {
        case unreadableHistoryNotPreserved

        public var errorDescription: String? {
            "history.json can't be read and couldn't be set aside, so the app won't overwrite it"
        }
    }

    /// The history, or an empty one if there is none yet (or it can't be read).
    public func loadHistory() -> History {
        Self.lock.withLock { (try? unlockedHistory()) ?? History() }
    }

    /// A file that exists but can't be read is moved aside under a unique name, never
    /// overwritten, so a format change or damage loses nothing. If it can't be set aside,
    /// this throws, and saving stops rather than replacing it.
    private func unlockedHistory() throws -> History {
        guard FileManager.default.fileExists(atPath: historyURL.path) else { return History() }
        if let history: History = load(historyURL) { return history }
        let aside = folder.appending(path: "history-unreadable-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).json")
        do {
            try FileManager.default.moveItem(at: historyURL, to: aside)
        } catch {
            throw StoreError.unreadableHistoryNotPreserved
        }
        return History()
    }

    public func save(_ snapshot: Snapshot) throws {
        try Self.lock.withLock {
            var history = try unlockedHistory()
            // ISO dates lose fractions, and identical owner totals can hide different
            // caches. Record a tie before replacing the detail so a crash between
            // writes can't pair the new detail with a unique older summary.
            let second = snapshot.date.timeIntervalSince1970.rounded(.down)
            let collision = history.scans.contains { $0.date.timeIntervalSince1970 == second }
            history.scans.append(ScanSummary(snapshot))
            if !collision { try write(snapshot, to: snapshotURL) }
            try write(history, to: historyURL)
            if collision {
                do { try write(snapshot, to: snapshotURL) }
                catch {
                    // Restore the old pair for a retry. If even this write fails,
                    // the tie still prevents advice from using mismatched files.
                    history.scans.removeLast()
                    try? write(history, to: historyURL)
                    throw error
                }
            }
        }
    }

    /// Adds or replaces a cleanup run (a run is updated when its steps finish and when
    /// items are later deleted from the Trash): the full record, then the compact copy in
    /// the history, then the receipt (unless `receipt` is false, as for the journal).
    ///
    /// A compact copy never replaces the full record: only its later Trash deletions are
    /// carried over to it.
    @discardableResult
    public func save(_ run: RunRecord, receipt: Bool = true) throws -> URL? {
        var run = run
        if run.isCompact {
            guard var full = fullRun(run.id) else {
                try saveCompact(run)
                return nil
            }
            full.trashDeletions = run.trashDeletions
            run = full
        }
        var record = run
        for i in record.steps.indices { record.steps[i].step.item.targets = [] }   // the approved list is what matters
        try write(record, to: runURL(run.id))
        try saveCompact(run)
        return receipt ? try writeReceipt(run) : nil
    }

    private func saveCompact(_ run: RunRecord) throws {
        try Self.lock.withLock {
            var history = try unlockedHistory()
            history.runs.removeAll { $0.id == run.id }
            history.runs.append(run.isCompact ? run : Self.compacted(run))
            history.runs.sort { $0.started > $1.started }
            try write(history, to: historyURL)
        }
    }

    /// Saves the in-progress record before a step: the full record only, cheaply. History
    /// gets it when the run finishes, or from `recoverJournaledRuns` if the app quit first.
    public func journal(_ run: RunRecord) throws {
        var record = run
        for i in record.steps.indices { record.steps[i].step.item.targets = [] }
        try write(record, to: runURL(run.id))
    }

    /// Brings History up to date with the full records: runs that were journaled but never
    /// finished (the app quit or crashed mid-run), and runs whose full record changed after
    /// their compact copy was written (a later save stopped halfway). Returns those runs.
    /// Report unreadable journals separately from full records that need a save retry.
    @discardableResult
    public func recoverJournaledRuns(onIncomplete: () -> Void = {}, onSaveFailure: (RunRecord) -> Void = { _ in }) -> [RunRecord] {
        let runs = folder.appending(path: "Runs")
        let files: [String]
        do { files = try FileManager.default.contentsOfDirectory(atPath: runs.path) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        catch { onIncomplete(); return [] }
        let compact = Dictionary(loadHistory().runs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Every full record is compared with its compact copy: a run's copy can be out of
        // date however recently history.json itself was written.
        let stale = files.compactMap { name -> RunRecord? in
            guard name.hasSuffix(".json"), let id = UUID(uuidString: (name as NSString).deletingPathExtension) else { return nil }
            guard let full = fullRun(id) else { onIncomplete(); return nil }
            guard let saved = compact[id], saved == Self.compacted(full) else { return full }
            // Swift String equality accepts canonically equivalent spellings, but cache
            // history requires the exact bytes of the reported, planned and measured paths.
            for (old, new) in zip(saved.steps, full.steps) {
                if case .clearFolder(_, let a, _) = old.step.item.action,
                   case .clearFolder(_, let b, _) = new.step.item.action, !a.utf8.elementsEqual(b.utf8) { return full }
                if let a = old.step.item.resolvedPath, let b = new.step.item.resolvedPath,
                   !a.utf8.elementsEqual(b.utf8) { return full }
                if let a = old.cacheSizes, let b = new.cacheSizes,
                   !a.resolvedRoot.utf8.elementsEqual(b.resolvedRoot.utf8) { return full }
            }
            return nil
        }
        for run in stale {
            do { try save(run) }
            catch { onSaveFailure(run) }
        }
        return stale
    }

    /// A misplaced file must never supply another cleanup's receipt or Trash entries.
    public func fullRun(_ id: UUID) -> RunRecord? {
        guard let run: RunRecord = load(runURL(id)), run.id == id else { return nil }
        return run
    }

    /// The run's receipt file. It's written again from the full record when it's missing
    /// or older than the record; it's never written from a compact copy over a full one.
    public func receipt(_ run: RunRecord) throws -> URL {
        let url = receiptURL(run)
        let modified = { (u: URL) in (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date }
        if let receiptDate = modified(url), receiptDate >= (modified(runURL(run.id)) ?? .distantPast) { return url }
        if let full = fullRun(run.id) { return try writeReceipt(full) }
        if FileManager.default.fileExists(atPath: url.path) { return url }
        return try writeReceipt(run)
    }

    /// Keeps at most `limit` approved targets and commands per step, and none of the
    /// item's own list (the full record and the receipt have them all). Trash entries are
    /// kept in full: deleting them from the Trash later needs them.
    static func compacted(_ run: RunRecord, limit: Int = 200) -> RunRecord {
        var run = run
        run.isCompact = true
        for i in run.steps.indices {
            run.steps[i].step.item.targets = []
            if run.steps[i].step.approvedTargets.count > limit {
                run.steps[i].step.approvedTargets = Array(run.steps[i].step.approvedTargets.prefix(limit))
            }
            let executed = run.steps[i].executed
            if executed.count > 3 || executed.contains(where: { $0.count > 2_000 }) {
                run.steps[i].executed = executed.prefix(3).map { $0.count > 2_000 ? String($0.prefix(2_000)) + " …" : $0 }
                    + (executed.count > 3 ? ["… and \(plural(executed.count - 3, "more command")) (see the receipt)"] : [])
            }
        }
        return run
    }

    private func receiptURL(_ run: RunRecord) -> URL {
        folder.appending(path: "Receipts", directoryHint: .isDirectory)
            .appending(path: "Cleanup \(run.started.formatted(.iso8601).replacingOccurrences(of: ":", with: ".")) \(run.id.uuidString.prefix(8)).txt")
    }

    /// Writes a run's receipt and returns where.
    public func writeReceipt(_ run: RunRecord) throws -> URL {
        let url = receiptURL(run)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Receipt.text(run).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private func load<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder().decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder().encode(value).write(to: url, options: .atomic)
    }
}
