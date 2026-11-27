#!/usr/bin/env bash
# 部署：EventBridge 规则 (TerminateInstances) -> Lambda -> 企业微信 Webhook
# 纯 AWS CLI 实现，可重复执行（幂等：已存在的资源会被更新）
#
# 用法:
#   WECOM_WEBHOOK_URL='https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=xxx' ./scripts/deploy.sh
#   ./scripts/deploy.sh            # 首次部署未设置 WECOM_WEBHOOK_URL 时交互输入；更新时不设置则保留原值
# 可选环境变量:
#   AUTO_APPROVE=1        跳过确认
#   SKIP_TRAIL_CHECK=1    跳过 CloudTrail 前置检查（例如组织 Trail 在成员账号无法查询状态时）

set -euo pipefail
source "$(dirname "$0")/lib.sh"
load_config
require_tools aws jq zip

WORK_DIR="$(mktemp -d)"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

resolve_identity
cat <<EOF

即将在以下环境部署高危操作通知 POC:
  账号      : $ACCOUNT_ID
  调用身份  : $CALLER_ARN
  区域      : $AWS_REGION
  将创建/更新: IAM Role $ROLE_NAME
              Lambda  $FUNCTION_NAME
              Rule    $RULE_NAME (default event bus)
              LogGroup $LOG_GROUP (保留 ${LOG_RETENTION_DAYS} 天)
              SQS DLQ $DLQ_NAME (保留 14 天)
EOF
confirm "确认继续?"

# ---------------------------------------------------------------------------
step "1/6 检查 CloudTrail（EventBridge 接收 API 调用事件的前提）"
if [[ "${SKIP_TRAIL_CHECK:-0}" == "1" ]]; then
  warn "已跳过 CloudTrail 检查"
else
  TRAIL_OK=""
  TRAILS="$(aws cloudtrail describe-trails --include-shadow-trails \
    --query "trailList[?IsMultiRegionTrail==\`true\` || HomeRegion=='${AWS_REGION}'].TrailARN" --output text)"
  for t in $TRAILS; do
    if [[ "$(aws cloudtrail get-trail-status --name "$t" --query IsLogging --output text 2>/dev/null || true)" == "True" ]]; then
      TRAIL_OK="$t"; break
    fi
  done
  if [[ -z "$TRAIL_OK" ]]; then
    die "未找到覆盖 ${AWS_REGION} 且处于 logging 状态的 Trail。请先创建 Trail（参见 docs/02 文档 §2），或确认存在组织 Trail 后以 SKIP_TRAIL_CHECK=1 重新执行"
  fi
  ok "Trail: $TRAIL_OK"
fi

# ---------------------------------------------------------------------------
step "2/6 企业微信 Webhook（写入 Lambda 环境变量 WECOM_WEBHOOK_URL）"
if [[ -z "${WECOM_WEBHOOK_URL:-}" ]]; then
  # 更新部署时沿用函数上已有的值（不打印）
  WECOM_WEBHOOK_URL="$(aws lambda get-function-configuration --function-name "$FUNCTION_NAME" \
    --query 'Environment.Variables.WECOM_WEBHOOK_URL' --output text 2>/dev/null || true)"
  [[ "$WECOM_WEBHOOK_URL" == "None" ]] && WECOM_WEBHOOK_URL=""
  if [[ -n "$WECOM_WEBHOOK_URL" ]]; then
    ok "沿用 Lambda 上已有的 Webhook"
  else
    read -r -s -p "请输入企业微信群机器人 Webhook URL: " WECOM_WEBHOOK_URL; echo
  fi
fi
[[ "$WECOM_WEBHOOK_URL" == https://qyapi.weixin.qq.com/cgi-bin/webhook/send\?key=* ]] \
  || die "Webhook URL 格式不正确，应为 https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=..."
# 通过环境变量传给 jq，避免 URL 出现在进程参数里；文件权限 600，退出时删除
WEBHOOK="$WECOM_WEBHOOK_URL" IGN="$IGNORE_INVOKED_BY" jq -n \
  '{Variables: {WECOM_WEBHOOK_URL: env.WEBHOOK, IGNORE_INVOKED_BY: env.IGN, LOG_LEVEL: "INFO"}}' \
  > "$WORK_DIR/env.json"
chmod 600 "$WORK_DIR/env.json"
unset WECOM_WEBHOOK_URL
ok "Webhook 格式校验通过"

# ---------------------------------------------------------------------------
step "3/6 CloudWatch Logs: $LOG_GROUP / SQS DLQ"
aws logs create-log-group --log-group-name "$LOG_GROUP" --tags "$TAGS_KV" 2>/dev/null \
  && ok "已创建" || info "已存在"
aws logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days "$LOG_RETENTION_DAYS"

info "SQS 死信队列: $DLQ_NAME"
# 同一个队列接收两类失败：
#   ① Lambda 异步调用最终失败（OnFailure destination，经 Lambda 执行角色写入）
#   ② EventBridge 无法调用 Lambda（目标 DeadLetterConfig，经队列策略授权 events.amazonaws.com）
RULE_ARN_EXPECTED="arn:aws:events:${AWS_REGION}:${ACCOUNT_ID}:rule/${RULE_NAME}"
DLQ_URL="$(aws sqs create-queue --queue-name "$DLQ_NAME" \
  --attributes MessageRetentionPeriod=1209600,SqsManagedSseEnabled=true \
  --tags "$TAGS_KV" --query QueueUrl --output text)"
DLQ_ARN="$(aws sqs get-queue-attributes --queue-url "$DLQ_URL" --attribute-names QueueArn \
  --query Attributes.QueueArn --output text)"
jq -n --arg q "$DLQ_ARN" --arg rule "$RULE_ARN_EXPECTED" '{
  Version: "2012-10-17",
  Statement: [{Sid: "AllowEventBridgeRuleDLQ", Effect: "Allow",
    Principal: {Service: "events.amazonaws.com"}, Action: "sqs:SendMessage", Resource: $q,
    Condition: {ArnEquals: {"aws:SourceArn": $rule}}}]
}' | jq -c '{Policy: (. | tostring)}' > "$WORK_DIR/queue-attrs.json"
aws sqs set-queue-attributes --queue-url "$DLQ_URL" --attributes "file://$WORK_DIR/queue-attrs.json"
ok "DLQ: $DLQ_ARN"

# ---------------------------------------------------------------------------
step "4/6 IAM Role: ${ROLE_NAME}（最小权限：写自身日志 + 向 DLQ 发送失败事件）"
LOG_GROUP_ARN="arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:${LOG_GROUP}"
jq -n --arg logArn "${LOG_GROUP_ARN}:*" --arg q "$DLQ_ARN" '{
  Version: "2012-10-17",
  Statement: [
    {Sid: "WriteOwnLogs", Effect: "Allow",
     Action: ["logs:CreateLogStream", "logs:PutLogEvents"], Resource: $logArn},
    {Sid: "SendFailedEventsToDLQ", Effect: "Allow", Action: "sqs:SendMessage", Resource: $q}
  ]}' > "$WORK_DIR/role-policy.json"

ROLE_CREATED=0
if ROLE_ARN="$(aws iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text 2>/dev/null)"; then
  aws iam update-assume-role-policy --role-name "$ROLE_NAME" \
    --policy-document "file://$POC_DIR/policies/lambda-trust-policy.json"
  info "已存在: $ROLE_ARN"
else
  ROLE_ARN="$(aws iam create-role --role-name "$ROLE_NAME" \
    --description "Execution role for ${FUNCTION_NAME}" \
    --assume-role-policy-document "file://$POC_DIR/policies/lambda-trust-policy.json" \
    --tags "Key=Project,Value=${PREFIX}" --query Role.Arn --output text)"
  ROLE_CREATED=1
  ok "已创建: $ROLE_ARN"
fi
aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name "$ROLE_POLICY_NAME" \
  --policy-document "file://$WORK_DIR/role-policy.json"
ok "已写入内联策略 $ROLE_POLICY_NAME"

# ---------------------------------------------------------------------------
step "5/6 Lambda: $FUNCTION_NAME"
(cd "$POC_DIR/lambda" && zip -q -j "$WORK_DIR/function.zip" handler.py)

if aws lambda get-function --function-name "$FUNCTION_NAME" >/dev/null 2>&1; then
  aws lambda update-function-code --function-name "$FUNCTION_NAME" \
    --zip-file "fileb://$WORK_DIR/function.zip" >/dev/null
  aws lambda wait function-updated-v2 --function-name "$FUNCTION_NAME"
  aws lambda update-function-configuration --function-name "$FUNCTION_NAME" \
    --role "$ROLE_ARN" --handler handler.lambda_handler --runtime python3.13 \
    --timeout 15 --memory-size 128 --environment "file://$WORK_DIR/env.json" >/dev/null
  aws lambda wait function-updated-v2 --function-name "$FUNCTION_NAME"
  ok "已更新代码与配置"
else
  [[ "$ROLE_CREATED" == "1" ]] && info "等待新建 IAM Role 生效..."
  for attempt in $(seq 1 10); do
    if OUT="$(aws lambda create-function --function-name "$FUNCTION_NAME" \
        --runtime python3.13 --architectures arm64 --handler handler.lambda_handler \
        --role "$ROLE_ARN" --zip-file "fileb://$WORK_DIR/function.zip" \
        --timeout 15 --memory-size 128 --environment "file://$WORK_DIR/env.json" \
        --description "High-risk operation notifier -> WeCom" \
        --tags "$TAGS_KV" 2>&1)"; then
      break
    fi
    if [[ "$OUT" == *"cannot be assumed"* || "$OUT" == *"InvalidParameterValueException"* ]] && (( attempt < 10 )); then
      sleep 6; continue
    fi
    die "创建 Lambda 失败: $OUT"
  done
  aws lambda wait function-active-v2 --function-name "$FUNCTION_NAME"
  ok "已创建"
fi
FUNCTION_ARN="$(aws lambda get-function --function-name "$FUNCTION_NAME" --query Configuration.FunctionArn --output text)"
# 异步调用：失败后重试 2 次（间隔约 1 分钟、2 分钟），仍失败则投递到 DLQ
jq -n --arg q "$DLQ_ARN" '{OnFailure: {Destination: $q}}' > "$WORK_DIR/destination.json"
for attempt in $(seq 1 10); do
  if OUT="$(aws lambda put-function-event-invoke-config --function-name "$FUNCTION_NAME" \
      --maximum-retry-attempts 2 --maximum-event-age-in-seconds 3600 \
      --destination-config "file://$WORK_DIR/destination.json" 2>&1)"; then
    break
  fi
  # 新写入的 sqs:SendMessage 权限可能尚未生效
  (( attempt < 10 )) && { sleep 6; continue; }
  die "配置 OnFailure destination 失败: $OUT"
done
ok "异步失败目标 → $DLQ_NAME"

# ---------------------------------------------------------------------------
step "6/6 EventBridge 规则: $RULE_NAME"
RULE_ARN="$(aws events put-rule --name "$RULE_NAME" \
  --event-pattern "file://$POC_DIR/event-patterns/ec2-terminate-instances.json" \
  --state ENABLED --description "High-risk op: EC2 TerminateInstances -> ${FUNCTION_NAME}" \
  --query RuleArn --output text)"
ok "规则: $RULE_ARN"

aws lambda remove-permission --function-name "$FUNCTION_NAME" --statement-id "$PERMISSION_SID" >/dev/null 2>&1 || true
aws lambda add-permission --function-name "$FUNCTION_NAME" --statement-id "$PERMISSION_SID" \
  --action lambda:InvokeFunction --principal events.amazonaws.com \
  --source-arn "$RULE_ARN" --source-account "$ACCOUNT_ID" >/dev/null
ok "已授权规则调用 Lambda"

jq -n --arg arn "$FUNCTION_ARN" \
  --arg q "$DLQ_ARN" \
  '[{Id: "notifier", Arn: $arn, RetryPolicy: {MaximumRetryAttempts: 4, MaximumEventAgeInSeconds: 3600},
     DeadLetterConfig: {Arn: $q}}]' \
  > "$WORK_DIR/targets.json"
FAILED="$(aws events put-targets --rule "$RULE_NAME" --targets "file://$WORK_DIR/targets.json" \
  --query FailedEntryCount --output text)"
[[ "$FAILED" == "0" ]] || die "put-targets 失败条目数: $FAILED"
ok "已绑定目标 Lambda"

cat <<EOF

部署完成。下一步:
  1) 发送测试消息（不涉及真实实例）: ./scripts/test.sh invoke
  2) 端到端验证（创建并终止一台 t4g.nano）: ./scripts/test.sh e2e
  3) 查看 Lambda 日志: ./scripts/test.sh logs
  4) 查看死信队列: ./scripts/test.sh dlq
EOF
