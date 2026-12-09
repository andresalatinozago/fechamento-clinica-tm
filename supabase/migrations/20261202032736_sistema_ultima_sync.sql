create or replace function public.sistema_ultima_sync()
returns timestamptz language sql stable security definer set search_path = '' as $$
  select max(terminado_em) from ops.sync_runs where fonte = 'amigo' and ok;
$$;
revoke all on function public.sistema_ultima_sync() from public, anon, authenticated;
