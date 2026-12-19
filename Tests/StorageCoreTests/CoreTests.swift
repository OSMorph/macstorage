import XCTest
@testable import StorageCore

final class RulesTests: XCTestCase {
    func testReviewItemsNeverRunCommandsOrClaimSavings() {
        for kind in ItemKind.allCases {
            let item = Rules.item(Fact(kind, onDisk: .bytes(1_000)))
            guard item.tier == .review else { continue }
            XCTAssertFalse(item.action.isAutomatic, "\(kind) is Review but automatic")
            XCTAssertEqual(item.reclaimable, .unknown, "\(kind) is Review but claims savings")
            if case .runOnTargets = item.action { XCTFail("\(kind) runs a command") }
        }
    }

    func testIrreversibleDockerDeletesAreHandedToTheUser() {
        for kind in [ItemKind.dockerUnusedVolumes, .dockerStoppedContainers, .podmanUnusedVolumes, .podmanStoppedContainers] {
            let item = Rules.item(Fact(kind, onDisk: .bytes(1), targets: [Target("a"), Target("b")]))
            guard case .userRunsCommand(let cmd, _) = item.action else { return XCTFail("\(kind) not handed over") }
            XCTAssertTrue(cmd.hasSuffix(" a b"), "command lists every target: \(cmd)")
        }
    }

    func testPodmanCommandsNameTheirConnection() {
        let images = Rules.item(Fact(.podmanUnusedImages, onDisk: .bytes(2), reclaimable: .bytes(1), targets: [Target("app:1")], root: "dev"))
        guard case .runOnTargets(let command, .containerDisk) = images.action else { return XCTFail("\(images.action)") }
        XCTAssertEqual(command, Command("podman", ["--connection", "dev", "image", "rm", "--no-prune"]), "no unapproved parent images")
        XCTAssertTrue(images.reclaimableIsUpperBound, "images share layers")
        let docker = Rules.item(Fact(.dockerUnusedImages, onDisk: .bytes(2), reclaimable: .bytes(1), targets: [Target("app:1")], root: "c"))
        guard case .runOnTargets(let dockerCommand, _) = docker.action else { return XCTFail("\(docker.action)") }
        XCTAssertEqual(dockerCommand.arguments.suffix(3), ["image", "rm", "--no-prune"])
        let volumes = Rules.item(Fact(.podmanUnusedVolumes, onDisk: .bytes(1), targets: [Target("v")], root: "dev"))
        guard case .userRunsCommand(let cmd, false) = volumes.action else { return XCTFail("\(volumes.action)") }
        XCTAssertEqual(cmd, "podman --connection dev volume rm v")
    }

    func testPnpmIsNotRunBecauseItsScopeIsUnknownInAdvance() {
        let item = Rules.item(Fact(.pnpmStore, onDisk: .bytes(2), reclaimable: .bytes(1)))
        XCTAssertFalse(item.isAutomaticCleanup)
        XCTAssertTrue(item.reclaimableIsUpperBound)
    }

    func testEveryAutomaticActionHasADestination() {
        for kind in ItemKind.allCases {
            let item = Rules.item(Fact(kind, onDisk: .bytes(1)))
            if item.action.isAutomatic { XCTAssertNotNil(item.action.destination, "\(kind)") }
        }
    }
}

final class NixPolicyTests: XCTestCase {
    let local = Command("nix-store", ["--store", "auto", "--delete"])
    let legacy = Action.runOnTargets(Command("nix-store", ["--delete"]), .mac)

    func testPreviewBindsTheLocalStoreAndExactApprovedPaths() throws {
        let scan = Demo.exampleSnapshot()
        let item = try XCTUnwrap(scan.owner("nix")?.items.first { $0.kind == .nixDeadPaths })
        let plan = CleanupPlan(snapshot: scan, selected: [item.id], picks: [:], previewTime: scan.date)
        let step = try XCTUnwrap(plan.steps.first)
        guard case .runOnTargets(let command, .mac) = step.item.action else { return XCTFail("Expected a Mac tool") }
        XCTAssertTrue(step.item.action.isLocalNixDelete)
        XCTAssertEqual(command, local)
        XCTAssertEqual(step.approvedTargets, item.targets)
        XCTAssertEqual(command.display(targets: step.approvedTargets.count, unit: item.targetUnit),
                       "nix-store --store auto --delete <3 store paths: the list below>")
    }

    func testSavedScansRetireOnlyIncompatibleNixActions() throws {
        let incompatible: [Action] = [
            legacy, .runOnTargets(Command("nix-store", ["--store", "other", "--delete"]), .mac),
            .runOnTargets(Command("nix-store", local.arguments + ["--ignore-liveness"]), .mac),
            .runOnTargets(Command("other", local.arguments), .mac),
            .runOnTargets(local, .containerDisk), .runAfterRecheck(local, .mac), .pickToTrash
        ]
        let items = incompatible.enumerated().map { i, action in
            var item = Rules.item(Fact(.nixDeadPaths, key: "\(i)", onDisk: .atLeast(17), targets: [Target("/nix/store/old-\(i)")]))
            item.action = action
            return item
        }
        let old = Owner(id: "older", name: "Nix", kind: .developerTools, location: "/nix", items: items)
        var scan = Demo.exampleSnapshot()
        let baseline = Accounting(scan)
        let selected: Set<String> = ["nix/nixDeadPaths", "go/goBuildCache"]
        let expected = CleanupPlan(snapshot: scan, selected: selected, picks: [:], previewTime: scan.date)
        scan.owners.append(old)
        let picks = Dictionary(uniqueKeysWithValues: old.items.map { ($0.id, $0.targets) })
        for format: Int? in [nil, 1, 2] {
            scan.format = format
            let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(scan))
            XCTAssertEqual(saved.format, format)
            let restored = saved.migrated()
            XCTAssertEqual(restored.format, format ?? 1)
            XCTAssertEqual(restored.migrated(), restored)
            XCTAssertEqual(restored.disk.dataVolumeUsed, format == nil ? nil : scan.disk.dataVolumeUsed)
            let retired = try XCTUnwrap(restored.owner(old.id))
            XCTAssertEqual(retired.onDiskMeasure, old.onDiskMeasure)
            for (before, after) in zip(old.items, retired.items) {
                XCTAssertFalse(before.action.isLocalNixDelete)
                XCTAssertEqual(after.action, .none)
                XCTAssertEqual(after.tier, .leaveAlone)
                XCTAssertEqual(after.explanation, "Scan again to review local Nix paths.")
                XCTAssertEqual(after.onDisk, before.onDisk)
                XCTAssertEqual(after.reclaimable, before.reclaimable)
                XCTAssertEqual(after.targets, before.targets)
            }
            XCTAssertEqual(CleanupPlan(snapshot: restored, selected: selected.union(picks.keys), picks: picks, previewTime: scan.date), expected)
            let accounting = Accounting(restored)
            XCTAssertEqual(accounting.reclaimable(tier: .safe), baseline.reclaimable(tier: .safe))
            XCTAssertEqual(accounting.userRunItems(tier: .safe), baseline.userRunItems(tier: .safe))
            XCTAssertEqual(accounting.userRunItems(tier: .probablySafe).count, baseline.userRunItems(tier: .probablySafe).count)
        }
    }

    func testHistoricRunKeepsTheOriginalNixCommand() throws {
        var run = Demo.exampleRun(.example)
        let i = try XCTUnwrap(run.steps.firstIndex { $0.step.item.kind == .nixDeadPaths })
        let command = "nix-store --delete " + run.steps[i].step.approvedTargets.map(\.id).joined(separator: " ")
        run.steps[i].step.item.action = legacy
        run.steps[i].executed = [command]
        let saved = try JSONDecoder().decode(RunRecord.self, from: JSONEncoder().encode(run))
        XCTAssertEqual(saved, run)
        XCTAssertTrue(Receipt.text(saved).contains("Commands run:\n    \(command)\n"))
    }
}

final class CompletenessTests: XCTestCase {
    func testAnIncompleteListHandsFolderClearingToTheUser() {
        var f = Fact(.goModuleCache, onDisk: .atLeast(10), targets: [Target("a")], root: "/r")
        f.targetsComplete = false
        let item = Rules.item(f)
        XCTAssertFalse(item.isAutomaticCleanup)
        XCTAssertFalse(item.targetsComplete)
        XCTAssertEqual(item.onDisk.bytes, 10)
        XCTAssertFalse(item.onDisk.isExact)
    }
}

final class CommandTests: XCTestCase {
    func testDisplayShowsTheTargetCountAndPreviewTime() {
        let c = Command("docker", ["builder", "prune", "--filter", "until=\(Command.previewTimeToken)"])
        XCTAssertEqual(c.display(targets: 737, unit: "cache record"), "docker builder prune --filter until=<time of this preview> <737 cache records: the list below>")
        XCTAssertEqual(Command("nix-store", ["--delete"]).display(targets: 1, unit: "store path"), "nix-store --delete <1 store path: the list below>")
    }

    func testResolvedArgumentsFillInThePreviewTime() {
        let c = Command("docker", ["--filter", "until=\(Command.previewTimeToken)"])
        let args = c.resolvedArguments(previewTime: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(args, ["--filter", "until=1970-01-01T00:00:00Z"])
    }
}

final class AccountingTests: XCTestCase {
    let snapshot = Demo.snapshot()

    func testTotalsAreSplitByDestination() {
        let safe = Accounting(snapshot).reclaimable(tier: .safe)
        XCTAssertGreaterThan(safe[.mac], 0)
        XCTAssertGreaterThan(safe[.trash], 0)
        XCTAssertEqual(safe[.containerDisk], Demo.gb(21.5))
    }

    func testUserRunItemsAreNotCounted() {
        let acc = Accounting(snapshot)
        XCTAssertTrue(acc.userRunItems(tier: .safe).contains { $0.id == "node/pnpmStore" })
        let safe = acc.reclaimable(tier: .safe)
        XCTAssertFalse(safe.includesUpperBound, "pnpm's upper bound must not leak into the app's totals")
    }

    func testCleanedItemsLeaveTheTotals() {
        let before = Accounting(snapshot).reclaimable(tier: .safe)[.mac]
        let after = Accounting(snapshot, cleaned: ["go/goModuleCache"]).reclaimable(tier: .safe)[.mac]
        XCTAssertEqual(before - after, Demo.gb(10.5))
        XCTAssertEqual(Accounting(snapshot, cleaned: ["go/goModuleCache", "go/goBuildCache"]).reclaimableLabel(owner: snapshot.owner("go")!), .cleaned)
    }

    func testReclaimableLabels() {
        let acc = Accounting(snapshot)
        XCTAssertEqual(acc.reclaimableLabel(owner: snapshot.owner("downloads")!), .unknown)
        XCTAssertEqual(acc.reclaimableLabel(owner: snapshot.owner("macos")!), .none)
        guard case .bytes(let r) = acc.reclaimableLabel(owner: snapshot.owner("docker")!), r[.containerDisk] > 0, r[.mac] == 0 else {
            return XCTFail("Docker's savings are inside its disk and never added to the Mac's")
        }
    }

    func testContainerEngineCountsItsVMDiskNotItsContents() {
        XCTAssertEqual(snapshot.owner("docker")?.onDisk, Demo.gb(50.1))
    }

    func testItemIDsAreUniqueAcrossOwners() {
        let a = Owner(id: "docker-a", name: "A", kind: .developerTools, location: "", items: [Rules.item(Fact(.dockerBuildCache, onDisk: .bytes(1)))])
        let b = Owner(id: "docker-b", name: "B", kind: .developerTools, location: "", items: [Rules.item(Fact(.dockerBuildCache, onDisk: .bytes(1)))])
        XCTAssertNotEqual(a.items[0].id, b.items[0].id)
        let ids = Demo.snapshot().owners.flatMap(\.items).map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func testDuplicateOwnerIDsDontCrashHistory() {
        var s = snapshot
        s.owners.append(s.owners[0])
        let summary = ScanSummary(s)
        XCTAssertTrue(summary.ownerIDs.contains(s.owners[0].id))
        XCTAssertNil(summary.size(s.owners[0].id))
    }

    func testDiskSegmentsAddUpToTheDisk() {
        let s = Demo.snapshot()
        let segments = Accounting(s).diskSegments
        XCTAssertEqual(segments.map(\.bytes).reduce(0, +), s.disk.total)
        XCTAssertGreaterThan(segments.first { $0.id == "other" }!.bytes, 0, "space outside the Data volume is shown, not dropped")
    }

    func testAnEngineWhoseVMDiskWasntFoundIsntCountedOnTheMac() {
        var s = Demo.snapshot()
        let before = s.unattributed
        let i = s.owners.firstIndex { $0.id == "docker" }!
        let docker = s.owners[i]
        s.owners[i] = Owner(id: "docker", name: docker.name, kind: docker.kind, location: "", hostSizeUnknown: true, items: docker.items)
        XCTAssertEqual(s.owners[i].hostOnDisk, 0)
        XCTAssertEqual(s.owners[i].onDiskMeasure, .unknown)
        XCTAssertGreaterThan(s.unattributed!, before!, "its space is unattributed, not guessed from what's inside the VM")
        XCTAssertEqual(Accounting(s).diskSegments.map(\.bytes).reduce(0, +), s.disk.total)
    }

    /// A scan saved by 0.1.0 (no format): every macOS volume, the Nix volume and the Data
    /// volume were read as the APFS container's used space.
    static func legacyScan() throws -> Snapshot {
        var s = Demo.snapshot()
        let used = s.disk.used
        let macos = s.owners.firstIndex { $0.id == "macos" }!
        s.owners[macos].items = (0..<4).map { var item = s.owners[macos].items[0]; item.id += "\($0)"; item.onDisk = .bytes(used); return item }
        let nix = s.owners.firstIndex { $0.id == "nix" }!
        let live = s.owners[nix].items.firstIndex { $0.kind == .nixLive }!
        s.owners[nix].items[live].onDisk = .bytes(used - Demo.gb(16.7))
        s.disk.dataVolumeUsed = used
        // Saved without the format key, as 0.1.0 wrote it.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as! [String: Any]
        json["format"] = nil
        return try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testAScanSavedBy010ForgetsItsVolumeSizes() throws {
        let legacy = try Self.legacyScan()
        XCTAssertNil(legacy.format)
        let s = legacy.migrated()
        XCTAssertEqual(s.format, Snapshot.migratedFormat)
        XCTAssertEqual(s.coverage.first { $0.area == "Nix" }?.status, .failed, "Nix's own entry doesn't say Measured")
        XCTAssertEqual(s.owner("macos")?.onDiskMeasure, .notMeasured, "not 2.7 TB")
        XCTAssertEqual(s.owner("nix")?.items.first { $0.kind == .nixLive }?.onDisk, .notMeasured)
        XCTAssertEqual(s.owner("nix")?.onDiskMeasure, .atLeast(Demo.gb(16.7)), "the dead paths Nix sized itself stand")
        XCTAssertEqual(s.owner("go")?.onDisk, legacy.owner("go")?.onDisk, "other sizes stand")
        XCTAssertNil(s.disk.dataVolumeUsed)
        XCTAssertEqual(s.coverage.first { $0.area == "Volumes" }?.status, .notMeasured)
        // Everything no owner accounts for is one "Not attributed yet" segment.
        let acc = Accounting(s)
        XCTAssertNil(acc.diskSegments.first { $0.id == "other" })
        XCTAssertEqual(acc.unattributedOnDisk, s.disk.used - acc.onDiskByKind.values.reduce(0, +))
        XCTAssertEqual(acc.diskSegments.map(\.bytes).reduce(0, +), s.disk.total)
        XCTAssertLessThanOrEqual(acc.onDiskByKind.values.reduce(0, +), s.disk.used)
        let demo = Demo.snapshot()
        XCTAssertEqual(demo.migrated(), demo, "a current scan is left as it is")
    }

    func testAMissingVolumeMakesTheTotalALowerBound() {
        var s = Demo.snapshot()
        let i = s.owners.firstIndex { $0.id == "macos" }!
        var preboot = s.owners[i].items[0]
        preboot.id += "-preboot"
        preboot.onDisk = .notMeasured
        s.owners[i].items.append(preboot)
        XCTAssertTrue(s.owners[i].isMissingParts)
        XCTAssertEqual(s.owners[i].onDiskMeasure, .atLeast(Demo.gb(50.5)))
        XCTAssertNil(ScanSummary(s).size("macos"), "an incomplete total isn't compared in History")
        XCTAssertFalse(s.owner("nix")!.isMissingParts, "Nix's old generations are counted in its live store")
        XCTAssertNil(ScanSummary(s).size("nix"), "a NAR estimate and the derived remainder do not prove an exact allocation")
    }

    func testAnOwnerWithNothingMeasuredShowsNotMeasured() {
        var s = Demo.snapshot()
        let i = s.owners.firstIndex { $0.id == "macos" }!
        s.owners[i].items[0].onDisk = .notMeasured
        XCTAssertEqual(s.owners[i].onDiskMeasure, .notMeasured)
        XCTAssertEqual(s.owners.first { $0.id == "nix" }?.onDiskMeasure, .bytes(Demo.gb(16.7) + Demo.gb(98)), "an unmeasured item already counted in another")
        XCTAssertEqual(Accounting(s).diskSegments.map(\.bytes).reduce(0, +), s.disk.total)
    }

    func testOnHostLeavesOutDockersDisk() {
        var r = Reclaimable()
        r.byDestination = [.mac: 1, .trash: 2, .containerDisk: 4]
        XCTAssertEqual(r.onHost, 3)
    }

    func testUnattributedExcludesOwnVolumes() {
        let onData = snapshot.owners.filter { !$0.isOwnVolume }.map(\.onDisk).reduce(0, +)
        XCTAssertEqual(snapshot.unattributed, snapshot.disk.dataVolumeUsed! - onData)
    }
}

final class NixAccountingTests: XCTestCase {
    private let path = Target("/nix/store/0123456789abcdfghijklmnpqrsvwxyz-sample")
    private let go = Owner(id: "go", name: "Go", kind: .developerTools, location: "~", items: [
        Rules.item(Fact(.goBuildCache, onDisk: .bytes(1), targets: [Target("~/one")], root: "~/one"))
    ])

    private func snapshot(_ dead: Measure, ownVolume: Bool = true) -> Snapshot {
        let nix = Owner(id: "nix", name: "Nix", kind: .developerTools, location: "/nix", isOwnVolume: ownVolume, items: [
            Rules.item(Fact(.nixDeadPaths, onDisk: dead, targets: [path], counts: ["paths": 1])),
            Rules.item(Fact(.nixLive, onDisk: ownVolume && dead.isExact ? .bytes(0) : .notMeasured))
        ])
        return Snapshot(date: Demo.scanDate, scanDuration: 1, disk: .init(total: 100_000, free: 25_000, purgeable: 0, dataVolumeUsed: 60_000),
                        owners: [nix], coverage: [])
    }

    private func preview(_ s: Snapshot) -> CleanupPlan {
        CleanupPlan(snapshot: s, selected: ["nix/nixDeadPaths", "go/goBuildCache"], picks: [:], previewTime: s.date)
    }

    func testMaximumAloneAndWithOneGoByteInEitherOrder() throws {
        let maximum = ByteFormat.string(.max)
        for (size, addGo, overflow) in [(Int64.max, false, false), (.max - 1, true, false), (.max, true, true)] {
            var s = snapshot(.bytes(size))
            if addGo { s.owners.append(go) }
            for _ in 0..<s.owners.count {
                let a = Accounting(s), plan = preview(s)
                let safe = a.reclaimable(tier: .safe)
                let expected = (overflow ? "≥ " : "") + maximum
                XCTAssertEqual(safe[.mac], .max)
                XCTAssertEqual(safe.text(.mac), expected)
                XCTAssertEqual(a.attributedOnDisk, overflow ? nil : .max)
                XCTAssertEqual(a.attributedText, expected)
                XCTAssertEqual(a.onDiskByKind[.developerTools], overflow ? nil : .max)
                XCTAssertEqual(a.diskSegments.first { $0.kind == .developerTools }?.bytesText, expected)
                XCTAssertEqual(s.unattributed, addGo ? 59_999 : 60_000)
                XCTAssertEqual(plan.steps.map(\.id), s.owners.map { $0.items[0].id })
                XCTAssertEqual(plan.steps.first { $0.item.kind == .nixDeadPaths }?.approvedTargets, [path])
                XCTAssertEqual(plan.expectedText(.mac), expected)
                let run = RunRecord(started: s.date, finished: s.date, steps: plan.steps.map { .init(step: $0, outcome: .done(measured: $0.expectedBytes)) })
                let saved = try JSONDecoder().decode(RunRecord.self, from: JSONEncoder().encode(run))
                XCTAssertEqual(saved, run)
                XCTAssertEqual(saved.summary.columns.first?.amount, overflow ? "Total reduction too large to display" : maximum + " reduction")
                XCTAssertTrue(Receipt.text(saved).contains("Predicted \(expected) for steps that ran"))
                XCTAssertTrue(Receipt.text(saved).contains("Measured across the whole /nix volume"))
                s.owners.reverse()
            }
        }
    }

    func testSharedVolumeAndHostDestinationsStaySeparate() throws {
        var s = snapshot(.bytes(.max), ownVolume: false)
        s.owners.append(go)
        XCTAssertEqual(s.unattributed, 0)
        s.disk.dataVolumeUsed = nil
        XCTAssertNil(s.unattributed)
        XCTAssertEqual(Accounting(s).unattributedOnDisk, 0)
        XCTAssertFalse(Accounting(s).diskSegments.contains { $0.id == "other" })

        s.owners[1] = try XCTUnwrap(Demo.exampleSnapshot().owner("chat"))
        let a = Accounting(s), safe = a.reclaimable(tier: .safe)
        XCTAssertNil(safe.onHost)
        XCTAssertEqual(safe.text(.mac), ByteFormat.string(.max))
        XCTAssertEqual(safe.text(.trash), "3.5 GB")
        XCTAssertNil(a.attributedOnDisk)
        XCTAssertEqual(a.diskSegments.first { $0.kind == .developerTools }?.bytesText, "≥ " + ByteFormat.string(.max), "the live store on a shared volume wasn't measured")
        XCTAssertEqual(a.diskSegments.first { $0.kind == .apps }?.bytesText, "3.5 GB")
    }

    func testUnsizedPathsKeepTheirLowerBoundAlongsideOtherDestinations() throws {
        var s = snapshot(.bytes(0))
        XCTAssertEqual(Accounting(s).reclaimableLabel(owner: s.owners[0]), ReclaimableLabel.none)
        XCTAssertEqual(Accounting(s).unmeasuredCount(tier: .safe), 0)
        XCTAssertEqual(preview(s).expectedText(.mac), "0 bytes")

        s = snapshot(.atLeast(0))
        let a = Accounting(s), safe = a.reclaimable(tier: .safe)
        XCTAssertEqual(a.reclaimableLabel(owner: s.owners[0]), .bytes(safe))
        XCTAssertEqual(safe.visibleDestinations, [.mac])
        XCTAssertEqual(safe.text(.mac), "≥ 0 bytes")
        XCTAssertEqual(a.attributedText, "≥ 0 bytes")
        XCTAssertEqual(a.diskSegments.first { $0.kind == .developerTools }?.bytesText, "≥ 0 bytes")
        XCTAssertEqual(a.unmeasuredCount(tier: .safe), 1)
        XCTAssertEqual(preview(s).steps.map(\.approvedTargets), [[path]])
        XCTAssertEqual(preview(s).expectedText(.mac), "≥ 0 bytes")
        let cleaned = Accounting(s, cleaned: ["nix/nixDeadPaths"])
        XCTAssertEqual(cleaned.reclaimableLabel(owner: s.owners[0]), .cleaned)
        XCTAssertTrue(cleaned.reclaimable(tier: .safe).visibleDestinations.isEmpty)
        XCTAssertEqual(cleaned.unmeasuredCount(tier: .safe), 0)

        s.owners.append(try XCTUnwrap(Demo.exampleSnapshot().owner("chat")))
        let mixed = Accounting(s).reclaimable(tier: .safe)
        XCTAssertEqual(mixed.visibleDestinations, [.mac, .trash])
        XCTAssertEqual(mixed.text(.mac), "≥ 0 bytes")
        XCTAssertEqual(mixed.text(.trash), "3.5 GB")
        s.owners.append(go)
        XCTAssertEqual(Accounting(s).reclaimable(tier: .safe).text(.mac), "≥ " + ByteFormat.string(1))
        XCTAssertEqual(preview(s).expectedText(.mac), "≥ " + ByteFormat.string(1))
    }
}

final class CleanupPlanTests: XCTestCase {
    let snapshot = Demo.snapshot()

    func testOnlySelectedAutomaticItemsAndPickedFilesBecomeSteps() {
        let picks = ["downloads/downloads": [Target("~/Downloads/Docker.dmg", bytes: 600_000_000)]]
        let plan = CleanupPlan(snapshot: snapshot, selected: ["go/goBuildCache", "docker/dockerUnusedVolumes", "node/pnpmStore"], picks: picks)
        XCTAssertEqual(plan.steps.map(\.id), ["go/goBuildCache", "downloads/downloads"], "volumes and pnpm are never automatic")
        XCTAssertEqual(plan.pickedSteps.count, 1)
        XCTAssertEqual(plan.expectedText(.trash), "600 MB")
    }

    func testPicksOutsideTheItemAreIgnored() {
        let plan = CleanupPlan(snapshot: snapshot, selected: [], picks: ["downloads/downloads": [Target("/etc/passwd")]])
        XCTAssertTrue(plan.steps.isEmpty)
    }

    func testStepsAreOrderedByTierAndSkipCleanedItems() {
        let plan = CleanupPlan(snapshot: snapshot, selected: ["docker/dockerUnusedImages", "nix/nixDeadPaths", "go/goModuleCache"], picks: [:], cleaned: ["go/goModuleCache"])
        XCTAssertEqual(plan.steps.map(\.item.tier), [.safe, .probablySafe])
        XCTAssertFalse(plan.steps.contains { $0.id == "go/goModuleCache" })
    }
}

final class RunRecordTests: XCTestCase {
    func makeRun() -> RunRecord {
        let s = Demo.snapshot()
        let plan = CleanupPlan(snapshot: s, selected: ["go/goBuildCache", "docker/dockerBuildCache"],
                               picks: ["downloads/downloads": [Target("~/Downloads/Docker.dmg")]])
        let steps = plan.steps.map { step -> RunRecord.StepResult in
            switch step.id {
            case "go/goBuildCache": .init(step: step, outcome: .done(measured: 2_900_000_000), executed: ["go clean -cache"])
            case "docker/dockerBuildCache": .init(step: step, outcome: .skipped(reason: "The list changed since the preview."))
            default: .init(step: step, outcome: .notRun(reason: "Cleanup was stopped before this step."))
            }
        }
        return RunRecord(started: Demo.scanDate, finished: Demo.scanDate, steps: steps)
    }

    func index(_ run: RunRecord, _ id: String) -> Int { run.steps.firstIndex { $0.step.id == id }! }

    func column(_ run: RunRecord, _ d: Destination) -> RunSummary.Column? { run.summary.columns.first { $0.destination == d } }

    func testReductionsAreMeasuredAndSkipsCountNothing() {
        let run = makeRun()
        XCTAssertEqual(run.doneCount, 1)
        XCTAssertEqual(column(run, .mac)?.amount, "2.9 GB reduction", "the re-measured figure, not the 3.0 GB prediction")
        XCTAssertEqual(column(run, .trash)?.amount, "No steps ran", "the Downloads step didn't run")
        XCTAssertTrue(run.trashed.isEmpty)
    }

    func testUnmeasuredStepsAreReportedAsPredictions() {
        var run = makeRun()
        run.steps[index(run, "go/goBuildCache")].outcome = .done(measured: nil)
        XCTAssertEqual(column(run, .mac)?.amount, "Not re-measured")
        XCTAssertEqual(column(run, .mac)?.details, ["Predicted 3.0 GB for steps that ran"])
        XCTAssertTrue(Receipt.text(run).contains("DONE · Go · Build cache · Not re-measured · predicted 3.0 GB\n"))
    }

    func testReceiptLeadsWithOutcomeAndSeparatesPlannedFromExecuted() {
        let text = Receipt.text(makeRun())
        XCTAssertTrue(text.contains("DONE · Go · Build cache · 2.9 GB measured reduction · predicted 3.0 GB\n"))
        XCTAssertTrue(text.contains("SKIPPED · Docker Desktop · Build cache · Nothing removed\n  The list changed since the preview.\n"))
        XCTAssertTrue(text.contains("NOT RUN · Downloads · Downloads folder · Not started\n  Cleanup was stopped before this step.\n"))
        XCTAssertTrue(text.contains("Planned, not executed:\n    ~/Downloads/Docker.dmg"))
        XCTAssertFalse(text.contains(Receipt.partialNote), "a full record")
    }

    func testPartialStepsKeepTheirProblemsAndStopTheRun() {
        XCTAssertTrue(StepOutcome.partial(measured: 1, problems: ["x"]).stopsRun)
        XCTAssertTrue(StepOutcome.failed(error: "x").stopsRun)
        XCTAssertFalse(StepOutcome.skipped(reason: "x").stopsRun)
        var run = makeRun()
        run.steps[index(run, "go/goBuildCache")].outcome = .partial(measured: 5, problems: ["batch 2 of 3: path is alive"])
        XCTAssertTrue(Receipt.text(run).contains("PARTLY DONE · Go · Build cache"))
        XCTAssertTrue(Receipt.text(run).contains("Problem: batch 2 of 3: path is alive"))
        XCTAssertTrue(Receipt.text(run).contains("Commands run:\n    go clean -cache"))
    }

    func testLeftAloneTargetsAreListedAndDontCountAsPlanned() {
        var run = makeRun()
        let i = index(run, "downloads/downloads")
        run.steps[i] = .init(step: run.steps[i].step, outcome: .skipped(reason: "Nothing on the approved list was still as you reviewed it."),
                             leftAlone: ["~/Downloads/Docker.dmg: replaced or changed since the scan."])
        let text = Receipt.text(run)
        XCTAssertTrue(text.contains("Left alone:\n    ~/Downloads/Docker.dmg: replaced or changed since the scan."))
        XCTAssertFalse(text.contains("Planned, not executed:\n    ~/Downloads/Docker.dmg"))
    }

    func testAFailedCommandIsListedAsRun() {
        var run = makeRun()
        let i = index(run, "go/goBuildCache")
        run.steps[i] = .init(step: run.steps[i].step, outcome: .failed(error: "boom"), executed: ["go clean -cache   [failed: boom]"])
        XCTAssertTrue(Receipt.text(run).contains("FAILED · Go · Build cache · Effect unknown · predicted 3.0 GB\n  Error: boom\n  Commands run:\n    go clean -cache   [failed: boom]"))
    }

    func testCleanupStateSeparatesDonePartialAndPicks() {
        var run = makeRun()
        let picked = index(run, "downloads/downloads")
        run.steps[picked] = .init(step: run.steps[picked].step, outcome: .done(measured: 1),
                                  trashed: [TrashEntry(original: "~/Downloads/Docker.dmg", landed: "/t/Docker.dmg", identity: nil, bytes: 1, picked: true)])
        var partial = run.steps[index(run, "go/goBuildCache")]
        partial.step.item.id = "go/other"
        partial.outcome = .partial(measured: 1, problems: ["x"])
        run.steps.append(partial)
        let state = CleanupState(runs: [run], after: run.started.addingTimeInterval(-1))
        XCTAssertEqual(state.cleaned.keys.sorted(), ["go/goBuildCache"])
        XCTAssertEqual(state.partlyCleaned.keys.sorted(), ["go/other"], "a partial step isn't marked cleaned")
        XCTAssertEqual(state.removedPicks["downloads/downloads"], ["~/Downloads/Docker.dmg"])
        XCTAssertEqual(state.skipped, ["docker/dockerBuildCache"], "a skipped step stays unticked until a new scan, across relaunches")
        var leftSome = run
        leftSome.steps[index(run, "go/goBuildCache")].leftAlone = ["~/x: replaced or changed since the scan."]
        XCTAssertEqual(CleanupState(runs: [leftSome], after: .distantPast).partlyCleaned["go/goBuildCache"], run.id,
                       "done with targets left alone isn't fully cleaned")
        XCTAssertTrue(CleanupState(runs: [run], after: run.started).cleaned.isEmpty, "runs before the snapshot don't count")
        XCTAssertEqual(run.progressText, "2 of 4 steps done, 1 partly done")
    }

    func testAStepWithItemsLeftAloneIsPartlyDoneEverywhere() {
        var run = makeRun()
        let i = index(run, "go/goBuildCache")
        run.steps[i].leftAlone = ["~/x: replaced or changed since the scan."]
        XCTAssertEqual(run.summaryText, "0 of 3 steps done, 1 partly done, 1 skipped, 1 not run.")
        XCTAssertEqual(run.steps[i].outcomeLabel, "Partly done (some left alone)")
        XCTAssertTrue(Receipt.text(run).contains("PARTLY DONE (SOME LEFT ALONE) · Go · Build cache"))
    }

    func testATrashStepSkippedForARunningAppStaysTicked() {
        var run = makeRun()
        let i = index(run, "downloads/downloads")
        run.steps[i].outcome = .skipped(reason: "Slack is running.")
        XCTAssertFalse(CleanupState(runs: [run], after: .distantPast).skipped.contains("downloads/downloads"))
        run.steps[i].leftAlone = ["~/Downloads/Docker.dmg: replaced or changed since the scan."]
        XCTAssertTrue(CleanupState(runs: [run], after: .distantPast).skipped.contains("downloads/downloads"),
                      "every target changed: it can't succeed before a new scan")
    }

    func testLowerBoundsKeepTheirSignEvenAtZero() {
        let s = Demo.snapshot()
        var step = CleanupPlan(snapshot: s, selected: ["go/goBuildCache"], picks: [:]).steps[0]
        step.item.reclaimable = .atLeast(0)
        step.expectedBytes = 0
        XCTAssertEqual(step.expectedText, "≥ 0 bytes")
        step.item.reclaimable = .atLeast(5_000_000_000)
        step.expectedBytes = 5_000_000_000
        XCTAssertEqual(step.expectedText, "≥ 5.0 GB")
    }

    func testSeriesBreakAtUnmeasuredScans() {
        let points = segmented([5, 6, nil, 9, nil, nil, 4, 2])
        XCTAssertEqual(points.map(\.index), [0, 1, 3, 6, 7])
        XCTAssertEqual(Set(points.map(\.segment)).count, 3, "no line across a gap")
        XCTAssertEqual(points.filter(\.isAlone).map(\.index), [3], "a lone measured scan is a point")
        XCTAssertTrue(segmented([nil, nil]).isEmpty)
    }

    func testPicksComeFirstAndOnlyDeletedEntriesLeaveTheRecord() {
        var run = makeRun()
        let mine = TrashEntry(original: "~/Downloads/a.iso", landed: "/t/a.iso", identity: nil, bytes: 7, picked: true)
        let cache = TrashEntry(original: "~/Library/Caches/x", landed: "/t/x", identity: nil, bytes: 5, picked: false)
        let i = index(run, "downloads/downloads")
        run.steps[i] = .init(step: run.steps[i].step, outcome: .done(measured: 12), trashed: [cache, mine])
        XCTAssertEqual(run.trashed.first, mine, "the user's own files come first")
        run.trashDeletions.append(.init(date: Demo.scanDate, deleted: [cache], refused: []))
        XCTAssertEqual(run.stillInTrash, [mine])
        XCTAssertTrue(Receipt.text(run).contains("Deleted later from the Trash · 5 bytes\n  "))
    }
}

final class HistoryTests: XCTestCase {
    let history = Demo.history()

    func testNotesOnlyAppearForTheirInterval() {
        var history = History(scans: Demo.cacheExample(.growth).history.scans)
        history.scans[2].events = [ScanEvent(ownerID: "go", text: "Build cache checked")]
        let recent = history.changes(from: 1, to: 2).first { $0.ownerID == "go" }
        XCTAssertEqual(recent?.notes, ["Build cache checked"])
        let early = history.changes(from: 0, to: 1).first { $0.ownerID == "go" }
        XCTAssertEqual(early?.notes, [])
    }

    func testAnUnmeasuredOwnerIsAGapNotAZero() {
        var scans = Demo.cacheExample(.growth).history.scans
        var incomplete = Demo.cacheExample(.unmeasured).snapshot
        incomplete.date = scans[1].date
        scans[1] = ScanSummary(incomplete)
        let h = History(scans: scans)
        XCTAssertTrue(h.changes(from: 0, to: 1).isEmpty)
        XCTAssertTrue(h.changes(from: 1, to: 2).isEmpty)
        XCTAssertEqual(h.changes(from: 0, to: 2).first?.series, [4_600_000_000, nil, 4_000_000_000])
    }

    func testVolumeSizesRecordedBy010AreGaps() {
        // Version 0.1.0 recorded the macOS and Nix volumes as the whole container.
        let day: TimeInterval = 86_400
        var old = ScanSummary(date: Date(timeIntervalSince1970: 0), used: 663, free: 332, owners: ["macos": 2_652, "nix": 663, "go": 10], names: [:])
        old.format = nil
        let new = ScanSummary(date: Date(timeIntervalSince1970: day), used: 665, free: 330, owners: ["macos": 30, "nix": 90, "go": 12], names: [:])
        XCTAssertNil(old.size("macos"))
        XCTAssertNil(old.size("nix"))
        XCTAssertNil(old.legacySize("macos"))
        XCTAssertNil(old.legacySize("nix"))
        XCTAssertEqual(old.legacySize("go"), 10)
        XCTAssertEqual(new.legacySize("macos"), 30)
        let changes = History(scans: [old, new]).changes(from: 0, to: 1)
        XCTAssertTrue(changes.isEmpty, "earlier totals have unknown precision")
    }

    func testA010SummaryDecodesWithoutAFormat() throws {
        let json = #"{"date": 0, "used": 663, "free": 332, "owners": {"macos": 2652, "go": 10}, "names": {}, "events": []}"#
        let old = try JSONDecoder().decode(ScanSummary.self, from: Data(json.utf8))
        XCTAssertNil(old.format)
        XCTAssertNil(old.size("macos"))
        XCTAssertNil(old.size("go"))
        XCTAssertEqual(old.legacySize("go"), 10)
        let new = try JSONDecoder().decode(ScanSummary.self, from: JSONEncoder().encode(ScanSummary(Demo.snapshot())))
        XCTAssertEqual(new.format, Snapshot.currentFormat)
    }

    func testAFolderEntrySavedBefore012Decodes() throws {
        let json = #"{"name": "Library", "bytes": 1000, "kind": "apps", "isPartial": false, "owners": [], "hasChildren": true}"#
        let entry = try JSONDecoder().decode(FolderEntry.self, from: Data(json.utf8))
        XCTAssertEqual(entry.name, "Library")
        XCTAssertNil(entry.isFolder, "not recorded then: the app checks on disk")
    }

    func testAnUnmeasuredDataVolumeSurvivesSaving() throws {
        var s = Demo.snapshot()
        s.disk.dataVolumeUsed = nil
        let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(s))
        XCTAssertNil(saved.disk.dataVolumeUsed)
        XCTAssertEqual(saved.migrated(), saved)
        // The disk bar: one "Not attributed yet" for everything no owner accounts for.
        let acc = Accounting(saved)
        XCTAssertNil(acc.diskSegments.first { $0.id == "other" })
        XCTAssertEqual(acc.diskSegments.first { $0.id == "unattributed" }?.bytes, saved.disk.used - acc.onDiskByKind.values.reduce(0, +))
        XCTAssertEqual(acc.diskSegments.map(\.bytes).reduce(0, +), saved.disk.total)
    }

    func testAnOwnerWithNothingMeasuredIsUnmeasuredInHistory() {
        var s = Demo.snapshot()
        let i = s.owners.firstIndex { $0.id == "macos" }!
        s.owners[i].items[0].onDisk = .notMeasured
        XCTAssertNil(ScanSummary(s).size("macos"))
        XCTAssertNotNil(ScanSummary(s).size("go"))
    }

    func testComparingAScanWithItselfIsEmpty() {
        XCTAssertTrue(history.changes(from: 4, to: 4).isEmpty)
    }

    func testForecastNeedsFourWeeksAndStatesItsBaseline() {
        XCTAssertNil(History(scans: Array(history.scans.prefix(3))).forecast())
        let f = history.forecast()
        XCTAssertNotNil(f)
        XCTAssertEqual(f?.basedOn.upperBound, Demo.scanDate)
    }
}

final class ParserTests: XCTestCase {
    func fixture(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testJSONArraysKeepBooleansAndNumbersAsText() {
        let rows = Parse.jsonArray(#"[{"Name":"dev","Running":true,"Port":52123,"Tags":["x"]},{"Name":"old","Running":false}]"#)
        XCTAssertEqual(rows?.first?["Running"], "true")
        XCTAssertEqual(rows?.first?["Port"], "52123")
        XCTAssertNil(rows?.first?["Tags"], "arrays are left out")
        XCTAssertEqual(rows?.last?["Running"], "false")
        XCTAssertNil(Parse.jsonArray("not json"))
    }

    func testPodmanSystemDFUsesExactBytes() {
        let df = #"{"Type":"Images","Total":15,"Active":6,"RawSize":6100000123,"RawReclaimable":3800000456,"TotalCount":15,"Size":"6.1GB","Reclaimable":"3.8GB (62%)"}"#
        let usage = Parse.dockerSystemDF(df)
        XCTAssertEqual(usage.first?.size, 6_100_000_123)
        XCTAssertEqual(usage.first?.reclaimable, 3_800_000_456)
        XCTAssertEqual(usage.first?.total, 15)
    }

    func testDockerSizes() {
        XCTAssertEqual(Parse.dockerSize("8.252GB"), 8_252_000_000)
        XCTAssertEqual(Parse.dockerSize("432kB"), 432_000)
        XCTAssertEqual(Parse.dockerSize("7.49GB (90%)"), 7_490_000_000)
        XCTAssertEqual(Parse.dockerSize("0B"), 0)
        XCTAssertNil(Parse.dockerSize("lots"))
    }

    func testDockerSystemDF() throws {
        let rows = Parse.dockerSystemDF(try fixture("docker-system-df.jsonl"))
        XCTAssertEqual(rows.map(\.type), ["Images", "Containers", "Local Volumes", "Build Cache"])
        XCTAssertEqual(rows[3].reclaimable, 21_450_000_000)
        XCTAssertEqual(rows[0].active, 21)
    }

    func testBrewCleanupDryRun() throws {
        let r = Parse.brewCleanup(try fixture("brew-cleanup-n.txt"))
        XCTAssertEqual(r.targets.map(\.id).first, "/opt/homebrew/Library/Homebrew/vendor/portable-ruby/3.3.4_1")
        XCTAssertEqual(r.targets.first?.bytes, 33_600_000)
        XCTAssertEqual(r.total, 240_500_000)
        XCTAssertTrue(r.unrecognized.isEmpty)
    }

    func testBrewDryRunThatAnnouncesMoreThanRemovalsIsIncomplete() {
        let r = Parse.brewCleanup("Would remove: /opt/homebrew/Cellar/a/1 (3 files, 1MB)\nWould prune 2 symbolic links from /opt/homebrew\n==> Would autoremove 1 unneeded formula:\nlibfoo")
        XCTAssertEqual(r.targets.count, 1)
        XCTAssertEqual(r.unrecognized.count, 3)
        var fact = Fact(.homebrewOldVersions, onDisk: .bytes(1), targets: r.targets)
        fact.targetsComplete = false
        guard case .userRunsCommand = Rules.item(fact).action else { return XCTFail("an incomplete re-checked list is handed to the user") }
    }

    func testBuildxRecordsKeepInUseRecordsApart() throws {
        let records = Parse.buildxRecords(try fixture("buildx-du-verbose.txt"))
        XCTAssertEqual(records.map(\.id), ["uv9usm2hguieiwuudzlmxwowm", "k2j3h4g5f6d7s8a9q0w1e2r3t"])
        XCTAssertEqual(records.map(\.reclaimable), [true, false])
        XCTAssertEqual(records[0].bytes, 996_700_000)
    }

    func testBrewPathsMayContainParentheses() {
        let r = Parse.brewCleanup("Would remove: /Users/USER/Library/Caches/Homebrew/a (copy) (2).dmg (12.0MB)")
        XCTAssertEqual(r.targets.first?.id, "/Users/USER/Library/Caches/Homebrew/a (copy) (2).dmg")
        XCTAssertEqual(r.targets.first?.bytes, 12_000_000)
    }

    func testNixSizesAndPaths() {
        XCTAssertEqual(Parse.nixSizes("100\n200\n\n"), 300)
        XCTAssertEqual(Parse.paths("/nix/store/a\nfinding garbage\n/nix/store/b"), ["/nix/store/a", "/nix/store/b"])
    }
}

final class ByteFormatTests: XCTestCase {
    func testFormats() {
        XCTAssertEqual(ByteFormat.string(0), "0 bytes")
        XCTAssertEqual(ByteFormat.string(240_500_000), "241 MB")
        XCTAssertEqual(ByteFormat.string(16_740_000_000), "16.7 GB")
        XCTAssertEqual(ByteFormat.string(676_000_000_000), "676 GB")
    }
}
