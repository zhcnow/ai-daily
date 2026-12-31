// AI 每日看板：Face ID / 通行密钥（WebAuthn）登录
// POST https://<project>.supabase.co/functions/v1/ad-passkey
//   {"action":"reg-options","session":"ads_..."}            已登录时：生成注册 Face ID 的参数
//   {"action":"reg-verify","session":"ads_...","response":{...},"label":"iPhone"}   保存这把通行密钥
//   {"action":"login-options"}                               登录页：生成登录参数
//   {"action":"login-verify","response":{...},"label":"..."} 验证通过返回一个「记住这台设备」的登录
// 挑战码存数据库、5 分钟有效、只能用一次；签名、来源、域名、用户验证（Face ID）都在这里校验。
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import {
  generateAuthenticationOptions,
  generateRegistrationOptions,
  verifyAuthenticationResponse,
  verifyRegistrationResponse,
} from "npm:@simplewebauthn/server@13.1.1";
import { isoBase64URL } from "npm:@simplewebauthn/server@13.1.1/helpers";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const RP_ID = "zhcnow.github.io";
const ORIGIN = "https://zhcnow.github.io";

const cors = {
  "Access-Control-Allow-Origin": ORIGIN,
  "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Vary": "Origin",
};
const json = (status: number, data: unknown) =>
  new Response(JSON.stringify(data), { status, headers: { ...cors, "Content-Type": "application/json; charset=utf-8" } });

async function db(fn: string, args: Record<string, unknown> = {}) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  const t = await r.text();
  if (!r.ok) throw new Error(`db_${fn}_${r.status}`);
  return t ? JSON.parse(t) : null;
}

const takeChallenge = (kind: string) => async (c: string) => (await db("ad_wa_challenge_take", { p_challenge: c, p_kind: kind })) === true;
const label = (v: unknown) => String(v ?? "").slice(0, 80);

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  if (req.method !== "POST") return json(405, { error: "method_not_allowed" });
  let b: any;
  try { b = await req.json(); } catch { return json(400, { error: "bad_json" }); }

  try {
    switch (b?.action) {
      case "reg-options": {
        if (!(await db("ad_wa_session_ok", { p_session: String(b.session || "") }))) return json(401, { error: "not_signed_in" });
        const existing: { id: string; transports: string[] | null }[] = await db("ad_wa_creds");
        const opts = await generateRegistrationOptions({
          rpName: "Tony AI Daily",
          rpID: RP_ID,
          userName: "Tony",
          userDisplayName: "Tony · AI 每日看板",
          userID: new TextEncoder().encode("ai-daily-owner"),
          attestationType: "none",
          excludeCredentials: existing.map((c) => ({ id: c.id, transports: (c.transports ?? undefined) as any })),
          authenticatorSelection: { residentKey: "required", userVerification: "required" },
        });
        await db("ad_wa_challenge_put", { p_challenge: opts.challenge, p_kind: "reg" });
        return json(200, { options: opts });
      }
      case "reg-verify": {
        if (!(await db("ad_wa_session_ok", { p_session: String(b.session || "") }))) return json(401, { error: "not_signed_in" });
        const v = await verifyRegistrationResponse({
          response: b.response,
          expectedChallenge: takeChallenge("reg"),
          expectedOrigin: ORIGIN,
          expectedRPID: RP_ID,
          requireUserVerification: true,
        });
        if (!v.verified || !v.registrationInfo) return json(400, { error: "not_verified" });
        const c = v.registrationInfo.credential;
        await db("ad_wa_cred_add", {
          p_id: c.id,
          p_public_key: isoBase64URL.fromBuffer(c.publicKey),
          p_counter: c.counter,
          p_transports: c.transports ?? b.response?.response?.transports ?? null,
          p_label: label(b.label),
        });
        return json(200, { ok: true });
      }
      case "login-options": {
        if (!(await db("ad_wa_rate_ok"))) return json(429, { error: "too_many_tries" });
        const opts = await generateAuthenticationOptions({ rpID: RP_ID, userVerification: "required", allowCredentials: [] });
        await db("ad_wa_challenge_put", { p_challenge: opts.challenge, p_kind: "login" });
        return json(200, { options: opts });
      }
      case "login-verify": {
        if (!(await db("ad_wa_rate_ok"))) return json(429, { error: "too_many_tries" });
        const id = String(b.response?.id || "");
        const cred = id ? await db("ad_wa_cred_get", { p_id: id }) : null;
        if (!cred) { await db("ad_wa_fail"); return json(400, { error: "unknown_passkey" }); }
        let v;
        try {
          v = await verifyAuthenticationResponse({
            response: b.response,
            expectedChallenge: takeChallenge("login"),
            expectedOrigin: ORIGIN,
            expectedRPID: RP_ID,
            requireUserVerification: true,
            credential: {
              id: cred.id,
              publicKey: isoBase64URL.toBuffer(cred.public_key),
              counter: Number(cred.counter || 0),
              transports: cred.transports ?? undefined,
            },
          });
        } catch (_e) { await db("ad_wa_fail"); return json(400, { error: "not_verified" }); }
        if (!v.verified) { await db("ad_wa_fail"); return json(400, { error: "not_verified" }); }
        const r = await db("ad_wa_login", { p_id: cred.id, p_counter: v.authenticationInfo.newCounter, p_label: label(b.label) });
        return json(r?.session ? 200 : 400, r);
      }
      default:
        return json(400, { error: "unknown_action" });
    }
  } catch (e) {
    console.error(e);
    return json(500, { error: "server_error" });
  }
});
