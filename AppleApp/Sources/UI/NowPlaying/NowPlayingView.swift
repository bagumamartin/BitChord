#if os(macOS)
import IOKit.pwr_mgt
#endif
import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
import AVKit
import CoreImage
import CoreImage.CIFilterBuiltins
#if os(iOS)
import UIKit
import AVFAudio
#else
import AppKit
import IOKit
#endif

/// Full Now Playing (UI spec §3.3). On macOS this *is* the window: traffic
/// lights stay, back / volume / AirPlay live in the real toolbar, and the
/// wash shows through a hidden title. On iPhone it is a swipe-to-dismiss
/// sheet that zooms from the mini player; on iPad a full-screen cover with
/// Music's grabber-plus-swipe dismissal (a sheet can no longer be trusted
/// full-screen — `.page` sizing presented as a floating card on iPadOS 27).
struct NowPlayingView: View {
    @Environment(PlaybackController.self) var controller
    @Environment(AppModel.self) var appModel
    @Environment(PartyStore.self) var party
    @Environment(\.dismiss) var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @Environment(AuthController.self) var auth
    @Environment(ToastCenter.self) var toast
    // Upstream restores the last expanded-player surface and starts on MAIN
    // for a fresh install. Persisting this here also keeps rotation/reopening
    // from unexpectedly dropping a listener into lyrics.
    @State var pane: PlayerPane = PlayerPane.restored
    /// The page the main pane scrolls, and what its cards show.
    @State var pagePosition = ScrollPosition(edge: .top)
    @State var pageScroll = PlayerScroll()
    let feed = PlayerFeedModel.shared
    /// Lyrics or the queue open beside the scrolled page, where there is room.
    @State var side: PlayerPane?
    /// How far up the wide player's pill has its middle.
    @State var pillRise: CGFloat = 46
    #if os(macOS)
    /// A drag that began on the player itself, not on a list beside it.
    @State var pulls: Bool?
    /// No traffic lights to leave room for.
    @State var macFullScreen = false
    #endif
    @State var lyricsControlsOpen = true
    @State var queueControlsOpen = true
    @State var lyricsControlActivity = 0
    @State var lyricsScrubbing = false
    @State var volumeDragging = false
    @State var showOutputDevice = false
    #if os(iOS)
    /// The detent the output sheet rests at, held here so a push inside the
    /// sheet (the audio pipeline) can expand it to .large and the sheet can
    /// fall back to .medium each time it opens.
    @State var outputSheetDetent: PresentationDetent = .medium
    #endif
    /// Listen Together presents from the player itself: the root-hosted sheet
    /// cannot rise over Now Playing on iPhone, so the root's flag only
    /// surfaced after minimizing the player.
    @State var showListenTogether = false
    /// The same switch as Settings ▸ Playback ▸ Show Music Videos, flipped
    /// from the pill while the track plays.
    @AppStorage("show_music_videos") var showMusicVideos = false
    #if os(macOS)
    @AppStorage("player_shows_artist") var showsArtistPhoto = false
    #endif
    /// The one sung line under the title. Off leaves the player to the
    /// artwork, credits and controls; the lyrics pane is untouched.
    @AppStorage("player_lyric_line") private var playerLyricLineEnabled = true
    /// Upstream `AppSettings.hideLyricsPreview`: hides the lyric preview
    /// strip on the main player entirely. The settings switch counts synced
    /// lyrics being off as hidden too, so the slot collapses in either case.
    @AppStorage("hide_lyrics_preview") private var hideLyricsPreview = false
    @AppStorage("hide_status_bar_in_player") private var hideStatusBarInPlayer = false
    /// Upstream `AppSettings.keepScreenOn`: holds off the display's idle
    /// timeout while the Now Playing surface is open.
    @AppStorage("keep_screen_on") private var keepScreenOn = false
    /// Upstream `AppSettings.showTotalDuration`: the trailing timestamp shows
    /// the track's total duration rather than the remaining time.
    @AppStorage("show_total_duration") var showTotalDuration = false
    /// Blur radius for the fullscreen Canvas backdrop behind the lyrics pane.
    @AppStorage("canvas_backdrop_blur") var canvasBackdropBlur: Double = 30
    /// Whether the animated Canvas backdrop is shown behind the lyrics pane.
    @AppStorage("canvas_backdrop_enabled") var canvasBackdropEnabled = true
    @State var showPipeline = false
    @State var showLyricsOffset = false
    @State var showLyricsSources = false
    @State var showSing = false
    @State var showSpeedPitch = false
    @State var showMorePopover = false
    /// The Automix mix view, opened from the "Mixing" label under the scrubber
    /// or "Automix overview" in the more menu; mounted by the overlay line in
    /// `body` below.
    @State var mixViewOpen = false
    /// A visual mix is drawn over the sleeve and the video card.
    @State var pictureMixing = false
    /// The music video has a frame up, so the stage has its shape.
    @State var pictureUp = false
    /// The video's card, which outlasts the video by its way back to the cover.
    @State var cardMounted = false
    /// Lyric share-picking, driven from the lyrics header: upstream's header
    /// three-dot becomes the way in (and the way out) of picking lines for a
    /// share card while the lyrics pane is up.
    @State var sharePicking = false
    /// Whether the title is crawling, so the artist line waits a beat behind it.
    @State var titleCrawls = false
    /// The offset, held here so a change re-renders the lyrics without the sheet
    /// being open. The notification is the signal; this is the value it carries.
    @State var lyricsOffsetMs: Int32 = LyricsOffsetBridge.offsetMs()
    /// System Reduce Motion, honoured alongside the in-app Reduce Animation
    /// preference for every transition in the player.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Whether the sung-line strip under the credits is shown. Upstream folds
    /// `hideLyricsPreview` and `syncedLyrics` into one hidden state; the
    /// existing `player_lyric_line` switch stays as the listener-facing toggle
    /// and this property is the single read every layout uses.
    var showsLyricLine: Bool {
        playerLyricLineEnabled && !hideLyricsPreview
    }

    /// The in-app Reduce Animation preference, read through the shared
    /// settings so the player and Settings never disagree.
    var reduceAnimationOn: Bool {
        PlatformSettings.shared.getBoolean(key: "reduce_animation", default: false)
    }

    /// Whether motion should be suppressed: either the system's Reduce Motion
    /// or the app's own Reduce Animation switch.
    var motionReduced: Bool { reduceMotion || reduceAnimationOn }

    var body: some View {
        // The platform split has to close *inside* a `Group`: a `#if` in a view
        // builder is two statements, and the `.sheet` after it has nothing to
        // attach to. Both branches present the same readout.
        Group {
            #if os(macOS)
            macOSBody
            #else
            iOSBody
            #endif
        }
        // The player itself is one surface for as long as it is open: the
        // switch, the network policy and the clock hooks keep working with
        // the sleeve showing and no thumbnail mounted. The card and the
        // theater do not register separately; the pill and mini-player
        // thumbnails keep their own registration, they are surfaces of
        // their own while the player is closed.
        .modifier(VideoSurfaceRegistration(isPlayer: true))
        #if os(iOS)
        .statusBarHidden(hideStatusBarInPlayer)
        #endif
        .modifier(KeepAwakeModifier(enabled: keepScreenOn))
        .overlay { MixViewOverlay(isPresented: $mixViewOpen).playerChrome() }
        .sheet(isPresented: $showPipeline) {
            NavigationStack {
                AudioPipelineSheet()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            if #available(iOS 26.0, macOS 26.0, *) {
                                Button(role: .close) { showPipeline = false }
                            } else {
                                Button("Close", systemImage: "xmark") { showPipeline = false }
                            }
                        }
                    }
            }
            .toastHost()
        }
        .sheet(isPresented: $showOutputDevice) {
            // The platform split closes inside a Group so the modifiers below
            // have a single view to attach to.
            Group {
                #if os(iOS)
                OutputDeviceSheet(selectedDetent: $outputSheetDetent)
                #else
                OutputDeviceSheet()
                #endif
            }
            .environment(controller)
            .toastHost()
            #if os(iOS)
            .presentationDetents([.medium, .large], selection: $outputSheetDetent)
            .presentationDragIndicator(.visible)
            #endif
        }
        #if os(iOS)
        .onChange(of: showOutputDevice) { _, shown in
            if shown { outputSheetDetent = .medium }
        }
        #endif
        // Listen Together, presented over the player itself — the same
        // NavigationStack-wrapped presentation RootView mounts, raised here so
        // it works while Now Playing covers the root on iPhone.
        #if os(iOS)
        .sheet(isPresented: Bindable(appModel).playerQueueSheet) {
            PlayerQueueSheet()
                .songInfoSheetHost()
                .playlistPickerHost()
                .toastHost()
        }
        #endif
        .sheet(isPresented: $showListenTogether) {
            NavigationStack { ListenTogetherView() }.toastHost()
        }
        .sheet(isPresented: $showLyricsOffset) {
            LyricsOffsetSheet()
                .environment(controller)
                .toastHost()
        }
        .sheet(isPresented: $showLyricsSources) {
            // Upstream's status row opens the per-track provider picker
            // (NowPlayingScreen.kt:1970): the picker is about THIS track's
            // lyric, and the sources settings stay in Settings.
            LyricsProviderSheet().toastHost()
        }
        .sheet(isPresented: $showSpeedPitch) {
            SpeedPitchSheet()
                .environment(controller)
                .toastHost()
        }
        // The offset is adjusted *against the track playing*, so the effect has to
        // be visible while the sheet is still open — a control that only took
        // hold on the next track could not be aimed at anything.
        .onReceive(NotificationCenter.default.publisher(for: .lyricsOffsetChanged)) { _ in
            lyricsOffsetMs = LyricsOffsetBridge.offsetMs()
        }
        .onChange(of: appModel.queueRevealRequested) { _, requested in
            if requested {
                if motionReduced { pane = .queue }
                else { withAnimation(.easeInOut(duration: 0.2)) { pane = .queue } }
                appModel.queueRevealRequested = false
            }
        }
        .onChange(of: appModel.lyricsRevealRequested) { _, requested in
            if requested {
                if motionReduced { pane = .lyrics }
                else { withAnimation(.easeInOut(duration: 0.2)) { pane = .lyrics } }
                appModel.lyricsRevealRequested = false
            }
        }
        .onChange(of: appModel.lyricsKeyPresses) { _, _ in
            guard appModel.nowPlayingPresented else { return }
            if pane == .main, pageScroll.folded { openBeside(.lyrics); return }
            withAnimation(motionReduced ? nil : .easeInOut(duration: 0.2)) { pane = pane == .lyrics ? .main : .lyrics }
        }
        .onChange(of: pane) { _, value in
            PlatformSettings.shared.putString(key: "last_player_screen", value: value.persistedValue)
            if value == .lyrics {
                lyricsControlsOpen = true
                lyricsControlActivity += 1
            } else if value == .queue {
                // Every fresh queue visit starts with the lower deck present.
                queueControlsOpen = true
            }
        }
        .onChange(of: controller.queueSelection.active) { _, active in
            // Selection owns the screen. On exit the deck stays down until a
            // reverse scroll reveals it, matching upstream's queue behavior.
            if active, collapsesQueuePlaybackDeck {
                queueControlsOpen = false
            }
        }
        .task(id: lyricsControlActivity) {
            while pane == .lyrics, lyricsControlsOpen {
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    return
                }
                guard !Task.isCancelled, pane == .lyrics, lyricsControlsOpen else { return }
                if lyricsScrubbing { continue }
                if motionReduced { lyricsControlsOpen = false }
                else { withAnimation(.easeInOut(duration: 0.22)) { lyricsControlsOpen = false } }
                return
            }
        }
    }

    /// Upstream uses a cropped, pre-blurred cover behind lyrics and queue, and
    /// throughout landscape / tablet playback. The phone's main player keeps
    /// its seam-aware artwork mesh behind the edge-to-edge sleeve.
    func usesBlurredArtworkBackdrop(width: CGFloat, height: CGFloat) -> Bool {
        pane != .main || PlayerLayout.takesLandscapeShape(width: width, height: height) ||
            width >= PlayerLayout.tabletMinWidth || videoShowing
    }

    var videoRequested: Bool { showMusicVideos || VideoPlayback.shared.hasShelfRequest }

    /// The picture owns the artwork's place — from the tap, while it loads,
    /// and while it shows. The phone's backdrop is then the blurred sleeve, as
    /// on Mac and iPad: the cover continued under the hero fought the video
    /// for contrast. It changes with the cover's shape, when the first frame is
    /// up, so a search that finds nothing changes nothing.
    var videoShowing: Bool {
        VideoPlayback.shared.presents && pictureUp
    }

    /// A regular-width window: an iPad, or a Max phone on its side. The player
    /// lays out for the room it has, not for the device's name.
    var isIPad: Bool {
        #if os(iOS)
        sizeClass == .regular
        #else
        false
        #endif
    }

    var keepsLyricsPlaybackDeckVisible: Bool {
        #if os(iOS)
        isIPad
        #else
        true
        #endif
    }

    /// Only a compact-width iOS queue collapses its lower deck. The Mac and
    /// two-column iPad arrangements keep the transport beside the queue.
    var collapsesQueuePlaybackDeck: Bool {
        #if os(iOS)
        return !isIPad
        #else
        return false
        #endif
    }

    var queuePlaybackDeckVisible: Bool {
        // A mix in progress keeps the deck up on the queue pane too: the
        // listener is watching the blend and must not lose the transport to
        // the queue's own collapse. portraitPlayer reads this same var.
        controller.smartMixInProgress || QueuePlaybackDeckPolicy.isVisible(
            queueOpen: pane == .queue,
            controlsOpen: queueControlsOpen,
            selectionActive: controller.queueSelection.active,
            collapsible: collapsesQueuePlaybackDeck
        )
    }

    var showsPlaybackStatusLine: Bool { true }

    // iOS only — macOS has its own window-toolbar back button, in
    // `macPlayerToolbar`.
    #if os(iOS)
    @ToolbarContentBuilder
    private var playerToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            if #available(iOS 26.0, *) {
                Button(role: .close) { dismiss() }
            } else {
                Button("Close", systemImage: "xmark") { dismiss() }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                OutputPickerButton()
                AirPlayRouteButton()
                    .frame(width: 22, height: 22)
                    .help("AirPlay")
            }
        }
    }
    #endif

    /// Upstream `AppSettings.fullBleedArtwork`: the portrait sleeve runs as a
    /// full-bleed banner rather than a card.
    var fullBleedOn: Bool {
        PlatformSettings.shared.getBoolean(key: "full_bleed_artwork", default: true)
    }

    /// Upstream `AppSettings.hideSongStatus`: hides the playback-origin
    /// caption / nerd line under the credits.
    private var hideSongStatus: Bool {
        PlatformSettings.shared.getBoolean(key: "hide_song_status", default: false)
    }

    /// Upstream `AppSettings.legacyMeshGradient`: the backdrop renders a single
    /// static wash instead of animated blobs.
    private var legacyMesh: Bool {
        PlatformSettings.shared.getBoolean(key: "legacy_mesh_gradient", default: false)
    }

    var qualityBadge: PlaybackQualityBadge? {
        guard !hideSongStatus, let entry = controller.current else { return nil }
        let stats = controller.engineLoadedId == entry.id ? controller.nerd : nil
        let codec = stats?.codec ?? ""
        return PlaybackQualityBadge.resolve(
            codec: codec, kbps: Int(stats?.kbps ?? 0), depth: Int(stats?.bitDepth ?? 0),
            rate: Int(stats?.sampleRate ?? 0), source: controller.playbackSourceName,
            dsd: DsdTrackFormat.label(codec: codec, sourcePath: entry.source),
            lossless: QualityUpgrade.Format.isLosslessCodec(codec),
            searching: controller.racingLossless && controller.upgradeFor == entry.id,
            upgraded: controller.justUpgradedId == entry.id
        )
    }

    /// The compact source caption that sits over upstream's full-bleed cover.
    /// Nerd statistics stay in the deck; they are not the origin of playback.
    var playbackOriginCaption: String? {
        guard !hideSongStatus, let current = controller.current else { return nil }
        if controller.resolvedOrigin[current.id] == .substitute,
           let source = controller.playbackSourceName {
            return String(localized: "Playing from \(source)")
        }
        // An episode is put between the songs of some other context.
        if current.isPodcast { return nil }
        if let context = controller.playbackContext, !context.isEmpty {
            return String(localized: "Playing from \(context)")
        }
        if current.isLocal { return String(localized: "Playing from Local files") }
        if current.source.hasPrefix("yt:") { return String(localized: "Playing from \("YouTube")") }
        guard !current.source.isEmpty else { return nil }
        return String(localized: "Playing from \(current.source)")
    }

    // ---- Shared pieces ------------------------------------------------------

}

/// Which of the three the portrait player is showing.
///
/// Three states, not two, and the third is the important one. Upstream's player
/// has a *main* pane that the artwork fills, and lyrics and queue that replace
/// it; a two-state enum can only ever hold one of the last two at a time and has
/// nowhere to go back to, which is why the artwork has to be a control to close
/// them.
enum PlayerPane {
    case main, lyrics, queue

    static var restored: PlayerPane {
        switch PlatformSettings.shared.getString(key: "last_player_screen", default: "MAIN") {
        case "LYRICS": .lyrics
        case "QUEUE": .queue
        default: .main
        }
    }

    var persistedValue: String {
        switch self {
        case .main: "MAIN"
        case .lyrics: "LYRICS"
        case .queue: "QUEUE"
        }
    }
}

extension View {
    /// Soft shadow so white glyphs stay readable on a bright artwork wash.
    func playerGlyph() -> some View {
        shadow(color: .black.opacity(0.55), radius: 5, y: 1)
    }
}

/// Holds off the display's idle timeout while the Now Playing surface is
/// open and the listener has asked for it. Upstream's `KeepScreenOn`:
/// keyed to the player's visibility rather than written from a side effect
/// on every recomposition, so closing the player hands the screen back and
/// the system starts its own timeout from that moment.
struct KeepAwakeModifier: ViewModifier {
    let enabled: Bool

    #if os(iOS)
    func body(content: Content) -> some View {
        content
            .onAppear { UIApplication.shared.isIdleTimerDisabled = enabled }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            .onChange(of: enabled) { _, value in
                UIApplication.shared.isIdleTimerDisabled = value
            }
    }
    #else
    func body(content: Content) -> some View {
        content
            .onAppear {
                if enabled { KeepAwakeAssertion.shared.acquire() }
            }
            .onDisappear { KeepAwakeAssertion.shared.release() }
            .onChange(of: enabled) { _, value in
                if value { KeepAwakeAssertion.shared.acquire() }
                else { KeepAwakeAssertion.shared.release() }
            }
    }
    #endif
}

#if os(macOS)
/// A single IOPM assertion held while the player asks the display to stay
/// awake. The assertion is reference-counted so overlapping acquires from
/// re-appearing views do not release each other's hold.
final class KeepAwakeAssertion {
    static let shared = KeepAwakeAssertion()
    private var assertionID: IOPMAssertionID = 0
    private var count = 0

    func acquire() {
        count += 1
        guard count == 1 else { return }
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "BitChord Now Playing" as CFString,
            &assertionID
        )
    }

    func release() {
        guard count > 0 else { return }
        count -= 1
        guard count == 0 else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
    }
}
#endif
