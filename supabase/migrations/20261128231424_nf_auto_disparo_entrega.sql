alter table public.notas_fiscais add column if not exists entrega_auto boolean not null default false;

create table if not exists ops.config (chave text primary key, valor text, obs text, atualizado_em timestamptz default now());
revoke all on ops.config from public, anon, authenticated;
insert into ops.config (chave, valor, obs) values
  ('metrics_company_id', '87536663-6aac-44e9-907e-e995befd8fc7', 'Dra Thaissa Montenegro no Metrics'),
  ('metrics_canal_pacientes', 'ebb2917a-d4e2-41c9-abc1-0890f6897bae', 'canal WhatsApp de Pacientes'),
  ('alerta_chat_id', null, 'conversa do Metrics que recebe aviso de falha da rotina automática'),
  ('entrega_hora_inicio', '8', 'WhatsApp só sai a partir desta hora (Brasília)'),
  ('entrega_hora_fim', '21', 'e até antes desta hora')
on conflict (chave) do nothing;

create or replace function public.ops_config(p_chave text) returns text
language sql stable security definer set search_path = '' as $$ select valor from ops.config where chave = p_chave $$;

create or replace function public.nf_disparar(p_ids bigint[]) returns bigint
language plpgsql security definer set search_path = '' as $$
declare v_tok text;
begin
  select decrypted_secret into v_tok from vault.decrypted_secrets where name = 'GITHUB_DISPATCH_TOKEN';
  if v_tok is null then raise exception 'Token do GitHub (GITHUB_DISPATCH_TOKEN) não cadastrado no Vault'; end if;
  return net.http_post(
    url := 'https://api.github.com/repos/andresalatinozago/clinica-tm-automacoes/dispatches',
    headers := jsonb_build_object('authorization', 'Bearer ' || v_tok, 'accept', 'application/vnd.github+json',
      'user-agent', 'clinica-tm-supabase', 'content-type', 'application/json'),
    body := jsonb_build_object('event_type', 'nf-auto', 'client_payload',
      jsonb_build_object('nota_ids', array_to_string(p_ids, ','))),
    timeout_milliseconds := 20000);
end $$;

create or replace function public.nf_emitir_fechamento(p_fechamento uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ids bigint[]; v_n int; v_req bigint; v_erro text;
begin
  v_ids := nf_do_fechamento(p_fechamento);
  if coalesce(array_length(v_ids, 1), 0) = 0 then return jsonb_build_object('ok', false, 'erro', 'nenhuma nota para hoje'); end if;
  update notas_fiscais set entrega_auto = true where id = any(v_ids);
  v_n := nf_aprovar(v_ids, 'app');
  begin
    v_req := nf_disparar(v_ids);
  exception when others then v_erro := sqlerrm; end;
  update fechamentos set nf_emitir_agora = true where id = p_fechamento;
  return jsonb_build_object('ok', v_erro is null, 'notas', to_jsonb(v_ids), 'aprovadas', v_n, 'req', v_req, 'erro', v_erro);
end $$;

drop function if exists public.nf_entregar(bigint[]);
create or replace function public.nf_entregar(p_ids bigint[], p_falha text default null) returns bigint
language sql security definer set search_path = '' as $$
  select net.http_post(
    url := 'https://iwhwuertqibtpocjhqnn.supabase.co/functions/v1/nf-entrega',
    headers := jsonb_build_object('content-type', 'application/json',
      'x-admin-key', (select decrypted_secret from vault.decrypted_secrets where name = 'ADMIN_KEY')),
    body := jsonb_build_object('ids', to_jsonb(p_ids), 'falha', p_falha),
    timeout_milliseconds := 120000)
$$;

drop function if exists public.nf_para_entrega(bigint[]);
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
  left join fechamentos f on n.fonte_ref ~ '^app:[0-9a-f-]{36}' and f.id = substring(n.fonte_ref from 5 for 36)::uuid
  where n.id = any(p_ids)
  order by n.id;
$$;

create or replace function public.nf_entrega_gravar(p_id bigint, p_whatsapp boolean, p_planilha boolean, p_erro text) returns void
language sql security definer set search_path = public as $$
  update notas_fiscais set
    whatsapp_enviado_em = case when p_whatsapp then coalesce(whatsapp_enviado_em, now()) else whatsapp_enviado_em end,
    planilha_atualizada_em = case when p_planilha then coalesce(planilha_atualizada_em, now()) else planilha_atualizada_em end,
    entrega_erro = p_erro
  where id = p_id;
$$;

create or replace function public.nf_entregas_pendentes() returns bigint[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id order by id), '{}') from notas_fiscais
  where entrega_auto and emissao_status = 'emitida' and amigo_nf_link is not null
    and (whatsapp_enviado_em is null or planilha_atualizada_em is null)
    and emitida_em >= current_date - 7;
$$;

revoke all on function public.ops_config(text), public.nf_disparar(bigint[]), public.nf_emitir_fechamento(uuid),
  public.nf_entregar(bigint[], text), public.nf_para_entrega(bigint[]), public.nf_entrega_gravar(bigint, boolean, boolean, text),
  public.nf_entregas_pendentes() from public, anon, authenticated;
grant execute on function public.ops_config(text), public.nf_disparar(bigint[]), public.nf_emitir_fechamento(uuid),
  public.nf_entregar(bigint[], text), public.nf_para_entrega(bigint[]), public.nf_entrega_gravar(bigint, boolean, boolean, text),
  public.nf_entregas_pendentes() to service_role;

select cron.schedule('nf-entrega-pendentes', '22 11-23 * * *',
  $$ select public.nf_entregar(ids, null) from (select public.nf_entregas_pendentes() ids) x where array_length(ids, 1) > 0 $$);
