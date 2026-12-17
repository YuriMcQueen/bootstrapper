#!/usr/bin/env bash
# Idempotent bootstrap for the local k3s GitLab + registry + Flux demo infrastructure.
#
# Requires a Linux host with systemd: it installs k3s and Cilium (eBPF) on the
# host, restarts k3s via systemctl and configures systemd-resolved. On macOS or
# Windows run it inside a Linux VM (see the Requirements section in README.md).
#
#   ./bootstrap.sh                 # run every phase
#   ./bootstrap.sh --phase=20      # run one phase
#   ./bootstrap.sh --from=40       # run phases 40..last
#   ./bootstrap.sh --dry-run       # print actions, change nothing
#   ./bootstrap.sh --no-sudo       # skip root host mutations
#   ./bootstrap.sh --list          # list phases
#   ./bootstrap.sh --uninstall     # remove everything the bootstrap installed
#   ./bootstrap.sh --uninstall-k3s # also uninstall k3s itself (full nuke)
#   ./bootstrap.sh --uninstall --yes --dry-run   # preview the teardown
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$REPO_DIR/config.env"

DRY=0; NO_SUDO=0; ONLY=""; FROM=""; LIST=0; YES=0; UNINSTALL=0; UNINSTALL_K3S=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --no-sudo) NO_SUDO=1 ;;
    --list) LIST=1 ;;
    --yes|-y) YES=1 ;;
    --uninstall) UNINSTALL=1 ;;
    --uninstall-k3s) UNINSTALL=1; UNINSTALL_K3S=1 ;;
    --phase=*) ONLY="${arg#*=}" ;;
    --from=*)  FROM="${arg#*=}" ;;
    -h|--help) grep -E '^#( |$)' "$0" | sed 's/^# \?//'; exit 0 ;;
    *) echo "unknown arg: $arg" >&2; exit 2 ;;
  esac
done

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n'  "$*" >&2; }
die()  { printf '\033[1;31mXX\033[0m %s\n'  "$*" >&2; exit 1; }

run_cmd() {
  if [ "$DRY" = 1 ]; then
    printf '   [dry] %s\n' "$*"
  else
    eval "$*"
  fi
}

need() { command -v "$1" >/dev/null 2>&1 || die "missing dependency: $1"; }

# `helm repo add` on a name that already exists is an error, not a no-op:
#   Error: repository name (gitlab) already exists, please specify a different name
# and a trailing slash in the URL counts as a different repo, which is exactly what a host that
# followed GitLab's own install docs (`helm repo add gitlab https://charts.gitlab.io/`) has. The
# phases below are meant to be rerunnable, so they add through this instead.
helm_repo_add() {
  run_cmd "helm repo add '$1' '$2' --force-update"
}

write_if_not_dry() {
  local file="$1"
  if [ "$DRY" = 1 ]; then
    printf '   [dry] write %s\n' "$file"
    return 0
  fi
  mkdir -p "$(dirname "$file")"
  cat > "$file"
}

PHASES=("10:k3s-prep" "15:cilium" "20:local-dns" "25:edge-tls" "30:external-deps" "40:gitlab" "45:floci" "50:project" "60:secrets" "70:flux" "80:push-infra" "90:verify")
if [ "$LIST" = 1 ]; then printf '%s\n' "${PHASES[@]}"; exit 0; fi

[ -f "$CONFIG_FILE" ] || die "missing $CONFIG_FILE  (cp config.example.env config.env)"
# shellcheck disable=SC1090
set -a; . "$CONFIG_FILE"; set +a

LOCAL_DOMAIN="${LOCAL_DOMAIN:-example.internal}"
DNS_NAMESPACE="${DNS_NAMESPACE:-local-dns}"
DNS_NODE_PORT="${DNS_NODE_PORT:-31053}"
GITLAB_NAMESPACE="${GITLAB_NAMESPACE:-gitlab}"
GITLAB_CHART="${GITLAB_CHART:-gitlab/gitlab}"
GITLAB_CHART_VERSION="${GITLAB_CHART_VERSION:-10.6.5}"
GITLAB_CHART_REF="${GITLAB_CHART_REF:-v${GITLAB_CHART_VERSION}}"
GITLAB_CHART_REPO="${GITLAB_CHART_REPO:-https://gitlab.com/gitlab-org/charts/gitlab.git}"
GITLAB_CHART_CACHE_DIR="${GITLAB_CHART_CACHE_DIR:-.bootstrap-cache/gitlab-charts}"
# The GitLab chart's own dev_dependencies.sh (phase 30) pulls the Garage chart from
# a git ref through the helm-git plugin, and installs that plugin with
# `--verify=false` - a flag only helm 4 accepts. helm 3 rejects it, the script runs
# `set -eo pipefail`, and phase 30 dies on an unrelated-looking flag error with
# Garage uninstalled and no dependency values written. Upstream skips the plugin
# install when the plugin is already there, so bootstrap installs it first, without
# the flag. Set false to leave helm untouched and patch the vendored script instead.
GITLAB_HELM_GIT_FIX="${GITLAB_HELM_GIT_FIX:-true}"
GITLAB_HELM_GIT_PLUGIN_URL="${GITLAB_HELM_GIT_PLUGIN_URL:-https://github.com/aslafy-z/helm-git}"
GITLAB_SSH_PORT="${GITLAB_SSH_PORT:-2222}"
GITLAB_RUNNER_INSTALL="${GITLAB_RUNNER_INSTALL:-true}"
GITLAB_RUNNER_CONCURRENT="${GITLAB_RUNNER_CONCURRENT:-2}"
# `privileged = true` is what lets a pipeline run `docker build`: the Kubernetes
# executor then starts `services: [docker:dind]`, whose daemon needs a writable
# /proc. The alternative is a daemonless builder (kaniko), which cannot read the
# registry's CA from the daemon's trust store and needs its own plumbing, so the
# default builds with Docker. Set false to close the cluster again: a privileged
# job pod can reach the node's kernel, so treat everything it checks out as code
# that runs on this machine (single-user lab cluster, no multi-tenant projects).
GITLAB_RUNNER_PRIVILEGED="${GITLAB_RUNNER_PRIVILEGED:-true}"
EXTERNAL_DNS_CHART_VERSION="${EXTERNAL_DNS_CHART_VERSION:-1.20.0}"

# k3s install / detection (phase 10). K3S_INSTALL=false only detects, never installs.
K3S_INSTALL="${K3S_INSTALL:-true}"
K3S_VERSION="${K3S_VERSION:-}"
K3S_INSTALL_URL="${K3S_INSTALL_URL:-https://get.k3s.io}"
K3S_SERVER_EXEC="${K3S_SERVER_EXEC:---disable traefik}"
K3S_GATEWAY_API_VERSION="${K3S_GATEWAY_API_VERSION:-v1.2.1}"
K3S_WAIT_TIMEOUT="${K3S_WAIT_TIMEOUT:-300}"
# Pin the address k3s advertises for this node (scripts/pin-k3s-node-ip.sh writes
# `node-ip` into /etc/rancher/k3s/config.yaml). Unpinned, k3s advertises whatever
# address the kernel picks at start time, so a reboot onto a second interface - or
# a second NetworkManager profile carrying its own static address - silently moves
# the node while the host resolver, Cilium and /etc/hosts keep using NODE_IP. Set
# false only when the node's address genuinely changes between boots.
K3S_PIN_NODE_IP="${K3S_PIN_NODE_IP:-true}"

NODE_IP="${NODE_IP:-}"
[ -n "$NODE_IP" ] || NODE_IP="$("$REPO_DIR/scripts/get-host-ip.sh" 2>/dev/null || true)"
[ -n "$NODE_IP" ] || NODE_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
[ -n "$NODE_IP" ] || die "NODE_IP unset and auto-detect failed"

# NODE_IP is a promise the whole setup keeps, not a guess: the host resolver routes
# the zone to NODE_IP:DNS_NODE_PORT, Cilium addresses the node with it, and k3s
# advertises it. Warn when this host does not own it; the usual cause is a second
# interface or NetworkManager profile with its own static address, which wins the
# boot race whenever node-ip is unpinned (K3S_PIN_NODE_IP). Warn rather than die:
# a run without root only writes the root script, which may be copied to a node
# that does own the address.
if [ "$DRY" != 1 ] && ! ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | grep -q "^${NODE_IP}/"; then
  warn "NODE_IP=$NODE_IP is not an address on this host ($(ip -4 -o addr show scope global 2>/dev/null | awk '{printf "%s@%s ", $4, $2}'))"
  warn "   k3s will advertise a different address and the zone will look dead: bash $REPO_DIR/scripts/check-node-ip.sh"
fi

LOCAL_DOMAIN="${LOCAL_DOMAIN#gitlab.}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.${LOCAL_DOMAIN}}"
REGISTRY_HOST="${REGISTRY_HOST:-registry.${LOCAL_DOMAIN}}"
# --- https for GitLab and the integrated registry (phase 40) ---------------------------------
# The certificate comes from phase 25's CA, the listener from the GitLab chart's own Gateway API
# values (it owns that Gateway, so anything added beside it with kubectl is one helm upgrade away
# from being deleted). auto means https when the edge ClusterIssuer is really there to sign the
# leaf and plain http otherwise, so a machine that never ran phase 25 still gets a working install.
GITLAB_TLS="${GITLAB_TLS:-auto}"
# 301 from http://gitlab.<zone> to https:// once TLS is on, so an old bookmark or a runner that has
# not been handed the CA is still served - by being pointed at the encrypted port.
GITLAB_HTTP_REDIRECT="${GITLAB_HTTP_REDIRECT:-true}"
# The leaf and the Secret it lands in, both in the GitLab release's namespace: a Gateway may only
# reference a Secret of its own namespace (see tls/50-service-certificate.yaml).
GITLAB_TLS_SECRET="${GITLAB_TLS_SECRET:-edge-wildcard-tls}"
GITLAB_TLS_CERTIFICATE="${GITLAB_TLS_CERTIFICATE:-edge-tls}"
# The Gateway the chart manages: `<release>-gw`, and this release is called gitlab. Phase 40 reads
# it back to learn which scheme the install actually serves.
GITLAB_GATEWAY_NAME="${GITLAB_GATEWAY_NAME:-gitlab-gw}"
# Secret holding the CA for the Runner. Its key must be named after the GitLab host, which is why
# the bootstrap builds it instead of asking for it (see gitlab/local-values.yaml). The *_NAME one
# is the configured name and stays put; GITLAB_RUNNER_CA_SECRET is what the chart gets, empty
# while GitLab serves plain http, so the two must not be collapsed into one variable.
GITLAB_RUNNER_CA_SECRET_NAME="${GITLAB_RUNNER_CA_SECRET_NAME:-${GITLAB_RUNNER_CA_SECRET:-edge-gitlab-ca}}"
GITLAB_RUNNER_CA_SECRET="$GITLAB_RUNNER_CA_SECRET_NAME"
# The scheme GitLab serves is derived from the live Gateway at the start of every phase
# (gitlab_urls_refresh), so a standalone --phase=90 agrees with whatever phase 40 did. Set
# GITLAB_URL/REGISTRY_URL yourself only to point the bootstrap at a GitLab that lives elsewhere:
# then the scheme is yours to get right and nothing here rewrites it.
GITLAB_SCHEME=http
GITLAB_URL_FIXED=""
REGISTRY_URL_FIXED=""
[ -z "${GITLAB_URL:-}" ] || GITLAB_URL_FIXED=1
[ -z "${REGISTRY_URL:-}" ] || REGISTRY_URL_FIXED=1
GITLAB_URL="${GITLAB_URL:-http://$GITLAB_HOST}"
REGISTRY_URL="${REGISTRY_URL:-http://$REGISTRY_HOST}"
REGISTRY="${REGISTRY:-$REGISTRY_HOST}"
GITLAB_ADMIN_USER="${GITLAB_ADMIN_USER:-root}"
PROJECT_NAMESPACE="${PROJECT_NAMESPACE:-mycoolcompany}"
PROJECT_NAME="${PROJECT_NAME:-int-example}"
GIT_BRANCH="${GIT_BRANCH:-main}"
CI_PUSH_TOKEN_NAME="${CI_PUSH_TOKEN_NAME:-example-ci}"
DEPLOY_TOKEN_NAME="${DEPLOY_TOKEN_NAME:-flux-sync}"
REGISTRY_DEPLOY_TOKEN_NAME="${REGISTRY_DEPLOY_TOKEN_NAME:-example-registry-read}"
IMAGE_PULL_SECRET_NAME="${IMAGE_PULL_SECRET_NAME:-example-registry-pull}"
# Space-separated namespaces that get a copy of it. Secrets do not cross namespace
# boundaries, so every namespace that pulls a registry image needs its own: the two
# defaults are this script's own (the demo app and the runner's job pods).
#
# Only list namespaces whose images come from THIS bootstrapper's project: the copy
# carries that project's read_registry token, and GitLab scopes a deploy token to its
# own project. A namespace pulling an image built by another project (a demo app in
# its own repository, say) needs a token of that project instead - the symptom of the
# mismatch is ImagePullBackOff with `authentication required`, not a missing Secret.
IMAGE_PULL_SECRET_NAMESPACES="${IMAGE_PULL_SECRET_NAMESPACES:-}"
FLUX_NAMESPACE="${FLUX_NAMESPACE:-flux-system}"
APP_NAMESPACE="${APP_NAMESPACE:-default}"
HOST_HELPER_IMAGE="${HOST_HELPER_IMAGE:-busybox:1.37}"
EXTERNALDNS_ENABLED="${EXTERNALDNS_ENABLED:-true}"
EXTERNAL_DNS_CHART="${EXTERNAL_DNS_CHART:-external-dns/external-dns}"
EXTERNAL_DNS_REPO_URL="${EXTERNAL_DNS_REPO_URL:-https://kubernetes-sigs.github.io/external-dns/}"
EXTERNAL_DNS_OWNER_ID="${EXTERNAL_DNS_OWNER_ID:-example}"
ETCD_IMAGE="${ETCD_IMAGE:-quay.io/coreos/etcd:v3.5.15}"
ETCD_STORAGE_SIZE="${ETCD_STORAGE_SIZE:-1Gi}"
FLUX_INSTALL="${FLUX_INSTALL:-true}"
PUSH_INFRA_REPO="${PUSH_INFRA_REPO:-false}"
# Flux comes from the upstream chart, not `flux install`/`flux bootstrap` - see
# flux/local-values.yaml for why. The chart is an OCI artifact: the plain helm
# repository index at fluxcd-community.github.io/flux-charts is 404, so a
# `helm repo add` of it fails with a misleading "repository not found".
FLUX_CHART="${FLUX_CHART:-oci://ghcr.io/fluxcd-community/charts/flux2}"
# Chart 2.20.0 is Flux 2.10.0. The tag is the chart's, not the controllers'.
FLUX_CHART_VERSION="${FLUX_CHART_VERSION:-2.20.0}"
FLUX_RELEASE_NAME="${FLUX_RELEASE_NAME:-flux}"
FLUX_VALUES_FILE="${FLUX_VALUES_FILE:-flux/local-values.yaml}"
# The GitOps repository: the only place the deployed image tag is decided, and
# the only thing in git that Flux writes to.
GITOPS_PROJECT_NAME="${GITOPS_PROJECT_NAME:-gitops}"
GITOPS_TOKEN_NAME="${GITOPS_TOKEN_NAME:-flux-gitops}"
GITOPS_PATH="${GITOPS_PATH:-./clusters/dev}"
# Defaults to $GITLAB_SCHEME://$GITLAB_HOST, the scheme phase 70 re-derives from
# the live Gateway, so an https GitLab is never handed an http clone URL.
GITOPS_REPO_URL="${GITOPS_REPO_URL:-}"
# Secrets in $FLUX_NAMESPACE that the sync objects reference by name: the write
# token Flux pushes tag bumps with, and the internal CA it must trust to reach
# GitLab at all. Names follow the gitops repository's manifests.
GITLAB_AUTH_SECRET="${GITLAB_AUTH_SECRET:-gitlab-auth}"
EDGE_CA_SECRET_NAME="${EDGE_CA_SECRET_NAME:-edge-ca}"
# Flux/SOPS decrypt key. This has to be the *operator's* key file, which is also what
# their own `sops` reads by default: phases 10-40 require root, so bootstrap usually
# runs under sudo where $HOME is /root. The plain `$HOME/...` default would then mint a
# second key no local `sops` can find, and anything encrypted with the first stops
# decrypting. Resolve the invoking user's home the same way the kubeconfig helper does.
# An explicit value is used verbatim, so prefer an absolute path in config.env.
AGE_KEY_PATH="${AGE_KEY_PATH:-}"
if [ -z "$AGE_KEY_PATH" ]; then
  _age_home=""
  if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
    _age_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  fi
  [ -n "$_age_home" ] || _age_home="$HOME"
  AGE_KEY_PATH="$_age_home/.config/sops/age/keys.txt"
  unset _age_home
fi

# --- Floci (phase 45): a local emulation of the AWS API (https://floci.io) -----------
# For Terraform/OpenTofu work that would otherwise need a real cloud account: point the
# AWS provider at Floci's endpoint and `plan`/`apply` against it. Opt-in, because it
# pulls an image and claims a namespace plus one LoadBalancer address.
# The upstream chart is not published as an OCI chart or chart repo - it only exists in
# the git repository - so phase 45 checks out FLOCI_CHART_REF and installs `charts/floci`
# from that checkout, the same way phase 30 uses the vendored scripts of the GitLab
# chart checkout. FLOCI_CHART_REF also sets the default image tag: the chart's own
# appVersion lags releases (chart 0.2.0 declares 2.4.0 while release 2.7.0 is current),
# so pinning both to one release keeps the templates and the image in step.
FLOCI_ENABLED="${FLOCI_ENABLED:-false}"
FLOCI_CHART_REF="${FLOCI_CHART_REF:-2.7.0}"
FLOCI_CHART_REPO_URL="${FLOCI_CHART_REPO_URL:-https://github.com/floci-io/floci.git}"
FLOCI_CHART_CACHE_DIR="${FLOCI_CHART_CACHE_DIR:-.bootstrap-cache/floci-charts}"
FLOCI_NAMESPACE="${FLOCI_NAMESPACE:-floci}"
FLOCI_RELEASE="${FLOCI_RELEASE:-floci}"
# Address clients use. It must resolve for the CLIENT, not only inside the cluster,
# because Floci puts this base URL inside its own responses (SQS QueueUrl, presigned
# S3 URLs). The private zone from phase 20 answers on this host and on the LAN.
FLOCI_HOST="${FLOCI_HOST:-floci.${LOCAL_DOMAIN}}"
# The port clients type. The container always listens on 4566 (the chart hardcodes it, only
# the Service port is configurable) and the Service maps FLOCI_PORT -> 4566.
#
# 80 gives a port-less URL (http://floci.example.internal), which is what makes the aws CLI,
# the web console and a presigned URL look ordinary - at the cost that only a LoadBalancer
# answers on the client's port 80. With NodePort the client always types a node port of its
# own (Kubernetes picks it from 30000-32767), so FLOCI_PORT=80 there is only the in-cluster
# port; phase 45 says so instead of letting you debug a URL that was never reachable.
FLOCI_PORT="${FLOCI_PORT:-4566}"
FLOCI_CONTAINER_PORT="${FLOCI_CONTAINER_PORT:-4566}"
# Port 80 is implied by http:// and would only confuse a client that has to resolve the
# host, so it is left out of the derived URL rather than written and stripped again later.
case "$FLOCI_PORT" in
  80) FLOCI_URL="${FLOCI_URL:-http://$FLOCI_HOST}" ;;
  *)  FLOCI_URL="${FLOCI_URL:-http://${FLOCI_HOST}:${FLOCI_PORT}}" ;;
esac
# LoadBalancer type by default: Cilium takes the address from the L2 pool announced in
# phase 15 and validates it is unused; ExternalDNS then points FLOCI_HOST at whatever
# address it got, so the URL above never has to change. Set an IPv4 here to pin one
# (it must be inside the pool), or FLOCI_SERVICE_TYPE=ClusterIP to stay in-cluster.
FLOCI_LB_IP="${FLOCI_LB_IP:-}"
FLOCI_SERVICE_TYPE="${FLOCI_SERVICE_TYPE:-LoadBalancer}"
FLOCI_IMAGE="${FLOCI_IMAGE:-floci/floci}"
FLOCI_IMAGE_VERSION="${FLOCI_IMAGE_VERSION:-$FLOCI_CHART_REF}"
# "compat" = image variant with Python 3, the AWS CLI and boto3. Required for the
# in-pod `aws` call that seeds the DynamoDB table the Terraform state backend wants,
# and by any init hook that shells out to `aws`. Empty selects the smaller image.
FLOCI_IMAGE_VARIANT="${FLOCI_IMAGE_VARIANT:-compat}"
# /app/data on a PersistentVolumeClaim, so a re-applied stack survives a pod restart.
FLOCI_PERSISTENCE="${FLOCI_PERSISTENCE:-true}"
FLOCI_STORAGE_SIZE="${FLOCI_STORAGE_SIZE:-2Gi}"
# hybrid = RAM speed with periodic flushes to disk (survives a restart, good default);
# memory = fastest but gone on restart; wal = most durable, slowest.
FLOCI_STORAGE_MODE="${FLOCI_STORAGE_MODE:-hybrid}"
# Lambda execution environments run as pods (no Docker daemon in this cluster); the
# chart's schema accepts only "kubernetes" and "docker".
FLOCI_LAMBDA_EXECUTOR="${FLOCI_LAMBDA_EXECUTOR:-kubernetes}"
# Namespace for those pods; empty = FLOCI_NAMESPACE. Never point two Floci releases at
# one namespace: each sweeps the other's execution-environment pods away.
FLOCI_LAMBDA_NAMESPACE="${FLOCI_LAMBDA_NAMESPACE:-}"
# A 12-digit account id is also the key Floci isolates resources by. Change it later and
# existing buckets/tables look like they vanished, so set it once and keep it.
FLOCI_DEFAULT_ACCOUNT_ID="${FLOCI_DEFAULT_ACCOUNT_ID:-000000000000}"
FLOCI_DEFAULT_REGION="${FLOCI_DEFAULT_REGION:-us-east-1}"
# `terraform init` with the S3+DynamoDB state backend fails until the state bucket and the
# lock table exist, so phase 45 creates both once the pod is Ready (needs the compat
# image). The names are the ones upstream documents in docs/getting-started/terraform.md.
FLOCI_SEED_TF_BACKEND="${FLOCI_SEED_TF_BACKEND:-true}"
FLOCI_TF_STATE_BUCKET="${FLOCI_TF_STATE_BUCKET:-tfstate}"
FLOCI_TF_LOCK_TABLE="${FLOCI_TF_LOCK_TABLE:-tflock}"
# Phase 45 renders the example root's two address-bearing files (floci/*.tmpl), because a
# backend block cannot reference variables and an explicit `endpoints` block outranks
# AWS_ENDPOINT_URL, so an export alone is not enough. Repo-relative or absolute.
FLOCI_BACKEND_TF_FILE="${FLOCI_BACKEND_TF_FILE:-examples/terraform-aws/backend_s3.tf}"
FLOCI_TFVARS_FILE="${FLOCI_TFVARS_FILE:-examples/terraform-aws/terraform.tfvars}"
# --- Floci web console (also phase 45) --------------------------------------------------
# Upstream starts the console as a Docker sidecar on the first /_floci/ui request, which a pod
# cannot do (no Docker daemon in the cluster - that is the chart's own selling point), so the
# request ends in DockerUnavailableException. The console itself is an ordinary HTTP app: the
# Console Contract (docs/ui/console-contract.md) asks for a listening $PORT, GET /api/health
# and AWS_ENDPOINT_URL. Phase 45 therefore runs the same image as a second pod, which needs
# neither Docker nor the host's socket.
FLOCI_CONSOLE_ENABLED="${FLOCI_CONSOLE_ENABLED:-false}"
FLOCI_CONSOLE_NAME="${FLOCI_CONSOLE_NAME:-floci-ui}"
# Versioned tag, not :latest: the console is pinned to a Console Contract version and an
# unpreviewed :latest bump is how a dev box's UI stops rendering.
FLOCI_CONSOLE_IMAGE="${FLOCI_CONSOLE_IMAGE:-floci/floci-ui:0.11.0}"
# Port the console listens on (the image's own PORT default).
FLOCI_CONSOLE_PORT="${FLOCI_CONSOLE_PORT:-4500}"
# Exactly one label under LOCAL_DOMAIN: the wildcard certificate from phase 25 covers
# floci-ui.<zone>, while a second sub-label (console.floci.<zone>) would need its own SAN.
FLOCI_CONSOLE_HOST="${FLOCI_CONSOLE_HOST:-floci-ui.${LOCAL_DOMAIN}}"
# Only for the no-TLS fallback (EDGE_TLS_ENABLED=false), where the console is its own
# LoadBalancer instead of a route behind the TLS Gateway. Empty = Cilium picks the address.
FLOCI_CONSOLE_LB_IP="${FLOCI_CONSOLE_LB_IP:-}"
# Derived by ensure_floci_console(): https only when the console really is behind the TLS
# Gateway. Settable so phase 90 and the printed hint agree when you front it yourself.
FLOCI_CONSOLE_SCHEME="${FLOCI_CONSOLE_SCHEME:-http}"
# Remembered before the default is filled in, so a rerun can re-derive https from the cluster (see
# floci_console_url_refresh) without overwriting an URL you set on purpose.
FLOCI_CONSOLE_URL_FIXED=""
[ -z "${FLOCI_CONSOLE_URL:-}" ] || FLOCI_CONSOLE_URL_FIXED=1
FLOCI_CONSOLE_URL="${FLOCI_CONSOLE_URL:-$FLOCI_CONSOLE_SCHEME://$FLOCI_CONSOLE_HOST}"

# Cluster access: the cluster/user/context names scripts/install-kubeconfig.sh
# merges this k3s into under the operator's kubeconfig. Deliberately not k3s's own
# `default`, so a merge cannot collide with an unrelated cluster of the same name.
KUBE_CONTEXT="${KUBE_CONTEXT:-k3s-local}"
# Admin kubeconfig to merge from: what `k3s server` writes.
KUBECONFIG_SRC="${KUBECONFIG_SRC:-/etc/rancher/k3s/k3s.yaml}"

# CNI + Gateway API provider (phases 15/40). cilium = Cilium replaces flannel
# as CNI (k3s installed with --flannel-backend=none) and its embedded Envoy
# serves Gateway API. envoy = k3s flannel + the GitLab chart's bundled Envoy
# Gateway. GATEWAY_PROVIDER may only deviate from K3S_CNI towards envoy.
K3S_CNI="${K3S_CNI:-cilium}"
GATEWAY_PROVIDER="${GATEWAY_PROVIDER:-$([ "$K3S_CNI" = cilium ] && printf cilium || printf envoy)}"
case "$GATEWAY_PROVIDER" in
  cilium)
    [ "$K3S_CNI" = cilium ] \
      || die "GATEWAY_PROVIDER=cilium requires K3S_CNI=cilium; Cilium's Gateway API runs inside the Cilium agent"
    GATEWAY_INSTALL_ENVOY=false
    GATEWAY_CONFIGURE_ENVOY=false
    GATEWAY_CLASS_NAME="${CILIUM_GATEWAY_CLASS:-cilium}"
    GATEWAY_CLASS_ENABLED=false
    ;;
  envoy)
    GATEWAY_INSTALL_ENVOY=true
    GATEWAY_CONFIGURE_ENVOY=true
    GATEWAY_CLASS_NAME=gitlab-gw
    GATEWAY_CLASS_ENABLED=
    ;;
  *) die "GATEWAY_PROVIDER must be cilium or envoy (got $GATEWAY_PROVIDER)" ;;
esac
export GATEWAY_PROVIDER GATEWAY_INSTALL_ENVOY GATEWAY_CONFIGURE_ENVOY GATEWAY_CLASS_NAME GATEWAY_CLASS_ENABLED

# Cilium L2 announcements + LoadBalancer IPAM (phase 15, cilium mode only).
# k3s ServiceLB gives every LoadBalancer Service an svclb pod bound to the
# node's hostPorts, so on a single node only the first Service can own port 80.
# Cilium instead allocates an address from a pool per Gateway and answers ARP
# for it (the built-in MetalLB equivalent): every Gateway gets its own IP, so
# all of them own port 80 and the node's hostPorts stay free. GATEWAY_LB_IP is
# the address the shared edge Gateway takes (GitLab, registry and everything
# else routed through it) and the one the host pins gitlab/registry to.
# LB_POOL_* default to a 10-wide range starting at GATEWAY_LB_IP
# (scripts/ensure-cilium.sh), so one line is normally enough.
CILIUM_L2_ENABLED="${CILIUM_L2_ENABLED:-true}"
LB_POOL_NAME="${LB_POOL_NAME:-local-l2}"
LB_POOL_START="${LB_POOL_START:-}"
LB_POOL_STOP="${LB_POOL_STOP:-}"
LB_ANNOUNCE_INTERFACE="${LB_ANNOUNCE_INTERFACE:-}"
GATEWAY_LB_IP="${GATEWAY_LB_IP:-}"
if [ "$CILIUM_L2_ENABLED" = "true" ] && [ "$K3S_CNI" = cilium ]; then
  [ -n "$GATEWAY_LB_IP" ] \
    || die "CILIUM_L2_ENABLED=true needs GATEWAY_LB_IP: a free LAN IPv4 for the edge Gateway (the pool is derived around it)"
  [ "$GATEWAY_LB_IP" != "$NODE_IP" ] \
    || die "GATEWAY_LB_IP must differ from NODE_IP ($NODE_IP): the node already owns that address, Cilium announces a separate one"
  GITLAB_LB_IP="$GATEWAY_LB_IP"
else
  # ServiceLB mode: all LoadBalancer Services share the node IP and its single
  # hostPort 80, which is why only one edge entrypoint is possible there.
  GITLAB_LB_IP="$NODE_IP"
fi
export CILIUM_L2_ENABLED LB_POOL_NAME LB_POOL_START LB_POOL_STOP LB_ANNOUNCE_INTERFACE GATEWAY_LB_IP

# --- Edge TLS (phase 25): an internal CA, so a browser stops warning --------------------
# Everything here is plain HTTP: GitLab's Gateway only has a port-80 listener, so
# https://gitlab.<zone> does not exist and the login page is served unencrypted. For curl and
# Terraform that is fine; in a browser it is a wall of warnings, and a browser is where the
# Floci console and GitLab actually get used.
#
# A publicly trusted certificate is not on the table: these hosts are names inside
# LOCAL_DOMAIN (`.internal`-style, unresolvable from the public internet), so no public CA can
# DNS-01 or HTTP-01 them. The only certificate a browser accepts without a warning is one that
# chains to a CA the browser already trusts, i.e. a private CA you created and imported. Phase
# 25 makes that CA with cert-manager (a self-signed root in a Secret, with cert-manager
# rotating the short-lived leaves under it) instead of openssl files that quietly expire.
EDGE_TLS_ENABLED="${EDGE_TLS_ENABLED:-false}"
CERT_MANAGER_NAMESPACE="${CERT_MANAGER_NAMESPACE:-cert-manager}"
# The id `helm repo add` registers under, and therefore the prefix of the chart reference
# below. The two are one setting on purpose: a repo added as `cert-manager` and a chart named
# `jetstack/cert-manager` is a phase that only works on a machine that happens to have added
# the jetstack repo by hand for something else.
CERT_MANAGER_REPO_NAME="${CERT_MANAGER_REPO_NAME:-jetstack}"
CERT_MANAGER_REPO_URL="${CERT_MANAGER_REPO_URL:-https://charts.jetstack.io}"
CERT_MANAGER_CHART="${CERT_MANAGER_CHART:-$CERT_MANAGER_REPO_NAME/cert-manager}"
# Pinned like the other charts in this repo. Any 1.x works (the `ca` issuer this uses has been
# stable since 1.0); bump it with `helm search repo cert-manager`.
CERT_MANAGER_CHART_VERSION="${CERT_MANAGER_CHART_VERSION:-v1.21.3}"
# The name every Certificate references as issuerRef.
EDGE_TLS_ISSUER="${EDGE_TLS_ISSUER:-internal}"
EDGE_TLS_CA_SECRET="${EDGE_TLS_CA_SECRET:-internal-ca}"
# Shows up as the certificate's subject, i.e. in the browser's viewer and in
# `update-ca-certificates` output, so make it recognisable as yours.
EDGE_TLS_CA_COMMON_NAME="${EDGE_TLS_CA_COMMON_NAME:-Bootstrapper Local CA}"
# A CA for 10 years, leaves for 90 days renewed at 30: re-importing the CA into every machine
# is the expensive action, so the root outlives the cluster it was created in, while the
# private keys that actually face clients stay short-lived.
EDGE_TLS_CA_DURATION="${EDGE_TLS_CA_DURATION:-87600h}"
EDGE_TLS_CERT_DURATION="${EDGE_TLS_CERT_DURATION:-2160h}"
EDGE_TLS_CERT_RENEW_BEFORE="${EDGE_TLS_CERT_RENEW_BEFORE:-720h}"
# The CA certificate (public half) also lands here, repo-relative or absolute, to be copied to
# the other machines that browse these URLs. The private key never leaves the Secret.
EDGE_TLS_CA_FILE="${EDGE_TLS_CA_FILE:-.bootstrap-cache/edge-ca.pem}"
# Import the CA into this host's trust store. The phase runs as root, so it can; doing it
# automatically is the difference between "https works" and "https works after six man pages".
EDGE_TLS_TRUST_HOST="${EDGE_TLS_TRUST_HOST:-true}"
# Gateway API class for the TLS entrypoint. Defaults to the one GitLab's Gateway already uses,
# so Cilium announces this Gateway's address from the same L2 pool.
EDGE_TLS_GATEWAY_CLASS="${EDGE_TLS_GATEWAY_CLASS:-$GATEWAY_CLASS_NAME}"
export EDGE_TLS_ENABLED CERT_MANAGER_NAMESPACE CERT_MANAGER_REPO_URL CERT_MANAGER_CHART \
  CERT_MANAGER_CHART_VERSION EDGE_TLS_ISSUER EDGE_TLS_CA_SECRET EDGE_TLS_CA_COMMON_NAME \
  EDGE_TLS_CA_DURATION EDGE_TLS_CERT_DURATION EDGE_TLS_CERT_RENEW_BEFORE EDGE_TLS_GATEWAY_CLASS

OUTPUT_DIR="$REPO_DIR/.bootstrap-output"
VALUES_DIR="$REPO_DIR/.bootstrap-values"
CHART_CACHE_DIR="$REPO_DIR/$GITLAB_CHART_CACHE_DIR"
LOCAL_VALUES_FILE="$VALUES_DIR/gitlab-local-values.yaml"
EXTERNALDNS_VALUES_FILE="$VALUES_DIR/externaldns-values.yaml"
# Rendered flux/gotk-sync.yaml: the sync objects phase 70 applies, kept here so
# `git status` in the bootstrapper stays clean and the operator can read exactly
# what was applied.
GITOPS_SYNC_FILE="$VALUES_DIR/gotk-sync.yaml"
DEP_VALUES_FILE="${GITLAB_DEP_VALUES_FILE:-$GITLAB_CHART_CACHE_DIR/.values/dev-external.values.yaml}"
case "$DEP_VALUES_FILE" in
  /*) ;;
  *) DEP_VALUES_FILE="$REPO_DIR/$DEP_VALUES_FILE" ;;
esac
# Same repo-relative-or-absolute rule for the Floci checkout (phase 45).
case "$FLOCI_CHART_CACHE_DIR" in
  /*) FLOCI_CHART_CACHE="$FLOCI_CHART_CACHE_DIR" ;;
  *)  FLOCI_CHART_CACHE="$REPO_DIR/$FLOCI_CHART_CACHE_DIR" ;;
esac
ROOT_COMMANDS_FILE="$OUTPUT_DIR/root-commands.sh"

SUDO=""
if [ "$NO_SUDO" != 1 ] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
  SUDO="sudo"
fi

# When run under sudo (e.g. `sudo ./bootstrap.sh --uninstall`), root has no
# ~/.kube/config; k3s keeps its admin kubeconfig here.
if [ "$(id -u)" = 0 ] && [ -z "${KUBECONFIG:-}" ] && [ ! -f "$HOME/.kube/config" ] \
  && [ -f /etc/rancher/k3s/k3s.yaml ]; then
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

# Context this run's clients should use, resolved by pin_kube_context(): the
# merged name when the target file has it, otherwise that file's own context
# (k3s.yaml calls it `default`). Empty until it is known.
KUBE_RUN_CONTEXT=""

# The kubeconfig this run reads and merges into: KUBECONFIG's first path, else
# ~/.kube/config. Captured here, before any pinning, so a fallback below can never
# hide the file that actually needs refreshing.
KUBE_TARGET="${KUBECONFIG:-$HOME/.kube/config}"
KUBE_TARGET="${KUBE_TARGET%%:*}"

# Point kubectl and helm at one context for the whole run. A merged ~/.kube/config
# keeps current-context on whatever cluster the operator last selected, and an
# unpinned run would then install GitLab into that one. Also names the kubeconfig
# file: while KUBECONFIG is unset the k3s kubectl wrapper ignores ~/.kube/config
# and uses k3s.yaml, so `kubectl` and helm would otherwise use different files.
# Silently does nothing while no file has a usable context (fresh machine).
pin_kube_context() {
  local dst="$KUBE_TARGET"
  command -v kubectl >/dev/null 2>&1 || return 0
  # A run that starts before the merge (bootstrap.sh --from 40) may have no file of
  # its own yet: fall back to the admin file when it is readable.
  if [ ! -f "$dst" ] && [ -r "$KUBECONFIG_SRC" ]; then
    dst="$KUBECONFIG_SRC"
  fi
  export KUBECONFIG="$dst"
  if kubectl --kubeconfig="$dst" config get-contexts -o name 2>/dev/null | grep -qxF "$KUBE_CONTEXT"; then
    KUBE_RUN_CONTEXT="$KUBE_CONTEXT"
  else
    KUBE_RUN_CONTEXT="$(KUBECONFIG="$dst" kubectl config current-context 2>/dev/null || true)"
    [ -n "$KUBE_RUN_CONTEXT" ] || return 0
  fi
  export KUBECTL_CONTEXT="$KUBE_RUN_CONTEXT" HELM_KUBECONTEXT="$KUBE_RUN_CONTEXT"
}

# Merge k3s's admin kubeconfig into the kubeconfigs this run owns. helm, flux and
# the other clients read those files, never the k3s kubectl wrapper's k3s.yaml
# fallback, so a missing or stale entry there is what surfaces as
# `x509: certificate signed by unknown authority` in a later phase. Merging, rather
# than copying k3s.yaml over them, keeps the operator's other clusters intact.
merge_kubeconfig() {
  local helper="$REPO_DIR/scripts/install-kubeconfig.sh"
  local src="$KUBECONFIG_SRC"
  local rc=0 home
  [ -f "$src" ] || return 0
  [ -x "$helper" ] || die "missing $helper"

  # Bootstrap running as root reaches the API through k3s.yaml, but the invoking
  # user's file still has to be refreshed: run it as them so the result keeps
  # their ownership.
  if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
    home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    if [ -n "$home" ] && [ -d "$home" ]; then
      run_cmd "sudo -u '$SUDO_USER' env HOME='$home' DRY='$DRY' KUBE_CONTEXT='$KUBE_CONTEXT' KUBECONFIG_SRC='$src' KUBECONFIG='$home/.kube/config' bash '$helper' --quiet" \
        || warn "could not merge $src into $home/.kube/config"
    fi
  fi

  # Nothing to merge when this run reads the admin file itself.
  [ "$KUBE_TARGET" = "$src" ] && return 0
  DRY="$DRY" KUBE_CONTEXT="$KUBE_CONTEXT" KUBECONFIG_SRC="$src" KUBECONFIG="$KUBE_TARGET" \
    "$helper" || rc=$?
  [ "$rc" = 0 ] || die "could not merge $src into $KUBE_TARGET (exit $rc)"
}

DNS_VARS="DNS_NAMESPACE DNS_NODE_PORT NODE_IP GITLAB_LB_IP LOCAL_DOMAIN GITLAB_HOST REGISTRY_HOST ETCD_IMAGE ETCD_STORAGE_SIZE EXTERNAL_DNS_OWNER_ID"

render_vars() {
  local vars="$1"
  envsubst "$(printf '$%s ' $vars)"
}

VALUES_VARS="LOCAL_DOMAIN GITLAB_HOST REGISTRY_HOST NODE_IP GITLAB_LB_IP GITLAB_URL GITLAB_SSH_PORT GITLAB_RUNNER_INSTALL GITLAB_RUNNER_CONCURRENT GITLAB_RUNNER_PRIVILEGED IMAGE_PULL_SECRET_NAME GATEWAY_INSTALL_ENVOY GATEWAY_CONFIGURE_ENVOY GATEWAY_CLASS_NAME GATEWAY_CLASS_ENABLED GITLAB_HOSTS_HTTPS GITLAB_GATEWAY_PROTOCOL GITLAB_TLS_SECRET_NAME GITLAB_HTTP_REDIRECT GITLAB_RUNNER_CA_SECRET"

# floci/values.yaml is a chart-values file, so these are the only names it may use.
# FLOCI_SERVICE_ANNOTATIONS is not a config key: ensure_floci() builds the YAML block
# (ExternalDNS hostname + optional pinned pool address) and exports it here.
FLOCI_VARS="FLOCI_IMAGE FLOCI_IMAGE_VERSION FLOCI_IMAGE_VARIANT FLOCI_URL FLOCI_DEFAULT_REGION FLOCI_DEFAULT_ACCOUNT_ID FLOCI_STORAGE_MODE FLOCI_LAMBDA_EXECUTOR FLOCI_LAMBDA_NAMESPACE FLOCI_PERSISTENCE FLOCI_STORAGE_SIZE FLOCI_SERVICE_TYPE FLOCI_PORT FLOCI_CONTAINER_PORT FLOCI_NAMESPACE FLOCI_SERVICE_ANNOTATIONS"

# envsubst only reads the exported environment. The `${VAR:-default}` values set
# above (ETCD_IMAGE, ETCD_STORAGE_SIZE, EXTERNAL_DNS_OWNER_ID, NODE_IP fallback…)
# are plain shell vars when absent from config.env, so export every name
# render_vars/render_template substitutes. Without this, e.g. the etcd image and
# storage request render empty and the StatefulSet is rejected by the API.
# shellcheck disable=SC2086
export $DNS_VARS $VALUES_VARS $FLOCI_VARS

# tls/*.yaml (phase 25): the CA bootstrap. The manifests are static apart from the namespace, the
# CA's subject, its validity and the zone the wildcard is cut for.
EDGE_TLS_VARS="CERT_MANAGER_NAMESPACE EDGE_TLS_CA_SECRET EDGE_TLS_CA_COMMON_NAME EDGE_TLS_ISSUER EDGE_TLS_CA_DURATION EDGE_TLS_CERT_DURATION EDGE_TLS_CERT_RENEW_BEFORE LOCAL_DOMAIN EDGE_SVC_CERT_NAME EDGE_SVC_CERT_SECRET EDGE_SVC_CERT_COMMON_NAME EDGE_SVC_CERT_DNS_NAMES"

# floci/console.yaml + floci/console-tls.yaml (phase 45). The two SERVICE_* names are not config
# keys: ensure_floci_console() derives them from EDGE_TLS_ENABLED (a TLS-routed console is a
# ClusterIP with no DNS annotation of its own, the Gateway's HTTPRoute is what ExternalDNS
# reads) and exports them here, exactly like FLOCI_SERVICE_ANNOTATIONS.
FLOCI_CONSOLE_VARS="FLOCI_NAMESPACE FLOCI_CONSOLE_NAME FLOCI_CONSOLE_IMAGE FLOCI_CONSOLE_PORT FLOCI_CONSOLE_HOST FLOCI_CONSOLE_SERVICE_TYPE FLOCI_CONSOLE_SERVICE_ANNOTATIONS FLOCI_PORT FLOCI_DEFAULT_REGION EDGE_TLS_ISSUER EDGE_TLS_GATEWAY_CLASS EDGE_TLS_CERT_DURATION EDGE_TLS_CERT_RENEW_BEFORE"
# shellcheck disable=SC2086
export $EDGE_TLS_VARS $FLOCI_CONSOLE_VARS

render_template() {
  local src="$1" dst="$2" vars="$3"
  local tmp
  tmp="$(mktemp)"
  envsubst "$(printf '$%s ' $vars)" < "$src" > "$tmp"
  if [ "$DRY" = 1 ]; then
    rm -f "$tmp"
    printf '   [dry] render %s -> %s\n' "$src" "$dst"
    return 0
  fi
  mkdir -p "$(dirname "$dst")"
  mv "$tmp" "$dst"
}

wait_deployment() {
  local namespace="$1" name="$2" timeout="${3:-5m}"
  if [ "$DRY" = 1 ]; then
    printf '   [dry] wait for deployment %s/%s\n' "$namespace" "$name"
    return 0
  fi
  local _
  for _ in $(seq 1 60); do
    if kubectl -n "$namespace" get deployment "$name" >/dev/null 2>&1 \
      && kubectl -n "$namespace" wait --for=condition=Available "deployment/$name" --timeout=10s >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  die "timed out waiting for deployment $namespace/$name"
}

wait_statefulset() {
  local namespace="$1" name="$2" timeout="${3:-5m}"
  if [ "$DRY" = 1 ]; then
    printf '   [dry] wait for statefulset %s/%s\n' "$namespace" "$name"
    return 0
  fi
  local _
  for _ in $(seq 1 60); do
    if kubectl -n "$namespace" get statefulset "$name" >/dev/null 2>&1 \
      && kubectl -n "$namespace" rollout status "statefulset/$name" --timeout=10s >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  die "timed out waiting for statefulset $namespace/$name"
}

wait_gitlab() {
  if [ "$DRY" = 1 ]; then
    printf '   [dry] wait for GitLab readiness\n'
    return 0
  fi
  local _
  for _ in $(seq 1 360); do
    if edge_curl "${GITLAB_URL}/-/readiness" -fsS >/dev/null 2>&1; then
      log "  GitLab ready"
      return 0
    fi
    sleep 5
  done
  die "GitLab not ready in time: check kubectl -n ${GITLAB_NAMESPACE} pods"
}

toolbox_name() {
  local name
  name="$(kubectl -n "$GITLAB_NAMESPACE" get deployment -l app=gitlab,component=toolbox -o name 2>/dev/null | sed 's#deployment.apps/##' | head -n1)"
  [ -n "$name" ] || name="$(kubectl -n "$GITLAB_NAMESPACE" get deployment -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep toolbox | head -n1)"
  [ -n "$name" ] || die "GitLab toolbox deployment not found in namespace $GITLAB_NAMESPACE"
  printf '%s\n' "$name"
}

rails_runner() {
  local toolbox
  toolbox="$(toolbox_name)"
  # -c names the container: the toolbox pod also runs a `certificates` init
  # container, and kubectl's "Defaulted container ..." note would otherwise land
  # in the middle of every phase log that reads from Rails.
  kubectl -n "$GITLAB_NAMESPACE" exec "deployment/$toolbox" -c toolbox -- \
    env GU="$GITLAB_ADMIN_USER" gitlab-rails runner "$1"
}

ADMIN_PAT=""
cleanup_pat() {
  [ -n "$ADMIN_PAT" ] || return 0
  rails_runner 'ActiveRecord::Base.connection.exec_update("UPDATE personal_access_tokens SET revoked = true WHERE name = '"'"'bootstrap'"'"'")' >/dev/null 2>&1 || true
}

mkpat() {
  if [ "$DRY" = 1 ]; then
    ADMIN_PAT="dry-run-token"
    printf '   [dry] mint admin PAT\n'
    return 0
  fi
  ADMIN_PAT="$(rails_runner 'u = User.find_by_username(ENV["GU"]); t = u.personal_access_tokens.new(name: "bootstrap", scopes: [:api], expires_at: 1.day.from_now); t.set_token(SecureRandom.hex(24)); t.save!; print t.token' | tail -n1 | tr -d '\r')"
  [ -n "$ADMIN_PAT" ] || die "could not mint admin PAT"
  trap cleanup_pat EXIT
}

api() {
  local method="$1" path="$2"; shift 2
  # A request body does not survive a redirect: curl drops it when it follows the
  # 301 GitLab sends from http, and the API then answers "name is missing, scopes
  # is missing" about a request that did carry both. So a write against a
  # plain-http GITLAB_URL is refused where it can be explained, instead of looking
  # like a malformed payload three calls later.
  if [ "$method" != GET ] && [ "${GITLAB_URL#http://}" != "$GITLAB_URL" ] && gitlab_tls_serving; then
    die "GITLAB_URL=$GITLAB_URL is plain http while $GITLAB_HOST serves https, and a $method body would be dropped by the redirect. Remove the GITLAB_URL/REGISTRY_URL pins from config.env and let the phases derive the scheme."
  fi
  edge_curl "${GITLAB_URL}/api/v4${path}" -sSL -X "$method" -H "PRIVATE-TOKEN: $ADMIN_PAT" "$@"
}

root_required() {
  local msg="$1"
  if [ -n "$SUDO" ]; then
    return 0
  fi
  warn "$msg requires root; commands written to $ROOT_COMMANDS_FILE"
  return 1
}

ensure_k3s() {
  local script="$REPO_DIR/scripts/ensure-k3s.sh"
  [ -x "$script" ] || die "missing $script"
  local rc=0
  DRY="$DRY" K3S_NO_SUDO="$NO_SUDO" SUDO="$SUDO" SUDO_PRESET=1 \
  K3S_INSTALL="$K3S_INSTALL" K3S_VERSION="$K3S_VERSION" K3S_INSTALL_URL="$K3S_INSTALL_URL" \
  K3S_SERVER_EXEC="$K3S_SERVER_EXEC" K3S_GATEWAY_API_VERSION="$K3S_GATEWAY_API_VERSION" \
  K3S_WAIT_TIMEOUT="$K3S_WAIT_TIMEOUT" \
    "$script" || rc=$?
  case "$rc" in
    0) return 0 ;;
    3) K3S_ROOT_REQUIRED=1; return 0 ;;
    *) die "k3s detection/install failed (exit $rc)" ;;
  esac
}

# The address the cluster registered for this node, against the one config.env
# pins. They disagree when k3s started while a different interface held the host's
# address: the zone's NodePort, Cilium's node addressing and the API's serving cert
# all moved with it, while the host still routes the zone to NODE_IP:DNS_NODE_PORT.
# Phase 10 restarts k3s with node-ip pinned, which moves it back, so this warns
# here and phase 90 is the one that refuses to call the run good.
check_node_identity() {
  [ "$DRY" = 1 ] && return 0
  local registered
  registered="$(kubectl get nodes \
    -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null \
    | head -n1)"
  if [ -z "$registered" ] || [ "$registered" = "$NODE_IP" ]; then
    return 0
  fi
  warn "the node registers as $registered, not NODE_IP=$NODE_IP: phase 10 restarts k3s with node-ip pinned, which re-registers it on $NODE_IP"
  warn "   if this host no longer owns $NODE_IP, update NODE_IP in $CONFIG_FILE and rerun; to repair by hand: sudo bash $REPO_DIR/scripts/fix-node-ip.sh"
}

p10_k3s_prep() {
  log "10 k3s-prep: k3s detect/install, cluster access, registry, Traefik conflict, root host config"
  for c in git curl jq envsubst python3; do need "$c"; done

  # Detect k3s and install it when missing. Needs root; if root is unavailable
  # the install is deferred to the generated root script (K3S_ROOT_REQUIRED).
  K3S_ROOT_REQUIRED=0
  ensure_k3s

  # Refresh and pin the run's cluster access now, not only in the root block below:
  # that block is skipped once the host config is already applied, while helm, flux
  # and the operator's own tools always read ~/.kube/config.
  merge_kubeconfig
  pin_kube_context

  # In dry-run, or when k3s still needs root, we cannot reach the cluster yet.
  # Emit the root script (it re-runs ensure-k3s.sh as root) and stop here.
  if [ "$DRY" = 1 ]; then
    mkdir -p "$OUTPUT_DIR" "$VALUES_DIR"
    write_root_commands
    printf '   [dry] detect/install k3s, verify cluster access, warn on Traefik, write root host commands\n'
    return 0
  fi
  if [ "$K3S_ROOT_REQUIRED" = 1 ]; then
    mkdir -p "$OUTPUT_DIR" "$VALUES_DIR"
    write_root_commands
    chmod 0755 "$ROOT_COMMANDS_FILE" || true
    warn "k3s needs a root step (install/start or kubeconfig refresh); this run cannot elevate: sudo $ROOT_COMMANDS_FILE"
    # The root script pins node-ip; say now if this host cannot honour it, instead
    # of letting the operator discover it as a k3s that will not start.
    check_node_identity
    return 0
  fi

  for c in kubectl helm; do need "$c"; done
  pin_kube_context
  # Probe through the pinned context: a bare `kubectl` is the k3s wrapper, which
  # falls back to k3s.yaml and would report success on a stale ~/.kube/config.
  kubectl auth can-i get nodes >/dev/null 2>&1 \
    || die "kubectl cannot reach k3s${KUBE_RUN_CONTEXT:+ as context $KUBE_RUN_CONTEXT}; run scripts/install-kubeconfig.sh or check /etc/rancher/k3s/k3s.yaml"
  helm version >/dev/null || die "helm failed"

  # Before writing anything to the host: the address the cluster knows the node by
  # has to be the one the host config is about to pin into resolved and /etc/hosts.
  check_node_identity

  if ! kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
    die "Gateway API CRD missing; set K3S_GATEWAY_API_VERSION (or apply the Gateway API CRDs) so k3s serves gateways.gateway.networking.k8s.io"
  fi

  if kubectl -n kube-system get svc traefik >/dev/null 2>&1 || helm -n kube-system status traefik >/dev/null 2>&1; then
    warn "k3s Traefik is present and owns ingress ports; GitLab Envoy Gateway may conflict on 80/443"
    root_required "permanently disable k3s Traefik" || true
  fi

  if kubectl -n kube-system get helmchart traefik >/dev/null 2>&1; then
    warn "k3s HelmChart traefik exists; current HelmChart CRD may not support spec.disabled"
  fi

  if ! kubectl get crd helmcharts.helm.cattle.io >/dev/null 2>&1; then
    warn "helmcharts.helm.cattle.io CRD not visible; continuing"
  fi

  mkdir -p "$OUTPUT_DIR" "$VALUES_DIR"
  write_root_commands
  chmod 0755 "$ROOT_COMMANDS_FILE" || true

  if [ -n "$SUDO" ]; then
    apply_host_config || root_required "apply host resolver and k3s registry config" || true
  else
    warn "root operations skipped or unavailable; review $ROOT_COMMANDS_FILE"
  fi
}

write_root_commands() {
  # A previous sudo run may have left these dirs root-owned; say so clearly
  # instead of dying mid-heredoc with a bare "Permission denied".
  mkdir -p "$OUTPUT_DIR" "$VALUES_DIR" 2>/dev/null || true
  [ -w "$OUTPUT_DIR" ] && [ ! -e "$ROOT_COMMANDS_FILE" -o -w "$ROOT_COMMANDS_FILE" ] \
    || die "cannot write $ROOT_COMMANDS_FILE (root-owned leftovers?); fix with: sudo chown -R '$(id -un)' '$OUTPUT_DIR' '$VALUES_DIR'"
  # A line continuation inside this heredoc has to be written as \\: an unquoted
  # heredoc consumes a single backslash before a newline, which would otherwise
  # collapse the command onto one line in the generated script.
  #
  # The extra /etc/hosts records are computed while generating, not while the generated script
  # runs: the script has to work on a machine whose cluster is not up. An empty string then means
  # "no extra records", and update-root-dns-resolver.sh keeps whatever the hosts file already has
  # only for names it is not told about - which is why phase 45 regenerates them itself.
  local ZONE_HOST_RECORDS
  ZONE_HOST_RECORDS="$(zone_host_records)"
  # What the registry mirror should say. The root script may be run before phase 40 exists, when
  # nothing serves TLS yet, and GITLAB_TLS=auto cannot be answered from the config alone - so this
  # is the configured intent, and phase 40 corrects it from the live Gateway.
  local REGISTRY_ENDPOINT_SCHEME=http
  case "$GITLAB_TLS" in
    true) REGISTRY_ENDPOINT_SCHEME=https ;;
    auto) [ "$EDGE_TLS_ENABLED" = true ] && REGISTRY_ENDPOINT_SCHEME=https ;;
  esac

  write_if_not_dry "$ROOT_COMMANDS_FILE" <<EOF
#!/usr/bin/env bash
set -euo pipefail

ZONE="${LOCAL_DOMAIN}"
DNS_IP="${NODE_IP}"
DNS_PORT="${DNS_NODE_PORT}"
REGISTRY_HOST="${REGISTRY_HOST}"
# Address the zone's edge entrypoint answers on: the Cilium L2 pool IP in
# cilium mode, the node IP when k3s ServiceLB still owns LoadBalancer Services.
GITLAB_IP="${GITLAB_LB_IP}"

# Detect k3s and install it when missing (idempotent). This must run first: the
# host config below restarts the k3s service, so k3s has to exist already.
if [ ! -x "${REPO_DIR}/scripts/ensure-k3s.sh" ]; then
  echo "missing ${REPO_DIR}/scripts/ensure-k3s.sh" >&2
  exit 1
fi
K3S_NO_SUDO=1 DRY=0 \\
  K3S_INSTALL='${K3S_INSTALL}' K3S_VERSION='${K3S_VERSION}' K3S_INSTALL_URL='${K3S_INSTALL_URL}' \\
  K3S_SERVER_EXEC='${K3S_SERVER_EXEC}' K3S_GATEWAY_API_VERSION='${K3S_GATEWAY_API_VERSION}' \\
  K3S_WAIT_TIMEOUT='${K3S_WAIT_TIMEOUT}' \\
  "${REPO_DIR}/scripts/ensure-k3s.sh"

# The node routes the zone through its own NodePort, exactly like a workstation
# does. The two infrastructure hosts stay in /etc/hosts as well: containerd must
# resolve the registry host to pull images, before the in-cluster DNS exists.
# They are pinned to the edge address (Cilium L2 pool IP or node IP), never to
# a resolver address.
ZONE="\$ZONE" DNS_IP="\${DNS_IP}" DNS_PORT="\${DNS_PORT}" NODE_IP="\${GITLAB_IP}" \\
  HOSTS="${GITLAB_HOST} ${REGISTRY_HOST}" \\
  RECORDS='${ZONE_HOST_RECORDS}' \\
  bash "${REPO_DIR}/scripts/update-root-dns-resolver.sh"

# The registry mirror's transport has to match what the registry serves (see the script). This is
# the pre-cluster pass, so it can only state the configured intent; phase 40 calls the same script
# again with the scheme the Gateway really has.
if [ ! -f "${REPO_DIR}/scripts/configure-host-registry.sh" ]; then
  echo "missing ${REPO_DIR}/scripts/configure-host-registry.sh" >&2
  exit 1
fi
REGISTRY_HOST="\${REGISTRY_HOST}" SCHEME='${REGISTRY_ENDPOINT_SCHEME}' RESTART=0 \\
  bash "${REPO_DIR}/scripts/configure-host-registry.sh"

# disable: kube-proxy in cilium mode (Cilium's kubeProxyReplacement owns the
# Service data path) plus servicelb when Cilium announces the LoadBalancer IPs
# from its L2 pool. An envoy/ServiceLB run removes those entries again.
K3S_CNI='${K3S_CNI}' CILIUM_L2_ENABLED='${CILIUM_L2_ENABLED}' \\
  K3S_PIN_NODE_IP='${K3S_PIN_NODE_IP}' NODE_IP='${NODE_IP}' python3 <<'PY'
import os
import pathlib

try:
    import yaml
except ModuleNotFoundError:
    raise SystemExit("python3-yaml is required to merge /etc/rancher/k3s/config.yaml")

path = pathlib.Path("/etc/rancher/k3s/config.yaml")
data = {}
if path.exists():
    loaded = yaml.safe_load(path.read_text() or "{}") or {}
    if isinstance(loaded, dict):
        data = loaded

disable = data.get("disable", [])
if disable is None:
    disable = []
elif isinstance(disable, str):
    disable = [disable]
elif not isinstance(disable, list):
    raise SystemExit("/etc/rancher/k3s/config.yaml disable must be a string or list")

cilium = os.environ.get("K3S_CNI") == "cilium"
if "traefik" not in disable:
    disable.append("traefik")
# kube-proxy: Cilium's kubeProxyReplacement owns the Service data path.
# servicelb: k3s's klipper-lb writes status.loadBalancer itself and binds the
# node's hostPorts, so it races Cilium's LB IPAM (and holds hostPort 80 for the
# first Service only). Off whenever Cilium announces pool addresses.
wanted = {"kube-proxy": cilium, "servicelb": cilium and os.environ.get("CILIUM_L2_ENABLED") == "true"}
for component, want in wanted.items():
    if want and component not in disable:
        disable.append(component)
    if not want:
        disable = [c for c in disable if c != component]
data["disable"] = disable

# /etc/rancher/k3s/k3s.yaml defaults to 0600 root; 0644 lets the unprivileged
# bootstrap user (and the k3s kubectl wrapper) talk to the API directly.
data["write-kubeconfig-mode"] = "0644"

# node-ip: advertise the address the host config pins, not whatever the kernel
# picks at start time (see the same merge in apply_host_config).
pin = os.environ.get("K3S_PIN_NODE_IP", "true") != "false"
node_ip = (os.environ.get("NODE_IP") or "").strip()
if pin and node_ip:
    data["node-ip"] = node_ip
    san = data.get("tls-san") or []
    if isinstance(san, str):
        san = [san]
    if node_ip not in san:
        san.append(node_ip)
    data["tls-san"] = san
elif not pin:
    data.pop("node-ip", None)

path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(yaml.safe_dump(data, sort_keys=False))
PY

# k3s refuses to start while node-ip names an address this host does not own:
# that is the intended loud failure, say what to do about it rather than leave
# the operator reading a systemd timeout.
if [ '${K3S_PIN_NODE_IP}' != false ] && ! ip -4 -o addr show scope global 2>/dev/null | awk '{print \$4}' | grep -q '^${NODE_IP}/'; then
  echo "!! node-ip=${NODE_IP} is not an address on this host: bring up the interface/profile that"
  echo "!! holds it, or set K3S_PIN_NODE_IP=false and rerun. Repair: bash ${REPO_DIR}/scripts/fix-node-ip.sh"
fi

# Root talks to the local API through k3s's own admin kubeconfig: it is always
# this cluster and always current, while the operator's ~/.kube/config may select
# an unrelated cluster (and helm does not use the kubectl wrapper's fallback).
if [ -r /etc/rancher/k3s/k3s.yaml ]; then
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
else
  export KUBECONFIG="\${KUBECONFIG:-\${HOME}/.kube/config}"
fi
helm -n kube-system uninstall traefik traefik-crd >/dev/null 2>&1 || true
kubectl -n kube-system delete helmchart traefik traefik-crd --ignore-not-found >/dev/null 2>&1 || true
systemctl restart k3s

# Cilium (cilium mode): the kube-proxy deployment is not garbage-collected by
# the disable flag; k3s just restarted with kube-proxy off, so this sticks.
if [ '${K3S_CNI}' = cilium ]; then
  kubectl -n kube-system delete ds kube-proxy --ignore-not-found >/dev/null 2>&1 || true
fi

# servicelb is off in Cilium L2 mode: drop its hostPort-holding svclb pods and
# the k3s finalizer they leave on LoadBalancer Services.
if [ '${CILIUM_L2_ENABLED}' = true ] && [ -f "${REPO_DIR}/scripts/cleanup-k3s-servicelb.sh" ]; then
  bash "${REPO_DIR}/scripts/cleanup-k3s-servicelb.sh" || true
fi

# Merge the refreshed admin kubeconfig into the invoking user's own file: helm,
# flux and the other clients read that file, and a copy of k3s.yaml over it would
# drop their other clusters. Run as them, so the result keeps their ownership.
if [ -n "\${SUDO_USER:-}" ] && [ "\${SUDO_USER}" != root ]; then
  UHOME="\$(getent passwd "\${SUDO_USER}" | cut -d: -f6)"
  if [ -n "\$UHOME" ] && [ -x "${REPO_DIR}/scripts/install-kubeconfig.sh" ]; then
    # k3s.yaml is 0644 after the restart above, so the operator can read it;
    # running as them keeps the merged file owned by them.
    HELPER="${REPO_DIR}/scripts/install-kubeconfig.sh"
    sudo -u "\${SUDO_USER}" env HOME="\$UHOME" KUBE_CONTEXT='${KUBE_CONTEXT}' \\
      KUBECONFIG="\$UHOME/.kube/config" bash "\$HELPER" --quiet \\
      || echo "!! could not merge /etc/rancher/k3s/k3s.yaml into \$UHOME/.kube/config"
  fi
fi

kubectl -n kube-system rollout status deployment/coredns --timeout=10m || true
TARGET_IP="\$(kubectl -n ${DNS_NAMESPACE} get svc coredns -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)"
if [ -n "\$TARGET_IP" ] && [ -x "${REPO_DIR}/scripts/update-k3s-coredns-zone.sh" ]; then
  ZONE="\$ZONE" TARGET_IP="\$TARGET_IP" "${REPO_DIR}/scripts/update-k3s-coredns-zone.sh"
fi

cat > "/etc/${LOCAL_DOMAIN}-bootstrap-root" <<MARKER
ZONE=${LOCAL_DOMAIN}
DNS=${NODE_IP}:${DNS_NODE_PORT}
REGISTRY=${REGISTRY_HOST}
MARKER
chmod 0644 "/etc/${LOCAL_DOMAIN}-bootstrap-root"
EOF
}

run_host_privileged() {
  local helper="$1"
  shift
  if [ "$DRY" = 1 ]; then
    printf '   [dry] privileged host exec: %s\n' "$*"
    return 0
  fi
  kubectl -n "$APP_NAMESPACE" delete pod "$helper" --ignore-not-found >/dev/null 2>&1
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${helper}
  namespace: ${APP_NAMESPACE}
  labels:
    example.io/host-helper: "true"
spec:
  hostNetwork: true
  hostPID: true
  restartPolicy: Never
  containers:
    - name: host-helper
      image: ${HOST_HELPER_IMAGE}
      command: ["sleep", "infinity"]
      securityContext:
        privileged: true
      volumeMounts:
        - name: host-root
          mountPath: /host
  volumes:
    - name: host-root
      hostPath:
        path: /
EOF
  kubectl -n "$APP_NAMESPACE" wait --for=condition=Ready "pod/${helper}" --timeout=120s >/dev/null
  kubectl -n "$APP_NAMESPACE" exec "$helper" -- "$@"
}

# The address a name has in this machine's own /etc/hosts, "" when it has none.
hosts_record_ip() {
  awk -v name="$1" '$1 ~ /^[0-9.]+$/ {
      for (i = 2; i <= NF; i++) { sub(/\.$/, "", $i); if ($i == name) { print $1; exit } }
    }' /etc/hosts 2>/dev/null || true
}

# "ip=name" pairs for the advertised hosts that do NOT live on the edge address, for
# scripts/update-root-dns-resolver.sh to pin in /etc/hosts.
#
# Why pin them at all when ExternalDNS publishes them: a browser is not curl. Chromium's
# built-in resolver does not use the systemd-resolved stub or its `~zone` routing domain - it
# queries the link's own nameservers, and by default upgrades those to a public DoH provider,
# which answers NXDOMAIN for a zone that exists only here (verified against both Cloudflare and
# Google). curl, dig and getent go through the stub and are fine. The hosts file is consulted by
# both paths, so the infrastructure names live there as well as in DNS; gitlab and registry
# already did, and the Floci names need the same treatment or the console is unreachable from a
# browser while `curl` says it is healthy.
#
# Each address is read from the cluster, and from the hosts file when the phase that allocates it
# has not run: rerunning the host config (--root-only) must not answer "no record" and thereby
# drop a line that currently works.
zone_host_records() {
  local pairs="" ip

  if [ "$FLOCI_ENABLED" = true ]; then
    ip="$(kubectl -n "$FLOCI_NAMESPACE" get svc "$FLOCI_RELEASE" \
      -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    if [ -z "$ip" ]; then ip="$(hosts_record_ip "$FLOCI_HOST")"; fi
    if [ -n "$ip" ]; then pairs="$pairs $ip=$FLOCI_HOST"; fi

    if [ "$FLOCI_CONSOLE_ENABLED" = true ]; then
      # The console's address is the TLS Gateway's when it has one, and its own LoadBalancer
      # when phase 25 has not run.
      ip="$(kubectl -n "$FLOCI_NAMESPACE" get gateway "$FLOCI_CONSOLE_NAME" \
        -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || true)"
      if [ -z "$ip" ]; then
        ip="$(kubectl -n "$FLOCI_NAMESPACE" get svc "$FLOCI_CONSOLE_NAME" \
          -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
      fi
      if [ -z "$ip" ]; then ip="$(hosts_record_ip "$FLOCI_CONSOLE_HOST")"; fi
      if [ -n "$ip" ]; then pairs="$pairs $ip=$FLOCI_CONSOLE_HOST"; fi
    fi
  fi

  printf '%s' "${pairs# }"
}

apply_root_dns() {
  local helper="example-bootstrap-host-helper"
  local script="$REPO_DIR/scripts/update-root-dns-resolver.sh"
  local records
  records="$(zone_host_records)"
  # gitlab/registry stay static in /etc/hosts: they are the two names the node
  # itself must resolve before (or without) the in-cluster DNS. Everything else
  # in the zone is answered by ExternalDNS over the NodePort. They point at the
  # edge address (GITLAB_LB_IP), which is the Cilium L2 pool IP in cilium mode;
  # the resolver itself always goes to the CoreDNS NodePort on NODE_IP.
  local -a resolver_env=(
    "ZONE=$LOCAL_DOMAIN"
    "DNS_IP=$NODE_IP"
    "DNS_PORT=$DNS_NODE_PORT"
    "NODE_IP=$GITLAB_LB_IP"
    "HOSTS=$GITLAB_HOST $REGISTRY_HOST"
    "RECORDS=$records"
  )

  if [ "$DRY" = 1 ]; then
    printf '   [dry] route %s to %s:%s and pin %s %s to %s in the host\n' \
      "$LOCAL_DOMAIN" "$NODE_IP" "$DNS_NODE_PORT" "$GITLAB_HOST" "$REGISTRY_HOST" "$GITLAB_LB_IP"
    if [ -n "$records" ]; then
      printf '   [dry]   plus their own records for: %s\n' "${records// /, }"
    fi
    return 0
  fi
  if [ -n "$SUDO" ]; then
    env "${resolver_env[@]}" "$SUDO" bash "$script"
  elif run_host_privileged "$helper" env "${resolver_env[@]}" chroot /host bash "$script"; then
    kubectl -n "$APP_NAMESPACE" delete pod "$helper" --ignore-not-found >/dev/null 2>&1 || true
    return 0
  else
    kubectl -n "$APP_NAMESPACE" delete pod "$helper" --ignore-not-found >/dev/null 2>&1 || true
    warn "could not configure host DNS automatically; review $ROOT_COMMANDS_FILE"
    return 1
  fi
}

# The host's containerd has to reach the integrated registry over the transport the registry
# actually serves, so this is decided from the live Gateway, not from a default: plain http while
# GitLab has no TLS listener, https plus the CA file once phase 40 has put one there.
#
# The two are different trust stores on purpose: importing the CA into the machine's store (phase
# 25) makes curl and the browser verify, while containerd only reads tls.ca_file. A push that works
# from a shell and fails from a job pod is this file missing the CA.
apply_host_registry() {
  local scheme="$GITLAB_SCHEME" ca=''
  local -a env_args=()

  if [ "$DRY" = 1 ]; then
    printf '   [dry] k3s registry mirror: %s://%s%s\n' "$scheme" "$REGISTRY_HOST" \
      "$([ "$scheme" = https ] && printf ', tls.ca_file = the CA from %s/%s' "$CERT_MANAGER_NAMESPACE" "$EDGE_TLS_CA_SECRET")"
    return 0
  fi

  if [ "$scheme" = https ]; then
    # The file the other machines are told to import, written now so this one has it too.
    edge_tls_export_ca
    ca="$(edge_tls_ca_path)"
    [ -f "$ca" ] || die "the edge CA is not at $ca: kubectl -n $CERT_MANAGER_NAMESPACE get secret $EDGE_TLS_CA_SECRET"
    env_args+=("CA_FILE=$ca")
  fi

  if [ -n "$SUDO" ]; then
    "$SUDO" env "REGISTRY_HOST=$REGISTRY_HOST" "SCHEME=$scheme" "${env_args[@]}" \
      bash "$REPO_DIR/scripts/configure-host-registry.sh" \
      || warn "could not update the k3s registry mirror: a push to $REGISTRY_HOST may still use the wrong transport. Rerun: sudo env REGISTRY_HOST=$REGISTRY_HOST SCHEME=$scheme${ca:+ CA_FILE=$ca} bash $REPO_DIR/scripts/configure-host-registry.sh"
    return 0
  fi
  root_required "point the k3s registry mirror at $REGISTRY_HOST over $scheme" || true
  printf '   sudo env REGISTRY_HOST=%s SCHEME=%s%s bash %s/scripts/configure-host-registry.sh\n' \
    "$REGISTRY_HOST" "$scheme" "${ca:+ CA_FILE=$ca}" "$REPO_DIR"
  return 1
}

apply_host_config() {
  [ -n "$SUDO" ] || return 1

  if ! $SUDO test -f /etc/rancher/k3s/registries.yaml || ! $SUDO grep -q "$REGISTRY_HOST" /etc/rancher/k3s/registries.yaml; then
    # RESTART=0: this is k3s's first setup pass and the same run restarts the service anyway (see
    # the host config below), and a restart here would only delay it.
    "$SUDO" env "REGISTRY_HOST=$REGISTRY_HOST" "SCHEME=http" RESTART=0 \
      bash "$REPO_DIR/scripts/configure-host-registry.sh"
  fi

  # disable: kube-proxy in cilium mode (Cilium's kubeProxyReplacement owns the
  # Service data path) plus servicelb when Cilium announces the LoadBalancer
  # IPs from its L2 pool. An envoy/ServiceLB run removes those again.
  $SUDO env "K3S_CNI=$K3S_CNI" "CILIUM_L2_ENABLED=$CILIUM_L2_ENABLED" \
    "K3S_PIN_NODE_IP=$K3S_PIN_NODE_IP" "NODE_IP=$NODE_IP" python3 - <<'PY'
import os
import pathlib

try:
    import yaml
except ModuleNotFoundError:
    raise SystemExit("python3-yaml is required to merge /etc/rancher/k3s/config.yaml")

path = pathlib.Path("/etc/rancher/k3s/config.yaml")
data = {}
if path.exists():
    loaded = yaml.safe_load(path.read_text() or "{}") or {}
    if isinstance(loaded, dict):
        data = loaded

disable = data.get("disable", [])
if disable is None:
    disable = []
elif isinstance(disable, str):
    disable = [disable]
elif not isinstance(disable, list):
    raise SystemExit("/etc/rancher/k3s/config.yaml disable must be a string or list")

cilium = os.environ.get("K3S_CNI") == "cilium"
if "traefik" not in disable:
    disable.append("traefik")
# kube-proxy: Cilium's kubeProxyReplacement owns the Service data path.
# servicelb: k3s's klipper-lb writes status.loadBalancer itself and binds the
# node's hostPorts, so it races Cilium's LB IPAM (and holds hostPort 80 for the
# first Service only). Off whenever Cilium announces pool addresses.
wanted = {"kube-proxy": cilium, "servicelb": cilium and os.environ.get("CILIUM_L2_ENABLED") == "true"}
for component, want in wanted.items():
    if want and component not in disable:
        disable.append(component)
    if not want:
        disable = [c for c in disable if c != component]
data["disable"] = disable

# /etc/rancher/k3s/k3s.yaml defaults to 0600 root; 0644 lets the unprivileged
# bootstrap user (and the k3s kubectl wrapper) talk to the API directly.
data["write-kubeconfig-mode"] = "0644"

# node-ip: advertise the address the host config pins, not whatever the kernel
# picks at start time. Unpinned, a reboot onto a second interface - or a second
# NetworkManager profile with its own static address - re-registers the node on a
# new IP while the resolver drop-in, /etc/hosts and Cilium keep using NODE_IP.
# scripts/pin-k3s-node-ip.sh is the standalone form of this same merge.
pin = os.environ.get("K3S_PIN_NODE_IP", "true") != "false"
node_ip = (os.environ.get("NODE_IP") or "").strip()
if pin and node_ip:
    data["node-ip"] = node_ip
    # The serving cert has to cover the address clients reach the API on: k3s adds
    # the node's address at issue time, but only the one it has at that moment.
    san = data.get("tls-san") or []
    if isinstance(san, str):
        san = [san]
    if node_ip not in san:
        san.append(node_ip)
    data["tls-san"] = san
elif not pin:
    data.pop("node-ip", None)

path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(yaml.safe_dump(data, sort_keys=False))
PY

  $SUDO helm -n kube-system uninstall traefik traefik-crd >/dev/null 2>&1 || true
  $SUDO kubectl -n kube-system delete helmchart traefik traefik-crd --ignore-not-found >/dev/null 2>&1 || true
  $SUDO systemctl restart k3s

  # Cilium (cilium mode): drop the stale kube-proxy deployment; k3s restarted
  # with kube-proxy disabled, so it is not recreated.
  if [ "$K3S_CNI" = cilium ]; then
    $SUDO kubectl -n kube-system delete ds kube-proxy --ignore-not-found >/dev/null 2>&1 || true
  fi

  # k3s restarted with a rewritten config: merge the admin kubeconfig into the
  # operator's file and pin this run's clients to the local context, so the calls
  # below and every later phase reach this cluster instead of whatever
  # ~/.kube/config happens to have selected. These are plain API calls, so they
  # run unprivileged through that pinned access rather than through sudo.
  export KUBECONFIG="$KUBE_TARGET"
  merge_kubeconfig
  pin_kube_context

  # servicelb is off in Cilium L2 mode: drop its hostPort-holding svclb pods
  # and the k3s finalizer they leave on LoadBalancer Services.
  if [ "$K3S_CNI" = cilium ] && [ "$CILIUM_L2_ENABLED" = true ]; then
    bash "$REPO_DIR/scripts/cleanup-k3s-servicelb.sh" >/dev/null 2>&1 || true
  fi

  kubectl -n kube-system rollout status deployment/coredns --timeout=10m || true
  local target_ip
  target_ip="$(kubectl -n "$DNS_NAMESPACE" get svc coredns -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)"
  if [ -n "$target_ip" ] && [ -x "$REPO_DIR/scripts/update-k3s-coredns-zone.sh" ]; then
    ZONE="$LOCAL_DOMAIN" TARGET_IP="$target_ip" "$REPO_DIR/scripts/update-k3s-coredns-zone.sh"
  fi
  apply_root_dns || true

  printf 'ZONE=%s\nDNS=%s:%s\nREGISTRY=%s\n' \
    "$LOCAL_DOMAIN" "$NODE_IP" "$DNS_NODE_PORT" "$REGISTRY_HOST" \
    | $SUDO tee "/etc/${LOCAL_DOMAIN}-bootstrap-root" >/dev/null
  $SUDO chmod 0644 "/etc/${LOCAL_DOMAIN}-bootstrap-root"
}

install_external_dns() {
  if [ "$EXTERNALDNS_ENABLED" != "true" ]; then
    printf '   [skip] EXTERNALDNS_ENABLED=false\n'
    return 0
  fi
  helm_repo_add external-dns "$EXTERNAL_DNS_REPO_URL"
  run_cmd "helm repo update"
  render_template "$REPO_DIR/dns/externaldns-values.yaml" "$EXTERNALDNS_VALUES_FILE" "$DNS_VARS"
  if [ "$DRY" = 1 ]; then
    printf '   [dry] helm upgrade --install external-dns %s --namespace %s\n' "$EXTERNAL_DNS_CHART" "$DNS_NAMESPACE"
    return 0
  fi

  local version_flag=""
  [ -n "$EXTERNAL_DNS_CHART_VERSION" ] && version_flag="--version '$EXTERNAL_DNS_CHART_VERSION'"
  run_cmd "helm upgrade --install external-dns '$EXTERNAL_DNS_CHART' --namespace '$DNS_NAMESPACE' --values '$EXTERNALDNS_VALUES_FILE' $version_flag --wait --timeout 5m"
  kubectl -n "$DNS_NAMESPACE" rollout status deployment/external-dns --timeout=5m >/dev/null \
    || warn "external-dns is not ready: kubectl -n $DNS_NAMESPACE logs deployment/external-dns"
}

p15_cilium() {
  log "15 cilium: CNI + Gateway API + L2 pool (no-op when K3S_CNI!=cilium)"
  if [ "$K3S_CNI" != cilium ]; then
    [ "$DRY" = 1 ] && printf '   [dry] K3S_CNI=%s -> skip Cilium\n' "$K3S_CNI"
    return 0
  fi
  [ "$DRY" != 1 ] && need helm
  # CILIUM_L2_ENABLED / LB_* / GATEWAY_LB_IP are exported above; NODE_IP has to
  # be passed explicitly (it may be auto-detected, so config.env can be empty).
  run_cmd "NODE_IP='$NODE_IP' bash '$REPO_DIR/scripts/ensure-cilium.sh'"
}

p20_local_dns() {
  log "20 local-dns: etcd, CoreDNS zone, ExternalDNS, k3s forward"
  local dns_dir="$REPO_DIR/dns"
  if [ "$DRY" = 1 ]; then
    printf '   [dry] apply etcd + local DNS manifests, install ExternalDNS, patch k3s CoreDNS\n'
    install_external_dns
    return 0
  fi

  kubectl create namespace "$DNS_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  for f in 00-namespace.yaml 10-etcd.yaml 20-coredns.yaml; do
    render_vars "$DNS_VARS" < "$dns_dir/$f" | kubectl apply -f -
  done

  wait_statefulset "$DNS_NAMESPACE" etcd 10m
  wait_deployment "$DNS_NAMESPACE" coredns 10m
  # the Corefile gained the etcd block: restart instead of waiting for the
  # configmap sync plus the reload plugin
  kubectl -n "$DNS_NAMESPACE" rollout restart deployment/coredns >/dev/null
  kubectl -n "$DNS_NAMESPACE" rollout status deployment/coredns --timeout=5m

  install_external_dns

  local target_ip
  target_ip="$(kubectl -n "$DNS_NAMESPACE" get svc coredns -o jsonpath='{.spec.clusterIP}')"
  [ -n "$target_ip" ] || die "local CoreDNS ClusterIP is empty"
  run_cmd "ZONE='$LOCAL_DOMAIN' TARGET_IP='$target_ip' '$REPO_DIR/scripts/update-k3s-coredns-zone.sh'"
  apply_root_dns || true
}

# --- Phase 25: cert-manager + the internal CA every browser has to trust ----------------
# Two halves: the controller (a Helm release, because CRDs, webhooks, RBAC and renewal
# controllers are not something to hand-write) and three manifests that turn it into *this*
# cluster's CA. Re-running the phase is safe: helm upgrade --install, kubectl apply, and the CA
# Secret is left alone once it exists (cert-manager only renews the leaf it signs, and the key
# rotation policy keeps the CA key stable, so the trust anchor never changes underneath
# machines that already imported it).
ensure_edge_tls() {
  [ "$DRY" != 1 ] && { need helm; need kubectl; }

  helm_repo_add "$CERT_MANAGER_REPO_NAME" "$CERT_MANAGER_REPO_URL"
  run_cmd "helm repo update"
  # Since 1.21 the CRDs are ordinary templates in this chart, rendered only when crds.enabled
  # asks for them (helm applies CRDs before the rest of a release, so nothing has to be
  # installed twice). crds.keep adds helm.sh/resource-policy: keep, which is what stops a
  # stray `helm uninstall` from deleting the CRDs and garbage-collecting every Certificate in
  # the cluster; this script's uninstall path removes them deliberately instead. --wait covers
  # the webhook being Ready: without it, the Certificate applies below are rejected as
  # unknown kinds. `installCRDs=true` is the deprecated spelling of the same two settings.
  run_cmd "helm upgrade --install cert-manager '$CERT_MANAGER_CHART' --namespace '$CERT_MANAGER_NAMESPACE' --create-namespace --set crds.enabled=true --set crds.keep=true --version '$CERT_MANAGER_CHART_VERSION' --wait --timeout 10m"

  # Order matters: the selfsigned Issuer signs the CA certificate, and the CA-based
  # ClusterIssuer reads the Secret that certificate produced.
  if [ "$DRY" = 1 ]; then
    printf '   [dry] apply tls/10-selfsigned-issuer.yaml tls/20-ca-certificate.yaml tls/30-cluster-issuer.yaml tls/40-wildcard-certificate.yaml\n'
  else
    local f
    for f in 10-selfsigned-issuer.yaml 20-ca-certificate.yaml 30-cluster-issuer.yaml 40-wildcard-certificate.yaml; do
      render_vars "$EDGE_TLS_VARS" < "$REPO_DIR/tls/$f" | kubectl apply -f -
    done
    kubectl -n "$CERT_MANAGER_NAMESPACE" wait --for=condition=Ready \
      "certificate/$EDGE_TLS_CA_SECRET" --timeout=3m \
      || die "the CA certificate $EDGE_TLS_CA_SECRET did not become Ready: kubectl -n $CERT_MANAGER_NAMESPACE describe certificate $EDGE_TLS_CA_SECRET; kubectl -n $CERT_MANAGER_NAMESPACE logs deploy/cert-manager-webhook"
    # The wildcard is the one certificate a new https host in the zone can reference immediately,
    # so it is worth failing loudly if it does not sign.
    kubectl -n "$CERT_MANAGER_NAMESPACE" wait --for=condition=Ready \
      certificate/edge-wildcard --timeout=3m \
      || warn "the wildcard certificate did not become Ready: kubectl -n $CERT_MANAGER_NAMESPACE describe certificate edge-wildcard"
  fi

  edge_tls_export_ca
}

# Absolute path of the exported CA certificate: EDGE_TLS_CA_FILE may be repo-relative, and the
# scripts that consume it (this phase, uninstall_host, a hand-run import on another machine) do
# not share a working directory.
edge_tls_ca_path() {
  local p="$EDGE_TLS_CA_FILE"
  case "$p" in /*) ;; *) p="$REPO_DIR/$p" ;; esac
  printf '%s\n' "$p"
}

# Copy the CA's public half out of the Secret so it can be handed to clients, then trust it
# here if asked. Everything a client needs is in that file; the private key stays in the Secret.
edge_tls_export_ca() {
  local dst
  dst="$(edge_tls_ca_path)"
  if [ "$DRY" = 1 ]; then
    printf '   [dry] write the CA certificate to %s and import it into this host (EDGE_TLS_TRUST_HOST=%s)\n' \
      "$dst" "$EDGE_TLS_TRUST_HOST"
    return 0
  fi
  local tmp
  tmp="$(mktemp)"
  kubectl -n "$CERT_MANAGER_NAMESPACE" get secret "$EDGE_TLS_CA_SECRET" \
    -o jsonpath='{.data.tls\.crt}' | base64 -d > "$tmp" \
    || { rm -f "$tmp"; warn "no $EDGE_TLS_CA_SECRET secret in $CERT_MANAGER_NAMESPACE yet: kubectl -n $CERT_MANAGER_NAMESPACE describe certificate $EDGE_TLS_CA_SECRET"; return 0; }
  # A PEM the trust store will accept has to be a real certificate, and an empty file would
  # otherwise be installed as an anchor named after nothing.
  grep -q 'BEGIN CERTIFICATE' "$tmp" \
    || { rm -f "$tmp"; warn "the $EDGE_TLS_CA_SECRET secret holds no certificate: kubectl -n $CERT_MANAGER_NAMESPACE describe certificate $EDGE_TLS_CA_SECRET"; return 0; }
  mkdir -p "$(dirname "$dst")"
  mv "$tmp" "$dst"
  chmod 644 "$dst"
  # A root run that leaves the CA file, or the directory holding it, owned by root makes the
  # next user-mode run of this phase fail to rewrite the file, so hand both to whoever ran
  # sudo.
  if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
    chown "$SUDO_USER" "$dst" "$(dirname "$dst")" 2>/dev/null || true
  fi
  log "CA certificate: $dst (clients that have to trust it need this file, not the cluster)"

  [ "$EDGE_TLS_TRUST_HOST" = true ] || {
    printf '   Not imported (EDGE_TLS_TRUST_HOST=false). On each machine that browses these URLs:\n'
    printf '     sudo trust anchor --store %s   # or: cp to /usr/local/share/ca-certificates && sudo update-ca-certificates\n' "$dst"
    return 0
  }
  local script="$REPO_DIR/scripts/trust-edge-ca.sh"
  [ -f "$script" ] || { warn "missing $script, not importing the CA"; return 0; }
  # Host configuration, so the same three-way split the DNS phase uses: already root, passwordless
  # sudo, or tell the operator what to run. CA_OWNER is the user whose ~/.pki/nssdb browsers also
  # read, which a root run knows from SUDO_USER.
  local -a ca_env=(CA_FILE="$dst" CA_NICK="$EDGE_TLS_CA_COMMON_NAME")
  if [ "$(id -u)" = 0 ]; then
    env "${ca_env[@]}" CA_OWNER="${SUDO_USER:-root}" bash "$script" \
      || warn "could not import $dst into the host trust store: sudo env CA_OWNER=$(id -un) CA_FILE='$dst' bash '$script'"
  elif [ -n "$SUDO" ]; then
    $SUDO env "${ca_env[@]}" CA_OWNER="${SUDO_USER:-$(id -un)}" bash "$script" \
      || warn "could not import $dst into the host trust store: sudo env CA_OWNER=$(id -un) CA_FILE='$dst' bash '$script'"
  else
    warn "no root here, so the CA is only in $dst. Import it: sudo env CA_OWNER=$(id -un) CA_FILE='$dst' bash '$script'"
  fi
}

# True when this cluster can actually sign a leaf: EDGE_TLS_ENABLED plus a running cert-manager
# (the Certificate CRD) plus the internal ClusterIssuer phase 25 creates. Checked instead of
# trusted, because EDGE_TLS_ENABLED=true on a machine that has not run phase 25 yet is the normal
# state of a first install, and a manifest referencing a missing ClusterIssuer is a worse outcome
# than serving plain http and saying so.
edge_tls_ready() {
  [ "$EDGE_TLS_ENABLED" = true ] || return 1
  [ "$DRY" = 1 ] && return 0
  kubectl get crd certificates.cert-manager.io >/dev/null 2>&1 \
    && kubectl get clusterissuer "$EDGE_TLS_ISSUER" >/dev/null 2>&1
}

# Sign one leaf certificate for one service, in the namespace that owns the Gateway serving it,
# and wait for cert-manager to finish it.
#
# Usage: edge_tls_ensure_certificate <namespace> <certificate> <secret> <common name> <san...>
#
# Per namespace rather than one shared Secret, because a Gateway cannot read a Secret from another
# namespace. Same CA for all of them, so a machine imports one anchor and every host in the zone
# verifies; the private keys stay separate, which is also what keeps them short-lived.
edge_tls_ensure_certificate() {
  local ns=$1 name=$2 secret=$3 cn=$4
  shift 4
  local dns="[$(printf '%s, ' "$@" | sed 's/, $//')]"
  local out="$VALUES_DIR/certificate-$ns-$name.yaml"

  EDGE_SVC_CERT_NAME="$name" EDGE_SVC_CERT_SECRET="$secret" EDGE_SVC_CERT_COMMON_NAME="$cn" \
    EDGE_SVC_CERT_DNS_NAMES="$dns" \
    render_template "$REPO_DIR/tls/50-service-certificate.yaml" "$out" "$EDGE_TLS_VARS"
  if [ "$DRY" = 1 ]; then
    printf '   [dry] kubectl apply -f %s (Certificate %s/%s -> secret %s, SANs %s)\n' \
      "$out" "$ns" "$name" "$secret" "$dns"
    return 0
  fi

  EDGE_SVC_CERT_NAME="$name" EDGE_SVC_CERT_SECRET="$secret" EDGE_SVC_CERT_COMMON_NAME="$cn" \
    EDGE_SVC_CERT_DNS_NAMES="$dns" \
    render_vars "$EDGE_TLS_VARS" < "$REPO_DIR/tls/50-service-certificate.yaml" \
    | kubectl -n "$ns" apply -f - \
    || die "could not create Certificate $ns/$name: kubectl -n $ns describe certificate $name; kubectl -n $CERT_MANAGER_NAMESPACE logs deploy/cert-manager-webhook"
  # An unready leaf is the failure worth naming: the Gateway serves the port but has no
  # certificate to present, and the client's message blames the connection, not cert-manager.
  kubectl -n "$ns" wait --for=condition=Ready "certificate/$name" --timeout=3m \
    || warn "certificate $ns/$name did not become Ready: kubectl -n $ns describe certificate $name; kubectl -n $ns describe order 2>/dev/null | tail -20"
}

# The CA certificate straight out of the cluster, on stdout. edge_tls_export_ca writes the same
# bytes to EDGE_TLS_CA_FILE, but a consumer inside a phase should not depend on that file still
# being there: it is a convenience copy for the other machines on the LAN.
edge_tls_ca_pem() {
  kubectl -n "$CERT_MANAGER_NAMESPACE" get secret "$EDGE_TLS_CA_SECRET" \
    -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d 2>/dev/null
}

# True while the edge Gateway really serves TLS for GitLab: a gitlab-web listener on protocol
# HTTPS. That is what phase 40 creates and the only state the rest of the script has to agree
# with, since a client that guesses the scheme gets a 301 at best.
gitlab_tls_serving() {
  [ "$(kubectl -n "$GITLAB_NAMESPACE" get gateway "$GITLAB_GATEWAY_NAME" \
    -o jsonpath='{.spec.listeners[?(@.name=="gitlab-web")].protocol}' 2>/dev/null)" = HTTPS ]
}

# Re-derive the scheme and the four GitLab values that follow from it, from the live Gateway.
# Called before every phase that talks to GitLab and before the chart values are rendered, so a
# phase 40 rerun on a cluster that has since moved to https cannot hand GitLab an http external_url
# with a TLS listener in front of it (the symptom is a login page that redirects forever).
gitlab_tls_apply() { # <true|false>
  local tls=$1 scheme=http
  [ "$tls" = true ] && scheme=https

  GITLAB_SCHEME="$scheme"
  if [ "$tls" = true ]; then
    GITLAB_HOSTS_HTTPS=true
    GITLAB_GATEWAY_PROTOCOL=HTTPS
    GITLAB_TLS_SECRET_NAME="$GITLAB_TLS_SECRET"
    GITLAB_RUNNER_CA_SECRET="$GITLAB_RUNNER_CA_SECRET_NAME"
  else
    GITLAB_HOSTS_HTTPS=false
    GITLAB_GATEWAY_PROTOCOL=HTTP
    GITLAB_TLS_SECRET_NAME=""
    GITLAB_RUNNER_CA_SECRET=""
  fi
  if [ -z "$GITLAB_URL_FIXED" ]; then
    GITLAB_URL="$scheme://$GITLAB_HOST"
    REGISTRY_URL="$scheme://$REGISTRY_HOST"
  fi
  # The chart values are rendered through envsubst, which only sees the environment.
  export GITLAB_SCHEME GITLAB_URL REGISTRY_URL GITLAB_HOSTS_HTTPS GITLAB_GATEWAY_PROTOCOL \
    GITLAB_TLS_SECRET_NAME GITLAB_RUNNER_CA_SECRET
}

# Re-derive the scheme, and everything that follows from it, from the live Gateway. Called before
# every phase that talks to GitLab, so a standalone --phase=90 agrees with whatever phase 40 did
# instead of probing port 80 of a TLS install.
gitlab_urls_refresh() {
  local tls=false
  if [ "$DRY" = 1 ]; then
    # Nothing running to read, so the config decides what the run would produce.
    { [ "$GITLAB_TLS" = true ] || [ "$GITLAB_TLS" = auto ] && [ "$EDGE_TLS_ENABLED" = true ]; } && tls=true
  elif gitlab_tls_serving; then
    tls=true
  fi
  gitlab_tls_apply "$tls"
}

# Same idea as gitlab_urls_refresh, for the console: the Certificate phase 45 creates is the
# evidence that it sits behind a TLS Gateway, so a standalone --phase=90 does not probe https over
# port 80 and report a healthy console dead.
floci_console_url_refresh() {
  [ -z "${FLOCI_CONSOLE_URL_FIXED:-}" ] || return 0
  if [ "$DRY" != 1 ] && [ "$FLOCI_CONSOLE_ENABLED" = true ] \
     && kubectl -n "$FLOCI_NAMESPACE" get certificate "$FLOCI_CONSOLE_NAME" >/dev/null 2>&1; then
    FLOCI_CONSOLE_SCHEME=https
  fi
  FLOCI_CONSOLE_URL="$FLOCI_CONSOLE_SCHEME://$FLOCI_CONSOLE_HOST"
  export FLOCI_CONSOLE_SCHEME FLOCI_CONSOLE_URL
}

# curl for a host of the local zone, with the two things a bare curl gets wrong here:
#
# 1. Name resolution. The zone is answered by the cluster's CoreDNS through a systemd-resolved
#    route-only domain, which a --resolve does not need and a stale /etc/hosts record would
#    shadow. Addressing the host directly is what makes a probe measure the service rather than the
#    resolver.
# 2. Trust. The certificate chains to the local CA, which may not be in this machine's trust store
#    yet (importing it is the one step that needs a password). The exported CA file verifies it
#    properly; when that file is gone, -k. A self-signed CA on a private LAN is a working
#    configuration here, not a security boundary, so the bootstrap must not be the thing that
#    fails on it - the browser is the place where the anchor matters.
edge_curl() { # [extra curl args...] <url>   (the URL may come anywhere)
  local url="" a
  local -a rest=()
  for a in "$@"; do
    if [ -z "$url" ]; then
      case "$a" in http://*|https://*) url=$a; continue ;; esac
    fi
    rest+=("$a")
  done
  [ -n "$url" ] || die "edge_curl: no http(s) URL in: $*"
  set -- "${rest[@]}"
  local hp host port ip ca
  hp="${url#*://}"; hp="${hp%%/*}"
  host="${hp%%:*}"
  # A URL may name its own port (FLOCI_URL does when FLOCI_PORT is not 80); otherwise the scheme
  # decides, because that is the port curl will connect to.
  port=""
  case "$hp" in *:*) port="${hp#*:}"; port="${port%%[!0-9]*}" ;; esac
  if [ -z "$port" ]; then
    case "$url" in https://*) port=443 ;; *) port=80 ;; esac
  fi
  local -a curl_args=(--noproxy '*')
  ip="$(hosts_record_ip "$host")"
  [ -n "$ip" ] && curl_args+=("--resolve=$host:$port:$ip")
  if [ "$port" = 443 ]; then
    ca="$(edge_tls_ca_path)"
    if [ -f "$ca" ]; then curl_args+=(--cacert "$ca"); else curl_args+=(-k); fi
  fi
  # The name matters: bash scoping is dynamic, so a `local args` here would reach
  # into a caller that happens to build a curl body in $args (which is exactly how
  # a `-d "$args"` POST arrives with an empty body and GitLab answers
  # "name is missing, scopes is missing").
  curl "${curl_args[@]}" "$@" "$url"
}

p25_edge_tls() {
  log "25 edge-tls: cert-manager + internal CA for https (opt-in)"
  if [ "$EDGE_TLS_ENABLED" != true ]; then
    [ "$DRY" = 1 ] && printf '   [dry] EDGE_TLS_ENABLED=%s -> skip cert-manager and the internal CA\n' "$EDGE_TLS_ENABLED"
    return 0
  fi
  # A Certificate nobody can serve is not progress, and the class is the one thing that cannot
  # be guessed: without Cilium's Gateway API (or the GitLab Envoy one) there is no listener.
  if [ "$DRY" != 1 ]; then
    kubectl get gatewayclass "$EDGE_TLS_GATEWAY_CLASS" >/dev/null 2>&1 \
      || die "no GatewayClass $EDGE_TLS_GATEWAY_CLASS: phase 25 serves certificates through a Gateway API implementation. Set EDGE_TLS_GATEWAY_CLASS to an existing one (kubectl get gatewayclass) or EDGE_TLS_ENABLED=false."
  fi
  ensure_edge_tls
  # The CA only ends up in containerd's trust (registries.yaml tls.ca_file) through the host pass,
  # so a cluster that already serves https for the registry gets it pointed at 443 here. On a fresh
  # install GitLab is not installed yet, this finds no TLS listener, and phase 40 does it instead.
  gitlab_urls_refresh
  apply_host_registry || true
  [ "$DRY" = 1 ] && return 0
  log "Internal CA ready: ClusterIssuer $EDGE_TLS_ISSUER, CA in secret $CERT_MANAGER_NAMESPACE/$EDGE_TLS_CA_SECRET"
  printf '   Ready to use for any host in the zone: secret %s/%s holds *.%s.\n' \
    "$CERT_MANAGER_NAMESPACE" "edge-wildcard-tls" "$LOCAL_DOMAIN"
  printf '   A Gateway HTTPS listener referencing that secret is what serves it: phase 40 does\n'
  printf '   that for gitlab.%s and registry.%s, phase 45 for the Floci console.\n' \
    "$LOCAL_DOMAIN" "$LOCAL_DOMAIN"
  return 0
}

# The Floci Helm chart lives only in the project repository (no OCI chart, no chart
# repo), so get that checkout the way phase 30 gets the GitLab chart's scripts. A
# single-branch clone cannot check out a tag it did not fetch, so no --depth here.
ensure_floci_chart() {
  if [ "$DRY" = 1 ]; then
    printf '   [dry] clone -b %s %s -> %s (when absent)\n' \
      "$FLOCI_CHART_REF" "$FLOCI_CHART_REPO_URL" "$FLOCI_CHART_CACHE"
    return 0
  fi
  if [ ! -d "$FLOCI_CHART_CACHE/.git" ]; then
    log "cloning $FLOCI_CHART_REPO_URL@$FLOCI_CHART_REF -> $FLOCI_CHART_CACHE"
    git clone --quiet --branch "$FLOCI_CHART_REF" "$FLOCI_CHART_REPO_URL" "$FLOCI_CHART_CACHE" \
      || die "could not clone $FLOCI_CHART_REPO_URL (network, or FLOCI_CHART_REF=$FLOCI_CHART_REF is not a release tag)"
    # Hand the clone to whoever ran sudo, so the next user-mode run may write into it.
    if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
      chown -R "$SUDO_USER" "$FLOCI_CHART_CACHE" 2>/dev/null || true
    fi
  fi
  # git refuses to touch a repository owned by another user ("dubious ownership"), and a cache
  # left behind by an earlier `sudo` run is exactly that. Trust this one path for these commands
  # instead of editing the operator's global git config; the chown above keeps new runs out of it.
  #
  # FLOCI_CHART_REF may have moved since the clone was made, and a clone of another tag
  # has not fetched that tag, so fetch before insisting on it.
  git -c "safe.directory=$FLOCI_CHART_CACHE" -C "$FLOCI_CHART_CACHE" \
    rev-parse --verify --quiet "refs/tags/$FLOCI_CHART_REF" >/dev/null \
    || git -c "safe.directory=$FLOCI_CHART_CACHE" -C "$FLOCI_CHART_CACHE" fetch --quiet --tags origin \
    || warn "could not fetch tags in $FLOCI_CHART_CACHE"
  git -c "safe.directory=$FLOCI_CHART_CACHE" -C "$FLOCI_CHART_CACHE" \
    checkout --quiet --detach "refs/tags/$FLOCI_CHART_REF" \
    || die "cannot check out $FLOCI_CHART_REF in $FLOCI_CHART_CACHE (a cache created by sudo is not writable by this user: sudo chown -R $(id -un) '$FLOCI_CHART_CACHE')"
  [ -f "$FLOCI_CHART_CACHE/charts/floci/Chart.yaml" ] \
    || die "no charts/floci in $FLOCI_CHART_CACHE@$FLOCI_CHART_REF: is $FLOCI_CHART_REF a Floci release tag?"
}

# Two files in the example Terraform root have to carry the operator's Floci address, and
# neither can be fed from the shell:
#
#   backend_s3.tf    a backend block cannot reference variables at all
#   terraform.tfvars Terraform reads it on its own, so `terraform plan` needs no exports -
#                    and an export would not have worked anyway: the provider's `endpoints`
#                    block is explicit configuration, which outranks AWS_ENDPOINT_URL, so
#                    exporting that alone still dials the fallback in variables.tf.
#
# Files the operator edited by hand (marker line gone) are left alone.
FLOCI_GENERATED_MARKER='# Rendered by bootstrap.sh phase 45'
FLOCI_GENERATED_VARS="FLOCI_URL FLOCI_DEFAULT_REGION FLOCI_DEFAULT_ACCOUNT_ID FLOCI_TF_STATE_BUCKET FLOCI_TF_LOCK_TABLE"

render_floci_generated_file() {
  local tpl="$REPO_DIR/$1" dst="$2"
  case "$dst" in /*) ;; *) dst="$REPO_DIR/$dst" ;; esac
  [ -f "$tpl" ] || return 0
  if [ "$DRY" = 1 ]; then
    printf '   [dry] render %s -> %s (kept when edited by hand)\n' "$tpl" "$dst"
    return 0
  fi
  local tmp; tmp="$(mktemp)"
  # shellcheck disable=SC2086
  export $FLOCI_GENERATED_VARS
  # shellcheck disable=SC2086
  envsubst "$(printf '$%s ' $FLOCI_GENERATED_VARS)" < "$tpl" > "$tmp"
  mkdir -p "$(dirname "$dst")"
  if [ -f "$dst" ] && ! head -n 5 "$dst" | grep -qF "$FLOCI_GENERATED_MARKER"; then
    rm -f "$tmp"
    warn "kept $dst: it is not a generated file. Delete it to let phase 45 write it."
    return 0
  fi
  mv "$tmp" "$dst"
  chmod 644 "$dst"
  # The phases run as root; these two are meant to be read and edited by the operator.
  [ -n "${SUDO_USER:-}" ] && chown "$SUDO_USER" "$dst" 2>/dev/null || true
  log "wrote $dst"
}

# Install/upgrade Floci, wait for the pod to be Ready, then prepare the Terraform state
# backend. Called from phase 45.
ensure_floci() {
  ensure_floci_chart

  # The Service annotations carry the hostname ExternalDNS should publish (a LoadBalancer
  # Service is one of the sources in dns/externaldns-values.yaml, which is also how the
  # GitLab Gateway's address gets into the zone) and, when pinned, the address Cilium
  # must hand out. Built here rather than in the template because envsubst has no
  # conditionals: the lines are already indented for the `annotations:` key.
  #
  # The key has to be the fully qualified one: ExternalDNS only reads
  # external-dns.alpha.kubernetes.io/hostname, and an annotation it does not know is
  # silently ignored, so the Service gets an address and no A record and the only symptom
  # is clients that cannot resolve the host.
  FLOCI_SERVICE_ANNOTATIONS="    external-dns.alpha.kubernetes.io/hostname: $FLOCI_HOST"
  # Cilium's LB IPAM only reads the pin on a LoadBalancer Service. On NodePort/ClusterIP it
  # is inert, so it is left out rather than rendered and quietly ignored - the same class of
  # dead annotation that costs an hour when the symptom is only "it does not resolve".
  if [ -n "$FLOCI_LB_IP" ]; then
    if [ "$FLOCI_SERVICE_TYPE" = LoadBalancer ]; then
      FLOCI_SERVICE_ANNOTATIONS="$FLOCI_SERVICE_ANNOTATIONS
    io.cilium/lb-ipam-ips: $FLOCI_LB_IP"
    else
      warn "ignored FLOCI_LB_IP=$FLOCI_LB_IP: only a LoadBalancer Service is given an address, this one is $FLOCI_SERVICE_TYPE"
    fi
  fi
  export FLOCI_SERVICE_ANNOTATIONS

  FLOCI_VALUES_FILE="${FLOCI_VALUES_FILE:-$VALUES_DIR/floci-values.yaml}"
  render_template "$REPO_DIR/floci/values.yaml" "$FLOCI_VALUES_FILE" "$FLOCI_VARS"
  render_floci_generated_file floci/backend-s3.tf.tmpl "$FLOCI_BACKEND_TF_FILE"
  render_floci_generated_file floci/terraform.tfvars.tmpl "$FLOCI_TFVARS_FILE"

  if [ "$DRY" = 1 ]; then
    printf '   [dry] helm upgrade --install %s %s/charts/floci -n %s --create-namespace -f %s\n' \
      "$FLOCI_RELEASE" "$FLOCI_CHART_CACHE" "$FLOCI_NAMESPACE" "$FLOCI_VALUES_FILE"
    floci_seed_tf_backend
    ensure_floci_console
    return 0
  fi
  need helm
  need kubectl
  helm upgrade --install "$FLOCI_RELEASE" "$FLOCI_CHART_CACHE/charts/floci" \
    --namespace "$FLOCI_NAMESPACE" --create-namespace \
    --wait --timeout 5m -f "$FLOCI_VALUES_FILE" \
    || die "helm upgrade --install $FLOCI_RELEASE failed (--wait also waits for the LoadBalancer address): kubectl -n $FLOCI_NAMESPACE describe svc $FLOCI_RELEASE; kubectl -n $FLOCI_NAMESPACE describe pods -l app.kubernetes.io/name=floci; helm -n $FLOCI_NAMESPACE history $FLOCI_RELEASE"
  log "Floci deployed: image $FLOCI_IMAGE:$FLOCI_IMAGE_VERSION${FLOCI_IMAGE_VARIANT:+-$FLOCI_IMAGE_VARIANT}, $FLOCI_URL"
  floci_seed_tf_backend
  ensure_floci_console
}

# `terraform init` with the S3+DynamoDB state backend fails until the state bucket and the
# lock table exist (upstream says the same: docs/getting-started/terraform.md), so create
# them once. Best effort: existing objects, a disabled S3/DynamoDB or an image without the
# aws CLI all only log.
floci_seed_tf_backend() {
  [ "$FLOCI_SEED_TF_BACKEND" = true ] || return 0
  if [ -z "$FLOCI_IMAGE_VARIANT" ]; then
    warn "FLOCI_SEED_TF_BACKEND needs the aws CLI inside the pod: set FLOCI_IMAGE_VARIANT=compat"
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    printf '   [dry] kubectl -n %s exec <floci> -- aws s3api create-bucket %s + dynamodb create-table %s\n' \
      "$FLOCI_NAMESPACE" "$FLOCI_TF_STATE_BUCKET" "$FLOCI_TF_LOCK_TABLE"
    return 0
  fi
  local pod
  pod="$(kubectl -n "$FLOCI_NAMESPACE" get pods -l app.kubernetes.io/name=floci \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
  [ -n "$pod" ] || { warn "no Floci pod in $FLOCI_NAMESPACE, not seeding the Terraform backend"; return 0; }
  # The AWS CLI refuses to sign a request without credentials and Floci accepts any
  # non-empty secret, but the key's 12 digits ARE the account the objects live in, so it
  # has to be FLOCI_DEFAULT_ACCOUNT_ID - the same account the chart configures. Talking to
  # 127.0.0.1 keeps the seeding independent of the Service and the DNS record, and the port
  # is the container's (4566, which the chart hardcodes), never FLOCI_PORT: that one is the
  # Service's, so with FLOCI_PORT=80 this would connect to nothing.
  local -a aws=(env "AWS_ACCESS_KEY_ID=$FLOCI_DEFAULT_ACCOUNT_ID" AWS_SECRET_ACCESS_KEY=test
    "AWS_DEFAULT_REGION=$FLOCI_DEFAULT_REGION" "AWS_ENDPOINT_URL=http://127.0.0.1:$FLOCI_CONTAINER_PORT")
  floci_aws() { kubectl -n "$FLOCI_NAMESPACE" exec "$pod" -- "${aws[@]}" aws "$@"; }

  if floci_aws s3api head-bucket --bucket "$FLOCI_TF_STATE_BUCKET" >/dev/null 2>&1; then
    log "Terraform backend: bucket $FLOCI_TF_STATE_BUCKET exists"
  elif floci_aws s3api create-bucket --bucket "$FLOCI_TF_STATE_BUCKET" >/dev/null 2>&1; then
    log "Terraform backend: created bucket $FLOCI_TF_STATE_BUCKET"
  else
    warn "Terraform backend: no state bucket. Create it: kubectl -n $FLOCI_NAMESPACE exec $pod -- aws s3api create-bucket --bucket $FLOCI_TF_STATE_BUCKET"
  fi

  if floci_aws dynamodb describe-table --table-name "$FLOCI_TF_LOCK_TABLE" >/dev/null 2>&1; then
    log "Terraform backend: lock table $FLOCI_TF_LOCK_TABLE exists"
  elif floci_aws dynamodb create-table --table-name "$FLOCI_TF_LOCK_TABLE" \
         --attribute-definitions AttributeName=LockID,AttributeType=S \
         --key-schema AttributeName=LockID,KeyType=HASH \
         --billing-mode PAY_PER_REQUEST >/dev/null 2>&1; then
    log "Terraform backend: created lock table $FLOCI_TF_LOCK_TABLE"
  else
    warn "Terraform backend: no lock table. Create it: kubectl -n $FLOCI_NAMESPACE exec $pod -- aws dynamodb create-table --table-name $FLOCI_TF_LOCK_TABLE --attribute-definitions AttributeName=LockID,AttributeType=S --key-schema AttributeName=LockID,KeyType=HASH --billing-mode PAY_PER_REQUEST"
  fi
}

# The console as a pod (FLOCI_CONSOLE_*). Two manifests, because the address a browser types
# decides how it is exposed: with phase 25 it is an https route behind a Gateway, without it a
# LoadBalancer Service of its own.
ensure_floci_console() {
  [ "$FLOCI_CONSOLE_ENABLED" = true ] || return 0

  # Decided before anything is rendered: EDGE_TLS_ENABLED=true without phase 25 having run means
  # there is no Issuer to sign a Certificate, and shipping a manifest that cannot apply is worse
  # than serving the console over plain http and saying so.
  local tls=false
  if edge_tls_ready; then
    tls=true
  elif [ "$EDGE_TLS_ENABLED" = true ] && [ "$DRY" != 1 ]; then
    warn "EDGE_TLS_ENABLED=true but cert-manager and ClusterIssuer $EDGE_TLS_ISSUER are not both there: the console stays plain HTTP on its own LoadBalancer. Run sudo ./bootstrap.sh --phase=25 for https."
  fi

  # A TLS-routed console must be a ClusterIP *without* a hostname annotation: the Gateway's
  # HTTPRoute is the source ExternalDNS reads (dns/externaldns-values.yaml has both
  # gateway-httproute and service), and an annotation on a ClusterIP Service would publish its
  # cluster-internal 10.43.x.x as the A record, which is the kind of breakage that looks like a
  # dead console but is really a DNS record pointing at nothing routable.
  FLOCI_CONSOLE_SERVICE_TYPE=LoadBalancer
  FLOCI_CONSOLE_SERVICE_ANNOTATIONS="    external-dns.alpha.kubernetes.io/hostname: $FLOCI_CONSOLE_HOST"
  if [ -n "$FLOCI_CONSOLE_LB_IP" ]; then
    FLOCI_CONSOLE_SERVICE_ANNOTATIONS="$FLOCI_CONSOLE_SERVICE_ANNOTATIONS
    io.cilium/lb-ipam-ips: $FLOCI_CONSOLE_LB_IP"
  fi
  if [ "$tls" = true ]; then
    FLOCI_CONSOLE_SERVICE_TYPE=ClusterIP
    FLOCI_CONSOLE_SERVICE_ANNOTATIONS=""
  fi
  export FLOCI_CONSOLE_SERVICE_TYPE FLOCI_CONSOLE_SERVICE_ANNOTATIONS

  local manifest="$VALUES_DIR/floci-console.yaml" tls_manifest="$VALUES_DIR/floci-console-tls.yaml"
  render_template "$REPO_DIR/floci/console.yaml" "$manifest" "$FLOCI_CONSOLE_VARS"
  if [ "$tls" = true ]; then
    render_template "$REPO_DIR/floci/console-tls.yaml" "$tls_manifest" "$FLOCI_CONSOLE_VARS"
  fi

  if [ "$DRY" = 1 ]; then
    printf '   [dry] kubectl apply -f %s%s\n' "$manifest" \
      "$([ "$tls" = true ] && printf ' %s (Certificate + Gateway + HTTPRoute)' "$tls_manifest")"
    return 0
  fi
  need kubectl

  kubectl apply -f "$manifest" \
    || die "kubectl apply -f $manifest failed: kubectl -n $FLOCI_NAMESPACE describe quota; kubectl describe -n $FLOCI_NAMESPACE pod -l app.kubernetes.io/name=$FLOCI_CONSOLE_NAME"
  wait_deployment "$FLOCI_NAMESPACE" "$FLOCI_CONSOLE_NAME" 5m
  if [ "$tls" = true ]; then
    kubectl apply -f "$tls_manifest" \
      || die "kubectl apply -f $tls_manifest failed: kubectl -n $FLOCI_NAMESPACE describe gateway,httproute,certificate -l app.kubernetes.io/name=$FLOCI_CONSOLE_NAME"
    # An unready Certificate is the failure worth naming here: the Gateway answers TLS with no
    # certificate (or the old one) and the browser's message says nothing about cert-manager.
    kubectl -n "$FLOCI_NAMESPACE" wait --for=condition=Ready "certificate/$FLOCI_CONSOLE_NAME" --timeout=3m \
      || warn "certificate $FLOCI_CONSOLE_NAME did not become Ready: kubectl -n $FLOCI_NAMESPACE describe certificate $FLOCI_CONSOLE_NAME; kubectl -n $CERT_MANAGER_NAMESPACE logs deploy/cert-manager-webhook"
  fi

  [ "$tls" = true ] && FLOCI_CONSOLE_SCHEME=https
  FLOCI_CONSOLE_URL="$FLOCI_CONSOLE_SCHEME://$FLOCI_CONSOLE_HOST"
  local addr=""
  if [ "$tls" = true ]; then
    addr="$(kubectl -n "$FLOCI_NAMESPACE" get gateway "$FLOCI_CONSOLE_NAME" \
      -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)"
  else
    addr="$(kubectl -n "$FLOCI_NAMESPACE" get svc "$FLOCI_CONSOLE_NAME" \
      -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)"
  fi
  log "Floci console: $FLOCI_CONSOLE_URL${addr:+ ($addr)}"
  # Upstream's own entry point cannot work in-cluster (it asks for a Docker daemon), so send
  # people to the console directly instead of letting them find the exception in a browser.
  printf '   Do not use %s/_floci/ui: that path asks Floci to start the console with Docker, which\n' "$FLOCI_URL"
  printf '   it cannot from inside a pod. Open %s\n' "$FLOCI_CONSOLE_URL"
}

# helm 3 workaround for the vendored dev_dependencies.sh (see GITLAB_HELM_GIT_FIX).
# Every check before the install is read-only, so a healthy or already-patched setup
# never touches helm, and helm 4 (which knows --verify) is left alone entirely.
ensure_helm_git_plugin() {
  [ "$GITLAB_HELM_GIT_FIX" = "true" ] || return 0
  local vendored="$CHART_CACHE_DIR/scripts/ci/lib/garage.sh"
  [ -f "$vendored" ] || return 0
  grep -q -- '--verify' "$vendored" || return 0
  case "$(helm version --template '{{.Version}}' 2>/dev/null)" in
    v3*) ;;
    *)   return 0 ;;
  esac
  # The same guard the vendored script uses: with the plugin present it skips its
  # own (failing) install, which is the whole point of getting there first.
  helm plugin ls 2>/dev/null | grep -q helm-git && return 0
  log "  installing the helm-git plugin (phase 30's Garage step needs it, and asks for it with a helm-4-only flag)"
  run_cmd "helm plugin install '$GITLAB_HELM_GIT_PLUGIN_URL'" \
    || warn "helm-git install failed: Garage needs it. By hand: helm plugin install $GITLAB_HELM_GIT_PLUGIN_URL"
}

p30_external_deps() {
  log "30 external-deps: GitLab chart cache + CloudNativePG + Valkey + Garage"
  helm_repo_add gitlab https://charts.gitlab.io
  run_cmd "helm repo update"
  if [ -d "$CHART_CACHE_DIR" ]; then
    log "  chart cache exists: $CHART_CACHE_DIR"
  else
    run_cmd "git clone --depth 1 --branch '$GITLAB_CHART_REF' --filter=blob:none '$GITLAB_CHART_REPO' '$CHART_CACHE_DIR'"
    # Same reason as phase 45's chart cache: a cache a root run created has to stay writable
    # for the user who ran sudo.
    if [ "$DRY" != 1 ] && [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
      chown -R "$SUDO_USER" "$CHART_CACHE_DIR" 2>/dev/null || true
    fi
  fi

  if [ -f "$DEP_VALUES_FILE" ]; then
    log "  external dependency values already present: $DEP_VALUES_FILE"
  else
    ensure_helm_git_plugin
    run_cmd "NAMESPACE='$GITLAB_NAMESPACE' bash '$CHART_CACHE_DIR/scripts/dev_dependencies.sh' setup"
  fi
}

# Decide whether this install serves https, and put the pieces a TLS install needs in place
# before the chart is rendered: the leaf the Gateway will reference, and the CA the Runner will
# hand its job pods. Both have to exist first - a Gateway with an unresolvable certificateRef
# stays not-Programmed, and a Runner whose certs Secret is missing fails to start.
#
# GITLAB_TLS=auto follows the cluster: https as soon as phase 25's ClusterIssuer can sign, http
# before that, so a fresh machine's first `--phase=40` is not blocked on a phase that needs a
# password. After phase 25, rerunning phase 40 flips the install to https by itself.
gitlab_tls_setup() {
  local tls=false
  case "$GITLAB_TLS" in
    true)
      edge_tls_ready || die "GITLAB_TLS=true but no ClusterIssuer $EDGE_TLS_ISSUER to sign from: run sudo ./bootstrap.sh --phase=25 first"
      tls=true ;;
    false) tls=false ;;
    auto)
      if edge_tls_ready; then
        tls=true
      elif [ "$DRY" != 1 ]; then
        warn "GITLAB_TLS=auto and no ClusterIssuer $EDGE_TLS_ISSUER to sign from: GitLab serves plain http. Run sudo ./bootstrap.sh --phase=25, then this phase again, for https."
      fi ;;
    *)  die "GITLAB_TLS=$GITLAB_TLS is not true, false or auto" ;;
  esac

  # The values file is rendered from these, so they are set before render_template, not after.
  gitlab_tls_apply "$tls"

  [ "$tls" = true ] || return 0

  edge_tls_ensure_certificate "$GITLAB_NAMESPACE" "$GITLAB_TLS_CERTIFICATE" "$GITLAB_TLS_SECRET" \
    "$GITLAB_HOST" "$GITLAB_HOST" "$REGISTRY_HOST"
  edge_tls_runner_ca_secret
}

# The Runner's trust in a self-signed GitLab, as the Secret its chart wants.
#
# The key names are not cosmetic, and this one Secret serves two readers:
#
#  * `<gitlab host>.crt` - the Runner looks up the host it is about to talk to in
#    its certs directory, so naming the key after the host is what makes
#    gitlab-runner accept the certificate, and the helper containers that perform
#    `git clone` and the artifact upload get the same CA from it.
#    See https://docs.gitlab.com/runner/install/kubernetes.html#providing-a-custom-certificate-for-accessing-gitlab
#  * `ca.crt` - mounted at `/etc/docker/certs.d/<registry>/` in every job pod (see
#    gitlab/local-values.yaml), which is the only path the `docker:dind` daemon
#    consults before pushing a built image. It wants the generic file name.
#  * `<registry host>.crt` - the same host, named, so anything else that follows
#    the Runner's per-host convention finds it too.
edge_tls_runner_ca_secret() {
  local ca
  if [ "$DRY" = 1 ]; then
    printf '   [dry] Secret %s/%s, keys %s.crt + %s.crt + ca.crt = the CA from %s/%s (gitlab-runner certsSecretName)\n' \
      "$GITLAB_NAMESPACE" "$GITLAB_RUNNER_CA_SECRET" "$GITLAB_HOST" "$REGISTRY_HOST" \
      "$CERT_MANAGER_NAMESPACE" "$EDGE_TLS_CA_SECRET"
    return 0
  fi
  ca="$(edge_tls_ca_pem)"
  [ -n "$ca" ] || die "could not read the CA from secret $CERT_MANAGER_NAMESPACE/$EDGE_TLS_CA_SECRET; run sudo ./bootstrap.sh --phase=25"
  printf '%s\n' "$ca" \
    | kubectl -n "$GITLAB_NAMESPACE" create secret generic "$GITLAB_RUNNER_CA_SECRET" \
        --from-file="$GITLAB_HOST.crt=/dev/stdin" \
        --from-file="$REGISTRY_HOST.crt=/dev/stdin" \
        --from-file=ca.crt=/dev/stdin \
        --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  printf '   CA for the Runner: secret %s/%s, keys %s.crt + %s.crt + ca.crt\n' \
    "$GITLAB_NAMESPACE" "$GITLAB_RUNNER_CA_SECRET" "$GITLAB_HOST" "$REGISTRY_HOST"
}

p40_gitlab() {
  log "40 gitlab: install GitLab chart with local Gateway API values (https when the edge CA exists)"
  helm_repo_add gitlab https://charts.gitlab.io
  run_cmd "helm repo update"
  if [ ! -f "$DEP_VALUES_FILE" ]; then
    [ "$DRY" = 1 ] || die "missing external dependency values: $DEP_VALUES_FILE; run phase 30"
    printf '   [dry] would require external dependency values from phase 30: %s\n' "$DEP_VALUES_FILE"
  fi

  if [ "$DRY" = 1 ]; then
    # No namespace exists to hold the Certificate/Secret, so this only shows what it would do.
    gitlab_tls_setup
  else
    kubectl create namespace "$GITLAB_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    gitlab_tls_setup
  fi

  render_template "$REPO_DIR/gitlab/local-values.yaml" "$LOCAL_VALUES_FILE" "$VALUES_VARS"
  if [ "$DRY" = 1 ]; then
    printf '   [dry] helm upgrade --install gitlab %s --namespace %s\n' "$GITLAB_CHART" "$GITLAB_NAMESPACE"
    return 0
  fi

  run_cmd "'$REPO_DIR/scripts/install-gitlab-gateway-crds.sh'"
  # An interrupted upgrade (Ctrl-C, a closed shell, a --wait that timed out) leaves the release in
  # pending-*, and helm's only complaint next time is "another operation is in progress". The
  # rollback is safe: it returns the release to the last finished revision, and this upgrade
  # re-applies everything from the values files a few seconds later.
  local state
  state="$(helm -n "$GITLAB_NAMESPACE" status gitlab -o json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["info"]["status"])' 2>/dev/null || true)"
  case "$state" in
    pending-*) die "the gitlab release is in state '$state': an earlier upgrade did not finish. Fix: helm -n $GITLAB_NAMESPACE rollback gitlab (then rerun this phase; add --revision=4 to name the last good one)" ;;
  esac

  helm upgrade --install gitlab "$GITLAB_CHART" \
    --namespace "$GITLAB_NAMESPACE" \
    --version "$GITLAB_CHART_VERSION" \
    --values "$DEP_VALUES_FILE" \
    --values "$LOCAL_VALUES_FILE" \
    --skip-crds \
    --timeout 60m \
    --wait

  kubectl -n "$GITLAB_NAMESPACE" get deploy,svc,pods || true
  wait_gitlab
  # After the install, because this is the point where the transport is known: the host's
  # containerd has to mirror the registry over the scheme the Gateway really has, and a TLS one
  # needs the CA in tls.ca_file.
  gitlab_urls_refresh
  apply_host_registry || true
}

p45_floci() {
  log "45 floci: local AWS endpoint for Terraform/OpenTofu (opt-in)"
  if [ "$FLOCI_ENABLED" != true ]; then
    [ "$DRY" = 1 ] && printf '   [dry] FLOCI_ENABLED=%s -> skip Floci\n' "$FLOCI_ENABLED"
    return 0
  fi
  [ "$DRY" != 1 ] && { need git; need helm; need kubectl; }
  # Helm would accept a non-numeric port and the API server would reject the Service later,
  # after the release exists, so check it here.
  case "$FLOCI_PORT" in
    ''|*[!0-9]*) die "FLOCI_PORT=$FLOCI_PORT is not a port number" ;;
  esac
  # A privileged port is only reachable as "no port typed by the client" through a
  # LoadBalancer: NodePort hands the client a node port chosen from 30000-32767 and
  # ClusterIP answers outside the cluster not at all, so the port-less URL in FLOCI_URL
  # would be a URL nothing listens on. Warn rather than die: the in-cluster port is still
  # a real port, and this is a working configuration with a different address.
  if [ "$FLOCI_PORT" -lt 1024 ] && [ "$FLOCI_SERVICE_TYPE" != LoadBalancer ]; then
    warn "FLOCI_PORT=$FLOCI_PORT with FLOCI_SERVICE_TYPE=$FLOCI_SERVICE_TYPE: nothing answers on $FLOCI_URL. A URL without a port needs FLOCI_SERVICE_TYPE=LoadBalancer; on NodePort the client types a node port from 30000-32767, and ClusterIP answers in the cluster only."
  fi
  # Something has to announce the address or the Service stays Pending forever and the
  # only hint is helm's "wa waited for load balancer". That is Cilium's L2 pool from
  # phase 15; without Cilium, k3s ServiceLB answers on the node IP instead.
  if [ "$FLOCI_SERVICE_TYPE" = LoadBalancer ]; then
    local pools
    pools="$(timeout 20 kubectl get ciliumloadbalancerippools.cilium.io -o name 2>/dev/null || true)"
    if [ -z "$pools" ] && [ "$K3S_CNI" = cilium ]; then
      if [ "$DRY" = 1 ]; then
        printf '   [dry] no Cilium L2 pool -> set FLOCI_LB_IP=%s or FLOCI_SERVICE_TYPE=NodePort\n' "$NODE_IP"
      else
        warn "Cilium is the CNI but no LoadBalancer IP pool is announced, so a LoadBalancer Service would never get an address."
        die "Set FLOCI_LB_IP=$NODE_IP to let k3s ServiceLB answer on the node IP, or FLOCI_SERVICE_TYPE=NodePort/ClusterIP, or CILIUM_L2_ENABLED=true"
      fi
    fi
  fi
  ensure_floci
  if [ "$DRY" = 1 ]; then
    # Nothing was allocated in a dry run, so this only prints what it would pin, and only for
    # names whose address already exists (the cluster's, or the hosts file's).
    apply_root_dns
    return 0
  fi
  local addr
  addr="$(kubectl -n "$FLOCI_NAMESPACE" get svc -l app.kubernetes.io/name=floci \
    -o jsonpath='{.items[0].status.loadBalancer.ingress[0].ip}' 2>/dev/null)"
  log "Floci is up: $FLOCI_URL${addr:+ (LoadBalancer $addr)}"
  # Nothing to export for Terraform: phase 45 rendered the address into the example root
  # (terraform.tfvars for the provider, backend_s3.tf for its own state). The export below is
  # only for the aws CLI and other SDK clients, which have no rendered file to read.
  local root="$FLOCI_BACKEND_TF_FILE"
  case "$root" in /*) ;; *) root="$REPO_DIR/$root" ;; esac
  printf '   Terraform/OpenTofu: cd %s && terraform init && terraform plan\n' "$(dirname "$root")"
  printf '   (rendered: %s for var.floci_endpoint, %s for its state: bucket %s, table %s)\n' \
    "$FLOCI_TFVARS_FILE" "$FLOCI_BACKEND_TF_FILE" "$FLOCI_TF_STATE_BUCKET" "$FLOCI_TF_LOCK_TABLE"
  printf '   aws CLI / SDKs:     export AWS_ENDPOINT_URL=%s\n' "$FLOCI_URL"
  # `&&` here would leave phase 45 with the console-disabled exit status, and `set -e` in the
  # phase loop reads that as a failed phase.
  if [ "$FLOCI_CONSOLE_ENABLED" = true ]; then
    printf '   Web console:        %s\n' "$FLOCI_CONSOLE_URL"
  fi
  # Two more names now live in this zone, and a browser will not learn them from ExternalDNS
  # alone: Chromium's resolver skips the systemd-resolved routing domain and asks a public DoH
  # provider, which has never heard of it. The hosts file is read by both paths, so pin them
  # with the addresses this phase just allocated. A failure here is a warning with a command to
  # run, not a failed phase: the cluster is complete either way.
  apply_root_dns || true
  return 0
}

p50_project() {
  log "50 project: ensure $PROJECT_NAMESPACE/$PROJECT_NAME, Auto DevOps off, GIT_PUSH_TOKEN variable"
  if [ "$DRY" = 1 ]; then
    printf '   [dry] wait for GitLab, create project/group if needed, create GIT_PUSH_TOKEN variable\n'
    return 0
  fi
  wait_gitlab
  [ -n "$ADMIN_PAT" ] || mkpat

  local encoded nid nkind ns_json pid resp expires token_args token tmp
  encoded="${PROJECT_NAMESPACE//\//%2F}"

  # Lookup by encoded path (/projects/ns%2Fname) is unreliable: the proxy chain
  # normalizes %2F back to / before GitLab matches, so an existing project
  # comes back not-found. Resolve the namespace instead and match the project
  # inside its project list (the namespace path for a flat namespace carries
  # no slash, so it is not affected).
  namespace_lookup() {
    ns_json="$(api GET "/namespaces/$encoded")"
    nid="$(jq -r '.id // empty' <<<"$ns_json")"
    nkind="$(jq -r '.kind // empty' <<<"$ns_json")"
    if [ -z "$nid" ]; then
      api POST /groups -d "name=${PROJECT_NAMESPACE##*/}&path=${PROJECT_NAMESPACE##*/}&visibility=private" >/dev/null
      ns_json="$(api GET "/namespaces/$encoded")"
      nid="$(jq -r '.id // empty' <<<"$ns_json")"
      nkind="$(jq -r '.kind // empty' <<<"$ns_json")"
    fi
    # Last resort: the admin's user namespace.
    [ -n "$nid" ] || { nid="$(api GET "/users?username=$GITLAB_ADMIN_USER" | jq -r '.[0].id')"; nkind="user"; }
  }
  namespace_project_id() {
    api GET "/${nkind:-group}s/$nid/projects?search=$PROJECT_NAME&per_page=100" 2>/dev/null |
      jq -r --arg p "$PROJECT_NAMESPACE/$PROJECT_NAME" '.[] | select(.path_with_namespace == $p) | .id' 2>/dev/null |
      head -1
  }

  namespace_lookup
  pid="$(namespace_project_id || true)"
  if [ -n "$pid" ]; then
    log "  project exists id=$pid - skip create"
  else
    resp="$(api POST /projects -d "name=$PROJECT_NAME&path=$PROJECT_NAME&namespace_id=$nid&visibility=private&default_branch=$GIT_BRANCH")"
    pid="$(jq -r '.id // empty' <<<"$resp" 2>/dev/null)"
    if [ -z "$pid" ]; then
      # 400 "has already been taken": it exists but the listing missed it; re-check.
      pid="$(namespace_project_id || true)"
      [ -n "$pid" ] || die "project create failed: $(jq -c '.message // .' <<<"$resp" 2>/dev/null || printf '%s' "$resp")"
      log "  project already existed id=$pid - skip create"
    else
      log "  created project id=$pid"
    fi
  fi

  api PUT "/projects/$pid" -d "auto_devops_enabled=false" >/dev/null || true
  printf '%s\n' "$pid" > "$REPO_DIR/.bootstrap-pid"

  if [ -n "$(api GET "/projects/$pid/variables/GIT_PUSH_TOKEN" | jq -r '.key // empty')" ]; then
    log "  GIT_PUSH_TOKEN var already set - skip"
  elif [ "$DRY" = 1 ]; then
    printf '   [dry] create project access token + GIT_PUSH_TOKEN var\n'
  else
    expires="$(date -d '+1 year' +%F 2>/dev/null || true)"
    token_args="name=$CI_PUSH_TOKEN_NAME&scopes[]=write_repository&access_level=40"
    [ -n "$expires" ] && token_args+="&expires_at=$expires"
    token="$(api POST "/projects/$pid/access_tokens" -d "$token_args" | jq -r '.token // empty')"
    [ -n "$token" ] || die "project token create failed"
    tmp="$(mktemp)"
    printf 'key=GIT_PUSH_TOKEN\nvalue=%s\nmasked=true\nprotected=false\nvariable_type=env_var\n' "$token" > "$tmp"
    edge_curl -sS -X POST \
      -H "PRIVATE-TOKEN: $ADMIN_PAT" \
      --data-urlencode "key=GIT_PUSH_TOKEN" \
      --data-urlencode "value=$token" \
      --data-urlencode "masked=true" \
      --data-urlencode "protected=false" \
      --data-urlencode "variable_type=env_var" \
      "${GITLAB_URL}/api/v4/projects/${pid}/variables" >/dev/null
    rm -f "$tmp"
    log "  GIT_PUSH_TOKEN var created"
  fi
}

p60_secrets() {
  log "60 secrets: age key, Flux git auth, registry pull secret"
  # Not a bare `need age`: this is the one prerequisite no package pulls in, and the
  # error surfaced as three letters with no hint that one apt package provides both
  # binaries the phase uses (`age` to read, `age-keygen` to mint).
  command -v age >/dev/null 2>&1 \
    || die "missing dependency: age (Linux: sudo apt install age || sudo dnf install age; macOS: brew install age). It ships age-keygen too, and sops needs the same key file."
  log "  age key: $AGE_KEY_PATH"
  if [ ! -s "$AGE_KEY_PATH" ]; then
    run_cmd "mkdir -p \"$(dirname '$AGE_KEY_PATH')\" && age-keygen -o '$AGE_KEY_PATH' 2>/dev/null && chmod 600 '$AGE_KEY_PATH'"
    warn "generated or would generate NEW age key at $AGE_KEY_PATH - back it up"
  fi
  # A key minted by root in the operator's home is mode 0600 and root-owned, so their
  # own sops cannot read it; hand it back. Keys that are already owned are left alone.
  if [ "$DRY" != 1 ] && [ -f "$AGE_KEY_PATH" ] && [ "$(id -u)" = 0 ] &&
     [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] &&
     [ "$(stat -c '%U' "$AGE_KEY_PATH" 2>/dev/null)" = root ]; then
    run_cmd "chown '$SUDO_USER' '$AGE_KEY_PATH' && chmod 600 '$AGE_KEY_PATH'" \
      && log "  chowned $AGE_KEY_PATH to $SUDO_USER so your local sops can read it"
  fi
  [ "$DRY" = 1 ] && return 0

  local pid dt username token ns
  kubectl create namespace "$FLUX_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl create namespace "$APP_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n "$FLUX_NAMESPACE" get secret sops-age >/dev/null 2>&1 \
    || kubectl -n "$FLUX_NAMESPACE" create secret generic sops-age --from-file=age.agekey="$AGE_KEY_PATH"

  pid="$(cat "$REPO_DIR/.bootstrap-pid" 2>/dev/null || echo)"
  [ -n "$pid" ] || die "no project id (.bootstrap-pid); run phase 50 first"

  if ! kubectl -n "$FLUX_NAMESPACE" get secret flux-git-auth >/dev/null 2>&1; then
    [ -n "$ADMIN_PAT" ] || mkpat
    dt="$(api POST "/projects/$pid/deploy_tokens" -d "name=$DEPLOY_TOKEN_NAME&scopes[]=read_repository")"
    username="$(jq -r '.username // empty' <<<"$dt")"
    token="$(jq -r '.token // empty' <<<"$dt")"
    [ -n "$username" ] && [ -n "$token" ] || die "deploy token create failed"
    kubectl -n "$FLUX_NAMESPACE" create secret generic flux-git-auth \
      --from-literal=username="$username" \
      --from-literal=password="$token"
    log "  created flux-git-auth secret"
  fi

  # Every namespace that schedules a pod pulling from $REGISTRY_HOST needs the
  # docker-registry Secret: namespaces are not a hierarchy, so a Secret in one is
  # invisible in another. Defaults to the two this script itself creates; add an
  # app namespace (the GitOps tree's) here when it lives somewhere else.
  local pull_ns="$IMAGE_PULL_SECRET_NAMESPACES"
  [ -n "$pull_ns" ] || pull_ns="$APP_NAMESPACE $GITLAB_NAMESPACE"

  local ns missing="" donor=""
  for ns in $pull_ns; do
    kubectl -n "$ns" get secret "$IMAGE_PULL_SECRET_NAME" >/dev/null 2>&1 || missing="$missing $ns"
  done
  # A namespace that already has the Secret is the source for the ones that do
  # not. Minting a second deploy token would work, but then two tokens rotate on
  # different schedules and the symptom of the stale one is an ImagePullBackoff.
  for ns in $pull_ns; do
    kubectl -n "$ns" get secret "$IMAGE_PULL_SECRET_NAME" >/dev/null 2>&1 && { donor="$ns"; break; }
  done

  if [ -n "$missing" ]; then
    if [ -n "$donor" ]; then
      for ns in $missing; do
        kubectl get namespace "$ns" >/dev/null 2>&1 \
          || kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
        kubectl -n "$donor" get secret "$IMAGE_PULL_SECRET_NAME" -o json |
          jq --arg ns "$ns" 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
                                .metadata.managedFields, .metadata.ownerReferences, .metadata.annotations,
                                .status) | .metadata.namespace = $ns' |
          kubectl apply -f - >/dev/null
      done
      log "  copied $IMAGE_PULL_SECRET_NAME from $donor to:$missing"
    else
      [ -n "$ADMIN_PAT" ] || mkpat
      dt="$(api POST "/projects/$pid/deploy_tokens" -d "name=$REGISTRY_DEPLOY_TOKEN_NAME&scopes[]=read_registry")"
      username="$(jq -r '.username // empty' <<<"$dt")"
      token="$(jq -r '.token // empty' <<<"$dt")"
      [ -n "$username" ] && [ -n "$token" ] || die "registry deploy token create failed"
      for ns in $missing; do
        kubectl get namespace "$ns" >/dev/null 2>&1 \
          || kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
        kubectl -n "$ns" create secret docker-registry "$IMAGE_PULL_SECRET_NAME" \
          --docker-server="$REGISTRY_HOST" \
          --docker-username="$username" \
          --docker-password="$token" \
          --dry-run=client -o yaml | kubectl apply -f - >/dev/null
      done
      log "  created $IMAGE_PULL_SECRET_NAME secret in:$missing"
    fi
  fi
}

# Helm refuses to install over an object it does not own, and the only hint is
#   rendered manifests contain a resource that already exists: ... is missing of
#   the annotation key "meta.helm.sh/release-name"
# `flux install` writes exactly those objects with exactly those names, so a
# cluster that once ran the CLI cannot take the chart without the takeover:
# declaring the ownership helm looks for, after which the upgrade rewrites each
# object to the chart's version. That includes the CRDs, which is the point - the
# chart renders them as templates, so a version bump updates the schemas too,
# unlike `flux install`, whose CRDs are applied once and then left alone.
flux_chart_adopt_cli_install() {
  helm -n "$FLUX_NAMESPACE" status "$FLUX_RELEASE_NAME" >/dev/null 2>&1 && return 0
  local o crd n=0
  for o in $(kubectl -n "$FLUX_NAMESPACE" get deploy,sa,svc,netpol,job \
               -l app.kubernetes.io/part-of=flux -o name 2>/dev/null || true); do
    kubectl -n "$FLUX_NAMESPACE" annotate "$o" \
        "meta.helm.sh/release-name=$FLUX_RELEASE_NAME" \
        "meta.helm.sh/release-namespace=$FLUX_NAMESPACE" --overwrite >/dev/null 2>&1 &&
      kubectl -n "$FLUX_NAMESPACE" label "$o" app.kubernetes.io/managed-by=Helm --overwrite >/dev/null 2>&1 &&
      n=$((n + 1))
  done
  # The CRDs are cluster-scoped and carry the same part-of label.
  for crd in $(kubectl get crd -l app.kubernetes.io/part-of=flux -o name 2>/dev/null || true); do
    kubectl annotate "$crd" "meta.helm.sh/release-name=$FLUX_RELEASE_NAME" \
        "meta.helm.sh/release-namespace=$FLUX_NAMESPACE" --overwrite >/dev/null 2>&1 &&
      kubectl label "$crd" app.kubernetes.io/managed-by=Helm --overwrite >/dev/null 2>&1 &&
      n=$((n + 1))
  done
  [ "$n" = 0 ] || log "  adopted $n object(s) left by the Flux CLI into release $FLUX_RELEASE_NAME"
}

# The CA as a PEM file, for the `--from-file=` flags. Non-zero when there is no CA,
# which is normal for a plain-http GitLab and needs no trust anywhere.
edge_ca_to_file() {
  local pem
  pem="$(edge_tls_ca_pem || true)"
  [ -n "$pem" ] || return 1
  printf '%s\n' "$pem" > "$1"
}

# The ImageRepository's `certSecretRef` reads the CA from the key `caFile`, and the
# Secret phase 25 wrote is a tls.crt/tls.key pair, which no Flux source reads. So
# the CA is repackaged next to the controllers. Re-applying is what rotates it: a
# renewed CA lands here on the next phase 70 run.
#
# A GitRepository takes the CA differently - it has no certSecretRef at all, only
# `secretRef`, and the CA rides inside that same auth Secret as `ca.crt` (see
# flux_gitops_auth). Writing `certSecretRef` on a GitRepository is refused by the
# API with `strict decoding error: unknown field "spec.certSecretRef"`, so the two
# kinds must not be templated from one block.
flux_edge_ca_secret() {
  local f
  f="$(mktemp)"
  if ! edge_ca_to_file "$f"; then
    rm -f "$f"
    warn "no internal CA found: sources of an https GitLab will fail to verify it. Run phase 25, then 70."
    return 0
  fi
  kubectl -n "$FLUX_NAMESPACE" create secret generic "$EDGE_CA_SECRET_NAME" \
    --from-file=caFile="$f" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  rm -f "$f"
  log "  $EDGE_CA_SECRET_NAME (key caFile, for certSecretRef) in $FLUX_NAMESPACE"
}

# A GitRepository has no certSecretRef: over https it reads the CA from the `ca.crt`
# key of the very same secretRef that carries the credentials, so credentials and
# trust ride in one Secret. Written with `create secret generic | apply` rather than
# a YAML heredoc so a token containing a quote or a newline cannot break the parse.
flux_gitops_secret_write() {
  local user="$1" pass="$2" ca="$3"
  local -a src=(--from-literal=username="$user" --from-literal=password="$pass")
  [ -n "$ca" ] && src+=(--from-file=ca.crt="$ca")
  kubectl -n "$FLUX_NAMESPACE" create secret generic "$GITLAB_AUTH_SECRET" \
    "${src[@]}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

# A tag bump is a commit, so the token behind the GitRepository has to write. Two
# details cost hours to guess: a deploy token cannot push to a protected branch,
# and a token below Maintainer cannot either, because `main` is protected at
# Maintainer by default. So: project access token, write_repository, access_level
# 40 (Maintainer). For Git over https such a token authenticates as its own name.
flux_gitops_auth() {
  local user pass ca f
  f="$(mktemp)"
  ca=""
  edge_ca_to_file "$f" && ca="$f" || rm -f "$f"

  if kubectl -n "$FLUX_NAMESPACE" get secret "$GITLAB_AUTH_SECRET" >/dev/null 2>&1; then
    # GitLab never shows a token twice, but the Secret that holds it can be read,
    # so an existing Secret is kept and only the CA is refreshed. That is what a
    # phase 25 rerun needs (it rotates the CA), and minting a second token would
    # strand the first as an orphan nobody can revoke from here.
    user="$(kubectl -n "$FLUX_NAMESPACE" get secret "$GITLAB_AUTH_SECRET" -o jsonpath='{.data.username}' 2>/dev/null | base64 -d 2>/dev/null || true)"
    pass="$(kubectl -n "$FLUX_NAMESPACE" get secret "$GITLAB_AUTH_SECRET" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || true)"
    if [ -n "$user" ] && [ -n "$pass" ]; then
      flux_gitops_secret_write "$user" "$pass" "$ca"
      log "  $GITLAB_AUTH_SECRET kept, CA refreshed"
    else
      warn "  $GITLAB_AUTH_SECRET has no username/password keys: left untouched"
    fi
    [ -n "$ca" ] && rm -f "$ca"
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    printf '   [dry] project access token %s in %s/%s -> secret %s\n' \
      "$GITOPS_TOKEN_NAME" "$PROJECT_NAMESPACE" "$GITOPS_PROJECT_NAME" "$GITLAB_AUTH_SECRET"
    [ -n "$ca" ] && rm -f "$ca"
    return 0
  fi
  [ -n "$ADMIN_PAT" ] || mkpat

  local encoded ns_json nid nkind pid resp token expires token_args
  encoded="${PROJECT_NAMESPACE//\//%2F}"
  ns_json="$(api GET "/namespaces/$encoded")"
  nid="$(jq -r '.id // empty' <<<"$ns_json")"
  nkind="$(jq -r '.kind // "group"' <<<"$ns_json")"
  [ -n "$nid" ] || die "namespace $PROJECT_NAMESPACE not found in GitLab: run phase 50 first"
  pid="$(api GET "/${nkind}s/$nid/projects?search=$GITOPS_PROJECT_NAME&per_page=100" |
    jq -r --arg p "$PROJECT_NAMESPACE/$GITOPS_PROJECT_NAME" '.[] | select(.path_with_namespace == $p) | .id' 2>/dev/null |
    head -1)"
  if [ -z "$pid" ]; then
    resp="$(api POST /projects -d "name=$GITOPS_PROJECT_NAME&path=$GITOPS_PROJECT_NAME&namespace_id=$nid&visibility=private&default_branch=$GIT_BRANCH")"
    pid="$(jq -r '.id // empty' <<<"$resp" 2>/dev/null)"
    [ -n "$pid" ] || die "cannot create $PROJECT_NAMESPACE/$GITOPS_PROJECT_NAME: $(jq -c '.message // .' <<<"$resp" 2>/dev/null)"
    log "  created $PROJECT_NAMESPACE/$GITOPS_PROJECT_NAME id=$pid - push the GitOps tree to it"
  fi

  expires="$(date -d '+1 year' +%F 2>/dev/null || true)"
  token_args="name=$GITOPS_TOKEN_NAME&scopes[]=write_repository&access_level=40"
  [ -n "$expires" ] && token_args+="&expires_at=$expires"
  # A token name is unique per project and the secret is unreadable after
  # creation, so a token whose Secret was deleted is an orphan that blocks this
  # create forever. Revoking it is the only repair, and it is safe: nothing can
  # still be holding a token whose Secret is gone.
  local uid
  for uid in $(api GET "/projects/$pid/access_tokens" |
                 jq -r --arg n "$GITOPS_TOKEN_NAME" '.[] | select(.name == $n and .revoked != true) | .user_id' 2>/dev/null); do
    api DELETE "/projects/$pid/access_tokens/$uid" >/dev/null &&
      log "  revoked orphan token $GITOPS_TOKEN_NAME (user id $uid)"
  done
  resp="$(api POST "/projects/$pid/access_tokens" -d "$token_args")"
  token="$(jq -r '.token // empty' <<<"$resp" 2>/dev/null)"
  [ -n "$token" ] || die "project access token create failed: $(jq -c '.message // .' <<<"$resp" 2>/dev/null)"
  flux_gitops_secret_write "$GITOPS_TOKEN_NAME" "$token" "$ca"
  [ -n "$ca" ] && rm -f "$ca"
  log "  $GITLAB_AUTH_SECRET (write_repository, Maintainer) in $FLUX_NAMESPACE"
}

p70_flux() {
  log "70 flux: install the controllers from the chart and start the GitOps sync"
  if [ "$FLUX_INSTALL" != "true" ]; then
    printf '   [skip] FLUX_INSTALL=false\n'
    return 0
  fi
  need helm
  gitlab_urls_refresh
  # GITLAB_SCHEME, not GITLAB_URL: a pinned GITLAB_URL (config.env may set one) is
  # deliberately left alone by gitlab_tls_apply, and a pinned http:// would hand
  # the sync an http clone URL that only works because GitLab redirects - go-git
  # follows redirects, the Runner's helper containers are less reliable about it.
  [ -n "$GITOPS_REPO_URL" ] || GITOPS_REPO_URL="$GITLAB_SCHEME://$GITLAB_HOST/${PROJECT_NAMESPACE}/${GITOPS_PROJECT_NAME}.git"
  local values_file="$FLUX_VALUES_FILE"
  case "$values_file" in /*) ;; *) values_file="$REPO_DIR/$values_file" ;; esac

  if [ "$DRY" = 1 ]; then
    printf '   [dry] helm upgrade --install %s %s --version %s -n %s -f %s\n' \
      "$FLUX_RELEASE_NAME" "$FLUX_CHART" "$FLUX_CHART_VERSION" "$FLUX_NAMESPACE" "$values_file"
    printf '   [dry] kubectl apply -f %s (repo %s path %s)\n' "$GITOPS_SYNC_FILE" "$GITOPS_REPO_URL" "$GITOPS_PATH"
    flux_gitops_auth
    return 0
  fi

  kubectl create namespace "$FLUX_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  flux_chart_adopt_cli_install
  flux_edge_ca_secret
  flux_gitops_auth

  # No --atomic: a rolled-back install would delete the CRDs, and with them any
  # Flux custom resource someone had already written, which is a far worse
  # outcome than a failed release that can be inspected and retried.
  run_cmd "helm upgrade --install '$FLUX_RELEASE_NAME' '$FLUX_CHART' --version '$FLUX_CHART_VERSION' \
    --namespace '$FLUX_NAMESPACE' --create-namespace -f '$values_file' --timeout 15m --wait" \
    || die "flux chart install failed: helm -n $FLUX_NAMESPACE history $FLUX_RELEASE_NAME, and helm -n $FLUX_NAMESPACE get notes $FLUX_RELEASE_NAME"

  # The sync objects are the one thing the sync cannot create for itself.
  #
  # export is not optional here: render_template renders with envsubst, which is a
  # separate process and only sees the environment. A variable set earlier in this
  # function without exporting it renders as an empty string, and the API answers
  # the resulting object with `spec.url: Required value` - which looks like a broken
  # template rather than a missing export.
  export GITOPS_REPO_URL GITLAB_AUTH_SECRET GITOPS_PATH
  render_template "$REPO_DIR/flux/gotk-sync.yaml" "$GITOPS_SYNC_FILE" \
    "FLUX_NAMESPACE GITOPS_REPO_URL GIT_BRANCH GITOPS_PATH GITLAB_AUTH_SECRET"
  kubectl apply -f "$GITOPS_SYNC_FILE" >/dev/null ||
    die "applying the sync objects failed: kubectl -n $FLUX_NAMESPACE get gitrepository,kustomization -o yaml"
  log "  sync: $GITOPS_REPO_URL ($GIT_BRANCH) -> $GITOPS_PATH"

  local c
  for c in source-controller kustomize-controller helm-controller \
           image-reflector-controller image-automation-controller; do
    kubectl -n "$FLUX_NAMESPACE" rollout status "deployment/$c" --timeout=5m >/dev/null \
      || warn "  $c did not finish rolling out; kubectl -n $FLUX_NAMESPACE describe deployment/$c"
  done
  # The first reconcile has nothing to read until the GitOps repository has a
  # commit, and that is the operator's push, not a failure here.
  kubectl -n "$FLUX_NAMESPACE" get gitrepository flux-system \
    -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}' 2>/dev/null \
    | sed 's/^/  flux-system: /' || true
}

p80_push() {
  log "80 push-infra: optional infra repo push to $GITLAB_URL/$PROJECT_NAMESPACE/$PROJECT_NAME"
  if [ "$PUSH_INFRA_REPO" != "true" ]; then
    printf '   [skip] PUSH_INFRA_REPO=false\n'
    return 0
  fi
  [ "$DRY" = 1 ] && { printf '   [dry] commit + push %s\n' "$GIT_BRANCH"; return 0; }
  [ -n "$ADMIN_PAT" ] || mkpat
  cd "$REPO_DIR"
  git rev-parse --git-dir >/dev/null 2>&1 || git init -q -b "$GIT_BRANCH"
  git config user.name >/dev/null 2>&1 || git config user.name "example-bootstrap"
  git config user.email >/dev/null 2>&1 || git config user.email "example-bootstrap@localhost"
  git add -A
  git diff --staged --quiet || git -c commit.gpgsign=false commit -q -m "bootstrap: converge demo infrastructure"
  git remote remove origin >/dev/null 2>&1 || true
  git remote add origin "${GITLAB_URL}/${PROJECT_NAMESPACE}/${PROJECT_NAME}.git"
  auth_url="http://${GITLAB_ADMIN_USER}:${ADMIN_PAT}@${GITLAB_LB_IP}/${PROJECT_NAMESPACE}/${PROJECT_NAME}.git"
  git -c http.extraHeader="Host: ${GITLAB_HOST}" fetch --prune "$auth_url" "refs/heads/${GIT_BRANCH}:refs/remotes/origin/${GIT_BRANCH}" || true
  if git rev-parse --verify "refs/remotes/origin/${GIT_BRANCH}" >/dev/null 2>&1 &&
     ! git merge-base --is-ancestor "refs/remotes/origin/${GIT_BRANCH}" HEAD; then
    git -c commit.gpgsign=false rebase "refs/remotes/origin/${GIT_BRANCH}" || {
      git rebase --abort
      git -c commit.gpgsign=false merge --no-edit "refs/remotes/origin/${GIT_BRANCH}"
    }
  fi
  git -c http.extraHeader="Host: ${GITLAB_HOST}" push \
    --force-with-lease="refs/heads/${GIT_BRANCH}:$(git rev-parse "refs/remotes/origin/${GIT_BRANCH}" 2>/dev/null || echo '')" \
    "$auth_url" \
    "HEAD:${GIT_BRANCH}"
  log "  pushed ${GIT_BRANCH}"
}

p90_verify() {
  log "90 verify: DNS, GitLab, runner, Flux controllers, secrets"
  wait_gitlab
  if [ "$DRY" = 1 ]; then
    printf '   [dry] verify local DNS, runners, Flux, image pull secret\n'
    return 0
  fi
  if ! ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | grep -q "^${NODE_IP}/"; then
    die "this host does not own NODE_IP=$NODE_IP: the resolver route to ${NODE_IP}:${DNS_NODE_PORT} is dead. Repair: sudo bash $REPO_DIR/scripts/fix-node-ip.sh"
  fi
  local registered
  registered="$(kubectl get nodes \
    -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null \
    | head -n1)"
  [ -z "$registered" ] || [ "$registered" = "$NODE_IP" ] \
    || die "the node registers as $registered, not NODE_IP=$NODE_IP: k3s started unpinned or on another address. Repair: sudo bash $REPO_DIR/scripts/fix-node-ip.sh"

  for host in "$GITLAB_HOST" "$REGISTRY_HOST"; do
    log "  resolving ${host} from host"
    getent hosts "$host" >/dev/null 2>&1 || warn "host resolver does not yet know $host; run $ROOT_COMMANDS_FILE"
  done
  if [ "$EXTERNALDNS_ENABLED" = "true" ]; then
    log "  records published for ${LOCAL_DOMAIN}"
    local keys
    keys="$(kubectl -n "$DNS_NAMESPACE" exec etcd-0 -- \
      etcdctl --endpoints=http://127.0.0.1:2379 get /skydns --prefix --keys-only 2>/dev/null || true)"
    if [ -n "$keys" ]; then
      printf '%s\n' "$keys" | sed -n '1,15p'
    else
      warn "no records in etcd yet: kubectl -n $DNS_NAMESPACE logs deployment/external-dns"
    fi
    if command -v dig >/dev/null 2>&1; then
      local answered
      answered="$(dig +short "@${NODE_IP}" -p "${DNS_NODE_PORT}" "$GITLAB_HOST" | head -n1)"
      [ -n "$answered" ] || warn "CoreDNS did not answer for ${GITLAB_HOST} on ${NODE_IP}:${DNS_NODE_PORT}"
      [ "$answered" = "$GITLAB_LB_IP" ] \
        || warn "${GITLAB_HOST} resolves to ${answered:-nothing}, expected the edge address ${GITLAB_LB_IP}: rerun phase 20 (Corefile) and the host config"
    fi
  fi
  if [ "$CILIUM_L2_ENABLED" = "true" ] && [ "$K3S_CNI" = cilium ]; then
    log "  Cilium L2: pool ${LB_POOL_NAME}, edge address ${GATEWAY_LB_IP}"
    kubectl get ciliumloadbalancerippools.cilium.io,ciliuml2announcementpolicies.cilium.io \
      "$LB_POOL_NAME" 2>/dev/null \
      || warn "L2 pool/policy '$LB_POOL_NAME' is missing; rerun phase 15"
    # k3s svclb pods would still bind the node's hostPorts next to the pool IP,
    # and a lingering servicelb entry in /etc/rancher/k3s/config.yaml recreates
    # them on every k3s start.
    if kubectl -n kube-system get pods -o name 2>/dev/null | grep -q svclb-; then
      warn "k3s svclb pods are still running: disable servicelb in /etc/rancher/k3s/config.yaml, restart k3s, then bash $REPO_DIR/scripts/cleanup-k3s-servicelb.sh"
    fi
  fi
  kubectl get gatewayclass 2>/dev/null || true
  kubectl -n "$GITLAB_NAMESPACE" get gateway 2>/dev/null || true
  kubectl -n "$GITLAB_NAMESPACE" get svc -l io.cilium.gateway/owning-gateway -o wide 2>/dev/null || true
  edge_curl "${GITLAB_URL}/-/readiness" -fsS >/dev/null

  # What the listeners actually are, because the scheme in the summary line below is only true if
  # the Gateway has a TLS listener to match. `redirect` is the 301 the chart adds when
  # gatewayApi.httpToHttpsRedirect is on: an http:// bookmark is only a working bookmark then.
  if [ "$GITLAB_SCHEME" = https ]; then
    log "  GitLab over https: leaf $(kubectl -n "$GITLAB_NAMESPACE" get gateway "$GITLAB_GATEWAY_NAME" \
      -o jsonpath='{.spec.listeners[?(@.name=="gitlab-web")].tls.certificateRefs[0].name}' 2>/dev/null || echo '?'), issued by $EDGE_TLS_ISSUER"
    kubectl -n "$GITLAB_NAMESPACE" get certificate "$GITLAB_TLS_CERTIFICATE" 2>/dev/null || true
    # The runner's own trust, and the job pods': without this Secret every pipeline fails at
    # "Cloning repository" with x509, which looks like a GitLab problem and is a trust problem.
    kubectl -n "$GITLAB_NAMESPACE" get secret "$GITLAB_RUNNER_CA_SECRET" >/dev/null 2>&1 \
      || warn "no $GITLAB_RUNNER_CA_SECRET in $GITLAB_NAMESPACE: the Runner does not trust $GITLAB_HOST, so jobs fail to clone. Rerun phase 40."
    edge_curl "http://$GITLAB_HOST/-/readiness" -fsS -o /dev/null 2>/dev/null \
      && warn "$GITLAB_HOST answers on plain http too: gatewayApi.httpToHttpsRedirect did not take effect (kubectl -n $GITLAB_NAMESPACE get httproute)"
  fi
  kubectl -n "$GITLAB_NAMESPACE" get deploy gitlab-gitlab-runner || true
  if [ "$FLUX_INSTALL" = "true" ]; then
    # By label, not by name: the chart's controller set is a values file away
    # from this list, and a hard-coded pair silently hides a missing one.
    kubectl -n "$FLUX_NAMESPACE" get deployment -l app.kubernetes.io/part-of=flux || true
    helm -n "$FLUX_NAMESPACE" status "$FLUX_RELEASE_NAME" 2>/dev/null | head -4 ||
      log "  WARN: Flux is not helm release $FLUX_RELEASE_NAME: rerun phase 70"
    kubectl -n "$FLUX_NAMESPACE" get gitrepository,kustomization 2>/dev/null || true
    # Ready with a reason that is not GitOperationSucceed means the tree was read
    # but did not apply, and the message only lives in the status.
    kubectl -n "$FLUX_NAMESPACE" get kustomization flux-system -o jsonpath='{.status.conditions[0].message}{"\n"}' 2>/dev/null |
      sed 's/^/  flux-system: /' || true
  fi
  kubectl -n "$APP_NAMESPACE" get secret "$IMAGE_PULL_SECRET_NAME" || true
  # The kubernetes executor reads image_pull_secrets from its own namespace, so
  # a missing copy here means job pods pull $REGISTRY_HOST anonymously and fail.
  kubectl -n "$GITLAB_NAMESPACE" get secret "$IMAGE_PULL_SECRET_NAME" \
    || log "  WARN: no $IMAGE_PULL_SECRET_NAME in $GITLAB_NAMESPACE: image-building jobs cannot pull from $REGISTRY_HOST"
  if [ "$FLOCI_ENABLED" = "true" ]; then
    log "  Floci: $FLOCI_URL"
    kubectl -n "$FLOCI_NAMESPACE" get svc -l app.kubernetes.io/name=floci -o wide 2>/dev/null || true
    # Asked from here, so it proves both halves at once: the zone name resolves and the
    # LoadBalancer address answers. The chart's own liveness probe uses the same path.
    edge_curl "${FLOCI_URL}/_floci/health" -fsS --max-time 10 -o /dev/null \
      || warn "Floci did not answer ${FLOCI_URL}/_floci/health: is the A record published? kubectl -n $FLOCI_NAMESPACE get events; kubectl -n $FLOCI_NAMESPACE logs -l app.kubernetes.io/name=floci"
    if [ "$FLOCI_CONSOLE_ENABLED" = true ]; then
      log "  Floci console: $FLOCI_CONSOLE_URL"
      # /api/health is the Console Contract's endpoint, so this checks the console and, through
      # it, that the console can still reach Floci. edge_curl verifies the certificate against the
      # exported CA when this machine has it, and only falls back to -k when it does not - a
      # machine that imported the CA is checked the way a browser would check it.
      edge_curl "${FLOCI_CONSOLE_URL}/api/health" -fsS --max-time 10 -o /dev/null \
        || warn "the console did not answer ${FLOCI_CONSOLE_URL}/api/health: kubectl -n $FLOCI_NAMESPACE logs deploy/$FLOCI_CONSOLE_NAME; kubectl -n $FLOCI_NAMESPACE get gateway,httproute,certificate $FLOCI_CONSOLE_NAME. If curl says unable to get local issuer certificate, the CA is not trusted here yet: sudo scripts/trust-edge-ca.sh"
    fi
  fi
  if [ "$EDGE_TLS_ENABLED" = "true" ]; then
    log "  Edge TLS: ClusterIssuer $EDGE_TLS_ISSUER, CA in $CERT_MANAGER_NAMESPACE/$EDGE_TLS_CA_SECRET"
    kubectl -n "$CERT_MANAGER_NAMESPACE" get certificate "$EDGE_TLS_CA_SECRET" 2>/dev/null || true
    # A CA the host does not trust is the difference between "https works" and "the browser says
    # untrusted", so report the file clients need before anyone starts comparing browsers.
    local ca
    ca="$(edge_tls_ca_path)"
    [ -r "$ca" ] \
      || warn "no CA certificate at $ca: sudo ./bootstrap.sh --phase=25 exports it from the Secret, then sudo scripts/trust-edge-ca.sh CA_FILE=$ca imports it"
  fi
  log "  GitLab: $GITLAB_URL"
  log "  Registry: $REGISTRY_URL"
  log "  Project: ${GITLAB_URL}/${PROJECT_NAMESPACE}/${PROJECT_NAME}"
}

# Every cluster teardown step is fire-and-forget: no `flux uninstall` (it
# garbage-collects through GitLab-hosted sources and blocks forever once
# GitLab is unreachable), no `helm --wait`, and each command is bounded by
# `timeout` so the teardown can never hang.
uninstall_cluster() {
  log "uninstall: cluster (Flux, GitLab, external deps, local-dns, Floci, secrets)"
  # Flux controllers + their namespace + any reconciled GitOps objects.
  run_cmd "timeout 60 kubectl delete namespace '$FLUX_NAMESPACE' --ignore-not-found --wait=false || true"
  # GitLab chart (webservice, shell, registry, runner, Envoy gateway, ...).
  run_cmd "timeout 120 helm -n '$GITLAB_NAMESPACE' uninstall gitlab 2>/dev/null || true"
  # GitLab external deps from phase 30 (CloudNativePG, Valkey, Garage). The
  # chart's teardown script is best effort (it can stall on kubectl waits and
  # leave releases behind); the plain helm unloads afterwards guarantee removal.
  if [ -f "$CHART_CACHE_DIR/scripts/dev_dependencies.sh" ]; then
    run_cmd "timeout 60 env NAMESPACE='$GITLAB_NAMESPACE' bash '$CHART_CACHE_DIR/scripts/dev_dependencies.sh' teardown 2>/dev/null || true"
  fi
  run_cmd "timeout 60 helm -n '$GITLAB_NAMESPACE' uninstall dev-cnpg dev-valkey dev-garage 2>/dev/null || true"
  # Gateway API CRDs the bootstrap applied (shared, so best effort).
  run_cmd "timeout 60 helm -n kube-system uninstall gateway-api-crd 2>/dev/null || true"
  # Cilium's L2 pool + announcement policy are cluster-scoped, created outside
  # the helm release, and the CRDs survive the uninstall: delete them first.
  run_cmd "timeout 30 kubectl delete ciliuml2announcementpolicies.cilium.io '$LB_POOL_NAME' --ignore-not-found 2>/dev/null || true"
  run_cmd "timeout 30 kubectl delete ciliumloadbalancerippools.cilium.io '$LB_POOL_NAME' --ignore-not-found 2>/dev/null || true"
  run_cmd "timeout 60 helm -n kube-system uninstall cilium 2>/dev/null || true"
  # ExternalDNS + the whole local-dns stack (etcd, CoreDNS and their PVCs).
  run_cmd "timeout 60 helm -n '$DNS_NAMESPACE' uninstall external-dns 2>/dev/null || true"
  run_cmd "timeout 60 kubectl delete namespace '$DNS_NAMESPACE' --ignore-not-found --wait=false || true"
  # Floci (phase 45): own release, own namespace, and its Lambda execution-environment
  # pods and PVC go with the namespace. The console pod, its Gateway and its Certificate are
  # plain manifests in the same namespace, so they go with it too.
  run_cmd "timeout 60 helm -n '$FLOCI_NAMESPACE' uninstall '$FLOCI_RELEASE' 2>/dev/null || true"
  run_cmd "timeout 60 kubectl delete namespace '$FLOCI_NAMESPACE' --ignore-not-found --wait=false || true"
  # cert-manager (phase 25): delete the CA first, while the Issuer that has to sign nothing more
  # still exists, then the controller. Its CRDs are left in place (like the Gateway API ones),
  # because removing a CRD garbage-collects every Certificate in the cluster, including ones
  # this bootstrap never created.
  run_cmd "timeout 30 kubectl -n '$CERT_MANAGER_NAMESPACE' delete certificate '$EDGE_TLS_CA_SECRET' certificate/edge-wildcard --ignore-not-found 2>/dev/null || true"
  run_cmd "timeout 30 kubectl delete clusterissuer '$EDGE_TLS_ISSUER' --ignore-not-found 2>/dev/null || true"
  run_cmd "timeout 120 helm -n '$CERT_MANAGER_NAMESPACE' uninstall cert-manager 2>/dev/null || true"
  # Namespaces left behind by the charts (removes remaining PVCs/secrets).
  run_cmd "timeout 60 kubectl delete namespace '$GITLAB_NAMESPACE' --ignore-not-found --wait=false || true"
  # Image pull secret lives in the shared default namespace: remove just the secret.
  run_cmd "timeout 30 kubectl -n '$APP_NAMESPACE' delete secret '$IMAGE_PULL_SECRET_NAME' --ignore-not-found || true"
  # Local generated artifacts.
  run_cmd "rm -f '$REPO_DIR/.bootstrap-pid' '$ROOT_COMMANDS_FILE'"
}

# Namespaces can sit in Terminating forever when finalizers belong to the
# controllers that were just deleted (Flux, CloudNativePG). Strip those
# known-stuck finalizers so the API server can finish deleting the namespace.
uninstall_unstick() {
  [ "$DRY" = 1 ] && { printf '   [dry] strip finalizers from any stuck namespaces\n'; return 0; }
  local ns stuck="" pass
  for ns in "$FLUX_NAMESPACE" "$GITLAB_NAMESPACE" "$DNS_NAMESPACE"; do
    [ "$(timeout 15 kubectl get ns "$ns" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Terminating" ] && stuck="$stuck $ns"
  done
  [ -n "$stuck" ] || return 0
  # The deleted controllers (Flux, CNPG) leave finalizers on their own CRs;
  # several passes, because an operator still alive re-adds them when patched.
  for pass in 1 2 3; do
    for ns in $stuck; do
      [ "$(timeout 15 kubectl get ns "$ns" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Terminating" ] || continue
      [ "$pass" = 1 ] && warn "$ns stuck Terminating; stripping Flux/CloudNativePG finalizers"
      timeout 60 kubectl -n "$ns" get \
        gitrepositories.source.toolkit.fluxcd.io,buckets.source.toolkit.fluxcd.io,helmrepositories.source.toolkit.fluxcd.io,\
kustomizations.kustomize.toolkit.fluxcd.io,helmevents.helm.toolkit.fluxcd.io,\
imagepolicies.image.toolkit.fluxcd.io,imagerepositories.image.toolkit.fluxcd.io,\
alerts.notification.toolkit.fluxcd.io,receivers.notification.toolkit.fluxcd.io,\
clusters.postgresql.cnpg.io -o name 2>/dev/null |
        xargs -r -n1 -I{} timeout 15 kubectl -n "$ns" patch {} --type=merge -p '{"metadata":{"finalizers":null}}' 2>/dev/null || true
    done
    sleep 5
  done
  printf '   still stuck afterwards? finish with:\n'
  printf '     kubectl get ns NAME -o json | jq ".spec.finalizers=[\\"foreground\\"]" | kubectl replace --raw /api/v1/namespaces/NAME/finalize -f -\n'
}

uninstall_host() {
  local dropin="/etc/systemd/resolved.conf.d/${LOCAL_DOMAIN//./-}.conf"
  log "uninstall: host (resolver drop-in, /etc/hosts zone records, root marker)"
  if [ "$DRY" != 1 ] && [ -z "$SUDO" ]; then
    warn "host config revert needs root; cluster parts above are done. For a full nuke (incl. k3s): sudo scripts/teardown-k3s.sh"
    return 0
  fi
  # Glob drops the current zone's marker and any older-zone leftovers
  # (rm -f also exits 0 when the glob matches nothing).
  run_cmd "$SUDO rm -f '$dropin' /etc/*-bootstrap-root"
  run_cmd "$SUDO sed -i.bak '/${LOCAL_DOMAIN}/d' /etc/hosts"
  run_cmd "$SUDO systemctl restart systemd-resolved >/dev/null 2>&1 || true"
  # The CA anchor phase 25 imported, if it imported one. Only the anchor file and its symlink
  # are removed; the browser databases that read it keep their copy until re-imported.
  run_cmd "$SUDO env CA_FILE='$(edge_tls_ca_path)' bash '$REPO_DIR/scripts/trust-edge-ca.sh' --remove 2>/dev/null || true"
}

# Bounded wait so the final summary reflects reality; namespaces stuck in
# Terminating are handled by uninstall_unstick afterwards, never waited on.
uninstall_wait_released() {
  [ "$DRY" = 1 ] && { printf '   [dry] wait (bounded) for namespaces to delete\n'; return 0; }
  log "  waiting for namespaces to delete (bounded, never hangs)"
  timeout 240 kubectl wait --for=delete namespace "$GITLAB_NAMESPACE" "$DNS_NAMESPACE" --timeout=220s >/dev/null 2>&1 ||
    warn "some namespaces are still terminating; continuing"
}

# Resolve this run's cluster access up front: --only/--from skip phase 10, which is
# where the merge and the pin otherwise happen.
pin_kube_context

if [ "$UNINSTALL" = 1 ]; then
  if [ "$DRY" != 1 ] && [ "$YES" != 1 ]; then
    if [ -t 0 ]; then
      printf '\033[1;33mThis DESTROYS the GitLab demo cluster and reverts host config. Proceed? [y/N] \033[0m'
      read -r ans
      case "$ans" in y|Y|yes|YES) : ;; *) die "aborted" ;; esac
    else
      die "refusing to uninstall non-interactively; pass --yes (or --dry-run to preview)"
    fi
  fi
  uninstall_cluster
  uninstall_wait_released
  uninstall_unstick
  uninstall_host
  if [ "$UNINSTALL_K3S" = 1 ]; then
    log "uninstall: k3s (via scripts/teardown-k3s.sh)"
    run_cmd "$SUDO bash '$REPO_DIR/scripts/teardown-k3s.sh'"
  fi
  log "uninstall complete. Reinstall with: ./bootstrap.sh  (or ./bootstrap-all.sh)"
  exit 0
fi

for phase in "${PHASES[@]}"; do
  id="${phase%%:*}"
  [ -n "$ONLY" ] && { [ "$id" = "$ONLY" ] || continue; }
  [ -n "$FROM" ] && { [ "$id" -ge "$FROM" ] 2>/dev/null || continue; }
  # Phases that talk to GitLab derive its scheme from the live Gateway first: a standalone
  # --phase=90 on a cluster phase 40 moved to https must not probe it over port 80, and a
  # GITLAB_URL with a hardcoded scheme in config.env would be silently wrong.
  # Phase 40 is not in this list: it decides the scheme for the run (gitlab_tls_setup).
  if [ "$id" -ge 45 ] 2>/dev/null && [ "$DRY" != 1 ]; then
    gitlab_urls_refresh
    floci_console_url_refresh
  fi
  case "$phase" in
    10:*) p10_k3s_prep ;;
    15:*) p15_cilium ;;
    20:*) p20_local_dns ;;
    25:*) p25_edge_tls ;;
    30:*) p30_external_deps ;;
    40:*) p40_gitlab ;;
    45:*) p45_floci ;;
    50:*) p50_project ;;
    60:*) p60_secrets ;;
    70:*) p70_flux ;;
    80:*) p80_push ;;
    90:*) p90_verify ;;
  esac
done
log "done."
