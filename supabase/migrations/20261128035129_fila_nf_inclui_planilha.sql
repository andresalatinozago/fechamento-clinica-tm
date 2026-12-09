-- A fila de emissão passa a considerar as notas do app e as da planilha
create or replace view public.v_nf_a_emitir as
 select n.id, n.nome_planilha as paciente, n.tipo, n.valor, n.parcela, n.prevista_para, n.status, n.valor_total_pacote, n.fonte
   from notas_fiscais n
  where n.fonte in ('app','planilha_nf') and n.status in ('pendente','programada')
  order by n.prevista_para nulls first, n.id;

create or replace function public.nf_lote_aprovado(p_limite int default 50)
returns table (id bigint, tipo text, valor numeric, data_rps date, data_servico date, parcela text,
               paciente_id bigint, amigo_id bigint, tomador text, cpf text, email text, rps_serie text, rps_numero bigint)
language sql security definer set search_path = public as $$
  select n.id, n.tipo, n.valor,
         least(coalesce(n.prevista_para, current_date), (now() at time zone 'America/Sao_Paulo')::date),
         coalesce(n.data_servico, n.prevista_para),
         n.parcela, n.paciente_id, p.amigo_id, p.nome, regexp_replace(coalesce(n.cpf_tomador, p.cpf, ''), '\D', '', 'g'), p.email,
         n.rps_serie, n.rps_numero
  from notas_fiscais n left join pacientes p on p.id = n.paciente_id
  where n.emissao_status in ('aprovada','enviando') and n.fonte in ('app','planilha_nf')
  order by n.prevista_para nulls first, n.id
  limit p_limite;
$$;

create or replace function public.nf_aprovar(p_ids bigint[], p_por text)
returns int language sql security definer set search_path = public as $$
  with u as (
    update notas_fiscais set emissao_status = 'aprovada', aprovada_em = now(), aprovada_por = p_por, emissao_erro = null
     where id = any(p_ids) and fonte in ('app','planilha_nf') and status = 'pendente' and (emissao_status is null or emissao_status = 'erro')
     returning 1)
  select count(*)::int from u;
$$;

create or replace function public.nf_registrar_cancelamento(p_numero text, p_motivo text)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update notas_fiscais set status = 'cancelada', cancelada_em = (now() at time zone 'America/Sao_Paulo')::date
   where fonte = 'prefeitura' and numero = p_numero;
  with u as (
    update notas_fiscais set
      obs = concat_ws(' | ', nullif(obs, ''), format('NF %s (RPS %s %s) cancelada em %s: %s', numero, rps_serie, rps_numero,
                                                     to_char(now() at time zone 'America/Sao_Paulo', 'DD/MM/YYYY'), p_motivo)),
      numero = null, codigo_verificacao = null, nfse_link = null, emitida_em = null, emitida_ws_em = null,
      rps_serie = null, rps_numero = null, emissao_status = null, emissao_erro = null, status = 'pendente'
    where fonte in ('app','planilha_nf') and numero = p_numero
    returning 1)
  select count(*) into n from u;
  return n;
end $$;

-- Conciliação também para as pendentes da planilha
create or replace function public.resolver_nf_pendentes() returns integer
language plpgsql security definer set search_path = '' as $$
declare total int := 0; r record; num text;
begin
  perform public.ativar_nf_programadas();
  for r in
    select p.id, p.paciente_id, p.tipo, p.valor, p.atendimento_id,
      coalesce(p.prevista_para, (select a.data from public.atendimentos a where a.id = p.atendimento_id)) as base
    from public.notas_fiscais p
    where p.fonte in ('app','planilha_nf') and p.status = 'pendente' and p.paciente_id is not null
    order by base, p.id
  loop
    select n.numero into num
    from public.notas_fiscais n
    where n.fonte = 'prefeitura' and n.status = 'emitida'
      and n.paciente_id = r.paciente_id and n.tipo = r.tipo
      and (n.atendimento_id = r.atendimento_id or n.emitida_em between r.base - 5 and r.base + 15)
      and not exists (select 1 from public.notas_fiscais o where o.fonte in ('app','planilha_nf') and o.numero = n.numero)
    order by (r.valor is not null and n.valor = r.valor) desc, abs(n.emitida_em - r.base), n.emitida_em
    limit 1;
    if num is not null then
      update public.notas_fiscais set status = 'emitida', numero = num where id = r.id;
      total := total + 1;
    end if;
  end loop;
  return total;
end $$;

-- Agendamento: carrega a planilha e sincroniza a cada hora, das 7h às 23h (São Paulo)
select cron.unschedule(jobid) from cron.job where jobname in ('planilha-nf-carregar','planilha-nf-sync');
select cron.schedule('planilha-nf-carregar', '3 10-23,0-2 * * *', $$select public.sync_planilha_carregar()$$);
select cron.schedule('planilha-nf-sync', '8 10-23,0-2 * * *', $$select public.sync_planilha_nf(); select public.resolver_nf_pendentes();$$);
