create or replace view public.v_pacientes_resumo with (security_invoker = true) as
select p.id, p.amigo_id, p.nome, p.cpf, p.celular, p.email, p.primeira_origem,
  count(a.id) as atendimentos,
  coalesce(sum(a.valor), 0) as total_pago,
  min(a.data) as primeira_visita,
  max(a.data) as ultima_visita,
  (select count(*) from public.notas_fiscais n where n.paciente_id = p.id and n.status <> 'cancelada') as notas
from public.pacientes p
left join public.atendimentos a on a.paciente_id = p.id
group by p.id;

create or replace view public.v_faturamento_mensal with (security_invoker = true) as
select date_trunc('month', data)::date as mes, count(*) as atendimentos,
  count(distinct paciente_id) as pacientes, sum(valor) as faturamento,
  round(sum(valor) / nullif(count(*) filter (where valor > 0), 0), 2) as ticket_medio_pagantes
from public.atendimentos group by 1 order by 1;

create or replace view public.v_revisao with (security_invoker = true) as
select 'atendimento sem paciente' as tipo, nome_planilha as nome, count(*) as ocorrencias, min(data) as de, max(data) as ate
from public.atendimentos where paciente_id is null group by nome_planilha
union all
select 'nota sem paciente', nome_planilha, count(*), min(coalesce(emitida_em, prevista_para)), max(coalesce(emitida_em, prevista_para))
from public.notas_fiscais where paciente_id is null group by nome_planilha;
