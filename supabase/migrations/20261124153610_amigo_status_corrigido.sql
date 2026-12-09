create or replace function amigo.status_de(d jsonb) returns text language sql immutable as $$
  select case
    when d->>'canceled' = 'true' then 'cancelado'
    when d->>'missed' = 'true' then 'faltou'
    when d->>'done' = 'true' then 'atendido'
    when d->>'in_attendance' not in ('false', '') and d->'in_attendance' <> 'null'::jsonb then 'em_atendimento'
    when d->>'arrived' not in ('false', '') and d->'arrived' <> 'null'::jsonb then 'chegou'
    when d->>'status' = 'confirmed' or d->>'confirmed_at' is not null then 'confirmado'
    else 'agendado' end $$;
update amigo.agendamentos set status = amigo.status_de(dados);
