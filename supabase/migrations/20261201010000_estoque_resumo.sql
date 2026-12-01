-- Resumo semanal do estoque no WhatsApp da equipe (segunda 9:13 em São Paulo = 12:13 UTC)
create or replace function public.estoque_resumo(p_enviar boolean default true)
returns bigint
language sql
security definer
set search_path = ''
as $$
  select net.http_post(
    url := 'https://iwhwuertqibtpocjhqnn.supabase.co/functions/v1/estoque?acao=resumo' || case when p_enviar then '' else '&enviar=0' end,
    headers := jsonb_build_object('content-type', 'application/json',
      'x-admin-key', (select decrypted_secret from vault.decrypted_secrets where name = 'ADMIN_KEY')),
    body := '{}'::jsonb,
    timeout_milliseconds := 60000)
$$;

revoke all on function public.estoque_resumo(boolean) from public, anon, authenticated;

select cron.unschedule('estoque-resumo-semanal') where exists (select 1 from cron.job where jobname = 'estoque-resumo-semanal');
select cron.schedule('estoque-resumo-semanal', '13 12 * * 1', 'select public.estoque_resumo(true)');
