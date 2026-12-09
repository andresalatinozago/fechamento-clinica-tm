create or replace function public.fechamento_para_atendimento() returns trigger
language plpgsql security definer set search_path = '' as $$
declare pid bigint; aid bigint;
begin
  if new.amigo_patient_id is not null then
    insert into public.pacientes (amigo_id, nome, nome_norm)
    values (new.amigo_patient_id, new.paciente_nome, lower(new.paciente_nome))
    on conflict (amigo_id) do nothing;
    select id into pid from public.pacientes where amigo_id = new.amigo_patient_id;
  end if;
  insert into public.atendimentos (paciente_id, data, nome_planilha, valor, procedimentos, forma_pagamento, origem, obs,
    amigo_attendance_id, match, fonte, fonte_ref)
  values (pid, (new.data_atendimento at time zone 'America/Sao_Paulo')::date, new.paciente_nome, new.valor_pago, new.procedimentos,
    new.forma_pagamento, case when new.paciente_antiga then 'paciente antiga' else new.como_conheceu end, new.obs_procedimento,
    new.amigo_attendance_id, case when pid is null then 'sem_match' else 'app' end, 'app', 'app:' || new.id)
  on conflict (fonte_ref) do nothing
  returning id into aid;
  if aid is not null and new.nf_tipo in ('consulta', 'imposto', 'consulta_imposto') then
    insert into public.notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, status, match, fonte, fonte_ref)
    select pid, aid, new.paciente_nome, t, 'pendente', 'app', 'app', 'app:' || new.id || ':' || t
    from unnest(case new.nf_tipo when 'consulta_imposto' then array['consulta','imposto'] else array[new.nf_tipo] end) t
    on conflict (fonte_ref) do nothing;
  end if;
  return new;
end $$;

create or replace trigger trg_fechamento_atendimento after insert on public.fechamentos
for each row execute function public.fechamento_para_atendimento();
