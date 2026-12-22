#if os(macOS)
import Observation
import Sparkle
import SwiftUI

/// Sparkle owns the Mac download, signature check, replacement, and relaunch flow.
/// Its settings live with the About controls so people can choose scheduled checks
/// and whether verified updates should install in the background when BitChord quits.
@MainActor
@Observable
final class MacUpdateManager {
    static let shared = MacUpdateManager()

    let controller: SPUStandardUpdaterController

    /// Chosen per check, so switching the channel takes effect without a
    /// restart: stable leaves the baked-in feed alone.
    private final class FeedDelegate: NSObject, SPUUpdaterDelegate {
        func feedURLString(for updater: SPUUpdater) -> String? {
            UpdateChannel.current == .nightly ? UpdateChannel.nightlyFeedURL : nil
        }
    }
    private let feedDelegate = FeedDelegate()

    private init() {
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: feedDelegate,
            userDriverDelegate: nil
        )
    }

    var updater: SPUUpdater { controller.updater }

    func checkNow() {
        controller.checkForUpdates(nil)
    }
}

/// BitChord ▸ Check for Updates…, under About as in other Mac apps.
struct UpdateCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { MacUpdateManager.shared.checkNow() }
        }
    }
}

struct MacUpdateSettings: View {
    @State private var manager = MacUpdateManager.shared
    @State private var checksAutomatically = true
    @State private var installsAutomatically = false

    var body: some View {
        Group {
            Toggle("Check for updates automatically", isOn: $checksAutomatically)
            .onChange(of: checksAutomatically) { _, value in
                manager.updater.automaticallyChecksForUpdates = value
            }

            Toggle("Download and install updates automatically", isOn: $installsAutomatically)
            .onChange(of: installsAutomatically) { _, value in
                manager.updater.automaticallyDownloadsUpdates = value
            }
        }
        .task {
            checksAutomatically = manager.updater.automaticallyChecksForUpdates
            installsAutomatically = manager.updater.automaticallyDownloadsUpdates
        }
    }
}
#endif
