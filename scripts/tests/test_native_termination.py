#!/usr/bin/env python3
"""Exceptional AppKit acceptance. No user app, permission or update changes."""
import pathlib
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
# Compile the production delegate unchanged. Stubs stand in for app owners
# outside termination scheduling, so the probe never enrolls or opens content.
STUBS = r'''
import AppKit
enum DesktopBuild { static let isDev = false }
@MainActor final class LocalRunManager {
    static let shared = LocalRunManager()
    var hasActiveSessions = false
    func shutdown(waitForRetry: Bool) async -> Bool { true }
    func showQuitRecovery() {}
}
@MainActor final class DesktopControlRuntime {
    static let shared = DesktopControlRuntime()
    var hasPendingControlCleanupForQuit = false
    func shutdownForQuit() async {}
}
@MainActor enum DesktopCrashRecoveryPolicy {
    static func recordTerminationIntent(isUpdateRelaunch: Bool, preferences: UserDefaults) {}
}
@MainActor enum DesktopLoginItemRegistration {
    @MainActor final class Service {
        static let current = Service()
        var isAcceptingRegistrations = true
        var hasPendingRegistration = false
        func stopAdmission(terminal: Bool) { isAcceptingRegistrations = false }
        func stopAdmissionAndDrain() async {}
        func cancelTerminalAdmission() { isAcceptingRegistrations = true }
    }
}
@MainActor final class IMessageSetupManager {
    static let shared = IMessageSetupManager()
    var hasPendingShutdown = false
    func shutdown() async {}
}
struct IMessageSetupHandoff {
    static func parseDeepLink(_ url: URL) throws -> Self { throw CocoaError(.featureUnsupported) }
}
struct IMessageSavedHandoff {
    static func parseDeepLink(_ url: URL) throws -> Self { throw CocoaError(.featureUnsupported) }
}
struct LaunchConfiguration {
    let appURL: URL
    static func selectedEnvironment() throws -> Self { throw CocoaError(.featureUnsupported) }
}
@MainActor final class DesktopNotificationCoordinator {
    static let shared = DesktopNotificationCoordinator()
    func install() {}
    func installNotificationNavigation(_ action: @escaping @MainActor (URL) -> Void) {}
}
@MainActor final class ChatWindowManager {
    static let shared = ChatWindowManager()
    var navigateMainWindow: (URL) -> Void = { _ in }
}
@MainActor final class StackWindowManager {
    static let shared = StackWindowManager()
    var navigateMainWindow: (URL) -> Void = { _ in }
}
@MainActor final class DesktopSettingsNavigation {
    static let shared = DesktopSettingsNavigation()
    func consumeActivation() -> Bool { false }
}
@MainActor final class MainWebViewHost {
    static let shared = MainWebViewHost()
    var mainWindow: NSWindow?
    func navigate(to destination: URL) {}
}
@MainActor final class DesktopUpdater {
    static let shared = DesktopUpdater()
    static let foregroundUpdateRelaunchKey = "probe-update"
    func start() {}
    func applicationWillTerminate() {}
    func allowsTermination() -> Bool { true }
}
@MainActor final class AgentBridgeUpdateHandoff {
    static let shared = AgentBridgeUpdateHandoff()
    func restoreAtLaunch() async throws {}
}
@MainActor enum AgentBridgeService { static let errorKey = "probe-background-error" }
@MainActor final class DesktopApplicationRestart {
    static let foregroundArgument = "probe-relaunch"
    static let resumesPermissionSetup = false
    static let resumesIMessageSetup = false
    static let shared = DesktopApplicationRestart()
    static func initialIMessagePageURL(_ appURL: URL, resume: Bool) -> URL { appURL }
    func cancelPendingRestart() {}
}
'''
MAIN = r'''
import AppKit
func trace(_ value: String) { FileHandle.standardOutput.write(Data((value + "\n").utf8)) }
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let deadline = CommandLine.arguments.contains("deadline")
let delegate = PersonaStackTerminationDelegate(shutdown: {
    trace("cleanup-started")
    if deadline { try? await Task.sleep(for: .seconds(5)) }
    else { try? await Task.sleep(for: .milliseconds(30)); trace("cleanup-completed") }
    return true
}, terminate: { sender in
    trace("exit-admitted")
    sender.terminate(nil)
}, timeout: .milliseconds(100))
app.delegate = delegate
DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
    app.terminate(nil)
    trace("initial-quit-returned")
}
app.run()
'''

with tempfile.TemporaryDirectory(prefix="personastack-termination-") as temporary:
    directory = pathlib.Path(temporary)
    delegate = ROOT / "Sources/PersonaStack/PersonaStackTerminationDelegate.swift"
    source = delegate.read_text().replace("import PersonaStackCore\n", "")
    (directory / "Delegate.swift").write_text(source)
    (directory / "Stubs.swift").write_text(STUBS)
    (directory / "main.swift").write_text(MAIN)
    executable = directory / "probe"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "6", *map(str, directory.glob("*.swift")),
                    "-o", str(executable)], check=True, timeout=60)
    for mode in ("cleanup", "deadline"):
        # subprocess.run kills only this owned probe if the deadline expires.
        result = subprocess.run([str(executable), mode], capture_output=True, text=True, timeout=3, check=True)
        assert "initial-quit-returned" in result.stdout, result.stdout
        assert "cleanup-started" in result.stdout, result.stdout
        assert result.stdout.count("exit-admitted") == 1, result.stdout
        if mode == "cleanup":
            assert "cleanup-completed" in result.stdout, result.stdout
        else:
            assert "cleanup-completed" not in result.stdout, result.stdout
        print(f"PASS real NSApplication.terminate: {mode}")
