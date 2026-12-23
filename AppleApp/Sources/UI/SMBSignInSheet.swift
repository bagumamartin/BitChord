import SwiftUI
import Network

/// Connect to an SMB server: address and credential, then share, then folder.
///
/// On iPhone and iPad the server's name is enough: its shares are listed after
/// signing in, and then the folders of the one picked. On Mac the system does
/// the mounting and has no way to list shares without its own window, so the
/// share's name is a field.
///
/// The password is stored in the Keychain under the share record's UUID and
/// nowhere else, by `SMBStore.addDirectShare`.
struct SMBSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast

    @State private var address = ""
    @State private var shareName = ""
    @State private var username = ""
    @State private var password = ""
    @State private var domain = ""
    @State private var showAdvanced = false
    @State private var connectAsGuest = false

    @State private var problem: String?
    @State private var connecting = false
    @State private var discovery = SMBDiscovery()

    #if os(iOS)
    private enum Page: Hashable {
        case shares([String])
        /// Share-relative; empty is the share itself.
        case folder(String)
    }

    @State private var pages: [Page] = []
    /// What the pages are showing. The server is asked through one client,
    /// which is closed with the sheet; the saved share makes its own.
    @State private var target: SMBClientConfig.Address?
    @State private var client: SMBDirectClient?
    #endif

    var body: some View {
        stack
            // Out here, not on the form: a form is gone, as SwiftUI sees it,
            // as soon as a page covers it.
            .task { discovery.start() }
            .onDisappear {
                discovery.stop()
                #if os(iOS)
                use(nil)
                #endif
            }
    }

    @ViewBuilder
    private var stack: some View {
        #if os(iOS)
        NavigationStack(path: $pages) {
            form.navigationDestination(for: Page.self) { page in
                switch page {
                case .shares(let shares): sharePage(shares)
                case .folder(let path): folderPage(path)
                }
            }
        }
        #else
        NavigationStack { form }
        #endif
    }

    private var form: some View {
        Form {
            if !discovery.services.isEmpty {
                Section {
                    ForEach(discovery.services) { service in
                        Button {
                            Task { await choose(service) }
                        } label: {
                            Label(service.name, systemImage: "server.rack")
                        }
                    }
                } header: {
                    Text("Servers on your network")
                }
            }

            Section {
                SettingsField("Address", text: $address, prompt: "smb://server/share", kind: .url)
                #if os(macOS)
                SettingsField("Share", text: $shareName, prompt: String(localized: "Share name"))
                #endif
                if !connectAsGuest {
                    SettingsField("User Name", text: $username, prompt: String(localized: "Optional"))
                    SettingsField("Password", text: $password,
                                  prompt: String(localized: "Optional"),
                                  kind: .secret)
                }
                Toggle("Connect as Guest", isOn: $connectAsGuest)
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    SettingsField("Domain", text: $domain, prompt: String(localized: "Optional"))
                }
            }

            Section {
                Button {
                    Task { await connect() }
                } label: {
                    HStack {
                        Text("Connect")
                        Spacer()
                        if connecting { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(connecting || address.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: {
                problemText
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("Add SMB Share")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #else
        .frame(minWidth: 400, minHeight: 400)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
        }
        .onChange(of: [address, shareName, username, password, domain, "\(connectAsGuest)"]) {
            problem = nil
        }
    }

    @ViewBuilder
    private var problemText: some View {
        if let problem { Text(problem).foregroundStyle(.red) }
    }

    private struct Credential {
        let username, password: String
        let domain: String?
    }

    private var credential: Credential {
        let domain = domain.trimmingCharacters(in: .whitespaces)
        return Credential(
            username: connectAsGuest ? "" : username.trimmingCharacters(in: .whitespaces),
            password: connectAsGuest ? "" : password,
            domain: domain.isEmpty ? nil : domain
        )
    }

    private func choose(_ service: SMBDiscoveredService) async {
        problem = nil
        if let found = await SMBServiceResolver.address(of: service) {
            address = found
        } else {
            problem = SMBError.unreachable.localizedDescription
        }
    }

    private func save(_ address: SMBClientConfig.Address) async {
        connecting = true
        defer { connecting = false }
        let credential = credential
        let error = await SMBStore.shared.addDirectShare(
            address: address, username: credential.username,
            password: credential.password, domain: credential.domain
        )
        if let error {
            problem = error.localizedDescription
            #if os(iOS)
            pages = []
            #endif
        } else {
            toast.show(String(localized: "Share added to your library"), kind: .success)
            dismiss()
        }
    }

    private func connect() async {
        problem = nil
        guard let parsed = SMBClientConfig.parse(address.trimmingCharacters(in: .whitespaces)) else {
            problem = String(localized: "Enter a server address.")
            return
        }
        #if os(macOS)
        let share = parsed.share.isEmpty ? shareName.trimmingCharacters(in: .whitespaces) : parsed.share
        guard !share.isEmpty else {
            problem = String(localized: "Enter the share name.")
            return
        }
        await save(SMBClientConfig.Address(
            host: parsed.host, port: parsed.port, share: share, folder: parsed.folder
        ))
        #else
        if parsed.share.isEmpty {
            await reach(parsed) { client in
                let shares = try await client.listShares()
                if shares.isEmpty {
                    problem = String(localized: "No shares found on this server.")
                } else {
                    pages = [.shares(shares)]
                }
            }
        } else {
            await openShare(parsed)
        }
        #endif
    }

    #if os(iOS)
    /// Signs in to `address` and runs `body`, leaving the reason in `problem`
    /// if either fails.
    private func reach(_ address: SMBClientConfig.Address,
                       _ body: (SMBDirectClient) async throws -> Void) async {
        connecting = true
        problem = nil
        defer { connecting = false }
        let credential = credential
        let client = SMBDirectClient(
            host: address.host, port: address.port, share: address.share,
            username: credential.username, password: credential.password, domain: credential.domain
        )
        use(client)
        target = address
        do {
            try await body(client)
        } catch {
            problem = ((error as? SMBError) ?? .unreachable).localizedDescription
        }
    }

    private func openShare(_ address: SMBClientConfig.Address) async {
        await reach(address) { client in
            _ = try await client.listDirectory(address.folder)
            pages.append(.folder(address.folder))
        }
    }

    private func use(_ next: SMBDirectClient?) {
        if let client { Task { await client.invalidate() } }
        client = next
    }

    private func sharePage(_ shares: [String]) -> some View {
        List {
            Section {
                ForEach(shares, id: \.self) { share in
                    Button {
                        guard let target else { return }
                        Task {
                            await openShare(SMBClientConfig.Address(
                                host: target.host, port: target.port, share: share, folder: ""
                            ))
                        }
                    } label: {
                        Label(share, systemImage: "externaldrive.connected.to.line.below")
                    }
                }
            } footer: {
                problemText
            }
        }
        .disabled(connecting)
        .overlay { if connecting { ProgressView() } }
        .navigationTitle("Shares on this server")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func folderPage(_ path: String) -> some View {
        if let client, let target {
            SMBFolderPage(
                client: client, share: target.share, path: path, saving: connecting,
                onOpen: { pages.append(.folder($0)) },
                onPick: {
                    Task {
                        await save(SMBClientConfig.Address(
                            host: target.host, port: target.port, share: target.share, folder: path
                        ))
                    }
                }
            )
        }
    }
    #endif
}

#if os(iOS)
/// The folders inside one folder of a share, to pick the library's from.
private struct SMBFolderPage: View {
    let client: SMBDirectClient
    let share: String
    let path: String
    let saving: Bool
    let onOpen: (String) -> Void
    let onPick: () -> Void

    @State private var folders: [String]?
    @State private var problem: String?

    var body: some View {
        content
            .navigationTitle(path.isEmpty ? share : Self.name(path))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("Use This Folder", action: onPick)
                            .disabled(folders == nil)
                    }
                }
            }
            .disabled(saving)
            .task { if folders == nil { await load() } }
    }

    @ViewBuilder
    private var content: some View {
        if let folders {
            if folders.isEmpty {
                ContentUnavailableView("No Folders", systemImage: "folder",
                                       description: Text("No subfolders here."))
            } else {
                List(folders, id: \.self) { folder in
                    Button { onOpen(folder) } label: {
                        HStack {
                            Label(Self.name(folder), systemImage: "folder")
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        } else if let problem {
            ContentUnavailableView {
                Label(Self.name(path.isEmpty ? share : path), systemImage: "exclamationmark.triangle")
            } description: {
                Text(problem)
            } actions: {
                Button("Try Again") { Task { await load() } }
            }
        } else {
            ProgressView()
        }
    }

    private static func name(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    private func load() async {
        problem = nil
        do {
            folders = try await client.listDirectory(path)
                .filter(\.isDirectory)
                .map(\.path)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        } catch {
            problem = ((error as? SMBError) ?? .unreachable).localizedDescription
        }
    }
}
#endif

// MARK: - Bonjour discovery

/// One server announcing itself as `_smb._tcp`.
struct SMBDiscoveredService: Identifiable, Equatable {
    let name: String
    let domain: String
    var id: String { "\(name).\(domain)" }
}

/// Lists the SMB servers on the local network while the sheet is open.
@Observable
final class SMBDiscovery {
    private(set) var services: [SMBDiscoveredService] = []
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: nil), using: NWParameters())
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            // One server is found once per network interface.
            let found = Set(results.compactMap { result -> [String]? in
                guard case .service(let name, _, let domain, _) = result.endpoint else { return nil }
                return [name, domain]
            })
            self?.services = found
                .map { SMBDiscoveredService(name: $0[0], domain: $0[1]) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        services = []
    }
}

/// Asks a server found by name for its address: "Living Room NAS" is what it
/// is called, not where it is.
@MainActor
final class SMBServiceResolver: NSObject, @preconcurrency NetServiceDelegate {
    private var answer: CheckedContinuation<String?, Never>?

    static func address(of service: SMBDiscoveredService) async -> String? {
        let resolver = SMBServiceResolver()
        let net = NetService(domain: service.domain, type: "_smb._tcp.", name: service.name)
        net.delegate = resolver
        let address = await withCheckedContinuation { continuation in
            resolver.answer = continuation
            net.resolve(withTimeout: 5)
        }
        net.stop()
        // `delegate` is weak, and nothing else holds the resolver.
        withExtendedLifetime(resolver) {}
        return address
    }

    private func finish(_ address: String?) {
        answer?.resume(returning: address)
        answer = nil
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard var host = sender.hostName else { return finish(nil) }
        if host.hasSuffix(".") { host.removeLast() }
        let port = sender.port
        finish(port > 0 && port != Int(SMBClientConfig.defaultPort) ? "\(host):\(port)" : host)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        finish(nil)
    }
}
