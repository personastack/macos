# 2027-01-01 - Parallel Dev and production on macOS

Eric requires Dev and production to work concurrently under the same macOS login. Both use one standalone CUA daemon with independent sessions, simultaneous iMessage relays, separate managed VMs and independent background agents. Each installation retains its own account and configuration reservation. The developer coordinates overlapping actions on shared desktop resources and Messages conversations. This supersedes the single local control owner across installations in the September 2026 decision.

# 2026-12-31 - On-demand Desktop Control and local files

Eric chose to extend the existing desktop assignment to local file operations and selective transfers for both cloud and desktop agents. Start control on the first desktop action. Keep ordinary development on the Mac and use conversation context for project paths. Opening an app leaves chat previews alone. A requested preview or attachment can transfer the selected result. This supersedes the file-tool retirement in the October decisions. The locked-screen helper remains retired.

# 2026-10-11 - Persona concern notification presentation

- Decision: Eric requests the persona picture as the notification icon, `<Persona name> raised a concern` as the title, and truncated concern content as the body. This supersedes the generic-content restriction in the 2026-09-15 notification decision. The hosted app projects bounded API-owned content and artwork to the origin-checked native bridge. Notification navigation retains the current authorization checks. This request does not authorize a release.

# 2026-10-11 - Desktop Control includes CLI input and output

- Decision: Eric requires personas with Desktop Control to execute CLI commands and receive results through the existing PersonaStack app relay. CLI access shares the Desktop Control assignment and lease. It needs no separate enrollment, command policy, or approval. Pipe and interactive terminal modes use the desktop account and OS permissions. PersonaStack must not forbid commands or typing into Terminal. CUA remains the independent GUI executor. This supersedes the shell-removal portion of the 2026-10-06 CUA-only decision. Dedicated filesystem tools and the locked-screen helper remain retired.

# 2026-09-28 - Exclusive Desktop Control installation

- 2026-10-06: Eric selects CUA-only macOS Desktop Control. PersonaStack installs or reuses the official standalone Cua Driver and forwards authenticated cloud commands. CUA owns its service, local policy, and desktop permissions and survives PersonaStack removal. Remove PersonaStack's desktop permission wizard, native remote filesystem/shell tools, and locked-screen helper. Keep unrelated PersonaStack features. This supersedes prior embedded-driver and native full-control ownership decisions.

- Decision: Eric limits each local installation to one PersonaStack account and one integration configuration at a time across all workspaces. App updates and Disconnect preserve the Keychain installation ID and machine credential. Explicit setup first revokes the local session, then machine-proven API attachment replaces the prior configuration and persona bindings. Disabling a configuration keeps the installation reserved. The installation ID is a locator and never authorizes deletion. The API owns enforcement and account assignment.

# Architecture decisions

- 2026-09-15: The macOS client is a thin native SwiftUI and WebKit shell for the existing `my.personastack.ai` website. It does not add a second authentication, API, datastore, or product-state authority. The first release is unsigned and distributed as a GitHub Release disk image.
- 2026-09-15: The macOS client accepts one main-frame `my.personastack.ai` WebKit bridge event for new concerns. The event is schema-checked and carries no concern or account data. The client owns only generic notification presentation while it is running.
- 2026-09-15: The desktop source and primary GitHub release remain private. Every tagged installer is also published to a versioned public `personastack/homebrew-tap` Git tag, which owns the Homebrew cask and its public immutable download URL.
- 2026-09-23: Desktop Control expands the macOS client from a presentation-only shell into the per-user native execution/transport owner while preserving API and gateway authority. Use one API-enrolled installation identity, one outbound connection to `agent-gateway`, one shared local control owner, and the pinned standalone signed `CuaDriver.app` identity for GUI permission attribution. Keep file/process operations native and finite. Do not expose arbitrary local MCP tools, workspace-separated desktop illusions, durable action replay, or a new cloud service.

# 2026-10-04 - Optional browser setup

- Decision: Eric makes Set up browsers optional. A Skip button lets the user continue without detected browser settings. Missing browser permissions must not block setup completion or general desktop readiness. Browser-specific operations keep their existing permission and consent checks.

# 2026-10-02 - One PersonaStack installation

- Decision: Eric requires our locked-control component to be part of the main PersonaStack install. The main signed package installs the app and component together. Desktop Control setup verifies the installation without launching a separate helper installer. Unsigned local builds retain the signing boundary and report locked control as unavailable.
