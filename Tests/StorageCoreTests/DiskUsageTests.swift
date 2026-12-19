import XCTest
import StorageCore

final class DiskUsageTests: XCTestCase {
    private func snapshot(_ disk: DiskUsage) -> Snapshot {
        let cache = Rules.item(Fact(.goBuildCache, onDisk: .bytes(10), root: "~/cache"))
        let go = Owner(id: "go", name: "Go", kind: .developerTools, location: "~", items: [cache])
        return Snapshot(date: Date(timeIntervalSince1970: 1), scanDuration: 1, disk: disk, owners: [go], coverage: [])
    }

    func testReviewCountsOnlyMacItemsEvenWhenGuestSizesOverflow() {
        XCTAssertEqual(Accounting(Demo.snapshot()).reviewOnDisk, .bytes(74_700_000_000))
        let guest = [Rules.item(Fact(.dockerUnusedVolumes, onDisk: .bytes(.max))),
                     Rules.item(Fact(.dockerStoppedContainers, onDisk: .bytes(1)))]
        let files = Owner(id: "downloads", name: "Downloads", kind: .personalFiles, location: "~",
                          items: [Rules.item(Fact(.downloads, onDisk: .bytes(10)))])
        let base = snapshot(.init(total: 100, free: 20, purgeable: 0, dataVolumeUsed: 60))
        var unmarked = base
        unmarked.owners.append(Owner(id: "podman", name: "Podman", kind: .developerTools, location: "~",
                                     items: [Rules.item(Fact(.podmanUnusedVolumes, onDisk: .bytes(30)))]))
        XCTAssertNil(Accounting(unmarked).reviewOnDisk)
        for host: Int64? in [nil, 0, 4] {
            var scan = base
            scan.owners.append(Owner(id: "docker", name: "Docker", kind: .developerTools, location: "~",
                                     hostBytes: host, hostSizeUnknown: host == nil, items: guest))
            XCTAssertNil(Accounting(scan).reviewOnDisk)
            scan.owners.append(files)
            XCTAssertEqual(Accounting(scan).reviewOnDisk, .bytes(10))
            XCTAssertEqual(Accounting(scan).attributedOnDisk, 20 + (host ?? 0))
        }
    }

    func testMissingVMMetadataCannotTurnGuestContentsIntoHostBytes() throws {
        let guests: [ItemKind] = [.dockerBuildCache, .dockerUnusedImages, .dockerStoppedContainers, .dockerUnusedVolumes,
                                  .dockerDiskSlack, .podmanUnusedImages, .podmanStoppedContainers, .podmanUnusedVolumes]
        let readings: [(Int64?, Bool?, Measure)] = [
            (nil, nil, .unknown), (nil, false, .unknown), (nil, true, .unknown), (.min, nil, .unknown),
            (0, nil, .bytes(0)), (4, false, .bytes(4)), (4, true, .unknown)
        ]
        for kind in guests {
            var vm = Owner(id: "vm", name: "Engine", kind: .developerTools, location: "~",
                           items: [Rules.item(Fact(kind, onDisk: .bytes(30)))])
            for (host, unknown, expected) in readings {
                vm.hostBytes = host
                vm.hostSizeUnknown = unknown
                var scan = snapshot(.init(total: 100, free: 20, purgeable: 0, dataVolumeUsed: 60))
                scan.owners.append(vm)
                let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(scan))
                XCTAssertEqual(saved, scan)
                let bytes = expected.bytes ?? 0
                XCTAssertEqual(saved.owner("vm")?.onDiskMeasure, expected)
                XCTAssertEqual(saved.owner("vm")?.hostOnDisk, bytes)
                XCTAssertEqual(saved.unattributed, 50 - bytes)
                let accounting = Accounting(saved)
                XCTAssertNil(accounting.reviewOnDisk)
                XCTAssertEqual(accounting.attributedText, ByteFormat.string(10 + bytes))
                XCTAssertEqual(accounting.diskSegments.first { $0.kind == .developerTools }?.bytesText, ByteFormat.string(10 + bytes))
            }
        }
    }

    func testSavedFoldersRestoreOneOmittedVMShareOnlyAlongItsRecordedPath() throws {
        let path = "/Previous/Library/VM/disk"
        let vm = Owner(id: "vm", name: "Engine", kind: .developerTools, location: "~/Library/VM", hostBytes: 4, items: [
            Rules.item(Fact(.podmanUnusedVolumes, onDisk: .bytes(0), path: path)),
            Rules.item(Fact(.podmanStoppedContainers, onDisk: .bytes(0), path: path))
        ])
        var scan = snapshot(.init(total: 100, free: 20, purgeable: 0, dataVolumeUsed: 60))
        scan.owners = [vm]
        let library = FolderEntry(name: "Library", bytes: 9, kind: .personalFiles)
        let folder = FolderEntry(name: "VM", bytes: 5, kind: .personalFiles)
        let adjacent = FolderEntry(name: "VMs", bytes: 5, kind: .personalFiles)
        scan.folders = ["~": [library], "~/Library": [folder, adjacent]]
        let display = scan.displayedFolders
        let host = OwnerShare(ownerID: vm.id, bytes: 4)
        XCTAssertEqual(display.levels["~"]?.first?.owners, [host])
        let row = try XCTUnwrap(display.levels["~/Library"]?.first)
        XCTAssertEqual(row.kind, .developerTools)
        XCTAssertEqual(row.owners, [host])
        XCTAssertEqual(scan.folderAttribution(row, in: "~/Library", using: display).total, .bytes(4))
        XCTAssertEqual(display.levels["~/Library"]?.last, adjacent)
        XCTAssertEqual(scan.folders["~"], [library])
        for other in [nil, "/Previous/Library/VMs/disk", "/Elsewhere/Library/VM/disk"] {
            scan.owners[0].items[1].path = other
            XCTAssertEqual(scan.displayedFolders.levels, scan.folders)
        }
    }

    func testSavedFolderShowsTheHostAllocationWithoutChangingRecordedShares() throws {
        let oldDisk = try JSONDecoder().decode(DiskUsage.self, from: Data(#"{"total":100,"free":20,"purgeable":0}"#.utf8))
        var scan = snapshot(oldDisk)
        scan.owners = [Owner(id: "app", name: "App", kind: .apps, location: "~/cache",
                             items: [Rules.item(Fact(.appCache, onDisk: .bytes(10), path: "~/cache/app"))])]
        let guest = Rules.item(Fact(.podmanUnusedImages, onDisk: .bytes(30), path: "~/cache/disk"))
        scan.owners.append(Owner(id: "vm", name: "Engine", kind: .developerTools, location: "~/cache", hostBytes: 4, items: [guest]))
        let cache = OwnerShare(ownerID: "app", bytes: 10)
        let folder = FolderEntry(name: "cache", bytes: 20, kind: .developerTools, owners: [OwnerShare(ownerID: "vm", bytes: 30), cache])
        scan.folders = ["~": [folder]]
        var saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(scan))
        let projected = saved.displayedFolders
        let row = try XCTUnwrap(projected.levels["~"]?.first)
        XCTAssertEqual(row.kind, .apps)
        XCTAssertEqual(row.bytes, 20)
        let display = saved.folderAttribution(row, in: "~", using: projected)
        XCTAssertEqual(display.shares, [cache, OwnerShare(ownerID: "vm", bytes: 4)])
        XCTAssertEqual(display.total, .bytes(14))
        XCTAssertEqual(saved, scan)
        saved.owners[1].hostBytes = nil
        XCTAssertEqual(saved.folderAttribution(folder, in: "~").shares, [cache])
        XCTAssertEqual(saved.folderAttribution(folder, in: "~").total, .atLeast(10))
        saved.owners[1].items.append(Rules.item(Fact(.podmanVMDisk, onDisk: .bytes(4), path: "~/another/disk")))
        XCTAssertEqual(saved.folderAttribution(folder, in: "~").shares, [cache], "a mixed legacy share has no per-path breakdown")
        saved.owners.removeLast()
        XCTAssertEqual(saved.folderAttribution(folder, in: "~").total, .atLeast(10), "a filtered VM can leave a guest share")
    }

    func testUnmarkedOwnerKeepsIndependentHostReadingsAndTheirBounds() {
        for kind in [ItemKind.dockerVMDisk, .podmanVMDisk, .goBuildCache] {
            var owner = Owner(id: "sample", name: "Sample", kind: .developerTools, location: "~",
                              items: [Rules.item(Fact(kind, onDisk: .bytes(4)))])
            XCTAssertEqual(owner.onDiskMeasure, .bytes(4))
            XCTAssertEqual(owner.hostOnDisk, 4)
            owner.items.append(Rules.item(Fact(.dockerBuildCache, onDisk: .atLeast(.max))))
            owner.items.append(Rules.item(Fact(.podmanUnusedVolumes, onDisk: .notMeasured)))
            XCTAssertEqual(owner.onDiskMeasure, .bytes(4))
            XCTAssertEqual(owner.hostOnDisk, 4)
            owner.items[0].onDisk = .atLeast(4)
            XCTAssertEqual(owner.onDiskMeasure, .atLeast(4))
        }
    }

    func testDownloadsQualifyPersonalFilesAndTotalOnlyWhenUnmeasuredOrBounded() throws {
        let readings: [Measure] = [.notMeasured, .unknown, .bytes(-1), .atLeast(-1), .bytes(.min), .atLeast(.min), .atLeast(0), .bytes(0)]
        for data: Int64? in [60, nil] {
            for reading in readings {
                var scan = snapshot(.init(total: 100, free: 20, purgeable: 0, dataVolumeUsed: data))
                scan.owners = [Owner(id: "downloads", name: "Downloads", kind: .personalFiles, location: "~",
                                     items: [Rules.item(Fact(.downloads, onDisk: reading))])]
                let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(scan))
                XCTAssertEqual(saved, scan)
                let downloads = try XCTUnwrap(saved.owner("downloads"))
                let exact = reading == .bytes(0)
                XCTAssertEqual(downloads.onDiskMeasure, reading.bytes == 0 ? reading : .notMeasured)
                XCTAssertEqual(ScanSummary(saved).size("downloads"), exact ? 0 : nil)
                let alone = Accounting(saved)
                XCTAssertEqual(alone.diskSegments.first { $0.kind == .personalFiles }?.bytesText, exact ? "0 bytes" : "≥ 0 bytes")
                XCTAssertEqual(alone.attributedText, exact ? "0 bytes" : "≥ 0 bytes")

                var combined = saved
                combined.owners.append(Owner(id: "documents", name: "Documents", kind: .personalFiles, location: "~",
                                             items: [Rules.item(Fact(.documents, onDisk: .bytes(10)))]))
                let accounting = Accounting(combined)
                XCTAssertEqual(accounting.reviewOnDisk, exact ? .bytes(10) : .atLeast(10))
                XCTAssertEqual(accounting.attributedOnDisk, 10)
                XCTAssertEqual(accounting.attributedText, exact ? "10 bytes" : "≥ 10 bytes")
                XCTAssertEqual(accounting.diskSegments.first { $0.kind == .personalFiles }?.bytesText, exact ? "10 bytes" : "≥ 10 bytes")
                XCTAssertEqual(accounting.unattributedOnDisk, data == nil ? 70 : 50)
                XCTAssertEqual(accounting.diskSegments.map(\.bytes).reduce(0, +), 100)
            }
        }
    }

    func testAbsentOwnerAndUnmeasuredOldGenerationsDoNotQualifyTheDisk() {
        var scan = snapshot(.init(total: 100, free: 20, purgeable: 0, dataVolumeUsed: 60))
        scan.owners.append(Owner(id: "nix", name: "Nix", kind: .developerTools, location: "/nix",
                                 items: [Rules.item(Fact(.nixOldGenerations, onDisk: .notMeasured))]))
        let accounting = Accounting(scan)
        XCTAssertEqual(accounting.diskSegments.first { $0.kind == .personalFiles }?.bytesText, "0 bytes")
        XCTAssertEqual(accounting.diskSegments.first { $0.kind == .developerTools }?.bytesText, "10 bytes")
        XCTAssertEqual(accounting.attributedText, "10 bytes")
    }

    func testReviewKeepsBoundsAndDistinguishesUnknownUnmeasuredAndZero() {
        func review(_ downloads: Measure, _ documents: Measure? = nil) -> Measure? {
            var scan = snapshot(.init(total: nil, free: nil, purgeable: 0, dataVolumeUsed: nil))
            var items = [Rules.item(Fact(.downloads, onDisk: downloads))]
            if let documents { items.append(Rules.item(Fact(.documents, onDisk: documents))) }
            scan.owners.append(Owner(id: "files", name: "Files", kind: .personalFiles, location: "~", items: items))
            return Accounting(scan).reviewOnDisk
        }
        XCTAssertEqual(review(.notMeasured), .notMeasured)
        XCTAssertEqual(review(.unknown), .unknown)
        XCTAssertEqual(review(.bytes(0)), .bytes(0))
        XCTAssertEqual(review(.atLeast(0)), .atLeast(0))
        XCTAssertEqual(review(.atLeast(9), .bytes(1)), .atLeast(10))
        for missing in [Measure.notMeasured, .unknown, .bytes(.min)] {
            XCTAssertEqual(review(.bytes(1), missing), .atLeast(1))
        }
        XCTAssertEqual(review(.bytes(.max - 1), .bytes(1)), .bytes(.max))
        XCTAssertEqual(review(.bytes(.max), .bytes(1)), .atLeast(.max))
    }

    func testSavedNegativeVolumeCannotCancelItsMeasuredSibling() throws {
        for invalid in [Measure.bytes(-1), .bytes(.min), .atLeast(-1)] {
            var scan = snapshot(.init(total: 100, free: 20, purgeable: 0, dataVolumeUsed: 66))
            scan.coverage = [CoverageEntry(area: Snapshot.volumesArea, status: .measured, detail: "Mounted volumes.")]
            scan.owners.append(Owner(id: "macos", name: "macOS", kind: .system, location: "System", isOwnVolume: true, items: [
                Rules.item(Fact(.macOSVolume, key: "System volume", onDisk: .bytes(15))),
                Rules.item(Fact(.macOSVolume, key: "Preboot", onDisk: invalid))
            ]))
            let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(scan)).migrated()
            XCTAssertEqual(saved, scan)
            let owner = try XCTUnwrap(saved.owner("macos"))
            XCTAssertEqual(owner.items[1].onDisk, .notMeasured)
            XCTAssertEqual(owner.onDiskMeasure, .atLeast(15))
            XCTAssertNil(saved.unattributed)
            let accounting = Accounting(saved)
            XCTAssertEqual(accounting.attributedOnDisk, 25)
            XCTAssertEqual(accounting.unattributedOnDisk, 55)
            XCTAssertEqual(accounting.diskSegments.first { $0.kind == .system }?.bytesText, "≥ 15 bytes")
            let summary = ScanSummary(saved)
            XCTAssertNil(summary.size("macos"))
            XCTAssertEqual(summary.itemSize(owner.items[0].id), 15)
            XCTAssertNil(summary.itemSize(owner.items[1].id))
        }
    }

    func testUnreadableSystemVolumeAloneIsNotAnExactZero() {
        var scan = snapshot(.init(total: 100, free: 20, purgeable: 0, dataVolumeUsed: 60))
        let volume = Rules.item(Fact(.macOSVolume, key: "System volume", onDisk: .bytes(.min)))
        scan.owners.append(Owner(id: "macos", name: "macOS", kind: .system, location: "System", isOwnVolume: true, items: [volume]))
        XCTAssertEqual(scan.owner("macos")?.onDiskMeasure, .notMeasured)
        XCTAssertEqual(Accounting(scan).diskSegments.first { $0.kind == .system }?.bytesText, "≥ 0 bytes")
        XCTAssertEqual(Accounting(scan).attributedText, "≥ 10 bytes")
    }

    func testLegacyZeroFreeHidesDiskFiguresButKeepsOwnerMeasurements() throws {
        let json = #"{"total":100,"free":0,"purgeable":0,"dataVolumeUsed":60}"#
        let scan = snapshot(try JSONDecoder().decode(DiskUsage.self, from: Data(json.utf8)))
        let accounting = Accounting(scan)
        XCTAssertNil(scan.disk.capacityMeasured)
        XCTAssertFalse(scan.disk.isValid)
        XCTAssertNil(scan.unattributed)
        XCTAssertNil(accounting.unattributedOnDisk)
        XCTAssertTrue(accounting.diskSegments.isEmpty)
        XCTAssertEqual(accounting.attributedOnDisk, 10)
        XCTAssertEqual(accounting.onDiskByKind[.developerTools], 10)
        XCTAssertEqual(accounting.reclaimable(tier: .safe)[.mac], 10)
    }

    func testLegacyPositiveFreeStillRequiresConsistentCapacity() throws {
        let json = #"{"total":100,"free":20,"purgeable":0,"dataVolumeUsed":60}"#
        var disk = try JSONDecoder().decode(DiskUsage.self, from: Data(json.utf8))
        XCTAssertTrue(disk.isValid)
        XCTAssertEqual(snapshot(disk).unattributed, 50)
        disk.free = 101
        XCTAssertFalse(disk.isValid)
    }

    func testSavedDataMustLeaveRoomForEveryMeasuredSystemVolume() throws {
        // Earlier format-2 scans capped oversized Data readings at the whole disk's used space.
        let json = #"{"total":100,"free":20,"purgeable":0,"dataVolumeUsed":80}"#
        var scan = snapshot(try JSONDecoder().decode(DiskUsage.self, from: Data(json.utf8)))
        scan.owners.append(Owner(id: "macos", name: "macOS", kind: .system, location: "System", isOwnVolume: true, items: [
            Rules.item(Fact(.macOSVolume, key: "System volume", onDisk: .bytes(10))),
            Rules.item(Fact(.macOSVolume, key: "Preboot", onDisk: .bytes(5))),
            Rules.item(Fact(.macOSVolume, key: "Staged updates", onDisk: .notMeasured))
        ]))
        let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(scan))
        XCTAssertTrue(saved.disk.isValid)
        XCTAssertNil(saved.unattributed)
        let accounting = Accounting(saved)
        XCTAssertEqual(accounting.attributedOnDisk, 25)
        XCTAssertEqual(accounting.unattributedOnDisk, 55)
        XCTAssertEqual(accounting.diskSegments.map(\.bytes).reduce(0, +), 100)

        scan.disk.dataVolumeUsed = 66
        XCTAssertNil(scan.unattributed)
        scan.disk.dataVolumeUsed = 65
        XCTAssertEqual(scan.unattributed, 55)
    }

    func testSavedSystemVolumesDistinguishAnExactMaximumFromOverflow() throws {
        let disk = DiskUsage(total: .max, free: 0, purgeable: 0, dataVolumeUsed: 0)
        for (system, overflow) in [(Int64.max - 1, false), (.max, true)] {
            let mac = Owner(id: "macos", name: "macOS", kind: .system, location: "System", isOwnVolume: true, items: [
                Rules.item(Fact(.macOSVolume, key: "System volume", onDisk: .bytes(system))),
                Rules.item(Fact(.macOSVolume, key: "Preboot", onDisk: .bytes(1)))
            ])
            let scan = Snapshot(date: Demo.scanDate, scanDuration: 1, disk: disk, owners: [mac], coverage: [])
            let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(scan))
            let owner = try XCTUnwrap(saved.owner("macos"))
            XCTAssertEqual(owner.onDisk, .max)
            XCTAssertEqual(owner.onDiskMeasure, overflow ? .atLeast(.max) : .bytes(.max))
            XCTAssertEqual(saved.unattributed, overflow ? nil : 0)

            let accounting = Accounting(saved)
            let label = (overflow ? "≥ " : "") + ByteFormat.string(.max)
            XCTAssertEqual(accounting.attributedOnDisk, overflow ? nil : .max)
            XCTAssertEqual(accounting.onDiskByKind[.system], overflow ? nil : .max)
            XCTAssertEqual(accounting.attributedText, label)
            XCTAssertEqual(accounting.diskSegments.first { $0.kind == .system }?.bytesText, label)
            XCTAssertEqual(accounting.unattributedOnDisk, 0)

            let summary = ScanSummary(saved)
            XCTAssertEqual(summary.size(mac.id), overflow ? nil : .max)
            XCTAssertEqual(summary.itemSize(mac.items[0].id), system)
            XCTAssertEqual(summary.itemSize(mac.items[1].id), 1)
        }
    }

    func testExplicitFailureOverridesPlausibleStoredNumbers() throws {
        let json = #"{"total":100,"free":20,"purgeable":0,"capacityMeasured":false}"#
        let disk = try JSONDecoder().decode(DiskUsage.self, from: Data(json.utf8))
        XCTAssertFalse(disk.isValid)
    }

    func testMeasuredZeroAndFailedReadRemainDistinctAfterSaving() throws {
        for free: Int64? in [0, nil] {
            let scan = snapshot(.init(total: 100, free: free, purgeable: 0, dataVolumeUsed: 60))
            let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(scan))
            XCTAssertEqual(saved, scan)
            XCTAssertEqual(saved.format, 2)
            XCTAssertEqual(saved.disk.isValid, free != nil)
            XCTAssertEqual(saved.disk.dataVolumeUsed, 60)
            let accounting = Accounting(saved)
            XCTAssertEqual(accounting.unattributedOnDisk, free == nil ? nil : 50)
            XCTAssertEqual(accounting.diskSegments.first { $0.id == "free" }?.bytes, free)
        }
    }

    func testBothEndsOfTheCapacityRangeAreMeasurable() {
        for free: Int64 in [0, .max] {
            let disk = DiskUsage(total: .max, free: free, purgeable: 0, dataVolumeUsed: nil)
            XCTAssertTrue(disk.isValid)
            XCTAssertEqual(disk.used, free == 0 ? .max : 0)
        }
    }

    func testMissingAndInvalidReadingsCannotProduceDiskFigures() throws {
        let readings: [(Int64?, Int64?)] = [
            (nil, 1), (100, nil), (0, 0), (-1, 0), (100, -1), (100, 101), (.min, .max), (.max, .min)
        ]
        for (total, free) in readings {
            let disk = DiskUsage(total: total, free: free, purgeable: 0, dataVolumeUsed: nil)
            let saved = try JSONDecoder().decode(DiskUsage.self, from: JSONEncoder().encode(disk))
            XCTAssertFalse(saved.isValid)
            let scan = snapshot(saved)
            XCTAssertNil(scan.unattributed)
            let accounting = Accounting(scan)
            XCTAssertEqual(accounting.attributedOnDisk, 10)
            XCTAssertNil(accounting.unattributedOnDisk)
            XCTAssertTrue(accounting.diskSegments.isEmpty)
        }
    }

    func testUnusableDataVolumeFallsBackToValidDiskCapacity() {
        for data: Int64 in [.min, 81] {
            let scan = snapshot(.init(total: 100, free: 20, purgeable: 0, dataVolumeUsed: data))
            XCTAssertNil(scan.unattributed)
            let accounting = Accounting(scan)
            XCTAssertEqual(accounting.unattributedOnDisk, 70)
            XCTAssertFalse(accounting.diskSegments.contains { $0.id == "other" })
            XCTAssertEqual(accounting.diskSegments.map(\.bytes).reduce(0, +), 100)
        }
    }
}
