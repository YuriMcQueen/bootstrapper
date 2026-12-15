#!/usr/bin/env bash
# Apply the Gateway API CRDs the providers need beyond k3s's standard set:
# TCPRoute (both providers), plus the Envoy Gateway CRDs bundled with the
# GitLab chart when GATEWAY_PROVIDER=envoy. The core Gateway API CRDs are
# owned by k3s / K3S_GATEWAY_API_VERSION and must not be replaced by the
# GitLab chart's experimental bundle.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="$REPO_DIR/config.env"
[ -f "$CONFIG_FILE" ] || exit 1
# shellcheck disable=SC1090
set -a; . "$CONFIG_FILE"; set +a

GITLAB_CHART="${GITLAB_CHART:-gitlab/gitlab}"
GITLAB_CHART_VERSION="${GITLAB_CHART_VERSION:?GITLAB_CHART_VERSION is required}"
K3S_CNI="${K3S_CNI:-flannel}"
GATEWAY_PROVIDER="${GATEWAY_PROVIDER:-$([ "$K3S_CNI" = cilium ] && printf cilium || printf envoy)}"
GATEWAY_OPTIONAL_CRD_VERSION="${GATEWAY_OPTIONAL_CRD_VERSION:-}"
CACHE_DIR="$REPO_DIR/.bootstrap-cache/gitlab-crds"
ALL_CRDS="$CACHE_DIR/chart-crds.yaml"
EG_CRDS="$CACHE_DIR/envoy-gateway-crds.yaml"

mkdir -p "$CACHE_DIR"

# Optional Gateway API CRDs: TCPRoute (GitLab Shell over the Gateway) is not
# part of the standard-install bundle, and both providers need it — Cilium
# probes it at startup, Envoy Gateway 1.9+ reconciles only v1.
if [ -n "$GATEWAY_OPTIONAL_CRD_VERSION" ]; then
  TCP_CRDS="$CACHE_DIR/gateway-api-tcproutes.yaml"
  if [ ! -s "$TCP_CRDS" ]; then
    curl -fsSL "https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/${GATEWAY_OPTIONAL_CRD_VERSION}/config/crd/standard/gateway.networking.k8s.io_tcproutes.yaml" -o "$TCP_CRDS"
  fi
  kubectl apply --server-side --force-conflicts --field-manager example-bootstrap -f "$TCP_CRDS"
fi

# Cilium implements Gateway API itself; the chart's Envoy Gateway CRDs are
# only needed for the bundled data plane.
if [ "$GATEWAY_PROVIDER" = cilium ]; then
  exit 0
fi

if [ ! -s "$ALL_CRDS" ]; then
  helm show crds "$GITLAB_CHART" --version "$GITLAB_CHART_VERSION" >"$ALL_CRDS"
fi

python3 - "$ALL_CRDS" "$EG_CRDS" <<'PY'
import sys
from pathlib import Path

import yaml

src, dst = sys.argv[1:3]
selected = []
for doc in yaml.safe_load_all(Path(src).read_text()):
    if not isinstance(doc, dict):
        continue
    if doc.get("kind") != "CustomResourceDefinition":
        continue
    name = doc.get("metadata", {}).get("name", "")
    if ".gateway.envoyproxy.io" in name:
        selected.append(doc)

if not selected:
    raise SystemExit("no Envoy Gateway CRDs found in GitLab chart CRDs")

Path(dst).write_text("---\n" + "---\n".join(yaml.safe_dump(doc, sort_keys=False) for doc in selected))
PY

kubectl apply --server-side --force-conflicts --field-manager example-bootstrap -f "$EG_CRDS"
