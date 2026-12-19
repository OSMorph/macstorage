import Foundation
import StorageCore
@testable import StorageMac
import XCTest

final class CacheHistoryStoreTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "cache-history-\(UUID())")
    private let example = Demo.cacheExample(.growth)

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    func testSameOwnerTotalCannotMatchRedistributedCacheSizes() throws {
        var old = example.snapshot
        for (i, bytes) in [Int64(400_000_000), 3_600_000_000].enumerated() {
            old.owners[0].items[i].onDisk = .bytes(bytes)
            old.owners[0].items[i].reclaimable = .bytes(bytes)
            old.owners[0].items[i].targets[0].bytes = bytes
        }
        let store = HistoryStore(folder: folder)
        try store.save(old)
        XCTAssertNil(store.loadHistory().matchingScanIndex(for: example.snapshot))
        try store.save(example.snapshot)
        let scans = HistoryStore(folder: folder).loadHistory().scans
        XCTAssertEqual(scans.map { $0.owners["go"] }, [4_000_000_000, 4_000_000_000])
        XCTAssertEqual(scans.map { $0.itemSize("go/goBuildCache") }, [400_000_000, 2_400_000_000])
        XCTAssertEqual(scans.map { $0.itemSize("go/goModuleCache") }, [3_600_000_000, 1_600_000_000])
    }

    func testSameSecondReplacementKeepsTheOldPairOnEitherWriteFailureAndRetriesOnce() throws {
        var old = example.snapshot
        // A folder move changes cache advice without changing any category measurement.
        old.owners[0].items[0].resolvedPath = "/other/go-build"
        XCTAssertEqual(ScanSummary(old), ScanSummary(example.snapshot))
        var replacement = example.snapshot
        replacement.date.addTimeInterval(0.65)

        for file in ["history.json", "latest-scan.json"] {
            let store = HistoryStore(folder: folder.appending(path: file))
            for run in example.history.runs { try store.save(run) }
            try store.save(old)
            let prior = store.loadHistory()
            XCTAssertEqual(prior.cacheChanges(for: old).first?.intervals.last?.next, .relocated(date: old.date))
            XCTAssertNil(prior.cacheChanges(for: old).first?.advice)
            XCTAssertNotNil(prior.cacheChanges(for: replacement).first?.advice)

            // Block only this file's atomic replacement, leaving the other writable.
            let path = store.folder.appending(path: file).path
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: path)
            XCTAssertThrowsError(try store.save(replacement), file)
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path)

            let reopened = HistoryStore(folder: store.folder)
            let saved = try XCTUnwrap(reopened.loadSnapshot())
            XCTAssertEqual(saved, old, file)
            XCTAssertEqual(reopened.loadHistory(), prior, file)
            XCTAssertNil(reopened.loadHistory().cacheChanges(for: saved).first?.advice, file)

            try reopened.save(replacement)
            let retried = try XCTUnwrap(store.loadSnapshot())
            XCTAssertEqual(retried, example.snapshot)
            XCTAssertEqual(store.loadHistory(), History(scans: [ScanSummary(old), ScanSummary(retried)], runs: prior.runs))
            XCTAssertTrue(store.loadHistory().cacheChanges(for: retried).isEmpty)

            var later = example.snapshot
            later.date.addTimeInterval(5)
            try reopened.save(later)
            let latest = try XCTUnwrap(store.loadSnapshot())
            XCTAssertEqual(latest, later)
            XCTAssertNotNil(store.loadHistory().cacheChanges(for: latest).first?.advice)
        }
    }

    func testMissingRunsSupportsCompactHistoryButListingFailureReportsIncompleteRecovery() throws {
        let store = HistoryStore(folder: folder)
        for run in example.history.runs { try store.save(HistoryStore.compacted(run)) }
        try store.save(example.snapshot)
        XCTAssertTrue(store.recoverJournaledRuns { XCTFail("no journal directory yet") }.isEmpty)
        let saved = try XCTUnwrap(store.loadSnapshot())
        XCTAssertEqual(store.loadHistory().cacheChanges(for: saved).first?.intervals.last?.increase, 2_300_000_000)

        let runs = folder.appending(path: "Runs")
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o311], ofItemAtPath: runs.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runs.path) }
        var incomplete = false
        XCTAssertTrue(store.recoverJournaledRuns { incomplete = true }.isEmpty)
        XCTAssertTrue(incomplete)
    }

    func testUnreadableJournalReportsGapWithoutLosingReadableRunsAndRecoversWhenRepaired() throws {
        let store = HistoryStore(folder: folder)
        let first = example.history.runs[1], second = example.history.runs[0]
        try store.journal(first)
        let missing = folder.appending(path: "Runs/\(second.id).json")
        try Data("{".utf8).write(to: missing)
        var incomplete = false
        XCTAssertEqual(store.recoverJournaledRuns { incomplete = true }.map(\.id), [first.id])
        XCTAssertTrue(incomplete)
        XCTAssertEqual(store.loadHistory().runs.map(\.id), [first.id])
        XCTAssertEqual(try Data(contentsOf: missing), Data("{".utf8))

        try store.journal(second)
        let reopened = HistoryStore(folder: folder)
        XCTAssertEqual(reopened.recoverJournaledRuns { XCTFail("both records are readable") }.map(\.id), [second.id])
        XCTAssertEqual(reopened.loadHistory().runs.map(\.id), [second.id, first.id])
    }

    func testMismatchedJournalIDReportsAGapAndKeepsReceiptsSeparate() throws {
        let store = HistoryStore(folder: folder)
        let newest = example.history.runs[0], prior = example.history.runs[1]
        let receipt = try XCTUnwrap(try store.save(newest))
        try store.save(prior)
        let compact = try XCTUnwrap(store.loadHistory().runs.first)
        let file = folder.appending(path: "Runs/\(newest.id).json")
        let correct = try Data(contentsOf: file)
        let priorFile = folder.appending(path: "Runs/\(prior.id).json")
        let misplaced = try Data(contentsOf: priorFile)
        try misplaced.write(to: file)

        var incomplete = false
        XCTAssertTrue(store.recoverJournaledRuns { incomplete = true }.isEmpty)
        XCTAssertTrue(incomplete)
        XCTAssertNil(store.fullRun(newest.id))
        try FileManager.default.removeItem(at: receipt)
        let regenerated = try store.receipt(compact)
        XCTAssertEqual(regenerated, receipt)
        XCTAssertEqual(try String(contentsOf: regenerated, encoding: .utf8), Receipt.text(compact))
        XCTAssertNil(try store.save(compact))
        XCTAssertEqual(try Data(contentsOf: file), misplaced)
        XCTAssertEqual(try Data(contentsOf: priorFile), misplaced)

        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(store.recoverJournaledRuns { XCTFail("the compact copy alone is valid") }.isEmpty)
        XCTAssertEqual(store.loadHistory().runs.first, compact)
        try correct.write(to: file)
        XCTAssertTrue(store.recoverJournaledRuns { XCTFail("both IDs match") }.isEmpty)
        XCTAssertEqual(store.fullRun(newest.id)?.id, newest.id)
    }

    func testRecoveryRepairsByteChangesToCachePathsOnceAndRetiresAdvice() throws {
        let composed = "/caf\u{e9}", decomposed = "/cafe\u{301}"
        func clear(_ root: String) -> Action { .clearFolder(Command("go", ["clean", "-cache"]), root: root, .mac) }

        let store = HistoryStore(folder: folder)
        var snapshot = example.snapshot, runs = example.history.runs
        snapshot.owners[0].items[0].action = clear(composed)
        snapshot.owners[0].items[0].resolvedPath = composed
        try store.save(snapshot)
        for i in runs.indices {
            runs[i].steps[0].step.item.action = clear(composed)
            runs[i].steps[0].step.item.resolvedPath = composed
            runs[i].steps[0].cacheSizes?.resolvedRoot = composed
        }
        try store.save(runs[1])
        for (label, reported, planned, measured) in [
            ("reported", decomposed, composed, composed),
            ("planned", composed, decomposed, composed),
            ("measured", composed, composed, decomposed),
            ("both resolved", composed, decomposed, decomposed),
            ("all", decomposed, decomposed, decomposed),
        ] {
            try store.save(runs[0])
            XCTAssertNotNil(store.loadHistory().cacheChanges(for: snapshot).first?.advice, label)
            var changed = runs[0]
            changed.steps[0].step.item.action = clear(reported)
            changed.steps[0].step.item.resolvedPath = planned
            changed.steps[0].cacheSizes?.resolvedRoot = measured
            try store.journal(changed)
            XCTAssertEqual(store.recoverJournaledRuns().map(\.id), [changed.id], label)

            let reopened = HistoryStore(folder: folder)
            XCTAssertTrue(reopened.recoverJournaledRuns().isEmpty, label)
            XCTAssertNil(reopened.loadHistory().cacheChanges(for: snapshot).first?.advice, label)
        }
    }

    func testFailedRepairOfIndexedSuccessReportsTheFullJournalForRetry() throws {
        let store = HistoryStore(folder: folder)
        for run in example.history.runs { try store.save(run) }
        try store.save(example.snapshot)
        let indexed = store.loadHistory()
        XCTAssertNotNil(indexed.cacheChanges(for: example.snapshot).first?.advice)

        var interrupted = example.history.runs[0]
        interrupted.steps[0].outcome = .failed(error: "interrupted")
        interrupted.steps[0].cacheSizes = nil
        interrupted.steps[0].executed = []
        try store.journal(interrupted)
        let full = try XCTUnwrap(store.fullRun(interrupted.id))
        // Runs stays writable, but the stale history.json can't be replaced.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        var retry: [RunRecord] = []
        store.recoverJournaledRuns(onIncomplete: { XCTFail("the journal is readable") }, onSaveFailure: { retry.append($0) })
        XCTAssertEqual(retry, [full])
        XCTAssertEqual(store.loadHistory(), indexed)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try store.save(XCTUnwrap(retry.first))
        let reopened = HistoryStore(folder: folder)
        XCTAssertTrue(reopened.recoverJournaledRuns { XCTFail("the repair persisted") }.isEmpty)
        let repaired = reopened.loadHistory()
        XCTAssertEqual(repaired.runs.map(\.id), indexed.runs.map(\.id))
        XCTAssertEqual(repaired.runs.first?.steps.first?.outcome, interrupted.steps[0].outcome)
        XCTAssertTrue(repaired.cacheChanges(for: example.snapshot).isEmpty)
    }
}
