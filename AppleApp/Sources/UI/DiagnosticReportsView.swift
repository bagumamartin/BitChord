import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct DiagnosticReportsView: View {
    @Environment(PlaybackController.self) private var controller
    @State private var savedReport: URL?
    @State private var message: String?
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                Text("Recent technical events stay on this device. Reports exclude credentials and private paths. Audio capture is available separately in Audio Pipeline.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Report") {
                Button {
                    save()
                } label: {
                    Text(savedReport == nil ? "Save Diagnostic Report" : "Save Another Diagnostic Report")
                }
                if let savedReport {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(message ?? savedReport.lastPathComponent)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        ShareLink("Share Diagnostic Report", item: savedReport)
                        #if os(macOS)
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([savedReport])
                        }
                        #endif
                    }
                }
                if let problem {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            Section("History") {
                Button("Clear Diagnostic History", role: .destructive) {
                    PlaybackDebugLog.shared.clearHistory()
                    savedReport = nil
                    problem = nil
                    message = "Diagnostic history cleared."
                }
                if savedReport == nil, let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Diagnostic Reports")
    }

    /// Saves through the platform's own save flow. The report is staged, the
    /// listener chooses where it lands, and the page answers with the path it
    /// was written to; a silent drop into a temporary folder that nobody can
    /// find is not a save.
    private func save() {
        do {
            let staged = try PlaybackDebugLog.shared.saveReport(snapshot: controller.diagnosticSnapshot)
            #if os(macOS)
            let panel = NSSavePanel()
            panel.title = "Save Diagnostic Report"
            panel.allowedContentTypes = [.plainText]
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = staged.lastPathComponent
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            guard panel.runModal() == .OK, let target = panel.url else { return }
            if FileManager.default.fileExists(atPath: target.path) {
                try? FileManager.default.removeItem(at: target)
            }
            try FileManager.default.copyItem(at: staged, to: target)
            try? FileManager.default.removeItem(at: staged)
            savedReport = target
            message = "Saved to \(target.path)"
            problem = nil
            #else
            savedReport = staged
            message = "Report ready to share."
            problem = nil
            #endif
        } catch {
            problem = error.localizedDescription
        }
    }
}
