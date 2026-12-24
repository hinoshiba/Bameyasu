import Foundation

struct FocusCountdown {
    static let duration = 50 * 60

    private(set) var deadline: Date?
    private(set) var secondsRemaining = duration

    var isRunning: Bool { deadline != nil }
    var fraction: Double { Double(secondsRemaining) / Double(Self.duration) }

    var label: String {
        String(format: "%02d:%02d", secondsRemaining / 60, secondsRemaining % 60)
    }

    mutating func toggle(at now: Date) {
        if isRunning {
            self = FocusCountdown()
        } else {
            deadline = now.addingTimeInterval(TimeInterval(Self.duration))
        }
    }

    mutating func refresh(at now: Date) {
        guard let deadline else { return }
        let interval = deadline.timeIntervalSince(now)
        guard interval > 0 else {
            self = FocusCountdown()
            return
        }
        // A delayed wake-up or a period offscreen must not extend the timer.
        // Keep the ring within bounds if the wall clock moves backwards.
        secondsRemaining = Int(min(interval, TimeInterval(Self.duration)).rounded(.up))
    }
}
