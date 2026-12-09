
create or replace function public.nf_planilha_fonte(p_desde date default (current_date - 45))
returns table(numero int, emissao timestamptz, data_servico date, tomador text, cpf text, valor numeric, iss numeric, tipo text, situacao text, cancelada_em date, obs text)
language sql stable security definer set search_path = public as $$
  with n as (
    select * from notas_fiscais
    where numero ~ '^\d+$' and status in ('emitida','cancelada','conciliada_prefeitura')
      and (emitida_em >= p_desde or cancelada_em >= p_desde)
  ), g as (
    select numero::int nr,
      max(emitida_ws_em) ws,
      max(emitida_em) em,
      (array_agg(tomador order by (fonte='prefeitura') desc) filter (where tomador is not null))[1] tom,
      (array_agg(cpf_tomador order by (fonte='prefeitura') desc) filter (where cpf_tomador is not null))[1] cpf,
      (array_agg(valor order by (fonte='prefeitura') desc, (fonte='app') desc))[1] val,
      (array_agg(iss) filter (where iss is not null))[1] iss,
      (array_agg(tipo order by (fonte='prefeitura') desc, (fonte='app') desc))[1] tip,
      max(data_servico) ds,
      (array_agg(discriminacao) filter (where discriminacao is not null))[1] disc,
      bool_or(status='cancelada' or cancelada_em is not null) canc,
      max(cancelada_em)::date dc,
      (array_agg(parcela) filter (where parcela is not null))[1] parc,
      bool_or(fonte='app') via_app
    from n group by numero::int
  )
  select nr,
    coalesce(ws, (em::timestamp at time zone 'America/Sao_Paulo')),
    coalesce(ds, to_date(substring(disc from 'no dia (\d{2}/\d{2}/\d{4})'),'DD/MM/YYYY'), em::date),
    tom,
    case when length(cpf)=11 then substr(cpf,1,3)||'.'||substr(cpf,4,3)||'.'||substr(cpf,7,3)||'-'||substr(cpf,10,2)
         when length(cpf)=14 then substr(cpf,1,2)||'.'||substr(cpf,3,3)||'.'||substr(cpf,6,3)||'/'||substr(cpf,9,4)||'-'||substr(cpf,13,2)
         else cpf end,
    val,
    coalesce(iss, round(val*0.02,2)),
    case when tip ilike 'consulta%' then 'Consulta' when tip ilike 'imposto%' then 'Imposto' else initcap(tip) end,
    case when canc then 'Cancelada' else 'Normal' end,
    dc,
    concat_ws(' · ', case when via_app then 'Lançada automaticamente' end, case when parc is not null then 'parcela '||parc end)
  from g order by nr
$$;
revoke all on function public.nf_planilha_fonte(date) from public, anon, authenticated;

create or replace function public.nf_planilhas_sincronizar()
returns bigint language sql security definer set search_path to '' as $$
  select net.http_post(
    url := 'https://iwhwuertqibtpocjhqnn.supabase.co/functions/v1/nf-planilhas',
    headers := jsonb_build_object('content-type','application/json',
      'x-admin-key', (select decrypted_secret from vault.decrypted_secrets where name = 'ADMIN_KEY')),
    body := '{}'::jsonb, timeout_milliseconds := 120000)
$$;
revoke all on function public.nf_planilhas_sincronizar() from public, anon, authenticated;
