package localcluster

import (
	"context"
	"encoding/json"
	"time"
)

const controllerDeployment = "personastack-cluster-agent"

// Only decode identity, rollout, and waiting state. In particular, kubelet
// messages, image references and environment values must stay out of status.
type controllerObject struct {
	Kind     string `json:"kind"`
	Metadata struct {
		Name              string  `json:"name"`
		Namespace         string  `json:"namespace"`
		UID               string  `json:"uid"`
		Generation        int64   `json:"generation"`
		DeletionTimestamp *string `json:"deletionTimestamp"`
		Annotations       struct {
			Revision string `json:"deployment.kubernetes.io/revision"`
		} `json:"annotations"`
		OwnerReferences []struct {
			Controller bool   `json:"controller"`
			Kind       string `json:"kind"`
			UID        string `json:"uid"`
		} `json:"ownerReferences"`
	} `json:"metadata"`
	Status struct {
		ObservedGeneration int64 `json:"observedGeneration"`
		ContainerStatuses  []struct {
			Name  string `json:"name"`
			State struct {
				Waiting struct {
					Reason string `json:"reason"`
				} `json:"waiting"`
			} `json:"state"`
		} `json:"containerStatuses"`
	} `json:"status"`
}

func (object *controllerObject) active(kind string) bool {
	return object.Kind == kind && object.Metadata.Namespace == "personastack" &&
		object.Metadata.UID != "" && object.Metadata.DeletionTimestamp == nil
}

func (object *controllerObject) ownerUID(kind string) string {
	for _, ref := range object.Metadata.OwnerReferences {
		if ref.Controller && ref.Kind == kind {
			return ref.UID
		}
	}
	return ""
}

func (object *controllerObject) imagePullFailed() bool {
	for _, container := range object.Status.ContainerStatuses {
		reason := container.State.Waiting.Reason
		if container.Name == "cluster-agent" && (reason == "ErrImagePull" || reason == "ImagePullBackOff") {
			return true
		}
	}
	return false
}

type deploymentRevision struct {
	uid      string
	revision string
}

// Labels alone also select unrelated pods and stale rollout revisions.
func failingControllerRevisions(items []controllerObject) map[deploymentRevision]bool {
	failing := make(map[string]bool)
	for _, pod := range items {
		if pod.active("Pod") && pod.imagePullFailed() {
			failing[pod.ownerUID("ReplicaSet")] = true
		}
	}
	revisions := make(map[deploymentRevision]bool)
	for _, replica := range items {
		if !replica.active("ReplicaSet") || !failing[replica.Metadata.UID] {
			continue
		}
		uid := replica.ownerUID("Deployment")
		revision := replica.Metadata.Annotations.Revision
		if uid != "" && revision != "" {
			revisions[deploymentRevision{uid, revision}] = true
		}
	}
	return revisions
}

// A successful apply only submits the manifest. Recheck the bound VM on each
// passive status read so kubelet recovery never requires another enrollment.
func (runtime *Runtime) controllerPullReason(ctx context.Context) Reason {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	args := kubeArguments("get", "replicasets.apps,pods", "--namespace=personastack", "--selector=app="+controllerDeployment, "-o=json", "--request-timeout=2s")
	output, err := runtime.guest(ctx, "probe_controller_pods", args, nil, true)
	var workloads struct {
		Items []controllerObject `json:"items"`
	}
	if err != nil || json.Unmarshal(output.Stdout, &workloads) != nil || workloads.Items == nil {
		return ReasonStatusUnavailable
	}
	failing := failingControllerRevisions(workloads.Items)
	if len(failing) == 0 {
		return ReasonNone
	}

	args = kubeArguments("get", "deployment.apps/"+controllerDeployment, "--namespace=personastack", "-o=json", "--request-timeout=2s")
	output, err = runtime.guest(ctx, "probe_controller_deployment", args, nil, true)
	var deployment controllerObject
	if err != nil || json.Unmarshal(output.Stdout, &deployment) != nil || !deployment.active("Deployment") || deployment.Metadata.Name != controllerDeployment {
		return ReasonStatusUnavailable
	}
	if deployment.Metadata.Generation <= 0 || deployment.Status.ObservedGeneration != deployment.Metadata.Generation {
		return ReasonNone
	}
	if failing[deploymentRevision{deployment.Metadata.UID, deployment.Metadata.Annotations.Revision}] {
		return ReasonControllerImagePullFailed
	}
	return ReasonNone
}
