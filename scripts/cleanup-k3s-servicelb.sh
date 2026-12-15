#!/usr/bin/env bash
# Remove what k3s ServiceLB leaves behind once it is disabled in
# /etc/rancher/k3s/config.yaml (cilium mode with Cilium's L2 pool):
#   * the svclb DaemonSets/pods that bind the node's hostPorts (80, 2222) and
#     would keep answering on the node IP next to Cilium's announced IPs;
#   * the svccontroller.k3s.cattle.io finalizer on LoadBalancer Services. With
#     the servicelb controller gone nothing clears it, so those Services could
#     never be deleted again.
#
# Idempotent, and harmless while ServiceLB is still enabled: k3s recreates the
# pods until its config disables the controller.
#
#   scripts/cleanup-k3s-servicelb.sh
set -euo pipefail

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

kubectl get nodes >/dev/null 2>&1 \
  || { printf 'cannot reach the cluster; set KUBECONFIG (k3s: /etc/rancher/k3s/k3s.yaml)\n' >&2; exit 1; }

kubectl -n kube-system get ds,pods -o name 2>/dev/null | grep '/svclb-' |
  xargs -r -n1 kubectl -n kube-system delete --wait=false >/dev/null 2>&1 || true

command -v jq >/dev/null 2>&1 || { log "jq missing; skipping the finalizer sweep"; exit 0; }
kubectl get svc -A -o json 2>/dev/null |
  jq -r '.items[]
    | select((.metadata.finalizers // []) | index("svccontroller.k3s.cattle.io"))
    | "\(.metadata.namespace)/\(.metadata.name)"' |
  while read -r ref; do
    [ -n "$ref" ] || continue
    ns="${ref%%/*}" name="${ref#*/}"
    log "stripping the k3s servicelb finalizer from $ref"
    kubectl -n "$ns" patch svc "$name" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null || true
  done
