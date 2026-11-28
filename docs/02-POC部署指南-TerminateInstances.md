# POC 部署指南：EC2 TerminateInstances → 企业微信告警

> 本文说明架构、前置条件和设计。**逐步实施操作见《03-实施手册》**。

## 1. 架构

```
运维人员/程序 ──TerminateInstances──▶ EC2 (eu-central-1)
                                        │ CloudTrail（管理事件）
                                        ▼
                         EventBridge 默认总线：规则 high-risk-ops-ec2-terminate-instances
                                        │ （只匹配成功的调用；目标重试 4 次）
                                        ▼
                         Lambda high-risk-ops-notifier（Python 3.13 / arm64）
                           ├─ 环境变量 WECOM_WEBHOOK_URL
                           ├─ 过滤 autoscaling 代为发起的调用
                           └─ HTTPS POST ──▶ 企业微信群机器人
                                        │ 失败（企微报错/超时）→ 异步重试 2 次 → OnFailure
                                        ▼
                         SQS 死信队列 high-risk-ops-notifier-dlq（保留 14 天）
                           ▲ EventBridge 无法调用 Lambda（如权限被删）时，目标 DeadLetterConfig 也投递到这里
```

**死信队列说明**：EventBridge 对 Lambda 是异步调用，只要 Lambda 接受了调用，EventBridge 就认为投递成功。所以企微发送失败这类问题，要靠 **Lambda 异步调用的 OnFailure 目标**接住。EventBridge 目标上的 DLQ 只接"EventBridge 无法调用 Lambda"的情况。两者共用同一个队列，`./scripts/test.sh dlq` 可以区分这两类消息。

| 资源 | 名称（PREFIX=high-risk-ops） | 说明 |
|---|---|---|
| IAM Role | `high-risk-ops-notifier-role` | 两项权限：写自身日志组；向 DLQ 发送失败事件 |
| SQS | `high-risk-ops-notifier-dlq` | 死信队列，SSE 加密；队列策略只允许本规则（`aws:SourceArn`）写入 |
| CloudWatch Logs | `/aws/lambda/high-risk-ops-notifier` | 保留 30 天 |
| Lambda | `high-risk-ops-notifier` | 15s 超时，128MB；环境变量 `WECOM_WEBHOOK_URL`、`IGNORE_INVOKED_BY` |
| EventBridge Rule | `high-risk-ops-ec2-terminate-instances` | 默认事件总线 |

不使用 SAM 或 CloudFormation，全部资源由 `poc/scripts/deploy.sh` 调用 AWS CLI 创建。脚本可以重复执行，已存在的资源会被更新。

费用：POC 用量下几乎为零。Lambda、EventBridge 在免费额度内；CloudTrail 第一份管理事件 Trail 免费，只收 S3 存储费。

---

## 2. 前置条件

### 2.1 本地环境

- AWS CLI v2、`jq`、`zip`、bash（macOS 或 Linux）
- 已配置目标账号凭证（`aws configure` / SSO / `AWS_PROFILE`）

### 2.2 企业微信群机器人

在企微群里选择「群设置 → 群机器人 → 添加机器人」，复制 Webhook 地址，格式为 `https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=xxxx`。

> Webhook 地址相当于密钥，拿到它的人都能往群里发消息。只能通过环境变量或交互方式传给部署脚本，不要提交到代码库。
> POC 把它放在 Lambda 环境变量里（静态加密），有 `lambda:GetFunctionConfiguration` 权限的人都能看到。生产环境建议改为 Secrets Manager，或用客户自管的 KMS 密钥加密。

### 2.3 CloudTrail

EventBridge 只有在账号内存在**处于 logging 状态的 Trail** 时，才会收到 `AWS API Call via CloudTrail` 事件。`deploy.sh` 第 1 步会自动检查。

- 已有组织 Trail 或多区域 Trail：无需处理。如果成员账号查不到 Trail 状态，用 `SKIP_TRAIL_CHECK=1` 跳过检查。
- 没有 Trail：可以用下面的命令创建一个多区域 Trail（**这会新增 S3 存储桶和 Trail，执行前请和客户确认**）：

```bash
REGION=eu-central-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET=cloudtrail-${ACCOUNT_ID}-${REGION}
TRAIL=management-events

aws s3api create-bucket --bucket "$BUCKET" --region $REGION \
  --create-bucket-configuration LocationConstraint=$REGION
aws s3api put-public-access-block --bucket "$BUCKET" \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-policy --bucket "$BUCKET" --policy "$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {"Sid": "AclCheck", "Effect": "Allow", "Principal": {"Service": "cloudtrail.amazonaws.com"},
     "Action": "s3:GetBucketAcl", "Resource": "arn:aws:s3:::${BUCKET}",
     "Condition": {"StringEquals": {"aws:SourceArn": "arn:aws:cloudtrail:${REGION}:${ACCOUNT_ID}:trail/${TRAIL}"}}},
    {"Sid": "Write", "Effect": "Allow", "Principal": {"Service": "cloudtrail.amazonaws.com"},
     "Action": "s3:PutObject", "Resource": "arn:aws:s3:::${BUCKET}/AWSLogs/${ACCOUNT_ID}/*",
     "Condition": {"StringEquals": {"s3:x-amz-acl": "bucket-owner-full-control",
                                    "aws:SourceArn": "arn:aws:cloudtrail:${REGION}:${ACCOUNT_ID}:trail/${TRAIL}"}}}
  ]
}
EOF
)"
aws cloudtrail create-trail --name $TRAIL --s3-bucket-name "$BUCKET" \
  --is-multi-region-trail --enable-log-file-validation --region $REGION
aws cloudtrail start-logging --name $TRAIL --region $REGION
```

### 2.4 部署人员所需权限

部署人员至少需要以下权限（POC 阶段也可以临时使用管理员角色，但建议按最小权限授权）：

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {"Effect": "Allow", "Action": ["sts:GetCallerIdentity", "cloudtrail:DescribeTrails", "cloudtrail:GetTrailStatus"], "Resource": "*"},
    {"Effect": "Allow", "Action": ["iam:CreateRole", "iam:GetRole", "iam:UpdateAssumeRolePolicy", "iam:PutRolePolicy", "iam:TagRole", "iam:DeleteRolePolicy", "iam:DeleteRole"],
     "Resource": "arn:aws:iam::*:role/high-risk-ops-*"},
    {"Effect": "Allow", "Action": "iam:PassRole", "Resource": "arn:aws:iam::*:role/high-risk-ops-*",
     "Condition": {"StringEquals": {"iam:PassedToService": "lambda.amazonaws.com"}}},
    {"Effect": "Allow", "Action": ["lambda:CreateFunction", "lambda:GetFunction", "lambda:GetFunctionConfiguration", "lambda:UpdateFunctionCode", "lambda:UpdateFunctionConfiguration", "lambda:PutFunctionEventInvokeConfig", "lambda:AddPermission", "lambda:RemovePermission", "lambda:InvokeFunction", "lambda:DeleteFunction", "lambda:TagResource"],
     "Resource": "arn:aws:lambda:eu-central-1:*:function:high-risk-ops-*"},
    {"Effect": "Allow", "Action": ["events:PutRule", "events:PutTargets", "events:RemoveTargets", "events:DeleteRule", "events:DescribeRule"],
     "Resource": "arn:aws:events:eu-central-1:*:rule/high-risk-ops-*"},
    {"Effect": "Allow", "Action": ["sqs:CreateQueue", "sqs:GetQueueUrl", "sqs:GetQueueAttributes", "sqs:SetQueueAttributes", "sqs:TagQueue", "sqs:ReceiveMessage", "sqs:DeleteQueue"],
     "Resource": "arn:aws:sqs:eu-central-1:*:high-risk-ops-*"},
    {"Effect": "Allow", "Action": ["logs:CreateLogGroup", "logs:PutRetentionPolicy", "logs:TagResource", "logs:DeleteLogGroup", "logs:FilterLogEvents", "logs:DescribeLogGroups", "logs:StartLiveTail"],
     "Resource": "*"}
  ]
}
```

运行端到端测试（`test.sh e2e`）还需要：`ec2:RunInstances`、`ec2:TerminateInstances`、`ec2:DescribeInstances`、`ec2:DescribeVpcs`、`ec2:CreateTags`、`ssm:GetParameters`。`test.sh verify` 还需要 `cloudwatch:GetMetricStatistics`。

---

## 3. 部署与验证

逐条 AWS CLI 部署命令（含每步的验证命令、预期输出、常见错误）、验收记录和回滚见《03-实施手册》。下面是可选的一键脚本，步骤与手册 §5 一一对应：

| 命令 | 作用 |
|---|---|
| `./scripts/deploy.sh` | 部署或更新（6 步：检查 Trail → 校验 Webhook → Log Group 与 DLQ → IAM Role → Lambda → EventBridge 规则） |
| `./scripts/test.sh invoke` | 同步调用 Lambda，验证 Lambda → 企微 |
| `./scripts/test.sh invoke-async` | 异步调用，验证重试 → DLQ |
| `./scripts/test.sh e2e` | 新建并终止一台 t4g.nano，产生真实事件 |
| `./scripts/test.sh verify <instance-id>` | 逐跳检查 EventBridge → Lambda → DLQ，并输出 CloudWatch 指标 |
| `./scripts/test.sh dlq` / `logs` | 查看 DLQ（只读）和 Lambda 日志 |
| `./scripts/destroy.sh` | 回滚 / 清理 |

消息样例：

```
【高危操作告警】EC2 实例终止（云资源释放）
> 风险等级: 高
> 操作: TerminateInstances (ec2.amazonaws.com)
> 账号 / 区域: 111122223333 / eu-central-1
> 操作人: arn:aws:sts::111122223333:assumed-role/OpsRole/zhangsan | 类型: AssumedRole | AK: ASIA...
> 来源: 控制台 | IP: 203.0.113.10
> 时间: 2026-11-27 14:30:00 (北京时间) / 06:30:00 UTC
> 资源 (1):
> - i-0123456789abcdef0 (running → shutting-down)
[在 CloudTrail 中查看]
```

---

## 4. 故障排查

| 现象 | 排查方法 |
|---|---|
| `test.sh invoke` 失败 | 运行 `test.sh logs`。`errcode=93000` 表示 Webhook key 无效；`ValueError` 表示环境变量 `WECOM_WEBHOOK_URL` 格式不对 |
| invoke 成功，但 e2e 收不到消息 | ① 确认 Trail 处于 logging 状态；② 在 CloudWatch 指标 `AWS/Events` 中查看规则的 `TriggeredRules` 和 `FailedInvocations`（`./scripts/test.sh verify` 会自动输出）；③ 确认实例在 eu-central-1；④ 等待 5 分钟（CloudTrail 投递延迟） |
| ASG 缩容没有告警 | 这是预期行为：`IGNORE_INVOKED_BY=autoscaling.amazonaws.com`。如需告警，在 config.env 中置空后重新部署 |
| DLQ 中有消息 | `./scripts/test.sh dlq` 查看错误原因。修复后可用 `aws lambda invoke --invocation-type Event` 重放消息体里的 `requestPayload` |
| 消息太多被企微限流 | 每个机器人每分钟最多 20 条。生产环境需要在 Lambda 前加 SQS 做聚合 |

---

## 5. 从 POC 扩展到全量清单

1. **增加场景**：在 `poc/event-patterns/` 新增规则 JSON（参考《01-高危操作事件清单与配置方式》），在 `handler.py` 的 `EVENT_CATALOG` 里登记标题和风险等级，必要时在 `_resources()` 中增加资源解析逻辑；再在 `deploy.sh` 第 6 步增加一组 put-rule、add-permission、put-targets。
2. **全局服务（IAM / CloudFront）**：在 us-east-1 创建规则，目标设为 `arn:aws:events:eu-central-1:<account>:event-bus/default`，并给 EventBridge 配一个具有 `events:PutEvents` 权限的角色；eu-central-1 上再建对应的匹配规则。
3. **多账号**：在各成员账号（或用组织 Trail）建转发规则，把事件发到资源账号的自定义事件总线（总线策略按 `aws:PrincipalOrgID` 授权），由资源账号统一调用 Lambda。
4. **可靠性**：POC 已配置 DLQ。生产环境建议再对 DLQ 的 `ApproximateNumberOfMessagesVisible > 0` 和 Lambda `Errors` 配置 CloudWatch 告警，通过邮件等备用渠道通知，避免企微通道本身故障时没人发现。
5. **邮件**：新增 SNS Topic，订阅邮件地址，Lambda 增加 `sns:Publish`。
