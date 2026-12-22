import SwiftUI
import BitChordShared

/// First run, immersive: a full-bleed animated artwork wall behind two pages —
/// what to call the listener, then the account connection. Shown once; every
/// step can be skipped and every choice changed later in Settings.
///
/// The artwork wall (`WelcomeArtworkWall`, supplied in its own file) fills the
/// whole surface. A rose-to-black shade rises from the foot so white text stays
/// readable over any cover art; the hero copy carries a soft shadow for the same
/// reason where the wall shows through at full strength. On wide canvases (iPad,
/// Mac) the composition opens into a leading hero beside a trailing glass panel
/// rather than stretching a phone column; on phones it is a single centered
/// column that scrolls when the keyboard or Dynamic Type needs the room.
struct OnboardingView: View {
    @Environment(AuthController.self) private var auth
    @Environment(PartyStore.self) private var party
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(OnboardingView.doneKey) private var done = false
    @State private var step = 0
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    static let doneKey = "onboarding_done"
    /// The optional preferred name, kept on this device only.
    static let preferredNameKey = "listen_together_nickname"

    /// Called when the listener chooses sign-in. The host presents the existing
    /// protected login flow once onboarding has dismissed, so no sign-in logic
    /// lives here.
    let requestLogin: () -> Void

    init(requestLogin: @escaping () -> Void = {}) {
        self.requestLogin = requestLogin
    }

    /// Onboarding's rose ramp, harmonised with the app's accent (`AccentColor`,
    /// #FA2D57). Used only in the bottom shade; text is always white over the
    /// shade or the wall.
    private enum Rose {
        static let deep = Color(red: 0.980, green: 0.176, blue: 0.341)    // #FA2D57
        static let mid = Color(red: 1.000, green: 0.435, blue: 0.525)     // #FF6F86
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= 700

            ZStack {
                // Full-bleed animated cover wall, supplied separately.
                WelcomeArtworkWall()
                    .ignoresSafeArea()

                Color.black.opacity(isWide ? 0.29 : 0.16).ignoresSafeArea()
                bottomShade

                Group {
                    if isWide {
                        ScrollView {
                            wideComposition.frame(minHeight: geo.size.height)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    } else {
                        compactComposition(geo)
                    }
                }
                .animation(Motion.once(reduceMotion, curve: .smooth(duration: 0.35)), value: step)
            }
        }
        .onAppear { name = storedPreferredName.isEmpty ? party.nickname : storedPreferredName }
        #if os(macOS)
        // Min-based rather than fixed: large Dynamic Type must be able to grow
        // the window instead of clipping inside it. The ideal size opens wide
        // enough for the two-column hero composition to breathe.
        .frame(minWidth: 720, idealWidth: 960, minHeight: 520, idealHeight: 640)
        #endif
        .environment(\.colorScheme, .dark)
        .interactiveDismissDisabled()
    }

    // MARK: - Compositions

    /// Phone and narrow windows: one centered column, hero above the page,
    /// controls at the foot. Scrolls instead of clipping under the keyboard or
    /// large Dynamic Type.
    private func compactComposition(_ geo: GeometryProxy) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                Spacer(minLength: 64)
                heroHeader()
                Color.clear.frame(height: 26)
                currentPage
                Color.clear.frame(height: 26)
                footControls
                Color.clear.frame(height: 24)
            }
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .frame(minHeight: geo.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
    }

    /// iPad and Mac: the wordmark and heading take the leading half as a large
    /// hero; the form sits in a glass panel on the trailing half. The wide
    /// canvas gets a composition, not a stretched column.
    private var wideComposition: some View {
        HStack(spacing: 0) {
            // Leading hero — vertically centered, aligned leading.
            VStack(alignment: .leading, spacing: 20) {
                Spacer()
                heroHeader(alignment: .leading)
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding(.leading, 64)

            // Trailing panel — the page's form and controls in glass.
            VStack(spacing: 0) {
                Spacer()
                VStack(spacing: 28) {
                    currentPage
                    footControls
                }
                .frame(maxWidth: 380)
                .padding(36)
                .background(.black.opacity(0.54), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(.white.opacity(0.16)))
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding(.trailing, 64)
        }
        .padding(.vertical, 40)
    }

    // MARK: - Hero header

    /// The BitChord wordmark and the page's heading. On page 0 the heading is
    /// the question; on page 1 it greets the listener by name when one was
    /// given. White with a soft shadow so it reads over any cover art.
    @ViewBuilder
    private func heroHeader(alignment: HorizontalAlignment = .center) -> some View {
        VStack(alignment: alignment, spacing: 18) {
            HStack(spacing: 12) {
                Image(.bchLogo)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 40, height: 27)
                    .foregroundStyle(.white)
                Text("BitChord")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
            }
            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("BitChord")

            Text(step == 0 ? String(localized: "What should we call you?") : greetingText)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(alignment == .center ? .center : .leading)
                .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
        }
    }

    /// The page-1 heading: personalised when a name was entered, a plain
    /// welcome otherwise.
    private var greetingText: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "Welcome to BitChord") : String(localized: "Welcome, \(trimmed)")
    }

    // MARK: - Pages

    @ViewBuilder
    private var currentPage: some View {
        switch step {
        case 0: namePage
        default: connectPage
        }
    }

    /// Page 0: the optional name. A live greeting appears above the field as
    /// the listener types, so the personalisation is visible before continuing.
    private var namePage: some View {
        VStack(spacing: 20) {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                Text("Hello, \(trimmed)")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.3), radius: 6, y: 1)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            TextField("Your name (optional)", text: $name)
                .textFieldStyle(.plain)
                .font(.title3)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(.vertical, 16)
                .padding(.horizontal, 20)
                .background {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.white.opacity(0.14))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(.white.opacity(nameFocused ? 0.65 : 0.28),
                                lineWidth: nameFocused ? 2 : 1)
                }
                .focused($nameFocused)
                .submitLabel(.next)
                .onSubmit(saveNameAndContinue)
                .accessibilityLabel("Preferred name, optional")

            Text("Friends see this when you Listen Together. You can change it later in Settings.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.72))
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.3), radius: 6, y: 1)
        }
        .animation(Motion.once(reduceMotion, curve: .smooth(duration: 0.25)), value: name)
    }

    /// Page 1: the account connection. Copy only — the actions live in the
    /// foot controls so both compositions share them.
    private var connectPage: some View {
        VStack(spacing: 16) {
            Text("Connect your YouTube Music account")
                .font(.title2.weight(.bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.3), radius: 6, y: 1)

            Text("Bring your library, playlists and mixes with you, and start a Listen Together party with friends.")
                .font(.body)
                .foregroundStyle(.white.opacity(0.82))
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.3), radius: 6, y: 1)
        }
    }

    // MARK: - Foot controls

    /// Page dots and the page's actions, constrained to a readable measure and
    /// centered. White text on the dark end of the shade needs no extra backing.
    private var footControls: some View {
        VStack(spacing: 14) {
            pageDots

            if step == 0 {
                primaryButton(String(localized: "Continue"), action: saveNameAndContinue)
                Button("Skip") { name = ""; step = 1 }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.72))
                    .font(.callout)
                    .padding(.vertical, 6)
                    .accessibilityHint("Continue without a name")
            } else {
                if auth.signedIn {
                    primaryButton(String(localized: "Start Listening"), action: finish)
                } else {
                    primaryButton(String(localized: "Sign in with Google")) {
                        requestLogin()
                        finish()
                    }
                    Button("Continue as Guest", action: finish)
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.72))
                        .font(.callout)
                        .padding(.vertical, 6)
                        .accessibilityHint("You can sign in later from Settings")
                }
                Button("Back") { step = 0 }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.5))
                    .font(.callout)
                    .padding(.vertical, 4)
            }
        }
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Parts

    /// The rose-to-black shade rising from the foot. Clear at the top so the
    /// artwork wall shows at full strength behind the hero; saturated rose
    /// through the middle; near-solid black at the foot where the controls and
    /// their white text sit.
    private var bottomShade: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.0),
                .init(color: Rose.mid.opacity(0.12), location: 0.35),
                .init(color: Rose.deep.opacity(0.50), location: 0.62),
                .init(color: .black.opacity(0.86), location: 0.85),
                .init(color: .black.opacity(0.95), location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    /// The one primary action per page: a white capsule with rose text. White
    /// on the dark shade reads as the brightest thing on screen; rose text ties
    /// it back to the app's accent.
    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .foregroundStyle(Rose.deep)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(.white, in: .capsule)
                .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
        }
        .buttonStyle(PressScaleStyle())
    }

    /// Press feedback for the capsule: a slight settle, so the custom drawing
    /// does not feel dead next to the system's own buttons.
    private struct PressScaleStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(.smooth(duration: 0.15), value: configuration.isPressed)
        }
    }

    private var pageDots: some View {
        HStack(spacing: 8) {
            ForEach(0..<2, id: \.self) { index in
                Capsule()
                    .fill(index == step ? .white : .white.opacity(0.35))
                    .frame(width: index == step ? 20 : 7, height: 7)
            }
        }
        .animation(Motion.once(reduceMotion, curve: .smooth(duration: 0.25)), value: step)
        .accessibilityElement()
        .accessibilityLabel("Step \(step + 1) of 2")
    }

    // MARK: - Name persistence

    /// The locally stored preferred name, trimmed; empty when none was chosen.
    private var storedPreferredName: String {
        PlatformSettings.shared.getString(key: Self.preferredNameKey, default: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func saveNameAndContinue() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            // Preserve the Listen Together setup: the party nickname keeps
            // winning over the account name, as it does everywhere else.
            party.setNickname(trimmed)
        }
        step = 1
    }

    private func finish() {
        done = true
        dismiss()
    }
}
