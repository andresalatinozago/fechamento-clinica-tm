create schema if not exists staging;
revoke all on schema staging from anon, authenticated;
grant usage on schema staging to service_role;

create table if not exists staging.planilha (
  aba text not null,
  linha int not null,
  valores jsonb not null,      -- valores crus (número/serial)
  formatados jsonb not null,   -- como aparece na tela
  carregado_em timestamptz not null default now(),
  primary key (aba, linha)
);

create table if not exists staging.amigo_atendimentos (
  id bigint primary key,
  patient_id bigint,
  inicio text,
  dados jsonb not null,
  carregado_em timestamptz not null default now()
);
create index if not exists amigo_atend_patient_idx on staging.amigo_atendimentos (patient_id);

create table if not exists staging.amigo_pacientes (
  id bigint primary key,
  dados jsonb,
  erro text,
  carregado_em timestamptz not null default now()
);

grant all on all tables in schema staging to service_role;

-- exposição mínima para a função via RPC (service_role)
create or replace function public.staging_upsert_planilha(p jsonb) returns int
language sql security definer set search_path = '' as $$
  with ins as (
    insert into staging.planilha (aba, linha, valores, formatados)
    select x->>'aba', (x->>'linha')::int, x->'v', x->'f' from jsonb_array_elements(p) x
    on conflict (aba, linha) do update set valores = excluded.valores, formatados = excluded.formatados, carregado_em = now()
    returning 1)
  select count(*)::int from ins;
$$;

create or replace function public.staging_upsert_amigo_atend(p jsonb) returns int
language sql security definer set search_path = '' as $$
  with ins as (
    insert into staging.amigo_atendimentos (id, patient_id, inicio, dados)
    select (x->>'id')::bigint, nullif(x->>'patient_id','')::bigint, x->>'start_date', x from jsonb_array_elements(p) x
    on conflict (id) do update set dados = excluded.dados, patient_id = excluded.patient_id, inicio = excluded.inicio, carregado_em = now()
    returning 1)
  select count(*)::int from ins;
$$;

create or replace function public.staging_pacientes_pendentes(lim int) returns setof bigint
language sql security definer set search_path = '' as $$
  select distinct a.patient_id from staging.amigo_atendimentos a
  where a.patient_id is not null and not exists (select 1 from staging.amigo_pacientes p where p.id = a.patient_id)
  limit lim;
$$;

create or replace function public.staging_upsert_amigo_paciente(p_id bigint, p_dados jsonb, p_erro text) returns void
language sql security definer set search_path = '' as $$
  insert into staging.amigo_pacientes (id, dados, erro) values (p_id, p_dados, p_erro)
  on conflict (id) do update set dados = excluded.dados, erro = excluded.erro, carregado_em = now();
$$;

revoke all on function public.staging_upsert_planilha(jsonb), public.staging_upsert_amigo_atend(jsonb),
  public.staging_pacientes_pendentes(int), public.staging_upsert_amigo_paciente(bigint, jsonb, text) from public, anon, authenticated;
grant execute on function public.staging_upsert_planilha(jsonb), public.staging_upsert_amigo_atend(jsonb),
  public.staging_pacientes_pendentes(int), public.staging_upsert_amigo_paciente(bigint, jsonb, text) to service_role;
