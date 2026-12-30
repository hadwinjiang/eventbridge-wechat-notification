#!/usr/bin/env node
import { App } from 'aws-cdk-lib';
import * as logs from 'aws-cdk-lib/aws-logs';
import { HighRiskOpsStack } from '../lib/high-risk-ops-stack';

// 部署目标 = 当前凭证的账号 + 当前区域（AWS_REGION / profile 区域）。
// 一次部署只针对一个账号的一个区域；多区域按 README 循环执行。
const app = new App();
const ctx = (key: string) => app.node.tryGetContext(key);

const account = process.env.CDK_DEFAULT_ACCOUNT;
const region = process.env.CDK_DEFAULT_REGION;
if (!region) {
  throw new Error('无法确定部署区域：请设置 AWS_REGION，例如 AWS_REGION=eu-central-1 npx cdk deploy');
}

new HighRiskOpsStack(app, 'HighRiskOps', {
  env: { account, region },
  description: 'High-risk operation alerts: EventBridge rules -> Lambda -> WeCom (one stack per account/region)',
  prefix: ctx('prefix'),
  webhookParamName: ctx('webhookParamName'),
  enableAllRules: String(ctx('enableAllRules')) === 'true',
  ignoreInvokedBy: ctx('ignoreInvokedBy'),
  logRetentionDays: Number(ctx('logRetentionDays')) as logs.RetentionDays,
  flashdutyKeyVersion: ctx('flashdutyKeyVersion') !== undefined ? String(ctx('flashdutyKeyVersion')) : undefined,
  flashdutyParamName: ctx('flashdutyParamName'),
  flashdutyEndpoint: ctx('flashdutyEndpoint'),
});
