import SwiftUI
import XCTest
@testable import Folbi

final class BannerMotionPolicyTests: XCTestCase {
    func testStandardMotionEnablesSlideTransitionAndAnimation() {
        let policy = BannerMotionPolicy.resolve(reduceMotion: false)
        XCTAssertTrue(policy.animatesTransition)
        XCTAssertTrue(policy.slidesVertically)
        XCTAssertNotNil(policy.animation)
    }

    func testReduceMotionDisablesSlideTransitionAndAnimation() {
        let policy = BannerMotionPolicy.resolve(reduceMotion: true)
        XCTAssertFalse(policy.animatesTransition)
        XCTAssertFalse(policy.slidesVertically)
        XCTAssertNil(policy.animation)
    }
}
