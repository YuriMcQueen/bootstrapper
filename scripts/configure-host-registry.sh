#!/usr/bin/env bash
# Point k3s's containerd at this cluster's integrated GitLab registry, with the transport that
# the registry actually serves.
#
# /etc/rancher/k3s/registries.yaml is a *mirror* table: it is read by containerd when a pod pulls
# an image, so it decides whether the demo project's `docker push`/`pull` to registry.<zone>
# works, and whether the pull is encrypted. It has to be right in both directions:
#
#   http endpoint  + TLS Gateway  -> "http: server gave HTTP response to HTTPS client" is impossible
#                                    here, instead the connection is refused: nothing listens on 443.
#   https endpoint + plain HTTP   -> tls handshake failure, and with no 443 listener at all, a
#                                    connection refused before any certificate is even offered.
#
# Which of the two is in effect is decided by phase 40 (GITLAB_TLS), so this script is called from
# the bootstrap when that changes and is safe to re-run: the endpoint list is replaced, not
# appended, so an http entry cannot survive the switch to https.
#
# When a CA file is given it is copied to a path containerd (running as root, in its own mount
# namespace) can read, and named in `tls.ca_file`. Without that, a push over the local CA fails
# with `x509: certificate signed by unknown authority` even though the *host* trusts the CA:
# the system trust store and containerd's are different things.
#
# Usage (as root):
#   sudo env REGISTRY_HOST=registry.example.internal SCHEME=https \
#        CA_FILE=$HOME/.local/share/bootstrapper/edge-ca.pem \
#        bash scripts/configure-host-registry.sh
#
# Environment:
#   REGISTRY_HOST  required, the registry's hostname (the mirror key).
#   SCHEME         http | https (default http).
#   CA_FILE        PEM to install for containerd. Required with SCHEME=https.
#   CA_TARGET      where the CA is copied (default /etc/rancher/k3s/edge-ca.pem).
#   RESTART        1 (default) restarts k3s when the file changed, 0 leaves it to the caller.
#   DRY_RUN        1 prints the actions instead of writing.
set -euo pipefail

REGISTRY_HOST="${REGISTRY_HOST:-}"
SCHEME="${SCHEME:-http}"
CA_FILE="${CA_FILE:-}"
CA_TARGET="${CA_TARGET:-/etc/rancher/k3s/edge-ca.pem}"
REGISTRIES_FILE="${REGISTRIES_FILE:-/etc/rancher/k3s/registries.yaml}"
RESTART="${RESTART:-1}"
DRY_RUN="${DRY_RUN:-0}"

log() { printf '[registry] %s\n' "$*"; }
warn() { printf '[registry] WARN: %s\n' "$*" >&2; }

[ -n "$REGISTRY_HOST" ] || { printf 'REGISTRY_HOST is required\n' >&2; exit 2; }
case "$SCHEME" in
  http|https) ;;
  *) printf 'SCHEME=%s is not http or https\n' "$SCHEME" >&2; exit 2 ;;
esac
if [ "$SCHEME" = https ] && [ -z "$CA_FILE" ] && [ "$DRY_RUN" != 1 ]; then
  printf 'SCHEME=https needs CA_FILE: the certificate chain containerd must accept (phase 25 exports it to EDGE_TLS_CA_FILE)\n' >&2
  exit 2
fi
if [ "$(id -u)" != 0 ] && [ "$DRY_RUN" != 1 ]; then
  printf 'needs root: sudo env REGISTRY_HOST=%s SCHEME=%s%s bash %s\n' \
    "$REGISTRY_HOST" "$SCHEME" "$([ "$SCHEME" = https ] && printf ' CA_FILE=%s' "${CA_FILE:-<edge-ca.pem>}")" "$0" >&2
  exit 1
fi

if [ "$DRY_RUN" = 1 ]; then
  log "[dry] $REGISTRIES_FILE: mirrors.$REGISTRY_HOST.endpoint = [$SCHEME://$REGISTRY_HOST]$(
    [ "$SCHEME" = https ] && printf ', tls.ca_file = %s' "$CA_TARGET")"
  [ "$RESTART" = 1 ] && log '[dry] systemctl restart k3s when it changed'
  exit 0
fi

# The CA has to be world-readable: containerd reads it as root, but the file lives beside the
# k3s config, and a 0600 copy would work while a 0644 one also survives a kubelet changeuser.
if [ -n "$CA_FILE" ]; then
  [ -r "$CA_FILE" ] || { printf 'cannot read %s\n' "$CA_FILE" >&2; exit 1; }
  grep -q 'BEGIN CERTIFICATE' "$CA_FILE" \
    || { printf '%s is not a PEM certificate\n' "$CA_FILE" >&2; exit 1; }
  install -d -m 0755 "$(dirname "$CA_TARGET")"
  install -m 0644 "$CA_FILE" "$CA_TARGET"
  log "CA for containerd: $CA_TARGET"
fi

before=''
[ -f "$REGISTRIES_FILE" ] && before="$(cat "$REGISTRIES_FILE")"

# Written by python rather than by hand: registries.yaml may already hold mirrors the operator
# added, and a YAML merge that drops them would break unrelated pulls.
python3 - "$REGISTRY_HOST" "$SCHEME" "$CA_TARGET" "$REGISTRIES_FILE" <<'PY'
import pathlib
import sys

host, scheme, ca_target, target = sys.argv[1:5]

try:
    import yaml
except ModuleNotFoundError:
    raise SystemExit("python3-yaml is required to merge " + target)

path = pathlib.Path(target)
data = {"mirrors": {}}
if path.exists():
    loaded = yaml.safe_load(path.read_text() or "{}") or {}
    if isinstance(loaded, dict):
        data = loaded

mirrors = data.setdefault("mirrors", {})
mirror = mirrors.setdefault(host, {})
# Replace, do not append: an http endpoint listed first would still be the one containerd uses
# after the switch to https.
mirror["endpoint"] = [f"{scheme}://{host}"]
if scheme == "https":
    if not ca_target:
        raise SystemExit("https needs a CA path for tls.ca_file")
    tls = mirror.setdefault("tls", {})
    tls["ca_file"] = ca_target
    # Explicit: the default is already false, and saying it makes it obvious the certificate is
    # verified rather than waved through.
    tls["insecure_skip_verify"] = False
else:
    mirror.pop("tls", None)

path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(yaml.safe_dump(data, sort_keys=False))
PY

if [ "$(cat "$REGISTRIES_FILE")" = "$before" ]; then
  log "$REGISTRIES_FILE already says $SCHEME://$REGISTRY_HOST: nothing to change"
  exit 0
fi
log "$REGISTRIES_FILE now mirrors $REGISTRY_HOST over $SCHEME"

if [ "$RESTART" = 1 ]; then
  # containerd only reads this file when k3s starts.
  systemctl restart k3s && log 'k3s restarted' \
    || warn 'could not restart k3s: do it yourself, or the new endpoint takes effect at the next restart'
fi
