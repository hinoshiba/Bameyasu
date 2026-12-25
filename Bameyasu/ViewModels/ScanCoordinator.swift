import Foundation

@MainActor
final class ScanCoordinator: ObservableObject {
    enum Stage: Int, CaseIterable {
        case intro
        case light
        case noise
        case stability
        case ergonomics
        case result

        var title: String {
            switch self {
            case .intro: L10n.text("60秒チェック", "60-second check")
            case .light: L10n.text("光を確認", "Check the light")
            case .noise: L10n.text("音を確認", "Check the sound")
            case .stability: L10n.text("机を確認", "Check the desk")
            case .ergonomics: L10n.text("配置を確認", "Check your setup")
            case .result: L10n.text("チェック完了", "Check complete")
            }
        }

        var icon: String {
            switch self {
            case .intro: "sparkles"
            case .light: "sun.max.fill"
            case .noise: "waveform"
            case .stability: "gyroscope"
            case .ergonomics: "figure.seated.side"
            case .result: "checkmark.seal.fill"
            }
        }
    }

    @Published private(set) var stage: Stage = .intro
    @Published private(set) var isMeasuring = false
    @Published private(set) var secondsRemaining = 0
    @Published private(set) var results: [MetricResult] = []
    @Published var checks = ErgonomicCheck.defaults
    @Published private(set) var assessment: EnvironmentAssessment?
    @Published var presentedError: String?

    let lightMeter: LightMeter
    let soundMeter = SoundMeter()
    let motionMeter = MotionMeter()

    private(set) var measurementTask: Task<Void, Never>?
    private var measurementID: UInt64 = 0

    init(lightMeter: LightMeter) {
        self.lightMeter = lightMeter
    }

    convenience init() {
        self.init(lightMeter: LightMeter())
    }

    var progress: Double {
        let measuredStages: [Stage] = [.light, .noise, .stability, .ergonomics]
        guard let index = measuredStages.firstIndex(of: stage) else {
            return stage == .result ? 1 : 0
        }
        let stageFraction = isMeasuring && secondsRemaining > 0
            ? 1 - Double(secondsRemaining) / Double(duration(for: stage))
            : 0
        return (Double(index) + stageFraction) / Double(measuredStages.count)
    }

    /// Buttons belong to the measurement the user saw. A delayed tap must
    /// not request another sensor or restart a cancelled measurement.
    struct SensorStep: Equatable {
        fileprivate let stage: Stage
        fileprivate let generation: UInt64
    }

    var availableStep: SensorStep? {
        guard !isMeasuring, stage == .light || stage == .noise || stage == .stability else { return nil }
        return SensorStep(stage: stage, generation: measurementID)
    }

    func begin() {
        guard stage == .intro else { return }
        stage = .light
    }

    func measure(_ step: SensorStep) {
        guard availableStep == step else { return }
        // Claim the stage before scheduling work. A second tap or a skip in
        // the same turn must not start a different sensor.
        isMeasuring = true
        secondsRemaining = duration(for: stage)
        measurementID &+= 1
        let id = measurementID
        measurementTask = Task { [weak self] in
            await self?.runMeasurement(id: id)
        }
    }

    func skip(_ step: SensorStep) {
        guard availableStep == step else { return }
        let reason = L10n.text("利用者がこの測定をスキップしました。", "This measurement was skipped.")
        switch stage {
        case .light: results.append(AssessmentEngine.unavailable(kind: .light, reason: reason))
        case .noise: results.append(AssessmentEngine.unavailable(kind: .noise, reason: reason))
        case .stability: results.append(AssessmentEngine.unavailable(kind: .stability, reason: reason))
        default: break
        }
        advance()
    }

    func finishErgonomics() {
        guard stage == .ergonomics else { return }
        results.removeAll { $0.kind == .ergonomics }
        results.append(AssessmentEngine.ergonomicsResult(checks: checks))
        let finished = AssessmentEngine.assessment(metrics: results, checks: checks)
        assessment = finished
        stage = .result
    }

    func cancel() {
        measurementID &+= 1
        measurementTask?.cancel()
        measurementTask = nil
        isMeasuring = false
        secondsRemaining = 0
        lightMeter.stop()
        soundMeter.stop()
        motionMeter.stop()
    }

    private func runMeasurement(id: UInt64) async {
        guard measurementID == id else { return }
        defer {
            if measurementID == id {
                measurementTask = nil
                isMeasuring = false
                if secondsRemaining != 0 { secondsRemaining = 0 }
            }
        }

        do {
            try Task.checkCancellation()
            switch stage {
            case .light:
                try await lightMeter.start()
                try await countDown()
                try Task.checkCancellation()
                let reading = lightMeter.reading
                lightMeter.stop()
                if let lux = reading.estimatedLux {
                    results.append(AssessmentEngine.lightResult(lux: lux, contrastRatio: reading.contrastRatio))
                } else {
                    results.append(AssessmentEngine.unavailable(
                        kind: .light,
                        reason: L10n.text("カメラ露出が安定しませんでした。向きを変えて再測定してください。", "Camera exposure did not stabilize. Try again with a different angle.")
                    ))
                }
            case .noise:
                let defaults = UserDefaults.standard
                let calibration = SoundCalibration(defaults: defaults)
                try await soundMeter.start(calibrationTrim: calibration.trim)
                try await countDown()
                try Task.checkCancellation()
                let reading = soundMeter.reading
                soundMeter.stop()
                if let decibels = reading.estimatedDBA {
                    results.append(AssessmentEngine.noiseResult(
                        decibels: decibels,
                        isCalibrated: calibration.isStillConfirmed(in: defaults)
                    ))
                } else {
                    results.append(AssessmentEngine.unavailable(
                        kind: .noise,
                        reason: L10n.text("十分な音声サンプルを取得できませんでした。", "Not enough audio samples were available.")
                    ))
                }
            case .stability:
                try motionMeter.start()
                try await countDown()
                try Task.checkCancellation()
                let reading = motionMeter.reading
                motionMeter.stop()
                if let vibration = reading.vibrationRMS {
                    results.append(AssessmentEngine.stabilityResult(
                        vibrationRMS: vibration,
                        tiltDegrees: reading.tiltDegrees
                    ))
                } else {
                    results.append(AssessmentEngine.unavailable(
                        kind: .stability,
                        reason: L10n.text("モーションデータを取得できませんでした。", "Motion data was unavailable.")
                    ))
                }
            default:
                return
            }
            advance()
        } catch {
            // A cancelled permission request may complete after the user
            // starts again. Only the owning task may stop or advance a stage.
            guard measurementID == id else { return }
            stopActiveSensor()
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            let kind: MetricKind?
            switch stage {
            case .light: kind = .light
            case .noise: kind = .noise
            case .stability: kind = .stability
            default: kind = nil
            }
            if let kind {
                results.append(AssessmentEngine.unavailable(kind: kind, reason: error.localizedDescription))
            }
            presentedError = error.localizedDescription
            advance()
        }
    }

    private func countDown() async throws {
        try Task.checkCancellation()
        // Start only after the sensor is ready. Main-actor work between
        // updates must not extend the next sampling interval.
        let clock = ContinuousClock()
        var countdown = MeasurementCountdown(seconds: secondsRemaining, start: clock.now)
        while countdown.secondsRemaining > 0 {
            try await clock.sleep(until: countdown.nextTick)
            try Task.checkCancellation()
            countdown.refresh(at: clock.now)
            if secondsRemaining != countdown.secondsRemaining {
                secondsRemaining = countdown.secondsRemaining
            }
        }
    }

    private func duration(for stage: Stage) -> Int {
        switch stage {
        case .light: 10
        case .noise: 15
        case .stability: 8
        default: 1
        }
    }

    private func advance() {
        switch stage {
        case .intro: stage = .light
        case .light: stage = .noise
        case .noise: stage = .stability
        case .stability: stage = .ergonomics
        case .ergonomics, .result: break
        }
    }

    private func stopActiveSensor() {
        switch stage {
        case .light: lightMeter.stop()
        case .noise: soundMeter.stop()
        case .stability: motionMeter.stop()
        default: break
        }
    }
}

struct MeasurementCountdown {
    private let deadline: ContinuousClock.Instant
    private(set) var secondsRemaining: Int

    init(seconds: Int, start: ContinuousClock.Instant) {
        secondsRemaining = max(0, seconds)
        deadline = start.advanced(by: .seconds(secondsRemaining))
    }

    var nextTick: ContinuousClock.Instant {
        guard secondsRemaining > 0 else { return deadline }
        return deadline.advanced(by: .seconds(1 - secondsRemaining))
    }

    mutating func refresh(at now: ContinuousClock.Instant) {
        // Coalesce missed ticks into one UI update. Each scan has at most
        // 15 ticks, all anchored to the original deadline.
        while secondsRemaining > 0 && now >= nextTick {
            secondsRemaining -= 1
        }
    }
}
