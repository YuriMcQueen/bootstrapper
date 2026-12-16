variable "floci_endpoint" {
  description = <<-EOT
    Floci's AWS endpoint: FLOCI_URL, i.e. http://floci.<your zone> in config.env.
    Phase 45 writes a terraform.tfvars next to this file that sets it, so `terraform plan`
    needs no arguments and no exports. The default is the port-forward address:
      kubectl -n floci port-forward deploy/floci 4566:4566

    Why an export is not enough: the provider's `endpoints` block in versions.tf is explicit
    configuration, and explicit configuration outranks AWS_ENDPOINT_URL and friends. Setting
    this variable in the environment (TF_VAR_floci_endpoint) works; exporting only
    AWS_ENDPOINT_URL leaves every call going to the default below, which is how a run ends up
    at `dial tcp 127.0.0.1:4566: connect: connection refused` while looking configured.
  EOT
  type        = string
  default     = "http://localhost:4566"
}

variable "aws_region" {
  description = "Region to emulate. Match FLOCI_DEFAULT_REGION."
  type        = string
  default     = "us-east-1"
}

variable "aws_account_id" {
  description = "12 digits. Floci treats the access key as the account, so this is FLOCI_DEFAULT_ACCOUNT_ID."
  type        = string
  default     = "000000000000"
}

variable "name" {
  description = "Prefix for every resource name in this example."
  type        = string
  default     = "bootstrapper-demo"
}
