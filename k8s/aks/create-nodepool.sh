#!/usr/bin/env bash
set -euo pipefail

: "${RESOURCE_GROUP:?Set RESOURCE_GROUP to the resource group of the cluster}"
: "${CLUSTER_NAME:?Set CLUSTER_NAME to an existing AKS cluster}"

# Priority can only be chosen when the pool is created. AKS taints a Spot pool itself,
# and job-patch.yaml tolerates that taint too.
PRIORITY=${PRIORITY:-Spot}
set --
if [[ "$PRIORITY" == "Spot" ]]; then
  # -1 pays up to the regular price, so only a capacity reclaim evicts a node.
  set -- --eviction-policy Delete --spot-max-price -1
fi

# Match MAX_NODES to the desired concurrency. AKS pool names allow no hyphens.
# The image and an index's 150Gi share the OS disk, which has to be a managed one because
# these VM sizes have no local disk big enough to hold it.
# AKS reserves memory by max pods: at 250, a 16 GiB node has no room for the Job's 12Gi.
az aks nodepool add \
  --resource-group "$RESOURCE_GROUP" \
  --cluster-name "$CLUSTER_NAME" \
  --name massingest \
  --mode User \
  --node-vm-size "${VM_SIZE:-Standard_D4s_v5}" \
  --node-osdisk-type Managed \
  --node-osdisk-size 300 \
  --max-pods 30 \
  --enable-cluster-autoscaler \
  --node-count 0 \
  --min-count 0 \
  --max-count "${MAX_NODES:-8}" \
  --node-taints mass-ingest=true:NoSchedule \
  --priority "$PRIORITY" \
  --output none \
  "$@"
