import Foundation
import PersonaStackCore
import UserNotifications

/// Startup and the permission checklist share one pending OS approval request.
@MainActor
final class DesktopNotificationAuthorization {
    private let settings: () async -> UNAuthorizationStatus
    private let request: (UNAuthorizationOptions) async throws -> Bool
    private var pending: Task<Bool, Error>?

    init(settings: @escaping () async -> UNAuthorizationStatus = {
        await DesktopNotificationCoordinator.center?.notificationSettings().authorizationStatus ?? .denied
    }, request: @escaping (UNAuthorizationOptions) async throws -> Bool = { options in
        try await DesktopNotificationCoordinator.center?.requestAuthorization(options: options) ?? false
    }) {
        self.settings = settings
        self.request = request
    }

    func requestIfNeeded(explicit: Bool = false) async throws -> Bool {
        if let pending { return try await pending.value }
        let status = explicit ? UNAuthorizationStatus.notDetermined : await settings()
        // Another caller may have started approval during the settings read.
        // Only an actual approval request is shared with explicit Setup.
        if let pending { return try await pending.value }
        switch status {
        case .notDetermined: break
        case .authorized, .provisional, .ephemeral: return true
        case .denied: return false
        @unknown default: return false
        }
        let operation = Task { [request] in try await request([.alert, .sound]) }
        pending = operation
        defer { pending = nil }
        return try await operation.value
    }
}

@MainActor
final class DesktopNotificationCoordinator: NSObject, UNUserNotificationCenterDelegate {
    static let shared = DesktopNotificationCoordinator()

    enum UpdateAction: Equatable {
        case download
        case restart
    }

    // UNUserNotificationCenter.current() raises an Objective-C exception in an
    // unpackaged executable. Developer launches can still use the rest of the app.
    nonisolated static var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return .current()
    }

    private let authorization = DesktopNotificationAuthorization()
    private let availableCategory = "PERSONASTACK_DESKTOP_UPDATE_AVAILABLE"
    private let readyCategory = "PERSONASTACK_DESKTOP_UPDATE_READY"
    private var openNotification: (@MainActor (URL) -> Void)?

    override init() {
        super.init()
    }

    func installNotificationNavigation(_ action: @escaping @MainActor (URL) -> Void) {
        openNotification = action
    }

    func install() {
        guard let center = Self.center else { return }
        center.delegate = self
        let download = UNNotificationAction(identifier: "PERSONASTACK_DOWNLOAD_UPDATE", title: "Download Update…", options: [.foreground])
        let restart = UNNotificationAction(identifier: "PERSONASTACK_RESTART_UPDATE", title: "Restart to Update", options: [.foreground])
        let later = UNNotificationAction(identifier: "PERSONASTACK_LATER", title: "Later")
        center.setNotificationCategories([
            UNNotificationCategory(identifier: availableCategory, actions: [download, later], intentIdentifiers: []),
            UNNotificationCategory(identifier: readyCategory, actions: [restart, later], intentIdentifiers: [])
        ])
    }

    func requestAuthorization() {
        Task { _ = try? await requestAuthorizationIfNeeded() }
    }

    func requestAuthorizationIfNeeded() async throws -> Bool {
        try await authorization.requestIfNeeded()
    }

    func requestAuthorizationForSetup() async throws -> Bool {
        try await authorization.requestIfNeeded(explicit: true)
    }

    func verifyPermissionDelivery() async throws -> Bool {
        guard let center = Self.center else { return false }
        let content = UNMutableNotificationContent()
        content.title = "PersonaStack"
        content.body = "Notifications are working on this Mac."
        let request = UNNotificationRequest(identifier: "personastack-permission-test-\(UUID().uuidString)", content: content, trigger: nil)
        defer { center.removeDeliveredNotifications(withIdentifiers: [request.identifier]) }
        return try await Self.probePermissionDelivery(
            request: request,
            submit: { [center] request in try await center.add(request) },
            deliveredIDs: { [center] in await center.deliveredNotifications().map(\.request.identifier) }
        )
    }

    static func probePermissionDelivery(
        request: UNNotificationRequest,
        submit: @MainActor (UNNotificationRequest) async throws -> Void,
        deliveredIDs: @MainActor () async -> [String],
        wait: @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(200)) }
    ) async throws -> Bool {
        try Task.checkCancellation()
        try await submit(request)
        for _ in 0..<10 {
            try Task.checkCancellation()
            if await deliveredIDs().contains(request.identifier) { return true }
            try await wait()
        }
        return false
    }

    func postUpdateAvailable(version: String) {
        let content = UNMutableNotificationContent()
        content.title = "PersonaStack update available"
        content.body = "Version \(version) is ready to download."
        content.categoryIdentifier = availableCategory
        let request = UNNotificationRequest(
            identifier: "personastack-update-available-\(version)",
            content: content,
            trigger: nil
        )
        Self.center?.add(request)
    }

    func postUpdateReady(version: String) {
        let content = UNMutableNotificationContent()
        content.title = "PersonaStack update ready"
        content.body = "Restarting closes PersonaStack windows and stops Desktop Control tasks. Choose Restart to Update to install version \(version)."
        content.categoryIdentifier = readyCategory
        let request = UNNotificationRequest(
            identifier: "personastack-update-ready-\(version)",
            content: content,
            trigger: nil
        )
        Self.center?.add(request)
    }

    func clearUpdateNotifications(version: String) {
        clearAvailableNotification(version: version)
        clearReadyNotification(version: version)
    }

    func clearAvailableNotification(version: String) {
        clearNotification(identifier: "personastack-update-available-\(version)")
    }

    func clearReadyNotification(version: String) {
        clearNotification(identifier: "personastack-update-ready-\(version)")
    }

    private func clearNotification(identifier: String) {
        Self.center?.removePendingNotificationRequests(withIdentifiers: [identifier])
        Self.center?.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let requestIdentifier = response.notification.request.identifier
        let actionIdentifier = response.actionIdentifier
        let userInfo = response.notification.request.content.userInfo as? [String: String]
        await MainActor.run {
            handleResponse(requestIdentifier: requestIdentifier, actionIdentifier: actionIdentifier,
                           userInfo: userInfo ?? [:], appURL: MainWebViewHost.shared.coordinator.appURL)
        }
    }

    func handleResponse(requestIdentifier: String, actionIdentifier: String,
                        userInfo: [AnyHashable: Any], appURL: URL) {
        switch Self.updateAction(requestIdentifier: requestIdentifier, actionIdentifier: actionIdentifier) {
        case .download: DesktopUpdater.shared.downloadLatestUpdate()
        case .restart: DesktopUpdater.shared.restartToInstall()
        case nil:
            guard actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
            let destination = requestIdentifier.hasPrefix("personastack-concern-")
                ? NotificationBridge.concernDestination(userInfo, appURL: appURL)
                : NotificationBridge.Mention.destination(identifier: requestIdentifier, info: userInfo, appURL: appURL)
            if let destination { openNotification?(destination) }
        }
    }

    static func updateAction(requestIdentifier: String, actionIdentifier: String) -> UpdateAction? {
        let isDefault = actionIdentifier == UNNotificationDefaultActionIdentifier
        if requestIdentifier.hasPrefix("personastack-update-ready-") {
            return isDefault || actionIdentifier == "PERSONASTACK_RESTART_UPDATE" ? .restart : nil
        }
        if requestIdentifier.hasPrefix("personastack-update-available-") {
            return isDefault || actionIdentifier == "PERSONASTACK_DOWNLOAD_UPDATE" ? .download : nil
        }
        return nil
    }
}
