create or replace function public.nf_para_entrega(p_ids bigint[]) returns table (
  id bigint, numero text, tipo text, valor numeric, parcela text, prevista_para date, emitida_em date,
  emissao_status text, emissao_erro text, pos_erro text, entrega_auto boolean,
  pagador_nome text, pagador_celular text, tomador_nome text, nota_em_outro_nome boolean,
  amigo_nf_link text, amigo_recibo_link text, whatsapp_enviado_em timestamptz, planilha_atualizada_em timestamptz,
  fechamento_id uuid, planilha_aba text, planilha_linha int, nome_fechamento text)
language sql stable security definer set search_path = public as $$
  select n.id, n.numero, n.tipo, n.valor, n.parcela, n.prevista_para, n.emitida_em,
         n.emissao_status, n.emissao_erro, n.pos_erro, n.entrega_auto,
         p.nome, regexp_replace(coalesce(p.celular, ''), '\D', '', 'g'), coalesce(t.nome, p.nome),
         n.tomador_paciente_id is not null and n.tomador_paciente_id <> n.paciente_id,
         n.amigo_nf_link, n.amigo_recibo_link, n.whatsapp_enviado_em, n.planilha_atualizada_em,
         f.id, f.planilha_aba, f.planilha_linha, f.paciente_nome
  from notas_fiscais n
  left join pacientes p on p.id = n.paciente_id
  left join pacientes t on t.id = n.tomador_paciente_id
  left join fechamentos f on f.id = (case when n.fonte_ref ~ '^app:[0-9a-f-]{36}' then substring(n.fonte_ref from 5 for 36)::uuid end)
  where n.id = any(p_ids)
  order by n.id;
$$;
