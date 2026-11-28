# AWS 高危操作告警 → 企业微信（POC）

通过 CloudTrail + EventBridge 捕获 AWS 高危操作，由 Lambda 推送到企业微信群机器人；投递失败的事件进入 SQS 死信队列。当前 POC 场景：**EC2 TerminateInstances**，部署区域 **eu-central-1**。

## 文档

| 文档 | 读者 | 内容 |
|---|---|---|
| [01-高危操作事件清单与配置方式](docs/01-高危操作事件清单与配置方式.md) | 客户 / 方案 | 14 个高危场景对应的 CloudTrail 事件、规则写法、待确认项 |
| [02-POC部署指南-TerminateInstances](docs/02-POC部署指南-TerminateInstances.md) | 方案 / 审核 | 架构、前置条件、权限、故障排查、扩展路线 |
| [03-实施手册](docs/03-实施手册.md) | **实施人员** | 预检 → 部署 → 验证 → 验收 → 回滚，按步骤执行 |

## 部署方式

**推荐：按《[03-实施手册](docs/03-实施手册.md)》逐条执行 AWS CLI 命令**（§3 设置变量 → §4 预检 → §5.1~5.8 部署 → §6 验证 → §9 回滚）。每一步都有验证命令和预期输出，出错时能直接定位到具体步骤。

```bash
git clone https://github.com/hadwinjiang/eventbridge-wechat-notification.git
cd eventbridge-wechat-notification/poc
# 然后按 docs/03-实施手册.md 执行
```

可选：熟悉流程后，可以用 `poc/scripts/deploy.sh` / `test.sh` / `destroy.sh` 快速重建或清理环境（步骤与手册 §5 一一对应）。

只依赖 AWS CLI v2、jq（≥1.6）、zip、bash，不依赖 SAM 或 CloudFormation。
