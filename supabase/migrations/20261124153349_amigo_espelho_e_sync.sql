create extension if not exists pg_net;
create extension if not exists pg_cron;

create schema if not exists amigo;
create schema if not exists ops;
revoke all on schema amigo, ops from public, anon, authenticated;

create table if not exists amigo.agendamentos (
  id bigint primary key,
  patient_id bigint,
  paciente_nome text,
  telefone text,
  inicio timestamp,            -- horário de Brasília (o Amigo manda com Z, mas já é local)
  fim timestamp,
  status text,                 -- agendado, confirmado, chegou, em_atendimento, atendido, faltou, cancelado
  cancelado boolean, faltou boolean, encaixe boolean,
  confirmado_em timestamp,
  evento_id bigint, evento text,
  profissional text, local_id bigint,
  forma_pagamento text,
  dados jsonb not null,
  visto_primeiro_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
create index if not exists agendamentos_inicio on amigo.agendamentos (inicio);
create index if not exists agendamentos_patient on amigo.agendamentos (patient_id);

create table if not exists amigo.pacientes (
  id bigint primary key,
  nome text, telefone text, email text, cpf_parcial text,
  criado_no_amigo timestamptz,
  dados jsonb,
  completo boolean not null default false,  -- veio do GET patients/{id} (e não só do resumo da agenda)
  atualizado_em timestamptz not null default now()
);

create table if not exists ops.sync_runs (
  id bigserial primary key,
  fonte text not null, modo text,
  iniciado_em timestamptz not null default now(), terminado_em timestamptz,
  ok boolean, detalhes jsonb, erro text
);

-- status legível
create or replace function amigo.status_de(d jsonb) returns text language sql immutable as $$
  select case
    when (d->>'canceled')::boolean then 'cancelado'
    when (d->>'missed')::boolean then 'faltou'
    when (d->>'done')::boolean then 'atendido'
    when d->>'in_attendance' is not null then 'em_atendimento'
    when d->>'arrived' is not null then 'chegou'
    when d->>'confirmed_at' is not null then 'confirmado'
    else 'agendado' end $$;

create or replace function public.amigo_upsert_agendamentos(itens jsonb)
returns integer language plpgsql security definer set search_path to '' as $$
declare n int;
begin
  insert into amigo.agendamentos as a (id, patient_id, paciente_nome, telefone, inicio, fim, status, cancelado, faltou, encaixe,
    confirmado_em, evento_id, evento, profissional, local_id, forma_pagamento, dados)
  select (d->>'id')::bigint, (d->>'patient_id')::bigint, d->'patient'->>'name',
    nullif(coalesce(d->'patient'->>'contact_cellphone_dial_code','55') || (d->'patient'->>'contact_cellphone'), coalesce(d->'patient'->>'contact_cellphone_dial_code','55')),
    left(d->>'start_date', 19)::timestamp, left(d->>'end_date', 19)::timestamp,
    amigo.status_de(d), coalesce((d->>'canceled')::boolean, false), coalesce((d->>'missed')::boolean, false), coalesce((d->>'is_fit')::boolean, false),
    left(d->>'confirmed_at', 19)::timestamp,
    (d->>'event_id')::bigint, d->'agenda_event'->>'name', d->'user'->>'name', (d->'place'->>'id')::bigint, d->>'payment_method', d
  from jsonb_array_elements(itens) d
  on conflict (id) do update set patient_id = excluded.patient_id, paciente_nome = excluded.paciente_nome, telefone = excluded.telefone,
    inicio = excluded.inicio, fim = excluded.fim, status = excluded.status, cancelado = excluded.cancelado, faltou = excluded.faltou,
    encaixe = excluded.encaixe, confirmado_em = excluded.confirmado_em, evento_id = excluded.evento_id, evento = excluded.evento,
    profissional = excluded.profissional, local_id = excluded.local_id, forma_pagamento = excluded.forma_pagamento, dados = excluded.dados,
    atualizado_em = now()
  where a.dados is distinct from excluded.dados;
  get diagnostics n = row_count;
  -- paciente mínimo a partir da agenda (sem sobrescrever o cadastro completo)
  insert into amigo.pacientes (id, nome, telefone)
  select distinct on ((d->>'patient_id')::bigint) (d->>'patient_id')::bigint, d->'patient'->>'name',
    nullif(coalesce(d->'patient'->>'contact_cellphone_dial_code','55') || (d->'patient'->>'contact_cellphone'), coalesce(d->'patient'->>'contact_cellphone_dial_code','55'))
  from jsonb_array_elements(itens) d where d->>'patient_id' is not null
  on conflict (id) do nothing;
  return n;
end $$;

create or replace function public.amigo_upsert_pacientes(itens jsonb)
returns integer language plpgsql security definer set search_path to '' as $$
declare n int;
begin
  insert into amigo.pacientes as p (id, nome, telefone, email, cpf_parcial, criado_no_amigo, dados, completo)
  select (d->>'id')::bigint, d->>'name',
    nullif(coalesce(d->>'contact_cellphone_dial_code','55') || (d->>'contact_cellphone'), coalesce(d->>'contact_cellphone_dial_code','55')),
    d->>'email', d->>'cpf', (d->>'created_at')::timestamptz, d, true
  from jsonb_array_elements(itens) d
  on conflict (id) do update set nome = excluded.nome, telefone = coalesce(excluded.telefone, p.telefone), email = excluded.email,
    cpf_parcial = excluded.cpf_parcial, criado_no_amigo = excluded.criado_no_amigo, dados = excluded.dados, completo = true, atualizado_em = now();
  get diagnostics n = row_count;
  return n;
end $$;

-- quem precisa ter o cadastro buscado: novos (só resumo) primeiro, depois os mais antigos
create or replace function public.amigo_pacientes_para_atualizar(lim int)
returns setof bigint language sql security definer set search_path to '' as $$
  select id from amigo.pacientes
  where not completo or atualizado_em < now() - interval '30 days'
  order by completo, atualizado_em limit lim $$;

create or replace function public.ops_registrar_sync(p_fonte text, p_modo text, p_ok boolean, p_detalhes jsonb, p_erro text, p_inicio timestamptz)
returns void language sql security definer set search_path to '' as $$
  insert into ops.sync_runs (fonte, modo, iniciado_em, terminado_em, ok, detalhes, erro)
  values (p_fonte, p_modo, p_inicio, now(), p_ok, p_detalhes, p_erro) $$;

revoke all on function public.amigo_upsert_agendamentos(jsonb), public.amigo_upsert_pacientes(jsonb),
  public.amigo_pacientes_para_atualizar(int), public.ops_registrar_sync(text, text, boolean, jsonb, text, timestamptz)
  from public, anon, authenticated;
grant execute on function public.amigo_upsert_agendamentos(jsonb), public.amigo_upsert_pacientes(jsonb),
  public.amigo_pacientes_para_atualizar(int), public.ops_registrar_sync(text, text, boolean, jsonb, text, timestamptz) to service_role;

-- carga inicial a partir do que já foi importado
select public.amigo_upsert_agendamentos(coalesce((select jsonb_agg(dados) from staging.amigo_atendimentos), '[]'));
select public.amigo_upsert_pacientes(coalesce((select jsonb_agg(dados) from staging.amigo_pacientes where erro is null and dados is not null), '[]'));
update amigo.pacientes p set atualizado_em = s.carregado_em from staging.amigo_pacientes s where s.id = p.id and s.erro is null;

-- consultas prontas
create or replace view amigo.v_agenda as
select a.id as attendance_id, a.patient_id, a.inicio::date as dia, to_char(a.inicio, 'HH24:MI') as hora, a.paciente_nome, a.telefone,
  a.evento, a.status, a.profissional, a.encaixe
from amigo.agendamentos a
where not a.cancelado
  and a.evento !~* '^nf\y' and a.evento !~* 'representante' and a.evento !~* 'hands on' and a.evento !~* 'laser fabi'
  and coalesce(a.paciente_nome, '') !~* 'hands on|fabi - atendimentos particulares|laser fabi';

create or replace view ops.v_ultima_sync as
select distinct on (fonte, modo) fonte, modo, terminado_em at time zone 'America/Sao_Paulo' as terminou, ok, detalhes, erro
from ops.sync_runs order by fonte, modo, iniciado_em desc;
