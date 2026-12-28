// Edge Function "nf-entrega" · Clínica TM
// Último passo da rotina automática de NF ("Emitir agora" no app de fechamento):
//   1. manda NF e recibo no WhatsApp de Pacientes, pela API REST do Metrics, no horário comercial: texto + PDFs
//      (ops.config entrega_formato = 'pdf') ou texto com os links amgo.app (entrega_formato = 'link');
//   2. atualiza a planilha: coluna "notas fiscais" e "Última NF emitida" do Controle e a linha da nota na aba "Notas fiscais AAAA";
//   3. avisa a equipe quando alguma etapa falhou.
// Chamada pelo banco (nf_entregar, com x-admin-key) no fim do workflow nf-auto e pela rotina horária nf-entrega-pendentes.
// WhatsApp só para notas com entrega_auto = true (escolha obrigatória na aprovação). A planilha é marcada para toda nota emitida,
// com ou sem WhatsApp. Parcelas futuras não passam por aqui.

import { createClient } from "jsr:@supabase/supabase-js@2";

const PLANILHA_ID = "18ivp69UGYTkfjNyIyj-TSve2z7_huZavLmm73qQyxfo";
const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "content-type": "application/json; charset=utf-8" } });

// ---------- Segredos e config ----------
const cache: Record<string, string> = {};
async function segredo(nome: string, obrigatorio = true): Promise<string> {
  if (cache[nome]) return cache[nome];
  const env = Deno.env.get(nome);
  if (env) return (cache[nome] = env.trim());
  const { data } = await sb.rpc("get_app_secret", { p_name: nome });
  if (!data && obrigatorio) throw new Error(`Segredo ${nome} não configurado`);
  return (cache[nome] = String(data ?? "").trim());
}
async function config(chave: string): Promise<string> {
  const { data } = await sb.rpc("ops_config", { p_chave: chave });
  return String(data ?? "");
}

// ---------- Utilidades ----------
const MESES = ["Janeiro", "Fevereiro", "Março", "Abril", "Maio", "Junho", "Julho", "Agosto", "Setembro", "Outubro", "Novembro", "Dezembro"];
const norm = (s: unknown) => String(s ?? "").normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/\s+/g, " ").trim();
const brl = (v: number) => "R$ " + Number(v).toFixed(2).replace(".", ",").replace(/\B(?=(\d{3})+(?!\d))/g, ".");
const ddmm = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}`;
const ddmmaaaa = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}/${iso.slice(0, 4)}`;
const ddmmaa = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}/${iso.slice(2, 4)}`;
const primeiroNome = (n: string) => { const p = String(n ?? "").trim().split(/\s+/)[0] ?? ""; return p.charAt(0).toUpperCase() + p.slice(1).toLowerCase(); };
function colLetra(i: number): string { let s = ""; i += 1; while (i > 0) { const r = (i - 1) % 26; s = String.fromCharCode(65 + r) + s; i = Math.floor((i - 1) / 26); } return s; }
const horaSP = () => Number(new Intl.DateTimeFormat("en-GB", { hour: "2-digit", hour12: false, timeZone: "America/Sao_Paulo" }).format(new Date()));
const hojeSP = () => new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());

interface Nota {
  id: number; numero: string | null; tipo: string; valor: number; parcela: string | null; prevista_para: string | null; emitida_em: string | null;
  emissao_status: string | null; emissao_erro: string | null; pos_erro: string | null; entrega_auto: boolean;
  pagador_nome: string | null; pagador_celular: string | null; tomador_nome: string | null; nota_em_outro_nome: boolean;
  amigo_nf_link: string | null; amigo_recibo_link: string | null; whatsapp_enviado_em: string | null; planilha_atualizada_em: string | null;
  fechamento_id: string | null; planilha_aba: string | null; planilha_linha: number | null; nome_fechamento: string | null; com_recibo: boolean; whatsapp_partes?: Record<string, string>;
}
const rotuloNF = (n: Nota) => `NF ${n.numero} (${n.tipo})`;
const pronta = (n: Nota) => n.emissao_status === "emitida" && !!n.amigo_nf_link && (!n.com_recibo || !!n.amigo_recibo_link);

// ---------- Metrics (API REST v1, token de integração da empresa) ----------
// Permissões do token: Ver conversas + Responder conversas, só a conta Dra Thaissa Montenegro.
async function api(path: string, init: RequestInit = {}) {
  const t = await segredo("METRICS_CHAT_TOKEN");
  const empresa = await config("metrics_company_id");
  const r = await fetch(`https://metrics.app.br/api/v1/companies/${empresa}${path}`, {
    ...init, headers: { authorization: `Bearer ${t}`, "content-type": "application/json", ...(init.headers ?? {}) },
  });
  const txt = await r.text();
  let j: any = null; try { j = txt ? JSON.parse(txt) : null; } catch { j = txt; }
  if (!r.ok) { const e = new Error(`Metrics ${r.status} ${path.split("?")[0]}: ${(typeof j === "string" ? j : JSON.stringify(j)).slice(0, 250)}`) as Error & { status?: number; codigo?: string }; e.status = r.status; e.codigo = j?.error?.code ?? j?.code ?? j?.erro; throw e; }
  return j;
}
async function acharConversa(celular: string): Promise<string | null> {
  const canal = await config("metrics_canal_pacientes");
  const fim = celular.replace(/\D/g, "").slice(-8);
  // Número de Israel cadastrado com o zero local (972 0 50...): no WhatsApp ele não existe
  const numeros = [...new Set([celular, celular.replace(/^\+?9720(?=\d{9}$)/, "972")])];
  for (const numero of numeros) for (const q of [`channel_id=${canal}&`, ""]) {
    const r = await api(`/conversations?${q}phone=${encodeURIComponent(numero)}&limit=10`);
    const lista: any[] = r?.conversas ?? [];
    const c = lista.find((x) => String(x?.contato?.telefone ?? "").replace(/\D/g, "").endsWith(fim) && (!q || x?.canal?.id === canal)) ?? (q ? lista[0] : null);
    if (c) return c.id;
  }
  return null;
}
async function enviar(chatId: string, conteudo: string | { midia_url: string; midia_tipo: string }, chave: string) {
  const corpo = typeof conteudo === "string" ? { texto: conteudo } : conteudo;
  const envia = () => api(`/conversations/${chatId}/messages`, { method: "POST", headers: { "Idempotency-Key": chave.slice(0, 100) }, body: JSON.stringify({ ...corpo, take_control: true }) });
  let r: any;
  try { r = await envia(); }
  catch (e) {
    // A equipe respondeu depois que o token tinha assumido: assume de novo e tenta uma vez
    if ((e as any).status === 409) { await api(`/conversations/${chatId}/control`, { method: "POST", body: JSON.stringify({ action: "take" }) }); r = await envia(); }
    else throw e;
  }
  // Devolve a conversa para a equipe/IA logo depois do envio
  try { await api(`/conversations/${chatId}/control`, { method: "POST", body: JSON.stringify({ action: "release" }) }); } catch { /* sem controle, nada a fazer */ }
  return r;
}

// ---------- PDFs (bucket privado nf-envio; o link assinado vale 1 hora, só para o WhatsApp baixar o arquivo) ----------
async function linkPdf(n: Nota, tipo: "nf" | "recibo"): Promise<string> {
  const { data: b64, error } = await sb.rpc("nf_arquivo_ler", { p_nota: n.id, p_tipo: tipo });
  if (error || !b64) throw new Error(`PDF ${tipo === "nf" ? "da NF" : "do recibo"} não encontrado (nota ${n.id})`);
  const { data: arq } = await sb.from("nf_arquivos").select("nome").eq("nota_id", n.id).eq("tipo", tipo).single();
  const nome = String(arq?.nome ?? `${tipo}.pdf`).normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^A-Za-z0-9 ._-]/g, "").replace(/\s+/g, " ").trim();
  const caminho = `${n.id}/${tipo}/${nome}`;
  const bin = Uint8Array.from(atob(String(b64).replace(/\s+/g, "")), (c) => c.charCodeAt(0));
  const up = await sb.storage.from("nf-envio").upload(caminho, bin, { contentType: "application/pdf", upsert: true });
  if (up.error) throw new Error(`PDF não subiu: ${up.error.message}`);
  const s = await sb.storage.from("nf-envio").createSignedUrl(caminho, 3600);
  if (s.error || !s.data?.signedUrl) throw new Error(`link do PDF: ${s.error?.message}`);
  return s.data.signedUrl;
}
/** Texto e depois cada PDF. Marca cada parte enviada, para uma nova tentativa não repetir o que já foi. */
async function enviarPdfs(chat: string, lista: Nota[], prefixo: string, gravar: boolean, textoProprio: string | null = null, marca = "") {
  const partes: { n: Nota; parte: string; conteudo: () => Promise<string | { midia_url: string; midia_tipo: string }> }[] = [
    { n: lista[0], parte: "texto", conteudo: () => Promise.resolve(textoProprio ?? mensagem(lista, true)) }];
  for (const n of lista) {
    partes.push({ n, parte: "nf", conteudo: async () => ({ midia_url: await linkPdf(n, "nf"), midia_tipo: "document" }) });
    if (n.com_recibo) partes.push({ n, parte: "recibo", conteudo: async () => ({ midia_url: await linkPdf(n, "recibo"), midia_tipo: "document" }) });
  }
  const feitas = new Map<number, Record<string, string>>();
  if (gravar) {
    const { data, error } = await sb.from("notas_fiscais").select("id, whatsapp_partes").in("id", lista.map((n) => n.id));
    if (error) throw new Error(error.message);
    for (const d of data ?? []) feitas.set(d.id, d.whatsapp_partes ?? {});
  }
  for (const p of partes) {
    const f = feitas.get(p.n.id) ?? {};
    if (f[marca + p.parte]) continue;
    await enviar(chat, await p.conteudo(), `${prefixo}-${p.n.id}-${p.parte}`);
    f[marca + p.parte] = new Date().toISOString(); feitas.set(p.n.id, f);
    if (gravar) await sb.from("notas_fiscais").update({ whatsapp_partes: f }).eq("id", p.n.id);
  }
}

// Mensagem no padrão que a recepção usa (comPdf: sem links, os arquivos vão logo abaixo)
function mensagem(lista: Nota[], comPdf = false): string {
  const n0 = lista[0];
  const nome = primeiroNome(n0.pagador_nome ?? n0.nome_fechamento ?? "");
  const outro = n0.nota_em_outro_nome && n0.tomador_nome ? primeiroNome(n0.tomador_nome) : null;
  const nfs = lista.filter((n) => n.amigo_nf_link);
  const recibos = lista.filter((n) => comPdf ? n.com_recibo : n.amigo_recibo_link);
  const fim = "\n\nQualquer dúvida, estamos à disposição 💗";
  if (!comPdf && nfs.length === 1 && !recibos.length) {
    return `${nome}, segue ${outro ? "a nota fiscal" : "a sua nota fiscal"}${outro ? `, no nome de ${outro}` : ""}: ${nfs[0].amigo_nf_link}${fim}`;
  }
  const varias = nfs.length > 1;
  const cab = `${nome}, ${varias ? "seguem" : "segue"} ${outro ? (varias ? "as notas fiscais" : "a nota fiscal") : (varias ? "as suas notas fiscais" : "a sua nota fiscal")}${recibos.length ? (recibos.length > 1 ? " e os recibos" : " e o recibo") : ""}${outro ? `, no nome de ${outro}` : ""}:`;
  if (comPdf) return `${cab.replace(/:$/, ".")}${fim}`;
  const linhas: string[] = [];
  for (const n of nfs) {
    linhas.push(`${varias && n.tipo === "consulta" ? "Nota fiscal da consulta" : "Nota fiscal"}: ${n.amigo_nf_link}`);
    if (n.amigo_recibo_link) linhas.push(`Recibo: ${n.amigo_recibo_link}`);
  }
  return `${cab}\n\n${linhas.join("\n")}${fim}`;
}

// ---------- Google Sheets ----------
let gToken: { token: string; exp: number } | null = null;
const b64url = (b: ArrayBuffer | string) => btoa(typeof b === "string" ? b : String.fromCharCode(...new Uint8Array(b))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
async function googleToken(): Promise<string> {
  if (gToken && gToken.exp > Date.now() + 60_000) return gToken.token;
  const sa = JSON.parse(await segredo("GOOGLE_SA_JSON"));
  const agora = Math.floor(Date.now() / 1000);
  const header = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claim = b64url(JSON.stringify({ iss: sa.client_email, scope: "https://www.googleapis.com/auth/spreadsheets", aud: "https://oauth2.googleapis.com/token", iat: agora, exp: agora + 3600 }));
  const der = Uint8Array.from(atob(sa.private_key.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "")), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(`${header}.${claim}`));
  const r = await fetch("https://oauth2.googleapis.com/token", { method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" }, body: `grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=${header}.${claim}.${b64url(sig)}` });
  const j = await r.json();
  if (!j.access_token) throw new Error(`Google auth: ${JSON.stringify(j)}`);
  gToken = { token: j.access_token, exp: Date.now() + j.expires_in * 1000 };
  return gToken.token;
}
async function sheets(path: string, init: RequestInit = {}) {
  const r = await fetch(`https://sheets.googleapis.com/v4/spreadsheets/${PLANILHA_ID}${path}`, { ...init, headers: { authorization: `Bearer ${await googleToken()}`, "content-type": "application/json", ...(init.headers ?? {}) } });
  const j = await r.json();
  if (!r.ok) throw new Error(`Sheets ${r.status}: ${j.error?.message ?? JSON.stringify(j)}`);
  return j;
}
const ler = async (range: string) => ((await sheets(`/values/${encodeURIComponent(range)}?valueRenderOption=FORMATTED_VALUE`)).values ?? []) as string[][];
const escrever = (data: { range: string; values: unknown[][] }[]) => data.length
  ? sheets(`/values:batchUpdate`, { method: "POST", body: JSON.stringify({ valueInputOption: "USER_ENTERED", data }) }) : Promise.resolve(null);

/** Atualiza a linha do Controle (aba do mês) e as linhas das notas nas abas "Notas fiscais AAAA". */
async function atualizarPlanilha(notas: Nota[], enviado: boolean) {
  const data: { range: string; values: unknown[][] }[] = [];
  const hoje = hojeSP();
  const emitidas = notas.filter((n) => n.emissao_status === "emitida" && n.numero);
  if (!emitidas.length) return;
  const n0 = emitidas[0];

  // Controle: "notas fiscais" e "Última NF emitida"
  if (n0.planilha_aba && n0.planilha_linha) {
    const cab = (await ler(`'${n0.planilha_aba}'!A2:Z2`))[0] ?? [];
    const h = cab.map(norm);
    const cNF = h.findIndex((s) => s.startsWith("notas fiscais") || s === "nota fiscal" || s === "nf");
    const cUlt = h.findIndex((s) => s.startsWith("ultima nf"));
    const { data: prog } = await sb.from("notas_fiscais").select("tipo, prevista_para").like("fonte_ref", `app:${n0.fechamento_id}%`).eq("status", "programada").order("prevista_para");
    let txt = emitidas.map((n) => `${rotuloNF(n)} emitida ${ddmmaa(n.emitida_em ?? hoje)}`).join(" + ");
    if (prog?.length) txt += ` · ${prog.length} programada${prog.length > 1 ? "s" : ""} (próxima ${ddmm(prog[0].prevista_para)})`;
    if (cNF >= 0) data.push({ range: `'${n0.planilha_aba}'!${colLetra(cNF)}${n0.planilha_linha}`, values: [[txt]] });
    const ult = emitidas[emitidas.length - 1];
    if (cUlt >= 0) data.push({ range: `'${n0.planilha_aba}'!${colLetra(cUlt)}${n0.planilha_linha}`, values: [[`${rotuloNF(ult)} · ${brl(ult.valor)} · ${ddmmaaaa(ult.emitida_em ?? hoje)}`]] });
  }

  // Abas de notas: a linha que o app criou no bloco do mês da nota
  const porAba = new Map<string, Nota[]>();
  for (const n of emitidas) { const iso = n.prevista_para ?? n.emitida_em ?? hoje; const aba = `Notas fiscais ${iso.slice(0, 4)}`; porAba.set(aba, [...(porAba.get(aba) ?? []), n]); }
  for (const [aba, lista] of porAba) {
    const vals = await ler(`'${aba}'!A1:DZ1000`);
    if (vals.length < 2) continue;
    const l1 = vals[0].map(norm), l2 = vals[1].map(norm);
    const inicios = l2.map((s, i) => (s === "nome" ? i : -1)).filter((i) => i >= 0);
    const usadas = new Set<string>();
    for (const n of lista) {
      const iso = n.prevista_para ?? n.emitida_em ?? hoje;
      const mes = norm(MESES[Number(iso.slice(5, 7)) - 1]);
      const bi = inicios.findIndex((ini, k) => { const fim = inicios[k + 1] ?? l2.length; for (let c = ini; c < fim; c++) if (l1[c] === mes) return true; return false; });
      if (bi < 0) continue;
      const ini = inicios[bi], fim = inicios[bi + 1] ?? l2.length;
      const achar = (p: (s: string) => boolean) => { for (let c = ini; c < fim; c++) if (p(l2[c])) return c; return -1; };
      const cEmit = achar((s) => s.startsWith("emitir")), cEm = achar((s) => s === "emitida em"), cUlt = achar((s) => s.startsWith("ultima nf"));
      const cEnv = achar((s) => s.startsWith("enviado")), cObs = achar((s) => s === "obs"), cVal = achar((s) => s.startsWith("valor da nota"));
      const nomeN = norm(n.nome_fechamento ?? n.tomador_nome);
      let linha = -1;
      for (let r = vals.length - 1; r >= 2; r--) {
        const row = vals[r] ?? [];
        if (norm(row[ini]) !== nomeN || usadas.has(`${aba}!${r}`)) continue;
        const jaEsta = cUlt >= 0 && String(row[cUlt] ?? "").includes(`NF ${n.numero} `);
        const livre = cEm < 0 || !String(row[cEm] ?? "").trim();
        const mesmaData = cEmit < 0 || String(row[cEmit] ?? "").startsWith(ddmm(iso));
        const mesmoValor = cVal < 0 || norm(row[cVal]).replace(/[^0-9,]/g, "") === brl(n.valor).replace(/[^0-9,]/g, "");
        if (jaEsta || (livre && mesmaData && mesmoValor)) { linha = r; break; }
      }
      if (linha < 0) continue;
      usadas.add(`${aba}!${linha}`);
      const L = linha + 1, row = vals[linha] ?? [];
      const em = n.emitida_em ?? hoje;
      if (cEm >= 0) data.push({ range: `'${aba}'!${colLetra(cEm)}${L}`, values: [[ddmm(em)]] });
      if (cUlt >= 0) data.push({ range: `'${aba}'!${colLetra(cUlt)}${L}`, values: [[`${rotuloNF(n)} · ${brl(n.valor)} · ${ddmmaaaa(em)}`]] });
      if (cEnv >= 0 && enviado) data.push({ range: `'${aba}'!${colLetra(cEnv)}${L}`, values: [["SIM"]] });
      if (cObs >= 0) {
        const antes = String(row[cObs] ?? "").trim();
        if (!antes.includes(`NF ${n.numero} `) || enviado) {
          const base = `${rotuloNF(n)} emitida em ${ddmm(em)} pela rotina automática${n.amigo_recibo_link ? ", com recibo no Amigo (Pix)" : ""}. ${n.amigo_recibo_link ? "NF e recibo anexados" : "NF anexada"} no prontuário.${enviado ? ` NF${n.amigo_recibo_link ? " e recibo" : ""} no WhatsApp em ${ddmm(hoje)}.` : ""}`;
          const resto = antes.replace(/^NF \d+ \([^)]*\) emitida em[^]*?(Antes: |$)/, "").trim();
          data.push({ range: `'${aba}'!${colLetra(cObs)}${L}`, values: [[resto ? `${base} Antes: ${resto}` : base]] });
        }
      }
    }
  }
  await escrever(data);
}

// ---------- Aviso de falha ----------
async function avisar(texto: string) {
  const chat = await config("alerta_chat_id");
  if (!chat) return "sem conversa de alerta configurada";
  try { await enviar(chat, texto, `alerta-${crypto.randomUUID()}`); return "avisado"; } catch (e) { return `aviso falhou: ${(e as Error).message}`; }
}

// ---------- Rota ----------
Deno.serve(async (req) => {
  if ((req.headers.get("x-admin-key") ?? "") !== (await segredo("ADMIN_KEY"))) return json({ erro: "não autorizado" }, 401);
  const { ids = [], falha = null, teste = false, alerta = null, teste_envio = false } = await req.json().catch(() => ({}));
  // Aviso avulso para a equipe (ex.: notas pendentes sem CPF, rotina nf-sem-cpf do banco)
  if (alerta) return json({ ok: true, aviso: await avisar(String(alerta)) });
  // teste = true: não envia nem escreve nada, só mostra a mensagem e o que seria feito (aceita notas fora da rotina automática)
  const { data: rows, error } = await sb.rpc("nf_para_entrega", { p_ids: ids });
  if (error) return json({ erro: error.message }, 500);
  const notas = (rows ?? []) as Nota[];
  // teste_envio: manda texto e PDFs só para a conversa de alerta (André). Não grava nada e não fala com paciente
  if (teste_envio) {
    try { await enviarPdfs(await config("alerta_chat_id"), notas.filter(pronta), `teste-${crypto.randomUUID().slice(0, 8)}`, false); return json({ ok: true, teste_envio: notas.length }); }
    catch (e) { return json({ ok: false, erro: (e as Error).message }, 500); }
  }
  const comPdf = (await config("entrega_formato")) === "pdf";
  const h = horaSP(), ini = Number(await config("entrega_hora_inicio") || 8), fimH = Number(await config("entrega_hora_fim") || 21);
  const noHorario = h >= ini && h < fimH;
  const out: any[] = [];
  const problemas: string[] = [];

  // Agrupa por pagador (uma mensagem por pessoa/fechamento)
  const grupos = new Map<string, Nota[]>();
  for (const n of notas) { const k = `${n.fechamento_id ?? n.id}|${n.pagador_celular ?? ""}|${n.entrega_auto ? "wa" : "sem-wa"}`; grupos.set(k, [...(grupos.get(k) ?? []), n]); }

  for (const [, lista] of grupos) {
    const nome = lista[0].nome_fechamento ?? lista[0].pagador_nome ?? "";
    const falhas = lista.filter((n) => n.emissao_status !== "emitida" || n.emissao_erro || n.pos_erro || !pronta(n));
    for (const n of falhas) problemas.push(`${nome}: nota ${n.tipo} ${brl(n.valor)}: ${n.emissao_erro ?? n.pos_erro ?? (n.emissao_status === "emitida" ? "links do Amigo não gerados" : `status ${n.emissao_status}`)}`);
    const prontas = lista.filter(pronta);
    let auto = lista.every((n) => n.entrega_auto);
    if (teste) {
      let conversa: string | null = null;
      try { conversa = (lista[0].pagador_celular ?? "").length >= 10 ? ((await acharConversa(lista[0].pagador_celular!)) ? "achada" : "não achada") : "sem celular"; }
      catch (e) { conversa = `erro: ${(e as Error).message}`; }
      out.push({ paciente: nome, whatsapp_auto: auto, celular_final: (lista[0].pagador_celular ?? "").slice(-4), conversa, prontas: prontas.length, total: lista.length, mensagem: prontas.length ? mensagem(prontas, comPdf) : null });
      continue;
    }
    let enviado = prontas.length > 0 && prontas.every((n) => n.whatsapp_enviado_em);
    let erroW: string | null = null;

    // WhatsApp: só quando todas as notas do dia desse paciente estão prontas
    if (auto && prontas.length && prontas.length === lista.length && !enviado) {
      if (!noHorario) erroW = `fora do horário (${ini}h às ${fimH}h): vai na próxima rodada`;
      else {
        try {
          const cel = lista[0].pagador_celular ?? "";
          const chat = cel.length < 10 ? null : await acharConversa(cel);
          if (!chat) {
            // Regra do André (28/12/2026): sem WhatsApp do paciente, os PDFs vão para o WhatsApp da própria clínica, para a equipe
            // encaminhar. A nota NÃO conta como enviada ao paciente e sai do envio automático (senão repetiria a cada hora).
            const motivo = cel.length < 10 ? "paciente sem celular no cadastro" : `conversa não achada no WhatsApp de Pacientes (${cel.slice(-4)})`;
            const clinica = await config("clinica_chat_id");
            if (!clinica) throw new Error(motivo);
            const temRec = prontas.some((n) => n.com_recibo), quem = prontas[0].nota_em_outro_nome && prontas[0].tomador_nome ? `${nome} (nota no nome de ${prontas[0].tomador_nome})` : nome;
            try { await enviarPdfs(clinica, prontas, "nf-clinica", true, `${quem}: não achei o WhatsApp ${cel.length < 10 ? "(sem celular no cadastro)" : `com final ${cel.slice(-4)}`}. Segue ${prontas.length > 1 ? "as notas fiscais" : "a nota fiscal"}${temRec ? " e o recibo" : ""} para encaminhar.`, "clinica-"); }
            catch (e) { throw new Error(`${motivo}; e o envio para o WhatsApp da clínica falhou: ${(e as Error).message}`); }
            const { error: eu } = await sb.from("notas_fiscais").update({ entrega_auto: false }).in("id", prontas.map((n) => n.id));
            if (eu) throw new Error(eu.message);
            auto = false; erroW = `${motivo}: PDFs enviados para o WhatsApp da clínica, falta encaminhar`;
          } else if (comPdf) await enviarPdfs(chat, prontas, "nf-entrega", true);
          else await enviar(chat, mensagem(prontas), `nf-entrega-${prontas.map((n) => n.id).join("-")}`);
          if (chat) enviado = true;
        } catch (e) { erroW = (e as Error).message; problemas.push(`${nome}: WhatsApp não saiu: ${erroW}`); }
      }
    }

    // Planilha
    let erroP: string | null = null;
    try { await atualizarPlanilha(lista, enviado); } catch (e) { erroP = (e as Error).message; problemas.push(`${nome}: planilha não atualizada: ${erroP}`); }

    for (const n of lista) {
      const ok = pronta(n);
      const erro = [erroW, erroP].filter(Boolean).join(" · ") || null;
      await sb.rpc("nf_entrega_gravar", { p_id: n.id, p_whatsapp: ok && enviado, p_planilha: ok && !erroP && (enviado || !auto), p_erro: erro });
      out.push({ id: n.id, numero: n.numero, whatsapp_auto: auto, whatsapp: ok && enviado, planilha: !erroP, erro });
    }
  }

  let aviso: string | null = null;
  if (!teste && (falha || problemas.length)) {
    aviso = await avisar(`⚠️ Rotina automática de NF${falha ? ` (falhou na ${falha})` : ""}:\n${problemas.map((p) => `- ${p}`).join("\n") || "- veja o GitHub (nf-auto)"}\n\nO que deu certo já foi entregue. O resto fica para fazer à mão ou reenviar.`);
  }
  return json({ ok: !problemas.length, no_horario: noHorario, notas: out, problemas, aviso });
});
