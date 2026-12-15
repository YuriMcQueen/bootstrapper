#!/usr/bin/env bash
# Pin the address k3s advertises for this node, in /etc/rancher/k3s/config.yaml.
#
# Without `node-ip` k3s asks the kernel which address to advertise, so the answer
# is whichever interface happened to come up first: a reboot onto a second NIC, or
# onto a second NetworkManager profile that carries its own static address, makes
# k3s re-register the node on a new IP. Every consumer that pins NODE_IP keeps
# the old one, which reads as "DNS is broken": the zone's NodePort stops answering
# on NODE_IP:DNS_NODE_PORT, Cilium's node addressing moves, the API's serving cert
# is issued for the new address, and k3s spends its time dialing its own retired
# IP. Pinning makes the node identity a config value instead of a boot race, and a
# pinned address the host does not currently own stops kubelet at start, so the
# problem surfaces as one clear k3s error rather than a silently dead zone.
#
# Idempotent: re-running with the same NODE_IP changes nothing. Does not restart
# k3s: the caller (bootstrap.sh phase 10, fix-node-ip.sh) owns the restart.
#
#   sudo NODE_IP=192.168.100.5 bash scripts/pin-k3s-node-ip.sh
#   sudo K3S_PIN_NODE_IP=false bash scripts/pin-k3s-node-ip.sh   # hand it back to k3s
set -euo pipefail

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }

[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo bash $0" >&2; exit 1; }

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$REPO_DIR/config.env}"
# An address given on the command line wins over config.env: an override is how
# you point the repair at the address you are moving to, and config.env by
# definition still holds the old one.
ENV_NODE_IP="${NODE_IP:-}"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  set -a; . "$CONFIG_FILE"; set +a
fi

# Same resolution order as bootstrap.sh: config.env, then an explicit override.
# Nothing is probed here - a probe is exactly how a drifted address gets baked
# back in.
NODE_IP="${ENV_NODE_IP:-${NODE_IP:-}}"
K3S_PIN_NODE_IP="${K3S_PIN_NODE_IP:-true}"
K3S_CONFIG_YAML="${K3S_CONFIG_YAML:-/etc/rancher/k3s/config.yaml}"

if [ "$K3S_PIN_NODE_IP" != "false" ] && [ -z "$NODE_IP" ]; then
  # Auto-detect only to offer a value: printing it instead of writing it keeps a
  # wrong guess out of the config.
  detected="$("$REPO_DIR/scripts/get-host-ip.sh" 2>/dev/null || true)"
  warn "NODE_IP is unset; pass NODE_IP=<address> (this host currently looks like ${detected:-unknown})"
  exit 1
fi

live="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | sort -u | tr '\n' ' ')"
if [ "$K3S_PIN_NODE_IP" != "false" ] && ! printf '%s\n' "$live" | tr ' ' '\n' | grep -qx "$NODE_IP"; then
  warn "this host has no address $NODE_IP right now (live: ${live:-none})"
  warn "k3s will refuse to start until it does; that is the intended failure. Bring the right"
  warn "interface/profile up first, or set K3S_PIN_NODE_IP=false to leave the pin alone."
fi

log "k3s node address: $( [ "$K3S_PIN_NODE_IP" = false ] && printf 'auto (k3s picks it)\n' || printf '%s\n' "$NODE_IP" )"

K3S_PIN_NODE_IP="$K3S_PIN_NODE_IP" NODE_IP="$NODE_IP" K3S_CONFIG_YAML="$K3S_CONFIG_YAML" python3 - <<'PY'
import os
import pathlib

try:
    import yaml
except ModuleNotFoundError:
    raise SystemExit("python3-yaml is required to merge /etc/rancher/k3s/config.yaml")

path = pathlib.Path(os.environ["K3S_CONFIG_YAML"])
pin = os.environ.get("K3S_PIN_NODE_IP", "true") != "false"
node_ip = os.environ.get("NODE_IP", "").strip()

data = {}
if path.exists():
    loaded = yaml.safe_load(path.read_text() or "{}") or {}
    if isinstance(loaded, dict):
        data = loaded

before = data.get("node-ip")
if pin:
    data["node-ip"] = node_ip
    # The serving cert has to cover the address clients reach the API on. k3s adds
    # the node's own address at issue time, but only the one it has at that moment:
    # listing NODE_IP keeps a cert issued before an address change usable.
    san = data.get("tls-san") or []
    if isinstance(san, str):
        san = [san]
    if node_ip not in san:
        san.append(node_ip)
    data["tls-san"] = san
else:
    data.pop("node-ip", None)

if data.get("node-ip") == before and pin:
    print(f"   node-ip already pinned to {node_ip}; nothing to change")
else:
    print(f"   node-ip: {before or '<unset>'} -> {data.get('node-ip', '<removed>')}")

path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(yaml.safe_dump(data, sort_keys=False))
PY
