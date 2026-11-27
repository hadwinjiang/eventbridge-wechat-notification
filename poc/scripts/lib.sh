#!/usr/bin/env bash
# 公共函数与资源命名，由 deploy.sh / test.sh / destroy.sh 引用

POC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

load_config() {
  if [[ -f "$POC_DIR/config.env" ]]; then
    # shellcheck disable=SC1091
    set -a; source "$POC_DIR/config.env"; set +a
  fi
  # 部署区域只取 DEPLOY_REGION（默认法兰克福），不继承 shell 中的 AWS_REGION / AWS_DEFAULT_REGION，避免部署到错误区域
  DEPLOY_REGION="${DEPLOY_REGION:-eu-central-1}"
  if [[ -n "${AWS_REGION:-}" && "${AWS_REGION}" != "$DEPLOY_REGION" ]]; then
    warn "忽略 shell 中的 AWS_REGION=${AWS_REGION}，使用 DEPLOY_REGION=${DEPLOY_REGION}"
  fi
  AWS_REGION="$DEPLOY_REGION"
  AWS_DEFAULT_REGION="$DEPLOY_REGION"
  PREFIX="${PREFIX:-high-risk-ops}"
  IGNORE_INVOKED_BY="${IGNORE_INVOKED_BY:-autoscaling.amazonaws.com}"
  LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-30}"
  export AWS_REGION AWS_DEFAULT_REGION AWS_PAGER=""

  FUNCTION_NAME="${PREFIX}-notifier"
  ROLE_NAME="${PREFIX}-notifier-role"
  ROLE_POLICY_NAME="${PREFIX}-notifier-policy"
  RULE_NAME="${PREFIX}-ec2-terminate-instances"
  LOG_GROUP="/aws/lambda/${FUNCTION_NAME}"
  DLQ_NAME="${PREFIX}-notifier-dlq"
  PERMISSION_SID="${RULE_NAME}-invoke"
  TAGS_KV="Project=${PREFIX}"
}

require_tools() {
  local t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || die "缺少命令: $t"
  done
}

info()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()    { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
step()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

confirm() {
  [[ "${AUTO_APPROVE:-0}" == "1" ]] && return 0
  local ans
  read -r -p "$1 [y/N] " ans
  [[ "$ans" == "y" || "$ans" == "Y" ]] || die "已取消"
}

resolve_identity() {
  ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" \
    || die "无法获取 AWS 身份，请检查凭证 / AWS_PROFILE"
  CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text)"
}
