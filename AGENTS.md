# macos instructions

## PersonaStack workspace

- Read the [workspace AGENTS.md](../AGENTS.md) and use [personastack-agent](../.codex/skills/personastack-agent/SKILL.md) before work.
- From a standalone checkout, locate or clone [personastack/agent-root](https://github.com/personastack/agent-root) outside this checkout with authorized access. Read its AGENTS.md and the skill at `.codex/skills/personastack-agent/SKILL.md`, then work in the mapped checkout.

- Keep hosted user, workspace, integration, persona, and billing state under `my.personastack.ai` and `personastack-api`. For Desktop Control, the native app owns standalone CUA discovery, explicit user-requested installation and setup handoff, a per-user machine credential in a private native credential file, and the authenticated forwarding connection to `agent-gateway`. CUA owns its service, permissions, settings, and GUI execution. The app also owns bounded same-account CLI pipe/PTY sessions through the existing authenticated relay and Desktop Control lease. Do not add a CLI command blacklist or prohibit Terminal input. Unrelated Local Run, harness, and skill features retain their own local process/filesystem operations. It must not become a second human auth/API/product-state/datastore authority.
- Gate remote machine commands through the authenticated gateway contract and current API-projected persona/config/workspace scope. Local Run commands instead require a native-redeemed API startup ticket and that window's authenticated private worker socket. Local runs do not require Desktop Control enrollment. Never accept bearer credentials, machine IDs, arbitrary URLs, paths, commands, or raw frames from an untrusted WebView bridge as authorization.
- Standalone CUA owns Desktop Control permission requests. Report CUA's readiness and denied capability. Only an explicit local CUA setup action may invoke upstream consent prompts. Passive checks and CUA-forwarding commands must never install, request permissions, change policy, or restart CUA. CLI commands use the desktop account and OS permissions. Never reset PersonaStack TCC grants as Desktop Control repair. PersonaStack quit, disconnect, and uninstall leave standalone CUA intact. Do not elevate remote commands or log their content.
- Keep public web behavior owned by `my.personastack.ai`.
- Use semantic version tags for releases. The release workflow seals the ARM64-only app with its persistent certificate-backed identity, builds a `developerid` DMG, attaches it to the public GitHub Release, copies the same immutable DMG to a versioned public `personastack/homebrew-tap` tag, creates the matching tap release with both versioned and `PersonaStack-latest.dmg` assets, and updates the tap cask. The app and embedded Sparkle code use Developer ID Application signing for team `5T2T8KL852`, hardened runtime and secure timestamps. Both the app and signed DMG require accepted Apple notarization, stapled tickets and passing Gatekeeper assessment before publication. `HOMEBREW_TAP_TOKEN` needs write access to the tap.
- Do not commit credentials, private signing keys, PKCS#12 identity archives, notarization credentials, or local build artifacts. The public release certificate in `Resources/ReleaseSigningCertificate.der` is the committed signer pin. Preserve its identity across releases. Setup must not loosen the Apple Developer ID team-anchored designated requirement or treat a cached status as proof of an upstream permission grant. macOS has no supported Local Network reset. Never edit the system privacy databases to remove entries.

## Environment reference

Keep [docs/ENVIRONMENT.md](docs/ENVIRONMENT.md) aligned in the same change as owned environment readers, helper inputs, generated child bindings, defaults and workflow mappings. Document names and behavior without credential values.

## Intended behavior, implementation, and tests

- Use `development-patterns:spec-driven-development` when specifying, implementing, or testing system behavior.
- Record the intended system behavior in the `SPEC.md` of the repository that implements it.
- Treat the code as the current implementation. When it diverges from the specification, fix the code to implement the intended behavior.
- Derive every test from the specification and assert the observable outcome it requires. Never use the current implementation alone to decide what a test should expect.
