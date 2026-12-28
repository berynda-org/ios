import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import BeryndaCore

final class MutationOutboxTests: XCTestCase {
    private let owner = UUID(uuidString: "99999999-9999-9999-9999-999999999999")!
    private let fileID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!

    func testMalformedQueueRejectsWritesAndRecoversAfterRepair() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let broken = Data("[{".utf8)
        try broken.write(to: url)
        let queue = MutationOutbox(fileURL: url)
        let accepted = await queue.enqueue(.createList(title: "New"), ownerID: owner)
        XCTAssertFalse(accepted)
        let report = await queue.flush(ownerID: owner, sender: RecordingSender())
        XCTAssertTrue(report.storageFailed)
        XCTAssertEqual(try Data(contentsOf: url), broken)
        try Data("[]".utf8).write(to: url)
        let recovered = await queue.enqueue(.createList(title: "Recovered"), ownerID: owner)
        XCTAssertTrue(recovered)
    }

    func testInterruptedHistoryClearIsCompletedBeforeReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue")
        let queue = MutationOutbox(fileURL: url)
        let other = UUID()
        await queue.enqueue(position(page: 1), ownerID: owner)
        await queue.enqueue(position(page: 2), ownerID: other)
        await queue.enqueue(.createList(title: "Keep"), ownerID: owner, idempotencyKey: "keep-key")
        let original = try Data(contentsOf: url)
        try Data("[".utf8).write(to: url)
        let cleared = await queue.clearPositions(ownerID: owner)
        XCTAssertFalse(cleared)
        try original.write(to: url)
        let recovered = MutationOutbox(fileURL: url)
        let entries = await recovered.entries()
        XCTAssertEqual(entries.map(\.ownerID), [other, owner])
        XCTAssertEqual(entries.last?.idempotencyKey, "keep-key")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("clear").path))
    }

    func testFailedDeliveryCheckpointRetainsOriginalKey() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue")
        let queue = MutationOutbox(fileURL: url)
        await queue.enqueue(.createList(title: "First"), ownerID: owner, idempotencyKey: "first-key")
        await queue.enqueue(.createList(title: "Next"), ownerID: owner)
        let backup = root.appendingPathComponent("original")
        try FileManager.default.moveItem(at: url, to: backup)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let report = await queue.flush(ownerID: owner, sender: RecordingSender())
        XCTAssertTrue(report.storageFailed)
        XCTAssertEqual(report.remaining, 2)
        let entries = await queue.entries()
        XCTAssertEqual(entries.first?.idempotencyKey, "first-key")
    }

    func testLateSaveDoesNotReplaceNewerReadingTime() async {
        let queue = MutationOutbox(fileURL: nil)
        for page in [9, 2] {
            let update = ReadingPositionUpdate(positionType: "page", positionValue: String(page), progressPercent: nil, totalPages: nil)
            await queue.enqueue(.readingPosition(fileID: fileID, update: update,
                clientUpdatedAt: Date(timeIntervalSince1970: Double(page))), ownerID: owner)
        }
        let resumed = await queue.resumePosition(ownerID: owner, fileID: fileID, remote: nil)
        XCTAssertEqual(resumed?.positionValue, "9")
    }

    func testCoalescingCannotHideHistoryRefusal() async {
        let queue = MutationOutbox(fileURL: nil)
        let replacement = position(page: 9)
        let sender = ReplacingSender(queue: queue, owner: owner, replacement: replacement)
        await queue.enqueue(position(page: 1), ownerID: owner)
        let result = await queue.flush(ownerID: owner, sender: sender)
        let calls = await sender.calls
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(result.historyDisabled)
    }

    private actor ReplacingSender: MutationSending {
        let queue: MutationOutbox
        let owner: UUID
        let replacement: PendingMutation
        private(set) var calls = 0
        init(queue: MutationOutbox, owner: UUID, replacement: PendingMutation) {
            self.queue = queue
            self.owner = owner
            self.replacement = replacement
        }
        func deliver(_ mutation: PendingMutation, idempotencyKey: String) async throws -> OutboxDelivery {
            calls += 1
            if calls == 1 { await queue.enqueue(replacement, ownerID: owner) }
            return .historyDisabled
        }
    }

    func testHistoryRefusalStopsQueuedPositionUploads() async throws {
        let response = #"{"recorded":false,"position":null}"#
        let transport = OutboxTransport([(200, response), (204, "")])
        let client = BeryndaAPIClient(baseURL: URL(string: "https://berynda.org/api/v1/")!, transport: transport)
        let queue = MutationOutbox(fileURL: nil)
        for id in [UUID(), UUID()] {
            let update = ReadingPositionUpdate(positionType: "page", positionValue: "3", progressPercent: 10, totalPages: 30)
            await queue.enqueue(.readingPosition(fileID: id, update: update, clientUpdatedAt: Date()), ownerID: owner)
        }
        await queue.enqueue(.deleteList(id: UUID()), ownerID: owner)
        let report = await queue.flush(ownerID: owner, sender: LiveMutationSender(client: client))
        let requests = await transport.requests
        XCTAssertTrue(report.historyDisabled)
        XCTAssertEqual(requests.compactMap { $0.method }, ["PUT", "DELETE"])
        XCTAssertEqual(report.delivered, 1)
        XCTAssertEqual(report.remaining, 0)
    }

    func testTransientFailuresDoNotSilentlyLoseList() async {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let queue = MutationOutbox(fileURL: path)
        await queue.enqueue(.createList(title: "Draft"), ownerID: owner)
        let sender = RecordingSender(failures: Array(repeating: APIError.transport, count: 50))
        for _ in 0..<49 { _ = await queue.flush(ownerID: owner, sender: sender) }
        let report = await queue.flush(ownerID: owner, sender: sender)
        XCTAssertEqual(report.remaining, 1)
        let reopened = MutationOutbox(fileURL: path)
        let paused = await reopened.hasPausedEdits(ownerID: owner)
        XCTAssertTrue(paused)
        let pending = await queue.entries()
        let stillPaused = await reopened.flush(ownerID: owner, sender: sender)
        XCTAssertEqual(stillPaused.delivered, 0)
        _ = await reopened.resolvePaused(ownerID: owner, retry: true)
        let retried = await reopened.flush(ownerID: owner, sender: sender)
        XCTAssertEqual(retried.deliveredKeys, Set(pending.map(\.idempotencyKey)))
    }

    func testDiscardPausedEditLeavesFollowingEdits() async {
        let queue = MutationOutbox(fileURL: nil)
        await queue.enqueue(.createList(title: "Draft"), ownerID: owner)
        await queue.enqueue(.createList(title: "Keep"), ownerID: owner, idempotencyKey: "keep")
        let sender = RecordingSender(failures: Array(repeating: APIError.transport, count: 50))
        for _ in 0..<50 { _ = await queue.flush(ownerID: owner, sender: sender) }
        _ = await queue.resolvePaused(ownerID: owner, retry: false)
        let report = await queue.flush(ownerID: owner, sender: sender)
        XCTAssertEqual(report.deliveredKeys, ["keep"])
    }

    func testRepeatedOfflineAddReconcilesChosenList() async throws {
        let list = UUID(), work = UUID()
        let item = #"{"id":"\#(UUID())","work":"\#(work)"}"#
        let existing = """
        [{"id":"\(list)","title":"Books","citation_style":"apa","visibility":"private",
          "is_pinned":false,"work_count":1,"items":[\(item)]}]
        """
        let transport = OutboxTransport([(200, existing)], postItem: item)
        let client = BeryndaAPIClient(baseURL: URL(string: "https://berynda.org/api/v1/")!, transport: transport)
        _ = try await LiveMutationSender(client: client).deliver(.addWork(listID: list, workID: work), idempotencyKey: "later")
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.method), ["GET"])
    }

    func testPagePositionWithoutOptionalPageNumberIsRecognized() throws {
        let response = """
        [{"id":"\(UUID())","title":"Books","citation_style":"apa","visibility":"private",
          "is_pinned":false,"work_count":1,"items":[{"id":"\(UUID())","work":"\(UUID())",
          "file":"\(fileID)","position_type":"page","position_value":"12"}]}]
        """
        let lists = try JSONDecoder().decode([BibliographyList].self, from: Data(response.utf8))
        let request = QuickAddRequest(workID: nil, fileID: fileID, positionType: "page", positionValue: "12", pageNumber: 12)
        XCTAssertTrue(request.isPresent(in: lists))
    }

    func testUnwritableQueueNeverAcknowledgesAnEdit() async throws {
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let queue = MutationOutbox(fileURL: blocker.appendingPathComponent("queue"))
        let saved = await queue.enqueue(.createList(title: "Lost"), ownerID: owner)
        XCTAssertFalse(saved)
        let pending = await queue.entries()
        XCTAssertTrue(pending.isEmpty)
    }

    func testDisablingHistoryRetainsPendingLists() async {
        let queue = MutationOutbox(fileURL: nil)
        await queue.enqueue(position(page: 5), ownerID: owner)
        await queue.enqueue(.createList(title: "Books"), ownerID: owner)
        await queue.clearPositions(ownerID: owner)
        let entries = await queue.entries()
        XCTAssertEqual(entries.map(\.mutation), [.createList(title: "Books")])
    }

    func testOnlyTheLatestPositionPerFileIsKept() async {
        let outbox = MutationOutbox(fileURL: nil)
        await outbox.enqueue(position(page: 3), ownerID: owner)
        await outbox.enqueue(.deleteList(id: UUID()), ownerID: owner)
        await outbox.enqueue(position(page: 7), ownerID: owner)

        let entries = await outbox.entries()
        XCTAssertEqual(entries.count, 2)
        guard case let .readingPosition(_, update, _) = entries.last?.mutation else {
            return XCTFail("The newest position must be queued last")
        }
        XCTAssertEqual(update.positionValue, "7")
    }

    func testFlushSendsInOrderWithTheKeyFromQueueing() async {
        let outbox = MutationOutbox(fileURL: nil)
        await outbox.enqueue(.createList(title: "Літо"), ownerID: owner, idempotencyKey: "key-1")
        await outbox.enqueue(.renameList(id: UUID(), title: "Осінь"), ownerID: owner, idempotencyKey: "key-2")
        let sender = RecordingSender()

        let report = await outbox.flush(ownerID: owner, sender: sender)

        XCTAssertEqual(report.delivered, 2)
        XCTAssertEqual(report.remaining, 0)
        let keys = await sender.keys
        XCTAssertEqual(keys, ["key-1", "key-2"])
    }

    func testAnotherAccountsWritesAreDroppedNotSent() async {
        let outbox = MutationOutbox(fileURL: nil)
        await outbox.enqueue(.deleteList(id: UUID()), ownerID: UUID())
        let sender = RecordingSender()

        let report = await outbox.flush(ownerID: owner, sender: sender)

        XCTAssertEqual(report.dropped, 1)
        let keys = await sender.keys
        XCTAssertTrue(keys.isEmpty)
        let entries = await outbox.entries()
        XCTAssertTrue(entries.isEmpty)
    }

    func testATransientFailureKeepsTheRestAndRetriesWithTheSameKey() async {
        let outbox = MutationOutbox(fileURL: nil)
        await outbox.enqueue(.createList(title: "Літо"), ownerID: owner, idempotencyKey: "key-1")
        await outbox.enqueue(.createList(title: "Зима"), ownerID: owner, idempotencyKey: "key-2")
        let sender = RecordingSender(failures: [APIError.transport])

        var report = await outbox.flush(ownerID: owner, sender: sender)
        XCTAssertEqual(report.delivered, 0)
        XCTAssertEqual(report.remaining, 2)
        let pending = await outbox.entries()
        XCTAssertEqual(pending.first?.attempts, 1)

        report = await outbox.flush(ownerID: owner, sender: sender)
        XCTAssertEqual(report.delivered, 2)
        let keys = await sender.keys
        XCTAssertEqual(keys, ["key-1", "key-1", "key-2"])
    }

    func testARefusalDropsOnlyThatWrite() async {
        let outbox = MutationOutbox(fileURL: nil)
        await outbox.enqueue(.deleteList(id: UUID()), ownerID: owner)
        await outbox.enqueue(.createList(title: "Літо"), ownerID: owner)
        let sender = RecordingSender(failures: [APIError.forbidden(APIErrorContext())])

        let report = await outbox.flush(ownerID: owner, sender: sender)

        XCTAssertEqual(report.dropped, 1)
        XCTAssertEqual(report.delivered, 1)
    }

    func testASupersededPositionIsReportedForAdoption() async throws {
        let outbox = MutationOutbox(fileURL: nil)
        await outbox.enqueue(position(page: 3), ownerID: owner)
        let stored = try JSONDecoder().decode(
            ReadingPosition.self,
            from: Data(#"{"position_type":"page","position_value":"40","progress_percent":20,"total_pages":212,"last_read_at":"2026-10-22T10:05:00+00:00"}"#.utf8)
        )
        let sender = RecordingSender(delivery: .superseded(SupersededPosition(fileID: fileID, position: stored)))

        let report = await outbox.flush(ownerID: owner, sender: sender)

        XCTAssertEqual(report.superseded.first?.position.positionValue, "40")
    }

    func testTheQueueSurvivesARelaunchAndClearingRemovesIt() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("outbox-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("outbox.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let first = MutationOutbox(fileURL: url)
        await first.enqueue(.createList(title: "Літо"), ownerID: owner, idempotencyKey: "key-1")

        let relaunched = MutationOutbox(fileURL: url)
        let entries = await relaunched.entries()
        XCTAssertEqual(entries.map(\.idempotencyKey), ["key-1"])
        XCTAssertEqual(entries.first?.ownerID, owner)

        await relaunched.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testIdempotencyKeysFollowTheServerRule() {
        XCTAssertTrue(IdempotencyKey.isValid(IdempotencyKey.make()))
        XCTAssertFalse(IdempotencyKey.isValid(""))
        XCTAssertFalse(IdempotencyKey.isValid("has space"))
        XCTAssertFalse(IdempotencyKey.isValid(String(repeating: "a", count: 129)))
        XCTAssertFalse(IdempotencyKey.isValid("ключ"))
    }

    func testQueuedPositionIsSentWithItsTimeAndAdoptsANewerOne() async throws {
        let transport = OutboxTransport([
            (200, #"{"position_type":"page","position_value":"40","progress_percent":20,"total_pages":212,"last_read_at":"2026-10-22T10:05:00+00:00","applied":false}"#),
        ])
        let client = BeryndaAPIClient(baseURL: URL(string: "https://berynda.org/api/v1/")!, transport: transport)
        let sender = LiveMutationSender(client: client)
        let moment = Date(timeIntervalSince1970: 1_792_000_000)

        let delivery = try await sender.deliver(
            .readingPosition(
                fileID: fileID,
                update: ReadingPositionUpdate(positionType: "page", positionValue: "3", progressPercent: 1, totalPages: 212),
                clientUpdatedAt: moment
            ),
            idempotencyKey: "unused"
        )

        guard case let .superseded(superseded) = delivery else { return XCTFail("Expected the stored position") }
        XCTAssertEqual(superseded.position.positionValue, "40")
        let recorded = await transport.requests
        let request = try XCTUnwrap(recorded.first)
        XCTAssertEqual(request.method, "PUT")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any])
        XCTAssertEqual(body["client_updated_at"] as? String, ReadingPositionUpdate.timestamp(moment))
    }

    func testSameEPUBAnchorFromAndroid() throws {
        let response = """
        [{"id":"\(UUID())","title":"List","citation_style":"apa",
          "visibility":"private","is_pinned":false,"work_count":1,"items":[
          {"id":"\(UUID())","work":"\(UUID())","file":"\(fileID)","position_type":"locator",
           "position_value":"{\\"href\\":\\"ch.xhtml\\",\\"progression\\":0.4}"}
        ]}]
        """
        let lists = try JSONDecoder().decode([BibliographyList].self, from: Data(response.utf8))
        let locator = ReadingLocator(href: "ch.xhtml", progression: 0.4, totalProgression: 0.7)
        let request = QuickAddRequest(workID: nil, fileID: fileID, positionType: "locator",
                                      positionValue: locator.encoded(), pageNumber: nil)
        XCTAssertTrue(request.isPresent(in: lists))
        let different = ReadingLocator(href: "ch.xhtml", progression: 0.6, totalProgression: 0.7)
        XCTAssertFalse(QuickAddRequest(workID: nil, fileID: fileID, positionType: "locator",
                                       positionValue: different.encoded(), pageNumber: nil).isPresent(in: lists))
    }

    func testQueuedBookmarkAlreadyPresentSkipsPost() async throws {
        let file = UUID()
        let response = """
        [{"id":"\(UUID())","title":"Мій список","citation_style":"apa",
          "visibility":"private","is_pinned":false,"work_count":1,"items":[
          {"id":"\(UUID())","work":"\(UUID())","file":"\(file)","page_number":12}
        ]}]
        """
        let transport = OutboxTransport([(200, response)])
        let client = BeryndaAPIClient(baseURL: URL(string: "https://berynda.org/api/v1/")!, transport: transport)
        let request = QuickAddRequest(workID: nil, fileID: file, positionType: "page", positionValue: "12", pageNumber: 12)
        let result = try await LiveMutationSender(client: client).deliver(.quickAdd(request), idempotencyKey: "bookmark")
        XCTAssertEqual(result, .delivered)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.method), ["GET"])
    }

    func testCompoundCreateReplaysWithOneKeyPerStep() async throws {
        let list = UUID()
        let work = UUID()
        let transport = OutboxTransport([
            (201, """
            {"id":"\(list)","title":"Books","citation_style":"apa","visibility":"private",
             "is_pinned":false,"work_count":0,"items":[]}
            """),
            (201, "{\"id\":\"\(UUID())\",\"work\":\"\(work)\"}")
        ])
        let client = BeryndaAPIClient(baseURL: URL(string: "https://berynda.org/api/v1/")!, transport: transport)
        let queue = MutationOutbox(fileURL: nil)
        await queue.enqueue(.createListWithWork(title: "Books", workID: work, itemKey: "item"),
                            ownerID: owner, idempotencyKey: "create")
        let report = await queue.flush(ownerID: owner, sender: LiveMutationSender(client: client))
        XCTAssertEqual(report.delivered, 1)
        let recorded = await transport.requests
        XCTAssertEqual(recorded.map { $0.headers[IdempotencyKey.headerName] }, ["create", "item"])
    }

    func testResumeComparesServerTimeAndScopesPendingPositions() async throws {
        let queue = MutationOutbox(fileURL: nil)
        let date = Date(timeIntervalSince1970: 100)
        let update = ReadingPositionUpdate(positionType: "page", positionValue: "3", progressPercent: nil, totalPages: nil)
        await queue.enqueue(.readingPosition(fileID: fileID, update: update, clientUpdatedAt: date), ownerID: owner)
        let newer = ReadingPosition(positionType: "page", positionValue: "5", progressPercent: nil, totalPages: nil,
                                    lastReadAt: "1970-01-01T00:01:40.500Z")
        let resolved = await queue.resumePosition(ownerID: owner, fileID: fileID, remote: newer)
        XCTAssertEqual(resolved, newer)
        let other = await queue.resumePosition(ownerID: UUID(), fileID: fileID, remote: nil)
        XCTAssertNil(other)
        await queue.retirePosition(ownerID: owner, fileID: fileID, through: date.addingTimeInterval(-1))
        let pending = await queue.resumePosition(ownerID: owner, fileID: fileID, remote: nil)
        XCTAssertEqual(pending?.positionValue, "3")
        await queue.retirePosition(ownerID: owner, fileID: fileID, through: date)
        let retired = await queue.entries()
        XCTAssertTrue(retired.isEmpty)
    }

    func testListMutationsCarryTheQueuedKey() async throws {
        let listID = UUID()
        let transport = OutboxTransport([(204, "")])
        let client = BeryndaAPIClient(baseURL: URL(string: "https://berynda.org/api/v1/")!, transport: transport)

        _ = try await LiveMutationSender(client: client).deliver(.deleteList(id: listID), idempotencyKey: "queued-key")

        let recorded = await transport.requests
        let request = try XCTUnwrap(recorded.first)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.headers[IdempotencyKey.headerName], "queued-key")
    }

    func testAKeyedPostIsRetriedAfterAServerError() async throws {
        let transport = OutboxTransport([
            (503, #"{"error":{"code":"UNAVAILABLE"}}"#),
            (201, #"{"id":"aaaaaaaa-1111-1111-1111-111111111111","title":"Літо","description":"","is_public":false,"items":[]}"#),
        ])
        let client = BeryndaAPIClient(
            baseURL: URL(string: "https://berynda.org/api/v1/")!,
            transport: transport,
            sleeper: { _ in }
        )

        _ = try? await LiveLibraryRepository(client: client).createList(title: "Літо", idempotencyKey: "same-key")

        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map { $0.headers[IdempotencyKey.headerName] }, ["same-key", "same-key"])
    }

    private func position(page: Int) -> PendingMutation {
        .readingPosition(
            fileID: fileID,
            update: ReadingPositionUpdate(positionType: "page", positionValue: String(page), progressPercent: nil, totalPages: nil),
            clientUpdatedAt: Date()
        )
    }
}

private actor RecordingSender: MutationSending {
    private(set) var keys: [String] = []
    private var failures: [Error]
    private let delivery: OutboxDelivery

    init(failures: [Error] = [], delivery: OutboxDelivery = .delivered) {
        self.failures = failures
        self.delivery = delivery
    }

    func deliver(_ mutation: PendingMutation, idempotencyKey: String) async throws -> OutboxDelivery {
        keys.append(idempotencyKey)
        if !failures.isEmpty { throw failures.removeFirst() }
        return delivery
    }
}

private struct OutboxRequest: Sendable {
    let method: String?
    let headers: [String: String]
    let body: Data?
}

private actor OutboxTransport: HTTPTransport {
    private var responses: [(Int, String)]
    private(set) var requests: [OutboxRequest] = []

    let postItem: String?
    init(_ responses: [(Int, String)], postItem: String? = nil) {
        self.postItem = postItem
        self.responses = responses
    }

    func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, HTTPURLResponse) {
        requests.append(OutboxRequest(
            method: request.httpMethod,
            headers: request.allHTTPHeaderFields ?? [:],
            body: request.httpBody
        ))
        let (status, body) = request.httpMethod == "POST" && postItem != nil ? (201, postItem!) : responses.removeFirst()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(body.utf8), response)
    }
}
