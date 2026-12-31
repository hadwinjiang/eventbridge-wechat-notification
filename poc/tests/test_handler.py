"""本地单元测试（无需 AWS 凭证、不发送真实请求）: python3 -I poc/tests/test_handler.py"""

import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

POC = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(POC / "lambda"))
os.environ["WECOM_WEBHOOK_URL"] = "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=test"
os.environ.setdefault("IGNORE_INVOKED_BY", "autoscaling.amazonaws.com")

import handler  # noqa: E402


def sample_event():
    raw = (POC / "events" / "terminate-instances-sample.json").read_text()
    raw = (raw.replace("__ACCOUNT_ID__", "111122223333").replace("__REGION__", "eu-central-1")
              .replace("__EVENT_TIME__", "2026-11-27T06:30:00Z").replace("__EVENT_ID__", "abc-123"))
    return json.loads(raw)


class FakeResp:
    def __init__(self, body): self.body = body
    def read(self): return json.dumps(self.body).encode()
    def __enter__(self): return self
    def __exit__(self, *a): return False


class HandlerTest(unittest.TestCase):
    def test_markdown_content(self):
        md = handler.build_markdown(sample_event())
        print("\n----- 消息预览 -----\n" + md + "\n--------------------")
        self.assertIn("EC2 实例终止", md)
        self.assertIn("i-0123456789abcdef0 (running → shutting-down)", md)
        self.assertIn("2026-11-27 14:30:00 (北京时间)", md)
        self.assertIn("ASIAEXAMPLEKEY", md)
        self.assertIn("#/events/abc-123", md)
        self.assertLessEqual(len(md.encode()), handler.MAX_MARKDOWN_BYTES)

    def test_send(self):
        with mock.patch("urllib.request.urlopen", return_value=FakeResp({"errcode": 0})) as m:
            self.assertEqual(handler.lambda_handler(sample_event(), None)["status"], "sent")
        req = m.call_args[0][0]
        self.assertEqual(json.loads(req.data)["msgtype"], "markdown")

    def test_wecom_error_raises(self):
        with mock.patch("urllib.request.urlopen", return_value=FakeResp({"errcode": 93000, "errmsg": "invalid"})):
            with self.assertRaises(RuntimeError):
                handler.lambda_handler(sample_event(), None)

    def test_skip_autoscaling(self):
        ev = sample_event()
        ev["detail"]["userIdentity"]["invokedBy"] = "autoscaling.amazonaws.com"
        with mock.patch("urllib.request.urlopen") as m:
            self.assertEqual(handler.lambda_handler(ev, None)["status"], "skipped")
        m.assert_not_called()

    def test_skip_failed_call(self):
        ev = sample_event()
        ev["detail"]["errorCode"] = "Client.UnauthorizedOperation"
        self.assertEqual(handler.lambda_handler(ev, None)["status"], "skipped")

    def test_truncate_many_instances(self):
        ev = sample_event()
        ev["detail"]["responseElements"]["instancesSet"]["items"] = [
            {"instanceId": f"i-{n:017x}", "currentState": {"name": "shutting-down"},
             "previousState": {"name": "running"}} for n in range(200)]
        md = handler.build_markdown(ev)
        self.assertIn("另有 180 个", md)
        self.assertLessEqual(len(md.encode()), handler.MAX_MARKDOWN_BYTES)

    def test_dummy_webhook_skips_post(self):
        dummy = "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=dummy"
        with mock.patch.dict(os.environ, {"WECOM_WEBHOOK_URL": dummy}), \
                mock.patch("urllib.request.urlopen") as m:
            out = handler.lambda_handler(sample_event(), None)
        self.assertEqual(out["status"], "skipped")
        self.assertEqual(out["reason"], "dummy webhook")
        m.assert_not_called()

    def test_reject_non_wecom_url(self):
        with mock.patch.dict(os.environ, {"WECOM_WEBHOOK_URL": "https://evil.example.com/hook"}):
            with self.assertRaises(ValueError):
                handler._get_webhook_url()

    def test_webhook_from_ssm_param_cached(self):
        good = "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=from-ssm"
        env = {"WECOM_WEBHOOK_URL": "", "WECOM_WEBHOOK_PARAM": "/high-risk-ops/wecom-webhook"}
        handler._webhook_cache.update(url=None, expires=0.0)
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(handler, "_read_webhook_param", return_value=good) as read:
            self.assertEqual(handler._get_webhook_url(), good)
            self.assertEqual(handler._get_webhook_url(), good)
            read.assert_called_once_with("/high-risk-ops/wecom-webhook")
        handler._webhook_cache.update(url=None, expires=0.0)

    def test_ssm_param_value_still_validated(self):
        env = {"WECOM_WEBHOOK_URL": "", "WECOM_WEBHOOK_PARAM": "/p"}
        handler._webhook_cache.update(url=None, expires=0.0)
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(handler, "_read_webhook_param", return_value="https://evil.example.com/x"):
            with self.assertRaises(ValueError):
                handler._get_webhook_url()
        handler._webhook_cache.update(url=None, expires=0.0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
