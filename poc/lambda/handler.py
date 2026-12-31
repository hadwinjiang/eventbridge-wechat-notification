"""高危操作通知：EventBridge (AWS API Call via CloudTrail) -> 企业微信群机器人 Webhook.

- Webhook URL 通过环境变量 WECOM_WEBHOOK_URL 传入，或通过 WECOM_WEBHOOK_PARAM 指定 SSM SecureString 参数名
- 新增场景：在 EVENT_CATALOG 中登记 eventName，并在 EventBridge 规则中加入对应 event pattern
"""

import json
import logging
import os
import time
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

logger = logging.getLogger()
logger.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

# 由这些 AWS 服务代为发起的调用不通知（如 ASG 缩容触发的 TerminateInstances）
IGNORE_INVOKED_BY = {
    s.strip() for s in os.environ.get("IGNORE_INVOKED_BY", "").split(",") if s.strip()
}
ALLOWED_WEBHOOK_HOST = "qyapi.weixin.qq.com"
# 暂时没有企微群时使用的占位 Webhook（key=dummy）：不发送企微，只记录日志（例如只用 FlashDuty 时）
DUMMY_WEBHOOK_KEY = "dummy"
MAX_MARKDOWN_BYTES = 4096  # 企微 markdown 消息上限
HTTP_TIMEOUT_SECONDS = 5
BJT = timezone(timedelta(hours=8))

# eventName -> 展示标题 / 风险等级（与客户高危操作清单对应）
EVENT_CATALOG = {
    "TerminateInstances": {"title": "EC2 实例终止（云资源释放）", "risk": "高"},
}


_webhook_cache = {"url": None, "expires": 0.0}
WEBHOOK_CACHE_SECONDS = 300  # 轮换 SSM 参数后最多 5 分钟生效


def _read_webhook_param(name):
    import boto3  # Lambda 运行时自带；只在使用 SSM 参数时才导入

    resp = boto3.client("ssm").get_parameter(Name=name, WithDecryption=True)
    return resp["Parameter"]["Value"]


def _get_webhook_url():
    """Webhook 来源（优先级从高到低）：
    1. 环境变量 WECOM_WEBHOOK_URL（POC 手动部署方式）
    2. 环境变量 WECOM_WEBHOOK_PARAM 指向的 SSM SecureString（CDK 部署方式，模板中不含 URL）
    """
    url = os.environ.get("WECOM_WEBHOOK_URL", "")
    param = os.environ.get("WECOM_WEBHOOK_PARAM", "")
    if not url and param:
        now = time.monotonic()
        if _webhook_cache["url"] is None or now >= _webhook_cache["expires"]:
            _webhook_cache["url"] = _read_webhook_param(param)
            _webhook_cache["expires"] = now + WEBHOOK_CACHE_SECONDS
        url = _webhook_cache["url"]
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or parsed.hostname != ALLOWED_WEBHOOK_HOST:
        raise ValueError(f"环境变量 WECOM_WEBHOOK_URL 必须为 https://{ALLOWED_WEBHOOK_HOST}/...")
    return url


def _fmt_time(event_time):
    try:
        dt = datetime.strptime(event_time, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return str(event_time)
    return f"{dt.astimezone(BJT):%Y-%m-%d %H:%M:%S} (北京时间) / {dt:%H:%M:%S} UTC"


def _operator(identity):
    arn = identity.get("arn") or identity.get("principalId") or "unknown"
    parts = [f"`{arn}`"]
    if identity.get("type"):
        parts.append(f"类型: {identity['type']}")
    if identity.get("accessKeyId"):
        parts.append(f"AK: {identity['accessKeyId']}")
    return " | ".join(parts)


def _channel(detail):
    if detail.get("sessionCredentialFromConsole") == "true":
        return "控制台"
    ua = (detail.get("userAgent") or "").lower()
    if "aws-cli" in ua:
        return "AWS CLI"
    if "terraform" in ua:
        return "Terraform"
    if "boto" in ua or "aws-sdk" in ua:
        return "SDK"
    return (detail.get("userAgent") or "unknown")[:60]


def _resources(detail):
    """返回资源描述列表。已知事件做结构化解析，其他事件回退为 requestParameters 摘要。"""
    name = detail.get("eventName")
    if name == "TerminateInstances":
        items = ((detail.get("responseElements") or {}).get("instancesSet") or {}).get("items") or []
        if items:
            return [
                f"{i.get('instanceId')} ({(i.get('previousState') or {}).get('name', '?')}"
                f" → {(i.get('currentState') or {}).get('name', '?')})"
                for i in items
            ]
        req = ((detail.get("requestParameters") or {}).get("instancesSet") or {}).get("items") or []
        return [i.get("instanceId", "?") for i in req]
    params = detail.get("requestParameters")
    return [json.dumps(params, ensure_ascii=False)[:500]] if params else []


def build_markdown(event):
    detail = event.get("detail", {})
    name = detail.get("eventName", "unknown")
    meta = EVENT_CATALOG.get(name, {"title": name, "risk": "高"})
    region = detail.get("awsRegion") or event.get("region", "")
    event_id = detail.get("eventID", "")
    resources = _resources(detail)

    lines = [
        f'## <font color="warning">【高危操作告警】{meta["title"]}</font>',
        f'> 风险等级: <font color="warning">{meta["risk"]}</font>',
        f"> 操作: **{name}** ({detail.get('eventSource', '')})",
        f"> 账号 / 区域: {detail.get('recipientAccountId') or event.get('account', '')} / {region}",
        f"> 操作人: {_operator(detail.get('userIdentity') or {})}",
        f"> 来源: {_channel(detail)} | IP: {detail.get('sourceIPAddress', '')}",
        f"> 时间: {_fmt_time(detail.get('eventTime'))}",
        f"> 资源 ({len(resources)}):",
    ]
    lines += [f"> - {r}" for r in resources[:20]]
    if len(resources) > 20:
        lines.append(f"> - ... 另有 {len(resources) - 20} 个")
    if event_id and region:
        lines.append(
            f"[在 CloudTrail 中查看](https://{region}.console.aws.amazon.com/cloudtrailv2/home"
            f"?region={region}#/events/{event_id})"
        )

    text = "\n".join(lines)
    encoded = text.encode("utf-8")
    if len(encoded) > MAX_MARKDOWN_BYTES:
        text = encoded[: MAX_MARKDOWN_BYTES - 20].decode("utf-8", errors="ignore") + "\n...(已截断)"
    return text


def _post_wecom(markdown):
    body = json.dumps({"msgtype": "markdown", "markdown": {"content": markdown}}).encode("utf-8")
    req = urllib.request.Request(
        _get_webhook_url(), data=body, headers={"Content-Type": "application/json"}, method="POST"
    )
    with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SECONDS) as resp:
        result = json.loads(resp.read().decode("utf-8"))
    if result.get("errcode") != 0:
        # 抛异常让 Lambda 异步重试
        raise RuntimeError(f"企微返回错误: errcode={result.get('errcode')} errmsg={result.get('errmsg')}")
    return result


def lambda_handler(event, context):
    detail = event.get("detail", {})
    summary = {
        "eventID": detail.get("eventID"),
        "eventName": detail.get("eventName"),
        "principal": (detail.get("userIdentity") or {}).get("arn"),
        "resources": _resources(detail)[:20],
    }
    logger.info("received: %s", json.dumps(summary, ensure_ascii=False))

    if detail.get("errorCode"):
        logger.info("skip failed call: %s", summary)
        return {"status": "skipped", "reason": "errorCode"}

    invoked_by = (detail.get("userIdentity") or {}).get("invokedBy")
    if invoked_by in IGNORE_INVOKED_BY:
        logger.info("skip service-invoked call (%s): %s", invoked_by, summary)
        return {"status": "skipped", "reason": f"invokedBy={invoked_by}"}

    url = _get_webhook_url()
    if urllib.parse.parse_qs(urllib.parse.urlparse(url).query).get("key") == [DUMMY_WEBHOOK_KEY]:
        logger.info("skip wecom (dummy webhook): %s", summary)
        return {"status": "skipped", "reason": "dummy webhook", **summary}

    _post_wecom(build_markdown(event))
    logger.info("notified: %s", summary)
    return {"status": "sent", **summary}
