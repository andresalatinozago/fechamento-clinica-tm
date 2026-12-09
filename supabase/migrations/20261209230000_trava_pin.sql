-- Trava de tentativas do PIN dos apps (fechamento, estoque, sistema).
-- 10 erros do mesmo IP em 15 min bloqueiam o IP por 15 min; cada novo bloqueio dobra (até 24 h).
-- Só as Edge Functions (service_role) chamam; o site não tem acesso.
create schema if not exists ops;

create table if not exists ops.pin_tentativas (
  ip            text primary key,
  falhas        int not null default 0,
  janela_inicio timestamptz not null default now(),
  bloqueios     int not null default 0,
  bloqueado_ate timestamptz,
  ultima_falha  timestamptz
);
alter table ops.pin_tentativas enable row level security;

-- Retorna os segundos de bloqueio que faltam (0 = pode seguir).
-- p_ok = o PIN conferiu. Bloqueado continua bloqueado mesmo acertando, senão o chute segue.
create or replace function public.pin_tentativa(p_ip text, p_ok boolean)
returns int language plpgsql security definer set search_path = ops, public as $$
declare r ops.pin_tentativas; max_falhas constant int := 10; janela constant interval := '15 minutes';
begin
  p_ip := left(coalesce(nullif(trim(p_ip), ''), 'desconhecido'), 64);
  select * into r from ops.pin_tentativas where ip = p_ip for update;
  if found and r.bloqueado_ate > now() then
    return ceil(extract(epoch from r.bloqueado_ate - now()))::int;
  end if;
  if p_ok then
    if found and r.falhas > 0 then update ops.pin_tentativas set falhas = 0 where ip = p_ip; end if;
    return 0;
  end if;
  if not found then
    insert into ops.pin_tentativas (ip, falhas, janela_inicio, ultima_falha) values (p_ip, 1, now(), now());
    return 0;
  end if;
  if r.janela_inicio < now() - janela then r.falhas := 0; r.janela_inicio := now(); end if;
  -- quem ficou 24 h sem bloqueio volta ao bloqueio curto
  if r.ultima_falha < now() - interval '24 hours' then r.bloqueios := 0; end if;
  r.falhas := r.falhas + 1;
  if r.falhas >= max_falhas then
    r.bloqueios := r.bloqueios + 1;
    r.bloqueado_ate := now() + least(janela * power(2, r.bloqueios - 1), interval '24 hours');
    r.falhas := 0; r.janela_inicio := now();
  end if;
  update ops.pin_tentativas set falhas = r.falhas, janela_inicio = r.janela_inicio, bloqueios = r.bloqueios,
    bloqueado_ate = r.bloqueado_ate, ultima_falha = now() where ip = p_ip;
  return case when r.bloqueado_ate > now() then ceil(extract(epoch from r.bloqueado_ate - now()))::int else 0 end;
end $$;
revoke all on function public.pin_tentativa(text, boolean) from public, anon, authenticated;
grant execute on function public.pin_tentativa(text, boolean) to service_role;

-- Desbloqueio manual: select public.pin_desbloquear();  (todos) ou ('1.2.3.4')
create or replace function public.pin_desbloquear(p_ip text default null)
returns int language sql security definer set search_path = ops, public as $$
  with d as (delete from ops.pin_tentativas where p_ip is null or ip = p_ip returning 1) select count(*)::int from d;
$$;
revoke all on function public.pin_desbloquear(text) from public, anon, authenticated;
grant execute on function public.pin_desbloquear(text) to service_role;

-- Funções que o site (chave pública) não deve chamar direto.
revoke execute on function public.achar_paciente(text, text) from public, anon, authenticated;
revoke execute on function public.paciente_celular_do_amigo() from public, anon, authenticated;
grant execute on function public.achar_paciente(text, text) to service_role;
grant execute on function public.paciente_celular_do_amigo() to service_role;
