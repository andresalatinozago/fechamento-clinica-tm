alter table public.pacientes
  add column if not exists cpf_fonte text,
  add column if not exists cpf_conferido_em timestamptz;

-- Pacientes sem CPF completo, com id do Amigo (prioridade: quem tem nota pendente)
create or replace function public.pacientes_sem_cpf(p_limite int default 300)
returns table (id bigint, amigo_id bigint, nome text, cpf_parcial_amigo text, tem_nota_pendente boolean)
language sql security definer set search_path = public as $$
  select p.id, p.amigo_id, p.nome, p.cpf_parcial_amigo,
         exists (select 1 from notas_fiscais n where n.paciente_id = p.id and n.fonte = 'app' and n.status in ('pendente','programada')) as pend
  from pacientes p
  where p.amigo_id is not null
    and length(regexp_replace(coalesce(p.cpf,''),'\D','','g')) <> 11
    and (p.cpf_conferido_em is null or p.cpf_conferido_em < now() - interval '7 days')
  order by pend desc, p.cadastrado_amigo_em desc nulls last
  limit p_limite;
$$;

-- Grava CPF só onde está vazio; marca conferência mesmo sem CPF no Amigo para não repetir todo dia
create or replace function public.pacientes_preencher_cpf(p_itens jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update pacientes p set cpf_conferido_em = now()
   from jsonb_to_recordset(p_itens) x(id bigint, cpf text)
   where p.id = x.id;
  with u as (
    update pacientes p set cpf = x.cpf, cpf_fonte = 'amigo_web'
      from jsonb_to_recordset(p_itens) x(id bigint, cpf text)
     where p.id = x.id and x.cpf ~ '^\d{11}$'
       and length(regexp_replace(coalesce(p.cpf,''),'\D','','g')) <> 11
    returning 1)
  select count(*) into n from u;
  return n;
end $$;

revoke all on function public.pacientes_sem_cpf(int), public.pacientes_preencher_cpf(jsonb) from public, anon, authenticated;
grant execute on function public.pacientes_sem_cpf(int), public.pacientes_preencher_cpf(jsonb) to service_role;
