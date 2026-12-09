do $$
declare d text := pg_get_functiondef('public.sistema_conferencia()'::regprocedure);
begin
  d := replace(d, $x$'varredura_em', (select max(varredura_em) from conferencia_whatsapp),$x$,
    $x$'varredura_em', greatest((select max(varredura_em) from conferencia_whatsapp), (select max(terminado_em) from ops.sync_runs where fonte = 'whatsapp' and ok)),$x$);
  if d !~ 'ops.sync_runs' then raise exception 'trecho não encontrado'; end if;
  execute d;
end $$;
revoke all on function public.sistema_conferencia() from public, anon, authenticated;
