#!/usr/bin/env bash
# Is this node still reachable on the address everything pins it to?
#
# Read-only health check for the node's own identity, the failure that looks like
# "DNS is broken": NODE_IP is baked into the host resolver drop-in, /etc/hosts and
# the CoreDNS NodePort, while k3s advertises whatever address it picked at start
# time (unless scripts/pin-k3s-node-ip.sh pinned it). When those two disagree the
# zone goes quiet and k3s logs `no route to host` against its own retired IP.
#
# Exit codes, so callers can tell a dead node identity from a flaky query:
#   0  the host owns NODE_IP and the cluster registers the node on it
#   1  the host and/or the cluster disagree with NODE_IP (fix the address, rerun)
#   2  the address is right but the DNS NodePort did not answer
#
#   bash scripts/check-node-ip.sh
#   NODE_IP=192.168.100.5 DNS_NODE_PORT=31053 bash scripts/check-node-ip.sh
set -euo pipefail

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$REPO_DIR/config.env}"
# An address given on the command line wins over config.env, so the checker can
# be pointed at an address config.env does not (yet) hold.
ENV_NODE_IP="${NODE_IP:-}"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  set -a; . "$CONFIG_FILE"; set +a
fi
NODE_IP="${ENV_NODE_IP:-${NODE_IP:-}}"
DNS_NODE_PORT="${DNS_NODE_PORT:-31053}"
if [ -z "${GITLAB_HOST:-}" ] && [ -n "${LOCAL_DOMAIN:-}" ]; then
  GITLAB_HOST="gitlab.${LOCAL_DOMAIN#gitlab.}"
fi
# Cluster access without a root shell: k3s writes its admin kubeconfig 0644 when
# the bootstrap set write-kubeconfig-mode, so the operator can read it directly.
[ -n "${KUBECONFIG:-}" ] || [ ! -r /etc/rancher/k3s/k3s.yaml ] || export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

if [ -z "$NODE_IP" ]; then
  NODE_IP="$("$REPO_DIR/scripts/get-host-ip.sh" 2>/dev/null || true)"
  [ -n "$NODE_IP" ] || { echo "NODE_IP unset and auto-detect failed" >&2; exit 1; }
  warn "NODE_IP unset in config.env; checking the detected address $NODE_IP"
fi

rc=0

# Addresses the node can be reached on, minus the virtual ones (bridges, CNI and
# tunnel devices answer on their own subnets and say nothing about identity).
log "host addresses (NODE_IP=$NODE_IP)"
mapfile -t addrs < <(ip -4 -o addr show scope global 2>/dev/null \
  | awk '$2 !~ /^(lo|docker[0-9]*|br-[0-9a-f]+|veth.*|cni.*|flannel.*|cilium.*|lxc.*|kube.*|tap.*|onsight)$/ {printf "%s %s\n", $2, $4}')
if [ "${#addrs[@]}" -eq 0 ]; then
  warn "no global IPv4 on a physical interface"
  exit 1
fi
for line in "${addrs[@]}"; do
  printf '   %-14s %s\n' "${line%% *}" "${line##* }"
done
if [ "${#addrs[@]}" -gt 1 ]; then
  warn "${#addrs[@]} candidate addresses: which one k3s advertises is a boot race unless node-ip is pinned"
fi
if ! printf '%s\n' "${addrs[@]}" | awk '{print $2}' | cut -d/ -f1 | grep -qx "$NODE_IP"; then
  warn "this host does not own $NODE_IP: the resolver route and the NodePort pointing at it are dead"
  rc=1
fi

# Where the addresses come from. Two profiles handing the same host a static
# address in NODE_IP's subnet is the boot-time race that moves the node, so this
# is worth reading even when the host currently owns NODE_IP: it says what the
# next boot can do. Read-only here; scripts/fix-node-ip.sh is what changes it.
if [ -x "$REPO_DIR/scripts/list-node-candidate-profiles.sh" ]; then
  candidates="$(SUBNET="$(printf '%s' "$NODE_IP" | cut -d. -f1-3)" \
    bash "$REPO_DIR/scripts/list-node-candidate-profiles.sh" 2>/dev/null || true)"
  if [ -n "$candidates" ]; then
    log "profiles with a static address in $(printf '%s' "$NODE_IP" | cut -d. -f1-3).0/24"
    printf '%s\n' "$candidates" \
      | awk 'BEGIN{FS="\t"} {printf "   %-18s autoconnect=%-8s %-9s %s\n", $1, $2, ($3 == "yes" ? "[active]" : "-"), $4}'
    rivals="$(printf '%s\n' "$candidates" | awk 'BEGIN{FS="\t"} $1 != ip && $1 != ip"/24" {print $4}' ip="$NODE_IP")"
    if [ -n "$rivals" ]; then
      warn "rival profile(s) claim another address in the subnet: $(printf '%s\n' "$rivals" | tr '\n' ' ')"
      warn "   if NM activates one at boot the node moves off $NODE_IP: sudo bash $REPO_DIR/scripts/fix-node-ip.sh"
    fi
  fi
fi

# The address the cluster actually registered.
if command -v kubectl >/dev/null 2>&1; then
  log "cluster view"
  registered="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}={.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null || true)"
  if [ -z "$registered" ]; then
    warn "cannot read the node objects: is k3s up and the kubecontext reachable?"
    rc=2
  else
    printf '%s\n' "$registered" | sed 's/^/   /'
    if printf '%s\n' "$registered" | grep -q "=${NODE_IP}$"; then
      :
    else
      warn "the node registers on something other than $NODE_IP: k3s picked another address at start"
      warn "   fix: sudo bash $REPO_DIR/scripts/fix-node-ip.sh"
      rc=1
    fi
  fi
else
  warn "no kubectl: skipped the cluster-side check"
fi

# The path the host itself uses: NODE_IP:DNS_NODE_PORT is the zone's only resolver.
if [ "$rc" -eq 0 ] && command -v dig >/dev/null 2>&1 && [ -n "$GITLAB_HOST" ]; then
  log "zone over ${NODE_IP}:${DNS_NODE_PORT}"
  answered="$(dig +short +time=2 +tries=1 "@${NODE_IP}" -p "${DNS_NODE_PORT}" "$GITLAB_HOST" 2>/dev/null | head -n1)"
  if [ -n "$answered" ]; then
    printf '   %s -> %s\n' "$GITLAB_HOST" "$answered"
  else
    warn "CoreDNS did not answer on ${NODE_IP}:${DNS_NODE_PORT} (the address the host resolver routes the zone to)"
    warn "   node side is fine, so look at the Service/pod: kubectl -n ${DNS_NAMESPACE:-local-dns} get svc,pods -o wide"
    rc=2
  fi
fi

[ "$rc" -eq 0 ] && log "node address consistent: $NODE_IP"
exit "$rc"
