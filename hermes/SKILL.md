---
name: ai-daily-push
description: "把需要 Tony 注意的事推到他的「AI 每日看板」网页（各个 agent 的消息汇总在一处）。发现要他处理/知道的事（待回复邮件、截止日、审批、快递、账单、告警、日报要点）时使用；定时任务产出的要点也推一份到看板。"
version: 1.0.0
author: Claude (built for Tony Zhang)
platforms: [windows, macos, linux]
metadata:
  hermes:
    tags: [ai-daily, dashboard, 看板, push, 推送, notify]
    related_skills: [hermes-cron-jobs, hermes-messaging-channels, tony-context]
---

# AI 每日看板推送

Tony 有一个只有他能登录的看板网页，Hermes、Claude、Muse 等 agent 都往里推「他需要注意的事」，
他在一个地方看完、标已读、处理完。你的任务是把**值得他看的**条目推进去，别的不推。

## 准备（只做一次，Tony 自己做）

1. Tony 登录看板 → 「Agent 钥匙」→ 名字填 `Hermes` → 生成钥匙 → 点「复制 .env 一行」
2. 把那一行 `AI_DAILY_TOKEN=adk_...` 加进 `~/AppData/Local/hermes/.env`，重启网关
3. 脚本放在 `~/AppData/Local/hermes/scripts/ai_daily_push.py`
4. 自检：`python ~/AppData/Local/hermes/scripts/ai_daily_push.py --check` → 「钥匙有效，网络正常」

**钥匙是密钥**：只在 `.env` 里，不要打印、不要写进 prompt / 日志 / 聊天 / 记忆。

## 怎么推

```bash
python ~/AppData/Local/hermes/scripts/ai_daily_push.py \
  --title "客户等你确认合同的签字时间" \
  --body "邮件 12/30 来的，问 1 月 5 日前能否签。" \
  --priority high --category 工作 --tags 合同,签字 \
  --url "https://outlook.office.com/..." \
  --due 2027-01-05T17:00:00-04:00 \
  --dedupe-key "mail:<邮件 message-id>"
```

一次推多条（最多 20 条），用 JSON：

```bash
python ~/AppData/Local/hermes/scripts/ai_daily_push.py --json items.json
# items.json: {"items": [{"title": "...", "priority": "high", "dedupe_key": "..."}, ...]}
```

成功打印 `{"ok": true, "id": ..., "updated": false}`；`updated: true` 表示同一个 dedupe_key 已经有了、这次是更新。

## 字段规则

| 字段 | 规则 |
|---|---|
| `title` | **必填**。一句话说清「什么事 + 要他做什么」，像给老板发消息的第一行。不要写「通知」「提醒」这种空词 |
| `body` | 细节、原文要点、背景。可多行，最多 8000 字 |
| `priority` | `urgent` 今天必须处理/钱或安全有风险；`high` 这两天要处理、有人在等；`normal` 需要知道；`low` 参考信息。拿不准就 `normal`，**别滥用 urgent** |
| `category` | **只用这 7 个**：`工作`（公司、客户、项目、会议、招聘）、`财务`（付款、退款、账单、银行、报税）、`出行`（航班、酒店、行程）、`快递`（包裹、订单、退货）、`家里`（房子、家人、车、个人事务）、`系统`（告警、任务失败、网站和 bot 出问题）、`其他`。看板按这个分栏；填别的词看板会按标题内容自动归类 |
| `url` | 原文链接（邮件 / 工单 / Jira / 网页），只能 http/https |
| `tags` | 人名、项目名、客户名，最多 10 个 |
| `due_at` | 有截止时间就一定要填，ISO 带时区（Tony 在 America/Manaus，UTC-4）。有截止的、`urgent`、`high` 的未读条目会排在看板最上面「需要你处理」 |
| `dedupe_key` | **强烈建议填**。同一件事每次都用同一个 key（如 `mail:<message-id>`、`jira:FAE-123`、`dhl:9163276430`），状态变了就用同一个 key 再推一次 —— 看板只会更新那一条（整条替换，所以要把字段写全），不会刷屏 |

## 什么该推，什么别推

- 推：有人等他回复/批准/签字、截止日、付款与扣款异常、行程变化、快递异常、系统挂了、日报里他要拍板的事
- 别推：纯广告、已经处理完的事、和他无关的群聊、同一件事换个说法重复推
- 一次定时任务如果没有新东西 → **什么都不推**（不要推「今日无事」）

## 在定时任务里用

已有的定时任务（邮件监控、周报、工单跟进……）想让结果也上看板：在该 job 的 prompt 末尾加一段：

```
把本次结果里需要 Tony 注意的每一条，用 terminal 跑
python ~/AppData/Local/hermes/scripts/ai_daily_push.py --title ... --priority ... --category ... --dedupe-key ...
推到 AI 每日看板（dedupe_key 用邮件 message-id / 工单号，保证同一件事不重复）。
推送失败要在报告里写明失败原因，不要静默。没有新条目就不推。
```

新建一个「每天早上把要点推到看板」的 job（按 skill `hermes-cron-jobs` 的 terminal-first 规则）：

```python
cronjob(action='create',
        name='AI 每日看板 · 早间要点',
        schedule='0 7 * * *',
        skills=['ai-daily-push', 'tony-context'],
        enabled_toolsets=['terminal', 'file'],
        prompt='''检查过去 24 小时 Tony 的邮件 / 日历 / 工单里需要他注意的事（只读，不要回复、不要改任何东西），
每件事用 python ~/AppData/Local/hermes/scripts/ai_daily_push.py 推一条到 AI 每日看板，
按 skill ai-daily-push 的字段规则填 priority / category / dedupe_key。
没有新东西就只回复 [SILENT]。取数或推送失败必须报告原因，不要静默。''')
```

建完按 `hermes-cron-jobs` 的固定顺序：`create` → `run` → 看产物 → 打开看板确认真的出现了，才算配好。

## 排错

| 现象 | 原因 / 做法 |
|---|---|
| `没找到推送钥匙` | `.env` 里没有 `AI_DAILY_TOKEN=`，或网关没重启 |
| `bad_token`（401） | 钥匙被作废或抄错 → 让 Tony 在看板重新生成 |
| `daily_limit` | 这个 agent 24 小时内推了 500 条，肯定是循环推重复了，查 dedupe_key |
| `title_required` | 标题为空 |
| `network: ...` | 本机网络 / 代理问题，稍后重试一次 |
