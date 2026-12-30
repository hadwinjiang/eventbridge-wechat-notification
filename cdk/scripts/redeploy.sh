#!/usr/bin/env bash
# 重新部署：增减规则、修改 pattern 或更新 Lambda 代码后，更新当前账号中已部署的区域
#
# 用法:
#   ./scripts/redeploy.sh                    # 自动找出本账号所有已部署 HighRiskOps 的区域
#   ./scripts/redeploy.sh us-east-1          # 只更新指定区域
#   ./scripts/redeploy.sh --pull             # 先 git pull 获取最新规则，再更新
#   ./scripts/redeploy.sh --enable-all-rules # 同时改为"全部启用"（并记录到各区域）
#   ./scripts/redeploy.sh --default-rules    # 同时改回"按 manifest 启用"
#
# 不修改 Webhook 和 FlashDuty 地址（用 deploy.sh 修改）。已配置 FlashDuty 的区域保持 FlashDuty 目标。
# 每个区域沿用 deploy.sh 记录的规则启用方式（SSM 参数 /high-risk-ops/enable-all-rules），
# 所以"全部启用"的区域不会被改回默认。
#
# 可选环境变量:
#   AUTO_APPROVE=1   跳过确认

set -euo pipefail
source "$(dirname "$0")/common.sh"

PULL=0; OVERRIDE=""
ARGS=()
for a in "$@"; do
  case "$a" in
    --pull) PULL=1 ;;
    --enable-all-rules) OVERRIDE=true ;;
    --default-rules) OVERRIDE=false ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    -*) die "未知参数: $a" ;;
    *) ARGS+=("$a") ;;
  esac
done

require_tools
resolve_account

# ---------------------------------------------------------------------------
step "1/4 获取规则"
if [[ "$PULL" == "1" ]]; then
  git -C "$REPO_DIR" pull --ff-only || die "git pull 失败（本地有未提交的修改？先 git status 检查）"
fi
info "当前代码版本: $(git -C "$REPO_DIR" log -1 --format='%h %ad %s' --date=short 2>/dev/null || echo unknown)"
ensure_deps
run_tests

# ---------------------------------------------------------------------------
step "2/4 目标区域"
if [[ ${#ARGS[@]} -eq 0 ]]; then
  discover_stack_regions
  [[ -n "$REGIONS" ]] || die "本账号没有已部署的 ${STACK_NAME}。首次部署请使用 ./scripts/deploy.sh"
else
  validate_regions "${ARGS[@]}"
fi

TOTAL="$(jq '.rules | length' "$MANIFEST")"
PLAN=""
for r in $REGIONS; do
  s="$(stack_status "$r")"
  if [[ "$s" == "NONE" ]]; then
    PLAN="${PLAN}  ${r}  ✗ 未部署，将跳过（首次部署请用 deploy.sh）"$'\n'; continue
  fi
  if ! aws ssm get-parameter --region "$r" --name "$PARAM_WEBHOOK" --query Parameter.Name --output text >/dev/null 2>&1; then
    PLAN="${PLAN}  ${r}  ✗ 缺少 Webhook 参数 ${PARAM_WEBHOOK}，将跳过（用 deploy.sh 重新部署该区域）"$'\n'; continue
  fi
  cur="$(get_enable_all "$r")"; new="${OVERRIDE:-$cur}"
  read -r en tot <<< "$(rule_counts "$r")"
  PLAN="${PLAN}  ${r}  当前 ${s}，规则 ${en}/${tot} 启用 → 更新后 $(expected_enabled "$new")/${TOTAL} 启用（$( [[ "$new" == "true" ]] && echo 全部启用 || echo 按 manifest)），FlashDuty $( [[ -n "$(flashduty_version "$r")" ]] && echo 已配置 || echo 未配置)"$'\n'
done

cat <<EOF

即将重新部署:
  账号     : $ACCOUNT_ID
  调用身份 : $CALLER_ARN
  区域     :
${PLAN}
EOF
confirm "确认开始重新部署?" || die "已取消"

# ---------------------------------------------------------------------------
step "3/4 重新部署（日志目录: ${LOG_DIR}）"
i=0; n=$(echo "$REGIONS" | wc -w | tr -d ' ')
for r in $REGIONS; do
  i=$((i + 1))
  LOG="$LOG_DIR/$r.log"
  if [[ "$PLAN" == *"  ${r}  ✗"* ]]; then
    warn "[$i/$n] $r: 跳过"; add_result "$r" SKIP "未部署或缺少 Webhook 参数"; continue
  fi
  new="${OVERRIDE:-$(get_enable_all "$r")}"
  info "[$i/$n] $r: 部署中（日志 ${LOG}）"
  if ! ( set -euo pipefail
         [[ -n "$OVERRIDE" ]] && aws ssm put-parameter --region "$r" --name "$PARAM_ENABLE_ALL" --type String \
           --value "$OVERRIDE" --overwrite --query Version --output text
         cdk_deploy "$r" "$new" ) >"$LOG" 2>&1; then
    tail -8 "$LOG" | sed 's/^/    /'
    add_result "$r" FAIL "部署失败，见 $LOG"; continue
  fi
  read -r en tot <<< "$(rule_counts "$r")"
  exp="$(expected_enabled "$new")"
  if [[ "$en" != "$exp" || "$tot" != "$TOTAL" ]]; then
    add_result "$r" FAIL "部署完成但规则 ${en}/${tot}（预期 ${exp}/${TOTAL}）"; continue
  fi
  if [[ -n "$(flashduty_version "$r")" ]]; then
    read -r cs ds <<< "$(flashduty_state "$r")"
    ft="$(rule_target_counts "$r" "api-destination/${PREFIX}-flashduty")"
    if [[ "$cs" != "AUTHORIZED" || "$ds" != "ACTIVE" || "$ft" != "$TOTAL" ]]; then
      add_result "$r" FAIL "FlashDuty 检查不符：Connection ${cs}，API destination ${ds}，规则目标 ${ft}/${TOTAL}"; continue
    fi
  fi
  if grep -q 'no changes' "$LOG"; then note="无变化，规则 ${en}/${tot} 启用"; else note="已更新，规则 ${en}/${tot} 启用"; fi
  ok "[$i/$n] $r: $note"; add_result "$r" OK "$note"
done

# ---------------------------------------------------------------------------
step "4/4 结果"
print_summary
