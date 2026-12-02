#!/bin/bash
#
# デプロイ後の確認スクリプト (読み取り専用)
#
# Terraform / CloudFormation でデプロイした後、以下を確認する。
# リソースの作成・変更・削除は一切行わない (describe / get / list / simulate のみ)。
#   1. WAF ロググループ aws-waf-logs-fail2ban の存在と保持期間
#   2. IP Manager Lambda の環境変数 WAF_LOG_GROUP_NAME
#   3. IP Manager ロールで logs:StartQuery / logs:GetQueryResults が
#      WAF ロググループの Log Group ARN (":*" なし) に対して許可されるか (IAM ポリシーシミュレーター)
#   4. Lambda ロググループ (/aws/lambda/...) の存在と保持期間
#   5. WAF の Logging Configuration の出力先が WAF ロググループであること
#
# 使い方:
#   AWS_REGION=us-east-1 AWS_PROFILE=my-profile ./scripts/verify-post-deploy.sh
#
# 環境変数:
#   AWS_REGION  ... Lambda / ロググループのリージョン (既定: us-east-1)
#   AWS_PROFILE ... 使用する AWS CLI プロファイル (任意)
#
# 終了コード: FAIL が 1 件以上あれば 1、それ以外は 0

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_REGION
if [ -n "${AWS_PROFILE:-}" ]; then
    export AWS_PROFILE
fi
# 確認結果をページャーに渡さない
export AWS_PAGER=""

WAF_LOG_GROUP_NAME="aws-waf-logs-fail2ban"
IP_MANAGER_FUNCTION="fail2ban-ip-manager"
IP_MANAGER_LOG_GROUP="/aws/lambda/fail2ban-ip-manager"
SLACK_LOG_GROUP="/aws/lambda/waf-slack-notifier"
TEAMS_LOG_GROUP="/aws/lambda/waf-teams-notifier"
# CLOUDFRONT スコープの WAF は us-east-1 でのみ操作可能
WAF_REGION="us-east-1"
WEB_ACL_NAME_KEYWORD="fail2ban"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

# Functions
pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo -e "${GREEN}[PASS]${NC} $*"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    echo -e "${RED}[FAIL]${NC} $*"
}

skip() {
    SKIP_COUNT=$((SKIP_COUNT + 1))
    echo -e "${YELLOW}[SKIP]${NC} $*"
}

info() {
    echo -e "${BLUE}$*${NC}"
}

show_help() {
    sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'
}

check_prerequisites() {
    info "🔍 Checking prerequisites..."

    if ! command -v aws &> /dev/null; then
        echo -e "${RED}❌ AWS CLI is not installed${NC}"
        exit 1
    fi

    # 認証情報の確認 (アカウントID/ARN は表示しない)
    if ! CALLER_ARN=$(aws sts get-caller-identity --query 'Arn' --output text 2>/dev/null); then
        echo -e "${RED}❌ AWS CLI is not configured (sts get-caller-identity failed)${NC}"
        exit 1
    fi
    ACCOUNT_ID=$(aws sts get-caller-identity --query 'Account' --output text)
    # arn:<partition>:... からパーティションを取得 (aws / aws-cn / aws-us-gov)
    PARTITION=$(echo "$CALLER_ARN" | cut -d: -f2)

    echo -e "${GREEN}✅ Prerequisites check passed${NC} (region: ${AWS_REGION}${AWS_PROFILE:+, profile: ${AWS_PROFILE}})"
    echo ""
}

# ロググループの存在と保持期間を確認する
#   $1: ロググループ名
#   $2: 存在しない場合に SKIP とするなら "optional"
check_log_group() {
    local name="$1"
    local mode="${2:-required}"
    local result retention

    # 前方一致検索の結果から完全一致のみ抽出する
    if ! result=$(aws logs describe-log-groups \
        --region "$AWS_REGION" \
        --log-group-name-prefix "$name" \
        --query "logGroups[?logGroupName=='${name}'].[logGroupName, to_string(retentionInDays)]" \
        --output text 2>&1); then
        fail "${name}: describe-log-groups failed: ${result}"
        return
    fi

    if [ -z "$result" ]; then
        if [ "$mode" = "optional" ]; then
            skip "${name}: log group not found (not deployed)"
        else
            fail "${name}: log group not found"
        fi
        return
    fi

    retention=$(echo "$result" | cut -f2)
    if [ "$retention" = "null" ] || [ -z "$retention" ]; then
        fail "${name}: exists, but retentionInDays is not set (never expire)"
    else
        pass "${name}: exists, retentionInDays=${retention}"
    fi
}

# 1. WAF ロググループ
check_waf_log_group() {
    info "1. WAF log group"
    check_log_group "$WAF_LOG_GROUP_NAME"
    echo ""
}

# 2. IP Manager Lambda の環境変数 (WAF_LOG_GROUP_NAME のみ取得し、他の値は取得・表示しない)
check_ip_manager_env() {
    info "2. IP Manager Lambda environment (WAF_LOG_GROUP_NAME)"
    local value

    if ! value=$(aws lambda get-function-configuration \
        --region "$AWS_REGION" \
        --function-name "$IP_MANAGER_FUNCTION" \
        --query 'Environment.Variables.WAF_LOG_GROUP_NAME' \
        --output text 2>&1); then
        fail "${IP_MANAGER_FUNCTION}: get-function-configuration failed: ${value}"
        echo ""
        return
    fi

    if [ "$value" = "$WAF_LOG_GROUP_NAME" ]; then
        pass "${IP_MANAGER_FUNCTION}: WAF_LOG_GROUP_NAME=${value}"
    elif [ "$value" = "None" ] || [ -z "$value" ]; then
        fail "${IP_MANAGER_FUNCTION}: WAF_LOG_GROUP_NAME is not set"
    else
        fail "${IP_MANAGER_FUNCTION}: WAF_LOG_GROUP_NAME=${value} (expected: ${WAF_LOG_GROUP_NAME})"
    fi
    echo ""
}

# 3. IAM ポリシーシミュレーターで Logs Insights クエリの許可を確認
check_ip_manager_query_permission() {
    info "3. IP Manager role: logs:StartQuery / logs:GetQueryResults (IAM policy simulator)"
    local role_arn resource_arn result action decision

    if ! role_arn=$(aws lambda get-function-configuration \
        --region "$AWS_REGION" \
        --function-name "$IP_MANAGER_FUNCTION" \
        --query 'Role' \
        --output text 2>/dev/null); then
        skip "${IP_MANAGER_FUNCTION}: function not found, cannot resolve role ARN"
        echo ""
        return
    fi

    # 2027-04-26 以降の認可方式に合わせ、Log Group ARN (":*" なし) で評価する
    resource_arn="arn:${PARTITION}:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:${WAF_LOG_GROUP_NAME}"

    if ! result=$(aws iam simulate-principal-policy \
        --policy-source-arn "$role_arn" \
        --action-names logs:StartQuery logs:GetQueryResults \
        --resource-arns "$resource_arn" \
        --query 'EvaluationResults[].[EvalActionName, EvalDecision]' \
        --output text 2>&1); then
        fail "simulate-principal-policy failed: ${result}"
        echo ""
        return
    fi

    while IFS=$'\t' read -r action decision; do
        [ -z "$action" ] && continue
        if [ "$decision" = "allowed" ]; then
            pass "${action} on log-group:${WAF_LOG_GROUP_NAME} => ${decision}"
        else
            fail "${action} on log-group:${WAF_LOG_GROUP_NAME} => ${decision}"
        fi
    done <<< "$result"
    echo ""
}

# 4. Lambda ロググループ
check_lambda_log_groups() {
    info "4. Lambda log groups"
    check_log_group "$IP_MANAGER_LOG_GROUP"
    # 通知 Lambda は Webhook 未設定時はデプロイされないため、存在しなければ SKIP
    check_log_group "$SLACK_LOG_GROUP" optional
    check_log_group "$TEAMS_LOG_GROUP" optional
    echo ""
}

# 5. WAF Logging Configuration の出力先
check_waf_logging_configuration() {
    info "5. WAF logging configuration (scope: CLOUDFRONT, region: ${WAF_REGION})"
    local acls name arn result found=0 matched=0

    if ! acls=$(aws wafv2 list-web-acls \
        --scope CLOUDFRONT \
        --region "$WAF_REGION" \
        --query "WebACLs[?contains(Name, '${WEB_ACL_NAME_KEYWORD}')].[Name, ARN]" \
        --output text 2>&1); then
        fail "list-web-acls failed: ${acls}"
        echo ""
        return
    fi

    if [ -z "$acls" ]; then
        skip "no web ACL whose name contains '${WEB_ACL_NAME_KEYWORD}'"
        echo ""
        return
    fi

    while IFS=$'\t' read -r name arn; do
        [ -z "$name" ] && continue
        found=$((found + 1))
        if ! result=$(aws wafv2 get-logging-configuration \
            --region "$WAF_REGION" \
            --resource-arn "$arn" \
            --query 'LoggingConfiguration.LogDestinationConfigs' \
            --output text 2>&1); then
            if [[ "$result" == *WAFNonexistentItemException* ]]; then
                echo "       ${name}: logging configuration not set"
            else
                fail "${name}: get-logging-configuration failed: ${result}"
            fi
            continue
        fi
        # 出力先は Log Group ARN (末尾 ":*" が付く場合もある)
        if grep -Eq ":log-group:${WAF_LOG_GROUP_NAME}(:\*)?$" <<< "${result//$'\t'/$'\n'}"; then
            matched=$((matched + 1))
            pass "${name}: logs to ${WAF_LOG_GROUP_NAME}"
        else
            echo "       ${name}: logs to another destination: ${result}"
        fi
    done <<< "$acls"

    if [ "$matched" -eq 0 ]; then
        fail "none of ${found} web ACL(s) logs to ${WAF_LOG_GROUP_NAME}"
    fi
    echo ""
}

show_summary() {
    info "📊 Summary: PASS=${PASS_COUNT} FAIL=${FAIL_COUNT} SKIP=${SKIP_COUNT}"
    if [ "$FAIL_COUNT" -gt 0 ]; then
        echo -e "${RED}❌ Post-deploy verification failed${NC}"
        exit 1
    fi
    echo -e "${GREEN}✅ Post-deploy verification passed${NC}"
}

main() {
    case "${1:-}" in
        -h|--help)
            show_help
            exit 0
            ;;
    esac

    echo -e "${BLUE}🔎 Post-deploy verification (read-only)${NC}"
    echo ""
    check_prerequisites
    check_waf_log_group
    check_ip_manager_env
    check_ip_manager_query_permission
    check_lambda_log_groups
    check_waf_logging_configuration
    show_summary
}

main "$@"
