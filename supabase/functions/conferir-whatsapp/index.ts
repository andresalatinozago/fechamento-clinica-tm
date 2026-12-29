// Edge Function "conferir-whatsapp" · Clínica TM
// SOMENTE LEITURA no Metrics: usa apenas list_chats e get_chat_messages (token METRICS_CHAT_TOKEN).
// Não envia mensagem e não mexe no CRM, mesmo o token permitindo.
// Lê as conversas com atividade desde o dia da última varredura completa (no máximo 7 dias), acha
//   - equipe: "agendada/agendado/reagendada para ..." (sem pergunta)
//   - paciente: desmarcar, cancelar, remarcar, reagendar, "não vou conseguir/poder"
// e grava em public.conferencia_whatsapp. A comparação com o Amigo é a função sistema_conferencia.
// Chamada só pelo servidor do site (Edge Function sistema) com x-admin-key.
// O Metrics limita pedidos por minuto: ritmo de 2 conversas por vez e teto de 110 s por clique.
// Se o tempo acabar, a leitura fica parcial e o próximo clique continua: conversa já lida e sem mensagem nova é pulada (conferencia_lidas).

import { createClient } from "jsr:@supabase/supabase-js@2";

const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const EMPRESA = "87536663-6aac-44e9-907e-e995befd8fc7"; // Dra Thaissa Montenegro
const LEITURA = new Set(["list_chats", "get_chat_messages"]);
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "content-type": "application/json; charset=utf-8" } });

async function admin() {
  const env = Deno.env.get("ADMIN_KEY");
  if (env) return env.trim();
  const { data } = await sb.rpc("get_app_secret", { p_name: "ADMIN_KEY" });
  return String(data ?? "").trim();
}

// ---------- cliente MCP do Metrics (só as duas ferramentas de leitura) ----------
const TOKEN = (Deno.env.get("METRICS_CHAT_TOKEN") ?? "").trim();
let sessao: string | null = null;
let seq = 1;
async function rpc(method: string, params: unknown, notif = false): Promise<any> {
  const h: Record<string, string> = { authorization: `Bearer ${TOKEN}`, "content-type": "application/json", accept: "application/json, text/event-stream" };
  if (sessao) h["mcp-session-id"] = sessao;
  const r = await fetch("https://metrics.app.br/api/mcp", {
    method: "POST", headers: h,
    body: JSON.stringify(notif ? { jsonrpc: "2.0", method, params } : { jsonrpc: "2.0", id: seq++, method, params }),
  });
  const sid = r.headers.get("mcp-session-id");
  if (sid) sessao = sid;
  const txt = await r.text();
  if (!r.ok) throw new Error(`Metrics ${r.status}: ${txt.slice(0, 200)}`);
  if (notif || !txt) return null;
  if ((r.headers.get("content-type") ?? "").includes("event-stream")) {
    const l = txt.split("\n").filter((x) => x.startsWith("data:"));
    return JSON.parse(l[l.length - 1].slice(5));
  }
  return JSON.parse(txt);
}
async function iniciar() {
  const i = await rpc("initialize", { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "clinica-tm-conferencia", version: "1" } });
  if (!i?.result) throw new Error("Metrics não iniciou a sessão");
  await rpc("notifications/initialized", {}, true);
}
const espera = (ms: number) => new Promise((r) => setTimeout(r, ms));
async function ferramenta(nome: string, args: Record<string, unknown>) {
  if (!LEITURA.has(nome)) throw new Error("ferramenta não permitida");
  let ultimo = "";
  for (let tent = 0; tent < 4; tent++) {
    if (tent) await espera(2000 * tent); // 2 s, 4 s, 6 s
    try {
      const r = await rpc("tools/call", { name: nome, arguments: { company_id: EMPRESA, ...args } });
      if (r?.error) { ultimo = r.error.message ?? "erro no Metrics"; continue; }
      const t = r?.result?.content?.[0]?.text ?? "{}";
      if (r?.result?.isError) { ultimo = String(t).slice(0, 200); continue; }
      return JSON.parse(t);
    } catch (e) { ultimo = (e as Error).message; }
  }
  throw new Error(ultimo || "erro no Metrics");
}

// ---------- leitura das mensagens ----------
const AGENDOU = /\b(re)?agendad[oa]s?\s+para\b/i;
const DESMARCOU = /\b(desmarcar|cancelar|remarcar|reagendar)\b|n[ãa]o\s+vou\s+(conseguir|poder)/i;
const SPAM = /envie\s+"?cancelar"?|para n[ãa]o receber mais/i;
const local = (iso: string) => new Date(new Date(iso).getTime() - 3 * 3600e3); // horário de Brasília
const ymd = (d: Date) => d.toISOString().slice(0, 10);

function dataHora(txt: string, iso: string) {
  const base = local(iso);
  let dia: string | null = null;
  const m = txt.match(/\b(\d{1,2})\/(\d{1,2})(?:\/(\d{2,4}))?\b/);
  if (m) {
    const d = +m[1], mes = +m[2];
    let ano = m[3] ? (+m[3] < 100 ? 2000 + +m[3] : +m[3]) : base.getUTCFullYear();
    if (!m[3] && mes < base.getUTCMonth() + 1 - 1) ano++; // dezembro falando de janeiro
    if (d >= 1 && d <= 31 && mes >= 1 && mes <= 12) dia = `${ano}-${String(mes).padStart(2, "0")}-${String(d).padStart(2, "0")}`;
  } else if (/amanh[ãa]/i.test(txt)) dia = ymd(new Date(base.getTime() + 864e5));
  else if (/\bhoje\b/i.test(txt) || /para\s+[àa]s?\s+\d/i.test(txt)) dia = ymd(base);
  let hora: string | null = null;
  const h = txt.match(/(?:^|[\s,])[àa]s?\s*(\d{1,2})(?:\s*[:h;.]\s*(\d{2})|\s*h)/i) ?? txt.match(/\b(\d{1,2})[:h](\d{2})\b/);
  if (h) {
    const hh = +h[1], mm = h[2] ? +h[2] : 0;
    if (hh <= 23 && mm <= 59) hora = `${String(hh).padStart(2, "0")}:${String(mm).padStart(2, "0")}`;
  }
  return { dia, hora };
}

async function emLotes<T, R>(itens: T[], n: number, fn: (x: T) => Promise<R>): Promise<R[]> {
  const out: R[] = [];
  for (let i = 0; i < itens.length; i += n) out.push(...(await Promise.all(itens.slice(i, i + n).map(fn))));
  return out;
}

Deno.serve(async (req) => {
  if ((req.headers.get("x-admin-key") ?? "") !== (await admin())) return json({ erro: "não autorizado" }, 401);
  if (!TOKEN) return json({ erro: "METRICS_CHAT_TOKEN não cadastrado" }, 500);
  const { data: ini, error: e0 } = await sb.rpc("conferencia_varredura_inicio");
  if (e0) return json({ erro: e0.message }, 500);
  const run = ini.run_id as number, desde = ini.desde as string;
  const t0 = Date.now();
  try {
    await iniciar();
    // 1. conversas com atividade no período (os 3 canais)
    const chats: any[] = [];
    for (let p = 1; p <= 10; p++) {
      const r = await ferramenta("list_chats", { active_from: desde, limit: 100, page: p, status: "all" });
      chats.push(...(r.chats ?? []));
      if (p >= (r.total_pages ?? 1)) break;
    }
    // 2. mensagens de cada uma
    const { data: jl, error: ej } = await sb.from("conferencia_lidas").select("chat_id, lida_em").gte("lida_em", `${desde}T00:00:00-03:00`).limit(5000);
    if (ej) throw new Error(ej.message);
    const ja = new Map((jl ?? []).map((x: any) => [String(x.chat_id), Date.parse(x.lida_em)]));
    const falta = chats.filter((c) => !((ja.get(String(c.id)) ?? 0) > Date.parse(c.last_active_at)));
    const prontas: { chat_id: string; lida_em: string }[] = [];
    const achados: any[] = [];
    let erros = 0, lidas = 0; const motivos: string[] = [];
    const LIMITE = t0 + 110_000;
    falta.sort((a, b) => String(b.last_active_at).localeCompare(String(a.last_active_at))); // mais recentes primeiro
    await emLotes(falta, 2, async (c) => {
      if (Date.now() > LIMITE) return;
      const lida_em = new Date().toISOString();
      try {
        const r = await ferramenta("get_chat_messages", { chat_id: c.id, date_from: desde, limit: 200 });
        const tel = String(r.conversa?.contact_phone ?? c.contact_phone ?? "").replace(/\D/g, "");
        const nome = c.lead?.nome || r.conversa?.contact_name || c.contact_name || tel;
        for (const m of r.mensagens ?? []) {
          const txt = String(m.content ?? m.caption ?? "");
          if (!txt || !tel) continue;
          if ((m.quem === "equipe" || m.quem === "ia") && AGENDOU.test(txt) && !txt.includes("?")) {
            const { dia, hora } = dataHora(txt.slice(txt.search(AGENDOU)), m.created_at);
            achados.push({ tipo: "agendou", nome, telefone: tel, dia, hora, mensagem_em: m.created_at, trecho: txt.split("\n")[0].slice(0, 200), chat_id: c.id });
          } else if (m.quem === "cliente" && DESMARCOU.test(txt) && !SPAM.test(txt)) {
            achados.push({ tipo: "desmarcou", nome, telefone: tel, dia: null, hora: null, mensagem_em: m.created_at, trecho: txt.slice(0, 200), chat_id: c.id });
          }
        }
        lidas++; prontas.push({ chat_id: String(c.id), lida_em });
      } catch (e) { erros++; if (motivos.length < 3) motivos.push((e as Error).message.slice(0, 160)); }
    });
    const { data: gravados, error: e1 } = await sb.rpc("conferencia_gravar", { p_itens: achados });
    if (e1) throw new Error(e1.message);
    if (prontas.length) { const { error } = await sb.from("conferencia_lidas").upsert(prontas); if (error) throw new Error(error.message); }
    const completa = erros === 0 && lidas === falta.length;
    const det = { desde, conversas: chats.length, lidas, faltam: falta.length - lidas, completa, achados: achados.length, gravados, conversas_com_erro: erros, motivos, segundos: Math.round((Date.now() - t0) / 1000) };
    await sb.rpc("conferencia_varredura_fim", { p_run: run, p_ok: completa, p_detalhes: det, p_erro: null });
    return json({ ok: true, ...det });
  } catch (e) {
    await sb.rpc("conferencia_varredura_fim", { p_run: run, p_ok: false, p_detalhes: { desde }, p_erro: (e as Error).message });
    return json({ ok: false, erro: (e as Error).message }, 500);
  }
});
