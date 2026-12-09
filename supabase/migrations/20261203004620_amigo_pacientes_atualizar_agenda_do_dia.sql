
create or replace function public.amigo_pacientes_para_atualizar(lim integer)
 returns setof bigint language sql security definer set search_path to '' as $function$
  select id from (
    -- 1º: quem tem consulta de ontem a amanhã e não foi relido na última hora
    select p.id, 0 as prio, p.atualizado_em from amigo.pacientes p
     where p.atualizado_em < now() - interval '1 hour'
       and exists (select 1 from amigo.agendamentos g where g.patient_id = p.id
                    and g.inicio::date between (now() at time zone 'America/Sao_Paulo')::date - 1
                                           and (now() at time zone 'America/Sao_Paulo')::date + 1)
    union all
    -- depois: incompletos e os com mais de 30 dias
    select p.id, case when not p.completo then 1 else 2 end, p.atualizado_em from amigo.pacientes p
     where not p.completo or p.atualizado_em < now() - interval '30 days'
  ) x
  group by id order by min(prio), min(atualizado_em) limit lim
$function$;
