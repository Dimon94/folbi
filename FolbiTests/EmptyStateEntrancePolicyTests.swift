import XCTest
@testable import Folbi

final class EmptyStateEntrancePolicyTests: XCTestCase {
    func testEntryAnimationPlaysOnceAndReduceMotionConsumesEntry() {
        var animatedEntry = EmptyStateEntrancePolicy()
        XCTAssertTrue(animatedEntry.consumeEntry(reduceMotion: false))
        XCTAssertFalse(animatedEntry.consumeEntry(reduceMotion: false))

        var reducedMotionEntry = EmptyStateEntrancePolicy()
        XCTAssertFalse(reducedMotionEntry.consumeEntry(reduceMotion: true))
        XCTAssertFalse(reducedMotionEntry.consumeEntry(reduceMotion: false))
    }
}
