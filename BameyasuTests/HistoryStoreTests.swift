import Foundation
import UIKit
import XCTest
@testable import Bameyasu

final class HistoryStoreTests: XCTestCase {
#if DEBUG && targetEnvironment(simulator)
    @MainActor
    func testHostedUnitTestsStartWithoutTheRegularApp() {
        XCTAssertTrue(UnitTestHost.started)
    }
#endif

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func assessment(_ index: Int) -> EnvironmentAssessment {
        EnvironmentAssessment(
            measuredAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index)),
            score: 50, metrics: [], recommendations: [], checks: []
        )
    }

    @MainActor
    func testProtectedHistoryReleasesRowsAndWaitsForUnlockEvenWhileFileIsReadable() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let saved = assessment(1)
        try writeLegacyHistory([saved, saved, assessment(2)], at: url)
        let original = try Data(contentsOf: url)
        let store = HistoryStore(directory: directory, protectedDataAvailable: false)
        XCTAssertFalse(store.isLoaded)
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertFalse(store.add(assessment(3)))
        store.updateProtectedDataAvailability(true)
        let displayed = store.rows
        XCTAssertEqual(Set(displayed.map(\.id)).count, 3)
        let selected = try XCTUnwrap(displayed.last?.id)
        XCTAssertEqual(store.assessment(for: selected), saved)
        for _ in 0..<2 {
            store.updateProtectedDataAvailability(false)
            store.loadIfNeeded()
            XCTAssertFalse(store.isLoaded)
            XCTAssertTrue(store.rows.isEmpty)
            XCTAssertTrue(store.trend.isEmpty)
            XCTAssertNil(store.assessment(for: selected))
            XCTAssertFalse(store.delete(at: [0], from: displayed))
            XCTAssertFalse(store.add(assessment(3)))
            XCTAssertEqual(try Data(contentsOf: url), original)
            store.updateProtectedDataAvailability(true)
            XCTAssertEqual(store.rows.map(\.id), displayed.map(\.id))
            XCTAssertEqual(store.assessment(for: selected), saved)
        }
        XCTAssertTrue(store.delete(at: [2]))
        XCTAssertNil(store.assessment(for: selected))
        XCTAssertEqual(store.assessments, [displayed[0].assessment, saved])
    }

    @MainActor
    func testReturningToChangedHistoryRetiresOldDetailAndStaleListActions() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let first = assessment(4)
        let store = HistoryStore(directory: directory)
        XCTAssertTrue(store.add(first))
        let displayed = store.rows
        let selection = try XCTUnwrap(displayed.first?.id)
        store.updateProtectedDataAvailability(true)
        XCTAssertEqual(store.assessment(for: selection), first)

        let replacement = EnvironmentAssessment(
            id: first.id, measuredAt: first.measuredAt, score: 25, metrics: [], recommendations: [], checks: []
        )
        try writeLegacyHistory([replacement], at: url)
        store.updateProtectedDataAvailability(true)
        XCTAssertEqual(store.assessments, [replacement])
        XCTAssertNil(store.assessment(for: selection))
        XCTAssertFalse(store.delete(at: [0], from: displayed))
        let restored = try XCTUnwrap(store.rows.first?.id)
        store.updateProtectedDataAvailability(false)
        let unreadable = Data("preserved".utf8)
        try unreadable.write(to: url)
        store.updateProtectedDataAvailability(true)
        XCTAssertEqual(store.loadState, .unrecognizedFormat)
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertNil(store.assessment(for: restored))
        XCTAssertFalse(store.add(first))
        XCTAssertEqual(try Data(contentsOf: url), unreadable)
        try writeLegacyHistory([replacement], at: url)
        store.updateProtectedDataAvailability(true)
        XCTAssertTrue(store.isLoaded)
        try FileManager.default.removeItem(at: url)
        store.updateProtectedDataAvailability(true)
        XCTAssertTrue(store.isLoaded)
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertNil(store.assessment(for: restored))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    func testSwitcherHidesPresentedResultsWithoutReplacingHistoryOrOtherWindows() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let other = UIWindow(windowScene: scene)
        let prompt = UIWindow(windowScene: scene)
        defer {
            for item in [window, other, prompt] {
                item.isHidden = true
                item.windowScene = nil
            }
        }
        let initialCount = window.subviews.count
        CheckPreviewPrivacy.cover([window])
        XCTAssertEqual(window.subviews.count, initialCount)
        prompt.windowLevel = .alert
        prompt.isHidden = false
        other.isHidden = false
        window.isHidden = false
        let otherCount = other.subviews.count
        let promptCount = prompt.subviews.count
        let history = UIView(frame: window.bounds)
        window.addSubview(history)
        let count = window.subviews.count
        CheckPreviewPrivacy.cover([window, prompt])
        let label = try XCTUnwrap(window.subviews.last as? UILabel)
        XCTAssertEqual(label.text, "Bameyasu")
        XCTAssertFalse(label.isUserInteractionEnabled)
        XCTAssertTrue(label.accessibilityElementsHidden)
        XCTAssertEqual(label.frame, window.bounds)
        XCTAssertTrue(label.autoresizingMask.contains([.flexibleWidth, .flexibleHeight]))
        let background = try XCTUnwrap(label.backgroundColor)
        for mode in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection { $0.userInterfaceStyle = mode }
            XCTAssertEqual(background.resolvedColor(with: traits).cgColor.alpha, 1)
        }

        let report = UIView(frame: window.bounds)
        window.addSubview(report)
        CheckPreviewPrivacy.cover([window])
        XCTAssertTrue(window.subviews.last === label)
        XCTAssertEqual(window.subviews.count, count + 2)
        XCTAssertEqual(other.subviews.count, otherCount)
        XCTAssertEqual(prompt.subviews.count, promptCount)
        CheckPreviewPrivacy.restore([other])
        XCTAssertTrue(label.superview === window)
        CheckPreviewPrivacy.restore([window])
        CheckPreviewPrivacy.restore([window])
        XCTAssertNil(label.superview)
        XCTAssertTrue(history.superview === window)
        XCTAssertTrue(window.subviews.last === report)
    }

    @MainActor
    func testRepeatedSaveDoesNotConfirmADeletedRecord() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let store = HistoryStore(directory: directory)
        let result = assessment(42)
        XCTAssertTrue(store.add(result))
        XCTAssertTrue(store.add(result))
        try FileManager.default.removeItem(at: url)

        XCTAssertFalse(store.add(result))
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(store.add(result))
        XCTAssertEqual(HistoryStore(directory: directory).assessments, [result])
    }

    @MainActor
    func testAnOlderStoreCannotReplaceANewHistoryOrDeleteFromAReplacement() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let first = HistoryStore(directory: directory)
        let second = HistoryStore(directory: directory)
        let saved = assessment(1)
        let later = assessment(2)
        XCTAssertTrue(first.add(saved))
        let original = try Data(contentsOf: url)
        XCTAssertFalse(second.add(later))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(second.assessments, [saved])
        XCTAssertTrue(second.add(later))
        let changed = try Data(contentsOf: url)
        let displayed = first.rows
        XCTAssertFalse(first.delete(at: [0], from: displayed))
        XCTAssertEqual(try Data(contentsOf: url), changed)
        XCTAssertEqual(first.assessments, [later, saved])
        XCTAssertFalse(first.delete(at: [0], from: displayed))
        XCTAssertTrue(first.delete(at: [0], from: first.rows))
        XCTAssertEqual(HistoryStore(directory: directory).assessments, [saved])
    }

    @MainActor
    func testUnreadableReplacementAndExternalRemovalDoNotResurrectOldChecks() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let store = HistoryStore(directory: directory)
        XCTAssertTrue(store.add(assessment(1)))
        let unknown = Data("preserve".utf8)
        try unknown.write(to: url)
        XCTAssertFalse(store.add(assessment(2)))
        XCTAssertEqual(store.loadState, .unrecognizedFormat)
        XCTAssertEqual(try Data(contentsOf: url), unknown)
        try FileManager.default.removeItem(at: url)
        store.loadIfNeeded()
        XCTAssertTrue(store.isLoaded)
        XCTAssertTrue(store.assessments.isEmpty)
        XCTAssertTrue(store.add(assessment(3)))
        try FileManager.default.removeItem(at: url)
        XCTAssertFalse(store.delete(at: [0]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(store.assessments.isEmpty)
        let fresh = assessment(4)
        XCTAssertTrue(store.add(fresh))
        XCTAssertEqual(HistoryStore(directory: directory).assessments, [fresh])
    }

    @MainActor
    func testHistoryRejectsRedirectedFilesAndDirectoriesBeforeReadingOrWriting() throws {
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("History", isDirectory: true)
        let other = root.appendingPathComponent("Other", isDirectory: true)
        let file = folder.appendingPathComponent("assessments.json")
        let target = other.appendingPathComponent("assessments.json")
        let manager = FileManager.default
        try manager.createDirectory(at: other, withIntermediateDirectories: false)
        let saved = assessment(1)
        try writeLegacyHistory([saved], at: target)
        let original = try Data(contentsOf: target)
        let store = HistoryStore(directory: folder)
        XCTAssertTrue(store.isLoaded)
        try manager.createSymbolicLink(at: folder, withDestinationURL: other)
        XCTAssertFalse(HistoryStore(directory: folder).isLoaded)
        XCTAssertFalse(store.add(assessment(2)))
        XCTAssertEqual(try Data(contentsOf: target), original)
        try manager.removeItem(at: folder)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        for destination in [target, root.appendingPathComponent("missing")] {
            try manager.createSymbolicLink(at: file, withDestinationURL: destination)
            XCTAssertFalse(HistoryStore(directory: folder).isLoaded)
            XCTAssertFalse(store.add(assessment(3)))
            XCTAssertTrue(try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
            try manager.removeItem(at: file)
        }
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertTrue(store.add(saved))
    }

    @MainActor
    func testUnreadableHistoryIsPreservedWhenSavingAnotherCheck() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let previous = Data("unreadable history fixture".utf8)
        try previous.write(to: url)
        let store = HistoryStore(directory: directory)
        XCTAssertFalse(store.add(assessment(1)))
        XCTAssertTrue(store.assessments.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), previous)
        XCTAssertFalse(store.isLoaded)
        XCTAssertEqual(store.loadState, .unrecognizedFormat)

        // Restoring access to the original file must not lose its existing records.
        let first = assessment(0)
        try writeLegacyHistory([first], at: url)
        store.loadIfNeeded()
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.assessments, [first])
        let next = assessment(2)
        XCTAssertTrue(store.add(next))
        XCTAssertEqual(HistoryStore(directory: directory).assessments, [next, first])
    }

    @MainActor
    func testFailedSaveOrDeleteCannotChangeTheVisibleHistory() throws {
        let directory = try temporaryDirectory()
        let store = HistoryStore(directory: directory)
        let first = assessment(0)
        XCTAssertTrue(store.add(first))
        let url = directory.appendingPathComponent("assessments.json")
        let backup = directory.appendingPathComponent("original.json")
        try FileManager.default.moveItem(at: url, to: backup)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)

        XCTAssertFalse(store.add(assessment(1)))
        XCTAssertEqual(store.assessments, [first])
        XCTAssertFalse(store.delete(at: [0]))
        XCTAssertEqual(store.assessments, [first])

        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: backup, to: url)
        XCTAssertEqual(HistoryStore(directory: directory).assessments, [first])
        XCTAssertTrue(store.delete(at: [0]))
        let reopened = HistoryStore(directory: directory)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertTrue(reopened.assessments.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), Data("[]".utf8))
    }
    private func writeLegacyHistory(_ records: [EnvironmentAssessment], at url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(records).write(to: url, options: .atomic)
    }

    @MainActor
    func testLegacyRecordsAreSortedWithoutRewritingTheOriginalJSON() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let records = [assessment(1), assessment(3), assessment(2)]
        try writeLegacyHistory(records, at: url)
        let bytes = try Data(contentsOf: url)
        let store = HistoryStore(directory: directory)
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.assessments, [records[1], records[2], records[0]])
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        try checkProtection(at: url)
    }

    @MainActor
    func testLegacyDuplicatesKeepTheirOriginalIDsAndCanBeDeletedIndividually() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let first = assessment(2)
        let different = EnvironmentAssessment(
            id: first.id, measuredAt: first.measuredAt, score: 72,
            metrics: [], recommendations: [], checks: []
        )
        let records = [first, different, first, assessment(1)]
        try writeLegacyHistory(records, at: url)
        let saved = try Data(contentsOf: url)
        let store = HistoryStore(directory: directory)
        XCTAssertEqual(store.assessments, records)
        let displayed = store.rows
        XCTAssertEqual(Set(displayed.map(\.id)).count, records.count)
        XCTAssertEqual(try Data(contentsOf: url), saved)

        // An insertion changes the offsets while an old list is still visible.
        let added = assessment(3)
        XCTAssertTrue(store.add(added))
        XCTAssertTrue(store.delete(at: [1], from: displayed))
        let expected = [added, first, first, records[3]]
        XCTAssertEqual(store.assessments, expected)
        XCTAssertEqual(Array(store.rows.dropFirst().map(\.id)), [displayed[0].id, displayed[2].id, displayed[3].id])

        let current = try Data(contentsOf: url)
        XCTAssertFalse(store.delete(at: [0, 1], from: displayed))
        XCTAssertEqual(try Data(contentsOf: url), current)
        XCTAssertEqual(HistoryStore(directory: directory).assessments, expected)
    }

    @MainActor
    func testTrendUsesDistinctRowsAndOnlyTheLatestFourteenCompleteChecks() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let sharedID = UUID()
        let metrics = [MetricKind.light, .ergonomics].map { kind in
            MetricResult(
                kind: kind, value: 80, unit: "", score: 80, summary: "", detail: "",
                confidence: .estimated, sourceIDs: []
            )
        }
        let records = (0..<40).map { index in
            EnvironmentAssessment(
                id: sharedID, measuredAt: assessment(index).measuredAt, score: index,
                metrics: index.isMultiple(of: 2) ? metrics : [], recommendations: [], checks: []
            )
        }
        try writeLegacyHistory(records, at: url)
        let store = HistoryStore(directory: directory)
        XCTAssertEqual(store.trend.map(\.assessment.score), Array(stride(from: 12, through: 38, by: 2)))
        XCTAssertEqual(Set(store.trend.map(\.id)).count, 14)
        XCTAssertTrue(store.delete(at: [1]))
        XCTAssertEqual(store.trend.map(\.assessment.score), Array(stride(from: 10, through: 36, by: 2)))
        XCTAssertTrue(store.delete(at: IndexSet(store.rows.indices)))
        XCTAssertTrue(store.trend.isEmpty)
    }

    @MainActor
    func testRepeatedSavePreservesTheOldestCheckAndRejectsConflictingIDs() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let records = (0..<100).map(assessment).reversed()
        try writeLegacyHistory(Array(records), at: url)
        let store = HistoryStore(directory: directory)
        let previous = try Data(contentsOf: url)
        let first = try XCTUnwrap(store.assessments.first)
        XCTAssertTrue(store.add(first))
        XCTAssertTrue(store.delete(at: []))
        XCTAssertEqual(store.assessments.map(\.id), records.map(\.id))
        XCTAssertEqual(try Data(contentsOf: url), previous)

        let conflict = EnvironmentAssessment(
            id: first.id, measuredAt: first.measuredAt, score: 25,
            metrics: [], recommendations: [], checks: []
        )
        XCTAssertFalse(store.add(conflict))
        XCTAssertEqual(store.assessments.first?.score, 50)
        XCTAssertEqual(try Data(contentsOf: url), previous)
        XCTAssertEqual(HistoryStore(directory: directory).assessments.map(\.id), records.map(\.id))
    }

    @MainActor
    func testSuccessfulSavesKeepTheLatestHundredAndDeletionSurvivesRelaunch() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let records = (0...100).map(assessment)
        try writeLegacyHistory(Array(records.prefix(100).reversed()), at: url)
        let store = HistoryStore(directory: directory)
        XCTAssertTrue(store.add(records[100]))
        XCTAssertEqual(store.assessments, Array(records.suffix(100).reversed()))
        try checkProtection(at: url)
        XCTAssertFalse(store.delete(at: [100]))
        XCTAssertTrue(store.delete(at: [0, 99]))
        let expected = Array(records[2...99].reversed())
        XCTAssertEqual(store.assessments, expected)
        XCTAssertEqual(HistoryStore(directory: directory).assessments, expected)
        try checkProtection(at: url)
    }

    private func checkProtection(at url: URL) throws {
        // Simulators may lack a data protection class. Verify it on a device.
        #if !targetEnvironment(simulator)
        let values = try url.resourceValues(forKeys: [.fileProtectionKey])
        XCTAssertEqual(values.fileProtection, .complete)
        #endif
    }

    @MainActor
    func testEditingSortedLegacyRowsPreservesUnknownFieldsOnTheRightOccurrence() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let duplicate = assessment(1)
        let entries = try [duplicate, assessment(3), duplicate, assessment(2)].enumerated().map { index, check in
            let encoded = try encoder.encode(check)
            let original = String(decoding: encoded.dropLast(), as: UTF8.self)
            // Braces and escaped quotes in strings must not change the record boundaries.
            return original + #", "future": {"index": \#(index), "v": 1.234567890123456789, "a": [{"s":"日\"}, {\\🌱"}]}}"#
        }
        let file = "[\n" + entries.joined(separator: ",\n") + "\n]"
        let encodings: [String.Encoding] = [.utf8, .utf16, .utf32, .utf16LittleEndian, .utf16BigEndian,
                                            .utf32LittleEndian, .utf32BigEndian]
        for encoding in encodings {
            try XCTUnwrap(file.data(using: encoding)).write(to: url)
            let store = HistoryStore(directory: directory)
            let displayed = store.rows
            XCTAssertEqual(displayed.count, 4, encoding.description)
            XCTAssertTrue(store.add(assessment(4)))
            XCTAssertTrue(store.delete(at: [2], from: displayed))
            let bytes = try Data(contentsOf: url)
            let expectedTail = "," + [entries[1], entries[3], entries[2]].joined(separator: ",") + "]"
            XCTAssertTrue(String(decoding: bytes, as: UTF8.self).hasSuffix(expectedTail))
            XCTAssertEqual(HistoryStore(directory: directory).assessments, store.assessments)
        }
    }

    @MainActor
    func testTruncatedWideCharacterHistoryIsNeverRepairedBySavingOverIt() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        for encoding: String.Encoding in [.utf16, .utf32, .utf16BigEndian, .utf32BigEndian] {
            var bytes = try XCTUnwrap("[]".data(using: encoding))
            bytes.append(0)
            try bytes.write(to: url)
            let store = HistoryStore(directory: directory)
            XCTAssertFalse(store.isLoaded)
            XCTAssertFalse(store.add(assessment(5)))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    @MainActor
    func testDeletingEveryRowAndStartingAgainRetainsNoOldPayload() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let store = HistoryStore(directory: directory)
        XCTAssertTrue(store.add(assessment(1)))
        XCTAssertTrue(store.add(assessment(2)))
        XCTAssertTrue(store.delete(at: [0, 1]))
        XCTAssertEqual(try Data(contentsOf: url), Data("[]".utf8))
        let fresh = assessment(3)
        XCTAssertTrue(store.add(fresh))
        XCTAssertEqual(HistoryStore(directory: directory).assessments, [fresh])
    }

    @MainActor
    func testReleasedRecordWithLocalizedTextLoadsWithoutMigrationOfItsContents() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("assessments.json")
        let fixture = Data("""
        [{
          "id":"4C146572-FFFC-4C07-B596-39E2576A268A",
          "measuredAt":"2026-10-01T09:00:00Z",
          "score":50,
          "metrics":[{
            "id":"641C40EA-928F-4AF0-B5D5-8489073E7DA3", "kind":"light", "value":400,
            "unit":"lx", "score":50, "summary":"明るさ", "detail":"机の上",
            "confidence":"estimated", "sourceIDs":["example"]
          }],
          "recommendations":[{
            "id":"F68A79B8-4FC6-494A-A76C-C2355C2CAEC1", "title":"照明",
            "action":"照明を調整", "priority":"medium", "metric":"light"
          }],
          "checks":[{"id":"posture","title":"姿勢","guidance":"座り方","isSatisfied":true}],
          "algorithmVersion":"0.1.0"
        }]
        """.utf8)
        try fixture.write(to: url)
        let store = HistoryStore(directory: directory)
        let record = try XCTUnwrap(store.assessments.first)
        XCTAssertEqual(record.metrics.first?.summary, "明るさ")
        XCTAssertEqual(record.recommendations.first?.action, "照明を調整")
        XCTAssertEqual(record.checks.first?.isSatisfied, true)
        XCTAssertEqual(try Data(contentsOf: url), fixture)
        XCTAssertTrue(store.add(assessment(2)))
        XCTAssertTrue(HistoryStore(directory: directory).assessments.contains(record))
    }
}
