import CoreMotion
import Foundation

struct MotionReading: Equatable, Sendable {
    var vibrationRMS: Double?
    var tiltDegrees: Double

    static let empty = MotionReading(vibrationRMS: nil, tiltDegrees: 0)
}

@MainActor
final class MotionMeter {
    private var run = MeasurementRun(MotionWindow())
    var reading: MotionReading { run.snapshot.reading }
    var isRunning: Bool { run.isRunning }

    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.hinoshiba.bameyasu.motion"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    func start() throws {
        guard !isRunning else { return }
        guard manager.isDeviceMotionAvailable else { throw SensorStartError.hardwareUnavailable }
        let next = MeasurementRun(MotionWindow())
        run = next
        next.start()
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { motion, _ in
            guard let motion else { return }
            let acceleration = motion.userAcceleration
            let x = acceleration.x, y = acceleration.y, z = acceleration.z
            let gravityZ = motion.gravity.z
            next.record { $0.record(x: x, y: y, z: z, gravityZ: gravityZ) }
        }
    }

    func stop() {
        guard isRunning else { return }
        run.stop()
        manager.stopDeviceMotionUpdates()
    }
}

struct MotionWindow: Sendable {
    private(set) var reading = MotionReading.empty
    private static let capacity = 300
    private var squaredAcceleration: [Double] = []
    private var sum = 0.0

    mutating func record(x: Double, y: Double, z: Double, gravityZ: Double) {
        let squared = x * x + y * y + z * z
        // Leave headroom for rounding when summing a full window.
        let limit = Double.greatestFiniteMagnitude / Double(Self.capacity + 1)
        guard squared.isFinite, squared <= limit, gravityZ.isFinite else { return }
        let tilt = acos(min(1, abs(gravityZ))) * 180 / .pi
        reading = MotionReading(vibrationRMS: append(squared: squared), tiltDegrees: tilt)
    }

    mutating func append(squared: Double) -> Double {
        // An eight-second reading at 30 Hz normally never fills the window.
        // On overrun, retain the original chronological summation order so
        // rounding at a score boundary cannot change the assessment.
        if squaredAcceleration.count == Self.capacity {
            squaredAcceleration.removeFirst()
            sum = squaredAcceleration.reduce(0, +)
        }
        squaredAcceleration.append(squared)
        sum += squared
        return sqrt(sum / Double(squaredAcceleration.count))
    }
}
