import XCTest
@testable import Bameyasu

final class FocusCountdownTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 820_000_000)

    func testTimerHasAFullFirstSecondAndResetsAtDeadline() {
        var timer = FocusCountdown()
        XCTAssertFalse(timer.isRunning)
        XCTAssertEqual(timer.label, "50:00")
        timer.toggle(at: start)
        XCTAssertEqual(timer.deadline, start.addingTimeInterval(3_000))
        for elapsed in 0..<3_000 {
            timer.refresh(at: start.addingTimeInterval(Double(elapsed) + 0.98))
            XCTAssertEqual(timer.secondsRemaining, 3_000 - elapsed)
            XCTAssertTrue((0...1).contains(timer.fraction))
            XCTAssertTrue(timer.isRunning)
        }
        XCTAssertEqual(timer.label, "00:01")
        timer.refresh(at: start.addingTimeInterval(3_000))
        XCTAssertNil(timer.deadline)
        XCTAssertEqual(timer.label, "50:00")
        XCTAssertEqual(timer.fraction, 1)
    }

    func testResumeUsesWallTimeAndStopRestoresAFreshInterval() {
        var timer = FocusCountdown()
        timer.toggle(at: start)
        timer.refresh(at: start.addingTimeInterval(1_732.2))
        XCTAssertEqual(timer.label, "21:08")
        timer.toggle(at: start.addingTimeInterval(1_733))
        timer.refresh(at: start.addingTimeInterval(1_800))
        XCTAssertFalse(timer.isRunning)
        XCTAssertEqual(timer.label, "50:00")

        timer.toggle(at: start.addingTimeInterval(2_000))
        timer.refresh(at: start.addingTimeInterval(3_000))
        XCTAssertEqual(timer.label, "33:20")
        timer.refresh(at: start.addingTimeInterval(7_200))
        XCTAssertFalse(timer.isRunning)
        XCTAssertEqual(timer.label, "50:00")
    }

    func testBackwardClockChangeKeepsTheRingAndLabelInRange() {
        var timer = FocusCountdown()
        timer.toggle(at: start)
        timer.refresh(at: start.addingTimeInterval(-600))
        XCTAssertEqual(timer.label, "50:00")
        XCTAssertEqual(timer.fraction, 1)
        timer.refresh(at: start.addingTimeInterval(1))
        XCTAssertEqual(timer.label, "49:59")
    }

    func testLateRefreshRejoinsNextSecondBoundaryWithoutAccumulatingDrift() throws {
        var timer = FocusCountdown()
        XCTAssertNil(timer.refresh(at: start))
        timer.toggle(at: start)
        XCTAssertEqual(timer.refresh(at: start), 1)
        for second in 0..<FocusCountdown.duration {
            let late = Double(second % 8 + 1) / 16
            let now = start.addingTimeInterval(Double(second) + late)
            let delay = try XCTUnwrap(timer.refresh(at: now))
            XCTAssertEqual(timer.secondsRemaining, FocusCountdown.duration - second)
            XCTAssertEqual(now.addingTimeInterval(delay), start.addingTimeInterval(Double(second + 1)))
        }
        XCTAssertNil(timer.refresh(at: start.addingTimeInterval(3_000)))
        XCTAssertEqual(timer.label, "50:00")
    }

    func testRefreshSkipsMissedSecondsAfterReturningAndBoundsClockCorrections() throws {
        var timer = FocusCountdown()
        timer.toggle(at: start)
        XCTAssertEqual(timer.refresh(at: start.addingTimeInterval(-3_600)), 1)
        for elapsed in [12.8, 35.125, 1_732.9999, 2_999.99] {
            let delay = try XCTUnwrap(timer.refresh(at: start.addingTimeInterval(elapsed)))
            XCTAssertGreaterThan(delay, 0)
            XCTAssertLessThanOrEqual(delay, 1)
            XCTAssertEqual(elapsed + delay, floor(elapsed) + 1, accuracy: 0.000_001)
        }
        timer.toggle(at: start.addingTimeInterval(2_999.995))
        XCTAssertNil(timer.refresh(at: start.addingTimeInterval(3_000)))
        XCTAssertEqual(timer.label, "50:00")
    }
}
