#!/usr/bin/env bash
# Install/upgrade Cilium as the cluster CNI + Gateway API provider (phase 15).
# Runs whenever K3S_CNI=cilium; k3s was installed by phase 10 with
# --flannel-backend=none, so nodes stay NotReady until this script installs
# the Cilium CNI. Everything after phase 15 needs that.
#
#   scripts/ensure-cilium.sh            # idempotent helm install + wait
#   DRY=1 scripts/ensure-cilium.sh      # print what would run
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="$REPO_DIR/config.env"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  set -a; . "$CONFIG_FILE"; set +a
fi

DRY="${DRY:-0}"
K3S_CNI="${K3S_CNI:-flannel}"
GATEWAY_PROVIDER="${GATEWAY_PROVIDER:-$([ "$K3S_CNI" = cilium ] && printf cilium || printf envoy)}"
CILIUM_POD_CIDR="${CILIUM_POD_CIDR:-10.42.0.0/16}"
CILIUM_HUBBLE_UI="${CILIUM_HUBBLE_UI:-true}"
CILIUM_GATEWAY_CLASS="${CILIUM_GATEWAY_CLASS:-cilium}"
CILIUM_CHART_REPO_URL="${CILIUM_CHART_REPO_URL:-https://helm.cilium.io/}"
# L2 announcements + LB IPAM (see cilium/l2.yaml). GATEWAY_LB_IP is the address
# the shared edge Gateway pins; the pool must contain it.
CILIUM_L2_ENABLED="${CILIUM_L2_ENABLED:-true}"
LB_POOL_NAME="${LB_POOL_NAME:-local-l2}"
LB_POOL_START="${LB_POOL_START:-}"
LB_POOL_STOP="${LB_POOL_STOP:-}"
LB_ANNOUNCE_INTERFACE="${LB_ANNOUNCE_INTERFACE:-}"
GATEWAY_LB_IP="${GATEWAY_LB_IP:-}"
OUTPUT_DIR="$REPO_DIR/.bootstrap-output"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31mXX\033[0m %s\n' "$*" >&2; exit 1; }

if [ "$K3S_CNI" != cilium ]; then
  [ "$DRY" = 1 ] && printf '   [dry] K3S_CNI=%s -> skip Cilium\n' "$K3S_CNI"
  exit 0
fi
CILIUM_VERSION="${CILIUM_VERSION:?set CILIUM_VERSION (cilium/cilium helm chart version) in config.env}"
# GATEWAY_PROVIDER=envoy on a Cilium-CNI cluster is valid: Cilium stays the
# CNI and the chart's bundled Envoy Gateway serves the Gateway API. The CRD
# script below installs the right CRD set for either provider.

if [ "$DRY" = 1 ]; then
  printf '   [dry] Gateway API CRDs (TCPRoute), then helm upgrade --install cilium %s -n kube-system (CNI + Gateway API + Hubble)\n' "$CILIUM_VERSION"
  if [ "$CILIUM_L2_ENABLED" = "true" ]; then
    printf '   [dry] apply CiliumLoadBalancerIPPool + CiliumL2AnnouncementPolicy %s (LB_IPAM, GATEWAY_LB_IP=%s)\n' \
      "${LB_POOL_NAME:-local-l2}" "${GATEWAY_LB_IP:-unset}"
  else
    printf '   [dry] CILIUM_L2_ENABLED=false -> remove the pool/policy, LoadBalancer Services go back to k3s ServiceLB\n'
  fi
  exit 0
fi

command -v helm >/dev/null 2>&1 || die "missing dependency: helm"
command -v envsubst >/dev/null 2>&1 || die "missing dependency: envsubst"
kubectl get nodes >/dev/null 2>&1 \
  || die "cannot reach the k3s API; run phase 10 first (and ensure-k3s exposes the kubeconfig)"

# A live CNI swap (flannel -> Cilium) on an existing cluster leaves the pod
# network broken; it requires the fresh install path instead.
if kubectl -n kube-system get ds kube-flannel >/dev/null 2>&1; then
  die "cluster was created with flannel; switching CNI requires a fresh cluster: sudo bash scripts/teardown-k3s.sh && ./bootstrap-all.sh"
fi

# kubeProxyReplacement=true conflicts with a running kube-proxy. The root
# commands (phase 10) disable kube-proxy in /etc/rancher/k3s/config.yaml and
# delete the DaemonSet; hitting this means they have not run since the switch.
if kubectl -n kube-system get ds kube-proxy >/dev/null 2>&1; then
  die "k3s kube-proxy is still running; Cilium must own the Service data path. Rerun ./bootstrap-all.sh (root commands add 'disable: kube-proxy' and restart k3s), or by hand: add 'disable: kube-proxy' to /etc/rancher/k3s/config.yaml, sudo systemctl restart k3s, kubectl -n kube-system delete ds kube-proxy"
fi

# TCPRoute v1 (GitLab Shell) must exist BEFORE Cilium starts: its gateway
# controller probes the CRD once at boot and only enables TCPRoute when
# present. The same script also covers the Envoy Gateway CRDs for envoy mode.
GATEWAY_PROVIDER="$GATEWAY_PROVIDER" "$REPO_DIR/scripts/install-gitlab-gateway-crds.sh"

values="$OUTPUT_DIR/cilium-values.yaml"
mkdir -p "$OUTPUT_DIR"
export CILIUM_POD_CIDR CILIUM_HUBBLE_UI CILIUM_L2_ENABLED
envsubst '$CILIUM_POD_CIDR $CILIUM_HUBBLE_UI $CILIUM_L2_ENABLED' < "$REPO_DIR/cilium/values.yaml" > "$values"

# --- Cilium L2 announcements + LB IPAM pool --------------------------------
# The pool is what lets each Gateway own a routable address (and therefore its
# own port 80) instead of sharing the node IP through k3s ServiceLB. Pool
# bounds are derived from GATEWAY_LB_IP when unset, so one config line is
# enough: <ip> becomes the first address of a 10-wide range.
ipv4_to_int() { local IFS=.; set -- $1; echo $(( ($1<<24)+($2<<16)+($3<<8)+$4 )); }
int_to_ipv4() { echo "$(( $1>>24 )).$(( ($1>>16)&255 )).$(( ($1>>8)&255 )).$(( $1&255 ))"; }

ensure_l2_pool() {
  if [ "$CILIUM_L2_ENABLED" != "true" ]; then
    # Hand LoadBalancer Services back to k3s ServiceLB: without the pool and
    # the announcement policy Cilium stops claiming them.
    log "L2 announcements disabled; removing pool/policy $LB_POOL_NAME when present"
    kubectl delete ciliuml2announcementpolicies.cilium.io "$LB_POOL_NAME" --ignore-not-found >/dev/null 2>&1 || true
    kubectl delete ciliumloadbalancerippools.cilium.io "$LB_POOL_NAME" --ignore-not-found >/dev/null 2>&1 || true
    return 0
  fi

  [ -n "$GATEWAY_LB_IP" ] || die "CILIUM_L2_ENABLED=true needs GATEWAY_LB_IP: a free IPv4 on the LAN that k3s ServiceLB never claims"
  local start_int stop_int
  LB_POOL_START="${LB_POOL_START:-$GATEWAY_LB_IP}"
  start_int="$(ipv4_to_int "$LB_POOL_START")"
  LB_POOL_STOP="${LB_POOL_STOP:-$(int_to_ipv4 $(( start_int + 9 )))}"
  stop_int="$(ipv4_to_int "$LB_POOL_STOP")"
  [ "$start_int" -le "$stop_int" ] || die "LB_POOL_START ($LB_POOL_START) must be <= LB_POOL_STOP ($LB_POOL_STOP)"

  local gw_int
  gw_int="$(ipv4_to_int "$GATEWAY_LB_IP")"
  [ "$gw_int" -ge "$start_int" ] && [ "$gw_int" -le "$stop_int" ] \
    || die "GATEWAY_LB_IP=$GATEWAY_LB_IP is outside the pool $LB_POOL_START-$LB_POOL_STOP"
  if [ -n "${NODE_IP:-}" ]; then
    local node_int
    node_int="$(ipv4_to_int "$NODE_IP")"
    { [ "$node_int" -lt "$start_int" ] || [ "$node_int" -gt "$stop_int" ]; } \
      || die "the pool $LB_POOL_START-$LB_POOL_STOP contains NODE_IP=$NODE_IP; Cilium would announce the node's own address"
  fi

  if [ -z "$LB_ANNOUNCE_INTERFACE" ]; then
    # The interface carrying the default route is the one that must answer ARP.
    LB_ANNOUNCE_INTERFACE="$(ip -4 route get 1.1.1.1 2>/dev/null \
      | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  fi
  [ -n "$LB_ANNOUNCE_INTERFACE" ] || LB_ANNOUNCE_INTERFACE=".*"

  # Collision check: an IP that already answers on the LAN would black-hole
  # GitLab once Cilium announces it. Skipped when Cilium already advertises it
  # (a rerun must not fail on its own allocation).
  if command -v ping >/dev/null 2>&1 && ! ping -c1 -W1 "$GATEWAY_LB_IP" >/dev/null 2>&1; then
    log "L2: pool $LB_POOL_NAME = $LB_POOL_START-$LB_POOL_STOP on $LB_ANNOUNCE_INTERFACE, Gateway IP $GATEWAY_LB_IP is free"
  elif kubectl get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}' 2>/dev/null |
       grep -qx "$GATEWAY_LB_IP"; then
    warn "L2: $GATEWAY_LB_IP already assigned to a LoadBalancer Service in this cluster - assumed ours"
  else
    die "$GATEWAY_LB_IP already answers on the LAN. Pick another GATEWAY_LB_IP (and keep LB_POOL_* around it)"
  fi

  export LB_POOL_NAME LB_POOL_START LB_POOL_STOP LB_ANNOUNCE_INTERFACE
  envsubst '$LB_POOL_NAME $LB_POOL_START $LB_POOL_STOP $LB_ANNOUNCE_INTERFACE' \
    < "$REPO_DIR/cilium/l2.yaml" | kubectl apply -f -
  kubectl get ciliumloadbalancerippools.cilium.io,ciliuml2announcementpolicies.cilium.io "$LB_POOL_NAME"
}

log "installing Cilium $CILIUM_VERSION (CNI + Gateway API)"
helm repo add cilium "$CILIUM_CHART_REPO_URL" --force-update >/dev/null
helm upgrade --install cilium cilium/cilium \
  --version "$CILIUM_VERSION" \
  --namespace kube-system \
  --values "$values" \
  --wait --timeout 15m

# The agents must be running the new l2announcements config before they can
# lead an announcement, so this runs after the helm wait.
ensure_l2_pool

# The Cilium operator creates and accepts the GatewayClass once its agents
# are up; the GitLab Gateway in phase 40 cannot Program without it.
log "waiting for GatewayClass $CILIUM_GATEWAY_CLASS"
for _ in $(seq 1 24); do
  kubectl get gatewayclass "$CILIUM_GATEWAY_CLASS" >/dev/null 2>&1 && break
  sleep 5
done
kubectl get gatewayclass "$CILIUM_GATEWAY_CLASS" >/dev/null 2>&1 \
  || die "GatewayClass $CILIUM_GATEWAY_CLASS was not created; check 'kubectl -n kube-system logs deploy/cilium-operator'"
kubectl wait --for=condition=Accepted "gatewayclass/$CILIUM_GATEWAY_CLASS" --timeout=120s \
  || warn "GatewayClass $CILIUM_GATEWAY_CLASS not Accepted yet; check 'kubectl describe gatewayclass/$CILIUM_GATEWAY_CLASS'"

log "Cilium $CILIUM_VERSION ready; nodes should turn Ready now"
kubectl wait --for=condition=Ready node --all --timeout=180s \
  || warn "some nodes are still NotReady; check 'kubectl describe node' and 'kubectl -n kube-system logs -l k8s-app=cilium'"
