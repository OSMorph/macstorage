import Foundation

/// A realistic, anonymous developer Mac for demo mode, screenshots and tests.
/// Built from facts through the real rules, so it can't drift from them.
public enum Demo {
    static let gb: Int64 = 1_000_000_000
    static func gb(_ v: Double) -> Int64 { Int64(v * 1e9) }
    static func list(_ n: Int, _ make: (Int) -> String, bytes: Int64) -> [Target] {
        (0..<n).map { Target(make($0), bytes: bytes / Int64(max(n, 1))) }
    }
    static func hex(_ i: Int, _ len: Int = 32) -> String {
        var x = UInt64(truncatingIfNeeded: i &* 2_654_435_761 &+ 97)
        var s = ""
        while s.count < len { x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; s += String(x >> 33, radix: 36) }
        return String(s.prefix(len))
    }
    private static func nixHash(_ i: Int) -> String { String(format: "%032ld", i) }

    public static let scanDate = Date(timeIntervalSince1970: 1_795_000_000)

    /// A short sample for the review sheet. The size rows follow the dead paths in order.
    public static func diagnostics() -> Diagnostics.Session {
        let paths = ["/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-sample-tools-1.0",
                     "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-sample-library-2.0"]
        var session = Diagnostics.Session()
        session.record("nix-store", Rules.nixStoreArguments + ["--gc", "--print-dead"], status: .exit(0), elapsed: .seconds(12),
                       stdout: paths.joined(separator: "\n") + "\n")
        session.record("nix-store", Rules.nixStoreArguments + ["-q", "--size"] + paths, status: .exit(0), elapsed: .seconds(4),
                       stdout: "12582912\n4194304\n")
        session.record("go", ["env", "GOCACHE"], status: .exit(0), elapsed: .milliseconds(18),
                       stdout: "/Users/USER/Library/Caches/go-build\n")
        return session
    }

    public static func snapshot() -> Snapshot {
        func owner(_ id: String, _ name: String, _ kind: OwnerKind, _ location: String, note: String? = nil, ownVolume: Bool = false,
                   hostBytes: Int64? = nil, _ facts: [Fact]) -> Owner {
            Owner(id: id, name: name, kind: kind, location: location, note: note, isOwnVolume: ownVolume, hostBytes: hostBytes, items: facts.map(Rules.item))
        }
        let dockerData = "~/Library/Containers/com.docker.docker/Data/vms/0/data"
        let podmanData = "~/.local/share/containers/podman/machine/applehv"
        let pkgs = ["openssl", "python3", "nodejs", "go", "llvm", "git", "curl", "sqlite", "zlib", "cmake", "rustc", "ffmpeg"]
        let owners = [
            owner("downloads", "Downloads", .personalFiles, "~/Downloads", [
                Fact(.downloads, onDisk: .bytes(gb(64)), targets: [
                    Target("~/Downloads/old-backups/", bytes: gb(21.4)), Target("~/Downloads/Xcode_26.1.xip", bytes: gb(11.9)),
                    Target("~/Downloads/ubuntu-24.04-desktop-arm64.iso", bytes: gb(6.1)), Target("~/Downloads/screen-recording.mov", bytes: gb(4.2)),
                    Target("~/Downloads/Docker.dmg", bytes: gb(0.6)),
                ]),
            ]),
            owner("nix", "Nix store", .developerTools, "/nix (its own APFS volume)", ownVolume: true, [
                Fact(.nixDeadPaths, onDisk: .bytes(gb(16.7)), targets: list(30_496, { "/nix/store/\(nixHash($0))-\(pkgs[$0 % pkgs.count])-1.\($0 % 13)" }, bytes: gb(16.7)), counts: ["paths": 30_496]),
                Fact(.nixOldGenerations, onDisk: .notMeasured, reclaimable: .notMeasured, counts: ["generations": 34]),
                Fact(.nixLive, onDisk: .bytes(gb(98))),
            ]),
            owner("docker", "Docker Desktop", .developerTools, "~/Library/Containers/com.docker.docker", note: "One VM disk file, Docker.raw: 64 GB logical, 50.1 GB on disk.",
                  hostBytes: gb(50.1), [
                Fact(.dockerBuildCache, onDisk: .bytes(gb(24.3)), reclaimable: .bytes(gb(21.5)), targets: list(737, { "cache record \(hex($0 + 1000, 12))" }, bytes: gb(21.5)), root: "desktop-linux", path: dockerData, counts: ["records": 737]),
                Fact(.dockerUnusedImages, onDisk: .bytes(gb(8.3)), reclaimable: .bytes(gb(7.5)), targets: list(23, { "image-\($0):old \(hex($0 + 2000, 12))" }, bytes: gb(7.5)), root: "desktop-linux", path: dockerData, counts: ["unused": 23, "total": 44]),
                Fact(.dockerStoppedContainers, onDisk: .bytes(110_000_000), targets: list(31, { "api-\($0 + 1)" }, bytes: 40_000_000), root: "desktop-linux", path: dockerData, counts: ["stopped": 31, "total": 58]),
                Fact(.dockerUnusedVolumes, onDisk: .bytes(gb(3)), targets: list(20, { "pgdata-\(hex($0 + 3000, 6))" }, bytes: gb(2.1)), root: "desktop-linux", path: dockerData, counts: ["unused": 20, "total": 25]),
                Fact(.dockerDiskSlack, onDisk: .bytes(gb(14.4)), path: dockerData),
            ]),
            owner("podman:podman-machine-default", "Podman", .developerTools, "~/.local/share/containers/podman/machine/applehv",
                  note: "One VM disk file, podman-machine-default-arm64.raw: 100 GB logical, 9.4 GB on disk.", hostBytes: gb(9.4), [
                Fact(.podmanUnusedImages, key: "podman-machine-default", onDisk: .bytes(gb(6.1)), reclaimable: .bytes(gb(3.8)),
                     targets: list(9, { "localhost/service-\($0 + 1):dev" }, bytes: gb(3.8)), root: "podman-machine-default", path: podmanData, counts: ["unused": 9, "total": 15]),
                Fact(.podmanStoppedContainers, key: "podman-machine-default", onDisk: .bytes(60_000_000), targets: list(4, { "worker-\($0 + 1)" }, bytes: 20_000_000),
                     root: "podman-machine-default", path: podmanData, counts: ["stopped": 4, "total": 6]),
                Fact(.podmanUnusedVolumes, key: "podman-machine-default", onDisk: .bytes(gb(1.6)), targets: list(2, { "cache-\(hex($0 + 4000, 6))" }, bytes: gb(0.9)),
                     root: "podman-machine-default", path: podmanData, counts: ["unused": 2, "total": 5]),
                Fact(.dockerDiskSlack, onDisk: .bytes(gb(1.6)), path: podmanData),
            ]),
            owner("slack", "Slack", .apps, "~/Library/Containers/com.tinyspeck.slackmacgap", [
                Fact(.appCache, key: "slack", onDisk: .bytes(gb(3.2)), targets: [Target("~/Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Caches", bytes: gb(3.2))]),
                Fact(.appData, key: "slack", onDisk: .bytes(gb(5.1))),
            ]),
            owner("go", "Go", .developerTools, "~/go/pkg/mod, ~/Library/Caches/go-build", [
                Fact(.goModuleCache, onDisk: .bytes(gb(10.5)), targets: list(2_140, { "~/go/pkg/mod/github.com/example/module\($0 % 97)@v1.\($0 % 40).\($0 % 9)" }, bytes: gb(10.5)), root: "~/go/pkg/mod"),
                Fact(.goBuildCache, onDisk: .bytes(gb(3)), targets: list(32_026, { "~/Library/Caches/go-build/\(hex($0 + 4000, 2))/\(hex($0 + 4000))-d" }, bytes: gb(3)), root: "~/Library/Caches/go-build"),
            ]),
            owner("git", "Git checkouts", .developerTools, "88 checkouts in ~/Developer", note: "61 repos and 27 worktrees. 15.2 GB if shared blocks were counted per copy.", [
                Fact(.gitBuildOutput, onDisk: .bytes(gb(3.9)), targets: list(22, { "~/Developer/project-\($0)/node_modules" }, bytes: gb(3.9)), counts: ["checkouts": 22]),
                Fact(.gitUnsavedWork, onDisk: .bytes(gb(5.6)), counts: ["checkouts": 31]),
                Fact(.gitRecent, onDisk: .bytes(gb(1.2))),
            ]),
            owner("node", "Node.js", .developerTools, "~/.npm, ~/Library/pnpm", [
                Fact(.npmCache, onDisk: .bytes(gb(5.6)), targets: list(1_800, { "~/.npm/_cacache/content-v2/sha512/\(hex($0 + 5000, 2))/\(hex($0 + 5000))" }, bytes: gb(5.6)), root: "~/.npm/_cacache"),
                Fact(.pnpmStore, onDisk: .bytes(gb(2.8)), reclaimable: .bytes(gb(1))),
            ]),
            owner("chrome", "Google Chrome", .apps, "~/Library/Caches/Google", [
                Fact(.appCache, key: "chrome", onDisk: .bytes(gb(2.3)), targets: [Target("~/Library/Caches/Google/Chrome", bytes: gb(2.3))]),
            ]),
            owner("python", "Python", .developerTools, "~/.cache/uv, ~/Library/Caches/pip", [
                Fact(.uvCache, onDisk: .bytes(350_000_000), sharedBytes: gb(2.9), targets: list(1_200, { "~/.cache/uv/archive-v0/\(hex($0 + 6000, 21))" }, bytes: 350_000_000), root: "~/.cache/uv"),
                Fact(.pipCache, onDisk: .bytes(400_000_000), targets: list(412, { "~/Library/Caches/pip/http-v2/\(hex($0 + 7000))" }, bytes: 400_000_000), root: "~/Library/Caches/pip"),
            ]),
            owner("homebrew", "Homebrew", .developerTools, "/opt/homebrew, ~/Library/Caches/Homebrew", [
                Fact(.homebrewOldVersions, onDisk: .bytes(240_000_000), targets: [Target("/opt/homebrew/Library/Homebrew/vendor/portable-ruby/3.3.4_1", bytes: 33_600_000), Target("~/Library/Caches/Homebrew/downloads/node-24.18.0.bottle.tar.gz", bytes: 206_400_000)]),
            ]),
            owner("logs", "Logs", .system, "~/Library/Logs", [
                Fact(.appLogs, onDisk: .bytes(840_000_000), targets: list(884, { "~/Library/Logs/DiagnosticReports/report-\($0).log" }, bytes: 840_000_000)),
            ]),
            owner("macos", "macOS", .system, "System, Preboot, VM and Update volumes", ownVolume: true, [
                Fact(.macOSVolume, onDisk: .bytes(gb(50.5))),
            ]),
        ]
        let disk = DiskUsage(total: gb(994.7), free: gb(512), purgeable: gb(3.4), dataVolumeUsed: gb(285))
        let coverage = [
            CoverageEntry(area: "Full Disk Access", status: .measured, detail: "Granted."),
            CoverageEntry(area: "Docker Desktop", status: .measured, detail: "Running. Two Docker contexts point to the same engine, so it was counted once.", seconds: 4),
            CoverageEntry(area: "Podman", status: .measured, detail: "Running; measured through the podman-machine-default connection.", seconds: 3),
            CoverageEntry(area: "Nix", status: .measured, detail: "Dead paths sized; old generations not measured yet (takes about 30 s).", seconds: 16),
            CoverageEntry(area: "Xcode", status: .skipped, detail: "Not installed (Command Line Tools only)."),
            CoverageEntry(area: "Home folder and Library", status: .measured, detail: "All folders measured.", seconds: 187),
            CoverageEntry(area: "Outside the home folder", status: .notMeasured, detail: "/Applications, /Library and /private/var aren't measured yet; they make up most of \"Not attributed yet\"."),
        ]
        return Snapshot(date: scanDate, scanDuration: 386, disk: disk, owners: owners, coverage: coverage, folders: [
            "~": [
                FolderEntry(name: "Library", bytes: gb(96), kind: .developerTools, owners: [OwnerShare(ownerID: "docker", bytes: gb(50.1)), OwnerShare(ownerID: "slack", bytes: gb(8.3))], isFolder: true),
                FolderEntry(name: "Downloads", bytes: gb(64), kind: .personalFiles, owners: [OwnerShare(ownerID: "downloads", bytes: gb(64))]),
                FolderEntry(name: "Developer", bytes: gb(10.7), kind: .developerTools, owners: [OwnerShare(ownerID: "git", bytes: gb(10.7))]),
                FolderEntry(name: "go", bytes: gb(10.5), kind: .developerTools, owners: [OwnerShare(ownerID: "go", bytes: gb(10.5))]),
                FolderEntry(name: "backup.tar", bytes: gb(2.4), kind: .personalFiles, isFolder: false),
            ],
            "~/Library": [
                FolderEntry(name: "Containers", bytes: gb(52), kind: .developerTools, owners: [OwnerShare(ownerID: "docker", bytes: gb(50.1))]),
                FolderEntry(name: "Caches", bytes: gb(21), kind: .developerTools, owners: [OwnerShare(ownerID: "go", bytes: gb(3)), OwnerShare(ownerID: "slack", bytes: gb(2.1))]),
                FolderEntry(name: "Application Support", bytes: gb(17), kind: .apps, owners: [OwnerShare(ownerID: "slack", bytes: gb(6.2))]),
                FolderEntry(name: "Logs", bytes: 840_000_000, kind: .system, owners: [OwnerShare(ownerID: "logs", bytes: 840_000_000)]),
            ],
        ])
    }

    // MARK: Scan history

    public enum ScanScenario: Sendable {
        case firstScan, legacy, diskUnmeasured, ownerGap, incomparable
    }

    /// Build the walkthrough's large target lists only once. Older readings need just
    /// the compact measurements, never another copy of those lists.
    public static func scanExample(_ scenario: ScanScenario? = nil) -> (snapshot: Snapshot, history: History) {
        var scan = scenario == nil ? snapshot() : exampleSnapshot()
        if scenario == .diskUnmeasured {
            scan.disk = DiskUsage(total: scan.disk.total, free: nil, purgeable: 0, dataVolumeUsed: nil)
            scan.coverage.append(CoverageEntry(area: Snapshot.volumesArea, status: .notMeasured,
                                               detail: "Disk usage unavailable. Free space couldn’t be measured."))
        }
        let latest = ScanSummary(scan)
        let week: TimeInterval = 7 * 86_400
        var prior = latest
        prior.date.addTimeInterval(-week)
        let buildBytes = tenths(9)
        prior.items?["go/goBuildCache"]?.bytes = buildBytes
        prior.owners["go"] = buildBytes
        if let scenario {
            prior.used = gb(210)
            prior.free = scan.disk.total - prior.used
            prior.diskValid = true
            switch scenario {
            case .firstScan:
                return (scan, History(scans: [latest]))
            case .legacy:
                prior.items = nil
                prior.scanDuration = nil
                prior.diskValid = nil
            case .incomparable:
                prior.diskValid = false
                prior.used = 0
                prior.free = 0
                prior.unmeasured = prior.ownerIDs
                prior.owners = [:]
                prior.items = prior.items?.mapValues { var item = $0; item.bytes = nil; return item }
            case .ownerGap:
                var gap = prior
                gap.date.addTimeInterval(-week)
                gap.items?["go/goBuildCache"] = nil
                gap.owners["go"] = nil
                gap.names["go"] = nil
                var older = prior
                older.date.addTimeInterval(-2 * week)
                return (scan, History(scans: [older, gap, prior, latest]))
            case .diskUnmeasured:
                break
            }
            return (scan, History(scans: [prior, latest]))
        }

        prior.items?["go/goModuleCache"]?.bytes = tenths(103)
        prior.owners["go"] = buildBytes + tenths(103)
        // npm survives, but a newly listed pnpm store changes what the total covers.
        prior.items?["node/pnpmStore"] = nil
        prior.items?["node/npmCache"]?.bytes = gb(5)
        prior.owners["node"] = gb(5)
        prior.items?["documents/documents"] = ItemRecord(kind: ItemKind.documents.rawValue, scope: "w", bytes: tenths(14))
        prior.owners["documents"] = tenths(14)
        prior.names["documents"] = "Documents"

        let used: [Int64] = [440, 446, 455, 459, 468, 439, 458, 470]
        let earlier = used.indices.map { i in
            var point = prior
            point.date = scan.date.addingTimeInterval(-Double(used.count - i) * week)
            point.used = used[i] * gb
            point.free = scan.disk.total - point.used
            let downloads = i == 4 ? nil : gb(58) + Int64(i) * 750_000_000
            point.owners["downloads"] = downloads
            if let downloads { point.items?["downloads/downloads"]?.bytes = downloads }
            else {
                point.names["downloads"] = nil
                point.items?["downloads/downloads"] = nil
            }
            return point
        }
        let start = prior.date.addingTimeInterval(20 * 60)
        let root = "~/Library/Caches/go-build"
        var build = Rules.item(Fact(.goBuildCache, onDisk: .bytes(buildBytes),
                                    targets: [Target(root + "/ab/sample-d", bytes: buildBytes)], root: root))
        build.id = "go/goBuildCache"
        let step = CleanupStep(item: build, ownerName: "Go", approvedTargets: build.targets, expectedBytes: buildBytes, destination: .mac)
        let result = RunRecord.StepResult(step: step, outcome: .done(measured: tenths(8)), executed: [executed(step, previewTime: start)])
        let run = RunRecord(id: UUID(uuidString: "00000000-0000-4000-8000-000000001501")!,
                            started: start, finished: start.addingTimeInterval(35), steps: [result])
        return (scan, History(scans: earlier + [latest], runs: [run]))
    }

    public static func history() -> History { scanExample().history }

    // MARK: Direct Nix references

    public enum NixScenario: Sendable {
        case roots, checking, partial, failed, empty, rescan

        public var snapshot: Snapshot {
            var scan = Demo.exampleSnapshot()
            if self == .rescan, let owner = scan.owners.firstIndex(where: { $0.id == "nix" }),
               let item = scan.owners[owner].items.firstIndex(where: { $0.kind == .nixDeadPaths }) {
                scan.owners[owner].items[item].action = .runOnTargets(Command("nix-store", ["--delete"]), .mac)
            }
            return scan.migrated()
        }

        /// The tour can hold a check open until navigation cancels it, without racing a timer.
        public var listing: NixRoots? {
            if self == .checking { return nil }
            if self == .failed { return .unavailable }
            let rows = """
            /nix/var/nix/profiles/per-user/USER/profile-7-link -> /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-sample-tools-1.2
            "/Users/USER/Work tree/result" -> /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-sample-tools-1.2
            /nix/var/nix/profiles/system-42-link -> /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-sample-system-2
            """
            let output = self == .partial ? rows + "\n{censored}" : rows
            return NixRoots.parse(self == .empty ? "" : output, home: "/Users/USER")
        }
    }

    // MARK: Cache history

    public enum CacheScenario: Equatable, Sendable {
        case growth, single, pending, unmeasured
    }

    /// A small Go project. Both caches are safe choices, but only the build cache was cleared.
    public static func cacheExample(_ scenario: CacheScenario) -> (snapshot: Snapshot, history: History) {
        let build = "/Users/USER/Library/Caches/go-build", modules = "/Users/USER/go/pkg/mod"
        let november2 = Date(timeIntervalSince1970: 1_793_620_800) // Noon UTC, 2026
        func scan(_ day: Int, buildBytes: Int64?, free: Int64) -> Snapshot {
            var cache = Fact(.goBuildCache, onDisk: buildBytes.map(Measure.bytes) ?? .notMeasured,
                             targets: buildBytes.map { [Target(build + "/ab/sample-d", bytes: $0)] } ?? [],
                             root: build, resolvedPath: build)
            cache.targetsComplete = buildBytes != nil
            let module = Fact(.goModuleCache, onDisk: .bytes(tenths(16)),
                              targets: [Target(modules + "/example.org/sample@v1.0.0", bytes: tenths(16))],
                              root: modules, resolvedPath: modules)
            let owner = Owner(id: "go", name: "Go", kind: .developerTools, location: "~/Library/Caches/go-build, ~/go/pkg/mod",
                              items: [cache, module].map(Rules.item))
            return Snapshot(date: november2.addingTimeInterval(Double(day - 2) * 86_400), scanDuration: 60,
                            disk: DiskUsage(total: gb(250), free: free, purgeable: 0, dataVolumeUsed: gb(140)),
                            owners: [owner], coverage: [])
        }
        func cleanup(_ scan: Snapshot, id: Int, sizes: CacheSizes, measured: Int64) -> RunRecord {
            let start = scan.date.addingTimeInterval(20 * 60)
            let plan = CleanupPlan(snapshot: scan, selected: ["go/goBuildCache"], picks: [:], previewTime: start)
            let steps = plan.steps.map { step in
                RunRecord.StepResult(step: step, outcome: .done(measured: measured),
                                     executed: [executed(step, previewTime: start)], cacheSizes: sizes)
            }
            return RunRecord(id: UUID(uuidString: "00000000-0000-4000-8000-00000000110\(id)")!,
                             started: start, finished: start.addingTimeInterval(35), steps: steps)
        }

        let first = CacheSizes(before: tenths(30), after: tenths(2), resolvedRoot: build)
        let second = CacheSizes(before: tenths(26), after: tenths(1), resolvedRoot: build)
        let nov2 = scan(2, buildBytes: first.before, free: gb(40))
        let nov5 = scan(5, buildBytes: second.before, free: gb(38))
        var runs = [cleanup(nov5, id: 5, sizes: second, measured: tenths(22))]
        if scenario != .single { runs.append(cleanup(nov2, id: 2, sizes: first, measured: tenths(26))) }
        var scans = [ScanSummary(nov2), ScanSummary(nov5)]
        if scenario == .pending { return (nov5, History(scans: scans, runs: runs)) }
        let nov8 = scan(8, buildBytes: scenario == .unmeasured ? nil : tenths(24), free: gb(39))
        scans.append(ScanSummary(nov8))
        return (nov8, History(scans: scans, runs: runs))
    }

    // MARK: Free space around a cleanup

    /// The walkthrough run's free-space readings. Canned: demo mode reads nothing.
    public static let walkthroughFreeSpace = FreeSpace(before: gb(511.8), after: gb(546.9))

    /// A run starts 20 minutes after the latest scan or event. A Trash deletion is 10
    /// minutes after the latest event in `runs` (the walkthrough scan if nothing ran yet).
    /// Never read from the clock, so dates stay the same across launches and appearances.
    public static func nextRunStart(after runs: [RunRecord], scan: Date = scanDate) -> Date {
        max(scan, latestEvent(runs)).addingTimeInterval(20 * 60)
    }
    public static func nextTrashDeletion(after runs: [RunRecord]) -> Date { latestEvent(runs).addingTimeInterval(10 * 60) }
    static func latestEvent(_ runs: [RunRecord]) -> Date { runs.flatMap { [$0.finished] + $0.trashDeletions.map(\.date) }.max() ?? scanDate }

    /// Separate canned observations. The entries' sizes never determine free space.
    public static func trashDeletion(_ entries: [TrashEntry], in run: RunRecord, date: Date) -> RunRecord.TrashDeletion {
        let readings = run.freeSpace == walkthroughFreeSpace
            ? FreeSpace(before: gb(546.7), after: gb(548.2))
            : FreeSpace(before: gb(26.5), after: gb(30.0))
        return .init(date: date, deleted: entries, refused: [], freeSpace: readings)
    }

    /// Small cleanups of one example Mac, each a whole state for the screenshot tour.
    public enum Scenario: Equatable, Sendable {
        /// 5.0 GB measured by tools on the Mac, 8.0 GB moved to the Trash (2.0 GB of it
        /// picked files) and 12.0 GB inside container VMs; free space rose from 24.0 to 27.0 GB.
        case example
        /// The example after a later confirmation deleted the 6.0 GB of caches from the Trash
        /// (free space 26.5 → 30.0 GB, a day later). The 2.0 GB of picked files remain.
        case exampleAfterTrash
        /// The example's steps, but free space fell from 24.0 to 22.5 GB.
        case freeSpaceDown
        /// The example's steps with only the reading before; the one after failed.
        case readingMissing
        /// The second step failed with a long error, so the rest didn't start.
        case failed
        /// The compact copy History keeps of `exampleAfterTrash`, its full record gone.
        case partialReceipt
    }

    /// Exact sizes in tenths of a gigabyte, so the example's totals add up byte for byte.
    static func tenths(_ t: Int64) -> Int64 { t * 100_000_000 }

    /// When the example Mac was scanned: a scan of its own, two days after the walkthrough's.
    public static let exampleScanDate = scanDate.addingTimeInterval(2 * 86_400)

    /// The example Mac: few targets per item, so lists stay short.
    public static func exampleSnapshot() -> Snapshot {
        func owner(_ id: String, _ name: String, _ kind: OwnerKind, _ location: String, hostBytes: Int64? = nil, ownVolume: Bool = false, _ facts: [Fact]) -> Owner {
            Owner(id: id, name: name, kind: kind, location: location, isOwnVolume: ownVolume, hostBytes: hostBytes, items: facts.map(Rules.item))
        }
        let dockerData = "~/Library/Containers/com.docker.docker/Data/vms/0/data"
        let podmanData = "~/.local/share/containers/podman/machine/applehv"
        let owners = [
            owner("go", "Go", .developerTools, "~/Library/Caches/go-build", [
                Fact(.goBuildCache, onDisk: .bytes(tenths(20)), targets: list(4, { "~/Library/Caches/go-build/\(hex($0 + 9000, 2))" }, bytes: tenths(20)), root: "~/Library/Caches/go-build"),
            ]),
            owner("nix", "Nix store", .developerTools, "/nix (its own APFS volume)", ownVolume: true, [
                Fact(.nixDeadPaths, onDisk: .bytes(tenths(34)), targets: list(3, { "/nix/store/\(nixHash($0 + 91_000))-sample-1.\($0)" }, bytes: tenths(34)), counts: ["paths": 3]),
                Fact(.nixLive, onDisk: .bytes(tenths(400))),
            ]),
            owner("chat", "Chat app", .apps, "~/Library/Caches/com.example.chat", [
                Fact(.appCache, key: "chat", onDisk: .bytes(tenths(35)), targets: [Target("~/Library/Caches/com.example.chat", bytes: tenths(35))]),
            ]),
            owner("logs", "Logs", .system, "~/Library/Logs", [
                Fact(.appLogs, onDisk: .bytes(tenths(25)), targets: [Target("~/Library/Logs/sample-service", bytes: tenths(15)), Target("~/Library/Logs/sample-agent", bytes: tenths(10))]),
            ]),
            owner("docker", "Docker Desktop", .developerTools, "~/Library/Containers/com.docker.docker", hostBytes: tenths(180), [
                Fact(.dockerBuildCache, onDisk: .bytes(tenths(110)), reclaimable: .bytes(tenths(100)), targets: list(6, { "cache record \(hex($0 + 9200, 12))" }, bytes: tenths(100)),
                     root: "desktop-linux", path: dockerData, counts: ["records": 6]),
                Fact(.dockerDiskSlack, onDisk: .bytes(tenths(70)), path: dockerData),
            ]),
            owner("podman:sample", "Podman", .developerTools, podmanData, hostBytes: tenths(60), [
                Fact(.podmanUnusedImages, key: "sample", onDisk: .bytes(tenths(40)), reclaimable: .bytes(tenths(35)), targets: list(2, { "localhost/sample-\($0 + 1):dev" }, bytes: tenths(35)),
                     root: "sample", path: podmanData, counts: ["unused": 2, "total": 3]),
                Fact(.dockerDiskSlack, onDisk: .bytes(tenths(20)), path: podmanData),
            ]),
            owner("downloads", "Downloads", .personalFiles, "~/Downloads", [
                Fact(.downloads, onDisk: .bytes(tenths(90)), targets: [
                    Target("~/Downloads/sample-dataset.zip", bytes: tenths(12)), Target("~/Downloads/installer.dmg", bytes: tenths(8)),
                    Target("~/Downloads/archive.tar", bytes: tenths(30)),
                ]),
            ]),
        ]
        let disk = DiskUsage(total: tenths(2451), free: tenths(240), purgeable: tenths(6), dataVolumeUsed: tenths(1800))
        return Snapshot(date: exampleScanDate, scanDuration: 142, disk: disk, owners: owners,
                        coverage: [CoverageEntry(area: "Full Disk Access", status: .measured, detail: "Granted.")])
    }

    /// The scenario's cleanup of the example Mac, the latest first in its History.
    public static func exampleHistory(_ scenario: Scenario) -> History {
        History(scans: [ScanSummary(exampleSnapshot())], runs: [exampleRun(scenario)])
    }

    /// The scenario's cleanup: every automatic item ticked and two downloads picked, run
    /// 20 minutes after the example scan.
    public static func exampleRun(_ scenario: Scenario) -> RunRecord {
        switch scenario {
        case .exampleAfterTrash:
            var run = exampleRun(.example)
            run.trashDeletions.append(trashDeletion(run.stillInTrash.filter { !$0.picked }, in: run, date: run.finished.addingTimeInterval(26 * 3600)))
            return run
        case .partialReceipt:
            var run = exampleRun(.exampleAfterTrash)
            run.isCompact = true
            for i in run.steps.indices { run.steps[i].step.item.targets = [] }
            return run
        case .example, .freeSpaceDown, .readingMissing, .failed:
            break
        }
        let snapshot = exampleSnapshot(), started = exampleScanDate.addingTimeInterval(20 * 60)
        let plan = CleanupPlan(snapshot: snapshot, selected: Set(snapshot.owners.flatMap(\.items).filter(\.isAutomaticCleanup).map(\.id)),
                               picks: ["downloads/downloads": [Target("~/Downloads/sample-dataset.zip"), Target("~/Downloads/installer.dmg")]],
                               previewTime: started)
        let measured: [ItemKind: Int64] = [.goBuildCache: tenths(18), .nixDeadPaths: tenths(32), .dockerBuildCache: tenths(90), .podmanUnusedImages: tenths(30)]
        var stopped = false
        let steps = plan.steps.map { step -> RunRecord.StepResult in
            if stopped { return .init(step: step, outcome: .notRun(reason: "Not started because an earlier step failed or only partly succeeded.")) }
            if step.destination == .trash {
                let moved = step.approvedTargets.map {
                    TrashEntry(original: $0.id, landed: "~/.Trash/" + ($0.id.split(separator: "/").last.map(String.init) ?? $0.id), identity: nil, bytes: $0.bytes ?? 0, picked: step.item.tier == .review)
                }
                return .init(step: step, outcome: .done(measured: moved.map(\.bytes).reduce(0, +)), trashed: moved)
            }
            let command = executed(step, previewTime: started)
            if scenario == .failed, step.item.kind == .nixDeadPaths {
                stopped = true
                let problem = "error: cannot delete path '\(step.approvedTargets[1].id)' since it is still alive. To find out why, use: nix-store --query --roots and nix-store --query --referrers-closure / error: 1 of 3 approved store paths could not be deleted because another profile started using it after the scan"
                return .init(step: step, outcome: .failedWithPossibleRemovals(problem),
                             executed: [command + "   [failed: \(problem)]"])
            }
            return .init(step: step, outcome: .done(measured: measured[step.item.kind]), executed: [command])
        }
        let after: Int64? = switch scenario {
        case .freeSpaceDown: tenths(225)
        case .readingMissing: nil
        case .failed: tenths(257)
        default: tenths(270)
        }
        return RunRecord(id: exampleID(scenario), started: started, finished: started.addingTimeInterval(scenario == .failed ? 41 : 95), steps: steps,
                         freeSpace: FreeSpace(before: tenths(240), after: after))
    }

    /// A fixed ID per run. The example keeps its ID after the later deletion and in its compact copy.
    static func exampleID(_ scenario: Scenario) -> UUID {
        let n = switch scenario {
        case .example, .exampleAfterTrash, .partialReceipt: 1
        case .freeSpaceDown: 2
        case .readingMissing: 3
        case .failed: 4
        }
        return UUID(uuidString: "00000000-0000-4000-8000-00000000000\(n)")!
    }

    /// The command line the executor would record for the step.
    static func executed(_ step: CleanupStep, previewTime: Date) -> String {
        switch step.item.action {
        case .runOnTargets(let c, _): ([c.tool] + c.resolvedArguments(previewTime: previewTime) + step.approvedTargets.map(\.id)).joined(separator: " ")
        case .runAfterRecheck(let c, _), .clearFolder(let c, _, _): ([c.tool] + c.resolvedArguments(previewTime: previewTime)).joined(separator: " ")
        default: step.item.name
        }
    }
}
