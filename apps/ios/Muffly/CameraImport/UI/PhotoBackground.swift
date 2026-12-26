import BackgroundTasks
import UIKit

/// File transfers have their own system session. Ask for additional runtime
/// for the status checks, selected RAW handoff and PhotoKit save between them.
@MainActor
enum PhotoBackground {
    private static let identifier = "com.neckardt.Muffly.photo-processing"
    private static var processing: BGTask?
    private static var grace = UIBackgroundTaskIdentifier.invalid

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                processing = task
                task.expirationHandler = {
                    Task { @MainActor in
                        guard processing === task else { return }
                        processing = nil
                        task.setTaskCompleted(success: false)
                    }
                }
                Task { @MainActor in
                    schedule()
                    let model = ImportModel.shared
                    await model.finishSavedWork()
                    guard processing === task else { return }
                    processing = nil
                    if UIApplication.shared.isProtectedDataAvailable && !model.reviewsPending { cancel() }
                    task.setTaskCompleted(success: model.error == nil)
                }
            }
        }
    }

    static func schedule() {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        try? BGTaskScheduler.shared.submit(request)
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }

    static func continueBriefly() {
        guard grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "Photo import") {
            Task { @MainActor in endGrace() }
        }
    }

    static func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }
}
