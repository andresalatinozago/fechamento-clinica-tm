alter table public.notas_fiscais add column if not exists cpf_tomador text;
alter table public.notas_fiscais add column if not exists tomador text;
alter table public.notas_fiscais add column if not exists codigo_verificacao text;
alter table public.notas_fiscais add column if not exists iss numeric(12,2);
alter table public.notas_fiscais add column if not exists discriminacao text;
alter table public.notas_fiscais add column if not exists cancelada_em date;
alter table public.notas_fiscais add column if not exists data_servico date;

create or replace function public.carregar_notas_prefeitura(p_linhas jsonb) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  insert into public.notas_fiscais (paciente_id, atendimento_id, nome_planilha, numero, tipo, valor, emitida_em, status, match, fonte, fonte_ref,
    cpf_tomador, tomador, codigo_verificacao, iss, discriminacao, cancelada_em, data_servico)
  select (select p.id from public.pacientes p where p.amigo_id = (x->>'amigo_patient_id')::bigint),
         (select a.id from public.atendimentos a where a.fonte_ref = x->>'atendimento_ref'),
         x->>'tomador', x->>'numero', x->>'tipo', (x->>'valor')::numeric, (x->>'emitida_em')::date, x->>'status', x->>'match', 'prefeitura', 'nf:' || (x->>'numero'),
         x->>'cpf_tomador', x->>'tomador', x->>'codigo_verificacao', (x->>'iss')::numeric, x->>'discriminacao', (x->>'cancelada_em')::date, (x->>'data_servico')::date
  from jsonb_array_elements(p_linhas) x
  on conflict (fonte_ref) do update set
    paciente_id = coalesce(excluded.paciente_id, public.notas_fiscais.paciente_id),
    atendimento_id = coalesce(excluded.atendimento_id, public.notas_fiscais.atendimento_id),
    numero = excluded.numero, tipo = excluded.tipo, valor = excluded.valor, emitida_em = excluded.emitida_em, status = excluded.status,
    match = excluded.match, fonte = 'prefeitura', cpf_tomador = excluded.cpf_tomador, tomador = excluded.tomador,
    codigo_verificacao = excluded.codigo_verificacao, iss = excluded.iss, discriminacao = excluded.discriminacao,
    cancelada_em = excluded.cancelada_em, data_servico = excluded.data_servico;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.conciliar_parcelas(p_pares jsonb) returns int
language sql security definer set search_path = '' as $$
  with u as (
    update public.notas_fiscais n set numero = x->>'numero', status = 'conciliada_prefeitura'
    from jsonb_array_elements(p_pares) x
    where n.fonte_ref = x->>'fonte_ref'
    returning 1)
  select count(*)::int from u;
$$;

revoke all on function public.carregar_notas_prefeitura(jsonb), public.conciliar_parcelas(jsonb) from public, anon, authenticated;
grant execute on function public.carregar_notas_prefeitura(jsonb), public.conciliar_parcelas(jsonb) to service_role;
