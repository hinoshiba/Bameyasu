import Foundation

struct FocusCountdown {
    static let duration = 50 * 60

    private(set) var deadline: ContinuousClock.Instant?
    private(set) var secondsRemaining = duration

    var isRunning: Bool { deadline != nil }
    var fraction: Double { Double(secondsRemaining) / Double(Self.duration) }

    var label: String {
        String(format: "%02d:%02d", secondsRemaining / 60, secondsRemaining % 60)
    }

    mutating func toggle(at now: ContinuousClock.Instant) {
        if isRunning {
            self = FocusCountdown()
        } else {
            deadline = now.advanced(by: .seconds(Self.duration))
        }
    }

    /// Measure elapsed time, including sleep, independently of changes to
    /// the system date. Wake on the original boundaries even after a late tick.
    @discardableResult
    mutating func refresh(at now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard let deadline else { return nil }
        guard now < deadline else {
            self = FocusCountdown()
            return nil
        }
        let remaining = min(now.duration(to: deadline), .seconds(Self.duration)).components
        secondsRemaining = Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0)
        return deadline.advanced(by: .seconds(1 - secondsRemaining))
    }
}
