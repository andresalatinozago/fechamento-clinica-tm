-- Campos de emissão automática (não altera dados existentes)
alter table public.notas_fiscais
  add column if not exists emissao_status text check (emissao_status in ('aprovada','enviando','emitida','erro')),
  add column if not exists aprovada_em timestamptz,
  add column if not exists aprovada_por text,
  add column if not exists rps_serie text,
  add column if not exists rps_numero bigint,
  add column if not exists nfse_link text,
  add column if not exists emissao_erro text,
  add column if not exists emissao_tentativas int not null default 0,
  add column if not exists emitida_ws_em timestamptz;

create unique index if not exists notas_fiscais_rps_uk on public.notas_fiscais (rps_serie, rps_numero) where rps_numero is not null;

create sequence if not exists public.nf_rps_seq start 1;

create table if not exists ops.nf_execucoes (
  id bigserial primary key,
  modo text not null,
  run_id text,
  iniciado_em timestamptz not null default now(),
  terminado_em timestamptz,
  notas bigint[],
  ok boolean,
  resultado jsonb,
  erro text
);
alter table ops.nf_execucoes enable row level security;

-- Lote aprovado, com os dados do tomador
create or replace function public.nf_lote_aprovado(p_limite int default 50)
returns table (id bigint, tipo text, valor numeric, data_rps date, data_servico date, parcela text,
               paciente_id bigint, tomador text, cpf text, email text, rps_serie text, rps_numero bigint)
language sql security definer set search_path = public as $$
  select n.id, n.tipo, n.valor,
         least(coalesce(n.prevista_para, current_date), (now() at time zone 'America/Sao_Paulo')::date) as data_rps,
         coalesce(n.data_servico, n.prevista_para) as data_servico,
         n.parcela, n.paciente_id, p.nome, regexp_replace(coalesce(n.cpf_tomador, p.cpf, ''), '\D', '', 'g'), p.email,
         n.rps_serie, n.rps_numero
  from notas_fiscais n left join pacientes p on p.id = n.paciente_id
  where n.emissao_status = 'aprovada' and n.fonte = 'app'
  order by n.prevista_para nulls first, n.id
  limit p_limite;
$$;

-- Reserva número de RPS (uma vez por nota) e marca como enviando
create or replace function public.nf_reservar_rps(p_id bigint, p_serie text)
returns table (rps_serie text, rps_numero bigint)
language plpgsql security definer set search_path = public as $$
begin
  update notas_fiscais n
     set rps_serie = coalesce(n.rps_serie, p_serie),
         rps_numero = coalesce(n.rps_numero, nextval('public.nf_rps_seq')),
         emissao_status = 'enviando',
         emissao_tentativas = n.emissao_tentativas + 1
   where n.id = p_id and n.emissao_status in ('aprovada','enviando');
  return query select n.rps_serie, n.rps_numero from notas_fiscais n where n.id = p_id;
end $$;

create or replace function public.nf_registrar_resultado(p_id bigint, p_ok boolean, p_numero text, p_codigo text, p_link text, p_erro text)
returns void language sql security definer set search_path = public as $$
  update notas_fiscais set
    emissao_status = case when p_ok then 'emitida' else 'erro' end,
    numero = coalesce(p_numero, numero),
    codigo_verificacao = coalesce(p_codigo, codigo_verificacao),
    nfse_link = coalesce(p_link, nfse_link),
    emissao_erro = case when p_ok then null else p_erro end,
    status = case when p_ok then 'emitida' else status end,
    emitida_em = case when p_ok then (now() at time zone 'America/Sao_Paulo')::date else emitida_em end,
    emitida_ws_em = case when p_ok then now() else emitida_ws_em end
  where id = p_id;
$$;

create or replace function public.nf_log_execucao(p_modo text, p_run_id text, p_notas bigint[], p_ok boolean, p_resultado jsonb, p_erro text)
returns bigint language sql security definer set search_path = public, ops as $$
  insert into ops.nf_execucoes (modo, run_id, terminado_em, notas, ok, resultado, erro)
  values (p_modo, p_run_id, now(), p_notas, p_ok, p_resultado, p_erro) returning id;
$$;

-- Aprovar notas (usado agora por SQL e depois pelo botão do app)
create or replace function public.nf_aprovar(p_ids bigint[], p_por text)
returns int language sql security definer set search_path = public as $$
  with u as (
    update notas_fiscais set emissao_status = 'aprovada', aprovada_em = now(), aprovada_por = p_por
     where id = any(p_ids) and fonte = 'app' and status = 'pendente' and emissao_status is null
     returning 1)
  select count(*)::int from u;
$$;

revoke all on function public.nf_lote_aprovado(int), public.nf_reservar_rps(bigint,text),
  public.nf_registrar_resultado(bigint,boolean,text,text,text,text),
  public.nf_log_execucao(text,text,bigint[],boolean,jsonb,text), public.nf_aprovar(bigint[],text)
  from public, anon, authenticated;
grant execute on function public.nf_lote_aprovado(int), public.nf_reservar_rps(bigint,text),
  public.nf_registrar_resultado(bigint,boolean,text,text,text,text),
  public.nf_log_execucao(text,text,bigint[],boolean,jsonb,text), public.nf_aprovar(bigint[],text)
  to service_role;
grant usage on sequence public.nf_rps_seq to service_role;
