@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os

struct LightReading: Equatable, Sendable {
    var estimatedLux: Double?
    var contrastRatio: Double
    var isStable: Bool

    static let empty = LightReading(estimatedLux: nil, contrastRatio: 1, isStable: false)
}

enum SensorStartError: LocalizedError {
    case permissionDenied
    case hardwareUnavailable
    case configurationFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return L10n.text("権限が許可されていません。", "Permission was not granted.")
        case .hardwareUnavailable:
            return L10n.text("この端末ではセンサーを利用できません。", "The sensor is unavailable on this device.")
        case .configurationFailed:
            return L10n.text("センサーを開始できませんでした。", "The sensor could not be started.")
        }
    }
}

@MainActor
final class LightMeter {
    private var run = MeasurementRun(LightWindow())
    var reading: LightReading { run.snapshot.reading }
    var isRunning: Bool { run.isRunning }

    private let session = CameraSession()
    private var starts = SensorStartGate()
    private let requestAccess: @MainActor () async -> Bool

    init(requestAccess: @escaping @MainActor () async -> Bool = {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }) {
        self.requestAccess = requestAccess
    }

    func start() async throws {
        guard !isRunning else { return }
        let current = try starts.begin()
        defer { starts.finish(current) }
        let granted = await requestAccess()
        try Task.checkCancellation()
        guard starts.generation == current else { throw CancellationError() }
        guard granted else { throw SensorStartError.permissionDenied }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw SensorStartError.hardwareUnavailable
        }

        let next = MeasurementRun(LightWindow())
        run = next
        // Read the exposure on the sample queue alongside the contrast.
        // Late callbacks retain only their original run, never a newer one.
        let didStart = await session.start(device: device) { contrast in
            guard let lux = Self.estimatedLux(device: device) else { return }
            next.record { $0.record(lux: lux, contrast: contrast) }
        }
        guard starts.generation == current else { throw CancellationError() }
        if Task.isCancelled {
            stop()
            throw CancellationError()
        }
        guard didStart else { throw SensorStartError.configurationFailed }
        next.start()
    }

    func stop() {
        starts.cancel()
        run.stop()
        session.stop()
    }

    private nonisolated static func estimatedLux(device: AVCaptureDevice) -> Double? {
        let seconds = CMTimeGetSeconds(device.exposureDuration)
        let iso = Double(device.iso)
        let aperture = Double(device.lensAperture)
        return LightWindow.estimate(seconds: seconds, iso: iso, aperture: aperture)
    }
}

struct LightWindow: Sendable {
    private(set) var reading = LightReading.empty
    private var recentLux: [Double] = []

    mutating func record(lux: Double, contrast: Double) {
        guard lux.isFinite, (1...200_000).contains(lux), contrast.isFinite, contrast >= 0 else { return }
        recentLux.append(lux)
        if recentLux.count > 20 { recentLux.removeFirst() }
        let average = recentLux.reduce(0, +) / Double(recentLux.count)
        let spread = recentLux.reduce(0) { $0 + abs($1 - average) } / Double(recentLux.count)
        reading = LightReading(
            estimatedLux: average,
            contrastRatio: contrast,
            isStable: recentLux.count >= 8 && spread / max(average, 1) < 0.15
        )
    }

    static func estimate(seconds: Double, iso: Double, aperture: Double) -> Double? {
        guard seconds.isFinite, seconds > 0, iso.isFinite, iso > 0,
              aperture.isFinite, aperture > 0 else { return nil }

        // Reflected-light exposure estimate. The 2.5 constant follows the common
        // EV100-to-illuminance approximation and is not a calibrated lux reading.
        let ev100 = log2((aperture * aperture) / seconds) - log2(iso / 100)
        guard ev100.isFinite else { return nil }
        return min(200_000, max(1, 2.5 * pow(2, ev100)))
    }
}

/// Stops are queued behind potentially slow device work. Revoke the request
/// immediately so a queued start or a late sample can see the cancellation.
struct CameraStartRequest: Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    var isCancelled: Bool { cancelled.withLock { $0 } }

    func cancel() {
        cancelled.withLock { $0 = true }
    }

    func perform<Output>(
        prepare: () -> Output?,
        start: (Output) -> Bool,
        stop: () -> Void
    ) -> Bool {
        guard !isCancelled, let output = prepare(), !isCancelled else { return false }
        guard start(output), !isCancelled else {
            // A synchronous start may have completed after cancellation.
            // Even a failed start can leave delegate work on the sample queue.
            cancel()
            stop()
            return false
        }
        return true
    }
}

/// Session configuration, start, stop and receiver lifetime are serialized on
/// sessionQueue. Sample buffers only enter the separate sample delegate queue.
private final class CameraSession: @unchecked Sendable {
    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.hinoshiba.bameyasu.camera.session")
    private let sampleQueue = DispatchQueue(label: "com.hinoshiba.bameyasu.camera.samples", qos: .userInitiated)
    private var output: AVCaptureVideoDataOutput?
    private var receiver: LightSampleReceiver?
    @MainActor private var activeRequest: CameraStartRequest?

    // Enqueue the start on the same actor that requests a stop. An executor
    // hop before enqueueing could otherwise let stop overtake a pending start.
    @MainActor
    func start(
        device: AVCaptureDevice,
        receive: @escaping @Sendable (Double) -> Void
    ) async -> Bool {
        let request = CameraStartRequest()
        activeRequest = request
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                sessionQueue.async { [self] in
                    let started = request.perform {
                        if output == nil { configureSession(device: device) }
                        return output
                    } start: { output in
                        let next = LightSampleReceiver(request: request, receive: receive)
                        output.setSampleBufferDelegate(next, queue: sampleQueue)
                        receiver = next
                        guard !request.isCancelled else { return false }
                        if !captureSession.isRunning { captureSession.startRunning() }
                        return captureSession.isRunning
                    } stop: {
                        stopOnQueue()
                    }
                    continuation.resume(returning: started)
                }
            }
        } onCancel: {
            request.cancel()
        }
    }

    @MainActor
    func stop() {
        activeRequest?.cancel()
        activeRequest = nil
        sessionQueue.async { [self] in stopOnQueue() }
    }

    private func stopOnQueue() {
        output?.setSampleBufferDelegate(nil, queue: nil)
        receiver = nil
        if captureSession.isRunning { captureSession.stopRunning() }
    }

    private func configureSession(device: AVCaptureDevice) {
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }
        captureSession.sessionPreset = .low
        guard let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else { return }
        captureSession.addInput(input)
        let candidate = AVCaptureVideoDataOutput()
        candidate.alwaysDiscardsLateVideoFrames = true
        candidate.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        guard captureSession.canAddOutput(candidate) else {
            captureSession.removeInput(input)
            return
        }
        captureSession.addOutput(candidate)
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            output = candidate
        } catch {
            // Leave no partial graph behind for a retry.
            captureSession.removeOutput(candidate)
            captureSession.removeInput(input)
        }
    }
}

private final class LightSampleReceiver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let request: CameraStartRequest
    private let receive: @Sendable (Double) -> Void

    init(request: CameraStartRequest, receive: @escaping @Sendable (Double) -> Void) {
        self.request = request
        self.receive = receive
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard !request.isCancelled,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let contrast = LightContrast.ratio(pixelBuffer: pixelBuffer),
              !request.isCancelled else { return }
        receive(contrast)
    }
}

enum LightContrast {
    static func ratio(pixelBuffer: CVPixelBuffer) -> Double? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(pixelBuffer) > 0,
              let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard supportsLayout(width: width, height: height, rowBytes: rowBytes) else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let radius = max(2, min(width, height) / 40)
        let fractions = [0.2, 0.5, 0.8]
        var minimum = Double.infinity
        var maximum = 0.0
        for yFraction in fractions {
            let y = Int(Double(height) * yFraction)
            let rows = max(0, y - radius)..<min(height, y + radius)
            for xFraction in fractions {
                let x = Int(Double(width) * xFraction)
                let columns = max(0, x - radius)..<min(width, x + radius)
                // supportsLayout already bounds the sum of the entire white plane.
                // Each sample visits every pixel in its rectangle at most once.
                var sum = 0
                for row in rows {
                    let start = bytes + row * rowBytes + columns.lowerBound
                    sum &+= rowSum(start, count: columns.count)
                }
                let average = Double(sum) / Double(rows.count * columns.count)
                minimum = min(minimum, average)
                maximum = max(maximum, average)
                // If the radius covers this entire axis, all three samples coincide.
                if width <= radius { break }
            }
            if height <= radius { break }
        }
        return maximum / max(12, minimum)
    }

    static func supportsLayout(width: Int, height: Int, rowBytes: Int) -> Bool {
        // Bound both the final row offset and the sum of a white plane
        // before deriving any sample ranges or moving a pointer.
        width > 0 && height > 0 && rowBytes >= width
            && rowBytes <= Int.max / height && width <= (Int.max / 255) / height
    }

    private static func rowSum(_ start: UnsafePointer<UInt8>, count: Int) -> Int {
        // A sample may start between aligned addresses. Widen before adding
        // (16 × 255 fits in UInt16) and never read padding or adjacent samples.
        var sum = 0
        var i = 0
        while i + 16 <= count {
            let pixels = UnsafeRawPointer(start + i).loadUnaligned(as: SIMD16<UInt8>.self)
            sum += Int(SIMD16<UInt16>(truncatingIfNeeded: pixels).wrappedSum())
            i += 16
        }
        // The low four bits give the exact remainder after the 16-byte chunks.
        if count & 8 != 0 {
            let pixels = UnsafeRawPointer(start + i).loadUnaligned(as: SIMD8<UInt8>.self)
            sum += Int(SIMD8<UInt16>(truncatingIfNeeded: pixels).wrappedSum())
            i += 8
        }
        if count & 4 != 0 {
            let pixels = UnsafeRawPointer(start + i).loadUnaligned(as: SIMD4<UInt8>.self)
            sum += Int(SIMD4<UInt16>(truncatingIfNeeded: pixels).wrappedSum())
            i += 4
        }
        if count & 3 == 0 { return sum }
        if count & 2 != 0 {
            sum += Int(start[i]) + Int(start[i + 1])
            i += 2
        }
        if count & 1 != 0 { sum += Int(start[i]) }
        return sum
    }
}
