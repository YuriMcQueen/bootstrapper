#!/usr/bin/env bash
# Print the host's primary routable IPv4 address.
#
# Resolution order (first hit wins):
#   1. source address the kernel picks for IP_ROUTE_TARGET (default 1.1.1.1)
#   2. first address from `hostname -I`
#   3. first global-scope IPv4 from `ip -4 addr`
#
# Override the probe target: IP_ROUTE_TARGET=8.8.8.8 ./get-host-ip.sh
# or pass it as the first argument: ./get-host-ip.sh 8.8.8.8
set -euo pipefail

target="${1:-${IP_ROUTE_TARGET:-1.1.1.1}}"

# Preferred: the src address for a routable destination picks the real,
# outward-facing NIC and skips docker/CNI bridge addresses.
ip="$(ip -4 route get "$target" 2>/dev/null \
  | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"

# Fallback: hostname -I lists IPv4 addrs first, main NIC leading.
[ -n "$ip" ] || ip="$(hostname -I 2>/dev/null | awk '{print $1; exit}')"

# Last resort: any global-scope IPv4 (skip lo which is `host` scope).
[ -n "$ip" ] || ip="$(ip -4 -o addr show scope global 2>/dev/null \
  | awk '{print $4; exit}' | cut -d/ -f1)"

[ -n "$ip" ] || { echo "could not detect a host IPv4 address" >&2; exit 1; }
printf '%s\n' "$ip"
