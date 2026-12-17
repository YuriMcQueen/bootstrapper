#!/usr/bin/env bash
# Point systemd-resolved at the in-cluster DNS for the local zone, and optionally
# seed static /etc/hosts records. Safe to rerun; works on the k3s node and on a
# Linux workstation that only needs name resolution.
#
# Linux only (systemd-resolved). On a macOS client, /etc/resolver/<zone> only
# works if the cluster DNS answers on port 53 - it cannot name a port - so with
# the default NodePort (DNS_NODE_PORT=31053) either add the zone's hosts to
# /etc/hosts pointing at GATEWAY_LB_IP, run a local forwarder
# (dnsmasq --server=/<zone>/<node-ip>#31053, or socat UDP/53 -> node:31053),
# or run this script inside the Linux VM.
#
# DNS_PORT defaults to 53. The local-dns CoreDNS is a NodePort service, so a
# workstation usually wants DNS_PORT=$DNS_NODE_PORT with DNS_IP=$NODE_IP.
set -euo pipefail

ZONE="${ZONE:-example.internal}"
DNS_IP="${DNS_IP:-}"
DNS_PORT="${DNS_PORT:-53}"
NODE_IP="${NODE_IP:-}"
HOSTS="${HOSTS:-}"
# Names whose address is NOT the edge address, as "ip=name" pairs. The Floci hosts each get
# their own address from the same Cilium pool, so they cannot share NODE_IP with gitlab and
# registry. Names listed here are stripped along with the rest of the zone before the block is
# rewritten, so a rerun cannot leave a stale address behind.
RECORDS="${RECORDS:-}"

if [ -z "$DNS_IP" ]; then
  printf 'usage: ZONE=<zone> DNS_IP=<coredns-ip> [DNS_PORT=<port>] [NODE_IP=<node-ip>] [HOSTS="host1 host2"] [RECORDS="ip=name ..."] %s\n' "$0" >&2
  exit 2
fi

resolved_dir="/etc/systemd/resolved.conf.d"
mkdir -p "$resolved_dir"

# resolved.conf(5): DNS= entries may carry a port suffix.
#
# Emit ONLY DNS= + Domains=~ZONE. This is a split-DNS route: the zone goes to the
# in-cluster CoreDNS, everything else keeps the link's own resolver + defaults.
# Do NOT pin DNSSEC/DNSOverTLS/MulticastDNS here: in the global [Resolve] section
# they become the default for EVERY link. DNSSEC=allow-downgrade against a
# plain-forwarding router fails validation ("no-signature") and black-holes all
# general DNS on the host.
drop_in="${resolved_dir}/${ZONE//./-}.conf"
cat > "$drop_in" <<EOF
[Resolve]
DNS=${DNS_IP}:${DNS_PORT}
Domains=~${ZONE}
EOF

# Earlier versions hardcoded this file name; drop it so a zone rename does not
# leave a competing drop-in behind.
if [ "$drop_in" != "${resolved_dir}/example-internal.conf" ]; then
  rm -f "${resolved_dir}/example-internal.conf"
fi

if command -v systemctl >/dev/null 2>&1; then
  systemctl restart systemd-resolved
fi

# /etc/hosts wins over DNS, so a stale entry silently shadows ExternalDNS. Static
# records are opt-in now: every name inside the zone is stripped, then re-added
# only when HOSTS and NODE_IP are both set.
if [ -f /etc/hosts ]; then
  hosts_tmp="$(mktemp)"
  awk -v zone="$ZONE" -v hosts="$HOSTS" '
    BEGIN {
      n = split(hosts, wanted, /[ \t]+/)
      for (i = 1; i <= n; i++) if (wanted[i] != "") w[wanted[i]] = 1
    }
    /^# BEGIN [A-Za-z0-9._-]+ static records/ { skip = 1; next }
    /^# END [A-Za-z0-9._-]+ static records/ { skip = 0; next }
    /^#/ { print; next }
    !skip {
      remove = 0
      for (i = 2; i <= NF; i++) {
        if ($i ~ /^#/) break        # ignore inline comments
        name = $i
        sub(/\.$/, "", name)
        if (name in w || name == zone || name ~ ("\\." zone "$")) remove = 1
      }
      if (!remove) print
    }
  ' /etc/hosts > "$hosts_tmp"
  cat "$hosts_tmp" > /etc/hosts
  rm -f "$hosts_tmp"
fi

if [ -n "$HOSTS$RECORDS" ]; then
  {
    printf '# BEGIN %s static records\n' "$ZONE"
    for host in $HOSTS; do
      # Without NODE_IP there is no address to give these names, so they are left to DNS
      # rather than written as a record pointing at an empty field.
      if [ -n "$NODE_IP" ]; then
        printf '%s %s\n' "$NODE_IP" "$host"
      fi
    done
    for pair in $RECORDS; do
      ip="${pair%%=*}"
      name="${pair#*=}"
      if [ -n "$ip" ] && [ -n "$name" ] && [ "$ip" != "$name" ]; then
        printf '%s %s\n' "$ip" "$name"
      fi
    done
    printf '# END %s static records\n' "$ZONE"
  } >> /etc/hosts
  getent hosts ${HOSTS%% *} 2>/dev/null || true
else
  printf 'zone %s routed to %s:%s\n' "$ZONE" "$DNS_IP" "$DNS_PORT"
fi
