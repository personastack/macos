import AppKit
import Combine
import Foundation
import PersonaStackCore
import Sparkle
import SwiftUI

enum ScheduledUpdateStage: Sendable {
    case notDownloaded
    case downloaded
    case installing
}

@MainActor
protocol DesktopUpdateClient: AnyObject {
    var canCheckForUpdates: Bool { get }
    var checkReadinessChanged: (@MainActor () -> Void)? { get set }
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    func start() throws
    func checkForUpdates()
}

@MainActor
private final class SparkleUpdateClient: DesktopUpdateClient {
    private let updater: SPUUpdater
    private var checkReadinessObservation: NSKeyValueObservation?
    var checkReadinessChanged: (@MainActor () -> Void)?

    init(hostBundle: Bundle, userDriver: SPUStandardUserDriver, delegate: SPUUpdaterDelegate) {
        updater = SPUUpdater(hostBundle: hostBundle, applicationBundle: hostBundle, userDriver: userDriver, delegate: delegate)
        checkReadinessObservation = updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, _ in
            // Sparkle can publish readiness before finishing the current cycle.
            Task { @MainActor in self?.checkReadinessChanged?() }
        }
    }

    var canCheckForUpdates: Bool { updater.canCheckForUpdates }
    var automaticallyChecksForUpdates: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }
    var automaticallyDownloadsUpdates: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }

    func start() throws { try updater.start() }
    func checkForUpdates() { updater.checkForUpdates() }
}

@MainActor
final class DesktopUpdater: NSObject, ObservableObject {
    static let shared = DesktopUpdater()

    @Published private(set) var isAvailable = false
    @Published private(set) var updateAvailable = false
    @Published private(set) var isChecking = false
    @Published private(set) var isAutomaticallyDownloading = false
    @Published private(set) var isWaitingForApproval = false
    @Published private(set) var isInformationalUpdate = false
    @Published private(set) var isReady = false
    @Published private(set) var isAvailableToastVisible = false
    @Published private(set) var isReadyToastVisible = false
    @Published private(set) var completedUpdateVersion: String?
    @Published private(set) var offeredVersion: String?
    @Published private(set) var applicationsInstallInstruction: String?
    @Published private(set) var statusMessage = ""
    @Published private(set) var waitsForBackgroundAgents = false
    @Published private(set) var isWaitingToCheck = false
    private let updaterFactory: (SPUStandardUserDriver, SPUUpdaterDelegate) -> any DesktopUpdateClient
    private let preferences: UserDefaults
    private let presentAvailableReminder: (@MainActor (String) -> Void)?
    private let presentReadyReminder: (@MainActor (String) -> Void)?
    private let clearAvailableNotification: @MainActor (String) -> Void
    private let clearUpdateNotifications: @MainActor (String) -> Void
    private let runningVersion: @MainActor () -> String?
    private let confirmRestart: @MainActor () -> Bool
    private let cancelPermissionRestart: @MainActor () -> Void
    private let presentApplicationsInstallInstruction: @MainActor (String) -> Void
    private let presentUpdateStatus: @MainActor (DesktopUpdater) -> Void
    private let dismissUpdateStatus: @MainActor () -> Void
    private let agentBridgeNeedsHandoff: @MainActor () -> Bool
    private let prepareAgentBridgeUpdate: @MainActor () async throws -> Void
    private let cancelAgentBridgeUpdate: @MainActor () async throws -> Void
    private let imessageNeedsHandoff: @MainActor () -> Bool
    private let prepareIMessageUpdate: @MainActor () async -> Void
    private let registrationService: DesktopLoginItemRegistration.Service
    private var updater: (any DesktopUpdateClient)?
    private var userDriver: DesktopUpdateUserDriver?
    private var canRetryStartup = false
    private var activeUpdateCheck: SPUUpdateCheck?
    private var showsBackgroundCheckResult = false
    private var immediateInstallHandler: (() -> Void)?
    private var isImmediateInstallRequested = false
    private var isAgentBridgeReplacementPrepared = false
    private var replacementGeneration = UUID()
    private var preparationTask: (id: UUID, task: Task<Bool, Never>)?
    private var cancellationTask: Task<Void, Never>?
    var admitsNativeIMessageOperations: Bool {
        registrationService.isAcceptingRegistrations && preparationTask == nil && cancellationTask == nil
            && !isAgentBridgeReplacementPrepared && !isImmediateInstallRequested
    }

    private override convenience init() {
        self.init(updaterFactory: { SparkleUpdateClient(hostBundle: .main, userDriver: $0, delegate: $1) },
                  presentUpdateStatus: { DesktopUpdateStatusWindow.shared.present(updater: $0) },
                  dismissUpdateStatus: { DesktopUpdateStatusWindow.shared.dismiss() },
                  cancelPermissionRestart: { DesktopApplicationRestart.shared.cancelPendingRestart() })
    }

    init(updaterFactory: @escaping (SPUStandardUserDriver, SPUUpdaterDelegate) -> any DesktopUpdateClient,
         preferences: UserDefaults = .standard,
         presentAvailableReminder: (@MainActor (String) -> Void)? = nil,
         presentReadyReminder: (@MainActor (String) -> Void)? = nil,
         clearAvailableNotification: @escaping @MainActor (String) -> Void = {
             DesktopNotificationCoordinator.shared.clearAvailableNotification(version: $0)
         },
         clearUpdateNotifications: @escaping @MainActor (String) -> Void = {
             DesktopNotificationCoordinator.shared.clearUpdateNotifications(version: $0)
         },
         runningVersion: @escaping @MainActor () -> String? = {
             Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
         },
         confirmRestart: @escaping @MainActor () -> Bool = DesktopUpdater.confirmReadyRestart,
         presentApplicationsInstallInstruction: @escaping @MainActor (String) -> Void = DesktopUpdater.showApplicationsInstallInstruction,
         presentUpdateStatus: @escaping @MainActor (DesktopUpdater) -> Void = { _ in },
         dismissUpdateStatus: @escaping @MainActor () -> Void = {},
         agentBridgeNeedsHandoff: @escaping @MainActor () -> Bool = { AgentBridgeUpdateHandoff.shared.needsHandoff },
         prepareAgentBridgeUpdate: @escaping @MainActor () async throws -> Void = DesktopUpdater.prepareAgentBridgeReplacement,
         cancelAgentBridgeUpdate: @escaping @MainActor () async throws -> Void = { try await AgentBridgeUpdateHandoff.shared.cancelReplacement() },
         imessageNeedsHandoff: @escaping @MainActor () -> Bool = {
             IMessageSetupManager.shared.hasPendingShutdown || DesktopControlRuntime.shared.hasPendingIMessageCleanup
         },
         prepareIMessageUpdate: @escaping @MainActor () async -> Void = { await IMessageSetupLifetime.prepareForReplacement() },
         cancelPermissionRestart: @escaping @MainActor () -> Void = {},
         registrationService: DesktopLoginItemRegistration.Service = .current) {
        self.registrationService = registrationService
        self.updaterFactory = updaterFactory
        self.preferences = preferences
        self.presentAvailableReminder = presentAvailableReminder
        self.presentReadyReminder = presentReadyReminder
        self.clearAvailableNotification = clearAvailableNotification
        self.clearUpdateNotifications = clearUpdateNotifications
        self.runningVersion = runningVersion
        self.confirmRestart = confirmRestart
        self.cancelPermissionRestart = cancelPermissionRestart
        self.presentApplicationsInstallInstruction = presentApplicationsInstallInstruction
        self.presentUpdateStatus = presentUpdateStatus
        self.dismissUpdateStatus = dismissUpdateStatus
        self.agentBridgeNeedsHandoff = agentBridgeNeedsHandoff
        self.prepareAgentBridgeUpdate = prepareAgentBridgeUpdate
        self.cancelAgentBridgeUpdate = cancelAgentBridgeUpdate
        self.imessageNeedsHandoff = imessageNeedsHandoff
        self.prepareIMessageUpdate = prepareIMessageUpdate
        super.init()
    }

    func start() {
        let bundleURL = Bundle.main.bundleURL
        let isReadOnly = (try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        start(publicKey: Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              feed: Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              bundleURL: bundleURL,
              volumeIsReadOnly: isReadOnly)
    }

    func start(publicKey: String?, feed: String?, bundleURL: URL? = nil, volumeIsReadOnly: Bool = false,
               build: DesktopBuild = .current) {
        guard build == .production, !isAvailable else { return }
        canRetryStartup = false
        if let bundleURL, DesktopUpdatePolicy.requiresApplicationsInstall(bundleURL: bundleURL,
                                                                          volumeIsReadOnly: volumeIsReadOnly) {
            applicationsInstallInstruction = Self.applicationsInstallMessage
        }
        showCompletedUpdateIfPresent()
        if applicationsInstallInstruction != nil {
            return
        }
        guard DesktopUpdatePolicy.hasTrustedFeed(publicKey: publicKey, feed: feed) else { return }
        startTrustedUpdater()
    }

    private func startTrustedUpdater() {
        let driver = DesktopUpdateUserDriver(hostBundle: .main, delegate: self, updateReady: { [weak self] in
            guard let self else { return }
            projectReady(version: offeredVersion, notifyWhenInactive: false)
        }, restartRequested: { [weak self] in
            self?.requestForegroundRestart()
        }, statusChanged: { [weak self] status in
            self?.projectDownloadProgress(status)
        }, confirmReady: Self.confirmReadyRestart, prepareReplacement: { [weak self] in
            await self?.prepareBackgroundAgentsForUpdate() ?? false
        }, cancelReplacement: { [weak self] in
            await self?.resumeBackgroundAgentsAfterCanceledUpdate()
        }, mustCancelDeferredInstallation: agentBridgeNeedsHandoff, checkPresentationBegan: dismissUpdateStatus)
        let updater = updaterFactory(driver, self)
        // Sparkle's install-on-quit hook does not allow canceling that behavior.
        // Pause its actual automatic downloads while preserving the preference.
        userDriver = driver
        self.updater = updater
        if agentBridgeNeedsHandoff() { suspendAutomaticDownloads() }
        else { restoreAutomaticDownloadsAfterAgentsStopped() }
        do {
            try updater.start()
            isAvailable = true
            canRetryStartup = false
            updater.checkReadinessChanged = { [weak self] in self?.resumeWaitingUpdateCheck() }
        } catch {
            self.updater = nil
            userDriver = nil
            canRetryStartup = true
            statusMessage = "Updates couldn't start. Try checking again. If this keeps happening, reopen PersonaStack."
        }
    }

    var automaticallyChecksForUpdates: Bool {
        get { updater?.automaticallyChecksForUpdates ?? (preferences.object(forKey: "SUEnableAutomaticChecks") as? Bool ?? true) }
        set {
            preferences.set(newValue, forKey: "SUEnableAutomaticChecks")
            updater?.automaticallyChecksForUpdates = newValue
            objectWillChange.send()
        }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { (preferences.object(forKey: Self.savedAutomaticDownloadsKey) as? Bool)
            ?? updater?.automaticallyDownloadsUpdates ?? preferences.bool(forKey: "SUAutomaticallyUpdate") }
        set {
            if preferences.object(forKey: Self.savedAutomaticDownloadsKey) != nil {
                preferences.set(newValue, forKey: Self.savedAutomaticDownloadsKey)
            } else {
                preferences.set(newValue, forKey: "SUAutomaticallyUpdate")
                updater?.automaticallyDownloadsUpdates = newValue
            }
            objectWillChange.send()
        }
    }

    func checkForUpdates() {
        if let applicationsInstallInstruction {
            presentApplicationsInstallInstruction(applicationsInstallInstruction)
            return
        }
        if canRetryStartup { startTrustedUpdater() }
        guard let updater, isAvailable, !isReady else {
            isWaitingToCheck = false
            if !isAvailable && !canRetryStartup {
                statusMessage = "Updates are unavailable in this copy. Open a copy installed from the official PersonaStack installer."
            }
            presentUpdateStatus(self)
            return
        }
        if userDriver?.focusCheckOrDownload() == true {
            dismissUpdateStatus()
            return
        }
        if isChecking || isAutomaticallyDownloading || (activeUpdateCheck != nil && !updater.canCheckForUpdates) {
            showsBackgroundCheckResult = activeUpdateCheck == .updatesInBackground
            presentUpdateStatus(self)
            return
        }
        guard updater.canCheckForUpdates else {
            isWaitingToCheck = true
            statusMessage = "Waiting to check for updates…"
            presentUpdateStatus(self)
            return
        }
        isWaitingToCheck = false
        if updateAvailable {
            dismissUpdateStatus()
            isAvailableToastVisible = false
            statusMessage = "Opening the update confirmation…"
        } else {
            isChecking = true
            statusMessage = "Checking for updates…"
            presentUpdateStatus(self)
        }
        updater.checkForUpdates()
    }

    private func resumeWaitingUpdateCheck() {
        guard isWaitingToCheck, updater?.canCheckForUpdates == true else { return }
        checkForUpdates()
    }

    func downloadLatestUpdate() {
        guard updateAvailable, !isReady else { return }
        checkForUpdates()
    }

    var availableUpdateActionTitle: String {
        if isInformationalUpdate { return "View Update Information…" }
        return isWaitingForApproval ? "Continue Update…" : "Download Latest Update…"
    }

    func dismissAvailableToast() {
        isAvailableToastVisible = false
    }

    func dismissReadyToast() {
        isReadyToastVisible = false
    }

    func dismissCompletedToast() {
        completedUpdateVersion = nil
    }

    func projectDownloadProgress(_ status: String) {
        statusMessage = status
    }

    func restartToInstall() {
        guard isReady else { return }
        if let applicationsInstallInstruction {
            statusMessage = applicationsInstallInstruction
            presentApplicationsInstallInstruction(applicationsInstallInstruction)
            return
        }
        guard let immediateInstallHandler else {
            statusMessage = "Opening the update confirmation…"
            updater?.checkForUpdates()
            return
        }
        guard confirmRestart() else {
            isReadyToastVisible = false
            return
        }
        beginImmediateInstallation(immediateInstallHandler)
    }

    /// Permission repair must not race Sparkle's install-on-quit replacement.
    /// The explicit Restart PersonaStack action already authorizes restarting.
    func restartForPermissionRepairIfNeeded() throws -> Bool {
        guard isReady else { return false }
        guard applicationsInstallInstruction == nil, let immediateInstallHandler else {
            throw CocoaError(.executableNotLoadable)
        }
        beginImmediateInstallation(immediateInstallHandler)
        return true
    }

    private func beginImmediateInstallation(_ immediateInstallHandler: @escaping () -> Void) {
        guard !isImmediateInstallRequested, cancellationTask == nil else { return }
        isImmediateInstallRequested = true
        registrationService.stopAdmission()
        let generation = replacementGeneration
        if !registrationService.hasPendingRegistration, !agentBridgeNeedsHandoff(), !imessageNeedsHandoff() { finishImmediateInstallation(immediateInstallHandler); return }
        Task { @MainActor in
            let prepared = await prepareBackgroundAgentsForUpdate()
            guard replacementGeneration == generation else { return }
            guard prepared else { isImmediateInstallRequested = false; return }
            guard isImmediateInstallRequested else { return }
            finishImmediateInstallation(immediateInstallHandler)
        }
    }

    private func finishImmediateInstallation(_ handler: () -> Void) {
        requestForegroundRestart()
        isReadyToastVisible = false
        handler()
    }

    /// Native setup calls this before enabling a helper. Never enable one under
    /// an already staged automatic installer that cannot be canceled on Quit.
    func prepareToEnableBackgroundAgents() throws {
        guard registrationService.isAcceptingRegistrations, !isReady, immediateInstallHandler == nil,
              !isImmediateInstallRequested else { throw AgentBridgeFailure.busy }
        if !DesktopBuild.isDev { suspendAutomaticDownloads() }
    }

    private static let savedAutomaticDownloadsKey = "agentBridge.savedAutomaticDownloads"
    private func suspendAutomaticDownloads() {
        if preferences.object(forKey: Self.savedAutomaticDownloadsKey) == nil {
            preferences.set(automaticallyDownloadsUpdates, forKey: Self.savedAutomaticDownloadsKey)
        }
        updater?.automaticallyDownloadsUpdates = false
    }
    func restoreAutomaticDownloadsAfterAgentsStopped() {
        guard !DesktopBuild.isDev, !agentBridgeNeedsHandoff(), let saved = preferences.object(forKey: Self.savedAutomaticDownloadsKey) as? Bool else { return }
        preferences.removeObject(forKey: Self.savedAutomaticDownloadsKey)
        preferences.set(saved, forKey: "SUAutomaticallyUpdate")
        updater?.automaticallyDownloadsUpdates = saved
    }

    func prepareBackgroundAgentsForUpdate() async -> Bool {
        guard cancellationTask == nil else { return false }
        if let preparationTask { return await preparationTask.task.value }
        registrationService.stopAdmission()
        let generation = replacementGeneration
        let id = UUID()
        let task = Task { @MainActor in await self.performBackgroundPreparation(generation: generation) }
        preparationTask = (id, task)
        let prepared = await task.value
        if preparationTask?.id == id { preparationTask = nil }
        return prepared && replacementGeneration == generation
    }

    private func performBackgroundPreparation(generation: UUID) async -> Bool {
        if imessageNeedsHandoff() { await prepareIMessageUpdate() }
        // Fence the existing runtime immediately, then settle the independent
        // registration even when this replacement was canceled while draining.
        await registrationService.stopAdmissionAndDrain()
        guard !Task.isCancelled, replacementGeneration == generation else { return false }
        do {
            try await prepareAgentBridgeUpdate()
            guard replacementGeneration == generation else { return false }
            isAgentBridgeReplacementPrepared = true
            waitsForBackgroundAgents = false
            return true
        } catch {
            guard replacementGeneration == generation else { return false }
            waitsForBackgroundAgents = true
            switch error as? AgentBridgeFailure {
            case .localRuntimeActive:
                statusMessage = "Stop agents on this Mac from the PersonaStack menu, then retry Restart to Update. Your local files are retained."
            case .busy:
                statusMessage = "Finish or Stop assigned persona work, then retry Restart to Update. Cancel the restart to resume background agents."
            default:
                statusMessage = "Background agents could not stop safely. Cancel the restart and retry."
            }
            return false
        }
    }

    func resumeBackgroundAgentsAfterCanceledUpdate() async {
        cancelBackgroundUpdate()
        await cancellationTask?.value
    }

    private func finishBackgroundCancellation(showStatus: Bool) async {
        // Native unregister can finish after cancellation. Restore only after
        // that operation settles so it cannot retire a helper we just resumed.
        if let preparationTask { _ = await preparationTask.task.value }
        do {
            try await cancelAgentBridgeUpdate()
            isAgentBridgeReplacementPrepared = false
            waitsForBackgroundAgents = false
            registrationService.resumeAdmission()
            if showStatus, isReady {
                statusMessage = "Restart canceled. Background agents resumed. The update is still ready."
            }
        } catch {
            statusMessage = "Background agents could not resume. Retry background setup."
        }
    }

    func cancelBackgroundUpdate(showStatus: Bool = false) {
        guard cancellationTask == nil else { return }
        if isImmediateInstallRequested { cancelPermissionRestart() }
        replacementGeneration = UUID()
        isImmediateInstallRequested = false
        isAgentBridgeReplacementPrepared = false
        cancellationTask = Task { @MainActor in
            await finishBackgroundCancellation(showStatus: showStatus)
            cancellationTask = nil
        }
    }

    /// An unexpected old staged installer must not replace a live helper on Quit.
    /// Normal Quit with no staged installation never sends a helper operation.
    func allowsTermination() -> Bool {
        guard isReady, agentBridgeNeedsHandoff(), !isAgentBridgeReplacementPrepared else { return true }
        if !waitsForBackgroundAgents {
            statusMessage = "A staged update cannot replace active background agents on Quit. Use Restart to Update to finish the update."
        }
        return false
    }

    func applicationWillTerminate() {
        if isReady { rememberRestartTarget() }
    }

    func projectReady(version: String?, notifyWhenInactive: Bool) {
        let isNewReadyTransition = DesktopUpdatePolicy.shouldProjectReady(
            isReady: isReady,
            currentVersion: offeredVersion,
            offeredVersion: version
        )
        guard isNewReadyTransition else { return }
        isWaitingToCheck = false
        isReady = true
        isWaitingForApproval = false
        isInformationalUpdate = false
        isAvailableToastVisible = false
        statusMessage = "Version \(version ?? "the new release") is ready. Restart to finish updating."
        isReadyToastVisible = !notifyWhenInactive || hasVisibleMainWindow
        guard let version else { return }
        clearAvailableNotification(version)
        let key = "desktopUpdateReadyReminderVersion"
        guard DesktopUpdatePolicy.shouldPresentReminder(
            version: version,
            lastPresentedVersion: preferences.string(forKey: key)
        ) else { return }
        preferences.set(version, forKey: key)
        if notifyWhenInactive && !hasVisibleMainWindow {
            if let presentReadyReminder {
                presentReadyReminder(version)
            } else {
                DesktopNotificationCoordinator.shared.postUpdateReady(version: version)
            }
        }
    }

    private var hasVisibleMainWindow: Bool {
        guard let app = NSApp else { return false }
        return app.isActive && MainWebViewHost.shared.mainWindow?.isVisible == true
    }

    static func confirmReadyRestart() -> Bool {
        let alert = NSAlert()
        alert.messageText = "PersonaStack is ready to update"
        alert.informativeText = "Restarting closes PersonaStack windows and stops active Desktop Control tasks. You can restart now or install the update the next time you quit."
        alert.addButton(withTitle: "Restart to Update")
        alert.addButton(withTitle: "Later")
        alert.alertStyle = .informational
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Both callers reach preparation only after an explicit restart decision.
    /// Automatic downloads never consent to stopping a local VM.
    static func prepareAgentBridgeReplacement() async throws {
        do {
            try await AgentBridgeUpdateHandoff.shared.prepareReplacement()
        } catch AgentBridgeFailure.localRuntimeActive {
            let alert = NSAlert()
            alert.messageText = "Stop local agents and update PersonaStack?"
            alert.informativeText = "This stops the local runtime and interrupts active agents on this Mac. Your local files are retained. The runtime resumes after the update."
            alert.addButton(withTitle: "Stop and Update")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            guard alert.runModal() == .alertFirstButtonReturn else { throw AgentBridgeFailure.localRuntimeActive }
            try await AgentBridgeUpdateHandoff.shared.prepareReplacement(stoppingLocalRuntime: true)
        }
    }

    static let applicationsInstallMessage = "This copy can't install updates from a read-only disk image or App Translocation. Quit PersonaStack, drag PersonaStack.app to Applications, then open it from Applications."

    static func showApplicationsInstallInstruction(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Move PersonaStack to Applications to install updates"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.alertStyle = .informational
        alert.runModal()
    }

    private func rememberRestartTarget() {
        guard let offeredVersion else { return }
        preferences.set(offeredVersion, forKey: "desktopUpdateRestartTargetVersion")
    }

    private func requestForegroundRestart() {
        rememberRestartTarget()
        preferences.set(true, forKey: Self.foregroundUpdateRelaunchKey)
        _ = preferences.synchronize()
    }

    static let foregroundUpdateRelaunchKey = "desktopUpdateForegroundRelaunch"

    private func showCompletedUpdateIfPresent() {
        let key = "desktopUpdateRestartTargetVersion"
        guard let target = preferences.string(forKey: key) else { return }
        preferences.removeObject(forKey: key)
        clearUpdateNotifications(target)
        guard DesktopUpdatePolicy.didCompleteRestart(
            targetVersion: target,
            runningVersion: runningVersion()
        ) else {
            statusMessage = "Update to version \(target) didn't finish. Try again."
            return
        }
        statusMessage = "Updated to \(target)."
        completedUpdateVersion = target
    }
}

@MainActor
final class DesktopUpdateUserDriver: SPUStandardUserDriver {
    private let updateReady: @MainActor () -> Void
    private let restartRequested: @MainActor () -> Void
    private let statusChanged: @MainActor (String) -> Void
    private let confirmReady: @MainActor () -> Bool
    private let prepareReplacement: @MainActor () async -> Bool
    private let cancelReplacement: @MainActor () async -> Void
    private let mustCancelDeferredInstallation: @MainActor () -> Bool
    private let checkPresentationBegan: @MainActor () -> Void
    private var hasProgressPresentation = false
    private var expectedDownloadBytes: UInt64 = 0
    private var downloadedBytes: UInt64 = 0

    init(hostBundle: Bundle,
         delegate: (any SPUStandardUserDriverDelegate)?,
         updateReady: @escaping @MainActor () -> Void,
         restartRequested: @escaping @MainActor () -> Void,
         statusChanged: @escaping @MainActor (String) -> Void,
         confirmReady: @escaping @MainActor () -> Bool,
         prepareReplacement: @escaping @MainActor () async -> Bool = { true },
         cancelReplacement: @escaping @MainActor () async -> Void = {},
         mustCancelDeferredInstallation: @escaping @MainActor () -> Bool = { false },
         checkPresentationBegan: @escaping @MainActor () -> Void = {}) {
        self.updateReady = updateReady
        self.restartRequested = restartRequested
        self.statusChanged = statusChanged
        self.confirmReady = confirmReady
        self.prepareReplacement = prepareReplacement
        self.cancelReplacement = cancelReplacement
        self.mustCancelDeferredInstallation = mustCancelDeferredInstallation
        self.checkPresentationBegan = checkPresentationBegan
        super.init(hostBundle: hostBundle, delegate: delegate)
    }

    func focusCheckOrDownload() -> Bool {
        guard hasProgressPresentation else { return false }
        (self as any SPUUserDriver).showUpdateInFocus?()
        return true
    }

    override func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        hasProgressPresentation = true
        checkPresentationBegan()
        super.showUserInitiatedUpdateCheck(cancellation: cancellation)
    }

    override func showDownloadInitiated(cancellation: @escaping () -> Void) {
        hasProgressPresentation = true
        checkPresentationBegan()
        expectedDownloadBytes = 0
        downloadedBytes = 0
        statusChanged("Downloading update…")
        super.showDownloadInitiated(cancellation: cancellation)
    }

    override func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedDownloadBytes = expectedContentLength
        super.showDownloadDidReceiveExpectedContentLength(expectedContentLength)
    }

    override func showDownloadDidReceiveData(ofLength length: UInt64) {
        downloadedBytes += length
        if expectedDownloadBytes > 0 {
            let percent = min(100, Int((downloadedBytes * 100) / expectedDownloadBytes))
            statusChanged("Downloading update… \(percent)%")
        }
        super.showDownloadDidReceiveData(ofLength: length)
    }

    override func showDownloadDidStartExtractingUpdate() {
        statusChanged("Preparing update…")
        super.showDownloadDidStartExtractingUpdate()
    }

    override func showExtractionReceivedProgress(_ progress: Double) {
        statusChanged("Preparing update… \(Int(progress * 100))%")
        super.showExtractionReceivedProgress(progress)
    }

    override func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                                       retryTerminatingApplication: @escaping () -> Void) {
        recordForegroundRestartIfNeeded(applicationTerminated: applicationTerminated)
        super.showInstallingUpdate(withApplicationTerminated: applicationTerminated,
                                   retryTerminatingApplication: retryTerminatingApplication)
    }

    func recordForegroundRestartIfNeeded(applicationTerminated: Bool) {
        if !applicationTerminated { restartRequested() }
    }

    override func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        dismissUpdateInstallation()
        updateReady()
        guard confirmReady() else {
            await cancelReplacement()
            // At this stage Skip cancels the installation without skipping the
            // version forever. Dismiss may still install automatically on Quit.
            return mustCancelDeferredInstallation() ? .skip : .dismiss
        }
        guard await prepareReplacement() else { return .dismiss }
        restartRequested()
        return .install
    }

    override func dismissUpdateInstallation() {
        hasProgressPresentation = false
        super.dismissUpdateInstallation()
    }
}

extension DesktopUpdater: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        projectFoundUpdate(
            version: item.displayVersionString,
            isScheduled: activeUpdateCheck == .updatesInBackground,
            isInformational: item.isInformationOnlyUpdate
        )
    }

    func projectFoundUpdate(version: String, isScheduled: Bool, isInformational: Bool = false) {
        isChecking = false
        offeredVersion = version
        isInformationalUpdate = isInformational
        isAutomaticallyDownloading = isScheduled && (updater?.automaticallyDownloadsUpdates ?? false) && !isInformational
        isWaitingForApproval = false
        updateAvailable = !isAutomaticallyDownloading
        if isAutomaticallyDownloading {
            statusMessage = "Downloading version \(version) in the background…"
            isAvailableToastVisible = false
            return
        }
        statusMessage = isInformational
            ? "PersonaStack \(version) has update information."
            : "PersonaStack \(version) is available."
        guard isScheduled else { return }
        presentScheduledAvailableReminder(version)
    }

    func projectScheduledUpdateRequiringAction(version: String, stage: ScheduledUpdateStage) {
        guard isAutomaticallyDownloading, !isReady else { return }
        isChecking = false
        isAutomaticallyDownloading = false
        isWaitingForApproval = true
        isInformationalUpdate = false
        updateAvailable = true
        offeredVersion = version
        switch stage {
        case .notDownloaded:
            statusMessage = "PersonaStack \(version) needs your approval to continue the update."
        case .downloaded:
            statusMessage = "PersonaStack \(version) is downloaded and needs your approval to install."
        case .installing:
            statusMessage = "PersonaStack \(version) needs your approval to finish installing."
        }
        presentScheduledAvailableReminder(version)
    }

    private func presentScheduledAvailableReminder(_ version: String) {
        let key = "desktopUpdateAvailableReminderVersion"
        guard DesktopUpdatePolicy.shouldPresentReminder(
            version: version,
            lastPresentedVersion: preferences.string(forKey: key)
        ) else { return }
        preferences.set(version, forKey: key)
        if let presentAvailableReminder {
            presentAvailableReminder(version)
        } else if hasVisibleMainWindow {
            isAvailableToastVisible = true
        } else {
            DesktopNotificationCoordinator.shared.postUpdateAvailable(version: version)
        }
    }

    func updater(_ updater: SPUUpdater,
                 willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        retainAutomaticInstallHandler(version: item.displayVersionString, handler: immediateInstallHandler)
    }

    func updater(_ updater: SPUUpdater,
                 userDidMake choice: SPUUserUpdateChoice,
                 forUpdate updateItem: SUAppcastItem,
                 state: SPUUserUpdateState) {
        guard choice == .skip else { return }
        handleSkippedUpdate(version: updateItem.displayVersionString)
    }

    func retainAutomaticInstallHandler(version: String, handler: @escaping () -> Void) -> Bool {
        offeredVersion = version
        isAutomaticallyDownloading = false
        immediateInstallHandler = handler
        isImmediateInstallRequested = false
        projectReady(version: version, notifyWhenInactive: true)
        return true
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        beginUpdateCheck(updateCheck)
    }

    func beginUpdateCheck(_ updateCheck: SPUUpdateCheck) {
        activeUpdateCheck = updateCheck
        if isWaitingToCheck {
            showsBackgroundCheckResult = updateCheck == .updatesInBackground
            isWaitingToCheck = false
        }
        isChecking = true
        if updateCheck == .updatesInBackground {
            statusMessage = "Checking for updates…"
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        let sparkleError = error as NSError
        let userInitiated = (sparkleError.userInfo[SPUNoUpdateFoundUserInitiatedKey] as? Bool)
            ?? (activeUpdateCheck == .updates)
        let reason = noUpdateReason(sparkleError.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)
        projectCheckResult(domain: sparkleError.domain, code: sparkleError.code, reason: reason, userInitiated: userInitiated)
    }

    func projectCheckResult(domain: String, code: Int, reason: DesktopUpdatePolicy.NoUpdateReason?, userInitiated: Bool) {
        isChecking = false
        isAutomaticallyDownloading = false
        isWaitingForApproval = false
        isInformationalUpdate = false
        guard !isReady else { return }
        updateAvailable = false
        isReady = false
        offeredVersion = nil
        switch DesktopUpdatePolicy.checkResult(errorDomain: domain,
                                               errorCode: code,
                                               noUpdateReason: reason) {
        case .upToDate:
            statusMessage = userInitiated || showsBackgroundCheckResult ? "You're up to date." : ""
        case .noCompatibleUpdate:
            statusMessage = "No compatible update is available for this version of macOS."
        case .unavailable:
            statusMessage = "Update availability couldn't be determined. Try again later."
        case .failed:
            statusMessage = "Couldn't check for updates. Check your connection and try again."
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        isChecking = false
        activeUpdateCheck = nil
        showsBackgroundCheckResult = false
    }

    func userDidCancelDownload(_ updater: SPUUpdater) {
        handleDownloadCancellation()
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let sparkleError = error as NSError
        handleUpdateFailure(domain: sparkleError.domain, code: sparkleError.code)
    }

    func handleUpdateFailure(domain: String, code: Int) {
        let failedCheck = isChecking && offeredVersion == nil
        isChecking = false
        isAutomaticallyDownloading = false
        isWaitingForApproval = false
        isInformationalUpdate = false
        guard domain != SUSparkleErrorDomain || code != 1001 else { return }
        cancelBackgroundUpdate()
        immediateInstallHandler = nil
        isImmediateInstallRequested = false
        statusMessage = failedCheck
            ? "Couldn't check for updates. Check your connection and try again."
            : "Update couldn't finish. PersonaStack is still available. Try again."
        if let offeredVersion {
            clearUpdateNotifications(offeredVersion)
            preferences.removeObject(forKey: "desktopUpdateReadyReminderVersion")
            if preferences.string(forKey: "desktopUpdateRestartTargetVersion") == offeredVersion {
                preferences.removeObject(forKey: "desktopUpdateRestartTargetVersion")
                preferences.removeObject(forKey: Self.foregroundUpdateRelaunchKey)
                _ = preferences.synchronize()
            }
        }
        isReady = false
        isReadyToastVisible = false
        isAvailableToastVisible = false
        updateAvailable = false
        offeredVersion = nil
    }

    func handleDownloadCancellation() {
        isChecking = false
        isAutomaticallyDownloading = false
        isWaitingForApproval = false
        isInformationalUpdate = false
        statusMessage = "Update download canceled."
    }

    func handleSkippedUpdate(version: String) {
        guard offeredVersion == version else { return }
        cancelBackgroundUpdate()
        isChecking = false
        isAutomaticallyDownloading = false
        isWaitingForApproval = false
        isInformationalUpdate = false
        isReady = false
        isReadyToastVisible = false
        isAvailableToastVisible = false
        updateAvailable = false
        immediateInstallHandler = nil
        isImmediateInstallRequested = false
        offeredVersion = nil
        statusMessage = "Version \(version) was skipped."
        clearUpdateNotifications(version)
        for key in ["desktopUpdateAvailableReminderVersion", "desktopUpdateReadyReminderVersion"] {
            if preferences.string(forKey: key) == version { preferences.removeObject(forKey: key) }
        }
        if preferences.string(forKey: "desktopUpdateRestartTargetVersion") == version {
            preferences.removeObject(forKey: "desktopUpdateRestartTargetVersion")
            preferences.removeObject(forKey: Self.foregroundUpdateRelaunchKey)
            _ = preferences.synchronize()
        }
    }

    private func noUpdateReason(_ value: NSNumber?) -> DesktopUpdatePolicy.NoUpdateReason? {
        guard let value else { return nil }
        switch Int32(value.intValue) {
        case SPUNoUpdateFoundReason.onLatestVersion.rawValue,
             SPUNoUpdateFoundReason.onNewerThanLatestVersion.rawValue:
            return .currentVersion
        case SPUNoUpdateFoundReason.systemIsTooOld.rawValue,
             SPUNoUpdateFoundReason.systemIsTooNew.rawValue,
             SPUNoUpdateFoundReason.hardwareDoesNotSupportARM64.rawValue:
            return .incompatible
        default:
            return .unknown
        }
    }
}

extension DesktopUpdater: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate, !state.userInitiated else { return }
        let stage: ScheduledUpdateStage
        switch state.stage {
        case .notDownloaded: stage = .notDownloaded
        case .downloaded: stage = .downloaded
        case .installing: stage = .installing
        @unknown default: stage = .notDownloaded
        }
        let version = update.displayVersionString
        Task { @MainActor [weak self] in
            self?.projectScheduledUpdateRequiringAction(version: version, stage: stage)
        }
    }
}

struct DesktopUpdateCommands: Commands {
    @ObservedObject private var updater = DesktopUpdater.shared

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if !DesktopBuild.isDev { Button("Check for Updates…") { updater.checkForUpdates() } }
        }
    }
}

struct DesktopUpdatesSettingsView: View {
    @ObservedObject private var updater: DesktopUpdater

    init(updater: DesktopUpdater = .shared) {
        self.updater = updater
    }

    var body: some View {
        Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown")")
        DesktopAutomaticUpdatesToggle(updater: updater)
        if let instruction = updater.applicationsInstallInstruction {
            Text(instruction).font(.caption)
        }
        if !updater.statusMessage.isEmpty { Text(updater.statusMessage).font(.caption) }
        Divider()
        if updater.isReady {
            Button("Restart to Update") { updater.restartToInstall() }
            Button("Later") { updater.dismissReadyToast() }
        }
        if updater.waitsForBackgroundAgents {
            Button("Cancel Restart and Resume Background Agents") { updater.cancelBackgroundUpdate(showStatus: true) }
        }
        Button("Check for Updates…") { updater.checkForUpdates() }
        if updater.updateAvailable && !updater.isReady {
            Button(updater.availableUpdateActionTitle) { updater.downloadLatestUpdate() }
                .disabled(!updater.isAvailable || !updater.updateAvailable || updater.isReady)
        }
    }
}

@MainActor
private final class DesktopUpdateStatusWindow {
    static let shared = DesktopUpdateStatusWindow()
    private var window: NSWindow?

    func present(updater: DesktopUpdater) {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 160),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "PersonaStack Updates"
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: DesktopUpdateStatusView(updater: updater))
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func dismiss() {
        window?.orderOut(nil)
    }
}

private struct DesktopUpdateStatusView: View {
    @ObservedObject var updater: DesktopUpdater

    var body: some View {
        let busy = updater.isWaitingToCheck || updater.isChecking || updater.isAutomaticallyDownloading
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                if busy { ProgressView().controlSize(.small) }
                Text(updater.statusMessage)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(updater.isReady ? "Later" : "Close") { DesktopUpdateStatusWindow.shared.dismiss() }
                    .keyboardShortcut(.cancelAction)
                if updater.isReady {
                    Button("Restart to Update") { updater.restartToInstall() }
                        .buttonStyle(.borderedProminent)
                } else if !busy {
                    if updater.updateAvailable {
                        Button(updater.availableUpdateActionTitle) { updater.downloadLatestUpdate() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Check Again") { updater.checkForUpdates() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            if updater.waitsForBackgroundAgents {
                Button("Cancel Restart and Resume Background Agents") { updater.cancelBackgroundUpdate(showStatus: true) }
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

private struct DesktopAutomaticUpdatesToggle: View {
    @ObservedObject var updater: DesktopUpdater

    var body: some View {
        Toggle("Automatically Install Updates", isOn: Binding(
            get: { updater.automaticallyDownloadsUpdates },
            set: { updater.automaticallyDownloadsUpdates = $0 }
        ))
        .disabled(!updater.isAvailable)
        .help(automaticDownloadsHelp)
    }

    private var automaticDownloadsHelp: String {
        if updater.applicationsInstallInstruction != nil {
            return "Updates are paused in this location. Your saved preference resumes when you open PersonaStack from Applications."
        }
        if AgentBridgeUpdateHandoff.shared.needsHandoff {
            return "Your preference is saved. Background agents require explicit Restart to Update so assigned work can finish before replacement."
        }
        return "Downloads updates in the background and installs them when PersonaStack quits. It never restarts the app automatically."
    }
}

struct DesktopUpdateToast: View {
    @ObservedObject private var updater = DesktopUpdater.shared

    var body: some View {
        let isReady = updater.isReadyToastVisible
        let isCompleted = updater.completedUpdateVersion != nil
        if isReady || updater.isAvailableToastVisible || isCompleted {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(isCompleted ? "PersonaStack updated" : (isReady ? "PersonaStack is ready to update" : "PersonaStack update available"))
                        .font(.headline)
                    Text(isCompleted
                         ? "You're now running version \(updater.completedUpdateVersion ?? "new")."
                         : (isReady
                            ? "Restart to install version \(updater.offeredVersion ?? "new")."
                            : (updater.isInformationalUpdate
                                ? "Version \(updater.offeredVersion ?? "new") has release information."
                                : (updater.isWaitingForApproval
                                    ? "Version \(updater.offeredVersion ?? "new") needs your approval to continue."
                                    : "Version \(updater.offeredVersion ?? "new") is ready to download."))))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if !isCompleted {
                    Button(availableActionTitle) {
                        if isReady { updater.restartToInstall() } else { updater.downloadLatestUpdate() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button(isCompleted ? "Close" : "Later") {
                    if isCompleted { updater.dismissCompletedToast() }
                    else if isReady { updater.dismissReadyToast() }
                    else { updater.dismissAvailableToast() }
                }
                .buttonStyle(.bordered)
            }
            .padding(16)
            .frame(maxWidth: 560)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
            .shadow(radius: 12, y: 4)
            .accessibilityElement(children: .contain)
        }
    }

    private var availableActionTitle: String {
        if updater.isReady { return "Restart to Update" }
        if updater.isInformationalUpdate { return "View Details…" }
        return updater.isWaitingForApproval ? "Continue Update…" : "Download Update…"
    }
}
