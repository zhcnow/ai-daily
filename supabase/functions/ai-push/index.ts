// AI 每日看板的推送口：任何 agent 用自己的推送钥匙 POST 一条（或一批）消息进来。
// POST https://<project>.supabase.co/functions/v1/ai-push
//   Authorization: Bearer adk_xxx   （看板「Agent 钥匙」页生成，每个 agent 一把）
//   Content-Type: application/json
//   {"title":"...","body":"...","priority":"urgent|high|normal|low","category":"...","url":"https://...",
//    "tags":["..."],"due_at":"2027-01-02T09:00:00-04:00","dedupe_key":"..."}
//   或者 {"items":[{...},{...}]}  一次最多 20 条
// 行程：{"type":"trip","kind":"flight|hotel|train|car|event|other","title":"...","start_at":"ISO","end_at":"ISO",
//        "start_place":"YVR","end_place":"HKG","start_tz":"America/Vancouver","end_tz":"Asia/Hong_Kong",
//        "trip":"桂林年会","note":"...","url":"https://...","status":"confirmed|tentative|cancelled","dedupe_key":"..."}
// 钥匙校验和写库都在数据库函数 ad_push / ad_push_trip 里做，这里只转发。
import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY")!;

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, x-agent-token",
  "Access-Control-Allow-Methods": "POST, GET, OPTIONS",
};

function json(status: number, data: unknown) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...cors, "Content-Type": "application/json; charset=utf-8" },
  });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  if (req.method === "GET") {
    return json(200, { ok: true, service: "ai-daily push", usage: "POST JSON with Authorization: Bearer <agent token>" });
  }
  if (req.method !== "POST") return json(405, { ok: false, error: "method_not_allowed" });

  const auth = req.headers.get("authorization") || "";
  const token = (auth.toLowerCase().startsWith("bearer ") ? auth.slice(7) : req.headers.get("x-agent-token") || "").trim();
  if (!token.startsWith("adk_")) return json(401, { ok: false, error: "missing_or_bad_token" });

  let payload: any;
  try {
    payload = await req.json();
  } catch {
    return json(400, { ok: false, error: "body_must_be_json" });
  }
  const items: any[] = Array.isArray(payload?.items) ? payload.items : Array.isArray(payload) ? payload : [payload];
  if (items.length === 0) return json(400, { ok: false, error: "no_items" });
  if (items.length > 20) return json(400, { ok: false, error: "max_20_items_per_call" });

  const results: unknown[] = [];
  for (const item of items) {
    if (!item || typeof item !== "object") {
      results.push({ ok: false, error: "item_must_be_object" });
      continue;
    }
    // "type":"trip" 的条目进「行程」（机票、酒店、活动），其余进普通消息
    const fn = String((item as any).type || "").toLowerCase() === "trip" ? "ad_push_trip" : "ad_push";
    const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
      method: "POST",
      headers: { apikey: ANON_KEY, Authorization: `Bearer ${ANON_KEY}`, "Content-Type": "application/json" },
      body: JSON.stringify({ p_token: token, p_item: item }),
    });
    const text = await r.text();
    if (r.ok) {
      results.push(JSON.parse(text));
    } else {
      let msg = "push_failed";
      try { msg = JSON.parse(text).message || msg; } catch { /* keep default */ }
      if (msg === "bad_token") return json(401, { ok: false, error: "bad_token" });
      results.push({ ok: false, error: msg });
    }
  }
  const allOk = results.every((x: any) => x && x.ok);
  return json(allOk ? 200 : 207, items.length === 1 ? results[0] : { ok: allOk, results });
});
