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
                Button("Save Report…", action: save)
                if let savedReport {
                    ShareLink("Share Report", item: savedReport)
                    #if os(macOS)
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([savedReport])
                    }
                    #endif
                }
            } footer: {
                if let problem {
                    Text(problem).foregroundStyle(.red)
                } else if let message {
                    Text(message)
                } else {
                    Text("A record of recent playback problems. It leaves out passwords and private file paths, and stays here until you share it.")
                }
            }
            Section {
                Button("Clear History", role: .destructive) {
                    PlaybackDebugLog.shared.clearHistory()
                    savedReport = nil
                    problem = nil
                    message = String(localized: "History cleared.")
                }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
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
            panel.title = String(localized: "Save Diagnostic Report")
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
            message = String(localized: "Saved to \(target.deletingLastPathComponent().lastPathComponent).")
            problem = nil
            #else
            savedReport = staged
            message = String(localized: "Report ready to share.")
            problem = nil
            #endif
        } catch {
            problem = error.localizedDescription
        }
    }
}
