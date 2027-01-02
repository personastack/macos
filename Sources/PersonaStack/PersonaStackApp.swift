import AppKit
import PersonaStackCore
import SwiftUI
import UserNotifications
import WebKit

@main
@MainActor
enum DesktopEntryPoint {
    static func main() async {
        if CommandLine.arguments == [CommandLine.arguments[0], "--personastack-unregister-login"] {
            do { try await DesktopUninstall.run() }
            catch {
                fputs("PersonaStack could not confirm local runtime removal and Login Items cleanup. The app must remain installed. Quit PersonaStack and retry uninstall.\n", stderr)
                exit(1)
            }
            return
        }
        if CommandLine.arguments == [CommandLine.arguments[0], "--imessage-provider-probe"] {
            guard DesktopApplicationInstanceLock.acquireOrActivateExisting() else { return }
            IMessageProviderProbeApp.main()
            return
        }
        if DesktopCrashRecoverySupervisor.dispatchSupervisorIfRequested() { return }

        if !CommandLine.arguments.contains(DesktopCrashRecoverySupervisor.recoveryLaunchArgument) {
            DesktopCrashRecoveryPolicy.resumeAfterExplicitLaunch()
        }
        guard DesktopApplicationInstanceLock.acquireOrActivateExisting() else { return }
        PersonaStackApp.main()
    }
}

struct PersonaStackApp: App {
    @NSApplicationDelegateAdaptor(PersonaStackTerminationDelegate.self) private var terminationDelegate
    @ObservedObject private var serverSettings = DesktopEnvironmentSettings.shared
    private let menuBarIcon: NSImage = {
        let image = NSImage(named: "MenuBarIcon") ?? NSImage()
        image.size = NSSize(width: 21.6, height: 21.6)
        return image
    }()
    init() {
        Task { await AgentBridgeControls.shared.refreshIfEnabled() }
        let registrationService = DesktopLoginItemRegistration.Service.current
        let loginRegistration = Task { @MainActor in await DesktopLoginItemRegistration.reconcileAtLaunch(service: registrationService) }
        let foregroundUpdateRelaunch = UserDefaults.standard.bool(forKey: DesktopUpdater.foregroundUpdateRelaunchKey)
            || DesktopApplicationRestart.resumesPermissionSetup || DesktopApplicationRestart.resumesIMessageSetup
        guard let configuration = try? LaunchConfiguration.selectedEnvironment() else { return }
        let dcEnabled = UserDefaults.standard.bool(forKey: DesktopControlPreferenceKeys.relayEnabled(configuration))
        let dcPaused = UserDefaults.standard.bool(forKey: DesktopControlPreferenceKeys.relayPaused(configuration))
        let imEnabled = UserDefaults.standard.bool(forKey: IMessagePreferenceKeys.relayEnabled(configuration))
        let imPaused = UserDefaults.standard.bool(forKey: IMessagePreferenceKeys.relayPaused(configuration))
        guard DesktopRelayStartupPolicy.shouldStart(desktopControlEnabled: dcEnabled, desktopControlPaused: dcPaused,
            imessageEnabled: imEnabled, imessagePaused: imPaused) else { return }
        if DesktopUpdatePolicy.shouldUseAccessoryActivation(relayEnabled: true,
                                                            foregroundUpdateRelaunch: foregroundUpdateRelaunch) {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
        let applicationDelegate = terminationDelegate
        Task { @MainActor in
            await loginRegistration.value
            guard registrationService.isAcceptingRegistrations, applicationDelegate.admitsNativeIMessageOperations,
                  DesktopUpdater.shared.admitsNativeIMessageOperations else { return }
            _ = MainWebViewHost.shared
            await DesktopControlRuntime.shared.startAtLaunch(configuration: configuration, paused: dcPaused)
        }
    }

    var body: some Scene {
        Window(DesktopBuild.isDev ? "PersonaStack Dev" : "PersonaStack", id: "personastack-main") {
            ZStack(alignment: .topTrailing) {
                PersonaStackWebView(url: serverSettings.appPageURL, applicationDelegate: terminationDelegate)
                    .id(serverSettings.generation)
                    .frame(minWidth: 1172, minHeight: 700)
                    .background(Color(nsColor: WindowPresentation.canvasColor).ignoresSafeArea())
                    .overlay {
                        MainWebViewLoadRecoveryOverlay(coordinator: MainWebViewHost.shared.coordinator)
                    }
                DesktopUpdateToast()
                    .padding(18)
            }
            .overlay(alignment: .bottomTrailing) {
                DesktopDownloadToast().padding(18)
            }
            .preferredColorScheme(.dark)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                IMessageSetupManager.shared.recheckAfterActivation(MainWebViewHost.shared.webView)
            }
        }
        .defaultSize(width: 1440, height: 960)
        .windowStyle(.titleBar)
        .commands {
            DesktopSettingsCommands()
            DesktopUpdateCommands()
            CommandGroup(replacing: .appTermination) {
                Button("Close to Menu Bar") {
                    terminationDelegate.closeToMenuBar(NSApp)
                }
                .keyboardShortcut("q", modifiers: [.command])
                .help("Hide PersonaStack windows and keep background connections running. Quit PersonaStack from its menu bar icon to stop the app.")
            }
            CommandGroup(after: .toolbar) {
                Button("Toggle Full Screen") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
                .keyboardShortcut("f", modifiers: [.control, .command])
            }
        }

        MenuBarExtra {
            DesktopControlMenu()
        } label: {
            DesktopControlStatusIcon(image: menuBarIcon)
                .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { event in
                    guard let menu = event.object as? NSMenu else { return }
                    Task { await AgentBridgeControls.shared.refreshForMenu(menu) }
                }
        }
        .menuBarExtraStyle(.menu)

        Window("Settings", id: DesktopSettingsNavigation.windowID) {
            DesktopSettingsWindow()
        }
        .defaultSize(width: 820, height: 540)
        .windowResizability(.contentMinSize)
    }
}

private struct DesktopControlStatusIcon: View {
    let image: NSImage
    @ObservedObject private var presentation = DesktopControlPresentationStore.shared

    var body: some View {
        Image(nsImage: image)
            .renderingMode(.original)
            .overlay(alignment: .bottomTrailing) {
                if presentation.snapshot.activity != nil {
                    Circle().fill(.blue).frame(width: 7, height: 7)
                } else if presentation.snapshot.state == .needsAttention {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 9)).foregroundStyle(.orange)
                }
            }
            .accessibilityLabel("PersonaStack Desktop. \(presentation.snapshot.message)")
    }
}

/// The shell owns the authenticated concern stream for the app lifetime. A
/// hidden window retains its WebView when the visible window is closed.
@MainActor
final class MainWebViewHost {
    private(set) static var shared = MainWebViewHost(appURL: LaunchConfiguration.selectedURL(), resumePermissionSetup: DesktopApplicationRestart.resumesPermissionSetup)

    static func replaceSharedHost(with appURL: URL) -> MainWebViewHost {
        let oldHost = shared
        oldHost.retire()
        let newHost = MainWebViewHost(appURL: appURL)
        shared = newHost
        return oldHost
    }

    static func showMainWindow(openWindow: () -> Void) {
        shared.show(openWindow: openWindow)
    }

    func show(openWindow: () -> Void) {
        guard !coordinator.isRetired else { return }
        let retainedWindow = mainWindow ?? closedWindow
        prepareToShow()
        NSApp.setActivationPolicy(.regular)
        NSApp.unhide(nil)
        if let window = retainedWindow, let container = mainContainer, container.window === window {
            attach(to: container)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    let webView: WKWebView
    let coordinator: PersonaStackWebView.Coordinator
    private let backgroundWindow: NSWindow
    private let requestNotifications: Bool
    private let authorizeNotifications: () -> Void
    private let sessionRefresh: DesktopSessionRefresh
    private var notificationAuthorizationRequested = false
    private(set) weak var mainWindow: NSWindow?
    private weak var mainContainer: NSView?
    private var windowCloseObservation: NSObjectProtocol?
    private var windowKeyObservation: NSObjectProtocol?
    private var resetOnNextOpen = false
    private weak var closedWindow: NSWindow?

    func prepareToShow() {
        closedWindow = nil
        guard !coordinator.isRetired, resetOnNextOpen,
              var destination = URLComponents(url: coordinator.appURL, resolvingAgainstBaseURL: false) else { return }
        destination.path = "/user/personas"
        destination.query = nil
        destination.fragment = nil
        guard let url = destination.url else { return }
        navigate(to: url)
    }

    func navigate(to url: URL) {
        guard !coordinator.isRetired else { return }
        resetOnNextOpen = false
        coordinator.start(url)
    }

    private func bindWindow(_ window: NSWindow) {
        guard window !== backgroundWindow else { return }
        if mainWindow !== window {
            if let windowCloseObservation { NotificationCenter.default.removeObserver(windowCloseObservation) }
            if let windowKeyObservation { NotificationCenter.default.removeObserver(windowKeyObservation) }
            prepareToShow()
            mainWindow = window
            NSApp.setActivationPolicy(.regular)
            windowCloseObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.resetOnNextOpen = true
                    IMessageSetupManager.shared.documentInvalidated(self.webView)
                    self.closedWindow = window
                    self.mainWindow = nil
                    if let container = self.webView.superview { self.park(from: container) }
                }
            }
            windowKeyObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window, self.closedWindow === window,
                          let container = self.mainContainer, container.window === window,
                          !self.coordinator.isRetired else { return }
                    // SwiftUI's Window menu can reuse its scene without another
                    // NSView update. Restore the parked content on native reopen.
                    self.prepareToShow()
                    self.attach(to: container)
                }
            }
        }
        WindowPresentation.configure(window)
        MainWindowNavigation.install(on: window, webView: webView)
    }

    init(appURL: URL, loadPage: Bool = true, resumePermissionSetup: Bool = false,
         requestNotifications: Bool = true, build: DesktopBuild = .current,
         authorizeNotifications: @escaping () -> Void = { DesktopNotificationCoordinator.shared.requestAuthorization() },
         coordinator suppliedCoordinator: PersonaStackWebView.Coordinator? = nil) {
        let coordinator = suppliedCoordinator ?? PersonaStackWebView.Coordinator(appURL: appURL)
        let configuration = WKWebViewConfiguration()
        WindowPresentation.configureWebView(configuration)
        configuration.websiteDataStore = DesktopWebSession.store(for: build)
        configuration.preferences.isFraudulentWebsiteWarningEnabled = true
        configuration.userContentController.add(coordinator, name: "personastackConcern")
        configuration.userContentController.add(coordinator, name: "personastackMention")
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.personastackConcernNavigation = true; window.personastackConcernPresentation = true;",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addScriptMessageHandler(coordinator, contentWorld: .page, name: DesktopMediaCapturePermission.bridgeName)
        configuration.userContentController.addScriptMessageHandler(ChatWindowManager.shared, contentWorld: .page, name: "personastackChat")
        configuration.userContentController.addScriptMessageHandler(StackWindowManager.shared, contentWorld: .page, name: "personastackStack")
        configuration.userContentController.addScriptMessageHandler(LocalSessionManager.shared, contentWorld: .page, name: "personastackLocalSession")
        configuration.userContentController.addScriptMessageHandler(AgentBridgeSetupManager.shared, contentWorld: .page, name: "personastackAgentBridge")
        configuration.userContentController.addScriptMessageHandler(LocalClusterSetupManager.shared, contentWorld: .page, name: "personastackLocalCluster")
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.personastackSkillPaging = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addScriptMessageHandler(DesktopSkillsManager.shared, contentWorld: .page, name: "personastackSkills")
        configuration.userContentController.addScriptMessageHandler(DesktopControlSetupManager.shared, contentWorld: .page, name: "personastackDesktopControl")
        configuration.userContentController.addScriptMessageHandler(IMessageSetupManager.shared, contentWorld: .page, name: IMessageSetupManager.bridgeName)

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        coordinator.webView = webView
        coordinator.refreshMentionPreference()
        ChatWindowManager.shared.register(webView, appURL: appURL)
        StackWindowManager.shared.register(webView, appURL: appURL)
        LocalSessionManager.shared.register(webView, appURL: appURL)
        AgentBridgeSetupManager.shared.register(webView, appURL: appURL)
        LocalClusterSetupManager.shared.register(webView, appURL: appURL)
        DesktopSkillsManager.shared.register(webView, appURL: appURL)
        DesktopControlSetupManager.shared.register(webView, appURL: appURL)
        IMessageSetupManager.shared.register(webView, appURL: appURL)

        let backgroundWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                                        styleMask: .borderless, backing: .buffered, defer: false)
        backgroundWindow.isReleasedWhenClosed = false
        backgroundWindow.contentView = webView
        self.coordinator = coordinator
        self.webView = webView
        self.backgroundWindow = backgroundWindow
        self.requestNotifications = requestNotifications
        self.authorizeNotifications = authorizeNotifications
        let sessionRefresh = DesktopSessionRefresh(appURL: appURL, currentURL: { [weak webView] in webView?.url },
            evaluate: { [weak webView] script in
                guard let webView else { return }
                _ = try await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
            })
        self.sessionRefresh = sessionRefresh
        coordinator.onDocumentLoaded = { [weak sessionRefresh] in sessionRefresh?.refresh() }
        requestNotificationAuthorizationIfNeeded()
        if loadPage {
            sessionRefresh.start()
            coordinator.start(DesktopApplicationRestart.initialPageURL(appURL, resume: resumePermissionSetup))
        }
    }

    func openDesktopFlow(path: String, query: [String: String]) {
        let agentPage = (query.isEmpty && ["/user/kubernetes/clusters", "/user/personas", "/user/desktop-control"].contains(path))
            || (path == "/user/kubernetes/clusters" && query == ["setup": "this-mac"])
        guard agentPage || ["/user/desktop/harnesses", "/user/desktop/skills"].contains(path),
              var components = URLComponents(url: coordinator.appURL, resolvingAgainstBaseURL: false) else { return }
        components.path = path
        components.queryItems = query.isEmpty ? nil : query.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        components.fragment = nil
        guard let url = components.url else { return }
        if path == "/user/desktop-control" {
            resetOnNextOpen = false
            coordinator.openDesktopControlSetup(at: url)
            return
        }
        navigate(to: url)
    }

    func attach(to container: NSView) {
        guard !coordinator.isRetired else { return }
        if let window = container.window, window === closedWindow, !window.isVisible { return }
        mainContainer = container
        if webView.superview !== container {
            backgroundWindow.contentView = NSView(frame: backgroundWindow.contentView?.bounds ?? .zero)
            webView.removeFromSuperview()
            webView.frame = container.bounds
            webView.autoresizingMask = [.width, .height]
            container.addSubview(webView)
        }
        if let window = container.window { bindWindow(window) }
        requestNotificationAuthorizationIfNeeded()
    }

    private func requestNotificationAuthorizationIfNeeded() {
        guard requestNotifications, !notificationAuthorizationRequested else { return }
        notificationAuthorizationRequested = true
        authorizeNotifications()
    }

    func retire() {
        if let windowCloseObservation { NotificationCenter.default.removeObserver(windowCloseObservation) }
        if let windowKeyObservation { NotificationCenter.default.removeObserver(windowKeyObservation) }
        windowCloseObservation = nil
        windowKeyObservation = nil
        mainWindow = nil
        mainContainer = nil
        sessionRefresh.stop()
        ChatWindowManager.shared.unregister(webView)
        StackWindowManager.shared.unregister(webView)
        LocalSessionManager.shared.invalidate(webView)
        AgentBridgeSetupManager.shared.unregister(webView)
        LocalClusterSetupManager.shared.unregister(webView)
        DesktopSkillsManager.shared.unregister(webView)
        DesktopControlSetupManager.shared.unregister(webView)
        IMessageSetupManager.shared.unregister(webView)
        coordinator.retire()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        for name in ["personastackConcern", "personastackMention", "personastackChat", "personastackStack", "personastackLocalSession", "personastackAgentBridge", "personastackLocalCluster", "personastackSkills", "personastackDesktopControl", IMessageSetupManager.bridgeName] {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: name)
        }
        webView.removeFromSuperview()
        backgroundWindow.contentView = nil
        coordinator.webView = nil
    }

    func park(from container: NSView) {
        guard webView.superview === container else { return }
        webView.removeFromSuperview()
        backgroundWindow.contentView = webView
    }
}

/// Bind to the actual window after AppKit attaches SwiftUI's container. A
/// makeNSView call alone has no window, and a server switch retires its old host.
@MainActor
final class MainWebViewContainer: NSView {
    let host: MainWebViewHost

    init(host: MainWebViewHost) {
        self.host = host
        super.init(frame: .zero)
        host.attach(to: self)
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        host.attach(to: self)
    }
}

struct PersonaStackWebView: NSViewRepresentable {
    @Environment(\.openWindow) private var openWindow
    let url: URL
    let applicationDelegate: PersonaStackTerminationDelegate

    func makeCoordinator() -> Coordinator {
        MainWebViewHost.shared.coordinator
    }

    func makeNSView(context: Context) -> MainWebViewContainer {
        let action = openWindow
        let delegate = applicationDelegate
        IMessageSetupManager.shared.navigateMainWindow = { [weak delegate] destination in delegate?.openMainPage(destination) }
        applicationDelegate.openIMessageSetup = { IMessageSetupManager.shared.receive($0) }
        applicationDelegate.openIMessageSaved = { IMessageSetupManager.shared.receive($0) }
        IMessageSetupManager.shared.lifetimeAdmitsOperations = { [weak delegate] in delegate?.admitsNativeIMessageOperations == true }
        DesktopControlRuntime.shared.onIMessageConnectionRecovery = { IMessageSetupManager.shared.recoverPendingPause() }
        applicationDelegate.installMainWindowReopener {
            MainWebViewHost.showMainWindow { action(id: "personastack-main") }
        }
        return MainWebViewContainer(host: MainWebViewHost.shared)
    }

    func updateNSView(_ container: MainWebViewContainer, context: Context) {
        container.host.attach(to: container)
    }

    static func dismantleNSView(_ container: MainWebViewContainer, coordinator: Coordinator) {
        container.host.park(from: container)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, NSWindowDelegate {
        weak var webView: WKWebView?
        let appURL: URL
        let loadRecovery = MainWebViewLoadRecovery()
        var onDocumentLoaded: (() -> Void)?
        private var desktopSetup: (navigation: AnyObject, destination: URL)?
        private var recentMentions: [String] = []
        private let scheduleNotification: (UNNotificationRequest) -> Void
        private let concernNotificationsEnabled: () -> Bool
        private let cancelPermissionVerification: () -> Void
        private let loadRequest: @MainActor (WKWebView, URLRequest) -> AnyObject?
        private(set) var popupWindows: [ObjectIdentifier: NSWindow] = [:]
        private var redirectWindows: Set<ObjectIdentifier> = []
        private(set) var isRetired = false
        private(set) var documentGeneration = UUID()
        private let mediaPermission: DesktopMediaCapturePermission
        private let openExternalURL: (URL) -> Void

        init(
            appURL: URL,
            notificationCoordinator: UNUserNotificationCenterDelegate? = DesktopNotificationCoordinator.shared,
            configureNotificationCenter: @escaping (UNUserNotificationCenterDelegate) -> Void = { delegate in
                DesktopNotificationCoordinator.center?.delegate = delegate
            },
            scheduleNotification: @escaping (UNNotificationRequest) -> Void = { request in
                DesktopNotificationCoordinator.center?.add(request)
            },
            loadRequest: @escaping @MainActor (WKWebView, URLRequest) -> AnyObject? = { webView, request in
                webView.load(request)
            },
            cancelPermissionVerification: @escaping () -> Void = {
                CuaSetupWindow.shared.cancel()
            },
            concernNotificationsEnabled: @escaping () -> Bool = { DesktopConcernNotificationSettings.isEnabled() },
            mediaPermission: DesktopMediaCapturePermission = .shared,
            openExternalURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
        ) {
            self.appURL = appURL
            self.scheduleNotification = scheduleNotification
            self.loadRequest = loadRequest
            self.concernNotificationsEnabled = concernNotificationsEnabled
            self.cancelPermissionVerification = cancelPermissionVerification
            self.mediaPermission = mediaPermission
            self.openExternalURL = openExternalURL
            super.init()
            if let notificationCoordinator {
                configureNotificationCenter(notificationCoordinator)
            }
        }

        func openDesktopControlSetup(at url: URL) {
            guard !isRetired, let webView, ChatWindowCommand.sameOrigin(url, appURL),
                  url.path == "/user/desktop-control", url.query == nil, url.fragment == nil else { return }
            if !webView.isLoading, webView.url == url {
                presentDesktopSetup(in: webView, at: url)
            } else {
                start(url, openingDesktopSetup: true)
            }
        }

        // The hosted page owns workspace checks, form validation and consent.
        // Only open its existing Add action, never Continue setup or Check Again.
        private func presentDesktopSetup(in view: WKWebView, at url: URL) {
            view.callAsyncJavaScript("""
                if (location.href !== destination) return;
                const add = document.querySelector('button[data-desktop-control-add][aria-controls="desktop-control-setup-modal"]');
                const refresh = document.querySelector('[data-desktop-control-refresh]');
                if (!add || !refresh) return;
                const open = () => {
                    if (location.href !== destination || !add.isConnected || add.hidden || add.disabled ||
                        add.dataset.resumeSetup || add.textContent.trim() !== 'Add this Computer' ||
                        document.querySelector('#desktop-control-setup-modal.show')) return;
                    add.click();
                };
                if (!refresh.hasAttribute('aria-busy')) return open();
                const observer = new MutationObserver(() => {
                    if (refresh.hasAttribute('aria-busy')) return;
                    observer.disconnect();
                    open();
                });
                observer.observe(refresh, { attributes: true, attributeFilter: ['aria-busy'] });
                window.addEventListener('pagehide', () => observer.disconnect(), { once: true });
                """, arguments: ["destination": url.absoluteString], in: nil, in: .page, completionHandler: nil)
        }

        func start(_ url: URL) {
            start(url, openingDesktopSetup: false)
        }

        private func start(_ url: URL, openingDesktopSetup: Bool) {
            guard !isRetired, let webView else { return }
            desktopSetup = nil
            let request = URLRequest(url: url)
            guard let navigation = loadRequest(webView, request) else { return }
            if openingDesktopSetup { desktopSetup = (navigation, url) }
            loadRecovery.navigationStarted(navigation)
        }

        func retry() {
            start(appURL)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard webView === self.webView else { return }
            invalidateDocumentVerification()
            retry()
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            guard webView === self.webView, let navigation else { return }
            if desktopSetup?.navigation !== navigation { desktopSetup = nil }
            invalidateDocumentVerification()
            loadRecovery.navigationStarted(navigation)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard webView === self.webView, let navigation else { return }
            loadRecovery.navigationSucceeded(navigation)
            refreshMentionPreference()
            onDocumentLoaded?()
            if let setup = desktopSetup, setup.navigation === navigation {
                desktopSetup = nil
                if webView.url == setup.destination { presentDesktopSetup(in: webView, at: setup.destination) }
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            if let host = webView.url?.host {
                popupWindows[ObjectIdentifier(webView)]?.title = host
            }
            guard webView === self.webView else { return }
            IMessageSetupManager.shared.documentCommitted(webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard webView === self.webView, let navigation else { return }
            loadRecovery.navigationFailed(navigation, error: error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard webView === self.webView, let navigation else { return }
            loadRecovery.navigationFailed(navigation, error: error)
        }

        private func invalidateDocumentVerification() {
            mediaPermission.cancel(owner: documentGeneration)
            documentGeneration = UUID()
            if let webView { DesktopSkillsManager.shared.invalidate(webView) }
            if let webView { IMessageSetupManager.shared.documentInvalidated(webView) }
            cancelPermissionVerification()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "personastackMention" {
                guard let webView, message.webView === webView else { return }
                handleMentionMessage(isMainFrame: message.frameInfo.isMainFrame, body: message.body,
                                     origin: Self.url(for: message.frameInfo.securityOrigin))
                return
            }
            handleConcernMessage(
                name: message.name,
                isMainFrame: message.frameInfo.isMainFrame,
                host: message.frameInfo.securityOrigin.host,
                body: message.body,
                appURL: Self.url(for: message.frameInfo.securityOrigin)
            )
        }

        private var mentionPreferenceScript: String?

        func refreshMentionPreference() {
            guard !isRetired, let webView,
                  let origin = URL(string: "/", relativeTo: appURL)?.absoluteString,
                  let encoded = try? JSONEncoder().encode(origin) else { return }
            let script = "if (location.origin === new URL(\(String(decoding: encoded, as: UTF8.self))).origin) { window.personastackMentionEnabled = \(concernNotificationsEnabled()); }"
            if script != mentionPreferenceScript {
                let controller = webView.configuration.userContentController
                if let previous = mentionPreferenceScript {
                    let retained = controller.userScripts.filter { $0.source != previous }
                    controller.removeAllUserScripts()
                    for item in retained { controller.addUserScript(item) }
                }
                controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
                mentionPreferenceScript = script
            }
            // Also refresh the active page and restored back/forward cache entries.
            if let url = webView.url, ChatWindowCommand.sameOrigin(url, appURL) {
                webView.evaluateJavaScript(script, completionHandler: nil)
            }
        }

        func handleMentionMessage(isMainFrame: Bool, body: Any, origin: URL?) {
            guard !isRetired, concernNotificationsEnabled(), isMainFrame, let origin, ChatWindowCommand.sameOrigin(origin, appURL),
                  let mention = NotificationBridge.Mention(body: body, appURL: appURL),
                  !recentMentions.contains(mention.reference) else { return }
            recentMentions.append(mention.reference)
            if recentMentions.count > 512 { recentMentions.removeFirst() }
            let content = UNMutableNotificationContent()
            content.title = "Stack Stream mention"
            content.body = "You were mentioned in a Stack Stream."
            content.sound = .default
            content.userInfo = mention.info
            scheduleNotification(UNNotificationRequest(identifier: mention.identifier, content: content, trigger: nil))
        }

        func handleConcernMessage(name: String, isMainFrame: Bool, host: String?, body: Any, appURL messageURL: URL? = nil) {
            guard !isRetired,
                  concernNotificationsEnabled(),
                  name == "personastackConcern",
                  isMainFrame,
                  host?.lowercased() == self.appURL.host?.lowercased(),
                  messageURL.map({ ChatWindowCommand.sameOrigin($0, self.appURL) }) == true,
                  NotificationBridge.isNewConcernEvent(body) else {
                return
            }
            postConcernNotification(body)
        }

    private static func url(for origin: WKSecurityOrigin) -> URL? {
            var parts = URLComponents()
            parts.scheme = origin.protocol
            parts.host = origin.host
            if origin.port > 0 { parts.port = origin.port }
            return parts.url
        }

        private func postConcernNotification(_ body: Any) {
            guard let info = NotificationBridge.notificationInfo(body, appURL: appURL) else { return }
            let content = UNMutableNotificationContent()
            content.title = "PersonaStack"
            content.body = "A new concern needs attention."
            content.sound = .default
            content.userInfo = info
            let presented = ConcernNotificationContent.present(content, body: body)
            let request = UNNotificationRequest(identifier: "personastack-concern-\(UUID().uuidString)", content: presented, trigger: nil)
            scheduleNotification(request)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            navigationPolicy(for: navigationAction.request, in: webView,
                mainFrame: navigationAction.targetFrame?.isMainFrame == true,
                newWindow: navigationAction.targetFrame == nil,
                userActivated: navigationAction.navigationType == .linkActivated,
                downloadRequested: navigationAction.shouldPerformDownload)
        }

        func navigationPolicy(for request: URLRequest, in webView: WKWebView, mainFrame: Bool,
                              newWindow: Bool = false, userActivated: Bool = false,
                              downloadRequested: Bool = false) -> WKNavigationActionPolicy {
            guard !isRetired, let url = request.url else { return .cancel }

            if NavigationPolicy.shouldDownload(url, requested: downloadRequested, appURL: appURL) {
                return .download
            }

            if newWindow {
                if NavigationPolicy.isGoogleOAuthURL(url) {
                    return .allow
                }
                if NavigationPolicy.canOpenExternally(url) { openExternalURL(url) }
                return .cancel
            }

            let isWebURL = ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            if mainFrame, isWebURL, NavigationPolicy.canLoadInWebView(url) {
                let id = ObjectIdentifier(webView)
                if redirectWindows.contains(id), request.httpMethod == "GET",
                   NavigationPolicy.keepsInApp(url, appURL: appURL) {
                    // Resume once in the original document host, including query and fragment.
                    popupWindows[id]?.close()
                    start(url)
                    self.webView?.window?.makeKeyAndOrderFront(nil)
                    return .cancel
                }
                if popupWindows[id] != nil { return .allow }

                if webView === self.webView, !NavigationPolicy.keepsInMainWindow(url, appURL: appURL) {
                    if userActivated && !NavigationPolicy.isGoogleOAuthURL(url) {
                        openExternalURL(url)
                    } else {
                        // Share callback cookies without installing the main view's native bridges.
                        let configuration = WKWebViewConfiguration()
                        configuration.websiteDataStore = webView.configuration.websiteDataStore
                        if let popup = makeOAuthPopup(configuration: configuration, redirectHost: url.host) {
                            _ = loadRequest(popup, request)
                        }
                    }
                    return .cancel
                }
            } else if NavigationPolicy.shouldOpenInDefaultBrowser(
                url, linkWasUserActivated: userActivated, appURL: appURL
            ) {
                openExternalURL(url)
                return .cancel
            }

            guard NavigationPolicy.canLoadInWebView(url) else { return .cancel }

            if webView === self.webView, mainFrame,
               ChatWindowCommand.sameOrigin(url, appURL) {
                DesktopControlSetupManager.shared.invalidate(webView)
            }
            if webView === self.webView, mainFrame {
                AgentBridgeSetupManager.shared.invalidate(webView)
                LocalClusterSetupManager.shared.invalidate(webView)
            }

            if webView === self.webView, mainFrame,
               ["/login", "/logout"].contains(url.path) {
                ChatWindowManager.shared.invalidateSession()
                StackWindowManager.shared.invalidateSession()
                LocalSessionManager.shared.invalidateSession()
                AgentBridgeSetupManager.shared.invalidateSession()
                LocalClusterSetupManager.shared.invalidateSession()
                IMessageSetupManager.shared.invalidateSession()
            }

            return .allow
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            navigationResponse.canShowMIMEType ? .allow : .download
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard !isRetired else { return nil }
            guard let url = navigationAction.request.url,
                  NavigationPolicy.isGoogleOAuthURL(url) else {
                if let url = navigationAction.request.url, NavigationPolicy.canOpenExternally(url) {
                    NSWorkspace.shared.open(url)
                }
                return nil
            }

            return makeOAuthPopup(configuration: configuration)
        }

        func makeOAuthPopup(configuration: WKWebViewConfiguration, redirectHost: String? = nil, present: Bool = true) -> WKWebView? {
            guard !isRetired else { return nil }
            WindowPresentation.configureWebView(configuration)
            let popup = WKWebView(frame: .zero, configuration: configuration)
            popup.navigationDelegate = self
            popup.uiDelegate = self

            let controller = NSViewController()
            controller.view = popup
            let window = NSWindow(contentViewController: controller)
            window.title = redirectHost ?? "Sign in with Google"
            if redirectHost != nil { redirectWindows.insert(ObjectIdentifier(popup)) }
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.setContentSize(NSSize(width: 520, height: 700))
            window.center()
            popupWindows[ObjectIdentifier(popup)] = window
            if present { window.makeKeyAndOrderFront(nil) }
            return popup
        }

        func webViewDidClose(_ webView: WKWebView) {
            popupWindows[ObjectIdentifier(webView)]?.close()
        }

        func windowWillClose(_ notification: Notification) {
            guard let window = notification.object as? NSWindow,
                  let popup = window.contentViewController?.view as? WKWebView,
                  popupWindows.removeValue(forKey: ObjectIdentifier(popup)) != nil else { return }
            redirectWindows.remove(ObjectIdentifier(popup))
            popup.stopLoading()
            popup.navigationDelegate = nil
            popup.uiDelegate = nil
            window.delegate = nil
        }

        func retire() {
            guard !isRetired else { return }
            isRetired = true
            desktopSetup = nil
            onDocumentLoaded = nil
            loadRecovery.reset()
            invalidateDocumentVerification()
            for window in Array(popupWindows.values) { window.close() }
            webView?.setMicrophoneCaptureState(.none)
            webView?.configuration.userContentController.removeScriptMessageHandler(forName: DesktopMediaCapturePermission.bridgeName, contentWorld: .page)
            webView?.stopLoading()
            webView?.navigationDelegate = nil
            webView?.uiDelegate = nil
            webView = nil
        }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
            let owner = documentGeneration
            mediaPermission.decide(origin: origin, frame: frame, type: type, appURL: appURL,
                owner: owner, isCurrent: { [weak self, weak webView] in
                    guard let self, let webView else { return false }
                    return !self.isRetired && webView === self.webView && self.documentGeneration == owner
                }, completion: decisionHandler)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            let owner = documentGeneration
            mediaPermission.handleMessage(message.body, owner: owner,
                trusted: message.name == DesktopMediaCapturePermission.bridgeName &&
                    DesktopMediaCapturePermission.trusted(origin: message.frameInfo.securityOrigin,
                                                          frame: message.frameInfo, appURL: appURL),
                isCurrent: { [weak self, weak view = message.webView] in
                    guard let self, let view else { return false }
                    return !self.isRetired && view === self.webView && self.documentGeneration == owner
                }, reply: replyHandler)
        }

        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
            WindowPresentation.presentUploadPanel(for: webView, parameters: parameters, completionHandler: completionHandler)
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
            guard NavigationPolicy.permitsStackAssetDownload(response: response, originalURL: download.originalRequest?.url, appURL: appURL),
                  let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
                  let destination = DesktopDownloadDestination.choose(suggestedFilename: suggestedFilename, directory: downloads) else { return nil }
            DesktopDownloadNotice.shared.track(ObjectIdentifier(download), destination: destination)
            return destination
        }

        func downloadDidFinish(_ download: WKDownload) {
            DesktopDownloadNotice.shared.finished(ObjectIdentifier(download))
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            DesktopDownloadNotice.shared.failed(ObjectIdentifier(download))
        }
    }
}


@MainActor
enum DesktopWebSession {
    // Preserve existing production cookies. All Dev windows share one separate persistent store.
    static let store = store(for: DesktopBuild.current)

    static func store(for build: DesktopBuild) -> WKWebsiteDataStore {
        guard build == .dev else { return .default() }
        return WKWebsiteDataStore(forIdentifier: UUID(uuidString: "72877C47-64B2-4B12-AAB3-C3D39504A603")!)
    }
}
