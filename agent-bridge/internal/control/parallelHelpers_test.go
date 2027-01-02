package control

import (
	"context"
	"encoding/json"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/personastack/macos/agent-bridge/internal/buildinfo"
	"github.com/personastack/macos/agent-bridge/internal/config"
	"github.com/personastack/macos/agent-bridge/internal/localcluster"
)

// Keep the actual fallback basename but never bind a logged-in user's socket.
func fixtureSocketDirectory(t *testing.T, build buildinfo.Build, home string) string {
	t.Helper()
	directory := build.BridgeDirectory(home)
	socket := build.SocketDirectory(directory, os.Geteuid())
	if socket != directory {
		socket = filepath.Join(filepath.Dir(home), filepath.Base(socket))
	}
	if len(filepath.Join(socket, "control.sock")) > 103 {
		t.Fatal("fixture would select the global fallback")
	}
	return socket
}

func serveFixtureHelper(t *testing.T, variant string) {
	t.Helper()
	home := os.Getenv("HOME")
	root := filepath.Dir(home)
	if filepath.Dir(root) != "/tmp" || !strings.HasPrefix(filepath.Base(root), "ps-") || !strings.HasPrefix(filepath.Base(home), "user") {
		t.Fatal("expected a temporary helper home")
	}
	buildinfo.Variant = variant
	directory, err := DefaultDirectory()
	if err != nil {
		t.Fatal(err)
	}
	owner, err := localcluster.AcquireProcessOwner(directory)
	if err != nil {
		t.Fatal(err)
	}
	defer owner.Close()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	store := config.EmptyStore()
	controller := Controller{Store: &store, Shutdown: cancel, Stop: func() error {
		return os.WriteFile(filepath.Join(directory, "disabled"), []byte("disabled\n"), 0600)
	}}
	socket := fixtureSocketDirectory(t, buildinfo.Current(), home)
	err = Serve(ctx, socket, &controller)
	if err != nil {
		t.Fatal(err)
	}
}

func helperCommand(t *testing.T, socket, operation string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	var dialer net.Dialer
	conn, err := dialer.DialContext(ctx, "unix", socket)
	for err != nil && ctx.Err() == nil {
		time.Sleep(10 * time.Millisecond)
		conn, err = dialer.DialContext(ctx, "unix", socket)
	}
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	deadline, _ := ctx.Deadline()
	err = conn.SetDeadline(deadline)
	if err != nil {
		t.Fatal(err)
	}
	req := Request{Version: Version, RequestID: uuid.NewString(), Operation: operation, Payload: json.RawMessage("{}")}
	err = json.NewEncoder(conn).Encode(req)
	if err != nil {
		t.Fatal(err)
	}
	var response Response
	err = json.NewDecoder(conn).Decode(&response)
	if err != nil || response.RequestID != req.RequestID || response.Error != nil || response.Result == nil {
		t.Fatalf("%s failed: %v, %+v", operation, err, response)
	}
}

func startFixtureHelper(t *testing.T, build buildinfo.Build, home string) *exec.Cmd {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestParallelHelpersRecoverAndStopIndependently$")
	cmd.Env = []string{"HOME=" + home, "PS_TEST_HELPER_VARIANT=" + string(build)}
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	err := cmd.Start()
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	t.Cleanup(func() {
		cancel()
		if cmd.ProcessState == nil {
			_ = cmd.Wait()
		}
	})
	helperCommand(t, filepath.Join(fixtureSocketDirectory(t, build, home), "control.sock"), "status")
	other, err := localcluster.AcquireProcessOwner(build.BridgeDirectory(home))
	if err == nil {
		other.Close()
		t.Fatal("duplicate helper acquired the running build's lock")
	}
	return cmd
}

func TestParallelHelpersRecoverAndStopIndependently(t *testing.T) {
	variant := os.Getenv("PS_TEST_HELPER_VARIANT")
	if variant != "" {
		serveFixtureHelper(t, variant)
		return
	}
	for _, name := range []string{"short", "long"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			root, err := os.MkdirTemp("/tmp", "ps-")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.RemoveAll(root) })
			home := filepath.Join(root, "user")
			first, second := buildinfo.Production, buildinfo.Dev
			if name == "long" {
				home += strings.Repeat("a", 100)
				first, second = second, first
			}
			a := filepath.Join(fixtureSocketDirectory(t, first, home), "control.sock")
			b := filepath.Join(fixtureSocketDirectory(t, second, home), "control.sock")
			if a == b || (filepath.Dir(a) == first.BridgeDirectory(home)) != (name == "short") {
				t.Fatal("wrong socket namespace")
			}
			survivor := startFixtureHelper(t, first, home)
			peer := startFixtureHelper(t, second, home)
			err = peer.Process.Kill()
			if err != nil {
				t.Fatal(err)
			}
			_ = peer.Wait()
			helperCommand(t, a, "status")
			peer = startFixtureHelper(t, second, home)
			helperCommand(t, b, "stop_background")
			err = peer.Wait()
			if err != nil {
				t.Fatal(err)
			}
			_, err = os.Lstat(b)
			if !os.IsNotExist(err) {
				t.Fatal("stopped helper left its socket")
			}
			_, err = os.Stat(filepath.Join(second.BridgeDirectory(home), "disabled"))
			if err != nil {
				t.Fatal(err)
			}
			_, err = os.Stat(filepath.Join(first.BridgeDirectory(home), "disabled"))
			if !os.IsNotExist(err) {
				t.Fatal("sibling was disabled")
			}
			helperCommand(t, a, "status")
			helperCommand(t, a, "stop_background")
			err = survivor.Wait()
			if err != nil {
				t.Fatal(err)
			}
		})
	}
}
