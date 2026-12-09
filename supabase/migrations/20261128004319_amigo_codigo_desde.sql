create or replace function public.amigo_codigo_pegar(p_desde timestamptz) returns text
language plpgsql security definer set search_path = ops as $$
declare c record;
begin
  select id, codigo into c from ops.amigo_codigo
   where usado_em is null and criado_em >= p_desde
   order by id desc limit 1;
  if c.id is null then return null; end if;
  update ops.amigo_codigo set usado_em = now() where id = c.id;
  return c.codigo;
end $$;
revoke all on function public.amigo_codigo_pegar(timestamptz) from public, anon, authenticated;
grant execute on function public.amigo_codigo_pegar(timestamptz) to service_role;
drop function if exists public.amigo_codigo_pegar();
