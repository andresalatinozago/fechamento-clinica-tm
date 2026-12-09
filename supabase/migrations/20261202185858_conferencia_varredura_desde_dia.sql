create or replace function public.conferencia_varredura_inicio()
returns jsonb language sql volatile security definer set search_path = public, ops as $$
  with ult as (select max(iniciado_em) t from ops.sync_runs where fonte = 'whatsapp' and ok)
  insert into ops.sync_runs (fonte, modo, iniciado_em, ok)
  values ('whatsapp', 'conferencia', now(), false)
  returning jsonb_build_object('run_id', id,
    'desde', greatest(current_date - 7, coalesce(((select t from ult) at time zone 'America/Sao_Paulo')::date, current_date - 7)));
$$;
revoke all on function public.conferencia_varredura_inicio() from public, anon, authenticated;
update ops.sync_runs set terminado_em = now(), erro = 'tempo esgotado (150 s)' where id = 952;
insert into ops.sync_runs (fonte, modo, iniciado_em, terminado_em, ok, detalhes)
values ('whatsapp', 'manual', '2026-12-02T16:06:41Z', '2026-12-02T16:06:41Z', true,
        '{"obs": "varredura feita pelo Claude pelo conector (25/11 a 02/12 13:06)"}');
