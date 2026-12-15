#!/usr/bin/env bash
# Detect k3s; install it when missing; make the API reachable; ensure the
# Gateway API CRDs the bootstrap depends on. Idempotent and safe to re-run.
#
# Usage:
#   scripts/ensure-k3s.sh              # detect, install if missing, wait ready
#   scripts/ensure-k3s.sh --dry-run    # print the actions, change nothing
#   DRY=1 scripts/ensure-k3s.sh        # same as --dry-run
#
# Config (config.env is sourced when present; env vars override):
#   K3S_INSTALL                true|false  install when missing (default true)
#   K3S_VERSION                INSTALL_K3S_VERSION, e.g. v1.31.4+k3s1 (default: latest)
#   K3S_INSTALL_URL            installer URL (default https://get.k3s.io)
#   K3S_SERVER_EXEC            extra `k3s server` flags (default "--disable traefik")
#   K3S_GATEWAY_API_VERSION    Gateway API release to apply, empty = skip (default: skip)
#   K3S_WAIT_TIMEOUT           seconds to wait for the API (default 300)
#   K3S_NO_SUDO                1 = never use sudo
#   KUBE_CONTEXT               kubeconfig context for the local cluster (k3s-local)
#   KUBECONFIG_SRC             admin kubeconfig to merge from (/etc/rancher/k3s/k3s.yaml)
#
# Exit codes: 0 ready | 1 hard error | 2 usage | 3 needs root (command printed)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="$REPO_DIR/config.env"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  set -a; . "$CONFIG_FILE"; set +a
fi

DRY="${DRY:-0}"
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    -h|--help) grep -E '^#( |$)' "$0" | sed 's/^# \?//'; exit 0 ;;
    *) echo "unknown arg: $arg" >&2; exit 2 ;;
  esac
done

# sudo policy: reuse an explicitly provided SUDO (even if empty) via
# SUDO_PRESET=1, otherwise auto-detect passwordless sudo.
SUDO="${SUDO-}"
if [ "${SUDO_PRESET:-0}" != 1 ]; then
  SUDO=""
  if [ "${K3S_NO_SUDO:-0}" != 1 ] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    SUDO="sudo"
  fi
fi

K3S_INSTALL="${K3S_INSTALL:-true}"
K3S_VERSION="${K3S_VERSION:-}"
K3S_INSTALL_URL="${K3S_INSTALL_URL:-https://get.k3s.io}"
K3S_SERVER_EXEC="${K3S_SERVER_EXEC:---disable traefik}"
K3S_GATEWAY_API_VERSION="${K3S_GATEWAY_API_VERSION:-}"
K3S_WAIT_TIMEOUT="${K3S_WAIT_TIMEOUT:-300}"
KUBE_CONTEXT="${KUBE_CONTEXT:-k3s-local}"
KUBECONFIG_SRC="${KUBECONFIG_SRC:-/etc/rancher/k3s/k3s.yaml}"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n'  "$*" >&2; }
die()  { printf '\033[1;31mXX\033[0m %s\n'  "$*" >&2; exit 1; }

run() {
  if [ "$DRY" = 1 ]; then printf '   [dry] %s\n' "$*"; return 0; fi
  eval "$*"
}

k3s_bin() {
  command -v k3s 2>/dev/null && return 0
  [ -x /usr/local/bin/k3s ] && { printf '%s' /usr/local/bin/k3s; return 0; }
  return 1
}
K3S_BIN="$(k3s_bin || true)"

is_installed() { k3s_bin >/dev/null 2>&1; }

is_active() {
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet k3s && return 0
    return 1
  fi
  pgrep -x k3s >/dev/null 2>&1
}

has_root() { [ "$(id -u)" -eq 0 ] || [ -n "$SUDO" ]; }

# k3s symlinks /usr/local/bin/kubectl to k3s, and that wrapper falls back to
# /etc/rancher/k3s/k3s.yaml: a bare `kubectl` then answers "up" even when the
# operator's own kubeconfig holds a stale CA from a rebuilt cluster. Probe a file
# (and its context) explicitly so staleness is visible.
kube_probe() { # <kubeconfig file> <context or empty>
  local f="$1" ctx="$2"
  [ -r "$f" ] || return 1
  if [ -n "$ctx" ]; then
    kubectl --kubeconfig="$f" --context="$ctx" --request-timeout=5s auth can-i get nodes >/dev/null 2>&1
  else
    kubectl --kubeconfig="$f" --request-timeout=5s auth can-i get nodes >/dev/null 2>&1
  fi
}

# The file the operator's clients (helm, flux) actually read: $KUBECONFIG's first
# path, else ~/.kube/config. Same rule as scripts/install-kubeconfig.sh.
kubeconfig_target() {
  local d="${KUBECONFIG:-$HOME/.kube/config}"
  printf '%s' "${d%%:*}"
}

kube_up() {
  command -v kubectl >/dev/null 2>&1 || return 1
  kube_probe "$(kubeconfig_target)" "$KUBE_CONTEXT" && return 0
  kube_probe "$KUBECONFIG_SRC" "" && return 0
  return 1
}

# Exact command the installer would run, reused for both the action and the
# "needs root" message so they never drift apart.
install_command() {
  local env="" prefix=""
  [ -n "$K3S_VERSION" ] && env="INSTALL_K3S_VERSION='$K3S_VERSION' "
  [ -n "$SUDO" ] && prefix="$SUDO "
  printf "curl -fsSL '%s' | %senv %ssh -s - %s" \
    "$K3S_INSTALL_URL" "$prefix" "$env" "$K3S_SERVER_EXEC"
}

do_install() {
  command -v curl >/dev/null 2>&1 || die "curl is required to install k3s"
  log "installing k3s from $K3S_INSTALL_URL"
  run "$(install_command)"
}

# Merge the k3s admin kubeconfig into the operator's own kubeconfig. helm, flux
# and every other client read that file, not the k3s kubectl wrapper's fallback,
# so a stale copy of it is what breaks the later phases after a rebuilt cluster.
setup_kubeconfig() {
  if ! command -v kubectl >/dev/null 2>&1 && [ -x /usr/local/bin/kubectl ]; then
    export PATH="/usr/local/bin:$PATH"
  fi
  local script="$REPO_DIR/scripts/install-kubeconfig.sh"
  [ -x "$script" ] || die "missing $script"
  local src="$KUBECONFIG_SRC"
  [ -f "$src" ] || return 0
  local dst; dst="$(kubeconfig_target)"
  # Nothing to merge when the caller already points at the admin file itself.
  [ "$dst" = "$src" ] && return 0
  local rc=0
  DRY="$DRY" KUBE_CONTEXT="$KUBE_CONTEXT" KUBECONFIG_SRC="$src" KUBECONFIG="$dst" \
    "$script" || rc=$?
  case "$rc" in
    0) return 0 ;;
    # The helper already printed what root has to do (k3s.yaml can be 0600).
    3) exit 3 ;;
    *) die "merging $src into $dst failed (exit $rc)" ;;
  esac
}

wait_ready() {
  log "waiting up to ${K3S_WAIT_TIMEOUT}s for the k3s API"
  local waited=0
  until kube_up; do
    [ "$waited" -ge "$K3S_WAIT_TIMEOUT" ] \
      && die "k3s API not reachable after ${K3S_WAIT_TIMEOUT}s; check 'journalctl -u k3s'"
    sleep 5; waited=$((waited + 5))
  done
}

ensure_gateway_api() {
  [ -n "$K3S_GATEWAY_API_VERSION" ] || return 0
  local dst; dst="$(kubeconfig_target)"
  kubectl --kubeconfig="$dst" get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1 && return 0
  log "installing Gateway API CRDs $K3S_GATEWAY_API_VERSION"
  local url="https://github.com/kubernetes-sigs/gateway-api/releases/download/${K3S_GATEWAY_API_VERSION}/standard-install.yaml"
  run "curl -fsSL '$url' | kubectl --kubeconfig='$dst' apply -f -"
}

host_ip() {
  if [ -x "$REPO_DIR/scripts/get-host-ip.sh" ]; then
    "$REPO_DIR/scripts/get-host-ip.sh" 2>/dev/null || true
  fi
}

main() {
  if ! is_installed; then
    if [ "$DRY" = 1 ]; then
      printf '   [dry] k3s not installed -> %s\n' "$(install_command)"; return 0
    fi
    [ "$K3S_INSTALL" = true ] \
      || die "k3s is not installed and K3S_INSTALL=$K3S_INSTALL (set it to true to install)"
    if ! has_root; then
      warn "k3s is not installed; root/sudo is required to install it"
      printf '   run as root:\n     %s\n' "$(install_command)" >&2
      exit 3
    fi
    log "k3s not detected -> installing"
    do_install
  elif ! is_active; then
    if [ "$DRY" = 1 ]; then
      printf '   [dry] k3s installed but inactive -> %s systemctl start k3s\n' "${SUDO:-sudo}"
      return 0
    fi
    if ! has_root; then
      warn "k3s is installed but not running; root/sudo is required to start it"
      printf '   run as root:\n     systemctl start k3s\n' >&2
      exit 3
    fi
    warn "k3s installed but not active -> starting the service"
    run "${SUDO:+$SUDO }systemctl start k3s"
  else
    log "k3s detected and running (${K3S_BIN:-k3s})"
  fi

  [ "$DRY" = 1 ] && return 0

  setup_kubeconfig
  wait_ready
  ensure_gateway_api

  local ip; ip="$(host_ip)"
  log "k3s ready${ip:+; host IP $ip}"
}
main "$@"
