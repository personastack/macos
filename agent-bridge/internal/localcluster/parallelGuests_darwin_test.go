package localcluster

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/personastack/macos/agent-bridge/internal/buildinfo"
)

var (
	vmPairMode   = flag.String("vm-pair", "", "preflight or install-and-remove two disposable macOS guests")
	vmPairDev    = flag.String("vm-dev-app", "", "absolute path to the signed PersonaStack Dev.app")
	vmPairCache  = flag.String("vm-pair-cache", "", "optional directory of previously downloaded installer artifacts")
	vmPairWorker = flag.String("vm-pair-worker", "", "internal guest test subprocess")
)

// From agent-bridge run go test -count=1 -v -timeout 90m ./internal/localcluster
// -run '^TestParallelNativeGuests$' -args -vm-pair=preflight -vm-dev-app="$APP".
// Only with permission to download, run and remove disposable guests, replace
// preflight with install-and-remove. No cloud enrollment or host kubectl is used.
func TestParallelNativeGuests(t *testing.T) {
	switch *vmPairMode {
	case "":
		t.Skip("requires explicit -vm-pair and -vm-dev-app")
	case "preflight", "install-and-remove":
	default:
		t.Fatal("unknown -vm-pair mode")
	}
	if !supportedRuntimeHost() || !filepath.IsAbs(*vmPairDev) {
		t.Fatal("requires Apple Silicon macOS and an absolute -vm-dev-app path")
	}
	if *vmPairWorker != "" {
		runGuestWorker(t, buildinfo.Build(*vmPairWorker))
		return
	}

	// Separate processes keep the build identity fixed throughout each install.
	live := startGuestWorker(t, buildinfo.Production)
	dev := startGuestWorker(t, buildinfo.Dev)
	live.receive(t, "verified")
	dev.receive(t, "verified")
	if *vmPairMode == "preflight" {
		return
	}
	live.send(t, "install")
	dev.send(t, "install")
	liveID := live.receive(t, "ready")
	devID := dev.receive(t, "ready")
	if liveID == devID {
		t.Fatal("guests share a Kubernetes namespace UID")
	}
	for _, selected := range []*guestWorker{dev, live} {
		peer := dev
		if selected == dev {
			peer = live
		}
		for _, action := range []string{"stop", "resume", "remove"} {
			selected.send(t, action)
			selected.receive(t, action)
			peer.send(t, "check")
			peer.receive(t, "check")
		}
		if selected == dev {
			dev.send(t, "reinstall")
			replacement := dev.receive(t, "ready")
			if replacement == devID || replacement == liveID {
				t.Fatal("blank setup reused a cluster identity")
			}
		}
	}
	dev.send(t, "remove")
	dev.receive(t, "remove")
}

type guestWorker struct {
	build  buildinfo.Build
	input  io.WriteCloser
	output *bufio.Scanner
}

func startGuestWorker(t *testing.T, build buildinfo.Build) *guestWorker {
	t.Helper()
	binary, err := os.Executable()
	requireGuestSuccess(t, err)
	cmd := exec.Command(binary, "-test.run=^TestParallelNativeGuests$", "-vm-pair="+*vmPairMode,
		"-vm-dev-app="+*vmPairDev, "-vm-pair-cache="+*vmPairCache, "-vm-pair-worker="+string(build))
	cmd.Stderr = os.Stderr
	input, err := cmd.StdinPipe()
	requireGuestSuccess(t, err)
	output, err := cmd.StdoutPipe()
	requireGuestSuccess(t, err)
	requireGuestSuccess(t, cmd.Start())
	worker := &guestWorker{build, input, bufio.NewScanner(output)}
	t.Cleanup(func() {
		input.Close()
		for worker.output.Scan() {
			t.Log(build, worker.output.Text())
		}
		err := cmd.Wait()
		if err != nil {
			t.Errorf("%s worker failed: %v", build, err)
		}
	})
	return worker
}

func (w *guestWorker) send(t *testing.T, action string) {
	t.Helper()
	_, err := fmt.Fprintln(w.input, action)
	requireGuestSuccess(t, err)
}

func (w *guestWorker) receive(t *testing.T, expected string) string {
	t.Helper()
	if !w.output.Scan() {
		t.Fatalf("%s exited before %s", w.build, expected)
	}
	line := w.output.Text()
	action, id, _ := strings.Cut(line, " ")
	if action != expected || (expected == "ready" && id == "") {
		t.Fatalf("%s expected %s, got %s", w.build, expected, line)
	}
	t.Log(w.build, action)
	return id
}

func requireGuestSuccess(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func runGuestWorker(t *testing.T, build buildinfo.Build) {
	bundle := "/Applications/PersonaStack.app"
	switch build {
	case buildinfo.Dev:
		bundle = *vmPairDev
	case buildinfo.Production:
	default:
		t.Fatal("invalid guest variant")
	}
	buildinfo.Variant = string(build)
	ctx := t.Context()
	home, err := os.MkdirTemp("/private/tmp", "ps-vm-")
	requireGuestSuccess(t, err)
	root := build.ClusterDirectory(build.BridgeDirectory(home))
	vm, err := NewRuntime(RuntimeOptions{Root: root, BundleDirectory: bundle,
		Resources: VMResources{CPUs: 2, MemoryGiB: 4, DiskGiB: 64}})
	requireGuestSuccess(t, err)
	scope := runtimeTestScope()
	scope.WorkspaceID = "test-" + string(build)
	active := false
	defer func() {
		if active {
			err := vm.RemoveData(context.Background(), scope, TargetBinding{})
			if err != nil {
				t.Errorf("cleanup failed, retained %s: %v", home, err)
				return
			}
		}
		requireGuestSuccess(t, os.RemoveAll(home))
	}()
	requireGuestSuccess(t, vm.prepareDirectories())
	requireGuestSuccess(t, vm.verifyBundle(ctx))
	tree, err := vm.tree(true)
	requireGuestSuccess(t, err)
	_, total := installerArtifacts()
	// Both workers must pass the combined capacity check before either installs.
	perGuest := vm.options.Resources
	vm.options.Resources.CPUs *= 2
	vm.options.Resources.MemoryGiB *= 2
	vm.options.Resources.DiskGiB *= 2
	err = vm.checkCapacity(ctx, tree, 2*total)
	vm.options.Resources = perGuest
	tree.directory.Close()
	requireGuestSuccess(t, err)
	fmt.Println("verified")
	if *vmPairMode == "preflight" {
		return
	}

	kubectl := func(args ...string) string {
		t.Helper()
		op, cancel := context.WithTimeout(ctx, 2*time.Minute)
		defer cancel()
		output, err := vm.guest(op, "acceptance_workload", kubeArguments(args...), nil, true)
		requireGuestSuccess(t, err)
		return strings.TrimSpace(string(output.Stdout))
	}
	disk := filepath.Join(root, "l", InstanceName, "disk")
	var original os.FileInfo
	var clusterID, podID string
	scanner := bufio.NewScanner(os.Stdin)
	for scanner.Scan() {
		action := scanner.Text()
		switch action {
		case "install", "reinstall":
			if action == "reinstall" {
				requireGuestSuccess(t, vm.NewSetupAfterRemoval(ctx, scope, TargetBinding{}))
			}
			if *vmPairCache != "" {
				// Only seed the three inputs. Install rechecks every size and digest.
				dir := filepath.Join(root, "artifacts")
				requireGuestSuccess(t, os.MkdirAll(dir, 0700))
				inputs, _ := installerArtifacts()
				for _, input := range inputs {
					source := filepath.Join(*vmPairCache, string(input.Component))
					requireGuestSuccess(t, exec.Command("/bin/cp", "-c", source, dir).Run())
				}
			}
			active = true
			requireGuestSuccess(t, vm.Install(ctx, scope, nil))
			original, err = os.Stat(disk)
			requireGuestSuccess(t, err)
			image := bootstrapImage("rancher/mirrored-library-busybox").CacheReference()
			kubectl("run", "pair-check", "--image="+image, "--image-pull-policy=Never",
				"--restart=Always", "--command", "--", "sleep", "7200")
		case "stop":
			requireGuestSuccess(t, vm.Stop(ctx))
			status, err := vm.Probe(ctx, scope)
			requireGuestSuccess(t, err)
			if status.Running || !status.Installed {
				t.Fatal("stop failed to retain a stopped guest")
			}
			fmt.Println(action)
			continue
		case "resume":
			requireGuestSuccess(t, vm.Start(ctx, scope))
		case "remove":
			requireGuestSuccess(t, vm.RemoveData(ctx, scope, TargetBinding{}))
			active = false
			_, err = os.Stat(disk)
			if !errors.Is(err, os.ErrNotExist) {
				t.Fatal("removal did not erase the selected guest disk")
			}
			fmt.Println(action)
			continue
		case "check":
		default:
			t.Fatal("unexpected guest command")
		}
		kubectl("wait", "--for=condition=Ready", "pod/pair-check", "--timeout=90s")
		cluster := kubectl("get", "namespace/kube-system", "-o", "jsonpath={.metadata.uid}")
		pod := kubectl("get", "pod/pair-check", "-o", "jsonpath={.metadata.uid}")
		current, err := os.Stat(disk)
		requireGuestSuccess(t, err)
		if cluster == "" || pod == "" || !os.SameFile(original, current) {
			t.Fatal("guest identity unavailable or disk changed")
		}
		if action == "install" || action == "reinstall" {
			clusterID, podID = cluster, pod
			fmt.Println("ready", clusterID)
		} else {
			if cluster != clusterID || pod != podID {
				t.Fatal("cluster or workload was replaced")
			}
			fmt.Println(action)
		}
	}
	requireGuestSuccess(t, scanner.Err())
}
