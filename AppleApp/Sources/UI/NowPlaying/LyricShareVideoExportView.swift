import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
import Photos
#else
import AppKit
#endif

/// The sheet that configures, runs, and shares a timed lyric video export.
///
/// Presented from the lyrics pane's share bar when the listener picks timed
/// lines and asks for a video rather than a static card. The sheet owns the
/// export task and the cancellation handle; closing it mid-export cancels.
///
/// Accessibility: the progress bar announces its value, the cancel button is
/// always reachable, and the result state is announced when the export
/// finishes. The layout respects the environment's layout direction — in a
/// right-to-left locale the labels and buttons mirror.
struct LyricShareVideoExportView: View {
    /// The timed lines to export, from [TimedShareLineBuilder].
    let lines: [TimedShareLine]
    let trackTitle: String
    let trackArtist: String
    let artworkData: Data?
    let artworkUrl: String?
    /// The local audio file to mux, when the track is on disk and permitted.
    /// Nil produces a silent video.
    let audioFileURL: URL?
    let audioOffsetSeconds: Double
    /// Called when the sheet should close.
    var onDismiss: () -> Void

    @State private var phase: ExportPhase = .configuring
    @State private var progress: LyricShareVideoExportProgress?
    @State private var resultURL: URL?
    @State private var errorMessage: String?
    @State private var cancellationHandle: LyricShareVideoExporter.CancellationHandle?
    @State private var exportTask: Task<Void, Never>?
    @State private var storyFormat = false
    @State private var showPhotoSaveAlert = false
    @State private var photoSaveMessage = ""
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The stages the sheet moves through.
    enum ExportPhase {
        case configuring
        case exporting
        case finished
        case failed
    }

    /// The output size for the chosen format. Square for a standard post,
    /// 9:16 for a story.
    private var outputSize: CGSize {
        storyFormat ? CGSize(width: 1080, height: 1920) : CGSize(width: 1080, height: 1080)
    }

    /// The total duration of the video, in seconds.
    private var totalDuration: Double {
        lines.last?.endSeconds ?? 0
    }

    /// A human-readable duration for the configuration screen.
    private var durationLabel: String {
        let total = Int(totalDuration.rounded())
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    /// Whether the export includes audio.
    private var hasAudio: Bool { audioFileURL != nil }

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .configuring:
                    configurationContent
                case .exporting:
                    exportingContent
                case .finished:
                    finishedContent
                case .failed:
                    failedContent
                }
            }
            .navigationTitle("Lyric Video")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if phase == .configuring || phase == .finished || phase == .failed {
                        Button("Done") { onDismiss() }
                    }
                }
            }
        }
        .interactiveDismissDisabled(phase == .exporting)
        .onDisappear {
            // Closing the sheet mid-export cancels it.
            if phase == .exporting {
                cancellationHandle?.cancel()
                exportTask?.cancel()
            }
        }
        .alert("Save Video", isPresented: $showPhotoSaveAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(photoSaveMessage)
        }
    }

    // MARK: Configuration

    private var configurationContent: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 0)

            // A static preview of the first line's frame.
            if let firstLine = lines.first(where: { !$0.isGap }) {
                LyricShareVideoCard(
                    lines: lines,
                    activeLineIndex: lines.firstIndex(where: { $0.text == firstLine.text && !$0.isGap }),
                    timeSeconds: firstLine.startSeconds + 0.5,
                    title: trackTitle,
                    artist: trackArtist,
                    tint: ArtworkPalette.pageTint(from: artworkData, seed: trackTitle.hashValue, dark: true),
                    artwork: artworkData,
                    artworkUrl: artworkUrl,
                    size: CGSize(width: 270, height: storyFormat ? 480 : 270)
                )
                .clipShape(.rect(cornerRadius: 12, style: .continuous))
                .shadow(radius: 8)
                .accessibilityHidden(true)
            }

            VStack(spacing: 12) {
                Text(trackTitle)
                    .font(.headline)
                    .lineLimit(1)
                Text(trackArtist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)

            // Format picker.
            Picker("Format", selection: $storyFormat) {
                Text("Square · 1:1").tag(false)
                Text("Story · 9:16").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Video format")

            // Summary.
            VStack(spacing: 6) {
                Label("\(lines.filter { !$0.isGap }.count) lines · \(durationLabel)", systemImage: "text.quote")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Label(
                    hasAudio ? "Includes audio from your library" : "Silent video — no local audio available",
                    systemImage: hasAudio ? "speaker.wave.2" : "speaker.slash"
                )
                .font(.subheadline)
                .foregroundStyle(hasAudio ? Color.secondary : Color.orange)
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 0)

            Button {
                startExport()
            } label: {
                Label("Export Video", systemImage: "video.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityHint("Renders the timed lyrics as a video and prepares it for sharing")
        }
        .padding(24)
    }

    // MARK: Exporting

    private var exportingContent: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 0)

            ProgressView(value: progress?.fractionComplete ?? 0)
                .progressViewStyle(.linear)
                .frame(maxWidth: 280)
                .accessibilityLabel("Exporting video")
                .accessibilityValue(progressValueText)

            VStack(spacing: 6) {
                Text("Rendering lyric video…")
                    .font(.headline)
                if let progress {
                    Text("\(Int(progress.fractionComplete * 100))% · \(timestamp(progress.currentTimeSeconds)) of \(timestamp(progress.totalTimeSeconds))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 0)

            Button(role: .cancel) {
                cancellationHandle?.cancel()
                exportTask?.cancel()
            } label: {
                Label("Cancel Export", systemImage: "xmark.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .accessibilityHint("Stops the export and discards the partial video")
        }
        .padding(24)
    }

    /// The progress value as VoiceOver reads it.
    private var progressValueText: String {
        guard let progress else { return String(localized: "Starting") }
        let percent = Int(progress.fractionComplete * 100)
        return String(localized: "\(percent) percent, \(timestamp(progress.currentTimeSeconds)) of \(timestamp(progress.totalTimeSeconds))")
    }

    // MARK: Finished

    private var finishedContent: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 0)

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56))
                .foregroundStyle(.green)
                .accessibilityHidden(true)

            Text("Video Ready")
                .font(.title2.weight(.semibold))

            Text("\(lines.filter { !$0.isGap }.count) lines · \(durationLabel)\(hasAudio ? " · " + String(localized: "with audio") : "")")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Spacer(minLength: 0)

            VStack(spacing: 12) {
                if let resultURL {
                    ShareLink(
                        item: resultURL,
                        preview: SharePreview(
                            trackTitle.isEmpty ? "Lyrics" : "\(trackTitle) — lyric video",
                            image: Image(systemName: "video.fill")
                        )
                    ) {
                        Label("Share Video", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    #if os(iOS)
                    Button {
                        saveVideoToPhotos(url: resultURL)
                    } label: {
                        Label("Save to Photos", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    #endif
                }

                Button("Export Another") {
                    phase = .configuring
                    resultURL = nil
                    progress = nil
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Video ready to share")
    }

    // MARK: Failed

    private var failedContent: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 0)

            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 56))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text("Export Failed")
                .font(.title2.weight(.semibold))

            if let errorMessage {
                Text(errorMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Spacer(minLength: 0)

            VStack(spacing: 12) {
                Button {
                    phase = .configuring
                    errorMessage = nil
                } label: {
                    Label("Try Again", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button("Done") { onDismiss() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(errorMessage.map { "Export failed: \($0)" } ?? "Export failed")
    }

    // MARK: Export lifecycle

    private func startExport() {
        phase = .exporting
        progress = nil
        errorMessage = nil

        let handle = LyricShareVideoExporter.CancellationHandle()
        cancellationHandle = handle

        let configuration = LyricShareVideoConfiguration(
            lines: lines,
            title: trackTitle,
            artist: trackArtist,
            tint: ArtworkPalette.pageTint(from: artworkData, seed: trackTitle.hashValue, dark: true),
            artwork: artworkData,
            artworkUrl: artworkUrl,
            audioFileURL: audioFileURL,
            audioOffsetSeconds: audioOffsetSeconds,
            size: outputSize,
            frameRate: 30
        )

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchord-lyric-video-\(UUID().uuidString).mp4")

        exportTask = Task { @MainActor in
            let result = await LyricShareVideoExporter.export(
                configuration: configuration,
                to: outputURL,
                handle: handle,
                onProgress: { newProgress in
                    guard !Task.isCancelled else { return }
                    self.progress = newProgress
                }
            )

            guard !Task.isCancelled else { return }

            switch result {
            case .success(let url):
                resultURL = url
                phase = .finished
            case .cancelled:
                onDismiss()
            case .failed(let error):
                errorMessage = error.localizedDescription
                phase = .failed
            }
            cancellationHandle = nil
            exportTask = nil
        }
    }

    private func timestamp(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    #if os(iOS)
    @MainActor
    private func saveVideoToPhotos(url: URL) {
        Task { @MainActor in
            let authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard authorization == .authorized else {
                photoSaveMessage = String(localized: "Allow BitChord to add photos in Settings to save this video.")
                showPhotoSaveAlert = true
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
                }
                photoSaveMessage = String(localized: "Saved to Photos.")
            } catch {
                photoSaveMessage = String(localized: "The video could not be saved to Photos.")
            }
            showPhotoSaveAlert = true
        }
    }
    #endif
}
