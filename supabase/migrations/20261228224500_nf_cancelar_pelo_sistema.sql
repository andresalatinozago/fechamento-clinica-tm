-- Botão "Cancelar nota" em Emitidas (pedido do André em 28/12/2026) e fim da emissão direta pelo app de fechamento.
alter table public.notas_fiscais add column if not exists cancelar_pedido_em timestamptz, add column if not exists cancelar_por text, add column if not exists cancelar_erro text;

create or replace function public.sistema_nf_cancelar(p_numero text, p_nacional boolean, p_por text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_tok text; v_ok boolean;
begin
  perform 1 from notas_fiscais n where n.numero = p_numero and nf_eh_nacional(n.codigo_verificacao) = p_nacional for update;
  select bool_or(n.status = 'emitida' and n.emissao_status = 'emitida') and not bool_or(n.status = 'cancelada') into v_ok from notas_fiscais n where n.numero = p_numero and nf_eh_nacional(n.codigo_verificacao) = p_nacional;
  if not coalesce(v_ok, false) then return jsonb_build_object('ok', false, 'erro', 'Esta nota já foi cancelada ou não foi emitida pelo sistema'); end if;
  if exists (select 1 from notas_fiscais n where n.numero = p_numero and nf_eh_nacional(n.codigo_verificacao) = p_nacional and n.cancelar_pedido_em > now() - interval '15 minutes' and n.cancelar_erro is null) then
    return jsonb_build_object('ok', false, 'erro', 'O cancelamento desta nota já está em andamento');
  end if;
  select decrypted_secret into v_tok from vault.decrypted_secrets where name = 'GITHUB_DISPATCH_TOKEN';
  if v_tok is null then return jsonb_build_object('ok', false, 'erro', 'Cancelamento não ligado (falta o token do GitHub)'); end if;
  update notas_fiscais n set cancelar_pedido_em = now(), cancelar_por = replace(p_por, 'sistema:', ''), cancelar_erro = null
   where n.numero = p_numero and nf_eh_nacional(n.codigo_verificacao) = p_nacional;
  perform net.http_post(url := 'https://api.github.com/repos/andresalatinozago/clinica-tm-automacoes/dispatches',
    headers := jsonb_build_object('authorization', 'Bearer ' || v_tok, 'accept', 'application/vnd.github+json', 'user-agent', 'clinica-tm-supabase', 'content-type', 'application/json'),
    body := jsonb_build_object('event_type', 'nf-cancelar', 'client_payload', jsonb_build_object('numero', p_numero, 'confirma', 'CANCELAR ' || p_numero,
      'emissor', case when p_nacional then 'nacional' else 'prefeitura' end, 'codigo', '1', 'motivo', 'Erro na emissao da nota fiscal')), timeout_milliseconds := 20000);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.nf_cancelar_falhou(p_numero text, p_nacional boolean, p_erro text) returns void language sql security definer set search_path to 'public' as $$
  update notas_fiscais set cancelar_erro = left(p_erro, 300) where numero = p_numero and nf_eh_nacional(codigo_verificacao) = p_nacional and cancelar_pedido_em is not null $$;
revoke all on function public.sistema_nf_cancelar(text, boolean, text), public.nf_cancelar_falhou(text, boolean, text) from public, anon, authenticated;
grant execute on function public.sistema_nf_cancelar(text, boolean, text), public.nf_cancelar_falhou(text, boolean, text) to service_role;

do $mig$
declare d text; a text; b text; i int;
begin
  d := pg_get_functiondef('public.sistema_notas_emitidas(date,date,text)'::regprocedure);
  a := 'distinct on (n.numero) n.*'; b := 'order by n.numero, (n.whatsapp';
  if position(a in d) = 0 or position(b in d) = 0 or position('''link'', f.link)' in d) = 0 then raise exception 'emitidas'; end if;
  d := replace(d, a, 'distinct on (n.numero, public.nf_eh_nacional(n.codigo_verificacao)) n.*');
  d := replace(d, b, 'order by n.numero, public.nf_eh_nacional(n.codigo_verificacao), (n.whatsapp');
  d := replace(d, '''link'', f.link)', '''link'', f.link, ''nacional'', public.nf_eh_nacional(f.codigo_verificacao),
      ''pode_cancelar'', f.status = ''emitida'' and exists (select 1 from notas_fiscais o where o.numero = f.numero and public.nf_eh_nacional(o.codigo_verificacao) = public.nf_eh_nacional(f.codigo_verificacao) and o.emissao_status = ''emitida''),
      ''cancelar_em'', f.cancelar_pedido_em, ''cancelar_erro'', f.cancelar_erro)');
  execute d;

  d := pg_get_functiondef('public.sistema_notas(date)'::regprocedure);
  if position('''parecidas'', nf_parecidas(n.id), ' in d) = 0 then raise exception 'notas'; end if;
  d := replace(d, '''parecidas'', nf_parecidas(n.id), ', '''parecidas'', nf_parecidas(n.id), ''avulsa'', n.fonte_ref like ''sistema:%'', ');
  execute d;

  -- App de fechamento antigo em cache: registra a nota em Pendentes, não emite
  d := pg_get_functiondef('public.nf_emitir_lista(uuid,jsonb)'::regprocedure);
  i := position('v_n := nf_aprovar(v_ids, ''app'');' in d);
  if i = 0 or position('entrega_auto = true' in d) = 0 then raise exception 'lista'; end if;
  d := left(d, i - 1) || 'return jsonb_build_object(''ok'', false, ''notas'', to_jsonb(v_ids), ''erro'', ''a emissão agora é no sistema, em Notas fiscais, Pendentes'');
end $function$';
  d := replace(d, 'entrega_auto = true', 'entrega_auto = false');
  execute d;
end $mig$;
