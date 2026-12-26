import SwiftUI
import UIKit
import UserNotifications

struct PhotoAccountView: View {
    let account: PhotoAccount
    var photoContext = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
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
                if account.userID != nil { NotificationPermissionSection(account: account) }
                if !photoContext {
                    Section {
                        Button("iPhone settings", systemImage: "gear") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    } header: {
                        Text("Device permissions")
                    } footer: {
                        Text("Muffly asks for relevant feature permissions when you use them.")
                    }
                }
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
                Text("Dot can send alerts about new messages and photo reviews. Reopen Muffly to finish if iOS pauses an import.")
                if PushDevice.configured {
                    if PushDevice.shared.syncPending(for: account.userID) {
                        Text("Server sync pending. Previous alerts may still arrive.")
                    }
                    Text("Remote delivery also needs Muffly’s notification service. Registration alone doesn’t verify delivery.")
                }
                if !PushDevice.configured {
                    LabeledContent("Remote delivery", value: "Not available in this build")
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
