import AppKit
import PersonaStackCore
import Testing
import WebKit
@testable import PersonaStack

@MainActor
struct MainWindowLifecycleTests {
    @Test func personaAndControlSettingsHaveDistinctReadableSidebarLabels() {
        let pages: [DesktopSettingsSection] = [.desktopControl, .localPersonas, .externalAgents]
        #expect(pages.map(\.rawValue) == ["Desktop Control", "Run Agent Personas on This Mac", "Hermes and OpenClaw"])
        for page in pages {
            let label = NSTextField(labelWithString: page.rawValue)
            label.font = .systemFont(ofSize: NSFont.systemFontSize)
            // Reserve space for the sidebar icon and list insets.
            #expect(label.fittingSize.width + 68 <= DesktopSettingsNavigation.sidebarWidth)
        }
    }

    @Test func settingsReusesItsOwnWindowAndLeavesMainPageAlone() {
        let fixture = WindowFixture()
        defer { fixture.dispose() }
        fixture.attach()
        let navigation = DesktopSettingsNavigation()
        let settings = WindowFixture.makeWindow()
        defer { settings.close() }
        var opened = 0
        navigation.reveal(nil) {
            opened += 1
            navigation.window = settings
            settings.orderFront(nil)
        }
        #expect(navigation.selection == .general)
        for section in DesktopSettingsSection.allCases {
            navigation.reveal(section) { opened += 1 }
            #expect(navigation.selection == section)
        }
        navigation.reveal(nil) { opened += 1 }
        #expect(navigation.selection == .updates)
        #expect(opened == 1)
        #expect(fixture.host.mainWindow === fixture.window)
        #expect(fixture.requests.isEmpty)
        settings.close()
        navigation.reveal(.servers) { opened += 1 }
        #expect(opened == 2)
        #expect(navigation.selection == .servers)
    }

    @Test(arguments: [false, true])
    func settingsActivationLeavesMainMinimizedUntilOrdinaryReopen(duringUnhide: Bool) {
        let app = NSApplication.shared
        let navigation = DesktopSettingsNavigation()
        var reopens = 0
        let delegate = PersonaStackTerminationDelegate(shutdown: { true }, terminate: { _ in }, timeout: .seconds(1),
            settingsNavigation: navigation, hasMiniaturizedMainWindow: { true },
            registrationService: isolatedLoginRegistrationService())
        delegate.installMainWindowReopener { reopens += 1 }
        let activation = Notification(name: NSApplication.didBecomeActiveNotification, object: app)
        var opened = false
        navigation.reveal(.servers, appIsActive: false, prepare: {
            if duringUnhide { delegate.applicationDidBecomeActive(activation) }
        }) { opened = true }
        if !duringUnhide { delegate.applicationDidBecomeActive(activation) }
        #expect(opened && navigation.selection == .servers)
        #expect(reopens == 0)
        delegate.applicationDidBecomeActive(activation)
        #expect(reopens == 1)
        navigation.reveal(.general, appIsActive: true) {}
        delegate.applicationDidBecomeActive(activation)
        #expect(reopens == 2)
        #expect(!delegate.applicationShouldHandleReopen(app, hasVisibleWindows: true))
        #expect(reopens == 3)
    }

    @Test func settingsRoutesUseSelectedOriginAndClearOldQueryAndFragment() {
        let fixture = WindowFixture()
        defer { fixture.dispose() }
        fixture.attach()
        for path in ["/user/desktop/skills", "/user/desktop/harnesses", "/user/kubernetes/clusters", "/user/personas"] {
            let query: [String: String]
            switch path {
            case "/user/desktop/skills": query = ["direction": "download"]
            case "/user/desktop/harnesses": query = ["harness": "codex", "mode": "remove"]
            default: query = [:]
            }
            fixture.host.openDesktopFlow(path: path, query: query)
        }
        fixture.host.openDesktopFlow(path: "/user/kubernetes/clusters", query: ["setup": "this-mac"])
        fixture.host.openDesktopFlow(path: "/user/desktop-control", query: [:])
        #expect(fixture.requests.map(\.absoluteString) == [
            "https://example.invalid:8443/user/desktop/skills?direction=download",
            "https://example.invalid:8443/user/desktop/harnesses?harness=codex&mode=remove",
            "https://example.invalid:8443/user/kubernetes/clusters",
            "https://example.invalid:8443/user/personas",
            "https://example.invalid:8443/user/kubernetes/clusters?setup=this-mac",
            "https://example.invalid:8443/user/desktop-control"
        ])
        fixture.host.openDesktopFlow(path: "/user/desktop-control", query: ["setup": "this-mac"])
        fixture.host.openDesktopFlow(path: "/user/kubernetes/clusters", query: ["setup": "other"])
        fixture.host.openDesktopFlow(path: "/user/kubernetes/clusters", query: ["setup": "this-mac", "id": "other"])
        fixture.host.openDesktopFlow(path: "/user/kubernetes/clusters", query: ["id": "other"])
        fixture.host.openDesktopFlow(path: "/user/personas", query: ["action": "other"])
        fixture.host.openDesktopFlow(path: "/admin", query: [:])
        #expect(fixture.requests.count == 6)
    }

    @Test func nativeWindowMenuReopenReattachesRetainedContentAndReturnsToPersonas() {
        let fixture = WindowFixture()
        defer { fixture.dispose() }
        fixture.attach()
        fixture.window.makeKeyAndOrderFront(nil)
        fixture.host.openDesktopFlow(path: "/user/desktop/harnesses", query: [:])
        fixture.window.close()
        #expect(fixture.host.webView.superview !== fixture.container)
        // SwiftUI's Window menu may order the retained scene forward without
        // calling the app's custom reopener or recreating its NSView.
        fixture.window.makeKeyAndOrderFront(nil)
        // Swift Testing does not run NSApplication's event loop, so it orders
        // the real window but cannot make it key. Drive its native notification.
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: fixture.window)
        #expect(fixture.host.mainWindow === fixture.window)
        #expect(fixture.host.webView.superview === fixture.container)
        #expect(fixture.host.webView.window === fixture.window)
        #expect(fixture.requests.map(\.path) == ["/user/desktop/harnesses", "/user/personas"])
    }

    @Test func externalAndRejectedLinksPreserveCurrentAgentSetupScope() async throws {
        let url = URL(string: "https://my.personastack.ai/user/personas")!
        let view = WKWebView()
        let manager = AgentBridgeSetupManager.shared
        manager.register(view, appURL: url)
        defer { manager.unregister(view) }
        var external: [URL] = []
        let coordinator = PersonaStackWebView.Coordinator(appURL: url, notificationCoordinator: nil,
            cancelPermissionVerification: {}, openExternalURL: { external.append($0) })
        coordinator.webView = view
        let state = try await manager.apply(AgentBridgePageCommand.parse(["version": "2", "action": "state", "scope": ""]), view: view)
        let scope = try #require(state["scope"] as? String)
        let current = try AgentBridgePageCommand.parse(["version": "2", "action": "state", "scope": scope])
        for raw in ["https://example.invalid/help", "file:///tmp/example"] {
            let destination = try #require(URL(string: raw))
            #expect(coordinator.navigationPolicy(for: URLRequest(url: destination), in: view, mainFrame: true, userActivated: true) == .cancel)
            _ = try await manager.apply(current, view: view)
        }
        let download = URL(string: "https://my.personastack.ai/user/stacks/assets/download?workspace_id=ws&stack_id=s&asset_id=a")!
        #expect(coordinator.navigationPolicy(for: URLRequest(url: download), in: view, mainFrame: true, userActivated: true, downloadRequested: true) == .download)
        _ = try await manager.apply(current, view: view)
        #expect(external.map(\.host) == ["example.invalid"])
        #expect(coordinator.navigationPolicy(for: URLRequest(url: url), in: view, mainFrame: true) == .allow)
        await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await manager.apply(current, view: view) }
    }

    @Test func closedWindowWithRetainedSwiftUIContainerReattachesBeforePresentation() {
        let fixture = WindowFixture()
        defer { fixture.dispose() }
        fixture.attach()
        fixture.window.makeKeyAndOrderFront(nil)
        fixture.host.openDesktopFlow(path: "/user/desktop/harnesses", query: [:])
        fixture.window.close()
        #expect(fixture.host.webView.superview !== fixture.container)
        fixture.host.show { Issue.record("Retained scene should not need a new window") }
        #expect(fixture.host.mainWindow === fixture.window)
        #expect(fixture.host.webView.superview === fixture.container)
        #expect(fixture.host.webView.window === fixture.window)
        #expect(fixture.window.isVisible)
        #expect(fixture.requests.map(\.path) == ["/user/desktop/harnesses", "/user/personas"])
    }

    @Test func externalRedirectSharesCookiesAndReturnsOnlyToSelectedOrigin() throws {
        let app = URL(string: "https://my.personastack.ai/user/personas")!
        let main = WKWebView()
        var requests: [(WKWebView, URLRequest)] = []
        let coordinator = PersonaStackWebView.Coordinator(appURL: app, notificationCoordinator: nil,
            loadRequest: { requests.append(($0, $1)); return nil },
            cancelPermissionVerification: {}, openExternalURL: { _ in Issue.record("Lost browser binding") })
        coordinator.webView = main
        defer { coordinator.retire() }

        let google = URLRequest(url: URL(string: "https://accounts.google.com/o/oauth2/v2/auth?state=test")!)
        #expect(coordinator.navigationPolicy(for: google, in: main, mainFrame: false) == .allow)
        let publicPage = URLRequest(url: URL(string: "https://personastack.ai/docs/")!)
        #expect(coordinator.navigationPolicy(for: publicPage, in: main, mainFrame: true) == .allow)
        #expect(requests.isEmpty)
        #expect(coordinator.navigationPolicy(for: google, in: main, mainFrame: true) == .cancel)
        let (popup, request) = try #require(requests.first)
        #expect(popup !== main)
        #expect(request == google)
        #expect(popup.configuration.websiteDataStore === main.configuration.websiteDataStore)
        #expect(popup.configuration.userContentController !== main.configuration.userContentController)
        for host in ["consent.google.com", "my.personastack.ai.invalid", "my.personastack.ai:8443"] {
            let hop = URLRequest(url: URL(string: "https://\(host)/continue")!)
            #expect(coordinator.navigationPolicy(for: hop, in: popup, mainFrame: true, userActivated: true) == .allow)
        }
        let callback = URLRequest(url: URL(string: "https://my.personastack.ai/callbacks/integrations/personal-google-account/oauth/callback?code=test&state=test#review")!)
        #expect(coordinator.navigationPolicy(for: callback, in: popup, mainFrame: false) == .allow)
        #expect(requests.count == 1)
        #expect(coordinator.navigationPolicy(for: callback, in: popup, mainFrame: true) == .cancel)
        #expect(requests.count == 2)
        #expect(requests.last?.0 === main)
        #expect(requests.last?.1.url == callback.url)
        #expect(coordinator.popupWindows.isEmpty)
    }

    @Test func closingProviderWindowLeavesMainPageAndExplicitPopupsAlone() throws {
        let app = URL(string: "https://desktop.example/user/integrations")!
        let main = WKWebView()
        var loads: [WKWebView] = []
        let coordinator = PersonaStackWebView.Coordinator(appURL: app, notificationCoordinator: nil,
            loadRequest: { view, _ in loads.append(view); return nil },
            cancelPermissionVerification: {}, openExternalURL: { _ in Issue.record("Unexpected browser launch") })
        coordinator.webView = main
        defer { coordinator.retire() }
        let provider = URLRequest(url: URL(string: "https://app.asana.com/-/oauth_authorize")!)
        #expect(coordinator.navigationPolicy(for: provider, in: main, mainFrame: true) == .cancel)
        let child = try #require(loads.first)
        #expect(child !== main)
        child.window?.close()
        #expect(coordinator.popupWindows.isEmpty)
        #expect(child.navigationDelegate == nil)
        let explicit = try #require(coordinator.makeOAuthPopup(configuration: WKWebViewConfiguration(), present: false))
        #expect(coordinator.navigationPolicy(for: URLRequest(url: app), in: explicit, mainFrame: true) == .allow)
        #expect(loads.count == 1)
    }

    @Test func oauthWindowsRetireOnNativeAndScriptCloseWithoutAffectingMainView() throws {
        let fixture = WindowFixture()
        defer { fixture.dispose() }
        let coordinator = fixture.host.coordinator
        for scriptClose in [false, true] {
            let popup = try #require(coordinator.makeOAuthPopup(configuration: WKWebViewConfiguration(), present: false))
            let window = try #require(popup.window)
            #expect(coordinator.popupWindows.count == 1)
            if scriptClose { coordinator.webViewDidClose(popup) }
            else { window.close() }
            #expect(coordinator.popupWindows.isEmpty)
            #expect(popup.navigationDelegate == nil && popup.uiDelegate == nil)
            #expect(fixture.host.webView.navigationDelegate === coordinator)
        }
        let popup = try #require(coordinator.makeOAuthPopup(configuration: WKWebViewConfiguration(), present: false))
        coordinator.retire()
        #expect(coordinator.popupWindows.isEmpty)
        #expect(popup.navigationDelegate == nil)
        #expect(coordinator.makeOAuthPopup(configuration: WKWebViewConfiguration(), present: false) == nil)
    }

    @Test func lateWindowAttachmentInstallsVisibleControlsAndRepairsDetachedAccessory() throws {
        let fixture = WindowFixture()
        defer { fixture.dispose() }
        #expect(fixture.host.mainWindow == nil)
        fixture.attach()
        #expect(fixture.host.mainWindow === fixture.window)
        let navigation = try #require(fixture.window.titlebarAccessoryViewControllers.first as? MainWindowNavigation)
        #expect(navigation.backButton.window === fixture.window)
        #expect(navigation.forwardButton.window === fixture.window)
        #expect(!navigation.backButton.isHidden && !navigation.forwardButton.isHidden)
        navigation.view.removeFromSuperview()
        #expect(navigation.view.window == nil)
        fixture.host.attach(to: fixture.container)
        let replacement = try #require(fixture.window.titlebarAccessoryViewControllers.first as? MainWindowNavigation)
        #expect(replacement.backButton.window === fixture.window)
        #expect(replacement.forwardButton.window === fixture.window)
        #expect(fixture.window.titlebarAccessoryViewControllers.count == 1)
    }

    @Test func closeReopensPersonasOnceAtConfiguredOriginAndPreservesReceiver() {
        let fixture = WindowFixture()
        defer { fixture.dispose() }
        fixture.attach()
        fixture.host.openDesktopFlow(path: "/user/desktop/harnesses", query: ["mode": "configure"])
        fixture.window.close()
        #expect(fixture.host.mainWindow == nil)
        #expect(fixture.host.webView.window !== fixture.window)
        #expect(fixture.host.webView.window != nil)
        #expect(fixture.host.webView.navigationDelegate === fixture.host.coordinator)
        // A stale SwiftUI update must not reattach to the already closed window.
        fixture.host.attach(to: fixture.container)
        #expect(fixture.host.mainWindow == nil)
        fixture.host.prepareToShow()
        fixture.host.prepareToShow()
        #expect(fixture.requests.map(\.path) == ["/user/desktop/harnesses", "/user/personas"])
        #expect(fixture.requests.last?.absoluteString == "https://example.invalid:8443/user/personas")
    }

    @Test func explicitDestinationsAfterCloseWinOverDefaultReopen() {
        for useMenu in [false, true] {
            let fixture = WindowFixture()
            defer { fixture.dispose() }
            fixture.attach()
            fixture.window.close()
            if useMenu {
                fixture.host.openDesktopFlow(path: "/user/desktop/harnesses", query: ["mode": "configure"])
            } else {
                fixture.host.navigate(to: URL(string: "https://example.invalid:8443/user/personas/p-1")!)
            }
            fixture.host.prepareToShow()
            #expect(fixture.requests.count == 1)
            #expect(fixture.requests.first?.path == (useMenu ? "/user/desktop/harnesses" : "/user/personas/p-1"))
        }
    }

    @Test func chatAvatarOpensItsPersonaAfterRestoringMainWindow() throws {
        for closeMainWindow in [false, true] {
            let fixture = WindowFixture()
            defer { fixture.dispose() }
            fixture.attach()
            fixture.window.makeKeyAndOrderFront(nil)
            fixture.host.openDesktopFlow(path: "/user/desktop/skills", query: [:])
            if closeMainWindow { fixture.window.close() }
            else { fixture.window.orderOut(nil) }
            let delegate = PersonaStackTerminationDelegate(shutdown: { true }, terminate: { _ in }, timeout: .seconds(1),
                navigateMainWindow: {
                    #expect(fixture.host.mainWindow === fixture.window)
                    #expect(fixture.window.isVisible)
                    fixture.host.navigate(to: $0)
                }, registrationService: isolatedLoginRegistrationService())
            delegate.installMainWindowReopener {
                fixture.host.show { Issue.record("The main window should be retained") }
            }
            let preferences = PopoutTestPreferences()
            let manager = ChatWindowManager(loadPages: false, defaults: preferences.defaults, presentWindows: false)
            manager.navigateMainWindow = { delegate.openMainPage($0) }
            defer { manager.invalidateSession() }
            for persona in ["p-1", "p-2", "p-1"] {
                manager.apply(.open(persona, "account-a"), base: fixture.host.coordinator.appURL)
                let chat = try #require(manager.chat(for: persona))
                chat.apply(.settings)
                #expect(fixture.requests.last?.absoluteString == "https://example.invalid:8443/user/personas/\(persona)")
                #expect(fixture.host.webView.window === fixture.window)
                #expect(manager.chat(for: persona) === chat)
                #expect(!chat.webView.collapsed)
            }
        }
    }

    @Test func ordinaryFocusHideAndOtherWindowCloseDoNotResetPage() {
        let fixture = WindowFixture()
        defer { fixture.dispose() }
        fixture.attach()
        fixture.window.title = "A hosted title must not change window identity"
        fixture.host.openDesktopFlow(path: "/user/desktop/skills", query: [:])
        fixture.window.orderOut(nil)
        let other = WindowFixture.makeWindow()
        other.title = "PersonaStack"
        other.close()
        fixture.host.prepareToShow()
        #expect(fixture.requests.count == 1)
        #expect(fixture.host.mainWindow === fixture.window)
    }

    @Test func recreatedWindowResetsWithoutMenuReopenerAndRetiredHostCannotReattach() throws {
        let fixture = WindowFixture()
        defer { fixture.dispose() }
        fixture.attach()
        fixture.window.close()
        let replacementWindow = WindowFixture.makeWindow()
        defer { replacementWindow.close() }
        let replacementContainer = MainWebViewContainer(host: fixture.host)
        replacementWindow.contentView = replacementContainer
        #expect(fixture.host.mainWindow === replacementWindow)
        #expect(fixture.requests.map(\.path) == ["/user/personas"])
        #expect(fixture.host.webView.window === replacementWindow)
        fixture.host.retire()
        fixture.host.attach(to: replacementContainer)
        fixture.host.prepareToShow()
        fixture.host.show { Issue.record("Retired host reopened a window") }
        #expect(fixture.host.webView.superview == nil)
        #expect(fixture.host.mainWindow == nil)
        #expect(fixture.requests.count == 1)
    }
}

@MainActor
private final class WindowFixture {
    var requests: [URL] = []
    let window: NSWindow
    private(set) var host: MainWebViewHost!
    private(set) var container: MainWebViewContainer!

    init() {
        _ = NSApplication.shared
        window = Self.makeWindow()
        let url = URL(string: "https://example.invalid:8443/diagnostic?original=true#section")!
        let coordinator = PersonaStackWebView.Coordinator(appURL: url, notificationCoordinator: nil,
            configureNotificationCenter: { _ in }, scheduleNotification: { _ in },
            loadRequest: { [weak self] _, request in
                if let url = request.url { self?.requests.append(url) }
                return NSObject()
            }, cancelPermissionVerification: {})
        host = MainWebViewHost(appURL: url, loadPage: false, requestNotifications: false, coordinator: coordinator)
        container = MainWebViewContainer(host: host)
    }

    static func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1172, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    func attach() { window.contentView = container }
    func dispose() { host.retire(); window.close() }
}
