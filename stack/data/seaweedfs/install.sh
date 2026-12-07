#!/usr/bin/env bash
# seaweedfs — S3-compatible object storage, standing in for S3. Velero's backup
# target and Druid's deep storage; also available to projects. Production stores
# in S3 itself, so eks-gitops has no counterpart chart (docs/adr/0018).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../../cluster/kubeconfig.sh
. "${SCRIPT_DIR}/../../../cluster/kubeconfig.sh"
# shellcheck source=../../../cluster/deadline.sh
. "${SCRIPT_DIR}/../../../cluster/deadline.sh"

helm repo add seaweedfs https://seaweedfs.github.io/seaweedfs/helm --force-update >/dev/null
helm repo update seaweedfs >/dev/null

kubectl --request-timeout=60s create namespace seaweedfs --dry-run=client -o yaml | kubectl --request-timeout=60s apply -f -

deadline 900 helm upgrade --install seaweedfs seaweedfs/seaweedfs \
  --namespace seaweedfs \
  --version 4.56.0 \
  --values "${SCRIPT_DIR}/values.yaml" \
  --wait --timeout 10m
