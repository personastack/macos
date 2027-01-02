import Foundation
import Testing
import UserNotifications
import WebKit
@testable import PersonaStack

@MainActor
struct StackMentionNotificationTests {
    private let first = String(repeating: "a", count: 64)
    private let second = String(repeating: "2", count: 64)

    private func event(_ reference: String) -> [String: String] {
        ["version": "1", "event": "stack_stream_mention", "workspace_id": "ws_b",
         "stack_id": "team-1", "account_id": "account_1", "mention_ref": reference]
    }

    @Test func backgroundMentionsOpenIndependentlyAfterRelaunch() throws {
        let appURL = try #require(URL(string: "https://my.personastack.ai/user/personas?old=1#old"))
        var requests: [UNNotificationRequest] = []
        let receiver = PersonaStackWebView.Coordinator(appURL: appURL, notificationCoordinator: nil,
            scheduleNotification: { requests.append($0) }, concernNotificationsEnabled: { true })
        for ref in [first, first, second] {
            receiver.handleMentionMessage(isMainFrame: true, body: event(ref), origin: appURL)
        }
        try #require(requests.count == 2)
        #expect(requests[0].identifier != requests[1].identifier)
        #expect(requests[0].content.body == "You were mentioned in a Stack Stream.")
        #expect(requests[0].content.userInfo.count == 5)
        var destinations: [URL] = []
        let delegate = PersonaStackTerminationDelegate(shutdown: { true }, terminate: { _ in }, timeout: .seconds(1),
            navigateMainWindow: { destinations.append($0) }, registrationService: isolatedLoginRegistrationService())
        let notifications = DesktopNotificationCoordinator()
        notifications.installNotificationNavigation { delegate.openMainPage($0) }
        func click(_ request: UNNotificationRequest) {
            notifications.handleResponse(requestIdentifier: request.identifier, actionIdentifier: UNNotificationDefaultActionIdentifier,
                                         userInfo: request.content.userInfo, appURL: appURL)
        }
        click(requests[1])
        #expect(destinations.isEmpty)
        delegate.installMainWindowReopener {}
        click(requests[0])
        let base = "https://my.personastack.ai/user/stacks/settings?stack_id=team-1&workspace_id=ws_b&account_id=account_1&mention_ref="
        #expect(destinations.map(\.absoluteString) == [base + second, base + first])
    }

    @Test func foregroundPreferenceFollowsSettingsAcrossNavigation() throws {
        let url = try #require(URL(string: "https://my.personastack.ai/user/personas"))
        var enabled = false
        let receiver = PersonaStackWebView.Coordinator(appURL: url, notificationCoordinator: nil,
            concernNotificationsEnabled: { enabled })
        let host = MainWebViewHost(appURL: url, loadPage: false, requestNotifications: false, coordinator: receiver)
        defer { host.retire() }
        let controller = host.webView.configuration.userContentController
        let initial = controller.userScripts.count
        for setting in [false, true, false] {
            enabled = setting
            receiver.refreshMentionPreference()
            let scripts = controller.userScripts.filter { $0.source.contains("window.personastackMentionEnabled") }
            try #require(scripts.count == 1)
            #expect(scripts[0].source.contains("window.personastackMentionEnabled = \(setting);"))
            #expect(scripts[0].isForMainFrameOnly)
            #expect(scripts[0].injectionTime == .atDocumentStart)
            #expect(controller.userScripts.count == initial)
        }
    }

    @Test func rejectUntrustedMessagesAndStaleOrAlteredActions() throws {
        let url = try #require(URL(string: "https://my.personastack.ai"))
        let other = try #require(URL(string: "https://my.personastack.ai:444"))
        var requests: [UNNotificationRequest] = []
        var enabled = false
        let receiver = PersonaStackWebView.Coordinator(appURL: url, notificationCoordinator: nil,
            scheduleNotification: { requests.append($0) }, concernNotificationsEnabled: { enabled })
        receiver.handleMentionMessage(isMainFrame: true, body: event(first), origin: url)
        enabled = true
        receiver.handleMentionMessage(isMainFrame: false, body: event(first), origin: url)
        receiver.handleMentionMessage(isMainFrame: true, body: event(first), origin: other)
        for (key, value) in [("event", "created"), ("version", "2"), ("workspace_id", ""), ("stack_id", "../"),
                             ("account_id", "a/b"), ("url", "https://example.org"), ("mention_ref", first.uppercased()),
                             ("mention_ref", "bad")] {
            var invalid = event(first)
            invalid[key] = value
            receiver.handleMentionMessage(isMainFrame: true, body: invalid, origin: url)
        }
        #expect(requests.isEmpty)
        receiver.handleMentionMessage(isMainFrame: true, body: event(first), origin: url)
        let request = try #require(requests.first)
        let notifications = DesktopNotificationCoordinator()
        notifications.installNotificationNavigation { _ in Issue.record("Unexpected mention navigation") }
        notifications.handleResponse(requestIdentifier: request.identifier, actionIdentifier: UNNotificationDismissActionIdentifier,
                                     userInfo: request.content.userInfo, appURL: url)
        notifications.handleResponse(requestIdentifier: request.identifier, actionIdentifier: UNNotificationDefaultActionIdentifier,
                                     userInfo: request.content.userInfo, appURL: other)
        var altered = request.content.userInfo
        altered["mention_ref"] = second
        notifications.handleResponse(requestIdentifier: request.identifier, actionIdentifier: UNNotificationDefaultActionIdentifier,
                                     userInfo: altered, appURL: url)
    }
}
