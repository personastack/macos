## Upgrade notes

- This release requires a Mac with Apple Silicon. Keep version 0.11.2 on Intel Macs.
- Update PersonaStack for macOS before setting up or managing HermesAgent and OpenClaw connections with the updated web app. Keep existing personas and finish setup on the same profile.

## Added

- Collapse a chat to its avatar with **Collapse Chat**. Click the avatar to return to your draft.
- Choose **View File** after a download in Chat or Stack Stream to find it in Finder.
- Manage Codex, Claude Code, OpenCode v2, Gemini and Pi in **Settings → CLI Connections**.

## Changed

- Click a stack name in chat to open Stack Settings in the main PersonaStack window while keeping the chat open.
- Press Command-Comma to open Settings. Find **Launch at Login** under **General**, or choose **Skills**, **Servers** or **Updates** in the sidebar.
- Pause or resume work directly from the menu bar. Choose **Desktop Control**, **Background Agents** or **iMessage** for quick controls and a shortcut to each settings page.

- Set up HermesAgent and OpenClaw through Background Agents in the macOS app. Setup preserves the persona’s pause setting. Send test wake is a separate action.

## Fixed

- **Set up this Mac** requires compatible runtime images on the connected server before downloading the virtual machine. If the connection takes too long, choose **Check again** to refresh its status without repeating setup.
- When the selected cluster agent changes, choose **Update cluster agent** to keep using the same Mac and files.
- Restore the main page when reopening PersonaStack through the macOS Window menu.
- Prevent a canceled or failed restart from installing an update after Background Agents finish stopping.
- Keep Quit from installing a canceled restart while Background Agents are resuming.
- Allow app updates while Background Agents are waiting for macOS approval. Restore automatic downloads when background agents were disabled outside the app.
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
