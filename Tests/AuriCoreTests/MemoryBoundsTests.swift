import XCTest
@testable import AuriCore

final class MemoryBoundsTests: XCTestCase {
    /// Counts live instances, standing in for a retained audio buffer.
    private final class Payload: @unchecked Sendable {
        private static let lock = NSLock()
        private static var count = 0
        static var live: Int { lock.withLock { count } }

        let id: Int
        init(_ id: Int) {
            self.id = id
            Self.lock.withLock { Self.count += 1 }
        }
        deinit { Self.lock.withLock { Self.count -= 1 } }
    }

    /// Bounded model check of the real mailbox: `offer` and `take` are atomic, so
    /// every possible thread interleaving is some sequence of these two steps.
    /// Runs all of them up to depth 14 and checks the memory bound, that there is
    /// never a second consumer, and that no value is ever stranded.
    func testEveryInterleavingHoldsAtMostOneValueAndNeverStrandsIt() {
        let depth = 14
        for schedule in 0..<(1 << depth) {
            let mailbox = LatestValueMailbox<Payload>()
            var consumers = 0
            var offered = 0
            var lastTaken = 0

            func consumerStep() {
                if let value = mailbox.take() {
                    lastTaken = value.id
                } else {
                    consumers -= 1
                }
            }

            for step in 0..<depth {
                if schedule & (1 << step) == 0 {
                    offered += 1
                    if mailbox.offer(Payload(offered)) { consumers += 1 }
                } else if consumers > 0 {
                    consumerStep()
                }
                guard Payload.live <= 1, consumers <= 1, lastTaken == offered || consumers == 1 else {
                    return XCTFail("Invariant broken: schedule \(schedule), step \(step)")
                }
            }

            while consumers > 0 { consumerStep() }
            guard lastTaken == offered, Payload.live == 0 else {
                return XCTFail("Newest value lost: schedule \(schedule)")
            }
        }
    }

    /// The bug this type exists for: the audio side keeps producing while the
    /// main thread is stuck. Before, all 1,000 payloads would be alive here.
    @MainActor
    func testStalledMainActorRetainsOnlyTheNewestValue() async {
        let mailbox = LatestValueMailbox<Payload>()
        var delivered: [Int] = []

        // No suspension point in this loop, so the main actor can't consume.
        for id in 1...1_000 {
            mailbox.post(Payload(id)) { delivered.append($0.id) }
        }
        XCTAssertEqual(Payload.live, 1)
        XCTAssertEqual(mailbox.replacedCount, 999)

        for _ in 0..<1_000 where delivered.isEmpty { await Task.yield() }
        XCTAssertEqual(delivered, [1_000])
        XCTAssertEqual(Payload.live, 0)
    }

    func testFootprintIsReadableAndUnderTheLimit() {
        XCTAssertGreaterThan(MemoryFuse.footprintBytes(), 0)
        XCTAssertFalse(MemoryFuse.isBlown)
    }
}
