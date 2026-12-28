import Foundation
import XCTest
@testable import BeryndaCore

/// Same inputs as Android core/network MobileContractsTest.
final class MobileContractsTests: XCTestCase {
    private struct Examples: Decodable {
        struct Topic: Decodable { let length: Int; let ios: Bool }
        let topics: [Topic]
        struct Query: Decodable { let query: String; let valid: Bool }
        struct Locator: Decodable { let raw: String; let valid: Bool }
        struct Message: Decodable { let message: String; let valid: Bool }
        let queries: [Query]
        let locators: [Locator]
        let messages: [Message]
        let work: UUID
        let lists: [BibliographyList]
    }

    private func fixtures() throws -> Examples {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "mobile-contracts", withExtension: "json"))
        return try JSONDecoder().decode(Examples.self, from: Data(contentsOf: url))
    }

    func testTopicLinks() throws {
        for row in try fixtures().topics {
            let url = try XCTUnwrap(URL(string: "https://berynda.org/topics/" + String(repeating: "a", count: row.length)))
            XCTAssertEqual(AppRoute(url: url) != nil, row.ios)
        }
    }

    func testReaderLinksAndLocators() throws {
        let examples = try fixtures()
        for row in examples.queries {
            let url = try XCTUnwrap(URL(string: "https://berynda.org/read/\(examples.work)?\(row.query)"))
            XCTAssertEqual(AppRoute(url: url) != nil, row.valid, row.query)
        }
        for row in examples.locators {
            XCTAssertEqual(ReadingLocator.linkValue(row.raw) != nil, row.valid, row.raw)
        }
    }

    func testSupportCountsCodePoints() throws {
        let context = FeedbackAppContext(appVersion: "1", osVersion: "17", deviceModel: "iPhone", locale: "uk-UA")
        for row in try fixtures().messages {
            let result = try? FeedbackSubmission.support(message: row.message, email: nil, isSignedIn: true, context: context)
            XCTAssertEqual(result != nil, row.valid)
        }
    }

    func testQuickAddUsesOldestDefaultList() throws {
        let examples = try fixtures()
        let request = QuickAddRequest(workID: examples.work, fileID: nil, positionType: nil, positionValue: nil, pageNumber: nil)
        XCTAssertFalse(request.isInDefaultList(examples.lists))
        XCTAssertTrue(request.isInDefaultList(Array(examples.lists.dropLast())))
        XCTAssertFalse(request.isInDefaultList(Array(examples.lists.prefix(1))))
    }
}
