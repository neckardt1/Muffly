import SwiftUI

struct PhotoAccountView: View {
    let account: PhotoAccount
    var photoContext = false
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                if photoContext {
                    Section("Private photo uploads") {
                        Text("Dot compares small previews across each import. Only the RAWs chosen for editing upload with their metadata.")
                        Text("Dot reviews the finished edits. Automatic picks go to Photos. You can inspect other suggestions on this iPhone.")
                    }
                }
                if photoContext && account.userID == nil && FileManager.default.fileExists(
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
                        Text("Your private data, downloads and saved work stay associated with this account.")
                        if PushDevice.configured {
                            Text("If you sign out offline, sign back in with this account when online to finish removing remote alerts.")
                        }
                    }
                } else {
                    Section("Use your Muffly account") {
                        TextField("Email", text: $email)
                            .keyboardType(.emailAddress)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password).textContentType(.password)
                        Button(photoContext ? "Sign in and allow photo uploads" : "Sign in") { submit() }
                            .disabled(address.isEmpty || password.isEmpty)
                    }
                }
                if busy { ProgressView() }
                if let error { Text(error).foregroundStyle(.orange) }
                Section { PermissionsLink(account: account) }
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
                    await PushDevice.shared.disconnect(account)
                    try await account.signOut()
                }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
