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
    @ViewBuilder func snapshotMarker(_ name: String, evidence: @autoclosure () -> SnapshotTour.Evidence? = nil) -> some View {
        if SnapshotTour.isActive {
            background(SnapshotMarker(name: name, evidence: evidence()).accessibilityHidden(true).allowsHitTesting(false))
        } else {
            self
        }
    }
}

struct SnapshotMarker: NSViewRepresentable {
    let name: String
    let evidence: SnapshotTour.Evidence?
    func makeNSView(context: Context) -> SnapshotMarkerView { SnapshotMarkerView() }
    func updateNSView(_ view: SnapshotMarkerView, context: Context) {
        view.name = name
        view.evidence = evidence
    }
}

/// An empty view the tour finds in the window's view hierarchy.
final class SnapshotMarkerView: NSView {
    var name = ""
    var evidence: SnapshotTour.Evidence?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Walks every screen and state at the window's default and minimum sizes and saves a PNG of
/// each, for automated QA. Each shot waits, up to a deadline, until its screen is on display and
/// the app is in the state it shows. Anything else fails the tour instead of being saved.
///
/// Each pass shows receipts, cache changes, diagnostics, Nix roots and scan comparisons, then walks the sample Mac.
/// Each scenario begins with `start()` for a fresh model and calls `shot` with the expected surface and state.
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
    private static let inspectorWidth: CGFloat = 300
    private static let walkthroughRows: Set<String> = ["scan-history", "scan-event", "scan-items", "scan-latest-run"]

    /// Keep rendered identity separate from marker names, which appear in tour diagnostics.
    enum Evidence: Equatable {
        case comparison(Date, Date)
        case digest(Date, Date, Int64?, ScanDigest)
        case event(IntervalNote)
        case item(Date, Date, ScanChange)
        case run(UUID)
        case coverage(partial: Bool)
        case inspector(String)
    }

    /// What a shot captures.
    enum Surface {
        /// The main window's content with no sheet attached, showing this root (a section or
        /// "welcome"). Other rows on the same page can stay mounted outside the viewport.
        case window(String, also: Set<String> = [], allowing: Set<String> = [])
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
                try await tour.nixRoots()
                try await tour.scanExamples()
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
    func start(_ scenario: Demo.Scenario? = nil, cacheScenario: Demo.CacheScenario? = nil,
               nixScenario: Demo.NixScenario? = nil, scanScenario: Demo.ScanScenario? = nil) async throws {
        model.sheet = nil
        slot.model = AppModel(demo: true, scenario: scenario, cacheScenario: cacheScenario,
                              nixScenario: nixScenario, scanScenario: scanScenario)
        window.setContentSize(size)
        let overview = Surface.window("overview", allowing: ["scan-compare", "scan-digest", "scan-first", "scan-legacy", "scan-disk-gap"])
        _ = try await waitFor(overview, "start\(suffix)", settle: .milliseconds(300)) { model.sheet == nil && model.section == .overview }
    }

    private var navigationSettled: Bool {
        model.sheet == nil && !model.openComparison && model.openRunID == nil && model.openCacheID == nil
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
            ("history-receipt-open", .exampleAfterTrash, .window("history", also: ["scan-latest-run", "receipt-open"])),
            ("history-receipt-partial", .partialReceipt, .window("history", also: ["scan-latest-run", "receipt-partial"])),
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
            let shown = {
                inHistory ? navigationSettled && model.section == .history && model.history.runs == [run] : model.sheet == .results(run)
            }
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
                model.section == section && navigationSettled
                    && model.cacheChanges == [change] && model.picks.isEmpty
                    && (!growth || model.selected == [item, "go/goModuleCache"])
            }
            if growth {
                model.section = .cleanup
                try await shot("cleanup-cache-growth", .window("cleanup", also: ["cleanup-growth"])) { ready(.cleanup) }
            }
            model.showCacheHistory(item)
            guard model.openCacheID == item else { throw Failure(description: "\(state)\(suffix): wrong cache requested") }
            let history = Surface.window("history", also: [marker], allowing: ["scan-history", "scan-event", "scan-latest-run"])
            try await shot(state, history) { ready(.history) }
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

    private func approvesNix(_ item: Item, in plan: CleanupPlan) -> Bool {
        let steps = plan.steps.filter { $0.item.kind == .nixDeadPaths }
        guard steps.count == 1, let step = steps.first else { return false }
        return model.selected.contains(item.id) && item.action.isLocalNixDelete && !item.targets.isEmpty
            && step.item == item && step.destination == .mac && step.approvedTargets == item.targets
    }

    /// Inspect direct references without changing the scan or the cleanup it offers.
    private func nixRoots() async throws {
        let live = "nix/nixLive"
        let cases: [(Demo.NixScenario, String, NixRoots.Status?)] = [
            (.roots, "owners-nix-roots", .complete),
            (.roots, "owners-nix-filtered", .complete),
            (.roots, "owners-nix-no-match", .complete),
            (.checking, "owners-nix-checking", nil),
            (.partial, "owners-nix-partial", .partial),
            (.failed, "owners-nix-failed", .unavailable),
            (.empty, "owners-nix-empty", .empty),
            (.rescan, "owners-nix-rescan", nil),
        ]
        for (scenario, state, status) in cases {
            try await start(nixScenario: scenario)
            let name = state + suffix
            guard let scan = model.snapshot, let accounting = model.accounting, let plan = model.currentPlan,
                  let dead = scan.owner("nix")?.items.first(where: { $0.kind == .nixDeadPaths }) else {
                throw Failure(description: "\(name): missing Nix scan or plan")
            }
            let selected = model.selected, history = model.history, total = accounting.reclaimable(tier: .safe)
            func ready(_ item: String) -> Bool {
                model.section == .owners && model.selectedOwnerID == "nix" && model.selectedItemID == item && model.sheet == nil
                    && model.snapshot == scan && model.history == history && model.accounting?.reclaimable(tier: .safe) == total
                    && model.selected == selected && model.picks.isEmpty && model.currentPlan == plan
            }
            model.show(owner: "nix", item: scenario == .rescan ? dead.id : live)
            if scenario == .rescan {
                try await shot(state, .window("owners", also: [state])) {
                    ready(dead.id) && model.nixRoots == nil && !model.canCheckNixRoots
                        && dead.action == .none && dead.tier == .leaveAlone && dead.explanation == Rules.nixRescanMessage
                        && !selected.contains(dead.id) && !plan.steps.contains { $0.id == dead.id }
                }
                continue
            }
            guard ready(live), model.nixRoots == nil, model.canCheckNixRoots, approvesNix(dead, in: plan) else {
                throw Failure(description: "\(name): expected idle live item and local cleanup")
            }
            model.checkNixRoots()
            guard let check = model.nixRoots, check.query.isEmpty, check.expanded.isEmpty else {
                throw Failure(description: "\(name): missing or stale request")
            }
            if scenario == .checking {
                try await shot(state, .window("owners", also: [state])) {
                    ready(live) && model.nixRoots === check && check.result == nil && !model.canCheckNixRoots
                }
                // Exercise the table binding directly, waiting for the pending UI to disappear.
                for id in [dead.id, live] {
                    model.selectedItemID = id
                    _ = try await waitFor(.window("owners"), name, settle: .milliseconds(300)) {
                        ready(id) && model.nixRoots == nil && model.canCheckNixRoots == (id == live)
                    }
                }
                continue
            }
            guard let result = check.result, result.checkedAt > scan.date.addingTimeInterval(scan.scanDuration), case .listing(let roots) = result.value,
                  roots.status == status else { throw Failure(description: "\(name): unexpected root result") }
            let filtered = state == "owners-nix-filtered", missing = state == "owners-nix-no-match"
            let query = filtered ? "Work tree" : missing ? "missing" : ""
            if scenario == .roots || scenario == .partial {
                guard roots.groups.count == 2, let shared = roots.groups.first, shared.title == "sample-tools-1.2",
                      shared.directReferences == 2, shared.roots.map(\.kind) == [.resultLink, .profileGeneration],
                      roots.filtered("Work tree") == [shared], roots.filtered("profile-7-link") == [shared],
                      roots.filtered("missing").isEmpty else {
                    throw Failure(description: "\(name): unexpected direct references or search results")
                }
            }
            let expanded = filtered ? Set(roots.filtered(query).map(\.id)) : []
            check.query = query
            check.expanded = expanded
            let markers: Set<String> = filtered ? [state, "owners-nix-width"] : [state]
            try await shot(state, .window("owners", also: markers)) {
                ready(live) && model.nixRoots === check && model.canCheckNixRoots && check.result?.value == result.value
                    && check.result?.checkedAt == result.checkedAt && check.query == query && check.expanded == expanded
            }
            if scenario == .failed {
                model.checkNixRoots()
                _ = try await waitFor(.window("owners", also: ["owners-nix-roots"]), name, settle: .milliseconds(300)) {
                    guard let retry = model.nixRoots, retry !== check, case .listing(let listing)? = retry.result?.value else { return false }
                    return ready(live) && model.canCheckNixRoots && listing.status == .complete
                }
            }
        }
    }

    private func scanExamples() async throws {
        try await start(scanScenario: .firstScan)
        try await shot("overview-first-scan", .window("overview", also: ["scan-first"])) {
            model.isFirstSavedScan && model.latestComparison == nil && model.history.scans.count == 1
        }
        try await start(scanScenario: .legacy)
        try await shot("overview-legacy-scan", .window("overview", also: ["scan-legacy", "scan-compare"])) {
            guard let pair = model.latestComparison else { return false }
            return pair.earlier.items == nil && pair.later.items != nil && pair.digest.findings.isEmpty && pair.diskDelta == 11_100_000_000
        }
        try await start(scanScenario: .diskUnmeasured)
        try await shot("overview-disk-unmeasured", .window("overview", also: ["scan-disk-gap", "scan-compare"])) {
            guard let pair = model.latestComparison else { return false }
            return model.snapshot?.disk.isValid == false && pair.diskDelta == nil && pair.digest.findings.first?.text == "Go grew by 1.1 GB."
        }
        try await start(scanScenario: .ownerGap)
        model.selectedOwnerID = "go"
        model.section = .history
        try await shot("history-owner-gap", .window("history", also: ["scan-history", "scan-owner-gap"])) {
            let points = model.history.series(ownerID: "go")
            return model.selectedOwnerID == "go" && model.scanFrom == 2 && model.scanTo == 3 && navigationSettled
                && points.map(\.index) == [0, 2, 3] && !model.history.scans[1].ownerIDs.contains("go")
                && points.map(\.value) == [900_000_000, 900_000_000, 2_000_000_000]
                && points.map(\.isAlone) == [true, false, false]
                && points[0].segment != points[1].segment && points[1].segment == points[2].segment
        }
        try await start(scanScenario: .incomparable)
        model.section = .history
        try await shot("history-incomparable", .window("history", also: ["scan-history", "scan-incomparable"])) {
            guard let pair = model.historyComparison, pair == model.latestComparison, !pair.itemChanges.isEmpty else { return false }
            return pair.diskDelta == nil && pair.legacyText == nil && pair.digest.findings.isEmpty && pair.digest.gapCount > 0
                && pair.owners.allSatisfy { $0.delta == nil } && pair.itemChanges.allSatisfy { $0.delta == nil }
        }
    }

    /// Exercise both picker bindings while History is visible. Overview stays on the saved pair.
    private func compareScans(_ full: Snapshot, defaults: Set<String>) async throws {
        let scans = model.history.scans
        guard scans.count == 9, let pair = model.latestComparison, pair.earlier == scans[7], pair.later == scans[8],
              full.date == Demo.scanDate, pair.later.date == full.date, pair.earlier.date == full.date.addingTimeInterval(-7 * 86_400),
              pair.earlierLabel == pair.earlier.date.formatted(date: .abbreviated, time: .omitted),
              pair.laterLabel == full.date.formatted(date: .abbreviated, time: .omitted),
              pair.earlier.used == 470_000_000_000, pair.later.used == 482_700_000_000,
              pair.diskDelta == 12_700_000_000, pair.diskText == "12.7 GB more used on your Mac",
              pair.digest.findings.first?.text == "Go grew by 2.3 GB. Its build cache grew by 2.1 GB.",
              pair.owners.first(where: { $0.id == "go" })?.delta == 2_300_000_000,
              pair.itemChanges.first(where: { $0.id == "go/goBuildCache" })?.delta == 2_100_000_000,
              pair.itemChanges.first(where: { $0.id == "node/npmCache" })?.delta == 600_000_000,
              pair.itemChanges.first(where: { $0.id == "node/pnpmStore" })?.before == .notListed,
              let run = model.history.runs.first, pair.notes.map(\.itemID) == ["go/goBuildCache"],
              pair.notes.first?.date == run.started, run.started == pair.earlier.date.addingTimeInterval(20 * 60),
              pair.notes.first?.text == "Build cache cleaned on \(run.started.formatted(.dateTime.month(.abbreviated).day()))" else {
            throw Failure(description: "history\(suffix): unexpected saved dates, changes or cleanup")
        }
        func ready(_ section: AppSection, _ from: Int, _ to: Int) -> Bool {
            model.section == section && navigationSettled && model.selected == defaults && model.picks.isEmpty
                && model.latestComparison == pair && model.scanFrom == from && model.scanTo == to
        }
        let top = Surface.window("history", also: ["scan-history"], allowing: Self.walkthroughRows)
        model.section = .history
        _ = try await waitFor(top, "initial dates\(suffix)", settle: .milliseconds(300)) {
            ready(.history, 7, 8) && model.historyComparison == pair
        }
        model.scanTo = 7
        _ = try await waitFor(.window("history", allowing: ["scan-latest-run"]), "same date\(suffix)", settle: .milliseconds(300)) {
            ready(.history, 7, 7) && model.historyComparison == nil
        }
        model.scanFrom = 6
        func earlierPair() -> Bool {
            guard let earlier = model.historyComparison else { return false }
            return earlier.earlier == scans[6] && earlier.later == scans[7] && earlier.diskDelta == 12_000_000_000 && earlier.notes.isEmpty
        }
        let earlier = Surface.window("history", also: ["scan-history"], allowing: ["scan-latest-run"])
        _ = try await waitFor(earlier, "earlier dates\(suffix)", settle: .milliseconds(300)) { ready(.history, 6, 7) && earlierPair() }
        model.section = .overview
        try await shot("overview", .window("overview", also: ["scan-digest", "scan-compare"])) { ready(.overview, 6, 7) && earlierPair() }
        model.compareScans()
        guard model.openComparison else { throw Failure(description: "history\(suffix): Compare scans didn't request navigation") }
        let latest = { ready(.history, 7, 8) && model.historyComparison == pair }
        try await shot("history", top, latest)
        let items = Surface.window("history", also: ["scan-event", "scan-items"], allowing: Self.walkthroughRows)
        try await shot("history-item-changes", items, latest)
    }

    /// Every section, a stopped first scan, then a cleanup from picks through to History.
    private func walk() async throws {
        guard let full = model.snapshot else { throw Failure(description: "the demo has no scan") }
        let defaults = Set(full.owners.flatMap(\.items).filter { $0.tier == .safe && $0.isAutomaticCleanup }.map(\.id))
        try await compareScans(full, defaults: defaults)
        for section in AppSection.allCases where section != .overview && section != .history {
            model.section = section
            try await shot(section.rawValue, .window(section.rawValue, also: section == .coverage ? ["diagnostics-button"] : [])) {
                model.selected == defaults && model.picks.isEmpty && (section != .cleanup || model.cacheChanges.isEmpty)
                    && (section != .coverage || model.canOpenDiagnostics)
            }
        }
        // What a first scan stopped early looks like: some areas finished, the rest not, and
        // no cleanup yet. Taken before the demo cleanup so the two states don't mix.
        var partial = full
        partial.owners.removeAll { ["docker", "git"].contains($0.id) }
        partial.folders = [:]
        partial.coverage.removeAll { $0.area.hasPrefix("Docker") || $0.area.hasPrefix("Home folder") }
        partial.coverage += ["Container engines", "Git checkouts", "Folder sizes"].map { CoverageEntry(area: $0, status: .stopped, detail: "Not finished: the scan was stopped.") }
        model.setSnapshot(partial)
        model.section = .overview
        func unbound() -> Bool { model.latestComparison == nil && !model.isFirstSavedScan && model.scanForecast == nil }
        try await shot("overview-partial-scan", .window("overview")) { model.snapshot?.isPartial == true && unbound() }
        model.section = .coverage
        try await shot("coverage-partial-scan", .window("coverage", also: ["diagnostics-button"])) { model.snapshot?.isPartial == true }
        model.setSnapshot(full)
        model.section = .overview
        _ = try await waitFor(.window("overview"), "replaced scan\(suffix)", settle: .milliseconds(300)) {
            model.snapshot == full && unbound()
        }
        // Replacing a snapshot doesn't make it a saved scan. Reload the actual walkthrough.
        try await start()
        guard model.snapshot == full, model.latestComparison != nil, model.selected == defaults, model.picks.isEmpty else {
            throw Failure(description: "missing saved walkthrough or changed defaults")
        }
        model.section = .folders
        model.openFolder("~/Library")
        model.selectedFolder = "Caches"
        try await shot("folders-library", .window("folders")) { model.snapshot?.isPartial == false && model.folderPath == "~/Library" && model.selectedFolder == "Caches" }
        model.openFolder("~")
        model.show(owner: "docker", item: "docker/dockerBuildCache")
        try await shot("owners-docker", .window("owners", also: ["docker-item"])) { model.selectedItemID == "docker/dockerBuildCache" }
        model.show(owner: "docker", item: "docker/dockerUnusedVolumes")
        try await shot("owners-docker-volumes", .window("owners", also: ["docker-item"])) { model.selectedItemID == "docker/dockerUnusedVolumes" }
        model.show(owner: "downloads", item: "downloads/downloads")
        model.picks["downloads/downloads"] = ["~/Downloads/Xcode_26.1.xip", "~/Downloads/Docker.dmg"]
        try await shot("owners-downloads-picked", .window("owners")) { model.selectedItemID == "downloads/downloads" && model.picks["downloads/downloads"]?.count == 2 }
        model.section = .cleanup
        model.selected.insert("docker/dockerUnusedImages")
        try await shot("cleanup-with-picks", .window("cleanup")) { model.selected.contains("docker/dockerUnusedImages") && model.picks["downloads/downloads"]?.count == 2 }
        model.openPreview()
        try await shot("sheet-preview", .sheet("preview")) {
            guard case .preview(let plan)? = model.sheet, let dead = full.owner("nix")?.items.first(where: { $0.kind == .nixDeadPaths }) else { return false }
            return plan.steps.first?.id == dead.id && approvesNix(dead, in: plan)
        }
        guard case .preview(let plan)? = model.sheet else { throw Failure(description: "sheet-preview: the preview closed") }
        // The tour confirms the sample picks after capturing the unticked box.
        model.run(previewTime: plan.previewTime, confirmedPicks: true)
        // A shorter settle: the demo run reaches its results within seconds.
        try await shot("sheet-running", .sheet("running"), settle: .milliseconds(300)) { phase == "running" }
        try await shot("sheet-results", .sheet("results")) { phase == "results" }
        guard case .results(let run)? = model.sheet else { throw Failure(description: "sheet-results: the results closed") }
        model.sheet = nil
        model.section = .history
        try await shot("history-after-cleanup", .window("history", also: ["scan-latest-run"], allowing: Self.walkthroughRows)) {
            navigationSettled && model.history.runs.first?.id == run.id && model.cleaned["go/goModuleCache"] == run.id
        }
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
            switch check(surface, preparing: true) {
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

    /// Move only the owners divider. The navigation split also contains the inspector.
    private func narrowInspector(_ marker: NSView) {
        let ancestors = sequence(first: marker, next: { $0.superview })
        guard let split = ancestors.first(where: { $0 is NSSplitView }) as? NSSplitView, split.isVertical,
              split.arrangedSubviews.count == 2, marker.isDescendant(of: split.arrangedSubviews[1]),
              split.arrangedSubviews[1].bounds.width == marker.bounds.width else { return }
        split.setPosition(split.bounds.width - split.dividerThickness - Self.inspectorWidth, ofDividerAt: 0)
    }

    /// The view showing `surface` now, with its appearance, or why it isn't showing.
    /// Only the wait loop may adjust the inspector or scroll to evidence.
    private func check(_ surface: Surface, preparing: Bool = false) -> Result<Shown, Failure> {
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
        let expected: Set<String>, allowed: Set<String>, anchors: Set<String>
        switch surface {
        case .window(let root, let also, let allowing):
            guard root == (model.snapshot == nil ? "welcome" : model.section.rawValue) else { return fail("the model isn't showing \(root)") }
            anchors = root == "cleanup" ? also.union(["cleanup-preview-button"]) : also
            expected = anchors.union([root])
            allowed = expected.union(allowing)
        case .sheet(let marker):
            expected = [marker]
            allowed = expected
            anchors = []
        }
        guard markers.count == found.count, expected.isSubset(of: found), found.isSubset(of: allowed) else {
            return fail("showing \(markers.map(\.name).sorted()), expected \(expected.sorted())")
        }
        for marker in markers {
            let name = marker.name
            switch name {
            case "scan-history", "scan-compare":
                let pair = name == "scan-history" ? model.historyComparison : model.latestComparison
                guard let pair, marker.evidence == .comparison(pair.earlier.date, pair.later.date) else {
                    return fail("the displayed comparison dates are stale")
                }
            case "scan-digest":
                guard let pair = model.latestComparison,
                      marker.evidence == .digest(pair.earlier.date, pair.later.date, pair.diskDelta, pair.digest) else {
                    return fail("the displayed scan digest is stale")
                }
            case "scan-event":
                guard let note = model.historyComparison?.notes.first(where: { $0.itemID == "go/goBuildCache" }),
                      marker.evidence == .event(note) else { return fail("the displayed cleanup note is stale") }
            case "scan-items":
                guard let pair = model.historyComparison, let row = pair.itemChanges.first(where: { $0.id == "node/npmCache" }),
                      marker.evidence == .item(pair.earlier.date, pair.later.date, row) else {
                    return fail("the displayed item change is stale")
                }
            case "scan-latest-run":
                guard let id = model.history.runs.first?.id, marker.evidence == .run(id) else {
                    return fail("the displayed cleanup is stale")
                }
            case "results", "trash-confirm", "after-trash":
                guard case .results(let run)? = model.sheet, marker.evidence == .run(run.id) else {
                    return fail("the displayed results are stale")
                }
            case "diagnostics-button":
                guard let scan = model.snapshot, marker.evidence == .coverage(partial: scan.isPartial) else {
                    return fail("the displayed scan coverage is stale")
                }
            case "docker-item":
                guard let id = model.selectedItemID, marker.evidence == .inspector(id) else {
                    return fail("the displayed inspector is stale")
                }
            default: break
            }
            guard anchors.contains(name) else {
                // The section or sheet may extend beyond its viewport. Other mounted rows can be offscreen.
                if expected.contains(name), marker.bounds.isEmpty || marker.bounds.intersection(marker.visibleRect).isEmpty {
                    return fail("\(name) isn't visible")
                }
                continue
            }
            if name == "owners-nix-width", marker.bounds.width != Self.inspectorWidth {
                if preparing { narrowInspector(marker) }
                return fail("inspector width is \(marker.bounds.width), expected \(Self.inspectorWidth)")
            }
            // A receipt can extend past the window. Require its start and the whole run summary.
            let bounds = name.hasPrefix("receipt-")
                ? marker.bounds.divided(atDistance: 20, from: marker.isFlipped ? .minYEdge : .maxYEdge).slice
                : marker.bounds
            guard !bounds.isEmpty, marker.visibleRect.contains(bounds) else {
                if preparing, name == "owners-nix-filtered" || name == "scan-items" || name == "scan-event"
                    || anchors == ["scan-latest-run"] || expected.contains("overview") {
                    _ = marker.scrollToVisible(marker.bounds)
                }
                return fail("\(name) isn't fully visible")
            }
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
