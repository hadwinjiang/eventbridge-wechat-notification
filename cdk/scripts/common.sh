#!/usr/bin/env bash
# deploy.sh / redeploy.sh / destroy.sh 的公共函数与命名。兼容 bash 3.2（macOS）和 CloudShell。

CDK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "$CDK_DIR/.." && pwd)"
MANIFEST="$REPO_DIR/poc/event-patterns/manifest.json"

PREFIX="high-risk-ops"
STACK_NAME="HighRiskOps"
FUNCTION_NAME="${PREFIX}-notifier"
PARAM_WEBHOOK="/${PREFIX}/wecom-webhook"          # SecureString：企微 Webhook
PARAM_ENABLE_ALL="/${PREFIX}/enable-all-rules"    # String：true / false，记录本区域的规则启用方式
WEBHOOK_RE='^https://qyapi\.weixin\.qq\.com/cgi-bin/webhook/send\?key=[A-Za-z0-9-]+$'
DUMMY_WEBHOOK="https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=dummy"   # 暂无企微群时的占位地址，Lambda 不发送
# FlashDuty（可选）：AWS EventBridge 集成的推送地址；integration_key 存入本区域 SSM String 参数
PARAM_FLASHDUTY="/${PREFIX}/flashduty-integration-key"
FLASHDUTY_ENDPOINT="https://api.flashduty.com/event/push/alert/aws/eventbridge"
FLASHDUTY_RE='^https://api\.flashduty\.com/event/push/alert/aws/eventbridge\?integration_key=([A-Za-z0-9]+)$'

LOG_DIR="${LOG_DIR:-$HOME/hro-logs/$(date +%Y%m%d-%H%M%S)-$(basename "$0" .sh)}"
export AWS_PAGER=""

info()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()    { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
step()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

confirm() {   # confirm <提示>：AUTO_APPROVE=1 时跳过
  [[ "${AUTO_APPROVE:-0}" == "1" ]] && return 0
  local ans
  read -r -p "$1 [y/N] " ans
  [[ "$ans" == "y" || "$ans" == "Y" ]]
}

require_tools() {
  local t
  for t in aws jq node npm; do command -v "$t" >/dev/null 2>&1 || die "缺少命令: $t"; done
}

resolve_account() {
  ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" \
    || die "无法获取 AWS 身份，请确认 CloudShell / 凭证可用"
  CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text)"
}

# 本账号已启用的区域（空格分隔）
enabled_regions() {
  if [[ -z "${_ENABLED_REGIONS:-}" ]]; then
    _ENABLED_REGIONS="$(aws ec2 describe-regions --region us-east-1 --query 'Regions[].RegionName' --output text | tr '\t' '\n' | sort | tr '\n' ' ')"
  fi
  echo "$_ENABLED_REGIONS"
}

# validate_regions <区域...>：去重，检查是否为本账号已启用的区域，结果写入 REGIONS
validate_regions() {
  local all r out=""
  all=" $(enabled_regions) "
  for r in "$@"; do
    [[ "$all" == *" $r "* ]] || die "区域 $r 不存在或未在本账号启用（已启用: $(enabled_regions)）"
    [[ " $out " == *" $r "* ]] || out="$out $r"
  done
  REGIONS="${out# }"
  [[ -n "$REGIONS" ]] || die "没有指定区域"
}

stack_status() {   # stack_status <区域>：输出状态，不存在时输出 NONE
  aws cloudformation describe-stacks --region "$1" --stack-name "$STACK_NAME" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo NONE
}

# 扫描所有已启用区域，找出已部署 Stack 的区域，结果写入 REGIONS
discover_stack_regions() {
  local r s out=""
  info "扫描本账号所有已启用区域中的 ${STACK_NAME}..."
  for r in $(enabled_regions); do
    s="$(stack_status "$r")"
    [[ "$s" != "NONE" ]] && out="$out $r" && printf '  %-16s %s\n' "$r" "$s"
  done
  REGIONS="${out# }"
}

get_enable_all() {   # get_enable_all <区域>：读取本区域记录的规则启用方式，没有记录时为 false
  local v
  v="$(aws ssm get-parameter --region "$1" --name "$PARAM_ENABLE_ALL" --query Parameter.Value --output text 2>/dev/null || true)"
  [[ "$v" == "true" ]] && echo true || echo false
}

expected_enabled() {   # expected_enabled <true|false>：部署后应启用的规则数
  if [[ "$1" == "true" ]]; then jq '.rules | length' "$MANIFEST"
  else jq '[.rules[] | select(.state == "ENABLED")] | length' "$MANIFEST"; fi
}

rule_counts() {   # rule_counts <区域>：输出 "<启用数> <总数>"
  local states
  states="$(aws events list-rules --region "$1" --name-prefix "$PREFIX" --query 'Rules[].State' --output text | tr '\t' '\n' | grep -v '^$' || true)"
  echo "$(echo "$states" | grep -c '^ENABLED$' || true) $(echo "$states" | grep -c . || true)"
}

ensure_deps() {   # 安装 / 更新 npm 依赖（package-lock.json 变化时才重装）
  cd "$CDK_DIR"
  local stamp="node_modules/.hro-lock-hash" hash
  hash="$(cksum package-lock.json | awk '{print $1}')"
  if [[ ! -f "$stamp" || "$(cat "$stamp")" != "$hash" ]]; then
    info "安装依赖（npm ci，约 1 分钟）..."
    npm ci --no-audit --no-fund >"$LOG_DIR/npm-ci.log" 2>&1 || { tail -20 "$LOG_DIR/npm-ci.log"; die "npm ci 失败，日志: $LOG_DIR/npm-ci.log"; }
    echo "$hash" > "$stamp"
  fi
  ok "依赖就绪"
}

run_tests() {   # 模板测试 + pattern 本地校验：manifest 与规则文件不一致时在部署前失败
  cd "$CDK_DIR"
  npx jest --silent >"$LOG_DIR/test.log" 2>&1 || { tail -30 "$LOG_DIR/test.log"; die "模板测试失败，日志: $LOG_DIR/test.log"; }
  python3 -I "$REPO_DIR/poc/scripts/validate-patterns.py" --offline >>"$LOG_DIR/test.log" 2>&1 \
    || { tail -10 "$LOG_DIR/test.log"; die "pattern 校验失败，日志: $LOG_DIR/test.log"; }
  ok "模板测试与 pattern 校验通过（$(jq '.rules | length' "$MANIFEST") 条规则）"
}

flashduty_version() {   # flashduty_version <区域>：本区域 FlashDuty 参数的版本号，未配置时为空
  aws ssm get-parameter --region "$1" --name "$PARAM_FLASHDUTY" --query Parameter.Version --output text 2>/dev/null || true
}

cdk_deploy() {   # cdk_deploy <区域> <true|false>：本区域有 FlashDuty 参数时，同时部署 FlashDuty 目标
  cd "$CDK_DIR"
  local fd_args=() v
  v="$(flashduty_version "$1")"
  if [[ -n "$v" ]]; then
    fd_args=(-c flashdutyKeyVersion="$v" -c flashdutyParamName="$PARAM_FLASHDUTY" -c flashdutyEndpoint="$FLASHDUTY_ENDPOINT")
    echo "FlashDuty: 启用（参数 ${PARAM_FLASHDUTY} 版本 ${v}）"
  else
    echo "FlashDuty: 未配置"
  fi
  AWS_REGION="$1" AWS_DEFAULT_REGION="$1" npx cdk deploy "$STACK_NAME" --require-approval never \
    -c enableAllRules="$2" -c prefix="$PREFIX" -c webhookParamName="$PARAM_WEBHOOK" ${fd_args[@]+"${fd_args[@]}"}
}

flashduty_state() {   # flashduty_state <区域>：输出 "<Connection 状态> <API destination 状态>"
  echo "$(aws events describe-connection --region "$1" --name "${PREFIX}-flashduty" --query ConnectionState --output text 2>/dev/null || echo NONE)" \
       "$(aws events describe-api-destination --region "$1" --name "${PREFIX}-flashduty" --query ApiDestinationState --output text 2>/dev/null || echo NONE)"
}

rule_target_counts() {   # rule_target_counts <区域> <目标 ID 子串>：有该目标的本前缀规则数
  local r n=0
  for r in $(aws events list-rules --region "$1" --name-prefix "$PREFIX" --query 'Rules[].Name' --output text); do
    aws events list-targets-by-rule --region "$1" --rule "$r" --query 'Targets[].Arn' --output text | grep -q "$2" && n=$((n + 1))
  done
  echo "$n"
}

# 结果汇总：add_result <区域> <OK|FAIL|SKIP> <说明>
RESULTS=""
add_result() { RESULTS="${RESULTS}$1|$2|$3"$'\n'; }
print_summary() {
  local failed=0 r s n
  step "汇总（账号 ${ACCOUNT_ID}，日志目录 ${LOG_DIR}）"
  printf '  %-16s %-6s %s\n' "区域" "结果" "说明"
  while IFS='|' read -r r s n; do
    [[ -z "$r" ]] && continue
    [[ "$s" == "FAIL" ]] && failed=$((failed + 1))
    printf '  %-16s %-6s %s\n' "$r" "$s" "$n"
  done <<< "$RESULTS"
  [[ "$failed" == "0" ]] || { warn "$failed 个区域失败，查看对应日志后可重新执行（脚本可重复执行）"; return 1; }
}

mkdir -p "$LOG_DIR" && chmod 700 "$LOG_DIR"
