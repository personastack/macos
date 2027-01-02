"""Source wiring contracts for SwiftUI menus, not rendered-menu acceptance."""

from pathlib import Path
import re
import unittest


SOURCES = Path(__file__).resolve().parents[2] / "Sources" / "PersonaStack"


def block(source, marker):
    """Read a menu declaration's brace-delimited block, ignoring string braces."""
    start = source.index("{", source.index(marker))
    depth = 0
    quoted = False
    escaped = False
    for index in range(start, len(source)):
        char = source[index]
        if quoted:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quoted = False
            continue
        if char == '"':
            quoted = True
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise AssertionError(f"Unclosed menu block: {marker}")


class MenuBarLayoutTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.menu = (SOURCES / "DesktopControlMenu.swift").read_text()
        cls.updater = (SOURCES / "DesktopUpdater.swift").read_text()
        cls.settings = (SOURCES / "DesktopSettings.swift").read_text()
        cls.agents = (SOURCES / "AgentBridgeMenu.swift").read_text()
        cls.messages = (SOURCES / "IMessageMenu.swift").read_text()
        cls.app = (SOURCES / "PersonaStackApp.swift").read_text()

    def test_frequent_actions_precede_submenus_and_quit_is_last(self):
        body = block(self.menu, "var body: some View")
        markers = [
            'Button(DesktopBuild.isDev ? "Open PersonaStack Dev" : "Open PersonaStack")',
            "connectionStatus",
            "Text(loginItemError)",
            "Button(action.title)",
            'Text("Desktop Control")',
            "AgentBridgeMenu()",
            "IMessageMenu()",
            'Button("Settings…")',
            'Button("Check for Updates…")',
            'Button(DesktopBuild.isDev ? "Quit PersonaStack Dev" : "Quit PersonaStack")',
        ]
        positions = [body.index(marker) for marker in markers]
        self.assertEqual(positions, sorted(positions))
        self.assertEqual(body.count("toggleRelay(action)"), 1)
        self.assertIn(".disabled(!action.isEnabled)", body)
        self.assertIn("NSApp.terminate(nil)", block(body, 'Button(DesktopBuild.isDev ? "Quit PersonaStack Dev" : "Quit PersonaStack")'))
        self.assertNotIn('Button(', body[positions[-1] + len(markers[-1]):])
        self.assertNotIn('Text("PersonaStack")', body)
        for title in ["Harnesses", "Skills", "Settings", "Updates"]:
            self.assertNotIn(f'Menu("{title}")', body)
        self.assertIn("DesktopUpdater.shared.checkForUpdates()", block(body, 'Button("Check for Updates…")'))
        self.assertIn("Text(activity.ownerLabel)", body)
        self.assertIn("activity.elapsedLabel", body)

    def test_setup_and_recovery_keep_their_existing_handlers_and_guards(self):
        body = block(self.menu, "var body: some View")
        self.assertIn("show(.desktopControl, openWindow: openWindow)", body)
        self.assertIn("show(.externalAgents, openWindow: openWindow)", self.agents)
        self.assertIn("show(.iMessage, openWindow: openWindow)", self.messages)
        controls = block(self.menu, "struct DesktopControlSettingsView")
        self.assertIn("CuaSetupWindow.shared.presentForRepair()",
                      block(controls, 'Button("Set Up CUA…")'))
        self.assertNotIn("requiresForegroundSessionConfirmation", controls)
        self.assertNotIn("confirmForegroundSession", controls)
        self.assertNotIn('Button("Confirm This Mac Is Unlocked")', controls)
        self.assertIn("relay.relayEnabled || DesktopControlRuntime.shared.hasPendingEnvironmentSwitch", controls)
        self.assertIn("DesktopControlDiagnosticsWindow.shared.present(checkConnection: true)",
                      block(controls, 'Button("Check CUA Connection")'))
        self.assertLess(controls.index('Button("Check CUA Connection")'),
                        controls.index("if relay.relayEnabled ||"))
        self.assertIn(".disabled(DesktopControlRuntime.shared.isDisconnecting || serverSettings.isApplying)", controls)
        self.assertIn('Button("Disconnect This Mac…", role: .destructive)', controls)
        self.assertIn("confirmDisconnect()", controls)
        confirmation = block(self.menu, "private func confirmDisconnect()")
        self.assertIn("alert.runModal() == .alertFirstButtonReturn", confirmation)
        self.assertIn("Task { await disconnectRelay() }", confirmation)
        self.assertIn("Text(relay.relayError)", controls)
        self.assertIn("Text(repairError)", controls)

    def test_settings_own_configuration_and_update_preference(self):
        body = block(self.menu, "var body: some View")
        self.assertIn("show(openWindow: openWindow)", block(body, 'Button("Settings…")'))
        self.assertIn("DesktopConcernNotificationSettings.enabledKey", self.settings)
        self.assertIn("ServerSettingsView()", self.settings)
        settings = block(self.menu, "struct GeneralSettingsView")
        self.assertIn('Toggle("Launch at Login", isOn: Binding(', settings)
        self.assertIn("get: { service.launchAtLoginEnabled }", settings)
        self.assertIn("set: { enabled in setLaunchAtLogin(enabled) }", settings)
        self.assertIn("setLaunchAtLogin(false)", block(settings, 'Button("Cancel Launch at Login Request")'))
        self.assertIn(".disabled(changingLoginItem || service.hasPendingRegistration || !service.isAcceptingRegistrations)", settings)
        self.assertIn("Self.requestLaunchAtLogin(enabled)", block(self.menu, "private func setLaunchAtLogin"))
        self.assertIn("Text(loginItemError)", settings)
        self.assertIn("DesktopAutomaticUpdatesToggle(updater: updater)", self.updater)
        preference = block(self.updater, "struct DesktopAutomaticUpdatesToggle")
        self.assertIn("get: { updater.automaticallyDownloadsUpdates }", preference)
        self.assertIn("set: { updater.automaticallyDownloadsUpdates = $0 }", preference)
        self.assertIn(".disabled(!updater.isAvailable)", preference)

    def test_updates_preserve_check_download_and_prepared_restart_actions(self):
        updates = block(self.updater, "struct DesktopUpdatesSettingsView")
        commands = block(self.updater, "struct DesktopUpdateCommands")
        check = 'Button("Check for Updates…") { updater.checkForUpdates() }'
        for entry in (updates, commands):
            self.assertIn(check, entry)
            self.assertNotRegex(entry, re.escape(check) + r"\s*\.disabled")
        for action in ("updater.checkForUpdates()", "updater.downloadLatestUpdate()",
                       "updater.restartToInstall()", "updater.dismissReadyToast()"):
            self.assertIn(action, updates)
        self.assertIn("if updater.isReady", updates)
        self.assertIn("if updater.updateAvailable && !updater.isReady", updates)
        self.assertIn('Button("Restart to Update") { updater.restartToInstall() }', updates)
        self.assertIn("updater.availableUpdateActionTitle", updates)
        self.assertIn("updater.applicationsInstallInstruction", updates)
        self.assertIn("updater.statusMessage", updates)
        self.assertEqual(updates.count("DesktopAutomaticUpdatesToggle(updater: updater)"), 1)
        self.assertNotRegex(updates, r"\bToggle\(")

    def test_settings_sections_shortcuts_and_hosted_skills(self):
        self.assertIn('Window("Settings", id: DesktopSettingsNavigation.windowID)', self.app)
        self.assertNotIn("desktop-server-settings", self.app)
        self.assertIn('.keyboardShortcut(",", modifiers: .command)', self.settings)
        self.assertIn('.keyboardShortcut("u", modifiers: [.command, .option, .shift])', self.settings)
        self.assertIn('Menu("Advanced") { serverSettingsButton }', self.settings)
        self.assertIn('serverSettingsButton.keyboardShortcut', block(self.settings, 'if DesktopSettingsNavigation.shared.isDev'))
        self.assertIn("show(.servers, openWindow: openWindow)", self.settings)
        self.assertIn('accessibilityLabel("Settings sections")', self.settings)
        self.assertIn("ScrollView {", self.settings)
        detail = block(self.settings, "private var detail")
        for section in ("general", "notifications", "desktopControl", "cliConnections",
                        "localPersonas", "externalAgents", "skills", "iMessage", "servers", "updates"):
            self.assertIn(f"case .{section}:", detail)
        for direction in ("upload", "download"):
            self.assertIn(f'path: "/user/desktop/skills", query: ["direction": "{direction}"]', self.settings)
        servers = (SOURCES / "ServerSettingsWindow.swift").read_text()
        self.assertNotIn("reloadDraft()", block(servers, "struct ServerSettingsView"))

    def test_menu_bar_has_one_owner_with_no_actions_appended_after_quit(self):
        extra = block(self.app, "MenuBarExtra {")
        self.assertEqual(re.findall(r"\b\w+\(\)", extra), ["DesktopControlMenu()"])


if __name__ == "__main__":
    unittest.main()
