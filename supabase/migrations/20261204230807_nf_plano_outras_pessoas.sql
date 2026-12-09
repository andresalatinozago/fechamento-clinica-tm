CREATE OR REPLACE FUNCTION public.fechamento_para_atendimento()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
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
    -- Nota no nome de outra pessoa (pagamento conjunto): paciente_id continua sendo quem pagou (a entrega vai para ela);
    -- tomador e CPF são da outra pessoa, e tomador_paciente_id aponta para o cadastro dela se o CPF já existir.
    insert into public.notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, valor_total_pacote, parcela,
      prevista_para, status, obs, match, fonte, fonte_ref, tomador, cpf_tomador, tomador_paciente_id)
    select pid, aid, new.paciente_nome, n->>'tipo', (n->>'valor')::numeric, new.valor_pago, n->>'parcela',
      (n->>'data')::date, case when (n->>'data')::date <= dia then 'pendente' else 'programada' end,
      n->>'obs', 'app', 'app', 'app:' || new.id || ':' || (ord - 1),
      nullif(trim(n->>'nome'), ''), nullif(regexp_replace(coalesce(n->>'cpf', ''), '\D', '', 'g'), ''),
      case when nullif(regexp_replace(coalesce(n->>'cpf', ''), '\D', '', 'g'), '') is not null then
        (select t.id from public.pacientes t
          where regexp_replace(coalesce(t.cpf, ''), '\D', '', 'g') = regexp_replace(n->>'cpf', '\D', '', 'g')
          order by t.amigo_id is null, t.id limit 1) end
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

CREATE OR REPLACE FUNCTION public.nf_emitir_lista(p_fechamento uuid, p_itens jsonb)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare v_at record; v_it jsonb; v_k int := 0; v_id bigint; v_ids bigint[] := '{}'; v_n int; v_req bigint; v_erro text;
        v_cpf text; v_dia date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if not exists (select 1 from vault.secrets where name = 'GITHUB_DISPATCH_TOKEN') then
    return jsonb_build_object('ok', false, 'erro', 'emissão automática ainda não ligada (falta o token do GitHub)');
  end if;
  select a.id, a.paciente_id, a.nome_planilha into v_at from atendimentos a where a.fonte_ref = 'app:' || p_fechamento;
  if v_at.id is null then return jsonb_build_object('ok', false, 'erro', 'atendimento não encontrado'); end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1;
    v_cpf := regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g');
    v_id := null;
    -- Prefere a nota programada da mesma pessoa (CPF da nota no nome de outra pessoa)
    select n.id into v_id from notas_fiscais n
     where n.fonte = 'app' and n.fonte_ref like 'app:' || p_fechamento || ':%' and n.status = 'pendente'
       and n.emissao_status is null and n.tipo = v_it->>'tipo' and n.valor = (v_it->>'valor')::numeric
       and n.id <> all(v_ids)
     order by (coalesce(regexp_replace(n.cpf_tomador, '\D', '', 'g'), '') = v_cpf) desc,
              (n.cpf_tomador is null) desc, n.id
     limit 1;
    if v_id is null then
      insert into notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, prevista_para, status, obs, match, fonte, fonte_ref)
      values (v_at.paciente_id, v_at.id, v_at.nome_planilha, v_it->>'tipo', (v_it->>'valor')::numeric, v_dia, 'pendente',
              'emitida pelo app (Emitir NF agora)', 'app', 'app', 'app:' || p_fechamento || ':emitir:' || v_k)
      on conflict (fonte_ref) do update set valor = excluded.valor
      returning id into v_id;
    end if;
    update notas_fiscais set tomador = nullif(trim(v_it->>'nome'), ''), cpf_tomador = nullif(v_cpf, ''),
      com_recibo = coalesce((v_it->>'recibo')::boolean, tipo = 'consulta'), entrega_auto = true
     where id = v_id;
    update pacientes set cpf = v_cpf, cpf_fonte = 'app', cpf_conferido_em = now()
     where id = v_at.paciente_id and coalesce(cpf, '') = '' and length(v_cpf) = 11
       and lower(nome) = lower(trim(v_it->>'nome'));
    v_ids := v_ids || v_id;
  end loop;
  v_n := nf_aprovar(v_ids, 'app');
  begin v_req := nf_disparar(v_ids); exception when others then v_erro := sqlerrm; end;
  update fechamentos set nf_emitir_agora = true, nf_emitir = p_itens where id = p_fechamento;
  return jsonb_build_object('ok', v_erro is null, 'notas', to_jsonb(v_ids), 'aprovadas', v_n, 'req', v_req, 'erro', v_erro);
end $function$;
