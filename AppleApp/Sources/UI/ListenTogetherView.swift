import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Listen together: one party, one code, up to ten devices.
///
/// # The shape, and where it comes from
///
/// Upstream's `ui/screens/ListenTogetherScreen.kt`, rebuilt on `Form` rather than a
/// hand-rolled column of cards. That is not a cosmetic swap: upstream draws its own
/// `SettingsGroup`/`SettingsRow` primitives with their own insets, and a port that
/// re-draws those in SwiftUI would be re-implementing the platform's list to look
/// like another platform's list. The structure, the copy and the ordering are
/// upstream's; the chrome is the one the rest of this app already uses.
///
/// Three things the ordering is load-bearing for, from upstream's comments:
///
/// - **The party code is read aloud.** Six cells, and an alphabet without O and I, so
///   an "oh" is always a zero. That is why the code is a row of its own and not a
///   subtitle.
/// - **The address is last and empty by default.** Nobody starting a party needs to
///   think about a server, so this is where somebody running their own comes looking
///   rather than the first thing everybody reads past. And it is locked while in a
///   party: changing it under a live membership would leave this device holding a
///   token for a server it no longer talks to.
/// - **The activity log is inside the party branch.** A log of who skipped what is a
///   thing to look back over while a party is running; on the page that offers to
///   start one it is a list of somebody else's evening, under a button nobody has
///   pressed yet.
struct ListenTogetherView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isPresented) private var isPresented
    @Environment(ToastCenter.self) private var toast
    @Environment(PartyStore.self) private var party
    @Environment(AppModel.self) private var appModel
    @Environment(AuthController.self) private var auth

    /// Which sheet is up, if any.
    ///
    /// One optional value rather than a boolean each: they are alternatives, and a set
    /// of flags that must not both be true is a bug waiting for the one path that sets
    /// the second without clearing the first.
    @State private var sheet: PartySheetCase?
    /// The party a join is about, once it has been looked up.
    @State private var joining: PartyPreview?
    /// The server that preview came from, when the invite named one.
    @State private var joiningServer: String?
    /// Set by a link, so the code cell is pre-filled rather than the sheet opening blank.
    @State private var codeFromLink: String?
    #if os(iOS)
    /// iOS raises the server editor as a sheet over this screen. The Mac must not
    /// — see `serverSection` — so the flag only exists on iOS.
    @State private var serverEditorPresented = false
    #endif
    /// Sign-in, presented here rather than through the root's sheet: this
    /// screen is usually already a sheet, and SwiftUI will not raise a second
    /// sheet on the same presenter — the root's "Sign in" button would sit
    /// there doing nothing.
    @State private var signInPresented = false

    var body: some View {
        Form {
            if party.inParty {
                codeSection
                nowPlayingSection
                transportSection
                queueSection
                listeningSection
                leaveSection
                let entries = party.state.activities
                if !entries.isEmpty {
                    activitySection(entries)
                }
            } else {
                if !auth.signedIn {
                    // Upstream shows a sign-in group instead of party controls
                    // when signed out (ListenTogetherScreen.kt:487): hosting is
                    // an account act — the party rides the host's YouTube
                    // identity, and a member's presence has to be attributable.
                    signInSection
                }
                landingSection
            }
            if sheet == nil, let message = party.failure ?? party.state.error?.message {
                // Only when nothing is covering it. A sheet is a drawer over the
                // bottom of the screen, and every failure it can produce is already
                // shown inside it — printing the same line down here as well means
                // printing it where it cannot be read.
                Section {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            serverSection
        }
        .formStyle(.grouped)
        .navigationTitle("Listen Together")
        #if os(macOS)
        // A Mac sheet does not swipe away, so the one sheet this screen raises on
        // the Mac needs a visible way out: while a second sheet was stuck over
        // this one (#28) there was nothing left to click. Done dismisses the
        // sheet, or pops the page when this screen is pushed from Settings.
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                // Nothing to dismiss when this is a page of the Settings window.
                if isPresented { Button("Done") { dismiss() } }
            }
        }
        #endif
        .sheet(isPresented: $signInPresented) {
            // The same presentation RootView mounts, moved to the screen that
            // asks for it, so it works inside this sheet, in iOS Settings and
            // in the Mac Settings window alike.
            NavigationStack {
                YtMusicLoginView(
                    onCaptured: { session, done in
                        auth.accept(session) { accepted in
                            if accepted { signInPresented = false }
                            done(accepted)
                        }
                    },
                    onDismiss: { signInPresented = false }
                )
            }
            #if os(macOS)
            .frame(minWidth: 720, minHeight: 640)
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 600)
        #endif
        .task {
            party.syncFromCoordinator()
            // A link that arrived while this screen was closed. A link tap is already
            // an explicit request to join, so it does not stop to ask for a code
            // first — but it still goes through the same confirmation a typed code
            // does.
            if let invite = appModel.pendingPartyInvite {
                appModel.pendingPartyInvite = nil
                arrive(withInvite: invite)
            } else if let codeFromLink, !codeFromLink.isEmpty {
                self.codeFromLink = nil
                arrive(code: codeFromLink)
            }
        }
        .sheet(item: $sheet) { item in
            Group {
                switch item {
                case .create:
                    // Nothing rises on its own once a party is made. The page
                    // underneath has just become a different page — a code, a member
                    // list — and an invite that arrives unasked is a popup, not a
                    // welcome. The invite is one tap away in the code section instead.
                    CreatePartySheet { }
                case .joinCode:
                    JoinPartySheet(initialCode: joining?.code ?? "")
                case .confirm:
                    JoinConfirmSheet(preview: joining, server: joiningServer)
                case .invite:
                    InviteSheet()
                }
            }
            .toastHost()
        }
        #if os(iOS)
        // A second sheet over this one, which iOS stacks without trouble. The Mac
        // gets no sheet modifier here at all — see `serverSection` for why (#28).
        .sheet(isPresented: $serverEditorPresented) {
            NavigationStack { PartyServerEditor() }.toastHost()
        }
        #endif
        .onChange(of: party.pendingPreview?.code) { _, code in
            // The code sheet has looked a party up and handed it back. Both doors in —
            // a typed code and a tapped link — come through the same lookup, so what
            // the listener is asked to agree to is the same picture either way.
            guard let code, let preview = party.pendingPreview else { return }
            joining = preview
            joiningServer = nil
            sheet = .confirm
            _ = code
        }
    }

    // MARK: - Not in a party

    /// Upstream's sign-in group (`listen_together_sign_in_footer`): the row
    /// opens the same sign-in the rest of the app uses, and the landing below
    /// stays visible but inert.
    private var signInSection: some View {
        Section {
            Button {
                signInPresented = true
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sign in")
                            .foregroundStyle(.primary)
                        Text("Not signed in")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "rectangle.portrait.and.arrow.forward")
                }
            }
        } footer: {
            Text("Listening together needs an account, so everyone in the party can see who else is in it.")
        }
    }

    private var landingSection: some View {
        Section {
            ListenTogetherLanding(
                avatarUrl: party.avatarUrl,
                accountName: party.accountName,
                enabled: auth.signedIn && party.hasServer && !party.busy,
                serverMissing: !party.hasServer,
                busy: party.busy,
                onCreate: { sheet = .create },
                onJoin: { sheet = .joinCode },
                onSetUp: {
                    #if os(iOS)
                    serverEditorPresented = true
                    #endif
                }
            )
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - The code

    private var codeSection: some View {
        Section {
            VStack(spacing: 10) {
                Text(party.code)
                    .scaledFont(size: 32, weight: .semibold, design: .monospaced)
                    .tracking(6)
                    .textSelection(.enabled)
                    .padding(.vertical, 8)
                    .accessibilityLabel("Party Code")
                    .accessibilityValue(party.code)
            }
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)

            Button {
                copyCode()
            } label: {
                Label("Copy Code", systemImage: "doc.on.doc")
            }

            ShareLink(
                item: shareText,
                subject: Text("Listen Together"),
                message: Text("Listen with me on BitChord, party code \(party.code)")
            ) {
                Label("Share", systemImage: "square.and.arrow.up")
            }

            // The invite — QR code and link together — raised only when asked
            // for, never automatically once a party is made.
            Button {
                sheet = .invite
            } label: {
                Label("Invite", systemImage: "person.badge.plus")
            }
        } header: {
            Text("Party Code")
        } footer: {
            Text(PartyCopy.codeFooter)
        }
    }

    /// What the Share button sends.
    ///
    /// The link first and the code in words after it, because the link only works for
    /// people who already have the app and the code works for everybody. A party
    /// server's address is not repeated here beyond what the link needs to carry.
    private var shareText: String {
        guard let link = party.inviteLink else { return party.code }
        return "\(link)\n\n" + String(localized: "Listen with me on BitChord, party code \(party.code)")
    }

    private func copyCode() {
        #if os(iOS)
        UIPasteboard.general.string = party.code
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(party.code, forType: .string)
        #endif
        toast.show(String(localized: "Copied \(party.code)"))
    }

    // MARK: - What the party is playing

    private var nowPlayingSection: some View {
        Section("Now Playing") {
            PartyNowPlayingRow(
                title: PartyCopy.nowPlayingTitle(party.state.playback.track),
                detail: PartyCopy.nowPlayingDetail(
                    track: party.state.playback.track,
                    positionMs: party.partyPositionMs,
                    connection: party.state.connection,
                    clockSynced: party.state.clockSynced,
                    roundTripMs: party.state.roundTripMs
                )
            )
        }
    }

    // MARK: - The transport, for everybody

    /**
     * The three controls that move a party, shown as controls and not left to the
     * player alone.
     *
     * Upstream's screen does not carry these — on Android they live in the playback
     * service's own notification and the player drawer, which is the right answer
     * there because that is where a listener already has a hand. Here the player is a
     * window that may be behind something else, so a listener who is looking at the
     * party and cannot see the player has no way to skip.
     *
     * Disabled rather than hidden when the host has taken control, because a control
     * that vanishes is a control somebody reports as broken, and the reason is right
     * there in the footer.
     */
    private var transportSection: some View {
        Section {
            HStack(spacing: 0) {
                PartyTransportButton(
                    systemImage: "backward.end.fill",
                    label: String(localized: "Previous"),
                    enabled: party.state.canControl,
                    action: { party.previous() }
                )
                PartyTransportButton(
                    systemImage: party.state.playback.isPlaying ? "pause.fill" : "play.fill",
                    label: PartyCopy.transportTitle(isPlaying: party.state.playback.isPlaying),
                    enabled: party.state.canControl,
                    prominent: true,
                    action: {
                        if party.state.playback.isPlaying { party.pause() } else { party.play() }
                    }
                )
                PartyTransportButton(
                    systemImage: "forward.end.fill",
                    label: String(localized: "Next"),
                    enabled: party.state.canControl,
                    action: { party.next() }
                )
            }
            .padding(.vertical, 4)
        } footer: {
            if party.state.controlsLocked {
                Text(PartyCopy.transportLockedFooter)
            }
        }
    }

    // MARK: - What is coming

    /**
     * The party's running order, and the one place a song is added to it.
     *
     * The landing page promises "add songs in real time", so this is where that
     * promise is kept — and it is kept *here* rather than in each device's own queue
     * because in a party there is only one queue. A listener who taps "play next"
     * somewhere else is describing a queue that nobody else can see.
     */
    private var queueSection: some View {
        Section {
            ForEach(Array(party.state.queue.items.enumerated()), id: \.element.videoId) { index, track in
                PartyQueueRow(
                    track: track,
                    position: Int(party.state.playback.queueIndex),
                    index: index,
                    isCurrent: party.state.playback.track?.videoId == track.videoId,
                    canControl: party.state.canControl,
                    onPlay: { playNow(track) },
                    onRemove: {
                        party.removeFromPartyQueue(track.videoId)
                        toast.show(String(localized: "Removed from the queue"), kind: .info)
                    }
                )
            }
            if party.state.queue.items.isEmpty {
                Text(PartyCopy.queueEmpty)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } header: {
            let ahead = party.state.queue.items.count - max(0, Int(party.state.playback.queueIndex) + 1)
            Text(PartyCopy.queueHeader(ahead: ahead))
        }
    }

    /// Play this now, for everybody.
    private func playNow(_ track: PartyTrack) {
        guard party.state.canControl else {
            toast.show(String(localized: "Only the host can change the music"), kind: .failure)
            return
        }
        guard party.playInParty(QueueEntry.asPartyTrack(track)) else {
            toast.show(String(localized: "Only the host can change the music"), kind: .failure)
            return
        }
    }

    // MARK: - Who is here

    private var listeningSection: some View {
        Section {
            if party.isHost {
                partySizeRow
                Toggle(isOn: hostOnlyBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(PartyCopy.hostOnlyTitle)
                        Text(PartyCopy.hostOnlySubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            ForEach(party.state.members, id: \.memberId) { member in
                MemberRow(
                    name: member.name,
                    avatarUrl: member.avatarUrl,
                    isYou: party.state.isMe(member: member),
                    isHost: member.isHost,
                    connected: member.connected,
                    canRemove: party.isHost && !member.isHost,
                    onRemove: {
                        party.kick(member.memberId)
                        toast.show(String(localized: "Removed \(member.name)"), kind: .info)
                    }
                )
            }
        } header: {
            Text(PartyCopy.listeningHeader(members: party.state.members.count, maxMembers: Int(party.state.maxMembers)))
        } footer: {
            Text(PartyCopy.listeningFooter(maxMembers: Int(party.state.maxMembers)))
        }
    }

    /// The capacity stepper.
    ///
    /// The floor is `max(2, current members)` rather than a flat 2, because lowering
    /// the size below the number of devices already in the party would be refused by
    /// the server and leave a host tapping a button that does nothing.
    private var partySizeRow: some View {
        let floor = max(2, Int(party.state.members.count))
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Party size")
                Text(PartyCopy.partySizeFooter)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            StepperStep(
                symbol: "minus",
                enabled: Int(party.state.maxMembers) > floor,
                action: { party.setMaxMembers(party.state.maxMembers - 1) }
            )
            Text("\(party.state.maxMembers)")
                .font(.title3.monospacedDigit())
                .frame(minWidth: 28)
                .multilineTextAlignment(.center)
            StepperStep(
                symbol: "plus",
                enabled: party.state.maxMembers < 10,
                action: { party.setMaxMembers(party.state.maxMembers + 1) }
            )
        }
        .padding(.vertical, 3)
    }

    private var hostOnlyBinding: Binding<Bool> {
        Binding(
            get: { party.state.hostOnlyControl },
            set: { party.setHostOnlyControl($0) }
        )
    }

    // MARK: - Leaving

    private var leaveSection: some View {
        Section {
            Button(role: .destructive) {
                Task {
                    await party.leave()
                    toast.show(String(localized: "Left the party"), kind: .info)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Leave the party")
                    Text(PartyCopy.leaveSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - The log

    /// What everybody in the party has done, newest first.
    ///
    /// Capped at what fits and scrollable inside the section rather than given a row
    /// each: a party that ran for three hours has a hundred lines, and a list a
    /// hundred rows long inside a form is a form nobody can get out of.
    private func activitySection(_ entries: [PartyActivity]) -> some View {
        Section {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(entries, id: \.atMs) { entry in
                        Text(PartyFormat.activityLine(entry))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 156)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        } header: {
            Text("Recent activity")
        } footer: {
            Text(PartyCopy.activityFooter)
        }
    }

    // MARK: - The server

    /// The server, tucked last and dressed as what it is: an optional advanced
    /// row rather than a second decision everybody has to make. One line of
    /// status — where this device dials, and whether that address is answering —
    /// instead of the address, the state and a spinner stacked as three rows.
    ///
    /// Nothing here opens on its own: the row waits to be tapped. The Mac still
    /// drills into the editor rather than raising a second sheet (#28), and the
    /// row still locks while in a party, with the footer saying why.
    private var serverSection: some View {
        Section {
            #if os(macOS)
            // A drilldown rather than a second sheet. This screen is itself usually
            // a sheet on the Mac, and a sheet raised over a sheet is what hung
            // AppKit's layout pass on macOS 27.3 (#28): two sheet windows laid out
            // together raised an exception mid-pass and the app trapped, with no
            // control left clickable. One sheet, with the editor pushed as a page
            // inside it, cannot do that — and Cancel, Save and the back button all
            // pop the push, so every way out stays responsive.
            PushLink { PartyServerEditor() } label: { serverRowLabel }
                .disabled(party.inParty || party.busy)
            #else
            Button {
                serverEditorPresented = true
            } label: {
                serverRowLabel
            }
            .disabled(party.inParty || party.busy)
            #endif
        } header: {
            Text("Advanced")
        } footer: {
            // Locked while in a party, and the footer says so rather than the row
            // simply being dead: a control that is greyed for a reason nobody can see
            // is a control people report as broken.
            Text(party.inParty ? PartyCopy.serverLockedFooter : party.hasServer ? PartyCopy.serverFooter : PartyCopy.serverMissingFooter)
                .font(.caption)
        }
    }

    /// The server row's label, shared by the Mac's drilldown link and the iOS button.
    private var serverRowLabel: some View {
        HStack(spacing: 10) {
            Image(systemName: "server.rack")
                .foregroundStyle(.secondary)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Party Server").foregroundStyle(Color.primary)
                    if party.busy {
                        ProgressView().controlSize(.mini)
                    }
                }
                Text(serverStatus)
                    .font(.subheadline)
                    .foregroundStyle(serverStatusTint)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 3)
    }

    /// One line, read left to right: the address this device dials, and whether
    /// it is answering. Truncated in the middle rather than wrapped — a status
    /// that grows to three lines has stopped being a status.
    ///
    /// `ServerConnection` is a Kotlin sealed interface, so in Swift it is a
    /// protocol and each case is a class: the cases are read by casting rather
    /// than by switching. A new case added upstream is silently unnamed here
    /// until a line for it is added, so the casts in `serverStatus` and
    /// `serverStatusTint` are kept together deliberately.
    private var serverStatus: String {
        if party.busy { return String(localized: "Checking…") }
        guard let address = party.configuredServer.nonEmpty else {
            return party.hasServer ? PartyCopy.serverUsingDefault : String(localized: "Not Set Up")
        }
        guard let connection = party.server?.connection else { return address }
        if connection is ServerConnectionCustomOnline { return String(localized: "\(address) · Connected") }
        if connection is ServerConnectionCustomFallback { return String(localized: "\(address) · Unreachable, using the default server") }
        if connection is ServerConnectionOffline { return String(localized: "\(address) · Unreachable") }
        if connection is ServerConnectionChecking { return String(localized: "\(address) · Checking…") }
        return address
    }

    /// The status line's colour carries the state as well, so "unreachable" still
    /// reads red even when the line is truncated down to just the address.
    private var serverStatusTint: Color {
        guard let connection = party.server?.connection else { return .secondary }
        if connection is ServerConnectionCustomFallback { return .red }
        if connection is ServerConnectionOffline { return .red }
        if connection is ServerConnectionCustomOnline { return .accentColor }
        return .secondary
    }

    // MARK: - The join path

    /// A link arrived while this screen was not open.
    ///
    /// The server it names is carried through to the confirmation, because the join
    /// that follows has to go to the same place the preview came from.
    func arrive(withInvite invite: String) {
        guard let parsed = JamInviteLink.shared.parseInvite(value: invite) else { return }
        arrive(code: parsed.code, server: parsed.serverUrl)
    }

    func arrive(code: String, server: String? = nil) {
        joiningServer = server
        Task { await lookUp(code: code) }
    }

    /// Look a party up and put its faces on screen, rather than joining it.
    private func lookUp(code: String) async {
        do {
            let preview = try await party.preview(code: code)
            joining = preview
            sheet = .confirm
        } catch {
            // The message is already in `party.failure`; the sheet shows it where it
            // can be read.
        }
    }
}

// MARK: - The landing

/// What the screen is when there is no party yet: this device's own face, lit
/// from behind in rose, and two doors that are not equals.
///
/// The avatar is the listener's own — their picture when the account has one,
/// their initial when it does not — because a page that offers to start
/// something social should show who is starting it, and the line under it says
/// the name the party will see. The halo behind the face is one blurred circle
/// of rose light rather than a field of shapes: the picture is the subject, and
/// decoration around it would compete with the one element that is actually
/// about them.
///
/// Create is the common case and gets the filled button; Join is for somebody
/// who arrived holding a code, and a bordered button is enough for them. Both
/// stay native buttons, so keyboard focus, VoiceOver and Dynamic Type behave
/// exactly as they do everywhere else in the app.
///
/// The metrics follow the size class: a phone gets a smaller face and tighter
/// margins, and a regular-width window — iPad, or the Mac sheet — gets a larger
/// one inside a column that stops growing at a readable width rather than
/// stretching edge to edge.
private struct ListenTogetherLanding: View {
    let avatarUrl: String?
    let accountName: String
    let enabled: Bool
    let serverMissing: Bool
    let busy: Bool
    let onCreate: () -> Void
    let onJoin: () -> Void
    /// Opens the server editor on iOS. The Mac pushes it instead (#28).
    let onSetUp: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var compact: Bool { horizontalSizeClass == .compact }
    private var avatarSize: CGFloat { compact ? 88 : 96 }

    var body: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: 12)
            RoseHaloAvatar(url: avatarUrl, name: accountName, size: avatarSize)
            if let name = accountName.nonEmpty {
                Spacer().frame(height: 10)
                Text("You’ll show up as \(name)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer().frame(height: compact ? 18 : 24)
            VStack(spacing: 8) {
                Text(PartyCopy.landingTitle)
                    .scaledFont(size: compact ? 26 : 30, weight: .bold)
                    .multilineTextAlignment(.center)
                Text(PartyCopy.landingSubtitle)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer().frame(height: compact ? 22 : 28)
            if serverMissing {
                // Without a server there is one thing to do, so it is the one
                // button, rather than two that cannot be pressed.
                setUpButton
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .disabled(busy)
            } else {
                Button(action: onCreate) {
                    Text(busy ? "Working…" : "Create Party")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(!enabled)
                Spacer().frame(height: 10)
                Button(action: onJoin) {
                    Text("Join Party")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 26)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(!enabled)
            }
        }
        .padding(.horizontal, compact ? 20 : 32)
        .frame(maxWidth: compact ? CGFloat.infinity : 420)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var setUpButton: some View {
        let label = Text("Set Up Server")
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 30)
        #if os(macOS)
        // A form draws its links as plain rows whatever button style they are
        // given, so the capsule is drawn here.
        PushLink { PartyServerEditor() } label: {
            label
                .foregroundStyle(.white)
                .padding(.vertical, 3)
                .background(.tint, in: .capsule)
                .contentShape(.capsule)
        }
        .navigationLinkIndicatorVisibility(.hidden)
        #else
        Button(action: onSetUp) { label }
        #endif
    }
}

/// This device's own face, inside a soft rose halo.
///
/// One blurred circle of rose light behind the picture, breathing slowly, and a
/// short rise into place when the page appears — the welcome. Under Reduce
/// Motion nothing moves at all: the face is simply there and the halo holds
/// still at its resting brightness, because the light is the welcome and the
/// movement is only garnish.
private struct RoseHaloAvatar: View {
    let url: String?
    let name: String
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrived = false
    @State private var breathing = false

    /// A warm rose rather than the app's accent: the halo is meant to read as
    /// light in a room, not as a button.
    private static let rose = Color.accentColor

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Self.rose.opacity(0.55),
                            Self.rose.opacity(0.22),
                            .clear,
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: size * 0.9
                    )
                )
                // Blurred as well as faded out: a radial gradient alone bands
                // visibly on a dark background at this size.
                .blur(radius: size * 0.24)
                .frame(width: size * 1.8, height: size * 1.8)
                .scaleEffect(breathing ? 1.1 : 0.95)
                .opacity(breathing ? 1 : 0.8)
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 3.2).repeatForever(autoreverses: true),
                    value: breathing
                )
            PartyAvatar(url: url, name: name, size: size)
                .overlay { Circle().strokeBorder(.white.opacity(0.35), lineWidth: 2) }
                .shadow(color: Self.rose.opacity(0.4), radius: 14, y: 5)
        }
        .frame(width: size * 1.35, height: size * 1.35)
        .scaleEffect(arrived || reduceMotion ? 1 : 0.75)
        .opacity(arrived || reduceMotion ? 1 : 0)
        .animation(reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 0.85), value: arrived)
        .onAppear { arrived = true }
        .task {
            // The halo starts breathing only once the face has landed, so the
            // two movements never read as one object throbbing. `.task` rather
            // than a detached Task, so leaving the page stops the wait.
            guard !reduceMotion else { return }
            try? await Task.sleep(for: .milliseconds(700))
            breathing = true
        }
        // Decorative: the caption under it carries the name in text.
        .accessibilityHidden(true)
    }
}

// MARK: - The rows

/// What the party is playing, and where its playhead is right now.
///
/// The position is recomputed on a tick rather than read out of the last frame,
/// because *that is the feature*: between server updates each device advances the
/// same anchored position on its own clock, and two devices side by side should show
/// the same number. A value that only moved when a frame arrived would prove nothing.
private struct PartyNowPlayingRow: View {
    /// The song, or the sentence that says there is not one.
    let title: String
    /// The line under it, already written by [PartyCopy].
    ///
    /// One string rather than a set of parts, because the parts are only ever shown
    /// together and a view that assembled them would be a second, untested copy of the
    /// same sentences.
    let detail: String

    @State private var tick = Date()

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "music.note")
                .font(.title3)
                .frame(width: 26)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .lineLimit(1)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .task {
            // Ticked rather than read once, and the tick is what makes the number
            // mean anything: between server updates each device advances the same
            // anchored position on its own clock, and two devices side by side should
            // show the same number. A value that only moved when a frame arrived would
            // prove nothing.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                tick = Date()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(detail)
    }
}

/// One song in the party's running order.
///
/// The row is a button, not a switch, because tapping it means "this one, now, for
/// everybody" — which is the only thing a queue row can mean once there is more than
/// one person listening. The remove button is separate and last, so the row's own tap
/// target is not interrupted by a control that does something else.
private struct PartyQueueRow: View {
    let track: PartyTrack
    let position: Int
    let index: Int
    let isCurrent: Bool
    let canControl: Bool
    let onPlay: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(url: track.thumbnailUrl, data: nil, side: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            Button(action: onPlay) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(track.title.nonEmpty ?? String(localized: "Unknown"))
                            .font(.body)
                            .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                            .lineLimit(1)
                        if isCurrent {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    if let artist = track.artist.nonEmpty {
                        Text(artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canControl)
            if canControl {
                Button(role: .destructive, action: onRemove) {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(track.title.nonEmpty ?? "track") from the queue")
            }
        }
        .padding(.vertical, 2)
    }
}

/// One of the three party-wide transport controls.
private struct PartyTransportButton: View {
    let systemImage: String
    let label: String
    let enabled: Bool
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .scaledFont(size: prominent ? 22 : 18, weight: .semibold)
                Text(label)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
        .accessibilityLabel(label)
    }
}

/// One member of the party, as a row.
///
/// Not private: the same row is the point of the members sheet, and a second,
/// slightly different row there would be a second thing to keep in step with the
/// first.
struct MemberRow: View {
    let name: String
    let avatarUrl: String?
    let isYou: Bool
    let isHost: Bool
    let connected: Bool
    let canRemove: Bool
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            PartyAvatar(url: avatarUrl, name: name, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(name).lineLimit(1)
                    if isYou { PartyBadge(text: String(localized: "You")) }
                }
                if !connected {
                    // Their slot is still held, so this is not "they left" — which is
                    // the difference between a member list that shrinks on its own and
                    // one that does not.
                    Text(PartyCopy.awaySubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if isHost {
                PartyBadge(text: String(localized: "Host"))
            } else if canRemove {
                Button("Remove", action: onRemove)
                    .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        var parts = [name]
        if isYou { parts.append(String(localized: "You")) }
        if isHost { parts.append(String(localized: "Host")) }
        if !connected { parts.append(PartyCopy.awaySubtitle) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Pieces

/// The sheet model. See `ListenTogetherView.sheet` for why it is one value.
enum PartySheetCase: String, Identifiable {
    case create
    case joinCode
    case confirm
    case invite

    var id: String { rawValue }
}

/// One member's face, or their initial.
struct PartyAvatar: View {
    let url: String?
    let name: String
    var size: CGFloat = 32

    var body: some View {
        ZStack {
            Circle().fill(.quaternary)
            if let url, !url.isEmpty {
                AsyncImage(url: URL(string: url)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    initial
                }
            } else {
                initial
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay { Circle().strokeBorder(.separator.opacity(0.4), lineWidth: 0.5) }
        .accessibilityHidden(true)
    }

    private var initial: some View {
        Text(name.trimmingCharacters(in: .whitespaces).first.map(String.init)?.uppercased() ?? "?")
            .scaledFont(size: size * 0.42, weight: .medium)
            .foregroundStyle(.secondary)
    }
}

struct PartyBadge: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
    }
}

struct StepperStep: View {
    let symbol: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
    }
}

/**
 * Every sentence this screen can say, derived from state.
 *
 * ## Why the words are a function and not scattered through the views
 *
 * Because they are the part of a screen that is wrong most easily and least
 * visibly. A view that interpolates its own copy has no single place to ask "what
 * does this say when the party is full", and no way to check the answer without a
 * window — and a window is not available where this is checked, nor in a test, nor
 * in review.
 *
 * So the sentences live here, take the state and return words, and the views do
 * nothing but place them. `scripts/check-party-ui.sh` calls every one of them in
 * every state; the layout check still renders each screen, because "lays out" and
 * "says the right thing" are different failures and both matter.
 */
enum PartyCopy {

    // ---- The party itself ------------------------------------------------

    /// The shareable code, and the reminder that the alphabet is deliberate.
    static let codeFooter: String = String(localized: "Read it out or send it. O and I aren’t used, so an “oh” is always a zero.")

    /// What the party is playing, or that it is not playing anything.
    static func nowPlayingTitle(_ track: PartyTrack?) -> String {
        guard let title = track?.title.nonEmpty else { return String(localized: "Nothing playing yet") }
        return title
    }

    /// The line under the song: what and where, and how well in step this device is.
    static func nowPlayingDetail(
        track: PartyTrack?,
        positionMs: Int64?,
        connection: PartyConnection,
        clockSynced: Bool,
        roundTripMs: Int64
    ) -> String {
        let position = PartyFormat.elapsed(ms: positionMs ?? 0)
        // A `KotlinLong?` is a boxed nullable, so it is unwrapped by hand rather than
        // with `?? 0` — which would try to make an `Int64` out of a `KotlinLong`.
        let duration = PartyFormat.elapsed(ms: track?.durationMs?.int64Value ?? 0)
        var parts: [String] = []
        if let artist = track?.artist.nonEmpty {
            parts.append(artist)
        }
        parts.append("\(position) / \(duration)")
        parts.append(connectionLine(connection: connection, clockSynced: clockSynced, roundTripMs: roundTripMs))
        return parts.joined(separator: " · ")
    }

    /**
     * How well this device is in step with the party.
     *
     * Three states, and they mean three different things. Before a frame has landed
     * there is no party to be out of step with, so it says reconnecting rather than
     * claiming a problem. Live but unmeasured is its own sentence, because the
     * playhead is a guess for those few seconds and saying "in sync" then would be a
     * claim nothing supports.
     */
    static func connectionLine(
        connection: PartyConnection,
        clockSynced: Bool,
        roundTripMs: Int64
    ) -> String {
        if connection != PartyConnection.live { return String(localized: "Reconnecting…") }
        return clockSynced ? String(localized: "In sync · \(roundTripMs) ms round trip") : String(localized: "Measuring the clock…")
    }

    /// How many are listening, out of how many can be.
    static func listeningHeader(members: Int, maxMembers: Int) -> String {
        String(localized: "Listening · \(members) of \(maxMembers)")
    }

    static func listeningFooter(maxMembers: Int) -> String {
        String(localized: "A party holds \(maxMembers) devices. Anyone in it can control the music.")
    }

    /// What a member who is not connected is doing.
    ///
    /// Says their slot is held rather than that they have gone, because the second is
    /// a lie: the server keeps the slot, and a list that shrinks on its own is a list
    /// that adds somebody else's device without asking.
    static let awaySubtitle: String = String(localized: "Away, their slot is held")

    /// The host's own controls.
    static let partySizeFooter: String = String(localized: "Only you can change capacity or remove listeners")
    static let hostOnlyTitle: String = String(localized: "Only I control the music")
    static let hostOnlySubtitle: String = String(localized: "Everyone else listens along and can pause on their own device")

    /// The transport, and why it might be unavailable.
    static let transportLockedFooter = String(localized: "The host has taken control of the music. You can still pause on your own device.")
    static func transportTitle(isPlaying: Bool) -> String {
        isPlaying ? String(localized: "Pause for everyone") : String(localized: "Play for everyone")
    }

    /// Up next.
    static func queueHeader(ahead: Int) -> String {
        ahead > 0 ? String(localized: "Up next · \(ahead)") : String(localized: "Up next")
    }
    static let queueEmpty: String = String(localized: "Nothing queued. Anything you play goes here for everyone.")

    /// The log.
    static let activityFooter: String = String(localized: "This session only · latest first")

    /// Leaving.
    static let leaveSubtitle: String = String(localized: "The others carry on listening")

    // ---- Not in a party ---------------------------------------------------

    static let landingTitle: String = String(localized: "Start a Party")
    static let landingSubtitle: String = String(localized: "Listen with friends, wherever they are. Everyone hears the same song and can add to the queue.")

    // ---- The server -------------------------------------------------------

    static let serverUsingDefault: String = String(localized: "Default server")
    static let serverFooter = String(localized: "Everyone in a party uses the same server.")
    static let serverMissingFooter = String(localized: "This build has no server of its own. Enter the address of one you or a friend runs.")

    /// Why the address is locked, which is not obvious from a greyed row.
    static let serverLockedFooter = String(localized: "You can change this after you leave the party.")

    // ---- The sheets -------------------------------------------------------

    static let createSubtitle = String(localized: "Pick how you’ll show up")
    static let createNicknamePlaceholder = String(localized: "Nickname for this party")
    static let createSizeSubtitle = String(localized: "Choose 2–10 listeners")
    static let joinCodeHint = String(localized: "Six letters or digits")
    static let joinPreviewFooter = String(localized: "People in the party will see your name and profile picture.")
    static let inviteFooter = String(localized: "Anyone with BitChord can open this link. The party server travels with it, so they do not need to have set one up.")

    /// The question the confirm sheet asks.
    ///
    /// Falls back to "this party" rather than to a blank name, because "Join ’s
    /// party?" is worse than not naming them.
    static func joinQuestion(hostName: String) -> String {
        let host = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty ? String(localized: "Join this party?") : String(localized: "Join \(host)’s party?")
    }
}

enum PartyFormat {
    /// `m:ss`, which is what a duration is read as everywhere else in the app.
    static func elapsed(ms: Int64) -> String {
        let total = max(0, ms / 1000)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// The wall-clock time an activity happened, for the log line.
    static func clock(_ atMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(atMs) / 1000)
        return date.formatted(date: .omitted, time: .standard)
    }

    /// One line of the log.
    ///
    /// The server writes the sentence — `Changed the song to "…"`, `Paused playback` —
    /// and it is the only party that knows what it just did, so it is used verbatim.
    /// The action name is the fallback for a frame with no detail, which is what a
    /// control nobody wrote a phrase for arrives as.
    static func activityLine(_ entry: PartyActivity) -> String {
        let what = entry.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return "[\(clock(entry.atMs))] \(entry.by): \(what.isEmpty ? entry.action : what)"
    }
}

extension String {
    /// The string, or nil when it is only whitespace — for subtitles where a blank
    /// row's worth of space is worse than no row.
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
