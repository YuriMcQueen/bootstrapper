# Terraform/OpenTofu against Floci: the same AWS provider, the same HCL, a local endpoint.

This directory is a normal Terraform root module. The only things that make it local are the
`endpoints` block in `versions.tf`, which one variable feeds, and the state backend: delete
the first, rename the second, and the same HCL applies to a real account.

Phase 45 (`FLOCI_ENABLED=true`) installs Floci; `bootstrap-all.sh` prints its URL at the
end of the phase and phase 90 repeats it.

## Run it

```bash
cd examples/terraform-aws
terraform init          # its state backend is already configured too, see below
terraform plan          # creates 8 resources
terraform apply
terraform output        # queue_url is Floci's own base URL, see outputs.tf
terraform plan          # "No changes": the emulator kept what the first apply created
```

No exports needed: phase 45 writes `terraform.tfvars` in this directory with
`floci_endpoint` set to your `FLOCI_URL`, because an explicit `endpoints` block outranks
`AWS_ENDPOINT_URL` and exporting that variable alone would leave every call going to the
fallback address (the comment in `variables.tf` spells out the trap). For one run, override
the variable instead:

```bash
terraform plan -var floci_endpoint=http://localhost:4566   # with kubectl port-forward
```

Read one back without Terraform, and prove the emulator is the one answering (`FLOCI_URL`
from `config.env`, printed by phase 45; it carries no port when `FLOCI_PORT=80`):

```bash
export FLOCI_URL=http://floci.<your private zone>      # ...:4566 with the default port
aws --endpoint-url "$FLOCI_URL" s3api head-bucket --bucket bootstrapper-demo-app
aws --endpoint-url "$FLOCI_URL" sqs get-queue-url --queue-name bootstrapper-demo-jobs
aws --endpoint-url "$FLOCI_URL" dynamodb scan --table-name bootstrapper-demo-items
curl -sS "$FLOCI_URL/_floci/health"
```

The web console is at `$FLOCI_URL/_app` and lists the same resources.

Tear it down:

```bash
terraform destroy
```

## From a machine that is not on the LAN

`FLOCI_URL` only resolves where the private zone from phase 20 does. Anywhere else
forward the port and use the default endpoint:

```bash
kubectl -n floci port-forward deploy/floci 4566:4566    # the container's port, whatever
                                                        # FLOCI_PORT is set to
terraform init -reconfigure -backend-config=endpoint=http://localhost:4566 \
               -backend-config=dynamodb_endpoint=http://localhost:4566
terraform plan -var floci_endpoint=http://localhost:4566
```

`-reconfigure` is needed because the generated `backend_s3.tf` names the cluster-side host,
which is exactly the thing this machine cannot resolve; the two `-backend-config` lines point
Terraform's own state at the forwarded port. `-var` overrides the generated
`terraform.tfvars`, which also names that host.

The queue URL in `terraform output` still names the cluster-side host, because Floci
builds it from `floci.baseUrl`. That is the knob (`FLOCI_URL` in `config.env`) that decides
what any client is handed for SQS, presigned S3 URLs and Lambda invoke URLs.

## State in Floci too

Phase 45 writes `backend_s3.tf` into this directory from `floci/backend-s3.tf.tmpl`, with
your Floci address already filled in, and it creates the two objects that file points at:
the state bucket (`FLOCI_TF_STATE_BUCKET`, default `tfstate`) and the lock table
(`FLOCI_TF_LOCK_TABLE`, default `tflock`). Both have to exist before `terraform init`,
because init cannot create the backend it is about to use.

The address is spelled out in that file because a backend block cannot reference variables.
Phase 45 renders `terraform.tfvars` from the same value, so the state backend and the
provider always point at the same place. Edit either file and the phase stops touching it (it
recognises its own output by the first comment line); delete it to have it regenerated, or
rename `backend_s3.tf` to keep state in a local file instead. To change the backend's endpoint
for one command instead of editing anything:

```bash
terraform init -reconfigure -backend-config=endpoint=$FLOCI_URL \
               -backend-config=dynamodb_endpoint=$FLOCI_URL
```

Moving state that an earlier run left in a local file:

```bash
terraform init -migrate-state
```

With `FLOCI_SEED_TF_BACKEND=false`, create the two objects yourself:

```bash
kubectl -n floci exec deploy/floci -- env \
  AWS_ACCESS_KEY_ID=000000000000 AWS_SECRET_ACCESS_KEY=test AWS_REGION=us-east-1 \
  AWS_ENDPOINT_URL=http://127.0.0.1:4566 \
  aws s3api create-bucket --bucket tfstate
```

## What to know before you write your own configuration

- **Every service needs its own `endpoints` line.** A service that is missing there is
  sent to real AWS, quietly. What Floci implements: <https://floci.io/floci/services/>.
- **`s3_use_path_style = true`** (and `use_path_style` in the backend) is required: the
  private zone has no wildcard, so `<bucket>.floci.<zone>` never resolves.
- **The access key is the account.** Floci isolates resources by the 12 digits of the key,
  so `access_key` must stay `000000000000` (`FLOCI_DEFAULT_ACCOUNT_ID`); change it and an
  `apply` sees an empty account and plans to recreate everything.
- **`skip_credentials_validation`, `skip_metadata_api_check`,
  `skip_requesting_account_id`** keep the provider from calling the real AWS control plane
  before it does anything local.
- **Lambda** runs its execution environments as pods (`FLOCI_LAMBDA_EXECUTOR=kubernetes`),
  because there is no Docker daemon in this cluster. An `aws_lambda_function` therefore
  needs a runtime image Floci can pull, and the code goes to S3 or inline zip as usual.
- **State survives** an `apply` followed by a reboot: `FLOCI_STORAGE_MODE=hybrid` flushes
  to the `FLOCI_STORAGE_SIZE` PVC. Set `FLOCI_PERSISTENCE=false` only if losing the
  emulated cloud on every pod replacement is acceptable.
- **What that does not cover** is a pod that never shut down: `kubectl delete pod --force
  --grace-period=0`, an OOM kill or a node that loses power comes back from the last snapshot,
  so resources created since it are gone from Floci while OpenTofu still lists them. The tell is
  a `terraform plan` that wants to create a stack you already applied. Decide which side is
  right, then either `terraform apply` to rebuild the emulator or `terraform state rm` what
  should stay gone. The state file itself lives in the emulated S3 bucket, so a reset that
  reaches `tfstate` takes the state with it - the phase recreates the bucket, never the object
  inside it.
- **OpenTofu** works the same way: it speaks the same provider protocol, and Floci's own
  compatibility suite runs both.

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `dial tcp 127.0.0.1:4566: connect: connection refused` while reading the state (`Failed to get existing workspaces`) | The backend block still holds the fallback address: an old hand-made `backend_s3.tf` (phase 45 only writes it when it recognises its own marker), or `FLOCI_URL` changed since. Rerun phase 45, or pass `-backend-config=endpoint=...` as above. |
| `dial tcp 127.0.0.1:4566` during `plan`/`apply` although `AWS_ENDPOINT_URL` is exported | The provider's `endpoints` block is explicit configuration and outranks the environment, so it kept the fallback in `variables.tf`. `terraform.tfvars` (written by phase 45) is what sets it; check that file, or pass `-var floci_endpoint=...`. |
| `Connection refused` on the endpoint | The LoadBalancer address is not assigned yet: `kubectl -n floci get svc -l app.kubernetes.io/name=floci`. Until it is, use `port-forward`. |
| `could not resolve floci...` while the Service has an address | The A record is published from the Service annotation `external-dns.alpha.kubernetes.io/hostname` (a key ExternalDNS ignores silently otherwise): `kubectl -n floci get svc floci -o jsonpath='{.metadata.annotations}'`, then wait one `--interval` (30s). The private zone is also only reachable on this host and the LAN: elsewhere use `port-forward`. |
| `PermanentRedirect` / `SecondLevelDomainOverride` / a bucket URL that 404s | Path-style addressing is off: `s3_use_path_style = true`. |
| `No such host` for a bucket in the *hostname* | Same cause: virtual-host addressing needs a wildcard the zone does not have. |
| `The security token included in the request is invalid` | Credentials were not skipped, so STS was asked: keep the three `skip_*` flags. |
| `ResourceNotFoundException` on `terraform init` | The state bucket or lock table does not exist: see “State in Floci too”. |
| Everything plans to be recreated | The account id changed (`access_key`, or `FLOCI_DEFAULT_ACCOUNT_ID`), or the pod lost its data (`FLOCI_PERSISTENCE`). |
| `terraform apply` works, an SDK client gets a queue URL it cannot reach | `floci.baseUrl` is the in-cluster Service address: set `FLOCI_URL` and rerun phase 45. |
| After changing `FLOCI_PORT`/`FLOCI_URL`, `plan` reports the SQS queue as gone and wants to recreate it | Floci puts its base URL inside the ids it hands back (`aws_sqs_queue`'s id is the `QueueUrl`), so the ids in the state no longer exist under the new URL. Rerun phase 45, `terraform init -reconfigure` (the backend's endpoint moved with it) and let `apply` recreate them: the same objects, spelled differently. |
| `Could not connect to the endpoint URL` from inside a container, while the same command works on the host | Docker's bridge network cannot reach this cluster's LoadBalancer or node-port addresses (the host answers for them through Cilium's eBPF datapath on the host interface, and forwarded traffic from `docker0` is not part of that path — `192.168.100.70:80` fails the same way as `floci.<zone>`, so it is not a Floci problem). This example is meant to run on the host; in a container use `docker run --network=host`. |
| `error: x509: certificate signed by unknown authority` on an https endpoint | The certificate from phase 25 is fine; this machine has not imported its CA. Copy `EDGE_TLS_CA_FILE` there and import it (`scripts/trust-edge-ca.sh`, or the per-OS one-liners in the top-level README). |
