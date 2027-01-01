#if DEBUG
import Foundation
import Testing
@testable import Muffly

struct CameraCandidateTests {
    @Test func overlappingAcknowledgementsExpireAndChangingPathsInvalidateRates() {
        var rate = ConfirmedUploads()
        rate.received(1_000, start: 4, end: 6, startedOn: 0, finishedOn: 0)
        rate.received(2_000, start: 1, end: 7, startedOn: 0, finishedOn: 0)
        #expect(rate.perSecond(route: 0, at: 7) == 500)
        #expect(rate.perSecond(route: 1, at: 7) == nil)
        rate.received(800, start: 4, end: 8, startedOn: 0, finishedOn: 1)
        #expect(rate.bytes == 3_800 && rate.perSecond(route: 1, at: 8) == nil)
        rate.received(1_000, start: 8, end: 8.1, startedOn: 1, finishedOn: 1)
        #expect(rate.perSecond(route: 1, at: 9) == nil)
        rate.received(1_000, start: 8, end: 10, startedOn: 1, finishedOn: 1)
        #expect(rate.perSecond(route: 1, at: 10) == 1_000)
        #expect(rate.perSecond(route: 1, at: 71) == nil)
    }

    @Test func oneBurstSupportsManyRawCandidatesAndAnIndependentFinalKeepCount() throws {
        let parent = UUID()
        let mb: Int64 = 1024 * 1024
        let sizes: [Int64] = [50, 51, 64, 65, 96, 128, 129]
        let frames = sizes.enumerated().map { slot, size in
            CameraInventory.Frame(parent: parent, slot: slot, source: "\(slot)", bytes: size * mb,
                                  sha256: "digest\(slot)", local: URL(filePath: "/fixture/\(slot).dng"),
                                  curation: .pending, edit: nil, edition: nil, exported: nil)
        }
        let inventory = CameraInventory(owner: UUID(), batch: UUID(), expected: frames.count, frames: frames)
        var rate = ConfirmedUploads()
        rate.received(25_000_000, start: 0, end: 10, startedOn: 3, finishedOn: 3) // 20 Mbps
        let catalog = UUID()
        func request(_ slots: [Int], owner: UUID? = nil, batch: UUID? = nil) -> CameraInventory.CandidateRequest {
            .init(owner: owner ?? inventory.owner, batch: batch ?? inventory.batch, catalog: catalog,
                  frames: slots.map { .init(parent: parent, slot: $0) })
        }
        let requested = request(Array(0..<6))
        let slow = try #require(inventory.candidateCost(requested, catalog: catalog, throughput: rate, route: 3, now: 10))
        #expect(slow.originals == 6 && slow.uploadBytes == 454 * mb && slow.objects == 15)
        #expect(slow.seconds == Double(454 * mb) / 2_500_000)
        #expect(!slow.fits(.measured(maxSeconds: 60), availableRAWBytes: 500 * mb, renderBudget: 6))
        let stale = try #require(inventory.candidateCost(requested, catalog: catalog, throughput: rate, route: 3, now: 72))
        #expect(stale.seconds == nil)
        #expect(!stale.fits(.measured(maxSeconds: 600), availableRAWBytes: 500 * mb, renderBudget: 6))
        #expect(stale.fits(.explicit(maxBytes: 454 * mb), availableRAWBytes: 500 * mb, renderBudget: 6))
        #expect(!stale.fits(.explicit(maxBytes: 454 * mb), availableRAWBytes: 453 * mb, renderBudget: 6))
        #expect(!stale.fits(.explicit(maxBytes: 454 * mb), availableRAWBytes: 500 * mb, renderBudget: 5))
        rate.received(1_250_000_000, start: 100, end: 110, startedOn: 3, finishedOn: 3) // Synthetic 1 Gbps
        let fast = try #require(inventory.candidateCost(requested, catalog: catalog, throughput: rate, route: 3, now: 110))
        #expect(fast.fits(.measured(maxSeconds: 60), availableRAWBytes: 500 * mb, renderBudget: 6))
        #expect(inventory.candidateCost(requested, catalog: UUID(), throughput: rate, route: 3, now: 110) == nil)
        for bad in [request([6]), request([9]), request([]), request([1, 1]),
                    request([1], owner: UUID()), request([1], batch: UUID())] {
            #expect(inventory.candidateCost(bad, catalog: catalog, throughput: rate, route: 3, now: 110) == nil)
        }
    }
}
#endif
