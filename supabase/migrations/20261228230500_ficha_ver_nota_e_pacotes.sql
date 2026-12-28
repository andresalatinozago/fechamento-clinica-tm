-- Ficha: ver nota e aba Pacotes; Emitidas: abrir a ficha (pedido do André em 28/12/2026). Versão final das funções.
CREATE OR REPLACE FUNCTION public.nf_link_ver(p_numero text, p_codigo text, p_link text)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  select coalesce(p_link,
    case when p_numero is null then null
         when nf_eh_nacional(p_codigo) then 'https://www.nfse.gov.br/ConsultaPublica/?tpc=1&chave=' || p_codigo
         else (select 'https://nfe.prefeitura.sp.gov.br/contribuinte/notaprint.aspx?inscricao=76743918&nf=' || p_numero || '&verificacao=' || regexp_replace(c, '[^0-9A-Za-z]', '', 'g')
               from (select coalesce(nullif(p_codigo, ''), (select max(o.codigo_verificacao) from notas_fiscais o where o.numero = p_numero and not nf_eh_nacional(o.codigo_verificacao))) c) x where c is not null) end) $function$;
CREATE OR REPLACE FUNCTION public.sistema_paciente(p_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'dados', (select to_jsonb(r) from v_pacientes_resumo r where r.id = p_id),
    'atendimentos', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'data', a.data, 'valor', a.valor, 'procedimentos', a.procedimentos,
                                 'pagamento', a.forma_pagamento, 'obs', a.obs) order by a.data desc)
                              from atendimentos a where a.paciente_id = p_id), '[]'::jsonb),
    'notas', coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'numero', n.numero, 'tipo', n.tipo, 'valor', n.valor, 'status', n.status,
                                 'emitida_em', n.emitida_em, 'prevista_para', n.prevista_para, 'parcela', n.parcela, 'link', case when n.status in ('emitida', 'cancelada') then nf_link_ver(n.numero, n.codigo_verificacao, n.nfse_link) end)
                                 order by coalesce(n.emitida_em, n.prevista_para) desc nulls last)
                       from notas_fiscais n where n.paciente_id = p_id and n.status <> 'anulada'
                         and not (n.fonte = 'planilha_nf' and n.status = 'conciliada_prefeitura')
                         and not (n.fonte = 'planilha_nf' and n.numero is null and n.status = 'emitida' and exists (select 1 from notas_fiscais o where o.paciente_id = n.paciente_id and o.numero is not null and o.status = 'emitida' and o.valor = n.valor and o.emitida_em = n.emitida_em))
                         and not (n.fonte = 'prefeitura' and exists (select 1 from notas_fiscais o where o.numero = n.numero and o.paciente_id = n.paciente_id and o.id <> n.id
                                    and o.fonte in ('app', 'planilha_nf') and o.status = n.status and nf_eh_nacional(o.codigo_verificacao) = nf_eh_nacional(n.codigo_verificacao)))), '[]'::jsonb),
    'pacotes', coalesce((select jsonb_agg(k) from pacientes pp cross join lateral jsonb_array_elements(sistema_nf_pacotes(pp.nome, 'todos')) k
                          where pp.id = p_id and ((k->>'paciente_id')::bigint = p_id or norm_nome(k->>'paciente') = norm_nome(pp.nome)
                            or exists (select 1 from jsonb_array_elements_text(k->'pessoas') q where norm_nome(q) = norm_nome(pp.nome)))), '[]'::jsonb),
    'nf_resumo', (
      with e as (
        select n.numero, (array_agg(n.valor order by (n.fonte = 'prefeitura') desc))[1] valor
        from notas_fiscais n
        where n.paciente_id = p_id and n.numero is not null and n.status = 'emitida' and (n.fonte in ('prefeitura', 'app') or (n.fonte = 'planilha_nf' and n.emissao_status = 'emitida' and n.codigo_verificacao ~ '^[0-9A-Z]{50}$'))
          and not exists (select 1 from notas_fiscais c where c.numero = n.numero and public.nf_eh_nacional(c.codigo_verificacao) = public.nf_eh_nacional(n.codigo_verificacao) and (c.status = 'cancelada' or c.cancelada_em is not null))
        group by n.numero, public.nf_eh_nacional(n.codigo_verificacao))
      select jsonb_build_object(
        'emitido', coalesce((select sum(valor) from e), 0), 'emitidas', (select count(*) from e),
        'a_emitir', coalesce((select sum(valor) from notas_fiscais where paciente_id = p_id and status in ('pendente', 'programada') and fonte in ('app', 'planilha_nf')), 0),
        'a_emitir_qtd', (select count(*) from notas_fiscais where paciente_id = p_id and status in ('pendente', 'programada') and fonte in ('app', 'planilha_nf')))),
    'agenda', coalesce((select jsonb_agg(jsonb_build_object('dia', g.inicio::date, 'hora', to_char(g.inicio, 'HH24:MI'), 'evento', g.evento,
                                 'status', case when g.sumiu_em is not null or g.cancelado then 'desmarcou' else g.status end) order by g.inicio desc)
                        from amigo.agendamentos g join pacientes p on p.amigo_id = g.patient_id
                        where p.id = p_id and g.inicio > now() - interval '120 days'), '[]'::jsonb)
  );
$function$;
CREATE OR REPLACE FUNCTION public.sistema_notas_emitidas(p_de date, p_ate date, p_q text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with e as (
    select distinct on (n.numero, public.nf_eh_nacional(n.codigo_verificacao)) n.*
    from notas_fiscais n
    where n.status in ('emitida', 'cancelada') and n.numero is not null and n.emitida_em between p_de and p_ate
      and (n.fonte in ('prefeitura', 'app') or (n.fonte = 'planilha_nf' and n.emissao_status = 'emitida' and n.codigo_verificacao ~ '^[0-9A-Z]{50}$'))
    order by n.numero, public.nf_eh_nacional(n.codigo_verificacao), (n.whatsapp_enviado_em is not null) desc, (n.prontuario_anexado_em is not null) desc, n.id desc
  ),
  f as (
    select e.*, exists (select 1 from notas_fiscais o where o.numero = e.numero and public.nf_eh_nacional(o.codigo_verificacao) = public.nf_eh_nacional(e.codigo_verificacao) and o.amigo_recibo_link is not null) recibo,
           exists (select 1 from notas_fiscais o where o.numero = e.numero and public.nf_eh_nacional(o.codigo_verificacao) = public.nf_eh_nacional(e.codigo_verificacao) and o.prontuario_anexado_em is not null) pront,
           exists (select 1 from notas_fiscais o where o.numero = e.numero and public.nf_eh_nacional(o.codigo_verificacao) = public.nf_eh_nacional(e.codigo_verificacao) and o.whatsapp_enviado_em is not null) zap,
           (select max(o.nfse_link) from notas_fiscais o where o.numero = e.numero and public.nf_eh_nacional(o.codigo_verificacao) = public.nf_eh_nacional(e.codigo_verificacao)) link
    from e
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'numero', f.numero, 'emitida_em', f.emitida_em, 'tomador', coalesce(f.tomador, f.nome_planilha), 'tipo', f.tipo, 'valor', f.valor,
      'status', f.status, 'recibo', f.recibo, 'prontuario', f.pront, 'whatsapp', f.zap, 'com_recibo', coalesce(f.com_recibo, f.tipo = 'consulta'),
      'link', nf_link_ver(f.numero, f.codigo_verificacao, f.link),
      'paciente_id', coalesce(f.paciente_id, (select max(o.paciente_id) from notas_fiscais o where o.numero = f.numero and public.nf_eh_nacional(o.codigo_verificacao) = public.nf_eh_nacional(f.codigo_verificacao))), 'nacional', public.nf_eh_nacional(f.codigo_verificacao),
      'pode_cancelar', f.status = 'emitida' and exists (select 1 from notas_fiscais o where o.numero = f.numero and public.nf_eh_nacional(o.codigo_verificacao) = public.nf_eh_nacional(f.codigo_verificacao) and o.emissao_status = 'emitida'),
      'cancelar_em', f.cancelar_pedido_em, 'cancelar_erro', f.cancelar_erro) order by f.emitida_em desc, f.numero desc), '[]'::jsonb)
  from f
  where coalesce(trim(p_q), '') = '' or norm_nome(coalesce(f.tomador, f.nome_planilha, '')) like '%' || norm_nome(p_q) || '%'
     or f.numero = trim(p_q) or (length(regexp_replace(p_q, '\D', '', 'g')) = 11 and regexp_replace(coalesce(f.cpf_tomador, ''), '\D', '', 'g') = regexp_replace(p_q, '\D', '', 'g'));
$function$;
revoke all on function public.nf_link_ver(text, text, text) from public, anon, authenticated;
grant execute on function public.nf_link_ver(text, text, text) to service_role;
