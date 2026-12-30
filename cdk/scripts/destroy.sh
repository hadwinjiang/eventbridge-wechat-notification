#!/usr/bin/env bash
# 全部删除：删除当前账号中的高危操作告警（Stack、Webhook 参数、规则启用方式参数、FlashDuty 参数）
#
# 用法:
#   ./scripts/destroy.sh               # 自动找出本账号所有已部署 HighRiskOps 的区域，全部删除
#   ./scripts/destroy.sh eu-west-1     # 只删除指定区域
#
# 删除后告警立即停止，DLQ 中的失败事件一并删除。不会删除 CloudTrail，也不会删除 CDK bootstrap 栈（CDKToolkit）。
# 需要输入账号 ID 确认。批量自动化时可设置 AUTO_APPROVE=1 CONFIRM_ACCOUNT_ID=<账号 ID>。

set -euo pipefail
source "$(dirname "$0")/common.sh"

ARGS=()
for a in "$@"; do
  case "$a" in
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    -*) die "未知参数: $a" ;;
    *) ARGS+=("$a") ;;
  esac
done

command -v aws >/dev/null 2>&1 || die "缺少命令: aws"
resolve_account

# ---------------------------------------------------------------------------
step "1/3 目标区域"
if [[ ${#ARGS[@]} -eq 0 ]]; then
  discover_stack_regions
else
  validate_regions "${ARGS[@]}"
fi
# 只有参数、没有 Stack 的区域（例如 Stack 已手动删除）也一并清理参数
PARAM_REGIONS=""
for r in $(enabled_regions); do
  [[ -n "${ARGS[*]:-}" && " ${ARGS[*]} " != *" $r "* ]] && continue
  if aws ssm get-parameter --region "$r" --name "$PARAM_WEBHOOK" --query Parameter.Name --output text >/dev/null 2>&1; then
    [[ " $REGIONS " == *" $r "* ]] || PARAM_REGIONS="$PARAM_REGIONS $r"
  fi
done
ALL_REGIONS="$(echo "$REGIONS $PARAM_REGIONS" | xargs)"
[[ -n "$ALL_REGIONS" ]] || { ok "本账号没有需要删除的资源"; exit 0; }

cat <<EOF

⚠️  即将删除以下资源，删除后高危操作告警立即停止:
  账号     : $ACCOUNT_ID
  调用身份 : $CALLER_ARN
EOF
for r in $ALL_REGIONS; do
  if [[ " $REGIONS " == *" $r "* ]]; then
    echo "  $r  Stack ${STACK_NAME}（25 条规则、Lambda、执行角色、日志组、DLQ，以及 FlashDuty Connection / API destination）+ SSM 参数"
  else
    echo "  $r  只有 SSM 参数（Stack 不存在）"
  fi
done
echo "  保留: CloudTrail、CDK bootstrap 栈 CDKToolkit"
echo

if [[ "${AUTO_APPROVE:-0}" == "1" ]]; then
  [[ "${CONFIRM_ACCOUNT_ID:-}" == "$ACCOUNT_ID" ]] || die "AUTO_APPROVE=1 时必须设置 CONFIRM_ACCOUNT_ID=$ACCOUNT_ID"
else
  read -r -p "确认删除请输入账号 ID（${ACCOUNT_ID}）: " ans
  [[ "$ans" == "$ACCOUNT_ID" ]] || die "输入不一致，已取消"
fi

# ---------------------------------------------------------------------------
step "2/3 删除（日志目录: ${LOG_DIR}）"
i=0; n=$(echo "$ALL_REGIONS" | wc -w | tr -d ' ')
for r in $ALL_REGIONS; do
  i=$((i + 1))
  LOG="$LOG_DIR/$r.log"
  info "[$i/$n] $r: 删除中（日志 ${LOG}）"
  if ! ( set -euo pipefail
         if [[ "$(stack_status "$r")" != "NONE" ]]; then
           aws cloudformation delete-stack --region "$r" --stack-name "$STACK_NAME"
           aws cloudformation wait stack-delete-complete --region "$r" --stack-name "$STACK_NAME"
         fi
         for p in "$PARAM_WEBHOOK" "$PARAM_ENABLE_ALL" "$PARAM_FLASHDUTY"; do
           aws ssm delete-parameter --region "$r" --name "$p" 2>&1 | grep -v ParameterNotFound || true
         done ) >"$LOG" 2>&1; then
    tail -5 "$LOG" | sed 's/^/    /'
    add_result "$r" FAIL "删除失败，见 ${LOG}（可在 CloudFormation 控制台查看 ${STACK_NAME} 的事件）"; continue
  fi
  left="$(rule_counts "$r" | awk '{print $2}')"
  if [[ "$(stack_status "$r")" == "NONE" && "$left" == "0" ]]; then
    ok "[$i/$n] $r: 已删除"; add_result "$r" OK "Stack 与参数已删除"
  else
    add_result "$r" FAIL "删除后仍有残留（Stack $(stack_status "$r")，规则 ${left} 条）"
  fi
done

# ---------------------------------------------------------------------------
step "3/3 结果"
print_summary
