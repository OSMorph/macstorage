import StorageCore
import SwiftUI

struct CleanupSheet: View {
    @Bindable var model: AppModel

    var body: some View {
        Group {
            switch model.sheet {
            case .preview(let plan): PreviewPhase(model: model, plan: plan)
            case .running(let plan, let current, let outcomes): RunningPhase(model: model, plan: plan, current: current, outcomes: outcomes)
            case .results(let run): ResultsPhase(model: model, run: run)
            case .diagnostics(let review): DiagnosticsSheet(review: review) { model.sheet = nil }
            case nil: EmptyView()
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Before a run: what each destination is expected to get, side by side and never added together.
struct Totals: View {
    let plan: CleanupPlan

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(Destination.allCases, id: \.self) { d in
                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.expectedText(d)).font(.title3.weight(.semibold)).monospacedDigit()
                    Text(d.label).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct PreviewPhase: View {
    let model: AppModel
    let plan: CleanupPlan
    @State private var confirmedPicks = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Review \(plural(plan.steps.count, "cleanup step"))").font(.title3.weight(.semibold))
                Totals(plan: plan)
            }
            .padding(20)
            Divider()
            List {
                ForEach(Tier.allCases.filter { t in plan.steps.contains { $0.item.tier == t } }, id: \.self) { tier in
                    SwiftUI.Section {
                        ForEach(plan.steps.filter { $0.item.tier == tier }) { StepPreview(step: $0) }
                    } header: {
                        HStack { TierBadge(tier: tier); Text(plural(plan.steps.filter { $0.item.tier == tier }.count, "step")).foregroundStyle(.secondary) }
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                // The confirmation sits next to Run, where it's needed.
                if !plan.pickedSteps.isEmpty {
                    Toggle(isOn: $confirmedPicks) {
                        Text("I've checked the \(plural(plan.pickedSteps.map(\.approvedTargets.count).reduce(0, +), "file")) I picked myself (\(plan.pickedSteps.map(\.ownerName).joined(separator: ", "))). They are my own files and go to the Trash.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(.checkbox)
                }
                HStack {
                    Text("If a check fails, the app may skip a whole step. For Trash moves, it can skip individual items and move the rest.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Cancel", role: .cancel) { model.sheet = nil }.keyboardShortcut(.cancelAction)
                    Button("Run \(plural(plan.steps.count, "step"))") { model.run(previewTime: plan.previewTime, confirmedPicks: confirmedPicks) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!plan.pickedSteps.isEmpty && !confirmedPicks)
                        .help(!plan.pickedSteps.isEmpty && !confirmedPicks ? "Tick the confirmation for your picked files first." : "")
                }
            }
            .padding(16)
        }
        // Consent is given for this preview only. (Its time identifies it without comparing
        // target lists that can run to tens of thousands.)
        .onChange(of: plan.previewTime) { confirmedPicks = false }
        .snapshotMarker("preview")
    }
}

struct StepPreview: View {
    let step: CleanupStep
    @State private var showList = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(step.ownerName) · \(step.item.name)")
                Spacer()
                Text(step.expectedText).fontWeight(.semibold).monospacedDigit()
            }
            Text(commandLine).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .padding(6).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            if case .clearFolder(_, let root, _) = step.item.action {
                CacheFolderPaths(reported: root, resolved: step.item.resolvedPath)
            }
            ForEach(warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Color.warningText) }
            if !step.approvedTargets.isEmpty {
                // In a List row, SwiftUI exposed the DisclosureGroup as a heading with no action.
                Button("\(showList ? "Hide" : "Show exactly") what this removes (\(plural(step.approvedTargets.count, step.item.targetUnit)))") { showList.toggle() }
                    .buttonStyle(.link).font(.caption)
                if showList {
                    // Reserve space for the filter and actions plus up to 160 points of scrolling rows.
                    TargetList(targets: step.approvedTargets, unit: step.item.targetUnit)
                        .font(.caption).frame(height: 76 + min(160, CGFloat(step.approvedTargets.count) * 17))
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var commandLine: String {
        switch step.item.action {
        case .runOnTargets(let c, _): c.display(targets: step.approvedTargets.count, unit: step.item.targetUnit)
        case .runAfterRecheck(let c, _): c.display() + "\n# only if a fresh listing matches the \(plural(step.approvedTargets.count, step.item.targetUnit)) below"
        case .clearFolder(let c, _, _): c.display()
        default: "Move \(plural(step.approvedTargets.count, step.item.targetUnit)) to the Trash"
        }
    }

    private var warnings: [String] {
        switch step.destination {
        case .containerDisk: ["Frees space inside a container engine's VM. Space inside a VM may stay in its disk file on your Mac."]
        case .trash: ["Goes to the Trash. Moved items still take space until they're deleted; the results offer to delete just these items."]
        case .mac: []
        }
    }
}

struct RunningPhase: View {
    let model: AppModel
    let plan: CleanupPlan
    let current: Int
    let outcomes: [StepOutcome?]
    @FocusState private var stopFocused: Bool

    var body: some View {
        let finished = outcomes.compactMap { $0 }.count
        VStack(alignment: .leading, spacing: 12) {
            Text("Cleaning up: step \(min(current + 1, plan.steps.count)) of \(plan.steps.count)").font(.title3.weight(.semibold))
            Text("Steps run one at a time. Stopping lets the current step finish with its real outcome.").foregroundStyle(.secondary)
            if model.journalFailed {
                Label("The cleanup record couldn't be saved, so the app stopped before changing anything else.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(Color.warningText)
            }
            List(Array(plan.steps.enumerated()), id: \.offset) { i, step in
                HStack {
                    OutcomeIcon(outcome: outcomes[i], running: i == current && outcomes[i] == nil)
                    Text("\(step.ownerName) · \(step.item.name)")
                    Spacer()
                    switch outcomes[i] {
                    case .skipped(let why)?: Text(why).font(.caption).foregroundStyle(Color.warningText).lineLimit(2)
                    case let o? where o.didRun:
                        let effect = o.measured.map(formatBytes) ?? (step.destination == .trash
                            ? "≈ \(formatBytes(step.expectedBytes))"
                            : RunRecord.StepResult(step: step, outcome: o).effectText)
                        Text(effect).monospacedDigit().foregroundStyle(.secondary)
                    case .failed?: Text("failed").foregroundStyle(Color.errorText)
                    default: Text(step.expectedText).monospacedDigit().foregroundStyle(.tertiary)
                    }
                }
            }
            HStack {
                Text("\(finished) of \(plural(plan.steps.count, "step")) finished").foregroundStyle(.secondary)
                Spacer()
                if model.stopping {
                    ProgressView().controlSize(.small)
                    Text(model.quitting ? "Quitting after this step, once the cleanup is recorded…" : "Stopping after this step…").foregroundStyle(.secondary)
                } else {
                    Button("Stop after this step", action: model.stopRun).keyboardShortcut(.cancelAction).focused($stopFocused)
                }
            }
        }
        .padding(20)
        .onAppear { stopFocused = true }
        .snapshotMarker("running")
    }
}

struct OutcomeIcon: View {
    let outcome: StepOutcome?
    var running = false
    /// A done step that left some approved targets alone reads as partly done.
    var leftSome = false

    var body: some View {
        switch outcome {
        case .done? where leftSome: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Partly done: some items left alone")
        case .done?: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Done")
        case .partial?: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Partly done")
        case .skipped?: Image(systemName: "arrow.uturn.right.circle").foregroundStyle(.orange).accessibilityLabel("Skipped")
        case .failed?: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).accessibilityLabel("Failed")
        case .notRun?: Image(systemName: "minus.circle").foregroundStyle(.secondary).accessibilityLabel("Not run")
        case nil: running ? AnyView(ProgressView().controlSize(.small).accessibilityLabel("Running")) : AnyView(Image(systemName: "circle").foregroundStyle(.tertiary).accessibilityLabel("Waiting"))
        }
    }
}

struct ResultsPhase: View {
    let model: AppModel
    let run: RunRecord
    /// Picked files are never included unless ticked during this confirmation.
    @State private var includePicked = false
    @State private var receiptURL: URL?
    @State private var receiptError: String?
    /// Keep a receipt write from racing the next permanent deletion and its updated receipt.
    @State private var writingReceipt = false
    @State private var deleting = false
    @State private var confirmingClose = false

    /// The permanent-deletion confirmation, scoped to this run.
    private var confirming: Bool { model.confirmingTrashRunID == run.id }
    /// While items are being deleted from the Trash nothing may close the sheet, save this
    /// run or start another deletion: the deletion's result replaces the run.
    private var busy: Bool { writingReceipt || deleting || model.deletingFromTrash }

    var body: some View {
        let summary = run.summary
        let inTrash = run.stillInTrash
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(summary.outcome).font(.title3.weight(.semibold))
                        FreeSpaceText(freeSpace: summary.freeSpace, caveat: summary.freeSpaceCaveat, when: readingInterval(run))
                    }
                    SummaryColumns(columns: summary.columns)
                    ForEach(run.trashDeletions.indices, id: \.self) { TrashDeletionView(deletion: run.trashDeletions[$0]) }
                    trashCallout(inTrash, remaining: summary.remaining)
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(run.steps, id: \.step.id) { stepRow($0) }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer(inTrash)
        }
        .interactiveDismissDisabled(busy)
        .onChange(of: model.confirmingTrashRunID) { includePicked = false }
        .snapshotMarker(confirming && !inTrash.isEmpty ? "trash-confirm" : run.trashDeletions.isEmpty ? "results" : "after-trash",
                        evidence: .run(run.id))
        .confirmationDialog("This cleanup's record isn't saved", isPresented: $confirmingClose) {
            Button("Try saving again") { Task { await model.persistLatest(run) } }
            Button("Close without saving", role: .destructive) { model.sheet = nil }
        } message: {
            Text("It stays in History until you quit, but won't be there after a relaunch.")
        }
    }

    /// Always visible, so Done, Cancel and the deletion's own buttons are never scrolled away.
    private func footer(_ inTrash: [TrashEntry]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if confirming, !inTrash.isEmpty { confirmation(inTrash) }
            if let error = model.unsavedRuns[run.id] {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Try again") { Task { await model.persistLatest(run) } }.disabled(busy)
                }
            }
            HStack {
                if let receiptURL {
                    Label { Text("Saved to \(receiptURL.path(percentEncoded: false))").textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "checkmark") }
                        .font(.caption).foregroundStyle(Color.successText)
                    Button("Show in Finder") { revealInFinder(receiptURL.path) }.buttonStyle(.link).font(.caption)
                } else if let receiptError {
                    Label("The receipt couldn't be saved: \(receiptError)", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Button("Open in History") { model.sheet = nil; model.section = .history; model.openRunID = run.id }.buttonStyle(.link).disabled(busy)
                }
                Spacer()
                Button("Show receipt file") {
                    writingReceipt = true
                    Task {
                        defer { writingReceipt = false }
                        switch await model.receipt(run) {
                        case .success(let url): receiptURL = url; receiptError = nil
                        case .failure(let error): receiptError = error.localizedDescription
                        }
                    }
                }
                .disabled(model.demo || busy).help(model.demo ? "Demo mode doesn't write files." : "Every cleanup's receipt is saved automatically.")
                Button("Done") { if model.unsavedRuns[run.id] != nil { confirmingClose = true } else { model.sheet = nil } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(confirming ? nil : .defaultAction).disabled(busy)
            }
        }
        .padding(16)
        .layoutPriority(1)
    }

    /// What this record still lists in the Trash, and the way to delete just those.
    @ViewBuilder
    private func trashCallout(_ inTrash: [TrashEntry], remaining: String?) -> some View {
        if !inTrash.isEmpty || remaining != nil {
            let listed = remaining.map { "\($0)." } ?? "This cleanup moved \(plural(inTrash.count, "item")) (\(inTrash.bytesText)) to the Trash."
            Callout(listed + " These are the sizes recorded when they were moved. Finder may have moved or deleted them since, and the app leaves any it can't match alone.") {
                if !inTrash.isEmpty, !confirming {
                    Button("Delete just these from the Trash…") { includePicked = false; model.confirmingTrashRunID = run.id }
                        .buttonStyle(.link).disabled(busy)
                }
            }
            .monospacedDigit()
        }
    }

    private func confirmation(_ entries: [TrashEntry]) -> some View {
        let picked = entries.filter(\.picked), automatic = entries.filter { !$0.picked }
        let chosen = includePicked ? entries : automatic
        return VStack(alignment: .leading, spacing: 8) {
            Text("Delete items from the Trash permanently? This can't be undone.").fontWeight(.semibold)
            Text("The app checks each item's identity in the Trash. Folder contents may have changed. Sizes are from when the items were moved.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !automatic.isEmpty {
                Text("\(plural(automatic.count, "item")) moved automatically (\(automatic.bytesText))").font(.caption)
                PathList(lines: automatic.map(entryLine), maxHeight: 100)
            }
            if !picked.isEmpty {
                Toggle(isOn: $includePicked) {
                    Text("Include my \(plural(picked.count, "picked file")) (\(picked.bytesText)). These may be the only copies.")
                        .fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox).disabled(busy)
                PathList(lines: picked.map(entryLine), maxHeight: 90)
            }
            HStack {
                if deleting || model.deletingFromTrash {
                    ProgressView().controlSize(.small)
                    Text("Deleting…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { model.confirmingTrashRunID = nil }.keyboardShortcut(.cancelAction).disabled(busy)
                Button(chosen.isEmpty ? "Nothing selected" : "Delete \(plural(chosen.count, "item")) (\(chosen.bytesText)) permanently", role: .destructive) {
                    delete(includePicked: includePicked)
                }
                .disabled(chosen.isEmpty || busy)
            }
        }
        .monospacedDigit()
        .padding(10).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.errorText.opacity(0.5)))
    }

    private func delete(includePicked: Bool) {
        guard !busy, confirming else { return }
        deleting = true
        receiptURL = nil
        receiptError = nil
        let run = run
        Task {
            await model.deleteFromTrash(run, includePicked: includePicked)
            deleting = false
            self.includePicked = false
            if model.confirmingTrashRunID == run.id { model.confirmingTrashRunID = nil }
        }
    }

    private func entryLine(_ e: TrashEntry) -> String { "\(e.original) · \([e].bytesText)" }

    private func stepRow(_ r: RunRecord.StepResult) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // The outcome is also said in words below.
            OutcomeIcon(outcome: r.outcome, leftSome: !r.leftAlone.isEmpty).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(r.step.ownerName) · \(r.step.item.name)").fontWeight(.medium)
                if case .notRun(let why) = r.outcome {
                    Text("\(r.outcomeLabel) · \(why)").foregroundStyle(.secondary)
                } else {
                    Text("\(r.outcomeLabel) · \(r.effectText)").monospacedDigit().foregroundStyle(.secondary)
                }
                if let scope = r.scopeText { Text(scope).font(.caption).foregroundStyle(.secondary) }
                switch r.outcome {
                case .skipped(let why):
                    Text(why + skipAdvice(r)).font(.caption).foregroundStyle(Color.warningText)
                    if case .clearFolder = r.step.item.action {
                        RefreshButton(model: model, itemID: r.step.item.id).disabled(busy)
                    } else {
                        Button("View the approved list") { model.sheet = nil; model.show(owner: ownerID(r), item: r.step.item.id) }
                            .buttonStyle(.link).font(.caption).disabled(busy)
                    }
                case .partial(_, let problems):
                    ForEach(problems, id: \.self) { Text($0).font(.caption).foregroundStyle(Color.warningText).textSelection(.enabled) }
                case .failed(let e):
                    Text(e).font(.caption).foregroundStyle(Color.errorText).textSelection(.enabled)
                case .done, .notRun:
                    EmptyView()
                }
                if !r.leftAlone.isEmpty {
                    DisclosureGroup("\(plural(r.leftAlone.count, "item")) left alone") {
                        PathList(lines: r.leftAlone, maxHeight: 140)
                    }
                    .font(.caption)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }

    /// What happens to a skipped step next, by why it was skipped.
    private func skipAdvice(_ r: RunRecord.StepResult) -> String {
        switch r.step.item.action {
        case .clearFolder: " List it again to review what's there now."
        case .moveToTrash where r.leftAlone.isEmpty, .pickToTrash where r.leftAlone.isEmpty: " It stays ticked; run cleanup again when that's resolved."
        default: " It's unticked until you scan again."
        }
    }

    private func ownerID(_ r: RunRecord.StepResult) -> String {
        model.snapshot?.owners.first { $0.items.contains { $0.id == r.step.item.id } }?.id ?? ""
    }
}

/// The interval shown alongside the run's readings in Results and History.
func readingInterval(_ run: RunRecord) -> String {
    let start = run.started
    guard let end = run.endReadingDate else { return "Started \(start.formatted(date: .abbreviated, time: .shortened))" }
    return (min(start, end)..<max(start, end)).formatted(date: .abbreviated, time: .shortened)
}

/// Free space on the Mac for one interval: the headline, both readings with when they were
/// taken, and, for any measured change, why it can't be credited to the cleanup. Never
/// colored: a rise isn't a success.
struct FreeSpaceText: View {
    let freeSpace: FreeSpace
    let caveat: String?
    var when: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(freeSpace.headline).font(.headline)
            if let readings = freeSpace.readingsText {
                Text([readings, when].compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary)
            }
            if let caveat { Text(caveat).font(.caption).foregroundStyle(.secondary) }
        }
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

/// One box per destination the run had steps for, never added together.
struct SummaryColumns: View {
    let columns: [RunSummary.Column]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(columns, id: \.destination) { c in
                VStack(alignment: .leading, spacing: 3) {
                    Text(c.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(c.amount).font(.title3.weight(.semibold))
                    if let note = c.note { Text(note).font(.caption) }
                    ForEach(c.details, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// A later deletion from the Trash: its own event, date and readings. It changes nothing
/// the run reported.
struct TrashDeletionView: View {
    let deletion: RunRecord.TrashDeletion

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(deletion.title).font(.headline)
            Text("\(deletion.date.formatted(date: .abbreviated, time: .shortened)) · \(plural(deletion.deleted.count, "item"))\(deletion.includedPickedFiles ? ", including your picked files" : "")")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            FreeSpaceText(freeSpace: deletion.freeSpaceReadings, caveat: deletion.freeSpaceCaveat)
            if !deletion.deleted.isEmpty {
                DisclosureGroup("Show deleted items and their sizes at deletion") {
                    PathList(lines: deletion.deleted.map { "\($0.original) · \([$0].bytesText)" }, maxHeight: 120)
                }
                .font(.caption)
            }
            if !deletion.refused.isEmpty {
                Text("The app couldn't verify or finish deleting \(plural(deletion.refused.count, "item")). \(deletion.refused.count == 1 ? "It stays" : "They stay") on this record.")
                    .font(.caption).foregroundStyle(Color.warningText).fixedSize(horizontal: false, vertical: true)
                PathList(lines: deletion.refused, maxHeight: 100)
            }
        }
        .monospacedDigit()
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Full, selectable paths in a short scrolling box; long lines wrap instead of being cut.
struct PathList: View {
    let lines: [String]
    let maxHeight: CGFloat

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(lines.indices, id: \.self) { i in
                    Text(lines[i]).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        // A fixed height: a scroll view inside another one, or in the footer, has no ideal one.
        .frame(height: min(maxHeight, CGFloat(lines.count) * 17 + 2))
    }
}

/// Lists a skipped cache folder again so it can be reviewed and run without a full scan.
struct RefreshButton: View {
    let model: AppModel
    let itemID: String
    @State private var state: String?

    var body: some View {
        if let state {
            Text(state).font(.caption).foregroundStyle(.secondary)
        } else {
            Button("List it again and tick it") {
                state = "Listing…"
                Task { state = await model.refresh(itemID) ? "Listed again and ticked: review it in the next preview." : "Couldn't list it completely. Scan again." }
            }
            .buttonStyle(.link).font(.caption)
        }
    }
}
