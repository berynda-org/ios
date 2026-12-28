import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import BeryndaCore
@testable import Berynda

/// Writes made without a connection: queued for the signed-in account, sent
/// later, and a newer server position adopted instead of overwritten.
@MainActor
final class OfflineQueueTests: XCTestCase {
    private static let fileID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!


    func testRejectedRenameSurvivesRestartAndCanBeCorrected() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("queue.json")
        let queue = MutationOutbox(fileURL: url)
        let owner = UUID()
        let list = UUID()
        await queue.enqueue(.renameList(id: list, title: "First"), ownerID: owner)
        _ = await queue.flush(ownerID: owner, sender: RejectingSender())

        let reopened = MutationOutbox(fileURL: url)
        let titles = await reopened.rejectedListTitles(ownerID: owner)
        XCTAssertEqual(titles, ["First"])
        await reopened.enqueue(.renameList(id: list, title: "Second"), ownerID: owner)
        let remaining = await reopened.entries()
        XCTAssertEqual(remaining.map(\.mutation), [.renameList(id: list, title: "Second")])
        let paused = await reopened.hasPausedEdits(ownerID: owner)
        XCTAssertFalse(paused)
    }

    func testRejectedRenameIsVisibleAfterSync() async throws {
        let f = try await makeFixture(sender: RejectingSender())
        let owner = try XCTUnwrap(f.account.profile?.id)
        await f.outbox.enqueue(.renameList(id: UUID(), title: "Corrected"), ownerID: owner)
        let report = await f.offline.sync(ownerID: owner)
        XCTAssertEqual(report?.dropped, 1)
        let entries = await f.outbox.entries()
        XCTAssertTrue(entries.contains { $0.refused == true })
        XCTAssertEqual(f.offline.pausedOwner, owner)
        XCTAssertEqual(f.offline.rejectedLists, ["Corrected"])
        let second = await f.offline.sync(ownerID: owner)
        XCTAssertEqual(second?.dropped, 0)
        await f.offline.resolvePaused(retry: false)
        XCTAssertNil(f.offline.pausedOwner)
        XCTAssertTrue(f.offline.rejectedLists.isEmpty)
    }

    func testRefusedListDoesNotLookSuccessfullySynced() async throws {
        let f = try await makeFixture(sender: RejectingSender())
        let owner = try XCTUnwrap(f.account.profile?.id)
        await f.outbox.enqueue(.createList(title: "Draft"), ownerID: owner)
        let report = await f.offline.sync(ownerID: owner)
        XCTAssertEqual(report?.dropped, 1)
        let kept = await f.outbox.entries()
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(f.offline.pausedOwner, owner)
        XCTAssertEqual(f.offline.rejectedLists, ["Draft"])
        let second = await f.offline.sync(ownerID: owner)
        XCTAssertEqual(second?.dropped, 0)
        await f.offline.resolvePaused(retry: false)
        XCTAssertNil(f.offline.pausedOwner)
        XCTAssertTrue(f.offline.rejectedLists.isEmpty)
    }

    func testCompactEPUBBookmarkFitsWithoutEscapedSlashes() async throws {
        let f = try await makeFixture()
        let library = LibraryViewModel(repository: UnreachableLibrary(), account: f.account, offline: f.offline)
        let locator = ReadingLocator(href: String(repeating: "a/", count: 146) + "ch.xhtml",
                                     progression: 0.312345678912, totalProgression: 0.512345678912)
        let result = await library.quickAdd(fileID: Self.fileID, locator: locator)
        XCTAssertEqual(result, .queued)
        let entries = await f.outbox.entries()
        guard case let .quickAdd(request) = entries.first?.mutation else { return XCTFail("Missing bookmark") }
        let value = try XCTUnwrap(request.positionValue)
        XCTAssertLessThanOrEqual(value.unicodeScalars.count, 500)
        XCTAssertEqual(ReadingLocator.decode(from: value), locator)
    }

    func testOversizeEPUBBookmarkIsNotQueuedAsSaved() async throws {
        let f = try await makeFixture()
        let library = LibraryViewModel(repository: UnreachableLibrary(), account: f.account, offline: f.offline)
        let locator = ReadingLocator(href: String(repeating: "a/", count: 146) + "ch.xhtml",
                                     progression: 0.312345678912, totalProgression: 0.512345678912,
                                     cfi: String(repeating: "x", count: 200))
        XCTAssertGreaterThan(try XCTUnwrap(locator.encoded()).unicodeScalars.count, 500)
        let result = await library.quickAdd(fileID: Self.fileID, locator: locator)
        if case .failed = result { return }
        XCTFail("Over 500 scalars, got \(result)")
    }

    func testOfflineBookmarkQueuesWithoutLibrarySnapshot() async throws {
        let f = try await makeFixture()
        let library = LibraryViewModel(repository: UnreachableLibrary(), account: f.account, offline: f.offline)
        let result = await library.quickAdd(fileID: Self.fileID, page: 12)
        let pending = await f.outbox.entries()
        XCTAssertEqual(result, .queued)
        XCTAssertEqual(pending.map(\.mutation), [.quickAdd(QuickAddRequest(
            workID: nil, fileID: Self.fileID, positionType: "page", positionValue: "12", pageNumber: 12
        ))])
        XCTAssertEqual(pending.first?.ownerID, f.account.profile?.id)
        XCTAssertFalse(pending.first?.idempotencyKey.isEmpty ?? true)
    }

    func testNewRenameReplacesOnlyTheSameOwnersPendingTitle() async throws {
        let fixture = try await makeFixture()
        let owner = try XCTUnwrap(fixture.account.profile?.id)
        let library = LibraryViewModel(repository: UnreachableLibrary(), account: fixture.account, offline: fixture.offline)
        let id = UUID()
        await fixture.outbox.enqueue(.renameList(id: id, title: "Other"), ownerID: UUID())
        await fixture.outbox.enqueue(.renameList(id: id, title: "Older"), ownerID: owner)
        let result = await library.renameList(id: id, title: "Newer")
        XCTAssertEqual(result, .queued)
        let entries = await fixture.outbox.entries()
        XCTAssertEqual(entries.map(\.mutation), [.renameList(id: id, title: "Other"), .renameList(id: id, title: "Newer")])
        XCTAssertEqual(entries.last?.ownerID, owner)
    }

    func testAListChangeMadeOfflineIsQueuedForTheAccount() async throws {
        let fixture = try await makeFixture()
        let library = LibraryViewModel(repository: UnreachableLibrary(), account: fixture.account, offline: fixture.offline)
        let listID = UUID()

        let result = await library.deleteList(id: listID)

        XCTAssertEqual(result, .queued)
        let entries = await fixture.outbox.entries()
        XCTAssertEqual(entries.map(\.mutation), [.deleteList(id: listID)])
        XCTAssertEqual(entries.first?.ownerID, fixture.account.profile?.id)
    }

    func testSignedOutChangesAreNotQueued() async throws {
        let fixture = try await makeFixture()
        await fixture.account.signOut()

        await fixture.offline.enqueue(.deleteList(id: UUID()), ownerID: fixture.account.profile?.id)

        let entries = await fixture.outbox.entries()
        XCTAssertTrue(entries.isEmpty)
    }

    func testSignOutDuringFlushDoesNotRestorePosition() async throws {
        try await finishPositionAfterPrivacyChange(signOut: true)
    }

    func testHistoryOptOutDuringFlushDoesNotRestorePosition() async throws {
        try await finishPositionAfterPrivacyChange(signOut: false)
    }

    private func finishPositionAfterPrivacyChange(signOut: Bool) async throws {
        let sender = PausedSender()
        let f = try await makeFixture(sender: sender)
        let owner = try XCTUnwrap(f.account.profile?.id)
        let file = Self.fileID
        await f.outbox.enqueue(.readingPosition(fileID: file,
            update: ReadingPositionUpdate(positionType: "page", positionValue: "3", progressPercent: 1, totalPages: 212),
            clientUpdatedAt: Date()), ownerID: owner)
        let sending = Task { await f.offline.sync(ownerID: owner) }
        try await sender.gate.waitForStart()
        if signOut {
            await f.account.signOut()
            await f.offline.forgetQueuedWrites()
        } else {
            let changed = await f.account.updateProfile(ProfileUpdate(privacySettings: ["reading_history_enabled": false]))
            XCTAssertTrue(changed)
        }
        await sender.resume()
        _ = await sending.value
        let restored = await f.positions.position(for: file)
        XCTAssertNil(restored?.page)
    }

    func testDeliveredRenameReturnsSaved() async throws {
        let f = try await makeFixture(sender: PausedSender())
        let owner = try XCTUnwrap(f.account.profile?.id)
        let id = UUID()
        await f.outbox.enqueue(.renameList(id: id, title: "Older"), ownerID: owner)
        let library = LibraryViewModel(repository: UITestRepository(), account: f.account, offline: f.offline)
        let result = await library.renameList(id: id, title: "Newer")
        XCTAssertEqual(result, .saved)
        let remaining = await f.outbox.entries()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testRejectedRenameIsNotReportedAsQueued() async throws {
        let f = try await makeFixture(sender: RejectingSender())
        let owner = try XCTUnwrap(f.account.profile?.id)
        let id = UUID()
        await f.outbox.enqueue(.renameList(id: id, title: "Older"), ownerID: owner)
        let library = LibraryViewModel(repository: UnreachableLibrary(), account: f.account, offline: f.offline)
        let result = await library.renameList(id: id, title: "Newer")
        let remaining = await f.outbox.entries()
        XCTAssertTrue(remaining.isEmpty)
        guard case .failed = result else { return XCTFail("Rejected, empty queue, reported \(result)") }
    }

    func testDisabledHistoryPurgesPositionsWithoutAMutationSender() async throws {
        let fixture = try await makeFixture()
        let owner = try XCTUnwrap(fixture.account.profile?.id)
        let updated = await fixture.account.updateProfile(ProfileUpdate(privacySettings: ["reading_history_enabled": false]))
        XCTAssertTrue(updated)
        await fixture.positions.save(page: 4, totalPages: 12, for: Self.fileID)
        await fixture.outbox.enqueue(.readingPosition(fileID: Self.fileID,
            update: ReadingPositionUpdate(positionType: "page", positionValue: "4", progressPercent: nil, totalPages: 12),
            clientUpdatedAt: Date()), ownerID: owner)
        await fixture.outbox.enqueue(.createList(title: "Keep"), ownerID: owner)
        await fixture.offline.sync(ownerID: owner)
        let history = await fixture.positions.position(for: Self.fileID)
        let pending = await fixture.outbox.entries()
        XCTAssertNil(history)
        XCTAssertEqual(pending.map(\.mutation), [.createList(title: "Keep")])
    }

    func testLateCreateFailureCannotQueueIntoNewSessionForSameOwner() async throws {
        let fixture = try await makeFixture()
        let account = fixture.account
        let transport = ReauthenticationTransport {
            await account.signOut()
            _ = await account.signIn(email: "reader@example.org", password: "password123")
        }
        let client = BeryndaAPIClient(baseURL: URL(string: "https://berynda.org/api/v1/")!,
                                      transport: transport, sleeper: { _ in })
        let model = LibraryViewModel(repository: LiveLibraryRepository(client: client),
                                     account: account, offline: fixture.offline)
        let result = await model.createList(title: "Old session")
        let pending = await fixture.outbox.entries()
        XCTAssertEqual(result, .signInRequired)
        XCTAssertTrue(pending.isEmpty)
    }

    func testStaleOwnerCannotFlushTheNewAccountsQueue() async throws {
        let fixture = try await makeFixture(sender: PausedSender())
        let owner = try XCTUnwrap(fixture.account.profile?.id)
        await fixture.outbox.enqueue(.createList(title: "Books"), ownerID: owner)
        await fixture.offline.sync(ownerID: UUID())
        let pending = await fixture.outbox.entries()
        XCTAssertEqual(pending.map(\.ownerID), [owner])
    }

    func testSyncSendsTheQueueAndAdoptsANewerPosition() async throws {
        let stored = try JSONDecoder().decode(
            ReadingPosition.self,
            from: Data(#"{"position_type":"page","position_value":"40","progress_percent":20,"total_pages":212}"#.utf8)
        )
        let sender = SupersedingSender(position: SupersededPosition(fileID: Self.fileID, position: stored))
        let fixture = try await makeFixture(sender: sender)
        let owner = try XCTUnwrap(fixture.account.profile?.id)
        await fixture.outbox.enqueue(
            .readingPosition(
                fileID: Self.fileID,
                update: ReadingPositionUpdate(positionType: "page", positionValue: "3", progressPercent: 1, totalPages: 212),
                clientUpdatedAt: Date()
            ),
            ownerID: owner
        )

        await fixture.offline.sync(ownerID: owner)

        let remaining = await fixture.outbox.entries()
        XCTAssertTrue(remaining.isEmpty)
        let local = await fixture.positions.position(for: Self.fileID)
        XCTAssertEqual(local?.page, 40)
    }

    func testCreatedListSurvivesOfflineItemRetry() async throws {
        let f = try await makeFixture()
        let service = PartialListTransport()
        let client = BeryndaAPIClient(baseURL: URL(string: "https://berynda.org/api/v1/")!,
                                      transport: service, sleeper: { _ in })
        let model = LibraryViewModel(repository: LiveLibraryRepository(client: client),
                                     account: f.account, offline: f.offline)
        let work = UUID()
        let first = await model.addWork(work, toNewListTitled: "Books")
        XCTAssertEqual(first, .queued)
        let creates = await service.created
        let attempted = await service.itemAttempts
        let pending = await f.outbox.entries()
        XCTAssertGreaterThan(attempted, 0)
        XCTAssertEqual(creates.count, 1, "Retry must reuse the list already created")
        XCTAssertEqual(pending.count, 1, "The item still needs delivery")
        let listID = try XCTUnwrap(creates.first)
        let itemKey = await service.itemKey
        XCTAssertNotNil(itemKey)
        XCTAssertEqual(pending.first?.mutation, .addWork(listID: listID, workID: work))
        XCTAssertEqual(pending.first?.idempotencyKey, itemKey)
    }

    func testLostCreateResponsePreservesBothStepsAndOriginalKey() async throws {
        let f = try await makeFixture()
        let transport = LostResponseTransport()
        let client = BeryndaAPIClient(baseURL: URL(string: "https://berynda.org/api/v1/")!,
                                      transport: transport, sleeper: { _ in })
        let model = LibraryViewModel(repository: LiveLibraryRepository(client: client),
                                     account: f.account, offline: f.offline)
        let work = UUID()
        let result = await model.addWork(work, toNewListTitled: "Books")
        XCTAssertEqual(result, .queued)
        let pending = await f.outbox.entries()
        let sent = await transport.key
        XCTAssertEqual(pending.first?.idempotencyKey, sent)
        guard case let .createListWithWork(title, id, key) = pending.first?.mutation
        else { return XCTFail("Missing two-step retry") }
        XCTAssertEqual(title, "Books")
        XCTAssertEqual(id, work)
        XCTAssertNotEqual(key, sent)
    }

    func testCreateQueuesExactlyTheKeySentBeforeTimeout() async throws {
        let fixture = try await makeFixture()
        let transport = LostResponseTransport()
        let client = BeryndaAPIClient(
            baseURL: URL(string: "https://berynda.org/api/v1/")!,
            transport: transport
        )
        let library = LibraryViewModel(
            repository: LiveLibraryRepository(client: client),
            account: fixture.account, offline: fixture.offline
        )
        let result = await library.createList(title: "  Books  ")
        XCTAssertEqual(result, .queued)
        let entries = await fixture.outbox.entries()
        let key = await transport.key
        XCTAssertNotNil(key)
        XCTAssertEqual(entries.first?.idempotencyKey, key)
        XCTAssertEqual(entries.first?.mutation, .createList(title: "Books"))
    }

    // MARK: - Fixtures

    private struct Fixture {
        let account: AccountViewModel
        let positions: LocalReadingPositionStore
        let outbox: MutationOutbox
        let offline: OfflineSync
    }

    private func makeFixture(sender: (any MutationSending)? = nil) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineQueueTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let positions = LocalReadingPositionStore(
            directory: directory.appendingPathComponent("positions", isDirectory: true)
        )
        let recentlyViewed = RecentlyViewedStore(
            directory: directory.appendingPathComponent("recently-viewed", isDirectory: true)
        )
        let authentication = UITestAuthenticationService()
        let session = SessionController(tokenStore: UITestTokenStore(), authentication: authentication)
        let account = AccountViewModel(
            session: session,
            authentication: authentication,
            repository: UITestAccountRepository(),
            localPositions: positions,
            recentlyViewed: recentlyViewed
        )
        let signedIn = await account.signIn(email: "reader@example.org", password: "password123")
        XCTAssertTrue(signedIn)
        let outbox = MutationOutbox(fileURL: nil)
        let offline = OfflineSync(
            outbox: outbox,
            library: OfflineLibrary(directory: directory.appendingPathComponent("offline", isDirectory: true)),
            sender: sender,
            statusChecker: nil,
            source: UITestRepository(),
            localPositions: positions,
            account: account
        )
        return Fixture(account: account, positions: positions, outbox: outbox, offline: offline)
    }
}

private actor PausedSender: MutationSending {
    let gate = RequestGate()
    func resume() { gate.release() }
    func deliver(_ mutation: PendingMutation, idempotencyKey: String) async throws -> OutboxDelivery {
        guard case let .readingPosition(file, _, _) = mutation else { return .delivered }
        await gate.pauseFirst()
        let stored = try JSONDecoder().decode(ReadingPosition.self,
            from: Data(#"{"position_type":"page","position_value":"40","progress_percent":20,"total_pages":212}"#.utf8))
        return .superseded(SupersededPosition(fileID: file, position: stored))
    }
}

private struct RejectingSender: MutationSending {
    func deliver(_ mutation: PendingMutation, idempotencyKey: String) async throws -> OutboxDelivery {
        throw APIError.forbidden(APIErrorContext())
    }
}

private struct ReauthenticationTransport: HTTPTransport {
    let replaceSession: @MainActor @Sendable () async -> Void
    func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, HTTPURLResponse) {
        await replaceSession()
        throw URLError(.timedOut)
    }
}

private actor PartialListTransport: HTTPTransport {
    private(set) var created: [UUID] = []
    private(set) var itemAttempts = 0
    private(set) var itemKey: String?
    func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        if request.httpMethod == "POST" && url.lastPathComponent == "lists" {
            let id = UUID()
            created.append(id)
            let json = """
            {"id":"\(id)","title":"Books","citation_style":"apa","visibility":"private",
             "is_pinned":false,"work_count":0,"items":[]}
            """
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil,
                    headerFields: ["Content-Type":"application/json"])!)
        }
        if request.httpMethod == "POST" {
            itemAttempts += 1
            itemKey = request.value(forHTTPHeaderField: IdempotencyKey.headerName)
        }
        throw URLError(.notConnectedToInternet)
    }
}

private actor LostResponseTransport: HTTPTransport {
    private(set) var key: String?
    func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, HTTPURLResponse) {
        key = request.value(forHTTPHeaderField: IdempotencyKey.headerName)
        throw URLError(.timedOut)
    }
}

private struct SupersedingSender: MutationSending {
    let position: SupersededPosition

    func deliver(_ mutation: PendingMutation, idempotencyKey: String) async throws -> OutboxDelivery {
        .superseded(position)
    }
}

/// Every list call fails as if the device had no connection.
private struct UnreachableLibrary: LibraryRepository {
    func continueReading(limit: Int) async throws -> ContinueReadingResponse { throw APIError.transport }
    func bibliographyLists() async throws -> [BibliographyList] { throw APIError.transport }
    func createList(title: String) async throws -> BibliographyList { throw APIError.transport }
    func renameList(id: UUID, title: String) async throws -> BibliographyList { throw APIError.transport }
    func deleteList(id: UUID) async throws { throw APIError.transport }
    func removeItem(listID: UUID, itemID: UUID) async throws { throw APIError.transport }
    func addWork(_ workID: UUID, toList listID: UUID) async throws -> BibliographyItem { throw APIError.transport }
    func quickAdd(
        workID: UUID?,
        fileID: UUID?,
        positionType: String?,
        positionValue: String?,
        pageNumber: Int?
    ) async throws -> BibliographyItem { throw APIError.transport }
    func publicCollections() async throws -> [PublicCollectionSummary] { [] }
    func savedCollections() async throws -> [PublicCollectionSummary] { [] }
    func setCollectionSaved(slug: String, saved: Bool) async throws { throw APIError.transport }
}
