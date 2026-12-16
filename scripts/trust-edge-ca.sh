#!/usr/bin/env bash
# Make this host trust the bootstrap's internal edge CA, so https://<host>.<zone> needs no
# "Advanced -> Proceed anyway" click and curl/aws/tofu need no -k or --cacert.
#
# A browser trusts a certificate only through a CA it already trusts, so the CA has to be in the
# operating system's trust store: that is host configuration, it needs root, and it is the one step
# phase 25 cannot do from inside a pod. Everything else about the certificates is automated.
#
# Called by bootstrap.sh phase 25 (which runs the same three-way split as the DNS host phase:
# already root, passwordless sudo, or print the command). By hand, after copying the CA file to
# another machine:
#
#   sudo env CA_OWNER=$(id -un) CA_FILE=./edge-ca.pem bash scripts/trust-edge-ca.sh
#   sudo env CA_OWNER=$(id -un) bash scripts/trust-edge-ca.sh --remove
#
# CA_FILE   the CA certificate (public half) to install or remove. Required.
# CA_NICK   name of the anchor file and of the entry in the browser database.
# CA_OWNER  the user whose ~/.pki/nssdb browsers also read (Chromium reads that database in
#           addition to the system store, so trusting the CA system-wide is not quite enough).
set -euo pipefail

MODE=install
case "${1:-}" in
  '') ;;
  --remove) MODE=remove ;;
  -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
  *) printf 'unknown argument: %s (expected --remove or nothing)\n' "$1" >&2; exit 2 ;;
esac

CA_FILE="${CA_FILE:-}"
CA_NICK="${CA_NICK:-bootstrapper-local}"
CA_OWNER="${CA_OWNER:-${SUDO_USER:-}}"
DRY_RUN="${DRY_RUN:-0}"

log() { printf '[edge-ca] %s\n' "$*"; }
warn() { printf '[edge-ca] WARN: %s\n' "$*" >&2; }
run() {
  if [ "$DRY_RUN" = 1 ]; then printf '[edge-ca] [dry] %s\n' "$*"; else eval "$@"; fi
}

# Root is what writing to the trust store needs. A dry run writes nothing, so it stays runnable by
# an unprivileged shell - that is how phase 25 shows the command it could not run.
if [ "$(id -u)" != 0 ] && [ "$DRY_RUN" != 1 ]; then
  printf 'needs root: sudo env CA_OWNER=%s CA_FILE=%s bash %s %s\n' \
    "$(id -un)" "${CA_FILE:-<ca.pem>}" "$0" "$([ "$MODE" = remove ] && printf -- '--remove')" >&2
  exit 1
fi
[ -n "$CA_FILE" ] || { printf 'CA_FILE is required (the CA certificate phase 25 exported)\n' >&2; exit 2; }

# Which trust store this distribution has. Debian/Ubuntu keep anchors as PEMs under
# /usr/local/share/ca-certificates and regenerate the bundle; Fedora/RHEL-family use
# /etc/pki/ca-trust. Anything else gets the manual path instead of a half-done install.
if command -v update-ca-certificates >/dev/null 2>&1; then
  STORE=debian
  ANCHOR_DIR=/usr/local/share/ca-certificates
elif command -v update-ca-trust >/dev/null 2>&1; then
  STORE=fedora
  ANCHOR_DIR=/etc/pki/ca-trust/source/anchors
else
  STORE=none
  ANCHOR_DIR=
fi

if [ "$MODE" = remove ]; then
  # Only what this script put there: the anchor file and the symlink the refresh tool made from it.
  if [ "$STORE" != none ]; then
    run "rm -f '$ANCHOR_DIR/$CA_NICK.pem' '/etc/ssl/certs/$CA_NICK.pem'"
    # --fresh rebuilds the hash links, which is what a removal needs; a plain refresh only adds.
    if [ "$STORE" = debian ]; then run "update-ca-certificates --fresh"; else run "update-ca-trust extract"; fi
  fi
  # The browser database entry has to go under the owner's own uid to touch their database.
  if [ -n "$CA_OWNER" ] && [ "$CA_OWNER" != root ] && command -v certutil >/dev/null 2>&1 \
     && command -v runuser >/dev/null 2>&1; then
    owner_home="$(getent passwd "$CA_OWNER" | cut -d: -f6)"
    if [ -n "$owner_home" ] && [ -d "$owner_home/.pki/nssdb" ]; then
      run "runuser -u '$CA_OWNER' -- certutil -D -n '$CA_NICK' -d 'sql:$owner_home/.pki/nssdb' >/dev/null 2>&1 || true"
    fi
  fi
  log "removed the $CA_NICK anchor. Firefox keeps its own store: about:preferences#certificates -> Authorities"
  exit 0
fi

# An anchor is only as good as the certificate in it, and an empty or truncated file would be
# installed under a plausible name and fail as "unknown CA" later, far from its cause.
[ -r "$CA_FILE" ] || { printf 'cannot read %s\n' "$CA_FILE" >&2; exit 1; }
grep -q 'BEGIN CERTIFICATE' "$CA_FILE" \
  || { printf '%s is not a PEM certificate (it should be the CA certificate, not a key or a leaf)\n' "$CA_FILE" >&2; exit 1; }
if ! openssl x509 -in "$CA_FILE" -noout -text 2>/dev/null | grep -q 'CA:TRUE'; then
  warn "$CA_FILE is not a CA certificate: clients will still warn about anything it did not sign as an issuer"
fi
[ "$STORE" != none ] || {
  warn "no update-ca-certificates or update-ca-trust here: cannot install $CA_FILE automatically"
  printf '  Debian/Ubuntu: cp %s /usr/local/share/ca-certificates/%s.pem && sudo update-ca-certificates\n' "$CA_FILE" "$CA_NICK"
  printf '  Fedora/RHEL:   sudo cp %s /etc/pki/ca-trust/source/anchors/ && sudo update-ca-trust\n' "$CA_FILE"
  printf '  macOS client:  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain %s\n' "$CA_FILE"
  exit 1
}

log "installing $CA_FILE as '$CA_NICK' ($STORE trust store)"
run "mkdir -p '$ANCHOR_DIR'"
run "install -m 0644 '$CA_FILE' '$ANCHOR_DIR/$CA_NICK.pem'"
if [ "$STORE" = debian ]; then run "update-ca-certificates"; else run "update-ca-trust extract"; fi

# Chromium and friends keep a second trust database per user. certutil is part of nss-tools, not a
# base install, so this is an improvement where available and silence otherwise - the system store
# above is what curl, Go binaries, Node and Python use.
if [ -n "$CA_OWNER" ] && [ "$CA_OWNER" != root ] && command -v certutil >/dev/null 2>&1 \
   && command -v runuser >/dev/null 2>&1; then
  owner_home="$(getent passwd "$CA_OWNER" | cut -d: -f6)"
  if [ -n "$owner_home" ]; then
    db="$owner_home/.pki/nssdb"
    run "install -d -m 700 -o '$CA_OWNER' -g '$(id -gn "$CA_OWNER")' '$db'"
    # An empty password is the only kind a background unlock can satisfy; there is nothing secret in
    # a database whose only entry is a public certificate.
    run "runuser -u '$CA_OWNER' -- sh -c 'certutil -N -d sql:$db --empty-password >/dev/null 2>&1 || true'"
    if run "runuser -u '$CA_OWNER' -- certutil -A -n '$CA_NICK' -t 'C,,' -i '$CA_FILE' -d 'sql:$db'"; then
      log "also trusted by $CA_OWNER's NSS databases (Chromium-family browsers)"
    else
      warn "could not update $db; do it by hand: certutil -A -n $CA_NICK -t 'C,,' -i $CA_FILE -d sql:$HOME/.pki/nssdb"
    fi
  fi
fi

log "done. Firefox keeps its own store: about:preferences#certificates -> Authorities -> Import"
log "other machines need the same file: see EDGE_TLS_CA_FILE in phase 25's output"
