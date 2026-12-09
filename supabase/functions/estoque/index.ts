// Edge Function "estoque" · Clínica TM
// App da recepção (header x-app-pin, o mesmo PIN do fechamento):
//   GET  ?acao=ping | listas         produtos com saldo e lotes, fornecedores, últimas entradas
//   POST ?acao=entrada (multipart)   campo "dados" (JSON) + arquivo "foto" (NF)
//   POST ?acao=baixa  {produto_id, quantidade, tipo, lote, obs}
//   POST ?acao=contagem {itens:[{produto_id, contado}], obs}
//   GET  ?acao=foto&id=<entrada>     abre a foto da NF
// Rotina (header x-admin-key):
//   POST ?acao=resumo            monta o resumo semanal (comprar, vencendo, contar) e manda no WhatsApp da equipe pelo Metrics
//   POST ?acao=resumo&enviar=0   só devolve o texto, sem mandar
// Chamada toda segunda pelo pg_cron (estoque-resumo-semanal). A conversa é ops.config "estoque_chat_id"; se não houver, usa "alerta_chat_id".

import { createClient } from "jsr:@supabase/supabase-js@2";

const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const CORS = {
  "access-control-allow-origin": "*",
  "access-control-allow-headers": "content-type, x-app-pin, x-admin-key, authorization, apikey",
  "access-control-allow-methods": "GET, POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "content-type": "application/json; charset=utf-8" } });
const hojeSP = () => new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());

const cache: Record<string, string> = {};
async function segredo(nome: string): Promise<string> {
  if (cache[nome]) return cache[nome];
  const env = Deno.env.get(nome);
  if (env) return (cache[nome] = env.trim());
  const { data } = await sb.rpc("get_app_secret", { p_name: nome });
  if (!data) throw new Error(`Segredo ${nome} não configurado`);
  return (cache[nome] = String(data).trim());
}

// ---------- Trava de tentativas do PIN (ops.pin_tentativas) ----------
// Bloqueia o IP depois de 10 erros em 15 min. Devolve um Response 429 se bloqueado, senão null.
function ipDe(req: Request) {
  return (req.headers.get("cf-connecting-ip") ?? req.headers.get("x-forwarded-for")?.split(",")[0] ?? "").trim();
}
async function trava(req: Request, ok: boolean): Promise<Response | null> {
  const { data, error } = await sb.rpc("pin_tentativa", { p_ip: ipDe(req), p_ok: ok });
  if (error) { console.error("pin_tentativa", error.message); return null; } // falha da trava não derruba o app
  const s = Number(data) || 0;
  if (s > 0) return json({ erro: `Muitas tentativas erradas. Tente de novo em ${Math.ceil(s / 60)} min.`, bloqueado_seg: s }, 429);
  if (!ok) await new Promise((r) => setTimeout(r, 1000));
  return null;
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
    partes.push(`\nContagem: ${t.join(" e ")}. Dá para fazer no app de estoque, botão Contagem.`);
  }
  const tem = partes.length > 1;
  if (!tem) partes.push("\nTudo em dia: nada para comprar nem vencendo.");
  return { texto: partes.join("\n"), tem };
}

// ---------- App ----------
async function rotaListas() {
  const { data: produtos, error } = await sb.from("v_estoque_saldo")
    .select("produto_id, nome, categoria, unidade, unidade_compra, fator_compra, minimo, controla_lote, saldo, tem_registro, ultimo_custo, fornecedor, situacao, ultima_contagem")
    .order("nome");
  if (error) throw new Error(error.message);
  const { data: lotes } = await sb.from("v_estoque_lotes").select("produto_id, lote, validade, saldo").order("validade", { nullsFirst: false });
  const { data: forn } = await sb.from("estoque_fornecedores").select("nome").order("nome");
  const { data: ent } = await sb.from("estoque_entradas").select("id, data_chegada, nf_numero, nf_foto_path, bonificacao, estoque_fornecedores(nome), estoque_movimentos(quantidade, estoque_produtos(nome, unidade))")
    .order("criado_em", { ascending: false }).limit(8);
  return json({
    produtos: (produtos ?? []).map((p) => ({ ...p, lotes: (lotes ?? []).filter((l) => l.produto_id === p.produto_id) })),
    fornecedores: (forn ?? []).map((f) => f.nome),
    entradas: (ent ?? []).map((e: any) => ({
      id: e.id, data: e.data_chegada, nf: e.nf_numero, foto: !!e.nf_foto_path, bonificacao: e.bonificacao, fornecedor: e.estoque_fornecedores?.nome ?? null,
      itens: (e.estoque_movimentos ?? []).map((m: any) => ({ nome: m.estoque_produtos?.nome, quantidade: m.quantidade, unidade: m.estoque_produtos?.unidade })),
    })),
  });
}

async function rotaEntrada(req: Request) {
  const form = await req.formData();
  const d = JSON.parse(String(form.get("dados") ?? "{}"));
  if (!d.id || !/^[0-9a-f-]{36}$/i.test(d.id)) return json({ erro: "id ausente" }, 400);
  if (!Array.isArray(d.itens) || !d.itens.length) return json({ erro: "Adicione pelo menos um produto" }, 400);
  const { data: ja } = await sb.from("estoque_entradas").select("id").eq("id", d.id).maybeSingle();
  if (ja) return json({ ok: true, repetido: true });
  const foto = form.get("foto");
  let caminho: string | null = null;
  if (foto instanceof File && foto.size > 0) {
    const ext = (foto.name.split(".").pop() || (foto.type.includes("pdf") ? "pdf" : "jpg")).toLowerCase();
    const dia = String(d.data_chegada || hojeSP()).slice(0, 10);
    const forn = String(d.fornecedor ?? "").normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "") || "sem-fornecedor";
    caminho = `${dia.slice(0, 4)}/${dia.slice(5, 7)}/${dia}_${forn}_${String(d.id).slice(0, 8)}.${ext}`;
    const up = await sb.storage.from("estoque-nf").upload(caminho, foto, { contentType: foto.type || "image/jpeg", upsert: true });
    if (up.error) return json({ erro: `Foto não subiu: ${up.error.message}` }, 500);
  } else if (!d.bonificacao && !d.sem_nf) {
    return json({ erro: "Falta a foto da NF" }, 400);
  }
  const { data, error } = await sb.rpc("estoque_registrar_entrada", { p: { ...d, nf_foto_path: caminho } });
  if (error) return json({ erro: error.message }, 400);
  return json(data);
}

async function rotaFoto(url: URL) {
  const id = url.searchParams.get("id") ?? "";
  const { data } = await sb.from("estoque_entradas").select("nf_foto_path").eq("id", id).maybeSingle();
  if (!data?.nf_foto_path) return json({ erro: "Sem foto" }, 404);
  const s = await sb.storage.from("estoque-nf").createSignedUrl(data.nf_foto_path, 300);
  if (s.error) return json({ erro: s.error.message }, 500);
  return json({ url: s.data.signedUrl });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  const url = new URL(req.url);
  const acao = url.searchParams.get("acao");
  try {
    if (acao !== "resumo") {
      const pin = req.headers.get("x-app-pin") ?? "";
      const ok = !!pin && pin === (await segredo("APP_PIN"));
      const bloq = await trava(req, ok);
      if (bloq) return bloq;
      if (!ok) return json({ erro: "PIN inválido" }, 401);
      if (acao === "ping") return json({ ok: true });
      if (acao === "listas") return await rotaListas();
      if (acao === "foto") return await rotaFoto(url);
      if (acao === "entrada" && req.method === "POST") return await rotaEntrada(req);
      if (acao === "baixa" && req.method === "POST") {
        const { data, error } = await sb.rpc("estoque_registrar_baixa", { p: await req.json() });
        return error ? json({ erro: error.message }, 400) : json(data);
      }
      if (acao === "contagem" && req.method === "POST") {
        const b = await req.json();
        const itens = (b.itens ?? []).filter((x: any) => x && x.produto_id && x.contado !== "" && x.contado != null && Number(x.contado) >= 0);
        if (!itens.length) return json({ erro: "Nada contado" }, 400);
        const { data, error } = await sb.rpc("estoque_registrar_contagem", { p_itens: itens, p_obs: b.obs ?? null, p_data: null });
        return error ? json({ erro: error.message }, 400) : json({ ok: true, id: data, itens: itens.length });
      }
      return json({ erro: "Rota desconhecida" }, 404);
    }
    {
      const adm = req.headers.get("x-admin-key") ?? "";
      const ok = !!adm && adm === (await segredo("ADMIN_KEY"));
      const bloq = await trava(req, ok);
      if (bloq) return bloq;
      if (!ok) return json({ erro: "não autorizado" }, 401);
    }
    {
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
