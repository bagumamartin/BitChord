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

/// One model in Settings: what it does, its state under it, and the one action
/// that state calls for at the end of the row.
struct AutomixModelRow: View {
    let id: AutomixModelStore.ModelID
    let store: AutomixModelStore

    var body: some View {
        let spec = store.spec(id)
        let status = store.status(of: id)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(spec.displayName)
                Text(spec.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                stateLine(spec: spec, status: status)
                    .font(.footnote.monospacedDigit())
                    .fixedSize(horizontal: false, vertical: true)
                if case .downloading(let progress) = status {
                    ProgressView(value: progress).padding(.top, 4)
                }
            }
            Spacer(minLength: 8)
            control(status)
        }
    }

    @ViewBuilder
    private func stateLine(spec: AutomixModelStore.ModelSpec, status: AutomixModelStore.Status) -> some View {
        switch status {
        case .installed:
            Text("Installed · \(spec.sizeText)").foregroundStyle(.secondary)
        case .notInstalled:
            Text(spec.sizeText).foregroundStyle(.secondary)
        case .paused(let bytes):
            Text("Paused at \(AutomixModelStore.bytes(bytes)) of \(spec.sizeText)").foregroundStyle(.secondary)
        case .downloading(let progress):
            Text("\(AutomixModelStore.bytes(Int64(Double(spec.byteCount) * progress))) of \(spec.sizeText)")
                .foregroundStyle(.secondary)
        case .verifying:
            Text("Checking…").foregroundStyle(.secondary)
        case .outdated:
            Text("Update available · \(spec.sizeText)").foregroundStyle(.secondary)
        case .blockedByWifi:
            Text("Waiting for Wi-Fi").foregroundStyle(.secondary)
        case .failed(let message):
            Text(message).foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func control(_ status: AutomixModelStore.Status) -> some View {
        switch status {
        case .notInstalled:
            button("Download") { store.start(id, allowMetered: AutomixModelsPolicy.allowMetered) }
        case .failed:
            button("Try Again") { store.start(id, allowMetered: AutomixModelsPolicy.allowMetered) }
        case .blockedByWifi:
            button("Download Now") { store.start(id, allowMetered: true) }
        case .downloading:
            button("Cancel") { store.cancel(id) }
        case .verifying:
            ProgressView().controlSize(.small)
        case .paused:
            button("Resume") { store.start(id, allowMetered: AutomixModelsPolicy.allowMetered) }
            more { Button("Discard Download", role: .destructive) { store.remove(id) } }
        case .outdated:
            button("Update") { store.start(id, allowMetered: AutomixModelsPolicy.allowMetered) }
            more { Button("Remove", role: .destructive) { store.remove(id) } }
        case .installed:
            more {
                Button("Check for Damage") { Task { await store.verify(id) } }
                Button("Remove", role: .destructive) { store.remove(id) }
            }
        }
    }

    private func button(_ title: LocalizedStringKey, perform: @escaping () -> Void) -> some View {
        Button(title, action: perform)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
    }

    private func more<Items: View>(@ViewBuilder items: () -> Items) -> some View {
        Menu(content: items) {
            Image(systemName: "ellipsis.circle")
                #if os(iOS)
                .imageScale(.large)
                .frame(width: 44, height: 44)
                #endif
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.borderless)
        .fixedSize()
        .accessibilityLabel("More")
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

    private enum Stage: Equatable { case offer, downloading, paused, waitingForWifi, failed(String), ready }

    /// The models are one download to the listener: where it stands is where
    /// the one furthest from done stands.
    private var stage: Stage {
        let all = ids.map(store.status(of:))
        if all.allSatisfy(\.isInstalled) { return .ready }
        if all.contains(where: \.isBusy) { return .downloading }
        for case .failed(let message) in all { return .failed(message) }
        if all.contains(.blockedByWifi) { return .waitingForWifi }
        if all.contains(where: { if case .paused = $0 { true } else { false } }) { return .paused }
        return .offer
    }

    private var totalBytes: Int64 { ids.reduce(0) { $0 + store.spec($1).byteCount } }

    private var arrivedBytes: Int64 {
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

    @ViewBuilder
    private var progress: some View {
        let total = AutomixModelStore.bytes(totalBytes)
        VStack(spacing: 8) {
            if stage == .downloading || stage == .paused {
                ProgressView(value: Double(arrivedBytes), total: Double(max(totalBytes, 1)))
            }
            switch stage {
            case .downloading, .paused:
                Text("\(AutomixModelStore.bytes(arrivedBytes)) of \(total)").monospacedDigit()
            case .offer:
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
        case .offer: action("Download") { download() }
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
            Button("Cancel") { for id in ids { store.cancel(id) } }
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
        for id in ids {
            let status = store.status(of: id)
            if !status.isInstalled && !status.isBusy {
                store.start(id, allowMetered: anyNetwork || AutomixModelsPolicy.allowMetered)
            }
        }
    }
}

/// The same rows in Settings, for anyone who declined or wants to change the set.
struct AutomixModelsPage: View {
    private let store = AutomixModelStore.shared

    var body: some View {
        Form {
            Section {
                ForEach(AutomixModelStore.ModelID.allCases) { id in
                    AutomixModelRow(id: id, store: store)
                }
            } footer: {
                Text("Models run on this device. Without them, Automix times songs by tempo alone.")
            }
            Section {
                if store.totalBytesOnDisk > 0 {
                    LabeledContent("Storage Used", value: AutomixModelStore.bytes(store.totalBytesOnDisk))
                }
                LabeledContent("License", value: "MIT")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Automix Models")
        .task { await store.refresh() }
    }
}
