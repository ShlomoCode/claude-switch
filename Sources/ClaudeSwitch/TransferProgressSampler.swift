import Foundation

struct TransferProgressSampler {
    private var last: (phase: History.Progress.Phase, instant: ContinuousClock.Instant)?

    mutating func shouldPublish(_ progress: History.Progress, at instant: ContinuousClock.Instant = .now) -> Bool {
        if let last, last.phase == progress.phase, last.instant.duration(to: instant) < .milliseconds(200) {
            return false
        }
        last = (progress.phase, instant)
        return true
    }
}
