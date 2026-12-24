import CoreMotion
import Foundation

struct MotionReading: Equatable, Sendable {
    var vibrationRMS: Double?
    var tiltDegrees: Double

    static let empty = MotionReading(vibrationRMS: nil, tiltDegrees: 0)
}

@MainActor
final class MotionMeter: ObservableObject {
    @Published private(set) var reading = MotionReading.empty
    @Published private(set) var isRunning = false

    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.hinoshiba.bameyasu.motion"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private var samples = MotionWindow()
    private var generation: UInt64 = 0

    func start() throws {
        guard !isRunning else { return }
        guard manager.isDeviceMotionAvailable else { throw SensorStartError.hardwareUnavailable }
        reading = .empty
        samples = MotionWindow()
        generation &+= 1
        let current = generation
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
            guard let motion else { return }
            let acceleration = motion.userAcceleration
            let squared = acceleration.x * acceleration.x + acceleration.y * acceleration.y + acceleration.z * acceleration.z
            let gravityZ = min(1, max(-1, abs(motion.gravity.z)))
            let tilt = acos(gravityZ) * 180 / .pi

            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.generation == current else { return }
                self.reading = MotionReading(vibrationRMS: self.samples.append(squared: squared), tiltDegrees: tilt)
            }
        }
        isRunning = true
    }

    func stop() {
        generation &+= 1
        guard isRunning else { return }
        manager.stopDeviceMotionUpdates()
        isRunning = false
    }
}

struct MotionWindow {
    private var squaredAcceleration: [Double] = []
    private var sum = 0.0

    mutating func append(squared: Double) -> Double {
        // An eight-second reading at 30 Hz normally never fills the window.
        // On overrun, retain the original chronological summation order so
        // rounding at a score boundary cannot change the assessment.
        if squaredAcceleration.count == 300 {
            squaredAcceleration.removeFirst()
            sum = squaredAcceleration.reduce(0, +)
        }
        squaredAcceleration.append(squared)
        sum += squared
        return sqrt(sum / Double(squaredAcceleration.count))
    }
}
