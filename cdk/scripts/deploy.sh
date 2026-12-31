#!/usr/bin/env bash
# 首次部署：在当前账号的多个区域部署高危操作告警（每个区域一套 Stack + 本区域 Lambda）
#
# 用法:
#   ./scripts/deploy.sh                              # 交互输入区域和 Webhook
#   ./scripts/deploy.sh us-east-1 eu-central-1       # 指定区域
#   ./scripts/deploy.sh --enable-all-rules us-east-1 eu-central-1
#
# 流程：开头输入 Webhook（回显）并确认一次，之后对每个区域自动执行：
#   写入 Webhook 参数 → CDK bootstrap → CDK deploy → 检查规则与 Lambda；第一个成功的区域发送一条样例告警
# 某个区域失败不影响其他区域；脚本可重复执行（已部署的区域会被更新）。
#
# 可选环境变量:
#   WECOM_WEBHOOK_URL=...   不交互输入 Webhook（仍会回显并确认）
#   FLASHDUTY_URL=...       同时推送到 FlashDuty（AWS EventBridge 集成的推送地址）；不设置时交互询问，直接回车表示不新增
#   AUTO_APPROVE=1          跳过确认（批量自动化时使用）
#   SAMPLE_ALL_REGIONS=1    每个区域都发送样例告警（默认只在第一个成功的区域发送，避免触发企微每分钟 20 条的限制）

set -euo pipefail
source "$(dirname "$0")/common.sh"

ENABLE_ALL=false
ARGS=()
for a in "$@"; do
  case "$a" in
    --enable-all-rules) ENABLE_ALL=true ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    -*) die "未知参数: $a" ;;
    *) ARGS+=("$a") ;;
  esac
done

require_tools
resolve_account

# ---------------------------------------------------------------------------
step "1/5 部署区域"
if [[ ${#ARGS[@]} -eq 0 ]]; then
  DEFAULT_REGIONS="us-east-1 ${AWS_REGION:-}"
  echo "本账号已启用的区域: $(enabled_regions)"
  read -r -p "请输入要部署的区域，空格分隔 [默认: ${DEFAULT_REGIONS}]: " INPUT
  # shellcheck disable=SC2086
  validate_regions ${INPUT:-$DEFAULT_REGIONS}
else
  validate_regions "${ARGS[@]}"
fi
if [[ " $REGIONS " != *" us-east-1 "* ]]; then
  warn "区域列表中没有 us-east-1：IAM（AK 停用/删除、策略变更）和 CloudFront 告警只能在 us-east-1 捕获"
fi

# ---------------------------------------------------------------------------
step "2/5 企业微信 Webhook"
WEBHOOK="${WECOM_WEBHOOK_URL:-}"
for attempt in 1 2 3; do
  [[ -z "$WEBHOOK" ]] && read -r -p "请输入企微群机器人 Webhook URL（FlashDuty 地址在下一步输入；暂无企微群可输入 ${DUMMY_WEBHOOK}）: " WEBHOOK
  WEBHOOK="$(printf '%s' "$WEBHOOK" | tr -d '[:space:]')"
  [[ "$WEBHOOK" =~ $WEBHOOK_RE ]] && break
  if [[ "$WEBHOOK" == *flashduty* ]]; then
    warn "这是 FlashDuty 地址，请在下一步（3/5 FlashDuty）输入。这里需要企微群机器人 Webhook（https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=...）"
  elif [[ -z "$WEBHOOK" ]]; then
    warn "企微 Webhook 必填（群设置 → 群机器人 → 添加 → 复制地址）。暂时没有企微群时，可输入占位地址 ${DUMMY_WEBHOOK}（不发送企微，以后用真实 Webhook 重新执行 deploy.sh 即可）"
  else
    warn "格式不正确，应为 https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=..."
  fi
  WEBHOOK=""
  [[ "$attempt" == "3" ]] && die "Webhook 输入错误 3 次，已退出"
done
WORK_DIR="$(mktemp -d)"; chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT
printf '%s' "$WEBHOOK" > "$WORK_DIR/webhook"; chmod 600 "$WORK_DIR/webhook"

# ---------------------------------------------------------------------------
step "3/5 FlashDuty（可选）"
FD_URL="${FLASHDUTY_URL:-}"
FD_KEY=""
for attempt in 1 2 3; do
  if [[ -z "$FD_URL" && -z "${FLASHDUTY_URL+x}" && "${AUTO_APPROVE:-0}" != "1" ]]; then
    read -r -p "请输入 FlashDuty 推送地址（不使用 FlashDuty 直接回车）: " FD_URL
  fi
  FD_URL="$(printf '%s' "$FD_URL" | tr -d '[:space:]')"
  [[ -z "$FD_URL" ]] && break
  if [[ "$FD_URL" =~ $FLASHDUTY_RE ]]; then FD_KEY="${BASH_REMATCH[1]}"; break; fi
  warn "格式不正确，应为 ${FLASHDUTY_ENDPOINT}?integration_key=...（协作空间 → 集成数据 → AWS EventBridge 集成的推送地址）"
  [[ -n "${FLASHDUTY_URL:-}" ]] && die "环境变量 FLASHDUTY_URL 格式不正确"
  FD_URL=""
  [[ "$attempt" == "3" ]] && die "FlashDuty 地址输入错误 3 次，已退出"
done
if [[ -n "$FD_KEY" ]]; then
  command -v curl >/dev/null 2>&1 || die "缺少命令: curl（发送 FlashDuty 样例事件用）"
  printf '%s' "$FD_KEY" > "$WORK_DIR/fdkey"; chmod 600 "$WORK_DIR/fdkey"
  printf 'url = "%s"\n' "$FD_URL" > "$WORK_DIR/fdcurl"; chmod 600 "$WORK_DIR/fdcurl"
fi

# ---------------------------------------------------------------------------
step "4/5 预检"
TRAIL_OK=""
# get-trail-status 在 Trail 的主区域（HomeRegion）调用
for t in $(aws cloudtrail describe-trails --region us-east-1 --include-shadow-trails \
    --query 'trailList[?IsMultiRegionTrail==`true`].[HomeRegion,TrailARN]' --output text | tr '\t' '|'); do
  if [[ "$(aws cloudtrail get-trail-status --region "${t%%|*}" --name "${t#*|}" --query IsLogging --output text 2>/dev/null || true)" == "True" ]]; then
    TRAIL_OK="${t#*|}"; break
  fi
done
if [[ -n "$TRAIL_OK" ]]; then ok "多区域 Trail: $TRAIL_OK"
else warn "未找到处于 logging 状态的多区域 Trail（组织 Trail 在成员账号可能查不到）。没有 Trail 时部署成功也收不到告警"; fi

PLAN=""
for r in $REGIONS; do
  s="$(stack_status "$r")"
  if [[ "$s" == "NONE" ]] && aws lambda get-function --region "$r" --function-name "$FUNCTION_NAME" >/dev/null 2>&1; then
    PLAN="${PLAN}  ${r}  ✗ 存在手动部署的同名资源，将跳过（先按 docs/06 §10 回滚）"$'\n'
  elif [[ "$s" == "NONE" ]]; then
    PLAN="${PLAN}  ${r}  新部署"$'\n'
  else
    PLAN="${PLAN}  ${r}  更新（当前 ${s}）"$'\n'
  fi
  if [[ -z "$FD_KEY" && -n "$(flashduty_version "$r")" ]]; then
    PLAN="${PLAN}      └ 已配置 FlashDuty，保持不变"$'\n'
  fi
done

cat <<EOF

即将执行:
  账号        : $ACCOUNT_ID
  调用身份    : $CALLER_ARN
  Webhook     : $WEBHOOK$( [[ "$WEBHOOK" == "$DUMMY_WEBHOOK" ]] && echo "（占位，不发送企微）")
  FlashDuty   : $( [[ -n "$FD_KEY" ]] && echo "$FD_URL" || echo "不新增（已配置的区域保持不变）")
  规则启用方式: $( [[ "$ENABLE_ALL" == "true" ]] && echo "全部启用（$(expected_enabled true) 条）" || echo "按 manifest（$(expected_enabled false) 条启用）")
  区域        :
${PLAN}  每个区域会创建/更新: SSM 参数 ${PARAM_WEBHOOK}、${PARAM_ENABLE_ALL}$( [[ -n "$FD_KEY" ]] && echo "、${PARAM_FLASHDUTY}")，CDK bootstrap 栈，Stack ${STACK_NAME}
EOF
confirm "请确认 Webhook$( [[ -n "$FD_KEY" ]] && echo "、FlashDuty") 和区域无误，开始部署?" || die "已取消"

# ---------------------------------------------------------------------------
step "5/5 部署（日志目录: ${LOG_DIR}）"
ensure_deps
run_tests

deploy_region() {   # 在子 shell 中执行，输出写入日志
  local r=$1
  echo "== $(date -u +%H:%M:%SZ) 写入 SSM 参数"
  aws ssm put-parameter --region "$r" --name "$PARAM_WEBHOOK" --type SecureString \
    --value "file://$WORK_DIR/webhook" --overwrite --query Version --output text
  aws ssm put-parameter --region "$r" --name "$PARAM_ENABLE_ALL" --type String \
    --value "$ENABLE_ALL" --overwrite --query Version --output text
  if [[ -n "$FD_KEY" ]]; then
    # 值不变时不覆盖：版本号不变，Stack 中的 Connection 不会被无谓更新
    if [[ "$(aws ssm get-parameter --region "$r" --name "$PARAM_FLASHDUTY" --query Parameter.Value --output text 2>/dev/null || true)" != "$FD_KEY" ]]; then
      aws ssm put-parameter --region "$r" --name "$PARAM_FLASHDUTY" --type String \
        --value "file://$WORK_DIR/fdkey" --overwrite --query Version --output text
    fi
  fi
  echo "== $(date -u +%H:%M:%SZ) cdk bootstrap"
  (cd "$CDK_DIR" && AWS_REGION="$r" AWS_DEFAULT_REGION="$r" npx cdk bootstrap "aws://$ACCOUNT_ID/$r")
  echo "== $(date -u +%H:%M:%SZ) cdk deploy"
  cdk_deploy "$r" "$ENABLE_ALL"
  echo "== $(date -u +%H:%M:%SZ) 完成"
}

sample_invoke() {   # sample_invoke <区域>：发送样例告警，成功返回 0
  local r=$1 out="$WORK_DIR/out-$r.json"
  sed -e "s/__ACCOUNT_ID__/${ACCOUNT_ID}/g" -e "s/__REGION__/${r}/g" \
      -e "s/__EVENT_TIME__/$(date -u +%Y-%m-%dT%H:%M:%SZ)/g" -e "s/__EVENT_ID__/sample-$(date +%s)/g" \
      "$REPO_DIR/poc/events/terminate-instances-sample.json" > "$WORK_DIR/event.json"
  aws lambda invoke --region "$r" --function-name "$FUNCTION_NAME" --cli-binary-format raw-in-base64-out \
    --payload "file://$WORK_DIR/event.json" "$out" >/dev/null 2>&1 || { SAMPLE_ERR="调用 Lambda 失败"; return 1; }
  if jq -e '.status == "sent"' "$out" >/dev/null 2>&1; then return 0; fi
  SAMPLE_ERR="$(jq -r '.errorMessage // "unknown"' "$out" | cut -c1-80)"
  return 1
}

flashduty_sample() {   # flashduty_sample <区域>：直接向 FlashDuty 推送一条样例事件（验证 integration_key），成功返回 0
  local r=$1 code
  sed -e "s/__ACCOUNT_ID__/${ACCOUNT_ID}/g" -e "s/__REGION__/${r}/g" \
      -e "s/__EVENT_TIME__/$(date -u +%Y-%m-%dT%H:%M:%SZ)/g" -e "s/__EVENT_ID__/sample-$(date +%s)/g" \
      "$REPO_DIR/poc/events/terminate-instances-sample.json" > "$WORK_DIR/fd-event.json"
  # 推送地址含 integration_key，通过 curl 配置文件传入，不出现在进程参数中
  code="$(curl -sS -o "$WORK_DIR/fd-out.json" -w '%{http_code}' --max-time 15 -K "$WORK_DIR/fdcurl" \
    -X POST -H 'Content-Type: application/json' --data-binary "@$WORK_DIR/fd-event.json" 2>/dev/null || true)"
  [[ "$code" == 2* ]] && return 0
  FD_ERR="HTTP ${code:-000} $(head -c 120 "$WORK_DIR/fd-out.json" 2>/dev/null | tr -d '\n')"
  return 1
}

SAMPLE_SENT=0
FD_SAMPLE_SENT=0
EXPECTED="$(expected_enabled "$ENABLE_ALL")"
TOTAL="$(jq '.rules | length' "$MANIFEST")"
i=0; n=$(echo "$REGIONS" | wc -w | tr -d ' ')
for r in $REGIONS; do
  i=$((i + 1))
  LOG="$LOG_DIR/$r.log"
  if [[ "$PLAN" == *"  ${r}  ✗"* ]]; then
    warn "[$i/$n] $r: 跳过（存在手动部署的同名资源）"
    add_result "$r" SKIP "存在手动部署的同名资源"; continue
  fi
  info "[$i/$n] $r: 部署中（约 3~5 分钟，日志 ${LOG}）"
  if ! ( set -euo pipefail; deploy_region "$r" ) >"$LOG" 2>&1; then
    tail -8 "$LOG" | sed 's/^/    /'
    add_result "$r" FAIL "部署失败，见 $LOG"; continue
  fi
  read -r en tot <<< "$(rule_counts "$r")"
  state="$(aws lambda get-function-configuration --region "$r" --function-name "$FUNCTION_NAME" --query State --output text 2>/dev/null || echo "?")"
  if [[ "$en" != "$EXPECTED" || "$tot" != "$TOTAL" || "$state" != "Active" ]]; then
    add_result "$r" FAIL "部署完成但检查不符：规则 ${en}/${tot}（预期 ${EXPECTED}/${TOTAL}），Lambda ${state}"; continue
  fi
  note="规则 ${en}/${tot} 启用，Lambda Active"
  if [[ -n "$(flashduty_version "$r")" ]]; then
    read -r cs ds <<< "$(flashduty_state "$r")"
    ft="$(rule_target_counts "$r" "api-destination/${PREFIX}-flashduty")"
    if [[ "$cs" != "AUTHORIZED" || "$ds" != "ACTIVE" || "$ft" != "$TOTAL" ]]; then
      add_result "$r" FAIL "${note}，但 FlashDuty 检查不符：Connection ${cs}，API destination ${ds}，规则目标 ${ft}/${TOTAL}"; continue
    fi
    note="${note}，FlashDuty 目标 ${ft}/${TOTAL}"
    if [[ -n "$FD_KEY" && ( "$FD_SAMPLE_SENT" == "0" || "${SAMPLE_ALL_REGIONS:-0}" == "1" ) ]]; then
      if flashduty_sample "$r"; then
        FD_SAMPLE_SENT=1; note="${note}，FlashDuty 样例已推送"
      else
        add_result "$r" FAIL "${note}，但 FlashDuty 样例推送失败: $FD_ERR"; continue
      fi
    fi
  fi
  if [[ "$WEBHOOK" == "$DUMMY_WEBHOOK" ]]; then
    note="${note}，企微为占位地址（未发送企微样例）"
  elif [[ "$SAMPLE_SENT" == "0" || "${SAMPLE_ALL_REGIONS:-0}" == "1" ]]; then
    if sample_invoke "$r"; then
      SAMPLE_SENT=1; note="${note}，样例告警已发送（请在企微群确认）"
    else
      add_result "$r" FAIL "${note}，但样例告警发送失败: $SAMPLE_ERR"; continue
    fi
  fi
  ok "[$i/$n] $r: $note"
  add_result "$r" OK "$note"
done

print_summary
