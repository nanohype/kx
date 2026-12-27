#!/usr/bin/env bash
# kyverno-policies — the eks-gitops rules that hold a tenant's namespace, so a
# laptop refuses a team what a cluster refuses it.
#
# Two of the catalog's policy groups, read from the sibling eks-gitops checkout
# and applied unmodified: identity (whose ServiceAccount a tenant's pods, tokens
# and bindings may name) and networking (who may write its egress). The rules
# match the labels the eks-agent-platform operator puts on a namespace it
# creates for a Platform, where they refuse an egress rule from anyone but the
# operator. A namespace made by hand is held to none of them. networking also
# holds inject-adopt-lb-subnets, which reads a ConfigMap kx does not write and so
# changes nothing.
#
# supply-chain is left out: it verifies image signatures, and kx builds the
# operator image itself, unsigned. pod-security-standards and best-practices
# only audit in the catalog's development overlay, so they refuse nothing here.
#
# What the rules refuse of the other slices, in a tenant's namespace only:
#   - a CloudNativePG Cluster or Pooler, whose pods run under an account named
#     for it. One that sets serviceAccountName: tenant-runtime is admitted;
#   - every External Secrets kind, whichever provider it names;
#   - a Velero restore of the namespace, where it writes a policy that declares
#     egress or a pod under another account than tenant-runtime.
#
# The rules fail closed, as on a cluster: while Kyverno cannot answer, every
# NetworkPolicy write in a tenant's namespace is refused, the operator's
# included.
#
# No uninstall.sh. Kyverno's chart templates the CRDs these policies are
# instances of, so the slice's `helm uninstall kyverno` takes them with it.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../../cluster/kubeconfig.sh
. "${SCRIPT_DIR}/../../../cluster/kubeconfig.sh"

# Sibling eks-gitops checkout, applied as it stands. Resolves relative to kx's
# repo location (kx/stack/security/kyverno-policies → ../../../../eks-gitops).
# Override via env if your repos live elsewhere.
GITOPS_REPO="${KX_EKS_GITOPS_DIR:-${SCRIPT_DIR}/../../../../eks-gitops}"

RENDERED="$(mktemp)"
trap 'rm -f "${RENDERED}"' EXIT

# Both groups are rendered before either is applied, so a checkout missing one
# leaves the cluster as it was. development is the overlay a cluster of that
# environment syncs; for these two groups every overlay renders the same rules.
for group in identity networking; do
  overlay="${GITOPS_REPO}/policies/kyverno/${group}/overlays/development"
  if [ ! -d "${overlay}" ]; then
    echo "the eks-gitops ${group} policies were not found at ${overlay}" >&2
    echo "set KX_EKS_GITOPS_DIR to your eks-gitops checkout, on a current main" >&2
    exit 1
  fi
  echo "---" >>"${RENDERED}"
  kubectl --request-timeout=60s kustomize "${overlay}" >>"${RENDERED}"
done

kubectl --request-timeout=60s apply -f "${RENDERED}"

# A policy Kyverno has not taken up refuses nothing and says nothing. A CEL
# policy reports readiness as a boolean rather than as a condition named Ready,
# so the wait reads that field.
kubectl --request-timeout=60s wait --for=jsonpath='{.status.conditionStatus.ready}'=true \
  -f "${RENDERED}" --timeout=120s
