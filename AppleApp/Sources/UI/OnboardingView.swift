import SwiftUI
import BitChordShared

/// The welcome: a wall of the covers being played now, and two short pages over
/// it — what to call the listener, then the account. Shown once; both pages can
/// be passed over and both choices changed later in Settings.
///
/// It lies over the app itself rather than in a sheet, so it is the first thing
/// on screen, the sign-in opens over it, and when it is done the covers come
/// forward and dissolve into Home, which has been loading underneath.
///
/// The page is always dark: white type is what sits on artwork.
struct OnboardingView: View {
    @Environment(AuthController.self) private var auth
    @Environment(PartyStore.self) private var party
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @ScaledMetric(relativeTo: .largeTitle) private var typeScale = 1.0

    @State private var step = Step.name
    @State private var forward = true
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    static let doneKey = "onboarding_done"
    /// The optional preferred name, kept on this device only.
    static let preferredNameKey = "listen_together_nickname"
    /// Long enough for a full name.
    private static let nameLimit = 40

    /// Called once the welcome is over, however it ended.
    let onFinish: () -> Void

    private enum Step: Int { case name, account }

    /// How the two groups — the heading, and the page's form — are placed.
    private enum Arrangement {
        /// A phone held upright: heading at the top, form at the foot, and the
        /// covers bright between them.
        case tall
        /// A phone on its side: heading beside form.
        case short
        /// iPad and Mac: one group, centred at the foot of the window.
        case wide
    }

    var body: some View {
        GeometryReader { geo in
            let arrangement: Arrangement = geo.size.width < 640 ? .tall : geo.size.height < 460 ? .short : .wide
            ScrollView {
                page(arrangement)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                    .contentShape(Rectangle())
                    .onTapGesture { nameFocused = false }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .overlay(alignment: .topLeading) {
                if arrangement != .tall, step == .account {
                    backButton
                        .padding(.leading, 24)
                        .padding(.top, 16)
                        .transition(.opacity)
                }
            }
        }
        #if os(macOS)
        // The traffic lights keep the titlebar's row.
        .padding(.top, 36)
        #endif
        .background {
            ZStack {
                WelcomeArtworkWall(turned: step == .account)
                // Holds the brightest covers down a little everywhere.
                Color.black.opacity(0.1)
            }
            .ignoresSafeArea()
        }
        .foregroundStyle(.white)
        .tint(.white)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        #if os(iOS)
        .statusBarHidden()
        #endif
        .onAppear { name = String(storedPreferredName.prefix(Self.nameLimit)) }
        .onChange(of: name) { _, value in
            if value.count > Self.nameLimit { name = String(value.prefix(Self.nameLimit)) }
        }
        .onChange(of: auth.signedIn) { _, signedIn in
            // The account landing is what ends the welcome.
            guard signedIn, step == .account else { return }
            Task {
                // The sign-in goes down first, then the covers part.
                try? await Task.sleep(for: .milliseconds(450))
                onFinish()
            }
        }
    }

    // MARK: - Page

    @ViewBuilder
    private func page(_ arrangement: Arrangement) -> some View {
        switch arrangement {
        case .tall:
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 22) {
                    // The mark and the way back share a place, so the heading
                    // stays where it is from one page to the next.
                    ZStack(alignment: .leading) {
                        if step == .name { mark.transition(.opacity) } else { backButton.transition(.opacity) }
                    }
                    .frame(height: 44)
                    heading(size: 40, alignment: .leading)
                }
                .padding(.top, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { WelcomeShade(edge: .top, reach: 130) }

                Spacer(minLength: 56)

                form(alignment: .leading)
                    .padding(.bottom, 12)
                    .background { WelcomeShade(edge: .bottom, reach: 190) }
            }
            .padding(.horizontal, 28)

        case .short:
            HStack(alignment: .center, spacing: 40) {
                VStack(alignment: .leading, spacing: 18) {
                    mark
                    heading(size: 34, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                form(alignment: .leading)
                    .frame(maxWidth: 380)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxHeight: .infinity)
            .background { Color.black.opacity(0.62).padding(-400) }

        case .wide:
            VStack(spacing: 0) {
                Spacer(minLength: 120)
                VStack(spacing: 30) {
                    VStack(spacing: 18) {
                        mark
                        heading(size: 52, alignment: .center)
                            .frame(maxWidth: 760)
                    }
                    form(alignment: .center)
                        .frame(maxWidth: 420)
                }
                .padding(.horizontal, 40)
                .padding(.bottom, 56)
                .frame(maxWidth: .infinity)
                .background { WelcomeShade(edge: .bottom, reach: 250) }
            }
        }
    }

    private var mark: some View {
        Image(.bchLogo)
            .resizable()
            .scaledToFit()
            .frame(width: 46, height: 31)
            .accessibilityHidden(true)
    }

    /// The one line each page exists to say.
    private func heading(size: CGFloat, alignment: TextAlignment) -> some View {
        Text(headline)
            .font(.system(size: size * min(typeScale, 1.5), weight: .heavy))
            .tracking(-0.02 * size)
            .multilineTextAlignment(alignment)
            .lineLimit(4)
            .minimumScaleFactor(0.6)
            .fixedSize(horizontal: false, vertical: true)
            .shadow(color: .black.opacity(0.35), radius: 14, y: 2)
            .id(step)
            .transition(turn)
            .accessibilityAddTraits(.isHeader)
    }

    private var headline: AttributedString {
        let text: String = switch step {
        case .name: String(localized: "Welcome to BitChord")
        case .account: trimmedName.isEmpty
            ? String(localized: "Connect your YouTube Music account")
            : String(localized: "Welcome, \(trimmedName)")
        }
        var line = AttributedString(text)
        // The app's name in its own colour, wherever a translation puts it.
        if step == .name, let range = line.range(of: "BitChord") { line[range].foregroundColor = WelcomeColor.rose }
        return line
    }

    private func form(alignment: HorizontalAlignment) -> some View {
        Group {
            switch step {
            case .name: nameForm(alignment)
            case .account: accountForm(alignment)
            }
        }
        .id(step)
        .transition(turn)
    }

    /// The pages pass each other a short way, the new one from the side it lies on.
    private var turn: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let away: CGFloat = (forward ? 1 : -1) * (layoutDirection == .rightToLeft ? -1 : 1) * 56
        return .asymmetric(
            insertion: .offset(x: away).combined(with: .opacity),
            removal: .offset(x: -away).combined(with: .opacity)
        )
    }

    // MARK: - Name

    private func nameForm(_ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 0) {
            Text("What should we call you?")
                .font(.headline)
                .padding(.horizontal, alignment == .leading ? 4 : 0)
            nameField
                .padding(.top, 12)
            smallPrint("Friends see this when you Listen Together. You can change it later in Settings.", alignment)
                .padding(.top, 12)
            Button("Continue", action: saveNameAndContinue)
                .buttonStyle(WelcomePill())
                .disabled(trimmedName.isEmpty)
                #if os(macOS)
                .keyboardShortcut(.defaultAction)
                #endif
                .padding(.top, 26)
            quietButton("Skip") {
                name = ""
                show(.account)
            }
            .accessibilityHint("Continue without a name")
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .center)
    }

    /// The name, beside the badge friends will know it by: the initial fills in
    /// as it is typed.
    private var nameField: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(trimmedName.isEmpty
                        ? AnyShapeStyle(.white.opacity(0.16))
                        : AnyShapeStyle(LinearGradient(colors: [WelcomeColor.rose, WelcomeColor.plum],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing)))
                if let initial = trimmedName.first {
                    Text(String(initial).uppercased())
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .id(initial)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.5).combined(with: .opacity))
                } else {
                    Image(systemName: "person.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .transition(.opacity)
                }
            }
            .frame(width: 44, height: 44)
            .animation(Motion.once(reduceMotion, curve: .snappy(duration: 0.3)), value: trimmedName.first)
            .accessibilityHidden(true)

            TextField("Your name (optional)", text: $name,
                      prompt: Text("Your name (optional)").foregroundStyle(.white.opacity(0.55)))
                .textFieldStyle(.plain)
                .font(.title2.weight(.bold))
                .focused($nameFocused)
                .submitLabel(.next)
                .autocorrectionDisabled()
                #if os(iOS)
                .textContentType(.nickname)
                .textInputAutocapitalization(.words)
                #endif
                .onSubmit(saveNameAndContinue)
                .accessibilityLabel("Preferred name, optional")
        }
        .padding(.leading, 10)
        .padding(.trailing, 22)
        .frame(minHeight: 64)
        .background(.white.opacity(0.12), in: .capsule)
        .background(.ultraThinMaterial, in: .capsule)
        .overlay {
            Capsule().strokeBorder(.white.opacity(nameFocused ? 0.7 : 0.22), lineWidth: nameFocused ? 1.5 : 1)
        }
        .animation(.easeOut(duration: 0.18), value: nameFocused)
        .contentShape(.capsule)
        .onTapGesture { nameFocused = true }
    }

    // MARK: - Account

    private func accountForm(_ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 0) {
            if !trimmedName.isEmpty {
                Text("Connect your YouTube Music account")
                    .font(.headline)
                    .multilineTextAlignment(alignment == .leading ? .leading : .center)
                    .padding(.horizontal, alignment == .leading ? 4 : 0)
                    .padding(.bottom, 8)
            }
            smallPrint("Bring your library, playlists and mixes with you, and start a Listen Together party with friends.", alignment)
            Button { signIn() } label: {
                if auth.signedIn {
                    Text("Start Listening")
                } else {
                    HStack(spacing: 11) {
                        Image(.googleG)
                            .resizable()
                            .frame(width: 21, height: 21)
                            .accessibilityHidden(true)
                        Text("Sign in with Google")
                    }
                }
            }
            .buttonStyle(WelcomePill())
            #if os(macOS)
            .keyboardShortcut(.defaultAction)
            #endif
            .padding(.top, 26)
            if !auth.signedIn {
                quietButton("Continue as Guest", action: onFinish)
                    .accessibilityHint("You can sign in later from Settings")
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .center)
    }

    private func signIn() {
        if auth.signedIn { onFinish() } else { auth.loginPresented = true }
    }

    // MARK: - Parts

    private func smallPrint(_ text: LocalizedStringKey, _ alignment: HorizontalAlignment) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.74))
            .multilineTextAlignment(alignment == .leading ? .leading : .center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, alignment == .leading ? 4 : 0)
    }

    private func quietButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
    }

    private var backButton: some View {
        Button { show(.name) } label: {
            Image(systemName: "chevron.backward")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.25), in: .circle)
                .background(.ultraThinMaterial, in: .circle)
                .overlay { Circle().strokeBorder(.white.opacity(0.22)) }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back")
    }

    // MARK: - Moving on

    private func show(_ next: Step) {
        nameFocused = false
        // Set before the change, so the page that leaves knows which way.
        forward = next.rawValue > step.rawValue
        Task { @MainActor in
            withAnimation(Motion.once(reduceMotion, curve: .smooth(duration: 0.5))) { step = next }
        }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The locally stored preferred name, trimmed; empty when none was chosen.
    private var storedPreferredName: String {
        let stored = PlatformSettings.shared.getString(key: Self.preferredNameKey, default: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? party.nickname : stored
    }

    private func saveNameAndContinue() {
        guard !trimmedName.isEmpty else { return }
        // The party nickname keeps winning over the account name, as it does
        // everywhere else.
        party.setNickname(trimmedName)
        show(.account)
    }
}

/// The welcome's own colours, from the app's accent.
private enum WelcomeColor {
    static let rose = Color(red: 0.980, green: 0.176, blue: 0.341)    // #FA2D57
    static let plum = Color(red: 0.55, green: 0.10, blue: 0.42)
    /// What the covers sink into: near black, with the accent still in it.
    static let ground = Color(red: 0.055, green: 0.016, blue: 0.031)
}

/// The dark the text sits on, rising out of an edge of the screen. It hangs off
/// the text itself, so it follows the page, the type size and the keyboard.
private struct WelcomeShade: View {
    let edge: VerticalEdge
    /// How far past the text it takes to fade out.
    let reach: CGFloat

    var body: some View {
        GeometryReader { geo in
            let whole = geo.size.height + reach
            let text = geo.size.height / max(whole, 1)
            // From the clear end to the edge of the screen.
            let stops: [Gradient.Stop] = [
                .init(color: WelcomeColor.ground.opacity(0), location: 0),
                .init(color: WelcomeColor.ground.opacity(0.10), location: (1 - text) * 0.3),
                .init(color: WelcomeColor.ground.opacity(0.36), location: (1 - text) * 0.65),
                .init(color: WelcomeColor.ground.opacity(0.66), location: 1 - text),
                .init(color: WelcomeColor.ground.opacity(0.90), location: 1 - text * 0.72),
                .init(color: WelcomeColor.ground.opacity(edge == .bottom ? 0.98 : 0.90), location: 1),
            ]
            VStack(spacing: 0) {
                if edge == .top { WelcomeColor.ground.opacity(0.90).frame(height: 400) }
                LinearGradient(stops: stops, startPoint: edge == .bottom ? .top : .bottom,
                               endPoint: edge == .bottom ? .bottom : .top)
                    .frame(height: whole)
                if edge == .bottom { WelcomeColor.ground.opacity(0.98).frame(height: 400) }
            }
            // Past the sides as well: a phone's margins, an iPad's safe area.
            .frame(width: geo.size.width + 400)
            .offset(x: -200, y: edge == .bottom ? -reach : -400)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The page's one action: a full-width white capsule, quiet until there is
/// something to send.
private struct WelcomePill: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(isEnabled ? Color.black : .white.opacity(0.45))
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(.white.opacity(isEnabled ? 1 : 0.16), in: .capsule)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.2), value: isEnabled)
            .contentShape(.capsule)
    }
}

/// The welcome leaving: the covers come forward and dissolve into Home.
struct WelcomeParting: ViewModifier {
    let gone: Bool

    func body(content: Content) -> some View {
        content
            .scaleEffect(gone ? 1.35 : 1)
            .blur(radius: gone ? 18 : 0)
            .opacity(gone ? 0 : 1)
    }

    static func transition(_ reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(
            insertion: .identity,
            removal: .modifier(active: WelcomeParting(gone: true), identity: WelcomeParting(gone: false))
        )
    }
}
