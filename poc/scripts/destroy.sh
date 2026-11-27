#!/usr/bin/env bash
# 清理 POC 创建的资源（仅删除 deploy.sh 按命名规则创建的资源，不动 CloudTrail）

set -euo pipefail
source "$(dirname "$0")/lib.sh"
load_config
require_tools aws

resolve_identity
cat <<EOF

即将删除 账号 $ACCOUNT_ID / $AWS_REGION 中的以下资源:
  EventBridge 规则 : $RULE_NAME
  Lambda          : $FUNCTION_NAME
  IAM Role        : ${ROLE_NAME}（含内联策略 ${ROLE_POLICY_NAME}）
  Log Group       : $LOG_GROUP
  SQS DLQ         : ${DLQ_NAME}（队列中的失败事件一并删除）
删除后高危操作通知将停止。
EOF
confirm "确认删除?"

try() { local desc="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else warn "$desc: 跳过（不存在或无权限）"; fi; }

try "移除规则目标"      aws events remove-targets --rule "$RULE_NAME" --ids notifier
try "删除规则"          aws events delete-rule --name "$RULE_NAME"
try "删除 Lambda"       aws lambda delete-function --function-name "$FUNCTION_NAME"
try "删除内联策略"      aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name "$ROLE_POLICY_NAME"
try "删除 IAM Role"     aws iam delete-role --role-name "$ROLE_NAME"
try "删除 Log Group"    aws logs delete-log-group --log-group-name "$LOG_GROUP"
if DLQ_URL="$(aws sqs get-queue-url --queue-name "$DLQ_NAME" --query QueueUrl --output text 2>/dev/null)"; then
  try "删除 SQS DLQ"    aws sqs delete-queue --queue-url "$DLQ_URL"
else
  warn "删除 SQS DLQ: 跳过（不存在）"
fi
