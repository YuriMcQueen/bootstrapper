#!/usr/bin/env bash
# Make k3s CoreDNS forward a local domain to the in-cluster local-dns CoreDNS.
# Uses k3s's supported coredns-custom import mechanism instead of editing the
# managed Corefile.
set -euo pipefail

ZONE="${ZONE:-example.internal}"
NAMESPACE="${COREDNS_NAMESPACE:-kube-system}"
TARGET_CONFIGMAP="${COREDNS_CONFIGMAP:-coredns}"
CUSTOM_CONFIGMAP="${COREDNS_CUSTOM_CONFIGMAP:-coredns-custom}"
TARGET_IP="${TARGET_IP:?TARGET_IP is required}"
DRY_RUN="${DRY_RUN:-0}"
RESTART="${RESTART:-1}"

ZONE_KEY="${ZONE//./-}.server"
ZONE_BLOCK="$(
  ZONE_VALUE="$ZONE" TARGET_VALUE="$TARGET_IP" python3 <<'PY'
import os

zone = os.environ["ZONE_VALUE"].strip()
target = os.environ["TARGET_VALUE"]
print(f"""{zone}:53 {{
    errors
    cache 30
    forward . {target}
}}
""", end="")
PY
)"

manifest_file="$(mktemp)"
cleanup() {
  rm -f "$manifest_file"
}
trap cleanup EXIT

ZONE_BLOCK_VALUE="$ZONE_BLOCK" python3 - "$NAMESPACE" "$CUSTOM_CONFIGMAP" "$ZONE_KEY" <<'PY' > "$manifest_file"
import json
import os
import sys

block = os.environ["ZONE_BLOCK_VALUE"]
namespace, configmap, key = sys.argv[1:4]

resource = {
    "apiVersion": "v1",
    "kind": "ConfigMap",
    "metadata": {
        "name": configmap,
        "namespace": namespace,
    },
    "data": {key: block},
}
print(json.dumps(resource))
PY

if [ "$DRY_RUN" = 1 ]; then
  cat "$manifest_file"
  exit 0
fi

kubectl apply -f "$manifest_file"

if ! kubectl -n "$NAMESPACE" get configmap "$TARGET_CONFIGMAP" >/dev/null 2>&1; then
  echo "target ConfigMap ${NAMESPACE}/${TARGET_CONFIGMAP} is missing; cannot verify imports" >&2
  exit 1
fi

if [ "$RESTART" = 1 ]; then
  kubectl -n "$NAMESPACE" rollout restart deployment/coredns
  kubectl -n "$NAMESPACE" rollout status deployment/coredns --timeout=300s
fi
