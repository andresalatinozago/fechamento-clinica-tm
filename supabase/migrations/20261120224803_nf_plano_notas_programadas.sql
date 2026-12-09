alter table public.fechamentos add column if not exists nf_plano jsonb, add column if not exists nf_notas jsonb;

create or replace function public.fechamento_para_atendimento()
 returns trigger language plpgsql security definer set search_path to ''
as $function$
declare pid bigint; aid bigint; dia date;
begin
  if new.amigo_patient_id is not null then
    insert into public.pacientes (amigo_id, nome, nome_norm)
    values (new.amigo_patient_id, new.paciente_nome, lower(new.paciente_nome))
    on conflict (amigo_id) do nothing;
    select id into pid from public.pacientes where amigo_id = new.amigo_patient_id;
  end if;
  dia := (new.data_atendimento at time zone 'America/Sao_Paulo')::date;
  insert into public.atendimentos (paciente_id, data, nome_planilha, valor, procedimentos, forma_pagamento, origem, obs,
    amigo_attendance_id, match, fonte, fonte_ref)
  values (pid, dia, new.paciente_nome, new.valor_pago, new.procedimentos,
    new.forma_pagamento, case when new.paciente_antiga then 'paciente antiga' else new.como_conheceu end, new.obs_procedimento,
    new.amigo_attendance_id, case when pid is null then 'sem_match' else 'app' end, 'app', 'app:' || new.id)
  on conflict (fonte_ref) do nothing
  returning id into aid;
  if aid is null then return new; end if;

  if new.nf_notas is not null and jsonb_array_length(new.nf_notas) > 0 then
    insert into public.notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, valor_total_pacote, parcela,
      prevista_para, status, obs, match, fonte, fonte_ref)
    select pid, aid, new.paciente_nome, n->>'tipo', (n->>'valor')::numeric, new.valor_pago, n->>'parcela',
      (n->>'data')::date, case when (n->>'data')::date <= dia then 'pendente' else 'programada' end,
      n->>'obs', 'app', 'app', 'app:' || new.id || ':' || (ord - 1)
    from jsonb_array_elements(new.nf_notas) with ordinality as x(n, ord)
    on conflict (fonte_ref) do nothing;
  elsif new.nf_tipo in ('consulta', 'imposto', 'consulta_imposto') then
    insert into public.notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, status, match, fonte, fonte_ref)
    select pid, aid, new.paciente_nome, t, 'pendente', 'app', 'app', 'app:' || new.id || ':' || t
    from unnest(case new.nf_tipo when 'consulta_imposto' then array['consulta','imposto'] else array[new.nf_tipo] end) t
    on conflict (fonte_ref) do nothing;
  end if;
  return new;
end $function$;

-- Programadas viram pendentes quando chega a data
create or replace function public.ativar_nf_programadas()
 returns integer language sql security definer set search_path to ''
as $$
  with u as (update public.notas_fiscais set status = 'pendente'
    where status = 'programada' and prevista_para <= (now() at time zone 'America/Sao_Paulo')::date returning 1)
  select count(*)::int from u;
$$;

-- Concilia pendentes com notas emitidas na Prefeitura: mesmo paciente e tipo,
-- data perto da prevista (ou do atendimento) e, quando houver valor, valor igual primeiro
create or replace function public.resolver_nf_pendentes()
 returns integer language plpgsql security definer set search_path to ''
as $function$
declare total int := 0; r record; num text;
begin
  perform public.ativar_nf_programadas();
  for r in
    select p.id, p.paciente_id, p.tipo, p.valor, p.atendimento_id,
      coalesce(p.prevista_para, (select a.data from public.atendimentos a where a.id = p.atendimento_id)) as base
    from public.notas_fiscais p
    where p.fonte = 'app' and p.status = 'pendente' and p.paciente_id is not null
    order by base, p.id
  loop
    select n.numero into num
    from public.notas_fiscais n
    where n.fonte = 'prefeitura' and n.status = 'emitida'
      and n.paciente_id = r.paciente_id and n.tipo = r.tipo
      and (n.atendimento_id = r.atendimento_id or n.emitida_em between r.base - 5 and r.base + 15)
      and not exists (select 1 from public.notas_fiscais o where o.fonte = 'app' and o.numero = n.numero)
    order by (r.valor is not null and n.valor = r.valor) desc, abs(n.emitida_em - r.base), n.emitida_em
    limit 1;
    if num is not null then
      update public.notas_fiscais set status = 'emitida', numero = num where id = r.id;
      total := total + 1;
    end if;
  end loop;
  return total;
end $function$;

revoke all on function public.ativar_nf_programadas() from public, anon, authenticated;
revoke all on function public.resolver_nf_pendentes() from public, anon, authenticated;

create or replace view public.v_nf_a_emitir with (security_invoker = true) as
select n.id, n.nome_planilha as paciente, n.tipo, n.valor, n.parcela, n.prevista_para, n.status, n.valor_total_pacote
from public.notas_fiscais n
where n.fonte = 'app' and n.status in ('pendente', 'programada')
order by n.prevista_para nulls first, n.id;
revoke all on public.v_nf_a_emitir from anon, authenticated;
