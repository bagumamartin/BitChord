import SwiftUI
import BitChordShared

/// Which source's lyric this song uses.
///
/// Only the sources that have one are choices, so only they are rows; the ones
/// that came back empty are a count that opens. Picking applies at once, from
/// the lines the search already brought back.
struct LyricsProviderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PlaybackController.self) private var controller
    @State private var asked = false
    @State private var showsMisses = false

    var body: some View {
        content
            .task {
                controller.loadLyricsSources()
                // The first answers take a moment; until then this is a search,
                // not a song without lyrics.
                try? await Task.sleep(for: .milliseconds(400))
                asked = true
            }
            .animation(.smooth(duration: 0.3), value: choices.map(\.id))
            .animation(.smooth(duration: 0.3), value: searching)
    }

    #if os(macOS)
    /// As tall as what it holds, up to where the list has to scroll.
    private var content: some View {
        VStack(spacing: 0) {
            songHeader
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 16)
            if choices.count + (showsMisses ? misses.count : 0) > 8 {
                ScrollView { groups }.frame(height: 400)
            } else {
                groups
            }
            HStack {
                Button("Search Again") { searchAgain() }
                    .disabled(searching || controller.current == nil)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(20)
        }
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var groups: some View {
        VStack(alignment: .leading, spacing: 12) {
            if choices.isEmpty, !searching {
                emptyState
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
            }
            if !choices.isEmpty {
                SheetCard(choices, inset: 12) { choiceRow($0) }
            }
            if searching { searchingRow.padding(.horizontal, 12).padding(.vertical, 6) }
            if !misses.isEmpty, !choices.isEmpty {
                VStack(spacing: 0) {
                    missesHeader.sheetRow()
                    if showsMisses {
                        ForEach(misses) { source in
                            Divider().padding(.leading, 12)
                            missRow(source).sheetRow()
                        }
                    }
                }
                .background(.primary.opacity(0.05))
                .clipShape(.rect(cornerRadius: 12, style: .continuous))
            }
        }
        .padding(.horizontal, 20)
    }
    #else
    private var content: some View {
        NavigationStack {
            List {
                Section {
                    songHeader
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
                        .listRowSeparator(.hidden)
                }
                if choices.isEmpty, !searching {
                    emptyState
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                if !choices.isEmpty || searching {
                    Section {
                        ForEach(choices) { choiceRow($0) }
                        if searching { searchingRow }
                    }
                }
                if !misses.isEmpty, !choices.isEmpty {
                    Section {
                        missesHeader
                        if showsMisses { ForEach(misses) { missRow($0) } }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle("Lyrics Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Search Again", systemImage: "arrow.clockwise") { searchAgain() }
                        .labelStyle(.iconOnly)
                        .disabled(searching || controller.current == nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
    #endif

    // MARK: - Pieces

    @ViewBuilder
    private var songHeader: some View {
        if let entry = controller.current {
            HStack(spacing: 12) {
                ArtworkView(entry: entry, side: 48)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title).font(.headline).lineLimit(1)
                    Text(entry.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "quote.bubble")
                .scaledFont(size: 34)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            Text("No lyrics for this track")
                .font(.headline)
            Text("None of your sources has the words to this song yet.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var searchingRow: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Looking for lyrics…").foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func choiceRow(_ source: LyricsSourceOption) -> some View {
        let current = isCurrent(source)
        return Button {
            if !current { controller.selectLyricsProvider(named: source.name) }
            dismiss()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.label).foregroundStyle(.primary)
                    if let timing = timing(of: source) {
                        Text(timing).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if current {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .sheetRow()
        }
        .buttonStyle(SheetRowButtonStyle())
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private var missesHeader: some View {
        Button {
            withAnimation(.smooth(duration: 0.3)) { showsMisses.toggle() }
        } label: {
            HStack(spacing: 8) {
                Text("No Lyrics").foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text(misses.count, format: .number)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(showsMisses ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(showsMisses ? Text("Expanded") : Text("Collapsed"))
    }

    private func missRow(_ source: LyricsSourceOption) -> some View {
        HStack {
            Text(source.label).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if state(of: source) == .blocked {
                Text("Unavailable").font(.subheadline).foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - What the search says

    private func searchAgain() {
        showsMisses = false
        // The sheet stays up, so the rows show the search as it runs.
        controller.refetchLyrics()
    }

    private func state(of source: LyricsSourceOption) -> LyricsSourceState {
        controller.lyricsProviderStates[source.name] ?? .notFetched
    }

    private func isCurrent(_ source: LyricsSourceOption) -> Bool {
        guard !controller.lyrics.isEmpty, let label = controller.lyricsSourceLabel else { return false }
        return label == source.label || label == source.name
    }

    /// A lyric this song was found not to sing, kept for a listener who knows
    /// better.
    private func setAside(_ source: LyricsSourceOption) -> [LyricLineDto]? {
        controller.current.flatMap { LyricsSetAside.lines(for: $0.id, source: source.name) }
    }

    private var choices: [LyricsSourceOption] {
        orderedSources.filter { state(of: $0) == .found || isCurrent($0) || setAside($0) != nil }
    }

    private var misses: [LyricsSourceOption] {
        orderedSources.filter { [.notFound, .blocked].contains(state(of: $0)) && !isCurrent($0) && setAside($0) == nil }
    }

    private var searching: Bool {
        !asked || controller.lyricsLoading || controller.lyricsProviderStates.values.contains(.fetching)
    }

    /// How closely a source's lyric follows the song, which is what there is to
    /// choose between.
    private func timing(of source: LyricsSourceOption) -> String? {
        if setAside(source) != nil, !isCurrent(source) { return String(localized: "Sounds like another song") }
        guard let lines = controller.lyricsProviderResults[source.name], !lines.isEmpty else { return nil }
        if lines.contains(where: { !$0.words.isEmpty }) { return String(localized: "Word by word") }
        return lines.contains { $0.timeMs > 0 } ? String(localized: "Line by line") : String(localized: "Not timed")
    }

    /// The enabled sources, in the order settings keep and the search ran.
    private var orderedSources: [LyricsSourceOption] {
        let saved = LyricsSourceNames.normalizeList(
            PlatformSettings.shared.getString(key: "lyrics_source_order", default: LyricsSourceNames.defaultEnabled)
        ).split(separator: ",").map(String.init)
        let enabled = Set(LyricsSourceNames.normalizeList(
            PlatformSettings.shared.getString(key: "lyrics_sources", default: LyricsSourceNames.defaultEnabled)
        ).split(separator: ",").map(String.init))
        let known = LyricsSourceOption.all.filter { enabled.contains($0.name) }
        let fromSaved = saved.compactMap { id in known.first { $0.name == id } }
        return fromSaved + known.filter { source in !saved.contains(source.name) }
    }
}
