import Foundation
import StorageCore
import StorageMac
import XCTest

final class ScanHistoryStoreTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "scan-history-\(UUID())")

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    func testAppendingAfterAFailedSavePreservesBothGenerationsOfHistory() throws {
        let store = HistoryStore(folder: folder)
        let file = folder.appending(path: "history.json")
        try FileManager.default.createDirectory(at: folder.appending(path: "Runs"), withIntermediateDirectories: true)
        let data = Data(archive.utf8)
        try data.write(to: file)
        let old = store.loadHistory()
        XCTAssertEqual(old.scans.map(\.hasValidDisk), [false, true])
        XCTAssertTrue(old.scans.allSatisfy { $0.items == nil && $0.scanDuration == nil && $0.diskValid == nil })
        XCTAssertEqual(old.runs.map { $0.steps.first?.cacheSizes?.after }, [1, nil])
        XCTAssertEqual(old.runs.map { $0.freeSpace?.after }, [28, nil])
        XCTAssertEqual(old.runs.map { $0.trashDeletions.first?.freeSpace?.after }, [30, nil])

        // Both short runs fit in full. Only the compact flag differs in the index.
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]])
        var files: [URL: Data] = [:]
        for (run, record) in zip(old.runs, try XCTUnwrap(original["runs"])) {
            let journal = folder.appending(path: "Runs/\(run.id).json")
            let full = try JSONSerialization.data(withJSONObject: record.filter { $0.key != "compact" })
            try full.write(to: journal)
            files[journal] = full
            let receipt = try store.receipt(run)
            let text = Data("Earlier receipt \(run.id)".utf8)
            try text.write(to: receipt)
            files[receipt] = text
        }

        func check(_ expected: History) throws {
            let reopened = HistoryStore(folder: folder)
            XCTAssertEqual(reopened.loadHistory(), expected)
            XCTAssertTrue(reopened.recoverJournaledRuns { XCTFail("unreadable journal") }.isEmpty)
            for var run in old.runs {
                run.isCompact = false
                XCTAssertEqual(reopened.fullRun(run.id), run)
                XCTAssertEqual(files[try reopened.receipt(run)], Data("Earlier receipt \(run.id)".utf8))
            }
            for (url, bytes) in files { XCTAssertEqual(try Data(contentsOf: url), bytes) }
        }

        let snapshot = Demo.cacheExample(.growth).snapshot
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        XCTAssertThrowsError(try store.save(snapshot))
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path)
        try check(old)
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertNil(store.loadHistory().matchingScanIndex(for: snapshot))

        try HistoryStore(folder: folder).save(snapshot)
        try check(History(scans: old.scans + [ScanSummary(snapshot)], runs: old.runs))
        XCTAssertEqual(store.loadSnapshot(), snapshot)
        XCTAssertEqual(store.loadHistory().matchingScanIndex(for: snapshot), 2)
        // Compare the old JSON too, including fields today's decoder might silently ignore.
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [NSDictionary]])
        _ = saved["scans"]?.popLast()
        XCTAssertEqual(saved as NSDictionary, original as NSDictionary)
    }

    func testUnknownAndMeasuredZeroFreeSpaceRetainItemEvidenceWithoutTargets() throws {
        let store = HistoryStore(folder: folder)
        var snapshot = Demo.cacheExample(.growth).snapshot
        snapshot.scanDuration = 3.25
        snapshot.owners[0].items[0].targets = [Target("/scan-only/file", bytes: 2_400_000_000)]
        for free: Int64? in [nil, 0] {
            snapshot.date.addTimeInterval(60)
            snapshot.disk = DiskUsage(total: 10_000_000_000, free: free, purgeable: 0, dataVolumeUsed: nil)
            try store.save(snapshot)
            let reopened = HistoryStore(folder: folder)
            XCTAssertEqual(reopened.loadSnapshot(), snapshot)
            let last = try XCTUnwrap(reopened.loadHistory().scans.last)
            XCTAssertEqual(last.scanDuration, 3.25)
            XCTAssertEqual(last.hasValidDisk, free != nil)
            XCTAssertEqual(last.itemSize("go/goBuildCache"), 2_400_000_000)
        }
        XCTAssertEqual(store.loadHistory().scans.map(\.diskValid), [false, true])
        let json = try String(contentsOf: folder.appending(path: "history.json"), encoding: .utf8)
        for key in ["scan-only", "targets", "resolvedPath", "go-build"] { XCTAssertFalse(json.contains(key)) }
    }

    // Synthetic history written by v0.1.2 (Nov 2), then be892c1 (Nov 3). Retain the actual missing keys.
    private let archive = """
    {"scans":[
      {"date":"2026-11-02T12:00:00Z","events":[{"ownerID":"go","text":"One entry"}],"format":2,
       "free":0,"names":{"go":"Go"},"owners":{"go":9},"used":100},
      {"date":"2026-11-03T12:00:00Z","events":[{"ownerID":"go","text":"Second entry"}],"format":2,
       "free":23,"names":{"go":"Go","vm":"VM"},"owners":{"go":9},"unmeasured":["vm"],"used":77}],
     "runs":[
      {"compact":true,"id":"00000000-0000-4000-8000-000000000002","started":"2026-11-03T12:01:00Z",
       "finished":"2026-11-03T12:01:30Z","freeSpace":{"after":28,"before":20},
       "steps":[{"cacheSizes":{"after":1,"before":9,"resolvedRoot":"/cache"},"executed":["go clean -cache"],
        "leftAlone":[],"outcome":{"done":{"measured":8}},"trashed":[],
        "step":{"approvedTargets":[{"bytes":9,"id":"/cache/a"}],"destination":"mac","expectedBytes":9,"ownerName":"Go",
         "item":{"action":{"clearFolder":{"_0":{"arguments":["clean","-cache"],"tool":"go"},"_2":"mac","root":"/cache"}},
          "explanation":"","id":"go/goBuildCache","kind":"goBuildCache","name":"Build","onDisk":{"bytes":{"_0":9}},
          "reclaimable":{"bytes":{"_0":9}},"reclaimableIsUpperBound":false,"resolvedPath":"/cache",
          "targetUnit":"item","targets":[],"targetsComplete":true,"tier":"safe"}}}],
       "trashDeletions":[{"date":"2026-11-03T12:10:00Z","deleted":[],"freeSpace":{"after":30,"before":29},"refused":["/gone"]}]},
      {"compact":true,"id":"00000000-0000-4000-8000-000000000001","started":"2026-11-02T12:01:00Z",
       "finished":"2026-11-02T12:01:30Z","steps":[{"executed":["go clean -cache"],
        "leftAlone":[],"outcome":{"done":{"measured":8}},"trashed":[],
        "step":{"approvedTargets":[{"bytes":9,"id":"/cache/a"}],"destination":"mac","expectedBytes":9,"ownerName":"Go",
         "item":{"action":{"clearFolder":{"_0":{"arguments":["clean","-cache"],"tool":"go"},"_2":"mac","root":"/cache"}},
          "explanation":"","id":"go/goBuildCache","kind":"goBuildCache","name":"Build","onDisk":{"bytes":{"_0":9}},
          "reclaimable":{"bytes":{"_0":9}},"reclaimableIsUpperBound":false,
          "targetUnit":"item","targets":[],"targetsComplete":true,"tier":"safe"}}}],
       "trashDeletions":[{"date":"2026-11-02T12:10:00Z","deleted":[],"refused":["/gone"]}]}]}
    """
}
