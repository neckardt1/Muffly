import SwiftUI

struct PhotoAccountView: View {
    let account: PhotoAccount
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Private uploads") {
                    Text("During imports, Muffly sends small previews to the server so Codex can rank shots and choose automatic keepers.")
                    Text("Muffly uploads the original RAW with its metadata for automatic picks and suggestions you keep. Darktable edits them and Codex reviews the edits.")
                }
                if account.userID == nil && FileManager.default.fileExists(
                    atPath: URL.applicationSupportDirectory.appendingPathComponent("imports.sqlite").path
                ) {
                    Section("Upgrading from on-device imports") {
                        Text("Choose DCIM again after signing in. Each account starts with a new history, so older shots on the card may be uploaded and saved again.")
                    }
                }
                if let email = account.email {
                    Section {
                        Label(email, systemImage: "person.crop.circle")
                        Button("Sign out on this iPhone", role: .destructive) { submit() }
                    } footer: {
                        Text("Sign back in with this account to resume queued imports.")
                    }
                } else {
                    Section("Use your Neckardt Apps account") {
                        TextField("Email", text: $email)
                            .keyboardType(.emailAddress)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password).textContentType(.password)
                        Button("Sign in and allow uploads") { submit() }
                            .disabled(address.isEmpty || password.isEmpty)
                    }
                }
                if busy { ProgressView() }
                if let error { Text(error).foregroundStyle(.orange) }
            }
            .disabled(busy)
            .navigationTitle("Muffly account")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func submit() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                if account.userID == nil {
                    try await account.signIn(email: address, password: password)
                    password = ""
                } else {
                    try await account.signOut()
                }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
