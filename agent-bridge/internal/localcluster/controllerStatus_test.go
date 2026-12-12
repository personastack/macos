package localcluster

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

const testControllerImage = "ghcr.io/personastack/cluster-agent:v1.2.3@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const testControllerSpec = `{"containers":[{"name":"cluster-agent","image":"` + testControllerImage + `"}]}`
const testControllerTemplate = `{"template":{"spec":` + testControllerSpec + `}}`
const testWaitingContainer = `"state":{"waiting":{
      "reason":"ErrImagePull","message":"private-canary ImagePullBackOff"}}`
const testControllerWorkloads = `{"kind":"List","items":[
  {"kind":"Pod","metadata":{"namespace":"personastack","uid":"pod",
    "ownerReferences":[{"controller":true,"kind":"ReplicaSet","uid":"rs"}]},
    "spec":` + testControllerSpec + `,
    "status":{"phase":"Pending","containerStatuses":[{"name":"cluster-agent",` + testWaitingContainer + `}]}},
  {"kind":"ReplicaSet","metadata":{"namespace":"personastack","uid":"rs",
    "annotations":{"deployment.kubernetes.io/revision":"2"},
    "ownerReferences":[{"controller":true,"kind":"Deployment","uid":"deploy"}]},
    "spec":` + testControllerTemplate + `}
]}`

const testControllerDeployment = `{"kind":"Deployment","metadata":{
  "name":"personastack-cluster-agent","namespace":"personastack","uid":"deploy",
  "generation":3,"annotations":{"deployment.kubernetes.io/revision":"2"}},
  "spec":` + testControllerTemplate + `,
  "status":{"observedGeneration":3}}`

type controllerProbeRunner struct {
	*runtimeFixture
	workloads, deployment string
}

func (runner *controllerProbeRunner) Run(ctx context.Context, command nativeCommand) (commandOutput, error) {
	var args []string
	var response string
	switch command.Operation {
	case "probe_controller_pods":
		args = kubeArguments("get", "replicasets.apps,pods", "--namespace=personastack", "--selector=app=personastack-cluster-agent", "-o=json", "--request-timeout=2s")
		response = runner.workloads
	case "probe_controller_deployment":
		args = kubeArguments("get", "deployment.apps/personastack-cluster-agent", "--namespace=personastack", "--ignore-not-found", "-o=json", "--request-timeout=2s")
		response = runner.deployment
	case "verify_signature", "inspect_launcher", "probe_vm", "probe_kubernetes":
		return runner.runtimeFixture.Run(ctx, command)
	default:
		runner.t.Fatalf("unexpected operation during passive check: %s", command.Operation)
	}
	deadline, ok := ctx.Deadline()
	if !ok || time.Until(deadline) > 3*time.Second || command.Executable != runner.runtime.lima || repairCommand(command, args, true, false) != nil {
		runner.t.Fatal("controller observation escaped its bounded, read-only guest command")
	}
	output := commandOutput{Stdout: []byte(response), Stderr: []byte("private-canary")}
	if runner.failOperation == command.Operation {
		return output, context.DeadlineExceeded
	}
	return output, nil
}

func controllerAfterApply(t *testing.T) (*Manager, *controllerProbeRunner) {
	t.Helper()
	fixture := newRuntimeFixture(t)
	manager, err := NewManager(context.Background(), fixture.runtime, nil)
	if err != nil {
		t.Fatal(err)
	}
	scope := runtimeTestScope()
	install, err := manager.Start(scope)
	if err != nil {
		t.Fatal(err)
	}
	awaitTask(t, manager)
	status, err := manager.RuntimeStatus(context.Background())
	if err != nil || status.Reason != ReasonNone || !status.KubernetesAvailable || status.ControllerReady || status.ControllerImage != "" {
		t.Fatal("controller observation interfered with unbound setup")
	}
	apply, err := manager.Apply(scope, install.AttemptID, runtimeTestBinding(), []byte("trusted test install"))
	if err != nil {
		t.Fatal(err)
	}
	awaitTask(t, manager)
	snapshot, err := manager.Status(scope, apply.AttemptID)
	if err != nil || snapshot.State != StateCompleted {
		t.Fatal("manifest submission did not complete")
	}
	runner := &controllerProbeRunner{runtimeFixture: fixture}
	fixture.runtime.dependencies.runner = runner
	return manager, runner
}

func readyControllerWorkloads() string {
	return strings.NewReplacer(`"Pending"`, `"Running"`, testWaitingContainer, `"ready":true,"state":{"running":{}}`).Replace(testControllerWorkloads)
}

func TestBoundControllerStatusAndRecovery(t *testing.T) {
	t.Parallel()
	manager, runner := controllerAfterApply(t)
	workloads, deployment := testControllerWorkloads, testControllerDeployment
	for _, test := range []struct {
		name, workloads, deployment string
		fail                        RuntimeOperation
		want                        Reason
		ready                       bool
	}{
		{"pull failed", workloads, deployment, "", ReasonControllerImagePullFailed, false},
		{"pull backoff", strings.Replace(workloads, "ErrImagePull", "ImagePullBackOff", 1), deployment, "", ReasonControllerImagePullFailed, false},
		{"late recovery", readyControllerWorkloads(), deployment, "", ReasonNone, true},
		{"pod pending", `{"items":[]}`, deployment, "", ReasonNone, false},
		{"unrelated reason", strings.Replace(workloads, "ErrImagePull", "CrashLoopBackOff", 1), deployment, "", ReasonNone, false},
		{"sidecar", strings.Replace(workloads, `"cluster-agent","state"`, `"sidecar","state"`, 1), deployment, "", ReasonNone, false},
		{"terminating", strings.Replace(workloads, `"uid":"pod"`, `"uid":"pod","deletionTimestamp":"2026-12-10T00:00:00Z"`, 1), deployment, "", ReasonNone, false},
		{"other replica set", strings.Replace(workloads, `"rs"`, `"old-rs"`, 1), deployment, "", ReasonNone, false},
		{"non-controller owner", strings.Replace(workloads, `"controller":true`, `"controller":false`, 1), deployment, "", ReasonNone, false},
		{"wrong namespace", strings.Replace(workloads, "personastack", "elsewhere", 1), deployment, "", ReasonNone, false},
		{"other deployment", workloads, strings.Replace(deployment, `"deploy"`, `"other"`, 1), "", ReasonNone, false},
		{"old revision", workloads, strings.Replace(deployment, `"2"`, `"3"`, 1), "", ReasonNone, false},
		{"pending rollout", workloads, strings.Replace(deployment, `"observedGeneration":3`, `"observedGeneration":2`, 1), "", ReasonNone, false},
		{"pod timeout", workloads, deployment, "probe_controller_pods", ReasonStatusUnavailable, false},
		{"deployment timeout", workloads, deployment, "probe_controller_deployment", ReasonStatusUnavailable, false},
		{"invalid response", "private-canary", deployment, "", ReasonStatusUnavailable, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			runner.t = t
			runner.workloads, runner.deployment, runner.failOperation = test.workloads, test.deployment, test.fail
			status, err := manager.RuntimeStatus(context.Background())
			if err != nil || status.Reason != test.want || !status.KubernetesAvailable || !status.Running || !status.Enabled || !status.Installed {
				t.Fatalf("unexpected machine status: %+v %v", status, err)
			}
			wantImage := testControllerImage
			if test.fail == "probe_controller_deployment" {
				wantImage = ""
			}
			if status.ControllerImage != wantImage || status.ControllerReady != test.ready {
				t.Fatalf("unexpected controller observation: %+v", status)
			}
			if test.want == ReasonNone && (status.Action != ActionNone || status.Message != "") {
				t.Fatal("stale failure retained after recovery")
			}
			if test.want != ReasonNone && (status.Action != ActionRetry || status.Message == "") {
				t.Fatal("missing retry guidance")
			}
			data, err := json.Marshal(status)
			if err != nil || strings.Contains(string(data), "private-canary") {
				t.Fatal("unsafe machine status")
			}
		})
	}
	data, err := json.Marshal(runner.runtime.Diagnostics())
	if err != nil || strings.Contains(string(data), "private-canary") {
		t.Fatal("unsafe diagnostics")
	}
}

func TestReadyControllerMustMatchFreshDeploymentAndPod(t *testing.T) {
	t.Parallel()
	manager, runner := controllerAfterApply(t)
	ready := readyControllerWorkloads()
	deployment := testControllerDeployment
	otherImage := strings.Replace(testControllerImage, "v1.2.3", "v1.2.4", 1)
	oldReplica := strings.Replace(testControllerTemplate, testControllerImage, otherImage, 1)
	for _, test := range []struct {
		name, workloads, deployment string
	}{
		{"old pod image", strings.Replace(ready, testControllerImage, otherImage, 1), deployment},
		{"image belongs to sidecar", strings.Replace(ready, `"cluster-agent","image"`, `"sidecar","image"`, 1), deployment},
		{"old replica image", strings.Replace(ready, testControllerTemplate, oldReplica, 1), deployment},
		{"other revision", strings.Replace(ready, `"2"`, `"1"`, 1), deployment},
		{"other owner", strings.Replace(ready, `"deploy"`, `"other"`, 1), deployment},
		{"old generation", ready, strings.Replace(deployment, `"observedGeneration":3`, `"observedGeneration":2`, 1)},
		{"terminating pod", strings.Replace(ready, `"uid":"pod"`, `"uid":"pod","deletionTimestamp":"2026-12-10T00:00:00Z"`, 1), deployment},
		{"terminating replica", strings.Replace(ready, `"uid":"rs",`, `"uid":"rs","deletionTimestamp":"2026-12-10T00:00:00Z",`, 1), deployment},
		{"unready container", strings.Replace(ready, `"ready":true`, `"ready":false`, 1), deployment},
		{"pending pod", strings.Replace(ready, `"Running"`, `"Pending"`, 1), deployment},
		{"terminated container", strings.Replace(ready, `"running"`, `"terminated"`, 1), deployment},
		{"ready sidecar", strings.Replace(ready, `"cluster-agent","ready"`, `"sidecar","ready"`, 1), deployment},
	} {
		t.Run(test.name, func(t *testing.T) {
			runner.t, runner.workloads, runner.deployment = t, test.workloads, test.deployment
			status, err := manager.RuntimeStatus(context.Background())
			if err != nil || status.ControllerReady || status.ControllerImage != testControllerImage || status.Reason != ReasonNone {
				t.Fatalf("stale rollout did not stay pending: %+v %v", status, err)
			}
		})
	}
}

func TestControllerReadinessForLANImage(t *testing.T) {
	t.Parallel()
	manager, runner := controllerAfterApply(t)
	const repo = "registry.ericgreer.info/personastack/cluster-agent:"
	const tag = "623bf10967f0"
	digest := "@sha256:" + strings.Repeat("b", 64)
	image := repo + tag + digest
	for _, test := range []struct {
		name, image string
		accepted    bool
	}{
		{"LAN candidate", image, true},
		{"unknown host", strings.Replace(image, "registry.ericgreer.info", "registry.invalid", 1), false},
		{"host suffix", strings.Replace(image, ".info/", ".info.invalid/", 1), false},
		{"missing digest", repo + tag, false},
		{"short digest", image[:len(image)-1], false},
		{"uppercase digest", repo + tag + "@sha256:" + strings.Repeat("B", 64), false},
		{"short tag", repo + tag[:11] + digest, false},
		{"uppercase tag", repo + strings.ToUpper(tag) + digest, false},
		{"release tag on LAN", repo + "v1.2.3" + digest, false},
		{"LAN tag on GHCR", "ghcr.io/personastack/cluster-agent:" + tag + digest, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			runner.t = t
			runner.deployment = strings.ReplaceAll(testControllerDeployment, testControllerImage, test.image)
			runner.workloads = strings.ReplaceAll(readyControllerWorkloads(), testControllerImage, test.image)
			status, err := manager.RuntimeStatus(context.Background())
			wantImage := ""
			if test.accepted {
				wantImage = test.image
			}
			if err != nil || status.ControllerImage != wantImage || status.ControllerReady != test.accepted || status.Reason != ReasonNone {
				t.Fatal("controller status did not enforce the LAN repository, source revision and digest")
			}
		})
	}
}

func TestControllerImageStatusDoesNotLeakOrReplayGuestData(t *testing.T) {
	t.Parallel()
	manager, runner := controllerAfterApply(t)
	runner.workloads, runner.deployment = readyControllerWorkloads(), testControllerDeployment
	status, err := manager.RuntimeStatus(context.Background())
	if err != nil || !status.ControllerReady || status.ControllerImage != testControllerImage {
		t.Fatal("current rollout did not report its immutable image")
	}
	data, err := json.Marshal(status)
	if err != nil || !strings.Contains(string(data), `"controller_image":"`+testControllerImage+`"`) || !strings.Contains(string(data), `"controller_ready":true`) {
		t.Fatal("private machine status omitted controller evidence")
	}
	runner.deployment, runner.failOperation = testControllerDeployment, "probe_kubernetes"
	status, err = manager.RuntimeStatus(context.Background())
	if err != nil || status.ControllerImage != "" || status.ControllerReady || status.Reason != ReasonStatusUnavailable {
		t.Fatal("failed guest observation exposed previous controller readiness")
	}
	runner.failOperation = ""
	for _, invalid := range []string{
		"", "ghcr.io/personastack/cluster-agent:v1.2.3", testControllerImage + "?private-canary",
		strings.Replace(testControllerImage, "ghcr.io", "private-canary", 1),
		strings.Replace(testControllerImage, "v1.2.3", "v1.2.3-"+strings.Repeat("b", 128), 1),
	} {
		runner.deployment = strings.Replace(testControllerDeployment, testControllerImage, invalid, 1)
		status, err = manager.RuntimeStatus(context.Background())
		if err != nil || status.ControllerImage != "" || status.ControllerReady {
			t.Fatal("untrusted or mutable workload entered machine status")
		}
	}
	runner.deployment = strings.Replace(testControllerDeployment, `"uid":"deploy"`, `"uid":"deploy","deletionTimestamp":"2026-12-10T00:00:00Z"`, 1)
	status, err = manager.RuntimeStatus(context.Background())
	if err != nil || status.ControllerImage != "" || status.ControllerReady || status.Reason != ReasonStatusUnavailable {
		t.Fatal("terminating deployment counted as a current controller")
	}
	runner.deployment = ""
	status, err = manager.RuntimeStatus(context.Background())
	if err != nil || status.ControllerImage != "" || status.ControllerReady || status.Reason != ReasonNone {
		t.Fatal("missing deployment prevented recovery or replayed prior controller evidence")
	}
}

func TestFreshResumeAllowsExplicitBoundUpdateAfterHelperRestart(t *testing.T) {
	t.Parallel()
	_, runner := controllerAfterApply(t)
	runner.workloads, runner.deployment = testControllerWorkloads, testControllerDeployment
	manager, err := NewManager(context.Background(), runner.runtime, nil)
	if err != nil {
		t.Fatal(err)
	}
	status, err := manager.RuntimeStatus(context.Background())
	if err != nil || status.Reason != ReasonControllerImagePullFailed || status.ControllerImage != testControllerImage {
		t.Fatal("helper restart lost the current pull failure")
	}
	runner.runtime.dependencies.runner = runner.runtimeFixture
	start, inputs := len(runner.calls), len(runner.inputs)
	scope := runtimeTestScope()
	resume, err := manager.Resume(scope)
	if err != nil {
		t.Fatal(err)
	}
	awaitTask(t, manager)
	apply, err := manager.Apply(scope, resume.AttemptID, runtimeTestBinding(), []byte("authorized update"))
	if err != nil {
		t.Fatal(err)
	}
	awaitTask(t, manager)
	snapshot, err := manager.Status(scope, apply.AttemptID)
	if err != nil || snapshot.State != StateCompleted || len(runner.inputs) != inputs+1 || runner.inputs[inputs] != "authorized update" {
		t.Fatal("authorized same-target manifest failed to apply once")
	}
	for _, command := range runner.calls[start:] {
		if command.Operation == "start_vm" || command.Operation == "bootstrap_kubernetes" || command.Operation == "apply_provisioner" {
			t.Fatalf("running retained VM changed during controller update: %s", command.Operation)
		}
	}
}
