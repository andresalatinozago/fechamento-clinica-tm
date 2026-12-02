-- Varredura automática do WhatsApp (Edge Function conferir-whatsapp): registro em ops.sync_runs e gravação.
-- Ver também a versão aplicada de sistema_conferencia (varredura_em considera ops.sync_runs fonte 'whatsapp').
create or replace function public.conferencia_varredura_inicio()
returns jsonb language sql volatile security definer set search_path = public, ops as $$
  with ult as (select max(iniciado_em) t from ops.sync_runs where fonte = 'whatsapp' and ok)
  insert into ops.sync_runs (fonte, modo, iniciado_em, ok)
  values ('whatsapp', 'conferencia', now(), false)
  returning jsonb_build_object('run_id', id,
    'desde', greatest(current_date - 7, coalesce(((select t from ult) at time zone 'America/Sao_Paulo')::date - 1, current_date - 7)));
$$;

create or replace function public.conferencia_varredura_fim(p_run bigint, p_ok boolean, p_detalhes jsonb, p_erro text)
returns void language sql volatile security definer set search_path = public, ops as $$
  update ops.sync_runs set terminado_em = now(), ok = p_ok, detalhes = p_detalhes, erro = p_erro where id = p_run;
$$;

create or replace function public.conferencia_gravar(p_itens jsonb)
returns int language plpgsql volatile security definer set search_path = public as $$
declare n int;
begin
  insert into conferencia_whatsapp (tipo, nome, telefone, dia, hora, mensagem_em, trecho, chat_id)
  select x->>'tipo', left(coalesce(nullif(x->>'nome', ''), x->>'telefone'), 120), x->>'telefone',
         nullif(x->>'dia', '')::date, nullif(x->>'hora', ''), (x->>'mensagem_em')::timestamptz, left(x->>'trecho', 300), x->>'chat_id'
  from jsonb_array_elements(p_itens) x
  where x->>'tipo' in ('agendou', 'desmarcou') and coalesce(x->>'telefone', '') <> ''
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

revoke all on function public.conferencia_varredura_inicio() from public, anon, authenticated;
revoke all on function public.conferencia_varredura_fim(bigint, boolean, jsonb, text) from public, anon, authenticated;
revoke all on function public.conferencia_gravar(jsonb) from public, anon, authenticated;
