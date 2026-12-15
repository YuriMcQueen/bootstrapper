#!/usr/bin/env bash
# Destroy the local k3s cluster and revert the host changes this bootstrapper
# made, so phase 10's detect/install path can be tested from a clean slate.
#
# DESTRUCTIVE: removes the k3s server + all workloads (GitLab, Flux, local-dns)
# and all cluster data. Run only against a disposable VM / interview demo box.
#
#   sudo bash scripts/teardown-k3s.sh
set -euo pipefail

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo bash $0" >&2; exit 1; }

# Zone from config.env (LOCAL_DOMAIN), like every other script; ZONE= wins.
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="$REPO_DIR/config.env"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  set -a; . "$CONFIG_FILE"; set +a
fi
ZONE="${ZONE:-${LOCAL_DOMAIN:-example.internal}}"
# Cluster/user/context names scripts/install-kubeconfig.sh merged in.
KUBE_CONTEXT="${KUBE_CONTEXT:-k3s-local}"
# update-root-dns-resolver.sh names the drop-in with dashes (krk-internal.conf).
RESOLVED_DROPIN="/etc/systemd/resolved.conf.d/${ZONE//./-}.conf"
ROOT_MARKER="/etc/${ZONE}-bootstrap-root"

# 1) Stop services before uninstalling.
log "stopping k3s services"
systemctl stop k3s k3s-agent >/dev/null 2>&1 || true

# Drop only this cluster's own entries: ~/.kube/config may hold unrelated clusters
# that a plain `rm -f` would destroy. This needs kubectl, so it has to run before
# the k3s uninstaller below removes it.
drop_local_context() { # <kubeconfig file>
  local f="$1"
  [ -n "$f" ] && [ -f "$f" ] || return 0
  if ! command -v kubectl >/dev/null 2>&1; then
    printf '   !! kubectl is gone: left the %s entries of %s behind\n' "$KUBE_CONTEXT" "$f"
    return 0
  fi
  kubectl --kubeconfig="$f" config get-contexts -o name 2>/dev/null | grep -qxF "$KUBE_CONTEXT" || return 0
  log "dropping context $KUBE_CONTEXT from $f"
  if [ "$(KUBECONFIG="$f" kubectl config current-context 2>/dev/null || true)" = "$KUBE_CONTEXT" ]; then
    kubectl --kubeconfig="$f" config unset current-context >/dev/null 2>&1 || true
  fi
  kubectl --kubeconfig="$f" config unset "contexts.$KUBE_CONTEXT" >/dev/null 2>&1 || true
  kubectl --kubeconfig="$f" config unset "clusters.$KUBE_CONTEXT" >/dev/null 2>&1 || true
  kubectl --kubeconfig="$f" config unset "users.$KUBE_CONTEXT"   >/dev/null 2>&1 || true
}
KUBE_TARGET="${KUBECONFIG:-$HOME/.kube/config}"
drop_local_context "${KUBE_TARGET%%:*}"
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  drop_local_context "$(getent passwd "$SUDO_USER" | cut -d: -f6)/.kube/config"
fi

# 2) Run the official k3s uninstall scripts (removes /etc/rancher/k3s,
#    /var/lib/rancher/k3s, /run/k3s, the k3s + kubectl binaries, CNI, iptables).
for u in /usr/local/bin/k3s-uninstall.sh /usr/local/bin/k3s-agent-uninstall.sh; do
  if [ -x "$u" ]; then
    log "running $u"
    "$u" || true
  fi
done

# 3) Clean anything the uninstaller left behind.
log "removing leftover k3s state"
rm -rf /var/lib/rancher/k3s /run/k3s /run/k0s /var/lib/rancher || true
# k3s's own admin file is ours to delete; the operator's file is not (its entries
# for this cluster were removed in step 1).
rm -f /etc/rancher/k3s/k3s.yaml || true
rm -f  /usr/local/bin/k3s /usr/local/bin/kubectl /usr/local/bin/crictl \
       /usr/local/bin/ctr /usr/local/bin/runc 2>/dev/null || true

# 3b) Cilium host leftovers (CNI when K3S_CNI=cilium); the k3s uninstaller
#     does not know about them. All best-effort, only if present.
if command -v cilium-dbg >/dev/null 2>&1 || [ -d /run/cilium ] || ip link show cilium_host >/dev/null 2>&1; then
  log "removing Cilium host leftovers"
  umount /sys/fs/bpf >/dev/null 2>&1 || true
  rm -rf /run/cilium /var/lib/cilium /var/run/cilium || true
  # CNI files live in the containerd CRI default dirs, outside /var/lib/rancher.
  rm -f /etc/cni/net.d/05-cilium.conflist /opt/cni/bin/cilium-cni || true
  for link in cilium_host cilium_net cilium_vxlan; do
    ip link del "$link" >/dev/null 2>&1 || true
  done
fi

# 4) Revert host DNS the bootstrap injected.
if [ -f /etc/hosts ]; then
  if grep -q "$ZONE" /etc/hosts; then
    log "removing $ZONE entries from /etc/hosts (backup: /etc/hosts.teardown.bak)"
    cp -a /etc/hosts /etc/hosts.teardown.bak
    grep -v "$ZONE" /etc/hosts > /etc/hosts.tmp && mv /etc/hosts.tmp /etc/hosts
  fi
fi
if [ -f "$RESOLVED_DROPIN" ]; then
  log "removing $RESOLVED_DROPIN"
  rm -f "$RESOLVED_DROPIN"
  systemctl restart systemd-resolved >/dev/null 2>&1 || true
fi
rm -f "$ROOT_MARKER" /etc/example-internal-bootstrap-root 2>/dev/null || true

# 5) Report.
log "verifying"
command -v k3s >/dev/null 2>&1 && echo "  !! k3s binary still present" || echo "  k3s binary: gone"
[ -d /var/lib/rancher/k3s ] && echo "  !! /var/lib/rancher/k3s still present" || echo "  cluster data: gone"
getent hosts "gitlab.${ZONE}" >/dev/null 2>&1 && echo "  !! gitlab.${ZONE} still resolves" || echo "  ${ZONE} host DNS: gone"

log "k3s destroyed. Re-test with:"
log "  ./bootstrap.sh --phase=10        # or: sudo ./bootstrap.sh --phase=10"
