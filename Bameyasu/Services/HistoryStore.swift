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
        let id: UUID
        let assessment: EnvironmentAssessment
        let hasSufficientCoverage: Bool

        init(_ assessment: EnvironmentAssessment, id: UUID = UUID()) {
            self.id = id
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

    var isLoaded: Bool { protectedDataAvailable && loadState == .ready }

    private let fileManager: FileManager
    private let directory: URL?
    private var fileURL: URL? {
        let folder = directory ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("Bameyasu", isDirectory: true)
        return folder?.appendingPathComponent("assessments.json")
    }
    // Keep a revision for this process only, not a second copy of the history.
    private var loadedRevision: SHA256.Digest?
    // Sort only for display. Keep occurrence identities in file order so
    // duplicate assessment IDs still select their own original JSON.
    private var diskOrder: [Row.ID] = []
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var needsProtectionUpgrade = false
    private var protectedDataAvailable: Bool

    init(fileManager: FileManager = .default, directory: URL? = nil, protectedDataAvailable: Bool = true) {
        self.protectedDataAvailable = protectedDataAvailable
        self.fileManager = fileManager
        self.directory = directory

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        loadIfNeeded()
    }

    private enum HistoryFileError: Error { case unexpectedLocation, changed, invalidRecords }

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

    func assessment(for id: Row.ID) -> EnvironmentAssessment? {
        guard isLoaded else { return nil }
        return rows.first { $0.id == id }?.assessment
    }

    /// UIKit can notify us before the file actually becomes inaccessible.
    /// Block reloads and saves immediately, including any pending UI action.
    func updateProtectedDataAvailability(_ available: Bool) {
        protectedDataAvailable = available
        if available {
            // The app may have been suspended during a deletion or restore.
            loadIfNeeded(revalidate: true)
        } else {
            hideHistory(.unavailable)
        }
    }

    private func hideHistory(_ state: LoadState) {
        if loadState != state { loadState = state }
        if !rows.isEmpty { rows = [] }
    }

    func loadIfNeeded(revalidate: Bool = false) {
        guard protectedDataAvailable else { return }
        guard revalidate || !isLoaded else {
            upgradeProtectionIfNeeded()
            return
        }
        guard let fileURL else {
            hideHistory(.unavailable)
            return
        }
        do {
            guard let data = try historyData(at: fileURL) else {
                if isLoaded && loadedRevision == nil { return }
                diskOrder = []
                rows = []
                loadedRevision = nil
                needsProtectionUpgrade = false
                loadState = .ready
                return
            }
            needsProtectionUpgrade = true
            upgradeProtectionIfNeeded()
            let revision = SHA256.hash(data: data)
            if isLoaded && revision == loadedRevision { return }
            let saved = try decoder.decode([EnvironmentAssessment].self, from: Self.utf8History(data))
            // Reuse session-only selection IDs after unlock only when all
            // stored bytes match. A restored file can reuse assessment IDs.
            let reuse = revision == loadedRevision && saved.count == diskOrder.count
            let stored = saved.enumerated().map { index, assessment in
                Row(assessment, id: reuse ? diskOrder[index] : UUID())
            }
            loadedRevision = revision
            diskOrder = stored.map(\.id)
            rows = stored.sorted { $0.assessment.measuredAt > $1.assessment.measuredAt }
            loadState = .ready
        } catch is DecodingError {
            hideHistory(.unrecognizedFormat)
        } catch {
            // A locked device or unreadable existing file is not an empty history.
            // Never replace it with the next check. Retry after unlock or on demand.
            hideHistory(.unavailable)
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
            return (try? currentData(at: fileURL)) != nil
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
    private func currentData(at url: URL) throws -> Data {
        let data = try historyData(at: url)
        guard data.map({ SHA256.hash(data: $0) }) == loadedRevision else {
            loadState = .unavailable
            loadIfNeeded()
            throw HistoryFileError.changed
        }
        return data ?? Data()
    }

    private func save(_ updated: [Row]) -> Bool {
        guard let fileURL else { return false }
        do {
            let current = try currentData(at: fileURL)
            let data = try encodedHistory(updated, current: current)
            try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            loadedRevision = SHA256.hash(data: data)
            needsProtectionUpgrade = false
            diskOrder = updated.map(\.id)
            rows = updated
            return true
        } catch {
            return false
        }
    }

    // JSONDecoder has already validated these exact bytes. Only new rows
    // need encoding. Preserve unknown properties, numbers and strings on
    // the immutable rows that survive an edit, without caching a second copy.
    private func encodedHistory(_ updated: [Row], current: Data) throws -> Data {
        let source = try Self.utf8History(current)
        let ranges = try Self.recordRanges(in: source)
        guard ranges.count == diskOrder.count else { throw HistoryFileError.invalidRecords }
        let positions = Dictionary(uniqueKeysWithValues: zip(diskOrder, ranges))
        var data = Data()
        data.reserveCapacity(source.count)
        data.append(UInt8(ascii: "["))
        for row in updated {
            if data.count > 1 { data.append(UInt8(ascii: ",")) }
            if let range = positions[row.id] {
                data.append(source[range])
            } else {
                data.append(try encoder.encode(row.assessment))
            }
        }
        data.append(UInt8(ascii: "]"))
        return data
    }

    // Each entry is an object. Nested braces inside a string or a child
    // object do not end the record. Never use this to validate input.
    private static func recordRanges(in data: Data) throws -> [Range<Int>] {
        try data.withUnsafeBytes { bytes in
            var positions: [Range<Int>] = []
            var start = 0, depth = 0
            var quoted = false, escaped = false
            for (index, byte) in bytes.enumerated() {
                if escaped { escaped = false; continue }
                switch byte {
                case UInt8(ascii: "\\") where quoted: escaped = true
                case UInt8(ascii: "\""): quoted.toggle()
                case UInt8(ascii: "{") where !quoted:
                    if depth == 0 { start = index }
                    depth += 1
                case UInt8(ascii: "}") where !quoted:
                    guard depth > 0 else { throw HistoryFileError.invalidRecords }
                    depth -= 1
                    if depth == 0 { positions.append(start..<(index + 1)) }
                default: break
                }
            }
            guard depth == 0, !quoted else { throw HistoryFileError.invalidRecords }
            return positions
        }
    }

    // Our writer always emits UTF-8. The leading whitespace or "[" in a
    // UTF-16/32 file gives its byte order, including with a byte order mark.
    // Convert only lossless input, and keep the revision of the original file.
    private static func utf8History(_ data: Data) throws -> Data {
        let prefix = data.prefix(4)
        guard prefix.count == 4, prefix.contains(0) else { return data }
        let encoding: String.Encoding
        if prefix.starts(with: [0, 0]) {
            encoding = .utf32BigEndian
        } else if prefix.suffix(2).elementsEqual([0, 0]) {
            encoding = .utf32LittleEndian
        } else {
            encoding = prefix.first == 0 || prefix.first == 0xFE ? .utf16BigEndian : .utf16LittleEndian
        }
        guard let text = String(data: data, encoding: encoding), text.data(using: encoding) == data else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid history encoding"))
        }
        return Data(text.utf8)
    }
}
