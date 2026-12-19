import XCTest
@testable import StorageCore

final class ScanComparisonTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000, floor: Int64 = 100_000_000
    private let build = "go/goBuildCache", module = "go/goModuleCache"
    private let day: TimeInterval = 86_400

    private func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

    private func owner(_ id: String, _ facts: [Fact], kind: OwnerKind = .developerTools) -> Owner {
        Owner(id: id, name: "Sample", kind: kind, location: "", isOwnVolume: id == "macos", items: facts.map(Rules.item))
    }

    private func go(_ bytes: Int64, _ modules: Measure? = nil) -> Owner {
        var facts = [Fact(.goBuildCache, onDisk: .bytes(bytes))]
        if let modules { facts.append(Fact(.goModuleCache, onDisk: modules)) }
        return owner("go", facts)
    }

    private func scan(_ seconds: Double, _ owners: [Owner] = [], used: Int64 = 10) -> ScanSummary {
        ScanSummary(Snapshot(date: date(seconds), scanDuration: 2,
                             disk: DiskUsage(total: 500 * gb, free: 500 * gb - used, purgeable: 0, dataVolumeUsed: nil),
                             owners: owners, coverage: []))
    }

    private func pair(_ a: ScanSummary, _ b: ScanSummary, runs: [RunRecord] = []) throws -> ScanComparison {
        try XCTUnwrap(History(scans: [a, b], runs: runs).comparison(from: 0, to: 1))
    }

    func testOrderedPairSharedDiskAndOwnerWordingAndLargestChildOnly() throws {
        let a = scan(0, [go(9 * floor, .bytes(103 * floor))], used: 470 * gb)
        let b = scan(day, [go(3 * gb, .bytes(105 * floor))], used: 4_827 * floor)
        let h = History(scans: [b, a])
        let result = try XCTUnwrap(h.comparison(from: 1, to: 0))
        XCTAssertEqual(result, h.comparison(from: 0, to: 1))
        XCTAssertEqual(result.earlier, a)
        XCTAssertEqual(result.later, b)
        XCTAssertEqual(result.diskDelta, 127 * floor)
        XCTAssertEqual(result.diskText, "12.7 GB more used on your Mac")
        XCTAssertEqual(result.owners.first?.delta, 23 * floor)
        XCTAssertEqual(result.itemChanges.map(\.id), [build, module])
        XCTAssertEqual(result.itemChanges.map(\.delta), [21 * floor, 2 * floor])
        XCTAssertEqual(result.digest.findings.map(\.text), ["Go grew by 2.3 GB. Its build cache grew by 2.1 GB."])
        XCTAssertEqual(result.digest.findings.first?.child?.id, build)
        XCTAssertNil(result.digest.emptyText)
        XCTAssertNil(result.digest.gapText)
        XCTAssertNil(result.digest.overflowText)
        XCTAssertEqual(h.changes(from: 1, to: 0).map(\.delta), [23 * floor])
    }

    func testReorderedDecodedHistoryRetainsAllScansAndComparesByTime() throws {
        let a = scan(0, [go(gb)], used: 2 * gb), b = scan(1, [go(0)], used: gb)
        var h = History(scans: [a, b])
        h.scans.reverse()
        XCTAssertEqual(h.changes(from: 0, to: 1).first?.delta, -gb)
        let saved = try JSONDecoder().decode(History.self, from: JSONEncoder().encode(h))
        XCTAssertEqual(saved.scans, [a, b])
        let result = try XCTUnwrap(saved.comparison(from: 1, to: 0))
        XCTAssertNotEqual(result.earlierLabel, result.laterLabel)
        XCTAssertEqual(result.diskText, "1.0 GB less used on your Mac")
        XCTAssertEqual(result.digest.findings.map(\.text), ["Go shrank by 1.0 GB."])
        XCTAssertEqual(result.owners.first?.after, .exact(0))
        XCTAssertEqual(result.itemChanges.first?.delta, -gb)
    }

    func testSameInvalidAndTiedSelectionsHaveNoDirection() {
        XCTAssertEqual(ScanDigest.firstScanText, "The next scan will show what changed.")
        let a = scan(0, [go(0)])
        for seconds in [0.0, 0.9] {
            let h = History(scans: [a, scan(seconds, [go(gb)]), scan(day, [go(2 * gb)])])
            for (from, to) in [(0, 0), (0, 1), (1, 0), (1, 2), (-1, 0), (0, 3), (Int.min, Int.max)] {
                XCTAssertNil(h.comparison(from: from, to: to))
                XCTAssertTrue(h.changes(from: from, to: to).isEmpty)
            }
            XCTAssertEqual(h.series(ownerID: "go").map(\.index), [2])
            XCTAssertNil(h.forecast(minimumSpan: 0))
        }
    }

    func testRepeatedLocalHourHasDistinctLabelsInTheComparisonAndDigest() throws {
        var a = scan(0), b = scan(0, [go(gb)])
        // Both scans are 1:30 AM in Chicago on the day daylight saving time ends.
        a.date = try Date("2026-11-01T06:30:00Z", strategy: .iso8601)
        b.date = a.date.addingTimeInterval(3600)
        let result = try pair(b, a)
        XCTAssertNotEqual(result.earlierLabel, result.laterLabel)
        let text = try XCTUnwrap(result.digest.findings.first?.text)
        XCTAssertTrue(text.contains(result.earlierLabel))
        XCTAssertTrue(text.contains(result.laterLabel))
    }

    func testDifferentTimesAcrossAnOffsetChangeShowBothOffsets() throws {
        var a = scan(0), b = scan(0)
        // In Chicago the clock goes from 1:55 AM to 1:05 AM during these ten minutes.
        a.date = try Date("2026-11-01T06:55:00Z", strategy: .iso8601)
        b.date = a.date.addingTimeInterval(600)
        let result = try pair(b, a)
        let zone = TimeZone.current
        let sameDay = Calendar.current.isDate(a.date, inSameDayAs: b.date)
        for (date, label) in [(a.date, result.earlierLabel), (b.date, result.laterLabel)] {
            if sameDay, zone.secondsFromGMT(for: a.date) != zone.secondsFromGMT(for: b.date) {
                XCTAssertTrue(label.contains(date.formatted(.dateTime.timeZone(.localizedGMT(.short)))))
            } else {
                XCTAssertEqual(label, date.formatted(date: .abbreviated, time: sameDay ? .standard : .omitted))
            }
        }
    }

    func testAbsentFilteredZeroAndTrueMeasuredZeroStayDistinct() throws {
        let listed = scan(0, [go(gb)]), missing = scan(day)
        let before = try pair(listed, missing)
        let row = try XCTUnwrap(before.owners.first)
        XCTAssertNil(row.delta)
        XCTAssertEqual(row.listedBytes, gb)
        XCTAssertEqual(row.after.text, "Not listed in this scan")
        XCTAssertEqual(before.digest.findings.map(\.text), ["Go was listed at 1.0 GB on \(before.earlierLabel). It wasn’t listed in this scan."])
        XCTAssertEqual(before.digest.gapCount, 0)
        let after = try pair(scan(0), scan(day, [go(gb)]))
        XCTAssertEqual(after.owners.first?.before, .notListed)
        XCTAssertEqual(after.digest.findings.map(\.text), ["Go wasn’t listed on \(after.earlierLabel). It was listed at 1.0 GB on \(after.laterLabel)."])
        let zero = try pair(scan(0, [go(0)]), scan(day, [go(floor)]))
        XCTAssertEqual(zero.owners.first?.before.text, "0 bytes")
        XCTAssertEqual(zero.digest.findings.map(\.text), ["Go grew by 100 MB."])
        for bytes in [0, gb - 1] {
            let small = try pair(scan(0, [go(bytes)]), missing)
            XCTAssertTrue(small.digest.findings.isEmpty)
            XCTAssertEqual(small.digest.gapCount, 0)
        }
        var unknown = missing
        unknown.names["go"] = "Go"
        let gap = try pair(listed, unknown)
        XCTAssertNil(gap.owners.first?.listedBytes)
        XCTAssertEqual(gap.owners.first?.after.text, "Not measured exactly")
        XCTAssertTrue(gap.digest.findings.isEmpty)
        XCTAssertEqual(gap.digest.gapText, "1 item couldn’t be compared")
    }

    func testChangedSetOrBoundKeepsMeasuredSiblingAndNeverDropsOwnerToZero() throws {
        let a = scan(0, [go(0, .bytes(gb))])
        let b = scan(day, [go(floor)])
        let missing = try pair(a, b)
        XCTAssertEqual(missing.owners.first?.changeText, "Different items measured")
        XCTAssertNil(missing.owners.first?.delta)
        XCTAssertEqual(missing.itemChanges.map(\.id), [build, module])
        XCTAssertEqual(missing.itemChanges.map(\.delta), [floor, nil])
        XCTAssertEqual(missing.digest.findings.map(\.id), [build, module])
        XCTAssertEqual(missing.digest.findings.first?.text, "Go · Build cache grew by 100 MB.")
        XCTAssertEqual(missing.digest.gapCount, 1)
        XCTAssertTrue(History(scans: [a, b]).changes(from: 0, to: 1).isEmpty)
        for measure in [Measure.atLeast(0), .atLeast(gb), .notMeasured, .unknown] {
            let partial = try pair(a, scan(day, [go(floor, measure)]))
            XCTAssertEqual(partial.owners.first?.after, .unmeasured)
            XCTAssertEqual(partial.itemChanges.last?.after, .unmeasured)
            XCTAssertEqual(partial.digest.findings.map(\.id), [build])
            XCTAssertEqual(partial.digest.gapCount, 1)
        }
    }

    func testInclusiveFloorsBeforeRoundingAndStableChildTies() throws {
        let initial = scan(0, [go(0, .bytes(0))])
        let small = try pair(initial, scan(day, [go(floor - 1, .bytes(0))]))
        XCTAssertEqual(small.digest.emptyText, "No measured changes of 100 MB or more")
        XCTAssertEqual(small.digest.gapCount, 0)
        XCTAssertTrue(small.digest.findings.isEmpty)
        let total = try pair(initial, scan(day, [go(floor - 1, .bytes(1))]))
        XCTAssertEqual(total.digest.findings.map(\.text), ["Go grew by 100 MB."])
        XCTAssertNil(total.digest.findings.first?.child)
        let tie = try pair(initial, scan(day, [go(floor, .bytes(floor))]))
        XCTAssertEqual(tie.digest.findings.first?.child?.id, build)
        let offset = try pair(scan(0, [go(gb, .bytes(0))]), scan(day, [go(0, .bytes(gb))]))
        XCTAssertEqual(offset.owners.first?.delta, 0)
        XCTAssertEqual(offset.digest.findings.map(\.id), [build, module])
        XCTAssertEqual(offset.digest.findings.map(\.change.delta), [-gb, gb])
    }

    func testMeasuredThenListedOrderingCapAndSeparateGapCounts() throws {
        func measured(_ later: Bool) -> [Owner] {
            [go(later ? 0 : 3 * floor),
             owner("node", [Fact(.npmCache, onDisk: .bytes(later ? 3 * floor : 0))]),
             owner("python", [Fact(.pipCache, onDisk: .bytes(later ? 2 * floor : 0))]),
             owner("rust", [Fact(.cargoRegistry, onDisk: .bytes(later ? floor : 0))]),
             owner("jvm", [Fact(.gradleCaches, onDisk: .bytes(later ? floor : 0))])]
        }
        let listed = [owner("documents", [Fact(.documents, onDisk: .bytes(gb))], kind: .personalFiles),
                      owner("downloads", [Fact(.downloads, onDisk: .bytes(2 * gb))], kind: .personalFiles),
                      owner("clt", [Fact(.commandLineTools, onDisk: .bytes(gb))], kind: .system),
                      owner("logs", [Fact(.appLogs, onDisk: .bytes(gb))], kind: .system),
                      owner("xcode", [Fact(.xcodeArchives, onDisk: .bytes(gb))])]
        let unsupported = [owner("git", [Fact(.gitBuildOutput, onDisk: .bytes(gb))]),
                           owner("nix", [Fact(.nixDeadPaths, onDisk: .bytes(gb))]),
                           owner("homebrew", [Fact(.homebrewOldVersions, onDisk: .bytes(gb))])]
        let result = try pair(scan(0, measured(false) + listed), scan(day, measured(true) + unsupported))
        XCTAssertEqual(result.digest.findings.map(\.id), ["go", "node", "python", "jvm", "rust", "downloads"])
        XCTAssertEqual(result.owners.prefix(10).map(\.id), ["go", "node", "python", "jvm", "rust", "downloads", "clt", "documents", "logs", "xcode"])
        XCTAssertEqual(result.digest.overflowCount, 4)
        XCTAssertEqual(result.digest.overflowText, "4 more changes")
        XCTAssertEqual(result.digest.gapCount, 3)
        XCTAssertEqual(result.digest.gapText, "3 items couldn’t be compared")
        XCTAssertEqual(result.itemChanges.count, 10)
    }

    func testLegacyTotalsAreInspectableWithoutInventingNewListings() throws {
        let old = ScanSummary(date: date(0), used: 50, free: 50, owners: ["go": 0], names: ["go": "Go"])
        let current = scan(day, [go(gb), owner("node", [Fact(.npmCache, onDisk: .bytes(gb))])])
        let result = try pair(old, current)
        XCTAssertEqual(result.legacyText, "The earlier scan didn’t save item details.")
        XCTAssertEqual(result.diskDelta, -40)
        XCTAssertEqual(result.owners.first?.before, .legacy(0))
        XCTAssertEqual(result.owners.first?.before.text, "0 bytes · Earlier total · precision unknown")
        XCTAssertTrue(result.owners.allSatisfy { $0.delta == nil && $0.listedBytes == nil })
        XCTAssertTrue(result.itemChanges.allSatisfy { $0.before == .noDetails && $0.delta == nil })
        XCTAssertTrue(result.digest.findings.isEmpty)
        XCTAssertEqual(result.digest.gapCount, 2)
        var legacyVolume = old
        legacyVolume.format = nil
        legacyVolume.owners = ["macos": gb, "nix": gb]
        legacyVolume.names = [:]
        let volumes = try pair(legacyVolume, scan(day))
        XCTAssertEqual(volumes.owners.map(\.before), [.unmeasured, .unmeasured])
        XCTAssertTrue(volumes.digest.findings.isEmpty)
    }

    func testAnIdentityOmittedFromModernSummariesIsNotAMissingProvider() throws {
        let id = "app:sample"
        let old = ScanSummary(date: date(0), used: 50, free: 50, owners: [id: gb, "go": gb], names: [:])
        let current = scan(day, [owner(id, [Fact(.appData, onDisk: .bytes(gb))], kind: .apps)])
        XCTAssertFalse(current.ownerIDs.contains(id))
        let result = try pair(old, current)
        let app = try XCTUnwrap(result.owners.first { $0.id == id })
        XCTAssertEqual(app.before, .legacy(gb))
        XCTAssertEqual(app.after, .unmeasured)
        XCTAssertEqual(result.owners.first { $0.id == "go" }?.after, .notListed)
        XCTAssertTrue(result.digest.findings.isEmpty)
        var other = scan(0, [go(gb)])
        other.items?["go/unknown"] = ItemRecord(kind: "unknown", scope: "w", bytes: gb)
        let items = try pair(other, current).itemChanges
        XCTAssertEqual(items.first { $0.id == "go/unknown" }?.after, .unmeasured)
    }

    func testCorruptKindScopeOrDuplicateCannotBecomeMeasuredOrNewlyListed() throws {
        let start = scan(0, [go(gb)])
        for (kind, scope) in [("futureKind", "w"), ("goBuildCache", "e"), ("goModuleCache", "w")] {
            var corrupt = scan(day, [go(2 * gb)])
            corrupt.items?[build] = ItemRecord(kind: kind, scope: scope, bytes: 2 * gb)
            let result = try pair(start, corrupt)
            XCTAssertNil(result.owners.first?.delta)
            XCTAssertEqual(result.itemChanges.first?.name, "Build cache")
            XCTAssertEqual(result.itemChanges.first?.after, .unmeasured)
            XCTAssertTrue(result.digest.findings.isEmpty)
            let series = History(scans: [start, corrupt, scan(day * 2, [go(gb)])]).series(ownerID: "go")
            XCTAssertEqual(series.map(\.index), [0, 2])
            XCTAssertTrue(series.allSatisfy(\.isAlone))
        }
        var repeated = go(gb)
        repeated.items += repeated.items
        for owners in [[repeated], [go(gb), go(gb)]] {
            let ambiguous = try pair(start, scan(day, owners))
            XCTAssertEqual(ambiguous.itemChanges.first?.after, .unmeasured)
            XCTAssertNil(ambiguous.owners.first?.delta)
            XCTAssertTrue(ambiguous.digest.findings.isEmpty)
            XCTAssertTrue(try pair(scan(0), scan(day, owners)).digest.findings.isEmpty)
        }
    }

    func testAnOrphanRecordCannotSupplyCategoryEvidenceOrCleanupIdentity() throws {
        var orphan = scan(day, [go(2 * gb)])
        orphan.owners.removeAll()
        orphan.names.removeAll()
        let valid = scan(0, [go(gb)])
        let pairWithOrphan = try pair(valid, orphan)
        XCTAssertEqual(pairWithOrphan.owners.first?.after, .unmeasured)
        XCTAssertEqual(pairWithOrphan.itemChanges.first?.after, .unmeasured)
        XCTAssertTrue(pairWithOrphan.digest.findings.isEmpty)

        let other = scan(0, [owner("node", [Fact(.npmCache, onDisk: .bytes(gb))])])
        XCTAssertTrue(try pair(other, orphan, runs: [recordedRun()]).notes.isEmpty)
    }

    func testSeparateVMHostGuestEstimatesAndAllocatedCategoryMeasurements() throws {
        func sample(_ time: Double, _ bytes: Int64) -> ScanSummary {
            var docker = owner("docker", [Fact(.dockerBuildCache, onDisk: .bytes(0)), Fact(.dockerDiskSlack, onDisk: .bytes(bytes))])
            docker.hostBytes = bytes
            var podman = owner("podman", [Fact(.podmanUnusedImages, onDisk: .bytes(bytes))])
            podman.hostSizeUnknown = true
            let store = Fact(.pnpmStore, onDisk: .bytes(bytes), sharedBytes: bytes / 2, reclaimable: .bytes(1))
            return scan(time, [docker, podman, owner("node", [store]),
                               owner("nix", [Fact(.nixDeadPaths, onDisk: .bytes(bytes))]),
                               owner("homebrew", [Fact(.homebrewOldVersions, onDisk: .bytes(bytes))])])
        }
        let result = try pair(sample(0, gb), sample(day, 3 * gb))
        XCTAssertEqual(result.owners.compactMap(\.delta), [2 * gb])
        XCTAssertEqual(result.itemChanges.map(\.id), ["node/pnpmStore"])
        XCTAssertEqual(result.itemChanges.first?.delta, 2 * gb)
        XCTAssertEqual(result.digest.findings.map(\.id), ["node"])
        XCTAssertEqual(result.digest.gapCount, 2)
    }

    func testBothChartSizesUseSegmentsForEqualCardinalityMembershipAndMissingPoints() throws {
        func volume(_ role: String) -> Owner {
            owner("macos", [Fact(.macOSVolume, key: role, onDisk: .bytes(gb))], kind: .system)
        }
        let a = volume("System volume"), b = volume("Swap and sleep image")
        let missing = scan(5), unmeasured = scan(7, [owner("macos", [], kind: .system)])
        var legacy = scan(9, [a])
        legacy.items = nil
        let h = History(scans: [scan(0, [a]), scan(1, [a]), scan(2, [b]), scan(3, [a]), scan(4, [a]),
                                missing, scan(6, [a]), unmeasured, scan(8, [a]), legacy, scan(10, [a])])
        let points = h.series(ownerID: "macos")
        XCTAssertEqual(points.map(\.index), [0, 1, 2, 3, 4, 6, 8, 10])
        XCTAssertEqual(points.map(\.segment), [0, 0, 1, 2, 2, 3, 4, 5])
        XCTAssertEqual(points.filter(\.isAlone).map(\.index), [2, 6, 8, 10])
        XCTAssertNil(h.comparison(from: 1, to: 2)?.owners.first?.delta)
        XCTAssertEqual(h.comparison(from: 0, to: 10)?.owners.first?.delta, 0)
        XCTAssertEqual(h.series().map(\.segment), Array(repeating: 0, count: 11))
    }

    func testInvalidDiskIsAGapWhileItemsAndMeasuredFullDiskRemainUsable() throws {
        let a = scan(0, [go(0)], used: gb)
        let b = scan(day, [go(floor)], used: 500 * gb)
        XCTAssertEqual(try pair(a, b).diskDelta, 499 * gb)
        XCTAssertNil(History(scans: [a, b]).forecast(minimumSpan: 1))
        for (used, free, valid) in [(Int64(1), Int64(0), nil as Bool?), (3, 1, false), (0, 0, true), (1, -1, true), (.max, 1, true)] {
            var bad = b
            bad.used = used
            bad.free = free
            bad.diskValid = valid
            let h = History(scans: [a, bad, scan(2 * day, [go(floor)], used: gb * 3)])
            let result = try XCTUnwrap(h.comparison(from: 0, to: 1))
            XCTAssertNil(result.diskDelta)
            XCTAssertEqual(result.diskText, "Disk usage couldn’t be compared.")
            XCTAssertEqual(result.digest.findings.first?.change.delta, floor)
            XCTAssertEqual(h.series().map(\.index), [0, 2])
            XCTAssertTrue(h.series().allSatisfy(\.isAlone))
            XCTAssertEqual(h.series(ownerID: "go").map(\.segment), [0, 0, 0])
            XCTAssertNil(h.forecast(minimumSpan: 1))
        }
    }

    func testForecastUsesOnlyContiguousValidSuffixAndSafePositiveDurations() throws {
        let first = scan(0, used: gb), last = scan(28 * day, used: 29 * gb)
        let result = try XCTUnwrap(History(scans: [last, first]).forecast())
        XCTAssertEqual(result.basedOn, first.date...last.date)
        XCTAssertEqual(result.bytesPerDay, Double(gb))
        XCTAssertEqual(result.daysUntilFull, 471)
        var bad = scan(-day, used: 0)
        bad.diskValid = false
        let h = History(scans: [scan(-2 * day), bad, first, last])
        XCTAssertEqual(h.forecast(), result)
        XCTAssertNil(h.forecast(window: -1))
        XCTAssertNil(h.forecast(window: 1))
        XCTAssertNil(History(scans: [first, scan(28 * day - 1, used: 2 * gb)]).forecast())
        XCTAssertNil(History(scans: [first, scan(28 * day, used: 0)]).forecast())
        XCTAssertNil(History(scans: [first, scan(28 * day, used: gb)]).forecast())
        XCTAssertNil(History(scans: [first, first]).forecast(minimumSpan: 0))
        var huge = scan(365 * day, used: 1)
        huge.free = Int64.max - 1
        XCTAssertNil(History(scans: [scan(0, used: 0), huge]).forecast())
        XCTAssertNil(History(scans: [first, scan(day), scan(day + 0.5), last]).forecast(minimumSpan: 1))
    }

    func testLargestRepresentableSignedChangeAndOverflowLeaveValidChildren() throws {
        for (a, b, delta) in [(Int64.max, Int64(0), -Int64.max), (0, Int64.max, Int64.max)] {
            let result = try pair(scan(0, [go(a)]), scan(day, [go(b)]))
            XCTAssertEqual(result.digest.findings.first?.change.delta, delta)
            XCTAssertEqual(result.itemChanges.first?.delta, delta)
        }
        let overflow = try pair(scan(0, [go(0, .bytes(1))]), scan(day, [go(.max, .bytes(1))]))
        XCTAssertNil(overflow.owners.first?.delta)
        XCTAssertEqual(overflow.digest.findings.map(\.id), [build])
        XCTAssertEqual(overflow.digest.findings.first?.change.delta, .max)
    }

    private func recordedRun(_ start: Double = 10, _ finish: Double = 20) -> RunRecord {
        var result = Demo.cacheExample(.growth).history.runs[0]
        result.started = date(start)
        result.finished = date(finish)
        return result
    }

    func testSavedRunsAndExistingEventsAreDatedOrderedAndDeduplicated() throws {
        var h = Demo.cacheExample(.growth).history
        let all = try XCTUnwrap(h.comparison(from: 2, to: 0))
        XCTAssertEqual(all.notes.map(\.date), h.runs.map(\.started).reversed())
        XCTAssertEqual(all.notes.map(\.itemID), [build, build])
        XCTAssertEqual(all.notes.map(\.ownerID), ["go", "go"])
        let full = h.runs[0]
        var compact = full
        compact.isCompact = true
        compact.steps[0].step.item.targets = []
        compact.steps[0].step.approvedTargets = []
        compact.steps[0].step.ownerName = "Other display name"
        let note = "Build cache cleaned on \(full.started.formatted(.dateTime.month(.abbreviated).day()))"
        let explicit = ScanEvent(ownerID: "go", text: "Build cache checked")
        h.scans[2].events = [explicit, explicit, ScanEvent(ownerID: "go", text: note), ScanEvent(ownerID: "node", text: "Unrelated")]
        h.runs.insert(compact, at: 0)
        let selected = try XCTUnwrap(h.comparison(from: 1, to: 2))
        XCTAssertEqual(selected.notes.map(\.text), [note, explicit.text])
        XCTAssertEqual(selected.notes.map(\.date), [full.started, h.scans[2].date])
        XCTAssertNil(selected.notes.last?.itemID)
        XCTAssertEqual(selected.notes.first?.itemID, build)
        let unsaved: Set<UUID> = [full.id]
        XCTAssertEqual(h.comparison(from: 0, to: 2, unsavedRunIDs: unsaved)?.notes.map(\.date), [h.runs[2].started, h.scans[2].date])
        XCTAssertEqual(h.changes(from: 1, to: 2, unsavedRunIDs: unsaved).first?.notes, [explicit.text])
        var uncertain = h
        uncertain.scans[1].scanDuration = nil
        XCTAssertEqual(uncertain.comparison(from: 1, to: 2)?.notes.map(\.text), [explicit.text])
        h.runs[0].steps[0].outcome = .failed(error: "Failed")
        XCTAssertEqual(h.comparison(from: 1, to: 2)?.notes.map(\.text), [explicit.text])
    }

    func testReselectingScansWithoutTheCategoryCannotRestoreAnExcludedEcho() throws {
        let first = scan(0, [owner("go", [Fact(.goModuleCache, onDisk: .bytes(gb))])])
        let middle = scan(5, [go(gb)])
        var last = scan(100, [owner("go", [Fact(.goModuleCache, onDisk: .bytes(0))])])
        let run = recordedRun()
        let note = try XCTUnwrap(pair(middle, last, runs: [run]).notes.first)
        let manual = ScanEvent(ownerID: "go", text: "Build cache checked")
        last.events = [ScanEvent(ownerID: "go", text: note.text), manual]
        let history = History(scans: [first, middle, last], runs: [run])
        for start in [1, 0] {
            let result = try XCTUnwrap(history.comparison(from: start, to: 2, unsavedRunIDs: [run.id]))
            XCTAssertEqual(result.notes.map(\.text), [manual.text])
        }
        XCTAssertEqual(history.changes(from: 0, to: 2, unsavedRunIDs: [run.id]).first?.notes, [manual.text])
        XCTAssertEqual(history.comparison(from: 2, to: 0)?.notes.map(\.text), [manual.text])
        XCTAssertEqual(history.comparison(from: 2, to: 1)?.notes.first, note)
    }

    func testJournalCheckpointCannotBoundEarlierWorkButFinalizedFailureCan() throws {
        let example = Demo.cacheExample(.growth)
        let a = example.history.scans[1]
        var run = example.history.runs[0], b = example.history.scans[2]
        b.date = run.finished.addingTimeInterval(1)
        let plan = CleanupPlan(snapshot: example.snapshot, selected: [module], picks: [:], previewTime: run.started)
        let step = try XCTUnwrap(plan.steps.first)
        run.freeSpace = FreeSpace(before: gb, after: nil)
        run.steps.append(.init(step: step, outcome: .failed(error: StepOutcome.interruptedMessage)))
        XCTAssertTrue(try pair(a, b, runs: [run]).notes.isEmpty)
        run.steps[1].outcome = .failed(error: "Tool failed")
        XCTAssertEqual(try pair(a, b, runs: [run]).notes.map(\.itemID), [build])
        run.freeSpace = nil
        XCTAssertEqual(try pair(a, b, runs: [run]).notes.map(\.date), [run.started])
    }

    func testFolderClearRequiresTheSingleRecordedInvocationForThatStep() throws {
        let a = scan(0, [go(gb, .bytes(gb))]), b = scan(100, [go(0, .bytes(0))])
        var run = recordedRun()
        let note = try XCTUnwrap(pair(a, b, runs: [run]).notes.first)
        let command = Command("go", ["clean", "-cache"])
        for action in [Action.runAfterRecheck(command, .mac), .runOnTargets(command, .mac)] {
            var unsupported = run
            unsupported.steps[0].step.item.action = action
            unsupported.steps[0].executed = ["go clean -modcache"]
            XCTAssertTrue(try pair(a, b, runs: [unsupported]).notes.isEmpty)
        }
        for compact in [false, true] {
            run.isCompact = compact
            for commands in [["go clean -modcache"], ["go clean -cache", "extra"], ["go clean -cache …"]] {
                run.steps[0].executed = commands
                XCTAssertTrue(try pair(a, b, runs: [run]).notes.isEmpty)
            }
        }
        let plan = CleanupPlan(snapshot: Demo.cacheExample(.growth).snapshot, selected: [module], picks: [:], previewTime: run.started)
        run.steps[0].executed = ["go clean -modcache"]
        run.steps.append(.init(step: try XCTUnwrap(plan.steps.first), outcome: .done(measured: nil), executed: ["go clean -modcache"]))
        var echoed = b
        echoed.events = [ScanEvent(ownerID: "go", text: note.text)]
        XCTAssertEqual(try pair(a, echoed, runs: [run]).notes.map(\.itemID), [module])
    }

    func testDuplicateRunsMustAgreeOnCommandsRetainedByBothCopies() throws {
        let a = scan(0, [go(gb)]), b = scan(100, [go(0)])
        var full = recordedRun(), compact = full
        compact.isCompact = true
        compact.steps[0].executed = ["go clean -modcache"]
        XCTAssertTrue(try pair(a, b, runs: [compact, full]).notes.isEmpty)
        full.steps[0].step.item.action = .clearFolder(Command("tool", ["{previewTime}", "é"]), root: "/cache", .mac)
        compact.steps[0].step.item.action = full.steps[0].step.item.action
        full.steps[0].executed = ["tool {previewTime} é"]
        compact.steps[0].executed = ["tool {previewTime} e\u{301}"]
        XCTAssertEqual(try pair(a, b, runs: [full]).notes.map(\.itemID), [build])
        XCTAssertTrue(try pair(a, b, runs: [compact]).notes.isEmpty)
        XCTAssertTrue(try pair(a, b, runs: [compact, full]).notes.isEmpty)
        var wrongAction = full
        wrongAction.steps[0].step.item.action = .clearFolder(Command("tool", ["{previewTime}", "e\u{301}"]), root: "/cache", .mac)
        for copies in [[full, wrongAction], [wrongAction, full]] {
            XCTAssertTrue(try pair(a, b, runs: copies).notes.isEmpty)
        }
        compact.steps[0].step.item.action = wrongAction.steps[0].step.item.action
        XCTAssertEqual(try pair(a, b, runs: [compact]).notes.map(\.itemID), [build])
        XCTAssertTrue(try pair(a, b, runs: [compact, full]).notes.isEmpty)
    }

    func testOnlyCompactFolderCommandsCanUseTheRecordedShortening() throws {
        let a = scan(0, [go(gb)]), b = scan(100, [go(0)])
        let argument = String(repeating: "e\u{301}", count: 1_995)
        let prefix = "tool " + argument
        var full = recordedRun()
        full.steps[0].step.item.action = .clearFolder(Command("tool", [argument + "a"]), root: "/cache", .mac)
        full.steps[0].executed = [prefix + "a"]
        var compact = full
        compact.isCompact = true
        compact.steps[0].executed = [prefix + " …"]
        XCTAssertEqual(try pair(a, b, runs: [compact]).notes.map(\.itemID), [build])
        XCTAssertEqual(try pair(a, b, runs: [compact, full]).notes.map(\.itemID), [build])
        var shortenedFull = compact
        shortenedFull.isCompact = false
        XCTAssertTrue(try pair(a, b, runs: [shortenedFull]).notes.isEmpty)
        var conflict = full
        conflict.steps[0].executed = [prefix + "b"]
        XCTAssertTrue(try pair(a, b, runs: [compact, full, conflict]).notes.isEmpty)

        // Both shortened lines are identical, but the recorded arguments have distinct bytes.
        full.steps[0].step.item.action = .clearFolder(Command("tool", [argument + "é"]), root: "/cache", .mac)
        full.steps[0].executed = [prefix + "é"]
        compact.steps[0].step.item.action = .clearFolder(Command("tool", [argument + "e\u{301}"]), root: "/cache", .mac)
        XCTAssertEqual(try pair(a, b, runs: [compact]).notes.map(\.itemID), [build])
        XCTAssertTrue(try pair(a, b, runs: [compact, full]).notes.isEmpty)
        XCTAssertTrue(try pair(a, b, runs: [full, compact]).notes.isEmpty)
    }

    func testRunBoundariesExcludeScanOverlapUnknownDurationsAndSavedSecondTies() throws {
        let a = scan(0, [go(gb)]), b = scan(100, [go(floor)])
        XCTAssertEqual(try pair(a, b, runs: [recordedRun(3, 99)]).notes.map(\.date), [date(3)])
        for (start, finish) in [(-10.0, -1.0), (-1, 3), (1, 4), (2, 8), (2.9, 8),
                                (3, 3), (3.1, 3.9), (4, 3), (10, 100), (10, 100.1), (10, 101), (101, 102)] {
            XCTAssertTrue(try pair(a, b, runs: [recordedRun(start, finish)]).notes.isEmpty)
        }
        for value in [nil, -1.0, Double.infinity, .nan, 99, 110] {
            var uncertain = a
            uncertain.scanDuration = value
            XCTAssertTrue(try pair(uncertain, b, runs: [recordedRun()]).notes.isEmpty)
        }
        var fractional = scan(0.9, [go(gb)])
        fractional.scanDuration = 2.2
        let h = History(scans: [fractional, b], runs: [recordedRun(3.2, 8)])
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        let saved = try decoder.decode(History.self, from: encoder.encode(h))
        XCTAssertEqual(h.comparison(from: 0, to: 1)?.notes, [])
        XCTAssertEqual(saved.comparison(from: 0, to: 1)?.notes, [])
    }

    func testOnlySuccessfulObservedWorkOnTheExactCategoryAddsANote() throws {
        let a = scan(0, [go(gb)]), b = scan(100, [go(floor)])
        let valid = recordedRun()
        XCTAssertTrue(try pair(a, b, runs: [valid, recordedRun(10, 21)]).notes.isEmpty)
        for outcome in [StepOutcome.failed(error: "Interrupted"), .notRun(reason: "Stopped"), .skipped(reason: "Changed")] {
            var attempt = valid
            attempt.steps[0].outcome = outcome
            XCTAssertTrue(try pair(a, b, runs: [attempt]).notes.isEmpty)
            XCTAssertTrue(try pair(a, b, runs: [valid, attempt]).notes.isEmpty)
        }
        for id in ["node/goBuildCache", "go/goBuildCache:other", "goBuildCache", module] {
            var other = valid
            other.steps[0].step.item.id = id
            XCTAssertTrue(try pair(a, b, runs: [other]).notes.isEmpty)
        }
        var wrongKind = valid
        wrongKind.steps[0].step.item.kind = .goModuleCache
        XCTAssertTrue(try pair(a, b, runs: [wrongKind]).notes.isEmpty)
        var guest = valid
        guest.steps[0].step.destination = .containerDisk
        guest.steps[0].step.item.action = .runAfterRecheck(Command("example", []), .containerDisk)
        XCTAssertTrue(try pair(a, b, runs: [guest]).notes.isEmpty)
        var noWork = valid
        noWork.steps[0].executed = [""]
        XCTAssertTrue(try pair(a, b, runs: [noWork]).notes.isEmpty)
        noWork.steps[0].executed = []
        XCTAssertTrue(try pair(a, b, runs: [noWork]).notes.isEmpty)
        noWork.steps[0].outcome = .partial(measured: nil, problems: ["Unknown"])
        XCTAssertTrue(try pair(a, b, runs: [noWork]).notes.isEmpty)
        var partial = valid
        partial.steps[0].outcome = .partial(measured: nil, problems: ["Other batch failed"])
        let note = try XCTUnwrap(pair(a, b, runs: [partial]).notes.first)
        XCTAssertTrue(note.text.contains("Partly cleaned"))
        XCTAssertEqual(note.itemID, build)
        XCTAssertEqual(try pair(a, b, runs: [valid, valid]).notes.count, 1)
    }

    func testTrashRequiresActualMoveAndLeftAloneIsPartialEvenAfterLaterDeletion() throws {
        let xcode = owner("xcode", [Fact(.xcodeDerivedData, onDisk: .bytes(gb))])
        let a = scan(0, [xcode]), b = scan(100, [xcode]), c = scan(200, [xcode])
        var work = recordedRun()
        work.isCompact = true
        let step = CleanupStep(item: xcode.items[0], ownerName: "Sample", approvedTargets: [], expectedBytes: 42, destination: .trash)
        let moved = TrashEntry(original: "Example", landed: "Trash/Example", identity: nil, bytes: 42, picked: false)
        work.steps = [.init(step: step, outcome: .done(measured: 42), leftAlone: ["Already gone"])]
        XCTAssertTrue(try pair(a, b, runs: [work]).notes.isEmpty)
        work.steps[0].trashed = [moved]
        work.trashDeletions = [.init(date: date(150), deleted: [moved], refused: [])]
        let result = try pair(a, b, runs: [work])
        XCTAssertEqual(result.owners.first?.delta, 0)
        XCTAssertEqual(result.notes.map(\.date), [work.started])
        XCTAssertEqual(result.notes.first?.itemID, "xcode/xcodeDerivedData")
        XCTAssertTrue(result.notes.first?.text.contains("Partly cleaned") == true)
        XCTAssertTrue(try pair(b, c, runs: [work]).notes.isEmpty)
    }

    func testPickedTrashNoteCountsOnlyMovedItemsAndKeepsPartialStatus() throws {
        let a = ScanSummary(Demo.exampleSnapshot())
        var b = a, run = Demo.exampleRun(.exampleAfterTrash)
        b.date.addTimeInterval(day)
        run.steps = run.steps.filter { $0.step.item.action == .pickToTrash }
        let moved = try XCTUnwrap(pair(a, b, runs: [run]).notes.first)
        XCTAssertEqual(moved.itemID, "downloads/downloads")
        XCTAssertEqual(moved.date, run.started)
        let when = run.started.formatted(.dateTime.month(.abbreviated).day())
        XCTAssertEqual(moved.text, "Downloads folder · 2 selected items moved to the Trash on \(when)")
        run.isCompact = true
        run.steps[0].step.approvedTargets = []
        var beforeDeletion = run
        beforeDeletion.trashDeletions = []
        XCTAssertEqual(try pair(a, b, runs: [beforeDeletion, run]).notes, [moved])
        beforeDeletion.steps[0].trashed[0].bytes += 1
        XCTAssertTrue(try pair(a, b, runs: [beforeDeletion, run]).notes.isEmpty)
        run.steps[0].trashed.removeLast()
        run.steps[0].leftAlone = ["Changed"]
        let partial = "Downloads folder · Partly cleaned · 1 selected item moved to the Trash on \(when)"
        XCTAssertEqual(try pair(a, b, runs: [run]).notes.map(\.text), [partial])
        run.steps[0].leftAlone = []
        run.steps[0].outcome = .partial(measured: nil, problems: ["Failed"])
        XCTAssertEqual(try pair(a, b, runs: [run]).notes.map(\.text), [partial])
        run.steps[0].trashed = []
        XCTAssertTrue(try pair(a, b, runs: [run]).notes.isEmpty)
    }
}
