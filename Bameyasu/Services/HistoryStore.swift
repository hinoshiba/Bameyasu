import CryptoKit
import Foundation

@MainActor
final class HistoryStore: ObservableObject {
    enum LoadState {
        case ready, unavailable, unrecognizedFormat
    }

    /// Earlier versions could save a result twice. Keep every record intact
    /// and give each visible occurrence its own identity for this session.
    struct Row: Identifiable {
        let id = UUID()
        let assessment: EnvironmentAssessment
        let hasSufficientCoverage: Bool

        init(_ assessment: EnvironmentAssessment) {
            self.assessment = assessment
            hasSufficientCoverage = assessment.hasSufficientCoverage
        }
    }

    @Published private(set) var rows: [Row] = []
    var assessments: [EnvironmentAssessment] { rows.map(\.assessment) }

    var trend: [Row] {
        Array(rows.lazy.filter(\.hasSufficientCoverage).prefix(14).reversed())
    }

    @Published private(set) var loadState = LoadState.unavailable

    var isLoaded: Bool { loadState == .ready }

    private let fileManager: FileManager
    private let directory: URL?
    private var fileURL: URL? {
        let folder = directory ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("Bameyasu", isDirectory: true)
        return folder?.appendingPathComponent("assessments.json")
    }
    // Keep a revision for this process only, not a second copy of the history.
    private var loadedRevision: SHA256.Digest?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var needsProtectionUpgrade = false

    init(fileManager: FileManager = .default, directory: URL? = nil) {
        self.fileManager = fileManager
        self.directory = directory

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        loadIfNeeded()
    }

    private enum HistoryFileError: Error { case unexpectedLocation }

    private func resourceType(at url: URL) throws -> URLFileResourceType? {
        var current = url
        current.removeAllCachedResourceValues()
        do {
            guard let type = try current.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType else {
                throw HistoryFileError.unexpectedLocation
            }
            return type
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch CocoaError.fileNoSuchFile {
            return nil
        }
    }

    // Only the application's own history directory and regular file are valid.
    // A dangling link or a special file is not an empty history.
    private func historyData(at url: URL) throws -> Data? {
        guard let folder = try resourceType(at: url.deletingLastPathComponent()) else { return nil }
        guard folder == .directory else { throw HistoryFileError.unexpectedLocation }
        guard let type = try resourceType(at: url) else { return nil }
        guard type == .regular else { throw HistoryFileError.unexpectedLocation }
        return try Data(contentsOf: url)
    }

    func loadIfNeeded() {
        guard !isLoaded else {
            upgradeProtectionIfNeeded()
            return
        }
        guard let fileURL else { return }
        do {
            guard let data = try historyData(at: fileURL) else {
                rows = []
                loadedRevision = nil
                needsProtectionUpgrade = false
                loadState = .ready
                return
            }
            needsProtectionUpgrade = true
            upgradeProtectionIfNeeded()
            let saved = try decoder.decode([EnvironmentAssessment].self, from: data)
            loadedRevision = SHA256.hash(data: data)
            rows = saved.sorted { $0.measuredAt > $1.measuredAt }.map(Row.init)
            loadState = .ready
        } catch is DecodingError {
            loadState = .unrecognizedFormat
        } catch {
            // A locked device or unreadable existing file is not an empty history.
            // Never replace it with the next check. Retry after unlock or on demand.
            loadState = .unavailable
        }
    }

    func add(_ assessment: EnvironmentAssessment) -> Bool {
        loadIfNeeded()
        guard isLoaded else { return false }
        // A second tap on the same result must not evict a different check
        // or give two rows the same identity. Never overwrite a conflicting ID.
        if let existing = rows.first(where: { $0.assessment.id == assessment.id }) {
            guard existing.assessment == assessment, let fileURL else { return false }
            // A repeated tap must not report success after an external deletion.
            return (try? historyIsCurrent(at: fileURL)) == true
        }
        var updated = Array(rows.prefix(99))
        updated.insert(Row(assessment), at: 0)
        return save(updated)
    }

    func delete(at offsets: IndexSet, from displayedRows: [Row]? = nil) -> Bool {
        let displayed = displayedRows ?? rows
        guard isLoaded, offsets.allSatisfy(displayed.indices.contains) else { return false }
        guard !offsets.isEmpty else { return true }
        // A result can be added while the user is interacting with the list.
        // Delete only the displayed rows and fail if a selection disappeared.
        let selected = Set(offsets.map { displayed[$0].id })
        let updated = rows.filter { !selected.contains($0.id) }
        guard rows.count - updated.count == offsets.count else { return false }
        return save(updated)
    }

    private func upgradeProtectionIfNeeded() {
        guard needsProtectionUpgrade, let fileURL else { return }
        do {
            guard try resourceType(at: fileURL.deletingLastPathComponent()) == .directory,
                  try resourceType(at: fileURL) == .regular else { return }
            let attributes = try fileURL.resourceValues(forKeys: [.fileProtectionKey])
            if attributes.fileProtection != .complete {
                // Preserve the original JSON, including fields from other versions.
                try fileManager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: fileURL.path)
            }
            needsProtectionUpgrade = false
        } catch {
            // Keep readable data available and retry the metadata change on activation.
            return
        }
    }

    // A restore or another writer may have replaced this file while a list
    // was visible. Rebuild the rows and require a fresh action on those rows.
    private func historyIsCurrent(at url: URL) throws -> Bool {
        let current = try historyData(at: url).map { SHA256.hash(data: $0) }
        guard current != loadedRevision else { return true }
        loadState = .unavailable
        loadIfNeeded()
        return false
    }

    private func save(_ updated: [Row]) -> Bool {
        guard let fileURL else { return false }
        do {
            guard try historyIsCurrent(at: fileURL) else { return false }
            let data = try encoder.encode(updated.map(\.assessment))
            try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            loadedRevision = SHA256.hash(data: data)
            needsProtectionUpgrade = false
            rows = updated
            return true
        } catch {
            return false
        }
    }
}
