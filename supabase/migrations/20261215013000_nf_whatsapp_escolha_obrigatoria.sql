-- Escolha obrigatória "enviar no WhatsApp automaticamente? sim ou não" no sistema web,
-- e planilha marcada para toda nota emitida (com ou sem WhatsApp).

create or replace function public.sistema_nf_aprovar(p_itens jsonb, p_por text)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare v_it jsonb; v_ids bigint[] := '{}'; v_n int; v_req bigint; v_erro text;
begin
  if not exists (select 1 from vault.secrets where name = 'GITHUB_DISPATCH_TOKEN') then
    return jsonb_build_object('ok', false, 'erro', 'emissão automática não ligada (falta o token do GitHub)');
  end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    if jsonb_typeof(v_it->'whatsapp') is distinct from 'boolean' then
      return jsonb_build_object('ok', false, 'erro', 'Escolha se cada nota vai no WhatsApp automaticamente (Sim ou Não)');
    end if;
  end loop;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    if (v_it->>'valor') is not null then
      update notas_fiscais set valor = (v_it->>'valor')::numeric
       where id = (v_it->>'id')::bigint and status = 'pendente' and emissao_status is distinct from 'enviando';
    end if;
    update notas_fiscais set entrega_auto = (v_it->>'whatsapp')::boolean
     where id = (v_it->>'id')::bigint and status = 'pendente' and emissao_status is distinct from 'enviando';
    v_ids := v_ids || (v_it->>'id')::bigint;
  end loop;
  if exists (select 1 from notas_fiscais where id = any(v_ids) and coalesce(valor, 0) <= 0) then
    return jsonb_build_object('ok', false, 'erro', 'Tem nota sem valor');
  end if;
  v_n := nf_aprovar(v_ids, p_por);
  if v_n > 0 then begin v_req := nf_disparar(v_ids); exception when others then v_erro := sqlerrm; end; end if;
  return jsonb_build_object('ok', v_erro is null, 'aprovadas', v_n, 'erro', v_erro);
end $function$;

-- Versão antiga (sem a escolha): passa a recusar, para ninguém emitir sem escolher.
create or replace function public.sistema_nf_emitir(p_atendimento bigint, p_itens jsonb, p_por text, p_chave text)
 returns jsonb language sql security definer set search_path to 'public'
as $function$ select jsonb_build_object('ok', false, 'erro', 'Escolha se as notas vão no WhatsApp automaticamente (Sim ou Não). Atualize a página.') $function$;
create or replace function public.sistema_nf_emitir(p_atendimento bigint, p_itens jsonb, p_por text, p_chave text, p_whatsapp boolean)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare v_at record; v_it jsonb; v_k int := 0; v_id bigint; v_ids bigint[] := '{}'; v_n int; v_req bigint; v_erro text; v_cpf text;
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
    insert into notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, prevista_para, status, obs, match, fonte, fonte_ref,
                               tomador, cpf_tomador, com_recibo, entrega_auto)
    values (v_at.paciente_id, v_at.id, v_at.nome_planilha, v_it->>'tipo', (v_it->>'valor')::numeric, v_dia, 'pendente',
            'emitida pelo sistema web', 'app', 'app', 'sistema:' || p_chave || ':' || v_k,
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
end $function$;
revoke all on function public.sistema_nf_emitir(bigint, jsonb, text, text, boolean) from public, anon, authenticated;
grant execute on function public.sistema_nf_emitir(bigint, jsonb, text, text, boolean) to service_role;

-- Rotina horária: WhatsApp pendente só nas notas com entrega_auto; planilha pendente em toda nota emitida pela rotina.
create or replace function public.nf_entregas_pendentes()
 returns bigint[] language sql stable security definer set search_path to 'public'
as $function$
  select coalesce(array_agg(id order by id), '{}') from notas_fiscais
  where emissao_status = 'emitida' and amigo_nf_link is not null
    and ((entrega_auto and whatsapp_enviado_em is null) or planilha_atualizada_em is null)
    and emitida_em >= current_date - 7;
$function$;
