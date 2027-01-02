import SwiftUI

extension LabExperiment {
    static let photoPipeline = LabExperiment(
        id: "photos.pipeline", revision: "flow-v2",
        heading: "Photo import",
        question: "Which import would you trust?",
        task: "Try 12 sample RAWs. Simulate a lost connection, retry two stalled edits, lock your picks and reconnect.",
        variants: [
            .init(id: "iris", title: "Proof"),
            .init(id: "cedar", title: "Strata"),
            .init(id: "wave", title: "Rollcall"),
            .init(id: "dispatch", title: "Dispatch")
        ]
    ) { id in
        switch id {
        case "iris": PhotosIris()
        case "cedar": PhotosCedar()
        case "wave": PhotosWave()
        case "dispatch": PhotosDispatch()
        default: ContentUnavailableView("Unknown trial", systemImage: "photo")
        }
    }
}
