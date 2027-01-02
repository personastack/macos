# Standalone CUA requirements

PersonaStack uses official Cua Driver 0.91.1 as a separate application and login service. See [the native specification](../SPEC.md#desktop-control-relay) for the forwarding and lifecycle contract.

## Ownership

- Install the verified official app at `/Applications/CuaDriver.app`. The pinned permission-grant command requires this path.
- CUA owns its macOS permission identity, browser policy, direct-capture verification and service settings.
- **Update CUA** is available only for the verified signed 0.29.1 app. It rechecks the previous release after the download and retains a backup in Applications. It leaves any running service alone. After other clients finish, quit the older process and choose **Check Again**. Choose **Start CUA** if needed. Other unrecognized installations require manual repair.
- PersonaStack's explicit local setup may install the app, establish its upstream login service, and invoke `permissions grant`.
- Passive connection checks cannot install, launch, restart, reconfigure, or request permission.
- A ready connection requires the signed live daemon, reviewed version/schema, standalone permission attribution, Accessibility and Screen Recording grants, and upstream direct-capture setup evidence. Action-specific refusals still come from CUA.
- CUA-forwarding tools cannot invoke upstream permission/setup actions or choose another client's session. The native CLI tools use ordinary desktop-account commands and OS consent.

## Parallel apps

Dev and production connect to the same signed CuaDriver service. Check that both support the installed driver before upgrading it. Explicit installer changes are serialized. A version mismatch requires a compatible app or driver. Each app uses its own named CUA sessions and can end only its own work. The desktop, foreground window, clipboard and files remain shared.

## Independent lifetime

The CUA LaunchAgent and application live outside PersonaStack. PersonaStack quit, pause, disconnect, and uninstall end only PersonaStack access and its own CUA sessions. CUA and other clients remain independent. The PersonaStack relay must run for its cloud agents to reach CUA.

The app owns bounded CLI process sessions alongside independent CUA GUI execution. Both use the same Desktop Control lease and relay lifecycle. Native CLI access has no command blacklist or separate approval. The browser permission adapter, the locked-screen helper, and the keep-awake subsystem remain retired. Chat microphone and notifications remain independent app features.

## Tool compatibility

The macOS proxy connects to a verified socket with `mcp --legacy-mcp --socket <path> --embedded`. This requests the full registry and disables automatic daemon startup. The daemon continues to run standalone. Compare `dump-docs` from the verified universal archive against the 42 schemas in the bundled catalog. Desktop Control exposes 34 tools. Administration, session management and raw Chrome DevTools commands stay private.

Batch input permits 1–64 reviewed actions against one positive process and window ID. Supply an empty `observe` object for a final observation. Nested arguments cannot override the target, delivery mode, capture or session. Local screenshot paths and input on a locked desktop are unavailable.

## Versioned evidence

- [Pinned CLI source](https://github.com/trycua/cua/blob/cua-driver-rs-v0.91.1/libs/cua-driver/rust/crates/cua-driver/src/cli.rs): standalone setup commands and the MCP client no-autolaunch guard.
- [Pinned daemon source](https://github.com/trycua/cua/blob/cua-driver-rs-v0.91.1/libs/cua-driver/rust/crates/cua-driver/src/serve.rs): default local socket and daemon lifecycle.
- [Current operation guide](https://cua.ai/docs/cua-driver/guides/operate): upstream login-service configuration. Verify commands against the pin before adopting newer documentation.

A service status check is not proof of locked-screen, sleep, closed-lid, pre-login, or FileVault availability. Installed GUI and lifecycle acceptance must be recorded separately from source tests.
