package localcluster

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

const testControllerWorkloads = `{"kind":"List","items":[
  {"kind":"Pod","metadata":{"namespace":"personastack","uid":"pod",
    "ownerReferences":[{"controller":true,"kind":"ReplicaSet","uid":"rs"}]},
    "status":{"containerStatuses":[{"name":"cluster-agent","state":{"waiting":{
      "reason":"ErrImagePull","message":"private-canary ImagePullBackOff"}}}]}},
  {"kind":"ReplicaSet","metadata":{"namespace":"personastack","uid":"rs",
    "annotations":{"deployment.kubernetes.io/revision":"2"},
    "ownerReferences":[{"controller":true,"kind":"Deployment","uid":"deploy"}]}}
]}`

const testControllerDeployment = `{"kind":"Deployment","metadata":{
  "name":"personastack-cluster-agent","namespace":"personastack","uid":"deploy",
  "generation":3,"annotations":{"deployment.kubernetes.io/revision":"2"}},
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
		args = kubeArguments("get", "deployment.apps/personastack-cluster-agent", "--namespace=personastack", "-o=json", "--request-timeout=2s")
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
	if err != nil || status.Reason != ReasonNone || !status.KubernetesAvailable {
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

func TestBoundControllerStatusAndRecovery(t *testing.T) {
	t.Parallel()
	manager, runner := controllerAfterApply(t)
	workloads, deployment := testControllerWorkloads, testControllerDeployment
	for _, test := range []struct {
		name, workloads, deployment string
		fail                        RuntimeOperation
		want                        Reason
	}{
		{"pull failed", workloads, deployment, "", ReasonControllerImagePullFailed},
		{"pull backoff", strings.Replace(workloads, "ErrImagePull", "ImagePullBackOff", 1), deployment, "", ReasonControllerImagePullFailed},
		{"late recovery", strings.Replace(workloads, `"waiting"`, `"running"`, 1), deployment, "", ReasonNone},
		{"pod pending", `{"items":[]}`, deployment, "", ReasonNone},
		{"unrelated reason", strings.Replace(workloads, "ErrImagePull", "CrashLoopBackOff", 1), deployment, "", ReasonNone},
		{"sidecar", strings.Replace(workloads, "cluster-agent", "sidecar", 1), deployment, "", ReasonNone},
		{"terminating", strings.Replace(workloads, `"uid":"pod"`, `"uid":"pod","deletionTimestamp":"2026-12-10T00:00:00Z"`, 1), deployment, "", ReasonNone},
		{"other replica set", strings.Replace(workloads, `"rs"`, `"old-rs"`, 1), deployment, "", ReasonNone},
		{"non-controller owner", strings.Replace(workloads, `"controller":true`, `"controller":false`, 1), deployment, "probe_controller_deployment", ReasonNone},
		{"wrong namespace", strings.Replace(workloads, "personastack", "elsewhere", 1), deployment, "", ReasonNone},
		{"other deployment", workloads, strings.Replace(deployment, `"deploy"`, `"other"`, 1), "", ReasonNone},
		{"old revision", workloads, strings.Replace(deployment, `"2"`, `"3"`, 1), "", ReasonNone},
		{"pending rollout", workloads, strings.Replace(deployment, `"observedGeneration":3`, `"observedGeneration":2`, 1), "", ReasonNone},
		{"pod timeout", workloads, deployment, "probe_controller_pods", ReasonStatusUnavailable},
		{"deployment timeout", workloads, deployment, "probe_controller_deployment", ReasonStatusUnavailable},
		{"invalid response", "private-canary", deployment, "", ReasonStatusUnavailable},
	} {
		t.Run(test.name, func(t *testing.T) {
			runner.t = t
			runner.workloads, runner.deployment, runner.failOperation = test.workloads, test.deployment, test.fail
			status, err := manager.RuntimeStatus(context.Background())
			if err != nil || status.Reason != test.want || !status.KubernetesAvailable || !status.Running || !status.Enabled || !status.Installed {
				t.Fatalf("unexpected machine status: %+v %v", status, err)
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
