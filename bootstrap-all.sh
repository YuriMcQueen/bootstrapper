#!/usr/bin/env bash
# One-command automation for the local k3s GitLab demo infrastructure.
#
# Requires a Linux host with systemd - see the Requirements section in README.md.
#
# Usage:
#   ./bootstrap-all.sh
#   ./bootstrap-all.sh --yes
#   ./bootstrap-all.sh --dry-run
#   ./bootstrap-all.sh --from=40
#   ./bootstrap-all.sh --force-root
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$REPO_DIR/config.env"

DRY=0
YES=0
FROM=20
FORCE_ROOT=0

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31mXX\033[0m %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing dependency: $1"; }

usage() {
  sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
}

for arg in "$@"; do
  case "$arg" in
    --yes) YES=1 ;;
    --dry-run) DRY=1 ;;
    --force-root) FORCE_ROOT=1 ;;
    --from=*) FROM="${arg#*=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown arg: $arg" ;;
  esac
done

[ -f "$CONFIG_FILE" ] || die "missing $CONFIG_FILE  (cp config.example.env config.env)"
# shellcheck disable=SC1090
set -a; . "$CONFIG_FILE"; set +a

LOCAL_DOMAIN="${LOCAL_DOMAIN:-example.internal}"
DNS_NAMESPACE="${DNS_NAMESPACE:-local-dns}"
DNS_NODE_PORT="${DNS_NODE_PORT:-31053}"
NODE_IP="${NODE_IP:-}"
[ -n "$NODE_IP" ] || NODE_IP="$("$REPO_DIR/scripts/get-host-ip.sh" 2>/dev/null || true)"
[ -n "$NODE_IP" ] || NODE_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
[ -n "$NODE_IP" ] || die "NODE_IP unset and auto-detect failed"

LOCAL_DOMAIN="${LOCAL_DOMAIN#gitlab.}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.${LOCAL_DOMAIN}}"
REGISTRY_HOST="${REGISTRY_HOST:-registry.${LOCAL_DOMAIN}}"

ROOT_COMMANDS_FILE="$REPO_DIR/.bootstrap-output/root-commands.sh"
ROOT_MARKER="/etc/${LOCAL_DOMAIN}-bootstrap-root"

# Tools the operator must already have. k3s (phase 10 / root commands) provides
# kubectl, so it is not required here; helm is not bundled with k3s, so it is.
for cmd in git curl jq envsubst python3 helm; do
  need "$cmd"
done

log "00 preflight: detect/install k3s and generate root commands"
"$REPO_DIR/bootstrap.sh" --phase=10 --no-sudo >/dev/null

current_root_config() {
  printf 'ZONE=%s\nDNS=%s:%s\nREGISTRY=%s\n' \
    "$LOCAL_DOMAIN" "$NODE_IP" "$DNS_NODE_PORT" "$REGISTRY_HOST"
}

root_config_matches() {
  local current stored
  current="$(current_root_config)"
  [ -f "$ROOT_MARKER" ] || return 1
  stored="$(cat "$ROOT_MARKER")"
  [ "$stored" = "$current" ]
}

wait_dns_ready() {
  local timeout="${1:-600}"
  local deadline=$((SECONDS + timeout))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if kubectl -n kube-system rollout status deployment/coredns --timeout=10s >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

dns_is_ready() {
  kubectl -n kube-system rollout status deployment/coredns --timeout=10s >/dev/null 2>&1
}

if [ "$DRY" = 1 ]; then
  if ! root_config_matches || [ "$FORCE_ROOT" = 1 ]; then
    printf '   [dry] sudo %s\n' "$ROOT_COMMANDS_FILE"
  else
    log "00 root host config already matches current bootstrap config"
  fi
  if command -v kubectl >/dev/null 2>&1; then
    "$REPO_DIR/bootstrap.sh" --dry-run --phase=15
    "$REPO_DIR/bootstrap.sh" --dry-run --from="$FROM"
  else
    log "00 dry: k3s not installed yet; phases ${FROM}+ run after root commands install it"
  fi
  exit 0
fi

if [ "$YES" != 1 ]; then
  printf 'Proceed with k3s restart, GitLab install, secret creation, and GitOps push? [y/N] '
  read -r answer
  case "$answer" in
    y|Y|yes|YES) ;;
    *) log "aborted"; exit 0 ;;
  esac
fi

if [ "$FORCE_ROOT" = 1 ] || ! dns_is_ready || ! root_config_matches; then
  log "01 root: applying host resolver, k3s registry, Traefik disable, and CoreDNS import"
  sudo -v
  sudo -E bash "$ROOT_COMMANDS_FILE"
else
  log "01 root: already applied for current config; k3s CoreDNS is ready"
fi

# k3s (and kubectl) is now installed by the root commands; require it here.
need kubectl

# Cilium CNI must exist before anything schedules pods: with
# --flannel-backend=none the nodes stay NotReady (CoreDNS included) until
# phase 15 runs. No-op when K3S_CNI!=cilium.
log "15 Cilium CNI + Gateway API"
"$REPO_DIR/bootstrap.sh" --phase=15

log "02 waiting for k3s CoreDNS"
if ! wait_dns_ready 600; then
  warn "k3s CoreDNS did not become ready after root bootstrap"
  warn "inspect: kubectl -n kube-system describe deployment/coredns"
  warn "inspect: kubectl -n kube-system logs -l k8s-app=kube-dns --tail=100"
  die "cannot continue until k3s CoreDNS is ready"
fi

log "03 bootstrap from phase ${FROM}"
"$REPO_DIR/bootstrap.sh" --from="$FROM"

log "demo infra ready"
log "  GitLab:  http://${GITLAB_HOST}"
log "  Registry: http://${REGISTRY_HOST}"
log "  Project: ${PROJECT_NAMESPACE}/${PROJECT_NAME}"
log "  Flux:    installed; add GitRepository/Kustomization for a demo app"
if [ "${FLOCI_ENABLED:-false}" = true ]; then
  # Terraform needs no export (phase 45 rendered this URL into examples/terraform-aws/);
  # use it for the aws CLI and other SDK clients: AWS_ENDPOINT_URL=<it>
  log "  Floci:   ${FLOCI_URL:-http://floci.${LOCAL_DOMAIN}:4566}  (examples/terraform-aws/)"
  if [ "${FLOCI_CONSOLE_ENABLED:-false}" = true ]; then
    # Not FLOCI_URL/_floci/ui: that path asks Floci to start the console with Docker.
    log "  Console: ${FLOCI_CONSOLE_SCHEME:-http}://${FLOCI_CONSOLE_HOST:-floci-ui.${LOCAL_DOMAIN}}"
  fi
fi
if [ "${EDGE_TLS_ENABLED:-false}" = true ]; then
  log "  TLS:     https for the zone via ClusterIssuer ${EDGE_TLS_ISSUER:-internal}"
  # A CA only silences warnings on the machines that imported it, and phase 25 could only do this
  # one if it ran as root.
  log "         CA: ${EDGE_TLS_CA_FILE:-.bootstrap-cache/edge-ca.pem} (import it on every machine"
  log "         that browses these URLs: sudo env CA_OWNER=\$(id -un) CA_FILE=<file> bash scripts/trust-edge-ca.sh)"
fi
