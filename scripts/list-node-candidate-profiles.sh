#!/usr/bin/env bash
# List the NetworkManager profiles that hand the host a static IPv4 address, so a
# node identity can be traced to the profile that grants it.
#
# A node that "moves" between boots has as many addresses as it has profiles with
# a manual ipv4.addresses: the boot-time winner is whichever profile NM activates
# first, and an unpinned k3s follows it. This script is how you see that race: two
# rows in the same subnet with different addresses is the bug, and two rows in the
# same subnet with the SAME address is the same bug wearing a disguise (which
# profile wins is still a race, and an interface flip still moves the address the
# node is reached on).
#
# Output, one row per profile address, tab separated so callers can read it:
#
#   <address/prefix>  <autoconnect yes|no>  <active yes|no>  <profile name>
#
# Nothing is printed for a profile using dhcp/autoconf (its address is leased, so
# it is not a hand-set identity), for a profile with no ipv4.addresses, or for a
# non-numeric address. Only NetworkManager is read: with netplan/ifupdown the same
# information is in /etc/netplan or /etc/network/interfaces.
#
#   bash scripts/list-node-candidate-profiles.sh
#   SUBNET=192.168.100 bash scripts/list-node-candidate-profiles.sh    # /24 filter
#   SUBNET=10/8        bash scripts/list-node-candidate-profiles.sh
set -euo pipefail

for dep in nmcli python3; do
  command -v "$dep" >/dev/null 2>&1 || { echo "missing dependency: $dep" >&2; exit 3; }
done

SUBNET="${SUBNET:-}" python3 - <<'PY'
import ipaddress
import os
import subprocess

def nmcli(*args):
    """nmcli terse output as 'name: value' rows; '' when the profile is gone."""
    try:
        return subprocess.run(("nmcli", "-t", *args), capture_output=True,
                              text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return ""

# nmcli escapes a ':' inside a profile name as '\:', so an escaped colon can never
# be confused with a field separator: undo the escapes first, then split.
def rows(out):
    for line in out.splitlines():
        line = line.strip().replace("\\:", ":")
        if line:
            yield line

subnet = os.environ.get("SUBNET", "").strip()
net = None
if subnet:
    # A bare prefix gets the width its octets imply: 10 -> /8, 10.0 -> /16,
    # 10.0.0 -> /24. Anything narrower needs an explicit length.
    if "/" not in subnet:
        octets = subnet.count(".") + 1
        if not 1 <= octets <= 4:
            raise SystemExit(f"invalid SUBNET={subnet!r}")
        subnet = subnet + ".0" * (4 - octets) + f"/{8 * octets}"
    try:
        net = ipaddress.ip_network(subnet, strict=False)
    except ValueError:
        raise SystemExit(f"invalid SUBNET={subnet!r}")

# Which profile NM chose right now, per the active devices.
active = {line.split(":", 1)[0] for line in rows(nmcli("-f", "NAME,DEVICE", "con", "show", "--active"))}

for line in rows(nmcli("-f", "NAME,AUTOCONNECT", "con", "show")):
    # AUTOCONNECT is a single trailing field, so only the name can hold a ':'.
    name, _, autoconnect = line.rpartition(":")
    name = name or line
    settings = {}
    for row in rows(nmcli("-f", "ipv4.method,ipv4.addresses", "con", "show", name)):
        key, sep, value = row.partition(":")
        if sep:
            settings[key] = value
    if settings.get("ipv4.method") != "manual":
        continue
    for addr in (settings.get("ipv4.addresses") or "").split(","):
        addr = addr.strip()
        try:
            iface = ipaddress.ip_interface(addr)
        except ValueError:
            continue
        if iface.version != 4 or (net and iface.network != net):
            continue
        print(f"{addr}\t{autoconnect or 'unknown'}\t{'yes' if name in active else 'no'}\t{name}")
PY
