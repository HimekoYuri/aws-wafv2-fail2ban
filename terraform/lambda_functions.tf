# =============================================================================
# IP Manager Lambda関数 (TTL対応)
# =============================================================================

# IAMロール
resource "aws_iam_role" "ip_manager_lambda_role" {
  name = "fail2ban-ip-manager-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
      }
    ]
  })
}

# IAMポリシー
resource "aws_iam_role_policy" "ip_manager_lambda_policy" {
  name = "fail2ban-ip-manager-lambda-policy"
  role = aws_iam_role.ip_manager_lambda_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # ロググループ系アクション: 2027-04-26 以降は Log Group ARN でのみ認可されるため、
      # 移行期間の互換性として Log Group ARN と Log Stream ARN(:*) の両方を列挙する
      {
        Sid    = "CloudWatchLogsLogGroup"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:StartQuery",
          "logs:GetQueryResults"
        ]
        Resource = [
          "${local.logs_log_group_arn_prefix}/aws/lambda/fail2ban-ip-manager",
          "${local.logs_log_group_arn_prefix}/aws/lambda/fail2ban-ip-manager:*",
          "${local.logs_log_group_arn_prefix}${aws_cloudwatch_log_group.waf_log_group.name}",
          "${local.logs_log_group_arn_prefix}${aws_cloudwatch_log_group.waf_log_group.name}:*"
        ]
      },
      # ログストリーム系アクション: Log Stream スコープ(log-group:NAME:*)
      {
        Sid    = "CloudWatchLogsLogStream"
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "${local.logs_log_group_arn_prefix}/aws/lambda/fail2ban-ip-manager:*"
      },
      {
        Sid    = "XRayTracing"
        Effect = "Allow"
        Action = [
          "xray:PutTraceSegments",
          "xray:PutTelemetryRecords"
        ]
        Resource = "*"
      },
      {
        Sid    = "WAFv2IPSets"
        Effect = "Allow"
        Action = [
          "wafv2:GetIPSet",
          "wafv2:UpdateIPSet"
        ]
        Resource = [
          aws_wafv2_ip_set.repeat_offenders.arn,
          aws_wafv2_ip_set.heavy_offenders.arn
        ]
      },
      {
        Sid    = "CloudWatchMetrics"
        Effect = "Allow"
        Action = [
          "cloudwatch:GetMetricStatistics",
          "cloudwatch:ListMetrics"
        ]
        Resource = "*"
      }
    ]
  })
}

# Lambda ZIP
data "archive_file" "ip_manager_lambda_zip" {
  type        = "zip"
  source_file = "${path.module}/lambda/ip_manager.py"
  output_path = "${path.module}/lambda/ip_manager.zip"
}

# Lambda関数
resource "aws_lambda_function" "ip_manager" {
  filename         = data.archive_file.ip_manager_lambda_zip.output_path
  function_name    = "fail2ban-ip-manager"
  role             = aws_iam_role.ip_manager_lambda_role.arn
  handler          = "ip_manager.handler"
  runtime          = var.lambda_python_runtime
  timeout          = 120
  memory_size      = 256
  source_code_hash = data.archive_file.ip_manager_lambda_zip.output_base64sha256

  # IPセットの更新履歴を追跡できるようにX-Rayトレースを有効化する
  tracing_config {
    mode = "Active"
  }

  environment {
    variables = {
      REPEAT_OFFENDERS_IP_SET_ID   = aws_wafv2_ip_set.repeat_offenders.id
      HEAVY_OFFENDERS_IP_SET_ID    = aws_wafv2_ip_set.heavy_offenders.id
      REPEAT_OFFENDERS_IP_SET_NAME = aws_wafv2_ip_set.repeat_offenders.name
      HEAVY_OFFENDERS_IP_SET_NAME  = aws_wafv2_ip_set.heavy_offenders.name
      IP_TTL_HOURS                 = tostring(var.ip_ttl_hours)
      WAF_LOG_GROUP_NAME           = aws_cloudwatch_log_group.waf_log_group.name
    }
  }

  tags = {
    Name = "fail2ban-ip-manager"
  }

  # Lambda による無期限保持ロググループの自動作成を防ぐため、先にロググループを作成する
  depends_on = [aws_cloudwatch_log_group.ip_manager_logs]
}

# CloudWatch Log Group for Lambda
resource "aws_cloudwatch_log_group" "ip_manager_logs" {
  name              = "/aws/lambda/fail2ban-ip-manager"
  retention_in_days = 14

  tags = {
    Name = "fail2ban-ip-manager-logs"
  }
}

# SNS → Lambda 権限
resource "aws_lambda_permission" "allow_sns_ip_manager" {
  statement_id  = "AllowExecutionFromSNS"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.ip_manager.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.waf_notifications.arn
}

# SNSサブスクリプション
resource "aws_sns_topic_subscription" "ip_manager_subscription" {
  topic_arn = aws_sns_topic.waf_notifications.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.ip_manager.arn
}
