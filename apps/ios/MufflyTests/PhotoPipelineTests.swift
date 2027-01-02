import Foundation
import Testing
@testable import Muffly

@MainActor
struct PhotoPipelineTests {
    @Test func eachImportHasItsOwnVoiceTargetWithinOneDecision() throws {
        let matches = CameraDecision.allCases.filter { $0.contractID == "photos.pipeline" }
        #expect(matches.count == 1)
        let trial = try #require(matches.first)
        #expect(trial.revision == "flow-v2")
        #expect(trial.variants.map(\.id) == ["iris", "cedar", "wave", "dispatch"])
        #expect(Set(trial.variants.map(trial.title)).count == 4)

        for option in trial.variants {
            let comment = PilotReply(.comment, variant: option, note: "Check the receipt",
                                     live: false, decision: trial)
            let stored = try JSONDecoder().decode(PilotReply.self, from: JSONEncoder().encode(comment))
            #expect(trial.contains(stored))
            #expect(!CameraDecision.inspection.contains(stored))
            #expect(stored.detail["decision"] as? String == "photos.pipeline")
            #expect(stored.detail["variant"] as? String == option.id)
            #expect(stored.detail["comment_on"] as? String == option.id)
            #expect(stored.title.contains(trial.title(option)))
        }
    }
}
