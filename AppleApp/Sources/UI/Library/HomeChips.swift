import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Home chip state

/// The selected Home chip and its feed. Port of upstream's
/// `selectedHomeChip`/`homeChipFeed` pairing (MainViewModel.kt): selecting a
/// chip replaces the page's own shelves with the chip's category feed;
/// selecting it again clears back to the whole feed. A chip's feed is
/// YouTube's category page, not the listener's Home — the built-in rows
/// (Top Picks, Find Your Mood, Speed Dial) step aside and the listener's
/// layout is not imposed on shelves it was never arranged for.
@MainActor @Observable
final class HomeChipState {
    enum Phase { case loading, loaded([FeedShelf]), failed(String) }

    private(set) var selected: HomeChip?
    private(set) var phase: Phase = .loading
    private(set) var loadingMore = false
    private(set) var paginationError: String?
    private(set) var continuation: String?

    private var requestID = UUID()
    private var context: PageContext?
    private var loadTask: Task<Void, Never>?
    private var seenTitles = Set<String>()

    init() {}

    /// Selects a chip, or clears when nil or when the chip is already
    /// selected — upstream's toggle: tapping the selected chip again returns
    /// to the whole feed.
    func select(_ chip: HomeChip?) {
        guard let chip, chip != selected else {
            clear()
            return
        }
        selected = chip
        loadTask?.cancel()
        let current = PageSession.capture()
        context = current
        phase = .loading
        continuation = nil
        paginationError = nil
        seenTitles.removeAll()
        let id = UUID()
        loadingMore = false
        requestID = id
        loadTask = Task { await self.fetch(chip: chip, context: current, id: id) }
    }

    /// Clears the selection and resets the feed, back to the whole Home.
    func clear() {
        loadTask?.cancel()
        loadTask = nil
        selected = nil
        phase = .loading
        continuation = nil
        paginationError = nil
        seenTitles.removeAll()
        context = nil
        requestID = UUID()
    }

    /// Re-fetches the selected chip's first page, keeping the current
    /// shelves up while it loads — upstream's pull-to-refresh on a chip.
    /// Also serves as the retry after a failed load.
    func refresh() async {
        guard let chip = selected else { return }
        loadTask?.cancel()
        let current = PageSession.capture()
        context = current
        let id = UUID()
        loadingMore = false
        requestID = id
        let task = Task { await self.fetch(chip: chip, context: current, id: id, keepShown: true) }
        loadTask = task
        await task.value
        if requestID == id { loadTask = nil }
    }

    /// The next page of the selected chip's feed, deduplicated by shelf title
    /// the way upstream's `homeChipSeenTitles` does.
    func loadMore() async {
        guard let chip = selected, let context,
              PageSession.generation() == context.generation,
              let token = continuation, !token.isEmpty, !loadingMore
        else { return }
        let id = requestID
        loadingMore = true
        defer { if requestID == id { loadingMore = false } }
        do {
            let result = try await InnertubeFeed.shared.moreHome(token: token)
            guard requestID == id, selected == chip,
                  PageSession.generation() == context.generation,
                  !Task.isCancelled
            else { return }
            continuation = result.continuation
            paginationError = nil
            if case .loaded(let existing) = phase {
                let added = result.shelves.filter { seenTitles.insert($0.title.lowercased()).inserted }
                if added.isEmpty || continuation == token { continuation = nil }
                if !added.isEmpty { phase = .loaded(existing + added) }
            }
        } catch {
            guard requestID == id, selected == chip,
                  PageSession.generation() == context.generation,
                  !Task.isCancelled
            else { return }
            AuthController.reportIfSessionExpired(error)
            paginationError = error.localizedDescription
        }
    }

    private func fetch(chip: HomeChip, context: PageContext, id: UUID, keepShown: Bool = false) async {
        paginationError = nil
        continuation = nil
        if !keepShown {
            phase = .loading
            continuation = nil
            paginationError = nil
        }
        do {
            let result = try await InnertubeFeed.shared.homeChip(params: chip.params)
            guard requestID == id, selected == chip,
                  PageSession.generation() == context.generation,
                  !Task.isCancelled
            else { return }
            seenTitles.removeAll()
            let shelves = result.shelves.filter { seenTitles.insert($0.title.lowercased()).inserted }
            continuation = shelves.isEmpty ? nil : result.continuation
            phase = .loaded(shelves)
        } catch {
            guard requestID == id, selected == chip,
                  PageSession.generation() == context.generation,
                  !Task.isCancelled
            else { return }
            AuthController.reportIfSessionExpired(error)
            var hasContent = false
            if case .loaded = phase { hasContent = true }
            if !keepShown || !hasContent {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: - Chip bar

/// Home's chips, as YouTube Music draws them: separate rounded rectangles in
/// a faint fill that scroll sideways, the selected one solid. There is no
/// "All": tapping the selected chip again clears it, back to the whole feed.
///
/// Port of upstream `HomeChipRow`/`HomeChipItem` (HomeScreen.kt).
struct HomeChipBar: View {
    let chips: [HomeChip]
    let state: HomeChipState

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(chips) { chip in
                    HomeChipItem(
                        title: chip.title,
                        selected: chip == state.selected
                    ) {
                        #if os(iOS)
                        let generator = UISelectionFeedbackGenerator()
                        generator.prepare()
                        generator.selectionChanged()
                        #endif
                        state.select(chip == state.selected ? nil : chip)
                    }
                }
            }
            .padding(.horizontal, 24)
        }
        .padding(.bottom, 14)
    }
}

private struct HomeChipItem: View {
    let title: String
    let selected: Bool
    let onTap: () -> Void

    /// The selected chip's label: the window background against the solid
    /// ink fill, as upstream draws `surface` on `onSurface`.
    private var selectedLabelColor: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    var body: some View {
        Button(action: onTap) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    selected ? Color.primary : Color.primary.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .foregroundStyle(selected ? selectedLabelColor : Color.primary)
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.2), value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Chip feed content

/// The selected chip's feed, drawn in place of the page's own shelves. Every
/// shelf is a plain `ShelfCarousel` in the order the feed handed them over —
/// no Top Picks, no Find Your Mood, no Speed Dial, and no listener layout
/// rearrangement, because a chip's feed is YouTube's category page rather
/// than the listener's Home.
struct HomeChipContent: View {
    let state: HomeChipState

    var body: some View {
        switch state.phase {
        case .loading:
            FeedSkeleton()
        case .failed(let message):
            EmptyStateView(
                icon: Image(.bchMusicNote),
                title: "Couldn't load",
                subtitle: message,
                buttonTitle: "Retry"
            ) {
                Task { await state.refresh() }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        case .loaded(let shelves):
            if shelves.isEmpty {
                EmptyStateView(
                    icon: Image(.bchMusicNote),
                    title: "Nothing here yet",
                    subtitle: "This category has no shelves right now.",
                    buttonTitle: nil,
                    action: nil
                )
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            } else {
                LazyVStack(alignment: .leading, spacing: 28) {
                    ForEach(shelves) { shelf in
                        ShelfCarousel(shelf: shelf, preferTrack: true, inset: 24)
                    }
                    // Re-arm at each new page boundary, including after a refresh.
                    if let token = state.continuation, !token.isEmpty, state.paginationError == nil {
                        Color.clear
                            .frame(height: 1)
                            .accessibilityHidden(true)
                            .id(token)
                            .onAppear { Task { await state.loadMore() } }
                    }
                    if state.loadingMore {
                        ProgressView("Loading more")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    } else if let message = state.paginationError {
                        HStack(spacing: 12) {
                            Label("More items couldn't load", systemImage: "exclamationmark.circle")
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Button("Retry") { Task { await state.loadMore() } }
                        }
                        .font(.subheadline)
                        .padding(14)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityElement(children: .contain)
                        .accessibilityHint(message)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
        }
    }
}
