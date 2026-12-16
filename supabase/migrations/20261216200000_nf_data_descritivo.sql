-- Sistema web, "Emitir nota": a data escrita no descritivo ("Serviço médico prestado no dia ...") passa a ser escolhida
-- por nota. Vai em notas_fiscais.data_servico, que o nf-emitir (GitHub) usa no descritivo. Padrão: a data do atendimento.
-- A data de emissão continua sendo o dia em que a nota sai.
create or replace function public.sistema_nf_emitir(p_atendimento bigint, p_itens jsonb, p_por text, p_chave text, p_whatsapp boolean)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_at record; v_it jsonb; v_k int := 0; v_id bigint; v_ids bigint[] := '{}'; v_n int; v_req bigint; v_erro text; v_cpf text; v_serv date;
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
  select a.id, a.paciente_id, a.nome_planilha, a.data into v_at from atendimentos a where a.id = p_atendimento;
  if v_at.id is null then return jsonb_build_object('ok', false, 'erro', 'atendimento não encontrado'); end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1;
    if (v_it->>'tipo') not in ('consulta', 'imposto') or coalesce((v_it->>'valor')::numeric, 0) <= 0 then
      return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': tipo ou valor inválido');
    end if;
    v_cpf := regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g');
    if length(v_cpf) <> 11 then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': CPF precisa de 11 números'); end if;
    v_serv := coalesce(nullif(v_it->>'data', '')::date, v_at.data);
    if v_serv > v_dia then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': a data do descritivo não pode ser futura'); end if;
  end loop;
  v_k := 0;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1;
    v_cpf := regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g');
    v_serv := coalesce(nullif(v_it->>'data', '')::date, v_at.data);
    insert into notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, prevista_para, data_servico, status, obs, match, fonte, fonte_ref,
                               tomador, cpf_tomador, com_recibo, entrega_auto)
    values (v_at.paciente_id, v_at.id, v_at.nome_planilha, v_it->>'tipo', (v_it->>'valor')::numeric, v_dia, v_serv, 'pendente',
            concat_ws('. ', 'emitida pelo sistema web',
                      case when v_serv <> v_at.data then 'descritivo com ' || to_char(v_serv, 'DD/MM/YYYY') || ' (atendimento de ' || to_char(v_at.data, 'DD/MM/YYYY') || ')' end),
            'app', 'app', 'sistema:' || p_chave || ':' || v_k,
            nullif(trim(v_it->>'nome'), ''), v_cpf, coalesce((v_it->>'recibo')::boolean, v_it->>'tipo' = 'consulta'), p_whatsapp)
    returning id into v_id;
    update pacientes set cpf = v_cpf, cpf_fonte = 'sistema', cpf_conferido_em = now()
     where id = v_at.paciente_id and coalesce(cpf, '') = '' and lower(nome) = lower(trim(v_it->>'nome'));
    v_ids := v_ids || v_id;
  end loop;
  if v_k = 0 then return jsonb_build_object('ok', false, 'erro', 'Nenhuma nota'); end if;
  v_n := nf_aprovar(v_ids, p_por);
  begin v_req := nf_disparar(v_ids); exception when others then v_erro := sqlerrm; end;
  return jsonb_build_object('ok', v_erro is null, 'notas', to_jsonb(v_ids), 'aprovadas', v_n, 'erro', v_erro);
end $$;
revoke execute on function public.sistema_nf_emitir(bigint, jsonb, text, text, boolean) from public, anon, authenticated;
