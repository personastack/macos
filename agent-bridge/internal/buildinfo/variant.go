package buildinfo

import (
	"path/filepath"
	"strconv"
)

// Variant is set by the packaging linker. Neither the configured environment
// nor a request on the control socket can select another installation.
var Variant = "production"

type Build string

const (
	Production Build = "production"
	Dev        Build = "dev"
)

func Current() Build {
	switch Build(Variant) {
	case Production, Dev:
		return Build(Variant)
	default:
		panic("unknown agent bridge build")
	}
}

func (b Build) BundleID() string {
	if b == Dev {
		return "ai.personastack.desktop.dev"
	}
	return "ai.personastack.desktop"
}

func (b Build) BridgeDirectory(home string) string {
	name := "PersonaStack"
	if b == Dev {
		name = "PersonaStack Dev"
	}
	return filepath.Join(home, "Library", "Application Support", name, "AgentBridge")
}

func (b Build) SocketDirectory(directory string, uid int) string {
	if len(filepath.Join(directory, "control.sock")) <= 103 {
		return directory
	}
	prefix := "personastack-agent-bridge-"
	if b == Dev {
		prefix += "dev-"
	}
	return filepath.Join("/private/tmp", prefix+strconv.Itoa(uid))
}

func (b Build) ClusterDirectory(bridgeDirectory string) string {
	name := "PSK8s"
	if b == Dev {
		name = "PSK8d"
	}
	return filepath.Join(filepath.Dir(filepath.Dir(bridgeDirectory)), name)
}
