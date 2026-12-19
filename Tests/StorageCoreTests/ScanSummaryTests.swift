import XCTest
@testable import StorageCore

final class ScanSummaryTests: XCTestCase {
    private let build = "go/goBuildCache", modules = "go/goModuleCache"

    private func owner(_ id: String, _ facts: [Fact], kind: OwnerKind = .developerTools) -> Owner {
        Owner(id: id, name: "Private name", kind: kind, location: "/private/location",
              isOwnVolume: id == "macos", items: facts.map(Rules.item))
    }

    private func scan(_ owners: [Owner], free: Int64? = 10) -> Snapshot {
        Snapshot(date: Date(timeIntervalSince1970: 1_800_000_000), scanDuration: 3.25,
                 disk: DiskUsage(total: 100, free: free, purgeable: 0, dataVolumeUsed: nil), owners: owners, coverage: [])
    }

    func testAbsentOwnerAndMeasuredZeroAreDistinctFromIncompleteMembership() {
        let absent = ScanSummary(scan([]))
        XCTAssertEqual(absent.items, [:])
        XCTAssertFalse(absent.ownerIDs.contains("go"))
        XCTAssertNil(absent.size("go"))
        let zero = Fact(.goBuildCache, onDisk: .bytes(0))
        let one = ScanSummary(scan([owner("go", [zero])]))
        XCTAssertEqual(one.size("go"), 0)
        XCTAssertEqual(one.memberIDs("go"), [build])
        let measured = ScanSummary(scan([owner("go", [zero, Fact(.goModuleCache, onDisk: .bytes(15))])]))
        XCTAssertEqual(measured.size("go"), 15)
        XCTAssertEqual(measured.memberIDs("go"), [build, modules])
        XCTAssertEqual(measured.itemSize(build), 0)
        for (measure, complete) in [(Measure.atLeast(0), true), (.notMeasured, true), (.unknown, true), (.bytes(-1), true), (.bytes(15), false)] {
            var other = Fact(.goModuleCache, onDisk: measure)
            other.targetsComplete = complete
            let summary = ScanSummary(scan([owner("go", [zero, other])]))
            XCTAssertTrue(summary.ownerIDs.contains("go"))
            XCTAssertNil(summary.size("go"))
            XCTAssertEqual(summary.memberIDs("go"), [build, modules])
            XCTAssertNil(summary.itemSize(modules))
            XCTAssertEqual(summary.itemSize(build), 0)
        }
        let empty = ScanSummary(scan([owner("go", [])]))
        XCTAssertTrue(empty.ownerIDs.contains("go"))
        XCTAssertNil(empty.size("go"))
    }

    func testDuplicateOwnersAndConflictingIDsKeepSafePresenceWithoutAssigningBytes() {
        let a = Fact(.goBuildCache, onDisk: .bytes(11)), b = Fact(.goModuleCache, onDisk: .bytes(7))
        let duplicate = ScanSummary(scan([owner("go", [a]), owner("go", [b])]))
        XCTAssertNil(duplicate.size("go"))
        XCTAssertEqual(duplicate.memberIDs("go"), [build, modules])
        XCTAssertNil(duplicate.itemSize(build))
        XCTAssertNil(duplicate.itemSize(modules))

        let go = owner("go", [a, b])
        var foreign = owner("other", [a])
        foreign.items[0].id = build
        let misplaced = ScanSummary(scan([foreign]))
        XCTAssertTrue(misplaced.ownerIDs.contains("go"))
        XCTAssertEqual(misplaced.memberIDs("go"), [build])
        XCTAssertNil(misplaced.itemSize(build))
        for owners in [[go, foreign], [foreign, go], [owner("go", [a, b, a])]] {
            let summary = ScanSummary(scan(owners))
            XCTAssertNil(summary.size("go"))
            XCTAssertEqual(summary.memberIDs("go"), [build, modules])
            XCTAssertNil(summary.itemSize(build))
            XCTAssertEqual(summary.itemSize(modules), 7)
        }
        var mismatch = owner("go", [a])
        mismatch.items[0].kind = .goModuleCache
        let summary = ScanSummary(scan([mismatch]))
        XCTAssertEqual(summary.memberIDs("go"), [build, modules])
        XCTAssertNil(summary.itemSize(build))
        XCTAssertNil(summary.itemSize(modules))
        XCTAssertNil(summary.size("go"))
    }

    func testOverflowLeavesIndependentCategoriesAndCorruptTotalsAreRejected() {
        let go = owner("go", [Fact(.goBuildCache, onDisk: .bytes(.max)), Fact(.goModuleCache, onDisk: .bytes(1))])
        let summary = ScanSummary(scan([go]))
        XCTAssertNil(summary.size("go"))
        XCTAssertEqual(summary.itemSize(build), .max)
        XCTAssertEqual(summary.itemSize(modules), 1)
        var inconsistent = ScanSummary(scan([owner("go", [Fact(.goBuildCache, onDisk: .bytes(5))])]))
        inconsistent.owners["go"] = 6
        XCTAssertNil(inconsistent.size("go"))
    }

    func testARecognizedIDCannotOverrideContradictoryHostEvidence() {
        let go = owner("go", [Fact(.goBuildCache, onDisk: .bytes(4))])
        var vm = go, missing = go, volume = go, app = go
        vm.hostBytes = 4
        missing.hostSizeUnknown = true
        volume.isOwnVolume = true
        app.kind = .apps
        for invalid in [vm, missing, volume, app] {
            let summary = ScanSummary(scan([invalid]))
            XCTAssertEqual(summary.memberIDs("go"), [build])
            XCTAssertNil(summary.itemSize(build))
            XCTAssertNil(summary.size("go"))
        }
    }

    func testRecordsUseOnlyFixedIdentitiesAndAllocatedMeasurements() throws {
        let cache = Fact(.goBuildCache, name: "Private item", onDisk: .bytes(20), sharedBytes: 12, reclaimable: .bytes(8),
                         targets: [Target("private-a", bytes: 20), Target("private-b", bytes: 20)],
                         root: "/private/root", resolvedPath: "/private/resolved")
        let go = owner("go", [cache, Fact(.goModuleCache, key: "PrivateKey", onDisk: .bytes(0))])
        let node = owner("node", [Fact(.pnpmStore, onDisk: .bytes(12), reclaimable: .bytes(1))])
        let app = owner("app:PrivateApp", [Fact(.appCache, key: "Caches/private", onDisk: .bytes(1))], kind: .apps)
        let service = owner("macos-services", [Fact(.systemCache, key: "Caches/PrivateService", onDisk: .bytes(1))], kind: .system)
        let summary = ScanSummary(scan([go, node, app, service]))
        let data = try JSONEncoder().encode(summary)
        let json = String(decoding: data, as: UTF8.self).lowercased()
        for forbidden in ["private", "targets", "resolvedpath", "caches/", "fingerprint", "location"] {
            XCTAssertFalse(json.contains(forbidden))
        }
        let restored = try JSONDecoder().decode(ScanSummary.self, from: data)
        XCTAssertEqual(restored, summary)
        XCTAssertEqual(restored.names["go"], "Go")
        XCTAssertEqual(restored.items?[build]?.name, "Build cache")
        XCTAssertEqual(restored.itemSize(build), 20)
        XCTAssertNil(restored.size("go"), "an excluded zero is still missing from the total")
        XCTAssertEqual(restored.size("node"), 12)
        XCTAssertNil(restored.size("macos-services"))
    }

    func testEstimatesDerivedRowsAndVMReadingsStayOutOfExactMeasurements() throws {
        let nix = owner("nix", [Fact(.nixDeadPaths, onDisk: .bytes(900)), Fact(.nixLive, onDisk: .bytes(0))])
        let brew = owner("homebrew", [Fact(.homebrewOldVersions, onDisk: .bytes(200))])
        let git = owner("git", [Fact(.gitBuildOutput, onDisk: .bytes(5)), Fact(.gitRecent, onDisk: .bytes(10))])
        let xcode = owner("xcode", [Fact(.xcodeDerivedData, onDisk: .bytes(7)), Fact(.xcodeDeviceSupport, onDisk: .bytes(10)),
                                    Fact(.simulatorsUnavailable, onDisk: .bytes(14), targets: [Target("A"), Target("A")])])
        var docker = owner("docker:PrivateEngine", [Fact(.dockerBuildCache, onDisk: .bytes(0)), Fact(.dockerDiskSlack, onDisk: .bytes(17))])
        docker.hostBytes = 17
        var podman = owner("podman:PrivateMachine", [Fact(.podmanUnusedImages, key: "PrivateConnection", onDisk: .bytes(100))])
        podman.hostSizeUnknown = true
        let summary = ScanSummary(scan([nix, brew, git, xcode, docker, podman]))
        XCTAssertEqual(summary.ownerIDs, ["nix", "homebrew", "git", "xcode"])
        XCTAssertTrue(summary.owners.isEmpty)
        XCTAssertEqual(summary.items?.count, 1)
        XCTAssertEqual(summary.itemSize("xcode/xcodeDerivedData"), 7)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(summary), as: UTF8.self).contains("Private"))
    }

    func testVolumesRequireKnownRolesAndCurrentMeasurementEvenWithValidBytes() {
        let swap = Fact(.macOSVolume, key: "Swap and sleep image", name: "Private volume", onDisk: .bytes(12))
        let preboot = Fact(.macOSVolume, key: "Preboot", onDisk: .notMeasured)
        let mac = owner("macos", [swap, preboot], kind: .system)
        var snapshot = scan([mac], free: nil)
        let summary = ScanSummary(snapshot), id = "macos/macOSVolume:Swap and sleep image"
        XCTAssertFalse(summary.hasValidDisk)
        XCTAssertNil(summary.size("macos"))
        XCTAssertEqual(summary.itemSize(id), 12)
        XCTAssertEqual(summary.items?[id]?.name, "Swap and sleep image")
        snapshot.owners[0].items[1].onDisk = .bytes(8)
        XCTAssertEqual(ScanSummary(snapshot).size("macos"), 20)
        snapshot.format = nil
        XCTAssertNil(ScanSummary(snapshot).itemSize(id))
        snapshot.format = Snapshot.migratedFormat
        XCTAssertNil(ScanSummary(snapshot).size("macos"))
        let unrecognized = owner("macos", [Fact(.macOSVolume, key: "Private", onDisk: .bytes(100))], kind: .system)
        XCTAssertEqual(ScanSummary(scan([unrecognized])).items, [:])
    }

    func testLegacyAbsenceAndUnqualifiedTotalsSurviveAppend() throws {
        let json = """
        {"date":0,"used":40,"free":60,"format":2,"events":[],"owners":{"go":0,"nix":8},
         "names":{"other":"Other"},"unmeasured":["nix","missing"]}
        """
        let old = try JSONDecoder().decode(ScanSummary.self, from: Data(json.utf8))
        let history = History(scans: [old, ScanSummary(scan([]))])
        let restored = try JSONDecoder().decode(History.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(restored, history)
        XCTAssertNil(restored.scans[0].items)
        XCTAssertEqual(restored.scans[1].items, [:])
        XCTAssertNil(old.memberIDs("go"))
        XCTAssertEqual(old.ownerIDs, ["go", "nix", "other", "missing"])
        XCTAssertNil(old.size("go"))
        XCTAssertEqual(old.legacySize("go"), 0)
        XCTAssertNil(old.legacySize("nix"))
        XCTAssertTrue(old.hasValidDisk)
        XCTAssertNil(old.scanDuration)
    }

    func testUnknownKindOrChangedScopeDecodesButCannotSupplyAPoint() throws {
        for (kind, scope) in [("futureCache", "w"), ("goBuildCache", "e"), ("goModuleCache", "w")] {
            let json = """
            {"date":0,"used":40,"free":60,"format":2,"events":[],"owners":{"go":1},"names":{"go":"Go"},
             "items":{"go/goBuildCache":{"k":"\(kind)","s":"\(scope)","b":1}}}
            """
            let saved = try JSONDecoder().decode(ScanSummary.self, from: Data(json.utf8))
            XCTAssertEqual(saved.items?[build]?.kind, kind)
            XCTAssertEqual(saved.items?[build]?.scope, scope)
            XCTAssertNil(saved.itemSize(build))
            XCTAssertNil(saved.size("go"))
        }
    }

    func testCapacityMetadataDisambiguatesZeroAndRejectsInconsistentTotals() {
        let full = ScanSummary(scan([], free: 0))
        XCTAssertTrue(full.hasValidDisk)
        XCTAssertEqual(full.scanDuration, 3.25)
        var legacy = ScanSummary(date: full.date, used: 100, free: 0, owners: [:], names: [:])
        XCTAssertFalse(legacy.hasValidDisk)
        legacy.free = 1
        XCTAssertTrue(legacy.hasValidDisk)
        var invalid = ScanSummary(scan([], free: nil))
        invalid.free = 1
        XCTAssertFalse(invalid.hasValidDisk)
        for (used, free) in [(Int64.max, Int64(1)), (-1, 1), (1, -1), (0, 0)] {
            var impossible = full
            impossible.used = used
            impossible.free = free
            XCTAssertFalse(impossible.hasValidDisk)
        }
        var snapshot = scan([])
        snapshot.scanDuration = .infinity
        XCTAssertNil(ScanSummary(snapshot).scanDuration)
    }

    func testPriorReleasePairStillSupportsCacheAdviceWithoutPromotingTotals() throws {
        let example = Demo.cacheExample(.growth)
        var snapshot = example.snapshot
        let disk = #"{"total":250000000000,"free":39000000000,"purgeable":0}"#
        snapshot.disk = try JSONDecoder().decode(DiskUsage.self, from: Data(disk.utf8))
        var vm = owner("docker:old", [Fact(.dockerBuildCache, onDisk: .bytes(10))])
        vm.hostSizeUnknown = true
        snapshot.owners += [vm, owner("git", [Fact(.gitRecent, onDisk: .atLeast(5))])]
        let json = """
        {"date":"2026-11-08T12:00:00Z","used":211000000000,"free":39000000000,"format":2,"events":[],
         "owners":{"go":4000000000,"git":5},"names":{"go":"Go","docker:old":"Private name","git":"Private name"},
         "unmeasured":["docker:old"]}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = try decoder.decode(ScanSummary.self, from: Data(json.utf8))
        let history = History(scans: [old], runs: example.history.runs)
        XCTAssertEqual(history.matchingScanIndex(for: snapshot), 0)
        XCTAssertNotNil(history.cacheChanges(for: snapshot).first?.advice)
        XCTAssertNil(old.size("go"))
        XCTAssertEqual(old.legacySize("go"), 4_000_000_000)
        snapshot.owners[2].items[0].onDisk = .atLeast(6)
        XCTAssertTrue(history.cacheChanges(for: snapshot).isEmpty)
        snapshot.owners[2].items[0].onDisk = .atLeast(5)
        snapshot.disk = example.snapshot.disk
        XCTAssertNil(history.matchingScanIndex(for: snapshot), "a new detail cannot borrow an older summary")
    }

    func testSignedItemKeepsAllPriorReleaseFieldsOnDisk() throws {
        // Synthetic R4 encoder output with every optional Item field present.
        let json = """
        {"action":{"clearFolder":{"_0":{"arguments":["clean","-cache"],"tool":"go"},"_2":"mac","root":"~/fixture"}},
         "appBundleID":"org.sample","basis":"Basis","explanation":"Reason","id":"go/goBuildCache","kind":"goBuildCache",
         "name":"Synthetic","onDisk":{"bytes":{"_0":-1}},"path":"~/fixture","reclaimable":{"bytes":{"_0":3}},
         "reclaimableIsUpperBound":true,"resolvedPath":"~/resolved","scopeGuard":{"folder":{"_0":{"device":3,"inode":7,"modified":4.5}}},
         "sharedBytes":3,"targetUnit":"entry","targets":[{"bytes":3,"fingerprint":"sample","id":"~/fixture/a",
         "identity":{"device":3,"inode":7,"modified":4.5}}],"targetsComplete":true,"tier":"safe"}
        """
        let original = Data(json.utf8)
        let item = try JSONDecoder().decode(Item.self, from: original)
        XCTAssertEqual(item.onDisk, .notMeasured)
        let saved = try JSONEncoder().encode(item)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: saved) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: original) as? NSDictionary)
    }

    func testPriorReleaseSignedAndMissingDetailsMatchOnlyTheirOwnSummaries() throws {
        // R4 writer, same second and Go runs. System was 15, Preboot was −1, unreadable or zero.
        let json = """
        [{"date":"2026-11-08T12:00:00Z","used":211000000000,"free":39000000000,"events":[],"format":2,
          "names":{"go":"Go","macos":"macOS"},"owners":{"go":4000000000,"macos":14}},
         {"date":"2026-11-08T12:00:00Z","used":211000000000,"free":39000000000,"events":[],"format":2,
          "names":{"go":"Go","macos":"macOS"},"owners":{"go":4000000000,"macos":15},"unmeasured":["macos"]},
         {"date":"2026-11-08T12:00:00Z","used":211000000000,"free":39000000000,"events":[],"format":2,
          "names":{"go":"Go","macos":"macOS"},"owners":{"go":4000000000,"macos":15}}]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let summaries = try decoder.decode([ScanSummary].self, from: Data(json.utf8))
        let example = Demo.cacheExample(.growth)
        var detail = example.snapshot
        let disk = #"{"total":250000000000,"free":39000000000,"dataVolumeUsed":140000000000,"purgeable":0}"#
        detail.disk = try decoder.decode(DiskUsage.self, from: Data(disk.utf8))
        detail.owners.append(Owner(id: "macos", name: "macOS", kind: .system, location: "System", isOwnVolume: true, items: [
            Rules.item(Fact(.macOSVolume, key: "System volume", onDisk: .bytes(15))),
            Rules.item(Fact(.macOSVolume, key: "Preboot", onDisk: .bytes(-1)))
        ]))
        for (reading, match) in [(Measure.bytes(-1), 0), (.atLeast(-1), 0), (.notMeasured, 1), (.bytes(0), 2)] {
            detail.owners[1].items[1].onDisk = reading
            let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(detail))
            for (i, summary) in summaries.enumerated() {
                let history = History(scans: [summary], runs: example.history.runs)
                XCTAssertEqual(history.matchingScanIndex(for: saved), i == match ? 0 : nil)
                XCTAssertEqual(history.cacheChanges(for: saved).first?.advice != nil, i == match)
            }
            XCTAssertEqual(ScanSummary(saved).size("macos"), reading == .bytes(0) ? 15 : nil)
        }
    }

    func testPriorReleaseChecksSignedSumsAndMissingContributions() throws {
        let disk = #"{"total":100,"free":20,"purgeable":0}"#
        var detail = scan([])
        detail.disk = try JSONDecoder().decode(DiskUsage.self, from: Data(disk.utf8))
        func matches(_ facts: [Fact], _ total: Int64, gap: Bool = false) -> Bool {
            detail.owners = [owner("nix", facts)]
            var old = ScanSummary(date: detail.date, used: 80, free: 20, owners: ["nix": total], names: ["nix": "Private name"])
            if gap { old.unmeasured = ["nix"] }
            return History(scans: [old]).matchingScanIndex(for: detail) != nil
        }
        let generations = Fact(.nixOldGenerations, onDisk: .notMeasured)
        let live = Fact(.nixLive, onDisk: .bytes(.min))
        XCTAssertTrue(matches([generations], 0, gap: true))
        XCTAssertTrue(matches([live, generations], .min))
        XCTAssertFalse(matches([live, generations], 0, gap: true))
        XCTAssertFalse(matches([live, Fact(.nixDeadPaths, onDisk: .bytes(-1))], .max))
        XCTAssertFalse(matches([Fact(.nixLive, onDisk: .bytes(.max)), Fact(.nixDeadPaths, onDisk: .bytes(1))], .min))
    }

    func testOnlyUniqueLatestMatchingDetailsCanSupplyAnEndpoint() {
        let (snapshot, history) = Demo.cacheExample(.growth)
        XCTAssertEqual(history.matchingScanIndex(for: snapshot), 2)
        var other = snapshot
        other.owners[0].items[0].onDisk = .bytes(400_000_000)
        other.owners[0].items[1].onDisk = .bytes(3_600_000_000)
        XCTAssertEqual(ScanSummary(other).owners, ScanSummary(snapshot).owners)
        XCTAssertNil(history.matchingScanIndex(for: other))
        XCTAssertTrue(history.cacheChanges(for: other).isEmpty)
        for seconds in [0.0, 0.65, 2.0] {
            var later = ScanSummary(snapshot)
            later.date.addTimeInterval(seconds)
            var reordered = history
            reordered.scans.insert(later, at: 0)
            XCTAssertNil(reordered.matchingScanIndex(for: snapshot))
        }
    }

    func testFiveHundredScansOfOneHundredTwentyRecordsRoundTrip() throws {
        let groups: [(String, [ItemKind])] = [
            ("go", [.goModuleCache, .goBuildCache]), ("node", [.npmCache, .pnpmStore, .voltaToolchains]),
            ("python", [.uvCache, .pipCache, .poetryCache, .pyenvVersions]), ("rust", [.cargoRegistry, .rustupToolchains]),
            ("xcode", [.xcodeDerivedData])
        ]
        let sample = ScanSummary(scan(groups.map { id, kinds in
            owner(id, kinds.map { Fact($0, onDisk: .bytes(1_234_567_890), targets: [Target("private-target")]) })
        }))
        // Exercise storage well beyond today's fixed catalog without admitting new production IDs.
        var row = sample
        row.used = 200_000_000_000
        row.free = 50_000_000_000
        for i in 1..<10 {
            for (id, name) in sample.names {
                let copy = id + String(i)
                row.names[copy] = name
                row.owners[copy] = sample.owners[id]
                for key in try XCTUnwrap(sample.memberIDs(id)) {
                    row.items?[copy + key.dropFirst(id.count)] = sample.items?[key]
                }
            }
        }
        XCTAssertEqual(row.items?.count, 120)
        let history = History(scans: (0..<500).map { day in
            var entry = row
            entry.date.addTimeInterval(Double(day) * 86_400)
            return entry
        })
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let start = ContinuousClock.now
        let data = try encoder.encode(history)
        try data.write(to: url, options: .atomic)
        let saved = ContinuousClock.now
        let restored = try decoder.decode(History.self, from: Data(contentsOf: url))
        print("500 × 120 records, \(data.count) bytes, encode and save \(saved - start), read and decode \(ContinuousClock.now - saved)")
        XCTAssertEqual(restored, history)
        XCTAssertNil(data.range(of: Data("private-target".utf8)))
    }
}
