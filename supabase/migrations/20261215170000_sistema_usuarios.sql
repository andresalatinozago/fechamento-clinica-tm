-- Usuários do sistema web (login por pessoa). O PIN da clínica continua valendo como acesso de administrador.
-- Senha guardada só como hash bcrypt; a sessão é um token aleatório guardado como sha256.

create table if not exists ops.sistema_usuarios (
  id serial primary key,
  login text not null unique,
  nome text not null,
  perfil text not null check (perfil in ('admin', 'recepcao')),
  senha_hash text not null,
  ativo boolean not null default true,
  criado_em timestamptz not null default now()
);
alter table ops.sistema_usuarios enable row level security;

create table if not exists ops.sistema_sessoes (
  token_hash text primary key,
  usuario_id int not null references ops.sistema_usuarios(id),
  criada_em timestamptz not null default now(),
  expira_em timestamptz not null,
  ultimo_uso timestamptz
);
alter table ops.sistema_sessoes enable row level security;

create or replace function public.sistema_usuario_criar(p_login text, p_nome text, p_perfil text, p_senha text)
returns int language sql volatile security definer set search_path = ops, extensions as $$
  insert into ops.sistema_usuarios (login, nome, perfil, senha_hash)
  values (lower(trim(p_login)), p_nome, p_perfil, extensions.crypt(p_senha, extensions.gen_salt('bf', 10)))
  on conflict (login) do update set nome = excluded.nome, perfil = excluded.perfil, senha_hash = excluded.senha_hash, ativo = true
  returning id;
$$;

create or replace function public.sistema_login(p_login text, p_senha text)
returns jsonb language plpgsql volatile security definer set search_path = ops, extensions as $$
declare u ops.sistema_usuarios; tok text;
begin
  select * into u from ops.sistema_usuarios where login = lower(trim(p_login)) and ativo;
  if not found or u.senha_hash <> extensions.crypt(coalesce(p_senha, ''), u.senha_hash) then return null; end if;
  tok := encode(extensions.gen_random_bytes(32), 'hex');
  insert into ops.sistema_sessoes (token_hash, usuario_id, expira_em) values (encode(extensions.digest(tok, 'sha256'), 'hex'), u.id, now() + interval '30 days');
  delete from ops.sistema_sessoes where expira_em < now();
  return jsonb_build_object('token', tok, 'nome', u.nome, 'perfil', u.perfil);
end $$;

create or replace function public.sistema_sessao(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = ops, extensions as $$
declare r record;
begin
  if coalesce(length(p_token), 0) < 32 then return null; end if;
  update ops.sistema_sessoes s set ultimo_uso = now()
   from ops.sistema_usuarios u
   where s.token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex') and s.expira_em > now() and u.id = s.usuario_id and u.ativo
  returning u.id, u.nome, u.perfil into r;
  if r.id is null then return null; end if;
  return jsonb_build_object('usuario_id', r.id, 'nome', r.nome, 'perfil', r.perfil);
end $$;

create or replace function public.sistema_logout(p_token text)
returns void language sql volatile security definer set search_path = ops, extensions as $$
  delete from ops.sistema_sessoes where token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex');
$$;

revoke all on function public.sistema_usuario_criar(text, text, text, text) from public, anon, authenticated;
revoke all on function public.sistema_login(text, text) from public, anon, authenticated;
revoke all on function public.sistema_sessao(text) from public, anon, authenticated;
revoke all on function public.sistema_logout(text) from public, anon, authenticated;
