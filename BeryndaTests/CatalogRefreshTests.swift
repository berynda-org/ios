import BeryndaCore
import XCTest
@testable import Berynda

/// Pull to refresh must reload in place. Switching the screen to its loading
/// state replaced the `List` that owns the refresh control mid-gesture: the
/// refresh was cancelled, the spinner never finished and the section headers
/// stayed pinned under the reading switch.
@MainActor
final class CatalogRefreshTests: XCTestCase {
    func testSixthAuditClearedHistoryLeavesNoOfflineCatalogRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recent = RecentlyViewedStore(directory: directory)
        let repo = RefreshStub()
        let page = try await repo.works(search: nil, page: 1)
        await recent.record(try XCTUnwrap(page.results.first))
        let model = CatalogViewModel(repository: repo, recentlyViewed: recent)
        await repo.goOffline()
        await model.load()
        guard case .offlineFallback = model.state else { return XCTFail("Expected initial history") }
        let storage = LocalStorageSummary(readingPositions: LocalReadingPositionStore(directory: directory),
            recentlyViewed: recent, readerTemporaryDirectory: directory.appendingPathComponent("tmp"))
        _ = await storage.clearCaches()
        let disk = await recent.recent()
        XCTAssertTrue(disk.isEmpty)
        if case let .offlineFallback(rows) = model.state { XCTAssertTrue(rows.isEmpty) }
    }

    func testReopenedYearIgnoresEarlierFailure() async throws {
        let repo = RefreshStub()
        let model = PeriodicalViewModel(identifier: "paper", name: "Paper", repository: repo)
        await repo.holdNextRequest()
        let slow = Task { await model.toggle(2020) }
        await repo.waitForHeldRequest()
        await model.toggle(2020)
        await model.toggle(2020)
        guard case .loaded = model.issuesByYear[2020] else { return XCTFail("Missing fresh issues") }
        await repo.release(with: .works([]))
        await slow.value
        guard case .loaded = model.issuesByYear[2020] else { return XCTFail("Late failure replaced fresh issues") }
    }

    func testOldPageCannotOverwriteRefreshedCatalog() async throws {
        let repository = RefreshStub()
        await repository.enablePaging()
        let model = CatalogViewModel(repository: repository)
        await model.load()
        guard case let .loaded(works, _) = model.state else { return XCTFail("No initial page") }
        let last = try XCTUnwrap(works.last)
        await repository.holdNextRequest()
        let refresh = Task { await model.refresh() }
        await repository.waitForHeldRequest()
        let paging = Task { await model.loadNextPageIfNeeded(after: last) }
        for _ in 0..<100 {
            if await repository.pageTwoPending { break }
            await Task.yield()
        }
        await repository.release(with: .works(["Fresh"]))
        await refresh.value
        XCTAssertEqual(workTitles(model), ["Fresh"])
        await repository.releasePageTwo()
        await paging.value
        XCTAssertEqual(workTitles(model), ["Fresh"])
        await model.retryNextPage()
        XCTAssertEqual(workTitles(model), ["Fresh", "First"])
    }

    func testFailedRefreshStillAllowsPagination() async {
        let repository = RefreshStub()
        await repository.enablePaging()
        await repository.releasePageTwo()
        let model = CatalogViewModel(repository: repository)
        await model.load()
        await repository.failNextRequest()
        await model.refresh()
        await model.retryNextPage()
        XCTAssertEqual(workTitles(model)?.count, 2)
    }

    func testCatalogRefreshKeepsTheListOnScreenWhileReloading() async throws {
        let repository = RefreshStub()
        let model = CatalogViewModel(repository: repository)
        await model.load()
        XCTAssertEqual(workTitles(model), ["First"])

        await repository.holdNextRequest()
        let refresh = Task { await model.refresh() }
        await repository.waitForHeldRequest()

        XCTAssertEqual(workTitles(model), ["First"], "The list must stay while the refresh is in flight")

        await repository.release(with: .works(["Second"]))
        await refresh.value
        XCTAssertEqual(workTitles(model), ["Second"])
    }

    func testFailedCatalogRefreshKeepsTheWorksAlreadyShown() async throws {
        let repository = RefreshStub()
        let model = CatalogViewModel(repository: repository)
        await model.load()

        await repository.failNextRequest()
        await model.refresh()

        XCTAssertEqual(workTitles(model), ["First"])
    }

    func testCancelledFirstLoadDoesNotLeaveTheCatalogLoadingForever() async throws {
        let repository = RefreshStub()
        let model = CatalogViewModel(repository: repository)

        await repository.holdNextRequest()
        let load = Task { await model.load() }
        await repository.waitForHeldRequest()
        if case .loading = model.state {} else { XCTFail("Expected the first load to show loading") }

        load.cancel()
        await load.value

        guard case .idle = model.state else {
            return XCTFail("A cancelled load must hand back to .idle, got \(model.state)")
        }
    }

    func testTopicListRefreshKeepsTheTopicsOnScreen() async throws {
        let repository = RefreshStub()
        let model = TopicListViewModel(repository: repository)
        await model.load()
        XCTAssertEqual(model.topics.map(\.name), ["Поезія"])

        await repository.holdNextRequest()
        let refresh = Task { await model.refresh() }
        await repository.waitForHeldRequest()
        guard case .loaded = model.state else { return XCTFail("Topics must stay during a refresh") }
        XCTAssertEqual(model.topics.map(\.name), ["Поезія"])

        await repository.release(with: .topics)
        await refresh.value
        guard case .loaded = model.state else { return XCTFail("Expected loaded topics") }
    }

    func testPeriodicalListRefreshKeepsThePeriodicalsOnScreen() async throws {
        let repository = RefreshStub()
        let model = PeriodicalListViewModel(repository: repository)
        await model.load()
        XCTAssertEqual(model.periodicals.map(\.name), ["Вісник"])

        await repository.failNextRequest()
        await model.refresh()

        guard case .loaded = model.state else { return XCTFail("A failed refresh must keep the periodicals") }
        XCTAssertEqual(model.periodicals.map(\.name), ["Вісник"])
    }

    private func workTitles(_ model: CatalogViewModel) -> [String]? {
        guard case let .loaded(works, _) = model.state else { return nil }
        return works.map(\.title)
    }
}

private actor RefreshStub: CatalogRepository {
    enum Answer: Sendable {
        case works([String])
        case topics
    }

    private var offline = false
    func goOffline() { offline = true }
    private var paging = false
    private var pageGate: CheckedContinuation<Void, Never>?
    private var released = false
    var pageTwoPending: Bool { pageGate != nil }
    func enablePaging() { paging = true }
    func releasePageTwo() {
        released = true
        pageGate?.resume()
    }
    private var holdNext = false
    private var failNext = false
    private var held: CheckedContinuation<Answer, Never>?
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []

    func holdNextRequest() { holdNext = true }
    func failNextRequest() { failNext = true }

    func waitForHeldRequest() async {
        if held != nil { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func release(with answer: Answer) {
        held?.resume(returning: answer)
        held = nil
    }

    /// Answers at once, fails once, or waits: for `release`, or until the
    /// calling task is cancelled, which then throws like a real request.
    private func answer(default value: Answer) async throws -> Answer {
        if failNext {
            failNext = false
            throw APIError.invalidResponse
        }
        guard holdNext else { return value }
        holdNext = false
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Answer, Never>) in
                held = continuation
                heldWaiters.forEach { $0.resume() }
                heldWaiters = []
            }
        } onCancel: {
            Task { await self.release(with: .works([])) }
        }
        try Task.checkCancellation()
        return answer
    }

    func works(search: String?, page: Int) async throws -> PaginatedResponse<WorkSummary> {
        if offline { throw APIError.transport }
        if paging && page == 2 && !released {
            await withCheckedContinuation { pageGate = $0 }
        }
        guard case let .works(titles) = try await answer(default: .works(["First"])) else {
            throw APIError.invalidResponse
        }
        let rows = titles.enumerated().map { index, title in
            #"{"id":"\#(UUID().uuidString)","slug":"w\#(index)","title":"\#(title)","editions_count":1}"#
        }
        if paging {
            return try Self.decode(
                #"{"count":2,"next":"https://berynda.org/api/v1/works/?page=2","previous":null,"results":[\#(rows.joined(separator: ","))]}"#
            )
        }
        return try Self.decode(
            #"{"count":\#(rows.count),"next":null,"previous":null,"results":[\#(rows.joined(separator: ","))]}"#
        )
    }

    func topics(parent: String?, search: String?, page: Int) async throws -> PaginatedResponse<TopicSummary> {
        _ = try await answer(default: .topics)
        return try Self.decode(#"""
        {"count":1,"next":null,"previous":null,"results":[
          {"id":"11111111-0000-0000-0000-000000000001","name":"Поезія","slug":"poeziia","parent_slug":null,"work_count":4,"children":[]}
        ]}
        """#)
    }

    func periodicalIssues(identifier: String, year: Int) async throws -> [PeriodicalIssue] {
        guard case .topics = try await answer(default: .topics) else { throw APIError.transport }
        return try Self.decode(#"[{"id":"99999999-0000-0000-0000-000000000001","year":2020}]"#)
    }

    func periodicals(search: String?, page: Int) async throws -> PaginatedResponse<PeriodicalSummary> {
        _ = try await answer(default: .topics)
        return try Self.decode(#"""
        {"count":1,"next":null,"previous":null,"results":[
          {"id":"99999999-0000-0000-0000-000000000001","slug":"visnyk","name":"Вісник","issues_count":1,"works_count":1}
        ]}
        """#)
    }

    func work(identifier: String) async throws -> WorkSummary { throw APIError.invalidResponse }
    func editions(workID: UUID) async throws -> [EditionSummary] { [] }

    private static func decode<Value: Decodable>(_ json: String) throws -> Value {
        try JSONDecoder().decode(Value.self, from: Data(json.utf8))
    }
}
