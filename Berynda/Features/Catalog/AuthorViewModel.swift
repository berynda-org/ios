import BeryndaCore
import Combine
import Foundation

@MainActor
final class AuthorViewModel: PagedWorksModel<WorkSummary> {
    @Published private(set) var author: AuthorSummary?
    let authorID: UUID
    private let repository: any CatalogRepository

    init(authorID: UUID, repository: any CatalogRepository) {
        self.authorID = authorID
        self.repository = repository
        super.init(readableOnly: false)
    }

    func load() async {
        let filter = readableOnly
        await replace {
            async let profile = repository.author(id: authorID)
            async let page = repository.works(authorID: authorID, page: 1, readableOnly: filter)
            return try await (profile, page)
        } applyHeader: { author = $0 }
    }

    func loadNextPage(after work: WorkSummary) async {
        await append(after: work) { number in
            try await repository.works(authorID: authorID, page: number, readableOnly: readableOnly)
        }
    }

    func retryNextPage() async {
        guard let last = works.last else { return }
        await loadNextPage(after: last)
    }
}
