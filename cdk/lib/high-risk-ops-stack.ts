import * as fs from 'fs';
import * as path from 'path';
import {
  CfnDynamicReference, CfnDynamicReferenceService, CfnOutput, Duration, RemovalPolicy, SecretValue, Stack, StackProps, Tags,
} from 'aws-cdk-lib';
import * as events from 'aws-cdk-lib/aws-events';
import * as targets from 'aws-cdk-lib/aws-events-targets';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as lambda from 'aws-cdk-lib/aws-lambda';
import * as destinations from 'aws-cdk-lib/aws-lambda-destinations';
import * as logs from 'aws-cdk-lib/aws-logs';
import * as sqs from 'aws-cdk-lib/aws-sqs';
import { Construct } from 'constructs';

/** 仓库中的 Lambda 代码与 event pattern，CDK 与手动部署（docs/03、docs/06）共用同一份 */
export const LAMBDA_DIR = path.join(__dirname, '..', '..', 'poc', 'lambda');
export const PATTERN_DIR = path.join(__dirname, '..', '..', 'poc', 'event-patterns');

export interface ManifestRule {
  rule: string;
  file: string;
  origin: string[];
  state: 'ENABLED' | 'DISABLED';
  docs: string;
  pending?: string;
  prerequisite?: string;
}

export function loadManifest(): ManifestRule[] {
  const raw = JSON.parse(fs.readFileSync(path.join(PATTERN_DIR, 'manifest.json'), 'utf8'));
  return raw.rules as ManifestRule[];
}

/** 读取 pattern 文件，转换为 CDK EventPattern（只允许 source / detail-type / detail 三个顶层键） */
export function loadPattern(file: string): events.EventPattern {
  const raw = JSON.parse(fs.readFileSync(path.join(PATTERN_DIR, file), 'utf8'));
  const { source, 'detail-type': detailType, detail, ...rest } = raw;
  if (Object.keys(rest).length > 0) {
    throw new Error(`${file}: 不支持的顶层键 ${Object.keys(rest).join(', ')}`);
  }
  return { source, detailType, detail };
}

export interface HighRiskOpsStackProps extends StackProps {
  /** 资源名前缀，默认 high-risk-ops */
  readonly prefix: string;
  /** 企微 Webhook 所在的 SSM SecureString 参数名（需在部署前创建，见 cdk/README.md） */
  readonly webhookParamName: string;
  /** true：忽略 manifest 中的 state，全部规则 ENABLED */
  readonly enableAllRules: boolean;
  /** 不通知由这些服务代为发起的调用（逗号分隔） */
  readonly ignoreInvokedBy: string;
  readonly logRetentionDays: logs.RetentionDays;
  /**
   * FlashDuty（可选）：integration_key 所在 SSM String 参数的版本号。
   * 设置时，每条规则增加第二个目标：EventBridge API destination → FlashDuty（发送原始事件）。
   * 参数值只以动态引用 {{resolve:ssm:...:版本}} 出现在模板中；带版本号，参数更新后重新部署即可生效。
   */
  readonly flashdutyKeyVersion?: string;
  /** integration_key 所在的 SSM String 参数名，默认 /<prefix>/flashduty-integration-key */
  readonly flashdutyParamName?: string;
  /** FlashDuty 推送地址（不含 ?integration_key=） */
  readonly flashdutyEndpoint?: string;
}

export const DEFAULT_FLASHDUTY_ENDPOINT = 'https://api.flashduty.com/event/push/alert/aws/eventbridge';

/**
 * 一个账号 + 一个区域一套：25 条规则 → 本区域 Lambda → 企业微信（可选同时 → API destination → FlashDuty）；失败进入本区域 DLQ。
 * 所有区域使用同一个模板：IAM / CloudFront 事件只出现在 us-east-1，
 * Global Accelerator 只出现在 us-west-2，其他区域的对应规则不会被触发，也不产生费用。
 */
export class HighRiskOpsStack extends Stack {
  constructor(scope: Construct, id: string, props: HighRiskOpsStackProps) {
    super(scope, id, props);
    const { prefix } = props;
    const functionName = `${prefix}-notifier`;

    const logGroup = new logs.LogGroup(this, 'NotifierLogs', {
      logGroupName: `/aws/lambda/${functionName}`,
      retention: props.logRetentionDays,
      removalPolicy: RemovalPolicy.DESTROY,
    });

    // 同一个队列接收两类失败：① Lambda 异步调用重试后仍失败 ② EventBridge 无法调用 Lambda
    const dlq = new sqs.Queue(this, 'NotifierDlq', {
      queueName: `${prefix}-notifier-dlq`,
      retentionPeriod: Duration.days(14),
      encryption: sqs.QueueEncryption.SQS_MANAGED,
      enforceSSL: true,
      removalPolicy: RemovalPolicy.DESTROY,
    });
    // 一条语句覆盖所有本前缀规则。CDK 默认每条规则加一条语句，25 条会超过 SQS 策略 20 条语句的上限
    dlq.addToResourcePolicy(new iam.PolicyStatement({
      sid: 'AllowEventBridgeRulesDLQ',
      principals: [new iam.ServicePrincipal('events.amazonaws.com')],
      actions: ['sqs:SendMessage'],
      resources: [dlq.queueArn],
      conditions: {
        ArnLike: { 'aws:SourceArn': this.formatArn({ service: 'events', resource: 'rule', resourceName: `${prefix}-*` }) },
        StringEquals: { 'aws:SourceAccount': this.account },
      },
    }));
    // 规则目标引用"导入"的同一队列：CDK 不再为每条规则追加队列策略
    const dlqRef = sqs.Queue.fromQueueArn(this, 'NotifierDlqRef', dlq.queueArn);

    const webhookParamArn = this.formatArn({
      service: 'ssm',
      resource: 'parameter',
      resourceName: props.webhookParamName.replace(/^\//, ''),
    });

    // 最小权限：只写自己的日志组、只读 Webhook 参数（aws/ssm 默认密钥解密无需额外 KMS 权限）、只写本 DLQ
    const role = new iam.Role(this, 'NotifierRole', {
      assumedBy: new iam.ServicePrincipal('lambda.amazonaws.com'),
      description: `Execution role for ${functionName}`,
    });
    role.addToPolicy(new iam.PolicyStatement({
      sid: 'WriteOwnLogs',
      actions: ['logs:CreateLogStream', 'logs:PutLogEvents'],
      resources: [`${logGroup.logGroupArn}`],
    }));
    role.addToPolicy(new iam.PolicyStatement({
      sid: 'ReadWebhookParam',
      actions: ['ssm:GetParameter'],
      resources: [webhookParamArn],
    }));

    const fn = new lambda.Function(this, 'Notifier', {
      functionName,
      description: 'High-risk operation notifier -> WeCom',
      runtime: lambda.Runtime.PYTHON_3_13,
      architecture: lambda.Architecture.ARM_64,
      handler: 'handler.lambda_handler',
      code: lambda.Code.fromAsset(LAMBDA_DIR, { exclude: ['__pycache__', '*.pyc'] }),
      timeout: Duration.seconds(15),
      memorySize: 128,
      role,
      logGroup,
      environment: {
        WECOM_WEBHOOK_PARAM: props.webhookParamName,
        IGNORE_INVOKED_BY: props.ignoreInvokedBy,
        LOG_LEVEL: 'INFO',
      },
      // 异步调用：失败后重试 2 次，仍失败则投递到 DLQ（SqsDestination 会给角色加 sqs:SendMessage）
      retryAttempts: 2,
      maxEventAge: Duration.hours(1),
      onFailure: new destinations.SqsDestination(dlq),
    });

    // FlashDuty（可选）：Connection（API Key = integration_key）+ API destination（推送地址?integration_key=...）
    let flashduty: targets.ApiDestination | undefined;
    if (props.flashdutyKeyVersion) {
      if (!/^[0-9]+$/.test(props.flashdutyKeyVersion)) {
        throw new Error(`flashdutyKeyVersion 必须是 SSM 参数版本号（数字），当前: ${props.flashdutyKeyVersion}`);
      }
      const paramName = props.flashdutyParamName ?? `/${prefix}/flashduty-integration-key`;
      const keyRef = new CfnDynamicReference(CfnDynamicReferenceService.SSM, `${paramName}:${props.flashdutyKeyVersion}`);
      const connection = new events.Connection(this, 'FlashdutyConnection', {
        connectionName: `${prefix}-flashduty`,
        description: 'FlashDuty AWS EventBridge integration',
        authorization: events.Authorization.apiKey('Flashduty', SecretValue.cfnDynamicReference(keyRef)),
      });
      const destination = new events.ApiDestination(this, 'FlashdutyDestination', {
        apiDestinationName: `${prefix}-flashduty`,
        description: 'FlashDuty AWS EventBridge integration',
        connection,
        endpoint: `${props.flashdutyEndpoint ?? DEFAULT_FLASHDUTY_ENDPOINT}?integration_key=${keyRef.toString()}`,
        httpMethod: events.HttpMethod.POST,
        rateLimitPerSecond: 20,
      });
      // 不配置 Input transformer：FlashDuty 要求原始 EventBridge 事件
      flashduty = new targets.ApiDestination(destination, {
        deadLetterQueue: dlqRef,
        retryAttempts: 4,
        maxEventAge: Duration.hours(1),
      });
    }

    const manifest = loadManifest();
    let enabled = 0;
    for (const r of manifest) {
      const isEnabled = props.enableAllRules || r.state === 'ENABLED';
      if (isEnabled) enabled++;
      const rule = new events.Rule(this, `Rule-${r.rule}`, {
        ruleName: `${prefix}-${r.rule}`,
        description: `High-risk ops: ${r.rule} -> ${functionName}`,
        enabled: isEnabled,
        eventPattern: loadPattern(r.file),
      });
      rule.addTarget(new targets.LambdaFunction(fn, {
        deadLetterQueue: dlqRef,
        retryAttempts: 4,
        maxEventAge: Duration.hours(1),
      }));
      if (flashduty) rule.addTarget(flashduty);
    }

    Tags.of(this).add('Project', prefix);
    new CfnOutput(this, 'FunctionName', { value: fn.functionName });
    new CfnOutput(this, 'DlqUrl', { value: dlq.queueUrl });
    new CfnOutput(this, 'Flashduty', { value: flashduty ? `enabled (key version ${props.flashdutyKeyVersion})` : 'disabled' });
    new CfnOutput(this, 'Rules', { value: `${manifest.length} total, ${enabled} enabled` });
  }
}
