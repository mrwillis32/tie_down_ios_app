import Combine
import Foundation
import SwiftUI

/// The part of `GET /api/v1/auth/me` the app uses.
private struct MePermissions: Decodable, Sendable {
    let permissions: [String]
}

/// Composition root: owns the long-lived services and the per-tab web screens.
@MainActor
final class AppModel: ObservableObject {
    let auth = AuthService()
    let terminal = TerminalManager()
    let printers = PrinterManager()
    let lock = BiometricLock()
    let network = NetworkMonitor()
    let push = PushManager.shared

    @Published var selectedTabId: String = "home"
    @Published private(set) var tabs: [AppTab] = []
    @Published private(set) var moreItems: [AppTab] = []
    @Published var showFaceIDOffer = false
    /// A native settings screen a web page asked to open (card readers / printers).
    @Published var nativeSettings: NativeSettingsScreen?

    private var screens: [String: WebScreenModel] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var lastPortal: Portal?
    private var pendingPath: String?

    init() {
        let api = auth.api
        terminal.configure(api: api)
        push.api = api
        push.onOpenPath = { [weak self] path in self?.open(path: path) }
        auth.onSessionEnding = { [weak self] in await self?.push.unregister() }

        auth.$state
            .removeDuplicates()
            .sink { [weak self] state in self?.authStateChanged(state) }
            .store(in: &cancellables)

        // Reload a failed screen automatically when connectivity returns.
        network.$isOnline
            .removeDuplicates()
            .filter { $0 }
            .sink { [weak self] _ in self?.retryFailedScreens() }
            .store(in: &cancellables)

        // Forward nested service changes so SwiftUI views observing AppModel refresh.
        NotificationCenter.default.publisher(for: .tdOpenNativeSettings)
            .compactMap { $0.object as? NativeSettingsScreen }
            .receive(on: RunLoop.main)
            .sink { [weak self] screen in self?.nativeSettings = screen }
            .store(in: &cancellables)

        for publisher in [auth.objectWillChange, lock.objectWillChange, network.objectWillChange, terminal.objectWillChange] {
            publisher.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        }
    }

    func start() async {
        lock.lockOnLaunchIfEnabled()
        await auth.restore()
    }

    // MARK: - Screens

    func screen(for tab: AppTab) -> WebScreenModel {
        if let existing = screens[tab.id] { return existing }
        let model = WebScreenModel(rootPath: tab.path, auth: auth, terminal: terminal, printers: printers)
        screens[tab.id] = model
        return model
    }

    /// Opens a web path (deep link / notification): picks the tab whose root matches, else Home.
    func open(path: String) {
        guard Self.isSafeAppPath(path) else { return }
        guard auth.session != nil else {
            pendingPath = path
            return
        }
        // Match on the path alone so "/reservations?view=calendar" still picks the Reservations tab.
        let route = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let match = tabs
            .filter { $0.path != "/" && (route == $0.path || route.hasPrefix($0.path + "/")) }
            .max { $0.path.count < $1.path.count }
            ?? tabs.first
        guard let tab = match else { return }
        selectedTabId = tab.id
        screen(for: tab).load(path: path)
    }

    /// Deep links and notifications may only open pages inside the web app: one leading slash
    /// (so "//host" and "/\\host" can't point at another site), and never the sign-in or
    /// sign-out routes (a link must not be able to sign the user out).
    nonisolated static func isSafeAppPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.hasPrefix("/\\") else { return false }
        guard !path.contains(where: \.isNewline) else { return false }
        // Compare the route the way the web view resolves it: no query or fragment,
        // percent-decoded, "." and ".." segments collapsed, case-insensitive.
        var route = path
        if let cut = route.firstIndex(where: { $0 == "?" || $0 == "#" }) { route = String(route[..<cut]) }
        route = (route.removingPercentEncoding ?? route).lowercased().replacingOccurrences(of: "\\", with: "/")
        var segments: [Substring] = []
        for segment in route.split(separator: "/", omittingEmptySubsequences: true) {
            switch segment {
            case ".": continue
            case "..": if !segments.isEmpty { segments.removeLast() }
            default: segments.append(segment)
            }
        }
        let resolved = "/" + segments.joined(separator: "/")
        return resolved != "/logout" && resolved != "/login"
    }

    /// Handles `tiedown://open?path=/pos/orders/123` and `https://app.tiedown.us/...` links.
    func handle(url: URL) {
        if url.scheme == "tiedown" {
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "path" }?.value
            if let path, path.hasPrefix("/") { open(path: path) }
        } else if AppEnvironment.current.isAppHost(url.host) {
            var path = url.path.isEmpty ? "/" : url.path
            if let query = url.query { path += "?\(query)" }
            open(path: path)
        }
    }

    private func retryFailedScreens() {
        for screen in screens.values where screen.loadError != nil {
            screen.reload()
        }
    }

    // MARK: - Session changes

    private func authStateChanged(_ state: AuthService.State) {
        switch state {
        case .loading:
            break
        case let .signedIn(session):
            let portal = session.portal
            // Customers see the business's own name on the Tap to Pay sheet.
            terminal.merchantDisplayName = session.user.organizationName.flatMap { $0.isEmpty ? nil : $0 } ?? "TieDown"
            if portal != lastPortal {
                screens.removeAll()
                tabs = AppTab.primary(for: portal)
                moreItems = AppTab.more(for: portal)
                selectedTabId = tabs.first?.id ?? "home"
                lastPortal = portal
                onFirstSignIn()
                Task { await loadPermissions(for: portal) }
            }
            if let pendingPath {
                self.pendingPath = nil
                open(path: pendingPath)
            }
        case .signedOut:
            screens.removeAll()
            tabs = []
            moreItems = []
            lastPortal = nil
            lock.reset()
            Task { await terminal.resetForSignOut() }
        }
    }

    /// Hides "More" entries whose page would only say "Access Denied" for this user.
    /// On failure the full list stays: each page still checks the permission itself.
    private func loadPermissions(for portal: Portal) async {
        let userId = auth.session?.user.id
        guard let me: MePermissions = try? await auth.api.get("/api/v1/auth/me") else { return }
        // Someone else may have signed in, or the portal changed, while the request was in flight.
        guard lastPortal == portal, userId != nil, auth.session?.user.id == userId else { return }
        moreItems = AppTab.visible(AppTab.more(for: portal), permissions: Set(me.permissions))
    }

    private func onFirstSignIn() {
        Task {
            await push.requestAndRegister()
            // Staff devices: bring back the Bluetooth card reader used last time.
            if auth.session?.portal == .staff, terminal.preferredKind == .bluetooth {
                await terminal.reconnectSavedReader()
            }
            if lock.isAvailable, !lock.isEnabled,
               !UserDefaults.standard.bool(forKey: "faceIDOfferShown")
            {
                UserDefaults.standard.set(true, forKey: "faceIDOfferShown")
                showFaceIDOffer = true
            }
        }
    }

    func signOut() async {
        // Push is unregistered by `auth.onSessionEnding`, while the token still works.
        await auth.signOut()
    }
}
