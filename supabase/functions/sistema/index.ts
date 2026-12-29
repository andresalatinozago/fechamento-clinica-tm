// Edge Function "sistema" · Clínica TM
// Servidor do sistema web (sistema.html). Mesmo PIN do app de fechamento (header x-app-pin = APP_PIN).
// Só lê e grava pelas funções do banco (security definer); nenhum segredo vai para o site.
//
//   POST ?acao=login            {login, senha} -> {token, nome, perfil}  (sem PIN; erros contam na trava)
//   POST ?acao=logout           encerra a sessão do header x-sessao
//   GET  ?acao=ping             -> {ok, nome, perfil}
// Acesso: header x-sessao (usuário e senha, perfil admin ou recepcao) ou x-app-pin (PIN da clínica, perfil admin).
// Perfil recepcao: o servidor tira o "total pago" dos pacientes e os valores das compras do Mercado Livre.
//   GET  ?acao=agenda&inicio=AAAA-MM-DD&fim=AAAA-MM-DD
//   POST ?acao=envio            {id, tipo: confirmacao|lembrete|podemos, marcar: true|false}
//   GET  ?acao=atendimentos&de=&ate=
//   GET  ?acao=pacientes&q=
//   GET  ?acao=paciente&id=
//   GET  ?acao=notas&ate=        pendentes + programadas até a data
//   GET  ?acao=emitidas&de=&ate=&q=
//   POST ?acao=nf_aprovar       {itens:[{id, valor?, whatsapp, tipo?, data?}]}  (whatsapp obrigatório: true/false; tipo = descritivo consulta|imposto; data = Data de consulta, obrigatória na consulta)
//   GET  ?acao=nf_atendimentos&paciente_id=
//   POST ?acao=nf_emitir        {paciente_id, chave, whatsapp, itens:[{tipo, valor, recibo, nome, cpf, data?}]}  data = Data de consulta, obrigatória na consulta  (whatsapp obrigatório)
//   POST ?acao=nf_pacote        {chave, paciente_id, atendimento_id?, tomador, cpf, tipo, frequencia, recibo, whatsapp, obs?, parcelas:[{data, valor}]}
//                               ou, com mais de uma pessoa, pessoas:[{tomador, cpf, frequencia, parcelas:[{data, valor}]}]
//   GET  ?acao=nf_pacotes&q=&sit=abertos|concluidos|todos   lista de todos os pacotes
//   GET  ?acao=nf_pacote_ver&pacote=                        notas de um pacote
//   POST ?acao=nf_pacote_editar {pacote, chave, itens:[{id?, data, valor, tipo, tomador?, cpf?, tirar?}]}  só o que mudou
//   POST ?acao=nf_parcela_alterar {id, data?, valor?}   só parcelas do sistema ainda não emitidas
//   POST ?acao=nf_parcela_emitir  {id, tipo, data?, valor, whatsapp, proximas?:[{id, data}]}  emite já uma parcela programada (sistema ou planilha)
//   POST ?acao=nf_datas           {itens:[{id, data}]}  corrige as datas das parcelas que faltam (sistema ou planilha)
//   POST ?acao=nf_parcela_anular  {id}                  marca como anulada (não apaga)
//   GET  ?acao=estoque
//   POST ?acao=produto          {nome, categoria, unidade, unidade_compra, fator_compra, minimo}
//   POST ?acao=minimo           {produto_id, minimo}
//   GET  ?acao=compras_ml
//   GET  ?acao=estoque_historico&dias=90   contagens, entradas e baixas
//   POST ?acao=atualizar_agenda  pede ao espelho do Amigo uma leitura agora
//   GET  ?acao=conferencia       combinados do WhatsApp (gravados pelo Claude) x agenda do Amigo
//   POST ?acao=conferencia_resolver {id}
//   POST ?acao=conferencia_varrer  lê o WhatsApp agora (Edge Function conferir-whatsapp, só leitura)

import { createClient } from "jsr:@supabase/supabase-js@2";

const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const CORS = {
  "access-control-allow-origin": "*",
  "access-control-allow-headers": "content-type, x-app-pin, x-sessao, x-admin-key, x-usuario, authorization, apikey",
  "access-control-allow-methods": "GET, POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "content-type": "application/json; charset=utf-8" } });
const DATA = /^\d{4}-\d{2}-\d{2}$/;
const datasParcelas = (x: any) => (Array.isArray(x) ? x : []).slice(0, 60).filter((i: any) => Number(i?.id) > 0 && DATA.test(String(i?.data ?? ""))).map((i: any) => ({ id: Number(i.id), data: String(i.data) }));
const CATS = ["injetaveis", "descartaveis", "anestesicos", "medicamentos", "dermocosmeticos", "insumos", "escritorio"];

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

async function rpc(nome: string, args: Record<string, unknown>) {
  const { data, error } = await sb.rpc(nome, args);
  if (error) throw new Error(error.message);
  return data;
}

function datas(url: URL, a: string, b: string) {
  const x = url.searchParams.get(a) ?? "", y = url.searchParams.get(b) ?? "";
  if (!DATA.test(x) || !DATA.test(y)) throw new Error("datas inválidas");
  if (x > y) throw new Error("período invertido");
  return [x, y];
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  const url = new URL(req.url);
  const acao = url.searchParams.get("acao") ?? "";
  try {
    // A chegada de mercadoria vem com foto (multipart) e segue inteira para a função estoque
    const bruto = acao === "estoque_entrada" && req.method === "POST" ? await req.arrayBuffer() : null;
    const corpo = req.method === "POST" && !bruto ? await req.json().catch(() => ({})) : {};
    if (acao === "login") {
      const r = await rpc("sistema_login", { p_login: String(corpo.login ?? "").slice(0, 60), p_senha: String(corpo.senha ?? "").slice(0, 200) });
      const bl = await trava(req, !!r);
      if (bl) return bl;
      if (!r) return json({ erro: "Usuário ou senha incorretos" }, 401);
      return json(r);
    }
    const tok = req.headers.get("x-sessao") ?? "";
    const sessao: any = tok ? await rpc("sistema_sessao", { p_token: tok }) : null;
    const pin = req.headers.get("x-app-pin") ?? "", adm = req.headers.get("x-admin-key") ?? "";
    const okPin = !sessao && !!pin && pin === (await segredo("APP_PIN"));
    const okAdm = !sessao && !okPin && !!adm && adm === (await segredo("ADMIN_KEY")); // rotinas e testes internos
    const bloq = await trava(req, !!sessao || okPin || okAdm || (!!tok && !pin && !adm));
    if (bloq) return bloq;
    if (!sessao && !okPin && !okAdm) return json({ erro: tok ? "Sessão expirada. Entre de novo." : "PIN inválido" }, 401);
    const perfil: string = sessao?.perfil ?? "admin";
    const recep = perfil === "recepcao";
    const por = `sistema:${String(sessao?.nome ?? req.headers.get("x-usuario") ?? "recepção").slice(0, 40)}`;

    switch (acao) {
      case "ping":
        return json({ ok: true, nome: sessao?.nome ?? null, perfil });
      case "logout":
        if (tok) await rpc("sistema_logout", { p_token: tok });
        return json({ ok: true });

      case "agenda": {
        const [i, f] = datas(url, "inicio", "fim");
        return json({ itens: await rpc("sistema_agenda", { p_inicio: i, p_fim: f }), atualizado_em: await rpc("sistema_ultima_sync", {}) });
      }
      case "envio": {
        const tipo = String(corpo.tipo ?? "");
        if (!["confirmacao", "lembrete", "podemos"].includes(tipo) || !Number(corpo.id)) return json({ erro: "dados inválidos" }, 400);
        return json(await rpc("sistema_envio_marcar", { p_attendance: Number(corpo.id), p_tipo: tipo, p_marcar: !!corpo.marcar, p_por: por }));
      }
      case "atualizar_agenda": {
        await rpc("sync_amigo_agora", { params: "" });
        return json({ ok: true });
      }

      case "conferencia":
        return json(await rpc("sistema_conferencia", {}));
      case "conferencia_varrer": {
        const r = await fetch(`${Deno.env.get("SUPABASE_URL")}/functions/v1/conferir-whatsapp`, {
          method: "POST", headers: { "content-type": "application/json", "x-admin-key": await segredo("ADMIN_KEY") }, body: "{}",
        });
        const j = await r.json().catch(() => ({}));
        if (!r.ok || j.ok === false) return json({ ok: false, erro: j.erro || `Leitura do WhatsApp falhou (${r.status})` }, 502);
        return json(j);
      }
      case "conferencia_resolver": {
        if (!Number(corpo.id)) return json({ erro: "id inválido" }, 400);
        return json(await rpc("sistema_conferencia_resolver", { p_id: Number(corpo.id), p_por: por }));
      }

      case "atendimentos": {
        const [d, a] = datas(url, "de", "ate");
        return json({ itens: await rpc("sistema_atendimentos", { p_de: d, p_ate: a }) });
      }

      case "atendimento":
      case "paciente_amigo": {
        const id = Number(url.searchParams.get("id"));
        if (!id) return json({ erro: "id inválido" }, 400);
        const d = acao === "atendimento" ? await rpc("sistema_atendimento", { p_id: id }) : await rpc("sistema_paciente_amigo", { p_amigo: id });
        return d ? json(d) : json({ erro: "Não encontrado" }, 404);
      }

      case "pacientes":
      {
        const it = (await rpc("sistema_pacientes", { p_q: (url.searchParams.get("q") ?? "").slice(0, 80) })) ?? [];
        return json({ itens: recep ? it.map((p: any) => ({ ...p, total_pago: null })) : it });
      }
      case "paciente": {
        const id = Number(url.searchParams.get("id"));
        if (!id) return json({ erro: "id inválido" }, 400);
        const d: any = await rpc("sistema_paciente", { p_id: id });
        if (recep && d?.dados) d.dados.total_pago = null;
        return json(d);
      }

      case "notas": {
        const ate = url.searchParams.get("ate") ?? "";
        if (!DATA.test(ate)) return json({ erro: "data inválida" }, 400);
        return json(await rpc("sistema_notas", { p_ate: ate }));
      }
      case "emitidas": {
        const [d, a] = datas(url, "de", "ate");
        return json({ itens: await rpc("sistema_notas_emitidas", { p_de: d, p_ate: a, p_q: (url.searchParams.get("q") ?? "").slice(0, 80) }) });
      }
      case "nf_aprovar": {
        const itens = (Array.isArray(corpo.itens) ? corpo.itens : [])
          .filter((x: any) => Number(x?.id) > 0)
          .map((x: any) => ({ id: Number(x.id), valor: x.valor == null || x.valor === "" ? null : Number(x.valor), whatsapp: typeof x.whatsapp === "boolean" ? x.whatsapp : null,
            tipo: x.tipo === "imposto" || x.tipo === "consulta" ? x.tipo : null,
            data: DATA.test(String(x.data ?? "")) ? String(x.data) : null, recibo: typeof x.recibo === "boolean" ? x.recibo : null,
            tomador: x.tomador ? String(x.tomador).trim().slice(0, 120) : null, cpf: x.tomador ? String(x.cpf ?? "").replace(/\D/g, "") : null }));
        if (!itens.length) return json({ erro: "Nenhuma nota" }, 400);
        if (itens.some((x: any) => x.whatsapp === null)) return json({ erro: "Escolha se cada nota vai no WhatsApp automaticamente (Sim ou Não)" }, 400);
        return json(await rpc("sistema_nf_aprovar", { p_itens: itens, p_por: por }));
      }
      case "nf_atendimentos": {
        const id = Number(url.searchParams.get("paciente_id"));
        if (!id) return json({ erro: "id inválido" }, 400);
        return json(await rpc("sistema_atendimentos_paciente", { p_id: id }));
      }
      // Pagou e está sem nota: vira pendente (consulta ou imposto) ou é dispensada
      case "nf_de_atendimento":
      case "nf_dispensar":
      case "nf_retomar": {
        const id = Number(corpo.id) || 0;
        const r: any = acao === "nf_de_atendimento" ? await rpc("sistema_nf_de_atendimento", { p_atendimento: id, p_tipo: String(corpo.tipo ?? ""), p_por: por })
          : await rpc(acao === "nf_dispensar" ? "sistema_nf_dispensar" : "sistema_nf_retomar", acao === "nf_dispensar" ? { p_atendimento: id, p_por: por } : { p_id: id, p_por: por });
        return json(r, r?.ok === false ? 400 : 200);
      }
      // Nota avulsa: só coloca em Pendentes (28/12/2026). A emissão é só por nf_aprovar.
      case "nf_avulsa": {
        const itens = (Array.isArray(corpo.itens) ? corpo.itens : []).slice(0, 20).map((x: any) => ({
          tipo: x?.tipo === "imposto" ? "imposto" : "consulta", valor: Number(x?.valor) || 0, recibo: !!x?.recibo,
          nome: String(x?.nome ?? "").trim().slice(0, 120), cpf: String(x?.cpf ?? "").replace(/\D/g, ""),
          data: DATA.test(String(x?.data ?? "")) ? String(x.data) : null,
        }));
        const r: any = await rpc("sistema_nf_avulsa", { p_paciente: Number(corpo.paciente_id) || 0, p_itens: itens, p_por: por, p_chave: String(corpo.chave ?? "") });
        return json(r, r?.ok === false ? 400 : 200);
      }
      // telas abertas antes de 28/12/2026 emitiam por aqui
      case "nf_emitir":
      case "nf_parcela_emitir":
        return json({ erro: "A emissão agora é só em Pendentes. Atualize a página e tente de novo." }, 400);

      case "nf_pacote": {
        const brutas = Array.isArray(corpo.pessoas) && corpo.pessoas.length ? corpo.pessoas
          : [{ tomador: corpo.tomador, cpf: corpo.cpf, frequencia: corpo.frequencia, parcelas: corpo.parcelas }]; // página aberta antes de 22/12/2026
        const pessoas = brutas.slice(0, 7).map((x: any) => ({
          tomador: String(x?.tomador ?? "").trim().slice(0, 120), cpf: String(x?.cpf ?? "").replace(/\D/g, ""), frequencia: String(x?.frequencia ?? "Mensal"),
          parcelas: (Array.isArray(x?.parcelas) ? x.parcelas : []).map((y: any) => ({ data: String(y?.data ?? ""), valor: Number(y?.valor) || 0 })),
        }));
        if (!Number(corpo.paciente_id)) return json({ erro: "Escolha a paciente" }, 400);
        if (pessoas.some((x: any) => !x.parcelas.length || x.parcelas.some((y: any) => !DATA.test(y.data) || !(y.valor > 0)))) return json({ erro: "Confira data e valor de todas as notas" }, 400);
        if (typeof corpo.whatsapp !== "boolean") return json({ erro: "Escolha se as notas vão no WhatsApp automaticamente (Sim ou Não)" }, 400);
        const p = {
          chave: String(corpo.chave ?? "").slice(0, 60), paciente_id: Number(corpo.paciente_id), atendimento_id: Number(corpo.atendimento_id) || null,
          tipo: corpo.tipo === "imposto" ? "imposto" : "consulta", recibo: !!corpo.recibo, whatsapp: corpo.whatsapp, obs: String(corpo.obs ?? "").trim().slice(0, 500), pessoas,
        };
        const r: any = await rpc("sistema_nf_pacote_criar", { p, p_por: por });
        return json(r, r?.ok === false ? 400 : 200);
      }
      case "nf_pacotes": {
        const sit = url.searchParams.get("sit") ?? "abertos";
        return json({ itens: await rpc("sistema_nf_pacotes", { p_q: (url.searchParams.get("q") ?? "").slice(0, 80), p_sit: ["abertos", "concluidos", "todos"].includes(sit) ? sit : "abertos" }) });
      }
      case "nf_pacote_ver": {
        const pac = url.searchParams.get("pacote") ?? "";
        if (!/^[a-z]+:[0-9a-f:-]{1,80}$/.test(pac)) return json({ erro: "pacote inválido" }, 400);
        return json(await rpc("sistema_nf_pacote", { p_pacote: pac }));
      }
      case "nf_pacote_editar": {
        const pac = String(corpo.pacote ?? "");
        if (!/^[a-z]+:[0-9a-f:-]{1,80}$/.test(pac)) return json({ erro: "pacote inválido" }, 400);
        const itens = (Array.isArray(corpo.itens) ? corpo.itens : []).slice(0, 120).map((x: any) => {
          const id = Number(x?.id) || null;
          if (id && x?.tirar === true) return { id, tirar: true };
          const o: any = { data: DATA.test(String(x?.data ?? "")) ? String(x.data) : null, valor: Number(x?.valor) || 0, tipo: x?.tipo === "imposto" ? "imposto" : "consulta" };
          if (id) o.id = id;
          if (x?.tomador != null || !id) { o.tomador = String(x?.tomador ?? "").trim().slice(0, 120); o.cpf = String(x?.cpf ?? "").replace(/\D/g, ""); }
          return o;
        });
        if (!itens.length) return json({ erro: "Nada para salvar" }, 400);
        const r: any = await rpc("sistema_nf_pacote_editar", { p_pacote: pac, p_itens: itens, p_chave: String(corpo.chave ?? ""), p_por: por });
        return json(r, r?.ok === false ? 400 : 200);
      }
      case "nf_parcela_alterar": {
        const id = Number(corpo.id);
        const data = corpo.data ? String(corpo.data) : null;
        const valor = corpo.valor == null || corpo.valor === "" ? null : Number(corpo.valor);
        if (!id || (data && !DATA.test(data)) || (valor != null && !(valor > 0))) return json({ erro: "dados inválidos" }, 400);
        const r: any = await rpc("sistema_nf_parcela_alterar", { p_id: id, p_data: data, p_valor: valor, p_por: por });
        return json(r, r?.ok === false ? 400 : 200);
      }
      case "nf_datas": {
        const itens = datasParcelas(corpo.itens);
        if (!itens.length) return json({ erro: "Nenhuma data para corrigir" }, 400);
        const r: any = await rpc("sistema_nf_datas", { p_itens: itens, p_por: por });
        return json(r, r?.ok === false ? 400 : 200);
      }
      case "nf_cancelar": {
        const numero = String(corpo.numero ?? "");
        if (!/^\d{1,10}$/.test(numero) || typeof corpo.nacional !== "boolean" || corpo.confirma !== true) return json({ erro: "dados inválidos" }, 400);
        const r: any = await rpc("sistema_nf_cancelar", { p_numero: numero, p_nacional: corpo.nacional, p_por: por });
        return json(r, r?.ok === false ? 400 : 200);
      }
      case "nf_parcela_anular": {
        if (!Number(corpo.id)) return json({ erro: "id inválido" }, 400);
        const r: any = await rpc("sistema_nf_parcela_anular", { p_id: Number(corpo.id), p_por: por });
        return json(r, r?.ok === false ? 400 : 200);
      }

      case "estoque": {
        const { data: produtos, error } = await sb.from("v_estoque_compras")
          .select("produto_id, nome, categoria, unidade, unidade_compra, fator_compra, minimo, fornecedor, saldo, tem_registro, ultima_entrada, ultima_contagem, ultimo_custo, consumo_dia, cobertura_dias, proxima_validade, situacao, sugerido")
          .order("nome");
        if (error) throw new Error(error.message);
        const { data: todos } = await sb.from("v_estoque_saldo")
          .select("produto_id, nome, categoria, unidade, unidade_compra, fator_compra, minimo, fornecedor, saldo, tem_registro, ultima_entrada, ultima_contagem, ultimo_custo, consumo_dia, cobertura_dias, proxima_validade, situacao")
          .order("nome");
        const { data: lotes } = await sb.from("v_estoque_lotes").select("produto_id, nome, lote, validade, saldo, dias_para_vencer").order("validade", { nullsFirst: false });
        const sug = new Map((produtos ?? []).map((p: any) => [p.produto_id, p.sugerido]));
        return json({ produtos: (todos ?? []).map((p: any) => ({ ...p, sugerido: sug.get(p.produto_id) ?? null })), lotes: lotes ?? [] });
      }
      case "produto": {
        const nome = String(corpo.nome ?? "").trim();
        if (nome.length < 2) return json({ erro: "Nome do produto" }, 400);
        if (!CATS.includes(corpo.categoria)) return json({ erro: "Categoria inválida" }, 400);
        const fator = Number(corpo.fator_compra) > 0 ? Number(corpo.fator_compra) : 1;
        const minimo = corpo.minimo === "" || corpo.minimo == null ? null : Math.max(0, Number(corpo.minimo));
        const { data, error } = await sb.from("estoque_produtos").insert({
          nome, categoria: corpo.categoria, unidade: String(corpo.unidade || "unidade").trim(), unidade_compra: String(corpo.unidade_compra ?? "").trim() || null,
          fator_compra: fator, minimo, controla_lote: ["injetaveis", "anestesicos"].includes(corpo.categoria),
        }).select("id").single();
        if (error) return json({ erro: error.code === "23505" ? "Já existe um produto com esse nome" : error.message }, 400);
        return json({ ok: true, id: data.id });
      }
      case "minimo": {
        const id = Number(corpo.produto_id);
        const minimo = corpo.minimo === "" || corpo.minimo == null ? null : Math.max(0, Number(corpo.minimo));
        if (!id || (minimo != null && !Number.isFinite(minimo))) return json({ erro: "dados inválidos" }, 400);
        const { error } = await sb.from("estoque_produtos").update({ minimo }).eq("id", id);
        if (error) throw new Error(error.message);
        return json({ ok: true });
      }

      // Chegada e contagem pelo sistema: a chegada usa a mesma função do app de estoque (uma regra só)
      case "estoque_listas":
      case "estoque_entrada": {
        const h: Record<string, string> = { "x-app-pin": await segredo("APP_PIN") };
        if (acao === "estoque_entrada") { if (!bruto) return json({ erro: "dados inválidos" }, 400); h["content-type"] = req.headers.get("content-type") ?? ""; }
        const r = await fetch(`${Deno.env.get("SUPABASE_URL")}/functions/v1/estoque?acao=${acao === "estoque_listas" ? "listas" : "entrada"}`, { method: bruto ? "POST" : "GET", headers: h, body: bruto ?? undefined });
        const j: any = await r.json().catch(() => null);
        if (!r.ok || !j) return json({ erro: j?.erro || `O estoque não respondeu (${r.status})` }, r.status === 400 ? 400 : 502);
        if (acao === "estoque_entrada") return json(j);
        return json({ fornecedores: j.fornecedores ?? [], produtos: (j.produtos ?? []).map((p: any) => ({ produto_id: p.produto_id, nome: p.nome, categoria: p.categoria, unidade: p.unidade,
          unidade_compra: p.unidade_compra, fator_compra: p.fator_compra, controla_lote: p.controla_lote, saldo: p.saldo, tem_registro: p.tem_registro })) });
      }
      case "estoque_contagem": {
        const itens = (Array.isArray(corpo.itens) ? corpo.itens : []).slice(0, 500).map((x: any) => ({ produto_id: Number(x?.produto_id), contado: x?.contado === "" || x?.contado == null ? NaN : Number(x.contado) }));
        if (!/^[0-9a-f-]{36}$/i.test(String(corpo.id ?? ""))) return json({ erro: "id inválido" }, 400);
        if (!itens.length || itens.some((x: any) => !x.produto_id || !Number.isFinite(x.contado) || x.contado < 0) || new Set(itens.map((x: any) => x.produto_id)).size !== itens.length) return json({ erro: "Confira as quantidades" }, 400);
        await rpc("estoque_registrar_contagem", { p_itens: itens, p_obs: String(corpo.obs ?? "").trim().slice(0, 300) || null, p_data: null, p_id: corpo.id });
        return json({ ok: true, itens: itens.length });
      }
      case "estoque_historico": {
        const dias = Math.min(Math.max(Number(url.searchParams.get("dias")) || 90, 1), 730);
        return json({ eventos: await rpc("sistema_estoque_historico", { p_dias: dias }) });
      }

      case "compras_ml":
      {
        const d: any = await rpc("sistema_compras_ml", {});
        if (recep && Array.isArray(d?.itens)) d.itens = d.itens.map((c: any) => ({ ...c, valor: null }));
        return json(d);
      }

      default:
        return json({ erro: "Rota desconhecida" }, 404);
    }
  } catch (e) {
    return json({ ok: false, erro: (e as Error).message }, 500);
  }
});
