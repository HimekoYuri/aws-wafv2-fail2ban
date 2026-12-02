# AWS WAFv2 Advanced Fail2ban Integration

AWS WAFv2を使用した高度なfail2ban機能とIP管理システム

## 概要

AWS WAFv2を使用してfail2banのような機能を実現し、CloudFront + S3で構成されたWebサイトのセキュリティを強化するソリューションです。

**TerraformとCloudFormationの両方に対応**

## 2026年12月 更新内容

- Lambda ランタイム: デフォルトを `python3.14` (Amazon Linux 2023) に変更。許可値は `python3.12` / `python3.13` / `python3.14` / `python3.15`
- Terraform AWS Provider を `~> 6.73` (v6) に更新 (Terraform `>= 1.6` は据え置き)
  - `data.aws_region.current` は v6 で非推奨の `.name` ではなく `.region` を使用
  - パーティション取得用に `data.aws_partition.current` を追加
- IAM (CloudWatch Logs) の最小権限化
  - 従来の `arn:aws:logs:*:ACCOUNT:*` を廃止し、パーティション・リージョン・アカウント・ロググループ名を特定したARNに限定
  - 対象: 各Lambda自身のロググループ (`/aws/lambda/fail2ban-ip-manager`, `/aws/lambda/waf-slack-notifier`, `/aws/lambda/waf-teams-notifier`)、および IP Manager のクエリ対象 `aws-waf-logs-fail2ban`
  - 各Lambda自身のロググループに対しては `logs:CreateLogStream` / `logs:PutLogEvents` のみを許可。ロググループは IaC で先に作成するため、`logs:CreateLogGroup` は3つの Lambda 実行ロールすべてから削除しました (ロググループ削除時に保持期間なし(無期限)で自動再作成される副作用も防止)
  - IP Manager の `logs:StartQuery` / `logs:GetQueryResults` は WAF ロググループ `aws-waf-logs-fail2ban` のみを対象 (Sid: `CloudWatchLogsInsightsQuery`)
- WAFログ用ロググループ名を AWS WAF の命名規則 (`aws-waf-logs-` で始まる) に合わせて `aws-waf-logs-fail2ban` に変更
  - IP Manager Lambda はクエリ対象ロググループ名を環境変数 `WAF_LOG_GROUP_NAME` から取得 (未設定時のデフォルトは `aws-waf-logs-fail2ban`)
- Lambda のロググループ (`/aws/lambda/...`) を IaC 管理に。これまで保持期間が無期限だった通知 Lambda (Slack/Teams) と、CloudFormation の IP Manager は 30 日に設定。既存の設定(WAFログ 30 日、Terraform の IP Manager 14 日)は変更なし
  - Lambda が初回実行時に「無期限保持」のロググループを自動作成しないよう、ロググループを Lambda より先に作成 (Terraform: `depends_on` / CloudFormation: `DependsOn`)
- **2027-04-26 の CloudWatch Logs 認可変更への対応**
  - 2027-04-26 以降、ロググループ系アクション (`logs:StartQuery`, `logs:GetQueryResults` 等) は Log Group ARN (`...:log-group:NAME`) でのみ認可され、Log Stream ARN (`...:log-group:NAME:*`) では認可されなくなります
  - 本構成で該当するのは IP Manager の WAF ログに対する Logs Insights クエリ (`logs:StartQuery` / `logs:GetQueryResults`) のみです。このステートメントには、移行期間の互換性のため `log-group:aws-waf-logs-fail2ban` と `log-group:aws-waf-logs-fail2ban:*` の両方を列挙しています
  - `logs:CreateLogStream` / `logs:PutLogEvents` は従来どおり Log Stream スコープ (`log-group:NAME:*`) の別ステートメントに分離しています

### 移行時の注意 (python3.11 の削除)

- `python3.11` は Amazon Linux 2 ベースで 2027-06-30 に非推奨となるため、許可値から削除しました
- `terraform.tfvars` や CloudFormation の `parameters.json` で `python3.11` を指定している場合、Terraform の validation / CloudFormation の `AllowedValues` でエラーになります。`python3.14` (推奨) などに変更してからデプロイしてください
- ランタイム変更時は Lambda 関数の更新が発生します。事前に `terraform plan` / 変更セットで差分を確認してください

### 移行時の注意 (WAFログ用ロググループ名の変更)

- WAFログ用ロググループ名を旧名称 `/aws/wafv2/fail2ban` から `aws-waf-logs-fail2ban` に変更したため、デプロイ時にロググループが**置換 (削除→再作成)** されます
- **旧ロググループ内の既存ログは新ロググループへ移行されません**。保管が必要な場合は、デプロイ前に S3 へのエクスポート (`aws logs create-export-task`) 等で退避してください
- 置換後、WAF ログの出力先も新ロググループに切り替わります

### 移行時の注意 (Lambda ロググループの IaC 管理化)

- Lambda が過去の実行時にロググループ (`/aws/lambda/fail2ban-ip-manager`, `/aws/lambda/waf-slack-notifier`, `/aws/lambda/waf-teams-notifier`) を自動作成済みの環境では、`terraform apply` 時に `ResourceAlreadyExistsException` (already exists) エラーになる場合があります
- その場合は、既存ロググループを Terraform の管理下に取り込んでから `terraform plan` / `terraform apply` を実行してください

```bash
cd terraform
# 既に存在するロググループのみ実行してください
terraform import aws_cloudwatch_log_group.ip_manager_logs /aws/lambda/fail2ban-ip-manager
terraform import 'aws_cloudwatch_log_group.slack_notifier_logs[0]' /aws/lambda/waf-slack-notifier
terraform import 'aws_cloudwatch_log_group.teams_notifier_logs[0]' /aws/lambda/waf-teams-notifier
```

- **`logs:CreateLogGroup` を Lambda 実行ロールから削除しました。ロググループが無い状態では Lambda はログを出力できないため、ロググループは必ず IaC (Terraform / CloudFormation) で作成してください**。手動でロググループを削除した場合は、`terraform apply` / スタック更新で再作成してください

#### CloudFormation で既存ロググループと衝突する場合

CloudFormation でも同名のロググループが既に存在するとスタック更新が失敗します (`... already exists`)。以下のいずれかで対応してください。コマンド例のスタック名 `aws-wafv2-fail2ban` は `cloudformation/deploy.sh` の既定値です。

**案A: 既存ログが不要 (または退避済み) の場合 — 削除してからスタック更新**

```bash
# (任意) 事前に S3 へエクスポートして退避する
#   - 出力先バケットは同一リージョンで、logs.amazonaws.com からの書き込みを許可するバケットポリシーが必要です
#   - エクスポートタスクは同時実行数に制限があります。完了を待ってから次を実行してください
aws logs create-export-task \
  --task-name export-fail2ban-ip-manager \
  --log-group-name /aws/lambda/fail2ban-ip-manager \
  --from 0 \
  --to "$(($(date +%s) * 1000))" \
  --destination <エクスポート先S3バケット名> \
  --destination-prefix lambda-logs/fail2ban-ip-manager
aws logs describe-export-tasks --task-id <上記で返された taskId>

# 既存ロググループを削除 (衝突しているものだけ。ログは復元できません)
# ※ 削除したら間を空けずに、直後のスタック更新を実行してください
aws logs delete-log-group --log-group-name /aws/lambda/fail2ban-ip-manager
aws logs delete-log-group --log-group-name /aws/lambda/waf-slack-notifier
aws logs delete-log-group --log-group-name /aws/lambda/waf-teams-notifier

# スタック更新 (削除の直後に実行する)
cd cloudformation && ./deploy.sh
```

> **注意: 削除してもスタック更新が完了するまでは、Lambda によるロググループの自動作成が起こり得ます。**
> スタック更新が完了するまでは、既存の (旧) Lambda 実行ロールに `logs:CreateLogGroup` が残っています。そのため、削除後に Lambda が1回でも実行されると、保持期間なし (無期限) でロググループが再作成され、スタック更新が再び `... already exists` で衝突します。
>
> - ロググループの削除は、スタック更新 (`./deploy.sh` / `aws cloudformation update-stack`) の**直前**に行い、削除の直後にスタック更新を実行してください
> - Lambda (IP Manager / Slack / Teams 通知) は CloudWatch アラーム → SNS 経由で起動されます。攻撃検知などでアラームが発報し、Lambda が実行されうる間は作業を避けてください
> - それでも再作成されて衝突した場合は、もう一度ロググループを削除してから、すぐにスタック更新を再実行してください
> - スタック更新完了後は `logs:CreateLogGroup` が削除されるため、自動作成は起こりません (代わりに、ロググループが無いと Lambda はログを出力できません)

**案B: 既存ログを残す場合 — リソースインポートでスタックに取り込む**

`AWS::Logs::LogGroup` はリソースインポートに対応しています。ただし、以下の制約があります (詳細は AWS 公式ドキュメント [リソースのインポート](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/resource-import.html) / [既存リソースのインポート](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/resource-import-existing-stack.html) を確認してください)。

- インポート対象リソースには、テンプレートで `DeletionPolicy` の指定が必要です
- インポート用チェンジセット (`--change-set-type IMPORT`) には、インポート対象リソース以外の変更 (Lambda・IAM ロール・WAF ロググループ名の変更など) を含められません

そのため、「1. インポート専用テンプレートでインポート → 2. 通常のテンプレートで update-stack」の順で実施します。

1. インポート専用テンプレートを作成し、インポートを実行する

   - **現在デプロイ済みのテンプレート** (今回の変更前のもの) をベースに、インポート対象のロググループリソースだけを追加します。それ以外のリソースは変更しないでください
   - 追加するロググループには `DeletionPolicy: Retain` を指定します。プロパティは既存リソースの実際の状態に合わせて `LogGroupName` のみとし、`RetentionInDays` / `Tags` は手順2で反映します (インポート時のテンプレートに含めると、手順2で差分にならず保持期間が設定されない可能性があるため)
   - Slack/Teams は、Webhook を設定していて既存ロググループがある場合のみ追加します (`Condition: HasSlackWebhook` / `HasTeamsWebhook` も付けてください)

   ```bash
   # 現在のテンプレートを取得して import-template.yaml のベースにする (以降 cloudformation ディレクトリで実行)
   cd cloudformation
   aws cloudformation get-template \
     --stack-name aws-wafv2-fail2ban \
     --template-stage Original \
     --query TemplateBody --output text > import-template.yaml
   ```

   `import-template.yaml` の `Resources:` に追加する例:

   ```yaml
     IPManagerLogGroup:
       Type: AWS::Logs::LogGroup
       DeletionPolicy: Retain
       Properties:
         LogGroupName: /aws/lambda/fail2ban-ip-manager
   ```

   `resources-to-import.json` の例 (既存のものだけ列挙してください):

   ```json
   [
     {
       "ResourceType": "AWS::Logs::LogGroup",
       "LogicalResourceId": "IPManagerLogGroup",
       "ResourceIdentifier": { "LogGroupName": "/aws/lambda/fail2ban-ip-manager" }
     },
     {
       "ResourceType": "AWS::Logs::LogGroup",
       "LogicalResourceId": "SlackNotifierLogGroup",
       "ResourceIdentifier": { "LogGroupName": "/aws/lambda/waf-slack-notifier" }
     },
     {
       "ResourceType": "AWS::Logs::LogGroup",
       "LogicalResourceId": "TeamsNotifierLogGroup",
       "ResourceIdentifier": { "LogGroupName": "/aws/lambda/waf-teams-notifier" }
     }
   ]
   ```

   ```bash
   aws cloudformation create-change-set \
     --stack-name aws-wafv2-fail2ban \
     --change-set-name import-lambda-log-groups \
     --change-set-type IMPORT \
     --template-body file://import-template.yaml \
     --resources-to-import file://resources-to-import.json \
     --parameters file://parameters.json \
     --capabilities CAPABILITY_NAMED_IAM
   # parameters.json は、デプロイ済みスタックの実際のパラメータ値と一致させること
   # (異なると、インポート以外の変更が混ざってチェンジセットが失敗する)
   # 変更内容が Import のみであることを確認してから実行する
   aws cloudformation describe-change-set \
     --stack-name aws-wafv2-fail2ban --change-set-name import-lambda-log-groups
   aws cloudformation execute-change-set \
     --stack-name aws-wafv2-fail2ban --change-set-name import-lambda-log-groups
   aws cloudformation wait stack-import-complete --stack-name aws-wafv2-fail2ban
   ```

2. 通常のテンプレート (`cloudformation/waf-fail2ban.yaml`) でスタックを更新する

   ```bash
   ./deploy.sh   # cloudformation ディレクトリで実行。内部で update-stack を実行
   ```

   - この更新で `RetentionInDays` / `Tags`、IAM ポリシー、Lambda などの変更が反映されます
   - 通常のテンプレートのロググループには `DeletionPolicy` を指定していないため、更新後は既定の動作 (スタック削除時にロググループも削除) になります。ログを残したい場合はテンプレート側で `DeletionPolicy: Retain` を検討してください

- WAF ロググループ (`aws-waf-logs-fail2ban`) は名称変更により新規作成されるため、インポートは不要です

## 2026年4月 最新化内容

- OWASP Top 10:2026対応 (SSRF統合、サプライチェーン、AI脅威)
- AI駆動攻撃・自動化ツール検知パターン追加
- NoSQLインジェクション、GraphQLインジェクション、Log4Shell対策
- プロトタイプ汚染、エンコーディング回避攻撃対策
- HTTP Flood / Slowloris対策 (大量ヘッダー検知)
- Terraform `>= 1.6` / AWS Provider `~> 5.80` 対応
- CloudFormation: Teams通知、IP Manager Lambda、段階的制裁を統合
- Lambda: Python 3.13、型ヒント、構造化ログ、TTL自動期限切れ
- Teams通知: Adaptive Card形式 (MessageCard非推奨対応)
- rate_based_statement構文バグ修正 (and_statement内不可の制約対応)
- 正規表現パターンのエスケープ修正
- IAMポリシーの最小権限化

## プロジェクト構成

```
aws-wafv2-fail2ban/
├── terraform/              # Terraformファイル
│   ├── main.tf            # レガシーWAF ACL (後方互換)
│   ├── advanced_rules.tf  # 高度なWAFルール (メイン)
│   ├── pattern_sets.tf    # 正規表現パターン定義
│   ├── ip_sets.tf         # IP Set定義
│   ├── advanced_alarms.tf # CloudWatchアラーム
│   ├── notifications.tf   # SNS + Slack + Teams通知
│   ├── lambda_functions.tf # IP Manager Lambda
│   ├── lambda/            # Lambda関数ソース
│   └── terraform.tfvars.example
├── cloudformation/         # CloudFormationファイル
│   ├── waf-fail2ban.yaml  # 統合テンプレート
│   ├── parameters.json    # パラメータ
│   └── deploy.sh          # デプロイスクリプト
├── scripts/               # 運用スクリプト
└── Makefile
```

## 主要機能

### 攻撃パターン検知
- SQLインジェクション (UNION-based, stacked, blind)
- XSS (DOM-based, reflected, stored, SVG)
- ディレクトリトラバーサル + エンコーディング回避
- コマンドインジェクション
- SSRF (AWS metadata, GCP, Azure)
- NoSQLインジェクション / プロトタイプ汚染
- GraphQLインジェクション / イントロスペクション乱用
- Log4Shell / JNDI系攻撃
- HTTP Flood / Slowloris (大量ヘッダー)

### AI駆動攻撃対策 (2026年新規)
- AI自動スキャナ検知 (GPT-crawler, LLM-agent等)
- 自動化エクスプロイトツール検知
- ヘッドレスブラウザ / Playwright / Crawl4AI検知

### 段階的制裁システム
- Stage 1: 警告 (Count) → アラート発生
- Stage 2: 軽度制限 (Block) → 再犯者リスト追加
- Stage 3: 再犯者制限 → 重度犯罪者リスト追加
- Stage 4: 重度犯罪者制限 → 最重度制裁

### 自動IP管理
- Lambda関数による動的IP Set更新
- TTL自動期限切れ (デフォルト24時間)
- WAFv2 OptimisticLock リトライ対応

## クイックスタート

### Terraform
```bash
cp terraform/terraform.tfvars.example terraform/terraform.tfvars
# terraform.tfvarsを編集
make init
make plan
make apply
```

### CloudFormation
```bash
# parameters.jsonを編集
cd cloudformation
./deploy.sh
```

## デプロイ後の確認

デプロイ後に、実環境の設定を **読み取り専用** で確認するスクリプトを用意しています (リソースの作成・変更・削除は行いません)。

```bash
# 既定リージョンは us-east-1。AWS_PROFILE は任意
AWS_REGION=us-east-1 AWS_PROFILE=<プロファイル名> make verify
# または
AWS_REGION=us-east-1 ./scripts/verify-post-deploy.sh
```

確認内容 (各項目を PASS / FAIL / SKIP で表示し、FAIL が1件でもあれば終了コード 1):

1. WAF ロググループ `aws-waf-logs-fail2ban` の存在と保持期間 (`retentionInDays`)
2. IP Manager Lambda (`fail2ban-ip-manager`) の環境変数 `WAF_LOG_GROUP_NAME` が `aws-waf-logs-fail2ban` であること (`get-function-configuration` は全環境変数を取得しますが、`--query` でクライアント側で `WAF_LOG_GROUP_NAME` のみを抽出して表示します。他の値は表示しません)
3. IP Manager の実行ロールで `logs:StartQuery` / `logs:GetQueryResults` が、WAF ロググループの Log Group ARN (`...:log-group:aws-waf-logs-fail2ban`、`:*` なし) に対して `allowed` になること (`aws iam simulate-principal-policy`)
4. Lambda ロググループ (`/aws/lambda/fail2ban-ip-manager`, `/aws/lambda/waf-slack-notifier`, `/aws/lambda/waf-teams-notifier`) の存在と保持期間。Slack/Teams はロググループが無い場合、対応する Lambda 関数 (`waf-slack-notifier` / `waf-teams-notifier`) の有無を確認し、関数があるのにロググループが無ければ FAIL (`logs:CreateLogGroup` 削除により Lambda がログを書けない状態)、関数も無ければ SKIP (未デプロイ扱い)
5. 名前に `fail2ban` を含む Web ACL (CLOUDFRONT スコープ) の Logging Configuration の出力先が `aws-waf-logs-fail2ban` であること (Web ACL が見つからなければ SKIP。`list-web-acls` のページネーションには未対応のため、Web ACL が100件を超える環境では取りこぼす可能性があります)

- AWS CLI のエラーメッセージを表示する際は、12桁のアカウントIDを `************` に伏せて表示します

- 実行には `sts:GetCallerIdentity`, `logs:DescribeLogGroups`, `lambda:GetFunctionConfiguration`, `iam:SimulatePrincipalPolicy`, `wafv2:ListWebACLs`, `wafv2:GetLoggingConfiguration` の読み取り権限が必要です
- 2027-04-26 の認可変更後も `logs:StartQuery` が通るかは、項目3の simulate で事前に確認できます。実際のクエリ実行は、WAF ログが出力されてから CloudWatch Logs Insights (または IP Manager Lambda の実行ログ) で確認してください

## 設定項目

| 変数 | デフォルト | 説明 |
|------|-----------|------|
| count_threshold | 100 | Stage 1 警告閾値 |
| rate_limit_requests | 500 | Stage 2 ブロック閾値 |
| ip_ttl_hours | 24 | IP自動期限切れ (時間) |
| lambda_python_runtime | python3.14 | Lambda Pythonバージョン (python3.12 / 3.13 / 3.14 / 3.15) |
| enable_ai_attack_protection | true | AI攻撃対策 |
| enable_api_abuse_protection | true | API乱用対策 |
