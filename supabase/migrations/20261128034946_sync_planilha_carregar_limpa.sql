create or replace function public.sync_planilha_carregar() returns bigint
language plpgsql security definer set search_path = '' as $$
declare rid bigint;
begin
  -- limpa a cópia anterior para linhas apagadas na planilha não virarem notas fantasmas
  delete from staging.planilha where aba in ('Notas fiscais 2026','Notas fiscais 2027');
  select net.http_get(
    url := 'https://iwhwuertqibtpocjhqnn.supabase.co/functions/v1/importador?acao=planilha&abas=Notas%20fiscais%202026,Notas%20fiscais%202027',
    headers := jsonb_build_object('x-admin-key', (select decrypted_secret from vault.decrypted_secrets where name = 'ADMIN_KEY')),
    timeout_milliseconds := 120000) into rid;
  return rid;
end $$;
revoke all on function public.sync_planilha_carregar() from public, anon, authenticated;
grant execute on function public.sync_planilha_carregar() to service_role;
