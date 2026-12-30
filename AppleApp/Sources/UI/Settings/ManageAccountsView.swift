import SwiftUI
#if os(iOS)
import UIKit
#endif
import BitChordShared

/// Saved Google accounts on this device, with confirmed local removal,
/// channel-list refresh, and add-account.
///
/// Reached from Settings ▸ Accounts. Removal is local only — the
/// Google account itself is untouched, and other devices that adopted a shared
/// session keep theirs — so the confirmation says what actually happens rather
/// than implying the account is deleted somewhere.
struct ManageAccountsView: View {
    @Environment(AuthController.self) private var auth
    let addAccount: () -> Void

    @State private var accountPendingRemoval: AccountSummary?
    @State private var showingRemoveConfirm = false
    @State private var showingSignOutConfirm = false
    @State private var isRefreshing = false

    private var accounts: [AccountSummary] {
        auth.accounts
    }

    var body: some View {
        Form {
            // MARK: - Saved Accounts
            Section {
                if accounts.isEmpty {
                    ContentUnavailableView(
                        "No Saved Accounts",
                        systemImage: "person.crop.circle.badge.xmark",
                        description: Text("Sign in to add a Google account.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(accounts) { account in
                        accountRow(account)
                            .contextMenu {
                                Button("Remove from This Device", role: .destructive) {
                                    accountPendingRemoval = account
                                    showingRemoveConfirm = true
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    accountPendingRemoval = account
                                    showingRemoveConfirm = true
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                    }
                }
            }

            // MARK: - Actions
            Section {
                Button {
                    Task { await refreshChannels() }
                } label: {
                    Label {
                        Text("Refresh Channels")
                    } icon: {
                        if isRefreshing || auth.isRefreshingChannels {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .foregroundStyle(Color.accentColor)
                }
                .disabled(isRefreshing || auth.isRefreshingChannels || !auth.signedIn)

                Button {
                    addAccount()
                } label: {
                    Label("Add Account…", systemImage: "person.badge.plus")
                        .foregroundStyle(Color.accentColor)
                }
            }

            if auth.signedIn {
                Section {
                    // On the dialog's own button, so it opens beside it.
                    Button("Sign Out", role: .destructive) { showingSignOutConfirm = true }
                        .confirmationDialog(
                            "Sign Out of YouTube Music?",
                            isPresented: $showingSignOutConfirm,
                            titleVisibility: .visible
                        ) {
                            Button("Sign Out", role: .destructive, action: auth.signOut)
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This also removes the sign-in from iCloud Keychain. Devices that already adopted it may remain signed in.")
                        }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Manage Accounts")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .confirmationDialog(
            "Remove Account",
            isPresented: $showingRemoveConfirm,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let account = accountPendingRemoval {
                    auth.removeAccount(accountId: account.id)
                }
                accountPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) {
                accountPendingRemoval = nil
            }
        } message: {
            if let account = accountPendingRemoval {
                Text("\(account.displayName) is removed from this device only.")
            }
        }
    }

    // MARK: - Subviews

    private func accountRow(_ account: AccountSummary) -> some View {
        let isActive = auth.listeningAs?.id == account.id

        return HStack(spacing: 14) {
            Avatar(
                url: account.activeProfile?.avatar ?? account.profiles.first?.avatar,
                name: account.displayName,
                side: 44
            )
            .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(account.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    if isActive {
                        Image(systemName: "checkmark")
                            .scaledFont(size: 13, weight: .semibold)
                            .foregroundStyle(Color.accentColor)
                            .accessibilityLabel("In use")
                    }
                }
                if !account.email.isEmpty {
                    Text(account.email)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                }
                if !account.profiles.isEmpty {
                    Text("\(account.profiles.count) channels")
                        .scaledFont(size: 11)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if let profile = account.activeProfile ?? account.profiles.first {
                auth.select(accountId: account.id, profileId: profile.id)
                #if os(iOS)
                Haptics.play(.tap)
                #endif
            }
        }
    }

    private func refreshChannels() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await auth.refreshChannels()
    }
}
