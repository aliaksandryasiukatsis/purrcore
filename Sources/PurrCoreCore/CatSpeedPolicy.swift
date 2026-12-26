import Foundation

public enum PetMotionState: Equatable, Sendable {
    case running, resting, pausedReduceMotion, pausedDisabled, staticPet

    public var allowsReactions: Bool { self == .running || self == .resting }
}

public enum CatSpeedPolicy {
    public static func motionState(
        animationEnabled: Bool, reduceMotion: Bool, ignoreReduceMotion: Bool,
        isResting: Bool, frameCount: Int
    ) -> PetMotionState {
        // A sticker cannot start running, even if the user overrides Reduce Motion.
        guard frameCount > 1 else { return .staticPet }
        guard animationEnabled else { return .pausedDisabled }
        guard shouldAnimate(animationEnabled: animationEnabled, reduceMotion: reduceMotion,
                            ignoreReduceMotion: ignoreReduceMotion, isResting: false)
        else { return .pausedReduceMotion }
        return isResting ? .resting : .running
    }

    public static let idleRestThresholdPercent: Double = 3.0
    public static let idleWakeThresholdPercent: Double = 3.5
    public static let idleRestDelaySeconds: TimeInterval = 30.0
    public static let restingFrameIndex: Int = 2

    public static func shouldAnimate(
        animationEnabled: Bool,
        reduceMotion: Bool,
        ignoreReduceMotion: Bool,
        isResting: Bool
    ) -> Bool {
        animationEnabled && (!reduceMotion || ignoreReduceMotion) && !isResting
    }

    public static func frameInterval(cpuPercent: Double) -> TimeInterval {
        let normalizedLoad = min(max(cpuPercent, 0), 100) / 100
        return 0.20 - 0.12 * normalizedLoad
    }

    public static func evaluateRestState(
        cpuPercent: Double,
        idleSince: Date?,
        now: Date,
        currentlyResting: Bool,
        restWhenIdleEnabled: Bool
    ) -> (resting: Bool, updatedIdleSince: Date?) {
        guard restWhenIdleEnabled else {
            return (false, nil)
        }
        let clamped = min(max(cpuPercent, 0), 100)
        if currentlyResting {
            if clamped >= idleWakeThresholdPercent {
                return (false, nil)
            }
            return (true, idleSince ?? now)
        }
        if clamped < idleRestThresholdPercent {
            let start = idleSince ?? now
            if now.timeIntervalSince(start) >= idleRestDelaySeconds {
                return (true, start)
            }
            return (false, start)
        }
        return (false, nil)
    }
}
