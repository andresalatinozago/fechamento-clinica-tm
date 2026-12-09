drop function if exists public.nf_lote_aprovado(int);
create function public.nf_lote_aprovado(p_limite int default 50)
returns table (id bigint, tipo text, valor numeric, data_rps date, data_servico date, parcela text,
               paciente_id bigint, amigo_id bigint, tomador text, cpf text, email text, rps_serie text, rps_numero bigint)
language sql security definer set search_path = public as $$
  select n.id, n.tipo, n.valor,
         least(coalesce(n.prevista_para, current_date), (now() at time zone 'America/Sao_Paulo')::date),
         coalesce(n.data_servico, n.prevista_para),
         n.parcela, n.paciente_id, p.amigo_id, p.nome, regexp_replace(coalesce(n.cpf_tomador, p.cpf, ''), '\D', '', 'g'), p.email,
         n.rps_serie, n.rps_numero
  from notas_fiscais n left join pacientes p on p.id = n.paciente_id
  where n.emissao_status in ('aprovada','enviando') and n.fonte = 'app'
  order by n.prevista_para nulls first, n.id
  limit p_limite;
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
    where fonte = 'app' and numero = p_numero
    returning 1)
  select count(*) into n from u;
  return n;
end $$;

revoke all on function public.nf_lote_aprovado(int), public.nf_registrar_cancelamento(text,text) from public, anon, authenticated;
grant execute on function public.nf_lote_aprovado(int), public.nf_registrar_cancelamento(text,text) to service_role;
