#!/bin/sh
set -eu

root_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
app_only=0
dev=0
case "$#:${1-}" in
  0:) ;;
  1:--app-only) app_only=1 ;;
  1:--dev) dev=1; app_only=1 ;;
  *) printf '%s\n' 'usage: package-macos.sh [--app-only | --dev]' >&2; exit 2 ;;
esac
version=${VERSION:-0.1.0}
configuration=${CONFIGURATION:-release}
if [ "$dev" = 1 ]; then
  # SwiftUI macros require the full Xcode toolchain. Honor an explicit override.
  if [ -z "${DEVELOPER_DIR:-}" ] && [ "$(xcode-select -p)" = /Library/Developer/CommandLineTools ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
  bundle_dir="$root_dir/build/PersonaStack Dev.app"
  helper_root="$root_dir/build/dev"
  arm64_build_dir="$root_dir/build/swift-arm64-dev"
  dependencies="$arm64_build_dir"
  icon="$root_dir/build/dev/AppIcon.icns"
  sparkle_public_key=
else
  bundle_dir="$root_dir/build/PersonaStack.app"
  helper_root="$root_dir/build"
  arm64_build_dir="$root_dir/build/swift-arm64"
  dependencies="$root_dir/.build"
  icon="$root_dir/Resources/AppIcon.icns"
  default_url=https://my.personastack.ai/user/personas
  if [ "${PERSONASTACK_DEFAULT_URL:-$default_url}" != "$default_url" ]; then
    echo "Production requires $default_url. Use --dev for LAN." >&2
    exit 2
  fi
  signing_identity=${PERSONASTACK_CODESIGN_IDENTITY:?Set PERSONASTACK_CODESIGN_IDENTITY to the pinned certificate-backed signing identity}
  signing_keychain=${PERSONASTACK_CODESIGN_KEYCHAIN:?Set PERSONASTACK_CODESIGN_KEYCHAIN to the release signing keychain}
  sparkle_public_key=${PERSONASTACK_SPARKLE_PUBLIC_ED_KEY:-}
fi
artifact_dir="$root_dir/artifacts"
staging_dir="$root_dir/build/dmg-root"
rw_dmg="$root_dir/build/PersonaStack-$version-rw.dmg"
agent_bridge_build_dir="$helper_root/agent-bridge"

case "$configuration" in
  release) product_configuration=Release ;;
  debug) product_configuration=Debug ;;
  *) printf '%s\n' "Unsupported configuration: $configuration" >&2; exit 2 ;;
esac

if ! printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  printf '%s\n' "Stable release version must use numeric major.minor.patch: $version" >&2
  exit 2
fi
if [ "$dev" = 0 ] && [ "${signing_identity:-}" = '-' ]; then
  printf '%s\n' 'Ad-hoc signatures cannot preserve macOS permission identity across updates.' >&2
  exit 2
fi
if [ -n "$sparkle_public_key" ] && ! printf '%s' "$sparkle_public_key" | grep -Eq '^[A-Za-z0-9+/]+={0,2}$'; then
  printf '%s\n' 'PERSONASTACK_SPARKLE_PUBLIC_ED_KEY must be base64.' >&2
  exit 2
fi
if [ -n "$sparkle_public_key" ] && ! python3 -c 'import base64,sys; assert len(base64.b64decode(sys.argv[1], validate=True)) == 32' "$sparkle_public_key" 2>/dev/null; then
  printf '%s\n' 'PERSONASTACK_SPARKLE_PUBLIC_ED_KEY must decode to a 32-byte Ed25519 public key.' >&2
  exit 2
fi

if [ "$dev" = 1 ]; then
  "$root_dir/scripts/build-icon.sh" --dev
else
  "$root_dir/scripts/build-icon.sh"
  swift run --package-path "$root_dir" --triple arm64-apple-macosx14.0 PersonaStackPolicyCheck
fi
if [ "${CLEAN_BUILD:-1}" = 1 ]; then
  rm -rf "$arm64_build_dir"
fi
build_swift() {
  swift build --package-path "$root_dir" --scratch-path "$arm64_build_dir" --triple arm64-apple-macosx14.0 -c "$configuration" "$@"
}
build_swift
if [ "$dev" = 1 ]; then
  sh "$root_dir/scripts/build-agent-bridge.sh" "$agent_bridge_build_dir" "$version" --dev
else
  sh "$root_dir/scripts/build-agent-bridge.sh" "$agent_bridge_build_dir" "$version"
fi
arm64_product_dir=$(build_swift --show-bin-path)
arm64_binary="$arm64_product_dir/PersonaStack"
test -x "$arm64_binary"

rm -rf "$bundle_dir"
mkdir -p "$bundle_dir/Contents/MacOS" "$bundle_dir/Contents/Resources" "$bundle_dir/Contents/Frameworks"
cp "$arm64_binary" "$bundle_dir/Contents/MacOS/PersonaStack"
mkdir -p "$bundle_dir/Contents/Library/LaunchAgents"
cp "$arm64_product_dir/PersonaStackHarnessHook" "$bundle_dir/Contents/MacOS/PersonaStackHarnessHook"
chmod 755 "$bundle_dir/Contents/MacOS/PersonaStackHarnessHook"
cp "$agent_bridge_build_dir/PersonaStackAgentBridge" "$bundle_dir/Contents/MacOS/PersonaStackAgentBridge"
python3 "$root_dir/scripts/lima_runtime.py" prepare "$bundle_dir"
python3 "$root_dir/third_party/imsg/bundle.py" --app-bundle "$bundle_dir" --build-root "$helper_root/imsg-provider"
if [ "$dev" = 0 ]; then
  rm -rf "$staging_dir" "$rw_dmg"
  mkdir -p "$staging_dir"
  if [ "$configuration" = release ] && [ "$app_only" = 0 ]; then
    : "${PERSONASTACK_INSTALLER_SIGNING_IDENTITY:?Developer ID Installer identity is required for the main installer}"
  fi
  cp "$root_dir/Resources/LaunchAgents/ai.personastack.desktop.crash-recovery.plist" \
    "$bundle_dir/Contents/Library/LaunchAgents/ai.personastack.desktop.crash-recovery.plist"
  cp "$root_dir/Resources/LaunchAgents/ai.personastack.desktop.agent-bridge.plist" \
    "$bundle_dir/Contents/Library/LaunchAgents/ai.personastack.desktop.agent-bridge.plist"
fi
cp "$root_dir/Resources/Info.plist" "$bundle_dir/Contents/Info.plist"
cp "$icon" "$bundle_dir/Contents/Resources/AppIcon.icns"
cp "$root_dir/Resources/MenuBarIcon.png" "$bundle_dir/Contents/Resources/MenuBarIcon.png"
cp "$root_dir/Resources/ReleaseSigningCertificate.der" "$bundle_dir/Contents/Resources/ReleaseSigningCertificate.der"
ditto "$(dirname "$arm64_binary")/PersonaStackDesktop_PersonaStackCore.bundle" \
  "$bundle_dir/Contents/Resources/PersonaStackDesktop_PersonaStackCore.bundle"
cp "$dependencies/checkouts/Sparkle/LICENSE" "$bundle_dir/Contents/Resources/Sparkle-LICENSE.txt"
sparkle_framework="$dependencies/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
if [ ! -d "$sparkle_framework" ]; then
  printf '%s\n' 'Sparkle framework artifact is missing. Run swift package resolve first.' >&2
  exit 1
fi
ditto "$sparkle_framework" "$bundle_dir/Contents/Frameworks/Sparkle.framework"
chmod 755 "$bundle_dir/Contents/MacOS/PersonaStack"
plutil -replace CFBundleShortVersionString -string "$version" "$bundle_dir/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$bundle_dir/Contents/Info.plist"
if [ "$dev" = 1 ]; then
  python3 - "$bundle_dir/Contents/Info.plist" "$root_dir/Resources/LaunchAgents" <<'PYTHON'
import pathlib, plistlib, sys
path = pathlib.Path(sys.argv[1])
info = plistlib.loads(path.read_bytes())
for key in list(info):
    if key.startswith("SU") or key in ("CFBundleURLTypes", "NSUserActivityTypes"):
        del info[key]
info.update(CFBundleName="PersonaStack Dev", CFBundleDisplayName="PersonaStack Dev",
            CFBundleIdentifier="ai.personastack.desktop.dev", SUEnableAutomaticChecks=False,
            PersonaStackDefaultURL="https://personastack.ericgreer.info/user/personas")
path.write_bytes(plistlib.dumps(info))
for role in ("crash-recovery", "agent-bridge"):
    source = pathlib.Path(sys.argv[2]) / f"ai.personastack.desktop.{role}.plist"
    agent = plistlib.loads(source.read_bytes())
    agent["Label"] = f"{info['CFBundleIdentifier']}.{role}"
    target = path.parent / "Library/LaunchAgents" / (agent["Label"] + ".plist")
    target.write_bytes(plistlib.dumps(agent))
PYTHON
  "$root_dir/scripts/sign-app.sh" "$bundle_dir" --dev
  printf 'Local Dev app: %s\n' "$bundle_dir"
  exit 0
fi
plutil -replace PersonaStackDefaultURL -string "$default_url" "$bundle_dir/Contents/Info.plist"
if [ -n "$sparkle_public_key" ]; then
  /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $sparkle_public_key" "$bundle_dir/Contents/Info.plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $sparkle_public_key" "$bundle_dir/Contents/Info.plist"
fi

artifact_suffix=developerid
"$root_dir/scripts/sign-app.sh" "$bundle_dir"
"$root_dir/scripts/verify-update-bundle.sh" "$bundle_dir" "$version" "$sparkle_public_key"
if [ "$app_only" = 1 ]; then
  printf '%s\n' "Signed app candidate: $bundle_dir"
  exit 0
fi
"$root_dir/scripts/notarize.sh" "$bundle_dir"
spctl --assess --type execute --verbose=2 "$bundle_dir"

PERSONASTACK_SIGN_INSTALLER=1 "$root_dir/scripts/package-desktop-installer.sh" "$bundle_dir" \
  "$staging_dir/Install PersonaStack.pkg"
"$root_dir/scripts/notarize.sh" "$staging_dir/Install PersonaStack.pkg"
spctl --assess --type install --verbose=2 "$staging_dir/Install PersonaStack.pkg"
mkdir -p "$staging_dir/.background"
"$root_dir/scripts/render-dmg-background.swift" "$staging_dir/.background/background@2x.png"
mkdir -p "$artifact_dir"
hdiutil create -volname "PersonaStack" -srcfolder "$staging_dir" -ov -format UDRW "$rw_dmg" >/dev/null
mount_root=$(mktemp -d "${TMPDIR:-/tmp}/personastack-dmg.XXXXXX")
mount_point="$mount_root/mount"
mkdir "$mount_point"
cleanup_mount() {
  hdiutil detach "$mount_point" >/dev/null 2>&1 || true
  rmdir "$mount_point" "$mount_root" 2>/dev/null || true
}
trap cleanup_mount EXIT
hdiutil attach -readwrite -noverify -noautoopen -mountpoint "$mount_point" "$rw_dmg" >/dev/null
osascript - "$mount_point" <<'APPLESCRIPT'
on run argv
tell application "Finder"
  tell folder (POSIX file (item 1 of argv) as alias)
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set bounds of container window to {120, 100, 860, 600}
    set icon size of icon view options of container window to 112
    set text size of icon view options of container window to 12
    set label position of icon view options of container window to bottom
    set shows item info of icon view options of container window to false
    set arrangement of icon view options of container window to not arranged
    set background picture of icon view options of container window to file ".background:background@2x.png"
    set position of item "Install PersonaStack.pkg" of container window to {370, 260}
    update without registering applications
    delay 2
    close
    delay 2
  end tell
end tell
end run
APPLESCRIPT
hdiutil detach "$mount_point" >/dev/null
rmdir "$mount_point" "$mount_root"
trap - EXIT
hdiutil convert "$rw_dmg" -ov -format UDZO -imagekey zlib-level=9 -o "$artifact_dir/PersonaStack-$version-$artifact_suffix.dmg" >/dev/null
rm -f "$rw_dmg"
codesign --force --timestamp --keychain "$signing_keychain" --sign "$signing_identity" \
  "$artifact_dir/PersonaStack-$version-$artifact_suffix.dmg"
"$root_dir/scripts/notarize.sh" "$artifact_dir/PersonaStack-$version-$artifact_suffix.dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 \
  "$artifact_dir/PersonaStack-$version-$artifact_suffix.dmg"
printf '%s\n' "$artifact_dir/PersonaStack-$version-$artifact_suffix.dmg"
