<div align="center">

<img src="Resources/AppIcon-source.png" alt="PersonaStack app icon" width="72">

<h1>PersonaStack for macOS</h1>

<p>Your PersonaStack workspace in a native macOS app.</p>

<p>
<a href="https://github.com/personastack/homebrew-tap"><img src="https://img.shields.io/badge/Homebrew-cask-FBB040?logo=homebrew&logoColor=black" alt="Homebrew cask"></a>
<img src="https://img.shields.io/badge/macOS-14%2B-20232A?logo=apple&logoColor=white" alt="macOS 14 or later">
</p>

<p><a href="https://personastack.ai">Website</a> · <a href="https://github.com/personastack/macos/releases/latest">Latest download</a></p>

<img src="docs/desktop-app.png" alt="PersonaStack sign-in screen in the macOS app" width="1000">

</div>

## Install with Homebrew

Copy and paste this command into Terminal:

```sh
brew install --cask personastack/tap/personastack
```

Open PersonaStack from Applications and sign in. Requires macOS 14 or later.

The build uses the pinned Developer ID Application certificate for PersonaStack, LLC (team `5T2T8KL852`). The app and Sparkle helpers use hardened runtime and secure timestamps. Release builds are notarized by Apple. Both the app and installer carry stapled notarization tickets.

## Desktop Control with CUA

Choose **Enable Desktop Control…** in the menu bar. Authorized personas can see your screen, control this Mac and run commands using your macOS account. Confirm to reconnect a saved installation or open the Desktop Control page to add this Mac. Running personas on this Mac does not require Desktop Control.

For local setup or repair, choose **Settings → Desktop Control → Set Up CUA…**. The window shows the next action, **Install CUA**, **Update CUA**, **Start CUA**, or **Grant CUA Permissions**. Use **Update CUA** for a verified 0.29.1 installation. The update keeps a backup and your existing assignment. A compatible installation is reused. Allow CUA in the macOS prompts or System Settings. When CUA is ready, choose **Done** for a repair or **Enable Desktop Control** to finish linking.

Failures stay visible with a recovery action. A startup or permission failure keeps the installed app. Use **Retry Start**, **Grant CUA Permissions**, or **Check Again** as shown. CUA runs as a service, so opening its app does not guarantee a settings window. Repairing CUA does not replace your Desktop Control integration or resume paused control. If linking fails after CUA is ready, choose **Return to Connection** and use **Check Again** in Desktop Control.

CUA controls this Mac. PersonaStack connects your authorized agents to CUA. CUA has its own login service and remains installed after PersonaStack is removed. Cloud control through PersonaStack still requires PersonaStack to run. The menu shows CUA readiness separately from the cloud connection.

PersonaStack no longer asks for desktop Accessibility, Screen Recording, Full Disk Access, or browser Automation permissions. Chat microphone and notification permissions remain separate. CUA must receive its own grants. Old PersonaStack grants are not transferred or reset automatically.

Desktop Control includes same-account CLI execution with pipe or interactive PTY input and output through the PersonaStack relay. Commands, file tools and GUI actions share the existing assignment. Control starts on the first desktop action. A status check leaves the Mac free. Ask a persona to read specific lines, patch files, run tests or open the result on this Mac. Files stay here unless you ask to transfer them, show a preview or send an attachment. CUA owns GUI capabilities and local GUI policy. The locked-screen helper remains retired. Running a service does not guarantee locked-screen or closed-lid GUI control.

## Updates

PersonaStack checks for updates while it is running. Choose **Check for Updates…** in the **PersonaStack** app menu or under **Updates** in the menu-bar dropdown. If a check or download is already running, the action shows its current progress. When an update is ready, choose **Restart to Update** when you want to install it. You can opt into background downloads in the menu-bar dropdown. Prepared updates install when you quit PersonaStack. The app does not restart without your action.

## Build PersonaStack Dev

On an Apple Silicon Mac with macOS 14 or newer, Xcode with Swift 6.2 or later, Go, Python 3 and network access for pinned dependencies, run the following from the macOS repository.

```sh
./scripts/install-dev.sh
```

This builds, verifies, installs and opens `~/Applications/PersonaStack Dev.app`. Repeat the command whenever you update the source. An existing installed Dev app is backed up in your user Applications folder. The amber DEV icon marks the local app. You can run it alongside PersonaStack. Dev starts on LAN and keeps its own sign-in and saved servers. Use **Server Settings…** or **Settings → Servers** in Dev. The regular app defaults to live and exposes **PersonaStack → Advanced → Server Settings…**. A saved profile takes precedence in each app.

Dev uses a local ad hoc signature and its own login and recovery items. Rebuild it to update. The regular app handles public links and Sparkle updates. Approve background access and check permissions for the intended copy after replacing a build.

- Both apps use the same [CUA installation](docs/CUA_REQUIREMENTS.md). Use builds compatible with the installed driver. Each has its own control session, but both can change focus, use the clipboard or edit the same file. Stop control in each app if needed.
- Approve iMessage separately in each app. Both use your Mac’s Messages account. Selecting the same chat twice can send messages to both environments and trigger two replies.
- Each managed cluster uses a separate VM and disk. Allow enough memory and disk space for both. Use different [local agent profiles](docs/LOCAL_AGENTS.md) for each app.
- After configuring a Dev CLI connection, start Codex with `CODEX_HOME` or Claude Code with `CLAUDE_CONFIG_DIR` set to the `personastack-dev` subfolder of the selected profile for that invocation. Keep your normal shell profile and symlinks intact.
- Skills transfer only when requested. Pick separate folders to keep different copies, or review the latest files before replacing a shared copy.

## Publish a release

Keep the authored user changes in `release-notes/next.md`. Commit code and notes to `main`, then create a new stable `vX.Y.Z` release at [GitHub Releases](https://github.com/personastack/macos/releases/new) targeting `main`. A tag push also starts the same workflow:

```sh
git tag -a v0.11.0 -m "PersonaStack 0.11.0"
git push origin refs/tags/v0.11.0
```

The release workflow runs tests and ARM64-only builds, signs and notarizes the installer, then automatically publishes the source Release, Homebrew cask and signed Sparkle feed. Actions fills the changelog version and date from the tag/run. It verifies the served public installer bytes and retains a delivery receipt. There is no local packaging or manual publication approval step. `workflow_dispatch` remains an optional unsigned development check.

All ten custom secrets are repository secrets in `personastack/macos`. The public updater key is a repository variable. Their exact-name recovery fields are in the PersonaStack 1Password vault item **PersonaStack macOS Release - ACTIVE GitHub Actions Recovery** (`yggfet2yylb3jaxqnfy6krswle`). Original signing archives and the Communication Notifications profile are also retained there as separate documents.

Configure these repository settings once before the first tag. Renew expiring Apple credentials and provisioning profiles as needed:

- Variable `PERSONASTACK_SPARKLE_PUBLIC_ED_KEY` and secret `PERSONASTACK_SPARKLE_PRIVATE_ED_KEY`.
- Secret `HOMEBREW_TAP_TOKEN` with write access to `personastack/homebrew-tap`.
- Secrets `PERSONASTACK_DEVELOPER_ID_P12_BASE64` and `PERSONASTACK_DEVELOPER_ID_PASSWORD` for the pinned Application identity.
- Secrets `PERSONASTACK_DEVELOPER_ID_INSTALLER_P12_BASE64` and `PERSONASTACK_DEVELOPER_ID_INSTALLER_PASSWORD` for the Installer identity.
- Secrets `PERSONASTACK_NOTARY_KEY_P8_BASE64`, `PERSONASTACK_NOTARY_KEY_ID` and `PERSONASTACK_NOTARY_ISSUER_ID`.
- Secret `PERSONASTACK_COMMUNICATION_PROFILE_BASE64` containing the base64-encoded Apple Developer ID provisioning profile for `ai.personastack.desktop`, team `5T2T8KL852`, the pinned Application certificate and Communication Notifications capability.

## Installer packaging

The main package installs PersonaStack.app only. `scripts/package-desktop-installer.sh APP OUTPUT_PKG` builds it without installing it. For unsigned local validation, set `PERSONASTACK_SIGN_INSTALLER=0`. Release packaging retains Developer ID signing, notarization, and Sparkle verification.

New packages do not install the old locked-control plugin. During upgrade, the package verifies the existing removal utility against the pinned signing certificate and runs its guarded policy restoration before removing the retired plugin and utility. A missing utility, invalid signature, or policy conflict stops the upgrade without deleting the legacy payload. Fresh installs skip this step. Homebrew uninstall also guards legacy cleanup and never removes standalone CUA.

## Remove local hosting or uninstall

Choose **Settings → Run Agent Personas on This Mac → Advanced → Remove Local Data…**. Confirm permanent deletion and wait for verified completion. This stops the managed VM and removes its disk and downloaded runtime payloads. Stop and Disconnect retain the disk.

Before manually deleting PersonaStack.app, complete Remove Local Data, then quit the app. Finder Trash does not invoke cleanup. Homebrew uses the existing fail-closed uninstall command. It removes local hosting before unregistering helper/login services and removing the package. If cleanup fails, keep the app installed and retry. CUA and native external-agent profiles stay separate.
