import SwiftUI

/// Settings ▸ About ▸ Software Update.
struct UpdatesSettingsPage: View {
    @State private var checker = UpdateChecker.shared
    @State private var showingRelease = false
    @State private var channel = UpdateChannel.current

    /// The published release, when it is newer than this build.
    private var newer: AppReleaseUpdate? {
        guard let latest = checker.latest,
              latest.identity.compared(to: checker.currentIdentity) == .newer else { return nil }
        return latest
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    if let newer {
                        Text("BitChord \(newer.identity.version)").font(.headline)
                        if let date = newer.publishedAt {
                            Text(date, format: .dateTime.day().month(.wide).year())
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("BitChord \(checker.currentIdentity.version)").font(.headline)
                        Text(checker.status).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                if checker.latest != nil {
                    Button("What’s New") { showingRelease = true }
                }
                Button {
                    Task { await checker.check() }
                } label: {
                    HStack {
                        Text("Check for Updates")
                        Spacer()
                        if checker.checking { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(checker.checking)
            }
            #if os(iOS)
            RenewalSection()
            Section("Install") {
                if let newer {
                    ReleaseInstallationView(release: newer)
                } else {
                    IOSSourceInstaller(ipa: nil, channel: channel)
                }
            }
            #else
            Section {
                if newer != nil {
                    Button("Install Update…") { MacUpdateManager.shared.checkNow() }
                }
                MacUpdateSettings()
            }
            #endif
            Section {
                SettingsPicker("Update Channel", selection: Binding(
                    get: { channel },
                    set: { picked in
                        channel = picked
                        Task { await checker.switchChannel(picked) }
                    }
                )) {
                    ForEach(UpdateChannel.allCases) { Text($0.label).tag($0) }
                }
            } footer: {
                Text(channel.detail)
            }
            Section("This Build") {
                LabeledContent("Version", value: checker.currentVersion)
                LabeledContent("Type", value: checker.buildChannel)
                if let revision = checker.revision {
                    LabeledContent("Revision", value: revision).textSelection(.enabled)
                }
                Link("All Releases", destination: checker.openReleaseURL)
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("Software Update")
        .task { await checker.pollOnce() }
        .sheet(isPresented: $showingRelease) {
            if let release = checker.latest { UpdateSheet(release: release) }
        }
    }
}
