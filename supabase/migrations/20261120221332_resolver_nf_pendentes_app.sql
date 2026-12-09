create or replace function public.resolver_nf_pendentes() returns int
language sql security definer set search_path = '' as $$
  with alvo as (
    select distinct on (p.id) p.id as pend_id, n.numero
    from public.notas_fiscais p
    join public.notas_fiscais n on n.fonte = 'prefeitura' and n.status = 'emitida'
      and n.paciente_id = p.paciente_id and n.tipo = p.tipo
      and (n.atendimento_id = p.atendimento_id
           or n.emitida_em between (select a.data from public.atendimentos a where a.id = p.atendimento_id)
                               and (select a.data from public.atendimentos a where a.id = p.atendimento_id) + 15)
    where p.fonte = 'app' and p.status = 'pendente'
      and not exists (select 1 from public.notas_fiscais o where o.fonte = 'app' and o.numero = n.numero)
    order by p.id, n.emitida_em
  ), u as (
    update public.notas_fiscais p set status = 'emitida', numero = alvo.numero
    from alvo where p.id = alvo.pend_id returning 1)
  select count(*)::int from u;
$$;
revoke all on function public.resolver_nf_pendentes() from public, anon, authenticated;
grant execute on function public.resolver_nf_pendentes() to service_role;
