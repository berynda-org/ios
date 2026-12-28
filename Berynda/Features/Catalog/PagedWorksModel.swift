import BeryndaCore
import Combine
import Foundation

/// Shared by the three work lists with a readable-only filter. Header requests
/// and their failure policies stay with the screen that owns them.
@MainActor
class PagedWorksModel<Row: Identifiable & Decodable & Sendable>: ObservableObject {
    @Published private(set) var works: [Row] = []
    @Published private(set) var totalCount = 0
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingNextPage = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var nextPageError: String?
    @Published var readableOnly: Bool
    private var generation = 0
    private var currentPage = 0
    private var hasNextPage = false
    private var loadedFilter: Bool?

    init(readableOnly: Bool) { self.readableOnly = readableOnly }

    func replace<Header>(
        fetch: () async throws -> (Header, PaginatedResponse<Row>),
        applyHeader: (Header) -> Void
    ) async {
        generation += 1
        let request = generation
        let filter = readableOnly
        isLoading = true
        isLoadingNextPage = false
        errorMessage = nil
        nextPageError = nil
        defer { if generation == request { isLoading = false } }
        do {
            let (header, page) = try await fetch()
            guard !Task.isCancelled, generation == request, readableOnly == filter else { return }
            applyHeader(header)
            loadedFilter = filter
            accept(page, number: 1)
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, generation == request, readableOnly == filter else { return }
            errorMessage = error.localizedDescription
        }
    }

    func append(after work: Row, fetch: (Int) async throws -> PaginatedResponse<Row>) async {
        guard work.id == works.last?.id, hasNextPage, !isLoading, !isLoadingNextPage,
              loadedFilter == readableOnly else { return }
        let request = generation
        let initialCount = works.count
        let lastPossiblePage = totalCount
        isLoadingNextPage = true
        nextPageError = nil
        defer { if generation == request { isLoadingNextPage = false } }
        do {
            // A duplicate-only page creates no new last row to trigger another request.
            repeat {
                let number = currentPage + 1
                let page = try await fetch(number)
                guard !Task.isCancelled, generation == request, loadedFilter == readableOnly else { return }
                accept(page, number: number)
            } while hasNextPage && works.count == initialCount && currentPage < lastPossiblePage
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, generation == request, loadedFilter == readableOnly else { return }
            nextPageError = error.localizedDescription
        }
    }

    private func accept(_ page: PaginatedResponse<Row>, number: Int) {
        var rows = number == 1 ? [] : works
        var seen = Set(rows.map(\.id))
        rows.append(contentsOf: page.results.filter { seen.insert($0.id).inserted })
        works = rows
        currentPage = number
        totalCount = page.count
        hasNextPage = page.next != nil && !page.results.isEmpty && rows.count < page.count
    }
}
