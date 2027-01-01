import AppKit
import PersonaStackCore
import Testing
import WebKit
@testable import PersonaStack

struct ChatStackNavigationTests {
    @MainActor @Test func initialChatLoadDoesNotRequireAnExistingMainDocument() {
        _ = NSApplication.shared
        let preferences = PopoutTestPreferences()
        let page = URL(string: "https://example.invalid/user/personas/chat/desktop-popout?persona_id=p")!
        let other = URL(string: "https://example.invalid/user/personas/chat/desktop-popout?persona_id=q")!
        let chat = PersonaChatWindow(url: page, loadPage: false, defaults: preferences.defaults) {}
        defer { chat.dispose() }
        @MainActor func withoutMainSource(_ target: URL, main: Bool = true, click: Bool = false,
                                         download: Bool = false) -> WKNavigationActionPolicy {
            chat.navigationPolicy(for: target, userActivated: click, mainFrame: main,
                                  sourceIsMainFrame: false, downloadRequested: download)
        }
        #expect(withoutMainSource(other) == .cancel)
        #expect(withoutMainSource(page, main: false) == .cancel)
        #expect(withoutMainSource(page, click: true) == .cancel)
        #expect(withoutMainSource(page, download: true) == .cancel)
        #expect(withoutMainSource(page) == .allow)
        #expect(withoutMainSource(page) == .cancel)
        #expect(chat.navigationPolicy(for: page, userActivated: false, mainFrame: true) == .allow)
    }

    @MainActor @Test func stackLinksReopenTheMainWindowWithoutReplacingChat() throws {
        _ = NSApplication.shared
        let preferences = PopoutTestPreferences()
        let manager = ChatWindowManager(loadPages: false, defaults: preferences.defaults, presentWindows: false)
        defer { manager.invalidateSession() }
        var destinations: [URL] = []
        var reopens = 0
        let delegate = PersonaStackTerminationDelegate(shutdown: { true }, terminate: { _ in }, timeout: .seconds(1),
            navigateMainWindow: { destinations.append($0) }, registrationService: isolatedLoginRegistrationService())
        manager.navigateMainWindow = { delegate.openMainPage($0) }
        manager.apply(.open("p-1", "account-a"), base: URL(string: "https://example.invalid:444")!)
        let chat = try #require(manager.chat(for: "p-1"))
        let view = chat.webView
        let frame = chat.window.frame
        chat.apply(.pin)
        let stack = URL(string: "https://example.invalid:444/user/stacks/settings?stack_id=s-1")!
        var external: [URL] = []
        for mainFrame in [false, true] {
            let policy = chat.navigationPolicy(for: stack, userActivated: true, mainFrame: mainFrame,
                                               openExternalURL: { external.append($0) })
            #expect(policy == .cancel)
            if !mainFrame {
                #expect(destinations.isEmpty)
                delegate.installMainWindowReopener { reopens += 1 }
            }
            #expect(manager.chat(for: "p-1") === chat)
            #expect(chat.webView === view && chat.window.frame == frame && chat.window.level == .floating)
        }
        manager.invalidateSession()
        let stale = chat.navigationPolicy(for: stack, userActivated: true, mainFrame: false,
                                          openExternalURL: { external.append($0) })
        #expect(stale == .cancel)
        #expect(reopens == 2 && destinations == [stack, stack])
        #expect(external.isEmpty)
    }

    @MainActor @Test func stackLinksRespectOriginDownloadAndSessionBoundaries() {
        _ = NSApplication.shared
        let preferences = PopoutTestPreferences()
        let page = URL(string: "https://example.invalid:444/user/personas/chat/desktop-popout?persona_id=p")!
        let stack = URL(string: "https://example.invalid:444/user/stacks/settings?stack_id=s")!
        var internalLinks: [URL] = []
        var external: [URL] = []
        var closes = 0
        let chat = PersonaChatWindow(url: page, loadPage: false, defaults: preferences.defaults,
                                     navigateMainWindow: { internalLinks.append($0) }) { closes += 1 }
        defer { chat.dispose() }
        @MainActor func click(_ link: URL, fromMain: Bool = true, download: Bool = false) -> WKNavigationActionPolicy {
            chat.navigationPolicy(for: link, userActivated: true, mainFrame: false,
                                  sourceIsMainFrame: fromMain, downloadRequested: download,
                                  openExternalURL: { external.append($0) })
        }
        #expect(chat.navigationPolicy(for: page, userActivated: false, mainFrame: true) == .allow)
        #expect(click(stack, fromMain: false) == .cancel)
        #expect(click(stack, download: true) == .download)
        for raw in ["https://user@example.invalid:444/user/stacks/settings?stack_id=s",
                    "https://example.invalid:444/user/stacks/settings?stack_id=s&stack_id=t",
                    "https://example.invalid:444/user/stacks/settings?stack_id=%2F",
                    "file:///tmp/report"] {
            #expect(click(URL(string: raw)!) == .cancel)
        }
        #expect(external.isEmpty)
        for raw in ["https://example.invalid:445/user/stacks/settings?stack_id=s",
                    "http://example.invalid:444/user/stacks/settings?stack_id=s",
                    "https://example.invalid:444/help", "mailto:support@example.invalid"] {
            let link = URL(string: raw)!
            #expect(click(link) == .cancel)
            #expect(external.last == link)
        }
        #expect(closes == 0 && external.count == 4)
        #expect(chat.navigationPolicy(for: stack, userActivated: false, mainFrame: true) == .cancel)
        #expect(closes == 1 && internalLinks.isEmpty)
    }
}
