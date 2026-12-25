import AVFoundation
import XCTest
@testable import Bameyasu

final class AssessmentEngineTests: XCTestCase {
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

    func testLightAtMinimumGuidelineGetsFullIlluminationScore() {
        let result = AssessmentEngine.lightResult(lux: 300, contrastRatio: 1.5)
        XCTAssertEqual(result.score, 100)
        XCTAssertEqual(result.confidence, .estimated)
    }

    func testStrongContrastReducesLightScoreSeparately() {
        let result = AssessmentEngine.lightResult(lux: 500, contrastRatio: 4.2)
        XCTAssertEqual(result.score, 80)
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
