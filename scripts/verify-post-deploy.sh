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
#      (Slack / Teams 通知はロググループが無い場合、Lambda 関数があれば FAIL、無ければ SKIP)
#   5. WAF の Logging Configuration の出力先が WAF ロググループであること
#
# 注意:
#   - Lambda の環境変数は get-function-configuration で全件取得されるが、
#     --query でクライアント側で WAF_LOG_GROUP_NAME のみを抽出して表示する (他の値は表示しない)
#   - wafv2 list-web-acls のページネーション (NextMarker) には対応していない。
#     Web ACL が 100 件を超える環境では、2 ページ目以降の Web ACL を取りこぼす
#   - AWS CLI のエラーメッセージは 12 桁のアカウントIDを伏せて表示する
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
SLACK_FUNCTION="waf-slack-notifier"
TEAMS_FUNCTION="waf-teams-notifier"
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
    # 2 行目から最初の非コメント行の直前までを表示する
    awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

# 12 桁のアカウントIDを伏せる (AWS CLI のエラーメッセージ表示用)
redact() {
    printf '%s' "$*" | sed -E 's/[0-9]{12}/************/g'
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
#   $2: ロググループが無い場合に Lambda 関数の有無で FAIL / SKIP を判定するなら、
#       その Lambda 関数名 (省略時はロググループ必須)
check_log_group() {
    local name="$1"
    local function_name="${2:-}"
    local result retention

    # 前方一致検索の結果から完全一致のみ抽出する
    if ! result=$(aws logs describe-log-groups \
        --region "$AWS_REGION" \
        --log-group-name-prefix "$name" \
        --query "logGroups[?logGroupName=='${name}'].[logGroupName, to_string(retentionInDays)]" \
        --output text 2>&1); then
        fail "${name}: describe-log-groups failed: $(redact "$result")"
        return
    fi

    if [ -z "$result" ]; then
        if [ -n "$function_name" ]; then
            check_function_without_log_group "$name" "$function_name"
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

# ロググループが無い場合に、対応する Lambda 関数の有無を確認する
#   関数あり => FAIL (logs:CreateLogGroup 削除により Lambda がログを書けない状態)
#   関数なし => SKIP (未デプロイ)
#   $1: ロググループ名, $2: Lambda 関数名
check_function_without_log_group() {
    local name="$1"
    local function_name="$2"
    local result

    if result=$(aws lambda get-function-configuration \
        --region "$AWS_REGION" \
        --function-name "$function_name" \
        --query 'FunctionName' \
        --output text 2>&1); then
        fail "${name}: log group not found, but function ${function_name} exists (Lambda cannot write logs without logs:CreateLogGroup)"
    elif [[ "$result" == *ResourceNotFoundException* ]]; then
        skip "${name}: log group not found and function ${function_name} not found (not deployed)"
    else
        fail "${name}: log group not found, and get-function-configuration for ${function_name} failed: $(redact "$result")"
    fi
}

# 1. WAF ロググループ
check_waf_log_group() {
    info "1. WAF log group"
    check_log_group "$WAF_LOG_GROUP_NAME"
    echo ""
}

# 2. IP Manager Lambda の環境変数
#    get-function-configuration は全環境変数を取得するが、--query でクライアント側で
#    WAF_LOG_GROUP_NAME のみを抽出して表示する (他の値は表示しない)
check_ip_manager_env() {
    info "2. IP Manager Lambda environment (WAF_LOG_GROUP_NAME)"
    local value

    if ! value=$(aws lambda get-function-configuration \
        --region "$AWS_REGION" \
        --function-name "$IP_MANAGER_FUNCTION" \
        --query 'Environment.Variables.WAF_LOG_GROUP_NAME' \
        --output text 2>&1); then
        fail "${IP_MANAGER_FUNCTION}: get-function-configuration failed: $(redact "$value")"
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
    local seen_start_query=0 seen_get_query_results=0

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
        fail "simulate-principal-policy failed: $(redact "$result")"
        echo ""
        return
    fi

    # 評価結果が 0 件の場合は確認できていないため FAIL
    if [ -z "$result" ] || [ "$result" = "None" ]; then
        fail "simulate-principal-policy returned no evaluation results"
        echo ""
        return
    fi

    while IFS=$'\t' read -r action decision; do
        [ -z "$action" ] && continue
        case "$action" in
            logs:StartQuery) seen_start_query=1 ;;
            logs:GetQueryResults) seen_get_query_results=1 ;;
        esac
        if [ "$decision" = "allowed" ]; then
            pass "${action} on log-group:${WAF_LOG_GROUP_NAME} => ${decision}"
        else
            fail "${action} on log-group:${WAF_LOG_GROUP_NAME} => ${decision}"
        fi
    done <<< "$result"

    # 期待する 2 アクションが両方とも評価結果に含まれていることを確認
    if [ "$seen_start_query" -eq 0 ]; then
        fail "logs:StartQuery is missing from simulate-principal-policy results"
    fi
    if [ "$seen_get_query_results" -eq 0 ]; then
        fail "logs:GetQueryResults is missing from simulate-principal-policy results"
    fi
    echo ""
}

# 4. Lambda ロググループ
check_lambda_log_groups() {
    info "4. Lambda log groups"
    check_log_group "$IP_MANAGER_LOG_GROUP"
    # 通知 Lambda は Webhook 未設定時はデプロイされない。
    # ロググループが無い場合、関数があれば FAIL、関数も無ければ SKIP
    check_log_group "$SLACK_LOG_GROUP" "$SLACK_FUNCTION"
    check_log_group "$TEAMS_LOG_GROUP" "$TEAMS_FUNCTION"
    echo ""
}

# 5. WAF Logging Configuration の出力先
check_waf_logging_configuration() {
    info "5. WAF logging configuration (scope: CLOUDFRONT, region: ${WAF_REGION})"
    local acls name arn result found=0 matched=0

    # 注意: list-web-acls のページネーション (NextMarker) には未対応。100 件を超える Web ACL は取りこぼす

    if ! acls=$(aws wafv2 list-web-acls \
        --scope CLOUDFRONT \
        --region "$WAF_REGION" \
        --query "WebACLs[?contains(Name, '${WEB_ACL_NAME_KEYWORD}')].[Name, ARN]" \
        --output text 2>&1); then
        fail "list-web-acls failed: $(redact "$acls")"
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
                fail "${name}: get-logging-configuration failed: $(redact "$result")"
            fi
            continue
        fi
        # 出力先は Log Group ARN (末尾 ":*" が付く場合もある)
        if grep -Eq ":log-group:${WAF_LOG_GROUP_NAME}(:\*)?$" <<< "${result//$'\t'/$'\n'}"; then
            matched=$((matched + 1))
            pass "${name}: logs to ${WAF_LOG_GROUP_NAME}"
        else
            echo "       ${name}: logs to another destination: $(redact "$result")"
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
