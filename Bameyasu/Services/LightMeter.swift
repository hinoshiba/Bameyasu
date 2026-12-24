@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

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
final class LightMeter: ObservableObject {
    @Published private(set) var reading = LightReading.empty
    @Published private(set) var isRunning = false

    private let session = CameraSession()
    private var generation: UInt64 = 0
    private var recentLux: [Double] = []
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
        try Task.checkCancellation()
        generation &+= 1
        let current = generation
        let granted = await requestAccess()
        try Task.checkCancellation()
        guard generation == current else { throw CancellationError() }
        guard granted else { throw SensorStartError.permissionDenied }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw SensorStartError.hardwareUnavailable
        }

        reading = .empty
        recentLux.removeAll(keepingCapacity: true)

        // Each run has its own receiver. Even a late callback already queued on
        // the main actor cannot publish a reading from a previous measurement.
        let didStart = await session.start(device: device) { [weak self] contrast in
            guard let self, self.isRunning, self.generation == current,
                  let lux = Self.estimatedLux(device: device) else { return }
            self.record(lux: lux, contrast: contrast)
        }
        guard generation == current else { throw CancellationError() }
        if Task.isCancelled {
            stop()
            throw CancellationError()
        }
        guard didStart else { throw SensorStartError.configurationFailed }
        isRunning = true
    }

    func stop() {
        generation &+= 1
        isRunning = false
        session.stop()
    }

    private func record(lux: Double, contrast: Double) {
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

    private static func estimatedLux(device: AVCaptureDevice) -> Double? {
        let seconds = CMTimeGetSeconds(device.exposureDuration)
        let iso = Double(device.iso)
        let aperture = Double(device.lensAperture)
        guard seconds.isFinite, seconds > 0, iso > 0, aperture > 0 else { return nil }

        // Reflected-light exposure estimate. The 2.5 constant follows the common
        // EV100-to-illuminance approximation and is not a calibrated lux reading.
        let ev100 = log2((aperture * aperture) / seconds) - log2(iso / 100)
        return min(200_000, max(1, 2.5 * pow(2, ev100)))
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

    // Enqueue the start on the same actor that requests a stop. An executor
    // hop before enqueueing could otherwise let stop overtake a pending start.
    @MainActor
    func start(
        device: AVCaptureDevice,
        receive: @escaping @MainActor @Sendable (Double) -> Void
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                if output == nil { configureSession(device: device) }
                guard let output else {
                    continuation.resume(returning: false)
                    return
                }
                let next = LightSampleReceiver(receive: receive)
                output.setSampleBufferDelegate(next, queue: sampleQueue)
                receiver = next
                if !captureSession.isRunning { captureSession.startRunning() }
                let running = captureSession.isRunning
                if !running { detachReceiver() }
                continuation.resume(returning: running)
            }
        }
    }

    @MainActor
    func stop() {
        sessionQueue.async { [self] in
            detachReceiver()
            if captureSession.isRunning { captureSession.stopRunning() }
        }
    }

    private func detachReceiver() {
        output?.setSampleBufferDelegate(nil, queue: nil)
        receiver = nil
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
    private let receive: @MainActor @Sendable (Double) -> Void

    init(receive: @escaping @MainActor @Sendable (Double) -> Void) {
        self.receive = receive
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let contrast = LightContrast.ratio(pixelBuffer: pixelBuffer) else { return }
        Task { @MainActor [receive] in receive(contrast) }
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
        guard width > 0, height > 0, rowBytes >= width else { return nil }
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
                var sum = 0
                for row in rows {
                    let pixels = bytes + row * rowBytes
                    for column in columns {
                        sum += Int(pixels[column])
                    }
                }
                let average = Double(sum) / Double(rows.count * columns.count)
                minimum = min(minimum, average)
                maximum = max(maximum, average)
            }
        }
        return maximum / max(12, minimum)
    }
}
