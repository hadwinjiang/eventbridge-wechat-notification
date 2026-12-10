# CDK 部署：每个账号/区域一套（规则 + 本区域 Lambda）

一次 `cdk deploy` 只部署到**当前凭证的账号 + 当前区域**。所有区域使用**同一个模板**，不区分"普通区域"和"us-east-1"：

- IAM、CloudFront（以及 CLOUDFRONT 作用域的 WAF）的事件只出现在 us-east-1，Global Accelerator 只出现在 us-west-2。其他区域的对应规则永远不会触发，不产生费用。
- 每个事件只出现在一个区域，所以不会重复告警，也不需要跨区域转发。

```
每个账号 × 每个区域（Stack: HighRiskOps）
  25 条 EventBridge 规则 ──▶ Lambda high-risk-ops-notifier ──▶ 企业微信
        │ 无法调用                 │ 重试 2 次仍失败
        └──────────────▶ SQS high-risk-ops-notifier-dlq ◀──┘
  Webhook：本区域 SSM SecureString /high-risk-ops/wecom-webhook（不进入模板）
```

| 资源 | 名称 | 说明 |
|---|---|---|
| EventBridge 规则 ×25 | `high-risk-ops-<rule>` | pattern 来自 `poc/event-patterns/`，状态来自 `manifest.json`（15 条 ENABLED） |
| Lambda | `high-risk-ops-notifier` | 代码来自 `poc/lambda/handler.py`，Python 3.13 / arm64 |
| IAM Role | CDK 自动命名 | 只能写自己的日志组、读 Webhook 参数、写 DLQ；没有托管策略 |
| Log Group | `/aws/lambda/high-risk-ops-notifier` | 保留 30 天 |
| SQS | `high-risk-ops-notifier-dlq` | 保留 14 天，SQS 托管加密，只允许 HTTPS；一条策略语句覆盖所有 `high-risk-ops-*` 规则 |

Lambda 代码和 pattern 与手动部署（`docs/03`、`docs/06`）共用仓库中的同一份文件。

> 在 AWS CloudShell 中部署（无需本地环境）：见 [`docs/07-CloudShell部署手册`](../docs/07-CloudShell部署手册.md)。多区域批量部署用 `scripts/deploy.sh`、`scripts/redeploy.sh`、`scripts/destroy.sh`，见该手册 §11。

---

## 前提

| # | 项目 | 说明 |
|---|---|---|
| 1 | Node.js ≥ 20、AWS CLI v2 | |
| 2 | 目标账号有**多区域** CloudTrail（或组织 Trail）处于 logging 状态 | 否则 EventBridge 收不到 API 调用事件；us-east-1 必须被覆盖 |
| 3 | 部署身份可以执行 CDK bootstrap 和部署 | 需要 CloudFormation、IAM、Lambda、Events、SQS、Logs、SSM、S3（bootstrap 桶）权限 |
| 4 | 目标区域**没有同名资源** | 已按 `docs/03` / `docs/06` 手动部署过的区域，先按对应手册回滚，或通过 `-c prefix=...` 换前缀 |
| 5 | S3 删除对象告警（`s3-object-data`）需要 Trail 开启 S3 数据事件 | 不在本 Stack 内，见 `docs/06` §7 |

---

## 部署

在 `cdk/` 目录下执行：

```bash
npm ci
npm test                       # 8 个模板断言测试，不需要 AWS 凭证

export AWS_PROFILE=<目标账号 profile>    # 不用 profile 时删掉这一行
export AWS_REGION=eu-central-1           # 本次部署的区域
aws sts get-caller-identity --query Account --output text   # 确认账号
```

### ① 写入 Webhook（每个账号的每个区域一次）

URL 不出现在命令行参数和终端回显中：

```bash
read -rs -p "企微 Webhook URL: " WH; echo
TMP=$(mktemp -d); chmod 700 "$TMP"; printf '%s' "$WH" > "$TMP/wh"; unset WH
aws ssm put-parameter --name /high-risk-ops/wecom-webhook --type SecureString \
  --value "file://$TMP/wh" --overwrite --query Version --output text
rm -rf "$TMP"
```

> 使用默认密钥 `aws/ssm` 加密，Lambda 不需要额外的 KMS 权限。改用客户自管 KMS 密钥时，要给 Lambda 角色加 `kms:Decrypt`。

### ② Bootstrap（每个账号的每个区域一次）

```bash
npx cdk bootstrap
```

### ③ 部署

```bash
npx cdk diff
npx cdk deploy
```

预期输出：

```
HighRiskOps.DlqUrl = https://sqs.eu-central-1.amazonaws.com/<账号>/high-risk-ops-notifier-dlq
HighRiskOps.FunctionName = high-risk-ops-notifier
HighRiskOps.Rules = 25 total, 15 enabled
```

### 多区域

同一账号的多个区域依次执行 ①②③（Webhook 参数是区域资源，每个区域都要写）：

```bash
for r in eu-central-1 us-east-1 ap-southeast-1; do
  export AWS_REGION=$r
  # 先按 ① 写入本区域 Webhook 参数
  npx cdk bootstrap && npx cdk deploy --require-approval never
done
```

> us-east-1 一定要部署：IAM（AK 停用/删除、策略变更）和 CloudFront 告警只能在 us-east-1 捕获。

---

## 可选参数（`-c key=value`，默认值见 `cdk.json`）

| 参数 | 默认 | 说明 |
|---|---|---|
| `prefix` | `high-risk-ops` | 资源名前缀 |
| `webhookParamName` | `/high-risk-ops/wecom-webhook` | Webhook 所在的 SSM 参数名 |
| `enableAllRules` | `false` | `true` 时忽略 manifest 中的状态，25 条全部启用（影响见 `docs/05` §3） |
| `ignoreInvokedBy` | `autoscaling.amazonaws.com` | 不告警由这些服务代为发起的调用（逗号分隔） |
| `logRetentionDays` | `30` | Lambda 日志保留天数（必须是 CloudWatch 支持的值） |

例：`npx cdk deploy -c enableAllRules=true`

---

## 启用全部规则（enableAllRules）

默认部署时，25 条规则中有 10 条是 `DISABLED`（`manifest.json` 中 `state` 为 `DISABLED` 的规则），对应的场景还需要客户确认，或者要先满足前提条件：

| 默认停用的规则 | 原因 |
|---|---|
| `bandwidth`、`globalaccelerator` | "云上带宽扩缩容"口径待确认 |
| `msk`、`mq` | 是否使用 MSK / Amazon MQ |
| `bedrock`、`apigateway` | AI 网关的实现方式待确认 |
| `autoscaling` | 风险低且噪声大（Cluster Autoscaler、Karpenter、EKS 节点组扩缩容都会触发） |
| `guardduty-finding`、`securityhub-finding`、`config-noncompliant` | 需要先开启对应服务；开启后可能批量推送已有的发现 |

### 什么时候可以全部启用

| 场景 | 建议 |
|---|---|
| 测试账号，或上述服务都没在用 | ✅ 可以全部启用：服务不存在就没有事件，规则不会触发，也不产生费用 |
| 在用 API Gateway（CI/CD 频繁发布）、ASG / EKS 自动扩缩容、Security Hub、Config | ⚠️ 先评估告警量。企微机器人**每分钟最多 20 条**，超出的消息会发送失败，重试后进入 DLQ，真正的高危告警可能被淹没 |

### 方式一：部署时加参数（单次生效）

```bash
export AWS_REGION=eu-central-1
npx cdk diff   -c enableAllRules=true     # 预期：10 条规则的 State 从 DISABLED 变为 ENABLED，没有其他变化
npx cdk deploy -c enableAllRules=true
```

预期输出：`HighRiskOps.Rules = 25 total, 25 enabled`

> ⚠️ 这个参数**只对本次部署生效**。之后有人不带参数执行 `npx cdk deploy`（例如更新 Lambda 代码），这 10 条规则会被改回 `DISABLED`。要长期启用，用方式二或方式三。

多区域：

```bash
for r in eu-central-1 us-east-1; do
  AWS_REGION=$r npx cdk deploy -c enableAllRules=true --require-approval never
done
```

### 方式二：写入 cdk.json（长期生效，所有部署都启用）

把 `cdk.json` 中的 `"enableAllRules": false` 改为 `true`，然后正常部署：

```bash
npx cdk deploy
```

适合**所有账号都全部启用**的情况。这个改动要提交到 git，以免其他人部署时又改回默认值。

### 方式三：逐条启用（推荐用于客户账号）

客户确认某一项后，把 `poc/event-patterns/manifest.json` 中对应规则的 `state` 改为 `ENABLED`，提交后部署：

```bash
# 例：启用 msk
jq '(.rules[] | select(.rule == "msk") | .state) = "ENABLED"' ../poc/event-patterns/manifest.json > /tmp/manifest.json \
  && mv /tmp/manifest.json ../poc/event-patterns/manifest.json
npm test          # 第 1 条测试会按新的 manifest 检查规则状态
npx cdk deploy
```

`manifest.json` 同时用于手动部署（`docs/06`），两种方式保持一致。

### 验证

```bash
aws events list-rules --name-prefix high-risk-ops --query 'Rules[].State' --output text | tr '\t' '\n' | sort | uniq -c
```

预期：全部启用时为 `25 ENABLED`；默认为 `10 DISABLED` 和 `15 ENABLED`。

### 不要在控制台或 CLI 直接启用

`aws events enable-rule` 或在控制台手动启用，会造成实际状态与模板不一致（CloudFormation 漂移）：

- `cdk diff` 只比较模板，**看不出**这种手动改动；需要用 CloudFormation 的漂移检测（`aws cloudformation detect-stack-drift --stack-name HighRiskOps`）才能发现。
- 之后某次部署只要改到了这条规则（例如修改了它的 pattern），CloudFormation 就会把状态**重新设为模板中的值**，规则会在不知不觉中又被停用。

所以启用或停用规则，一律通过上面三种方式修改。

### 恢复默认

去掉 `-c enableAllRules=true`（方式一），或把 `cdk.json` 改回 `false`（方式二），然后重新执行 `npx cdk deploy`。

---

## 验证

```bash
# ① Lambda → 企微：用样例事件同步调用（实例 ID 为虚构）
cd ../poc
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
sed -e "s/__ACCOUNT_ID__/${ACCOUNT_ID}/g" -e "s/__REGION__/${AWS_REGION}/g" \
    -e "s/__EVENT_TIME__/$(date -u +%Y-%m-%dT%H:%M:%SZ)/g" -e "s/__EVENT_ID__/$(uuidgen | tr A-Z a-z)/g" \
    events/terminate-instances-sample.json > /tmp/hro-event.json
aws lambda invoke --function-name high-risk-ops-notifier --cli-binary-format raw-in-base64-out \
  --payload file:///tmp/hro-event.json --query '[StatusCode,FunctionError]' --output text /tmp/hro-out.json
cat /tmp/hro-out.json; echo
```

预期：`200 None` 和 `{"status": "sent", ...}`，企微群收到样例告警。

② 端到端：资源名与手动部署相同，可以直接使用 `docs/06` §8.1~§8.8（跳过其中的跨区域转发检查：IAM 事件由 **us-east-1 本区域**的规则和 Lambda 处理，在 us-east-1 查看指标和日志）。

---

## 更新与轮换

| 操作 | 命令 |
|---|---|
| 修改 Lambda 代码、增删规则、改 pattern | 改 `poc/` 下的文件 → `npm test` → `npx cdk deploy` |
| 轮换 Webhook | 重新执行 ①（`--overwrite`），**5 分钟内生效**（Lambda 缓存 300 秒），不需要重新部署 |
| 启用某条停用规则 | 改 `manifest.json` 中的 `state` 后部署；或部署时加 `-c enableAllRules=true` |

---

## 删除

```bash
npx cdk destroy                                   # 删除规则、Lambda、角色、日志组、DLQ（DLQ 中的消息一并删除）
aws ssm delete-parameter --name /high-risk-ops/wecom-webhook
```

CDK bootstrap 资源（`CDKToolkit` 栈）不会被删除；不再使用 CDK 时，按需单独删除。
