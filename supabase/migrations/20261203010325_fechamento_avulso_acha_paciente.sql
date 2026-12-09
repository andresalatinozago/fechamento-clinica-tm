
-- Paciente digitado à mão ("não está na lista"): acha o cadastro pelo CPF ou pelo nome (só se houver um único)
create or replace function public.achar_paciente(p_nome text, p_cpf text)
 returns bigint language plpgsql stable security definer set search_path to 'public' as $$
declare v_cpf text := regexp_replace(coalesce(p_cpf, ''), '\D', '', 'g'); v_id bigint; v_n int;
  v_nome text := translate(lower(trim(regexp_replace(coalesce(p_nome, ''), '\s+', ' ', 'g'))), 'áàâãäéèêëíìîïóòôõöúùûüç', 'aaaaaeeeeiiiiooooouuuuc');
begin
  if length(v_cpf) = 11 then
    select id into v_id from pacientes where regexp_replace(coalesce(cpf, ''), '\D', '', 'g') = v_cpf order by amigo_id nulls last, id limit 1;
    if v_id is not null then return v_id; end if;
  end if;
  if v_nome = '' then return null; end if;
  select min(id), count(*) into v_id, v_n from pacientes
   where translate(lower(trim(regexp_replace(nome, '\s+', ' ', 'g'))), 'áàâãäéèêëíìîïóòôõöúùûüç', 'aaaaaeeeeiiiiooooouuuuc') = v_nome;
  return case when v_n = 1 then v_id end;
end $$;

create or replace function public.fechamento_para_atendimento()
 returns trigger language plpgsql security definer set search_path to '' as $function$
declare pid bigint; aid bigint; dia date;
begin
  if new.amigo_patient_id is not null then
    insert into public.pacientes (amigo_id, nome, nome_norm)
    values (new.amigo_patient_id, new.paciente_nome, lower(new.paciente_nome))
    on conflict (amigo_id) do nothing;
    select id into pid from public.pacientes where amigo_id = new.amigo_patient_id;
  else
    pid := public.achar_paciente(new.paciente_nome, new.paciente_cpf);
  end if;
  dia := (new.data_atendimento at time zone 'America/Sao_Paulo')::date;
  insert into public.atendimentos (paciente_id, data, nome_planilha, valor, procedimentos, forma_pagamento, origem, obs,
    amigo_attendance_id, match, fonte, fonte_ref)
  values (pid, dia, new.paciente_nome, new.valor_pago, new.procedimentos,
    new.forma_pagamento, case when new.paciente_antiga then 'paciente antiga' else new.como_conheceu end, new.obs_procedimento,
    new.amigo_attendance_id, case when pid is null then 'sem_match' when new.amigo_patient_id is null then 'nome_cpf' else 'app' end, 'app', 'app:' || new.id)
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

-- Acerta os fechamentos avulsos que ficaram sem paciente (atendimento e notas)
with alvo as (
  select a.id aid, f.id fid, public.achar_paciente(f.paciente_nome, f.paciente_cpf) pid
  from public.atendimentos a join public.fechamentos f on a.fonte_ref = 'app:' || f.id
  where a.paciente_id is null and a.fonte = 'app'
), upd_a as (
  update public.atendimentos a set paciente_id = alvo.pid, match = 'nome_cpf' from alvo where a.id = alvo.aid and alvo.pid is not null returning a.id
)
update public.notas_fiscais n set paciente_id = alvo.pid
  from alvo where n.atendimento_id = alvo.aid and n.paciente_id is null and alvo.pid is not null;
