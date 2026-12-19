import AppKit
import Observation
import StorageCore
import StorageMac

enum AppSection: String, CaseIterable, Identifiable {
    case overview, owners, folders, history, cleanup, coverage
    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .owners: "By owner"
        case .folders: "By folder"
        case .history: "History"
        case .cleanup: "Cleanup"
        case .coverage: "Scan coverage"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "circle.lefthalf.filled"
        case .owners: "square.grid.2x2"
        case .folders: "folder"
        case .history: "chart.line.uptrend.xyaxis"
        case .cleanup: "trash"
        case .coverage: "scope"
        }
    }
}

/// The window presents one sheet at a time.
enum SheetPhase: Equatable {
    case preview(CleanupPlan)
    case running(CleanupPlan, current: Int, outcomes: [StepOutcome?])
    case results(RunRecord)
    case diagnostics(DiagnosticsReview)
}

extension DiagnosticsReview: Equatable {
    nonisolated static func == (lhs: DiagnosticsReview, rhs: DiagnosticsReview) -> Bool { lhs === rhs }
}

/// Each request owns its bindings, so a departing inspector can't edit the next one.
@MainActor @Observable
final class NixRootsCheck {
    fileprivate(set) var result: (value: NixProvider.RootsResult, checkedAt: Date)?
    var query = ""
    var expanded: Set<String> = []
}

/// Everything the window shows. Every view reads totals from `accounting`, so they agree.
@MainActor @Observable
final class AppModel {
    let demo: Bool
    private(set) var snapshot: Snapshot? {
        didSet {
            savedFolders = snapshot?.displayedFolders
            invalidateScanEvidence()
            refreshPlan()
            // Levels measured for another scan, or during a first scan, don't match this one.
            if oldValue?.date != snapshot?.date || oldValue?.isPartial != snapshot?.isPartial { forgetMeasuredFolders() }
        }
    }
    private enum ScanSource { case saved, unsaved, live }
    @ObservationIgnored private var latestRefresh: [String: UUID] = [:]
    private var scanSource = ScanSource.live {
        didSet { if scanSource != .saved { openComparison = false } }
    }
    private typealias ScanDiagnostics = (session: Diagnostics.Session, fullDiskAccess: Bool)
    @ObservationIgnored private var diagnostics: ScanDiagnostics?
    // A new scan can't rule out an unreadable cleanup attempt. Only recovery can.
    @ObservationIgnored private var incompleteRecovery = false
    private(set) var history = History()
    private(set) var cacheChanges: [CacheChange] = []
    /// What cleanups since the snapshot changed: cleaned and partly cleaned items, and
    /// picked entries already in the Trash. Derived from History, so it survives relaunches.
    private(set) var cleanupState = CleanupState() { didSet { refreshPlan() } }
    var cleaned: [String: UUID] { cleanupState.cleaned }
    var removedPicks: [String: Set<String>] { cleanupState.removedPicks }
    /// True until the saved scan and history have been read at launch.
    private(set) var loading = true

    var section: AppSection = .overview { didSet { if section != oldValue { cancelNixRoots() } } }
    var selectedOwnerID: String? { didSet { if selectedOwnerID != oldValue { cancelNixRoots() } } }
    var selectedItemID: String? { didSet { if selectedItemID != oldValue { cancelNixRoots() } } }
    /// The By folder level shown ("~", "~/Library/Caches"). Change it with `openFolder`.
    private(set) var folderPath = "~"
    var selectedFolder: String?
    private(set) var savedFolders: Snapshot.FolderDisplay?
    /// Levels below what the scan measured, measured when opened.
    let measuredFolders = FolderMeasurements()
    var search = ""
    /// A run History should open (from "View its receipt" or the results).
    var openRunID: UUID? {
        didSet { if openRunID != nil { openComparison = false; openCacheID = nil } }
    }
    /// A cache History should reveal, consumed once by the view.
    var openCacheID: String?
    /// Consumed once by History to reveal the selected dates.
    var openComparison = false

    /// Automatic items ticked in Cleanup, and the entries picked for Review items.
    var selected: Set<String> = [] { didSet { refreshPlan() } }
    var picks: [String: Set<String>] = [:] { didSet { refreshPlan() } }
    /// The plan for what's ticked and picked, kept current as those change so views don't
    /// rebuild it on every render. The preview builds a fresh one (with its own time).
    private(set) var currentPlan: CleanupPlan?

    private(set) var scanning: ScanProgress?
    /// Showing, leaving or replacing any sheet ends a Trash deletion's confirmation, demo
    /// scenarios' included.
    var sheet: SheetPhase? {
        didSet {
            confirmingTrashRunID = nil
            if sheet != nil { cancelNixRoots() }
        }
    }
    /// The run whose results show the permanent Trash deletion's confirmation. The deletion
    /// runs only while it's set to the run shown.
    var confirmingTrashRunID: UUID?
    /// Set when saving the scan failed; shown above the content with a retry.
    private(set) var scanSaveError: String?
    /// Runs whose record couldn't be saved, with the error. Kept in memory, offered for retry.
    private(set) var unsavedRuns: [UUID: String] = [:]
    /// Set while a cleanup is stopping (after "Stop after this step" or Quit).
    private(set) var stopping = false
    /// Set when the user quit during a cleanup: the app quits once the run is recorded.
    private(set) var quitting = false
    /// Set when the in-progress record couldn't be saved during the run.
    private(set) var journalFailed = false
    /// Demo mode never reads this Mac's access: its example Mac was scanned with it.
    private(set) var fullDiskAccess: Bool

    private var scanTask: Task<Void, Never>?
    private var savingScan = false
    /// Identifies the scan in progress, so late progress from a stopped scan is ignored.
    private var scanID = UUID()
    private var scanStop = StopSignal()
    private var stopSignal = StopSignal()
    private var tools: ToolLocator?
    private let store = HistoryStore()
    /// Called once the cleanup or Trash deletion in progress has finished, with whether
    /// its record was saved.
    private var onRunFinished: ((Bool) -> Void)?
    /// True while items are being deleted from the Trash.
    private(set) var deletingFromTrash = false

    /// Work that must finish (and be recorded) before the app quits.
    var isBusy: Bool { isRunning || deletingFromTrash }

    /// Quit during a cleanup or Trash deletion: a cleanup stops after the current step.
    /// `done` gets whether the record was saved; the app stays open if it wasn't.
    func quitWhenDone(_ done: @escaping (Bool) -> Void) {
        quitting = true
        onRunFinished = done
        if isRunning { stopRun() }
    }

    private func finishedBusyWork(saved: Bool) {
        let done = onRunFinished
        onRunFinished = nil
        quitting = false
        done?(saved)
    }

    /// Saves every record that couldn't be saved before; true when none is left unsaved.
    func retryUnsaved() async -> Bool {
        for run in history.runs where unsavedRuns[run.id] != nil { await persistLatest(run) }
        return unsavedRuns.isEmpty
    }

    init(demo: Bool, scenario: Demo.Scenario? = nil, cacheScenario: Demo.CacheScenario? = nil,
         nixScenario: Demo.NixScenario? = nil, scanScenario: Demo.ScanScenario? = nil) {
        self.demo = demo
        fullDiskAccess = demo || FullDiskAccess.isGranted
        if demo {
            // The small examples don't need the walkthrough's large target lists.
            if let nixScenario {
                self.nixScenario = nixScenario
                let scan = nixScenario.snapshot
                load(scan, history: History(scans: [ScanSummary(scan)]))
            } else if let cacheScenario {
                let example = Demo.cacheExample(cacheScenario)
                load(example.snapshot, history: example.history)
            } else if let scenario {
                load(Demo.exampleSnapshot(), history: Demo.exampleHistory(scenario))
            } else {
                let example = Demo.scanExample(scanScenario)
                load(example.snapshot, history: example.history)
                if scanScenario == nil { diagnostics = (Demo.diagnostics(), fullDiskAccess) }
            }
            loading = false
        } else {
            let store = store
            Task {
                let (saved, history, unsavedIDs, incomplete) = await offload {
                    var incomplete = false
                    var unsaved: [RunRecord] = []
                    store.recoverJournaledRuns(onIncomplete: { incomplete = true }, onSaveFailure: { unsaved.append($0) })
                    var history = store.loadHistory()
                    history.keepUnsaved(unsaved)
                    return (store.loadSnapshot(), history, unsaved.map(\.id), incomplete)
                }
                incompleteRecovery = incomplete
                for id in unsavedIDs { unsavedRuns[id] = "History is showing the recovered copy." }
                if let saved { load(saved, history: history) } else { replaceHistory(history) }
                loading = false
            }
        }
    }

    /// Items a cleanup since this scan acted on, fully or partly. They leave the totals and
    /// Cleanup until a new scan: what's left of a partly cleaned item isn't known.
    var actedOn: Set<String> { Set(cleaned.keys).union(cleanupState.partlyCleaned.keys) }

    var accounting: Accounting? { snapshot.map { Accounting($0, cleaned: Set(cleaned.keys), partlyCleaned: Set(cleanupState.partlyCleaned.keys)) } }
    var isRunning: Bool { if case .running? = sheet { true } else { false } }

    /// A replacement retires all re-lists, even on the same date. Updating one item leaves the others valid.
    func setSnapshot(_ replacement: Snapshot?) {
        latestRefresh.removeAll()
        snapshot = replacement
    }

    // Even a refreshed list with the same scan date and owner totals is no longer the saved observation.
    private func invalidateScanEvidence() {
        scanSource = .live
        cancelNixRoots()
        diagnostics = nil
        cacheChanges = []
    }

    private func load(_ snapshot: Snapshot, history saved: History? = nil) {
        setSnapshot(snapshot)
        if let saved { replaceHistory(saved, matching: snapshot) }
        else if !snapshot.isPartial { scanSource = .unsaved }
        cleanupState = CleanupState(runs: history.runs, after: snapshot.date)
        dropRemovedPicks()
        // Safe items start ticked, except what a cleanup since this scan cleaned or skipped.
        selected = Set(snapshot.owners.flatMap(\.items).filter { $0.tier == .safe && $0.isAutomaticCleanup }.map(\.id))
            .subtracting(actedOn).subtracting(cleanupState.skipped)
    }

    private func updateCacheChanges() {
        guard !incompleteRecovery, scanSource == .saved, let snapshot, !isRunning else { return }
        cacheChanges = history.cacheChanges(for: snapshot, unsavedRunIDs: pendingRunIDs)
    }

    // MARK: Saved scan comparisons

    // The latest pair belongs to the saved history. Only a matching detail can show
    // it on Overview, even when a re-listed item has exactly the same size.
    private var latestPair: ScanComparison?
    var latestComparison: ScanComparison? { scanSource == .saved ? latestPair : nil }
    var isFirstSavedScan: Bool { scanSource == .saved && history.scans.count == 1 }
    var scanForecast: Forecast? { scanSource == .saved ? history.forecast() : nil }

    private var latestIndices: (from: Int, to: Int) {
        (max(0, history.scans.count - 2), max(0, history.scans.count - 1))
    }
    private var scanSelection = (from: 0, to: 0)
    private(set) var historyComparison: ScanComparison?
    var scanFrom: Int {
        get { scanSelection.from }
        set {
            guard newValue != scanFrom, history.scans.indices.contains(newValue) else { return }
            scanSelection.from = newValue
            updateSelection()
        }
    }
    var scanTo: Int {
        get { scanSelection.to }
        set {
            guard newValue != scanTo, history.scans.indices.contains(newValue) else { return }
            scanSelection.to = newValue
            updateSelection()
        }
    }

    private func replaceHistory(_ saved: History, matching detail: Snapshot? = nil) {
        history = saved
        scanSource = detail.flatMap { saved.matchingScanIndex(for: $0) } == nil ? .live : .saved
        scanSelection = latestIndices
        updateHistoryEvidence()
    }

    private func comparison(_ indices: (from: Int, to: Int)) -> ScanComparison? {
        let excluded = incompleteRecovery ? Set(history.runs.map(\.id)) : pendingRunIDs
        return history.comparison(from: indices.from, to: indices.to, unsavedRunIDs: excluded)
    }

    private func updateSelection() {
        let ordered = (min(scanFrom, scanTo), max(scanFrom, scanTo))
        historyComparison = ordered == latestIndices ? latestPair : comparison(scanSelection)
    }

    private func updateHistoryEvidence() {
        latestPair = comparison(latestIndices)
        updateSelection()
        updateCacheChanges()
    }

    /// Picked entries already in the Trash can't be picked again.
    private func dropRemovedPicks() {
        for (id, removed) in cleanupState.removedPicks { picks[id]?.subtract(removed) }
        picks = picks.filter { !$0.value.isEmpty }
    }

    private func locator() async -> ToolLocator {
        if let tools { return tools }
        let found = await ToolLocator.discover()
        if !Task.isCancelled { tools = found }
        return found
    }

    func refreshAccess() {
        guard !demo else { return }
        let granted = FullDiskAccess.isGranted
        guard granted != fullDiskAccess else { return }
        fullDiskAccess = granted
        // Levels measured with the other access list different folders as protected.
        measuredFolders.forget()
        openFolder(folderPath)
    }

    // MARK: Scanning

    /// Scans in the background. The first scan shows results as each area finishes;
    /// later scans keep showing the previous one until the new one is done.
    func scan() {
        guard !loading, scanning == nil, !savingScan, sheet == nil, !demo else { return }
        cancelNixRoots()
        diagnostics = nil
        refreshAccess()
        let fda = fullDiskAccess, id = UUID(), stop = StopSignal(), firstScan = snapshot == nil || snapshot?.isPartial == true
        scanID = id
        scanStop = stop
        scanning = ScanProgress(finished: [], running: [], total: Scanner.standardProviders.count + 1)
        scanTask = Task {
            guard scanID == id else { return }
            let tools = await locator()
            guard scanID == id else { return }
            let recorder = RecordingTools(Shell(tools: tools))
            let context = ScanContext(tools: recorder, fullDiskAccess: fda, stop: stop)
            let result = await withTaskCancellationHandler {
                await Scanner().scan(context) { p in
                    Task { @MainActor in
                        guard self.scanID == id else { return }
                        self.scanning = p
                        if firstScan, !p.owners.isEmpty { self.setSnapshot(p.partialSnapshot()) }
                    }
                }
            } onCancel: {
                // A provider may still hold the recorder lock while sanitizing a long response.
                Task.detached { _ = recorder.finish() }
            }
            let session = await offload { recorder.finish() }
            guard scanID == id else { return }
            scanID = UUID() // Ignore late progress while the completed scan is being saved.
            scanning = nil
            if result.isPartial { return keepPartial(result) }
            await save(result, diagnostics: session.map { ($0, fda) })
        }
    }

    /// Stops the scan. What finished is kept and marked partial (it isn't saved).
    func stopScan() {
        scanStop.stop()
        scanTask?.cancel()
        scanID = UUID()
        if let progress = scanning, !progress.owners.isEmpty, snapshot == nil || snapshot?.isPartial == true {
            keepPartial(progress.partialSnapshot())
        }
        scanning = nil
    }

    private func keepPartial(_ partial: Snapshot) {
        guard snapshot == nil || snapshot?.isPartial == true else { return }
        load(partial)
    }

    private func save(_ result: Snapshot, retry: Bool = false, diagnostics: ScanDiagnostics? = nil) async {
        savingScan = true
        defer { savingScan = false }
        let store = store, unsavedAtStart = pendingRunIDs
        let outcome: Result<History, Error> = await offload {
            Result<History, Error> { try store.save(result); return store.loadHistory() }
        }
        switch outcome {
        case .success(let saved):
            scanSaveError = nil
            pendingScan = nil
            // Runs whose record couldn't be saved stay as they are in memory (complete),
            // even if a run retry just finished while this scan was being saved.
            let unsaved = unsavedAtStart.union(pendingRunIDs)
            var merged = saved
            merged.keepUnsaved(history.runs.filter { unsaved.contains($0.id) })
            if retry {
                // Keep checkbox changes and any re-listed items made since the failure.
                replaceHistory(merged, matching: scanSource == .unsaved ? snapshot : nil)
            } else {
                load(result, history: merged)
            }
        case .failure(let error):
            scanSaveError = "This scan couldn't be saved in full (\(error.localizedDescription)). You can still view its results."
            if !retry { load(result) }
            pendingScan = result
        }
        if !retry { self.diagnostics = diagnostics }
    }

    /// The scan whose save failed, for "Try again".
    private var pendingScan: Snapshot?

    func retrySaveScan() {
        Task {
            guard let scan = pendingScan, scanning == nil, !savingScan, sheet == nil else { return }
            await save(scan, retry: true)
        }
    }

    var canOpenDiagnostics: Bool {
        !loading && snapshot != nil && scanning == nil && !savingScan && sheet == nil
    }

    func openDiagnostics() {
        guard canOpenDiagnostics else { return }
        sheet = .diagnostics(DiagnosticsReview(session: diagnostics?.session,
                                               fullDiskAccess: diagnostics?.fullDiskAccess ?? fullDiskAccess,
                                               incomplete: false))
    }

    // MARK: Direct Nix references

    private(set) var nixRoots: NixRootsCheck?
    @ObservationIgnored private var nixRootsTask: Task<Void, Never>?
    @ObservationIgnored private var nixScenario = Demo.NixScenario.roots

    var canCheckNixRoots: Bool {
        !loading && scanning == nil && !savingScan && sheet == nil && !deletingFromTrash
            && section == .owners && selectedOwnerID == "nix"
            && snapshot?.owner("nix")?.items.first(where: { $0.id == selectedItemID })?.kind == .nixLive
            && (nixRoots == nil || nixRoots?.result != nil)
    }

    func checkNixRoots() {
        guard canCheckNixRoots, let snapshot else { return }
        cancelNixRoots()
        let check = NixRootsCheck()
        nixRoots = check
        if demo {
            if let listing = nixScenario.listing {
                check.result = (.listing(listing), snapshot.date.addingTimeInterval(snapshot.scanDuration + 120))
            }
            nixScenario = .roots
            return
        }
        nixRootsTask = Task { [weak self] in
            guard !Task.isCancelled, let tools = await self?.locator(), !Task.isCancelled else { return }
            let shell = Shell(tools: tools)
            let recorder = self?.diagnostics.map { RecordingTools(shell, initialSession: $0.session) }
            let result = await NixProvider.roots(tools: recorder ?? shell, home: NSHomeDirectory())
            let session = await offload { recorder?.finish() }
            // Replacing the snapshot or leaving the item retires the check, even when
            // the next scan's date and selection are identical.
            guard let self, !Task.isCancelled, nixRoots === check else { return }
            nixRootsTask = nil
            if let session { diagnostics?.session = session }
            check.result = (result, Date())
        }
    }

    func cancelNixRoots() {
        guard let check = nixRoots else { return }
        nixRoots = nil
        nixRootsTask?.cancel()
        nixRootsTask = nil
        check.result = nil
        check.query = ""
        check.expanded = []
    }

    /// Cleanup only runs from a recent, complete scan: targets from an old one may be stale,
    /// and a stopped scan hasn't checked everything. Returns why cleanup is unavailable.
    static let maxScanAge: TimeInterval = 24 * 3600
    var cleanupBlocked: String? {
        guard !demo, let snapshot else { return demo ? nil : "Scan first." }
        if scanning != nil || savingScan { return "Wait for the scan to finish." }
        if snapshot.isPartial { return "This scan was stopped before it finished. Scan again before cleaning up." }
        if Date().timeIntervalSince(snapshot.date) > Self.maxScanAge { return "The last scan is more than a day old. Scan again before cleaning up, so the lists are current." }
        return nil
    }

    // MARK: Cleanup

    private func makePlan() -> CleanupPlan? {
        guard let snapshot else { return nil }
        let picked = picks.mapValues { ids in ids.map { Target($0) } }
        return CleanupPlan(snapshot: snapshot, selected: selected, picks: picked, cleaned: actedOn)
    }

    private func refreshPlan() { currentPlan = makePlan() }

    /// A partial scan can omit an item that was previously selected.
    var cleanupCount: Int { currentPlan?.steps.count ?? 0 }

    func openPreview() {
        guard sheet == nil, cleanupBlocked == nil, let plan = makePlan(), !plan.steps.isEmpty else { return }
        sheet = .preview(plan)
    }

    /// Bind consent to the displayed preview. Close it if the scan expired so the reason is visible.
    func run(previewTime: Date, confirmedPicks: Bool) {
        guard case .preview(let plan)? = sheet, plan.previewTime == previewTime,
              plan.pickedSteps.isEmpty || confirmedPicks else { return }
        guard cleanupBlocked == nil else { sheet = nil; return }
        stopSignal = StopSignal()
        stopping = false
        journalFailed = false
        cacheChanges.removeAll { change in plan.steps.contains { $0.id == change.id } }
        sheet = .running(plan, current: 0, outcomes: Array(repeating: nil, count: plan.steps.count))
        let stop = stopSignal, store = store, demo = demo
        Task {
            let report: @Sendable (Int, StepOutcome?) -> Void = { i, o in Task { @MainActor in self.progress(i, o) } }
            // Saved before each step, so quitting or a crash mid-run still leaves a record.
            // If it can't be saved, the run stops before changing anything else.
            let journal: @Sendable (RunRecord) -> Bool = { record in
                guard !demo else { return true }
                do {
                    try store.journal(record)
                    return true
                } catch {
                    Task { @MainActor in self.journalFailed = true }
                    return false
                }
            }
            let record: RunRecord
            if demo {
                let start = Demo.nextRunStart(after: history.runs, scan: snapshot?.date ?? Demo.scanDate)
                record = await DemoExecutor.run(plan, started: start, stop: stop, progress: report)
            } else {
                let executor = CleanupExecutor(tools: Shell(tools: await locator()), fullDiskAccess: fullDiskAccess)
                record = await executor.run(plan, stop: stop, progress: report, journal: journal)
            }
            await finish(record)
        }
    }

    private func progress(_ index: Int, _ outcome: StepOutcome?) {
        guard case .running(let plan, _, var outcomes)? = sheet else { return }
        if let outcome { outcomes[index] = outcome }
        sheet = .running(plan, current: index, outcomes: outcomes)
    }

    func stopRun() {
        stopping = true
        stopSignal.stop()
    }

    /// Records the run before showing results, so no way of closing the sheet loses it.
    private func finish(_ run: RunRecord) async {
        for r in run.steps { cleanupState.record(r, run: run.id) }
        // Cleaned steps leave Cleanup; a step whose list changed stays out until a new scan.
        selected.subtract(actedOn)
        selected.subtract(cleanupState.skipped)
        dropRemovedPicks()
        history.runs.insert(run, at: 0)
        await persistLatest(run)
        stopping = false
        sheet = .results(run)
        updateCacheChanges()
        finishedBusyWork(saved: unsavedRuns.isEmpty)
    }

    /// The last record save started. Saves run one at a time, so an older copy never lands
    /// after a newer one, and reads of the saved files wait for the saves before them.
    @ObservationIgnored private var lastSave: Task<Void, Never>?
    // Queued retries can overlap. Only the last pending write for an ID can make
    // its observations eligible, including while a scan reloads the compact log.
    @ObservationIgnored private var pendingRunSaves: [UUID: UUID] = [:]
    private var pendingRunIDs: Set<UUID> { Set(unsavedRuns.keys).union(pendingRunSaves.keys) }

    /// Saves the run as History holds it when its turn comes (`run` if History doesn't have
    /// it), so a retry queued before a later Trash deletion saves that deletion too.
    func persistLatest(_ run: RunRecord) async {
        guard !demo else { updateHistoryEvidence(); return }
        let token = UUID()
        pendingRunSaves[run.id] = token
        updateHistoryEvidence()
        let previous = lastSave, store = store
        let saving = Task {
            await previous?.value
            let record = history.runs.first { $0.id == run.id } ?? run
            let error: String? = await offload { do { try store.save(record); return nil } catch { return error.localizedDescription } }
            unsavedRuns[run.id] = error.map { "This cleanup's record couldn't be saved (\($0)). The cleanup itself is done." }
            guard pendingRunSaves[run.id] == token else { return }
            pendingRunSaves[run.id] = nil
            updateHistoryEvidence()
        }
        lastSave = saving
        await saving.value
    }

    /// Permanently deletes the entries of `run` still in the Trash, the user's picked files
    /// only with `includePicked`: exactly those its confirmation listed. Runs only while that
    /// confirmation is open over results showing `run` as it is now, so a closed confirmation,
    /// a stale copy or a repeated click deletes nothing. Recorded as an event of its own,
    /// with free space read just before and after, refusals included.
    func deleteFromTrash(_ run: RunRecord, includePicked: Bool) async {
        let chosen = run.stillInTrash.filter { includePicked || !$0.picked }
        // Deletions only add events to a run, so the count tells whether `run` is the one shown.
        guard !deletingFromTrash, !chosen.isEmpty, confirmingTrashRunID == run.id,
              case .results(let shown)? = sheet, shown.id == run.id, shown.trashDeletions.count == run.trashDeletions.count else { return }
        deletingFromTrash = true
        defer { deletingFromTrash = false; finishedBusyWork(saved: unsavedRuns.isEmpty) }
        await lastSave?.value
        // The record on disk is the full one, unless this session has changes it couldn't save.
        let demo = demo, store = store, useMemory = demo || unsavedRuns[run.id] != nil
        let demoRuns = demo ? history.runs : []
        // Deleting tens of gigabytes takes a while: keep it off the main actor. The deletion
        // is added to the full record, not the compact copy History loaded.
        let (deletion, full) = await offload {
            let full = useMemory ? run : store.fullRun(run.id) ?? run
            let deletion: RunRecord.TrashDeletion
            if demo {
                deletion = Demo.trashDeletion(chosen, in: full, date: Demo.nextTrashDeletion(after: demoRuns))
            } else {
                deletion = CleanupExecutor.confirmedTrashDeletion(chosen)
            }
            return (deletion, full)
        }
        var updated = full
        updated.trashDeletions.append(deletion)
        if let i = history.runs.firstIndex(where: { $0.id == run.id }) { history.runs[i] = updated }
        await persistLatest(updated)
        // Showing the updated results ends the confirmation.
        if case .results(let shown)? = sheet, shown.id == run.id { sheet = .results(updated) }
    }

    /// The run's receipt file, or the reason it couldn't be written. While the run's record
    /// is unsaved, the receipt is written from the record in memory, the latest one.
    func receipt(_ run: RunRecord) async -> Result<URL, Error> {
        // Demo mode writes no files.
        guard !demo else { return .failure(CocoaError(.featureUnsupported)) }
        await lastSave?.value
        let store = store, latest = unsavedRuns[run.id] != nil ? history.runs.first { $0.id == run.id } ?? run : nil
        return await offload { Result<URL, Error> { try latest.map(store.writeReceipt) ?? store.receipt(run) } }
    }

    /// The run as recorded in full (History keeps a compact copy); the one in memory while
    /// it's unsaved.
    func fullRun(_ run: RunRecord) async -> RunRecord {
        if demo { return run }
        await lastSave?.value
        if unsavedRuns[run.id] != nil { return history.runs.first { $0.id == run.id } ?? run }
        let store = store
        return await offload { store.fullRun(run.id) ?? run }
    }

    /// Lists a skipped folder-clearing item again and ticks it, so it can run without a
    /// full scan. Returns false if the folder couldn't be listed completely. Demo mode lists
    /// nothing: the sample list stands.
    func refresh(_ itemID: String) async -> Bool {
        guard !Task.isCancelled, let snapshot,
              let o = snapshot.owners.firstIndex(where: { $0.items.contains { $0.id == itemID } }),
              let i = snapshot.owners[o].items.firstIndex(where: { $0.id == itemID }) else { return false }
        if demo {
            invalidateScanEvidence()
        } else {
            let request = UUID()
            latestRefresh[itemID] = request
            let tools = await locator()
            guard !Task.isCancelled, latestRefresh[itemID] == request else { return false }
            let context = ScanContext(tools: Shell(tools: tools), fullDiskAccess: fullDiskAccess)
            guard let fresh = await LanguageCachesProvider.refreshed(snapshot.owners[o].items[i], context),
                  !Task.isCancelled, latestRefresh[itemID] == request else { return false }
            self.snapshot?.owners[o].items[i] = fresh
        }
        cleanupState.skipped.remove(itemID)
        selected.insert(itemID)
        return true
    }

    // MARK: Navigation

    func compareScans() {
        guard latestComparison != nil else { return }
        scanSelection = latestIndices
        historyComparison = latestPair
        openRunID = nil
        openCacheID = nil
        openComparison = true
        section = .history
    }

    func showCacheHistory(_ itemID: String) {
        openComparison = false
        openRunID = nil
        openCacheID = itemID
        section = .history
    }

    func show(owner id: String, item: String? = nil) {
        section = .owners
        selectedOwnerID = id
        selectedItemID = item ?? snapshot?.owner(id)?.items.first { $0.tier != .leaveAlone && $0.tier != .notRemovable }?.id
    }

    // MARK: By folder

    /// The entries at `path`: the scan's for the home folder and Library, otherwise those
    /// measured since it was opened.
    func folderLevel(_ path: String) -> FolderLevel? {
        savedFolders?.levels[path].map { FolderLevel(entries: $0) } ?? measuredFolders.levels[path]
    }

    /// True when the entry can be opened: a folder (checked on disk for scans that didn't
    /// record it) with a size, or one the scan couldn't read that the app can read now.
    /// Sample data only has the levels it ships with.
    func canOpen(_ entry: FolderEntry) -> Bool {
        let child = folderPath + "/" + entry.name
        if demo { return snapshot?.folders[child] != nil }
        guard snapshot?.isPartial == false, !entry.name.contains("/"), entry.name != "..", entry.name != "." else { return false }
        return isFolder(entry) && (entry.bytes != nil || fullDiskAccess)
    }

    /// Whether the entry is a folder, checked on disk for scans saved before 0.1.2.
    func isFolder(_ entry: FolderEntry) -> Bool {
        if demo { return entry.isFolder ?? true }
        return entry.isFolder ?? FileSizes.isDirectory(NSHomeDirectory() + (folderPath + "/" + entry.name).dropFirst())
    }

    /// Shows the level at `path`. One the scan didn't measure is measured now (a complete
    /// scan's only: a first scan's levels aren't in yet); leaving it pauses that.
    func openFolder(_ path: String) {
        folderPath = path
        selectedFolder = nil
        guard !demo, let snapshot, !snapshot.isPartial, snapshot.folders[path] == nil else { return measuredFolders.pause() }
        let protected = fullDiskAccess ? [] : Set(ScanContext.protectedFolders.map { NSHomeDirectory() + "/" + $0 })
        measuredFolders.open(path, owners: snapshot.owners, protected: protected)
    }

    private func forgetMeasuredFolders() {
        measuredFolders.forget()
        if snapshot?.folders[folderPath] == nil { folderPath = "~"; selectedFolder = nil }
    }
}

private extension History {
    /// Failed saves can leave an older copy with the same ID. Keep the full run for retry.
    mutating func keepUnsaved(_ unsaved: [RunRecord]) {
        guard !unsaved.isEmpty else { return }
        let ids = Set(unsaved.map(\.id))
        runs.removeAll { ids.contains($0.id) }
        runs += unsaved
        runs.sort { $0.started > $1.started }
    }
}

enum FullDiskAccess {
    /// Readable only with Full Disk Access.
    static var isGranted: Bool {
        FileManager.default.isReadableFile(atPath: NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db")
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
    }
}

/// Simulates a run in demo mode: nothing is touched and free space isn't read (the readings
/// are canned). Docker images are skipped as if the re-check found a changed list, to show
/// that path.
enum DemoExecutor {
    static func run(_ plan: CleanupPlan, started: Date, stop: StopSignal, progress: @Sendable @escaping (Int, StepOutcome?) -> Void) async -> RunRecord {
        var results: [RunRecord.StepResult] = []
        for (i, step) in plan.steps.enumerated() {
            if stop.isStopped { results.append(.init(step: step, outcome: .notRun(reason: "Cleanup was stopped before this step."))); continue }
            progress(i, nil)
            try? await Task.sleep(for: .milliseconds(350))
            let result: RunRecord.StepResult
            if step.item.kind == .dockerUnusedImages {
                result = .init(step: step, outcome: .skipped(reason: "An image tag now points at a different image than the one you reviewed, or an image is gone."))
            } else if step.destination == .trash {
                // A log written since the scan is left alone, as the real executor does.
                let changed = step.item.kind == .appLogs ? step.approvedTargets.prefix(1).map(\.id) : []
                let moved = step.approvedTargets.filter { !changed.contains($0.id) }.map {
                    TrashEntry(original: $0.id, landed: "~/.Trash/" + ($0.id as NSString).lastPathComponent, identity: nil, bytes: $0.bytes ?? 0, picked: step.item.tier == .review)
                }
                result = .init(step: step, outcome: .done(measured: moved.map(\.bytes).reduce(0, +)), trashed: moved,
                               leftAlone: changed.map { "\($0): replaced or changed since the scan." })
            } else {
                let listsTargets = if case .runOnTargets = step.item.action { true } else { false }
                let command = CleanupExecutor.command(of: step.item).map { listsTargets ? $0.display(targets: step.approvedTargets.count, unit: step.item.targetUnit) : $0.display() } ?? step.item.name
                // Re-measuring usually finds a little less than predicted.
                result = .init(step: step, outcome: .done(measured: step.expectedBytes * 97 / 100), executed: [command])
            }
            results.append(result)
            progress(i, result.outcome)
        }
        return RunRecord(started: started, finished: started.addingTimeInterval(90), steps: results, freeSpace: Demo.walkthroughFreeSpace)
    }
}
