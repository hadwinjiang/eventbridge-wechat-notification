# 部署手册：在 AWS CloudShell 中用 CDK 部署（每个账号/区域一套）

本手册在 **AWS CloudShell** 中完成 clone、部署、验证、更新和删除，本地不需要安装任何工具。CDK 项目说明见 [`cdk/README.md`](../cdk/README.md)。

> 💡 执行方式：每次复制**一个代码块**执行，看完输出再执行下一个。含有 `read` 的代码块必须单独执行。

| 项目 | 内容 |
|---|---|
| 部署单元 | 一个账号的一个区域一套 Stack `HighRiskOps`；所有区域使用同一个模板 |
| 每套包含 | 25 条 EventBridge 规则（缺省全部启用）、Lambda `high-risk-ops-notifier`、执行角色、日志组、SQS DLQ |
| Webhook | 本区域 SSM SecureString `/high-risk-ops/wecom-webhook`，不出现在模板中 |
| 必须部署的区域 | **us-east-1**（IAM、CloudFront 事件只出现在这里）+ 所有在用区域 |
| 预计耗时 | 首个区域约 15 分钟（含安装依赖）；之后每个区域约 5 分钟 |
| 回滚 | §9，每个区域约 3 分钟 |

```
CloudShell ── git clone ── npm ci ── 每个区域: ① 写 Webhook 参数 → ② cdk bootstrap → ③ cdk deploy → ④ 验证
```

> **账号多、区域多时，推荐用 §11 的三个脚本**：在每个账号的 CloudShell 中执行一次，就能完成该账号所有区域的部署、重新部署或删除。§2~§9 的逐步命令用于首次验证和排查问题。

---

## 0. 实施信息登记

| 项目 | 值 |
|---|---|
| 实施日期 / 实施人 | |
| AWS 账号 ID / 账号用途 | |
| 部署区域 | us-east-1、 |
| 企微群名称 | （Webhook URL 本身不要写在这里） |

---

## 1. 实施前检查清单

| # | 检查项 | 怎么检查 | 结果 |
|---|---|---|---|
| 1.1 | 控制台登录身份有部署权限：CloudFormation、IAM（建角色）、Lambda、EventBridge、SQS、Logs、SSM、S3 和 ECR（CDK bootstrap 用） | 管理员或等效权限 | ☐ |
| 1.2 | 账号有**多区域** CloudTrail（或组织 Trail）处于 logging 状态 | §3.2 | ☐ |
| 1.3 | 目标区域没有同名资源（例如已按 `docs/03`、`docs/06` 手动部署过） | §3.3 | ☐ |
| 1.4 | 已拿到企微群机器人 Webhook | 群设置 → 群机器人 → 添加 → 复制地址 | ☐ |

---

## 2. 打开 CloudShell 并获取代码

1. 登录 AWS 控制台，右上角**切换到第一个要部署的区域**（例如 us-east-1）。
2. 点击顶部导航栏的 CloudShell 图标（`>_`），等待终端就绪。
3. 执行：

```bash
node --version && npm --version && aws --version && git --version
```

预期：Node.js `v20` 或更高版本。

```bash
cd ~
git clone https://github.com/hadwinjiang/eventbridge-wechat-notification.git
cd ~/eventbridge-wechat-notification/cdk
npm ci
```

预期：最后一行类似 `added 300 packages in 40s`。依赖占用约 275 MB，CloudShell 主目录有 1 GB。

可选，运行模板测试（不需要访问 AWS）：

```bash
npm test 2>&1 | tail -5
```

预期：`Tests: 8 passed, 8 total`

| 错误 | 处理 |
|---|---|
| `fatal: destination path ... already exists` | 之前 clone 过：`cd ~/eventbridge-wechat-notification && git pull`，然后 `cd cdk && npm ci` |
| `ENOSPC: no space left on device` | 主目录已满：`du -sh ~/* \| sort -h` 查看并删除不需要的文件 |

---

## 3. 预检（只读）

### 3.1 账号和区域

**每个新的 CloudShell 会话、每次切换区域后都要执行**：

```bash
cd ~/eventbridge-wechat-notification/cdk
echo "region=$AWS_REGION"
aws sts get-caller-identity --query '[Account,Arn]' --output text
```

预期：`region` 是本次要部署的区域，账号是目标账号。CloudShell 默认使用控制台当前区域；要部署其他区域时，执行 `export AWS_REGION=<区域>`（见 §6）。

### 3.2 CloudTrail

```bash
aws cloudtrail describe-trails --include-shadow-trails \
  --query 'trailList[?IsMultiRegionTrail==`true`].[Name,HomeRegion]' --output text
for t in $(aws cloudtrail describe-trails --include-shadow-trails --query 'trailList[?IsMultiRegionTrail==`true`].TrailARN' --output text); do
  echo "$t IsLogging=$(aws cloudtrail get-trail-status --name "$t" --query IsLogging --output text)"
done
```

预期：至少一条多区域 Trail，`IsLogging=True`。没有的话，部署成功也收不到告警，先和客户确认 Trail 方案。

### 3.3 同名资源

```bash
aws cloudformation describe-stacks --stack-name HighRiskOps --query 'Stacks[0].StackStatus' --output text 2>&1 | tail -1
aws lambda get-function --function-name high-risk-ops-notifier --query Configuration.FunctionArn --output text 2>&1 | tail -1
aws events list-rules --name-prefix high-risk-ops --query 'length(Rules)' --output text
```

| 结果 | 含义 / 处理 |
|---|---|
| Stack 不存在、Lambda 不存在、规则数 0 | 全新部署，继续 §4 |
| Stack 为 `CREATE_COMPLETE` / `UPDATE_COMPLETE` | 已用 CDK 部署过，§4 执行的是**更新** |
| Stack 不存在，但 Lambda 或规则存在 | 有**手动部署**的同名资源，CDK 部署会失败。按 `docs/06` §10 回滚，或在 §4.3 加 `-c prefix=<新前缀>`（同时修改 Webhook 参数名，见 `cdk/README.md`） |

---

## 4. 部署（每个区域执行一次）

### 4.1 写入企微 Webhook

**这一行要单独执行**：执行后粘贴 URL，按回车（输入内容不显示）：

```bash
read -rs -p "企微 Webhook URL: " WH; echo
```

检查输入并写入 SSM（只显示长度和前缀，URL 不出现在命令参数中）：

```bash
echo "长度=${#WH} 前缀=${WH:0:53}"
# 预期：长度约 90，前缀=https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=

TMP=$(mktemp -d); chmod 700 "$TMP"; printf '%s' "$WH" > "$TMP/wh"; unset WH
aws ssm put-parameter --name /high-risk-ops/wecom-webhook --type SecureString \
  --value "file://$TMP/wh" --overwrite --query Version --output text
rm -rf "$TMP"
```

预期：输出参数版本号（首次为 `1`）。长度为 0 或前缀不对时，重新执行 `read` 那一行。

> 参数使用默认密钥 `aws/ssm` 加密，Lambda 不需要额外的 KMS 权限。

### 4.2 CDK Bootstrap

```bash
npx cdk bootstrap 2>&1 | tail -2
```

预期：`✅  Environment aws://<账号>/<区域> bootstrapped.`（已 bootstrap 过的区域显示 `(no changes)`，可以继续）

### 4.3 部署

先预览变更：

```bash
npx cdk diff 2>&1 | tail -20
```

首次部署时，预期看到新增 25 个 `AWS::Events::Rule`、1 个 `AWS::Lambda::Function`、1 个 `AWS::SQS::Queue` 等资源。已部署过且代码没有变化时，预期输出 `There were no differences`。

```bash
npx cdk deploy --require-approval never 2>&1 | tail -6
```

预期：

```
✅  HighRiskOps
Outputs:
HighRiskOps.DlqUrl = https://sqs.<区域>.amazonaws.com/<账号>/high-risk-ops-notifier-dlq
HighRiskOps.FunctionName = high-risk-ops-notifier
HighRiskOps.Rules = 25 total, 25 enabled
```

> 25 条规则缺省全部启用（`manifest.json`）。要停用个别规则，见 `cdk/README.md`「规则启用状态」。

| 错误 | 原因 / 处理 |
|---|---|
| `... already exists` | 有手动部署的同名资源，见 §3.3 |
| `QueueDeletedRecently` | 同名队列刚被删除（例如刚执行过 §9），等 60 秒后重新部署 |
| `This stack uses assets, so the toolkit stack must be deployed` | 没有执行 §4.2 |
| `AccessDenied` | 控制台身份权限不足，见 §1.1 |

---

## 5. 验证

### 5.1 资源检查

```bash
aws events list-rules --name-prefix high-risk-ops --query 'Rules[].State' --output text | tr '\t' '\n' | sort | uniq -c
aws lambda get-function-configuration --function-name high-risk-ops-notifier \
  --query '[State,Runtime,keys(Environment.Variables)]' --output json
```

预期：

```
     25 ENABLED
["Active", "python3.13", ["IGNORE_INVOKED_BY", "LOG_LEVEL", "WECOM_WEBHOOK_PARAM"]]
```

（全部启用时为 `25 ENABLED`）

### 5.2 Lambda → 企微（同步调用样例事件，约 5 秒）

```bash
cd ~/eventbridge-wechat-notification/poc
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
sed -e "s/__ACCOUNT_ID__/${ACCOUNT_ID}/g" -e "s/__REGION__/${AWS_REGION}/g" \
    -e "s/__EVENT_TIME__/$(date -u +%Y-%m-%dT%H:%M:%SZ)/g" -e "s/__EVENT_ID__/$(uuidgen | tr A-Z a-z)/g" \
    events/terminate-instances-sample.json > /tmp/hro-event.json
aws lambda invoke --function-name high-risk-ops-notifier --cli-binary-format raw-in-base64-out \
  --payload file:///tmp/hro-event.json --query '[StatusCode,FunctionError]' --output text /tmp/hro-out.json
cat /tmp/hro-out.json; echo
cd ~/eventbridge-wechat-notification/cdk
```

| 结果 | 含义 |
|---|---|
| `200 None` + `{"status": "sent", ...}` | ✅ 企微群收到一条**样例告警**（实例 ID `i-0123456789abcdef0`，UA 带 `SAMPLE EVENT` 标记） |
| `200 Unhandled` + `errcode=93000 invalid webhook url` | Lambda 已读到 SSM 参数并请求到企微，但 Webhook key 无效。重新执行 §4.1 |
| `200 Unhandled` + `ValueError: ... 必须为 https://qyapi.weixin.qq.com/...` | SSM 参数的值不是企微 Webhook。重新执行 §4.1 |
| `200 Unhandled` + `AccessDeniedException` / `ParameterNotFound` | 本区域没有 SSM 参数，或参数名与部署参数不一致。执行 §4.1 |

### 5.3 端到端：真实操作触发告警（可选，成本接近 0）

**① 本区域的区域服务：安全组（预期 3 条告警）**

```bash
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
VPC=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
SG=$(aws ec2 create-security-group --group-name high-risk-ops-e2e-sg --description "high-risk-ops e2e" \
  --vpc-id "$VPC" --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 443 --cidr 203.0.113.0/24 --query Return --output text
aws ec2 revoke-security-group-ingress --group-id "$SG" --protocol tcp --port 443 --cidr 203.0.113.0/24 --query Return --output text
aws ec2 delete-security-group --group-id "$SG"
echo "T0=$T0 SG=$SG"
```

> `VPC` 为 `None` 时，把 `--vpc-id` 换成本区域任意一个测试 VPC。`203.0.113.0/24` 是文档保留网段，不会真正开放访问。

**② 全局服务：IAM AK（只在 us-east-1 执行，预期 3 条告警）**

```bash
aws iam create-user --user-name high-risk-ops-e2e-user --query User.UserName --output text
AK=$(aws iam create-access-key --user-name high-risk-ops-e2e-user --query AccessKey.AccessKeyId --output text)
aws iam update-access-key --user-name high-risk-ops-e2e-user --access-key-id "$AK" --status Inactive
aws iam delete-access-key --user-name high-risk-ops-e2e-user --access-key-id "$AK"
aws iam delete-user --user-name high-risk-ops-e2e-user
echo "AK=$AK"      # 只输出 AK ID，不输出 Secret
```

**③ 3~5 分钟后检查**

```bash
END=$(date -u +%Y-%m-%dT%H:%M:%SZ)
for rule in ec2-security-group iam; do
  printf '%-20s Triggered=%s\n' "$rule" "$(aws cloudwatch get-metric-statistics --namespace AWS/Events \
    --metric-name TriggeredRules --dimensions Name=RuleName,Value=high-risk-ops-$rule \
    --start-time "$T0" --end-time "$END" --period 300 --statistics Sum --query 'sum(Datapoints[].Sum)' --output text)"
done
aws logs filter-log-events --log-group-name /aws/lambda/high-risk-ops-notifier \
  --start-time $(( $(date -d "$T0" +%s) * 1000 )) --filter-pattern '"notified"' \
  --query 'events[].message' --output text | grep -o "'eventName': '[A-Za-z]*'" | sort | uniq -c
```

预期：

| 区域 | `ec2-security-group` | `iam` | Lambda `notified` 日志 |
|---|---|---|---|
| us-east-1 | 3 | 3 | Authorize / Revoke / DeleteSecurityGroup、Create / Update / DeleteAccessKey 各 1 次 |
| 其他区域 | 3 | 0 或 None | Authorize / Revoke / DeleteSecurityGroup 各 1 次 |

同时企微群收到相应数量的告警。指标有 1~3 分钟延迟，数字偏小时稍等再查一次。

| 现象 | 原因 / 处理 |
|---|---|
| `Triggered` 为 None | CloudTrail 没有覆盖本区域（§3.2），或事件还没到，再等几分钟 |
| 有 `Triggered`，但没有 `notified` 日志 | 发送失败：把 `--filter-pattern` 改为 `'"ERROR"'` 查看原因，常见是 Webhook 无效（§5.2） |
| 同一操作收到 2 条告警 | 本区域还有手动部署的规则（§3.3） |

---

## 6. 部署其他区域

不需要切换控制台，在同一个 CloudShell 会话里改 `AWS_REGION`，然后按顺序执行 **§3.1 → §4.1 → §4.2 → §4.3 → §5.1 → §5.2**：

```bash
export AWS_REGION=eu-central-1
```

> Webhook 参数是区域资源，**每个区域都要执行 §4.1**。

按顺序部署多个区域（每个区域都要先单独执行 §4.1 写入 Webhook）：

```bash
for r in us-east-1 eu-central-1; do
  echo "===== $r"
  AWS_REGION=$r aws ssm get-parameter --name /high-risk-ops/wecom-webhook --query Parameter.Version --output text \
    || { echo "$r 缺少 Webhook 参数，先执行 §4.1"; continue; }
  AWS_REGION=$r npx cdk bootstrap 2>&1 | tail -1
  AWS_REGION=$r npx cdk deploy --require-approval never 2>&1 | tail -4
done
```

---

## 7. 验收记录

| # | 验收项 | 判定标准 | 区域 | 结果 |
|---|---|---|---|---|
| C1 | 部署 | §4.3 输出 `✅ HighRiskOps` 和 `25 total, 25 enabled` | 每个区域 | ☐ |
| C2 | 资源 | §5.1 规则状态和 Lambda 环境变量符合预期 | 每个区域 | ☐ |
| C3 | Lambda → 企微 | §5.2 返回 `{"status": "sent"}`，企微收到样例告警 | 每个区域 | ☐ |
| C4 | 区域服务告警 | §5.3 ① 安全组 3 条 | 每个区域 | ☐ |
| C5 | 全局服务告警 | §5.3 ② IAM 3 条，只出现在 us-east-1 | us-east-1 | ☐ |
| C6 | 不重复告警 | 每个操作只收到 1 条告警 | 全部 | ☐ |
| C7 | DLQ | `aws sqs get-queue-attributes --queue-url <DlqUrl> --attribute-names ApproximateNumberOfMessages` 为 0 | 每个区域 | ☐ |

---

## 8. 日常操作

| 操作 | 命令 |
|---|---|
| **轮换 Webhook** | 重新执行 §4.1（`--overwrite`），**5 分钟内生效**，不需要重新部署 |
| **更新代码或规则** | `cd ~/eventbridge-wechat-notification && git pull && cd cdk && npm ci && npx cdk diff && npx cdk deploy` |
| **启用 / 停用规则** | 改 `poc/event-patterns/manifest.json` 中的 `state` 后部署（见 `cdk/README.md`「规则启用状态」） |
| **查看最近日志** | `aws logs tail /aws/lambda/high-risk-ops-notifier --since 30m --format short` |
| **查看 DLQ** | `aws sqs get-queue-attributes --queue-url https://sqs.$AWS_REGION.amazonaws.com/$(aws sts get-caller-identity --query Account --output text)/high-risk-ops-notifier-dlq --attribute-names ApproximateNumberOfMessages` |

---

## 9. 回滚 / 删除（每个区域）

删除后，本区域的高危操作告警立即停止，DLQ 中的消息一并删除。

```bash
cd ~/eventbridge-wechat-notification/cdk
echo "region=$AWS_REGION"                         # 确认区域
npx cdk destroy --force 2>&1 | tail -2
aws ssm delete-parameter --name /high-risk-ops/wecom-webhook
```

预期：`✅  HighRiskOps: destroyed`

验证：

```bash
aws cloudformation describe-stacks --stack-name HighRiskOps 2>&1 | grep -o 'does not exist'
aws events list-rules --name-prefix high-risk-ops --query 'length(Rules)' --output text
```

预期：`does not exist` 和 `0`。

> CDK bootstrap 栈（`CDKToolkit`）不会被删除，以后重新部署可以直接使用。确定不再使用 CDK 时，先清空它的 S3 桶，再删除该栈。
>
> 回滚后要重新部署的话，至少等 60 秒（SQS 不允许 60 秒内重建同名队列）。

---

## 10. 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| 重新打开 CloudShell 后命令报 `no such file` | 会话空闲约 20~30 分钟后断开，工作目录会重置。执行 `cd ~/eventbridge-wechat-notification/cdk`；主目录中的代码和 `node_modules` 仍然保留 |
| 部署到了错误的区域 | `AWS_REGION` 被覆盖过。在错误区域执行 §9 删除，再 `export AWS_REGION=<正确区域>` 重新部署 |
| 目标区域不支持 CloudShell | 在任意支持的区域打开 CloudShell，执行 `export AWS_REGION=<目标区域>` 后部署 |
| `cdk deploy` 提示 feature flags 未配置 | 只是提示，不影响部署 |
| IAM 告警收不到，安全组告警正常 | ① 没有部署 us-east-1；② CloudTrail 不是多区域 Trail |
| 企微消息标题是英文 eventName，风险等级都是"高" | Lambda 还没完成 `docs/05` §5 的改造，不影响告警送达 |

---

## 11. 脚本方式（推荐用于批量部署）

`cdk/scripts/` 下有三个脚本，每次在**一个账号**的 CloudShell 中运行，依次处理该账号的多个区域：

| 脚本 | 用途 | 交互 |
|---|---|---|
| `deploy.sh` | 首次部署，或更换 Webhook / FlashDuty 地址后重新部署 | 开头输入区域、Webhook 和可选的 FlashDuty 地址（**回显**），确认一次后自动执行到底 |
| `redeploy.sh` | 增减规则、修改 pattern、更新 Lambda 代码后重新部署 | 自动找出已部署的区域，确认一次 |
| `destroy.sh` | 全部删除 | 自动找出已部署的区域，**输入账号 ID** 确认 |

共同特点：

- 某个区域失败不影响其他区域，最后统一汇总；脚本可以重复执行，已成功的区域重跑只是更新（通常无变化）。
- 每个区域的详细输出写入 `~/hro-logs/<时间>-<脚本名>/<区域>.log`，终端只显示进度和汇总。
- 部署前自动运行模板测试和 pattern 校验，`manifest.json` 与规则文件不一致时直接停止，不会部署到任何区域。

### 11.1 准备（每个账号的 CloudShell 一次）

```bash
cd ~
git clone https://github.com/hadwinjiang/eventbridge-wechat-notification.git   # 已 clone 过则改为: cd ~/eventbridge-wechat-notification && git pull
cd ~/eventbridge-wechat-notification/cdk
```

依赖不用手动安装，脚本会在需要时自动执行 `npm ci`。

### 11.2 首次部署：deploy.sh

```bash
./scripts/deploy.sh us-east-1 eu-central-1 ap-southeast-1
```

不带区域参数时，脚本会列出本账号已启用的区域，并提示输入（默认 `us-east-1` + CloudShell 当前区域）。25 条规则缺省全部启用（按 `manifest.json`），不需要加 `--enable-all-rules`。

执行过程：

```
==> 1/5 部署区域
==> 2/5 企业微信 Webhook
请输入企微群机器人 Webhook URL: https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=xxxxxxxx      ← 输入时回显
==> 3/5 FlashDuty（可选）
请输入 FlashDuty 推送地址（不使用 FlashDuty 直接回车）:                          ← 不用 FlashDuty 直接回车
==> 4/5 预检
[ OK ] 多区域 Trail: arn:aws:cloudtrail:...

即将执行:
  账号        : 111122223333
  调用身份    : arn:aws:sts::111122223333:assumed-role/...
  Webhook     : https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=xxxxxxxx      ← 再次显示，核对
  FlashDuty   : 不新增（已配置的区域保持不变）
  规则启用方式: 按 manifest（25 条启用）
  区域        :
  us-east-1  新部署
  eu-central-1  新部署
  ap-southeast-1  更新（当前 CREATE_COMPLETE）
请确认 Webhook 和区域无误，开始部署? [y/N] y                                   ← 唯一一次确认

==> 5/5 部署
[ OK ] 依赖就绪
[ OK ] 模板测试与 pattern 校验通过（25 条规则）
[INFO] [1/3] us-east-1: 部署中（约 3~5 分钟）
[ OK ] [1/3] us-east-1: 规则 15/25 启用，Lambda Active，样例告警已发送（请在企微群确认）
[INFO] [2/3] eu-central-1: 部署中（约 3~5 分钟）
[ OK ] [2/3] eu-central-1: 规则 15/25 启用，Lambda Active
...
==> 汇总
```

每个区域执行：写入 Webhook 参数 → `cdk bootstrap` → `cdk deploy` → 检查规则数和 Lambda 状态。**只在第一个成功的区域发送一条样例告警**，避免几十个区域同时发送触发企微每分钟 20 条的限制（`SAMPLE_ALL_REGIONS=1` 改为每个区域都发送）。

| 汇总结果 | 含义 / 处理 |
|---|---|
| `OK` | 部署成功 |
| `FAIL ... 样例告警发送失败: errcode=93000` | 资源已部署，但 Webhook 无效。用正确的 Webhook 重新执行 `deploy.sh`（只会更新参数，Stack 无变化） |
| `FAIL 部署失败，见 <日志>` | 查看日志末尾的错误，常见原因见 §4.3 的错误表；修正后重新执行，已成功的区域不受影响 |
| `SKIP 存在手动部署的同名资源` | 该区域有按 `docs/03` / `docs/06` 手动部署的资源，先回滚 |

> 暂时没有企微群（例如只先测试 FlashDuty）时，企微 Webhook 输入占位地址 `https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=dummy`：Lambda 不发送企微、只记录日志，不进入 DLQ，汇总显示"企微为占位地址"。以后用真实 Webhook 重新执行 `deploy.sh` 即可（5 分钟内生效）。

**同时推送到 FlashDuty（可选）**：在 FlashDuty 协作空间 → 配置 → 集成数据 → 专属集成 → 新增 **AWS EventBridge** 集成，复制推送地址（`https://api.flashduty.com/event/push/alert/aws/eventbridge?integration_key=...`），在第 3 步粘贴。注意不是浏览器地址栏里的 `console.flashduty.com/...` 地址。每个区域会额外创建 Connection、API destination 和 SSM 参数 `/high-risk-ops/flashduty-integration-key`，25 条规则各增加一个 FlashDuty 目标，企微告警不受影响。部署后脚本检查 Connection 为 `AUTHORIZED`、API destination 为 `ACTIVE`、25 条规则都有 FlashDuty 目标，并在第一个成功的区域向 FlashDuty 直接推送一条样例事件（FlashDuty 中显示为 `aws.ec2::AWS API Call via CloudTrail`）。第 3 步直接回车时，已配置过 FlashDuty 的区域保持不变。设计和限制见 `cdk/README.md`「可选：同时推送到 FlashDuty」。

| FlashDuty 相关结果 | 处理 |
|---|---|
| `FAIL ... FlashDuty 样例推送失败: HTTP 4xx` | 推送地址或 `integration_key` 不对，复制正确的推送地址后重新执行 `deploy.sh` |
| `FAIL ... FlashDuty 检查不符：Connection DEAUTHORIZED` | Connection 认证失败，同上 |

> 部署时会在每个区域记录规则启用方式（SSM 参数 `/high-risk-ops/enable-all-rules`），`redeploy.sh` 按这个记录部署，"全部启用"的区域不会被改回默认。

### 11.3 增减规则后重新部署：redeploy.sh

规则的增删改都在仓库中完成：修改 `poc/event-patterns/rules/*.json`，或在 `manifest.json` 中增删规则、修改 `state`，然后提交。在每个账号的 CloudShell 中执行：

```bash
cd ~/eventbridge-wechat-notification/cdk
./scripts/redeploy.sh --pull
```

- `--pull`：先 `git pull` 获取最新规则（本地有未提交修改时会停止）。
- 不带区域参数时，自动扫描本账号所有已启用区域，找出已部署的 `HighRiskOps`；也可以指定区域：`./scripts/redeploy.sh --pull eu-central-1`。
- 确认页会列出每个区域"当前启用数 → 更新后启用数"，核对无误后输入 `y`。
- 要同时切换规则启用方式：`--enable-all-rules`（全部启用）或 `--default-rules`（按 manifest）。

| 汇总结果 | 含义 |
|---|---|
| `OK 无变化` | 该区域的规则已经是最新的 |
| `OK 已更新` | 已按新规则更新 |
| `FAIL 部署完成但规则 16/25（预期 15/25）` | 有人在控制台或 CLI 手动启用/停用了规则（CloudFormation 漂移）。按 manifest 修正：要保留就改 `manifest.json`，不保留就在控制台改回，然后重新执行 |
| `SKIP` | 该区域未部署，或缺少 Webhook 参数，用 `deploy.sh` 部署 |

### 11.4 全部删除：destroy.sh

```bash
cd ~/eventbridge-wechat-notification/cdk
./scripts/destroy.sh                 # 删除本账号所有区域
./scripts/destroy.sh eu-west-1       # 只删除指定区域
```

脚本列出将删除的区域和资源，**输入账号 ID 确认**后，逐个区域删除 Stack（规则、Lambda、执行角色、日志组、DLQ，以及 FlashDuty Connection / API destination）和 SSM 参数，并检查没有残留。不会删除 CloudTrail 和 CDK bootstrap 栈 `CDKToolkit`。

### 11.5 批量自动化（可选）

需要从其他工具驱动时，可以跳过交互：

| 环境变量 | 适用脚本 | 作用 |
|---|---|---|
| `WECOM_WEBHOOK_URL=...` | deploy.sh | 不交互输入 Webhook |
| `FLASHDUTY_URL=...` | deploy.sh | 不交互输入 FlashDuty 推送地址；设为空字符串（`FLASHDUTY_URL=`）表示不新增 |
| `AUTO_APPROVE=1` | 全部 | 跳过确认 |
| `CONFIRM_ACCOUNT_ID=<账号 ID>` | destroy.sh | 与 `AUTO_APPROVE=1` 一起使用，必须等于当前账号，防止删错账号 |
| `SAMPLE_ALL_REGIONS=1` | deploy.sh | 每个区域都发送样例告警 |
| `LOG_DIR=...` | 全部 | 自定义日志目录 |

> 不想逐个账号打开 CloudShell 时，可以在自己的机器上通过环境变量提供 AK/SK 切换账号，执行同样的三个脚本，见《[08-多账号自助部署手册（环境变量凭证）](08-多账号自助部署手册（环境变量凭证）.md)》。
>
> 几百个账号时，每个账号都要打开一次 CloudShell。如果客户使用 AWS Organizations，后续可以改为 CloudFormation StackSets 统一下发（见 `docs/05` 的讨论），这三个脚本的检查逻辑可以沿用。
