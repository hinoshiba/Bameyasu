import XCTest
@testable import Bameyasu

final class FocusCountdownTests: XCTestCase {
    private let start = ContinuousClock.now

    func testTimerHasAFullFirstSecondAndResetsAtDeadline() {
        var timer = FocusCountdown()
        XCTAssertFalse(timer.isRunning)
        XCTAssertEqual(timer.label, "50:00")
        timer.toggle(at: start)
        XCTAssertEqual(timer.deadline, start.advanced(by: .seconds(3_000)))
        for elapsed in 0..<3_000 {
            timer.refresh(at: start.advanced(by: .milliseconds(elapsed * 1_000 + 980)))
            XCTAssertEqual(timer.secondsRemaining, 3_000 - elapsed)
            XCTAssertTrue((0...1).contains(timer.fraction))
            XCTAssertTrue(timer.isRunning)
        }
        XCTAssertEqual(timer.label, "00:01")
        timer.refresh(at: start.advanced(by: .seconds(3_000)))
        XCTAssertNil(timer.deadline)
        XCTAssertEqual(timer.label, "50:00")
        XCTAssertEqual(timer.fraction, 1)
    }

    func testResumeUsesElapsedTimeAndStopRestoresAFreshInterval() {
        var timer = FocusCountdown()
        timer.toggle(at: start)
        timer.refresh(at: start.advanced(by: .seconds(1_732.2)))
        XCTAssertEqual(timer.label, "21:08")
        timer.toggle(at: start.advanced(by: .seconds(1_733)))
        timer.refresh(at: start.advanced(by: .seconds(1_800)))
        XCTAssertFalse(timer.isRunning)
        XCTAssertEqual(timer.label, "50:00")

        timer.toggle(at: start.advanced(by: .seconds(2_000)))
        timer.refresh(at: start.advanced(by: .seconds(3_000)))
        XCTAssertEqual(timer.label, "33:20")
        timer.refresh(at: start.advanced(by: .seconds(7_200)))
        XCTAssertFalse(timer.isRunning)
        XCTAssertEqual(timer.label, "50:00")
    }

    func testEarlierInstantKeepsTheRingAndLabelInRange() {
        var timer = FocusCountdown()
        timer.toggle(at: start)
        timer.refresh(at: start.advanced(by: .seconds(-600)))
        XCTAssertEqual(timer.label, "50:00")
        XCTAssertEqual(timer.fraction, 1)
        timer.refresh(at: start.advanced(by: .seconds(1)))
        XCTAssertEqual(timer.label, "49:59")
    }

    func testLateRefreshRejoinsNextSecondBoundaryWithoutAccumulatingDrift() throws {
        var timer = FocusCountdown()
        XCTAssertNil(timer.refresh(at: start))
        timer.toggle(at: start)
        XCTAssertEqual(timer.refresh(at: start), start.advanced(by: .seconds(1)))
        for second in 0..<FocusCountdown.duration {
            let late = Duration.milliseconds((second % 8 + 1) * 75)
            let now = start.advanced(by: .seconds(second) + late)
            let tick = try XCTUnwrap(timer.refresh(at: now))
            XCTAssertEqual(timer.secondsRemaining, FocusCountdown.duration - second)
            XCTAssertEqual(tick, start.advanced(by: .seconds(second + 1)))
        }
        XCTAssertNil(timer.refresh(at: start.advanced(by: .seconds(3_000))))
        XCTAssertEqual(timer.label, "50:00")
    }

    func testRefreshAfterInactivePeriodRejoinsTheOriginalDeadline() throws {
        var timer = FocusCountdown()
        timer.toggle(at: start)
        for elapsed in [12_800, 35_125, 1_732_999, 2_999_990] {
            let now = start.advanced(by: .milliseconds(elapsed))
            let tick = try XCTUnwrap(timer.refresh(at: now))
            XCTAssertGreaterThan(tick, now)
            XCTAssertLessThanOrEqual(now.duration(to: tick), .seconds(1))
            XCTAssertEqual(tick, start.advanced(by: .seconds(elapsed / 1_000 + 1)))
        }
        timer.toggle(at: start.advanced(by: .milliseconds(2_999_995)))
        XCTAssertNil(timer.refresh(at: start.advanced(by: .seconds(3_000))))
        XCTAssertEqual(timer.label, "50:00")
    }

    func testEverySecondBoundaryIncludesTheLastNanosecond() {
        var timer = FocusCountdown()
        timer.toggle(at: start)
        for second in 1...FocusCountdown.duration {
            let boundary = start.advanced(by: .seconds(second))
            XCTAssertEqual(timer.refresh(at: boundary.advanced(by: .nanoseconds(-1))), boundary)
            XCTAssertEqual(timer.secondsRemaining, FocusCountdown.duration - second + 1)
            timer.refresh(at: boundary)
            if second < FocusCountdown.duration {
                XCTAssertEqual(timer.secondsRemaining, FocusCountdown.duration - second)
            } else {
                XCTAssertFalse(timer.isRunning)
                XCTAssertEqual(timer.label, "50:00")
            }
        }
    }
}
