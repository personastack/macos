package daemon

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/personastack/agent-gateway/pkg/externalagentprotocol"
	"github.com/personastack/macos/agent-bridge/internal/config"
	"github.com/personastack/macos/agent-bridge/internal/mcp"
	"github.com/personastack/macos/agent-bridge/internal/runtime"
)

// Hold the simulated gateway at Connect, before any host inventory is requested.
// Both helpers already have native work in custody when their transports resume.
type profilePeer struct {
	runner      Runner
	binding     config.Binding
	connections chan *websocket.Conn
}

func startProfilePeer(t *testing.T, kind runtime.AdapterKind, name string) profilePeer {
	t.Helper()
	ctx := t.Context()
	connections := make(chan *websocket.Conn)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var upgrader websocket.Upgrader
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		select {
		case connections <- conn:
		case <-ctx.Done():
			conn.Close()
		}
	}))
	t.Cleanup(server.Close)
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	file := "config.yaml"
	if kind == runtime.AdapterKindOpenClaw {
		file = "openclaw.json"
	}
	path := filepath.Join(t.TempDir(), file)
	err = os.WriteFile(path, []byte("{}"), 0600)
	if err != nil {
		t.Fatal(err)
	}
	// Equal environment and connection IDs must still have independent custody.
	b := config.Binding{
		EnvironmentID: "https://app.example", ConnectionID: "same", ConnectionGeneration: 1,
		PersonaID: config.PersonaID(name), RuntimeKind: kind, TargetSelectionRevision: 1,
		GatewayWebsocketURL: "ws" + strings.TrimPrefix(server.URL, "http"),
		BridgeCredentialID:  name, BridgePublicKey: base64.StdEncoding.EncodeToString(public),
		BridgePrivateKey: base64.StdEncoding.EncodeToString(private),
		NativeConfigPath: path, NativeMCPServer: "issued", InventorySeed: name,
		PersonaMCPURL: "https://mcp.example/v1/mcp", PersonaMCPToken: name,
	}
	store := config.NewMemoryStore(config.State{Bindings: []config.Binding{b}})
	_, err = (mcp.Installer{Store: &store}).InstallBinding(b)
	if err != nil {
		t.Fatal(err)
	}
	runner := Runner{Store: &store, ReconnectMin: time.Millisecond}
	err = runner.activateRun(b, externalagentprotocol.Frame{RunID: "run-" + name, AssignmentID: name})
	if err != nil {
		t.Fatal(err)
	}
	err = runner.recordNativeRunID(b, "run-"+name, "native-"+name)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- runner.runBindingLoop(ctx, b) }()
	t.Cleanup(func() {
		err := <-done
		if err != nil {
			t.Error(err)
		}
	})
	return profilePeer{runner, b, connections}
}

func (peer profilePeer) connect(t *testing.T, generation int64) *websocket.Conn {
	t.Helper()
	select {
	case conn := <-peer.connections:
		t.Cleanup(func() { conn.Close() })
		conn.SetReadDeadline(time.Now().Add(5 * time.Second))
		var frame externalagentprotocol.Frame
		err := conn.ReadJSON(&frame)
		if err != nil || frame.Connect == nil || frame.Connect.ConnectionGeneration != generation ||
			frame.Connect.CredentialID != peer.binding.BridgeCredentialID || frame.Connect.DevicePublicKey != peer.binding.BridgePublicKey {
			t.Fatalf("wrong profile or generation on reconnect: %v", err)
		}
		return conn
	case <-time.After(5 * time.Second):
		t.Fatal("gateway did not receive connection")
		return nil
	}
}

func (peer profilePeer) checkAssignment(t *testing.T, generation int64) config.Binding {
	t.Helper()
	b, ok := config.BindingFor(peer.runner.Store, peer.binding)
	name := string(peer.binding.PersonaID)
	if !ok || b.ConnectionGeneration != generation || b.ActiveRunConnectionGeneration != 1 ||
		b.ActiveAssignmentID != name || b.ActiveNativeRunID != "native-"+name || b.ActiveRunID != "run-"+name {
		t.Fatal("reconnect changed active assignment or sibling transport")
	}
	return b
}

func TestParallelProfileReconnectAndRepair(t *testing.T) {
	for _, kind := range []runtime.AdapterKind{runtime.AdapterKindHermes, runtime.AdapterKindOpenClaw} {
		t.Run(kind.String(), func(t *testing.T) {
			t.Parallel()
			dev := startProfilePeer(t, kind, "dev")
			live := startProfilePeer(t, kind, "live")
			first := dev.connect(t, 2)
			live.connect(t, 2)
			first.Close()
			dev.connect(t, 3)
			current := dev.checkAssignment(t, 3)
			sibling := live.checkAssignment(t, 2)
			err := live.runner.RepairBinding(t.Context(), sibling, true, false, false)
			if err == nil || !strings.Contains(err.Error(), "busy:") {
				t.Fatalf("active profile repair was not fenced: %v", err)
			}
			err = dev.runner.clearRunState(current, current.ActiveRunID)
			if err != nil {
				t.Fatal(err)
			}
			// The Dev profile has lost its managed entry. Restore it while live is busy.
			err = os.WriteFile(current.NativeConfigPath, []byte("{}"), 0600)
			if err != nil {
				t.Fatal(err)
			}
			_, err = (mcp.Installer{Store: dev.runner.Store}).InstallBinding(current)
			if err != nil {
				t.Fatal(err)
			}
			live.checkAssignment(t, 2)
			for _, b := range []config.Binding{current, sibling} {
				raw, err := os.ReadFile(b.NativeConfigPath)
				if err != nil || !strings.Contains(string(raw), "Bearer "+b.PersonaMCPToken) {
					t.Fatalf("profile lost its own MCP credentials: %v", err)
				}
			}
		})
	}
}
