#!/usr/bin/env bash
# 验证脚本
#   ./scripts/test.sh invoke        用样例事件同步调用 Lambda（验证 Lambda -> 企微，不经过重试/DLQ）
#   ./scripts/test.sh invoke-async  用样例事件异步调用 Lambda（与 EventBridge 相同路径：失败重试 2 次后进入 DLQ）
#   ./scripts/test.sh dlq           查看死信队列中的消息（只查看、不删除）
#   ./scripts/test.sh e2e      创建并终止一台临时 EC2（验证 CloudTrail -> EventBridge -> Lambda -> 企微）
#                              可选: SUBNET_ID=subnet-xxx（无默认 VPC 时必填）
#   ./scripts/test.sh verify <instance-id>
#                              逐跳验证某次终止操作：EventBridge 规则触发 → Lambda 调用/重试 → DLQ（最多等待 VERIFY_TIMEOUT 秒，默认 600）
#   ./scripts/test.sh logs     查看最近 30 分钟 Lambda 日志

set -euo pipefail
source "$(dirname "$0")/lib.sh"
load_config
require_tools aws jq

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

make_sample_event() {
  resolve_identity
  local now event_id
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  event_id="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  sed -e "s/__ACCOUNT_ID__/${ACCOUNT_ID}/g" -e "s/__REGION__/${AWS_REGION}/g" \
      -e "s/__EVENT_TIME__/${now}/g" -e "s/__EVENT_ID__/${event_id}/g" \
      "$POC_DIR/events/terminate-instances-sample.json" > "$WORK_DIR/event.json"
  SAMPLE_EVENT_ID="$event_id"
}

cmd_invoke() {
  make_sample_event
  info "调用 ${FUNCTION_NAME}（样例事件，实例 ID 为虚构）"
  local fn_error
  fn_error="$(aws lambda invoke --function-name "$FUNCTION_NAME" \
    --cli-binary-format raw-in-base64-out --payload "file://$WORK_DIR/event.json" \
    --query FunctionError --output text "$WORK_DIR/out.json")"
  cat "$WORK_DIR/out.json"; echo
  if [[ "$fn_error" != "None" && -n "$fn_error" ]]; then
    die "Lambda 执行失败（${fn_error}），请运行 ./scripts/test.sh logs 查看日志"
  fi
  ok "调用成功，请检查企微群是否收到消息"
}

cmd_invoke_async() {
  make_sample_event
  local status
  status="$(aws lambda invoke --function-name "$FUNCTION_NAME" --invocation-type Event \
    --cli-binary-format raw-in-base64-out --payload "file://$WORK_DIR/event.json" \
    --query StatusCode --output text "$WORK_DIR/out.json")"
  [[ "$status" == "202" ]] || die "异步调用未被接受: StatusCode=$status"
  ok "已异步投递（eventID=${SAMPLE_EVENT_ID}）"
  info "若企微发送失败：首次执行 + 约 1 分钟后重试 + 约 2 分钟后重试，之后进入 DLQ（共约 3~4 分钟）"
  info "稍后运行 ./scripts/test.sh dlq 查看"
}

cmd_dlq() {
  local url count
  url="$(aws sqs get-queue-url --queue-name "$DLQ_NAME" --query QueueUrl --output text)"
  count="$(aws sqs get-queue-attributes --queue-url "$url" \
    --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
    --query 'Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible]' --output text)"
  info "DLQ $DLQ_NAME 消息数（可见 / 处理中）: $count"
  # VisibilityTimeout=0：只查看、不影响其他消费者，也不删除
  # 可见性超时为 0 时 SQS 可能重复返回同一条消息：多次拉取后按 MessageId 去重
  local i
  for i in 1 2 3 4 5; do
    aws sqs receive-message --queue-url "$url" --max-number-of-messages 10 --visibility-timeout 0 \
      --message-attribute-names All --attribute-names SentTimestamp --output json > "$WORK_DIR/dlq-$i.json"
  done
  jq -s '{Messages: ([.[].Messages // [] | .[]] | unique_by(.MessageId))}' "$WORK_DIR"/dlq-*.json > "$WORK_DIR/dlq.json"
  jq -r '
    (.Messages // [])[] | (.Body | fromjson) as $b |
    if $b.requestContext then
      "[Lambda OnFailure] 条件=\($b.requestContext.condition) 调用次数=\($b.requestContext.approximateInvokeCount) " +
      "eventName=\($b.requestPayload.detail.eventName) eventID=\($b.requestPayload.detail.eventID)\n" +
      "    实例: \([$b.requestPayload.detail.requestParameters.instancesSet.items[]?.instanceId] | join(",")) " +
      "UA: \($b.requestPayload.detail.userAgent // "-" | .[0:50])\n" +
      "    错误: \($b.responsePayload.errorType // "-"): \($b.responsePayload.errorMessage // "-")"
    else
      "[EventBridge DLQ] eventName=\($b.detail.eventName // "-") eventID=\($b.detail.eventID // "-") " +
      "错误=\(.MessageAttributes.ERROR_CODE.StringValue // "-"): \(.MessageAttributes.ERROR_MESSAGE.StringValue // "-")"
    end' "$WORK_DIR/dlq.json"
}

metric_sum() {  # namespace metric dimName dimValue startISO endISO
  aws cloudwatch get-metric-statistics --namespace "$1" --metric-name "$2" \
    --dimensions "Name=$3,Value=$4" --start-time "$5" --end-time "$6" \
    --period 60 --statistics Sum --query 'sum(Datapoints[].Sum)' --output text 2>/dev/null \
    | sed -e 's/^None$/0/' -e 's/\.0$//'
}

cmd_verify() {
  local iid="${1:-}" timeout="${VERIFY_TIMEOUT:-600}"
  [[ "$iid" == i-* ]] || die "用法: $0 verify <instance-id>"
  local start_ms start_iso url deadline
  start_ms=$(( ($(date +%s) - 3600) * 1000 ))
  start_iso="$(date -u -r $(( start_ms / 1000 )) +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$(( start_ms / 1000 ))" +%Y-%m-%dT%H:%M:%SZ)"
  url="$(aws sqs get-queue-url --queue-name "$DLQ_NAME" --query QueueUrl --output text)"
  deadline=$(( $(date +%s) + timeout ))

  info "验证实例 $iid 的通知链路（最长等待 ${timeout}s）"
  local received=0 dlq_hit="" i
  while :; do
    # ① Lambda 是否收到该实例的事件（每次执行/重试都会打印一条 received）
    received="$(aws logs filter-log-events --log-group-name "$LOG_GROUP" --start-time "$start_ms" \
      --filter-pattern "\"received\" \"$iid\"" --query 'events[].eventId' --output text 2>/dev/null | wc -w | tr -d ' ')"
    # ② DLQ 中是否已有该实例的失败事件
    for i in 1 2 3; do
      aws sqs receive-message --queue-url "$url" --max-number-of-messages 10 --visibility-timeout 0 \
        --output json > "$WORK_DIR/v-$i.json"
    done
    dlq_hit="$(jq -s --arg iid "$iid" '[.[].Messages // [] | .[]] | unique_by(.MessageId)
      | map(.Body | fromjson | select(([.requestPayload.detail.requestParameters.instancesSet.items[]?.instanceId]
                                      + [.detail.requestParameters.instancesSet.items[]?.instanceId]) | index($iid)))
      | first // empty' "$WORK_DIR"/v-*.json)"
    printf '  %s  Lambda 执行次数=%s  DLQ=%s\n' "$(date +%H:%M:%S)" "$received" "$([[ -n "$dlq_hit" ]] && echo 已到达 || echo 未到达)"
    [[ -n "$dlq_hit" ]] && break
    (( $(date +%s) >= deadline )) && break
    sleep 15
  done

  local end_iso; end_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo
  info "CloudWatch 指标（近 60 分钟，指标本身有 1~3 分钟延迟）"
  printf '  EventBridge 规则 %s: TriggeredRules=%s Invocations=%s FailedInvocations=%s InvocationsSentToDlq=%s\n' "$RULE_NAME" \
    "$(metric_sum AWS/Events TriggeredRules RuleName "$RULE_NAME" "$start_iso" "$end_iso")" \
    "$(metric_sum AWS/Events Invocations RuleName "$RULE_NAME" "$start_iso" "$end_iso")" \
    "$(metric_sum AWS/Events FailedInvocations RuleName "$RULE_NAME" "$start_iso" "$end_iso")" \
    "$(metric_sum AWS/Events InvocationsSentToDlq RuleName "$RULE_NAME" "$start_iso" "$end_iso")"
  printf '  Lambda %s: Invocations=%s Errors=%s AsyncEventsReceived=%s DestinationDeliveryFailures=%s\n' "$FUNCTION_NAME" \
    "$(metric_sum AWS/Lambda Invocations FunctionName "$FUNCTION_NAME" "$start_iso" "$end_iso")" \
    "$(metric_sum AWS/Lambda Errors FunctionName "$FUNCTION_NAME" "$start_iso" "$end_iso")" \
    "$(metric_sum AWS/Lambda AsyncEventsReceived FunctionName "$FUNCTION_NAME" "$start_iso" "$end_iso")" \
    "$(metric_sum AWS/Lambda DestinationDeliveryFailures FunctionName "$FUNCTION_NAME" "$start_iso" "$end_iso")"
  echo
  info "本次实例 $iid 的逐跳结论"
  if (( received > 0 )); then
    ok "① CloudTrail → EventBridge 规则匹配 → Lambda：Lambda 收到事件，共执行 ${received} 次"
  else
    warn "① Lambda 未收到 $iid 的事件（检查 Trail、规则 pattern、实例所在区域）"
  fi
  if [[ -n "$dlq_hit" ]]; then
    echo "$dlq_hit" | jq -r '"\u001b[1;32m[ OK ]\u001b[0m ② 失败事件已进入 DLQ：" +
      (if .requestContext then "Lambda OnFailure, 条件=\(.requestContext.condition), 调用次数=\(.requestContext.approximateInvokeCount)\n       错误: \(.responsePayload.errorMessage | .[0:80])\n       eventID=\(.requestPayload.detail.eventID) 操作人=\(.requestPayload.detail.userIdentity.arn)"
       else "EventBridge DLQ（Lambda 未被调用）" end)'
  else
    warn "② 等待 ${timeout}s 后 DLQ 中仍没有 $iid（Lambda 重试未结束、或发送成功了）"
  fi
}

cmd_e2e() {
  resolve_identity
  local subnet_args=()
  if [[ -n "${SUBNET_ID:-}" ]]; then
    subnet_args=(--subnet-id "$SUBNET_ID")
  else
    local default_vpc
    default_vpc="$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)"
    [[ "$default_vpc" != "None" ]] || die "该区域没有默认 VPC，请设置 SUBNET_ID=subnet-xxx 后重试"
  fi

  cat <<EOF

端到端测试将在 账号 $ACCOUNT_ID / $AWS_REGION:
  - 创建 1 台 t4g.nano（Amazon Linux 2023，无密钥对，Tag Purpose=${PREFIX}-poc）
  - 实例 running 后立即终止该实例（只会终止本脚本创建的这一台）
EOF
  confirm "确认执行?"

  local instance_id
  instance_id="$(aws ec2 run-instances \
    --image-id resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64 \
    --instance-type t4g.nano --count 1 ${subnet_args[@]+"${subnet_args[@]}"} \
    --metadata-options HttpTokens=required \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${PREFIX}-poc},{Key=Purpose,Value=${PREFIX}-poc}]" \
    --query 'Instances[0].InstanceId' --output text)"
  ok "已创建: ${instance_id}，等待 running..."
  aws ec2 wait instance-running --instance-ids "$instance_id"

  aws ec2 terminate-instances --instance-ids "$instance_id" >/dev/null
  ok "已终止: ${instance_id}（$(date '+%H:%M:%S')）"
  info "CloudTrail -> EventBridge 通常有 1~5 分钟延迟，请关注企微群"
  info "逐跳验证: ./scripts/test.sh verify $instance_id"
}

cmd_logs() {
  aws logs tail "$LOG_GROUP" --since 30m --format short
}

case "${1:-}" in
  invoke) cmd_invoke ;;
  invoke-async) cmd_invoke_async ;;
  dlq)    cmd_dlq ;;
  e2e)    cmd_e2e ;;
  verify) shift; cmd_verify "$@" ;;
  logs)   cmd_logs ;;
  *) echo "用法: $0 {invoke|invoke-async|dlq|e2e|verify <instance-id>|logs}"; exit 1 ;;
esac
