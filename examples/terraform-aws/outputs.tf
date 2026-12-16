# queue_url is the interesting output: Floci builds it from its own base URL
# (floci.baseUrl in floci/values.yaml), so this is the address a client outside the
# cluster gets handed for the queue. If it says floci.floci.svc.cluster.local, the base
# URL was never set and an SQS producer on your workstation will time out.
output "queue_url" {
  description = "SQS queue URL as Floci reports it"
  value       = aws_sqs_queue.jobs.url
}

output "queue_arn" {
  description = "SQS queue ARN, account id included"
  value       = aws_sqs_queue.jobs.arn
}

output "bucket" {
  description = "Bucket created in Floci"
  value       = aws_s3_bucket.app.bucket
}

output "table" {
  description = "DynamoDB table created in Floci"
  value       = aws_dynamodb_table.items.name
}

output "param" {
  description = "SSM parameter created in Floci"
  value       = aws_ssm_parameter.environment.name
}

output "check_with_the_aws_cli" {
  description = "Read one resource back through Floci, without Terraform"
  value       = "aws --endpoint-url ${var.floci_endpoint} s3api head-bucket --bucket ${aws_s3_bucket.app.bucket}"
}
