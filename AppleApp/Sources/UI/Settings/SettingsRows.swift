import SwiftUI
import BitChordShared

// The pieces every Settings page is made of. Rows are the system's own
// (`Toggle`, `Picker`, `LabeledContent`), so spacing, type and control
// placement follow the platform. Only what the system lacks is defined here.

/// A row's title, with one short line under it when the title needs help.
struct SettingsLabel: View {
    let title: LocalizedStringKey
    var detail: LocalizedStringKey?

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A switch, with its optional line of explanation.
struct SettingsToggle: View {
    let title: LocalizedStringKey
    var detail: LocalizedStringKey?
    @Binding var isOn: Bool

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self._isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) { SettingsLabel(title, detail: detail) }
    }
}

/// A menu of choices. The value reads as a value, not as a link.
struct SettingsPicker<Value: Hashable, Options: View>: View {
    let title: LocalizedStringKey
    @Binding var selection: Value
    @ViewBuilder let options: Options

    init(_ title: LocalizedStringKey, selection: Binding<Value>, @ViewBuilder options: () -> Options) {
        self.title = title
        self._selection = selection
        self.options = options()
    }

    var body: some View {
        Picker(title, selection: $selection) { options }
            .pickerStyle(.menu)
            #if os(iOS)
            .tint(.secondary)
            #endif
    }
}

extension View {
    /// What every page under Settings shares: the app's color on its controls,
    /// and a small title, whether or not the list above it was scrolled.
    func settingsPage() -> some View {
        self
            .tint(Color.accentColor)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
}

/// A row that opens a page, with the page's current value on the right.
struct SettingsLink<Destination: View>: View {
    let title: LocalizedStringKey
    var value: String?
    @ViewBuilder let destination: () -> Destination

    init(_ title: LocalizedStringKey, value: String? = nil, @ViewBuilder destination: @escaping () -> Destination) {
        self.title = title
        self.value = value
        self.destination = destination
    }

    var body: some View {
        PushLink(destination: { destination().settingsPage() }) {
            LabeledContent {
                if let value { Text(value).lineLimit(1) }
            } label: {
                Text(title)
            }
        }
    }
}

/// A slider under its own title and value. On the Mac the three share a line.
struct SettingsSlider: View {
    let title: LocalizedStringKey
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    /// Rounds here instead of using the slider's own `step`, which draws a
    /// tick for every stop on the Mac.
    private var stepped: Binding<Double> {
        Binding(
            get: { value },
            set: { value = min(max(($0 / step).rounded() * step, range.lowerBound), range.upperBound) }
        )
    }

    private var slider: some View {
        Slider(value: stepped, in: range) { Text(title) }
            .labelsHidden()
            .accessibilityValue(valueText)
    }

    var body: some View {
        #if os(macOS)
        LabeledContent {
            HStack(spacing: 10) {
                slider.frame(width: 200)
                Text(valueText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
        } label: {
            Text(title)
        }
        #else
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                Text(valueText).monospacedDigit()
            } label: {
                Text(title)
            }
            slider
        }
        .padding(.vertical, 4)
        #endif
    }
}

/// One of several answers on a page of choices, checked when it is the one in use.
struct SettingsChoice: View {
    let title: LocalizedStringKey
    var detail: LocalizedStringKey?
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 12) {
                SettingsLabel(title, detail: detail)
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .fontWeight(.semibold)
                    .foregroundStyle(Color.accentColor)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A text field that says what it is for: the label stays put on the left while
/// the answer is typed on the right. A bare placeholder disappears with the
/// first letter and leaves a row nobody can identify.
struct SettingsField: View {
    enum Kind { case text, url, secret }

    let title: LocalizedStringKey
    var prompt: String
    var kind: Kind
    @Binding var text: String

    init(_ title: LocalizedStringKey, text: Binding<String>, prompt: String = "", kind: Kind = .text) {
        self.title = title
        self.prompt = prompt
        self.kind = kind
        self._text = text
    }

    var body: some View {
        #if os(macOS)
        // A grouped form already sets a field out as label and value.
        field
        #else
        HStack(spacing: 16) {
            Text(title)
                .layoutPriority(1)
            field
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .foregroundStyle(.secondary)
        }
        #endif
    }

    @ViewBuilder private var field: some View {
        switch kind {
        case .secret:
            SecureField(title, text: $text, prompt: Text(verbatim: prompt))
                .textContentType(.password)
        case .url:
            TextField(title, text: $text, prompt: Text(verbatim: prompt))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
        case .text:
            TextField(title, text: $text, prompt: Text(verbatim: prompt))
                .autocorrectionDisabled()
        }
    }
}

/// How this platform names the connection that costs money.
enum MeteredNetwork {
    #if os(iOS)
    static let streaming: LocalizedStringKey = "Cellular Streaming"
    static let videos: LocalizedStringKey = "Stream Videos over Cellular"
    static let covers: LocalizedStringKey = "Animate over Cellular"
    static let downloads: LocalizedStringKey = "Download over Cellular"
    #else
    static let streaming: LocalizedStringKey = "Hotspot Streaming"
    static let videos: LocalizedStringKey = "Stream Videos over Hotspot"
    static let covers: LocalizedStringKey = "Animate over Hotspot"
    static let downloads: LocalizedStringKey = "Download over Hotspot"
    #endif
}

// MARK: - Building a page

/// One row that survived the search filter, with whatever it draws itself as.
struct SettingsRowEntry: Identifiable {
    let id: String
    let content: AnyView
}

/// Rows that belong together, with an optional header and one short footer.
struct SettingsRowGroup: Identifiable {
    let id: Int
    var header: LocalizedStringKey?
    var footer: LocalizedStringKey?
    var rows: [SettingsRowEntry] = []
}

/// A page's rows, filtered by the search field as they are added.
///
/// Each row declares the words somebody might type looking for it, and the
/// page's own title counts for every row on it, so searching "playback" turns
/// up the whole page. A group with no rows left draws nothing.
struct SettingsRows {
    let query: String
    let sectionTitle: String
    private var built: [SettingsRowGroup] = [SettingsRowGroup(id: 0)]

    init(query: String, sectionTitle: String) {
        self.query = query
        self.sectionTitle = sectionTitle
    }

    var groups: [SettingsRowGroup] { built.filter { !$0.rows.isEmpty } }

    /// Starts a new group. The rows added next belong to it.
    mutating func group(_ header: LocalizedStringKey? = nil, footer: LocalizedStringKey? = nil) {
        built.append(SettingsRowGroup(id: built.count, header: header, footer: footer))
    }

    /// Adds a row if the search field admits it.
    ///
    /// - Parameters:
    ///   - title: what the row is called; also its first search term.
    ///   - keywords: the words somebody would type that the title does not say
    ///     ("flac" for a quality row). Keep a row's former names here too.
    ///   - when: whether the setting this one depends on is on. A row that
    ///     cannot do anything is left off the page, but search still finds it,
    ///     dimmed, so looking for it never comes back empty.
    mutating func row<V: View>(
        _ title: String,
        _ keywords: String...,
        when available: Bool = true,
        @ViewBuilder content: () -> V
    ) {
        if query.isEmpty {
            guard available else { return }
        } else {
            // The matching policy stays in the shared layer (SettingsSearchBridge),
            // where the terms and the comparison cannot drift apart.
            guard SettingsSearchBridge.shared.matches(
                query: query,
                title: sectionTitle,
                // The name on the screen too, so searching works in any language.
                termsCsv: ([sectionTitle, title, Bundle.main.localizedString(forKey: title, value: nil, table: nil)] + keywords).joined(separator: Self.separator)
            ) else { return }
        }
        built[built.count - 1].rows.append(
            SettingsRowEntry(id: title, content: AnyView(content().disabled(!available)))
        )
    }

    /// ASCII unit separator, as the bridge expects: the terms are phrases, and
    /// a separator that can appear inside one is a separator that will split one.
    private static let separator = "\u{1F}"
}
