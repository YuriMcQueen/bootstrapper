# Local k3s GitLab CI/CD Demo Bootstrapper

This repository provisions a disposable local interview/demo infrastructure:

- k3s Gateway API prerequisites and host DNS
- in-cluster `local-dns` zone for `example.internal`: CoreDNS + etcd + ExternalDNS
- GitLab CE with GitLab Pages/Gateway/registry/runner
- `registry.example.internal` GitLab built-in container registry
- GitLab project/group and CI push token
- Flux controllers, SOPS age secret, Flux Git auth, registry pull secret
- optional Floci (`FLOCI_ENABLED=true`): one endpoint that emulates the AWS API, so
  Terraform/OpenTofu plans and applies against the cluster instead of a cloud account, plus its
  web console (`FLOCI_CONSOLE_ENABLED=true`) as an ordinary pod
- optional edge TLS (`EDGE_TLS_ENABLED=true`): cert-manager with a private CA that this host
  imports, so `https://<host>.example.internal` needs no "Advanced -> Proceed anyway" click

This repo is intentionally infra-only. It does not include or deploy a demo app.

## Repository layout

```text
.
  bootstrap.sh              # phase-based bootstrap runner
  bootstrap-all.sh          # one-command wrapper for normal runs
  config.example.env        # copy to config.env and edit
  config.env                # local ignored config
  cilium/                   # Cilium helm values template (CNI + Gateway API)
  dns/                      # local zone: etcd, CoreDNS, ExternalDNS values
  gitlab/                   # GitLab Helm values template
  floci/                    # Floci helm values + console manifests (AWS endpoint, phase 45)
  tls/                      # cert-manager Issuer/CA/ClusterIssuer for the zone (phase 25)
  examples/terraform-aws/   # AWS provider configured for Floci, state in Floci too
  scripts/                  # k3s/Cilium install, host IP, host resolver, CoreDNS forward, Gateway CRDs,
                            # trust-edge-ca.sh (import the phase 25 CA into this host's trust store)
                            # check/pin/fix-node-ip.sh + list-node-candidate-profiles.sh: node identity
```

## Requirements

**Operating system: Linux only.** The bootstrap installs k3s and Cilium (eBPF)
directly on the host, restarts `k3s` with `systemctl`, and points
`systemd-resolved` at the cluster DNS, so it needs a Linux host with systemd
(Ubuntu 22.04/24.04 LTS or Debian 12). k3s and Cilium have no macOS or Windows
build: on **macOS or Windows**, run this inside a Linux VM (UTM, VMware Fusion,
Parallels, Hyper-V, or a spare box). A Mac or Windows machine is still fine as a
client afterwards - `kubectl`, `helm`, `flux` and `age` all run there against the
VM - but zone name resolution needs the workaround described at the top of
`scripts/update-root-dns-resolver.sh`, because that script drives
systemd-resolved.

The machine should already have:

- `helm`, `git`, `curl`, `jq`, `envsubst`, `python3`
- `age` — `sudo apt install age` (the package provides `age` and `age-keygen`);
  phase 60 creates a key at `AGE_KEY_PATH` when none exists
- `flux` CLI
- passwordless sudo, or root access to run generated root commands

k3s is no longer a hard prerequisite: phase 10 detects it and installs it when
missing (`K3S_INSTALL=true`, default), then waits for the API and applies the
Gateway API CRDs. The host's primary IP is auto-detected via
`scripts/get-host-ip.sh` when `NODE_IP` is left unset.

The bootstrap disables k3s Traefik, configures host DNS, and writes k3s registry config under `/etc/rancher/k3s`. Use a VM or disposable machine.

## Quick start

```bash
git clone <your-fork-url> bootstrapper
cd bootstrapper
cp config.example.env config.env
$EDITOR config.env
./bootstrap-all.sh --dry-run
./bootstrap-all.sh
```

For unattended runs:

```bash
./bootstrap-all.sh --yes
```

Verify only:

```bash
./bootstrap.sh --phase=90
```

## Configuration

`config.env` is ignored by git. Useful keys:

```bash
NODE_IP=192.1.1.2
LOCAL_DOMAIN=example.internal
GITLAB_HOST=gitlab.example.internal
REGISTRY_HOST=registry.example.internal
GITLAB_CHART_VERSION=10.6.4
PROJECT_NAMESPACE=mycoolcompany
PROJECT_NAME=int-example
FLUX_INSTALL=true
PUSH_INFRA_REPO=false
AGE_KEY_PATH=

# k3s install (phase 10): detected first, installed when missing.
K3S_INSTALL=true
K3S_VERSION=                       # INSTALL_K3S_VERSION, e.g. v1.31.4+k3s1 (empty = latest)
K3S_CNI=cilium                     # cilium: CNI + Gateway API (phase 15); flannel: + Envoy Gateway
K3S_SERVER_EXEC='--disable traefik --flannel-backend=none --disable-network-policy --disable-kube-proxy --write-kubeconfig-mode 644'
K3S_GATEWAY_API_VERSION=v1.6.3     # Gateway API CRDs applied when missing (empty = skip)
K3S_PIN_NODE_IP=true               # pin k3s's node-ip to NODE_IP in /etc/rancher/k3s/config.yaml
                                   # false = let k3s pick the address at every start (see "Node identity")

# Cilium (phase 15, when K3S_CNI=cilium)
CILIUM_VERSION=1.20.5
CILIUM_POD_CIDR=10.42.0.0/16       # must match the k3s pod CIDR
CILIUM_HUBBLE_UI=true
CILIUM_L2_ENABLED=true             # L2 announcements + LB IPAM (MetalLB equivalent)
GATEWAY_LB_IP=192.168.100.70       # edge address of the Gateways (GitLab, registry, apps)
                                   # LB_POOL_START/STOP widen the allocatable range (default: 10 from GATEWAY_LB_IP)
```

Leave `NODE_IP` empty to auto-detect the host's primary IPv4 address
(`scripts/get-host-ip.sh`). Set `K3S_INSTALL=false` to detect k3s but never
install it; installing needs root, otherwise the commands go to
`.bootstrap-output/root-commands.sh`.

## CNI and Gateway API provider

The default (`K3S_CNI=cilium`) runs Cilium as the cluster CNI *and* as the
Gateway API implementation — the same stack the CKNE/CKS labs exercise:

- k3s is installed with `--flannel-backend=none --disable-network-policy
  --disable-kube-proxy --write-kubeconfig-mode 644`, so the node stays
  `NotReady` (CoreDNS pending) until phase 15 installs Cilium; `bootstrap-all.sh` orders that for you. Existing
  clusters get `disable: kube-proxy` merged into `/etc/rancher/k3s/config.yaml`
  by the root commands (Cilium's `kubeProxyReplacement: true` needs it).
- Phase 15 (`scripts/ensure-cilium.sh`) renders `cilium/values.yaml`
  (k3s recipe: local `k8sServiceHost`, CNI dirs left at the chart defaults
  `/etc/cni/net.d` + `/opt/cni/bin`, pod CIDR pinned to `CILIUM_POD_CIDR`) and
  waits for the operator-created GatewayClass `cilium` plus Ready nodes.
- The GitLab chart then points its Gateway at that class
  (`installEnvoy`/`configureEnvoy` off; `gatewayApiResources.class` is
  templated). No Envoy Gateway pods: the L7 proxy is the per-node Envoy
  embedded in the Cilium agent.
- GitLab Shell rides a `TCPRoute` on port `GITLAB_SSH_PORT` (2222). Cilium
  serves TCPRoutes through the Gateway's LoadBalancer Service (an address
  from the Cilium L2 pool announced on the LAN, `cilium/l2.yaml`), bypassing
  Envoy — which is also why host-network mode is deliberately not used. The
  TCPRoute CRD is applied by `scripts/install-gitlab-gateway-crds.sh`; the
  Gateway API standard bundle does not include it.

To go back to the chart's bundled Envoy Gateway: set `K3S_CNI=flannel` (with
`GATEWAY_PROVIDER=envoy` implied), revert `K3S_SERVER_EXEC` to
`'--disable traefik'`, and rebuild the cluster (`sudo
scripts/teardown-k3s.sh && ./bootstrap-all.sh`) — the CNI cannot change in a
live cluster, and `ensure-cilium.sh` refuses when flannel is detected.

CKNE-friendly poking once up:

```bash
kubectl -n kube-system logs -l k8s-app=cilium --tail=50   # agent logs (operator: deploy/cilium-operator)
kubectl get gatewayclass,gateway,httproute,tcproute -A
hubble observe --namespace gitlab                          # via the relay (kubectl port-forward -n kube-system deploy/hubble-relay)
kubectl -n kube-system port-forward deploy/hubble-ui 8080:8080   # CILIUM_HUBBLE_UI=true
```

GitLab's API relies on percent-encoded slashes (`/api/v4/projects/group%2Fproject`);
Gateway API providers may normalize them. This bootstrap never sends `%2F`
(phase 50 resolves projects through the namespace listing), and with Envoy the
chart pins `escapedSlashesAction: KeepUnchanged` anyway.

## Phases

| Phase | Name | What it does |
|---:|---|---|
| 10 | `k3s-prep` | Detects k3s and installs it when missing (`K3S_INSTALL`), applies Gateway API CRDs, checks kubectl/helm, warns on Traefik, writes `.bootstrap-output/root-commands.sh` |
| 15 | `cilium` | With `K3S_CNI=cilium`: installs Cilium (CNI + Gateway API + Hubble) via `scripts/ensure-cilium.sh`, applies the TCPRoute CRD, waits for the `cilium` GatewayClass and Ready nodes. No-op for flannel |
| 20 | `local-dns` | Installs etcd + CoreDNS + ExternalDNS in `local-dns`, points k3s CoreDNS and the host resolver at that zone |
| 25 | `edge-tls` | Optional (`EDGE_TLS_ENABLED=true`): installs cert-manager, bootstraps a private CA and a `ClusterIssuer` for the zone, and imports the CA into this host's trust store |
| 30 | `external-deps` | Clones the pinned GitLab chart cache and prepares GitLab external dependency values |
| 40 | `gitlab` | Installs/upgrades GitLab using the GitLab chart and local values |
| 45 | `floci` | Optional (`FLOCI_ENABLED=true`): installs the Floci AWS endpoint from its pinned chart checkout, waits for it and creates the Terraform state bucket and lock table. With `FLOCI_CONSOLE_ENABLED=true` it also runs the web console as its own pod (over https, when phase 25 provided an issuer) |
| 50 | `project` | Ensures the GitLab project/group exists and creates `GIT_PUSH_TOKEN` |
| 60 | `secrets` | Ensures age key, `sops-age`, Flux Git auth, and the registry pull secret in both the app namespace and the runner's job namespace |
| 70 | `flux` | Installs Flux `source-controller` and `kustomize-controller` |
| 80 | `push-infra` | Optional only. Pushes this infra repo when `PUSH_INFRA_REPO=true` |
| 90 | `verify` | Checks DNS, GitLab readiness, runner, Flux controllers, pull secret, the Floci health endpoint and its console when enabled, and the phase 25 CA when enabled |

## Floci: a local AWS for Terraform (optional, phase 45)

[Floci](https://floci.io) emulates the AWS API on one port. With `FLOCI_ENABLED=true`,
phase 45 installs it as its own Helm release in its own namespace, so an AWS provider
configuration plans and applies against your cluster instead of a cloud account: the same
`hashicorp/aws` provider, the same HCL, `terraform destroy` at the end.

`examples/terraform-aws/` is a working configuration of that provider, with the reasons for
every line in its comments and its own README (state in Floci included).

```bash
# config.env
FLOCI_ENABLED=true
```

```bash
sudo ./bootstrap.sh --phase=45              # just this phase
sudo ./bootstrap-all.sh --yes --from=45     # or the driver: root config, then 45..90
cd examples/terraform-aws && terraform init && terraform plan
```

Nothing to export: the phase writes the example's address into two files it renders itself
(`terraform.tfvars` for the provider, `backend_s3.tf` for its own state), and prints
`FLOCI_URL` for use with the AWS CLI.

What the phase wires up, and why:

- **Reachability**: a `LoadBalancer` Service, so Cilium allocates an address from the L2
  pool of phase 15 and ExternalDNS points `floci.<LOCAL_DOMAIN>` at it. The name is what
  clients use, so the address can change without touching your Terraform configuration.
  `FLOCI_PORT=80` drops the port from that URL entirely (`http://floci.<LOCAL_DOMAIN>`),
  because a LoadBalancer answers on the client's port 80 and maps it to the container's 4566;
  NodePort cannot, since there the client always types a node port. Without an L2 pool the
  phase stops with the two alternatives (`FLOCI_LB_IP=$NODE_IP` for k3s ServiceLB, or
  `FLOCI_SERVICE_TYPE=NodePort`) rather than waiting for an address that never arrives.
- **`floci.baseUrl` = that same URL**: Floci writes its base URL into its own responses
  (SQS `QueueUrl`, presigned S3 URLs), and the chart default is the in-cluster Service
  address, which a client on your workstation cannot reach.
- **Durability**: `/app/data` on a PVC with `FLOCI_STORAGE_MODE=hybrid`, so a stack applied
  an hour ago is still there after a reboot, and `terraform plan` stays empty. That snapshot is
  written on the way out, which a reboot and a phase rerun both do; a pod killed without shutting
  down comes back from the previous snapshot instead.
- **Lambda** runs execution environments as pods (`rbac` is namespaced, least privilege),
  because there is no Docker daemon in this cluster.
- **Terraform's own state**: `terraform init` does not create its S3 bucket or its DynamoDB
  lock table, so phase 45 creates `tfstate` and `tflock` inside Floci (`FLOCI_SEED_TF_BACKEND`)
  and renders the example's `backend_s3.tf` with your address in it, because a backend block
  cannot reference variables. It renders `terraform.tfvars` too: the provider's `endpoints`
  block is explicit configuration and outranks `AWS_ENDPOINT_URL`, so an export alone would
  leave the calls on the fallback address.
- The chart ships a smoke test: `helm -n floci test floci` creates a bucket, round-trips an
  object and asserts the `QueueUrl` matches the base URL above.

### The web console (`FLOCI_CONSOLE_ENABLED=true`)

Floci's console is the one part of the project that assumes Docker: upstream starts it on the
first `/_floci/ui` request by pulling `floci/floci-ui` and running `docker run -p 4500:4500`, so
in a cluster with no Docker daemon - which is what the chart's Kubernetes executor is *for* -
that request ends in `DockerUnavailableException`. The console itself has no Docker dependency:
its Console Contract asks a console to listen on `$PORT`, answer `GET /api/health` and read
`AWS_ENDPOINT_URL`. Phase 45 therefore runs the same image as a second pod in the same namespace
(`floci/console.yaml`), pointed at `http://floci.floci.svc.cluster.local:<FLOCI_PORT>`, with no
host socket and no privileged container.

Open `FLOCI_CONSOLE_URL` (`http://floci-ui.<LOCAL_DOMAIN>`, or `https://` with phase 25) rather
than `FLOCI_URL/_floci/ui`. The console is a server-side app - it reports the endpoint it uses
through `/api/health` - so it works whether or not the browser can reach Floci's own address.

With `EDGE_TLS_ENABLED=true` and phase 25 having run, phase 45 also applies
`floci/console-tls.yaml`: a `Certificate` from the internal issuer, an HTTPS listener on its own
`Gateway` (Cilium announces it from the same L2 pool, so it is one more address beside
`FLOCI_LB_IP`) and an `HTTPRoute` that ExternalDNS publishes as
`floci-ui.<LOCAL_DOMAIN>`. Without phase 25 the console gets a `LoadBalancer` Service of its own
and serves plain HTTP; it never claims a hostname twice, because an annotated ClusterIP would
publish its cluster-internal address as the record for a host you type in a browser.

The chart is not published as an OCI chart or chart repo, so phase 45 clones the pinned
`FLOCI_CHART_REF` tag of the project into `.bootstrap-cache/floci-charts` and installs
`charts/floci` from it, the same way phase 30 uses the vendored scripts of the GitLab chart
cache. That tag also selects the image tag: the chart's own `appVersion` lags releases.

Only AWS is provisioned. Floci also ships `floci-az`, `floci-gcp` and `floci-oci` for the
other clouds, each a separate release with its own port and address - copy the phase and
the values template if you need one.

## HTTPS in the local zone (optional, phase 25)

Every URL above is plain HTTP. For `curl`, Terraform and the aws CLI that is a non-issue; in a
browser it is a warning page on every visit, and a browser is where GitLab and the Floci console
actually get used.

A publicly trusted certificate cannot fix this: `example.internal` does not resolve on the public
internet, so no CA can complete a DNS-01 or HTTP-01 challenge for it. The only certificate a
browser accepts without a click is one that chains to a CA the browser already trusts - so the
choice is not "with or without a CA", it is "a CA you created and imported, or none". Phase 25
makes that CA with cert-manager rather than with openssl files that quietly expire:

```text
tls/10-selfsigned-issuer.yaml   signs the CA certificate, once
tls/20-ca-certificate.yaml      the CA itself (isCA, 10 years, key kept across renewals)
tls/30-cluster-issuer.yaml      ClusterIssuer `internal`, what every certificate references
tls/40-wildcard-certificate.yaml  *.example.internal, in secret cert-manager/edge-wildcard-tls
```

One import then covers every host in the zone: the leaf certificates differ (90 days, renewed at
30) and the chain does not. Phase 25 exports the CA's public half to `EDGE_TLS_CA_FILE` and, since
it runs as root, imports it into this host with `scripts/trust-edge-ca.sh`.

Other machines need the same file - each in its own trust store:

```bash
# Debian/Ubuntu (curl, Go/Node/Python clients, and p11-kit-aware apps)
sudo cp edge-ca.pem /usr/local/share/ca-certificates/bootstrapper-local.pem
sudo update-ca-certificates                       # or: sudo trust anchor --store edge-ca.pem
# the script does this plus ~/.pki/nssdb, which Chromium-family browsers read as well:
sudo env CA_OWNER=$(id -un) CA_FILE=./edge-ca.pem bash scripts/trust-edge-ca.sh
# Fedora/RHEL family
sudo cp edge-ca.pem /etc/pki/ca-trust/source/anchors/ && sudo update-ca-trust
# macOS client
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain edge-ca.pem
# Firefox keeps its own store: about:preferences#certificates -> Authorities -> Import
```

What uses the issuer today is the Floci console (phase 45, see above). GitLab still has only a
port-80 listener on `gitlab-gw`, so `https://gitlab.example.internal` does not exist yet - the
chart owns that Gateway and a `helm upgrade` of the GitLab release is free to overwrite a listener
added beside it. When you want it, add the listener through the GitLab chart's own ingress/TLS
values rather than by editing the live object; the certificate side is already done, because the
listener only has to reference the wildcard Secret that exists:

```yaml
tls:
  mode: Terminate
  certificateRefs: [{ name: edge-wildcard-tls, kind: Secret }]   # in namespace cert-manager
```

Check a served certificate from here without a browser:

```bash
host=floci-ui.example.internal
curl -sSI --max-time 10 "https://$host/api/health" | head -1
openssl s_client -connect "$host:443" -servername "$host" </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

`curl` reporting `unable to get local issuer certificate` means the certificate is fine and this
host's trust store is not: re-run `sudo env CA_OWNER=$(id -un) CA_FILE=<EDGE_TLS_CA_FILE> bash
scripts/trust-edge-ca.sh`.

## Host DNS behavior

Phase 20 serves `example.internal` from the `local-dns` namespace:

```text
ExternalDNS  --writes-->  etcd (/skydns)  --served by-->  CoreDNS (NodePort 31053)
```

ExternalDNS reads `gateway-httproute`, `ingress` and `service` objects and keeps a
record per exposed host, so a newly deployed app is reachable by name without
touching this repo. `gitlab.example.internal` and `registry.example.internal` stay pinned
as static `hosts` records, which CoreDNS resolves before `etcd`.

Only objects with an external target get a record: an HTTPRoute/Ingress host, or a
`type: LoadBalancer` Service (the target is the Gateway's address: the Cilium L2
pool IP in cilium mode, the node IP while k3s ServiceLB owns LoadBalancer
Services). A plain ClusterIP Service has no reachable address off-cluster, so it
is deliberately not published.

Expect:

- `gitlab.example.internal`, `registry.example.internal` -> edge address
  (`GATEWAY_LB_IP`, or the node IP with `CILIUM_L2_ENABLED=false`), also
  pinned in the host `/etc/hosts` so containerd can pull from the registry before the
  in-cluster DNS exists
- any exposed app host under `example.internal` -> the Gateway's address
- host systemd-resolved to route `~example.internal` to `NODE_IP:DNS_NODE_PORT`
- k3s CoreDNS to forward the zone to the `local-dns` CoreDNS ClusterIP

Set `EXTERNALDNS_ENABLED=false` to install only the static records.

### Browsers do not use that resolver

`curl`, `dig` and `getent` ask systemd-resolved, which routes `~example.internal` to the
cluster, so they resolve every host in the zone. Chromium does not ask it at all: its built-in
resolver ignores the stub listener that `/etc/resolv.conf` points at and the route-only domain,
queries the link's own nameservers instead, and by default upgrades those to a public
DNS-over-HTTPS provider - which answers NXDOMAIN for a zone that exists only on this LAN,
because the root zone has no such TLD (asking Cloudflare or Google over DoH returns it).
Firefox with "DNS over HTTPS: Increased/Max protection" behaves the same way. The result is a DNS
error in the browser for a name that `resolvectl query` and `curl` both handle; checking
`resolvectl query <host>` next to `dig <host> @1.1.1.1` is what separates the two paths.

The hosts file is read by both, so the bootstrap pins the infrastructure names there as well as
publishing them through ExternalDNS: `gitlab` and `registry` (containerd has to resolve the
registry before the in-cluster DNS exists) and, from phase 45, `floci` and `floci-ui`. Rerunning
phase 20 or 45 rewrites that block from the addresses the cluster reports, so an address that
moved does not stay pinned at its old value.

A second machine on the LAN has the same problem and no hosts file to fix it with. Either turn
off its secure-DNS setting for good, or run a local forwarder that can carry a port
(`dnsmasq --server=/example.internal/192.168.100.5#31053`, or `socat UDP4-RecvFROM:53` to
`NODE_IP:31053`): a route-only domain in systemd-resolved and `/etc/resolver/<zone>` on macOS can
name a server but never a port, which is why the zone's resolver sits on a NodePort.

After phase 10, the host command bundle is generated at:

```bash
.bootstrap-output/root-commands.sh
```

If the bootstrap cannot run root operations directly, inspect and run that file as root.

### Node identity

`NODE_IP` is not just where the host sends the zone: phase 10 also writes it as
k3s's `node-ip` in `/etc/rancher/k3s/config.yaml`, so the address kubelet, Cilium
and the API's serving certificate advertise is the address the host config uses.

Without that pin k3s asks the kernel which address to advertise, so the answer is
whichever interface came up first. A reboot onto a second NIC, or onto a second
NetworkManager profile that carries its own static address, moves the node while
the resolver drop-in, `/etc/hosts` and `config.env` stay on `NODE_IP` — which
reads as "DNS broke after a reboot": the zone's NodePort answers on nobody's
address and k3s loops on `no route to host` dialing its own retired IP.

```bash
bash scripts/check-node-ip.sh                 # read-only: host, profiles, cluster, zone DNS
NODE_IP=192.168.1.2 bash scripts/check-node-ip.sh   # check against another address
sudo bash scripts/fix-node-ip.sh              # put the node back on NODE_IP and pin it
sudo bash scripts/fix-node-ip.sh --dry-run    # show what it would change
bash scripts/list-node-candidate-profiles.sh  # every profile that grants a static address
```

`fix-node-ip.sh` reports every profile that hands the host a static address inside
`NODE_IP`'s subnet, turns `connection.autoconnect` off for the ones claiming a
*different* address (they stay usable with `nmcli con up`; `--keep-profiles` only
reports them), activates the profile that holds `NODE_IP`, pins it, restarts k3s
and waits for the node to re-register. Pass `--default-route` to also let the
active profile install the default route (`ipv4.route-metric=-1` in a profile means
"never", which kills every off-subnet lookup including public DNS — a separate
fault with the same symptom). Set `K3S_PIN_NODE_IP=false` when the node's address
genuinely changes between boots; phase 90 then still refuses to call a run good
while the host and the cluster disagree about `NODE_IP`.

## Idempotency and reruns

The scripts are intended to be rerun.

They can be rerun as root or as your own user - what makes a rerun safe is the cluster's own
idempotency (`helm upgrade --install`, `kubectl apply`), not who ran it. The files the phases
generate in this repository are the exception: `.bootstrap-cache/` (the Floci and GitLab chart
checkouts, `edge-ca.pem`) and `.bootstrap-values/` have to be writable by whichever user runs the
next phase, so a phase running under `sudo` hands what it creates to the user who ran `sudo`.
Directories left behind by an older version can still be root-owned, which shows up as
`Permission denied` or git's `dubious ownership`; `sudo chown -R "$USER" .bootstrap-cache
.bootstrap-values` settles it once.

Useful commands:

```bash
./bootstrap.sh --list
./bootstrap.sh --dry-run
./bootstrap.sh --phase=40
./bootstrap.sh --from=40
```

The root marker file is:

```bash
/etc/example-internal-bootstrap-root
```

If host config does not match current `config.env`, `bootstrap-all.sh` will ask to apply root commands again.

## Uninstall

`bootstrap.sh` can reverse everything it installed:

```bash
./bootstrap.sh --uninstall --dry-run   # preview the teardown, change nothing
./bootstrap.sh --uninstall             # prompt, then tear down (or add --yes)
./bootstrap.sh --uninstall-k3s --yes   # also uninstall k3s itself (full nuke)
```

`--uninstall` removes the in-cluster workloads (Flux, GitLab + its CloudNativePG/
Valkey/Garage dependencies, ExternalDNS, the local-dns etcd/CoreDNS stack and their
PVCs, Floci with its console and namespace when enabled, cert-manager and the internal
CA when enabled, the image-pull secret, and the Cilium release when `K3S_CNI=cilium`),
then reverts the host config (resolver drop-in, `/etc/hosts` zone records, root marker,
and the CA anchor phase 25 imported) when run with root. Every step is bounded
by `timeout` and never waits (`flux uninstall` and `helm --wait` are deliberately
avoided because they hang once GitLab is unreachable); namespaces stuck in
`Terminating` get their stale Flux/CloudNativePG finalizers stripped. Run it as
`sudo ./bootstrap.sh --uninstall --yes` to also revert the host config in one go.
It is idempotent and leaves k3s itself installed. `--uninstall-k3s` additionally runs
`scripts/teardown-k3s.sh`, which removes k3s, its data, the Cilium host leftovers
(bpffs, `cilium_*` links) and the host DNS entirely.
Because it is destructive, a real run needs an interactive `y` or `--yes`; without a
TTY it refuses unless `--yes` is given.

## After bootstrapping

### Cluster access

`scripts/install-kubeconfig.sh` merges k3s's admin kubeconfig
(`/etc/rancher/k3s/k3s.yaml`) into `~/.kube/config` as the cluster, user and
context named `k3s-local` (`KUBE_CONTEXT`). It merges instead of copying, so
clusters that were already in the file survive, and a rerun refreshes the
certificates a rebuilt cluster replaced.

Two details that bite:

- k3s installs `/usr/local/bin/kubectl` as a wrapper around `k3s kubectl`, and
  while `KUBECONFIG` is unset it reads `/etc/rancher/k3s/k3s.yaml` **instead of**
  `~/.kube/config`. So `kubectl get nodes` can work while `helm list -A`, Flux or
  an IDE fail with `x509: certificate signed by unknown authority`. Run
  `export KUBECONFIG=$HOME/.kube/config` to put every client on the same file.
- The merge leaves `current-context` on whatever the file had selected, so an
  unrelated cluster stays selected. Name the context per command
  (`kubectl --context k3s-local`, `helm --kube-context k3s-local`) or export
  `KUBECTL_CONTEXT=k3s-local HELM_KUBECONTEXT=k3s-local` in your shell.

`scripts/install-kubeconfig.sh --check` exits non-zero when `~/.kube/config` no
longer matches the live cluster, which is what that `x509` error means; rerun
`./bootstrap.sh --phase=10` to fix it.

You should have:

```bash
kubectl -n gitlab get deploy,svc,pods
kubectl -n local-dns get svc,deploy,sts
kubectl -n flux-system get deploy
kubectl -n default get secret example-registry-pull
```

Records ExternalDNS published into etcd:

```bash
kubectl -n local-dns exec etcd-0 -- etcdctl --endpoints=http://127.0.0.1:2379 \
  get /skydns --prefix --keys-only
dig +short @192.168.100.5 -p 31053 gitlab.example.internal
```

GitLab:

```text
http://gitlab.example.internal
```

Registry:

```text
http://registry.example.internal
```

Project:

```text
http://gitlab.example.internal/mycoolcompany/int-example
```

## Adding a demo app later

This repo does not deploy an app. To add one later:

1. Add application source and `Dockerfile`.
2. Add `.gitlab-ci.yml` that builds/pushes to `$CI_REGISTRY_IMAGE`. A job that
   builds with `services: [docker:dind]` needs `GITLAB_RUNNER_PRIVILEGED=true`
   (the dind daemon cannot start in an unprivileged job pod).
3. Use `GIT_PUSH_TOKEN` in CI to update Flux manifests.
4. Add Flux `GitRepository` and `Kustomization` pointing at the app repo.
5. Deploy the app image with image pull secret `example-registry-pull` (phase 60
   creates it in the app namespace and in the runner's job namespace).

For a full interview demo, keep app code and pipeline in a separate repo or a different GitLab project from this infra repo.

## License

Apache-2.0. See [LICENSE](LICENSE).
