#!/usr/bin/env python3
"""把一条（或一批）需要 Tony 注意的消息推到 AI 每日看板。

只用 Python 标准库，Windows / macOS / Linux 都能跑。
钥匙从环境变量 AI_DAILY_TOKEN 读；没有的话依次读 Hermes 的 .env：
  $HERMES_HOME/.env、~/AppData/Local/hermes/.env、~/.hermes/.env

用法：
  python ai_daily_push.py --title "合同今天要签" --priority high --category 工作 \
      --body "SafeHub SOW 等你签字" --url https://... --tags SOW,签字 --dedupe-key sow-safehub
  python ai_daily_push.py --json items.json        # 文件里是一个对象，或 {"items": [...]}（最多 20 条）
  echo '{"title":"..."}' | python ai_daily_push.py --json -
  python ai_daily_push.py --check                  # 只检查钥匙和网络，不推送

成功时打印 JSON 结果、退出码 0；失败打印原因、退出码 1。
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

PUSH_URL = "https://yfiglrmgxttthuaslqeq.supabase.co/functions/v1/ai-push"

try:  # Windows 控制台中文不乱码
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
except Exception:
    pass


def load_token():
    tok = os.environ.get("AI_DAILY_TOKEN", "").strip()
    if tok:
        return tok
    candidates = []
    if os.environ.get("HERMES_HOME"):
        candidates.append(Path(os.environ["HERMES_HOME"]) / ".env")
    home = Path.home()
    candidates += [home / "AppData" / "Local" / "hermes" / ".env", home / ".hermes" / ".env"]
    for p in candidates:
        try:
            for line in p.read_text(encoding="utf-8", errors="ignore").splitlines():
                line = line.strip()
                if line.startswith("AI_DAILY_TOKEN="):
                    return line.split("=", 1)[1].strip().strip('"').strip("'")
        except OSError:
            continue
    return ""


def post(token, payload):
    req = urllib.request.Request(
        PUSH_URL,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode("utf-8"))
        except Exception:
            return e.code, {"ok": False, "error": f"HTTP {e.code}"}
    except Exception as e:  # 网络问题
        return 0, {"ok": False, "error": f"network: {e}"}


def main():
    ap = argparse.ArgumentParser(description="推送消息到 AI 每日看板")
    ap.add_argument("--title")
    ap.add_argument("--body")
    ap.add_argument("--priority", choices=["urgent", "high", "normal", "low"])
    ap.add_argument("--category")
    ap.add_argument("--url")
    ap.add_argument("--tags", help="逗号分隔")
    ap.add_argument("--due", help="截止时间 ISO 格式，例如 2027-01-05T17:00:00-04:00")
    ap.add_argument("--dedupe-key", help="同一件事用同一个 key，重复推送只更新那一条")
    ap.add_argument("--json", help="从文件（或 - 表示标准输入）读整段 JSON")
    ap.add_argument("--check", action="store_true", help="只检查钥匙和网络")
    a = ap.parse_args()

    token = load_token()
    if not token.startswith("adk_"):
        print("没找到推送钥匙：在看板「Agent 钥匙」里生成一把，把 AI_DAILY_TOKEN=... 加进 Hermes 的 .env", file=sys.stderr)
        return 1

    if a.check:
        status, res = post(token, {"title": "", "_check": True})
        # 钥匙对：会返回 title_required；钥匙错：bad_token
        if status == 401:
            print("钥匙无效或已作废：", res, file=sys.stderr)
            return 1
        if status == 0:
            print("连不上看板：", res, file=sys.stderr)
            return 1
        print("钥匙有效，网络正常。")
        return 0

    if a.json:
        raw = sys.stdin.read() if a.json == "-" else Path(a.json).read_text(encoding="utf-8")
        payload = json.loads(raw)
    else:
        if not a.title:
            ap.error("需要 --title 或 --json")
        payload = {"title": a.title}
        if a.body:
            payload["body"] = a.body
        if a.priority:
            payload["priority"] = a.priority
        if a.category:
            payload["category"] = a.category
        if a.url:
            payload["url"] = a.url
        if a.tags:
            payload["tags"] = [t.strip() for t in a.tags.split(",") if t.strip()]
        if a.due:
            payload["due_at"] = a.due
        if a.dedupe_key:
            payload["dedupe_key"] = a.dedupe_key

    status, res = post(token, payload)
    print(json.dumps(res, ensure_ascii=False))
    return 0 if status == 200 and res.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
