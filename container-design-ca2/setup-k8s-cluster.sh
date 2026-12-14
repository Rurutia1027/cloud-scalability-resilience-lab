#!/bin/sh
# Create the kind cluster (1 control-plane + 2 workers). Same command as
# Hands-on-Lab.Portable-K8S-Lab/setup-k8s-cluster.sh, made runnable from any directory.
cd "$(dirname "$0")" || exit 1

CLUSTER_NAME="kind-local-k8s"

kind create cluster --name "$CLUSTER_NAME" --config configs/kind-config.yaml
