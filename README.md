# AWS 高危操作告警 → 企业微信（POC）

通过 CloudTrail + EventBridge 捕获 AWS 高危操作，由 Lambda 推送到企业微信群机器人；投递失败的事件进入 SQS 死信队列。当前 POC 场景：**EC2 TerminateInstances**，部署区域 **eu-central-1**。

## 架构

```mermaid
flowchart LR
    OP["运维人员 / 程序<br/>Console, CLI, SDK, Terraform"]

    subgraph AWS["AWS 账号 - eu-central-1 法兰克福"]
        EC2["Amazon EC2<br/>TerminateInstances"]
        CT["AWS CloudTrail<br/>Trail - logging"]
        EB["Amazon EventBridge<br/>default 总线<br/>规则 high-risk-ops-ec2-terminate-instances"]
        L["AWS Lambda<br/>high-risk-ops-notifier<br/>Python 3.13 / arm64"]
        DLQ[("Amazon SQS 死信队列<br/>high-risk-ops-notifier-dlq")]
        CW["CloudWatch Logs<br/>/aws/lambda/high-risk-ops-notifier"]
        IAM["IAM Role<br/>只能写日志 + 写 DLQ"]
    end

    WX["企业微信群机器人<br/>qyapi.weixin.qq.com"]

    OP -->|"1 API 调用"| EC2
    EC2 -.->|"2 记录管理事件"| CT
    CT -->|"3 AWS API Call via CloudTrail"| EB
    EB -->|"4 匹配成功的调用 - 异步调用"| L
    L -->|"5 HTTPS POST 消息"| WX
    L -.->|"发送失败 - 重试 2 次后 OnFailure"| DLQ
    EB -.->|"无法调用 Lambda - DeadLetterConfig"| DLQ
    L -->|"写日志"| CW
    IAM -.->|"执行角色"| L
```

| 序号 | 环节 | 说明 |
|---|---|---|
| 1 | 运维人员终止 EC2 实例 | 任何方式的调用都会被记录：控制台、CLI、SDK、Terraform |
| 2 | CloudTrail 记录事件 | 前提：账号中有处于 logging 状态的 Trail |
| 3 | 事件进入 EventBridge | 投递到同区域的 default 总线 |
| 4 | 规则匹配并调用 Lambda | 只匹配执行成功的调用（`errorCode` 不存在）；实测从终止到 Lambda 收到事件只需几秒 |
| 5 | Lambda 推送企微消息 | 消息包含操作人、AK、来源 IP、北京时间、实例 ID 与状态、CloudTrail 链接；Auto Scaling 自动缩容不推送 |
| 失败兜底 | 失败事件进入 DLQ | 企微报错或超时：首次执行后自动重试 2 次（约 3 分钟），仍失败就进入 DLQ。EventBridge 调不到 Lambda 时（如权限被删）也进入同一个 DLQ |

## 文档

| 文档 | 读者 | 内容 |
|---|---|---|
| [01-高危操作事件清单与配置方式](docs/01-高危操作事件清单与配置方式.md) | 客户 / 方案 | 14 个高危场景对应的 CloudTrail 事件、规则写法、待确认项 |
| [02-POC部署指南-TerminateInstances](docs/02-POC部署指南-TerminateInstances.md) | 方案 / 审核 | 架构、前置条件、权限、故障排查、扩展路线 |
| [03-实施手册](docs/03-实施手册.md) | **实施人员** | 预检 → 部署 → 验证 → 验收 → 回滚，按步骤执行 |
| [04-新增高危操作事件清单-20261207](docs/04-新增高危操作事件清单-20261207.md) | 客户 / 方案 | 中间件、数据库、容器、AI 网关、可观测类场景映射与待确认项 |
| [05-全量事件规则实施方案](docs/05-全量事件规则实施方案.md) | 方案 / 实施 | 25 条 event pattern、跨区域转发、Lambda 与脚本改造、分阶段上线 |
| [06-全量部署实施手册](docs/06-全量部署实施手册.md) | **实施人员** | 全量规则 + 跨区域转发 + S3 数据事件的逐步部署、e2e 验证、验收、回滚 |
| [cdk/README](cdk/README.md) | 实施人员 | CDK 部署：每个账号/区域一套规则 + 本区域 Lambda，所有区域同一模板 |
| [07-CloudShell部署手册](docs/07-CloudShell部署手册.md) | **实施人员** | 在 AWS CloudShell 中 clone 项目，用 CDK 逐区域部署、验证、轮换 Webhook、删除 |
| [08-多账号自助部署手册（环境变量凭证）](docs/08-多账号自助部署手册（环境变量凭证）.md) | **客户自助部署** | 在自己的机器上用每个账号的 AK/SK（环境变量），逐个账号执行 deploy.sh 部署 |

## 部署方式

**推荐：按《[03-实施手册](docs/03-实施手册.md)》逐条执行 AWS CLI 命令**（§3 设置变量 → §4 预检 → §5.1~5.8 部署 → §6 验证 → §9 回滚）。每一步都有验证命令和预期输出，出错时能直接定位到具体步骤。

```bash
git clone https://github.com/hadwinjiang/eventbridge-wechat-notification.git
cd eventbridge-wechat-notification/poc
# 然后按 docs/03-实施手册.md 执行
```

可选：熟悉流程后，可以用 `poc/scripts/deploy.sh` / `test.sh` / `destroy.sh` 快速重建或清理环境（步骤与手册 §5 一一对应）。

只依赖 AWS CLI v2、jq（≥1.6）、zip、bash，不依赖 SAM 或 CloudFormation。
