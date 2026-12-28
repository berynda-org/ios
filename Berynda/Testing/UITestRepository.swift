import BeryndaCore
import Foundation

#if DEBUG
actor UITestRepository: CatalogRepository, ReaderRepository, LibraryRepository {
    private let decoder = JSONDecoder()

    func works(search: String?, page: Int) async throws -> PaginatedResponse<WorkSummary> {
        let query = search?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let query, !query.isEmpty {
            let results = query.contains("кобзар") ? Self.kobzarWork : ""
            let count = results.isEmpty ? 0 : 1
            return try decode(Self.page(count: count, next: nil, results: results))
        }

        switch page {
        case 1:
            return try decode(
                Self.page(
                    count: 3,
                    next: "https://berynda.org/api/v1/works/?page=2",
                    results: [Self.kobzarWork, Self.forestSongWork].joined(separator: ",")
                )
            )
        case 2:
            return try decode(Self.page(count: 3, next: nil, results: Self.noFileWork))
        default:
            return try decode(Self.page(count: 3, next: nil, results: ""))
        }
    }

    func works(search: String?, page: Int, filters: WorkFilters) async throws -> PaginatedResponse<WorkSummary> {
        guard filters.hasRefinements else {
            if filters.readableOnly {
                let query = (search ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let matches = page == 1 && (query.isEmpty || "кобзар".contains(query))
                return try decode(Self.page(count: matches ? 1 : 0, next: nil, results: matches ? Self.kobzarWork : ""))
            }
            return try await works(search: search, page: page)
        }
        // Every refinement on one small fixture list, served as one page.
        let query = (search ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let years = filters.normalizedYears
        let rows = Self.fixtureRows.filter { row in
            (query.isEmpty || row.title.lowercased().contains(query))
                && (!filters.readableOnly || row.readable)
                && (filters.language == nil || filters.language == "uk")
                && (filters.workType == nil || filters.workType == "book")
                && (years.from.map { row.year >= $0 } ?? true)
                && (years.to.map { row.year <= $0 } ?? true)
                && (filters.topic == nil || row.topics.contains(filters.topic?.slug ?? ""))
        }
        let results = page == 1 ? rows.map(\.json).joined(separator: ",") : ""
        return try decode(Self.page(count: rows.count, next: nil, results: results))
    }

    func facets(search: String?, filters: WorkFilters) async throws -> WorkFacets {
        try decode(Self.facets)
    }

    func topics(parent: String?, search: String?, page: Int) async throws -> PaginatedResponse<TopicSummary> {
        let term = (search ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = [Self.literatureTopic, Self.poetryTopic]
        let rows: [String]
        if !term.isEmpty {
            rows = all.filter { $0.lowercased().contains(term) }
        } else if parent == "root" {
            rows = [Self.literatureTopic]
        } else {
            rows = all
        }
        return try decode(Self.page(count: rows.count, next: nil, results: page == 1 ? rows.joined(separator: ",") : ""))
    }

    func topic(slug: String) async throws -> TopicSummary {
        switch slug {
        case "ukrainska-literatura": return try decode(Self.literatureTopic)
        case "poeziia": return try decode(Self.poetryTopic)
        default: throw UITestFixtureError.missingFixture
        }
    }

    /// One author and one periodical for «шевч…».
    func crossSearch(query: String, types: [String], limit: Int) async throws -> [CrossSearchHit] {
        guard query.lowercased().contains("шевч") else { return [] }
        return [
            CrossSearchHit(
                entityType: "person",
                id: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!,
                label: "Тарас Шевченко",
                birthYear: 1814,
                deathYear: 1861
            ),
            CrossSearchHit(
                entityType: "periodical",
                id: UUID(uuidString: "99999999-0000-0000-0000-000000000001")!,
                label: "Шевченківський вісник"
            ),
        ]
    }

    func periodicals(search: String?, page: Int) async throws -> PaginatedResponse<PeriodicalSummary> {
        let term = (search ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches = page == 1 && (term.isEmpty || "шевченківський вісник".contains(term))
        return try decode(Self.page(count: matches ? 1 : 0, next: nil, results: matches ? Self.periodical : ""))
    }

    func periodical(identifier: String) async throws -> PeriodicalSummary {
        guard identifier == Self.periodicalID.uuidString.lowercased() || identifier == "shevchenkivskyi-visnyk" else {
            throw UITestFixtureError.missingFixture
        }
        return try decode(Self.periodical)
    }

    func periodicalYears(identifier: String) async throws -> [PeriodicalYear] {
        try decode(#"[{"year":1925,"issues_count":1,"works_count":2},{"year":1924,"issues_count":1,"works_count":0}]"#)
    }

    func periodicalIssues(identifier: String, year: Int) async throws -> [PeriodicalIssue] {
        switch year {
        case 1925: return try decode("[\(Self.issue1925)]")
        case 1924: return try decode(#"[{"id":"77777777-1924-0000-0000-000000000001","periodical":"99999999-0000-0000-0000-000000000001","volume":"2","issue":3,"year":1924,"publication_date":null,"title":null,"page_count":null,"cover_image_url":null}]"#)
        default: return []
        }
    }

    func works(issueID: UUID, page: Int, readableOnly: Bool) async throws -> PaginatedResponse<PeriodicalIssueWork> {
        guard issueID == Self.issueID, page == 1 else {
            return try decode(Self.page(count: 0, next: nil, results: ""))
        }
        let kobzar = String(Self.kobzarWork.dropLast()) + #","issue_pages":"3–17"}"#
        let rows = readableOnly ? [kobzar] : [kobzar, Self.noFileWork]
        return try decode(Self.page(count: rows.count, next: nil, results: rows.joined(separator: ",")))
    }

    func periodicalLinks(workID: UUID) async throws -> [WorkPeriodicalLink] {
        guard workID == Self.noFileWorkID else { return [] }
        return try decode(#"[{"id":"66666666-6666-6666-6666-666666666666","work":"33333333-3333-3333-3333-333333333333","periodical_issue":{"id":"77777777-1925-0000-0000-000000000001","periodical":"99999999-0000-0000-0000-000000000001","periodical_name":"Шевченківський вісник","periodical_slug":"shevchenkivskyi-visnyk","volume":null,"issue":"1","year":1925,"publication_date":null,"title":"1925, № 1"},"pages":"40–52","article_number":null,"column_name":null,"doi":null}]"#)
    }

    func author(id: UUID) async throws -> AuthorSummary {
        let name = id.uuidString.lowercased().hasPrefix("aaaaaaaa") ? "Тарас Шевченко" : "Леся Українка"
        return try decode("{\"id\":\"\(id)\",\"display_name\":\"\(name)\",\"birth_year\":1814,\"death_year\":1861,\"bio\":\"Український письменник і художник.\"}")
    }

    func works(authorID: UUID, page: Int, readableOnly: Bool) async throws -> PaginatedResponse<WorkSummary> {
        let isTaras = authorID.uuidString.lowercased().hasPrefix("aaaaaaaa")
        let matches = page == 1 && (isTaras || !readableOnly)
        return try decode(Self.page(count: matches ? 1 : 0, next: nil,
                                    results: matches ? (isTaras ? Self.kobzarWork : Self.forestSongWork) : ""))
    }

    func work(identifier: String) async throws -> WorkSummary {
        let json: String
        switch identifier.lowercased() {
        case "kobzar", Self.kobzarWorkID.uuidString.lowercased():
            // Detail-shaped, unlike the list row, so the enriched
            // bibliography is exercised rather than assumed.
            json = Self.kobzarDetail
        case "lisova-pisnia", Self.forestSongWorkID.uuidString.lowercased():
            json = Self.forestSongWork
        case "slovo-o-polku", Self.noFileWorkID.uuidString.lowercased():
            json = Self.noFileWork
        default:
            throw UITestFixtureError.missingFixture
        }
        return try decode(json)
    }

    func editions(workID: UUID) async throws -> [EditionSummary] {
        switch workID {
        case Self.kobzarWorkID:
            return try decode("[\(Self.readableEdition)]")
        case Self.forestSongWorkID:
            return try decode("[\(Self.restrictedEdition)]")
        case Self.noFileWorkID:
            return try decode("[\(Self.noFileEdition)]")
        default:
            return []
        }
    }

    func info(fileID: UUID) async throws -> ReaderInfo {
        guard fileID == Self.readerFileID else { throw UITestFixtureError.missingFixture }
        if ProcessInfo.processInfo.arguments.contains("--ui-testing-long-text") {
            var json = try JSONSerialization.jsonObject(with: Data(Self.readerInfo.utf8)) as! [String: Any]
            json["rendering_mode"] = "txt"
            json["page_delivery"] = "client_full"
            json["mime_type"] = "text/plain"
            json["total_pages"] = NSNull()
            json["has_toc"] = false
            json["toc"] = [] as [String]
            json["page_labels"] = [] as [String]
            return try JSONDecoder().decode(ReaderInfo.self, from: JSONSerialization.data(withJSONObject: json))
        }
        return try decode(Self.readerInfo)
    }

    func text(fileID: UUID) async throws -> TextReaderContent {
        let body = ProcessInfo.processInfo.arguments.contains("--ui-testing-long-text")
            ? String(repeating: "Тіні забутих предків. " + String(repeating: "Текст для читання. ", count: 12) + "\r\n", count: 625)
            : "Тестовий текст"
        return try JSONDecoder().decode(TextReaderContent.self, from: JSONSerialization.data(
            withJSONObject: ["body": body, "page_offsets": []] as [String: Any]
        ))
    }

    func epubDocument(fileID: UUID) async throws -> Data {
        throw UITestFixtureError.unsupported
    }

    func fullDocument(fileID: UUID) async throws -> Data {
        throw UITestFixtureError.unsupported
    }

    func pagePDF(fileID: UUID, page: Int) async throws -> Data {
        throw UITestFixtureError.unsupported
    }

    func pageImage(fileID: UUID, page: Int, width: Int) async throws -> Data {
        guard fileID == Self.readerFileID, (1...3).contains(page) else {
            throw UITestFixtureError.missingFixture
        }
        return Data(
            base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        )!
    }

    func savePosition(
        fileID: UUID,
        positionType: String,
        positionValue: String,
        progressPercent: Int?,
        totalPages: Int?
    ) async throws -> Bool { true }

    func continueReading(limit: Int) async throws -> ContinueReadingResponse {
        ContinueReadingResponse(recentlyRead: [], historyEnabled: true)
    }

    func bibliographyLists() async throws -> [BibliographyList] { [] }

    func createList(title: String) async throws -> BibliographyList {
        throw UITestFixtureError.unsupported
    }

    // The fixture serves no lists, so there is nothing to rename, delete or
    // take an item out of — exactly what the server answers (404) for a list
    // the reader does not have.
    func renameList(id: UUID, title: String) async throws -> BibliographyList {
        throw UITestFixtureError.missingFixture
    }

    func deleteList(id: UUID) async throws {
        throw UITestFixtureError.missingFixture
    }

    func removeItem(listID: UUID, itemID: UUID) async throws {
        throw UITestFixtureError.missingFixture
    }

    func addWork(_ workID: UUID, toList listID: UUID) async throws -> BibliographyItem {
        guard workID == Self.kobzarWorkID else { throw UITestFixtureError.unsupported }
        return try decode(Self.quickAddedItem)
    }

    private(set) var lastQuickAdd: QuickAddRequest?

    func quickAdd(
        workID: UUID?,
        fileID: UUID?,
        positionType: String?,
        positionValue: String?,
        pageNumber: Int?
    ) async throws -> BibliographyItem {
        lastQuickAdd = QuickAddRequest(
            workID: workID, fileID: fileID, positionType: positionType,
            positionValue: positionValue, pageNumber: pageNumber
        )
        guard workID == Self.kobzarWorkID || fileID == Self.readerFileID else {
            throw UITestFixtureError.unsupported
        }
        return try decode(Self.quickAddedItem)
    }

    func publicCollections() async throws -> [PublicCollectionSummary] { [] }
    func savedCollections() async throws -> [PublicCollectionSummary] { [] }
    func setCollectionSaved(slug: String, saved: Bool) async throws {}

    private func decode<Value: Decodable>(_ json: String) throws -> Value {
        try decoder.decode(Value.self, from: Data(json.utf8))
    }
}

private extension UITestRepository {
    static let kobzarWorkID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    static let forestSongWorkID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    static let noFileWorkID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    static let readerFileID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    static let periodicalID = UUID(uuidString: "99999999-0000-0000-0000-000000000001")!
    static let issueID = UUID(uuidString: "77777777-1925-0000-0000-000000000001")!

    static let periodical = #"{"id":"99999999-0000-0000-0000-000000000001","slug":"shevchenkivskyi-visnyk","name":"Шевченківський вісник","periodical_type":"journal","issn":"1234-5678","language":"uk","description":"Літературний місячник.","publication_place":"Київ","founded_year":1924,"ceased_year":1925,"issues_count":2,"works_count":2}"#

    static let issue1925 = #"{"id":"77777777-1925-0000-0000-000000000001","periodical":"99999999-0000-0000-0000-000000000001","volume":null,"issue":"1","year":1925,"publication_date":null,"title":"1925, № 1","doi":null,"page_count":64,"cover_image_url":null}"#

    static func page(count: Int, next: String?, results: String) -> String {
        let nextValue = next.map { #""\#($0)""# } ?? "null"
        return #"{"count":\#(count),"next":\#(nextValue),"previous":null,"results":[\#(results)]}"#
    }

    struct FixtureRow {
        let json: String
        let title: String
        let year: Int
        let readable: Bool
        let topics: [String]
    }

    static let fixtureRows = [
        FixtureRow(json: kobzarWork, title: "Кобзар", year: 1840, readable: true, topics: ["ukrainska-literatura", "poeziia"]),
        FixtureRow(json: forestSongWork, title: "Лісова пісня", year: 1911, readable: false, topics: ["ukrainska-literatura"]),
        FixtureRow(json: noFileWork, title: "Слово о полку Ігоревім", year: 1187, readable: false, topics: []),
    ]

    static let facets = #"{"total":3,"languages":[{"language":"uk","count":3},{"language":"ru","count":1}],"work_types":[{"work_type":"book","count":3}],"decades":[{"decade":1180,"count":1},{"decade":1840,"count":1},{"decade":1910,"count":1}]}"#

    static let literatureTopic = #"{"id":"eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee","name":"Українська література","name_en":null,"slug":"ukrainska-literatura","parent_slug":null,"parent_name":null,"description":"Класика української літератури.","work_count":2,"year_min":1840,"year_max":1911,"children":[{"id":"eeeeeeee-1111-eeee-eeee-eeeeeeeeeeee","name":"Поезія","name_en":null,"slug":"poeziia","color":null}]}"#

    static let poetryTopic = #"{"id":"eeeeeeee-1111-eeee-eeee-eeeeeeeeeeee","name":"Поезія","name_en":null,"slug":"poeziia","parent_slug":"ukrainska-literatura","parent_name":"Українська література","description":null,"work_count":1,"year_min":1840,"year_max":1840,"children":[]}"#

    static let kobzarWork = #"{"id":"11111111-1111-1111-1111-111111111111","slug":"kobzar","title":"Кобзар","subtitle":"Вибрані поезії","language":"uk","rights_summary":"public_domain","pd_status":"confirmed","first_published_year":1840,"authors":[{"id":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","display_name":"Тарас Шевченко"}],"editions_count":1,"has_text_file":true,"cover_image_url":null,"cover_tone":"burgundy","cover_variant":"frame","cover_glyph":"К"}"#

    static let kobzarDetail = #"{"id":"11111111-1111-1111-1111-111111111111","slug":"kobzar","title":"Кобзар","subtitle":"Вибрані поезії","original_title":null,"language":"uk","additional_languages":["ru"],"first_published_year":1840,"work_type":"book","is_collection":true,"rights_summary":"public_domain","pd_status":"confirmed","editions_count":1,"has_text_file":true,"cover_image_url":null,"cover_tone":"burgundy","cover_variant":"frame","cover_glyph":"К","literary_form":{"id":"cccccccc-cccc-cccc-cccc-cccccccccccc","name":"Поезія","name_en":"Poetry"},"genres":[{"id":"dddddddd-dddd-dddd-dddd-dddddddddddd","name":"Лірика","name_en":"Lyric"}],"topics":[{"id":"eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee","name":"Українська література","name_en":null,"slug":"ukrainska-literatura"}],"contributions":[{"person_id":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","role":"author","person_display_name":"Тарас Шевченко","display_name_override":null},{"person_id":"ffffffff-ffff-ffff-ffff-ffffffffffff","role":"editor","person_display_name":"Іван Редактор","display_name_override":null}]}"#

    static let forestSongWork = #"{"id":"22222222-2222-2222-2222-222222222222","slug":"lisova-pisnia","title":"Лісова пісня","rights_summary":"public_domain","pd_status":"unknown","subtitle":null,"language":"uk","first_published_year":1911,"authors":[{"id":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","display_name":"Леся Українка"}],"editions_count":1,"has_text_file":false,"cover_image_url":null,"cover_tone":"green","cover_variant":"frame","cover_glyph":"Л"}"#

    static let noFileWork = #"{"id":"33333333-3333-3333-3333-333333333333","slug":"slovo-o-polku","title":"Слово о полку Ігоревім","subtitle":null,"language":"uk","first_published_year":1187,"authors":[],"editions_count":1,"has_text_file":false,"cover_image_url":null,"cover_tone":"ochre","cover_variant":"frame","cover_glyph":"С"}"#

    static let readableEdition = #"{"id":"aaaaaaaa-1111-1111-1111-111111111111","work":"11111111-1111-1111-1111-111111111111","display_title":"Кобзар. Видання 1840 року","language":"uk","year":1840,"publisher_name":"Друкарня Є. Фішера","publication_place":"Санкт-Петербург","page_count":3,"readable_file_id":"44444444-4444-4444-4444-444444444444","can_read":true,"can_download":false,"restriction_reason":null,"can_save_offline":true}"#

    static let restrictedEdition = #"{"id":"bbbbbbbb-2222-2222-2222-222222222222","work":"22222222-2222-2222-2222-222222222222","display_title":"Лісова пісня. Архівне видання","language":"uk","year":1914,"publisher_name":"Друкарня В. Бонч-Бруєвича","publication_place":"Київ","page_count":96,"readable_file_id":"55555555-5555-5555-5555-555555555555","can_read":false,"can_download":false,"restriction_reason":"Читання обмежено правовласником"}"#

    static let noFileEdition = #"{"id":"cccccccc-3333-3333-3333-333333333333","work":"33333333-3333-3333-3333-333333333333","display_title":"Бібліографічний запис","language":"uk","year":1800,"publisher_name":null,"publication_place":null,"page_count":null,"readable_file_id":null,"can_read":false,"can_download":false,"restriction_reason":null}"#

    static let readerInfo = #"{"file_id":"44444444-4444-4444-4444-444444444444","edition_id":"aaaaaaaa-1111-1111-1111-111111111111","series_id":null,"work_id":"11111111-1111-1111-1111-111111111111","book":{"title":"Кобзар","subtitle":"Вибрані поезії","authors":["Тарас Шевченко"],"edition_year":1840,"publisher":"Друкарня Є. Фішера","publication_place":"Санкт-Петербург","cover_image_url":null},"mime_type":"application/pdf","file_size_bytes":1024,"rendering_mode":"pdf","page_delivery":"server_pages","pages_extracted":true,"split_pending":false,"split_failed":false,"total_pages":3,"has_toc":true,"toc":[{"id":"dddddddd-dddd-dddd-dddd-dddddddddddd","ordinal":1,"title":"Передмова","page_number":1,"anchor":null,"level":0,"work_id":"11111111-1111-1111-1111-111111111111","children":[]}],"reading_position":null,"rights":{"can_read":true,"can_download_file":false,"can_download_page":false,"can_copy_text":false,"can_print":false,"can_share":false,"restriction_reason":null,"can_save_offline":true},"offline":{"kind":"pages","total_pages":3,"max_age_days":30},"page_labels":[{"page":1,"label":"I","source":"print"},{"page":2,"label":"II","source":"print"},{"page":3,"label":"III","source":"print"}]}"#

    static let quickAddedItem = #"{"id":"eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee","work":"11111111-1111-1111-1111-111111111111","work_title":"Кобзар","work_slug":"kobzar","edition":null,"edition_year":null,"edition_title":null,"file":null,"position_type":null,"position_value":null,"page_number":null,"note":""}"#
}

struct UITestTokenStore: TokenStore {
    func load() throws -> AuthTokens? { nil }
    func save(_ tokens: AuthTokens) throws {}
    func clear() throws {}
}

actor UITestAuthenticationService: AuthenticationServing {
    private var configurationAttempts = 0
    func socialConfiguration() async throws -> SocialProviderConfiguration {
        configurationAttempts += 1
        if configurationAttempts == 1 && ProcessInfo.processInfo.arguments.contains("--ui-testing-social-failure") {
            throw URLError(.notConnectedToInternet)
        }
        return try JSONDecoder().decode(
            SocialProviderConfiguration.self,
            from: Data(#"{"apple_enabled":true,"google_enabled":true,"google_ios_client_id":"366237017432-j02ggoeegtdisdbqpneis3feif807m6q.apps.googleusercontent.com","google_server_client_id":"366237017432-guh10jm0d0ue4958kcemnrmnbffba5kq.apps.googleusercontent.com"}"#.utf8)
        )
    }

    func login(email: String, password: String) async throws -> AuthSession {
        guard email == "reader@example.org", password == "password123" else {
            throw SessionError.invalidCredentials
        }
        return AuthSession(
            tokens: try AuthTokens(
                access: "header.ui-access.signature",
                refresh: "header.ui-refresh.signature"
            ),
            user: UserProfile(
                id: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!,
                email: email,
                displayName: "Тестовий читач"
            )
        )
    }

    func register(email: String, password: String, displayName: String) async throws -> RegistrationResult {
        RegistrationResult(
            id: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!,
            email: email,
            activation: "email_confirmation_required"
        )
    }

    func requestPasswordReset(email: String) async throws {}

    func confirmEmail(token: String) async throws -> UserProfile {
        UserProfile(
            id: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!,
            email: "reader@example.org",
            displayName: "Тестовий читач"
        )
    }

    func confirmPasswordReset(uid: String, token: String, newPassword: String) async throws {}

    func refresh(refreshToken: String) async throws -> AuthTokens {
        throw UITestFixtureError.unsupported
    }

    func logout(accessToken: String, refreshToken: String) async throws {}

    /// `password123` is the fixture account's password; anything else is
    /// the server's INVALID_CURRENT_PASSWORD.
    func changePassword(currentPassword: String, newPassword: String, accessToken: String) async throws -> AuthTokens {
        guard currentPassword == "password123" else { throw AccountSecurityError.invalidCurrentPassword }
        guard newPassword.count >= 8 else { throw AccountSecurityError.passwordRejected(["Пароль занадто короткий."]) }
        return try AuthTokens(access: "header.ui-access-2.signature", refresh: "header.ui-refresh-2.signature")
    }

    func deleteAccount(proof: AccountDeletionProof, accessToken: String) async throws {
        guard case let .password(password) = proof else { throw AccountSecurityError.socialReauthenticationFailed }
        guard password == "password123" else { throw AccountSecurityError.invalidCurrentPassword }
    }
}

/// Accepts every message, as `POST contact/` answers `201 {"ok": true}`.
actor UITestFeedbackRepository: FeedbackRepository {
    private(set) var submissions: [FeedbackSubmission] = []

    func submit(_ submission: FeedbackSubmission) async throws -> FeedbackReceipt {
        submissions.append(submission)
        return FeedbackReceipt(ok: true, id: UUID().uuidString.lowercased())
    }
}

actor UITestAccountRepository: AccountRepository {
    private var user = UserProfile(
        id: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!,
        email: "reader@example.org",
        displayName: "Тестовий читач"
    )

    func profile() async throws -> UserProfile { user }

    func updateProfile(_ update: ProfileUpdate) async throws -> UserProfile {
        user = UserProfile(
            id: user.id,
            email: user.email,
            displayName: update.displayName ?? user.displayName,
            bio: update.bio ?? user.bio,
            institutionName: update.institutionName ?? user.institutionName,
            uiLanguage: update.uiLanguage ?? user.uiLanguage,
            privacySettings: update.privacySettings ?? user.privacySettings,
            hasPassword: user.hasPassword,
            socialProviders: user.socialProviders
        )
        return user
    }
}

private enum UITestFixtureError: LocalizedError {
    case missingFixture
    case unsupported

    var errorDescription: String? {
        switch self {
        case .missingFixture: "Тестові дані відсутні."
        case .unsupported: "Цей тестовий сценарій не підтримується."
        }
    }
}
#endif
