// Edge Function "estoque" · Clínica TM
// Rotas (todas com x-admin-key):
//   POST ?acao=resumo            monta o resumo semanal (comprar, vencendo, contar) e manda no WhatsApp da equipe pelo Metrics
//   POST ?acao=resumo&enviar=0   só devolve o texto, sem mandar
// Chamada toda segunda pelo pg_cron (estoque-resumo-semanal). A conversa é ops.config "estoque_chat_id"; se não houver, usa "alerta_chat_id".

import { createClient } from "jsr:@supabase/supabase-js@2";

const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "content-type": "application/json; charset=utf-8" } });

const cache: Record<string, string> = {};
async function segredo(nome: string): Promise<string> {
  if (cache[nome]) return cache[nome];
  const env = Deno.env.get(nome);
  if (env) return (cache[nome] = env.trim());
  const { data } = await sb.rpc("get_app_secret", { p_name: nome });
  if (!data) throw new Error(`Segredo ${nome} não configurado`);
  return (cache[nome] = String(data).trim());
}
async function config(chave: string): Promise<string> {
  const { data } = await sb.rpc("ops_config", { p_chave: chave });
  return String(data ?? "");
}

// ---------- Metrics (MCP), igual ao nf-entrega ----------
let sessao: string | null = null; let rid = 1; let iniciado = false;
async function mcp(method: string, params: unknown = {}, notif = false) {
  const h: Record<string, string> = { authorization: `Bearer ${await segredo("METRICS_CHAT_TOKEN")}`, "content-type": "application/json", accept: "application/json, text/event-stream" };
  if (sessao) h["mcp-session-id"] = sessao;
  const r = await fetch("https://metrics.app.br/api/mcp", { method: "POST", headers: h, body: JSON.stringify(notif ? { jsonrpc: "2.0", method, params } : { jsonrpc: "2.0", id: rid++, method, params }) });
  const sid = r.headers.get("mcp-session-id"); if (sid) sessao = sid;
  const txt = await r.text();
  if (!r.ok) throw new Error(`Metrics ${r.status}: ${txt.slice(0, 200)}`);
  if (notif || !txt) return null;
  if ((r.headers.get("content-type") ?? "").includes("event-stream")) { const l = txt.split("\n").filter((x) => x.startsWith("data:")); return JSON.parse(l[l.length - 1].slice(5)); }
  return JSON.parse(txt);
}
async function ferramenta(nome: string, args: Record<string, unknown>) {
  if (!iniciado) {
    const ini = await mcp("initialize", { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "estoque", version: "1" } });
    if (!ini?.result) throw new Error(`Metrics não conectou: ${JSON.stringify(ini).slice(0, 200)}`);
    await mcp("notifications/initialized", {}, true); iniciado = true;
  }
  const r = await mcp("tools/call", { name: nome, arguments: { company_id: await config("metrics_company_id"), ...args } });
  const txt = r?.result?.content?.map((c: any) => c.text ?? "").join("") ?? "";
  if (r?.error || r?.result?.isError) throw new Error(`${nome}: ${(r?.error?.message ?? txt).slice(0, 300)}`);
  try { return JSON.parse(txt); } catch { return txt; }
}
async function enviar(chatId: string, texto: string, chave: string) {
  const args = { chat_id: chatId, texto, pausar_ia: false, idempotency_key: chave };
  let r = await ferramenta("send_chat_message", args);
  const token = r?.confirmation_token ?? r?.previa?.confirmation_token;
  if (token && !r?.enviado && r?.aprovacao !== "automatica") r = await ferramenta("send_chat_message", { ...args, confirmation_token: token });
  return r;
}

// ---------- Texto ----------
const n2 = (v: number) => String(Math.round(Number(v) * 100) / 100).replace(".", ",");
const plural = (q: number, un: string) => `${n2(q)} ${Number(q) === 1 || !un || /s$/.test(un) ? un : un.endsWith("ão") ? un.slice(0, -2) + "ões" : un + "s"}`;
const ddmm = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}`;

export async function montarResumo(): Promise<{ texto: string; tem: boolean }> {
  const { data: compras } = await sb.from("v_estoque_compras").select("nome, unidade, unidade_compra, fator_compra, saldo, minimo, cobertura_dias, fornecedor, situacao, sugerido").order("fornecedor", { nullsFirst: false }).order("nome");
  const { data: lotes } = await sb.from("v_estoque_lotes").select("nome, lote, validade, saldo, dias_para_vencer").lte("dias_para_vencer", 60).order("validade");
  const { data: todos } = await sb.from("v_estoque_saldo").select("situacao, ultima_contagem");
  const contar = (todos ?? []).filter((x) => x.situacao === "contar").length;
  const semContar30 = (todos ?? []).filter((x) => x.situacao !== "contar" && (!x.ultima_contagem || (Date.now() - Date.parse(x.ultima_contagem)) / 864e5 > 30)).length;

  const partes: string[] = ["📦 Estoque · resumo da semana"];
  if (compras?.length) {
    const porForn = new Map<string, string[]>();
    for (const c of compras) {
      const sug = Number(c.sugerido);
      const fat = Number(c.fator_compra) || 1;
      const txtSug = c.unidade_compra && fat > 1 ? `${Math.ceil(sug / fat)} ${c.unidade_compra}${Math.ceil(sug / fat) > 1 ? "s" : ""}` : plural(sug, c.unidade);
      const motivo = c.situacao === "acabou" ? "acabou" : `tem ${plural(Number(c.saldo), c.unidade)}${c.cobertura_dias != null ? `, dura ${c.cobertura_dias} dias` : ""}`;
      const k = c.fornecedor || "Sem fornecedor";
      porForn.set(k, [...(porForn.get(k) ?? []), `- ${c.nome}: comprar ${txtSug} (${motivo})`]);
    }
    partes.push(`\nComprar:\n${[...porForn].map(([f, l]) => `${f}\n${l.join("\n")}`).join("\n\n")}`);
  }
  if (lotes?.length) {
    partes.push(`\nVence em até 60 dias (usar primeiro):\n${lotes.map((l) => `- ${l.nome}, lote ${l.lote}: ${n2(Number(l.saldo))} até ${ddmm(l.validade)} (${l.dias_para_vencer} dias)`).join("\n")}`);
  }
  if (contar || semContar30) {
    const t: string[] = [];
    if (contar) t.push(`${contar} ${contar === 1 ? "item nunca foi contado" : "itens nunca foram contados"}`);
    if (semContar30) t.push(`${semContar30} sem contagem há mais de 30 dias`);
    partes.push(`\nContagem: ${t.join(" e ")}. Dá para fazer pela aba Contagem.`);
  }
  const tem = partes.length > 1;
  if (!tem) partes.push("\nTudo em dia: nada para comprar nem vencendo.");
  return { texto: partes.join("\n"), tem };
}

Deno.serve(async (req) => {
  if ((req.headers.get("x-admin-key") ?? "") !== (await segredo("ADMIN_KEY"))) return json({ erro: "não autorizado" }, 401);
  const url = new URL(req.url);
  try {
    if (url.searchParams.get("acao") === "resumo") {
      const { texto, tem } = await montarResumo();
      if (url.searchParams.get("enviar") === "0") return json({ ok: true, texto, tem });
      const chat = (await config("estoque_chat_id")) || (await config("alerta_chat_id"));
      if (!chat) return json({ ok: false, erro: "sem conversa configurada", texto }, 500);
      const semana = new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());
      await enviar(chat, texto, `estoque-resumo-${semana}`);
      return json({ ok: true, enviado: true, texto });
    }
    return json({ erro: "Rota desconhecida" }, 404);
  } catch (e) {
    return json({ ok: false, erro: (e as Error).message }, 500);
  }
});
