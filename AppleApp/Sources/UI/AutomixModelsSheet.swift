import SwiftUI
import BitChordShared

/// Whether an Automix model download may use the connection in hand.
@MainActor
enum AutomixModelsPolicy {
    static var isMetered: Bool { NetworkQuality.shared.metered }

    static var wifiOnly: Bool {
        PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true)
    }

    /// True when the transfer may start right now.
    static var allowMetered: Bool { !(isMetered && wifiOnly) }
}

/// Some models as the one download they are to the listener: where it stands is
/// where the one furthest from done stands.
@MainActor
struct ModelDownload {
    enum Stage: Equatable { case offer, downloading, paused, waitingForWifi, failed(String), update, ready }

    let ids: [AutomixModelStore.ModelID]
    let store = AutomixModelStore.shared

    var stage: Stage {
        let all = ids.map(store.status(of:))
        if all.allSatisfy(\.isInstalled) { return .ready }
        if all.contains(where: \.isBusy) { return .downloading }
        for case .failed(let message) in all { return .failed(message) }
        if all.contains(.blockedByWifi) { return .waitingForWifi }
        if all.contains(where: { if case .paused = $0 { true } else { false } }) { return .paused }
        return all.contains(.notInstalled) ? .offer : .update
    }

    var totalBytes: Int64 { ids.reduce(0) { $0 + store.spec($1).byteCount } }

    var arrivedBytes: Int64 {
        ids.reduce(0) { sum, id in
            let size = store.spec(id).byteCount
            return switch store.status(of: id) {
            case .installed, .verifying: sum + size
            case .downloading(let part): sum + Int64(Double(size) * part)
            case .paused(let bytes): sum + bytes
            default: sum
            }
        }
    }

    func start(anyNetwork: Bool = false) {
        for id in ids { store.start(id, allowMetered: anyNetwork || AutomixModelsPolicy.allowMetered) }
    }

    func cancel() { for id in ids { store.cancel(id) } }
    func remove() { for id in ids { store.remove(id) } }
    func verify() { Task { for id in ids where store.status(of: id).isInstalled { await store.verify(id) } } }
}

/// A model download as rows of a Settings page: how far it is, or what it takes
/// up, and what can be done about it.
struct ModelDownloadRows: View {
    let download: ModelDownload
    /// Set when a switch on the page starts and stops the download.
    var switchedOn: Bool?
    var removed: () -> Void = {}

    private struct Action: Identifiable {
        let title: String
        var role: ButtonRole?
        let run: () -> Void
        var id: String { title }
    }

    var body: some View {
        let total = AutomixModelStore.bytes(download.totalBytes)
        let part = String(localized: "\(AutomixModelStore.bytes(download.arrivedBytes)) of \(total)")
        let fraction = Double(download.arrivedBytes) / Double(max(download.totalBytes, 1))
        let mayStart = switchedOn != false
        switch download.stage {
        case .offer where mayStart:
            rows("Not Installed", total, [Action(title: String(localized: "Download")) { download.start() }])
        case .update where mayStart:
            rows("Update Available", total, [Action(title: String(localized: "Update")) { download.start() }, remove])
        case .downloading:
            rows("Downloading", part, progress: fraction, switchedOn == nil
                ? [Action(title: String(localized: "Cancel Download")) { download.cancel() }] : [])
        case .paused:
            rows("Paused", part, progress: fraction, (mayStart ? [Action(title: String(localized: "Resume")) { download.start() }] : [])
                + [Action(title: String(localized: "Discard Download"), role: .destructive) { download.remove() }])
        case .waitingForWifi where mayStart:
            rows("Waiting for Wi-Fi", total, [Action(title: String(localized: "Download Now")) { download.start(anyNetwork: true) }])
        case .failed(let message) where mayStart:
            Text(message).foregroundStyle(.secondary)
            rows("Not Installed", total, [Action(title: String(localized: "Try Again")) { download.start() }])
        case .ready:
            rows("Storage Used", AutomixModelStore.bytes(download.store.bytesOnDisk(download.ids)), [
                Action(title: String(localized: "Check for Damage")) { download.verify() }, remove,
            ])
        default:
            EmptyView()
        }
    }

    private var remove: Action {
        Action(title: String(localized: "Remove Download"), role: .destructive) {
            download.remove()
            removed()
        }
    }

    /// The Mac keeps its buttons on the line they act on; iPhone and iPad give
    /// each a line of its own.
    @ViewBuilder
    private func rows(_ title: LocalizedStringKey, _ value: String, progress: Double? = nil, _ actions: [Action]) -> some View {
        VStack(spacing: 8) {
            LabeledContent(title) {
                Text(value).monospacedDigit()
                #if os(macOS)
                buttons(actions)
                #endif
            }
            if let progress { ProgressView(value: min(progress, 1)) }
        }
        #if os(iOS)
        buttons(actions)
        #endif
    }

    private func buttons(_ actions: [Action]) -> some View {
        ForEach(actions) { Button($0.title, role: $0.role, action: $0.run) }
    }
}

/// Word Timing: one switch, and the download it needs.
struct WordTimingView: View {
    @Binding var isOn: Bool
    let changed: () -> Void

    private let download = ModelDownload(ids: [.lyrics])

    /// The page in a word, for the row that opens it.
    static func summary(isOn: Bool) -> String {
        guard isOn else { return String(localized: "Off") }
        return switch ModelDownload(ids: [.lyrics]).stage {
        case .ready, .update: String(localized: "On")
        case .downloading: String(localized: "Downloading")
        case .paused: String(localized: "Paused")
        case .waitingForWifi: String(localized: "Waiting for Wi-Fi")
        case .offer, .failed: String(localized: "Not Installed")
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Word Timing", isOn: $isOn.animation())
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Lights each word as it is sung. Works the device harder.")
                    Text("Works in most languages.")
                    if !isOn, download.stage == .offer {
                        Text("One download of \(AutomixModelStore.bytes(download.totalBytes))")
                    }
                }
            }
            Section {
                ModelDownloadRows(download: download, switchedOn: isOn) { withAnimation { isOn = false } }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Word Timing")
        .animation(.default, value: download.stage)
        .onChange(of: isOn) { _, on in
            if on { download.start() } else { download.cancel() }
            changed()
        }
        .task { await download.store.refresh() }
    }
}

/// The offer to download what Automix listens with, at first launch or when
/// Automix is switched on without it.
///
/// One decision and one download: what it does for the music, how much it
/// takes, yes or not now. The models themselves are listed in Settings.
struct AutomixModelsSheet: View {
    /// Called when the listener declines, so the app remembers not to reprompt on launch.
    var onDecline: () -> Void = {}

    @Environment(\.dismiss) private var dismiss

    private let store = AutomixModelStore.shared
    @AppStorage(LyricModelFile.switchKey) private var wordTiming = false
    /// Asked for here, and switched on once the download is.
    @State private var wantsWordTiming = false

    /// What this download is made of. Word timing is left out until it is asked
    /// for: it is the largest model and the most work for the device.
    private var ids: [AutomixModelStore.ModelID] {
        AutomixModelStore.ModelID.allCases + (wordTiming || wantsWordTiming ? [.lyrics] : [])
    }

    private var offersWordTiming: Bool {
        #if arch(x86_64)
        false
        #else
        !wordTiming && !store.status(of: .lyrics).isInstalled && stage != .downloading && stage != .ready
        #endif
    }

    var body: some View {
        content
            .task { await store.refresh() }
            .animation(.smooth(duration: 0.3), value: stage)
            .sensoryFeedback(.success, trigger: stage) { old, new in old == .downloading && new == .ready }
    }

    #if os(macOS)
    private var content: some View {
        VStack(spacing: 0) {
            pitch
                .padding(.horizontal, 36)
                .padding(.top, 32)
                .padding(.bottom, 28)
            VStack(spacing: 14) {
                progress
                HStack {
                    secondaryButton
                    Spacer()
                    primaryButton
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
                .controlSize(.large)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
    #else
    private var content: some View {
        ScrollView {
            pitch
                .frame(maxWidth: 420)
                .padding(.horizontal, 32)
                .padding(.top, 44)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 14) {
                progress
                primaryButton
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                secondaryButton
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
            }
            .controlSize(.large)
            .frame(maxWidth: 420)
            .padding(.horizontal, 28)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .presentationDetents([.fraction(0.85), .large])
        .presentationDragIndicator(.visible)
    }
    #endif

    // MARK: - What it is

    private var pitch: some View {
        VStack(spacing: 28) {
            VStack(spacing: 10) {
                Group {
                    if stage == .ready {
                        Image(systemName: "checkmark.circle.fill")
                            .scaledFont(size: 50, weight: .medium)
                            .symbolRenderingMode(.hierarchical)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    } else {
                        AutomixGlyph(size: 54)
                            .transition(.opacity)
                    }
                }
                .foregroundStyle(.tint)
                .frame(height: 60)
                .accessibilityHidden(true)
                Text(stage == .ready ? "Automix Is Ready" : "Automix Transitions")
                    .font(.title.bold())
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 20) {
                point("metronome", "Beat Detection", "Lands transitions on the beat.")
                point("music.mic", "Vocal Detection", "Keeps two singers from overlapping.")
                if ids.contains(.lyrics), !offersWordTiming {
                    point("quote.bubble", "Word Timing", "Lights each word as it is sung.")
                }
                point("lock", "Private", "Your music is analyzed on this device and never leaves it.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if offersWordTiming {
                Toggle(isOn: $wantsWordTiming.animation(.smooth(duration: 0.3))) {
                    VStack(alignment: .leading, spacing: 2) {
                        (Text("Word Timing") + Text(verbatim: "  \(store.spec(.lyrics).sizeText)")
                            .font(.footnote).foregroundStyle(.secondary))
                            .font(.headline)
                        Text("Lights each word as it is sung. Works the device harder.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .padding(14)
                .background(.primary.opacity(0.05), in: .rect(cornerRadius: 14, style: .continuous))
                .transition(.opacity)
            }
        }
    }

    private func point(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .scaledFont(size: 22)
                .foregroundStyle(.tint)
                .frame(width: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - The download

    private var models: ModelDownload { ModelDownload(ids: ids) }
    private var stage: ModelDownload.Stage { models.stage }

    @ViewBuilder
    private var progress: some View {
        let total = AutomixModelStore.bytes(models.totalBytes)
        VStack(spacing: 8) {
            if stage == .downloading || stage == .paused {
                ProgressView(value: Double(models.arrivedBytes), total: Double(max(models.totalBytes, 1)))
            }
            switch stage {
            case .downloading, .paused:
                Text("\(AutomixModelStore.bytes(models.arrivedBytes)) of \(total)").monospacedDigit()
            case .offer, .update:
                Text("One download of \(total)")
            case .waitingForWifi:
                Text("Waiting for Wi-Fi") + Text(verbatim: " · \(total)")
            case .failed(let message):
                Text(message).foregroundStyle(.red)
            case .ready:
                EmptyView()
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch stage {
        case .offer, .update: action("Download") { download() }
        case .paused: action("Resume") { download() }
        case .failed: action("Try Again") { download() }
        case .waitingForWifi: action("Download Now") { download(anyNetwork: true) }
        case .downloading: action("Continue in Background") { dismiss() }
        case .ready: action("Done") { dismiss() }
        }
    }

    @ViewBuilder
    private var secondaryButton: some View {
        switch stage {
        case .ready:
            EmptyView()
        case .downloading:
            Button("Cancel") { models.cancel() }
        default:
            Button("Not Now") {
                onDecline()
                dismiss()
            }
            #if os(macOS)
            .keyboardShortcut(.cancelAction)
            #endif
        }
    }

    private func action(_ title: LocalizedStringKey, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title)
                #if os(iOS)
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity)
                #endif
        }
    }

    private func download(anyNetwork: Bool = false) {
        if wantsWordTiming { wordTiming = true }
        models.start(anyNetwork: anyNetwork)
    }
}

/// What Automix listens with, for anyone who declined or wants it gone.
struct AutomixModelsPage: View {
    private let download = ModelDownload(ids: AutomixModelStore.ModelID.allCases)

    var body: some View {
        Form {
            Section {
                ForEach(download.ids) { id in
                    let spec = download.store.spec(id)
                    LabeledContent {
                        Text(state(of: id)).monospacedDigit()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(spec.displayName)
                            Text(spec.detail)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } footer: {
                Text("Models run on this device. Without them, Automix times songs by tempo alone.")
            }
            Section { ModelDownloadRows(download: download) }
            Section { LabeledContent("License", value: "MIT") }
        }
        .formStyle(.grouped)
        .navigationTitle("Automix Models")
        .animation(.default, value: download.stage)
        .task { await download.store.refresh() }
    }

    private func state(of id: AutomixModelStore.ModelID) -> String {
        switch download.store.status(of: id) {
        case .installed: String(localized: "Installed")
        case .outdated: String(localized: "Update Available")
        case .downloading(let part): part.formatted(.percent.precision(.fractionLength(0)))
        case .verifying: String(localized: "Checking…")
        case .paused: String(localized: "Paused")
        case .blockedByWifi, .failed, .notInstalled: String(localized: "Not Installed")
        }
    }
}
