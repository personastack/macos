#!/bin/sh
set -eu

# Catch a stale app or helper copied into an otherwise valid signed bundle.
# Native tests own the protocol behavior. This check never starts either process.
require_marker() {
  if ! LC_ALL=C grep -aFq "$2" "$1"; then
    printf '%s\n' "Missing managed cluster bridge marker $2 in $1" >&2
    exit 1
  fi
}
require_marker "$1" personastackLocalCluster
require_marker "$1" managed_mac_eligibility
require_marker "$1" cluster_agent_image
require_marker "$1" controller_update_required
require_marker "$1" controller_image_pull_failed
require_marker "$2" local_cluster_control_version
require_marker "$2" local_cluster_runtime_status
require_marker "$2" 'json:"controller_image,omitempty"'
require_marker "$2" 'json:"controller_ready"'
require_marker "$2" controller_image_pull_failed
