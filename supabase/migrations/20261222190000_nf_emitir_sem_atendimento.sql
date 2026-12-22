-- Sistema web, "Emitir nota": a nota fica ligada só à paciente, sem escolher atendimento.
-- Consulta exige a Data de consulta (nunca futura, nunca preenchida sozinha). Imposto sai sem data.
create or replace function public.sistema_nf_emitir_paciente(p_paciente bigint, p_itens jsonb, p_por text, p_chave text, p_whatsapp boolean)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_pac record; v_it jsonb; v_k int := 0; v_id bigint; v_ids bigint[] := '{}'; v_n int; v_req bigint; v_erro text; v_cpf text; v_serv date;
        v_dia date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if not exists (select 1 from vault.secrets where name = 'GITHUB_DISPATCH_TOKEN') then
    return jsonb_build_object('ok', false, 'erro', 'emissão automática não ligada (falta o token do GitHub)');
  end if;
  if p_whatsapp is null then
    return jsonb_build_object('ok', false, 'erro', 'Escolha se as notas vão no WhatsApp automaticamente (Sim ou Não)');
  end if;
  if coalesce(p_chave, '') !~ '^[0-9a-zA-Z-]{8,64}$' then return jsonb_build_object('ok', false, 'erro', 'chave inválida'); end if;
  if exists (select 1 from notas_fiscais where fonte_ref like 'sistema:' || p_chave || ':%') then
    return jsonb_build_object('ok', true, 'repetido', true);
  end if;
  select id, nome into v_pac from pacientes where id = p_paciente;
  if v_pac.id is null then return jsonb_build_object('ok', false, 'erro', 'Paciente não encontrada'); end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1;
    if coalesce(v_it->>'tipo', '') not in ('consulta', 'imposto') or coalesce((v_it->>'valor')::numeric, 0) <= 0 then
      return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': tipo ou valor inválido');
    end if;
    if length(regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g')) <> 11 then
      return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': CPF precisa de 11 números');
    end if;
    if v_it->>'tipo' = 'consulta' then
      v_serv := nullif(v_it->>'data', '')::date;
      if v_serv is null then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': preencha a Data de consulta'); end if;
      if v_serv > v_dia then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': a Data de consulta não pode ser futura'); end if;
    end if;
  end loop;
  if v_k = 0 then return jsonb_build_object('ok', false, 'erro', 'Nenhuma nota'); end if;
  v_k := 0;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1;
    v_cpf := regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g');
    v_serv := case when v_it->>'tipo' = 'consulta' then nullif(v_it->>'data', '')::date end;
    insert into notas_fiscais (paciente_id, nome_planilha, tipo, valor, prevista_para, data_servico, status, obs, match, fonte, fonte_ref,
                               tomador, cpf_tomador, com_recibo, entrega_auto)
    values (v_pac.id, v_pac.nome, v_it->>'tipo', (v_it->>'valor')::numeric, v_dia, v_serv, 'pendente',
            'emitida pelo sistema web, sem atendimento ligado', 'app', 'app', 'sistema:' || p_chave || ':' || v_k,
            nullif(trim(v_it->>'nome'), ''), v_cpf, coalesce((v_it->>'recibo')::boolean, v_it->>'tipo' = 'consulta'), p_whatsapp)
    returning id into v_id;
    update pacientes set cpf = v_cpf, cpf_fonte = 'sistema', cpf_conferido_em = now()
     where id = v_pac.id and coalesce(cpf, '') = '' and lower(nome) = lower(trim(v_it->>'nome'));
    v_ids := v_ids || v_id;
  end loop;
  v_n := nf_aprovar(v_ids, p_por);
  begin v_req := nf_disparar(v_ids); exception when others then v_erro := sqlerrm; end;
  return jsonb_build_object('ok', v_erro is null, 'notas', to_jsonb(v_ids), 'aprovadas', v_n, 'erro', v_erro);
end $$;
revoke all on function public.sistema_nf_emitir_paciente(bigint, jsonb, text, text, boolean) from public, anon, authenticated;
grant execute on function public.sistema_nf_emitir_paciente(bigint, jsonb, text, text, boolean) to service_role;
