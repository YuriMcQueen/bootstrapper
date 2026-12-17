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
# CA_NICK   label of the anchor and of the entry in the browser database. The anchor's file name is
#           a slug of it, because a name with spaces is not something every trust tool reads (see
#           CA_SLUG below).
# CA_OWNER  the user whose ~/.pki/nssdb browsers also read (Chromium reads that database in
#           addition to the system store, so trusting the CA system-wide is not quite enough).
set -euo pipefail

MODE=install
case "${1:-}" in
  '') ;;
  --remove) MODE=remove ;;
  -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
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

# NSS will not write to a certificate database before its token is logged in, so a plain
# `certutil -A` stops and prints `Enter Password or Pin for "NSS Certificate DB":`, which reads like
# a secret being requested. For a database Chrome, Firefox or this script created that password is
# empty - the token is simply marked login-required, so the prompt appears anyway. Nobody is at this
# terminal during a phase run, and certutil retries the prompt three times before failing, so the
# empty password is supplied from a file: it either works, or it fails immediately and the operator
# is told what to run themselves. A database with a real password (a Firefox master password) stays
# the operator's business.
NSS_PW_FILE=
nss_login() {
  if [ -z "$NSS_PW_FILE" ]; then
    NSS_PW_FILE="$(mktemp)"
    printf '\n' > "$NSS_PW_FILE"   # the empty password, on a line of its own
    chmod 644 "$NSS_PW_FILE"       # certutil runs as CA_OWNER, and this holds no secret
  fi
  printf -- "-f '%s'" "$NSS_PW_FILE"
}
trap 'if [ -n "${NSS_PW_FILE:-}" ]; then rm -f "$NSS_PW_FILE"; fi' EXIT

# Root is what writing to the trust store needs. A dry run writes nothing, so it stays runnable by
# an unprivileged shell - that is how phase 25 shows the command it could not run.
if [ "$(id -u)" != 0 ] && [ "$DRY_RUN" != 1 ]; then
  printf 'needs root: sudo env CA_OWNER=%s CA_FILE=%s bash %s %s\n' \
    "$(id -un)" "${CA_FILE:-<ca.pem>}" "$0" "$([ "$MODE" = remove ] && printf -- '--remove')" >&2
  exit 1
fi
[ -n "$CA_FILE" ] || { printf 'CA_FILE is required (the CA certificate phase 25 exported)\n' >&2; exit 2; }

# Which trust store this distribution has. Debian/Ubuntu keep anchors under
# /usr/local/share/ca-certificates and regenerate a bundle; Fedora/RHEL-family use
# /etc/pki/ca-trust. Anything else gets the manual path instead of a half-done install.
#
# ANCHOR_EXT is not a style choice. Debian's update-ca-certificates walks the anchor directory with
# `find -L "$LOCALCERTSDIR" -type f -name '*.crt'` (line 170 of /usr/sbin/update-ca-certificates,
# Ubuntu 26.04 ca-certificates 20261130), so a .pem anchor placed there is simply never read: the
# file looks installed, the refresh tool prints its usual two lines, and the only symptom is a
# browser warning hours later. Both stores read .crt, so this writes .crt.
if command -v update-ca-certificates >/dev/null 2>&1; then
  STORE=debian
  ANCHOR_DIR=/usr/local/share/ca-certificates
  BUNDLE=/etc/ssl/certs/ca-certificates.crt
elif command -v update-ca-trust >/dev/null 2>&1; then
  STORE=fedora
  ANCHOR_DIR=/etc/pki/ca-trust/source/anchors
  BUNDLE=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem
else
  STORE=none
  ANCHOR_DIR=
  BUNDLE=
fi
ANCHOR_EXT=crt

# The anchor's file name, from the CA's human-readable name ("Bootstrapper Local CA" by default,
# which is what a user sees in a certificate viewer and stays in the certificate itself). Spaces in
# a file name are not safe through the glob-iterating tools in this path, so the file gets a slug.
slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_' | sed 's/__/_/g; s/^_//; s/_$//'; }
CA_SLUG="$(slug "$CA_NICK")"
[ -n "$CA_SLUG" ] || CA_SLUG=bootstrapper-local

if [ "$MODE" = remove ]; then
  # Only what this script put there: the anchor under every file name it has used (the .pem
  # extension this script wrote before ANCHOR_EXT existed, and the spaced name a CA_NICK produces),
  # plus the symlink update-ca-certificates derives from the anchor's file name.
  if [ "$STORE" != none ]; then
    run "rm -f '$ANCHOR_DIR/$CA_SLUG.$ANCHOR_EXT' '$ANCHOR_DIR/$CA_SLUG.pem' '$ANCHOR_DIR/$CA_NICK.$ANCHOR_EXT' '$ANCHOR_DIR/$CA_NICK.pem' '/etc/ssl/certs/$CA_SLUG.pem' '/etc/ssl/certs/$CA_NICK.pem'"
    # --fresh rebuilds the hash links, which is what a removal needs; a plain refresh only adds.
    if [ "$STORE" = debian ]; then run "update-ca-certificates --fresh"; else run "update-ca-trust extract"; fi
  fi
  # The browser database entry has to go under the owner's own uid to touch their database.
  if [ -n "$CA_OWNER" ] && [ "$CA_OWNER" != root ] && command -v certutil >/dev/null 2>&1 \
     && command -v runuser >/dev/null 2>&1; then
    owner_home="$(getent passwd "$CA_OWNER" | cut -d: -f6)"
    if [ -n "$owner_home" ] && [ -d "$owner_home/.pki/nssdb" ]; then
      run "runuser -u '$CA_OWNER' -- certutil -D -n '$CA_NICK' $(nss_login) -d 'sql:$owner_home/.pki/nssdb' >/dev/null 2>&1 || true"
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
  printf '  Debian/Ubuntu: cp %s /usr/local/share/ca-certificates/%s.crt && sudo update-ca-certificates\n' "$CA_FILE" "$CA_SLUG"
  printf '  Fedora/RHEL:   sudo cp %s /etc/pki/ca-trust/source/anchors/ && sudo update-ca-trust\n' "$CA_FILE"
  printf '  macOS client:  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain %s\n' "$CA_FILE"
  exit 1
}

log "installing $CA_FILE as $CA_SLUG.$ANCHOR_EXT ($STORE trust store)"
run "mkdir -p '$ANCHOR_DIR'"
# A leftover anchor of ours under another extension would sit there unread forever (see ANCHOR_EXT)
# and keep the operator guessing, so it is removed before the refresh rather than beside it.
for stale in "$ANCHOR_DIR"/*; do
  if [ ! -e "$stale" ]; then continue; fi
  base="$(basename "$stale")"
  if [ "${base##*.}" = "$ANCHOR_EXT" ]; then continue; fi
  if [ "$(slug "${base%.*}")" != "$CA_SLUG" ]; then continue; fi
  log "removing the stale anchor $base: $STORE only reads *.$ANCHOR_EXT from $ANCHOR_DIR"
  run "rm -f '$stale' '/etc/ssl/certs/$(slug "${base%.*}").pem' '/etc/ssl/certs/${base%.*}.pem'"
done
run "install -m 0644 '$CA_FILE' '$ANCHOR_DIR/$CA_SLUG.$ANCHOR_EXT'"
if [ "$STORE" = debian ]; then run "update-ca-certificates"; else run "update-ca-trust extract"; fi

# Installed is not the same as trusted - the ignored extension above is precisely the failure this
# script used to have, reported as success. Compare the certificate's own base64 body (newlines out
# of both sides) with the bundle clients actually read: that answers "is this certificate an anchor"
# without depending on file names or symlinks.
if [ "$DRY_RUN" != 1 ] && [ -n "$BUNDLE" ] && [ -r "$BUNDLE" ]; then
  body="$(openssl x509 -in "$CA_FILE" -outform pem | sed '1d;$d' | tr -d '\n')"
  if [ "$STORE" = debian ]; then refresh='update-ca-certificates'; else refresh='update-ca-trust extract'; fi
  if tr -d '\n' < "$BUNDLE" | grep -qF -- "$body"; then
    log "the system store now trusts it: $BUNDLE"
  else
    warn "$CA_FILE is still not an anchor in $BUNDLE, so curl and browsers keep warning. Check $ANCHOR_DIR/$CA_SLUG.$ANCHOR_EXT, then rerun: sudo $refresh"
    exit 1
  fi
fi

# Chromium and friends keep a second trust database per user, ~/.pki/nssdb, and on Linux they take
# user-added anchors from there, so a successful system import is not quite enough for Chrome.
# certutil comes from libnss3-tools / nss-tools rather than a base install, and the symptom of not
# having it is a browser that still warns - so that case is a warning here, not silence. The system
# store above is what curl, Go binaries, Node and Python use.
if [ -z "$CA_OWNER" ] || [ "$CA_OWNER" = root ] || ! command -v runuser >/dev/null 2>&1; then
  warn "no CA_OWNER to update a browser database for: rerun with CA_OWNER=\$(id -un)"
elif ! command -v certutil >/dev/null 2>&1; then
  warn "certutil is not installed, so $CA_OWNER's browsers (Chrome, Chromium, Brave) still warn. Fix: sudo apt install libnss3-tools, then rerun: sudo env CA_OWNER=$CA_OWNER CA_FILE='$CA_FILE' bash $0"
else
  owner_home="$(getent passwd "$CA_OWNER" | cut -d: -f6)"
  if [ -z "$owner_home" ]; then
    warn "no home directory for $CA_OWNER, leaving any browser database alone"
  else
    db="$owner_home/.pki/nssdb"
    run "install -d -m 700 -o '$CA_OWNER' -g '$(id -gn "$CA_OWNER")' '$db'"
    # An empty password is the only kind a background unlock can satisfy; there is nothing secret in
    # a database whose only entry is a public certificate.
    run "runuser -u '$CA_OWNER' -- sh -c 'certutil -N -d sql:$db --empty-password >/dev/null 2>&1 || true'"
    if run "runuser -u '$CA_OWNER' -- certutil -A -n '$CA_NICK' -t 'C,,' -i '$CA_FILE' $(nss_login) -d 'sql:$db'"; then
      # -A exits 0 whether or not the entry is readable now; -L is the proof, and a nickname that is
      # not in the database is, again, the browser-still-warns case.
      if [ "$DRY_RUN" = 1 ] \
         || runuser -u "$CA_OWNER" -- certutil -L -n "$CA_NICK" $(nss_login) -d "sql:$db" >/dev/null 2>&1; then
        log "also trusted by $CA_OWNER's NSS databases (Chromium-family browsers)"
      else
        warn "$CA_NICK is not readable in $db afterwards; look with: certutil -L -d sql:\$HOME/.pki/nssdb"
      fi
    else
      warn "could not write to $db. As $CA_OWNER (the password is empty unless you set one in Firefox, so pressing Enter is usually the answer): certutil -A -n $CA_NICK -t 'C,,' -i '$CA_FILE' -d sql:\$HOME/.pki/nssdb"
    fi
  fi
fi

log "done. Firefox keeps its own store: about:preferences#certificates -> Authorities -> Import"
log "other machines need the same file: see EDGE_TLS_CA_FILE in phase 25's output"
