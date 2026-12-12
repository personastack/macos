package localcluster

import (
	"context"
	"encoding/json"
	"regexp"
	"time"
)

const controllerDeployment = "personastack-cluster-agent"

// Private status accepts only the immutable release and LAN controller
// reference formats. Swift still compares the exact API-selected image.
const maxControllerImageLength = len("ghcr.io/personastack/cluster-agent:") + 128 + len("@sha256:") + 64

var controllerImagePattern = regexp.MustCompile(`^(` +
	`ghcr\.io/personastack/cluster-agent:v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)*)?` +
	`|registry\.ericgreer\.info/personastack/cluster-agent:[a-f0-9]{12}` +
	`)@sha256:[a-f0-9]{64}$`)

type controllerContainers []struct {
	Name  string `json:"name"`
	Image string `json:"image"`
}

func (containers controllerContainers) image() string {
	for _, container := range containers {
		if container.Name == "cluster-agent" {
			return container.Image
		}
	}
	return ""
}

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
	Spec struct {
		Containers controllerContainers `json:"containers"`
		Template   struct {
			Spec struct {
				Containers controllerContainers `json:"containers"`
			} `json:"spec"`
		} `json:"template"`
	} `json:"spec"`
	Status struct {
		Phase              string `json:"phase"`
		ObservedGeneration int64  `json:"observedGeneration"`
		ContainerStatuses  []struct {
			Name  string `json:"name"`
			Ready bool   `json:"ready"`
			State struct {
				Running *struct{} `json:"running"`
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

func (pod *controllerObject) containerStatus() (bool, Reason) {
	for _, container := range pod.Status.ContainerStatuses {
		if container.Name != "cluster-agent" {
			continue
		}
		reason := container.State.Waiting.Reason
		if reason == "ErrImagePull" || reason == "ImagePullBackOff" {
			return false, ReasonControllerImagePullFailed
		}
		return pod.Status.Phase == "Running" && container.Ready && container.State.Running != nil, ReasonNone
	}
	return false, ReasonNone
}

// The app selector alone also selects stale revisions and unrelated pods.
// Match both controller UIDs and every spec image in the current rollout.
func (deployment *controllerObject) rolloutStatus(items []controllerObject, image string) (bool, Reason) {
	replicas := make(map[string]bool)
	for _, replica := range items {
		if replica.active("ReplicaSet") && replica.ownerUID("Deployment") == deployment.Metadata.UID &&
			replica.Metadata.Annotations.Revision == deployment.Metadata.Annotations.Revision &&
			replica.Spec.Template.Spec.Containers.image() == image {
			replicas[replica.Metadata.UID] = true
		}
	}
	ready := false
	for _, pod := range items {
		if !pod.active("Pod") || !replicas[pod.ownerUID("ReplicaSet")] || pod.Spec.Containers.image() != image {
			continue
		}
		running, reason := pod.containerStatus()
		if reason != ReasonNone {
			return false, reason
		}
		ready = ready || running
	}
	return ready, ReasonNone
}

// A successful apply only submits the manifest. Recheck the bound VM on each
// passive status read so kubelet recovery never requires another enrollment.
func (runtime *Runtime) controllerStatus(ctx context.Context) (string, bool, Reason) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	args := kubeArguments("get", "deployment.apps/"+controllerDeployment, "--namespace=personastack", "--ignore-not-found", "-o=json", "--request-timeout=2s")
	output, err := runtime.guest(ctx, "probe_controller_deployment", args, nil, true)
	if err != nil {
		return "", false, ReasonStatusUnavailable
	}
	if len(output.Stdout) == 0 {
		// A binding can persist before a failed or interrupted first apply.
		return "", false, ReasonNone
	}
	var deployment controllerObject
	err = json.Unmarshal(output.Stdout, &deployment)
	if err != nil || !deployment.active("Deployment") || deployment.Metadata.Name != controllerDeployment {
		return "", false, ReasonStatusUnavailable
	}
	image := deployment.Spec.Template.Spec.Containers.image()
	if len(image) > maxControllerImageLength || !controllerImagePattern.MatchString(image) {
		return "", false, ReasonNone
	}
	if deployment.Metadata.Generation <= 0 || deployment.Status.ObservedGeneration != deployment.Metadata.Generation || deployment.Metadata.Annotations.Revision == "" {
		return image, false, ReasonNone
	}
	args = kubeArguments("get", "replicasets.apps,pods", "--namespace=personastack", "--selector=app="+controllerDeployment, "-o=json", "--request-timeout=2s")
	output, err = runtime.guest(ctx, "probe_controller_pods", args, nil, true)
	var workloads struct {
		Items []controllerObject `json:"items"`
	}
	if err != nil || json.Unmarshal(output.Stdout, &workloads) != nil || workloads.Items == nil {
		return image, false, ReasonStatusUnavailable
	}
	ready, reason := deployment.rolloutStatus(workloads.Items, image)
	return image, ready, reason
}
