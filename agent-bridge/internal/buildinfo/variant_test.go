package buildinfo

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestParallelBridgePaths(t *testing.T) {
	t.Parallel()
	home := "/Users/eg"
	for _, test := range []struct {
		build              Build
		id, app, short, vm string
	}{
		{Production, "ai.personastack.desktop", "PersonaStack", "personastack-agent-bridge-501", "PSK8s"},
		{Dev, "ai.personastack.desktop.dev", "PersonaStack Dev", "personastack-agent-bridge-dev-501", "PSK8d"},
	} {
		bridge := test.build.BridgeDirectory(home)
		if test.build.BundleID() != test.id || bridge != filepath.Join(home, "Library/Application Support", test.app, "AgentBridge") || test.build.SocketDirectory(bridge, 501) != bridge {
			t.Fatalf("wrong identity or normal socket for %s", test.build)
		}
		if test.build.ClusterDirectory(bridge) != filepath.Join(home, "Library/Application Support", test.vm) {
			t.Fatalf("wrong cluster directory for %s", test.build)
		}
		long := test.build.BridgeDirectory(home + strings.Repeat("x", 100))
		if test.build.SocketDirectory(long, 501) != filepath.Join("/private/tmp", test.short) {
			t.Fatalf("wrong short socket for %s", test.build)
		}
	}
}
