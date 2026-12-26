import XCTest
@testable import PurrCoreCore

final class CatSpeedPolicyTests: XCTestCase {
    func testMotionStateAcrossAllCombinations() {
        for mask in 0..<32 {
            let enabled = mask & 1 != 0, reduced = mask & 2 != 0, override = mask & 4 != 0
            let resting = mask & 8 != 0, single = mask & 16 != 0
            let state = CatSpeedPolicy.motionState(animationEnabled: enabled, reduceMotion: reduced,
                ignoreReduceMotion: override, isResting: resting, frameCount: single ? 1 : 8)
            let expected: PetMotionState
            switch (single, enabled, reduced, override, resting) {
            case (true, _, _, _, _): expected = .staticPet
            case (_, false, _, _, _): expected = .pausedDisabled
            case (_, _, true, false, _): expected = .pausedReduceMotion
            case (_, _, _, _, true): expected = .resting
            default: expected = .running
            }
            XCTAssertEqual(state, expected, "mask: \(mask)")
            XCTAssertEqual(state.allowsReactions, !single && enabled && (!reduced || override))
        }
    }

    func testCatRunsFasterAsCPUUsageRises() {
        XCTAssertEqual(CatSpeedPolicy.frameInterval(cpuPercent: 0), 0.20, accuracy: 0.0001)
        XCTAssertEqual(CatSpeedPolicy.frameInterval(cpuPercent: 20), 0.176, accuracy: 0.0001)
        XCTAssertEqual(CatSpeedPolicy.frameInterval(cpuPercent: 50), 0.14, accuracy: 0.0001)
        XCTAssertEqual(CatSpeedPolicy.frameInterval(cpuPercent: 90), 0.092, accuracy: 0.0001)
    }

    func testCPUValueIsClampedBeforeSelectingSpeed() {
        XCTAssertEqual(CatSpeedPolicy.frameInterval(cpuPercent: -50), 0.20, accuracy: 0.0001)
        XCTAssertEqual(CatSpeedPolicy.frameInterval(cpuPercent: 400), 0.08, accuracy: 0.0001)
    }

    func testShouldAnimateRespectsAndOptionallyOverridesReduceMotion() {
        XCTAssertTrue(CatSpeedPolicy.shouldAnimate(animationEnabled: true, reduceMotion: false, ignoreReduceMotion: false, isResting: false))
        XCTAssertFalse(CatSpeedPolicy.shouldAnimate(animationEnabled: true, reduceMotion: true, ignoreReduceMotion: false, isResting: false))
        XCTAssertTrue(CatSpeedPolicy.shouldAnimate(animationEnabled: true, reduceMotion: true, ignoreReduceMotion: true, isResting: false))
        XCTAssertFalse(CatSpeedPolicy.shouldAnimate(animationEnabled: false, reduceMotion: true, ignoreReduceMotion: true, isResting: false))
        XCTAssertFalse(CatSpeedPolicy.shouldAnimate(animationEnabled: true, reduceMotion: true, ignoreReduceMotion: true, isResting: true))
    }
}
