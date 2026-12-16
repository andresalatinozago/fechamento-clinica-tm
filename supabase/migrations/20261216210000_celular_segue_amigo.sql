-- Celular do paciente passa a seguir o Amigo.
-- Problema (16/12/2026): a NF do Edson foi para o número do Bruno Henrique. O cadastro do sistema tinha um
-- número antigo e a cópia do Amigo só preenchia celular vazio, nunca corrigia. O envio usa public.pacientes.celular.
-- 1) histórico de toda troca de celular (nada se perde);
-- 2) formato único: Brasil sem o 55 (DDD + número), exterior com o DDI;
-- 3) quando o telefone muda no Amigo, o cadastro do sistema muda junto;
-- 4) correção dos cadastros que hoje estão diferentes do Amigo.

create table if not exists public.pacientes_celular_historico (
  id bigint generated always as identity primary key,
  paciente_id bigint not null references public.pacientes(id),
  antigo text,
  novo text,
  motivo text not null,
  em timestamptz not null default now()
);
alter table public.pacientes_celular_historico enable row level security;
revoke all on public.pacientes_celular_historico from anon, authenticated;

create or replace function public.celular_do_amigo(p_tel text)
returns text language sql immutable set search_path to '' as $$
  select case
    when d = '' then null
    when d ~ '^55[0-9]{10,11}$' then substring(d from 3)
    else d
  end
  from (select regexp_replace(coalesce(p_tel, ''), '\D', '', 'g') as d) x
$$;

-- Cópia do Amigo -> cadastro do sistema: preenche vazio (como antes) e agora também corrige quando o telefone muda no Amigo.
create or replace function amigo.preencher_celular_paciente()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare v_novo text := public.celular_do_amigo(new.telefone); r record;
begin
  if v_novo is null then return new; end if;
  for r in
    select p.id, p.celular from public.pacientes p
     where p.amigo_id = new.id
       and (coalesce(p.celular, '') = ''
            or (tg_op = 'UPDATE' and old.telefone is distinct from new.telefone))
       and coalesce(regexp_replace(p.celular, '\D', '', 'g'), '') <> v_novo
  loop
    insert into public.pacientes_celular_historico (paciente_id, antigo, novo, motivo)
    values (r.id, r.celular, v_novo, case when coalesce(r.celular, '') = '' then 'preenchido pelo Amigo' else 'telefone mudou no Amigo' end);
    update public.pacientes set celular = v_novo where id = r.id;
  end loop;
  return new;
end $$;

-- Paciente novo (ou sem celular): pega do Amigo, no mesmo formato.
create or replace function public.paciente_celular_do_amigo()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if coalesce(new.celular, '') = '' and new.amigo_id is not null then
    select public.celular_do_amigo(a.telefone) into new.celular from amigo.pacientes a where a.id = new.amigo_id;
  end if;
  return new;
end $$;

-- Correção única: cadastros com celular diferente do Amigo (comparando os 11 últimos dígitos) passam a ter o do Amigo.
with dif as (
  select p.id, p.celular antigo, public.celular_do_amigo(a.telefone) novo
  from public.pacientes p join amigo.pacientes a on a.id = p.amigo_id
  where coalesce(p.celular, '') <> '' and public.celular_do_amigo(a.telefone) is not null
    and right(regexp_replace(p.celular, '\D', '', 'g'), 11) <> right(regexp_replace(a.telefone, '\D', '', 'g'), 11)
), hist as (
  insert into public.pacientes_celular_historico (paciente_id, antigo, novo, motivo)
  select id, antigo, novo, 'correção 16/12/2026: diferente do Amigo' from dif
)
update public.pacientes p set celular = dif.novo from dif where p.id = dif.id;
