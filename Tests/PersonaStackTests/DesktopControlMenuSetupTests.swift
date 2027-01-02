import AppKit
import Testing
import WebKit
@testable import PersonaStack

@MainActor
struct DesktopControlMenuSetupTests {
    private let target = URL(string: "https://example.invalid:8443/user/desktop-control")!

    // Exercise the same WebKit handoff as the menu against a local, inert page.
    private func makeHost(landingURL: URL? = nil) -> MainWebViewHost {
        _ = NSApplication.shared
        let coordinator = PersonaStackWebView.Coordinator(appURL: target, notificationCoordinator: nil,
            loadRequest: { view, request in
                view.loadHTMLString("""
                    <button data-desktop-control-refresh aria-busy="true">Refreshing…</button>
                    <button hidden disabled data-desktop-control-add aria-controls="desktop-control-setup-modal">Add this Computer</button>
                    <div id="desktop-control-setup-modal"><input id="draft"></div>
                    <script>
                    let opens = 0;
                    const add = document.querySelector('[data-desktop-control-add]');
                    const modal = document.querySelector('#desktop-control-setup-modal');
                    add.onclick = () => { opens++; modal.classList.add('show'); };
                    function ready() {
                        add.hidden = add.disabled = false;
                        document.querySelector('[data-desktop-control-refresh]').removeAttribute('aria-busy');
                    }
                    </script>
                    """, baseURL: landingURL ?? request.url)
            }, cancelPermissionVerification: {}, openExternalURL: { _ in Issue.record("Unexpected external navigation") })
        return MainWebViewHost(appURL: target, loadPage: false, requestNotifications: false, coordinator: coordinator)
    }

    private func waitForPage(_ view: WKWebView) async throws {
        for _ in 0..<100 {
            if !view.isLoading, (try? await view.evaluateJavaScript("typeof ready === 'function'")) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        Issue.record("Desktop Control fixture never loaded")
    }

    @Test func enableWaitsForLocalStatusAndReusesOpenDraft() async throws {
        let host = makeHost()
        defer { host.retire() }
        let view = host.webView
        host.openDesktopFlow(path: target.path, query: [:])
        try await waitForPage(view)
        #expect(try await view.evaluateJavaScript("opens") as? Int == 0)
        _ = try await view.evaluateJavaScript("ready()")
        #expect(try await view.evaluateJavaScript("opens") as? Int == 1)
        _ = try await view.evaluateJavaScript("document.querySelector('#draft').value = 'unfinished'")
        host.openDesktopFlow(path: target.path, query: [:])
        #expect(!view.isLoading)
        #expect(try await view.evaluateJavaScript("opens") as? Int == 1)
        #expect(try await view.evaluateJavaScript("document.querySelector('#draft').value") as? String == "unfinished")
        _ = try await view.evaluateJavaScript("modal.classList.remove('show')")
        host.openDesktopFlow(path: target.path, query: [:])
        #expect(try await view.evaluateJavaScript("opens") as? Int == 2)
    }

    @Test func setupRejectsOtherOriginsBeforeLoading() {
        let host = makeHost()
        defer { host.retire() }
        host.coordinator.openDesktopControlSetup(at: URL(string: "https://other.invalid/user/desktop-control")!)
        #expect(!host.webView.isLoading)
        #expect(host.webView.url == nil)
    }

    @Test func redirectsAndLeavingThePageCancelPendingSetup() async throws {
        for landing in [URL(string: "/user/personas", relativeTo: target)!.absoluteURL,
                        target.appending(queryItems: [URLQueryItem(name: "resume_setup", value: "1")]), target] {
            let host = makeHost(landingURL: landing)
            defer { host.retire() }
            let view = host.webView
            host.openDesktopFlow(path: target.path, query: [:])
            try await waitForPage(view)
            #expect(view.url == landing)
            if landing == target {
                _ = try await view.evaluateJavaScript("window.dispatchEvent(new Event('pagehide'))")
            }
            _ = try await view.evaluateJavaScript("ready()")
            #expect(try await view.evaluateJavaScript("opens") as? Int == 0)
        }
    }

    @Test func ordinaryVisitsAndRecoveryStayPassive() async throws {
        let host = makeHost()
        defer { host.retire() }
        let view = host.webView
        host.navigate(to: target)
        try await waitForPage(view)
        _ = try await view.evaluateJavaScript("ready()")
        #expect(try await view.evaluateJavaScript("opens") as? Int == 0)
        for state in ["add.disabled = true", "add.hidden = true", "add.dataset.resumeSetup = 'true'", "add.textContent = 'Check Again'"] {
            _ = try await view.evaluateJavaScript("ready(); delete add.dataset.resumeSetup; " + state)
            host.openDesktopFlow(path: target.path, query: [:])
            #expect(try await view.evaluateJavaScript("opens") as? Int == 0)
        }
    }
}
