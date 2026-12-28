import BeryndaCore
import Combine
import Foundation

/// One topic: its record (description, subtopics) and its works, read from
/// `works/?topic=` because only that list honours the readable filter.
@MainActor
final class TopicViewModel: PagedWorksModel<WorkSummary> {
    @Published private(set) var topic: TopicSummary?
    let reference: TopicReference
    private let repository: any CatalogRepository

    init(reference: TopicReference, readableOnly: Bool = false, repository: any CatalogRepository) {
        self.reference = reference
        self.repository = repository
        super.init(readableOnly: readableOnly)
    }

    var title: String { topic?.name ?? reference.name }

    private var filters: WorkFilters {
        WorkFilters(readableOnly: readableOnly, topic: reference)
    }

    func load() async {
        let requested = filters
        let needsRecord = topic == nil
        await replace {
            async let record = fetchRecord(needed: needsRecord)
            let page = try await repository.works(search: nil, page: 1, filters: requested)
            return await (record, page)
        } applyHeader: { if let fetched = $0 { topic = fetched } }
    }

    private func fetchRecord(needed: Bool) async -> TopicSummary? {
        guard needed else { return nil }
        return try? await repository.topic(slug: reference.slug)
    }

    func loadNextPage(after work: WorkSummary) async {
        await append(after: work) { number in
            try await repository.works(search: nil, page: number, filters: filters)
        }
    }

    func retryNextPage() async {
        guard let last = works.last else { return }
        await loadNextPage(after: last)
    }
}
