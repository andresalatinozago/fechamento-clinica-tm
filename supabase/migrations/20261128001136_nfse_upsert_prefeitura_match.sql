create or replace function public.nf_upsert_prefeitura(p_notas jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  with src as (
    select x.*, (select p.id from pacientes p where regexp_replace(coalesce(p.cpf,''),'\D','','g') = x.cpf and x.cpf <> '' limit 1) as pac
    from jsonb_to_recordset(p_notas) as x(numero text, codigo text, emitida_em date, valor numeric, iss numeric,
      cpf text, tomador text, discriminacao text, cancelada boolean, cancelada_em date)
  ), up as (
    insert into notas_fiscais (fonte, fonte_ref, numero, codigo_verificacao, emitida_em, valor, iss, cpf_tomador, tomador,
                               discriminacao, tipo, status, cancelada_em, paciente_id, match, importado_em)
    select 'prefeitura', 'nf:' || s.numero, s.numero, s.codigo, s.emitida_em, s.valor, s.iss, s.cpf, s.tomador,
           regexp_replace(s.discriminacao, '\r?\n', '|', 'g'),
           case when s.discriminacao ilike '%consulta%' then 'consulta' else 'imposto' end,
           case when s.cancelada then 'cancelada' else 'emitida' end, s.cancelada_em,
           s.pac, case when s.pac is not null then 'cpf' else 'sem_match' end, now()
    from src s
    on conflict (fonte_ref) do update set
      status = excluded.status, cancelada_em = excluded.cancelada_em,
      codigo_verificacao = coalesce(notas_fiscais.codigo_verificacao, excluded.codigo_verificacao)
    returning 1)
  select count(*) into n from up;
  return n;
end $$;
