import XCTest
import StorageCore

final class ScanDemoTests: XCTestCase {
    func testWalkthroughUsesItsRealScanAndOnlyTheSavedCleanup() throws {
        let (scan, history) = Demo.scanExample()
        XCTAssertEqual(history.matchingScanIndex(for: scan), 8)
        let pair = try XCTUnwrap(history.comparison(from: 7, to: 8))
        XCTAssertEqual(pair.diskDelta, 12_700_000_000)
        XCTAssertEqual(pair.digest.findings.first?.text, "Go grew by 2.3 GB. Its build cache grew by 2.1 GB.")
        XCTAssertEqual(history.forecast()?.basedOn, scan.date.addingTimeInterval(-28 * 86_400)...scan.date)

        let node = try XCTUnwrap(pair.owners.first { $0.id == "node" })
        XCTAssertNil(node.delta)
        XCTAssertEqual(pair.itemChanges.first { $0.id == "node/npmCache" }?.delta, 600_000_000)
        XCTAssertEqual(pair.itemChanges.first { $0.id == "node/pnpmStore" }?.before, .notListed)
        let documents = try XCTUnwrap(pair.digest.findings.first { $0.id == "documents" })
        XCTAssertEqual(documents.change.after, .notListed)
        XCTAssertEqual(documents.change.listedBytes, 1_400_000_000)

        let run = try XCTUnwrap(history.runs.first)
        XCTAssertEqual(run.steps.flatMap(\.executed), ["go clean -cache"])
        XCTAssertEqual(pair.notes.map(\.itemID), ["go/goBuildCache"])
        XCTAssertEqual(pair.notes.map(\.date), [run.started])
        XCTAssertEqual(history.comparison(from: 6, to: 7)?.notes, [])
        XCTAssertTrue(history.cacheChanges(for: scan).isEmpty)
        XCTAssertEqual(CleanupState(runs: history.runs, after: scan.date), CleanupState())
    }

    func testFirstAndLegacyScansAreDistinctFromFailedCapacity() throws {
        let first = Demo.scanExample(.firstScan)
        XCTAssertEqual(first.history.matchingScanIndex(for: first.snapshot), 0)
        XCTAssertFalse(first.history.hasComparison)

        let legacy = Demo.scanExample(.legacy)
        let old = try XCTUnwrap(legacy.history.comparison(from: 0, to: 1))
        XCTAssertEqual(old.legacyText, "The earlier scan didn’t save item details.")
        XCTAssertNotNil(old.diskDelta)
        XCTAssertTrue(old.digest.findings.isEmpty)

        let failed = Demo.scanExample(.diskUnmeasured)
        XCTAssertEqual(failed.history.matchingScanIndex(for: failed.snapshot), 1)
        XCTAssertFalse(failed.snapshot.disk.isValid)
        XCTAssertNil(failed.snapshot.unattributed)
        let pair = try XCTUnwrap(failed.history.comparison(from: 0, to: 1))
        XCTAssertNil(pair.diskDelta)
        XCTAssertEqual(pair.digest.findings.first?.id, "go")
    }

    func testMissingOwnerSplitsTheLineAndUnmeasuredScansStayIncomparable() throws {
        let gap = Demo.scanExample(.ownerGap)
        let points = gap.history.series(ownerID: "go")
        XCTAssertEqual(points.map(\.index), [0, 2, 3])
        XCTAssertNotEqual(points.first?.segment, points.last?.segment)
        XCTAssertFalse(gap.history.scans[1].ownerIDs.contains("go"))

        let missing = Demo.scanExample(.incomparable)
        let pair = try XCTUnwrap(missing.history.comparison(from: 0, to: 1))
        XCTAssertNil(pair.diskDelta)
        XCTAssertNil(pair.legacyText)
        XCTAssertTrue(pair.digest.findings.isEmpty)
        XCTAssertGreaterThan(pair.digest.gapCount, 0)
        XCTAssertTrue(pair.itemChanges.allSatisfy { $0.delta == nil })
    }
}
