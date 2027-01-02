## Upgrade notes

- This release requires a Mac with Apple Silicon. Keep version 0.11.2 on Intel Macs.
- Update PersonaStack for macOS before setting up or managing HermesAgent and OpenClaw connections with the updated web app. Keep existing personas and finish setup on the same profile.

## Added

- Run PersonaStack alongside PersonaStack Dev with separate background agents, iMessage connections and local VMs. Both apps share one CUA driver and the same desktop.

- Preview files, private apps and websites in Direct Chat. Choose **Show preview** to reopen a result without losing your draft.

- Collapse a chat to its avatar with **Collapse Chat**. Click the avatar to return to your draft.
- Choose **View File** after a download in Chat or Stack Stream to find it in Finder.
- Manage Codex, Claude Code, OpenCode v2, Gemini and Pi in **Settings → CLI Connections**.

## Changed

- Desktop Control now supports CUA Driver 0.91.1 and separate active sessions for Dev and live.

- Click a stack name in chat to open Stack Settings in the main PersonaStack window while keeping the chat open.
- Press Command-Comma to open Settings. Find **Launch at Login** under **General**, or choose **Skills**, **Servers** or **Updates** in the sidebar.
- Choose **Run Agent Personas on This Mac…** in the menu bar to prepare this Mac for persona work. Choose **Enable Desktop Control…** separately to let authorized personas control your desktop.
- Choose **Connect Hermes or OpenClaw…** in the menu bar to link existing profiles. Setup preserves the persona’s pause setting. Send test wake is a separate action.

## Fixed

- Give local virtual machines more time to boot and finish setup when the Mac is busy. Stop and remove local VM data after the guest exits and releases its disk.
- **Run Agent Personas on This Mac** requires compatible runtime images on the connected server before downloading the virtual machine. If the connection takes too long, choose **Check again** to refresh its status without repeating setup.
- When the selected cluster agent changes, choose **Update cluster agent** to keep using the same Mac and files.
- Restore the main page when reopening PersonaStack through the macOS Window menu.
- Prevent a canceled or failed restart from installing an update after background agents finish stopping.
- Keep Quit from installing a canceled restart while background agents are resuming.
- Allow app updates while background agents are waiting for macOS approval. Restore automatic downloads when background agents were disabled outside the app.
- Preserve pending OpenClaw setup when pausing and resuming background agents. Show paused connections as unavailable during checks.
- Preserve Hermes gateway startup approval when repairing a running profile.
- Keep local-agent setup usable after opening an external help link or rejecting a navigation.

- Keep Refresh, Back, and Forward visible when opening desktop menu flows or reopening the main window.
- Return to the persona list after closing and reopening the main window. Menu actions and notification links still open their selected destination.
- Release Google sign-in windows when they close.
- Keep pop-outs open when navigation is canceled. Clean up closed chats and retain keyboard focus and Close in collapsed chats.

- Keep local-agent setup and connection checks tied to the current account and page. Signing out or switching pages cancels stale setup responses.
- Recover from locked or denied Keychain access by allowing access and checking the same connection again.
- Use Review profile to finish cleanup of a revoked local-agent connection before reconnecting the same persona.
