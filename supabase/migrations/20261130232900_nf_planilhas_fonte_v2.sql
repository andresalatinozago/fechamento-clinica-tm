
create or replace function public.nf_planilha_fonte(p_desde date default (current_date - 45))
returns table(numero int, emissao timestamptz, data_servico date, tomador text, cpf text, valor numeric, iss numeric, tipo text, situacao text, cancelada_em date, obs text)
language sql stable security definer set search_path = public as $$
  with n as (
    select nf.*, p.nome pac_nome, p.cpf pac_cpf from notas_fiscais nf left join pacientes p on p.id = coalesce(nf.tomador_paciente_id, nf.paciente_id)
    where nf.numero ~ '^\d+$' and nf.status in ('emitida','cancelada','conciliada_prefeitura')
      and (nf.emitida_em >= p_desde or nf.cancelada_em >= p_desde)
  ), g as (
    select numero::int nr,
      max(emitida_ws_em) ws, max(emitida_em) em,
      coalesce((array_agg(tomador order by (fonte='prefeitura') desc) filter (where tomador is not null))[1],
               (array_agg(pac_nome) filter (where pac_nome is not null))[1]) tom,
      regexp_replace(coalesce((array_agg(cpf_tomador order by (fonte='prefeitura') desc) filter (where cpf_tomador is not null))[1],
               (array_agg(pac_cpf) filter (where pac_cpf is not null))[1]),'\D','','g') cpf,
      (array_agg(valor order by (fonte='prefeitura') desc, (fonte='app') desc))[1] val,
      (array_agg(iss) filter (where iss is not null))[1] iss,
      (array_agg(tipo order by (fonte='prefeitura') desc, (fonte='app') desc))[1] tip,
      max(data_servico) ds,
      (array_agg(discriminacao) filter (where discriminacao is not null))[1] disc,
      bool_or(status='cancelada' or cancelada_em is not null) canc,
      max(cancelada_em)::date dc,
      (array_agg(parcela) filter (where parcela is not null))[1] parc
    from n group by numero::int
  ), h as (
    select g.*, coalesce(ws, (em::timestamp at time zone 'America/Sao_Paulo')) emi,
      coalesce(ds, to_date(substring(disc from 'no dia (\d{2}/\d{2}/\d{4})'),'DD/MM/YYYY'), em::date) dserv
    from g
  )
  select nr, emi, dserv, tom,
    case when length(cpf)=11 then substr(cpf,1,3)||'.'||substr(cpf,4,3)||'.'||substr(cpf,7,3)||'-'||substr(cpf,10,2)
         when length(cpf)=14 then substr(cpf,1,2)||'.'||substr(cpf,3,3)||'.'||substr(cpf,6,3)||'/'||substr(cpf,9,4)||'-'||substr(cpf,13,2)
         else nullif(cpf,'') end,
    val, coalesce(iss, round(val*0.02,2)),
    case when tip ilike 'consulta%' then 'Consulta' when tip ilike 'imposto%' then 'Imposto' else initcap(tip) end,
    case when canc then 'Cancelada' else 'Normal' end,
    dc,
    nullif(concat_ws(', ',
      case when dserv <> (emi at time zone 'America/Sao_Paulo')::date then 'Serviço de '||to_char(dserv,'DD/MM') end,
      case when parc is not null then 'parcela '||parc end),'')
  from h order by nr
$$;
