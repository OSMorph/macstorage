import XCTest
@testable import StorageCore

/// What Results, History and the receipt say about a run (R1). All inputs are synthetic.
final class RunSummaryTests: XCTestCase {
    let gb: Int64 = 1_000_000_000
    let started = Date(timeIntervalSince1970: 1_800_000_000)
    let caveat = "Other activity on this Mac affects free space. We can't tell how much of the change came from this cleanup."

    func step(_ owner: String, _ kind: ItemKind, _ name: String, _ action: Action, expected: Int64,
              reclaimable: Measure? = nil, upperBound: Bool = false, targets: [String]) -> CleanupStep {
        let approved = targets.map { Target($0) }
        let item = Item(id: "\(owner.lowercased())/\(kind.rawValue)", kind: kind, name: name, onDisk: .bytes(expected),
                        reclaimable: reclaimable ?? .bytes(expected), reclaimableIsUpperBound: upperBound, tier: .safe,
                        explanation: "Synthetic.", action: action, targets: approved)
        return CleanupStep(item: item, ownerName: owner, approvedTargets: approved, expectedBytes: expected, destination: action.destination ?? .mac)
    }

    func entry(_ name: String, _ bytes: Int64, picked: Bool = false, estimate: Bool = false) -> TrashEntry {
        TrashEntry(original: "~/Example/\(name)", landed: "~/.Trash/\(name)", identity: nil, bytes: bytes, picked: picked, isEstimate: estimate)
    }

    /// The R1 example: Mac tools measure 5.0 GB, 8.0 GB moves to the Trash, a container VM
    /// measures 12.0 GB, and free space goes from 24.0 to 27.0 GB.
    func exampleRun() -> RunRecord {
        let go = step("Go", .goBuildCache, "Build cache", .clearFolder(Command("go", ["clean", "-cache"]), root: "~/Library/Caches/go-build", .mac),
                      expected: 2_500_000_000, targets: ["~/Library/Caches/go-build/00"])
        let nix = step("Nix", .nixDeadPaths, "Unused store paths", .runOnTargets(Command("nix-store", ["--delete"]), .mac),
                       expected: 3 * gb, upperBound: true, targets: ["/nix/store/aaaa-example-1.0", "/nix/store/bbbb-example-2.0"])
        let app = step("Example", .appCache, "Cache", .moveToTrash, expected: 8 * gb, targets: ["~/Example/a", "~/Example/b"])
        let images = step("Podman", .podmanUnusedImages, "Unused images", .runOnTargets(Command("podman", ["image", "rm"]), .containerDisk),
                          expected: 12_500_000_000, targets: ["sha256:1111", "sha256:2222"])
        return RunRecord(started: started, finished: started.addingTimeInterval(60), steps: [
            .init(step: go, outcome: .done(measured: 2 * gb), executed: ["go clean -cache"]),
            .init(step: nix, outcome: .done(measured: 3 * gb), executed: ["nix-store --delete /nix/store/aaaa-example-1.0 /nix/store/bbbb-example-2.0"]),
            .init(step: app, outcome: .done(measured: 8 * gb), trashed: [entry("a", 6 * gb), entry("b", 2 * gb, picked: true)]),
            .init(step: images, outcome: .done(measured: 12 * gb), executed: ["podman image rm sha256:1111 sha256:2222"]),
        ], freeSpace: FreeSpace(before: 24 * gb, after: 27 * gb))
    }

    func column(_ run: RunRecord, _ d: Destination) -> RunSummary.Column? { run.summary.columns.first { $0.destination == d } }

    /// Each fragment appears, in this order.
    func assertInOrder(_ text: String, _ fragments: [String], file: StaticString = #filePath, line: UInt = #line) {
        var rest = text[...]
        for f in fragments {
            guard let r = rest.range(of: f) else { return XCTFail("missing or out of order: \(f)", file: file, line: line) }
            rest = rest[r.upperBound...]
        }
    }

    func testTheExampleKeepsFourObservationsApart() {
        let run = exampleRun(), s = run.summary
        XCTAssertEqual(s.outcome, "4 of 4 steps done.")
        XCTAssertEqual(s.freeSpace.change, 3 * gb)
        XCTAssertEqual(s.freeSpace.headline, "Free space on your Mac rose by 3.0 GB")
        XCTAssertEqual(s.freeSpace.readingsText, "24.0 GB before · 27.0 GB after")
        XCTAssertEqual(s.freeSpaceCaveat, caveat)
        XCTAssertEqual(s.columns, [
            .init(destination: .mac, title: "Mac tool measurements", amount: "5.0 GB reduction", note: "Measured after each step",
                  details: ["Predicted ≤ 5.5 GB for steps that ran"]),
            .init(destination: .trash, title: "Moved to the Trash", amount: "8.0 GB moved", note: "Moved items still take space until deleted.",
                  details: ["Predicted 8.0 GB for steps that ran"]),
            .init(destination: .containerDisk, title: "Inside container VMs", amount: "12.0 GB reduction", note: "Space inside a VM may stay in its disk file.",
                  details: ["Predicted 12.5 GB for steps that ran"]),
        ])
        XCTAssertNil(s.remaining, "nothing deleted later")
        XCTAssertEqual(run.steps.map(\.effectText), ["2.0 GB measured reduction · predicted 2.5 GB", "3.0 GB measured reduction · predicted ≤ 3.0 GB",
                                                     "8.0 GB moved · predicted 8.0 GB", "12.0 GB measured reduction · predicted 12.5 GB"])
        XCTAssertEqual(run.steps.map(\.scopeText), [nil, "Measured across the whole /nix volume", nil, "Measured across all images in this engine"])

        let text = Receipt.text(run)
        assertInOrder(text, [
            "macstorage cleanup receipt\nStarted \(run.started.formatted(date: .abbreviated, time: .shortened))",
            " · finished \(run.finished.formatted(date: .abbreviated, time: .shortened)): 4 of 4 steps done.\n",
            "Free space on your Mac rose by 3.0 GB\n24.0 GB before · 27.0 GB after\n\(caveat)\n",
            "Mac tool measurements: 5.0 GB reduction\n  Measured after each step\n  Predicted ≤ 5.5 GB for steps that ran\n",
            "Moved to the Trash: 8.0 GB moved\n  Moved items still take space until deleted.\n  Predicted 8.0 GB for steps that ran\n",
            "Inside container VMs: 12.0 GB reduction\n  Space inside a VM may stay in its disk file.\n  Predicted 12.5 GB for steps that ran\n",
            "DONE · Go · Build cache · 2.0 GB measured reduction · predicted 2.5 GB\n  Commands run:\n    go clean -cache\n  Approved (1 item):\n    ~/Library/Caches/go-build/00\n",
            "DONE · Nix · Unused store paths · 3.0 GB measured reduction · predicted ≤ 3.0 GB\n  Measured across the whole /nix volume\n  Commands run:",
            "DONE · Example · Cache · 8.0 GB moved · predicted 8.0 GB\n  Moved to the Trash:\n    ~/Example/a\n    ~/Example/b\n",
            "DONE · Podman · Unused images · 12.0 GB measured reduction · predicted 12.5 GB\n  Measured across all images in this engine\n",
        ])
        for sum in ["25.0 GB", "20.0 GB", "17.0 GB", "13.0 GB", "28.0 GB"] { XCTAssertFalse(text.contains(sum), "no destination total: \(sum)") }
        XCTAssertFalse(text.lowercased().contains("freed"), "no combined freed figure")
    }

    func testDemoDeletionKeepsPickedFilesAndMeasuresADifferentInterval() throws {
        let original = Demo.exampleRun(.example)
        let later = try XCTUnwrap(Demo.exampleHistory(.exampleAfterTrash).runs.first)
        XCTAssertEqual(later.id, original.id)
        XCTAssertEqual(later.summary.columns.map(\.amount), ["5.0 GB reduction", "8.0 GB moved", "12.0 GB reduction"])
        XCTAssertEqual(later.summary.columns, original.summary.columns)
        XCTAssertEqual(later.freeSpace, FreeSpace(before: 24 * gb, after: 27 * gb))
        let deletion = try XCTUnwrap(later.trashDeletions.first)
        XCTAssertGreaterThan(deletion.date, later.finished)
        XCTAssertEqual(deletion.deleted, original.trashed.filter { !$0.picked })
        XCTAssertEqual(deletion.deleted.bytesText, "6.0 GB")
        XCTAssertEqual(deletion.freeSpace, FreeSpace(before: 26_500_000_000, after: 30 * gb))
        XCTAssertEqual(later.stillInTrash, original.trashed.filter(\.picked))
        XCTAssertEqual(later.summary.remaining, "2.0 GB remaining in this record")
    }

    func testDemoEventsFollowTheLatestEventAtFixedIntervals() throws {
        let minute: TimeInterval = 60
        var runs = Demo.history().runs
        let first = Demo.nextRunStart(after: runs)
        XCTAssertEqual(first, Demo.scanDate.addingTimeInterval(20 * minute), "the first run follows the walkthrough scan")
        runs.insert(RunRecord(started: first, finished: first.addingTimeInterval(90), steps: []), at: 0)
        let second = Demo.nextRunStart(after: runs)
        XCTAssertEqual(second, runs[0].finished.addingTimeInterval(20 * minute))
        runs.insert(RunRecord(started: second, finished: second.addingTimeInterval(90), steps: []), at: 0)
        // A deletion follows the latest event even when it's for the older run.
        let firstDeletion = Demo.nextTrashDeletion(after: runs)
        XCTAssertEqual(firstDeletion, runs[0].finished.addingTimeInterval(10 * minute))
        runs[1].trashDeletions.append(.init(date: firstDeletion, deleted: [], refused: []))
        let laterDeletion = Demo.nextTrashDeletion(after: runs)
        XCTAssertEqual(laterDeletion, firstDeletion.addingTimeInterval(10 * minute))
        runs[0].trashDeletions.append(.init(date: laterDeletion, deleted: [], refused: []))
        let third = Demo.nextRunStart(after: runs)
        XCTAssertEqual(third, laterDeletion.addingTimeInterval(20 * minute))
        // The example keeps its fixed run and later deletion; the next run follows that deletion.
        let example = try XCTUnwrap(Demo.exampleHistory(.exampleAfterTrash).runs.first)
        XCTAssertEqual(example.started, Demo.exampleScanDate.addingTimeInterval(20 * minute))
        XCTAssertEqual(example.trashDeletions.map(\.date), [example.finished.addingTimeInterval(26 * 3600)])
        XCTAssertEqual(Demo.nextRunStart(after: [example]), example.finished.addingTimeInterval(26 * 3600 + 20 * minute))
    }

    func testDemoExceptionsShowDifferentEvidenceForTheSamePlan() {
        let down = Demo.exampleRun(.freeSpaceDown), missing = Demo.exampleRun(.readingMissing)
        XCTAssertEqual(down.freeSpace?.change, -1_500_000_000)
        XCTAssertEqual(missing.freeSpace, FreeSpace(before: 24 * gb, after: nil))
        XCTAssertEqual(down.summary.columns, missing.summary.columns)
        let failed = Demo.exampleRun(.failed)
        XCTAssertEqual(failed.freeSpace?.change, 1_700_000_000)
        XCTAssertEqual(failed.steps.map(\.outcomeLabel), ["Done", "Failed", "Not run", "Not run", "Not run", "Not run", "Not run"])
        XCTAssertEqual(failed.summary.columns.map(\.amount), ["1.8 GB reduction", "No steps ran", "No steps ran"])
        guard case .failed(let error)? = failed.steps.first(where: { $0.step.item.kind == .nixDeadPaths })?.outcome else {
            return XCTFail("Expected the Nix step to fail")
        }
        XCTAssertTrue(error.contains("after the scan\nThe tool may have removed some targets before it failed."))
        XCTAssertTrue(Receipt.text(failed).contains("after the scan\n  The tool may have removed some targets before it failed."))
        XCTAssertTrue(failed.trashed.isEmpty)
        XCTAssertTrue(Demo.exampleRun(.partialReceipt).isCompact)
    }

    func testFreeSpaceWordingKeepsEachReadingInItsPlace() {
        let cases: [(FreeSpace, String, String?, explained: Bool, finished: Bool)] = [
            (FreeSpace(before: 511_800_000_000, after: 546_900_000_000), "Free space on your Mac rose by 35.1 GB", "512 GB before · 547 GB after", true, true),
            (FreeSpace(before: 27 * gb, after: 24 * gb), "Free space on your Mac fell by 3.0 GB", "27.0 GB before · 24.0 GB after", true, true),
            (FreeSpace(before: 24 * gb, after: 24 * gb), "Free space on your Mac was unchanged", "24.0 GB before · 24.0 GB after", true, true),
            (FreeSpace(before: 24 * gb, after: 24 * gb + 1_000_000), "Free space on your Mac rose by 1 MB", "24.0 GB before · 24.0 GB after", true, true),
            (FreeSpace(before: 0, after: gb), "Free space on your Mac rose by 1.0 GB", "0 bytes before · 1.0 GB after", true, true),
            (FreeSpace(before: 24 * gb, after: nil), "Free space change wasn't measured", "24.0 GB before · not measured after", false, false),
            (FreeSpace(before: nil, after: 27 * gb), "Free space change wasn't measured", "not measured before · 27.0 GB after", false, true),
            (FreeSpace(before: -1, after: 27 * gb), "Free space change wasn't measured", "not measured before · 27.0 GB after", false, true),
            (FreeSpace(before: 24 * gb, after: -1), "Free space change wasn't measured", "24.0 GB before · not measured after", false, false),
            (FreeSpace(before: 0, after: 0), "Free space on your Mac was unchanged", "0 bytes before · 0 bytes after", true, true),
            (FreeSpace(before: nil, after: nil), "Free space change wasn't measured", nil, false, false),
        ]
        for (f, headline, readings, explained, finished) in cases {
            var run = exampleRun()
            run.freeSpace = f
            XCTAssertEqual(f.headline, headline)
            XCTAssertEqual(f.readingsText, readings)
            XCTAssertEqual(Receipt.text(run).contains(" · finished "), finished)
            XCTAssertEqual(run.summary.freeSpaceCaveat, explained ? caveat : nil, "every measured change is explained, whatever its size: \(headline)")
            XCTAssertEqual(run.summary.columns, exampleRun().summary.columns, "free space never changes a destination's figures")
        }
        XCTAssertEqual(FreeSpace(before: 0, after: 0).change, 0, "two real zeros are a measured zero change")
        XCTAssertNil(FreeSpace(before: 0, after: nil).change)
    }

    func testRecordsWithoutFreeSpaceKeysStillOpen() throws {
        var run = exampleRun()
        run.trashDeletions = [.init(date: started.addingTimeInterval(3_600), deleted: [entry("a", 6 * gb)], refused: [], freeSpace: FreeSpace(before: 1, after: 2))]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(run)) as? [String: Any])
        json["freeSpace"] = nil
        json["trashDeletions"] = (json["trashDeletions"] as? [[String: Any]])?.map { var d = $0; d["freeSpace"] = nil; return d }
        let legacyData = try JSONSerialization.data(withJSONObject: json)
        XCTAssertFalse(String(decoding: legacyData, as: UTF8.self).contains("freeSpace"), "the keys are genuinely absent")

        let legacy = try JSONDecoder().decode(RunRecord.self, from: legacyData)
        XCTAssertNil(legacy.freeSpace)
        XCTAssertNil(legacy.trashDeletions.first?.freeSpace)
        XCTAssertEqual(legacy.steps, run.steps)
        XCTAssertEqual(legacy.summary.freeSpace.headline, "Free space change wasn't measured")
        XCTAssertNil(legacy.summary.freeSpace.readingsText)
        XCTAssertNil(legacy.summary.freeSpaceCaveat)
        XCTAssertEqual(legacy.summary.columns, run.summary.columns)
        assertInOrder(Receipt.text(legacy), [": 4 of 4 steps done.\nFree space change wasn't measured\nMac tool measurements:",
                                             "Deleted later from the Trash · 6.0 GB\n", "    ~/Example/a\n  Free space change wasn't measured\n"])

        var current = run
        current.freeSpace = FreeSpace(before: 0, after: nil)
        let decoded = try JSONDecoder().decode(RunRecord.self, from: JSONEncoder().encode(current))
        XCTAssertEqual(decoded, current, "a real zero and a missing reading both survive saving")
        XCTAssertEqual(decoded.freeSpace?.before, 0)
        XCTAssertNil(decoded.freeSpace?.after)
    }

    func testOnlySkipsReportNothingRemovedEvenIfAMoveWasAttempted() {
        var run = exampleRun()
        for i in run.steps.indices { run.steps[i] = .init(step: run.steps[i].step, outcome: .skipped(reason: "The list changed since the preview.")) }
        run.steps[2].outcome = .skipped(reason: "Nothing could be moved to the Trash: permission denied")
        let s = run.summary
        XCTAssertEqual(s.outcome, "0 of 4 steps done, 4 skipped.")
        XCTAssertEqual(s.columns.map(\.amount), ["Nothing removed", "Nothing removed", "Nothing removed"])
        XCTAssertTrue(s.columns.compactMap(\.note).isEmpty)
        XCTAssertTrue(Receipt.text(run).contains("Nothing could be moved to the Trash: permission denied\n  Approved (2 items):\n    ~/Example/a"))
        XCTAssertFalse(Receipt.text(run).contains("Measured after each step"))
        XCTAssertEqual(s.columns.map(\.details), [[], [], []], "no prediction for steps that didn't run")
        XCTAssertEqual(s.freeSpace.headline, "Free space on your Mac rose by 3.0 GB", "free space is observed whatever the steps did")
        XCTAssertEqual(s.freeSpaceCaveat, caveat)
        XCTAssertEqual(run.steps.map(\.effectText), Array(repeating: "Nothing removed", count: 4))
        XCTAssertTrue(Receipt.text(run).contains("SKIPPED · Go · Build cache · Nothing removed\n  The list changed since the preview.\n  Planned, not executed:\n    ~/Library/Caches/go-build/00\n"))
    }

    func testAFailedFirstInvocationIsUnknownNotZero() {
        var run = exampleRun()
        run.steps[0].outcome = .failed(error: "go: permission denied")
        run.steps[0].executed = ["go clean -cache   [failed: go: permission denied]"]
        XCTAssertEqual(column(run, .mac)?.amount, "3.0 GB reduction")
        XCTAssertEqual(column(run, .mac)?.details, ["Predicted ≤ 3.0 GB for steps that ran", "1 failed step not included · effect unknown"],
                       "the failed step is named outside the prediction for steps that ran")
        XCTAssertEqual(run.steps[0].effectText, "Effect unknown · predicted 2.5 GB", "a failure keeps its own prediction")
        XCTAssertNil(run.steps[0].scopeText)
        XCTAssertEqual(run.summary.outcome, "3 of 4 steps done, 1 failed.")
        XCTAssertTrue(Receipt.text(run).contains("FAILED · Go · Build cache · Effect unknown · predicted 2.5 GB\n  Error: go: permission denied\n"
                                                 + "  Commands run:\n    go clean -cache   [failed: go: permission denied]\n  Approved (1 item):\n"))

        run.steps[1].outcome = .failed(error: "nix-store: interrupted")
        XCTAssertEqual(column(run, .mac)?.amount, "Failed · effect unknown", "never 0 bytes or No steps ran")
        XCTAssertNil(column(run, .mac)?.note)
        XCTAssertEqual(column(run, .mac)?.details, [])
    }

    /// A journal saved before a step marks that step failed with nothing recorded: the app may
    /// have quit before or after the tool started, so the receipt never says it didn't run.
    func testAFailureWithNothingRecordedHasUnknownExecution() {
        var run = exampleRun()
        run.steps[0].executed = []
        XCTAssertTrue(Receipt.text(run).contains("DONE · Go · Build cache · 2.0 GB measured reduction · predicted 2.5 GB\n  Approved (1 item):\n"),
                      "a step that removed something ran, even with nothing recorded")
        let interrupted = "The app quit while this step was running, so its outcome wasn't recorded. Scan again to see what's left."
        run.steps[1] = .init(step: run.steps[1].step, outcome: .failed(error: interrupted))
        for i in 2...3 { run.steps[i] = .init(step: run.steps[i].step, outcome: .notRun(reason: "The app quit before this step started.")) }
        run.freeSpace = FreeSpace(before: 24 * gb, after: nil)
        let pending = "FAILED · Nix · Unused store paths · Effect unknown · predicted ≤ 3.0 GB\n  Error: \(interrupted)\n"
        let notRun = "NOT RUN · Example · Cache · Not started\n  The app quit before this step started.\n  Planned, not executed:\n    ~/Example/a\n"
        let full = Receipt.text(run)
        assertInOrder(full, [pending + "  Approved (2 items) · execution unknown:\n    /nix/store/aaaa-example-1.0\n    /nix/store/bbbb-example-2.0\n", notRun])
        XCTAssertFalse(full.contains("Planned, not executed:\n    /nix/store/aaaa-example-1.0"), "a failure is never shown as not executed")

        run.isCompact = true
        let compact = Receipt.text(run)
        assertInOrder(compact, [pending + "  Approved targets still on record · execution unknown:\n    /nix/store/aaaa-example-1.0\n", notRun])
        XCTAssertFalse(compact.contains("Planned, not executed:\n    /nix/store/aaaa-example-1.0"))

        // A failure with its command on record keeps the command and the plain approved list.
        run.steps[1].executed = ["nix-store --delete /nix/store/aaaa-example-1.0 /nix/store/bbbb-example-2.0   [failed: exit 1]"]
        XCTAssertTrue(Receipt.text(run).contains("  Commands run:\n    nix-store --delete /nix/store/aaaa-example-1.0 /nix/store/bbbb-example-2.0   [failed: exit 1]\n"
                                                 + "  Approved targets still on record:\n"))
        run.isCompact = false
        XCTAssertTrue(Receipt.text(run).contains("[failed: exit 1]\n  Approved (2 items):\n"))
        XCTAssertFalse(Receipt.text(run).contains("execution unknown"))
    }

    func testAnUnstartedStepIsNotAFailure() {
        var run = exampleRun()
        run.steps[3] = .init(step: run.steps[3].step, outcome: .notRun(reason: "Cleanup was stopped before this step."))
        XCTAssertEqual(column(run, .containerDisk)?.amount, "No steps ran")
        XCTAssertNil(column(run, .containerDisk)?.note)
        XCTAssertEqual(column(run, .containerDisk)?.details, [])
        XCTAssertEqual(run.steps[3].effectText, "Not started")
        XCTAssertEqual(run.summary.outcome, "3 of 4 steps done, 1 not run.")
        XCTAssertTrue(Receipt.text(run).contains("NOT RUN · Podman · Unused images · Not started\n  Cleanup was stopped before this step.\n  Planned, not executed:\n    sha256:1111\n    sha256:2222\n"))
    }

    func testAPartialBatchShowsTheMeasuredPartAndStepsWithoutReadings() {
        var run = exampleRun()
        run.steps[1].outcome = .partial(measured: nil, problems: ["batch 2 of 3: path is alive"])
        XCTAssertEqual(column(run, .mac)?.amount, "2.0 GB reduction", "only the measured part")
        XCTAssertEqual(column(run, .mac)?.note, "Only measured reductions are shown.")
        XCTAssertEqual(column(run, .mac)?.details, ["Predicted ≤ 5.5 GB for steps that ran", "1 step not re-measured"])
        XCTAssertEqual(run.steps[1].effectText, "Not re-measured · predicted ≤ 3.0 GB")
        XCTAssertNil(run.steps[1].scopeText, "no scope without a measurement")
        XCTAssertTrue(Receipt.text(run).contains("PARTLY DONE · Nix · Unused store paths · Not re-measured · predicted ≤ 3.0 GB\n  Problem: batch 2 of 3: path is alive\n  Commands run:"))

        run.steps[0].outcome = .done(measured: nil)
        XCTAssertEqual(column(run, .mac)?.amount, "Not re-measured")
        XCTAssertFalse(Receipt.text(run).contains("Measured after each step"))
        XCTAssertEqual(column(run, .mac)?.details, ["Predicted ≤ 5.5 GB for steps that ran"])
    }

    func testAMeasuredZeroIsNotMissingOrUnchanged() {
        var run = exampleRun()
        run.steps[0].outcome = .done(measured: 0)
        run.steps[1].outcome = .done(measured: 0)
        XCTAssertEqual(column(run, .mac)?.amount, "0 bytes measured reduction")
        XCTAssertEqual(run.steps[0].effectText, "0 bytes measured reduction · predicted 2.5 GB")
        XCTAssertFalse(Receipt.text(run).contains("unchanged"), "a clamped zero says nothing about usage")
        run.steps[1].outcome = .done(measured: nil)
        XCTAssertEqual(column(run, .mac)?.amount, "0 bytes measured reduction")
        XCTAssertEqual(column(run, .mac)?.details.last, "1 step not re-measured")
    }

    func testOppositeBoundsNeverMakeOneTotal() {
        var run = exampleRun()
        run.steps[0].step.item.reclaimable = .atLeast(2_500_000_000)
        XCTAssertEqual(run.steps[0].step.expectedText, "≥ 2.5 GB")
        XCTAssertEqual(column(run, .mac)?.details.first, "Predicted for steps that ran: mixed estimates")
        XCTAssertFalse(Receipt.text(run).contains("5.5 GB"), "no total across a lower and an upper bound")

        let owners = run.steps.map { r in Owner(id: String(r.step.id.prefix { $0 != "/" }), name: r.step.ownerName, kind: .developerTools, location: "", items: [r.step.item]) }
        let snapshot = Snapshot(date: started, scanDuration: 1, disk: DiskUsage(total: 100 * gb, free: 24 * gb, purgeable: 0, dataVolumeUsed: nil), owners: owners, coverage: [])
        let all = Set(run.steps.map(\.step.id))
        XCTAssertEqual(CleanupPlan(snapshot: snapshot, selected: all, picks: [:]).expectedText(.mac), "Mixed estimates", "the preview agrees")
        XCTAssertEqual(CleanupPlan(snapshot: snapshot, selected: all.subtracting(["go/goBuildCache"]), picks: [:]).expectedText(.mac), "≤ 3.0 GB")
        XCTAssertEqual(CleanupPlan(snapshot: snapshot, selected: all, picks: [:]).expectedText(.containerDisk), "12.5 GB")
    }

    func testEstimatedSizesKeepTheirMarker() {
        var run = exampleRun()
        run.steps[2].trashed[0].isEstimate = true
        XCTAssertEqual(column(run, .trash)?.amount, "≈ 8.0 GB moved")
        XCTAssertEqual(run.steps[2].effectText, "≈ 8.0 GB moved · predicted 8.0 GB")
        run.trashDeletions = [.init(date: started, deleted: [entry("a", 6 * gb, estimate: true)], refused: [])]
        XCTAssertEqual(run.trashDeletions[0].title, "Deleted later from the Trash · ≈ 6.0 GB")
        run.trashDeletions[0].deleted[0].bytes = 0
        XCTAssertEqual(run.trashDeletions[0].title, "Deleted later from the Trash · ≈ 0 bytes")
    }

    func testALaterDeletionIsItsOwnEventAndLeavesTheRunUnchanged() {
        var run = exampleRun()
        let before = run.summary
        // Measured again when deleted: the entry grew in the Trash. The run keeps what moved.
        var grown = run.steps[2].trashed[0]
        grown.bytes = 6_500_000_000
        let later = started.addingTimeInterval(3_600)
        run.trashDeletions.append(.init(date: later, deleted: [grown], refused: ["~/Example/b"], freeSpace: FreeSpace(before: 27 * gb, after: 33 * gb)))
        let d = run.trashDeletions[0]
        XCTAssertEqual(d.title, "Deleted later from the Trash · 6.5 GB")
        XCTAssertEqual(d.freeSpaceReadings.headline, "Free space on your Mac rose by 6.0 GB")
        XCTAssertEqual(d.freeSpaceReadings.readingsText, "27.0 GB before · 33.0 GB after")
        XCTAssertEqual(d.freeSpaceCaveat, "Other activity on this Mac affects free space. We can't tell how much of the change came from this deletion.")
        XCTAssertEqual(run.summary.remaining, "2.0 GB remaining in this record", "the refused entry stays on record, at its size when moved")

        var after = run.summary
        XCTAssertEqual(after.remaining, "2.0 GB remaining in this record")
        after.remaining = nil
        XCTAssertEqual(after, before, "the run's outcome, readings and destinations don't change")

        // A second deletion, of the refused entry, without readings.
        run.trashDeletions.append(.init(date: later.addingTimeInterval(60), deleted: [run.steps[2].trashed[1]], refused: [], freeSpace: FreeSpace(before: nil, after: 35 * gb)))
        XCTAssertEqual(run.summary.remaining, "0 bytes remaining in this record")
        after = run.summary
        after.remaining = nil
        XCTAssertEqual(after, before, "repeated deletions don't change the run either")
        XCTAssertEqual(column(run, .trash)?.amount, "8.0 GB moved", "original moves, not later sizes")
        XCTAssertEqual(run.trashDeletions[0].freeSpaceReadings.change, 6 * gb, "each event keeps its own pair")

        let text = Receipt.text(run)
        assertInOrder(text, [
            "Free space on your Mac rose by 3.0 GB\n24.0 GB before · 27.0 GB after\n",
            "Moved to the Trash: 8.0 GB moved\n",
            "DONE · Example · Cache · 8.0 GB moved",
            "Deleted later from the Trash · 6.5 GB\n  ", " · 1 item\n    ~/Example/a\n  Free space on your Mac rose by 6.0 GB\n  27.0 GB before · 33.0 GB after\n"
                + "  Other activity on this Mac affects free space. We can't tell how much of the change came from this deletion.\n"
                + "  Couldn't verify or finish deleting:\n    ~/Example/b\n",
            "Deleted later from the Trash · 2.0 GB\n  ", " · 1 item, including your picked files\n    ~/Example/b\n  Free space change wasn't measured\n  not measured before · 35.0 GB after\n",
            "\n0 bytes remaining in this record",
        ])
        XCTAssertFalse(text.contains("10.5 GB") || text.contains("14.5 GB"), "no sum of the run and its later deletions")
    }

    /// A refused entry may be one whose removal failed partway, so nothing claims it's intact.
    func testADeletionWithNothingConfirmedStaysOnRecord() {
        var run = exampleRun()
        let first = started.addingTimeInterval(3_600)
        run.trashDeletions = [.init(date: first, deleted: [], refused: ["~/Example/a", "~/Example/b"], freeSpace: FreeSpace(before: 27 * gb, after: 27 * gb))]
        XCTAssertEqual(run.trashDeletions[0].title, "No confirmed deletions from the Trash")
        XCTAssertEqual(run.summary.remaining, "8.0 GB remaining in this record")
        let refused = "  Couldn't verify or finish deleting:\n    ~/Example/a\n    ~/Example/b\n"
        assertInOrder(Receipt.text(run), ["No confirmed deletions from the Trash\n  \(first.formatted(date: .abbreviated, time: .shortened)) · 0 items\n"
                                          + "  Free space on your Mac was unchanged\n  27.0 GB before · 27.0 GB after\n", refused, "\n8.0 GB remaining in this record"])

        // A later event deletes one of them; the earlier event keeps its own evidence.
        run.trashDeletions.append(.init(date: first.addingTimeInterval(60), deleted: [run.steps[2].trashed[0]], refused: ["~/Example/b"]))
        XCTAssertEqual(run.trashDeletions.map(\.title), ["No confirmed deletions from the Trash", "Deleted later from the Trash · 6.0 GB"])
        XCTAssertEqual(run.summary.remaining, "2.0 GB remaining in this record")
        assertInOrder(Receipt.text(run), ["No confirmed deletions from the Trash\n", refused,
                                          "Deleted later from the Trash · 6.0 GB\n", " · 1 item\n    ~/Example/a\n",
                                          "  Couldn't verify or finish deleting:\n    ~/Example/b\n",
                                          "\n2.0 GB remaining in this record"])
        XCTAssertFalse(Receipt.text(run).contains("Nothing deleted"))
    }

    func testACompactCopySaysItsReceiptIsPartial() {
        var run = exampleRun()
        let targets = (1...300).map { "/nix/store/\(String(format: "%04d", $0))-example" }
        run.steps[1].step.approvedTargets = targets.map { Target($0) }
        let full = Receipt.text(run)
        XCTAssertTrue(full.contains("  Approved (300 items):\n"))
        XCTAssertEqual(targets.filter { full.contains("    \($0)\n") }.count, 300, "every approved target is listed")
        XCTAssertFalse(full.contains(Receipt.partialNote))
        run.isCompact = true
        assertInOrder(Receipt.text(run), [": 4 of 4 steps done.\n\(Receipt.partialNote)\nFree space on your Mac rose by 3.0 GB\n"])
    }
}
