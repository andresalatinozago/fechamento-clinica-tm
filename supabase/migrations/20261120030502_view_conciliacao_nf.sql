create or replace view public.v_atendimentos_sem_nf with (security_invoker = true) as
select a.id, a.data, a.nome_planilha, p.nome as paciente, a.valor, a.procedimentos, a.fonte_ref
from public.atendimentos a
left join public.pacientes p on p.id = a.paciente_id
where a.valor > 0
  and not exists (select 1 from public.notas_fiscais n where n.atendimento_id = a.id and n.status <> 'cancelada')
  and not exists (select 1 from public.notas_fiscais n where n.paciente_id = a.paciente_id and n.status <> 'cancelada'
                  and n.fonte = 'prefeitura' and n.emitida_em between a.data - 3 and a.data + 60);

create or replace view public.v_notas_resumo_mensal with (security_invoker = true) as
select date_trunc('month', emitida_em)::date as mes,
  count(*) filter (where status = 'emitida') as emitidas,
  count(*) filter (where status = 'cancelada') as canceladas,
  sum(valor) filter (where status = 'emitida') as valor_emitido,
  sum(iss) filter (where status = 'emitida') as iss
from public.notas_fiscais where fonte = 'prefeitura' group by 1 order by 1;
