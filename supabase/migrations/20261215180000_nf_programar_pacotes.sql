-- Programar notas pelo sistema web (pacotes fracionados).
-- Cada pacote vira uma linha em nf_pacotes e uma nota "programada" por parcela em notas_fiscais
-- (fonte 'app', fonte_ref 'pacote:<id>:<n>'). A emissão continua manual: no dia, a parcela vira
-- pendente (ativar_nf_programadas) e alguém aprova em Pendentes. A nota sai com a data do dia em que for emitida.
-- O pacote também é escrito uma vez na aba Pacotes da planilha NFs Fracionadas (Edge Function nf-planilhas).
-- Nada é apagado: cancelar marca a parcela como 'anulada'.

create table if not exists public.nf_pacotes (
  id bigserial primary key,
  chave text unique,
  paciente_id bigint not null references public.pacientes(id),
  atendimento_id bigint references public.atendimentos(id),
  tomador text not null,
  cpf text,
  tipo text not null check (tipo in ('consulta', 'imposto')),
  valor_total numeric not null,
  n_parcelas int not null,
  frequencia text not null,
  com_recibo boolean not null,
  whatsapp boolean not null,
  obs text,
  criado_por text,
  criado_em timestamptz not null default now(),
  planilha_id text,
  planilha_em timestamptz,
  planilha_erro text
);
alter table public.nf_pacotes enable row level security;
revoke all on public.nf_pacotes from anon, authenticated;

-- Cria o pacote. p: {chave, paciente_id, atendimento_id?, tomador, cpf, tipo, frequencia, recibo, whatsapp, obs?,
--                    parcelas:[{data:'AAAA-MM-DD', valor}]}
create or replace function public.sistema_nf_pacote_criar(p jsonb, p_por text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  v_pac record; v_at bigint; v_cpf text; v_tom text; v_tipo text; v_freq text; v_n int; v_k int := 0;
  v_it jsonb; v_data date; v_valor numeric; v_total numeric := 0; v_id bigint; v_obs text;
begin
  if coalesce(p->>'chave', '') <> '' then
    select id into v_id from nf_pacotes where chave = p->>'chave';
    if v_id is not null then return jsonb_build_object('ok', true, 'pacote_id', v_id, 'repetido', true); end if;
  end if;
  select id, nome, cpf into v_pac from pacientes where id = (p->>'paciente_id')::bigint;
  if v_pac.id is null then return jsonb_build_object('ok', false, 'erro', 'Paciente não encontrada'); end if;
  v_at := nullif(p->>'atendimento_id', '')::bigint;
  if v_at is not null and not exists (select 1 from atendimentos where id = v_at and paciente_id = v_pac.id) then
    return jsonb_build_object('ok', false, 'erro', 'Atendimento não é dessa paciente');
  end if;
  v_tom := btrim(regexp_replace(coalesce(p->>'tomador', ''), '\s+', ' ', 'g'));
  if length(v_tom) < 3 then return jsonb_build_object('ok', false, 'erro', 'Nome completo de quem recebe a nota'); end if;
  v_cpf := regexp_replace(coalesce(p->>'cpf', ''), '\D', '', 'g');
  if v_cpf = '' and lower(v_tom) = lower(v_pac.nome) then v_cpf := regexp_replace(coalesce(v_pac.cpf, ''), '\D', '', 'g'); end if;
  if length(v_cpf) not in (11, 14) then return jsonb_build_object('ok', false, 'erro', 'CPF de quem recebe a nota (11 números)'); end if;
  v_tipo := p->>'tipo';
  if v_tipo not in ('consulta', 'imposto') then return jsonb_build_object('ok', false, 'erro', 'Tipo: consulta ou imposto'); end if;
  v_freq := coalesce(nullif(p->>'frequencia', ''), 'Mensal');
  if v_freq not in ('Mensal', '30 dias', '15 dias') then v_freq := 'Mensal'; end if;
  if jsonb_typeof(p->'whatsapp') is distinct from 'boolean' then
    return jsonb_build_object('ok', false, 'erro', 'Escolha se as notas vão no WhatsApp automaticamente (Sim ou Não)');
  end if;
  v_n := jsonb_array_length(coalesce(p->'parcelas', '[]'));
  if v_n < 1 or v_n > 36 then return jsonb_build_object('ok', false, 'erro', 'De 1 a 36 parcelas'); end if;
  for v_it in select * from jsonb_array_elements(p->'parcelas') loop
    v_data := (v_it->>'data')::date; v_valor := (v_it->>'valor')::numeric;
    if v_data is null or v_data < v_hoje then return jsonb_build_object('ok', false, 'erro', 'Tem parcela com data no passado'); end if;
    if v_valor is null or v_valor <= 0 then return jsonb_build_object('ok', false, 'erro', 'Tem parcela sem valor'); end if;
    v_total := v_total + v_valor;
  end loop;
  v_obs := nullif(btrim(coalesce(p->>'obs', '')), '');

  insert into nf_pacotes (chave, paciente_id, atendimento_id, tomador, cpf, tipo, valor_total, n_parcelas, frequencia, com_recibo, whatsapp, obs, criado_por)
  values (nullif(p->>'chave', ''), v_pac.id, v_at, v_tom, v_cpf, v_tipo, v_total, v_n, v_freq,
          coalesce((p->>'recibo')::boolean, v_tipo = 'consulta'), (p->>'whatsapp')::boolean, v_obs, p_por)
  returning id into v_id;

  for v_it in select * from jsonb_array_elements(p->'parcelas') order by (value->>'data')::date loop
    v_k := v_k + 1; v_data := (v_it->>'data')::date;
    insert into notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, valor_total_pacote, parcela, prevista_para,
                               status, obs, match, fonte, fonte_ref, tomador, cpf_tomador, com_recibo, entrega_auto)
    values (v_pac.id, v_at, v_pac.nome, v_tipo, (v_it->>'valor')::numeric, v_total, v_k || '/' || v_n, v_data,
            case when v_data <= v_hoje then 'pendente' else 'programada' end,
            concat_ws('. ', 'Pacote programado no sistema por ' || replace(p_por, 'sistema:', '') || ' em ' || to_char(v_hoje, 'DD/MM/YY'), v_obs),
            'sistema', 'app', 'pacote:' || v_id || ':' || v_k, v_tom, v_cpf,
            coalesce((p->>'recibo')::boolean, v_tipo = 'consulta'), (p->>'whatsapp')::boolean);
  end loop;
  begin perform nf_pacotes_planilha_disparar(); exception when others then null; end; -- a rotina de hora em hora tenta de novo
  return jsonb_build_object('ok', true, 'pacote_id', v_id, 'parcelas', v_n, 'total', v_total);
end $$;

-- Pede à nf-planilhas para escrever já os pacotes novos na aba Pacotes (sem esperar a rotina de hora em hora).
create or replace function public.nf_pacotes_planilha_disparar()
returns bigint language sql security definer set search_path to '' as $$
  select net.http_post(
    url := 'https://iwhwuertqibtpocjhqnn.supabase.co/functions/v1/nf-planilhas',
    headers := jsonb_build_object('content-type', 'application/json',
      'x-admin-key', (select decrypted_secret from vault.decrypted_secrets where name = 'ADMIN_KEY')),
    body := '{"so_pacotes":true}'::jsonb, timeout_milliseconds := 60000)
$$;

-- Pacotes do sistema que ainda não estão na planilha (para a nf-planilhas).
create or replace function public.nf_pacotes_para_planilha()
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', k.id, 'paciente', p.nome, 'tomador', k.tomador, 'tipo', k.tipo, 'valor_total', k.valor_total,
    'n', k.n_parcelas, 'frequencia', k.frequencia, 'obs', k.obs, 'criado_por', k.criado_por, 'criado_em', k.criado_em,
    'parcelas', (select jsonb_agg(jsonb_build_object('data', n.prevista_para, 'valor', n.valor) order by n.prevista_para, n.id)
                   from notas_fiscais n where n.fonte_ref like 'pacote:' || k.id || ':%' and n.status <> 'anulada')
  ) order by k.id), '[]'::jsonb)
  from nf_pacotes k join pacientes p on p.id = k.paciente_id
  where k.planilha_em is null
    and exists (select 1 from notas_fiscais n where n.fonte_ref like 'pacote:' || k.id || ':%' and n.status <> 'anulada');
$$;

create or replace function public.nf_pacote_planilha_gravar(p_id bigint, p_planilha_id text, p_erro text)
returns void language sql security definer set search_path to 'public' as $$
  update nf_pacotes set planilha_id = coalesce(p_planilha_id, planilha_id),
    planilha_em = case when p_planilha_id is not null then now() else planilha_em end, planilha_erro = p_erro
  where id = p_id;
$$;

-- Muda data e/ou valor de uma parcela do sistema que ainda não foi emitida.
create or replace function public.sistema_nf_parcela_alterar(p_id bigint, p_data date, p_valor numeric, p_por text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_hoje date := (now() at time zone 'America/Sao_Paulo')::date; v record;
begin
  select * into v from notas_fiscais where id = p_id;
  if v.id is null then return jsonb_build_object('ok', false, 'erro', 'Nota não encontrada'); end if;
  if v.fonte <> 'app' then return jsonb_build_object('ok', false, 'erro', 'Essa parcela vem da planilha: altere na aba Notas fiscais do Controle de Atendimentos'); end if;
  if v.status not in ('programada', 'pendente') or v.emissao_status in ('aprovada', 'enviando', 'emitida') then
    return jsonb_build_object('ok', false, 'erro', 'Essa nota já foi emitida ou está sendo emitida');
  end if;
  if p_data is not null and p_data < v_hoje then return jsonb_build_object('ok', false, 'erro', 'Data no passado'); end if;
  if p_valor is not null and p_valor <= 0 then return jsonb_build_object('ok', false, 'erro', 'Valor inválido'); end if;
  update notas_fiscais set
    prevista_para = coalesce(p_data, prevista_para),
    valor = coalesce(p_valor, valor),
    status = case when coalesce(p_data, prevista_para) <= v_hoje then 'pendente' else 'programada' end,
    obs = concat_ws('. ', obs, 'Alterada por ' || replace(p_por, 'sistema:', '') || ' em ' || to_char(v_hoje, 'DD/MM/YY')
          || case when p_data is not null and p_data <> v.prevista_para then ' (data de ' || to_char(v.prevista_para, 'DD/MM/YY') || ')' else '' end
          || case when p_valor is not null and p_valor <> v.valor then ' (valor de R$ ' || replace(v.valor::text, '.', ',') || ')' else '' end)
  where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- Cancela uma parcela do sistema que ainda não foi emitida. Fica no histórico como 'anulada'.
create or replace function public.sistema_nf_parcela_anular(p_id bigint, p_por text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_hoje date := (now() at time zone 'America/Sao_Paulo')::date; v record;
begin
  select * into v from notas_fiscais where id = p_id;
  if v.id is null then return jsonb_build_object('ok', false, 'erro', 'Nota não encontrada'); end if;
  if v.fonte <> 'app' then return jsonb_build_object('ok', false, 'erro', 'Essa parcela vem da planilha: marque "não emitir" na aba Notas fiscais do Controle de Atendimentos'); end if;
  if v.status not in ('programada', 'pendente') or v.emissao_status in ('aprovada', 'enviando', 'emitida') then
    return jsonb_build_object('ok', false, 'erro', 'Essa nota já foi emitida ou está sendo emitida');
  end if;
  update notas_fiscais set status = 'anulada',
    obs = concat_ws('. ', obs, 'Cancelada por ' || replace(p_por, 'sistema:', '') || ' em ' || to_char(v_hoje, 'DD/MM/YY'))
  where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- Lista de notas do sistema: programadas passam a trazer tomador e se dá para editar.
create or replace function public.sistema_notas(p_ate date)
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'pendentes', coalesce((select jsonb_agg(jsonb_build_object(
        'id', n.id, 'nome', coalesce(p.nome, n.nome_planilha), 'paciente_id', n.paciente_id, 'tipo', n.tipo, 'valor', n.valor,
        'parcela', n.parcela, 'total', n.valor_total_pacote, 'prevista_para', n.prevista_para, 'fonte', n.fonte,
        'emissao_status', n.emissao_status, 'erro', n.emissao_erro, 'atendimento_data', a.data, 'pago', a.valor, 'obs', n.obs,
        'tomador', n.tomador, 'pacote', n.fonte_ref like 'pacote:%', 'whatsapp', n.entrega_auto)
        order by n.prevista_para nulls first, n.id)
      from notas_fiscais n left join pacientes p on p.id = n.paciente_id left join atendimentos a on a.id = n.atendimento_id
      where n.status = 'pendente' and n.fonte in ('app', 'planilha_nf')), '[]'::jsonb),
    'programadas', coalesce((select jsonb_agg(jsonb_build_object(
        'id', n.id, 'nome', coalesce(p.nome, n.nome_planilha), 'tipo', coalesce(n.tipo, 'consulta'), 'valor', n.valor,
        'parcela', n.parcela, 'total', n.valor_total_pacote, 'prevista_para', n.prevista_para, 'fonte', n.fonte, 'obs', n.obs,
        'tomador', n.tomador, 'editavel', n.fonte = 'app')
        order by n.prevista_para, n.id)
      from notas_fiscais n left join pacientes p on p.id = n.paciente_id
      where n.status = 'programada' and n.prevista_para <= p_ate), '[]'::jsonb)
  );
$$;

revoke execute on function public.sistema_nf_pacote_criar(jsonb, text), public.nf_pacotes_planilha_disparar(),
  public.nf_pacotes_para_planilha(), public.nf_pacote_planilha_gravar(bigint, text, text),
  public.sistema_nf_parcela_alterar(bigint, date, numeric, text), public.sistema_nf_parcela_anular(bigint, text),
  public.sistema_notas(date) from public, anon, authenticated;

-- Ficha da paciente: total de NF emitida (uma vez por número, sem as canceladas) e o que ainda vai sair.
create or replace function public.sistema_paciente(p_id bigint)
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'dados', (select to_jsonb(r) from v_pacientes_resumo r where r.id = p_id),
    'atendimentos', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'data', a.data, 'valor', a.valor, 'procedimentos', a.procedimentos,
                                 'pagamento', a.forma_pagamento, 'obs', a.obs) order by a.data desc)
                              from atendimentos a where a.paciente_id = p_id), '[]'::jsonb),
    'notas', coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'numero', n.numero, 'tipo', n.tipo, 'valor', n.valor, 'status', n.status,
                                 'emitida_em', n.emitida_em, 'prevista_para', n.prevista_para, 'parcela', n.parcela, 'link', n.nfse_link)
                                 order by coalesce(n.emitida_em, n.prevista_para) desc nulls last)
                       from notas_fiscais n where n.paciente_id = p_id and n.status <> 'anulada'
                         and not (n.fonte = 'planilha_nf' and n.status = 'conciliada_prefeitura')), '[]'::jsonb),
    'nf_resumo', (
      with e as (
        select n.numero, (array_agg(n.valor order by (n.fonte = 'prefeitura') desc))[1] valor
        from notas_fiscais n
        where n.paciente_id = p_id and n.numero is not null and n.status = 'emitida' and n.fonte in ('prefeitura', 'app')
          and not exists (select 1 from notas_fiscais c where c.numero = n.numero and (c.status = 'cancelada' or c.cancelada_em is not null))
        group by n.numero)
      select jsonb_build_object(
        'emitido', coalesce((select sum(valor) from e), 0), 'emitidas', (select count(*) from e),
        'a_emitir', coalesce((select sum(valor) from notas_fiscais where paciente_id = p_id and status in ('pendente', 'programada') and fonte in ('app', 'planilha_nf')), 0),
        'a_emitir_qtd', (select count(*) from notas_fiscais where paciente_id = p_id and status in ('pendente', 'programada') and fonte in ('app', 'planilha_nf')))),
    'agenda', coalesce((select jsonb_agg(jsonb_build_object('dia', g.inicio::date, 'hora', to_char(g.inicio, 'HH24:MI'), 'evento', g.evento,
                                 'status', case when g.sumiu_em is not null or g.cancelado then 'desmarcou' else g.status end) order by g.inicio desc)
                        from amigo.agendamentos g join pacientes p on p.amigo_id = g.patient_id
                        where p.id = p_id and g.inicio > now() - interval '120 days'), '[]'::jsonb)
  );
$$;
revoke execute on function public.sistema_paciente(bigint) from public, anon, authenticated;
