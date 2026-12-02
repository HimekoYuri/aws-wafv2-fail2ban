# Shared data sources for common AWS resources

data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

data "aws_partition" "current" {}

locals {
  # CloudWatch Logs のロググループARNプレフィックス（パーティション・リージョン・アカウントを特定）
  # 例: arn:aws:logs:us-east-1:123456789012:log-group:
  logs_log_group_arn_prefix = "arn:${data.aws_partition.current.partition}:logs:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:log-group:"
}
