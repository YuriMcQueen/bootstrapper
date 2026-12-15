#!/usr/bin/env bash
# Put the node back on NODE_IP and re-register the cluster there.
#
# Repairs the failure that looks like "DNS broke after a reboot": the machine came
# back on a different interface (or a second NetworkManager profile with its own
# static address), so k3s advertised that address while config.env, the
# systemd-resolved drop-in and /etc/hosts still point at NODE_IP. The zone's DNS
# NodePort then answers on an address nobody pins and on none of the addresses the
# host uses, and k3s loops on `no route to host` dialing its own retired IP.
#
# Order matters: fix the host address first, pin it second, restart k3s last, so
# kubelet registers once, on the address that will not move again. Any profile that
# hands the host a DIFFERENT static address inside NODE_IP's subnet loses
# autoconnect along the way (it is the boot-time race itself); pass --keep-profiles
# to only report it.
#
#   sudo bash scripts/fix-node-ip.sh              # repair
#   sudo bash scripts/fix-node-ip.sh --dry-run    # show what it would change
#   sudo bash scripts/fix-node-ip.sh --default-route  # also let the profile own the default route
#   sudo bash scripts/fix-node-ip.sh --keep-profiles  # report rival profiles, change none
set -euo pipefail

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }

[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo bash $0" >&2; exit 1; }

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$REPO_DIR/config.env}"
# An address given on the command line wins over config.env (config.env by
# definition still holds the address you are repairing or comparing against).
ENV_NODE_IP="${NODE_IP:-}"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  set -a; . "$CONFIG_FILE"; set +a
fi
NODE_IP="${ENV_NODE_IP:-${NODE_IP:-}}"
DNS_NODE_PORT="${DNS_NODE_PORT:-31053}"
LOCAL_DOMAIN="${LOCAL_DOMAIN:-example.internal}"
ZONE="${ZONE:-$LOCAL_DOMAIN}"
RESOLVED_DROPIN="/etc/systemd/resolved.conf.d/${ZONE//./-}.conf"
KUBECONFIG=/etc/rancher/k3s/k3s.yaml
export KUBECONFIG

DRY=0
DEFAULT_ROUTE=0
KEEP_PROFILES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --default-route) DEFAULT_ROUTE=1 ;;
    --keep-profiles) KEEP_PROFILES=1 ;;
    *) echo "unknown flag: $1 (see the header of $0)" >&2; exit 1 ;;
  esac
  shift
done
run() { if [ "$DRY" = 1 ]; then printf '   [dry] %s\n' "$*"; else eval "$*"; fi; }

[ -n "$NODE_IP" ] || { echo "NODE_IP is empty: set it in $CONFIG_FILE" >&2; exit 1; }

has_addr() { ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -qx "$1"; }

# 1) The address itself. Nothing downstream works while the host and the cluster
# disagree about it, and nothing is durable while a second profile can claim a
# different address in the same subnet at the next boot.
log "1/5 host address: $NODE_IP"
bash "$REPO_DIR/scripts/check-node-ip.sh" || true

candidates=""
if [ -x "$REPO_DIR/scripts/list-node-candidate-profiles.sh" ]; then
  # Whole-octet subnet of NODE_IP: exact for the /8 /16 /24 LANs this project
  # targets. The helper does the filtering so this and the checker agree.
  candidates="$(SUBNET="$(printf '%s' "$NODE_IP" | cut -d. -f1-3)" \
    bash "$REPO_DIR/scripts/list-node-candidate-profiles.sh" 2>/dev/null || true)"
fi
if [ -z "$candidates" ]; then
  warn "no NetworkManager profile with a static address in $(printf '%s' "$NODE_IP" | cut -d. -f1-3).0/24 was listed"
  warn "   (expected with netplan/ifupdown, or on a host with no static profiles)"
fi

# Holders hand out NODE_IP itself: several of them is still a race, just one with
# a single winning address. Movers hand out a *different* address in the same
# subnet: whichever of those wins, the node moves and the zone dies with it.
holders="$(printf '%s\n' "$candidates" | awk 'BEGIN{FS="\t"} $1 == ip || $1 == ip"/24"' ip="$NODE_IP")"
holder_count="$(printf '%s\n' "$holders" | sed '/^$/d' | wc -l | tr -d ' ')"
active_holders="$(printf '%s\n' "$holders" | awk 'BEGIN{FS="\t"} $3 == "yes" {print $4}' | sed '/^$/d')"
idle_holders="$(printf '%s\n' "$holders" | awk 'BEGIN{FS="\t"} $3 != "yes" {print $4}' | sed '/^$/d')"
movers="$(printf '%s\n' "$candidates" | awk 'BEGIN{FS="\t"} $1 != ip && $1 != ip"/24" {print $4}' ip="$NODE_IP" | sort -u | sed '/^$/d')"

if [ -n "$movers" ]; then
  while IFS= read -r mover; do
    [ -n "$mover" ] || continue
    warn "profile '$mover' claims a different static address in $NODE_IP's subnet: if NM activates"
    warn "   it at boot, the node moves off $NODE_IP and the zone stops resolving"
  done <<< "$movers"
  if [ "$KEEP_PROFILES" = 1 ]; then
    log "   leaving those profiles alone (--keep-profiles)"
  else
    log "   quarantining them (autoconnect off; still usable with 'nmcli con up')"
    while IFS= read -r mover; do
      [ -n "$mover" ] || continue
      run "nmcli con mod '$mover' connection.autoconnect no"
    done <<< "$movers"
  fi
fi

if [ "$holder_count" -gt 1 ]; then
  log "   $holder_count profiles hold $NODE_IP; whichever NM activates wins:"
  printf '%s\n' "$holders" | sed '/^$/d' \
    | awk 'BEGIN{FS="\t"} {printf "      %-10s autoconnect=%-8s %s\n", ($3 == "yes" ? "[active]" : "-"), $2, $4}'
fi

if has_addr "$NODE_IP"; then
  log "   the host owns $NODE_IP"
elif [ -n "$active_holders" ]; then
  # An active profile holds it: the address is still being negotiated, or the
  # profile is bound to a slower device (a wired NIC without carrier).
  warn "the profile(s) holding $NODE_IP are active ($(printf '%s\n' "$active_holders" | tr '\n' ' ')) but the host does not have the address"
  warn "   look at that device: ip addr show, ip link show, journalctl -u NetworkManager -b"
  exit 1
elif [ -z "$idle_holders" ]; then
  warn "no profile holds $NODE_IP: give it to the profile you actually use, e.g."
  warn "   nmcli con mod <profile> ipv4.addresses $NODE_IP/24   # then rerun this script"
  warn "   static profiles in the subnet: $(printf '%s\n' "$candidates" | awk 'BEGIN{FS="\t"} {print $4}' | tr '\n' ' ')"
  exit 1
else
  target="$(printf '%s\n' "$idle_holders" | head -n1)"
  log "   activating '$target' (holds $NODE_IP)"
  run "nmcli con up '$target'" || warn "could not activate '$target': nmcli con up '$target'"
  if [ "$DRY" = 0 ]; then
    # Activation is fast for a static profile and slow for a profile bound to a
    # device without carrier; give it a minute in total, then stop.
    for _ in $(seq 1 30); do has_addr "$NODE_IP" && break; sleep 2; done
    has_addr "$NODE_IP" || { warn "$NODE_IP is still not on the host: stopping before touching k3s"; exit 1; }
  fi
fi

# 2) Pin it, so the next reboot cannot pick a different address again.
log "2/5 pin the k3s node address"
NODE_IP="$NODE_IP" bash "$REPO_DIR/scripts/pin-k3s-node-ip.sh"

# 3) One restart, on the correct address: kubelet re-registers the Node object and
# Cilium rebuilds its node/NodePort addressing around it.
log "3/5 restart k3s"
run "systemctl restart k3s"

if [ "$DRY" = 0 ]; then
  log "4/5 waiting for the node to register on $NODE_IP"
  registered=""
  for _ in $(seq 1 60); do
    registered="$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null | head -n1)"
    [ "$registered" = "$NODE_IP" ] && break
    sleep 5
  done
  if [ "$registered" != "$NODE_IP" ]; then
    warn "the node still registers as ${registered:-nothing}: journalctl -u k3s -b | grep -i node-ip"
  fi
else
  log "4/5 [dry] would wait for the node to register on $NODE_IP"
fi

# 4) The host resolver: the drop-in is correct, its cache and the link it learned
# the address on are not.
log "5/5 restart systemd-resolved"
[ -f "$RESOLVED_DROPIN" ] || warn "no resolver drop-in at $RESOLVED_DROPIN: rerun bootstrap.sh phase 10 to route ~$ZONE to ${NODE_IP}:${DNS_NODE_PORT}"
run "systemctl restart systemd-resolved"

# A profile that refuses to install a default route (ipv4.route-metric=-1) is a
# separate fault with the same symptom at the public-resolver level: the zone may
# resolve fine while everything off-link times out. Left alone unless asked for.
if [ -z "$(ip route show default 2>/dev/null)" ]; then
  # The profile to ask is the one on the interface holding NODE_IP, whatever
  # prefix that interface actually carries.
  link="$(ip -4 -o addr show scope global 2>/dev/null | awk -v ip="$NODE_IP" '$4 ~ "^"ip"(/|$)" {print $2; exit}')"
  active=""
  if [ -n "$link" ] && command -v nmcli >/dev/null 2>&1; then
    active="$(nmcli -t -f NAME,DEVICE con show --active 2>/dev/null | sed 's/\\:/:/g' | awk -F: -v d="$link" '$2 == d {print $1; exit}')"
  fi
  if [ -n "$active" ]; then
    metric="$(nmcli -t -f ipv4.route-metric con show "$active" 2>/dev/null | sed -n 's/^ipv4.route-metric://p')"
    if [ "$metric" = "-1" ]; then
      if [ "$DEFAULT_ROUTE" = 1 ]; then
        log "letting profile '$active' install the default route"
        run "nmcli con mod '$active' ipv4.route-metric 600"
        run "nmcli con up '$active'"
      else
        warn "no default route: profile '$active' has ipv4.route-metric=-1, so the host reaches"
        warn "nothing off its own subnet (public DNS included). Rerun with --default-route, or"
        warn "  nmcli con mod '$active' ipv4.route-metric 600 && nmcli con up '$active'"
      fi
    fi
  fi
fi

log "result"
bash "$REPO_DIR/scripts/check-node-ip.sh"
