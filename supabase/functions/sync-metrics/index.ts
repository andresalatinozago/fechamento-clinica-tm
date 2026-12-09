import { createClient } from "jsr:@supabase/supabase-js@2";
const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "content-type": "application/json" } });
async function admin() { const { data } = await sb.rpc("get_app_secret", { p_name: "ADMIN_KEY" }); return Deno.env.get("ADMIN_KEY") || data; }

let sessao: string | null = null; let id = 1;
async function mcp(t: string, method: string, params: unknown = {}, notif = false) {
  const h: Record<string, string> = { authorization: `Bearer ${t}`, "content-type": "application/json", accept: "application/json, text/event-stream" };
  if (sessao) h["mcp-session-id"] = sessao;
  const r = await fetch("https://metrics.app.br/api/mcp", { method: "POST", headers: h, body: JSON.stringify(notif ? { jsonrpc: "2.0", method, params } : { jsonrpc: "2.0", id: id++, method, params }) });
  const sid = r.headers.get("mcp-session-id"); if (sid) sessao = sid;
  const txt = await r.text();
  if (!r.ok) return { erro: r.status, corpo: txt.slice(0, 300) };
  if (notif || !txt) return null;
  if ((r.headers.get("content-type") ?? "").includes("event-stream")) { const l = txt.split("\n").filter((x) => x.startsWith("data:")); return JSON.parse(l[l.length - 1].slice(5)); }
  return JSON.parse(txt);
}

// Diagnóstico: lista as ferramentas que cada token do Metrics libera (não mostra o token)
Deno.serve(async (req) => {
  if ((req.headers.get("x-admin-key") ?? "") !== (await admin())) return json({ erro: "não autorizado" }, 401);
  const out: any = {};
  for (const nome of ["METRICS_TOKEN", "METRICS_CHAT_TOKEN"]) {
    const t = (Deno.env.get(nome) ?? "").trim();
    sessao = null;
    if (!t) { out[nome] = "não cadastrado"; continue; }
    const init = await mcp(t, "initialize", { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "supabase", version: "1" } });
    if (!init?.result) { out[nome] = { erro: init }; continue; }
    await mcp(t, "notifications/initialized", {}, true);
    const tl = await mcp(t, "tools/list");
    out[nome] = { tamanho: t.length, inicio: t.slice(0, 4), igual_ao_outro: nome === "METRICS_CHAT_TOKEN" && t === (Deno.env.get("METRICS_TOKEN") ?? "").trim(), ferramentas: (tl?.result?.tools ?? []).map((x: any) => x.name) };
  }
  return json(out);
});
