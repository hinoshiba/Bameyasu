import AVFoundation
import Foundation

struct SoundReading: Equatable, Sendable {
    var estimatedDBA: Double?
    var rawDBFS: Double?
    var variation: Double

    static let empty = SoundReading(estimatedDBA: nil, rawDBFS: nil, variation: 0)
}

@MainActor
final class SoundMeter: ObservableObject {
    @Published private(set) var reading = SoundReading.empty
    @Published private(set) var isRunning = false

    private let engine = AVAudioEngine()
    private var levels = SoundLevelWindow()
    private var generation: UInt64 = 0

    private let requestAccess: @MainActor () async -> Bool

    init(requestAccess: @escaping @MainActor () async -> Bool = {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }) {
        self.requestAccess = requestAccess
    }

    func start(calibrationTrim: Double) async throws {
        guard !isRunning else { return }
        try Task.checkCancellation()
        generation &+= 1
        let currentGeneration = generation
        let granted = await requestAccess()
        try Task.checkCancellation()
        guard generation == currentGeneration else { throw CancellationError() }
        guard granted else { throw SensorStartError.permissionDenied }
        reading = .empty
        levels = SoundLevelWindow()

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: [])
            try session.setPreferredSampleRate(48_000)
            try session.setActive(true)
            if let builtInMicrophone = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try session.setPreferredInput(builtInMicrophone)
            }

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw SensorStartError.hardwareUnavailable
            }

            // Only the tap uses this filter. Consume the borrowed channel while
            // the audio buffer is valid and pass only the scalar to the UI.
            let analyzer = SoundAnalyzer(sampleRate: format.sampleRate)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, _ in
                guard let channel = buffer.floatChannelData?.pointee,
                      let dbfs = analyzer.level(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
                else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.generation == currentGeneration else { return }
                    self.reading = self.levels.append(dbfs: dbfs, trim: calibrationTrim)
                }
            }

            engine.prepare()
            do {
                try engine.start()
            } catch {
                input.removeTap(onBus: 0)
                throw error
            }
            isRunning = true
        } catch {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            if let sensorError = error as? SensorStartError { throw sensorError }
            throw SensorStartError.configurationFailed
        }
    }

    func stop() {
        generation &+= 1
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        isRunning = false
    }
}

struct SoundLevelWindow {
    private var samples: [(level: Double, energy: Double)] = []

    mutating func append(dbfs: Double, trim: Double) -> SoundReading {
        // The 100 dB device-dependent reference is not a calibration.
        let estimate = min(120, max(20, dbfs + 100 + trim))
        if samples.count == 40 { samples.removeFirst() }
        samples.append((estimate, pow(10, estimate / 10)))
        // Preserve chronological summation across large dynamic ranges.
        let meanEnergy = samples.reduce(0) { $0 + $1.energy } / Double(samples.count)
        let equivalent = 10 * log10(max(meanEnergy, 0.000_000_1))
        let variation = samples.reduce(0) { $0 + abs($1.level - equivalent) } / Double(samples.count)
        return SoundReading(estimatedDBA: equivalent, rawDBFS: dbfs, variation: variation)
    }
}

final class SoundAnalyzer {
    private let applyAWeighting: Bool

    init(sampleRate: Double) {
        applyAWeighting = abs(sampleRate - 48_000) < 100
    }

    func level(_ samples: UnsafeBufferPointer<Float>) -> Double? {
        guard !samples.isEmpty else { return nil }
        var energy = 0.0
        for sample in samples {
            let input = Double(sample)
            let weighted = applyAWeighting ? process(input) : input
            energy += weighted * weighted
        }
        return 20 * log10(max(sqrt(energy / Double(samples.count)), 0.000_000_1))
    }


    // Bilinear-transform coefficients for an IEC A-weighting curve at 48 kHz.
    // The filter shapes frequency response only; it does not calibrate SPL.
    private let numerator = [
        0.2343017923, -0.4686035846, -0.2343017923,
        0.9372071692, -0.2343017923, -0.4686035846, 0.2343017923
    ]
    private let denominator = [
        1.0, -4.1130434088, 6.5531217527, -4.9908492942,
        1.7857373029, -0.2461905953, 0.0112242500
    ]
    private var inputHistory = Array(repeating: 0.0, count: 7)
    private var outputHistory = Array(repeating: 0.0, count: 7)

    private func process(_ sample: Double) -> Double {
        for index in stride(from: inputHistory.count - 1, through: 1, by: -1) {
            inputHistory[index] = inputHistory[index - 1]
            outputHistory[index] = outputHistory[index - 1]
        }
        inputHistory[0] = sample

        var output = 0.0
        for index in numerator.indices {
            output += numerator[index] * inputHistory[index]
        }
        for index in 1..<denominator.count {
            output -= denominator[index] * outputHistory[index]
        }
        outputHistory[0] = output
        return output
    }
}
