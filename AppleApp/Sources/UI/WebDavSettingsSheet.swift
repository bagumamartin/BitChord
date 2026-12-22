import SwiftUI
import BitChordShared

/// Set up a WebDAV share: where it is, who to be on it, and whether that works.
///
/// Upstream's WebDAV editor, and its order: the address, the account, then a button
/// that proves both before anything is saved. Testing before saving is the whole point
/// of the button — a share that is saved and wrong is a library that reads as empty,
/// and "empty" sends people looking for the wrong problem.
///
/// ## Why the password field starts empty
///
/// A settings form that renders a stored secret puts a credential in every
/// screenshot, screen recording and bug report taken of it. The field starts blank
/// and says so, and leaving it blank keeps what is stored — writing the empty string
/// back would forget the credential because nobody typed it.
struct WebDavSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast

    @State private var url: String
    @State private var username: String
    @State private var password = ""
    /// Why the last test failed, or nil when the last test worked.
    @State private var problem: String?
    @State private var testing = false
    /// Whether the last thing that happened was a successful test, so the address can
    /// say so rather than leaving the listener to assume.
    @State private var tested = false

    @MainActor init() {
        let store = WebDavStore.shared
        _url = State(initialValue: store.url)
        _username = State(initialValue: store.username)
    }

    var body: some View {
        Form {
            Section {
                SettingsField("Address", text: $url, prompt: "https://cloud.example.com/dav", kind: .url)
                SettingsField("Username", text: $username, prompt: String(localized: "Optional"))
                SettingsField("Password", text: $password,
                              prompt: WebDavStore.shared.hasPassword ? String(localized: "Saved") : String(localized: "Optional"),
                              kind: .secret)
            }

            Section {
                Button {
                    Task { await test() }
                } label: {
                    HStack {
                        Text("Test Connection")
                        Spacer()
                        if testing { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(testing || url.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: {
                if let problem {
                    Text(problem).foregroundStyle(.red)
                } else if tested {
                    Label("Connected", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }

            if WebDavStore.shared.isConfigured {
                Section {
                    Button("Disconnect", role: .destructive) {
                        WebDavStore.shared.forget()
                        dismiss()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("WebDAV")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        // Anything typed invalidates the last answer. Testing a share and then
        // changing the address must not leave a green tick next to the new one.
        .onChange(of: url) { _, _ in tested = false; problem = nil }
        .onChange(of: username) { _, _ in tested = false; problem = nil }
    }

    private func test() async {
        testing = true
        problem = nil
        tested = false
        let answer = await WebDavStore.shared.test(
            url: url.trimmingCharacters(in: .whitespaces),
            username: username.trimmingCharacters(in: .whitespaces),
            // A blank field means "whatever is stored", which is also what the test
            // has to mean: testing a share's *stored* credentials is the only test
            // worth running once one has been saved.
            password: password.isEmpty ? nil : password
        )
        testing = false
        if let answer {
            problem = answer
        } else {
            tested = true
        }
    }

    private func save() {
        let trimmedUrl = url.trimmingCharacters(in: .whitespaces)
        WebDavStore.shared.save(
            url: trimmedUrl,
            username: username.trimmingCharacters(in: .whitespaces),
            password: password.isEmpty ? nil : password
        )
        // The stored address is the normalized one — a scheme added, trailing slashes
        // trimmed — so the field is re-read rather than left showing what was typed.
        // Otherwise the screen and the settings disagree until it is reopened.
        url = WebDavStore.shared.url
        toast.show(String(localized: "WebDAV is now in your library"), kind: .success)
        dismiss()
    }
}
