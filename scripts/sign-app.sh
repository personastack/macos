#!/bin/sh
set -eu

root_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
bundle=${1:?usage: sign-app.sh APP_BUNDLE [--dev]}
case "$#:${2-}" in
  1:)
    dev=0
    identifier=ai.personastack.desktop
    : "${PERSONASTACK_CODESIGN_IDENTITY:?Developer ID Application identity is required}"
    : "${PERSONASTACK_CODESIGN_KEYCHAIN:?signing keychain is required}"
    # This restricted entitlement must be authorized before signing any code.
    python3 "$root_dir/scripts/communication_profile.py" embed "$bundle"
    ;;
  2:--dev)
    dev=1
    identifier=ai.personastack.desktop.dev
    test "$(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist")" = "$identifier"
    test -f "$bundle/Contents/Resources/imsg-provider-manifest.json"
    ;;
  *) echo 'usage: sign-app.sh APP_BUNDLE [--dev]' >&2; exit 2 ;;
esac

# Validate dependency lookup before signing any nested code.
sh "$root_dir/scripts/verify-sparkle-runtime.sh" "$bundle"
python3 "$root_dir/scripts/lima_runtime.py" verify-unsigned "$bundle"

sign() {
  if [ "$dev" = 1 ]; then
    codesign --force --sign - --options runtime "$@"
    return
  fi
  codesign --force --timestamp --options runtime \
    --keychain "$PERSONASTACK_CODESIGN_KEYCHAIN" \
    --sign "$PERSONASTACK_CODESIGN_IDENTITY" "$@"
}

# Sign nested code before its containing bundle, following Sparkle's manual
# distribution procedure. Preserve Downloader's own entitlements only.
framework="$bundle/Contents/Frameworks/Sparkle.framework"
if [ "$dev" = 0 ] && [ -d "$framework" ]; then
  sign "$framework/Versions/B/XPCServices/Installer.xpc"
  sign --preserve-metadata=entitlements "$framework/Versions/B/XPCServices/Downloader.xpc"
  sign "$framework/Versions/B/Autoupdate"
  sign "$framework/Versions/B/Updater.app"
  sign "$framework"
fi
sign --identifier "$identifier.harness-hook" "$bundle/Contents/MacOS/PersonaStackHarnessHook"
sign --identifier "$identifier.agent-bridge" "$bundle/Contents/MacOS/PersonaStackAgentBridge"
sign --identifier "$identifier.lima" \
  --entitlements "$root_dir/Resources/Lima.entitlements" \
  "$bundle/Contents/Resources/LocalCluster/lima/bin/limactl"
python3 "$root_dir/scripts/lima_runtime.py" seal "$bundle"
if [ -f "$bundle/Contents/Resources/imsg-provider-manifest.json" ]; then
  sign --identifier "$identifier.imsg" \
    --entitlements "$root_dir/Resources/IMessageProvider.entitlements" "$bundle/Contents/MacOS/imsg"
  python3 "$root_dir/third_party/imsg/bundle.py" --app-bundle "$bundle" --seal-existing
fi
if [ "$dev" = 1 ]; then
  # The locally signed app loads the upstream Sparkle framework unchanged.
  codesign --force --sign - --identifier "$identifier" \
    --entitlements "$root_dir/Resources/Dev.entitlements" "$bundle"
  python3 "$root_dir/scripts/verify_dev_signature.py" "$bundle"
  python3 "$root_dir/scripts/lima_runtime.py" verify "$bundle"
  python3 "$root_dir/third_party/imsg/bundle.py" --app-bundle "$bundle" --verify-existing
  exit 0
fi
sign --identifier "$identifier" \
  --entitlements "$root_dir/Resources/Release.entitlements" "$bundle"
"$root_dir/scripts/verify-app-signature.sh" "$bundle"
