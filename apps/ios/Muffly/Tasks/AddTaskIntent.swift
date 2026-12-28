import AppIntents
import Foundation

struct AddTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Task"
    static let description = IntentDescription("Add one task to your private Muffly Inbox. This saves text without scheduling a reminder.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Task", description: "The task title, including any timing words the person said.",
               requestValueDialog: "What task would you like to add?")
    var task: String

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$task) to my private inbox")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let account = ImportModel.shared.account
        account.restoreIfUnlocked()
        do {
            let saved = try await TaskCapture.add(task, owner: account.userID) { owner, name, args in
                try await AccountAPI(account: account, owner: owner).rpc(name, args)
            }
            return .result(dialog: "Added \(saved) to your private Muffly inbox.")
        } catch let error as TaskCapture.Failure {
            throw error
        } catch PhotoAccount.Failure.expired {
            throw TaskCapture.Failure.signedOut
        } catch let error as AccountAPI.HTTPError where error.status == 401 {
            throw TaskCapture.Failure.signedOut
        } catch {
            throw TaskCapture.Failure.unconfirmed
        }
    }
}

#if MUFFLY_SIRI_AI
// Gate only the conformance the tool macro would add. The shortcut still
// needs the same intent on systems older than the developer preview.
@available(iOS 27.3, *)
extension AddTaskIntent: ToolIntent {}
#endif

struct MufflyShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AddTaskIntent(), phrases: [
            "Add a task to \(.applicationName)",
            "Add a task in \(.applicationName)",
            "New task in \(.applicationName)"
        ], shortTitle: "Add Task", systemImageName: "checklist")
    }
}
