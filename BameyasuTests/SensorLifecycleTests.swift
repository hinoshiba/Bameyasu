import CoreVideo
import XCTest
@testable import Bameyasu

final class SensorLifecycleTests: XCTestCase {
    func testCancelledCameraRequestsSkipPendingConfigurationAndNativeStart() {
        for beforeConfiguration in [true, false] {
            let request = CameraStartRequest()
            let queued = request
            if beforeConfiguration { request.cancel() }
            var preparations = 0
            let started = queued.perform {
                preparations += 1
                request.cancel()
                return "output"
            } start: { _ in
                XCTFail("Starting a cancelled camera request")
                return true
            } stop: {
                XCTFail("An unopened request needs no native teardown")
            }
            XCTAssertFalse(started)
            XCTAssertEqual(preparations, beforeConfiguration ? 0 : 1)
        }
    }

    func testCancellationDuringCameraStartCleansUpWithoutCancellingTheNextRun() {
        let first = CameraStartRequest()
        let retry = CameraStartRequest()
        var stops = 0
        let started = first.perform {
            "output"
        } start: { _ in
            first.cancel()
            return true
        } stop: {
            stops += 1
        }
        XCTAssertFalse(started)
        XCTAssertEqual(stops, 1)
        XCTAssertTrue(first.isCancelled)
        XCTAssertTrue(retry.perform(prepare: { 1 }, start: { $0 == 1 }, stop: { stops += 1 }))
        XCTAssertFalse(retry.isCancelled)
        XCTAssertEqual(stops, 1)
    }

    func testFailedCameraStartDetachesTheReceiver() {
        let request = CameraStartRequest()
        var stops = 0
        XCTAssertFalse(request.perform(prepare: { 1 }, start: { _ in false }, stop: { stops += 1 }))
        XCTAssertTrue(request.isCancelled)
        XCTAssertEqual(stops, 1)
    }

    func testStoppedRunsIgnoreLateSamplesWhileTheNextRunKeepsItsOwnReading() {
        let first = MeasurementRun(LightWindow())
        let firstCallback = first
        firstCallback.record { $0.record(lux: 10, contrast: 1) }
        XCTAssertEqual(first.snapshot.reading, .empty)
        first.start()
        firstCallback.record { $0.record(lux: 400, contrast: 2) }
        XCTAssertEqual(first.snapshot.reading.estimatedLux, 400)
        first.stop()

        let second = MeasurementRun(LightWindow())
        second.start()
        second.record { $0.record(lux: 700, contrast: 3) }
        firstCallback.record { $0.record(lux: 20, contrast: 5) }
        XCTAssertFalse(first.isRunning)
        XCTAssertEqual(first.snapshot.reading, LightReading(estimatedLux: 400, contrastRatio: 2, isStable: false))
        XCTAssertEqual(second.snapshot.reading, LightReading(estimatedLux: 700, contrastRatio: 3, isStable: false))
    }

    func testConcurrentCallbacksAndReadsObserveTheSameRunBoundary() {
        let run = MeasurementRun(0)
        run.start()
        DispatchQueue.concurrentPerform(iterations: 1_000) { _ in
            run.record { $0 += 1 }
            _ = run.snapshot
        }
        XCTAssertEqual(run.snapshot, 1_000)
        run.stop()
        DispatchQueue.concurrentPerform(iterations: 100) { _ in run.record { $0 += 1 } }
        XCTAssertEqual(run.snapshot, 1_000)
    }

    func testCameraAveragesAndStabilityMatchEveryWindowWithoutMainQueueDelivery() {
        let run = MeasurementRun(LightWindow())
        run.start()
        var lux: [Double] = []
        for index in 0..<300 {
            let value = index % 39 == 30 ? 1_500.0 : 375.0 + Double(index % 8)
            let contrast = 1 + Double(index % 4)
            run.record { $0.record(lux: value, contrast: contrast) }
            lux.append(value)
            let recent = lux.suffix(20)
            let average = recent.reduce(0, +) / Double(recent.count)
            let spread = recent.reduce(0) { $0 + abs($1 - average) } / Double(recent.count)
            XCTAssertEqual(run.snapshot.reading, LightReading(
                estimatedLux: average,
                contrastRatio: contrast,
                isStable: recent.count >= 8 && spread / max(average, 1) < 0.15
            ))
        }
    }

    func testInvalidExposureAndMotionDoNotPoisonLaterReadings() throws {
        for invalid in [Double.nan, .infinity, -.infinity, 0, -1] {
            XCTAssertNil(LightWindow.estimate(seconds: invalid, iso: 100, aperture: 2))
            XCTAssertNil(LightWindow.estimate(seconds: 0.01, iso: invalid, aperture: 2))
            XCTAssertNil(LightWindow.estimate(seconds: 0.01, iso: 100, aperture: invalid))
        }
        let lux = try XCTUnwrap(LightWindow.estimate(seconds: 0.01, iso: 100, aperture: 2))
        XCTAssertEqual(lux, 1_000, accuracy: 1e-8)
        var light = LightWindow()
        light.record(lux: .nan, contrast: 2)
        light.record(lux: 120, contrast: .infinity)
        XCTAssertEqual(light.reading, .empty)
        light.record(lux: 120, contrast: 2)
        XCTAssertEqual(light.reading.estimatedLux, 120)

        var motion = MotionWindow()
        motion.record(x: .infinity, y: 0, z: 0, gravityZ: 1)
        motion.record(x: 1, y: 0, z: 0, gravityZ: .nan)
        motion.record(x: .greatestFiniteMagnitude, y: 0, z: 0, gravityZ: 0)
        XCTAssertEqual(motion.reading, .empty)
        motion.record(x: 0.125, y: 0, z: 0, gravityZ: -1.01)
        XCTAssertEqual(motion.reading, MotionReading(vibrationRMS: 0.125, tiltDegrees: 0))
        motion.record(x: 0, y: .nan, z: 0, gravityZ: 1)
        motion.record(x: 0, y: 0, z: 0.25, gravityZ: 0)
        XCTAssertEqual(motion.reading, MotionReading(vibrationRMS: sqrt((0.015625 + 0.0625) / 2), tiltDegrees: 90))
    }

    func testMeasurementTicksStayAnchoredDespiteLateWakeups() {
        let start = ContinuousClock.now
        for seconds in [10, 15, 8] {
            var countdown = MeasurementCountdown(seconds: seconds, start: start)
            for tick in 1...seconds {
                let target = start.advanced(by: .seconds(tick))
                XCTAssertEqual(countdown.nextTick, target)
                countdown.refresh(at: target.advanced(by: .nanoseconds(-1)))
                XCTAssertEqual(countdown.secondsRemaining, seconds - tick + 1)
                countdown.refresh(at: target.advanced(by: .milliseconds(125)))
                XCTAssertEqual(countdown.secondsRemaining, seconds - tick)
            }
        }
    }

    func testDelayedMeasurementSkipsMissedTicksAndStopsAtTheDeadline() {
        let start = ContinuousClock.now
        var countdown = MeasurementCountdown(seconds: 10, start: start)
        countdown.refresh(at: start.advanced(by: .milliseconds(3_400)))
        XCTAssertEqual(countdown.secondsRemaining, 7)
        XCTAssertEqual(countdown.nextTick, start.advanced(by: .seconds(4)))
        countdown.refresh(at: start.advanced(by: .seconds(10)))
        XCTAssertEqual(countdown.secondsRemaining, 0)
        countdown.refresh(at: start.advanced(by: .seconds(12)))
        XCTAssertEqual(countdown.secondsRemaining, 0)

        var suspended = MeasurementCountdown(seconds: 8, start: start)
        suspended.refresh(at: start.advanced(by: .seconds(60)))
        XCTAssertEqual(suspended.secondsRemaining, 0)
    }

    func testMotionWindowMatchesReferenceBeforeAndAfterEviction() {
        var window = MotionWindow()
        var history: [Double] = []
        for index in 0..<1310 {
            let sample = index % 401 == 0 ? 4.0 : Double(index % 41) * 1e-10
            history.append(sample)
            let trailing = history.suffix(300)
            let expected = sqrt(trailing.reduce(0, +) / Double(trailing.count))
            XCTAssertEqual(window.append(squared: sample), expected)
        }
    }

    func testLumaLayoutRequiresRepresentableRowsAndSums() {
        XCTAssertTrue(LightContrast.supportsLayout(width: 192, height: 144, rowBytes: 256))
        XCTAssertTrue(LightContrast.supportsLayout(width: 3840, height: 2160, rowBytes: 4096))
        XCTAssertFalse(LightContrast.supportsLayout(width: 0, height: 1, rowBytes: 1))
        XCTAssertFalse(LightContrast.supportsLayout(width: 8, height: 0, rowBytes: 8))
        XCTAssertFalse(LightContrast.supportsLayout(width: 8, height: 8, rowBytes: 7))
        XCTAssertFalse(LightContrast.supportsLayout(width: 8, height: 2, rowBytes: Int.max))
        XCTAssertFalse(LightContrast.supportsLayout(width: Int.max / 255 + 1, height: 1, rowBytes: Int.max))

        let safeWidth = (Int.max / 255) / 3
        let safeStride = Int.max / 3
        XCTAssertTrue(LightContrast.supportsLayout(width: safeWidth, height: 3, rowBytes: safeStride))
        XCTAssertFalse(LightContrast.supportsLayout(width: safeWidth + 1, height: 3, rowBytes: safeStride))
        XCTAssertFalse(LightContrast.supportsLayout(width: safeWidth, height: 3, rowBytes: safeStride + 1))
    }

    func testWhiteAndBlackLumaSamplesDoNotWrapOrIncludeRowPadding() throws {
        let sizes = [(2, 2), (2, 28), (32, 2), (6, 6), (192, 144), (352, 288), (640, 480), (704, 604)]
        for (width, height) in sizes {
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                [kCVPixelBufferBytesPerRowAlignmentKey: 256] as CFDictionary, &buffer
            ), kCVReturnSuccess)
            let image = try XCTUnwrap(buffer)
            for value: UInt8 in [0, 11, 255] {
                try fillLuma(image, value: value)
                let expected = Double(value) / max(12, Double(value))
                XCTAssertEqual(try XCTUnwrap(LightContrast.ratio(pixelBuffer: image)), expected)
            }
        }
    }

    private func fillLuma(_ image: CVPixelBuffer, value: UInt8) throws {
        let status = CVPixelBufferLockBaseAddress(image, [])
        XCTAssertEqual(status, kCVReturnSuccess)
        guard status == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let width = CVPixelBufferGetWidthOfPlane(image, 0)
        for y in 0..<CVPixelBufferGetHeightOfPlane(image, 0) {
            let start = base.advanced(by: y * stride)
            memset(start, Int32(value), width)
            memset(start.advanced(by: width), Int32(255 - value), stride - width)
        }
    }

    func testPaddedLumaRowsAndSmallImagesMatchReference() throws {
        let sizes = [
            (2, 2), (2, 20), (26, 2), (4, 6), (6, 12), (8, 10), (34, 28), (192, 144),
            (320, 240), (352, 288), (414, 320), (514, 360), (638, 464), (640, 480),
            (730, 604), (768, 640), (1280, 720), (1920, 1080)
        ]
        for (width, height) in sizes {
            var buffer: CVPixelBuffer?
            let result = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                [kCVPixelBufferBytesPerRowAlignmentKey: 128] as CFDictionary, &buffer
            )
            XCTAssertEqual(result, kCVReturnSuccess)
            let image = try XCTUnwrap(buffer)
            let expected = try populateTestLuma(image, width: width, height: height)
            XCTAssertEqual(try XCTUnwrap(LightContrast.ratio(pixelBuffer: image)), expected)
        }
    }

    func testNonPlanarFrameIsNotPublishedAsAValidMeasurement() throws {
        var buffer: CVPixelBuffer?
        let result = CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer)
        XCTAssertEqual(result, kCVReturnSuccess)
        XCTAssertNil(LightContrast.ratio(pixelBuffer: try XCTUnwrap(buffer)))
    }

    private func populateTestLuma(_ image: CVPixelBuffer, width: Int, height: Int) throws -> Double {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0))
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        for y in 0..<height {
            for x in 0..<stride {
                bytes[y * stride + x] = x < width ? UInt8((x + y * 2) % 251) : 255
            }
        }
        var averages: [Double] = []
        for fy in [0.2, 0.5, 0.8] {
            for fx in [0.2, 0.5, 0.8] {
                let radius = max(2, min(width, height) / 40)
                let x = Int(Double(width) * fx)
                let y = Int(Double(height) * fy)
                var values: [Double] = []
                for row in max(0, y - radius)..<min(height, y + radius) {
                    for col in max(0, x - radius)..<min(width, x + radius) {
                        values.append(Double((col + row * 2) % 251))
                    }
                }
                averages.append(values.reduce(0, +) / Double(values.count))
            }
        }
        return try XCTUnwrap(averages.max()) / max(12, XCTUnwrap(averages.min()))
    }

    @MainActor
    func testDuplicateStartsCannotReplaceTheActivePermissionRequest() async throws {
        for useCamera in [true, false] {
            let requested = expectation(description: "pending permission")
            let permission = PendingPermission(notifications: [requested])
            var requests = 0
            let access: @MainActor () async -> Bool = {
                requests += 1
                guard requests == 1 else { return false }
                return await permission.request()
            }
            let camera = LightMeter(requestAccess: access)
            let microphone = SoundMeter(requestAccess: access)
            let start: @MainActor () async throws -> Void = {
                if useCamera {
                    try await camera.start()
                } else {
                    try await microphone.start(calibrationTrim: 0)
                }
            }
            let first = Task { try await start() }
            await fulfillment(of: [requested], timeout: 3)
            do {
                try await start()
                XCTFail("A duplicate start must not open a second session")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertEqual(requests, 1)
            try permission.resolveFirst(granted: false)
            do {
                try await first.value
                XCTFail("The first request was denied")
            } catch {
                XCTAssertEqual(error as? SensorStartError, .permissionDenied)
            }
            XCTAssertFalse(camera.isRunning)
            XCTAssertFalse(microphone.isRunning)
        }
    }

    func testStaleStartCannotReleaseTheRetryGate() throws {
        var starts = SensorStartGate()
        let prior = try starts.begin()
        starts.cancel()
        let current = try starts.begin()
        starts.finish(prior)
        XCTAssertThrowsError(try starts.begin())
        XCTAssertEqual(starts.generation, current)
        starts.finish(current)
        XCTAssertNotEqual(try starts.begin(), current)
    }

    @MainActor
    func testLateDenialAfterCancellationCannotAdvanceOrStopTheNextMeasurement() async throws {
        let firstRequest = expectation(description: "initial permission")
        let secondRequest = expectation(description: "retry permission")
        let permission = PendingPermission(notifications: [firstRequest, secondRequest])
        let coordinator = ScanCoordinator(lightMeter: LightMeter(requestAccess: permission.request))
        coordinator.begin()
        coordinator.measure(try XCTUnwrap(coordinator.availableStep))
        let previous = try XCTUnwrap(coordinator.measurementTask)
        await fulfillment(of: [firstRequest], timeout: 3)
        coordinator.cancel()
        coordinator.measure(try XCTUnwrap(coordinator.availableStep))
        let current = try XCTUnwrap(coordinator.measurementTask)
        await fulfillment(of: [secondRequest], timeout: 3)

        try permission.resolveFirst(granted: false)
        await previous.value
        XCTAssertTrue(coordinator.isMeasuring)
        XCTAssertEqual(coordinator.stage, .light)
        XCTAssertTrue(coordinator.results.isEmpty)
        XCTAssertNil(coordinator.presentedError)

        try permission.resolveFirst(granted: false)
        await current.value
        XCTAssertFalse(coordinator.isMeasuring)
        XCTAssertEqual(coordinator.stage, .noise)
        XCTAssertEqual(coordinator.results.map(\.kind), [.light])
        XCTAssertNotNil(coordinator.presentedError)
        XCTAssertNil(coordinator.measurementTask)
    }

    @MainActor
    func testLatePermissionGrantsDoNotReactivateStoppedCameraOrMicrophone() async throws {
        let cameraRequest = expectation(description: "camera permission")
        let micRequest = expectation(description: "microphone permission")
        let cameraPermission = PendingPermission(notifications: [cameraRequest])
        let micPermission = PendingPermission(notifications: [micRequest])
        let camera = LightMeter(requestAccess: cameraPermission.request)
        let microphone = SoundMeter(requestAccess: micPermission.request)
        let cameraStart = Task { try await camera.start() }
        let micStart = Task { try await microphone.start(calibrationTrim: 0) }
        await fulfillment(of: [cameraRequest, micRequest], timeout: 3)
        camera.stop()
        microphone.stop()
        try cameraPermission.resolveFirst(granted: true)
        try micPermission.resolveFirst(granted: true)
        for start in [cameraStart, micStart] {
            do {
                try await start.value
                XCTFail("A cancelled start must not succeed")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
        }
        XCTAssertFalse(camera.isRunning)
        XCTAssertEqual(camera.reading, .empty)
        XCTAssertFalse(microphone.isRunning)
        XCTAssertEqual(microphone.reading, .empty)
    }

    @MainActor
    func testOldControlsCannotStartOrSkipAnotherSensor() throws {
        let coordinator = ScanCoordinator(lightMeter: LightMeter(requestAccess: { false }))
        defer { coordinator.cancel() }
        XCTAssertNil(coordinator.availableStep)
        coordinator.begin()
        for stage in [ScanCoordinator.Stage.light, .noise, .stability] {
            XCTAssertEqual(coordinator.stage, stage)
            let visible = try XCTUnwrap(coordinator.availableStep)
            coordinator.skip(visible)
            let next = coordinator.stage
            XCTAssertNotEqual(stage, next)
            let results = coordinator.results.map(\.kind)
            coordinator.measure(visible)
            coordinator.skip(visible)
            coordinator.begin()
            XCTAssertEqual(coordinator.stage, next)
            XCTAssertEqual(coordinator.results.map(\.kind), results)
            XCTAssertFalse(coordinator.isMeasuring)
            XCTAssertNil(coordinator.measurementTask)
        }
        XCTAssertEqual(coordinator.results.map(\.kind), [.light, .noise, .stability])
        XCTAssertEqual(coordinator.stage, .ergonomics)
        XCTAssertNil(coordinator.availableStep)
        coordinator.finishErgonomics()
        coordinator.begin()
        XCTAssertEqual(coordinator.stage, .result)
        XCTAssertNotNil(coordinator.assessment)
    }

    @MainActor
    func testCancelRetiresTheDisplayedStepEvenWhenTheSensorIsUnchanged() throws {
        let coordinator = ScanCoordinator(lightMeter: LightMeter(requestAccess: { false }))
        defer { coordinator.cancel() }
        coordinator.begin()
        let original = try XCTUnwrap(coordinator.availableStep)
        coordinator.cancel()
        coordinator.measure(original)
        coordinator.skip(original)
        XCTAssertEqual(coordinator.stage, .light)
        XCTAssertTrue(coordinator.results.isEmpty)
        XCTAssertNil(coordinator.measurementTask)
        let retry = try XCTUnwrap(coordinator.availableStep)
        XCTAssertNotEqual(retry, original)
        coordinator.measure(retry)
        XCTAssertTrue(coordinator.isMeasuring)
        XCTAssertNil(coordinator.availableStep)
        coordinator.cancel()
        coordinator.measure(retry)
        XCTAssertNil(coordinator.measurementTask)
        coordinator.skip(try XCTUnwrap(coordinator.availableStep))
        XCTAssertEqual(coordinator.stage, .noise)
    }

    @MainActor
    func testImmediateSkipAndSecondTapCannotRaceWithStartup() async throws {
        let coordinator = ScanCoordinator(lightMeter: LightMeter(requestAccess: { false }))
        coordinator.begin()
        let step = try XCTUnwrap(coordinator.availableStep)
        coordinator.measure(step)
        XCTAssertTrue(coordinator.isMeasuring)
        coordinator.skip(step)
        XCTAssertEqual(coordinator.stage, .light)
        coordinator.measure(step)
        let task = try XCTUnwrap(coordinator.measurementTask)
        coordinator.cancel()
        await task.value
        XCTAssertTrue(coordinator.results.isEmpty)
        XCTAssertEqual(coordinator.stage, .light)
        XCTAssertFalse(coordinator.isMeasuring)
        XCTAssertEqual(coordinator.secondsRemaining, 0)
        XCTAssertNil(coordinator.presentedError)
    }
}

/// Resolve permission requests out of band, without accessing real sensors.
@MainActor
private final class PendingPermission {
    private var requests: [CheckedContinuation<Bool, Never>] = []
    private var notifications: [XCTestExpectation]

    init(notifications: [XCTestExpectation]) {
        self.notifications = notifications
    }

    func request() async -> Bool {
        guard !notifications.isEmpty else {
            XCTFail("Unexpected permission request")
            return false
        }
        return await withCheckedContinuation { continuation in
            requests.append(continuation)
            notifications.removeFirst().fulfill()
        }
    }

    func resolveFirst(granted: Bool) throws {
        let request = try XCTUnwrap(requests.first)
        requests.removeFirst()
        request.resume(returning: granted)
    }
}
