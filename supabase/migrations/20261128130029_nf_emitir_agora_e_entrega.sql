alter table public.fechamentos add column if not exists nf_emitir_agora boolean not null default false;
alter table public.notas_fiscais
  add column if not exists planilha_atualizada_em timestamptz,
  add column if not exists entrega_erro text;

-- Notas do dia de um fechamento (as que podem ser emitidas agora)
create or replace function public.nf_do_fechamento(p_fechamento uuid) returns bigint[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(n.id order by n.id), '{}')
  from notas_fiscais n
  where n.fonte = 'app' and n.fonte_ref like 'app:' || p_fechamento::text || '%' and n.status = 'pendente';
$$;

-- Chamado pelo GitHub no fim da rotina: entrega (WhatsApp e planilha) pelo Supabase
create or replace function public.nf_entregar(p_ids bigint[]) returns bigint
language sql security definer set search_path = '' as $$
  select net.http_post(
    url := 'https://iwhwuertqibtpocjhqnn.supabase.co/functions/v1/nf-entrega',
    headers := jsonb_build_object('content-type', 'application/json',
      'x-admin-key', (select decrypted_secret from vault.decrypted_secrets where name = 'ADMIN_KEY')),
    body := jsonb_build_object('ids', to_jsonb(p_ids)),
    timeout_milliseconds := 120000)
$$;

-- Dados para a entrega: quem paga (conversa do WhatsApp) e em nome de quem é a nota
create or replace function public.nf_para_entrega(p_ids bigint[]) returns table (
  id bigint, numero text, tipo text, valor numeric, parcela text, prevista_para date, emitida_em date, nome_planilha text,
  pagador_id bigint, pagador_nome text, pagador_celular text, tomador_nome text, nota_em_outro_nome boolean,
  amigo_nf_link text, amigo_recibo_link text, whatsapp_enviado_em timestamptz, planilha_atualizada_em timestamptz,
  fechamento_id uuid)
language sql stable security definer set search_path = public as $$
  select n.id, n.numero, n.tipo, n.valor, n.parcela, n.prevista_para, n.emitida_em, n.nome_planilha,
         p.id, p.nome, regexp_replace(coalesce(p.celular, ''), '\D', '', 'g'), coalesce(t.nome, p.nome),
         n.tomador_paciente_id is not null and n.tomador_paciente_id <> n.paciente_id,
         n.amigo_nf_link, n.amigo_recibo_link, n.whatsapp_enviado_em, n.planilha_atualizada_em,
         case when n.fonte_ref ~ '^app:[0-9a-f-]{36}' then substring(n.fonte_ref from 5 for 36)::uuid end
  from notas_fiscais n
  left join pacientes p on p.id = n.paciente_id
  left join pacientes t on t.id = n.tomador_paciente_id
  where n.id = any(p_ids) and n.emissao_status = 'emitida';
$$;

revoke all on function public.nf_do_fechamento(uuid), public.nf_entregar(bigint[]), public.nf_para_entrega(bigint[]) from public, anon, authenticated;
grant execute on function public.nf_do_fechamento(uuid), public.nf_entregar(bigint[]), public.nf_para_entrega(bigint[]) to service_role;
