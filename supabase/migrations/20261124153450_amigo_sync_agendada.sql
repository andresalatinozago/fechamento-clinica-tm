create or replace function public.sync_amigo_agora(params text default '')
returns bigint language sql security definer set search_path to '' as $$
  select net.http_get(
    url := 'https://iwhwuertqibtpocjhqnn.supabase.co/functions/v1/sync-amigo' || case when params <> '' then '?' || params else '' end,
    headers := jsonb_build_object('x-admin-key', (select decrypted_secret from vault.decrypted_secrets where name = 'ADMIN_KEY')),
    timeout_milliseconds := 120000)
$$;
revoke all on function public.sync_amigo_agora(text) from public, anon, authenticated;
grant execute on function public.sync_amigo_agora(text) to service_role;

select cron.unschedule(jobid) from cron.job where jobname = 'sync-amigo-15min';
select cron.schedule('sync-amigo-15min', '*/15 * * * *', $$select public.sync_amigo_agora()$$);
