import Foundation
import os

/// Deployment environment, selected at build time via the `TD_ENVIRONMENT` build setting
/// (Debug → dev, Staging → staging, Release → production) and read from Info.plist.
///
/// Non-production builds can switch servers at runtime (login screen › Server), and the
/// choice is remembered across launches. Debug builds also accept the launch environment
/// variable `TD_ENVIRONMENT=local|dev|staging|production` (Xcode: Scheme › Run › Arguments),
/// which is remembered the same way.
///
/// The remembered choice belongs to the build configuration it was made in. Every scheme installs
/// the same app (same bundle ID, same UserDefaults), so a choice made in a Debug build must not
/// follow the app into a Staging build, or that build would load the wrong server.
///
/// "Local" means the dev servers on the Mac (`mise run dev`: app on 3001, API on 8788). In the
/// simulator that is `localhost`. On a real iPhone/iPad `localhost` is the device itself, so set
/// the launch environment variable `TD_LOCAL_HOST` to the Mac's address (for example
/// `192.168.1.20` or `Henrys-MacBook-Pro.local`); it is remembered too.
enum AppEnvironment: String, Sendable, CaseIterable, Identifiable {
    case local
    case dev
    case staging
    case production

    var id: String { rawValue }

    /// Before the choice was stored per build configuration. Removed on launch.
    private static let legacyOverrideKey = "TDEnvironmentOverride"
    private static let localHostKey = "TDLocalHost"

    /// Where this build configuration remembers the server picked at runtime.
    private static var overrideKey: String { "TDEnvironmentOverride.\(buildDefault.rawValue)" }

    /// The environment baked into this build (Info.plist `TDEnvironment`).
    static let buildDefault: AppEnvironment = {
        let raw = Bundle.main.object(forInfoDictionaryKey: "TDEnvironment") as? String
        let env = raw.flatMap(AppEnvironment.init(rawValue:)) ?? .production
        return env == .local ? .dev : env
    }()

    /// Release (App Store) builds are locked to production; everything else may switch.
    static let canSwitch: Bool = buildDefault != .production || isDebugBuild

    private static var isDebugBuild: Bool {
        #if DEBUG
            true
        #else
            false
        #endif
    }

    private static let selected = OSAllocatedUnfairLock<AppEnvironment>(initialState: initialSelection())

    private static func initialSelection() -> AppEnvironment {
        // A choice saved by another build configuration (older builds shared one key) no longer applies.
        UserDefaults.standard.removeObject(forKey: legacyOverrideKey)
        guard canSwitch else { return buildDefault }
        #if DEBUG
            if let raw = ProcessInfo.processInfo.environment["TD_ENVIRONMENT"],
               let env = AppEnvironment(rawValue: raw)
            {
                UserDefaults.standard.set(env.rawValue, forKey: overrideKey)
                return env
            }
        #endif
        if let raw = UserDefaults.standard.string(forKey: overrideKey),
           let env = AppEnvironment(rawValue: raw)
        {
            return env
        }
        return buildDefault
    }

    /// The environment every request uses right now.
    static var current: AppEnvironment { selected.withLock { $0 } }

    /// Switch servers (non-production builds only). Call while signed out.
    static func select(_ env: AppEnvironment) {
        guard canSwitch else { return }
        selected.withLock { $0 = env }
        UserDefaults.standard.set(env.rawValue, forKey: overrideKey)
    }

    var displayName: String {
        switch self {
        case .local: "Local (this Mac)"
        case .dev: "Dev"
        case .staging: "Staging"
        case .production: "Production"
        }
    }

    /// Local dev-server ports — keep in sync with `LOCALHOST` in apps/app/src/config/localhost.ts.
    private enum LocalPort {
        static let app = 3001
        static let api = 8788
    }

    /// The Mac running the local dev servers: `localhost` in the simulator, or the address given
    /// in `TD_LOCAL_HOST` for a real device (remembered across launches).
    static let localHost: String = {
        #if DEBUG
            if let raw = ProcessInfo.processInfo.environment["TD_LOCAL_HOST"] {
                if let host = normalizedHost(raw) {
                    UserDefaults.standard.set(host, forKey: localHostKey)
                    return host
                }
                // Set but empty: go back to localhost.
                UserDefaults.standard.removeObject(forKey: localHostKey)
                return "localhost"
            }
        #endif
        return UserDefaults.standard.string(forKey: localHostKey).flatMap(normalizedHost) ?? "localhost"
    }()

    /// Accepts "192.168.1.20", "my-mac.local", or a pasted "http://192.168.1.20:3001/": keeps the host only.
    static func normalizedHost(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard let host = URLComponents(string: text)?.host, !host.isEmpty else { return nil }
        return host
    }

    /// Host serving the React Router web app (screens shown inside the app).
    var appHost: String {
        switch self {
        case .local: Self.localHost
        case .dev: "app-dev.tiedown.us"
        case .staging: "app-staging.tiedown.us"
        case .production: "app.tiedown.us"
        }
    }

    /// Host serving the Hono API (`/api/v1/...`).
    var apiHost: String {
        switch self {
        case .local: Self.localHost
        case .dev: "api-dev.tiedown.us"
        case .staging: "api-staging.tiedown.us"
        case .production: "api.tiedown.us"
        }
    }

    var usesHTTPS: Bool { self != .local }

    var appBaseURL: URL {
        var parts = URLComponents()
        parts.scheme = usesHTTPS ? "https" : "http"
        parts.host = appHost
        if self == .local { parts.port = LocalPort.app }
        return parts.url ?? URL(string: "http://localhost:\(LocalPort.app)")!
    }

    var apiBaseURL: URL {
        var parts = URLComponents()
        parts.scheme = usesHTTPS ? "https" : "http"
        parts.host = apiHost
        if self == .local { parts.port = LocalPort.api }
        return parts.url ?? URL(string: "http://localhost:\(LocalPort.api)")!
    }

    /// "host" or "host:port" for messages, so a local server shows which port was tried.
    static func serverLabel(for url: URL?) -> String? {
        guard let host = url?.host else { return nil }
        if let port = url?.port { return "\(host):\(port)" }
        return host
    }

    /// Name of the session cookie the web app reads (see apps/app/src/lib/session-cookie.server.ts).
    static let sessionCookieName = "tiedown_session"

    /// True for the TieDown app host itself (exact match, never a look-alike suffix).
    func isAppHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == appHost
    }

    /// True for any first-party TieDown host (`tiedown.us` or a real subdomain of it).
    static func isFirstPartyHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "tiedown.us" || host.hasSuffix(".tiedown.us")
    }
}
