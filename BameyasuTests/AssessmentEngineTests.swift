import AVFoundation
import XCTest
@testable import Bameyasu

final class AssessmentEngineTests: XCTestCase {
    func testTapPublishesEveryValidWindowWithoutWaitingForTheMainQueue() throws {
        for rate in [44_100.0, 48_000.0] {
            for interleaved in [false, true] {
                let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                                        channels: 2, interleaved: interleaved))
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
                let channels = try XCTUnwrap(buffer.floatChannelData)
                let run = MeasurementRun(SoundReading.empty)
                let tap = SoundTap(sampleRate: rate, trim: -4, run: run)
                let reference = SoundAnalyzer(sampleRate: rate)
                var window = SoundLevelWindow()
                run.start()
                tap.receive(buffer)
                XCTAssertEqual(run.snapshot, .empty)
                for index in 0..<125 {
                    let count = index + 1
                    buffer.frameLength = AVAudioFrameCount(count)
                    for frame in 0..<count {
                        channels[0][frame * buffer.stride] = Float((index + frame) % 37 - 18) / 32
                        channels[1][frame * buffer.stride] = .nan
                    }
                    if index.isMultiple(of: 7) {
                        let saved = channels[0][0]
                        channels[0][0] = .infinity
                        let previous = run.snapshot
                        tap.receive(buffer)
                        XCTAssertEqual(run.snapshot, previous)
                        channels[0][0] = saved
                    }
                    let dbfs = try XCTUnwrap(reference.level(in: buffer))
                    tap.receive(buffer)
                    XCTAssertEqual(run.snapshot, window.append(dbfs: dbfs, trim: -4))
                }
                run.stop()
                let last = run.snapshot
                buffer.frameLength = 1
                channels[0][0] = 0
                tap.receive(buffer)
                XCTAssertEqual(run.snapshot, last)

                let fresh = MeasurementRun(SoundReading.empty)
                fresh.start()
                SoundTap(sampleRate: rate, trim: 0, run: fresh).receive(buffer)
                XCTAssertEqual(fresh.snapshot.rawDBFS, -140)
                XCTAssertEqual(run.snapshot, last)
            }
        }
    }

    func testAQuietFirstBufferNeverInheritsEarlierAudio() throws {
        for rate in [44_100.0, 48_000.0] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32))
            let samples = try XCTUnwrap(pcm.floatChannelData?.pointee)
            pcm.frameLength = 32
            let run = MeasurementRun(SoundReading.empty)
            let tap = SoundTap(sampleRate: rate, trim: 0, run: run)

            for frame in 0..<32 { samples[frame] = 0.5 }
            tap.receive(pcm)
            XCTAssertEqual(run.snapshot, .empty)
            run.start()
            for frame in 0..<32 { samples[frame] = 0 }
            tap.receive(pcm)
            var expected = SoundLevelWindow()
            XCTAssertEqual(run.snapshot, expected.append(dbfs: -140, trim: 0))
            run.stop()
            let last = run.snapshot
            samples[0] = 0.25
            tap.receive(pcm)
            XCTAssertEqual(run.snapshot, last)
        }
    }

    func testTapRetainsWindowWhileUIReadsAndRejectsPublicationAfterStop() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        buffer.frameLength = 1
        let channel = try XCTUnwrap(buffer.floatChannelData?.pointee)
        let run = MeasurementRun(SoundReading.empty)
        let tap = SoundTap(sampleRate: format.sampleRate, trim: 0, run: run)
        run.start()

        let busy = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            run.record { _ in
                busy.signal()
                if resume.wait(timeout: .now() + 5) == .timedOut {
                    XCTFail("Tap blocked on the snapshot reader")
                }
            }
            done.signal()
        }
        XCTAssertEqual(busy.wait(timeout: .now() + 5), .success)
        channel[0] = 1
        tap.receive(buffer)
        resume.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(run.snapshot, .empty)

        channel[0] = 0
        tap.receive(buffer)
        var expected = SoundLevelWindow()
        _ = expected.append(dbfs: 0, trim: 0)
        XCTAssertEqual(run.snapshot, expected.append(dbfs: -140, trim: 0))
        run.stop()
        let last = run.snapshot
        tap.receive(buffer)
        XCTAssertEqual(run.snapshot, last)
    }

    func testSoundWindowMatchesReferenceAcrossEvictionsAndClipping() throws {
        var window = SoundLevelWindow()
        var levels: [Double] = []
        for index in 0..<125 {
            let dbfs = Double((index * 17) % 150 - 130)
            let reading = window.append(dbfs: dbfs, trim: 4)
            levels.append(min(120, max(20, dbfs + 104)))
            let tail = levels.suffix(40)
            let expected = 10 * log10(tail.map { pow(10, $0 / 10) }.reduce(0, +) / Double(tail.count))
            let variation = tail.map { abs($0 - expected) }.reduce(0, +) / Double(tail.count)
            XCTAssertEqual(try XCTUnwrap(reading.estimatedDBA), expected, accuracy: 1e-10)
            XCTAssertEqual(reading.variation, variation, accuracy: 1e-10)
            XCTAssertEqual(reading.rawDBFS, dbfs)
        }
    }

    func testSoundAnalyzerHandlesEmptyBuffersAndKeepsFilterStatePerTap() throws {
        let plain = SoundAnalyzer(sampleRate: 44_100)
        let weighted = SoundAnalyzer(sampleRate: 48_000)
        let empty: [Float] = []
        XCTAssertNil(empty.withUnsafeBufferPointer(plain.level))
        let sample: [Float] = [0.5]
        let silence: [Float] = [0]
        XCTAssertEqual(try XCTUnwrap(sample.withUnsafeBufferPointer(plain.level)), 20 * log10(0.5), accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(sample.withUnsafeBufferPointer(weighted.level)),
                       20 * log10(0.5 * 0.2343017923), accuracy: 1e-10)
        XCTAssertGreaterThan(try XCTUnwrap(silence.withUnsafeBufferPointer(weighted.level)), -140)
        let fresh = SoundAnalyzer(sampleRate: 48_000)
        XCTAssertEqual(silence.withUnsafeBufferPointer(fresh.level), -140)
    }

    func testSoundFilterMatchesReferenceAcrossRateBoundariesAndBufferSizes() throws {
        // The original direct-form filter is a reference for arithmetic order and continuity.
        let numerator = [0.2343017923, -0.4686035846, -0.2343017923, 0.9372071692,
                         -0.2343017923, -0.4686035846, 0.2343017923]
        let denominator = [1.0, -4.1130434088, 6.5531217527, -4.9908492942,
                           1.7857373029, -0.2461905953, 0.0112242500]
        let sizes = [1, 2, 6, 7, 8, 13, 512, 2_048, 127, 1]
        for rate in [47_900.0, 47_900.01, 48_000.0, 48_099.99, 48_100.0] {
            let analyzer = SoundAnalyzer(sampleRate: rate)
            var x = Array(repeating: 0.0, count: 7)
            var y = x
            for size in sizes {
                let samples = (0..<size).map { Float(($0 * 37) % 97 - 48) / 128 }
                var energy = 0.0
                for sample in samples {
                    var value = Double(sample)
                    if rate > 47_900 && rate < 48_100 {
                        x.insert(value, at: 0)
                        x.removeLast()
                        y.insert(0, at: 0)
                        y.removeLast()
                        for k in 0..<7 { y[0] += numerator[k] * x[k] }
                        for k in 1..<7 { y[0] -= denominator[k] * y[k] }
                        value = y[0]
                    }
                    energy += value * value
                }
                let expected = 20 * log10(max(sqrt(energy / Double(size)), 0.000_000_1))
                let actual = try XCTUnwrap(samples.withUnsafeBufferPointer(analyzer.level))
                XCTAssertEqual(actual, expected, accuracy: 1e-10, "rate=\(rate), size=\(size)")
            }
        }
    }

    func testInvalidSoundBufferIsDiscardedWithoutChangingHistory() throws {
        for rate in [44_100.0, 48_000.0] {
            let analyzer = SoundAnalyzer(sampleRate: rate)
            let reference = SoundAnalyzer(sampleRate: rate)
            let valid: [Float] = [0.125, 0.25, -0.25, 0.0]
            for invalid in [Float.nan, .infinity, -.infinity] {
                let bad: [Float] = [-0.5, invalid, 0.5]
                XCTAssertNil(bad.withUnsafeBufferPointer(analyzer.level))
                let actual = try XCTUnwrap(valid.withUnsafeBufferPointer(analyzer.level))
                XCTAssertEqual(actual, valid.withUnsafeBufferPointer(reference.level))
            }
        }
    }

    func testSoundMeterFollowsOnlyFirstChannelAndValidFrames() throws {
        let samples: [Float] = [0.25, -0.1, 0, 0.5, -0.25]
        for interleaved in [false, true] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                    sampleRate: 48_000, channels: 2, interleaved: interleaved))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16))
            let analyzer = SoundAnalyzer(sampleRate: format.sampleRate)
            XCTAssertNil(analyzer.level(in: buffer))
            buffer.frameLength = AVAudioFrameCount(samples.count)
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for index in samples.indices {
                channels[0][index * buffer.stride] = samples[index]
                channels[1][index * buffer.stride] = .nan
            }
            let expected = SoundAnalyzer(sampleRate: format.sampleRate)
            XCTAssertEqual(try XCTUnwrap(analyzer.level(in: buffer)),
                           try XCTUnwrap(samples.withUnsafeBufferPointer(expected.level)))
        }
    }

    func testInvalidReadingsAreUnavailableInsteadOfReceivingScores() {
        for number in [Double.nan, .infinity, -.infinity] {
            let invalid = [
                AssessmentEngine.lightResult(lux: number, contrastRatio: 1),
                AssessmentEngine.lightResult(lux: 500, contrastRatio: number),
                AssessmentEngine.noiseResult(decibels: number, isCalibrated: true),
                AssessmentEngine.stabilityResult(vibrationRMS: number, tiltDegrees: 0),
                AssessmentEngine.stabilityResult(vibrationRMS: 0, tiltDegrees: number)
            ]
            for result in invalid {
                XCTAssertNil(result.score)
                XCTAssertNil(result.value)
            }
        }
        XCTAssertNil(AssessmentEngine.lightResult(lux: -1, contrastRatio: 1).score)
        XCTAssertNil(AssessmentEngine.lightResult(lux: 100, contrastRatio: -1).score)
        XCTAssertNil(AssessmentEngine.stabilityResult(vibrationRMS: -1, tiltDegrees: 0).score)
        XCTAssertNil(AssessmentEngine.lightResult(lux: .greatestFiniteMagnitude, contrastRatio: 1).score)
        XCTAssertNil(AssessmentEngine.noiseResult(decibels: .greatestFiniteMagnitude, isCalibrated: false).score)
    }

    func testChecklistDetailUsesTheRightCountOrderInEachLanguage() {
        var checks = Array(ErgonomicCheck.defaults.prefix(3))
        checks[0].isSatisfied = true
        let result = AssessmentEngine.ergonomicsResult(checks: checks)
        XCTAssertEqual(result.score, 33)
        XCTAssertEqual(result.detail, L10n.text("3項目中1項目を確認しました。", "1 of 3 checks satisfied."))
    }

    func testLegacyExtremeValueDoesNotRequireAForcedIntegerConversion() throws {
        let metric = MetricResult(
            kind: .light, value: Double.greatestFiniteMagnitude, unit: "lx", score: 100,
            summary: "", detail: "", confidence: .estimated, sourceIDs: []
        )
        let stored = try JSONEncoder().encode(metric)
        let reloaded = try JSONDecoder().decode(MetricResult.self, from: stored)
        XCTAssertEqual(reloaded.valueLabel, L10n.text("未測定", "Not measured"))
        XCTAssertNil(reloaded.usableScore)
        XCTAssertEqual(reloaded.score, 100)
        XCTAssertEqual(AssessmentEngine.lightResult(lux: 300.5, contrastRatio: 1).valueLabel, "301 lx")
        XCTAssertEqual(AssessmentEngine.stabilityResult(vibrationRMS: 0.005, tiltDegrees: 1).valueLabel, "0.005 g RMS")
    }

    func testAnOutOfRangeScoreCannotDistortTheWeightedResult() {
        let invalid = metric(kind: .light, score: Int.max, confidence: .estimated)
        let valid = metric(kind: .ergonomics, score: 60, confidence: .guidance)
        let result = AssessmentEngine.assessment(metrics: [invalid, valid], checks: [])
        XCTAssertEqual(result.score, 60)
        XCTAssertFalse(result.hasSufficientCoverage)
    }

    func testMissingOrImpossibleLegacyValuesDoNotCountAsMeasurements() {
        for (kind, value): (MetricKind, Double?) in [
            (.light, nil), (.light, -1), (.stability, -0.1),
            (.noise, nil), (.ergonomics, -1), (.ergonomics, 101)
        ] {
            let saved = MetricResult(
                kind: kind, value: value, unit: "", score: 100,
                summary: "", detail: "", confidence: .estimated, sourceIDs: []
            )
            XCTAssertNil(saved.usableScore)
            XCTAssertEqual(saved.valueLabel, L10n.text("未測定", "Not measured"))
            XCTAssertEqual(saved.value, value)
        }
        XCTAssertEqual(AssessmentEngine.lightResult(lux: 0, contrastRatio: 1).usableScore, 0)
        XCTAssertNotNil(AssessmentEngine.noiseResult(decibels: -1, isCalibrated: true).usableScore)
    }

    func testLightAtMinimumGuidelineGetsFullIlluminationScore() {
        let result = AssessmentEngine.lightResult(lux: 300, contrastRatio: 1.5)
        XCTAssertEqual(result.score, 100)
        XCTAssertEqual(result.confidence, .estimated)
    }

    func testStrongContrastReducesLightScoreSeparately() {
        let result = AssessmentEngine.lightResult(lux: 500, contrastRatio: 4.2)
        XCTAssertEqual(result.score, 80)
    }

    func testCalibrationPreservesValidSettingsAndRequiresTheSameConfirmedTrim() throws {
        let suite = "CalibrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = SoundCalibration(defaults: defaults)
        XCTAssertEqual(initial.trim, 0)
        XCTAssertFalse(initial.isConfirmed)
        defaults.set(true, forKey: "soundCalibrationConfirmed")
        XCTAssertFalse(initial.isStillConfirmed(in: defaults))
        XCTAssertTrue(SoundCalibration(defaults: defaults).isStillConfirmed(in: defaults))

        for value in [-20.0, -7.5, 0, 0.25, 20] {
            defaults.set(value, forKey: "soundCalibrationTrim")
            let start = SoundCalibration(defaults: defaults)
            XCTAssertEqual(start.trim, value)
            XCTAssertTrue(start.isStillConfirmed(in: defaults))
            defaults.set(3, forKey: "soundCalibrationTrim")
            XCTAssertFalse(start.isStillConfirmed(in: defaults))
        }
        let start = SoundCalibration(defaults: defaults)
        defaults.set(false, forKey: "soundCalibrationConfirmed")
        XCTAssertFalse(start.isStillConfirmed(in: defaults))
    }

    func testInvalidCalibrationCannotInfluenceTheOverallScore() throws {
        let suite = "CalibrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SoundCalibration.confirmationKey)
        let light = metric(kind: .light, score: 80, confidence: .estimated)
        let invalid: [Any] = [-20.01, 20.01, Double.nan, Double.infinity, -Double.infinity,
                              true, false, "10.5", ["bad"], ["a": 1]]
        for value in invalid {
            defaults.set(value, forKey: SoundCalibration.trimKey)
            let calibration = SoundCalibration(defaults: defaults)
            XCTAssertEqual(calibration.trim, 0)
            XCTAssertFalse(calibration.isConfirmed)
            let noise = AssessmentEngine.noiseResult(
                decibels: 95, isCalibrated: calibration.isStillConfirmed(in: defaults)
            )
            XCTAssertEqual(noise.confidence, .estimated)
            XCTAssertEqual(AssessmentEngine.assessment(metrics: [light, noise], checks: []).score, 80)
        }

        defaults.set(5, forKey: SoundCalibration.trimKey)
        let invalidFlags: [Any] = [1, 1.0, 2, "true", "YES", [true]]
        for value in invalidFlags {
            defaults.removeObject(forKey: SoundCalibration.confirmationKey)
            defaults.set(value, forKey: SoundCalibration.confirmationKey)
            let calibration = SoundCalibration(defaults: defaults)
            XCTAssertEqual(calibration.trim, 5)
            XCTAssertFalse(calibration.isConfirmed)
        }
    }

    func testExplicitEditsCanReplaceMistypedNumbersAndBooleans() throws {
        let suite = "CalibrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SoundCalibration.trimKey)
        defaults.set(1, forKey: SoundCalibration.confirmationKey)
        var calibration = SoundCalibration(defaults: defaults)
        XCTAssertEqual(calibration.trim, 0)
        XCTAssertFalse(calibration.isConfirmed)
        calibration.reset(in: defaults)
        XCTAssertNil(defaults.object(forKey: SoundCalibration.trimKey))
        XCTAssertNil(defaults.object(forKey: SoundCalibration.confirmationKey))
        defaults.set(true, forKey: SoundCalibration.trimKey)
        defaults.set(1, forKey: SoundCalibration.confirmationKey)
        calibration.trim = 1
        calibration.isConfirmed = true
        calibration.save(to: defaults)
        XCTAssertEqual(SoundCalibration(defaults: defaults), calibration)

        defaults.set(123.5, forKey: SoundCalibration.trimKey)
        calibration = SoundCalibration(defaults: defaults)
        calibration.trim = -5
        calibration.save(to: defaults)
        XCTAssertEqual(SoundCalibration(defaults: defaults).trim, -5)
        XCTAssertFalse(SoundCalibration(defaults: defaults).isConfirmed)
        calibration.trim = .nan
        calibration.save(to: defaults)
        XCTAssertEqual(SoundCalibration(defaults: defaults).trim, -5)
    }

    func testUncalibratedSoundIsAlwaysMarkedEstimated() {
        let result = AssessmentEngine.noiseResult(decibels: 88, isCalibrated: false)
        XCTAssertEqual(result.confidence, .estimated)
        XCTAssertTrue(result.unit.contains("*"))
    }

    func testComparisonCalibratedSoundIsMarkedCalibrated() {
        let result = AssessmentEngine.noiseResult(decibels: 55, isCalibrated: true)
        XCTAssertEqual(result.confidence, .calibrated)
    }

    func testOverallScoreExcludesUncalibratedSoundAndVibration() {
        let light = metric(kind: .light, score: 80, confidence: .estimated)
        let noise = metric(kind: .noise, score: 10, confidence: .estimated)
        let stability = metric(kind: .stability, score: 10, confidence: .estimated)
        let ergonomics = metric(kind: .ergonomics, score: 60, confidence: .guidance)

        let result = AssessmentEngine.assessment(metrics: [light, noise, stability, ergonomics], checks: [])
        XCTAssertEqual(result.score, 72)
        XCTAssertEqual(result.algorithmVersion, "0.1.0")
    }

    func testUnavailableMetricDoesNotCountAsGoodOrZero() {
        let light = metric(kind: .light, score: 100, confidence: .estimated)
        let unavailable = AssessmentEngine.unavailable(kind: .ergonomics, reason: "not measured")
        let result = AssessmentEngine.assessment(metrics: [light, unavailable], checks: [])
        XCTAssertEqual(result.score, 100)
        XCTAssertFalse(result.hasSufficientCoverage)
    }

    func testCoverageRequiresBothLightAndErgonomics() {
        let light = metric(kind: .light, score: 90, confidence: .estimated)
        let ergonomics = metric(kind: .ergonomics, score: 80, confidence: .guidance)
        let result = AssessmentEngine.assessment(metrics: [light, ergonomics], checks: [])
        XCTAssertTrue(result.hasSufficientCoverage)
    }

    func testAssessmentRoundTripsThroughJSON() throws {
        let original = AssessmentEngine.assessment(
            metrics: [metric(kind: .light, score: 90, confidence: .estimated)],
            checks: []
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let data = try encoder.encode(original)
        let decoded = try decoder.decode(EnvironmentAssessment.self, from: data)
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.score, original.score)
        XCTAssertEqual(decoded.metrics, original.metrics)
        XCTAssertEqual(decoded.recommendations, original.recommendations)
        XCTAssertEqual(decoded.algorithmVersion, original.algorithmVersion)
        XCTAssertEqual(decoded.measuredAt.timeIntervalSince1970, original.measuredAt.timeIntervalSince1970, accuracy: 1)
    }

    private func metric(
        kind: MetricKind,
        score: Int,
        confidence: MeasurementConfidence
    ) -> MetricResult {
        MetricResult(
            kind: kind,
            value: Double(score),
            unit: "",
            score: score,
            summary: "",
            detail: "",
            confidence: confidence,
            sourceIDs: []
        )
    }
}
