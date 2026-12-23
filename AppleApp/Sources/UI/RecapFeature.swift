import SwiftUI
import BitChordShared

/// Home's entry point to YouTube Music's real "Your Recap".
///
/// Shown only when `FEmusic_listening_review` returned something for this
/// account. The artwork, copy and destinations are all the service's own; the
/// local Replay statistics are never substituted.
struct HomeRecapFeature: View {
    let recap: RecapPage
    @State private var hovering = false

    private var primaryPanel: RecapPanel? {
        recap.panels.first {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                $0.thumbnailUrl != nil || $0.backgroundUrl != nil
        } ?? recap.panels.first
    }

    private var artwork: String? {
        primaryPanel?.thumbnailUrl
            ?? primaryPanel?.backgroundUrl
            ?? recap.coverUrl
            ?? recap.shelves.lazy.flatMap(\.items).compactMap(\.thumbnailUrl).first
    }

    private var title: String {
        if let value = primaryPanel?.title.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
        let value = recap.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? String(localized: "Your Recap") : value
    }

    private var strapline: String? {
        [primaryPanel?.strapline, recap.subtitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private var blurb: String? {
        [primaryPanel?.description, recap.description]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    /// The service's own section heading ("Your Recap"), when it differs from
    /// the panel title so the two do not repeat each other.
    private var eyebrow: String? {
        let value = recap.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.caseInsensitiveCompare(title) != .orderedSame else { return nil }
        return value
    }

    private var actionLabel: String {
        let cta = primaryPanel?.ctaTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cta.isEmpty ? String(localized: "Open Recap") : cta
    }

    var body: some View {
        PushLink(destination: RecapDetailView(recap: recap, initialTitle: title)) {
            ZStack(alignment: .bottomLeading) {
                ArtworkView(url: artwork, data: nil, side: 640, fill: true)
                    .frame(maxWidth: .infinity)
                    .frame(height: 232)
                    .clipped()
                LinearGradient(
                    colors: [.clear, .black.opacity(0.16), .black.opacity(0.78)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                VStack(alignment: .leading, spacing: 6) {
                    if let eyebrow {
                        Text(eyebrow.uppercased())
                            .font(.caption.weight(.semibold))
                            .tracking(0.9)
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(1)
                    }
                    Text(title)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let strapline {
                        Text(strapline)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                    }
                    if let blurb {
                        Text(blurb)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(2)
                    }
                    HStack(spacing: 5) {
                        Text(actionLabel)
                        Image(systemName: "arrow.forward")
                            .font(.caption.weight(.bold))
                    }
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.94), in: Capsule())
                    .padding(.top, 6)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 232)
            .clipShape(.rect(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.06) : .clear)
                    .padding(-6)
            }
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .modifier(MacCardHoverLift())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title). \(actionLabel)")
    }
}

/// The full recap page: the service's header panels plus every recap shelf it
/// returned (the current year, older years and highlight collections alike).
/// Backed entirely by the decoded `RecapPage` — nothing is generated locally.
struct RecapDetailView: View {
    let recap: RecapPage
    let initialTitle: String
    @Environment(PlaybackController.self) private var controller
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var width: CGFloat = 0

    private var fallbackItem: ShelfCard? {
        recap.shelves.lazy.flatMap(\.items).first { $0.browseId != nil || $0.videoId != nil }
    }

    private var coverArt: String? {
        recap.panels.first?.thumbnailUrl
            ?? recap.panels.first?.backgroundUrl
            ?? recap.coverUrl
            ?? fallbackItem?.thumbnailUrl
            ?? recap.shelves.lazy.flatMap(\.items).compactMap(\.thumbnailUrl).first
    }

    private var title: String {
        let header = recap.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !header.isEmpty { return header }
        let initial = initialTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return initial.isEmpty ? String(localized: "Your Recap") : initial
    }

    private var subtitle: String? {
        [recap.subtitle, recap.panels.first?.strapline]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private var blurb: String? {
        [recap.description, recap.panels.first?.description]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Metrics.sectionSpacing) {
                header
                if recap.panels.count > 1 {
                    panels
                }
                ForEach(recap.shelves) { shelf in
                    ShelfCarousel(shelf: shelf, preferTrack: true)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 18) {
            ZStack(alignment: .bottomLeading) {
                ArtworkView(url: coverArt, data: nil, side: 720, fill: true)
                    .frame(maxWidth: .infinity)
                    .frame(height: headerHeight)
                    .clipped()
                LinearGradient(
                    colors: [.clear, .black.opacity(0.12), .black.opacity(0.76)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.largeTitle.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let subtitle {
                        Text(subtitle)
                            .font(.headline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(2)
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity)
            .frame(height: headerHeight)
            .clipShape(.rect(cornerRadius: 24, style: .continuous))
            .shadow(color: .black.opacity(0.16), radius: 9, y: 4)

            if let blurb, blurb.caseInsensitiveCompare(subtitle ?? "") != .orderedSame {
                Text(blurb)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            primaryAction
        }
    }

    private var headerHeight: CGFloat {
        #if os(macOS)
        280
        #else
        sizeClass == .regular ? 300 : 220
        #endif
    }

    /// The first real destination the recap page offers: the lead panel's
    /// playlist, or the first recap card when the page has a plain header.
    @ViewBuilder
    private var primaryAction: some View {
        if let panel = recap.panels.first, let browseId = panel.browseId, !browseId.isEmpty {
            PushLink(destination: DetailView(
                browseId: browseId,
                initialTitle: panel.title.isEmpty ? title : panel.title,
                params: panel.params
            )) {
                actionPill(panel.ctaTitle?.recapNonEmpty ?? String(localized: "Play Recap"), systemImage: "play.fill")
            }
            .buttonStyle(.plain)
        } else if let videoId = recap.panels.first?.videoId, !videoId.isEmpty {
            Button {
                playPanel(recap.panels[0])
            } label: {
                actionPill(recap.panels[0].ctaTitle?.recapNonEmpty ?? String(localized: "Play Recap"), systemImage: "play.fill")
            }
            .buttonStyle(.plain)
        } else if let fallback = fallbackItem {
            if let browseId = fallback.browseId, !browseId.isEmpty {
                PushLink(destination: DetailView(browseId: browseId, initialTitle: fallback.title)) {
                    actionPill(String(localized: "Open Recap"), systemImage: "arrow.forward")
                }
                .buttonStyle(.plain)
            } else if let videoId = fallback.videoId, !videoId.isEmpty {
                Button {
                    controller.playRadio(QueueEntry.youtube(
                        videoId: videoId, title: fallback.title, artist: fallback.subtitle ?? "",
                        thumbnailUrl: fallback.thumbnailUrl, isExplicit: fallback.isExplicit
                    ), context: String(localized: "Your Recap"))
                } label: {
                    actionPill(String(localized: "Play Recap"), systemImage: "play.fill")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func actionPill(_ label: String, systemImage: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .font(.caption.weight(.bold))
            Text(label)
                .font(.callout.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Theme.accent, in: Capsule())
        .contentShape(Capsule())
    }

    // MARK: - Panels

    private var panels: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Highlights")
                .font(.title2.weight(.bold))
            ShelfScroller {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(recap.panels) { panel in
                        RecapPanelCard(panel: panel, width: panelWidth, onPlay: { playPanel(panel) })
                    }
                }
            }
        }
    }

    private var panelWidth: CGFloat {
        guard width > 0 else { return 260 }
        return min(max(width * 0.68, 240), 360)
    }

    private func playPanel(_ panel: RecapPanel) {
        if let videoId = panel.videoId, !videoId.isEmpty {
            controller.playRadio(QueueEntry.youtube(
                videoId: videoId,
                title: panel.title.isEmpty ? title : panel.title,
                artist: panel.strapline,
                thumbnailUrl: panel.thumbnailUrl ?? panel.backgroundUrl
            ), context: String(localized: "Your Recap"))
        } else if let browseId = panel.browseId, !browseId.isEmpty {
            // Browse panels are rendered as PushLinks in the card itself.
            _ = browseId
        }
    }
}

private struct RecapPanelCard: View {
    let panel: RecapPanel
    let width: CGFloat
    let onPlay: () -> Void

    private var art: String? { panel.thumbnailUrl ?? panel.backgroundUrl }

    var body: some View {
        Group {
            if let browseId = panel.browseId, !browseId.isEmpty {
                PushLink(destination: DetailView(
                    browseId: browseId,
                    initialTitle: panel.title,
                    params: panel.params
                )) {
                    cardBody
                }
                .buttonStyle(.plain)
            } else if panel.videoId != nil {
                Button(action: onPlay) { cardBody }
                    .buttonStyle(.plain)
            } else {
                cardBody
            }
        }
    }

    private var cardBody: some View {
        ZStack(alignment: .bottomLeading) {
            ArtworkView(url: art, data: nil, side: width * 2, fill: true)
                .frame(width: width, height: width * 1.06)
                .clipped()
            LinearGradient(
                colors: [.clear, .black.opacity(0.16), .black.opacity(0.76)],
                startPoint: .top,
                endPoint: .bottom
            )
            VStack(alignment: .leading, spacing: 5) {
                if !panel.strapline.isEmpty {
                    Text(panel.strapline.uppercased())
                        .font(.caption2.weight(.semibold))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(1)
                }
                if !panel.title.isEmpty {
                    Text(panel.title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                }
                if !panel.description.isEmpty {
                    Text(panel.description)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(2)
                }
            }
            .padding(14)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width, height: width * 1.06)
        .clipShape(.rect(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
        .contentShape(.rect)
    }
}

private extension String {
    var recapNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
