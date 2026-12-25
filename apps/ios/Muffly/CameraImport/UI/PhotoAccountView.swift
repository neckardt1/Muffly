import SwiftUI
import UIKit
import UserNotifications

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
                    Text("Codex uses small previews to shortlist photos worth editing. Only those RAWs, including maybes, upload with their metadata.")
                    Text("Codex judges the finished darktable edits. Automatic picks go to Photos. The rest are skipped or saved on this iPhone for your review.")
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
                if account.userID != nil { NotificationPermissionSection(account: account) }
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

private struct NotificationPermissionSection: View {
    let account: PhotoAccount
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var status: UNAuthorizationStatus?
    @State private var requesting = false
    @State private var failed = false

    var body: some View {
        Section("Notifications") {
            if let status {
                LabeledContent("Permission", value: description(for: status))
                Text("This iPhone can alert you once per import when photos are ready for your review. If iOS pauses Muffly or you force quit, reopen the app to finish.")
                if PushDevice.configured {
                    Text("You can also get morning practice reminders and alerts for finished edits.")
                }
                if status == .notDetermined {
                    Button("Enable notifications") {
                        requesting = true
                        Task { await requestPermission() }
                    }
                    .disabled(requesting)
                    if failed { Text("Couldn’t request permission. Try again.") }
                } else {
                    if PushDevice.configured && status != .denied {
                        if let detail = PushDevice.shared.status { Text(detail).font(.footnote) }
                        Button("Retry registration") { Task { await PushDevice.shared.connect(account) } }
                    }
                    Button("Notification settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            openURL(url)
                        }
                    }
                }
            } else {
                ProgressView("Checking permission")
            }
        }
        .task(id: phase) {
            if phase == .active {
                status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            }
        }
    }

    private func requestPermission() async {
        defer { requesting = false }
        let center = UNUserNotificationCenter.current()
        failed = false
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            failed = true
        }
        status = await center.notificationSettings().authorizationStatus
        await PushDevice.shared.connect(account)
    }

    private func description(for status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized: "Allowed"
        case .denied: "Off"
        case .provisional: "Quiet delivery"
        case .ephemeral: "Temporary"
        case .notDetermined: "Not requested"
        @unknown default: "Unknown"
        }
    }
}
