import SwiftUI
import Observation
#if os(iOS)
import UIKit
#endif

/// One latest-release record supplies version, notes and the platform download.
@MainActor @Observable final class UpdateChecker {
    static let shared = UpdateChecker()
    static let latestReleaseURL = URL(string: "https://github.com/bagumamartin/BitChord/releases/latest")!
    /// The page a nightly listener opens: prereleases never answer "latest".
    static let releasesListURL = URL(string: "https://github.com/bagumamartin/BitChord/releases")!
    private(set) var available: AppReleaseUpdate?
    private(set) var latest: AppReleaseUpdate?
    private(set) var checking = false
    private(set) var lastCheckedAt: Date?
    var problem: String?

    /// Read per check, so a channel switch is honoured without a restart.
    var channel: UpdateChannel { UpdateChannel.current }

    var currentIdentity: ReleaseIdentity {
        ReleaseIdentity(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0",
                        build: (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init))
    }
    var currentVersion: String { currentIdentity.label }
    var comparableVersion: String { currentIdentity.version }
    var buildChannel: String {
        #if DEBUG
        return "Development build"
        #else
        return "Release build"
        #endif
    }
    var revision: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "BitChordRevision") as? String,
              !value.isEmpty, value != "unknown", !value.contains("$(") else { return nil }
        return value
    }
    var comparison: ReleaseIdentity.Comparison? { latest?.identity.compared(to: currentIdentity) }
    var status: String {
        if checking { return "Checking the \(channel.label) channel for updates…" }
        if let problem { return problem }
        guard let latest else { return "The \(channel.label) channel has not been checked yet." }
        switch comparison {
        case .newer: return "Update available · \(latest.identity.label)"
        case .same: return "You have the latest build on the \(channel.label) channel."
        case .older: return "Your installed build is ahead of the \(channel.label) channel (\(latest.identity.label))."
        case .unknownBuild: return "The \(channel.label) channel's version is \(latest.version). Its build number is not reported, so an exact build comparison is unavailable."
        case nil: return "The \(channel.label) channel's version could not be compared with this build."
        }
    }
    func pollOnce() async {
        if let lastCheckedAt, Date().timeIntervalSince(lastCheckedAt) < 6 * 3600 { return }
        _ = await refresh(notify: true)
    }
    @discardableResult func check() async -> AppReleaseUpdate? { await refresh(notify: false) }
    private func refresh(notify: Bool) async -> AppReleaseUpdate? {
        guard !checking else { return available }
        checking = true
        problem = nil
        defer { checking = false }
        guard let release = await fetchLatest() else {
            problem = "Couldn’t check GitHub. The last known release may be out of date; try again."
            return nil
        }
        latest = release
        lastCheckedAt = Date()
        guard release.identity.compared(to: currentIdentity) == .newer else {
            available = nil
            return nil
        }
        if !notify || !UpdateAcknowledgementStore.contains(release.id) { available = release }
        return release
    }
    func dismiss() {
        if let id = available?.id { UpdateAcknowledgementStore.record(id) }
        available = nil
    }
    /// A channel switch re-answers the two questions the page shows, because
    /// the release it listed a moment ago may belong to the other channel.
    func switchChannel(_ channel: UpdateChannel) async {
        UpdateChannel.set(channel)
        lastCheckedAt = nil
        latest = nil
        available = nil
        problem = nil
        _ = await refresh(notify: true)
    }
    /// Where "Open Latest Release" goes. A prerelease never answers the
    /// repository's "latest", so the nightly channel links to the release it
    /// found, or to the list when it has not checked yet.
    var openReleaseURL: URL {
        if channel == .nightly { return latest?.releaseUrl ?? Self.releasesListURL }
        return Self.latestReleaseURL
    }
    private func fetchLatest() async -> AppReleaseUpdate? {
        do {
            if channel == .nightly {
                let data = try await fetch(URL(string: "https://api.github.com/repos/bagumamartin/BitChord/releases?per_page=30")!)
                let payloads = try JSONDecoder().decode([GitHubReleasePayload].self, from: data)
                guard let payload = payloads.first(where: { $0.prerelease && $0.tag_name.hasPrefix("nightly-v") }) else { return nil }
                return try await update(from: payload)
            }
            let data = try await fetch(URL(string: "https://api.github.com/repos/bagumamartin/BitChord/releases/latest")!)
            let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
            guard !payload.draft, !payload.prerelease else { return nil }
            return try await update(from: payload)
        } catch { return nil }
    }
    /// One GitHub release object as this app can offer it, or nil when the
    /// payload fails the checks that make a notice trustworthy.
    private func update(from payload: GitHubReleasePayload) async throws -> AppReleaseUpdate? {
        guard let page = URL(string: payload.html_url), page.scheme == "https", page.host == "github.com",
              page.path.hasPrefix("/bagumamartin/BitChord/releases/tag/") else { return nil }
        // A nightly tag carries its channel as a prefix; the version under it
        // is the plain number the manifest and the installed build use.
        let version = payload.tag_name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "^(?:nightly-)?[vV]", with: "", options: .regularExpression)
        guard ReleaseIdentity(version: version, build: nil).compared(to: currentIdentity) != nil else { return nil }
        #if os(iOS)
        let platform = "ios"
        #else
        let platform = "macos"
        #endif
        let prefix = "/bagumamartin/BitChord/releases/download/\(payload.tag_name)/"
        let assets = payload.assets.filter { $0.url?.path.hasPrefix(prefix) == true }
        var manifest: ReleaseManifest?
        let manifests = assets.filter { $0.name == "release.json" }
        if !manifests.isEmpty {
            // A malformed/incomplete release must not silently fall back to an arbitrary file.
            guard manifests.count == 1, let url = manifests[0].url,
                  manifests[0].size > 0, manifests[0].size < 128_000 else { return nil }
            let document = try await fetch(url)
            let decoded = try JSONDecoder().decode(ReleaseManifest.self, from: document)
            guard decoded.version == version, decoded.schema == 1, decoded.build > 0,
                  decoded.artifact(for: platform, assets: assets) != nil else { return nil }
            manifest = decoded
        }
        let artifact = manifest?.artifact(for: platform, assets: assets)
        let download = artifact.flatMap { item in assets.first { $0.name == item.name } }
            ?? AppReleaseUpdate.legacyAsset(platform: platform, assets: assets, version: version)
        return AppReleaseUpdate(identity: ReleaseIdentity(version: version, build: manifest?.build),
            releaseUrl: page, notes: payload.body, publishedAt: payload.published_at.flatMap { ISO8601DateFormatter().date(from: $0) },
            download: download, artifact: artifact, revision: manifest?.revision)
    }
    private func fetch(_ url: URL) async throws -> Data {
        var target = url
        for hop in 0...3 {
            try Task.checkCancellation()
            guard let session = ProxyTransport.shared.session(for: target) else {
                throw URLError(.cannotConnectToHost)
            }
            var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.setValue("BitChord Apple updater", forHTTPHeaderField: "User-Agent")
            if target.host == "api.github.com" {
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 200 { return data }
            // Only the validated manifest needs GitHub's signed asset redirect.
            // Re-evaluate proxy routing for every hop without forwarding headers.
            guard url.host == "github.com", url.lastPathComponent == "release.json",
                  hop < 3, [301, 302, 303, 307, 308].contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: target)?.absoluteURL,
                  next.scheme == "https", next.host == "release-assets.githubusercontent.com",
                  next.user == nil, next.password == nil, next.port == nil || next.port == 443
            else { throw URLError(.badServerResponse) }
            target = next
        }
        throw URLError(.httpTooManyRedirects)
    }
}

enum UpdateAcknowledgementStore {
    private static let key = "bitchord.acknowledgedUpdateVersions"
    static func contains(_ version: String) -> Bool { (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(version) }
    static func record(_ version: String) {
        var versions = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        versions.insert(version)
        UserDefaults.standard.set(versions.sorted(), forKey: key)
    }
}

struct UpdateSheet: View {
    let release: AppReleaseUpdate
    @Environment(\.dismiss) private var dismiss
    /// Every release between the installed version and this one, so someone
    /// who skipped several updates sees all of their notes, not only the last.
    @State private var missed: [ReleaseNotesEntry] = []
    var body: some View {
        NavigationStack {
            Form {
                Section("Version") {
                    LabeledContent("Installed", value: UpdateChecker.shared.currentVersion)
                    LabeledContent("Published", value: release.identity.label)
                    if let date = release.publishedAt { LabeledContent("Published on", value: date.formatted(date: .abbreviated, time: .omitted)) }
                    if let revision = release.revision { LabeledContent("Revision", value: revision) }
                }
                if missed.isEmpty {
                    Section("What’s New") { ReleaseNotesView(markdown: release.notes ?? "") }
                } else {
                    ReleaseNotesSections(entries: missed)
                }
                Section("Installation") { ReleaseInstallationView(release: release) }
            }
            .formStyle(.grouped)
            .task {
                let installed = UpdateChecker.shared.currentIdentity.version
                guard release.identity.compared(to: UpdateChecker.shared.currentIdentity) == .newer else { return }
                missed = await ReleaseHistory.entries(after: installed, through: release.version) ?? []
            }
            .navigationTitle("Release Details")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }
}

struct ReleaseInstallationView: View {
    let release: AppReleaseUpdate
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if release.identity.compared(to: UpdateChecker.shared.currentIdentity) == .older {
                Text("This published installer is older than your installed build. Keep the installed build unless you intentionally want to return to this release.")
                Link("View older release", destination: release.releaseUrl)
            } else {
                #if os(macOS)
                Text("Use BitChord’s Mac updater to download, verify and replace the app. It uses the project’s signed update feed.")
                Button("Open Mac Updater") { MacUpdateManager.shared.checkNow() }.buttonStyle(.borderedProminent)
                Text("For a first installation or manual recovery, download the DMG, open it and move BitChord into Applications, replacing the existing app.").font(.footnote).foregroundStyle(.secondary)
                #else
                IOSSourceInstaller(ipa: release.download?.url)
                #endif
                if let download = release.download, let url = download.url {
                    Link(destination: url) { Text(download.name.lowercased().hasSuffix(".ipa") ? "Download iOS IPA" : "Download Mac DMG") }
                    Text(download.name).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                } else {
                    Text("No unambiguous installer for this platform is attached. Check the release page.").font(.footnote)
                }
                if let artifact = release.artifact {
                    Text("Requires \(artifact.minimumOS)").font(.footnote)
                    Text("SHA-256: \(artifact.sha256)").font(.caption.monospaced()).textSelection(.enabled)
                }
                Link("Release notes and all files", destination: release.releaseUrl)
            }
        }
    }
}

#if os(iOS)
enum IOSUpdateLink {
    static func url(ipa: URL?, signer: String) -> URL? {
        guard signer == "ESign Reborn" || signer == "ESign",
              let ipa, ipa.scheme == "https", ipa.host == "github.com",
              ipa.path.hasPrefix("/bagumamartin/BitChord/releases/download/"),
              ipa.pathExtension == "ipa", ipa.user == nil, ipa.password == nil,
              let encoded = ipa.absoluteString.addingPercentEncoding(
                withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
              ) else { return nil }
        let scheme = signer == "ESign Reborn" ? "esignreborn" : "esign"
        return URL(string: scheme + "://install?url=" + encoded)
    }

}

struct IOSSourceInstaller: View {
    let ipa: URL?
    private static let source = "https://bagumamartin.github.io/BitChord/source.json"
    @AppStorage("bitchord.signer") private var signer = "ESign Reborn"
    @State private var copied = false
    @Environment(\.openURL) private var openURL
    @State private var failed = false

    private var prefix: String? {
        switch signer {
        case "ESign": "esign://addsource?url="
        case "AltStore Classic": "altstore://source?url="
        case "SideStore": "sidestore://source?url="
        case "Feather": "feather://source/"
        default: nil
        }
    }

    var body: some View {
        Picker("Signing app", selection: $signer) {
            ForEach(["ESign Reborn", "ESign", "AltStore Classic", "SideStore", "Feather", "Other"], id: \.self) {
                Text($0)
            }
        }
        .onChange(of: signer) { failed = false }
        if let installURL = IOSUpdateLink.url(ipa: ipa, signer: signer) {
            Button("Open IPA in " + signer) {
                openURL(installURL) { accepted in failed = !accepted }
            }
            .buttonStyle(.borderedProminent)
            Text("Confirm the GitHub download, then sign and install with the same team and bundle ID. Keep your existing app installed.")
                .font(.footnote)
        }
        DisclosureGroup("Subscribe for updates") {
            Text("Already subscribed? Refresh your sources and install BitChord over this copy with the same signing team and bundle ID. Deleting the app removes local data.")
                .font(.footnote)
            if let prefix, let url = URL(string: prefix + Self.source) {
                Button("Add source to " + signer) {
                    openURL(url) { accepted in failed = !accepted }
                }
                .buttonStyle(.borderedProminent)
            }

            Button(copied ? "Source URL copied" : "Copy source URL") {
                UIPasteboard.general.string = Self.source
                copied = true
            }
            .buttonStyle(.bordered)
            if signer == "ESign Reborn" {
                Text("In Reborn, open AppStore and paste the URL when adding a source. You only need to add it once.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        if failed {
            Text("Couldn’t open the signer. Add the source manually or download the IPA below.").font(.footnote)
        }
        Link("Installation guide", destination: URL(string: "https://bagumamartin.github.io/BitChord/")!)
    }
}
#endif
