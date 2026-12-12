import SwiftUI

struct IMessageMenu: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var manager = IMessageSetupManager.shared

    var body: some View {
        Menu("iMessage") {
            Text(manager.menuState.statusText)
            IMessageQuickAction(manager: manager)
            Divider()
            Button("iMessage Settings…") {
                DesktopSettingsNavigation.shared.show(.iMessage, openWindow: openWindow)
            }
        }
    }
}

struct IMessageSettingsView: View {
    @ObservedObject private var manager = IMessageSetupManager.shared
    @ObservedObject private var settings = DesktopEnvironmentSettings.shared

    var body: some View {
        LabeledContent("Connection", value: manager.menuState.statusText)
        Text("Review the account, conversations and permissions for this Mac in the main PersonaStack window.")
            .foregroundStyle(.secondary)
        HStack {
            Button(manager.menuState == .setupRequired ? "Set Up iMessage…" : "Review Connection…") {
                manager.reviewConnection()
            }
            .disabled(settings.isApplying)
            IMessageQuickAction(manager: manager)
        }
    }
}

private struct IMessageQuickAction: View {
    @ObservedObject var manager: IMessageSetupManager

    var body: some View {
        if let action = IMessageQuickCommand(manager) {
            Button(action.rawValue) { Task { await action.perform(using: manager) } }
        }
    }
}

// Local pause remains available even when the configured connection is offline.
// The setup manager owns pending requests and lets an explicit resume supersede them.
enum IMessageQuickCommand: String {
    case pause = "Pause iMessage"
    case resume = "Resume iMessage"

    @MainActor init?(_ manager: IMessageSetupManager) {
        guard manager.menuState != .setupRequired else { return nil }
        if manager.canPauseMessages { self = .pause }
        else if manager.menuState.offersResume { self = .resume }
        else { return nil }
    }

    @MainActor func perform(using manager: IMessageSetupManager) async {
        guard Self(manager) == self else { return }
        switch self {
        case .pause: await manager.pause()
        case .resume: await manager.resume()
        }
    }
}
