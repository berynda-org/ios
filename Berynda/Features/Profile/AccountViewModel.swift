import BeryndaCore
import Combine
import Foundation

@MainActor
final class AccountViewModel: ObservableObject {
    @Published private(set) var state: SessionState = .anonymous {
        didSet {
            if oldValue == .authenticated && state != .authenticated {
                sessionID = UUID()
                isBusy = false
                profile = nil
            }
        }
    }
    @Published private(set) var sessionID = UUID()
    @Published private(set) var profile: UserProfile?
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    @Published var registrationEmail: String?
    @Published var passwordResetEmail: String?
    @Published private(set) var emailConfirmationComplete = false
    @Published private(set) var passwordResetComplete = false
    @Published private(set) var socialProviders = SocialProviderConfiguration.disabled
    enum SocialProviderLoadState: Equatable { case idle, loading, loaded, failed }
    @Published private(set) var socialProviderLoadState: SocialProviderLoadState = .idle

    private let session: SessionController
    private let authentication: any AuthenticationServing
    private let repository: any AccountRepository
    private let localPositions: LocalReadingPositionStore
    private let recentlyViewed: RecentlyViewedStore
    private var didRestore = false

    /// `UserDefaults` key behind the interface-language picker. Seeded from the
    /// server profile so a signed-in reader's stored preference is not silently
    /// replaced by whatever this device happened to have.
    static let interfaceLanguageKey = AppLanguage.storageKey

    init(
        session: SessionController,
        authentication: any AuthenticationServing,
        repository: any AccountRepository,
        localPositions: LocalReadingPositionStore,
        recentlyViewed: RecentlyViewedStore
    ) {
        self.session = session
        self.authentication = authentication
        self.repository = repository
        self.localPositions = localPositions
        self.recentlyViewed = recentlyViewed
    }

    func restore() async {
        guard !didRestore else { return }
        didRestore = true
        await syncSessionState()
        guard state == .authenticated else { return }
        await loadProfile()
    }

    func signIn(email: String, password: String) async -> Bool {
        guard !isBusy else { return false }
        return await perform {
            let user = try await session.signIn(email: email, password: password)
            apply(profile: user)
            state = .authenticated
            registrationEmail = nil
        }
    }

    /// Called by the screens that host `SocialSignInButtons`. The buttons
    /// cannot load this themselves: they render nothing until a provider is
    /// known, and SwiftUI never runs a `.task` attached to an empty view.
    func loadSocialProviders() async {
        guard socialProviderLoadState != .loading, socialProviderLoadState != .loaded else { return }
        socialProviderLoadState = .loading
        do {
            socialProviders = try await authentication.socialConfiguration()
            socialProviderLoadState = .loaded
        } catch is CancellationError {
            socialProviderLoadState = .idle
        } catch {
            socialProviderLoadState = .failed
        }
    }

    func socialSignIn(provider: SocialProvider, linking: Bool,
                      authorize: (SocialChallenge) async throws -> SocialCredential) async -> Bool {
        guard !isBusy else { return false }
        return await perform {
            let challenge = try await session.socialChallenge(provider: provider, linking: linking)
            let credential = try await authorize(challenge)
            try Task.checkCancellation()
            let user: UserProfile
            if linking { user = try await session.link(credential) }
            else { user = try await session.signIn(credential) }
            apply(profile: user)
            state = .authenticated
            registrationEmail = nil
        }
    }

    func register(email: String, password: String, displayName: String) async -> Bool {
        await perform {
            emailConfirmationComplete = false
            let result = try await authentication.register(
                email: email,
                password: password,
                displayName: displayName
            )
            registrationEmail = result.requiresEmailConfirmation ? result.email : nil
        }
    }

    func requestPasswordReset(email: String) async -> Bool {
        await perform {
            passwordResetComplete = false
            try await authentication.requestPasswordReset(email: email)
            passwordResetEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func confirmEmail(token: String) async -> Bool {
        await perform {
            emailConfirmationComplete = false
            _ = try await authentication.confirmEmail(token: token)
            registrationEmail = nil
            emailConfirmationComplete = true
        }
    }

    func confirmPasswordReset(uid: String, token: String, newPassword: String) async -> Bool {
        await perform {
            passwordResetComplete = false
            try await authentication.confirmPasswordReset(
                uid: uid,
                token: token,
                newPassword: newPassword
            )
            if await session.state() == .authenticated {
                await session.markExpired()
                state = .expired
                profile = nil
                await clearLocalHistory()
            }
            passwordResetComplete = true
            passwordResetEmail = nil
        }
    }

    func loadProfile() async {
        guard state == .authenticated, !isBusy else { return }
        let requestSession = sessionID
        isBusy = true
        errorMessage = nil
        defer { if sessionID == requestSession { isBusy = false } }
        do {
            let loaded = try await repository.profile()
            let current = await session.state()
            guard requestSession == sessionID else { return }
            guard current == .authenticated else {
                state = current
                return
            }
            apply(profile: loaded)
        } catch {
            let current = await session.state()
            guard requestSession == sessionID else { return }
            state = current
            errorMessage = error.localizedDescription
        }
    }

    func updateProfile(_ update: ProfileUpdate) async -> Bool {
        await perform {
            let requestSession = sessionID
            let updated = try await repository.updateProfile(update)
            guard requestSession == sessionID else { throw CancellationError() }
            profile = updated
            state = .authenticated
            if update.privacySettings?["reading_history_enabled"] == false {
                await clearLocalHistory()
            }
        }
    }

    func signOut() async {
        state = .anonymous
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await session.signOut()
        } catch {
            errorMessage = error.localizedDescription
        }
        await clearLocalHistory()
    }

    /// Throws the endpoint's own refusal for the security screen to map.
    func changePassword(currentPassword: String, newPassword: String) async throws {
        try await session.changePassword(currentPassword: currentPassword, newPassword: newPassword)
        state = .authenticated
    }

    func reauthenticationChallenge(provider: SocialProvider) async throws -> SocialChallenge {
        try await session.reauthenticationChallenge(provider: provider)
    }

    /// Deletes the account, then leaves nothing of it on the device: the
    /// session, the reading positions and the recently viewed shelf.
    func deleteAccount(proof: AccountDeletionProof) async throws {
        try await session.deleteAccount(proof: proof)
        profile = nil
        state = .anonymous
        errorMessage = nil
        await clearLocalHistory()
    }

    /// Re-reads the session after a call reported it expired, so the profile
    /// screen falls back to its signed-out state.
    func syncSessionState() async {
        let requestSession = sessionID
        let current = await session.state()
        guard requestSession == sessionID else { return }
        state = current
        if state != .authenticated { profile = nil }
    }

    /// Everything on this device that records what the reader opened. The two
    /// stores must always be dropped together: leaving one behind either
    /// hands one reader's history to the next account or keeps a shelf
    /// populated after the reader asked for no history at all.
    private func clearLocalHistory() async {
        await localPositions.clearAll()
        await recentlyViewed.clear()
    }

    private func apply(profile loaded: UserProfile) {
        if let previous = profile, previous.id != loaded.id {
            sessionID = UUID()
            isBusy = false
        }
        profile = loaded
        UserDefaults.standard.set(loaded.uiLanguage, forKey: Self.interfaceLanguageKey)
    }

    private func perform(_ operation: () async throws -> Void) async -> Bool {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await operation()
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = error.localizedDescription
            state = await session.state()
            return false
        }
    }
}
