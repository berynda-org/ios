import Foundation
import XCTest
@testable import BeryndaCore

final class OfflineLibraryTests: XCTestCase {
    func testOnlyMatchingRevisionRenewsReadyCopy() throws {
        let start = Date(timeIntervalSince1970: 1)
        let now = Date(timeIntervalSince1970: 9)
        let copy = OfflineCopy(fileID: fileID, workID: UUID(), title: "Book", authors: [],
            kind: .content, totalPages: nil, maxAgeDays: 30, savedAt: start, lastOpenedAt: start,
            lastValidatedAt: start, serverUpdatedAt: "a", byteCount: 20, needsRefresh: false)
        func status(_ revision: String?, allowed: Bool = true) -> OfflineFileStatus {
            OfflineFileStatus(id: fileID.uuidString, canSaveOffline: allowed, canRead: true, updatedAt: revision)
        }
        XCTAssertNil(copy.validated(by: status("a", allowed: false), at: now))
        XCTAssertEqual(copy.validated(by: status(nil), at: now), copy)
        XCTAssertEqual(copy.validated(by: status("a"), at: now)?.lastValidatedAt, now)
        let stale = try XCTUnwrap(copy.validated(by: status("b"), at: now))
        XCTAssertTrue(stale.needsRefresh)
        XCTAssertEqual(stale.validated(by: status("a"), at: now)?.lastValidatedAt, start)
    }

    private let fileID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!

    func testLateStatusCannotInvalidateReplacement() async throws {
        struct DelayedStatus: OfflineStatusChecking {
            let replace: @Sendable () async throws -> Void
            func offlineStatus(fileIDs: [UUID]) async throws -> [OfflineFileStatus] {
                try await replace()
                return [OfflineFileStatus(id: fileIDs[0].uuidString, canSaveOffline: true, canRead: true, updatedAt: "A")]
            }
        }
        let library = OfflineLibrary(directory: temporaryDirectory())
        let source = OfflineSourceStub(info: try readerInfo(mode: "txt", delivery: "client_full",
            offline: #"{"kind":"content","max_age_days":30}"#))
        let id = fileID
        let first = StatusStub(statuses: [OfflineFileStatus(id: id.uuidString, canSaveOffline: true, canRead: true, updatedAt: "A")])
        let second = StatusStub(statuses: [OfflineFileStatus(id: id.uuidString, canSaveOffline: true, canRead: true, updatedAt: "B")])
        try await library.save(fileID: id, from: source, checking: first)
        let result = try await library.revalidate(using: DelayedStatus {
            await library.remove(fileID: id)
            try await library.save(fileID: id, from: source, checking: second)
        })
        let latest = await library.copy(fileID: id)
        XCTAssertEqual(latest?.serverUpdatedAt, "B")
        XCTAssertEqual(latest?.needsRefresh, false)
        XCTAssertTrue(result.stale.isEmpty)
    }

    func testColdShelfRejectsManifestFromAnotherFolder() async throws {
        let directory = temporaryDirectory()
        let library = OfflineLibrary(directory: directory)
        let info = try readerInfo(mode: "pdf", delivery: "server_pages",
                                  offline: #"{"kind":"pages","total_pages":2,"max_age_days":30}"#)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info))
        let folder = directory.appendingPathComponent(fileID.uuidString.lowercased())
        try FileManager.default.moveItem(at: folder, to: directory.appendingPathComponent(UUID().uuidString.lowercased()))
        let shelf = await OfflineLibrary(directory: directory).copies()
        XCTAssertTrue(shelf.isEmpty)
    }

    func testEmptyPageCannotStayReady() async throws {
        let directory = temporaryDirectory()
        let library = OfflineLibrary(directory: directory)
        let info = try readerInfo(mode: "pdf", delivery: "server_pages",
                                  offline: #"{"kind":"pages","total_pages":2,"max_age_days":30}"#)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info))
        let folder = directory.appendingPathComponent(fileID.uuidString.lowercased())
        try Data().write(to: folder.appendingPathComponent("pages/2"))
        let restarted = OfflineLibrary(directory: directory)
        let shelf = await restarted.copies()
        XCTAssertTrue(shelf.isEmpty)
    }

    func testShelfOmitsExpiredCopiesBeforeSync() async throws {
        let clock = TestClock(Date())
        let directory = temporaryDirectory()
        let library = OfflineLibrary(directory: directory, now: { clock.now })
        let info = try readerInfo(mode: "txt", delivery: "client_full",
                                  offline: #"{"kind":"content","max_age_days":1}"#)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info))
        clock.advance(days: 2)
        let restarted = OfflineLibrary(directory: directory, now: { clock.now })
        let shelf = await restarted.copies()
        let text = await restarted.text(fileID: fileID)
        XCTAssertNil(text)
        XCTAssertTrue(shelf.isEmpty)
    }

    func testNewPolicyDuringDownloadWins() async throws {
        let clock = TestClock(Date())
        let directory = temporaryDirectory()
        let library = OfflineLibrary(directory: directory, now: { clock.now })
        let info = try readerInfo(mode: "txt", delivery: "client_full",
                                  offline: #"{"kind":"content","max_age_days":30}"#)
        let latest = try readerInfo(mode: "txt", delivery: "client_full",
                                    offline: #"{"kind":"content","max_age_days":1}"#)
        let id = fileID
        let live = OfflineAwareReaderRepository(live: OfflineSourceStub(info: latest), library: library)
        let source = OfflineSourceStub(info: info)
        await source.onContent { _ = try await live.info(fileID: id) }
        let saved = try await library.save(fileID: id, from: source)
        XCTAssertEqual(saved.maxAgeDays, 1)
        let restarted = OfflineLibrary(directory: directory, now: { clock.now })
        let metadata = await restarted.readerInfo(fileID: id)
        XCTAssertEqual(metadata?.offline?.maxAgeDays, 1)
        let calls = await source.callbackCount
        XCTAssertEqual(calls, 1)
        clock.advance(days: 2)
        let content = await restarted.text(fileID: id)
        XCTAssertNil(content)
    }

    func testUnknownRevisionDoesNotRenewOrRemoveCopy() async throws {
        let clock = TestClock(Date())
        let library = OfflineLibrary(directory: temporaryDirectory(), now: { clock.now })
        let info = try readerInfo(mode: "txt", delivery: "client_full",
                                  offline: #"{"kind":"content","max_age_days":3}"#)
        let initial = StatusStub(statuses: [
            OfflineFileStatus(id: fileID.uuidString, canSaveOffline: true, canRead: true, updatedAt: "A")
        ])
        let saved = try await library.save(fileID: fileID, from: OfflineSourceStub(info: info), checking: initial)
        clock.advance(days: 2)
        _ = try await library.revalidate(using: StatusStub(statuses: [
            OfflineFileStatus(id: fileID.uuidString, canSaveOffline: true, canRead: true, updatedAt: nil)
        ]))
        let unchanged = await library.copy(fileID: fileID)
        XCTAssertEqual(unchanged, saved)
        clock.advance(days: 2)
        let expired = await library.copies()
        XCTAssertTrue(expired.isEmpty)
    }

    func testFormatChangeInvalidatesOldDownload() async throws {
        let library = OfflineLibrary(directory: temporaryDirectory())
        let plan = #"{"kind":"content","max_age_days":30}"#
        let text = try readerInfo(mode: "txt", delivery: "client_full", offline: plan)
        let epub = try readerInfo(mode: "epub", delivery: "client_full", offline: plan)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: text))
        let live = OfflineAwareReaderRepository(live: OfflineSourceStub(info: epub), library: library)
        _ = try await live.info(fileID: fileID)
        let previous = await library.text(fileID: fileID)
        XCTAssertNil(previous)
    }

    func testOpeningUnchangedRestrictedBookDoesNotAbortSave() async throws {
        let library = OfflineLibrary(directory: temporaryDirectory())
        let original = try readerInfo(mode: "pdf", delivery: "server_pages",
                                      offline: #"{"kind":"pages","total_pages":1,"max_age_days":30}"#)
        let json = String(decoding: try JSONEncoder().encode(original), as: UTF8.self)
            .replacingOccurrences(of: #""can_copy_text":true"#, with: #""can_copy_text":false"#)
        let info = try JSONDecoder().decode(ReaderInfo.self, from: Data(json.utf8))
        XCTAssertFalse(info.rights.canCopyText)
        let id = fileID
        let live = OfflineAwareReaderRepository(live: OfflineSourceStub(info: info), library: library)
        let source = OfflineSourceStub(info: info)
        await source.onContent { _ = try await live.info(fileID: id) }
        do {
            try await library.save(fileID: id, from: source)
        } catch {
            XCTFail("Unchanged read and save rights should permit this save: \(error)")
        }
        let stored = await library.readerInfo(fileID: id)
        XCTAssertEqual(stored?.rights.canCopyText, false)
    }

    func testShorterRetentionAppliesAfterOnlineOpen() async throws {
        let clock = TestClock(Date())
        let directory = temporaryDirectory()
        let library = OfflineLibrary(directory: directory, now: { clock.now })
        let original = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":30}"#)
        let updated = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":1}"#)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: original))
        let repo = OfflineAwareReaderRepository(live: OfflineSourceStub(info: updated), library: library)
        _ = try await repo.info(fileID: fileID)
        clock.advance(days: 2)
        let reopened = OfflineLibrary(directory: directory, now: { clock.now })
        let retained = await reopened.text(fileID: fileID)
        XCTAssertNil(retained)
    }

    func testMissingContentCannotStayReady() async throws {
        let directory = temporaryDirectory()
        let library = OfflineLibrary(directory: directory)
        let info = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":30}"#)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info))
        try FileManager.default.removeItem(at: directory.appendingPathComponent(fileID.uuidString.lowercased()).appendingPathComponent("content.json"))
        let restarted = OfflineLibrary(directory: directory)
        let copies = await restarted.copies()
        XCTAssertTrue(copies.isEmpty)
    }

    func testMissingStoredPageLeavesShelfOnRestart() async throws {
        let directory = temporaryDirectory()
        let info = try readerInfo(mode: "pdf", delivery: "client_full",
            offline: #"{"kind":"pages","total_pages":3,"max_age_days":30}"#)
        let library = OfflineLibrary(directory: directory)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info))
        let folder = directory.appendingPathComponent(fileID.uuidString.lowercased())
        try FileManager.default.removeItem(at: folder.appendingPathComponent("pages/2"))
        let active = await library.copies()
        XCTAssertTrue(active.isEmpty)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info))
        let restored = await library.pageImage(fileID: fileID, page: 2)
        XCTAssertNotNil(restored)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("pages/2"))
        let copies = await OfflineLibrary(directory: directory).copies()
        XCTAssertTrue(copies.isEmpty)
    }

    func testStaleRevisionCannotRenewOldBytes() async throws {
        let clock = TestClock(Date())
        let library = OfflineLibrary(directory: temporaryDirectory(), now: { clock.now })
        let info = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":3}"#)
        func checker(_ version: String) -> StatusStub {
            StatusStub(statuses: [
                OfflineFileStatus(id: fileID.uuidString, canSaveOffline: true, canRead: true, updatedAt: version)
            ])
        }
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info), checking: checker("A"))
        clock.advance(days: 2)
        let result = try await library.revalidate(using: checker("B"))
        XCTAssertEqual(result.stale, [fileID])
        await library.noteOpened(fileID: fileID)
        _ = try await library.revalidate(using: checker("B"))
        let stored = await library.copy(fileID: fileID)
        XCTAssertEqual(stored?.serverUpdatedAt, "A")
        clock.advance(days: 2)
        let oldBytes = await library.text(fileID: fileID)
        XCTAssertNil(oldBytes)
    }

    func testCopyPolicyOnNextOfflineOpen() async throws {
        let saved = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":30}"#)
        let directory = temporaryDirectory()
        let library = OfflineLibrary(directory: directory)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: saved))
        let encoded = try JSONEncoder().encode(saved)
        let updated = String(decoding: encoded, as: UTF8.self)
            .replacingOccurrences(of: #""can_copy_text":true"#, with: #""can_copy_text":false"#)
        let limited = try JSONDecoder().decode(ReaderInfo.self, from: Data(updated.utf8))
        let online = OfflineAwareReaderRepository(live: OfflineSourceStub(info: limited), library: library)
        let fresh = try await online.info(fileID: fileID)
        XCTAssertFalse(fresh.rights.canCopyText)
        let offline = OfflineAwareReaderRepository(live: OfflineSourceStub(info: nil), library: OfflineLibrary(directory: directory))
        let fallback = try await offline.info(fileID: fileID)
        XCTAssertFalse(fallback.rights.canCopyText)
    }

    func testConcurrentDownloadsShareCapacity() async throws {
        let info = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":30}"#)
        let source = OfflineSourceStub(info: info)
        let sample = try await OfflineLibrary(directory: temporaryDirectory()).save(fileID: fileID, from: source)
        let cap = sample.byteCount + 3
        let library = OfflineLibrary(directory: temporaryDirectory(), capacity: cap)
        let concurrent = OfflineSourceStub(info: info, pairRequests: true)
        async let first = try? library.save(fileID: fileID, from: concurrent)
        async let second = try? library.save(fileID: UUID(), from: concurrent)
        let copies = await [first, second].compactMap { $0 }
        XCTAssertEqual(copies.count, 1)
        let saved = try XCTUnwrap(copies.first)
        let text = await library.text(fileID: saved.fileID)
        XCTAssertNotNil(text)
        let size = await library.totalBytes()
        XCTAssertLessThanOrEqual(size, cap)
    }

    func testLiveRevocationPreventsOfflineReopen() async throws {
        let library = OfflineLibrary(directory: temporaryDirectory())
        let info = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":30}"#)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info))
        let live = OfflineAwareReaderRepository(live: OfflineSourceStub(info: try fixtureInfo()), library: library)
        let current = try await live.info(fileID: fileID)
        XCTAssertFalse(current.rights.canSaveOffline)
        let copy = await library.copy(fileID: fileID)
        XCTAssertNil(copy)
        let offline = OfflineAwareReaderRepository(live: OfflineSourceStub(info: nil), library: library)
        do {
            _ = try await offline.info(fileID: fileID)
            XCTFail("Revoked book reopened offline")
        } catch APIError.transport {}
    }

    func testReaderInfoDecodesOfflineRightsAndOlderServersSayNo() throws {
        let info = try readerInfo(mode: "pdf", delivery: "client_full", offline: #"{"kind":"pages","total_pages":3,"max_age_days":30}"#)
        XCTAssertTrue(info.rights.canSaveOffline)
        XCTAssertEqual(info.offline, OfflinePolicy(kind: .pages, totalPages: 3, maxAgeDays: 30))

        let older = try fixtureInfo()
        XCTAssertFalse(older.rights.canSaveOffline)
        XCTAssertNil(older.offline)
    }

    func testAPagedCopyIsSavedAndReadFromStoredPages() async throws {
        let library = OfflineLibrary(directory: temporaryDirectory())
        let source = OfflineSourceStub(info: try readerInfo(
            mode: "pdf", delivery: "client_full",
            offline: #"{"kind":"pages","total_pages":3,"max_age_days":30}"#
        ))

        let copy = try await library.save(fileID: fileID, from: source)

        XCTAssertEqual(copy.kind, .pages)
        XCTAssertEqual(copy.totalPages, 3)
        let pages = await source.pageRequests
        XCTAssertEqual(pages, [1, 2, 3])
        let storedInfo = await library.readerInfo(fileID: fileID)
        let stored = try XCTUnwrap(storedInfo)
        XCTAssertEqual(stored.pageDelivery, .serverPages)
        XCTAssertEqual(stored.resource, .pageImage)
        let page = await library.pageImage(fileID: fileID, page: 2)
        XCTAssertEqual(page, Data("page-2".utf8))

        // Offline, the reader gets the saved record and pages.
        let reader = OfflineAwareReaderRepository(live: OfflineSourceStub(info: nil), library: library)
        let offlineInfo = try await reader.info(fileID: fileID)
        XCTAssertEqual(offlineInfo.resource, .pageImage)
        let offlinePage = try await reader.pageImage(fileID: fileID, page: 3, width: 1_600)
        XCTAssertEqual(offlinePage, Data("page-3".utf8))
    }

    func testTextIsSavedAsContent() async throws {
        let library = OfflineLibrary(directory: temporaryDirectory())
        let source = OfflineSourceStub(info: try readerInfo(
            mode: "txt", delivery: "client_full",
            offline: #"{"kind":"content","max_age_days":30}"#
        ))

        try await library.save(fileID: fileID, from: source)

        let text = await library.text(fileID: fileID)
        XCTAssertEqual(text?.body, "Тестовий текст")
    }

    func testNothingIsKeptWithoutTheRight() async throws {
        let library = OfflineLibrary(directory: temporaryDirectory())
        let source = OfflineSourceStub(info: try fixtureInfo())

        do {
            try await library.save(fileID: fileID, from: source)
            XCTFail("Must not save without can_save_offline")
        } catch {
            XCTAssertEqual(error as? OfflineSaveError, .notAllowed)
        }
        let copies = await library.copies()
        XCTAssertTrue(copies.isEmpty)
    }

    func testTheSizeCapStopsASaveAndLeavesNothing() async throws {
        let directory = temporaryDirectory()
        let library = OfflineLibrary(directory: directory, capacity: 10)
        let source = OfflineSourceStub(info: try readerInfo(
            mode: "pdf", delivery: "client_full",
            offline: #"{"kind":"pages","total_pages":3,"max_age_days":30}"#
        ))

        do {
            try await library.save(fileID: fileID, from: source)
            XCTFail("Must not exceed the cap")
        } catch {
            XCTAssertEqual(error as? OfflineSaveError, .storageFull)
        }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testCopiesExpireAfterMaxAgeWithoutOpening() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_792_000_000))
        let library = OfflineLibrary(directory: temporaryDirectory(), now: { clock.now })
        let source = OfflineSourceStub(info: try readerInfo(
            mode: "txt", delivery: "client_full",
            offline: #"{"kind":"content","max_age_days":30}"#
        ))
        try await library.save(fileID: fileID, from: source)

        clock.advance(days: 29)
        var evicted = await library.evictExpired()
        XCTAssertTrue(evicted.isEmpty)
        await library.noteOpened(fileID: fileID)

        clock.advance(days: 29)
        evicted = await library.evictExpired()
        XCTAssertTrue(evicted.isEmpty, "Opening restarted the window")

        clock.advance(days: 2)
        evicted = await library.evictExpired()
        XCTAssertEqual(evicted, [fileID])
    }

    func testRevalidationRemovesDisallowedCopiesAndFlagsChangedOnes() async throws {
        let library = OfflineLibrary(directory: temporaryDirectory())
        let other = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
        let info = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":30}"#)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info))
        try await library.save(fileID: other, from: OfflineSourceStub(info: info))

        var checker = StatusStub(statuses: [
            OfflineFileStatus(id: fileID.uuidString.lowercased(), canSaveOffline: true, canRead: true, updatedAt: "A"),
            OfflineFileStatus(id: other.uuidString.lowercased(), canSaveOffline: false, canRead: true, updatedAt: "A"),
        ])
        var result = try await library.revalidate(using: checker)
        XCTAssertEqual(result.removed, [other])
        XCTAssertEqual(result.stale, [fileID], "A legacy copy has no verified baseline")

        checker = StatusStub(statuses: [
            OfflineFileStatus(id: fileID.uuidString.lowercased(), canSaveOffline: true, canRead: true, updatedAt: "B"),
        ])
        result = try await library.revalidate(using: checker)
        XCTAssertEqual(result.stale, [fileID])
        let copies = await library.copies()
        XCTAssertEqual(copies.map(\.fileID), [fileID])
    }

    func testCopiesSurviveARelaunch() async throws {
        let directory = temporaryDirectory()
        let info = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":30}"#)
        try await OfflineLibrary(directory: directory).save(fileID: fileID, from: OfflineSourceStub(info: info))

        let relaunched = OfflineLibrary(directory: directory)
        let copies = await relaunched.copies()
        XCTAssertEqual(copies.map(\.title), ["Енеїда"])
    }

    func testDownloadAndLegacyMigrationStripAccountPosition() async throws {
        let directory = temporaryDirectory()
        let info = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":30}"#)
        XCTAssertNotNil(info.readingPosition)
        let library = OfflineLibrary(directory: directory)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: info))
        let url = directory.appendingPathComponent(fileID.uuidString.lowercased()).appendingPathComponent("info.json")
        let clean = try JSONDecoder().decode(ReaderInfo.self, from: Data(contentsOf: url))
        XCTAssertNil(clean.readingPosition)
        // Simulate a copy left on disk by a previous version.
        try JSONEncoder().encode(info).write(to: url)
        let reopened = OfflineLibrary(directory: directory)
        let restored = await reopened.readerInfo(fileID: fileID)
        XCTAssertNotNil(restored)
        XCTAssertNil(restored?.readingPosition)
        XCTAssertNil(try JSONDecoder().decode(ReaderInfo.self, from: Data(contentsOf: url)).readingPosition)
    }

    func testFailedPageOrManifestDoesNotReplacePreviousCopy() async throws {
        let directory = temporaryDirectory()
        let library = OfflineLibrary(directory: directory)
        let text = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":30}"#)
        try await library.save(fileID: fileID, from: OfflineSourceStub(info: text))
        let pages = try readerInfo(mode: "pdf", delivery: "client_full", offline: #"{"kind":"pages","total_pages":2,"max_age_days":30}"#)
        let staging = directory.appendingPathComponent(".\(fileID.uuidString.lowercased()).partial")
        for path in ["pages/2", "manifest.json"] {
            let blocked = staging.appendingPathComponent(path)
            do {
                try await library.save(fileID: fileID, from: OfflineSourceStub(info: pages)) { _ in
                    try? FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
                }
                XCTFail("Must report the failed write")
            } catch {}
            let restored = await OfflineLibrary(directory: directory).text(fileID: fileID)
            XCTAssertNotNil(restored)
        }
    }

    func testFirstRevalidationDetectsChangeAndExpiredOpenCannotExtendLifetime() async throws {
        let clock = TestClock(Date())
        let library = OfflineLibrary(directory: temporaryDirectory(), now: { clock.now })
        let info = try readerInfo(mode: "txt", delivery: "client_full", offline: #"{"kind":"content","max_age_days":1}"#)
        func checker(_ version: String) -> StatusStub {
            StatusStub(statuses: [
                OfflineFileStatus(id: fileID.uuidString, canSaveOffline: true, canRead: true, updatedAt: version)
            ])
        }
        let copy = try await library.save(fileID: fileID, from: OfflineSourceStub(info: info), checking: checker("A"))
        XCTAssertEqual(copy.serverUpdatedAt, "A")
        let result = try await library.revalidate(using: checker("B"))
        XCTAssertEqual(result.stale, [fileID])
        clock.advance(days: 2)
        await library.noteOpened(fileID: fileID)
        let expired = await library.text(fileID: fileID)
        XCTAssertNil(expired)
    }

    // MARK: - Fixtures

    private func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func fixtureInfo() throws -> ReaderInfo {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reader-info-text", withExtension: "json"))
        return try JSONDecoder().decode(ReaderInfo.self, from: Data(contentsOf: url))
    }

    private func readerInfo(mode: String, delivery: String, offline: String) throws -> ReaderInfo {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reader-info-text", withExtension: "json"))
        var json = try String(contentsOf: url, encoding: .utf8)
        json = json.replacingOccurrences(of: "\"rendering_mode\": \"txt\"", with: "\"rendering_mode\": \"\(mode)\"")
        json = json.replacingOccurrences(of: "\"page_delivery\": \"client_full\"", with: "\"page_delivery\": \"\(delivery)\", \"offline\": \(offline)")
        json = json.replacingOccurrences(of: "\"restriction_reason\": null", with: "\"restriction_reason\": null, \"can_save_offline\": true")
        return try JSONDecoder().decode(ReaderInfo.self, from: Data(json.utf8))
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(days: Int) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(TimeInterval(days) * 86_400)
    }
}

private struct StatusStub: OfflineStatusChecking {
    let statuses: [OfflineFileStatus]
    func offlineStatus(fileIDs: [UUID]) async throws -> [OfflineFileStatus] { statuses }
}

/// A reader source that answers with canned content; `info` nil behaves as
/// an unreachable network.
private actor OfflineSourceStub: ReaderRepository {
    let infoValue: ReaderInfo?
    private(set) var pageRequests: [Int] = []

    private var duringContent: (@Sendable () async throws -> Void)?
    private(set) var callbackCount = 0
    func onContent(_ callback: @escaping @Sendable () async throws -> Void) { duringContent = callback }

    private let pairRequests: Bool
    private var waiter: CheckedContinuation<Void, Never>?

    init(info: ReaderInfo?, pairRequests: Bool = false) {
        self.pairRequests = pairRequests
        infoValue = info
    }

    func info(fileID: UUID) async throws -> ReaderInfo {
        guard let infoValue else { throw APIError.transport }
        return infoValue
    }

    func text(fileID: UUID) async throws -> TextReaderContent {
        if let duringContent {
            try await duringContent()
            callbackCount += 1
        }
        if pairRequests {
            if let waiter { waiter.resume() }
            else { await withCheckedContinuation { waiter = $0 } }
        }
        return try JSONDecoder().decode(TextReaderContent.self, from: Data(#"{"body":"Тестовий текст","page_offsets":[]}"#.utf8))
    }

    func epubDocument(fileID: UUID) async throws -> Data { throw APIError.transport }
    func fullDocument(fileID: UUID) async throws -> Data { throw APIError.transport }
    func pagePDF(fileID: UUID, page: Int) async throws -> Data { throw APIError.transport }

    func pageImage(fileID: UUID, page: Int, width: Int) async throws -> Data {
        guard infoValue != nil else { throw APIError.transport }
        try await duringContent?()
        pageRequests.append(page)
        return Data("page-\(page)".utf8)
    }

    func savePosition(
        fileID: UUID,
        positionType: String,
        positionValue: String,
        progressPercent: Int?,
        totalPages: Int?
    ) async throws -> Bool { true }
}
