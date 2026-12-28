import BeryndaCore
import Combine
import Foundation
import UIKit

/// Keeps the device and the server in step: sends the queued writes, adopts
/// newer positions the server already had, and looks after the offline shelf
/// (revalidation, expiry, re-download of changed files).
@MainActor
final class OfflineSync: ObservableObject {
    @Published private(set) var copies: [OfflineCopy] = []
    /// Downloads in progress, 0…1.
    @Published private(set) var downloads: [UUID: Double] = [:]
    @Published var saveError: String?
    @Published private(set) var pausedOwner: UUID?
    @Published private(set) var rejectedLists: [String] = []

    func refreshPaused() async {
        guard let owner = account.profile?.id else { pausedOwner = nil; rejectedLists = []; return }
        let paused = await outbox.hasPausedEdits(ownerID: owner)
        let rejected = await outbox.rejectedListTitles(ownerID: owner)
        if account.profile?.id == owner {
            rejectedLists = rejected
            pausedOwner = paused ? owner : nil
        }
    }

    func resolvePaused(retry: Bool) async {
        guard !isSyncing, let owner = pausedOwner, account.profile?.id == owner else { return }
        guard await outbox.resolvePaused(ownerID: owner, retry: retry) else {
            saveError = CocoaError(.fileWriteUnknown).localizedDescription
            return
        }
        await sync(ownerID: owner)
        await refreshPaused()
    }

    let outbox: MutationOutbox
    let library: OfflineLibrary
    private let sender: (any MutationSending)?
    private let statusChecker: (any OfflineStatusChecking)?
    private let source: any ReaderRepository
    private let localPositions: LocalReadingPositionStore
    private var downloadTasks: [UUID: Task<Void, Never>] = [:]
    private var isSyncing = false
    private let account: AccountViewModel

    init(
        outbox: MutationOutbox,
        library: OfflineLibrary,
        sender: (any MutationSending)?,
        statusChecker: (any OfflineStatusChecking)?,
        source: any ReaderRepository,
        localPositions: LocalReadingPositionStore,
        account: AccountViewModel
    ) {
        self.outbox = outbox
        self.library = library
        self.sender = sender
        self.statusChecker = statusChecker
        self.source = source
        self.localPositions = localPositions
        self.account = account
    }

    // MARK: Outbox

    /// Queues a write for the signed-in account. Without a known account
    /// there is nobody to send it for, so it is not kept.
    @discardableResult
    func enqueue(_ mutation: PendingMutation, ownerID: UUID?, key: String = IdempotencyKey.make()) async -> Bool {
        guard let ownerID else { return false }
        let saved = await outbox.enqueue(mutation, ownerID: ownerID, idempotencyKey: key)
        if !saved { saveError = CocoaError(.fileWriteUnknown).localizedDescription }
        return saved
    }

    /// Run on connectivity, on returning to the foreground and after sign-in.
    @discardableResult
    func sync(ownerID: UUID?, foregroundRenameKey: String? = nil) async -> OutboxFlushReport? {
        guard !isSyncing else { return nil }
        isSyncing = true
        defer { isSyncing = false }

        var outcome: OutboxFlushReport?
        if let ownerID {
            let session = account.sessionID
            func stillSignedIn() -> Bool {
                account.sessionID == session && account.state == .authenticated && account.profile?.id == ownerID
            }
            let generation = await localPositions.historyGeneration
            guard stillSignedIn() else { return nil }
            if account.profile?.readingHistoryEnabled == false {
                await localPositions.clearAll()
                guard stillSignedIn() else { return nil }
                guard await outbox.clearPositions(ownerID: ownerID) else {
                    saveError = CocoaError(.fileWriteUnknown).localizedDescription
                    return nil
                }
                guard stillSignedIn() else { return nil }
            }
            guard let sender else { await maintainShelf(); return nil }
            let report = await outbox.flush(ownerID: ownerID, sender: sender, foregroundRenameKey: foregroundRenameKey)
            guard stillSignedIn() else { return nil }
            outcome = report
            if report.storageFailed { saveError = CocoaError(.fileWriteUnknown).localizedDescription }
            if report.historyDisabled, stillSignedIn() {
                await localPositions.clearAll()
                await account.loadProfile()
            }
            await refreshPaused()
            for superseded in report.superseded {
                guard stillSignedIn(), account.profile?.readingHistoryEnabled != false else { break }
                let position = superseded.position
                if position.positionType == "page", let page = Int(position.positionValue) {
                    await localPositions.save(
                        page: page,
                        totalPages: position.totalPages,
                        for: superseded.fileID, ifGeneration: generation
                    )
                } else if let locator = position.locator {
                    await localPositions.save(
                        page: 1, totalPages: nil, locator: locator,
                        for: superseded.fileID, ifGeneration: generation
                    )
                } else if position.positionType == "char", let offset = Int(position.positionValue) {
                    // A text book's page depends on the screen; the offset
                    // is the position.
                    await localPositions.save(
                        page: 1,
                        totalPages: nil,
                        charOffset: offset,
                        for: superseded.fileID, ifGeneration: generation
                    )
                }
            }
        }
        await maintainShelf()
        return outcome
    }

    /// Nothing queued may outlive the account that queued it.
    func forgetQueuedWrites() async {
        pausedOwner = nil
        rejectedLists = []
        if !(await outbox.clear()) { saveError = CocoaError(.fileWriteUnknown).localizedDescription }
    }

    // MARK: Offline shelf

    func refreshCopies() async {
        copies = await library.copies()
    }

    func isSaved(_ fileID: UUID) -> Bool {
        copies.contains { $0.fileID == fileID }
    }

    func save(fileID: UUID) {
        guard downloadTasks[fileID] == nil else { return }
        downloads[fileID] = 0
        saveError = nil
        let library = self.library
        let source = self.source
        let checker = statusChecker
        let progress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard self?.downloads[fileID] != nil else { return }
                self?.downloads[fileID] = fraction
            }
        }
        downloadTasks[fileID] = Task { @MainActor [weak self] in
            // Pages are fetched one by one through the signed API client, so
            // the save runs in the app; leaving it briefly does not stop it.
            let background = UIApplication.shared.beginBackgroundTask(withName: "offline-save")
            defer { UIApplication.shared.endBackgroundTask(background) }
            do {
                try await library.save(fileID: fileID, from: source, checking: checker, progress: progress)
            } catch is CancellationError {
            } catch {
                self?.saveError = error.localizedDescription
            }
            await self?.finishDownload(fileID)
        }
    }

    func cancelSave(fileID: UUID) {
        downloadTasks[fileID]?.cancel()
    }

    func remove(fileID: UUID) async {
        downloadTasks[fileID]?.cancel()
        await library.remove(fileID: fileID)
        await refreshCopies()
    }

    func removeAll() async {
        for task in downloadTasks.values { task.cancel() }
        await library.removeAll()
        await refreshCopies()
    }

    private func finishDownload(_ fileID: UUID) async {
        downloadTasks[fileID] = nil
        downloads[fileID] = nil
        await refreshCopies()
    }

    /// Expired copies go; when the server can be asked, copies no longer
    /// allowed go too, and changed ones are fetched again.
    private func maintainShelf() async {
        await library.evictExpired()
        if let statusChecker,
           let result = try? await library.revalidate(using: statusChecker) {
            for fileID in result.stale { save(fileID: fileID) }
        }
        await refreshCopies()
    }
}
