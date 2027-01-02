import AppKit
import Testing
import WebKit
@testable import PersonaStack

@MainActor
struct ChatPreviewTests {
    private let page = URL(string: "https://app.example/user/personas/chat/desktop-popout?persona_id=p")!
    private func selection(_ route: String, persona: String = "p") -> URL {
        URL(string: "https://app.example/user/personas/chat/preview/\(route)?persona_id=\(persona)&session_id=s&preview_id=a&revision=2")!
    }

    @Test func onlyTheAuthenticatedWrapperGrantsItsOwnSite() throws {
        var policy = ChatPreviewPolicy()
        let wrapper = selection("website")
        let site = URL(string: "https://site.example/play")!
        #expect(policy.allowsFrame(wrapper, source: page, fromMain: true, app: page))
        #expect(!policy.allowsFrame(selection("website", persona: "other"), source: page, fromMain: true, app: page))
        #expect(!policy.allowsFrame(site, source: wrapper, fromMain: false, app: page))
        let response = try #require(HTTPURLResponse(url: wrapper, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Security-Policy": "default-src 'none'; frame-ancestors 'self'; frame-src https://site.example"]))
        let valid = policy.observe(response, app: page)
        #expect(valid)
        #expect(policy.allowsFrame(site, source: wrapper, fromMain: false, app: page))
        #expect(!policy.allowsFrame(site, source: site, fromMain: false, app: page))
        #expect(!policy.allowsFrame(site, source: page, fromMain: true, app: page))
        #expect(!policy.allowsFrame(URL(string: "https://site.example:455/play")!, source: wrapper, fromMain: false, app: page))
        let failed = try #require(HTTPURLResponse(url: wrapper, statusCode: 403, httpVersion: nil, headerFields: nil))
        let denied = policy.observe(failed, app: page)
        #expect(!denied)
        #expect(!policy.allowsFrame(site, source: wrapper, fromMain: false, app: page))
        let game = URL(string: "https://app.example/chat/preview/game#1-2-3-4")!
        let child = URL(string: "about:srcdoc")!
        #expect(policy.allowsFrame(game, source: page, fromMain: true, app: page))
        #expect(policy.allowsFrame(child, source: game, fromMain: false, app: page))
        #expect(!policy.allowsFrame(child, source: wrapper, fromMain: false, app: page))
        #expect(!policy.allowsFrame(site, source: game, fromMain: false, app: page))
    }

    @Test func externalOpensAndDownloadsStayWithTheMainDocument() throws {
        _ = NSApplication.shared
        let preferences = PopoutTestPreferences()
        let chat = PersonaChatWindow(url: page, loadPage: false, defaults: preferences.defaults) {}
        defer { chat.dispose() }
        var opened: [URL] = []
        func click(_ url: URL, child: Bool = false, download: Bool = false) -> WKNavigationActionPolicy {
            chat.navigationPolicy(for: url, userActivated: true, mainFrame: false, sourceIsMainFrame: !child,
                                  downloadRequested: download, openExternalURL: { opened.append($0) })
        }
        let view = selection("view")
        #expect(click(view) == .cancel)
        #expect(click(view, child: true) == .cancel)
        #expect(click(selection("view", persona: "other")) == .cancel)
        #expect(click(URL(string: view.absoluteString + "&revision=3")!) == .cancel)
        #expect(opened == [view])
        let content = selection("content")
        #expect(click(content, download: true) == .download)
        #expect(click(content, child: true, download: true) == .cancel)
        let downloads = PopoutDownloads(webView: chat.webView, appURL: page, directory: FileManager.default.temporaryDirectory)
        func save(_ url: URL, status: Int = 200, disposition: String = "attachment") -> URL? {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Disposition": disposition])!
            return downloads.destination(for: ObjectIdentifier(chat), response: response, originalURL: content,
                                         suggestedFilename: "preview.txt")
        }
        #expect(save(page) == nil)
        #expect(save(content, status: 410) == nil)
        #expect(save(content, disposition: "inline") == nil)
        #expect(save(content) != nil)
    }

    @Test func nativeHandlersAreInvisibleToChildDocuments() async throws {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        let handler = PreviewReply()
        ChatWindowBridge.install(in: config.userContentController, handler: handler)
        let view = WKWebView(frame: .zero, configuration: config)
        view.loadHTMLString("""
            <script>
              window.addEventListener("message", e => window.childIsolated = e.data);
              window.webkit.messageHandlers.personastackChatWindow.postMessage({action:'pin'})
                .then(reply => window.received = reply.ok);
            </script>
            <iframe sandbox="allow-scripts" srcdoc="<script>
              parent.postMessage(!window.webkit?.messageHandlers &amp;&amp; !window.personastackPreviewIsolation, '*');
            </script>"></iframe>
            """, baseURL: nil)
        for _ in 0..<100 {
            let result = try? await view.evaluateJavaScript("window.personastackPreviewIsolation === 1 && !!window.received && !!window.childIsolated")
            if result as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("The main chat must receive native replies and its sandboxed preview must have no handlers.")
    }
}

@MainActor
private final class PreviewReply: NSObject, WKScriptMessageHandlerWithReply {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        replyHandler(["ok": message.frameInfo.isMainFrame], nil)
    }
}
