import SwiftUI

/// The ask-above row: upstream never fetches more than
/// `DownloadSyncPolicy.askAbove` new songs for one playlist without asking.
/// Shown on the Settings storage page and in the Downloads manager.
struct DownloadSyncApprovalRow: View {
    let approval: DownloadSync.PendingApproval

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "\(approval.title) has \(approval.newCount) new songs"))
            HStack {
                Button("Download") { DownloadSync.shared.approve(recordId: approval.browseId) }
                Button("Not Now") { DownloadSync.shared.dismiss(recordId: approval.browseId) }
            }
            .buttonStyle(.borderless)
        }
    }
}
