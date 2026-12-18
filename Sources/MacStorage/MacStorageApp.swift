import AppKit
import Darwin
import StorageCore
import SwiftUI

/// Launch options:
/// - `--demo`: show sample data and simulate cleanups (nothing is touched).
/// - `--snapshots <empty folder>`: with `--demo` only, walk every screen at the window's default
///   and minimum sizes, save each as a PNG, then quit (used by CI).
/// - `--check-missing-sheet`: with `--demo --snapshots`, ask the tour for a sheet that was never
///   opened. The tour must fail and save nothing (used by CI).
/// - `--appearance light|dark`: force an appearance.
struct LaunchOptions {
    var demo = false
    var snapshots: URL?
    var checkMissingSheet = false
    var appearance: NSAppearance.Name?
    /// Why the app can't start with these options.
    var problem: String?

    static let current = LaunchOptions(CommandLine.arguments)

    init(_ args: [String]) {
        demo = args.contains("--demo")
        checkMissingSheet = args.contains("--check-missing-sheet")
        let folder = args.firstIndex(of: "--snapshots").map { args.indices.contains($0 + 1) && !args[$0 + 1].hasPrefix("--") ? args[$0 + 1] : "" }
        if let folder, !folder.isEmpty { snapshots = URL(fileURLWithPath: folder) }
        if let i = args.firstIndex(of: "--appearance"), args.indices.contains(i + 1) {
            appearance = args[i + 1] == "dark" ? .darkAqua : .aqua
        }
        // Screenshots only ever show sample data: the tour never scans or cleans up this Mac.
        problem = if folder?.isEmpty == true { "--snapshots needs a folder" }
            else if snapshots != nil, !demo { "--snapshots works only with --demo" }
            else if checkMissingSheet, snapshots == nil { "--check-missing-sheet works only with --demo --snapshots" }
            else { nil }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The window's model. Options the app can't start with end it here, before any model exists.
    static let slot: ModelSlot = {
        guard getuid() != 0, geteuid() != 0 else {
            FileHandle.standardError.write(Data("macstorage: open the app as a regular user.\n".utf8))
            exit(77)
        }
        let options = LaunchOptions.current
        if let problem = options.problem {
            FileHandle.standardError.write(Data("macstorage: \(problem)\n".utf8))
            exit(64)
        }
        // Finder doesn't repeat the installer's --demo argument on later launches.
        let preview = Bundle.main.bundleIdentifier == "io.github.osmorph.macstorage.preview"
        return ModelSlot(AppModel(demo: options.demo || preview))
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let options = LaunchOptions.current
        if let name = options.appearance { NSApp.appearance = NSAppearance(named: name) }
        guard options.snapshots != nil else { return }
        Task { await SnapshotTour.run(Self.slot, options) }
    }

    /// Full Disk Access may have been turned on in System Settings meanwhile.
    func applicationDidBecomeActive(_ notification: Notification) { Self.slot.model.refreshAccess() }

    /// Quitting during a cleanup lets the current step finish and the run be recorded first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = Self.slot.model
        if model.isBusy {
            // If the record couldn't be saved, stay open: the results offer to save it again.
            // Once it's done, quitting goes through the unsaved-records question if any remain.
            model.quitWhenDone { saved in
                NSApp.reply(toApplicationShouldTerminate: saved)
                if !saved { DispatchQueue.main.async { NSApp.terminate(nil) } }
            }
            return .terminateLater
        }
        guard !model.unsavedRuns.isEmpty, !model.demo else { return .terminateNow }
        // Records that exist only in memory would be lost.
        let alert = NSAlert()
        alert.messageText = "\(plural(model.unsavedRuns.count, "cleanup record")) couldn't be saved"
        alert.informativeText = "If you quit now, History won't have \(model.unsavedRuns.count == 1 ? "it" : "them"). The cleanups themselves are done."
        alert.addButton(withTitle: "Try Saving Again")
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Task { NSApp.reply(toApplicationShouldTerminate: await model.retryUnsaved()) }
            return .terminateLater
        case .alertSecondButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}

/// Holds the model the window shows. Only the screenshot tour replaces it, to start each pass afresh.
@MainActor @Observable
final class ModelSlot {
    var model: AppModel
    init(_ model: AppModel) { self.model = model }
}

/// The main window's content. A new model brings new views, so no view state carries over.
/// Both sizes are of the window's whole content view, toolbar included.
struct MainContent: View {
    static let defaultSize = CGSize(width: 1280, height: 860)
    static let minimumSize = CGSize(width: 1040, height: 700)
    let slot: ModelSlot
    @State private var insets = EdgeInsets()

    var body: some View {
        RootView(model: slot.model)
            .id(ObjectIdentifier(slot.model))
            // SwiftUI adds the safe area to the frame minimum when it sizes the window.
            // Subtract the actual insets so the toolbar counts toward the minimum only once.
            .frame(minWidth: Self.minimumSize.width - insets.leading - insets.trailing,
                   minHeight: Self.minimumSize.height - insets.top - insets.bottom)
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets = $0 }
    }
}

@main
struct MacStorageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var slot = AppDelegate.slot

    var body: some Scene {
        Window("macstorage", id: "main") {
            MainContent(slot: slot)
        }
        .defaultSize(MainContent.defaultSize)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Scan Again") { slot.model.scan() }.keyboardShortcut("r").disabled(slot.model.scanning != nil || slot.model.demo || slot.model.sheet != nil)
            }
        }
    }
}

extension View {
    /// Marks this view for the screenshot tour, which checks the marker is on screen before a
    /// shot. Only under `--demo --snapshots`: the marker is invisible, takes no clicks and is
    /// hidden from accessibility. Otherwise this adds nothing.
    @ViewBuilder func snapshotMarker(_ name: String) -> some View {
        if SnapshotTour.isActive {
            background(SnapshotMarker(name: name).accessibilityHidden(true).allowsHitTesting(false))
        } else {
            self
        }
    }
}

struct SnapshotMarker: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> SnapshotMarkerView { SnapshotMarkerView() }
    func updateNSView(_ view: SnapshotMarkerView, context: Context) { view.name = name }
}

/// An empty view the tour finds in the window's view hierarchy.
final class SnapshotMarkerView: NSView {
    var name = ""
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Walks every screen and state at the window's default and minimum sizes and saves a PNG of
/// each, for automated QA. Each shot waits, up to a deadline, until its screen is on display and
/// the app is in the state it shows. Anything else fails the tour instead of being saved.
///
/// Each pass shows receipts, cache changes and diagnostics, then walks the sample Mac. Each scenario
/// begins with `start()` for a fresh demo model and calls `shot` with the expected surface and state.
@MainActor
struct SnapshotTour {
    let slot: ModelSlot
    let folder: URL
    let window: NSWindow
    /// The window's content size in this pass, and what its file names add before the appearance.
    let size: CGSize
    let suffix: String
    /// "light" or "dark" when `--appearance` asked for one.
    let appearance: String?
    var model: AppModel { slot.model }

    /// True only for `--demo --snapshots`, the one launch in which views carry markers.
    static let isActive = LaunchOptions.current.demo && LaunchOptions.current.snapshots != nil
    static let deadline: Duration = .seconds(30)
    /// The markers RootView puts on its content: exactly one shows at a time.
    static let roots = Set(AppSection.allCases.map(\.rawValue) + ["welcome"])
    private static let cacheMarkers: Set<String> = ["cache-growth", "cleanup-growth", "owner-growth",
                                                    "cache-single", "cache-pending", "cache-unmeasured"]

    /// What a shot captures.
    enum Surface {
        /// The main window's content with no sheet attached, showing this root (a section or
        /// "welcome") and at least the other markers listed.
        case window(String, also: Set<String> = [])
        /// The sheet attached to the main window, showing this marker and no other.
        case sheet(String)
    }

    struct Failure: Error, CustomStringConvertible { let description: String }
    typealias Shown = (view: NSView, appearance: String)

    static func log(_ message: String) {
        FileHandle.standardError.write(Data("snapshot tour: \(message)\n".utf8))
    }

    /// Takes every shot into `options.snapshots`, then quits. Exits with 1 when a shot fails
    /// and 2 on timeout.
    static func run(_ slot: ModelSlot, _ options: LaunchOptions) async {
        guard let folder = options.snapshots else { return }
        log("started, writing to \(folder.path)")
        let watchdog = Task { try? await Task.sleep(for: .seconds(240)); guard !Task.isCancelled else { return }; log("timed out"); exit(2) }
        defer { watchdog.cancel() }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Only this run's images may end up there.
            guard try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty else { throw Failure(description: "\(folder.path) isn't empty") }
            let window = await mainWindow(slot)
            // Key and active, so the sidebar and controls render as they do in use.
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            let appearance = options.appearance.map { $0 == .darkAqua ? "dark" : "light" }
            for (size, suffix) in [(MainContent.defaultSize, ""), (MainContent.minimumSize, "-min")] {
                let tour = SnapshotTour(slot: slot, folder: folder, window: window, size: size, suffix: suffix, appearance: appearance)
                if options.checkMissingSheet { try await tour.start(); try await tour.checkMissingSheet() }
                try await tour.receipts()
                try await tour.caches()
                try await tour.diagnostics()
                try await tour.start()
                try await tour.walk()
            }
        } catch {
            log("failed: \(error)")
            exit(1)
        }
        log("done")
        NSApp.terminate(nil)
    }

    /// The tour captures the whole content view even when it extends below the display.
    private final class TourWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private static func mainWindow(_ slot: ModelSlot) async -> NSWindow {
        var scene: NSWindow?
        for attempt in 0...20 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(250)) }
            scene = NSApp.windows.first { $0.isVisible && $0.sheetParent == nil && $0.contentView != nil }
            if scene != nil { break }
        }
        let visible = (scene?.screen ?? NSScreen.main)?.visibleFrame
        let size = MainContent.defaultSize
        let geometry = "visible screen \(visible.map { "\($0.size)" } ?? "unavailable"), requested \(size)"
        if let scene, let visible, visible.width >= size.width, visible.height >= size.height {
            log("using SwiftUI window (\(geometry))")
            return scene
        }
        let reason = scene == nil ? "no window appeared" : "default size won't fit"
        log("using tour window (\(reason), \(geometry))")
        // Both hosts observe the same slot. Detach the scene before it can present a second sheet.
        scene?.orderOut(nil)
        scene?.contentView = nil

        // Like the app's own window, the content view spans the toolbar from the start, so the
        // content size is the whole window's and adding the toolbar later doesn't change it.
        let window = TourWindow(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
        if let visible { window.setFrameTopLeftPoint(NSPoint(x: visible.minX, y: visible.maxY)) }
        let host = NSHostingView(rootView: MainContent(slot: slot))
        // Pass MainContent's minimum through to the fallback window.
        host.sizingOptions = [.minSize]
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// Starts a pass or scenario afresh: no sheet, a new demo model (the sample scan and history,
    /// the usual ticks, nothing picked, selected or opened) and the window at the pass's size.
    func start(_ scenario: Demo.Scenario? = nil, cacheScenario: Demo.CacheScenario? = nil) async throws {
        model.sheet = nil
        slot.model = AppModel(demo: true, scenario: scenario, cacheScenario: cacheScenario)
        window.setContentSize(size)
        _ = try await waitFor(.window("overview"), "start\(suffix)", settle: .milliseconds(300)) { model.sheet == nil && model.section == .overview }
    }

    /// For `--check-missing-sheet`: asks for the preview sheet without opening it. The shot must
    /// fail with "missing attached sheet" and save nothing.
    private func checkMissingSheet() async throws {
        model.section = .cleanup
        try await shot("sheet-preview", .sheet("preview"))
        throw Failure(description: "sheet-preview: captured a sheet that was never opened")
    }

    /// One example cleanup per state, in the results sheet or opened in History. Each starts
    /// from a fresh model, so no sheet, view state, confirmation or pick carries over: several
    /// show the same run. The shot checks the record shown is the scenario's, with its figures.
    private func receipts() async throws {
        let cases: [(state: String, scenario: Demo.Scenario, surface: Surface)] = [
            ("results-free-gap", .example, .sheet("results")),
            ("results-free-down", .freeSpaceDown, .sheet("results")),
            ("results-unmeasured", .readingMissing, .sheet("results")),
            ("results-failed", .failed, .sheet("results")),
            ("results-trash-confirm", .example, .sheet("trash-confirm")),
            ("results-after-trash", .exampleAfterTrash, .sheet("after-trash")),
            ("history-receipt-open", .exampleAfterTrash, .window("history", also: ["receipt-open"])),
            ("history-receipt-partial", .partialReceipt, .window("history", also: ["receipt-partial"])),
        ]
        for c in cases {
            let name = c.state + suffix, run = Demo.exampleRun(c.scenario)
            let inHistory = if case .window = c.surface { true } else { false }
            let confirm = c.state == "results-trash-confirm"
            try await start(c.scenario)
            guard let loaded = model.history.runs.first else { throw Failure(description: "\(name): no demo run") }
            if inHistory {
                model.section = .history
                model.openRunID = loaded.id
            } else {
                model.sheet = .results(loaded)
            }
            let shown = { inHistory ? model.sheet == nil && model.history.runs == [run] : model.sheet == .results(run) }
            if confirm {
                // Opened on results already showing, as the button does; nothing is ticked.
                _ = try await waitFor(.sheet("results"), name, settle: .milliseconds(300)) { shown() && model.confirmingTrashRunID == nil }
                model.confirmingTrashRunID = run.id
            }
            try await shot(c.state, c.surface) { shown() && model.picks.isEmpty && model.confirmingTrashRunID == (confirm ? run.id : nil) }
        }
    }

    /// Follow See history and View cache with the same two checkboxes still ticked.
    /// The other observations belong in History alone.
    private func caches() async throws {
        let item = "go/goBuildCache"
        let cases: [(Demo.CacheScenario, String, String)] = [
            (.growth, "history-cache-growth", "cache-growth"),
            (.single, "history-cache-single", "cache-single"),
            (.pending, "history-cache-pending", "cache-pending"),
            (.unmeasured, "history-cache-unmeasured", "cache-unmeasured"),
        ]
        for (scenario, state, marker) in cases {
            try await start(cacheScenario: scenario)
            guard let scan = model.snapshot, let run = model.history.runs.first,
                  let change = model.cacheChanges.first, change.id == item, change.ownerID == "go" else {
                throw Failure(description: "\(state)\(suffix): missing Go build cache history")
            }
            let single = scenario == .single, growth = scenario == .growth
            let last: CacheChange.Observation = switch scenario {
            case .growth, .single: .atScan(date: scan.date, bytes: 2_400_000_000)
            case .pending: .pending
            case .unmeasured: .unmeasured(date: scan.date)
            }
            let intervals = change.intervals
            guard intervals.map(\.id) == model.history.runs.reversed().map(\.id),
                  intervals.map(\.before) == (single ? [2_600_000_000] : [3_000_000_000, 2_600_000_000]),
                  intervals.map(\.after) == (single ? [100_000_000] : [200_000_000, 100_000_000]),
                  intervals.map(\.next) == (single ? [last] : [.beforeCleanup(date: run.started, bytes: 2_600_000_000), last]),
                  (change.advice != nil) == growth,
                  change.headline == (growth ? "Go · Build cache grew by 2.3 GB since the last cleanup." : nil) else {
                throw Failure(description: "\(state)\(suffix): unexpected cache observations or advice")
            }
            func ready(_ section: AppSection) -> Bool {
                model.section == section && model.sheet == nil && model.openCacheID == nil && model.openRunID == nil
                    && model.cacheChanges == [change] && model.picks.isEmpty
                    && (!growth || model.selected == [item, "go/goModuleCache"])
            }
            if growth {
                model.section = .cleanup
                try await shot("cleanup-cache-growth", .window("cleanup", also: ["cleanup-growth"])) { ready(.cleanup) }
            }
            model.showCacheHistory(item)
            guard model.openCacheID == item else { throw Failure(description: "\(state)\(suffix): wrong cache requested") }
            try await shot(state, .window("history", also: [marker])) { ready(.history) }
            if growth {
                model.show(owner: change.ownerID, item: change.id)
                try await shot("owners-cache-growth", .window("owners", also: ["owner-growth"])) {
                    ready(.owners) && model.selectedOwnerID == "go" && model.selectedItemID == item
                }
            }
        }
    }

    /// Each review starts from a fresh scan or a restored snapshot with no session.
    private func diagnostics() async throws {
        for state in ["sheet-diagnostics", "diagnostics-redacted", "diagnostics-no-scan", "diagnostics-save-error"] {
            let restored = state == "diagnostics-no-scan", name = state + suffix
            try await start(restored ? .example : nil)
            model.section = .coverage
            model.openDiagnostics()
            guard case .diagnostics(let review)? = model.sheet else { throw Failure(description: "\(name): review didn't open") }
            defer { model.sheet = nil }
            func ready() -> Bool {
                guard model.section == .coverage, model.sheet == .diagnostics(review), !review.generating, !review.saving,
                      let content = window.attachedSheet?.contentView else { return false }
                // The editor's marker alone can't tell whether the selectable preview has updated.
                let previews = Self.views(NSTextView.self, in: content).filter {
                    !$0.isEditable && $0.isSelectable && !$0.visibleRect.isEmpty
                }
                if restored { return !review.hasSession && review.report == nil && review.saveError == nil && previews.isEmpty }
                guard review.hasSession, let report = review.report else { return false }
                return previews.count == 1 && previews.first?.string == report.text
            }
            if restored {
                try await shot(state, .sheet(state), ready)
                continue
            }

            _ = try await waitFor(.sheet("diagnostics"), name, settle: .milliseconds(300)) {
                ready() && review.extraWords.isEmpty && review.saveError == nil
            }
            guard let original = review.report, original.text.contains("/nix/store/"), original.text.contains("-package-"),
                  original.omissionCount == 1 else { throw Failure(description: "\(name): missing sample or omission") }
            let redact = state == "diagnostics-redacted", failSave = state == "diagnostics-save-error"
            if redact { review.extraWords = "package" }
            if failSave { review.save { _ in throw CocoaError(.fileWriteNoPermission) } }
            try await shot(state, .sheet(state == "sheet-diagnostics" ? "diagnostics" : state)) {
                guard ready(), let report = review.report, (review.saveError != nil) == failSave,
                      report.omissionCount == original.omissionCount else { return false }
                if redact {
                    return review.extraWords == "package" && report.text != original.text && !report.text.contains("package")
                        && report.replacementCount > original.replacementCount
                }
                return review.extraWords.isEmpty && report.text == original.text && report.replacementCount == original.replacementCount
            }
        }
    }

    /// Every section, a stopped first scan, then a cleanup from picks through to History.
    private func walk() async throws {
        for section in AppSection.allCases {
            model.section = section
            try await shot(section.rawValue, .window(section.rawValue, also: section == .coverage ? ["diagnostics-button"] : [])) {
                (section != .cleanup || model.cacheChanges.isEmpty) && (section != .coverage || model.canOpenDiagnostics)
            }
        }
        // What a first scan stopped early looks like: some areas finished, the rest not, and
        // no cleanup yet. Taken before the demo cleanup so the two states don't mix.
        guard let full = model.snapshot else { throw Failure(description: "the demo has no scan") }
        var partial = full
        partial.owners.removeAll { ["docker", "git"].contains($0.id) }
        partial.folders = [:]
        partial.coverage.removeAll { $0.area.hasPrefix("Docker") || $0.area.hasPrefix("Home folder") }
        partial.coverage += ["Container engines", "Git checkouts", "Folder sizes"].map { CoverageEntry(area: $0, status: .stopped, detail: "Not finished: the scan was stopped.") }
        model.setSnapshot(partial)
        model.section = .overview
        try await shot("overview-partial-scan", .window("overview")) { model.snapshot?.isPartial == true }
        model.section = .coverage
        try await shot("coverage-partial-scan", .window("coverage")) { model.snapshot?.isPartial == true }
        model.setSnapshot(full)
        model.section = .folders
        model.openFolder("~/Library")
        model.selectedFolder = "Caches"
        try await shot("folders-library", .window("folders")) { model.snapshot?.isPartial == false && model.folderPath == "~/Library" && model.selectedFolder == "Caches" }
        model.openFolder("~")
        model.show(owner: "docker", item: "docker/dockerBuildCache")
        try await shot("owners-docker", .window("owners")) { model.selectedItemID == "docker/dockerBuildCache" }
        model.show(owner: "docker", item: "docker/dockerUnusedVolumes")
        try await shot("owners-docker-volumes", .window("owners")) { model.selectedItemID == "docker/dockerUnusedVolumes" }
        model.show(owner: "downloads", item: "downloads/downloads")
        model.picks["downloads/downloads"] = ["~/Downloads/Xcode_26.1.xip", "~/Downloads/Docker.dmg"]
        try await shot("owners-downloads-picked", .window("owners")) { model.selectedItemID == "downloads/downloads" && model.picks["downloads/downloads"]?.count == 2 }
        model.section = .cleanup
        model.selected.insert("docker/dockerUnusedImages")
        try await shot("cleanup-with-picks", .window("cleanup")) { model.selected.contains("docker/dockerUnusedImages") && model.picks["downloads/downloads"]?.count == 2 }
        model.openPreview()
        try await shot("sheet-preview", .sheet("preview")) { phase == "preview" }
        guard case .preview(let plan)? = model.sheet else { throw Failure(description: "sheet-preview: the preview closed") }
        // The tour confirms the sample picks after capturing the unticked box.
        model.run(previewTime: plan.previewTime, confirmedPicks: true)
        // A shorter settle: the demo run reaches its results within seconds.
        try await shot("sheet-running", .sheet("running"), settle: .milliseconds(300)) { phase == "running" }
        try await shot("sheet-results", .sheet("results")) { phase == "results" }
        guard case .results(let run)? = model.sheet else { throw Failure(description: "sheet-results: the results closed") }
        model.sheet = nil
        model.section = .history
        try await shot("history-after-cleanup", .window("history")) { model.history.runs.first?.id == run.id }
        model.show(owner: "go", item: "go/goModuleCache")
        try await shot("owners-cleaned-item", .window("owners")) { model.selectedItemID == "go/goModuleCache" && model.actedOn.contains("go/goModuleCache") }
        model.section = .overview
        model.setSnapshot(nil)
        try await shot("welcome", .window("welcome")) { model.snapshot == nil }
    }

    /// The sheet's phase in the model, to check against what the sheet shows.
    private var phase: String? {
        switch model.sheet {
        case .preview?: "preview"
        case .running?: "running"
        case .results?: "results"
        case .diagnostics?: "diagnostics"
        case nil: nil
        }
    }

    /// Saves `<state><suffix>-<appearance>.png` once `surface` shows and `ready` holds, both for
    /// `settle`. Throws when that doesn't happen before the deadline or the image can't be saved.
    func shot(_ state: String, _ surface: Surface, settle: Duration = .milliseconds(500), _ ready: () -> Bool = { true }) async throws {
        let name = state + suffix
        let shown = try await waitFor(surface, name, settle: settle, ready)
        let view = shown.view
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure(description: "\(name): no bitmap for the view") }
        view.cacheDisplay(in: view.bounds, to: rep)
        // The image must be of the screen that was checked.
        guard case .success(let after) = check(surface), after.view === view, ready() else { throw Failure(description: "\(name): the screen changed while it was captured") }
        guard rep.pixelsWide > 0, rep.pixelsHigh > 0, let png = rep.representation(using: .png, properties: [:]), !png.isEmpty else {
            throw Failure(description: "\(name): couldn't make a PNG")
        }
        let file = folder.appending(path: "\(name)-\(shown.appearance).png")
        do {
            try png.write(to: file, options: .withoutOverwriting)
        } catch {
            throw Failure(description: "\(name): couldn't save \(file.lastPathComponent) (\(error.localizedDescription))")
        }
        Self.log("\(file.lastPathComponent) saved")
    }

    /// Waits until `surface` shows and `ready` holds, and both have held for `settle`.
    private func waitFor(_ surface: Surface, _ name: String, settle: Duration, _ ready: () -> Bool) async throws -> Shown {
        let clock = ContinuousClock(), deadline = clock.now + Self.deadline
        var since: ContinuousClock.Instant?
        while true {
            let problem: String
            switch check(surface) {
            case .success(let shown) where ready():
                if let since, since.duration(to: clock.now) >= settle { return shown }
                since = since ?? clock.now
                problem = "it didn't stay on screen"
            case .success:
                since = nil
                problem = "the app isn't in the state this shot shows"
            case .failure(let failure):
                since = nil
                problem = failure.description
            }
            guard clock.now < deadline else { throw Failure(description: "\(name): \(problem) after \(Self.deadline)") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The view showing `surface` now, with its appearance, or why it isn't showing.
    private func check(_ surface: Surface) -> Result<Shown, Failure> {
        func fail(_ problem: String) -> Result<Shown, Failure> { .failure(Failure(description: problem)) }
        guard window.isVisible, let content = window.contentView else { return fail("the main window isn't showing") }
        guard window.contentMinSize == MainContent.minimumSize else {
            return fail("the window's minimum is \(window.contentMinSize), expected \(MainContent.minimumSize)")
        }
        guard content.bounds.size == size else { return fail("the window's content is \(content.bounds.size), not \(size)") }
        let host: NSWindow, hostSize: CGSize
        switch surface {
        case .window:
            guard window.attachedSheet == nil else { return fail("a sheet is still attached") }
            host = window
            hostSize = size
        case .sheet:
            guard let sheet = window.attachedSheet else { return fail("missing attached sheet") }
            host = sheet
            hostSize = RootView.sheetSize
        }
        guard host.isVisible, let view = host.contentView else { return fail("missing view") }
        guard view.bounds.size == hostSize else { return fail("the sheet's content is \(view.bounds.size), not \(hostSize)") }
        let markers = Self.views(SnapshotMarkerView.self, in: view)
        let found = Set(markers.map { $0.name })
        let expected: Set<String>, unexpected: Set<String>
        switch surface {
        case .window(let root, let also):
            expected = also.union(root == "cleanup" ? [root, "cleanup-preview-button"] : [root])
            unexpected = found.intersection(Self.roots.union(Self.cacheMarkers)).subtracting(expected)
        case .sheet(let marker):
            expected = [marker]
            unexpected = found.subtracting(expected)
        }
        guard expected.isSubset(of: found), unexpected.isEmpty else { return fail("showing \(found.sorted()), expected \(expected.sorted())") }
        // A second suggestion on Go modules would have the same marker name.
        guard markers.filter({ Self.cacheMarkers.contains($0.name) }).count <= 1 else { return fail("multiple cache observations showing") }
        // A scroll view can keep an entire offscreen row mounted.
        for marker in markers where marker.name == "cleanup-preview-button" || marker.name == "diagnostics-button" || Self.cacheMarkers.contains(marker.name) {
            guard !marker.bounds.isEmpty, marker.visibleRect.contains(marker.bounds) else { return fail("\(marker.name) isn't fully visible") }
        }
        let match = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        let drawn: String? = match == .darkAqua ? "dark" : match == .aqua ? "light" : nil
        guard let drawn, appearance == nil || drawn == appearance else { return fail("drawn in \(drawn ?? "an unknown") appearance, not \(appearance ?? "light or dark")") }
        return .success((view, drawn))
    }

    private static func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var found: [T] = [], views = [view]
        while let v = views.popLast() {
            if let match = v as? T, match.window === view.window, !match.isHiddenOrHasHiddenAncestor {
                found.append(match)
            }
            views += v.subviews
        }
        return found
    }
}
