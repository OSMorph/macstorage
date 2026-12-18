import AppKit
import Foundation
import Observation
import StorageCore
import SwiftUI
import UniformTypeIdentifiers

/// One presentation, with the scan and its access state frozen when review starts.
@MainActor @Observable
final class DiagnosticsReview {
    private let session: Diagnostics.Session?
    private let fullDiskAccess: Bool
    let incomplete: Bool
    var hasSession: Bool { session != nil }

    var extraWords = "" {
        didSet {
            guard extraWords != oldValue else { return }
            revision += 1
            regenerate()
        }
    }
    @ObservationIgnored fileprivate private(set) var revision = 0
    private(set) var report: Diagnostics.Report?
    private(set) var generating = false
    private(set) var saving = false
    private(set) var saveError: String?

    init(session: Diagnostics.Session?, fullDiskAccess: Bool, incomplete: Bool) {
        self.session = session
        self.fullDiskAccess = fullDiskAccess
        self.incomplete = incomplete
        regenerate()
    }

    private func regenerate() {
        report = nil
        saveError = nil
        // A running formatter can't be interrupted. Keep only the latest edit for its next pass.
        guard let session, !generating else { return }
        generating = true
        Task { [weak self, fullDiskAccess, incomplete] in
            while let revision = self?.revision {
                if revision > 0 { try? await Task.sleep(for: .milliseconds(150)) }
                guard revision == self?.revision, let words = self?.extraWords else { continue }
                let result = await Task.detached(priority: .userInitiated) {
                    Diagnostics.report(session,
                        appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                        osVersion: ProcessInfo.processInfo.operatingSystemVersion,
                        fullDiskAccess: fullDiskAccess, incomplete: incomplete, extraWords: words)
                }.value
                guard let self, revision == self.revision else { continue }
                self.report = result
                self.generating = false
                return
            }
        }
    }

    /// The tour can supply a throwing writer without choosing or touching a file.
    func save(using write: @escaping @Sendable (String) throws -> Void) {
        guard let report, !saving else { return }
        saveError = nil
        saving = true
        let revision = self.revision
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) { try write(report.text) }.value
            } catch {
                if revision == self.revision { saveError = "Couldn’t save the report. Choose another location." }
            }
        }
    }
}

struct DiagnosticsSheet: View {
    @Bindable var review: DiagnosticsReview
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Diagnostics report").font(.title3.weight(.semibold))
                Text("This report shows which checks ran, how long they took and selected examples with names replaced. Review it before sharing. Nothing is sent automatically.")
                    .fixedSize(horizontal: false, vertical: true)
                if review.hasSession {
                    if review.incomplete {
                        Label("This scan is incomplete.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.warningText)
                    }
                    LabeledContent("Extra words to hide (comma-separated)") {
                        TextField("", text: $review.extraWords)
                            .textFieldStyle(.roundedBorder).autocorrectionDisabled().disabled(review.saving)
                    }
                    preview
                } else {
                    Label("Scan again to create a report for this session.", systemImage: "doc.text.magnifyingglass")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .snapshotMarker("diagnostics-no-scan")
                }
            }
            .padding(20)
            Divider()
            HStack {
                if let error = review.saveError {
                    Label {
                        Text(error).foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.errorText)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } else if review.saving {
                    ProgressView("Saving…").controlSize(.small)
                }
                Spacer()
                Group {
                    Button("Copy") {
                        if let report = review.report, !review.saving { copyToPasteboard(report.text) }
                    }
                    Button("Save report…", action: save)
                }
                .disabled(review.report == nil || review.saving)
                Button("Close", role: .cancel, action: close).keyboardShortcut(.cancelAction).disabled(review.saving)
            }
            .padding(16)
        }
        .interactiveDismissDisabled(review.saving)
    }

    @ViewBuilder private var preview: some View {
        if let report = review.report {
            Text("\(plural(report.replacementCount, "replacement")) · \(plural(report.omissionCount, "omission"))")
                .monospacedDigit().foregroundStyle(.primary)
            ReportPreview(text: report.text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                .snapshotMarker(review.saveError != nil ? "diagnostics-save-error" :
                                review.extraWords.isEmpty ? "diagnostics" : "diagnostics-redacted")
        } else if review.generating {
            ProgressView("Preparing the report…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Label {
                Text("Couldn’t create the report. Edit the extra words and try again.").foregroundStyle(.primary)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.errorText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func save() {
        guard review.report != nil, !review.saving else { return }
        let revision = review.revision
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "macstorage-diagnostics.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url, revision == review.revision else { return }
        review.save { text in try text.write(to: url, atomically: true, encoding: .utf8) }
    }
}

/// Keep one selectable document and let the text system lay out the visible portion.
private struct ReportPreview: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.setAccessibilityLabel("Report preview")
        if view.textLayoutManager == nil { view.layoutManager?.allowsNonContiguousLayout = true }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let view = scroll.documentView as! NSTextView
        if view.string != text { view.string = text }
    }
}
