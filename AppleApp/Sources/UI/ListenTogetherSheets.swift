import SwiftUI
import BitChordShared
import CoreImage
import CoreImage.CIFilterBuiltins
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Name and size, asked once, before a party exists.
///
/// Both are changeable afterwards from the party's own page — this is not the only
/// chance to set them — but they are the two things somebody starting a party tends
/// to have an opinion about, and asking here costs one sheet rather than a trip into
/// settings after the fact.
struct CreatePartySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast
    @Environment(PartyStore.self) private var party
    @Environment(AuthController.self) private var auth

    /// Told once the party exists, so the page behind can put its invite up over a
    /// page that has visibly become something else.
    var onCreated: () -> Void

    @State private var nickname = ""
    @State private var maxMembers = 5

    /// Whether the form can be sent. Extracted because the same gate guards the
    /// toolbar button and the prominent action at the foot of the form, and two
    /// copies of a gate are a gate that will drift.
    private var canCreate: Bool {
        !party.busy && party.hasServer && auth.signedIn
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        PartyAvatar(url: party.avatarUrl, name: nickname, size: 40)
                        TextField(PartyCopy.createNicknamePlaceholder, text: $nickname)
                            .textFieldStyle(.plain)
                            .accessibilityLabel("Nickname")
                            .onChange(of: nickname) { _, value in
                                // Bounded on the way in, not on the way out: the name
                                // is sent to every other device and rendered in a row
                                // on each of them.
                                let trimmed = String(value.prefix(48))
                                if trimmed != value { nickname = trimmed }
                            }
                            .onSubmit {
                                guard canCreate else { return }
                                Task { await create() }
                            }
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text(PartyCopy.createSubtitle)
                } footer: {
                    // Only when it is actually overriding something. A hint that is
                    // always on screen is a hint nobody reads by the third party.
                    if nickname.isEmpty, !party.accountName.isEmpty {
                        Text("You will show up as \(party.accountName).")
                    }
                }

                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Party size")
                            Text(PartyCopy.createSizeSubtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        StepperStep(symbol: "minus", enabled: maxMembers > 2) {
                            maxMembers -= 1
                        }
                        .accessibilityLabel("Decrease party size")
                        Text("\(maxMembers)")
                            .font(.title3.monospacedDigit())
                            .frame(minWidth: 32)
                            .multilineTextAlignment(.center)
                            .accessibilityLabel("\(maxMembers) listeners")
                        StepperStep(symbol: "plus", enabled: maxMembers < 10) {
                            maxMembers += 1
                        }
                        .accessibilityLabel("Increase party size")
                    }
                }

                // The action lives at the foot of the form as well as in the toolbar:
                // on a sheet this tall the toolbar is a reach, and the thumb is
                // already at the bottom. Same gate, same call — one place to change.
                Section {
                    Button {
                        Task { await create() }
                    } label: {
                        HStack(spacing: 8) {
                            if party.busy {
                                ProgressView().controlSize(.small)
                            }
                            Text(party.busy ? "Creating…" : "Create party")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .clipShape(Capsule())
                    .disabled(!canCreate)
                    .accessibilityHint("Starts a new party with this nickname and size")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Create a party")
            // `navigationSubtitle` is iOS 26. Below that the subtitle is a section
            // header instead of chrome that is only sometimes there — a sheet whose
            // explanation vanishes on an older release is worse than one that always
            // explains itself the same way.
            .modifier(PartySheetSubtitle(text: PartyCopy.createSubtitle))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(party.busy ? "Creating…" : "Create") {
                        Task { await create() }
                    }
                    // Upstream's sheet gate: hosting rides the host's account,
                    // so a signed-out create is refused at the button
                    // (ListenTogetherScreen.kt:369).
                    .disabled(!canCreate)
                }
            }
            .onAppear {
                if nickname.isEmpty { nickname = party.nickname }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460)
        #endif
    }

    private func create() async {
        do {
            try await party.create(nickname: nickname, autoplay: true)
            // The party is already made by the time a size could have travelled with
            // the request, so it goes as a control rather than being pretended into
            // the create. A fresh party is one device, so the floor is never in the way.
            if maxMembers != 5 { party.setMaxMembers(Int32(maxMembers)) }
            dismiss()
            onCreated()
            toast.show("Party \(party.code) created")
        } catch {
            // The message is in `party.failure`, shown below the form.
        }
    }
}

/// Six characters, and the button that looks them up.
///
/// Looking up rather than joining: what this sheet hands back is a party to
/// *consider*, and [JoinConfirmSheet] is where the slot is actually taken.
struct JoinPartySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PartyStore.self) private var party
    @Environment(AuthController.self) private var auth

    @State private var code: String
    @State private var looked = false

    init(initialCode: String = "") {
        _code = State(initialValue: initialCode)
    }

    /// Whether the code is complete enough to look up. Six cells, six characters.
    private var canLookUp: Bool {
        !party.busy && code.count >= 6 && auth.signedIn && party.hasServer
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PartyCodeField(code: $code) {
                        guard canLookUp else { return }
                        Task { await lookUp() }
                    }
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                } header: {
                    // The hint lives here rather than only in the title bar, so it is
                    // on screen on every release. `PartySheetSubtitle` moves it up to
                    // the bar where the platform can spare the space.
                    Text(PartyCopy.joinCodeHint)
                }

                if let message = party.failure {
                    Section {
                        Label {
                            Text(message)
                                .font(.callout)
                        } icon: {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(.red)
                        }
                        .foregroundStyle(.red)
                        .accessibilityLabel("Error: \(message)")
                    }
                }

                Section {
                    Button {
                        Task { await lookUp() }
                    } label: {
                        HStack(spacing: 8) {
                            if party.busy {
                                ProgressView().controlSize(.small)
                            }
                            Text(party.busy ? "Looking up…" : "Find party")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .clipShape(Capsule())
                    .disabled(!canLookUp)
                    .accessibilityHint("Looks up the party with this code without joining it")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Join a party")
            .modifier(PartySheetSubtitle(text: PartyCopy.joinCodeHint))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460)
        #endif
    }

    private func lookUp() async {
        guard code.count >= 6, !party.busy else { return }
        looked = true
        do {
            let preview = try await party.preview(code: code)
            party.pendingPreview = preview
            dismiss()
        } catch {
            // Shown in the sheet, where it can be read.
        }
        _ = looked
    }
}

/// The last step before a device slot is committed: who is in there, and a way out
/// that is not the back button.
struct JoinConfirmSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PartyStore.self) private var party
    @Environment(AuthController.self) private var auth

    let preview: PartyPreview?
    let server: String?

    @State private var nickname = ""

    /// Whether the join can proceed. The same gate guards both the toolbar and the
    /// prominent action, so they cannot drift apart.
    private var canJoin: Bool {
        !party.busy && preview?.isFull != true && party.hasServer && auth.signedIn
    }

    var body: some View {
        NavigationStack {
            Form {
                // Who is already in the party, before the field that adds to it:
                // the faces answer "who would I be joining" before the keyboard
                // asks "what should we call you".
                if let preview {
                    Section {
                        HStack(spacing: 12) {
                            MemberAvatarStack(
                                members: preview.members.map {
                                    (name: $0.displayName, avatar: $0.avatarUrl)
                                },
                                total: Int(preview.memberCount)
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title(for: preview))
                                    .font(.headline)
                                if preview.memberCount > 0 {
                                    Text(PartyCopy.listeningHeader(
                                        members: Int(preview.memberCount),
                                        maxMembers: Int(preview.maxMembers)
                                    ))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 4)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(title(for: preview)), \(preview.memberCount) of \(preview.maxMembers) listening")
                    }
                    if preview.isFull {
                        Section {
                            Label("This party is full", systemImage: "person.2.slash")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let server, !server.isEmpty {
                        Section {
                            LabeledContent("Server") {
                                Text(server).lineLimit(1).truncationMode(.middle)
                            }
                        } footer: {
                            Text("This invite points at somebody else’s party server, so joining switches this device to it.")
                        }
                    }
                }

                Section {
                    HStack(spacing: 12) {
                        PartyAvatar(url: party.avatarUrl, name: nickname, size: 40)
                        TextField(PartyCopy.createNicknamePlaceholder, text: $nickname)
                            .textFieldStyle(.plain)
                            .accessibilityLabel("Nickname")
                            .onSubmit {
                                guard canJoin else { return }
                                Task { await join() }
                            }
                    }
                } footer: {
                    Text(PartyCopy.joinPreviewFooter)
                }

                if let message = party.failure {
                    Section {
                        Label {
                            Text(message)
                                .font(.callout)
                        } icon: {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(.red)
                        }
                        .foregroundStyle(.red)
                        .accessibilityLabel("Error: \(message)")
                    }
                }

                Section {
                    Button {
                        Task { await join() }
                    } label: {
                        HStack(spacing: 8) {
                            if party.busy {
                                ProgressView().controlSize(.small)
                            }
                            Text(party.busy ? "Joining…" : "Join party")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .clipShape(Capsule())
                    .disabled(!canJoin)
                    .accessibilityHint("Takes a slot in this party")

                    Button("Not now", role: .cancel) { dismiss() }
                        .frame(maxWidth: .infinity)
                        .accessibilityHint("Closes this sheet without joining")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Join")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                if nickname.isEmpty { nickname = party.nickname }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460)
        #endif
    }

    private func title(for preview: PartyPreview) -> String {
        PartyCopy.joinQuestion(hostName: preview.hostName)
    }

    private func join() async {
        guard let preview else { return }
        do {
            if let server, !server.isEmpty {
                // The server named on the invite always wins, whether this device is
                // idle or already in a party: it is the one place the party the preview
                // came from is actually known. Already being in a party then means a
                // switch, which keeps this device where it is if the new party turns
                // it away.
                party.setConfiguredServer(server)
            }
            try await party.join(code: preview.code, nickname: nickname)
            dismiss()
        } catch {
            // Shown in the sheet, where it can be read.
        }
    }
}

/// A link and a square, for getting somebody else in.
struct InviteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast
    @Environment(PartyStore.self) private var party

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 16) {
                        if let link = party.inviteLink {
                            PartyQRCode.view(for: link)
                                .frame(width: 180, height: 180)
                                .background(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(.background)
                                        .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                                )
                                .padding(8)
                                .accessibilityLabel("QR code for the party invite")
                        }
                        VStack(spacing: 4) {
                            Text(party.code)
                                .font(.title2.monospaced().weight(.semibold))
                                .tracking(3)
                                .textSelection(.enabled)
                                .accessibilityLabel("Party code")
                                .accessibilityValue(party.code)
                            Text("Read it out, or let them scan")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }

                Section {
                    if let link = party.inviteLink {
                        ShareLink(
                            item: link,
                            subject: Text("Listen together"),
                            message: Text("Listen with me on BitChord — party code \(party.code)")
                        ) {
                            Label("Share invite", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity, minHeight: 30)
                                .font(.headline)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .clipShape(Capsule())
                    }
                    Button {
                        copyCode()
                    } label: {
                        Label("Copy code", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .font(.headline)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .clipShape(Capsule())
                } footer: {
                    // The link opens the app directly. It also carries the party
                    // server, so the people it reaches do not have to have configured
                    // a server of their own to find the party — which is the whole
                    // reason it is a `bitchord://` link rather than just the code.
                    Text(PartyCopy.inviteFooter)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Invite")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460)
        #endif
    }

    private func copyCode() {
        #if os(iOS)
        UIPasteboard.general.string = party.code
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(party.code, forType: .string)
        #endif
        toast.show("Copied \(party.code)")
    }
}

/// The party server, typed once.
///
/// A row and a sheet rather than a field sitting open on the page. An address is
/// typed once and then never again, and a field left on screen has to explain itself
/// continuously: what the button beside it applies to, why it greys out, what becomes
/// of a half-typed address when the page is scrolled away from. Behind a row there is
/// nothing half-typed to explain.
///
/// Presentation differs by platform, and the difference is the point. iOS raises
/// this as a sheet over the party screen, wrapped in a navigation stack at the sheet
/// site. The Mac pushes it onto the stack the party screen already sits in: a second
/// sheet over the Listen Together sheet is what hung AppKit's layout pass on
/// macOS 27.3 (#28), so there the editor is a page inside the one sheet, and Cancel,
/// Save and the back button all pop it. This view therefore carries no navigation
/// stack of its own.
struct PartyServerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast
    @Environment(PartyStore.self) private var party

    @State private var address = ""
    @State private var testing = false
    @State private var result: String?
    @State private var reached = false
    /// The address as it stood when the last test ran. A result for an address that
    /// has since been edited describes a server that is no longer on screen, so it
    /// is cleared rather than left sitting there.
    @State private var testedAddress: String?
    @State private var confirmingRemove = false

    /// The address as it will be sent: trimmed, because a trailing space is the most
    /// common way a correct address becomes a wrong one.
    private var trimmedAddress: String {
        address.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the address on screen has changed since the last test ran.
    private var testIsStale: Bool {
        guard let testedAddress else { return false }
        return testedAddress != trimmedAddress
    }

    /// Whether the field can be tested: something to test, and nothing wrong with it.
    private var canTest: Bool {
        !testing && !trimmedAddress.isEmpty && party.serverProblem(address) == nil
    }

    /// Whether a stored custom server can be removed. Not while in a party: the
    /// address is locked then, and removing it under a live membership would leave
    /// this device holding a token for a server it no longer talks to.
    private var canRemove: Bool {
        !party.configuredServer.isEmpty && !party.inParty && !party.busy
    }

    var body: some View {
        // No navigation stack of its own: iOS wraps this in one at the sheet site,
        // and the Mac pushes it onto the stack the party screen already sits in.
        Form {
            Section {
                // No autocapitalisation and no correction, on both platforms: an
                // address is not English, and a keyboard that helpfully "fixes" it
                // turns a server that works into one that does not.
                TextField("https://your-server.com", text: $address)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .accessibilityLabel("Party server address")
                    .onSubmit {
                        guard canTest else { return }
                        Task { await test() }
                    }
                    .onChange(of: address) { _, _ in
                        // Stale-test cancellation: the moment the address stops
                        // matching what was tested, the result is withdrawn. A green
                        // "Answered in 42 ms" under a half-typed replacement would be
                        // a claim about a server that is not the one on screen.
                        if testIsStale {
                            result = nil
                            reached = false
                            testedAddress = nil
                        }
                    }
            } header: {
                Text("Party server")
            } footer: {
                if let problem = party.serverProblem(address) {
                    Text(problem).foregroundStyle(.red)
                } else if trimmedAddress.isEmpty {
                    Text("Leave this empty to use the default server.")
                } else {
                    Text("Everyone in a party has to be pointed at the same server, and it has to be one somebody is running.")
                }
            }

            Section {
                Button {
                    Task { await test() }
                } label: {
                    HStack(spacing: 8) {
                        if testing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.subheadline)
                        }
                        Text(testing ? "Testing…" : "Test connection")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .clipShape(Capsule())
                .disabled(!canTest)
                .accessibilityHint("Checks whether this address answers, without saving it")
            } footer: {
                if let result {
                    // Under the address rather than in a toast, because the
                    // interesting case is the one nobody is watching for: a server
                    // that answered when it was saved and has since gone quiet.
                    Label {
                        Text(result)
                    } icon: {
                        Image(systemName: reached ? "checkmark.circle.fill" : "xmark.circle.fill")
                    }
                    .foregroundStyle(reached ? Color.accentColor : Color.red)
                    .accessibilityLabel(result)
                } else {
                    Text("A party server is a deployment somebody has to run. This app does not ship one.")
                }
            }

            // Remove is a separate, confirmed act and only offered when there is
            // something stored to remove and no live party depending on it. A
            // destructive action that appears beside the field it undoes is a
            // destructive action somebody hits by reaching for Save.
            if canRemove {
                Section {
                    Button(role: .destructive) {
                        confirmingRemove = true
                    } label: {
                        Label("Remove custom server", systemImage: "trash")
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .font(.headline)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .clipShape(Capsule())
                } footer: {
                    Text("Currently using \(party.configuredServer)")
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Party server")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(party.serverProblem(address) != nil)
            }
        }
        .confirmationDialog(
            "Remove custom server?",
            isPresented: $confirmingRemove,
            titleVisibility: .visible
        ) {
            Button("Remove server", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the saved address from this device. You can add it again later.")
        }
        .onAppear { address = party.configuredServer }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 500)
        #endif
    }

    /// Probe the draft without persisting it or changing an active party.
    private func test() async {
        let target = trimmedAddress
        guard canTest,
              let valid = ServerUrl.shared.parseAndNormalize(raw: target) as? ServerUrlValidationResultValid,
              let base = URL(string: valid.normalizedUrl) else { return }
        testing = true
        testedAddress = target
        result = nil
        reached = false
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); testing = false }
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let (bytes, response) = try await session.bytes(from: base.appendingPathComponent("healthz"))
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            var body = Data()
            for try await byte in bytes {
                guard body.count < 65536 else { throw URLError(.dataLengthExceedsMaximum) }
                body.append(byte)
            }
            struct Health: Decodable { let ok: Bool }
            guard try JSONDecoder().decode(Health.self, from: body).ok else { throw URLError(.badServerResponse) }
            guard testedAddress == target, trimmedAddress == target else { return }
            reached = true
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            result = "Answered in \(elapsed) ms."
        } catch {
            guard testedAddress == target, trimmedAddress == target else { return }
            result = "Couldn’t verify this party server. Check the address and try again."
        }
    }

    private func save() {
        // Validated here as well as at the button: a gate that only exists on the
        // button is a gate that a keyboard shortcut walks straight past.
        guard !party.inParty, !party.busy, party.serverProblem(trimmedAddress) == nil else { return }
        party.setConfiguredServer(trimmedAddress)
        dismiss()
        Task {
            await party.resolveServer()
            toast.show("Party server saved")
        }
    }

    private func remove() {
        guard canRemove else { return }
        party.setConfiguredServer("")
        address = ""
        result = nil
        reached = false
        testedAddress = nil
        dismiss()
        Task {
            await party.resolveServer()
            toast.show("Custom server removed", kind: .info)
        }
    }
}

// MARK: - The landing page

/// A sheet's one-line explanation, placed as high as the platform allows.
///
/// `navigationSubtitle` is the right place for it and only exists from iOS 26, so
/// below that it becomes a section header above the form. Not omitted: a sheet that
/// asks for a nickname with no hint as to what a nickname is *for* is the one people
/// fill with their email address, and a sheet that only appears correct on the newest
/// OS is a sheet that is wrong on the oldest supported one.
private struct PartySheetSubtitle: ViewModifier {
    let text: String

    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.navigationSubtitle(text)
        } else {
            content
        }
    }
}

/// The party code, entered as six cells rather than one box.
///
/// A code that gets read out loud and typed in by somebody else is a sequence of
/// characters, not a word. Six cells say so without a hint line: they show how many
/// are wanted, which one is being typed, and how far in the reading has got.
///
/// One text field underneath, not six. Six fields means six focus targets to hand
/// along on every keystroke and back again on every backspace, and a pasted code that
/// lands entirely in the first one. So the real field is invisible and the cells are
/// only ever a picture of what it holds.
struct PartyCodeField: View {
    @Binding var code: String
    var onSubmit: () -> Void

    @FocusState private var focused: Bool
    @State private var caretOn = false

    private let length = 6

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                ForEach(0..<length, id: \.self) { index in
                    cell(at: index)
                }
            }
            TextField("", text: $code)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
                .focused($focused)
                .opacity(0.001)
                .accessibilityLabel("Party code")
                .onChange(of: code) { _, value in
                    // Normalised on the way in rather than on the way out: the cells
                    // are a picture of the field, and a lowercase letter in a cell
                    // looks like a cell showing something other than what will be sent.
                    let cleaned = String(
                        value.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(length)
                    )
                    if cleaned != value {
                        code = cleaned
                        return
                    }
                    if cleaned.count == length { onSubmit() }
                }
                .onSubmit(onSubmit)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            focused = true
            caretOn = true
        }
    }

    private func cell(at index: Int) -> some View {
        // Only ever one cell, and only while the keyboard is up: a ring left lit on a
        // field nobody is typing into reads as something being wrong with it.
        let isNext = focused && index == min(code.count, length - 1)
        return RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(.quaternary.opacity(0.5))
            .frame(height: 52)
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isNext ? Color.accentColor : Color.secondary.opacity(0.35),
                        lineWidth: isNext ? 1.5 : 1
                    )
            }
            .overlay {
                if index < code.count {
                    Text(String(code[code.index(code.startIndex, offsetBy: index)]))
                        .font(.title2)
                } else if isNext {
                    // A caret, and only in the empty cell being typed into — once there
                    // is a character to show, the character already answers "where am
                    // I".
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor)
                        .frame(width: 2, height: 22)
                        .opacity(caretOn ? 1 : 0.15)
                        .animation(
                            focused && !reduceMotion
                                ? .easeInOut(duration: 0.6).repeatForever(autoreverses: true)
                                : .default,
                            value: caretOn
                        )
                }
            }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
}

/// The faces already in a party, overlapped, with a count for the rest.
///
/// Three and a number rather than all of them: the row has to stay the same width at
/// two members and at ten, and past three faces nobody is identifying anyone — they
/// are reading "a few people", which the number says better.
struct MemberAvatarStack: View {
    /// Name and face, as plain values.
    ///
    /// A tuple rather than the Kotlin `PartyPreviewMember`, because a SwiftUI `ForEach`
    /// over Kotlin objects has no stable identity — they are value types that arrive
    /// fresh on every frame, and keying on one re-creates the whole row each time.
    let members: [(name: String, avatar: String?)]
    let total: Int
    var faceSize: CGFloat = 44
    var shown = 3

    var body: some View {
        HStack(spacing: -12) {
            ForEach(Array(members.prefix(shown).enumerated()), id: \.offset) { _, member in
                PartyAvatar(
                    url: member.avatar,
                    name: member.name,
                    size: faceSize
                )
                .overlay { Circle().strokeBorder(.background, lineWidth: 2) }
            }
            let extra = max(0, total - min(shown, members.count))
            if extra > 0 {
                ZStack {
                    Circle().fill(Color.accentColor)
                    Text("+\(extra)")
                        .scaledFont(size: faceSize * 0.34, weight: .semibold)
                        .foregroundStyle(.white)
                }
                .frame(width: faceSize, height: faceSize)
                .overlay { Circle().strokeBorder(.background, lineWidth: 2) }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(total) in this party")
    }
}

/// A party code as a QR code.
///
/// Rendered on demand and cached, because generating one is not free and this view is
/// redrawn on every party frame. Error correction at `M` rather than `H`: the code is
/// on screen in the same room as the phone, and `H` would cost a third of the dots for
/// damage nobody is going to do to it.
enum PartyQRCode {
    private static let context = CIContext()
    private static let cache = NSCache<NSString, PartyQRImage>()

    #if os(iOS)
    typealias PartyQRImage = UIImage
    #else
    typealias PartyQRImage = NSImage
    #endif

    /// Both platforms, because the caller should not have to care and because
    /// `.interpolation(.none)` is the whole point — a QR code scaled with smoothing
    /// has soft edges, and a soft edge is a code some scanners will not read.
    #if os(iOS)
    static func view(for text: String) -> some View {
        Group {
            if let image = image(for: text) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                // A missing QR code is not a reason to show nothing at all: the code
                // is still below it in text, and that is the part somebody can read
                // out loud across a room.
                EmptyView()
            }
        }
    }
    #else
    static func view(for text: String) -> some View {
        Group {
            if let image = image(for: text) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                EmptyView()
            }
        }
    }
    #endif

    static func image(for text: String) -> PartyQRImage? {
        if let cached = cache.object(forKey: text as NSString) { return cached }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        #if os(iOS)
        let image = UIImage(cgImage: cg)
        #else
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
        cache.setObject(image, forKey: text as NSString)
        return image
    }
}
