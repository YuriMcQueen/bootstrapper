# Ordinary AWS resources. `terraform apply` creates them inside Floci; a second
# `terraform apply` reports "No changes", which is the point: the emulator kept the
# state of the first run across pod restarts (FLOCI_STORAGE_MODE + persistence) and the
# plan is stable.

resource "aws_s3_bucket" "app" {
  bucket        = "${var.name}-app"
  force_destroy = true
}

resource "aws_s3_bucket_versioning" "app" {
  bucket = aws_s3_bucket.app.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_sqs_queue" "jobs" {
  name                       = "${var.name}-jobs"
  visibility_timeout_seconds = 30
  message_retention_seconds  = 3600
}

resource "aws_sns_topic" "events" {
  name = "${var.name}-events"
}

# Wiring SNS to SQS needs a queue policy that trusts the topic, and the delivery is
# asynchronous, so it is left out of an example whose job is the provider wiring. The
# endpoints block in versions.tf already routes both services to Floci:
#
#   resource "aws_sqs_queue_policy" "jobs" {
#     queue_url = aws_sqs_queue.jobs.id
#     policy = jsonencode({
#       Version = "2012-10-17"
#       Statement = [{
#         Effect    = "Allow"
#         Action    = "sqs:SendMessage"
#         Resource  = aws_sqs_queue.jobs.arn
#         Principal = { Service = "sns.amazonaws.com" }
#         Condition = { ArnEquals = { "aws:SourceArn" = aws_sns_topic.events.arn } }
#       }]
#     })
#   }
#
#   resource "aws_sns_topic_subscription" "jobs" {
#     topic_arn = aws_sns_topic.events.arn
#     protocol  = "sqs"
#     endpoint  = aws_sqs_queue.jobs.arn
#   }

resource "aws_dynamodb_table" "items" {
  name         = "${var.name}-items"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }
}

resource "aws_ssm_parameter" "environment" {
  name  = "/${var.name}/environment"
  type  = "String"
  value = "local"
}

resource "aws_secretsmanager_secret" "demo" {
  name = "${var.name}/demo"
}

resource "aws_secretsmanager_secret_version" "demo" {
  secret_id     = aws_secretsmanager_secret.demo.id
  secret_string = "local"
}
