# AI 每日看板 · AI Daily Board

一个只有主人能登录的看板网页。各种 AI agent（Hermes、Claude、Muse……）用各自的推送钥匙把「需要注意的事」推进来，看板按时间 / 来源 / 优先级汇总显示，可以标已读、处理完、删除。

- 网页：`index.html`（GitHub Pages 静态页）
- 数据：Supabase（表 `ad_*`，全部开行级安全，网页和 agent 只能调用固定的函数）
- 推送口：Supabase Edge Function `ai-push`

## 推送接口

```
POST https://yfiglrmgxttthuaslqeq.supabase.co/functions/v1/ai-push
Authorization: Bearer <agent 推送钥匙>
Content-Type: application/json
```

```json
{
  "title": "必填，一句话",
  "body": "详细内容，可多行",
  "priority": "urgent | high | normal | low",
  "category": "邮件 / 工作 / 出行 ...",
  "url": "https://原文链接",
  "tags": ["人名", "项目"],
  "due_at": "2027-01-05T17:00:00-04:00",
  "dedupe_key": "同一件事用同一个 key，再推只更新那一条"
}
```

一次多条：`{"items": [ {...}, {...} ]}`，最多 20 条。每个 agent 每 24 小时最多 500 条。

返回：`{"ok": true, "id": 12, "updated": false, "agent": "Hermes"}`；钥匙不对返回 401 `bad_token`。

### curl

```bash
curl -X POST 'https://yfiglrmgxttthuaslqeq.supabase.co/functions/v1/ai-push' \
  -H "Authorization: Bearer $AI_DAILY_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"title":"测试：看板通了","priority":"normal","category":"测试"}'
```

### Python（标准库）

见 `hermes/ai_daily_push.py`，也能给任何 agent 用：

```bash
AI_DAILY_TOKEN=adk_... python ai_daily_push.py --title "..." --priority high --dedupe-key "..."
```

### Hermes

`hermes/SKILL.md` 放到 `~/AppData/Local/hermes/skills/productivity/ai-daily-push/SKILL.md`，
`hermes/ai_daily_push.py` 放到 `~/AppData/Local/hermes/scripts/ai_daily_push.py`，
`.env` 里加 `AI_DAILY_TOKEN=...`。

### Claude（Claude Code / 定时任务 / 其他会跑命令的 agent）

在它的说明里加：

> 发现需要 Tony 注意的事时，用 curl POST 到 AI 每日看板推送口（见上），钥匙在环境变量 `AI_DAILY_TOKEN`，
> 必填 title，按 urgent/high/normal/low 填 priority，同一件事用同一个 dedupe_key。

钥匙是密钥：只放在 agent 自己的环境变量 / 配置里，不要写进聊天、提示词或代码仓库。
