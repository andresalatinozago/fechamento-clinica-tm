create table if not exists ops.amigo_sessao (
  id int primary key default 1 check (id = 1),
  estado text not null,            -- sessão do navegador, criptografada no GitHub (AES-256-GCM)
  atualizado_em timestamptz not null default now()
);
create table if not exists ops.amigo_codigo (
  id bigserial primary key,
  codigo text not null check (codigo ~ '^\d{4,8}$'),
  criado_em timestamptz not null default now(),
  usado_em timestamptz
);
alter table ops.amigo_sessao enable row level security;
alter table ops.amigo_codigo enable row level security;

create or replace function public.amigo_sessao_ler() returns text
language sql security definer set search_path = ops as $$ select estado from ops.amigo_sessao where id = 1 $$;

create or replace function public.amigo_sessao_gravar(p_estado text) returns void
language sql security definer set search_path = ops as $$
  insert into ops.amigo_sessao (id, estado, atualizado_em) values (1, p_estado, now())
  on conflict (id) do update set estado = excluded.estado, atualizado_em = now();
$$;

create or replace function public.amigo_codigo_enviar(p_codigo text) returns void
language sql security definer set search_path = ops as $$
  insert into ops.amigo_codigo (codigo) values (regexp_replace(p_codigo, '\D', '', 'g'));
$$;

-- Pega o código mais recente (últimos 10 min) ainda não usado
create or replace function public.amigo_codigo_pegar() returns text
language plpgsql security definer set search_path = ops as $$
declare c record;
begin
  select id, codigo into c from ops.amigo_codigo
   where usado_em is null and criado_em > now() - interval '10 minutes'
   order by id desc limit 1;
  if c.id is null then return null; end if;
  update ops.amigo_codigo set usado_em = now() where id = c.id;
  delete from ops.amigo_codigo where criado_em < now() - interval '1 day';
  return c.codigo;
end $$;

revoke all on function public.amigo_sessao_ler(), public.amigo_sessao_gravar(text), public.amigo_codigo_enviar(text), public.amigo_codigo_pegar() from public, anon, authenticated;
grant execute on function public.amigo_sessao_ler(), public.amigo_sessao_gravar(text), public.amigo_codigo_enviar(text), public.amigo_codigo_pegar() to service_role;
