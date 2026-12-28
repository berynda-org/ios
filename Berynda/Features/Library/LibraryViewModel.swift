import BeryndaCore
import Combine
import Foundation

@MainActor
final class LibraryViewModel: ObservableObject {
    enum State {
        case signedOut
        case loading
        case loaded(
            continueReading: ContinueReadingResponse,
            lists: [BibliographyList],
            savedCollections: [PublicCollectionSummary]
        )
        case failed(String)
    }

    enum SaveResult: Equatable {
        case saved
        case removed
        case alreadySaved
        case inProgress
        case signInRequired
        /// No connection: kept on the device and sent when it returns.
        case queued
        case failed(String)
    }

    /// `BibliographyList.title` on the server is a `CharField(max_length=255)`
    /// that may not be blank. Django counts that length in code points, so it
    /// is checked on unicode scalars here: `String.count` counts grapheme
    /// clusters and would pass a title of combined emoji the server rejects.
    static let maximumListTitleLength = 255

    @Published private(set) var state: State = .signedOut
    @Published private(set) var isMutating = false
    @Published private(set) var publicCollections: [PublicCollectionSummary] = []
    @Published private(set) var discoveryError: String?
    private var loadGeneration = 0
    private let repository: any LibraryRepository
    private let account: AccountViewModel
    private let offline: OfflineSync?
    private var subscriptions = Set<AnyCancellable>()
    var accountForObservation: AccountViewModel { account }
    /// Shared with the reader, which queues positions the same way.
    var offlineSync: OfflineSync? { offline }

    init(repository: any LibraryRepository, account: AccountViewModel, offline: OfflineSync? = nil) {
        self.repository = repository
        self.account = account
        self.offline = offline
        account.$sessionID.dropFirst().sink { [weak self] _ in
            self?.state = .signedOut
        }.store(in: &subscriptions)
        account.$profile.sink { [weak self] profile in
            guard profile?.readingHistoryEnabled == false,
                  case let .loaded(_, lists, collections) = self?.state else { return }
            self?.state = .loaded(continueReading: Self.hiddenHistory, lists: lists, savedCollections: collections)
        }.store(in: &subscriptions)
    }

    private static let hiddenHistory = ContinueReadingResponse(recentlyRead: [], historyEnabled: false)

    /// A change that failed only for want of a connection is queued for the
    /// signed-in account instead of lost; anything else is a real failure.
    private func queueIfOffline(_ error: Error, key: String, owner: UUID?, _ mutation: PendingMutation) async -> SaveResult? {
        guard let offline,
              (error as? APIError) == .transport,
              let owner, owner == account.profile?.id
        else { return nil }
        guard await offline.enqueue(mutation, ownerID: owner, key: key) else {
            return .failed(CocoaError(.fileWriteUnknown).localizedDescription)
        }
        return .queued
    }

    /// A retry belongs to the session that sent the request, even if the same
    /// person signs in again while the response is in flight.
    private func submit(
        _ mutation: PendingMutation,
        key: String,
        success: SaveResult = .saved,
        send: () async throws -> Void
    ) async -> SaveResult {
        let session = account.sessionID
        let owner = account.profile?.id
        func current() -> Bool { session == account.sessionID && account.state == .authenticated }
        do {
            try await send()
        } catch {
            guard current() else { return .signInRequired }
            if let queued = await queueIfOffline(error, key: key, owner: owner, mutation) {
                return current() ? queued : .signInRequired
            }
            // Creation may have succeeded even if its response could not be read.
            if case .createList = mutation { await reload() }
            return current() ? .failed(error.localizedDescription) : .signInRequired
        }
        guard current() else { return .signInRequired }
        await reload()
        return current() ? success : .signInRequired
    }

    func load() async {
        await load(keepingSnapshot: false)
    }

    /// Re-fetches after a mutation. The server renumbers a list's items and
    /// recounts it on every change, so the snapshot is replaced wholesale
    /// rather than patched by hand — but a loaded screen stays up meanwhile,
    /// so the list the reader just edited neither blinks to a spinner nor
    /// collapses.
    private func reload() async {
        await load(keepingSnapshot: true)
    }

    @discardableResult
    private func load(keepingSnapshot: Bool) async -> Error? {
        loadGeneration += 1
        let generation = loadGeneration
        let session = account.sessionID
        func current() -> Bool {
            generation == loadGeneration && session == account.sessionID && account.state == .authenticated
        }
        guard account.state == .authenticated else {
            state = .signedOut
            return nil
        }
        if keepingSnapshot, case .loaded = state {
            // Left on screen until the fresh snapshot replaces it.
        } else {
            state = .loading
        }
        do {
            async let recent = repository.continueReading(limit: 20)
            async let lists = repository.bibliographyLists()
            async let saved = repository.savedCollections()
            let values = try await (recent, lists, saved)
            guard current() else { return nil }
            state = .loaded(
                continueReading: account.profile?.readingHistoryEnabled == false ? Self.hiddenHistory : values.0,
                lists: values.1,
                savedCollections: values.2
            )
            return nil
        } catch is CancellationError {
            guard current(), case .loading = state else { return nil }
            state = .failed(URLError(.cancelled).localizedDescription)
            return nil
        } catch {
            guard current() else { return nil }
            state = .failed(error.localizedDescription)
            return error
        }
    }

    func loadPublicCollections() async {
        discoveryError = nil
        do {
            publicCollections = try await repository.publicCollections()
        } catch is CancellationError {
            return
        } catch {
            discoveryError = error.localizedDescription
        }
    }

    /// Brings the snapshot in line with the account for callers that only
    /// need it — the collection save buttons, which must know what is already
    /// saved before the reader ever opens the Library tab, and which re-run
    /// this whenever the account state changes. Signing out drops the snapshot
    /// so one reader's saved collections are never shown as saved to the
    /// next. A `.failed` snapshot is left alone while signed in: the library
    /// screen owns that retry.
    func loadIfNeeded() async {
        guard account.state == .authenticated else {
            if case .signedOut = state { return }
            state = .signedOut
            return
        }
        switch state {
        case .signedOut, .failed: await load()
        case .loading, .loaded: break
        }
    }

    /// Whether `collection` is in the loaded snapshot of saved collections.
    ///
    /// Matched by slug: that is the key the save endpoint is addressed by, so
    /// it is the one identity guaranteed to agree between a catalog shelf, a
    /// work page and the saved list. Nothing is reported saved until the
    /// snapshot has loaded, nor to a reader who is no longer signed in.
    func isCollectionSaved(_ collection: PublicCollectionSummary) -> Bool {
        guard account.state == .authenticated,
              case let .loaded(_, _, saved) = state else { return false }
        return saved.contains { $0.slug == collection.slug }
    }

    // Every mutation below claims `isMutating` straight after its guard and
    // before its first `await`. The guard is only a guard if nothing can
    // suspend between checking the flag and setting it: the snapshot fetch a
    // save may need first is such a suspension, and a second mutation started
    // from another screen during it used to pass the guard as well.

    func setCollectionSaved(_ collection: PublicCollectionSummary, saved: Bool) async -> SaveResult {
        guard account.state == .authenticated else { return .signInRequired }
        guard !isMutating else { return .inProgress }
        isMutating = true
        defer { isMutating = false }
        let session = account.sessionID
        if saved {
            if case .loaded = state {
                // The current snapshot can be used for duplicate detection.
            } else {
                await load()
                guard session == account.sessionID, account.state == .authenticated else { return .signInRequired }
                guard case .loaded = state else {
                    if case let .failed(message) = state { return .failed(message) }
                    return .failed(L("Не вдалося перевірити збережені колекції."))
                }
            }
            // Re-saving would re-POST and report success over a no-op.
            if isCollectionSaved(collection) { return .alreadySaved }
        }
        do {
            try await repository.setCollectionSaved(slug: collection.slug, saved: saved)
            guard session == account.sessionID else { return .signInRequired }
            await reload()
            guard session == account.sessionID else { return .signInRequired }
            return saved ? .saved : .removed
        } catch {
            guard session == account.sessionID else { return .signInRequired }
            return .failed(error.localizedDescription)
        }
    }

    /// `charOffset` marks a place in a text book: a UTF-16 offset into its
    /// body, stored as a `char` position the web reader also opens. `page`
    /// then goes along as the informational page number only, because a
    /// text book's pages depend on the screen it was read on.
    func quickAdd(
        workID: UUID? = nil,
        fileID: UUID? = nil,
        page: Int? = nil,
        charOffset: Int? = nil,
        locator: ReadingLocator? = nil
    ) async -> SaveResult {
        guard account.state == .authenticated else { return .signInRequired }
        guard !isMutating else { return .inProgress }
        isMutating = true
        defer { isMutating = false }
        let position: (type: String, value: String)?
        if let locator {
            guard locator.isRestorable, let value = locator.encoded(), value.unicodeScalars.count <= 500,
                  (locator.href?.unicodeScalars.count ?? 0) <= 300,
                  (locator.cfi?.unicodeScalars.count ?? 0) <= 300 else {
                return .failed(L("Не вдалося зберегти місце закладки в EPUB."))
            }
            position = (type: "locator", value: value)
        } else if let charOffset {
            position = (type: "char", value: String(charOffset))
        } else if let page {
            position = (type: "page", value: String(page))
        } else {
            position = nil
        }
        let key = IdempotencyKey.make()
        let owner = account.profile?.id
        let request = QuickAddRequest(
            workID: workID,
            fileID: fileID,
            positionType: position?.type,
            positionValue: position?.value,
            pageNumber: page
        )
        let session = account.sessionID
        if case .loaded = state {
            // The current snapshot can be used for duplicate detection.
        } else {
            let error = await load(keepingSnapshot: false)
            guard session == account.sessionID else { return .signInRequired }
            guard case .loaded = state else {
                if let error, let queued = await queueIfOffline(error, key: key, owner: owner, .quickAdd(request)) {
                    return queued
                }
                if case let .failed(message) = state { return .failed(message) }
                return .failed(L("Не вдалося перевірити бібліотечний список."))
            }
        }
        if request.isPresent(in: lists) { return .alreadySaved }
        return await submit(.quickAdd(request), key: key) {
            _ = try await repository.keyed(key).quickAdd(
                workID: workID,
                fileID: fileID,
                positionType: position?.type,
                positionValue: position?.value,
                pageNumber: page
            )
        }
    }

    /// The reader's own lists from the loaded snapshot; empty until it loads.
    var lists: [BibliographyList] {
        guard account.state == .authenticated, case let .loaded(_, lists, _) = state else { return [] }
        return lists
    }

    /// Files a work into one list the reader picked. Quick add cannot: the
    /// server always puts its items into a default list.
    func addWork(_ workID: UUID, toList listID: UUID) async -> SaveResult {
        guard account.state == .authenticated else { return .signInRequired }
        guard !isMutating else { return .inProgress }
        isMutating = true
        defer { isMutating = false }
        let list = lists.first { $0.id == listID }
        if list?.items.contains(where: { $0.work == workID && $0.file == nil }) == true {
            return .alreadySaved
        }
        let key = IdempotencyKey.make()
        return await submit(.addWork(listID: listID, workID: workID), key: key) {
            _ = try await repository.keyed(key).addWork(workID, toList: listID)
        }
    }

    /// Creates a list and files the work into it in one step, for the
    /// "new list" entry of a work page's list menu.
    func addWork(_ workID: UUID, toNewListTitled title: String) async -> SaveResult {
        guard account.state == .authenticated else { return .signInRequired }
        guard !isMutating else { return .inProgress }
        guard let clean = Self.validListTitle(title) else {
            return .failed(
                L("Назва списку не може бути порожньою чи довшою за \(Self.maximumListTitleLength) символів.")
            )
        }
        isMutating = true
        defer { isMutating = false }
        let session = account.sessionID
        let owner = account.profile?.id
        let createKey = IdempotencyKey.make()
        let itemKey = IdempotencyKey.make()
        var createdID: UUID?
        do {
            let list = try await repository.keyed(createKey).createList(title: clean)
            guard session == account.sessionID else { return .signInRequired }
            createdID = list.id
            _ = try await repository.keyed(itemKey).addWork(workID, toList: list.id)
            await reload()
            return .saved
        } catch {
            guard session == account.sessionID else { return .signInRequired }
            // Once creation is confirmed only the item POST needs replay.
            let mutation: PendingMutation = if let createdID {
                .addWork(listID: createdID, workID: workID)
            } else {
                .createListWithWork(title: clean, workID: workID, itemKey: itemKey)
            }
            if let queued = await queueIfOffline(
                error, key: createdID == nil ? createKey : itemKey, owner: owner, mutation
            ) { return queued }
            await reload()
            return .failed(error.localizedDescription)
        }
    }

    /// A failure stays in the sheet that asked for it. It used to replace the
    /// whole library with an error screen, although the lists already shown
    /// were still valid.
    func createList(title: String) async -> SaveResult {
        guard account.state == .authenticated else { return .signInRequired }
        guard !isMutating else { return .inProgress }
        guard let clean = Self.validListTitle(title) else {
            return .failed(
                L("Назва списку не може бути порожньою чи довшою за \(Self.maximumListTitleLength) символів.")
            )
        }
        isMutating = true
        defer { isMutating = false }
        let key = IdempotencyKey.make()
        return await submit(.createList(title: clean), key: key) {
            _ = try await repository.keyed(key).createList(title: clean)
        }
    }

    /// The title as the server will store it — trimmed, not blank and at most
    /// `maximumListTitleLength` code points — or nil if it would be refused.
    static func validListTitle(_ title: String) -> String? {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.unicodeScalars.count <= maximumListTitleLength else {
            return nil
        }
        return clean
    }

    func renameList(id: UUID, title: String) async -> SaveResult {
        guard account.state == .authenticated else { return .signInRequired }
        guard !isMutating else { return .inProgress }
        guard let clean = Self.validListTitle(title) else {
            return .failed(
                L("Назва списку не може бути порожньою чи довшою за \(Self.maximumListTitleLength) символів.")
            )
        }
        isMutating = true
        defer { isMutating = false }
        let key = IdempotencyKey.make()
        let owner = account.profile?.id
        let session = account.sessionID
        if let offline, let owner, await offline.outbox.hasPendingRename(ownerID: owner, listID: id) {
            guard session == account.sessionID else { return .signInRequired }
            guard await offline.enqueue(.renameList(id: id, title: clean), ownerID: owner, key: key) else {
                return .failed(CocoaError(.fileWriteUnknown).localizedDescription)
            }
            guard session == account.sessionID else { return .signInRequired }
            let report = await offline.sync(ownerID: owner, foregroundRenameKey: key)
            guard session == account.sessionID else { return .signInRequired }
            if report?.deliveredKeys.contains(key) == true {
                await reload()
                return .saved
            }
            let pending = await offline.outbox.entries()
            guard session == account.sessionID else { return .signInRequired }
            if pending.contains(where: { $0.ownerID == owner && $0.idempotencyKey == key }) { return .queued }
            return .failed(report?.refusals[key] ?? APIError.invalidResponse.localizedDescription)
        }
        guard session == account.sessionID else { return .signInRequired }
        return await submit(.renameList(id: id, title: clean), key: key) {
            _ = try await repository.keyed(key).renameList(id: id, title: clean)
        }
    }

    func deleteList(id: UUID) async -> SaveResult {
        guard account.state == .authenticated else { return .signInRequired }
        guard !isMutating else { return .inProgress }
        isMutating = true
        defer { isMutating = false }
        let key = IdempotencyKey.make()
        return await submit(.deleteList(id: id), key: key, success: .removed) {
            try await repository.keyed(key).deleteList(id: id)
        }
    }

    func removeItem(listID: UUID, itemID: UUID) async -> SaveResult {
        guard account.state == .authenticated else { return .signInRequired }
        guard !isMutating else { return .inProgress }
        isMutating = true
        defer { isMutating = false }
        let key = IdempotencyKey.make()
        return await submit(.removeItem(listID: listID, itemID: itemID), key: key, success: .removed) {
            try await repository.keyed(key).removeItem(listID: listID, itemID: itemID)
        }
    }
}

extension LibraryViewModel.SaveResult {
    static var queuedMessage: String {
        L("Немає з’єднання. Зміну збережено на пристрої й буде надіслано, щойно з’явиться мережа.")
    }
}
