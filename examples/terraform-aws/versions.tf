# The AWS provider, pointed at Floci instead of AWS. Nothing else here is Floci-specific:
# no Floci provider, no Floci resources, so the same HCL applies to a real account.
#
# Phase 45 writes a terraform.tfvars next to this file with floci_endpoint filled in, so a
# plain `terraform plan` needs nothing but the provider download:
#
#   terraform init
#   terraform plan
#
# Override it for one run with -var floci_endpoint=http://localhost:4566 (plus
# `kubectl -n floci port-forward deploy/floci 4566:4566`). Exporting AWS_ENDPOINT_URL does not
# override anything here: see the note in variables.tf.

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.31, < 7.0"
    }
  }

  # Local state by default, so `terraform init` needs nothing but the provider download.
  # Phase 45 writes a backend_s3.tf here (from floci/backend-s3.tf.tmpl) that keeps the
  # state in Floci too; its bucket and lock table already exist because the phase created
  # them. Rename that file to go back to local state.
}

provider "aws" {
  region = var.aws_region

  # Any credentials work, but the key's 12 digits are the account Floci isolates
  # resources by: keep it equal to FLOCI_DEFAULT_ACCOUNT_ID or the next `apply` will
  # look into an empty account and want to recreate everything.
  access_key = var.aws_account_id
  secret_key = "test"

  # An emulator has no STS to validate against, no EC2 metadata to read and no account
  # summary to ask for, so these three calls have to be turned off - otherwise the
  # provider spends its first seconds talking to the real AWS control plane.
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true

  # Floci answers on one host and one port, so buckets must be addressed by path:
  # <bucket>.floci.<zone> has no record in the private zone (it has no wildcard).
  s3_use_path_style = true

  # One line per service the configuration uses; anything left out goes to real AWS.
  # The list of what Floci implements: https://floci.io/floci/services/
  endpoints {
    dynamodb       = var.floci_endpoint
    lambda         = var.floci_endpoint
    s3             = var.floci_endpoint
    secretsmanager = var.floci_endpoint
    sns            = var.floci_endpoint
    sqs            = var.floci_endpoint
    ssm            = var.floci_endpoint
    sts            = var.floci_endpoint
  }
}
