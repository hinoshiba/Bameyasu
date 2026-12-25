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
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var needsProtectionUpgrade = false

    init(fileManager: FileManager = .default, directory: URL? = nil) {
        self.fileManager = fileManager
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let directory = directory ?? support.appendingPathComponent("Bameyasu", isDirectory: true)
        fileURL = directory.appendingPathComponent("assessments.json")

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        loadIfNeeded()
    }

    func loadIfNeeded() {
        guard !isLoaded else {
            upgradeProtectionIfNeeded()
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            needsProtectionUpgrade = true
            upgradeProtectionIfNeeded()
            let saved = try decoder.decode([EnvironmentAssessment].self, from: data)
            rows = saved.sorted { $0.measuredAt > $1.measuredAt }.map(Row.init)
            loadState = .ready
        } catch CocoaError.fileReadNoSuchFile {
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
            return existing.assessment == assessment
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
        guard needsProtectionUpgrade else { return }
        do {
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

    private func save(_ updated: [Row]) -> Bool {
        do {
            let data = try encoder.encode(updated.map(\.assessment))
            try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            needsProtectionUpgrade = false
            rows = updated
            return true
        } catch {
            return false
        }
    }
}
