// Edge Function "nf-planilhas" · Clínica TM
// Leva as notas fiscais do banco para duas planilhas que antes eram atualizadas à mão:
//   1. NFs Fracionadas · Clínica TM: aba "NFs novas" (a aba "NFs Prefeitura" e as "Notas do mês" leem dela por fórmula);
//   2. Conciliação_atendimentos_e_NFs_2026: aba do mês da emissão ("Nov 2026"...), contadores do topo e a aba "Resumo NFs".
// Acrescenta só as notas que ainda não estão na planilha (procura pelo número em todas as abas) e marca as canceladas.
// Não mexe na aba "Conciliação" (paciente x atendimento), que continua sendo refeita à parte.
// 3. NFs Fracionadas: aba "Pacotes", uma linha por pacote programado no sistema web (nf_pacotes), escrita uma vez.
// Chamada pelo banco (nf_planilhas_sincronizar, com x-admin-key) de hora em hora. Body opcional: {"teste":true,"desde":"AAAA-MM-DD"}.
// {"so_pacotes":true} escreve só os pacotes novos (chamado logo depois de programar no sistema).

import { createClient } from "jsr:@supabase/supabase-js@2";

const FRAC = "1jnsjDJqIDCngRLd0qyVpd8gt6mc-bRk2BkE_RGdCsfo";
const CONC = "1N83lzXPGxDSruwvWYAB1LSiEu0QmWsnotVr_ol6eAdo";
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

// ---------- Google ----------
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
async function api(id: string, path: string, init: RequestInit = {}) {
  const r = await fetch(`https://sheets.googleapis.com/v4/spreadsheets/${id}${path}`, { ...init, headers: { authorization: `Bearer ${await googleToken()}`, "content-type": "application/json", ...(init.headers ?? {}) } });
  const j = await r.json();
  if (!r.ok) throw new Error(`Sheets ${r.status}: ${j.error?.message ?? JSON.stringify(j)}`);
  return j;
}
async function abas(id: string): Promise<{ title: string; sheetId: number; index: number }[]> {
  const j = await api(id, `?fields=sheets.properties(title,sheetId,index)`);
  return j.sheets.map((s: any) => s.properties);
}
async function lerVarias(id: string, ranges: string[]): Promise<unknown[][][]> {
  if (!ranges.length) return [];
  const q = ranges.map((r) => `ranges=${encodeURIComponent(r)}`).join("&");
  const j = await api(id, `/values:batchGet?${q}&valueRenderOption=UNFORMATTED_VALUE&dateTimeRenderOption=SERIAL_NUMBER`);
  return (j.valueRanges ?? []).map((v: any) => v.values ?? []);
}
const escrever = (id: string, data: { range: string; values: unknown[][] }[], modo = "RAW") => data.length
  ? api(id, `/values:batchUpdate`, { method: "POST", body: JSON.stringify({ valueInputOption: modo, data }) }) : Promise.resolve(null);
const lote = (id: string, requests: unknown[]) => requests.length
  ? api(id, `:batchUpdate`, { method: "POST", body: JSON.stringify({ requests }) }) : Promise.resolve(null);

// ---------- Utilidades ----------
const ABREV = ["Jan", "Fev", "Mar", "Abr", "Mai", "Jun", "Jul", "Ago", "Set", "Out", "Nov", "Dez"];
const MESES = ["Janeiro", "Fevereiro", "Março", "Abril", "Maio", "Junho", "Julho", "Agosto", "Setembro", "Outubro", "Novembro", "Dezembro"];
const OFF = 3 * 3600_000; // São Paulo, UTC-3
const serialDataHora = (iso: string) => Math.round(((Date.parse(iso) - OFF) / 86400000 + 25569) * 1440) / 1440;
const serialData = (d: string) => Date.parse(d + "T00:00:00Z") / 86400000 + 25569;
const local = (iso: string) => new Date(Date.parse(iso) - OFF).toISOString(); // AAAA-MM-DDTHH:MM em SP
const ddmm = (d: string) => `${d.slice(8, 10)}/${d.slice(5, 7)}`;
const ddmmaaaa = (d: string) => `${d.slice(8, 10)}/${d.slice(5, 7)}/${d.slice(0, 4)}`;
const brl = (v: number) => "R$ " + Number(v).toFixed(2).replace(".", ",").replace(/\B(?=(\d{3})+(?!\d))/g, ".");
const q = (t: string) => `'${t.replace(/'/g, "''")}'`;
const FMT = {
  dataHora: { numberFormat: { type: "DATE_TIME", pattern: "dd/mm/yyyy hh:mm" } },
  data: { numberFormat: { type: "DATE", pattern: "dd/mm/yyyy" } },
  real: { numberFormat: { type: "NUMBER", pattern: "\"R$\" #,##0.00" } },
};
const fmtCol = (sheetId: number, r0: number, r1: number, c: number, f: unknown) => ({
  repeatCell: { range: { sheetId, startRowIndex: r0, endRowIndex: r1, startColumnIndex: c, endColumnIndex: c + 1 }, cell: { userEnteredFormat: f }, fields: "userEnteredFormat.numberFormat" },
});
const cinza = (sheetId: number, r: number, cols: number) => ({
  repeatCell: { range: { sheetId, startRowIndex: r, endRowIndex: r + 1, startColumnIndex: 0, endColumnIndex: cols }, cell: { userEnteredFormat: { backgroundColor: { red: 0.85, green: 0.85, blue: 0.85 } } }, fields: "userEnteredFormat.backgroundColor" },
});

type Nota = { numero: number; emissao: string; data_servico: string; tomador: string | null; cpf: string | null; valor: number; iss: number; tipo: string; situacao: string; cancelada_em: string | null; obs: string | null };

/** Procura cada número na coluna A das abas e devolve onde está e a situação (coluna I). */
function indexar(tabs: string[], dados: unknown[][][]) {
  const m = new Map<number, { aba: string; linha: number; sit: string }>();
  tabs.forEach((t, i) => (dados[i] ?? []).forEach((row, r) => {
    const n = Number(row[0]);
    if (Number.isInteger(n) && n > 0) m.set(n, { aba: t, linha: r + 1, sit: String(row[8] ?? "") });
  }));
  return m;
}

// ---------- NFs Fracionadas ----------
async function fracionadas(notas: Nota[], teste: boolean) {
  const lista = await abas(FRAC);
  const tabs = lista.filter((s) => /^Pref /.test(s.title) || s.title === "NFs novas").map((s) => s.title);
  const novas = lista.find((s) => s.title === "NFs novas");
  if (!novas) throw new Error("aba NFs novas não encontrada");
  const dados = await lerVarias(FRAC, tabs.map((t) => `${q(t)}!A1:I`));
  const onde = indexar(tabs, dados);
  const faltam = notas.filter((n) => !onde.has(n.numero));
  const cancelar = notas.filter((n) => n.situacao === "Cancelada" && onde.has(n.numero) && onde.get(n.numero)!.sit !== "Cancelada");
  const res = { acrescentadas: faltam.map((n) => n.numero), canceladas: cancelar.map((n) => n.numero) };
  if (teste) return res;

  const ultima = (dados[tabs.indexOf("NFs novas")] ?? []).length; // linhas usadas (com cabeçalho)
  const req: unknown[] = [];
  if (faltam.length) {
    const r0 = ultima + 1;
    const need = r0 + faltam.length - 1;
    const grid = await api(FRAC, `?ranges=${encodeURIComponent("'NFs novas'!A1")}&fields=sheets.properties.gridProperties.rowCount`);
    const rows = grid.sheets[0].properties.gridProperties.rowCount;
    if (need > rows) await lote(FRAC, [{ appendDimension: { sheetId: novas.sheetId, dimension: "ROWS", length: need - rows + 50 } }]);
    await escrever(FRAC, [{
      range: `'NFs novas'!A${r0}:I${need}`,
      values: faltam.map((n) => [n.numero, serialDataHora(n.emissao), serialData(n.data_servico), n.tomador ?? "", n.cpf ?? "", Number(n.valor), Number(n.iss), n.tipo, n.situacao]),
    }]);
    req.push(fmtCol(novas.sheetId, r0 - 1, need, 1, FMT.dataHora), fmtCol(novas.sheetId, r0 - 1, need, 2, FMT.data));
  }
  const upd: { range: string; values: unknown[][] }[] = [];
  for (const n of cancelar) {
    const o = onde.get(n.numero)!;
    upd.push({ range: `${q(o.aba)}!I${o.linha}`, values: [["Cancelada"]] });
    if (o.aba !== "NFs novas" && n.cancelada_em) upd.push({ range: `${q(o.aba)}!J${o.linha}`, values: [[serialData(n.cancelada_em)]] });
  }
  await escrever(FRAC, upd);
  await lote(FRAC, req);
  return res;
}

// ---------- Pacotes programados no sistema -> aba Pacotes (NFs Fracionadas) ----------
// Escreve uma linha por pacote, colunas A a M (as parcelas aparecem sozinhas na aba Parcelas, por fórmula).
// Cada pacote é escrito uma vez; alterações e cancelamentos depois disso ficam só no sistema.
type Pacote = { id: number; paciente: string; tomador: string; tipo: string; n: number; frequencia: string; obs: string | null; criado_por: string | null; criado_em: string; parcelas: { data: string; valor: number }[] };
const semAcento = (t: string) => t.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[^a-z ]/g, " ").replace(/\s+/g, " ").trim();
const ddmmaa = (d: string) => `${d.slice(8, 10)}/${d.slice(5, 7)}/${d.slice(2, 4)}`;

async function pacotes(teste: boolean) {
  const { data, error } = await sb.rpc("nf_pacotes_para_planilha");
  if (error) throw new Error(error.message);
  const lista = (data ?? []) as Pacote[];
  if (!lista.length) return { escritos: [] };
  const aba = (await abas(FRAC)).find((s) => s.title === "Pacotes");
  if (!aba) throw new Error("aba Pacotes não encontrada");
  const [colA] = await lerVarias(FRAC, ["'Pacotes'!A1:A"]);
  let ultimaLinha = 1, maior = 0;
  (colA ?? []).forEach((r, i) => { const v = String(r[0] ?? "").trim(); if (v) ultimaLinha = i + 1; const m = v.match(/^P(\d+)$/); if (m) maior = Math.max(maior, Number(m[1])); });
  const linhas: unknown[][] = []; const ids: [number, string][] = [];
  for (const k of lista) {
    const pc = k.parcelas ?? [];
    if (!pc.length) continue;
    const id = `P${++maior}`;
    const total = Math.round(pc.reduce((t, x) => t + Number(x.valor), 0) * 100) / 100;
    const cont = new Map<number, number>(); pc.forEach((x) => cont.set(Number(x.valor), (cont.get(Number(x.valor)) ?? 0) + 1));
    const porNota = [...cont].sort((a, b) => b[1] - a[1])[0][0];
    const nome = semAcento(k.tomador) === semAcento(k.paciente) ? `${k.tomador} (pacote de ${pc.length})` : `${k.tomador} (pacote de ${k.paciente})`;
    const primeira = pc[0].data;
    const obs = [`Programado no sistema por ${String(k.criado_por ?? "").replace(/^sistema:/, "")} em ${ddmmaa(local(k.criado_em).slice(0, 10))}`,
      `datas: ${pc.map((x) => ddmm(x.data) + (Number(x.valor) !== porNota ? ` (${brl(Number(x.valor))})` : "")).join(", ")}`, k.obs].filter(Boolean).join(". ");
    linhas.push([id, nome, semAcento(k.tomador), total, pc.length, porNota, k.frequencia, serialData(primeira), serialData(primeira.slice(0, 8) + "01"), "", 1, k.tipo === "imposto" ? "Imposto" : "Consulta", obs]);
    ids.push([k.id, id]);
  }
  if (teste || !linhas.length) return { escritos: ids.map(([, id]) => id), teste };
  const r0 = ultimaLinha + 1, r1 = r0 + linhas.length - 1;
  try {
    await escrever(FRAC, [{ range: `'Pacotes'!A${r0}:M${r1}`, values: linhas }]);
    await lote(FRAC, [fmtCol(aba.sheetId, r0 - 1, r1, 3, FMT.real), fmtCol(aba.sheetId, r0 - 1, r1, 5, FMT.real), fmtCol(aba.sheetId, r0 - 1, r1, 7, FMT.data), fmtCol(aba.sheetId, r0 - 1, r1, 8, FMT.data)]);
  } catch (e) {
    for (const [pid] of ids) await sb.rpc("nf_pacote_planilha_gravar", { p_id: pid, p_planilha_id: null, p_erro: (e as Error).message });
    throw e;
  }
  for (const [pid, id] of ids) await sb.rpc("nf_pacote_planilha_gravar", { p_id: pid, p_planilha_id: id, p_erro: null });
  return { escritos: ids.map(([, id]) => id), linhas: [r0, r1] };
}

// ---------- Conciliação ----------
const abaMes = (d: string) => `${ABREV[Number(d.slice(5, 7)) - 1]} ${d.slice(0, 4)}`;
const chaveAba = (t: string) => { const m = t.match(/^(\w{3}) (\d{4})$/); if (!m) return null; const i = ABREV.indexOf(m[1]); return i < 0 ? null : Number(m[2]) * 100 + i + 1; };

async function conciliacao(notas: Nota[], teste: boolean) {
  let lista = await abas(CONC);
  const meses = () => lista.filter((s) => chaveAba(s.title)).sort((a, b) => chaveAba(a.title)! - chaveAba(b.title)!);
  let tabs = meses().map((s) => s.title);
  const dados = await lerVarias(CONC, tabs.map((t) => `${q(t)}!A1:I`));
  const onde = indexar(tabs, dados);
  const faltam = notas.filter((n) => !onde.has(n.numero));
  const cancelar = notas.filter((n) => n.situacao === "Cancelada" && onde.has(n.numero) && onde.get(n.numero)!.sit !== "Cancelada");
  const porAba = new Map<string, Nota[]>();
  for (const n of faltam) { const t = abaMes(local(n.emissao)); porAba.set(t, [...(porAba.get(t) ?? []), n]); }
  const res = { acrescentadas: Object.fromEntries([...porAba].map(([t, l]) => [t, l.map((n) => n.numero)])), canceladas: cancelar.map((n) => n.numero), abas_novas: [...porAba.keys()].filter((t) => !tabs.includes(t)) };
  if (teste) return res;

  // Abas de mês que ainda não existem: cópia da aba do mês mais recente, sem as notas
  for (const t of [...porAba.keys()].filter((t) => !tabs.includes(t)).sort((a, b) => chaveAba(a)! - chaveAba(b)!)) {
    const base = meses().filter((s) => chaveAba(s.title)! < chaveAba(t)!).pop() ?? meses().pop()!;
    await lote(CONC, [{ duplicateSheet: { sourceSheetId: base.sheetId, insertSheetIndex: base.index + 1, newSheetName: t } }]);
    await api(CONC, `/values/${encodeURIComponent(`${q(t)}!A5:K`)}:clear`, { method: "POST", body: "{}" });
    lista = await abas(CONC);
    const nova = lista.find((s) => s.title === t)!;
    await lote(CONC, [{ repeatCell: { range: { sheetId: nova.sheetId, startRowIndex: 4, startColumnIndex: 0, endColumnIndex: 11 }, cell: { userEnteredFormat: {} }, fields: "userEnteredFormat.backgroundColor" } }]);
    dados.splice(meses().findIndex((s) => s.title === t), 0, []);
  }
  tabs = meses().map((s) => s.title);
  const usadas = new Map(tabs.map((t, i) => [t, (dados[i] ?? []).length]));

  const upd: { range: string; values: unknown[][] }[] = [];
  const req: unknown[] = [];
  const tocadas = new Set<string>();
  for (const [t, l] of porAba) {
    const s = lista.find((x) => x.title === t)!;
    const r0 = Math.max(usadas.get(t) ?? 4, 4) + 1, r1 = r0 + l.length - 1;
    upd.push({ range: `${q(t)}!A${r0}:K${r1}`, values: l.map((n) => [n.numero, serialDataHora(n.emissao), serialData(n.data_servico), n.tomador ?? "", n.cpf ?? "", Number(n.valor), Number(n.iss), n.tipo, n.situacao, n.cancelada_em ? serialData(n.cancelada_em) : "", n.obs ?? ""]) });
    req.push(fmtCol(s.sheetId, r0 - 1, r1, 1, FMT.dataHora), fmtCol(s.sheetId, r0 - 1, r1, 2, FMT.data), fmtCol(s.sheetId, r0 - 1, r1, 5, FMT.real), fmtCol(s.sheetId, r0 - 1, r1, 6, FMT.real), fmtCol(s.sheetId, r0 - 1, r1, 9, FMT.data));
    l.forEach((n, k) => { if (n.situacao === "Cancelada") req.push(cinza(s.sheetId, r0 - 1 + k, 11)); });
    tocadas.add(t);
  }
  for (const n of cancelar) {
    const o = onde.get(n.numero)!;
    const s = lista.find((x) => x.title === o.aba)!;
    upd.push({ range: `${q(o.aba)}!I${o.linha}:J${o.linha}`, values: [["Cancelada", n.cancelada_em ? serialData(n.cancelada_em) : ""]] });
    req.push(cinza(s.sheetId, o.linha - 1, 11), fmtCol(s.sheetId, o.linha - 1, o.linha, 9, FMT.data));
    tocadas.add(o.aba);
  }
  if (!tocadas.size) return res;

  // Topo das abas tocadas: contadores com intervalo aberto e "até dd/mm" com a última emissão da aba
  const ultimaNota = notas.filter((n) => n.situacao === "Normal").sort((a, b) => a.numero - b.numero).pop();
  for (const t of tocadas) {
    const doMes = notas.filter((n) => abaMes(local(n.emissao)) === t).sort((a, b) => a.numero - b.numero);
    const ult = doMes[doMes.length - 1];
    const [mm, aaaa] = [ABREV.indexOf(t.slice(0, 3)), t.slice(4)];
    const ate = ult ? local(ult.emissao).slice(0, 10) : null;
    upd.push({ range: `${q(t)}!A1:A2`, values: [
      [`Notas fiscais emitidas · ${MESES[mm]}${ate ? ` (até ${ddmm(ate)})` : ""} ${aaaa}`],
      [`Fonte: notas da Prefeitura de SP, lançadas automaticamente pelo banco da clínica${ate ? ` até ${ddmmaaaa(ate)} (última: ${ult!.numero})` : ""}. Tipo: "Consulta" quando a discriminação cita consulta; "Imposto" quando é "Serviço médico prestado" sem consulta.`],
    ] });
    upd.push({ range: `${q(t)}!B3`, values: [[`=COUNTIFS(I5:I;"Normal")`]] }, { range: `${q(t)}!F3:G3`, values: [[`=SUMIFS(F5:F;I5:I;"Normal")`, `=SUMIFS(G5:G;I5:I;"Normal")`]] }, { range: `${q(t)}!I3`, values: [[`=COUNTIFS(I5:I;"Cancelada")`]] });
  }
  await escrever(CONC, upd.filter((u) => !/!B3$|!F3:G3$|!I3$/.test(u.range)));
  await escrever(CONC, upd.filter((u) => /!B3$|!F3:G3$|!I3$/.test(u.range)), "USER_ENTERED");
  await lote(CONC, req);
  await resumo(tabs, notas, ultimaNota);
  return res;
}

/** Refaz a aba "Resumo NFs" a partir das abas de mês (uma linha por mês, total por ano e total geral). */
async function resumo(tabs: string[], notas: Nota[], ultima?: Nota) {
  const s = (await abas(CONC)).find((x) => x.title === "Resumo NFs");
  if (!s) return;
  const linhas: unknown[][] = [];
  const totais: number[] = [];
  const negrito: number[] = [];
  const hoje = local(new Date().toISOString()).slice(0, 10);
  const anos = [...new Set(tabs.map((t) => t.slice(4)))];
  let r = 5;
  for (const a of anos) {
    const ini = r;
    for (const t of tabs.filter((t) => t.slice(4) === a)) {
      const R = (c: string) => `${q(t)}!$${c}$5:$${c}`;
      const atual = abaMes(hoje) === t;
      linhas.push([`'${MESES[ABREV.indexOf(t.slice(0, 3))]} ${a}${atual ? ` (até ${ddmm(hoje)})` : ""}`,
        `=COUNTIFS(${R("I")};"Normal")`, `=SUMIFS(${R("F")};${R("I")};"Normal")`, `=SUMIFS(${R("G")};${R("I")};"Normal")`,
        `=COUNTIFS(${R("I")};"Normal";${R("H")};"Consulta")`, `=SUMIFS(${R("F")};${R("I")};"Normal";${R("H")};"Consulta")`,
        `=COUNTIFS(${R("I")};"Normal";${R("H")};"Imposto")`, `=SUMIFS(${R("F")};${R("I")};"Normal";${R("H")};"Imposto")`]);
      r++;
    }
    linhas.push([`'Total ${a}`, ...["B", "C", "D", "E", "F", "G", "H"].map((c) => `=SUM(${c}${ini}:${c}${r - 1})`)]);
    totais.push(r); negrito.push(r); r++;
  }
  linhas.push(["Total geral", ...["B", "C", "D", "E", "F", "G", "H"].map((c) => `=${totais.map((t) => `${c}${t}`).join("+")}`)]);
  negrito.push(r); r++;
  linhas.push([""]);
  linhas.push(["Última nota emitida", ultima ? `NF ${ultima.numero} · ${ultima.tomador ?? ""} · ${brl(ultima.valor)} · ${ddmmaaaa(local(ultima.emissao).slice(0, 10))} · ${ultima.tipo}` : ""]);
  linhas.push(["Notas \"Outras\"", "Ficam em amarelo nas abas dos meses, com a discriminação na coluna Obs. Canceladas ficam em cinza."]);
  const fim = 5 + linhas.length - 1;
  await api(CONC, `/values/${encodeURIComponent("'Resumo NFs'!A5:H80")}:clear`, { method: "POST", body: "{}" });
  const ultTab = tabs[tabs.length - 1];
  await escrever(CONC, [
    { range: "'Resumo NFs'!A1:A2", values: [[`Notas fiscais emitidas · ${tabs[0]} a ${ultTab}`], [`Só notas válidas (canceladas contadas à parte). ${MESES[ABREV.indexOf(ultTab.slice(0, 3))]} vai até ${ddmmaaaa(hoje)}. Os números vêm das abas de cada mês e são atualizados sozinhos.`]] },
    { range: `'Resumo NFs'!A5:H${fim}`, values: linhas.map((l) => [...l, ...Array(8 - l.length).fill("")]) },
  ], "USER_ENTERED");
  const req: unknown[] = [
    { repeatCell: { range: { sheetId: s.sheetId, startRowIndex: 4, endRowIndex: 80, startColumnIndex: 0, endColumnIndex: 8 }, cell: { userEnteredFormat: { textFormat: { bold: false } } }, fields: "userEnteredFormat.textFormat.bold" } },
    ...[2, 3, 5, 7].map((c) => fmtCol(s.sheetId, 4, fim - 2, c, FMT.real)),
    ...negrito.map((x) => ({ repeatCell: { range: { sheetId: s.sheetId, startRowIndex: x - 1, endRowIndex: x, startColumnIndex: 0, endColumnIndex: 8 }, cell: { userEnteredFormat: { textFormat: { bold: true } } }, fields: "userEnteredFormat.textFormat.bold" } })),
  ];
  await lote(CONC, req);
}

// ---------- Rota ----------
Deno.serve(async (req) => {
  if ((req.headers.get("x-admin-key") ?? "") !== (await segredo("ADMIN_KEY"))) return json({ erro: "não autorizado" }, 401);
  const { teste = false, desde = null, so_pacotes = false } = await req.json().catch(() => ({}));
  if (so_pacotes) { try { return json({ pacotes: await pacotes(teste) }); } catch (e) { return json({ erro: (e as Error).message }, 500); } }
  const { data, error } = await sb.rpc("nf_planilha_fonte", desde ? { p_desde: desde } : {});
  if (error) return json({ erro: error.message }, 500);
  const notas = (data ?? []) as Nota[];
  const out: Record<string, unknown> = { teste, notas_no_periodo: notas.length };
  try { out.fracionadas = await fracionadas(notas, teste); } catch (e) { out.fracionadas = { erro: (e as Error).message }; }
  try { out.conciliacao = await conciliacao(notas, teste); } catch (e) { out.conciliacao = { erro: (e as Error).message }; }
  try { out.pacotes = await pacotes(teste); } catch (e) { out.pacotes = { erro: (e as Error).message }; }
  return json(out);
});
