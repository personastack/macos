"""Check the sealed development bundle without using any release credentials."""

import plistlib
import subprocess
import sys
from pathlib import Path


def verify(target, suffix="", *grants):
    identifier = "ai.personastack.desktop.dev" + suffix
    subprocess.run(["codesign", "--verify", "--deep", "--strict", "-R",
                    f'=identifier "{identifier}"', target], check=True)
    if grants:
        raw = subprocess.check_output(["codesign", "--display", "--entitlements", "-", "--xml", target])
        actual = plistlib.loads(raw) if raw else {}
        if set(actual) != set(grants) or any(actual[key] is not True for key in grants):
            raise SystemExit(f"Unexpected entitlements for {target.name}")


if __name__ == "__main__":
    bundle = Path(sys.argv[1])
    binaries = bundle / "Contents/MacOS"
    automation = "com.apple.security.automation.apple-events"
    verify(bundle, "", automation, "com.apple.security.device.audio-input")
    verify(binaries / "PersonaStackHarnessHook", ".harness-hook")
    verify(binaries / "PersonaStackAgentBridge", ".agent-bridge")
    verify(binaries / "imsg", ".imsg", automation)
    verify(bundle / "Contents/Resources/LocalCluster/lima/bin/limactl", ".lima",
           "com.apple.security.virtualization")
