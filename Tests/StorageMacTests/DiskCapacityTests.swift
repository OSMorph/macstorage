import Foundation
import StorageCore
@testable import StorageMac
import XCTest

final class DiskCapacityTests: XCTestCase {
    private struct Reading: VolumeCapacityValues {
        let volumeTotalCapacity: Int?
        let volumeAvailableCapacity: Int?
        let volumeAvailableCapacityForImportantUsage: Int64?

        init(total: Int?, free: Int?, important: Int64? = nil) {
            volumeTotalCapacity = total
            volumeAvailableCapacity = free
            volumeAvailableCapacityForImportantUsage = important
        }
    }

    private let started = Date(timeIntervalSince1970: 1)
    private let go = Owner(id: "go", name: "Go", kind: .developerTools, location: "~",
                           items: [Rules.item(Fact(.goBuildCache, onDisk: .bytes(10), root: "~/cache"))])
    private let system = Owner(id: "macos", name: "macOS", kind: .system, location: "System", isOwnVolume: true,
                               items: [Rules.item(Fact(.macOSVolume, key: "System volume", onDisk: .bytes(15)))])

    func testMountedVolumeRejectsNegativeReadingsButKeepsZero() {
        for used: Int64? in [nil, .min, -1] {
            XCTAssertEqual(SystemProvider.mountedVolumeSize(used), .notMeasured)
        }
        XCTAssertEqual(SystemProvider.mountedVolumeSize(0), .bytes(0))
        XCTAssertEqual(SystemProvider.mountedVolumeSize(.max), .bytes(.max))
    }

    func testMissingOrInconsistentCapacityCannotProduceDiskFigures() throws {
        let readings: [Reading?] = [
            nil, Reading(total: nil, free: 0), Reading(total: 100, free: nil, important: .max),
            Reading(total: 0, free: 0), Reading(total: -1, free: 0), Reading(total: 100, free: -1),
            Reading(total: 100, free: 101), Reading(total: .min, free: .max), Reading(total: .max, free: .min)
        ]
        for reading in readings {
            let disk = SystemProvider.diskUsage(reading) { 60 }
            let scan = StorageMac.Scanner.assemble(started: started, owners: [], coverage: [], folders: [:], disk: disk)
            XCTAssertFalse(scan.disk.isValid)
            XCTAssertNil(Accounting(scan).unattributedOnDisk)
            XCTAssertTrue(Accounting(scan).diskSegments.isEmpty)
            XCTAssertFalse(scan.isPartial)
            XCTAssertEqual(scan.coverage.map(\.area), ["Disk capacity"])
            let failure = try XCTUnwrap(scan.coverage.first)
            XCTAssertEqual(failure.status, .failed)
            let missing = reading?.volumeTotalCapacity == nil || reading?.volumeAvailableCapacity == nil
            XCTAssertTrue(failure.detail.contains(missing ? "didn't report both" : "inconsistent"))
        }
    }

    func testMeasuredZeroFreeAndFullRangeCapacityStayUsable() {
        let full = SystemProvider.diskUsage(Reading(total: .max, free: 0, important: .max)) { .max }
        let scan = StorageMac.Scanner.assemble(started: started, owners: [], coverage: [], folders: [:], disk: full)
        XCTAssertTrue(scan.coverage.isEmpty)
        XCTAssertEqual(scan.unattributed, .max)
        XCTAssertEqual(scan.disk.used, .max)
        XCTAssertEqual(scan.disk.purgeable, .max)

        let empty = SystemProvider.diskUsage(Reading(total: .max, free: .max, important: .min)) { .max }
        XCTAssertTrue(empty.isValid)
        XCTAssertNil(empty.dataVolumeUsed)
    }

    func testPurgeableUsesOnlyAdditionalCapacityAndKeepsMeasuredZeroData() {
        for important: Int64? in [nil, .min, 19, .max] {
            let zero = SystemProvider.diskUsage(Reading(total: 100, free: 20, important: important)) { 0 }
            XCTAssertTrue(zero.isValid)
            XCTAssertEqual(zero.purgeable, 0)
            XCTAssertEqual(zero.dataVolumeUsed, 0)
        }
    }

    func testZeroAndExactFitDataStayMeasuredWhenStopped() {
        let stopped = CoverageEntry(area: "Git", status: .stopped, detail: "Stopped.")
        for data: Int64 in [0, 65] {
            let disk = SystemProvider.diskUsage(Reading(total: 100, free: 20)) { data }
            let scan = StorageMac.Scanner.assemble(started: started, owners: [go, system], coverage: [stopped], folders: [:], disk: disk)
            XCTAssertEqual(scan.coverage, [stopped])
            XCTAssertEqual(scan.unattributed, data == 0 ? 0 : 55)
        }
    }

    func testVolumeOverflowFailsDataCoverageEvenWithAnUnreadableSibling() {
        let disk = SystemProvider.diskUsage(Reading(total: .max, free: 0)) { 0 }
        let volumes = CoverageEntry(area: Snapshot.volumesArea, status: .failed, detail: "Unreadable Update volume.")
        let stopped = CoverageEntry(area: "Git", status: .stopped, detail: "Stopped.")
        for (size, overflow) in [(Int64.max - 1, false), (.max, true)] {
            let mac = Owner(id: "macos", name: "macOS", kind: .system, location: "System", isOwnVolume: true, items: [
                Rules.item(Fact(.macOSVolume, key: "System volume", onDisk: .bytes(size))),
                Rules.item(Fact(.macOSVolume, key: "Preboot", onDisk: .bytes(1))),
                Rules.item(Fact(.macOSVolume, key: "Staged updates", onDisk: .notMeasured))
            ])
            let scan = StorageMac.Scanner.assemble(started: started, owners: [mac], coverage: [volumes, stopped], folders: [:], disk: disk)
            XCTAssertEqual(scan.owners, [mac])
            XCTAssertEqual(scan.owners.first?.onDiskMeasure, .atLeast(.max))
            XCTAssertEqual(scan.unfinishedAreas, ["Git"])
            XCTAssertEqual(scan.coverage.filter { $0.status == .failed }.map(\.area), overflow ? ["Data volume", "Volumes"] : ["Volumes"])
            XCTAssertEqual(scan.unattributed, overflow ? nil : 0)
            XCTAssertEqual(Accounting(scan).attributedOnDisk, overflow ? nil : .max)
        }
    }

    func testOversizedDataIsNotClampedWhileVolumesIsStillRunning() {
        let disk = SystemProvider.diskUsage(Reading(total: 100, free: 20)) { 85 }
        let stopped = CoverageEntry(area: Snapshot.volumesArea, status: .stopped, detail: "Stopped.")
        let scan = StorageMac.Scanner.assemble(started: started, owners: [go], coverage: [stopped], folders: [:], disk: disk)
        XCTAssertEqual(scan.unfinishedAreas, [Snapshot.volumesArea])
        XCTAssertEqual(scan.coverage.filter { $0.status == .failed }.map(\.area), ["Data volume"])
        XCTAssertNil(scan.unattributed)
        XCTAssertEqual(Accounting(scan).unattributedOnDisk, 70)
        XCTAssertFalse(Accounting(scan).diskSegments.contains { $0.id == "other" })
    }

    func testUnusableDataVolumeFallsBackToWholeDiskIncludingOtherVolumes() {
        for data: Int64? in [nil, .min, -1, 66, 80, 81, 85, .max] {
            let disk = SystemProvider.diskUsage(Reading(total: 100, free: 20, important: 35)) { data }
            let scan = StorageMac.Scanner.assemble(started: started, owners: [go, system], coverage: [], folders: [:], disk: disk)
            XCTAssertTrue(scan.disk.isValid)
            XCTAssertEqual(scan.disk.purgeable, 15)
            XCTAssertEqual(scan.coverage.map(\.area), ["Data volume"])
            XCTAssertEqual(scan.coverage.first?.status, .failed)
            XCTAssertTrue(scan.coverage.first?.detail.contains("missing or inconsistent") == true)
            XCTAssertNil(scan.unattributed)
            let accounting = Accounting(scan)
            XCTAssertEqual(accounting.attributedOnDisk, 25)
            XCTAssertEqual(accounting.unattributedOnDisk, 55)
            XCTAssertFalse(accounting.diskSegments.contains { $0.id == "other" })
            XCTAssertEqual(accounting.diskSegments.map(\.bytes).reduce(0, +), 100)
        }
    }

    func testCapacityFailurePreservesIndependentMeasurementsAndStoppedAreas() {
        let disk = SystemProvider.diskUsage(Reading(total: 100, free: nil, important: 35)) { 60 }
        let folders = ["~": [FolderEntry(name: "cache", bytes: 10, kind: .developerTools)]]
        let volumes = CoverageEntry(area: Snapshot.volumesArea, status: .measured, detail: "Mounted volumes.", seconds: 1)
        let stopped = CoverageEntry(area: "Git", status: .stopped, detail: "Stopped.")
        let scan = StorageMac.Scanner.assemble(started: started, owners: [go], coverage: [volumes, stopped], folders: folders, disk: disk)
        XCTAssertEqual(scan.owners, [go])
        XCTAssertEqual(scan.folders, folders)
        XCTAssertTrue(scan.coverage.contains(volumes))
        XCTAssertEqual(scan.unfinishedAreas, ["Git"])
        XCTAssertNil(Accounting(scan).unattributedOnDisk)
        XCTAssertEqual(Accounting(scan).attributedOnDisk, 10)
    }
}
