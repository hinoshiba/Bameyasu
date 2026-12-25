import AVFoundation
import CoreFoundation
import Foundation
import os

struct SoundCalibration: Equatable, Sendable {
    static let trimKey = "soundCalibrationTrim"
    static let confirmationKey = "soundCalibrationConfirmed"
    static let trimRange = -20.0...20.0

    var trim: Double
    var isConfirmed: Bool

    init(defaults: UserDefaults) {
        // A missing trim is the original zero setting. A malformed one must
        // not turn into a confirmed reading through UserDefaults coercion.
        if let raw = defaults.object(forKey: Self.trimKey) {
            guard let number = raw as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  Self.trimRange.contains(number.doubleValue) else {
                trim = 0
                isConfirmed = false
                return
            }
            trim = number.doubleValue
        } else {
            trim = 0
        }
        let flag = defaults.object(forKey: Self.confirmationKey) as? NSNumber
        isConfirmed = flag.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
    }

    // Only persist explicit edits. Defaults can coalesce equal numbers and
    // booleans, so remove a mismatched type before replacing it (1 == true).
    func save(to defaults: UserDefaults) {
        guard Self.trimRange.contains(trim) else { return }
        if let flag = defaults.object(forKey: Self.confirmationKey) as? NSNumber,
           CFGetTypeID(flag) != CFBooleanGetTypeID() {
            defaults.removeObject(forKey: Self.confirmationKey)
        }
        if !isConfirmed { defaults.set(false, forKey: Self.confirmationKey) }
        if let number = defaults.object(forKey: Self.trimKey) as? NSNumber,
           CFGetTypeID(number) == CFBooleanGetTypeID() {
            defaults.removeObject(forKey: Self.trimKey)
        }
        defaults.set(trim, forKey: Self.trimKey)
        if isConfirmed { defaults.set(true, forKey: Self.confirmationKey) }
    }

    mutating func reset(in defaults: UserDefaults) {
        // A bad stored value can already look like zero/off in the UI.
        // Reset must clear it even if no onChange callback will run.
        defaults.removeObject(forKey: Self.confirmationKey)
        defaults.removeObject(forKey: Self.trimKey)
        trim = 0
        isConfirmed = false
    }

    // The tap used this snapshot for every sample, even if the settings
    // changed while permission or the countdown was pending.
    func isStillConfirmed(in defaults: UserDefaults) -> Bool {
        isConfirmed && self == Self(defaults: defaults)
    }
}

struct SoundReading: Equatable, Sendable {
    var estimatedDBA: Double?
    var rawDBFS: Double?
    var variation: Double

    static let empty = SoundReading(estimatedDBA: nil, rawDBFS: nil, variation: 0)
}

@MainActor
final class SoundMeter {
    private var run = MeasurementRun(SoundReading.empty)
    var reading: SoundReading { run.snapshot }
    var isRunning: Bool { run.isRunning }

    private let engine = AVAudioEngine()
    private var starts = SensorStartGate()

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
        let currentGeneration = try starts.begin()
        defer { starts.finish(currentGeneration) }
        let granted = await requestAccess()
        try Task.checkCancellation()
        guard starts.generation == currentGeneration else { throw CancellationError() }
        guard granted else { throw SensorStartError.permissionDenied }
        let next = MeasurementRun(SoundReading.empty)
        run = next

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

            let tap = SoundTap(sampleRate: format.sampleRate, trim: calibrationTrim, run: next)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 2_048, format: format) { @Sendable buffer, _ in
                tap.receive(buffer)
            }

            engine.prepare()
            next.start()
            do {
                try engine.start()
            } catch {
                next.stop()
                run = MeasurementRun(.empty)
                input.removeTap(onBus: 0)
                throw error
            }
        } catch {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            if let sensorError = error as? SensorStartError { throw sensorError }
            throw SensorStartError.configurationFailed
        }
    }

    func stop() {
        starts.cancel()
        guard isRunning else { return }
        run.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Only a numeric summary crosses from the tap to the countdown. Neither
/// an audio buffer nor a pending main-actor job outlives a callback.
struct SoundTap: Sendable {
    private struct Input {
        let analyzer: SoundAnalyzer
        var levels = SoundLevelWindow()
    }

    private let input: OSAllocatedUnfairLock<Input>
    private let trim: Double
    private let run: MeasurementRun<SoundReading>

    init(sampleRate: Double, trim: Double, run: MeasurementRun<SoundReading>) {
        // The stateful filter is created here and never escapes this lock.
        input = OSAllocatedUnfairLock(uncheckedState: Input(analyzer: SoundAnalyzer(sampleRate: sampleRate)))
        self.trim = trim
        self.run = run
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        // Do not wait on another callback or the UI. If a snapshot is
        // being read, the next summary still includes this sample.
        _ = input.withLockIfAvailableUnchecked { input in
            guard run.acceptsAudio, let dbfs = input.analyzer.level(in: buffer) else { return }
            run.publishIfAvailable(input.levels.append(dbfs: dbfs, trim: trim))
        }
    }
}

struct SoundLevelWindow {
    private var samples: [(level: Double, energy: Double)] = []

    init() {
        samples.reserveCapacity(40)
    }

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

extension SoundAnalyzer {
    func level(in buffer: AVAudioPCMBuffer) -> Double? {
        guard let firstChannel = buffer.floatChannelData?.pointee else { return nil }
        // AVAudioPCMBuffer spaces consecutive frames by stride in interleaved formats.
        let stride = buffer.stride
        let (count, overflow) = Int(buffer.frameLength).multipliedReportingOverflow(by: stride)
        guard stride > 0, !overflow else { return nil }
        return level(UnsafeBufferPointer(start: firstChannel, count: count), frameStride: stride)
    }
}

final class SoundAnalyzer {
    private let applyAWeighting: Bool
    private var filter = AWeighting()

    init(sampleRate: Double) {
        applyAWeighting = abs(sampleRate - 48_000) < 100
    }

    func level(_ samples: UnsafeBufferPointer<Float>) -> Double? {
        level(samples, frameStride: 1)
    }

    fileprivate func level(_ samples: UnsafeBufferPointer<Float>, frameStride: Int) -> Double? {
        guard !samples.isEmpty, frameStride > 0, samples.count.isMultiple(of: frameStride) else { return nil }
        // Keep history local to a buffer. A bad reading must not poison the next buffer.
        var next = filter
        var energy = 0.0
        for index in stride(from: 0, to: samples.count, by: frameStride) {
            let input = Double(samples[index])
            let weighted = applyAWeighting ? next.process(input) : input
            energy += weighted * weighted
        }
        guard energy.isFinite else { return nil }
        if applyAWeighting { filter = next }
        let frames = samples.count / frameStride
        return 20 * log10(max(sqrt(energy / Double(frames)), 0.000_000_1))
    }

    // Bilinear-transform coefficients for an IEC A-weighting curve at 48 kHz.
    // The filter shapes frequency response only; it does not calibrate SPL.
    private struct AWeighting {
        // Six previous inputs and outputs, newest first. Preserve summation order.
        private var x = (0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
        private var y = (0.0, 0.0, 0.0, 0.0, 0.0, 0.0)

        mutating func process(_ sample: Double) -> Double {
            var output = 0.2343017923 * sample
            output += -0.4686035846 * x.0
            output += -0.2343017923 * x.1
            output +=  0.9372071692 * x.2
            output += -0.2343017923 * x.3
            output += -0.4686035846 * x.4
            output +=  0.2343017923 * x.5
            output -= -4.1130434088 * y.0
            output -=  6.5531217527 * y.1
            output -= -4.9908492942 * y.2
            output -=  1.7857373029 * y.3
            output -= -0.2461905953 * y.4
            output -=  0.0112242500 * y.5

            x = (sample, x.0, x.1, x.2, x.3, x.4)
            y = (output, y.0, y.1, y.2, y.3, y.4)
            return output
        }
    }
}
