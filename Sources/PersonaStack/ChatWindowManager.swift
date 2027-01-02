import AppKit
import PersonaStackCore
import WebKit

@MainActor
final class ChatWindowManager: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = ChatWindowManager()
    private var windows: [String: PersonaChatWindow] = [:]
    private var scope = ""
    private let loadPages: Bool
    private let defaults: UserDefaults
    private let presentWindows: Bool
    private let mainViews = NSMapTable<WKWebView, NSURL>.weakToStrongObjects()
    var navigateMainWindow: (URL) -> Void = { _ in }

    init(loadPages: Bool = true, defaults: UserDefaults = .standard, presentWindows: Bool = true) {
        self.loadPages = loadPages
        self.defaults = defaults
        self.presentWindows = presentWindows
        super.init()
    }

    func register(_ view: WKWebView, appURL: URL) {
        mainViews.setObject(appURL as NSURL, forKey: view)
    }

    func unregister(_ view: WKWebView) { mainViews.removeObject(forKey: view) }

    func invalidateSession() { sync("") }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let view = message.webView, let base = mainViews.object(forKey: view) as URL?,
              Self.trusted(message, base: base),
              let command = ChatWindowCommand.parse(message.body, main: true) else {
            replyHandler(nil, "Invalid desktop chat request."); return
        }
        apply(command, base: base)
        replyHandler(["ok": true], nil)
    }

    func chat(for persona: String) -> PersonaChatWindow? { windows[persona] }

    func apply(_ command: ChatWindowCommand, base: URL) {
        switch command {
        case .sync(let next): sync(next)
        case .open(let persona, let next):
            sync(next)
            if let existing = windows[persona] { if presentWindows { existing.focus() } }
            else if let url = ChatWindowCommand.popoutURL(appURL: base, personaID: persona) {
                let chat = PersonaChatWindow(url: url, loadPage: loadPages, defaults: defaults,
                    navigateMainWindow: { [weak self] in self?.navigateMainWindow($0) }) { [weak self] in self?.windows.removeValue(forKey: persona) }
                windows[persona] = chat
                if presentWindows { chat.focus() }
            }
        default: return
        }
    }

    private func sync(_ next: String) {
        guard next != scope else { return }
        let stale = Array(windows.values)
        windows.removeAll()
        for chat in stale { chat.dispose() }
        scope = next
    }

    static func trusted(_ message: WKScriptMessage, base: URL) -> Bool {
        let origin = message.frameInfo.securityOrigin
        return ChatWindowCommand.permitsBridge(scheme: origin.protocol, host: origin.host, port: origin.port,
                                               mainFrame: message.frameInfo.isMainFrame, appURL: base)
    }
}

@MainActor
final class PersonaChatWindow: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    let window: NSWindow
    let webView: ChatWebView
    let downloads: PopoutDownloads
    private(set) var presentation: PopoutWindowPresentation!
    private let url: URL
    private let onClose: () -> Void
    private let navigateMainWindow: (URL) -> Void
    private var expandedSize = NSSize(width: 440, height: 676)
    private var collapsed = false
    private var disposed = false
    private var closePending = false
    private var awaitingInitialPage = true
    private var documentGeneration = UUID()
    private var previews = ChatPreviewPolicy()
    private let mediaPermission = DesktopMediaCapturePermission.shared
    init(url: URL, loadPage: Bool = true, defaults: UserDefaults = .standard,
         navigateMainWindow: @escaping (URL) -> Void = { _ in },
         onClose: @escaping () -> Void) {
        self.url = url
        self.onClose = onClose
        self.navigateMainWindow = navigateMainWindow
        let config = WKWebViewConfiguration()
        PopoutWindowPresentation.advertise(in: config)
        config.userContentController.addUserScript(WKUserScript(
            source: "window.personastackDesktopPersonaSettings = true;",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // The native title bar owns pinning, including when the hosted page is older.
        config.userContentController.addUserScript(WKUserScript(source: """
            (() => {
                const style = document.createElement('style');
                style.textContent = '[data-desktop-pin] { display: none !important; }';
                document.head.appendChild(style);
            })();
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.websiteDataStore = DesktopWebSession.store
        config.applicationNameForUserAgent = "PersonaStackDesktop/1"
        webView = ChatWebView(frame: .zero, configuration: config)
        downloads = PopoutDownloads(webView: webView, appURL: url)
        window = NativePopoutWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 676),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        ChatWindowBridge.install(in: config.userContentController, handler: self)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.minSize = NSSize(width: 340, height: 396)
        webView.underPageBackgroundColor = .clear
        window.contentView = webView
        presentation = PopoutWindowPresentation(window: window, webView: webView, kind: .chat, defaults: defaults)
        presentation.onCollapseChat = { [weak self] in self?.requestCollapse() }
        window.delegate = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        if loadPage { webView.load(URLRequest(url: url)) }
    }

    func focus() {
        guard !disposed, !closePending else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func dispose() {
        guard !disposed else { return }
        disposed = true
        mediaPermission.cancel(owner: documentGeneration)
        webView.setMicrophoneCaptureState(.none)
        for name in ChatWindowBridge.names {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: name, contentWorld: ChatWindowBridge.world)
        }
        downloads.invalidate()
        presentation.invalidate()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        if !closePending {
            window.close()
            onClose()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if disposed { return true }
        closePending = true
        // Closing a view never asks hosted JavaScript to close shared product state.
        dispose()
        onClose()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard !disposed else { return }
        closePending = true
        dispose()
        onClose()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if !NavigationPolicy.isCancelledNavigation(error) { dispose() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if !NavigationPolicy.isCancelledNavigation(error) { dispose() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        navigationResponsePolicy(isMainFrame: response.isForMainFrame, response: response.response,
                                 canShowMIMEType: response.canShowMIMEType)
    }

    func navigationResponsePolicy(isMainFrame: Bool, response: URLResponse,
                                  canShowMIMEType: Bool) -> WKNavigationResponsePolicy {
        guard !disposed else { return .cancel }
        if !isMainFrame, let http = response as? HTTPURLResponse, !previews.observe(http, app: url) { return .cancel }
        if isMainFrame, let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            dispose()
            return .cancel
        }
        return canShowMIMEType ? .allow : .cancel
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard !disposed, !closePending, message.webView === webView, webView.url == url,
              message.frameInfo.request.url == url else {
            replyHandler(nil, "Inactive chat window."); return
        }
        if message.name == DesktopMediaCapturePermission.bridgeName {
            let owner = documentGeneration
            mediaPermission.handleMessage(message.body, owner: owner,
                trusted: DesktopMediaCapturePermission.trusted(origin: message.frameInfo.securityOrigin,
                                                              frame: message.frameInfo, appURL: url),
                isCurrent: { [weak self, weak view = message.webView] in
                    guard let self, let view else { return false }
                    return !self.disposed && !self.closePending && view === self.webView && self.documentGeneration == owner
                }, reply: replyHandler)
            return
        }
        guard message.name == "personastackChatWindow", ChatWindowManager.trusted(message, base: url),
              let command = ChatWindowCommand.parse(message.body, main: false) else {
            replyHandler(nil, "Invalid chat window request."); return
        }
        apply(command)
        replyHandler(["ok": true, "collapsed": collapsed, "pinned": window.level == .floating], nil)
    }

    func apply(_ command: ChatWindowCommand) {
        if command == .close { dispose(); return }
        guard !disposed, !closePending else { return }
        switch command {
        case .minimize: window.miniaturize(nil)
        case .collapse: resize(collapsed: true)
        case .expand: resize(collapsed: false)
        case .pin: presentation.togglePin()
        case .settings:
            if let destination = ChatWindowCommand.settingsURL(popoutURL: url) {
                navigateMainWindow(destination)
            }
        case .drag(let dx, let dy):
            guard presentation.canCollapse else { return }
            let origin = window.frame.origin
            window.setFrameOrigin(NSPoint(x: origin.x + dx, y: origin.y - dy))
        default: return
        }
    }

    private func requestCollapse() {
        guard !disposed, !closePending, !collapsed, presentation.canCollapse else { return }
        let owner = documentGeneration
        // The page must have an avatar ready to restore the window before we shrink it.
        webView.evaluateJavaScript("typeof window.personastackCollapseChat === 'function' && (window.personastackCollapseChat(), true)") { [weak self] result, _ in
            guard let self, result as? Bool != true, !self.disposed, !self.closePending,
                  owner == self.documentGeneration, self.window.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = "Collapse Chat is unavailable"
            alert.informativeText = "Wait for chat to load and try again. If the problem continues, reopen chat or check that your PersonaStack server supports Collapse Chat."
            alert.beginSheetModal(for: self.window, completionHandler: nil)
        }
    }

    private func resize(collapsed next: Bool) {
        guard next != collapsed, presentation.canCollapse else { return }
        let frame = window.frame
        if next { expandedSize = frame.size }
        collapsed = next
        downloads.isCollapsed = next
        webView.collapsed = next
        // Fence all intermediate toolbar/style frame notifications before resizing.
        if next { presentation.setCollapsed(true) }
        window.minSize = next ? NSSize(width: 72, height: 72) : NSSize(width: 340, height: 396)
        window.styleMask = next ? [.borderless] : [.titled, .closable, .miniaturizable, .resizable]
        window.isOpaque = !next
        window.backgroundColor = next ? .clear : PopoutWindowPresentation.backgroundColor
        window.hasShadow = !next
        if !next { presentation.setCollapsed(false) }
        let size = next ? NSSize(width: 72, height: 72) : expandedSize
        var rect = NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
        rect = PopoutGeometryStore.clamp(rect, screens: NSScreen.screens.map(\.visibleFrame), minimum: window.minSize)
        window.setFrame(rect, display: true)
        if next { window.makeFirstResponder(webView) }
        presentation.finishResize()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { presentation.fullscreenTransitionFailed() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { presentation.fullscreenTransitionFailed() }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard webView === self.webView, let destination = action.request.url else { return .cancel }
        if action.targetFrame?.isMainFrame == false {
            guard !disposed, !collapsed, !action.shouldPerformDownload, webView.url == url,
                  previews.allowsFrame(destination, source: action.sourceFrame.request.url,
                                       fromMain: action.sourceFrame.isMainFrame, app: url) else { return .cancel }
            return .allow
        }
        return navigationPolicy(for: destination, userActivated: action.navigationType == .linkActivated,
                                mainFrame: action.targetFrame?.isMainFrame == true,
                                sourceIsMainFrame: action.sourceFrame.isMainFrame,
                                downloadRequested: action.shouldPerformDownload)
    }

    func navigationPolicy(for destination: URL, userActivated: Bool, mainFrame: Bool,
                          sourceIsMainFrame: Bool = true, downloadRequested: Bool = false,
                          openExternalURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) -> WKNavigationActionPolicy {
        guard !disposed else { return .cancel }
        // The app's first load has a main-frame target but no source document yet.
        // Consume that exception before any hosted content can create child frames.
        if awaitingInitialPage, mainFrame, destination == url, !downloadRequested, !userActivated {
            awaitingInitialPage = false
            return .allow
        }
        guard sourceIsMainFrame else { return .cancel }
        if destination.path.hasPrefix("/user/personas/chat/preview/"), NavigationPolicy.keepsInApp(destination, appURL: url) {
            if downloadRequested && ChatPreviewPolicy.selection(destination, route: "content", app: url) { return .download }
            if userActivated && ChatPreviewPolicy.selection(destination, route: "view", app: url) { openExternalURL(destination) }
            return .cancel
        }
        if NavigationPolicy.shouldDownload(destination, requested: downloadRequested, appURL: url) { return .download }
        if destination == url && mainFrame { return .allow }
        guard userActivated else {
            // Includes a session-expiry redirect. Never display a login page over a stale transcript.
            if mainFrame { dispose() }
            return .cancel
        }
        // The chat header requests a new window, so the target frame can be nil.
        if destination.path == "/user/stacks/settings", NavigationPolicy.keepsInApp(destination, appURL: url) {
            guard let items = URLComponents(url: destination, resolvingAgainstBaseURL: false)?.queryItems else { return .cancel }
            let ids = items.filter { $0.name == "stack_id" }
            guard ids.count == 1, let id = ids[0].value, StackWindowCommand.validStackID(id) else { return .cancel }
            navigateMainWindow(destination)
        } else if NavigationPolicy.canOpenExternally(destination) {
            openExternalURL(destination)
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        mediaPermission.cancel(owner: documentGeneration)
        documentGeneration = UUID()
        previews = ChatPreviewPolicy()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // A new document boots expanded and cannot restore the previous document's avatar.
        if webView === self.webView && collapsed { apply(.expand) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { dispose() }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        let owner = documentGeneration
        mediaPermission.decide(origin: origin, frame: frame, type: type, appURL: url,
            owner: owner, isCurrent: { [weak self, weak webView] in
                guard let self, let webView else { return false }
                return !self.disposed && !self.closePending && webView === self.webView && self.documentGeneration == owner
            }, completion: decisionHandler)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        guard !disposed, frame.isMainFrame, webView === self.webView else { completionHandler(nil); return }
        WindowPresentation.presentUploadPanel(for: webView, parameters: parameters, completionHandler: completionHandler)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = downloads }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = downloads }
}

/// Public layer clipping avoids WebKit's private drawsBackground setting.
@MainActor
final class ChatWebView: WKWebView {
    var collapsed = false { didSet { needsLayout = true } }
    override func layout() {
        super.layout()
        wantsLayer = true
        if collapsed {
            let mask = CAShapeLayer()
            mask.path = CGPath(ellipseIn: bounds.insetBy(dx: 4, dy: 4), transform: nil)
            layer?.mask = mask
        } else {
            layer?.mask = nil
        }
    }
}
