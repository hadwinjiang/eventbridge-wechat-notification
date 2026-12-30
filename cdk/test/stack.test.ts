import { App } from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import * as fs from 'fs';
import * as path from 'path';
import { HighRiskOpsStack, PATTERN_DIR, loadManifest } from '../lib/high-risk-ops-stack';

function synth(enableAllRules = false, flashdutyKeyVersion?: string): Template {
  const app = new App();
  const stack = new HighRiskOpsStack(app, 'Test', {
    env: { account: '111122223333', region: 'eu-central-1' },
    prefix: 'high-risk-ops',
    webhookParamName: '/high-risk-ops/wecom-webhook',
    enableAllRules,
    ignoreInvokedBy: 'autoscaling.amazonaws.com',
    logRetentionDays: 30,
    flashdutyKeyVersion,
  });
  return Template.fromStack(stack);
}

const manifest = loadManifest();
const t = synth();

test('每条 manifest 规则一条 EventBridge 规则，状态与 manifest 一致', () => {
  const rules = t.findResources('AWS::Events::Rule');
  expect(Object.keys(rules)).toHaveLength(manifest.length);
  for (const r of manifest) {
    t.hasResourceProperties('AWS::Events::Rule', { Name: `high-risk-ops-${r.rule}`, State: r.state });
  }
});

test('enableAllRules=true 时全部规则 ENABLED', () => {
  const rules = Object.values(synth(true).findResources('AWS::Events::Rule'));
  expect(rules.every((r: any) => r.Properties.State === 'ENABLED')).toBe(true);
});

test('规则 pattern 与仓库文件完全一致', () => {
  const rules = t.findResources('AWS::Events::Rule');
  const byName = Object.fromEntries(Object.values(rules).map((r: any) => [r.Properties.Name, r.Properties.EventPattern]));
  for (const r of manifest) {
    const expected = JSON.parse(fs.readFileSync(path.join(PATTERN_DIR, r.file), 'utf8'));
    expect(byName[`high-risk-ops-${r.rule}`]).toEqual(expected);
  }
});

test('每条规则目标为 Lambda，带 DLQ 和重试策略', () => {
  const rules = Object.values(t.findResources('AWS::Events::Rule')) as any[];
  for (const r of rules) {
    expect(r.Properties.Targets).toHaveLength(1);
    expect(r.Properties.Targets[0]).toMatchObject({
      RetryPolicy: { MaximumRetryAttempts: 4, MaximumEventAgeInSeconds: 3600 },
      DeadLetterConfig: { Arn: { "Fn::GetAtt": [expect.stringMatching(/^NotifierDlq/), "Arn"] } },
    });
  }
});

test('DLQ 队列策略只有前缀通配的 EventBridge 语句（不随规则数增长）', () => {
  const policies = Object.values(t.findResources('AWS::SQS::QueuePolicy')) as any[];
  expect(policies).toHaveLength(1);
  const sids = policies[0].Properties.PolicyDocument.Statement.map((s: any) => s.Sid);
  expect(sids.filter((s: string) => s === 'AllowEventBridgeRulesDLQ')).toHaveLength(1);
  expect(sids.length).toBeLessThanOrEqual(2); // + enforceSSL 拒绝语句
});

test('Lambda 从 SSM 参数读取 Webhook，模板中不含 Webhook URL', () => {
  t.hasResourceProperties('AWS::Lambda::Function', {
    FunctionName: 'high-risk-ops-notifier',
    Runtime: 'python3.13',
    Architectures: ['arm64'],
    Environment: { Variables: { WECOM_WEBHOOK_PARAM: '/high-risk-ops/wecom-webhook', IGNORE_INVOKED_BY: 'autoscaling.amazonaws.com' } },
  });
  expect(JSON.stringify(t.toJSON())).not.toContain('qyapi.weixin.qq.com');
});

test('Lambda 异步调用：重试 2 次后进入 DLQ', () => {
  t.hasResourceProperties('AWS::Lambda::EventInvokeConfig', {
    MaximumRetryAttempts: 2,
    MaximumEventAgeInSeconds: 3600,
    DestinationConfig: { OnFailure: { Destination: Match.anyValue() } },
  });
});

test('执行角色最小权限：无托管策略，无通配资源', () => {
  const roles = Object.values(t.findResources('AWS::IAM::Role')) as any[];
  const notifierRole = roles.find((r) => r.Properties.Description === 'Execution role for high-risk-ops-notifier');
  expect(notifierRole.Properties.ManagedPolicyArns).toBeUndefined();
  const statements = (Object.values(t.findResources('AWS::IAM::Policy')) as any[])
    .flatMap((p) => p.Properties.PolicyDocument.Statement);
  expect(statements.map((s) => s.Action).flat().sort()).toEqual(
    ['logs:CreateLogStream', 'logs:PutLogEvents', 'sqs:GetQueueAttributes', 'sqs:GetQueueUrl', 'sqs:SendMessage', 'ssm:GetParameter'].sort());
  expect(statements.some((s) => s.Resource === '*')).toBe(false);
});

test('未配置 FlashDuty 时不创建 Connection / API destination', () => {
  expect(Object.keys(t.findResources('AWS::Events::Connection'))).toHaveLength(0);
  expect(Object.keys(t.findResources('AWS::Events::ApiDestination'))).toHaveLength(0);
});

describe('配置 FlashDuty', () => {
  const f = synth(false, '3');
  const ref = '{{resolve:ssm:/high-risk-ops/flashduty-integration-key:3}}';

  test('一个 Connection + 一个 API destination，key 只以带版本的 SSM 动态引用出现', () => {
    expect(Object.keys(f.findResources('AWS::Events::Connection'))).toHaveLength(1);
    f.hasResourceProperties('AWS::Events::Connection', {
      Name: 'high-risk-ops-flashduty',
      AuthorizationType: 'API_KEY',
      AuthParameters: { ApiKeyAuthParameters: { ApiKeyName: 'Flashduty', ApiKeyValue: ref } },
    });
    const dest = Object.values(f.findResources('AWS::Events::ApiDestination')) as any[];
    expect(dest).toHaveLength(1);
    expect(dest[0].Properties.HttpMethod).toBe('POST');
    expect(JSON.stringify(dest[0].Properties.InvocationEndpoint)).toContain(
      'https://api.flashduty.com/event/push/alert/aws/eventbridge?integration_key=');
    expect(JSON.stringify(dest[0].Properties.InvocationEndpoint)).toContain(ref);
  });

  test('每条规则两个目标：Lambda + API destination（原始事件、DLQ、重试）', () => {
    const rules = Object.values(f.findResources('AWS::Events::Rule')) as any[];
    expect(rules).toHaveLength(manifest.length);
    for (const r of rules) {
      expect(r.Properties.Targets).toHaveLength(2);
      const api = r.Properties.Targets.find((x: any) => JSON.stringify(x.Arn).includes('FlashdutyDestination'));
      expect(api).toMatchObject({
        RetryPolicy: { MaximumRetryAttempts: 4, MaximumEventAgeInSeconds: 3600 },
        DeadLetterConfig: { Arn: { 'Fn::GetAtt': [expect.stringMatching(/^NotifierDlq/), 'Arn'] } },
        RoleArn: { 'Fn::GetAtt': [expect.stringMatching(/^FlashdutyDestinationEventsRole/), 'Arn'] },
      });
      expect(api.Input).toBeUndefined();
      expect(api.InputTransformer).toBeUndefined();
    }
  });

  test('DLQ 策略仍只有一条 EventBridge 语句；API destination 角色只能调用本 destination', () => {
    const policies = Object.values(f.findResources('AWS::SQS::QueuePolicy')) as any[];
    expect(policies).toHaveLength(1);
    expect(policies[0].Properties.PolicyDocument.Statement.length).toBeLessThanOrEqual(2);
    const statements = (Object.values(f.findResources('AWS::IAM::Policy')) as any[])
      .flatMap((p) => p.Properties.PolicyDocument.Statement)
      .filter((s) => s.Action === 'events:InvokeApiDestination');
    expect(statements).toHaveLength(1);
    expect(JSON.stringify(statements[0].Resource)).toContain('FlashdutyDestination');
  });

  test('flashdutyKeyVersion 不是数字时报错', () => {
    expect(() => synth(false, 'abc')).toThrow(/版本号/);
  });
});
