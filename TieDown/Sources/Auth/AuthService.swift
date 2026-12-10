import Foundation

/// User returned by `POST /api/v1/auth/login` (see apps/api/src/routes/auth/login.ts `AuthUser`).
struct AuthUser: Codable, Equatable, Sendable {
    let id: String
    let email: String
    let name: String
    let role: String
    let portal: String
    let organizationId: String?
    let organizationName: String?

    enum CodingKeys: String, CodingKey {
        case id, email, name, role, portal
        case organizationId = "organization_id"
        case organizationName = "organization_name"
    }

    var displayName: String { name.isEmpty ? email : name }
}

/// Which part of the web app this user lives in. Mirrors the API's `portal` values.
enum Portal: Sendable {
    case staff
    case customer
    case owner

    init(user: AuthUser) {
        switch user.portal.lowercased() {
        case "customer": self = .customer
        case "owner", "owners": self = .owner
        default: self = .staff
        }
    }
}

struct StoredSession: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
    var user: AuthUser
    /// Server this session was issued by (`AppEnvironment` raw value). Nil for sessions saved before this field existed.
    var environment: String?

    var portal: Portal { Portal(user: user) }
}

private struct LoginRequest: Encodable, Sendable {
    let email: String
    let password: String
    let portal: String
}

private struct RefreshRequest: Encodable, Sendable {
    let refresh_token: String
}

private struct LoginResponse: Decodable, Sendable {
    let token: String
    let refresh_token: String?
    let expires_in: Double?
    let user: AuthUser?
}

/// Owns the signed-in session: native login, Keychain persistence, token refresh, and sign-out.
/// Every other component asks this service for a fresh access token instead of caching one.
@MainActor
final class AuthService: ObservableObject {
    enum State: Equatable {
        case loading
        case signedOut(message: String?)
        case signedIn(StoredSession)
    }

    @Published private(set) var state: State = .loading

    private static let keychainKey = "session.v1"
    private static let lastPortalKey = "auth.lastPortal"
    /// Refresh this long before the access token expires.
    private static let refreshLeeway: TimeInterval = 120
    private let anonymousAPI = APIClient()
    private var refreshTask: Task<StoredSession, Error>?
    private var refreshTimer: Task<Void, Never>?
    /// Bumped on every sign-out so a refresh that finishes afterwards cannot sign the user back in.
    private var sessionGeneration = 0
    /// Runs while the session is still valid, so push can be unregistered with the current token.
    var onSessionEnding: (() async -> Void)?

    var session: StoredSession? {
        if case let .signedIn(session) = state { return session }
        return nil
    }

    /// API client that authenticates with a fresh access token on every call.
    lazy var api: APIClient = APIClient { [weak self] in
        try await self?.validAccessToken()
    }

    // MARK: - Lifecycle

    func restore() async {
        // Keychain survives an uninstall; UserDefaults does not. A missing marker means a fresh
        // install, so drop any session left by the previous copy (SEC-08).
        KeychainStore.wipeIfFreshInstall(key: Self.keychainKey)
        let generation = sessionGeneration
        guard let data = KeychainStore.data(for: Self.keychainKey),
              let saved = try? JSONDecoder().decode(StoredSession.self, from: data)
        else {
            state = .signedOut(message: nil)
            return
        }
        // A saved session only works on the server that issued it. If the build now points at a
        // different server (login screen › Server, or TD_ENVIRONMENT), ask for a fresh sign-in
        // instead of loading that server's pages with another server's token.
        let issuedBy = saved.environment.flatMap(AppEnvironment.init(rawValue:)) ?? AppEnvironment.buildDefault
        if issuedBy != AppEnvironment.current {
            await invalidateSession(message: "This app now points at the \(AppEnvironment.current.displayName) server. Please sign in again.")
            return
        }
        if saved.expiresAt.timeIntervalSinceNow > Self.refreshLeeway {
            await apply(saved, generation: generation)
            return
        }
        guard saved.refreshToken != nil else {
            await invalidateSession(message: nil)
            return
        }
        do {
            state = .signedIn(saved)
            _ = try await refresh()
        } catch APIError.offline, APIError.unreachable, APIError.transport {
            // Keep the saved session; screens will show the offline state and retry later.
            await apply(saved, generation: generation)
        } catch let APIError.server(status, _) where status >= 500 || status == 429 {
            // A server-side failure is not an expired session (AUTH-10).
            await apply(saved, generation: generation)
        } catch {
            await invalidateSession(message: "Your session has expired. Please sign in again.")
        }
    }

    // MARK: - Sign in / out

    /// Mirrors the web login (apps/app/src/routes/login.tsx): try tenant, then customer, then owner portal.
    func signIn(email: String, password: String) async throws {
        // Emails are case-insensitive: the API matches them lowercased (AUTH-02).
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let generation = sessionGeneration
        var lastError: Error = APIError.server(status: 401, message: "Invalid email or password")
        var portals = ["tenant", "customer", "owner"]
        if let last = UserDefaults.standard.string(forKey: Self.lastPortalKey),
           let index = portals.firstIndex(of: last)
        {
            portals.remove(at: index)
            portals.insert(last, at: 0)
        }
        for portal in portals {
            do {
                let response: LoginResponse = try await anonymousAPI.post(
                    "/api/v1/auth/login",
                    body: LoginRequest(email: normalized, password: password, portal: portal)
                )
                guard let user = response.user else { throw APIError.decoding("missing user") }
                let session = StoredSession(
                    accessToken: response.token,
                    refreshToken: response.refresh_token,
                    expiresAt: Date().addingTimeInterval(response.expires_in ?? 3600),
                    user: user,
                    environment: AppEnvironment.current.rawValue
                )
                UserDefaults.standard.set(portal, forKey: Self.lastPortalKey)
                await apply(session, generation: generation)
                return
            } catch APIError.offline {
                throw APIError.offline
            } catch let APIError.unreachable(host) {
                // No point trying the other portals: the server itself can't be reached.
                throw APIError.unreachable(host: host)
            } catch let APIError.server(status, _) where status == 429 {
                // Each sign-in may try three portals, so stop at the first rate-limit response.
                throw APIError.server(
                    status: 429,
                    message: "Too many sign-in attempts. Please wait a minute, then try again."
                )
            } catch let APIError.server(status, message) where status >= 500 {
                throw APIError.server(status: status, message: message)
            } catch {
                lastError = error
            }
        }
        if case APIError.unauthorized = lastError {
            throw APIError.server(status: 401, message: "Invalid email or password")
        }
        throw lastError
    }

    func signOut(message: String? = nil) async {
        // From here on, a refresh that is still in flight must not bring the session back.
        let ending = session
        sessionGeneration += 1
        if let ending {
            // Push unregisters with the access token while it still works.
            await onSessionEnding?()
            // Best effort: revoke server-side so a copied token stops working. The API only
            // revokes the refresh token it is handed in the request body.
            let token = ending.accessToken
            let revoke = APIClient { token }
            if let refreshToken = ending.refreshToken {
                _ = try? await revoke.post(
                    "/api/v1/auth/logout",
                    body: RefreshRequest(refresh_token: refreshToken),
                    as: EmptyResponse.self
                )
            } else {
                _ = try? await revoke.post("/api/v1/auth/logout", as: EmptyResponse.self)
            }
        }
        await clear(message: message)
    }

    /// Called when the web app reports an expired session (e.g. it navigated to /login).
    /// Returns true when the session was refreshed and the page can be retried.
    @discardableResult
    func handleWebSessionExpired() async -> Bool {
        guard session != nil else { return false }
        do {
            _ = try await refresh()
            return true
        } catch APIError.unauthorized {
            // The server rejected the token (refresh() has already signed out), or there is no
            // refresh token to try: either way the session is over.
            if session != nil {
                await clear(message: "Your session has expired. Please sign in again.")
            }
            return false
        } catch {
            // Offline, 5xx or a transport error is not an expired session: stay signed in.
            return false
        }
    }

    // MARK: - Tokens

    /// Returns an access token valid for at least `refreshLeeway` seconds, refreshing if needed.
    func validAccessToken() async throws -> String {
        guard let current = session else { throw APIError.unauthorized }
        if current.expiresAt.timeIntervalSinceNow > Self.refreshLeeway {
            return current.accessToken
        }
        return try await refresh().accessToken
    }

    /// Single-flight refresh: concurrent callers share one network request.
    @discardableResult
    func refresh() async throws -> StoredSession {
        if let refreshTask { return try await refreshTask.value }
        guard let current = session, let refreshToken = current.refreshToken else {
            throw APIError.unauthorized
        }
        let generation = sessionGeneration
        let api = anonymousAPI
        let task = Task<StoredSession, Error> {
            let response: LoginResponse = try await api.post(
                "/api/v1/auth/refresh",
                body: RefreshRequest(refresh_token: refreshToken)
            )
            return StoredSession(
                accessToken: response.token,
                refreshToken: response.refresh_token ?? refreshToken,
                expiresAt: Date().addingTimeInterval(response.expires_in ?? 3600),
                user: response.user ?? current.user,
                environment: current.environment
            )
        }
        refreshTask = task
        defer { if refreshTask == task { refreshTask = nil } }

        let updated: StoredSession
        do {
            updated = try await task.value
        } catch APIError.unauthorized {
            if generation == sessionGeneration {
                await clear(message: "Your session has expired. Please sign in again.")
            }
            throw APIError.unauthorized
        } catch let APIError.server(status, _) where status == 401 || status == 403 {
            if generation == sessionGeneration {
                await clear(message: "Your session has expired. Please sign in again.")
            }
            throw APIError.unauthorized
        }
        // Signed out while the request was in flight: don't sign the user back in.
        guard generation == sessionGeneration else { throw APIError.unauthorized }
        await apply(updated, generation: generation)
        return updated
    }

    // MARK: - Private

    /// Saves and publishes a session, unless the user signed out since `generation` was read.
    private func apply(_ session: StoredSession, generation: Int) async {
        guard generation == sessionGeneration else { return }
        if let data = try? JSONEncoder().encode(session) {
            KeychainStore.set(data, for: Self.keychainKey)
        }
        // Cookie first, so web screens that load on the state change already carry it.
        await WebSession.shared.installSessionCookie(token: session.accessToken)
        guard generation == sessionGeneration else {
            // Signed out while the cookie was being written: make sure nothing is left behind.
            KeychainStore.delete(Self.keychainKey)
            await WebSession.shared.clearWebsiteData()
            return
        }
        state = .signedIn(session)
        scheduleRefresh(for: session)
    }

    /// Drops a saved session that can no longer be used (wrong server, no refresh token, expired).
    private func invalidateSession(message: String?) async {
        await clear(message: message)
    }

    private func clear(message: String?) async {
        sessionGeneration += 1
        refreshTimer?.cancel()
        refreshTimer = nil
        refreshTask?.cancel()
        refreshTask = nil
        KeychainStore.delete(Self.keychainKey)
        await WebSession.shared.clearWebsiteData()
        state = .signedOut(message: message)
    }

    private func scheduleRefresh(for session: StoredSession) {
        refreshTimer?.cancel()
        guard session.refreshToken != nil else { return }
        let delay = max(session.expiresAt.timeIntervalSinceNow - Self.refreshLeeway - 60, 30)
        refreshTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            _ = try? await self?.refresh()
        }
    }
}
