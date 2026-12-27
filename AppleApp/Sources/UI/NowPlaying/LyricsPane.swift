import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
import AVKit
import CoreImage
import CoreImage.CIFilterBuiltins
#if os(iOS)
import UIKit
import AVFAudio
import Photos
#else
import AppKit
#endif

struct LyricsPane: View {
    /// The words as sung. A translation is drawn under them, never instead.
    var lines: [LyricLineDto]
    var loading: Bool
    /// The transport clock. Only the ticker and the line being sung read it,
    /// so the list itself redraws once per line rather than once per frame.
    var clock: LyricsClock
    /// The sung line's type size; the Mac inspector column asks for less.
    var fontSize: CGFloat = 34
    var hasTrack: Bool
    var sourceLabel: String? = nil
    var alignmentInProgress: Bool = false
    /// The word timings were added by this app's on-device alignment, not
    /// supplied by the provider — the attribution says so.
    var alignedLocally: LyricsAudioAligner.Coverage? = nil
    var alignmentState: LyricsAlignmentState = .idle
    var onRetryAlignment: (() -> Void)? = nil
    /// Opens the per-track provider picker — shown with the no-lyrics state,
    /// where it is most needed and previously unreachable.
    var onChooseSource: (() -> Void)? = nil
    var onSeek: ((Double) -> Void)? = nil
    /// Absent where the caller has no track to translate, which is the case that
    /// matters: an empty lyric has nothing to translate and offering the control
    /// anyway is an invitation to a request that cannot succeed.
    var translator: LyricsTranslator?
    var trackId: String = ""
    /// The listener's timing correction, in milliseconds. See [LyricsOffsetBridge].
    var offsetMs: Int32 = 0
    var sourceVisible: Bool = true
    /// True while the header's share entry has picking armed. The pane shows
    /// the quote bar for an empty pick so there is somewhere to aim, and
    /// reports back so the header can stop being the way out.
    var sharePicking: Bool = false
    var onSharePicking: ((Bool) -> Void)? = nil
    var onChangeSource: (() -> Void)? = nil
    var onRevealControls: (() -> Void)? = nil
    var onFocusLyrics: (() -> Void)? = nil
    /// Whether lines are being picked for a share card: armed from the header,
    /// or merely because something is already picked. While it holds, a line
    /// tap toggles the pick instead of seeking.
    var picking: Bool { sharePicking || !selection.isEmpty }
    /// What the share card names. The pane draws lines; the card has to say
    /// whose song they are, and only the caller knows.
    var trackTitle: String = ""
    var trackArtist: String = ""
    var artworkData: Data? = nil
    var artworkUrl: String? = nil
    /// The local audio file to mux into a video export, when the track is on
    /// disk and permitted. Nil produces a silent video. Streamed, cached, and
    /// remote-library audio is never passed — the caller resolves this.
    var localAudioURL: URL? = nil
    /// Lyric lines picked for a share card, within [maxSharedCharacters].
    @State private var selection: Set<Int> = []
    @State private var shareImage: Image?
    @State private var shareImageData: Data?
    @State private var storyCardFormat = false
    @State private var showPhotoSaveAlert = false
    @State private var photoSaveMessage = ""
    @State private var showVideoExport = false
    @State private var videoExportLines: [TimedShareLine]? = nil
    @State private var videoAudioOffset: Double = 0
    /// True while the listener is scrolling the list themselves, which stands the
    /// auto-scroll down until they have been still for a moment.
    @State private var reading = false
    /// Where on the page a tap starts bringing the hidden controls back.
    @State private var revealLine: CGFloat = .infinity
    @State private var focus = LyricFocusState()
    @State private var cache = LyricsDocumentCache()
    @AppStorage("lyrics_blur") private var lyricsBlur = true
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    /// Bound the quote by characters so a short line does not use up the same
    /// budget as a long one. Count the original text that the card quotes.
    private let maxSharedCharacters = 250

    private var selectedCharacterCount: Int {
        selection.reduce(0) { $0 + shareText(at: $1).count }
    }

    private func shareText(at index: Int) -> String {
        lines.indices.contains(index) ? lines[index].text : ""
    }

    /// Where tapping a line should actually seek.
    ///
    /// The inverse of the lyric clock (`LyricsClock.lyricMs`), and it has to be the inverse: a line
    /// whose nominal time is `t` is shown when the adjusted clock reaches `t`,
    /// which is transport position `t + offset`. Seeking to `t` instead would put
    /// the listener a line behind every time they tapped one.
    private func seekTarget(for row: LyricRow) -> Double {
        let ms = max(0, row.timeMs + Swift.Int64(offsetMs))
        return Double(ms) / 1000.0
    }

    /// The focus the ticker last reported, or — for a document it has not seen
    /// yet — one read straight off the clock, so a new lyric opens on the right
    /// line instead of on the first one for a frame.
    private func currentFocus(_ document: PreparedLyrics) -> LyricFocusState {
        if focus.document == ObjectIdentifier(document) { return focus }
        return document.timeline.focus(
            at: clock.lyricMs(at: Date(), offsetMs: offsetMs),
            document: ObjectIdentifier(document)
        )
    }

    /// Down a phone the sung line is read from near the top, with the stack
    /// below it; everywhere else it sits in the middle of the column.
    private var phoneColumn: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    private var scrollAnchor: UnitPoint {
        phoneColumn ? UnitPoint(x: 0.5, y: 0.32) : .center
    }

    /// How a row sits in the stack, by its distance from the line being sung.
    private func look(for row: LyricRow, document: PreparedLyrics, focus: LyricFocusState, active: Bool) -> LyricRowLook {
        guard document.synced else { return LyricRowLook(alpha: 0.95, blur: 0, scale: 1) }
        guard row.timed else { return LyricRowLook(alpha: 0.9, blur: 0, scale: 1) }
        if active { return LyricRowLook(alpha: 1, blur: 0, scale: 1) }
        if reading { return LyricRowLook(alpha: LyricStyle.browsingAlpha, blur: 0, scale: LyricStyle.inactiveScale) }
        let falloff = phoneColumn ? LyricStyle.falloffAlphaPhone : LyricStyle.falloffAlpha
        let distance = abs(row.id - focus.lead)
        let blur = lyricsBlur
            ? LyricStyle.falloffBlur[min(distance, LyricStyle.falloffBlur.count - 1)]
            : 0
        return LyricRowLook(
            alpha: falloff[min(distance, falloff.count - 1)],
            blur: blur,
            scale: LyricStyle.inactiveScale
        )
    }

    private var tapMode: LyricTapMode {
        picking ? .pick : .seek
    }

    /// With the controls away, a tap at the foot of the page brings them back:
    /// an eighth of the screen, counted from above the home indicator, where a
    /// thumb lands. Higher up the lines still answer for themselves.
    private func reveals(_ point: CGPoint) -> Bool {
        !sourceVisible && !picking && point.y >= revealLine
    }

    @ViewBuilder
    private func rowView(_ row: LyricRow, document: PreparedLyrics, focus: LyricFocusState, sub: String?) -> some View {
        if row.isGap && !document.synced {
            Spacer().frame(height: 14)
        } else if row.isGap {
            LyricGapRow(
                row: row,
                open: focus.gap == row.id,
                look: look(for: row, document: document, focus: focus, active: focus.gap == row.id),
                offsetMs: offsetMs,
                clock: clock,
                onTap: { point in
                    if reveals(point) { onRevealControls?() }
                    else if !picking { onSeek?(seekTarget(for: row)) }
                }
            )
        } else {
            let active = focus.active.contains(row.id)
            let mode = tapMode
            LyricRowView(
                row: row,
                document: ObjectIdentifier(document),
                sub: sub,
                active: active,
                look: look(for: row, document: document, focus: focus, active: active),
                fontSize: fontSize,
                duet: document.duet,
                picked: selection.contains(row.id),
                picking: picking,
                tapMode: mode,
                offsetMs: offsetMs,
                clock: clock,
                onTap: { point in
                    if reveals(point) { onRevealControls?(); return }
                    switch mode {
                    case .pick: toggleShareSelection(row.id)
                    case .seek: onSeek?(seekTarget(for: row))
                    }
                }
            )
            .equatable()
            .contextMenu {
                Button(selection.contains(row.id) ? "Remove from Share" : "Add to Share") {
                    toggleShareSelection(row.id)
                }
            }
            // While picking, the line is its own toggle: a tap adds or removes
            // it rather than seeking, which is what the bar's hint promises
            // (upstream L14).
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(picking && selection.contains(row.id) ? [.isSelected] : [])
            .accessibilityHint(picking ? "Double-tap to add to the share card" : "")
            .accessibilityLabel([row.leadText, row.backingText, sub].compactMap(\.self).joined(separator: ", "))
            .accessibilityAction(named: Text("Seek to lyric")) {
                onSeek?(seekTarget(for: row))
            }
            .accessibilityAction(named: Text("Add or remove from share card")) {
                toggleShareSelection(row.id)
            }
            .accessibilityAction(named: Text("Show player controls")) {
                onRevealControls?()
            }
        }
    }

    var body: some View {
        Group {
            if !hasTrack {
                Text("Play a song to see lyrics here.")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.6))
            } else if loading {
                VStack(alignment: .leading, spacing: 10) {
                    LyricsSkeleton(fontSize: fontSize, reachesBottom: !sourceVisible)
                        .overlay(alignment: .bottom) { versionButtons }
                    if sourceVisible { statusRow(String(localized: "Looking for lyrics…"), action: nil) }
                }
                .transition(.opacity)
            } else if lines.isEmpty {
                VStack(spacing: 18) {
                    VStack(spacing: 12) {
                        Image(systemName: "quote.bubble")
                            .scaledFont(size: 40)
                            .foregroundStyle(.white.opacity(0.35))
                            .accessibilityHidden(true)
                        Text("No lyrics for this track")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    if let onChooseSource {
                        // Upstream's status row stays tappable when a track has
                        // no lyric: the sources that lost the race are still
                        // there, and "search again" can still answer.
                        Button { onChooseSource() } label: {
                            Text("Choose a Source…")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .frame(minHeight: 36)
                                .background(.white.opacity(0.14), in: .capsule)
                                .contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    if alignmentState != .idle, let message = alignmentState.message {
                        HStack(spacing: 10) {
                            Text(message)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.78))
                                .accessibilityLabel(message)
                            if alignmentState.canRetry, let onRetryAlignment {
                                Button("Retry", action: onRetryAlignment)
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .tint(.white)
                            }
                        }
                        .padding(.horizontal, 12)
                        .accessibilityElement(children: .contain)
                    }
                    ScrollViewReader { proxy in
                        let document = cache.document(for: lines)
                        let focus = currentFocus(document)
                        let subs = subLines
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(document.rows) { row in
                                    rowView(row, document: document, focus: focus, sub: subs?[row.id])
                                        .id(row.id)
                                }
                            }
                            .padding(.horizontal, 2 + LyricStyle.glowReach)
                            .padding(.vertical, 20)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .scrollIndicators(.never)
                        // The gaps between lines; a line takes its own taps.
                        .onTapGesture { if reveals($0) { onRevealControls?() } }
                        .coordinateSpace(.named(LyricStyle.page))
                        .onGeometryChange(for: CGFloat.self) { page in
                            let frame = page.frame(in: .global)
                            let screen = frame.maxY + page.safeAreaInsets.bottom
                            return frame.height - screen / 8
                        } action: { revealLine = $0 }
                        .animation(LyricStyle.settle, value: translator?.shown)
                        // The page is wider than the words by a glow's reach: cut
                        // at the words, a held note at the end of a line shone
                        // up to a hard edge.
                        .padding(.horizontal, -LyricStyle.glowReach)
                        .mask { LyricsEdgeFade().padding(.horizontal, -LyricStyle.glowReach) }
                        .background {
                            LyricsFocusTicker(document: document, clock: clock, offsetMs: offsetMs) { next in
                                if next != self.focus { self.focus = next }
                            }
                        }
                        // Following the *lead* line rather than the last one that
                        // has started: across a duet those differ, and scrolling
                        // to the answer would push the lead off the top while it
                        // was still the line being sung.
                        .onAppear {
                            proxy.scrollTo(focus.lead, anchor: scrollAnchor)
                        }
                        .onChange(of: trackId) { _, _ in
                            reading = false
                            proxy.scrollTo(focus.lead, anchor: scrollAnchor)
                        }
                        .onChange(of: focus.lead) { _, index in
                            // Not while the listener is reading. A list that
                            // snaps back to the playhead as soon as they let go
                            // is a list nobody can look anything up in.
                            guard !reading else { return }
                            withAnimation(LyricStyle.settle) {
                                proxy.scrollTo(index, anchor: scrollAnchor)
                            }
                        }
                        // The reader's own scroll stands the auto-scroll down
                        // until they have been still for a moment. This is a
                        // separate gesture rather than a `DragGesture` on the
                        // ScrollView so it does not compete with the scroll
                        // itself — simultaneous, and only asked whether a finger
                        // is down.
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 4)
                                .onChanged { value in
                                    reading = true
                                    // Advancing through the transcript (finger
                                    // moves up) gives the lyrics the whole view;
                                    // scrolling back reveals the deck again.
                                    if value.translation.height < -20, sourceVisible {
                                        onFocusLyrics?()
                                    } else if value.translation.height > 20, !sourceVisible {
                                        onRevealControls?()
                                    }
                                }
                                .onEnded { _ in
                                    withAnimation(.easeOut(duration: 1.6).delay(2.5)) {
                                        reading = false
                                    }
                                }
                        )
                    }
                    .overlay(alignment: .bottom) { versionButtons }
                    if !selection.isEmpty || sharePicking {
                        shareBar
                            .padding(.horizontal, 12)
                    }
                    if sourceVisible, let status = translator?.status ?? attribution {
                        statusRow(status, action: onChangeSource)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The strip beside the home indicator, which the page stops short of.
        .background {
            if !sourceVisible, !picking {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { onRevealControls?() }
                    .ignoresSafeArea(.container, edges: .bottom)
            }
        }
        // With no lines on the page there is nothing else a tap could mean.
        .contentShape(Rectangle())
        .gesture(TapGesture().onEnded { onRevealControls?() }, isEnabled: !sourceVisible && (loading || lines.isEmpty))
        // A share card belongs to the song and the lyric it quoted. A new track,
        // or a different lyric source for the same one, makes the old card
        // describe something else — and it would still be sitting in the share
        // preview under the new song's name. The armed pick ends with them:
        // an armed bar that follows you into the next song is a trap.
        .onChange(of: trackId) { _, _ in
            clearShareSelection()
            onSharePicking?(false)
        }
        .onChange(of: lyricsSignature) { _, _ in
            clearShareSelection()
            onSharePicking?(false)
        }
        // Leaving pick mode — from the header's close or the bar's Done —
        // empties the pick with it. Arriving never has to: a fresh pick starts
        // from the same empty state these clearings leave behind.
        .onChange(of: sharePicking) { _, picking in
            if !picking { clearShareSelection() }
        }
        .alert("Save Share Card", isPresented: $showPhotoSaveAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(photoSaveMessage)
        }
    }

    /// The chosen version's words by line, leaving out lines it did not change.
    private var subLines: [Int: String]? {
        guard let versions = translator?.translatedLines, versions.count == lines.count else { return nil }
        var out: [Int: String] = [:]
        for (index, version) in versions.enumerated() {
            let text = version.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text.caseInsensitiveCompare(lines[index].text) != .orderedSame { out[index] = text }
        }
        return out
    }

    /// Where the words came from, or what a translation is doing. Tapping it
    /// opens the source picker.
    private func statusRow(_ text: String, action: (() -> Void)?) -> some View {
        Button { action?() } label: {
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(0.72))
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.2), value: text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(action != nil)
        .accessibilityHint(action == nil ? "" : "Opens the lyrics sources")
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    /// Romanize at one corner, translate at the other, over the words so they
    /// cost the page no line. They come and go with the player's controls.
    @ViewBuilder
    private var versionButtons: some View {
        if let translator {
            let shown = sourceVisible && !picking
            LyricsVersionButtons(translator: translator, trackId: trackId, lines: loading ? [] : lines)
                .opacity(shown ? 1 : 0)
                .allowsHitTesting(shown)
                .accessibilityHidden(!shown)
                .animation(.easeOut(duration: 0.2), value: shown)
        }
    }

    /// What makes one lyric document different from another: the line objects
    /// themselves. A re-fetch brings new ones, so the share
    /// card is cleared exactly when the words it quoted may have changed — and
    /// comparing identities costs nothing per render, where hashing every
    /// line's text did.
    private var lyricsSignature: Int {
        var hasher = Hasher()
        hasher.combine(sourceLabel)
        for line in lines { hasher.combine(ObjectIdentifier(line)) }
        return hasher.finalize()
    }

    private func clearShareSelection() {
        guard !selection.isEmpty || shareImage != nil || storyCardFormat || showVideoExport else { return }
        selection.removeAll()
        shareImage = nil
        shareImageData = nil
        storyCardFormat = false
        showVideoExport = false
        videoExportLines = nil
    }

    /// The quote bar: what has been picked, and the way to share it.
    private var shareBar: some View {
        HStack(spacing: 10) {
            Text("\(selectedCharacterCount)/\(maxSharedCharacters) characters")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(0.8))
            Spacer(minLength: 0)
            if let shareImage {
                Menu {
                    Button("Standard card") { selectStoryCardFormat(false) }
                    Button("Story · 9:16") { selectStoryCardFormat(true) }
                } label: {
                    Label(storyCardFormat ? "9:16" : "Card", systemImage: "aspectratio")
                }
                .font(.caption.weight(.semibold))
                .accessibilityLabel("Share card format")
                .help(storyCardFormat ? "Story format, 9:16" : "Standard card format")
                #if os(iOS)
                Button(action: saveShareCardToPhotos) {
                    Image(systemName: "square.and.arrow.down")
                }
                .disabled(shareImageData == nil)
                .accessibilityLabel("Save to Photos")
                .help("Save to Photos")
                #endif
                ShareLink(
                    item: shareImage,
                    preview: SharePreview(
                        trackTitle.isEmpty ? "Lyrics" : "\(trackTitle) — lyrics",
                        image: shareImage
                    )
                ) {
                    Label("Share", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white)
            } else if selection.isEmpty {
                // An armed pick with nothing in it yet: say what to do rather
                // than spin a card that does not exist.
                Text("Pick lines to share")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
            } else {
                ProgressView().controlSize(.small).tint(.white)
            }
            if !selection.isEmpty {
                Button(action: presentVideoExport) {
                    Image(systemName: "video.badge.plus")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .accessibilityLabel("Export lyric video")
                .help("Export a timed lyric video")
            }
            Button("Done") {
                selection.removeAll()
                shareImage = nil
                shareImageData = nil
                storyCardFormat = false
                showVideoExport = false
                videoExportLines = nil
                onSharePicking?(false)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.white.opacity(0.10), in: Capsule())
        .task(id: shareCardKey) { renderShareCard() }
        .sheet(isPresented: $showVideoExport) {
            if let videoExportLines {
                LyricShareVideoExportView(
                    lines: videoExportLines,
                    trackTitle: trackTitle,
                    trackArtist: trackArtist,
                    artworkData: artworkData,
                    artworkUrl: artworkUrl,
                    audioFileURL: localAudioURL,
                    audioOffsetSeconds: videoAudioOffset,
                    onDismiss: { showVideoExport = false }
                )
            }
        }
    }

    /// What makes the card worth re-rendering: the pick, and whether the
    /// translation it would quote underneath has arrived or changed.
    private var shareCardKey: ShareCardKey {
        ShareCardKey(
            selection: selection,
            translated: translator?.translatedLines != nil,
            storyFormat: storyCardFormat
        )
    }

    private func selectStoryCardFormat(_ story: Bool) {
        guard storyCardFormat != story else { return }
        storyCardFormat = story
        shareImage = nil
        shareImageData = nil
    }

    /// Builds the timed lines for a video export from the current pick and
    /// presents the export sheet. The audio offset is the first picked line's
    /// adjusted start on the track timeline, so the muxed audio begins where
    /// the first lyric does; the line timings the builder produces are already
    /// relative to that offset.
    private func presentVideoExport() {
        guard !selection.isEmpty else { return }
        let sorted = selection.sorted()
        guard let firstIndex = sorted.first, lines.indices.contains(firstIndex) else { return }

        // The export begins at the first picked line's adjusted start. The
        // same offset the seek target uses: the listener's timing correction
        // applies to the video exactly as it does to tapping a line.
        let firstLine = lines[firstIndex]
        let offsetMs = max(0, firstLine.timeMs + Swift.Int64(self.offsetMs))
        let startOffset = Double(offsetMs) / 1000.0

        guard let timedLines = TimedShareLineBuilder.build(
            selectedIndices: sorted,
            lines: lines,
            originalLines: lines,
            translatedLines: translator?.translatedLines,
            startOffsetSeconds: startOffset
        ) else { return }

        videoExportLines = timedLines
        videoAudioOffset = startOffset
        showVideoExport = true
        Haptics.play(.select)
    }

    private struct ShareCardKey: Equatable {
        var selection: Set<Int>
        var translated: Bool
        var storyFormat: Bool
    }

    private func toggleShareSelection(_ index: Int) {
        if selection.contains(index) {
            selection.remove(index)
        } else if lines.indices.contains(index) {
            let nextTotal = selectedCharacterCount + shareText(at: index).count
            if selection.isEmpty || nextTotal <= maxSharedCharacters {
                selection.insert(index)
            }
        }
        Haptics.play(.select)
    }

    /// The picked lines as the card draws them. A jump over unchosen lines
    /// becomes the omission mark, so the picture says the verse was cut rather
    /// than letting two distant halves read as if they ran on (upstream
    /// LyricsShare.kt:249). The line quoted is the original and the translation
    /// travels as its sub-line, the way the pane draws them.
    private var pickedCardLines: [LyricShareCard.Line] {
        let subLines = translator?.translatedLines
        let subbed = subLines?.count == lines.count
        var out: [LyricShareCard.Line] = []
        var previous = -1
        for index in selection.sorted() {
            guard lines.indices.contains(index) else { continue }
            if previous >= 0, index > previous + 1 {
                out.append(LyricShareCard.Line(text: "", isGap: true))
            }
            let original = shareText(at: index)
            let sub = subbed ? subLines?[index].text : nil
            out.append(LyricShareCard.Line(
                text: original,
                subText: sub.flatMap {
                    let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty || $0 == original ? nil : $0
                }
            ))
            previous = index
        }
        return out
    }

    /// Draws the card once per selection. `ImageRenderer` is main-actor work, so
    /// this is an `.task`, and the result is kept until the selection changes.
    private func renderShareCard() {
        guard !selection.isEmpty else {
            shareImage = nil
            shareImageData = nil
            return
        }
        let tint = ArtworkPalette.pageTint(
            from: artworkData,
            seed: trackTitle.hashValue,
            dark: true
        )
        let card = LyricShareCard(
            lines: pickedCardLines,
            title: trackTitle,
            artist: trackArtist,
            tint: tint,
            artwork: artworkData,
            artworkUrl: artworkUrl,
            storyFormat: storyCardFormat
        )
        let renderer = ImageRenderer(content: card)
        renderer.scale = 2
        #if os(iOS)
        if let image = renderer.uiImage {
            shareImage = Image(uiImage: image)
            shareImageData = image.pngData()
        } else {
            shareImage = nil
            shareImageData = nil
        }
        #else
        if let image = renderer.nsImage {
            shareImage = Image(nsImage: image)
            shareImageData = image.tiffRepresentation.flatMap {
                NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:])
            }
        } else {
            shareImage = nil
            shareImageData = nil
        }
        #endif
    }

    #if os(iOS)
    @MainActor
    private func saveShareCardToPhotos() {
        guard let shareImageData else { return }
        Task { @MainActor in
            let authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard authorization == .authorized else {
                photoSaveMessage = String(localized: "Allow BitChord to add photos in Settings to save this card.")
                showPhotoSaveAlert = true
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: shareImageData, options: nil)
                }
                photoSaveMessage = String(localized: "Saved to Photos.")
            } catch {
                photoSaveMessage = String(localized: "The share card could not be saved to Photos.")
            }
            showPhotoSaveAlert = true
        }
    }
    #endif

    private var attribution: String? {
        guard let sourceLabel, !sourceLabel.isEmpty else { return nil }
        if alignmentInProgress { return String(localized: "Lyrics by \(sourceLabel) · aligning locally…") }
        if alignmentState == .complete { return String(localized: "Lyrics by \(sourceLabel) · fully synced locally by BitChord") }
        if alignmentState == .partial { return String(localized: "Lyrics by \(sourceLabel) · partially synced locally by BitChord") }
        // Claim only what the audio actually timed. "Synced by BitChord" used
        // to appear when a single line matched; a part-timed lyric now says
        // how much, and a pass that matched nothing claims nothing.
        if let coverage = alignedLocally, coverage.timed > 0 {
            if coverage.fraction >= 0.8 { return String(localized: "Lyrics by \(sourceLabel) · Synced by BitChord") }
            return String(localized: "Lyrics by \(sourceLabel) · BitChord synced \(coverage.timed) of \(coverage.total) lines")
        }
        let document = cache.document(for: lines)
        guard document.synced else { return String(localized: "Lyrics by \(sourceLabel) · unsynced") }
        return document.fullyTimed
            ? String(localized: "Lyrics by \(sourceLabel)")
            : String(localized: "Lyrics by \(sourceLabel) · partially synced")
    }
}

func lyricTextIsRightToLeft(_ text: String) -> Bool {
    for scalar in text.unicodeScalars {
        let value = scalar.value
        guard CharacterSet.letters.contains(scalar) else { continue }
        return (0x0590...0x08FF).contains(value) ||
            (0xFB1D...0xFDFF).contains(value) ||
            (0xFE70...0xFEFF).contains(value) ||
            (0x1EE00...0x1EEFF).contains(value)
    }
    return false
}

/// Upstream's lyrics-sources sheet lives in [LyricsLanguageSheet.swift] as
/// [LyricsSourcesSheet] (the fuller superset: try-order, PaxSeniX key,
/// word-sync preference, reset). The player's More menu presents that same
/// sheet rather than a local copy, so the two can never drift.
