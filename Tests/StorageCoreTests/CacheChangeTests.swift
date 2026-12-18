import XCTest
import StorageCore

final class CacheChangeTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000
    private func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

    private func scan(_ size: Measure = .bytes(2_400_000_000), kind: ItemKind = .goBuildCache,
                      root: String = "/cache", resolved: String? = "/real", owner: String = "go", name: String = "Go") -> Snapshot {
        let item = Rules.item(Fact(kind, onDisk: size, reclaimable: .bytes(50), targets: [Target("/real/file", bytes: 50)],
                                   root: root, resolvedPath: resolved))
        return Snapshot(date: date(200), scanDuration: 60, disk: DiskUsage(total: 100 * gb, free: gb, purgeable: 0, dataVolumeUsed: nil),
                        owners: [Owner(id: owner, name: name, kind: .developerTools, location: root, items: [item])], coverage: [])
    }

    private func run(_ start: Double, _ before: Int64, _ after: Int64, from snapshot: Snapshot? = nil) -> RunRecord {
        let owner = (snapshot ?? scan()).owners[0], item = owner.items[0]
        let step = CleanupStep(item: item, ownerName: owner.name, approvedTargets: item.targets, expectedBytes: 50, destination: .mac)
        let sizes = CacheSizes(before: before, after: after, resolvedRoot: item.resolvedPath ?? "")
        return RunRecord(started: date(start), finished: date(start + 10),
                         steps: [.init(step: step, outcome: .done(measured: 7), cacheSizes: sizes)])
    }

    private var example: [RunRecord] { [run(0, 3 * gb, 200_000_000), run(100, 2_600_000_000, 100_000_000)] }

    private func changes(_ runs: [RunRecord], _ snapshot: Snapshot, unsaved: Set<UUID> = []) -> [CacheChange] {
        History(scans: [ScanSummary(snapshot)], runs: runs).cacheChanges(for: snapshot, unsavedRunIDs: unsaved)
    }

    private func reloaded<T: Codable>(_ value: T) throws -> T {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: encoder.encode(value))
    }

    func testBuildCacheExampleUsesAllocatedReadingsAndLinksBothReceipts() throws {
        var saved = scan()
        saved.owners[0].items += scan(.bytes(11 * gb), kind: .goModuleCache, root: "/modules").owners[0].items
        let runs = example
        let rows = changes(runs.reversed(), saved)
        XCTAssertEqual(rows.map(\.id), ["go/goBuildCache"])
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.ownerID, "go")
        XCTAssertEqual(row.headline, "Go · Build cache grew by 2.3 GB since the last cleanup.")
        XCTAssertEqual(row.advice, "If you’re still building, leave this cache out of cleanup to avoid compiling again.")
        XCTAssertEqual(Rules.cacheGrowthExplanation, "After each of two cleanups, this folder grew by at least 1 GB and regained at least half the space removed.")
        XCTAssertEqual(row.intervals.map(\.id), runs.map(\.id))
        XCTAssertEqual(row.intervals.map(\.date), runs.map(\.started))
        XCTAssertEqual(row.intervals.map(\.before), [3 * gb, 2_600_000_000])
        XCTAssertEqual(row.intervals.map(\.after), [200_000_000, 100_000_000])
        XCTAssertEqual(row.intervals.map(\.next), [.beforeCleanup(date: date(100), bytes: 2_600_000_000),
                                                   .atScan(date: date(200), bytes: 2_400_000_000)])
        XCTAssertEqual(row.intervals.map(\.increase), [2_400_000_000, 2_300_000_000])
        XCTAssertEqual(try changes(reloaded(runs), reloaded(saved)), rows)
    }

    func testOnlyTheFiveReviewedFoldersCanGiveAdvice() throws {
        let reviewed: [ItemKind: (String, String, String, Command)] = [
            .goBuildCache: ("go", "Go", "/go-build", Command("go", ["clean", "-cache"])),
            .goModuleCache: ("go", "Go", "/go/pkg/mod", Command("go", ["clean", "-modcache"])),
            .npmCache: ("node", "Node.js", "/store/_cacache", Command("npm", ["cache", "clean", "--force"])),
            .uvCache: ("python", "Python", "/uv", Command("uv", ["cache", "clean"])),
            .pipCache: ("python", "Python", "/pip", Command("pip3", ["cache", "purge"])),
        ]
        func rows(_ saved: Snapshot) -> [CacheChange] {
            changes([run(0, gb, 0, from: saved), run(100, gb, 0, from: saved)], saved)
        }
        for (kind, (owner, name, root, command)) in reviewed {
            let saved = scan(kind: kind, root: root, owner: owner, name: name)
            let id = owner + "/" + kind.rawValue
            let plan = CleanupPlan(snapshot: saved, selected: [id], picks: [:], previewTime: date(250))
            XCTAssertEqual(plan.steps.first?.item.action, .clearFolder(command, root: root, .mac))
            let row = try XCTUnwrap(rows(saved).first)
            XCTAssertEqual(row.id, id)
            XCTAssertEqual(row.ownerID, owner)
            if kind == .goBuildCache { XCTAssertNotNil(row.advice) }
            else { XCTAssertEqual(row.advice, "Keep this cache if you’ll need these packages again.", "\(kind)") }
        }
        for kind in ItemKind.allCases where reviewed[kind] == nil {
            var saved = scan(kind: kind, root: "/store/_cacache")
            // A folder action alone must never expand the five-kind allowlist.
            saved.owners[0].items[0].action = .clearFolder(Command("tool", ["clean"]), root: "/store/_cacache", .mac)
            XCTAssertTrue(rows(saved).isEmpty, "\(kind)")
        }
        XCTAssertTrue(rows(scan(kind: .npmCache, root: "/store", owner: "node", name: "Node.js")).isEmpty)
    }

    func testCacheDemoLinksTheTwoDatedReceiptsAndKeepsBothSafeChoices() throws {
        let (saved, history) = Demo.cacheExample(.growth)
        XCTAssertEqual(history, Demo.cacheExample(.growth).history)
        XCTAssertEqual(history.scans.last, ScanSummary(saved))
        let items = try XCTUnwrap(saved.owner("go")).items
        XCTAssertEqual(Set(items.filter { $0.tier == .safe && $0.isAutomaticCleanup }.map(\.id)), ["go/goBuildCache", "go/goModuleCache"])
        XCTAssertEqual(items.first { $0.kind == .goBuildCache }?.onDisk, .bytes(2_400_000_000))
        let rows = history.cacheChanges(for: saved)
        XCTAssertEqual(rows.map(\.id), ["go/goBuildCache"])
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.headline, "Go · Build cache grew by 2.3 GB since the last cleanup.")
        XCTAssertEqual(row.intervals.map(\.id), history.runs.reversed().map(\.id))
        XCTAssertEqual((row.intervals.map(\.date) + [saved.date]).map { String($0.ISO8601Format().prefix(10)) },
                       ["2026-11-02", "2026-11-05", "2026-11-08"])
        XCTAssertEqual(row.intervals.map(\.before), [3 * gb, 2_600_000_000])
        XCTAssertEqual(row.intervals.map(\.after), [200_000_000, 100_000_000])
        for run in history.runs { XCTAssertTrue(Receipt.text(run).contains("go clean -cache")) }
        XCTAssertEqual(Demo.nextRunStart(after: history.runs, scan: saved.date), saved.date.addingTimeInterval(20 * 60))
        XCTAssertEqual(try reloaded(history).cacheChanges(for: reloaded(saved)), rows)
    }

    func testCacheDemoHistoryOnlyScenarios() throws {
        func historyOnly(_ scenario: Demo.CacheScenario) throws -> (CacheChange, Date) {
            let (saved, history) = Demo.cacheExample(scenario)
            XCTAssertEqual(history.scans.last, ScanSummary(saved))
            let rows = history.cacheChanges(for: saved)
            XCTAssertEqual(rows.map(\.id), ["go/goBuildCache"])
            let row = try XCTUnwrap(rows.first)
            XCTAssertNil(row.advice)
            XCTAssertNil(row.headline)
            return (row, saved.date)
        }
        let (single, date) = try historyOnly(.single)
        XCTAssertEqual(single.intervals.map(\.next), [.atScan(date: date, bytes: 2_400_000_000)])
        let (pending, _) = try historyOnly(.pending)
        XCTAssertEqual(pending.intervals.last?.next, .pending)
        let (unmeasured, lastScan) = try historyOnly(.unmeasured)
        XCTAssertEqual(unmeasured.intervals.last?.next, .unmeasured(date: lastScan))
    }

    func testBothIncreasesMustMeetBothThresholdsBeforeRounding() {
        // Empty folders make the next before and final scan the two increases.
        let half = Int64.max / 2
        let cases: [(Int64, Int64, Int64, Bool)] = [
            (gb, gb, gb, true), (gb, gb - 1, gb, false), (gb, gb, gb - 1, false),
            (4 * gb, 2 * gb, gb, true), (4 * gb, 2 * gb - 1, gb, false),
            (gb, 4 * gb, 2 * gb, true), (gb, 4 * gb, 2 * gb - 1, false),
            (4 * gb + 1, 2 * gb, 2 * gb, false), (gb, 4 * gb + 1, 2 * gb + 1, true),
            (gb, 4 * gb + 1, 2 * gb, false), (.max, half, .max, false),
            (.max, .max, half + 1, true), (.max, .max, half, false),
        ]
        for (a, b, c, qualifies) in cases {
            let row = changes([run(0, a, 0), run(100, b, 0)], scan(.bytes(c))).first
            XCTAssertEqual(row?.intervals.count, 2)
            XCTAssertEqual(row?.advice != nil, qualifies, "\(a), \(b), \(c)")
        }
    }

    func testSingleIntervalAndLaterShrinkageAreHistoryOnly() throws {
        let runs = example, saved = scan()
        let single = try XCTUnwrap(changes([runs[1]], saved).first)
        XCTAssertEqual(single.intervals.map(\.increase), [2_300_000_000])
        XCTAssertNil(single.advice)
        XCTAssertNil(single.headline)
        var smaller = scan(.bytes(0))
        smaller.date = date(300)
        let history = History(scans: [ScanSummary(saved), ScanSummary(smaller)], runs: runs)
        let current = try XCTUnwrap(history.cacheChanges(for: smaller).first)
        XCTAssertEqual(current.intervals.last?.increase, -100_000_000)
        XCTAssertNil(current.advice)
        XCTAssertTrue(history.cacheChanges(for: saved).isEmpty)
    }

    func testMissingAndInexactEndpointsAreNeverZero() throws {
        var missing = scan(), incomplete = scan()
        missing.owners = []
        incomplete.owners[0].items[0].targetsComplete = false
        for saved in [missing, incomplete, scan(.notMeasured), scan(.unknown), scan(.atLeast(8 * gb)),
                      scan(.bytes(-1)), scan(resolved: nil), scan(resolved: "")] {
            let row = try XCTUnwrap(changes(example, saved).first)
            XCTAssertNil(row.advice)
            XCTAssertEqual(row.intervals.last?.next, .unmeasured(date: saved.date))
            XCTAssertEqual(row.intervals.last?.next.label, "This scan couldn’t measure this cache.")
            XCTAssertNil(row.intervals.last?.increase)
        }
    }

    func testReportedAndResolvedLocationsMustBothMatchAcrossEachInterval() throws {
        let runs = example
        for var moved in [scan(root: "/other"), scan(resolved: "/other")] {
            moved.owners[0].items[0].path = "/cache" // Reveal path cannot identify what the tool cleared.
            let row = try XCTUnwrap(changes(runs, moved).first)
            XCTAssertEqual(row.intervals.last?.next, .relocated(date: moved.date))
            XCTAssertEqual(row.intervals.last?.next.label, "The cache folder changed.")
            XCTAssertNil(row.advice)
            let second = run(100, 2 * gb, 0, from: moved)
            let relocated = try XCTUnwrap(changes([runs[0], second], moved).first)
            XCTAssertEqual(relocated.intervals.first?.next, .relocated(date: second.started))
            XCTAssertNil(relocated.advice)
        }
        var recreated = scan()
        recreated.owners[0].items[0].scopeGuard = .folder(FileIdentity(device: 2, inode: 3, modified: 4))
        XCTAssertNotNil(changes(runs, recreated).first?.advice)
    }

    func testCanonicallyEquivalentPathsStillCountAsMovesAtCleanupAndScan() throws {
        let composed = "/caf\u{e9}", decomposed = "/cafe\u{301}"
        let original = scan(root: composed, resolved: composed)
        let first = run(0, gb, 0, from: original), second = run(100, gb, 0, from: original)
        XCTAssertNotNil(changes([first, second], original).first?.advice)
        for moved in [scan(root: decomposed, resolved: composed), scan(root: composed, resolved: decomposed)] {
            let later = run(100, gb, 0, from: moved)
            let atCleanup = try XCTUnwrap(changes([first, later], moved).first)
            XCTAssertEqual(atCleanup.intervals.first?.next, .relocated(date: later.started))
            XCTAssertNil(atCleanup.advice)
            let atScan = try XCTUnwrap(changes([first, second], moved).first)
            XCTAssertEqual(atScan.intervals.last?.next, .relocated(date: moved.date))
            XCTAssertNil(atScan.advice)
        }
    }

    func testMeasuredRootMustMatchThePlannedSpellingExactly() {
        var cleanup = run(0, gb, 0, from: scan(resolved: "/caf\u{e9}"))
        cleanup.steps[0].cacheSizes?.resolvedRoot = "/cafe\u{301}"
        XCTAssertTrue(changes([cleanup], scan(resolved: "/cafe\u{301}")).isEmpty)
    }

    func testWholeSecondBoundariesUseScanStartAndSurviveISOReload() throws {
        var runs = example, saved = scan()
        runs[0].finished = date(100.1)
        runs[1].started = date(100.9)
        XCTAssertTrue(changes(runs, saved).isEmpty)
        XCTAssertTrue(try changes(reloaded(runs), saved).isEmpty)
        runs[0].finished = date(99.9)
        runs[1].finished = date(200.1)
        saved.date = date(200.9)
        let pending = changes(runs, saved)
        XCTAssertNil(pending.first?.advice)
        XCTAssertEqual(pending.first?.intervals.last?.next, .pending)
        XCTAssertEqual(pending.first?.intervals.last?.next.label, "Scan again to check this cache.")
        XCTAssertEqual(try changes(reloaded(runs), reloaded(saved)), pending)
        saved.date = date(90)
        XCTAssertEqual(changes(runs, saved).first?.intervals.last?.next, .pending)
        saved.date = date(201.2)
        let history = try reloaded(History(scans: [ScanSummary(saved)], runs: runs))
        XCTAssertNotNil(history.cacheChanges(for: saved).first?.advice)
    }

    func testOnlyACompleteUniqueMatchingSavedScanCanSupplyAnEndpoint() {
        var saved = scan()
        let summary = ScanSummary(saved), runs = example
        XCTAssertTrue(History(runs: runs).cacheChanges(for: saved).isEmpty)
        var other = summary
        other.date = date(200.7)
        XCTAssertTrue(History(scans: [summary, other], runs: runs).cacheChanges(for: saved).isEmpty)
        other.owners["go"] = gb
        XCTAssertTrue(History(scans: [other], runs: runs).cacheChanges(for: saved).isEmpty)
        saved.coverage.append(CoverageEntry(area: "Other", status: .stopped, detail: "Stopped"))
        XCTAssertTrue(changes(runs, saved).isEmpty)
    }

    func testLaterAttemptsBlockOlderPairsEvenWhenTheyHaveNoSamples() throws {
        let runs = example, saved = scan()
        let outcomes: [StepOutcome] = [.failed(error: "Interrupted"), .skipped(reason: "Changed"),
                                       .notRun(reason: "Stopped"), .partial(measured: 5, problems: ["Missing"])]
        for outcome in outcomes {
            var bad = run(150, 2 * gb, 0)
            bad.steps[0].outcome = outcome
            XCTAssertTrue(changes([bad] + runs, saved).isEmpty)
            bad.steps[0].cacheSizes = nil
            bad.started = date(50)
            bad.finished = date(60)
            let row = try XCTUnwrap(changes(runs + [bad], saved).first)
            XCTAssertEqual(row.intervals.map(\.id), [runs[1].id])
            XCTAssertNil(row.advice)
        }
        var bad = run(150, gb, 0)
        bad.steps[0].leftAlone = ["In use"]
        XCTAssertTrue(changes(runs + [bad], saved).isEmpty)
        bad.steps[0].leftAlone = []
        bad.steps[0].cacheSizes = nil
        XCTAssertTrue(changes(runs + [bad], saved).isEmpty)
        XCTAssertTrue(changes(runs + [bad], saved, unsaved: [bad.id]).isEmpty)
        XCTAssertTrue(changes(runs, saved, unsaved: [runs[0].id]).isEmpty)
    }

    func testNonpositiveDropsAndConflictingSamplesCannotSupplyEvidence() {
        for (before, after) in [(gb, gb), (gb, gb + 1), (gb, -1), (Int64.min, 0)] {
            XCTAssertTrue(changes(example + [run(150, before, after)], scan()).isEmpty)
        }
        var bad = run(150, gb, 0)
        bad.steps[0].cacheSizes?.resolvedRoot = "/changed"
        XCTAssertTrue(changes(example + [bad], scan()).isEmpty)
        bad = run(150, gb, 0)
        bad.steps[0].step.item.kind = .goModuleCache
        XCTAssertTrue(changes(example + [bad], scan()).isEmpty)
        bad.steps[0].step.item.kind = .goBuildCache
        bad.steps[0].step.item.targetsComplete = false
        XCTAssertTrue(changes(example + [bad], scan()).isEmpty)
        XCTAssertTrue(changes(example + [run(150, gb, 0, from: scan(.atLeast(gb)))], scan()).isEmpty)
    }

    func testDuplicateIdentitiesOverlapsAndReversedTimesAreAmbiguous() {
        let runs = example, saved = scan()
        var duplicate = saved
        duplicate.owners[0].items += saved.owners[0].items
        XCTAssertTrue(changes(runs, duplicate).isEmpty)
        duplicate = saved
        duplicate.owners += saved.owners
        XCTAssertTrue(changes(runs, duplicate).isEmpty)
        var conflict = saved
        conflict.owners[0].items[0].kind = .goModuleCache
        XCTAssertTrue(changes(runs, conflict).isEmpty)
        conflict = saved
        conflict.owners[0].id = "other"
        XCTAssertTrue(changes(runs, conflict).isEmpty)
        var second = runs[1]
        second.id = runs[0].id
        XCTAssertTrue(changes([runs[0], second], saved).isEmpty)
        second = runs[1]
        second.steps += runs[1].steps
        XCTAssertTrue(changes([runs[0], second], saved).isEmpty)
        second = runs[1]
        second.finished = date(90)
        XCTAssertTrue(changes([runs[0], second], saved).isEmpty)
        XCTAssertTrue(changes(runs + [run(95, gb, 0)], saved).isEmpty)
        XCTAssertNil(changes(runs + [run(-5, gb, 0)], saved).first?.advice)
        XCTAssertNil(changes(runs + [run(0, gb, 0)], saved).first?.advice)
    }

    func testUnrelatedFailedOrUnsavedWorkDoesNotBreakTheSequence() {
        let runs = example, saved = scan()
        for other in [scan(kind: .goModuleCache), scan(owner: "other")] {
            var unrelated = run(150, gb, 0, from: other)
            unrelated.steps[0].outcome = .failed(error: "Interrupted")
            XCTAssertEqual(changes(runs + [unrelated], saved, unsaved: [unrelated.id]), changes(runs, saved))
        }
    }

    func testLegacyKeysAbsentAndVerifiedZeroRoundTrip() throws {
        let saved = scan(), current = run(100, 2 * gb, 0)
        let restored = try reloaded(current)
        XCTAssertEqual(restored.steps[0].cacheSizes, CacheSizes(before: 2 * gb, after: 0, resolvedRoot: "/real"))
        XCTAssertNotNil(changes([example[0], restored], saved).first?.advice)
        var old = current
        old.steps[0].step.item.resolvedPath = nil
        old.steps[0].cacheSizes = nil
        let data = try JSONEncoder().encode(old)
        for key in ["cacheSizes", "resolvedPath"] { XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(key)) }
        let legacy = try JSONDecoder().decode(RunRecord.self, from: data)
        XCTAssertEqual(legacy, old)
        XCTAssertTrue(changes([example[0], legacy], saved).isEmpty)
        XCTAssertNil(try reloaded(scan(resolved: nil)).owners[0].items[0].resolvedPath)
    }

    func testEvidenceDoesNotChangePolicyPreviewTotalsOrReceipt() {
        let runs = example, saved = scan()
        var old = scan(resolved: nil), original = runs[1]
        original.steps[0].cacheSizes = nil
        original.steps[0].step.item.resolvedPath = nil
        XCTAssertNotNil(changes(runs, saved).first?.advice)
        XCTAssertNil(changes(runs, old).first?.advice)
        XCTAssertEqual(Receipt.text(original), Receipt.text(runs[1]))
        XCTAssertEqual(original.summary, runs[1].summary)
        XCTAssertEqual(Accounting(old).reclaimable(tier: .safe), Accounting(saved).reclaimable(tier: .safe))
        for selected: Set<String> in [[], ["go/goBuildCache"]] {
            let plan = CleanupPlan(snapshot: saved, selected: selected, picks: [:], previewTime: date(250))
            let baseline = CleanupPlan(snapshot: old, selected: selected, picks: [:], previewTime: date(250))
            XCTAssertEqual(plan.steps.map(\.id), baseline.steps.map(\.id))
            XCTAssertEqual(plan.steps.map(\.approvedTargets), baseline.steps.map(\.approvedTargets))
            XCTAssertEqual(plan.expectedText(.mac), baseline.expectedText(.mac))
        }
        old.owners[0].items[0].resolvedPath = "/real"
        XCTAssertEqual(old, saved, "tier, action, explanation and targets are unchanged")
    }
}
