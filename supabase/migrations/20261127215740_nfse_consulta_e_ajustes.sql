-- Lote inclui notas que ficaram "enviando" (queda no meio): o script recupera pela chave do RPS
create or replace function public.nf_lote_aprovado(p_limite int default 50)
returns table (id bigint, tipo text, valor numeric, data_rps date, data_servico date, parcela text,
               paciente_id bigint, tomador text, cpf text, email text, rps_serie text, rps_numero bigint)
language sql security definer set search_path = public as $$
  select n.id, n.tipo, n.valor,
         least(coalesce(n.prevista_para, current_date), (now() at time zone 'America/Sao_Paulo')::date),
         coalesce(n.data_servico, n.prevista_para),
         n.parcela, n.paciente_id, p.nome, regexp_replace(coalesce(n.cpf_tomador, p.cpf, ''), '\D', '', 'g'), p.email,
         n.rps_serie, n.rps_numero
  from notas_fiscais n left join pacientes p on p.id = n.paciente_id
  where n.emissao_status in ('aprovada','enviando') and n.fonte = 'app'
  order by n.prevista_para nulls first, n.id
  limit p_limite;
$$;

-- Reaprovar nota que deu erro
create or replace function public.nf_aprovar(p_ids bigint[], p_por text)
returns int language sql security definer set search_path = public as $$
  with u as (
    update notas_fiscais set emissao_status = 'aprovada', aprovada_em = now(), aprovada_por = p_por, emissao_erro = null
     where id = any(p_ids) and fonte = 'app' and status = 'pendente' and (emissao_status is null or emissao_status = 'erro')
     returning 1)
  select count(*)::int from u;
$$;

-- Notas lidas da Prefeitura (inclui as emitidas à mão no Nota do Milhão)
create or replace function public.nf_upsert_prefeitura(p_notas jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  with src as (
    select x.* from jsonb_to_recordset(p_notas) as x(numero text, codigo text, emitida_em date, valor numeric, iss numeric,
      cpf text, tomador text, discriminacao text, cancelada boolean, cancelada_em date)
  ), up as (
    insert into notas_fiscais (fonte, fonte_ref, numero, codigo_verificacao, emitida_em, valor, iss, cpf_tomador, tomador,
                               discriminacao, tipo, status, cancelada_em, paciente_id, importado_em)
    select 'prefeitura', 'nf:' || s.numero, s.numero, s.codigo, s.emitida_em, s.valor, s.iss, s.cpf, s.tomador, s.discriminacao,
           case when s.discriminacao ilike '%consulta%' then 'consulta' else 'imposto' end,
           case when s.cancelada then 'cancelada' else 'emitida' end, s.cancelada_em,
           (select p.id from pacientes p where regexp_replace(coalesce(p.cpf,''),'\D','','g') = s.cpf and s.cpf <> '' limit 1),
           now()
    from src s
    on conflict (fonte_ref) do update set
      status = excluded.status, cancelada_em = excluded.cancelada_em,
      codigo_verificacao = coalesce(notas_fiscais.codigo_verificacao, excluded.codigo_verificacao)
    returning 1)
  select count(*) into n from up;
  return n;
end $$;

revoke all on function public.nf_upsert_prefeitura(jsonb) from public, anon, authenticated;
grant execute on function public.nf_upsert_prefeitura(jsonb), public.nf_lote_aprovado(int), public.nf_aprovar(bigint[],text) to service_role;
grant execute on function public.resolver_nf_pendentes(), public.ativar_nf_programadas() to service_role;
