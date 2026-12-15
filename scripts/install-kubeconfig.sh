#!/usr/bin/env bash
# Merge the k3s admin kubeconfig into the operator's kubeconfig.
#
# k3s writes /etc/rancher/k3s/k3s.yaml with the generic names cluster/user/context
# all called `default`, and it regenerates the CA + client certificate whenever a
# cluster is rebuilt. Copying that file over ~/.kube/config destroys every other
# cluster in it; not copying it leaves a stale CA that only the k3s kubectl
# wrapper hides (the wrapper falls back to k3s.yaml, so `kubectl` keeps working
# while helm and flux fail with `x509: certificate signed by unknown authority`).
# So merge instead: write the local cluster under one predictable name and leave
# everything else in the file alone.
#
# Usage:
#   scripts/install-kubeconfig.sh                 # merge, then verify against the API
#   scripts/install-kubeconfig.sh --check         # exit 0 when the target is already current
#   scripts/install-kubeconfig.sh --dry-run       # print the actions, change nothing
#   scripts/install-kubeconfig.sh --print-target  # print the destination path and exit
#
# Config (env vars; no config.env needed):
#   KUBECONFIG_SRC   admin kubeconfig to read (default /etc/rancher/k3s/k3s.yaml)
#   KUBECONFIG       file to merge into; the first path when it is a :-list
#                    (default $HOME/.kube/config)
#   KUBE_CONTEXT     name of the merged cluster/user/context (default k3s-local)
#   DRY=1            same as --dry-run
#
# Exit codes: 0 ok | 1 error | 2 usage | 3 source unreadable and no sudo
set -euo pipefail

DRY="${DRY:-0}"
QUIET=0
CHECK=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --check) CHECK=1 ;;
    --quiet) QUIET=1 ;;
    --print-target) PRINT_TARGET=1 ;;
    -h|--help) grep -E '^#( |$)' "$0" | sed 's/^# \?//'; exit 0 ;;
    *) echo "unknown arg: $arg" >&2; exit 2 ;;
  esac
done

log()  { [ "$QUIET" = 1 ] || printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n'  "$*" >&2; }
die()  { printf '\033[1;31mXX\033[0m %s\n'  "$*" >&2; exit 1; }

SRC_ADMIN=/etc/rancher/k3s/k3s.yaml
CTX="${KUBE_CONTEXT:-k3s-local}"

# kubectl's mutating commands pick an arbitrary file when KUBECONFIG is a list,
# so settle on one path here and always pass it explicitly.
DST="${KUBECONFIG:-$HOME/.kube/config}"
DST="${DST%%:*}"
if [ "${PRINT_TARGET:-0}" = 1 ]; then printf '%s\n' "$DST"; exit 0; fi

command -v kubectl >/dev/null 2>&1 || die "kubectl is required (k3s ships /usr/local/bin/kubectl)"
command -v jq      >/dev/null 2>&1 || die "missing dependency: jq"
[ "$DST" != "$SRC_ADMIN" ] || die "refusing to merge $SRC_ADMIN into itself"

# --- source: the admin kubeconfig; escalate only the read when needed --------
SRC="${KUBECONFIG_SRC:-$SRC_ADMIN}"
[ -f "$SRC" ] || die "no kubeconfig at $SRC: is k3s installed?"
WORK=""
cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT
if [ ! -r "$SRC" ]; then
  WORK="$(mktemp -d)"; chmod 700 "$WORK"
  if sudo -n true 2>/dev/null; then
    sudo install -m 600 -o "$(id -un)" "$SRC" "$WORK/src.yaml" \
      || die "sudo cannot read $SRC"
    SRC="$WORK/src.yaml"
  else
    warn "$SRC is not readable by $(id -un) and passwordless sudo is unavailable"
    printf '   make it readable once (as root), then rerun:\n' >&2
    printf '     chmod 644 %s\n' "${KUBECONFIG_SRC:-$SRC_ADMIN}" >&2
    printf '   or keep write-kubeconfig-mode "0644" in /etc/rancher/k3s/config.yaml\n' >&2
    exit 3
  fi
fi

# kubectl parses the YAML (--raw keeps the certificates embedded instead of
# rewriting them into file paths); jq then reads the JSON. Base64 never contains a
# tab, so one TSV row carries all six fields.
view() { kubectl --kubeconfig="$1" config view --raw -o json 2>/dev/null || true; }
SRC_JSON="$(view "$SRC")"
[ -n "$SRC_JSON" ] || die "cannot parse $SRC"
SRC_CTX="$(printf '%s' "$SRC_JSON" | jq -r '."current-context" // empty')"
SRC_TSV="$(printf '%s' "$SRC_JSON" | jq -r --arg c "$SRC_CTX" '
  # Resolve the names at the root first: inside .clusters[] the context is a
  # cluster object, so .contexts is not reachable from there.
  ( [ .contexts[]? | select(.name == $c) | .context.cluster ][0] // "" ) as $cn
| ( [ .contexts[]? | select(.name == $c) | .context.user   ][0] // "" ) as $un
| ( if $c == "" or $cn == "" then .clusters[0] else ( .clusters[]? | select(.name == $cn) ) end ) as $cl
| ( if $c == "" or $un == "" then .users[0]    else ( .users[]?    | select(.name == $un) ) end ) as $us
| [ $cl.name, $cl.cluster.server, ($cl.cluster["certificate-authority-data"] // ""),
    $us.name, ($us.user["client-certificate-data"] // ""), ($us.user["client-key-data"] // "") ]
| @tsv')"
IFS=$'\t' read -r SRC_CLUSTER SRC_SERVER SRC_CA SRC_USER SRC_CERT SRC_KEY <<<"$SRC_TSV" || true

[ -n "${SRC_SERVER:-}" ] || die "no cluster server found in the admin kubeconfig"
if [ -z "$SRC_CA" ] || [ -z "$SRC_CERT" ] || [ -z "$SRC_KEY" ]; then
  die "$SRC carries no embedded CA/client certificate: expected the k3s admin kubeconfig"
fi

# --- compare: does the target already hold exactly these credentials? --------
dst_field() { # <jq expression over the destination config>
  local j; j="$(view "$DST")"
  [ -n "$j" ] || return 0
  printf '%s' "$j" | jq -r "$1" 2>/dev/null || true
}
dst_current() {
  local j; j="$(view "$DST")"
  [ -n "$j" ] || return 1
  printf '%s' "$j" | jq -e --arg n "$CTX" --arg srv "$SRC_SERVER" --arg ca "$SRC_CA" \
      --arg crt "$SRC_CERT" --arg key "$SRC_KEY" '
    [ (.clusters[]?  | select(.name == $n) | .cluster.server),
      (.clusters[]?  | select(.name == $n) | .cluster["certificate-authority-data"] // ""),
      (.users[]?     | select(.name == $n) | .user["client-certificate-data"] // ""),
      (.users[]?     | select(.name == $n) | .user["client-key-data"] // ""),
      (.contexts[]?  | select(.name == $n) | .context.cluster),
      (.contexts[]?  | select(.name == $n) | .context.user) ]
    == [ $srv, $ca, $crt, $key, $n, $n ]' >/dev/null 2>&1
}
if [ "$CHECK" = 1 ]; then
  if dst_current; then exit 0; else exit 1; fi
fi
if dst_current; then
  log "$DST already current for context $CTX"
  exit 0
fi

# --- write: only the $CTX cluster/user/context ------------------------------
[ -n "$WORK" ] || { WORK="$(mktemp -d)"; chmod 700 "$WORK"; }
printf '%s' "$SRC_CA"   | base64 -d > "$WORK/ca.pem"
printf '%s' "$SRC_CERT" | base64 -d > "$WORK/client.crt"
printf '%s' "$SRC_KEY"  | base64 -d > "$WORK/client.key"

kctl_config() { # <description> <kubectl config args...>
  local desc="$1"; shift
  if [ "$DRY" = 1 ]; then printf '   [dry] %s\n' "$desc"; return 0; fi
  log "$desc"
  kubectl --kubeconfig="$DST" config "$@" >/dev/null
}

if [ "$DRY" = 1 ]; then
  printf '   [dry] backup %s, then merge %s as context %s\n' "$DST" "$SRC" "$CTX"
  printf '   [dry] source cluster=%s server=%s\n' "$SRC_CLUSTER" "$SRC_SERVER"
  exit 0
fi

mkdir -p "$(dirname "$DST")" && chmod 700 "$(dirname "$DST")"
if [ -f "$DST" ]; then
  backup="$DST.pre-${CTX}.$(date +%Y%m%d-%H%M%S).bak"
  cp -p "$DST" "$backup" && log "backed up $DST -> $backup"
fi

kctl_config "set cluster $CTX -> $SRC_SERVER" \
  set-cluster "$CTX" --server="$SRC_SERVER" --certificate-authority="$WORK/ca.pem" --embed-certs=true
kctl_config "set credentials $CTX" \
  set-credentials "$CTX" --client-certificate="$WORK/client.crt" --client-key="$WORK/client.key" --embed-certs=true
kctl_config "set context $CTX" set-context "$CTX" --cluster="$CTX" --user="$CTX"

# Keep the operator's current context unless there is none, or it is already ours:
# switching away from an unrelated cluster is a surprise, not a fix.
CUR="$(dst_field '."current-context" // empty')"
if [ -z "$CUR" ] || [ "$CUR" = "$CTX" ]; then
  kctl_config "select context $CTX" use-context "$CTX"
fi

# Self-heal the old copy-over behaviour: a leftover `default` triple that provably
# describes this same local API and that no other context uses is stale junk from
# a previous clobber. Anything else is left alone.
if [ "$(dst_field '.contexts[]? | select(.name == "default") | .context.cluster')" = "default" ]; then
  dup_server="$(dst_field '.clusters[]? | select(.name == "default") | .cluster.server')"
  dup_users="$(dst_field ".contexts[]? | select(.name != \"default\" and (.context.cluster == \"default\" or .context.user == \"default\")) | .name")"
  if [ "$dup_server" = "$SRC_SERVER" ] && [ -z "$dup_users" ]; then
    log "dropping the stale 'default' entries of this local cluster"
    kubectl --kubeconfig="$DST" config unset contexts.default >/dev/null
    kubectl --kubeconfig="$DST" config unset clusters.default >/dev/null
    kubectl --kubeconfig="$DST" config unset users.default  >/dev/null
    if [ "$(dst_field '."current-context" // empty')" = "default" ]; then
      kubectl --kubeconfig="$DST" config use-context "$CTX" >/dev/null
    fi
  fi
fi

chmod 600 "$DST" 2>/dev/null || true
dst_current || die "the merged $DST does not match $SRC"

# --- verify: only a failure while the API answers elsewhere is a real error ---
if kubectl --kubeconfig="$DST" --context="$CTX" --request-timeout=10s auth can-i get nodes >/dev/null 2>&1; then
  log "$DST serves the k3s API as context $CTX"
elif kubectl --kubeconfig="$SRC" --request-timeout=5s auth can-i get nodes >/dev/null 2>&1; then
  die "merged $DST still cannot reach the API although $SRC can: check the certificate data of context $CTX"
else
  warn "k3s API not reachable yet; wrote $DST anyway (waiting for the API is the caller's job)"
fi
