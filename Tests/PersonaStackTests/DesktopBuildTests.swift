import Foundation
import PersonaStackCore
import Testing
import WebKit
@testable import PersonaStack

struct DesktopBuildTests {
    @Test func eachVariantRetainsItsOwnServerChoice() throws {
        let live = try #require(DesktopBuild(rawValue: "ai.personastack.desktop"))
        let dev = try #require(DesktopBuild(rawValue: "ai.personastack.desktop.dev"))
        #expect(live.supportDirectory.lastPathComponent == "PersonaStack")
        #expect(live.supportDirectory != dev.supportDirectory)
        let prefix = UUID().uuidString
        let productionDefaults = try #require(UserDefaults(suiteName: prefix + live.rawValue))
        let devDefaults = try #require(UserDefaults(suiteName: prefix + dev.rawValue))
        defer {
            productionDefaults.removePersistentDomain(forName: prefix + live.rawValue)
            devDefaults.removePersistentDomain(forName: prefix + dev.rawValue)
        }
        func reopen(_ build: DesktopBuild, _ defaults: UserDefaults) throws -> DesktopEnvironmentConfiguration {
            try DesktopEnvironmentConfigurationStore(preferences: defaults)
                .current(fallbackAppURL: build.profile.appPageURL)
        }
        #expect(try reopen(live, productionDefaults) == .production)
        #expect(try reopen(dev, devDefaults) == .lan)
        try DesktopEnvironmentConfigurationStore(preferences: devDefaults).save(.production)
        #expect(try reopen(dev, devDefaults) == .production)
        #expect(!devDefaults.bool(forKey: DesktopControlPreferenceKeys.relayEnabled(.production)))
        try DesktopEnvironmentConfigurationStore(preferences: productionDefaults).save(.lan)
        #expect(try reopen(live, productionDefaults) == .lan)
        #expect(try reopen(dev, devDefaults) == .production)
    }

    @MainActor @Test func bothBuildsExposeNativeSetupBridges() async throws {
        for build in [DesktopBuild.dev, .production] {
            let host = MainWebViewHost(appURL: build.profile.appPageURL, loadPage: false,
                                       requestNotifications: false, build: build)
            defer { host.retire() }
            let exposed = try await host.webView.evaluateJavaScript(
                """
                ["personastackDesktopControl", "personastackIMessage", "personastackLocalCluster",
                 "personastackAgentBridge", "personastackLocalSession", "personastackSkills"]
                    .every(name => Boolean(window.webkit?.messageHandlers?.[name]))
                """) as? Bool
            #expect(exposed == true)
        }
    }

    @MainActor @Test func separatePersistentSessions() async throws {
        let dev = DesktopWebSession.store(for: .dev)
        #expect(dev.isPersistent)
        #expect(dev.identifier != nil)
        #expect(dev.identifier == DesktopWebSession.store(for: .dev).identifier)
        let live = DesktopWebSession.store(for: .production)
        #expect(live === WKWebsiteDataStore.default())

        let name = UUID().uuidString
        func cookie(_ value: String) throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [
                .domain: "session.example.invalid", .path: "/", .name: name, .value: value
            ]))
        }
        let liveCookie = try cookie("live")
        let devCookie = try cookie("dev")
        await live.httpCookieStore.setCookie(liveCookie)
        await dev.httpCookieStore.setCookie(devCookie)
        await dev.httpCookieStore.delete(devCookie)
        let remaining = await live.httpCookieStore.allCookies().first { $0.name == name }?.value
        await live.httpCookieStore.delete(liveCookie)
        #expect(remaining == "live")
    }
}
