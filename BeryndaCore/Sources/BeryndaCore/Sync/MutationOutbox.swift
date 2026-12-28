import Foundation

/// The `Idempotency-Key` header: one opaque key per intended mutation, so a
/// retry after a lost response replays the first result instead of writing
/// twice.
public enum IdempotencyKey {
    public static let headerName = "Idempotency-Key"

    public static func make() -> String {
        UUID().uuidString.lowercased()
    }

    /// 1–128 printable ASCII characters, no spaces — the server's rule.
    public static func isValid(_ key: String) -> Bool {
        guard (1...128).contains(key.utf8.count) else { return false }
        return key.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    static func headers(_ key: String) -> [String: String] {
        [headerName: key]
    }
}

/// The body of `POST lists/quick-add/`, kept so a queued quick add can be
/// sent later exactly as it was asked for.
public struct QuickAddRequest: Codable, Sendable, Equatable {
    public let workID: UUID?
    public let fileID: UUID?
    public let positionType: String?
    public let positionValue: String?
    public let pageNumber: Int?

    public init(workID: UUID?, fileID: UUID?, positionType: String?, positionValue: String?, pageNumber: Int?) {
        self.workID = workID
        self.fileID = fileID
        self.positionType = positionType
        self.positionValue = positionValue
        self.pageNumber = pageNumber
    }

    /// Replay must verify the server's quick-add destination, independent of pin order.
    func isInDefaultList(_ lists: [BibliographyList]) -> Bool {
        func created(_ list: BibliographyList) -> Date {
            guard let raw = list.createdAt else { return .distantFuture }
            return serverDate(raw) ?? .distantFuture
        }
        let candidates = lists.filter { $0.title == "Мій список" } // l10n-ignore: server-defined list identity
        guard let target = candidates.min(by: { created($0) < created($1) }) else { return false }
        return isPresent(in: [target])
    }

    public func isPresent(in lists: [BibliographyList]) -> Bool {
        lists.lazy.flatMap(\.items).contains { item in
            guard let fileID else {
                return workID == item.work && item.file == nil
            }
            guard item.file == fileID else { return false }
            switch positionType {
            case "locator":
                guard let target = positionValue.flatMap(ReadingLocator.linkValue) else { return false }
                guard item.positionType == "locator",
                      let stored = item.positionValue.flatMap(ReadingLocator.linkValue) else { return false }
                return stored.matchesBookmark(target)
            case "char":
                return item.positionType == "char" && item.positionValue == positionValue
            default:
                return pageNumber == nil || item.resolvedPage == pageNumber
            }
        }
    }
}

/// A write the device owes the server.
public enum PendingMutation: Codable, Sendable, Equatable {
    /// `clientUpdatedAt` is when the reader was really there, so a newer
    /// position from another device is not overwritten by a late flush.
    case readingPosition(fileID: UUID, update: ReadingPositionUpdate, clientUpdatedAt: Date)
    case createList(title: String)
    case createListWithWork(title: String, workID: UUID, itemKey: String)
    case renameList(id: UUID, title: String)
    case deleteList(id: UUID)
    case addWork(listID: UUID, workID: UUID)
    case removeItem(listID: UUID, itemID: UUID)
    case quickAdd(QuickAddRequest)

    var renamedListID: UUID? {
        if case let .renameList(id, _) = self { return id }
        return nil
    }

    var positionFileID: UUID? {
        if case let .readingPosition(fileID, _, _) = self { return fileID }
        return nil
    }
}

public struct OutboxEntry: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    /// The account the write belongs to. It is never sent for anyone else.
    public let ownerID: UUID
    /// Generated once, when queued, and reused on every attempt.
    public let idempotencyKey: String
    public let createdAt: Date
    public var attempts: Int
    public var refused: Bool? = nil
    public let mutation: PendingMutation

    var pendingListTitle: String? {
        switch mutation {
        case let .createList(title), let .createListWithWork(title, _, _), let .renameList(_, title): return title
        default: return nil
        }
    }
}

/// A queued position the server declined because it already had a newer
/// one, which the device should adopt.
public struct SupersededPosition: Sendable, Equatable {
    public let fileID: UUID
    public let position: ReadingPosition

    public init(fileID: UUID, position: ReadingPosition) {
        self.fileID = fileID
        self.position = position
    }
}

public enum OutboxDelivery: Sendable, Equatable {
    case delivered
    case historyDisabled
    case superseded(SupersededPosition)
}

public protocol MutationSending: Sendable {
    func deliver(_ mutation: PendingMutation, idempotencyKey: String) async throws -> OutboxDelivery
}

public struct OutboxFlushReport: Sendable, Equatable {
    public var storageFailed = false
    public var historyDisabled = false
    public var delivered = 0
    public internal(set) var deliveredKeys: Set<String> = []
    public internal(set) var refusals: [String: String] = [:]
    public var dropped = 0
    public var remaining = 0
    public var superseded: [SupersededPosition] = []

    public init() {}
}

/// Writes made while offline (or whose request failed in transit), kept in a
/// protected, non-backed-up file until they reach the server.
///
/// Positions are coalesced per file: only the latest matters. Everything is
/// sent in the order it was made, and only for the account that made it.
public actor MutationOutbox {
    /// Attempts after which an entry that keeps failing is given up on.
    static let maximumAttempts = 50

    private var storage: OutboxStorage
    private var queue: [OutboxEntry] { storage.queue }
    private var isFlushing = false
    private var sessionGeneration = UUID()

    /// `fileURL` nil keeps the queue in memory only (tests, UI tests).
    public init(fileURL: URL?) {
        storage = OutboxStorage(fileURL: fileURL)
    }

    public static func defaultFileURL() -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return support
            .appendingPathComponent("Berynda", isDirectory: true)
            .appendingPathComponent("outbox.json", isDirectory: false)
    }

    /// Only this owner's pending position competes with the live reader response.
    public func resumePosition(ownerID: UUID, fileID: UUID, remote: ReadingPosition?) -> ReadingPosition? {
        storage.loadIfNeeded()
        guard let entry = queue.last(where: { $0.ownerID == ownerID && $0.mutation.positionFileID == fileID }),
              case let .readingPosition(_, update, time) = entry.mutation else { return remote }
        if let stamp = remote?.lastReadAt, let date = serverDate(stamp), date > time { return remote }
        return ReadingPosition(
            positionType: update.positionType, positionValue: update.positionValue,
            progressPercent: update.progressPercent, totalPages: update.totalPages,
            lastReadAt: ReadingPositionUpdate.timestamp(time)
        )
    }

    public func retirePosition(ownerID: UUID, fileID: UUID, through time: Date) {
        storage.loadIfNeeded()
        guard let entry = queue.first(where: { $0.ownerID == ownerID && $0.mutation.positionFileID == fileID }),
              case let .readingPosition(_, _, recordedAt) = entry.mutation, recordedAt <= time else { return }
        remove(entry.id)
    }

    public func entries() -> [OutboxEntry] {
        storage.loadIfNeeded()
        return queue
    }

    /// Keep a newer rename behind any in-flight delivery of the old one.
    public func hasPendingRename(ownerID: UUID, listID: UUID) -> Bool {
        storage.loadIfNeeded()
        return queue.contains { $0.ownerID == ownerID && $0.mutation.renamedListID == listID }
    }

    @discardableResult
    public func enqueue(
        _ mutation: PendingMutation,
        ownerID: UUID,
        idempotencyKey: String = IdempotencyKey.make(),
        now: Date = Date()
    ) -> Bool {
        guard storage.loadIfNeeded() else { return false }
        var next = queue
        if case let .readingPosition(fileID, _, reached) = mutation {
            if queue.contains(where: {
                guard $0.ownerID == ownerID,
                      case let .readingPosition(id, _, previous) = $0.mutation else { return false }
                return id == fileID && previous > reached
            }) { return true }
            next.removeAll { $0.ownerID == ownerID && $0.mutation.positionFileID == fileID }
        }
        if let id = mutation.renamedListID {
            next.removeAll { $0.ownerID == ownerID && $0.mutation.renamedListID == id }
        }
        next.append(OutboxEntry(
            id: UUID(),
            ownerID: ownerID,
            idempotencyKey: IdempotencyKey.isValid(idempotencyKey) ? idempotencyKey : IdempotencyKey.make(),
            createdAt: now,
            attempts: 0,
            mutation: mutation
        ))
        return storage.commit(next)
    }

    /// The history preference does not apply to explicit list edits.
    @discardableResult
    public func clearPositions(ownerID: UUID? = nil) -> Bool {
        storage.erase(.positions(ownerID))
    }

    public func rejectedListTitles(ownerID: UUID) -> [String] {
        storage.loadIfNeeded()
        return queue.compactMap {
            guard $0.ownerID == ownerID, $0.refused == true else { return nil }
            return $0.pendingListTitle
        }
    }

    public func hasPausedEdits(ownerID: UUID) -> Bool {
        storage.loadIfNeeded()
        return queue.contains { $0.ownerID == ownerID && $0.attempts >= Self.maximumAttempts }
    }

    public func resolvePaused(ownerID: UUID, retry: Bool) -> Bool {
        guard storage.loadIfNeeded() else { return false }
        let next = queue.compactMap { entry -> OutboxEntry? in
            guard entry.ownerID == ownerID, entry.attempts >= Self.maximumAttempts else { return entry }
            guard retry else { return nil }
            var resumed = entry
            resumed.attempts = 0
            resumed.refused = nil
            return resumed
        }
        return storage.commit(next)
    }

    @discardableResult
    public func clear() -> Bool {
        sessionGeneration = UUID()
        return storage.erase(.all)
    }

    /// Sends what `ownerID` owes, oldest first. Writes queued by another
    /// account are dropped, never sent. A transient failure stops the flush
    /// and keeps the rest for next time. Preserve rejected list titles unless
    /// the editor is waiting to present that rename's rejection directly.
    public func flush(
        ownerID: UUID,
        sender: any MutationSending,
        foregroundRenameKey: String? = nil
    ) async -> OutboxFlushReport {
        var report = OutboxFlushReport()
        guard storage.loadIfNeeded() else { report.storageFailed = true; return report }
        guard !isFlushing else {
            report.remaining = queue.count
            return report
        }
        isFlushing = true
        defer { isFlushing = false }

        let foreign = queue.filter { $0.ownerID != ownerID }.count
        if foreign > 0 {
            guard storage.commit(queue.filter { $0.ownerID == ownerID }) else {
                report.storageFailed = true
                report.remaining = queue.count
                return report
            }
            report.dropped += foreign
        }

        let generation = sessionGeneration
        while generation == sessionGeneration,
              let entry = queue.first(where: { $0.refused != true }),
              entry.ownerID == ownerID, entry.attempts < Self.maximumAttempts {
            do {
                let delivery = try await sender.deliver(entry.mutation, idempotencyKey: entry.idempotencyKey)
                guard generation == sessionGeneration else { break }
                // Refusal applies to the whole account, even after a newer position replaced this one.
                if delivery == .historyDisabled {
                    report.historyDisabled = true
                    report.superseded.removeAll()
                    guard clearPositions(ownerID: ownerID) else {
                        report.storageFailed = true
                        break
                    }
                    continue
                }
                guard queue.contains(where: { $0.id == entry.id }) else { continue }
                guard remove(entry.id) else { report.storageFailed = true; break }
                report.delivered += 1
                report.deliveredKeys.insert(entry.idempotencyKey)
                if case let .superseded(position) = delivery {
                    report.superseded.append(position)
                }
            } catch {
                guard queue.contains(where: { $0.id == entry.id }) else { continue }
                if Self.isTransient(error) {
                    report.storageFailed = !bumpAttempts(entry.id)
                    break
                }
                if entry.pendingListTitle != nil, entry.idempotencyKey != foregroundRenameKey,
                   let index = queue.firstIndex(where: { $0.id == entry.id }) {
                    var next = queue
                    next[index].attempts = Self.maximumAttempts
                    next[index].refused = true
                    guard storage.commit(next) else { report.storageFailed = true; break }
                } else if !remove(entry.id) {
                    report.storageFailed = true
                    break
                }
                report.refusals[entry.idempotencyKey] = error.localizedDescription
                report.dropped += 1
            }
        }
        report.remaining = queue.count
        return report
    }

    /// A failure worth trying again later: no connection, a busy or broken
    /// server, or a session that needs the reader to sign in again.
    public static func isTransient(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let apiError = error as? APIError {
            switch apiError {
            case .transport, .server, .rateLimited, .unauthorized: return true
            default: return false
            }
        }
        if let sessionError = error as? SessionError {
            return sessionError == .unavailable || sessionError == .expired || sessionError == .invalidToken
        }
        return false
    }

    @discardableResult
    private func remove(_ id: UUID) -> Bool {
        storage.commit(queue.filter { $0.id != id })
    }

    private func bumpAttempts(_ id: UUID) -> Bool {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return true }
        var next = queue
        next[index].attempts += 1
        return storage.commit(next)
    }
}

/// Files that hold the reader's data: written atomically, protected while
/// the device is locked where the platform supports it, and kept out of
/// backups.
enum ProtectedStorage {
    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        prepareDirectory(directory)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        excludeFromBackup(url)
    }

    static func prepareDirectory(_ directory: URL) {
        guard !FileManager.default.fileExists(atPath: directory.path) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        excludeFromBackup(directory)
    }

    static func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }
}


private func serverDate(_ raw: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    if raw.contains(".") { formatter.formatOptions.insert(.withFractionalSeconds) }
    return formatter.date(from: raw)
}
