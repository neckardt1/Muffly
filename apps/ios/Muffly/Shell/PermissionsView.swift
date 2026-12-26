#if canImport(AlarmKit)
import AlarmKit
#endif
import Photos
import SwiftUI
import UIKit
import UserNotifications

struct PermissionsLink: View {
    let account: PhotoAccount

    var body: some View {
        NavigationLink {
            PermissionsView(account: account).id(account.userID)
        } label: {
            Label("Permissions & diagnostics", systemImage: "checkmark.shield")
        }
    }
}

private struct PermissionsView: View {
    let account: PhotoAccount
    @Environment(ShellStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var settings: UNNotificationSettings?
    @State private var requesting = false
    @State private var failed = false
    @State private var localResult: String?
    private let push = PushDevice.shared

    var body: some View {
        Form {
            if let settings {
                notifications(settings)
                delivery(settings.authorizationStatus)
            } else {
                ProgressView("Checking notifications")
            }
            Section {
                LabeledContent("Add to Photos", value: photos)
                #if canImport(AlarmKit)
                if #available(iOS 26.0, *) {
                    LabeledContent("Alarms", value: alarms)
                }
                #endif
                Button("Open iPhone settings") { open(UIApplication.openSettingsURLString) }
            } header: {
                Text("Other permissions")
            } footer: {
                Text("Muffly asks for USB camera access during import and Home access when you set up sunrise lights.")
            }
            LabeledContent("Muffly", value: build)
        }
        .navigationTitle("Permissions & diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: phase) {
            if phase == .active {
                settings = await UNUserNotificationCenter.current().notificationSettings()
            }
        }
    }

    private func notifications(_ settings: UNNotificationSettings) -> some View {
        let status = settings.authorizationStatus
        return Section("Notifications") {
            LabeledContent("iOS permission", value: status.permissionLabel)
            if status == .notDetermined || status == .provisional {
                Button("Enable notifications") {
                    requesting = true
                    Task { await requestPermission() }
                }
                .disabled(requesting)
                if failed {
                    Text("Couldn’t request permission. Try again.")
                } else if status == .notDetermined {
                    Text("Ask iOS for permission here first. You can change it later in Settings.").font(.footnote)
                }
            }
            if status != .notDetermined {
                if status.canNotify && settings.alertSetting == .disabled {
                    Text("Alerts are turned off in iOS.").font(.footnote)
                }
                Button("Open notification settings") { open(UIApplication.openNotificationSettingsURLString) }
            }
            if account.userID != nil {
                Toggle("Dot alerts and app icon badges", isOn: Binding(
                    get: { store.alertsEnabled },
                    set: { store.allowAlerts($0, account: account) }
                ))
                if PushDevice.configured && push.syncPending(for: account.userID) {
                    Text("Server sync pending. Previous alerts may still arrive. Reopen Muffly online to retry.")
                        .font(.footnote)
                }
            }
            if status.canNotify {
                Button("Test local alert") {
                    Task {
                        do {
                            try await push.testLocal()
                            localResult = "Asked iOS to show a banner on this iPhone."
                        } catch {
                            localResult = "Couldn’t schedule the local alert."
                        }
                    }
                }
                if let localResult { Text(localResult).font(.footnote) }
            }
        }
    }

    private func delivery(_ status: UNAuthorizationStatus) -> some View {
        Section("Remote notifications") {
            LabeledContent("Build configuration", value: PushDevice.configured ?
                           (PushDevice.production ? "Production" : "Sandbox") : "Local only")
            if PushDevice.configured {
                LabeledContent("Apple push (APNs)", value: UIApplication.shared.isRegisteredForRemoteNotifications
                               ? "Registered" : "Not registered")
                if let owner = account.userID, status.canNotify {
                    switch push.registration {
                    case .idle: Text("Muffly hasn’t registered this iPhone.")
                    case .requesting: Text("Waiting for Apple registration…")
                    case .syncing: Text("Registering with Muffly…")
                    case .registered: Text("Registered with Muffly.")
                    case .failed(let detail): Text(detail)
                    }
                    Button("Retry registration") { Task { await push.connect(account) } }
                    if PushDevice.production {
                        Button("Test push alert") { Task { await push.testPush(for: owner) } }
                            .disabled(!push.canTestPush(for: owner) || push.test.state == .sending)
                        Group {
                            if !store.alertsEnabled {
                                Text("Turn on Dot alerts to test delivery.")
                            } else {
                                switch push.test.state {
                                case .idle: Text("Sends one alert to this iPhone. Allow up to a minute.")
                                case .sending: Text("Requesting an alert…")
                                case .queued: Text("Queued. Keep Muffly open or tap the alert to confirm receipt.")
                                case .received: Text("Push received on this iPhone.")
                                case .failed(let detail): Text(detail)
                                }
                            }
                        }.font(.footnote)
                    }
                } else {
                    Text(account.userID == nil ? "Sign in to register this iPhone." :
                            "Allow notifications to register this iPhone.").font(.footnote)
                }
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
        settings = await center.notificationSettings()
        await push.connect(account)
        await store.refresh(account)
    }

    private func open(_ address: String) {
        if let url = URL(string: address) { openURL(url) }
    }

    private var build: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
        let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        return "\(version) (\(number))"
    }

    private var photos: String {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized: "Allowed"
        case .limited: "Limited"
        case .notDetermined: "Not requested"
        case .denied: "Denied"
        case .restricted: "Restricted"
        @unknown default: "Unknown"
        }
    }

    #if canImport(AlarmKit)
    @available(iOS 26.0, *)
    private var alarms: String {
        switch AlarmManager.shared.authorizationState {
        case .authorized: "Allowed"
        case .notDetermined: "Not requested"
        case .denied: "Denied"
        @unknown default: "Unknown"
        }
    }
    #endif
}
