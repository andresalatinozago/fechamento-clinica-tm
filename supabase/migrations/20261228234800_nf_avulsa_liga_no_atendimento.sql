-- Nota avulsa dá baixa no atendimento (caso Viviane, 28/12/2026).
CREATE OR REPLACE FUNCTION public.nf_ligar_atendimento(p_ids bigint[])
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_at bigint; v_pac bigint; v_soma numeric; v_dias date[]; v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  select min(paciente_id), sum(valor), array_agg(data_servico) filter (where data_servico is not null) into v_pac, v_soma, v_dias
    from notas_fiscais where id = any(p_ids) and atendimento_id is null;
  if v_pac is null then return null; end if;
  select a.id into v_at from atendimentos a
   where a.paciente_id = v_pac and a.valor > 0 and a.data between v_hoje - 30 and v_hoje
     and not exists (select 1 from notas_fiscais o where o.atendimento_id = a.id and o.status <> 'anulada')
     and (a.valor = v_soma or a.data = any(coalesce(v_dias, '{}')) or a.data = v_hoje)
   order by (a.valor = v_soma) desc, (a.data = any(coalesce(v_dias, '{}'))) desc, a.data desc, a.id desc limit 1;
  if v_at is not null then update notas_fiscais set atendimento_id = v_at where id = any(p_ids) and atendimento_id is null; end if;
  return v_at;
end $function$
;
CREATE OR REPLACE FUNCTION public.sistema_nf_avulsa(p_paciente bigint, p_itens jsonb, p_por text, p_chave text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_pac record; v_it jsonb; v_k int := 0; v_id bigint; v_ids bigint[] := '{}'; v_cpf text; v_serv date; v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if coalesce(p_chave, '') !~ '^[0-9a-zA-Z-]{8,64}$' then return jsonb_build_object('ok', false, 'erro', 'chave inválida'); end if;
  select array_agg(id order by id) into v_ids from notas_fiscais where fonte_ref like 'sistema:' || p_chave || ':%';
  if v_ids is not null then return jsonb_build_object('ok', true, 'repetido', true, 'notas', to_jsonb(v_ids)); end if;
  v_ids := '{}';
  select id, nome into v_pac from pacientes where id = p_paciente;
  if v_pac.id is null then return jsonb_build_object('ok', false, 'erro', 'Paciente não encontrada'); end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1;
    if coalesce(v_it->>'tipo', '') not in ('consulta', 'imposto') or coalesce((v_it->>'valor')::numeric, 0) <= 0 then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': tipo ou valor inválido'); end if;
    if length(regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g')) <> 11 then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': CPF precisa de 11 números'); end if;
    if length(trim(coalesce(v_it->>'nome', ''))) < 3 then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': nome completo'); end if;
    if v_it->>'tipo' = 'consulta' and nullif(v_it->>'data', '')::date > v_hoje then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': a Data de consulta não pode ser futura'); end if;
  end loop;
  if v_k = 0 then return jsonb_build_object('ok', false, 'erro', 'Nenhuma nota'); end if;
  v_k := 0;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1; v_cpf := regexp_replace(v_it->>'cpf', '\D', '', 'g');
    v_serv := case when v_it->>'tipo' = 'consulta' then nullif(v_it->>'data', '')::date end;
    insert into notas_fiscais (paciente_id, nome_planilha, tipo, valor, prevista_para, data_servico, status, obs, match, fonte, fonte_ref, tomador, cpf_tomador, com_recibo, entrega_auto)
    values (v_pac.id, v_pac.nome, v_it->>'tipo', (v_it->>'valor')::numeric, v_hoje, v_serv, 'pendente', 'Nota avulsa, colocada em Pendentes por ' || replace(p_por, 'sistema:', ''), 'app', 'app',
            'sistema:' || p_chave || ':' || v_k, trim(v_it->>'nome'), v_cpf, coalesce((v_it->>'recibo')::boolean, v_it->>'tipo' = 'consulta'), false)
    returning id into v_id;
    update pacientes set cpf = v_cpf, cpf_fonte = 'sistema', cpf_conferido_em = now() where id = v_pac.id and coalesce(cpf, '') = '' and lower(nome) = lower(trim(v_it->>'nome'));
    v_ids := v_ids || v_id;
  end loop;
  perform nf_ligar_atendimento(v_ids);
  return jsonb_build_object('ok', true, 'notas', to_jsonb(v_ids));
end $function$
;
revoke all on function public.nf_ligar_atendimento(bigint[]) from public, anon, authenticated;
grant execute on function public.nf_ligar_atendimento(bigint[]) to service_role;
