import Foundation
import XCTest
import BeryndaCore
@testable import Berynda

/// The reader's bookmark is a protected action like quick add and saved
/// collections: an anonymous reader is asked to sign in and the bookmark is
/// placed afterwards, on the page captured at the tap.
@MainActor
final class ReaderBookmarkAuthTests: XCTestCase {
    // The one file the UI-test repository serves; see UITestRepository.
    private let readerFileID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!

    func testRepeatedProfileLoadCannotRestoreAccountAfterSignOut() async throws {
        try await finishDelayedProfile(afterSigningInAgain: false)
    }

    func testDelayedProfileCannotOverwriteANewSession() async throws {
        try await finishDelayedProfile(afterSigningInAgain: true)
    }

    private func finishDelayedProfile(afterSigningInAgain signInAgain: Bool) async throws {
        let auth = UITestAuthenticationService()
        let session = SessionController(tokenStore: UITestTokenStore(), authentication: auth)
        let owner = try await session.signIn(email: "reader@example.org", password: "password123")
        let repository = UITestRepository()
        let stale = UserProfile(id: owner.id, email: owner.email, displayName: "Previous session")
        let profiles = DelayedProfile(user: stale)
        let environment = AppEnvironment(catalogRepository: repository, readerRepository: repository, session: session,
            authentication: auth, accountRepository: profiles, libraryRepository: repository,
            feedbackRepository: UITestFeedbackRepository())
        let restoring = Task { await environment.account.restore() }
        for _ in 0..<200 {
            if await profiles.waiting { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await profiles.waiting else { return XCTFail("No pending profile load") }
        await environment.account.loadProfile()
        XCTAssertTrue(environment.account.isBusy)
        XCTAssertNil(environment.account.profile)
        await environment.account.signOut()
        if signInAgain {
            let signedIn = await environment.account.signIn(email: "reader@example.org", password: "password123")
            XCTAssertTrue(signedIn)
        }
        let expected = environment.account.profile
        XCTAssertNotEqual(expected, stale)
        await profiles.resume()
        await restoring.value
        let actual = await session.state()
        XCTAssertEqual(actual, signInAgain ? .authenticated : .anonymous)
        XCTAssertEqual(environment.account.state, actual)
        XCTAssertEqual(environment.account.profile, expected)
    }

    func testDeferredEPUBBookmarkKeepsChapterAndHasNoPage() async throws {
        let environment = AppEnvironment.uiTesting()
        let locator = ReadingLocator(href: "chapter2.xhtml", progression: 0.4)
        environment.requireAuthentication(for: .bookmark(fileID: readerFileID, page: nil, locator: locator))
        _ = await environment.account.signIn(email: "reader@example.org", password: "password123")
        await environment.resumePendingAuthenticatedAction()
        let repository = try XCTUnwrap(environment.catalogRepository as? UITestRepository)
        let request = await repository.lastQuickAdd
        XCTAssertEqual(request?.positionType, "locator")
        XCTAssertNil(request?.pageNumber)
        XCTAssertEqual(request?.positionValue.flatMap(ReadingLocator.linkValue), locator)
    }

    func testDelayedProfileFlushesOnlyAfterOwnerIsKnown() async throws {
        let auth = UITestAuthenticationService()
        let session = SessionController(tokenStore: UITestTokenStore(), authentication: auth)
        let owner = try await session.signIn(email: "reader@example.org", password: "password123")
        let repository = UITestRepository()
        let profiles = DelayedProfile(user: owner)
        let sender = RecordingSender()
        let environment = AppEnvironment(
            catalogRepository: repository, readerRepository: repository, session: session,
            authentication: auth, accountRepository: profiles, libraryRepository: repository,
            feedbackRepository: UITestFeedbackRepository(), mutationSender: sender
        )
        await environment.offline.enqueue(.createList(title: "Books"), ownerID: owner.id)
        let restoring = Task { await environment.account.restore() }
        for _ in 0..<200 {
            if await profiles.waiting { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await profiles.waiting else {
            restoring.cancel()
            return XCTFail("The profile request never started")
        }
        await environment.syncNow()
        let before = await sender.count
        XCTAssertEqual(before, 0)
        await profiles.resume()
        await restoring.value
        for _ in 0..<200 {
            if await sender.count > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let after = await sender.count
        XCTAssertEqual(after, 1)
    }

    func testAnonymousBookmarkAsksForSignInAndResumesAfterwards() async {
        let environment = AppEnvironment.uiTesting()
        XCTAssertNotEqual(environment.account.state, .authenticated)
        XCTAssertFalse(environment.showsAuthentication)

        // Signed out, the library refuses the bookmark instead of saving it.
        let refused = await environment.library.quickAdd(fileID: readerFileID, page: 2)
        XCTAssertEqual(refused, .signInRequired)

        environment.requireAuthentication(for: .bookmark(fileID: readerFileID, page: 2))
        XCTAssertTrue(environment.showsAuthentication)
        XCTAssertNil(environment.authenticatedActionMessage)

        let signedIn = await environment.account.signIn(
            email: "reader@example.org",
            password: "password123"
        )
        XCTAssertTrue(signedIn)
        XCTAssertEqual(environment.account.state, .authenticated)

        await environment.resumePendingAuthenticatedAction()
        XCTAssertEqual(
            environment.authenticatedActionMessage,
            "Закладку додано до бібліографічного списку."
        )
    }

    func testResumeIsANoOpWhileStillAnonymous() async {
        let environment = AppEnvironment.uiTesting()
        environment.requireAuthentication(for: .bookmark(fileID: readerFileID, page: 2))

        await environment.resumePendingAuthenticatedAction()
        XCTAssertNil(environment.authenticatedActionMessage)
        XCTAssertTrue(environment.showsAuthentication)
    }

    func testDismissingSignInDropsThePendingBookmark() async {
        let environment = AppEnvironment.uiTesting()
        environment.requireAuthentication(for: .bookmark(fileID: readerFileID, page: 2))

        // The reader closed the sheet without signing in.
        environment.showsAuthentication = false
        environment.authenticationDismissed()

        // A later sign-in must not place a bookmark the reader gave up on.
        _ = await environment.account.signIn(
            email: "reader@example.org",
            password: "password123"
        )
        await environment.resumePendingAuthenticatedAction()
        XCTAssertNil(environment.authenticatedActionMessage)
    }
}

private actor DelayedProfile: AccountRepository {
    private let user: UserProfile
    private var continuation: CheckedContinuation<Void, Never>?
    init(user: UserProfile) { self.user = user }
    var waiting: Bool { continuation != nil }
    func profile() async throws -> UserProfile {
        if waiting { return user }
        await withCheckedContinuation { continuation = $0 }
        return user
    }
    func resume() { continuation?.resume(); continuation = nil }
    func updateProfile(_ update: ProfileUpdate) async throws -> UserProfile { user }
}

private actor RecordingSender: MutationSending {
    private(set) var count = 0
    func deliver(_ mutation: PendingMutation, idempotencyKey: String) async throws -> OutboxDelivery {
        count += 1
        return .delivered
    }
}
