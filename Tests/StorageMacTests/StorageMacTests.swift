import Darwin
import StorageCore
@testable import StorageMac
import XCTest

private let nixPathPrefix = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-"

/// Runs no tools: answers from a script, records every call.
final class FakeTools: ToolRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [(String) throws -> ToolOutput?]
    private var recorded: [(argv: [String], timeout: Duration)] = []
    var invocations: [(argv: [String], timeout: Duration)] { lock.withLock { recorded } }
    var calls: [String] { invocations.map { $0.argv.joined(separator: " ") } }
    let lookups = Events()

    /// An answer that throws stands for a tool that couldn't be started.
    init(_ answers: [(String) throws -> ToolOutput?] = []) { self.answers = answers }

    func isInstalled(_ tool: String) -> Bool { lookups.add(tool); return true }

    func run(_ tool: String, _ arguments: [String], timeout: Duration) async throws -> ToolOutput {
        let argv = [tool] + arguments
        return try lock.withLock {
            recorded.append((argv, timeout))
            let line = argv.joined(separator: " ")
            // Scripted answers can record an event. Evaluate each at most once.
            for answer in answers {
                if let output = try answer(line) { return output }
            }
            return ToolOutput(status: 0, stdout: "")
        }
    }
}

final class FileSizesTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "macstorage-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testAFolderLevelListsFoldersAndFilesWithTheirOwners() throws {
        let fm = FileManager.default
        let sub = dir.appending(path: "Projects"), protected = dir.appending(path: "Private"), empty = dir.appending(path: "Empty")
        for d in [sub, protected, empty] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        fm.createFile(atPath: sub.appending(path: "big.bin").path, contents: Data(repeating: 1, count: 1 << 20))
        fm.createFile(atPath: protected.appending(path: "secret.bin").path, contents: Data(repeating: 2, count: 1 << 20))
        fm.createFile(atPath: dir.appending(path: "notes.txt").path, contents: Data(repeating: 3, count: 64 << 10))
        try fm.createSymbolicLink(atPath: dir.appending(path: "link").path, withDestinationPath: sub.path)
        let item = Rules.item(Fact(.appLogs, onDisk: .bytes(1 << 20), targets: [], path: sub.path))
        let owners = [Owner(id: "logs", name: "Logs", kind: .system, location: "", items: [item])]
        let options = WalkOptions(excluding: [protected.path])

        XCTAssertEqual(Set(try XCTUnwrap(FolderAttribution.names(in: dir.path))), ["Projects", "Private", "Empty", "notes.txt", "link"])
        let folder = try XCTUnwrap(FolderAttribution.entry("Projects", in: dir.path, owners: owners, options))
        XCTAssertEqual(folder.isFolder, true)
        XCTAssertGreaterThanOrEqual(folder.bytes ?? 0, 1 << 20)
        XCTAssertEqual(folder.owners.map(\.ownerID), ["logs"])
        XCTAssertEqual(folder.kind, .system)
        let held = try XCTUnwrap(FolderAttribution.entry("big.bin", in: sub.path, owners: owners, options))
        XCTAssertEqual(held.owners.map(\.ownerID), ["logs"], "inside an owner's folder, the owner claims it")
        XCTAssertEqual(held.owners.first?.bytes, held.bytes)
        let broad = Owner(id: "broad", name: "Broad", kind: .apps, location: "", items: [Rules.item(Fact(.appCache, onDisk: .bytes(1 << 30), targets: [], path: dir.path))])
        let nested = try XCTUnwrap(FolderAttribution.entry("big.bin", in: sub.path, owners: [broad] + owners, options))
        XCTAssertEqual(nested.owners.map(\.ownerID), ["logs"], "the closest folder's owner, not the biggest")
        let file = try XCTUnwrap(FolderAttribution.entry("notes.txt", in: dir.path, owners: owners, options))
        XCTAssertEqual(file.isFolder, false, "a file can't be opened")
        XCTAssertEqual(file.kind, .personalFiles)
        let guarded = try XCTUnwrap(FolderAttribution.entry("Private", in: dir.path, owners: owners, options))
        XCTAssertNil(guarded.bytes, "a protected folder is listed without being read")
        XCTAssertNil(FolderAttribution.entry("Empty", in: dir.path, owners: owners, options), "nothing that takes no space")
        XCTAssertNil(FolderAttribution.entry("link", in: dir.path, owners: owners, options), "a symlink isn't followed")
        XCTAssertNil(FolderAttribution.names(in: dir.appending(path: "missing").path))

        // A folder that can't be read is kept, not dropped as empty.
        let locked = dir.appending(path: "Locked")
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        fm.createFile(atPath: locked.appending(path: "x.bin").path, contents: Data(repeating: 4, count: 1 << 20))
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let unreadable = try XCTUnwrap(FolderAttribution.entry("Locked", in: dir.path, owners: owners, options))
        XCTAssertTrue(unreadable.isPartial)
    }

    func testFolderSharesUseOneMatchingVMDiskAndKeepTheMeasuredChild() throws {
        let data = dir.appending(path: "Data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64 << 10).write(to: data.appending(path: "disk"))
        var vm = Owner(id: "vm", name: "Engine", kind: .developerTools, location: data.path, hostBytes: 4, items: [
            Rules.item(Fact(.dockerUnusedImages, onDisk: .bytes(6), path: data.path)),
            Rules.item(Fact(.dockerDiskSlack, onDisk: .bytes(1), path: data.path))
        ])
        let other = Owner(id: "other", name: "Other", kind: .apps, location: "", items: [
            Rules.item(Fact(.appCache, onDisk: .bytes(2), path: data.path + "/cache")),
            Rules.item(Fact(.appLogs, onDisk: .bytes(10), path: data.path + "2"))
        ])
        func shares() throws -> [OwnerShare] {
            try XCTUnwrap(FolderAttribution.entry("Data", in: dir.path, owners: [vm, other], WalkOptions())).owners
        }
        let cache = OwnerShare(ownerID: "other", bytes: 2)
        XCTAssertEqual(try shares(), [OwnerShare(ownerID: "vm", bytes: 4), cache])
        let disk = try XCTUnwrap(FolderAttribution.entry("disk", in: data.path, owners: [vm], WalkOptions()))
        XCTAssertEqual(disk.owners.first?.bytes, disk.bytes)
        vm.hostBytes = nil
        XCTAssertEqual(try shares(), [cache])
    }

    func testDownloadsListingFailureDiffersFromEmptyAndKeepsDocuments() async throws {
        for readable in [false, true] {
            let home = dir.appending(path: readable ? "empty" : "failed")
            let documents = home.appending(path: "Documents"), downloads = home.appending(path: "Downloads")
            try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 64 << 10).write(to: documents.appending(path: "notes"))
            if readable { try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true) }
            else { try Data().write(to: downloads) } // Exists, but cannot be listed.
            let result = await PersonalFilesProvider().scan(ScanContext(tools: FakeTools(), home: home.path, fullDiskAccess: true))
            let coverage = try XCTUnwrap(result.coverage.first)
            XCTAssertEqual(coverage.status, readable ? .measured : .failed)
            XCTAssertTrue(coverage.detail.contains("Downloads") && coverage.detail.contains("Documents"))
            XCTAssertEqual(result.owners.first { $0.id == "downloads" }?.onDiskMeasure, readable ? .bytes(0) : .notMeasured)
            XCTAssertEqual(result.owners.first { $0.id == "documents" }?.onDiskMeasure, FileSizes.measure(documents.path).onDisk)
        }
    }

    func testAFolderIsOnlyOpenedWhenItsRealAndAllowed() throws {
        let fm = FileManager.default
        let home = dir.appending(path: "home"), outside = dir.appending(path: "elsewhere/inner")
        for d in [home.appending(path: "Projects/app"), home.appending(path: "Downloads/zips"), outside] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        fm.createFile(atPath: home.appending(path: "notes.txt").path, contents: Data())
        try fm.createSymbolicLink(atPath: home.appending(path: "link").path, withDestinationPath: dir.appending(path: "elsewhere").path)
        let protected: Set<String> = [home.appending(path: "Downloads").path]
        func refusal(_ sub: String) -> FolderAttribution.Refusal? {
            FolderAttribution.refusal(home.path + "/" + sub, home: home.path, protected: protected)
        }
        XCTAssertNil(refusal("Projects"))
        XCTAssertNil(refusal("Projects/app"))
        XCTAssertEqual(refusal("notes.txt"), .notAFolder)
        XCTAssertEqual(refusal("link"), .notAFolder, "a link itself isn't a folder")
        XCTAssertEqual(refusal("link/inner"), .throughLink, "nothing is read through a link above it")
        XCTAssertEqual(refusal("Downloads"), .needsFullDiskAccess)
        XCTAssertEqual(refusal("Downloads/zips"), .needsFullDiskAccess, "inside a protected folder too")
        XCTAssertNil(FolderAttribution.refusal(home.path + "/Downloads", home: home.path, protected: []), "with Full Disk Access")
    }

    func testAClonesPrivateSizeIsZeroUntilItChanges() throws {
        let original = dir.appending(path: "a.bin").path, clone = dir.appending(path: "b.bin").path
        FileManager.default.createFile(atPath: original, contents: Data(repeating: 7, count: 4 << 20))
        XCTAssertEqual(clonefile(original, clone, 0), 0)
        let size = FileSizes.measure(dir.path)
        XCTAssertEqual(size.files, 2)
        XCTAssertGreaterThanOrEqual(size.allocated, 8 << 20, "allocated counts both copies in full")
        XCTAssertLessThan(size.privateBytes, 1 << 20, "neither copy owns its blocks yet")
        XCTAssertTrue(size.isComplete)
    }

    func testHardLinksCountOnce() throws {
        let a = dir.appending(path: "a").path
        FileManager.default.createFile(atPath: a, contents: Data(repeating: 1, count: 1 << 20))
        XCTAssertEqual(link(a, dir.appending(path: "b").path), 0)
        XCTAssertEqual(FileSizes.measure(dir.path).files, 1)
    }

    func testExcludedFoldersAreNeverEntered() throws {
        let secret = dir.appending(path: "Documents")
        try FileManager.default.createDirectory(at: secret, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: secret.appending(path: "x").path, contents: Data(repeating: 1, count: 100_000))
        let size = FileSizes.measure(dir.path, WalkOptions(excluding: [secret.path]))
        XCTAssertEqual(size.files, 0)
        XCTAssertEqual(FileSizes.children(of: dir.path, WalkOptions(excluding: [secret.path]))?.isEmpty, true)
    }

    func testGitCheckoutsCanBeSkipped() throws {
        let repo = dir.appending(path: "repo")
        try FileManager.default.createDirectory(at: repo.appending(path: ".git"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: repo.appending(path: "big").path, contents: Data(repeating: 1, count: 100_000))
        XCTAssertEqual(FileSizes.measure(dir.path, WalkOptions(skipGitCheckouts: true)).files, 0)
    }
}

func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}

final class Journal: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [RunRecord] = []
    func add(_ r: RunRecord) { lock.withLock { stored.append(r) } }
    var records: [RunRecord] { lock.withLock { stored } }
}

/// What happened, in order, across the executor's callbacks, tools and readings.
final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ event: String) { lock.withLock { stored.append(event) } }
    var all: [String] { lock.withLock { stored } }
}

/// Free-space readings from a script (nil once it runs out), each noted as "read".
final class Readings: @unchecked Sendable {
    private let lock = NSLock()
    private var script: [Int64?]
    private let events: Events

    init(_ script: [Int64?], events: Events = Events()) {
        self.script = script
        self.events = events
    }

    func read() -> Int64? {
        events.add("read")
        return lock.withLock { script.isEmpty ? nil : script.removeFirst() }
    }
}

final class CleanupSafetyTests: XCTestCase {
    var home: URL!

    override func setUpWithError() throws {
        // A stand-in home folder inside the real one, so moves go to the real Trash.
        home = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "macstorage-test-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    func step(_ targets: [Target], action: Action = .moveToTrash, kind: ItemKind = .appCache) -> CleanupStep {
        let item = Item(id: "o/test", kind: kind, name: "Test", onDisk: .bytes(1), reclaimable: .bytes(1), tier: .safe, explanation: "",
                        action: action, targets: targets)
        return CleanupStep(item: item, ownerName: "O", approvedTargets: targets, expectedBytes: 1, destination: action.destination ?? .mac)
    }

    func file(_ name: String) -> String {
        let path = home.appending(path: name).path
        FileManager.default.createFile(atPath: path, contents: Data(repeating: 2, count: 4_000))
        return path
    }

    /// Free space reads as unknown unless a test scripts it: no test depends on this Mac's disk.
    func executor(_ tools: FakeTools = FakeTools(), readings: Readings = Readings([])) -> CleanupExecutor {
        CleanupExecutor(tools: tools, home: home.path, availableCapacity: { readings.read() })
    }

    func testNothingOutsideTheHomeFolderIsMoved() async {
        let result = await executor().perform(step([Target("/etc/hosts"), Target(home.path + "/../../etc/hosts")]), previewTime: .now)
        XCTAssertEqual(result.outcome, .skipped(reason: "Nothing on the approved list was still as you reviewed it."))
        XCTAssertEqual(result.leftAlone, ["/etc/hosts: outside your home folder.", "\(home.path)/../../etc/hosts: outside your home folder."])
        XCTAssertTrue(FileManager.default.fileExists(atPath: "/etc/hosts"))
    }

    func testAChangedTargetIsLeftAloneWithoutStoppingTheStep() async throws {
        let kept = file("kept.log"), changed = file("changed.log")
        let scanned = try XCTUnwrap(FileSizes.identity(changed))
        FileManager.default.createFile(atPath: changed, contents: Data(repeating: 3, count: 9_000))   // rewritten since the scan
        let result = await executor().perform(step([Target(kept, identity: FileSizes.identity(kept)), Target(changed, identity: scanned)]), previewTime: .now)
        defer { result.trashed.forEach { try? FileManager.default.removeItem(atPath: $0.landed) } }
        XCTAssertTrue(result.outcome.isDone)
        XCTAssertFalse(result.outcome.stopsRun)
        XCTAssertEqual(result.trashed.map(\.original), [kept])
        XCTAssertEqual(result.leftAlone, ["\(changed): replaced or changed since the scan."])
    }

    func testAFolderThatGainedAnEntryIsStillTheSameFolder() async throws {
        let folder = home.appending(path: "DiagnosticReports")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let scanned = try XCTUnwrap(FileSizes.identity(folder.path))
        try await Task.sleep(for: .milliseconds(20))
        FileManager.default.createFile(atPath: folder.appending(path: "new.crash").path, contents: Data([1]))
        let result = await executor().perform(step([Target(folder.path, identity: scanned)]), previewTime: .now)
        defer { result.trashed.forEach { try? FileManager.default.removeItem(atPath: $0.landed) } }
        XCTAssertEqual(result.trashed.count, 1)
    }

    func testATargetWithoutAScanIdentityIsNotMoved() async {
        let path = file("unknown.bin")
        let result = await executor().perform(step([Target(path)]), previewTime: .now)
        XCTAssertTrue(result.trashed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testBuildOutputIsLeftAloneWhenItsCheckoutHasNewWork() async throws {
        let checkout = home.appending(path: "repo")
        try FileManager.default.createDirectory(at: checkout.appending(path: ".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: checkout.appending(path: "node_modules"), withIntermediateDirectories: true)
        let out = checkout.appending(path: "node_modules").path
        let tools = FakeTools([{ $0.contains("status") ? ToolOutput(status: 0, stdout: "## main...origin/main\n M index.js\n") : nil }])
        let result = await executor(tools).perform(step([Target(out, identity: FileSizes.identity(out))], kind: .gitBuildOutput), previewTime: .now)
        XCTAssertTrue(result.trashed.isEmpty)
        XCTAssertEqual(result.leftAlone, ["\(out): its checkout now has uncommitted or unpushed work."])
        XCTAssertTrue(FileManager.default.fileExists(atPath: out))
    }

    func testASymlinkedParentFolderCantLeadOutside() async throws {
        let outside = FileManager.default.temporaryDirectory.appending(path: "outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        FileManager.default.createFile(atPath: outside.appending(path: "victim").path, contents: Data([1]))
        try FileManager.default.createSymbolicLink(atPath: home.appending(path: "link").path, withDestinationPath: outside.path)
        let result = await executor().perform(step([Target(home.appending(path: "link/victim").path)]), previewTime: .now)
        XCTAssertFalse(result.outcome.didRun)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appending(path: "victim").path))
    }

    func testAFileReplacedSinceTheScanIsLeftAlone() async throws {
        let path = file("cache.bin")
        let scanned = try XCTUnwrap(FileSizes.identity(path))
        try FileManager.default.removeItem(atPath: path)
        _ = file("cache.bin")   // a different file at the same path
        let result = await executor().perform(step([Target(path, identity: scanned)]), previewTime: .now)
        XCTAssertFalse(result.outcome.didRun)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testMovedEntriesCanBeDeletedFromTheTrashButNotSwappedOnes() async throws {
        let a = file("a.tmp"), b = file("b.tmp")
        let result = await executor().perform(step([Target(a, identity: FileSizes.identity(a)), Target(b, identity: FileSizes.identity(b))]), previewTime: .now)
        XCTAssertEqual(result.trashed.count, 2)
        XCTAssertTrue(result.trashed.allSatisfy { $0.identity != nil })
        // Swap the second landed entry for a different file at the same path.
        let swapped = result.trashed[1].landed
        try FileManager.default.removeItem(atPath: swapped)
        FileManager.default.createFile(atPath: swapped, contents: Data([9]))
        defer { try? FileManager.default.removeItem(atPath: swapped) }
        let (deleted, refused) = CleanupExecutor.deleteFromTrash(result.trashed)
        XCTAssertEqual(deleted.map(\.original), [a])
        XCTAssertEqual(refused, [b])
        XCTAssertTrue(FileManager.default.fileExists(atPath: swapped))
    }

    func testATrashedFolderFinderTouchedCanStillBeDeleted() async throws {
        let folder = home.appending(path: "DerivedData-x")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = await executor().perform(step([Target(folder.path, identity: FileSizes.identity(folder.path))]), previewTime: .now)
        let entry = try XCTUnwrap(result.trashed.first)
        try await Task.sleep(for: .milliseconds(20))
        FileManager.default.createFile(atPath: entry.landed + "/.DS_Store", contents: Data([1]))
        XCTAssertEqual(CleanupExecutor.deleteFromTrash([entry]).deleted.count, 1)
    }

    func testPermanentDeletionReportsWhatTheFolderHoldsNow() async throws {
        let folder = home.appending(path: "Archive-x")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = await executor().perform(step([Target(folder.path, identity: FileSizes.identity(folder.path))]), previewTime: .now)
        var entry = try XCTUnwrap(result.trashed.first)
        entry.isEstimate = true   // as if the walk before the move had been incomplete
        FileManager.default.createFile(atPath: entry.landed + "/added", contents: Data(repeating: 1, count: 40_000))
        let deleted = try XCTUnwrap(CleanupExecutor.deleteFromTrash([entry]).deleted.first)
        XCTAssertGreaterThanOrEqual(deleted.bytes, 40_000)
        XCTAssertFalse(deleted.isEstimate)
    }

    func testTrashDeletionRefusesAnythingOutsideTheTrash() {
        let path = file("keep.tmp")
        let entry = TrashEntry(original: path, landed: path, identity: FileSizes.identity(path), bytes: 1, picked: false)
        XCTAssertEqual(CleanupExecutor.deleteFromTrash([entry]).refused, [path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func nixStep(_ targets: [Target]) -> CleanupStep {
        let item = Rules.item(Fact(.nixDeadPaths, onDisk: .bytes(1), targets: targets))
        return CleanupStep(item: item, ownerName: "Nix", approvedTargets: targets, expectedBytes: 1, destination: .mac)
    }

    func testStaleOrMismatchedNixApprovalsAreSkippedBeforeAnyToolRuns() async {
        let tools = FakeTools()
        let local = Command("nix-store", ["--store", "auto", "--delete"])
        let actions: [Action] = [
            .runOnTargets(Command("nix-store", ["--delete"]), .mac),
            .runOnTargets(Command("nix-store", ["--store", "other", "--delete"]), .mac),
            .runOnTargets(Command("nix-store", local.arguments + ["--ignore-liveness"]), .mac),
            .runOnTargets(Command("go", ["clean"]), .mac),
            .runOnTargets(local, .containerDisk), .runAfterRecheck(local, .mac), .none,
        ]
        let targets = [Target(nixPathPrefix + "approved")]
        var wrongDestination = nixStep(targets)
        wrongDestination.destination = .trash
        let mismatches = [
            wrongDestination, nixStep(targets + [Target("--store"), Target("other")]),
            step(targets, action: .runOnTargets(local, .mac), kind: .goBuildCache),
            step(targets, action: .runOnTargets(Command("./nix-store", ["--delete"]), .mac), kind: .goBuildCache),
        ]
        for old in actions.map({ step(targets, action: $0, kind: .nixDeadPaths) }) + mismatches {
            let result = await executor(tools).perform(old, previewTime: .now)
            XCTAssertEqual(result.step, old)
            XCTAssertEqual(result.outcome, .skipped(reason: Rules.nixRescanMessage))
            XCTAssertTrue(result.executed.isEmpty)
        }
        XCTAssertTrue(tools.calls.isEmpty)
        XCTAssertTrue(tools.lookups.all.isEmpty)
    }

    func testNixRequiresTheCompleteOrderedApprovalBeforeBatchOne() async {
        let targets = (0...500).map { Target(nixPathPrefix + "t\($0)") }
        let original = nixStep(targets)
        var incomplete = original
        incomplete.item.targetsComplete = false
        var rejected = [incomplete, nixStep([])]
        for tier in Tier.allCases where tier != .safe {
            var step = original
            step.item.tier = tier
            rejected.append(step)
        }
        let other = Target(nixPathPrefix + "other")
        let firstBatch = Array(targets.prefix(500))
        for changed in [[], firstBatch, firstBatch + [other], targets + [other], Array(targets.reversed())] {
            var step = original
            step.approvedTargets = changed
            rejected.append(step)
        }
        var changedBytes = original
        changedBytes.approvedTargets[500].bytes = 1
        rejected.append(changedBytes)
        // Swift considers the Kelvin sign and ASCII K equal, but the reviewed path bytes differ.
        var changedSpelling = nixStep([Target(nixPathPrefix + "\u{212A}")])
        changedSpelling.approvedTargets = [Target(nixPathPrefix + "K")]
        rejected.append(changedSpelling)
        for bad in [targets[0].id, "--ignore-liveness", "/Users/USER/result", "relative", nixPathPrefix + "pkg/bin",
                    nixPathPrefix + "pkg -> " + other.id, "/nix/store/short-name", nixPathPrefix + "pkg\n"] {
            rejected.append(nixStep(firstBatch + [Target(bad)]))
        }
        let tools = FakeTools()
        for step in rejected {
            let result = await executor(tools).perform(step, previewTime: .now)
            XCTAssertEqual(result.outcome, .skipped(reason: Rules.nixRescanMessage))
            XCTAssertTrue(result.executed.isEmpty)
        }
        XCTAssertTrue(tools.calls.isEmpty)
        XCTAssertTrue(tools.lookups.all.isEmpty)
    }

    func testDemoNixPreviewsRunInApprovedOrder() async throws {
        for (scan, count, batches) in [(Demo.snapshot(), 30_496, 61), (Demo.exampleSnapshot(), 3, 1)] {
            let item = try XCTUnwrap(scan.owner("nix")?.items.first { $0.kind == .nixDeadPaths })
            let plan = CleanupPlan(snapshot: scan, selected: [item.id], picks: [:], previewTime: scan.date)
            let step = try XCTUnwrap(plan.steps.first)
            XCTAssertEqual(step.approvedTargets.count, count)
            XCTAssertTrue(step.approvedTargets.elementsEqual(item.targets))

            let tools = FakeTools()
            let result = await executor(tools).perform(step, previewTime: plan.previewTime)
            XCTAssertTrue(result.outcome.isDone, "\(result.outcome)")
            XCTAssertEqual(tools.invocations.count, batches)
            for (index, call) in tools.invocations.enumerated() {
                let batch = step.approvedTargets.dropFirst(index * 500).prefix(500)
                XCTAssertTrue(call.argv.elementsEqual(["nix-store", "--store", "auto", "--delete"] + batch.map(\.id)), "Batch \(index + 1)")
            }
        }
    }

    func testAFailedBatchAfterEarlierOnesIsPartialAndKeepsWhatRan() async {
        let tools = FakeTools([{ $0.contains("t199 ") ? ToolOutput(status: 1, stdout: "", stderr: "error: path is alive") : nil }])
        let targets = (0..<700).reversed().map { Target(nixPathPrefix + "t\($0)") }
        let result = await executor(tools).perform(nixStep(targets), previewTime: .now)
        guard case .partial(_, let problems) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(problems, ["Batch 2 of 2: error: path is alive"])
        let prefix = ["nix-store", "--store", "auto", "--delete"]
        let first = prefix + targets.prefix(500).map(\.id), last = prefix + targets.dropFirst(500).map(\.id)
        XCTAssertEqual(tools.invocations.map(\.argv), [first, last])
        XCTAssertEqual(result.executed, [first.joined(separator: " "), last.joined(separator: " ") + "   [failed: error: path is alive]"])
    }

    func testAFailedFirstInvocationIsStillRecordedAsRun() async {
        let tools = FakeTools([{ $0.hasPrefix("nix-store") ? ToolOutput(status: 1, stdout: "", stderr: "error: cannot delete path 'b' since it is still alive") : nil }])
        let targets = [Target(nixPathPrefix + "a"), Target(nixPathPrefix + "b")]
        let result = await executor(tools).perform(nixStep(targets), previewTime: .now)
        guard case .failed(let error) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(error, "error: cannot delete path 'b' since it is still alive\nThe tool may have removed some targets before it failed. Scan again to see what's left.")
        XCTAssertEqual(result.executed, ["nix-store --store auto --delete \(targets[0].id) \(targets[1].id)   [failed: error: cannot delete path 'b' since it is still alive]"])
    }

    func testTheRunIsJournaledBeforeEachStep() async {
        let journal = Journal(), tools = FakeTools()
        let approved = nixStep([Target(nixPathPrefix + "x")])
        let run = await executor(tools).run(plan([approved]), stop: StopSignal(), journal: { journal.add($0); return true })
        XCTAssertEqual(journal.records.first?.steps.first?.outcome, .failed(error: CleanupExecutor.interrupted))
        XCTAssertEqual(journal.records.first?.steps.first?.step, approved)
        XCTAssertEqual(tools.calls, ["nix-store --store auto --delete \(nixPathPrefix)x"])
        XCTAssertEqual(run.steps.first?.executed, tools.calls)
    }

    func testNothingRunsWhenTheRecordCantBeSaved() async {
        let tools = FakeTools()
        let run = await executor(tools).run(plan([nixStep([Target(nixPathPrefix + "x")])]), stop: StopSignal(), journal: { _ in false })
        XCTAssertEqual(run.steps[0].outcome, .notRun(reason: CleanupExecutor.notJournaled))
        XCTAssertTrue(tools.calls.isEmpty)
    }

    // MARK: Free space

    func commandStep(_ id: String) -> CleanupStep {
        var s = step([Target(id)], action: .runOnTargets(Command("tool", ["--delete"]), .mac), kind: .goBuildCache)
        s.item.id = "o/" + id
        return s
    }

    func plan(_ steps: [CleanupStep]) -> CleanupPlan {
        let disk = DiskUsage(total: 100, free: 50, purgeable: 0, dataVolumeUsed: nil)
        let snapshot = Snapshot(date: Demo.scanDate, scanDuration: 0, disk: disk, owners: [], coverage: [])
        var plan = CleanupPlan(snapshot: snapshot, selected: [], picks: [:])
        plan.steps = steps
        return plan
    }

    /// Tools that note each command in `events`; one starting with `failing` fails.
    func logged(_ events: Events, failing: String? = nil) -> FakeTools {
        FakeTools([{ line in
            events.add(line)
            return failing.map { line.hasPrefix($0) } == true ? ToolOutput(status: 1, stdout: "", stderr: "boom") : nil
        }])
    }

    func testFreeSpaceIsReadBeforeTheFirstStepAndAfterTheLast() async {
        let events = Events(), journal = Journal()
        let run = await executor(logged(events), readings: Readings([24_000_000_000, 27_000_000_000], events: events))
            .run(plan([commandStep("a"), commandStep("b")]), stop: StopSignal(), journal: { events.add("journal"); journal.add($0); return true })
        XCTAssertEqual(events.all, ["read", "journal", "tool --delete a", "journal", "tool --delete b", "read"])
        XCTAssertEqual(run.freeSpace?.before, 24_000_000_000)
        XCTAssertEqual(run.freeSpace?.after, 27_000_000_000)
        XCTAssertEqual(journal.records.count, 2)
        XCTAssertTrue(journal.records.allSatisfy { $0.freeSpace?.before == 24_000_000_000 && $0.freeSpace?.after == nil },
                      "a journal has only the opening reading")
        XCTAssertEqual(run.steps.map(\.outcome), [.done(measured: nil), .done(measured: nil)])
    }

    func testAStoppedRunFinishesItsStepAndStillReadsFreeSpaceAfter() async {
        let events = Events(), stop = StopSignal()
        let run = await executor(logged(events), readings: Readings([5_000, 6_000], events: events))
            .run(plan([commandStep("a"), commandStep("b")]), stop: stop, progress: { _, outcome in if outcome != nil { stop.stop() } },
                 journal: { _ in events.add("journal"); return true })
        XCTAssertEqual(events.all, ["read", "journal", "tool --delete a", "read"])
        XCTAssertEqual(run.steps.map(\.outcome), [.done(measured: nil), .notRun(reason: "Cleanup was stopped before this step.")])
        XCTAssertEqual(run.freeSpace?.before, 5_000)
        XCTAssertEqual(run.freeSpace?.after, 6_000)
    }

    func testARunStoppedBeforeItStartsStillHasBothReadings() async {
        let events = Events(), stop = StopSignal()
        stop.stop()
        let run = await executor(logged(events), readings: Readings([5_000, 5_000], events: events))
            .run(plan([commandStep("a")]), stop: stop, journal: { _ in events.add("journal"); return true })
        XCTAssertEqual(events.all, ["read", "read"])
        XCTAssertEqual(run.steps.map(\.outcome), [.notRun(reason: "Cleanup was stopped before this step.")])
        XCTAssertEqual(run.freeSpace?.before, 5_000)
        XCTAssertEqual(run.freeSpace?.after, 5_000)
    }

    func testAFailedStepStillLeavesBothReadings() async {
        let events = Events()
        let run = await executor(logged(events, failing: "tool --delete a"), readings: Readings([5_000, 4_000], events: events))
            .run(plan([commandStep("a"), commandStep("b")]), stop: StopSignal(), journal: { _ in events.add("journal"); return true })
        XCTAssertEqual(events.all, ["read", "journal", "tool --delete a", "read"])
        XCTAssertEqual(run.steps.map(\.outcome), [.failed(error: "boom"), .notRun(reason: "Not started because an earlier step failed or only partly succeeded.")])
        XCTAssertEqual(run.freeSpace?.before, 5_000)
        XCTAssertEqual(run.freeSpace?.after, 4_000)
    }

    func testASkippedStepAndTheStepsAfterItRunBetweenTheReadings() async {
        let events = Events()
        let run = await executor(logged(events), readings: Readings([5_000, 6_000], events: events))
            .run(plan([step([Target("/etc/hosts")]), commandStep("b")]), stop: StopSignal(), journal: { _ in events.add("journal"); return true })
        XCTAssertEqual(events.all, ["read", "journal", "journal", "tool --delete b", "read"])
        XCTAssertEqual(run.steps.map(\.outcome), [.skipped(reason: "Nothing on the approved list was still as you reviewed it."), .done(measured: nil)])
        XCTAssertEqual(run.steps[0].leftAlone, ["/etc/hosts: outside your home folder."])
        XCTAssertTrue(FileManager.default.fileExists(atPath: "/etc/hosts"))
        XCTAssertEqual(run.freeSpace?.after, 6_000)
    }

    func testARefusedJournalChangesNothingAndStillLeavesBothReadings() async {
        let events = Events(), tools = logged(events)
        let kept = file("kept.log")
        let run = await executor(tools, readings: Readings([7_000, 7_000], events: events))
            .run(plan([step([Target(kept, identity: FileSizes.identity(kept))]), commandStep("b")]), stop: StopSignal(),
                 journal: { _ in events.add("journal refused"); return false })
        defer { run.steps.flatMap(\.trashed).forEach { try? FileManager.default.removeItem(atPath: $0.landed) } }
        XCTAssertEqual(events.all, ["read", "journal refused", "read"])
        XCTAssertTrue(tools.calls.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept), "nothing was moved to the Trash")
        XCTAssertEqual(run.steps.map(\.outcome), [.notRun(reason: CleanupExecutor.notJournaled), .notRun(reason: CleanupExecutor.notJournaled)])
        XCTAssertTrue(run.steps.allSatisfy { $0.trashed.isEmpty && $0.executed.isEmpty })
        XCTAssertEqual(run.freeSpace?.before, 7_000)
        XCTAssertEqual(run.freeSpace?.after, 7_000)
    }

    func testAFailedReadingStaysMissingAndAZeroReadingIsKept() async {
        let journal = Journal()
        let run = await executor(readings: Readings([nil, 0])).run(plan([commandStep("a")]), stop: StopSignal(), journal: { journal.add($0); return true })
        XCTAssertNotNil(run.freeSpace, "a run that tried to read has its pair, unlike a record from before readings")
        XCTAssertNil(run.freeSpace?.before)
        XCTAssertEqual(run.freeSpace?.after, 0)
        XCTAssertNotNil(journal.records.first?.freeSpace)
        XCTAssertNil(journal.records.first?.freeSpace?.before)
    }

    func testAnInterruptedRunIsRecoveredWithOnlyItsOpeningReading() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "macstorage-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = HistoryStore(folder: folder)
        // As if the app quit during the last step: only the journal reached disk.
        let finished = await executor(readings: Readings([24_000_000_000, 27_000_000_000]))
            .run(plan([commandStep("a"), commandStep("b")]), stop: StopSignal(), journal: { (try? store.journal($0)) != nil })
        let recovered = try XCTUnwrap(store.recoverJournaledRuns().first)
        XCTAssertEqual(recovered.id, finished.id)
        XCTAssertEqual(recovered.steps.map(\.outcome), [.done(measured: nil), .failed(error: CleanupExecutor.interrupted)])
        XCTAssertEqual(recovered.freeSpace?.before, 24_000_000_000)
        XCTAssertNil(recovered.freeSpace?.after, "no end reading for a run that didn't end")
        XCTAssertEqual(store.loadHistory().runs.first?.freeSpace, recovered.freeSpace)
        XCTAssertTrue(Receipt.text(recovered).contains(" · execution unknown:\n    b\n"))
        XCTAssertFalse(Receipt.text(recovered).contains("Planned, not executed"))
    }

    func testAConfirmedDeletionIsReadJustBeforeAndJustAfterDeleting() async throws {
        let path = file("old.log")
        let moved = await executor().perform(step([Target(path, identity: FileSizes.identity(path))]), previewTime: .now)
        let entry = try XCTUnwrap(moved.trashed.first)
        defer { try? FileManager.default.removeItem(atPath: entry.landed) }
        let events = Events(), readings = Readings([10_000, 16_000], events: events)
        let deletion = CleanupExecutor.confirmedTrashDeletion([entry]) {
            events.add(FileManager.default.fileExists(atPath: entry.landed) ? "in the Trash" : "deleted")
            return readings.read()
        }
        XCTAssertEqual(events.all, ["in the Trash", "read", "deleted", "read"])
        XCTAssertEqual(deletion.deleted.map(\.original), [path])
        XCTAssertTrue(deletion.refused.isEmpty)
        XCTAssertEqual(deletion.freeSpace?.before, 10_000)
        XCTAssertEqual(deletion.freeSpace?.after, 16_000)
    }

    func testARefusedDeletionStillHasItsOwnReadings() {
        let path = file("keep.tmp")
        let entry = TrashEntry(original: path, landed: path, identity: FileSizes.identity(path), bytes: 1, picked: false)
        let readings = Readings([nil, 3_000])
        let deletion = CleanupExecutor.confirmedTrashDeletion([entry], availableCapacity: { readings.read() })
        XCTAssertEqual(deletion.refused, [path])
        XCTAssertTrue(deletion.deleted.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertNotNil(deletion.freeSpace)
        XCTAssertNil(deletion.freeSpace?.before)
        XCTAssertEqual(deletion.freeSpace?.after, 3_000)
    }

    // MARK: Docker binding

    func dockerImagesStep(_ targets: [Target]) -> CleanupStep {
        // The action as the rules build it.
        var s = step(targets, action: Rules.item(Fact(.dockerUnusedImages, onDisk: .bytes(1), targets: targets, root: "c")).action, kind: .dockerUnusedImages)
        s.item.scopeGuard = .dockerEngine(id: "ENGINE1")
        return s
    }

    func dockerTools(engine: String, images: String) -> FakeTools {
        FakeTools([
            { $0.contains(" info ") ? ToolOutput(status: 0, stdout: engine + "\n") : nil },
            { $0.contains("image inspect") ? ToolOutput(status: 0, stdout: images) : nil },
        ])
    }

    func testARetaggedImageIsNotRemoved() async {
        let tools = dockerTools(engine: "ENGINE1", images: "sha256:new\n")
        let result = await executor(tools).perform(dockerImagesStep([Target("app:latest", fingerprint: "sha256:old")]), previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains { $0.contains("image rm") })
    }

    func testAContextPointingAtAnotherEngineIsRefused() async {
        let tools = dockerTools(engine: "ENGINE2", images: "sha256:old\n")
        let result = await executor(tools).perform(dockerImagesStep([Target("app:latest", fingerprint: "sha256:old")]), previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains { $0.contains("image rm") })
    }

    func testUnchangedImagesAreRemovedByTheApprovedRefs() async {
        let tools = dockerTools(engine: "ENGINE1", images: "sha256:a\nsha256:b\n")
        let result = await executor(tools).perform(dockerImagesStep([Target("app:1", fingerprint: "sha256:a"), Target("app:2", fingerprint: "sha256:b")]), previewTime: .now)
        XCTAssertTrue(result.outcome.isDone)
        XCTAssertTrue(tools.calls.contains("docker --context c image rm --no-prune app:1 app:2"), "\(tools.calls)")
    }

    /// Runs a step removing `targets`, while usage across all of the engine's images falls
    /// from 8 GB to 7 GB whatever the removal does.
    func removeImages(_ targets: [Target], rm: @escaping (String) throws -> ToolOutput?) async -> RunRecord {
        var usage = ["8GB", "7GB"]
        let tools = FakeTools([
            { $0.contains(" info ") ? ToolOutput(status: 0, stdout: "ENGINE1\n") : nil },
            // Each ref still names the image the scan saw: here, the ref itself.
            { $0.contains("image inspect") ? ToolOutput(status: 0, stdout: $0.split(separator: " ").dropFirst(7).joined(separator: "\n")) : nil },
            { $0.contains("system df") ? ToolOutput(status: 0, stdout: #"{"Type":"Images","Size":"\#(usage.removeFirst())"}"#) : nil },
            { $0.contains("image rm") ? try rm($0) : nil },
        ])
        return await executor(tools).run(plan([dockerImagesStep(targets)]), stop: StopSignal())
    }

    func testAFailedRemovalStaysFailedThoughEngineUsageFell() async {
        let images = [Target("app:1", fingerprint: "app:1"), Target("app:2", fingerprint: "app:2")]
        let inUse = ToolOutput(status: 1, stdout: "", stderr: "Image is in use")
        let neverStarted = await removeImages(images) { _ in throw ShellError.toolNotFound("docker") }
        XCTAssertEqual(neverStarted.steps[0].outcome, .failed(error: "docker isn't installed or couldn't be found."), "no removals implied")
        XCTAssertEqual(neverStarted.steps[0].executed, [])
        let refused = await removeImages(images) { _ in inUse }
        XCTAssertEqual(refused.steps[0].outcome, .failedWithPossibleRemovals("Image is in use"))
        XCTAssertEqual(refused.steps[0].executed, ["docker --context c image rm --no-prune app:1 app:2   [failed: Image is in use]"])
        let refusedOne = await removeImages([images[0]]) { _ in inUse }
        XCTAssertEqual(refusedOne.steps[0].outcome, .failed(error: "Image is in use"))
        for run in [neverStarted, refused, refusedOne] {
            XCTAssertEqual(run.summary.columns.map(\.amount), ["Failed · effect unknown"])
            XCTAssertEqual(CleanupState(runs: [run], after: .distantPast), CleanupState(), "not marked cleaned")
        }

        // Success, or a failure after an earlier batch succeeded, keeps the measurement.
        let done = await removeImages(images) { _ in nil }
        XCTAssertEqual(done.steps[0].outcome, .done(measured: 1_000_000_000))
        XCTAssertEqual(CleanupState(runs: [done], after: .distantPast).cleaned.keys.sorted(), ["o/test"])
        let many = (0...500).map { Target("i\($0)", fingerprint: "i\($0)") }
        let partial = await removeImages(many) { $0.hasSuffix(" i500") ? inUse : nil }
        XCTAssertEqual(partial.steps[0].outcome, .partial(measured: 1_000_000_000, problems: ["Batch 2 of 2: Image is in use"]))
        XCTAssertEqual(partial.summary.columns.map(\.amount), ["1.0 GB reduction"])
        XCTAssertEqual(CleanupState(runs: [partial], after: .distantPast).partlyCleaned.keys.sorted(), ["o/test"])
    }

    func testImageRefsCarryTheirImageID() {
        let refs = DockerProvider.imageRefs([["Repository": "app", "Tag": "1", "ID": "sha256:a", "Size": "1GB"],
                                             ["Repository": "<none>", "Tag": "<none>", "ID": "sha256:b", "Size": "2GB"]])
        XCTAssertEqual(refs.map(\.id), ["app:1", "sha256:b"])
        XCTAssertEqual(refs.map(\.fingerprint), ["sha256:a", "sha256:b"])
    }

    // MARK: Podman

    func podmanImagesStep(_ targets: [Target]) -> CleanupStep {
        var s = step(targets, action: Rules.item(Fact(.podmanUnusedImages, onDisk: .bytes(1), targets: targets, root: "dev")).action, kind: .podmanUnusedImages)
        s.item.scopeGuard = .podmanConnection(uri: "ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock", machine: "dev")
        return s
    }

    func podmanTools(uri: String, images: String) -> FakeTools {
        FakeTools([
            { $0.contains("connection list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","URI":"\#(uri)","IsMachine":true}]"#) : nil },
            { $0.contains("machine list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","Running":true,"VMType":"libkrun","Port":50000,"RemoteUsername":"core"}]"#) : nil },
            { $0.contains(" info ") ? ToolOutput(status: 0, stdout: "localhost\n") : nil },
            { $0.contains("image inspect") ? ToolOutput(status: 0, stdout: images) : nil },
        ])
    }

    func testPodmanImagesAreRemovedThroughTheirConnection() async {
        let tools = podmanTools(uri: "ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock", images: "aaa\n")
        let result = await executor(tools).perform(podmanImagesStep([Target("localhost/app:1", fingerprint: "aaa")]), previewTime: .now)
        XCTAssertTrue(result.outcome.isDone, "\(result.outcome)")
        XCTAssertTrue(tools.calls.contains("podman --connection dev image rm --no-prune localhost/app:1"), "\(tools.calls)")
    }

    func testAPodmanConnectionPointingElsewhereIsRefused() async {
        let tools = podmanTools(uri: "ssh://core@127.0.0.1:60000/run/user/501/podman/podman.sock", images: "aaa\n")
        let result = await executor(tools).perform(podmanImagesStep([Target("localhost/app:1", fingerprint: "aaa")]), previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains { $0.contains("image rm") })
    }

    func testAMachineWhosePortChangedIsRefused() async {
        // Same connection address, but the machine now listens elsewhere: it's another VM.
        let tools = FakeTools([
            { $0.contains("connection list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","URI":"ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock","IsMachine":true}]"#) : nil },
            { $0.contains("machine list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","Running":true,"Port":50123,"RemoteUsername":"core"}]"#) : nil },
            { $0.contains("image inspect") ? ToolOutput(status: 0, stdout: "aaa\n") : nil },
        ])
        let result = await executor(tools).perform(podmanImagesStep([Target("localhost/app:1", fingerprint: "aaa")]), previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains { $0.contains("image rm") })
    }

    func testARetaggedPodmanImageIsNotRemoved() async {
        let tools = podmanTools(uri: "ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock", images: "bbb\n")
        let result = await executor(tools).perform(podmanImagesStep([Target("localhost/app:1", fingerprint: "aaa")]), previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains { $0.contains("image rm") })
    }

    func testAPodmanMachineIsMeasuredThroughItsConnection() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "podman-home-\(UUID().uuidString)")
        let machines = home.appending(path: ".local/share/containers/podman/machine/applehv")
        try FileManager.default.createDirectory(at: machines, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        FileManager.default.createFile(atPath: machines.appending(path: "dev-arm64.raw").path, contents: Data(repeating: 1, count: 1 << 20))
        FileManager.default.createFile(atPath: machines.appending(path: "dev-2-arm64.raw").path, contents: Data(repeating: 1, count: 2 << 20))
        let tools = FakeTools([
            { $0.hasSuffix("machine list --all-providers --format json") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev*","Running":true,"VMType":"applehv","Port":50000,"RemoteUsername":"core"},{"Name":"dev-2","Running":false,"VMType":"applehv","Port":50001,"RemoteUsername":"core"}]"#) : nil },
            { $0.contains("connection list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","URI":"ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock","IsMachine":true},{"Name":"dev-root","URI":"ssh://root@127.0.0.1:50000/run/podman/podman.sock","IsMachine":true},{"Name":"dev-2","URI":"ssh://core@127.0.0.1:50001/run/user/501/podman/podman.sock","IsMachine":true}]"#) : nil },
            { $0.hasPrefix("podman --connection dev system df") ? ToolOutput(status: 0, stdout: [
                #"{"Type":"Images","TotalCount":3,"Active":1,"RawSize":3000,"RawReclaimable":2000}"#,
                #"{"Type":"Containers","TotalCount":2,"Active":1,"RawSize":100,"RawReclaimable":50}"#,
                #"{"Type":"Local Volumes","TotalCount":1,"Active":0,"RawSize":10,"RawReclaimable":10}"#,
            ].joined(separator: "\n")) : nil },
            { $0.hasPrefix("podman --connection dev images") ? ToolOutput(status: 0, stdout: [
                #"{"repository":"localhost/app","tag":"1","Id":"aaa","Size":1000,"Containers":0}"#,
                #"{"repository":"localhost/app","tag":"latest","Id":"aaa","Size":1000,"Containers":0}"#,
                #"{"repository":"<none>","tag":"<none>","Id":"bbb","Size":1500,"Containers":0}"#,
                #"{"repository":"docker.io/library/db","tag":"16","Id":"ccc","Size":500,"Containers":1}"#,
            ].joined(separator: "\n")) : nil },
            { $0.hasPrefix("podman --connection dev ps") ? ToolOutput(status: 0, stdout: "web\trunning\nold-job\texited\n") : nil },
            { $0.hasPrefix("podman --connection dev volume") ? ToolOutput(status: 0, stdout: "scratch\n") : nil },
            // The rootful store is empty: nothing from it is shown.
            { $0.hasPrefix("podman --connection dev-root system df") ? ToolOutput(status: 0, stdout: ["Images", "Containers", "Local Volumes"]
                .map { #"{"Type":"\#($0)","TotalCount":0,"Active":0,"RawSize":0,"RawReclaimable":0}"# }.joined(separator: "\n")) : nil },
        ])
        let result = await PodmanProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: true))
        let running = try XCTUnwrap(result.owners.first { $0.id == "podman:dev" })
        XCTAssertEqual(running.name, "Podman (dev)")
        XCTAssertEqual(running.location, "~/.local/share/containers/podman/machine/applehv")
        XCTAssertGreaterThanOrEqual(running.hostBytes ?? 0, 1 << 20, "its own disk, not dev-2's")
        XCTAssertLessThan(running.hostBytes ?? 0, 2 << 20)
        let images = try XCTUnwrap(running.items.first { $0.kind == .podmanUnusedImages })
        XCTAssertEqual(images.targets.map(\.id), ["localhost/app:1", "localhost/app:latest", "bbb"])
        XCTAssertEqual(images.targets.map(\.fingerprint), ["aaa", "aaa", "bbb"])
        XCTAssertEqual(images.reclaimable, .bytes(2000), "capped at what Podman says is reclaimable")
        XCTAssertEqual(images.scopeGuard, .podmanConnection(uri: "ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock", machine: "dev"))
        XCTAssertEqual(running.items.first { $0.kind == .podmanStoppedContainers }?.targets.map(\.id), ["old-job"])
        XCTAssertEqual(running.items.first { $0.kind == .podmanUnusedVolumes }?.targets.map(\.id), ["scratch"])
        XCTAssertFalse(running.items.contains { $0.name.contains("rootful") })
        XCTAssertEqual(result.coverage.first { $0.area == "Podman (dev)" }?.detail, "Running; measured through dev and dev-root.")
        let stopped = try XCTUnwrap(result.owners.first { $0.id == "podman:dev-2" })
        XCTAssertEqual(stopped.items.map(\.kind), [.podmanVMDisk])
        XCTAssertFalse(tools.calls.contains { $0.contains("dev-2 ") && !$0.contains("connection list") }, "a stopped machine is never asked")
        XCTAssertFalse(tools.calls.contains { $0.contains("machine start") })
    }

    func testAConnectionMustLeadToItsOwnMachine() {
        let machine = ["Name": "dev", "Port": "50000", "RemoteUsername": "core"]
        let rootless = ["URI": "ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock", "IsMachine": "true"]
        XCTAssertNotNil(PodmanProvider.machineURI(rootless, of: machine, rootful: false))
        XCTAssertNil(PodmanProvider.machineURI(["URI": "ssh://core@127.0.0.1:50999/run/user/501/podman/podman.sock"], of: machine, rootful: false), "another local VM")
        XCTAssertNil(PodmanProvider.machineURI(rootless, of: machine, rootful: true), "the rootful connection logs in as root")
        XCTAssertNotNil(PodmanProvider.machineURI(["URI": "ssh://root@localhost:50000/run/podman/podman.sock"], of: machine, rootful: true))
        XCTAssertEqual(PodmanProvider.destination("ssh://core@localhost:50000/run/x.sock"), PodmanProvider.destination("ssh://core@127.0.0.1:50000/run/x.sock"))
        XCTAssertNil(PodmanProvider.machineURI(rootless, of: ["Name": "dev"], rootful: false), "no port to compare: nothing is asked")
    }

    func testOlderPodmanShowsOtherProvidersDisksAsFiles() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "podman-home-\(UUID().uuidString)")
        let machine = home.appending(path: ".local/share/containers/podman/machine")
        for type in ["applehv", "qemu"] { try FileManager.default.createDirectory(at: machine.appending(path: type), withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: home) }
        FileManager.default.createFile(atPath: machine.appending(path: "applehv/dev-arm64.raw").path, contents: Data(repeating: 1, count: 1 << 20))
        // Past the 100 MB a stray image file stays under.
        FileManager.default.createFile(atPath: machine.appending(path: "qemu/old_fedora-coreos-39.qcow2").path, contents: Data(repeating: 1, count: 110 << 20))
        FileManager.default.createFile(atPath: machine.appending(path: "qemu/stray.img").path, contents: Data(repeating: 1, count: 1 << 20))
        let tools = FakeTools([
            { $0.contains("--all-providers") ? ToolOutput(status: 125, stdout: "", stderr: "unknown flag") : nil },
            { $0.contains("machine list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","Running":false,"VMType":"applehv"}]"#) : nil },
        ])
        let result = await PodmanProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: true))
        XCTAssertEqual(Set(result.owners.map(\.name)), ["Podman (dev)", "Unlisted Podman machine disk (qemu)"])
        XCTAssertTrue(result.coverage.contains { $0.area == "Podman (other providers)" })
    }

    func testOnlyConnectionsToAMachineOnThisMacAreAsked() {
        XCTAssertNotNil(PodmanProvider.localMachineURI(["URI": "ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock", "IsMachine": "true"]))
        XCTAssertNil(PodmanProvider.localMachineURI(["URI": "unix:///var/folders/x/podman/dev-api.sock"]), "a socket can't be tied to a machine")
        XCTAssertNil(PodmanProvider.localMachineURI(["URI": "ssh://core@build.example.com:22/run/podman/podman.sock", "IsMachine": "false"]))
        XCTAssertNil(PodmanProvider.localMachineURI(["URI": "ssh://core@build.example.com:22/run/podman/podman.sock"]), "same name, another host")
        XCTAssertNil(PodmanProvider.localMachineURI(["URI": "ssh://core@127.0.0.1:50000/run/podman.sock", "IsMachine": "false"]))
    }

    func testARootfulConnectionAliasingTheRootlessOneIsAskedOnce() async throws {
        let uri = "ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock"
        let tools = FakeTools([
            { $0.contains("machine list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","Running":true,"VMType":"applehv","Port":50000,"RemoteUsername":"core"}]"#) : nil },
            { $0.contains("connection list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","URI":"\#(uri)","IsMachine":true},{"Name":"dev-root","URI":"\#(uri)","IsMachine":true}]"#) : nil },
            { $0.contains(" system df") ? ToolOutput(status: 0, stdout: #"{"Type":"Images","TotalCount":1,"Active":0,"RawSize":100,"RawReclaimable":100}"#) : nil },
        ])
        _ = await PodmanProvider().scan(ScanContext(tools: tools, home: NSTemporaryDirectory(), fullDiskAccess: true))
        XCTAssertFalse(tools.calls.contains { $0.contains("--connection dev-root") }, "the same store isn't counted twice")
    }

    /// A running machine "dev" with one disk file, answering through `answers`.
    func podmanMachine(_ answers: [(String) -> ToolOutput?], listAllProviders: Bool = true, connectionsFirst: Bool = false) async throws -> (ProviderResult, FakeTools) {
        let home = FileManager.default.temporaryDirectory.appending(path: "podman-home-\(UUID().uuidString)")
        let folder = home.appending(path: ".local/share/containers/podman/machine/libkrun")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        FileManager.default.createFile(atPath: folder.appending(path: "dev-arm64.raw").path, contents: Data(repeating: 1, count: 1 << 20))
        let machines = #"[{"Name":"dev","Running":true,"VMType":"libkrun","Port":50000,"RemoteUsername":"core"}]"#
        let tools = FakeTools((connectionsFirst ? answers : []) + [
            { $0.contains("machine list --all-providers") ? (listAllProviders ? ToolOutput(status: 0, stdout: machines) : ToolOutput(status: 125, stdout: "", stderr: "unknown flag")) : nil },
            { $0.contains("machine list --format") ? ToolOutput(status: 0, stdout: machines) : nil },
            { $0.contains("connection list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","URI":"ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock","IsMachine":true},{"Name":"dev-root","URI":"ssh://root@127.0.0.1:50000/run/podman/podman.sock","IsMachine":true}]"#) : nil },
        ] + (connectionsFirst ? [] : answers))
        return (await PodmanProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: true)), tools)
    }

    func testOlderPodmanIsListedWithoutAllProviders() async throws {
        let (result, tools) = try await podmanMachine([], listAllProviders: false)
        XCTAssertTrue(tools.calls.contains("podman machine list --format json"))
        XCTAssertNotNil(result.owners.first { $0.id == "podman:dev" })
    }

    func testARootfulStoreWithSomethingInItIsShown() async throws {
        let (result, _) = try await podmanMachine([
            { $0.hasPrefix("podman --connection dev-root volume") ? ToolOutput(status: 0, stdout: "rootdata\n") : nil },
        ])
        let volumes = result.owners.first?.items.filter { $0.kind == .podmanUnusedVolumes } ?? []
        XCTAssertEqual(volumes.map(\.name).sorted(), ["Volumes no container uses", "Volumes no container uses (rootful)"], "a 0-byte volume still counts")
        XCTAssertEqual(volumes.first { $0.name.hasSuffix("(rootful)") }?.targets.map(\.id), ["rootdata"])
    }

    func testAMachineThatDoesntAnswerShowsOnlyItsDisk() async throws {
        let (result, _) = try await podmanMachine([{ $0.contains(" system df") ? ToolOutput(status: 125, stdout: "", stderr: "connection refused") : nil }])
        let owner = try XCTUnwrap(result.owners.first)
        XCTAssertEqual(owner.items.map(\.kind), [.podmanVMDisk], "not the whole disk as VM overhead")
        XCTAssertTrue(owner.items.first?.path?.hasSuffix("/dev-arm64.raw") == true, "its own disk file")
        let coverage = try XCTUnwrap(result.coverage.first)
        XCTAssertEqual(coverage.status, .failed)
        XCTAssertTrue(coverage.detail.contains("didn't answer"), coverage.detail)
    }

    func testARunningMachineWithoutALocalConnectionShowsOnlyItsDisk() async throws {
        let (result, tools) = try await podmanMachine([
            { $0.contains("connection list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","URI":"ssh://core@build.example.com:22/run/podman/podman.sock"}]"#) : nil },
        ], connectionsFirst: true)
        XCTAssertEqual(result.owners.first?.items.map(\.kind), [.podmanVMDisk])
        XCTAssertEqual(result.coverage.first?.detail, "Running, but Podman has no connection to it on this Mac. Only its VM disk file was measured.")
        XCTAssertFalse(tools.calls.contains { $0.contains("--connection") }, "a remote host is never asked")
    }

    func testAStoreThatDidntAnswerIsntCountedAsOverhead() async throws {
        let (result, _) = try await podmanMachine([
            { $0.hasPrefix("podman --connection dev system df") ? ToolOutput(status: 125, stdout: "", stderr: "timeout") : nil },
            { $0.hasPrefix("podman --connection dev-root volume") ? ToolOutput(status: 0, stdout: "rootdata\n") : nil },
        ])
        let kinds = result.owners.first?.items.map(\.kind) ?? []
        XCTAssertTrue(kinds.contains(.podmanUnusedVolumes), "the rootful store answered")
        XCTAssertFalse(kinds.contains(.dockerDiskSlack), "the rootless store's size is unknown, so nothing is called overhead")
    }

    func testAStoreThatCantBeAskedIsntCountedAsOverhead() async throws {
        let (result, tools) = try await podmanMachine([
            { $0.contains("connection list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","URI":"ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock","IsMachine":true},{"Name":"dev-root","URI":"ssh://root@127.0.0.1:50999/run/podman/podman.sock","IsMachine":true}]"#) : nil },
            { $0.hasPrefix("podman --connection dev system df") ? ToolOutput(status: 0, stdout: #"{"Type":"Images","TotalCount":1,"Active":0,"RawSize":1000,"RawReclaimable":1000}"#) : nil },
        ], connectionsFirst: true)
        XCTAssertFalse(tools.calls.contains { $0.contains("--connection dev-root") }, "it leads to another port")
        XCTAssertFalse(result.owners.first?.items.contains { $0.kind == .dockerDiskSlack } ?? true, "its store's size is unknown")
        XCTAssertEqual(result.coverage.first?.status, .failed)
    }

    func testAMissingRootfulConnectionLeavesTheOverheadUnknown() async throws {
        let (result, _) = try await podmanMachine([
            { $0.contains("connection list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","URI":"ssh://core@127.0.0.1:50000/run/user/501/podman/podman.sock","IsMachine":true}]"#) : nil },
            { $0.hasPrefix("podman --connection dev system df") ? ToolOutput(status: 0, stdout: #"{"Type":"Images","TotalCount":1,"Active":0,"RawSize":1000,"RawReclaimable":1000}"#) : nil },
        ], connectionsFirst: true)
        let kinds = result.owners.first?.items.map(\.kind) ?? []
        XCTAssertTrue(kinds.contains(.podmanUnusedImages))
        XCTAssertFalse(kinds.contains(.dockerDiskSlack), "the rootful store may hold anything")
        XCTAssertEqual(result.coverage.first?.status, .failed, "and coverage says so")
        XCTAssertTrue(result.coverage.first?.detail.contains("dev-root") == true)
    }

    func testAnEmptyUsageAnswerLeavesTheOverheadUnknown() async throws {
        // Both stores answer, but system df prints nothing usable.
        let (result, _) = try await podmanMachine([{ $0.contains(" system df") ? ToolOutput(status: 0, stdout: "\n") : nil }])
        XCTAssertFalse(result.owners.first?.items.contains { $0.kind == .dockerDiskSlack } ?? true)
        XCTAssertEqual(result.coverage.first?.status, .failed, "not Measured")
        XCTAssertEqual(result.owners.first?.items.first { $0.kind == .podmanUnusedVolumes }?.onDisk, .notMeasured, "not 0 bytes")
    }

    func testAPartialUsageAnswerLeavesTheOverheadUnknown() async throws {
        // Images only: the containers' and volumes' sizes are unknown.
        let (result, _) = try await podmanMachine([
            { $0.contains(" system df") ? ToolOutput(status: 0, stdout: #"{"Type":"Images","TotalCount":1,"Active":0,"RawSize":1000,"RawReclaimable":1000}"#) : nil },
        ])
        XCTAssertFalse(result.owners.first?.items.contains { $0.kind == .dockerDiskSlack } ?? true)
        XCTAssertEqual(result.coverage.first?.status, .failed)
    }

    func testOlderPodmanKeepsASameNamedDiskOfAnotherProvider() {
        let home = FileManager.default.temporaryDirectory.appending(path: "podman-home-\(UUID().uuidString)")
        let machine = home.appending(path: ".local/share/containers/podman/machine")
        for type in ["applehv", "qemu"] { try? FileManager.default.createDirectory(at: machine.appending(path: type), withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: home) }
        FileManager.default.createFile(atPath: machine.appending(path: "qemu/dev_fedora-coreos-39.qcow2").path, contents: Data(repeating: 1, count: 110 << 20))
        let result = PodmanProvider.unlistedDisks(listed: [("dev", "applehv")], ScanContext(tools: FakeTools(), home: home.path, fullDiskAccess: true))
        XCTAssertEqual(result.owners.map(\.name), ["Unlisted Podman machine disk (qemu)"], "applehv's dev says nothing about qemu's")
    }

    func testAStartingMachineIsLeftAlone() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "podman-home-\(UUID().uuidString)")
        let folder = home.appending(path: ".local/share/containers/podman/machine/applehv")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        FileManager.default.createFile(atPath: folder.appending(path: "dev-arm64.raw").path, contents: Data(repeating: 1, count: 1 << 20))
        let tools = FakeTools([
            // No VM type reported: the disk is looked for under every provider's folder.
            { $0.contains("machine list") ? ToolOutput(status: 0, stdout: #"[{"Name":"dev","Running":false,"Starting":true,"Port":50000,"RemoteUsername":"core"}]"#) : nil },
        ])
        let result = await PodmanProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: true))
        XCTAssertEqual(result.owners.first?.items.map(\.kind), [.podmanVMDisk])
        XCTAssertTrue(result.owners.first?.note?.hasPrefix("Starting") == true)
        XCTAssertFalse(tools.calls.contains { $0.contains("--connection") })
    }

    func testStoppedContainersLeaveOutRunningPausedAndPodInfra() async throws {
        let (result, _) = try await podmanMachine([
            { $0.hasPrefix("podman --connection dev ps") ? ToolOutput(status: 0, stdout: "web\trunning\tfalse\njob\texited\tfalse\nnew\tcreated\tfalse\nhold\tpaused\tfalse\npod-infra\tcreated\ttrue\n") : nil },
        ])
        let stopped = result.owners.first?.items.first { $0.kind == .podmanStoppedContainers && !$0.name.contains("rootful") }
        XCTAssertEqual(stopped?.targets.map(\.id), ["job", "new"])
    }

    func testPodmanDiskNamesMatchTheirMachine() {
        XCTAssertTrue(PodmanProvider.isDisk("podman-machine-default-arm64.raw", of: "podman-machine-default"))
        XCTAssertTrue(PodmanProvider.isDisk("podman-machine-default_fedora-coreos-40-qemu.x86_64.qcow2", of: "podman-machine-default"))
        XCTAssertFalse(PodmanProvider.isDisk("podman-machine-default-arm64.json", of: "podman-machine-default"))
        XCTAssertFalse(PodmanProvider.isDisk("dev-2-arm64.raw", of: "dev", others: ["dev", "dev-2"]))
    }

    func testADockerContextIsMeasuredWhenTheVersionCheckFails() async {
        let tools = FakeTools([
            { $0.contains("context ls") ? ToolOutput(status: 0, stdout: #"{"Name":"c","DockerEndpoint":"unix:///tmp/d.sock"}"#) : nil },
            { $0.contains(" info ") ? ToolOutput(status: 0, stdout: "ID1\tDocker engine\n") : nil },
            { $0.contains(" version ") ? ToolOutput(status: 1, stdout: "", stderr: "boom") : nil },
        ])
        let result = await DockerProvider().scan(ScanContext(tools: tools, home: NSTemporaryDirectory(), fullDiskAccess: true))
        XCTAssertEqual(result.owners.map(\.id), ["docker:c"])
        let podmanLike = FakeTools([
            { $0.contains("context ls") ? ToolOutput(status: 0, stdout: #"{"Name":"c","DockerEndpoint":"unix:///var/run/docker.sock"}"#) : nil },
            { $0.contains(" info ") ? ToolOutput(status: 0, stdout: "ID1\tFedora CoreOS 41\n") : nil },
            { $0.contains(" version ") ? ToolOutput(status: 1, stdout: "", stderr: "boom") : nil },
        ])
        let fedora = await DockerProvider().scan(ScanContext(tools: podmanLike, home: NSTemporaryDirectory(), fullDiskAccess: true))
        XCTAssertEqual(fedora.owners.count, 1, "only a positive answer hands an engine to Podman")
        XCTAssertTrue(fedora.coverage.contains { $0.detail.contains("overlap") }, "the possible overlap is said")
        XCTAssertTrue(fedora.owners.first?.note?.contains("overlap") == true, "next to its size too")
    }

    func testADockerContextThatReachesPodmanIsLeftToPodman() async {
        let tools = FakeTools([
            { $0.contains("context ls") ? ToolOutput(status: 0, stdout: #"{"Name":"default","DockerEndpoint":"unix:///var/run/docker.sock"}"#) : nil },
            { $0.contains(" info ") ? ToolOutput(status: 0, stdout: "ID1\tfedora\n") : nil },
            { $0.contains(" version ") ? ToolOutput(status: 0, stdout: "Podman Engine;\n") : nil },
        ])
        let result = await DockerProvider().scan(ScanContext(tools: tools, home: NSTemporaryDirectory(), fullDiskAccess: true))
        XCTAssertTrue(result.owners.isEmpty, "not counted twice")
        XCTAssertTrue(result.coverage.contains { $0.detail.contains("Podman") })
    }

    // MARK: Folder binding

    func cacheStep(_ folder: URL) throws -> CleanupStep {
        let (targets, _) = FileSizes.manifest(FileSizes.realPath(folder.path)!)
        var s = step(targets, action: .clearFolder(Command("go", ["clean", "-cache"]), root: folder.path, .mac), kind: .goBuildCache)
        s.item.scopeGuard = .folder(try XCTUnwrap(FileSizes.directoryIdentity(folder.path)))
        return s
    }

    func cacheFolder() throws -> URL {
        let folder = home.appending(path: "go-build")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appending(path: "a").path, contents: Data(repeating: 1, count: 8_000))
        return folder
    }

    func goTools(_ folder: URL, clearing: Bool = false, onClear: @escaping () throws -> Void = {}) -> FakeTools {
        FakeTools([
            { $0 == "go env GOCACHE" ? ToolOutput(status: 0, stdout: folder.path + "\n") : nil },
            { line in
                guard line == "go clean -cache" else { return nil }
                if clearing { try? FileManager.default.removeItem(at: folder) }
                try onClear()
                return ToolOutput(status: 0, stdout: "")
            },
        ])
    }

    func testAFailedClearStaysFailedThoughTheFolderShrank() async throws {
        let cases: [(fail: () throws -> ToolOutput, outcome: StepOutcome, executed: [String])] = [
            ({ throw ShellError.toolNotFound("go") }, .failed(error: "go isn't installed or couldn't be found."), []),
            ({ ToolOutput(status: 1, stdout: "", stderr: "boom") }, .failed(error: "boom"), ["go clean -cache   [failed: boom]"]),
        ]
        for c in cases {
            let folder = try cacheFolder()
            let tools = FakeTools([
                { $0 == "go env GOCACHE" ? ToolOutput(status: 0, stdout: folder.path + "\n") : nil },
                { line in
                    guard line == "go clean -cache" else { return nil }
                    try FileManager.default.removeItem(at: folder.appending(path: "a"))   // the folder shrinks either way
                    return try c.fail()
                },
            ])
            let run = await executor(tools).run(plan([try cacheStep(folder)]), stop: StopSignal())
            XCTAssertEqual(run.steps[0].outcome, c.outcome)
            XCTAssertEqual(run.steps[0].executed, c.executed)
            XCTAssertNil(run.steps[0].cacheSizes)
            XCTAssertEqual(run.summary.columns.map(\.amount), ["Failed · effect unknown"])
            XCTAssertEqual(CleanupState(runs: [run], after: .distantPast), CleanupState())
        }
    }

    func testAFileAddedAfterThePreviewSkipsTheClear() async throws {
        let folder = try cacheFolder()
        let s = try cacheStep(folder)
        FileManager.default.createFile(atPath: folder.appending(path: "unreviewed").path, contents: Data([1]))
        let tools = goTools(folder)
        let result = await executor(tools).perform(s, previewTime: .now)
        guard case .skipped(let why) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertTrue(why.contains("1 file appeared"))
        XCTAssertFalse(tools.calls.contains("go clean -cache"))
    }

    func testAFileRewrittenInPlaceDoesntSkipTheClear() async throws {
        let folder = try cacheFolder()
        let s = try cacheStep(folder)
        let handle = try FileHandle(forWritingTo: folder.appending(path: "a"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([9]))   // same file, new contents (like an index or trim stamp)
        try handle.close()
        let result = await executor(goTools(folder, clearing: true)).perform(s, previewTime: .now)
        XCTAssertTrue(result.outcome.isDone, "\(result.outcome)")
    }

    func testTheNpmStepChecksTheFolderNpmCleans() async throws {
        let cache = home.appending(path: "npm-cache"), cacache = cache.appending(path: "_cacache")
        try FileManager.default.createDirectory(at: cacache, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: cacache.appending(path: "index").path, contents: Data(repeating: 1, count: 4_000))
        let (targets, _) = FileSizes.manifest(FileSizes.realPath(cacache.path)!)
        var s = step(targets, action: .clearFolder(Command("npm", ["cache", "clean", "--force"]), root: cacache.path, .mac), kind: .npmCache)
        s.item.scopeGuard = .folder(try XCTUnwrap(FileSizes.directoryIdentity(cacache.path)))
        // npm reports the cache folder; it cleans _cacache inside it. A log next to it isn't in scope.
        FileManager.default.createFile(atPath: cache.appending(path: "debug.log").path, contents: Data([1]))
        let tools = FakeTools([{ $0 == "npm config get cache" ? ToolOutput(status: 0, stdout: cache.path + "\n") : nil }])
        let result = await executor(tools).perform(s, previewTime: .now)
        XCTAssertTrue(result.outcome.isDone, "\(result.outcome)")
        XCTAssertTrue(tools.calls.contains("npm cache clean --force"))
    }

    func testAFileReplacedWithANewOneSkipsTheClear() async throws {
        let folder = try cacheFolder()
        let s = try cacheStep(folder)
        try FileManager.default.removeItem(at: folder.appending(path: "a"))
        FileManager.default.createFile(atPath: folder.appending(path: "a").path, contents: Data([2]))   // same name, new object
        let tools = goTools(folder)
        let result = await executor(tools).perform(s, previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains("go clean -cache"))
    }

    func testASkippedCacheCanBeListedAgainAndThenRuns() async throws {
        let folder = try cacheFolder()
        let s = try cacheStep(folder)
        FileManager.default.createFile(atPath: folder.appending(path: "new").path, contents: Data([1]))
        let ctx = ScanContext(tools: FakeTools(), home: home.path, fullDiskAccess: true)
        let fresh = try await XCTUnwrapAsync(await LanguageCachesProvider.refreshed(s.item, ctx))
        XCTAssertEqual(fresh.id, s.item.id)
        XCTAssertTrue(fresh.targets.contains { $0.id.hasSuffix("/new") })
        let again = CleanupStep(item: fresh, ownerName: "O", approvedTargets: fresh.targets, expectedBytes: 1, destination: .mac)
        let result = await executor(goTools(folder, clearing: true)).perform(again, previewTime: .now)
        XCTAssertTrue(result.outcome.isDone, "\(result.outcome)")
    }

    private func alternateSpelling(_ path: String) -> String {
        let composed = path.precomposedStringWithCanonicalMapping
        return path.utf8.elementsEqual(composed.utf8) ? path.decomposedStringWithCanonicalMapping : composed
    }

    func testCacheClearRequiresExactResolvedAndApprovedPathsEvenWithUnchangedIdentities() async throws {
        let folder = home.appending(path: "café/cache")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8_000).write(to: folder.appending(path: "résumé"))
        let resolved = try XCTUnwrap(FileSizes.realPath(folder.path))
        var original = try cacheStep(folder)
        original.item.resolvedPath = resolved
        var changedRoot = original, changedEntry = original
        changedRoot.item.resolvedPath = alternateSpelling(resolved)
        let entry = try XCTUnwrap(original.approvedTargets.first).id
        let name = (entry as NSString).lastPathComponent
        changedEntry.approvedTargets[0].id = String(entry.dropLast(name.count)) + alternateSpelling(name)
        for (label, changed) in [("resolved folder", changedRoot), ("approved entry", changedEntry)] {
            let tools = goTools(folder)
            let result = await executor(tools).perform(changed, previewTime: .now)
            XCTAssertEqual(tools.calls, ["go env GOCACHE"], label)
            guard case .skipped = result.outcome else { XCTFail("\(label): \(result.outcome)"); continue }
        }

        let result = await executor(goTools(folder, clearing: true)).perform(original, previewTime: .now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(result.cacheSizes?.after, 0)
        XCTAssertNotNil(result.outcome.measured)
    }

    func testCacheRefreshAcceptsNewFilesOnlyAtTheExactScannedLocation() async throws {
        let fm = FileManager.default, folder = home.appending(path: "café")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fm.setAttributes([.modificationDate: Demo.scanDate], ofItemAtPath: folder.path)
        let tools = goTools(folder), ctx = ScanContext(tools: tools, home: home.path, fullDiskAccess: false)
        let scan = await LanguageCachesProvider().scan(ctx)
        var item = try XCTUnwrap(scan.owners.first?.items.first)
        let resolved = try XCTUnwrap(item.resolvedPath)
        try Data([1]).write(to: folder.appending(path: "new"))
        let fresh = try await XCTUnwrapAsync(await LanguageCachesProvider.refreshed(item, ctx))
        XCTAssertEqual(fresh.targets.map(\.id), [resolved + "/new"])
        XCTAssertEqual(fresh.id, item.id)

        item.resolvedPath = alternateSpelling(resolved)
        let respelled = await LanguageCachesProvider.refreshed(item, ctx)
        XCTAssertNil(respelled)
        item.resolvedPath = resolved
        item.scopeGuard = nil
        let unbound = await LanguageCachesProvider.refreshed(item, ctx)
        XCTAssertNil(unbound)
        XCTAssertEqual(tools.calls.count, 6)
    }

    func testRedirectedGoCacheCannotDoubleTheNextPreview() async throws {
        let fm = FileManager.default, build = try cacheFolder(), link = home.appending(path: "alias")
        let modules = home.appending(path: "modules")
        try fm.createDirectory(at: modules, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 16_384).write(to: modules.appending(path: "module"))
        try fm.createSymbolicLink(at: link, withDestinationURL: build)
        let roots = ["go env GOCACHE": link.path, "go env GOMODCACHE": modules.path]
        let tools = FakeTools([{ roots[$0].map { ToolOutput(status: 0, stdout: $0) } }])
        let ctx = ScanContext(tools: tools, home: home.path, fullDiskAccess: false)
        let scan = await LanguageCachesProvider().scan(ctx)
        let disk = DiskUsage(total: 100, free: 50, purgeable: 0, dataVolumeUsed: nil)
        var snapshot = Snapshot(date: Demo.scanDate, scanDuration: 0, disk: disk, owners: scan.owners, coverage: scan.coverage)
        let preview = CleanupPlan(snapshot: snapshot, selected: ["go/goBuildCache", "go/goModuleCache"], picks: [:])
        let step = try XCTUnwrap(preview.steps.first { $0.item.kind == .goBuildCache })
        let other = try XCTUnwrap(preview.steps.first { $0.item.kind == .goModuleCache })
        XCTAssertGreaterThan(other.expectedBytes, 0)

        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: modules)
        let result = await executor(tools).perform(step, previewTime: preview.previewTime)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        let fresh = await LanguageCachesProvider.refreshed(step.item, ctx)
        XCTAssertNil(fresh)
        XCTAssertEqual(tools.calls.count, 7, "Only the scan and preflight query tools")

        var selected: Set<String> = [other.id]
        if let fresh {
            let index = try XCTUnwrap(snapshot.owners[0].items.firstIndex { $0.id == step.id })
            snapshot.owners[0].items[index] = fresh
            selected.insert(fresh.id)
        }
        let next = CleanupPlan(snapshot: snapshot, selected: selected, picks: [:])
        XCTAssertEqual(next.steps.map(\.expectedBytes).reduce(0, +), other.expectedBytes)
    }

    func testAReplacedFolderSkipsTheClear() async throws {
        let folder = try cacheFolder()
        let s = try cacheStep(folder)
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tools = goTools(folder)
        let result = await executor(tools).perform(s, previewTime: .now)
        XCTAssertEqual(result.outcome, .skipped(reason: "The folder was replaced since the scan."))
        XCTAssertFalse(tools.calls.contains("go clean -cache"))
        let fresh = await LanguageCachesProvider.refreshed(s.item, ScanContext(tools: tools, home: home.path, fullDiskAccess: false))
        XCTAssertNil(fresh)
    }

    func testAnUnchangedFolderIsClearedAndMeasured() async throws {
        let folder = try cacheFolder()
        let s = try cacheStep(folder)
        let result = await executor(goTools(folder, clearing: true)).perform(s, previewTime: .now)
        guard case .done(let measured?) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertGreaterThan(measured, 0)
        XCTAssertNil(result.step.item.resolvedPath, "running a legacy preview doesn't rewrite its scan")
    }

    func testCacheAnswersKeepTrailingWhitespaceAndAllowOneLineEnding() async throws {
        let folder = try cacheFolder(), approved = try cacheStep(folder)
        // The alias even names the same object. It still isn't the approved spelling.
        let alias = folder.path + " "
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: folder.path)
        for ending in ["", "\n", "\r\n"] {
            let tools = FakeTools([{ $0 == "go env GOCACHE" ? ToolOutput(status: 0, stdout: alias + ending) : nil }])
            let scan = await LanguageCachesProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: false))
            let item = try XCTUnwrap(scan.owners.first?.items.first)
            XCTAssertEqual(item.path, alias)
            XCTAssertEqual(item.targets, approved.approvedTargets)
            let result = await executor(tools).perform(approved, previewTime: .now)
            guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
            XCTAssertFalse(tools.calls.contains("go clean -cache"))
            let exact = CleanupStep(item: item, ownerName: "Go", approvedTargets: item.targets, expectedBytes: 0, destination: .mac)
            let verified = await executor(tools).perform(exact, previewTime: .now)
            XCTAssertTrue(verified.outcome.isDone)
        }
        XCTAssertEqual(LanguageCachesProvider.reportedRoot(.pipCache, "/cache\t\n"), "/cache\t")
    }

    func testAmbiguousCacheAnswersAreRejectedAtScanAndRecheck() async throws {
        let folder = try cacheFolder(), approved = try cacheStep(folder), path = folder.path
        XCTAssertNil(LanguageCachesProvider.reportedRoot(.goBuildCache, "/\n"))
        for answer in ["", "relative", " " + path, "\n" + path, path + "\n\n", path + "\n/other\n",
                       path + "\r\nwarning", path + "\r", path + "\0more", path + "\u{fffd}"] {
            let tools = FakeTools([{ $0 == "go env GOCACHE" ? ToolOutput(status: 0, stdout: answer) : nil }])
            let scan = await LanguageCachesProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: false))
            XCTAssertTrue(scan.owners.isEmpty)
            let result = await executor(tools).perform(approved, previewTime: .now)
            guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
            XCTAssertNil(result.cacheSizes)
            XCTAssertFalse(tools.calls.contains("go clean -cache"))
        }
    }

    func testSharedCacheFoldersAreExcludedFromTotalsAndCleanupWithoutChangingOtherCaches() async throws {
        let fm = FileManager.default, shared = try cacheFolder(), alias = home.appending(path: "alias")
        try Data(repeating: 7, count: 16_384).write(to: shared.appending(path: "a"))
        try fm.createSymbolicLink(at: alias, withDestinationURL: shared)
        let uv = home.appending(path: "uv")
        try fm.createDirectory(at: uv, withIntermediateDirectories: false)
        try Data(repeating: 3, count: 16_384).write(to: uv.appending(path: "wheel"))
        let size = FileSizes.measure(uv.path)
        for (query, second) in [("go env GOMODCACHE", shared.path), ("go env GOMODCACHE", alias.path), ("pnpm store path", alias.path)] {
            let roots = ["go env GOCACHE": shared.path, query: second, "uv cache dir": uv.path]
            let tools = FakeTools([{ roots[$0].map { ToolOutput(status: 0, stdout: $0) } }])
            let scan = await LanguageCachesProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: false))
            XCTAssertEqual(scan.owners.map(\.onDisk), [size.allocated])
            XCTAssertTrue(scan.coverage.contains { $0.status == .skipped && $0.detail.contains("same folder") })
            let disk = DiskUsage(total: 100, free: 50, purgeable: 0, dataVolumeUsed: nil)
            let snapshot = Snapshot(date: Demo.scanDate, scanDuration: 0, disk: disk, owners: scan.owners, coverage: scan.coverage)
            let plan = CleanupPlan(snapshot: snapshot, selected: ["go/goBuildCache", "go/goModuleCache", "python/uvCache"], picks: [:])
            XCTAssertEqual(plan.steps.map(\.id), ["python/uvCache"])
            XCTAssertEqual(plan.steps.map(\.expectedBytes), [size.privateBytes])
            XCTAssertEqual(plan.steps.first?.approvedTargets.map(\.id), [try XCTUnwrap(FileSizes.realPath(uv.path)) + "/wheel"])
            XCTAssertEqual(tools.calls.count, 6)
        }
    }

    func testFixedPoetryFolderSharedWithAToolIsExcludedFromTotalsAndCleanup() async throws {
        let poetry = home.appending(path: "Library/Caches/pypoetry"), alias = home.appending(path: "alias")
        try FileManager.default.createDirectory(at: poetry, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 16_384).write(to: poetry.appending(path: "wheel"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: poetry)
        let normal = await LanguageCachesProvider().scan(ScanContext(tools: FakeTools(), home: home.path, fullDiskAccess: false))
        let item = try XCTUnwrap(normal.owners.first?.items.first)
        XCTAssertEqual(item.kind, .poetryCache)
        XCTAssertEqual(item.onDisk, FileSizes.measure(poetry.path).onDisk)
        XCTAssertEqual(item.action, .moveToTrash)
        XCTAssertEqual(item.targets.first?.identity, FileSizes.identity(poetry.path))
        for query in ["pnpm store path", "go env GOCACHE"] {
            let tools = FakeTools([{ $0 == query ? ToolOutput(status: 0, stdout: alias.path) : nil }])
            let scan = await LanguageCachesProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: false))
            XCTAssertTrue(scan.owners.isEmpty, query)
            XCTAssertTrue(scan.coverage.contains { $0.status == .skipped && $0.detail.contains("same folder") })
            XCTAssertEqual(tools.calls.count, 6)
        }
    }

    func testPnpmOnlyReportsAnUpperBoundForACompleteStore() async throws {
        let store = home.appending(path: "Library"), mail = store.appending(path: "Mail")
        try FileManager.default.createDirectory(at: mail, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 32_768).write(to: store.appending(path: "package"))
        try Data(repeating: 2, count: 16_384).write(to: mail.appending(path: "message"))
        let tools = FakeTools([{ $0 == "pnpm store path" ? ToolOutput(status: 0, stdout: store.path) : nil }])
        let stopped = StopSignal()
        stopped.stop()
        for ctx in [ScanContext(tools: tools, home: home.path, fullDiskAccess: false),
                    ScanContext(tools: tools, home: home.path, fullDiskAccess: true, stop: stopped)] {
            let partial = await LanguageCachesProvider().scan(ctx)
            XCTAssertTrue(partial.owners.isEmpty)
            XCTAssertTrue(partial.coverage.contains { $0.area == "pnpm store" && $0.status == .skipped })
        }
        let full = await LanguageCachesProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: true))
        let item = try XCTUnwrap(full.owners.first?.items.first)
        let size = FileSizes.measure(store.path)
        XCTAssertEqual(item.kind, .pnpmStore)
        XCTAssertEqual(item.onDisk, .bytes(size.allocated))
        XCTAssertEqual(item.reclaimable, .bytes(size.privateBytes))
        XCTAssertTrue(item.reclaimableIsUpperBound)
        XCTAssertEqual(item.action, .userRunsCommand("pnpm store prune", needsAdmin: false))
        XCTAssertEqual(tools.calls.count, 18)
    }

    func testOnlyTheFiveClearableCachesResolveAndNpmMeasuresOnlyCacache() async throws {
        let fm = FileManager.default, real = try cacheFolder(), link = home.appending(path: "alias ")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        try fm.createSymbolicLink(at: home.appending(path: "alias"), withDestinationURL: real)
        let cache = real.appending(path: "_cacache")
        try fm.createDirectory(at: cache, withIntermediateDirectories: false)
        try Data(repeating: 5, count: 16_384).write(to: cache.appending(path: "index"))
        let queries = ["go env GOMODCACHE", "go env GOCACHE", "npm config get cache", "uv cache dir", "pip3 cache dir", "pnpm store path"]
        var roots = ["npm config get cache": link.path]
        for query in queries where roots[query] == nil {
            let dir = home.appending(path: query), alias = home.appending(path: query + "-link")
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            try fm.createSymbolicLink(at: alias, withDestinationURL: dir)
            roots[query] = alias.path
        }
        let tools = FakeTools([{ line in
            if let root = roots[line] { return ToolOutput(status: 0, stdout: root + "\r\n") }
            if line == "npm cache clean --force" { try fm.removeItem(at: cache) }
            return nil
        }])
        let ctx = ScanContext(tools: tools, home: home.path, fullDiskAccess: false)
        let items = await LanguageCachesProvider().scan(ctx).owners.flatMap(\.items)
        XCTAssertEqual(Set(items.compactMap { $0.resolvedPath == nil ? nil : $0.kind }),
                       [.goModuleCache, .goBuildCache, .npmCache, .uvCache, .pipCache])
        for item in items where item.kind != .pnpmStore {
            let reported = try XCTUnwrap(item.path)
            XCTAssertNotEqual(item.resolvedPath, reported)
            XCTAssertEqual(item.resolvedPath, FileSizes.realPath(reported))
        }
        XCTAssertNil(try XCTUnwrap(items.first { $0.kind == .pnpmStore }).resolvedPath)
        let npm = try XCTUnwrap(items.first { $0.kind == .npmCache })
        let fresh = try await XCTUnwrapAsync(await LanguageCachesProvider.refreshed(npm, ctx))
        let resolved = try XCTUnwrap(FileSizes.realPath(cache.path))
        for item in [npm, fresh] {
            XCTAssertEqual(item.path, link.appending(path: "_cacache").path)
            XCTAssertEqual(item.resolvedPath, resolved)
            XCTAssertEqual(item.targets.map(\.id), [resolved + "/index"])
        }
        XCTAssertEqual(tools.calls.sorted(), queries.sorted(), "refresh does not query the tool")
        var widened = npm
        widened.action = .clearFolder(Command("npm", ["cache", "clean", "--force"]), root: link.path, .mac)
        let refused = await LanguageCachesProvider.refreshed(widened, ctx)
        XCTAssertNil(refused)
        let step = CleanupStep(item: fresh, ownerName: "Node.js", approvedTargets: fresh.targets, expectedBytes: 0, destination: .mac)
        let changed = FakeTools([{ _ in ToolOutput(status: 0, stdout: String(link.path.dropLast()) + "\n") }])
        let skipped = await executor(changed).perform(step, previewTime: .now)
        guard case .skipped = skipped.outcome else { return XCTFail("\(skipped.outcome)") }
        XCTAssertEqual(changed.calls, ["npm config get cache"])
        let result = await executor(tools).perform(step, previewTime: .now)
        XCTAssertEqual(result.cacheSizes, CacheSizes(before: try XCTUnwrap(npm.onDisk.bytes), after: 0, resolvedRoot: resolved))
        XCTAssertEqual(Array(tools.calls.dropFirst(queries.count)), ["npm config get cache", "npm cache clean --force"])
        XCTAssertTrue(fm.fileExists(atPath: real.appending(path: "a").path))
    }

    func testCacheSizesUsePreflightAllocationAndResidueWhileReductionUsesPrivateBytes() async throws {
        let folder = try cacheFolder(), original = folder.appending(path: "original"), clone = folder.appending(path: "clone")
        try Data(repeating: 8, count: 4 << 20).write(to: original)
        XCTAssertEqual(clonefile(original.path, clone.path, 0), 0)
        let step = try cacheStep(folder)
        let before = FileSizes.measure(folder.path)
        XCTAssertGreaterThan(before.allocated, before.privateBytes)
        let tools = goTools(folder) {
            try FileManager.default.removeItem(at: original)
            try FileManager.default.removeItem(at: clone)
        }
        let result = await executor(tools).perform(step, previewTime: .now)
        let residue = FileSizes.measure(folder.path)
        XCTAssertGreaterThan(residue.allocated, 0)
        XCTAssertEqual(result.cacheSizes, CacheSizes(before: before.allocated, after: residue.allocated,
                                                     resolvedRoot: try XCTUnwrap(FileSizes.realPath(folder.path))))
        XCTAssertEqual(result.outcome, .done(measured: max(0, before.privateBytes - residue.privateBytes)))
    }

    // The Data volume path and Unicode case folding depend on the fixture's filesystem.
    private func documentsAliases() throws -> [String] {
        let documents = home.path + "/Documents"
        let identity = try XCTUnwrap(FileSizes.identity(documents))
        return ["/System/Volumes/Data" + documents, home.path + "/Document\u{017F}"]
            .filter { FileSizes.identity($0)?.isSameObject(as: identity) == true }
    }

    func testReportedAndResolvedProtectedCachesAreExcludedFromScanRefreshAndRecheck() async throws {
        let fm = FileManager.default, allowed = try cacheFolder(), protected = home.appending(path: "Documents/cache")
        try fm.createDirectory(at: protected, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: home.appending(path: "Documents/link"), withDestinationURL: allowed)
        try fm.createSymbolicLink(at: home.appending(path: "link"), withDestinationURL: protected)
        try fm.createSymbolicLink(atPath: home.path + "/alias", withDestinationPath: "Documents")
        try fm.createSymbolicLink(atPath: home.path + "/indirect", withDestinationPath: "Documents/link")
        var spellings = ["Documents/link", "link", "./Documents/link", "/Documents//link", "alias/link", "indirect", "Documents/../go-build"]
        if fm.fileExists(atPath: home.path + "/documents/link") { spellings.append("documents/link") }
        var paths = spellings.map { home.path + "/" + $0 }
        for alias in try documentsAliases() { paths += [alias + "/cache", alias + "/link"] }
        for path in paths {
            let spelling = path.replacingOccurrences(of: home.path, with: "~")
            let tools = FakeTools([{ $0 == "go env GOCACHE" ? ToolOutput(status: 0, stdout: path) : nil }])
            let permitted = ScanContext(tools: tools, home: home.path, fullDiskAccess: true)
            let full = await LanguageCachesProvider().scan(permitted)
            let item = try XCTUnwrap(full.owners.first?.items.first, spelling)
            XCTAssertEqual(item.path, path)
            let step = CleanupStep(item: item, ownerName: "Go", approvedTargets: item.targets, expectedBytes: 0, destination: .mac)
            let ctx = ScanContext(tools: tools, home: home.path, fullDiskAccess: false)
            let scan = await LanguageCachesProvider().scan(ctx)
            XCTAssertTrue(scan.owners.isEmpty, spelling)
            let denied = await LanguageCachesProvider.refreshed(step.item, ctx)
            XCTAssertNil(denied, spelling)
            let result = await executor(tools).perform(step, previewTime: .now)
            guard case .skipped = result.outcome else { return XCTFail("\(spelling) \(result.outcome)") }
            XCTAssertFalse(tools.calls.contains("go clean -cache"))
            let fresh = try await XCTUnwrapAsync(await LanguageCachesProvider.refreshed(step.item, permitted))
            XCTAssertEqual(fresh.resolvedPath, FileSizes.realPath(path))
            let authorized = CleanupExecutor(tools: tools, home: home.path, fullDiskAccess: true, availableCapacity: { nil })
            let allowedResult = await authorized.perform(step, previewTime: .now)
            XCTAssertTrue(allowedResult.outcome.isDone, spelling)

            let pnpm = FakeTools([{ $0 == "pnpm store path" ? ToolOutput(status: 0, stdout: path + "\n") : nil }])
            for access in [false, true] {
                let store = await LanguageCachesProvider().scan(ScanContext(tools: pnpm, home: home.path, fullDiskAccess: access))
                XCTAssertEqual(store.owners.flatMap(\.items).map(\.kind), access ? [.pnpmStore] : [], spelling)
            }
        }
    }

    func testParentAfterALinkUsesTheRealDirectory() async throws {
        let fm = FileManager.default, child = home.appending(path: "branch/child")
        let cache = home.appending(path: "branch/Documents/cache")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: home.appending(path: "alias"), withDestinationURL: child)
        let path = home.path + "/alias/../Documents/cache"
        let tools = FakeTools([{ $0 == "go env GOCACHE" ? ToolOutput(status: 0, stdout: path) : nil }])
        let scan = await LanguageCachesProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: false))
        let item = try XCTUnwrap(scan.owners.first?.items.first)
        XCTAssertEqual(item.path, path)
        XCTAssertEqual(item.resolvedPath, FileSizes.realPath(cache.path))
    }

    func testRedirectThroughDocumentsInvalidatesThePostWalkEvenWithTheSameDestination() async throws {
        let fm = FileManager.default, folder = try cacheFolder(), alias = home.appending(path: "alias")
        let documents = home.appending(path: "Documents"), link = documents.appending(path: "link")
        try fm.createDirectory(at: documents, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        for root in [documents.path] + (try documentsAliases()) {
            try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
            try await checkUnmeasuredClear(alias) {
                try fm.removeItem(at: alias)
                try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: root + "/link")
            }
            try fm.removeItem(at: alias)
        }
    }

    func testASkippedSubtreeBlocksPreflightAndInvalidatesThePostWalk() async throws {
        let folder = home.appending(path: "Library"), mail = folder.appending(path: "Mail")
        try FileManager.default.createDirectory(at: mail, withIntermediateDirectories: true)
        let tools = goTools(folder), approved = try cacheStep(folder)
        let ctx = ScanContext(tools: tools, home: home.path, fullDiskAccess: false)
        let scan = await LanguageCachesProvider().scan(ctx)
        let item = try XCTUnwrap(scan.owners.first?.items.first)
        XCTAssertFalse(item.targetsComplete)
        XCTAssertFalse(item.isAutomaticCleanup)
        let refreshed = await LanguageCachesProvider.refreshed(approved.item, ctx)
        XCTAssertNil(refreshed)
        let result = await executor(tools).perform(approved, previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains("go clean -cache"))
        try FileManager.default.removeItem(at: mail)
        try await checkUnmeasuredClear(folder) { try FileManager.default.createDirectory(at: mail, withIntermediateDirectories: false) }
    }

    private func checkUnmeasuredClear(_ folder: URL, line: UInt = #line, change: @escaping () throws -> Void) async throws {
        var step = try cacheStep(folder)
        step.item.resolvedPath = try XCTUnwrap(FileSizes.realPath(folder.path))
        let tools = goTools(folder, onClear: change)
        let result = await executor(tools).perform(step, previewTime: .now)
        XCTAssertEqual(tools.calls, ["go env GOCACHE", "go clean -cache"], line: line)
        XCTAssertEqual(result.outcome, .done(measured: nil), line: line)
        XCTAssertNil(result.cacheSizes, line: line)
    }

    func testDeniedRootOrParentIsNotAnEmptyCache() async throws {
        let fm = FileManager.default, folder = try cacheFolder()
        let tools = goTools(folder), step = try cacheStep(folder)
        for path in [folder.path, home.path] {
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
            try await checkUnmeasuredClear(folder) { try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: path) }
            let denied = await executor(tools).perform(step, previewTime: .now)
            guard case .skipped = denied.outcome else { return XCTFail("\(denied.outcome)") }
        }
        XCTAssertFalse(tools.calls.contains("go clean -cache"))
    }

    func testMissingOrReplacedParentCannotConfirmAnAbsentCache() async throws {
        let fm = FileManager.default
        for replace in [false, true] {
            let parent = home.appending(path: "parent"), folder = parent.appending(path: "cache")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try await checkUnmeasuredClear(folder) {
                try fm.moveItem(at: parent, to: parent.appendingPathExtension("old-\(replace)"))
                if replace { try fm.createDirectory(at: parent, withIntermediateDirectories: false) }
            }
        }
    }

    func testARedirectedParentCantConfirmZeroEvenIfBothLeavesAreGone() async throws {
        let fm = FileManager.default, parent = home.appending(path: "café")
        let alias = home.appending(path: "alias"), folder = parent.appending(path: "cache")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // Use canonically equivalent names when the volume can store them separately.
        let alternate = home.appending(path: "cafe\u{301}")
        let other = fm.fileExists(atPath: alternate.path) ? home.appending(path: "other") : alternate
        try fm.createDirectory(at: other, withIntermediateDirectories: true)

        try fm.createSymbolicLink(at: alias, withDestinationURL: other)
        try await checkUnmeasuredClear(alias) {
            try fm.removeItem(at: alias)
            try fm.createSymbolicLink(at: alias, withDestinationURL: parent)
        }

        try await checkUnmeasuredClear(alias.appending(path: "cache")) {
            try fm.removeItem(at: folder)
            try fm.removeItem(at: alias)
            try fm.createSymbolicLink(at: alias, withDestinationURL: other)
        }

        // Both names disappear under the same parent, but the reported leaf was a link.
        try fm.removeItem(at: other)
        try fm.createSymbolicLink(at: other, withDestinationURL: parent)
        try await checkUnmeasuredClear(other) {
            try fm.removeItem(at: other)
            try fm.removeItem(at: parent)
        }
    }

    func testReplacementOrRedirectionDuringClearInvalidatesBothReadings() async throws {
        let fm = FileManager.default, folder = try cacheFolder(), old = home.appending(path: "old")
        try await checkUnmeasuredClear(folder) {
            try fm.moveItem(at: folder, to: old)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let link = home.appending(path: "link")
        try fm.createSymbolicLink(at: link, withDestinationURL: old)
        try await checkUnmeasuredClear(link) {
            try fm.removeItem(at: link)
            try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        }
        try await checkUnmeasuredClear(link) { try fm.removeItem(at: folder) }  // dangling link
    }

    func testAChangedResolutionSkipsEvenWhenTheFolderIdentityIsUnchanged() async throws {
        let fm = FileManager.default, folder = try cacheFolder(), moved = home.appending(path: "elsewhere")
        try fm.removeItem(at: folder.appending(path: "a"))  // no target names to expose the change
        var step = try cacheStep(folder)
        step.item.resolvedPath = try XCTUnwrap(FileSizes.realPath(folder.path))
        try fm.moveItem(at: folder, to: moved)
        try fm.createSymbolicLink(at: folder, withDestinationURL: moved)
        let tools = goTools(folder)
        let result = await executor(tools).perform(step, previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(tools.calls, ["go env GOCACHE"])
    }

    func testVerifiedZeroAndResolvedPathSurviveJournalRecoveryCompactionAndReload() async throws {
        let folder = try cacheFolder(), records = home.appending(path: "records")
        for i in 0..<200 { try Data([1]).write(to: folder.appending(path: "entry-\(i)")) }
        let tools = goTools(folder, clearing: true), store = HistoryStore(folder: records)
        let scan = await LanguageCachesProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: false))
        let disk = DiskUsage(total: 100, free: 50, purgeable: 0, dataVolumeUsed: nil)
        try store.save(Snapshot(date: Demo.scanDate, scanDuration: 0, disk: disk, owners: scan.owners, coverage: scan.coverage))
        let snapshot = try XCTUnwrap(store.loadSnapshot())
        let resolved = try XCTUnwrap(FileSizes.realPath(folder.path))
        let item = try XCTUnwrap(snapshot.owner("go")?.items.first)
        XCTAssertEqual(item.resolvedPath, resolved)
        let sizes = CacheSizes(before: try XCTUnwrap(item.onDisk.bytes), after: 0, resolvedRoot: resolved)
        XCTAssertGreaterThan(sizes.before, 0)
        var plan = CleanupPlan(snapshot: snapshot, selected: [item.id], picks: [:])
        plan.steps.append(commandStep("next"))
        let run = await executor(tools).run(plan, stop: StopSignal(), journal: { (try? store.journal($0)) != nil })
        XCTAssertEqual(run.steps.first?.cacheSizes, sizes)

        // Simulate quitting during the second step, before saving the final run.
        let reopened = HistoryStore(folder: records)
        let full = try XCTUnwrap(reopened.recoverJournaledRuns().first)
        XCTAssertEqual(full.steps.first?.step.approvedTargets.count, 201)
        XCTAssertEqual(full.steps.first?.cacheSizes, sizes)
        XCTAssertEqual(full.steps.last?.outcome, .failed(error: CleanupExecutor.interrupted))
        XCTAssertNil(full.steps.last?.cacheSizes)
        let compact = try XCTUnwrap(reopened.loadHistory().runs.first)
        XCTAssertEqual(compact.steps.first?.step.approvedTargets.count, 200)
        XCTAssertEqual(compact.steps.first?.step.item.resolvedPath, resolved)
        XCTAssertEqual(compact.steps.first?.cacheSizes, sizes)
        XCTAssertNil(compact.steps.last?.cacheSizes)
        XCTAssertTrue(reopened.recoverJournaledRuns().isEmpty)
        try reopened.save(run)
        XCTAssertEqual(store.fullRun(run.id)?.steps.first?.cacheSizes, sizes)
        XCTAssertEqual(store.loadHistory().runs.first?.steps.first?.cacheSizes, sizes)
    }

    func testASymlinkAddedAfterThePreviewSkipsTheClear() async throws {
        let folder = try cacheFolder()
        let s = try cacheStep(folder)
        try FileManager.default.createSymbolicLink(atPath: folder.appending(path: "link").path, withDestinationPath: "/etc")
        let tools = goTools(folder)
        let result = await executor(tools).perform(s, previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains("go clean -cache"))
    }

    func testTheManifestListsEveryNameAndFolder() throws {
        let folder = try cacheFolder()
        try FileManager.default.createDirectory(at: folder.appending(path: "sub"), withIntermediateDirectories: true)
        XCTAssertEqual(link(folder.appending(path: "a").path, folder.appending(path: "sub/a2").path), 0)
        let names = Set(FileSizes.manifest(folder.path).targets.map { ($0.id as NSString).lastPathComponent })
        XCTAssertEqual(names, ["a", "sub", "a2"])
    }

    func testAHomebrewDryRunThatWouldDoMoreSkipsTheStep() async {
        let tools = FakeTools([{ $0 == "brew cleanup -n" ? ToolOutput(status: 0, stdout: "Would remove: /opt/homebrew/Cellar/a/1 (1MB)\nWould prune 3 symbolic links\n") : nil }])
        let s = step([Target("/opt/homebrew/Cellar/a/1")], action: .runAfterRecheck(Command("brew", ["cleanup"]), .mac), kind: .homebrewOldVersions)
        let result = await executor(tools).perform(s, previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains("brew cleanup"))
    }

    // MARK: Measurement

    func testSimulatorsAreMeasuredByTheirFolders() async throws {
        let devices = home.appending(path: "Devices")
        try FileManager.default.createDirectory(at: devices.appending(path: "UDID-1"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: devices.appending(path: "UDID-1/data.img").path, contents: Data(repeating: 1, count: 50_000))
        var s = step([Target("UDID-1", bytes: 5_000)], action: .runOnTargets(Command("xcrun", ["simctl", "delete"]), .mac), kind: .simulatorsUnavailable)
        s.item.path = devices.path
        let tools = FakeTools([{ line in
            guard line == "xcrun simctl delete UDID-1" else { return nil }
            try? FileManager.default.removeItem(at: devices.appending(path: "UDID-1"))
            return ToolOutput(status: 0, stdout: "")
        }])
        let result = await executor(tools).perform(s, previewTime: .now)
        guard case .done(let measured?) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertGreaterThanOrEqual(measured, 50_000, "measured from the folder, not the scan's 5,000 bytes")
    }

    func testAFailureStopsTheRest() async {
        let tools = FakeTools([{ $0.hasPrefix("go") ? ToolOutput(status: 1, stdout: "", stderr: "boom") : nil }])
        let failing = step([Target("x")], action: .runOnTargets(Command("go", ["clean"]), .mac), kind: .goBuildCache)
        let run = await executor(tools).run(plan([failing, nixStep([Target(nixPathPrefix + "y")])]), stop: StopSignal())
        XCTAssertEqual(run.steps[0].outcome, .failed(error: "boom"))
        XCTAssertEqual(run.steps[1].outcome, .notRun(reason: "Not started because an earlier step failed or only partly succeeded."))
        XCTAssertEqual(tools.calls, ["go clean x"])
    }

    func testARecheckThatCantListSkipsTheStep() async {
        let tools = FakeTools([{ $0.contains("buildx du") ? ToolOutput(status: 1, stdout: "") : nil }])
        let action = Action.runAfterRecheck(Command("docker", ["--context", "c", "buildx", "prune", "--builder", "c", "-f"]), .containerDisk)
        let result = await executor(tools).perform(step([Target("r1")], action: action, kind: .dockerBuildCache), previewTime: .now)
        guard case .skipped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(tools.calls.contains { $0.contains("prune") })
    }
}

final class VolumeTests: XCTestCase {
    /// On this Mac: each volume reports its own used space, so together they fit in the
    /// container's (statfs reported the whole container for each one).
    func testVolumesFitInTheDisksUsedSpace() async throws {
        let disk = SystemProvider.diskUsage()
        XCTAssertTrue(disk.isValid)
        let data = try XCTUnwrap(SystemProvider.volumeUsed("/System/Volumes/Data"))
        XCTAssertGreaterThan(data, 0)
        // Measured moments apart: allow for files the runner writes in between.
        XCTAssertEqual(Double(try XCTUnwrap(disk.dataVolumeUsed)), Double(data), accuracy: 1e9)
        let result = await SystemProvider().scan(ScanContext(tools: FakeTools(), home: NSTemporaryDirectory(), fullDiskAccess: true))
        let macos = try XCTUnwrap(result.owners.first { $0.id == "macos" })
        XCTAssertEqual(result.coverage.first?.status, .measured, result.coverage.first?.detail ?? "")
        let system = try XCTUnwrap(macos.items.first { $0.name == "System volume" }?.onDisk.bytes)
        XCTAssertGreaterThan(system, 1_000_000_000)
        XCTAssertLessThan(macos.onDisk + data, disk.used + disk.total / 50, "the volumes overlap: some report the container")
    }

    func testFreeSpaceReadsRejectFailuresAndKeepAZero() throws {
        XCTAssertNil(SystemProvider.validCapacity(nil))
        XCTAssertNil(SystemProvider.validCapacity(-1))
        XCTAssertEqual(SystemProvider.validCapacity(0), 0)
        XCTAssertEqual(SystemProvider.validCapacity(5_000_000_000), 5_000_000_000)
        // On this Mac: a real reading, within the disk.
        let free = try XCTUnwrap(SystemProvider.availableCapacity())
        XCTAssertLessThanOrEqual(free, SystemProvider.diskUsage().total)
    }

    func testAFolderIsntAVolume() {
        XCTAssertTrue(SystemProvider.isMountPoint("/"))
        XCTAssertFalse(SystemProvider.isMountPoint(NSTemporaryDirectory()))
        XCTAssertNil(SystemProvider.volumeUsed("/System/Volumes/Data/private"))
    }
}

final class FolderMeasurementsTests: XCTestCase {
    var home: URL!
    let names = (1...10).map { "entry\($0)" }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "macstorage-home-\(UUID().uuidString)")
        for d in ["A", "B", "Downloads"] { try FileManager.default.createDirectory(at: home.appending(path: d), withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    /// Lists `names` everywhere (after `listDelay`) and measures each entry in `delay`,
    /// stopping early when asked. Counts the reads.
    final class Disk: @unchecked Sendable {
        let lock = NSLock()
        var reads: [String] = []
        let names: [String], delay: TimeInterval, listDelay: TimeInterval
        init(names: [String], delay: TimeInterval = 0.002, listDelay: TimeInterval = 0) {
            self.names = names
            self.delay = delay
            self.listDelay = listDelay
        }

        var unlistable = false

        @MainActor func measurements(home: String, flush: Duration = .milliseconds(20)) -> FolderMeasurements {
            FolderMeasurements(home: home, list: { folder in
                self.lock.withLock { self.reads.append(folder) }
                Thread.sleep(forTimeInterval: self.listDelay)
                return self.unlistable ? nil : self.names
            }, measure: { name, _, _, options in
                let end = Date().addingTimeInterval(self.delay)
                while Date() < end { if options.stop?.isStopped == true { return nil }; Thread.sleep(forTimeInterval: 0.001) }
                return FolderEntry(name: name, bytes: 1_000, kind: .personalFiles, isFolder: false)
            }, flushInterval: flush)
        }
    }

    @MainActor func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(60)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor func testALevelIsListedAndMeasured() async throws {
        let m = Disk(names: names).measurements(home: home.path)
        m.open("~/A", owners: [], protected: [])
        try await waitUntil { m.levels["~/A"]?.isMeasuring == false }
        XCTAssertEqual(m.levels["~/A"]?.entries.map(\.name).sorted(), names.sorted())
        XCTAssertEqual(m.levels["~/A"]?.measured, 10)
        XCTAssertNil(m.measuring)
    }

    @MainActor func testLeavingPausesAndReturningResumesWithoutDuplicates() async throws {
        let m = Disk(names: names, delay: 0.03).measurements(home: home.path)
        m.open("~/A", owners: [], protected: [])
        try await waitUntil { (m.levels["~/A"]?.measured ?? 0) >= 3 }
        m.open("~/B", owners: [], protected: [])
        let paused = try XCTUnwrap(m.levels["~/A"])
        XCTAssertFalse(paused.pending.isEmpty, "the rest of A waits")
        XCTAssertGreaterThanOrEqual(paused.entries.count, 3, "what A measured is kept")
        try await waitUntil { m.levels["~/B"]?.isMeasuring == false }
        m.open("~/A", owners: [], protected: [])
        try await waitUntil { m.levels["~/A"]?.isMeasuring == false }
        XCTAssertEqual(m.levels["~/A"]?.entries.map(\.name).sorted(), names.sorted(), "each entry once")
    }

    @MainActor func testForgottenLevelsDontComeBack() async throws {
        let m = Disk(names: names, delay: 0.03).measurements(home: home.path)
        m.open("~/A", owners: [], protected: [])
        try await waitUntil { (m.levels["~/A"]?.measured ?? 0) >= 1 }
        m.forget()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(m.levels.isEmpty, "late results of a forgotten level are dropped")
        XCTAssertNil(m.measuring)
    }

    @MainActor func testALevelLeftWhileListingIsDropped() async throws {
        let m = Disk(names: names, listDelay: 0.2).measurements(home: home.path)
        m.open("~/A", owners: [], protected: [])
        m.open("~/B", owners: [], protected: [])
        XCTAssertNil(m.levels["~/A"])
        try await waitUntil { m.levels["~/B"]?.isMeasuring == false }
        XCTAssertNil(m.levels["~/A"], "its listing arriving late doesn't bring it back")
    }

    @MainActor func testAFolderReplacedByALinkMidLevelStopsThere() async throws {
        let fm = FileManager.default
        let m = Disk(names: names, delay: 0.03).measurements(home: home.path)
        m.open("~/A", owners: [], protected: [])
        try await waitUntil { (m.levels["~/A"]?.measured ?? 0) >= 2 }
        try fm.moveItem(at: home.appending(path: "A"), to: home.appending(path: "A-moved"))
        try fm.createSymbolicLink(atPath: home.appending(path: "A").path, withDestinationPath: home.appending(path: "B").path)
        try await waitUntil { m.levels["~/A"]?.problem != nil }
        XCTAssertEqual(m.levels["~/A"]?.problem, .notAFolder)
        XCTAssertNil(m.measuring)
    }

    func testMergedEntriesStayLargestFirst() {
        func e(_ n: String, _ b: Int64?) -> FolderEntry { FolderEntry(name: n, bytes: b, kind: .apps) }
        let merged = FolderMeasurements.merge([e("a", 9), e("b", 5), e("c", nil)], [e("d", 7), e("e", 1)])
        XCTAssertEqual(merged.map(\.name), ["a", "d", "b", "e", "c"])
    }

    @MainActor func testReturningWithinAFlushRecordsEachEntryOnce() async throws {
        // The paused run's last batch arrives after the resumed run has started.
        let m = Disk(names: names, delay: 0.02).measurements(home: home.path, flush: .milliseconds(300))
        m.open("~/A", owners: [], protected: [])
        try await Task.sleep(for: .milliseconds(100))
        m.open("~/B", owners: [], protected: [])
        m.open("~/A", owners: [], protected: [])
        try await waitUntil { m.levels["~/A"]?.isMeasuring == false }
        XCTAssertEqual(m.levels["~/A"]?.entries.map(\.name).sorted(), names.sorted())
    }

    @MainActor func testAFolderThatCantBeListedSaysSo() async throws {
        let disk = Disk(names: names)
        disk.unlistable = true
        let m = disk.measurements(home: home.path)
        m.open("~/A", owners: [], protected: [])
        try await waitUntil { m.levels["~/A"]?.problem != nil }
        XCTAssertEqual(m.levels["~/A"]?.problem, .unreadable)
        XCTAssertNil(m.measuring)
    }

    @MainActor func testAnEntryMeasuredWhileItsFolderWasReplacedIsDiscarded() async throws {
        let a = home.appending(path: "A"), moved = home.appending(path: "A-moved"), elsewhere = home.appending(path: "B").path
        // The swap happens during the second entry's walk.
        let m = FolderMeasurements(home: home.path, list: { _ in ["one", "two", "three"] }, measure: { name, _, _, _ in
            if name == "two" {
                try? FileManager.default.moveItem(at: a, to: moved)
                try? FileManager.default.createSymbolicLink(atPath: a.path, withDestinationPath: elsewhere)
            }
            return FolderEntry(name: name, bytes: 1_000, kind: .personalFiles, isFolder: false)
        }, flushInterval: .milliseconds(10))
        m.open("~/A", owners: [], protected: [])
        try await waitUntil { m.levels["~/A"]?.problem != nil }
        XCTAssertEqual(m.levels["~/A"]?.problem, .notAFolder)
        XCTAssertTrue(m.levels["~/A"]?.entries.isEmpty ?? true, "nothing measured through the link is shown")
    }

    @MainActor func testALargeFolderIsMeasuredCompletely() async throws {
        // Real files: 20,000 entries listed, measured, merged and counted.
        let big = home.appending(path: "A")
        for i in 0..<20_000 { FileManager.default.createFile(atPath: big.appending(path: "f\(i)").path, contents: Data([1])) }
        let m = FolderMeasurements(home: home.path, flushInterval: .milliseconds(250))
        let started = Date()
        m.open("~/A", owners: [], protected: [])
        try await waitUntil { m.levels["~/A"]?.isMeasuring == false }
        XCTAssertEqual(m.levels["~/A"]?.entries.count, 20_000)
        XCTAssertEqual(m.levels["~/A"]?.measured, 20_000)
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
    }

    @MainActor func testARefusedFolderIsNeverRead() async throws {
        let disk = Disk(names: names)
        let m = disk.measurements(home: home.path)
        m.open("~/Downloads", owners: [], protected: [home.appending(path: "Downloads").path])
        m.open("~/missing", owners: [], protected: [])
        XCTAssertEqual(m.levels["~/Downloads"]?.problem, .needsFullDiskAccess)
        XCTAssertEqual(m.levels["~/missing"]?.problem, .notAFolder)
        XCTAssertTrue(disk.lock.withLock { disk.reads.isEmpty })
    }
}

final class ScannerTests: XCTestCase {
    struct Slow: Provider {
        let area = "Slow"
        func scan(_ ctx: ScanContext) async -> ProviderResult {
            while !ctx.stop.isStopped { try? await Task.sleep(for: .milliseconds(20)) }
            return ProviderResult()
        }
    }

    struct Quick: Provider {
        let area = "Quick"
        func scan(_ ctx: ScanContext) async -> ProviderResult {
            let fact = Fact(.appLogs, onDisk: .bytes(1_000), targets: [])
            return ProviderResult(owners: [Owner(id: "quick", name: "Quick", kind: .system, location: "", items: [Rules.item(fact)])],
                                  coverage: [CoverageEntry(area: area, status: .measured, detail: "")])
        }
    }

    final class Seen: @unchecked Sendable {
        let lock = NSLock()
        var progress: [ScanProgress] = []
    }

    func testAStoppedScanKeepsWhatFinishedAndMarksTheRest() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "scan-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let context = ScanContext(tools: FakeTools(), home: home.path, fullDiskAccess: true)
        let seen = Seen()
        let scan = Task { await Scanner(providers: [Quick(), Slow()]).scan(context) { p in seen.lock.withLock { seen.progress.append(p) } } }
        try await Task.sleep(for: .milliseconds(300))
        let partial = try XCTUnwrap(seen.lock.withLock { seen.progress.last }).partialSnapshot()
        XCTAssertEqual(partial.owners.map(\.id), ["quick"], "results appear as each area finishes")
        XCTAssertTrue(partial.isPartial)
        context.stop.stop()
        let result = await scan.value
        XCTAssertTrue(result.isPartial)
        XCTAssertEqual(Set(result.unfinishedAreas), ["Folder sizes"])
    }
}

final class HistoryStoreTests: XCTestCase {
    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "macstorage-store-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    func bigRun(freeSpace: FreeSpace? = nil) -> RunRecord {
        let targets = (0..<300).map { Target("/cache/file-\($0)", bytes: 1) }
        let item = Item(id: "o/big", kind: .goBuildCache, name: "Big", onDisk: .bytes(300), reclaimable: .bytes(300), tier: .safe,
                        explanation: "", targets: targets)
        let step = CleanupStep(item: item, ownerName: "O", approvedTargets: targets, expectedBytes: 300, destination: .mac)
        let executed = (0..<10).map { "tool --delete batch-\($0)" }
        return RunRecord(started: Date(timeIntervalSince1970: 1_800_000_000), finished: Date(timeIntervalSince1970: 1_800_000_100),
                         steps: [.init(step: step, outcome: .done(measured: 300), executed: executed)], freeSpace: freeSpace)
    }

    func testReadingsSurviveCompactionALaterDeletionAndAReload() throws {
        let opening = FreeSpace(before: 24_000_000_000, after: 27_000_000_000)
        let run = bigRun(freeSpace: opening)
        try HistoryStore(folder: folder).save(run)
        var compact = try XCTUnwrap(HistoryStore(folder: folder).loadHistory().runs.first)
        XCTAssertEqual(compact.freeSpace, opening)
        XCTAssertEqual(compact.steps[0].step.approvedTargets.count, 200)
        // A later deletion, recorded from History after a relaunch.
        let event = RunRecord.TrashDeletion(date: Date(timeIntervalSince1970: 1_800_086_400), deleted: [], refused: ["/gone"],
                                            freeSpace: FreeSpace(before: 30_000_000_000, after: 36_000_000_000))
        compact.trashDeletions.append(event)
        try HistoryStore(folder: folder).save(compact)

        let reloaded = HistoryStore(folder: folder)
        let full = try XCTUnwrap(reloaded.fullRun(run.id))
        XCTAssertEqual(full.freeSpace, opening, "the run's own readings don't change")
        XCTAssertEqual(full.trashDeletions, [event])
        XCTAssertEqual(full.steps[0].step.approvedTargets.count, 300)
        let history = try XCTUnwrap(reloaded.loadHistory().runs.first)
        XCTAssertEqual(history.freeSpace, opening)
        XCTAssertEqual(history.trashDeletions, [event])
        XCTAssertTrue(reloaded.recoverJournaledRuns().isEmpty)
    }

    func testSavingAgainAfterAFailureStoresTheRecordsReadings() throws {
        let store = HistoryStore(folder: folder)
        try FileManager.default.createDirectory(at: folder.appending(path: "Runs"), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: folder.appending(path: "history.json"))
        chmod(folder.path, 0o555)   // history.json can't be set aside, so the first save fails
        defer { chmod(folder.path, 0o755) }
        let run = bigRun(freeSpace: FreeSpace(before: 24_000_000_000, after: nil))
        XCTAssertThrowsError(try store.save(run))
        chmod(folder.path, 0o755)
        try store.save(run)   // the app's retry saves the same record
        XCTAssertEqual(store.fullRun(run.id)?.freeSpace, run.freeSpace)
        XCTAssertEqual(store.loadHistory().runs.first?.freeSpace, run.freeSpace)
    }

    func testARecordWithoutReadingsOpensAsBeforeAndIsntRewritten() throws {
        let store = HistoryStore(folder: folder)
        var run = bigRun()
        run.trashDeletions = [.init(date: Date(timeIntervalSince1970: 1_800_086_400), deleted: [], refused: ["/gone"])]
        let receipt = try XCTUnwrap(try store.save(run))
        let files = [folder.appending(path: "history.json"), folder.appending(path: "Runs/\(run.id.uuidString).json"), receipt]
        for url in files.prefix(2) {
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("freeSpace"), "the keys are absent, as the previous release wrote it")
        }
        // A current receipt in the old format survives even when today's renderer differs.
        try Data("Earlier receipt".utf8).write(to: receipt)
        let written = try files.map { try Data(contentsOf: $0) }

        let upgraded = HistoryStore(folder: folder)
        XCTAssertTrue(upgraded.recoverJournaledRuns().isEmpty, "nothing is regenerated on upgrade")
        let compact = try XCTUnwrap(upgraded.loadHistory().runs.first)
        XCTAssertNil(compact.freeSpace)
        XCTAssertNil(compact.trashDeletions.first?.freeSpace)
        XCTAssertNil(upgraded.fullRun(run.id)?.freeSpace)
        XCTAssertEqual(try upgraded.receipt(compact), receipt)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, written)
    }

    func testAReceiptFromOnlyTheCompactCopySaysItsPartial() throws {
        let store = HistoryStore(folder: folder)
        let compact = HistoryStore.compacted(bigRun(freeSpace: FreeSpace(before: 1_000, after: 2_000)))
        XCTAssertNil(try store.save(compact), "with no full record, only History gets the copy")
        XCTAssertNil(store.fullRun(compact.id))
        let text = try String(contentsOf: try store.receipt(compact), encoding: .utf8)
        XCTAssertTrue(text.contains("Partial receipt. The full list isn't available."))
        XCTAssertTrue(text.contains("Approved targets still on record:"))
        XCTAssertFalse(text.contains("Approved (200"))
        XCTAssertFalse(text.contains("/cache/file-299"))
        let fullReceipt = try XCTUnwrap(try HistoryStore(folder: folder.appending(path: "other")).save(bigRun()))
        XCTAssertFalse(try String(contentsOf: fullReceipt, encoding: .utf8).contains("Partial receipt"))
    }

    func testHistoryKeepsACompactCopyAndTheRunFileKeepsEverything() throws {
        let store = HistoryStore(folder: folder)
        let run = bigRun()
        let receipt = try XCTUnwrap(try store.save(run))
        let compact = try XCTUnwrap(store.loadHistory().runs.first)
        XCTAssertTrue(compact.isCompact)
        XCTAssertEqual(compact.steps[0].step.approvedTargets.count, 200)
        XCTAssertTrue(compact.steps[0].step.item.targets.isEmpty)
        XCTAssertEqual(compact.steps[0].executed.count, 4)
        let full = try XCTUnwrap(store.fullRun(run.id))
        XCTAssertFalse(full.isCompact)
        XCTAssertEqual(full.steps[0].step.approvedTargets, run.steps[0].step.approvedTargets)
        XCTAssertEqual(full.steps[0].executed, run.steps[0].executed)
        XCTAssertTrue(try String(contentsOf: receipt, encoding: .utf8).contains("/cache/file-299"))
    }

    func testAReceiptIsNeverRewrittenFromTheCompactCopy() throws {
        let store = HistoryStore(folder: folder)
        let run = bigRun()
        let written = try XCTUnwrap(try store.save(run))
        let compact = try XCTUnwrap(store.loadHistory().runs.first)
        XCTAssertEqual(try store.receipt(compact), written)
        XCTAssertTrue(try String(contentsOf: written, encoding: .utf8).contains("/cache/file-299"))
    }

    func testAJournaledRunThatNeverFinishedIsRecovered() throws {
        let store = HistoryStore(folder: folder)
        let run = bigRun()
        try store.journal(run)
        XCTAssertTrue(store.loadHistory().runs.isEmpty, "the journal doesn't touch history")
        XCTAssertEqual(store.recoverJournaledRuns().map(\.id), [run.id])
        XCTAssertEqual(store.loadHistory().runs.map(\.id), [run.id])
        XCTAssertTrue(store.recoverJournaledRuns().isEmpty)
    }

    func testHistoryCatchesUpWithANewerFullRecord() throws {
        let store = HistoryStore(folder: folder)
        var run = bigRun()
        try store.save(run)
        Thread.sleep(forTimeInterval: 0.05)
        run.trashDeletions.append(.init(date: .now, deleted: [], refused: ["/gone"]))
        try store.journal(run)   // the full record moved on; History still has the old copy
        XCTAssertEqual(store.loadHistory().runs.first?.trashDeletions.count, 0)
        XCTAssertEqual(store.recoverJournaledRuns().map(\.id), [run.id])
        XCTAssertEqual(store.loadHistory().runs.first?.trashDeletions.count, 1)
        XCTAssertTrue(store.recoverJournaledRuns().isEmpty, "nothing left to reconcile")
    }

    func testAnUnrelatedSaveDoesntHideAnOutOfDateCopy() throws {
        let store = HistoryStore(folder: folder)
        var run = bigRun()
        try store.save(run)
        run.trashDeletions.append(.init(date: .now, deleted: [], refused: ["/gone"]))
        try store.journal(run)                       // A's full record moves on
        Thread.sleep(forTimeInterval: 0.05)
        try store.save(Demo.snapshot())              // then something else rewrites history.json
        XCTAssertEqual(store.recoverJournaledRuns().map(\.id), [run.id])
        XCTAssertEqual(store.loadHistory().runs.first?.trashDeletions.count, 1)
    }

    func testAStaleReceiptIsWrittenAgainFromTheFullRecord() throws {
        let store = HistoryStore(folder: folder)
        var run = bigRun()
        let first = try XCTUnwrap(try store.save(run))
        Thread.sleep(forTimeInterval: 0.05)
        run.trashDeletions.append(.init(date: .now, deleted: [], refused: ["/gone"]))
        try store.save(run, receipt: false)   // the record moved on, the receipt didn't
        XCTAssertEqual(try store.receipt(run), first)
        XCTAssertTrue(try String(contentsOf: first, encoding: .utf8).contains("/gone"))
    }

    func testSavingACompactCopyNeverTruncatesTheFullRecord() throws {
        let store = HistoryStore(folder: folder)
        let run = bigRun()
        try store.save(run)
        var compact = try XCTUnwrap(store.loadHistory().runs.first)
        compact.trashDeletions.append(.init(date: .now, deleted: [], refused: ["/gone"]))
        try store.save(compact)   // e.g. a retry or a Trash deletion from History after a relaunch
        let full = try XCTUnwrap(store.fullRun(run.id))
        XCTAssertEqual(full.steps[0].step.approvedTargets.count, 300)
        XCTAssertEqual(full.steps[0].executed.count, 10)
        XCTAssertEqual(full.trashDeletions.count, 1)
    }

    func testAnUnreadableHistoryThatCantBeSetAsideIsNotOverwritten() throws {
        let store = HistoryStore(folder: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let history = folder.appending(path: "history.json")
        try Data("not json".utf8).write(to: history)
        try FileManager.default.createDirectory(at: folder.appending(path: "Runs"), withIntermediateDirectories: true)
        chmod(folder.path, 0o555)   // Runs stays writable; history.json can't be moved aside or replaced
        defer { chmod(folder.path, 0o755) }
        let run = bigRun()
        XCTAssertThrowsError(try store.save(run)) { XCTAssertTrue($0 is HistoryStore.StoreError, "\($0)") }
        XCTAssertNotNil(store.fullRun(run.id), "the full record was written; only the history step refused")
        XCTAssertEqual(try String(contentsOf: history, encoding: .utf8), "not json")
    }

    func testALaterTrashDeletionUpdatesTheFullRecord() throws {
        let store = HistoryStore(folder: folder)
        var run = bigRun()
        try store.save(run)
        run.trashDeletions.append(.init(date: .now, deleted: [], refused: ["/gone"]))
        try store.save(run)
        XCTAssertEqual(store.fullRun(run.id)?.trashDeletions.count, 1)
        XCTAssertEqual(store.loadHistory().runs.count, 1)
    }

    func testAnUnreadableHistoryIsMovedAsideNotOverwritten() throws {
        let store = HistoryStore(folder: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: folder.appending(path: "history.json"))
        XCTAssertEqual(store.loadHistory(), History())
        let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("history-unreadable-") }
        XCTAssertEqual(aside.count, 1)
    }
}

final class ShellTests: XCTestCase {
    func testOutputBeyondTheCapIsReportedAsTruncated() async throws {
        let out = try await Shell.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "head -c 20000000 /dev/zero"], environment: [:], timeout: .seconds(30))
        XCTAssertTrue(out.truncated)
        XCTAssertFalse(out.succeeded)
        XCTAssertLessThanOrEqual(out.stdout.utf8.count, Shell.maxOutputBytes)
    }

    func testATimeoutStopsTheProcess() async throws {
        let started = ContinuousClock.now
        let out = try await Shell.run(URL(fileURLWithPath: "/bin/sleep"), ["30"], environment: [:], timeout: .milliseconds(300))
        XCTAssertTrue(out.timedOut)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
    }
}

final class RunningAppsTests: XCTestCase {
    func testCachesMatchByBundleIDNameOrVendor() {
        XCTAssertTrue(RunningApps.matches("com.tinyspeck.slackmacgap", bundleID: "com.tinyspeck.slackmacgap", name: "Slack"))
        XCTAssertTrue(RunningApps.matches("Google", bundleID: "com.google.Chrome", name: "Google Chrome"))
        XCTAssertTrue(RunningApps.matches("JetBrains", bundleID: "com.jetbrains.intellij", name: "IntelliJ IDEA"))
        XCTAssertTrue(RunningApps.matches("Slack", bundleID: "com.tinyspeck.slackmacgap", name: "Slack"))
        XCTAssertFalse(RunningApps.matches("ms-playwright", bundleID: "com.google.Chrome", name: "Google Chrome"))
        XCTAssertFalse(RunningApps.matches("com.google", bundleID: "com.googlex.app", name: "X"))
    }
}

final class NixProviderTests: XCTestCase {
    private let home = "/Users/USER"
    private let link = "/Users/USER/.local/state/nix/profiles/profile-8-link"
    private let path = nixPathPrefix + "sample"
    private let dead = ["nix-store", "--store", "auto", "--gc", "--print-dead"]
    private let size = ["nix-store", "--store", "auto", "-q", "--size"]
    private let roots = ["nix-store", "--store", "auto", "--gc", "--print-roots"]

    private func scan(_ outputs: [ToolOutput]) async -> (ProviderResult, FakeTools) {
        var answers = outputs.makeIterator()
        let tools = FakeTools([{ _ in answers.next() }])
        let context = ScanContext(tools: tools, home: home, fullDiskAccess: false)
        let result = await NixProvider().scanInstalled(context) { (3, true, 10_000) }
        return (result, tools)
    }

    func testAutomaticScanOnlyListsAndSizesLocalDeadPathsInOrder() async throws {
        let paths = (0...1_000).reversed().map { "\(path)-\($0)" }
        let (scan, tools) = await scan([
            ToolOutput(status: 0, stdout: paths.joined(separator: "\n")),
            ToolOutput(status: 0, stdout: String(repeating: "2\n", count: 1_000)),
            ToolOutput(status: 0, stdout: "7"),
        ])
        XCTAssertEqual(tools.invocations.map(\.argv), [dead, size + paths.prefix(1_000), size + paths.suffix(1)])
        XCTAssertEqual(tools.invocations.map(\.timeout), [.seconds(600), .seconds(120), .seconds(120)])
        let items = try XCTUnwrap(scan.owners.first?.items)
        let item = try XCTUnwrap(items.first { $0.kind == .nixDeadPaths })
        XCTAssertEqual(item.onDisk, .bytes(2_007))
        XCTAssertEqual(item.targets.map(\.id), paths)
        XCTAssertTrue(item.action.isLocalNixDelete)
        XCTAssertEqual(items.first { $0.kind == .nixLive }?.onDisk, .bytes(7_993))
        XCTAssertEqual(scan.coverage.first?.status, .measured)
    }

    func testFailedLocalListingHasCoverageWithoutAnOwnerOrFallback() async throws {
        let (scan, tools) = await scan([ToolOutput(status: 1, stdout: path, stderr: "error: unrecognised flag '--store'\nPrivate")])
        XCTAssertEqual(tools.invocations.map(\.argv), [dead])
        XCTAssertTrue(scan.owners.isEmpty)
        let coverage = try XCTUnwrap(scan.coverage.first)
        XCTAssertEqual(coverage.status, .failed)
        XCTAssertTrue(coverage.detail.contains("dead paths") && coverage.detail.contains("local Nix store"))
        XCTAssertFalse(coverage.detail.contains("Private"))
    }

    func testInvalidDeadListingFailsBeforeSizingOrOfferingCleanup() async throws {
        let batch = (0..<1_000).map { "\(path)-\($0)" }.joined(separator: "\n")
        for listing in ["Private", "{censored}", " ", "\n", " " + path, path + " ", path + "\r\n", path + "\n\n",
                        "/Users/Private/result", "/nix/store/short-name", nixPathPrefix + ".hidden", path + "/bin",
                        path + " -> " + path, path + "\0", path + "\nPrivate", path + "\n" + path + "\n",
                        batch + "\n--store", batch + "\n" + path + "-0"] {
            let (scan, tools) = await scan([ToolOutput(status: 0, stdout: listing)])
            XCTAssertEqual(tools.invocations.count, 1)
            XCTAssertEqual(tools.invocations.first?.argv, dead)
            XCTAssertTrue(tools.lookups.all.isEmpty)
            XCTAssertTrue(scan.owners.isEmpty)
            let coverage = try XCTUnwrap(scan.coverage.first)
            XCTAssertEqual(coverage.status, .failed)
            XCTAssertTrue(coverage.detail.contains("dead paths") && coverage.detail.contains("local Nix store"))
            XCTAssertFalse(coverage.detail.contains("Private") || coverage.detail.contains(path))
        }
    }

    func testNoDeadPathsAndRealZeroAndInt64MaxAreMeasured() async {
        let (empty, tools) = await scan([ToolOutput(status: 0, stdout: "")])
        XCTAssertEqual(tools.invocations.map(\.argv), [dead])
        XCTAssertEqual(empty.owners.first?.items.first { $0.kind == .nixDeadPaths }?.onDisk, .bytes(0))
        XCTAssertEqual(empty.coverage.first?.status, .measured)
        for value in [0, Int64.max] {
            let (scan, tools) = await scan([ToolOutput(status: 0, stdout: path + "\n"), ToolOutput(status: 0, stdout: "\(value)\n")])
            XCTAssertEqual(tools.invocations.map(\.argv), [dead, size + [path]])
            XCTAssertEqual(scan.owners.first?.items.first { $0.kind == .nixDeadPaths }?.targets, [Target(path)])
            XCTAssertEqual(scan.owners.first?.items.first { $0.kind == .nixDeadPaths }?.onDisk, .bytes(value))
            XCTAssertEqual(scan.coverage.first?.status, .measured)
        }
    }

    func testBadSizesRejectTheWholeBatchAndLeaveTheRestUnmeasured() async throws {
        let paths = [path, path + "-2"]
        let malformed = ["", "1", "1\n\n2", "1\n2\n3", "1\ninvalid", "1\n-1", "1\n+2", "1\n00", "1\n\(Int64.min)",
                         "1\n9223372036854775808", "\(Int64.max)\n1", "1\n" + String(repeating: "9", count: 1_000)]
        let failed = [ToolOutput(status: 1, stdout: "1\n2"), ToolOutput(status: 0, stdout: "1\n2", timedOut: true),
                      ToolOutput(status: 0, stdout: "1\n2", truncated: true)]
        for output in malformed.map({ ToolOutput(status: 0, stdout: $0) }) + failed {
            let (scan, tools) = await scan([ToolOutput(status: 0, stdout: paths.joined(separator: "\n")), output])
            XCTAssertEqual(tools.invocations.map(\.argv), [dead, size + paths])
            let items = try XCTUnwrap(scan.owners.first?.items)
            XCTAssertEqual(items.first { $0.kind == .nixDeadPaths }?.onDisk, .atLeast(0), output.stdout)
            XCTAssertEqual(items.first { $0.kind == .nixLive }?.onDisk, .notMeasured)
            XCTAssertEqual(scan.coverage.first?.status, .failed)
            XCTAssertTrue(scan.coverage.first?.detail.contains("local Nix store") == true)
        }
    }

    func testCumulativeOverflowKeepsOnlyTheCompleteBatchesOnEitherSide() async {
        let paths = (0...2_000).map { "\(path)-\($0)" }
        let zeros = String(repeating: "0\n", count: 999)
        let (scan, tools) = await scan([
            ToolOutput(status: 0, stdout: paths.joined(separator: "\n")),
            ToolOutput(status: 0, stdout: zeros + "5"),
            ToolOutput(status: 0, stdout: zeros + String(Int64.max)),
            ToolOutput(status: 0, stdout: "8"),
        ])
        XCTAssertEqual(tools.invocations.map(\.argv), [dead, size + paths[..<1_000], size + paths[1_000..<2_000], size + paths[2_000...]])
        XCTAssertEqual(scan.owners.first?.items.first { $0.kind == .nixDeadPaths }?.onDisk, .atLeast(13))
        XCTAssertEqual(scan.owners.first?.items.first { $0.kind == .nixLive }?.onDisk, .notMeasured)
        XCTAssertEqual(scan.coverage.first?.status, .failed)
    }

    func testOneLocalRootPrintPerRequestAndRetryUsesTheSuppliedHome() async {
        let row = "\(link) -> \(path)"
        var answers = [
            ToolOutput(status: 1, stdout: row, stderr: "error: unrecognised flag '--store'\nPrivate"),
            ToolOutput(status: 0, stdout: row),
            ToolOutput(status: 0, stdout: row, stderr: "warning: Private"),
            ToolOutput(status: 0, stdout: ""),
        ].makeIterator()
        let tools = FakeTools([{ _ in answers.next() }])
        let unsupported = await NixProvider.roots(tools: tools, home: home)
        XCTAssertEqual(unsupported, .unsupportedLocalStore)
        XCTAssertEqual(tools.invocations.map(\.argv), [roots])
        guard case .listing(let listing) = await NixProvider.roots(tools: tools, home: home) else { return XCTFail() }
        XCTAssertEqual(listing.status, .complete)
        XCTAssertEqual(listing.groups.first?.roots.first?.kind, .profileGeneration)
        guard case .listing(let warning) = await NixProvider.roots(tools: tools, home: home) else { return XCTFail() }
        XCTAssertEqual(warning.status, .partial)
        XCTAssertEqual(warning.groups, listing.groups)
        guard case .listing(let empty) = await NixProvider.roots(tools: tools, home: home) else { return XCTFail() }
        XCTAssertEqual(empty.status, .empty)
        XCTAssertEqual(tools.invocations.map(\.argv), Array(repeating: roots, count: 4))
        XCTAssertEqual(tools.invocations.map(\.timeout), Array(repeating: .seconds(30), count: 4))
        XCTAssertTrue(tools.lookups.all.isEmpty)
    }

    func testUnusableRootOutputNeverBecomesAListingOrAnUnsupportedStore() async {
        let row = "\(link) -> \(path)"
        let failures: [(String) throws -> ToolOutput?] = [
            { _ in ToolOutput(status: 1, stdout: row, stderr: "error: Private --store auto") },
            { _ in ToolOutput(status: 1, stdout: row, stderr: "error: unrecognised flag '--print-roots'") },
            { _ in ToolOutput(status: 0, stdout: row, timedOut: true) },
            { _ in ToolOutput(status: 0, stdout: row, truncated: true) },
            { _ in ToolOutput(status: 1, stdout: row, stderr: "error: unrecognised flag '--store'", truncated: true) },
            { _ in ToolOutput(status: 0, stdout: "", stderr: "warning: Private") },
            { _ in throw ShellError.toolNotFound("nix-store") },
            { _ in throw CancellationError() },
        ]
        for failure in failures {
            let tools = FakeTools([failure])
            let result = await NixProvider.roots(tools: tools, home: home)
            XCTAssertEqual(result, .listing(.unavailable))
            XCTAssertEqual(tools.invocations.map(\.argv), [roots])
            XCTAssertTrue(tools.lookups.all.isEmpty)
        }
    }

    func testCancellationPreventsLaunchAndDiscardsLateSuccessfulRoots() async {
        let home = home, row = "\(link) -> \(path)"
        let tools = FakeTools([{ _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return ToolOutput(status: 0, stdout: row)
        }])
        let before = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await NixProvider.roots(tools: tools, home: home)
        }.value
        XCTAssertEqual(before, .listing(.unavailable))
        XCTAssertTrue(tools.calls.isEmpty)
        let during = await Task { await NixProvider.roots(tools: tools, home: home) }.value
        XCTAssertEqual(during, .listing(.unavailable))
        XCTAssertEqual(tools.invocations.map(\.argv), [roots])
    }
}

final class ProviderTests: XCTestCase {
    func testBuildOutputWithTrackedFilesIsntOffered() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: "repo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: repo) }
        for name in [".git", "dist", "node_modules"] {
            try FileManager.default.createDirectory(at: repo.appending(path: name), withIntermediateDirectories: true)
        }
        let tools = FakeTools([
            { $0.contains("status") ? ToolOutput(status: 0, stdout: "## main...origin/main\n") : nil },
            { $0.hasSuffix("ls-files -- dist") ? ToolOutput(status: 0, stdout: "dist/app.js\n") : nil },
        ])
        let checkout = await GitProvider().inspect(ScanContext(tools: tools, home: repo.path, fullDiskAccess: true), repo.path, isWorktree: false)
        XCTAssertEqual(checkout.buildOutput.map { ($0.target.id as NSString).lastPathComponent }, ["node_modules"], "a committed dist/ is source")
    }

    func testAFailedDockerListingLeavesItsItemOutAndSaysSo() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "docker-home-\(UUID().uuidString)")
        let tools = FakeTools([
            { $0.contains("context ls") ? ToolOutput(status: 0, stdout: #"{"Name":"c","DockerEndpoint":"unix:///tmp/d.sock"}"#) : nil },
            { $0.contains(" info ") ? ToolOutput(status: 0, stdout: "ENGINE1\tDocker engine\n") : nil },
            { $0.contains("system df") ? ToolOutput(status: 0, stdout: #"{"Type":"Images","TotalCount":"1","Active":"0","Size":"1GB","Reclaimable":"1GB (100%)"}"#) : nil },
            { $0.contains(" images ") ? ToolOutput(status: 1, stdout: "", stderr: "boom") : nil },
        ])
        let result = await DockerProvider().scan(ScanContext(tools: tools, home: home.path, fullDiskAccess: true))
        let kinds = result.owners.flatMap(\.items).map(\.kind)
        XCTAssertFalse(kinds.contains(.dockerUnusedImages), "no empty list presented as nothing to clean")
        XCTAssertTrue(result.coverage.contains { $0.status == .failed })
        XCTAssertTrue(result.owners.first?.hostSizeUnknown == true)
    }

    func testDeviceSupportSortsByOSVersion() {
        XCTAssertEqual(XcodeProvider.osVersion("/x/iOS DeviceSupport/iPhone15,2 17.10 (21C62)"), "17.10")
        XCTAssertEqual(["17.2", "17.10", "16.4"].sorted { $0.compare($1, options: .numeric) == .orderedDescending }, ["17.10", "17.2", "16.4"])
    }

    func testAppKeysStripTeamIDs() {
        XCTAssertEqual(LibraryProvider.appKey("HUAZ8B5R3S.dev.orbstack"), "dev.orbstack")
        XCTAssertEqual(LibraryProvider.appKey("group.com.docker"), "com.docker")
    }
}
