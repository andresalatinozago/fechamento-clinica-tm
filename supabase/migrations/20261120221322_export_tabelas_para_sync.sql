create or replace function public.exportar_staging(p_tabela text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if p_tabela = 'planilha' then
    return (select jsonb_agg(jsonb_build_object('aba', aba, 'linha', linha, 'v', valores, 'f', formatados) order by aba, linha) from staging.planilha where aba <> 'Base Consolidada');
  elsif p_tabela = 'amigo_atend' then
    return (select jsonb_agg(jsonb_build_object('id', id, 'patient_id', patient_id, 'inicio', inicio, 'nome', dados->'patient'->>'name',
      'evento', dados->'agenda_event'->>'name', 'cancelado', (dados->>'canceled')::boolean, 'faltou', (dados->>'missed')::boolean, 'status', dados->>'status')) from staging.amigo_atendimentos);
  elsif p_tabela = 'amigo_pac' then
    return (select jsonb_agg(jsonb_build_object('id', id, 'dados', dados)) from staging.amigo_pacientes where dados is not null);
  elsif p_tabela = 'pacientes' then
    return (select coalesce(jsonb_agg(jsonb_build_object('amigo_id', amigo_id, 'nome', nome, 'cpf', cpf, 'cpf_parcial', cpf_parcial_amigo)), '[]') from public.pacientes where amigo_id is not null);
  elsif p_tabela = 'atendimentos' then
    return (select coalesce(jsonb_agg(jsonb_build_object('fonte_ref', a.fonte_ref, 'data', a.data, 'valor', a.valor, 'amigo_patient_id', p.amigo_id)), '[]')
            from public.atendimentos a join public.pacientes p on p.id = a.paciente_id where a.data >= current_date - 120);
  end if;
  raise exception 'tabela inválida';
end $$;
