import BeryndaCore
import Combine
import Foundation

/// Root topics, or every topic matching a search.
///
/// Roots are asked for with `parent=root` and checked here as well: a server
/// without that filter answers with every topic, so the rows are filtered on
/// `parent_slug` and pages are walked until one has something to show.
@MainActor
final class TopicListViewModel: ObservableObject {
    enum State {
        case loading
        case loaded
        case failed(String)
    }

    @Published private(set) var state: State = .loading
    @Published private(set) var topics: [TopicSummary] = []
    @Published private(set) var isLoadingNextPage = false
    @Published var query = ""
    private let repository: any CatalogRepository
    private var generation = 0
    private var currentPage = 0
    private var replacingRows = false
    @Published private(set) var hasNextPage = false
    private var searchTask: Task<Void, Never>?
    /// Bounds the walk past pages that hold no roots, so a server that
    /// ignores `parent` costs a few requests per scroll, never the whole list.
    private static let maxPagesPerFetch = 8

    init(repository: any CatalogRepository) {
        self.repository = repository
    }

    deinit { searchTask?.cancel() }

    var isSearching: Bool { searchTerm != nil }

    /// Pull to refresh: reloads in place, keeping the list (and the refresh
    /// control it owns) on screen; a failure keeps the rows already shown.
    func refresh() async {
        guard case .loaded = state else { return await load() }
        await load(keepingContent: true)
    }

    func load() async {
        await load(keepingContent: false)
    }

    private func load(keepingContent: Bool) async {
        generation += 1
        let requestGeneration = generation
        let term = searchTerm
        replacingRows = true
        defer { if requestGeneration == generation { replacingRows = false } }
        if !keepingContent { state = .loading }
        isLoadingNextPage = false
        do {
            let fetched = try await fetch(from: 1, term: term)
            guard requestGeneration == generation else { return }
            topics = fetched.rows
            currentPage = fetched.lastPage
            hasNextPage = fetched.hasNext
            state = .loaded
        } catch is CancellationError {
            return
        } catch {
            guard requestGeneration == generation else { return }
            if keepingContent, case .loaded = state { return }
            state = .failed(error.localizedDescription)
        }
    }

    func loadNextPage(after topic: TopicSummary) async {
        guard topic.id == topics.last?.id else { return }
        await loadMore()
    }

    /// The bounded walk may finish without a visible row to trigger pagination.
    func loadMore() async {
        guard case .loaded = state,
              hasNextPage,
              !replacingRows,
              !isLoadingNextPage
        else { return }
        let requestGeneration = generation
        let term = searchTerm
        isLoadingNextPage = true
        defer { if requestGeneration == generation { isLoadingNextPage = false } }
        guard let fetched = try? await fetch(from: currentPage + 1, term: term),
              requestGeneration == generation
        else { return }
        let known = Set(topics.map(\.id))
        topics.append(contentsOf: fetched.rows.filter { !known.contains($0.id) })
        currentPage = fetched.lastPage
        hasNextPage = fetched.hasNext
    }

    func searchChanged() {
        searchTask?.cancel()
        replacingRows = true
        generation += 1
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.load()
        }
    }

    private var searchTerm: String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func fetch(
        from firstPage: Int,
        term: String?
    ) async throws -> (rows: [TopicSummary], lastPage: Int, hasNext: Bool) {
        var page = firstPage
        while true {
            let response = try await repository.topics(
                parent: term == nil ? "root" : nil,
                search: term,
                page: page
            )
            // Counts include direct works only. A parent can still lead to subtopics.
            let rows = response.results.filter { topic in
                (term != nil || topic.isRoot) && (topic.workCount != 0 || !topic.children.isEmpty)
            }
            let hasNext = response.next != nil && !response.results.isEmpty
            if !rows.isEmpty || !hasNext || page - firstPage + 1 >= Self.maxPagesPerFetch {
                return (rows, page, hasNext)
            }
            page += 1
        }
    }
}
