-- Quem recebe a nota pode ser outra pessoa (ex.: mãe paga e é atendida, nota no nome do filho)
alter table public.notas_fiscais add column if not exists tomador_paciente_id bigint references public.pacientes(id);

create or replace function public.nf_lote_aprovado(p_limite int default 50)
returns table (id bigint, tipo text, valor numeric, data_rps date, data_servico date, parcela text,
               paciente_id bigint, amigo_id bigint, tomador text, cpf text, email text, rps_serie text, rps_numero bigint)
language sql security definer set search_path = public as $$
  select n.id, n.tipo, n.valor,
         least(coalesce(n.prevista_para, current_date), (now() at time zone 'America/Sao_Paulo')::date),
         coalesce(n.data_servico, n.prevista_para),
         n.parcela, t.id, t.amigo_id, t.nome,
         regexp_replace(case when n.tomador_paciente_id is not null then coalesce(t.cpf, '') else coalesce(n.cpf_tomador, t.cpf, '') end, '\D', '', 'g'),
         t.email, n.rps_serie, n.rps_numero
  from notas_fiscais n left join pacientes t on t.id = coalesce(n.tomador_paciente_id, n.paciente_id)
  where n.emissao_status in ('aprovada','enviando') and n.fonte in ('app','planilha_nf')
  order by n.prevista_para nulls first, n.id
  limit p_limite;
$$;

create or replace function public.resolver_nf_pendentes() returns integer
language plpgsql security definer set search_path = '' as $$
declare total int := 0; r record; num text;
begin
  perform public.ativar_nf_programadas();
  for r in
    select p.id, coalesce(p.tomador_paciente_id, p.paciente_id) as pid, p.tipo, p.valor, p.atendimento_id,
      coalesce(p.prevista_para, (select a.data from public.atendimentos a where a.id = p.atendimento_id)) as base
    from public.notas_fiscais p
    where p.fonte in ('app','planilha_nf') and p.status = 'pendente' and coalesce(p.tomador_paciente_id, p.paciente_id) is not null
    order by base, p.id
  loop
    select n.numero into num
    from public.notas_fiscais n
    where n.fonte = 'prefeitura' and n.status = 'emitida'
      and n.paciente_id = r.pid and n.tipo = r.tipo
      and (n.atendimento_id = r.atendimento_id or n.emitida_em between r.base - 5 and r.base + 15)
      and not exists (select 1 from public.notas_fiscais o where o.fonte in ('app','planilha_nf') and o.numero = n.numero)
    order by (r.valor is not null and n.valor = r.valor) desc, abs(n.emitida_em - r.base), n.emitida_em
    limit 1;
    if num is not null then
      update public.notas_fiscais set status = 'emitida', numero = num where id = r.id;
      total := total + 1;
    end if;
  end loop;
  return total;
end $$;

-- Correções pontuais de dados de pacientes (tomador da nota, cadastro duplicado) aplicadas só em produção
-- em 28/11/2026. Omitidas aqui porque citam pacientes pelo nome e este repositório é público.
