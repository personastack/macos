#!/bin/sh
set -eu

root_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
built_app="$root_dir/build/PersonaStack Dev.app"
install_dir="$HOME/Applications"
installed_app="$install_dir/PersonaStack Dev.app"
identifier=ai.personastack.desktop.dev

if [ "$#" -ne 0 ]; then
    printf '%s\n' 'Usage: VERSION=0.1.0 ./scripts/install-dev.sh' >&2
    exit 2
fi

if [ -z "${DEVELOPER_DIR:-}" ] && [ "$(xcode-select -p)" = /Library/Developer/CommandLineTools ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# A running copy under build/ must quit before packaging rewrites that bundle.
# A normal installed copy can continue running until the new package verifies.
quit_dev() {
    PERSONASTACK_DEV_QUIT_PATH="$1" xcrun swift - <<'SWIFT'
import AppKit

let path = ProcessInfo.processInfo.environment["PERSONASTACK_DEV_QUIT_PATH"] ?? ""
func matchingApps() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: "ai.personastack.desktop.dev")
        .filter { app in
            path.isEmpty || app.bundleURL?.resolvingSymlinksInPath().path == path
        }
}
for app in matchingApps() {
    guard app.terminate() else {
        fputs("Could not ask PersonaStack Dev to quit.\n", stderr)
        exit(1)
    }
}
let deadline = Date().addingTimeInterval(90)
while !matchingApps().isEmpty {
    guard Date() < deadline else {
        fputs("PersonaStack Dev is still running. Finish its quit before installing.\n", stderr)
        exit(1)
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
}
SWIFT
}

# Refuse an unexpected occupant of the Dev destination before moving anything.
if [ -L "$installed_app" ] || { [ -e "$installed_app" ] && [ "$(plutil -extract CFBundleIdentifier raw "$installed_app/Contents/Info.plist")" != "$identifier" ]; }; then
    printf '%s\n' "Unexpected application at $installed_app" >&2
    exit 1
fi

quit_dev "$built_app"
CLEAN_BUILD="${CLEAN_BUILD:-0}" CONFIGURATION="${CONFIGURATION:-debug}" "$root_dir/scripts/package-macos.sh" --dev
python3 "$root_dir/scripts/verify_dev_signature.py" "$built_app"

mkdir -p "$install_dir"
stage=$(mktemp -d "$install_dir/.personastack-dev-install.XXXXXX")
trap 'rm -rf "$stage"' EXIT
staged_app="$stage/PersonaStack Dev.app"
ditto "$built_app" "$staged_app"
python3 "$root_dir/scripts/verify_dev_signature.py" "$staged_app"
quit_dev ""

backup=
if [ -e "$installed_app" ]; then
    backup_dir=$(mktemp -d "$install_dir/.personastack-dev-backup.XXXXXX")
    backup="$backup_dir/PersonaStack Dev.app"
    mv "$installed_app" "$backup"
fi
if ! mv "$staged_app" "$installed_app"; then
    if [ -n "$backup" ]; then mv "$backup" "$installed_app"; fi
    exit 1
fi

python3 "$root_dir/scripts/verify_dev_signature.py" "$installed_app"
open "$installed_app"
printf 'Installed PersonaStack Dev: %s\n' "$installed_app"
if [ -n "$backup" ]; then printf 'Previous Dev app: %s\n' "$backup"; fi
